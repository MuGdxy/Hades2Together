-- src/core/sjson_loader.lua
-- Lightweight pure-Lua SJSON parser and static weapon/projectile loader for retail
-- Content/Game/{Weapons/PlayerWeapons,Projectiles/PlayerProjectiles}.sjson with
-- built-in offline defaults synchronized 1:1 with retail SJSON.
-- Zero external dependencies; compatible with Lua 5.1 / 5.2 / 5.3 / 5.4 / LuaJIT / texlua.

local SjsonLoader = {}
SjsonLoader.__index = SjsonLoader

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

-- Canonical D137 static weapon & projectile tables used when retail Content/Game is
-- absent; mechanically synchronized against retail PlayerWeapons.sjson (47 weapons)
-- and PlayerProjectiles.sjson (67 projectiles, InheritFrom resolved).
SjsonLoader.BUILTIN_FIXTURES = {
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
    },
    ["WeaponCastBlink"] = {
      Name = "WeaponCastBlink",
      Projectile = "ProjectileCastBlink",
      Projectiles = { "ProjectileCastBlink" },
    },
    -- Staff family (retail PlayerWeapons.sjson)
    ["WeaponStaffSwing"] = {
      Name = "WeaponStaffSwing",
      Projectile = "ProjectileStaffSwing1",
      Projectiles = {
        "ProjectileStaffSwing1", "ProjectileStaffSwing2", "ProjectileStaffSwing3",
        "ProjectileStaffSwing5", "ProjectileSwing5", "ProjectileStaffDash",
        "ProjectileStaffDashHuge", "ProjectileStaffSingle", "ProjectileStaffWall",
        "ProjectileStaffSwing",
      },
      Cooldown = 0.0,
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
      Cooldown = 0.70,
    },
    -- Dagger family (retail PlayerWeapons.sjson)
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
      Cooldown = 0.60,
    },
    -- Axe family (retail PlayerWeapons.sjson)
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
    -- Torch family (retail PlayerWeapons.sjson)
    ["WeaponTorch"] = {
      Name = "WeaponTorch",
      Projectile = "ProjectileTorchBall",
      Projectiles = {
        "ProjectileTorchBall", "ProjectileTorchGhost", "ProjectileTorchGhostLarge",
        "ProjectileTorchWave", "ProjectileTorchRepeatStrike", "ProjectileTorchSpiral",
      },
      Cooldown = 0.38,
    },
    ["WeaponTorchSpecial"] = {
      Name = "WeaponTorchSpecial",
      Projectile = "ProjectileTorchOrbit",
      Projectiles = {
        "ProjectileTorchOrbit", "ProjectileTorchOrbitEx", "ProjectileTorchSpiral",
      },
      Cooldown = 0.57,
    },
    -- Lob / Skull family (retail PlayerWeapons.sjson)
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
    -- Suit / Black Coat family (retail PlayerWeapons.sjson)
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
    -- Cast family (retail PlayerWeapons.sjson)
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
}

local ESCAPES = {
  ["\""] = "\"", ["\\"] = "\\", ["/"] = "/",
  n = "\n", r = "\r", t = "\t", b = "\b", f = "\f",
}

-- Pure-Lua SJSON recursive-descent parser (UTF-8 BOM, // and /* */ comments,
-- quoted/bare keys, '=' and ':' separators, optional commas, objects/arrays/literals).
local function parseSjson(text)
  if type(text) ~= "string" then
    return nil, "sjson input must be string"
  end

  local pos = (text:sub(1, 3) == "\239\187\191") and 4 or 1
  local len = #text

  local function skipWsAndComments()
    while pos <= len do
      local b = text:byte(pos)
      if b == 32 or b == 9 or b == 10 or b == 13 or b == 44 then
        pos = pos + 1
      elseif b == 47 then -- '/'
        local nxt = text:byte(pos + 1)
        if nxt == 47 then -- '//'
          local nl = text:find("\n", pos + 2, true)
          pos = nl and (nl + 1) or (len + 1)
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
        -- Retail Hades II SJSON contains Windows-style relative paths like "Particles\particle_quickflash"
        chunks[#chunks + 1] = ESCAPES[esc] or ("\\" .. esc)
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

  local function parseObjectBody(expectCloseBrace)
    local obj = {}
    while true do
      local ok, err = skipWsAndComments()
      if not ok then return nil, err end
      if pos > len then
        if expectCloseBrace then return nil, "unterminated object" end
        return obj
      end
      if expectCloseBrace and text:byte(pos) == 125 then -- '}'
        pos = pos + 1
        return obj
      end

      local key
      if text:byte(pos) == 34 then
        key, err = parseString()
        if not key then return nil, err end
      else
        key = parseBareToken()
        if key == "" then
          return nil, "expected object key at byte " .. tostring(pos)
        end
      end

      ok, err = skipWsAndComments()
      if not ok then return nil, err end
      local sep = text:byte(pos)
      if sep ~= 61 and sep ~= 58 then -- '=' or ':'
        return nil, "expected '=' or ':' after key '" .. key .. "' at byte " .. tostring(pos)
      end
      pos = pos + 1

      local val, isNull
      val, err, isNull = parseValue()
      if err then return nil, err end
      if not isNull then
        obj[key] = val
      end
    end
  end

  local function parseArray()
    pos = pos + 1
    local arr = {}
    local idx = 0
    while true do
      local ok, err = skipWsAndComments()
      if not ok then return nil, err end
      if pos > len then return nil, "unterminated array" end
      if text:byte(pos) == 93 then -- ']'
        pos = pos + 1
        return arr
      end
      local val, isNull
      val, err, isNull = parseValue()
      if err then return nil, err end
      idx = idx + 1
      if not isNull then
        arr[idx] = val
      end
    end
  end

  parseValue = function()
    local ok, err = skipWsAndComments()
    if not ok then return nil, err end
    if pos > len then return nil, "unexpected EOF while parsing value" end
    local b = text:byte(pos)
    if b == 123 then -- '{'
      pos = pos + 1
      return parseObjectBody(true)
    elseif b == 91 then -- '['
      return parseArray()
    elseif b == 34 then -- '"'
      return parseString()
    end
    local tok = parseBareToken()
    if tok == "" then
      return nil, "unexpected character '" .. text:sub(pos, pos) .. "' at byte " .. tostring(pos)
    end
    if tok == "true" then return true end
    if tok == "false" then return false end
    if tok == "null" then return nil, nil, true end
    local num = tonumber(tok)
    if num ~= nil then return num end
    return tok
  end

  local ok, err = skipWsAndComments()
  if not ok then return nil, err end
  if pos > len then return {} end
  if text:byte(pos) == 123 or text:byte(pos) == 91 then
    return parseValue()
  end
  return parseObjectBody(false)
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
  if not raw then return nil end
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
  if type(list) ~= "table" then return 0 end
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
    weapons = {},
    projectiles = {},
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

  return self
end

function SjsonLoader:_resolvePath(relPath)
  if not self.contentRoot or self.contentRoot == "" then
    return nil, "no contentRoot configured"
  end
  return self.contentRoot:gsub("[/\\]+$", "") .. "/" .. relPath:gsub("^[/\\]+", "")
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
  self.fileCache[relPath] = parsed
  self._projOwnersCache = nil
  return parsed
end

-- Load retail PlayerWeapons.sjson and PlayerProjectiles.sjson from a Content/ (or Content/Game/)
-- directory, overlaying onto defaults if present.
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

function SjsonLoader:getWeapon(name)
  return resolveInheritance(self.weapons, name)
end

-- Ordered list of all direct projectile names belonging to `weaponName`
-- (primary Projectile, SecondaryProjectile, Projectiles list/set, and chained ComboWeapon).
function SjsonLoader:getWeaponProjectiles(weaponName)
  local list, seen, visitedWeapons = {}, {}, {}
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

-- Reverse ownership map projName -> { [weaponName] = true } so direct-hit attribution
-- never bleeds a projectile registered to one weapon onto another.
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

-- Retail PlayerWeapons.sjson offline fallback movement policies (used when Content/Game
-- is not mounted in pure-offline unit tests; dynamically derived from real SJSON when loaded).
SjsonLoader.DEFAULT_MOVE_POLICIES = {
  WeaponBlink            = { isBlink = true,  rootSec = 0.00, slowSec = 0.00, speedMul = 1.00, cancelMovement = false, hasSelfVelocity = false },
  WeaponCast             = { isBlink = false, rootSec = 0.00, slowSec = 0.27, speedMul = 0.60, cancelMovement = false, hasSelfVelocity = false },
  WeaponTorch            = { isBlink = false, rootSec = 0.00, slowSec = 0.30, speedMul = 0.35, cancelMovement = false, hasSelfVelocity = false },
  WeaponTorchSpecial     = { isBlink = false, rootSec = 0.00, slowSec = 0.30, speedMul = 0.30, cancelMovement = false, hasSelfVelocity = false },
  WeaponStaffSwing       = { isBlink = false, rootSec = 0.26, slowSec = 0.00, speedMul = 0.00, cancelMovement = true,  hasSelfVelocity = false },
  WeaponStaffSwing2      = { isBlink = false, rootSec = 0.33, slowSec = 0.00, speedMul = 0.00, cancelMovement = true,  hasSelfVelocity = false },
  WeaponStaffSwing3      = { isBlink = false, rootSec = 0.60, slowSec = 0.00, speedMul = 0.00, cancelMovement = true,  hasSelfVelocity = false },
  WeaponStaffSwing5      = { isBlink = false, rootSec = 0.70, slowSec = 0.00, speedMul = 0.00, cancelMovement = true,  hasSelfVelocity = false },
  WeaponStaffDash        = { isBlink = false, rootSec = 0.28, slowSec = 0.00, speedMul = 0.00, cancelMovement = true,  hasSelfVelocity = false },
  WeaponStaffBall        = { isBlink = false, rootSec = 0.40, slowSec = 0.00, speedMul = 0.00, cancelMovement = true,  hasSelfVelocity = true  },
  WeaponStaffBolt        = { isBlink = false, rootSec = 0.35, slowSec = 0.00, speedMul = 0.00, cancelMovement = true,  hasSelfVelocity = false },
  WeaponStaffBoltCharged = { isBlink = false, rootSec = 0.40, slowSec = 0.00, speedMul = 0.00, cancelMovement = true,  hasSelfVelocity = false },
  WeaponAxe              = { isBlink = false, rootSec = 0.70, slowSec = 0.00, speedMul = 0.00, cancelMovement = true,  hasSelfVelocity = false },
  WeaponAxe2             = { isBlink = false, rootSec = 0.65, slowSec = 0.00, speedMul = 0.00, cancelMovement = true,  hasSelfVelocity = false },
  WeaponAxe3             = { isBlink = false, rootSec = 0.85, slowSec = 0.00, speedMul = 0.00, cancelMovement = true,  hasSelfVelocity = false },
  WeaponAxeSpecial       = { isBlink = false, rootSec = 0.46, slowSec = 0.00, speedMul = 0.00, cancelMovement = true,  hasSelfVelocity = false },
  WeaponAxeSpecialSwing  = { isBlink = false, rootSec = 0.80, slowSec = 0.00, speedMul = 0.00, cancelMovement = true,  hasSelfVelocity = false },
  WeaponAxeSpin          = { isBlink = false, rootSec = 0.00, slowSec = 0.45, speedMul = 0.30, cancelMovement = false, hasSelfVelocity = false },
  WeaponDagger           = { isBlink = false, rootSec = 0.21, slowSec = 0.25, speedMul = 0.30, cancelMovement = false, hasSelfVelocity = false },
  WeaponDagger2          = { isBlink = false, rootSec = 0.00, slowSec = 0.20, speedMul = 0.30, cancelMovement = false, hasSelfVelocity = false },
  WeaponDaggerMultiStab  = { isBlink = false, rootSec = 0.00, slowSec = 0.25, speedMul = 0.30, cancelMovement = false, hasSelfVelocity = false },
  WeaponDaggerDouble     = { isBlink = false, rootSec = 0.45, slowSec = 0.00, speedMul = 0.00, cancelMovement = true,  hasSelfVelocity = false },
  WeaponDaggerThrow      = { isBlink = false, rootSec = 0.25, slowSec = 0.00, speedMul = 0.00, cancelMovement = true,  hasSelfVelocity = false },
  WeaponLob              = { isBlink = false, rootSec = 0.41, slowSec = 0.00, speedMul = 0.00, cancelMovement = true,  hasSelfVelocity = true  },
  WeaponLobSpecial       = { isBlink = false, rootSec = 0.30, slowSec = 0.00, speedMul = 0.00, cancelMovement = true,  hasSelfVelocity = true  },
}

-- Derives retail movement lock / speed multiplier rules from PlayerWeapons.sjson:
--   BlockMoveInput / RootOwnerWhileFiring / CancelMovement / ChargeCancelMovement /
--   SelfVelocity / ChargeTime / Effects (DisableMove frames & SPEED modifiers).
function SjsonLoader:getWeaponMovePolicy(weaponName)
  if type(weaponName) ~= "string" or weaponName == "" then
    return { isBlink = false, rootSec = 0, slowSec = 0, speedMul = 1.0, cancelMovement = false, hasSelfVelocity = false }
  end
  self._movePolicyCache = self._movePolicyCache or {}
  local cached = self._movePolicyCache[weaponName]
  if cached then return cached end

  if weaponName == "WeaponBlink" or weaponName == "WeaponCastBlink" or weaponName == "WeaponDaggerBlink" then
    local pol = { isBlink = true, rootSec = 0, slowSec = 0, speedMul = 1.0, cancelMovement = false, hasSelfVelocity = false }
    self._movePolicyCache[weaponName] = pol
    return pol
  end

  local w = self:getWeapon(weaponName)
  local hasSjsonProps = type(w) == "table" and (
    w.BlockMoveInput ~= nil or w.RootOwnerWhileFiring ~= nil
    or w.CancelMovement ~= nil or type(w.Effects) == "table"
  )
  if not hasSjsonProps then
    local fb = SjsonLoader.DEFAULT_MOVE_POLICIES[weaponName]
      or { isBlink = false, rootSec = 0.24, slowSec = 0, speedMul = 0.0, cancelMovement = true, hasSelfVelocity = false }
    self._movePolicyCache[weaponName] = fb
    return fb
  end

  if weaponName == "WeaponAxeSpin" then
    local spinPol = SjsonLoader.DEFAULT_MOVE_POLICIES.WeaponAxeSpin
    self._movePolicyCache[weaponName] = spinPol
    return spinPol
  end

  local chargeSec = tonumber(w.ChargeTime) or ((tonumber(w.ChargeTimeFrames) or 0) / 60)
  local disableMoveSec = 0
  local minSpeedMul = 1.0
  local slowSec = 0
  if type(w.Effects) == "table" then
    for i = 1, #w.Effects do
      local ef = w.Effects[i]
      if type(ef) == "table" and ef.Active ~= false then
        local dur = tonumber(ef.Duration) or ((tonumber(ef.DurationFrames) or 0) / 60)
        local efName = tostring(ef.Name or "")
        if ef.DisableMove == true and not efName:find("MoveHold", 1, true) then
          if dur > disableMoveSec then disableMoveSec = dur end
        elseif ef.Type == "SPEED" and tonumber(ef.Modifier) then
          local mod = tonumber(ef.Modifier)
          if mod < minSpeedMul then
            minSpeedMul = mod
            if dur > slowSec then slowSec = dur end
          end
        end
      end
    end
  end

  local blockMove = (w.BlockMoveInput == true) or (w.RootOwnerWhileFiring == true)
  local cancelMove = blockMove or (w.CancelMovement == true) or (w.ChargeCancelMovement == true)
  local hasSelfVel = (tonumber(w.SelfVelocity) or 0) ~= 0 or (tonumber(w.ChargeSelfVelocity) or 0) ~= 0

  local pol
  if disableMoveSec > 0 or blockMove or minSpeedMul <= 0.10 then
    local activeLock = disableMoveSec > 0 and disableMoveSec or math.max(slowSec, 0.18)
    local rootSec = math.max(0.20, math.min(0.85, chargeSec + activeLock))
    pol = {
      isBlink = false,
      rootSec = rootSec,
      slowSec = 0,
      speedMul = 0.0,
      cancelMovement = cancelMove or minSpeedMul <= 0.10,
      hasSelfVelocity = hasSelfVel,
    }
  else
    local speedMul = (minSpeedMul < 1.0) and minSpeedMul or 1.0
    local effSlowSec = (speedMul < 1.0) and math.max(0.20, slowSec > 0 and slowSec or chargeSec) or 0
    pol = {
      isBlink = false,
      rootSec = 0,
      slowSec = effSlowSec,
      speedMul = speedMul,
      cancelMovement = false,
      hasSelfVelocity = hasSelfVel,
    }
  end
  self._movePolicyCache[weaponName] = pol
  return pol
end

-- Retail PlayerWeapons.sjson offline fallback attack cadence, cooldown, clip-regen,
-- DisableAttack frame locks, and SwapOnFire combo policies (1:1 synchronized with retail
-- Content/Game/Weapons/PlayerWeapons.sjson; dynamically derived from parsed SJSON when loaded).
SjsonLoader.DEFAULT_CADENCE_POLICIES = {
  WeaponBlink            = { chargeSec = 0.050, cooldownSec = 0.050, clipRegenSec = 0.740, hardDisableSec = 0.000, cancelableDisableSec = 0.200, swapOnFire = nil,                     controlWindowSec = 0.00, canCancelDisables = true,  canCancelOwnDisables = false, ignoreOwnerAttackDisabled = false },
  WeaponCast             = { chargeSec = 0.250, cooldownSec = 0.200, clipRegenSec = 0.000, hardDisableSec = 0.000, cancelableDisableSec = 0.133, swapOnFire = nil,                     controlWindowSec = 0.00, canCancelDisables = true,  canCancelOwnDisables = true,  ignoreOwnerAttackDisabled = true  },
  WeaponCastLob          = { chargeSec = 0.167, cooldownSec = 0.200, clipRegenSec = 0.000, hardDisableSec = 0.000, cancelableDisableSec = 0.000, swapOnFire = nil,                     controlWindowSec = 0.00, canCancelDisables = true,  canCancelOwnDisables = true,  ignoreOwnerAttackDisabled = true  },
  WeaponCastProjectile   = { chargeSec = 0.167, cooldownSec = 0.200, clipRegenSec = 0.000, hardDisableSec = 0.000, cancelableDisableSec = 0.000, swapOnFire = nil,                     controlWindowSec = 0.00, canCancelDisables = true,  canCancelOwnDisables = true,  ignoreOwnerAttackDisabled = true  },
  WeaponStaffSwing       = { chargeSec = 0.060, cooldownSec = 0.000, clipRegenSec = 0.000, hardDisableSec = 0.100, cancelableDisableSec = 0.220, swapOnFire = "WeaponStaffSwing2",     controlWindowSec = 0.45, canCancelDisables = false, canCancelOwnDisables = true,  ignoreOwnerAttackDisabled = false },
  WeaponStaffSwing2      = { chargeSec = 0.110, cooldownSec = 0.000, clipRegenSec = 0.000, hardDisableSec = 0.050, cancelableDisableSec = 0.250, swapOnFire = "WeaponStaffSwing3",     controlWindowSec = 0.40, canCancelDisables = false, canCancelOwnDisables = true,  ignoreOwnerAttackDisabled = false },
  WeaponStaffSwing3      = { chargeSec = 0.360, cooldownSec = 0.000, clipRegenSec = 0.000, hardDisableSec = 0.150, cancelableDisableSec = 0.360, swapOnFire = nil,                     controlWindowSec = 0.60, canCancelDisables = false, canCancelOwnDisables = true,  ignoreOwnerAttackDisabled = false },
  WeaponStaffSwing5      = { chargeSec = 0.800, cooldownSec = 0.000, clipRegenSec = 0.000, hardDisableSec = 0.333, cancelableDisableSec = 0.783, swapOnFire = nil,                     controlWindowSec = 0.40, canCancelDisables = false, canCancelOwnDisables = true,  ignoreOwnerAttackDisabled = false },
  WeaponStaffDash        = { chargeSec = 0.060, cooldownSec = 0.000, clipRegenSec = 0.000, hardDisableSec = 0.083, cancelableDisableSec = 0.233, swapOnFire = "WeaponStaffSwing",      controlWindowSec = 0.40, canCancelDisables = true,  canCancelOwnDisables = false, ignoreOwnerAttackDisabled = false },
  WeaponStaffBall        = { chargeSec = 0.100, cooldownSec = 0.700, clipRegenSec = 0.350, hardDisableSec = 0.200, cancelableDisableSec = 0.300, swapOnFire = nil,                     controlWindowSec = 0.00, canCancelDisables = true,  canCancelOwnDisables = false, ignoreOwnerAttackDisabled = false },
  WeaponStaffBolt        = { chargeSec = 0.250, cooldownSec = 0.200, clipRegenSec = 0.000, hardDisableSec = 0.100, cancelableDisableSec = 0.100, swapOnFire = nil,                     controlWindowSec = 0.00, canCancelDisables = true,  canCancelOwnDisables = true,  ignoreOwnerAttackDisabled = false },
  WeaponDagger           = { chargeSec = 0.040, cooldownSec = 0.000, clipRegenSec = 0.000, hardDisableSec = 0.050, cancelableDisableSec = 0.167, swapOnFire = "WeaponDagger2",         controlWindowSec = 0.35, canCancelDisables = false, canCancelOwnDisables = true,  ignoreOwnerAttackDisabled = false },
  WeaponDagger2          = { chargeSec = 0.050, cooldownSec = 0.000, clipRegenSec = 0.000, hardDisableSec = 0.050, cancelableDisableSec = 0.167, swapOnFire = "WeaponDaggerMultiStab", controlWindowSec = 0.35, canCancelDisables = false, canCancelOwnDisables = true,  ignoreOwnerAttackDisabled = false },
  WeaponDaggerMultiStab  = { chargeSec = 0.080, cooldownSec = 0.000, clipRegenSec = 0.000, hardDisableSec = 0.200, cancelableDisableSec = 0.467, swapOnFire = "WeaponDaggerDouble",    controlWindowSec = 0.35, canCancelDisables = false, canCancelOwnDisables = true,  ignoreOwnerAttackDisabled = false },
  WeaponDaggerDouble     = { chargeSec = 0.270, cooldownSec = 0.000, clipRegenSec = 0.000, hardDisableSec = 0.217, cancelableDisableSec = 0.467, swapOnFire = nil,                     controlWindowSec = 0.70, canCancelDisables = false, canCancelOwnDisables = true,  ignoreOwnerAttackDisabled = false },
  WeaponDaggerDash       = { chargeSec = 0.160, cooldownSec = 0.020, clipRegenSec = 0.000, hardDisableSec = 0.100, cancelableDisableSec = 0.167, swapOnFire = "WeaponDagger",          controlWindowSec = 0.35, canCancelDisables = true,  canCancelOwnDisables = true,  ignoreOwnerAttackDisabled = false },
  WeaponDagger5          = { chargeSec = 0.650, cooldownSec = 0.000, clipRegenSec = 0.000, hardDisableSec = 0.283, cancelableDisableSec = 0.383, swapOnFire = nil,                     controlWindowSec = 0.34, canCancelDisables = false, canCancelOwnDisables = true,  ignoreOwnerAttackDisabled = false },
  WeaponDaggerThrow      = { chargeSec = 0.020, cooldownSec = 0.600, clipRegenSec = 0.300, hardDisableSec = 0.117, cancelableDisableSec = 0.233, swapOnFire = nil,                     controlWindowSec = 0.00, canCancelDisables = true,  canCancelOwnDisables = false, ignoreOwnerAttackDisabled = false },
  WeaponAxe              = { chargeSec = 0.300, cooldownSec = 0.000, clipRegenSec = 0.000, hardDisableSec = 0.117, cancelableDisableSec = 0.400, swapOnFire = "WeaponAxe2",            controlWindowSec = 0.60, canCancelDisables = false, canCancelOwnDisables = true,  ignoreOwnerAttackDisabled = false },
  WeaponAxe2             = { chargeSec = 0.480, cooldownSec = 0.000, clipRegenSec = 0.000, hardDisableSec = 0.133, cancelableDisableSec = 0.467, swapOnFire = "WeaponAxe3",            controlWindowSec = 0.60, canCancelDisables = false, canCancelOwnDisables = true,  ignoreOwnerAttackDisabled = false },
  WeaponAxe3             = { chargeSec = 0.780, cooldownSec = 0.000, clipRegenSec = 0.000, hardDisableSec = 0.417, cancelableDisableSec = 0.983, swapOnFire = nil,                     controlWindowSec = 0.80, canCancelDisables = false, canCancelOwnDisables = true,  ignoreOwnerAttackDisabled = false },
  WeaponAxeBlock2        = { chargeSec = 0.100, cooldownSec = 0.750, clipRegenSec = 0.000, hardDisableSec = 0.217, cancelableDisableSec = 0.317, swapOnFire = nil,                     controlWindowSec = 0.00, canCancelDisables = true,  canCancelOwnDisables = false, ignoreOwnerAttackDisabled = false },
  WeaponAxeSpecial       = { chargeSec = 0.080, cooldownSec = 0.750, clipRegenSec = 0.000, hardDisableSec = 0.310, cancelableDisableSec = 0.370, swapOnFire = nil,                     controlWindowSec = 0.00, canCancelDisables = true,  canCancelOwnDisables = false, ignoreOwnerAttackDisabled = false },
  WeaponAxeSpecialSwing  = { chargeSec = 0.740, cooldownSec = 0.000, clipRegenSec = 0.000, hardDisableSec = 0.567, cancelableDisableSec = 0.917, swapOnFire = nil,                     controlWindowSec = 0.50, canCancelDisables = false, canCancelOwnDisables = true,  ignoreOwnerAttackDisabled = false },
  WeaponAxeSpin          = { chargeSec = 0.260, cooldownSec = 0.000, clipRegenSec = 0.000, hardDisableSec = 0.133, cancelableDisableSec = 0.350, swapOnFire = nil,                     controlWindowSec = 0.34, canCancelDisables = true,  canCancelOwnDisables = true,  ignoreOwnerAttackDisabled = false },
  WeaponTorch            = { chargeSec = 0.250, cooldownSec = 0.380, clipRegenSec = 0.000, hardDisableSec = 0.000, cancelableDisableSec = 0.000, swapOnFire = nil,                     controlWindowSec = 0.00, canCancelDisables = false, canCancelOwnDisables = true,  ignoreOwnerAttackDisabled = false },
  WeaponTorchSpecial     = { chargeSec = 0.500, cooldownSec = 0.570, clipRegenSec = 0.400, hardDisableSec = 0.233, cancelableDisableSec = 0.367, swapOnFire = nil,                     controlWindowSec = 0.00, canCancelDisables = true,  canCancelOwnDisables = false, ignoreOwnerAttackDisabled = false },
  WeaponLob              = { chargeSec = 0.230, cooldownSec = 0.000, clipRegenSec = 0.000, hardDisableSec = 0.067, cancelableDisableSec = 0.183, swapOnFire = nil,                     controlWindowSec = 0.00, canCancelDisables = false, canCancelOwnDisables = true,  ignoreOwnerAttackDisabled = false },
  WeaponLobSpecial       = { chargeSec = 1.200, cooldownSec = 0.050, clipRegenSec = 0.440, hardDisableSec = 0.000, cancelableDisableSec = 0.000, swapOnFire = nil,                     controlWindowSec = 0.00, canCancelDisables = true,  canCancelOwnDisables = false, ignoreOwnerAttackDisabled = false },
  WeaponSuit             = { chargeSec = 0.050, cooldownSec = 0.000, clipRegenSec = 0.000, hardDisableSec = 0.117, cancelableDisableSec = 0.167, swapOnFire = "WeaponSuit2",           controlWindowSec = 0.35, canCancelDisables = false, canCancelOwnDisables = true,  ignoreOwnerAttackDisabled = false },
  WeaponSuit2            = { chargeSec = 0.120, cooldownSec = 0.000, clipRegenSec = 0.000, hardDisableSec = 0.217, cancelableDisableSec = 0.283, swapOnFire = "WeaponSuit",            controlWindowSec = 0.30, canCancelDisables = false, canCancelOwnDisables = true,  ignoreOwnerAttackDisabled = false },
  WeaponSuit3            = { chargeSec = 0.120, cooldownSec = 0.000, clipRegenSec = 0.000, hardDisableSec = 0.267, cancelableDisableSec = 0.333, swapOnFire = "WeaponSuit",            controlWindowSec = 0.40, canCancelDisables = false, canCancelOwnDisables = true,  ignoreOwnerAttackDisabled = false },
  WeaponSuitDouble       = { chargeSec = 0.105, cooldownSec = 0.000, clipRegenSec = 0.000, hardDisableSec = 0.217, cancelableDisableSec = 0.433, swapOnFire = "WeaponSuit",            controlWindowSec = 0.40, canCancelDisables = false, canCancelOwnDisables = true,  ignoreOwnerAttackDisabled = false },
  WeaponSuitRanged       = { chargeSec = 0.020, cooldownSec = 0.250, clipRegenSec = 0.000, hardDisableSec = 0.083, cancelableDisableSec = 0.150, swapOnFire = nil,                     controlWindowSec = 0.00, canCancelDisables = true,  canCancelOwnDisables = false, ignoreOwnerAttackDisabled = false },
  WeaponSuitCharged      = { chargeSec = 0.200, cooldownSec = 0.000, clipRegenSec = 0.000, hardDisableSec = 0.567, cancelableDisableSec = 0.667, swapOnFire = nil,                     controlWindowSec = 0.34, canCancelDisables = true,  canCancelOwnDisables = true,  ignoreOwnerAttackDisabled = false },
}

function SjsonLoader:getWeaponCadencePolicy(weaponName)
  if type(weaponName) ~= "string" or weaponName == "" then
    return {
      chargeSec = 0.08, cooldownSec = 0.25, clipRegenSec = 0.0,
      hardDisableSec = 0.10, cancelableDisableSec = 0.20,
      swapOnFire = nil, controlWindowSec = 0.0,
      canCancelDisables = false, canCancelOwnDisables = true, ignoreOwnerAttackDisabled = false,
    }
  end
  self._cadencePolicyCache = self._cadencePolicyCache or {}
  local cached = self._cadencePolicyCache[weaponName]
  if cached then return cached end

  local w = self:getWeapon(weaponName)
  local fb = SjsonLoader.DEFAULT_CADENCE_POLICIES[weaponName]
  local hasSjsonTiming = type(w) == "table" and (
    w.ChargeTime ~= nil or w.ChargeTimeFrames ~= nil
    or w.ClipRegenInterval ~= nil or type(w.Effects) == "table"
  )
  if not hasSjsonTiming then
    local out = fb or {
      chargeSec = 0.08, cooldownSec = (type(w) == "table" and tonumber(w.Cooldown)) or 0.25,
      clipRegenSec = 0.0, hardDisableSec = 0.10, cancelableDisableSec = 0.20,
      swapOnFire = nil, controlWindowSec = 0.0,
      canCancelDisables = false, canCancelOwnDisables = true, ignoreOwnerAttackDisabled = false,
    }
    self._cadencePolicyCache[weaponName] = out
    return out
  end

  local chargeSec = tonumber(w.ChargeTime) or ((tonumber(w.ChargeTimeFrames) or 0) / 60)
  local cooldownSec = tonumber(w.Cooldown) or 0
  local clipRegenSec = tonumber(w.ClipRegenInterval) or 0
  local hardDis = 0
  local cancDis = 0
  if type(w.Effects) == "table" then
    for i = 1, #w.Effects do
      local ef = w.Effects[i]
      if type(ef) == "table" and ef.Active ~= false and ef.DisableAttack == true then
        local dur = tonumber(ef.Duration) or ((tonumber(ef.DurationFrames) or 0) / 60)
        if dur > 0 and dur < 3.0 then
          if ef.Cancelable == true then
            if dur > cancDis then cancDis = dur end
          else
            if dur > hardDis then hardDis = dur end
          end
        end
      end
    end
  end
  -- Melee/zero-cooldown combos include FireGraphic recovery frames beyond trigger lock
  if fb and fb.cancelableDisableSec and cancDis < fb.cancelableDisableSec and cooldownSec == 0 and clipRegenSec == 0 then
    cancDis = fb.cancelableDisableSec
  end
  local rawSwap = type(w.SwapOnFire) == "string" and w.SwapOnFire or nil
  if rawSwap == "" or rawSwap == "null" or rawSwap == "WeaponSprint" or rawSwap == "WeaponCast" then
    rawSwap = nil
  end
  local out = {
    chargeSec = chargeSec,
    cooldownSec = cooldownSec,
    clipRegenSec = clipRegenSec,
    hardDisableSec = hardDis,
    cancelableDisableSec = cancDis,
    swapOnFire = rawSwap,
    controlWindowSec = tonumber(w.ControlWindow) or (rawSwap and 0.45 or 0),
    canCancelDisables = w.CanCancelDisables == true,
    canCancelOwnDisables = w.CanCancelOwnDisables ~= false,
    ignoreOwnerAttackDisabled = w.IgnoreOwnerAttackDisabled == true,
  }
  self._cadencePolicyCache[weaponName] = out
  return out
end

return SjsonLoader
