-- Dialogue (D056/D057) on the installed retail narrative: Main.lua's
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
local loading = true
local function auto() return setmetatable({}, { __index = function(t, k) local v = auto(); rawset(t, k, v); return v end, __call = noop }) end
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
local created = {}
local function newId() nextId = nextId + 1; created[nextId] = true; return nextId end
for _, name in ipairs({ "StartedTextLinesPresentation", "FinishedTextLinesPresentation", "OnScreenOpened",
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
    "SetupHeroObject", "LoadPackages", "draw", "UpdateTimers" }) do
  stock[name] = noop
end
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
    local file = path:match("^test/(.*)$")
    modules[path] = assert(loadfile(file and ("tools/testpkg/" .. file) or ("src/" .. path), "t", env))()
  end
  return modules[path]
end
local Session = env.import("protocol/session.lua")
local Messages = env.import("protocol/messages.lua")
local Npc = env.import("test/npc.lua")
local Dialogue = env.import("authority/dialogue.lua")
local Personal = env.import("hack/seat_personal.lua")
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

test("npc queue: the stock eligibility decides; an ineligible line is refused", function()
  local ok, why = game:TestNpcQueue("NPC_Test_01", "TestLocked01")
  eq(ok, nil); eq(why:find("^not eligible") ~= nil, true, why)
  ok, why = game:TestNpcQueue("NPC_Test_01", "Nope")
  eq(ok, nil); eq(why, "npc NPC_Test_01 has no InteractTextLineSets.Nope")
  assert(game:TestNpcQueue("NPC_Test_01", "TestTalk01"))
  eq(npc.NextInteractLines.Name, "TestTalk01")
  local rows, pickups = game:TestNpcList()
  eq(rows[1], "npc name=NPC_Test_01 id=500 next=TestTalk01 distance=1:1000,2:100", "npc list")
  eq(#pickups, 0)
end)

local function session(seat) return Dialogue.session(game.talk, seat) end

test("seat 2 uses the NPC: retail UseNPC/PlayTextLines in seat 2's context, talker 2, records once", function()
  local reply = game:TalkCommand(words("talk use 2"))
  eq(reply:match("^OK talk use seat=2 status=npc NPC_Test_01 started") ~= nil, true, reply)
  eq(session(2).current.talker, 2)
  eq(stock.PlayingTextLines, true)
  -- D068-1 (perseat): a private, non-main-story line is recorded in the talker's
  -- own partition (GameState and the night's CurrentRun copy); the room's is world.
  local P = game:SeatContext().personal
  local function seatValue(seat, root, key) return Personal.value(P, stock, seat, root, key) end
  eq(seatValue(2, "GameState", "TextLinesRecord").TestTalk01, true, "seat 2's record")
  eq(seatValue(2, "CurrentRun", "TextLinesRecord").TestTalk01, true, "seat 2's night record")
  eq(seatValue(1, "GameState", "TextLinesRecord").TestTalk01, nil, "seat 1 has not heard it")
  eq(room.TextLinesRecord.TestTalk01, true, "room record (NarrativeLogic.lua:361)")
  eq(seatValue(2, "GameState", "NPCInteractions").NPC_Test_01, 1)
  eq(stock.uses, 1, "stock RecordUse once")
  eq(stock.CurrentRun.Hero, host, "rest value")
  -- NarrativeLogic.lua:218 marks CurrentRun.Hero untargetable: seat 2's hero (D047-3), not the host.
  eq(guest.UntargetableFlags.PlayTextLines, true); eq(host.UntargetableFlags.PlayTextLines, nil)
  frames(30)
  eq(session(2).line.n, 1); eq(session(2).line.key, "Test_0001"); eq(session(2).line.speaker, "NPC_Test_01")
  eq(stock.HasWaitUntil("NarrativeLineNextInput#2"), true, "the stock line waits under seat 2's event")
  eq(stock.HasWaitUntil("NarrativeLineNextInput"), false)
  eq(engineBlocks, 0, "the engine-wide PlayTextLines input block is not set (it would stop every seat)")
  eq(engineFreezes, 0, "the engine player freeze is not set")
  -- The authority's own AutoAdvanceNarration setting does not move the line
  -- (live run 2): the stock thread runs (cue nil: it would notify at once) and is skipped.
  stock.thread(stock.AutoAdvanceNarration, session(2).screen, npc, nil)
  frames(5)
  eq(session(2).line.n, 1, "still line 1 after the stock auto-advance")
  eq(game.talk.counts.autoSkipped, 1)
  local view = game:TalkView(2)
  eq(#view, 1); eq(Messages.validDialogue(view[1]), true)
  eq(view[1].by, 2); eq(view[1].wait, "advance"); eq(view[1].pt, "Portrait_Test_01")
  eq(game:TalkBlocks(1), false, "D063: seat 1 is not blocked"); eq(game:TalkBlocks(2), true)
  local ok, why = game:Talk(1, "advance", nil, "cli")
  eq(ok, nil); eq(why, "seat 1 has no dialogue line")
  eq(game:Talk(2, "advance", nil, "guest"), "advance")
  frames(30)
  eq(session(2).line.n, 2); eq(session(2).line.key, "Test_0002")
  eq(game:Talk(2, "advance", nil, "guest"), "advance")
  frames(60)
  eq(Dialogue.playing(game.talk, 2), false); eq(stock.PlayingTextLines, false)
  eq(session(2).last.n, 2); eq(session(2).last.talker, 2)
  eq(frozen[1], nil, "no engine freeze; the seat is blocked through SeatInputBlock")
  eq(guest.UntargetableFlags.PlayTextLines, nil, "cleared on seat 2's hero after the waits (its context kept, :301)")
  eq(game:TalkBlocks(2), false)
  -- PlayOnce: the stock check, in seat 2's context, now refuses queueing it
  -- again for seat 2 (D068-1: seat 1 has not heard it and still may).
  local again, reason = game:TestNpcQueue("NPC_Test_01", "TestTalk01", 2)
  eq(again, nil); eq(reason, "not eligible (stock IsTextLineEligible): PlayOnce")
end)

test("D063: seats 1 and 2 talk at once on the retail narrative; each moves only its own line", function()
  assert(game:TestNpcQueue("NPC_Test_02", "OtherTalk01", 1))
  assert(game:TestNpcQueue("NPC_Test_01", "TestChoice01", 2))
  assert(game:SeatUse(2, 500))
  assert(game:SeatUse(1, 501))
  eq(Dialogue.playing(game.talk, 1), true, "seat 1's dialogue started (not queued behind seat 2's)")
  eq(Dialogue.playing(game.talk, 2), true)
  eq(#(stock.QueuedTextLines or {}), 0, "nothing queued")
  frames(30)
  eq(session(1).line.key, "Other_0001"); eq(session(2).line.key, "Test_0003")
  eq(stock.HasWaitUntil("NarrativeLineNextInput#1"), true); eq(stock.HasWaitUntil("NarrativeLineNextInput#2"), true)
  eq(game:Talk(1, "advance", nil, "guest"), "advance")
  frames(60)
  eq(session(1).line.n, 2, "seat 1 on its line 2"); eq(session(2).line.n, 1, "seat 2 untouched")
  eq(game:Talk(1, "advance", nil, "guest"), "advance")
  frames(60)
  eq(Dialogue.playing(game.talk, 1), false); eq(Dialogue.playing(game.talk, 2), true)
  eq(stock.PlayingTextLines, true, "some seat (2) still talks")
  -- Seat 2's choice (not main story): its own, at once.
  eq(game:Talk(2, "advance", nil, "guest"), "advance")
  frames(60)
  local line = session(2).line
  eq(line.wait, "choice"); eq(line.vote, nil, "no vote (D063)")
  eq(stock.HasWaitUntil("NarrativeLineChoiceInput#2"), true, "the stock choice line waits under seat 2's event")
  local ok, why = game:Talk(1, "vote", 1, "guest")
  eq(ok, nil); eq(why, "seat 1 has no choice to make")
  eq(game:Talk(2, "vote", 2, "guest"), "decided")
  frames(30)
  -- D068-1 (perseat): a non-main-story choice is the talker's own record.
  local P = game:SeatContext().personal
  eq(Personal.value(P, stock, 2, "GameState", "TextLinesChoiceRecord").TestChoice01, "Choice_TestAccept", "the talker's option")
  eq(Personal.value(P, stock, 1, "GameState", "TextLinesChoiceRecord").TestChoice01, nil, "not seat 1's")
  eq(session(2).lastLine.reason, "talker choice")
  eq(session(2).line.key, "Mel_0002", "the accept branch line")
  eq(game:Talk(2, "advance", nil, "guest"), "advance")
  frames(60)
  eq(table.concat(effects, ","), "accept", "the branch's function ran once")
  eq(Dialogue.anyPlaying(game.talk), false)
end)

test("main story choice (test mark): votes reach the retail NotifyResultsTable; tie -> the talker's option", function()
  game.talkMainlineTest = { TestChoice02 = true }
  assert(game:TestNpcQueue("NPC_Test_01", "TestChoice02", 2))
  -- D066: a main story dialogue gathers first; seat 1 already stands at the NPC.
  positions[40000] = { X = 950, Y = 0 }
  assert(game:SeatUse(2, 500))
  frames(30)
  eq(game:TalkGatherView(2), nil, "gathered at once")
  eq(session(2).current.shared, true, "shared")
  eq(game:Talk(2, "advance", nil, "guest"), "advance")
  frames(60)
  local line = session(2).line
  eq(line.wait, "choice"); eq(line.vote ~= nil, true, "voted (main story)")
  eq(game:Talk(1, "vote", 1, "guest"), "voted")
  eq(game:Talk(2, "vote", 2, "guest"), "decided")
  frames(30)
  eq(stock.GameState.TextLinesChoiceRecord.TestChoice02, "Choice_TestAccept", "tie: the talker's option")
  eq(session(2).lastLine.reason, "tie talker")
  eq(game:Talk(2, "advance", nil, "guest"), "advance")
  frames(60)
  eq(table.concat(effects, ","), "accept,accept", "the branch's function ran once more")
  game.talkMainlineTest = nil
  positions[40000] = { X = 0, Y = 0 }
end)

test("D066: a main story dialogue waits on the retail scheduler until seat 1 comes near, then plays shared", function()
  game.talkMainlineTest = { TestMain01 = true }
  assert(game:TestNpcQueue("NPC_Test_01", "TestMain01", 2))
  positions[40000] = { X = -2000, Y = 0 } -- seat 1 far from NPC 500
  eq(select(1, game:SeatUse(2, 500)), "npc NPC_Test_01 gathering")
  frames(30)
  eq(stock.GameState.TextLinesRecord.TestMain01, nil, "not played while gathering")
  local gat = game:TalkGatherView(2)
  eq(gat.wait[1], "far"); eq(gat.wait[2], "ok")
  positions[40000] = { X = 950, Y = 0 }
  frames(30)
  eq(game:TalkGatherView(2), nil, "gathered")
  eq(stock.GameState.TextLinesRecord.TestMain01, true, "played")
  eq(session(2).current.shared, true)
  eq(game:TalkBlocks(1), true, "shared: seat 1 blocked too")
  eq(guest.UntargetableFlags.PlayTextLines, true, "still seat 2's context after the gathering waits")
  eq(game:Talk(2, "advance", nil, "guest"), "advance")
  frames(60)
  eq(Dialogue.anyPlaying(game.talk), false)
  game.talkMainlineTest = nil
end)

print(("%d passed, %d failed"):format(passed, failures))
if failures > 0 then os.exit(1) end
