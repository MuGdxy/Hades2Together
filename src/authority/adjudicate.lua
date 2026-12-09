-- src/authority/adjudicate.lua
-- D137 v0.2.0 Layer-2 Authority Bilateral PvE Adjudication Engine.
--
-- Core invariants:
--   * Zero Leaf-1 peripheral calls (pure Layer-2 authority adjudication).
--   * XH-05 enemyHistoryRing[31] @ 60 Hz covers closed interval [now - 500.0 ms, now].
--   * XH-05 activeFireInstances keyed by 4-tuple (roomInst, seat, seatGen, actionId) — eliminates
--     seatGen=1 dual-seat collision (Astra R7-01), with two-stage lifecycle
--     expireTick = lastLegalHitTick + W_HIT_LATE_TICKS (30) + schedMargin (Astra R6-01),
--     and fire-time effectiveBaseDamage evaluation (e.g. Dagger 15 vs DaggerFinalHitTrait 35, Astra R5-01).
--   * E_HIT clamps rewind query to max(viewTick, nowTick - W_MAX_TICKS) (W_max = 250 ms; NEVER falls back to now).
--   * E_HURT validates W_exist = 500 ms against projTrapTombstones & enemyHistoryRing, enforces non-piercing
--     first-hit projectile consumption, suppresses authority-native DamageHero for remote seats, and shares
--     physical collision dedup tuple (seat, sourceKey, sourceActionSeq, projKey?, subHitIdx) across client P_p
--     and authority embedded headless predictor P_p^auth across MP-01.handoverTick (Astra R4-03, Opus m1).
--   * Dynamic E_POSE displacement envelope admits BlinkMaxRange=450 & E_HERO_FORCE (e.g. 1100 u/s knockback)
--     and increments H-02 tpEpoch on illegal displacement rebound (Opus m2, Fable R2-04).
--   * Hot restore retains full XH-05 (including activeFireInstances & tombstones); cold restore enters a legal
--     new epoch (bumps roomInst & seatGen, discards stale in-flight instances & tombstones).

local function loadMod(relPath, reqPath)
  if type(import) == "function" then
    return import(relPath)
  end
  return require(reqPath)
end

local NetBudget = loadMod("protocol/net_budget.lua", "src.protocol.net_budget")
local SjsonLoader = loadMod("core/sjson_loader.lua", "src.core.sjson_loader")

local floor = math.floor
local ceil = math.ceil
local max = math.max
local min = math.min
local sqrt = math.sqrt
local abs = math.abs

local Adjudicate = {}
Adjudicate.__index = Adjudicate

-- Authoritative single-source constants derived from NetBudget (§3.1-§3.3)
Adjudicate.SIM_HZ = NetBudget.SIM_HZ                                      -- 60
Adjudicate.SIM_DT = NetBudget.SIM_DT                                      -- 1/60
Adjudicate.SNAP_HZ = NetBudget.SNAP_HZ                                    -- 30
Adjudicate.SNAP_DT = NetBudget.SNAP_DT                                    -- 1/30
Adjudicate.HISTORY_RING_LEN = NetBudget.HISTORY_RING_LEN                  -- 31 ([now-500ms, now])
Adjudicate.W_MAX_MS = NetBudget.W_MAX_MS                                  -- 250 ms
Adjudicate.W_MAX_TICKS = floor(NetBudget.W_MAX_MS * NetBudget.SIM_HZ / 1000 + 0.5)         -- 15 ticks
Adjudicate.W_CATCH_MS = NetBudget.W_CATCH_MS                              -- 100 ms
Adjudicate.W_CATCH_TICKS = floor(NetBudget.W_CATCH_MS * NetBudget.SIM_HZ / 1000 + 0.5)     -- 6 ticks
Adjudicate.W_EXIST_MS = NetBudget.W_EXIST_MS                              -- 500 ms
Adjudicate.W_EXIST_TICKS = floor(NetBudget.W_EXIST_MS * NetBudget.SIM_HZ / 1000 + 0.5)     -- 30 ticks
Adjudicate.W_HIT_LATE_MS = NetBudget.W_HIT_LATE_MS                        -- 500 ms
Adjudicate.W_HIT_LATE_TICKS = floor(NetBudget.W_HIT_LATE_MS * NetBudget.SIM_HZ / 1000 + 0.5) -- 30 ticks
Adjudicate.SUSPECT_SILENCE_MS = NetBudget.SUSPECT_SILENCE_MS              -- 250 ms
Adjudicate.SUSPECT_SILENCE_TICKS = floor(NetBudget.SUSPECT_SILENCE_MS * NetBudget.SIM_HZ / 1000 + 0.5) -- 15 ticks
Adjudicate.DEFAULT_SCHED_MARGIN_TICKS = 2

-- Authority-simulated sustained fields / parabolic projectiles where client E_HIT is forbidden (§3.3 row 2)
Adjudicate.SUSTAINED_AUTHORITY_WEAPONS = {
  WeaponCastArm = true,
  WeaponCastStorm = true,
  WeaponSpellMeteor = true,
}
Adjudicate.SUSTAINED_AUTHORITY_PROJECTILES = {
  ProjectileCast = true,
  ProjectileCastStorm = true,
  ProjectileOrbitalFireball = true,
}

-- Built-in retail hammer/trait rules applied to C-11 ProjectileProperty at E_ATK_FIRE time
-- (Content/Scripts/UpgradeLogic.lua:74-75, Content/Scripts/TraitData_Dagger.lua:167-182, 211-229, 592-621,
--  Content/Scripts/TraitData_Lob.lua:532-540).
Adjudicate.TRAIT_RULES = {
  DaggerFinalHitTrait = {
    weapon = "WeaponDagger",
    projectiles = {
      ProjectileDagger = true,
      ProjectileDaggerSliceLeft = true,
      ProjectileDaggerSliceRight = true,
    },
    damageAdd = 20, -- retail TraitData_Dagger.lua:616-620 (WeaponDagger 20 -> 40 at fire time; NEVER re-added in CalculateBaseDamage)
  },
  DaggerThrowRangeTrait = {
    projectile = "ProjectileDaggerThrow",
    rangeMul = 1.3, -- 830 -> 1079
  },
  DaggerThrowExtendedTrait = {
    projectile = "ProjectileDaggerThrow",
    rangeMul = 1.3,
  },
  LobLifetimeDamageTrait = {
    projectile = "ProjectileLob",
    lifetimeNonExMaxMultiplier = 1.5, -- 1 + (1.5 - 1) * LifetimeFraction => 0.2 -> 1.10, 0.8 -> 1.40
  },
}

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

local function clamp(v, lo, hi)
  if v < lo then return lo end
  if v > hi then return hi end
  return v
end

local function dist2D(x1, y1, x2, y2)
  local dx = (x1 or 0) - (x2 or 0)
  local dy = (y1 or 0) - (y2 or 0)
  return sqrt(dx * dx + dy * dy)
end

-- Canonical 4-tuple primary key for XH-05.activeFireInstances (§5.2, Astra R7-01)
function Adjudicate.fireKey(roomInst, seat, seatGen, actionId)
  return ("%d:%d:%d:%d"):format(
    floor(tonumber(roomInst) or 0),
    floor(tonumber(seat) or 0),
    floor(tonumber(seatGen) or 0),
    floor(tonumber(actionId) or 0)
  )
end

-- Canonical hit dedup key within a fire instance
function Adjudicate.hitDedupKey(hitSeq, targetKey)
  return ("%d:%s"):format(floor(tonumber(hitSeq) or 0), tostring(targetKey))
end

-- Canonical projectile key normalizer (Astra Blocker #2):
-- converts "<inst>:p<seq>" wire keys or numeric strings into canonical u32 seq keys.
function Adjudicate.normalizeProjKey(projKey)
  if type(projKey) == "number" then
    if projKey == projKey and projKey >= 0 then
      return floor(projKey)
    end
    return projKey
  end
  if type(projKey) == "string" then
    local seq = tonumber(projKey:match(":p(%d+)$"))
    if seq then return floor(seq) end
    local num = tonumber(projKey)
    if num and num >= 0 then return floor(num) end
  end
  return projKey
end

-- Canonical shared physical collision dedup tuple across P_p and P_p^auth (§3.3, Astra R4-03):
--   (seat, sourceKey, sourceActionSeq, projKey?, subHitIdx)
function Adjudicate.hurtDedupKey(seat, sourceKey, sourceActionSeq, projKey, subHitIdx)
  local normProj = projKey ~= nil and Adjudicate.normalizeProjKey(projKey) or nil
  return ("%d:%s:%d:%s:%d"):format(
    floor(tonumber(seat) or 0),
    tostring(sourceKey or 0),
    floor(tonumber(sourceActionSeq) or 0),
    normProj ~= nil and tostring(normProj) or "melee",
    floor(tonumber(subHitIdx) or 0)
  )
end

-- Canonical E_HIT authoritative Lua multiplier pipeline (Content/Scripts/CombatLogic.lua:278-289, 813-814, 1169-1189, 1416-1417).
-- Consumes fire-time cached triggerArgs.DamageAmount directly and runs ONLY Lua multipliers (NEVER re-adds hammer base damage!).
function Adjudicate.calculateBaseDamage(triggerArgs, opts)
  opts = opts or {}
  local base = tonumber(triggerArgs.DamageAmount) or 0
  if base <= 0 then
    return 0
  end

  local mul = 1.0
  -- Charge multiplier (E_HIT.chargeMul)
  if type(triggerArgs.ChargeMul) == "number" and triggerArgs.ChargeMul > 0 then
    mul = mul * triggerArgs.ChargeMul
  end

  -- LifetimeNonExMultiplier (Content/Scripts/TraitData_Lob.lua:532-540, CombatLogic.lua:813-814):
  -- Linear interpolation 1 + (maxMult - 1) * clamp(LifetimeFraction, 0, 1)
  local lifeFrac = tonumber(triggerArgs.LifetimeFraction)
  local lifeMaxMult = tonumber(triggerArgs.LifetimeNonExMaxMultiplier or opts.lifetimeNonExMaxMultiplier)
  if lifeFrac ~= nil and lifeMaxMult ~= nil and lifeMaxMult ~= 1.0 and not triggerArgs.IsEx then
    local f = clamp(lifeFrac, 0, 1)
    mul = mul * (1.0 + (lifeMaxMult - 1.0) * f)
  end

  -- Backstab / effect bonus
  if type(triggerArgs.EffectArgs) == "table" then
    if triggerArgs.EffectArgs.backstab and type(opts.backstabMultiplier) == "number" then
      mul = mul * opts.backstabMultiplier
    end
    if type(triggerArgs.EffectArgs.modifier) == "number" and triggerArgs.EffectArgs.modifier > 0 then
      mul = mul * triggerArgs.EffectArgs.modifier
    end
  end

  -- Additional Lua outgoing multiplier (explicitly non-hammer!)
  if type(opts.luaOutgoingMultiplier) == "number" and opts.luaOutgoingMultiplier >= 0 then
    mul = mul * opts.luaOutgoingMultiplier
  end

  -- ConfigOptionCache.DamageMultiplier (Leaf-2 combat config oracle, CombatLogic.lua:1416-1417)
  local cfgDmgMul = tonumber(opts.damageMultiplier) or 1.0
  if cfgDmgMul >= 0 then
    mul = mul * cfgDmgMul
  end

  local dmg = base * mul
  if opts.roundResult == true then
    dmg = floor(dmg + 0.5)
  end
  return max(0, dmg)
end

-- Constructor
function Adjudicate.new(opts)
  opts = opts or {}
  local sjson = opts.sjson or SjsonLoader.new({
    includeDefaults = true,
    contentRoot = opts.contentRoot,
  })
  local self = setmetatable({
    roomInst = floor(tonumber(opts.roomInst) or 1),
    simTick = floor(tonumber(opts.simTick) or 0),
    sjson = sjson,
    clock = opts.clock,
    schedMarginTicks = floor(tonumber(opts.schedMarginTicks) or Adjudicate.DEFAULT_SCHED_MARGIN_TICKS),
    poseMarginEta = tonumber(opts.poseMarginEta) or 0.15,
    poseBaseTol = tonumber(opts.poseBaseTol) or 12.0,
    hitBaseTol = tonumber(opts.hitBaseTol) or 90.0,
    enemyMaxSpeed = tonumber(opts.enemyMaxSpeed) or 650.0,
    damageMultiplier = tonumber(opts.damageMultiplier) or 1.0,
    damageTakenMultiplier = tonumber(opts.damageTakenMultiplier) or 1.0,
    easyMode = opts.easyMode == true,
    easyModeResistanceCap = tonumber(opts.easyModeResistanceCap) or 0.8,
    easyModeLevel = floor(tonumber(opts.easyModeLevel) or 0),

    -- Optional Leaf-2 / authority callbacks (NEVER Leaf-1!)
    isLocationBlocked = opts.isLocationBlocked,
    onDestroyProjectile = opts.onDestroyProjectile,
    onApplyEnemyDamage = opts.onApplyEnemyDamage,
    onApplyHeroDamage = opts.onApplyHeroDamage,
    calculateBaseDamage = opts.calculateBaseDamage or Adjudicate.calculateBaseDamage,
    getEffectiveBaseDamage = opts.getEffectiveBaseDamage,
    getEnemyAttackDamage = opts.getEnemyAttackDamage,
    resolveWeaponProjectiles = opts.resolveWeaponProjectiles,
    effectiveDamageResolver = opts.effectiveDamageResolver,
    sustainedWeapons = deepCopy(opts.sustainedWeapons or Adjudicate.SUSTAINED_AUTHORITY_WEAPONS),
    sustainedProjectiles = deepCopy(opts.sustainedProjectiles or Adjudicate.SUSTAINED_AUTHORITY_PROJECTILES),

    -- XH-05 state core (§5.2)
    enemyHistoryRing = {},         -- 1..31 ring slots: { simTick, enemies = { [key] = {x,y,z,alive,tpEpoch,phase} } }
    enemyHistoryByTick = {},       -- simTick -> slotIdx (1..31)
    enemyHistoryWriteIdx = 0,
    enemyActionSeqs = {},          -- sourceKey -> monotonic uint
    projTrapTombstones = {},       -- projKey -> tombstone record
    activeFireInstances = {},      -- fireKey(roomInst, seat, seatGen, actionId) -> fire instance

    -- Seat & interaction tracking
    seats = {},
    applyingAuthorityHurt = {},    -- seat -> depth counter for native DamageHero guard
    nextForceId = 0,
    nextAuthHurtId = 0,
    interactDedup = {},            -- "seat:seatGen:roomInst:opId" -> true
    hubClaimDedup = {},            -- "seat:seatGen:roomInst:opToken" -> true
    boonChooseDedup = {},          -- "seat:seatGen:roomInst:opToken" -> true

    -- Telemetry counters
    stats = {
      poseAccepted = 0,
      poseRejected = 0,
      rebounds = 0,
      reboundByReason = {},
      firesRegistered = 0,
      hitsAccepted = 0,
      hitsRejected = 0,
      hitsDeduped = 0,
      hurtsAccepted = 0,
      hurtsRejected = 0,
      hurtsDeduped = 0,
      staleHurts = 0,
      projConsumedRejects = 0,
      handovers = 0,
      authPredictorHurts = 0,
    },
  }, Adjudicate)
  return self
end

-- ==================== Seat Registration & Native DamageHero Suppression ====================

function Adjudicate:registerSeat(seat, opts)
  assert(type(seat) == "number" and seat >= 1 and seat % 1 == 0, "Adjudicate:registerSeat requires integer seat >= 1")
  opts = opts or {}
  local pose = opts.pose or {}
  local rec = {
    seat = seat,
    seatGen = floor(tonumber(opts.seatGen) or 1),
    tpEpoch = floor(tonumber(opts.tpEpoch) or 0),
    isRemote = opts.isRemote ~= false,
    noClient = opts.noClient == true,
    online = opts.online ~= false,
    presence = opts.presence or "ok",
    pose = {
      x = tonumber(pose.x) or 0,
      y = tonumber(pose.y) or 0,
      z = tonumber(pose.z) or 0,
      angle = tonumber(pose.angle) or 0,
      vx = tonumber(pose.vx) or 0,
      vy = tonumber(pose.vy) or 0,
      vz = tonumber(pose.vz) or 0,
      mode = pose.mode or "idle",
    },
    lastPoseTick = floor(tonumber(opts.lastPoseTick) or self.simTick),
    ackedSnapTick = floor(tonumber(opts.ackedSnapTick) or 0),
    rttP99Ms = tonumber(opts.rttP99Ms) or 0,
    jitterSigmaMs = tonumber(opts.jitterSigmaMs) or 0,
    speedMul = tonumber(opts.speedMul) or 1.0,
    blinkRangeMul = tonumber(opts.blinkRangeMul) or 1.0,
    blinkBonusRange = tonumber(opts.blinkBonusRange) or 0,
    traits = deepCopy(opts.traits or {}),
    projectileProps = deepCopy(opts.projectileProps or {}),
    weaponProps = deepCopy(opts.weaponProps or {}),
    health = tonumber(opts.health) or 100,
    maxHealth = tonumber(opts.maxHealth) or 100,
    alive = opts.alive ~= false,
    downed = opts.downed == true,
    moveBlocked = opts.moveBlocked == true,
    invulnerableFlags = deepCopy(opts.invulnerableFlags or {}),
    phasingFlags = deepCopy(opts.phasingFlags or {}),
    activeEffects = deepCopy(opts.activeEffects or {}),
    activeForces = {},
    holdChannels = {},
    weaponCharge = {},
    earlyWindows = {},
    aimTarget = nil,
    -- MP-01 handover & shared E_HURT dedup state
    authPredictorTakeover = opts.noClient == true or opts.authPredictorTakeover == true,
    handoverTick = (opts.noClient == true or opts.authPredictorTakeover == true)
      and floor(tonumber(opts.handoverTick) or self.simTick) or nil,
    consumedHurtKeys = {},         -- dedupKey -> expireTick
    subHitFrontiers = {},          -- "sourceKey:sourceActionSeq:projKey" -> nextSubHitIdx
    authPredictor = {
      copiedAtTick = nil,
      consumedHurtKeys = {},
      subHitFrontiers = {},
    },
  }
  self.seats[seat] = rec
  return rec
end

function Adjudicate:getSeat(seat)
  return self.seats[seat]
end

function Adjudicate:setSeatTraits(seat, traits)
  local st = self.seats[seat]
  if not st then return nil, "unknown_seat" end
  st.traits = deepCopy(traits or {})
  return st
end

function Adjudicate:setSeatProjectileProp(seat, projName, propName, value)
  local st = self.seats[seat]
  if not st then return nil, "unknown_seat" end
  st.projectileProps[projName] = st.projectileProps[projName] or {}
  st.projectileProps[projName][propName] = value
  return st
end

function Adjudicate:setSeatPose(seat, pose, bumpTpEpoch, reason)
  local st = self.seats[seat]
  if not st then return nil, "unknown_seat" end
  if type(pose) == "table" then
    if pose.x ~= nil then st.pose.x = pose.x end
    if pose.y ~= nil then st.pose.y = pose.y end
    if pose.z ~= nil then st.pose.z = pose.z end
    if pose.angle ~= nil then st.pose.angle = pose.angle end
    if pose.vx ~= nil then st.pose.vx = pose.vx end
    if pose.vy ~= nil then st.pose.vy = pose.vy end
    if pose.vz ~= nil then st.pose.vz = pose.vz end
    if pose.mode ~= nil then st.pose.mode = pose.mode end
  end
  st.lastPoseSentAt = nil
  if bumpTpEpoch then
    st.tpEpoch = st.tpEpoch + 1
    return { tpEpoch = st.tpEpoch, targetPose = deepCopy(st.pose), reason = reason or "phase" }
  end
  return { tpEpoch = st.tpEpoch, targetPose = deepCopy(st.pose) }
end

function Adjudicate:setSeatLatency(seat, rttP99Ms, jitterSigmaMs, nowTick)
  local st = self.seats[seat]
  if not st then return nil, "unknown_seat" end
  st.rttP99Ms = tonumber(rttP99Ms) or 0
  st.jitterSigmaMs = tonumber(jitterSigmaMs) or 0
  if nowTick ~= nil then
    return self:evaluateHandover(seat, nowTick)
  end
  return st
end

-- §3.3 iron rule: suppress authority-native DamageHero on all remote PlayerUnits
-- so native damage never double-counts or bypasses victim-side dodge adjudication.
function Adjudicate:shouldSuppressNativeDamageHero(seat)
  local st = self.seats[seat]
  if not st then return false end
  if not st.isRemote then return false end
  return (self.applyingAuthorityHurt[seat] or 0) == 0
end

local function isEffectOrDotDamage(triggerArgs)
  if type(triggerArgs) ~= "table" then return false end
  if triggerArgs.EffectName ~= nil or triggerArgs.IsEffectDamage == true then
    return true
  end
  local src = triggerArgs.DamageSourceName
  if type(src) == "string" and (src:find("Effect", 1, true) or src:find("Burn", 1, true)
    or src:find("DoT", 1, true) or src:find("Poison", 1, true) or src:find("Chill", 1, true)) then
    return true
  end
  return false
end

-- D137 W7-A / W8-A (Opus Blocker P-1, Major P-2, Astra Blocker #3 & Major #2):
-- Single shared direct-weapon vs boon-proc partition predicate invoked symmetrically by
-- `shouldSuppressNativeEnemyDamage` (native Down.damage gate) and `handleHit` (client E_HIT gate)
-- so `Suppress_Native == Accept_E_HIT` holds identically across all weapon families while
-- eliminating cross-weapon prefix bleed (e.g. WeaponDagger NEVER matches ProjectileDaggerThrow!).
function Adjudicate:belongsToFireInstance(inst, weaponName, projName)
  if type(inst) ~= "table" then return false end
  local hasWeapon = type(weaponName) == "string" and weaponName ~= ""
  local hasProj = type(projName) == "string" and projName ~= ""

  -- Helper: check if a distinct `weaponName` is merely a combo sub-weapon of `inst.weaponName`
  -- (e.g. WeaponStaffSwing2 whose primary ProjectileStaffSwing2 belongs to WeaponStaffSwing).
  local function isComboSubWeaponOfInst(wName)
    if not (hasProj and type(inst.projectiles) == "table" and inst.projectiles[projName] == true) then
      return false
    end
    if self.sjson and type(self.sjson.getWeapon) == "function" then
      local wdef = self.sjson:getWeapon(wName)
      if type(wdef) == "table" and type(wdef.Projectile) == "string"
        and wdef.Projectile == projName and inst.projectiles[wdef.Projectile] == true then
        return true
      end
    end
    return false
  end

  -- 1. Cross-weapon rejection: if `weaponName` explicitly names a different weapon
  -- (not inst.weaponName, not inst.sourceProjectile, and not a combo sub-weapon of inst),
  -- NEVER attribute this hit to `inst`!
  if hasWeapon and weaponName ~= inst.weaponName and weaponName ~= inst.sourceProjectile then
    if not isComboSubWeaponOfInst(weaponName) then
      return false
    end
  end

  if hasProj then
    -- 2. Exact membership in this fire instance's authoritative projectile set.
    if type(inst.projectiles) == "table" and inst.projectiles[projName] == true then
      return true
    end
    if projName == inst.sourceProjectile or projName == inst.weaponName then
      return true
    end

    -- 3. Reverse SJSON ownership guard: if `projName` is explicitly owned by another weapon
    -- in `self.sjson` (e.g. ProjectileDaggerThrow -> WeaponDaggerThrow) and NOT by
    -- `inst.weaponName`, NEVER allow generic prefix fallback to cross-attribute it!
    if self.sjson and type(self.sjson.getProjectileOwners) == "function" then
      local owners = self.sjson:getProjectileOwners(projName)
      if type(owners) == "table" and next(owners) ~= nil then
        return owners[inst.weaponName] == true
      end
    end

    -- 4. Strictly scoped prefix fallback for custom/unknown projectiles NOT owned by any
    -- other known weapon in SJSON, and only when weaponName is absent or matches inst.weaponName.
    if not hasWeapon or weaponName == inst.weaponName then
      if type(inst.sourceProjectile) == "string" and inst.sourceProjectile ~= ""
        and inst.sourceProjectile ~= inst.weaponName
        and projName:sub(1, #inst.sourceProjectile) == inst.sourceProjectile then
        return true
      end
      if type(inst.weaponName) == "string" and inst.weaponName:sub(1, 6) == "Weapon" then
        local stem = inst.weaponName:sub(7)
        if #stem >= 3 then
          local derivedPrefix = "Projectile" .. stem
          if projName:sub(1, #derivedPrefix) == derivedPrefix then
            return true
          end
        end
      end
    end
    -- Distinct non-matching projectile (e.g. ZeusOnHitStrike, ArtemisCastVolley):
    -- always classified as an independent proc (native 1x, rejected from E_HIT).
    return false
  end
  if hasWeapon then
    return weaponName == inst.weaponName or weaponName == inst.sourceProjectile
  end
  return false
end

function Adjudicate:recordFireProjectile(fireKey, projName)
  if type(fireKey) ~= "string" or type(projName) ~= "string" or projName == "" or projName == "null" then
    return false
  end
  local inst = self.activeFireInstances and self.activeFireInstances[fireKey]
  if type(inst) ~= "table" then return false end
  inst.projectiles = inst.projectiles or {}
  inst.projectiles[projName] = true
  if inst.sourceProjectile == nil or inst.sourceProjectile == "" or inst.sourceProjectile == inst.weaponName then
    inst.sourceProjectile = projName
  end
  return true
end

-- §3.3 symmetric iron rule (Opus Blocker N-2 / W6-A M-2 / W7-A P-1 & P-2):
-- Suppress authority-native Damage on non-hero enemy victims ONLY when:
--   1. The attacker is a remote PlayerUnit;
--   2. The hit is NOT a status / DoT / Effect tick;
--   3. The weapon / projectile is NOT an authority-owned sustained field / parabolic projectile;
--   4. `belongsToFireInstance(inst, weaponName, projName) == true` for an active non-sustained
--      direct-fire instance in `self.activeFireInstances` for that remote seat.
-- All boon procs (Zeus bolt, Artemis volley, revenge), DoT ticks, and sustained fields
-- remain natively applied 1x on the authority (and are rejected by handleHit with proc_native)!
function Adjudicate:shouldSuppressNativeEnemyDamage(attackerSeat, weaponName, projName, triggerArgs)
  local st = self.seats[attackerSeat]
  if not st then return false end
  if not st.isRemote then return false end
  if isEffectOrDotDamage(triggerArgs) then
    return false
  end
  if weaponName ~= nil and self.sustainedWeapons and self.sustainedWeapons[weaponName] == true then
    return false
  end
  if projName ~= nil and self.sustainedProjectiles and self.sustainedProjectiles[projName] == true then
    return false
  end
  local now = self.simTick or 0
  for _, inst in pairs(self.activeFireInstances or {}) do
    if inst.seat == attackerSeat
      and inst.roomInst == self.roomInst
      and not inst.isAuthoritySustained
      and (inst.expireTick == nil or now <= inst.expireTick)
      and self:belongsToFireInstance(inst, weaponName, projName) then
      return true
    end
  end
  return false
end

-- D137 W6-A (Astra Blocker #1 & #2): Atomically transition the adjudicator to a new
-- authoritative room instance, discarding prior-room tombstones, history ring, active
-- fire instances, and per-seat hurt dedup caches so room-local projectile keys (e.g. 4:p7)
-- never collide with expired tombstones from an earlier room (e.g. 3:p7).
function Adjudicate:onRoomChange(newRoomInst)
  local nextInst = floor(tonumber(newRoomInst) or self.roomInst)
  if nextInst == self.roomInst then
    return false
  end
  self.roomInst = nextInst
  self.enemyHistoryRing = {}
  self.enemyHistoryByTick = {}
  self.enemyHistoryWriteIdx = 0
  self.enemyActionSeqs = {}
  self.projTrapTombstones = {}
  self.activeFireInstances = {}
  for _, st in pairs(self.seats or {}) do
    st.consumedHurtKeys = {}
    st.subHitFrontiers = {}
    st.activeForces = {}
    st.weaponCharge = {}
    st.earlyWindows = {}
    st.lastPoseSentAt = nil
    if st.authPredictor then
      st.authPredictor.consumedHurtKeys = {}
      st.authPredictor.subHitFrontiers = {}
    end
  end
  return true
end

function Adjudicate:isApplyingAuthorityHurt(seat)
  return (self.applyingAuthorityHurt[seat] or 0) > 0
end

function Adjudicate:withAuthorityDamage(seat, fn, ...)
  self.applyingAuthorityHurt[seat] = (self.applyingAuthorityHurt[seat] or 0) + 1
  local ok, r1, r2, r3 = pcall(fn, ...)
  self.applyingAuthorityHurt[seat] = max(0, (self.applyingAuthorityHurt[seat] or 1) - 1)
  if not ok then
    error(r1, 0)
  end
  return r1, r2, r3
end

-- ==================== Common Uplink Envelope Validation (§2.2) ====================

function Adjudicate:validateEnvelope(env, opts)
  if type(env) ~= "table" then
    return false, "missing_env"
  end
  local st = self.seats[env.seat]
  if not st then
    return false, "unknown_seat"
  end
  if env.roomInst ~= self.roomInst then
    return false, "stale_room_inst"
  end
  if env.seatGen ~= st.seatGen then
    return false, "stale_seat_gen"
  end
  if opts and opts.requireExactTpEpoch then
    if env.tpEpoch ~= st.tpEpoch then
      return false, "stale_tp_epoch"
    end
  elseif opts and opts.rejectOlderTpEpoch then
    if (env.tpEpoch or 0) < st.tpEpoch then
      return false, "stale_tp_epoch"
    end
  end
  return true, st
end

-- ==================== XH-05: Enemy History Ring[31] & Action Seqs & Tombstones ====================

function Adjudicate:recordEnemySnapshot(simTick, enemies)
  local tick = floor(tonumber(simTick) or self.simTick)
  if tick > self.simTick then
    self.simTick = tick
  end
  local snapEnemies = {}
  if type(enemies) == "table" then
    -- Accept either array of {entityKey|key|id, ...} or map { [entityKey] = {...} }
    for k, e in pairs(enemies) do
      if type(e) == "table" then
        local ekey = e.entityKey or e.key or e.id or k
        snapEnemies[ekey] = {
          entityKey = ekey,
          x = tonumber(e.x) or 0,
          y = tonumber(e.y) or 0,
          z = tonumber(e.z) or 0,
          alive = e.alive ~= false,
          tpEpoch = floor(tonumber(e.tpEpoch or e.tp) or 0),
          phase = floor(tonumber(e.phase or e.currentPhase) or 1),
          radius = tonumber(e.radius) or 55.0,
          currentWeapon = e.currentWeapon or e.CurrentWeapon or e.activeWeapon or e.ActiveWeapon or e.weaponName or e.WeaponName,
        }
      end
    end
  end

  local existingSlot = self.enemyHistoryByTick[tick]
  local slotIdx
  if existingSlot then
    slotIdx = existingSlot
  else
    slotIdx = (self.enemyHistoryWriteIdx % Adjudicate.HISTORY_RING_LEN) + 1
    self.enemyHistoryWriteIdx = slotIdx
    local old = self.enemyHistoryRing[slotIdx]
    if old and self.enemyHistoryByTick[old.simTick] == slotIdx then
      self.enemyHistoryByTick[old.simTick] = nil
    end
  end
  self.enemyHistoryRing[slotIdx] = {
    simTick = tick,
    enemies = snapEnemies,
  }
  self.enemyHistoryByTick[tick] = slotIdx
  return slotIdx
end

function Adjudicate:ensureSourceInHistory(simTick, sourceKey, entry)
  if sourceKey == nil then return nil end
  local tick = floor(tonumber(simTick) or self.simTick)
  if tick > self.simTick then
    self.simTick = tick
  end
  local slotIdx = self.enemyHistoryByTick[tick]
  if not slotIdx then
    slotIdx = self:recordEnemySnapshot(tick, {})
  end
  local slot = self.enemyHistoryRing[slotIdx]
  if type(slot) ~= "table" then return nil end
  slot.enemies = slot.enemies or {}
  local cur = slot.enemies[sourceKey]
  if type(cur) ~= "table" then
    local e = type(entry) == "table" and entry or {}
    slot.enemies[sourceKey] = {
      entityKey = sourceKey,
      x = tonumber(e.x) or 0,
      y = tonumber(e.y) or 0,
      z = tonumber(e.z) or 0,
      alive = e.alive ~= false,
      tpEpoch = floor(tonumber(e.tpEpoch or e.tp) or 0),
      phase = floor(tonumber(e.phase or e.currentPhase) or 1),
      radius = tonumber(e.radius) or 55.0,
      currentWeapon = e.currentWeapon or e.weaponName or e.WeaponName,
    }
  elseif cur.alive == false and (type(entry) ~= "table" or entry.alive ~= false) then
    cur.alive = true
  end
  return slot.enemies[sourceKey]
end

function Adjudicate:getRingSlot(tick)
  local idx = self.enemyHistoryByTick[tick]
  if not idx then return nil end
  local slot = self.enemyHistoryRing[idx]
  if slot and slot.simTick == tick then
    return slot
  end
  return nil
end

-- Query enemy pose in XH-05 ring[31] with strict W_max = 250 ms clamp (§3.1, §3.3).
-- CRITICAL: When delta > W_max, ALWAYS clamps to (nowTick - W_MAX_TICKS); NEVER falls back to nowTick!
function Adjudicate:queryEnemyHistory(entityKey, viewTick, nowTick, maxWindowTicks)
  local now = floor(tonumber(nowTick) or self.simTick)
  local vTick = floor(tonumber(viewTick) or now)
  local wMax = floor(tonumber(maxWindowTicks) or Adjudicate.W_MAX_TICKS)
  local earliestAllowed = now - wMax

  local clamped = false
  local queryTick = vTick
  if queryTick < earliestAllowed then
    queryTick = earliestAllowed
    clamped = true
  elseif queryTick > now then
    queryTick = now
  end
  local deltaTicks = max(0, now - vTick)
  local deltaMs = deltaTicks * Adjudicate.SIM_DT * 1000
  local excessLagSec = max(0, (deltaTicks - wMax) * Adjudicate.SIM_DT)

  -- Direct exact tick hit
  local exactSlot = self:getRingSlot(queryTick)
  if exactSlot and exactSlot.enemies[entityKey] then
    return {
      found = true,
      entry = exactSlot.enemies[entityKey],
      queryTick = queryTick,
      clamped = clamped,
      deltaMs = deltaMs,
      excessLagSec = excessLagSec,
      interpolated = false,
      crossEpoch = false,
    }
  end

  -- Bracket interpolation within ring[31] (NEVER interpolate across tpEpoch or Boss phase change!)
  local beforeSlot, afterSlot
  for i = 1, Adjudicate.HISTORY_RING_LEN do
    local s = self.enemyHistoryRing[i]
    if s and s.enemies[entityKey] then
      if s.simTick <= queryTick and (not beforeSlot or s.simTick > beforeSlot.simTick) then
        beforeSlot = s
      elseif s.simTick >= queryTick and (not afterSlot or s.simTick < afterSlot.simTick) then
        afterSlot = s
      end
    end
  end

  if beforeSlot and afterSlot then
    local eb = beforeSlot.enemies[entityKey]
    local ea = afterSlot.enemies[entityKey]
    if eb.tpEpoch ~= ea.tpEpoch or eb.phase ~= ea.phase then
      -- Forbid interpolation across teleport/phase transition (§3.3)
      return {
        found = true,
        entry = ea,
        queryTick = afterSlot.simTick,
        clamped = clamped,
        deltaMs = deltaMs,
        excessLagSec = excessLagSec,
        interpolated = false,
        crossEpoch = true,
      }
    end
    local span = afterSlot.simTick - beforeSlot.simTick
    local alpha = span > 0 and ((queryTick - beforeSlot.simTick) / span) or 0
    return {
      found = true,
      entry = {
        entityKey = entityKey,
        x = eb.x + (ea.x - eb.x) * alpha,
        y = eb.y + (ea.y - eb.y) * alpha,
        z = eb.z + (ea.z - eb.z) * alpha,
        alive = eb.alive or ea.alive,
        tpEpoch = eb.tpEpoch,
        phase = eb.phase,
        radius = eb.radius,
      },
      queryTick = queryTick,
      clamped = clamped,
      deltaMs = deltaMs,
      excessLagSec = excessLagSec,
      interpolated = true,
      crossEpoch = false,
    }
  elseif beforeSlot then
    return {
      found = true,
      entry = beforeSlot.enemies[entityKey],
      queryTick = beforeSlot.simTick,
      clamped = clamped,
      deltaMs = deltaMs,
      excessLagSec = excessLagSec,
      interpolated = false,
      crossEpoch = false,
    }
  elseif afterSlot then
    return {
      found = true,
      entry = afterSlot.enemies[entityKey],
      queryTick = afterSlot.simTick,
      clamped = clamped,
      deltaMs = deltaMs,
      excessLagSec = excessLagSec,
      interpolated = false,
      crossEpoch = false,
    }
  end

  return {
    found = false,
    entry = nil,
    queryTick = queryTick,
    clamped = clamped,
    deltaMs = deltaMs,
    excessLagSec = excessLagSec,
  }
end

function Adjudicate:allocateEnemyActionSeq(sourceKey)
  local nextSeq = (self.enemyActionSeqs[sourceKey] or 0) + 1
  self.enemyActionSeqs[sourceKey] = nextSeq
  return nextSeq
end

function Adjudicate:getEnemyActionSeq(sourceKey)
  return self.enemyActionSeqs[sourceKey] or 0
end

-- D137 W6-A / W7-A (Opus Blocker M-1, Minor P-3, Astra Blocker #2):
-- Resolve authoritative enemy attack base damage from live adapter (`getEnemyAttackDamage`)
-- or SJSON static projectile/weapon data. Explicitly preserves numeric `0` (e.g. zero-damage
-- vacuum/knockback projectiles); returns `nil` only when no authoritative source defines damage.
function Adjudicate:resolveEnemyAttackDamage(sourceKey, weaponName, projKey, authWeaponHint)
  if type(self.getEnemyAttackDamage) == "function" then
    local dmg = self.getEnemyAttackDamage(sourceKey, weaponName, projKey, self.sjson, authWeaponHint)
    if type(dmg) == "number" and dmg == dmg and dmg >= 0 then
      return dmg
    end
  end
  if self.sjson then
    local primaryName = (projKey == nil and type(authWeaponHint) == "string" and authWeaponHint ~= "")
      and authWeaponHint or weaponName
    if type(primaryName) == "string" and primaryName ~= "" then
      if type(self.sjson.getWeapon) == "function" then
        local wdef = self.sjson:getWeapon(primaryName)
        if type(wdef) == "table" then
          if type(wdef.Projectile) == "string" and type(self.sjson.getProjectile) == "function" then
            local pdef = self.sjson:getProjectile(wdef.Projectile)
            if type(pdef) == "table" and type(pdef.Damage) == "number" and pdef.Damage >= 0 then
              return pdef.Damage
            end
          end
          if type(wdef.Damage) == "number" and wdef.Damage >= 0 then
            return wdef.Damage
          end
        end
      end
      if type(self.sjson.getProjectile) == "function" then
        local pdef = self.sjson:getProjectile(primaryName)
        if type(pdef) == "table" and type(pdef.Damage) == "number" and pdef.Damage >= 0 then
          return pdef.Damage
        end
      end
    end
    if type(projKey) == "string" and projKey ~= "" and type(self.sjson.getProjectile) == "function" then
      local pdef = self.sjson:getProjectile(projKey)
      if type(pdef) == "table" and type(pdef.Damage) == "number" and pdef.Damage >= 0 then
        return pdef.Damage
      end
    end
  end
  return nil
end

function Adjudicate:registerProjectileOrTrap(spec)
  assert(type(spec) == "table" and spec.projKey ~= nil, "registerProjectileOrTrap requires spec.projKey")
  local normKey = Adjudicate.normalizeProjKey(spec.projKey)
  local spawnTick = floor(tonumber(spec.spawnTick) or self.simTick)
  local sourceKey = spec.sourceKey or 0
  local sourceActionSeq = spec.sourceActionSeq
  if sourceActionSeq == nil then
    sourceActionSeq = self:allocateEnemyActionSeq(sourceKey)
  end
  local wireKey = spec.wireKey or (type(spec.projKey) == "string" and spec.projKey or nil)
  local weaponName = spec.weaponName or "EnemyProjectile"
  local dmg = tonumber(spec.damage)
  if dmg == nil or dmg ~= dmg or dmg < 0 then
    local resolved = self:resolveEnemyAttackDamage(sourceKey, weaponName, wireKey or normKey)
    if type(resolved) == "number" and resolved == resolved and resolved >= 0 then
      dmg = resolved
    else
      dmg = 10
    end
  end
  local tomb = {
    projKey = normKey,
    roomInst = floor(tonumber(spec.roomInst) or self.roomInst),
    wireKey = wireKey,
    nativeObjectId = spec.nativeObjectId,
    sourceKey = sourceKey,
    sourceActionSeq = floor(tonumber(sourceActionSeq) or 0),
    kind = spec.kind == "trap" and "trap" or "proj",
    weaponName = weaponName,
    damage = dmg,
    spawnTick = spawnTick,
    expireTick = spec.expireTick and floor(tonumber(spec.expireTick)) or nil,
    nonPiercing = spec.nonPiercing ~= false,
    consumedBySeats = {},
    destroyed = false,
    destroyedBySeat = nil,
    destroyedAtTick = nil,
  }
  self.projTrapTombstones[normKey] = tomb
  return tomb
end

function Adjudicate:expireProjectileOrTrap(projKey, expireTick)
  local normKey = Adjudicate.normalizeProjKey(projKey)
  local tomb = self.projTrapTombstones[normKey]
  if not tomb then return nil end
  tomb.expireTick = floor(tonumber(expireTick) or self.simTick)
  return tomb
end

function Adjudicate:gcExpired(nowTick)
  local now = floor(tonumber(nowTick) or self.simTick)
  -- 1. Expire activeFireInstances strictly AFTER two-stage expireTick
  for fkey, inst in pairs(self.activeFireInstances) do
    if now > inst.expireTick then
      self.activeFireInstances[fkey] = nil
    end
  end
  -- 2. Expire tombstones only after expireTick + W_EXIST_TICKS (500 ms post-expiry grace)
  for pkey, tomb in pairs(self.projTrapTombstones) do
    if tomb.expireTick ~= nil and now > (tomb.expireTick + Adjudicate.W_EXIST_TICKS) then
      self.projTrapTombstones[pkey] = nil
    end
  end
  -- 3. Expire per-seat consumedHurtKeys & activeForces
  for _, st in pairs(self.seats) do
    for dkey, expTick in pairs(st.consumedHurtKeys) do
      if now > expTick then
        st.consumedHurtKeys[dkey] = nil
      end
    end
    local keptForces = {}
    for i = 1, #st.activeForces do
      local f = st.activeForces[i]
      if now <= f.expireTick then
        keptForces[#keptForces + 1] = f
      end
    end
    st.activeForces = keptForces
  end
end

-- ==================== E_HERO_FORCE & E_POSE Dynamic Displacement Envelope (§2.1, §2.2) ====================

function Adjudicate:registerHeroForce(seat, forceSpec, nowTick)
  local st = self.seats[seat]
  if not st then return nil, "unknown_seat" end
  local now = floor(tonumber(nowTick) or self.simTick)
  self.nextForceId = self.nextForceId + 1
  local vx = tonumber(forceSpec.vx) or 0
  local vy = tonumber(forceSpec.vy) or 0
  local vz = tonumber(forceSpec.vz) or 0
  local speed = sqrt(vx * vx + vy * vy)
  local impulse = tonumber(forceSpec.impulse) or speed
  local durationSec = tonumber(forceSpec.durationSec) or 0.25
  local durationTicks = max(1, ceil(durationSec * Adjudicate.SIM_HZ))
  local rec = {
    forceId = forceSpec.forceId or self.nextForceId,
    vx = vx,
    vy = vy,
    vz = vz,
    speed = max(speed, impulse),
    impulse = impulse,
    minDisp = tonumber(forceSpec.minDisp) or 0,
    durationSec = durationSec,
    startTick = now,
    expireTick = now + durationTicks,
    sourceKey = forceSpec.sourceKey,
  }
  st.activeForces[#st.activeForces + 1] = rec
  return rec
end

function Adjudicate:computePoseEnvelope(st, mode, dt, nowTick)
  local baseSpeed = NetBudget.HERO_BASE_SPEED * (st.speedMul or 1.0)
  if mode == "sprint" then
    baseSpeed = baseSpeed * 1.45
  elseif mode == "ram" or mode == "leap" then
    baseSpeed = baseSpeed * 1.6
  end
  -- Apply speed modifiers from active effects
  for _, eff in pairs(st.activeEffects or {}) do
    if type(eff) == "table" and type(eff.speedMul) == "number" and eff.speedMul > 0 then
      baseSpeed = baseSpeed * eff.speedMul
    end
  end

  local dBlink = 0
  if mode == "blink" or mode == "dash"
    or (type(st.recentBlinkUntilTick) == "number" and nowTick <= st.recentBlinkUntilTick) then
    dBlink = NetBudget.BLINK_MAX_RANGE * (st.blinkRangeMul or 1.0) + (st.blinkBonusRange or 0)
  end

  local dForce = 0
  for i = 1, #st.activeForces do
    local f = st.activeForces[i]
    if nowTick >= f.startTick and nowTick <= f.expireTick then
      local stepAllowance = f.speed * dt * (1.0 + self.poseMarginEta)
      if type(f.minDisp) == "number" and f.minDisp > stepAllowance then
        stepAllowance = f.minDisp
      end
      dForce = dForce + stepAllowance
    end
  end

  local maxDist = baseSpeed * dt * (1.0 + self.poseMarginEta) + dBlink + dForce + self.poseBaseTol
  return maxDist, { baseSpeed = baseSpeed, dBlink = dBlink, dForce = dForce }
end

function Adjudicate:handlePose(msg, nowTick)
  local now = floor(tonumber(nowTick) or self.simTick)
  if now > self.simTick then self.simTick = now end
  local okEnv, stOrErr = self:validateEnvelope(msg.env, { requireExactTpEpoch = true })
  if not okEnv then
    self.stats.poseRejected = self.stats.poseRejected + 1
    local st = type(msg.env) == "table" and self.seats[msg.env.seat] or nil
    if st and (stOrErr == "stale_room_inst" or stOrErr == "stale_seat_gen" or stOrErr == "stale_tp_epoch") then
      return {
        accepted = false,
        reason = stOrErr,
        rebound = {
          roomInst = self.roomInst,
          seatGen = st.seatGen,
          tpEpoch = st.tpEpoch,
          targetPose = deepCopy(st.pose),
          reason = stOrErr,
        },
      }
    end
    return { accepted = false, reason = stOrErr }
  end
  local st = stOrErr
  if st._awaitingRoomHeroPose == true then
    self.stats.poseRejected = self.stats.poseRejected + 1
    return { accepted = false, reason = "awaiting_room_hero_pose" }
  end
  local prev = st.pose
  local nx, ny, nz = tonumber(msg.x) or 0, tonumber(msg.y) or 0, tonumber(msg.z) or 0
  local mode = msg.mode or "idle"

  local function rejectAndRebound(reason, detail)
    st.tpEpoch = st.tpEpoch + 1
    st.lastPoseSentAt = nil
    self.stats.poseRejected = self.stats.poseRejected + 1
    self.stats.rebounds = self.stats.rebounds + 1
    local rkey = tostring(reason or "unknown")
    self.stats.reboundByReason[rkey] = (self.stats.reboundByReason[rkey] or 0) + 1
    return {
      accepted = false,
      reason = reason,
      detail = detail,
      rebound = {
        tpEpoch = st.tpEpoch,
        targetPose = deepCopy(st.pose),
        reason = "reject_rebound",
      },
    }
  end

  local disp = dist2D(prev.x, prev.y, nx, ny)
  if (st.downed or st.moveBlocked) and disp > self.poseBaseTol then
    return rejectAndRebound(st.downed and "seat_downed" or "move_blocked", { disp = disp })
  end

  local isPhasing = next(st.phasingFlags or {}) ~= nil
    or (st.activeEffects and st.activeEffects.RushWeaponInvulnerable ~= nil)
    or (type(st.recentBlinkUntilTick) == "number" and now <= st.recentBlinkUntilTick)
  -- Fixed-point & room-barrier invariant: rebounding (nx, ny) back to st.pose when disp <= 0.5
  -- (stationary at Authority's own st.pose) or while st.moveBlocked == true (where disp > poseBaseTol
  -- was already rejected by "move_blocked" above, e.g. off-NavMesh entrance/exit doorway portals)
  -- would rebound st.pose onto itself in an infinite 30Hz tpEpoch loop.
  if not isPhasing and disp > 0.5 and not st.moveBlocked and type(self.isLocationBlocked) == "function" then
    if self.isLocationBlocked(nx, ny, st.seat) then
      return rejectAndRebound("location_blocked", { x = nx, y = ny })
    end
    -- Continuous sweep against wall-skipping walks/sprints when moving > 135px in one E_POSE.
    -- Retail WeaponBlink (`mode == "blink"`, displacement already capped by computePoseEnvelope)
    -- natively phases across interior trees/pillars/gaps on Lane 1 before Lane 2 E_FIRE arrives,
    -- while its landing point (nx, ny) is still validated above against walls/out-of-bounds.
    if disp > 135 and mode ~= "blink" and not self.isLocationBlocked(prev.x, prev.y, st.seat) then
      local steps = min(16, math.ceil(disp / 36))
      for i = 1, steps - 1 do
        local frac = i / steps
        local mx = prev.x + (nx - prev.x) * frac
        local my = prev.y + (ny - prev.y) * frac
        if self.isLocationBlocked(mx, my, st.seat) then
          return rejectAndRebound("location_blocked", { x = mx, y = my })
        end
      end
    end
  end

  local dtTicks = max(1, now - (st.lastPoseTick or now))
  local dt = dtTicks * Adjudicate.SIM_DT
  local sentAt = type(msg.env) == "table" and (tonumber(msg.env.clientTime) or tonumber(msg.env.sentAt)) or nil
  if sentAt and sentAt == sentAt and sentAt > 0 then
    if type(st.lastPoseSentAt) == "number" and sentAt > st.lastPoseSentAt then
      local sentDt = min(0.25, sentAt - st.lastPoseSentAt)
      if sentDt > dt then dt = sentDt end
    elseif st.lastPoseSentAt == nil then
      dt = max(dt, 0.06)
    end
  end
  local maxDist, envMeta = self:computePoseEnvelope(st, mode, dt, now)
  if disp > maxDist then
    return rejectAndRebound("displacement_exceeded", { disp = disp, maxDist = maxDist, envelope = envMeta })
  end

  -- Accept pose & update ACKed-Baseline watermark
  st.pose.x = nx
  st.pose.y = ny
  st.pose.z = nz
  st.pose.vx = tonumber(msg.vx) or 0
  st.pose.vy = tonumber(msg.vy) or 0
  st.pose.vz = tonumber(msg.vz) or 0
  st.pose.angle = tonumber(msg.aimAngle) or st.pose.angle
  st.pose.mode = mode
  st.lastPoseTick = now
  if sentAt and sentAt == sentAt and sentAt > 0 then
    st.lastPoseSentAt = sentAt
  end
  if type(msg.ackSnapTick) == "number" and msg.ackSnapTick > (st.ackedSnapTick or 0) then
    st.ackedSnapTick = floor(msg.ackSnapTick)
  end
  self.stats.poseAccepted = self.stats.poseAccepted + 1

  -- Re-evaluate handover status (e.g. if silence recovered & latency is healthy)
  self:evaluateHandover(st.seat, now)

  return {
    accepted = true,
    seat = st.seat,
    tpEpoch = st.tpEpoch,
    ackedSnapTick = st.ackedSnapTick,
    disp = disp,
    maxDist = maxDist,
  }
end

-- ==================== Fire-Time Effective Base Damage & Two-Stage Lifecycle ====================

local function resolveProjectileName(sjson, weaponName, explicitProj)
  if type(explicitProj) == "string" and explicitProj ~= "" then
    return explicitProj
  end
  if sjson and type(weaponName) == "string" then
    local w = sjson:getWeapon(weaponName)
    if type(w) == "table" and type(w.Projectile) == "string" then
      return w.Projectile
    end
  end
  return weaponName
end

local function iterTraits(traits)
  local list = {}
  if type(traits) ~= "table" then return list end
  for i = 1, #traits do
    local t = traits[i]
    if type(t) == "string" then
      list[#list + 1] = { name = t }
    elseif type(t) == "table" then
      list[#list + 1] = t
    end
  end
  for k, v in pairs(traits) do
    if type(k) == "string" and v then
      if type(v) == "table" then
        local copy = deepCopy(v)
        copy.name = copy.name or copy.Name or k
        list[#list + 1] = copy
      else
        list[#list + 1] = { name = k }
      end
    end
  end
  return list
end

-- Evaluates effective base damage at E_ATK_FIRE time from SJSON static base damage +
-- active C-11 ProjectileProperty overrides / H-10 hammer traits (Astra R5-01 / R6-01 / R7-01).
-- Optional `traitOverride` and `projPropsOverride` allow fire-time snapshot evaluation;
-- `opts.snapshotOnly = true` forbids hit-time live engine GetProjectileProperty queries (Astra R7 #2).
function Adjudicate:computeEffectiveBaseDamage(seat, weaponName, projName, traitOverride, projPropsOverride, opts)
  local st = self.seats[seat]
  local resolvedProj = resolveProjectileName(self.sjson, weaponName, projName)
  local projDef = self.sjson and self.sjson:getProjectile(resolvedProj) or nil
  local staticBase = (type(projDef) == "table" and tonumber(projDef.Damage)) or 0
  local snapshotOnly = type(opts) == "table" and opts.snapshotOnly == true

  if not snapshotOnly then
    local prevTraits, prevProps
    local swapped = false
    if st and (traitOverride ~= nil or projPropsOverride ~= nil) then
      prevTraits = st.traits
      prevProps = st.projectileProps
      if traitOverride ~= nil then st.traits = traitOverride end
      if projPropsOverride ~= nil then st.projectileProps = projPropsOverride end
      swapped = true
    end

    local function restoreSeatOverrides()
      if swapped then
        st.traits = prevTraits
        st.projectileProps = prevProps
        swapped = false
      end
    end

    if type(self.getEffectiveBaseDamage) == "function" then
      local okCall, resolved = pcall(self.getEffectiveBaseDamage, seat, weaponName, resolvedProj, staticBase)
      restoreSeatOverrides()
      if not okCall then error(resolved, 0) end
      if type(resolved) == "number" and resolved >= 0 then
        return resolved, resolvedProj
      end
    end

    if type(self.effectiveDamageResolver) == "function" then
      local okCall, resolved = pcall(self.effectiveDamageResolver, st, weaponName, resolvedProj, staticBase)
      restoreSeatOverrides()
      if not okCall then error(resolved, 0) end
      return resolved, resolvedProj
    end

    restoreSeatOverrides()
  end

  -- Direct C-11 ProjectileProperty override takes precedence if explicitly written
  local propsSource = projPropsOverride ~= nil and projPropsOverride or (st and st.projectileProps)
  if type(propsSource) == "table" and type(propsSource[resolvedProj]) == "table"
    and type(propsSource[resolvedProj].Damage) == "number" then
    return propsSource[resolvedProj].Damage, resolvedProj
  end

  local dmg = staticBase
  local traitsSource = traitOverride ~= nil and traitOverride or (st and st.traits)
  if type(traitsSource) == "table" then
    local traits = iterTraits(traitsSource)
    for i = 1, #traits do
      local t = traits[i]
      local tName = t.name or t.Name
      -- 1. Built-in retail hammer/trait rules (e.g. DaggerFinalHitTrait: WeaponDagger 20 + 20 = 40)
      local rule = tName and Adjudicate.TRAIT_RULES[tName] or nil
      local weaponOk = rule ~= nil and (
        rule.weapon == nil
        or rule.weapon == weaponName
        or (rule.projectiles ~= nil and rule.projectiles[resolvedProj] == true)
      )
      local ruleMatches = rule ~= nil
        and weaponOk
        and (rule.projectile == nil or rule.projectile == resolvedProj)
        and (rule.projectiles == nil or rule.projectiles[resolvedProj] == true)
      if ruleMatches then
        if type(rule.damageSet) == "number" then
          dmg = rule.damageSet
        end
        if type(rule.damageAdd) == "number" then
          dmg = dmg + rule.damageAdd
        end
        if type(rule.damageMul) == "number" then
          dmg = dmg * rule.damageMul
        end
      end
      -- 2. Generic retail PropertyChanges ({ ProjectileName, ProjectileProperty = "Damage", ChangeValue, ChangeType })
      local changes = t.PropertyChanges or t.propertyChanges
      if type(changes) == "table" then
        for j = 1, #changes do
          local ch = changes[j]
          if type(ch) == "table" and ch.ProjectileProperty == "Damage"
            and (ch.ProjectileName == nil or ch.ProjectileName == resolvedProj) then
            local val = tonumber(ch.ChangeValue) or 0
            if ch.ChangeType == "Add" then
              dmg = dmg + val
            elseif ch.ChangeType == "Multiply" then
              dmg = dmg * val
            else
              dmg = val
            end
          end
        end
      end
    end
  end
  return max(0, dmg), resolvedProj
end

-- Computes two-stage fire instance lifecycle (§2.2, §5.2, Astra R6-01):
--   Stage 1: action + projectile flight duration -> lastLegalHitTick (t_end)
--   Stage 2: expireTick = lastLegalHitTick + W_HIT_LATE_TICKS (30) + schedMargin
function Adjudicate:computeFireLifecycle(seat, weaponName, projName, fireTick, opts)
  opts = opts or {}
  local st = self.seats[seat]
  local resolvedProj = resolveProjectileName(self.sjson, weaponName, projName)
  local projDef = self.sjson and self.sjson:getProjectile(resolvedProj) or nil

  local startDelaySec = (type(projDef) == "table" and tonumber(projDef.StartDelay)) or 0
  local speed = (type(projDef) == "table" and tonumber(projDef.Speed)) or 0
  local range = (type(projDef) == "table" and tonumber(projDef.Range)) or 0
  local rangeMul = tonumber(opts.rangeMul) or 1.0
  local lifetimeNonExMaxMultiplier = tonumber(opts.lifetimeNonExMaxMultiplier)

  if st then
    local traits = iterTraits(st.traits)
    for i = 1, #traits do
      local t = traits[i]
      local tName = t.name or t.Name
      local rule = tName and Adjudicate.TRAIT_RULES[tName] or nil
      if rule and (rule.projectile == nil or rule.projectile == resolvedProj) then
        if type(rule.rangeMul) == "number" then
          rangeMul = rangeMul * rule.rangeMul
        end
        if type(rule.lifetimeNonExMaxMultiplier) == "number" then
          lifetimeNonExMaxMultiplier = rule.lifetimeNonExMaxMultiplier
        end
      end
      if type(t.rangeMul) == "number" and (t.projectile == nil or t.projectile == resolvedProj) then
        rangeMul = rangeMul * t.rangeMul
      end
      if type(t.lifetimeNonExMaxMultiplier) == "number" then
        lifetimeNonExMaxMultiplier = t.lifetimeNonExMaxMultiplier
      end
    end
    local pProps = st.projectileProps[resolvedProj]
    if type(pProps) == "table" then
      if type(pProps.Range) == "number" then range = pProps.Range end
      if type(pProps.Speed) == "number" then speed = pProps.Speed end
      if type(pProps.StartDelay) == "number" then startDelaySec = pProps.StartDelay end
    end
  end

  local flightSec = 0
  if type(opts.actionDurationSec) == "number" and opts.actionDurationSec >= 0 then
    flightSec = opts.actionDurationSec
  elseif speed > 0 and range > 0 then
    flightSec = startDelaySec + (range * rangeMul) / speed
  else
    -- Melee swing active window (default ~0.18s)
    flightSec = startDelaySec + 0.18
  end
  if opts.hasReturnTrip then
    flightSec = flightSec * 2.0
  end

  local actionTicks = max(1, ceil(flightSec * Adjudicate.SIM_HZ))
  local lastLegalHitTick = fireTick + actionTicks
  local expireTick = lastLegalHitTick + Adjudicate.W_HIT_LATE_TICKS + self.schedMarginTicks

  return {
    lastLegalHitTick = lastLegalHitTick,
    expireTick = expireTick,
    projectileLifetimeTicks = actionTicks,
    flightSec = flightSec,
    effectiveRange = range * rangeMul,
    lifetimeNonExMaxMultiplier = lifetimeNonExMaxMultiplier,
  }
end

-- ==================== Attack / Charge / Hold / Aim Handlers (§2.2) ====================

function Adjudicate:applyWeaponLocomotionAllowance(st, weaponName, now)
  if not st or type(weaponName) ~= "string" or weaponName == "" then return end
  local pol = (self.sjson and type(self.sjson.getWeaponMovePolicy) == "function")
    and self.sjson:getWeaponMovePolicy(weaponName) or nil
  local w = (self.sjson and type(self.sjson.getWeapon) == "function")
    and self.sjson:getWeapon(weaponName) or nil
  if (pol and pol.isBlink) or weaponName == "WeaponBlink" then
    -- C++ WeaponBlink spans ChargeTimeFrames=3 (0.05s) + BlinkDuration=0.20s; keep blink
    -- displacement envelope alive across dash-strike cancel (E_ATK_LOCOMOTION_END canceled=true).
    st.recentBlinkUntilTick = max(st.recentBlinkUntilTick or 0, now + 24)
  end
  local rawSv = max(
    math.abs(tonumber(w and w.SelfVelocity) or 0),
    math.abs(tonumber(w and w.ChargeSelfVelocity) or 0)
  )
  if (pol and pol.hasSelfVelocity) or rawSv > 0 then
    local sv = max(rawSv, 650)
    local durSec = max(0.32, (pol and tonumber(pol.rootSec)) or 0.26)
    local durTicks = max(1, ceil(durSec * Adjudicate.SIM_HZ))
    local minDisp = min(220, sv * 0.10)
    local srcKey = "weapon_self_vel:" .. weaponName
    for i = 1, #st.activeForces do
      local f = st.activeForces[i]
      if f.sourceKey == srcKey then
        f.speed = max(f.speed or 0, sv)
        f.minDisp = max(f.minDisp or 0, minDisp)
        f.startTick = min(f.startTick or now, now)
        f.expireTick = max(f.expireTick or now, now + durTicks)
        return
      end
    end
    self:registerHeroForce(st.seat, {
      vx = sv,
      vy = 0,
      impulse = sv,
      minDisp = minDisp,
      durationSec = durSec,
      sourceKey = srcKey,
    }, now)
  end
end

function Adjudicate:handleAtkChargeStart(msg, nowTick)
  local now = floor(tonumber(nowTick) or self.simTick)
  local okEnv, stOrErr = self:validateEnvelope(msg.env, { rejectOlderTpEpoch = true })
  if not okEnv then return { accepted = false, reason = stOrErr } end
  local st = stOrErr
  self:applyWeaponLocomotionAllowance(st, msg.weaponName, now)
  st.weaponCharge[msg.weaponName] = {
    actionId = msg.actionId,
    stage = msg.chargeStage or 0,
    chargeValue = 0,
    startedTick = now,
    targetPoint = msg.targetPoint and deepCopy(msg.targetPoint) or nil,
    targetStack = msg.targetStack and deepCopy(msg.targetStack) or nil,
    markedTargetKeys = msg.markedTargetKeys and deepCopy(msg.markedTargetKeys) or nil,
  }
  return { accepted = true, seat = st.seat, weaponName = msg.weaponName, stage = msg.chargeStage or 0 }
end

function Adjudicate:handleAtkChargeStage(msg, nowTick)
  local okEnv, stOrErr = self:validateEnvelope(msg.env, { rejectOlderTpEpoch = true })
  if not okEnv then return { accepted = false, reason = stOrErr } end
  local st = stOrErr
  local rec = st.weaponCharge[msg.weaponName] or { actionId = msg.actionId }
  rec.stage = msg.chargeStage or rec.stage or 0
  rec.chargeValue = tonumber(msg.chargeValue) or rec.chargeValue or 0
  if msg.targetPoint then rec.targetPoint = deepCopy(msg.targetPoint) end
  if msg.targetStack then rec.targetStack = deepCopy(msg.targetStack) end
  if msg.markedTargetKeys then rec.markedTargetKeys = deepCopy(msg.markedTargetKeys) end
  st.weaponCharge[msg.weaponName] = rec
  return { accepted = true, seat = st.seat, weaponName = msg.weaponName, stage = rec.stage, chargeValue = rec.chargeValue }
end

function Adjudicate:handleAtkChargeCancel(msg)
  local okEnv, stOrErr = self:validateEnvelope(msg.env, { rejectOlderTpEpoch = true })
  if not okEnv then return { accepted = false, reason = stOrErr } end
  local st = stOrErr
  st.weaponCharge[msg.weaponName] = nil
  return { accepted = true, seat = st.seat, weaponName = msg.weaponName }
end

function Adjudicate:handleAtkRelease(msg)
  local okEnv, stOrErr = self:validateEnvelope(msg.env, { rejectOlderTpEpoch = true })
  if not okEnv then return { accepted = false, reason = stOrErr } end
  local st = stOrErr
  st.weaponCharge[msg.weaponName] = nil
  return { accepted = true, seat = st.seat, weaponName = msg.weaponName, released = true }
end

-- Torch early powershot window (opens window ONLY; NEVER unconditionally fires, §2.2, Astra R2-11)
function Adjudicate:handleAtkEarlyWindow(msg)
  local okEnv, stOrErr = self:validateEnvelope(msg.env, { rejectOlderTpEpoch = true })
  if not okEnv then return { accepted = false, reason = stOrErr } end
  local st = stOrErr
  st.earlyWindows[msg.weaponName] = {
    actionId = msg.actionId,
    triggerKind = msg.triggerKind,
    windowStartSec = msg.windowStartSec,
    windowEndSec = msg.windowEndSec,
  }
  return { accepted = true, seat = st.seat, weaponName = msg.weaponName, fired = false }
end

function Adjudicate:handleAtkLocomotionEnd(msg, nowTick)
  local now = floor(tonumber(nowTick) or self.simTick)
  local okEnv, stOrErr = self:validateEnvelope(msg.env, { rejectOlderTpEpoch = true })
  if not okEnv then return { accepted = false, reason = stOrErr } end
  local st = stOrErr
  if msg.canceled then
    -- WeaponBlink RushWeaponInvulnerable Cancelable=true (§3.1)
    if st.activeEffects then
      st.activeEffects.RushWeaponInvulnerable = nil
      st.activeEffects.RushWeaponImmuneToForce = nil
    end
  end
  if msg.continueSprint then
    st.pose.mode = "sprint"
    st.holdChannels.sprint = true
  else
    if st.pose.mode == "blink" or st.pose.mode == "dash" or st.pose.mode == "ram" then
      st.pose.mode = "idle"
    end
  end
  if type(msg.endPose) == "table" then
    local disp = dist2D(st.pose.x, st.pose.y, msg.endPose.x, msg.endPose.y)
    local maxDist = self:computePoseEnvelope(st, "blink", Adjudicate.SIM_DT, now)
    if disp <= maxDist then
      st.pose.x = msg.endPose.x
      st.pose.y = msg.endPose.y
      st.pose.z = msg.endPose.z or st.pose.z
      st.pose.angle = msg.endPose.angle or st.pose.angle
    end
  end
  return {
    accepted = true,
    seat = st.seat,
    weaponName = msg.weaponName,
    blocked = msg.blocked == true,
    continueSprint = msg.continueSprint == true,
    canceled = msg.canceled == true,
  }
end

function Adjudicate:handleHold(msg)
  local okEnv, stOrErr = self:validateEnvelope(msg.env, { rejectOlderTpEpoch = true })
  if not okEnv then return { accepted = false, reason = stOrErr } end
  local st = stOrErr
  st.holdChannels[msg.channel] = msg.pressed == true or nil
  return { accepted = true, seat = st.seat, channel = msg.channel, pressed = msg.pressed == true }
end

function Adjudicate:handleAimTarget(msg)
  local okEnv, stOrErr = self:validateEnvelope(msg.env, { rejectOlderTpEpoch = true })
  if not okEnv then return { accepted = false, reason = stOrErr } end
  local st = stOrErr
  st.aimTarget = {
    actionId = msg.actionId,
    targetPoint = deepCopy(msg.targetPoint),
    aimAngle = msg.aimAngle,
    markedTargetKeys = msg.markedTargetKeys and deepCopy(msg.markedTargetKeys) or nil,
  }
  if type(msg.aimAngle) == "number" then
    st.pose.angle = msg.aimAngle
  end
  return { accepted = true, seat = st.seat }
end

-- Resolve the owning sub-weapon for a projectile belonging to a fire instance
-- (e.g. ProjectileStaffSwing3 -> WeaponStaffSwing3 under a WeaponStaffSwing fire).
function Adjudicate:resolveSubProjectileWeapon(baseWeaponName, projName, hintWeaponName)
  if type(hintWeaponName) == "string" and hintWeaponName ~= "" and hintWeaponName ~= baseWeaponName and self.sjson then
    local wdef = type(self.sjson.getWeapon) == "function" and self.sjson:getWeapon(hintWeaponName) or nil
    if type(wdef) == "table" and wdef.Projectile == projName then
      return hintWeaponName
    end
    if type(self.sjson.getProjectileOwners) == "function" then
      local owners = self.sjson:getProjectileOwners(projName)
      if type(owners) == "table" and owners[hintWeaponName] == true then
        return hintWeaponName
      end
    end
  end
  if self.sjson and type(self.sjson.getProjectileOwners) == "function" and type(self.sjson.getWeapon) == "function" then
    local owners = self.sjson:getProjectileOwners(projName)
    if type(owners) == "table" then
      local exact = nil
      for wName in pairs(owners) do
        if wName ~= baseWeaponName then
          local wdef = self.sjson:getWeapon(wName)
          if type(wdef) == "table" and wdef.Projectile == projName then
            if exact == nil or wName < exact then
              exact = wName
            end
          end
        end
      end
      if exact ~= nil then
        return exact
      end
    end
  end
  return baseWeaponName
end

-- E_ATK_FIRE: registers 4-tuple (roomInst, seat, seatGen, actionId) in XH-05.activeFireInstances,
-- evaluates fire-time effectiveBaseDamage & two-stage lifecycle (Astra R5-01 / R6-01 / R7-01).
function Adjudicate:handleAtkFire(msg, nowTick, opts)
  local now = floor(tonumber(nowTick) or self.simTick)
  if now > self.simTick then self.simTick = now end
  local okEnv, stOrErr = self:validateEnvelope(msg.env, { rejectOlderTpEpoch = true })
  if not okEnv then return { accepted = false, reason = stOrErr } end
  local st = stOrErr
  if st.downed then
    return { accepted = false, reason = "seat_downed" }
  end

  local fkey = Adjudicate.fireKey(msg.env.roomInst, msg.env.seat, msg.env.seatGen, msg.actionId)
  if self.activeFireInstances[fkey] then
    return { accepted = false, reason = "duplicate_fire", fireKey = fkey }
  end

  -- Handle WeaponBlink invulnerability activation (16 frames @ 60fps = 266.7ms, Cancelable=true)
  -- and SJSON weapon SelfVelocity / ChargeSelfVelocity / Blink displacement envelope allowances.
  self:applyWeaponLocomotionAllowance(st, msg.weaponName, now)
  if msg.weaponName == "WeaponBlink" then
    st.activeEffects.RushWeaponInvulnerable = {
      stacks = 1,
      remainingSec = NetBudget.DASH_IFRAME_MS / 1000,
      cancelable = true,
      expireTick = now + 16,
    }
    st.pose.mode = "blink"
  end

  local traitSnapshot = nil
  if type(opts) == "table" and type(opts.traits) == "table" then
    traitSnapshot = deepCopy(opts.traits)
  elseif type(st.traits) == "table" then
    traitSnapshot = deepCopy(st.traits)
  end
  local projPropsSnapshot = type(st.projectileProps) == "table" and deepCopy(st.projectileProps) or nil
  local effDmg, resolvedProj = self:computeEffectiveBaseDamage(
    st.seat,
    msg.weaponName,
    opts and opts.sourceProjectile,
    traitSnapshot,
    projPropsSnapshot
  )
  local projSet = {}
  local function addKnownProj(p)
    if type(p) == "string" and p ~= "" and p ~= "null" then
      projSet[p] = true
    end
  end
  if type(self.resolveWeaponProjectiles) == "function" then
    local resolvedList = self.resolveWeaponProjectiles(msg.weaponName, self.sjson)
    if type(resolvedList) == "table" then
      for i = 1, #resolvedList do addKnownProj(resolvedList[i]) end
      for k, v in pairs(resolvedList) do
        if type(k) == "string" and v then addKnownProj(k) end
      end
      if (resolvedProj == nil or resolvedProj == msg.weaponName) and type(resolvedList[1]) == "string" and resolvedList[1] ~= "" then
        resolvedProj = resolvedList[1]
      end
    end
  end
  if self.sjson and type(self.sjson.getWeaponProjectiles) == "function" then
    local sjsonList = self.sjson:getWeaponProjectiles(msg.weaponName)
    if type(sjsonList) == "table" then
      for i = 1, #sjsonList do addKnownProj(sjsonList[i]) end
    end
  end
  if type(opts) == "table" then
    addKnownProj(opts.sourceProjectile)
    if type(opts.projectiles) == "table" then
      for i = 1, #opts.projectiles do addKnownProj(opts.projectiles[i]) end
      for k, v in pairs(opts.projectiles) do
        if type(k) == "string" and v then addKnownProj(k) end
      end
    end
  end
  addKnownProj(resolvedProj)
  local life = self:computeFireLifecycle(st.seat, msg.weaponName, resolvedProj, now, opts)
  local isAuthSustained = (self.sustainedWeapons[msg.weaponName] == true)
    or (self.sustainedProjectiles[resolvedProj] == true)
    or (opts and opts.isAuthoritySustained == true)

  -- Pre-compute fire-time effectiveBaseDamage for EVERY projectile in this weapon's
  -- projectile family at E_ATK_FIRE time so handleHit NEVER queries live hit-time
  -- engine GetProjectileProperty (Astra R7 Major #2).
  local projEffectiveBaseDamage = {}
  if type(resolvedProj) == "string" and resolvedProj ~= "" then
    projEffectiveBaseDamage[resolvedProj] = effDmg
  end
  local sortedProjs = {}
  for pName in pairs(projSet) do
    sortedProjs[#sortedProjs + 1] = pName
  end
  table.sort(sortedProjs)
  for i = 1, #sortedProjs do
    local pName = sortedProjs[i]
    if projEffectiveBaseDamage[pName] == nil then
      local subWeapon = self:resolveSubProjectileWeapon(msg.weaponName, pName)
      local subDmg = self:computeEffectiveBaseDamage(
        st.seat,
        subWeapon,
        pName,
        traitSnapshot,
        projPropsSnapshot
      )
      local hasExplicitProjDef = (self.sjson and type(self.sjson.getProjectile) == "function"
          and self.sjson:getProjectile(pName) ~= nil)
        or (type(projPropsSnapshot) == "table"
          and type(projPropsSnapshot[pName]) == "table"
          and type(projPropsSnapshot[pName].Damage) == "number")
      if subDmg <= 0 and not hasExplicitProjDef and (effDmg or 0) > 0 then
        subDmg = effDmg
      end
      projEffectiveBaseDamage[pName] = subDmg
    end
  end

  local inst = {
    key = fkey,
    roomInst = msg.env.roomInst,
    seat = msg.env.seat,
    seatGen = msg.env.seatGen,
    actionId = msg.actionId,
    fireTick = now,
    weaponName = msg.weaponName,
    sourceProjectile = resolvedProj,
    projectiles = projSet,
    effectiveBaseDamage = effDmg,
    projEffectiveBaseDamage = projEffectiveBaseDamage,
    traitSnapshot = traitSnapshot,
    projPropsSnapshot = projPropsSnapshot,
    chargeStage = msg.chargeStage or 0,
    chargeValue = tonumber(msg.chargeValue) or 0,
    isPerfectCharge = msg.isPerfectCharge == true,
    isEx = (msg.chargeStage or 0) > 0,
    projectileLifetimeTicks = life.projectileLifetimeTicks,
    lastLegalHitTick = life.lastLegalHitTick,
    expireTick = life.expireTick,
    lifetimeNonExMaxMultiplier = life.lifetimeNonExMaxMultiplier,
    consumedHitKeys = {},
    isAuthoritySustained = isAuthSustained,
    origin = msg.origin and deepCopy(msg.origin) or nil,
    targetStack = msg.targetStack and deepCopy(msg.targetStack) or nil,
    markedTargetKeys = msg.markedTargetKeys and deepCopy(msg.markedTargetKeys) or nil,
  }
  self.activeFireInstances[fkey] = inst
  st.weaponCharge[msg.weaponName] = nil
  self.stats.firesRegistered = self.stats.firesRegistered + 1

  return {
    accepted = true,
    fireKey = fkey,
    effectiveBaseDamage = effDmg,
    sourceProjectile = resolvedProj,
    fireTick = now,
    lastLegalHitTick = life.lastLegalHitTick,
    expireTick = life.expireTick,
  }
end

-- ==================== E_HIT Adjudication (Player Direct Weapon / Fast Proj -> Enemy) ====================

function Adjudicate:handleHit(msg, nowTick, opts)
  local now = floor(tonumber(nowTick) or self.simTick)
  if now > self.simTick then self.simTick = now end
  opts = opts or {}

  local okEnv, stOrErr = self:validateEnvelope(msg.env, { rejectOlderTpEpoch = false })
  if not okEnv then
    self.stats.hitsRejected = self.stats.hitsRejected + 1
    return { accepted = false, damage = 0, reason = stOrErr }
  end
  local st = stOrErr

  -- 1. Lookup 4-tuple (roomInst, seat, seatGen, attackId) in XH-05.activeFireInstances
  local fkey = Adjudicate.fireKey(msg.env.roomInst, msg.env.seat, msg.env.seatGen, msg.attackId)
  local fireInst = self.activeFireInstances[fkey]
  if not fireInst then
    self.stats.hitsRejected = self.stats.hitsRejected + 1
    return { accepted = false, damage = 0, reason = "unknown_fire_instance", fireKey = fkey }
  end

  -- 2. Two-stage expiry check: allow hits arriving up to expireTick = lastLegalHitTick + 30 + schedMargin
  if now > fireInst.expireTick then
    self.activeFireInstances[fkey] = nil
    self.stats.hitsRejected = self.stats.hitsRejected + 1
    return { accepted = false, damage = 0, reason = "fire_instance_expired", fireKey = fkey }
  end

  -- 3. Forbid client E_HIT for authority-owned sustained fields / parabolic projectiles (§3.3 row 2)
  if fireInst.isAuthoritySustained
    or (msg.sourceProjectile ~= nil and self.sustainedProjectiles and self.sustainedProjectiles[msg.sourceProjectile] == true) then
    self.stats.hitsRejected = self.stats.hitsRejected + 1
    return { accepted = false, damage = 0, reason = "authority_owned_projectile", fireKey = fkey }
  end

  -- 3b. D137 W7-A / W8-A (Opus P-1/P-2, Astra #3 & Major #2): Symmetric partition check with
  -- `shouldSuppressNativeEnemyDamage` using BOTH `msg.weaponName` and `msg.sourceProjectile`.
  -- Rejects independent procs (`proc_native`) AND forged/stale cross-weapon `attackId` mismatches
  -- (`weapon_mismatch`, e.g. claiming melee attackId for ProjectileDaggerThrow).
  local hasMsgProj = type(msg.sourceProjectile) == "string" and msg.sourceProjectile ~= ""
  local hasMsgWeapon = type(msg.weaponName) == "string" and msg.weaponName ~= ""
  if hasMsgProj or hasMsgWeapon then
    if not self:belongsToFireInstance(fireInst, hasMsgWeapon and msg.weaponName or nil, hasMsgProj and msg.sourceProjectile or nil) then
      local isWeaponMismatch = false
      if hasMsgWeapon and msg.weaponName ~= fireInst.weaponName and msg.weaponName ~= fireInst.sourceProjectile then
        isWeaponMismatch = true
      elseif hasMsgProj and self.sjson and type(self.sjson.getProjectileOwners) == "function" then
        local owners = self.sjson:getProjectileOwners(msg.sourceProjectile)
        if type(owners) == "table" and next(owners) ~= nil and not owners[fireInst.weaponName] then
          isWeaponMismatch = true
        end
      end
      self.stats.hitsRejected = self.stats.hitsRejected + 1
      return {
        accepted = false,
        damage = 0,
        reason = isWeaponMismatch and "weapon_mismatch" or "proc_native",
        fireKey = fkey,
      }
    end
  end

  -- 4. Dedup (hitSeq, targetKey) within this fire instance
  local dkey = Adjudicate.hitDedupKey(msg.hitSeq, msg.targetKey)
  if fireInst.consumedHitKeys[dkey] then
    self.stats.hitsDeduped = self.stats.hitsDeduped + 1
    return { accepted = false, damage = 0, reason = "duplicate_hit", fireKey = fkey, dedupKey = dkey }
  end

  -- 5. Query XH-05 ring[31] with strict W_max = 250 ms clamp (NEVER falls back to now!)
  local hist = self:queryEnemyHistory(msg.targetKey, msg.env.viewTick, now, Adjudicate.W_MAX_TICKS)
  if not hist.found or not hist.entry then
    self.stats.hitsRejected = self.stats.hitsRejected + 1
    return { accepted = false, damage = 0, reason = "target_not_in_history", queryTick = hist.queryTick, clamped = hist.clamped }
  end
  if not hist.entry.alive then
    self.stats.hitsRejected = self.stats.hitsRejected + 1
    return { accepted = false, damage = 0, reason = "target_dead", queryTick = hist.queryTick, clamped = hist.clamped }
  end

  -- Position validation with §3.3 tolerance inequality: baseTol + radius + V * max(0, delta - W_max)
  if type(msg.targetPos) == "table" then
    local claimDist = dist2D(hist.entry.x, hist.entry.y, msg.targetPos.x, msg.targetPos.y)
    local tol = self.hitBaseTol + (hist.entry.radius or 55.0) + self.enemyMaxSpeed * (hist.excessLagSec or 0)
    if claimDist > tol then
      self.stats.hitsRejected = self.stats.hitsRejected + 1
      return {
        accepted = false,
        damage = 0,
        reason = "target_pos_mismatch",
        claimDist = claimDist,
        tolerance = tol,
        queryTick = hist.queryTick,
        clamped = hist.clamped,
      }
    end
  end

  -- 6. Mark consumed & reconstruct authoritative triggerArgs -> CalculateBaseDamage
  fireInst.consumedHitKeys[dkey] = true

  local hitTick = floor(tonumber(opts.hitTick) or msg.env.viewTick or now)
  local lifeTicks = max(1, fireInst.projectileLifetimeTicks or 1)
  local lifeFrac = opts.lifetimeFraction
  if lifeFrac == nil then
    lifeFrac = clamp((hitTick - fireInst.fireTick) / lifeTicks, 0, 1)
  else
    lifeFrac = clamp(lifeFrac, 0, 1)
  end

  local lifeMaxMult = opts.lifetimeNonExMaxMultiplier or fireInst.lifetimeNonExMaxMultiplier
  local lifetimeMultiplierApplied = (lifeFrac ~= nil and lifeFrac > 0)
    and (type(lifeMaxMult) == "number" and lifeMaxMult ~= 1.0)
    and (not fireInst.isEx)

  -- 6b. Per-sub-projectile fire-time effective base damage billing (Opus R6 R-1 / Astra R7 #2):
  -- Always read from the fire-time pre-computed `fireInst.projEffectiveBaseDamage[hitProj]`.
  -- For any unforeseen dynamic projectile absent from `fireInst.projectiles` at fire time,
  -- compute strictly from `fireInst.projPropsSnapshot` / SJSON static base + `fireInst.traitSnapshot`
  -- (`snapshotOnly = true`) — NEVER invoke hit-time live `getEffectiveBaseDamage` / `GetProjectileProperty`!
  local hitProj = hasMsgProj and msg.sourceProjectile or fireInst.sourceProjectile
  local hitWeapon = fireInst.weaponName
  local hitBase = fireInst.effectiveBaseDamage

  if type(hitProj) == "string" and hitProj ~= "" and hitProj ~= fireInst.sourceProjectile then
    hitWeapon = self:resolveSubProjectileWeapon(fireInst.weaponName, hitProj, hasMsgWeapon and msg.weaponName or nil)
    fireInst.projEffectiveBaseDamage = fireInst.projEffectiveBaseDamage or {}
    local cached = fireInst.projEffectiveBaseDamage[hitProj]
    if type(cached) == "number" then
      hitBase = cached
    else
      local computed = self:computeEffectiveBaseDamage(
        msg.env.seat,
        hitWeapon,
        hitProj,
        fireInst.traitSnapshot,
        fireInst.projPropsSnapshot,
        { snapshotOnly = true }
      )
      local hasExplicitProjDef = (self.sjson and type(self.sjson.getProjectile) == "function"
          and self.sjson:getProjectile(hitProj) ~= nil)
        or (type(fireInst.projPropsSnapshot) == "table"
          and type(fireInst.projPropsSnapshot[hitProj]) == "table"
          and type(fireInst.projPropsSnapshot[hitProj].Damage) == "number")
      if computed <= 0 and not hasExplicitProjDef and (fireInst.effectiveBaseDamage or 0) > 0 then
        computed = fireInst.effectiveBaseDamage
      end
      fireInst.projEffectiveBaseDamage[hitProj] = computed
      hitBase = computed
    end
  end

  local triggerArgs = {
    DamageAmount = hitBase, -- Fire-time cached effective base damage for this projectile!
    WeaponName = hitWeapon or fireInst.weaponName,
    SourceProjectile = hitProj,
    ProjectileVolley = msg.projectileVolley or 0,
    DistanceSquared = msg.distanceSquared or 0,
    ChargeMul = msg.chargeMul or 1.0,
    EffectArgs = msg.effectArgs,
    LifetimeFraction = lifeFrac,
    LifetimeNonExMaxMultiplier = lifeMaxMult,
    LifetimeMultiplierApplied = lifetimeMultiplierApplied,
    IsEx = fireInst.isEx,
  }

  local finalDamage = self.calculateBaseDamage(triggerArgs, {
    damageMultiplier = opts.damageMultiplier ~= nil and opts.damageMultiplier or self.damageMultiplier,
    luaOutgoingMultiplier = opts.luaOutgoingMultiplier,
    backstabMultiplier = opts.backstabMultiplier,
    roundResult = opts.roundResult,
  })

  if type(self.onApplyEnemyDamage) == "function" then
    self.onApplyEnemyDamage(msg.targetKey, finalDamage, triggerArgs, st, now)
  end

  self.stats.hitsAccepted = self.stats.hitsAccepted + 1
  return {
    accepted = true,
    fireKey = fkey,
    damage = finalDamage,
    effectiveBaseDamage = hitBase,
    lifetimeFraction = lifeFrac,
    lifetimeMultiplierApplied = lifetimeMultiplierApplied,
    queryTick = hist.queryTick,
    clamped = hist.clamped,
    deltaMs = hist.deltaMs,
    triggerArgs = triggerArgs,
  }
end

-- ==================== MP-01 Handover to Embedded Headless Predictor P_p^auth ====================

function Adjudicate:evaluateHandover(seat, nowTick)
  local st = self.seats[seat]
  if not st then return nil, "unknown_seat" end
  local now = floor(tonumber(nowTick) or self.simTick)

  local silenceMs = max(0, (now - (st.lastPoseTick or now)) * Adjudicate.SIM_DT * 1000)
  local isSuspect = (silenceMs > NetBudget.SUSPECT_SILENCE_MS)
  local targetBufMs = NetBudget.computeTargetBufferMs(st.rttP99Ms, st.jitterSigmaMs)
  local totalDeltaMs = (st.rttP99Ms or 0) + targetBufMs + (NetBudget.SNAP_DT * 1000)
  local isHighLatency = (totalDeltaMs > NetBudget.W_EXIST_MS)

  if isSuspect then
    st.presence = "suspect"
  elseif st.online then
    st.presence = "ok"
  else
    st.presence = "offline"
  end

  local wantsTakeover = (st.noClient == true) or isSuspect or isHighLatency
  if wantsTakeover and not st.authPredictorTakeover then
    st.authPredictorTakeover = true
    st.handoverTick = now
    -- Snapshot/copy active consumedHurtKeys and subHitFrontiers at handover boundary (Astra R4-03)
    local copiedKeys = {}
    for dkey, expTick in pairs(st.consumedHurtKeys) do
      if expTick >= now then
        copiedKeys[dkey] = expTick
      end
    end
    st.authPredictor = {
      copiedAtTick = now,
      reason = st.noClient and "no_client" or (isSuspect and "suspect_silence" or "sustained_high_latency"),
      consumedHurtKeys = copiedKeys,
      subHitFrontiers = deepCopy(st.subHitFrontiers),
    }
    self.stats.handovers = self.stats.handovers + 1
  elseif not wantsTakeover and st.authPredictorTakeover and not st.noClient then
    -- Smoothly return control to client P_p once silence & latency recover
    st.authPredictorTakeover = false
    st.handoverTick = nil
  end

  return {
    seat = seat,
    authPredictorTakeover = st.authPredictorTakeover,
    handoverTick = st.handoverTick,
    presence = st.presence,
    silenceMs = silenceMs,
    totalDeltaMs = totalDeltaMs,
    reason = st.authPredictor and st.authPredictor.reason or nil,
  }
end

-- ==================== E_HURT Adjudication (Enemy / Proj / Trap -> Hero) ====================

local function isHeroInvulnerable(st, nowTick)
  if next(st.invulnerableFlags or {}) ~= nil then
    return true
  end
  local rush = st.activeEffects and st.activeEffects.RushWeaponInvulnerable
  if type(rush) == "table" then
    if rush.expireTick == nil or nowTick < rush.expireTick then
      return true
    end
  end
  return false
end

function Adjudicate:handleHurt(msg, nowTick, opts)
  local now = floor(tonumber(nowTick) or self.simTick)
  if now > self.simTick then self.simTick = now end
  opts = opts or {}

  local okEnv, stOrErr = self:validateEnvelope(msg.env, { rejectOlderTpEpoch = false })
  if not okEnv then
    self.stats.hurtsRejected = self.stats.hurtsRejected + 1
    return { accepted = false, damage = 0, reason = stOrErr }
  end
  local st = stOrErr
  local producer = msg.producer or "client"
  local vTick = floor(tonumber(msg.env.viewTick) or now)

  -- 1. Enforce MP-01 handoverTick boundary (Astra R4-03):
  --    client P_p only submits viewTick < handoverTick; auth P_p^auth only adjudicates simTick >= handoverTick.
  if st.authPredictorTakeover and st.handoverTick ~= nil then
    if producer == "client" and vTick >= st.handoverTick then
      self.stats.hurtsRejected = self.stats.hurtsRejected + 1
      return { accepted = false, damage = 0, reason = "handover_to_auth", handoverTick = st.handoverTick }
    elseif producer == "auth" and vTick < st.handoverTick then
      self.stats.hurtsRejected = self.stats.hurtsRejected + 1
      return { accepted = false, damage = 0, reason = "pre_handover_auth_rejected", handoverTick = st.handoverTick }
    end
  end

  local normProjKey = msg.projKey ~= nil and Adjudicate.normalizeProjKey(msg.projKey) or nil

  -- 2. Shared physical collision dedup tuple across P_p and P_p^auth:
  --    (seat, sourceKey, sourceActionSeq, projKey?, subHitIdx)
  local dedupKey = Adjudicate.hurtDedupKey(st.seat, msg.sourceKey, msg.sourceActionSeq, normProjKey, msg.subHitIdx or 0)
  local existingExp = st.consumedHurtKeys[dedupKey]
  local copiedExp = st.authPredictor and st.authPredictor.consumedHurtKeys and st.authPredictor.consumedHurtKeys[dedupKey]
  if (existingExp and existingExp >= now) or (copiedExp and copiedExp >= now) then
    self.stats.hurtsDeduped = self.stats.hurtsDeduped + 1
    return { accepted = false, damage = 0, reason = "duplicate_hurt", dedupKey = dedupKey }
  end

  -- 3. Existence validation within W_exist = 500 ms (tombstone ring for proj/trap, history ring for melee)
  local ageTicks = now - vTick
  if ageTicks > Adjudicate.W_EXIST_TICKS then
    self.stats.hurtsRejected = self.stats.hurtsRejected + 1
    self.stats.staleHurts = self.stats.staleHurts + 1
    return { accepted = false, damage = 0, reason = "stale_hurt", ageMs = ageTicks * Adjudicate.SIM_DT * 1000 }
  end

  local explicitBaseDmg = tonumber(opts.baseDamage)
  local baseDmg = explicitBaseDmg
  local tomb = nil
  if normProjKey ~= nil then
    tomb = self.projTrapTombstones[normProjKey]
    if tomb and tomb.roomInst ~= nil and tomb.roomInst ~= self.roomInst then
      -- Stale tombstone from a prior room instance: treat as absent.
      self.projTrapTombstones[normProjKey] = nil
      tomb = nil
    end
    if not tomb then
      self.stats.hurtsRejected = self.stats.hurtsRejected + 1
      return { accepted = false, damage = 0, reason = "unknown_proj" }
    end
    -- Validate hit tick falls in projectile/trap lifetime [spawnTick, expireTick]
    if vTick < tomb.spawnTick then
      self.stats.hurtsRejected = self.stats.hurtsRejected + 1
      return { accepted = false, damage = 0, reason = "proj_not_spawned" }
    end
    if tomb.expireTick ~= nil and vTick > tomb.expireTick then
      self.stats.hurtsRejected = self.stats.hurtsRejected + 1
      return { accepted = false, damage = 0, reason = "hit_after_proj_expiry" }
    end
    -- Non-piercing projectile race: first legal E_HURT consumes & destroys it (§3.3)
    if tomb.nonPiercing and next(tomb.consumedBySeats) ~= nil then
      self.stats.hurtsRejected = self.stats.hurtsRejected + 1
      self.stats.projConsumedRejects = self.stats.projConsumedRejects + 1
      return { accepted = false, damage = 0, reason = "proj_consumed", consumedBy = tomb.destroyedBySeat }
    end
    if explicitBaseDmg ~= nil and explicitBaseDmg == explicitBaseDmg and explicitBaseDmg >= 0 then
      baseDmg = explicitBaseDmg
    elseif type(tomb.damage) == "number" and tomb.damage == tomb.damage and tomb.damage >= 0 then
      baseDmg = tomb.damage
    else
      local resolved = self:resolveEnemyAttackDamage(msg.sourceKey, tomb.weaponName or msg.weaponName, tomb.wireKey or normProjKey)
      baseDmg = (type(resolved) == "number" and resolved == resolved and resolved >= 0) and resolved or 10
    end
  else
    -- Non-projectile enemy melee / AOE: verify source existed within W_exist (500 ms)
    local hist = self:queryEnemyHistory(msg.sourceKey, vTick, now, Adjudicate.W_EXIST_TICKS)
    if not hist.found or not hist.entry or not hist.entry.alive then
      self.stats.hurtsRejected = self.stats.hurtsRejected + 1
      return { accepted = false, damage = 0, reason = "source_not_alive" }
    end
    local knownSeq = self.enemyActionSeqs[msg.sourceKey]
    if knownSeq ~= nil and (msg.sourceActionSeq or 0) > knownSeq then
      self.stats.hurtsRejected = self.stats.hurtsRejected + 1
      return { accepted = false, damage = 0, reason = "unknown_source_action_seq" }
    end
    if explicitBaseDmg ~= nil and explicitBaseDmg == explicitBaseDmg and explicitBaseDmg >= 0 then
      baseDmg = explicitBaseDmg
    else
      local resolved = self:resolveEnemyAttackDamage(msg.sourceKey, msg.weaponName, nil, hist.entry.currentWeapon)
      baseDmg = (type(resolved) == "number" and resolved == resolved and resolved >= 0) and resolved or 10
    end
  end

  -- 4. Invulnerability / downed check
  if st.downed or not st.alive or isHeroInvulnerable(st, now) then
    self.stats.hurtsRejected = self.stats.hurtsRejected + 1
    return { accepted = false, damage = 0, reason = st.downed and "seat_downed" or "hero_invulnerable" }
  end

  -- 5. Commit dedup tuple (in both live table & handover copy), consume non-piercing proj, apply damage
  local expTick = vTick + Adjudicate.W_EXIST_TICKS
  st.consumedHurtKeys[dedupKey] = expTick
  if st.authPredictor and st.authPredictor.consumedHurtKeys then
    st.authPredictor.consumedHurtKeys[dedupKey] = expTick
  end
  local frontierKey = ("%s:%d:%s"):format(tostring(msg.sourceKey), floor(msg.sourceActionSeq or 0), tostring(normProjKey or "melee"))
  local prevSub = st.subHitFrontiers[frontierKey] or -1
  if (msg.subHitIdx or 0) >= prevSub then
    st.subHitFrontiers[frontierKey] = (msg.subHitIdx or 0) + 1
  end

  local projDestroyed = false
  if tomb then
    tomb.consumedBySeats[st.seat] = true
    if tomb.nonPiercing then
      tomb.destroyed = true
      tomb.destroyedBySeat = st.seat
      tomb.destroyedAtTick = now
      projDestroyed = true
      if type(self.onDestroyProjectile) == "function" then
        self.onDestroyProjectile(tomb.nativeObjectId or tomb.projKey, st.seat, now)
      end
    end
  end

  -- Apply Leaf-2 combat config multipliers (DamageTakenMultiplier + EasyMode resistance)
  local finalDmg = baseDmg * (opts.damageTakenMultiplier ~= nil and opts.damageTakenMultiplier or self.damageTakenMultiplier)
  if self.easyMode then
    local resistance = min(self.easyModeResistanceCap, 0.20 + 0.02 * (self.easyModeLevel or 0))
    finalDmg = finalDmg * (1.0 - resistance)
  end
  finalDmg = max(0, finalDmg)

  self:withAuthorityDamage(st.seat, function()
    if type(self.onApplyHeroDamage) == "function" then
      self.onApplyHeroDamage(st.seat, finalDmg, msg, st, now)
    else
      st.health = max(0, st.health - finalDmg)
      if st.health <= 0 then
        st.alive = false
        st.downed = true
      end
    end
  end)

  self.stats.hurtsAccepted = self.stats.hurtsAccepted + 1
  return {
    accepted = true,
    seat = st.seat,
    damage = finalDmg,
    producer = producer,
    dedupKey = dedupKey,
    projDestroyed = projDestroyed,
    health = st.health,
    alive = st.alive,
  }
end

-- Embedded headless predictor P_p^auth (§1.2, §2.1, §3.3, §7.3):
-- Autonomously computes collision & submits producer="auth" E_HURT for seats under
-- noClient / suspect (>250ms silence) / sustained high latency (Delta > 500ms).
function Adjudicate:stepAuthPredictor(nowTick, threats)
  local now = floor(tonumber(nowTick) or self.simTick)
  if now > self.simTick then self.simTick = now end
  local results = {}

  -- Deterministic seat order
  local seatIds = {}
  for seat in pairs(self.seats) do seatIds[#seatIds + 1] = seat end
  table.sort(seatIds)

  for i = 1, #seatIds do
    local seat = seatIds[i]
    local st = self.seats[seat]
    self:evaluateHandover(seat, now)
    if st.authPredictorTakeover and st.alive and not st.downed then
      for j = 1, #(threats or {}) do
        local th = threats[j]
        if th.reachable ~= false then
          local d = dist2D(st.pose.x, st.pose.y, th.x or st.pose.x, th.y or st.pose.y)
          local hitRadius = (th.radius or 60.0) + (st.radius or 32.0)
          if d <= hitRadius then
            self.nextAuthHurtId = self.nextAuthHurtId + 1
            local env = {
              seat = seat,
              seatGen = st.seatGen,
              roomInst = self.roomInst,
              tpEpoch = st.tpEpoch,
              viewTick = now,
              clientTime = now * Adjudicate.SIM_DT,
            }
            local hurtMsg = {
              t = "E_HURT",
              env = env,
              hurtId = self.nextAuthHurtId,
              producer = "auth",
              sourceKey = th.sourceKey,
              sourceActionSeq = th.sourceActionSeq or self:getEnemyActionSeq(th.sourceKey),
              projKey = th.projKey,
              subHitIdx = th.subHitIdx or 0,
              weaponName = th.weaponName or "EnemyMelee",
              heroPos = { x = st.pose.x, y = st.pose.y },
            }
            local res = self:handleHurt(hurtMsg, now, { baseDamage = th.damage })
            if res.accepted then
              self.stats.authPredictorHurts = self.stats.authPredictorHurts + 1
            end
            results[#results + 1] = res
          end
        end
      end
    end
  end
  return results
end

-- ==================== Interact, Shop & Hub Claim Handlers ====================

function Adjudicate:handleInteract(msg)
  local okEnv, stOrErr = self:validateEnvelope(msg.env, { rejectOlderTpEpoch = true })
  if not okEnv then return { accepted = false, reason = stOrErr } end
  local dkey = ("%d:%d:%d:%d"):format(msg.env.seat, stOrErr.seatGen, self.roomInst, msg.opId or 0)
  if self.interactDedup[dkey] then
    return { accepted = false, reason = "duplicate_interact" }
  end
  self.interactDedup[dkey] = true
  return {
    accepted = true,
    seat = stOrErr.seat,
    targetObjectId = msg.targetObjectId,
    interactKind = msg.interactKind,
    itemName = msg.itemName,
    amount = msg.amount,
    multiMode = msg.multiMode,
  }
end

function Adjudicate:handleInteractResult(msg)
  local okEnv, stOrErr = self:validateEnvelope(msg.env, { rejectOlderTpEpoch = false })
  if not okEnv then return { accepted = false, reason = stOrErr } end
  return {
    accepted = true,
    seat = stOrErr.seat,
    sessionId = msg.sessionId,
    windowSeq = msg.windowSeq,
    targetObjectId = msg.targetObjectId,
    kind = msg.kind,
    outcome = msg.outcome,
    inputTick = msg.inputTick,
    harvestCount = msg.harvestCount or 0,
  }
end

local function opDedupKey(seat, seatGen, roomInst, token)
  return ("%d:%d:%d:%d"):format(
    floor(tonumber(seat) or 0),
    floor(tonumber(seatGen) or 0),
    floor(tonumber(roomInst) or 0),
    floor(tonumber(token) or 0)
  )
end

function Adjudicate:handleHubClaim(msg)
  local okEnv, stOrErr = self:validateEnvelope(msg.env, { rejectOlderTpEpoch = false })
  if not okEnv then return { accepted = false, reason = stOrErr } end
  local dkey = opDedupKey(msg.env.seat, stOrErr.seatGen, self.roomInst, msg.opToken or 0)
  if self.hubClaimDedup[dkey] then
    return { accepted = false, reason = "duplicate_hub_claim" }
  end
  self.hubClaimDedup[dkey] = true
  return { accepted = true, seat = stOrErr.seat, opToken = msg.opToken, payload = deepCopy(msg.payload) }
end

function Adjudicate:rollbackHubClaim(seat, seatGen, roomInst, opToken)
  self.hubClaimDedup[opDedupKey(seat, seatGen, roomInst or self.roomInst, opToken or 0)] = nil
  return true
end

function Adjudicate:handleBoonChoose(msg)
  local okEnv, stOrErr = self:validateEnvelope(msg.env, { rejectOlderTpEpoch = false })
  if not okEnv then return { accepted = false, reason = stOrErr } end
  local token = msg.opToken or 0
  local dkey = opDedupKey(msg.env.seat, stOrErr.seatGen, self.roomInst, token)
  if self.boonChooseDedup[dkey] then
    return { accepted = false, reason = "duplicate_boon_choose" }
  end
  self.boonChooseDedup[dkey] = true
  return {
    accepted = true,
    seat = stOrErr.seat,
    opToken = token,
    choiceIdx = msg.choiceIdx,
    reroll = msg.reroll == true,
  }
end

function Adjudicate:rollbackBoonChoose(seat, seatGen, roomInst, opToken)
  self.boonChooseDedup[opDedupKey(seat, seatGen, roomInst or self.roomInst, opToken or 0)] = nil
  return true
end

-- ==================== Unified D137 Boundary Dispatch ====================

local HANDLERS = {
  E_POSE = Adjudicate.handlePose,
  E_ATK_CHARGE_START = Adjudicate.handleAtkChargeStart,
  E_ATK_CHARGE_STAGE = Adjudicate.handleAtkChargeStage,
  E_ATK_FIRE = Adjudicate.handleAtkFire,
  E_ATK_CHARGE_CANCEL = Adjudicate.handleAtkChargeCancel,
  E_ATK_RELEASE = Adjudicate.handleAtkRelease,
  E_ATK_EARLY_WINDOW = Adjudicate.handleAtkEarlyWindow,
  E_ATK_LOCOMOTION_END = Adjudicate.handleAtkLocomotionEnd,
  E_HOLD = Adjudicate.handleHold,
  E_AIM_TARGET = Adjudicate.handleAimTarget,
  E_HIT = Adjudicate.handleHit,
  E_HURT = Adjudicate.handleHurt,
  E_INTERACT = Adjudicate.handleInteract,
  E_INTERACT_RESULT = Adjudicate.handleInteractResult,
  E_HUB_CLAIM = Adjudicate.handleHubClaim,
  E_BOON_CHOOSE = Adjudicate.handleBoonChoose,
}

function Adjudicate:dispatch(msgOrSeat, nowTickOrMsg, optsOrNowTick, maybeOpts)
  local seatFilter, msg, nowTick, opts
  if type(msgOrSeat) == "number" and type(nowTickOrMsg) == "table" then
    seatFilter, msg, nowTick, opts = msgOrSeat, nowTickOrMsg, optsOrNowTick, maybeOpts
  else
    msg, nowTick, opts = msgOrSeat, nowTickOrMsg, optsOrNowTick
  end
  if type(msg) ~= "table" or type(msg.t) ~= "string" then
    return { accepted = false, reason = "invalid_message" }
  end
  if seatFilter ~= nil and (type(msg.env) ~= "table" or msg.env.seat ~= seatFilter) then
    return { accepted = false, reason = "wrong_seat" }
  end
  local fn = HANDLERS[msg.t]
  if not fn then
    return { accepted = false, reason = "unhandled_type:" .. tostring(msg.t) }
  end
  return fn(self, msg, nowTick, opts)
end

-- ==================== Hot Restore vs Cold Restore (§1.1, §5.2 XH-05) ====================

-- Hot snapshot: preserves full XH-05 (enemyHistoryRing, enemyActionSeqs, projTrapTombstones,
-- activeFireInstances including effectiveBaseDamage & consumedHitKeys) + seats + consumedHurtKeys.
function Adjudicate:snapshotHot()
  return deepCopy({
    roomInst = self.roomInst,
    simTick = self.simTick,
    enemyHistoryRing = self.enemyHistoryRing,
    enemyHistoryByTick = self.enemyHistoryByTick,
    enemyHistoryWriteIdx = self.enemyHistoryWriteIdx,
    enemyActionSeqs = self.enemyActionSeqs,
    projTrapTombstones = self.projTrapTombstones,
    activeFireInstances = self.activeFireInstances,
    seats = self.seats,
    nextForceId = self.nextForceId,
    nextAuthHurtId = self.nextAuthHurtId,
    interactDedup = self.interactDedup,
    hubClaimDedup = self.hubClaimDedup,
    boonChooseDedup = self.boonChooseDedup,
  })
end

function Adjudicate:restoreHot(snap)
  assert(type(snap) == "table", "restoreHot requires snapshot table")
  local s = deepCopy(snap)
  self.roomInst = s.roomInst
  self.simTick = s.simTick
  self.enemyHistoryRing = s.enemyHistoryRing or {}
  self.enemyHistoryByTick = s.enemyHistoryByTick or {}
  self.enemyHistoryWriteIdx = s.enemyHistoryWriteIdx or 0
  self.enemyActionSeqs = s.enemyActionSeqs or {}
  self.projTrapTombstones = s.projTrapTombstones or {}
  self.activeFireInstances = s.activeFireInstances or {}
  self.seats = s.seats or {}
  self.nextForceId = s.nextForceId or 0
  self.nextAuthHurtId = s.nextAuthHurtId or 0
  self.interactDedup = s.interactDedup or {}
  self.hubClaimDedup = s.hubClaimDedup or {}
  self.boonChooseDedup = s.boonChooseDedup or {}
  return true
end

-- Cold restore (authority process restart at global quiescent checkpoint):
-- Enters a legal new epoch by incrementing roomInst & every seat's seatGen + tpEpoch,
-- discarding all stale-epoch in-flight activeFireInstances, tombstones, history ring & hurt dedup sets.
function Adjudicate:restoreCold(newRoomInst)
  self.roomInst = (type(newRoomInst) == "number" and newRoomInst > self.roomInst)
    and floor(newRoomInst) or (self.roomInst + 1)
  self.enemyHistoryRing = {}
  self.enemyHistoryByTick = {}
  self.enemyHistoryWriteIdx = 0
  self.enemyActionSeqs = {}
  self.projTrapTombstones = {}
  self.activeFireInstances = {}
  self.interactDedup = {}
  self.hubClaimDedup = {}
  self.boonChooseDedup = {}
  for _, st in pairs(self.seats) do
    st.seatGen = (st.seatGen or 1) + 1
    st.tpEpoch = (st.tpEpoch or 0) + 1
    st.consumedHurtKeys = {}
    st.subHitFrontiers = {}
    st.activeForces = {}
    st.weaponCharge = {}
    st.earlyWindows = {}
    st.lastPoseSentAt = nil
    if st.authPredictor then
      st.authPredictor.consumedHurtKeys = {}
      st.authPredictor.subHitFrontiers = {}
    end
  end
  return {
    roomInst = self.roomInst,
    seatGenMap = (function()
      local m = {}
      for seat, st in pairs(self.seats) do m[seat] = st.seatGen end
      return m
    end)(),
  }
end

return Adjudicate
