-- src/sim/sjson_loader.lua
-- D137 Layer-2 Offline Validation Harness: Lightweight pure-Lua SJSON parser
-- and static data loader for retail Content/Game/**/*.sjson with fixture injection.
-- Zero external dependencies; compatible with Lua 5.2 / 5.3 / 5.4 / LuaJIT / texlua.

local SjsonLoader = {}
SjsonLoader.__index = SjsonLoader

local DEFAULT_FPS = 60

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

-- Canonical minimal D137 static constants used when retail Content/Game is absent
-- or when callers rely on deterministic offline defaults without Steam assets.
SjsonLoader.BUILTIN_FIXTURES = {
  units = {
    ["1_BasePlayerUnit"] = {
      Name = "1_BasePlayerUnit",
      PlayerControlled = true,
      Thing = {
        StopsProjectiles = true,
        StopsUnits = true,
      },
    },
    ["_PlayerUnit"] = {
      Name = "_PlayerUnit",
      InheritFrom = "1_BasePlayerUnit",
      Speed = 540.0,
      RotationSpeed = 216000.0,
      Thing = {
        Grip = 1000.0,
        StopsProjectiles = true,
        StopsUnits = true,
        Tallness = 200.0,
        Scale = 0.7,
      },
    },
  },
  weapons = {
    ["WeaponBlink"] = {
      Name = "WeaponBlink",
      Type = "BLINK",
      Control = "Rush",
      Projectile = "ProjectileBlink",
      Projectiles = { "ProjectileBlink" },
      BlinkDuration = 0.20,
      WeaponRange = 320,
      BlinkMaxRange = 450,
      ClipSize = 1,
      ClipRegenInterval = 0.74,
      Cooldown = 0.05,
      ChargeTimeFrames = 3,
      Effects = {
        {
          Name = "RushWeaponInvulnerable",
          Type = "INVULNERABLE",
          DurationFrames = 16,
          Modifier = 1.0,
          NoUnitCollision = true,
          Active = true,
          CanAffectInvulnerable = true,
          Cancelable = true,
        },
        {
          Name = "RushWeaponImmuneToForce",
          ImmuneToForce = true,
          DurationFrames = 16,
          Active = true,
          CanAffectInvulnerable = true,
          Cancelable = true,
        },
      },
    },
    ["WeaponCastBlink"] = {
      Name = "WeaponCastBlink",
      Projectile = "ProjectileCastBlink",
      Projectiles = { "ProjectileCastBlink" },
    },
    -- Staff family (retail PlayerWeapons.sjson:742-1375)
    ["WeaponStaffSwing"] = {
      Name = "WeaponStaffSwing",
      Projectile = "ProjectileStaffSwing1",
      Projectiles = {
        "ProjectileStaffSwing1", "ProjectileStaffSwing2", "ProjectileStaffSwing3",
        "ProjectileStaffSwing5", "ProjectileSwing5", "ProjectileStaffDash",
        "ProjectileStaffDashHuge", "ProjectileStaffSingle", "ProjectileStaffWall",
        "ProjectileStaffSwing",
      },
      Cooldown = 0.18,
    },
    ["WeaponStaffSwing2"] = {
      Name = "WeaponStaffSwing2",
      Projectile = "ProjectileStaffSwing2",
      Projectiles = { "ProjectileStaffSwing2" },
    },
    ["WeaponStaffSwing3"] = {
      Name = "WeaponStaffSwing3",
      Projectile = "ProjectileStaffSwing3",
      Projectiles = { "ProjectileStaffSwing3" },
    },
    ["WeaponStaffSwing5"] = {
      Name = "WeaponStaffSwing5",
      Projectile = "ProjectileSwing5",
      Projectiles = { "ProjectileSwing5", "ProjectileStaffSwing5" },
    },
    ["WeaponStaffDash"] = {
      Name = "WeaponStaffDash",
      Projectile = "ProjectileStaffDash",
      Projectiles = { "ProjectileStaffDash", "ProjectileStaffDashHuge" },
    },
    ["WeaponStaffBolt"] = {
      Name = "WeaponStaffBolt",
      Projectile = "ProjectileStaffBolt",
      Projectiles = { "ProjectileStaffBolt", "ProjectileStaffBoltCharged" },
    },
    ["WeaponStaffBoltCharged"] = {
      Name = "WeaponStaffBoltCharged",
      Projectile = "ProjectileStaffBoltCharged",
      Projectiles = { "ProjectileStaffBoltCharged" },
    },
    ["WeaponStaffBall"] = {
      Name = "WeaponStaffBall",
      Projectile = "ProjectileStaffBall",
      Projectiles = {
        "ProjectileStaffBall", "ProjectileStaffBallCharged",
        "ProjectileStaffBolt", "ProjectileStaffBoltCharged",
      },
      Cooldown = 0.25,
    },
    -- Dagger family (retail PlayerWeapons.sjson:1866-2353)
    ["WeaponDagger"] = {
      Name = "WeaponDagger",
      Projectile = "ProjectileDaggerSliceLeft",
      Projectiles = {
        "ProjectileDaggerSliceLeft", "ProjectileDaggerSliceRight",
        "ProjectileDaggerSliceDouble", "ProjectileDaggerDash", "ProjectileDaggerBackstab",
        "ProjectileDaggerBlink", "ProjectileDagger",
      },
      Cooldown = 0.14,
    },
    ["WeaponDagger2"] = {
      Name = "WeaponDagger2",
      Projectile = "ProjectileDaggerSliceRight",
      Projectiles = { "ProjectileDaggerSliceRight", "ProjectileDagger" },
    },
    ["WeaponDaggerMultiStab"] = {
      Name = "WeaponDaggerMultiStab",
      Projectile = "ProjectileDagger",
      Projectiles = { "ProjectileDagger" },
    },
    ["WeaponDaggerDouble"] = {
      Name = "WeaponDaggerDouble",
      Projectile = "ProjectileDaggerSliceDouble",
      Projectiles = { "ProjectileDaggerSliceDouble" },
    },
    ["WeaponDaggerDash"] = {
      Name = "WeaponDaggerDash",
      Projectile = "ProjectileDaggerDash",
      Projectiles = { "ProjectileDaggerDash" },
    },
    ["WeaponDagger5"] = {
      Name = "WeaponDagger5",
      Projectile = "ProjectileDaggerBackstab",
      Projectiles = { "ProjectileDaggerBackstab" },
    },
    ["WeaponDaggerBlink"] = {
      Name = "WeaponDaggerBlink",
      Projectile = "ProjectileDaggerBlink",
      Projectiles = { "ProjectileDaggerBlink" },
    },
    ["WeaponDaggerThrow"] = {
      Name = "WeaponDaggerThrow",
      Projectile = "ProjectileDaggerThrow",
      Projectiles = { "ProjectileDaggerThrow" },
      Cooldown = 0.25,
    },
    -- Axe family (retail PlayerWeapons.sjson:2404-3355)
    ["WeaponAxe"] = {
      Name = "WeaponAxe",
      Projectile = "ProjectileAxe3",
      Projectiles = {
        "ProjectileAxe3", "ProjectileAxe", "ProjectileAxe2", "ProjectileAxeOverhead",
        "ProjectileAxeDash", "ProjectileAxeNergalFast",
      },
      Cooldown = 0.30,
    },
    ["WeaponAxe2"] = {
      Name = "WeaponAxe2",
      Projectile = "ProjectileAxe2",
      Projectiles = { "ProjectileAxe2" },
    },
    ["WeaponAxe3"] = {
      Name = "WeaponAxe3",
      Projectile = "ProjectileAxeOverhead",
      Projectiles = { "ProjectileAxeOverhead", "ProjectileAxe3" },
    },
    ["WeaponAxe4"] = {
      Name = "WeaponAxe4",
      Projectile = "ProjectileAxeNergalFast",
      Projectiles = { "ProjectileAxeNergalFast" },
    },
    ["WeaponAxe5"] = {
      Name = "WeaponAxe5",
      Projectile = "ProjectileAxeNergalFast",
      Projectiles = { "ProjectileAxeNergalFast" },
    },
    ["WeaponAxeDash"] = {
      Name = "WeaponAxeDash",
      Projectile = "ProjectileAxeDash",
      Projectiles = { "ProjectileAxeDash" },
    },
    ["WeaponAxeSpin"] = {
      Name = "WeaponAxeSpin",
      Projectile = "ProjectileAxeSpin",
      Projectiles = { "ProjectileAxeSpin" },
    },
    ["WeaponAxeBlock2"] = {
      Name = "WeaponAxeBlock2",
      Projectile = "ProjectileAxeSpecial",
      Projectiles = { "ProjectileAxeSpecial", "ProjectileAxeBlock2" },
    },
    ["WeaponAxeSpecial"] = {
      Name = "WeaponAxeSpecial",
      Projectile = "ProjectileAxeSpecial",
      Projectiles = { "ProjectileAxeSpecial", "ProjectileAxeBlock2" },
    },
    ["WeaponAxeSpecialSwing"] = {
      Name = "WeaponAxeSpecialSwing",
      Projectile = "ProjectileAxeBlock2",
      Projectiles = { "ProjectileAxeBlock2", "ProjectileAxeSpecial" },
    },
    -- Torch family (retail PlayerWeapons.sjson:3365-3495)
    ["WeaponTorch"] = {
      Name = "WeaponTorch",
      Projectile = "ProjectileTorchBall",
      Projectiles = {
        "ProjectileTorchBall", "ProjectileTorchGhost", "ProjectileTorchGhostLarge",
        "ProjectileTorchWave", "ProjectileTorchRepeatStrike", "ProjectileTorchSpiral",
      },
      Cooldown = 0.20,
    },
    ["WeaponTorchSpecial"] = {
      Name = "WeaponTorchSpecial",
      Projectile = "ProjectileTorchOrbit",
      Projectiles = {
        "ProjectileTorchOrbit", "ProjectileTorchOrbitEx", "ProjectileTorchSpiral",
      },
      Cooldown = 0.25,
    },
    -- Lob / Skull family (retail PlayerWeapons.sjson:3501-3738)
    ["WeaponLob"] = {
      Name = "WeaponLob",
      Projectile = "ProjectileLob",
      Projectiles = {
        "ProjectileLob", "ProjectileLobCharged", "ProjectileLobOverheat",
        "ProjectileLobPulse", "ProjectileLobChargedPulse",
      },
      ClipSize = 4,
    },
    ["WeaponLobSpecial"] = {
      Name = "WeaponLobSpecial",
      Projectile = "ProjectileThrowBlink",
      Projectiles = {
        "ProjectileThrowBlink", "ProjectileThrowCharged", "ProjectileThrowChargedSmall",
        "ProjectileLobSpecial",
      },
    },
    ["WeaponLobGun"] = {
      Name = "WeaponLobGun",
      Projectile = "ProjectileThrowChargedSmall",
      Projectiles = { "ProjectileThrowChargedSmall" },
    },
    ["WeaponLobPulse"] = {
      Name = "WeaponLobPulse",
      Projectile = "ProjectileLobPulse",
      Projectiles = { "ProjectileLobPulse" },
    },
    ["WeaponLobChargedPulse"] = {
      Name = "WeaponLobChargedPulse",
      Projectile = "ProjectileLobChargedPulse",
      Projectiles = { "ProjectileLobChargedPulse" },
    },
    -- Suit / Black Coat family (retail PlayerWeapons.sjson:1384-1855)
    ["WeaponSuit"] = {
      Name = "WeaponSuit",
      Projectile = "ProjectileSuit",
      Projectiles = {
        "ProjectileSuit", "ProjectileSuit2", "ProjectileSuit3", "ProjectileSuitDouble",
        "ProjectileSuitDash", "ProjectileSuitCharged", "ProjectileSuitCharged_Stage2",
        "ProjectileSuitSplit", "ProjectileSuitSplit2", "ProjectileSuitSplit3",
        "ProjectileSuitChargedSplit",
      },
      Cooldown = 0.18,
    },
    ["WeaponSuit2"] = {
      Name = "WeaponSuit2",
      Projectile = "ProjectileSuit2",
      Projectiles = { "ProjectileSuit2", "ProjectileSuitSplit2" },
    },
    ["WeaponSuit3"] = {
      Name = "WeaponSuit3",
      Projectile = "ProjectileSuit3",
      Projectiles = { "ProjectileSuit3", "ProjectileSuitSplit3" },
    },
    ["WeaponSuitDouble"] = {
      Name = "WeaponSuitDouble",
      Projectile = "ProjectileSuitDouble",
      Projectiles = { "ProjectileSuitDouble" },
    },
    ["WeaponSuitDash"] = {
      Name = "WeaponSuitDash",
      Projectile = "ProjectileSuitDash",
      Projectiles = { "ProjectileSuitDash" },
    },
    ["WeaponSuitCharged"] = {
      Name = "WeaponSuitCharged",
      Projectile = "ProjectileSuitCharged",
      Projectiles = { "ProjectileSuitCharged", "ProjectileSuitCharged_Stage2", "ProjectileSuitChargedSplit" },
    },
    ["WeaponSuitRanged"] = {
      Name = "WeaponSuitRanged",
      Projectile = "ProjectileSuitRangedUnguided",
      Projectiles = {
        "ProjectileSuitRangedUnguided", "ProjectileSuitRangedGuided",
        "ProjectileSuitRangedCharged", "ProjectileSuitRangedChargedUnguided",
        "ProjectileSuitRanged",
      },
      Cooldown = 0.25,
    },
    -- Cast family (retail PlayerWeapons.sjson:347-587)
    ["WeaponCast"] = {
      Name = "WeaponCast",
      Projectile = "ProjectileCast",
      Projectiles = { "ProjectileCast" },
    },
    ["WeaponCastLob"] = {
      Name = "WeaponCastLob",
      Projectile = "ProjectileCastLob",
      Projectiles = { "ProjectileCastLob" },
    },
    ["WeaponCastProjectile"] = {
      Name = "WeaponCastProjectile",
      Projectile = "ProjectileCastFireball",
      Projectiles = { "ProjectileCastFireball" },
    },
    ["WeaponCastProjectileHades"] = {
      Name = "WeaponCastProjectileHades",
      Projectile = "ProjectileCastHades",
      Projectiles = { "ProjectileCastHades" },
    },
    ["WeaponAnywhereCast"] = {
      Name = "WeaponAnywhereCast",
      Projectile = "ZeusCastAnywhereBlast",
      Projectiles = { "ZeusCastAnywhereBlast" },
    },
  },
  -- Mechanically synchronized against retail Content/Game/Projectiles/PlayerProjectiles.sjson
  -- (resolving InheritFrom chains) for 100% Damage/Speed/Range/Fuse/StartDelay parity (D137 W8-A).
  projectiles = {
    ["ProjectileAxe"] = { Name = "ProjectileAxe", Damage = 50, Speed = 0, Range = 0, Fuse = 0.26, StartDelay = 0.02 },
    ["ProjectileAxe2"] = { Name = "ProjectileAxe2", Type = "ARC", Damage = 90, Speed = 2000, Range = 0, StartDelay = 0.03 },
    ["ProjectileAxe3"] = { Name = "ProjectileAxe3", Type = "ARC", Damage = 70, Speed = 2400, Range = 0, StartDelay = 0.02 },
    ["ProjectileAxeBlock2"] = { Name = "ProjectileAxeBlock2", Type = "INSTANT", Damage = 140, Range = 1.0, Fuse = 0.01, StartDelay = 0.06 },
    ["ProjectileAxeDash"] = { Name = "ProjectileAxeDash", Damage = 40, Speed = 0, Range = 0, Fuse = 0.26, StartDelay = 0.02 },
    ["ProjectileAxeNergalFast"] = { Name = "ProjectileAxeNergalFast", Type = "STRAIGHT", Damage = 90, Range = 1.0, Fuse = 0.11 },
    ["ProjectileAxeOverhead"] = { Name = "ProjectileAxeOverhead", Type = "STRAIGHT", Damage = 180, Range = 1.0, Fuse = 0.16 },
    ["ProjectileAxeSpecial"] = { Name = "ProjectileAxeSpecial", Damage = 20, Speed = 0, Range = 0, Fuse = 0.15, StartDelay = 0.12 },
    ["ProjectileAxeSpin"] = { Name = "ProjectileAxeSpin", Type = "STRAIGHT", Damage = 50, Range = 1.0, Fuse = 0 },
    ["ProjectileBlink"] = { Name = "ProjectileBlink", Type = "STRAIGHT", Damage = 0, Range = 250, Fuse = 0.0 },
    ["ProjectileCast"] = { Name = "ProjectileCast", Type = "INSTANT", Damage = 0, Range = 0.0, Fuse = 3 },
    ["ProjectileCastBlink"] = { Name = "ProjectileCastBlink", Type = "STRAIGHT", Damage = 0, Range = 250, Fuse = 0.0 },
    ["ProjectileCastFireball"] = { Name = "ProjectileCastFireball", Type = "STRAIGHT", Damage = 50, Speed = 1200, Range = 1100, Fuse = -1 },
    ["ProjectileCastHades"] = { Name = "ProjectileCastHades", Type = "HOMING", Damage = 50, Speed = 1250.0, Range = 2000.0, StartDelay = 0.1 },
    ["ProjectileCastLob"] = { Name = "ProjectileCastLob", Type = "LOB", Damage = 50, Speed = 1200, Range = 600 },
    ["ProjectileDagger"] = { Name = "ProjectileDagger", Type = "STRAIGHT", Damage = 15, Speed = 0, Range = 0, Fuse = 0.1, StartDelay = 0.02 },
    ["ProjectileDaggerBackstab"] = { Name = "ProjectileDaggerBackstab", Type = "STRAIGHT", Damage = 100, Speed = 0, Range = 0, Fuse = 0.1, StartDelay = 0.21 },
    ["ProjectileDaggerBlink"] = { Name = "ProjectileDaggerBlink", Damage = 0, Range = 1000, Fuse = 0.01 },
    ["ProjectileDaggerDash"] = { Name = "ProjectileDaggerDash", Type = "ARC", Damage = 45, Speed = 1800, Range = 0 },
    ["ProjectileDaggerSliceDouble"] = { Name = "ProjectileDaggerSliceDouble", Type = "STRAIGHT", Damage = 90, Range = 1.0, Fuse = 0.05, StartDelay = 0.06 },
    ["ProjectileDaggerSliceLeft"] = { Name = "ProjectileDaggerSliceLeft", Type = "ARC", Damage = 20, Speed = 1600, Range = 0 },
    ["ProjectileDaggerSliceRight"] = { Name = "ProjectileDaggerSliceRight", Type = "ARC", Damage = 20, Speed = 1600, Range = 0 },
    ["ProjectileDaggerThrow"] = { Name = "ProjectileDaggerThrow", Type = "HOMING", Damage = 25, Speed = 3000, Range = 830, Fuse = 1, StartDelay = 0.04 },
    ["ProjectileLob"] = { Name = "ProjectileLob", Type = "HOMING", Damage = 40, Speed = 400, Range = 790 },
    ["ProjectileLobCharged"] = { Name = "ProjectileLobCharged", Type = "LOB", Damage = 150, Speed = 1000, Range = 630 },
    ["ProjectileLobChargedPulse"] = { Name = "ProjectileLobChargedPulse", Type = "INSTANT", Damage = 150, Speed = 1000, Range = 630 },
    ["ProjectileLobOverheat"] = { Name = "ProjectileLobOverheat", Type = "STRAIGHT", Damage = 200, Speed = 2500, Fuse = 0.25 },
    ["ProjectileLobPulse"] = { Name = "ProjectileLobPulse", Type = "STRAIGHT", Damage = 20, Range = 50, Fuse = 0.01 },
    ["ProjectileStaffBall"] = { Name = "ProjectileStaffBall", Type = "HOMING", Damage = 40, Speed = 5000.0, Range = 880.0, StartDelay = 0.08 },
    ["ProjectileStaffBallCharged"] = { Name = "ProjectileStaffBallCharged", Type = "HOMING", Damage = 80, Speed = 780.0, Range = 880.0, StartDelay = 0.05 },
    ["ProjectileStaffBolt"] = { Name = "ProjectileStaffBolt", Type = "HOMING", Damage = 20, Speed = 0, Range = 880.0 },
    ["ProjectileStaffBoltCharged"] = { Name = "ProjectileStaffBoltCharged", Type = "HOMING", Damage = 30, Speed = 6080.0, Range = 880.0, StartDelay = 0.05 },
    ["ProjectileStaffDash"] = { Name = "ProjectileStaffDash", Type = "STRAIGHT", Damage = 30, Speed = 4800, Range = 640 },
    ["ProjectileStaffDashHuge"] = { Name = "ProjectileStaffDashHuge", Type = "STRAIGHT", Damage = 30, Speed = 4800, Range = 640 },
    ["ProjectileStaffSingle"] = { Name = "ProjectileStaffSingle", Type = "STRAIGHT", Damage = 20, Range = 1.0, Fuse = 0.0 },
    ["ProjectileStaffSwing1"] = { Name = "ProjectileStaffSwing1", Type = "STRAIGHT", Damage = 20, Speed = 4000, Range = 430 },
    ["ProjectileStaffSwing2"] = { Name = "ProjectileStaffSwing2", Type = "STRAIGHT", Damage = 25, Speed = 4000, Range = 430, StartDelay = 0.04 },
    ["ProjectileStaffSwing3"] = { Name = "ProjectileStaffSwing3", Type = "STRAIGHT", Damage = 60, Speed = 4000, Range = 430, StartDelay = 0.03 },
    ["ProjectileStaffSwing5"] = { Name = "ProjectileStaffSwing5", Type = "STRAIGHT", Damage = 100, Speed = 4000, Range = 330, StartDelay = 0.11 },
    ["ProjectileStaffWall"] = { Name = "ProjectileStaffWall", Damage = 25, Range = 1500.0, Fuse = 5 },
    ["ProjectileSuit"] = { Name = "ProjectileSuit", Type = "STRAIGHT", Damage = 40, Fuse = 0.1, StartDelay = 0.03 },
    ["ProjectileSuit2"] = { Name = "ProjectileSuit2", Type = "STRAIGHT", Damage = 40, Fuse = 0.1, StartDelay = 0.05 },
    ["ProjectileSuit3"] = { Name = "ProjectileSuit3", Type = "STRAIGHT", Damage = 80, Fuse = 0.1, StartDelay = 0.04 },
    ["ProjectileSuitCharged"] = { Name = "ProjectileSuitCharged", Type = "STRAIGHT", Damage = 30, Speed = 1500, Fuse = 0.15, StartDelay = 0.3 },
    ["ProjectileSuitChargedSplit"] = { Name = "ProjectileSuitChargedSplit", Type = "STRAIGHT", Damage = 30, Speed = 1500, Fuse = 0.15, StartDelay = 0.3 },
    ["ProjectileSuitCharged_Stage2"] = { Name = "ProjectileSuitCharged_Stage2", Type = "STRAIGHT", Damage = 30, Speed = 1000, Fuse = 0.15, StartDelay = 0.3 },
    ["ProjectileSuitDash"] = { Name = "ProjectileSuitDash", Type = "STRAIGHT", Damage = 15, Fuse = 0.07 },
    ["ProjectileSuitDouble"] = { Name = "ProjectileSuitDouble", Type = "STRAIGHT", Damage = 70, Fuse = 0.1, StartDelay = 0.03 },
    ["ProjectileSuitRangedCharged"] = { Name = "ProjectileSuitRangedCharged", Type = "HOMING", Damage = 40, Speed = 1000, Range = 2600, Fuse = 5 },
    ["ProjectileSuitRangedChargedUnguided"] = { Name = "ProjectileSuitRangedChargedUnguided", Type = "STRAIGHT", Damage = 40, Speed = 600, Range = 200, Fuse = 0.3 },
    ["ProjectileSuitRangedGuided"] = { Name = "ProjectileSuitRangedGuided", Type = "HOMING", Damage = 30, Speed = 800, Range = 635, Fuse = 2.0 },
    ["ProjectileSuitRangedUnguided"] = { Name = "ProjectileSuitRangedUnguided", Type = "Lob", Damage = 30, Speed = 800, Range = 130, Fuse = 0.4 },
    ["ProjectileSuitSplit"] = { Name = "ProjectileSuitSplit", Type = "STRAIGHT", Damage = 40, Fuse = 0.1, StartDelay = 0.03 },
    ["ProjectileSuitSplit2"] = { Name = "ProjectileSuitSplit2", Type = "STRAIGHT", Damage = 40, Fuse = 0.1, StartDelay = 0.05 },
    ["ProjectileSuitSplit3"] = { Name = "ProjectileSuitSplit3", Type = "STRAIGHT", Damage = 80, Fuse = 0.1, StartDelay = 0.04 },
    ["ProjectileSwing5"] = { Name = "ProjectileSwing5", Type = "STRAIGHT", Damage = 160, Speed = 4000, Range = 1080.0 },
    ["ProjectileThrowBlink"] = { Name = "ProjectileThrowBlink", Type = "STRAIGHT", Damage = 45, Range = 250, Fuse = 0.01 },
    ["ProjectileThrowCharged"] = { Name = "ProjectileThrowCharged", Type = "STRAIGHT", Damage = 130, Speed = 1000, Fuse = 0.4 },
    ["ProjectileThrowChargedSmall"] = { Name = "ProjectileThrowChargedSmall", Type = "STRAIGHT", Damage = 20, Speed = 1000, Fuse = 0.4 },
    ["ProjectileTorchBall"] = { Name = "ProjectileTorchBall", Type = "HOMING", Damage = 30, Speed = 1250, Range = 2000 },
    ["ProjectileTorchGhost"] = { Name = "ProjectileTorchGhost", Type = "HOMING", Damage = 30, Speed = 800, Range = 2000 },
    ["ProjectileTorchGhostLarge"] = { Name = "ProjectileTorchGhostLarge", Type = "HOMING", Damage = 75, Speed = 800, Range = 2000 },
    ["ProjectileTorchOrbit"] = { Name = "ProjectileTorchOrbit", Type = "ARC", Damage = 20, Speed = 1200, Range = 260, Fuse = 0.5, StartDelay = 0 },
    ["ProjectileTorchOrbitEx"] = { Name = "ProjectileTorchOrbitEx", Type = "ARC", Damage = 40, Speed = 260, Range = 540, Fuse = 5, StartDelay = 0 },
    ["ProjectileTorchRepeatStrike"] = { Name = "ProjectileTorchRepeatStrike", Type = "INSTANT", Damage = 75, Range = 0.0, Fuse = 0.35 },
    ["ProjectileTorchWave"] = { Name = "ProjectileTorchWave", Type = "STRAIGHT", Damage = 75, Speed = 2000, Fuse = 0.25 },
    ["ZeusCastAnywhereBlast"] = { Name = "ZeusCastAnywhereBlast", Type = "INSTANT", Damage = 60, Range = 0, Fuse = 0.0 },
  },
  animations = {
    ["PillarRegen"] = {
      Name = "PillarRegen",
      NumFrames = 60,
      PlaySpeed = 60,
      Duration = 1.0,
    },
    ["EnemyAttackWindup"] = {
      Name = "EnemyAttackWindup",
      NumFrames = 30,
      PlaySpeed = 60,
      Duration = 0.5,
    },
    ["MelinoeDash"] = {
      Name = "MelinoeDash",
      DurationFrames = 16,
    },
  },
}

-- Pure-Lua SJSON recursive-descent parser.
-- Supports: UTF-8 BOM, // and /* */ comments, quoted and bare keys,
-- '=' and ':' key-value separators, optional commas, nested objects/arrays,
-- numbers, booleans, and null (mapped to nil).
local function parseSjson(text)
  if type(text) ~= "string" then
    return nil, "sjson input must be string"
  end

  -- Strip UTF-8 BOM if present
  local pos = 1
  if text:sub(1, 3) == "\239\187\191" then
    pos = 4
  end
  local len = #text

  local function skipWsAndComments()
    while pos <= len do
      local b = text:byte(pos)
      if b == 32 or b == 9 or b == 10 or b == 13 or b == 44 then
        -- whitespace or comma (optional separator in SJSON)
        pos = pos + 1
      elseif b == 47 then -- '/'
        local nxt = text:byte(pos + 1)
        if nxt == 47 then -- '//'
          local nl = text:find("\n", pos + 2, true)
          if nl then
            pos = nl + 1
          else
            pos = len + 1
          end
        elseif nxt == 42 then -- '/*'
          local closePos = text:find("*/", pos + 2, true)
          if not closePos then
            return false, "unterminated block comment at byte " .. tostring(pos)
          end
          pos = closePos + 2
        else
          break
        end
      else
        break
      end
    end
    return true
  end

  local function parseString()
    -- Assumes text:byte(pos) == 34 ('"')
    pos = pos + 1
    local chunks = {}
    local chunkStart = pos
    while pos <= len do
      local b = text:byte(pos)
      if b == 34 then -- '"'
        if pos > chunkStart then
          chunks[#chunks + 1] = text:sub(chunkStart, pos - 1)
        end
        pos = pos + 1
        return table.concat(chunks)
      elseif b == 92 then -- '\'
        if pos > chunkStart then
          chunks[#chunks + 1] = text:sub(chunkStart, pos - 1)
        end
        pos = pos + 1
        if pos > len then
          return nil, "unterminated escape sequence"
        end
        local esc = text:sub(pos, pos)
        if esc == "\"" then
          chunks[#chunks + 1] = "\""
        elseif esc == "\\" then
          chunks[#chunks + 1] = "\\"
        elseif esc == "/" then
          chunks[#chunks + 1] = "/"
        elseif esc == "n" then
          chunks[#chunks + 1] = "\n"
        elseif esc == "r" then
          chunks[#chunks + 1] = "\r"
        elseif esc == "t" then
          chunks[#chunks + 1] = "\t"
        elseif esc == "b" then
          chunks[#chunks + 1] = "\b"
        elseif esc == "f" then
          chunks[#chunks + 1] = "\f"
        else
          -- Retail Hades II SJSON contains Windows-style relative paths like "Particles\particle_quickflash"
          chunks[#chunks + 1] = "\\" .. esc
        end
        pos = pos + 1
        chunkStart = pos
      else
        pos = pos + 1
      end
    end
    return nil, "unterminated string literal"
  end

  local parseValue

  local function parseBareToken()
    local start = pos
    while pos <= len do
      local b = text:byte(pos)
      if b == 32 or b == 9 or b == 10 or b == 13
        or b == 44 or b == 58 or b == 61
        or b == 123 or b == 125 or b == 91 or b == 93
        or b == 47 then
        break
      end
      pos = pos + 1
    end
    return text:sub(start, pos - 1)
  end

  local function parseObject()
    -- Assumes text:byte(pos) == 123 ('{')
    pos = pos + 1
    local obj = {}
    while true do
      local ok, err = skipWsAndComments()
      if not ok then
        return nil, err
      end
      if pos > len then
        return nil, "unterminated object"
      end
      if text:byte(pos) == 125 then -- '}'
        pos = pos + 1
        return obj
      end

      local key
      if text:byte(pos) == 34 then
        key, err = parseString()
        if not key then
          return nil, err
        end
      else
        key = parseBareToken()
        if key == "" then
          return nil, "expected object key at byte " .. tostring(pos)
        end
      end

      ok, err = skipWsAndComments()
      if not ok then
        return nil, err
      end
      local sep = text:byte(pos)
      if sep ~= 61 and sep ~= 58 then -- '=' or ':'
        return nil, "expected '=' or ':' after key '" .. key .. "' at byte " .. tostring(pos)
      end
      pos = pos + 1

      local val, isNull
      val, err, isNull = parseValue()
      if err then
        return nil, err
      end
      if not isNull then
        obj[key] = val
      end
    end
  end

  local function parseArray()
    -- Assumes text:byte(pos) == 91 ('[')
    pos = pos + 1
    local arr = {}
    local idx = 0
    while true do
      local ok, err = skipWsAndComments()
      if not ok then
        return nil, err
      end
      if pos > len then
        return nil, "unterminated array"
      end
      if text:byte(pos) == 93 then -- ']'
        pos = pos + 1
        return arr
      end
      local val, isNull
      val, err, isNull = parseValue()
      if err then
        return nil, err
      end
      idx = idx + 1
      if not isNull then
        arr[idx] = val
      end
    end
  end

  parseValue = function()
    local ok, err = skipWsAndComments()
    if not ok then
      return nil, err
    end
    if pos > len then
      return nil, "unexpected EOF while parsing value"
    end
    local b = text:byte(pos)
    if b == 123 then -- '{'
      return parseObject()
    elseif b == 91 then -- '['
      return parseArray()
    elseif b == 34 then -- '"'
      return parseString()
    else
      local tok = parseBareToken()
      if tok == "" then
        return nil, "unexpected character '" .. text:sub(pos, pos) .. "' at byte " .. tostring(pos)
      end
      if tok == "true" then
        return true
      elseif tok == "false" then
        return false
      elseif tok == "null" then
        return nil, nil, true
      end
      local num = tonumber(tok)
      if num ~= nil then
        return num
      end
      -- SJSON allows bare unquoted string tokens in rare cases
      return tok
    end
  end

  local ok, err = skipWsAndComments()
  if not ok then
    return nil, err
  end
  if pos > len then
    return {}
  end

  if text:byte(pos) == 123 or text:byte(pos) == 91 then
    return parseValue()
  end

  -- Root-less SJSON object (key = value pairs at top level)
  local root = {}
  while true do
    ok, err = skipWsAndComments()
    if not ok then
      return nil, err
    end
    if pos > len then
      return root
    end
    local key
    if text:byte(pos) == 34 then
      key, err = parseString()
      if not key then
        return nil, err
      end
    else
      key = parseBareToken()
      if key == "" then
        return nil, "expected top-level key at byte " .. tostring(pos)
      end
    end
    ok, err = skipWsAndComments()
    if not ok then
      return nil, err
    end
    local sep = text:byte(pos)
    if sep ~= 61 and sep ~= 58 then
      return nil, "expected '=' or ':' at byte " .. tostring(pos)
    end
    pos = pos + 1
    local val, isNull
    val, err, isNull = parseValue()
    if err then
      return nil, err
    end
    if not isNull then
      root[key] = val
    end
  end
end

SjsonLoader.parse = parseSjson

function SjsonLoader.parseFile(path)
  local fh, openErr = io.open(path, "rb")
  if not fh then
    return nil, openErr or ("cannot open file: " .. tostring(path))
  end
  local text = fh:read("*a")
  fh:close()
  return parseSjson(text)
end

-- Fast targeted block extraction for a named entry `Name = "<targetName>"`
-- inside large SJSON arrays (e.g., 8000-line PlayerProjectiles.sjson),
-- avoiding parsing unrelated entries when only one symbol is queried.
function SjsonLoader.extractNamedEntry(text, targetName)
  if type(text) ~= "string" or type(targetName) ~= "string" then
    return nil, "invalid arguments"
  end
  local needle = 'Name%s*=%s*"' .. targetName:gsub("([%%%^%$%(%)%.%[%]%*%+%-%?])", "%%%1") .. '"'
  local matchStart = text:find(needle)
  if not matchStart then
    return nil, "entry not found: " .. targetName
  end

  -- Walk backwards to the enclosing '{' of this entry
  local openPos
  local depth = 0
  for i = matchStart, 1, -1 do
    local b = text:byte(i)
    if b == 125 then -- '}'
      depth = depth + 1
    elseif b == 123 then -- '{'
      if depth == 0 then
        openPos = i
        break
      end
      depth = depth - 1
    end
  end
  if not openPos then
    return nil, "enclosing '{' not found for: " .. targetName
  end

  -- Walk forwards to matching '}', skipping strings and comments
  local len = #text
  local i = openPos
  depth = 0
  local inString = false
  while i <= len do
    local b = text:byte(i)
    if inString then
      if b == 92 then -- '\'
        i = i + 2
      elseif b == 34 then -- '"'
        inString = false
        i = i + 1
      else
        i = i + 1
      end
    else
      if b == 34 then
        inString = true
        i = i + 1
      elseif b == 47 and text:byte(i + 1) == 47 then
        local nl = text:find("\n", i + 2, true)
        i = nl and (nl + 1) or (len + 1)
      elseif b == 47 and text:byte(i + 1) == 42 then
        local closePos = text:find("*/", i + 2, true)
        if not closePos then
          return nil, "unterminated comment"
        end
        i = closePos + 2
      elseif b == 123 then
        depth = depth + 1
        i = i + 1
      elseif b == 125 then
        depth = depth - 1
        if depth == 0 then
          return parseSjson(text:sub(openPos, i))
        end
        i = i + 1
      else
        i = i + 1
      end
    end
  end
  return nil, "unterminated entry block for: " .. targetName
end

local function mergeInherited(base, child)
  local out = deepCopy(base)
  for k, v in pairs(child) do
    if type(v) == "table" and type(out[k]) == "table" and v[1] == nil and out[k][1] == nil then
      out[k] = mergeInherited(out[k], v)
    else
      out[k] = deepCopy(v)
    end
  end
  return out
end

local function resolveInheritance(map, name, stack)
  local raw = map[name]
  if not raw then
    return nil
  end
  local parentName = raw.InheritFrom
  if not parentName or not map[parentName] then
    return deepCopy(raw)
  end
  stack = stack or {}
  if stack[name] then
    return deepCopy(raw)
  end
  stack[name] = true
  local parentResolved = resolveInheritance(map, parentName, stack)
  stack[name] = nil
  if not parentResolved then
    return deepCopy(raw)
  end
  return mergeInherited(parentResolved, raw)
end

local RETAIL_PARSED_CACHE = {}

local function indexList(targetMap, list, preserveWeaponProjectiles)
  if type(list) ~= "table" then
    return 0
  end
  local count = 0
  for i = 1, #list do
    local entry = list[i]
    if type(entry) == "table" and type(entry.Name) == "string" then
      local copy = deepCopy(entry)
      if preserveWeaponProjectiles then
        local existing = targetMap[entry.Name]
        if type(existing) == "table" and type(existing.Projectiles) == "table" and copy.Projectiles == nil then
          copy.Projectiles = deepCopy(existing.Projectiles)
          if type(copy.Projectile) == "string" and copy.Projectile ~= "" and copy.Projectile ~= "null" then
            local found = false
            for j = 1, #copy.Projectiles do
              if copy.Projectiles[j] == copy.Projectile then
                found = true
                break
              end
            end
            if not found then
              table.insert(copy.Projectiles, 1, copy.Projectile)
            end
          end
        end
      end
      targetMap[entry.Name] = copy
      count = count + 1
    end
  end
  return count
end

function SjsonLoader.new(opts)
  opts = opts or {}
  local self = setmetatable({
    contentRoot = opts.contentRoot,
    fps = opts.fps or DEFAULT_FPS,
    weapons = {},
    projectiles = {},
    units = {},
    animations = {},
    fileCache = {},
    _projOwnersCache = nil,
  }, SjsonLoader)

  if opts.includeDefaults ~= false then
    for cat, entries in pairs(SjsonLoader.BUILTIN_FIXTURES) do
      for name, data in pairs(entries) do
        self[cat][name] = deepCopy(data)
      end
    end
  end

  if type(opts.contentRoot) == "string" and opts.contentRoot ~= "" and opts.autoLoad ~= false then
    self:loadFromContentRoot(opts.contentRoot)
  end

  if type(opts.fixtures) == "table" then
    self:injectFixtures(opts.fixtures)
  end

  return self
end

function SjsonLoader:injectFixtures(fixtures)
  if type(fixtures) ~= "table" then
    return self
  end
  for _, cat in ipairs({ "weapons", "projectiles", "units", "animations" }) do
    local src = fixtures[cat]
    if type(src) == "table" then
      for name, data in pairs(src) do
        if type(name) == "string" and type(data) == "table" then
          local copy = deepCopy(data)
          copy.Name = copy.Name or name
          self[cat][name] = copy
        elseif type(data) == "table" and type(data.Name) == "string" then
          self[cat][data.Name] = deepCopy(data)
        end
      end
    end
  end
  self._projOwnersCache = nil
  return self
end

function SjsonLoader:_resolvePath(relPath)
  if not self.contentRoot or self.contentRoot == "" then
    return nil, "no contentRoot configured"
  end
  local root = self.contentRoot:gsub("[/\\]+$", "")
  local rel = relPath:gsub("^[/\\]+", "")
  return root .. "/" .. rel
end

function SjsonLoader:loadFile(relPath)
  if self.fileCache[relPath] then
    return self.fileCache[relPath]
  end
  local fullPath, pathErr = self:_resolvePath(relPath)
  if not fullPath then
    return nil, pathErr
  end
  local parsed = RETAIL_PARSED_CACHE[fullPath]
  if not parsed then
    local parseErr
    parsed, parseErr = SjsonLoader.parseFile(fullPath)
    if not parsed then
      return nil, parseErr
    end
    RETAIL_PARSED_CACHE[fullPath] = parsed
  end
  if type(parsed.Weapons) == "table" then
    indexList(self.weapons, parsed.Weapons, true)
  end
  if type(parsed.Projectiles) == "table" then
    indexList(self.projectiles, parsed.Projectiles, false)
  end
  if type(parsed.Units) == "table" then
    indexList(self.units, parsed.Units, false)
  end
  if type(parsed.Animations) == "table" then
    indexList(self.animations, parsed.Animations, false)
  end
  self.fileCache[relPath] = parsed
  self._projOwnersCache = nil
  return parsed
end

-- D137 W8-A (Opus Q-1/Q-2): Load retail PlayerWeapons.sjson and PlayerProjectiles.sjson
-- from a Content/ (or Content/Game/) directory, safely overlaying onto defaults if present.
-- Callable both as `SjsonLoader.loadFromContentRoot(root, opts)` and `loader:loadFromContentRoot(root)`.
function SjsonLoader:loadFromContentRoot(contentRoot, opts)
  if self == SjsonLoader or type(self) == "string" then
    local root = (type(self) == "string") and self or contentRoot
    local cfg = (type(self) == "string") and contentRoot or opts
    local o = type(cfg) == "table" and deepCopy(cfg) or {}
    o.contentRoot = root
    o.autoLoad = false
    local loader = SjsonLoader.new(o)
    loader:loadFromContentRoot(root)
    return loader
  end
  local root = (type(contentRoot) == "string" and contentRoot ~= "") and contentRoot or self.contentRoot
  if type(root) ~= "string" or root == "" then
    return false, "no contentRoot configured"
  end
  self.contentRoot = root
  local loadedWeapons, wErr = self:loadFile("Game/Weapons/PlayerWeapons.sjson")
  if not loadedWeapons then
    loadedWeapons, wErr = self:loadFile("Weapons/PlayerWeapons.sjson")
  end
  local loadedProjectiles, pErr = self:loadFile("Game/Projectiles/PlayerProjectiles.sjson")
  if not loadedProjectiles then
    loadedProjectiles, pErr = self:loadFile("Projectiles/PlayerProjectiles.sjson")
  end
  if loadedWeapons or loadedProjectiles then
    return true, { weapons = loadedWeapons ~= nil, projectiles = loadedProjectiles ~= nil }
  end
  return false, wErr or pErr
end

function SjsonLoader:loadText(sjsonText)
  local parsed, err = parseSjson(sjsonText)
  if not parsed then
    return nil, err
  end
  if type(parsed.Weapons) == "table" then
    indexList(self.weapons, parsed.Weapons, true)
  end
  if type(parsed.Projectiles) == "table" then
    indexList(self.projectiles, parsed.Projectiles, false)
  end
  if type(parsed.Units) == "table" then
    indexList(self.units, parsed.Units, false)
  end
  if type(parsed.Animations) == "table" then
    indexList(self.animations, parsed.Animations, false)
  end
  self._projOwnersCache = nil
  return parsed
end

function SjsonLoader:loadNamedFromFile(relPath, category, name)
  local fullPath, pathErr = self:_resolvePath(relPath)
  if not fullPath then
    return nil, pathErr
  end
  local fh, openErr = io.open(fullPath, "rb")
  if not fh then
    return nil, openErr
  end
  local text = fh:read("*a")
  fh:close()
  local entry, err = SjsonLoader.extractNamedEntry(text, name)
  if not entry then
    return nil, err
  end
  if self[category] then
    self[category][name] = entry
    self._projOwnersCache = nil
  end
  return deepCopy(entry)
end

function SjsonLoader:getWeapon(name)
  return resolveInheritance(self.weapons, name)
end

-- Returns an ordered list of all direct projectile names belonging to `weaponName`
-- (primary Projectile, SecondaryProjectile, Projectiles list/set, and chained ComboWeapon).
function SjsonLoader:getWeaponProjectiles(weaponName)
  local list, seen = {}, {}
  local visitedWeapons = {}
  local function addProj(p)
    if type(p) == "string" and p ~= "" and p ~= "null" and not seen[p] then
      seen[p] = true
      list[#list + 1] = p
    end
  end
  local function visit(wName)
    if type(wName) ~= "string" or wName == "" or visitedWeapons[wName] then return end
    visitedWeapons[wName] = true
    local w = self:getWeapon(wName)
    if type(w) ~= "table" then return end
    addProj(w.Projectile)
    addProj(w.SecondaryProjectile)
    if type(w.Projectiles) == "table" then
      for i = 1, #w.Projectiles do addProj(w.Projectiles[i]) end
      for k, v in pairs(w.Projectiles) do
        if type(k) == "string" and v then addProj(k) end
      end
    end
    if type(w.ComboWeapon) == "string" then
      visit(w.ComboWeapon)
    end
  end
  visit(weaponName)
  return list
end

-- D137 W8-A (Astra Major #2): Reverse ownership map projName -> { [weaponName] = true }
-- so direct-hit attribution & belongsToFireInstance NEVER bleed a projectile registered to
-- one weapon (e.g. ProjectileDaggerThrow -> WeaponDaggerThrow) onto another (WeaponDagger).
function SjsonLoader:getProjectileOwners(projName)
  if type(projName) ~= "string" or projName == "" then
    return nil
  end
  if not self._projOwnersCache then
    local cache = {}
    for wName in pairs(self.weapons) do
      local projs = self:getWeaponProjectiles(wName)
      for i = 1, #projs do
        local p = projs[i]
        local owners = cache[p]
        if not owners then
          owners = {}
          cache[p] = owners
        end
        owners[wName] = true
      end
    end
    self._projOwnersCache = cache
  end
  return self._projOwnersCache[projName]
end

function SjsonLoader:getProjectile(name)
  return resolveInheritance(self.projectiles, name)
end

function SjsonLoader:getUnit(name)
  return resolveInheritance(self.units, name)
end

function SjsonLoader:getAnimation(name)
  return resolveInheritance(self.animations, name)
end

-- Computes deterministic animation duration in seconds from SJSON animation definition:
-- Priority: explicit Duration -> Slides sum of DurationFrames -> DurationFrames -> NumFrames / PlaySpeed.
function SjsonLoader:getAnimationDurationSec(name, fpsOverride)
  local fps = fpsOverride or self.fps or DEFAULT_FPS
  local anim = self:getAnimation(name)
  if not anim then
    return nil
  end
  if type(anim.Duration) == "number" and anim.Duration > 0 then
    return anim.Duration
  end
  if type(anim.Slides) == "table" and #anim.Slides > 0 then
    local totalFrames = 0
    for i = 1, #anim.Slides do
      local slide = anim.Slides[i]
      if type(slide) == "table" then
        totalFrames = totalFrames + (tonumber(slide.DurationFrames) or 1)
      end
    end
    local playSpeed = tonumber(anim.PlaySpeed) or fps
    if playSpeed <= 0 then
      playSpeed = fps
    end
    return totalFrames / playSpeed
  end
  if type(anim.DurationFrames) == "number" and anim.DurationFrames > 0 then
    return anim.DurationFrames / fps
  end
  local numFrames = tonumber(anim.NumFrames)
  if numFrames and numFrames > 0 then
    local playSpeed = tonumber(anim.PlaySpeed) or fps
    if playSpeed <= 0 then
      playSpeed = fps
    end
    return numFrames / playSpeed
  end
  return nil
end

return SjsonLoader
