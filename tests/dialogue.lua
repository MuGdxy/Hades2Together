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

local function choiceLine(talker, mainline, now)
  local d = Dialogue.new()
  Dialogue.start(d, talker, "TestChoice01", "NPC_Test_01", now or 100, 1)
  Dialogue.showLine(d, talker, CHOICE, now or 100, 2, 30, mainline)
  return d
end

local function line(d, seat) return Dialogue.session(d, seat).line end

-- ------------------------------------------------------------ pure state
test("D063: each seat has its own session; only the talker advances; one delivery", function()
  local d = Dialogue.new()
  Dialogue.start(d, 2, "TestTalk01", "NPC_Test_01", 100, 1)
  eq(Dialogue.advance(d, 2, { 1, 2 }), nil, "no line yet")
  Dialogue.showLine(d, 2, LINE, 100, 2, 30)
  local ok, why = Dialogue.advance(d, 1, { 1, 2 })
  eq(ok, nil); eq(why, "seat 1 has no dialogue line", "seat 1 does not move seat 2's dialogue")
  eq(Dialogue.advance(d, 2, { 1, 2 }), "advance")
  eq(Dialogue.advance(d, 2, { 1, 2 }), "pending", "a repeated press waits for the same delivery")
  local taken = Dialogue.take(d)
  eq(#taken, 1); eq(taken[1].kind, "advance"); eq(taken[1].seat, 2)
  Dialogue.delivered(d, taken[1], 101, 3)
  eq(#Dialogue.take(d), 0, "delivered once")
  eq(Dialogue.playing(d, 2), true); eq(Dialogue.playing(d, 1), false)
end)

test("D063: two seats talk at once, each line moves on its own", function()
  local d = Dialogue.new()
  Dialogue.start(d, 1, "TalkA", "NPC_A", 100, 1)
  Dialogue.start(d, 2, "TalkB", "NPC_B", 100, 1)
  Dialogue.showLine(d, 1, LINE, 100, 2, 30)
  Dialogue.showLine(d, 2, LINE, 100, 2, 30)
  eq(Dialogue.advance(d, 1, { 1, 2 }), "advance")
  local taken = Dialogue.take(d)
  eq(#taken, 1); eq(taken[1].seat, 1, "only seat 1's line")
  eq(line(d, 2).advanced, nil)
  local view = Dialogue.view(d, 100, 2)
  eq(#view, 2); eq(view[1].by, 1); eq(view[2].by, 2); eq(view[1].name, "TalkA")
  Dialogue.finish(d, 1, 101, 3)
  eq(Dialogue.playing(d, 1), false); eq(Dialogue.playing(d, 2), true); eq(#Dialogue.view(d, 101, 2), 1)
end)

test("the talker offline: the representative seat (lowest online) acts for it", function()
  local d = Dialogue.new()
  Dialogue.start(d, 2, "TestTalk01", nil, 100, 1)
  Dialogue.showLine(d, 2, LINE, 100, 2, 30)
  eq(Dialogue.advance(d, 1, { 1 }), "advance")
end)

test("D063: a choice that is not main story is the talker's own; no vote", function()
  local d = choiceLine(2, false)
  eq(line(d, 2).vote, nil, "no vote")
  local ok, why = Dialogue.vote(d, 1, 1, { 1, 2 }, 101, 3)
  eq(ok, nil); eq(why, "seat 1 has no choice to make")
  eq(Dialogue.vote(d, 2, 2, { 1, 2 }, 101, 3), "decided")
  eq(line(d, 2).result, 2); eq(line(d, 2).reason, "talker choice")
  eq(Dialogue.take(d)[1].k, 2)
  ok, why = Dialogue.vote(d, 2, 1, { 1, 2 }, 102, 4)
  eq(ok, nil); eq(why, "already decided (option 2)")
end)

test("main story choice: every online seat voted -> majority at once", function()
  local d = choiceLine(1, true)
  eq(Dialogue.vote(d, 2, 2, { 1, 2, 3 }, 101, 3), "voted")
  eq(Dialogue.vote(d, 3, 2, { 1, 2, 3 }, 101, 3), "voted")
  eq(Dialogue.vote(d, 1, 1, { 1, 2, 3 }, 102, 4), "decided")
  eq(line(d, 1).result, 2); eq(line(d, 1).reason, "majority")
end)

test("main story choice: a tie takes the talker's vote", function()
  local d = choiceLine(2, true)
  Dialogue.vote(d, 1, 1, { 1, 2 }, 101, 3)
  eq(Dialogue.vote(d, 2, 2, { 1, 2 }, 101, 3), "decided")
  eq(line(d, 2).result, 2); eq(line(d, 2).reason, "tie talker")
end)

test("main story choice: the deadline takes the votes cast (one seat silent)", function()
  local d = choiceLine(2, true)
  eq(Dialogue.vote(d, 1, 1, { 1, 2 }, 101, 3), "voted")
  Dialogue.update(d, { 1, 2 }, 129.9, 4)
  eq(line(d, 2).result, nil, "before the deadline")
  Dialogue.update(d, { 1, 2 }, 130, 5)
  eq(line(d, 2).result, 1); eq(line(d, 2).reason, "deadline majority")
end)

test("main story choice: no vote by the deadline -> the talker decides; others refused", function()
  local d = choiceLine(2, true)
  Dialogue.update(d, { 1, 2 }, 130, 5)
  eq(line(d, 2).vote.waitTalker, true)
  eq(Dialogue.view(d, 131, 2)[1].vote.dec, 2, "snap2 names the deciding seat")
  local ok, why = Dialogue.vote(d, 1, 1, { 1, 2 }, 131, 6)
  eq(ok, nil); eq(why, "time is up: seat 2 decides")
  eq(Dialogue.vote(d, 2, 1, { 1, 2 }, 140, 7), "decided")
  eq(line(d, 2).reason, "talker")
end)

test("main story choice: talker offline -> the representative decides; offline votes cleared", function()
  local d = choiceLine(2, true)
  Dialogue.update(d, { 1, 3 }, 130, 5)
  local ok, why = Dialogue.vote(d, 3, 1, { 1, 3 }, 131, 6)
  eq(ok, nil); eq(why, "time is up: seat 1 decides")
  eq(Dialogue.vote(d, 1, 2, { 1, 3 }, 131, 6), "decided")
  d = choiceLine(1, true)
  ok, why = Dialogue.vote(d, 3, 1, { 1, 2 }, 101, 3)
  eq(ok, nil); eq(why, "seat 3 is offline")
  Dialogue.vote(d, 2, 1, { 1, 2 }, 101, 3)
  Dialogue.update(d, { 1 }, 102, 4)
  eq(line(d, 1).vote.votes[2], nil); eq(line(d, 1).vote.dropped, 1)
  eq(Dialogue.vote(d, 1, 2, { 1 }, 103, 5), "decided")
  d = choiceLine(1, true)
  ok, why = Dialogue.vote(d, 1, 3, { 1 }, 101, 3)
  eq(ok, nil); eq(why, "no option 3 (1-2)")
end)

test("D064: a shared dialogue blocks every seat, the view marks it", function()
  local d = Dialogue.new()
  Dialogue.start(d, 2, "HecateGift08", "NPC_Hecate_01", 100, 1, true)
  eq(Dialogue.sharedPlaying(d), true)
  eq(Dialogue.view(d, 100, 2)[1].sh, true)
  Dialogue.finish(d, 2, 101, 2)
  eq(Dialogue.sharedPlaying(d), false)
end)

test("view and status lines", function()
  local d = choiceLine(2, true)
  Dialogue.vote(d, 1, 1, { 1, 2 }, 105, 3)
  local view = Dialogue.view(d, 110, 3)[1]
  eq(view.name, "TestChoice01"); eq(view.by, 2); eq(view.src, "NPC_Test_01"); eq(view.n, 1)
  eq(view.wait, "choice"); eq(list(view.ch), "Choice_TestDecline,Choice_TestAccept"); eq(view.nar, true)
  eq(list(view.vote.votes), "1,0,-1"); eq(view.vote.left, 20)
  eq(Messages.validDialogue(view), true)
  local lines = Dialogue.lines(d, 110, 3)
  eq(lines[1]:match("^talk phase=playing seats=2 serial=1 lines=1"), "talk phase=playing seats=2 serial=1 lines=1")
  eq(lines[3]:find("talkLine seat=2 n=1 wait=choice", 1, true) ~= nil, true, lines[3])
  eq(lines[3]:find("mainline=true", 1, true) ~= nil, true)
  eq(lines[3]:find("votes=1:1,2:0,3:-1", 1, true) ~= nil, true)
  Dialogue.lineDone(d, 2, 111, 4)
  Dialogue.finish(d, 2, 112, 5)
  eq(Dialogue.view(d, 112, 3), nil, "no dialogue: no room.dlg")
end)

-- ------------------------------------------------------------ protocol
test("protocol: talk message, room.dlg list, hud.blk, the send whitelist", function()
  eq(Messages.validTalk(Messages.talk("advance")), true)
  eq(Messages.validTalk(Messages.talk("vote", 2)), true)
  eq(Messages.validTalk(Messages.talk("vote")), false, "vote needs k")
  eq(Messages.validTalk(Messages.talk("advance", 1)), false, "advance takes no k")
  eq(Messages.validTalk(Messages.talk("vote", 9)), false, "at most 8 options")
  eq(Messages.validTalk({ t = "talk", op = "vote", k = 1, seat = 2 }), false, "the transport supplies the seat")
  eq(Messages.validTalk(Messages.talk("use")), false, "use is not a guest talk op")
  local dlg = { id = 1, name = "TestChoice01", by = 2, n = 1, key = "Choice_TestPrompt", nar = true, wait = "choice",
    ch = { "Choice_TestDecline", "Choice_TestAccept" }, vote = { left = 3.5, votes = { 1, 0 } } }
  local other = { id = 2, name = "TestTalk01", by = 1, n = 1, key = "Test_0001", wait = "advance" }
  local snap = Messages.snap2(10, 1.5, { name = "F_Story01", inst = 3, exits = false, combat = false, dlg = { other, dlg } },
    { 0, 0 }, {}, { { hp = 30, mhp = 30, mp = 0, mmp = 0, blk = { "talk" } }, false }, { "Guest1", false })
  eq(Messages.validSnap2(snap), true)
  local decoded = assert(Codec.decode(Codec.encode(snap)))
  eq(Messages.validSnap2(decoded), true, "codec round trip")
  eq(decoded.room.dlg[2].ch[2], "Choice_TestAccept")
  local function with(key, value)
    local copy = {}
    for k, v in pairs(dlg) do copy[k] = v end
    copy[key] = value
    snap.room.dlg = { other, copy }
    return Messages.validSnap2(snap)
  end
  eq(with("raw", "Hello there."), true, "raw text")
  eq(with("raw", "bad\nline"), false, "no control characters")
  eq(with("ch", {}), false, "a choice line has options")
  eq(with("wait", "advance"), false, "options only on a choice line")
  eq(with("vote", { left = 1, votes = { 3, 0 } }), false, "vote within the options")
  eq(with("vote", { left = 1, votes = { 1, -1 }, res = 2, dec = 1 }), true)
  eq(with("sh", true), true, "shared"); eq(with("sh", false), false, "sh is only ever true")
  eq(with("key", "has space"), false, "stock help text key")
  eq(with("extra", 1), false, "unknown field")
  snap.room.dlg = dlg
  eq(Messages.validSnap2(snap), false, "room.dlg is a list")
  snap.room.dlg = {}
  eq(Messages.validSnap2(snap), false, "an empty list is left out instead")
  snap.room.dlg = { dlg }
  snap.hud[1].blk = false
  eq(Messages.validSnap2(snap), false, "blk is a list of reasons")
  snap.hud[1].blk = {}
  eq(Messages.validSnap2(snap), false, "an empty list is left out instead")
  snap.hud[1].blk = { "talk", "stock:PolyphemusPlayerGrab" }
  eq(Messages.validSnap2(snap), true, "talk and a retail block (P7)")
  snap.hud[1].bmv = true
  eq(Messages.validSnap2(snap), true, "bmv: the seat may still move")
  snap.hud[1].bmv = false
  eq(Messages.validSnap2(snap), false, "bmv is only ever true")
  snap.hud[1].blk, snap.hud[1].bmv = nil, true
  eq(Messages.validSnap2(snap), false, "bmv only with blk")
  snap.hud[1].bmv = nil
  snap.hud[1].blk = { "bad reason" }
  eq(Messages.validSnap2(snap), false, "a reason is a name")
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
  function stock.IsUseable() return true end
  function stock.OnProjectileCreation() end
  function stock.OnProjectileDeath() end
  function stock.HasDisplayName() return true end
  -- Main.lua waitUntil: a global, so H2T's per-seat event names apply.
  function stock.waitUntil(event)
    stock.listeners[event] = coroutine.running()
    coroutine.yield()
  end
  local function waitUntil(event) return stock.waitUntil(event) end
  function stock.HasWaitUntil(event) return stock.listeners[event] ~= nil end
  function stock.notifyExistingWaiters(event)
    local co = stock.listeners[event]
    stock.listeners[event] = nil
    if co then assert(coroutine.resume(co)) end
  end
  -- Main.lua wait: the task yields; frames60 resumes it on the next frame.
  stock.waiting = {}
  function stock.wait()
    stock.waiting[#stock.waiting + 1] = coroutine.running()
    coroutine.yield()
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
    -- Stock 227-230: a dialogue while one plays is queued (H2T keeps other seats' out of this).
    if stock.PlayingTextLines then stock.queued = (stock.queued or 0) + 1; return end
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
  -- A second NPC next to seat 1's hero (D063: two seats talk at once).
  local npc2 = { Name = "NPC_Test_02", ObjectId = 501, OnUsedFunctionName = "UseNPC", Portrait = "Portrait_Test_02",
    InteractTextLineSets = { OtherTalk01 = { Name = "OtherTalk01",
      { Cue = "/VO/Other_0001", Text = "Hi." }, { Cue = "/VO/Other_0002", Text = "Bye." } } } }
  stock.ActiveEnemies[501] = npc2
  stock.positions[501] = { X = -60, Y = 0 }
  stock.npc2 = npc2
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
      if Session.slotOnline(slot) then heroes[#heroes + 1] = { id = slotSeat == 1 and 40000 or 40002, kind = "_PlayerUnit",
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
    local waiting = g.waiting
    g.waiting = {}
    for _, co in ipairs(waiting) do assert(coroutine.resume(co)) end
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
  local conn = api.connect(Messages.hello(name, nil, 2))
  assert(server:step())
  conn:read()
  api.streams = api.streams or {}
  api.streams[#api.streams + 1] = conn
  return conn
end

local function words(line)
  local out = {}
  for w in line:gmatch("%S+") do out[#out + 1] = w end
  return out
end

local function queue(game, name, npc)
  local Npc = env.import("test/npc.lua")
  for k, f in pairs(Npc.methods) do game[k] = f end
  g.IsTextLineEligible = function() return true end
  g.SetNextInteractLines = function(unit, lines) unit.NextInteractLines = lines end
  local unit, why = game:TestNpcQueue(npc or "NPC_Test_01", name)
  assert(unit, why)
  return unit
end

local function twoSeats()
  local server, api, game = authority()
  local p1 = joined(server, api, "Guest1")
  local p2 = joined(server, api, "Guest2")
  frames60(server, api, game, 6)
  p1:read(); p2:read()
  return server, api, game, p1, p2
end

test("D063: seat 2 talks on its own: only seat 2 is blocked; seat 1's advance is refused", function()
  local server, api, game, p1, p2 = twoSeats()
  queue(game, "TestTalk01")
  local reply = game:TalkCommand(words("talk use 2 NPC_Test_01"))
  eq(reply:match("^OK talk use seat=2 status=npc NPC_Test_01 started"), "OK talk use seat=2 status=npc NPC_Test_01 started", reply)
  eq(g.usedBy.ObjectId, 40002, "UseNPC user is seat 2's hero")
  eq(list(g.uses), "NPC_Test_01", "stock RecordUse once")
  eq(list(g.records), "TestTalk01", "TextLinesRecord written once")
  eq(Dialogue.session(game.talk, 2).current.talker, 2)
  eq(g.HasWaitUntil("NarrativeLineNextInput#2"), true, "seat 2's line waits under its own event")
  frames60(server, api, game, 3)
  for _, conn in ipairs({ p1, p2 }) do
    local snap = lastSnap2(conn)
    local dlg = snap.room.dlg
    eq(#dlg, 1); eq(dlg[1].by, 2); eq(dlg[1].name, "TestTalk01"); eq(dlg[1].key, "Test_0001"); eq(dlg[1].pt, "Portrait_Test_01")
    eq(snap.hud[1].blk, nil, "seat 1 is not blocked (D063)"); eq(table.concat(snap.hud[2].blk, ","), "talk", "seat 2 is")
  end
  eq(game:SeatInputBlock(1), nil); eq(game:SeatInputBlock(2).reasons.talk, true)
  eq(game:SeatInputBlockLine(), "seatInputBlock 2:talk neutralInputs=0")
  -- Seat 1 moves freely; seat 2's input is neutral.
  game:SubmitInput(1, 1, { moveX = 1, moveY = 0, buttons = 1 })
  eq(game.submitted[#game.submitted].moveX, 1)
  game:SubmitInput(1, 2, { moveX = 1, moveY = 0, buttons = 1 })
  eq(game.submitted[#game.submitted].moveX, 0)
  p1.incoming = frame(Messages.talk("advance"))
  frames60(server, api, game, 3)
  eq(errors(p1), "talk advance: seat 1 has no dialogue line")
  p2.incoming = frame(Messages.talk("advance"))
  frames60(server, api, game, 3)
  eq(Dialogue.session(game.talk, 2).line.n, 2, "line 2")
  p2.incoming = frame(Messages.talk("advance"))
  frames60(server, api, game, 3)
  eq(Dialogue.playing(game.talk, 2), false, "dialogue over")
  eq(g.PlayingTextLines, false)
  local snap = lastSnap2(p2)
  eq(snap.room.dlg, nil); eq(snap.hud[2].blk, nil, "input unblocked")
  eq(list(g.records), "TestTalk01", "recorded once")
end)

test("a map load ends the dialogues of the map left (their retail threads are gone)", function()
  local server, api, game, p1, p2 = twoSeats()
  queue(game, "TestTalk01")
  g.SessionState = g.SessionState or {}
  g.SessionState.MapLoads = 7
  assert(game:SeatUse(2, "NPC_Test_01"))
  eq(Dialogue.playing(game.talk, 2), true, "seat 2 talks")
  eq(game:SeatInputBlock(2).reasons.talk, true, "blocked by its dialogue")
  game:UpdateTalk()
  eq(Dialogue.playing(game.talk, 2), true, "same map: still talking")
  g.SessionState.MapLoads = 8 -- a reset / room change: retail dropped the dialogue's thread
  game:UpdateTalk()
  eq(Dialogue.playing(game.talk, 2), false, "the map load ended it")
  eq(game:SeatInputBlock(2), nil, "seat 2 no longer blocked")
  eq(game.talk.mapEnded, 1, "counted")
  g.SessionState.MapLoads = nil
end)

test("D063: two seats talk at once; each advance moves only its own line", function()
  local server, api, game, p1, p2 = twoSeats()
  queue(game, "TestTalk01")
  queue(game, "OtherTalk01", "NPC_Test_02")
  assert(game:SeatUse(2, "NPC_Test_01"))
  assert(game:SeatUse(1, "NPC_Test_02"))
  eq(g.queued, nil, "seat 1's dialogue was not queued behind seat 2's")
  eq(list(g.records), "TestTalk01,OtherTalk01")
  eq(g.PlayingTextLines, true)
  frames60(server, api, game, 3)
  local dlg = lastSnap2(p1).room.dlg
  eq(#dlg, 2); eq(dlg[1].by, 1); eq(dlg[1].name, "OtherTalk01"); eq(dlg[2].by, 2); eq(dlg[2].name, "TestTalk01")
  p1.incoming = frame(Messages.talk("advance"))
  frames60(server, api, game, 3)
  eq(Dialogue.session(game.talk, 1).line.n, 2, "seat 1 on line 2")
  eq(Dialogue.session(game.talk, 2).line.n, 1, "seat 2 still on line 1")
  p1.incoming = frame(Messages.talk("advance"))
  frames60(server, api, game, 3)
  eq(Dialogue.playing(game.talk, 1), false); eq(Dialogue.playing(game.talk, 2), true)
  eq(g.PlayingTextLines, true, "seat 2 still talks")
  eq(#lastSnap2(p2).room.dlg, 1)
  p2.incoming = frame(Messages.talk("advance"))
  frames60(server, api, game, 3)
  p2.incoming = frame(Messages.talk("advance"))
  frames60(server, api, game, 3)
  eq(Dialogue.anyPlaying(game.talk), false)
end)

test("D063: a choice that is not main story: the talker chooses at once, once; seat 1 refused", function()
  local server, api, game, p1, p2 = twoSeats()
  queue(game, "TestChoice01")
  assert(game:SeatUse(2))
  frames60(server, api, game, 3)
  local dlg = lastSnap2(p1).room.dlg[1]
  eq(dlg.wait, "choice"); eq(dlg.vote, nil, "no vote")
  p1.incoming = frame(Messages.talk("vote", 1))
  frames60(server, api, game, 3)
  eq(errors(p1), "talk vote: seat 1 has no choice to make")
  p2.incoming = frame(Messages.talk("vote", 2))
  frames60(server, api, game, 3)
  eq(g.GameState.TextLinesChoiceRecord.TestChoice01, "Choice_TestAccept")
  eq(Dialogue.session(game.talk, 2).lastLine.reason, "talker choice")
  p2.incoming = frame(Messages.talk("advance"))
  frames60(server, api, game, 3)
  eq(list(g.effects), "accept", "the result took effect once")
end)

local function toVote()
  local server, api, game, p1, p2 = twoSeats()
  game.talkMainlineTest = { TestChoice01 = true } -- test pre-state: a main story choice
  queue(game, "TestChoice01")
  assert(game:SeatUse(2))
  frames60(server, api, game, 3)
  local dlg = lastSnap2(p1).room.dlg[1]
  eq(dlg.wait, "choice"); eq(list(dlg.ch), "Choice_TestDecline,Choice_TestAccept"); eq(list(dlg.vote.votes), "0,0")
  p2:read()
  return server, api, game, p1, p2
end

test("main story choice: two different votes are a tie -> the talker's (seat 2) option, delivered once", function()
  local server, api, game, p1, p2 = toVote()
  p1.incoming = frame(Messages.talk("vote", 1))
  frames60(server, api, game, 3)
  eq(list(lastSnap2(p2).room.dlg[1].vote.votes), "1,0")
  p2.incoming = frame(Messages.talk("vote", 2))
  frames60(server, api, game, 3)
  eq(g.GameState.TextLinesChoiceRecord.TestChoice01, "Choice_TestAccept")
  eq(Dialogue.session(game.talk, 2).lastLine.reason, "tie talker")
  eq(Dialogue.session(game.talk, 2).line.key, "Mel_0002")
  p2.incoming = frame(Messages.talk("advance"))
  frames60(server, api, game, 3)
  eq(list(g.effects), "accept", "the result took effect once")
  eq(game.talk.counts.deliveredChoice, 1)
end)

test("main story choice: the same vote -> majority", function()
  local server, api, game, p1, p2 = toVote()
  p1.incoming = frame(Messages.talk("vote", 1))
  p2.incoming = frame(Messages.talk("vote", 1))
  frames60(server, api, game, 3)
  eq(g.GameState.TextLinesChoiceRecord.TestChoice01, "Choice_TestDecline")
  eq(Dialogue.session(game.talk, 2).lastLine.reason, "majority")
end)

test("main story choice: one seat silent -> the deadline takes the votes cast", function()
  local server, api, game, p1, p2 = toVote()
  p1.incoming = frame(Messages.talk("vote", 1))
  frames60(server, api, game, 3)
  eq(g.GameState.TextLinesChoiceRecord.TestChoice01, nil, "waits for seat 2 or the deadline")
  frames60(server, api, game, 60 * 30)
  eq(g.GameState.TextLinesChoiceRecord.TestChoice01, "Choice_TestDecline")
  eq(Dialogue.session(game.talk, 2).lastLine.reason, "deadline majority")
end)

test("main story choice: nobody votes -> after the deadline the talker decides; seat 1 refused", function()
  local server, api, game, p1, p2 = toVote()
  frames60(server, api, game, 60 * 31)
  eq(lastSnap2(p1).room.dlg[1].vote.dec, 2)
  p1.incoming = frame(Messages.talk("vote", 1))
  frames60(server, api, game, 3)
  eq(errors(p1), "talk vote: time is up: seat 2 decides")
  p2.incoming = frame(Messages.talk("vote", 2))
  frames60(server, api, game, 3)
  eq(g.GameState.TextLinesChoiceRecord.TestChoice01, "Choice_TestAccept")
  eq(Dialogue.session(game.talk, 2).lastLine.reason, "talker")
end)

test("main story choice: an offline seat does not take part", function()
  local server, api, game, p1, p2 = toVote()
  p1:close()
  frames60(server, api, game, 6)
  eq(list(lastSnap2(p2).room.dlg[1].vote.votes), "-1,0", "seat 1 offline")
  p2.incoming = frame(Messages.talk("vote", 1))
  frames60(server, api, game, 3)
  eq(g.GameState.TextLinesChoiceRecord.TestChoice01, "Choice_TestDecline", "seat 2 alone decides at once")
end)

test("a decided choice waits for the stock listener (input delay) and is delivered once", function()
  local server, api, game = toVote()
  local event = "NarrativeLineChoiceInput#2"
  local listener = g.listeners[event]
  g.listeners[event] = nil -- the stock line is not listening yet
  eq(game:Talk(1, "vote", 2, "cli") ~= nil, true)
  eq(game:Talk(2, "vote", 2, "cli"), "decided")
  frames60(server, api, game, 3)
  eq(Dialogue.session(game.talk, 2).pending.waiting > 0, true)
  eq(g.GameState.TextLinesChoiceRecord.TestChoice01, nil)
  g.listeners[event] = listener
  frames60(server, api, game, 1)
  eq(g.GameState.TextLinesChoiceRecord.TestChoice01, "Choice_TestAccept")
  frames60(server, api, game, 3)
  eq(game.talk.counts.deliveredChoice, 1)
end)

test("D064: a shared dialogue blocks and shows to every seat; only its talker moves it", function()
  local server, api, game, p1, p2 = twoSeats()
  queue(game, "TestTalk01")
  game:RunSharedDialogue(2, function() assert(game:SeatUse(2, "NPC_Test_01")) end)
  frames60(server, api, game, 3)
  local snap = lastSnap2(p1)
  eq(snap.room.dlg[1].sh, true); eq(table.concat(snap.hud[1].blk, ","), "talk"); eq(table.concat(snap.hud[2].blk, ","), "talk")
  eq(DialogueView.pick(snap.room.dlg, 1).name, "TestTalk01", "seat 1's window draws it")
  p1.incoming = frame(Messages.talk("advance"))
  frames60(server, api, game, 3)
  eq(errors(p1), "talk advance: seat 1 has no dialogue line")
end)

test("D066: a main story dialogue gathers the team (talking, far) and then plays shared", function()
  local server, api, game, p1, p2 = twoSeats()
  game.talkMainlineTest = { TestTalk01 = true }
  queue(game, "TestTalk01")
  queue(game, "OtherTalk01", "NPC_Test_02")
  assert(game:SeatUse(1, "NPC_Test_02")) -- seat 1 talks privately
  local reply = game:TalkCommand(words("talk use 2 NPC_Test_01"))
  eq(reply:match("^OK talk use seat=2 status=npc NPC_Test_01 gathering"), "OK talk use seat=2 status=npc NPC_Test_01 gathering", reply)
  eq(list(g.records), "OtherTalk01", "the main story dialogue has not started")
  frames60(server, api, game, 3)
  local gat = lastSnap2(p1).room.gat
  eq(gat.by, 2); eq(gat.npc, "NPC_Test_01"); eq(gat.name, "TestTalk01"); eq(list(gat.wait), "talking,ok")
  eq(Messages.validGather(gat), true)
  -- Seat 1 ends its own dialogue but is far from the NPC.
  g.positions[40000] = { X = -1000, Y = 0 }
  p1.incoming = frame(Messages.talk("advance"))
  frames60(server, api, game, 3)
  p1.incoming = frame(Messages.talk("advance"))
  frames60(server, api, game, 3)
  frames60(server, api, game, 3) -- the next update recomputes the gathering
  local farGat = lastSnap2(p2).room.gat
  eq(list(farGat.wait), "far,ok")
  local texts = DialogueView.gatherTexts(farGat, 2, { "Guest1", "Guest2" })
  eq(table.concat(texts, " / "), "Waiting for everyone online to gather / Guest1: too far away", "the talker's window")
  texts = DialogueView.gatherTexts(farGat, 1, { "Guest1", "Guest2" })
  eq(table.concat(texts, " / "), "Guest2 is waiting for everyone to gather: go to NPC_Test_01", "another seat's window")
  -- Seat 1 comes near: the dialogue plays, shared.
  g.positions[40000] = { X = 100, Y = 0 }
  frames60(server, api, game, 6)
  local snap = lastSnap2(p1)
  eq(snap.room.gat, nil, "gathered")
  eq(#snap.room.dlg, 1); eq(snap.room.dlg[1].by, 2); eq(snap.room.dlg[1].sh, true)
  eq(table.concat(snap.hud[1].blk, ","), "talk"); eq(table.concat(snap.hud[2].blk, ","), "talk")
  eq(list(g.records), "OtherTalk01,TestTalk01")
  eq(game.talk.counts.gathered, 1)
  local lines = game:TalkLines()
  local row
  for _, l in ipairs(lines) do if l:find("^talkGather ") then row = l end end
  eq(row:find("talkGather active=false", 1, true) ~= nil and row:find("result=ready", 1, true) ~= nil, true, row)
end)

test("D066: only the talker cancels a gathering; the line goes back to its NPC", function()
  local server, api, game, p1, p2 = twoSeats()
  game.talkMainlineTest = { TestTalk01 = true }
  local npc = queue(game, "TestTalk01")
  g.positions[40000] = { X = -1000, Y = 0 } -- seat 1 far
  assert(game:SeatUse(2, "NPC_Test_01"))
  frames60(server, api, game, 3)
  eq(list(lastSnap2(p1).room.gat.wait), "far,ok")
  p1.incoming = frame(Messages.talk("cancel"))
  frames60(server, api, game, 3)
  eq(errors(p1), "talk cancel: only the talker (seat 2) cancels")
  p2.incoming = frame(Messages.talk("cancel"))
  frames60(server, api, game, 6)
  eq(lastSnap2(p2).room.gat, nil)
  eq(list(g.records), "", "the dialogue never played")
  eq(npc.NextInteractLines and npc.NextInteractLines.Name, "TestTalk01", "the line is back on its NPC")
  eq(game.talk.counts.gatherCancelled, 1); eq(game.talk.counts.restored, 1)
end)

test("D066: seat 2 offline during a main story event: not awaited; on its return the event is handed over once, no resource taken", function()
  local server, api, game, p1, p2 = twoSeats()
  game.talkMainlineTest = { TestTalk01 = true }
  g.GameState.Resources = { Money = 100, GiftPoints = 3 }
  local written = {}
  -- perseat's per-seat write (stand-in): called once per missed event when the seat returns.
  function game:TalkMainlinePerSeatWrite(seat, event) written[#written + 1] = seat .. ":" .. event.name end
  queue(game, "TestTalk01")
  p2:close()
  frames60(server, api, game, 6)
  eq(game:TalkCommand(words("talk use 1 NPC_Test_01")):match("status=npc NPC_Test_01 %a+"), "status=npc NPC_Test_01 started",
    "seat 2 offline is not awaited: no gathering")
  eq(Dialogue.session(game.talk, 1).current.shared, true, "a main story dialogue plays shared")
  p1.incoming = frame(Messages.talk("advance"))
  frames60(server, api, game, 3)
  p1.incoming = frame(Messages.talk("advance"))
  frames60(server, api, game, 3)
  eq(Dialogue.anyPlaying(game.talk), false)
  local event = game.talk.mainline[1]
  eq(event.name, "TestTalk01"); eq(list(event.present), "1"); eq(list(event.absent), "2")
  eq(list(event.records), "TextLinesRecord.TestTalk01"); eq(event.applied[2], nil)
  -- Seat 2 takes its seat again.
  local back = joined(server, api, "Guest2")
  frames60(server, api, game, 3)
  eq(list(written), "2:TestTalk01", "handed over once")
  eq(event.applied[2] ~= nil, true); eq(game.talk.counts.catchUp, 1)
  eq(g.GameState.TextLinesRecord.TestTalk01, true, "the world record is there")
  eq(g.GameState.Resources.Money, 100); eq(g.GameState.Resources.GiftPoints, 3, "no resource taken")
  frames60(server, api, game, 6)
  eq(list(written), "2:TestTalk01", "not twice")
  local row
  for _, l in ipairs(game:TalkLines()) do if l:find("^talkMainline ") then row = l end end
  eq(row:find("present=1 absent=2 records=TextLinesRecord.TestTalk01", 1, true) ~= nil, true, row)
  back:read()
end)

test("console: use out of reach, any rostered seat (no host seat), status", function()
  local server, api, game = twoSeats()
  queue(game, "TestTalk01")
  g.positions[500] = { X = 5000, Y = 0 }
  g.positions[501] = { X = -5000, Y = 0 }
  eq(game:TalkCommand(words("talk use 2")):match("^ERR talk use seat=2 nothing to use in reach"), "ERR talk use seat=2 nothing to use in reach")
  eq(game:TalkCommand(words("talk advance 2 req=x")):match("^[^\n]*"), "ERR talk advance seat=2 seat 2 has no dialogue line req=x")
  eq(game:TalkCommand(words("talk advance 3")), "ERR talk advance seat=3 is not in the roster")
  eq(game:TalkCommand(words("talk status")):match("^OK talk status"), "OK talk status")
  eq(game:TalkCommand(words("talk frob 1")):match("^ERR usage"), "ERR usage")
  -- An explicit target is not reach-checked (Game:UseTarget, lead decision); a press is.
  eq(game:TalkCommand(words("talk use 2 NPC_Test_01")):match("^OK talk use seat=2 status=npc NPC_Test_01 %a+"), "OK talk use seat=2 status=npc NPC_Test_01 started")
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
  eq(comps[state.ids.vote].raw, "Guest1 (you) chose 1 | Guest2 undecided -- 20 s left")
  DialogueView.update(state, gg, choice, 1, 17.5, 12, { "Guest1", "Guest2" })
  eq(comps[state.ids.vote].raw, "Guest1 (you) chose 1 | Guest2 undecided -- 15 s left", "counts down locally")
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
  eq(lines[1]:find("id=1 n=2 name=TestTalk01 by=2 wait=choice key=Choice_TestPrompt", 1, true) ~= nil, true, lines[1])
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

test("D063 guest: each window draws its own dialogue; another seat's only when shared or a main story vote is open", function()
  local mine = { id = 1, name = "A", by = 1, n = 1, key = "K1", wait = "advance" }
  local theirs = { id = 2, name = "B", by = 2, n = 1, key = "K2", wait = "advance" }
  local d, why = DialogueView.pick({ mine, theirs }, 1)
  eq(d.name, "A"); eq(why, "own")
  eq(DialogueView.pick({ theirs }, 1), nil, "another seat's plain dialogue is not drawn")
  local vote = { id = 3, name = "C", by = 2, n = 2, key = "K3", wait = "choice", ch = { "X", "Y" }, vote = { left = 5, votes = { 0, 0 } } }
  d, why = DialogueView.pick({ vote }, 1)
  eq(d.name, "C"); eq(why, "vote")
  local shared = { id = 4, name = "D", by = 2, n = 1, key = "K4", wait = "advance", sh = true }
  d, why = DialogueView.pick({ shared }, 1)
  eq(d.name, "D"); eq(why, "shared")
  -- The talker's own non-main-story choice: option buttons only for the talker.
  local own = { id = 5, name = "E", by = 2, n = 1, key = "K5", wait = "choice", ch = { "X", "Y" } }
  local state = DialogueView.new()
  state.dlg, state.seat = own, 1
  local calls = {}
  local ui = { Begin = function() return true end, End = function() end, TextUnformatted = function() end,
    Button = function() return true end }
  DialogueView.draw(state, ui, function(op, k) calls[#calls + 1] = op; return true end)
  eq(#calls, 0, "seat 1 does not choose seat 2's option")
  state.seat = 2
  DialogueView.draw(state, ui, function(op, k) calls[#calls + 1] = op .. ":" .. k; return true end)
  eq(list(calls), "vote:1,vote:2")
  eq(DialogueView.text("talk.vote.left", 3), "3 s left", "H2T text by key (ui/strings.lua, en without the stock GetLanguage)")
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
    hud = { false, { hp = 30, mhp = 30, mp = 0, mmp = 0, blk = { "talk" } } } }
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
