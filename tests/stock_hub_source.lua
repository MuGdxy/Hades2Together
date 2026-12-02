-- Replay the installed hub data, load callback and hero attachment. Graphics,
-- narrative, scheduling and the engine world are fixture boundaries.
local scripts = assert(arg[1], "pass the installed Content/Scripts directory")
local callbacks = {}
local function noop() end
local game = setmetatable({
  Import = noop, Using = noop, GameData = {}, Color = {}, HeroVoiceLines = {}, PresetAudioArgs = {},
  RoomData = {},
  OnAnyLoad = function(args) callbacks[#callbacks + 1] = args[1] end,
  OnPreThingCreation = noop,
  GetConfigOptionValue = function() return false end,
  _istool = function() return true end,
  OverwriteTableKeys = function(target, source)
    for key, value in pairs(source) do target[key] = value end
  end,
}, { __index = _G })
for _, file in ipairs({ "DeathLoopData.lua", "DeathLoopLogic.lua", "RoomLogic.lua" }) do
  assert(loadfile(scripts .. "/" .. file, "t", game))()
end
local hub = assert(game.HubRoomData[game.GameData.HubMapName])
assert(game.GameData.HubMapName == "Hub_Main" and hub.BlockCombat)
-- RunData.lua assigns names to hub definitions before processing inheritance.
hub.Name = game.GameData.HubMapName
assert(hub.OnLoadEvents[#hub.OnLoadEvents].FunctionName == "DeathAreaRoomTransition")

local combat = { Name = "F_Combat01", Leaving = true, Encounter = { Name = "OldCombat", Completed = true } }
local hero = { IsDead = true, Health = 30, MaxHealth = 30, Traits = {} }
local run = { CurrentRoom = combat, Hero = hero }
game.CurrentRun, game.GameState = run, {}
game.HeroData, game.ConfigOptionCache = {}, {}
game.SessionState.MapLoads = 2
game.SessionMapState = {}
local activeId, attached = 40000
game.GetIdsByType = function(args)
  assert(args.Name == "_PlayerUnit")
  return { activeId }
end
game.AttachLua = function(args)
  assert(args.Id == activeId and args.Table == hero)
  attached = args.Table
end
game.IdExists = function(args) return args.Id == activeId end
game.IsAlive = game.IdExists
game.GetName = function(args) assert(game.IdExists(args)); return "_PlayerUnit" end
game.GetLocation = function(args) assert(game.IdExists(args)); return { X = 21, Y = 37 } end
game.DebugAssert = function(args) assert(args.Condition, args.Text) end
game.MapStateInit = function() game.MapState = {} end
for _, name in ipairs({
  "AddInputBlock", "RemoveInputBlock", "SetConfigOption", "UpdateTraitSummary", "SetRichPresence",
  "FadeOut", "SetupCamera", "SwitchActiveUnit", "LoadVoiceBanks", "LoadPackages",
  "ResetObjectives", "StartRoomPreLoadBinks", "RunEvents", "AssignObstacles", "CheckInspectPoints",
  "StartTriggers", "StartRoomPresentation", "FadeIn", "CheckObjectiveSet", "CheckAutoObjectiveSets",
  "AddToGroup", "GatherAndEquipWeapons", "DisableWeapons", "SetupHeroLight", "RemoveTrait",
  "UpdateHeroTraitDictionary", "CheckActivatedTraits", "ApplyTraitUpgrade", "ApplyTraitSetupFunctions",
  "ApplyAllTraitWeapons", "ClampSprintSpeed", "SetupCostume", "CheckAttachmentTextures",
  "SetLightBarColor", "CheckPrevTraitsManaReserveShrineUpgrade", "AudioStateInit",
  "ValidateItemCategories", "ValidateResourceCategories", "ValidateCodexCategories", "ValidateRoomSets",
  "ValidateRequirements", "ValidateTraitData", "ValidateQuestData", "CheckQuestStatus", "thread",
  "RemoveTimerBlock",
}) do game[name] = noop end
game.RunEventsGeneric = function(events, source)
  if events == hub.OnLoadEvents then
    -- Replay the ordinary room-transition branch of the stock event list.
    game[events[#events].FunctionName](source)
  end
end

local env = setmetatable({ rom = { game = game } }, { __index = _G })
local modules = {}
function env.import(path)
  if not modules[path] then modules[path] = assert(loadfile("src/" .. path, "t", env))() end
  return modules[path]
end
-- The authority (a dedicated server; nobody joined yet): its registry hooks
-- the retail SetupHeroObject of the hub.
local authority = env.import("hack/game.lua").new(env.import("protocol/session.lua").new("serve"))
authority:Install()
assert(#callbacks == 2)
-- Here the installed load callback runs first. The four-seat test exercises
-- the other order, including deferring installation of the setup observer.
callbacks[1]({ name = hub.Name })
assert(game.CurrentHubRoom == hub and run.CurrentRoom == combat and attached == hero)
assert(not authority:ReadActors().room)
callbacks[2]({ name = hub.Name })
local actors = authority:ReadActors()
assert(actors.room and actors.room.name == hub.Name and actors.room.encounter == nil)
assert(actors.heroes[1].id == activeId and actors.heroes[1].alive and hero.IsDead)
assert(actors.heroes[1].x == 21 and actors.heroes[1].y == 37)
activeId = 41000
assert(not authority:ReadActors().room and #authority:ReadActors().heroes == 0)
print("installed RoomLogic, DeathLoopData and DeathLoopLogic reached Hub_Main with the ended combat room intact")
