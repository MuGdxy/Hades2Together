local Actions = import("protocol/actions.lua")

local Messages = {}

Messages.PROTOCOL = 1
Messages.VIEW = 2

function Messages.accepts(protocol)
  return protocol == Messages.PROTOCOL
end

function Messages.input(tick, playerId, moveX, moveY, buttons, aimX, aimY, seq)
  return {
    t = "in",
    tick = tick,
    playerId = playerId,
    moveX = moveX,
    moveY = moveY,
    buttons = buttons == nil and 0 or buttons,
    aimX = aimX == nil and 0 or aimX,
    aimY = aimY == nil and 0 or aimY,
    seq = seq,
  }
end

-- view = 2 asks for snap2/ev2 next to v1 snap. watch = true asks for a
-- seatless read-only connection; the authority accepts it only with allowWatch.
function Messages.hello(name, protocol, view, watch)
  return {
    t = "hello",
    name = name,
    protocol = protocol or Messages.PROTOCOL,
    view = view,
    watch = watch,
  }
end

function Messages.roster(slots)
  return {
    t = "roster",
    slots = slots,
  }
end

function Messages.welcome(playerId, maxPlayers)
  return { t = "welcome", protocol = Messages.PROTOCOL, playerId = playerId, maxPlayers = maxPlayers }
end

function Messages.error(reason)
  return { t = "error", reason = reason }
end

local function integer(value, min, max)
  return type(value) == "number" and value >= min and value <= max and value % 1 == 0
end

function Messages.validAxis(value)
  return type(value) == "number" and value >= -1 and value <= 1
end

function Messages.validPlayerName(name)
  return type(name) == "string" and #name <= 64 and name:find("%S") ~= nil and not name:find("%c")
end

function Messages.validHello(msg)
  return Messages.accepts(msg.protocol) and Messages.validPlayerName(msg.name)
    and (msg.view == nil or msg.view == 1 or msg.view == Messages.VIEW)
    and (msg.watch == nil or msg.watch == true)
end

function Messages.validTick(tick)
  return integer(tick, 0, 9007199254740991)
end

function Messages.boonScope(opportunity)
  if type(opportunity) ~= "string" or #opportunity > 50 then return end
  local room, reward, round = opportunity:match("^([1-9]%d*)/([1-9]%d*)/([1-9]%d*)$")
  room, reward, round = tonumber(room), tonumber(reward), tonumber(round)
  if Messages.validTick(room) and Messages.validTick(reward) and Messages.validTick(round) then
    return room, reward, round
  end
end

-- The transport supplies the owner. No seat, actor or result is on this wire.
function Messages.validBoon(msg)
  if type(msg) ~= "table" or msg.t ~= "boon" or not Messages.boonScope(msg.opportunity)
    or type(msg.option) ~= "string" or #msg.option > 128 or not msg.option:match("^[%w_]+$") then return false end
  for key in pairs(msg) do
    if key ~= "t" and key ~= "opportunity" and key ~= "option" then return false end
  end
  return true
end

function Messages.validWallet(msg)
  if msg.t ~= "wallet" or msg.action ~= "gift:dora-first"
    or not Messages.validTick(msg.generation) or msg.generation < 1 then return false end
  if msg.op == "quote" then
    if msg.quote ~= nil then return false end
  elseif msg.op == "spend" then
    if not Messages.validTick(msg.quote) or msg.quote < 1 then return false end
  else
    return false
  end
  for key in pairs(msg) do
    if key ~= "t" and key ~= "op" and key ~= "action" and key ~= "generation" and key ~= "quote" then return false end
  end
  return true
end

function Messages.validHubQuest(msg)
  if msg.t ~= "hub-quest" or not Messages.validTick(msg.room) or msg.room < 1 or type(msg.quest) ~= "string"
    or #msg.quest > 128 or not msg.quest:match("^[%w_]+$") then return false end
  for key in pairs(msg) do
    if key ~= "t" and key ~= "quest" and key ~= "room" then return false end
  end
  return true
end

function Messages.validHubQuestResult(msg)
  return type(msg.line) == "string" and #msg.line <= 512 and not msg.line:find("%c")
end

function Messages.validWalletResult(msg)
  return (msg.op == "quote" or msg.op == "spend")
    and Messages.validTick(msg.generation) and msg.generation > 0
    and (msg.quote == nil or msg.op == "quote" and Messages.validTick(msg.quote) and msg.quote > 0)
    and type(msg.line) == "string" and #msg.line <= 512 and not msg.line:find("%c")
end

function Messages.validHubRows(room)
  if room.hubGeneration == nil then return room.hubRows == nil end
  if room.name ~= "Hub_Main" or not Messages.validTick(room.hubGeneration) or room.hubGeneration < 1
    or type(room.hubRows) ~= "table" or #room.hubRows > 128 then return false end
  for key, line in pairs(room.hubRows) do
    if not integer(key, 1, #room.hubRows) or type(line) ~= "string"
      or #line > 1024 or line:find("%c") then return false end
  end
  return true
end

local inputFields = {
  t = true, tick = true, playerId = true, seq = true,
  moveX = true, moveY = true, aimX = true, aimY = true, buttons = true,
}

function Messages.validInput(msg, maxPlayers)
  if type(msg) ~= "table" or msg.t ~= "in" then
    return false
  end
  for key in pairs(msg) do
    if not inputFields[key] then
      return false
    end
  end
  return integer(msg.playerId, 1, maxPlayers)
    and integer(msg.seq, 1, 9007199254740991)
    and Messages.validTick(msg.tick)
    and Messages.validAxis(msg.moveX) and Messages.validAxis(msg.moveY)
    and Messages.validAxis(msg.aimX) and Messages.validAxis(msg.aimY)
    and Messages.validAim(msg.aimX, msg.aimY)
    and Actions.validMask(msg.buttons)
end

-- aimX/aimY: a world direction in the moveX/moveY frame (hack/aim.lua);
-- both zero means no aim, otherwise the vector is at least AIM_MIN long.
Messages.AIM_MIN = 0.05

function Messages.validAim(aimX, aimY)
  return (aimX == 0 and aimY == 0) or aimX * aimX + aimY * aimY >= Messages.AIM_MIN * Messages.AIM_MIN
end

function Messages.snapshot(tick, heroes, enemies, room)
  return {
    t = "snap",
    tick = tick,
    heroes = heroes,
    enemies = enemies,
    room = room,
  }
end

function Messages.event(name, fields)
  local msg = { t = "ev", e = name }
  if fields then
    for key, value in pairs(fields) do
      msg[key] = value
    end
  end
  return msg
end

-- Snapshot v2 and event stream (docs/research/guest-render.md section 9;
-- implementation notes in docs/view-protocol.md).

-- frameEnts: entities of one whole snap2 (all parts together).
local VIEW_LIMITS = { ents = 1024, events = 1024, seats = 16, opts = 8, frameEnts = 4096 }
Messages.VIEW_LIMITS = VIEW_LIMITS

local function finiteNumber(value)
  return type(value) == "number" and value == value and value > -math.huge and value < math.huge
end

-- Resource names are stock identifiers (animations, units, obstacles, boons).
function Messages.validResourceName(name)
  return type(name) == "string" and #name >= 1 and #name <= 64 and name:match("^[%w_]+$") ~= nil
end

function Messages.validEntityKey(key)
  return type(key) == "string" and #key <= 32 and key:match("^%d+:p?%d+$") ~= nil
end

local function optional(value, check)
  return value == nil or check(value)
end

local function onlyKeys(msg, allowed)
  for key in pairs(msg) do
    if not allowed[key] then return false end
  end
  return true
end

local function set(...)
  local out = {}
  for _, key in ipairs({ ... }) do out[key] = true end
  return out
end

local function denseArray(list, maxCount, item)
  if type(list) ~= "table" or #list > maxCount then return false end
  local count = 0
  for key, value in pairs(list) do
    count = count + 1
    if not integer(key, 1, #list) or not item(value) then return false end
  end
  return count == #list
end

local ENTITY_CLASSES = set("hero", "unit", "obj", "proj")
local OBJECT_STATES = set("locked", "unlocked", "present", "intact", "broken")
local OBJECT_KINDS = set("door", "loot", "pickup", "breakable")
-- D041: act (current weapon action), hitT (tick of the last hp drop); a
-- projectile entity (c = "proj") carries o (owner key), t0 (spawn tick), spd, rng.
local ENTITY_FIELDS = set("k", "id", "c", "n", "s", "x", "y", "a", "vx", "vy", "hp", "mhp", "al", "vis", "sc", "st", "sub",
  "act", "hitT", "o", "t0", "spd", "rng")
local ENTITY_NUMBERS = { "x", "y", "a", "vx", "vy", "hp", "mhp", "vis", "sc", "spd", "rng" }
-- Weapon phases: charge (pre-attack / charge start), fire, recover (post
-- attack); spawn is the unit's own activation (w = the unit name).
local ACT_PHASES = set("charge", "fire", "recover", "spawn")
Messages.ACT_PHASES = ACT_PHASES
local ACT_FIELDS = set("w", "ph", "t0")
local ROOM_FIELDS = set("name", "inst", "exits", "combat", "sync", "wait", "exit")
-- Cross-room exit vote (D039, authority/exit_vote.lua): the prompt is state.
local EXIT_FIELDS = set("id", "door", "to", "reward", "initiator", "t0", "deadline", "left", "votes", "res")
local EXIT_VOTES = set("confirm", "cancel", "pending", "offline")
local EXIT_RESULTS = set("go", "void", "timeout")
Messages.EXIT_OPS = set("start", "confirm", "cancel")
-- Room-entry barrier (D036): "waiting" until every online view = 2 guest sent
-- roomReady for this inst (or the timeout), then "running".
local SYNC_STATES = set("waiting", "running")
local HUD_FIELDS = set("hp", "mhp", "mp", "mmp")
local SNAP2_FIELDS = set("t", "v", "tick", "time", "room", "ack", "ents", "hud", "part", "parts")
local EV2_FIELDS = set("t", "v", "tick", "list")

local function isBoolean(value) return type(value) == "boolean" end
local function isSeat(value) return integer(value, 1, VIEW_LIMITS.seats) end
local function isId(value) return integer(value, 1, 9007199254740991) end

function Messages.validAct(act)
  return type(act) == "table" and onlyKeys(act, ACT_FIELDS) and Messages.validResourceName(act.w)
    and ACT_PHASES[act.ph] == true and Messages.validTick(act.t0)
end

function Messages.validViewEntity(e)
  if type(e) ~= "table" or not onlyKeys(e, ENTITY_FIELDS)
    or not Messages.validEntityKey(e.k) or not ENTITY_CLASSES[e.c]
    or not optional(e.act, Messages.validAct) or not optional(e.hitT, Messages.validTick)
    or not optional(e.o, Messages.validEntityKey) or not optional(e.t0, Messages.validTick)
    -- A projectile key is "<inst>:p<n>" and only a projectile has one.
    or (e.c == "proj") ~= (e.k:find(":p", 1, true) ~= nil)
    or (e.c ~= "proj" and (e.o ~= nil or e.t0 ~= nil or e.spd ~= nil or e.rng ~= nil))
    or not optional(e.id, isId) or not optional(e.n, Messages.validResourceName)
    or not optional(e.s, isSeat) or not optional(e.al, isBoolean)
    or not optional(e.st, function(v) return OBJECT_STATES[v] == true end)
    or not optional(e.sub, function(v) return OBJECT_KINDS[v] == true end) then return false end
  for _, key in ipairs(ENTITY_NUMBERS) do
    if not optional(e[key], finiteNumber) then return false end
  end
  return true
end

function Messages.validExit(exit)
  return type(exit) == "table" and onlyKeys(exit, EXIT_FIELDS) and isId(exit.id) and isId(exit.door)
    and optional(exit.to, Messages.validResourceName) and optional(exit.reward, Messages.validResourceName)
    and isSeat(exit.initiator) and finiteNumber(exit.t0) and finiteNumber(exit.deadline) and exit.deadline >= exit.t0
    and finiteNumber(exit.left) and exit.left >= 0
    and denseArray(exit.votes, VIEW_LIMITS.seats, function(v) return EXIT_VOTES[v] == true end) and #exit.votes >= 1
    and optional(exit.res, function(v) return EXIT_RESULTS[v] == true end)
end

local function validRoom2(room)
  return type(room) == "table" and onlyKeys(room, ROOM_FIELDS) and Messages.validResourceName(room.name)
    and optional(room.exit, Messages.validExit)
    and isId(room.inst) and type(room.exits) == "boolean" and type(room.combat) == "boolean"
    and optional(room.sync, function(v) return SYNC_STATES[v] == true end)
    and optional(room.wait, function(v) return denseArray(v, VIEW_LIMITS.seats, isSeat) end)
    and (room.wait == nil or room.sync ~= nil)
end

local function validHud(value)
  if value == false then return true end
  if type(value) ~= "table" or not onlyKeys(value, HUD_FIELDS) then return false end
  for key in pairs(HUD_FIELDS) do
    if not finiteNumber(value[key]) then return false end
  end
  return true
end

-- ack and hud are arrays indexed by seat (length maxPlayers). An empty seat
-- has ack 0 and hud false; the codec has no sparse arrays or number keys.
function Messages.snap2(tick, time, room, ack, ents, hud)
  return { t = "snap2", v = Messages.VIEW, tick = tick, time = time, room = room, ack = ack, ents = ents, hud = hud }
end

function Messages.validSnap2(msg)
  if type(msg) ~= "table" or msg.t ~= "snap2" or msg.v ~= Messages.VIEW or not onlyKeys(msg, SNAP2_FIELDS)
    or not Messages.validTick(msg.tick) or not finiteNumber(msg.time) then return false end
  if msg.room ~= nil and not validRoom2(msg.room) then return false end
  if msg.parts ~= nil or msg.part ~= nil then
    if not integer(msg.parts, 1, 4096) or not integer(msg.part, 1, msg.parts) then return false end
  end
  return denseArray(msg.ack, VIEW_LIMITS.seats, Messages.validTick)
    and denseArray(msg.hud, VIEW_LIMITS.seats, validHud)
    and denseArray(msg.ents, VIEW_LIMITS.ents, Messages.validViewEntity)
end

local function validColor(color)
  return denseArray(color, 4, finiteNumber) and #color == 4
end

local FX_OPS = set("create", "stop", "alpha", "scale", "color")
local PROJECTILE_NUMBERS = { "x", "y", "a", "spd", "rng" }

local function projectileKey(key)
  return Messages.validEntityKey(key) and key:find(":p", 1, true) ~= nil
end

local EVENTS = {
  anim = { fields = set("k", "e", "clip", "sp"), check = function(ev)
    return Messages.validEntityKey(ev.e) and Messages.validResourceName(ev.clip) and optional(ev.sp, finiteNumber)
  end },
  fx = { fields = set("k", "e", "x", "y", "op", "name", "g", "val", "dur", "color"), check = function(ev)
    if not FX_OPS[ev.op] then return false end
    local anchored = Messages.validEntityKey(ev.e) and ev.x == nil and ev.y == nil
    local placed = ev.e == nil and finiteNumber(ev.x) and finiteNumber(ev.y)
    if not anchored and not placed then return false end
    if (ev.op == "create" or ev.op == "stop") and not Messages.validResourceName(ev.name) then return false end
    if (ev.op == "alpha" or ev.op == "scale") and not finiteNumber(ev.val) then return false end
    if ev.op == "color" and not validColor(ev.color) then return false end
    return optional(ev.name, Messages.validResourceName) and optional(ev.g, Messages.validResourceName)
      and optional(ev.val, finiteNumber) and optional(ev.dur, finiteNumber) and optional(ev.color, validColor)
  end },
  proj = { fields = set("k", "p", "n", "o", "x", "y", "a", "spd", "rng"), check = function(ev)
    if not projectileKey(ev.p) or not Messages.validResourceName(ev.n)
      or not optional(ev.o, Messages.validEntityKey) then return false end
    for _, key in ipairs(PROJECTILE_NUMBERS) do
      if not optional(ev[key], finiteNumber) then return false end
    end
    return true
  end },
  pend = { fields = set("k", "p"), check = function(ev) return projectileKey(ev.p) end },
  dmg = { fields = set("k", "e", "amt", "crit"), check = function(ev)
    return Messages.validEntityKey(ev.e) and finiteNumber(ev.amt) and ev.amt >= 0 and optional(ev.crit, isBoolean)
  end },
  ui = { fields = set("k", "s", "kind", "op", "opts"), check = function(ev)
    return isSeat(ev.s) and ev.kind == "boon" and Messages.boonScope(ev.op) ~= nil
      and denseArray(ev.opts, VIEW_LIMITS.opts, Messages.validResourceName) and #ev.opts >= 1
  end },
}

function Messages.validViewEvent(ev)
  local spec = type(ev) == "table" and EVENTS[ev.k]
  return spec and onlyKeys(ev, spec.fields) and spec.check(ev) == true or false
end

function Messages.ev2(tick, list)
  return { t = "ev2", v = Messages.VIEW, tick = tick, list = list }
end

function Messages.validEv2(msg)
  return type(msg) == "table" and msg.t == "ev2" and msg.v == Messages.VIEW and onlyKeys(msg, EV2_FIELDS)
    and Messages.validTick(msg.tick) and denseArray(msg.list, VIEW_LIMITS.events, Messages.validViewEvent)
    and #msg.list >= 1
end

-- Guest -> authority: this seat has loaded and aligned to room instance inst
-- (docs/view-protocol.md, room-entry barrier). The transport supplies the seat.
function Messages.roomReady(inst)
  return { t = "roomReady", inst = inst }
end

function Messages.validRoomReady(msg)
  return type(msg) == "table" and msg.t == "roomReady" and isId(msg.inst) and onlyKeys(msg, set("t", "inst"))
end

-- Guest -> authority (D039): start an exit vote at a door (door optional:
-- the authority picks the usable door), or confirm/cancel the running one.
-- The transport supplies the seat.
function Messages.exitVote(op, door)
  return { t = "exitVote", op = op, door = door }
end

function Messages.validExitVote(msg)
  return type(msg) == "table" and msg.t == "exitVote" and Messages.EXIT_OPS[msg.op] == true
    and onlyKeys(msg, set("t", "op", "door")) and optional(msg.door, isId)
    and (msg.door == nil or msg.op == "start")
end

return Messages
