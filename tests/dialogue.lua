-- Dialogue (D075 three routes, D078 no display on the authority, D079 auto
-- lines): the pure state machine (multiplayer/dialogue.lua), the protocol
-- (talk, room.dlg, talkLocal/talkEffect/talkDone/seatDelta/seatCommit/
-- seatAck, the guest send whitelist), the authority path (real hack/game.lua
-- + authority/server.lua with a modeled stock narrative: a seat's private
-- dialogue handed to its guest, its records and effects; a shared dialogue
-- as data with the display switch; the vote; the gathering), and the guest
-- (client/dialogue_view.lua, client/talk_local.lua behind the real gate,
-- Client).
--   texlua tests/dialogue.lua
-- Runs without a game or luasocket. The real stock flow is tests/dialogue_stock.lua.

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
    local file = path:match("^kit/(.*)$") or path:match("^test/(.*)$")
    modules[path] = assert(loadfile(file and ("kit/" .. file) or ("src/" .. path), "t", env))()
  end
  return modules[path]
end

local BinWire = env.import("protocol/bin_wire.lua")
local Codec = env.import("protocol/codec.lua")
local Messages = env.import("protocol/messages.lua")
local Session = env.import("protocol/session.lua")
local Tcp = env.import("net/tcp.lua")
local Dialogue = env.import("multiplayer/dialogue.lua")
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

local function choiceLine(by, mainline, now)
  local d = Dialogue.new()
  Dialogue.start(d, by, "TestChoice01", "NPC_Test_01", now or 100, 1, mainline)
  Dialogue.showLine(d, CHOICE, now or 100, 2, 30, mainline)
  return d
end

local function line(d) return d.shared.line end

-- ------------------------------------------------------------ pure state
test("shared dialogue: only its initiator advances (offline: the representative); one delivery", function()
  local d = Dialogue.new()
  Dialogue.start(d, 2, "TestTalk01", "NPC_Test_01", 100, 1)
  eq(Dialogue.advance(d, 2, { 1, 2 }), nil, "no line yet")
  Dialogue.showLine(d, LINE, 100, 2, 30)
  local ok, why = Dialogue.advance(d, 1, { 1, 2 })
  eq(ok, nil); eq(why, "seat 1 has no dialogue line", "seat 1 does not move seat 2's dialogue")
  eq(Dialogue.advance(d, 2, { 1, 2 }), "advance")
  eq(Dialogue.advance(d, 2, { 1, 2 }), "pending", "a repeated press waits for the same delivery")
  local taken = Dialogue.take(d)
  eq(#taken, 1); eq(taken[1].kind, "advance")
  Dialogue.delivered(d, taken[1], 101, 3)
  eq(#Dialogue.take(d), 0, "delivered once")
  Dialogue.lineDone(d, 101, 3)
  Dialogue.showLine(d, LINE, 101, 3, 30)
  eq(Dialogue.advance(d, 1, { 1 }), "advance", "seat 2 offline: seat 1 (lowest online) acts")
  Dialogue.finish(d, 102, 4)
  eq(Dialogue.playing(d), false)
end)

test("shared choice that is not main story: the initiator chooses; others refused", function()
  local d = choiceLine(2, false)
  eq(line(d).vote, nil, "no vote")
  local ok, why = Dialogue.vote(d, 1, 1, { 1, 2 }, 101, 3)
  eq(ok, nil); eq(why, "seat 1 has no choice to make")
  eq(Dialogue.vote(d, 2, 2, { 1, 2 }, 101, 3), "decided")
  eq(line(d).result, 2); eq(line(d).reason, "talker choice")
  eq(Dialogue.take(d)[1].k, 2)
  ok, why = Dialogue.vote(d, 2, 1, { 1, 2 }, 102, 4)
  eq(ok, nil); eq(why, "already decided (option 2)")
end)

test("main story vote (D057): majority, tie -> initiator, deadline, silence -> initiator, offline", function()
  local d = choiceLine(1, true)
  eq(Dialogue.vote(d, 2, 2, { 1, 2, 3 }, 101, 3), "voted")
  eq(Dialogue.vote(d, 3, 2, { 1, 2, 3 }, 101, 3), "voted")
  eq(Dialogue.vote(d, 1, 1, { 1, 2, 3 }, 102, 4), "decided")
  eq(line(d).result, 2); eq(line(d).reason, "majority")
  d = choiceLine(2, true)
  Dialogue.vote(d, 1, 1, { 1, 2 }, 101, 3)
  eq(Dialogue.vote(d, 2, 2, { 1, 2 }, 101, 3), "decided")
  eq(line(d).reason, "tie talker")
  d = choiceLine(2, true)
  Dialogue.vote(d, 1, 1, { 1, 2 }, 101, 3)
  Dialogue.update(d, { 1, 2 }, 129.9, 4)
  eq(line(d).result, nil, "before the deadline")
  Dialogue.update(d, { 1, 2 }, 130, 5)
  eq(line(d).reason, "deadline majority")
  d = choiceLine(2, true)
  Dialogue.update(d, { 1, 2 }, 130, 5)
  eq(Dialogue.view(d, 131, 2, { 1, 2 }).vote.dec, 2, "snap2 names the deciding seat")
  local ok, why = Dialogue.vote(d, 1, 1, { 1, 2 }, 131, 6)
  eq(ok, nil); eq(why, "time is up: seat 2 decides")
  eq(Dialogue.vote(d, 2, 1, { 1, 2 }, 140, 7), "decided"); eq(line(d).reason, "talker")
  d = choiceLine(2, true)
  Dialogue.update(d, { 1, 3 }, 130, 5)
  ok, why = Dialogue.vote(d, 3, 1, { 1, 3 }, 131, 6)
  eq(why, "time is up: seat 1 decides", "initiator offline: the representative")
  d = choiceLine(1, true)
  Dialogue.vote(d, 2, 1, { 1, 2 }, 101, 3)
  Dialogue.update(d, { 1 }, 102, 4)
  eq(line(d).vote.votes[2], nil); eq(line(d).vote.dropped, 1, "an offline seat's vote is cleared")
  ok, why = Dialogue.vote(d, 1, 3, { 1 }, 103, 5)
  eq(why, "no option 3 (1-2)")
end)

test("local calls: one open call per seat, ended once; not in room.dlg", function()
  local d = Dialogue.new()
  local a = Dialogue.localStart(d, 2, "TalkA", "NPC_A", 500, 100, 1)
  local b = Dialogue.localStart(d, 1, "TalkB", "NPC_B", 501, 100, 1)
  eq(Dialogue.localOpen(d, 2), a); eq(Dialogue.localOpen(d, 1), b)
  eq(Dialogue.view(d, 100, 2, { 1, 2 }), nil, "a private dialogue is not drawn by others")
  Dialogue.localEffect(d, a, "NPCRewardDrop", "A", "ran")
  Dialogue.localEnd(d, a, "done", 101, 2)
  Dialogue.localEnd(d, a, "aborted", 102, 3)
  eq(a.state, "done", "ended once"); eq(Dialogue.localOpen(d, 2), nil); eq(Dialogue.localCall(d, a.id), a)
  local lines = Dialogue.lines(d, 102, 2)
  eq(lines[1]:match("^talk phase=playing shared=none local=1 "), "talk phase=playing shared=none local=1 ")
  local row
  for _, l in ipairs(lines) do if l:find("^talkLocal id=" .. a.id) then row = l end end
  eq(row:find("seat=2 name=TalkA source=NPC_A npc=500 state=done", 1, true) ~= nil, true, row)
  eq(row:find("effects=NPCRewardDrop:A:ran", 1, true) ~= nil, true, row)
end)

test("view: the shared line; an auto line names its reporting seat (initiator, else the representative)", function()
  local d = Dialogue.new()
  Dialogue.start(d, 2, "BossIntro01", "NPC_Test_01", 100, 1)
  Dialogue.showLine(d, { key = "Test_0001", wait = "advance", auto = true }, 100, 2, 30)
  local view = Dialogue.view(d, 100, 2, { 1, 2 })
  eq(view.sh, true); eq(view.au, true); eq(view.ad, 2)
  eq(Dialogue.view(d, 100, 2, { 1 }).ad, 1, "initiator offline: the representative reports")
  eq(Messages.validDialogue(view), true)
end)

-- ------------------------------------------------------------ protocol
test("protocol: talk, room.dlg, D075 local messages, the send whitelist", function()
  eq(Messages.validTalk(Messages.talk("advance")), true)
  eq(Messages.validTalk(Messages.talk("vote", 2)), true)
  eq(Messages.validTalk(Messages.talk("vote")), false, "vote needs k")
  eq(Messages.validTalk(Messages.talk("vote", 9)), false, "at most 8 options")
  eq(Messages.validTalk({ t = "talk", op = "vote", k = 1, seat = 2 }), false, "the transport supplies the seat")
  local dlg = { id = 1, name = "TestChoice01", by = 2, n = 1, key = "Choice_TestPrompt", nar = true, wait = "choice", sh = true,
    ch = { "Choice_TestDecline", "Choice_TestAccept" }, vote = { left = 3.5, votes = { 1, 0 } } }
  local snap = Messages.snap2(10, 1.5, { name = "F_Story01", inst = 3, exits = false, combat = false, dlg = dlg },
    { 0, 0 }, {}, { { hp = 30, mhp = 30, mp = 0, mmp = 0, blk = { "talk" } }, false }, { "Guest1", false })
  eq(Messages.validSnap2(snap), true)
  eq(Messages.validSnap2(assert(Codec.decode(Codec.encode(snap)))), true, "codec round trip")
  local function with(key, value)
    local copy = {}
    for k, v in pairs(dlg) do copy[k] = v end
    copy[key] = value
    snap.room.dlg = copy
    return Messages.validSnap2(snap)
  end
  eq(with("raw", "bad\nline"), false, "no control characters")
  eq(with("ch", {}), false, "a choice line has options")
  eq(with("au", true), true); eq(with("ad", 1), true); eq(with("au", false), false, "au is only ever true")
  eq(with("extra", 1), false, "unknown field")
  snap.room.dlg = { dlg }
  eq(Messages.validSnap2(snap), false, "room.dlg is the one shared dialogue")
  -- D075 local private dialogue.
  eq(Messages.validTalkLocal(Messages.talkLocal(3, "TestTalk01", 500, "NPC_Test_01", nil, 0)), true)
  eq(Messages.validTalkLocal(Messages.talkLocal(3, "bad name", 500, "NPC_Test_01", nil, 0)), false)
  eq(Messages.validTalkEffect(Messages.talkEffect(3, "NPCRewardDrop", 1)), true)
  eq(Messages.validTalkEffect(Messages.talkEffect(3, "NPCRewardDrop", 0)), false, "occurrence from 1")
  eq(Messages.validTalkDone(Messages.talkDone(3, 1, true)), true)
  eq(Messages.validTalkDone(Messages.talkDone(3, 1, "yes")), false)
  local ops = { { op = "set", path = { "GameState", "TextLinesRecord", "TestTalk01" }, value = true },
    { op = "del", path = { "CurrentRun", "SpeechRecord", "x" } } }
  eq(Messages.validSeatDelta(Messages.seatDelta(1, 0, 1, 1, ops)), true)
  eq(Messages.validSeatDelta(Messages.seatDelta(2, 0, 1, 1, ops)), false, "v is base + 1")
  eq(Messages.validSeatDelta(Messages.seatDelta(1, 0, 1, 1, { { op = "set", path = { "Map State", "X" }, value = 1 } })), false,
    "a stock name as root")
  eq(Messages.validSeatDelta(Messages.seatDelta(1, 0, 1, 1, { { op = "set", path = { "GameState", "X" }, value = print } })), false,
    "plain data only")
  eq(Messages.validSeatCommit(Messages.seatCommit(1, 0, "0123abcd0123abcd")), true)
  eq(Messages.validSeatCommit(Messages.seatCommit(1, 0, "not hex")), false)
  eq(Messages.validSeatAck(Messages.seatAck(4, true, "base_0_is_not_v4")), true)
  eq(Connection.SEND.talk, "choice"); eq(Connection.SEND.seatDelta, "uplink"); eq(Connection.SEND.talkDone, "dialogue")
  eq(Connection.SEND.talkLocal, nil, "the guest never sends talkLocal")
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

-- Modeled stock narrative (NarrativeLogic.lua shape): PlayTextLines records
-- the textLines (356), opens its screen (OnScreenOpened 245) and plays its
-- lines through PlayTextLine, which calls each line's Pre/PostLine function
-- (CallFunctionName 491/535) around the global DisplayTextLine; the stock
-- DisplayTextLine waits for NarrativeLineNextInput or, with Choices, for
-- NarrativeLineChoiceInput, reads the chosen component from
-- NotifyResultsTable, writes the choice record and plays the branch
-- (985-1009, 1069-1072). UseNPC (InteractLogic.lua 61-160) plays the NPC's
-- NextInteractLines, then its own post part.
local function stockGame()
  local stock = { ActiveEnemies = {}, LootObjects = {}, _worldTime = 10, NotifyResultsTable = {}, listeners = {},
    PlayingTextLines = false, effects = {}, records = {}, uses = {}, screens = 0, displayed = 0, drops = {}, exits = 0,
    anims = 0, invulnerable = {}, afterUse = 0,
    positions = { [40000] = { X = 0, Y = 0 }, [40002] = { X = 100, Y = 0 }, [500] = { X = 150, Y = 0 } } }
  stock.GameState = { TextLinesRecord = {}, TextLinesChoiceRecord = {} }
  stock.MapState = { ActiveObstacles = {}, OfferedExitDoors = {} }
  stock.CurrentRun = { Hero = { ObjectId = 40000, Name = "PlayerUnit" }, CurrentRoom = { Name = "F_Story01", ActiveEncounters = {} },
    TextLinesRecord = {}, TextLinesChoiceRecord = {} }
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
  function stock.SetNextInteractLines(unit, lines) unit.NextInteractLines = lines end
  function stock.CheckAvailableTextLines(npc) stock.rechecks = (stock.rechecks or 0) + 1 end
  function stock.SetPlayerInvulnerable(flag) stock.invulnerable[stock.CurrentRun.Hero.ObjectId] = flag end
  function stock.SetPlayerVulnerable() stock.invulnerable[stock.CurrentRun.Hero.ObjectId] = nil end
  function stock.OnScreenOpened() stock.screens = stock.screens + 1 end
  function stock.OnScreenCloseStarted() end
  function stock.OnScreenCloseFinished() end
  function stock.HideCombatUI() end
  function stock.ShowCombatUI() end
  function stock.CreateTextBox() stock.displayed = stock.displayed + 1 end
  function stock.DisplayTextLine(screen, source, line, parentLine)
    stock.CreateTextBox({})
    local selected
    if line.Choices then
      screen.ChoiceIds = {}
      for k in ipairs(line.Choices) do screen.ChoiceIds[k] = 7000 + k end
      waitUntil("NarrativeLineChoiceInput")
      selected = line.Choices[stock.NotifyResultsTable.NarrativeLineChoiceInput - 7000]
      stock.CurrentRun.TextLinesChoiceRecord[parentLine.Name] = selected.ChoiceText
      stock.GameState.TextLinesChoiceRecord[parentLine.Name] = selected.ChoiceText
    elseif not line.SkipDialogue then
      waitUntil("NarrativeLineNextInput")
    end
    if selected then
      selected.Name = parentLine.Name .. selected.ChoiceText
      stock.PlayTextLine(screen, selected, line, line, source, { SkipRecords = true })
    end
    return true
  end
  function stock.PlayTextLine(screen, textLines, parentLine, _, source)
    for _, l in ipairs(textLines) do
      if l.PreLineFunctionName then stock.CallFunctionName(l.PreLineFunctionName, source, l.PreLineFunctionArgs, l) end
      stock.DisplayTextLine(screen, source, l, textLines)
      if l.PostLineFunctionName then stock.CallFunctionName(l.PostLineFunctionName, source, l.PostLineFunctionArgs, textLines, screen) end
    end
    return true
  end
  function stock.PlayTextLines(source, textLines)
    if stock.PlayingTextLines then stock.queued = (stock.queued or 0) + 1; return end
    stock.PlayingTextLines = true
    stock.GameState.TextLinesRecord[textLines.Name] = true
    stock.CurrentRun.TextLinesRecord[textLines.Name] = true
    stock.records[#stock.records + 1] = textLines.Name
    local screen = {}
    stock.OnScreenOpened(screen)
    stock.PlayTextLine(screen, textLines, nil, nil, source)
    stock.OnScreenCloseStarted(screen)
    if textLines.EndFunctionName then stock.CallFunctionName(textLines.EndFunctionName, source, textLines.EndFunctionArgs) end
    stock.PlayingTextLines = false
  end
  function stock.UseNPC(npc, args, user)
    stock.usedBy = user
    if npc.NextInteractLines == nil then return end
    local lines = npc.NextInteractLines
    stock.PlayTextLines(npc, lines)
    npc.NextInteractLines = nil
    stock.afterUse = stock.afterUse + 1 -- the post part (CheckAvailableTextLines, UseNPCPostTextLines ...)
  end
  -- Line functions: A (a room object), L (presentation), exit (the NPC leaves).
  function stock.NPCRewardDrop(source, args)
    stock.drops[#stock.drops + 1] = (args and args.Name or "drop") .. "@" .. tostring(stock.CurrentRun.Hero.ObjectId)
  end
  function stock.PlayCharacterAnim() stock.anims = stock.anims + 1 end
  function stock.ArtemisExitPresentation(source)
    stock.exits = stock.exits + 1
    stock.ActiveEnemies[source.ObjectId] = nil
  end
  function stock.TestDecline() stock.effects[#stock.effects + 1] = "decline" end
  function stock.TestAccept() stock.effects[#stock.effects + 1] = "accept" end
  local npc = { Name = "NPC_Test_01", ObjectId = 500, OnUsedFunctionName = "UseNPC", Portrait = "Portrait_Test_01",
    InteractTextLineSets = {
      TestTalk01 = { Name = "TestTalk01",
        { Cue = "/VO/Test_0001", Text = "Hello.", PreLineFunctionName = "PlayCharacterAnim" },
        { Cue = "/VO/Test_0002", Text = "Second." } },
      TestDrop01 = { Name = "TestDrop01",
        { Cue = "/VO/Test_0003", Text = "Take this.", PostLineFunctionName = "NPCRewardDrop", PostLineFunctionArgs = { Name = "HealDrop" } } },
      TestExit01 = { Name = "TestExit01",
        { Cue = "/VO/Test_0004", Text = "Bye.", PostLineFunctionName = "ArtemisExitPresentation" } },
      TestChoice01 = { Name = "TestChoice01",
        { Text = "Choice_TestPrompt", IgnoreRawText = true, IsNarration = true, Choices = {
          { ChoiceText = "Choice_TestDecline", { Cue = "/VO/Mel_0001", UsePlayerSource = true, Text = "No.", PostLineFunctionName = "TestDecline" } },
          { ChoiceText = "Choice_TestAccept", { Cue = "/VO/Mel_0002", UsePlayerSource = true, Text = "Yes.", PostLineFunctionName = "TestAccept" } },
        } } },
      TestAuto01 = { Name = "TestAuto01", { Cue = "/VO/Test_0005", Text = "Listen.", AutoAdvance = true } },
    } }
  stock.ActiveEnemies[500] = npc
  stock.npc = npc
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
  -- perseat's one write entry (hack/seat_personal.lua, its own tests): a double
  -- that writes the ops into the live tables and counts them.
  game.personalOps = {}
  function game:SeatPersonalApply(seat, ops)
    local n, refused = 0, 0
    for _, op in ipairs(ops) do
      local root = op.path[1] == "GameState" and g.GameState or op.path[1] == "CurrentRun" and g.CurrentRun or nil
      if root then
        local top, k = op.path[2], op.path[3]
        if k == nil then root[top] = op.op == "set" and op.value or nil
        else root[top] = type(root[top]) == "table" and root[top] or {}; root[top][k] = op.op == "set" and op.value or nil end
        n = n + 1
        self.personalOps[#self.personalOps + 1] = seat .. ":" .. table.concat(op.path, ".")
      else
        refused = refused + 1
      end
    end
    local list = {}
    for i = 1, refused do list[i] = "path: not a partition root" end
    return { applied = n, refused = list, version = #self.personalOps, digest = "00000000" }
  end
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

-- Every message of the connection since the last read, split by kind.
local function inbox(conn)
  local out = { snap = nil, errors = {}, all = {} }
  for _, msg in ipairs(conn:read()) do
    out.all[#out.all + 1] = msg
    if msg.t == "snap2" then out.snap = msg
    elseif msg.t == "error" then out.errors[#out.errors + 1] = msg.reason
    else out[msg.t] = out[msg.t] or {}; table.insert(out[msg.t], msg) end
  end
  out.err = table.concat(out.errors, ";")
  return out
end

local function joined(server, api, name)
  local conn = api.connect(Messages.hello(name, nil, 2, nil, BinWire.VERSION))
  assert(server:step())
  conn:read()
  api.streams = api.streams or {}
  api.streams[#api.streams + 1] = conn
  return conn
end

local function send(conn, ...)
  for _, msg in ipairs({ ... }) do conn.incoming = conn.incoming .. frame(msg) end
end

local function words(text)
  local out = {}
  for w in text:gmatch("%S+") do out[#out + 1] = w end
  return out
end

local function queue(game, name, npc, seat)
  local Npc = env.import("test/npc.lua")
  for k, f in pairs(Npc.methods) do game[k] = f end
  g.IsTextLineEligible = function() return true end
  local unit, why = game:TestNpcQueue(npc or "NPC_Test_01", name, seat)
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

-- The guest's end of a private dialogue (what client/talk_local.lua sends).
local function guestEnds(conn, call, base, ops, played)
  local SeatState = env.import("multiplayer/seat_state.lua")
  local v = base
  if ops and #ops > 0 then
    v = base + 1
    for _, part in ipairs(SeatState.chunk(ops, { version = v, base = base })) do
      send(conn, Messages.seatDelta(part.v, part.base, part.i, part.n, part.ops))
    end
    send(conn, Messages.seatCommit(v, base, SeatState.digest(ops)))
  end
  send(conn, Messages.talkDone(call, v, played ~= false))
  return v
end

-- The seat context's scope for a synchronous call (hack/seat_context.lua
-- Ctx.scoped: CurrentRun.Hero is the seat's hero for the call), as on the
-- live authority (config.seatContext on).
local function seatScope()
  local SeatContext = env.import("hack/seat_context.lua")
  local active, scoped = SeatContext.active, SeatContext.scoped
  SeatContext.active = function() return true end
  SeatContext.scoped = function(_, run, hero, f, ...)
    local previous = run.Hero
    run.Hero = hero
    local results = table.pack(pcall(f, ...))
    run.Hero = previous
    if not results[1] then error(results[2], 0) end
    return table.unpack(results, 2, results.n)
  end
  return function() SeatContext.active, SeatContext.scoped = active, scoped end
end

local function recordOps(name)
  return { { op = "set", path = { "GameState", "TextLinesRecord", name }, value = true },
    { op = "set", path = { "CurrentRun", "TextLinesRecord", name }, value = true } }
end

test("D075 local: seat 2's private dialogue is handed to its guest; the authority plays nothing and waits", function()
  local restore = seatScope()
  local server, api, game, p1, p2 = twoSeats()
  queue(game, "TestTalk01", nil, 2)
  local reply = game:TalkCommand(words("talk use 2 NPC_Test_01"))
  eq(reply:match("^OK talk use seat=2 status=npc NPC_Test_01 local"), "OK talk use seat=2 status=npc NPC_Test_01 local", reply)
  eq(g.usedBy.ObjectId, 40002, "UseNPC user is seat 2's hero")
  eq(list(g.records), "", "no stock PlayTextLines on the authority")
  eq(g.screens, 0); eq(g.anims, 0, "no presentation on the authority")
  eq(g.afterUse, 0, "the stock UseNPC task waits for the guest")
  eq(game.talk.open[2].name, "TestTalk01")
  eq(g.invulnerable[40002], "PlayTextLines", "the talker's hero as stock 218-219")
  frames60(server, api, game, 3)
  local in2, in1 = inbox(p2), inbox(p1)
  eq(#in2.talkLocal, 1); eq(in1.talkLocal, nil, "only the talker's guest")
  local msg = in2.talkLocal[1]
  eq(msg.name, "TestTalk01"); eq(msg.npc, 500); eq(msg.src, "NPC_Test_01"); eq(msg.pv, 0)
  eq(in2.snap.room.dlg, nil, "no shared dialogue: nothing drawn by the others")
  eq(list(in2.snap.hud[2].blk), "talk", "seat 2 is blocked"); eq(in2.snap.hud[1].blk, nil, "seat 1 moves freely")
  local pose1 = Messages.ePose(Messages.env(1, 1, 7, 1, 1, 0),
    { x = 10, y = 0, z = 0, vx = 100, vy = 0, vz = 0, aimAngle = 0, mode = "walk", ackSnapTick = 0 })
  local ok1 = game:RouteBoundary(1, pose1)
  eq(ok1, true, "seat 1 boundary accepted")
  local pose2 = Messages.ePose(Messages.env(2, 1, 7, 1, 1, 0),
    { x = 10, y = 0, z = 0, vx = 100, vy = 0, vz = 0, aimAngle = 0, mode = "walk", ackSnapTick = 0 })
  local ok2, why2 = game:RouteBoundary(2, pose2)
  eq(ok2, false, "seat 2 boundary rejected while talking")
  eq(why2, "seat_blocked:talk", "seat 2 blocked by talk")
  -- The guest played it and sends its records, then its end.
  guestEnds(p2, msg.id, 0, recordOps("TestTalk01"))
  frames60(server, api, game, 3)
  in2 = inbox(p2)
  eq(in2.err, "", in2.err)
  eq(#in2.seatAck, 1); eq(in2.seatAck[1].v, 1); eq(in2.seatAck[1].resend, nil)
  eq(g.GameState.TextLinesRecord.TestTalk01, true, "the records applied (live state until perseat)")
  eq(g.afterUse, 1, "the stock UseNPC post part ran after the guest's end")
  eq(g.invulnerable[40002], nil); eq(g.ActiveEnemies[500] ~= nil, true)
  eq(game.talk.open[2], nil); eq(Dialogue.localCall(game.talk, msg.id).state, "done")
  eq(in2.snap.hud[2].blk, nil, "unblocked")
  local row
  for _, l in ipairs(game:SeatUplinkLines()) do if l:find("^seatUplink seat=2") then row = l end end
  eq(row:find("seatUplink seat=2 v=1 commits=1 applied=2 merged=0 rejected=0 resends=0", 1, true) ~= nil, true, row)
  restore()
end)

test("D075 local: two seats talk at once, each with its own call; records reach each seat's state", function()
  local server, api, game, p1, p2 = twoSeats()
  queue(game, "TestTalk01", nil, 2)
  queue(game, "OtherTalk01", "NPC_Test_02", 1)
  assert(game:SeatUse(2, "NPC_Test_01"))
  assert(game:SeatUse(1, "NPC_Test_02"))
  frames60(server, api, game, 3)
  local a, b = inbox(p1).talkLocal[1], inbox(p2).talkLocal[1]
  eq(a.name, "OtherTalk01"); eq(b.name, "TestTalk01")
  eq(game:SeatInputBlockLine():match("^seatInputBlock 1:talk,2:talk"), "seatInputBlock 1:talk,2:talk")
  guestEnds(p1, a.id, 0, recordOps("OtherTalk01"))
  frames60(server, api, game, 3)
  eq(game.talk.open[1], nil); eq(game.talk.open[2] ~= nil, true, "seat 2 still talks")
  guestEnds(p2, b.id, 0, recordOps("TestTalk01"))
  frames60(server, api, game, 3)
  eq(game.talk.open[2], nil); eq(g.afterUse, 2)
  eq(game:SeatUplink(1).v, 1); eq(game:SeatUplink(2).v, 1)
end)

test("D075 local: personal records only; a world path is refused and counted; a wrong base is sent back", function()
  local server, api, game, p1, p2 = twoSeats()
  queue(game, "TestTalk01", nil, 2)
  assert(game:SeatUse(2, "NPC_Test_01"))
  frames60(server, api, game, 3)
  local msg = inbox(p2).talkLocal[1]
  -- A version on top of a base the authority does not have.
  send(p2, Messages.seatDelta(6, 5, 1, 1, recordOps("TestTalk01")))
  frames60(server, api, game, 3)
  local in2 = inbox(p2)
  eq(in2.seatAck[1].resend, true); eq(in2.seatAck[1].v, 0)
  eq(in2.err:find("base 5 is not the seat's version 0", 1, true) ~= nil, true, in2.err)
  local ops = recordOps("TestTalk01")
  ops[#ops + 1] = { op = "set", path = { "GameState", "Flags", "TestFlag" }, value = true } -- world (once)
  ops[#ops + 1] = { op = "set", path = { "MapState", "TestKey" }, value = 1 } -- not a partition root
  guestEnds(p2, msg.id, 0, ops)
  frames60(server, api, game, 3)
  eq(g.GameState.TextLinesRecord.TestTalk01, true)
  eq(g.GameState.Flags, nil, "a world write is a request, not a personal delta")
  eq(game:SeatUplink(2).rejected, 2); eq(g.MapState.TestKey, nil, "a non-partition root is refused too")
  -- A done for records never committed is refused.
  local SeatState = env.import("multiplayer/seat_state.lua")
  eq(SeatState.classify("GameState.TextLinesRecord", "TestTalk01"), "personal")
end)

test("D075 local: A effects run on the authority in the seat's context once; L or unknown refused", function()
  local restore = seatScope()
  local server, api, game, p1, p2 = twoSeats()
  queue(game, "TestDrop01", nil, 2)
  assert(game:SeatUse(2, "NPC_Test_01"))
  frames60(server, api, game, 3)
  local msg = inbox(p2).talkLocal[1]
  send(p2, Messages.talkEffect(msg.id, "NPCRewardDrop", 1))
  frames60(server, api, game, 3)
  eq(list(g.drops), "HealDrop@40002", "the stock function, its stock args, as seat 2")
  send(p2, Messages.talkEffect(msg.id, "NPCRewardDrop", 1), Messages.talkEffect(msg.id, "NPCRewardDrop", 2),
    Messages.talkEffect(msg.id, "PlayCharacterAnim", 1))
  frames60(server, api, game, 3)
  local in2 = inbox(p2)
  eq(in2.err, "talkEffect: NPCRewardDrop#1 already ran;talkEffect: NPCRewardDrop #2 is not in TestDrop01;"
    .. "talkEffect: PlayCharacterAnim is L, not run by the authority")
  eq(#g.drops, 1, "once")
  send(p1, Messages.talkEffect(msg.id, "NPCRewardDrop", 1))
  frames60(server, api, game, 3)
  eq(inbox(p1).err, "talkEffect: no open dialogue " .. msg.id, "another seat's call")
  guestEnds(p2, msg.id, 0, recordOps("TestDrop01"))
  frames60(server, api, game, 3)
  local row
  for _, l in ipairs(game:TalkLines()) do if l:find("^talkLocal id=" .. msg.id) then row = l end end
  eq(row:find("effects=NPCRewardDrop:A:ran,NPCRewardDrop:A:repeated,NPCRewardDrop:A:refused,PlayCharacterAnim:L:refused", 1, true) ~= nil,
    true, row)
  restore()
end)

test("D075 lead ②: an NPC exit waits until every online seat has talked with it; an offline seat is not awaited", function()
  local server, api, game, p1, p2 = twoSeats()
  queue(game, "TestExit01", nil, 2)
  assert(game:SeatUse(2, "NPC_Test_01"))
  frames60(server, api, game, 3)
  local msg = inbox(p2).talkLocal[1]
  send(p2, Messages.talkEffect(msg.id, "ArtemisExitPresentation", 1))
  guestEnds(p2, msg.id, 0, recordOps("TestExit01"))
  frames60(server, api, game, 3)
  eq(g.exits, 0, "seat 1 has not talked with it: the NPC stays")
  eq(g.ActiveEnemies[500] ~= nil, true)
  local row
  for _, l in ipairs(game:TalkLines()) do if l:find("^talkNpc id=500") then row = l end end
  eq(row, "talkNpc id=500 name=NPC_Test_01 talked=2 exitsWaiting=ArtemisExitPresentation@2")
  -- Seat 1 talks with it too: the exit runs.
  queue(game, "TestTalk01", nil, 1)
  assert(game:SeatUse(1, "NPC_Test_01"))
  frames60(server, api, game, 3)
  local m1 = inbox(p1).talkLocal[1]
  guestEnds(p1, m1.id, 0, recordOps("TestTalk01"))
  frames60(server, api, game, 3)
  eq(g.exits, 1, "every online seat talked: the NPC leaves, once")
  -- Offline: a second NPC's exit with seat 1 gone runs at once.
  local npc2 = g.npc2
  npc2.InteractTextLineSets.TestExit02 = { Name = "TestExit02", { Cue = "/VO/X", Text = "Bye.", PostLineFunctionName = "ArtemisExitPresentation" } }
  queue(game, "TestExit02", "NPC_Test_02", 2)
  g.positions[501] = { X = 100, Y = 30 }
  p1:close()
  frames60(server, api, game, 6)
  assert(game:SeatUse(2, "NPC_Test_02"))
  frames60(server, api, game, 3)
  local m2 = inbox(p2).talkLocal[1]
  send(p2, Messages.talkEffect(m2.id, "ArtemisExitPresentation", 1))
  guestEnds(p2, m2.id, 1, recordOps("TestExit02"))
  frames60(server, api, game, 3)
  eq(g.exits, 2, "seat 1 offline is not awaited")
end)

test("D075 local: the talker's guest drops: the call is given up, the stock task goes on", function()
  local server, api, game, p1, p2 = twoSeats()
  queue(game, "TestTalk01", nil, 2)
  assert(game:SeatUse(2, "NPC_Test_01"))
  frames60(server, api, game, 3)
  local msg = inbox(p2).talkLocal[1]
  p2:close()
  frames60(server, api, game, 6)
  eq(Dialogue.localCall(game.talk, msg.id).state, "aborted"); eq(Dialogue.localCall(game.talk, msg.id).why, "offline")
  eq(g.afterUse, 1, "the stock UseNPC task ended")
  eq(g.invulnerable[40002], nil)
end)

-- Shared: a dialogue no seat's action started (a room event) plays on the authority as data.
local function roomEvent(game, name, npc)
  g.thread(function() g.PlayTextLines(npc or g.npc, (npc or g.npc).InteractTextLineSets[name]) end)
end

test("D078 shared: a room event dialogue plays on the authority as data only; every window draws it", function()
  local server, api, game, p1, p2 = twoSeats()
  roomEvent(game, "TestTalk01")
  eq(list(g.records), "TestTalk01", "the stock PlayTextLines ran for its records")
  eq(g.screens, 0, "no dialogue screen on the authority (switch off)")
  eq(g.displayed, 0, "the stock DisplayTextLine did not draw")
  eq(g.anims, 0, "the L line function was skipped"); eq(game.talk.counts.presentSkipped, 1)
  frames60(server, api, game, 3)
  local in1, in2 = inbox(p1), inbox(p2)
  for _, snap in ipairs({ in1.snap, in2.snap }) do
    eq(snap.room.dlg.name, "TestTalk01"); eq(snap.room.dlg.by, 1, "the representative seat initiates")
    eq(snap.room.dlg.sh, true); eq(snap.room.dlg.key, "Test_0001")
    eq(list(snap.hud[1].blk), "talk"); eq(list(snap.hud[2].blk), "talk", "every seat blocked")
  end
  send(p2, Messages.talk("advance"))
  frames60(server, api, game, 3)
  eq(inbox(p2).err, "talk advance: seat 2 has no dialogue line")
  send(p1, Messages.talk("advance"))
  frames60(server, api, game, 3)
  eq(game.talk.shared.line.n, 2)
  send(p1, Messages.talk("advance"))
  frames60(server, api, game, 3)
  eq(Dialogue.playing(game.talk), false)
  -- Lead D075 ③: a non main story shared dialogue is heard by every online seat.
  local event = game.talk.mainline[1]
  eq(event.kind, "shared"); eq(list(event.present), "1,2"); eq(event.applied[1] ~= nil and event.applied[2] ~= nil, true)
end)

test("D078 switch: with authorityPresentation the stock display runs on the authority; the state is the same", function()
  local results = {}
  for _, present in ipairs({ false, true }) do
    env.config.authorityPresentation = present
    local server, api, game, p1, p2 = twoSeats()
    game.talkMainlineTest = { TestChoice01 = false }
    roomEvent(game, "TestChoice01")
    frames60(server, api, game, 3)
    eq(inbox(p1).snap.room.dlg.wait, "choice")
    send(p1, Messages.talk("vote", 2))
    frames60(server, api, game, 3)
    send(p1, Messages.talk("advance"))
    frames60(server, api, game, 3)
    eq(Dialogue.playing(game.talk), false)
    results[#results + 1] = ("%s %s %s %s"):format(tostring(g.GameState.TextLinesChoiceRecord.TestChoice01),
      tostring(g.CurrentRun.TextLinesChoiceRecord.TestChoice01), tostring(g.GameState.TextLinesRecord.TestChoice01), list(g.effects))
    eq(g.displayed > 0, present, "the stock DisplayTextLine draws only with the switch on")
    eq(g.screens > 0, present)
  end
  env.config.authorityPresentation = false
  eq(results[1], "Choice_TestAccept Choice_TestAccept true accept")
  eq(results[2], results[1], "the same world state either way")
end)

test("D079 auto line: the reporting window's advance moves it; initiator offline -> the representative; silent -> timeout", function()
  local server, api, game, p1, p2 = twoSeats()
  game:RunSharedDialogue(2, function() roomEvent(game, "TestAuto01") end)
  frames60(server, api, game, 3)
  local dlg = inbox(p1).snap.room.dlg
  eq(dlg.au, true); eq(dlg.ad, 2, "the initiator reports")
  send(p2, Messages.talk("advance"))
  frames60(server, api, game, 3)
  eq(Dialogue.playing(game.talk), false); eq(game.talk.shared.lastLine.advanced, 2)
  -- Initiator offline: the representative (seat 1) reports.
  game:RunSharedDialogue(2, function() roomEvent(game, "TestAuto01") end)
  p2:close()
  frames60(server, api, game, 6)
  eq(inbox(p1).snap.room.dlg.ad, 1)
  send(p1, Messages.talk("advance"))
  frames60(server, api, game, 3)
  eq(game.talk.shared.lastLine.advanced, 1)
  -- Nobody reports: only the timeout guard (config.talkAutoTimeout), no presentation time on the authority.
  env.config.talkAutoTimeout = 2
  roomEvent(game, "TestAuto01")
  frames60(server, api, game, 60)
  eq(Dialogue.playing(game.talk), true, "1 s: still waiting")
  frames60(server, api, game, 66)
  eq(Dialogue.playing(game.talk), false); eq(game.talk.shared.lastLine.advanced, "auto-timeout")
  eq(game.talk.counts["auto-timeout"], 1)
  env.config.talkAutoTimeout = nil
end)

test("D085: a main story dialogue in a seat's event (the night's end) plays shared, that seat initiates, nobody gathers", function()
  local server, api, game, p1, p2 = twoSeats()
  game.talkMainlineTest = { TestTalk01 = true }
  -- Seat 1 is the representative; the night ends as seat 2 (hack/down.lua endNight).
  game:RunSeatEvent(2, function() roomEvent(game, "TestTalk01") end)
  frames60(server, api, game, 3)
  local in1, in2 = inbox(p1), inbox(p2)
  for _, snap in ipairs({ in1.snap, in2.snap }) do
    eq(snap.room.gat, nil, "no gathering (a room event)")
    eq(snap.room.dlg.name, "TestTalk01"); eq(snap.room.dlg.by, 2, "the event's seat initiates")
  end
  eq(in1.talkLocal, nil); eq(in2.talkLocal, nil, "not a private dialogue")
  eq(game.talk.counts.gathered, nil)
  send(p1, Messages.talk("advance"))
  frames60(server, api, game, 3)
  eq(inbox(p1).err, "talk advance: seat 1 has no dialogue line")
  send(p2, Messages.talk("advance")); frames60(server, api, game, 3)
  send(p2, Messages.talk("advance")); frames60(server, api, game, 3)
  eq(Dialogue.playing(game.talk), false)
  local event = game.talk.mainline[1]
  eq(event.talker, 2); eq(list(event.present), "1,2", "every online seat heard it")
  eq(game.talkUser, nil); eq(game.talkEventUser, nil, "the marks end with the event")
end)

test("D066: a mainline room event / BossIntro (actionSeat == nil) with SeatOfHero does NOT gather", function()
  local server, api, game, p1, p2 = twoSeats()
  game.talkMainlineTest = { TestTalk01 = true }
  -- Model SeatContext returning seat 1 while both seats are far from the boss/NPC.
  local origSeatOfHero = game.SeatOfHero
  game.SeatOfHero = function() return 1 end
  g.positions[g.npc.ObjectId] = { X = 5000, Y = 5000 }
  roomEvent(game, "TestTalk01")
  frames60(server, api, game, 3)
  game.SeatOfHero = origSeatOfHero
  local in1, in2 = inbox(p1), inbox(p2)
  for _, snap in ipairs({ in1.snap, in2.snap }) do
    eq(snap.room.gat, nil, "no gathering deadlock on BossIntro/room event")
    eq(snap.room.dlg.name, "TestTalk01"); eq(snap.room.dlg.by, 1)
  end
  eq(game.talk.counts.gathered, nil)
end)

test("D085: a non main story dialogue in a seat's event is that seat's own: local on its guest", function()
  local restore = seatScope()
  local server, api, game, p1, p2 = twoSeats()
  game:RunSeatEvent(2, function() roomEvent(game, "TestTalk01") end)
  frames60(server, api, game, 3)
  local in1, in2 = inbox(p1), inbox(p2)
  eq(#in2.talkLocal, 1); eq(in2.talkLocal[1].name, "TestTalk01"); eq(in1.talkLocal, nil, "only the event seat's guest")
  eq(in1.snap.room.dlg, nil, "nothing shared")
  eq(list(g.records), "", "the authority plays nothing")
  restore()
end)

test("main story vote on a shared dialogue: tie -> the initiator's option, choice record and branch once", function()
  local server, api, game, p1, p2 = twoSeats()
  game.talkMainlineTest = { TestChoice01 = true }
  game:RunSharedDialogue(2, function() roomEvent(game, "TestChoice01") end)
  frames60(server, api, game, 3)
  eq(list(inbox(p1).snap.room.dlg.vote.votes), "0,0")
  send(p1, Messages.talk("vote", 1))
  send(p2, Messages.talk("vote", 2))
  frames60(server, api, game, 3)
  eq(g.GameState.TextLinesChoiceRecord.TestChoice01, "Choice_TestAccept"); eq(game.talk.shared.lastLine.reason, "tie talker")
  eq(game.talk.shared.line.key, "Mel_0002", "the branch line")
  send(p2, Messages.talk("advance"))
  frames60(server, api, game, 3)
  eq(list(g.effects), "accept", "the branch's state function ran once"); eq(game.talk.counts.deliveredChoice, 1)
end)

-- Lead (hub h7gift): retail GiveGift waits before its PlayTextLines; the team
-- event's shared mode and initiator belong to the task that started it.
test("team event: shared with its initiator after waits and in the tasks it starts; nothing leaks to other tasks", function()
  local server, api, game, p1, p2 = twoSeats()
  local function finish()
    for _ = 1, 10 do
      if not Dialogue.playing(game.talk) then return end
      send(p2, Messages.talk("advance")); send(p1, Messages.talk("advance"))
      frames60(server, api, game, 3)
    end
  end
  game:RunSharedDialogue(2, function()
    g.thread(function()
      g.wait(0.1); g.wait(0.1)
      g.thread(function()
        g.wait(0.1)
        g.PlayTextLines(g.npc, g.npc.InteractTextLineSets.TestTalk01)
      end)
    end)
  end)
  eq(Dialogue.playing(game.talk), false, "nothing played yet: the task is waiting")
  eq(game:TalkSharedBy(), nil, "the caller's task is not marked after the call")
  frames60(server, api, game, 6)
  eq(Dialogue.playing(game.talk), true, "played after three waits")
  eq(Dialogue.current(game.talk).by, 2, "the initiator, not the representative (seat 1)")
  eq(inbox(p1).snap.room.dlg.by, 2)
  eq(game.talk.mainline[#game.talk.mainline].kind, "dialogue", "a team event, not a room event")
  finish()
  eq(Dialogue.playing(game.talk), false)
  -- A room event started afterwards by another task is not the team event's.
  roomEvent(game, "TestTalk01")
  eq(Dialogue.current(game.talk).by, 1, "the representative")
  eq(game.talk.mainline[#game.talk.mainline].kind, "shared")
  finish()
end)

test("D066: a main story dialogue started at an NPC gathers (talking, far), then plays shared", function()
  local server, api, game, p1, p2 = twoSeats()
  game.talkMainlineTest = { TestTalk01 = true }
  queue(game, "TestTalk01", nil, 2)
  queue(game, "OtherTalk01", "NPC_Test_02", 1)
  assert(game:SeatUse(1, "NPC_Test_02")) -- seat 1 talks privately on its guest
  frames60(server, api, game, 3)
  local m1 = inbox(p1).talkLocal[1]
  local reply = game:TalkCommand(words("talk use 2 NPC_Test_01"))
  eq(reply:match("^OK talk use seat=2 status=npc NPC_Test_01 gathering"), "OK talk use seat=2 status=npc NPC_Test_01 gathering", reply)
  frames60(server, api, game, 3)
  local gat = inbox(p1).snap.room.gat
  eq(gat.by, 2); eq(list(gat.wait), "talking,ok"); eq(Messages.validGather(gat), true)
  g.positions[40000] = { X = -1000, Y = 0 }
  guestEnds(p1, m1.id, 0, recordOps("OtherTalk01"))
  frames60(server, api, game, 6)
  eq(list(inbox(p2).snap.room.gat.wait), "far,ok")
  g.positions[40000] = { X = 100, Y = 0 }
  frames60(server, api, game, 6)
  local snap = inbox(p1).snap
  eq(snap.room.gat, nil, "gathered"); eq(snap.room.dlg.by, 2); eq(snap.room.dlg.name, "TestTalk01")
  eq(list(snap.hud[1].blk), "talk"); eq(list(snap.hud[2].blk), "talk")
  eq(list(g.records), "TestTalk01", "played on the authority (shared)")
  eq(game.talk.counts.gathered, 1)
end)

test("D066: only the initiator cancels a gathering; the line goes back to its NPC", function()
  local server, api, game, p1, p2 = twoSeats()
  game.talkMainlineTest = { TestTalk01 = true }
  local npc = queue(game, "TestTalk01", nil, 2)
  g.positions[40000] = { X = -1000, Y = 0 }
  assert(game:SeatUse(2, "NPC_Test_01"))
  frames60(server, api, game, 3)
  send(p1, Messages.talk("cancel"))
  frames60(server, api, game, 3)
  eq(inbox(p1).err, "talk cancel: only the talker (seat 2) cancels")
  send(p2, Messages.talk("cancel"))
  frames60(server, api, game, 6)
  eq(inbox(p2).snap.room.gat, nil); eq(list(g.records), "", "never played")
  eq(npc.NextInteractLines and npc.NextInteractLines.Name, "TestTalk01", "the line is back on its NPC")
end)

test("D066 + lead ③: a seat offline during a shared dialogue gets its records once on return; no resource taken", function()
  local server, api, game, p1, p2 = twoSeats()
  g.GameState.Resources = { Money = 100 }
  p2:close()
  frames60(server, api, game, 6)
  roomEvent(game, "TestTalk01")
  send(p1, Messages.talk("advance"))
  frames60(server, api, game, 3)
  send(p1, Messages.talk("advance"))
  frames60(server, api, game, 3)
  local event = game.talk.mainline[1]
  eq(list(event.present), "1"); eq(list(event.absent), "2"); eq(event.applied[2], nil)
  local back = joined(server, api, "Guest2")
  frames60(server, api, game, 6)
  eq(event.applied[2] ~= nil, true); eq(game.talk.counts.catchUp, 1)
  eq(g.GameState.Resources.Money, 100, "no resource taken")
  frames60(server, api, game, 6)
  eq(game.talk.counts.catchUp, 1, "not twice")
  back:read()
end)

test("a map load ends the dialogues of the map left (p5use 9fdf00d): local call, shared, gather", function()
  local server, api, game, p1, p2 = twoSeats()
  g.SessionState = { MapLoads = 4 }
  queue(game, "TestTalk01", nil, 2)
  assert(game:SeatUse(2, "NPC_Test_01"))
  roomEvent(game, "OtherTalk01", g.npc2)
  frames60(server, api, game, 3)
  eq(game.talk.open[2] ~= nil, true); eq(Dialogue.playing(game.talk), true)
  eq(game:TalkBlocks(1), true); eq(game:TalkBlocks(2), true)
  g.SessionState.MapLoads = 5 -- a reset / room change: stock drops those tasks
  frames60(server, api, game, 3)
  eq(game.talk.open[2], nil, "the local call ended"); eq(Dialogue.playing(game.talk), false, "the shared one ended")
  eq(game.talk.counts.mapEnded, 2); eq(game:TalkBlocks(1), false); eq(game:TalkBlocks(2), false, "nobody blocked in the next room")
  -- A format change of the talk state is a resident state schema change (hot reload refused, src/reload.lua).
  eq(Dialogue.STATE_SCHEMA, 2)
end)

test("guest: a map load ends this window's private dialogue (talkDone played=false)", function()
  local TalkLocal = env.import("client/talk_local.lua")
  local gg = { SessionState = { MapLoads = 2 }, GameState = {}, CurrentRun = {}, EnemyData = { NPC_Test_01 = { Name = "NPC_Test_01",
    InteractTextLineSets = { T = { Name = "T", { Cue = "/VO/X", Text = "x" } } } } } }
  function gg.DeepCopyTable(t) local o = {} for k, v in pairs(t) do o[k] = v end return o end
  function gg.thread(fn) local co = coroutine.create(fn); assert(coroutine.resume(co)) end
  function gg.PlayTextLines() coroutine.yield() end -- waits forever (its map goes)
  local st, out = TalkLocal.new(), {}
  local function send(msg) out[#out + 1] = msg; return true end
  TalkLocal.receive(st, Messages.talkLocal(4, "T", 500, "NPC_Test_01", nil, 0))
  TalkLocal.frame(st, gg, send, nil, nil, { byKey = { a = { authorityId = 500, id = 77 } } })
  eq(st.current.state, "playing")
  -- The stock dialogue screen is open (the line was showing) when the map goes.
  local anims, destroyed, closed = {}, {}, 0
  gg.ActiveScreens = { Dialog = { Name = "Dialog", CurrentPortrait = "Portrait_Test_01", PortraitId = 11, BackgroundId = 12,
    NameplateId = 13, ChoiceIds = { 14 }, LeakedIds = { 15 } } }
  function gg.SetAnimation(args) anims[#anims + 1] = args.DestinationId .. ":" .. args.Name end
  function gg.Destroy(args) for _, id in ipairs(args.Ids or { args.Id }) do destroyed[#destroyed + 1] = id end end
  function gg.OnScreenCloseFinished(screen) closed = closed + 1; gg.ActiveScreens[screen.Name] = nil end
  gg.SessionState.MapLoads = 3
  TalkLocal.frame(st, gg, send, nil, nil, {})
  TalkLocal.frame(st, gg, send, nil, nil, {})
  eq(st.current, nil); eq(out[#out].t, "talkDone"); eq(out[#out].played, false); eq(out[#out].why, "map")
  -- D136 A2 & S4: synchronous atomic teardown (zero portrait exit delay, zero async wait(0.3));
  -- every component destroyed and screen closed synchronously.
  eq(list(anims), "")
  table.sort(destroyed); eq(list(destroyed), "11,12,13,14,15")
  eq(closed, 1); eq(gg.ActiveScreens.Dialog, nil); eq(st.screenClosed, 1)
end)

test("console: out of reach, roster, status", function()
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
  eq(game:TalkCommand(words("talk use 2 NPC_Test_01")):match("^OK talk use seat=2 status=npc NPC_Test_01 %a+"), "OK talk use seat=2 status=npc NPC_Test_01 local")
end)

-- ---------------------------------------------------------------- guest
local function guestScreen()
  local nextId, comps = 5000, {}
  local gg = {
    ScreenCenterX = 960, ScreenCenterY = 540, speech = {}, threads = {},
    NotifyResultsTable = {},
    ScreenData = { Dialog = { Name = "Dialog", DefaultGroup = "Combat_Menu", ComponentData = {
      DialogueText = { TextArgs = { Font = "LatoMedium" } },
    } } },
    CreateScreenObstacle = function(args) nextId = nextId + 1; comps[nextId] = { args = args }; return nextId end,
    CreateTextBox = function(args) comps[args.Id].text = args.Text or args.RawText; comps[args.Id].raw = args.RawText end,
    DestroyTextBox = function(args) comps[args.Id].text = nil end,
    Destroy = function(args)
      if args.Id then comps[args.Id] = nil end
      if type(args.Ids) == "table" then for _, id in ipairs(args.Ids) do comps[id] = nil end end
    end,
    SetAnimation = function(args) if comps[args.DestinationId] then comps[args.DestinationId].anim = args.Name end end,
    LoadPackages = function(args) comps.package = args.Name end,
    PlayTextLines = function() error("a shared dialogue uses DisplayTextLine, not PlayTextLines, on a guest") end,
    StopSound = function() end,
    DeepCopyTable = function(t)
      local function copy(v) if type(v) ~= "table" then return v end local o = {} for k, x in pairs(v) do o[k] = copy(x) end return o end
      return copy(t)
    end,
    NotifyOnControlPressed = function() end,
  }
  gg.NotifyOnInteract = function(args) gg.interactIds = args and args.Ids; gg.interactNotify = args and args.Notify end
  gg.notifyExistingWaiters = function(ev) gg.notified = ev end
  gg.IdExists = function(args) return comps[args.Id] ~= nil end
  function gg.PlaySpeechCue(cue) gg.speech[#gg.speech + 1] = cue; return 900 + #gg.speech end
  function gg.waitUntil(event) gg.waitingFor = event; gg.waitCo = coroutine.running(); coroutine.yield() end
  function gg.wait(s) gg.waitingFor = "wait " .. s; gg.waitCo = coroutine.running(); coroutine.yield() end
  function gg.thread(fn, ...) local co = coroutine.create(fn); assert(coroutine.resume(co, ...)) end
  function gg.finish() local co = gg.waitCo; gg.waitCo = nil; assert(coroutine.resume(co)) end
  -- Retail AutoAdvanceNarration contract (NarrativeLogic.lua:1103-1113).
  function gg.AutoAdvanceNarration(screen, source, cue)
    if cue ~= nil then
      if cue == "/EmptyCue" then gg.wait(3.0) else gg.waitUntil(cue) end
    end
    gg.notifyExistingWaiters("NarrativeLineNextInput")
  end
  -- Retail DisplayTextLine contract (NarrativeLogic.lua:652-1007).
  function gg.DisplayTextLine(screen, source, line)
    if line.Portrait ~= nil then
      if screen.PortraitId == nil then
        screen.PortraitId = gg.CreateScreenObstacle({ Name = "BlankObstacle", Group = "Combat_Menu" })
      end
      if screen.CurrentPortrait ~= nil and screen.CurrentPortrait ~= line.Portrait then
        gg.SetAnimation({ DestinationId = screen.PortraitId, Name = screen.CurrentPortrait .. "_Exit" })
      end
      screen.CurrentPortrait = line.Portrait
      gg.SetAnimation({ DestinationId = screen.PortraitId, Name = line.Portrait })
    end
    local isNar = line.IsNarration or (line.Portrait == nil and screen.CurrentPortrait == nil)
    screen.BackgroundId = gg.CreateScreenObstacle({ Name = isNar and "NarrationBubble" or "DialogueSpeechBubble", Group = "Combat_Menu" })
    gg.CreateTextBox({ Id = screen.BackgroundId, Text = line.Cue and line.Cue:sub(5) or nil, RawText = line.Text })
    gg.PlaySpeechCue(line.Cue, nil, nil, "Interrupt", false)
    if line.Choices ~= nil then
      screen.ChoiceIds = {}
      for k, ch in ipairs(line.Choices) do
        local cid = gg.CreateScreenObstacle({ Name = "ContextualActionButton", Group = "Combat_Menu" })
        gg.CreateTextBox({ Id = cid, Text = ch.ChoiceText })
        screen.ChoiceIds[k] = cid
      end
    end
    if line.AutoAdvance then gg.thread(gg.AutoAdvanceNarration, screen, source, line.Cue) end
    if line.Choices ~= nil then
      gg.NotifyOnInteract({ Ids = screen.ChoiceIds, Notify = "NarrativeLineChoiceInput" })
      gg.waitUntil("NarrativeLineChoiceInput")
    else
      gg.NotifyOnControlPressed({ Names = { "Confirm" }, Notify = "NarrativeLineNextInput" })
      gg.waitUntil("NarrativeLineNextInput")
    end
  end
  return gg, comps
end

test("guest window: the shared dialogue drives retail DisplayTextLine with vote overlay; legacy draw removed", function()
  local gg, comps = guestScreen()
  local state = DialogueView.new()
  eq(DialogueView.draw, nil, "DialogueView.draw removed (D102 B3)")
  local dlg = { id = 1, name = "TestTalk01", by = 2, n = 1, key = "Test_0001", sp = "NPC_Test_01", pt = "Portrait_Test_01",
    wait = "advance", sh = true }
  DialogueView.update(state, gg, dlg, 1, 10, 10, { "Guest1", "Guest2" })
  eq(state.shown, true); eq(state.mode, "shared"); eq(state.native, true)
  local portraitId = state.screen.PortraitId
  eq(comps[portraitId].anim, "Portrait_Test_01"); eq(comps.package, "Test")
  eq(comps[state.ids.box].args.Name, "DialogueSpeechBubble"); eq(comps[state.ids.box].text, "Test_0001")
  eq(list(gg.speech), "/VO/Test_0001", "the line's stock voice plays via DisplayTextLine")
  local created = state.created
  DialogueView.update(state, gg, dlg, 1, 11, 10, {})
  eq(state.created, created, "same line: nothing rebuilt"); eq(#gg.speech, 1, "nor replayed")
  local choice = { id = 1, name = "TestTalk01", by = 2, n = 2, key = "Choice_TestPrompt", nar = true, wait = "choice", sh = true,
    ch = { "Choice_TestDecline", "Choice_TestAccept" }, vote = { left = 20, votes = { 1, 0 } } }
  local calls = {}
  local talk = function(op, k) calls[#calls + 1] = op .. ":" .. tostring(k); return true end
  DialogueView.update(state, gg, choice, 1, 12, 12, { "Guest1", "Guest2" }, talk)
  eq(state.screen.PortraitId, portraitId, "one portrait for the dialogue (stock): a line without one keeps it")
  eq(comps[state.ids.box].args.Name, "NarrationBubble")
  eq(comps[state.ids.vote].raw, "Guest1 (you) chose 1 | Guest2 undecided -- 20 s left")
  DialogueView.update(state, gg, choice, 1, 17.5, 12, { "Guest1", "Guest2" }, talk)
  eq(comps[state.ids.vote].raw, "Guest1 (you) chose 1 | Guest2 undecided -- 15 s left", "counts down locally")
  -- Native choice button click via NarrativeLineChoiceInput bridges to Client:talk("vote", 2).
  gg.NotifyResultsTable.NarrativeLineChoiceInput = state.buttons.choice2
  gg.finish()
  eq(state.errors, 0, "no native DisplayTextLine error")
  eq(list(calls), "vote:2", "a main story vote: every seat votes via native choice button")
  -- The end: screen closes cleanly with _Exit animation and zero leaked obstacles.
  DialogueView.update(state, gg, nil, 1, 21, 21, {})
  eq(next(state.ids), nil); eq(state.shown, false); eq(state.screen, nil)
  for id in pairs(comps) do if type(id) == "number" then error("component left " .. id) end end
  local lines = {}
  DialogueView.lines(state, gg, lines)
  local row
  for _, l in ipairs(lines) do if l:find("^talkViewParts ") then row = l end end
  eq(row, "talkViewParts alive=0 portrait=none native=true")
  -- A portrait change inside one dialogue passes through retail DisplayTextLine.
  local a = { id = 5, name = "T", by = 1, n = 1, key = "K1", pt = "Portrait_A_01", wait = "advance", sh = true }
  local b = { id = 5, name = "T", by = 1, n = 2, key = "K2", pt = "Portrait_B_01", wait = "advance", sh = true }
  DialogueView.update(state, gg, a, 1, 30, 30, {})
  local pid = state.screen.PortraitId
  DialogueView.update(state, gg, b, 1, 31, 31, {})
  eq(comps[pid].anim, "Portrait_B_01", "the same portrait obstacle transitions via DisplayTextLine")
  -- An interruption (dialogue gone) closes cleanly.
  DialogueView.update(state, gg, nil, 1, 32, 32, {})
  for id in pairs(comps) do if type(id) == "number" then error("component left after an interruption " .. id) end end
  eq(DialogueView.text("talk.vote.left", 3), "3 s left", "H2T text by key (ui/strings.lua)")
end)

test("D079 guest: the reporting window plays an auto line via retail AutoAdvanceNarration; a takeover replays it", function()
  local gg = guestScreen()
  local state = DialogueView.new()
  local sent = {}
  local talk = function(op) sent[#sent + 1] = op; return true end
  local auto = { id = 4, name = "TestAuto01", by = 2, n = 1, key = "Test_0005", wait = "advance", sh = true, au = true, ad = 2 }
  DialogueView.update(state, gg, auto, 1, 10, 10, {}, talk)
  eq(gg.waitingFor, "NarrativeLineNextInput", "seat 1 is not the reporter (does not await cue)")
  eq(#sent, 0)
  local s2 = DialogueView.new()
  DialogueView.update(s2, gg, auto, 2, 10, 10, {}, talk)
  -- Reporter seat 2 launched retail AutoAdvanceNarration which waits on /VO/Test_0005.
  local coAuto = gg.waitCo
  -- Re-capture: AutoAdvanceNarration runs inside DisplayTextLine before NarrativeLineNextInput wait.
  eq(s2.autoKey, "4:1:Test_0005@2")
  -- Trigger takeover to seat 1 (initiator offline): seat 1 replays voice and launches AutoAdvanceNarration.
  auto.ad = 1
  DialogueView.update(state, gg, auto, 1, 11, 11, {}, talk)
  eq(state.takeovers, 1); eq(gg.speech[#gg.speech], "/VO/Test_0005")
  eq(gg.waitingFor, "/VO/Test_0005", "the stock way: wait for the voice cue (AutoAdvanceNarration 1103-1110)")
  gg.finish()
  eq(list(sent), "advance")
  local lines = {}
  DialogueView.lines(state, gg, lines)
  local row
  for _, l in ipairs(lines) do if l:find("^talkViewVoice") then row = l end end
  eq(row:find("talkViewVoice auto=true reporter=1", 1, true) ~= nil and row:find("takeovers=1", 1, true) ~= nil, true, row)
end)

-- A guest's own stock narrative (the shape of NarrativeLogic.lua) behind the real guest gate.
local function guestStock()
  local gg = { GameState = { TextLinesRecord = {}, Flags = {} }, CurrentRun = { TextLinesRecord = {}, Hero = { ObjectId = 7 } },
    played = {}, drops = 0, menus = 0, threads = {} }
  gg.EnemyData = { NPC_Test_01 = { Name = "NPC_Test_01", Portrait = "Portrait_Test_01", InteractTextLineSets = {
    TestDrop01 = { Name = "TestDrop01",
      { Cue = "/VO/Test_0003", Text = "Take this.", PostLineFunctionName = "NPCRewardDrop", PostLineFunctionArgs = { Name = "HealDrop" } },
      { Cue = "/VO/Test_0006", Text = "Pick one.", PostLineFunctionName = "IcarusBenefitChoice" } } } } }
  function gg.DeepCopyTable(t)
    local function copy(v) if type(v) ~= "table" then return v end local o = {} for k, x in pairs(v) do o[k] = copy(x) end return o end
    return copy(t)
  end
  function gg.thread(fn, ...) local co = coroutine.create(fn); assert(coroutine.resume(co, ...)) end
  function gg.CallFunctionName(name, ...) return gg[name](...) end
  function gg.PlayTextLine(screen, textLines, parentLine, _, source)
    gg.CurrentRun.TextLinesRecord[textLines.Name] = true
    gg.GameState.TextLinesRecord[textLines.Name] = true
    for _, l in ipairs(textLines) do
      gg.played[#gg.played + 1] = l.Cue
      if l.PostLineFunctionName then gg.CallFunctionName(l.PostLineFunctionName, source, l.PostLineFunctionArgs, textLines, screen) end
    end
  end
  function gg.PlayTextLines(source, textLines)
    gg.speaker = source.ObjectId
    gg.PlayTextLine({}, textLines, nil, nil, source)
  end
  function gg.NPCRewardDrop() gg.drops = gg.drops + 1 end
  function gg.IcarusBenefitChoice() gg.menus = gg.menus + 1 end
  return gg
end

test("D075 guest: a private dialogue plays with the stock narrative here; A effects go up, records go up as a delta", function()
  local TalkLocal = env.import("client/talk_local.lua")
  local SeatState = env.import("multiplayer/seat_state.lua")
  local gg = guestStock()
  local gate = Gate.new()
  Gate.install(gate, gg, "test")
  -- Outside the private dialogue the guest gate refuses the stock narrative (D040).
  eq(gg.PlayTextLines({ ObjectId = 1 }, { Name = "X" }), nil); eq(gate.rejected.PlayTextLines, 1)
  local st = TalkLocal.new()
  local out = {}
  local function send(msg) out[#out + 1] = msg; return true end
  local puppets = { byKey = { ["7:9"] = { authorityId = 500, id = 4242 } } }
  TalkLocal.receive(st, Messages.talkLocal(3, "TestDrop01", 500, "NPC_Test_01", nil, 4))
  TalkLocal.frame(st, gg, send, Gate, gate, puppets)
  eq(list(gg.played), "/VO/Test_0003,/VO/Test_0006", "the stock narrative ran here")
  eq(gg.speaker, 4242, "the NPC's puppet speaks")
  eq(gate.talkAllowed.PlayTextLines, 1, "passed in the dialogue task only")
  eq(gg.drops, 0, "the A function did not run here"); eq(gg.menus, 0, "a menu function is refused")
  eq(out[1].t, "talkEffect"); eq(out[1].fn, "NPCRewardDrop"); eq(out[1].occ, 1); eq(out[1].id, 3)
  TalkLocal.frame(st, gg, send, Gate, gate, puppets)
  local kinds = {}
  for _, msg in ipairs(out) do kinds[#kinds + 1] = msg.t end
  eq(list(kinds), "talkEffect,seatDelta,seatCommit,talkDone")
  local delta, commit, done = out[2], out[3], out[4]
  eq(delta.base, 4); eq(delta.v, 5, "on the authority's version (pv)")
  eq(Messages.validSeatDelta(delta), true); eq(Messages.validSeatCommit(commit), true); eq(Messages.validTalkDone(done), true)
  local paths = {}
  for _, op in ipairs(delta.ops) do paths[#paths + 1] = table.concat(op.path, ".") end
  table.sort(paths)
  eq(list(paths), "CurrentRun.TextLinesRecord.TestDrop01,GameState.TextLinesRecord.TestDrop01")
  eq(commit.digest, SeatState.digest(delta.ops)); eq(done.v, 5); eq(done.played, true)
  eq(gate.talkTask, nil, "the gate closed again")
  eq(gg.PlayTextLines({ ObjectId = 1 }, { Name = "Y" }), nil); eq(gate.rejected.PlayTextLines, 2)
  -- The authority asks for a resend on its version (seatAck routes directly to SeatUplink, client/connection.lua).
  local SeatUplink = env.import("client/seat_uplink.lua")
  eq(TalkLocal.receive(st, Messages.seatAck(2, true, "base_4_is_not_v2")), false, "dead seatAck branch removed from TalkLocal.receive")
  SeatUplink.receive(st.uplink, Messages.seatAck(2, true, "base_4_is_not_v2"))
  st.counts.resend = (st.counts.resend or 0) + 1
  out = {}
  TalkLocal.frame(st, gg, send, Gate, gate, puppets)
  eq(out[1].base, 2); eq(out[#out].t, "talkDone"); eq(out[#out].v, 3)
  -- The same version's second resend answer (its commit) is not sent again.
  SeatUplink.receive(st.uplink, Messages.seatAck(2, true, "base_4_is_not_v2"))
  st.counts.resend = (st.counts.resend or 0) + 1
  out = {}
  TalkLocal.frame(st, gg, send, Gate, gate, puppets)
  eq(#out, 0, "rebuilt once")
  SeatUplink.receive(st.uplink, Messages.seatAck(3))
  eq(st.uplink.v, 3); eq(st.uplink.inflight, nil)
  local lines = {}
  TalkLocal.lines(st, lines)
  eq(lines[1], "talkLocalScreen open=false portrait=none closedAfterInterrupt=0", "no stock dialogue screen left")
  table.remove(lines, 1)
  eq(lines[1]:find("talkLocalView v=3 acked=3 playing=false id=3 name=TestDrop01 npc=500 speaker=4242 state=sent played=true ops=2 commitV=3", 1, true) ~= nil,
    true, lines[1])
  eq(lines[1]:find("effects=NPCRewardDrop:A:sent,IcarusBenefitChoice:menu:refused", 1, true) ~= nil, true, lines[1])
  Gate.uninstall(gate, gg)
end)

test("guest: Client:talk and the D075 sends are whitelisted; talkLocal reaches the runner; hud.blk pauses", function()
  local sent = {}
  local api = { gettime = function() return 50 end }
  local inboxBytes = ""
  api.tcp = function()
    return { settimeout = function() return 1 end, connect = function() return 1 end,
      send = function(_, bytes) sent[#sent + 1] = bytes; return #bytes end, close = function() end,
      receive = function(_, n)
        if #inboxBytes == 0 then return nil, "timeout", "" end
        local take = inboxBytes:sub(1, n); inboxBytes = inboxBytes:sub(#take + 1)
        if #take < n then return nil, "timeout", take end
        return take
      end }
  end
  local view = View.new()
  eq(type(view.talkView), "table"); eq(type(view.talkLocal), "table")
  local client = assert(Connection.connect(api, 27780, "Guest", "127.0.0.1", false, view))
  inboxBytes = frame({ t = "welcome", protocol = 1, playerId = 2, maxPlayers = 2, bin = BinWire.VERSION })
  assert(client:poll())
  eq(view.talk("choose", 2), true, "choose is vote")
  local msg = Codec.decode(sent[#sent]:sub(5))
  eq(msg.t, "talk"); eq(msg.op, "vote"); eq(msg.k, 2)
  eq(client:sendLocal(Messages.talkDone(3, 0, true)), true)
  eq(Codec.decode(sent[#sent]:sub(5)).t, "talkDone"); eq(client.sent.allowed.talkDone, 1)
  inboxBytes = frame(Messages.talkLocal(9, "TestTalk01", 500, "NPC_Test_01", nil, 0))
  assert(client:poll())
  eq(#view.talkLocal.queue, 1, "queued for the runner")
  local own = Own.new()
  local snap = { tick = 5, ents = { { k = "7:1", c = "hero", s = 2, x = 10, y = 20 } }, ack = { 0, 3 },
    hud = { false, { hp = 30, mhp = 30, mp = 0, mmp = 0, blk = { "talk" } } } }
  local action = Own.reconcile(own, snap, 2, 1, false)
  eq(action.kind, "pause"); eq(own.pausedBy, "blocked")
end)

test("v0.1.0 fixes: validAssetPath blocks .., portrait alias loads Hecate, cancel restores records", function()
  eq(Messages.validAssetPath("GUI/Icons/Currency"), true)
  eq(Messages.validAssetPath("GUI\\Icons\\Currency"), true)
  eq(Messages.validAssetPath("GUI/../secret"), false, "plain .. traversal must be rejected")
  eq(Messages.validAssetPath(".."), false)

  local gg, comps = guestScreen()
  local origHist = { marker = "orig-hist" }
  local origSpeech = { marker = "orig-speech" }
  gg.CurrentRun = { LineHistory = origHist, SpeechRecord = origSpeech, CurrentRoom = { SpeechRecord = origSpeech } }
  gg.GameState = { SpeechRecord = origSpeech, TextLinesChoiceRecord = {} }
  local killed = {}
  gg.killTaggedThreads = function(tag) killed[#killed + 1] = tag; gg.waitCo = nil end

  local st = DialogueView.new()
  local dlg = {
    id = 77, name = "HecateChat01", n = 1, sp = "NPC_Hecate_01",
    key = "Hecate_0001", pt = "Portrait_Hec_Default_01", wait = "advance", by = 1,
  }
  DialogueView.update(st, gg, dlg, 1, 10, 10, {})
  eq(comps.package, "Hecate", "abbreviated Portrait_Hec_* loads full Hecate package")
  eq(gg.GameState.SpeechRecord ~= origSpeech, true, "sandboxed table active while suspended")

  -- Cancel while DisplayTextLine coroutine is suspended (simulates killTaggedThreads dropping the thread)
  DialogueView.update(st, gg, nil, 1, 11, 11, {})
  eq(#killed >= 1, true, "killTaggedThreads invoked on cancel")
  eq(gg.CurrentRun.LineHistory, origHist, "LineHistory restored even when coroutine is killed")
  eq(gg.GameState.SpeechRecord, origSpeech, "GameState.SpeechRecord restored even when coroutine is killed")
end)

print(("%d passed, %d failed"):format(passed, failures))
if failures > 0 then os.exit(1) end
