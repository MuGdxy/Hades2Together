-- Network robustness regressions (audit B #3, #4, #9; docs/research/src-audit-B.md,
-- the offline reproductions of docs/research/src-audit-B-repro.lua):
--   B2  a peer that stops reading is not closed: state messages coalesce to
--       the newest, events stay in order (a seat is lost only by its presence,
--       D080, tests/presence.lua);
--   B1  after a reconnect the seat's ack is in the new connection's seq
--       numbering, and the own seat reconciles from its first ack;
--   B9  a map follow that never returns times out, is reported and retried.
--   texlua tests/netfix.lua
-- Real src/ modules; the stock game and the sockets are modeled.

local logs = {}
local g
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
local NetBudget = env.import("protocol/net_budget.lua")
local Session = env.import("protocol/session.lua")
local Tcp = env.import("net/tcp.lua")
local WorldView = env.import("hack/world_view.lua")
local Server = env.import("authority/server.lua")
local Game = env.import("hack/game.lua")
local Phi = env.import("input/phi.lua")
local Own = env.import("client/own_seat.lua")
local Play = env.import("client/play.lua")
local Gate = env.import("hack/guest_gate.lua")
local GateStatus = env.import("hack/guest_gate_status.lua")
local RoomSync = env.import("multiplayer/room_sync.lua")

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

-- A socket whose peer reads `limit` bytes per send call (math.huge: all,
-- 0: not reading). receive serves `incoming`.
local function socket()
  local s = { incoming = "", sent = "", limit = math.huge, sends = 0 }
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
  function s:settimeout() return true end
  function s:receive(n)
    if self.closed then return nil, "closed" end
    local bytes = self.incoming:sub(1, n)
    self.incoming = self.incoming:sub(#bytes + 1)
    if #bytes == n then return bytes end
    return nil, "timeout", bytes
  end
  function s:send(data)
    self.sends = self.sends + 1
    local take = math.min(self.limit, #data)
    self.sent = self.sent .. data:sub(1, take)
    if take == #data then return #data end
    return nil, "timeout", take
  end
  function s:close() self.closed = true end
  function s:read()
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
  return s
end

-- --------------------------------------------------------------- net/tcp ----

test("tcp: a newer Lane 1 state message replaces the unsent older one; Lane 0 events stay in order", function()
  local s = socket()
  s.limit = 0
  local stream = assert(Tcp.attach(s))
  for tick = 1, 5 do
    assert(stream:send({ t = "snap2", tick = tick, pad = string.rep("x", 400) }, { lane = NetBudget.LANE_SNAPSHOT }))
    assert(stream:send({ t = "ev2", tick = tick, list = {} }, { lane = NetBudget.LANE_EVENT }))
    stream:flush()
  end
  eq(stream.replaced, 4, "four older snap2 replaced on Lane 1")
  s.limit = math.huge
  stream:flush()
  local out, kinds = s:read(), {}
  for _, msg in ipairs(out) do kinds[#kinds + 1] = msg.t .. msg.tick end
  eq(table.concat(kinds, ","), "ev21,ev22,ev23,ev24,ev25,snap25", "Lane 0 events kept in order ahead of newest Lane 1 state")
  eq(stream:pending(), 0)
end)

test("tcp: a Lane 1 state message with a lower tick never replaces a newer queued one", function()
  local s = socket()
  s.limit = 0
  local stream = assert(Tcp.attach(s))
  assert(stream:send({ t = "snap2", tick = 6 }, { lane = NetBudget.LANE_SNAPSHOT }))
  assert(stream:send({ t = "snap2", tick = 5 }, { lane = NetBudget.LANE_SNAPSHOT }))
  assert(stream:send({ t = "ev2", tick = 5 }, { lane = NetBudget.LANE_EVENT })) -- Lane 0: always kept
  eq(stream.replaced, 0)
  assert(stream:send({ t = "snap2", tick = 7 }, { lane = NetBudget.LANE_SNAPSHOT }))
  eq(stream.replaced, 2, "both lower snap2 ticks replaced by 7")
  s.limit = math.huge
  stream:flush()
  local out = {}
  for _, msg in ipairs(s:read()) do out[#out + 1] = msg.t .. msg.tick end
  eq(table.concat(out, ","), "ev25,snap27")
end)

test("tcp: a partly sent Lane 1 state frame keeps every part of its tick", function()
  local s = socket()
  local stream = assert(Tcp.attach(s))
  s.limit = 10
  assert(stream:send({ t = "snap2", tick = 1, part = 1, parts = 2, pad = string.rep("a", 200) }, { lane = NetBudget.LANE_SNAPSHOT }))
  assert(stream:send({ t = "snap2", tick = 1, part = 2, parts = 2, pad = string.rep("b", 200) }, { lane = NetBudget.LANE_SNAPSHOT }))
  stream:flush() -- 10 bytes of part 1 on the wire
  s.limit = 0
  assert(stream:send({ t = "snap2", tick = 2, pad = "c" }, { lane = NetBudget.LANE_SNAPSHOT }))
  eq(stream.replaced, 0, "tick 1 started: both of its parts stay")
  assert(stream:send({ t = "snap2", tick = 3, pad = "d" }, { lane = NetBudget.LANE_SNAPSHOT }))
  eq(stream.replaced, 1, "tick 2 never started: replaced")
  s.limit = math.huge
  stream:flush()
  local ticks = {}
  for _, msg in ipairs(s:read()) do ticks[#ticks + 1] = msg.tick .. (msg.part and ("/" .. msg.part) or "") end
  eq(table.concat(ticks, ","), "1/1,1/2,3")
end)

test("tcp: drain reads by a byte budget, not a message count", function()
  local tx = socket()
  local stream = assert(Tcp.attach(tx))
  for _ = 1, 100 do assert(stream:send(Messages.hello("A"))) end
  stream:flush()
  local rx = socket()
  rx.incoming = tx.sent
  local reader = assert(Tcp.attach(rx))
  eq(#reader:drain(), 100, "all 100 small messages in one call")
  local saved = Tcp.READ_BYTES
  Tcp.READ_BYTES = 64
  rx.incoming = tx.sent
  local first = #reader:drain()
  Tcp.READ_BYTES = saved
  eq(first < 100 and first > 0, true, "a small budget stops early: " .. first)
  eq(first + #reader:drain(), 100, "the rest on the next call")
end)

test("tcp: only a backlog of MAX_PENDING bytes is refused", function()
  local s = socket()
  s.limit = 0
  local stream = assert(Tcp.attach(s))
  local saved = Tcp.MAX_PENDING
  Tcp.MAX_PENDING = 10000
  local ok, err
  for tick = 1, 20 do ok, err = stream:send({ t = "ev2", tick = tick, list = {}, pad = string.rep("e", 1000) }) end
  Tcp.MAX_PENDING = saved
  eq(ok, nil); eq(err, "send backlog full")
  eq(stream.closed, nil, "the stream itself does not close")
end)

test("tcp: a stream of the previous module copy is adopted with its unsent bytes", function()
  local s = socket()
  local pending = frame({ t = "hello", name = "X" })
  local old = { socket = s, incoming = "", needed = 4, queue = { { bytes = pending, lane = 0 } }, head = 1, tail = 1, offset = 0, queued = #pending }
  setmetatable(old, { __index = {} })
  Tcp.adopt(old)
  eq(getmetatable(old), Tcp.Stream)
  eq(old:pending() > 0, true)
  old:flush()
  eq(s:read()[1].name, "X")
end)

-- ------------------------------------------------------------- authority ----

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
    local conn = socket()
    conn.incoming = msg and frame(msg) or ""
    api.queue[#api.queue + 1] = conn
    return conn
  end
  return api
end

local function stockGame()
  local stock = { GameState = {}, ActiveEnemies = {}, MapState = { OfferedExitDoors = {}, ActiveObstacles = {} }, LootObjects = {},
    _worldTime = 10 }
  for _, name in ipairs(WorldView.WRAPPED) do stock[name] = function() end end
  function stock.GetLocation() return { X = 0, Y = 0 } end
  function stock.IdExists() return true end
  function stock.OnProjectileCreation() end
  function stock.OnProjectileDeath() end
  return stock
end

-- The live authority (serve; seat 1 joined first) with a modeled game: guest
-- seats get a native receipt guestInputs[seat].sequence the test advances.
-- game.pad adds that many bytes to each snap2; game.events returns this
-- step's ev2 messages.
local function authority()
  local api = socketApi()
  g = stockGame()
  env.rom.game = g
  local session = Session.new("serve", 4)
  assert(Session.join(session, "Host") == 1)
  local game = Game.new(session)
  game.inputSequences, game.guestInputs = {}, {}
  game.current = { room = { Name = "F_Combat01" }, inst = 7 }
  function game:ActiveRoom() return self.current.room end
  function game:BoundGuestUnit() return nil end
  function game:ReadActors()
    local heroes = {}
    for seat, slot in pairs(self.session.slots) do
      if Session.slotOnline(slot) then heroes[#heroes + 1] = { id = 40000 + seat, kind = "_PlayerUnit", x = 1, y = 2,
        hp = 30, maxHp = 30, alive = true, playerId = seat, facing = 0 } end
    end
    return { heroes = heroes, enemies = {},
      room = { id = self.current.inst, name = self.current.room.Name, exitsUnlocked = false, leaving = false } }
  end
  function game:RouteBoundary(s, msg)
    if msg and msg.t == "E_POSE" then return true end
    return true
  end
  function game:InputApplied(s) return self.guestInputs[s] and self.guestInputs[s].sequence end
  function game:ViewSnapshot(actors, tick, ack)
    local snap = WorldView.snapshot(self, g, actors, tick, 4, ack)
    if snap and self.pad then snap.pad = string.rep("x", self.pad) end
    return snap
  end
  function game:ViewEvents() return self.events and self.events(self) or {} end
  local server = assert(Server.live(api, 27780, game))
  game:InstallHooks()
  return server, api, game
end

local function step(server, api, n)
  for _ = 1, n or 1 do
    api.now = api.now + 0.05
    assert(server:step())
  end
end

local function join(server, api, name)
  local conn = api.connect(Messages.hello(name, nil, 2, nil, BinWire.VERSION))
  step(server, api)
  local welcome = conn:read()[1]
  eq(welcome.t, "welcome", name .. " welcome")
  return conn, welcome.playerId, welcome.generation or 1
end

local function input(conn, seat, seq, seatGen)
  conn.incoming = conn.incoming .. frame(Messages.ePose(
    Messages.env(seat, seatGen or 1, 7, 0, seq, 0),
    { x = 0, y = 0, z = 0, vx = 0, vy = 0, vz = 0, aimAngle = 0, mode = "idle", ackSnapTick = 0 }
  ))
end

local function peerOf(server, seat)
  for _, peer in ipairs(server.peers) do if peer.playerId == seat then return peer end end
end

test("B2: a guest that stops reading is not closed; it gets the newest state and every event after", function()
  local server, api, game = authority()
  local conn, seat = join(server, api, "Guest")
  -- One ~28 KB snap2 per step (the size of a room-change ev2 half, audit B2)
  -- and one small ev2 per step.
  game.pad = 28000
  local evTicks = {}
  function game.events()
    local tick = server.tick
    evTicks[#evTicks + 1] = tick
    return { Messages.ev2(tick, { { k = "fx", e = "7:1", op = "alpha", val = 0.5 } }) }
  end
  conn.limit = 0 -- the guest stops reading (its own map load, a slow uplink)
  local seq = 0
  for _ = 1, 200 do -- 10 s
    seq = seq + 1
    input(conn, seat, seq) -- it still sends input
    step(server, api)
  end
  local peer = peerOf(server, seat)
  eq(peer ~= nil, true, "still connected after 10 s without reading")
  eq(peer.stream.closed, nil)
  eq(peer.stream:pending() < 3 * 32 * 1024 + 200 * 1024, true, "backlog bounded: " .. peer.stream:pending())
  eq(peer.stream.replaced >= 199, true, "older snap2 replaced: " .. peer.stream.replaced)
  eq(server.closedBySeat == nil or server.closedBySeat[seat] == nil, true, "no close recorded")
  local barrierSeats = table.concat(server:roomSyncSeats(), ",")
  eq(barrierSeats, "2", "the seat still holds the room-entry barrier")
  -- It reads again: one flush delivers the events in order, then the newest state.
  conn.limit = math.huge
  step(server, api)
  local snaps, evs, errors = {}, {}, 0
  for _, msg in ipairs(conn:read()) do
    if msg.t == "snap2" then snaps[#snaps + 1] = msg.tick end
    if msg.t == "ev2" then evs[#evs + 1] = msg.tick end
    if msg.t == "error" then errors = errors + 1 end
  end
  eq(snaps[#snaps], server.tick, "the newest snap2 is the server's current tick")
  eq(#snaps <= 3, true, "at most the started frame, the newest and the next: " .. #snaps)
  eq(#evs, #evTicks, "every ev2 delivered")
  for i = 1, #evs do eq(evs[i], evTicks[i], "ev2 order " .. i) end
  eq(errors, 0)
  eq(peer.stream.closed, nil)
end)

test("B2: inputs read after a stall keep the newest samples, without errors", function()
  local server, api = authority()
  local conn, seat = join(server, api, "Guest")
  for seq = 1, 200 do input(conn, seat, seq) end
  step(server, api)
  local peer = peerOf(server, seat)
  eq(peer.seq, 200, "all 200 read in one poll")
  eq(peer.inputsDropped, 200 - Server.MAX_REQUESTS)
  for _, msg in ipairs(conn:read()) do eq(msg.t ~= "error", true, "no error reply") end
end)

test("B1: after a reconnect the seat's ack is the new connection's seq (never the old one's)", function()
  local server, api, game = authority()
  local old, seat, oldGen = join(server, api, "Guest")
  game.guestInputs[seat] = { sequence = 0 }
  -- Old connection: client seq 49991..49995, all applied by the native sampler.
  for seq = 49991, 49995 do input(old, seat, seq, oldGen) end
  step(server, api)
  game.guestInputs[seat].sequence = game.inputSequences[seat]
  step(server, api)
  local function lastAck(conn)
    local ack
    for _, msg in ipairs(conn:read()) do if msg.t == "snap2" then ack = msg.ack[seat] end end
    return ack
  end
  eq(lastAck(old), 49995, "old connection acked")
  -- Reconnect: the old socket drops, the same name joins again.
  old.closed = true
  step(server, api)
  local new, again, newGen = join(server, api, "Guest")
  eq(again, seat, "same seat by name")
  eq(newGen > oldGen, true, "reconnect bumps welcome.generation")
  for seq = 1, 3 do input(new, seat, seq, newGen) end
  step(server, api)
  eq(lastAck(new), 0, "before the native sampler applies a new input: no ack (was 49995)")
  game.guestInputs[seat].sequence = game.inputSequences[seat]
  step(server, api)
  eq(lastAck(new), 3, "the new connection's seq")
  local peer = peerOf(server, seat)
  local line = server:netLines(api.now)[1]
  eq(line:match("ackConn=(%d+)"), tostring(peer.conn), line)
  eq(line:match("firstSeq=(%d+)"), "1", line)
end)

-- ---------------------------------------------------------------- client ----

-- Play:ownSent as the client runs it for each input it sends.
local function sendOwn(play, game, seq, x, now)
  play.client.seq = seq
  game.x = x
  local intent = Phi.empty()
  intent.move = { x = 1, y = 0 }
  play:ownSent(game, now, intent, false)
end

local function snap(tick, seat, ack, x)
  local ackList, hud = { 0, 0 }, { false, false }
  ackList[seat], hud[seat] = ack, { hp = 30, mhp = 30, mp = 0, mmp = 0 }
  return { tick = tick, ack = ackList, hud = hud, ents = { { k = "1:2", c = "hero", s = seat, x = x, y = 0, a = 0 } } }
end

test("B1: the own seat refuses an ack beyond this connection and reconciles from its first real ack", function()
  local own = Own.new({})
  local play = setmetatable({ own = own, client = { seq = 0 } }, Play)
  local game = { LocalHeroLocation = function(self) return self.x, 0 end }
  -- Previous connection: acks up to 49995.
  for seq = 49900, 49995 do sendOwn(play, game, seq, seq, seq * 0.05) end
  eq(Own.reconcile(own, snap(1, 2, 49995, 49995), 2, 0, false).kind, "none")
  -- Reconnect (Play.step calls this for every new connection).
  Own.reconnect(own)
  eq(own.sentSeq, 0); eq(own.connections, 1)
  for seq = 1, 40 do sendOwn(play, game, seq, seq * 10, seq * 0.05) end
  local stale = Own.reconcile(own, snap(2, 2, 49995, 30), 2, 0, false)
  eq(stale.kind, "skip"); eq(stale.reason, "future ack")
  local kinds = {}
  for i = 1, 30 do
    local action = Own.reconcile(own, snap(2 + i, 2, 3 + i, (3 + i) * 10 + 50), 2, 0, false)
    kinds[action.reason or action.kind] = (kinds[action.reason or action.kind] or 0) + 1
    if action.kind == "smooth" then Own.schedule(own, action); Own.step(own, 1) end
  end
  eq(kinds["old ack"], nil, "no real ack skipped as old")
  eq((kinds.smooth or 0) + (kinds.none or 0) + (kinds.threshold or 0) >= 30, true, "every real ack reconciled")
  eq(own.lastAck, 33)
  local lines = {}
  Own.lines(own, 0, lines)
  eq(table.concat(lines, "\n"):match("ownNet connections=1 sentSeq=40 lastAck=33 futureAcks=1") ~= nil, true)
end)

test("B1: Play.step resets the own seat's seq state for every new connection", function()
  local api = { now = 10 }
  function api.gettime() return api.now end
  function api.tcp()
    local s = socket()
    function s:connect() return true end
    function s:getpeername() return "127.0.0.1", 27780 end
    return s
  end
  function api.select() return {}, {} end
  local play = Play.new(api, { playerPort = 27780, playerName = "Guest", guestView = true })
  play:step({}, false)
  eq(play.connects, 1); eq(play.own.connections, 1); eq(play.own.sentSeq, 0)
  play.own.sentSeq, play.own.lastAck = 500, 480
  play.client:close()
  play:step({}, false) -- the closed connection is noticed: retry in 1 s
  api.now = api.now + 1.1
  play:step({}, false)
  eq(play.connects, 2); eq(play.own.connections, 2)
  eq(play.own.sentSeq, 0, "new connection, new numbering"); eq(play.own.lastAck, nil)
end)

-- ---------------------------------------------------------------- follow ----

local function gateGame()
  local stock = { SessionState = {}, SessionMapState = {}, calls = {}, threads = {},
    RoomData = { F_Combat01 = { Name = "F_Combat01" }, F_Combat02 = { Name = "F_Combat02" }, F_Reprieve01 = { Name = "F_Reprieve01" } },
    MapState = { ActiveObstacles = {}, RoomRequiredObjects = {} } }
  for _, name in ipairs({ "StartRoom", "RestoreUnlockRoomExits", "SetupObstacle", "RunEventsGeneric",
    "CheckQuestStatus", "UnlockAchievement", "SacrificeHealth", "UseLoot", "CreateRoom", "RandomChance",
    "RemoveInputBlock" }) do
    stock[name] = function() stock.calls[name] = (stock.calls[name] or 0) + 1 end
  end
  -- A stock map load that does not return until the test resumes it.
  function stock.LoadMap(args)
    stock.loads = (stock.loads or 0) + 1
    stock.lastLoad = args.Name
    coroutine.yield()
  end
  function stock.thread(fn)
    local co = coroutine.create(fn)
    stock.threads[#stock.threads + 1] = co
    assert(coroutine.resume(co))
  end
  stock.SetPlayerInvulnerable = function() end
  stock.SetPlayerVulnerable = function() end
  stock.CurrentRun = { RoomHistory = {}, RoomCreations = {}, Hero = { ObjectId = 40000, Health = 30, InvulnerableFlags = {} },
    CurrentRoom = { Name = "F_Reprieve01" } }
  return stock
end

test("B9: a follow that does not return times out, is reported and retried", function()
  local gg = gateGame()
  local state = Gate.new()
  Gate.install(state, gg, "load")
  eq(Gate.follow(state, gg, "F_Combat01", 100), "loading")
  eq(state.following, "F_Combat01")
  eq(Gate.follow(state, gg, "F_Combat01", 101), "loading", "a second request waits")
  eq(Gate.watchFollow(state, gg, 119.9, 20), false, "not yet")
  eq(Gate.watchFollow(state, gg, 120, 20), true, "20 s: timed out")
  eq(state.following, nil, "the follow ended")
  eq(state.followTimeouts, 1)
  eq(gg.calls.RemoveInputBlock ~= nil, true, "the stock LoadMap input block removed")
  local lines = {}
  GateStatus.lines(state, gg, lines)
  local text = table.concat(lines, "\n")
  eq(text:match("gateFollow follows=1 following=nil already=%d+ error=timeout_F_Combat01_after_20.0s timeouts=1 lastTimeout=F_Combat01@120.000/20.0s") ~= nil,
    true, text)
  -- The view's next update: the timed-out record is stale, so it asks again.
  eq(Gate.stale(gg, "F_Combat01", 7, 1), true, "the record of the timed-out follow is stale")
  eq(Gate.follow(state, gg, "F_Combat01", 120.05), "loading", "retried (a fresh load, not 'already')")
  eq(gg.loads, 2); eq(state.follows, 2)
  -- The first load returns late: it changes nothing of the second follow.
  assert(coroutine.resume(gg.threads[1]))
  eq(state.following, "F_Combat01", "the retry still loads"); eq(state.lateLoads, 1)
  assert(coroutine.resume(gg.threads[2]))
  eq(state.following, nil, "the retry finished")
  eq(state.followTimeouts, 1)
end)

test("B9: the retry follows the newest authority room, within the barrier timeout", function()
  local gg = gateGame()
  local state = Gate.new()
  Gate.install(state, gg, "load")
  Gate.follow(state, gg, "F_Combat01", 0)
  eq(Gate.followTimeout(nil) < RoomSync.TIMEOUT, true, "default follow timeout below the barrier's")
  eq(Gate.followTimeout(nil), 20)
  eq(Gate.followTimeout(5), 5)
  Gate.watchFollow(state, gg, Gate.followTimeout(nil), nil)
  -- The authority went on to another room meanwhile: the view asks for it.
  eq(Gate.follow(state, gg, "F_Combat02", 20.05), "loading")
  eq(gg.lastLoad, "F_Combat02")
  eq(gg.CurrentRun.CurrentRoom.Name, "F_Combat02")
end)

test("B9: a follow of an earlier release (no start time) gets one on the first watch", function()
  local gg = gateGame()
  local state = Gate.new()
  Gate.install(state, gg, "load")
  Gate.follow(state, gg, "F_Combat01") -- an older reload.lua passes no clock
  eq(Gate.watchFollow(state, gg, 500, 20), false, "the watch starts counting now")
  eq(Gate.watchFollow(state, gg, 520, 20), true)
end)

-- ------------------------------------------------------ test-only probes ----

-- tools/dual/plugin.ps1 inserts the probes before the module's final return;
-- a syntax error there only shows as a failed reload in the game.
test("staged play.lua and server.lua with their probes compile", function()
  local function read(path)
    local file = assert(io.open(path, "rb"))
    local text = file:read("*a")
    file:close()
    return text
  end
  for _, case in ipairs({
    { "src/client/play.lua", "return Play", { "tools/dual/guest-probe.lua", "tools/trace/view-probe.lua" } },
    { "src/authority/server.lua", "return Server", { "tools/dual/authority-probe.lua" } },
  }) do
    local text = read(case[1])
    local at = text:find(case[2] .. "%s*$")
    assert(at, case[1] .. ": no final return")
    local parts = { text:sub(1, at - 1) }
    for _, probe in ipairs(case[3]) do parts[#parts + 1] = read(probe) .. "\n" end
    parts[#parts + 1] = text:sub(at)
    local chunk, err = load(table.concat(parts), "=" .. case[1] .. "+probes", "t", env)
    assert(chunk, err)
  end
end)

print(("netfix: %d passed, %d failed"):format(passed, failures))
if failures > 0 then os.exit(1) end
