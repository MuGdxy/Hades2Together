-- Enemy difficulty by the online count (D058-7: src/gameplay/enemy_scale.lua,
-- src/hack/enemy_scale.lua; docs/scale.md) on the installed retail scripts:
-- the whole stock script tree (tests/lib/stock_world.lua), retail SetupUnit,
-- the retail enemy data (DeepCopyTable(EnemyData[name]) as retail spawns a
-- unit) and retail CalculateDamageMultipliers unchanged; the authority's
-- ApplyEnemyTraits hook (inside retail SetupUnit) and step are the real Game part methods.
--   luatex --luaonly tests/enemy_scale.lua <Content/Scripts>
-- Every check is pre-state (written directly) -> one action (retail SetupUnit,
-- an online count change through the authority step, a retail damage
-- calculation) -> readback.
local scripts = assert(arg[1], "pass the installed Content/Scripts directory")
local g = dofile("tests/lib/stock_world.lua")(scripts)
local function noop() end

local config = {}
local env = setmetatable({ config = config, rom = { game = g, log = { warning = error, info = noop } } }, { __index = _G })
local modules = {}
function env.import(path)
  if not modules[path] then modules[path] = assert(loadfile("src/" .. path, "t", env))() end
  return modules[path]
end
local Scale = env.import("gameplay/enemy_scale.lua")
local Part = env.import("hack/enemy_scale.lua")
local Hooks = env.import("hack/hooks.lua")

local passed, failed = 0, 0
local function eq(a, b, what) if a ~= b then error(("%s: expected %s, got %s"):format(what, tostring(b), tostring(a)), 2) end end
local function near(a, b, what)
  if type(a) ~= "number" or math.abs(a - b) > 1e-6 * math.max(1, math.abs(b)) then
    error(("%s: expected %s, got %s"):format(what, tostring(b), tostring(a)), 2)
  end
end
local function check(name, fn)
  local ok, err = xpcall(fn, debug.traceback)
  if ok then passed = passed + 1; print("ok   " .. name)
  else failed = failed + 1; print("FAIL " .. name .. "\n" .. tostring(err)) end
end

-- ---- a world: retail GameStateInit, a night, a hero, a combat room ----------
g.wait, g.waitUntil, g.thread = noop, noop, noop
g.GameState = {}
g.GameStateInit()
g.InitializeMetaUpgradeState()
g.CurrentRun = {}
g.RunStateInit()
g.MapStateInit()
g.SessionMapStateInit()
g.SessionState = g.SessionState or { MapLoads = 1 }
-- The map-load tables retail OnAnyLoad makes (RoomLogic.lua:185-194).
g.ActiveEnemies, g.RequiredKillEnemies, g.ActiveGroupAIs, g.SurroundEnemiesAttacking = {}, {}, {}, {}
g.MapState.RoomRequiredObjects, g.LootObjects, g.CombatPresentationDeferredHealthBars = {}, {}, {}
local hero = g.CreateNewHero(nil, { WeaponName = g.HeroData.DefaultWeapon })
hero.ObjectId = 40000
g.CurrentRun.Hero = hero
g.CurrentRun.CurrentRoom = { Name = "F_Combat01", Encounter = { Name = "Generated" }, EliteAttributes = {} }

-- ---- the authority: the Game part with an online roster ---------------------
local online = { 1 }
local game = setmetatable({ session = { role = "serve" } }, { __index = Part.methods })
function game:OnlineSeats() return online end
local reg = Hooks.new()
Hooks.sync(reg, g, "scale", game:EnemyScaleHooks())

local nextId = 500000
-- A unit as retail spawns it (DeepCopyTable of its data) through retail SetupUnit.
local function spawn(name)
  local unit = g.DeepCopyTable(g.EnemyData[name])
  nextId = nextId + 1
  unit.ObjectId = nextId
  g.SetupUnit(unit, g.CurrentRun, { IgnoreAI = true, IgnorePackages = true })
  return unit
end
-- The same unit with the hook out of the chain (retail alone).
local function retail(name)
  Hooks.remove(reg, g, "ApplyEnemyTraits", "scale")
  local unit = spawn(name)
  g.ActiveEnemies[unit.ObjectId] = nil
  Hooks.sync(reg, g, "scale", game:EnemyScaleHooks())
  return unit
end
local function step(seats)
  online = seats
  game:UpdateEnemyScale()
end
local function reset(cfg)
  for k in pairs(config) do config[k] = nil end
  for k, v in pairs(cfg or {}) do config[k] = v end
  game.enemyScale = nil
  for id in pairs(g.ActiveEnemies) do g.ActiveEnemies[id] = nil end
  g.CurrentRun.CurrentRoom.Encounter = { Name = "Generated" }
end

check("settings: defaults, entry per online count, the last entry beyond the table, nobody online counts as one", function()
  local s = Scale.settings(nil)
  eq(s.enabled, true, "enabled by default")
  eq(Scale.factor(s.hp, 1), 1.0, "1 online")
  eq(Scale.factor(s.hp, 2), 1.5, "2 online")
  eq(Scale.factor(s.hp, 4), 2.5, "4 online")
  eq(Scale.factor(s.hp, 6), 2.5, "6 online: the last entry")
  eq(Scale.factor(s.hp, 0), 1.0, "nobody online")
  eq(Scale.factor(s.damage, 3), 1.0, "damage 1 by default")
  local short = Scale.settings({ hp = { 1, 1.2 }, damage = { 1, 0, "x", 3 } })
  eq(Scale.factor(short.hp, 3), 1.2, "short table")
  eq(Scale.factor(short.damage, 2), 1, "bad entry falls back to the entry below")
  eq(Scale.factor(short.damage, 4), 3, "entry 4")
  local hp, d = Scale.factors(Scale.settings({ enabled = false }), 4)
  eq(hp, 1, "disabled hp"); eq(d, 1, "disabled damage")
end)

check("retail SetupUnit: 2 online -> MaxHealth and Health are factor x retail, the data template unchanged", function()
  reset()
  step({ 1, 2 })
  local base = retail("Brawler")
  local unit = spawn("Brawler")
  eq(g.EnemyData.Brawler.MaxHealth, 255, "EnemyData.Brawler untouched")
  near(unit.MaxHealth, base.MaxHealth * 1.5, "MaxHealth")
  near(unit.Health, unit.MaxHealth, "Health = MaxHealth at setup")
  near(unit.H2TScale.base, base.MaxHealth, "base readback: retail MaxHealth")
  eq(unit.H2TScale.hp, 1.5, "factor readback")
  eq(g.ActiveEnemies[unit.ObjectId], unit, "retail registered the unit")
  -- A table retail sets up again keeps its scale (no compounding).
  g.SetupUnit(unit, g.CurrentRun, { IgnoreAI = true, IgnorePackages = true })
  near(unit.MaxHealth, base.MaxHealth * 1.5, "MaxHealth after a second SetupUnit")
end)

check("retail SetupUnit: 1 online -> retail values exactly", function()
  reset()
  step({ 1 })
  local base = retail("Brawler")
  local unit = spawn("Brawler")
  near(unit.MaxHealth, base.MaxHealth, "MaxHealth")
end)

check("retail SetupUnit: the enemy health vow still applies on top (factor x retail with the vow)", function()
  reset()
  local vow = g.MetaUpgradeData.EnemyHealthShrineUpgrade
  local saved = vow.ChangeValue
  vow.ChangeValue = 1.3
  step({ 1, 2, 3 })
  local base = retail("Brawler")
  local unit = spawn("Brawler")
  vow.ChangeValue = saved
  near(base.MaxHealth, 255 * 1.3, "retail with the vow")
  near(unit.MaxHealth, 255 * 1.3 * 2.0, "3 online with the vow")
end)

check("retail SetupUnit: armor (HealthBuffer) is factor x retail, an encounter bonus included", function()
  reset()
  step({ 1, 2 })
  local base = retail("Brawler_Elite")
  local unit = spawn("Brawler_Elite")
  assert(base.HealthBuffer and base.HealthBuffer > 0, "the elite has armor")
  near(unit.HealthBuffer, base.HealthBuffer * 1.5, "HealthBuffer")
  -- An encounter's HealthBufferMultiplier/Bonus (EncounterData_Challenge.lua) on top.
  local function withBonus(u)
    u.HealthBufferMultiplier, u.HealthBufferBonus = 4, 2000
  end
  local data = g.EnemyData.Brawler_Elite
  local copy = g.DeepCopyTable(data); withBonus(copy); g.EnemyData.H2TBonusElite = copy
  local b = retail("H2TBonusElite")
  local s = spawn("H2TBonusElite")
  g.EnemyData.H2TBonusElite = nil
  near(b.HealthBuffer, 330 * 4 + 2000, "retail bonus armor")
  near(s.HealthBuffer, (330 * 4 + 2000) * 1.5, "bonus armor x factor")
end)

check("retail SetupUnit waits in SetupAI (AIWakeDelay): the unit is already scaled there", function()
  reset()
  step({ 1, 2 })
  local base = retail("Brawler")
  local data = g.DeepCopyTable(g.EnemyData.Brawler)
  data.AIWakeDelay = 0.5
  g.EnemyData.H2TWaker = data
  local seen
  g.wait = function(_, name)
    if type(name) == "string" and name:match("^AIWakeDelay") then
      for _, u in pairs(g.ActiveEnemies) do if u.Name == "H2TWaker" then seen = { u.MaxHealth, u.Health } end end
    end
  end
  local ok, err = pcall(function()
    local unit = g.DeepCopyTable(data)
    unit.Name = "H2TWaker"
    nextId = nextId + 1
    unit.ObjectId = nextId
    g.SetupUnit(unit, g.CurrentRun, { IgnorePackages = true })
  end)
  g.wait = noop
  g.EnemyData.H2TWaker = nil
  assert(ok, err)
  assert(seen, "SetupAI reached its AIWakeDelay wait")
  near(seen[1], base.MaxHealth * 1.5, "MaxHealth at the wait")
  near(seen[2], base.MaxHealth * 1.5, "Health at the wait")
end)

check("non-enemies (UseShrineUpgrades false: NPCs, allies) are not scaled", function()
  reset()
  step({ 1, 2, 3, 4 })
  local npc = spawn("NPC_Artemis_Field_01")
  eq(npc.H2TScale, nil, "no scale record")
  eq(npc.MaxHealth, g.EnemyData.NPC_Artemis_Field_01.MaxHealth, "MaxHealth as data")
end)

check("guardian: MaxHealth and stage NewMaxHealth (and the Vow of Pain override) are factor x retail; lines are fractions", function()
  reset()
  step({ 1, 2 })
  local data = g.EnemyData.Chronos
  local before = {}
  for i, d in ipairs(data.AIStages) do before[i] = d.NewMaxHealth end
  local base = retail("Chronos")
  local boss = spawn("Chronos")
  -- Retail SetupUnit runs the unit's SetupEvents (OverwriteSelf MaxHealth) first: factor x what retail set.
  near(boss.MaxHealth, base.MaxHealth * 1.5, "MaxHealth")
  near(boss.Health, boss.MaxHealth, "Health = MaxHealth")
  local found = 0
  for i, stage in ipairs(boss.AIStages) do
    local r = base.AIStages[i]
    assert(stage ~= data.AIStages[i], "stage " .. i .. " is the unit's own table")
    if r.NewMaxHealth then
      found = found + 1
      near(stage.NewMaxHealth, r.NewMaxHealth * 1.5, "stage " .. i .. " NewMaxHealth")
    end
    if r.EMStageDataOverrides and r.EMStageDataOverrides.NewMaxHealth then
      near(stage.EMStageDataOverrides.NewMaxHealth, r.EMStageDataOverrides.NewMaxHealth * 1.5, "stage " .. i .. " EM NewMaxHealth")
    end
    if r.AIData and r.AIData.AIEndHealthThreshold then
      eq(stage.AIData.AIEndHealthThreshold, r.AIData.AIEndHealthThreshold, "stage " .. i .. " line (a fraction)")
    end
  end
  assert(found >= 2, "Chronos has NewMaxHealth stages")
  for i, d in ipairs(data.AIStages) do eq(d.NewMaxHealth, before[i], "EnemyData.Chronos stage " .. i .. " untouched") end
  -- What retail does at the stage change (PresentationBiomeI.lua: boss.MaxHealth = aiStage.NewMaxHealth).
  boss.MaxHealth = boss.AIStages[5].NewMaxHealth or boss.MaxHealth
  near(boss.MaxHealth, base.AIStages[5].NewMaxHealth * 1.5, "phase 2 MaxHealth x factor")
end)

check("online count change: units in the room keep their health and armor percentages, group bar too", function()
  reset()
  step({ 1, 2 })
  local a = spawn("Brawler")
  local e = spawn("Brawler_Elite")
  local boss = spawn("Chronos")
  local enc = g.CurrentRun.CurrentRoom.Encounter
  enc.GroupMaxHealth = a.MaxHealth + e.MaxHealth
  a.Health = a.MaxHealth * 0.4
  e.MaxHealthBuffer = e.HealthBuffer
  e.HealthBuffer = e.MaxHealthBuffer * 0.25
  enc.GroupHealth = a.Health + e.Health
  local maxA, maxArmor, groupMax, groupFrac = a.MaxHealth, e.MaxHealthBuffer, enc.GroupMaxHealth, enc.GroupHealth / enc.GroupMaxHealth
  -- One seat drops: 1.5 -> 1.0.
  step({ 1 })
  near(a.MaxHealth, maxA / 1.5, "MaxHealth back to retail")
  near(a.Health / a.MaxHealth, 0.4, "health percentage kept")
  near(e.MaxHealthBuffer, maxArmor / 1.5, "max armor")
  near(e.HealthBuffer / e.MaxHealthBuffer, 0.25, "armor percentage kept")
  near(enc.GroupMaxHealth, groupMax / 1.5, "group max")
  near(enc.GroupHealth / enc.GroupMaxHealth, groupFrac, "group fraction kept")
  near(boss.AIStages[5].NewMaxHealth, g.EnemyData.Chronos.AIStages[5].NewMaxHealth, "pending stage health follows")
  eq(a.H2TScale.hp, 1.0, "unit factor")
  local st = game:EnemyScale()
  eq(st.changes, 1, "one change"); eq(st.rescaled, 3, "three units rescaled")
  -- Two seats join: 1.0 -> 2.0 (3 online); a unit set up now gets 2.0 as well.
  step({ 1, 2, 3 })
  near(a.MaxHealth, maxA / 1.5 * 2, "MaxHealth at 3 online")
  near(a.Health / a.MaxHealth, 0.4, "health percentage kept again")
  local late = spawn("Brawler")
  near(late.MaxHealth / a.MaxHealth, 1, "a unit set up now has the factor in force")
  -- No change: nothing rescaled.
  step({ 1, 2, 3 })
  eq(game:EnemyScale().changes, 2, "a step without a count change rescales nothing")
  -- A dead unit is left as it is.
  a.IsDead = true
  local before = a.MaxHealth
  step({ 1 })
  eq(a.MaxHealth, before, "dead unit untouched")
  assert(game:EnemyScaleLine():match("^scale enabled=true online=1 hp=1 damage=1 table=hp:1,1%.500,2,2%.500;damage:1,1,1,1 "), game:EnemyScaleLine())
end)

check("damage factor: a retail outgoing modifier on hero victims only, rescaled with the count", function()
  reset({ scale = { hp = { 1, 1 }, damage = { 1, 2, 3 } } })
  step({ 1 })
  local unit = spawn("Brawler")
  local other = spawn("Brawler")
  local function hit(victim) return g.CalculateDamageMultipliers(unit, victim, nil, { SourceWeapon = "BrawlerPunch" }) end
  local one = hit(hero)
  local onEnemy = hit(other)
  step({ 1, 2 })
  near(hit(hero), one * 2, "2 online: hits on a hero x2")
  near(hit(other), onEnemy, "hits on a non-hero unchanged")
  step({ 1, 2, 3 })
  near(hit(hero), one * 3, "3 online: x3")
  step({ 1 })
  near(hit(hero), one, "back to 1 online")
  local mods = 0
  for _, m in ipairs(unit.OutgoingDamageModifiers) do if m.Name == Scale.MODIFIER then mods = mods + 1 end end
  eq(mods, 1, "one modifier, updated in place")
  assert(g.EnemyData.Brawler.OutgoingDamageModifiers == nil or #g.EnemyData.Brawler.OutgoingDamageModifiers == 0, "EnemyData untouched")
end)

check("disabled: nothing scaled, nothing rescaled", function()
  reset({ scale = { enabled = false } })
  step({ 1, 2, 3, 4 })
  local base = retail("Brawler")
  local unit = spawn("Brawler")
  near(unit.MaxHealth, base.MaxHealth, "MaxHealth retail")
  step({ 1 })
  eq(game:EnemyScale().changes, 0, "no change")
end)

print(("%d passed, %d failed"):format(passed, failed))
if failed > 0 then os.exit(1) end
