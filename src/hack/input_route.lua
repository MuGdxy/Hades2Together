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
  WeaponDaggerThrow = 25,
  ProjectileDaggerThrow = 25,
  WeaponStaffSwing = 20,
  ProjectileStaffSwing = 20,
  WeaponStaffBall = 10,
  ProjectileStaffBall = 10,
  WeaponAxe = 40,
  ProjectileAxe = 40,
  WeaponAxeSpin = 25,
  WeaponTorch = 20,
  ProjectileTorchBall = 20,
  WeaponLob = 40,
  ProjectileLob = 40,
  WeaponSuit = 20,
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
    if rule and (rule.projectile == nil or rule.projectile == resolvedProj) then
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

-- D137 W6-A (Opus Blocker M-1): Authoritative enemy attack / projectile base damage
-- lookup across live engine properties, retail Lua data tables, and SJSON definitions.
-- Returns a positive number when found, or nil so callers fall back to 10 only when
-- every authoritative source is genuinely absent.
function Game:GetEnemyAttackBaseDamage(sourceKey, weaponName, projKey, sjson)
  local g = type(rom) == "table" and rom.game or nil
  local enemy = findEnemyByKey(g, sourceKey)
  local enemyId = (type(enemy) == "table" and enemy.ObjectId) or resolveNumericId(sourceKey)

  local candidates, seen = {}, {}
  local function addCandidate(name)
    if type(name) == "string" and name ~= "" and not seen[name] then
      seen[name] = true
      candidates[#candidates + 1] = name
    end
  end

  if type(weaponName) == "string" and weaponName ~= "" then
    if type(g) == "table" and type(g.WeaponData) == "table" and type(g.WeaponData[weaponName]) == "table" then
      local wd = g.WeaponData[weaponName]
      addCandidate(wd.Projectile)
      if type(wd.AIData) == "table" then
        addCandidate(wd.AIData.ProjectileName)
      end
    end
    if sjson and type(sjson.getWeapon) == "function" then
      local sw = sjson:getWeapon(weaponName)
      if type(sw) == "table" then
        addCandidate(sw.Projectile)
      end
    end
    addCandidate(weaponName)
  end
  if type(projKey) == "string" and projKey ~= ""
    and not projKey:match("^%d+:p%d+$") and not projKey:match("^%d+$") then
    addCandidate(projKey)
  end
  if type(enemy) == "table" then
    addCandidate(enemy.WeaponName)
    addCandidate(enemy.DefaultWeapon)
    if type(g) == "table" and type(g.EnemyData) == "table" and type(enemy.Name) == "string" then
      local ed = g.EnemyData[enemy.Name]
      if type(ed) == "table" and type(ed.DefaultAIData) == "table" then
        addCandidate(ed.DefaultAIData.ProjectileName)
      end
    end
  end

  -- 1. Live active enemy unit + engine GetProjectileProperty / GetProjectileDataValue.
  if type(g) == "table" then
    if type(g.GetProjectileProperty) == "function" and type(enemyId) == "number" then
      for i = 1, #candidates do
        local okP, val = pcall(g.GetProjectileProperty, { Id = enemyId, WeaponName = candidates[i], Property = "Damage" })
        if okP and type(val) == "number" and val > 0 then
          return val
        end
      end
    end
    if type(g.GetProjectileDataValue) == "function" then
      for i = 1, #candidates do
        local okD, val = pcall(g.GetProjectileDataValue, { Name = candidates[i], Property = "Damage" })
        if okD and type(val) == "number" and val > 0 then
          return val
        end
      end
    end

    -- 2. Retail global ProjectileData / WeaponData / EnemyData tables.
    if type(g.ProjectileData) == "table" then
      for i = 1, #candidates do
        local pd = g.ProjectileData[candidates[i]]
        if type(pd) == "table" then
          local d = tonumber(pd.Damage) or tonumber(pd.DamageAmount)
          if d and d > 0 then return d end
        end
      end
    end
    if type(g.WeaponData) == "table" and type(weaponName) == "string" then
      local wd = g.WeaponData[weaponName]
      if type(wd) == "table" then
        local d = tonumber(wd.Damage) or tonumber(wd.DamageAmount)
        if d and d > 0 then return d end
        local linked = wd.Projectile or (type(wd.AIData) == "table" and wd.AIData.ProjectileName) or nil
        if type(linked) == "string" and type(g.ProjectileData) == "table" and type(g.ProjectileData[linked]) == "table" then
          local ld = tonumber(g.ProjectileData[linked].Damage) or tonumber(g.ProjectileData[linked].DamageAmount)
          if ld and ld > 0 then return ld end
        end
      end
    end
    if type(g.EnemyData) == "table" and type(enemy) == "table" and type(enemy.Name) == "string" then
      local ed = g.EnemyData[enemy.Name]
      if type(ed) == "table" then
        if type(ed.WeaponData) == "table" and type(weaponName) == "string" and type(ed.WeaponData[weaponName]) == "table" then
          local wd = tonumber(ed.WeaponData[weaponName].Damage) or tonumber(ed.WeaponData[weaponName].DamageAmount)
          if wd and wd > 0 then return wd end
        end
        local d = tonumber(ed.Damage) or (type(ed.DefaultAIData) == "table" and tonumber(ed.DefaultAIData.Damage))
        if d and d > 0 then return d end
      end
    end
  end

  -- 3. Static SJSON projectile / weapon definitions.
  if sjson then
    if type(sjson.getProjectile) == "function" then
      for i = 1, #candidates do
        local pdef = sjson:getProjectile(candidates[i])
        if type(pdef) == "table" and type(pdef.Damage) == "number" and pdef.Damage > 0 then
          return pdef.Damage
        end
      end
    end
    if type(sjson.getWeapon) == "function" and type(weaponName) == "string" then
      local wdef = sjson:getWeapon(weaponName)
      if type(wdef) == "table" and type(wdef.Damage) == "number" and wdef.Damage > 0 then
        return wdef.Damage
      end
    end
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

-- D137 W5-A (Astra Major #11): Authority geometry collision probe wrapping retail
-- `rom.game.IsLocationBlocked` so `authority/server.lua` stays free of direct `rom.game` access.
function Game:IsLocationBlocked(x, y)
  local g = type(rom) == "table" and rom.game or nil
  if type(g) ~= "table" or type(g.IsLocationBlocked) ~= "function" then
    return false
  end
  return g.IsLocationBlocked({ Location = { X = x, Y = y }, CheckUnits = false }) == true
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
        local okTp = pcall(g.Teleport, { Id = heroId, OffsetX = msg.x, OffsetY = msg.y, H2TPoseStep = true })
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
        local okTp = pcall(g.Teleport, { Id = heroId, OffsetX = msg.blinkLandingPose.x, OffsetY = msg.blinkLandingPose.y })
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
        -- Register authority-spawned projectile/trap back into Adjudicate when returned.
        if self.adjudicate and type(self.adjudicate.registerProjectileOrTrap) == "function" then
          local projKey = type(spawned) == "number" and spawned
            or (type(spawned) == "table" and (spawned.projKey or spawned.ObjectId or spawned.id))
            or nil
          if projKey ~= nil then
            self.adjudicate:registerProjectileOrTrap({
              projKey = projKey,
              sourceKey = heroId,
              kind = (type(spawned) == "table" and spawned.kind == "trap") and "trap" or "proj",
              weaponName = (type(adjRes) == "table" and adjRes.sourceProjectile) or msg.weaponName,
              damage = (type(adjRes) == "table" and adjRes.effectiveBaseDamage) or 10,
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
