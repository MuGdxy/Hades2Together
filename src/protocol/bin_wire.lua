-- L2 schema-binary wire protocol (pure Lua 5.2, zero external deps).
--
-- Frame magic bytes (strictly disjoint from Codec's 0x10..0xFF):
--   0x01  BIN_IN    : compact client->authority input frame (~11-18 B)
--   0x02  BIN_SNAP  : L2 stateful snap2 (keyframe or delta with room String Table,
--                     dense entity slots, presence bitmap, 2nd-order linear motion
--                     prediction DPCM, zero redundant vx/vy, ZigZag varint residuals,
--                     change-driven frame metadata, and O(1) per-peer `own` splice)
--   0x03  BIN_EV    : L2 binary ev2 batch sharing the room String Table
--
-- Multi-peer invariant: a single authority Encoder maintains the canonical
-- (strList, slots, prevPose, prevDisp, frameMeta) state. All caught-up peers
-- share the exact same O(1) pre-encoded delta bytes. Any newly joined or slow
-- peer that missed a tick receives one self-contained keyframe emitted from
-- the same canonical state, aligning its decoder bit-for-bit so it rejoins the
-- shared O(1) delta stream on the very next tick.

local Actions = import("protocol/actions.lua")
local Codec = import("protocol/codec.lua")

local BinWire = {}

BinWire.VERSION = 1
BinWire.TAG_IN = 0x01
BinWire.TAG_SNAP = 0x02
BinWire.TAG_EV = 0x03

local floor = math.floor
local abs = math.abs
local schar = string.char
local sbyte = string.byte
local ssub = string.sub
local tconcat = table.concat

local encodeVarU = Codec.encodeVarU
local readVarU = Codec.readVarU
local encodeZigZag = Codec.encodeZigZag
local readZigZag = Codec.readZigZag
local encodeF64 = Codec.encodeF64
local readF64 = Codec.readF64
local encodeInto = Codec.encodeInto
local decodeAt = Codec.decodeAt

-- Enum tables for 1-byte wire codes
local CLS_TO_ID = { hero = 1, unit = 2, proj = 3, obj = 4, fx = 5 }
local ID_TO_CLS = { "hero", "unit", "proj", "obj", "fx" }

local SUB_TO_ID = { door = 1, loot = 2, pickup = 3, breakable = 4, fountain = 5, other = 6 }
local ID_TO_SUB = { "door", "loot", "pickup", "breakable", "fountain", "other" }

local ST_TO_ID = {
  intact = 1, broken = 2, locked = 3, unlocked = 4,
  used = 5, present = 6, taken = 7, available = 8,
}
local ID_TO_ST = { "intact", "broken", "locked", "unlocked", "used", "present", "taken", "available" }

local ACT_PH_TO_ID = { charge = 1, fire = 2, recover = 3, spawn = 4 }
local ID_TO_ACT_PH = { "charge", "fire", "recover", "spawn" }

local FX_OP_TO_ID = { create = 1, stop = 2, alpha = 3, scale = 4, color = 5 }
local ID_TO_FX_OP = { "create", "stop", "alpha", "scale", "color" }

local PROJ_OP_TO_ID = { spawn = 1, death = 2 }
local ID_TO_PROJ_OP = { "spawn", "death" }

-- Rare optional entity fields packed via binary TLV only when present
local EXTRA_ENTITY_KEYS = {
  "t0", "spd", "rng", "br", "sm", "ft", "tgt",
  "clip", "g", "att", "mkr", "sr", "sp", "oz",
}

local function qHalf(v)
  if type(v) ~= "number" then return nil end
  return floor(v * 2 + 0.5)
end

local function qAngle(v)
  if type(v) ~= "number" then return nil end
  return floor((v % 360) * 2 + 0.5) % 720
end

local function shallowTableEq(a, b)
  if a == b then return true end
  if type(a) ~= "table" or type(b) ~= "table" then return false end
  for k, v in pairs(a) do
    local bv = b[k]
    if type(v) == "table" then
      if not shallowTableEq(v, bv) then return false end
    elseif v ~= bv then
      return false
    end
  end
  for k in pairs(b) do
    if a[k] == nil then return false end
  end
  return true
end

local function copyValue(v)
  if type(v) ~= "table" then return v end
  local out = {}
  for k, val in pairs(v) do out[k] = copyValue(val) end
  return out
end

local function extractExtras(e)
  local ex
  for i = 1, #EXTRA_ENTITY_KEYS do
    local k = EXTRA_ENTITY_KEYS[i]
    local v = e[k]
    if v ~= nil then
      if not ex then ex = {} end
      ex[k] = v
    end
  end
  return ex
end

-- ---------------------------------------------------------- String Table -----

local function internString(state, str, pending)
  if str == nil then return 0 end
  local id = state.strToId[str]
  if id then return id end
  id = #state.strList + 1
  state.strList[id] = str
  state.strToId[str] = id
  pending[#pending + 1] = str
  return id
end

local function writeNewStrings(out, n, list, limit)
  local cnt = limit or #list
  n = n + 1; out[n] = encodeVarU(cnt)
  for i = 1, cnt do
    local s = list[i]
    n = n + 1; out[n] = encodeVarU(#s) .. s
  end
  return n
end

local function readNewStrings(state, data, pos)
  local count
  count, pos = readVarU(data, pos)
  if count > 4096 then error("bin string table overflow") end
  local list = state.strList
  local map = state.strToId
  for _ = 1, count do
    local len
    len, pos = readVarU(data, pos)
    local finish = pos + len - 1
    if finish > #data then error("bin truncated string") end
    local s = ssub(data, pos, finish)
    pos = finish + 1
    local id = #list + 1
    list[id] = s
    map[s] = id
  end
  return pos
end

local function getString(state, id)
  if id == 0 then return nil end
  local s = state.strList[id]
  if not s then error("bin bad string id") end
  return s
end

-- --------------------------------------------------------- 0x01: BIN_IN ------

local AXIS_SCALE = 16384 -- 2^14: exact for all dyadic fractions (0.5, 0.25, 0.375, -0.625, +/-1)

function BinWire.encodeInput(msg)
  local out = {}
  local hasTick = msg.tick ~= nil and msg.tick ~= 0
  local hasMove = (msg.moveX or 0) ~= 0 or (msg.moveY or 0) ~= 0
  local hasAim = (msg.aimX or 0) ~= 0 or (msg.aimY or 0) ~= 0
  local hasTaps = type(msg.taps) == "table"
  local flags = (hasTick and 1 or 0) + (hasMove and 2 or 0) + (hasAim and 4 or 0) + (hasTaps and 8 or 0)
  local n = 1
  out[1] = schar(BinWire.TAG_IN, msg.playerId or 0, flags) .. encodeVarU(msg.seq or 0) .. encodeVarU(msg.buttons or 0)
  if hasTick then
    n = n + 1; out[n] = encodeVarU(msg.tick)
  end
  if hasMove then
    n = n + 1
    out[n] = encodeZigZag(floor(msg.moveX * AXIS_SCALE + 0.5)) .. encodeZigZag(floor(msg.moveY * AXIS_SCALE + 0.5))
  end
  if hasAim then
    n = n + 1
    out[n] = encodeZigZag(floor(msg.aimX * AXIS_SCALE + 0.5)) .. encodeZigZag(floor(msg.aimY * AXIS_SCALE + 0.5))
  end
  if hasTaps then
    local pairsOut = {}
    local cnt = 0
    for i = 1, Actions.COUNT do
      local v = msg.taps[i]
      if type(v) == "number" and v > 0 then
        cnt = cnt + 1
        pairsOut[cnt] = schar(i, v)
      end
    end
    n = n + 1; out[n] = schar(cnt) .. tconcat(pairsOut)
  end
  return tconcat(out)
end

function BinWire.decodeInput(data)
  if type(data) ~= "string" or #data < 5 or sbyte(data, 1) ~= BinWire.TAG_IN then
    return nil, "bin bad input header"
  end
  local ok, res = pcall(function()
    local playerId, flags = sbyte(data, 2, 3)
    local pos = 4
    local seq, buttons
    seq, pos = readVarU(data, pos)
    buttons, pos = readVarU(data, pos)
    local tick = 0
    if flags % 2 >= 1 then
      tick, pos = readVarU(data, pos)
    end
    local moveX, moveY = 0, 0
    if floor(flags / 2) % 2 == 1 then
      local mx, my
      mx, pos = readZigZag(data, pos)
      my, pos = readZigZag(data, pos)
      moveX, moveY = mx / AXIS_SCALE, my / AXIS_SCALE
    end
    local aimX, aimY = 0, 0
    if floor(flags / 4) % 2 == 1 then
      local ax, ay
      ax, pos = readZigZag(data, pos)
      ay, pos = readZigZag(data, pos)
      aimX, aimY = ax / AXIS_SCALE, ay / AXIS_SCALE
    end
    local taps = nil
    if floor(flags / 8) % 2 == 1 then
      local cnt = sbyte(data, pos)
      if not cnt then error("bin truncated taps") end
      pos = pos + 1
      taps = {}
      for i = 1, Actions.COUNT do taps[i] = 0 end
      for _ = 1, cnt do
        local idx, val = sbyte(data, pos, pos + 1)
        if not val or idx < 1 or idx > Actions.COUNT then error("bin bad tap entry") end
        pos = pos + 2
        taps[idx] = val
      end
    end
    if pos ~= #data + 1 then error("bin trailing input bytes") end
    return {
      t = "in",
      tick = tick,
      playerId = playerId,
      seq = seq,
      moveX = moveX,
      moveY = moveY,
      aimX = aimX,
      aimY = aimY,
      buttons = buttons,
      taps = taps,
    }
  end)
  if not ok then return nil, res end
  return res
end

-- ---------------------------------------------------- Encoder / Decoder ------

local function resetState(st)
  st.strList = {}
  st.strToId = {}
  st.slots = {}       -- dense array [1..M] of slot records
  st.keyToSlot = {}   -- ent.k -> slot index
  st.tick = 0
  st.time = 0
  st.inst = nil
  st.room = nil
  st.hud = nil
  st.names = nil
  st.app = nil
  st.ack = nil
end

function BinWire.newEncoder()
  local st = {}
  resetState(st)
  return st
end

function BinWire.newDecoder()
  local st = {}
  resetState(st)
  return st
end

-- Compact key encoding relative to room.inst:
--   0x01 + varU(num) : "<inst>:<num>"
--   0x02 + varU(num) : "<inst>:p<num>"
--   0x03 + varU(len) + raw : arbitrary fallback
local function encodeKey(out, n, key, inst)
  if inst then
    local prefix = tostring(inst) .. ":"
    local plen = #prefix
    if ssub(key, 1, plen) == prefix then
      local rest = ssub(key, plen + 1)
      if sbyte(rest, 1) == 112 then -- 'p'
        local num = tonumber(ssub(rest, 2))
        if num and num >= 0 and num == floor(num) and tostring(num) == ssub(rest, 2) then
          n = n + 1; out[n] = "\x02" .. encodeVarU(num)
          return n
        end
      else
        local num = tonumber(rest)
        if num and num >= 0 and num == floor(num) and tostring(num) == rest then
          n = n + 1; out[n] = "\x01" .. encodeVarU(num)
          return n
        end
      end
    end
  end
  n = n + 1; out[n] = "\x03" .. encodeVarU(#key) .. key
  return n
end

local function decodeKey(data, pos, inst)
  local mode = sbyte(data, pos)
  if not mode then error("bin truncated key") end
  pos = pos + 1
  if mode == 1 then
    local num
    num, pos = readVarU(data, pos)
    return tostring(inst or 0) .. ":" .. tostring(num), pos
  end
  if mode == 2 then
    local num
    num, pos = readVarU(data, pos)
    return tostring(inst or 0) .. ":p" .. tostring(num), pos
  end
  if mode == 3 then
    local len
    len, pos = readVarU(data, pos)
    local finish = pos + len - 1
    if finish > #data then error("bin truncated raw key") end
    return ssub(data, pos, finish), finish + 1
  end
  error("bin bad key mode")
end

-- Write a spawned entity (or keyframe entity) using canonical slot state.
-- If includeDisp is true (keyframe sync for a mid-room joiner), also embeds
-- the entity's current (dx, dy) prediction velocity so the joiner's decoder
-- matches the canonical encoder bit-for-bit on the very next delta tick.
local function writeSpawnEntity(enc, out, n, slot, pendingStrings, inst, includeDisp)
  n = encodeKey(out, n, slot.k, inst)
  local clsId = CLS_TO_ID[slot.c] or 0
  local hasId = slot.id ~= nil
  local hasN = slot.n ~= nil
  local hasSub = slot.sub ~= nil
  local hasS = slot.s ~= nil
  local hasO = slot.o ~= nil
  local hasPos = slot.qx ~= nil and slot.qy ~= nil
  local hasA = slot.qa ~= nil
  local hasHp = slot.hp ~= nil or slot.mhp ~= nil or slot.al ~= nil
  local m1 = (hasId and 1 or 0) + (hasN and 2 or 0) + (hasSub and 4 or 0) + (hasS and 8 or 0)
    + (hasO and 16 or 0) + (hasPos and 32 or 0) + (hasA and 64 or 0) + (hasHp and 128 or 0)

  local hasSt = slot.st ~= nil
  local hasTp = slot.tp ~= nil
  local hasHitT = slot.hitT ~= nil
  local hasVisSc = slot.vis ~= nil or slot.sc ~= nil
  local hasAct = slot.act ~= nil
  local hasVel = slot.vx ~= nil or slot.vy ~= nil
  local hasExtra = slot.extra ~= nil
  local hasDisp = includeDisp and ((slot.dx or 0) ~= 0 or (slot.dy or 0) ~= 0)
  local m2 = (hasSt and 1 or 0) + (hasTp and 2 or 0) + (hasHitT and 4 or 0) + (hasVisSc and 8 or 0)
    + (hasAct and 16 or 0) + (hasVel and 32 or 0) + (hasExtra and 64 or 0) + (hasDisp and 128 or 0)

  n = n + 1; out[n] = schar(clsId, m1, m2)
  if hasId then n = n + 1; out[n] = encodeVarU(slot.id) end
  if hasN then n = n + 1; out[n] = encodeVarU(internString(enc, slot.n, pendingStrings)) end
  if hasSub then n = n + 1; out[n] = schar(SUB_TO_ID[slot.sub] or 0) end
  if hasS then n = n + 1; out[n] = schar(slot.s) end
  if hasO then n = n + 1; out[n] = encodeVarU(internString(enc, slot.o, pendingStrings)) end
  if hasPos then
    n = n + 1; out[n] = encodeZigZag(slot.qx) .. encodeZigZag(slot.qy)
  end
  if hasA then
    n = n + 1; out[n] = encodeVarU(slot.qa)
  end
  if hasHp then
    local hflags = (slot.hp ~= nil and 1 or 0) + (slot.mhp ~= nil and 2 or 0)
      + (slot.al == true and 4 or (slot.al == false and 8 or 0))
    n = n + 1; out[n] = schar(hflags)
    if slot.hp ~= nil then n = encodeInto(slot.hp, out, n) end
    if slot.mhp ~= nil then n = encodeInto(slot.mhp, out, n) end
  end
  if hasSt then n = n + 1; out[n] = schar(ST_TO_ID[slot.st] or 0) end
  if hasTp then n = n + 1; out[n] = encodeVarU(slot.tp) end
  if hasHitT then n = n + 1; out[n] = encodeVarU(slot.hitT) end
  if hasVisSc then
    local vf = (slot.vis ~= nil and 1 or 0) + (slot.sc ~= nil and 2 or 0)
    n = n + 1; out[n] = schar(vf)
    if slot.vis ~= nil then n = encodeInto(slot.vis, out, n) end
    if slot.sc ~= nil then n = encodeInto(slot.sc, out, n) end
  end
  if hasAct then
    local wId = internString(enc, slot.act.w, pendingStrings)
    local phId = ACT_PH_TO_ID[slot.act.ph] or 0
    n = n + 1; out[n] = encodeVarU(wId) .. schar(phId) .. encodeVarU(slot.act.t0)
  end
  if hasVel then
    n = n + 1
    out[n] = encodeZigZag(floor((slot.vx or 0) + 0.5)) .. encodeZigZag(floor((slot.vy or 0) + 0.5))
  end
  if hasExtra then
    n = encodeInto(slot.extra, out, n)
  end
  if hasDisp then
    n = n + 1; out[n] = encodeZigZag(slot.dx or 0) .. encodeZigZag(slot.dy or 0)
  end
  return n
end

local function readSpawnEntity(dec, data, pos, inst)
  local k
  k, pos = decodeKey(data, pos, inst)
  local clsId, m1, m2 = sbyte(data, pos, pos + 2)
  if not m2 then error("bin truncated spawn entity") end
  pos = pos + 3
  local cls = ID_TO_CLS[clsId]
  if not cls then error("bin bad entity class") end
  local slot = { k = k, c = cls, dx = 0, dy = 0 }

  if m1 % 2 >= 1 then slot.id, pos = readVarU(data, pos) end
  if floor(m1 / 2) % 2 == 1 then
    local nid; nid, pos = readVarU(data, pos); slot.n = getString(dec, nid)
  end
  if floor(m1 / 4) % 2 == 1 then
    local sid = sbyte(data, pos); if not sid then error("bin truncated sub") end
    pos = pos + 1; slot.sub = ID_TO_SUB[sid]
  end
  if floor(m1 / 8) % 2 == 1 then
    local seat = sbyte(data, pos); if not seat then error("bin truncated seat") end
    pos = pos + 1; slot.s = seat
  end
  if floor(m1 / 16) % 2 == 1 then
    local oid; oid, pos = readVarU(data, pos); slot.o = getString(dec, oid)
  end
  if floor(m1 / 32) % 2 == 1 then
    slot.qx, pos = readZigZag(data, pos)
    slot.qy, pos = readZigZag(data, pos)
  end
  if floor(m1 / 64) % 2 == 1 then
    slot.qa, pos = readVarU(data, pos)
  end
  if floor(m1 / 128) % 2 == 1 then
    local hf = sbyte(data, pos); if not hf then error("bin truncated hp") end
    pos = pos + 1
    if hf % 2 >= 1 then slot.hp, pos = decodeAt(data, pos, 1) end
    if floor(hf / 2) % 2 == 1 then slot.mhp, pos = decodeAt(data, pos, 1) end
    if floor(hf / 4) % 2 == 1 then slot.al = true
    elseif floor(hf / 8) % 2 == 1 then slot.al = false end
  end

  if m2 % 2 >= 1 then
    local stid = sbyte(data, pos); if not stid then error("bin truncated st") end
    pos = pos + 1; slot.st = ID_TO_ST[stid]
  end
  if floor(m2 / 2) % 2 == 1 then slot.tp, pos = readVarU(data, pos) end
  if floor(m2 / 4) % 2 == 1 then slot.hitT, pos = readVarU(data, pos) end
  if floor(m2 / 8) % 2 == 1 then
    local vf = sbyte(data, pos); if not vf then error("bin truncated vis/sc") end
    pos = pos + 1
    if vf % 2 >= 1 then slot.vis, pos = decodeAt(data, pos, 1) end
    if floor(vf / 2) % 2 == 1 then slot.sc, pos = decodeAt(data, pos, 1) end
  end
  if floor(m2 / 16) % 2 == 1 then
    local wid, phid, t0
    wid, pos = readVarU(data, pos)
    phid = sbyte(data, pos); if not phid then error("bin truncated act") end
    pos = pos + 1
    t0, pos = readVarU(data, pos)
    slot.act = { w = getString(dec, wid), ph = ID_TO_ACT_PH[phid], t0 = t0 }
  end
  if floor(m2 / 32) % 2 == 1 then
    slot.vx, pos = readZigZag(data, pos)
    slot.vy, pos = readZigZag(data, pos)
  end
  if floor(m2 / 64) % 2 == 1 then
    slot.extra, pos = decodeAt(data, pos, 1)
  end
  if floor(m2 / 128) % 2 == 1 then
    slot.dx, pos = readZigZag(data, pos)
    slot.dy, pos = readZigZag(data, pos)
  end
  return slot, pos
end

local function makeSlotFromEnt(e)
  return {
    k = e.k, c = e.c, id = e.id, n = e.n, sub = e.sub, s = e.s, o = e.o,
    qx = qHalf(e.x), qy = qHalf(e.y), qa = qAngle(e.a),
    dx = 0, dy = 0,
    hp = e.hp, mhp = e.mhp, al = e.al, st = e.st,
    tp = e.tp, hitT = e.hitT, vis = e.vis, sc = e.sc,
    act = e.act and { w = e.act.w, ph = e.act.ph, t0 = e.act.t0 } or nil,
    vx = e.vx, vy = e.vy,
    extra = extractExtras(e),
  }
end

local function materializeEnt(slot)
  local e = {
    k = slot.k, c = slot.c, id = slot.id, n = slot.n, sub = slot.sub, s = slot.s, o = slot.o,
    x = slot.qx ~= nil and (slot.qx * 0.5) or nil,
    y = slot.qy ~= nil and (slot.qy * 0.5) or nil,
    a = slot.qa ~= nil and (slot.qa * 0.5) or nil,
    vx = slot.vx, vy = slot.vy,
    hp = slot.hp, mhp = slot.mhp, al = slot.al, st = slot.st,
    tp = slot.tp, hitT = slot.hitT, vis = slot.vis, sc = slot.sc,
    act = slot.act and { w = slot.act.w, ph = slot.act.ph, t0 = slot.act.t0 } or nil,
  }
  if slot.extra then
    for k, v in pairs(slot.extra) do e[k] = copyValue(v) end
  end
  return e
end

local function writeAckDelta(out, n, ack, prevAck, isDelta)
  local len = #ack
  n = n + 1; out[n] = schar(len)
  if not isDelta or not prevAck or #prevAck ~= len then
    for i = 1, len do
      n = n + 1; out[n] = encodeVarU(ack[i] or 0)
    end
  else
    for i = 1, len do
      n = n + 1; out[n] = encodeZigZag((ack[i] or 0) - (prevAck[i] or 0))
    end
  end
  return n
end

local function readAckDelta(data, pos, prevAck, isDelta)
  local len = sbyte(data, pos)
  if not len then error("bin truncated ack") end
  pos = pos + 1
  local ack = {}
  if not isDelta or not prevAck or #prevAck ~= len then
    for i = 1, len do ack[i], pos = readVarU(data, pos) end
  else
    for i = 1, len do
      local d; d, pos = readZigZag(data, pos)
      ack[i] = (prevAck[i] or 0) + d
    end
  end
  return ack, pos
end

-- Emit a self-contained keyframe representing the encoder's CURRENT canonical
-- state (including strings 1..strLimit in enc.strList and all slots with dx, dy).
-- Passing strLimit = #strList right after encodeSnap ensures any strings added
-- later by encodeEv2 on the same tick are delivered once by BIN_EV, keeping
-- mid-room joiners' String Tables bit-for-bit identical to existing peers.
function BinWire.encodeCurrentKeyframe(enc, strLimit)
  local strCount = strLimit or #enc.strList
  local out = {}
  local hasRoom = enc.room ~= nil
  local hasHud = enc.hud ~= nil
  local hasNames = enc.names ~= nil
  local hasApp = enc.app ~= nil
  local hasAck = enc.ack ~= nil
  local hasStr = strCount > 0
  local flags = (hasRoom and 2 or 0) + (hasHud and 4 or 0) + (hasNames and 8 or 0)
    + (hasApp and 16 or 0) + (hasAck and 32 or 0) + (hasStr and 128 or 0)

  local n = 1
  out[1] = schar(BinWire.TAG_SNAP, flags) .. encodeVarU(enc.tick) .. encodeF64(enc.time)
  if hasStr then
    n = writeNewStrings(out, n, enc.strList, strCount)
  end
  if hasRoom then n = encodeInto(enc.room, out, n) end
  if hasHud then n = encodeInto(enc.hud, out, n) end
  if hasNames then n = encodeInto(enc.names, out, n) end
  if hasApp then n = encodeInto(enc.app, out, n) end
  if hasAck then n = writeAckDelta(out, n, enc.ack, nil, false) end

  local dummyPending = {}
  local slots = enc.slots
  n = n + 1; out[n] = encodeVarU(#slots)
  for i = 1, #slots do
    n = writeSpawnEntity(enc, out, n, slots[i], dummyPending, enc.inst, true)
  end
  return tconcat(out)
end

-- Advance canonical encoder state with `snap` and return the L2 encoded bytes
-- (keyframe on first snap / room instance change / tick regression, delta otherwise).
-- Also returns `isKeyframe` and `baseTick`.
function BinWire.encodeSnap(enc, snap, forceKeyframe)
  local inst = snap.room and snap.room.inst or nil
  local canDelta = (not forceKeyframe)
    and enc.tick > 0
    and snap.tick > enc.tick
    and snap.time >= enc.time
    and inst == enc.inst

  if not canDelta then
    resetState(enc)
    enc.tick = snap.tick
    enc.time = snap.time
    enc.inst = inst
    enc.room = snap.room and copyValue(snap.room) or nil
    enc.hud = snap.hud and copyValue(snap.hud) or nil
    enc.names = snap.names and copyValue(snap.names) or nil
    enc.app = snap.app and copyValue(snap.app) or nil
    enc.ack = snap.ack and copyValue(snap.ack) or nil

    local ents = snap.ents or {}
    local pendingStrings = {}
    -- First pass: populate slots & intern all strings so strList is complete in header
    for i = 1, #ents do
      local slot = makeSlotFromEnt(ents[i])
      enc.slots[i] = slot
      enc.keyToSlot[slot.k] = i
      if slot.n then internString(enc, slot.n, pendingStrings) end
      if slot.o then internString(enc, slot.o, pendingStrings) end
      if slot.act and slot.act.w then internString(enc, slot.act.w, pendingStrings) end
    end
    return BinWire.encodeCurrentKeyframe(enc), true, 0, #enc.strList > 0
  end

  -- ---------------------------- DELTA PATH (L2) -----------------------------
  local baseTick = enc.tick
  local baseTime = enc.time
  local dt = snap.time - baseTime
  local ents = snap.ents or {}
  local presentByKey = {}
  for i = 1, #ents do presentByKey[ents[i].k] = ents[i] end

  -- 1. Despawns (walk existing slots; build compact surviving array)
  local despawns = {}
  local surviving = {}
  local newKeyToSlot = {}
  local oldSlots = enc.slots
  for i = 1, #oldSlots do
    local slot = oldSlots[i]
    if presentByKey[slot.k] then
      local idx = #surviving + 1
      surviving[idx] = slot
      newKeyToSlot[slot.k] = idx
    else
      despawns[#despawns + 1] = i
    end
  end

  -- 2. Spawns (entities not in oldSlots)
  local spawns = {}
  for i = 1, #ents do
    local e = ents[i]
    if not newKeyToSlot[e.k] then
      local slot = makeSlotFromEnt(e)
      spawns[#spawns + 1] = slot
    end
  end

  local pendingStrings = {}

  -- 3. Encode surviving entity deltas & build Presence Bitmap
  local survCount = #surviving
  local bitmapLen = floor((survCount + 7) / 8)
  local bitmapBytes = {}
  for i = 1, bitmapLen do bitmapBytes[i] = 0 end

  local deltaChunks = {}
  local dn = 0

  for i = 1, survCount do
    local slot = surviving[i]
    local e = presentByKey[slot.k]
    local newQx, newQy = qHalf(e.x), qHalf(e.y)
    local newQa = qAngle(e.a)
    local newExtra = extractExtras(e)

    -- 2nd-order linear prediction: pred = prev + prevDisp
    local predX = slot.qx ~= nil and (slot.qx + (slot.dx or 0)) or nil
    local predY = slot.qy ~= nil and (slot.qy + (slot.dy or 0)) or nil

    local posDirty = (newQx ~= predX) or (newQy ~= predY)
    local angDirty = (newQa ~= slot.qa)
    local hpDirty = (e.hp ~= slot.hp) or (e.mhp ~= slot.mhp) or (e.al ~= slot.al)
    local stDirty = (e.st ~= slot.st) or (e.vis ~= slot.vis) or (e.sc ~= slot.sc)
    local actTpDirty = (e.tp ~= slot.tp) or (e.hitT ~= slot.hitT) or (not shallowTableEq(e.act, slot.act))
    local extraDirty = not shallowTableEq(newExtra, slot.extra)

    -- Reconstructed velocity check: hero/unit (vx, vy) is 0-byte derived from
    -- (x - prevX)/dt unless synthetic/teleported differs by > 2 px/s.
    local tpChanged = e.tp ~= slot.tp
    local prevQx, prevQy = slot.qx, slot.qy
    local derivedVx, derivedVy = nil, nil
    if (slot.c == "hero" or slot.c == "unit") and dt > 0 and not tpChanged and prevQx ~= nil and newQx ~= nil then
      derivedVx = floor(((newQx - prevQx) * 0.5) / dt + 0.5)
      derivedVy = floor(((newQy - prevQy) * 0.5) / dt + 0.5)
    end
    local velDirty = false
    if e.vx ~= nil or e.vy ~= nil then
      if derivedVx == nil or abs((e.vx or 0) - derivedVx) > 2 or abs((e.vy or 0) - derivedVy) > 2 then
        velDirty = true
      end
    elseif derivedVx ~= nil then
      -- Entity explicitly omitted vx/vy even though it moved
      velDirty = true
    end

    if posDirty or angDirty or hpDirty or stDirty or actTpDirty or extraDirty or velDirty then
      -- Set presence bitmap bit for slot i
      local byteIdx = floor((i - 1) / 8) + 1
      local bitVal = 2 ^ ((i - 1) % 8)
      bitmapBytes[byteIdx] = bitmapBytes[byteIdx] + bitVal

      local emask = (posDirty and 1 or 0) + (angDirty and 2 or 0) + (hpDirty and 4 or 0)
        + (stDirty and 8 or 0) + (actTpDirty and 16 or 0) + (velDirty and 32 or 0) + (extraDirty and 64 or 0)
      dn = dn + 1; deltaChunks[dn] = schar(emask)

      if posDirty then
        if newQx ~= nil and predX ~= nil then
          dn = dn + 1; deltaChunks[dn] = "\x01" .. encodeZigZag(newQx - predX) .. encodeZigZag(newQy - predY)
        elseif newQx ~= nil then
          dn = dn + 1; deltaChunks[dn] = "\x02" .. encodeZigZag(newQx) .. encodeZigZag(newQy)
        else
          dn = dn + 1; deltaChunks[dn] = "\x00"
        end
      end
      if angDirty then
        if newQa ~= nil and slot.qa ~= nil then
          local da = (newQa - slot.qa + 360) % 720 - 360
          dn = dn + 1; deltaChunks[dn] = "\x01" .. encodeZigZag(da)
        elseif newQa ~= nil then
          dn = dn + 1; deltaChunks[dn] = "\x02" .. encodeVarU(newQa)
        else
          dn = dn + 1; deltaChunks[dn] = "\x00"
        end
      end
      if hpDirty then
        local hf = (e.hp ~= slot.hp and 1 or 0) + (e.mhp ~= slot.mhp and 2 or 0)
          + (e.al ~= slot.al and 4 or 0) + (e.al == true and 8 or (e.al == false and 16 or 0))
        dn = dn + 1; deltaChunks[dn] = schar(hf)
        if e.hp ~= slot.hp then
          if type(e.hp) == "number" and type(slot.hp) == "number" and e.hp == floor(e.hp) and slot.hp == floor(slot.hp) then
            dn = dn + 1; deltaChunks[dn] = "\x01" .. encodeZigZag(e.hp - slot.hp)
          else
            dn = dn + 1; deltaChunks[dn] = "\x02"
            dn = encodeInto(e.hp, deltaChunks, dn)
          end
        end
        if e.mhp ~= slot.mhp then dn = encodeInto(e.mhp, deltaChunks, dn) end
      end
      if stDirty then
        local sf = (e.st ~= slot.st and 1 or 0) + (e.vis ~= slot.vis and 2 or 0) + (e.sc ~= slot.sc and 4 or 0)
        dn = dn + 1; deltaChunks[dn] = schar(sf)
        if e.st ~= slot.st then dn = dn + 1; deltaChunks[dn] = schar(ST_TO_ID[e.st] or 0) end
        if e.vis ~= slot.vis then dn = encodeInto(e.vis, deltaChunks, dn) end
        if e.sc ~= slot.sc then dn = encodeInto(e.sc, deltaChunks, dn) end
      end
      if actTpDirty then
        local af = (e.tp ~= slot.tp and 1 or 0) + (e.hitT ~= slot.hitT and 2 or 0)
          + ((not shallowTableEq(e.act, slot.act)) and 4 or 0) + (e.act ~= nil and 8 or 0)
        dn = dn + 1; deltaChunks[dn] = schar(af)
        if e.tp ~= slot.tp then dn = dn + 1; deltaChunks[dn] = encodeVarU(e.tp or 0) end
        if e.hitT ~= slot.hitT then dn = dn + 1; deltaChunks[dn] = encodeVarU(e.hitT or 0) end
        if not shallowTableEq(e.act, slot.act) and e.act ~= nil then
          local wid = internString(enc, e.act.w, pendingStrings)
          dn = dn + 1; deltaChunks[dn] = encodeVarU(wid) .. schar(ACT_PH_TO_ID[e.act.ph] or 0) .. encodeVarU(e.act.t0)
        end
      end
      if velDirty then
        if e.vx == nil and e.vy == nil then
          dn = dn + 1; deltaChunks[dn] = "\x00"
        else
          dn = dn + 1
          deltaChunks[dn] = "\x01" .. encodeZigZag(floor((e.vx or 0) + 0.5)) .. encodeZigZag(floor((e.vy or 0) + 0.5))
        end
      end
      if extraDirty then
        dn = encodeInto(newExtra, deltaChunks, dn)
      end
    end

    -- Advance canonical slot state identically to decoder
    if prevQx ~= nil and newQx ~= nil then
      slot.dx, slot.dy = newQx - prevQx, newQy - prevQy
    else
      slot.dx, slot.dy = 0, 0
    end
    slot.qx, slot.qy, slot.qa = newQx, newQy, newQa
    slot.hp, slot.mhp, slot.al = e.hp, e.mhp, e.al
    slot.st, slot.vis, slot.sc = e.st, e.vis, e.sc
    slot.tp, slot.hitT = e.tp, e.hitT
    slot.act = e.act and { w = e.act.w, ph = e.act.ph, t0 = e.act.t0 } or nil
    slot.vx = velDirty and e.vx or derivedVx
    slot.vy = velDirty and e.vy or derivedVy
    slot.extra = newExtra
  end

  -- 4. Append spawns to canonical slots & encode them
  local spawnChunks = {}
  local sn = 0
  for i = 1, #spawns do
    local slot = spawns[i]
    local idx = #surviving + 1
    surviving[idx] = slot
    newKeyToSlot[slot.k] = idx
    sn = writeSpawnEntity(enc, spawnChunks, sn, slot, pendingStrings, inst, false)
  end
  enc.slots = surviving
  enc.keyToSlot = newKeyToSlot

  -- 5. Check frame-level metadata changes
  local roomChanged = not shallowTableEq(snap.room, enc.room)
  local hudChanged = not shallowTableEq(snap.hud, enc.hud)
  local namesChanged = not shallowTableEq(snap.names, enc.names)
  local appChanged = not shallowTableEq(snap.app, enc.app)
  local ackChanged = not shallowTableEq(snap.ack, enc.ack)
  local hasNewStr = #pendingStrings > 0

  -- 6. Assemble header + body
  local flags = 1 -- bit 0: isDelta
    + (roomChanged and 2 or 0) + (hudChanged and 4 or 0) + (namesChanged and 8 or 0)
    + (appChanged and 16 or 0) + (ackChanged and 32 or 0) + (hasNewStr and 128 or 0)

  local out = {}
  local n = 1
  local dtUs = floor(dt * 1000000 + 0.5)
  local exactUs = abs(dt - dtUs * 1e-6) <= 1e-9
  out[1] = schar(BinWire.TAG_SNAP, flags)
    .. encodeVarU(snap.tick - baseTick)
    .. encodeVarU(baseTick)
    .. (exactUs and ("\x01" .. encodeZigZag(dtUs)) or ("\x02" .. encodeF64(snap.time)))

  if hasNewStr then n = writeNewStrings(out, n, pendingStrings) end
  if roomChanged then n = encodeInto(snap.room, out, n); enc.room = snap.room and copyValue(snap.room) or nil end
  if hudChanged then n = encodeInto(snap.hud, out, n); enc.hud = snap.hud and copyValue(snap.hud) or nil end
  if namesChanged then n = encodeInto(snap.names, out, n); enc.names = snap.names and copyValue(snap.names) or nil end
  if appChanged then n = encodeInto(snap.app, out, n); enc.app = snap.app and copyValue(snap.app) or nil end
  if ackChanged then
    n = writeAckDelta(out, n, snap.ack, enc.ack, true)
    enc.ack = snap.ack and copyValue(snap.ack) or nil
  end

  -- Despawns (delta-coded ascending indices)
  n = n + 1; out[n] = encodeVarU(#despawns)
  local prevDesp = 0
  for i = 1, #despawns do
    n = n + 1; out[n] = encodeVarU(despawns[i] - prevDesp)
    prevDesp = despawns[i]
  end

  -- Presence bitmap + dirty entity deltas
  if bitmapLen > 0 then
    n = n + 1; out[n] = schar(table.unpack(bitmapBytes, 1, bitmapLen))
  end
  if dn > 0 then
    n = n + 1; out[n] = tconcat(deltaChunks, "", 1, dn)
  end

  -- Spawns
  n = n + 1; out[n] = encodeVarU(#spawns)
  if sn > 0 then
    n = n + 1; out[n] = tconcat(spawnChunks, "", 1, sn)
  end

  enc.tick = snap.tick
  enc.time = snap.time
  return tconcat(out), false, baseTick, hasNewStr
end

-- O(1) splice of per-peer `own` payload onto already-encoded BIN_SNAP bytes
-- without re-encoding the world snapshot for each player.
function BinWire.appendOwn(baseBytes, own)
  if type(baseBytes) ~= "string" or #baseBytes < 2 or sbyte(baseBytes, 1) ~= BinWire.TAG_SNAP then
    return nil
  end
  local flags = sbyte(baseBytes, 2)
  if floor(flags / 64) % 2 == 1 then return nil end -- already has own
  return schar(BinWire.TAG_SNAP, flags + 64) .. ssub(baseBytes, 3) .. Codec.encode(own)
end

-- Decode BIN_SNAP back into a standard snap2 table validated by Messages.validSnap2.
function BinWire.decodeSnap(dec, data)
  if type(data) ~= "string" or #data < 4 or sbyte(data, 1) ~= BinWire.TAG_SNAP then
    return nil, "bin bad snap header"
  end
  local ok, res = pcall(function()
    local flags = sbyte(data, 2)
    local isDelta = flags % 2 == 1
    local hasRoom = floor(flags / 2) % 2 == 1
    local hasHud = floor(flags / 4) % 2 == 1
    local hasNames = floor(flags / 8) % 2 == 1
    local hasApp = floor(flags / 16) % 2 == 1
    local hasAck = floor(flags / 32) % 2 == 1
    local hasOwn = floor(flags / 64) % 2 == 1
    local hasStr = floor(flags / 128) % 2 == 1

    local pos = 3
    if not isDelta then
      resetState(dec)
      local tick, time
      tick, pos = readVarU(data, pos)
      time, pos = readF64(data, pos)
      if hasStr then pos = readNewStrings(dec, data, pos) end
      if hasRoom then dec.room, pos = decodeAt(data, pos, 1) end
      if hasHud then dec.hud, pos = decodeAt(data, pos, 1) end
      if hasNames then dec.names, pos = decodeAt(data, pos, 1) end
      if hasApp then dec.app, pos = decodeAt(data, pos, 1) end
      if hasAck then dec.ack, pos = readAckDelta(data, pos, nil, false) end
      dec.inst = dec.room and dec.room.inst or nil

      local count
      count, pos = readVarU(data, pos)
      if count > 4096 then error("bin entity count overflow") end
      local ents = {}
      for i = 1, count do
        local slot
        slot, pos = readSpawnEntity(dec, data, pos, dec.inst)
        dec.slots[i] = slot
        dec.keyToSlot[slot.k] = i
        ents[i] = materializeEnt(slot)
      end

      local own = nil
      if hasOwn then own, pos = decodeAt(data, pos, 1) end
      if pos ~= #data + 1 then error("bin trailing keyframe bytes") end

      dec.tick, dec.time = tick, time
      return {
        t = "snap2", v = 2, tick = tick, time = time,
        room = copyValue(dec.room), ack = copyValue(dec.ack or {}),
        ents = ents, hud = copyValue(dec.hud or {}),
        names = dec.names and copyValue(dec.names) or nil,
        app = dec.app and copyValue(dec.app) or nil,
        own = own,
      }
    end

    -- ---------------------------- DELTA DECODE ------------------------------
    local tickDelta, baseTick
    tickDelta, pos = readVarU(data, pos)
    baseTick, pos = readVarU(data, pos)
    if baseTick ~= dec.tick then
      error("bin delta base mismatch: got " .. tostring(baseTick) .. " expected " .. tostring(dec.tick))
    end
    local tick = baseTick + tickDelta
    local timeMode = sbyte(data, pos)
    if not timeMode then error("bin truncated time mode") end
    pos = pos + 1
    local time
    if timeMode == 1 then
      local dtUs
      dtUs, pos = readZigZag(data, pos)
      time = dec.time + dtUs * 1e-6
    elseif timeMode == 2 then
      time, pos = readF64(data, pos)
    else
      error("bin bad time mode")
    end
    local dt = time - dec.time

    if hasStr then pos = readNewStrings(dec, data, pos) end
    if hasRoom then dec.room, pos = decodeAt(data, pos, 1) end
    if hasHud then dec.hud, pos = decodeAt(data, pos, 1) end
    if hasNames then dec.names, pos = decodeAt(data, pos, 1) end
    if hasApp then dec.app, pos = decodeAt(data, pos, 1) end
    if hasAck then dec.ack, pos = readAckDelta(data, pos, dec.ack, true) end
    dec.inst = dec.room and dec.room.inst or nil

    -- Despawns
    local despCount
    despCount, pos = readVarU(data, pos)
    local removed = {}
    local prevDesp = 0
    for _ = 1, despCount do
      local d; d, pos = readVarU(data, pos)
      prevDesp = prevDesp + d
      removed[prevDesp] = true
    end
    local surviving = {}
    local newKeyToSlot = {}
    for i = 1, #dec.slots do
      if not removed[i] then
        local idx = #surviving + 1
        local slot = dec.slots[i]
        surviving[idx] = slot
        newKeyToSlot[slot.k] = idx
      end
    end

    local survCount = #surviving
    local bitmapLen = floor((survCount + 7) / 8)
    if pos + bitmapLen - 1 > #data then error("bin truncated bitmap") end
    local bmStart = pos
    pos = pos + bitmapLen

    local ents = {}
    for i = 1, survCount do
      local slot = surviving[i]
      local prevQx, prevQy = slot.qx, slot.qy
      local prevTp = slot.tp
      local bmByte = sbyte(data, bmStart + floor((i - 1) / 8))
      local isDirty = floor(bmByte / (2 ^ ((i - 1) % 8))) % 2 == 1
      local velExplicit = false

      if not isDirty then
        -- Unchanged / constant-velocity predicted entity (0 wire bytes!)
        if slot.qx ~= nil then
          slot.qx = slot.qx + (slot.dx or 0)
          slot.qy = slot.qy + (slot.dy or 0)
        end
      else
        local emask = sbyte(data, pos)
        if not emask then error("bin truncated emask") end
        pos = pos + 1
        local posDirty = emask % 2 == 1
        local angDirty = floor(emask / 2) % 2 == 1
        local hpDirty = floor(emask / 4) % 2 == 1
        local stDirty = floor(emask / 8) % 2 == 1
        local actTpDirty = floor(emask / 16) % 2 == 1
        local velDirty = floor(emask / 32) % 2 == 1
        local extraDirty = floor(emask / 64) % 2 == 1

        if posDirty then
          local pm = sbyte(data, pos); if not pm then error("bin truncated pos mode") end
          pos = pos + 1
          if pm == 1 then
            local ex, ey
            ex, pos = readZigZag(data, pos)
            ey, pos = readZigZag(data, pos)
            local predX = (slot.qx or 0) + (slot.dx or 0)
            local predY = (slot.qy or 0) + (slot.dy or 0)
            slot.qx, slot.qy = predX + ex, predY + ey
          elseif pm == 2 then
            slot.qx, pos = readZigZag(data, pos)
            slot.qy, pos = readZigZag(data, pos)
          elseif pm == 0 then
            slot.qx, slot.qy = nil, nil
          else
            error("bin bad pos mode")
          end
        elseif slot.qx ~= nil then
          slot.qx = slot.qx + (slot.dx or 0)
          slot.qy = slot.qy + (slot.dy or 0)
        end

        if angDirty then
          local am = sbyte(data, pos); if not am then error("bin truncated angle mode") end
          pos = pos + 1
          if am == 1 then
            local da; da, pos = readZigZag(data, pos)
            slot.qa = ((slot.qa or 0) + da) % 720
          elseif am == 2 then
            slot.qa, pos = readVarU(data, pos)
          elseif am == 0 then
            slot.qa = nil
          else
            error("bin bad angle mode")
          end
        end

        if hpDirty then
          local hf = sbyte(data, pos); if not hf then error("bin truncated hp flags") end
          pos = pos + 1
          if hf % 2 >= 1 then
            local hm = sbyte(data, pos); if not hm then error("bin truncated hp mode") end
            pos = pos + 1
            if hm == 1 then
              local dhp; dhp, pos = readZigZag(data, pos)
              slot.hp = (slot.hp or 0) + dhp
            elseif hm == 2 then
              slot.hp, pos = decodeAt(data, pos, 1)
            else
              error("bin bad hp mode")
            end
          end
          if floor(hf / 2) % 2 == 1 then slot.mhp, pos = decodeAt(data, pos, 1) end
          if floor(hf / 4) % 2 == 1 then
            if floor(hf / 8) % 2 == 1 then slot.al = true
            elseif floor(hf / 16) % 2 == 1 then slot.al = false
            else slot.al = nil end
          end
        end

        if stDirty then
          local sf = sbyte(data, pos); if not sf then error("bin truncated st flags") end
          pos = pos + 1
          if sf % 2 >= 1 then
            local sid = sbyte(data, pos); if not sid then error("bin truncated st") end
            pos = pos + 1; slot.st = ID_TO_ST[sid]
          end
          if floor(sf / 2) % 2 == 1 then slot.vis, pos = decodeAt(data, pos, 1) end
          if floor(sf / 4) % 2 == 1 then slot.sc, pos = decodeAt(data, pos, 1) end
        end

        if actTpDirty then
          local af = sbyte(data, pos); if not af then error("bin truncated act/tp flags") end
          pos = pos + 1
          if af % 2 >= 1 then
            local tp; tp, pos = readVarU(data, pos)
            slot.tp = tp > 0 and tp or nil
          end
          if floor(af / 2) % 2 == 1 then
            local ht; ht, pos = readVarU(data, pos)
            slot.hitT = ht > 0 and ht or nil
          end
          if floor(af / 4) % 2 == 1 then
            if floor(af / 8) % 2 == 1 then
              local wid, phid, t0
              wid, pos = readVarU(data, pos)
              phid = sbyte(data, pos); if not phid then error("bin truncated act ph") end
              pos = pos + 1
              t0, pos = readVarU(data, pos)
              slot.act = { w = getString(dec, wid), ph = ID_TO_ACT_PH[phid], t0 = t0 }
            else
              slot.act = nil
            end
          end
        end

        if velDirty then
          velExplicit = true
          local vm = sbyte(data, pos); if not vm then error("bin truncated vel mode") end
          pos = pos + 1
          if vm == 0 then
            slot.vx, slot.vy = nil, nil
          elseif vm == 1 then
            slot.vx, pos = readZigZag(data, pos)
            slot.vy, pos = readZigZag(data, pos)
          else
            error("bin bad vel mode")
          end
        end

        if extraDirty then
          slot.extra, pos = decodeAt(data, pos, 1)
        end
      end

      -- Update linear prediction displacement & zero-byte velocity derivation
      if prevQx ~= nil and slot.qx ~= nil then
        slot.dx, slot.dy = slot.qx - prevQx, slot.qy - prevQy
      else
        slot.dx, slot.dy = 0, 0
      end
      if not velExplicit then
        if (slot.c == "hero" or slot.c == "unit") and dt > 0 and slot.tp == prevTp and prevQx ~= nil and slot.qx ~= nil then
          slot.vx = floor(((slot.qx - prevQx) * 0.5) / dt + 0.5)
          slot.vy = floor(((slot.qy - prevQy) * 0.5) / dt + 0.5)
        else
          slot.vx, slot.vy = nil, nil
        end
      end
      ents[i] = materializeEnt(slot)
    end

    -- Spawns
    local spawnCount
    spawnCount, pos = readVarU(data, pos)
    if survCount + spawnCount > 4096 then error("bin spawn count overflow") end
    for _ = 1, spawnCount do
      local slot
      slot, pos = readSpawnEntity(dec, data, pos, dec.inst)
      local idx = #surviving + 1
      surviving[idx] = slot
      newKeyToSlot[slot.k] = idx
      ents[idx] = materializeEnt(slot)
    end
    dec.slots = surviving
    dec.keyToSlot = newKeyToSlot

    local own = nil
    if hasOwn then own, pos = decodeAt(data, pos, 1) end
    if pos ~= #data + 1 then error("bin trailing delta bytes") end

    dec.tick, dec.time = tick, time
    return {
      t = "snap2", v = 2, tick = tick, time = time,
      room = copyValue(dec.room), ack = copyValue(dec.ack or {}),
      ents = ents, hud = copyValue(dec.hud or {}),
      names = dec.names and copyValue(dec.names) or nil,
      app = dec.app and copyValue(dec.app) or nil,
      own = own,
    }
  end)
  if not ok then return nil, res end
  return res
end

-- ---------------------------------------------------------- 0x03: BIN_EV -----

-- Compact binary encoding of ev2 batches sharing the encoder's String Table.
-- Common hot events (anim=1, fx=2, hit=3, proj=4) use schema-binary + String Table;
-- rare complex events (speech, pres, etc.) fall back cleanly to 0x00 + Codec TLV.
function BinWire.encodeEv2(enc, msg)
  local list = msg.list or {}
  local pendingStrings = {}
  local body = {}
  local bn = 0
  local inst = enc.inst

  for i = 1, #list do
    local ev = list[i]
    local k = ev.k
    if k == "anim" and ev.e and ev.clip then
      local flags = (ev.sp ~= nil and 1 or 0) + (ev.sr ~= nil and 2 or 0) + (ev.g ~= nil and 4 or 0)
      bn = bn + 1; body[bn] = schar(1, flags)
      bn = encodeKey(body, bn, ev.e, inst)
      bn = bn + 1; body[bn] = encodeVarU(internString(enc, ev.clip, pendingStrings))
      if ev.sp ~= nil then bn = encodeInto(ev.sp, body, bn) end
      if ev.sr ~= nil then bn = encodeInto(ev.sr, body, bn) end
      if ev.g ~= nil then bn = bn + 1; body[bn] = encodeVarU(internString(enc, ev.g, pendingStrings)) end
    elseif k == "fx" and FX_OP_TO_ID[ev.op] and ev.color == nil and ev.ox == nil and ev.oy == nil and ev.sc == nil and ev.sr == nil then
      local flags = (ev.e ~= nil and 1 or 0) + (ev.x ~= nil and 2 or 0) + (ev.name ~= nil and 4 or 0)
        + (ev.g ~= nil and 8 or 0) + (ev.val ~= nil and 16 or 0) + (ev.dur ~= nil and 32 or 0) + (ev.a ~= nil and 64 or 0)
      bn = bn + 1; body[bn] = schar(2, FX_OP_TO_ID[ev.op], flags)
      if ev.e ~= nil then bn = encodeKey(body, bn, ev.e, inst) end
      if ev.x ~= nil then bn = bn + 1; body[bn] = encodeZigZag(qHalf(ev.x)) .. encodeZigZag(qHalf(ev.y)) end
      if ev.name ~= nil then bn = bn + 1; body[bn] = encodeVarU(internString(enc, ev.name, pendingStrings)) end
      if ev.g ~= nil then bn = bn + 1; body[bn] = encodeVarU(internString(enc, ev.g, pendingStrings)) end
      if ev.val ~= nil then bn = encodeInto(ev.val, body, bn) end
      if ev.dur ~= nil then bn = encodeInto(ev.dur, body, bn) end
      if ev.a ~= nil then bn = bn + 1; body[bn] = encodeVarU(qAngle(ev.a)) end
    elseif k == "proj" and PROJ_OP_TO_ID[ev.op] and ev.k and ev.e and ev.br == nil and ev.sm == nil and ev.sc == nil then
      local flags = (ev.n ~= nil and 1 or 0) + (ev.o ~= nil and 2 or 0) + (ev.x ~= nil and 4 or 0)
        + (ev.a ~= nil and 8 or 0) + (ev.spd ~= nil and 16 or 0) + (ev.rng ~= nil and 32 or 0) + (ev.tgt ~= nil and 64 or 0)
      bn = bn + 1; body[bn] = schar(4, PROJ_OP_TO_ID[ev.op], flags)
      bn = encodeKey(body, bn, ev.e, inst)
      if ev.n ~= nil then bn = bn + 1; body[bn] = encodeVarU(internString(enc, ev.n, pendingStrings)) end
      if ev.o ~= nil then bn = encodeKey(body, bn, ev.o, inst) end
      if ev.x ~= nil then bn = bn + 1; body[bn] = encodeZigZag(qHalf(ev.x)) .. encodeZigZag(qHalf(ev.y)) end
      if ev.a ~= nil then bn = bn + 1; body[bn] = encodeVarU(qAngle(ev.a)) end
      if ev.spd ~= nil then bn = encodeInto(ev.spd, body, bn) end
      if ev.rng ~= nil then bn = encodeInto(ev.rng, body, bn) end
      if ev.tgt ~= nil then bn = encodeKey(body, bn, ev.tgt, inst) end
    else
      bn = bn + 1; body[bn] = "\x00"
      bn = encodeInto(ev, body, bn)
    end
  end

  local hasStr = #pendingStrings > 0
  local out = {}
  local n = 1
  out[1] = schar(BinWire.TAG_EV, hasStr and 1 or 0) .. encodeVarU(msg.tick or 0)
  if hasStr then n = writeNewStrings(out, n, pendingStrings) end
  n = n + 1; out[n] = encodeVarU(#list)
  if bn > 0 then n = n + 1; out[n] = tconcat(body, "", 1, bn) end
  return tconcat(out)
end

function BinWire.decodeEv2(dec, data)
  if type(data) ~= "string" or #data < 4 or sbyte(data, 1) ~= BinWire.TAG_EV then
    return nil, "bin bad ev header"
  end
  local ok, res = pcall(function()
    local flags = sbyte(data, 2)
    local pos = 3
    local tick
    tick, pos = readVarU(data, pos)
    if flags % 2 == 1 then pos = readNewStrings(dec, data, pos) end
    local count
    count, pos = readVarU(data, pos)
    if count > 4096 then error("bin ev count overflow") end
    local list = {}
    local inst = dec.inst
    for i = 1, count do
      local op = sbyte(data, pos)
      if not op then error("bin truncated ev op") end
      pos = pos + 1
      if op == 0 then
        list[i], pos = decodeAt(data, pos, 1)
      elseif op == 1 then
        local ef = sbyte(data, pos); if not ef then error("bin truncated anim") end
        pos = pos + 1
        local e, cid
        e, pos = decodeKey(data, pos, inst)
        cid, pos = readVarU(data, pos)
        local ev = { k = "anim", e = e, clip = getString(dec, cid) }
        if ef % 2 >= 1 then ev.sp, pos = decodeAt(data, pos, 1) end
        if floor(ef / 2) % 2 == 1 then ev.sr, pos = decodeAt(data, pos, 1) end
        if floor(ef / 4) % 2 == 1 then local gid; gid, pos = readVarU(data, pos); ev.g = getString(dec, gid) end
        list[i] = ev
      elseif op == 2 then
        local fop, ef = sbyte(data, pos, pos + 1)
        if not ef then error("bin truncated fx") end
        pos = pos + 2
        local ev = { k = "fx", op = ID_TO_FX_OP[fop] }
        if ef % 2 >= 1 then ev.e, pos = decodeKey(data, pos, inst) end
        if floor(ef / 2) % 2 == 1 then
          local qx, qy
          qx, pos = readZigZag(data, pos); qy, pos = readZigZag(data, pos)
          ev.x, ev.y = qx * 0.5, qy * 0.5
        end
        if floor(ef / 4) % 2 == 1 then local nid; nid, pos = readVarU(data, pos); ev.name = getString(dec, nid) end
        if floor(ef / 8) % 2 == 1 then local gid; gid, pos = readVarU(data, pos); ev.g = getString(dec, gid) end
        if floor(ef / 16) % 2 == 1 then ev.val, pos = decodeAt(data, pos, 1) end
        if floor(ef / 32) % 2 == 1 then ev.dur, pos = decodeAt(data, pos, 1) end
        if floor(ef / 64) % 2 == 1 then local qa; qa, pos = readVarU(data, pos); ev.a = qa * 0.5 end
        list[i] = ev
      elseif op == 4 then
        local pop, ef = sbyte(data, pos, pos + 1)
        if not ef then error("bin truncated proj") end
        pos = pos + 2
        local e
        e, pos = decodeKey(data, pos, inst)
        local ev = { k = "proj", op = ID_TO_PROJ_OP[pop], e = e }
        if ef % 2 >= 1 then local nid; nid, pos = readVarU(data, pos); ev.n = getString(dec, nid) end
        if floor(ef / 2) % 2 == 1 then ev.o, pos = decodeKey(data, pos, inst) end
        if floor(ef / 4) % 2 == 1 then
          local qx, qy
          qx, pos = readZigZag(data, pos); qy, pos = readZigZag(data, pos)
          ev.x, ev.y = qx * 0.5, qy * 0.5
        end
        if floor(ef / 8) % 2 == 1 then local qa; qa, pos = readVarU(data, pos); ev.a = qa * 0.5 end
        if floor(ef / 16) % 2 == 1 then ev.spd, pos = decodeAt(data, pos, 1) end
        if floor(ef / 32) % 2 == 1 then ev.rng, pos = decodeAt(data, pos, 1) end
        if floor(ef / 64) % 2 == 1 then ev.tgt, pos = decodeKey(data, pos, inst) end
        list[i] = ev
      else
        error("bin bad ev op")
      end
    end
    if pos ~= #data + 1 then error("bin trailing ev bytes") end
    return { t = "ev2", v = 2, tick = tick, list = list }
  end)
  if not ok then return nil, res end
  return res
end

function BinWire.isBinFrame(data)
  if type(data) ~= "string" or #data == 0 then return false end
  local tag = sbyte(data, 1)
  return tag == BinWire.TAG_IN or tag == BinWire.TAG_SNAP or tag == BinWire.TAG_EV
end

return BinWire
