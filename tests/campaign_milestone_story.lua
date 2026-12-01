-- texlua tests/campaign_milestone_story.lua <retail scripts> <milestone|all>
local directory, selected = assert(arg[1], "retail script directory required"), arg[2] or "all"
local sources = {}

local function source(file)
  if not sources[file] then
    local stream = assert(io.open(directory .. "/" .. file .. ".lua", "rb"))
    sources[file] = stream:read("*a"):gsub("\r\n", "\n")
    stream:close()
  end
  return sources[file]
end

local function run(code, label, env)
  return assert(load(code, label, "t", env))()
end

local function install(env, file, names)
  for _, name in ipairs(names) do
    local code = assert(source(file):match("(\nfunction " .. name .. "%b().-\nend)\n"), file .. "." .. name)
    run(code, file .. "." .. name, env)
  end
end

local function data(env, file, key, text)
  local content = text or source(file)
  local literal = assert(content:match(key .. "%s*=%s*(%b{})"), file .. "." .. key)
  return run("return " .. literal, file .. "." .. key, env)
end

local function copy(tbl)
  if type(tbl) ~= "table" then return tbl end
  local result = {}
  for key, value in pairs(tbl) do result[key] = copy(value) end
  return result
end

local function noop() end

local function replace(env, names)
  for _, name in ipairs(names) do env[name] = noop end
end

local function fixture(room)
  local env = setmetatable({
    GameState = { Resources = {}, LifetimeResourcesGained = {}, UseRecord = {}, TextLinesRecord = {},
      WorldUpgrades = {}, WorldUpgradesAdded = {}, WorldUpgradesViewed = {}, WorldUpgradesRevealed = {} },
    CurrentRun = { CurrentRoom = room, Hero = { ObjectId = 40000 }, ResourcesGained = {},
      UseRecord = {}, BiomeUseRecord = {}, TextLinesRecord = {} },
    MapState = { ActiveObstacles = {}, RoomRequiredObjects = {} },
    SessionMapState = { RequirementChecksThisFrame = 0, WrappingMoveSpeed = {} },
    AudioState = {}, Color = {}, RoomData = {}, ActiveEnemies = {}, GlobalVoiceLines = {},
    StatusAnimations = {}, TextLinesCache = {}, ScreenAnchors = {}, RequiredKillEnemies = {},
    RoomThreadName = "fixture-room", RoomDataName = room.Name,
    IsEmpty = function(tbl) return tbl == nil or next(tbl) == nil end,
    DeepCopyTable = copy, ShallowCopyTable = copy,
    DebugAssert = function(args) assert(args.Condition, args.Text) end,
    wait = noop, waitUnmodified = noop,
    round = function(n) return math.floor(n + 0.5) end,
    thread = function(fn, ...) if fn then fn(...) end end,
  }, { __index = _G })
  env._G = env
  room.UseRecord, room.TextLinesRecord = {}, {}
  install(env, "RequirementsLogic", {"IsGameStateEligible"})
  install(env, "EventLogic", {"RunEventsGeneric", "CallFunctionName"})
  return env
end

local function checks(id, scope, lines, verified)
  for _, line in ipairs(lines) do print(line) end
  print("milestoneEvidence=" .. id .. " source=installed-script scope=" .. scope
    .. " outcome=" .. (verified == false and "prepared" or "verified"))
end

local function surfaceCurse()
  local room = { Name = "N_Hub" }
  local env = fixture(room)
  local title = "MorosGrantsSurfacePenaltyCure01"
  local upgrade = "WorldUpgradeSurfacePenaltyCure"
  local presentation = source("RoomPresentation")
  assert(presentation:find("DoomAppearancePresentation( SessionMapState.PrevRequiredKillEnemies )", 1, true))
  local sets = data(env, "NPCData_Moros", "DeathPresentationTextLineSets")
  local moros = { Name = "NPC_Moros_01", DeathPresentationTextLineSets = sets }
  env.EnemyData = { NPC_Moros_01 = moros }
  local morosNarrative = assert(source("NarrativeData"):match("\n\tNPC_Moros_01%s*=%s*(%b{})"))
  env.NarrativeData = { NPC_Moros_01 = {
    DeathPresentationTextLinePriorities = data(env, "NarrativeData", "DeathPresentationTextLinePriorities", morosNarrative),
  } }
  env.ScreenData = { Dialog = { Name = "Dialog" }, GhostAdmin = { ItemCategories = {{}} }, Shrine = { BountyOrder = {} } }
  env.NamedRequirementsData = data(env, "RequirementsData", "NamedRequirementsData")
  local recipe = data(env, "WorldUpgradeData", upgrade)
  install(env, "RequirementsLogic", {"RequireRunsSinceTextLines"})
  install(env, "RunData", {"ProcessTextLines"})
  install(env, "RoomPresentation", {"DoomAppearancePresentation", "HideDoomContextArtPresentation"})
  install(env, "NarrativeLogic", {"GetRandomEligibleTextLines", "CheckPartnerConversationData", "IsTextLineEligible",
    "PlayTextLines", "PlayTextLine", "PlayEndVoiceLines"})
  install(env, "UtilityLogic", {"OverwriteTableKeys", "Contains"})
  install(env, "UIPresentation", {"DisplayInfoToast"})
  env.ProcessTextLines(moros, sets)
  assert(sets[title] and sets[title].PlayOnce)

  local hero = env.CurrentRun.Hero
  hero.Health, hero.IsDead, hero.TraitDictionary, hero.UntargetableFlags = 0, true, {}, {}
  env.CurrentRun.WorldUpgradesAdded, env.CurrentRun.NPCInteractions = {}, {}
  env.GameState.NPCInteractions, env.GameState.PlayedRandomTextLines, env.GameState.RunHistory = {}, {}, {}
  env.SessionMapState.HandlingDeath = true
  env.GameState.TextLinesRecord.MorosSecondAppearance = true
  env.ScreenCenterX, env._worldTime = 1920, 0
  replace(env, {"HideGameplayTimers", "SetAudioEffectState", "LoadPackages", "SetAlpha", "AltAspectRatioFramesShow",
    "AltAspectRatioFramesHide", "SecretMusicPlayer", "DoomContextArtPresentation", "PlayVoiceLines", "AddToGroup",
    "RemoveInputBlock", "AddInputBlock", "RemoveFromGroup", "FadeOut", "StopSound", "PanCamera", "PlaySound",
    "GetConfigOptionValue", "HideCombatUI", "ShowCombatUI", "FreezePlayerUnit", "UnfreezePlayerUnit",
    "SetPlayerInvulnerable", "SetPlayerVulnerable", "GetLifeDataValue", "SetUnitInvulnerable", "SetUnitVulnerable",
    "SetThreadWait", "RecordMapState", "StartedTextLinesPresentation", "FinishedTextLinesPresentation",
    "ModifySubtitles", "OnScreenOpened", "OnScreenCloseStarted", "OnScreenCloseFinished", "DebugPrint",
    "Destroy", "SetColor", "SetAnimation", "StopStatusAnimation", "ModifyTextBox"})
  env.GetRandomKey = function(eligible) assert(next(eligible) == nil) end
  local spawns, lines, toast = 0, 0, {}
  env.SpawnUnit = function(args)
    assert(args.Name == moros.Name and args.DestinationId == hero.ObjectId)
    spawns = spawns + 1
    return 600001
  end
  env.SetupUnit = function(npc, current, args)
    assert(npc.Name == moros.Name and current == env.CurrentRun and args.IgnoreAI)
    env.ActiveEnemies[npc.ObjectId] = npc
  end
  env.DisplayTextLine = function(screen, npc, line)
    assert(screen.Name == "Dialog" and screen.ClipboardText == title and screen.SkipQuestStatusCheck)
    assert(screen.Source == npc and env.ActiveEnemies[npc.ObjectId] == npc)
    lines = lines + 1
    assert(line.Cue == sets[title][lines].Cue)
    return true
  end
  env.CreateScreenObstacle = function() return 600002 end
  env.CreateTextBox = function(args) toast[#toast + 1] = args.Text end

  assert(not env.IsGameStateEligible(moros, recipe.GameStateRequirements))
  env.DoomAppearancePresentation()
  assert(spawns == 0 and lines == 0 and #toast == 0 and not env.GameState.TextLinesRecord[title])
  assert(next(env.CurrentRun.TextLinesRecord) == nil and next(room.TextLinesRecord) == nil)
  hero.TraitDictionary.SurfacePenalty = { { Name = "SurfacePenalty" } }
  env.DoomAppearancePresentation()
  assert(spawns == 1 and lines == #sets[title] and lines > 0)
  assert(env.GameState.TextLinesRecord[title] and env.CurrentRun.TextLinesRecord[title] and room.TextLinesRecord[title])
  assert(toast[1] == "WorldUpgradeAdded" and toast[2] == "SurfacePenaltyCure_Subtitle")
  assert(env.IsGameStateEligible(moros, recipe.GameStateRequirements))
  for _, ledger in ipairs({env.GameState.WorldUpgrades, env.GameState.WorldUpgradesAdded,
    env.GameState.WorldUpgradesViewed, env.GameState.WorldUpgradesRevealed, env.CurrentRun.WorldUpgradesAdded}) do
    assert(not ledger[upgrade])
  end
  assert(hero.TraitDictionary.SurfacePenalty[1].Name == "SurfacePenalty")
  env.DoomAppearancePresentation()
  assert(spawns == 1 and lines == #sets[title])
  checks("surface_curse_witnessed", title, {
    "without SurfacePenalty: Moros spawns=0 dialogue lines=0 profile/run/room records=0",
    ("%s selected by stock DoomAppearancePresentation; lines=%d profile/run/room=true replay spawns=0"):format(title, lines),
    "SurfacePenaltyCure_Subtitle emitted; recipe prerequisite=true upgrade granted=false SurfacePenalty retained=true",
    "fixture starts at the death presentation with prior Moros progress; unit spawning, screen rendering, input, audio and waits are substituted",
  })
end

local function spear()
  local env = fixture({ Name = "I_PostBoss01" })
  local weapon = data(env, "RoomDataI", "%[800279%]")
  assert(weapon.Name == "HadesSpear01" and weapon.OnUsedFunctionName == "UseHadesSpearPresentation")
  install(env, "InteractLogic", {"RecordUse"})
  install(env, "PresentationBiomeI", {"DreamBedPresentation", "MirrorOnPresentation", "UseHadesSpearPresentation"})
  install(env, "EventPresentation", {"ResourceGiftedPresentation"})
  install(env, "ResourceLogic", {"AddResource"})
  env.ResourceData = { HadesSpearPoints = data(env, "ResourceData", "HadesSpearPoints") }
  replace(env, {"SetAlpha", "SetAnimation", "Stop", "Halt", "AddInputBlock", "RemoveInputBlock",
    "AngleTowardTarget", "PlayVoiceLines", "CreateAnimation", "PlaySound", "CheckObjectiveSet", "ResourceGainPresentation"})
  env.GetIds = function() return {} end
  local id, usable = 800279, false
  local observedUse
  env.OnUsed = function(args) observedUse = args[1] end
  run(assert(source("InteractLogic"):match("(OnUsed%s*%b{})")), "installed OnUsed registration", env)
  env.UseableOn = function(args)
    if env.MapState.ActiveObstacles[args.Id] == weapon then usable = true end
  end
  env.UseableOff = function(args) assert(args.Id == id); usable = false end
  assert(not env.IsGameStateEligible(weapon, weapon.SetupGameStateRequirements))
  env.MirrorOnPresentation()
  assert(not usable and not env.GameState.Resources.HadesSpearPoints)
  env.GameState.TextLinesRecord.ZagreusPastMeeting04_3 = true
  assert(env.IsGameStateEligible(weapon, weapon.SetupGameStateRequirements))
  weapon.ObjectId = id
  env.MapState.ActiveObstacles[id] = weapon
  local bed = data(env, "RoomDataI", "%[310036%]")
  bed.ObjectId = 310036
  env.MapState.ActiveObstacles[bed.ObjectId] = bed
  assert(bed.Name == "DreamBed01" and bed.OnUsedFunctionName == "DreamBedPresentation")
  env.GameData = { NightmareSequenceData = { SwapSounds = {} } }
  replace(env, {"HideUseButton", "StopAnimation", "DoRumble", "AdjustColorGrading", "FullScreenFadeOutAnimation",
    "SetAudioEffectState", "SwapSound", "SetPlayerDarkside", "NightmareScreenEffects", "Destroy",
    "AdjustFullscreenBloom", "FullScreenFadeInAnimation"})
  env.UseableOff = function(args) assert(args.Id == bed.ObjectId or args.Id == id); if args.Id == id then usable = false end end
  observedUse({ TriggeredByTable = bed, UserTable = env.CurrentRun.Hero, triggeredById = bed.ObjectId })
  assert(usable and env.CurrentRun.UseRecord.DreamBed01 == 1 and env.CurrentRun.CurrentRoom.InDreamState)
  assert(not env.GameState.UseRecord.HadesSpear01 and not env.GameState.Resources.HadesSpearPoints)
  observedUse({ TriggeredByTable = weapon, UserTable = env.CurrentRun.Hero, triggeredById = id })
  assert(not usable and env.CurrentRun.UseRecord.HadesSpear01 == 1 and env.GameState.UseRecord.HadesSpear01 == 1)
  assert(env.GameState.Resources.HadesSpearPoints == 1 and env.GameState.LifetimeResourcesGained.HadesSpearPoints == 1)
  assert(env.CurrentRun.ResourcesGained.HadesSpearPoints == 1)
  env.GameState.TextLinesRecord.ZagreusPastMeeting05 = true
  assert(not env.IsGameStateEligible(weapon, weapon.SetupGameStateRequirements))
  checks("spear_used", "HadesSpear01", {
    "original DreamBed01 OnUsed recorded the bed and opened the stock mirror; spear and points were still unclaimed",
    "no preceding Zagreus line: unavailable; after ZagreusPastMeeting05: unavailable",
    "I_PostBoss01 object=800279 stock UseRecord=1 HadesSpearPoints=1 lifetime=1 run=1 usable=false",
    "fixture replaces engine object setup, input delivery, audiovisual effects and waits",
  })
end

local function typhon()
  local room = { Name = "Q_Boss01", Encounter = { Name = "BossTyphonHead01", Completed = true } }
  local env = fixture(room)
  local roomCode = assert(source("RoomDataQ"):match("\n\tQ_Boss01%s*=(.-)\n\tQ_Boss02%s*="))
  local callback = assert(roomCode:match('OnRoomRewardSpawnedFunctionName%s*=%s*"([^"]+)"'))
  local args = data(env, "RoomDataQ", "OnRoomRewardSpawnedFunctionArgs", roomCode)
  assert(source("RewardLogic"):find("CallFunctionName( roomData.OnRoomRewardSpawnedFunctionName, currentRoom", 1, true))
  install(env, "PresentationBiomeQ", {"CheckTyphonReward"})
  install(env, "RoomLogic", {"GiveRandomConsumables"})
  install(env, "InteractLogic", {"CreateConsumableItem", "CreateConsumableItemFromData"})
  env.ConsumableData = { MixerMythicDrop = data(env, "ConsumableData", "MixerMythicDrop") }
  env.ConsumableData.MixerMythicDrop.Name = "MixerMythicDrop"
  env.ConsumableData.MixerMythicDrop.CanDuplicate = true -- Inherited base default before the authored override.
  env.GetRampedConsumableData = copy
  env.GetShopCostMultiplier = function() return 1 end
  env.RandomFloat = function(lo, hi) return (lo + hi) / 2 end
  env.RandomInt = math.random
  replace(env, {"AttachLua", "AddToGroup", "ApplyConsumableItemResourceMultiplier", "SetupResourceText",
    "UpdateCostText", "ApplyUpwardForce", "ApplyForce", "SetObstacleProperty", "PlayVoiceLines", "PlaySound"})
  local spawns = 0
  env.SpawnObstacle = function(spec)
    assert(spec.Name == "MixerMythicDrop" and spec.ForceToValidLocation and spec.DestinationId == 40000)
    spawns = spawns + 1
    return 90000 + spawns
  end
  env.CallFunctionName(callback, room, args)
  assert(spawns == 0 and not env.GameState.TyphonDefeatedWithStormStop)
  env.GameState.WorldUpgradesAdded.WorldUpgradeStormStop = true
  env.CallFunctionName(callback, room, args)
  local drop = assert(env.MapState.ActiveObstacles[90001])
  assert(spawns == 1 and env.GameState.TyphonDefeatedWithStormStop == true)
  assert(env.MapState.RoomRequiredObjects[90001] == drop and drop.CanDuplicate == false)
  assert(drop.AddResources.MixerMythic == 1 and not env.GameState.Resources.MixerMythic)
  env.CallFunctionName(callback, room, args)
  assert(spawns == 1)
  checks("typhon_after_storm_stop", "TyphonDefeatedWithStormStop", {
    "missing StormStop: no spawn and no flag; eligible callback replay: still one spawn",
    "Q_Boss01 CheckTyphonReward spawned MixerMythicDrop count=1 required=true CanDuplicate=false MixerMythic=1 flag=true",
    "fixture begins at the post-reward callback; engine spawn/physics and consumable data resolution are substituted; no boss kill or pickup",
  })
end

local function finale()
  local room = { Name = "EndCredits01" }
  local env = fixture(room)
  local story = assert(source("EncounterData_Story"):match("\n\tStory_EndCredits%s*=(.*)"))
  local eventBlock = data(env, "EncounterData_Story", "%f[%w_]UnthreadedEvents", story)
  local event = eventBlock[1]
  assert(event.FunctionName == "SurpriseNPCPresentation" and event.Args.TextLineSet.TrueEndingFinale01)
  env.ActiveEnemies[event.Args.SourceId] = { ObjectId = event.Args.SourceId }
  install(env, "EventPresentation", {"SurpriseNPCPresentation"})
  install(env, "RunData", {"ProcessTextLines"})
  install(env, "NarrativeLogic", {"PlayFirstEligibleTextLines", "IsTextLineEligible", "PlayTextLine"})
  install(env, "PresentationBiomeI", {"TwinsEntrancePresentation", "CreditsSecretMusicOff"})
  replace(env, {"AddInputBlock", "RemoveInputBlock", "ToggleCombatControl", "killWaitUntilThreads",
    "PlayVoiceLines", "PlaySound", "StopStatusAnimation", "Destroy", "CreateDialogueBackground",
    "NotifyOnAnimationTimeRemaining", "PlayEmoteAnimFromSource"})
  env.waitUntil = function(name) assert(name == "ChariotAnimationComplete") end
  local displayed, twins, musicOff = 0, false, false
  env.SetAnimation = function(args)
    if args.Name == "Horse_FlyingIdle_Chronos_Out" then
      assert(args.DestinationId == event.Args.SourceId)
      twins = true
    end
  end
  env.SecretMusicPlayer = function(cue) if cue == "/EmptyCue" then musicOff = true end end
  env.DisplayTextLine = function(_, src, line)
    assert(src == env.ActiveEnemies[event.Args.SourceId] and line.Cue)
    displayed = displayed + 1
    return true
  end
  env.PlayTextLines = function(src, lines, args) return env.PlayTextLine({}, lines, nil, nil, src, args) end
  env.SessionMapState.SkipCreditsPreamble = true
  env.RunEventsGeneric({event}, room)
  assert(displayed == 0 and not env.GameState.TextLinesRecord.TrueEndingFinale01)
  env.SessionMapState.SkipCreditsPreamble = nil
  env.RunEventsGeneric({event}, room)
  assert(displayed == #event.Args.TextLineSet.TrueEndingFinale01 and displayed > 0 and twins and musicOff)
  assert(env.GameState.TextLinesRecord.TrueEndingFinale01 and env.CurrentRun.TextLinesRecord.TrueEndingFinale01)
  assert(room.TextLinesRecord.TrueEndingFinale01)
  env.RunEventsGeneric({event}, room)
  assert(displayed == #event.Args.TextLineSet.TrueEndingFinale01)
  checks("finale", "TrueEndingFinale01", {
    "SkipCreditsPreamble suppresses dialogue; original PlayOnce rejects replay",
    ("TrueEndingFinale01 original records profile/run/room=true lines=%d TwinsEntrancePresentation=true CreditsSecretMusicOff=true"):format(displayed),
    "fixture replaces the outer dialogue screen, text/audio rendering and animation waiter; stock line callbacks and records run",
  })
end

local function creditsFixture()
  local env = fixture({ Name = "EndCredits01" })
  run(source("CreditsData"), "CreditsData", env)
  env.inheritanceIgnores = data(env, "RunData", "local inheritanceIgnores")
  install(env, "RunData", {"ProcessDataInheritance", "DeepInheritData"})
  for name, format in pairs(env.CreditsData.Formats) do
    format.Name = name
    env.ProcessDataInheritance(format, env.CreditsData.Formats)
  end
  local room = assert(source("RoomDataI"):match("\n\tEndCredits01%s*=(.*)"))
  env.RoomData.EndCredits01 = { Name = "EndCredits01",
    StartUnthreadedEvents = data(env, "RoomDataI", "StartUnthreadedEvents", room) }
  local story = assert(source("EncounterData_Story"):match("\n\tStory_EndCredits%s*=(.*)"))
  local setup = data(env, "EncounterData_Story", "StartRoomUnthreadedEvents", story)
  local events = data(env, "EncounterData_Story", "%f[%w_]UnthreadedEvents", story)
  assert(setup[2].FunctionName == "SetupEndingCredits")
  assert(events[2].FunctionName == "EndingCreditsPresentation")
  install(env, "PresentationBiomeI", {"SetupEndingCredits", "DeathAreaRestoredToCreditsPresentation",
    "EndingCreditsPresentation", "SpawnCredit", "EndCreditsExitTimer"})
  install(env, "GhostAdminLogic", {"UnlockWorldUpgrade"})
  replace(env, {"SetAlpha", "AdjustFullscreenBloom", "CreateGroup", "InsertGroupInFront", "SetAnimation",
    "CreateAnimation", "StopAnimation", "AltAspectRatioFramesShow", "LockCamera", "FocusCamera", "TwinsSingingStart",
    "Move", "StopSecretMusic", "SetSoundCueValue", "DestroyOnDelay", "CreateTextBox", "FullScreenFadeOutAnimation",
    "UnloadPackages", "RequestSave", "CreateDevSaveName", "FadeOut", "PlaySound", "RemoveInputBlock", "GenericPresentation"})
  env.ScreenHeight, env.ScreenCenterNativeOffsetY, env.ScreenCenterNativeOffsetX = 2160, 0, 0
  return env, setup, events[2], room
end

local function runCredits(env, setup, event, scheduleEnding, finishScroll)
  local endings, objects, song, scroll = 0, 0, nil, false
  local blocks = {}
  env.AddInputBlock = function(args) blocks[args.Name] = true end
  env.RemoveInputBlock = function(args) blocks[args.Name] = nil end
  env.SecretMusicPlayer = noop
  env.PlaySound = function() return 777 end
  env.MusicPlayer = function(name) song = name end
  env.CreateScreenObstacle = function() objects = objects + 1; return objects end
  env.notifyExistingWaiters = function(name)
    assert(name == "CreditsScrollEnded")
    scroll = true
    if finishScroll then finishScroll() end
  end
  env.thread = function(fn, ...)
    if fn == env.EndCreditsExitTimer then
      endings = endings + 1
      if scheduleEnding then scheduleEnding(fn) end
    elseif fn == env.MusicPlayer then fn(...)
    end
  end
  env.RunEventsGeneric(setup, env.CurrentRun.CurrentRoom)
  local setupObjects = objects
  env.RunEventsGeneric({event}, env.CurrentRun.CurrentRoom)
  assert(song == "/Music/IrisEndTheme" and endings == 1 and objects > setupObjects and scroll)
  assert(env.SessionMapState.PauseMusicOnPauseScreen)
  if not scheduleEnding then assert(blocks.EndingCredits and not env.GameState.ReachedTrueEnding) end
  return objects - setupObjects, blocks
end

local function creditsProjection(env, loadedMap)
  package.path = "./src/?.lua;" .. package.path
  import = function(path) return require((path:gsub("%.lua$", ""):gsub("/", "."))) end
  -- D029: the Guardian scope ships only in stage packages.
  package.preload["hack.guardian_scope"] = function() return dofile("tools/stages/guardian-scope.lua") end
  local adapterEnv = setmetatable({
    config = { stageName = "Campaign", stageMap = "F_Opening01", stagePlayerSeats = {} },
    rom = { game = env },
  }, { __index = _G })
  env.GetConfigOptionValue = function() return false end
  local campaign = assert(loadfile("tools/stages/campaign-actions.lua", "t", adapterEnv))()
  local game = {
    session = adapterEnv.import("protocol/session.lua").new("serve"),
    hostSeat = 1,
    ActiveRoom = function() return env.CurrentRun.CurrentRoom end,
    LoadedRoom = noop,
    NightStatus = function() return { phase = "active" } end,
  }
  local function projection()
    local output = {}
    campaign.write({ write = function(_, ...) output[#output + 1] = table.concat({...}) end }, game)
    return table.concat(output)
  end
  assert(not projection():find("phase=credits", 1, true))
  game.map = loadedMap
  local world = projection()
  assert(world:find("map=EndCredits01", 1, true) and world:find("phase=credits", 1, true))
  local originalNotify, originalWaiter = env.notifyExistingWaiters, env.HasWaitUntil
  adapterEnv.config.stageName, adapterEnv.config.stageMap = "EndingCredits", "I_DeathAreaRestored"
  local notified = 0
  env.notifyExistingWaiters = function() notified = notified + 1 end
  env.HasWaitUntil = function(event) return event == "CreditsScrollEnded" end
  env.SessionState = { MapLoads = 2 }
  projection()
  env.notifyExistingWaiters("CreditsScrollEnded")
  assert(not projection():find("scrollEndedGeneration=", 1, true))
  env.SessionMapState.PauseMusicOnPauseScreen = true
  env.notifyExistingWaiters("CreditsScrollEnded", true)
  assert(not projection():find("scrollEndedGeneration=", 1, true))
  env.notifyExistingWaiters("CreditsScrollEnded")
  local ended = projection()
  assert(ended:find("scrollEndedGeneration=2", 1, true) and ended:find("timerWaitingAtScrollEnd=true", 1, true))
  assert(notified == 3)
  env.notifyExistingWaiters, env.HasWaitUntil, env.SessionMapState.PauseMusicOnPauseScreen =
    originalNotify, originalWaiter, nil
end

local function startCredits()
  local env, setup, event, room = creditsFixture()
  local story = data(env, "EncounterData_Story", "Story_DeathAreaRestored")
  local originalIntro = story.UnthreadedEvents
  env.PresetEventArgs = {}
  local seleneLines = data(env, "NPCData_Selene", "SeleneTrueEnding01")
  env.EncounterData = { Story_DeathAreaRestored = story }
  env.EnemyData = { NPC_Selene_01 = { InteractTextLineSets = { SeleneTrueEnding01 = seleneLines } } }
  env.DeepCopyTable = copy
  env.GetConfigOptionValue = function() return false end
  env.StartNewRun = function(previous, args)
    assert(not previous and args.RoomName == "I_DeathAreaRestored" and args.StartingBiome == "I")
    assert(args.Encounter == env.EncounterData.H2TCreditsFarewell and args.Encounter ~= story)
    local active = {}
    for _, name in ipairs(args.Encounter.UnthreadedEvents[1].Args.Types) do active[name] = true end
    assert(active.NPC_Selene_01 and active[seleneLines.Partner])
    local restoration = assert(source("PresentationBiomeI"):match("function DeathAreaRestorationPresentation(.-)\nend"))
    assert(restoration:find('"NPC_Selene_01", "NPC_Chronos_02", "NPC_Nyx_Story_01"', 1, true))
    local last = args.Encounter.UnthreadedEvents[2]
    assert(last.FunctionName == "CheckPriorityConversations" and last.Args.Conversations[1] == "SeleneTrueEnding01")
    assert(args.RunOverrides.TextLinesRecord.HadesTrueEnding01 and not args.RunOverrides.TextLinesRecord.SeleneTrueEnding01)
    return { ForceNextEncounterData = args.Encounter }
  end
  local bootstrapFile = assert(io.open("tools/stages/credits-start.lua", "rb"))
  local bootstrap = bootstrapFile:read("*a")
  bootstrapFile:close()
  run(bootstrap .. "\nreturn startCreditsStage", "EndingCredits stage", env)("I_DeathAreaRestored")
  assert(story.UnthreadedEvents == originalIntro and not env.GameState.TextLinesRecord.TrueEndingFinale01
    and not env.GameState.ReachedTrueEnding and not env.GameState.TextLinesRecord.SeleneTrueEnding01)
  env.CurrentRun.CurrentRoom = { Name = "I_DeathAreaRestored", UseRecord = {}, TextLinesRecord = {} }
  local selene = assert(source("NPCData_Selene"):match("\n\t\t\tSeleneTrueEnding01%s*=%s*(%b{})"))
  local callback = assert(selene:match('PostLineFunctionName%s*=%s*"(DeathAreaRestoredToCreditsPresentation)"'))
  assert(room:find('"Story_EndCredits"', 1, true))
  local requested
  env.CreateRoom = function(definition) return copy(definition) end
  env.LoadMap = function(args) requested = args.Name end
  env.CallFunctionName(callback)
  assert(requested == "EndCredits01" and env.CurrentRun.CurrentRoom.Name == requested)
  creditsProjection(env, requested)
  local objects = runCredits(env, setup, event)
  checks("credits_started", "EndCredits01", {
    ("original credits callback requested EndCredits01; original scroll created %d UI objects, started song and scheduled timer"):format(objects),
    "official Campaign adapter emitted map=EndCredits01 phase=credits with the fixture map input; actual engine map load remains unobserved",
  }, false)
end

local function endCredits()
  local env, setup, event = creditsFixture()
  local order, kills, timer, scroll = {}, 0
  env.waitUntil = function(name)
    assert(name == "CreditsScrollEnded" and not scroll)
    coroutine.yield()
  end
  env.Kill = function(hero) assert(hero == env.CurrentRun.Hero); kills = kills + 1 end
  local function resume()
    env.wait = function(seconds) order[#order + 1] = seconds end
    local ok, reason = coroutine.resume(timer)
    env.wait = noop
    assert(ok, reason)
  end
  local objects, blocks = runCredits(env, setup, event, function(callback)
    timer = coroutine.create(callback)
    resume()
    assert(coroutine.status(timer) == "suspended" and order[1] == env.CreditsData.SongDuration and order[2] == 0.3)
    assert(not env.GameState.ReachedTrueEnding and kills == 0)
  end, function()
    assert(not env.GameState.ReachedTrueEnding and kills == 0)
    scroll = true
    resume()
  end)
  assert(coroutine.status(timer) == "dead" and order[3] == 1)
  assert(env.GameState.ReachedTrueEnding and env.CurrentRun.PlayedTrueEnding and not blocks.EndingCredits)
  local cosmetic = "Cosmetic_SunMoonTimeSculpture01"
  assert(env.GameState.WorldUpgrades[cosmetic] and env.GameState.WorldUpgradesAdded[cosmetic]
    and env.GameState.WorldUpgradesViewed[cosmetic] and env.GameState.WorldUpgradesRevealed[cosmetic] and kills == 1)
  checks("credits_finished", "ReachedTrueEnding", {
    ("stock credits scroll objects=%d; without waiter release there is no ending flag or Kill call"):format(objects),
    ("EndCreditsExitTimer song=%ss ReachedTrueEnding=true PlayedTrueEnding=true cosmetic=true heroKillRequests=1"):format(order[1]),
    "fixture advances virtual waits and acknowledges the original scroll-end notification; engine render/audio and the final Kill body are substituted",
  })
end

local segments = {surface_curse_witnessed = surfaceCurse, spear_used = spear, typhon_after_storm_stop = typhon,
  finale = finale, credits_started = startCredits, credits_finished = endCredits}
if selected == "all" then
  for _, id in ipairs({"surface_curse_witnessed", "spear_used", "typhon_after_storm_stop", "finale", "credits_started", "credits_finished"}) do
    segments[id]()
  end
else
  assert(segments[selected], "unknown milestone: " .. selected)()
end
