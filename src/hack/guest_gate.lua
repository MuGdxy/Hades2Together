-- Guest view: default-deny gate for the local simulation of a play client.
--
-- A guest window only presents the authority's world. Its own copy of the
-- stock game must not start encounters, grant rewards, unlock exits, complete
-- prophecies, unlock achievements, touch the platform, change maps on its own
-- or write saves. With config.guestView on a play client this module
--   * routes the whole map load path (RoomLogic.lua OnAnyLoad) to a whitelist:
--     map, local hero host, camera, input and resources (Gate.LOAD_PATH below
--     is the keep/refuse table). StartRoom, RestoreUnlockRoomExits and the
--     Hub entries (hub OnLoadEvents, DeathAreaRoomTransition) all lead to
--     Gate.startRoom; SetupObstacle keeps only its look (no Lua binding, no
--     registry); LoadMap only runs for Gate.follow;
--   * wraps the stock entry points of Gate.REJECT, Gate.LOAD_REJECT,
--     Gate.PLATFORM, Gate.PERSIST, Gate.LOCAL_SPAWN and Gate.INTERACT: while
--     the gate is on each call is refused (the stock body never runs) and
--     counted; SetConfigOption passes only runtime presentation options and
--     the engine spawns are watched (Gate.SPAWN_WATCH);
--   * D040: the acceptance invariants are zero persistence (Gate.PERSIST),
--     zero platform calls (Gate.PLATFORM) and display only from the
--     authority (Gate.LOCAL_SPAWN, Gate.SPAWN_WATCH, view.lua viewLocal); the
--     in-memory state digest (gateHash) is a diagnostic;
--   * counts every call of a stock body made through the gate (state.body):
--     while the gate is on only the allowed paths of Gate.ALLOWED appear;
--   * restores every original function and the session flags it set on
--     uninstall (guest view off, hot reload).
-- Every wrapper is installed as soon as the stock script defines its target
-- (Gate.install is idempotent and also runs after each script import), so the
-- load path is routed before OnAnyLoad first runs.

local Gate = {}

-- Gameplay entry points (refused and counted; a normal guest session keeps
-- all of them at 0).
Gate.REJECT = {
  "StartEncounter", -- RoomLogic.lua:1848 encounters in progress, events, exits
  "SetupUnit", -- RoomLogic.lua:3214 ActiveEnemies/RequiredKillEnemies, AI; puppets never call it
  "Kill", -- CombatLogic.lua:3831 drops, money, on-death weapons, RequiredKill bookkeeping
  "SpawnRoomReward", -- RewardLogic.lua:303 boons/consumables, required pickups
  "UnlockRoomExits", -- RoomLogic.lua:3778 ExitsUnlocked, RequestSave, ValidateCheckpoint
  "RequestSave", -- RunLogic.lua:2717 Lua save request
  "SaveCheckpoint", -- engine save (RunLogic.lua:2722)
  "Save", -- SaveLogic.lua:207 builds the save table from globals
  "ValidateCheckpoint", -- engine checkpoint validity flag (RoomLogic.lua:3838, 4404)
  "SetupPreActivatedEnemies", -- RoomLogic.lua:1635 map-placed units would be SetupUnit'ed
  "LeaveRoom", -- RoomLogic.lua:4159 door use: run history, next room, LoadMap
  "DamageHero", -- CombatLogic.lua:1730 the local hero never takes local damage
}

-- The map load path, RoomLogic.lua OnAnyLoad (174-257), in call order. keep
-- = runs as stock; route = replaced by the guest version; refuse = refused
-- and counted. The functions named in `wrap` are what the gate installs.
Gate.LOAD_PATH = {
  { line = "RoomLogic.lua:128-145 (OnPreThingCreation)", keep = "keep", what = "MapLoads, RandomInit, "
      .. "GameStateInit, RunStateInit, SessionMapStateInit, SetupMap, NarrativeInit, CodexInit, ResetUI",
    why = "process/session init that only fills missing defaults" },
  { line = "RoomLogic.lua:140", keep = "route", what = "DoPatches",
    wrap = "DoPatches", why = "save migration: allowed only before the first guest StartRoom, then refused and counted" },
  { line = "Main.lua:481 (every frame)", keep = "refuse", what = "UpdateTimers",
    wrap = "UpdateTimers", why = "GameState.TotalTime/GameplayTime, run, biome and trait timers" },
  { line = "RoomLogic.lua:178-179", keep = "keep", what = "AudioStateInit, MapStateInit",
    why = "per-map audio and MapState tables (rebuilt on every load, not progress)" },
  { line = "RoomLogic.lua:181-188", keep = "keep", what = "ActiveEnemies/RequiredKillEnemies/LootObjects reset",
    why = "empties local registries" },
  { line = "RoomLogic.lua:192-198", keep = "keep", what = "Validate* data checks",
    why = "read-only data validation" },
  { line = "RoomLogic.lua:203-205", keep = "refuse", what = "RunEventsGeneric(roomData.PreObstacleSetupEvents)",
    wrap = "RunEventsGeneric", why = "room events (EventLogic.lua:21 calls any FunctionName)" },
  { line = "RoomLogic.lua:207-217", keep = "route", what = "SetupObstacle of DeferredObstacleInitialization",
    wrap = "SetupObstacle", why = "look only (Activate, texture, animation) + UseableOff; no AttachLua, "
      .. "ActiveObstacles, RoomRequiredObjects or spawn-point registration (RunLogic.lua:2289-2324)" },
  { line = "RoomLogic.lua:225", keep = "refuse", what = "CheckQuestStatus({ Silent = true })",
    wrap = "CheckQuestStatus", why = "completes prophecies: GameState.QuestStatus/QuestsCompleted (QuestLogLogic.lua:586-627)" },
  { line = "RoomLogic.lua:226", keep = "refuse", what = "thread(CheckProgressAchievements)",
    wrap = "CheckProgressAchievements", why = "UnlockAchievement and GameState.AchievementsUnlocked (AchievementLogic.lua:1-34)" },
  { line = "RoomLogic.lua:228-229", keep = "keep", what = "RemoveInputBlock/RemoveTimerBlock MapLoad",
    why = "input" },
  { line = "RoomLogic.lua:232", keep = "keep", what = "LoadCurrentRoomResources",
    why = "resources (voice banks, packages) of the minimal guest room" },
  { line = "RoomLogic.lua:233-237", keep = "route", what = "RestoreUnlockRoomExits / StartRoom",
    wrap = "StartRoom", why = "Gate.startRoom (Gate.START_ROOM table)" },
  { line = "RoomLogic.lua:150, 243", keep = "keep", what = "StartNewGame when no GameState exists",
    why = "bootstrap of a process without a loaded save (/AllowSaveLoad=false): builds the in-memory "
      .. "GameState before the first load; nothing is saved (saves are refused) and the digest baseline comes after" },
  { line = "RoomLogic.lua:248-252", keep = "route", what = "hub OnLoadEvents (StartDeathLoop, HubPostBountyLoad, "
      .. "HubPostDreamLoad, DeathAreaRoomTransition; DeathLoopData.lua:24, 5533)",
    wrap = "RunEventsGeneric", why = "refused as a whole (counted HubOnLoadEvents); Gate.startRoom sets up the hub" },
  { line = "RoomLogic.lua:253-254", keep = "route", what = "DeathAreaRoomTransition(hubRoomData)",
    wrap = "DeathAreaRoomTransition", why = "RichPresence, RunEvents, AssignObstacles, triggers (DeathLoopLogic.lua:342-394); "
      .. "Gate.startRoom instead" },
}

-- Further load-path entries refused and counted (reachable from the load
-- path or the hub without going through the routes above).
Gate.LOAD_REJECT = {
  "CheckQuestStatus", -- QuestLogLogic.lua:586 (RoomLogic.lua:225)
  "CheckProgressAchievements", -- AchievementLogic.lua:1 (RoomLogic.lua:226)
  "CheckAchievement", -- AchievementLogic.lua:37 UnlockAchievement + GameState.AchievementsUnlocked
  "StartDeathLoop", -- DeathLoopLogic.lua:268 GameState.BiomeVisits.Hub, DeathAreaRoomTransition
  "HubPostBountyLoad", -- DeathLoopLogic.lua:398 RestorePackagedBountyGameState, RichPresence
  "HubPostDreamLoad", -- DeathLoopLogic.lua:453 RichPresence, hub events
  -- Per frame (Main.lua:481): GameState.TotalTime/GameplayTime, run, biome and
  -- trait timers (RunLogic.lua:2602-2640). Found by the live state digest.
  "UpdateTimers",
}

-- Engine entries that reach Steam (found by listing every call of
-- Content/Scripts, upper or lower case, that no script defines: 320 engine
-- names; docs/guest-view.md "零持久化与零平台副作用").
Gate.PLATFORM = {
  "UnlockAchievement", -- engine; AchievementLogic.lua:23, 50
  "SetRichPresence", -- engine; RoomLogic.lua:1092-1093, DeathLoopLogic.lua:356-357, 413-414, 469-470
  "SendProgressionEvents", -- engine; RunLogic.lua:1969 (run end statistics)
  "ClipEvent", -- engine (Steam timeline); CombatLogic.lua:4097, CombatPresentation.lua:2619, 4690, PresentationBiome*.lua
  "SaveProfile", -- engine; Debug.lua:646 (profile write; also in Gate.PERSIST)
  "LoadCheckpoint", -- engine; Debug.lua:20
}

-- D040 zero persistence: every save and disk-write entry. The scripts never
-- write a file themselves; these six engine natives and their Lua gateways
-- are all of it (no Lua quit/exit or options-menu handler exists). Refused
-- and counted while the gate is on.
Gate.PERSIST = {
  "RequestSave", -- RunLogic.lua:2717, the gateway of all 9 Lua save requests
  "SaveCheckpoint", -- engine; RunLogic.lua:2722
  "Save", -- SaveLogic.lua:207, the engine calls it to build the save table
  "savebinary", -- engine; SaveLogic.lua:244 (inside Save), the only serialization
  "ValidateCheckpoint", -- engine; RunLogic.lua:2701, RoomLogic.lua:3838, 4404, DeathLoopLogic.lua:599
  "InvalidateCheckpoint", -- RunLogic.lua:2700, 20 callers, ends in ValidateCheckpoint
  "SaveProfile", -- engine; Debug.lua:646
  "SetConfigOption", -- engine; only Gate.CONFIG_RUNTIME names pass (route below)
}

-- SetConfigOption names that only change the running presentation: the stock
-- scripts set them around a screen, a room or a cutscene and set them back
-- (UILogic.lua, RoomPresentation.lua:17, RoomLogic.lua:174 ...), and none of
-- them is a player setting. Every other name is refused and counted: the
-- gameplay ones (EasyModeIncremented in DoPatches/KillHero, SprintAutoHold in
-- CheckAutoSprint), player settings (ShowGameplayTimer, TooltipShowDelay) and
-- the debug ones (Debug.lua, TestPerf.lua).
Gate.CONFIG_RUNTIME = {
  FullscreenEffectGroup = true, UseOcclusion = true, ExclusiveInteractGroup = true, FlipMapThings = true,
  BlockGameplayTimer = true, ScreenEdgeIndicatorOpacity = true, LuaGCStepSize = true,
  GamepadCursorControl = true, ZeroMouseTether = true, SubtitleASubString = true,
}
Gate.CONFIG_RUNTIME_PREFIX = "FreeFormSelect" -- gamepad navigation of menus
-- The stock GamepadNavigationDefaults (UIData.lua:2562, reset on every screen
-- close by OnScreenCloseFinished, UILogic.lua:658) are menu navigation state
-- too, including the stock spelling FreeFormSelecSearchFromId (found live).
function Gate.runtimeDefaults(g)
  return type(g.GamepadNavigationDefaults) == "table" and g.GamepadNavigationDefaults or {}
end

-- D040 display only from the authority: stock functions that create a
-- gameplay object (pickup, loot, money, unit) on the guest's own. Refused and
-- counted; the authority's copy arrives as a puppet. The local hero's lob
-- ammo is the reachable one (WeaponData_Lob.lua:64 OnProjectileDeathFunction).
Gate.LOCAL_SPAWN = {
  "WeaponLobAmmoDrop", -- WeaponLogic.lua:2080 LobAmmoPack with AttachedTable
  "CreateConsumableItem", -- InteractLogic.lua:819
  "CreateConsumableItemFromData", -- InteractLogic.lua:861
  "CreateLoot", -- RoomLogic.lua:2240
  "CreateStackLoot", -- RoomLogic.lua:2075
  "GiveLoot", -- RoomLogic.lua:2059
  "DropMoney", -- RoomLogic.lua:2602
  "SpawnObstacleOnProjectileDeath", -- projectile OnDeath spawns
  "ProjectileSpawnUnitOnDeath",
}

-- Engine spawns watched as a safety net (any other path to a gameplay
-- object). A spawn the view makes for a puppet carries H2TView = true.
-- Otherwise SpawnObstacle of a Lua-bound object (AttachedTable) or of a
-- ConsumableData/LootData name, and every SpawnUnit, is hidden at once
-- (alpha 0, no collision, not usable); an obstacle is destroyed right after.
Gate.SPAWN_WATCH = { "SpawnObstacle", "SpawnUnit" }

-- Local interaction and direct health costs. The stock OnUsed handler
-- (InteractLogic.lua:303-353) only dispatches on a Lua table bound by
-- SetupObstacle/SetupUnit, both refused here; these wrappers refuse the
-- dispatch targets themselves as well.
Gate.INTERACT = {
  "RecordUse", -- InteractLogic.lua:292 GameState.UseRecord (OnUsed, 314-315)
  "UseLoot", -- InteractLogic.lua:621 boon pickup
  "UseConsumableItem", -- InteractLogic.lua:979 consumable, HealthCost (1071)
  "AttemptUseDoor", -- RoomLogic.lua:749 door use, HealthCost (810-812), LeaveRoom
  "UseNPC", -- InteractLogic.lua:61 dialogue, gifts
  "UseHealthFountain", -- InteractLogic.lua:741 heal, traits
  "UseShrineObject", -- ShrineLogic.lua:1
  "UseEscapeDoor", -- DeathLoopLogic.lua:524 starts a run
  "DeathAreaSwitchRoom", -- DeathLoopLogic.lua:289 RequestSave (310) and LoadMap (328)
  "SacrificeHealth", -- InteractLogic.lua:1267 DeductHealth writes Hero.Health directly (1280-1289)
  "CheckAutoSprint", -- WeaponLogic.lua:118 GameState.SprintAutoHoldDetected, SetConfigOption
}

-- Routed entries: replaced by a guest version (see route below).
Gate.ROUTED = { "StartRoom", "RestoreUnlockRoomExits", "DeathAreaRoomTransition", "RunEventsGeneric",
  "SetupObstacle", "LoadMap", "DoPatches", "SetConfigOption", "SpawnObstacle", "SpawnUnit" }

-- Stock bodies the gate calls while it is on. Everything else stays at 0.
Gate.ALLOWED = {
  LoadMap = "Gate.follow only",
  RunEventsGeneric = "HeroData.SetupEvents of the local hero (SetupHeroObject, RoomLogic.lua:1748)",
  DoPatches = "process bootstrap only: before the first guest StartRoom (the digest baseline)",
}

-- Diagnostic (D040: reported, never a failure): GameState and every table
-- of the stock save list (SaveLogic.lua:1-15). Each exception is a local
-- presentation record the stock map load or the follow rewrites.
Gate.SAVED = { "GameState", "StoredGameState", "CurrentRun", "MapState", "AudioState", "CurrentHubRoom",
  "CodexStatus", "_worldTime", "_worldTimeUnmodified", "Revision", "RevisionFirstSave", "NextSeeds" }
Gate.HASH_EXCEPTIONS = {
  ["CurrentRun.CurrentRoom"] = "Gate.follow replaces it with the minimal room record of the followed map",
  ["CurrentRun.Hero"] = "local hero host: SetupHeroObject sets ObjectId, weapons, mana and flags on every map load",
  ["CurrentRun.TooltipHeroHealth"] = "HUD tooltip cache of the local hero host's health (HUDLogic.lua:341, 435)",
  ["CurrentRun.TooltipHeroMaxHealth"] = "HUD tooltip cache of the local hero host's health (HUDLogic.lua:342, 436)",
  MapState = "per-map runtime table, rebuilt by MapStateInit on every map load (RoomLogic.lua:179)",
  AudioState = "per-map audio state, AudioStateInit (RoomLogic.lua:178)",
  _worldTime = "game clock",
  _worldTimeUnmodified = "game clock",
}

function Gate.new()
  return { installed = false, originals = {}, wrappers = {}, rejected = {}, stock = {}, body = {}, seq = 0,
    startRoom = 0, steps = {}, failures = {}, log = {}, follows = 0, refusedLoads = {},
    config = {}, configRefused = {}, spawns = { view = 0, passed = 0, hidden = 0, destroyed = 0 }, localSpawned = {},
    startFailed = 0, exitFromDoor = { uses = 0, sent = 0, failed = 0 }, followTimeouts = 0 }
end

-- A state made by an earlier release (hot reload) lacks the newer fields:
-- every field of Gate.new() that is missing gets its default; counters that
-- exist are kept.
function Gate.migrate(state)
  local migrated = 0
  for key, value in pairs(Gate.new()) do
    if state[key] == nil then
      state[key] = value
      migrated = migrated + 1
    elseif type(value) == "table" and type(state[key]) == "table" then
      for field, default in pairs(value) do
        if state[key][field] == nil then state[key][field] = default end
      end
    end
  end
  if migrated > 0 then state.migrated = (state.migrated or 0) + migrated end
  return migrated
end

local function event(state, text)
  state.seq = state.seq + 1
  local log = state.log
  log[#log + 1] = ("%d %s"):format(state.seq, text)
  if #log > 40 then table.remove(log, 1) end
  if state.report then pcall(state.report, text) end
  return state.seq
end

-- Calls a stock helper when this build defines it. A missing or failing helper
-- is recorded and the remaining steps still run. state.stepErrors collects
-- the failures of the GuestStartRoom in progress.
local function call(state, g, name, ...)
  local fn = g[name]
  if type(fn) ~= "function" then
    state.failures[name] = "missing"
    if state.stepErrors then state.stepErrors[name] = "missing" end
    return
  end
  local ok, result = pcall(fn, ...)
  if not ok then
    state.failures[name] = tostring(result):gsub("%c", " "):sub(1, 160)
    if state.stepErrors then state.stepErrors[name] = state.failures[name] end
    return
  end
  return result
end

-- GuestStartRoom steps without which the local room is not ready: D036
-- roomReady is withheld and the error reported (the local hero host and the
-- input routed to it).
Gate.CRITICAL = { "SetupHeroObject", "SwitchActiveUnit" }

-- Stock StartRoom (Content/Scripts/RoomLogic.lua:1067-1342), section by
-- section. keep=true sections run here (with stock helpers); keep=false are
-- refused. Each reason is also the report table.
Gate.START_ROOM = {
  { line = "1069-1078", keep = false, what = "EncounterSpecificDataOverwrites, RunOverrides",
    why = "encounter and run data belong to the authority" },
  { line = "1080-1087", keep = false, what = "RunDepthCache, BiomesReached, GameState.BiomeVisits/RoomsEntered",
    why = "persistent statistics (GameState) and run bookkeeping" },
  { line = "1089-1094", keep = false, what = "dead-hero assert, RichPresence",
    why = "Steam presence is not part of the presentation" },
  { line = "1096-1106", keep = false, what = "run timer blocks, ForceNextRoom/ForceNextEncounter",
    why = "run timer and room choice are authority state" },
  { line = "1110-1112", keep = true, what = "CreateCameraWalls",
    why = "camera" },
  { line = "1114", keep = true, what = "AddInputBlock StartRoom (removed below)",
    why = "input: hold controls while the hero is being set up" },
  { line = "1115-1120", keep = true, what = "SetupHeroObject, ValidateMaxHealth/Mana on the first room",
    why = "local hero host (weapons, HeroTeam, light); the only stock unit setup a guest runs" },
  { line = "1122-1125", keep = false, what = "UpdateWeaponHistory",
    why = "run history" },
  { line = "1127", keep = true, what = "SwitchActiveUnit(hero)",
    why = "input goes to the local hero" },
  { line = "1129", keep = false, what = "SetupPreActivatedEnemies",
    why = "would SetupUnit map-placed units into ActiveEnemies; also wrapped and counted" },
  { line = "1130-1132", keep = true, what = "DisableRoomTraps (always, not only when the encounter asks)",
    why = "no local hazard may act" },
  { line = "1133", keep = false, what = "AssignObstacles",
    why = "SetupObstacle of encounter obstacles (breakables, reward points); their state comes as obj" },
  { line = "1135-1141", keep = true, what = "LoadSpawnPackages for the room encounters",
    why = "resources only, so unit puppets of this room render" },
  { line = "1142-1152", keep = false, what = "cage reward, bounty and familiar packages",
    why = "not presented in this stage" },
  { line = "1154-1161", keep = false, what = "HandleSecretSpawns, CheckChallengeSwitchItemValidity, StartRoomPreLoadBinks",
    why = "spawns secret doors/switches by local RNG" },
  { line = "1163-1167", keep = false, what = "RestoreObjectStates, GatherRoomPresentationObjects",
    why = "run object state; presentation objects are not used" },
  { line = "1169-1178", keep = false, what = "activate ExitDoors by RandomChance",
    why = "which doors exist is authority state; the view activates doors named in obj records" },
  { line = "1180", keep = false, what = "ChooseNextRewardStore",
    why = "reward RNG" },
  { line = "1182", keep = true, what = "FadeOut black (FadeIn in the camera section)",
    why = "camera" },
  { line = "1184-1193", keep = false, what = "elite attributes, weapon StartRoomEvents",
    why = "encounter data and weapon RoomEvents" },
  { line = "1195-1199", keep = false, what = "Start(Un)ThreadedEvents, GlobalRoomStartEvents, encounter StartRoom events",
    why = "RoomEvents" },
  { line = "1201-1202", keep = false, what = "ApplyTraitSetupFunctions StartRoom/EnterRoom",
    why = "boons are not reproduced in this stage" },
  { line = "1204", keep = true, what = "SetupRoomArt",
    why = "map art (footsteps, animation swaps)" },
  { line = "1206-1271", keep = false, what = "biome timer, keepsake uses, EnteredBiomes",
    why = "run state and resources" },
  { line = "1273", keep = true, what = "StartRoomPresentation reduced to camera: clamps, LockCamera(hero), HeroStartPoint, zoom, FadeIn",
    why = "camera; entrance functions, music and voice lines are left out" },
  { line = "1275-1276", keep = true, what = "RemoveInputBlock StartRoom",
    why = "input" },
  { line = "1278-1282", keep = false, what = "DistanceTriggers, GlobalRoomInputUnblockedEvents, RunEvents, RunTraitThreads, CheckAutoObjectiveSets",
    why = "RoomEvents and trait threads" },
  { line = "1282, 1305", keep = true, what = "UpdateWeaponMana, RefillMana",
    why = "local hero mana so its stock attacks and casts work" },
  { line = "1285-1287", keep = false, what = "Encounter SpawnDelay wait",
    why = "encounter" },
  { line = "1289-1292", keep = true, what = "ToggleCombatControl(CombatControlsDefaults), ShowCombatUI, CheckDashOverride",
    why = "input: the local hero moves and attacks with stock controls" },
  { line = "1294-1303", keep = false, what = "EncounterStartDistance wait",
    why = "encounter trigger" },
  { line = "1307-1341", keep = false, what = "StartEncounter loop, AllEncountersCompleted, CheckInspectPoints, UnlockRoomExits, PostCombatEvents",
    why = "encounter, exits and RoomEvents" },
}

local SESSION_FLAGS = { "BlockSpawns", "BlockHeroDeath" }

local function heroGuard(state, g, record)
  -- Local damage can never reach the hero: DamageHero is refused as well.
  call(state, g, "SetPlayerInvulnerable", "H2TGuest")
  local session = g.SessionState
  if type(session) == "table" then
    -- The values before the first guard, restored on uninstall.
    if not state.sessionSaved then
      state.sessionSaved = { table = session }
      for _, flag in ipairs(SESSION_FLAGS) do state.sessionSaved[flag] = session[flag] end
    end
    session.BlockSpawns = true -- HandleEnemySpawns waits on this
    session.BlockHeroDeath = true
  end
  local hero = g.CurrentRun and g.CurrentRun.Hero
  if hero and record then state.heroHp, state.heroId = hero.Health, hero.ObjectId end
end

local function camera(state, g, run, room, roomData)
  call(state, g, "SetConfigOption", { Name = "FullscreenEffectGroup", Value = roomData.FullscreenEffectGroup or "Vignette" })
  if not roomData.IgnoreClamps then
    local clamps = roomData.CameraClamps or call(state, g, "GetDefaultClampIds")
    if clamps then call(state, g, "SetCameraClamp", { Ids = clamps, SoftClamp = roomData.SoftClamp }) end
  end
  if room.HeroStartPoint ~= nil then
    call(state, g, "Teleport", { Id = run.Hero.ObjectId, DestinationId = room.HeroStartPoint, OnlyIfDestinationExits = true })
  end
  call(state, g, "LockCamera", { Id = run.Hero.ObjectId, Duration = 0 })
  call(state, g, "AdjustZoom", { Fraction = roomData.ZoomFraction or 1.0 })
  call(state, g, "FadeIn", { Duration = 0.0 })
end

-- Removes an object from the local gameplay registries and makes it unusable.
function Gate.disarm(g, id)
  if type(id) ~= "number" then return end
  if type(g.UseableOff) == "function" then pcall(g.UseableOff, { Id = id }) end
  local map = g.MapState
  if type(map) == "table" then
    for _, name in ipairs({ "ActiveObstacles", "RoomRequiredObjects" }) do
      if type(map[name]) == "table" then map[name][id] = nil end
    end
  end
  if type(g.LootObjects) == "table" then g.LootObjects[id] = nil end
end

-- The digest of the persistent state is taken here the first time.
local digest

-- The StartRoom of a guest. Only the keep=true sections of Gate.START_ROOM.
-- hub: the HubRoomData record when the load took the hub path.
function Gate.startRoom(state, g, run, room, hub)
  state.startRoom = state.startRoom + 1
  state.stepErrors = {}
  local name = hub and (hub.Name or state.following or (room and room.Name)) or (room and room.Name)
  local seq = event(state, ("GuestStartRoom room=%s%s"):format(tostring(name), hub and " hub" or ""))
  if not state.firstStartRoomSeq then state.firstStartRoomSeq = seq end
  if not state.hashBaseline then
    state.hashBaseline, state.hashCurrent = digest(g), nil
    state.hashBaselineSeq = seq
  end
  room = room or {}
  local roomData = hub or (g.RoomData and g.RoomData[room.Name]) or room
  if room.CameraWalls and not hub then call(state, g, "CreateCameraWalls", {}) end
  call(state, g, "AddInputBlock", { Name = "StartRoom" })
  local history = run.RoomHistory
  local first = type(history) ~= "table" or next(history) == nil
  if hub then
    -- SetupHeroObject reads CurrentHubRoom (RoomLogic.lua:1657); a saved
    -- global, so only for the duration of the call.
    local previous = g.CurrentHubRoom
    g.CurrentHubRoom = hub
    call(state, g, "SetupHeroObject", hub)
    g.CurrentHubRoom = previous
    if type(hub.LoadPackages) == "table" then call(state, g, "LoadPackages", { Names = hub.LoadPackages }) end
  else
    call(state, g, "SetupHeroObject", room, first)
    if first then
      call(state, g, "ValidateMaxHealth")
      call(state, g, "ValidateMaxMana")
    end
  end
  call(state, g, "SwitchActiveUnit", { Id = run.Hero.ObjectId })
  heroGuard(state, g, true)
  if g.SessionMapState then g.SessionMapState.DeferredUnitInitialization = nil end
  call(state, g, "DisableRoomTraps")
  if not hub then
    for _, encounter in ipairs(room.Encounters or { room.Encounter }) do
      call(state, g, "LoadSpawnPackages", encounter)
    end
  end
  call(state, g, "FadeOut", { Color = g.Color and g.Color.Black or { 0, 0, 0, 1 }, Duration = 0 })
  if not hub then call(state, g, "SetupRoomArt", run, room) end
  camera(state, g, run, hub and {} or room, roomData)
  call(state, g, "RemoveInputBlock", { Name = "StartRoom" })
  call(state, g, "UpdateWeaponMana")
  call(state, g, "RefillMana")
  call(state, g, "ToggleCombatControl", g.CombatControlsDefaults, true, roomData.Name or name)
  call(state, g, "ShowCombatUI", nil, {})
  if not hub then call(state, g, "CheckDashOverride", room) end
  -- Nothing local stays registered (set up before the gate, or by a stock
  -- helper above).
  local map = g.MapState
  for _, registry in ipairs({ "ActiveObstacles", "RoomRequiredObjects" }) do
    for id in pairs(type(map) == "table" and type(map[registry]) == "table" and map[registry] or {}) do
      if id ~= run.Hero.ObjectId then
        Gate.disarm(g, id)
        state.purged = (state.purged or 0) + 1
      end
    end
  end
  heroGuard(state, g) -- again: stock helpers above may reset hero flags
  state.roomName = name
  -- client/connection.lua sends roomReady (D036) only for a room record that
  -- got here with every Gate.CRITICAL step done, and only for the authority
  -- room instance the record was loaded for (Gate.started).
  local errors = {}
  for _, step in ipairs(Gate.CRITICAL) do
    if state.stepErrors[step] then errors[#errors + 1] = step .. ":" .. state.stepErrors[step] end
  end
  state.stepErrors = nil
  if #errors > 0 then
    room.H2TGuestStarted = false
    state.startFailed = (state.startFailed or 0) + 1
    state.startError = table.concat(errors, " | ")
    event(state, "GuestStartRoom failed " .. state.startError)
  else
    room.H2TGuestStarted = true
    state.startError = nil
    event(state, "GuestStartRoom done")
  end
  Gate.audit(state, g)
end

local function count(state, name)
  state.rejected[name] = (state.rejected[name] or 0) + 1
  if not state.firstReject or not state.firstReject[name] then
    state.firstReject = state.firstReject or {}
    state.firstReject[name] = event(state, "rejected " .. name)
  end
end

-- The stock body, counted (state.body). While the gate is on only the paths
-- of Gate.ALLOWED reach it.
local function stock(state, name, ...)
  state.body[name] = (state.body[name] or 0) + 1
  return state.originals[name](...)
end

local function hubRecord(g, source)
  if type(source) ~= "table" or type(g.HubRoomData) ~= "table" then return nil end
  for key, data in pairs(g.HubRoomData) do
    if data == source then return key end
  end
end

-- Presentation part of SetupObstacle (RunLogic.lua:2289-2336): the object
-- looks as in the stock game, but is not bound to Lua, not registered and
-- not usable.
local function obstacleLook(state, g, obstacle)
  if type(obstacle) ~= "table" or type(obstacle.ObjectId) ~= "number" then return end
  local id = obstacle.ObjectId
  if obstacle.SetupGameStateRequirements ~= nil and type(g.IsGameStateEligible) == "function" then
    local ok, eligible = pcall(g.IsGameStateEligible, obstacle, obstacle.SetupGameStateRequirements)
    if ok and not eligible then
      if obstacle.DestroyIfNotSetup then call(state, g, "Destroy", { Id = id }) end
      return
    end
  end
  if obstacle.Activate then call(state, g, "Activate", { Id = id, TriggerOnSpawn = false }) end
  if obstacle.ActivateIds ~= nil then call(state, g, "Activate", { Ids = obstacle.ActivateIds }) end
  if obstacle.GrannyTexture ~= nil then
    call(state, g, "SetThingProperty", { Property = "GrannyTexture", Value = obstacle.GrannyTexture, DestinationId = id })
  end
  if obstacle.Animation ~= nil then call(state, g, "SetAnimation", { DestinationId = id, Name = obstacle.Animation }) end
  Gate.disarm(g, id)
end

local route = {}

function route.StartRoom(state, g, run, room)
  return Gate.startRoom(state, g, run, room)
end

function route.RestoreUnlockRoomExits(state, g, run, room)
  count(state, "RestoreUnlockRoomExits")
  return Gate.startRoom(state, g, run, room)
end

function route.DeathAreaRoomTransition(state, g, source)
  count(state, "DeathAreaRoomTransition")
  local hub = setmetatable({ Name = hubRecord(g, source) }, { __index = type(source) == "table" and source or {} })
  return Gate.startRoom(state, g, g.CurrentRun, g.CurrentRun and g.CurrentRun.CurrentRoom, hub)
end

function route.RunEventsGeneric(state, g, events, source, ...)
  -- EventLogic.lua:23-25: no events, nothing runs (the D039 door table's OnUsed).
  if events == nil then return end
  local run = g.CurrentRun
  if type(g.HeroData) == "table" and events ~= nil and events == g.HeroData.SetupEvents
    and run and source == run.Hero then
    return stock(state, "RunEventsGeneric", events, source, ...)
  end
  local hub = hubRecord(g, source)
  if hub and events ~= nil and events == source.OnLoadEvents then
    -- The hub load path (RoomLogic.lua:250-251): StartDeathLoop and the other
    -- hub entries are refused as a whole; the guest sets the hub up instead.
    local names = {}
    for _, item in ipairs(events) do names[#names + 1] = tostring(item.FunctionName) end
    count(state, "HubOnLoadEvents")
    event(state, ("refused hub OnLoadEvents %s: %s"):format(hub, table.concat(names, ",")))
    local hubData = setmetatable({ Name = hub }, { __index = source })
    return Gate.startRoom(state, g, run, run and run.CurrentRoom, hubData)
  end
  count(state, "RunEventsGeneric")
end

function route.SetupObstacle(state, g, obstacle)
  count(state, "SetupObstacle")
  obstacleLook(state, g, obstacle)
end

-- Stock OnPreThingCreation (RoomLogic.lua:140) migrates GameState on every
-- map load (PatchLogic.lua: caches, Patched* flags, meta upgrade layout).
-- Only the bootstrap of this process may do that; after the first guest
-- StartRoom the state is the session baseline and stays as it is.
function route.DoPatches(state, g, ...)
  if not state.hashBaseline then return stock(state, "DoPatches", ...) end
  count(state, "DoPatches")
end

-- SetConfigOption: only Gate.CONFIG_RUNTIME names reach the engine.
function Gate.runtimeOption(name, g)
  if type(name) ~= "string" then return false end
  if Gate.CONFIG_RUNTIME[name] == true or name:sub(1, #Gate.CONFIG_RUNTIME_PREFIX) == Gate.CONFIG_RUNTIME_PREFIX then
    return true
  end
  for _, default in ipairs(type(g) == "table" and Gate.runtimeDefaults(g) or {}) do
    if default == name then return true end
  end
  return false
end

-- D044 (hack/aim.lua): an H2T session holds stock UseMouse false in memory so
-- stock never aims at the system cursor. Only that value passes (counted in
-- gateConfig as UseMouse); UseMouse true stays a refused player setting.
-- No stock script saves the config; live, GlobalSettingsWin.sjson kept its
-- hash across runs and a normal close (docs/bots.md "实机记录：D044").
function Gate.runtimeValue(name, value)
  return name == "UseMouse" and value == false
end

function route.SetConfigOption(state, g, args, ...)
  local name = type(args) == "table" and args.Name or nil
  if Gate.runtimeOption(name, g) or Gate.runtimeValue(name, type(args) == "table" and args.Value) then
    state.config[name] = (state.config[name] or 0) + 1
    return state.originals.SetConfigOption(args, ...)
  end
  count(state, "SetConfigOption")
  local key = tostring(name):gsub("[%s=,]", "_"):sub(1, 40)
  state.configRefused[key] = (state.configRefused[key] or 0) + 1
end

local function gameplayObject(g, args)
  if type(args) ~= "table" then return false end
  if args.AttachedTable ~= nil then return true end
  for _, data in ipairs({ "ConsumableData", "LootData" }) do
    if type(g[data]) == "table" and type(args.Name) == "string" and type(g[data][args.Name]) == "table" then return true end
  end
  return false
end

-- Hides a local gameplay Thing at once; an obstacle is destroyed on the next
-- scheduler step (the stock caller still uses the id in this one). A unit
-- (a stock summon) stays hidden: its Lua threads may still address it.
local function hideLocal(state, g, id, name, unit)
  if type(id) ~= "number" or id <= 0 then return end
  state.localSpawned[id] = { name = tostring(name), unit = unit }
  pcall(g.SetAlpha, { Id = id, Fraction = 0, Duration = 0 })
  pcall(g.UseableOff, { Id = id })
  pcall(g.SetThingProperty, { DestinationId = id, Property = "StopsUnits", Value = false })
  pcall(g.SetThingProperty, { DestinationId = id, Property = "StopsProjectiles", Value = false })
  state.spawns.hidden = state.spawns.hidden + 1
  if unit or type(g.Destroy) ~= "function" then return end
  local function destroy()
    if type(g.IdExists) ~= "function" or g.IdExists({ Id = id }) then pcall(g.Destroy, { Id = id }) end
    state.localSpawned[id] = nil
    state.spawns.destroyed = state.spawns.destroyed + 1
  end
  if type(g.thread) == "function" and type(g.wait) == "function" then
    pcall(g.thread, function() g.wait(0.02); destroy() end)
  else
    destroy()
  end
end

-- Gate.SPAWN_WATCH: a view spawn (H2TView) and a presentation spawn pass;
-- a local gameplay spawn is counted and hidden.
local function watchSpawn(state, g, name, args, ...)
  local original = state.originals[name]
  if type(args) == "table" and args.H2TView then
    args.H2TView = nil
    state.spawns.view = state.spawns.view + 1
    return original(args, ...)
  end
  local unit = name == "SpawnUnit"
  if not unit and not gameplayObject(g, args) then
    state.spawns.passed = state.spawns.passed + 1
    return original(args, ...)
  end
  local id = original(args, ...)
  count(state, name)
  hideLocal(state, g, id, type(args) == "table" and args.Name, unit)
  return id
end

function route.SpawnObstacle(state, g, ...) return watchSpawn(state, g, "SpawnObstacle", ...) end
function route.SpawnUnit(state, g, ...) return watchSpawn(state, g, "SpawnUnit", ...) end

function route.LoadMap(state, g, args)
  -- Map changes come from Gate.follow only (it calls the stock body itself).
  count(state, "LoadMap")
  local name = type(args) == "table" and tostring(args.Name) or "?"
  state.refusedLoads[#state.refusedLoads + 1] = name
  if #state.refusedLoads > 8 then table.remove(state.refusedLoads, 1) end
end

-- Entries refused with a side step: the unit or object stays inert.
local refuse = {
  SetupUnit = function(state, g, unit)
    if type(unit) == "table" then Gate.disarm(g, unit.ObjectId) end
  end,
  -- D039: the local door use stays refused (no local LeaveRoom); the door id
  -- becomes an exit vote start sent to the authority through the same
  -- function as the CLI and the prompt (Client:exitVote, set by reload.lua as
  -- state.exitVoteFromDoor). The gateInteract count above is unchanged.
  AttemptUseDoor = function(state, g, door)
    Gate.exitVoteFromDoor(state, type(door) == "table" and door.ObjectId or nil)
  end,
}

-- D039: a local door use (the refused AttemptUseDoor above, or the door
-- table hack/puppet.lua binds to an unlocked exit) becomes an exit vote start
-- through state.exitVoteFromDoor (Client:exitVote, the CLI's function).
function Gate.exitVoteFromDoor(state, id)
  Gate.migrate(state)
  local counts = state.exitFromDoor
  counts.uses = counts.uses + 1
  local send = state.exitVoteFromDoor
  if type(id) ~= "number" or type(send) ~= "function" then
    counts.failed, counts.last = counts.failed + 1, type(send) ~= "function" and "no client" or "no door id"
    return nil, counts.last
  end
  local sent, reason = send("start", id)
  if sent then counts.sent, counts.last = counts.sent + 1, "start door=" .. id
  else counts.failed, counts.last = counts.failed + 1, tostring(reason) end
  return sent, reason
end

-- original stays in the closure: a wrapper someone retained (a coroutine,
-- another mod's upvalue) still reaches the stock body after Gate.uninstall
-- cleared state.originals.
local function wrap(state, g, name, original)
  local routed = route[name]
  local extra = refuse[name]
  return function(...)
    if not state.installed then
      state.stock[name] = (state.stock[name] or 0) + 1
      local args = ...
      if type(args) == "table" and (name == "SpawnObstacle" or name == "SpawnUnit") then args.H2TView = nil end
      return original(...)
    end
    if routed then return routed(state, g, ...) end
    count(state, name)
    if extra then pcall(extra, state, g, ...) end
    return nil
  end
end

local function targets()
  local names, seen = {}, {}
  for _, list in ipairs({ Gate.ROUTED, Gate.REJECT, Gate.LOAD_REJECT, Gate.PLATFORM, Gate.INTERACT, Gate.PERSIST,
    Gate.LOCAL_SPAWN }) do
    for _, name in ipairs(list) do
      if not seen[name] then names[#names + 1], seen[name] = name, true end
    end
  end
  return names
end

-- Idempotent: wraps every target the game defines and is not wrapped yet. A
-- stock script that defines (or redefines) a target later is wrapped on the
-- next call. `where` names the import or caller for the order evidence.
function Gate.install(state, g, where)
  Gate.migrate(state)
  state.installed = true
  for _, name in ipairs(targets()) do
    local current = g[name]
    if type(current) == "function" and current ~= state.wrappers[name] then
      state.originals[name] = current
      state.wrappers[name] = wrap(state, g, name, current)
      g[name] = state.wrappers[name]
      local seq = event(state, ("installed %s via %s"):format(name, tostring(where)))
      -- The first installation is the audit point; a hot reload reinstalls.
      if name == "StartRoom" and not state.startRoomInstalledSeq then state.startRoomInstalledSeq = seq end
    end
  end
  -- A reinstall (hot reload) after a guest room started keeps the hero guarded.
  if state.startRoom > 0 and g.CurrentRun and g.CurrentRun.Hero and g.CurrentRun.Hero.InvulnerableFlags then
    heroGuard(state, g)
  end
end

-- Restores every original this state replaced and the session flags the
-- gate set. A function the game has since redefined is left alone.
function Gate.uninstall(state, g)
  state.installed = false
  for name, wrapper in pairs(state.wrappers) do
    if g[name] == wrapper then g[name] = state.originals[name] end
    state.wrappers[name], state.originals[name] = nil, nil
  end
  if state.heroId and type(g.SetPlayerVulnerable) == "function" then pcall(g.SetPlayerVulnerable, "H2TGuest") end
  local saved = state.sessionSaved
  if saved and saved.table == g.SessionState then
    for _, flag in ipairs(SESSION_FLAGS) do saved.table[flag] = saved[flag] end
  end
  state.sessionSaved = nil
  event(state, "uninstalled")
end

-- The minimal room record of a followed map: what LoadMap, the stock load
-- path (LoadCurrentRoomResources, SetupHeroObject) and Gate.startRoom read.
-- No run counter, no RNG, no encounter or reward choice.
function Gate.minimalRoom(g, name)
  local data = type(g.RoomData) == "table" and g.RoomData[name]
  local hub = type(g.HubRoomData) == "table" and g.HubRoomData[name]
  if type(data) ~= "table" and type(hub) ~= "table" then return nil end
  local room = { Name = name, Flipped = false, H2TGuestView = true,
    -- Stock load helpers read room.Encounter.Name; no EncounterData has this name.
    Encounter = { Name = "H2TGuestView" } }
  if type(data) == "table" then
    room.CameraWalls, room.HeroUnitName, room.HeroStartPoint = data.CameraWalls, data.HeroUnitName, data.HeroStartPoint
  end
  return room
end

-- Seconds a follow may load before it counts as failed (audit B #9). Below
-- the room-entry barrier's 30 s, so a retry can still make the same room.
-- config.followTimeout.
Gate.FOLLOW_TIMEOUT = 20

function Gate.followTimeout(value)
  if type(value) == "number" and value == value and value > 0 and value < math.huge then return value end
  return Gate.FOLLOW_TIMEOUT
end

-- Follows the authority to another map: a minimal room record becomes
-- CurrentRoom, then the stock LoadMap runs; OnAnyLoad leads to Gate.startRoom
-- as usual. Returns the follow state ("loading" while the load runs).
-- now: the caller's clock (seconds), for the follow timeout (Gate.watchFollow).
function Gate.follow(state, g, name, now)
  if state.following then return "loading" end
  if not state.installed then return "gate off" end
  Gate.migrate(state) -- a state from an earlier release (hot reload)
  local run = g.CurrentRun
  -- Already there: the record of this gate's own follow, not yet bound to an
  -- authority room instance (the view binds it, Gate.bind). A bound record
  -- or a stock one is loaded again: a new instance of the same map needs a
  -- fresh local load and GuestStartRoom (D036, R2).
  if type(run) == "table" and state.roomName == name and type(run.CurrentRoom) == "table"
    and run.CurrentRoom.Name == name and run.CurrentRoom.H2TGuestView == true and run.CurrentRoom.H2TGuestInst == nil
    and not run.CurrentRoom.H2TFollowTimedOut then
    state.alreadyThere = (state.alreadyThere or 0) + 1
    return "already"
  end
  local room = Gate.minimalRoom(g, name)
  local load = state.originals.LoadMap or g.LoadMap
  if not room or type(run) ~= "table" or type(load) ~= "function" or type(g.thread) ~= "function" then
    state.followError = "cannot follow to " .. tostring(name)
    return state.followError
  end
  local previous = run.CurrentRoom
  state.following, state.follows = name, state.follows + 1
  -- This follow's token: a load that returns after its timeout (a newer
  -- follow may be running) changes nothing.
  local token = state.follows
  state.followToken, state.followRoom = token, room
  state.followStartedAt = type(now) == "number" and now or nil
  event(state, "follow LoadMap " .. name)
  run.CurrentRoom = room
  local started, err = pcall(g.thread, function()
    state.body.LoadMap = (state.body.LoadMap or 0) + 1
    local ok, err = pcall(load, { Name = name })
    if state.followToken ~= token then
      state.lateLoads = (state.lateLoads or 0) + 1
      return
    end
    if not ok then
      state.followError = tostring(err)
      if run.CurrentRoom == room then run.CurrentRoom = previous end
      pcall(g.RemoveInputBlock, { Name = "LoadMap" })
    end
    state.following, state.followToken, state.followRoom = nil, nil, nil
  end)
  if not started then
    state.followError, state.following, state.followToken, state.followRoom = tostring(err), nil, nil, nil
    if run.CurrentRoom == room then run.CurrentRoom = previous end
    return state.followError
  end
  return "loading"
end

-- Per frame before the view update (audit B #9): a follow still loading after
-- timeout seconds failed. It is counted and reported (gateFollow timeouts=,
-- lastTimeout=, the event log), `following` ends, and its room record counts
-- as stale (Gate.stale), so the view asks for a fresh follow of the newest
-- authority room on its next update. Returns true when it timed out now.
function Gate.watchFollow(state, g, now, timeout)
  if not state.following or type(now) ~= "number" then return false end
  if not state.followStartedAt then state.followStartedAt = now end -- a follow from an earlier release
  local limit = Gate.followTimeout(timeout)
  if now - state.followStartedAt < limit then return false end
  local name, room = state.following, state.followRoom
  state.followTimeouts = (state.followTimeouts or 0) + 1
  state.followError = ("timeout %s after %.1fs"):format(tostring(name), now - state.followStartedAt)
  state.lastTimeout = { name = name, at = now, seconds = now - state.followStartedAt }
  state.following, state.followToken, state.followRoom = nil, nil, nil
  if type(room) == "table" then room.H2TFollowTimedOut = true end
  pcall(g.RemoveInputBlock, { Name = "LoadMap" })
  event(state, "follow timeout " .. tostring(name))
  if state.report then pcall(state.report, "follow timeout " .. tostring(name) .. " after " .. limit .. "s") end
  return true
end

-- The view binds the record of a follow it asked for to the authority room
-- instance (and stream) it asked for. Only a record of Gate.follow that is
-- not bound yet.
function Gate.bind(g, name, inst, stream)
  local run = type(g) == "table" and g.CurrentRun
  local room = type(run) == "table" and run.CurrentRoom
  if type(room) ~= "table" or room.Name ~= name or room.H2TGuestView ~= true or room.H2TGuestInst ~= nil then return false end
  room.H2TGuestInst, room.H2TGuestStream = inst, stream
  return true
end

-- True once the local current room record is map `name`, was loaded for the
-- authority room instance `inst` of stream `stream` (Gate.bind) and its
-- GuestStartRoom finished with every Gate.CRITICAL step (the room-entry
-- barrier's roomReady waits for this).
function Gate.started(g, name, inst, stream)
  local run = type(g) == "table" and g.CurrentRun
  local room = type(run) == "table" and run.CurrentRoom
  return type(room) == "table" and room.Name == name and room.H2TGuestStarted == true
    and room.H2TGuestInst ~= nil and room.H2TGuestInst == inst and room.H2TGuestStream == stream
end

-- The local record no longer fits the authority room `inst` of `stream`: a
-- record the gate started (H2TGuestStarted set, so the gate is on) that is
-- not bound to it. The view then asks for a follow of the same map.
function Gate.stale(g, name, inst, stream)
  local run = type(g) == "table" and g.CurrentRun
  local room = type(run) == "table" and run.CurrentRoom
  -- A follow that timed out before its GuestStartRoom finished: load again.
  if type(room) == "table" and room.Name == name and room.H2TFollowTimedOut and room.H2TGuestStarted ~= true then
    return true
  end
  if type(room) ~= "table" or room.Name ~= name or room.H2TGuestStarted == nil then return false end
  if room.H2TGuestView == true and room.H2TGuestInst == nil then return false end -- the view binds it
  return room.H2TGuestInst ~= inst or room.H2TGuestStream ~= stream
end

-- Local registries that must hold no unit: no local enemy, no puppet.
function Gate.registries(g)
  local result = {}
  for _, name in ipairs({ "ActiveEnemies", "RequiredKillEnemies" }) do
    local ids = {}
    for id in pairs(type(g[name]) == "table" and g[name] or {}) do ids[#ids + 1] = id end
    table.sort(ids)
    result[name] = ids
  end
  local map = g.MapState
  for _, name in ipairs({ "RoomRequiredObjects", "ActiveObstacles" }) do
    local ids = {}
    for id in pairs(type(map) == "table" and type(map[name]) == "table" and map[name] or {}) do ids[#ids + 1] = id end
    table.sort(ids, function(a, b) return tostring(a) < tostring(b) end)
    result[name] = ids
  end
  return result
end

-- ------------------------------------------------------ persistent state ----

-- 32-bit polynomial hash over a canonical walk: keys sorted by type and
-- value, cycles and shared tables by first-visit index, functions and
-- userdata by type only.
local function mix(h, text)
  for i = 1, #text do h = (h * 31 + text:byte(i)) % 4294967296 end
  return h
end

local function atom(value)
  local kind = type(value)
  if kind == "string" then return "s" .. #value .. ":" .. value end
  if kind == "number" then return "n" .. string.format("%.17g", value) end
  if kind == "boolean" then return value and "T" or "F" end
  if kind == "nil" then return "N" end
  return kind:sub(1, 1)
end

local function keyOrder(a, b)
  local ta, tb = type(a), type(b)
  if ta ~= tb then return ta < tb end
  if ta == "number" or ta == "string" then return a < b end
  if ta == "boolean" then return (a and 1 or 0) < (b and 1 or 0) end
  return false
end

local function walk(value, h, seen)
  if type(value) ~= "table" then return mix(h, atom(value)) end
  if seen[value] then return mix(h, "r" .. seen[value]) end
  seen.n = seen.n + 1
  seen[value] = seen.n
  local keys = {}
  for key in pairs(value) do keys[#keys + 1] = key end
  table.sort(keys, keyOrder)
  h = mix(h, "{")
  for _, key in ipairs(keys) do
    h = walk(key, h, seen)
    h = walk(value[key], h, seen)
  end
  return mix(h, "}")
end

function Gate.hash(value)
  return walk(value, 7, { n = 0 })
end

-- Digest of every saved table, per first-level key (so a difference names
-- the key), minus Gate.HASH_EXCEPTIONS.
digest = function(g)
  local parts = {}
  for _, name in ipairs(Gate.SAVED) do
    if not Gate.HASH_EXCEPTIONS[name] then
      local value = g[name]
      if type(value) == "table" then
        parts[name] = "table"
        for key, child in pairs(value) do
          local path = name .. "." .. tostring(key)
          if not Gate.HASH_EXCEPTIONS[path] then parts[path] = Gate.hash(child) end
        end
      else
        parts[name] = Gate.hash(value)
      end
    end
  end
  return parts
end
Gate.digest = digest

-- Compares the persistent state with the baseline of the first guest
-- StartRoom. Returns the sorted list of differing paths.
function Gate.audit(state, g)
  if not state.hashBaseline then return nil end
  local started = os.clock()
  local current = digest(g)
  local diff = {}
  for path, value in pairs(current) do
    if state.hashBaseline[path] ~= value then diff[#diff + 1] = path end
  end
  for path in pairs(state.hashBaseline) do
    if current[path] == nil then diff[#diff + 1] = path end
  end
  table.sort(diff)
  state.hashCurrent, state.hashDiff = current, diff
  state.audits = (state.audits or 0) + 1
  state.auditMs = (os.clock() - started) * 1000
  return diff
end

local function total(parts)
  local paths = {}
  for path in pairs(parts or {}) do paths[#paths + 1] = path end
  table.sort(paths)
  local h = 7
  for _, path in ipairs(paths) do h = mix(mix(h, path), tostring(parts[path])) end
  return ("%08x"):format(h), #paths
end

local function counts(state, names, field)
  local out = {}
  for _, name in ipairs(names) do out[#out + 1] = ("%s=%d"):format(name, state[field][name] or 0) end
  return table.concat(out, " ")
end

-- Refusals over a list of entry names (each name counted once).
function Gate.total(state, names)
  local n = 0
  for _, name in ipairs(names) do n = n + ((state.rejected or {})[name] or 0) end
  return n
end

function Gate.lines(state, g, lines)
  Gate.migrate(state)
  local rejected = {}
  for _, name in ipairs(Gate.REJECT) do rejected[#rejected + 1] = name end
  rejected[#rejected + 1] = "RestoreUnlockRoomExits"
  lines[#lines + 1] = "gate installed=" .. tostring(state.installed) .. " startRoom=" .. state.startRoom
    .. " startRoomInstalledSeq=" .. tostring(state.startRoomInstalledSeq)
    .. " firstStartRoomSeq=" .. tostring(state.firstStartRoomSeq)
    .. " installedBeforeStartRoom=" .. tostring(state.startRoomInstalledSeq ~= nil
      and (state.firstStartRoomSeq == nil or state.startRoomInstalledSeq < state.firstStartRoomSeq)
      and (state.stock.StartRoom or 0) == 0)
  lines[#lines + 1] = ("gateHero id=%s hpAtStart=%s"):format(tostring(state.heroId), tostring(state.heroHp))
  local last = state.lastTimeout
  lines[#lines + 1] = ("gateFollow follows=%d following=%s already=%d error=%s timeouts=%d lastTimeout=%s lateLoads=%d"):format(
    state.follows, tostring(state.following), state.alreadyThere or 0, tostring(state.followError):gsub("%s", "_"),
    state.followTimeouts or 0, last and ("%s@%.3f/%.1fs"):format(tostring(last.name), last.at, last.seconds) or "none",
    state.lateLoads or 0)
  lines[#lines + 1] = "gateRejected " .. counts(state, rejected, "rejected")
  local loadPath = { "HubOnLoadEvents", "DeathAreaRoomTransition", "RunEventsGeneric", "SetupObstacle", "LoadMap", "DoPatches" }
  for _, name in ipairs(Gate.LOAD_REJECT) do loadPath[#loadPath + 1] = name end
  lines[#lines + 1] = "gateLoadPath " .. counts(state, loadPath, "rejected")
    .. " purged=" .. (state.purged or 0)
    .. " refusedMaps=" .. (#state.refusedLoads > 0 and table.concat(state.refusedLoads, ",") or "none")
  lines[#lines + 1] = "gatePlatform " .. counts(state, Gate.PLATFORM, "rejected")
    .. " total=" .. Gate.total(state, Gate.PLATFORM)
  -- D040: attempts refused (the stock body never ran); total must stay 0 in
  -- a guest session that only presents (an attempt is refused, never written).
  lines[#lines + 1] = "gatePersist " .. counts(state, Gate.PERSIST, "rejected")
    .. " total=" .. Gate.total(state, Gate.PERSIST)
  local config, refusedConfig = {}, {}
  for name, n in pairs(state.config or {}) do config[#config + 1] = name .. ":" .. n end
  for name, n in pairs(state.configRefused or {}) do refusedConfig[#refusedConfig + 1] = name .. ":" .. n end
  table.sort(config); table.sort(refusedConfig)
  lines[#lines + 1] = ("gateConfig runtime=%s refused=%s"):format(#config > 0 and table.concat(config, ",") or "none",
    #refusedConfig > 0 and table.concat(refusedConfig, ",") or "none")
  local live = {}
  for id, spawn in pairs(state.localSpawned or {}) do live[#live + 1] = id .. ":" .. spawn.name end
  table.sort(live)
  local spawns = state.spawns or {}
  lines[#lines + 1] = ("gateLocal %s view=%d passed=%d hidden=%d destroyed=%d hiddenLive=%s"):format(
    counts(state, Gate.LOCAL_SPAWN, "rejected") .. " " .. counts(state, Gate.SPAWN_WATCH, "rejected"),
    spawns.view or 0, spawns.passed or 0, spawns.hidden or 0, spawns.destroyed or 0,
    #live > 0 and table.concat(live, ",") or "none")
  lines[#lines + 1] = ("gateStart failed=%d error=%s migrated=%d"):format(state.startFailed or 0,
    state.startError and tostring(state.startError):gsub("%s", "_") or "none", state.migrated or 0)
  lines[#lines + 1] = "gateInteract " .. counts(state, Gate.INTERACT, "rejected")
  local fromDoor = state.exitFromDoor
  lines[#lines + 1] = ("gateExitVote exitVoteFromDoor=%d sent=%d failed=%d last=%s"):format(fromDoor.uses, fromDoor.sent,
    fromDoor.failed, fromDoor.last and (tostring(fromDoor.last):gsub("%s", "_")) or "none")
  -- Stock bodies run through the gate (while on: only Gate.ALLOWED paths).
  local bodies = {}
  for name, n in pairs(state.body) do bodies[#bodies + 1] = ("%s=%d"):format(name, n) end
  table.sort(bodies)
  lines[#lines + 1] = "gateBody " .. (#bodies > 0 and table.concat(bodies, " ") or "none")
  lines[#lines + 1] = "gateStock " .. counts(state, rejected, "stock")
  local session = g.SessionState
  lines[#lines + 1] = ("gateSession BlockSpawns=%s BlockHeroDeath=%s"):format(
    tostring(type(session) == "table" and session.BlockSpawns), tostring(type(session) == "table" and session.BlockHeroDeath))
  local base, paths = total(state.hashBaseline)
  local current = state.hashCurrent and total(state.hashCurrent) or "none"
  local diff = state.hashDiff or {}
  -- D040: a diagnostic of the in-memory saved tables (the local hero runs stock
  -- code that writes them); persistence is gatePersist and the file hashes.
  lines[#lines + 1] = ("gateHash baseline=%s current=%s paths=%d equal=%s audits=%d ms=%.1f diff=%s role=diagnostic"):format(
    state.hashBaseline and base or "none", current, state.hashBaseline and paths or 0,
    tostring(state.hashBaseline ~= nil and state.hashCurrent ~= nil and #diff == 0), state.audits or 0,
    state.auditMs or 0, #diff > 0 and table.concat(diff, ",", 1, math.min(#diff, 20)) or "none")
  local registries = Gate.registries(g)
  for _, name in ipairs({ "ActiveEnemies", "RequiredKillEnemies", "RoomRequiredObjects", "ActiveObstacles" }) do
    local ids = {}
    for _, id in ipairs(registries[name]) do ids[#ids + 1] = tostring(id) end
    lines[#lines + 1] = ("registry %s count=%d ids=%s"):format(name, #ids, #ids > 0 and table.concat(ids, ",") or "none")
  end
  local failures = {}
  for name, reason in pairs(state.failures) do failures[#failures + 1] = name .. ":" .. reason end
  table.sort(failures)
  if #failures > 0 then lines[#lines + 1] = "gateStepFailures " .. table.concat(failures, " | ") end
  for _, line in ipairs(state.log) do lines[#lines + 1] = "gateLog " .. line end
end

return Gate
