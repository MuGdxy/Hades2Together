-- Cross-room exit vote (D039): the pure state machine (multiplayer/exit_vote.lua),
-- the protocol (exitVote message, snap2 room.exit, the guest send whitelist),
-- the authority path (real hack/game.lua + authority/server.lua with a modeled
-- stock door: the host's stock door use intercepted, guest messages, the
-- control queue command, go / void / timeout with the stock AttemptUseDoor),
-- the guest gate (a refused local door use becomes exitVote start) and the
-- prompt (client/exit_prompt.lua through client/view.lua).
--   texlua tests/exit_vote.lua
-- Runs without a game or luasocket: the stock Lua API and sockets are modeled.

local logs = {}
local g -- the modeled stock game of the current authority test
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
local ExitVote = env.import("multiplayer/exit_vote.lua")
local WorldView = env.import("hack/world_view.lua")
local Server = env.import("authority/server.lua")
local Game = env.import("hack/game.lua")
local Connection = env.import("client/connection.lua")
local View = env.import("client/view.lua")
local Gate = env.import("hack/guest_gate.lua")
local GateStatus = env.import("hack/guest_gate_status.lua")
local ExitPrompt = env.import("client/exit_prompt.lua")
local Console = env.import("dev/console.lua")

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

local function usable() return true end

-- ------------------------------------------------------------ pure state
test("all online seats confirm: go at once", function()
  local ev = ExitVote.new()
  eq(ExitVote.start(ev, 2, 300, 7, { 1, 2 }, 100, 10, usable), "started")
  eq(ev.vote.votes[2], "confirm", "the initiator's start is its confirm")
  eq(ev.vote.deadline, 130, "30 s countdown from the start")
  eq(ExitVote.cast(ev, 1, "confirm", 7, { 1, 2 }, 101.5, 40), "go")
  eq(ev.phase, "decided")
  local vote = ExitVote.take(ev)
  eq(vote.result, "go"); eq(vote.reason, "all confirmed"); eq(vote.decidedTick - vote.startTick, 30)
  eq(ExitVote.take(ev), nil, "carried out once")
  ExitVote.executed(ev, vote, true, nil, 101.5, 40)
  eq(ev.phase, "idle")
  eq(ev.last.result, "go")
end)

test("all online seats cancel: void; one cancel alone voids nothing", function()
  local ev = ExitVote.new()
  ExitVote.start(ev, 1, 300, 7, { 1, 2 }, 100, 10, usable)
  eq(ExitVote.cast(ev, 2, "cancel", 7, { 1, 2 }, 101, 11), "cancel", "one cancel")
  eq(ev.phase, "voting")
  eq(ExitVote.cast(ev, 1, "cancel", 7, { 1, 2 }, 102, 12), "void")
  eq(ev.phase, "idle"); eq(ev.last.result, "void"); eq(ev.last.reason, "all cancelled")
  eq(ExitVote.take(ev), nil, "nothing to carry out")
end)

test("partial cancel: the deadline still sends everyone (timeout)", function()
  local ev = ExitVote.new()
  ExitVote.start(ev, 1, 300, 7, { 1, 2 }, 100, 10, usable)
  ExitVote.cast(ev, 2, "cancel", 7, { 1, 2 }, 101, 11)
  eq(ExitVote.update(ev, 7, { 1, 2 }, 129.99, 600), nil, "before the deadline")
  eq(ExitVote.update(ev, 7, { 1, 2 }, 130, 601), "timeout")
  local vote = ExitVote.take(ev)
  eq(vote.result, "timeout"); eq(vote.votes[2], "cancel"); eq(vote.decidedAt - vote.t0, 30)
end)

test("a repeated start does not reset the countdown; another door is refused", function()
  local ev = ExitVote.new()
  ExitVote.start(ev, 1, 300, 7, { 1, 2, 3 }, 100, 10, usable)
  eq(ExitVote.start(ev, 2, nil, 7, { 1, 2, 3 }, 115, 20, usable), "joined")
  eq(ev.vote.deadline, 130, "deadline unchanged"); eq(ev.vote.t0, 100); eq(ev.vote.initiator, 1)
  eq(ev.vote.votes[2], "confirm", "a later start is that seat's confirm")
  eq(ExitVote.start(ev, 1, 300, 7, { 1, 2, 3 }, 116, 21, usable), "joined", "same seat again")
  eq(ev.vote.deadline, 130)
  local ok, why = ExitVote.start(ev, 3, 301, 7, { 1, 2, 3 }, 117, 22, usable)
  eq(ok, nil); eq(why, "vote already running for door 300")
  eq(ExitVote.start(ev, 3, 300, 7, { 1, 2, 3 }, 118, 23, usable), "go", "third start completes the vote")
end)

test("offline seats do not take part (D022)", function()
  local ev = ExitVote.new()
  local ok, why = ExitVote.start(ev, 3, 300, 7, { 1, 2 }, 100, 10, usable)
  eq(ok, nil); eq(why, "seat 3 is offline")
  ExitVote.start(ev, 1, 300, 7, { 1, 2 }, 100, 10, usable)
  ok, why = ExitVote.cast(ev, 3, "confirm", 7, { 1, 2 }, 101, 11)
  eq(ok, nil); eq(why, "seat 3 is offline")
  local view = ExitVote.view(ev, 7, 101, 4)
  eq(list(view.votes), "confirm,pending,offline,offline")
  eq(ExitVote.cast(ev, 2, "confirm", 7, { 1, 2 }, 102, 12), "go", "two online seats confirmed")
end)

test("a seat drops mid-vote (its vote cleared, it stops blocking) and reconnects undecided", function()
  local ev = ExitVote.new()
  ExitVote.start(ev, 1, 300, 7, { 1, 2, 3 }, 100, 10, usable)
  ExitVote.cast(ev, 2, "cancel", 7, { 1, 2, 3 }, 101, 11)
  ExitVote.update(ev, 7, { 1, 3 }, 102, 12) -- seat 2 dropped
  eq(ev.vote.votes[2], nil, "dropped seat's vote cleared")
  eq(ev.vote.dropped, 1)
  ExitVote.update(ev, 7, { 1, 2, 3 }, 103, 13) -- seat 2 back
  eq(list(ExitVote.view(ev, 7, 103, 3).votes), "confirm,pending,pending", "reconnected: undecided")
  ExitVote.cast(ev, 3, "confirm", 7, { 1, 2, 3 }, 104, 14)
  eq(ev.phase, "voting", "seat 2 still undecided")
  eq(ExitVote.update(ev, 7, { 1, 3 }, 105, 15), "go", "seat 2 drops again: the rest confirmed")
  -- Every seat offline: void.
  ev = ExitVote.new()
  ExitVote.start(ev, 2, 300, 7, { 2 }, 100, 10, function() return true end)
  -- (alone: go at once)
  eq(ev.phase, "decided")
  ev = ExitVote.new()
  ExitVote.start(ev, 2, 300, 7, { 1, 2 }, 100, 10, usable)
  eq(ExitVote.update(ev, 7, {}, 101, 11), "void"); eq(ev.last.reason, "no online seat")
end)

test("an unusable door is refused with the stock reason", function()
  local ev = ExitVote.new()
  local ok, why = ExitVote.start(ev, 1, 300, 7, { 1, 2 }, 100, 10, function() return false, "exit is locked (ReadyToUse=false)" end)
  eq(ok, nil); eq(why, "exit is locked (ReadyToUse=false)"); eq(ev.phase, "idle"); eq(ev.counts.rejected, 1)
  ok, why = ExitVote.cast(ev, 1, "confirm", 7, { 1 }, 100, 10)
  eq(ok, nil); eq(why, "no exit vote")
  ok, why = ExitVote.cast(ev, 1, "maybe", 7, { 1 }, 100, 10)
  eq(ok, nil); eq(why, "unknown op maybe")
end)

test("a vote of an earlier room instance is void after the room changed", function()
  local ev = ExitVote.new()
  ExitVote.start(ev, 1, 300, 7, { 1, 2 }, 100, 10, usable)
  eq(ExitVote.update(ev, 8, { 1, 2 }, 101, 11), "void")
  eq(ev.last.reason, "room changed"); eq(ExitVote.view(ev, 8, 101, 2), nil, "no prompt in the new room")
  ExitVote.start(ev, 1, 300, 7, { 1, 2 }, 102, 12, usable)
  local ok, why = ExitVote.cast(ev, 2, "confirm", 8, { 1, 2 }, 103, 13)
  eq(ok, nil); eq(why, "no exit vote"); eq(ev.last.reason, "room changed")
  ExitVote.start(ev, 1, 300, 7, { 1, 2 }, 104, 14, usable)
  eq(ExitVote.start(ev, 2, 400, 8, { 1, 2 }, 105, 15, usable), "started", "a start in the new room replaces it")
  eq(ev.vote.inst, 8); eq(ev.vote.door, 400)
end)

test("view: room.exit fields, result shown briefly, codec round trip", function()
  local ev = ExitVote.new()
  ExitVote.start(ev, 2, 300, 7, { 1, 2 }, 100, 10, usable)
  local view = ExitVote.view(ev, 7, 112.34, 2, { to = "F_Combat02", reward = "ZeusUpgrade" })
  eq(view.door, 300); eq(view.initiator, 2); eq(view.t0, 100); eq(view.deadline, 130); eq(view.left, 17.7)
  eq(view.to, "F_Combat02"); eq(view.reward, "ZeusUpgrade"); eq(view.res, nil)
  eq(Messages.validExit(view), true)
  eq(Messages.validExit(Codec.decode(Codec.encode(view))), true, "codec")
  ExitVote.cast(ev, 1, "cancel", 7, { 1, 2 }, 113, 11)
  ExitVote.cast(ev, 2, "cancel", 7, { 1, 2 }, 114, 12)
  view = ExitVote.view(ev, 7, 115, 2)
  eq(view.res, "void"); eq(view.left, 0); eq(Messages.validExit(view), true)
  eq(ExitVote.view(ev, 7, 117.5, 2), nil, "gone after SHOW_RESULT")
end)

-- -------------------------------------------------------------- protocol
test("exitVote message and room.exit validation; guest send whitelist", function()
  eq(Messages.validExitVote(Messages.exitVote("start", 300)), true)
  eq(Messages.validExitVote(Messages.exitVote("start")), true, "door optional")
  eq(Messages.validExitVote(Messages.exitVote("confirm")), true)
  eq(Messages.validExitVote(Messages.exitVote("cancel")), true)
  eq(Messages.validExitVote(Messages.exitVote("confirm", 300)), false, "door only with start")
  eq(Messages.validExitVote(Messages.exitVote("go")), false, "unknown op")
  eq(Messages.validExitVote(Messages.exitVote("start", 0)), false, "door 0")
  eq(Messages.validExitVote(Messages.exitVote("start", 1.5)), false, "fractional door")
  eq(Messages.validExitVote({ t = "exitVote", op = "start", seat = 2 }), false, "seat is not on the wire")
  eq(Messages.validExitVote(Codec.decode(Codec.encode(Messages.exitVote("start", 300)))), true, "codec")
  local base = { name = "F_Combat01", inst = 7, exits = true, combat = false, sync = "running", wait = {} }
  local function snap(exit)
    local room = { exit = exit }
    for k, v in pairs(base) do room[k] = v end
    return Messages.snap2(1, 0, room, { 0, 0 }, {}, { false, false })
  end
  local good = { id = 1, door = 300, initiator = 2, t0 = 100, deadline = 130, left = 12.5, votes = { "pending", "confirm" } }
  eq(Messages.validSnap2(snap(nil)), true, "without exit")
  eq(Messages.validSnap2(snap(good)), true)
  local function with(key, value)
    local e = {}
    for k, v in pairs(good) do e[k] = v end
    e[key] = value
    return snap(e)
  end
  eq(Messages.validSnap2(with("votes", { "yes" })), false, "unknown vote")
  eq(Messages.validSnap2(with("votes", {})), false, "no seats")
  eq(Messages.validSnap2(with("res", "maybe")), false, "unknown result")
  eq(Messages.validSnap2(with("res", "timeout")), true)
  eq(Messages.validSnap2(with("left", -1)), false, "negative left")
  eq(Messages.validSnap2(with("deadline", 99)), false, "deadline before t0")
  eq(Messages.validSnap2(with("initiator", 17)), false, "seat over 16")
  eq(Messages.validSnap2(with("to", "bad name")), false, "preview is a stock name")
  eq(Messages.validSnap2(with("extra", 1)), false, "unknown field")
  eq(Connection.SEND.exitVote, "choice", "whitelisted as a choice")
  local sent = { allowed = {}, refused = {} }
  local stream = { send = function() return true end }
  Connection.guard(stream, sent)
  eq(stream:send(Messages.exitVote("confirm")), true)
  eq(sent.allowed.exitVote, 1)
  eq(stream:send({ t = "exitVoteResult" }), nil, "anything else stays refused")
end)

-- --------------------------------------------------- authority (live)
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

-- Modeled stock: two offered doors (300 unlocked, 301 locked), the stock
-- AttemptUseDoor records its calls (and would LeaveRoom), Teleport moves units.
local function stockGame()
  local stock = { GameState = {}, ActiveEnemies = {}, LootObjects = {}, _worldTime = 10, doorUses = {}, teleports = {},
    positions = { [300] = { X = 1000, Y = 200 }, [301] = { X = 2000, Y = 200 }, [40000] = { X = 0, Y = 900 },
      [40002] = { X = 300, Y = 900 } } }
  stock.MapState = { ActiveObstacles = {}, OfferedExitDoors = {
    [300] = { ObjectId = 300, Name = "TravelDoor03", ReadyToUse = true, Room = { Name = "F_Combat02", ForceLootName = "ZeusUpgrade" } },
    [301] = { ObjectId = 301, Name = "TravelDoor03", ReadyToUse = false, Room = { Name = "F_Shop01", ChosenRewardType = "Shop" } },
  } }
  stock.CurrentRun = { Hero = { ObjectId = 40000 }, CurrentRoom = { Name = "F_Combat01", ActiveEncounters = {} } }
  for _, name in ipairs(WorldView.WRAPPED) do stock[name] = function() end end
  function stock.GetLocation(args)
    local p = stock.positions[args.Id]
    return p and { X = p.X, Y = p.Y } or { X = 0, Y = 0 }
  end
  function stock.IdExists() return true end
  function stock.OnProjectileCreation() end
  function stock.OnProjectileDeath() end
  function stock.thread(fn, ...) fn(...) end
  function stock.CheckRoomExitsReady(room) return room.blocked ~= true end
  function stock.CheckSpecialDoorRequirement(door) if door == nil then return "ExitNotActive" end end
  function stock.Teleport(args)
    local d = stock.positions[args.DestinationId]
    stock.positions[args.Id] = { X = d.X + (args.OffsetX or 0), Y = d.Y + (args.OffsetY or 0) }
    stock.teleports[#stock.teleports + 1] = args.Id
  end
  -- Stock RoomLogic.lua AttemptUseDoor: refuses a locked door (presentation), else leaves.
  function stock.AttemptUseDoor(door)
    if not door.ReadyToUse then stock.cannotUse = (stock.cannotUse or 0) + 1; return end
    door.InUse = true
    stock.CurrentRun.CurrentRoom.Leaving = true
    stock.doorUses[#stock.doorUses + 1] = door.ObjectId
  end
  return stock
end

local function authority()
  local api = socketApi()
  g = stockGame()
  env.rom.game = g
  local session = Session.new("serve", 4)
  local seat = Session.join(session, "Host")
  local game = Game.new(session)
  game.inputSequences = {}
  game.current = { room = g.CurrentRun.CurrentRoom, load = { id = 7, name = "F_Combat01" } }
  function game:ActiveRoom() return self.current.room end
  function game:LoadedRoom(room) if room == self.current.room then return self.current.load end end
  function game:BoundGuestUnit(s) return { ObjectId = 40000 + s } end
  function game:ReadActors()
    local heroes = {}
    for slotSeat, slot in pairs(self.session.slots) do
      if Session.slotOnline(slot) then heroes[#heroes + 1] = { id = 40000 + (slotSeat == 1 and 0 or slotSeat), kind = "_PlayerUnit",
        x = 1, y = 2, hp = 30, maxHp = 30, alive = true, playerId = slotSeat, facing = 0 } end
    end
    return { heroes = heroes, enemies = {},
      room = { id = self.current.load.id, name = self.current.load.name, exitsUnlocked = true, leaving = false } }
  end
  function game:SubmitInput(_, s) self.inputSequences[s] = (self.inputSequences[s] or 0) + 1; return true end
  function game:ViewSnapshot(actors, tick, ack) return WorldView.snapshot(self, g, actors, tick, 4, ack) end
  local server = assert(Server.live(api, 27780, game))
  game:InstallHooks()
  -- The created prompt components of the authority window.
  local nextId = 9000
  g.components = {}
  function g.CreateScreenObstacle(args) nextId = nextId + 1; g.components[nextId] = { args = args }; return nextId end
  function g.CreateTextBox(args) g.components[args.Id].text = args.RawText end
  function g.DestroyTextBox(args) g.components[args.Id].text = nil end
  function g.Destroy(args) g.components[args.Id] = nil end
  g.IdExists = function(args) return args.Id < 9000 or g.components[args.Id] ~= nil end
  return server, api, game
end

-- One 60 Hz frame: the control pump updates the game (Game:Step's exit vote
-- part) and the server steps every third frame (20 Hz).
local function frames60(server, api, game, count)
  for _ = 1, count do
    api.now = api.now + 1 / 60
    server.frame = (server.frame or 0) + 1
    game:UpdateExitVote()
    game:UpdateExitPrompt()
    if server.frame % 3 == 0 then
      -- D080: a joined guest streams one frame per network step (an `up`
      -- when it has nothing else to send), so it stays online.
      for _, conn in ipairs(api.streams or {}) do
        if not conn.closed then conn.incoming = conn.incoming .. frame(Messages.up(0)) end
      end
      assert(server:step())
    end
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

local function joined(server, api, name)
  local conn = api.connect(Messages.hello(name, nil, 2, nil, BinWire.VERSION))
  assert(server:step())
  conn:read()
  api.streams = api.streams or {}
  api.streams[#api.streams + 1] = conn
  return conn
end

local function field(lines, head, key)
  for _, line in ipairs(lines) do
    if line:find("^" .. head .. " ") then return line:match(key .. "=(%S+)") end
  end
end

test("snap2 names are the roster's seat names, also while a seat's hero is not readable in the room", function()
  local server, api, game = authority()
  local p2 = joined(server, api, "P2")
  -- Seat 2's hero leaves the actor list (a door transition, a moment the stock unit
  -- cannot be read): its name is a seat property and stays (lang review (b)).
  local read = game.ReadActors
  function game:ReadActors()
    local actors = read(self)
    for i = #actors.heroes, 1, -1 do if actors.heroes[i].playerId == 2 then table.remove(actors.heroes, i) end end
    return actors
  end
  frames60(server, api, game, 6)
  local snap = lastSnap2(p2)
  eq(snap.names[1], "Host"); eq(snap.names[2], "P2", "seat 2 named without its hero")
  eq(snap.names[3], false, "an empty seat has no name")
  eq(snap.hud[2], false, "the hud still follows the hero")
end)

test("(a) guest seat 2 starts, host confirms through the control queue: go at once via the stock door use", function()
  local server, api, game = authority()
  local p2 = joined(server, api, "P2")
  frames60(server, api, game, 6)
  p2.incoming = frame(Messages.exitVote("start", 300))
  frames60(server, api, game, 3)
  eq(game.exitVote.phase, "voting")
  eq(game.exitVote.vote.initiator, 2); eq(game.exitVote.vote.door, 300)
  frames60(server, api, game, 3)
  local exit = lastSnap2(p2).room.exit
  eq(exit.door, 300); eq(exit.initiator, 2); eq(exit.to, "F_Combat02"); eq(exit.reward, "ZeusUpgrade")
  eq(list(exit.votes), "pending,confirm,offline,offline"); eq(exit.left > 29 and exit.left <= 30, true)
  -- The authority window shows the same prompt (stock text boxes).
  local prompt = game.exitPrompt
  eq(prompt.shown, true)
  eq(g.components[prompt.ids.title].text, "Exit vote by P2: door 300 -> F_Combat02 (ZeusUpgrade)")
  -- The authority window sits nobody (D049): no "(you)".
  eq(g.components[prompt.ids.votes].text, "Host undecided | P2 confirmed | Seat 3 offline | Seat 4 offline")
  eq(g.components[prompt.ids.timer].text:match("^Time left %d+ s$") ~= nil, true)
  -- The host's CLI: exit confirm 1 through the console and the control callback.
  local console = Console.new(game.session)
  local reply = Console.execute(console, "exit confirm 1 req=abc", { command = function(words)
    if words[1] == "exit" then return game:ExitVoteCommand(words) end
  end })
  eq(reply:match("^OK exit confirm seat=1 status=go req=abc"), "OK exit confirm seat=1 status=go req=abc", reply)
  eq(list(g.doorUses), "300", "stock AttemptUseDoor ran once with the voted door")
  eq(#g.teleports, 0, "no teleport on go")
  local lines = game:ExitVoteLines()
  eq(field(lines, "exitLast", "result"), "go")
  local elapsed = tonumber(field(lines, "exitLast", "elapsed"))
  eq(elapsed < 1, true, "go well before the deadline: " .. elapsed)
  local guest = nil
  for _, line in ipairs(lines) do if line:find("^exitRequest seat=2 ") then guest = line end end
  eq(guest:match("source=(%S+)"), "guest"); eq(guest:match("status=(%S+)"), "started")
  -- The room changes after the stock LeaveRoom: the arrival is recorded.
  game.current = { room = { Name = "F_Combat02" }, load = { id = 8, name = "F_Combat02" } }
  frames60(server, api, game, 3)
  eq(game.exitVote.last.arrivedRoom, "F_Combat02"); eq(game.exitVote.last.arrivedInst, 8)
  eq(lastSnap2(p2).room.exit, nil, "no prompt in the new room")
  eq(game.exitPrompt.shown, false)
  eq(errors(p2), "")
end)

test("(b) host's stock door use starts the vote; both cancel: void, no door use", function()
  local server, api, game = authority()
  local p2 = joined(server, api, "P2")
  frames60(server, api, game, 3)
  g.AttemptUseDoor(g.MapState.OfferedExitDoors[300], {}) -- the engine's use event (OnUseEvents)
  eq(#g.doorUses, 0, "intercepted: not left")
  eq(game.exitVote.vote.initiator, 1); eq(game.exitDoorUses, 1)
  frames60(server, api, game, 3)
  eq(list(lastSnap2(p2).room.exit.votes), "confirm,pending,offline,offline")
  eq(game:ExitVoteCommand({ "exit", "cancel", "1" }):match("^OK exit cancel seat=1 status=cancel") ~= nil, true)
  p2.incoming = frame(Messages.exitVote("cancel"))
  frames60(server, api, game, 3)
  eq(game.exitVote.phase, "idle"); eq(game.exitVote.last.result, "void"); eq(game.exitVote.last.reason, "all cancelled")
  eq(#g.doorUses, 0, "no door use"); eq(g.CurrentRun.CurrentRoom.Leaving, nil, "room unchanged")
  frames60(server, api, game, 3)
  eq(lastSnap2(p2).room.exit.res, "void", "the result is shown briefly")
  eq(g.components[game.exitPrompt.ids.timer].text, "Result: cancelled by everyone")
end)

test("(c) host starts, guest silent: at the deadline both heroes go to the door, then the stock door use", function()
  local server, api, game = authority()
  local p2 = joined(server, api, "P2")
  frames60(server, api, game, 3)
  local reply = game:ExitVoteCommand({ "exit", "start", "1" })
  eq(reply:match("^OK exit start seat=1 status=started") ~= nil, true, reply)
  eq(game.exitVote.vote.door, 300, "default door: the usable one")
  frames60(server, api, game, 60 * 29)
  eq(game.exitVote.phase, "voting", "29 s: still voting")
  eq(#g.doorUses, 0)
  frames60(server, api, game, 60 * 1 + 6)
  eq(game.exitVote.last.result, "timeout")
  eq(list(g.teleports), "40000,40002", "every online hero teleported")
  eq(list(g.doorUses), "300")
  local teleport = game.exitVote.last.teleport
  for seat, distance in teleport:gmatch("(%d):([%d.]+)") do
    eq(tonumber(distance) < 200, true, "seat " .. seat .. " next to the door: " .. distance)
  end
  local elapsed = game.exitVote.last.decidedAt - game.exitVote.last.t0
  eq(elapsed >= 30 and elapsed < 30.1, true, "decided at the deadline: " .. elapsed)
  eq(errors(p2), "")
end)

test("refusals: locked door, offline/watch, stale; a locked door keeps the stock refusal; any roster seat via the queue", function()
  local server, api, game = authority()
  local p2 = joined(server, api, "P2")
  frames60(server, api, game, 3)
  p2.incoming = frame(Messages.exitVote("start", 301))
  frames60(server, api, game, 3)
  eq(errors(p2), "exitVote start: exit is locked (ReadyToUse=false)")
  p2.incoming = frame(Messages.exitVote("confirm"))
  frames60(server, api, game, 3)
  eq(errors(p2), "exitVote confirm: no exit vote")
  p2.incoming = frame({ t = "exitVote", op = "start", door = 300, seat = 1 })
  frames60(server, api, game, 3)
  eq(errors(p2), "invalid exitVote")
  g.AttemptUseDoor(g.MapState.OfferedExitDoors[301], {})
  eq(g.cannotUse, 1, "the stock function refused the locked door itself")
  eq(game.exitVote.phase, "idle")
  g.CurrentRun.CurrentRoom.blocked = true
  local reply = game:ExitVoteCommand({ "exit", "start", "1", "300" })
  eq(reply:match("^ERR exit start seat=1 door=300 room exits not ready") ~= nil, true, reply)
  g.CurrentRun.CurrentRoom.blocked = nil
  -- Every seat may use the control queue (D049: no seat is special).
  local seat2 = game:ExitVoteCommand({ "exit", "confirm", "2" })
  eq(seat2:match("^ERR exit confirm seat=2 no exit vote") ~= nil, true, seat2)
  eq(game:ExitVoteCommand({ "exit", "confirm", "3" }):match("not in the roster") ~= nil, true)
  eq(game:ExitVoteCommand({ "exit", "bogus", "1" }):match("^ERR usage") ~= nil, true)
  game.roomSync.phase = "waiting"
  eq(game:ExitVoteCommand({ "exit", "start", "1" }):match("D036 barrier") ~= nil, true, "not while the room starts")
  game.roomSync.phase = "running"
  -- Without a player server the host's door use is the stock one.
  game.roomSyncClock = nil
  g.AttemptUseDoor(g.MapState.OfferedExitDoors[300], {})
  eq(list(g.doorUses), "300", "stock door use unchanged")
end)

test("a guest that drops mid-vote stops blocking; the host alone confirms", function()
  local server, api, game = authority()
  local p2 = joined(server, api, "P2")
  frames60(server, api, game, 3)
  game:ExitVoteCommand({ "exit", "start", "1", "300" })
  eq(game.exitVote.phase, "voting")
  p2:close()
  frames60(server, api, game, 6)
  eq(game.exitVote.last.result, "go", "the only online seat had confirmed")
  eq(list(g.doorUses), "300")
end)

-- ---------------------------------------------------------------- guest
local function guestClient()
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
  local view = View.new()
  local client = assert(Connection.connect(api, 27780, "Guest", "127.0.0.1", false, view))
  local binEnc = BinWire.newEncoder()
  local function push(msg)
    local bytes = msg.t == "snap2" and BinWire.encodeSnap(binEnc, msg) or Codec.encode(msg)
    inbox = inbox .. header(#bytes) .. bytes
  end
  push({ t = "welcome", protocol = 1, playerId = 2, maxPlayers = 2, bin = BinWire.VERSION })
  assert(client:poll())
  local function outgoing(t)
    local out = {}
    for _, bytes in ipairs(sent) do
      local msg = Codec.decode(bytes:sub(5))
      if msg.t == t then out[#out + 1] = bytes end
    end
    return out
  end
  return client, view, push, outgoing, function(dt) now = now + dt end, function() return now end
end

test("guest gate: a local door use stays refused and becomes exitVote start; the authority receives it", function()
  local client, view, _, outgoing = guestClient()
  local gg = { calls = {} }
  gg.AttemptUseDoor = function() gg.calls.AttemptUseDoor = (gg.calls.AttemptUseDoor or 0) + 1 end
  gg.LeaveRoom = function() gg.calls.LeaveRoom = (gg.calls.LeaveRoom or 0) + 1 end
  local state = Gate.new()
  Gate.install(state, gg, "test")
  state.exitVoteFromDoor = view.exitVote -- reload.lua: the same Client:exitVote as the CLI and the prompt
  gg.AttemptUseDoor({ ObjectId = 300, Name = "TravelDoor03" }, {})
  eq(gg.calls.AttemptUseDoor, nil, "stock door use never ran locally")
  eq(gg.calls.LeaveRoom, nil, "no local LeaveRoom")
  eq(state.rejected.AttemptUseDoor, 1, "gateInteract count unchanged in meaning")
  local frames_ = outgoing("exitVote")
  eq(#frames_, 1)
  local msg = Codec.decode(frames_[1]:sub(5))
  eq(msg.op, "start"); eq(msg.door, 300)
  local lines = {}
  GateStatus.lines(state, gg, lines)
  local line
  for _, l in ipairs(lines) do if l:find("^gateExitVote ") then line = l end end
  eq(line, "gateExitVote exitVoteFromDoor=1 sent=1 failed=0 last=start_door=300")
  eq(client.sent.allowed.exitVote, 1)
  -- The same bytes arrive at the authority as seat 2.
  local server, api, game = authority()
  local p2 = joined(server, api, "P2")
  frames60(server, api, game, 3)
  p2.incoming = frames_[1]
  frames60(server, api, game, 3)
  eq(game.exitVote.vote.initiator, 2); eq(game.exitVote.vote.door, 300)
  eq(#g.doorUses, 0, "the authority does not leave on a start")
  -- Without a client the use is still refused and counted as failed.
  state.exitVoteFromDoor = nil
  gg.AttemptUseDoor({ ObjectId = 300 }, {})
  eq(state.exitFromDoor.failed, 1); eq(state.rejected.AttemptUseDoor, 2)
end)

test("guest prompt: view shows room.exit with stock text boxes and counts down locally", function()
  local client, view, push, outgoing, advance, now = guestClient()
  local nextId, comps = 5000, {}
  local gg = {
    CurrentRun = { CurrentRoom = { Name = "F_Combat01", H2TGuestStarted = true } },
    CreateScreenObstacle = function(args) nextId = nextId + 1; comps[nextId] = { args = args }; return nextId end,
    CreateTextBox = function(args) comps[args.Id].text = args.RawText end,
    DestroyTextBox = function(args) comps[args.Id].text = nil end,
    Destroy = function(args) comps[args.Id] = nil end,
  }
  gg.IdExists = function(args) return comps[args.Id] ~= nil or args.Id == 40000 end
  for _, name in ipairs({ "SetThingProperty", "SetUnitProperty", "SetScale", "RemoveFromGroup", "UseableOff",
    "SetInvulnerable", "Activate", "LoadPackages", "CreateAnimation", "SetAnimation", "SetAngle", "SetGoalAngle",
    "Teleport", "SetAlpha", "SetColor", "StopAnimation" }) do gg[name] = function() end end
  gg.GetLocation = function() return { X = 0, Y = 0 } end
  gg.SpawnObstacle = function() nextId = nextId + 1; comps[nextId] = {}; return nextId end
  gg.SpawnUnit = gg.SpawnObstacle
  local tick = 0
  local function snap(exit, names)
    tick = tick + 1
    push(Messages.snap2(tick, tick * 0.05, { name = "F_Combat01", inst = 7, exits = true, combat = false,
      sync = "running", wait = {}, exit = exit }, { 0, 0 },
      { { k = "7:1", c = "hero", s = 1, x = 50, y = 60 }, { k = "7:2", c = "hero", s = 2, x = 100, y = 200 } },
      { false, false }, names or { "Host", "Guest" }))
  end
  local exit = { id = 4, door = 300, to = "F_Combat02", reward = "ZeusUpgrade", initiator = 1, t0 = 100, deadline = 130,
    left = 25, votes = { "confirm", "pending" } }
  -- reload.lua: the view's answer starts Gate.follow; the fresh record is bound to inst 7.
  local function step(names)
    advance(0.05)
    assert(client:poll())
    local follow = View.update(view, gg, now(), 2, 40000, gg.CurrentRun.CurrentRoom.Name)
    if follow then gg.CurrentRun.CurrentRoom = { Name = follow, H2TGuestView = true, H2TGuestStarted = true } end
  end
  for _ = 1, 8 do snap(exit); step() end
  local p = view.exitPrompt
  eq(p.shown, true)
  eq(comps[p.ids.title].text, "Exit vote by Host: door 300 -> F_Combat02 (ZeusUpgrade)")
  eq(comps[p.ids.votes].text, "Host confirmed | Guest (you) undecided")
  eq(comps[p.ids.timer].text, "Time left 25 s")
  advance(3.2)
  View.update(view, gg, now(), 2, 40000, "F_Combat01")
  eq(comps[p.ids.timer].text, "Time left 22 s", "counts down from the snapshot's arrival")
  -- The prompt's stock Confirm button click calls the same function as the CLI (legacy ImGui draw removed in D102).
  eq(ExitPrompt.draw, nil, "ExitPrompt.draw removed (D102 Bucket A)")
  local pressed = {}
  ExitPrompt.click(p, "confirm", function(op) pressed[#pressed + 1] = op; return view.exitVote(op) end)
  eq(list(pressed), "confirm")
  local sentFrames = outgoing("exitVote")
  eq(Codec.decode(sentFrames[#sentFrames]:sub(5)).op, "confirm")
  -- Readback lines.
  local lines = {}
  View.lines(view, gg, lines)
  local text = table.concat(lines, "\n")
  eq(text:match("exitState id=4 door=300 to=F_Combat02 reward=ZeusUpgrade initiator=1 left=25.0 votes=confirm,pending res=none") ~= nil, true, text)
  eq(text:match("exitSent n=1 op=confirm") ~= nil, true)
  eq(text:match("exitPromptText key=title id=%d+ exists=true text=Exit vote by Host: door 300") ~= nil, true)
  -- The vote ends: the prompt goes.
  for _ = 1, 3 do snap(nil); step({}) end
  eq(p.shown, false); eq(next(p.ids), nil, "components destroyed")
end)

test("guest door: unlocked exit gets a minimal use table; local Use sends exitVote start; locked again unbinds", function()
  local client, view, push, outgoing, advance, now = guestClient()
  local gg = { calls = {}, attached = {}, useable = {} }
  local stockNames = { "AttemptUseDoor", "LeaveRoom", "RecordUse", "SetupObstacle", "StartRoom", "RunEventsGeneric" }
  for _, name in ipairs(stockNames) do gg[name] = function() gg.calls[name] = (gg.calls[name] or 0) + 1 end end
  gg.CurrentRun = { CurrentRoom = { Name = "F_Combat01", H2TGuestStarted = true }, Hero = { ObjectId = 40000 } }
  gg.SessionState, gg.SessionMapState = { MapLoads = 1 }, {}
  gg.IdExists = function(args) return args.Id == 300 or args.Id == 40000 or (args.Id or 0) > 5000 end
  gg.GetName = function(args) return args.Id == 300 and "TravelDoor03" or nil end
  gg.AttachLua = function(args) gg.attached[args.Id] = args.Table end
  gg.UseableOn = function(args) gg.useable[args.Id] = true end
  gg.UseableOff = function(args) gg.useable[args.Id] = false end
  local nextId = 6000
  for _, name in ipairs({ "SetThingProperty", "SetUnitProperty", "SetScale", "RemoveFromGroup", "SetInvulnerable",
    "Activate", "LoadPackages", "CreateAnimation", "SetAnimation", "SetAngle", "SetGoalAngle", "Teleport", "SetAlpha",
    "SetColor", "StopAnimation", "Destroy", "CreateTextBox", "DestroyTextBox", "SetLifeProperty" }) do gg[name] = function() end end
  gg.GetLocation = function() return { X = 0, Y = 0 } end
  gg.SpawnObstacle = function() nextId = nextId + 1; return nextId end
  gg.SpawnUnit = gg.SpawnObstacle
  gg.CreateScreenObstacle = gg.SpawnObstacle
  -- Stock OnUsed (InteractLogic.lua:303-353), as the engine's use event runs it.
  local function onUsed(usee)
    if usee == nil then return end
    if not usee.ManualRecordUse and usee.ObjectId ~= nil then gg.RecordUse(usee.ObjectId, usee.Name) end
    gg.RunEventsGeneric(usee.OnUseEvents, usee)
    if usee.OnUsedFunctionName ~= nil then gg[usee.OnUsedFunctionName](usee, usee.OnUsedFunctionArgs, {}) end
  end
  local state = Gate.new()
  Gate.install(state, gg, "test")
  state.exitVoteFromDoor = view.exitVote
  view.puppets.doorUse = function(id) return Gate.exitVoteFromDoor(state, id) end -- reload.lua
  local tick = 0
  local function snap(st)
    tick = tick + 1
    push(Messages.snap2(tick, tick * 0.05, { name = "F_Combat01", inst = 7, exits = st == "unlocked", combat = false,
      sync = "running", wait = {} }, { 0, 0 },
      { { k = "7:1", c = "hero", s = 1, x = 50, y = 60 }, { k = "7:2", c = "hero", s = 2, x = 100, y = 200 },
        { k = "7:3", c = "obj", id = 300, n = "TravelDoor03", sub = "door", st = st, x = 1000, y = 200 } }, { false, false }))
  end
  local function step()
    advance(0.05)
    assert(client:poll())
    local follow = View.update(view, gg, now(), 2, 40000, gg.CurrentRun.CurrentRoom.Name)
    if follow then gg.CurrentRun.CurrentRoom = { Name = follow, H2TGuestView = true, H2TGuestStarted = true } end
  end
  for _ = 1, 8 do snap("locked"); step() end
  eq(gg.useable[300], false, "locked: taken over, not usable")
  eq(gg.attached[300], nil, "no table while locked")
  for _ = 1, 4 do snap("unlocked"); step() end
  eq(gg.useable[300], true, "unlocked: usable")
  local tbl = gg.attached[300]
  eq(tbl.OnUsedFunctionName, "H2TGuestExitDoor"); eq(tbl.ManualRecordUse, true); eq(tbl.OnUseEvents, nil)
  local before = state.rejected.RunEventsGeneric or 0
  onUsed(tbl) -- the local hero presses Use at the door
  local frames_ = outgoing("exitVote")
  eq(#frames_, 1)
  local msg = Codec.decode(frames_[1]:sub(5))
  eq(msg.op, "start"); eq(msg.door, 300)
  for _, name in ipairs(stockNames) do eq(gg.calls[name], nil, name .. " stock body never ran") end
  eq(state.rejected.RecordUse, nil, "RecordUse not even attempted")
  eq(state.rejected.AttemptUseDoor, nil); eq(state.rejected.RunEventsGeneric or 0, before, "no refusal counted")
  local lines = {}
  GateStatus.lines(state, gg, lines)
  View.lines(view, gg, lines)
  local text = table.concat(lines, "\n")
  eq(text:match("gateExitVote exitVoteFromDoor=1 sent=1 failed=0 last=start_door=300") ~= nil, true, text)
  eq(text:match("exitDoors bound=300:useable binds=1 unbinds=0 uses=1") ~= nil, true, text)
  for _ = 1, 3 do snap("locked"); step() end
  eq(gg.useable[300], false, "locked again: not usable")
  eq(gg.attached[300].OnUsedFunctionName, nil, "inert table")
  onUsed(gg.attached[300])
  eq(#outgoing("exitVote"), 1, "an inert table sends nothing")
  eq(state.rejected.RecordUse, nil)
  -- The same bytes reach the authority as seat 2's start.
  local server, api, game = authority()
  local p2 = joined(server, api, "P2")
  frames60(server, api, game, 3)
  p2.incoming = frames_[1]
  frames60(server, api, game, 3)
  eq(game.exitVote.vote.initiator, 2); eq(game.exitVote.vote.door, 300)
end)

test("VoteTargetCheck accepts nameless UseEscapeDoor obstacles (Hub_PreRun 420947/555784)", function()
  local _, _, game = authority()
  g.MapState.ActiveObstacles = {
    [420947] = { ObjectId = 420947, OnUsedFunctionName = "UseEscapeDoor" },
    [555784] = { ObjectId = 555784, OnUsedFunctionName = "UseEscapeDoor" },
  }
  g.IsUseable = function() return true end
  local obj1, kind1 = game:VoteTargetCheck(420947)
  eq(obj1, g.MapState.ActiveObstacles[420947], "420947 checked without Name")
  eq(kind1, "vote")
  local obj2, kind2 = game:VoteTargetCheck(555784)
  eq(obj2, g.MapState.ActiveObstacles[555784], "555784 checked without Name")
  eq(kind2, "vote")
end)

print(("%d passed, %d failed"):format(passed, failures))
if failures > 0 then os.exit(1) end
