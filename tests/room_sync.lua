-- Room-entry barrier (D036): roomReady validation, the pure barrier state,
-- the authority path (real hack/game.lua hold inside a modeled stock
-- StartRoom coroutine + real authority/server.lua + snap2 room.sync) and the
-- guest path (real client/connection.lua + client/view.lua alignment).
--   texlua tests/room_sync.lua
-- Runs without a game or luasocket: the stock Lua API and sockets are modeled.

local logs = {}
local g -- the modeled stock game of the current test
local env = setmetatable({
  _PLUGIN = { plugins_mod_folder_path = "src" },
  config = {},
  rom = { log = { info = function(text) logs[#logs + 1] = text end, warning = function(text) logs[#logs + 1] = "W " .. text end },
    data = {} },
}, { __index = _G })
env._G = env
local modules = {}
function env.import(path)
  if not modules[path] then modules[path] = assert(loadfile("src/" .. path, "t", env))() end
  return modules[path]
end

local BinWire = env.import("protocol/bin_wire.lua")
local Codec = env.import("protocol/codec.lua")
local Messages = env.import("protocol/messages.lua")
local Session = env.import("protocol/session.lua")
local Tcp = env.import("net/tcp.lua")
local RoomSync = env.import("multiplayer/room_sync.lua")
local WorldView = env.import("hack/world_view.lua")
local Server = env.import("authority/server.lua")
local Game = env.import("hack/game.lua")
local Connection = env.import("client/connection.lua")
local View = env.import("client/view.lua")

local failures, passed = 0, 0
local function test(name, fn)
  local ok, err = pcall(fn)
  if ok then
    passed = passed + 1
    print("ok   " .. name)
  else
    failures = failures + 1
    print("FAIL " .. name .. "\n" .. tostring(err))
  end
end

local function eq(actual, expected, label)
  if actual ~= expected then
    error((label or "assert") .. ": expected " .. tostring(expected) .. ", got " .. tostring(actual), 2)
  end
end

local function list(values)
  local out = {}
  for _, value in ipairs(values or {}) do out[#out + 1] = tostring(value) end
  return table.concat(out, ",")
end

-- ------------------------------------------------------------------ messages
test("roomReady validation", function()
  eq(Messages.validRoomReady(Messages.roomReady(7)), true, "valid")
  eq(Messages.validRoomReady({ t = "roomReady", inst = 0 }), false, "inst 0")
  eq(Messages.validRoomReady({ t = "roomReady", inst = 1.5 }), false, "fractional inst")
  eq(Messages.validRoomReady({ t = "roomReady", inst = "7" }), false, "string inst")
  eq(Messages.validRoomReady({ t = "roomReady" }), false, "missing inst")
  eq(Messages.validRoomReady({ t = "roomReady", inst = 7, seat = 2 }), false, "seat is not on the wire")
  eq(Messages.validRoomReady({ t = "ready", inst = 7 }), false, "type")
  eq(Messages.validRoomReady(nil), false, "nil")
  local decoded = Codec.decode(Codec.encode(Messages.roomReady(9)))
  eq(Messages.validRoomReady(decoded), true, "codec round trip")
end)

test("snap2 room.sync and room.wait validation", function()
  local function snap(room) return Messages.snap2(1, 0, room, { 0, 0 }, {}, { false, false }) end
  local base = { name = "F_Combat01", inst = 3, exits = false, combat = false }
  eq(Messages.validSnap2(snap(base)), true, "without sync (older traces)")
  local function with(sync, wait)
    local room = { sync = sync, wait = wait }
    for key, value in pairs(base) do room[key] = value end
    return snap(room)
  end
  eq(Messages.validSnap2(with("waiting", { 2, 3 })), true, "waiting")
  eq(Messages.validSnap2(with("running", {})), true, "running, empty wait")
  local decoded = Codec.decode(Codec.encode(with("running", {})))
  eq(Messages.validSnap2(decoded), true, "empty wait survives the codec")
  eq(Messages.validSnap2(with("paused", {})), false, "unknown state")
  eq(Messages.validSnap2(with("waiting", { 0 })), false, "seat 0")
  eq(Messages.validSnap2(with("waiting", { 17 })), false, "seat over 16")
  eq(Messages.validSnap2(with(nil, { 2 })), false, "wait without sync")
  eq(Messages.validSnap2(with("waiting", "2")), false, "wait not a list")
end)

-- -------------------------------------------------------------- pure state
test("barrier state: all ready, partial, stale, duplicate, timeout", function()
  local sync = RoomSync.new()
  RoomSync.hold(sync, { Name = "F_Combat01" }, 100, 50, 30)
  eq(select(2, RoomSync.ready(sync, 2, 7, 100.1)), "instance unknown", "before the server read the room")
  RoomSync.update(sync, 7, { 2, 3 }, 100.2, 51)
  eq(sync.inst, 7)
  eq(list(sync.wait), "2,3")
  eq(RoomSync.ready(sync, 2, 7, 100.3), true, "seat 2")
  eq(select(2, RoomSync.ready(sync, 2, 7, 100.31)), "duplicate")
  eq(select(2, RoomSync.ready(sync, 3, 6, 100.32)), "stale instance")
  RoomSync.update(sync, 7, { 2, 3 }, 100.35, 52)
  eq(list(sync.wait), "3", "one ready keeps waiting")
  eq(RoomSync.holding(sync, 100.36), true)
  local s, w = RoomSync.view(sync, 7)
  eq(s, "waiting"); eq(list(w), "3")
  eq((RoomSync.view(sync, 8)), "running", "another instance is not reported as held")
  RoomSync.ready(sync, 3, 7, 100.4)
  RoomSync.update(sync, 7, { 2, 3 }, 100.4, 53)
  eq(RoomSync.holding(sync, 100.41), false, "both ready")
  RoomSync.released(sync, 100.42, 53)
  eq(sync.phase, "running"); eq(sync.reason, "ready"); eq(sync.timedOut, false)
  eq(select(2, RoomSync.ready(sync, 2, 7, 101)), "running", "after release")

  RoomSync.hold(sync, { Name = "F_Combat02" }, 200, 60, 30)
  RoomSync.update(sync, 9, { 2, 3 }, 200.1, 61)
  RoomSync.ready(sync, 2, 9, 205)
  RoomSync.update(sync, 9, { 2, 3 }, 229.9, 62)
  eq(RoomSync.holding(sync, 229.95), true, "before the timeout")
  RoomSync.update(sync, 9, { 2, 3 }, 230, 63)
  eq(RoomSync.holding(sync, 230.01), false, "timeout")
  RoomSync.released(sync, 230.02, 63)
  eq(sync.timedOut, true); eq(list(sync.missing), "3"); eq(sync.reason, "timeout")
  local line = RoomSync.line(sync)
  eq(line:match("timedOut=(%S+)"), "true"); eq(line:match("missing=(%S+)"), "3")
  eq(line:match("ready=(%S+)"), "2@205.000")
end)

test("barrier state: a stalled server keeps the hold; a closed one or the idle guard ends it", function()
  local sync = RoomSync.new()
  RoomSync.hold(sync, { Name = "F_Combat01" }, 10, 1, nil)
  eq(sync.timeoutSeconds, 30, "default timeout")
  eq(sync.idleSeconds, 30, "default idle guard")
  sync.seen = 10
  eq(RoomSync.holding(sync, 11), true)
  -- D079: the authority stalls 5 s (it was released as "server idle" after 2 s).
  eq(RoomSync.holding(sync, 15), true, "a stall is no release")
  RoomSync.update(sync, 7, { 2 }, 15.1, 2)
  eq(RoomSync.holding(sync, 15.2), true)
  RoomSync.ready(sync, 2, 7, 15.3)
  RoomSync.update(sync, 7, { 2 }, 15.4, 3)
  eq(RoomSync.holding(sync, 15.5), false); eq(sync.reason, "ready")
  -- The player server closed: released at once, by the signal.
  local closed = RoomSync.new()
  RoomSync.hold(closed, { Name = "F_Combat01" }, 20, 1, nil)
  closed.seen = 20
  RoomSync.closed(closed, 20.5)
  eq(RoomSync.holding(closed, 20.6), false); eq(closed.reason, "server closed")
  -- The guard: no server step at all for idleSeconds (config.roomSyncIdleSeconds).
  local idle = RoomSync.new()
  RoomSync.hold(idle, { Name = "F_Combat01" }, 40, 1, 60, 4)
  idle.seen = 40
  eq(RoomSync.holding(idle, 43.9), true)
  eq(RoomSync.holding(idle, 44.1), false); eq(idle.reason, "server idle")
  eq(RoomSync.line(idle):match("idle=(%S+)"), "4")
end)

-- ------------------------------------------------------- authority (live)
local function header(length)
  return string.char(math.floor(length / 16777216), math.floor(length / 65536) % 256,
    math.floor(length / 256) % 256, length % 256)
end

local function frame(msg)
  local bytes = Codec.encode(msg)
  return header(#bytes) .. bytes
end

local function frames(data)
  local out, index = {}, 1
  while index + 3 <= #data do
    local a, b, c, d = data:byte(index, index + 3)
    local length = ((a * 256 + b) * 256 + c) * 256 + d
    out[#out + 1] = assert(Codec.decode(data:sub(index + 4, index + 3 + length)))
    index = index + 4 + length
  end
  return out
end

local function socketApi()
  local api = { queue = {}, now = 100 }
  function api.gettime() return api.now end
  function api.tcp()
    local listener = {}
    function listener:bind() return true end
    function listener:listen() return true end
    function listener:settimeout() return true end
    function listener:getsockname() return "127.0.0.1", 27780 end
    function listener:close() end
    function listener:accept()
      local client = table.remove(api.queue, 1)
      if client then return client end
      return nil, "timeout"
    end
    return listener
  end
  function api.connect(msg)
    local conn = { incoming = msg and frame(msg) or "", sent = "" }
    local rSock = { incoming = "" }
    function rSock:settimeout() return true end
    function rSock:receive(n)
      local b = self.incoming:sub(1, n)
      self.incoming = self.incoming:sub(#b + 1)
      if #b == n then return b end
      return nil, "timeout", b
    end
    function rSock:send(d) return #d end
    function rSock:close() end
    local reader = assert(Tcp.attach(rSock))
    reader.autoResync = false
    function conn:settimeout() return true end
    function conn:receive(n)
      if self.closed then return nil, "closed" end
      local bytes = self.incoming:sub(1, n)
      self.incoming = self.incoming:sub(#bytes + 1)
      if #bytes == n then return bytes end
      return nil, "timeout", bytes
    end
    function conn:send(data) self.sent = self.sent .. data; return #data end
    function conn:close() self.closed = true end
    function conn:read()
      rSock.incoming = rSock.incoming .. self.sent
      self.sent = ""
      local out = {}
      while true do
        local batch = reader:drain()
        if #batch == 0 then break end
        for _, it in ipairs(batch) do out[#out + 1] = it.msg end
      end
      return out
    end
    api.queue[#api.queue + 1] = conn
    return conn
  end
  return api
end

-- Modeled stock: StartRoom calls the global SetupPreActivatedEnemies, which
-- activates one map-placed enemy; wait() yields the StartRoom coroutine.
local function stockGame()
  local stock = { GameState = {}, ActiveEnemies = {}, MapState = { OfferedExitDoors = {}, ActiveObstacles = {} }, LootObjects = {},
    _worldTime = 10, activated = 0 }
  for _, name in ipairs(WorldView.WRAPPED) do stock[name] = function() end end
  function stock.GetLocation() return { X = 0, Y = 0 } end
  function stock.IdExists() return true end
  function stock.OnProjectileCreation() end
  function stock.OnProjectileDeath() end
  function stock.wait() coroutine.yield() end
  function stock.SetupPreActivatedEnemies(room)
    stock.activated = stock.activated + 1
    stock.ActiveEnemies[50] = { ObjectId = 50, Name = "Brawler" }
    room.preActivated = true
  end
  function stock.StartRoom(run, room)
    run.Hero.ObjectId = 40000 -- SetupHeroObject
    stock.SetupPreActivatedEnemies(room)
    room.started = true
  end
  return stock
end

local function authority(timeout, customize)
  local api = socketApi()
  g = stockGame()
  if customize then customize(g) end
  env.rom.game = g
  env.config.roomSyncTimeout = timeout
  local session = Session.new("serve", 4)
  local seat = Session.join(session, "Host")
  local game = Game.new(session)
  game.inputSequences = {}
  local room = { Name = "F_Combat01" }
  game.current = { room = room, inst = 7 }
  function game:ActiveRoom() return self.current.room end
  function game:BoundGuestUnit() return nil end
  function game:ReadActors()
    local heroes = {}
    for slotSeat, slot in pairs(self.session.slots) do
      if Session.slotOnline(slot) then heroes[#heroes + 1] = { id = 40000 + slotSeat, kind = "_PlayerUnit", x = 1, y = 2,
        hp = 30, maxHp = 30, alive = true, playerId = slotSeat, facing = 0 } end
    end
    local enemies = {}
    for id in pairs(g.ActiveEnemies) do enemies[#enemies + 1] = { id = id, kind = "Brawler", x = 5, y = 6, hp = 255,
      maxHp = 255, alive = true, facing = 0 } end
    return { heroes = heroes, enemies = enemies,
      room = { id = self.current.inst, name = self.current.room.Name, exitsUnlocked = false, leaving = false } }
  end
  function game:SubmitInput(_, s) self.inputSequences[s] = (self.inputSequences[s] or 0) + 1; return true end
  function game:ViewSnapshot(actors, tick, ack) return WorldView.snapshot(self, g, actors, tick, 4, ack) end
  local server = assert(Server.live(api, 27780, game))
  game:InstallHooks()
  return server, api, game, room
end

-- Starts the stock StartRoom of room in its own coroutine (as OnAnyLoad does).
local function startRoom(room)
  local run = { Hero = {} }
  local co = coroutine.create(function() g.StartRoom(run, room) end)
  assert(coroutine.resume(co))
  return co
end

-- One 60 Hz frame; the server steps every third frame (20 Hz).
local function frames60(server, api, co, count)
  for _ = 1, count do
    api.now = api.now + 1 / 60
    server.frame = (server.frame or 0) + 1
    -- The engine resumes waiting threads in its update; the plugin's draw callback steps the server after.
    if co and coroutine.status(co) == "suspended" then assert(coroutine.resume(co)) end
    if server.frame % 3 == 0 then assert(server:step()) end
  end
end

local function lastSnap2(conn)
  local last
  for _, msg in ipairs(conn:read()) do if msg.t == "snap2" then last = msg end end
  return last
end

local function errors(conn)
  local out = {}
  for _, msg in ipairs(conn:read()) do if msg.t == "error" then out[#out + 1] = msg.reason end end
  return table.concat(out, ";")
end

local function joined(server, api, name, view, watch)
  local conn = api.connect(Messages.hello(name, nil, view, watch, BinWire.VERSION))
  assert(server:step())
  conn:read()
  return conn
end

test("two v2 guests: held until both report roomReady; watch does not block, a non-view hello is refused", function()
  local server, api, game, room = authority(30)
  local p2 = joined(server, api, "P2", 2)
  local p3 = joined(server, api, "P3", 2)
  local old = api.connect(Messages.hello("Old"))
  assert(server:step())
  eq(errors(old), "invalid hello, protocol or view (view 2 required)")
  server.allowWatch = true
  local watch = joined(server, api, "Recorder", 2, true)
  eq(list(server:roomSyncSeats()), "2,3", "required seats")
  local co = startRoom(room)
  eq(coroutine.status(co), "suspended", "StartRoom held")
  eq(g.activated, 0, "SetupPreActivatedEnemies not yet called")
  frames60(server, api, co, 30)
  local snap = lastSnap2(p2)
  eq(snap.room.inst, 7); eq(snap.room.sync, "waiting"); eq(list(snap.room.wait), "2,3")
  eq(#snap.ents, 3, "three heroes (host, P2, P3), no enemy while held")
  eq(lastSnap2(watch).room.sync, "waiting", "watch sees the barrier")
  eq(next(g.ActiveEnemies), nil, "ActiveEnemies empty while held")

  p2.incoming = frame(Messages.roomReady(7))
  frames60(server, api, co, 30)
  snap = lastSnap2(p3)
  eq(snap.room.sync, "waiting", "one of two ready keeps waiting"); eq(list(snap.room.wait), "3")
  eq(g.activated, 0)

  p3.incoming = frame(Messages.roomReady(6))
  frames60(server, api, co, 6)
  eq(game.roomSync.phase, "waiting", "stale instance ignored")
  eq(game.roomSync.readyMessages["stale instance"], 1)
  p3.incoming = frame(Messages.roomReady(7))
  local readyFrame = server.frame
  frames60(server, api, co, 6)
  eq(coroutine.status(co), "dead", "StartRoom continued")
  eq(g.activated, 1, "SetupPreActivatedEnemies ran once after the release")
  eq(room.started, true)
  local sync = game.roomSync
  eq(sync.phase, "running"); eq(sync.reason, "ready"); eq(sync.timedOut, false)
  local readyAt = sync.ready[3]
  eq(sync.releasedAt > readyAt, true, "released after the last ready")
  eq(sync.releasedAt - readyAt <= WorldView.PERIOD, true, ("release %.4f s after ready"):format(sync.releasedAt - readyAt))
  eq(server.frame - readyFrame <= 6, true)
  frames60(server, api, nil, 3)
  snap = lastSnap2(p2)
  eq(snap.room.sync, "running"); eq(#snap.room.wait, 0)
  eq(#snap.ents, 4, "the activated enemy appears after the release")
  local line = game:RoomSyncLine()
  eq(line:match("phase=(%S+)"), "running"); eq(line:match("inst=(%S+)"), "7")
  eq(line:match("timedOut=(%S+)"), "false"); eq(line:match("missing=(%S+)"), "none")
  eq(line:match("ready=(%S+)"):match("^2@") ~= nil, true, "ready lists seats with times")
end)

test("timeout releases and reports the missing seat", function()
  local server, api, game, room = authority(2)
  local p2 = joined(server, api, "P2", 2)
  local p3 = joined(server, api, "P3", 2)
  local co = startRoom(room)
  frames60(server, api, co, 3)
  p2.incoming = frame(Messages.roomReady(7))
  frames60(server, api, co, 57) -- 1 s
  eq(coroutine.status(co), "suspended", "still held at 1 s")
  frames60(server, api, co, 66) -- 2.1 s
  eq(coroutine.status(co), "dead", "released by the timeout")
  local sync = game.roomSync
  eq(sync.timedOut, true); eq(list(sync.missing), "3"); eq(sync.reason, "timeout")
  eq(sync.releasedAt - sync.startedAt >= 2, true)
  eq(g.activated, 1)
  eq(game:RoomSyncLine():match("missing=(%S+)"), "3")
  p3:read()
end)

test("a guest that goes offline while held stops blocking", function()
  local server, api, game, room = authority(30)
  local p2 = joined(server, api, "P2", 2)
  local p3 = joined(server, api, "P3", 2)
  local co = startRoom(room)
  frames60(server, api, co, 6)
  p2.incoming = frame(Messages.roomReady(7))
  frames60(server, api, co, 6)
  eq(coroutine.status(co), "suspended")
  p3:close()
  frames60(server, api, co, 9)
  eq(coroutine.status(co), "dead", "released without the offline seat")
  eq(game.roomSync.reason, "ready"); eq(game.roomSync.timedOut, false)
  eq(Session.online(game.session, 3), false, "seat 3 kept offline (D022)")
end)

test("no connected guest: the room starts at once", function()
  local server, api, game, room = authority(30)
  local co = startRoom(room)
  frames60(server, api, co, 4)
  eq(coroutine.status(co), "dead")
  eq(game.roomSync.reason, "no guests")
end)

test("without a player server StartRoom never holds", function()
  local _, _, game, room = authority(30)
  game.roomSyncClock = nil
  local co = startRoom(room)
  eq(coroutine.status(co), "dead")
  eq(g.activated, 1)
  eq(game.roomSync, nil)
end)

test("a guest joining a running room does not hold it; bad roomReady is rejected", function()
  local server, api, game, room = authority(30)
  local co = startRoom(room)
  frames60(server, api, co, 4)
  eq(coroutine.status(co), "dead")
  local late = joined(server, api, "Late", 2)
  late.incoming = frame(Messages.roomReady(7))
  frames60(server, api, nil, 3)
  eq(game.roomSync.phase, "running")
  eq(game.roomSync.readyMessages.running, 1, "counted as ignored")
  eq(lastSnap2(late).room.sync, "running")
  eq(g.activated, 1, "no second StartRoom")
  late.incoming = frame({ t = "roomReady", inst = 7, seat = 2 })
  frames60(server, api, nil, 3)
  eq(errors(late), "invalid roomReady")
end)

test("holds without coroutine.isyieldable (the game's Lua 5.2)", function()
  local server, api, game, room = authority(30)
  joined(server, api, "P2", 2)
  local saved = coroutine.isyieldable
  coroutine.isyieldable = nil
  local ok, err = pcall(function()
    local co = startRoom(room)
    eq(coroutine.status(co), "suspended", "held")
    eq(g.activated, 0)
  end)
  coroutine.isyieldable = saved
  assert(ok, err)
end)

test("a StartRoom outside a coroutine is not held", function()
  local _, _, game, room = authority(30)
  g.StartRoom({ Hero = {} }, room)
  eq(g.activated, 1)
  eq(game.roomSync, nil)
end)

test("only the StartRoom path holds: a bare SetupPreActivatedEnemies call does not", function()
  local server, api, game, room = authority(30)
  joined(server, api, "P2", 2)
  local co = coroutine.create(function() g.SetupPreActivatedEnemies(room) end)
  assert(coroutine.resume(co))
  eq(coroutine.status(co), "dead")
  eq(game.roomSync.holds, 0, "never held")
end)

test("a held room left for another load is reported as abandoned", function()
  local server, api, game, room = authority(30)
  joined(server, api, "P2", 2)
  local co = startRoom(room)
  frames60(server, api, co, 6)
  game.current = { room = { Name = "F_Combat02" }, inst = 8 }
  frames60(server, api, nil, 3)
  eq(game.roomSync.phase, "running"); eq(game.roomSync.reason, "abandoned")
end)

-- ---------------------------------------------------------------- guest
test("guest sends roomReady once the local load for that instance finished, before its seat unit exists", function()
  local sent, now = {}, 50
  local inbox = ""
  local api = { gettime = function() return now end }
  api.tcp = function()
    return {
      settimeout = function() return 1 end,
      connect = function() return 1 end,
      send = function(_, bytes) sent[#sent + 1] = bytes; return #bytes end,
      close = function() end,
      receive = function(_, n)
        if #inbox == 0 then return nil, "timeout", "" end
        local take = inbox:sub(1, n)
        inbox = inbox:sub(#take + 1)
        if #take < n then return nil, "timeout", take end
        return take
      end,
    }
  end
  local objects = { [40000] = { X = 0, Y = 0 } }
  -- The boot record: GuestStartRoom ran for the stock load, bound to no
  -- authority room instance (D040 R2: it does not qualify for roomReady).
  local local_ = { CurrentRun = { CurrentRoom = { Name = "F_Reprieve01", H2TGuestStarted = true } } }
  local_.IdExists = function(args) return objects[args.Id] ~= nil end
  local_.Teleport = function(args) objects[args.Id].X, objects[args.Id].Y = args.OffsetX, args.OffsetY end
  for _, name in ipairs({ "SetThingProperty", "SetUnitProperty", "SetScale", "RemoveFromGroup", "UseableOff",
    "SetInvulnerable", "Activate", "LoadPackages", "CreateAnimation", "SetAnimation", "SetAngle", "SetGoalAngle",
    "Destroy" }) do local_[name] = function() end end
  local_.SpawnUnit = function() return 41000 end
  local_.SpawnObstacle = local_.SpawnUnit

  local view = View.new()
  local client = assert(Connection.connect(api, 27780, "Guest", "127.0.0.1", false, view))
  local binEnc = BinWire.newEncoder()
  local function push(msg)
    local bytes = msg.t == "snap2" and BinWire.encodeSnap(binEnc, msg) or Codec.encode(msg)
    inbox = inbox .. header(#bytes) .. bytes
  end
  push({ t = "welcome", protocol = 1, playerId = 2, maxPlayers = 2, bin = BinWire.VERSION })
  local tick = 0
  -- withSeat = false: the authority holds StartRoom and has not spawned seat 2 yet.
  local function snap(name, inst, withSeat)
    tick = tick + 1
    local ents = { { k = inst .. ":1", c = "hero", s = 1, x = 50, y = 60 } }
    if withSeat then ents[2] = { k = inst .. ":2", c = "hero", s = 2, x = 100 + inst, y = 200 } end
    push(Messages.snap2(tick, tick * 0.05, { name = name, inst = inst, exits = false, combat = false,
      sync = withSeat and "running" or "waiting", wait = withSeat and {} or { 2 } }, { 0, 0 }, ents, { false, false }))
  end
  local function roomReadies()
    local out = {}
    for _, bytes in ipairs(sent) do
      local msg = Codec.decode(bytes:sub(5))
      if msg.t == "roomReady" then out[#out + 1] = msg.inst end
    end
    return list(out)
  end
  -- reload.lua: the view's answer starts Gate.follow (a fresh record of the
  -- followed map, not started) unless a load runs; `loading` holds it.
  local follows, loading = 0, false
  local function step(localRoom)
    now = now + 0.05
    assert(client:poll())
    local follow = View.update(view, local_, now, client.playerId, 40000, localRoom)
    if follow and not loading then
      local_.CurrentRun.CurrentRoom = { Name = follow, H2TGuestView = true }
      follows, loading = follows + 1, true
    end
  end
  for _ = 1, 6 do snap("F_Reprieve01", 3, true); step("F_Reprieve01") end
  eq(follows, 1, "the boot record of the same map is loaded again for instance 3")
  eq(roomReadies(), "", "not while that load runs")
  loading = false
  local_.CurrentRun.CurrentRoom.H2TGuestStarted = true -- GuestStartRoom done
  step("F_Reprieve01")
  eq(roomReadies(), "3", "joined a running room: one roomReady for its instance")
  for _ = 1, 4 do snap("F_Reprieve01", 3, true); step("F_Reprieve01") end
  eq(roomReadies(), "3", "once per instance")

  -- The authority moves to F_Combat01 (inst 4) and holds it: no seat-2 hero yet.
  for _ = 1, 6 do snap("F_Combat01", 4, false); step(loading and nil or local_.CurrentRun.CurrentRoom.Name) end
  eq(follows, 2, "followed to F_Combat01")
  loading = false
  eq(roomReadies(), "3", "no roomReady while Gate.follow loads")
  for _ = 1, 4 do snap("F_Combat01", 4, false); step("F_Combat01") end
  eq(roomReadies(), "3", "not before GuestStartRoom finished")
  local_.CurrentRun.CurrentRoom.H2TGuestStarted = true -- GuestStartRoom done
  for _ = 1, 4 do snap("F_Combat01", 4, false); step("F_Combat01") end
  eq(roomReadies(), "3,4", "roomReady without the seat alignment")
  eq(view.alignedInst, nil, "nothing to align to while held")
  -- Released: the seat unit appears and the existing alignment follows.
  for _ = 1, 4 do snap("F_Combat01", 4, true); step("F_Combat01") end
  eq(view.alignedInst, 4, "aligned after the release")
  eq(objects[40000].X, 104, "on the seat's authority position")
  eq(roomReadies(), "3,4", "still once per instance")
  -- A new instance (5) of the same map: the record bound to 4 is loaded again
  -- and roomReady 5 waits for that load's GuestStartRoom.
  for _ = 1, 4 do snap("F_Combat01", 5, false); step(loading and nil or "F_Combat01") end
  eq(follows, 3, "same map, new instance: loaded again")
  eq(roomReadies(), "3,4", "no roomReady 5 from the record of instance 4")
  loading = false
  local_.CurrentRun.CurrentRoom.H2TGuestStarted = true
  for _ = 1, 2 do snap("F_Combat01", 5, false); step("F_Combat01") end
  eq(roomReadies(), "3,4,5", "roomReady 5 after the fresh load")
end)

test("guest withholds roomReady when a critical GuestStartRoom step failed", function()
  local Gate = env.import("hack/guest_gate.lua")
  local room = { Name = "F_Combat01", H2TGuestView = true }
  local gg = setmetatable({ CurrentRun = { Hero = { ObjectId = 1, InvulnerableFlags = {} }, CurrentRoom = room },
    SetupHeroObject = function() error("hero setup failed") end }, { __index = function(_, key)
    -- Engine and stock helpers are no-ops; data tables are absent.
    if key:match("Data$") or key:match("State$") or key == "Color" or key:match("Defaults$") then return nil end
    return function() end
  end })
  local state = Gate.new()
  Gate.bind(gg, "F_Combat01", 7, 1)
  Gate.startRoom(state, gg, gg.CurrentRun, room)
  eq(room.H2TGuestStarted, false, "record marked failed")
  eq(Gate.started(gg, "F_Combat01", 7, 1), false, "not started")
  eq(state.startFailed, 1, "failure counted")
  eq((state.startError or ""):match("^SetupHeroObject") ~= nil, true, "error reported")
end)

test("after a release the first appearance of each awaited seat is recorded", function()
  local sync = RoomSync.new()
  RoomSync.hold(sync, { Name = "F_Combat01" }, 0, 1, 30)
  RoomSync.update(sync, 4, { 2 }, 0.05, 2, { [1] = true })
  RoomSync.ready(sync, 2, 4, 0.1)
  RoomSync.update(sync, 4, { 2 }, 0.1, 3, { [1] = true })
  RoomSync.released(sync, 0.11, 3)
  RoomSync.update(sync, 4, { 2 }, 0.15, 4, { [1] = true })
  eq(sync.appeared[2], nil, "not yet")
  RoomSync.update(sync, 4, { 2 }, 0.9, 5, { [1] = true, [2] = true })
  RoomSync.update(sync, 4, { 2 }, 0.95, 6, { [1] = true, [2] = true })
  eq(sync.appeared[2], 0.9, "first appearance")
  eq(RoomSync.line(sync):match("appeared=(%S+)"), "2@0.900")
end)

test("premature UnlockRoomExits during LoadMap/HoldRoomStart/StartRoomPresentation is ignored (9.4 flashback door 420896)", function()
  local unlockCalls = 0
  local server, api, game = authority(30, function(stock)
    function stock.LoadMap() end
    function stock.StartRoomPresentation(_, r) r.presented = true end
    function stock.UnlockRoomExits(_, r)
      unlockCalls = unlockCalls + 1
      r.ExitsUnlocked = true
      if stock.MapState.OfferedExitDoors[420896] then stock.MapState.OfferedExitDoors[420896].ReadyToUse = true end
    end
    function stock.StartRoom(rRun, r)
      rRun.Hero.ObjectId = 40000
      stock.SetupPreActivatedEnemies(r)
      stock.MapState.OfferedExitDoors[420896] = { ObjectId = 420896, Name = "I_PostBossExit" }
      stock.StartRoomPresentation(rRun, r)
      stock.UnlockRoomExits(rRun, r)
    end
  end)
  local nextRoom = { Name = "I_ChronosFlashback01" }
  local run = { Hero = {}, CurrentRoom = nextRoom }
  g.CurrentRun = run
  local guest = joined(server, api, "Guest2", 2)
  -- ChronosSanctumExitPresentation sets CurrentRoom = nextRoom and calls LoadMap without LeaveRoom.
  g.LoadMap({ Name = nextRoom.Name })
  -- Stale UseNPCPostTextLines from previous room fires UnlockRoomExits before StartRoom loads.
  g.UnlockRoomExits(run, nextRoom)
  eq(nextRoom.ExitsUnlocked, nil, "blocked between LoadMap and StartRoom")
  eq(unlockCalls, 0, "retail UnlockRoomExits not called yet")
  -- StartRoom holds at SetupPreActivatedEnemies (before AssignObstacles puts 420896 in OfferedExitDoors).
  game.current = { room = nextRoom, inst = 8 }
  local co = coroutine.create(function() g.StartRoom(run, nextRoom) end)
  assert(coroutine.resume(co))
  frames60(server, api, co, 6)
  eq(game.roomSync.phase, "waiting", "held at D036 barrier")
  g.UnlockRoomExits(run, nextRoom)
  eq(nextRoom.ExitsUnlocked, nil, "blocked during HoldRoomStart")
  eq(unlockCalls, 0, "still not called during hold")
  -- Guest signals roomReady -> barrier releases -> StartRoom assigns 420896, runs StartRoomPresentation, unlocks.
  guest.incoming = frame(Messages.roomReady(8))
  frames60(server, api, co, 12)
  eq(nextRoom.ExitsUnlocked, true, "unlocked after StartRoomPresentation")
  eq(g.MapState.OfferedExitDoors[420896].ReadyToUse, true, "door 420896 ReadyToUse=true")
  eq(unlockCalls, 1, "retail UnlockRoomExits ran once with doors present")
  server:close()
end)

test("B15: HoldRoomStart uses waitUntil(H2TRoomSync) + notifyExistingWaiters with zero polling waits", function()
  local waiters, waitCalls, waitUntilCalls, notifyCalls = {}, 0, 0, 0
  local server, api, game, room = authority(30, function(stock)
    stock.wait = function() waitCalls = waitCalls + 1; coroutine.yield() end
    stock.waitUntil = function(ev)
      waitUntilCalls = waitUntilCalls + 1
      local co = assert(coroutine.running())
      waiters[ev] = waiters[ev] or {}
      table.insert(waiters[ev], co)
      coroutine.yield()
    end
    stock.notifyExistingWaiters = function(ev)
      notifyCalls = notifyCalls + 1
      local list = waiters[ev]
      if not list then return end
      waiters[ev] = nil
      for _, co in ipairs(list) do
        if coroutine.status(co) == "suspended" then assert(coroutine.resume(co)) end
      end
    end
  end)
  local p2 = joined(server, api, "P2", 2)
  local co = startRoom(room)
  eq(coroutine.status(co), "suspended", "held on waitUntil")
  eq(waitCalls, 0, "zero polling g.wait calls")
  eq(waitUntilCalls, 1, "exactly one waitUntil registration")
  eq(g.activated, 0, "enemies not yet activated")
  -- Step server while waiting: coroutine stays asleep without resuming or polling!
  for _ = 1, 10 do
    api.now = api.now + 0.05
    assert(server:step())
  end
  eq(waitCalls, 0, "still zero polling g.wait calls while waiting")
  eq(waitUntilCalls, 1, "still single waitUntil")
  eq(g.activated, 0, "still held")
  -- Guest sends roomReady -> UpdateRoomSync releases barrier and wakes via notifyExistingWaiters!
  p2.incoming = frame(Messages.roomReady(7))
  api.now = api.now + 0.05
  assert(server:step())
  eq(coroutine.status(co), "dead", "woken immediately by notifyExistingWaiters without manual resume")
  eq(g.activated, 1, "SetupPreActivatedEnemies ran right after wakeup")
  eq(waitCalls, 0, "completed with zero busy-poll waits")
  assert(notifyCalls >= 1, "notifyExistingWaiters fired")
  server:close()
end)

test("HoldRoomStart pre-positions stockHero at room.HeroStartPoint before holding at barrier", function()
  local teleports = {}
  local server, api, game, room = authority(30, function(stock)
    stock.CurrentRun = { Hero = { ObjectId = 40000 } }
    stock.IdExists = function(args) return args.Id == 40000 or args.Id == 555001 end
    stock.Teleport = function(args) teleports[#teleports + 1] = args end
  end)
  room.HeroStartPoint = 555001
  local p2 = joined(server, api, "P2", 2)
  local co = startRoom(room)
  eq(coroutine.status(co), "suspended", "held at barrier")
  eq(#teleports, 1, "pre-positioned hero at HeroStartPoint before barrier wait")
  eq(teleports[1].Id, 40000)
  eq(teleports[1].DestinationId, 555001)
  eq(teleports[1].OnlyIfDestinationExits, true)
  api.now = api.now + 0.05
  assert(server:step()) -- binds sync.inst = 7
  p2.incoming = frame(Messages.roomReady(7))
  api.now = api.now + 0.05
  assert(server:step())
  assert(coroutine.resume(co))
  eq(coroutine.status(co), "dead")
  server:close()
end)

test("HoldRoomStart calls GatherRoomPresentationObjects when HeroStartPoint is nil and pre-positions stockHero", function()
  local gathered, teleports = 0, {}
  local server, api, game, room = authority(30, function(stock)
    stock.CurrentRun = { Hero = { ObjectId = 40000 } }
    stock.GatherRoomPresentationObjects = function(run, r)
      gathered = gathered + 1
      eq(run, stock.CurrentRun, "passed CurrentRun")
      r.HeroStartPoint = 555002
      r.HeroEndPoint = 555003
    end
    stock.IdExists = function(args) return args.Id == 40000 or args.Id == 555002 end
    stock.Teleport = function(args) teleports[#teleports + 1] = args end
  end)
  eq(room.HeroStartPoint, nil, "starts nil like F_Combat01/F_Combat10")
  local p2 = joined(server, api, "P2", 2)
  local co = startRoom(room)
  eq(coroutine.status(co), "suspended", "held at barrier")
  eq(gathered, 1, "called retail GatherRoomPresentationObjects once before barrier")
  eq(room.HeroStartPoint, 555002, "room.HeroStartPoint resolved deterministically")
  eq(room.HeroEndPoint, 555003, "room.HeroEndPoint resolved so StartRoomPresentation will not re-roll")
  eq(#teleports, 1, "pre-positioned hero at resolved HeroStartPoint before barrier wait")
  eq(teleports[1].Id, 40000)
  eq(teleports[1].DestinationId, 555002)
  eq(teleports[1].OnlyIfDestinationExits, true)
  api.now = api.now + 0.05
  assert(server:step())
  p2.incoming = frame(Messages.roomReady(7))
  api.now = api.now + 0.05
  assert(server:step())
  assert(coroutine.resume(co))
  eq(coroutine.status(co), "dead")
  server:close()
end)

print(("room_sync: %d passed, %d failed"):format(passed, failures))
if failures > 0 then os.exit(1) end
