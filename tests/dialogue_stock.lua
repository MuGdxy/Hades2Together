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
local positions = { [40000] = { X = 0, Y = 0 }, [1000002] = { X = 900, Y = 0 }, [500] = { X = 1000, Y = 0 } }
stock.GetLocation = function(args) local p = positions[args.Id]; return p and { X = p.X, Y = p.Y } or nil end
stock.IdExists = function() return true end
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
stock.FreezePlayerUnit = function() frozen[#frozen + 1] = stock.CurrentRun.Hero end
local unfrozen = {}
stock.UnfreezePlayerUnit = function() unfrozen[#unfrozen + 1] = stock.CurrentRun.Hero end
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
stock.ActiveEnemies[500] = npc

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
local session = Session.new("serve+play")
assert(Session.join(session, "Host") == 1)
local Game = env.import("hack/game.lua")
local game = Game.new(session, 1)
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

test("seat 2 uses the NPC: retail UseNPC/PlayTextLines in seat 2's context, initiator 2, records once", function()
  local seenHero
  local play = stock.PlayTextLines
  local reply = game:TalkCommand(words("talk use 2"))
  eq(reply:match("^OK talk use seat=2 status=npc NPC_Test_01 started") ~= nil, true, reply)
  eq(game.talk.current.initiator, 2)
  eq(stock.PlayingTextLines, true)
  eq(stock.GameState.TextLinesRecord.TestTalk01, true); eq(run.TextLinesRecord.TestTalk01, true)
  eq(room.TextLinesRecord.TestTalk01, true, "room record (NarrativeLogic.lua:361)")
  eq(stock.GameState.NPCInteractions.NPC_Test_01, 1)
  eq(stock.uses, 1, "stock RecordUse once")
  eq(frozen[1], guest, "the dialogue's hero is seat 2's (D047-3: the initiator is the protagonist)")
  eq(stock.CurrentRun.Hero, host, "rest value")
  frames(30)
  eq(game.talk.line.n, 1); eq(game.talk.line.key, "Test_0001"); eq(game.talk.line.speaker, "NPC_Test_01")
  eq(stock.HasWaitUntil("NarrativeLineNextInput"), true, "the stock line waits for input")
  -- The authority's own AutoAdvanceNarration setting does not move the line
  -- (live run 2): the stock thread runs (cue nil: it would notify at once) and is skipped.
  stock.thread(stock.AutoAdvanceNarration, {}, npc, nil)
  frames(5)
  eq(game.talk.line.n, 1, "still line 1 after the stock auto-advance")
  eq(game.talk.counts.autoSkipped, 1)
  local view = game:TalkView(2)
  eq(Messages.validDialogue(view), true)
  eq(view.by, 2); eq(view.wait, "advance"); eq(view.pt, "Portrait_Test_01")
  eq(game:TalkBlocks(1), true)
  -- Seat 1 cannot advance; seat 2 can.
  local ok, why = game:Talk(1, "advance", nil, "cli")
  eq(ok, nil); eq(why, "only the initiator (seat 2) advances")
  eq(game:Talk(2, "advance", nil, "guest"), "advance")
  frames(30)
  eq(game.talk.line.n, 2); eq(game.talk.line.key, "Test_0002")
  eq(game:Talk(2, "advance", nil, "guest"), "advance")
  frames(60)
  eq(game.talk.phase, "idle"); eq(stock.PlayingTextLines, false)
  eq(game.talk.last.n, 2); eq(game.talk.last.initiator, 2)
  eq(unfrozen[1], guest, "the dialogue keeps seat 2's context across its waits")
  eq(game:TalkBlocks(1), false)
  local played = 0
  for k in pairs(stock.GameState.TextLinesRecord) do if k == "TestTalk01" then played = played + 1 end end
  eq(played, 1)
  -- PlayOnce: the stock check now refuses queueing it again.
  local again, reason = game:TestNpcQueue("NPC_Test_01", "TestTalk01")
  eq(again, nil); eq(reason, "not eligible (stock IsTextLineEligible): PlayOnce")
end)

test("choice line: votes reach the retail NotifyResultsTable; the branch and its record happen once", function()
  assert(game:TestNpcQueue("NPC_Test_01", "TestChoice01"))
  assert(game:SeatUse(2, 500))
  frames(30)
  eq(game:Talk(2, "advance", nil, "guest"), "advance")
  frames(60)
  local line = game.talk.line
  eq(line.wait, "choice"); eq(line.n, 2); eq(line.narration, true)
  eq(table.concat(line.choices, ","), "Choice_TestDecline,Choice_TestAccept")
  eq(stock.HasWaitUntil("NarrativeLineChoiceInput"), true, "the stock choice line waits")
  eq(game:Talk(1, "vote", 1, "guest"), "voted")
  eq(game:Talk(2, "vote", 2, "guest"), "decided")
  eq(game.talk.counts.deliveredChoice, 1)
  frames(30)
  eq(stock.GameState.TextLinesChoiceRecord.TestChoice01, "Choice_TestAccept", "tie: the initiator's option")
  eq(run.TextLinesChoiceRecord.TestChoice01, "Choice_TestAccept")
  eq(game.talk.lastLine.vote.result, 2); eq(game.talk.lastLine.vote.reason, "tie initiator")
  eq(game.talk.line.key, "Mel_0002", "the accept branch line")
  eq(game:Talk(2, "advance", nil, "guest"), "advance")
  frames(60)
  eq(table.concat(effects, ","), "accept", "the branch's function ran once")
  eq(game.talk.phase, "idle")
end)

print(("%d passed, %d failed"):format(passed, failures))
if failures > 0 then os.exit(1) end
