-- Dialogue (D075 routes, D078 display switch, D057 vote, D066 gathering) on
-- the installed retail narrative: Main.lua's
-- scheduler (thread, waitUntil, notifyExistingWaiters, update),
-- NarrativeLogic.lua (PlayTextLines, PlayTextLine, DisplayTextLine with its
-- NarrativeLineNextInput / NarrativeLineChoiceInput waits and
-- NotifyResultsTable), InteractLogic.lua UseNPC and RoomLogic.lua
-- SetNextInteractLines run unchanged; only engine and presentation leaves are
-- fixtures. H2T is the real hack/game.lua with the seat context on (the NPC
-- use runs in seat 2's context) and the test package's npc queue.
--   arg[1] = installed Content/Scripts
local scripts = assert(arg[1], "pass the installed Content/Scripts directory")
local function noop() end
local function auto() return setmetatable({}, { __index = function(t, k) local v = auto(); rawset(t, k, v); return v end, __call = noop }) end
local engineLeaves = { "StartedTextLinesPresentation", "FinishedTextLinesPresentation", "OnScreenOpened",
    "OnScreenCloseStarted", "OnScreenCloseFinished", "FreezePlayerUnit", "UnfreezePlayerUnit", "HideCombatUI",
    "ShowCombatUI", "AddInputBlock", "RemoveInputBlock", "SetPlayerInvulnerable", "SetPlayerVulnerable",
    "SetUnitInvulnerable", "SetUnitVulnerable", "ModifySubtitles", "CheckQuestStatus", "CheckProgressAchievements",
    "AltAspectRatioFramesHide", "AltAspectRatioFramesShow", "RecordMapState", "StopStatusAnimation", "PlayStatusAnimation",
    "SetAnimation", "StopAnimation", "Destroy", "DestroyTextBox", "CreateTextBox", "ModifyTextBox", "NotifyOnControlPressed",
    "NotifyOnInteract", "ToggleCombatControl", "EnableGamepadCursor", "DisableGamepadCursor", "PauseSound",
    "ResumeSound", "StopSound", "PlaySound", "AngleTowardTarget", "SetAlpha", "Teleport", "FlipHorizontal",
    "SetScale", "CreateAnimation", "DebugPrint", "DebugAssert", "RefreshUseButton", "AddInteractBlock",
    "RemoveInteractBlock", "RemoveScreenEdgeIndicator", "SetInteractProperty", "UseableOn", "UseableOff",
    "SecretMusicPlayer", "SetSoundCueValue", "ResumeMusic", "PlayVoiceLines", "CheckAvailableTextLines",
    "SetupHeroObject", "LoadPackages", "draw", "UpdateTimers" }

-- One process's copy of the retail scripts (the authority's, or a guest's).
local function loadStock()
  local loading = true
  local stock = setmetatable({}, { __index = function(t, key)
    if key:match("^On%u") then return noop end -- engine trigger registration
    if _G[key] ~= nil then return _G[key] end
    if loading and key:match("^%u") then local v = auto(); rawset(t, key, v); return v end
  end })
  stock._G, stock.Import = stock, noop
  stock.Color = setmetatable({}, { __index = function() return {} end })
  stock.ToLookup = function(list)
    local lookup = {}
    for _, value in ipairs(list) do lookup[value] = true end
    return lookup
  end
  stock._istool = function() return true end
  stock.GetConfigOptionValue = function() return false end
  for _, script in ipairs({ "UtilityLogic", "EventLogic", "RequirementsLogic", "NarrativeData", "NarrativeLogic",
      "InteractLogic", "RoomLogic", "Main" }) do
    assert(loadfile(scripts .. "/" .. script .. ".lua", "t", stock))()
  end
  loading = false
  -- Engine and presentation leaves (no narrative rule among them).
  local nextId = 7000
  local function newId() nextId = nextId + 1; return nextId end
  for _, name in ipairs(engineLeaves) do stock[name] = noop end
  stock.CreateScreenObstacle = function() return newId() end
  stock.CreateComponentFromData = function() return { Id = newId(), ControlHotkeys = {} } end
  stock.PlaySpeechCue = function() return 0 end
  stock.HasDisplayName = function() return true end
  stock.GetLifeDataValue = function() return false end
  stock.SetThreadWait = function() return false end
  stock.GetLocalizedValue = function(value) return value end
  stock.GetAngleBetween = function() return 0 end
  stock.GetAngle = function() return 0 end
  stock.CanSpecialInteract = function() return false end
  stock.CanReceiveGift = function() return false end
  stock.IsEmpty = stock.IsEmpty or function(t) return next(t) == nil end
  stock.IdExists = function() return true end
  stock.NarrativeInit()
  return stock
end
local stock = loadStock()
local positions = { [40000] = { X = 0, Y = 0 }, [1000002] = { X = 900, Y = 0 }, [500] = { X = 1000, Y = 0 },
  [501] = { X = -100, Y = 0 } }
stock.GetLocation = function(args) local p = positions[args.Id]; return p and { X = p.X, Y = p.Y } or nil end
stock.IdExists = function() return true end
stock.IsUseable = function() return true end -- engine double (Game:UseCandidates)
stock.NarrativeInit()

-- Retail-ready seat heroes (seat_context.lua Ctx.ready; P2 builds them so live).
local function hero(id)
  return { ObjectId = id, Name = "PlayerUnit", UntargetableFlags = {}, Traits = {}, TraitDictionary = {},
    HeroTraitValuesCache = {}, InvulnerableFlags = {}, ImmuneToForceFlags = {}, PhasingFlags = {} }
end
local host, guest = hero(40000), hero(1000002)
local room = { Name = "F_Story01", Encounter = {}, TextLinesRecord = {}, SpeechRecord = {} }
local run = { Hero = host, CurrentRoom = room, TextLinesRecord = {}, HubTextLinesRecord = {}, NPCInteractions = {},
  TextLinesChoiceRecord = {}, SpeechRecord = {}, LineHistory = {}, UseRecord = {} }
stock.CurrentRun = run
stock.GameState = { TextLinesRecord = {}, TextLinesChoiceRecord = {}, NPCInteractions = {}, PlayedRandomTextLines = {},
  LastPlayedRandomLines = {}, SpeechRecord = {}, UseRecord = {} }
stock.SessionMapState = { RequirementChecksThisFrame = 0, ElapsedTimeMultiplierIgnores = {} }
stock.FrameState, stock.ActiveScreens = {}, {}
stock.StatusAnimations = setmetatable({}, { __index = function(_, k) return k end })
stock.EnemyData, stock.LootData, stock.ConsumableData, stock.HeroData = {}, {}, {}, {}
stock.RoomData, stock.HubRoomData = { F_Story01 = { Name = "F_Story01" } }, {}
stock.ScreenCenterX, stock.ScreenCenterY = 960, 540
stock.GlobalVoiceLines = {}
stock.GetGenusName = function(unit) return unit.Name end
stock.Damage = noop -- CombatLogic is not loaded; the seat context install needs the global
stock.CheckCodexUnlock = noop
stock.CheckRoomExitsReady = function() return false end
stock.MapState = { RoomRequiredObjects = {} }
stock.AudioState = { ActiveSpeechIds = {} }
stock.ActiveEnemies = {}
stock.RecordUse = function(id, name) stock.uses = (stock.uses or 0) + 1 end
local effects = {}
-- Which hero the retail dialogue froze (NarrativeLogic.lua:207 FreezePlayerUnit acts on CurrentRun.Hero).
local frozen = {}
-- Engine-wide effects of the stock dialogue (UILogic.lua FreezePlayerUnit, the
-- engine's AddInputBlock): with a player server they must not run (D063).
engineBlocks, engineFreezes = 0, 0
stock.FreezePlayerUnit = function(flag) frozen[#frozen + 1] = stock.CurrentRun.Hero; engineFreezes = engineFreezes + 1 end
stock.AddInputBlock = function(args) if args and args.Name == "PlayTextLines" then engineBlocks = engineBlocks + 1 end end
-- UILogic.lua:599-611: the dialogue screen's OnScreenOpened freezes the engine player under the screen's name
-- (live run 12: seat 1, the stock seat, stood still while seat 2 talked).
stock.OnScreenOpened = function(screen, args) stock.FreezePlayerUnit(screen.Name, screen.FreezePlayerArgs) end
stock.H2TTestDecline = function() effects[#effects + 1] = "decline" end
stock.H2TTestAccept = function() effects[#effects + 1] = "accept" end
-- A stock-shaped NPC (NPC_Neutral: OnUsedFunctionName UseNPC) with a plain
-- conversation and a Nemesis-shaped choice line (NPCData_Nemesis.lua 9032-9080).
local npc = { Name = "NPC_Test_01", ObjectId = 500, OnUsedFunctionName = "UseNPC", Portrait = "Portrait_Test_01",
  InteractTextLineSets = {
    TestTalk01 = { Name = "TestTalk01", PlayOnce = true,
      { Cue = "/VO/Test_0001", Text = "Hello." },
      { Cue = "/VO/Test_0002", Text = "Second." } },
    TestChoice01 = { Name = "TestChoice01",
      { Cue = "/VO/Test_0003", Text = "Got time?" },
      { Text = "Choice_TestPrompt", IgnoreRawText = true, IsNarration = true, IgnoreContinueArrow = true, Choices = {
        { ChoiceText = "Choice_TestDecline",
          { Cue = "/VO/Mel_0001", UsePlayerSource = true, Text = "No.", PostLineFunctionName = "H2TTestDecline" } },
        { ChoiceText = "Choice_TestAccept",
          { Cue = "/VO/Mel_0002", UsePlayerSource = true, Text = "Yes.", PostLineFunctionName = "H2TTestAccept" } },
      } } },
    TestLocked01 = { Name = "TestLocked01", GameStateRequirements = { { PathTrue = { "GameState", "TextLinesRecord", "Never" } } },
      { Cue = "/VO/Test_0009", Text = "Never." } },
  } }
npc.InteractTextLineSets.TestMain01 = { Name = "TestMain01", { Cue = "/VO/Test_0101", Text = "Gather round." } }
-- A line whose function makes a room object (InteractLogic.lua NPCRewardDrop: A, gameplay/talk_effects.lua).
npc.InteractTextLineSets.TestDrop01 = { Name = "TestDrop01",
  { Cue = "/VO/Test_0010", Text = "Take this.", PostLineFunctionName = "NPCRewardDrop", PostLineFunctionArgs = { ResourceDropName = "HealDrop" } } }
npc.InteractTextLineSets.TestChoice02 = stock.DeepCopyTable(npc.InteractTextLineSets.TestChoice01)
npc.InteractTextLineSets.TestChoice02.Name = "TestChoice02"
stock.ActiveEnemies[500] = npc
-- A second NPC next to seat 1's hero (D063: two seats talk at once).
local npc2 = { Name = "NPC_Test_02", ObjectId = 501, OnUsedFunctionName = "UseNPC", Portrait = "Portrait_Test_02",
  InteractTextLineSets = { OtherTalk01 = { Name = "OtherTalk01",
    { Cue = "/VO/Other_0001", Text = "Hi." }, { Cue = "/VO/Other_0002", Text = "Bye." } } } }
stock.ActiveEnemies[501] = npc2

-- The H2T authority: seat 1 = host, seat 2 bound to `guest`, seat context on.
local config = { seatContext = "on", exitVoteSeconds = 30 }
local env = setmetatable({ config = config, rom = { game = stock, log = { warning = error, info = noop }, data = {
  h2t_guest_capacity = true, h2t_guest_actor = function(seat)
    if seat == 2 then return { actor = guest, id = guest.ObjectId, load = 1 } end
  end,
} } }, { __index = _G })
local modules = {}
function env.import(path)
  if not modules[path] then
    local file = path:match("^kit/(.*)$") or path:match("^test/(.*)$")
    modules[path] = assert(loadfile(file and ("kit/" .. file) or ("src/" .. path), "t", env))()
  end
  return modules[path]
end
local Session = env.import("protocol/session.lua")
local Messages = env.import("protocol/messages.lua")
local Npc = env.import("kit/npc.lua")
local Dialogue = env.import("multiplayer/dialogue.lua")
local session = Session.new("serve")
assert(Session.join(session, "Host") == 1)
local Game = env.import("hack/game.lua")
local game = Game.new(session)
for k, f in pairs(Npc.methods) do game[k] = f end
assert(Session.join(session, "Guest2", 2))
stock.SessionState = { MapLoads = 1 }
game.guestInputs = { [2] = { seatId = 2, actor = guest, id = guest.ObjectId, hero = host, room = room, load = 1,
  slot = session.slots[2], session = session } }
function game:ActiveRoom() return room end
assert(game:BoundGuestUnit(2) == guest, "fixture: guest not bound")
local now = 100
game.roomSyncClock = function() return now end
game:Install()
game:RefreshSeatContext()

local failures, passed = 0, 0
local function test(name, fn)
  local ok, err = xpcall(fn, debug.traceback)
  if ok then passed = passed + 1; print("ok   " .. name)
  else failures = failures + 1; print("FAIL " .. name .. "\n" .. tostring(err)) end
end
local function eq(a, b, what) if a ~= b then error(("%s: expected %s, got %s"):format(what, tostring(b), tostring(a)), 2) end end
local function words(line)
  local out = {}
  for w in line:gmatch("%S+") do out[#out + 1] = w end
  return out
end
-- One frame: the retail scheduler, then H2T's step part.
local function frame(dt)
  now = now + (dt or 1 / 60)
  local t = (stock._worldTime or 0) + (dt or 1 / 60)
  stock.update(t, t)
  game:UpdateTalk()
  eq(stock.CurrentRun.Hero, host, "CurrentRun.Hero at rest")
end
local function frames(n, dt) for _ = 1, n do frame(dt) end end

local SeatState = env.import("multiplayer/seat_state.lua")
local Gate = env.import("hack/guest_gate.lua")
local TalkLocal = env.import("client/talk_local.lua")

-- The guest's end of a private dialogue (client/talk_local.lua's messages) into the authority.
local function guestEnds(seat, id, ops)
  local p = game:SeatUplink(seat)
  local base = p.v
  local v = base
  if #ops > 0 then
    v = base + 1
    for _, part in ipairs(SeatState.chunk(ops, { version = v, base = base })) do
      assert(game:SeatUplinkMessage(seat, Messages.seatDelta(part.v, part.base, part.i, part.n, part.ops)))
    end
    assert(game:SeatUplinkMessage(seat, Messages.seatCommit(v, base, SeatState.digest(ops))))
  end
  return game:TalkLocalMessage(seat, Messages.talkDone(id, v, true))
end

local function talkLocalFor(seat)
  local out = {}
  for _, msg in ipairs(game:TakeSeatMessages(seat) or {}) do if msg.t == "talkLocal" then out[#out + 1] = msg end end
  return out
end

test("npc queue: the stock eligibility decides; a seat's queue is that seat's", function()
  local ok, why = game:TestNpcQueue("NPC_Test_01", "TestLocked01")
  eq(ok, nil); eq(why:find("^not eligible") ~= nil, true, why)
  ok, why = game:TestNpcQueue("NPC_Test_01", "Nope")
  eq(ok, nil); eq(why, "npc NPC_Test_01 has no InteractTextLineSets.Nope")
  assert(game:TestNpcQueue("NPC_Test_01", "TestTalk01", 2))
  eq(npc.H2TQueued[2].Name, "TestTalk01"); eq(npc.NextInteractLines, nil, "not the other seats' next line")
  local rows, pickups = game:TestNpcList()
  eq(#pickups, 0)
end)

test("D075 local: seat 2 uses the NPC; retail UseNPC in seat 2's context hands the dialogue to seat 2's guest", function()
  engineBlocks, engineFreezes = 0, 0
  local reply = game:TalkCommand(words("talk use 2"))
  eq(reply:match("^OK talk use seat=2 status=npc NPC_Test_01 local") ~= nil, true, reply)
  eq(stock.GameState.TextLinesRecord.TestTalk01, nil, "the authority did not play it")
  eq(stock.PlayingTextLines, false); eq(engineFreezes, 0, "no dialogue screen, no freeze on the authority")
  eq(stock.uses, 1, "stock RecordUse once")
  eq(guest.UntargetableFlags.PlayTextLines, true, "seat 2's hero as stock 218"); eq(host.UntargetableFlags.PlayTextLines, nil)
  eq(game:TalkBlocks(2), true); eq(game:TalkBlocks(1), false, "seat 1 moves")
  local msgs = talkLocalFor(2)
  eq(#msgs, 1); eq(msgs[1].name, "TestTalk01"); eq(msgs[1].npc, 500); eq(Messages.validTalkLocal(msgs[1]), true)
  eq(talkLocalFor(1)[1], nil)
  frames(30)
  eq(game.talk.open[2] ~= nil, true, "still waiting for the guest")
  eq(guestEnds(2, msgs[1].id, {
    { op = "set", path = { "GameState", "TextLinesRecord", "TestTalk01" }, value = true },
    { op = "set", path = { "GameState", "NPCInteractions", "NPC_Test_01" }, value = 1 } }), "done")
  frames(30)
  eq(game.talk.open[2], nil); eq(guest.UntargetableFlags.PlayTextLines, nil, "cleared (seat 2's context kept over the wait)")
  -- D068-1 (perseat): the private line's records are in the talker's own partition only.
  local Personal = env.import("hack/seat_personal.lua")
  local P = game:SeatContext().personal
  local function seatValue(seat, root, key) return Personal.value(P, stock, seat, root, key) or {} end
  eq(seatValue(2, "GameState", "TextLinesRecord").TestTalk01, true, "seat 2's record, from its guest")
  eq(seatValue(1, "GameState", "TextLinesRecord").TestTalk01, nil, "seat 1 has not heard it")
  eq(seatValue(2, "GameState", "NPCInteractions").NPC_Test_01, 1)
  local row
  for _, l in ipairs(game:TalkLines()) do if l:find("^talkRecord ") then row = l end end
  eq(row:match("text=%S+"), "text=1:none,2:true", row)
  eq(stock.CurrentRun.Hero, host, "rest value")
  -- PlayOnce in seat 2's context: the stock check refuses queueing it again for seat 2, not for seat 1.
  local again, reason = game:TestNpcQueue("NPC_Test_01", "TestTalk01", 2)
  eq(again, nil); eq(reason, "not eligible (stock IsTextLineEligible): PlayOnce")
  assert(game:TestNpcQueue("NPC_Test_01", "TestTalk01", 1), "seat 1 may still hear it")
  npc.H2TQueued[1] = nil
end)

test("D075 guest: the retail narrative plays the private dialogue on a guest behind the gate; records go up as a delta", function()
  local gs = loadStock()
  gs.GetLocation = stock.GetLocation
  gs.CurrentRun = { Hero = hero(7), CurrentRoom = { Name = "F_Story01", TextLinesRecord = {}, SpeechRecord = {} },
    TextLinesRecord = {}, HubTextLinesRecord = {}, NPCInteractions = {}, TextLinesChoiceRecord = {}, SpeechRecord = {},
    LineHistory = {}, UseRecord = {} }
  gs.GameState = { TextLinesRecord = {}, TextLinesChoiceRecord = {}, NPCInteractions = {}, PlayedRandomTextLines = {},
    LastPlayedRandomLines = {}, SpeechRecord = {}, UseRecord = {} }
  gs.SessionMapState = { RequirementChecksThisFrame = 0, ElapsedTimeMultiplierIgnores = {} }
  gs.FrameState, gs.ActiveScreens, gs.ActiveEnemies = {}, {}, {}
  gs.StatusAnimations = setmetatable({}, { __index = function(_, k) return k end })
  gs.EnemyData = { NPC_Test_01 = stock.DeepCopyTable(npc) }
  gs.EnemyData.NPC_Test_01.ObjectId = nil
  gs.LootData, gs.ConsumableData, gs.HeroData = {}, {}, {}
  gs.RoomData, gs.HubRoomData = { F_Story01 = { Name = "F_Story01" } }, {}
  gs.ScreenCenterX, gs.ScreenCenterY = 960, 540
  gs.GlobalVoiceLines, gs.MapState, gs.AudioState = {}, { RoomRequiredObjects = {} }, { ActiveSpeechIds = {} }
  gs.NPCRewardDrop = function() error("an A function never runs on a guest") end
  local gate = Gate.new()
  Gate.install(gate, gs, "test")
  local st = TalkLocal.new()
  local out = {}
  local function send(msg) out[#out + 1] = msg; return true end
  local puppets = { byKey = { k = { authorityId = 500, id = 6100 } } }
  -- The set's requirement holds on the authority (it chose the line), not in this window's own state (live run 20).
  gs.EnemyData.NPC_Test_01.InteractTextLineSets.TestDrop01.GameStateRequirements =
    { { PathTrue = { "GameState", "TextLinesRecord", "OnlyOnTheAuthority" } } }
  TalkLocal.receive(st, Messages.talkLocal(11, "TestDrop01", 500, "NPC_Test_01", nil, 0))
  TalkLocal.frame(st, gs, send, Gate, gate, puppets)
  eq(gate.talkAllowed and gate.talkAllowed.PlayTextLines, 1, "the gate let the dialogue task through")
  local t = 0
  local function tick(n) for _ = 1, n do t = t + 1 / 60; gs.update(t, t) end end
  tick(30)
  eq(gs.HasWaitUntil("NarrativeLineNextInput"), true, "the retail line waits for this window's player")
  -- The CLI's advance on this guest (Client:talk -> TalkLocal.input), as the stock Continue control.
  env.rom.game = gs
  local okInput, whyInput = TalkLocal.input(st, "vote", 1)
  eq(okInput, nil); eq(whyInput, "the line is not waiting for a choice")
  eq(TalkLocal.input(st, "advance"), true)
  env.rom.game = stock
  tick(60)
  TalkLocal.frame(st, gs, send, Gate, gate, puppets)
  local kinds = {}
  for _, msg in ipairs(out) do kinds[#kinds + 1] = msg.t end
  eq(table.concat(kinds, ","), "talkEffect,seatDelta,seatCommit,talkDone")
  eq(out[1].fn, "NPCRewardDrop"); eq(out[1].occ, 1)
  local paths = {}
  for _, op in ipairs(out[2].ops) do paths[#paths + 1] = table.concat(op.path, ".") end
  table.sort(paths)
  eq(table.concat(paths, ","):find("GameState.TextLinesRecord.TestDrop01", 1, true) ~= nil, true, table.concat(paths, ","))
  eq(table.concat(paths, ","):find("CurrentRun.TextLinesRecord.TestDrop01", 1, true) ~= nil, true)
  for _, op in ipairs(out[2].ops) do
    eq(SeatState.classify(op.path[1] .. "." .. op.path[2], op.path[3]), "personal", table.concat(op.path, "."))
  end
  eq(out[4].played, true); eq(gate.talkTask, nil)
  Gate.uninstall(gate, gs)
end)

test("D078 shared: a room event dialogue runs on the retail narrative as data; the initiator chooses; records", function()
  local boxes = 0
  stock.CreateTextBox = function() boxes = boxes + 1 end
  stock.thread(stock.PlayTextLines, npc, npc.InteractTextLineSets.TestChoice01)
  frames(30)
  eq(Dialogue.playing(game.talk), true); eq(boxes, 0, "no line drawn on the authority (switch off)")
  eq(game.talk.counts.displaySkipped >= 1, true, "the dialogue screen open skipped")
  local line = game.talk.shared.line
  eq(line.key, "Test_0003"); eq(game.talk.shared.current.by, 1, "a room event: the representative seat")
  eq(game:TalkBlocks(1), true); eq(game:TalkBlocks(2), true)
  eq(game:Talk(1, "advance", nil, "guest"), "advance")
  frames(30)
  eq(game.talk.shared.line.wait, "choice"); eq(game.talk.shared.line.vote, nil, "not main story")
  local ok, why = game:Talk(2, "vote", 1, "guest")
  eq(ok, nil); eq(why, "seat 2 has no choice to make")
  eq(game:Talk(1, "vote", 2, "guest"), "decided")
  frames(30)
  eq(stock.GameState.TextLinesChoiceRecord.TestChoice01, "Choice_TestAccept"); eq(run.TextLinesChoiceRecord.TestChoice01, "Choice_TestAccept")
  eq(game.talk.shared.line.key, "Mel_0002", "the branch")
  eq(game:Talk(1, "advance", nil, "guest"), "advance")
  frames(60)
  eq(Dialogue.playing(game.talk), false); eq(table.concat(effects, ","), "accept")
  eq(stock.GameState.TextLinesRecord.TestChoice01, true)
end)

test("D078 switch: the retail DisplayTextLine on the authority (debug) writes the same state", function()
  local function play(present)
    config.authorityPresentation = present
    stock.GameState.TextLinesChoiceRecord.TestChoice02 = nil
    stock.GameState.TextLinesRecord.TestChoice02 = nil
    effects = {}
    local screens = 0
    stock.CreateTextBox = function() screens = screens + 1 end
    stock.thread(stock.PlayTextLines, npc, npc.InteractTextLineSets.TestChoice02)
    frames(30)
    assert(game:Talk(1, "advance", nil, "guest"))
    frames(60)
    assert(game:Talk(1, "vote", 1, "guest"))
    frames(60)
    assert(game:Talk(1, "advance", nil, "guest"))
    frames(60)
    eq(Dialogue.playing(game.talk), false, "ended")
    return ("%s %s %s"):format(tostring(stock.GameState.TextLinesChoiceRecord.TestChoice02),
      tostring(stock.GameState.TextLinesRecord.TestChoice02), table.concat(effects, ",")), screens
  end
  local off, offScreens = play(false)
  local on, onScreens = play(true)
  config.authorityPresentation = false
  eq(off, "Choice_TestDecline true decline")
  eq(on, off, "the same world state either way")
  eq(offScreens, 0); eq(onScreens > 0, true, "the stock DisplayTextLine drew only with the switch on")
end)

test("D066 + D057: a main story dialogue gathers (talking via a local call, far), plays shared; tie -> initiator", function()
  game.talkMainlineTest = { TestChoice01 = true, TestMain01 = true }
  -- A hot reload imports a fresh multiplayer/seat_state.lua with no main story source while the
  -- seat context lives on: the marks must count again (live run 27).
  local SeatState = env.import("multiplayer/seat_state.lua")
  SeatState.setMainlineMarks(nil); SeatState.h2tMainlineGame = nil
  game:SeatContext()
  eq(SeatState.classify("GameState.TextLinesChoiceRecord", "TestChoice01"), "world", "a marked choice is world again")
  stock.GameState.TextLinesRecord.TestChoice01 = nil
  run.TextLinesRecord.TestChoice01 = nil
  room.TextLinesRecord.TestChoice01 = nil
  effects = {}
  assert(game:TestNpcQueue("NPC_Test_02", "OtherTalk01", 1))
  assert(game:SeatUse(1, 501)) -- seat 1 talks privately (its guest)
  local m1 = talkLocalFor(1)[1]
  assert(game:TestNpcQueue("NPC_Test_01", "TestChoice01", 2))
  positions[40000] = { X = -2000, Y = 0 }
  eq(select(1, game:SeatUse(2, 500)), "npc NPC_Test_01 gathering")
  frames(30)
  eq(game:TalkGatherView(2).wait[1], "talking")
  assert(guestEnds(1, m1.id, { { op = "set", path = { "GameState", "TextLinesRecord", "OtherTalk01" }, value = true } }))
  frames(30)
  eq(game:TalkGatherView(2).wait[1], "far")
  positions[40000] = { X = 950, Y = 0 }
  frames(30)
  eq(game:TalkGatherView(2), nil, "gathered")
  eq(game.talk.shared.current.by, 2); eq(game.talk.shared.current.mainline, true)
  eq(game:Talk(2, "advance", nil, "guest"), "advance")
  frames(60)
  eq(game.talk.shared.line.vote ~= nil, true, "main story: voted")
  eq(game:Talk(1, "vote", 1, "guest"), "voted")
  eq(game:Talk(2, "vote", 2, "guest"), "decided")
  frames(30)
  eq(stock.GameState.TextLinesChoiceRecord.TestChoice01, "Choice_TestAccept"); eq(game.talk.shared.lastLine.reason, "tie talker")
  eq(game:Talk(2, "advance", nil, "guest"), "advance")
  frames(60)
  eq(Dialogue.playing(game.talk), false); eq(table.concat(effects, ","), "accept")
  -- A main story choice record is world (perseat's split, the test mark counts): every seat reads the decided option.
  local row
  for _, l in ipairs(game:TalkLines()) do if l:find("^talkRecord id=%d+ seat=2 kind=shared name=TestChoice01 ") then row = l end end
  eq(row and row:match("choice=%S+"), "choice=world:Choice_TestAccept", row)
  game.talkMainlineTest = nil
  positions[40000] = { X = 0, Y = 0 }
end)

test("mainline boss outro (no actionSeat, heroes far away): plays shared immediately without gathering", function()
  local boss = { ObjectId = 777, Name = "Hecate" }
  positions[777] = { X = 5000, Y = 5000 }
  positions[40000] = { X = 0, Y = 0 }
  positions[1000002] = { X = 0, Y = 0 }
  local outro = { Name = "HecateBossOutro01", { Cue = "/VO/Hecate_0001", Text = "Enough." } }
  stock.GameState.TextLinesRecord.HecateBossOutro01 = nil
  stock.thread(stock.PlayTextLines, boss, outro)
  frames(20)
  eq(game:TalkGatherView(1), nil, "boss outro does not gather")
  eq(Dialogue.playing(game.talk), true, "boss outro playing immediately")
  eq(game.talk.shared.current.name, "HecateBossOutro01")
  eq(game.talk.shared.current.mainline, true)
  eq(game:Talk(1, "advance", nil, "guest"), "advance")
  frames(40)
  eq(Dialogue.playing(game.talk), false, "boss outro ended")
  eq(stock.GameState.TextLinesRecord.HecateBossOutro01, true)
end)

test("B15: TalkGather sleeps on waitUntil(H2TTalkGather) and wakes via notifyExistingWaiters on gather ready and cancel", function()
  local gatherWaitUntils, gatherNotifies, gatherPollWaits = 0, 0, 0
  local origWaitUntil, origNotify, origWait = stock.waitUntil, stock.notifyExistingWaiters, stock.wait
  stock.waitUntil = function(ev, tag)
    if ev == "H2TTalkGather" then gatherWaitUntils = gatherWaitUntils + 1 end
    return origWaitUntil(ev, tag)
  end
  stock.notifyExistingWaiters = function(ev, ...)
    if ev == "H2TTalkGather" then gatherNotifies = gatherNotifies + 1 end
    return origNotify(ev, ...)
  end
  stock.wait = function(dur, tag)
    if game.talk and game.talk.gather and not game.talk.gather.result and dur == 0.1 and tag == nil then
      gatherPollWaits = gatherPollWaits + 1
    end
    return origWait(dur, tag)
  end

  game.talkMainlineTest = { TestChoice01 = true }
  stock.GameState.TextLinesRecord.TestChoice01 = nil
  run.TextLinesRecord.TestChoice01 = nil
  room.TextLinesRecord.TestChoice01 = nil
  positions[40000] = { X = -2000, Y = 0 }
  positions[1000002] = { X = 950, Y = 0 }
  assert(game:TestNpcQueue("NPC_Test_01", "TestChoice01", 2))
  eq(select(1, game:SeatUse(2, 500)), "npc NPC_Test_01 gathering")
  frames(20)
  eq(gatherWaitUntils, 1, "single waitUntil registration during gather")
  eq(gatherPollWaits, 0, "zero 0.1s busy-poll waits during gather")
  eq(gatherNotifies, 0, "not notified before cancel")
  -- Cancel wakes immediately via notifyExistingWaiters.
  eq(game:Talk(2, "cancel", nil, "guest"), "cancelled")
  eq(gatherNotifies, 1, "cancel fired notifyExistingWaiters(H2TTalkGather)")
  eq(game:TalkGatherView(2), nil, "gather ended immediately on cancel")
  frames(10)

  -- Gather -> move in reach -> UpdateTalk wakes immediately via notifyExistingWaiters.
  assert(game:TestNpcQueue("NPC_Test_01", "TestChoice01", 2))
  eq(select(1, game:SeatUse(2, 500)), "npc NPC_Test_01 gathering")
  frames(10)
  eq(gatherWaitUntils, 2, "second gather uses waitUntil")
  eq(gatherPollWaits, 0, "still zero busy-poll waits")
  positions[40000] = { X = 950, Y = 0 }
  game:UpdateTalk()
  eq(gatherNotifies, 2, "ready fired notifyExistingWaiters(H2TTalkGather)")
  eq(game:TalkGatherView(2), nil, "gather cleared immediately on ready")
  eq(Dialogue.playing(game.talk), true, "dialogue started on wakeup")
  -- Finish dialogue cleanly.
  frames(30)
  eq(game:Talk(2, "advance", nil, "guest"), "advance")
  frames(60)
  eq(game:Talk(1, "vote", 1, "guest"), "voted")
  eq(game:Talk(2, "vote", 1, "guest"), "decided")
  frames(30)
  eq(game:Talk(2, "advance", nil, "guest"), "advance")
  frames(60)
  eq(Dialogue.playing(game.talk), false)

  game.talkMainlineTest = nil
  positions[40000] = { X = 0, Y = 0 }
  stock.waitUntil, stock.notifyExistingWaiters, stock.wait = origWaitUntil, origNotify, origWait
end)

print(("%d passed, %d failed"):format(passed, failures))
if failures > 0 then os.exit(1) end
