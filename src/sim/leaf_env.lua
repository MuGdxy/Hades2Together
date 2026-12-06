-- src/sim/leaf_env.lua
-- D137 Layer-2 Offline Validation Harness:
-- Complete 269 C++ Engine Leaf API Sandbox (11 Leaf-1 + 177 Leaf-2 + 81 Leaf-3)
-- + 35 active GetConfigOptionValue Config Oracle (2 + 6 + 14 + 13)
-- + dual-clock globals (_worldTime / _worldTimeUnmodified) & engine trigger/notify dispatch.
-- Strictly aligned with docs/design/d137-state-closure.md §8.3.

local ClockRng = require("src.sim.clock_rng")
local SjsonLoader = require("src.sim.sjson_loader")

local LeafEnv = {}
LeafEnv.__index = LeafEnv

local EPS = 1e-9
local RAD_TO_DEG = 180 / math.pi
local DEG_TO_RAD = math.pi / 180
local atan2 = math.atan2 or math.atan

-- ==================== Exact 269 C++ Engine Leaf Classification (§8.3) ====================

-- Leaf-1: 11 real peripheral / cursor / auto-lock queries (forbidden in core T!)
LeafEnv.LEAF1_NAMES = {
  "GetAutoLockId",
  "GetConfigOptionValue",
  "GetCursorScreenLocation",
  "GetCursorWorldLocation",
  "IsControlDown",
  "NotifyOnControlPressed",
  "NotifyOnControlReleased",
  "NotifyOnInteract",
  "NotifyOnInteractOrControlPressed",
  "NotifyOnPlayerInput",
  "Rumble",
}

-- Leaf-2: 177 deterministic state / geometry / animation-clock / rotation / z / physics /
-- weapon / effect / PRNG oracles (170 PascalCase + 7 lowercase native bindings)
LeafEnv.LEAF2_NAMES = {
  -- 170 PascalCase
  "Activate",
  "AddAutoLockTarget",
  "AddEffectBlock",
  "AddInputBlock",
  "AddToGroup",
  "AddWeaponControl",
  "AdjustSimulationSpeed",
  "AdjustZLocation",
  "AngleTowardTarget",
  "ApplyEffect",
  "ApplyEffectFromWeapon",
  "ApplyForce",
  "ApplyUpwardForce",
  "ArmAndDetonateProjectiles",
  "Attach",
  "AttachLua",
  "AttachProjectiles",
  "BlockProjectileSpawns",
  "CanAttack",
  "CanMove",
  "CancelNotify",
  "CancelWeaponFireRequests",
  "ClearAutoLock",
  "ClearEffect",
  "ClearUseTarget",
  "CreateGroup",
  "CreateProjectileFromUnit",
  "Destroy",
  "DetachProjectiles",
  "EndAllControlSwaps",
  "EndBlinkWeapons",
  "EndRamWeapons",
  "EquipWeapon",
  "ExpireProjectiles",
  "FireWeaponFromUnit",
  "FlipHorizontal",
  "FlipVertical",
  "GetAngle",
  "GetAngleBetween",
  "GetBaseDataValue",
  "GetCharmDuration",
  "GetClosest",
  "GetClosestIds",
  "GetClosestInactiveId",
  "GetClosestUnitOfType",
  "GetDistance",
  "GetEffectDataValue",
  "GetEffectTimeRemaining",
  "GetFarthest",
  "GetGroupName",
  "GetGroupWithSubGroups",
  "GetIds",
  "GetIdsByType",
  "GetInProjectilesBlast",
  "GetInactiveIds",
  "GetInactiveIdsByType",
  "GetIntersectingIds",
  "GetLifeDataValue",
  "GetLocation",
  "GetMoveAIProperty",
  "GetName",
  "GetProjectileCount",
  "GetProjectileDataValue",
  "GetProjectileProperty",
  "GetThingDataValue",
  "GetTime",
  "GetUnitDataValue",
  "GetUnitProperty",
  "GetUseTargetId",
  "GetVelocity",
  "GetWeaponChargeFraction",
  "GetWeaponDataValue",
  "GetWeaponProperty",
  "GetZLocation",
  "Halt",
  "HasEffect",
  "HasLineOfSight",
  "HasMarker",
  "IdExists",
  "IgnoreGravity",
  "InsertGroupBehind",
  "InsertGroupInFront",
  "IsAlive",
  "IsCharmed",
  "IsHorizontallyFlipped",
  "IsInputAllowed",
  "IsInvulnerable",
  "IsLocationBlocked",
  "IsLocationValid",
  "IsMoving",
  "IsUntargetable",
  "IsUseable",
  "IsWithinDistance",
  "LoadCheckpoint",
  "LoadMapInternal",
  "LoadPackages",
  "ModifyEffect",
  "Move",
  "NotifyOnAnimationTimeRemaining",
  "NotifyOnCanAttack",
  "NotifyOnEffectExpired",
  "NotifyOnInputAllowed",
  "NotifyOnProjectilesDead",
  "NotifyOnRotationComplete",
  "NotifyOnStopped",
  "NotifyOnWeaponCharge",
  "NotifyOutsideDistance",
  "NotifyOutsideDistanceAll",
  "NotifyWithinDistance",
  "NotifyWithinDistanceAny",
  "NumAlive",
  "ObeyGravity",
  "ProjectileExists",
  "RefreshProjectile",
  "RemoveAutoLockTarget",
  "RemoveEffectBlock",
  "RemoveFromGroup",
  "RemoveInputBlock",
  "ResetWeapon",
  "RunPhysicsMethod",
  "RunWeaponMethod",
  "SaveCheckpoint",
  "SaveProfile",
  "SetAngle",
  "SetAnimation",
  "SetAnimationFrameTarget",
  "SetAnimationSpeedMultiplier",
  "SetAsNonGridManaged",
  "SetDamageRadiusMultiplier",
  "SetEffectProperty",
  "SetGeometry",
  "SetGoalAngle",
  "SetInteractProperty",
  "SetInvulnerable",
  "SetLifeProperty",
  "SetMoveAIProperty",
  "SetNextWaveTime",
  "SetObstacleProperty",
  "SetProjectileProperty",
  "SetProjectileScale",
  "SetScale",
  "SetScaleX",
  "SetScaleY",
  "SetTargetable",
  "SetThingProperty",
  "SetUnitProperty",
  "SetUntargetable",
  "SetVulnerable",
  "SetWeaponProperty",
  "Shift",
  "SpawnObstacle",
  "SpawnUnit",
  "Stop",
  "StopAnimation",
  "SwapAnimation",
  "SwapWeapon",
  "SwitchActiveUnit",
  "SwitchAllegiance",
  "Teleport",
  "ToggleControl",
  "ToggleMove",
  "Track",
  "Unattach",
  "UnequipWeapon",
  "UnloadPackageGroup",
  "UnloadPackages",
  "UpdateAttackTarget",
  "UseableOff",
  "UseableOn",
  "ValidateCheckpoint",
  -- 7 lowercase native bindings
  "_isdebug",
  "_istool",
  "random",
  "randomgaussian",
  "randomint",
  "randomseed",
  "savebinary",
}

-- Leaf-3: 81 strictly unobservable pure AV / UI / cursor / debug no-op sinks
-- (78 PascalCase + 3 lowercase native bindings)
LeafEnv.LEAF3_NAMES = {
  -- 78 PascalCase
  "AddOutline",
  "AdjustColorGrading",
  "AdjustFrame",
  "AdjustFullscreenBloom",
  "AdjustRadialBlurDistance",
  "AdjustRadialBlurStrength",
  "AdjustZoom",
  "BlockVfx",
  "ClearCameraClamp",
  "ClipEvent",
  "CreateAnimation",
  "CreateAnimations",
  "CreateAnimationsBetween",
  "CreateCameraWalls",
  "CreateFormatContainer",
  "CreateTextBox",
  "DebugAssert",
  "DebugPrint",
  "DestroyCameraWalls",
  "DestroyTextBox",
  "DrawScreenRelative",
  "FadeIn",
  "FadeOut",
  "Flash",
  "FocusCamera",
  "GetAvgFps",
  "GetDisplayName",
  "GetLanguage",
  "GetMixingId",
  "GetScrollOffsetFraction",
  "GetUsername",
  "HasDisplayName",
  "HideTopMenuScreenTooltips",
  "LoadVoiceBank",
  "LockCamera",
  "ModifyFormatContainer",
  "ModifySubtitles",
  "ModifyTextBox",
  "OpenMenu",
  "PanCamera",
  "PauseSound",
  "PauseSpeech",
  "PerfStartCapture",
  "PerfStopCapture",
  "PlaySound",
  "PlaySpeech",
  "RemoveOutline",
  "ResumeSound",
  "ResumeSpeech",
  "SendProgressionEvents",
  "SetAlpha",
  "SetAudioEffectState",
  "SetCameraClamp",
  "SetCameraZoomWeight",
  "SetColor",
  "SetConfigOption",
  "SetHSV",
  "SetLanguage",
  "SetLightBarColor",
  "SetMenuOptions",
  "SetRGB",
  "SetRichPresence",
  "SetSoundCueValue",
  "SetSoundPosition",
  "SetSoundSource",
  "SetVolume",
  "Shake",
  "ShakeScreen",
  "SpawnScreenObstacle",
  "StopAmbientSound",
  "StopFlashing",
  "StopSound",
  "StopSpeech",
  "StopUnattachedAnimation",
  "SwapSound",
  "TeleportCursor",
  "UnloadVoiceBanks",
  "UnlockAchievement",
  -- 3 lowercase native bindings
  "allocTracker",
  "newFunctionCall",
  "utf8strlen",
}

local function makeSet(list)
  local s = {}
  for i = 1, #list do
    s[list[i]] = true
  end
  return s
end

LeafEnv.LEAF1_SET = makeSet(LeafEnv.LEAF1_NAMES)
LeafEnv.LEAF2_SET = makeSet(LeafEnv.LEAF2_NAMES)
LeafEnv.LEAF3_SET = makeSet(LeafEnv.LEAF3_NAMES)

-- ==================== Exact 35 Active GetConfigOptionValue Keys (§8.3 lines 680-683) ====================
-- 2 Leaf-1 peripheral + 6 Leaf-2 combat/rules + 14 Leaf-2 host/debug bools + 13 Leaf-2 UI/AV cache = 35
LeafEnv.CONFIG_SCHEMA = {
  -- (1) Layer-1 peripheral preference keys (2) -> Leaf-1 forbidden in core T
  UseMouse = { category = "leaf1_peripheral", type = "boolean", default = false, leaf1 = true },
  SprintAutoHold = { category = "leaf1_peripheral", type = "boolean", default = false, leaf1 = true },

  -- (2) Leaf-2 combat & rules parameter keys (6)
  DamageTakenMultiplier = { category = "leaf2_combat", type = "number", default = 1.0 },
  DamageMultiplier = { category = "leaf2_combat", type = "number", default = 1.0 },
  EasyMode = { category = "leaf2_combat", type = "boolean", default = false },
  EasyModeResistanceCap = { category = "leaf2_combat", type = "number", default = 0.8 },
  DebugEnemyCapOverride = { category = "leaf2_combat", type = "number", default = 0 },
  DebugRNGSeed = { category = "leaf2_combat", type = "number", default = 0 },

  -- (3) Leaf-2 host / build / debug boolean constant keys (14, all false)
  AllowStripRequirements = { category = "leaf2_host_bool", type = "boolean", default = false },
  AutoAdvanceNarration = { category = "leaf2_host_bool", type = "boolean", default = false },
  AutoSafeMode = { category = "leaf2_host_bool", type = "boolean", default = false },
  DebugEnemySpawnAtHero = { category = "leaf2_host_bool", type = "boolean", default = false },
  DebugEnemySpawnIdle = { category = "leaf2_host_bool", type = "boolean", default = false },
  DebugEnemySpawnWithAttribute = { category = "leaf2_host_bool", type = "boolean", default = false },
  DemoMode = { category = "leaf2_host_bool", type = "boolean", default = false },
  DrawBloom = { category = "leaf2_host_bool", type = "boolean", default = false },
  EditingMode = { category = "leaf2_host_bool", type = "boolean", default = false },
  FastForward = { category = "leaf2_host_bool", type = "boolean", default = false },
  ForceFlipMapThings = { category = "leaf2_host_bool", type = "boolean", default = false },
  ForceUnflipMapThings = { category = "leaf2_host_bool", type = "boolean", default = false },
  KioskMode = { category = "leaf2_host_bool", type = "boolean", default = false },
  UseAutoPlaySaveQueue = { category = "leaf2_host_bool", type = "boolean", default = false },

  -- (4) Leaf-2 AV / UI cache constant keys (13 = 1 string + 5 numbers + 7 booleans)
  GraphicsQualityPreset = { category = "leaf2_ui_cache", type = "string", default = "GraphicsQualityPreset_High" },
  X = { category = "leaf2_ui_cache", type = "number", default = 1920 },
  Y = { category = "leaf2_ui_cache", type = "number", default = 1080 },
  SecondaryEffectsFrameCap = { category = "leaf2_ui_cache", type = "number", default = 60 },
  HUDOpacity = { category = "leaf2_ui_cache", type = "number", default = 1.0 },
  MusicVolume = { category = "leaf2_ui_cache", type = "number", default = 1.0 },
  ShowDamageNumbers = { category = "leaf2_ui_cache", type = "boolean", default = true },
  ShowUIAnimations = { category = "leaf2_ui_cache", type = "boolean", default = true },
  LogCombatMultipliers = { category = "leaf2_ui_cache", type = "boolean", default = false },
  ShowSpeechBubble = { category = "leaf2_ui_cache", type = "boolean", default = true },
  ShowGameplayTimer = { category = "leaf2_ui_cache", type = "boolean", default = false },
  LowHealthPulse = { category = "leaf2_ui_cache", type = "boolean", default = true },
  UseZoomFractionAlt = { category = "leaf2_ui_cache", type = "boolean", default = false },
}

-- ==================== Internal Helpers ====================

local function deepCopy(val, seen)
  if type(val) ~= "table" then
    return val
  end
  seen = seen or {}
  if seen[val] then
    return seen[val]
  end
  local out = {}
  seen[val] = out
  for k, v in pairs(val) do
    out[deepCopy(k, seen)] = deepCopy(v, seen)
  end
  return out
end

local function normalizeAngle(deg)
  local a = (tonumber(deg) or 0) % 360
  if a < 0 then
    a = a + 360
  end
  return a
end

local function shortestAngleDelta(fromDeg, toDeg)
  local diff = (toDeg - fromDeg + 180) % 360 - 180
  return diff
end

local function countSet(t)
  local n = 0
  for _ in pairs(t) do
    n = n + 1
  end
  return n
end

local function applyChangeType(current, value, changeType)
  if changeType == "Add" then
    return (tonumber(current) or 0) + (tonumber(value) or 0)
  elseif changeType == "Multiply" then
    return (tonumber(current) or 1) * (tonumber(value) or 1)
  end
  return value
end

local function extractTargetIds(args)
  if type(args) ~= "table" then
    return {}
  end
  local list = {}
  local multi = args.Ids or args.DestinationIds
  if type(multi) == "table" then
    for i = 1, #multi do
      list[#list + 1] = multi[i]
    end
  end
  local single = args.DestinationId or args.Id
  if single ~= nil then
    list[#list + 1] = single
  end
  return list
end

local function utf8CodepointCount(str)
  if type(str) ~= "string" then
    return 0
  end
  local count = 0
  for i = 1, #str do
    local b = str:byte(i)
    -- Count bytes that are not UTF-8 continuation bytes (10xxxxxx: 0x80..0xBF)
    if b < 128 or b >= 192 then
      count = count + 1
    end
  end
  return count
end

local function makeEntity(id, opts)
  opts = opts or {}
  return {
    id = id,
    name = opts.Name or opts.name or ("Entity_" .. tostring(id)),
    kind = opts.kind or "unit",
    x = tonumber(opts.X or opts.x) or 0.0,
    y = tonumber(opts.Y or opts.y) or 0.0,
    z = tonumber(opts.Z or opts.z) or 0.0,
    vx = tonumber(opts.vx) or 0.0,
    vy = tonumber(opts.vy) or 0.0,
    vz = tonumber(opts.vz) or 0.0,
    angle = normalizeAngle(opts.Angle or opts.angle or 0),
    goalAngle = normalizeAngle(opts.Angle or opts.angle or 0),
    rotationSpeed = tonumber(opts.RotationSpeed or opts.rotationSpeed) or 360.0,
    alive = opts.alive ~= false,
    active = opts.active ~= false,
    health = tonumber(opts.health) or 100.0,
    maxHealth = tonumber(opts.maxHealth) or 100.0,
    healthBuffer = tonumber(opts.healthBuffer) or 0.0,
    maxHealthBuffer = tonumber(opts.maxHealthBuffer) or 0.0,
    hitShields = tonumber(opts.hitShields) or 0,
    effects = {},
    effectBlocks = {},
    invulnerableFlags = {},
    untargetableFlags = {},
    charmed = false,
    charmDuration = 0.0,
    allegiance = opts.allegiance or "enemy",
    useable = opts.useable ~= false,
    useTargetId = nil,
    scale = tonumber(opts.Scale or opts.scale) or 1.0,
    scaleX = 1.0,
    scaleY = 1.0,
    flipH = false,
    flipV = false,
    obeyGravity = true,
    ballisticZ = false,
    nonGridManaged = false,
    grip = tonumber(opts.Grip or opts.grip) or 1000.0,
    canAttack = true,
    canMove = true,
    attackTargetId = nil,
    attachedTo = nil,
    luaTable = nil,
    unitProps = {},
    thingProps = {},
    lifeProps = {},
    moveAIProps = {},
    interactProps = {},
    obstacleProps = {},
    weaponProps = {},
    projectileProps = {},
    effectProps = {},
    equippedWeapons = {},
    weaponCharge = {},
    animSpeedMultiplier = 1.0,
    anim = nil,
    animSwaps = {},
    zTween = nil,
    moveGoal = nil,
    groups = {},
    autoLockTargets = {},
    markers = {},
  }
end

-- ==================== Sandbox Builder ====================

function LeafEnv.create(opts)
  opts = opts or {}
  local clock = opts.clock or ClockRng.new({
    seed = opts.seed,
    worldTime = opts.worldTime,
    worldTimeUnmodified = opts.worldTimeUnmodified,
    timeScale = opts.timeScale,
    hz = opts.hz,
    tick = opts.tick,
    startTimestamp = opts.startTimestamp,
  })
  local sjson = opts.sjson or SjsonLoader.new({
    contentRoot = opts.contentRoot,
    fixtures = opts.sjsonFixtures,
  })

  local allowLayer1 = opts.allowLayer1 == true
  local stripLayer3 = opts.stripLayer3 == true
  local allowUnknownConfigKeys = opts.allowUnknownConfigKeys == true
  local animDurations = opts.animDurations or {}
  local layer1Mocks = opts.layer1Mocks or {}

  -- Build validated config table from CONFIG_SCHEMA + configOverrides
  local configValues = {}
  for k, schema in pairs(LeafEnv.CONFIG_SCHEMA) do
    configValues[k] = schema.default
  end
  if type(opts.configOverrides) == "table" then
    for k, v in pairs(opts.configOverrides) do
      local schema = LeafEnv.CONFIG_SCHEMA[k]
      if not schema and not allowUnknownConfigKeys then
        error("D137_UNKNOWN_CONFIG_OVERRIDE: " .. tostring(k), 2)
      end
      if schema and type(v) ~= schema.type then
        error(("D137_CONFIG_TYPE_MISMATCH: %s expects %s, got %s"):format(k, schema.type, type(v)), 2)
      end
      configValues[k] = v
    end
  end

  local world = {
    nextId = opts.startId or 1000,
    nextProjId = 50000,
    nextNotifyId = 1,
    entities = {},
    groups = {},
    groupOrder = {},
    projectiles = {},
    animSwaps = {},
    flipMapThings = false,
    inputBlocks = {},
    blockedZones = opts.blockedZones or {},
    activeUnitId = nil,
    nextWaveTime = 0,
    projectileSpawnsBlocked = false,
    loadedPackages = {},
    checkpoints = {},
    binarySaves = {},
    savedProfiles = 0,
    notifies = {},
    notifyLog = {},
    triggers = {},
    triggerLog = {},
  }

  local stats = {
    leaf1Calls = 0,
    leaf2Calls = 0,
    leaf3Calls = 0,
    byName = {},
  }

  local metrics = {
    ticks = 0,
    notifiesFired = 0,
    triggersEmitted = 0,
    layer3HandleSeq = 0,
  }

  local env = {
    -- Standard safe Lua library bindings
    assert = assert,
    error = error,
    getmetatable = getmetatable,
    ipairs = ipairs,
    math = math,
    next = next,
    pairs = pairs,
    pcall = pcall,
    rawequal = rawequal,
    rawget = rawget,
    rawset = rawset,
    select = select,
    setmetatable = setmetatable,
    string = string,
    table = table,
    tonumber = tonumber,
    tostring = tostring,
    type = type,
    unpack = table.unpack or unpack,
    xpcall = xpcall,
    -- D137 engine globals (§8.3.4)
    _worldTime = clock.worldTime,
    _worldTimeUnmodified = clock.worldTimeUnmodified,
    NotifyResultsTable = {},
  }
  env._G = env

  local sim = setmetatable({
    env = env,
    world = world,
    clock = clock,
    sjson = sjson,
    stats = stats,
    metrics = metrics,
    allowLayer1 = allowLayer1,
    stripLayer3 = stripLayer3,
    configValues = configValues,
    notifyHandlers = {},
    triggerHandlers = {},
  }, LeafEnv)

  -- Helpers operating on `world`
  local function allocId()
    local id = world.nextId
    world.nextId = world.nextId + 1
    return id
  end

  local function getEnt(id)
    if id == nil then
      return nil
    end
    return world.entities[id]
  end

  local function addToGroupInternal(id, groupName)
    if not id or not groupName then
      return
    end
    local ent = getEnt(id)
    if not ent then
      return
    end
    if not world.groups[groupName] then
      world.groups[groupName] = {}
      world.groupOrder[#world.groupOrder + 1] = groupName
    end
    world.groups[groupName][id] = true
    ent.groups[groupName] = true
  end

  local function removeFromGroupInternal(id, groupName)
    if not id or not groupName then
      return
    end
    local ent = getEnt(id)
    if ent then
      ent.groups[groupName] = nil
    end
    if world.groups[groupName] then
      world.groups[groupName][id] = nil
    end
  end

  local function resolveAnimName(ent, animName)
    local resolved = animName
    if ent and ent.animSwaps[resolved] then
      resolved = ent.animSwaps[resolved]
    elseif world.animSwaps[resolved] then
      resolved = world.animSwaps[resolved]
    end
    return resolved
  end

  local function resolveAnimDuration(animName, explicitDuration)
    if type(explicitDuration) == "number" and explicitDuration > 0 then
      return explicitDuration
    end
    if type(animDurations[animName]) == "number" and animDurations[animName] > 0 then
      return animDurations[animName]
    end
    local fromSjson = sjson:getAnimationDurationSec(animName)
    if type(fromSjson) == "number" and fromSjson > 0 then
      return fromSjson
    end
    return 1.0
  end

  local function fireNotify(notifyName, result)
    if not notifyName then
      return
    end
    env.NotifyResultsTable[notifyName] = result
    local entry = {
      notify = notifyName,
      result = result,
      tick = clock.tick,
      worldTime = clock.worldTime,
      worldTimeUnmodified = clock.worldTimeUnmodified,
    }
    world.notifyLog[#world.notifyLog + 1] = entry
    metrics.notifiesFired = metrics.notifiesFired + 1
    local handlers = sim.notifyHandlers[notifyName]
    if handlers then
      for i = 1, #handlers do
        handlers[i](entry, sim)
      end
    end
    sim:emitTrigger(notifyName, entry)
  end

  local function registerNotify(spec)
    local nid = world.nextNotifyId
    world.nextNotifyId = world.nextNotifyId + 1
    spec.nid = nid
    spec.registeredTick = clock.tick
    world.notifies[nid] = spec
    return nid
  end

  local function distance2D(a, b)
    local dx = (a.x or 0) - (b.x or 0)
    local dy = (a.y or 0) - (b.y or 0)
    return math.sqrt(dx * dx + dy * dy)
  end

  local function isPointBlocked(x, y)
    for i = 1, #world.blockedZones do
      local z = world.blockedZones[i]
      if z.radius then
        local dx = x - z.x
        local dy = y - z.y
        if (dx * dx + dy * dy) <= (z.radius * z.radius) then
          return true
        end
      elseif z.minX and z.maxX and z.minY and z.maxY then
        if x >= z.minX and x <= z.maxX and y >= z.minY and y <= z.maxY then
          return true
        end
      end
    end
    return false
  end

  -- Instrumentation wrappers
  local function wrapLeaf1(name, impl)
    return function(...)
      stats.leaf1Calls = stats.leaf1Calls + 1
      stats.byName[name] = (stats.byName[name] or 0) + 1
      if not sim.allowLayer1 then
        error("D137_LEAF1_FORBIDDEN: " .. name, 2)
      end
      if impl then
        return impl(...)
      end
      return nil
    end
  end

  local function wrapLeaf2(name, impl)
    return function(...)
      stats.leaf2Calls = stats.leaf2Calls + 1
      stats.byName[name] = (stats.byName[name] or 0) + 1
      return impl(...)
    end
  end

  local function wrapLeaf3(name, impl)
    if stripLayer3 then
      return function()
        return nil
      end
    end
    return function(...)
      stats.leaf3Calls = stats.leaf3Calls + 1
      stats.byName[name] = (stats.byName[name] or 0) + 1
      if impl then
        return impl(...)
      end
      return nil
    end
  end

  -- ==================== 1. Leaf-1 Bindings (11 items) ====================

  env.GetAutoLockId = wrapLeaf1("GetAutoLockId", function(args)
    if type(layer1Mocks.GetAutoLockId) == "function" then
      return layer1Mocks.GetAutoLockId(args, sim)
    end
    if layer1Mocks.GetAutoLockId ~= nil then
      return layer1Mocks.GetAutoLockId
    end
    local ent = getEnt(args and args.Id)
    if ent then
      local bestId, bestDist
      for tid in pairs(ent.autoLockTargets) do
        local t = getEnt(tid)
        if t and t.alive and countSet(t.untargetableFlags) == 0 then
          local d = distance2D(ent, t)
          if not bestDist or d < bestDist then
            bestDist = d
            bestId = tid
          end
        end
      end
      return bestId or 0
    end
    return 0
  end)

  -- GetConfigOptionValue: exact 35-key closed routing table (§8.3 lines 680-683)
  -- Leaf-1 peripheral keys ("UseMouse", "SprintAutoHold") throw D137_LEAF1_FORBIDDEN in core T;
  -- the remaining 33 active keys route cleanly to Leaf-2 K_env Config Oracle.
  env.GetConfigOptionValue = function(args)
    local key
    if type(args) == "table" then
      key = args.Name
    elseif type(args) == "string" then
      key = args
    end
    local schema = LeafEnv.CONFIG_SCHEMA[key]
    if schema and schema.leaf1 then
      stats.leaf1Calls = stats.leaf1Calls + 1
      stats.byName.GetConfigOptionValue = (stats.byName.GetConfigOptionValue or 0) + 1
      if not sim.allowLayer1 then
        error("D137_LEAF1_FORBIDDEN: GetConfigOptionValue(" .. tostring(key) .. ")", 2)
      end
      return configValues[key]
    end
    stats.leaf2Calls = stats.leaf2Calls + 1
    stats.byName.GetConfigOptionValue = (stats.byName.GetConfigOptionValue or 0) + 1
    if not schema and not allowUnknownConfigKeys then
      error("D137_UNKNOWN_CONFIG_KEY: " .. tostring(key), 2)
    end
    return configValues[key]
  end

  env.GetCursorScreenLocation = wrapLeaf1("GetCursorScreenLocation", function()
    return deepCopy(layer1Mocks.cursorScreenLocation or { X = 960, Y = 540 })
  end)

  env.GetCursorWorldLocation = wrapLeaf1("GetCursorWorldLocation", function()
    return deepCopy(layer1Mocks.cursorWorldLocation or { X = 0, Y = 0 })
  end)

  env.IsControlDown = wrapLeaf1("IsControlDown", function(args)
    local name = type(args) == "table" and args.Name or args
    local controls = layer1Mocks.controlsDown
    return type(controls) == "table" and controls[name] == true or false
  end)

  env.NotifyOnControlPressed = wrapLeaf1("NotifyOnControlPressed", function(args)
    return registerNotify({ kind = "control_pressed", notify = args and args.Notify, names = args and args.Names })
  end)

  env.NotifyOnControlReleased = wrapLeaf1("NotifyOnControlReleased", function(args)
    return registerNotify({ kind = "control_released", notify = args and args.Notify, names = args and args.Names })
  end)

  env.NotifyOnInteract = wrapLeaf1("NotifyOnInteract", function(args)
    return registerNotify({ kind = "interact", notify = args and args.Notify, ids = args and args.Ids })
  end)

  env.NotifyOnInteractOrControlPressed = wrapLeaf1("NotifyOnInteractOrControlPressed", function(args)
    return registerNotify({ kind = "interact_or_control", notify = args and args.Notify })
  end)

  env.NotifyOnPlayerInput = wrapLeaf1("NotifyOnPlayerInput", function(args)
    return registerNotify({ kind = "player_input", notify = args and args.Notify })
  end)

  env.Rumble = wrapLeaf1("Rumble", function()
    return nil
  end)

  -- ==================== 2. Leaf-2 Bindings (177 items = 170 PascalCase + 7 lowercase) ====================

  -- Entity lifecycle & spawning
  local leaf2Impl = {}

  function leaf2Impl.SpawnUnit(args)
    args = args or {}
    local id = allocId()
    local ent = makeEntity(id, {
      Name = args.Name,
      kind = "unit",
      allegiance = args.Allegiance or "enemy",
      X = args.OffsetX or 0,
      Y = args.OffsetY or 0,
      Z = args.OffsetZ or 0,
      Angle = args.Angle or 0,
    })
    if args.DestinationId then
      local dst = getEnt(args.DestinationId)
      if dst then
        ent.x = dst.x + (tonumber(args.OffsetX) or 0)
        ent.y = dst.y + (tonumber(args.OffsetY) or 0)
        ent.z = dst.z + (tonumber(args.OffsetZ) or 0)
      end
    end
    local unitData = sjson:getUnit(args.Name)
    if unitData then
      if unitData.RotationSpeed then
        ent.rotationSpeed = unitData.RotationSpeed
      end
      if unitData.Thing and unitData.Thing.Grip then
        ent.grip = unitData.Thing.Grip
      end
      if unitData.Thing and unitData.Thing.Scale then
        ent.scale = unitData.Thing.Scale
      end
    end
    world.entities[id] = ent
    if args.Group then
      addToGroupInternal(id, args.Group)
    end
    return id
  end

  function leaf2Impl.SpawnObstacle(args)
    args = args or {}
    local id = allocId()
    local ent = makeEntity(id, {
      Name = args.Name,
      kind = "obstacle",
      allegiance = "neutral",
      X = args.OffsetX or 0,
      Y = args.OffsetY or 0,
      Z = args.OffsetZ or 0,
      Angle = args.Angle or 0,
    })
    if args.DestinationId then
      local dst = getEnt(args.DestinationId)
      if dst then
        ent.x = dst.x + (tonumber(args.OffsetX) or 0)
        ent.y = dst.y + (tonumber(args.OffsetY) or 0)
        ent.z = dst.z + (tonumber(args.OffsetZ) or 0)
      end
    end
    world.entities[id] = ent
    if args.Group then
      addToGroupInternal(id, args.Group)
    end
    return id
  end

  function leaf2Impl.Destroy(args)
    local ids = extractTargetIds(args)
    for i = 1, #ids do
      local id = ids[i]
      local ent = getEnt(id)
      if ent then
        ent.alive = false
        for g in pairs(ent.groups) do
          if world.groups[g] then
            world.groups[g][id] = nil
          end
        end
        world.entities[id] = nil
      end
    end
  end

  function leaf2Impl.Activate(args)
    local ids = extractTargetIds(args)
    for i = 1, #ids do
      local ent = getEnt(ids[i])
      if ent then
        ent.active = true
      end
    end
  end

  function leaf2Impl.Attach(args)
    args = args or {}
    local ent = getEnt(args.Id)
    if ent then
      ent.attachedTo = args.DestinationId
    end
  end

  function leaf2Impl.Unattach(args)
    args = args or {}
    local ent = getEnt(args.Id)
    if ent then
      ent.attachedTo = nil
    end
  end

  function leaf2Impl.AttachLua(args)
    args = args or {}
    local ent = getEnt(args.Id)
    if ent then
      ent.luaTable = args.Table
    end
  end

  function leaf2Impl.GetName(args)
    local ent = getEnt(args and args.Id)
    return ent and ent.name or nil
  end

  function leaf2Impl.IdExists(args)
    local id = args and args.Id
    return id ~= nil and world.entities[id] ~= nil
  end

  function leaf2Impl.IsAlive(args)
    local ent = getEnt(args and args.Id)
    return ent ~= nil and ent.alive == true
  end

  function leaf2Impl.NumAlive(args)
    local ids = extractTargetIds(args)
    local n = 0
    for i = 1, #ids do
      local ent = getEnt(ids[i])
      if ent and ent.alive then
        n = n + 1
      end
    end
    return n
  end

  -- Animation clock family (5 primitives + NotifyOnAnimationTimeRemaining)
  function leaf2Impl.SetAnimation(args)
    args = args or {}
    local ids = extractTargetIds(args)
    for i = 1, #ids do
      local ent = getEnt(ids[i])
      if ent then
        local animName = resolveAnimName(ent, args.Name or "")
        local durationSec = resolveAnimDuration(animName, args.Duration)
        local speed = tonumber(args.PlaySpeed or args.SpeedMultiplier or args.Fraction) or ent.animSpeedMultiplier or 1.0
        ent.anim = {
          name = animName,
          rawName = args.Name or animName,
          startTick = clock.tick,
          elapsed = 0.0,
          speed = speed,
          durationSec = durationSec,
          frameTarget = args.FrameTarget,
          active = true,
        }
      end
    end
  end

  function leaf2Impl.StopAnimation(args)
    args = args or {}
    local ids = extractTargetIds(args)
    for i = 1, #ids do
      local ent = getEnt(ids[i])
      if ent and ent.anim then
        if not args.Name or ent.anim.name == args.Name or ent.anim.rawName == args.Name then
          ent.anim.active = false
        end
      end
    end
  end

  function leaf2Impl.SwapAnimation(args)
    args = args or {}
    if not args.Name or not args.DestinationName then
      return
    end
    local ids = extractTargetIds(args)
    if #ids > 0 then
      for i = 1, #ids do
        local ent = getEnt(ids[i])
        if ent then
          ent.animSwaps[args.Name] = args.DestinationName
        end
      end
    else
      world.animSwaps[args.Name] = args.DestinationName
    end
  end

  function leaf2Impl.SetAnimationSpeedMultiplier(args)
    args = args or {}
    local speed = tonumber(args.PlaySpeed or args.Fraction or args.Multiplier or args.Speed)
    if not speed then
      return
    end
    local ids = extractTargetIds(args)
    for i = 1, #ids do
      local ent = getEnt(ids[i])
      if ent then
        ent.animSpeedMultiplier = speed
        if ent.anim then
          ent.anim.speed = speed
        end
      end
    end
  end

  function leaf2Impl.SetAnimationFrameTarget(args)
    args = args or {}
    local ids = extractTargetIds(args)
    local frac = tonumber(args.Fraction or args.FrameTarget)
    for i = 1, #ids do
      local ent = getEnt(ids[i])
      if ent then
        if not ent.anim and args.Name then
          leaf2Impl.SetAnimation({ DestinationId = ent.id, Name = args.Name })
        end
        if ent.anim and frac ~= nil then
          local clamped = math.max(0.0, math.min(1.0, frac))
          ent.anim.frameTarget = clamped
          if args.Instant then
            ent.anim.elapsed = ent.anim.durationSec * clamped
          end
        end
      end
    end
  end

  function leaf2Impl.NotifyOnAnimationTimeRemaining(args)
    args = args or {}
    local id = args.Id or args.DestinationId
    local remaining = tonumber(args.Remaining) or 0.0
    local timeoutSec = tonumber(args.Timeout)
    return registerNotify({
      kind = "anim_time_remaining",
      id = id,
      animation = args.Animation,
      remaining = remaining,
      notify = args.Notify,
      timeoutAt = timeoutSec and (clock.worldTime + timeoutSec) or nil,
    })
  end

  -- Rotation & angle family
  function leaf2Impl.SetAngle(args)
    args = args or {}
    local ids = extractTargetIds(args)
    local angle = normalizeAngle(args.Angle)
    for i = 1, #ids do
      local ent = getEnt(ids[i])
      if ent then
        ent.angle = angle
        ent.goalAngle = angle
      end
    end
  end

  function leaf2Impl.GetAngle(args)
    local ent = getEnt(args and args.Id)
    return ent and ent.angle or 0.0
  end

  function leaf2Impl.GetAngleBetween(args)
    args = args or {}
    local a = getEnt(args.Id)
    local b = getEnt(args.DestinationId)
    if not a or not b then
      return 0.0
    end
    return normalizeAngle(atan2(b.y - a.y, b.x - a.x) * RAD_TO_DEG)
  end

  function leaf2Impl.SetGoalAngle(args)
    args = args or {}
    local ids = extractTargetIds(args)
    local angle = normalizeAngle(args.Angle)
    for i = 1, #ids do
      local ent = getEnt(ids[i])
      if ent then
        ent.goalAngle = angle
        if args.CompleteAngle then
          ent.angle = angle
        end
      end
    end
  end

  function leaf2Impl.AngleTowardTarget(args)
    args = args or {}
    local ids = extractTargetIds({ Id = args.Id, Ids = args.Ids })
    local target = getEnt(args.DestinationId or args.TargetId)
    if not target then
      return
    end
    for i = 1, #ids do
      local ent = getEnt(ids[i])
      if ent then
        local ang = normalizeAngle(atan2(target.y - ent.y, target.x - ent.x) * RAD_TO_DEG)
        ent.goalAngle = ang
        if args.SetAngle ~= false and args.CompleteAngle ~= false then
          ent.angle = ang
        end
      end
    end
  end

  function leaf2Impl.NotifyOnRotationComplete(args)
    args = args or {}
    local timeoutSec = tonumber(args.Timeout)
    return registerNotify({
      kind = "rotation_complete",
      id = args.Id,
      notify = args.Notify,
      timeoutAt = timeoutSec and (clock.worldTime + timeoutSec) or nil,
    })
  end

  -- Position, Z-height, Forces, Velocity, Movement
  function leaf2Impl.GetLocation(args)
    local ent = getEnt(args and args.Id)
    if not ent then
      return { X = 0, Y = 0, Z = 0 }
    end
    return { X = ent.x, Y = ent.y, Z = ent.z }
  end

  function leaf2Impl.GetZLocation(args)
    local ent = getEnt(args and args.Id)
    return ent and ent.z or 0.0
  end

  function leaf2Impl.AdjustZLocation(args)
    args = args or {}
    local ids = extractTargetIds(args)
    local dist = tonumber(args.Distance) or 0.0
    local dur = tonumber(args.Duration) or 0.0
    for i = 1, #ids do
      local ent = getEnt(ids[i])
      if ent then
        ent.ballisticZ = false
        if dur <= 0 then
          ent.z = ent.z + dist
          ent.zTween = nil
        else
          ent.zTween = {
            startZ = ent.z,
            targetZ = ent.z + dist,
            elapsed = 0.0,
            duration = dur,
          }
        end
      end
    end
  end

  function leaf2Impl.ApplyForce(args)
    args = args or {}
    local ent = getEnt(args.Id)
    if not ent then
      return
    end
    local speed = tonumber(args.Speed) or 0.0
    local angle = normalizeAngle(args.Angle or ent.angle)
    local rad = angle * DEG_TO_RAD
    ent.vx = ent.vx + speed * math.cos(rad)
    ent.vy = ent.vy + speed * math.sin(rad)
  end

  function leaf2Impl.ApplyUpwardForce(args)
    args = args or {}
    local ent = getEnt(args.Id)
    if not ent then
      return
    end
    local speed = tonumber(args.Speed) or 0.0
    ent.vz = ent.vz + speed
    ent.ballisticZ = true
  end

  function leaf2Impl.GetVelocity(args)
    local ent = getEnt(args and args.Id)
    if not ent then
      return 0.0, 0.0, 0.0, 0.0
    end
    local speed = math.sqrt(ent.vx * ent.vx + ent.vy * ent.vy)
    return speed, ent.vx, ent.vy, ent.vz
  end

  function leaf2Impl.Teleport(args)
    args = args or {}
    local ent = getEnt(args.Id)
    if not ent then
      return false
    end
    local tx, ty, tz = ent.x, ent.y, ent.z
    if args.DestinationId then
      local dst = getEnt(args.DestinationId)
      if dst then
        tx, ty, tz = dst.x, dst.y, dst.z
      end
    elseif type(args.Location) == "table" then
      tx = tonumber(args.Location.X or args.Location.x) or tx
      ty = tonumber(args.Location.Y or args.Location.y) or ty
      tz = tonumber(args.Location.Z or args.Location.z) or tz
    end
    tx = tx + (tonumber(args.OffsetX) or 0.0)
    ty = ty + (tonumber(args.OffsetY) or 0.0)
    tz = tz + (tonumber(args.OffsetZ) or 0.0)
    if args.CheckBlocked and isPointBlocked(tx, ty) then
      return false
    end
    ent.x, ent.y, ent.z = tx, ty, tz
    if not args.KeepVelocity then
      ent.vx, ent.vy, ent.vz = 0.0, 0.0, 0.0
    end
    return true
  end

  function leaf2Impl.Move(args)
    args = args or {}
    local ent = getEnt(args.Id)
    if not ent or not ent.canMove then
      return
    end
    local speed = tonumber(args.Speed) or tonumber(ent.unitProps.Speed) or 300.0
    if args.DestinationId then
      local dst = getEnt(args.DestinationId)
      if dst then
        ent.moveGoal = { x = dst.x, y = dst.y, speed = speed, successDist = tonumber(args.SuccessDistance) or 10.0 }
      end
    elseif args.Angle ~= nil then
      local rad = normalizeAngle(args.Angle) * DEG_TO_RAD
      local dist = tonumber(args.Distance) or speed
      ent.moveGoal = {
        x = ent.x + math.cos(rad) * dist,
        y = ent.y + math.sin(rad) * dist,
        speed = speed,
        successDist = tonumber(args.SuccessDistance) or 10.0,
      }
    end
  end

  function leaf2Impl.Stop(args)
    local ids = extractTargetIds(args)
    for i = 1, #ids do
      local ent = getEnt(ids[i])
      if ent then
        ent.vx, ent.vy = 0.0, 0.0
        ent.moveGoal = nil
      end
    end
  end

  function leaf2Impl.Halt(args)
    local ids = extractTargetIds(args)
    for i = 1, #ids do
      local ent = getEnt(ids[i])
      if ent then
        ent.vx, ent.vy, ent.vz = 0.0, 0.0, 0.0
        ent.moveGoal = nil
      end
    end
  end

  function leaf2Impl.Shift(args)
    args = args or {}
    local ent = getEnt(args.Id)
    if not ent then
      return
    end
    local dist = tonumber(args.Distance) or 0.0
    local rad = normalizeAngle(args.Angle or ent.angle) * DEG_TO_RAD
    ent.x = ent.x + math.cos(rad) * dist
    ent.y = ent.y + math.sin(rad) * dist
  end

  function leaf2Impl.Track(args)
    args = args or {}
    local ent = getEnt(args.Id)
    if ent then
      ent.attackTargetId = args.DestinationId
    end
  end

  function leaf2Impl.IsMoving(args)
    local ent = getEnt(args and args.Id)
    if not ent then
      return false
    end
    if ent.moveGoal ~= nil then
      return true
    end
    return (ent.vx * ent.vx + ent.vy * ent.vy) > 1e-4
  end

  -- Effects & Effect Blocks
  function leaf2Impl.AddEffectBlock(args)
    args = args or {}
    local ent = getEnt(args.Id or args.DestinationId)
    if ent and args.Name then
      ent.effectBlocks[args.Name] = true
    end
  end

  function leaf2Impl.RemoveEffectBlock(args)
    args = args or {}
    local ent = getEnt(args.Id or args.DestinationId)
    if ent and args.Name then
      ent.effectBlocks[args.Name] = nil
    end
  end

  function leaf2Impl.ApplyEffect(args)
    args = args or {}
    local targetId = args.DestinationId or args.Id
    local ent = getEnt(targetId)
    local effName = args.EffectName or args.Name
    if not ent or not effName then
      return false, "invalid_target_or_effect"
    end
    if ent.effectBlocks[effName] then
      return false, "effect_blocked:" .. effName
    end
    local props = args.DataProperties or {}
    local duration = tonumber(props.Duration or args.Duration)
    if not duration and props.DurationFrames then
      duration = tonumber(props.DurationFrames) / clock.hz
    end
    duration = duration or 1.0
    local existing = ent.effects[effName]
    local stacks = existing and (existing.stacks + 1) or (tonumber(args.Stacks) or 1)
    local maxStacks = tonumber(props.MaxStacks)
    if maxStacks and stacks > maxStacks then
      stacks = maxStacks
    end
    ent.effects[effName] = {
      name = effName,
      stacks = stacks,
      remainingSec = duration,
      duration = duration,
      modifier = tonumber(props.Modifier or args.Modifier) or 1.0,
      sourceId = args.Id,
      isVulnerability = props.IsVulnerability == true or args.IsVulnerability == true,
      wasBlockedAtApply = false,
      cancelable = props.Cancelable == true,
      properties = deepCopy(props),
    }
    return true
  end

  function leaf2Impl.ApplyEffectFromWeapon(args)
    return leaf2Impl.ApplyEffect(args)
  end

  function leaf2Impl.ClearEffect(args)
    args = args or {}
    local ids = extractTargetIds(args)
    for i = 1, #ids do
      local ent = getEnt(ids[i])
      if ent then
        if args.All then
          ent.effects = {}
        elseif args.Names then
          for _, n in ipairs(args.Names) do
            ent.effects[n] = nil
          end
        elseif args.Name or args.EffectName then
          ent.effects[args.Name or args.EffectName] = nil
        end
      end
    end
  end

  function leaf2Impl.HasEffect(args)
    args = args or {}
    local ent = getEnt(args.Id or args.DestinationId)
    local effName = args.EffectName or args.Name
    if not ent or not effName then
      return false
    end
    return ent.effects[effName] ~= nil
  end

  function leaf2Impl.ModifyEffect(args)
    args = args or {}
    local ent = getEnt(args.Id or args.DestinationId)
    local effName = args.Name or args.EffectName
    if ent and effName and ent.effects[effName] then
      local eff = ent.effects[effName]
      if args.Duration then
        eff.remainingSec = tonumber(args.Duration)
      end
      if args.Modifier then
        eff.modifier = tonumber(args.Modifier)
      end
    end
  end

  function leaf2Impl.GetEffectTimeRemaining(args)
    args = args or {}
    local ent = getEnt(args.Id or args.DestinationId)
    local effName = args.EffectName or args.Name
    if not ent or not effName or not ent.effects[effName] then
      return 0.0
    end
    return math.max(0.0, ent.effects[effName].remainingSec)
  end

  function leaf2Impl.NotifyOnEffectExpired(args)
    args = args or {}
    return registerNotify({
      kind = "effect_expired",
      id = args.Id or args.DestinationId,
      effectName = args.Name or args.EffectName,
      notify = args.Notify,
    })
  end

  -- Protection flags, charm, useable
  function leaf2Impl.SetInvulnerable(args)
    args = args or {}
    local flag = args.Flag or "_default"
    local ids = extractTargetIds(args)
    for i = 1, #ids do
      local ent = getEnt(ids[i])
      if ent then
        ent.invulnerableFlags[flag] = true
      end
    end
  end

  function leaf2Impl.SetVulnerable(args)
    args = args or {}
    local flag = args.Flag
    local ids = extractTargetIds(args)
    for i = 1, #ids do
      local ent = getEnt(ids[i])
      if ent then
        if flag then
          ent.invulnerableFlags[flag] = nil
        else
          ent.invulnerableFlags = {}
        end
      end
    end
  end

  function leaf2Impl.IsInvulnerable(args)
    local ent = getEnt(args and args.Id)
    if not ent then
      return false
    end
    if countSet(ent.invulnerableFlags) > 0 then
      return true
    end
    for _, eff in pairs(ent.effects) do
      if eff.properties and eff.properties.Type == "INVULNERABLE" then
        return true
      end
    end
    return false
  end

  function leaf2Impl.SetUntargetable(args)
    args = args or {}
    local flag = args.Flag or "_default"
    local ids = extractTargetIds(args)
    for i = 1, #ids do
      local ent = getEnt(ids[i])
      if ent then
        ent.untargetableFlags[flag] = true
      end
    end
  end

  function leaf2Impl.SetTargetable(args)
    args = args or {}
    local flag = args.Flag
    local ids = extractTargetIds(args)
    for i = 1, #ids do
      local ent = getEnt(ids[i])
      if ent then
        if flag then
          ent.untargetableFlags[flag] = nil
        else
          ent.untargetableFlags = {}
        end
      end
    end
  end

  function leaf2Impl.IsUntargetable(args)
    local ent = getEnt(args and args.Id)
    return ent ~= nil and countSet(ent.untargetableFlags) > 0
  end

  function leaf2Impl.IsCharmed(args)
    local ent = getEnt(args and args.Id)
    return ent ~= nil and ent.charmed == true
  end

  function leaf2Impl.GetCharmDuration(args)
    local ent = getEnt(args and args.Id)
    return ent and ent.charmDuration or 0.0
  end

  function leaf2Impl.SwitchAllegiance(args)
    args = args or {}
    local ent = getEnt(args.Id)
    if ent then
      ent.allegiance = (ent.allegiance == "hero") and "enemy" or "hero"
      ent.charmed = not ent.charmed
    end
  end

  function leaf2Impl.UseableOn(args)
    local ids = extractTargetIds(args)
    for i = 1, #ids do
      local ent = getEnt(ids[i])
      if ent then
        ent.useable = true
      end
    end
  end

  function leaf2Impl.UseableOff(args)
    local ids = extractTargetIds(args)
    for i = 1, #ids do
      local ent = getEnt(ids[i])
      if ent then
        ent.useable = false
      end
    end
  end

  function leaf2Impl.IsUseable(args)
    local ent = getEnt(args and args.Id)
    return ent ~= nil and ent.useable == true
  end

  function leaf2Impl.GetUseTargetId(args)
    local ent = getEnt(args and args.Id)
    return ent and ent.useTargetId or 0
  end

  function leaf2Impl.ClearUseTarget(args)
    local ent = getEnt(args and args.Id)
    if ent then
      ent.useTargetId = nil
    end
  end

  -- Properties: Unit / Thing / Life / MoveAI / Interact / Obstacle / Weapon / Projectile / Effect
  function leaf2Impl.SetUnitProperty(args)
    args = args or {}
    local ids = extractTargetIds(args)
    for i = 1, #ids do
      local ent = getEnt(ids[i])
      if ent and args.Property then
        ent.unitProps[args.Property] = applyChangeType(ent.unitProps[args.Property], args.Value, args.ValueChangeType)
      end
    end
  end

  function leaf2Impl.GetUnitProperty(args)
    args = args or {}
    local ent = getEnt(args.Id or args.DestinationId)
    if not ent or not args.Property then
      return nil
    end
    if ent.unitProps[args.Property] ~= nil then
      return ent.unitProps[args.Property]
    end
    local unitData = sjson:getUnit(ent.name)
    return unitData and unitData[args.Property] or nil
  end

  function leaf2Impl.SetThingProperty(args)
    args = args or {}
    local ids = extractTargetIds(args)
    for i = 1, #ids do
      local ent = getEnt(ids[i])
      if ent and args.Property then
        ent.thingProps[args.Property] = applyChangeType(ent.thingProps[args.Property], args.Value, args.ValueChangeType)
      end
    end
  end

  function leaf2Impl.SetLifeProperty(args)
    args = args or {}
    local ids = extractTargetIds(args)
    for i = 1, #ids do
      local ent = getEnt(ids[i])
      if ent and args.Property then
        ent.lifeProps[args.Property] = applyChangeType(ent.lifeProps[args.Property], args.Value, args.ValueChangeType)
      end
    end
  end

  function leaf2Impl.SetMoveAIProperty(args)
    args = args or {}
    local ids = extractTargetIds(args)
    for i = 1, #ids do
      local ent = getEnt(ids[i])
      if ent and args.Property then
        ent.moveAIProps[args.Property] = applyChangeType(ent.moveAIProps[args.Property], args.Value, args.ValueChangeType)
      end
    end
  end

  function leaf2Impl.GetMoveAIProperty(args)
    args = args or {}
    local ent = getEnt(args.Id or args.DestinationId)
    return ent and args.Property and ent.moveAIProps[args.Property] or nil
  end

  function leaf2Impl.SetInteractProperty(args)
    args = args or {}
    local ids = extractTargetIds(args)
    for i = 1, #ids do
      local ent = getEnt(ids[i])
      if ent and args.Property then
        ent.interactProps[args.Property] = args.Value
      end
    end
  end

  function leaf2Impl.SetObstacleProperty(args)
    args = args or {}
    local ids = extractTargetIds(args)
    for i = 1, #ids do
      local ent = getEnt(ids[i])
      if ent and args.Property then
        ent.obstacleProps[args.Property] = args.Value
      end
    end
  end

  function leaf2Impl.SetWeaponProperty(args)
    args = args or {}
    local ids = extractTargetIds(args)
    local wname = args.WeaponName or "_default"
    for i = 1, #ids do
      local ent = getEnt(ids[i])
      if ent and args.Property then
        ent.weaponProps[wname] = ent.weaponProps[wname] or {}
        local base = ent.weaponProps[wname][args.Property]
        if base == nil then
          local wdata = sjson:getWeapon(wname)
          base = wdata and wdata[args.Property]
        end
        ent.weaponProps[wname][args.Property] = applyChangeType(base, args.Value, args.ValueChangeType)
      end
    end
  end

  function leaf2Impl.GetWeaponProperty(args)
    args = args or {}
    local ent = getEnt(args.Id or args.DestinationId)
    local wname = args.WeaponName or "_default"
    if ent and ent.weaponProps[wname] and ent.weaponProps[wname][args.Property] ~= nil then
      return ent.weaponProps[wname][args.Property]
    end
    local wdata = sjson:getWeapon(wname)
    return wdata and wdata[args.Property] or nil
  end

  function leaf2Impl.SetProjectileProperty(args)
    args = args or {}
    if args.ProjectileId and world.projectiles[args.ProjectileId] then
      local p = world.projectiles[args.ProjectileId]
      p.props[args.Property] = applyChangeType(p.props[args.Property], args.Value, args.ValueChangeType)
      return
    end
    local ids = extractTargetIds(args)
    local key = args.ProjectileName or args.WeaponName or "_default"
    for i = 1, #ids do
      local ent = getEnt(ids[i])
      if ent and args.Property then
        ent.projectileProps[key] = ent.projectileProps[key] or {}
        local base = ent.projectileProps[key][args.Property]
        if base == nil then
          local pdata = sjson:getProjectile(key)
          if not pdata and args.WeaponName then
            local wdata = sjson:getWeapon(args.WeaponName)
            if wdata and wdata.Projectile then
              pdata = sjson:getProjectile(wdata.Projectile)
            end
          end
          base = pdata and pdata[args.Property]
        end
        ent.projectileProps[key][args.Property] = applyChangeType(base, args.Value, args.ValueChangeType)
      end
    end
  end

  function leaf2Impl.GetProjectileProperty(args)
    args = args or {}
    if args.ProjectileId and world.projectiles[args.ProjectileId] then
      return world.projectiles[args.ProjectileId].props[args.Property]
    end
    local ent = getEnt(args.Id or args.DestinationId)
    local key = args.ProjectileName or args.WeaponName or "_default"
    if ent and ent.projectileProps[key] and ent.projectileProps[key][args.Property] ~= nil then
      return ent.projectileProps[key][args.Property]
    end
    local pdata = sjson:getProjectile(key)
    if not pdata and args.WeaponName then
      local wdata = sjson:getWeapon(args.WeaponName)
      if wdata and wdata.Projectile then
        pdata = sjson:getProjectile(wdata.Projectile)
      end
    end
    return pdata and pdata[args.Property] or nil
  end

  function leaf2Impl.SetEffectProperty(args)
    args = args or {}
    local ids = extractTargetIds(args)
    local key = args.EffectName or args.WeaponName or "_default"
    for i = 1, #ids do
      local ent = getEnt(ids[i])
      if ent and args.Property then
        ent.effectProps[key] = ent.effectProps[key] or {}
        ent.effectProps[key][args.Property] = applyChangeType(ent.effectProps[key][args.Property], args.Value, args.ValueChangeType)
      end
    end
  end

  -- Data value queries backed by SjsonLoader
  function leaf2Impl.GetWeaponDataValue(args)
    args = args or {}
    local wdata = sjson:getWeapon(args.Name or args.WeaponName)
    return wdata and wdata[args.Property] or nil
  end

  function leaf2Impl.GetProjectileDataValue(args)
    args = args or {}
    local pdata = sjson:getProjectile(args.Name or args.ProjectileName)
    return pdata and pdata[args.Property] or nil
  end

  function leaf2Impl.GetUnitDataValue(args)
    args = args or {}
    local ent = getEnt(args.Id)
    local udata = sjson:getUnit(args.Name or (ent and ent.name))
    return udata and udata[args.Property] or nil
  end

  function leaf2Impl.GetThingDataValue(args)
    args = args or {}
    local ent = getEnt(args.Id)
    if ent and ent.thingProps[args.Property] ~= nil then
      return ent.thingProps[args.Property]
    end
    local udata = sjson:getUnit(args.Name or (ent and ent.name))
    return udata and udata.Thing and udata.Thing[args.Property] or nil
  end

  function leaf2Impl.GetLifeDataValue(args)
    args = args or {}
    local ent = getEnt(args.Id)
    if ent and ent.lifeProps[args.Property] ~= nil then
      return ent.lifeProps[args.Property]
    end
    local udata = sjson:getUnit(args.Name or (ent and ent.name))
    return udata and udata.Life and udata.Life[args.Property] or nil
  end

  function leaf2Impl.GetBaseDataValue(args)
    args = args or {}
    return leaf2Impl.GetUnitDataValue(args)
  end

  function leaf2Impl.GetEffectDataValue(args)
    args = args or {}
    local wdata = sjson:getWeapon(args.WeaponName)
    if wdata and type(wdata.Effects) == "table" then
      for i = 1, #wdata.Effects do
        if wdata.Effects[i].Name == args.EffectName then
          return wdata.Effects[i][args.Property]
        end
      end
    end
    return nil
  end

  -- Weapons & Projectiles
  function leaf2Impl.EquipWeapon(args)
    args = args or {}
    local ent = getEnt(args.DestinationId or args.Id)
    if ent and args.Name then
      ent.equippedWeapons[args.Name] = true
    end
  end

  function leaf2Impl.UnequipWeapon(args)
    args = args or {}
    local ent = getEnt(args.DestinationId or args.Id)
    if ent then
      if args.Name then
        ent.equippedWeapons[args.Name] = nil
      elseif type(args.Names) == "table" then
        for i = 1, #args.Names do
          ent.equippedWeapons[args.Names[i]] = nil
        end
      end
    end
  end

  function leaf2Impl.SwapWeapon(args)
    args = args or {}
    local ent = getEnt(args.DestinationId or args.Id)
    if ent then
      if args.Name then
        ent.equippedWeapons[args.Name] = nil
      end
      if args.SwapWeaponName then
        ent.equippedWeapons[args.SwapWeaponName] = true
      end
    end
  end

  function leaf2Impl.ResetWeapon(args)
    args = args or {}
    local ent = getEnt(args.Id or args.DestinationId)
    if ent and args.Name then
      ent.weaponCharge[args.Name] = 0.0
    end
  end

  function leaf2Impl.RunWeaponMethod(args)
    args = args or {}
    local ent = getEnt(args.Id or args.DestinationId)
    if ent and args.Weapon and args.Method == "cancelCharge" then
      ent.weaponCharge[args.Weapon] = 0.0
    end
  end

  function leaf2Impl.GetWeaponChargeFraction(args)
    args = args or {}
    local ent = getEnt(args.Id or world.activeUnitId)
    local wname = args.Name or args.WeaponName
    if ent and wname then
      return ent.weaponCharge[wname] or 0.0
    end
    return 0.0
  end

  function leaf2Impl.CreateProjectileFromUnit(args)
    args = args or {}
    if world.projectileSpawnsBlocked then
      return 0
    end
    local owner = getEnt(args.Id)
    local pid = world.nextProjId
    world.nextProjId = world.nextProjId + 1
    local pdata = sjson:getProjectile(args.Name) or {}
    local speed = tonumber(args.Speed) or tonumber(pdata.Speed) or 1000.0
    local range = tonumber(args.Range) or tonumber(pdata.Range) or 600.0
    local angle = normalizeAngle(args.Angle or (owner and owner.angle) or 0)
    local rad = angle * DEG_TO_RAD
    world.projectiles[pid] = {
      id = pid,
      name = args.Name or "Projectile",
      ownerId = args.Id,
      x = owner and owner.x or (tonumber(args.X) or 0),
      y = owner and owner.y or (tonumber(args.Y) or 0),
      z = owner and owner.z or 0,
      vx = math.cos(rad) * speed,
      vy = math.sin(rad) * speed,
      speed = speed,
      range = range,
      traveled = 0.0,
      scale = tonumber(args.Scale) or 1.0,
      damageRadiusMul = 1.0,
      attachedTo = nil,
      armed = false,
      props = {},
    }
    return pid
  end

  function leaf2Impl.FireWeaponFromUnit(args)
    args = args or {}
    local wdata = sjson:getWeapon(args.Weapon)
    if wdata and wdata.Projectile then
      return leaf2Impl.CreateProjectileFromUnit({
        Name = wdata.Projectile,
        Id = args.Id,
        Angle = args.Angle,
      })
    end
    return 0
  end

  function leaf2Impl.ProjectileExists(args)
    args = args or {}
    if args.ProjectileId then
      return world.projectiles[args.ProjectileId] ~= nil
    end
    if args.Name then
      for _, p in pairs(world.projectiles) do
        if p.name == args.Name then
          return true
        end
      end
    end
    return false
  end

  function leaf2Impl.GetProjectileCount(args)
    args = args or {}
    local n = 0
    for _, p in pairs(world.projectiles) do
      if (not args.Name or p.name == args.Name) and (not args.Id or p.ownerId == args.Id) then
        n = n + 1
      end
    end
    return n
  end

  function leaf2Impl.ExpireProjectiles(args)
    args = args or {}
    local remove = {}
    for pid, p in pairs(world.projectiles) do
      local match = true
      if args.ProjectileId and pid ~= args.ProjectileId then
        match = false
      end
      if args.Name and p.name ~= args.Name then
        match = false
      end
      if args.Id and p.ownerId ~= args.Id then
        match = false
      end
      if match then
        remove[#remove + 1] = pid
      end
    end
    for i = 1, #remove do
      world.projectiles[remove[i]] = nil
    end
  end

  function leaf2Impl.ArmAndDetonateProjectiles(args)
    leaf2Impl.ExpireProjectiles(args)
  end

  function leaf2Impl.AttachProjectiles(args)
    args = args or {}
    for _, p in pairs(world.projectiles) do
      if (not args.Name or p.name == args.Name) and (not args.ProjectileId or p.id == args.ProjectileId) then
        p.attachedTo = args.DestinationId
      end
    end
  end

  function leaf2Impl.DetachProjectiles(args)
    args = args or {}
    for _, p in pairs(world.projectiles) do
      if (not args.Name or p.name == args.Name) and (not args.ProjectileId or p.id == args.ProjectileId) then
        p.attachedTo = nil
      end
    end
  end

  function leaf2Impl.RefreshProjectile(args)
    args = args or {}
    local p = args.ProjectileId and world.projectiles[args.ProjectileId]
    if p then
      p.traveled = 0.0
    end
  end

  function leaf2Impl.BlockProjectileSpawns(args)
    world.projectileSpawnsBlocked = not (args and args.Blocked == false)
  end

  function leaf2Impl.SetProjectileScale(args)
    args = args or {}
    local p = args.ProjectileId and world.projectiles[args.ProjectileId]
    if p and args.Fraction then
      p.scale = tonumber(args.Fraction) or p.scale
    end
  end

  function leaf2Impl.SetDamageRadiusMultiplier(args)
    args = args or {}
    local p = args.ProjectileId and world.projectiles[args.ProjectileId]
    if p and args.Fraction then
      p.damageRadiusMul = tonumber(args.Fraction) or p.damageRadiusMul
    end
  end

  function leaf2Impl.GetInProjectilesBlast(args)
    return {}
  end

  -- Groups & Spatial Queries
  function leaf2Impl.CreateGroup(args)
    args = args or {}
    if args.Name and not world.groups[args.Name] then
      world.groups[args.Name] = {}
      world.groupOrder[#world.groupOrder + 1] = args.Name
    end
  end

  function leaf2Impl.AddToGroup(args)
    args = args or {}
    local ids = extractTargetIds(args)
    local names = args.Names or (args.Name and { args.Name }) or {}
    for i = 1, #ids do
      for j = 1, #names do
        addToGroupInternal(ids[i], names[j])
      end
    end
  end

  function leaf2Impl.RemoveFromGroup(args)
    args = args or {}
    local ids = extractTargetIds(args)
    local names = args.Names or (args.Name and { args.Name }) or {}
    for i = 1, #ids do
      for j = 1, #names do
        removeFromGroupInternal(ids[i], names[j])
      end
    end
  end

  function leaf2Impl.GetGroupName(args)
    local ent = getEnt(args and args.Id)
    if not ent then
      return nil
    end
    for g in pairs(ent.groups) do
      return g
    end
    return nil
  end

  function leaf2Impl.GetGroupWithSubGroups(args)
    return args and args.Name and { args.Name } or {}
  end

  function leaf2Impl.InsertGroupBehind() end
  function leaf2Impl.InsertGroupInFront() end

  function leaf2Impl.GetIds(args)
    args = args or {}
    local out = {}
    if args.Name and world.groups[args.Name] then
      for id in pairs(world.groups[args.Name]) do
        if world.entities[id] then
          out[#out + 1] = id
        end
      end
    elseif type(args.Names) == "table" then
      local seen = {}
      for i = 1, #args.Names do
        local g = world.groups[args.Names[i]]
        if g then
          for id in pairs(g) do
            if world.entities[id] and not seen[id] then
              seen[id] = true
              out[#out + 1] = id
            end
          end
        end
      end
    end
    table.sort(out)
    return out
  end

  function leaf2Impl.GetIdsByType(args)
    args = args or {}
    local targets = {}
    if args.Name then
      targets[args.Name] = true
    end
    if type(args.Names) == "table" then
      for i = 1, #args.Names do
        targets[args.Names[i]] = true
      end
    end
    local out = {}
    for id, ent in pairs(world.entities) do
      if ent.active and targets[ent.name] then
        out[#out + 1] = id
      end
    end
    table.sort(out)
    return out
  end

  function leaf2Impl.GetInactiveIds(args)
    local out = {}
    for id, ent in pairs(world.entities) do
      if not ent.active then
        out[#out + 1] = id
      end
    end
    table.sort(out)
    return out
  end

  function leaf2Impl.GetInactiveIdsByType(args)
    args = args or {}
    local out = {}
    for id, ent in pairs(world.entities) do
      if not ent.active and (not args.Name or ent.name == args.Name) then
        out[#out + 1] = id
      end
    end
    table.sort(out)
    return out
  end

  function leaf2Impl.GetDistance(args)
    args = args or {}
    local a = getEnt(args.Id)
    local b = getEnt(args.DestinationId)
    if not a or not b then
      return math.huge
    end
    return distance2D(a, b)
  end

  function leaf2Impl.IsWithinDistance(args)
    args = args or {}
    local d = leaf2Impl.GetDistance(args)
    return d <= (tonumber(args.Distance) or 0)
  end

  function leaf2Impl.GetClosestIds(args)
    args = args or {}
    local origin = getEnt(args.Id)
    if not origin then
      return {}
    end
    local candidates = args.DestinationIds or {}
    local maxDist = tonumber(args.MaxDistance) or math.huge
    local scored = {}
    for i = 1, #candidates do
      local tid = candidates[i]
      local t = getEnt(tid)
      if t and t.alive and tid ~= origin.id then
        local d = distance2D(origin, t)
        if d <= maxDist then
          scored[#scored + 1] = { id = tid, dist = d }
        end
      end
    end
    table.sort(scored, function(a, b)
      if math.abs(a.dist - b.dist) > EPS then
        return a.dist < b.dist
      end
      return a.id < b.id
    end)
    local out = {}
    local count = tonumber(args.Count) or #scored
    for i = 1, math.min(count, #scored) do
      out[#out + 1] = scored[i].id
    end
    return out
  end

  function leaf2Impl.GetClosest(args)
    local ids = leaf2Impl.GetClosestIds(args)
    return ids[1] or 0
  end

  function leaf2Impl.GetClosestInactiveId(args)
    args = args or {}
    local origin = getEnt(args.Id)
    if not origin then
      return 0
    end
    local bestId, bestDist
    for id, ent in pairs(world.entities) do
      if not ent.active then
        local d = distance2D(origin, ent)
        if not bestDist or d < bestDist or (math.abs(d - bestDist) <= EPS and id < bestId) then
          bestDist = d
          bestId = id
        end
      end
    end
    return bestId or 0
  end

  function leaf2Impl.GetClosestUnitOfType(args)
    args = args or {}
    local ids = leaf2Impl.GetIdsByType({ Name = args.DestinationName })
    return leaf2Impl.GetClosest({ Id = args.Id, DestinationIds = ids, MaxDistance = args.MaxDistance })
  end

  function leaf2Impl.GetFarthest(args)
    args = args or {}
    local origin = getEnt(args.Id)
    if not origin then
      return 0
    end
    local candidates = args.DestinationIds or {}
    local bestId, bestDist
    for i = 1, #candidates do
      local tid = candidates[i]
      local t = getEnt(tid)
      if t and t.alive then
        local d = distance2D(origin, t)
        if not bestDist or d > bestDist or (math.abs(d - bestDist) <= EPS and tid < bestId) then
          bestDist = d
          bestId = tid
        end
      end
    end
    return bestId or 0
  end

  function leaf2Impl.GetIntersectingIds(args)
    args = args or {}
    local origin = getEnt(args.Id)
    if not origin then
      return {}
    end
    local radius = tonumber(args.Radius) or 50.0
    local out = {}
    for id, ent in pairs(world.entities) do
      if id ~= origin.id and ent.alive and distance2D(origin, ent) <= radius then
        out[#out + 1] = id
      end
    end
    table.sort(out)
    return out
  end

  function leaf2Impl.HasLineOfSight(args)
    args = args or {}
    local a = getEnt(args.Id)
    local b = getEnt(args.DestinationId)
    if not a or not b then
      return false
    end
    local mx = (a.x + b.x) * 0.5
    local my = (a.y + b.y) * 0.5
    return not isPointBlocked(mx, my)
  end

  function leaf2Impl.HasMarker(args)
    local ent = getEnt(args and args.Id)
    return ent ~= nil and args.Name ~= nil and ent.markers[args.Name] == true
  end

  function leaf2Impl.IsLocationBlocked(args)
    args = args or {}
    local x, y = 0, 0
    if args.Id then
      local ent = getEnt(args.Id)
      if ent then
        x, y = ent.x, ent.y
      end
    elseif type(args.Location) == "table" then
      x = tonumber(args.Location.X or args.Location.x) or 0
      y = tonumber(args.Location.Y or args.Location.y) or 0
    end
    return isPointBlocked(x, y)
  end

  function leaf2Impl.IsLocationValid(args)
    return not leaf2Impl.IsLocationBlocked(args)
  end

  -- Input block, control, scale, gravity, misc Leaf-2
  function leaf2Impl.AddInputBlock(args)
    local flag = (type(args) == "table" and args.Name) or "_default"
    world.inputBlocks[flag] = true
  end

  function leaf2Impl.RemoveInputBlock(args)
    if type(args) == "table" and args.All then
      world.inputBlocks = {}
      return
    end
    local flag = (type(args) == "table" and args.Name) or "_default"
    world.inputBlocks[flag] = nil
  end

  function leaf2Impl.IsInputAllowed()
    return countSet(world.inputBlocks) == 0
  end

  function leaf2Impl.ToggleControl() end
  function leaf2Impl.ToggleMove(args)
    args = args or {}
    local ent = getEnt(args.Id or world.activeUnitId)
    if ent then
      ent.canMove = args.Enabled ~= false
    end
  end

  function leaf2Impl.CanAttack(args)
    local ent = getEnt(args and args.Id)
    return ent ~= nil and ent.canAttack == true
  end

  function leaf2Impl.CanMove(args)
    local ent = getEnt(args and args.Id)
    return ent ~= nil and ent.canMove == true
  end

  function leaf2Impl.AddAutoLockTarget(args)
    args = args or {}
    local ent = getEnt(args.Id or world.activeUnitId)
    if ent and args.DestinationId then
      ent.autoLockTargets[args.DestinationId] = true
    end
  end

  function leaf2Impl.RemoveAutoLockTarget(args)
    args = args or {}
    local ent = getEnt(args.Id or world.activeUnitId)
    if ent and args.DestinationId then
      ent.autoLockTargets[args.DestinationId] = nil
    end
  end

  function leaf2Impl.ClearAutoLock(args)
    local ent = getEnt((args and args.Id) or world.activeUnitId)
    if ent then
      ent.autoLockTargets = {}
    end
  end

  function leaf2Impl.AddWeaponControl() end
  function leaf2Impl.CancelWeaponFireRequests() end
  function leaf2Impl.EndAllControlSwaps() end
  function leaf2Impl.EndBlinkWeapons() end
  function leaf2Impl.EndRamWeapons() end

  function leaf2Impl.AdjustSimulationSpeed(args)
    args = args or {}
    local frac = tonumber(args.Fraction)
    if frac ~= nil and frac >= 0 then
      clock:setTimeScale(frac)
    end
  end

  function leaf2Impl.SetNextWaveTime(args)
    world.nextWaveTime = tonumber(args and args.Time) or 0
  end

  function leaf2Impl.SetScale(args)
    args = args or {}
    local ids = extractTargetIds(args)
    local frac = tonumber(args.Fraction)
    for i = 1, #ids do
      local ent = getEnt(ids[i])
      if ent and frac then
        ent.scale = frac
      end
    end
  end

  function leaf2Impl.SetScaleX(args)
    args = args or {}
    local ids = extractTargetIds(args)
    local frac = tonumber(args.Fraction)
    for i = 1, #ids do
      local ent = getEnt(ids[i])
      if ent and frac then
        ent.scaleX = frac
      end
    end
  end

  function leaf2Impl.SetScaleY(args)
    args = args or {}
    local ids = extractTargetIds(args)
    local frac = tonumber(args.Fraction)
    for i = 1, #ids do
      local ent = getEnt(ids[i])
      if ent and frac then
        ent.scaleY = frac
      end
    end
  end

  function leaf2Impl.FlipHorizontal(args)
    local ids = extractTargetIds(args)
    for i = 1, #ids do
      local ent = getEnt(ids[i])
      if ent then
        ent.flipH = not ent.flipH
      end
    end
  end

  function leaf2Impl.FlipVertical(args)
    local ids = extractTargetIds(args)
    for i = 1, #ids do
      local ent = getEnt(ids[i])
      if ent then
        ent.flipV = not ent.flipV
      end
    end
  end

  function leaf2Impl.IsHorizontallyFlipped(args)
    local ent = getEnt(args and args.Id)
    return ent ~= nil and ent.flipH == true
  end

  function leaf2Impl.IgnoreGravity(args)
    local ids = extractTargetIds(args)
    for i = 1, #ids do
      local ent = getEnt(ids[i])
      if ent then
        ent.obeyGravity = false
        ent.ballisticZ = false
      end
    end
  end

  function leaf2Impl.ObeyGravity(args)
    local ids = extractTargetIds(args)
    for i = 1, #ids do
      local ent = getEnt(ids[i])
      if ent then
        ent.obeyGravity = true
        if ent.z > 0 then
          ent.ballisticZ = true
        end
      end
    end
  end

  function leaf2Impl.SetAsNonGridManaged(args)
    local ids = extractTargetIds(args)
    for i = 1, #ids do
      local ent = getEnt(ids[i])
      if ent then
        ent.nonGridManaged = true
      end
    end
  end

  function leaf2Impl.SetGeometry() end
  function leaf2Impl.RunPhysicsMethod() end

  function leaf2Impl.SwitchActiveUnit(args)
    world.activeUnitId = args and args.Id
  end

  function leaf2Impl.UpdateAttackTarget(args)
    args = args or {}
    local ent = getEnt(args.Id)
    if ent then
      ent.attackTargetId = args.DestinationId
    end
  end

  -- Notify watchers
  function leaf2Impl.CancelNotify(args)
    local name = type(args) == "table" and args.Name or args
    for nid, n in pairs(world.notifies) do
      if n.notify == name then
        world.notifies[nid] = nil
      end
    end
  end

  function leaf2Impl.NotifyOnCanAttack(args)
    args = args or {}
    return registerNotify({ kind = "can_attack", id = args.Id, notify = args.Notify })
  end

  function leaf2Impl.NotifyOnInputAllowed(args)
    args = args or {}
    return registerNotify({ kind = "input_allowed", notify = args.Notify })
  end

  function leaf2Impl.NotifyOnProjectilesDead(args)
    args = args or {}
    return registerNotify({ kind = "projectiles_dead", name = args.Name, notify = args.Notify })
  end

  function leaf2Impl.NotifyOnStopped(args)
    args = args or {}
    return registerNotify({ kind = "stopped", id = args.Id, notify = args.Notify })
  end

  function leaf2Impl.NotifyOnWeaponCharge(args)
    args = args or {}
    return registerNotify({
      kind = "weapon_charge",
      id = args.Id,
      weapon = args.WeaponName,
      chargeFraction = tonumber(args.ChargeFraction) or 1.0,
      notify = args.Notify,
    })
  end

  function leaf2Impl.NotifyWithinDistance(args)
    args = args or {}
    return registerNotify({
      kind = "within_distance",
      id = args.Id,
      destinationId = args.DestinationId,
      distance = tonumber(args.Distance) or 0,
      notify = args.Notify,
    })
  end

  function leaf2Impl.NotifyWithinDistanceAny(args)
    args = args or {}
    return registerNotify({
      kind = "within_distance_any",
      ids = args.Ids or { args.Id },
      destinationIds = args.DestinationIds or { args.DestinationId },
      distance = tonumber(args.Distance) or 0,
      notify = args.Notify,
    })
  end

  function leaf2Impl.NotifyOutsideDistance(args)
    args = args or {}
    return registerNotify({
      kind = "outside_distance",
      id = args.Id,
      destinationId = args.DestinationId,
      distance = tonumber(args.Distance) or 0,
      notify = args.Notify,
    })
  end

  function leaf2Impl.NotifyOutsideDistanceAll(args)
    args = args or {}
    return registerNotify({
      kind = "outside_distance_all",
      ids = args.Ids or { args.Id },
      destinationIds = args.DestinationIds or { args.DestinationId },
      distance = tonumber(args.Distance) or 0,
      notify = args.Notify,
    })
  end

  -- Clock, packages, checkpoints (in-memory only, zero retail Saved Games touch!)
  function leaf2Impl.GetTime()
    return clock:getTime()
  end

  function leaf2Impl.LoadPackages(args)
    args = args or {}
    local names = args.Names or (args.Name and { args.Name }) or {}
    for i = 1, #names do
      world.loadedPackages[names[i]] = true
    end
  end

  function leaf2Impl.UnloadPackages(args)
    args = args or {}
    local names = args.Names or (args.Name and { args.Name }) or {}
    for i = 1, #names do
      world.loadedPackages[names[i]] = nil
    end
  end

  function leaf2Impl.UnloadPackageGroup() end

  function leaf2Impl.LoadMapInternal(args)
    sim:emitTrigger("OnPreThingCreation", args or {})
    sim:emitTrigger("OnAnyLoad", args or {})
    return true
  end

  function leaf2Impl.SaveCheckpoint(args)
    local key = (type(args) == "table" and args.Name) or "_default"
    world.checkpoints[key] = {
      tick = clock.tick,
      worldTime = clock.worldTime,
      worldTimeUnmodified = clock.worldTimeUnmodified,
      clockRng = clock:snapshot(),
    }
    return true
  end

  function leaf2Impl.LoadCheckpoint(args)
    local key = (type(args) == "table" and args.Name) or "_default"
    local cp = world.checkpoints[key]
    if not cp then
      return false
    end
    clock:restore(cp.clockRng)
    env._worldTime = clock.worldTime
    env._worldTimeUnmodified = clock.worldTimeUnmodified
    return true
  end

  function leaf2Impl.ValidateCheckpoint(args)
    local key = (type(args) == "table" and args.Name) or "_default"
    return world.checkpoints[key] ~= nil
  end

  function leaf2Impl.SaveProfile()
    world.savedProfiles = world.savedProfiles + 1
    return true
  end

  -- 7 Lowercase Leaf-2 native bindings
  function leaf2Impl._isdebug()
    return false
  end

  function leaf2Impl._istool()
    return false
  end

  function leaf2Impl.random(id)
    return clock:random(id)
  end

  function leaf2Impl.randomgaussian(id)
    return clock:randomgaussian(id)
  end

  function leaf2Impl.randomint(low, high, id)
    return clock:randomint(low, high, id)
  end

  function leaf2Impl.randomseed(seed, id)
    return clock:randomseed(seed, id)
  end

  function leaf2Impl.savebinary(name, data)
    world.binarySaves[tostring(name)] = deepCopy(data)
    return true
  end

  -- Install all 177 Leaf-2 functions with deterministic stubs for any unspecified entry
  for i = 1, #LeafEnv.LEAF2_NAMES do
    local name = LeafEnv.LEAF2_NAMES[i]
    local fn = leaf2Impl[name]
    assert(fn ~= nil, "Missing Leaf-2 implementation for: " .. name)
    env[name] = wrapLeaf2(name, fn)
  end

  -- ==================== 3. Leaf-3 Bindings (81 items = 78 PascalCase + 3 lowercase) ====================

  local leaf3Special = {
    GetAvgFps = function() return 60 end,
    GetDisplayName = function() return "" end,
    GetLanguage = function() return "en" end,
    GetMixingId = function()
      metrics.layer3HandleSeq = metrics.layer3HandleSeq + 1
      return metrics.layer3HandleSeq
    end,
    GetScrollOffsetFraction = function() return 0.0 end,
    GetUsername = function() return "OfflineSim" end,
    HasDisplayName = function() return false end,
    PlaySound = function()
      metrics.layer3HandleSeq = metrics.layer3HandleSeq + 1
      return metrics.layer3HandleSeq
    end,
    -- Per §7.2: audio narrative decoupling never depends on playedSpeechId > 0
    PlaySpeech = function() return 0 end,
    CreateAnimation = function()
      metrics.layer3HandleSeq = metrics.layer3HandleSeq + 1
      return metrics.layer3HandleSeq
    end,
    SpawnScreenObstacle = function()
      metrics.layer3HandleSeq = metrics.layer3HandleSeq + 1
      return metrics.layer3HandleSeq
    end,
    CreateTextBox = function()
      metrics.layer3HandleSeq = metrics.layer3HandleSeq + 1
      return metrics.layer3HandleSeq
    end,
    CreateFormatContainer = function()
      metrics.layer3HandleSeq = metrics.layer3HandleSeq + 1
      return metrics.layer3HandleSeq
    end,
    utf8strlen = function(s) return utf8CodepointCount(s) end,
  }

  for i = 1, #LeafEnv.LEAF3_NAMES do
    local name = LeafEnv.LEAF3_NAMES[i]
    if name == "SetConfigOption" then
      -- Per §8.3.3: SetConfigOption("FlipMapThings", flipped) writes M-02 map flip state
      -- (even when Layer 3 is stripped); all other SetConfigOption keys are pure Leaf-3 no-ops.
      env.SetConfigOption = function(a, b)
        local key, val
        if type(a) == "table" then
          key, val = a.Name, a.Value
        else
          key, val = a, b
        end
        if key == "FlipMapThings" then
          stats.leaf2Calls = stats.leaf2Calls + 1
          stats.byName.SetConfigOption = (stats.byName.SetConfigOption or 0) + 1
          world.flipMapThings = not not val
          return
        end
        if not stripLayer3 then
          stats.leaf3Calls = stats.leaf3Calls + 1
          stats.byName.SetConfigOption = (stats.byName.SetConfigOption or 0) + 1
        end
      end
    else
      env[name] = wrapLeaf3(name, leaf3Special[name])
    end
  end

  -- ==================== Simulation Stepping & Trigger/Notify Engine ====================

  function sim:onNotify(notifyName, handler)
    self.notifyHandlers[notifyName] = self.notifyHandlers[notifyName] or {}
    self.notifyHandlers[notifyName][#self.notifyHandlers[notifyName] + 1] = handler
  end

  function sim:onTrigger(triggerName, handler)
    self.triggerHandlers[triggerName] = self.triggerHandlers[triggerName] or {}
    self.triggerHandlers[triggerName][#self.triggerHandlers[triggerName] + 1] = handler
  end

  function sim:emitTrigger(triggerName, args)
    local rec = {
      name = triggerName,
      args = deepCopy(args),
      tick = clock.tick,
      worldTime = clock.worldTime,
      worldTimeUnmodified = clock.worldTimeUnmodified,
    }
    world.triggerLog[#world.triggerLog + 1] = rec
    metrics.triggersEmitted = metrics.triggersEmitted + 1
    local handlers = self.triggerHandlers[triggerName]
    if handlers then
      for i = 1, #handlers do
        handlers[i](rec.args, self, rec)
      end
    end
    return rec
  end

  function sim:getEntity(id)
    return world.entities[id]
  end

  function sim:getNotifyLog()
    return world.notifyLog
  end

  function sim:getTriggerLog()
    return world.triggerLog
  end

  -- Deterministic Layer-2 state snapshot (100% invariant to Layer-3 calls / stripLayer3!)
  function sim:snapshotWorld()
    local ents = {}
    for id, e in pairs(world.entities) do
      ents[id] = {
        id = e.id,
        name = e.name,
        kind = e.kind,
        x = e.x,
        y = e.y,
        z = e.z,
        vx = e.vx,
        vy = e.vy,
        vz = e.vz,
        angle = e.angle,
        goalAngle = e.goalAngle,
        alive = e.alive,
        active = e.active,
        useable = e.useable,
        scale = e.scale,
        flipH = e.flipH,
        flipV = e.flipV,
        effects = deepCopy(e.effects),
        effectBlocks = deepCopy(e.effectBlocks),
        invulnerableFlags = deepCopy(e.invulnerableFlags),
        untargetableFlags = deepCopy(e.untargetableFlags),
        unitProps = deepCopy(e.unitProps),
        weaponProps = deepCopy(e.weaponProps),
        projectileProps = deepCopy(e.projectileProps),
        anim = deepCopy(e.anim),
      }
    end
    return {
      tick = clock.tick,
      worldTime = clock.worldTime,
      worldTimeUnmodified = clock.worldTimeUnmodified,
      flipMapThings = world.flipMapThings,
      inputBlocks = deepCopy(world.inputBlocks),
      entities = ents,
      projectiles = deepCopy(world.projectiles),
      notifyLog = deepCopy(world.notifyLog),
    }
  end

  -- Retail-faithful combat damage helper consuming the 35-key GetConfigOptionValue Oracle
  -- (CombatLogic.lua:1331-1332 DamageTakenMultiplier, :1416-1417 DamageMultiplier, :1463 EasyModeResistanceCap)
  function sim:computeDamage(spec)
    assert(type(spec) == "table", "computeDamage requires spec table")
    local amount = tonumber(spec.baseDamage) or 0.0
    if spec.isHeroOutgoing then
      amount = amount * env.GetConfigOptionValue({ Name = "DamageMultiplier" })
    end
    if spec.isHeroIncoming then
      amount = amount * env.GetConfigOptionValue({ Name = "DamageTakenMultiplier" })
      if env.GetConfigOptionValue({ Name = "EasyMode" }) then
        local level = tonumber(spec.easyModeLevel) or 0
        local rawResist = 0.20 + 0.02 * level
        local cap = env.GetConfigOptionValue({ Name = "EasyModeResistanceCap" })
        local resist = math.min(cap, rawResist)
        amount = amount * (1.0 - resist)
      end
    end
    return amount
  end

  function sim:step(dt)
    dt = dt or clock.defaultDt
    local stepRes = clock:step(dt)
    local scaledDt = dt * clock.timeScale

    -- Sync dual-clock engine globals (§8.3.4)
    env._worldTime = clock.worldTime
    env._worldTimeUnmodified = clock.worldTimeUnmodified
    metrics.ticks = metrics.ticks + 1

    -- 1. Advance entity physics, rotation, Z-height, animations, and effects in deterministic ID order
    local entityIds = {}
    for id in pairs(world.entities) do
      entityIds[#entityIds + 1] = id
    end
    table.sort(entityIds)

    local expiredEffects = {}
    for i = 1, #entityIds do
      local ent = world.entities[entityIds[i]]
      if ent and ent.alive then
        -- Move goal integration
        if ent.moveGoal then
          local dx = ent.moveGoal.x - ent.x
          local dy = ent.moveGoal.y - ent.y
          local dist = math.sqrt(dx * dx + dy * dy)
          if dist <= ent.moveGoal.successDist then
            ent.x, ent.y = ent.moveGoal.x, ent.moveGoal.y
            ent.vx, ent.vy = 0.0, 0.0
            ent.moveGoal = nil
          else
            local moveDist = math.min(dist, ent.moveGoal.speed * scaledDt)
            ent.x = ent.x + (dx / dist) * moveDist
            ent.y = ent.y + (dy / dist) * moveDist
            ent.vx = (dx / dist) * ent.moveGoal.speed
            ent.vy = (dy / dist) * ent.moveGoal.speed
          end
        else
          -- Momentum & grip damping
          if ent.vx ~= 0 or ent.vy ~= 0 then
            ent.x = ent.x + ent.vx * scaledDt
            ent.y = ent.y + ent.vy * scaledDt
            local speed = math.sqrt(ent.vx * ent.vx + ent.vy * ent.vy)
            local decel = ent.grip * scaledDt
            if speed <= decel then
              ent.vx, ent.vy = 0.0, 0.0
            else
              local ratio = (speed - decel) / speed
              ent.vx = ent.vx * ratio
              ent.vy = ent.vy * ratio
            end
          end
        end

        -- Vertical Z tween or ballistic vz
        if ent.zTween then
          ent.zTween.elapsed = ent.zTween.elapsed + scaledDt
          local t = math.min(1.0, ent.zTween.elapsed / ent.zTween.duration)
          ent.z = ent.zTween.startZ + (ent.zTween.targetZ - ent.zTween.startZ) * t
          if t >= 1.0 - EPS then
            ent.z = ent.zTween.targetZ
            ent.zTween = nil
          end
        elseif ent.ballisticZ or ent.vz ~= 0 then
          ent.z = ent.z + ent.vz * scaledDt
          if ent.obeyGravity then
            ent.vz = ent.vz - 980.0 * scaledDt
            if ent.z <= 0 then
              ent.z = 0
              ent.vz = 0
              ent.ballisticZ = false
            end
          end
        end

        -- Rotation step toward goalAngle
        if ent.angle ~= ent.goalAngle then
          local delta = shortestAngleDelta(ent.angle, ent.goalAngle)
          local maxStep = ent.rotationSpeed * scaledDt
          if math.abs(delta) <= maxStep + EPS then
            ent.angle = ent.goalAngle
          else
            ent.angle = normalizeAngle(ent.angle + (delta > 0 and maxStep or -maxStep))
          end
        end

        -- Active animation clock step
        if ent.anim and ent.anim.active then
          ent.anim.elapsed = math.min(ent.anim.durationSec, ent.anim.elapsed + scaledDt * ent.anim.speed)
        end

        -- Active effects duration step
        local effNames = {}
        for effName in pairs(ent.effects) do
          effNames[#effNames + 1] = effName
        end
        table.sort(effNames)
        for j = 1, #effNames do
          local effName = effNames[j]
          local eff = ent.effects[effName]
          eff.remainingSec = eff.remainingSec - scaledDt
          if eff.remainingSec <= EPS then
            ent.effects[effName] = nil
            expiredEffects[#expiredEffects + 1] = { id = ent.id, effectName = effName }
          end
        end
      end
    end

    -- 2. Advance projectiles
    local projIds = {}
    for pid in pairs(world.projectiles) do
      projIds[#projIds + 1] = pid
    end
    table.sort(projIds)
    for i = 1, #projIds do
      local pid = projIds[i]
      local p = world.projectiles[pid]
      if p then
        local dx = p.vx * scaledDt
        local dy = p.vy * scaledDt
        p.x = p.x + dx
        p.y = p.y + dy
        p.traveled = p.traveled + math.sqrt(dx * dx + dy * dy)
        if p.traveled >= p.range - EPS then
          world.projectiles[pid] = nil
        end
      end
    end

    -- 3. Evaluate pending Notify watchers in deterministic nid order
    local nids = {}
    for nid in pairs(world.notifies) do
      nids[#nids + 1] = nid
    end
    table.sort(nids)

    local firedNotifies = {}
    for i = 1, #nids do
      local nid = nids[i]
      local w = world.notifies[nid]
      if w then
        local triggered = false
        local result = true

        if w.kind == "anim_time_remaining" then
          local ent = getEnt(w.id)
          if w.timeoutAt and clock.worldTime >= w.timeoutAt - EPS then
            triggered = true
            result = false
          elseif ent and ent.anim and (not w.animation or ent.anim.name == w.animation or ent.anim.rawName == w.animation) then
            local rem = ent.anim.durationSec - ent.anim.elapsed
            if rem <= w.remaining + EPS then
              triggered = true
              result = true
            end
          end
        elseif w.kind == "rotation_complete" then
          local ent = getEnt(w.id)
          if w.timeoutAt and clock.worldTime >= w.timeoutAt - EPS then
            triggered = true
            result = false
          elseif ent and math.abs(shortestAngleDelta(ent.angle, ent.goalAngle)) <= 0.5 then
            triggered = true
            result = true
          end
        elseif w.kind == "within_distance" then
          local a, b = getEnt(w.id), getEnt(w.destinationId)
          if a and b and distance2D(a, b) <= w.distance + EPS then
            triggered = true
            result = w.destinationId
          end
        elseif w.kind == "outside_distance" then
          local a, b = getEnt(w.id), getEnt(w.destinationId)
          if a and b and distance2D(a, b) > w.distance - EPS then
            triggered = true
            result = w.destinationId
          end
        elseif w.kind == "within_distance_any" then
          for _, aid in ipairs(w.ids) do
            local a = getEnt(aid)
            if a then
              for _, bid in ipairs(w.destinationIds) do
                local b = getEnt(bid)
                if b and distance2D(a, b) <= w.distance + EPS then
                  triggered = true
                  result = bid
                  break
                end
              end
            end
            if triggered then
              break
            end
          end
        elseif w.kind == "outside_distance_all" then
          local allOutside = true
          for _, aid in ipairs(w.ids) do
            local a = getEnt(aid)
            if a then
              for _, bid in ipairs(w.destinationIds) do
                local b = getEnt(bid)
                if b and distance2D(a, b) <= w.distance + EPS then
                  allOutside = false
                  break
                end
              end
            end
            if not allOutside then
              break
            end
          end
          if allOutside then
            triggered = true
            result = true
          end
        elseif w.kind == "effect_expired" then
          for j = 1, #expiredEffects do
            local ex = expiredEffects[j]
            if ex.id == w.id and (not w.effectName or ex.effectName == w.effectName) then
              triggered = true
              result = ex.effectName
              break
            end
          end
        elseif w.kind == "projectiles_dead" then
          if leaf2Impl.GetProjectileCount({ Name = w.name }) == 0 then
            triggered = true
            result = true
          end
        elseif w.kind == "stopped" then
          local ent = getEnt(w.id)
          if ent and not leaf2Impl.IsMoving({ Id = w.id }) then
            triggered = true
            result = true
          end
        elseif w.kind == "can_attack" then
          local ent = getEnt(w.id)
          if ent and ent.canAttack then
            triggered = true
            result = true
          end
        elseif w.kind == "input_allowed" then
          if leaf2Impl.IsInputAllowed() then
            triggered = true
            result = true
          end
        elseif w.kind == "weapon_charge" then
          local ent = getEnt(w.id)
          if ent and (ent.weaponCharge[w.weapon] or 0) >= w.chargeFraction - EPS then
            triggered = true
            result = true
          end
        end

        if triggered then
          world.notifies[nid] = nil
          firedNotifies[#firedNotifies + 1] = { notify = w.notify, result = result }
          fireNotify(w.notify, result)
        end
      end
    end

    return {
      tick = stepRes.tick,
      worldTime = stepRes.worldTime,
      worldTimeUnmodified = stepRes.worldTimeUnmodified,
      firedTimers = stepRes.fired,
      firedNotifies = firedNotifies,
    }
  end

  function sim:stepTicks(n, dt)
    local allTimers, allNotifies = {}, {}
    for _ = 1, n do
      local r = self:step(dt)
      for i = 1, #r.firedTimers do
        allTimers[#allTimers + 1] = r.firedTimers[i]
      end
      for i = 1, #r.firedNotifies do
        allNotifies[#allNotifies + 1] = r.firedNotifies[i]
      end
    end
    return {
      tick = clock.tick,
      worldTime = clock.worldTime,
      worldTimeUnmodified = clock.worldTimeUnmodified,
      firedTimers = allTimers,
      firedNotifies = allNotifies,
    }
  end

  return sim
end

return LeafEnv
