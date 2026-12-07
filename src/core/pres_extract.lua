-- src/core/pres_extract.lua
-- D137 §7.1–§7.3 Layer-2 Presentation State-Core Extractor.
--
-- Extracts gameplay state writes, entity/collision/invulnerability/sim-speed
-- mutations, and XH-03 gameplay timers out of retail *Presentation*.lua functions
-- into deterministic Layer-2 transactions, keeping visual/audio calls read-only.

local function loadMod(relPath, dotPath)
  if type(import) == "function" then
    return import(relPath)
  end
  return require(dotPath)
end

local PresExtract = {}
PresExtract.VERSION = 1

-- Cleaned pure-visual Row K set: strictly zero gameplay/DOF/timer/audio-record side effects.
PresExtract.PURE_VISUAL_ROW_K = {
  ScyllaFinalStandPresentation = true,
  SpellChargePresentation = true,
}

function PresExtract.isPureVisual(name)
  return type(name) == "string" and PresExtract.PURE_VISUAL_ROW_K[name] == true
end

local function ensureTable(parent, key)
  if type(parent[key]) ~= "table" then
    parent[key] = {}
  end
  return parent[key]
end

local function clamp(v, lo, hi)
  if v < lo then return lo end
  if v > hi then return hi end
  return v
end

local function getEnv(ctx)
  return type(ctx) == "table" and type(ctx.env) == "table" and ctx.env or nil
end

local function getClock(ctx)
  return type(ctx) == "table" and type(ctx.clock) == "table" and ctx.clock or nil
end

-- Resolve a real retail/runtime function on ctx.game (using rawget to avoid catch-all __index noops)
-- or directly on a plain ctx.env table.
local function getRealFn(ctx, name)
  if type(ctx) ~= "table" then return nil end
  if type(ctx.game) == "table" then
    local raw = rawget(ctx.game, name)
    return type(raw) == "function" and raw or nil
  end
  local env = getEnv(ctx)
  if env then
    local raw = rawget(env, name)
    if type(raw) == "function" then return raw end
    if getmetatable(env) == nil and type(env[name]) == "function" then
      return env[name]
    end
  end
  return nil
end

local function getState(ctx)
  if type(ctx) ~= "table" then return {} end
  ctx.state = type(ctx.state) == "table" and ctx.state or {}
  local s = ctx.state
  s.CurrentRun = type(s.CurrentRun) == "table" and s.CurrentRun or {}
  s.CurrentRun.Hero = type(s.CurrentRun.Hero) == "table" and s.CurrentRun.Hero or {}
  s.CurrentRun.CurrentRoom = type(s.CurrentRun.CurrentRoom) == "table" and s.CurrentRun.CurrentRoom or {}
  s.GameState = type(s.GameState) == "table" and s.GameState or {}
  s.MapState = type(s.MapState) == "table" and s.MapState or {}
  s.SessionMapState = type(s.SessionMapState) == "table" and s.SessionMapState or {}
  s.ActiveEnemies = type(s.ActiveEnemies) == "table" and s.ActiveEnemies or {}
  s.TimeScales = type(s.TimeScales) == "table" and s.TimeScales or { simSpeedChanges = {} }
  s.TimeScales.simSpeedChanges = type(s.TimeScales.simSpeedChanges) == "table" and s.TimeScales.simSpeedChanges or {}
  return s
end

local function findUnitByTypes(ctx, s, typeNames)
  local getIds = getRealFn(ctx, "GetIdsByType")
  if getIds then
    for i = 1, #typeNames do
      local ids = getIds({ Name = typeNames[i] })
      if type(ids) == "table" and ids[1] ~= nil then
        local id = ids[1]
        local unit = s.ActiveEnemies[id]
        return type(unit) == "table" and unit or nil, id
      end
    end
  end
  local wanted = {}
  for i = 1, #typeNames do wanted[typeNames[i]] = true end
  local keys = {}
  for id in pairs(s.ActiveEnemies) do keys[#keys + 1] = id end
  table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
  for i = 1, #keys do
    local id = keys[i]
    local unit = s.ActiveEnemies[id]
    if type(unit) == "table" and type(unit.Name) == "string" and wanted[unit.Name] then
      return unit, unit.ObjectId or id
    end
  end
  return nil, nil
end

local function checkRoomExitsReady(ctx, s)
  local room = s.CurrentRun and s.CurrentRun.CurrentRoom or nil
  local retailCheck = getRealFn(ctx, "CheckRoomExitsReady")
  if retailCheck then
    return retailCheck(room) == true
  end
  if type(s.CurrentRun.Hero) == "table" and s.CurrentRun.Hero.IsDead then
    return false
  end
  local req = s.MapState and s.MapState.RoomRequiredObjects
  if type(req) == "table" and next(req) ~= nil then
    return false
  end
  local screens = s.ActiveScreens
  if type(screens) == "table" then
    for _, screen in pairs(screens) do
      if type(screen) == "table" and screen.BlockExitsReady then
        return false
      end
    end
  end
  if type(room) == "table" and type(room.ActiveEncounters) == "table" then
    for _, enc in ipairs(room.ActiveEncounters) do
      if type(enc) == "table" and not enc.ExitsDontRequireCompleted and not enc.Completed then
        return false
      end
    end
  end
  return true
end

local function canUnitReceiveGift(ctx, unit)
  if type(unit) ~= "table" or unit.IsDead then return false end
  local retailGift = getRealFn(ctx, "CanReceiveGift")
  if retailGift then
    return retailGift(unit) == true
  end
  return unit.CanReceiveGift == true
end

local function emitVisual(ctx, fnName, args)
  local env = getEnv(ctx)
  if env and type(env[fnName]) == "function" then
    env[fnName](args)
  end
end

local function callEnv(env, fnName, ...)
  if env and type(env[fnName]) == "function" then
    return env[fnName](...)
  end
  return nil
end

-- Recompute effective simulation speed multiplier from M-07 simSpeedChanges map.
local function recomputeSimSpeed(ctx)
  local s = getState(ctx)
  local clock = getClock(ctx)
  local env = getEnv(ctx)
  local eff = 1.0
  local keys = {}
  for k in pairs(s.TimeScales.simSpeedChanges) do keys[#keys + 1] = k end
  table.sort(keys)
  for _, k in ipairs(keys) do
    local mul = s.TimeScales.simSpeedChanges[k]
    if type(mul) == "number" and mul > 0 then
      eff = eff * mul
    end
  end
  s.TimeScales.effectiveSimSpeed = eff
  if env and type(env.AdjustSimulationSpeed) == "function" then
    env.AdjustSimulationSpeed({ Fraction = eff })
  elseif clock and type(clock.setTimeScale) == "function" then
    clock:setTimeScale(eff)
  end
  return eff
end

-- Unlock room exits atomically (shared by HeraclesExit, UnlockRoomExits).
local function applyUnlockRoomExits(ctx)
  local s = getState(ctx)
  local env = getEnv(ctx)
  local room = s.CurrentRun.CurrentRoom
  room.ExitsUnlocked = true
  local doors = ensureTable(s.MapState, "OfferedExitDoors")
  local doorIds = {}
  for id in pairs(doors) do doorIds[#doorIds + 1] = id end
  table.sort(doorIds)
  for _, id in ipairs(doorIds) do
    local door = doors[id]
    if type(door) == "table" then
      door.ReadyToUse = true
      door.State = "unlocked"
    end
    if env and type(env.UseableOn) == "function" then
      env.UseableOn({ Id = id })
    end
  end
  -- InstantUseMoneyDrops (RoomLogic.lua:3814)
  local drops = s.MapState.PendingMoneyDrops
  local collected = 0
  if type(drops) == "table" and #drops > 0 then
    local res = ensureTable(s.GameState, "Resources")
    local gained = ensureTable(s.GameState, "LifetimeResourcesGained")
    for i = 1, #drops do
      local amt = tonumber(drops[i].amount or drops[i]) or 0
      if amt > 0 then
        res.Money = (res.Money or 0) + amt
        gained.Money = (gained.Money or 0) + amt
        collected = collected + amt
      end
    end
    s.MapState.PendingMoneyDrops = {}
  end
  emitVisual(ctx, "PlaySound", { Name = "/SFX/Menu Sounds/DoorUnlock" })
  return { exitsUnlocked = true, doorsUnlocked = #doorIds, moneyCollected = collected }
end

local function tryUnlockExitsIfReady(ctx, s)
  if not checkRoomExitsReady(ctx, s) then return false end
  local retailUnlock = getRealFn(ctx, "UnlockRoomExits")
  if retailUnlock then
    retailUnlock(s.CurrentRun, s.CurrentRun.CurrentRoom)
  end
  if s.CurrentRun.CurrentRoom.ExitsUnlocked ~= true then
    applyUnlockRoomExits(ctx)
  end
  return s.CurrentRun.CurrentRoom.ExitsUnlocked == true
end

local function clearRoomRequiredObject(s, objId)
  if objId == nil then return end
  ensureTable(s.MapState, "RoomRequiredObjects")[objId] = nil
  if type(s.CurrentRun.CurrentRoom.RoomRequiredObjects) == "table" then
    s.CurrentRun.CurrentRoom.RoomRequiredObjects[objId] = nil
  end
end

local function clearExitingNpc(ctx, s, env, npc, npcId)
  clearRoomRequiredObject(s, npcId)
  if npcId == nil then return end
  if env then
    callEnv(env, "UseableOff", { Id = npcId })
    callEnv(env, "SetUnitProperty", { DestinationId = npcId, Property = "CollideWithObstacles", Value = false })
    callEnv(env, "SetUnitProperty", { DestinationId = npcId, Property = "CollideWithUnits", Value = false })
    callEnv(env, "SetThingProperty", { DestinationId = npcId, Property = "StopsProjectiles", Value = false })
  end
  local refreshBtn = getRealFn(ctx, "RefreshUseButton")
  if refreshBtn then refreshBtn(npcId, npc) end
  local stopStatus = getRealFn(ctx, "StopStatusAnimation")
  if stopStatus and type(npc) == "table" then stopStatus(npc) end
end

-- Hub SpendResource + unlock transaction (4 Hub presentations in §7.1 Row F1).
local function executeHubPurchase(ctx, args, kind)
  args = args or {}
  local s = getState(ctx)
  local res = ensureTable(s.GameState, "Resources")
  local spent = ensureTable(s.GameState, "LifetimeResourcesSpent")
  local cost = type(args.cost) == "table" and args.cost or {}
  local resNames = {}
  for name in pairs(cost) do resNames[#resNames + 1] = name end
  table.sort(resNames)
  for _, name in ipairs(resNames) do
    local need = tonumber(cost[name]) or 0
    if need > 0 and (res[name] or 0) < need then
      return { ok = false, err = "insufficient_resource:" .. name }
    end
  end
  for _, name in ipairs(resNames) do
    local need = tonumber(cost[name]) or 0
    if need > 0 then
      res[name] = (res[name] or 0) - need
      spent[name] = (spent[name] or 0) + need
    end
  end
  local itemName = args.itemName or args.name
  if itemName ~= nil then
    if kind == "ghost_admin" or kind == "cosmetics" then
      ensureTable(s.GameState, "WorldUpgrades")[itemName] = true
      ensureTable(s.GameState, "WorldUpgradesAdded")[itemName] = true
      if kind == "ghost_admin" then
        s.GameState.LastGhostAdminPurchase = itemName
      end
    elseif kind == "familiar_costume" then
      ensureTable(s.GameState, "FamiliarCostumes")[args.familiarId or itemName] = itemName
    elseif kind == "music_player" then
      ensureTable(s.GameState, "UnlockedMusicPlayerSongs")[itemName] = true
    end
    local pins = s.GameState.StoreItemPins
    if type(pins) == "table" and pins[itemName] then
      ensureTable(s.GameState, "StoreItemPinsPurchased")[itemName] = true
    end
  end
  emitVisual(ctx, "CreateAnimation", { Name = "HubPurchaseSparkle" })
  emitVisual(ctx, "PlaySound", { Name = "/SFX/Menu Sounds/CauldronPurchase" })
  return { ok = true, kind = kind, itemName = itemName }
end

-- Typhon combat incursion/head attack coroutine extractor (PresentationBiomeQ.lua).
local function executeTyphonAttack(ctx, args, spec)
  args = args or {}
  local s = getState(ctx)
  local env = getEnv(ctx)
  local clock = getClock(ctx)
  local targetId = args.targetId or s.CurrentRun.Hero.ObjectId or 1
  local spawnId = args.attackerId
  if not spawnId and env and type(env.SpawnUnit) == "function" then
    spawnId = env.SpawnUnit({
      Name = spec.unitName,
      OffsetX = args.x or 600,
      OffsetY = args.y or 400,
      LocationX = args.x or 600,
      LocationY = args.y or 400,
    })
  end
  spawnId = spawnId or 9001
  s.ActiveEnemies[spawnId] = s.ActiveEnemies[spawnId] or {
    ObjectId = spawnId,
    Name = spec.unitName,
    Health = args.health or 500,
    MaxHealth = args.health or 500,
    IsDead = false,
  }
  if env and type(env.Move) == "function" and args.moveToTarget ~= false then
    env.Move({ Id = spawnId, DestinationId = targetId, Speed = args.speed or 480, SuccessDistance = 80 })
  end
  emitVisual(ctx, "CreateAnimation", { Name = spec.telegraphVfx, DestinationId = spawnId })
  emitVisual(ctx, "ShakeScreen", { Distance = 8, Speed = 300, Duration = 0.25 })

  local windupSec = tonumber(args.windupSec) or spec.defaultWindupSec
  local function fireProjectiles()
    local fired = {}
    for i = 1, #spec.projectiles do
      local projName = spec.projectiles[i]
      local pid
      if env and type(env.CreateProjectileFromUnit) == "function" then
        pid = env.CreateProjectileFromUnit({
          Name = projName,
          Id = spawnId,
          DestinationId = targetId,
          Angle = args.angle or 0,
        })
      end
      fired[#fired + 1] = { name = projName, id = pid }
    end
    local rec = ensureTable(s.MapState, "TyphonAttacksFired")
    rec[#rec + 1] = {
      attack = spec.attackName,
      attackerId = spawnId,
      projectiles = fired,
      tick = clock and clock.tick or 0,
    }
    emitVisual(ctx, "PlaySound", { Name = "/SFX/Enemy Sounds/TyphonAttack" })
  end

  local timerId
  if clock and windupSec > 0 then
    timerId = clock:scheduleTimer({
      kind = "typhon_attack_windup",
      delaySec = windupSec,
      clockDomain = "gameplay",
      priority = 40,
      targetKey = spawnId,
      payload = { t = "projectile_fire", projName = spec.projectiles[1] },
      callback = fireProjectiles,
    })
  else
    fireProjectiles()
  end
  return { ok = true, attack = spec.attackName, attackerId = spawnId, timerId = timerId }
end

-- ==================== Presentation State-Core Registry ====================

PresExtract.REGISTRY = {
  -- 1. ChronosPolymorphChallengeEndPresentation (EncounterPresentation.lua:735-861)
  ChronosPolymorphChallengeEndPresentation = function(ctx, args)
    args = args or {}
    local s = getState(ctx)
    local env = getEnv(ctx)
    local hero = s.CurrentRun.Hero
    local heroId = args.heroId or hero.ObjectId
    local encounter = type(args.encounter) == "table" and args.encounter
      or (args.CapturePointId ~= nil and args or nil)

    if hero.IsDead == true then
      return {
        ok = false,
        reason = "hero_dead",
        chronosDead = false,
        typhonCurseCleared = false,
        typhonAiWoken = false,
      }
    end

    local chronos = args.chronos or (args.chronosId ~= nil and s.ActiveEnemies[args.chronosId] or nil)
    local chronosId = args.chronosId or (type(chronos) == "table" and chronos.ObjectId or nil)
    if chronos == nil and chronosId == nil then
      chronos, chronosId = findUnitByTypes(ctx, s, { "Chronos_TyphonFight", "Chronos" })
    end

    local typhon = args.typhon or (args.typhonId ~= nil and s.ActiveEnemies[args.typhonId] or nil)
    local typhonId = args.typhonId or (type(typhon) == "table" and typhon.ObjectId or nil)
    if typhon == nil and typhonId == nil then
      typhon, typhonId = findUnitByTypes(ctx, s, { "TyphonHead" })
    end

    emitVisual(ctx, "FocusCamera", { Fraction = 0.85, Duration = 0.4 })
    emitVisual(ctx, "CreateAnimation", { Name = "ChronosPolymorphEndFx", DestinationId = heroId })
    emitVisual(ctx, "PlaySound", { Name = "/SFX/ChronosPolymorphEnd" })

    local markObj = getRealFn(ctx, "MarkObjectiveComplete")
    if markObj then markObj("CapturePointProgress") end
    if type(encounter) == "table" and encounter.CapturePointId ~= nil then
      local destroyFn = getRealFn(ctx, "Destroy")
        or (env and type(env.Destroy) == "function" and env.Destroy)
      if destroyFn then destroyFn({ Id = encounter.CapturePointId }) end
      encounter.CapturePointId = nil
    end

    hero.BabyPolymorph = false
    s.MapState.HostilePolymorph = nil
    if type(hero.ActiveEffects) == "table" then
      hero.ActiveEffects.ChronosPolymorphStun = nil
      hero.ActiveEffects.BabyPolymorph = nil
    end
    if env and heroId then
      callEnv(env, "ClearEffect", { Id = heroId, Name = "ChronosPolymorphStun" })
      callEnv(env, "ClearEffect", { Id = heroId, Name = "BabyPolymorph" })
    end

    -- Stop Chronos AI, remove death immunity & invoke real Kill (:755-763, :828-831)
    local chronosDead, killCalled = false, false
    local targetChronos = type(chronos) == "table" and chronos
      or (chronosId ~= nil and s.ActiveEnemies[chronosId] or nil)
    if type(targetChronos) == "table" or chronosId ~= nil then
      if type(targetChronos) == "table" then
        if targetChronos.AIThreadName ~= nil then
          local killTagged = getRealFn(ctx, "killTaggedThreads")
          local killWait = getRealFn(ctx, "killWaitUntilThreads")
          if killTagged then killTagged(targetChronos.AIThreadName) end
          if killWait then killWait(targetChronos.AIThreadName) end
        end
        targetChronos.AIBehavior = nil
        targetChronos.ActiveWeaponCombo = nil
        targetChronos.ChainedWeapon = nil
        targetChronos.ChainedWeaponOptions = nil
        targetChronos.ForcedWeaponInterrupt = nil
        targetChronos.CannotDieFromDamage = false
        if type(targetChronos.InvulnerableFlags) == "table" then
          targetChronos.InvulnerableFlags.ChronosPolymorph = nil
        end
      end
      if env and chronosId ~= nil then
        callEnv(env, "SetVulnerable", { Id = chronosId, Name = "ChronosPolymorph" })
        callEnv(env, "SetVulnerable", { Id = chronosId })
      end
      local killFn = getRealFn(ctx, "Kill")
      if killFn and type(targetChronos) == "table" then
        killFn(targetChronos)
        killCalled = true
      end
      if type(targetChronos) == "table" then
        if targetChronos.IsDead ~= true then
          targetChronos.Health = 0
          targetChronos.IsDead = true
        end
        chronosDead = targetChronos.IsDead == true
      end
    end

    -- Clear Typhon curse invulnerability (:845), unchain weapons & wake AI (:766-768, :857-859)
    local typhonCurseCleared, typhonAiWoken = false, false
    local targetTyphon = type(typhon) == "table" and typhon
      or (typhonId ~= nil and s.ActiveEnemies[typhonId] or nil)
    if type(targetTyphon) == "table" or typhonId ~= nil then
      if type(targetTyphon) == "table" then
        local setUnitVuln = getRealFn(ctx, "SetUnitVulnerable")
        if setUnitVuln then setUnitVuln(targetTyphon, "TyphonHeadChronosCurse") end
        if type(targetTyphon.InvulnerableFlags) == "table" then
          targetTyphon.InvulnerableFlags.TyphonHeadChronosCurse = nil
        end
        targetTyphon.ChainedWeapon = nil
        targetTyphon.ChainedWeaponOptions = nil
        targetTyphon.ForcedWeaponInterrupt = nil
        targetTyphon.Hiding = false
        targetTyphon.AIWakePending = true
        targetTyphon.AIActive = true
        if targetTyphon.AIThreadName ~= nil then
          local notifyFn = getRealFn(ctx, "notifyExistingWaiters")
          local setWaitFn = getRealFn(ctx, "SetThreadWait")
          if notifyFn then notifyFn(targetTyphon.AIThreadName) end
          if setWaitFn then setWaitFn(targetTyphon.AIThreadName, 0.01) end
        end
        typhonCurseCleared = true
        typhonAiWoken = true
      end
      if env and typhonId ~= nil and type(env.SetVulnerable) == "function" then
        env.SetVulnerable({ Id = typhonId, Name = "TyphonHeadChronosCurse" })
        typhonCurseCleared = true
      end
    end

    s.SessionMapState.ChronosPolymorphChallengeEndPresentation = nil
    local removeInputBlock = getRealFn(ctx, "RemoveInputBlock")
    if removeInputBlock then removeInputBlock({ Name = "ChronosPolymorphChallengeEndPresentation" }) end
    local setPlayerVuln = getRealFn(ctx, "SetPlayerVulnerable")
    if setPlayerVuln then setPlayerVuln("ChronosPolymorphChallengeEndPresentation") end

    return {
      ok = chronosDead or typhonCurseCleared or typhonAiWoken,
      chronosId = chronosId,
      typhonId = typhonId,
      chronosDead = chronosDead,
      killCalled = killCalled,
      typhonCurseCleared = typhonCurseCleared,
      typhonAiWoken = typhonAiWoken,
    }
  end,

  -- 2. HeraclesExit (EncounterPresentation.lua:1293-1386)
  HeraclesExit = function(ctx, args)
    args = args or {}
    local s = getState(ctx)
    local env = getEnv(ctx)
    local hero = s.CurrentRun.Hero

    local heracles = args.heracles or (args.heraclesId ~= nil and s.ActiveEnemies[args.heraclesId] or nil)
    local heraclesId = args.heraclesId or (type(heracles) == "table" and heracles.ObjectId or nil)
    if heracles == nil and heraclesId == nil then
      local getClosest = getRealFn(ctx, "GetClosestUnitOfType")
      if getClosest and hero and hero.ObjectId ~= nil then
        heraclesId = getClosest({ Id = hero.ObjectId, DestinationName = "NPC_Heracles_01" })
        if heraclesId ~= nil then heracles = s.ActiveEnemies[heraclesId] end
      end
      if heracles == nil and heraclesId == nil then
        heracles, heraclesId = findUnitByTypes(ctx, s, { "NPC_Heracles_01", "NPC_Heracles" })
      end
    end

    if type(heracles) ~= "table" and heraclesId == nil then
      return { ok = true, skipped = true, reason = "not_found", exitsUnlocked = false }
    end
    if type(heracles) == "table" and heracles.Exiting then
      return { ok = true, skipped = true, reason = "already_exiting", heraclesId = heraclesId, exitsUnlocked = false }
    end

    if args.SkipIfStillInteractable and type(heracles) == "table" then
      local textRec = type(s.GameState.TextLinesRecord) == "table" and s.GameState.TextLinesRecord or {}
      if type(heracles.NextInteractLines) == "table"
        and heracles.NextInteractLines.Name ~= nil
        and not textRec[heracles.NextInteractLines.Name] then
        return { ok = true, skipped = true, reason = "still_interactable", heraclesId = heraclesId, exitsUnlocked = false }
      end
      if canUnitReceiveGift(ctx, heracles) then
        clearRoomRequiredObject(s, heraclesId)
        return {
          ok = true,
          skipped = true,
          reason = "can_receive_gift",
          heraclesId = heraclesId,
          exitsUnlocked = tryUnlockExitsIfReady(ctx, s),
        }
      end
    end

    emitVisual(ctx, "CreateAnimation", { Name = "HeraclesLeapOutVfx", DestinationId = heraclesId })
    emitVisual(ctx, "PlaySound", { Name = "/SFX/HeraclesJump" })

    if type(heracles) == "table" then
      heracles.SpecialInteractFunctionName = nil
      heracles.CanReceiveGift = false
      heracles.Exiting = true
      heracles.Exited = true
      heracles.NextInteractLines = nil
      heracles.Mute = true
    end

    clearExitingNpc(ctx, s, env, heracles, heraclesId)

    if args.AnimationState ~= nil and heraclesId ~= nil then
      ensureTable(s.CurrentRun, "AnimationState")[heraclesId] = args.AnimationState
    end
    if not args.SkipObjective then
      local handlePylon = getRealFn(ctx, "HandlePylonObjective")
      if handlePylon then handlePylon(s.CurrentRun.CurrentRoom, args) end
    end
    local objSet = args.objectiveSet or args.ObjectiveSet
    if objSet then
      ensureTable(s.GameState, "CompletedObjectiveSets")[objSet] = true
    end

    return {
      ok = true,
      heraclesId = heraclesId,
      exitsUnlocked = tryUnlockExitsIfReady(ctx, s),
    }
  end,

  -- 3. AthenaExitPresentation (EncounterPresentation.lua:1543-1593)
  AthenaExitPresentation = function(ctx, args)
    args = args or {}
    local s = getState(ctx)
    local env = getEnv(ctx)
    local athena = args.athena or (args.athenaId ~= nil and s.ActiveEnemies[args.athenaId] or nil)
    local athenaId = args.athenaId or (type(athena) == "table" and athena.ObjectId or nil)
    if athena == nil and athenaId == nil then
      athena, athenaId = findUnitByTypes(ctx, s, { "NPC_Athena_01", "NPC_Athena" })
    end

    if type(athena) ~= "table" and athenaId == nil then
      return { ok = true, skipped = true, reason = "not_found", exitsUnlocked = false }
    end

    emitVisual(ctx, "CreateAnimation", { Name = "AthenaExitFlash", DestinationId = athenaId })
    emitVisual(ctx, "PlaySound", { Name = "/SFX/AthenaExit" })

    if type(athena) == "table" then
      athena.SpecialInteractFunctionName = nil
      athena.CanReceiveGift = false
      athena.NextInteractLines = nil
      athena.Mute = true
      athena.Exited = true
    end

    clearExitingNpc(ctx, s, env, athena, athenaId)
    if athenaId ~= nil and type(athena) == "table" then
      local removeIndicator = getRealFn(ctx, "RemoveScreenEdgeIndicator")
      if removeIndicator then removeIndicator(athena) end
    end

    local removeTimerBlock = getRealFn(ctx, "RemoveTimerBlock")
    if removeTimerBlock then removeTimerBlock(s.CurrentRun, "AthenaPresence") end
    ensureTable(s.CurrentRun, "BlockTimerFlags").AthenaPresence = nil

    return { ok = true, athenaId = athenaId, exitsUnlocked = false }
  end,

  -- 4. DeathAreaRestoredEntrance (PresentationBiomeI.lua:1682-1738 + RoomPresentation.lua:809-861)
  DeathAreaRestoredEntrance = function(ctx, args)
    args = args or {}
    local s = getState(ctx)
    local env = getEnv(ctx)
    local clock = getClock(ctx)
    local hero = s.CurrentRun.Hero
    local heroId = args.heroId or hero.ObjectId
    local destId = args.destObjId or s.CurrentRun.CurrentRoom.HeroEndPoint or 774447
    local walkDelaySec = tonumber(args.walkDelaySec) or 3.8
    local moveTimeoutSec = tonumber(args.moveTimeoutSec) or 2.0
    local walkSpeed = tonumber(args.walkSpeed) or 260
    local arriveDist = tonumber(args.arriveDistance) or 40

    emitVisual(ctx, "FadeOut", { Duration = 0.0 })
    emitVisual(ctx, "FadeIn", { Duration = 1.5 })
    emitVisual(ctx, "PanCamera", { Id = destId, Duration = 3.8 })
    emitVisual(ctx, "FocusCamera", { Fraction = 0.9, Duration = 3.8 })

    local lockName = "DeathAreaRestoredEntrance"
    if env then
      callEnv(env, "AddInputBlock", { Name = lockName })
      if heroId then
        callEnv(env, "SetUnitProperty", { DestinationId = heroId, Property = "CollideWithObstacles", Value = false })
        callEnv(env, "SetUnitProperty", { DestinationId = heroId, Property = "CollideWithUnits", Value = false })
        callEnv(env, "SetInvulnerable", { Id = heroId, Name = lockName })
      end
    end
    local invFlags = ensureTable(hero, "InvulnerableFlags")
    invFlags[lockName] = true
    local blk = ensureTable(s.SessionMapState, "InputBlocks")
    blk[lockName] = true
    local entrance = {
      phase = "pre_walk",
      lockedTick = clock and clock.tick or 0,
      walkStartTick = nil,
      unlockedTick = nil,
      destObjId = destId,
      collisionDisabled = true,
    }
    s.SessionMapState.RestoredEntrance = entrance

    local finishToken = "restored_entrance_finish_" .. tostring(heroId or 0)
    local finished = false
    local function finishWalk(reason)
      if finished then return end
      finished = true
      if clock then clock:cancelTimer(finishToken) end
      if env and heroId then
        if callEnv(env, "IdExists", { Id = destId }) and reason == "timeout" then
          local loc = callEnv(env, "GetLocation", { Id = destId })
          if type(loc) == "table" then
            callEnv(env, "Teleport", { Id = heroId, OffsetX = loc.X, OffsetY = loc.Y })
          end
        end
        callEnv(env, "Stop", { Id = heroId })
        callEnv(env, "SetUnitProperty", { DestinationId = heroId, Property = "CollideWithObstacles", Value = true })
        callEnv(env, "SetUnitProperty", { DestinationId = heroId, Property = "CollideWithUnits", Value = true })
        callEnv(env, "SetVulnerable", { Id = heroId, Name = lockName })
        callEnv(env, "RemoveInputBlock", { Name = lockName })
      end
      invFlags[lockName] = nil
      blk[lockName] = nil
      entrance.phase = "unlocked"
      entrance.collisionDisabled = false
      entrance.unlockedTick = clock and clock.tick or 0
      entrance.finishReason = reason
    end

    local function startWalk()
      entrance.phase = "walking"
      entrance.walkStartTick = clock and clock.tick or 0
      if env and heroId then
        callEnv(env, "Move", { Id = heroId, DestinationId = destId, Speed = walkSpeed, SuccessDistance = arriveDist })
        callEnv(env, "NotifyWithinDistance", {
          Id = heroId,
          DestinationId = destId,
          Distance = arriveDist,
          Notify = "RestoredEntranceArrived_" .. tostring(heroId),
        })
      end
      if clock then
        clock:scheduleTimer({
          kind = "restored_entrance_walk",
          delaySec = moveTimeoutSec,
          clockDomain = "gameplay",
          priority = 50,
          cancelToken = finishToken,
          targetKey = heroId,
          payload = {
            t = "scripted_move_end",
            destObjId = destId,
            restoreCollision = true,
            unlockReason = lockName,
          },
          callback = function() finishWalk("timeout") end,
        })
      else
        finishWalk("immediate")
      end
    end

    local timerId
    if clock and walkDelaySec > 0 then
      timerId = clock:scheduleTimer({
        kind = "restored_entrance_walk",
        delaySec = walkDelaySec,
        clockDomain = "gameplay",
        priority = 50,
        targetKey = heroId,
        payload = {
          t = "scripted_move_end",
          destObjId = destId,
          restoreCollision = true,
          unlockReason = lockName,
        },
        callback = startWalk,
      })
    else
      startWalk()
    end
    return { ok = true, timerId = timerId, entrance = entrance }
  end,

  -- 5. ContractExitPresentation (RoomPresentation.lua:3680-3745)
  ContractExitPresentation = function(ctx, args)
    args = args or {}
    local s = getState(ctx)
    local env = getEnv(ctx)
    local clock = getClock(ctx)
    local heroId = args.heroId or s.CurrentRun.Hero.ObjectId
    local doorId = args.doorId
    local firstMeeting = args.firstMeeting == true
    local waitSec = tonumber(args.waitSec) or (firstMeeting and 2.5 or 1.2)
    local lockName = "ContractExitPresentation"

    emitVisual(ctx, "CreateAnimation", { Name = "ContractExitPortalVfx", DestinationId = doorId })
    emitVisual(ctx, "PlaySound", { Name = "/SFX/ContractExit" })

    if env then
      callEnv(env, "AddInputBlock", { Name = lockName })
      if heroId then
        callEnv(env, "Stop", { Id = heroId })
        if doorId then
          callEnv(env, "AngleTowardTarget", { Id = heroId, DestinationId = doorId })
          s.CurrentRun.CurrentRoom.ExitAngle = callEnv(env, "GetAngleBetween", { Id = heroId, DestinationId = doorId })
        end
      end
    end
    local blk = ensureTable(s.SessionMapState, "InputBlocks")
    blk[lockName] = true
    s.SessionMapState.ContractExitCombatDisabled = true
    s.CurrentRun.CurrentRoom.ContractExitFirstMeeting = firstMeeting

    if args.voiceCue then
      local AudioDecouple = loadMod("core/audio_decouple.lua", "src.core.audio_decouple")
      AudioDecouple.playVoiceLines(ctx, {
        { Cue = args.voiceCue, PreLineWait = 0 },
      }, { context = "ContractExitPresentation" })
    end

    local function unlock()
      if env then callEnv(env, "RemoveInputBlock", { Name = lockName }) end
      blk[lockName] = nil
      s.SessionMapState.ContractExitCombatDisabled = false
      s.SessionMapState.ContractExitUnlockedTick = clock and clock.tick or 0
    end

    local timerId
    if clock and waitSec > 0 then
      timerId = clock:scheduleTimer({
        kind = "contract_exit_wait",
        delaySec = waitSec,
        clockDomain = "gameplay",
        priority = 50,
        targetKey = heroId,
        payload = { t = "flag_clear", flag = lockName },
        callback = unlock,
      })
    else
      unlock()
    end
    return { ok = true, timerId = timerId, firstMeeting = firstMeeting, waitSec = waitSec }
  end,

  -- 6. LastKillPresentation (CombatPresentation.lua:2511-2551)
  LastKillPresentation = function(ctx, args)
    args = args or {}
    local s = getState(ctx)
    local env = getEnv(ctx)
    local clock = getClock(ctx)
    local hero = s.CurrentRun.Hero
    local heroId = args.heroId or hero.ObjectId
    local slowFactor = tonumber(args.slowFactor) or 0.35
    local slowDurationSec = tonumber(args.slowDurationSec) or 0.45
    local invulnDurationSec = tonumber(args.invulnDurationSec) or 0.95

    emitVisual(ctx, "AdjustRadialBlurStrength", { Fraction = 1.5, Duration = 0.2 })
    emitVisual(ctx, "Flash", { Id = heroId, Speed = 2, MinFraction = 0, MaxFraction = 0.8, Duration = 0.2 })
    emitVisual(ctx, "PlaySound", { Name = "/SFX/LastKillSlow" })

    local invFlags = ensureTable(hero, "InvulnerableFlags")
    invFlags.LastKill = true
    if env and heroId then callEnv(env, "SetInvulnerable", { Id = heroId, Name = "LastKill" }) end
    s.TimeScales.simSpeedChanges.LastKill = slowFactor
    recomputeSimSpeed(ctx)
    s.SessionMapState.LastKill = {
      startedTick = clock and clock.tick or 0,
      slowFactor = slowFactor,
      slowEndedTick = nil,
      invulnEndedTick = nil,
    }

    local function endSlow()
      s.TimeScales.simSpeedChanges.LastKill = nil
      recomputeSimSpeed(ctx)
      s.SessionMapState.LastKill.slowEndedTick = clock and clock.tick or 0
    end

    local function endInvuln()
      invFlags.LastKill = nil
      if env and heroId then callEnv(env, "SetVulnerable", { Id = heroId, Name = "LastKill" }) end
      s.SessionMapState.LastKill.invulnEndedTick = clock and clock.tick or 0
    end

    local slowTimerId, invulnTimerId
    if clock then
      slowTimerId = clock:scheduleTimer({
        kind = "last_kill_window",
        delaySec = slowDurationSec,
        clockDomain = "unmodified",
        priority = 20,
        targetKey = heroId,
        payload = { t = "sim_speed_clear", slowId = "LastKill" },
        callback = endSlow,
      })
      invulnTimerId = clock:scheduleTimer({
        kind = "last_kill_window",
        delaySec = invulnDurationSec,
        clockDomain = "unmodified",
        priority = 25,
        targetKey = heroId,
        payload = { t = "flag_clear", flag = "LastKill" },
        callback = endInvuln,
      })
    else
      endSlow()
      endInvuln()
    end
    return { ok = true, slowTimerId = slowTimerId, invulnTimerId = invulnTimerId }
  end,

  -- 7. UnlockRoomExits (RoomLogic.lua:3810-3814)
  UnlockRoomExits = function(ctx, args)
    args = args or {}
    local clock = getClock(ctx)
    local delaySec = tonumber(args.delaySec)
    if delaySec == nil then delaySec = 0.5 end
    emitVisual(ctx, "PlaySound", { Name = "/SFX/EncounterClearFanfare" })
    if clock and delaySec > 0 then
      local timerId = clock:scheduleTimer({
        kind = "unlock_exits_delay",
        delaySec = delaySec,
        clockDomain = "gameplay",
        priority = 60,
        payload = { t = "unlock_exits" },
        callback = function() applyUnlockRoomExits(ctx) end,
      })
      return { ok = true, scheduled = true, timerId = timerId, delaySec = delaySec }
    end
    local res = applyUnlockRoomExits(ctx)
    res.ok = true
    res.scheduled = false
    return res
  end,

  -- 8. UpdatedBossHealthBarRecord (CombatPresentation.lua:466-474 & RunLogic.lua:2023-2024)
  UpdatedBossHealthBarRecord = function(ctx, args)
    args = args or {}
    local s = getState(ctx)
    local boss = args.boss or {}
    local bossName = args.bossName or boss.Name or "Boss"
    local isDead = args.isDead == true or args.IsDead == true or boss.IsDead == true
    local ratio
    if isDead then
      ratio = 0
    else
      local hp = tonumber(args.health ~= nil and args.health or boss.Health) or 0
      local maxHp = tonumber(args.maxHealth ~= nil and args.maxHealth or boss.MaxHealth) or 1
      ratio = maxHp > 0 and clamp(hp / maxHp, 0, 1) or 0
    end

    emitVisual(ctx, "ModifyTextBox", { Id = args.barId or 1, Text = bossName })
    emitVisual(ctx, "SetScaleX", { Id = args.barId or 1, Fraction = ratio })

    ensureTable(s.CurrentRun, "BossHealthBarRecord")[bossName] = ratio
    if args.commitToGameState == true then
      ensureTable(s.GameState, "LastBossHealthBarRecord")[bossName] = ratio
    end
    return { ok = true, bossName = bossName, ratio = ratio }
  end,

  -- 9. FamiliarPresentation (FamiliarPresentation.lua:818-864)
  FamiliarPresentation = function(ctx, args)
    args = args or {}
    local s = getState(ctx)
    local env = getEnv(ctx)
    local clock = getClock(ctx)
    local hero = s.CurrentRun.Hero
    local heroId = args.heroId or hero.ObjectId
    local seat = args.seat or 1
    local slowFactor = tonumber(args.slowFactor) or 0.01
    local cancelWindowSec = tonumber(args.cancelWindowSec) or 0.06
    local durationSec = tonumber(args.durationSec) or 0.45
    local token = args.cancelToken or ("familiar_guard_" .. tostring(seat))

    emitVisual(ctx, "CreateAnimation", { Name = "PolecatGuardFlash", DestinationId = heroId })
    emitVisual(ctx, "PlaySound", { Name = "/SFX/FamiliarGuard" })

    local invFlags = ensureTable(hero, "InvulnerableFlags")
    invFlags.FamiliarGuard = true
    if env and heroId then callEnv(env, "SetInvulnerable", { Id = heroId, Name = "FamiliarGuard" }) end
    s.TimeScales.simSpeedChanges.FamiliarGuard = slowFactor
    recomputeSimSpeed(ctx)

    local guard = {
      active = true,
      canceled = false,
      completed = false,
      token = token,
      heroId = heroId,
      slowFactor = slowFactor,
      cancelWindowSec = cancelWindowSec,
      startedAtUnmodified = clock and clock.worldTimeUnmodified or 0,
      startedTick = clock and clock.tick or 0,
      endedTick = nil,
    }
    s.SessionMapState.FamiliarGuard = guard

    local function finishGuard(wasCanceled)
      if not guard.active then return end
      guard.active = false
      guard.canceled = wasCanceled == true
      guard.completed = not guard.canceled
      guard.endedTick = clock and clock.tick or 0
      s.TimeScales.simSpeedChanges.FamiliarGuard = nil
      recomputeSimSpeed(ctx)
      invFlags.FamiliarGuard = nil
      if env and heroId then callEnv(env, "SetVulnerable", { Id = heroId, Name = "FamiliarGuard" }) end
    end
    guard._finish = finishGuard

    local timerId
    if clock and durationSec > 0 then
      timerId = clock:scheduleTimer({
        kind = "familiar_guard_slow",
        delaySec = durationSec,
        clockDomain = "unmodified",
        priority = 15,
        cancelToken = token,
        targetKey = heroId,
        payload = { t = "sim_speed_clear", slowId = "FamiliarGuard" },
        callback = function() finishGuard(false) end,
      })
    else
      finishGuard(false)
    end
    guard.timerId = timerId
    return { ok = true, token = token, timerId = timerId, guard = guard }
  end,

  -- 10. SpellBloodMoonBeamHitPresentation (SpellPresentation.lua:446-456)
  SpellBloodMoonBeamHitPresentation = function(ctx, args)
    args = args or {}
    local s = getState(ctx)
    local env = getEnv(ctx)
    local heroId = args.heroId or s.CurrentRun.Hero.ObjectId
    local victim = args.victim or s.ActiveEnemies[args.victimId]
    local victimId = args.victimId or (victim and victim.ObjectId)
    local duration = tonumber(args.duration) or 4.0
    local modifier = tonumber(args.modifier) or 1.0

    emitVisual(ctx, "CreateAnimation", { Name = "BloodMoonBeamHitVfx", DestinationId = victimId })
    emitVisual(ctx, "PlaySound", { Name = "/SFX/AresBloodMoonHit" })

    if env and victimId then
      callEnv(env, "ApplyEffect", {
        DestinationId = victimId,
        Id = heroId,
        EffectName = "AresStatus",
        DataProperties = { Duration = duration, Modifier = modifier, IsVulnerability = true },
      })
    end
    if type(victim) == "table" then
      local effs = ensureTable(victim, "ActiveEffects")
      effs.AresStatus = {
        stacks = (effs.AresStatus and effs.AresStatus.stacks or 0) + 1,
        remainingSec = duration,
        modifier = modifier,
        sourceKey = heroId,
        isVulnerability = true,
        wasBlockedAtApply = false,
      }
    end
    return { ok = true, effectName = "AresStatus", victimId = victimId }
  end,

  -- 11. MajorQuestCompletedPresentation (QuestPresentation.lua:282-348)
  MajorQuestCompletedPresentation = function(ctx, args)
    args = args or {}
    local s = getState(ctx)
    local env = getEnv(ctx)
    local clock = getClock(ctx)
    local hero = s.CurrentRun.Hero
    local heroId = args.heroId or hero.ObjectId
    local durationSec = tonumber(args.durationSec) or 1.5
    local lockName = "MajorQuestCompleted"

    emitVisual(ctx, "CreateAnimation", { Name = "QuestCompletedBannerVfx" })
    emitVisual(ctx, "PlaySound", { Name = "/SFX/QuestCompleted" })

    local invFlags = ensureTable(hero, "InvulnerableFlags")
    invFlags[lockName] = true
    local timerBlocks = ensureTable(s.CurrentRun, "BlockTimerFlags")
    timerBlocks[lockName] = true
    local blk = ensureTable(s.SessionMapState, "InputBlocks")
    blk[lockName] = true
    if env then
      callEnv(env, "AddInputBlock", { Name = lockName })
      if heroId then callEnv(env, "SetInvulnerable", { Id = heroId, Name = lockName }) end
    end
    if args.questId then
      ensureTable(s.GameState, "QuestStatus")[args.questId] = "Complete"
    end

    local function release()
      invFlags[lockName] = nil
      timerBlocks[lockName] = nil
      blk[lockName] = nil
      if env then
        if heroId then callEnv(env, "SetVulnerable", { Id = heroId, Name = lockName }) end
        callEnv(env, "RemoveInputBlock", { Name = lockName })
      end
    end

    local timerId
    if clock and durationSec > 0 then
      timerId = clock:scheduleTimer({
        kind = "major_quest_protect",
        delaySec = durationSec,
        clockDomain = "unmodified",
        priority = 30,
        targetKey = heroId,
        payload = { t = "flag_clear", flag = lockName },
        callback = release,
      })
    else
      release()
    end
    return { ok = true, timerId = timerId }
  end,

  -- 12. FishingEndPresentation (HarvestPresentation.lua:947-1168)
  FishingEndPresentation = function(ctx, args)
    args = args or {}
    local s = getState(ctx)
    local outcome = args.outcome or "success"
    local fishName = args.fishName or "FishFCommon"
    local count = tonumber(args.count) or 1

    emitVisual(ctx, "CreateAnimation", { Name = "FishingSplashVfx" })
    emitVisual(ctx, "PlaySound", { Name = "/SFX/FishingCatch" })

    local runFish = ensureTable(s.CurrentRun, "FishCaught")
    local runStats = ensureTable(s.CurrentRun, "FishingStats")
    local gsFish = ensureTable(s.GameState, "FishCaught")
    if outcome == "success" or outcome == "familiar" then
      local res = ensureTable(s.GameState, "Resources")
      local gained = ensureTable(s.GameState, "LifetimeResourcesGained")
      res[fishName] = (res[fishName] or 0) + count
      gained[fishName] = (gained[fishName] or 0) + count
      runFish[fishName] = (runFish[fishName] or 0) + count
      gsFish[fishName] = (gsFish[fishName] or 0) + count
      runStats.succ = (runStats.succ or 0) + 1
      s.GameState.FishingSuccesses = (s.GameState.FishingSuccesses or 0) + 1
      if outcome == "familiar" then
        runStats.fam = (runStats.fam or 0) + 1
        s.GameState.FishingSuccessesFamiliar = (s.GameState.FishingSuccessesFamiliar or 0) + 1
      else
        runStats.manual = (runStats.manual or 0) + 1
        s.GameState.FishingSuccessesManual = (s.GameState.FishingSuccessesManual or 0) + 1
      end
      local healAmount = tonumber(args.healAmount) or 0
      if healAmount > 0 then
        local hero = s.CurrentRun.Hero
        local maxHp = tonumber(hero.MaxHealth) or 100
        hero.Health = math.min(maxHp, (tonumber(hero.Health) or 0) + healAmount)
      end
    else
      runStats.fail = (runStats.fail or 0) + 1
      s.GameState.FishingFails = (s.GameState.FishingFails or 0) + 1
    end
    return { ok = true, outcome = outcome, fishName = fishName }
  end,

  -- 13. EndCreditsExitTimer (PresentationBiomeI.lua:2462-2473)
  EndCreditsExitTimer = function(ctx, args)
    args = args or {}
    local s = getState(ctx)
    local env = getEnv(ctx)
    local explicitToken = args.creditsSettlementToken
    local token = explicitToken or "true_ending_credits_v1"
    local mp = ensureTable(s, "MP06")
    if explicitToken ~= nil then
      if mp.creditsSettlementToken == token then
        return { ok = true, deduplicated = true, token = token, killedHero = false }
      end
    elseif mp.creditsSettlementToken == token and (mp.settledRun == nil or mp.settledRun == s.CurrentRun) then
      return { ok = true, deduplicated = true, token = token, killedHero = false }
    end
    mp.creditsSettlementToken = token
    mp.settledRun = s.CurrentRun

    emitVisual(ctx, "FadeOut", { Duration = 0.0 })

    local removeInputBlock = getRealFn(ctx, "RemoveInputBlock")
      or (env and type(env.RemoveInputBlock) == "function" and env.RemoveInputBlock)
    if removeInputBlock then removeInputBlock({ Name = "EndingCredits" }) end
    if type(s.SessionMapState.InputBlocks) == "table" then
      s.SessionMapState.InputBlocks.EndingCredits = nil
    end

    s.CurrentRun.PlayedTrueEnding = true
    s.GameState.ReachedTrueEnding = true
    local up = ensureTable(s.GameState, "WorldUpgrades")
    local added = ensureTable(s.GameState, "WorldUpgradesAdded")
    local statues = type(args.statueUpgrades) == "table" and args.statueUpgrades
      or { "Cosmetic_SunMoonTimeSculpture01" }
    local unlockFn = getRealFn(ctx, "UnlockWorldUpgrade") or getRealFn(ctx, "AddWorldUpgrade")
    for i = 1, #statues do
      local upgradeName = statues[i]
      if unlockFn then unlockFn(upgradeName) end
      up[upgradeName] = true
      added[upgradeName] = true
    end

    local hero = s.CurrentRun.Hero
    s.CurrentRun.CurrentHubRoom = nil
    s.SessionMapState.HubEntryReason = "credits_end"
    local killCalled = false
    local killFn = getRealFn(ctx, "Kill")
    if killFn and type(hero) == "table" then
      killFn(hero)
      killCalled = true
    end
    hero.IsDead = true
    hero.LifeState = "hub_dead"
    return { ok = true, deduplicated = false, token = token, killedHero = true, killCalled = killCalled }
  end,

  -- 14. MelBackToBedroomPresentation (PresentationBiomeI.lua:1601-1626)
  MelBackToBedroomPresentation = function(ctx, args)
    args = args or {}
    local s = getState(ctx)
    local env = getEnv(ctx)
    local hero = s.CurrentRun.Hero
    local heroId = args.heroId or hero.ObjectId
    local destId = args.destObjId or 746922

    emitVisual(ctx, "FadeOut", { Duration = 0.5 })
    emitVisual(ctx, "FadeIn", { Duration = 0.5 })

    s.CurrentRun.InFlashback = false
    s.SessionMapState.HubEntryReason = "flashback_end"
    hero.TpEpoch = (hero.TpEpoch or 0) + 1
    if env and heroId then
      if callEnv(env, "IdExists", { Id = destId }) then
        local loc = callEnv(env, "GetLocation", { Id = destId })
        if type(loc) == "table" then
          callEnv(env, "Teleport", { Id = heroId, OffsetX = loc.X, OffsetY = loc.Y })
        end
      else
        callEnv(env, "Teleport", { Id = heroId, OffsetX = args.x or 0, OffsetY = args.y or 0 })
      end
    end
    return { ok = true, inFlashback = false, destObjId = destId, tpEpoch = hero.TpEpoch }
  end,

  -- 15a. SetupFlashbackPlayerUnitHades (FlashbackPresentation.lua:710-717)
  SetupFlashbackPlayerUnitHades = function(ctx, args)
    args = args or {}
    local s = getState(ctx)
    local env = getEnv(ctx)
    local hero = s.CurrentRun.Hero
    local heroId = args.heroId or hero.ObjectId

    emitVisual(ctx, "LoadVoiceBank", { Name = "Hades" })

    local weapons = ensureTable(hero, "Weapons")
    weapons.WeaponBlink = nil
    weapons.FlashbackHadesBlink = true
    hero.TemporaryWeaponOverride = { FlashbackHadesBlink = true }
    ensureTable(s.SessionMapState, "ControlBlocks").Rush = nil
    if env and heroId then
      callEnv(env, "UnequipWeapon", { DestinationId = heroId, Name = "WeaponBlink" })
      callEnv(env, "EquipWeapon", { DestinationId = heroId, Name = "FlashbackHadesBlink" })
      callEnv(env, "ToggleControl", { Names = { "Rush" }, Enabled = true })
    end
    return { ok = true, weapon = "FlashbackHadesBlink" }
  end,

  -- 15b. SetupFlashbackPlayerUnitChronos (FlashbackPresentation.lua:720-743)
  SetupFlashbackPlayerUnitChronos = function(ctx, args)
    args = args or {}
    local s = getState(ctx)
    local env = getEnv(ctx)
    local hero = s.CurrentRun.Hero
    local heroId = args.heroId or hero.ObjectId
    local scale = tonumber(args.scale) or 1.3
    local tallness = tonumber(args.tallness) or 220

    emitVisual(ctx, "LoadVoiceBank", { Name = "Chronos" })

    hero.Scale = scale
    hero.Tallness = tallness
    hero.TemporaryWeaponOverride = { FlashbackChronosWalk = true }
    if env and heroId then
      callEnv(env, "SetScale", { Id = heroId, Fraction = scale })
      callEnv(env, "SetThingProperty", { DestinationId = heroId, Property = "Tallness", Value = tallness })
      callEnv(env, "SetAnimation", { DestinationId = heroId, Name = args.animName or "Enemy_Chronos_Idle" })
    end
    return { ok = true, scale = scale, tallness = tallness }
  end,

  -- 16. ExitToAnomalyPresentation (RoomPresentation.lua:2971-3090)
  ExitToAnomalyPresentation = function(ctx, args)
    args = args or {}
    local s = getState(ctx)
    local clock = getClock(ctx)
    local pool = type(args.anomalyRooms) == "table" and #args.anomalyRooms > 0 and args.anomalyRooms
      or { "B_Story01", "B_Combat01", "B_Combat02" }
    local idx = clock and clock:randomint(1, #pool) or 1
    local chosenRoom = pool[idx]
    local lineId = args.lineId or "ChronosAnomalyIntro01"

    emitVisual(ctx, "FadeOut", { Duration = 0.8 })
    emitVisual(ctx, "CreateAnimation", { Name = "ChronosAnomalyVortex" })
    emitVisual(ctx, "PlaySound", { Name = "/SFX/ChronosAnomalyWarp" })

    ensureTable(s.GameState, "TextLinesRecord")[lineId] = true
    s.CurrentRun.NextRoomOverride = chosenRoom
    return { ok = true, chosenRoom = chosenRoom, lineId = lineId }
  end,
}

-- Register 5 Typhon PresentationBiomeQ combat attack coroutines
for _, spec in ipairs({
  { attackName = "TyphonIncursionTailImpale", unitName = "TyphonTail_Incursion", telegraphVfx = "TyphonTailImpaleWarn", projectiles = { "TyphonTailImpale", "TyphonTailShockwave" }, defaultWindupSec = 0.65 },
  { attackName = "TyphonIncursionArmSlam",    unitName = "TyphonArm_Incursion",  telegraphVfx = "TyphonArmSlamWarn",    projectiles = { "TyphonArmSlam" },                         defaultWindupSec = 0.70 },
  { attackName = "TyphonIncursionArmFlick",   unitName = "TyphonArm_Incursion",  telegraphVfx = "TyphonArmFlickWarn",   projectiles = { "TyphonArmFlick" },                        defaultWindupSec = 0.55 },
  { attackName = "TyphonHeadTailWeapon",      unitName = "TyphonTail_Head",      telegraphVfx = "TyphonHeadTailWarn",   projectiles = { "TyphonTailImpale", "TyphonTailShockwave" }, defaultWindupSec = 0.60 },
  { attackName = "TyphonHeadArmWeapon",       unitName = "TyphonArm_Head",       telegraphVfx = "TyphonHeadArmWarn",    projectiles = { "TyphonArmSlam" },                         defaultWindupSec = 0.65 },
}) do
  PresExtract.REGISTRY[spec.attackName] = function(ctx, args)
    return executeTyphonAttack(ctx, args, spec)
  end
end

-- Register 4 Hub SpendResource presentations
for name, kind in pairs({
  GhostAdminPurchasePresentation = "ghost_admin",
  CosmeticPurchasePresentation = "cosmetics",
  FamiliarCostumePurchasePresentation = "familiar_costume",
  MusicPlayerPurchasePresentation = "music_player",
}) do
  PresExtract.REGISTRY[name] = function(ctx, args)
    return executeHubPurchase(ctx, args, kind)
  end
end

-- ==================== Public Executor & Domain Helpers ====================

function PresExtract.execute(name, ctx, args)
  if PresExtract.isPureVisual(name) then
    if name == "ScyllaFinalStandPresentation" then
      emitVisual(ctx, "FocusCamera", { Fraction = (args and args.zoomFraction) or 0.9, Duration = 0.5 })
    elseif name == "SpellChargePresentation" then
      emitVisual(ctx, "CreateAnimation", { Name = "SpellChargeFx", DestinationId = args and args.heroId })
      emitVisual(ctx, "PlaySound", { Name = "/SFX/SpellCharge" })
    end
    return { ok = true, pureVisual = true, deltaAuth = "empty" }
  end
  local handler = PresExtract.REGISTRY[name]
  if not handler then
    return nil, "unknown_presentation:" .. tostring(name)
  end
  return handler(ctx, args)
end

-- Cancel an active FamiliarPresentation 0.01s slow guard.
function PresExtract.cancelFamiliarGuard(ctx, cancelToken)
  local s = getState(ctx)
  local clock = getClock(ctx)
  local guard = s.SessionMapState and s.SessionMapState.FamiliarGuard
  if type(guard) ~= "table" or not guard.active then
    return false, "no_active_guard"
  end
  if cancelToken ~= nil and guard.token ~= cancelToken then
    return false, "token_mismatch"
  end
  local elapsed = clock and (clock.worldTimeUnmodified - (guard.startedAtUnmodified or 0)) or 0
  if clock then clock:cancelTimer(guard.token) end
  guard.canceledWithinWindow = elapsed <= (guard.cancelWindowSec or 0.06) + 1e-9
  if type(guard._finish) == "function" then guard._finish(true) end
  return true, { canceledWithinWindow = guard.canceledWithinWindow, elapsedUnmodified = elapsed }
end

-- RunLogic.lua:2023-2024: commit CurrentRun.BossHealthBarRecord -> GameState.LastBossHealthBarRecord on run end.
function PresExtract.commitBossHealthBarRecord(state)
  if type(state) ~= "table" then return {} end
  local runRec = type(state.CurrentRun) == "table" and state.CurrentRun.BossHealthBarRecord or nil
  local gs = ensureTable(state, "GameState")
  local dst = ensureTable(gs, "LastBossHealthBarRecord")
  if type(runRec) == "table" then
    for bossName, ratio in pairs(runRec) do
      dst[bossName] = ratio
    end
  end
  return dst
end

-- DeathLoopData.lua:9663-9671 & EncounterData_Boss.lua:429-434:
-- Check cross-night low-health dialogue eligibility against threshold (default 0.25).
function PresExtract.isBossLowHealthEligible(gameState, bossName, threshold)
  threshold = tonumber(threshold) or 0.25
  local rec = type(gameState) == "table" and type(gameState.LastBossHealthBarRecord) == "table"
    and gameState.LastBossHealthBarRecord or nil
  if not rec or type(rec[bossName]) ~= "number" then
    return false
  end
  return rec[bossName] <= threshold
end

return PresExtract
