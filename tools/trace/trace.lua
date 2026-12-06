-- Trace recorder and reader for snapshot v2 (test tool, not shipped).
--   texlua tools/trace/trace.lua record <seconds> <out> [seat] [port] [address]
--   texlua tools/trace/trace.lua info <file>
--
-- record connects to the authority's player port with hello view = 2,
-- watch = true (needs config.allowWatch on the authority). It takes no seat.
-- File format (docs/view-protocol.md):
--   "H2T-TRACE 2 <seat> <start tick> <maxPlayers>\n"
--   then per frame: uint32 BE receive time in ms since the first recorded frame,
--   followed by the TCP frame as sent (uint32 BE length + BinWire/Codec bytes).
-- The watch welcome is not recorded. Recording starts at the first snap2.

local script = (arg and arg[0] or "tools/trace/trace.lua"):gsub("\\", "/")
local root = script:match("^(.*)/tools/trace/trace%.lua$") or "."
package.path = root .. "/src/?.lua;" .. package.path
function import(path) return require((path:gsub("%.lua$", ""):gsub("/", "."))) end

local BinWire = import("protocol/bin_wire.lua")
local Codec = import("protocol/codec.lua")
local Messages = import("protocol/messages.lua")
local NetBudget = import("protocol/net_budget.lua")

local function u32(n)
  return string.char(math.floor(n / 16777216) % 256, math.floor(n / 65536) % 256, math.floor(n / 256) % 256, n % 256)
end

local function readU32(data, index)
  local a, b, c, d = data:byte(index, index + 3)
  return ((a * 256 + b) * 256 + c) * 256 + d
end

local function fail(message)
  io.stderr:write("trace: " .. message .. "\n")
  os.exit(2)
end

local function cloneEnt(e)
  local copy = {}
  for k, v in pairs(e) do
    if k == "act" and type(v) == "table" then
      copy[k] = { w = v.w, ph = v.ph, t0 = v.t0 }
    else
      copy[k] = v
    end
  end
  return copy
end

local function newWireDecoder()
  local dec = {
    binDec = BinWire.newDecoder(),
    peerSnapCodec = BinWire.newPeerSnapCodec(NetBudget.ACK_BASELINE_RING_K),
    lastSnap2Meta = nil,
  }

  local function cacheMeta(msg)
    local entsByKey = {}
    local ents = type(msg.ents) == "table" and msg.ents or {}
    for i = 1, #ents do
      local e = ents[i]
      if type(e) == "table" and e.k ~= nil then
        entsByKey[e.k] = cloneEnt(e)
      end
    end
    dec.lastSnap2Meta = {
      room = msg.room,
      ack = msg.ack,
      hud = msg.hud,
      names = msg.names,
      app = msg.app,
      own = msg.own,
      entsByKey = entsByKey,
    }
    if msg.parts == nil and type(msg.tick) == "number" and msg.tick > 0 then
      BinWire.seedBaseline(dec.peerSnapCodec, msg.tick, {
        entities = ents,
        time = msg.time,
        roomInst = msg.room and msg.room.inst or nil,
      })
    end
  end

  local function lane1ToSnap2(raw)
    local meta = dec.lastSnap2Meta
    local metaRoomInst = meta and meta.room and meta.room.inst or nil
    local inst = raw.roomInst or metaRoomInst or 1
    local entsByKey = meta and meta.entsByKey or nil
    local sameRoomMeta = (entsByKey ~= nil)
      and (raw.roomInst == nil or metaRoomInst == nil or metaRoomInst == raw.roomInst)

    if sameRoomMeta and type(raw.despawnedKeys) == "table" then
      for i = 1, #raw.despawnedKeys do
        local dk = raw.despawnedKeys[i]
        entsByKey[dk] = nil
        if type(dk) == "number" then
          local dkInt = tostring(math.floor(dk))
          entsByKey[tostring(inst) .. ":" .. dkInt] = nil
          entsByKey[tostring(inst) .. ":p" .. dkInt] = nil
        end
      end
    end

    local ents, emittedKeys = {}, {}
    for i, src in ipairs(raw.entities or {}) do
      local cls = src.c or "unit"
      local k = src.key
      if type(k) == "number" then
        k = tostring(inst) .. (cls == "proj" and ":p" or ":") .. tostring(math.floor(k))
      elseif type(k) ~= "string" or not Messages.validEntityKey(k) then
        k = tostring(inst) .. (cls == "proj" and ":p" or ":") .. tostring(i)
      end
      local base = sameRoomMeta and (entsByKey[k] or entsByKey[src.key]) or nil
      local e = base and cloneEnt(base) or {}
      e.k, e.c = k, cls
      if src.x ~= nil then e.x = src.x end
      if src.y ~= nil then e.y = src.y end
      e.vx, e.vy = src.vx, src.vy
      if src.a ~= nil then e.a = src.a end
      if src.hp ~= nil then e.hp = src.hp end
      if src.mhp ~= nil then e.mhp = src.mhp end
      if src.al ~= nil then e.al = src.al end
      if type(src.tpEpoch) == "number" and src.tpEpoch >= 1 and src.tpEpoch % 1 == 0 then
        e.tp = src.tpEpoch
      end
      e.act = src.act and { w = src.act.w, ph = src.act.ph, t0 = src.act.t0 } or nil
      e.hitT, e.st, e.vis, e.sc = src.hitT, src.st, src.vis, src.sc
      ents[#ents + 1] = e
      emittedKeys[k] = true
      if sameRoomMeta then entsByKey[k] = cloneEnt(e) end
    end

    if sameRoomMeta and raw.truncated == true then
      local missingKeys = {}
      for mk in pairs(entsByKey) do
        if not emittedKeys[mk] then missingKeys[#missingKeys + 1] = mk end
      end
      table.sort(missingKeys, function(a, b) return tostring(a) < tostring(b) end)
      for i = 1, #missingKeys do ents[#ents + 1] = cloneEnt(entsByKey[missingKeys[i]]) end
    elseif sameRoomMeta and raw.isKeyframe and not raw.truncated then
      for mk in pairs(entsByKey) do
        if not emittedKeys[mk] then entsByKey[mk] = nil end
      end
    end

    local room = meta and meta.room or nil
    if room and raw.roomInst ~= nil and room.inst ~= raw.roomInst then room = nil end
    local ack = (type(raw.ack) == "table" and #raw.ack > 0) and raw.ack or (meta and meta.ack) or {}
    if meta and type(raw.ack) == "table" and #raw.ack > 0 then meta.ack = raw.ack end
    return {
      t = "snap2",
      v = Messages.VIEW,
      tick = raw.tick,
      time = raw.time,
      room = room,
      ack = ack,
      ents = ents,
      hud = (meta and meta.hud) or {},
      names = meta and meta.names or nil,
      app = meta and meta.app or nil,
      own = meta and meta.own or nil,
    }
  end

  function dec:decode(body)
    if BinWire.isBinFrame(body) then
      local btag = body:byte(1)
      if btag == BinWire.TAG_SNAP then
        local msg, err = BinWire.decodeSnap(self.binDec, body)
        if msg then cacheMeta(msg) end
        return msg, err
      elseif btag == BinWire.TAG_EV then
        return BinWire.decodeEv2(self.binDec, body)
      elseif btag == BinWire.TAG_LANE0 then
        return BinWire.decodeLane0Event(body)
      elseif btag == BinWire.TAG_LANE1 then
        local raw, err = BinWire.decodeDelta(self.peerSnapCodec, body)
        if not raw then return nil, err or "unknown_baseline" end
        return lane1ToSnap2(raw), nil
      end
      return nil, "unknown binary tag"
    end
    return Codec.decode(body)
  end

  return dec
end

local function record(seconds, out, seat, port, address)
  local socket = require("socket")
  seconds = tonumber(seconds) or fail("seconds must be a number")
  seat = tonumber(seat or 2) or fail("seat must be a number")
  port = tonumber(port or 27780) or fail("port must be a number")
  address = address or "127.0.0.1"
  -- Wait up to two minutes for the authority to open its player port.
  local conn, ok, err
  local connectBy = socket.gettime() + 120
  repeat
    conn = socket.tcp()
    conn:settimeout(2)
    ok, err = conn:connect(address, port)
    if not ok then
      conn:close()
      socket.sleep(0.5)
    end
  until ok or socket.gettime() > connectBy
  if not ok then fail("connect " .. address .. ":" .. port .. " failed: " .. tostring(err)) end
  local hello = Codec.encode(Messages.hello("TraceRecorder", nil, Messages.VIEW, true, BinWire.VERSION))
  assert(conn:send(u32(#hello) .. hello))
  conn:settimeout(0.5)
  local file = assert(io.open(out, "wb"))
  local wireDec = newWireDecoder()
  local buffered, started, startTime, count, maxBytes = "", false, nil, 0, 0
  local deadline
  local function receive(n)
    local parts, have = {}, 0
    while have < n do
      local data, failure, partial = conn:receive(n - have)
      local chunk = data or partial or ""
      if #chunk > 0 then parts[#parts + 1] = chunk; have = have + #chunk end
      if not data then
        if failure ~= "timeout" then return nil, failure end
        if deadline and socket.gettime() > deadline and have == 0 then return nil, "done" end
      end
    end
    return table.concat(parts)
  end
  local welcomed = false
  local hardStop = socket.gettime() + seconds + 60
  while true do
    if socket.gettime() > hardStop then break end
    local head, failure = receive(4)
    if not head then
      if failure == "done" then break end
      if not started then fail("connection ended before the first snap2: " .. tostring(failure)) end
      io.stderr:write("trace: connection ended early: " .. tostring(failure) .. "\n")
      break
    end
    local length = readU32(head, 1)
    if length > Codec.MAX_BYTES then fail("frame of " .. length .. " bytes") end
    local body = assert(receive(length))
    local now = socket.gettime()
    local msg, decodeError = wireDec:decode(body)
    if not msg then
      if decodeError == "unknown_baseline" then
        -- Dropped/pre-sync Lane 1 delta: skip safely without aborting the capture.
        goto continue_record
      end
      fail("undecodable frame: " .. tostring(decodeError))
    end
    if not welcomed then
      if msg.t ~= "welcome" or msg.watch ~= true or msg.bin ~= BinWire.VERSION then
        fail("authority refused the watch connection: " .. tostring(msg.reason or msg.t))
      end
      welcomed = true
    else
      if not started and msg.t == "snap2" then
        started, startTime = true, now
        deadline = now + seconds
        file:write(("H2T-TRACE 2 %d %d %d\n"):format(seat, msg.tick, #msg.ack))
      end
      if started then
        if now > deadline then break end
        file:write(u32(math.floor((now - startTime) * 1000 + 0.5)), head, body)
        count = count + 1
        if length > maxBytes then maxBytes = length end
      end
    end
    ::continue_record::
  end
  conn:close()
  file:close()
  if not started then fail("no snap2 received; is view = 2 supported by this authority?") end
  print(("recorded frames=%d seconds=%.1f maxFrameBytes=%d file=%s"):format(count, seconds, maxBytes, out))
end

local function sortedKeys(map)
  local keys = {}
  for key in pairs(map) do keys[#keys + 1] = key end
  table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
  return keys
end

local function info(path)
  local file = io.open(path, "rb") or fail("cannot open " .. path)
  local data = file:read("*a")
  file:close()
  local headerEnd = data:find("\n", 1, true) or fail("missing header")
  local magic, version, seat, startTick, maxPlayers = data:sub(1, headerEnd - 1):match("^(H2T%-TRACE) (%d+) (%d+) (%d+) (%d+)$")
  if not magic then fail("bad header: " .. data:sub(1, math.min(headerEnd - 1, 80))) end
  print(("header version=%s seat=%s startTick=%s maxPlayers=%s"):format(version, seat, startTick, maxPlayers))
  local index, frames, kinds = headerEnd + 1, 0, {}
  local minTick, maxTick, lastMs = nil, nil, 0
  local maxBytes, snap2Sizes, invalid = 0, {}, 0
  local classKeys, names, objStates, doors, firstLoot = {}, {}, {}, {}, {}
  local events, fxOps, clipsByName, fxByName, dmgByName = {}, {}, {}, {}, {}
  local keyName, keyClass, allEvents, maxMsg = {}, {}, {}, nil
  local partial = 0
  local wireDec = newWireDecoder()
  while index <= #data do
    local ms = index + 7 <= #data and readU32(data, index)
    local length = ms and readU32(data, index + 4)
    local body = length and data:sub(index + 8, index + 7 + length)
    if not body or #body ~= length then
      -- A recording in progress (or cut off) ends mid-record.
      print(("truncated at byte %d of %d"):format(index, #data))
      break
    end
    index = index + 8 + length
    frames, lastMs = frames + 1, ms
    local msg = assert(wireDec:decode(body))
    if length > maxBytes then maxBytes, maxMsg = length, msg end
    kinds[msg.t] = (kinds[msg.t] or 0) + 1
    if msg.t == "snap2" then
      if not Messages.validSnap2(msg) then invalid = invalid + 1 end
      snap2Sizes[#snap2Sizes + 1] = length
      if msg.parts and msg.parts > 1 then partial = partial + 1 end
      minTick = math.min(minTick or msg.tick, msg.tick)
      maxTick = math.max(maxTick or msg.tick, msg.tick)
      for _, e in ipairs(msg.ents) do
        classKeys[e.c] = classKeys[e.c] or {}
        classKeys[e.c][e.k] = true
        keyName[e.k], keyClass[e.k] = e.n or "?", e.c
        local label = e.c .. ":" .. (e.n or "?")
        names[label] = names[label] or {}
        names[label][e.k] = true
        if e.c == "obj" then
          local state = (e.sub or "?") .. "/" .. (e.st or "?")
          objStates[state] = objStates[state] or {}
          objStates[state][e.k] = true
          if e.sub == "door" then
            local door = doors[e.k] or { states = {} }
            doors[e.k] = door
            if door.last ~= e.st then
              door.states[#door.states + 1] = e.st .. "@" .. msg.tick
              door.last = e.st
            end
            door.id = e.id
          elseif e.sub == "loot" and not firstLoot[e.k] then
            firstLoot[e.k] = { tick = msg.tick, n = e.n, id = e.id }
          end
        end
      end
    elseif msg.t == "ev2" then
      if not Messages.validEv2(msg) then invalid = invalid + 1 end
      minTick = math.min(minTick or msg.tick, msg.tick)
      maxTick = math.max(maxTick or msg.tick, msg.tick)
      for _, ev in ipairs(msg.list) do
        events[ev.k] = (events[ev.k] or 0) + 1
        allEvents[#allEvents + 1] = ev
      end
    end
  end
  -- Label events by the entity their key names anywhere in the trace (a spawn
  -- animation arrives before its unit enters the snapshot).
  local function ownerOf(key)
    if not key then return "placed" end
    return (keyClass[key] or "untracked") .. ":" .. (keyName[key] or "?")
  end
  local projByName = {}
  for _, ev in ipairs(allEvents) do
    local owner = ownerOf(ev.e)
    if ev.k == "fx" then
      fxOps[ev.op] = (fxOps[ev.op] or 0) + 1
      if ev.name then
        fxByName[owner] = fxByName[owner] or {}
        fxByName[owner][ev.op .. ":" .. ev.name] = (fxByName[owner][ev.op .. ":" .. ev.name] or 0) + 1
      end
    elseif ev.k == "anim" then
      clipsByName[owner] = clipsByName[owner] or {}
      clipsByName[owner][ev.clip] = (clipsByName[owner][ev.clip] or 0) + 1
    elseif ev.k == "dmg" then
      dmgByName[owner] = (dmgByName[owner] or 0) + 1
    elseif ev.k == "proj" then
      local from = ownerOf(ev.o)
      projByName[from] = projByName[from] or {}
      projByName[from][ev.n] = (projByName[from][ev.n] or 0) + 1
    end
  end
  print(("frames=%d durationMs=%d ticks=%s..%s invalid=%d splitSnap2=%d"):format(
    frames, lastMs, tostring(minTick), tostring(maxTick), invalid, partial))
  local kindParts = {}
  for _, key in ipairs(sortedKeys(kinds)) do kindParts[#kindParts + 1] = key .. "=" .. kinds[key] end
  print("messages " .. table.concat(kindParts, " "))
  table.sort(snap2Sizes)
  print(("bytes maxFrame=%d snap2Median=%s snap2Max=%s"):format(maxBytes,
    tostring(snap2Sizes[math.max(1, math.ceil(#snap2Sizes / 2))]), tostring(snap2Sizes[#snap2Sizes])))
  local classParts = {}
  for _, class in ipairs({ "hero", "unit", "obj", "proj" }) do
    local total = 0
    for _ in pairs(classKeys[class] or {}) do total = total + 1 end
    classParts[#classParts + 1] = class .. "=" .. total
  end
  print("entities " .. table.concat(classParts, " "))
  for _, label in ipairs(sortedKeys(names)) do
    local total = 0
    for _ in pairs(names[label]) do total = total + 1 end
    print(("  entity %s keys=%d"):format(label, total))
  end
  for _, state in ipairs(sortedKeys(objStates)) do
    local total = 0
    for _ in pairs(objStates[state]) do total = total + 1 end
    print(("  object %s keys=%d"):format(state, total))
  end
  for _, key in ipairs(sortedKeys(doors)) do
    print(("  door %s id=%s states=%s"):format(key, tostring(doors[key].id), table.concat(doors[key].states, ",")))
  end
  for _, key in ipairs(sortedKeys(firstLoot)) do
    local loot = firstLoot[key]
    print(("  loot %s id=%s n=%s firstTick=%d"):format(key, tostring(loot.id), tostring(loot.n), loot.tick))
  end
  local eventParts = {}
  for _, kind in ipairs({ "anim", "fx", "proj", "pend", "dmg", "ui" }) do eventParts[#eventParts + 1] = kind .. "=" .. (events[kind] or 0) end
  print("events " .. table.concat(eventParts, " "))
  local opParts = {}
  for _, op in ipairs(sortedKeys(fxOps)) do opParts[#opParts + 1] = op .. "=" .. fxOps[op] end
  print("  fx " .. table.concat(opParts, " "))
  for _, owner in ipairs(sortedKeys(clipsByName)) do
    local clips = {}
    for _, clip in ipairs(sortedKeys(clipsByName[owner])) do clips[#clips + 1] = clip .. "x" .. clipsByName[owner][clip] end
    print(("  anim %s %s"):format(owner, table.concat(clips, " ")))
  end
  for _, owner in ipairs(sortedKeys(fxByName)) do
    local list = {}
    for _, name in ipairs(sortedKeys(fxByName[owner])) do list[#list + 1] = name .. "x" .. fxByName[owner][name] end
    print(("  fxname %s %s"):format(owner, table.concat(list, " ")))
  end
  for _, owner in ipairs(sortedKeys(dmgByName)) do print(("  dmg %s x%d"):format(owner, dmgByName[owner])) end
  for _, owner in ipairs(sortedKeys(projByName)) do
    local list = {}
    for _, name in ipairs(sortedKeys(projByName[owner])) do list[#list + 1] = name .. "x" .. projByName[owner][name] end
    print(("  proj %s %s"):format(owner, table.concat(list, " ")))
  end
  -- What the largest frame is made of: item count and encoded bytes per kind.
  if maxMsg then
    local items = maxMsg.t == "snap2" and maxMsg.ents or maxMsg.list or {}
    local groups = {}
    for _, item in ipairs(items) do
      local label = maxMsg.t == "snap2" and (item.c .. "/" .. (item.sub or "-")) or (item.k .. (item.op and ("/" .. item.op) or ""))
      local group = groups[label] or { count = 0, bytes = 0 }
      groups[label] = group
      group.count, group.bytes = group.count + 1, group.bytes + #Codec.encode(item)
    end
    local parts = {}
    for _, label in ipairs(sortedKeys(groups)) do
      parts[#parts + 1] = ("%s=%d/%dB"):format(label, groups[label].count, groups[label].bytes)
    end
    print(("maxFrame t=%s tick=%s bytes=%d items=%d %s"):format(maxMsg.t, tostring(maxMsg.tick), maxBytes, #items, table.concat(parts, " ")))
  end
end

local command = arg[1]
if command == "record" then
  if not arg[2] or not arg[3] then fail("usage: trace record <seconds> <out> [seat] [port] [address]") end
  record(arg[2], arg[3], arg[4], arg[5], arg[6])
elseif command == "info" then
  if not arg[2] then fail("usage: trace info <file>") end
  info(arg[2])
else
  fail("usage: trace record <seconds> <out> [seat] [port] [address] | trace info <file>")
end
