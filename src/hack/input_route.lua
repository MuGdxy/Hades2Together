-- D137 v0.2.0 Source-Agnostic Input Routing & Per-Seat Lock Registry.
-- Part of the Game class (hack/game.lua).
--
-- Purges legacy virtual-gamepad samplers (host_input.lua, guest_input.lua,
-- aim.lua, protocol/actions.lua, client/input.lua, h2t_active_*, h2t_local_device).
-- All peripheral reads stay strictly inside Layer-1 `src/input/phi.lua`;
-- all authority/client boundaries route as validated D137 messages (§2.2).

local Phi = import("input/phi.lua")
local Messages = import("protocol/messages.lua")
local Session = import("protocol/session.lua")
local AuthSink = import("hack/auth_sink.lua")
local Adjudicate = import("authority/adjudicate.lua")

local Part = { methods = {} }
local Game = Part.methods

-- Fallback static base damage for standard Melinoe weapons when live engine
-- GetProjectileProperty and retail ProjectileData/SJSON are absent (never 0!).
local DEFAULT_WEAPON_DAMAGE = {
  WeaponDagger = 15,
  ProjectileDagger = 15,
  ProjectileDaggerSliceLeft = 15,
  ProjectileDaggerSliceRight = 15,
  WeaponDaggerThrow = 25,
  ProjectileDaggerThrow = 25,
  WeaponStaffSwing = 20,
  ProjectileStaffSwing = 20,
  ProjectileStaffSwing1 = 20,
  WeaponStaffBall = 40,
  ProjectileStaffBall = 40,
  WeaponAxe = 40,
  ProjectileAxe = 40,
  ProjectileAxe3 = 40,
  WeaponAxeSpin = 25,
  ProjectileAxeSpin = 25,
  WeaponTorch = 20,
  ProjectileTorchBall = 20,
  WeaponTorchSpecial = 25,
  ProjectileTorchOrbit = 25,
  WeaponLob = 40,
  ProjectileLob = 40,
  WeaponSuit = 40,
  ProjectileSuit = 40,
  WeaponSuitRanged = 20,
  ProjectileSuitRangedUnguided = 20,
  WeaponCast = 10,
}

local function runInSeatContext(self, seat, fn, ...)
  if seat ~= nil and AuthSink.canAct(self, seat) then
    return AuthSink.withSeat(self, seat, fn, ...)
  end
  return fn(...)
end

local function resolveNumericId(key)
  if type(key) == "number" then return key end
  if type(key) == "string" then
    local n = tonumber(key:match(":p?(%d+)$")) or tonumber(key)
    if n then return n end
  end
  return nil
end

local function findEnemyByKey(g, targetKey)
  if type(g) ~= "table" or type(g.ActiveEnemies) ~= "table" then return nil end
  local direct = g.ActiveEnemies[targetKey]
  if type(direct) == "table" then return direct end
  local id = resolveNumericId(targetKey)
  if id ~= nil then
    if type(g.ActiveEnemies[id]) == "table" then return g.ActiveEnemies[id] end
    for _, unit in pairs(g.ActiveEnemies) do
      if type(unit) == "table" and unit.ObjectId == id then
        return unit
      end
    end
  end
  return nil
end

local function collectUniqueTraits(hero, adjSeat)
  local list, seen = {}, {}
  local function addEntry(tr, keyName)
    if type(tr) == "string" then
      if not seen[tr] then
        seen[tr] = true
        list[#list + 1] = { Name = tr }
      end
    elseif type(tr) == "table" then
      local name = tr.Name or tr.name or keyName
      if not name or not seen[name] then
        if name then seen[name] = true end
        list[#list + 1] = tr
      end
    elseif tr == true and type(keyName) == "string" then
      if not seen[keyName] then
        seen[keyName] = true
        list[#list + 1] = { Name = keyName }
      end
    end
  end
  if type(hero) == "table" then
    if type(hero.Traits) == "table" then
      for i = 1, #hero.Traits do addEntry(hero.Traits[i]) end
    end
    if type(hero.TraitDictionary) == "table" then
      for k, v in pairs(hero.TraitDictionary) do addEntry(v, k) end
    end
  end
  if type(adjSeat) == "table" and type(adjSeat.traits) == "table" then
    for i = 1, #adjSeat.traits do addEntry(adjSeat.traits[i]) end
    for k, v in pairs(adjSeat.traits) do
      if type(k) == "string" then addEntry(v, k) end
    end
  end
  return list
end

-- D137 W4-B1 (Astra #2 / Opus F-3): Evaluate real fire-time effective base damage
-- for `seat`'s hero from live GetProjectileProperty, SJSON / retail ProjectileData,
-- and real H-10 traits/hammers (e.g. Dagger 15 vs DaggerFinalHitTrait 35).
function Game:GetEffectiveBaseDamage(seat, weaponName, projName, sjson, staticBase)
  local g = type(rom) == "table" and rom.game or nil
  local hero = type(self.SeatHero) == "function" and self:SeatHero(seat) or nil
  local adjSeat = self.adjudicate and type(self.adjudicate.getSeat) == "function" and self.adjudicate:getSeat(seat) or nil

  local resolvedProj = projName
  if type(resolvedProj) ~= "string" or resolvedProj == "" then
    if sjson and type(sjson.getWeapon) == "function" and type(weaponName) == "string" then
      local wdef = sjson:getWeapon(weaponName)
      if type(wdef) == "table" and type(wdef.Projectile) == "string" then
        resolvedProj = wdef.Projectile
      end
    end
    if (type(resolvedProj) ~= "string" or resolvedProj == "") and type(g) == "table"
      and type(g.WeaponData) == "table" and type(g.WeaponData[weaponName]) == "table"
      and type(g.WeaponData[weaponName].Projectile) == "string" then
      resolvedProj = g.WeaponData[weaponName].Projectile
    end
    resolvedProj = resolvedProj or weaponName
  end

  -- 1. Live engine C-11 ProjectileProperty (already includes applied hammer PropertyChanges).
  if type(g) == "table" and type(g.GetProjectileProperty) == "function" and type(hero) == "table" and hero.ObjectId then
    local okP, val = pcall(g.GetProjectileProperty, { Id = hero.ObjectId, WeaponName = resolvedProj, Property = "Damage" })
    if okP and type(val) == "number" and val > 0 then
      return val
    end
    if weaponName and weaponName ~= resolvedProj then
      local okW, valW = pcall(g.GetProjectileProperty, { Id = hero.ObjectId, WeaponName = weaponName, Property = "Damage" })
      if okW and type(valW) == "number" and valW > 0 then
        return valW
      end
    end
  end

  -- 2. Direct per-seat C-11 ProjectileProperty override in Adjudicate.
  if adjSeat and type(adjSeat.projectileProps) == "table"
    and type(adjSeat.projectileProps[resolvedProj]) == "table"
    and type(adjSeat.projectileProps[resolvedProj].Damage) == "number" then
    return adjSeat.projectileProps[resolvedProj].Damage
  end

  -- 3. Static base damage from SJSON / retail ProjectileData / WeaponData / built-in defaults.
  local dmg = (type(staticBase) == "number" and staticBase > 0) and staticBase or nil
  if not dmg and sjson and type(sjson.getProjectile) == "function" and type(resolvedProj) == "string" then
    local pdef = sjson:getProjectile(resolvedProj)
    if type(pdef) == "table" and type(pdef.Damage) == "number" and pdef.Damage > 0 then
      dmg = pdef.Damage
    end
  end
  if not dmg and type(g) == "table" then
    local pd = type(g.ProjectileData) == "table" and g.ProjectileData[resolvedProj] or nil
    if type(pd) == "table" and type(pd.Damage) == "number" and pd.Damage > 0 then
      dmg = pd.Damage
    else
      local wd = type(g.WeaponData) == "table" and g.WeaponData[weaponName] or nil
      if type(wd) == "table" and type(wd.Damage) == "number" and wd.Damage > 0 then
        dmg = wd.Damage
      end
    end
  end
  if not dmg then
    dmg = DEFAULT_WEAPON_DAMAGE[resolvedProj] or DEFAULT_WEAPON_DAMAGE[weaponName] or 0
  end

  -- 4. Apply live hero H-10 hammer/trait modifiers (deduplicated across Traits & TraitDictionary).
  local traits = collectUniqueTraits(hero, adjSeat)
  for i = 1, #traits do
    local tr = traits[i]
    local tName = tr.Name or tr.name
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
      if type(rule.damageSet) == "number" then dmg = rule.damageSet end
      if type(rule.damageAdd) == "number" then dmg = dmg + rule.damageAdd end
      if type(rule.damageMul) == "number" then dmg = dmg * rule.damageMul end
    end
    local changes = tr.PropertyChanges or tr.propertyChanges
    if type(changes) == "table" then
      for j = 1, #changes do
        local ch = changes[j]
        if type(ch) == "table" and ch.ProjectileProperty == "Damage"
          and (ch.ProjectileName == nil or ch.ProjectileName == resolvedProj) then
          local val = tonumber(ch.ChangeValue) or 0
          if ch.ChangeType == "Add" then dmg = dmg + val
          elseif ch.ChangeType == "Multiply" then dmg = dmg * val
          else dmg = val end
        end
      end
    end
  end

  return math.max(0, dmg)
end

-- D137 W7-A (Opus Blocker P-1 / Major P-2 / Astra Blocker #3): Resolve all direct
-- projectiles belonging to `weaponName` across retail `rom.game.WeaponData` (including
-- Projectile, Projectiles, SecondaryProjectile, and chained ComboWeapon) and SJSON.
function Game:ResolveWeaponProjectiles(weaponName, sjson)
  local list, seen = {}, {}
  local visited = {}
  local g = type(rom) == "table" and rom.game or nil

  local function addProj(p)
    if type(p) == "string" and p ~= "" and p ~= "null" and not seen[p] then
      seen[p] = true
      list[#list + 1] = p
    end
  end

  local function visit(wName)
    if type(wName) ~= "string" or wName == "" or visited[wName] then return end
    visited[wName] = true
    if type(g) == "table" and type(g.WeaponData) == "table" then
      local wd = g.WeaponData[wName]
      if type(wd) == "table" then
        addProj(wd.Projectile)
        addProj(wd.SecondaryProjectile)
        if type(wd.Projectiles) == "table" then
          for i = 1, #wd.Projectiles do addProj(wd.Projectiles[i]) end
          for k, v in pairs(wd.Projectiles) do
            if type(k) == "string" and v then addProj(k) end
          end
        end
        if type(wd.AIData) == "table" then
          addProj(wd.AIData.ProjectileName)
        end
        if type(wd.ComboWeapon) == "string" then
          visit(wd.ComboWeapon)
        end
      end
    end
    if sjson then
      if type(sjson.getWeaponProjectiles) == "function" then
        local projs = sjson:getWeaponProjectiles(wName)
        if type(projs) == "table" then
          for i = 1, #projs do addProj(projs[i]) end
        end
      elseif type(sjson.getWeapon) == "function" then
        local sw = sjson:getWeapon(wName)
        if type(sw) == "table" then
          addProj(sw.Projectile)
          addProj(sw.SecondaryProjectile)
          if type(sw.Projectiles) == "table" then
            for i = 1, #sw.Projectiles do addProj(sw.Projectiles[i]) end
          end
          if type(sw.ComboWeapon) == "string" then
            visit(sw.ComboWeapon)
          end
        end
      end
    end
  end

  visit(weaponName)
  return list
end

-- D137 W6-A / W7-A (Opus Blocker M-1, Minor P-3, Astra Blocker #2):
-- Authoritative enemy attack / projectile base damage lookup across live engine
-- properties, retail Lua data tables, and SJSON definitions.
--   * Distinguishes explicit numeric `0` (e.g. CorruptedShadeLVacuum Damage=0) from `nil`.
--   * For melee/AOE (`projKey == nil`), prioritizes the authoritative enemy's own live
--     weapon / EnemyData definition over the client-supplied `E_HURT.weaponName`, falling
--     back to `weaponName` only when the enemy carries no authoritative weapon/damage data.
--   * For authority-observed projectiles (`projKey ~= nil`), resolves the projectile first.
-- Returns a non-negative number (`>= 0`) when found, or `nil` when genuinely undefined.
local function validNonNegNumber(v)
  local n = tonumber(v)
  if n ~= nil and n == n and n >= 0 then
    return n
  end
  return nil
end

local function listContainsString(tbl, needle)
  if type(tbl) ~= "table" or type(needle) ~= "string" or needle == "" then return false end
  for i = 1, #tbl do
    if tbl[i] == needle then return true end
  end
  return tbl[needle] == true
end

local function addWeaponAndProjCandidates(list, seen, g, sjson, name)
  if type(name) ~= "string" or name == "" then return end
  local function push(s)
    if type(s) == "string" and s ~= "" and s ~= "null" and not seen[s] then
      seen[s] = true
      list[#list + 1] = s
    end
  end
  if type(g) == "table" and type(g.WeaponData) == "table" and type(g.WeaponData[name]) == "table" then
    local wd = g.WeaponData[name]
    push(wd.Projectile)
    if type(wd.AIData) == "table" then
      push(wd.AIData.ProjectileName)
    end
  end
  if sjson and type(sjson.getWeapon) == "function" then
    local sw = sjson:getWeapon(name)
    if type(sw) == "table" then
      push(sw.Projectile)
    end
  end
  push(name)
end

local function lookupCandidateDamage(g, enemyId, candidates, sjson)
  if #candidates == 0 then return nil end

  -- Resolve candidate-by-candidate in strict priority order so a higher-priority
  -- live CurrentWeapon in WeaponData beats a lower-priority EnemyData default in ProjectileData.
  for i = 1, #candidates do
    local name = candidates[i]
    if type(g) == "table" then
      if type(g.GetProjectileProperty) == "function" and type(enemyId) == "number" then
        local okP, val = pcall(g.GetProjectileProperty, { Id = enemyId, WeaponName = name, Property = "Damage" })
        if okP then
          local d = validNonNegNumber(val)
          if d ~= nil then return d end
        end
      end
      if type(g.GetProjectileDataValue) == "function" then
        local okD, val = pcall(g.GetProjectileDataValue, { Name = name, Property = "Damage" })
        if okD then
          local d = validNonNegNumber(val)
          if d ~= nil then return d end
        end
      end
      if type(g.ProjectileData) == "table" then
        local pd = g.ProjectileData[name]
        if type(pd) == "table" then
          local d = validNonNegNumber(pd.Damage)
          if d == nil then d = validNonNegNumber(pd.DamageAmount) end
          if d ~= nil then return d end
        end
      end
      if type(g.WeaponData) == "table" then
        local wd = g.WeaponData[name]
        if type(wd) == "table" then
          local d = validNonNegNumber(wd.Damage)
          if d == nil then d = validNonNegNumber(wd.DamageAmount) end
          if d ~= nil then return d end
          local linked = wd.Projectile or (type(wd.AIData) == "table" and wd.AIData.ProjectileName) or nil
          if type(linked) == "string" and type(g.ProjectileData) == "table" and type(g.ProjectileData[linked]) == "table" then
            local ld = validNonNegNumber(g.ProjectileData[linked].Damage)
            if ld == nil then ld = validNonNegNumber(g.ProjectileData[linked].DamageAmount) end
            if ld ~= nil then return ld end
          end
        end
      end
    end
    if sjson then
      if type(sjson.getProjectile) == "function" then
        local pdef = sjson:getProjectile(name)
        if type(pdef) == "table" then
          local d = validNonNegNumber(pdef.Damage)
          if d ~= nil then return d end
        end
      end
      if type(sjson.getWeapon) == "function" then
        local wdef = sjson:getWeapon(name)
        if type(wdef) == "table" then
          local d = validNonNegNumber(wdef.Damage)
          if d ~= nil then return d end
        end
      end
    end
  end

  return nil
end

function Game:GetEnemyAttackBaseDamage(sourceKey, weaponName, projKey, sjson, authWeaponHint)
  local g = type(rom) == "table" and rom.game or nil
  local enemy = findEnemyByKey(g, sourceKey)
  local enemyId = (type(enemy) == "table" and enemy.ObjectId) or resolveNumericId(sourceKey)
  local ed = (type(g) == "table" and type(g.EnemyData) == "table"
    and type(enemy) == "table" and type(enemy.Name) == "string")
    and g.EnemyData[enemy.Name] or nil

  -- Group P: authoritative spawned projectile name (only when projKey ~= nil).
  if projKey ~= nil then
    local projCands, projSeen = {}, {}
    addWeaponAndProjCandidates(projCands, projSeen, g, sjson, weaponName)
    if type(projKey) == "string" and projKey ~= ""
      and not projKey:match("^%d+:p%d+$") and not projKey:match("^%d+$") then
      addWeaponAndProjCandidates(projCands, projSeen, g, sjson, projKey)
    end
    local pDmg = lookupCandidateDamage(g, enemyId, projCands, sjson)
    if pDmg ~= nil then return pDmg end
  end

  -- Group A: authoritative enemy's own live weapon / DefaultAIData / WeaponOptions / EnemyData.
  local authCands, authSeen = {}, {}
  local hasLiveWeapon = false
  if type(authWeaponHint) == "string" and authWeaponHint ~= "" then
    hasLiveWeapon = true
    addWeaponAndProjCandidates(authCands, authSeen, g, sjson, authWeaponHint)
  end
  if type(enemy) == "table" then
    if type(enemy.CurrentWeapon) == "string" and enemy.CurrentWeapon ~= "" then
      hasLiveWeapon = true
      addWeaponAndProjCandidates(authCands, authSeen, g, sjson, enemy.CurrentWeapon)
    end
    if type(enemy.ActiveWeapon) == "string" and enemy.ActiveWeapon ~= "" then
      hasLiveWeapon = true
      addWeaponAndProjCandidates(authCands, authSeen, g, sjson, enemy.ActiveWeapon)
    end
    addWeaponAndProjCandidates(authCands, authSeen, g, sjson, enemy.WeaponName)
    addWeaponAndProjCandidates(authCands, authSeen, g, sjson, enemy.DefaultWeapon)
    if type(enemy.DefaultAIData) == "table" then
      addWeaponAndProjCandidates(authCands, authSeen, g, sjson, enemy.DefaultAIData.WeaponName)
      addWeaponAndProjCandidates(authCands, authSeen, g, sjson, enemy.DefaultAIData.ProjectileName)
    end
    if type(enemy.WeaponOptions) == "table" then
      if not hasLiveWeapon and listContainsString(enemy.WeaponOptions, weaponName) then
        addWeaponAndProjCandidates(authCands, authSeen, g, sjson, weaponName)
      end
      if type(enemy.WeaponOptions[1]) == "string" then
        addWeaponAndProjCandidates(authCands, authSeen, g, sjson, enemy.WeaponOptions[1])
      end
    end
  end
  if type(ed) == "table" then
    addWeaponAndProjCandidates(authCands, authSeen, g, sjson, ed.WeaponName)
    addWeaponAndProjCandidates(authCands, authSeen, g, sjson, ed.DefaultWeapon)
    if type(ed.DefaultAIData) == "table" then
      addWeaponAndProjCandidates(authCands, authSeen, g, sjson, ed.DefaultAIData.WeaponName)
      addWeaponAndProjCandidates(authCands, authSeen, g, sjson, ed.DefaultAIData.ProjectileName)
    end
    if type(ed.WeaponOptions) == "table" then
      if not hasLiveWeapon and listContainsString(ed.WeaponOptions, weaponName) then
        addWeaponAndProjCandidates(authCands, authSeen, g, sjson, weaponName)
      end
      if type(ed.WeaponOptions[1]) == "string" then
        addWeaponAndProjCandidates(authCands, authSeen, g, sjson, ed.WeaponOptions[1])
      end
    end
  end

  local authDmg = lookupCandidateDamage(g, enemyId, authCands, sjson)
  if authDmg ~= nil then return authDmg end

  if type(ed) == "table" then
    if type(ed.WeaponData) == "table" then
      for i = 1, #authCands do
        local ewd = ed.WeaponData[authCands[i]]
        if type(ewd) == "table" then
          local d = validNonNegNumber(ewd.Damage)
          if d == nil then d = validNonNegNumber(ewd.DamageAmount) end
          if d ~= nil then return d end
        end
      end
      if not hasLiveWeapon and type(weaponName) == "string" and type(ed.WeaponData[weaponName]) == "table" then
        local ewd = ed.WeaponData[weaponName]
        local d = validNonNegNumber(ewd.Damage)
        if d == nil then d = validNonNegNumber(ewd.DamageAmount) end
        if d ~= nil then return d end
      end
    end
    local d = validNonNegNumber(ed.Damage)
    if d == nil and type(ed.DefaultAIData) == "table" then
      d = validNonNegNumber(ed.DefaultAIData.Damage)
    end
    if d ~= nil then return d end
  end

  -- Group C: fallback to `weaponName` only when authoritative enemy has no specific weapon/damage data.
  if projKey == nil and type(weaponName) == "string" and weaponName ~= "" then
    local clientCands, clientSeen = {}, {}
    addWeaponAndProjCandidates(clientCands, clientSeen, g, sjson, weaponName)
    local cDmg = lookupCandidateDamage(g, enemyId, clientCands, sjson)
    if cDmg ~= nil then return cDmg end
  end

  return nil
end

-- D137 W4-B1 (Astra #2 / Opus F-3): Apply adjudicated E_HIT damage to real enemy HP
-- through retail `Damage(target, triggerArgs)` (with full provenance fields).
-- D137 W6-A (Opus Major M-3): When Adjudicate already applied LifetimeNonExMultiplier
-- (e.g. LobLifetimeDamageTrait 1.5x) into `ev.damage`, zero `fullArgs.LifetimeFraction`
-- so retail `CalculateDamageMultipliers` (CombatLogic.lua:813-815) never multiplies a
-- second time (1.5x stays strictly 1.5x, NEVER 2.25x).
function Game:ApplyAdjudicatedEnemyDamage(ev)
  if type(ev) ~= "table" then return false, "invalid_ev" end
  local g = type(rom) == "table" and rom.game or nil
  local target = findEnemyByKey(g, ev.targetKey)
  if not target then return false, "enemy_not_found" end

  local attacker = ev.seat and type(self.SeatHero) == "function" and self:SeatHero(ev.seat) or nil
  local srcArgs = type(ev.triggerArgs) == "table" and ev.triggerArgs or {}
  local fullArgs = {}
  for k, v in pairs(srcArgs) do fullArgs[k] = v end
  local lifeAlreadyApplied = (ev.lifetimeMultiplierApplied == true) or (srcArgs.LifetimeMultiplierApplied == true)
  fullArgs.DamageAmount = tonumber(ev.damage) or tonumber(fullArgs.DamageAmount) or 0
  fullArgs.SourceProjectile = fullArgs.SourceProjectile or fullArgs.WeaponName
  fullArgs.ProjectileVolley = fullArgs.ProjectileVolley or 0
  fullArgs.DistanceSquared = fullArgs.DistanceSquared or 0
  fullArgs.LifetimeFraction = lifeAlreadyApplied and 0 or (fullArgs.LifetimeFraction or 0)
  fullArgs.SourceWeapon = fullArgs.SourceWeapon or fullArgs.WeaponName
  fullArgs.AttackerTable = attacker
  fullArgs.AttackerId = attacker and attacker.ObjectId or nil
  fullArgs.AttackerName = (attacker and attacker.Name) or "_PlayerUnit"
  fullArgs.H2TAdjudicated = true

  self.adjudicatedEnemyDamages = (self.adjudicatedEnemyDamages or 0) + 1
  if type(g) == "table" and type(g.Damage) == "function" then
    runInSeatContext(self, ev.seat, g.Damage, target, fullArgs)
  else
    target.Health = math.max(0, (tonumber(target.Health) or 0) - fullArgs.DamageAmount)
    if target.Health <= 0 then
      target.IsDead = true
      if type(g) == "table" and type(g.Kill) == "function" then
        pcall(g.Kill, target, fullArgs)
      end
    end
  end
  return true, target.Health
end

-- D137 W5-A (Astra Blocker #1): Apply adjudicated E_HURT damage ONCE to a seat's
-- real hero through retail `Damage(hero, fullArgs)` inside `adjudicate:withAuthorityDamage`
-- so HealthBuffer (shield), Health deduction, DamageHero, CheckLastStand & Kill all
-- execute with full retail fidelity. Falls back to manual shield/HP/LastStand/Kill
-- ONLY when `g.Damage` does not exist (NEVER skips `Damage` to call `DamageHero` directly!).
function Game:ApplyAdjudicatedHeroDamage(ev)
  if type(ev) ~= "table" then return false, "invalid_ev" end
  local g = type(rom) == "table" and rom.game or nil
  local seat = ev.seat
  local hero = seat and type(self.SeatHero) == "function" and self:SeatHero(seat) or nil
  local dmg = math.max(0, tonumber(ev.damage) or 0)
  local st = ev.seatState

  if type(hero) ~= "table" then
    if type(st) == "table" then
      st.health = math.max(0, (tonumber(st.health) or 0) - dmg)
      if st.health <= 0 then st.alive = false; st.downed = true end
    end
    return false, "no_seat_hero"
  end

  local msg = type(ev.msg) == "table" and ev.msg or {}
  local attacker = findEnemyByKey(g, msg.sourceKey)
  local fullArgs = {
    DamageAmount = dmg,
    SourceWeapon = msg.weaponName or "EnemyAttack",
    DamageSourceName = msg.weaponName or "EnemyAttack",
    SourceProjectile = msg.projKey ~= nil and tostring(msg.projKey) or nil,
    AttackerTable = attacker,
    AttackerId = (attacker and attacker.ObjectId) or resolveNumericId(msg.sourceKey),
    AttackerName = (attacker and attacker.Name) or msg.weaponName or "EnemyAttack",
    H2TAdjudicated = true,
    H2TAdjudicatedSeat = seat,
  }

  local function applyOnce()
    if type(g) == "table" and type(g.Damage) == "function" then
      local function invokeHeroDamage()
        if type(g.CurrentRun) == "table" and g.CurrentRun.Hero ~= hero then
          local prevHero = g.CurrentRun.Hero
          g.CurrentRun.Hero = hero
          local okCall, errCall = pcall(g.Damage, hero, fullArgs)
          g.CurrentRun.Hero = prevHero
          if not okCall then error(errCall, 0) end
        else
          g.Damage(hero, fullArgs)
        end
      end
      if seat ~= nil and AuthSink.canAct(self, seat) then
        AuthSink.withSeat(self, seat, invokeHeroDamage)
      else
        invokeHeroDamage()
      end
    else
      local rem = dmg
      if type(hero.HealthBuffer) == "number" and hero.HealthBuffer > 0 then
        local absorbed = math.min(hero.HealthBuffer, rem)
        hero.HealthBuffer = hero.HealthBuffer - absorbed
        rem = rem - absorbed
      end
      hero.Health = math.max(0, (tonumber(hero.Health) or 0) - rem)
      if hero.Health <= 0 then
        local saved = false
        if type(g) == "table" and type(g.CheckLastStand) == "function" then
          local okLs, resLs = pcall(runInSeatContext, self, seat, g.CheckLastStand, hero, fullArgs)
          if okLs and resLs then saved = true end
        end
        if not saved then
          if type(g) == "table" and type(g.Kill) == "function" then
            pcall(runInSeatContext, self, seat, g.Kill, hero, { Killed = true, AttackerName = fullArgs.SourceWeapon })
          else
            hero.IsDead = true
          end
        end
      end
    end
  end

  self.adjudicatedHeroDamages = (self.adjudicatedHeroDamages or 0) + 1
  if self.adjudicate and type(self.adjudicate.withAuthorityDamage) == "function" and seat ~= nil then
    self.adjudicate:withAuthorityDamage(seat, applyOnce)
  else
    applyOnce()
  end

  if type(st) == "table" then
    if type(hero.Health) == "number" then st.health = hero.Health end
    if type(hero.MaxHealth) == "number" then st.maxHealth = hero.MaxHealth end
    local isDown = type(self.SeatIsDown) == "function" and self:SeatIsDown(seat) == true
    st.downed = isDown or (hero.Health ~= nil and hero.Health <= 0 and hero.IsDead ~= true)
    st.alive = (hero.IsDead ~= true) and (not isDown) and ((hero.Health or 0) > 0)
  end
  return true, hero.Health
end

-- D137 W4-B1/W5-A (Astra #2 / Opus F-3): Destroy a non-piercing enemy projectile upon
-- first legal E_HURT via engine `ExpireProjectiles`, resolving room wire keys to native IDs.
function Game:DestroyAdjudicatedProjectile(projKey, seat, nowTick)
  local g = type(rom) == "table" and rom.game or nil
  self.expiredAdjudicatedProjectiles = (self.expiredAdjudicatedProjectiles or 0) + 1
  if type(g) ~= "table" or type(g.ExpireProjectiles) ~= "function" then
    return false
  end
  local id = nil
  if type(projKey) == "string" then
    local okWv, WorldView = pcall(import, "hack/world_view.lua")
    if okWv and type(WorldView) == "table" and type(WorldView.resolveNativeProjectileId) == "function" then
      id = WorldView.resolveNativeProjectileId(self, projKey)
    end
  end
  if id == nil then
    id = resolveNumericId(projKey)
  end
  local args = id ~= nil and { ProjectileId = id, Id = id } or { Name = tostring(projKey), ProjectileKey = tostring(projKey) }
  local ok = pcall(g.ExpireProjectiles, args)
  return ok
end

-- D137 W5-A (Astra Major #11) + Empirically Verified Real Hades II Collision Probe:
-- `InvisibleTarget` has zero collision footprint so `IsLocationBlocked({ Id = InvisibleTarget })`
-- always returns false on walls. Real Hades2.exe enforces wall/cliff boundaries via TWO oracles
-- verified empirically on F_Opening01:
--   1. `HasLineOfSight({ Id = heroId, DestinationId = probeId, StopsUnits = true, CheckUnits = false })`
--      (continuous engine raycast from hero's current valid position to target (x, y)).
--   2. Real hero footprint test: `IsLocationBlocked({ Id = heroId, CheckUnits = false })` at (x, y)
--      (teleport heroId -> check -> restore in the same headless authority frame with H2TPoseStep=true).
function Game:IsLocationBlocked(x, y, seat)
  local g = type(rom) == "table" and rom.game or nil
  if type(g) ~= "table" or type(g.IsLocationBlocked) ~= "function" then
    return false
  end
  if not (type(x) == "number" and x == x and type(y) == "number" and y == y) then
    return false
  end
  local heroId
  if seat ~= nil and type(self.SeatHero) == "function" then
    local sh = self:SeatHero(seat)
    if type(sh) == "table" and type(sh.ObjectId) == "number" and sh.ObjectId > 0 then
      heroId = sh.ObjectId
    end
  end
  if not heroId and type(self.StockHero) == "function" then
    local sh = self:StockHero()
    if type(sh) == "table" and type(sh.ObjectId) == "number" and sh.ObjectId > 0 then
      heroId = sh.ObjectId
    end
  end
  if not heroId and type(g.CurrentRun) == "table" and type(g.CurrentRun.Hero) == "table" then
    local hid = g.CurrentRun.Hero.ObjectId
    if type(hid) == "number" and hid > 0 then heroId = hid end
  end

  if heroId and type(g.Teleport) == "function" and type(g.GetLocation) == "function" then
    local okLoc, curLoc = pcall(g.GetLocation, { Id = heroId })
    if okLoc and type(curLoc) == "table" and type(curLoc.X) == "number" and type(curLoc.Y) == "number" then
      local prevStep = self._h2tPoseStepActive
      self._h2tPoseStepActive = true
      -- 1. Continuous wall raycast via reusable InvisibleTarget probe (when starting on valid floor)
      if type(g.HasLineOfSight) == "function" and type(g.SpawnObstacle) == "function" and type(g.IdExists) == "function" then
        local okStart, startBlk = pcall(g.IsLocationBlocked, { Id = heroId, CheckUnits = false })
        if not (okStart and startBlk == true) then
          local probeId = self._collisionProbeId
          if type(probeId) ~= "number" or probeId <= 0 then
            probeId = nil
          else
            local okEx, ex = pcall(g.IdExists, { Id = probeId })
            if not (okEx and ex == true) then probeId = nil end
          end
          if not probeId then
            local okSp, spawned = pcall(g.SpawnObstacle, {
              Name = "InvisibleTarget",
              LocationX = x,
              LocationY = y,
              Group = "Scripting",
            })
            if okSp and type(spawned) == "number" and spawned > 0 then
              probeId = spawned
              self._collisionProbeId = probeId
            end
          else
            pcall(g.Teleport, { Id = probeId, OffsetX = x, OffsetY = y, H2TPoseStep = true })
          end
          if probeId then
            local okLos, los = pcall(g.HasLineOfSight, {
              Id = heroId,
              DestinationId = probeId,
              StopsUnits = true,
              CheckUnits = false,
            })
            if okLos and los == false then
              self._h2tPoseStepActive = prevStep
              return true
            end
          end
        end
      end
      -- 2. Exact collision-polygon check using the real hero unit footprint (restored immediately)
      pcall(g.Teleport, { Id = heroId, OffsetX = x, OffsetY = y, H2TPoseStep = true })
      local okBlk, blk = pcall(g.IsLocationBlocked, { Id = heroId, CheckUnits = false })
      pcall(g.Teleport, { Id = heroId, OffsetX = curLoc.X, OffsetY = curLoc.Y, H2TPoseStep = true })
      self._h2tPoseStepActive = prevStep
      return okBlk and blk == true
    end
  end
  local okFb, blkFb = pcall(g.IsLocationBlocked, { Location = { X = x, Y = y }, CheckUnits = false })
  return okFb and blkFb == true
end

-- Samples live Leaf-1 peripherals strictly through Layer-1 Phi (client only).
function Game:SampleIntent(adapter, opts)
  local g = rom and rom.game
  if type(g) ~= "table" then return Phi.empty() end
  local heroId = self:HeroId()
  local heroPose = nil
  if heroId and type(self.location) == "function" then
    local hx, hy = self:location(heroId)
    if Phi.finite(hx) and Phi.finite(hy) then
      heroPose = { x = hx, y = hy }
    end
  end
  local callOpts = {}
  if type(opts) == "table" then
    for k, v in pairs(opts) do callOpts[k] = v end
  end
  callOpts.heroId = heroId
  return Phi.sampleHardware(adapter, g, heroPose, callOpts)
end

-- Pure unit facing setter (replaces legacy hack/aim.lua Aim.face without touching UseMouse).
function Game:FaceUnit(id, angle)
  local g = rom and rom.game
  if type(g) ~= "table" or type(id) ~= "number" or not Phi.finite(angle) then return false end
  self.facingState = self.facingState or { faced = 0, faceFailed = 0 }
  local ok = pcall(function()
    if type(g.SetAngle) == "function" then g.SetAngle({ Id = id, Angle = angle }) end
    if type(g.SetGoalAngle) == "function" then g.SetGoalAngle({ Id = id, Angle = angle, CompleteAngle = true }) end
  end)
  if ok then
    self.facingState.faced = self.facingState.faced + 1
    self.facingState.lastAngle, self.facingState.lastId = angle, id
  else
    self.facingState.faceFailed = self.facingState.faceFailed + 1
  end
  return ok
end

-- Pad-less seat channel classification (binding fact only; no virtual gamepad sampler).
function Game:InputChannel(seat)
  if seat ~= nil and seat == self:StockSeat() then return "stock" end
  local native = rom and rom.data
  if type(native) == "table" and type(native.h2t_guest_owner) == "function" and type(native.h2t_guest_capacity) == "function" then
    return "guest"
  end
  return nil
end

function Game:InputStatus(seat)
  local kind = self:InputChannel(seat)
  if kind == "stock" then
    return self:SeatHero(seat) and "ready" or "waiting for room"
  end
  local state = self.guestInputs and self.guestInputs[seat]
  return state and (state.reason or "pending") or (kind and "awaiting room owner" or "unsupported")
end

function Game:UpdateInputOwner()
  if self.session and Session.isAuthority(self.session) then
    self:RefreshSeatContext()
    if type(self.UpdateGuestSeats) == "function" then
      self:UpdateGuestSeats(rom and rom.data or nil)
    end
  end
end

-- Unified seat input lock registry (B13): every authority lock source in
-- priority order (`first` selects the highest-priority active source, else the
-- alphabetically first stock reason). Each entry returns nil when inactive, or
-- { reasons = { [name] = true|tag }, stop = bool?, move = bool?, channels = table? }.
Part.LOCK_SOURCES = {
  {
    name = "talk",
    check = function(self, seat)
      if type(self.TalkBlocks) == "function" and self:TalkBlocks(seat) then
        return { reasons = { talk = true }, stop = true }
      end
    end,
  },
  {
    name = "cutsceneBarrier",
    check = function(self, seat)
      if type(self.CutsceneBarrierBlocks) == "function" and self:CutsceneBarrierBlocks(seat) then
        return { reasons = { cutsceneBarrier = true }, stop = true }
      end
    end,
  },
  {
    name = "flashback",
    check = function(self, seat)
      if type(self.FlashbackHolds) == "function" and self:FlashbackHolds(seat) then
        return { reasons = { flashback = true }, stop = true }
      end
    end,
  },
  {
    name = "cutscene",
    check = function(self)
      if type(self.CutsceneBlock) == "function" then
        local frozen, by = self:CutsceneBlock()
        if frozen then
          return { reasons = { cutscene = by and (by.seat .. ":" .. tostring(by.name)) or true }, stop = true }
        end
      end
    end,
  },
  {
    name = "seatNav",
    check = function(self, seat)
      if type(self.SeatNavBlocks) == "function" and self:SeatNavBlocks(seat) then
        return { reasons = { seatNav = true }, stop = true }
      end
    end,
  },
  {
    name = "stock",
    check = function(self, seat)
      if type(self.SeatStockBlocks) == "function" then
        return self:SeatStockBlocks(seat)
      end
    end,
  },
}

-- Per-seat input block state (audit B #5, B13).
function Game:SeatInputBlock(seat)
  local reasons, stop, move, buttons, first
  for _, src in ipairs(Part.LOCK_SOURCES) do
    local res = src.check(self, seat)
    if type(res) == "table" and type(res.reasons) == "table" then
      reasons = reasons or {}
      for name, value in pairs(res.reasons) do reasons[name] = value end
      if res.stop then stop = true end
      if res.move then move = true end
      if res.buttons then
        buttons = buttons or {}
        for ctrl, flag in pairs(res.buttons) do buttons[ctrl] = flag end
      end
      if not first and src.name ~= "stock" then first = src.name end
    end
  end
  if not reasons then return nil end
  if not first then
    for name in pairs(reasons) do if not first or name < first then first = name end end
  end
  return {
    reasons = reasons,
    stop = stop or nil,
    move = (stop or move) or nil,
    buttons = not stop and buttons or nil,
    first = first,
  }
end

-- Maps stock retail control lock names to semantic D137 hold channels & action kinds.
local BLOCK_TO_CHANNEL = {
  Attack1 = "cast",
  Use = "use",
  Rush = "sprint",
  Shout = "hex",
}

local BLOCK_TO_ACTION_SLOT = {
  Attack1 = "cast",
  Attack2 = "primary",
  Attack3 = "special",
  Shout = "hex",
}

-- Applies a seat block to a canonical Layer-1 Intent without hardware bitmasks.
function Part.blockIntent(block, intent)
  intent = intent or Phi.empty()
  if type(block) ~= "table" then return intent end
  if block.stop then
    local neutral = Phi.empty()
    neutral.aimAngle = intent.aimAngle
    neutral.aimPoint = intent.aimPoint
    return neutral
  end
  local out = {
    move = block.move and { x = 0, y = 0 } or { x = intent.move.x, y = intent.move.y },
    aimAngle = intent.aimAngle,
    aimPoint = intent.aimPoint,
    markedTargetKeys = intent.markedTargetKeys,
    targetStack = intent.targetStack,
    holds = {},
    actions = {},
    sprintTransition = block.move and nil or intent.sprintTransition,
  }
  local blockedChannels = {}
  local blockedSlots = {}
  local dashBlocked = false
  local useBlocked = false
  for ctrl, flag in pairs(block.buttons or {}) do
    if flag then
      if BLOCK_TO_CHANNEL[ctrl] then blockedChannels[BLOCK_TO_CHANNEL[ctrl]] = true end
      if BLOCK_TO_ACTION_SLOT[ctrl] then blockedSlots[BLOCK_TO_ACTION_SLOT[ctrl]] = true end
      if ctrl == "Rush" then dashBlocked = true end
      if ctrl == "Use" then useBlocked = true end
    end
  end
  for _, ch in ipairs(Phi.HOLD_CHANNELS) do
    out.holds[ch] = (not blockedChannels[ch]) and (intent.holds and intent.holds[ch] == true) or false
  end
  for i = 1, #(intent.actions or {}) do
    local act = intent.actions[i]
    local blocked = false
    if act.kind == "dash" and dashBlocked then blocked = true
    elseif act.kind == "interact" and useBlocked then blocked = true
    elseif act.slot and blockedSlots[act.slot] then blocked = true end
    if not blocked then
      out.actions[#out.actions + 1] = act
    end
  end
  return out
end

-- Routes a validated D137 boundary message on the authority side and drives
-- real engine actuators (Teleport / SetAngle / FireWeaponFromUnit / charge / hold).
function Game:RouteBoundary(seat, msg, adjRes)
  if not self.session or not Session.isAuthority(self.session) then
    return false, "requires authority"
  end
  local slot = self.session.slots[seat]
  if not slot or not Session.slotOnline(slot) then
    return false, "seat " .. tostring(seat) .. " is disconnected"
  end
  if type(self.SeatIsDown) == "function" and self:SeatIsDown(seat) then
    return false, "seat " .. tostring(seat) .. " is down"
  end
  if not Messages.validateD137(msg) or msg.env.seat ~= seat then
    return false, "invalid D137 boundary"
  end
  local block = self:SeatInputBlock(seat)
  if block and block.stop and (msg.t == "E_POSE" or msg.t == "E_ATK_FIRE" or msg.t == "E_ATK_CHARGE_START" or msg.t == "E_INTERACT" or msg.t == "E_SHOP_OP") then
    self.seatBlockedInputs = (self.seatBlockedInputs or 0) + 1
    return false, "seat_blocked:" .. tostring(block.first)
  end
  if msg.t == "E_INTERACT" and type(self.HandleInteract) == "function" then
    return self:HandleInteract(seat, msg)
  end
  if msg.t == "E_SHOP_OP" then
    if type(self.HandleShopOp) == "function" then
      return self:HandleShopOp(seat, msg, adjRes)
    end
    return false, "shop_op_unavailable"
  end
  if msg.t == "E_SPELL_CHOOSE" then
    if type(self.HandleSpellChoose) == "function" then
      return self:HandleSpellChoose(seat, msg, adjRes)
    end
    return false, "spell_choose_unavailable"
  end
  if msg.t == "E_TALENT_INVEST" then
    if type(self.HandleTalentInvest) == "function" then
      return self:HandleTalentInvest(seat, msg, adjRes)
    end
    return false, "talent_invest_unavailable"
  end
  if msg.t == "E_HUB_CLAIM" then
    if type(self.HandleHubClaim) == "function" then
      return self:HandleHubClaim(seat, msg, adjRes)
    end
    return false, "hub_claim_unavailable"
  end

  local g = type(rom) == "table" and rom.game or nil
  local hero = type(self.SeatHero) == "function" and self:SeatHero(seat) or nil
  local heroId = type(hero) == "table" and hero.ObjectId or nil
  self.actuatorStats = self.actuatorStats or { teleports = 0, angles = 0, fires = 0, charges = 0, releases = 0, holds = 0 }
  self.seatPoses = self.seatPoses or {}
  self.seatWeaponStates = self.seatWeaponStates or {}
  self.seatHoldChannels = self.seatHoldChannels or {}

  if msg.t == "E_POSE" then
    local prev = self.seatPoses[seat]
    local curX, curY
    if heroId and type(self.location) == "function" then
      curX, curY = self:location(heroId)
    end
    local moved = (curX == nil or curY == nil)
      or (math.abs(msg.x - curX) > 1e-4 or math.abs(msg.y - curY) > 1e-4)
      or (msg.mode ~= nil and msg.mode ~= "idle")
    self.seatPoses[seat] = {
      x = msg.x, y = msg.y, z = msg.z or 0,
      vx = msg.vx or 0, vy = msg.vy or 0, vz = msg.vz or 0,
      angle = msg.aimAngle or 0, mode = msg.mode or "idle",
    }
    if heroId and type(g) == "table" then
      if moved and type(g.Teleport) == "function" then
        local prevStep = self._h2tPoseStepActive
        self._h2tPoseStepActive = true
        local okTp = pcall(g.Teleport, { Id = heroId, OffsetX = msg.x, OffsetY = msg.y, H2TPoseStep = true })
        self._h2tPoseStepActive = prevStep
        if okTp then self.actuatorStats.teleports = self.actuatorStats.teleports + 1 end
      end
      local angleChanged = (prev == nil and (moved or (msg.aimAngle ~= nil and msg.aimAngle ~= 0)))
        or (prev ~= nil and prev.angle ~= msg.aimAngle)
      if angleChanged and type(msg.aimAngle) == "number" and Phi.finite(msg.aimAngle) then
        if self:FaceUnit(heroId, msg.aimAngle) then
          self.actuatorStats.angles = self.actuatorStats.angles + 1
        end
      end
    end
    return true
  end

  if msg.t == "E_AIM_TARGET" then
    if heroId and type(msg.aimAngle) == "number" and Phi.finite(msg.aimAngle) then
      if self:FaceUnit(heroId, msg.aimAngle) then
        self.actuatorStats.angles = self.actuatorStats.angles + 1
      end
    end
    return true
  end

  if msg.t == "E_ATK_FIRE" then
    self.seatWeaponStates[seat] = self.seatWeaponStates[seat] or {}
    self.seatWeaponStates[seat][msg.weaponName] = nil
    if heroId and type(g) == "table" then
      if type(msg.aimAngle) == "number" and Phi.finite(msg.aimAngle) then
        if self:FaceUnit(heroId, msg.aimAngle) then
          self.actuatorStats.angles = self.actuatorStats.angles + 1
        end
      end
      if msg.weaponName == "WeaponBlink" and type(msg.blinkLandingPose) == "table" and type(g.Teleport) == "function" then
        local prevStep = self._h2tPoseStepActive
        self._h2tPoseStepActive = true
        local okTp = pcall(g.Teleport, { Id = heroId, OffsetX = msg.blinkLandingPose.x, OffsetY = msg.blinkLandingPose.y, H2TPoseStep = true })
        self._h2tPoseStepActive = prevStep
        if okTp then self.actuatorStats.teleports = self.actuatorStats.teleports + 1 end
      end
      local fireArgs = {
        Weapon = msg.weaponName,
        Id = heroId,
        Angle = msg.aimAngle or 0,
        AutoEquip = true,
        ClearAllFireRequests = false,
      }
      if type(msg.targetPoint) == "table" then
        fireArgs.DestinationX = msg.targetPoint.x
        fireArgs.DestinationY = msg.targetPoint.y
      end
      local fired, spawned = false, nil
      if type(g.FireWeaponFromUnit) == "function" then
        local okFire, res = pcall(runInSeatContext, self, seat, g.FireWeaponFromUnit, fireArgs)
        if okFire then
          fired, spawned = true, res
        end
      elseif type(g.CreateProjectileFromUnit) == "function" then
        local projName = (type(adjRes) == "table" and adjRes.sourceProjectile) or msg.weaponName
        local okProj, res = pcall(runInSeatContext, self, seat, g.CreateProjectileFromUnit, {
          Name = projName,
          Id = heroId,
          Angle = msg.aimAngle or 0,
        })
        if okProj then
          fired, spawned = true, res
        end
      end
      if fired then
        self.actuatorStats.fires = self.actuatorStats.fires + 1
        self.seatLastFire = self.seatLastFire or {}
        self.seatLastFire[seat] = {
          weaponName = msg.weaponName,
          actionId = msg.actionId,
          fireKey = type(adjRes) == "table" and adjRes.fireKey or nil,
          spawned = spawned,
        }
        -- D137 W7-A: Record the actual spawned projectile name onto the active fire instance
        -- so belongsToFireInstance stays 100% aligned with retail engine spawns.
        local fireKey = type(adjRes) == "table" and adjRes.fireKey or nil
        local spawnedProjName = nil
        if type(spawned) == "table" then
          spawnedProjName = spawned.ProjectileName or spawned.sourceProjectile or spawned.Name or spawned.name
        elseif type(spawned) == "string" and spawned ~= "" then
          spawnedProjName = spawned
        elseif type(spawned) == "number" and type(g.GetName) == "function" then
          local okN, nm = pcall(g.GetName, { Id = spawned })
          if okN and type(nm) == "string" and nm ~= "" and nm ~= "Unit"
            and (type(g.ProjectileData) == "table" and g.ProjectileData[nm] ~= nil) then
            spawnedProjName = nm
          end
        end
        if fireKey and spawnedProjName and self.adjudicate and type(self.adjudicate.recordFireProjectile) == "function" then
          self.adjudicate:recordFireProjectile(fireKey, spawnedProjName)
        end
        -- Register authority-spawned projectile/trap back into Adjudicate when returned.
        if self.adjudicate and type(self.adjudicate.registerProjectileOrTrap) == "function" then
          local projKey = type(spawned) == "number" and spawned
            or (type(spawned) == "table" and (spawned.projKey or spawned.ObjectId or spawned.id))
            or nil
          if projKey ~= nil then
            local effDmg = (type(adjRes) == "table" and type(adjRes.effectiveBaseDamage) == "number")
              and adjRes.effectiveBaseDamage or 10
            self.adjudicate:registerProjectileOrTrap({
              projKey = projKey,
              sourceKey = heroId,
              kind = (type(spawned) == "table" and spawned.kind == "trap") and "trap" or "proj",
              weaponName = spawnedProjName or (type(adjRes) == "table" and adjRes.sourceProjectile) or msg.weaponName,
              damage = effDmg,
              spawnTick = (type(adjRes) == "table" and adjRes.fireTick) or self.adjudicate.simTick,
              nonPiercing = type(spawned) == "table" and spawned.nonPiercing ~= false or true,
            })
          end
        end
      end
    end
    return true
  end

  if msg.t == "E_ATK_CHARGE_START" then
    self.seatWeaponStates[seat] = self.seatWeaponStates[seat] or {}
    self.seatWeaponStates[seat][msg.weaponName] = {
      charging = true,
      stage = msg.chargeStage or 0,
      actionId = msg.actionId,
    }
    self.actuatorStats.charges = self.actuatorStats.charges + 1
    if heroId and type(g) == "table" then
      if type(msg.aimAngle) == "number" and Phi.finite(msg.aimAngle) then
        if self:FaceUnit(heroId, msg.aimAngle) then
          self.actuatorStats.angles = self.actuatorStats.angles + 1
        end
      end
      if type(g.OnWeaponChargeStart) == "function" then
        pcall(runInSeatContext, self, seat, g.OnWeaponChargeStart, hero, msg.weaponName, msg.chargeStage or 0)
      end
    end
    return true
  end

  if msg.t == "E_ATK_CHARGE_STAGE" then
    self.seatWeaponStates[seat] = self.seatWeaponStates[seat] or {}
    local ws = self.seatWeaponStates[seat][msg.weaponName] or { charging = true, actionId = msg.actionId }
    ws.stage = msg.chargeStage or ws.stage or 0
    ws.chargeValue = msg.chargeValue or ws.chargeValue or 0
    self.seatWeaponStates[seat][msg.weaponName] = ws
    if heroId and type(g) == "table" and type(g.OnWeaponChargeStage) == "function" then
      pcall(runInSeatContext, self, seat, g.OnWeaponChargeStage, hero, msg.weaponName, ws.stage, ws.chargeValue)
    end
    return true
  end

  if msg.t == "E_ATK_CHARGE_CANCEL" or msg.t == "E_ATK_RELEASE" then
    self.seatWeaponStates[seat] = self.seatWeaponStates[seat] or {}
    self.seatWeaponStates[seat][msg.weaponName] = nil
    self.actuatorStats.releases = self.actuatorStats.releases + 1
    if heroId and type(g) == "table" then
      if msg.t == "E_ATK_RELEASE" and type(g.OnWeaponRelease) == "function" then
        pcall(runInSeatContext, self, seat, g.OnWeaponRelease, hero, msg.weaponName)
      elseif type(g.EndWeaponCharge) == "function" then
        pcall(runInSeatContext, self, seat, g.EndWeaponCharge, hero, msg.weaponName, msg.t == "E_ATK_CHARGE_CANCEL")
      end
    end
    return true
  end

  if msg.t == "E_ATK_LOCOMOTION_END" then
    if heroId and type(g) == "table" then
      if type(msg.endPose) == "table" and type(g.Teleport) == "function" then
        local okTp = pcall(g.Teleport, { Id = heroId, OffsetX = msg.endPose.x, OffsetY = msg.endPose.y })
        if okTp then self.actuatorStats.teleports = self.actuatorStats.teleports + 1 end
      end
      if msg.canceled and type(g.Stop) == "function" then
        pcall(g.Stop, { Id = heroId })
      end
    end
    return true
  end

  if msg.t == "E_HOLD" then
    self.seatHoldChannels[seat] = self.seatHoldChannels[seat] or {}
    self.seatHoldChannels[seat][msg.channel] = msg.pressed == true
    self.actuatorStats.holds = self.actuatorStats.holds + 1
    if heroId and type(g) == "table" then
      if msg.channel == "sprint" and msg.pressed == false and type(g.EndAutoSprint) == "function" then
        pcall(runInSeatContext, self, seat, g.EndAutoSprint, { Halt = true, EndWeapon = false })
      end
      if type(g.OnHoldChannelChanged) == "function" then
        pcall(runInSeatContext, self, seat, g.OnHoldChannelChanged, hero, msg.channel, msg.pressed == true, msg.reason)
      end
    end
    return true
  end

  return true
end

-- Status row: blocked seats and neutral boundary count.
function Game:SeatInputBlockLine()
  local parts = {}
  local seats = {}
  for seat in pairs(self.session and self.session.slots or {}) do seats[#seats + 1] = seat end
  table.sort(seats)
  for _, seat in ipairs(seats) do
    local block = self:SeatInputBlock(seat)
    if block then
      local names = {}
      for name in pairs(block.reasons) do names[#names + 1] = name end
      table.sort(names)
      parts[#parts + 1] = seat .. ":" .. table.concat(names, "+")
    end
  end
  return ("seatInputBlock %s neutralInputs=%d"):format(#parts > 0 and table.concat(parts, ",") or "none",
    self.seatBlockedInputs or 0)
end

return Part
