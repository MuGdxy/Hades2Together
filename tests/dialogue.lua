-- Dialogue as state (D056) and the choice vote (D057): the pure state machine
-- (authority/dialogue.lua), the protocol (talk message, snap2 room.dlg,
-- hud.blk, the guest send whitelist), the authority path (real hack/game.lua
-- + authority/server.lua with a modeled stock narrative: a seat's NPC use,
-- initiator-only advance, the vote over the wire, delivery to the stock
-- waiter once, input blocked while a dialogue plays), and the guest window
-- (client/dialogue_view.lua through client/view.lua, Client:talk).
--   texlua tests/dialogue.lua
-- Runs without a game or luasocket. The real stock flow (Main.lua scheduler,
-- NarrativeLogic.lua, InteractLogic.lua) is tests/dialogue_stock.lua.

local logs = {}
local g
local env = setmetatable({
  _PLUGIN = { plugins_mod_folder_path = "src" },
  config = { exitVoteSeconds = 30 },
  rom = { log = { info = function(text) logs[#logs + 1] = text end, warning = function(text) logs[#logs + 1] = "W " .. text end },
    data = {} },
}, { __index = _G })
env._G = env
local modules = {}
function env.import(path)
  if not modules[path] then
    local file = path:match("^test/(.*)$")
    modules[path] = assert(loadfile(file and ("tools/testpkg/" .. file) or ("src/" .. path), "t", env))()
  end
  return modules[path]
end

local Codec = env.import("protocol/codec.lua")
local Messages = env.import("protocol/messages.lua")
local Session = env.import("protocol/session.lua")
local Dialogue = env.import("authority/dialogue.lua")
local WorldView = env.import("hack/world_view.lua")
local Server = env.import("authority/server.lua")
local Game = env.import("hack/game.lua")
local Connection = env.import("client/connection.lua")
local View = env.import("client/view.lua")
local Gate = env.import("hack/guest_gate.lua")
local DialogueView = env.import("client/dialogue_view.lua")
local Own = env.import("client/own_seat.lua")

local failures, passed = 0, 0
local function test(name, fn)
  local ok, err = xpcall(fn, debug.traceback)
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

local LINE = { speaker = "NPC_Test_01", key = "Test_0001", portrait = "Portrait_Test_01", wait = "advance" }
local CHOICE = { key = "Choice_TestPrompt", narration = true, choices = { "Choice_TestDecline", "Choice_TestAccept" },
  wait = "choice" }

local function choiceLine(initiator, online, now)
  local d = Dialogue.new()
  Dialogue.start(d, "TestChoice01", initiator, "NPC_Test_01", now or 100, 1)
  Dialogue.showLine(d, CHOICE, now or 100, 2, 30)
  return d
end

-- ------------------------------------------------------------ pure state
test("only the initiator advances a line without choices; one delivery", function()
  local d = Dialogue.new()
  Dialogue.start(d, "TestTalk01", 2, "NPC_Test_01", 100, 1)
  eq(Dialogue.advance(d, 2, { 1, 2 }), nil, "no line yet")
  Dialogue.showLine(d, LINE, 100, 2, 30)
  local ok, why = Dialogue.advance(d, 1, { 1, 2 })
  eq(ok, nil); eq(why, "only the initiator (seat 2) advances")
  eq(Dialogue.advance(d, 2, { 1, 2 }), "advance")
  eq(Dialogue.advance(d, 2, { 1, 2 }), "pending", "a repeated press waits for the same delivery")
  local p = Dialogue.take(d)
  eq(p.kind, "advance"); eq(p.seat, 2)
  Dialogue.delivered(d, p, 101, 3)
  eq(Dialogue.take(d), nil, "delivered once")
  ok, why = Dialogue.vote(d, 2, 1, { 1, 2 }, 101, 3)
  eq(ok, nil); eq(why, "line has no choices")
end)

test("the initiator offline: the representative seat (lowest online) advances", function()
  local d = Dialogue.new()
  Dialogue.start(d, "TestTalk01", 2, nil, 100, 1)
  Dialogue.showLine(d, LINE, 100, 2, 30)
  eq(Dialogue.advance(d, 1, { 1 }), "advance")
end)

test("every online seat voted: the majority at once", function()
  local d = choiceLine(1)
  eq(Dialogue.vote(d, 2, 2, { 1, 2, 3 }, 101, 3), "voted")
  eq(Dialogue.vote(d, 3, 2, { 1, 2, 3 }, 101, 3), "voted")
  eq(Dialogue.vote(d, 1, 1, { 1, 2, 3 }, 102, 4), "decided")
  eq(d.line.vote.result, 2); eq(d.line.vote.reason, "majority")
  local ok, why = Dialogue.vote(d, 1, 2, { 1, 2, 3 }, 103, 5)
  eq(ok, nil); eq(why, "already decided (option 2)")
  eq(Dialogue.take(d).k, 2)
end)

test("a tie: the initiator's vote", function()
  local d = choiceLine(2)
  Dialogue.vote(d, 1, 1, { 1, 2 }, 101, 3)
  eq(Dialogue.vote(d, 2, 2, { 1, 2 }, 101, 3), "decided")
  eq(d.line.vote.result, 2); eq(d.line.vote.reason, "tie initiator")
  -- The initiator voted for none of the tied options (3 seats: 1, 2, 3 votes).
  d = Dialogue.new()
  Dialogue.start(d, "Three", 3, nil, 100, 1)
  Dialogue.showLine(d, { key = "K", choices = { "A", "B", "C" }, wait = "choice" }, 100, 2, 30)
  Dialogue.vote(d, 1, 2, { 1, 2, 3, 4 }, 101, 3)
  Dialogue.vote(d, 2, 3, { 1, 2, 3, 4 }, 101, 3)
  Dialogue.vote(d, 3, 1, { 1, 2, 3, 4 }, 101, 3)
  eq(Dialogue.vote(d, 4, 3, { 1, 2, 3, 4 }, 101, 3), "decided")
  eq(d.line.vote.result, 3, "2 votes for option 3"); eq(d.line.vote.reason, "majority")
end)

test("the deadline: the majority of the votes cast (one seat does not vote)", function()
  local d = choiceLine(2)
  eq(Dialogue.vote(d, 1, 1, { 1, 2 }, 101, 3), "voted")
  eq(Dialogue.update(d, { 1, 2 }, 129.9, 4), nil, "before the deadline")
  eq(Dialogue.update(d, { 1, 2 }, 130, 5), "decided")
  eq(d.line.vote.result, 1); eq(d.line.vote.reason, "deadline majority")
end)

test("the deadline without a vote: the initiator decides; others are refused", function()
  local d = choiceLine(2)
  eq(Dialogue.update(d, { 1, 2 }, 130, 5), nil)
  eq(d.line.vote.waitInitiator, true)
  local view = Dialogue.view(d, 131, 2)
  eq(view.vote.dec, 2, "snap2 names the deciding seat")
  local ok, why = Dialogue.vote(d, 1, 1, { 1, 2 }, 131, 6)
  eq(ok, nil); eq(why, "time is up: seat 2 decides")
  eq(Dialogue.vote(d, 2, 1, { 1, 2 }, 140, 7), "decided")
  eq(d.line.vote.result, 1); eq(d.line.vote.reason, "initiator")
end)

test("the deadline without a vote and the initiator offline: the representative seat decides", function()
  local d = choiceLine(2)
  Dialogue.update(d, { 1, 3 }, 130, 5)
  local ok, why = Dialogue.vote(d, 3, 1, { 1, 3 }, 131, 6)
  eq(ok, nil); eq(why, "time is up: seat 1 decides")
  eq(Dialogue.vote(d, 1, 2, { 1, 3 }, 131, 6), "decided"); eq(d.line.vote.result, 2)
end)

test("offline seats do not take part: a dropped seat's vote is cleared", function()
  local d = choiceLine(1)
  local ok, why = Dialogue.vote(d, 3, 1, { 1, 2 }, 101, 3)
  eq(ok, nil); eq(why, "seat 3 is offline")
  Dialogue.vote(d, 2, 1, { 1, 2 }, 101, 3)
  -- Seat 2 drops: its vote is gone and seat 1 alone completes the vote.
  eq(Dialogue.update(d, { 1 }, 102, 4), nil)
  eq(d.line.vote.votes[2], nil); eq(d.line.vote.dropped, 1)
  eq(Dialogue.vote(d, 1, 2, { 1 }, 103, 5), "decided"); eq(d.line.vote.result, 2)
  -- Out of range options are refused.
  d = choiceLine(1)
  ok, why = Dialogue.vote(d, 1, 3, { 1 }, 101, 3)
  eq(ok, nil); eq(why, "no option 3 (1-2)")
end)

test("view and status lines", function()
  local d = choiceLine(2)
  Dialogue.vote(d, 1, 1, { 1, 2 }, 105, 3)
  local view = Dialogue.view(d, 110, 3)
  eq(view.name, "TestChoice01"); eq(view.by, 2); eq(view.src, "NPC_Test_01"); eq(view.n, 1)
  eq(view.wait, "choice"); eq(list(view.ch), "Choice_TestDecline,Choice_TestAccept"); eq(view.nar, true)
  eq(list(view.vote.votes), "1,0,-1"); eq(view.vote.left, 20)
  eq(Messages.validDialogue(view), true)
  local lines = Dialogue.lines(d, 110, 3)
  eq(lines[1]:match("^talk phase=playing serial=1 lines=1"), "talk phase=playing serial=1 lines=1")
  eq(lines[3]:find("talkLine n=1 wait=choice", 1, true) ~= nil, true)
  eq(lines[3]:find("votes=1:1,2:0,3:-1", 1, true) ~= nil, true)
  Dialogue.lineDone(d, 111, 4)
  Dialogue.finish(d, 112, 5)
  eq(Dialogue.view(d, 112, 3), nil, "no dialogue: no room.dlg")
end)

-- ------------------------------------------------------------ protocol
test("protocol: talk message, room.dlg, hud.blk, the send whitelist", function()
  eq(Messages.validTalk(Messages.talk("advance")), true)
  eq(Messages.validTalk(Messages.talk("vote", 2)), true)
  eq(Messages.validTalk(Messages.talk("vote")), false, "vote needs k")
  eq(Messages.validTalk(Messages.talk("advance", 1)), false, "advance takes no k")
  eq(Messages.validTalk(Messages.talk("vote", 9)), false, "at most 8 options")
  eq(Messages.validTalk({ t = "talk", op = "vote", k = 1, seat = 2 }), false, "the transport supplies the seat")
  eq(Messages.validTalk(Messages.talk("use")), false, "use is not a guest talk op")
  local dlg = { id = 1, name = "TestChoice01", by = 2, n = 1, key = "Choice_TestPrompt", nar = true, wait = "choice",
    ch = { "Choice_TestDecline", "Choice_TestAccept" }, vote = { left = 3.5, votes = { 1, 0 } } }
  local snap = Messages.snap2(10, 1.5, { name = "F_Story01", inst = 3, exits = false, combat = false, dlg = dlg },
    { 0, 0 }, {}, { { hp = 30, mhp = 30, mp = 0, mmp = 0, blk = true }, false }, { "Guest1", false })
  eq(Messages.validSnap2(snap), true)
  local decoded = assert(Codec.decode(Codec.encode(snap)))
  eq(Messages.validSnap2(decoded), true, "codec round trip")
  eq(decoded.room.dlg.ch[2], "Choice_TestAccept")
  local function with(key, value)
    local copy = {}
    for k, v in pairs(dlg) do copy[k] = v end
    copy[key] = value
    snap.room.dlg = copy
    return Messages.validSnap2(snap)
  end
  eq(with("raw", "Hello there."), true, "raw text")
  eq(with("raw", "bad\nline"), false, "no control characters")
  eq(with("ch", {}), false, "a choice line has options")
  eq(with("wait", "advance"), false, "options only on a choice line")
  eq(with("vote", { left = 1, votes = { 3, 0 } }), false, "vote within the options")
  eq(with("vote", { left = 1, votes = { 1, -1 }, res = 2, dec = 1 }), true)
  eq(with("key", "has space"), false, "stock help text key")
  eq(with("extra", 1), false, "unknown field")
  snap.room.dlg = dlg
  snap.hud[1].blk = false
  eq(Messages.validSnap2(snap), false, "blk is only ever true")
  eq(Connection.SEND.talk, "choice", "whitelisted as a choice")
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
      local out = frames(self.sent)
      self.sent = ""
      return out
    end
    api.queue[#api.queue + 1] = conn
    return conn
  end
  return api
end

-- Modeled stock narrative (NarrativeLogic.lua shape): PlayTextLines records
-- the textLines (356), sets PlayingTextLines (243/302) and shows each line
-- through the global DisplayTextLine, which waits for NarrativeLineNextInput
-- or, with Choices, for NarrativeLineChoiceInput and reads the chosen
-- component from NotifyResultsTable (985-1009), then plays the choice branch.
-- UseNPC plays the NPC's NextInteractLines (InteractLogic.lua 61-140).
local function stockGame()
  local stock = { ActiveEnemies = {}, LootObjects = {}, _worldTime = 10, NotifyResultsTable = {}, listeners = {},
    PlayingTextLines = false, effects = {}, records = {}, uses = {},
    positions = { [40000] = { X = 0, Y = 0 }, [40002] = { X = 100, Y = 0 }, [500] = { X = 150, Y = 0 } } }
  stock.GameState = { TextLinesRecord = {}, TextLinesChoiceRecord = {} }
  stock.MapState = { ActiveObstacles = {}, OfferedExitDoors = {} }
  stock.CurrentRun = { Hero = { ObjectId = 40000, Name = "PlayerUnit" }, CurrentRoom = { Name = "F_Story01", ActiveEncounters = {} },
    TextLinesRecord = {} }
  for _, name in ipairs(WorldView.WRAPPED) do stock[name] = function() end end
  function stock.GetLocation(args)
    local p = stock.positions[args.Id]
    return p and { X = p.X, Y = p.Y } or nil
  end
  function stock.IdExists() return true end
  function stock.OnProjectileCreation() end
  function stock.OnProjectileDeath() end
  function stock.HasDisplayName() return true end
  local function waitUntil(event)
    stock.listeners[event] = coroutine.running()
    coroutine.yield()
  end
  function stock.HasWaitUntil(event) return stock.listeners[event] ~= nil end
  function stock.notifyExistingWaiters(event)
    local co = stock.listeners[event]
    stock.listeners[event] = nil
    if co then assert(coroutine.resume(co)) end
  end
  function stock.thread(fn, ...)
    local co = coroutine.create(fn)
    assert(coroutine.resume(co, ...))
  end
  function stock.CallFunctionName(name, ...) if name then return stock[name](...) end end
  function stock.RecordUse(id, name) stock.uses[#stock.uses + 1] = name end
  function stock.RunEventsGeneric() end
  function stock.IsGameStateEligible() return true end
  function stock.DisplayTextLine(screen, source, line, parentLine)
    if line.Choices then
      screen.ChoiceIds = {}
      for k in ipairs(line.Choices) do screen.ChoiceIds[k] = 7000 + k end
      waitUntil("NarrativeLineChoiceInput")
      local k = stock.NotifyResultsTable.NarrativeLineChoiceInput - 7000
      local choice = line.Choices[k]
      stock.GameState.TextLinesChoiceRecord[parentLine.Name] = choice.ChoiceText
      for _, sub in ipairs(choice) do stock.DisplayTextLine(screen, source, sub, line) end
    elseif not line.SkipDialogue then
      waitUntil("NarrativeLineNextInput")
    end
    if line.PostLineFunctionName then stock[line.PostLineFunctionName](source) end
    return true
  end
  function stock.PlayTextLines(source, textLines)
    stock.PlayingTextLines = true
    stock.GameState.TextLinesRecord[textLines.Name] = true
    stock.CurrentRun.TextLinesRecord[textLines.Name] = true
    stock.records[#stock.records + 1] = textLines.Name
    local screen = {}
    for _, line in ipairs(textLines) do stock.DisplayTextLine(screen, source, line, textLines) end
    stock.PlayingTextLines = false
  end
  function stock.UseNPC(npc, args, user)
    stock.usedBy = user
    local lines = npc.NextInteractLines
    npc.NextInteractLines = nil
    if lines then stock.PlayTextLines(npc, lines) end
  end
  function stock.TestDecline() stock.effects[#stock.effects + 1] = "decline" end
  function stock.TestAccept() stock.effects[#stock.effects + 1] = "accept" end
  local npc = { Name = "NPC_Test_01", ObjectId = 500, OnUsedFunctionName = "UseNPC", Portrait = "Portrait_Test_01",
    InteractTextLineSets = {
      TestTalk01 = { Name = "TestTalk01",
        { Cue = "/VO/Test_0001", Text = "Hello." },
        { Cue = "/VO/Test_0002", Text = "Second." } },
      TestChoice01 = { Name = "TestChoice01",
        { Text = "Choice_TestPrompt", IgnoreRawText = true, IsNarration = true, Choices = {
          { ChoiceText = "Choice_TestDecline", { Cue = "/VO/Mel_0001", UsePlayerSource = true, Text = "No.", PostLineFunctionName = "TestDecline" } },
          { ChoiceText = "Choice_TestAccept", { Cue = "/VO/Mel_0002", UsePlayerSource = true, Text = "Yes.", PostLineFunctionName = "TestAccept" } },
        } } },
    } }
  stock.ActiveEnemies[500] = npc
  stock.npc = npc
  return stock
end

local function authority()
  local api = socketApi()
  g = stockGame()
  env.rom.game = g
  local session = Session.new("serve", 4)
  local game = Game.new(session, nil)
  game.current = { room = g.CurrentRun.CurrentRoom, load = { id = 7, name = "F_Story01" } }
  function game:ActiveRoom() return self.current.room end
  function game:LoadedRoom(room) if room == self.current.room then return self.current.load end end
  local guest2 = { ObjectId = 40002, Name = "PlayerUnit" }
  function game:BoundGuestUnit(s) if s == 2 then return guest2 end end
  function game:ReadActors()
    local heroes = {}
    for slotSeat, slot in pairs(self.session.slots) do
      if slot.connected then heroes[#heroes + 1] = { id = slotSeat == 1 and 40000 or 40002, kind = "_PlayerUnit",
        x = 1, y = 2, hp = 30, maxHp = 30, alive = true, playerId = slotSeat, facing = 0 } end
    end
    return { heroes = heroes, enemies = {},
      room = { id = self.current.load.id, name = self.current.load.name, exitsUnlocked = false, leaving = false } }
  end
  game.submitted = {}
  function game:PushInput(seat, frame_) game.submitted[#game.submitted + 1] = frame_; return true end
  function game:ViewSnapshot(actors, tick, ack) return WorldView.snapshot(self, g, actors, tick, 2, ack) end
  local server = assert(Server.live(api, 27780, game))
  game.roomSyncClock = api.gettime
  -- The dialogue hooks through the registry (hack/hooks.lua), as Game:InstallHooks syncs them.
  env.import("hack/hooks.lua").sync(game:Hooks(), g, "talk", game:TalkHooks())
  return server, api, game
end

local function frames60(server, api, game, count)
  for _ = 1, count do
    api.now = api.now + 1 / 60
    server.frame = (server.frame or 0) + 1
    game:UpdateTalk()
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

local function joined(server, api, name)
  local conn = api.connect(Messages.hello(name, nil, 2))
  assert(server:step())
  conn:read()
  return conn
end

local function words(line)
  local out = {}
  for w in line:gmatch("%S+") do out[#out + 1] = w end
  return out
end

local function queue(game, name)
  local Npc = env.import("test/npc.lua")
  for k, f in pairs(Npc.methods) do game[k] = f end
  g.IsTextLineEligible = function() return true end
  g.SetNextInteractLines = function(npc, lines) npc.NextInteractLines = lines end
  local npc, why = game:TestNpcQueue("NPC_Test_01", name)
  assert(npc, why)
  return npc
end

local function twoSeats()
  local server, api, game = authority()
  local p1 = joined(server, api, "Guest1")
  local p2 = joined(server, api, "Guest2")
  frames60(server, api, game, 6)
  p1:read(); p2:read()
  return server, api, game, p1, p2
end

test("seat 2 uses the NPC: dialogue started by seat 2, records once, both guests get room.dlg and blk", function()
  local server, api, game, p1, p2 = twoSeats()
  queue(game, "TestTalk01")
  local reply = game:TalkCommand(words("talk use 2 NPC_Test_01"))
  eq(reply:match("^OK talk use seat=2 status=npc NPC_Test_01 started"), "OK talk use seat=2 status=npc NPC_Test_01 started", reply)
  eq(g.usedBy.ObjectId, 40002, "UseNPC user is seat 2's hero")
  eq(list(g.uses), "NPC_Test_01", "stock RecordUse once")
  eq(list(g.records), "TestTalk01", "TextLinesRecord written once")
  eq(game.talk.current.initiator, 2)
  frames60(server, api, game, 3)
  for _, conn in ipairs({ p1, p2 }) do
    local snap = lastSnap2(conn)
    local dlg = snap.room.dlg
    eq(dlg.name, "TestTalk01"); eq(dlg.by, 2); eq(dlg.n, 1); eq(dlg.key, "Test_0001"); eq(dlg.sp, "NPC_Test_01")
    eq(dlg.pt, "Portrait_Test_01"); eq(dlg.wait, "advance"); eq(dlg.nar, nil)
    eq(snap.hud[1].blk, true, "seat 1 blocked"); eq(snap.hud[2].blk, true, "seat 2 blocked")
  end
  -- One per-seat input block state (Game:SeatInputBlock): reason talk for every seat.
  eq(game:SeatInputBlock(1).reasons.talk, true); eq(game:SeatInputBlock(2).reasons.talk, true)
  eq(game:SeatInputBlockLine(), "seatInputBlock 1:talk,2:talk neutralInputs=0")
  -- Input during the dialogue is neutral (audit B #5).
  game:SubmitInput(1, 1, { moveX = 1, moveY = 0, buttons = 1 })
  local f = game.submitted[#game.submitted]
  eq(f.moveX, 0); eq(f.buttons, 0)
  -- Seat 1 advance: refused; seat 2: next line.
  p1.incoming = frame(Messages.talk("advance"))
  frames60(server, api, game, 3)
  eq(errors(p1), "talk advance: only the initiator (seat 2) advances")
  eq(game.talk.line.n, 1, "still line 1")
  p2.incoming = frame(Messages.talk("advance"))
  frames60(server, api, game, 3)
  eq(game.talk.line.n, 2, "line 2")
  eq(lastSnap2(p1).room.dlg.key, "Test_0002")
  p2.incoming = frame(Messages.talk("advance"))
  frames60(server, api, game, 3)
  eq(game.talk.phase, "idle", "dialogue over")
  eq(g.PlayingTextLines, false)
  local snap = lastSnap2(p2)
  eq(snap.room.dlg, nil); eq(snap.hud[2].blk, nil, "input unblocked")
  eq(game:SeatInputBlock(2), nil); eq(game:SeatInputBlockLine(), "seatInputBlock none neutralInputs=1")
  eq(list(g.records), "TestTalk01", "recorded once")
  local lines = game:TalkLines()
  eq(lines[1]:find("counts=advanced:2,deliveredAdvance:2,finished:1,rejected:1,started:1", 1, true) ~= nil, true, lines[1])
end)

local function toChoice()
  local server, api, game, p1, p2 = twoSeats()
  queue(game, "TestChoice01")
  assert(game:SeatUse(2))
  frames60(server, api, game, 3)
  local dlg = lastSnap2(p1).room.dlg
  eq(dlg.wait, "choice"); eq(list(dlg.ch), "Choice_TestDecline,Choice_TestAccept"); eq(dlg.nar, true)
  eq(list(dlg.vote.votes), "0,0")
  p2:read()
  return server, api, game, p1, p2
end

test("choice: two different votes are a tie -> the initiator's (seat 2) option, delivered once", function()
  local server, api, game, p1, p2 = toChoice()
  p1.incoming = frame(Messages.talk("vote", 1))
  frames60(server, api, game, 3)
  eq(list(lastSnap2(p2).room.dlg.vote.votes), "1,0")
  p2.incoming = frame(Messages.talk("vote", 2))
  frames60(server, api, game, 3)
  eq(g.GameState.TextLinesChoiceRecord.TestChoice01, "Choice_TestAccept")
  eq(list(g.effects), "", "the branch line waits for its advance")
  eq(game.talk.lastLine.vote.reason, "tie initiator")
  -- The branch line (Melinoe) is next; its advance ends the dialogue.
  eq(game.talk.line.key, "Mel_0002")
  p2.incoming = frame(Messages.talk("advance"))
  frames60(server, api, game, 3)
  eq(list(g.effects), "accept", "the result took effect once")
  eq(game.talk.phase, "idle")
  eq(game.talk.counts.deliveredChoice, 1)
end)

test("choice: the same vote -> majority", function()
  local server, api, game, p1, p2 = toChoice()
  p1.incoming = frame(Messages.talk("vote", 1))
  p2.incoming = frame(Messages.talk("vote", 1))
  frames60(server, api, game, 3)
  eq(g.GameState.TextLinesChoiceRecord.TestChoice01, "Choice_TestDecline")
  eq(game.talk.lastLine.vote.reason, "majority")
end)

test("choice: one seat does not vote -> the deadline takes the votes cast", function()
  local server, api, game, p1, p2 = toChoice()
  p1.incoming = frame(Messages.talk("vote", 1))
  frames60(server, api, game, 3)
  eq(g.GameState.TextLinesChoiceRecord.TestChoice01, nil, "waits for seat 2 or the deadline")
  frames60(server, api, game, 60 * 30)
  eq(g.GameState.TextLinesChoiceRecord.TestChoice01, "Choice_TestDecline")
  eq(game.talk.lastLine.vote.reason, "deadline majority")
end)

test("choice: nobody votes -> after the deadline the initiator decides; seat 1 is refused", function()
  local server, api, game, p1, p2 = toChoice()
  frames60(server, api, game, 60 * 31)
  eq(lastSnap2(p1).room.dlg.vote.dec, 2)
  p1.incoming = frame(Messages.talk("vote", 1))
  frames60(server, api, game, 3)
  eq(errors(p1), "talk vote: time is up: seat 2 decides")
  p2.incoming = frame(Messages.talk("vote", 2))
  frames60(server, api, game, 3)
  eq(g.GameState.TextLinesChoiceRecord.TestChoice01, "Choice_TestAccept")
  eq(game.talk.lastLine.vote.reason, "initiator")
end)

test("choice: an offline seat does not take part", function()
  local server, api, game, p1, p2 = toChoice()
  p1:close()
  frames60(server, api, game, 6)
  eq(list(lastSnap2(p2).room.dlg.vote.votes), "-1,0", "seat 1 offline")
  p2.incoming = frame(Messages.talk("vote", 1))
  frames60(server, api, game, 3)
  eq(g.GameState.TextLinesChoiceRecord.TestChoice01, "Choice_TestDecline", "seat 2 alone decides at once")
end)

test("a decided choice waits for the stock listener (input delay) and is delivered once", function()
  local server, api, game = toChoice()
  local listener = g.listeners.NarrativeLineChoiceInput
  g.listeners.NarrativeLineChoiceInput = nil -- the stock line is not listening yet
  eq(game:Talk(1, "vote", 2, "cli") ~= nil, true)
  eq(game:Talk(2, "vote", 2, "cli"), "decided")
  frames60(server, api, game, 3)
  eq(game.talk.pending.waiting > 0, true)
  eq(g.GameState.TextLinesChoiceRecord.TestChoice01, nil)
  g.listeners.NarrativeLineChoiceInput = listener
  frames60(server, api, game, 1)
  eq(g.GameState.TextLinesChoiceRecord.TestChoice01, "Choice_TestAccept")
  frames60(server, api, game, 3)
  eq(game.talk.counts.deliveredChoice, 1)
end)

test("console: use out of reach, any rostered seat (no host seat), status", function()
  local server, api, game = twoSeats()
  queue(game, "TestTalk01")
  g.positions[500] = { X = 5000, Y = 0 }
  eq(game:TalkCommand(words("talk use 2")):match("^ERR talk use seat=2 nothing to use in reach"), "ERR talk use seat=2 nothing to use in reach")
  eq(game:TalkCommand(words("talk use 2 NPC_Test_01")):match("^ERR [^\n]*out of reach"), "ERR talk use seat=2 npc NPC_Test_01 is out of reach")
  eq(game:TalkCommand(words("talk advance 2 req=x")):match("^[^\n]*"), "ERR talk advance seat=2 no dialogue line req=x")
  eq(game:TalkCommand(words("talk advance 3")), "ERR talk advance seat=3 is not in the roster")
  eq(game:TalkCommand(words("talk status")):match("^OK talk status"), "OK talk status")
  eq(game:TalkCommand(words("talk frob 1")):match("^ERR usage"), "ERR usage")
end)

-- ---------------------------------------------------------------- guest
test("guest window: room.dlg drawn with stock screen calls, vote line, buttons call Client:talk", function()
  local nextId, comps = 5000, {}
  local gg = {
    ScreenCenterX = 960, ScreenCenterY = 540,
    CreateScreenObstacle = function(args) nextId = nextId + 1; comps[nextId] = { args = args }; return nextId end,
    CreateTextBox = function(args) comps[args.Id].text = args.Text or args.RawText; comps[args.Id].raw = args.RawText end,
    DestroyTextBox = function(args) comps[args.Id].text = nil end,
    Destroy = function(args) comps[args.Id] = nil end,
    SetAnimation = function(args) comps[args.DestinationId].anim = args.Name end,
    LoadPackages = function(args) comps.package = args.Name end,
    PlayTextLines = function() error("the guest never runs the stock narrative") end,
  }
  gg.IdExists = function(args) return comps[args.Id] ~= nil end
  local state = DialogueView.new()
  local dlg = { id = 1, name = "TestTalk01", by = 2, n = 1, key = "Test_0001", sp = "NPC_Test_01", pt = "Portrait_Test_01",
    wait = "advance" }
  DialogueView.update(state, gg, dlg, 1, 10, 10, { "Guest1", "Guest2" })
  eq(state.shown, true)
  eq(comps[state.ids.portrait].anim, "Portrait_Test_01"); eq(comps.package, "Test")
  eq(comps[state.ids.box].args.Name, "DialogueSpeechBubble")
  eq(comps[state.ids.nameplate].text, "NPC_Test_01"); eq(comps[state.ids.box].text, "Test_0001")
  -- Same line again: nothing rebuilt; the next line replaces the components.
  local created = state.created
  DialogueView.update(state, gg, dlg, 1, 11, 10, {})
  eq(state.created, created)
  local choice = { id = 1, name = "TestTalk01", by = 2, n = 2, key = "Choice_TestPrompt", nar = true, wait = "choice",
    ch = { "Choice_TestDecline", "Choice_TestAccept" }, vote = { left = 20, votes = { 1, 0 } } }
  DialogueView.update(state, gg, choice, 1, 12, 12, { "Guest1", "Guest2" })
  eq(state.ids.portrait, nil, "narration: no portrait")
  eq(comps[state.ids.box].args.Name, "NarrationBubble")
  eq(comps[state.ids.choice1].text, "Choice_TestDecline"); eq(comps[state.ids.choice2].text, "Choice_TestAccept")
  eq(comps[state.ids.vote].raw, "Guest1 (you) option 1 | Guest2 undecided -- Time left 20 s")
  DialogueView.update(state, gg, choice, 1, 17.5, 12, { "Guest1", "Guest2" })
  eq(comps[state.ids.vote].raw, "Guest1 (you) option 1 | Guest2 undecided -- Time left 15 s", "counts down locally")
  -- A narration line with a portrait and its own box animation (the Nemesis
  -- choice line, live run 4): the stock NarrationBubble obstacle plays the box
  -- animation, the portrait stays.
  local romance = { id = 2, name = "NemesisBecomingCloserGetFreeItem01", by = 2, n = 2, key = "Choice_NemesisBecomingCloser01",
    pt = "Portrait_Nemesis_Averted_01", box = "NarrationBubbleRomance", nar = true, wait = "choice",
    ch = { "Choice_NemesisDecline", "Choice_NemesisAccept" }, vote = { left = 20, votes = { 0, 0 } } }
  DialogueView.update(state, gg, romance, 1, 13, 13, {})
  eq(state.shown, true)
  eq(comps[state.ids.box].args.Name, "NarrationBubble"); eq(comps[state.ids.box].anim, "NarrationBubbleRomance")
  eq(comps[state.ids.portrait].anim, "Portrait_Nemesis_Averted_01"); eq(state.ids.nameplate, nil)
  eq(comps[state.ids.box].text, "Choice_NemesisBecomingCloser01")
  DialogueView.update(state, gg, choice, 1, 17.5, 12, { "Guest1", "Guest2" })
  local lines = {}
  DialogueView.lines(state, gg, lines)
  eq(lines[1]:find("talkView shown=true id=1 n=2 name=TestTalk01 by=2 wait=choice key=Choice_TestPrompt", 1, true) ~= nil, true, lines[1])
  eq(#lines >= 5, true)
  -- Buttons: the given function (Client:talk) with the option.
  local calls = {}
  local ui = { Begin = function() return true end, End = function() end, TextUnformatted = function() end,
    Button = function(label) return label:find("^2%.") ~= nil end }
  DialogueView.draw(state, ui, function(op, k) calls[#calls + 1] = op .. ":" .. tostring(k); return true end)
  eq(list(calls), "vote:2")
  -- An advance line: only the initiator sees Continue.
  DialogueView.update(state, gg, dlg, 1, 20, 20, {})
  calls = {}
  ui.Button = function() return true end
  DialogueView.draw(state, ui, function(op, k) calls[#calls + 1] = op; return true end)
  eq(#calls, 0, "seat 1 is not the initiator")
  state.seat = 2
  DialogueView.draw(state, ui, function(op, k) calls[#calls + 1] = op; return true end)
  eq(list(calls), "advance")
  -- No dialogue: everything goes.
  DialogueView.update(state, gg, nil, 1, 21, 21, {})
  eq(next(state.ids), nil); eq(state.shown, false)
  for id in pairs(comps) do if type(id) == "number" then error("component left " .. id) end end
end)

test("guest: Client:talk sends the whitelisted talk message; hud.blk pauses the local hero", function()
  local sent = {}
  local api = { gettime = function() return 50 end }
  local inbox = ""
  api.tcp = function()
    return { settimeout = function() return 1 end, connect = function() return 1 end,
      send = function(_, bytes) sent[#sent + 1] = bytes; return #bytes end, close = function() end,
      receive = function(_, n)
        if #inbox == 0 then return nil, "timeout", "" end
        local take = inbox:sub(1, n); inbox = inbox:sub(#take + 1)
        if #take < n then return nil, "timeout", take end
        return take
      end }
  end
  local view = View.new()
  eq(type(view.talkView), "table", "View.new has the dialogue view")
  local client = assert(Connection.connect(api, 27780, "Guest", "127.0.0.1", false, view))
  local bytes = Codec.encode({ t = "welcome", protocol = 1, playerId = 2, maxPlayers = 2 })
  inbox = header(#bytes) .. bytes
  assert(client:poll())
  eq(view.talk("choose", 2), true, "choose is vote")
  eq(view.talk("vote", 9), nil, "invalid")
  local msg = Codec.decode(sent[#sent]:sub(5))
  eq(msg.t, "talk"); eq(msg.op, "vote"); eq(msg.k, 2)
  eq(client.sent.allowed.talk, 1)
  eq(view.talkSent.n, 1, "an invalid request is not sent")
  -- Own seat: hud.blk pauses at the authority position.
  local own = Own.new()
  local snap = { tick = 5, ents = { { k = "7:1", c = "hero", s = 2, x = 10, y = 20 } }, ack = { 0, 3 },
    hud = { false, { hp = 30, mhp = 30, mp = 0, mmp = 0, blk = true } } }
  local action = Own.reconcile(own, snap, 2, 1, false)
  eq(action.kind, "pause"); eq(own.pausedBy, "blocked"); eq(action.x, 10)
end)

test("guest gate: the stock narrative is refused on a guest (D040)", function()
  local found = {}
  for _, name in ipairs(Gate.REJECT) do found[name] = true end
  eq(found.PlayTextLines, true); eq(found.PlayTextLine, true)
end)

print(("%d passed, %d failed"):format(passed, failures))
if failures > 0 then os.exit(1) end
