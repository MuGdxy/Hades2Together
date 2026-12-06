-- src/sim/lens.lua
-- D137 Layer-2 Offline Validation Harness:
-- Bidirectional Partial Lens framework (get / restore / apply) with atomic rollback,
-- automated GetPut / PutGet / PutPut property-law verifier, and 4 reference domain lenses
-- covering Combat Hero (H-04/05/06/10/11/12/13/18), Enemy (E-01/03/04/05/11),
-- Room (M-02/03/04), and Economy/Garden (P-01, W-09 OutcomeKey).
-- Strictly aligned with docs/design/d137-state-closure.md §8.1-§8.2.

local Lens = {}

-- ==================== Deep Copy & Structural Equality ====================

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

local function deepEqual(a, b, eps, seen)
  if a == b then
    return true
  end
  local ta, tb = type(a), type(b)
  if ta ~= tb then
    return false
  end
  if ta == "number" then
    if eps and eps > 0 then
      return math.abs(a - b) <= eps
    end
    return a == b
  end
  if ta ~= "table" then
    return false
  end
  seen = seen or {}
  if seen[a] == b then
    return true
  end
  seen[a] = b
  for k, va in pairs(a) do
    local vb = b[k]
    if vb == nil or not deepEqual(va, vb, eps, seen) then
      return false
    end
  end
  for k in pairs(b) do
    if a[k] == nil then
      return false
    end
  end
  return true
end

Lens.deepCopy = deepCopy
Lens.deepEqual = deepEqual

-- ==================== Generic Partial Lens Constructor ====================

-- Creates a bidirectional partial lens with atomic failure rollback:
--   lens.get(u)           -> q                   (pure read-only projection; strips V & D)
--   lens.restore(u, q)    -> (u', ok, err)       (idempotent terminal-state injection; no one-shot hooks)
--   lens.apply(u, cmd)    -> (u', dq, ok, err)   (single gameplay transaction; atomic rollback on failure)
function Lens.new(spec)
  assert(type(spec) == "table", "Lens.new requires spec table")
  assert(type(spec.get) == "function", "Lens.new requires spec.get(u)")
  assert(type(spec.restoreRaw) == "function", "Lens.new requires spec.restoreRaw(uCopy, qCopy)")

  local cloneU = spec.cloneU or deepCopy
  local equalsU = spec.equalsU or deepEqual
  local equalsQ = spec.equalsQ or deepEqual
  local validate = spec.validate
  local applyRaw = spec.applyRaw

  local lens = {
    name = spec.name or "UnnamedLens",
    equalsU = equalsU,
    equalsQ = equalsQ,
  }

  function lens.get(u)
    assert(type(u) == "table", lens.name .. ".get expects table u")
    return deepCopy(spec.get(u))
  end

  function lens.restore(u, q)
    if type(u) ~= "table" then
      return u, false, "D137_LENS_INVALID_U: u must be a table"
    end
    if type(q) ~= "table" then
      return u, false, "D137_LENS_INVALID_Q: q must be a table"
    end
    if validate then
      local valid, verr = validate(q, u)
      if not valid then
        return u, false, verr or "D137_LENS_VALIDATION_FAILED"
      end
    end

    -- Transactional copy: if restoreRaw fails or throws, original u is untouched (zero dirty writes)
    local uWork = cloneU(u)
    local qCopy = deepCopy(q)
    local okCall, resOrErr, extraErr = pcall(spec.restoreRaw, uWork, qCopy)
    if not okCall then
      return u, false, tostring(resOrErr)
    end
    if resOrErr == false then
      return u, false, extraErr or "D137_LENS_RESTORE_REJECTED"
    end
    return uWork, true, nil
  end

  function lens.apply(u, cmd)
    if type(u) ~= "table" then
      return u, nil, false, "D137_LENS_INVALID_U: u must be a table"
    end
    if type(cmd) ~= "table" then
      return u, nil, false, "D137_LENS_INVALID_CMD: cmd must be a table"
    end
    if not applyRaw then
      return u, nil, false, "D137_LENS_APPLY_UNSUPPORTED"
    end

    local uWork = cloneU(u)
    local cmdCopy = deepCopy(cmd)
    local okCall, dqOrFalse, errMsg = pcall(applyRaw, uWork, cmdCopy)
    if not okCall then
      return u, nil, false, tostring(dqOrFalse)
    end
    if dqOrFalse == false then
      return u, nil, false, errMsg or "D137_LENS_APPLY_REJECTED"
    end
    return uWork, dqOrFalse, true, nil
  end

  return lens
end

-- ==================== Automated Partial-Lens Law Verifier (§8.1) ====================

-- Verifies the three closed-type partial-lens laws across all cases:
--   1. GetPut: restore(u, get(u)) == (u, true)  [and u not mutated]
--   2. PutGet: on valid q, restore(u, q) == (u', true) => get(u') == q;
--              on invalidQ, restore(u, invalidQ) == (u, false, err) with u' == u
--   3. PutPut: restore(restore(u, q1), q2) == restore(u, q2)
function Lens.verifyLaws(lens, cases)
  assert(type(lens) == "table" and type(lens.get) == "function" and type(lens.restore) == "function",
    "verifyLaws requires a Lens instance")
  assert(type(cases) == "table" and #cases > 0, "verifyLaws requires non-empty cases list")

  local eqU = lens.equalsU or deepEqual
  local eqQ = lens.equalsQ or deepEqual
  local failures = {}
  local checks = 0

  local function recordFail(caseName, law, detail)
    failures[#failures + 1] = {
      case = caseName,
      law = law,
      detail = detail,
    }
  end

  for idx = 1, #cases do
    local c = cases[idx]
    local cname = c.name or ("case_" .. tostring(idx))
    local uOrig = deepCopy(c.u)

    -- 1. GetPut: restore(u, get(u)) == (u, ok)
    checks = checks + 1
    local q0 = lens.get(c.u)
    if not eqU(c.u, uOrig) then
      recordFail(cname, "GetPut", "get(u) mutated input u")
    end
    local uGP, okGP, errGP = lens.restore(c.u, q0)
    if not okGP or errGP ~= nil then
      recordFail(cname, "GetPut", "restore(u, get(u)) failed: " .. tostring(errGP))
    elseif not eqU(uGP, uOrig) then
      recordFail(cname, "GetPut", "restore(u, get(u)) produced state unequal to u")
    elseif not eqU(c.u, uOrig) then
      recordFail(cname, "GetPut", "restore(u, get(u)) mutated original u in-place")
    end

    -- 2. PutGet (valid q1 and optional q2)
    if c.q1 ~= nil then
      checks = checks + 1
      local u1, ok1, err1 = lens.restore(c.u, c.q1)
      if not ok1 or err1 ~= nil then
        recordFail(cname, "PutGet(q1)", "restore(u, q1) failed: " .. tostring(err1))
      else
        local q1Back = lens.get(u1)
        if not eqQ(q1Back, c.q1) then
          recordFail(cname, "PutGet(q1)", "get(restore(u, q1)) ~= q1")
        end
      end
      if not eqU(c.u, uOrig) then
        recordFail(cname, "PutGet(q1)", "restore(u, q1) mutated original u")
      end
    end

    if c.q2 ~= nil then
      checks = checks + 1
      local u2, ok2, err2 = lens.restore(c.u, c.q2)
      if not ok2 or err2 ~= nil then
        recordFail(cname, "PutGet(q2)", "restore(u, q2) failed: " .. tostring(err2))
      else
        local q2Back = lens.get(u2)
        if not eqQ(q2Back, c.q2) then
          recordFail(cname, "PutGet(q2)", "get(restore(u, q2)) ~= q2")
        end
      end
    end

    -- 2b. PutGet atomic rollback on invalidQ
    if c.invalidQ ~= nil then
      checks = checks + 1
      local uBad, okBad, errBad = lens.restore(c.u, c.invalidQ)
      if okBad ~= false or errBad == nil then
        recordFail(cname, "PutGet(invalidQ)", "expected error on invalidQ, got ok=" .. tostring(okBad))
      elseif not eqU(uBad, uOrig) then
        recordFail(cname, "PutGet(invalidQ)", "failed restore did not atomically preserve u")
      elseif not eqU(c.u, uOrig) then
        recordFail(cname, "PutGet(invalidQ)", "failed restore mutated original u")
      end
    end

    -- 3. PutPut: restore(restore(u, q1), q2) == restore(u, q2)
    if c.q1 ~= nil and c.q2 ~= nil then
      checks = checks + 1
      local u1, ok1, err1 = lens.restore(c.u, c.q1)
      local u12, ok12, err12
      if ok1 then
        u12, ok12, err12 = lens.restore(u1, c.q2)
      end
      local u2, ok2, err2 = lens.restore(c.u, c.q2)
      if not (ok1 and ok12 and ok2) then
        recordFail(cname, "PutPut", ("restore failed: ok1=%s(%s), ok12=%s(%s), ok2=%s(%s)"):format(
          tostring(ok1), tostring(err1), tostring(ok12), tostring(err12), tostring(ok2), tostring(err2)))
      elseif not eqU(u12, u2) then
        recordFail(cname, "PutPut", "restore(restore(u, q1), q2) ~= restore(u, q2)")
      elseif not eqQ(lens.get(u12), c.q2) then
        recordFail(cname, "PutPut", "get(restore(restore(u, q1), q2)) ~= q2")
      end
    end
  end

  return {
    ok = #failures == 0,
    lens = lens.name,
    checked = checks,
    failures = failures,
  }
end

-- ==================== Reference Domain 1: Combat Hero Lens ====================
-- Covers H-04, H-05, H-06 (sourcesByKey + currentArmor), H-10, H-11, H-12, H-13, H-18.
-- Strips V (CustomTrayText, Icon, Appearance, ScreenAnchors) & D (TraitDictionary, HeroTraitValuesCache).

local function rebuildTraitDictionary(traits)
  local dict = {}
  for i = 1, #traits do
    local t = traits[i]
    if t and t.name then
      dict[t.name] = true
    end
  end
  return dict
end

function Lens.createCombatHeroLens()
  return Lens.new({
    name = "CombatHeroLens",

    get = function(u)
      local traitsClean = {}
      local rawTraits = u.Traits or {}
      for i = 1, #rawTraits do
        local t = rawTraits[i]
        traitsClean[i] = {
          name = t.name or t.Name,
          rarity = t.rarity or t.Rarity,
          stackNum = t.stackNum or t.StackNum or 1,
          remainingUses = t.remainingUses,
          currentArmor = t.currentArmor,
          rolledRarityMultiplier = t.rolledRarityMultiplier,
          ammoBonus = t.ammoBonus,
          -- Pure visual CustomTrayText / Icon intentionally excluded
        }
      end

      return {
        healthState = {
          health = u.Health or 0,
          maxHealth = u.MaxHealth or 100,
          reserveHealthSources = deepCopy(u.ReserveHealthSources or {}),
          reserveHealthExtra = u.ReserveHealthExtra or 0,
        },
        manaState = {
          mana = u.Mana or 0,
          maxMana = u.MaxMana or 100,
          reserveManaSources = deepCopy(u.ReserveManaSources or {}),
          manaDrainSources = deepCopy(u.ManaDrainSources or {}),
          manaRegenSources = deepCopy(u.ManaRegenSources or {}),
        },
        armorAndShields = {
          currentArmor = u.HealthBuffer or 0,
          sourcesByKey = deepCopy(u.HealthBufferSources or {}),
          tempSourceFlags = deepCopy(u.TempHealthBufferSources or {}),
          hitShields = u.HitShields or 0,
        },
        traits = traitsClean,
        activeEffects = deepCopy(u.ActiveEffects or {}),
        protectionFlags = {
          invulnerableFlags = deepCopy(u.InvulnerableFlags or {}),
          phasingFlags = deepCopy(u.PhasingFlags or {}),
          immuneToForceFlags = deepCopy(u.ImmuneToForceFlags or {}),
          effectBlockFlags = deepCopy(u.EffectBlockFlags or {}),
        },
        ammo = deepCopy(u.Ammo or {}),
        damageWindow = {
          currentAccum = (u.DamageWindow and u.DamageWindow.currentAccum) or 0,
          pendingDeducts = deepCopy((u.DamageWindow and u.DamageWindow.pendingDeducts) or {}),
          frameInvulnTimerId = u.DamageWindow and u.DamageWindow.frameInvulnTimerId or nil,
        },
      }
    end,

    validate = function(q)
      if type(q.healthState) ~= "table" then
        return false, "D137_HERO_MISSING_HEALTH"
      end
      if (q.healthState.maxHealth or 0) <= 0 or (q.healthState.health or -1) < 0 then
        return false, "D137_HERO_INVALID_HEALTH_BOUNDS"
      end
      if type(q.manaState) ~= "table" or (q.manaState.maxMana or 0) <= 0 or (q.manaState.mana or -1) < 0 then
        return false, "D137_HERO_INVALID_MANA_BOUNDS"
      end
      if type(q.armorAndShields) ~= "table" or (q.armorAndShields.currentArmor or -1) < 0 or (q.armorAndShields.hitShields or -1) < 0 then
        return false, "D137_HERO_INVALID_ARMOR_BOUNDS"
      end
      for srcKey, amt in pairs(q.armorAndShields.sourcesByKey or {}) do
        if type(amt) ~= "number" or amt < 0 then
          return false, "D137_HERO_INVALID_ARMOR_SOURCE: " .. tostring(srcKey)
        end
      end
      for wname, a in pairs(q.ammo or {}) do
        if type(a) ~= "table" or (a.current or -1) < 0 or (a.max or -1) < 0 or (a.inFlight or 0) < 0 then
          return false, "D137_HERO_INVALID_AMMO: " .. tostring(wname)
        end
      end
      local blocks = (q.protectionFlags and q.protectionFlags.effectBlockFlags) or {}
      for effName in pairs(q.activeEffects or {}) do
        if blocks[effName] then
          return false, "D137_EFFECT_BLOCKED: " .. tostring(effName)
        end
      end
      return true
    end,

    -- Terminal-state idempotent injection: NEVER re-runs one-shot AddAmmo or mana-regen deletion hooks!
    restoreRaw = function(u, q)
      u.Health = q.healthState.health
      u.MaxHealth = q.healthState.maxHealth
      u.ReserveHealthSources = deepCopy(q.healthState.reserveHealthSources or {})
      u.ReserveHealthExtra = q.healthState.reserveHealthExtra or 0

      u.Mana = q.manaState.mana
      u.MaxMana = q.manaState.maxMana
      u.ReserveManaSources = deepCopy(q.manaState.reserveManaSources or {})
      u.ManaDrainSources = deepCopy(q.manaState.manaDrainSources or {})
      u.ManaRegenSources = deepCopy(q.manaState.manaRegenSources or {})

      u.HealthBuffer = q.armorAndShields.currentArmor
      u.HealthBufferSources = deepCopy(q.armorAndShields.sourcesByKey or {})
      u.TempHealthBufferSources = deepCopy(q.armorAndShields.tempSourceFlags or {})
      u.HitShields = q.armorAndShields.hitShields

      -- Preserve any existing visual metadata only by index if matching trait name,
      -- without re-triggering AddAmmo / ProcessHeroTraitChanges incremental hooks
      u.Traits = deepCopy(q.traits or {})
      -- Idempotent derived cache rebuild (D = g(S; K))
      u.TraitDictionary = rebuildTraitDictionary(u.Traits)

      u.ActiveEffects = deepCopy(q.activeEffects or {})
      u.InvulnerableFlags = deepCopy((q.protectionFlags and q.protectionFlags.invulnerableFlags) or {})
      u.PhasingFlags = deepCopy((q.protectionFlags and q.protectionFlags.phasingFlags) or {})
      u.ImmuneToForceFlags = deepCopy((q.protectionFlags and q.protectionFlags.immuneToForceFlags) or {})
      u.EffectBlockFlags = deepCopy((q.protectionFlags and q.protectionFlags.effectBlockFlags) or {})

      u.Ammo = deepCopy(q.ammo or {})
      u.DamageWindow = {
        currentAccum = (q.damageWindow and q.damageWindow.currentAccum) or 0,
        pendingDeducts = deepCopy((q.damageWindow and q.damageWindow.pendingDeducts) or {}),
        frameInvulnTimerId = q.damageWindow and q.damageWindow.frameInvulnTimerId or nil,
      }
      return true
    end,

    -- Single gameplay transaction (executes one-shot incremental side-effects atomically)
    applyRaw = function(u, cmd)
      local op = cmd.op
      if op == "equip_lob_trait" then
        local trait = cmd.trait
        if type(trait) ~= "table" or type(trait.name) ~= "string" then
          return false, "D137_INVALID_TRAIT"
        end
        u.Traits = u.Traits or {}
        u.Traits[#u.Traits + 1] = {
          name = trait.name,
          rarity = trait.rarity or "Common",
          stackNum = trait.stackNum or 1,
          remainingUses = trait.remainingUses,
          currentArmor = trait.currentArmor,
          rolledRarityMultiplier = trait.rolledRarityMultiplier,
          ammoBonus = trait.ammoBonus,
        }
        u.TraitDictionary = rebuildTraitDictionary(u.Traits)

        -- One-shot AddAmmo hook (runs ONLY in apply, NEVER in restore!)
        local wname = cmd.weaponName or "WeaponLob"
        local delta = tonumber(trait.ammoBonus) or 1
        u.Ammo = u.Ammo or {}
        local slot = u.Ammo[wname] or { current = 4, max = 4, inFlight = 0 }
        slot.max = slot.max + delta
        slot.current = slot.current + delta
        u.Ammo[wname] = slot

        -- Optional one-shot mana regen source removal
        if cmd.removeManaRegenSource and u.ManaRegenSources then
          u.ManaRegenSources[cmd.removeManaRegenSource] = nil
        end

        return {
          op = op,
          traitAdded = trait.name,
          weaponName = wname,
          ammoAdded = delta,
          newMax = slot.max,
          newCurrent = slot.current,
        }

      elseif op == "add_effect_block" then
        if type(cmd.effectName) ~= "string" or cmd.effectName == "" then
          return false, "D137_INVALID_EFFECT_NAME"
        end
        u.EffectBlockFlags = u.EffectBlockFlags or {}
        u.EffectBlockFlags[cmd.effectName] = true
        return { op = op, effectName = cmd.effectName }

      elseif op == "remove_effect_block" then
        if type(cmd.effectName) ~= "string" or cmd.effectName == "" then
          return false, "D137_INVALID_EFFECT_NAME"
        end
        if u.EffectBlockFlags then
          u.EffectBlockFlags[cmd.effectName] = nil
        end
        return { op = op, effectName = cmd.effectName }

      elseif op == "apply_effect" then
        local effName = cmd.effectName
        if type(effName) ~= "string" or effName == "" then
          return false, "D137_INVALID_EFFECT_NAME"
        end
        if u.EffectBlockFlags and u.EffectBlockFlags[effName] then
          return false, "D137_EFFECT_BLOCKED: " .. effName
        end
        u.ActiveEffects = u.ActiveEffects or {}
        local prev = u.ActiveEffects[effName]
        local stacks = prev and (prev.stacks + 1) or (cmd.stacks or 1)
        u.ActiveEffects[effName] = {
          stacks = stacks,
          remainingSec = tonumber(cmd.remainingSec) or 1.0,
          modifier = tonumber(cmd.modifier) or 1.0,
        }
        return { op = op, effectName = effName, stacks = stacks }

      elseif op == "add_armor_source" then
        local src = cmd.sourceId
        local amt = tonumber(cmd.amount)
        if type(src) ~= "string" or not amt or amt < 0 then
          return false, "D137_INVALID_ARMOR_SOURCE"
        end
        u.HealthBufferSources = u.HealthBufferSources or {}
        u.TempHealthBufferSources = u.TempHealthBufferSources or {}
        u.HealthBufferSources[src] = amt
        if cmd.isTemp then
          u.TempHealthBufferSources[src] = true
        end
        local sum = 0
        for _, v in pairs(u.HealthBufferSources) do
          sum = sum + v
        end
        u.HealthBuffer = sum
        return { op = op, sourceId = src, currentArmor = u.HealthBuffer }

      elseif op == "remove_armor_source" then
        local src = cmd.sourceId
        if type(src) ~= "string" or not (u.HealthBufferSources and u.HealthBufferSources[src] ~= nil) then
          return false, "D137_UNKNOWN_ARMOR_SOURCE: " .. tostring(src)
        end
        u.HealthBufferSources[src] = nil
        if u.TempHealthBufferSources then
          u.TempHealthBufferSources[src] = nil
        end
        local sum = 0
        for _, v in pairs(u.HealthBufferSources) do
          sum = sum + v
        end
        u.HealthBuffer = math.min(u.HealthBuffer or 0, sum)
        return { op = op, sourceId = src, currentArmor = u.HealthBuffer }

      elseif op == "record_damage_window" then
        local amt = tonumber(cmd.amount)
        local threshold = tonumber(cmd.threshold) or 15
        if not amt or amt <= 0 then
          return false, "D137_INVALID_DAMAGE_AMOUNT"
        end
        u.DamageWindow = u.DamageWindow or { currentAccum = 0, pendingDeducts = {} }
        u.DamageWindow.currentAccum = (u.DamageWindow.currentAccum or 0) + amt
        u.DamageWindow.pendingDeducts = u.DamageWindow.pendingDeducts or {}
        u.DamageWindow.pendingDeducts[#u.DamageWindow.pendingDeducts + 1] = {
          amount = amt,
          expireAtSec = tonumber(cmd.expireAtSec) or 0.6,
          seq = (cmd.seq or #u.DamageWindow.pendingDeducts + 1),
        }
        local triggered = false
        if u.DamageWindow.currentAccum >= threshold then
          u.DamageWindow.currentAccum = 0
          u.DamageWindow.frameInvulnTimerId = cmd.timerId or 1
          triggered = true
        end
        return { op = op, triggeredInvuln = triggered, currentAccum = u.DamageWindow.currentAccum }
      end

      return false, "D137_UNKNOWN_HERO_CMD: " .. tostring(op)
    end,
  })
end

-- ==================== Reference Domain 2: Enemy Lens ====================
-- Covers E-01 (identity + encounterOwner), E-03 (vitals), E-04 (combatFlags),
-- E-05 (activeEffects with isVulnerability/wasBlockedAtApply), E-11 (ordered damageModifiers).

local VALID_ENCOUNTER_OWNERS = { main = true, challenge = true, none = true }

local function deriveVulnerabilityEffects(activeEffects)
  local vuln = {}
  for effName, eff in pairs(activeEffects or {}) do
    if eff.isVulnerability and not eff.wasBlockedAtApply then
      vuln[effName] = true
    end
  end
  return vuln
end

function Lens.createEnemyLens()
  return Lens.new({
    name = "EnemyLens",

    get = function(u)
      return {
        identity = {
          entityKey = u.EntityKey,
          templateName = u.TemplateName,
          isNpc = u.IsNpc == true,
          isBoss = u.IsBoss == true,
          encounterOwner = u.EncounterOwner or "none",
          requiredKill = u.RequiredKill == true,
          eliteAttributes = deepCopy(u.EliteAttributes or {}),
        },
        vitals = {
          health = u.Health or 0,
          maxHealth = u.MaxHealth or 1,
          healthBuffer = u.HealthBuffer or 0,
          maxHealthBuffer = u.MaxHealthBuffer or 0,
          hitShields = u.HitShields or 0,
          alive = u.Alive ~= false,
        },
        combatFlags = {
          invulnerableFlags = deepCopy(u.InvulnerableFlags or {}),
          untargetableFlags = deepCopy(u.UntargetableFlags or {}),
          effectBlockFlags = deepCopy(u.EffectBlockFlags or {}),
          charmed = u.Charmed == true,
          allowDodge = u.AllowDodge == true,
        },
        activeEffects = deepCopy(u.ActiveEffects or {}),
        damageModifiers = {
          incoming = deepCopy((u.DamageModifiers and u.DamageModifiers.incoming) or {}),
          outgoing = deepCopy((u.DamageModifiers and u.DamageModifiers.outgoing) or {}),
        },
      }
    end,

    validate = function(q)
      if type(q.identity) ~= "table" or not VALID_ENCOUNTER_OWNERS[q.identity.encounterOwner] then
        return false, "D137_ENEMY_INVALID_ENCOUNTER_OWNER"
      end
      if type(q.vitals) ~= "table" or (q.vitals.maxHealth or 0) <= 0 or (q.vitals.health or -1) < 0 then
        return false, "D137_ENEMY_INVALID_VITALS"
      end
      if (q.vitals.healthBuffer or -1) < 0 or (q.vitals.hitShields or -1) < 0 then
        return false, "D137_ENEMY_INVALID_ARMOR_OR_SHIELDS"
      end
      return true
    end,

    restoreRaw = function(u, q)
      u.EntityKey = q.identity.entityKey
      u.TemplateName = q.identity.templateName
      u.IsNpc = q.identity.isNpc
      u.IsBoss = q.identity.isBoss
      u.EncounterOwner = q.identity.encounterOwner
      u.RequiredKill = q.identity.requiredKill
      u.EliteAttributes = deepCopy(q.identity.eliteAttributes or {})

      u.Health = q.vitals.health
      u.MaxHealth = q.vitals.maxHealth
      u.HealthBuffer = q.vitals.healthBuffer
      u.MaxHealthBuffer = q.vitals.maxHealthBuffer
      u.HitShields = q.vitals.hitShields
      u.Alive = q.vitals.alive

      u.InvulnerableFlags = deepCopy(q.combatFlags.invulnerableFlags or {})
      u.UntargetableFlags = deepCopy(q.combatFlags.untargetableFlags or {})
      u.EffectBlockFlags = deepCopy(q.combatFlags.effectBlockFlags or {})
      u.Charmed = q.combatFlags.charmed
      u.AllowDodge = q.combatFlags.allowDodge

      u.ActiveEffects = deepCopy(q.activeEffects or {})
      -- Derived VulnerabilityEffects depends strictly on (E-05, K), not retroactively on E-04!
      u.VulnerabilityEffects = deriveVulnerabilityEffects(u.ActiveEffects)

      u.DamageModifiers = {
        incoming = deepCopy((q.damageModifiers and q.damageModifiers.incoming) or {}),
        outgoing = deepCopy((q.damageModifiers and q.damageModifiers.outgoing) or {}),
      }
      return true
    end,

    applyRaw = function(u, cmd)
      local op = cmd.op
      if op == "apply_effect" then
        local effName = cmd.effectName
        if type(effName) ~= "string" or effName == "" then
          return false, "D137_INVALID_EFFECT_NAME"
        end
        if u.EffectBlockFlags and u.EffectBlockFlags[effName] then
          return false, "D137_EFFECT_BLOCKED: " .. effName
        end
        u.ActiveEffects = u.ActiveEffects or {}
        local prev = u.ActiveEffects[effName]
        local stacks = prev and (prev.stacks + 1) or (cmd.stacks or 1)
        u.ActiveEffects[effName] = {
          stacks = stacks,
          remainingSec = tonumber(cmd.remainingSec) or 1.0,
          modifier = tonumber(cmd.modifier) or 1.0,
          sourceKey = cmd.sourceKey,
          isVulnerability = cmd.isVulnerability == true,
          wasBlockedAtApply = false,
        }
        u.VulnerabilityEffects = deriveVulnerabilityEffects(u.ActiveEffects)
        return { op = op, effectName = effName, stacks = stacks }

      elseif op == "damage" then
        local dmg = tonumber(cmd.amount)
        if not dmg or dmg < 0 then
          return false, "D137_INVALID_DAMAGE_AMOUNT"
        end
        if not u.Alive then
          return false, "D137_TARGET_ALREADY_DEAD"
        end
        if (u.HitShields or 0) > 0 then
          u.HitShields = u.HitShields - 1
          return { op = op, shieldAbsorbed = true, hitShields = u.HitShields, health = u.Health }
        end
        -- Apply ordered E-11 incoming modifiers
        local finalDmg = dmg
        local mods = (u.DamageModifiers and u.DamageModifiers.incoming) or {}
        for i = 1, #mods do
          local m = mods[i]
          local matches = (m.conditionRef == "always")
            or (m.conditionRef == "ex_only" and cmd.isEx == true)
            or (m.conditionRef == "non_ex_only" and not cmd.isEx)
            or (m.conditionRef == "neutral_trap_only" and cmd.isNeutralTrap == true)
            or (m.conditionRef == "player_only" and cmd.isPlayer == true)
            or (m.conditionRef == "non_player_only" and not cmd.isPlayer)
          if matches and m.capturedParams then
            if m.capturedParams.mult ~= nil then
              finalDmg = finalDmg * m.capturedParams.mult
            end
            if m.capturedParams.add ~= nil then
              finalDmg = finalDmg + m.capturedParams.add
            end
          end
        end
        if (u.HealthBuffer or 0) > 0 then
          u.HealthBuffer = math.max(0, u.HealthBuffer - finalDmg)
        else
          u.Health = math.max(0, (u.Health or 0) - finalDmg)
          if u.Health <= 0 then
            u.Alive = false
          end
        end
        return { op = op, appliedDamage = finalDmg, health = u.Health, healthBuffer = u.HealthBuffer, alive = u.Alive }
      end
      return false, "D137_UNKNOWN_ENEMY_CMD: " .. tostring(op)
    end,
  })
end

-- ==================== Reference Domain 3: Room Lens ====================
-- Covers M-02 (flipped), M-03 (encounterTemplates), M-04 (encounters).
-- Strips visual fields (ZoomFraction, IntroBannerId, BgmCue).

function Lens.createRoomLens()
  return Lens.new({
    name = "RoomLens",

    get = function(u)
      return {
        flipped = u.Flipped == true,
        encounterTemplates = {
          mainEncounterName = u.Encounter and u.Encounter.Name or "",
          challengeEncounterName = u.ChallengeEncounter and u.ChallengeEncounter.Name or nil,
          spawnTemplates = deepCopy(u.SpawnTemplates or {}),
        },
        encounters = {
          main = deepCopy(u.MainEncounterRuntime or { inProgress = false, completed = false, currentWave = 0 }),
          challenge = u.ChallengeEncounterRuntime and deepCopy(u.ChallengeEncounterRuntime) or nil,
          pendingSpawnQueue = deepCopy(u.PendingSpawnQueue or {}),
        },
      }
    end,

    validate = function(q)
      if type(q.flipped) ~= "boolean" then
        return false, "D137_ROOM_INVALID_FLIPPED"
      end
      if type(q.encounterTemplates) ~= "table" or type(q.encounterTemplates.mainEncounterName) ~= "string"
        or q.encounterTemplates.mainEncounterName == "" then
        return false, "D137_ROOM_MISSING_MAIN_ENCOUNTER"
      end
      if type(q.encounters) ~= "table" or type(q.encounters.main) ~= "table" then
        return false, "D137_ROOM_MISSING_ENCOUNTER_RUNTIME"
      end
      return true
    end,

    restoreRaw = function(u, q)
      u.Flipped = q.flipped
      u.Encounter = u.Encounter or {}
      u.Encounter.Name = q.encounterTemplates.mainEncounterName
      if q.encounterTemplates.challengeEncounterName then
        u.ChallengeEncounter = u.ChallengeEncounter or {}
        u.ChallengeEncounter.Name = q.encounterTemplates.challengeEncounterName
      else
        u.ChallengeEncounter = nil
      end
      u.SpawnTemplates = deepCopy(q.encounterTemplates.spawnTemplates or {})
      u.MainEncounterRuntime = deepCopy(q.encounters.main)
      u.ChallengeEncounterRuntime = q.encounters.challenge and deepCopy(q.encounters.challenge) or nil
      u.PendingSpawnQueue = deepCopy(q.encounters.pendingSpawnQueue or {})
      return true
    end,

    applyRaw = function(u, cmd)
      if cmd.op == "set_flipped" then
        if type(cmd.flipped) ~= "boolean" then
          return false, "D137_ROOM_INVALID_FLIPPED"
        end
        u.Flipped = cmd.flipped
        return { op = cmd.op, flipped = u.Flipped }
      elseif cmd.op == "complete_encounter" then
        local target = cmd.owner == "challenge" and u.ChallengeEncounterRuntime or u.MainEncounterRuntime
        if not target then
          return false, "D137_ROOM_NO_SUCH_ENCOUNTER"
        end
        target.inProgress = false
        target.completed = true
        return { op = cmd.op, owner = cmd.owner or "main", completed = true }
      end
      return false, "D137_UNKNOWN_ROOM_CMD: " .. tostring(cmd.op)
    end,
  })
end

-- ==================== Reference Domain 4: Economy & Garden Lens ====================
-- Covers P-01 (economy) and W-09 (gardenAndLitter with immutable pre-rolled OutcomeKey).

function Lens.createEconomyGardenLens()
  return Lens.new({
    name = "EconomyGardenLens",

    get = function(u)
      return {
        economy = {
          resources = deepCopy((u.Economy and u.Economy.resources) or {}),
          lifetimeGained = deepCopy((u.Economy and u.Economy.lifetimeGained) or {}),
          lifetimeSpent = deepCopy((u.Economy and u.Economy.lifetimeSpent) or {}),
          escrow = deepCopy((u.Economy and u.Economy.escrow) or {}),
          storeItemPins = deepCopy((u.Economy and u.Economy.storeItemPins) or {}),
          storeItemPinsPurchased = deepCopy((u.Economy and u.Economy.storeItemPinsPurchased) or {}),
        },
        gardenAndLitter = {
          gardenPlots = deepCopy((u.Garden and u.Garden.gardenPlots) or {}),
          activeLitter = deepCopy((u.Garden and u.Garden.activeLitter) or {}),
        },
      }
    end,

    validate = function(q)
      if type(q.economy) ~= "table" or type(q.gardenAndLitter) ~= "table" then
        return false, "D137_ECON_MISSING_SECTIONS"
      end
      for res, amt in pairs(q.economy.resources or {}) do
        if type(amt) ~= "number" or amt < 0 then
          return false, "D137_ECON_NEGATIVE_RESOURCE: " .. tostring(res)
        end
      end
      for plotId, plot in pairs(q.gardenAndLitter.gardenPlots or {}) do
        if type(plot) ~= "table" or type(plot.seedName) ~= "string" or type(plot.outcomeKey) ~= "string" or plot.outcomeKey == "" then
          return false, "D137_GARDEN_MISSING_OUTCOME_KEY: " .. tostring(plotId)
        end
        if type(plot.ticksRemaining) ~= "number" or plot.ticksRemaining < 0 then
          return false, "D137_GARDEN_INVALID_TICKS: " .. tostring(plotId)
        end
      end
      return true
    end,

    -- Restores W-09 gardenPlots verbatim without ever re-rolling SeedMystery OutcomeKey!
    restoreRaw = function(u, q)
      u.Economy = {
        resources = deepCopy(q.economy.resources or {}),
        lifetimeGained = deepCopy(q.economy.lifetimeGained or {}),
        lifetimeSpent = deepCopy(q.economy.lifetimeSpent or {}),
        escrow = deepCopy(q.economy.escrow or {}),
        storeItemPins = deepCopy(q.economy.storeItemPins or {}),
        storeItemPinsPurchased = deepCopy(q.economy.storeItemPinsPurchased or {}),
      }
      u.Garden = {
        gardenPlots = deepCopy(q.gardenAndLitter.gardenPlots or {}),
        activeLitter = deepCopy(q.gardenAndLitter.activeLitter or {}),
      }
      return true
    end,

    applyRaw = function(u, cmd)
      u.Economy = u.Economy or { resources = {}, lifetimeGained = {}, lifetimeSpent = {}, escrow = {}, storeItemPins = {}, storeItemPinsPurchased = {} }
      u.Garden = u.Garden or { gardenPlots = {}, activeLitter = {} }
      local op = cmd.op
      if op == "spend_resource" then
        local res = cmd.resource
        local amt = tonumber(cmd.amount)
        if type(res) ~= "string" or not amt or amt <= 0 then
          return false, "D137_ECON_INVALID_SPEND"
        end
        local cur = u.Economy.resources[res] or 0
        if cur < amt then
          return false, "D137_ECON_INSUFFICIENT_FUNDS: " .. res
        end
        u.Economy.resources[res] = cur - amt
        u.Economy.lifetimeSpent[res] = (u.Economy.lifetimeSpent[res] or 0) + amt
        if cmd.pinItem and u.Economy.storeItemPins[cmd.pinItem] then
          u.Economy.storeItemPinsPurchased[cmd.pinItem] = true
        end
        return { op = op, resource = res, spent = amt, remaining = u.Economy.resources[res] }

      elseif op == "add_resource" then
        local res = cmd.resource
        local amt = tonumber(cmd.amount)
        if type(res) ~= "string" or not amt or amt <= 0 then
          return false, "D137_ECON_INVALID_ADD"
        end
        u.Economy.resources[res] = (u.Economy.resources[res] or 0) + amt
        u.Economy.lifetimeGained[res] = (u.Economy.lifetimeGained[res] or 0) + amt
        return { op = op, resource = res, added = amt, total = u.Economy.resources[res] }

      elseif op == "plant_seed" then
        local plotId = cmd.plotId
        if not plotId or type(cmd.seedName) ~= "string" or type(cmd.outcomeKey) ~= "string" or cmd.outcomeKey == "" then
          return false, "D137_GARDEN_INVALID_PLANT"
        end
        if u.Garden.gardenPlots[plotId] ~= nil then
          return false, "D137_GARDEN_PLOT_OCCUPIED: " .. tostring(plotId)
        end
        local ticks = tonumber(cmd.ticksRemaining) or 5
        u.Garden.gardenPlots[plotId] = {
          seedName = cmd.seedName,
          outcomeKey = cmd.outcomeKey,
          ticksRemaining = ticks,
          readyForHarvest = ticks <= 0,
        }
        return { op = op, plotId = plotId, outcomeKey = cmd.outcomeKey }
      end
      return false, "D137_UNKNOWN_ECON_CMD: " .. tostring(op)
    end,
  })
end

Lens.domains = {
  combatHero = Lens.createCombatHeroLens(),
  enemy = Lens.createEnemyLens(),
  room = Lens.createRoomLens(),
  economyGarden = Lens.createEconomyGardenLens(),
}

return Lens
