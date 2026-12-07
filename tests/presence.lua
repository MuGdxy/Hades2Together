-- Seat presence (D080): the authority judges a seat online from the arrival
-- of its upstream stream frames, never from a close alone.
--   P   the pure state machine (protocol/presence.lua);
--   S   the live server: heartbeat timeout (socket open, no frames: a hung
--       or crashed game), a close, the minimal `up` frame, an authority stall;
--   C   the consumers read the one state (exit vote, room-entry barrier,
--       representative input, Game:OnlineSeats);
--   U   the client keeps its upstream stream continuous (Client:keepStream).
--   texlua tests/presence.lua
-- Real src/ modules; the stock game and the sockets are modeled.

local env = setmetatable({
  _PLUGIN = { plugins_mod_folder_path = "src" },
  config = {},
  rom = { log = { info = function() end, warning = function() end }, data = {} },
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
local Presence = env.import("protocol/presence.lua")
local Session = env.import("protocol/session.lua")
local Tcp = env.import("net/tcp.lua")
local WorldView = env.import("hack/world_view.lua")
local Server = env.import("authority/server.lua")
local Game = env.import("hack/game.lua")
local ExitVote = env.import("multiplayer/exit_vote.lua")
local Connection = env.import("client/connection.lua")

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

-- ------------------------------------------------------------------ pure ----

test("P: join -> online; suspect and offline by the gap since the last frame; a frame recovers a suspect", function()
  local rec = Presence.join(nil, 100)
  eq(rec.state, "online"); eq(rec.reason, "joined"); eq(rec.transitions, 1)
  eq(Presence.check(rec, 1000, 3, 10), nil, "no frame yet: nothing to time out")
  Presence.heard(rec, 100)
  eq(Presence.check(rec, 102.9, 3, 10), nil, "under suspect")
  eq(Presence.check(rec, 103, 3, 10), "suspect")
  eq(rec.reason, "heartbeat-timeout")
  eq(Presence.online(rec), true, "suspect still counts as online")
  eq(Presence.check(rec, 104, 3, 10), nil, "suspect only once")
  Presence.heard(rec, 104)
  eq(rec.state, "online"); eq(rec.reason, "heartbeat")
  eq(rec.maxGap, 4, "the gap of the late frame")
  eq(Presence.check(rec, 113.9, 3, 10), "suspect")
  eq(Presence.check(rec, 114, 3, 10), "offline")
  eq(rec.reason, "heartbeat-timeout"); eq(Presence.online(rec), false)
  eq(table.concat(rec.trail, ","),
    "online:joined,suspect:heartbeat-timeout,online:heartbeat,suspect:heartbeat-timeout,offline:heartbeat-timeout")
  eq(Presence.heard(rec, 115), false, "a frame does not revive an offline seat (a new join does)")
  Presence.leave(rec, "closed", 116)
  eq(rec.reason, "heartbeat-timeout", "offline keeps the reason that took it offline")
end)

test("P: a close or an explicit offline is offline at once, a rejoin is online", function()
  local rec = Presence.join(nil, 1)
  Presence.heard(rec, 1)
  Presence.leave(rec, "closed", 1.5)
  eq(rec.state, "offline"); eq(rec.reason, "closed"); eq(rec.since, 1.5)
  Presence.join(rec, 2)
  eq(rec.state, "online"); eq(rec.lastAt, nil, "the heartbeat restarts with the new stream")
  Presence.leave(rec, "offline-msg", 3)
  eq(rec.reason, "offline-msg")
  eq(pcall(Presence.leave, rec, "gone", 4), false, "unknown reasons are refused")
end)

test("P: timeouts from the config; offline never below suspect", function()
  local s, o = Presence.seconds({})
  eq(s, Presence.SUSPECT_SECONDS); eq(o, Presence.OFFLINE_SECONDS)
  s, o = Presence.seconds({ presenceSuspectSeconds = 2, presenceOfflineSeconds = 5 })
  eq(s, 2); eq(o, 5)
  s, o = Presence.seconds({ presenceSuspectSeconds = 8, presenceOfflineSeconds = 4 })
  eq(o, 8, "clamped to suspect")
  s, o = Presence.seconds({ presenceSuspectSeconds = -1, presenceOfflineSeconds = "x" })
  eq(s, Presence.SUSPECT_SECONDS); eq(o, Presence.OFFLINE_SECONDS)
end)

test("P: slots have no connected field (D080: one state); reading or writing it raises", function()
  local session = Session.new("serve")
  local seat = Session.join(session, "A", nil, 5)
  local slot = session.slots[seat]
  eq(pcall(function() return slot.connected end), false, "read raises")
  eq(pcall(function() slot.connected = true end), false, "write raises")
  eq(Session.online(session, seat), true)
  eq(table.concat(Session.onlineSeats(session), ","), "1")
  Session.release(session, seat)
  eq(slot.presence.reason, "closed", "release defaults to closed")
  eq(#Session.onlineSeats(session), 0)
  eq(select(2, Session.join(session, "A")), "rejoined")
  eq(slot.connectionGeneration, 2, "a rejoin after offline is a new generation")
  eq(pcall(Session.slotOnline, { name = "hand made" }), false, "a slot without a presence record is an error")
end)

-- ------------------------------------------------------------ live server ----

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

-- A socket: receive serves `incoming`; `closed` makes it report a close.
local function socket()
  local s = { incoming = "", sent = "" }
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
    self.sent = self.sent .. data
    return #data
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

-- The live authority (serve) with a modeled game and no seat yet.
local function authority()
  local api = socketApi()
  local g = stockGame()
  env.rom.game = g
  local session = Session.new("serve", 4)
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
  function game:RouteBoundary(_, _) return true end
  function game:ViewSnapshot(actors, tick, ack) return WorldView.snapshot(self, g, actors, tick, 4, ack) end
  function game:ViewEvents() return {} end
  local server = assert(Server.live(api, 27780, game))
  game:InstallHooks()
  return server, api, game
end

-- One server step after `dt` seconds; `feed` (a function) runs first.
local function step(server, api, n, feed, dt)
  for _ = 1, n or 1 do
    api.now = api.now + (dt or 0.05)
    if feed then feed() end
    assert(server:step())
  end
end

local function join(server, api, name)
  local conn = api.connect(Messages.hello(name, nil, 2, nil, BinWire.VERSION))
  step(server, api)
  local welcome = conn:read()[1]
  eq(welcome.t, "welcome", name .. " welcome")
  return conn, welcome.playerId
end

-- A guest that sends one D137 pose frame per step (its stream).
local function streamer(conn, seat)
  local seq = 0
  return function()
    seq = seq + 1
    conn.incoming = conn.incoming .. frame(Messages.ePose(
      Messages.env(seat, 1, 7, 1, seq, 0),
      { x = 0, y = 0, z = 0, vx = 0, vy = 0, vz = 0, aimAngle = 0, mode = "idle", ackSnapTick = 0 }
    ))
  end
end

local function presenceLine(server, api, seat)
  for _, line in ipairs(server:netLines(api.now)) do
    if line:find("^presence seat=" .. seat .. " ") then return line end
  end
end

local function peerOf(server, seat)
  for _, peer in ipairs(server.peers) do if peer.playerId == seat then return peer end end
end

test("S: a hung guest (socket open, no frames) goes suspect, then offline by heartbeat timeout; its connection closes", function()
  local server, api, game = authority()
  local a, s1 = join(server, api, "Guest1")
  local _, s2 = join(server, api, "Guest2")
  local feed1 = streamer(a, s1)
  step(server, api, 20, feed1) -- 1 s: seat 2 sends nothing after its hello
  local slot2 = game.session.slots[s2]
  eq(slot2.presence.state, "online", "under 3 s")
  step(server, api, 41, feed1) -- just over 3 s since seat 2's hello
  eq(slot2.presence.state, "suspect", "suspect after presenceSuspectSeconds")
  eq(table.concat(game:OnlineSeats(), ","), "1,2", "a suspect seat is still online for every consumer")
  eq(table.concat(server:roomSyncSeats(), ","), "1,2", "and still holds the barrier")
  step(server, api, 140, feed1) -- over 10 s
  eq(slot2.presence.state, "offline")
  eq(slot2.presence.reason, "heartbeat-timeout", "not overwritten by the close that follows")
  eq(peerOf(server, s2), nil, "the server closed the connection")
  eq(server.closedPeers[#server.closedPeers].reason, "heartbeat timeout")
  eq(table.concat(game:OnlineSeats(), ","), "1")
  eq(table.concat(server:roomSyncSeats(), ","), "1", "an offline seat never blocks the barrier")
  eq(game.session.slots[s1].presence.state, "online", "the streaming seat is untouched")
  local line = presenceLine(server, api, s2)
  assert(line:find("state=offline reason=heartbeat-timeout", 1, true), line)
  assert(line:find("transitions=3 trail=online:joined,suspect:heartbeat-timeout,offline:heartbeat-timeout", 1, true), line)
  local cfg
  for _, l in ipairs(server:netLines(api.now)) do if l:find("^presenceConfig") then cfg = l end end
  eq(cfg, "presenceConfig suspect=3 offline=10 online=1")
end)

test("S: a closed connection is offline at once (reason closed); the same name rejoins online", function()
  local server, api, game = authority()
  local a, s1 = join(server, api, "Guest1")
  local feed = streamer(a, s1)
  step(server, api, 5, feed)
  a.closed = true
  step(server, api)
  local rec = game.session.slots[s1].presence
  eq(rec.state, "offline"); eq(rec.reason, "closed")
  eq(rec.since, api.now, "in the poll that saw the close")
  local b = join(server, api, "Guest1")
  eq(rec.state, "online"); eq(rec.reason, "joined")
  step(server, api, 300, streamer(b, s1)) -- 15 s of frames
  eq(rec.state, "online", "a streaming seat never times out")
  eq(rec.transitions, 3)
end)

test("S: the minimal up frame alone keeps a seat online (a step without input, e.g. the Crossroads local mode)", function()
  local server, api, game = authority()
  local a, s1 = join(server, api, "Guest1")
  local tick = 0
  step(server, api, 300, function()
    tick = tick + 1
    a.incoming = a.incoming .. frame(Messages.up(tick))
  end)
  local rec = game.session.slots[s1].presence
  eq(rec.state, "online"); eq(rec.transitions, 1)
  eq(rec.frames, 301, "hello + 300 up frames")
  for _, msg in ipairs(a:read()) do eq(msg.t ~= "error", true, "up is accepted without a reply") end
  a.incoming = a.incoming .. frame({ t = "up", tick = -1 })
  step(server, api)
  local errors = 0
  for _, msg in ipairs(a:read()) do if msg.t == "error" then errors = errors + 1 end end
  eq(errors, 1, "an invalid up is refused")
end)

test("S: an authority stall is not a heartbeat timeout (frames that arrived meanwhile are read first)", function()
  local server, api, game = authority()
  local a, s1 = join(server, api, "Guest1")
  local feed = streamer(a, s1)
  step(server, api, 5, feed)
  -- The authority's own frame callbacks stop for 20 s (its map load); the
  -- guest kept streaming: its frames wait in the socket.
  for _ = 1, 400 do feed() end
  step(server, api, 1, nil, 20)
  local rec = game.session.slots[s1].presence
  eq(rec.state, "online", "no suspect")
  eq(rec.transitions, 1)
end)

test("S: a guest that pauses longer than suspect but shorter than offline recovers (a long local map load)", function()
  local server, api, game = authority()
  local a, s1 = join(server, api, "Guest1")
  local feed = streamer(a, s1)
  step(server, api, 5, feed)
  step(server, api, 100) -- 5 s without frames
  local rec = game.session.slots[s1].presence
  eq(rec.state, "suspect")
  step(server, api, 1, feed)
  eq(rec.state, "online"); eq(rec.reason, "heartbeat")
  eq(rec.maxGap >= 5, true, "maxGap reads the pause back: " .. rec.maxGap)
  eq(#rec.longGaps, 1, "one long gap")
  local at, gap = rec.longGaps[1]:match("^([%d.]+):([%d.]+)$")
  eq(math.abs(tonumber(at) - api.now) < 0.001, true, "arrival"); eq(math.abs(tonumber(gap) - 5.05) < 0.01, true, "the gap: " .. gap)
  assert(presenceLine(server, api, s1):find(" longGaps=" .. rec.longGaps[1], 1, true))
end)

test("S: config.presence* timeouts apply on the next poll", function()
  local server, api, game = authority()
  env.config.presenceSuspectSeconds, env.config.presenceOfflineSeconds = 1, 2
  local _, s1 = join(server, api, "Guest1")
  step(server, api, 41) -- just over 2 s
  local rec = game.session.slots[s1].presence
  env.config.presenceSuspectSeconds, env.config.presenceOfflineSeconds = nil, nil
  eq(rec.state, "offline"); eq(rec.reason, "heartbeat-timeout")
end)

-- ------------------------------------------------------------- consumers ----

test("C: an exit vote stops waiting for a seat that timed out; a console offline is offline-msg", function()
  local server, api, game = authority()
  local a, s1 = join(server, api, "Guest1")
  join(server, api, "Guest2")
  local feed = streamer(a, s1)
  local ev = ExitVote.new()
  local ok = function() return true end
  eq(ExitVote.start(ev, s1, 5, 7, game:OnlineSeats(), api.now, 1, ok), "started")
  eq(ev.phase, "voting", "waits for seat 2")
  step(server, api, 100, function()
    feed()
    ExitVote.update(ev, 7, game:OnlineSeats(), api.now, 1)
  end) -- 5 s: seat 2 suspect, still awaited
  eq(ev.phase, "voting", "a suspect seat is still awaited")
  step(server, api, 200, function()
    feed()
    ExitVote.update(ev, 7, game:OnlineSeats(), api.now, 1)
  end)
  eq(ev.phase, "decided", "seat 2 offline: everyone online confirmed")
  eq(ev.last.result, "go"); eq(ev.last.reason, "all confirmed")
  -- The console's player remove is an explicit offline.
  local Console = env.import("dev/console.lua")
  local reply = Console.execute(Console.new(game.session), "player remove " .. s1, {})
  eq(reply, "OK offline " .. s1 .. " Guest1")
  eq(game.session.slots[s1].presence.reason, "offline-msg")
  eq(#game:OnlineSeats(), 0)
end)

test("C: the seat input route refuses an offline seat (it reads presence)", function()
  local server, api, game = authority()
  local a, s1 = join(server, api, "Guest1")
  step(server, api, 2, streamer(a, s1))
  a.closed = true
  step(server, api)
  eq(Session.online(game.session, s1), false)
  local pose = Messages.ePose(Messages.env(s1, 1, 7, 1, 1, 0),
    { x = 0, y = 0, z = 0, vx = 0, vy = 0, vz = 0, aimAngle = 0, mode = "idle", ackSnapTick = 0 })
  local accepted, why = Game.RouteBoundary(game, s1, pose)
  eq(accepted, false); eq(why, "seat " .. s1 .. " is disconnected")
end)

-- ---------------------------------------------------------------- client ----

-- A stream whose socket records what is sent (the client side).
local function clientStream()
  local s = socket()
  local stream = assert(Tcp.attach(s))
  local sent = { allowed = {}, refused = {} }
  Connection.guard(stream, sent)
  local client = setmetatable({ transport = stream, socket = { gettime = function() return 0 end }, seq = 0, tick = 0,
    view = {}, sent = sent, playerId = 2, maxPlayers = 4 }, Connection)
  return client, s
end

test("U: a step that sent a frame sends no up; a step that sent nothing sends exactly one up", function()
  local client, s = clientStream()
  local mark = client:streamMark()
  assert(client:sendBoundary(Messages.ePose(Messages.env(2, 1, 1, 1, 1, 0),
    { x = 0, y = 0, z = 0, vx = 0, vy = 0, vz = 0, aimAngle = 0, mode = "idle", ackSnapTick = 0 })))
  eq(client:keepStream(mark), false, "boundary went out: nothing more")
  s:read()
  client.tick = 42
  mark = client:streamMark()
  eq(client:keepStream(mark), true, "nothing went out: up")
  local out = s:read()
  eq(#out, 1); eq(out[1].t, "up"); eq(out[1].tick, 42)
  eq(Messages.validUp(out[1]), true)
  eq(client.sent.allowed.up, 1, "counted in the D040 whitelist as its own type")
  eq(Connection.SEND.up, "stream")
  client.playerId = nil
  eq(client:keepStream(client:streamMark()), nil, "no seat yet: no stream")
end)

test("U: Play:step keeps the stream when the control read fails, then raises", function()
  local Play = env.import("client/play.lua")
  local client, s = clientStream()
  function client:poll() return {}, nil, 0 end
  local play = Play.new({ gettime = function() return 10 end }, { playerName = "G" })
  play.client, play.own = client, nil
  local game = { SampleIntent = function() error("controls broke") end }
  local ok, err = pcall(play.step, play, game, false)
  eq(ok, false); assert(tostring(err):find("controls broke", 1, true), tostring(err))
  local out = s:read()
  eq(#out, 1, "the released neutral pose went out before the error")
  eq(out[1].t, "E_POSE")
end)

print(("%d passed, %d failed"):format(passed, failures))
if failures > 0 then os.exit(1) end
