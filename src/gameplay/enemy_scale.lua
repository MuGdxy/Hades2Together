-- Enemy difficulty by the number of online players (D058-7, D086, user
-- decisions): a non-retail rule the user asked for, configured (config.scale)
-- and applied on the authority to the retail data. The rule only, on plain
-- unit tables; hack/enemy_scale.lua hooks it into retail SetupUnit and
-- StartEncounter.
--
-- D086: a battle's factors are fixed when it starts (a lock: online count,
-- hp and damage factors) and every enemy of the battle uses them; health is
-- never adjusted during a battle.
--
-- Health: inside retail SetupUnit, at its last step before the health block
-- (ApplyEnemyTraits, RoomLogic.lua SetupUnit), the factor multiplies the
-- unit's health data: MaxHealth, HealthBuffer, HealthBufferBonus and the
-- NewMaxHealth of its AI stages. Every override that writes absolute health
-- has run by then (the unit's SetupEvents such as Chronos' OverwriteSelf
-- MaxHealth, dream DataOverrides, elite attributes), and retail's health block
-- (the enemy health vow, Health = MaxHealth, the armor multiplier and bonus)
-- runs right after with nothing in between: the result is factor x retail.
-- SetupUnit itself can wait (the spawn presentation before, SetupAI's
-- AIWakeDelay after), so the end of SetupUnit would be too late. Units scaled
-- are exactly those retail's own enemy health vow scales (UseShrineUpgrades,
-- RoomLogic.lua SetupUnit): enemies and guardians, never NPCs, allies or
-- heroes.
--
-- A unit set up before its battle starts (pending) gets the factor once when
-- the battle takes its lock, the way retail's own Enlarge scales a live unit
-- (PowersLogic.lua PolymorphEnlargeApply): MaxHealth, Health, MaxHealthBuffer
-- and HealthBuffer by the same factor (the percentages stay), its stage
-- health too. Guardian stage lines are fractions of MaxHealth
-- (AIEndHealthThreshold), so they keep their place.
--
-- Damage: a retail outgoing damage modifier on the unit (PlayerMultiplier,
-- Multiplicative: CombatLogic.lua CalculateDamageMultipliers), so it applies
-- to hits on a hero only; factor 1 adds nothing.
local Scale = {}

Scale.DEFAULT = { enabled = true, hp = { 1.0, 1.5, 2.0, 2.5 }, damage = { 1.0, 1.0, 1.0, 1.0 } }
Scale.MODIFIER = "H2TScaleDamage"
-- Health data scaled at setup (before retail's health block).
Scale.DATA_FIELDS = { "MaxHealth", "HealthBuffer", "HealthBufferBonus" }
-- Health of a live (pending) unit, and of each of its AI stages (retail sets
-- MaxHealth = aiStage.NewMaxHealth at a guardian's stage change,
-- EventPresentation.lua, PresentationBiomeI.lua/Q.lua; EMStageDataOverrides
-- is copied over the stage under the Vow of Pain, EnemyAILogic.lua StagedAI).
Scale.UNIT_FIELDS = { "MaxHealth", "Health", "MaxHealthBuffer", "HealthBuffer" }
Scale.STAGE_FIELDS = { "NewMaxHealth" }

local function positive(v) return type(v) == "number" and v == v and v > 0 and v < math.huge end

local function list(values, default)
  local out = {}
  if type(values) ~= "table" then values = default end
  for i = 1, 16 do
    if positive(values[i]) then out[i] = values[i] end
  end
  return out
end

-- config.scale -> { enabled, hp = {..}, damage = {..} } (missing or bad
-- entries fall back to the defaults; a list may be shorter than the seats).
function Scale.settings(cfg)
  cfg = type(cfg) == "table" and cfg or {}
  return {
    enabled = cfg.enabled ~= false,
    hp = list(cfg.hp, Scale.DEFAULT.hp),
    damage = list(cfg.damage, Scale.DEFAULT.damage),
  }
end

-- The factor for n online players: entry n, else the highest entry below n,
-- else 1. Nobody online counts as one (D084: the authority waits as it is).
function Scale.factor(values, n)
  n = math.max(1, math.floor(tonumber(n) or 1))
  for i = n, 1, -1 do
    if positive(values[i]) then return values[i] end
  end
  return 1
end

-- hp, damage factors for n online players.
function Scale.factors(settings, n)
  if not settings.enabled then return 1, 1 end
  return Scale.factor(settings.hp, n), Scale.factor(settings.damage, n)
end

function Scale.eligible(unit)
  return type(unit) == "table" and unit.UseShrineUpgrades == true and positive(unit.MaxHealth)
end

local function copy(t, seen)
  if type(t) ~= "table" then return t end
  seen = seen or {}
  if seen[t] then return seen[t] end
  local out = {}
  seen[t] = out
  for k, v in pairs(t) do out[k] = copy(v, seen) end
  return setmetatable(out, getmetatable(t))
end

-- The unit's own copy of a sub-table it may share with its retail data
-- template (EnemyData[name]): never write into the template.
local function own(unit, key, template)
  local t = unit[key]
  if type(t) == "table" and type(template) == "table" and rawequal(t, template[key]) then
    t = copy(t)
    unit[key] = t
  end
  return t
end

local function scaleStages(unit, k, template)
  local stages = own(unit, "AIStages", template)
  if type(stages) ~= "table" then return end
  local tstages = type(template) == "table" and template.AIStages or nil
  for i, stage in pairs(stages) do
    if type(stage) == "table" then
      if type(tstages) == "table" and rawequal(stage, tstages[i]) then
        stage = copy(stage)
        stages[i] = stage
      end
      for _, field in ipairs(Scale.STAGE_FIELDS) do
        if positive(stage[field]) then stage[field] = stage[field] * k end
      end
      local em = stage.EMStageDataOverrides
      if type(em) == "table" then
        for _, field in ipairs(Scale.STAGE_FIELDS) do
          if positive(em[field]) then em[field] = em[field] * k end
        end
      end
    end
  end
end

local function setDamage(unit, d, template)
  if d == 1 then return end
  local mods = own(unit, "OutgoingDamageModifiers", template) or {}
  unit.OutgoingDamageModifiers = mods
  mods[#mods + 1] = { Name = Scale.MODIFIER, PlayerMultiplier = d, Multiplicative = true }
end

-- Before retail's health block, during a battle: the unit's health data (and
-- its stages') times lock.hp, its damage factor lock.damage. A unit already
-- scaled (a table retail sets up again) keeps its scale. base readback: the
-- unit's MaxHealth data before the factor. Returns true when it scaled.
function Scale.prepare(unit, lock, template)
  if not Scale.eligible(unit) or type(unit.H2TScale) == "table" then return false end
  unit.H2TScale = { hp = lock.hp, damage = lock.damage, base = unit.MaxHealth, lock = lock.id }
  if lock.hp ~= 1 then
    for _, field in ipairs(Scale.DATA_FIELDS) do
      if positive(unit[field]) then unit[field] = unit[field] * lock.hp end
    end
    scaleStages(unit, lock.hp, template)
  end
  setDamage(unit, lock.damage, template)
  return true
end

-- Before retail's health block, while no battle runs: the unit waits for the
-- next lock (its retail health stays as is). Returns true when it marked it.
function Scale.pend(unit)
  if not Scale.eligible(unit) or type(unit.H2TScale) == "table" then return false end
  unit.H2TScale = { hp = 1, damage = 1, base = unit.MaxHealth, pending = true }
  return true
end

-- A pending unit when its battle takes the lock: health, max health, armor,
-- max armor and stage health times lock.hp (the percentages stay), its damage
-- factor. Only pending units; returns true when it applied the lock.
function Scale.apply(unit, lock, template)
  local rec = type(unit) == "table" and unit.H2TScale
  if type(rec) ~= "table" or not rec.pending then return false end
  if lock.hp ~= 1 then
    for _, field in ipairs(Scale.UNIT_FIELDS) do
      if positive(unit[field]) then unit[field] = unit[field] * lock.hp end
    end
    scaleStages(unit, lock.hp, template)
  end
  setDamage(unit, lock.damage, template)
  rec.hp, rec.damage, rec.lock, rec.pending = lock.hp, lock.damage, lock.id, nil
  return true
end

-- D137 §5.1a (M-05): single-source scaleLockOnlineCount -> deterministic hp/damage lock record.
function Scale.lock(settings, onlineCount, lockId)
  local n = math.max(1, math.floor(tonumber(onlineCount) or 1))
  local hp, damage = Scale.factors(settings, n)
  return {
    id = lockId or 1,
    scaleLockOnlineCount = n,
    hp = hp,
    damage = damage,
  }
end

return Scale
