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
--     Gate.PLATFORM and Gate.INTERACT: while the gate is on each call is
--     refused (the stock body never runs) and counted;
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

-- Engine entries that reach Steam or the profile (found by listing every
-- capitalized call of Content/Scripts that no script defines).
Gate.PLATFORM = {
  "UnlockAchievement", -- engine; AchievementLogic.lua:23, 50
  "SetRichPresence", -- engine; RoomLogic.lua:1092-1093, DeathLoopLogic.lua:356-357, 413-414, 469-470
  "SendProgressionEvents", -- engine; RunLogic.lua:1969 (run end statistics)
  "SaveProfile", -- engine; Debug.lua:646
  "LoadCheckpoint", -- engine; Debug.lua:20
}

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
  "SetupObstacle", "LoadMap", "DoPatches" }

-- Stock bodies the gate calls while it is on. Everything else stays at 0.
Gate.ALLOWED = {
  LoadMap = "Gate.follow only",
  RunEventsGeneric = "HeroData.SetupEvents of the local hero (SetupHeroObject, RoomLogic.lua:1748)",
  DoPatches = "process bootstrap only: before the first guest StartRoom (the digest baseline)",
}

-- Persistent state the guest must leave unchanged: GameState and every table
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
    startRoom = 0, steps = {}, failures = {}, log = {}, follows = 0, refusedLoads = {} }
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
-- is recorded and the remaining steps still run.
local function call(state, g, name, ...)
  local fn = g[name]
  if type(fn) ~= "function" then
    state.failures[name] = "missing"
    return
  end
  local ok, result = pcall(fn, ...)
  if not ok then
    state.failures[name] = tostring(result):gsub("%c", " "):sub(1, 160)
    return
  end
  return result
end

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
  -- got here: Gate.follow creates a fresh record for every load.
  room.H2TGuestStarted = true
  event(state, "GuestStartRoom done")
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
}

local function wrap(state, g, name)
  local routed = route[name]
  local extra = refuse[name]
  return function(...)
    if not state.installed then
      state.stock[name] = (state.stock[name] or 0) + 1
      return stock(state, name, ...)
    end
    if routed then return routed(state, g, ...) end
    count(state, name)
    if extra then pcall(extra, state, g, ...) end
    return nil
  end
end

local function targets()
  local names = {}
  for _, list in ipairs({ Gate.ROUTED, Gate.REJECT, Gate.LOAD_REJECT, Gate.PLATFORM, Gate.INTERACT }) do
    for _, name in ipairs(list) do names[#names + 1] = name end
  end
  return names
end

-- Idempotent: wraps every target the game defines and is not wrapped yet. A
-- stock script that defines (or redefines) a target later is wrapped on the
-- next call. `where` names the import or caller for the order evidence.
function Gate.install(state, g, where)
  state.installed = true
  for _, name in ipairs(targets()) do
    local current = g[name]
    if type(current) == "function" and current ~= state.wrappers[name] then
      state.originals[name] = current
      state.wrappers[name] = wrap(state, g, name)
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

-- Follows the authority to another map: a minimal room record becomes
-- CurrentRoom, then the stock LoadMap runs; OnAnyLoad leads to Gate.startRoom
-- as usual. Returns the follow state ("loading" while the load runs).
function Gate.follow(state, g, name)
  if state.following then return "loading" end
  if not state.installed then return "gate off" end
  local run = g.CurrentRun
  if type(run) == "table" and state.roomName == name and type(run.CurrentRoom) == "table"
    and run.CurrentRoom.Name == name then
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
  run.CurrentRoom = room
  state.following, state.follows = name, state.follows + 1
  event(state, "follow LoadMap " .. name)
  g.thread(function()
    state.body.LoadMap = (state.body.LoadMap or 0) + 1
    local ok, err = pcall(load, { Name = name })
    if not ok then
      state.followError = tostring(err)
      if run.CurrentRoom == room then run.CurrentRoom = previous end
      pcall(g.RemoveInputBlock, { Name = "LoadMap" })
    end
    state.following = nil
  end)
  return "loading"
end

-- True once the local current room record is map `name` and GuestStartRoom
-- finished for it (the room-entry barrier's roomReady waits for this).
function Gate.started(g, name)
  local run = type(g) == "table" and g.CurrentRun
  local room = type(run) == "table" and run.CurrentRoom
  return type(room) == "table" and room.Name == name and room.H2TGuestStarted == true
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

function Gate.lines(state, g, lines)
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
  lines[#lines + 1] = ("gateFollow follows=%d following=%s already=%d error=%s"):format(state.follows,
    tostring(state.following), state.alreadyThere or 0, tostring(state.followError))
  lines[#lines + 1] = "gateRejected " .. counts(state, rejected, "rejected")
  local loadPath = { "HubOnLoadEvents", "DeathAreaRoomTransition", "RunEventsGeneric", "SetupObstacle", "LoadMap", "DoPatches" }
  for _, name in ipairs(Gate.LOAD_REJECT) do loadPath[#loadPath + 1] = name end
  lines[#lines + 1] = "gateLoadPath " .. counts(state, loadPath, "rejected")
    .. " purged=" .. (state.purged or 0)
    .. " refusedMaps=" .. (#state.refusedLoads > 0 and table.concat(state.refusedLoads, ",") or "none")
  lines[#lines + 1] = "gatePlatform " .. counts(state, Gate.PLATFORM, "rejected")
  lines[#lines + 1] = "gateInteract " .. counts(state, Gate.INTERACT, "rejected")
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
  lines[#lines + 1] = ("gateHash baseline=%s current=%s paths=%d equal=%s audits=%d ms=%.1f diff=%s"):format(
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
