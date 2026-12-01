-- Guest view: default-deny gate for the local simulation of a play client.
--
-- A guest window only presents the authority's world. Its own copy of the
-- stock room must not start encounters, grant rewards, unlock exits or write
-- saves. With config.guestView on a play client this module
--   * replaces StartRoom as a whole with GuestStartRoom below: only the map,
--     the local hero host, the camera and the input are initialized;
--   * wraps the stock entry points in REJECT: while the gate is on each call
--     is refused (the stock body never runs) and counted;
--   * restores every original function on uninstall (guest view off, hot
--     reload).
-- Every wrapper is installed as soon as the stock script defines its target
-- (Gate.install is idempotent and also runs after each script import), so the
-- StartRoom replacement is in place before OnAnyLoad first calls StartRoom.

local Gate = {}

-- Entry points the guest refuses. The first seven are the lead review list;
-- the rest were found while reviewing StartRoom/OnAnyLoad and the save path.
Gate.REJECT = {
  "StartEncounter", -- marks encounters in progress, runs encounter events, unlocks exits
  "SetupUnit", -- registers units in ActiveEnemies/RequiredKillEnemies and starts AI; puppets never call it
  "Kill", -- death path: drops, money, on-death weapons, RequiredKill bookkeeping
  "SpawnRoomReward", -- creates boons/consumables and registers required pickups
  "UnlockRoomExits", -- sets ExitsUnlocked, RequestSave and ValidateCheckpoint
  "RequestSave", -- Lua save request (RunLogic.lua)
  "SaveCheckpoint", -- engine save
  -- Found in review:
  "Save", -- SaveLogic.lua: builds the save table from globals
  "ValidateCheckpoint", -- engine checkpoint validity flag used by the save path
  "SetupPreActivatedEnemies", -- map-placed units would be SetupUnit'ed (RoomLogic.lua:1635)
  "LeaveRoom", -- door use: run history, next room creation and LoadMap
  "DamageHero", -- the local hero is a prediction host and never takes local damage
}

-- OnAnyLoad calls RestoreUnlockRoomExits instead of StartRoom when the room
-- already has its exits unlocked. In a guest both lead to GuestStartRoom.
Gate.ROUTED = { "StartRoom", "RestoreUnlockRoomExits" }

function Gate.new()
  return { installed = false, originals = {}, wrappers = {}, rejected = {}, stock = {}, seq = 0,
    startRoom = 0, steps = {}, failures = {}, log = {} }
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

local function heroGuard(state, g, record)
  -- Local damage can never reach the hero: DamageHero is refused as well.
  call(state, g, "SetPlayerInvulnerable", "H2TGuest")
  if type(g.SessionState) == "table" then
    g.SessionState.BlockSpawns = true -- HandleEnemySpawns waits on this
    g.SessionState.BlockHeroDeath = true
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

-- The StartRoom of a guest. Only the keep=true sections of Gate.START_ROOM.
function Gate.startRoom(state, g, run, room)
  state.startRoom = state.startRoom + 1
  local seq = event(state, ("GuestStartRoom room=%s"):format(tostring(room and room.Name)))
  if not state.firstStartRoomSeq then state.firstStartRoomSeq = seq end
  local roomData = (g.RoomData and g.RoomData[room.Name]) or room
  if room.CameraWalls then call(state, g, "CreateCameraWalls", {}) end
  call(state, g, "AddInputBlock", { Name = "StartRoom" })
  local history = run.RoomHistory
  local first = type(history) ~= "table" or next(history) == nil
  call(state, g, "SetupHeroObject", room, first)
  if first then
    call(state, g, "ValidateMaxHealth")
    call(state, g, "ValidateMaxMana")
  end
  call(state, g, "SwitchActiveUnit", { Id = run.Hero.ObjectId })
  heroGuard(state, g, true)
  if g.SessionMapState then g.SessionMapState.DeferredUnitInitialization = nil end
  call(state, g, "DisableRoomTraps")
  for _, encounter in ipairs(room.Encounters or { room.Encounter }) do
    call(state, g, "LoadSpawnPackages", encounter)
  end
  call(state, g, "FadeOut", { Color = g.Color and g.Color.Black or { 0, 0, 0, 1 }, Duration = 0 })
  call(state, g, "SetupRoomArt", run, room)
  camera(state, g, run, room, roomData)
  call(state, g, "RemoveInputBlock", { Name = "StartRoom" })
  call(state, g, "UpdateWeaponMana")
  call(state, g, "RefillMana")
  call(state, g, "ToggleCombatControl", g.CombatControlsDefaults, true, roomData.Name)
  call(state, g, "ShowCombatUI", nil, {})
  call(state, g, "CheckDashOverride", room)
  heroGuard(state, g) -- again: stock helpers above may reset hero flags
  state.roomName = room.Name
  -- client/connection.lua sends roomReady (D036) only for a room record that
  -- got here: Gate.follow creates a fresh record for every load.
  room.H2TGuestStarted = true
  event(state, "GuestStartRoom done")
end

local function wrap(state, g, name)
  if name == "StartRoom" or name == "RestoreUnlockRoomExits" then
    return function(run, room)
      if not state.installed then
        state.stock[name] = (state.stock[name] or 0) + 1
        return state.originals[name](run, room)
      end
      if name ~= "StartRoom" then state.rejected[name] = (state.rejected[name] or 0) + 1 end
      return Gate.startRoom(state, g, run, room)
    end
  end
  return function(...)
    if not state.installed then
      state.stock[name] = (state.stock[name] or 0) + 1
      return state.originals[name](...)
    end
    state.rejected[name] = (state.rejected[name] or 0) + 1
    if not state.firstReject or not state.firstReject[name] then
      state.firstReject = state.firstReject or {}
      state.firstReject[name] = event(state, "rejected " .. name)
    end
    return nil
  end
end

-- Idempotent: wraps every target the game defines and is not wrapped yet. A
-- stock script that defines (or redefines) a target later is wrapped on the
-- next call. `where` names the import or caller for the order evidence.
function Gate.install(state, g, where)
  state.installed = true
  local names = {}
  for _, name in ipairs(Gate.ROUTED) do names[#names + 1] = name end
  for _, name in ipairs(Gate.REJECT) do names[#names + 1] = name end
  for _, name in ipairs(names) do
    local current = g[name]
    if type(current) == "function" and current ~= state.wrappers[name] then
      state.originals[name] = current
      state.wrappers[name] = wrap(state, g, name)
      g[name] = state.wrappers[name]
      local seq = event(state, ("installed %s via %s"):format(name, tostring(where)))
      if name == "StartRoom" then state.startRoomInstalledSeq = seq end
    end
  end
  -- A reinstall (hot reload) after a guest room started keeps the hero guarded.
  if state.startRoom > 0 and g.CurrentRun and g.CurrentRun.Hero and g.CurrentRun.Hero.InvulnerableFlags then
    heroGuard(state, g)
  end
end

-- Restores every original this state replaced. A function the game has since
-- redefined is left alone.
function Gate.uninstall(state, g)
  state.installed = false
  for name, wrapper in pairs(state.wrappers) do
    if g[name] == wrapper then g[name] = state.originals[name] end
    state.wrappers[name], state.originals[name] = nil, nil
  end
  if state.heroId and type(g.SetPlayerVulnerable) == "function" then pcall(g.SetPlayerVulnerable, "H2TGuest") end
  event(state, "uninstalled")
end

-- Follows the authority to another map: a fresh room record (no encounter or
-- reward is chosen, so no RNG or run record is touched) becomes CurrentRoom,
-- then the stock LoadMap runs; OnAnyLoad leads to Gate.startRoom as usual.
-- Returns the follow state ("loading" while the load runs).
function Gate.follow(state, g, name)
  if state.following then return "loading" end
  if not state.installed then return "gate off" end
  local data = type(g.RoomData) == "table" and g.RoomData[name]
  local run = g.CurrentRun
  if type(data) ~= "table" or type(run) ~= "table" or type(g.CreateRoom) ~= "function"
    or type(g.LoadMap) ~= "function" or type(g.thread) ~= "function" then
    state.followError = "cannot follow to " .. tostring(name)
    return state.followError
  end
  local room = g.CreateRoom(data, { SkipChooseReward = true, SkipChooseEncounter = true })
  -- Stock load helpers read room.Encounter.Name; no EncounterData has this name.
  room.Encounter = room.Encounter or { Name = "H2TGuestView" }
  run.CurrentRoom = room
  state.following, state.follows = name, (state.follows or 0) + 1
  event(state, "follow LoadMap " .. name)
  g.thread(function()
    local ok, err = pcall(g.LoadMap, { Name = name })
    if not ok then
      state.followError = tostring(err)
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
  local required = {}
  local map = g.MapState
  for id in pairs(type(map) == "table" and type(map.RoomRequiredObjects) == "table" and map.RoomRequiredObjects or {}) do
    required[#required + 1] = id
  end
  table.sort(required)
  result.RoomRequiredObjects = required
  return result
end

function Gate.lines(state, g, lines)
  local names = {}
  for _, name in ipairs(Gate.REJECT) do names[#names + 1] = name end
  names[#names + 1] = "RestoreUnlockRoomExits"
  local rejected, stock = {}, {}
  for _, name in ipairs(names) do
    rejected[#rejected + 1] = ("%s=%d"):format(name, state.rejected[name] or 0)
    stock[#stock + 1] = ("%s=%d"):format(name, state.stock[name] or 0)
  end
  lines[#lines + 1] = "gate installed=" .. tostring(state.installed) .. " startRoom=" .. state.startRoom
    .. " startRoomInstalledSeq=" .. tostring(state.startRoomInstalledSeq)
    .. " firstStartRoomSeq=" .. tostring(state.firstStartRoomSeq)
    .. " installedBeforeStartRoom=" .. tostring(state.startRoomInstalledSeq ~= nil
      and (state.firstStartRoomSeq == nil or state.startRoomInstalledSeq < state.firstStartRoomSeq)
      and (state.stock.StartRoom or 0) == 0)
  lines[#lines + 1] = ("gateHero id=%s hpAtStart=%s"):format(tostring(state.heroId), tostring(state.heroHp))
  lines[#lines + 1] = ("gateFollow follows=%d following=%s error=%s"):format(state.follows or 0,
    tostring(state.following), tostring(state.followError))
  lines[#lines + 1] = "gateRejected " .. table.concat(rejected, " ")
  lines[#lines + 1] = "gateStock " .. table.concat(stock, " ")
  local registries = Gate.registries(g)
  for _, name in ipairs({ "ActiveEnemies", "RequiredKillEnemies", "RoomRequiredObjects" }) do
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
