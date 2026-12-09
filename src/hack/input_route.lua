-- D137 v0.2.0 Source-Agnostic Input Routing & Per-Seat Lock Registry.
-- Part of the Game class (hack/game.lua).
--
-- Purges legacy virtual-gamepad samplers (host_input.lua, guest_input.lua,
-- aim.lua, protocol/actions.lua, client/input.lua, h2t_active_*, h2t_local_device).
-- All peripheral reads stay strictly inside Layer-1 `src/input/phi.lua`;
-- all authority/client boundaries route as validated D137 messages (§2.2).

local Phi = import("input/phi.lua")
local Messages = import("protocol/messages.lua")
local NetBudget = import("protocol/net_budget.lua")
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
  WeaponStaffSwing2 = 25,
  WeaponStaffSwing3 = 60,
  ProjectileStaffSwing = 20,
  ProjectileStaffSwing1 = 20,
  ProjectileStaffSwing2 = 25,
  ProjectileStaffSwing3 = 60,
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
    -- Retail `Damage -> Kill -> DeathPresentation` yields via `wait(...)` on lethal hits;
    -- in Lua 5.2+, `coroutine.running()` returns `(thread, true)` on the main thread, so
    -- schedule via `AuthSink.threadWithSeat` / `g.thread` whenever `isMain ~= false`.
    local co, isMain = coroutine.running()
    local inYieldableCo = (co ~= nil and isMain == false)
    if not inYieldableCo and type(g.thread) == "function" then
      if ev.seat ~= nil and AuthSink.canAct(self, ev.seat) then
        AuthSink.threadWithSeat(self, ev.seat, g.Damage, target, fullArgs)
      else
        g.thread(g.Damage, target, fullArgs)
      end
    else
      runInSeatContext(self, ev.seat, g.Damage, target, fullArgs)
    end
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

-- D137 §3.3 Live C++ Combat Bridge: Route verified live authority enemy melee,
-- projectile, hazard/trap, and status-effect hits on a seat hero through
-- `Adjudicate:handleHurt` (preserving WeaponBlink RushWeaponInvulnerable dash i-frames,
-- post-hit InvulnerableFlags, non-piercing projectile consumption, and shared
-- `consumedHurtKeys` deduplication against client `E_HURT` / `P_p^auth` while keeping
-- unattributed/forged synthetic native Damage calls strictly suppressed).
function Game:AdjudicateNativeHeroHit(seat, victim, args, stock)
  local adj = self.adjudicate
  if not adj or type(adj.handleHurt) ~= "function" or type(seat) ~= "number" or type(args) ~= "table" then
    return false, "no_adjudicate"
  end
  local st = type(adj.getSeat) == "function" and adj:getSeat(seat) or (adj.seats and adj.seats[seat]) or nil
  if type(st) ~= "table" then
    return false, "unregistered_seat"
  end

  local g = type(stock) == "table" and stock or (type(rom) == "table" and rom.game or nil)
  if not args.PureDamage then
    if args.IsInvulnerable == true then
      return false, "hero_invulnerable"
    end
    if type(victim) == "table" and type(victim.InvulnerableFlags) == "table" and next(victim.InvulnerableFlags) ~= nil then
      return false, "hero_invulnerable"
    end
  end

  local attackerTable = type(args.AttackerTable) == "table" and args.AttackerTable or nil
  local attackerId = tonumber(args.AttackerId) or (attackerTable and tonumber(attackerTable.ObjectId)) or nil
  local projId = tonumber(args.ProjectileId) or nil
  if projId ~= nil and (projId <= 0 or projId % 1 ~= 0) then projId = nil end
  if attackerId ~= nil and (attackerId <= 0 or attackerId % 1 ~= 0) then attackerId = nil end

  -- Reject friendly/hero attackers (unless an explicit self-damaging hazard sets SelfMultiplier > 0).
  if type(self.SeatHero) == "function" and self.session and type(self.session.slots) == "table" then
    for s in pairs(self.session.slots) do
      local h = self:SeatHero(s)
      if type(h) == "table" and (h == attackerTable or (attackerId ~= nil and h.ObjectId == attackerId)) then
        local wData = type(args.AttackerWeaponData) == "table" and args.AttackerWeaponData or nil
        if not (h == victim and wData and tonumber(wData.SelfMultiplier) and tonumber(wData.SelfMultiplier) > 0) then
          return false, "friendly_hero_attacker"
        end
      end
    end
  end

  local activeEnemy = (type(g) == "table" and type(g.ActiveEnemies) == "table" and attackerId ~= nil)
    and g.ActiveEnemies[attackerId] or nil
  local activeObstacle = (type(g) == "table" and type(g.MapState) == "table"
    and type(g.MapState.ActiveObstacles) == "table" and attackerId ~= nil)
    and g.MapState.ActiveObstacles[attackerId] or nil
  local hasLiveAttacker = (activeEnemy ~= nil)
    or (activeObstacle ~= nil)
    or (attackerTable ~= nil and attackerId ~= nil and attackerTable.ObjectId == attackerId)
  local hasLiveProjectile = (projId ~= nil)

  if not hasLiveAttacker and not hasLiveProjectile then
    return false, "unattributed_native_damage"
  end

  if type(victim) == "table" then
    if type(victim.Health) == "number" then st.health = victim.Health end
    if type(victim.MaxHealth) == "number" then st.maxHealth = victim.MaxHealth end
    if type(self.SeatIsDown) == "function" then
      st.downed = self:SeatIsDown(seat) == true
    end
    st.alive = (victim.IsDead ~= true) and (not st.downed)
    if type(victim.InvulnerableFlags) == "table" then
      local inv = {}
      for k, v in pairs(victim.InvulnerableFlags) do
        if v then inv[k] = true end
      end
      st.invulnerableFlags = inv
    end
  end

  local nowTick = math.floor(tonumber(adj.simTick) or 0)
  local weaponName = args.SourceWeapon or args.SourceProjectile or args.EffectName
    or (activeEnemy and activeEnemy.WeaponName)
    or (attackerTable and attackerTable.Name)
    or args.AttackerName
    or "EnemyAttack"
  local projName = type(args.SourceProjectile) == "string" and args.SourceProjectile ~= "" and args.SourceProjectile or nil
  local rawDmg = tonumber(args.DamageAmount)
  if rawDmg == nil and args.CanHitWithoutDamage == true then
    rawDmg = 0
  end

  local projKey = nil
  local wireKey = nil
  local sourceKey = attackerId or 0
  local sourceActionSeq = nil

  if hasLiveProjectile then
    local wv = type(self.worldView) == "table" and self.worldView or nil
    if wv then
      local rev = wv.projNativeToId or (type(wv.projectiles) == "table" and wv.projectiles.nativeToSeq)
      if type(rev) == "table" and type(rev[projId]) == "number" then
        projKey = math.floor(rev[projId])
      elseif type(wv.projectiles) == "table" then
        local projs = wv.projectiles
        projs.serial = (tonumber(projs.serial) or 0) + 1
        projKey = math.floor(projs.serial)
        projs.ids = projs.ids or {}
        projs.seqToNative = projs.seqToNative or {}
        projs.nativeToSeq = projs.nativeToSeq or {}
        wv.projIdToNative = projs.seqToNative
        wv.projNativeToId = projs.nativeToSeq
        local instNum = (type(wv.keys) == "table" and wv.keys.inst) or adj.roomInst or 1
        wireKey = tostring(instNum) .. ":p" .. tostring(projKey)
        projs.ids[projId] = wireKey
        projs.seqToNative[projKey] = projId
        projs.nativeToSeq[projId] = projKey
      end
      if projKey ~= nil and wireKey == nil and type(wv.projectiles) == "table" and type(wv.projectiles.ids) == "table" then
        wireKey = wv.projectiles.ids[projId]
      end
    end
    if projKey == nil then
      self._fallbackNativeProjSeq = (self._fallbackNativeProjSeq or 1000000) + 1
      self._fallbackNativeProjMap = self._fallbackNativeProjMap or {}
      if self._fallbackNativeProjMap[projId] == nil then
        self._fallbackNativeProjMap[projId] = self._fallbackNativeProjSeq
      end
      projKey = self._fallbackNativeProjMap[projId]
    end

    local tomb = adj.projTrapTombstones and adj.projTrapTombstones[projKey] or nil
    if tomb and tomb.roomInst ~= nil and tomb.roomInst ~= adj.roomInst then
      adj.projTrapTombstones[projKey] = nil
      tomb = nil
    end
    if not tomb and type(adj.registerProjectileOrTrap) == "function" then
      local nonPiercing = true
      local pData = (type(g) == "table" and type(g.ProjectileData) == "table" and projName) and g.ProjectileData[projName] or nil
      local pType = nil
      local unlimPen = nil
      local numPen = nil
      if type(g) == "table" and type(g.GetProjectileDataValue) == "function" then
        local okT, vT = pcall(g.GetProjectileDataValue, { Id = projId, Property = "Type" })
        if okT then pType = vT end
        local okU, vU = pcall(g.GetProjectileDataValue, { Id = projId, Property = "UnlimitedUnitPenetration" })
        if okU then unlimPen = vU end
        local okN, vN = pcall(g.GetProjectileDataValue, { Id = projId, Property = "NumPenetrations" })
        if okN then numPen = vN end
      end
      if pData then
        if unlimPen == nil then unlimPen = pData.UnlimitedUnitPenetration end
        if numPen == nil then numPen = pData.NumPenetrations end
        if pType == nil then pType = pData.Type end
      end
      local pTypeUp = type(pType) == "string" and pType:upper() or ""
      if unlimPen == true
        or (tonumber(numPen) or 0) > 0
        or pTypeUp == "ARC"
        or pTypeUp == "INSTANT"
        or pTypeUp == "LOB"
        or pTypeUp == "BEAM" then
        nonPiercing = false
      end
      local tombDmg = rawDmg
      if (tombDmg == nil or tombDmg ~= tombDmg or tombDmg < 0) and type(adj.resolveEnemyAttackDamage) == "function" then
        tombDmg = adj:resolveEnemyAttackDamage(sourceKey, projName or weaponName, wireKey or projKey)
      end
      if type(tombDmg) ~= "number" or tombDmg ~= tombDmg or tombDmg < 0 then
        tombDmg = 10
      end
      tomb = adj:registerProjectileOrTrap({
        projKey = projKey,
        roomInst = adj.roomInst,
        wireKey = wireKey,
        nativeObjectId = projId,
        sourceKey = sourceKey,
        kind = "proj",
        weaponName = projName or weaponName,
        damage = tombDmg,
        spawnTick = nowTick,
        nonPiercing = nonPiercing,
      })
    end
    if tomb then
      sourceKey = tomb.sourceKey or sourceKey
      sourceActionSeq = tomb.sourceActionSeq
    end
  else
    if sourceKey == 0 then
      return false, "missing_source_key"
    end
    if type(adj.ensureSourceInHistory) == "function" then
      adj:ensureSourceInHistory(nowTick, sourceKey, {
        alive = true,
        weaponName = weaponName,
      })
    end
    self._nativeEnemyActionStamps = self._nativeEnemyActionStamps or {}
    local bucketKey = tostring(adj.roomInst or 0) .. ":" .. tostring(sourceKey)
    local bucket = self._nativeEnemyActionStamps[bucketKey]
    if type(bucket) ~= "table" then
      bucket = {}
      self._nativeEnemyActionStamps[bucketKey] = bucket
    end
    local wvAct = (type(self.worldView) == "table" and type(self.worldView.acts) == "table")
      and self.worldView.acts[sourceKey] or nil
    local stamp
    if args.EffectName ~= nil or args.IsEffectDamage == true then
      stamp = "eff:" .. tostring(args.EffectName or weaponName) .. ":" .. tostring(nowTick)
    elseif type(wvAct) == "table" and wvAct.t0 ~= nil then
      stamp = "act:" .. tostring(wvAct.w or weaponName) .. ":" .. tostring(wvAct.t0)
    else
      stamp = "hit:" .. tostring(weaponName) .. ":" .. tostring(math.floor(nowTick / 15))
    end
    if bucket.stamp ~= stamp or type(bucket.seq) ~= "number" then
      bucket.stamp = stamp
      bucket.seq = (type(adj.allocateEnemyActionSeq) == "function" and adj:allocateEnemyActionSeq(sourceKey))
        or ((tonumber(bucket.seq) or 0) + 1)
    end
    sourceActionSeq = bucket.seq
  end

  local subHitIdx = math.max(0, math.floor(tonumber(args.SubHitIdx or args.ProjectileWave) or 0))
  adj.nextAuthHurtId = (tonumber(adj.nextAuthHurtId) or 0) + 1
  local hurtMsg = {
    t = "E_HURT",
    env = {
      seat = seat,
      seatGen = st.seatGen or 1,
      roomInst = adj.roomInst,
      tpEpoch = st.tpEpoch or 0,
      viewTick = nowTick,
      clientTime = nowTick * (adj.SIM_DT or (1 / 30)),
    },
    hurtId = adj.nextAuthHurtId,
    producer = "auth",
    sourceKey = sourceKey,
    sourceActionSeq = sourceActionSeq or 1,
    projKey = projKey,
    subHitIdx = subHitIdx,
    weaponName = weaponName,
    sourceProjectile = projName,
    heroPos = {
      x = (type(st.pose) == "table" and tonumber(st.pose.x)) or 0,
      y = (type(st.pose) == "table" and tonumber(st.pose.y)) or 0,
    },
    nativeTriggerArgs = args,
  }
  local res = adj:handleHurt(hurtMsg, nowTick, {
    baseDamage = rawDmg,
  })
  return res and res.accepted == true, res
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
  local nativeArgs = type(msg.nativeTriggerArgs) == "table" and msg.nativeTriggerArgs or nil
  local attacker = (nativeArgs and type(nativeArgs.AttackerTable) == "table" and nativeArgs.AttackerTable)
    or findEnemyByKey(g, msg.sourceKey)
  local fullArgs = {}
  if nativeArgs then
    for k, v in pairs(nativeArgs) do
      fullArgs[k] = v
    end
  end
  fullArgs.DamageAmount = dmg
  fullArgs.SourceWeapon = fullArgs.SourceWeapon or msg.weaponName or "EnemyAttack"
  fullArgs.DamageSourceName = fullArgs.DamageSourceName or msg.weaponName or fullArgs.SourceWeapon
  fullArgs.SourceProjectile = fullArgs.SourceProjectile
    or msg.sourceProjectile
    or (msg.projKey ~= nil and tostring(msg.projKey) or nil)
  fullArgs.AttackerTable = attacker
  fullArgs.AttackerId = (attacker and attacker.ObjectId) or fullArgs.AttackerId or resolveNumericId(msg.sourceKey)
  fullArgs.AttackerName = (attacker and attacker.Name) or fullArgs.AttackerName or msg.weaponName or "EnemyAttack"
  fullArgs.H2TAdjudicated = true
  fullArgs.H2TAdjudicatedSeat = seat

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

function Game:HasNativePhysics()
  local g = type(rom) == "table" and rom.game or nil
  return type(g) == "table" and type(g.ApplyForce) == "function"
end

-- Retail Hades II C++ collision check (PowersLogic.lua:5082, verified live on Hades2.exe):
-- `IsLocationBlocked({ Id = heroId, OffsetX = dx, OffsetY = dy, CheckUnits = false })`
-- evaluates the hero unit's real C++ collision polygon at relative offset (dx, dy) with zero side effects.
function Game:IsLocationBlocked(x, y, seat)
  local g = type(rom) == "table" and rom.game or nil
  if type(g) ~= "table" or type(g.IsLocationBlocked) ~= "function" then
    return false
  end
  if not (type(x) == "number" and x == x and type(y) == "number" and y == y) then
    return false
  end
  if type(self.InRoomEntranceScope) == "function" and self:InRoomEntranceScope() then
    return false
  end
  local activeRoom = (type(self.ActiveRoom) == "function" and self:ActiveRoom(g))
    or (type(g.CurrentRun) == "table" and g.CurrentRun.CurrentRoom) or nil
  if type(activeRoom) == "table" and activeRoom.Leaving == true then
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
  if heroId and type(g.GetLocation) == "function" then
    local okLoc, curLoc = pcall(g.GetLocation, { Id = heroId })
    local cx = okLoc and type(curLoc) == "table" and (curLoc.X or curLoc.x) or nil
    local cy = okLoc and type(curLoc) == "table" and (curLoc.Y or curLoc.y) or nil
    if type(cx) == "number" and type(cy) == "number" then
      local dx, dy = x - cx, y - cy
      local okCur, curBlk = pcall(g.IsLocationBlocked, {
        Id = heroId,
        CheckUnits = false,
        PathfindersPreferAvoid = false,
      })
      local okTgt, tgtBlk = pcall(g.IsLocationBlocked, {
        Id = heroId,
        OffsetX = dx,
        OffsetY = dy,
        CheckUnits = false,
        PathfindersPreferAvoid = false,
      })
      if okTgt and type(tgtBlk) == "boolean" then
        -- If retail spawned the hero on a doorway/fountain margin (`curBlk == true`),
        -- do not reject standing near spawn or walking out onto valid floor.
        if okCur and curBlk == true then
          if tgtBlk == false or (dx * dx + dy * dy) <= (72 * 72) then
            return false
          end
        end
        -- In live Hades2.exe C++, IsLocationBlocked({ Id = heroId, OffsetX = dx, OffsetY = dy })
        -- evaluates heroId's un-rotated 64x32 collision ellipse on Authority (whereas on the client,
        -- C++ physics already collided & slid the hero so its center (x, y) lies strictly outside
        -- obstacle polygons). Verify point terrain/obstacle validity at (x, y) via a reusable
        -- InvisibleTarget probe (matching retail CombatLogic.lua:5032 & SpellLogic.lua:935) so
        -- legitimate C++ obstacle-sliding contact never triggers false-positive rebounds.
        if tgtBlk == true and type(g.SpawnObstacle) == "function" and type(g.Teleport) == "function" then
          local mx, my = math.floor(x + 0.5), math.floor(y + 0.5)
          local curLoad = type(g.SessionState) == "table" and g.SessionState.MapLoads or nil
          if self._locBlkProbeLoad ~= curLoad then
            self._locBlkProbeId = nil
            self._locBlkProbeLoad = curLoad
          end
          local probeId = self._locBlkProbeId
          if not (type(probeId) == "number" and probeId > 0
            and (type(g.IdExists) ~= "function" or g.IdExists({ Id = probeId }) == true)) then
            local okSp, newId = pcall(g.SpawnObstacle, {
              Name = "InvisibleTarget",
              Group = "Scripting",
              LocationX = mx,
              LocationY = my,
              H2TView = true,
            })
            probeId = (okSp and type(newId) == "number" and newId > 0) and newId or nil
            self._locBlkProbeId = probeId
          end
          if probeId then
            local positioned = pcall(g.Teleport, {
              Id = probeId,
              OffsetX = mx,
              OffsetY = my,
              H2TPoseStep = true,
            })
            if positioned and type(g.GetLocation) == "function" then
              local okPLoc, pLoc = pcall(g.GetLocation, { Id = probeId })
              local plx = okPLoc and type(pLoc) == "table" and (pLoc.X or pLoc.x) or nil
              local ply = okPLoc and type(pLoc) == "table" and (pLoc.Y or pLoc.y) or nil
              if type(plx) == "number" and type(ply) == "number"
                and ((plx - mx) * (plx - mx) + (ply - my) * (ply - my)) > 9 then
                positioned = pcall(g.Teleport, {
                  Id = probeId,
                  DestinationId = heroId,
                  OffsetX = mx - cx,
                  OffsetY = my - cy,
                  H2TPoseStep = true,
                })
              end
            end
            if positioned then
              local okP, blkP = pcall(g.IsLocationBlocked, {
                Id = probeId,
                CheckUnits = false,
                PathfindersPreferAvoid = false,
              })
              if okP and (blkP == false) then
                return false
              end
            end
          end
        end
        return tgtBlk
      end
    end
  end
  local okFb, blkFb = pcall(g.IsLocationBlocked, {
    Location = { X = x, Y = y },
    CheckUnits = false,
    PathfindersPreferAvoid = false,
  })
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

-- Queries live Hades II C++ weapon readiness & trait-modified timing values on the local hero
-- (`CanAttack`, `GetLuaWeaponSpeedMultiplier`, `GetWeaponDataValue`) so scripted/AI/network
-- weapon firing obeys the exact same engine rate locks and Hermes speed modifiers as retail C++.
function Game:QueryHeroWeaponCadence(weaponName)
  local g = rom and rom.game
  if type(g) ~= "table" then return nil end
  local heroId = type(self.HeroId) == "function" and self:HeroId() or nil
  if type(heroId) ~= "number" or heroId <= 0 then return nil end
  local info = { heroId = heroId, speedMul = 1.0 }
  if type(g.CanAttack) == "function" then
    local okCA, ca = pcall(g.CanAttack, { Id = heroId })
    if okCA and type(ca) == "boolean" then
      info.canAttack = ca
    end
  end
  if type(weaponName) == "string" and weaponName ~= "" then
    if type(g.GetLuaWeaponSpeedMultiplier) == "function" then
      local okM, mul = pcall(g.GetLuaWeaponSpeedMultiplier, weaponName)
      if okM and Phi.finite(mul) and mul > 0.05 and mul < 10.0 then
        info.speedMul = mul
      end
    end
    if type(g.GetWeaponDataValue) == "function" then
      local okCT, ct = pcall(g.GetWeaponDataValue, { Id = heroId, WeaponName = weaponName, Property = "ChargeTime" })
      if okCT and Phi.finite(ct) and ct >= 0 then info.chargeSec = ct end
      local okCD, cd = pcall(g.GetWeaponDataValue, { Id = heroId, WeaponName = weaponName, Property = "Cooldown" })
      if okCD and Phi.finite(cd) and cd >= 0 then info.cooldownSec = cd end
      local okCR, cr = pcall(g.GetWeaponDataValue, { Id = heroId, WeaponName = weaponName, Property = "ClipRegenInterval" })
      if okCR and Phi.finite(cr) and cr >= 0 then info.clipRegenSec = cr end
      local okCW, cw = pcall(g.GetWeaponDataValue, { Id = heroId, WeaponName = weaponName, Property = "ControlWindow" })
      if okCW and Phi.finite(cw) and cw > 0 then info.controlWindowSec = cw end
      local okSW, sw = pcall(g.GetWeaponDataValue, { Id = heroId, WeaponName = weaponName, Property = "SwapOnFire" })
      if okSW and type(sw) == "string" then
        if sw == "" or sw == "null" or sw == "WeaponSprint" or sw == "WeaponCast" then
          info.swapOnFire = false
        else
          info.swapOnFire = sw
        end
      end
    end
  end
  return info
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
    name = "room_barrier",
    check = function(self)
      local g = rom and rom.game
      local room = g and type(self.ActiveRoom) == "function" and self:ActiveRoom(g) or nil
      if type(room) == "table" and room.Leaving == true then
        return { reasons = { LeaveRoom = true }, stop = true }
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
local function seatAimMarkerAlive(g, id)
  if type(id) ~= "number" or id <= 0 then return false end
  if type(g) == "table" and type(g.IdExists) == "function" then
    local ok, ex = pcall(g.IdExists, { Id = id })
    return ok and ex == true
  end
  return true
end

local function ensureSeatAimMarker(self, g, seat, tx, ty)
  if type(g) ~= "table" then return nil end
  local curLoad = type(g.SessionState) == "table" and g.SessionState.MapLoads or nil
  if self.seatAimMarkerLoad ~= curLoad then
    self.seatAimMarkers = {}
    self.seatAimMarkerLoad = curLoad
  end
  self.seatAimMarkers = self.seatAimMarkers or {}
  local mx, my = math.floor(tx + 0.5), math.floor(ty + 0.5)
  local curId = self.seatAimMarkers[seat]
  if seatAimMarkerAlive(g, curId) and type(g.Teleport) == "function" then
    if pcall(g.Teleport, { Id = curId, OffsetX = mx, OffsetY = my, H2TPoseStep = true }) then
      return curId
    end
  end
  self.seatAimMarkers[seat] = nil
  if type(g.SpawnObstacle) ~= "function" then return nil end
  local ok, id = pcall(g.SpawnObstacle, {
    Name = "InvisibleTarget",
    Group = "Scripting",
    LocationX = mx,
    LocationY = my,
    H2TView = true,
  })
  if ok and type(id) == "number" and id > 0 then
    self.seatAimMarkers[seat] = id
    return id
  end
  return nil
end

local function shouldAutoEquipSeatWeapon(self, g, heroId, weaponName)
  if type(g) ~= "table" or type(heroId) ~= "number" or type(weaponName) ~= "string" then
    return true
  end
  local curLoad = type(g.SessionState) == "table" and g.SessionState.MapLoads or 0
  if self._seatEquippedLoad ~= curLoad then
    self._seatEquippedWeapons = {}
    self._seatEquippedLoad = curLoad
  end
  self._seatEquippedWeapons = self._seatEquippedWeapons or {}
  local key = tostring(heroId) .. ":" .. weaponName
  if self._seatEquippedWeapons[key] then
    return nil
  end
  local stockHero = type(self.StockHero) == "function" and self:StockHero() or nil
  if type(stockHero) == "table" and stockHero.ObjectId == heroId
    and type(g.MapState) == "table" and type(g.MapState.EquippedWeapons) == "table"
    and g.MapState.EquippedWeapons[weaponName] == true then
    self._seatEquippedWeapons[key] = true
    return nil
  end
  self._seatEquippedWeapons[key] = true
  if type(stockHero) == "table" and stockHero.ObjectId == heroId
    and type(g.MapState) == "table" and type(g.MapState.EquippedWeapons) == "table" then
    g.MapState.EquippedWeapons[weaponName] = true
  end
  return true
end

local function configureAuthorityWeaponAim(g, heroId, weaponName, useTargetAngle)
  if type(g) ~= "table" or type(weaponName) ~= "string" then return end
  if type(g.ClearAutoLock) == "function" then
    pcall(g.ClearAutoLock, { Id = heroId })
  end
  if type(g.SetWeaponProperty) ~= "function" then return end
  local cur = weaponName
  local visited = {}
  for _ = 1, 5 do
    if type(cur) ~= "string" or cur == "" or cur == "null" or visited[cur] then break end
    visited[cur] = true
    pcall(g.SetWeaponProperty, { WeaponName = cur, DestinationId = heroId, Property = "AutoLock", Value = false })
    pcall(g.SetWeaponProperty, { WeaponName = cur, DestinationId = heroId, Property = "CanUseKeyboardAim", Value = false })
    if type(useTargetAngle) == "boolean" then
      pcall(g.SetWeaponProperty, { WeaponName = cur, DestinationId = heroId, Property = "UseTargetAngle", Value = useTargetAngle })
    end
    local nextW = nil
    if type(g.GetWeaponDataValue) == "function" then
      local okS, sw = pcall(g.GetWeaponDataValue, { Id = heroId, WeaponName = cur, Property = "SwapOnFire" })
      if okS and type(sw) == "string" and sw ~= "" and sw ~= "null" and not visited[sw] then
        nextW = sw
      end
    end
    cur = nextW
  end
end

local function resolveAuthorityHeroPos(self, g, seat, heroId)
  if heroId and type(self.location) == "function" then
    local hx, hy = self:location(heroId)
    if Phi.finite(hx) and Phi.finite(hy) then return hx, hy end
  end
  if heroId and type(g) == "table" and type(g.GetLocation) == "function" then
    local okP, pt = pcall(g.GetLocation, { Id = heroId })
    local hx = okP and type(pt) == "table" and (pt.X or pt.x) or nil
    local hy = okP and type(pt) == "table" and (pt.Y or pt.y) or nil
    if Phi.finite(hx) and Phi.finite(hy) then return hx, hy end
  end
  local sp = self.seatPoses and self.seatPoses[seat]
  if type(sp) == "table" and Phi.finite(sp.x) and Phi.finite(sp.y) then
    return sp.x, sp.y
  end
  return nil, nil
end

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
  if block and block.stop and (msg.t == "E_POSE" or msg.t == "E_ATK_FIRE" or msg.t == "E_ATK_CHARGE_START" or msg.t == "E_INTERACT") then
    self.seatBlockedInputs = (self.seatBlockedInputs or 0) + 1
    return false, "seat_blocked:" .. tostring(block.first)
  end
  if msg.t == "E_INTERACT" and type(self.HandleInteract) == "function" then
    return self:HandleInteract(seat, msg)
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
  self.seatFireFaceLocks = self.seatFireFaceLocks or {}
  local nowSec = (type(self.clock) == "function" and self:clock())
    or (type(os) == "table" and type(os.clock) == "function" and os.clock()) or 0

  if msg.t == "E_POSE" then
    local prev = self.seatPoses[seat]
    local fLock = self.seatFireFaceLocks[seat]
    local lockedAim = (type(fLock) == "table" and type(fLock.untilAt) == "number" and nowSec < fLock.untilAt
      and type(fLock.angle) == "number") and fLock.angle or nil
    local effAngle = lockedAim or msg.aimAngle or 0
    local curX, curY
    if heroId and type(self.location) == "function" then
      curX, curY = self:location(heroId)
    end
    local dx = (curX ~= nil) and (msg.x - curX) or 0
    local dy = (curY ~= nil) and (msg.y - curY) or 0
    local dist = math.sqrt(dx * dx + dy * dy)
    local moved = (curX == nil or curY == nil)
      or (dist > 1e-4)
      or (msg.mode ~= nil and msg.mode ~= "idle")
    self.seatPoses[seat] = {
      x = msg.x, y = msg.y, z = msg.z or 0,
      vx = msg.vx or 0, vy = msg.vy or 0, vz = msg.vz or 0,
      angle = effAngle, mode = msg.mode or "idle",
    }
    if heroId and type(g) == "table" then
      -- Adjudicate:handlePose has ALREADY verified (msg.x, msg.y) and the continuous 36px sweep
      -- via retail PowersLogic.lua:5082 IsLocationBlocked({ Id = heroId, OffsetX, OffsetY }) +
      -- speed/blink envelope. Place the authority seat hero directly at the adjudicated pose
      -- (H2TPoseStep = true preserves WorldView velocity derivation without bumping tp) so
      -- authority and client coordinates match with zero ApplyForce lag or rubber-band drift.
      if moved and type(g.Teleport) == "function" then
        if type(g.Halt) == "function" then pcall(g.Halt, { Id = heroId }) end
        local prevStep = self._h2tPoseStepActive
        self._h2tPoseStepActive = true
        local okTp = pcall(g.Teleport, { Id = heroId, OffsetX = msg.x, OffsetY = msg.y, H2TPoseStep = true })
        self._h2tPoseStepActive = prevStep
        if okTp then self.actuatorStats.teleports = self.actuatorStats.teleports + 1 end
      elseif (msg.mode == nil or msg.mode == "idle") and type(g.Halt) == "function" then
        pcall(g.Halt, { Id = heroId })
      end
      local targetFace = lockedAim or msg.aimAngle
      local angleChanged = lockedAim ~= nil
        or (prev == nil and (moved or (targetFace ~= nil and targetFace ~= 0)))
        or (prev ~= nil and prev.angle ~= targetFace)
      if angleChanged and type(targetFace) == "number" and Phi.finite(targetFace) then
        if self:FaceUnit(heroId, targetFace) then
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
      if msg.weaponName == "WeaponBlink" then
        self.seatFireFaceLocks[seat] = nil
      elseif type(msg.aimAngle) == "number" and Phi.finite(msg.aimAngle) then
        self.seatFireFaceLocks[seat] = { angle = msg.aimAngle % 360, untilAt = nowSec + 0.22 }
      end
      if type(msg.aimAngle) == "number" and Phi.finite(msg.aimAngle) then
        if self:FaceUnit(heroId, msg.aimAngle) then
          self.actuatorStats.angles = self.actuatorStats.angles + 1
        end
      end
      -- WeaponBlink and all directional player weapons execute via native FireWeaponFromUnit
      -- with Angle in radians (WeaponLogic.lua:456), AutoLock disabled (WeaponLogic.lua:1480),
      -- and a deterministic H2TView InvisibleTarget DestinationId along aimAngle (PowersLogic.lua:44)
      -- so Authority ActiveEnemies AutoLock and OS mouse cursor never diverge from Client aim.
      local angDeg = (type(msg.aimAngle) == "number" and Phi.finite(msg.aimAngle)) and (msg.aimAngle % 360) or 0
      local isSelfDrop = (msg.weaponName == "WeaponCast" or tostring(msg.weaponName):match("^WeaponSprint") ~= nil)
      local hasExplicitPoint = (type(msg.targetPoint) == "table" and Phi.finite(msg.targetPoint.x) and Phi.finite(msg.targetPoint.y))
      if msg.weaponName == "WeaponBlink" then
        configureAuthorityWeaponAim(g, heroId, msg.weaponName, true)
      elseif not isSelfDrop then
        configureAuthorityWeaponAim(g, heroId, msg.weaponName, hasExplicitPoint)
      end
      local fireArgs = {
        Weapon = msg.weaponName,
        Id = heroId,
        Angle = math.rad(angDeg),
        AutoEquip = shouldAutoEquipSeatWeapon(self, g, heroId, msg.weaponName),
        ClearAllFireRequests = false,
      }
      local aimTx, aimTy
      if type(msg.targetPoint) == "table" and Phi.finite(msg.targetPoint.x) and Phi.finite(msg.targetPoint.y) then
        aimTx, aimTy = msg.targetPoint.x, msg.targetPoint.y
        fireArgs.DestinationX = aimTx
        fireArgs.DestinationY = aimTy
      elseif not isSelfDrop then
        local hx, hy = resolveAuthorityHeroPos(self, g, seat, heroId)
        local ux, uy = Phi.vectorFromAngle(angDeg)
        if Phi.finite(hx) and Phi.finite(hy) and Phi.finite(ux) and Phi.finite(uy) then
          if msg.weaponName == "WeaponBlink" then
            local blinkRange = 320
            if type(g.GetWeaponDataValue) == "function" then
              local okR, wr = pcall(g.GetWeaponDataValue, { Id = heroId, WeaponName = "WeaponBlink", Property = "WeaponRange" })
              if okR and Phi.finite(wr) and wr >= 64 then blinkRange = wr end
            end
            local bestD = blinkRange
            if type(g.IsLocationBlocked) == "function" then
              bestD = 32
              local d = 32
              while d <= blinkRange do
                local okBlk, blk = pcall(g.IsLocationBlocked, {
                  Id = heroId,
                  OffsetX = ux * d,
                  OffsetY = uy * d,
                  CheckUnits = false,
                })
                if okBlk and blk == true then break end
                bestD = d
                d = d + 32
              end
            end
            aimTx, aimTy = hx + ux * bestD, hy + uy * bestD
          else
            aimTx, aimTy = hx + ux * 420, hy + uy * 420
          end
        end
      end
      if Phi.finite(aimTx) and Phi.finite(aimTy) then
        local aimMarker = ensureSeatAimMarker(self, g, seat, aimTx, aimTy)
        if aimMarker then
          fireArgs.DestinationId = aimMarker
        end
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
        if msg.weaponName == "WeaponBlink" then
          local nowSec = (type(self.clock) == "function" and self:clock())
            or (type(os) == "table" and type(os.clock) == "function" and os.clock()) or 0
          self.seatBlinkUntil = self.seatBlinkUntil or {}
          self.seatBlinkUntil[seat] = nowSec + 0.16
        end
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
        self.seatFireFaceLocks[seat] = { angle = msg.aimAngle % 360, untilAt = nowSec + 0.30 }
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
      if type(msg.endPose) == "table" and type(g.ApplyForce) ~= "function" and type(g.Teleport) == "function" then
        local okTp = pcall(g.Teleport, { Id = heroId, OffsetX = msg.endPose.x, OffsetY = msg.endPose.y })
        if okTp then self.actuatorStats.teleports = self.actuatorStats.teleports + 1 end
      end
      if msg.canceled then
        if type(g.Halt) == "function" then pcall(g.Halt, { Id = heroId }) end
        if type(g.Stop) == "function" then pcall(g.Stop, { Id = heroId }) end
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
