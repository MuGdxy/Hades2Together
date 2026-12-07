-- Enemy difficulty by the online count (D058-7: src/multiplayer/enemy_scale.lua,
-- src/hack/enemy_scale.lua; docs/scale.md) on the installed retail scripts:
-- the whole stock script tree (tests/lib/stock_world.lua), retail SetupUnit,
-- the retail enemy data (DeepCopyTable(EnemyData[name]) as retail spawns a
-- unit) and retail CalculateDamageMultipliers unchanged; the authority's
-- ApplyEnemyTraits hook (inside retail SetupUnit) and step are the real Game part methods.
--   luatex --luaonly tests/enemy_scale.lua <Content/Scripts>
-- Every check is pre-state (written directly) -> one action (retail SetupUnit,
-- an encounter start, an online count change mid-battle, a retail damage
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
local Scale = env.import("multiplayer/enemy_scale.lua")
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
g.CurrentRun.CurrentRoom = { Name = "F_Combat01", Encounter = { Name = "Generated" }, EliteAttributes = {}, ActiveEncounters = {} }
local room = g.CurrentRun.CurrentRoom
-- Retail StartEncounter runs a whole encounter (spawns, waves, waits); here only its
-- lifecycle in the room: in ActiveEncounters from its start (RoomLogic.lua StartEncounter
-- table.insert) until its end (RemoveValueAndCollapse), which is what a battle is.
g.StartEncounter = function(_, r, enc) if not enc.Completed then table.insert(r.ActiveEncounters, enc) end end
local function finish()
  for i = #room.ActiveEncounters, 1, -1 do room.ActiveEncounters[i].Completed = true; table.remove(room.ActiveEncounters, i) end
end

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
local battles = 0
-- A new battle with `seats` online: the previous one ends, retail StartEncounter of a new
-- encounter takes the lock (the authority's StartEncounter hook).
local function step(seats)
  finish()
  online = seats
  battles = battles + 1
  local enc = { Name = "Battle" .. battles }
  g.StartEncounter(g.CurrentRun, room, enc)
  return enc
end
local function reset(cfg)
  for k in pairs(config) do config[k] = nil end
  for k, v in pairs(cfg or {}) do config[k] = v end
  game.enemyScale = nil
  finish()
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

check("D086 battle lock: a count change mid-battle changes nothing; later waves and summons use the lock", function()
  reset()
  step({ 1 })
  local a = spawn("Brawler")
  near(a.MaxHealth, 255, "1 online at the battle start: retail")
  a.Health = a.MaxHealth * 0.4
  online = { 1, 2 } -- seat 2 joins mid-battle
  local b = spawn("Brawler") -- a later wave
  eq(b.H2TScale.hp, 1, "later wave uses the battle's lock")
  near(b.MaxHealth, 255, "later wave MaxHealth")
  near(a.MaxHealth, 255, "unit in the room unchanged"); near(a.Health, 255 * 0.4, "health unchanged")
  -- A guardian stage's summons start their own encounter during the battle: they share the lock.
  local summons = { Name = "HecateSpawns01" }
  g.StartEncounter(g.CurrentRun, room, summons)
  local c = spawn("Brawler")
  eq(c.H2TScale.lock, a.H2TScale.lock, "summons share the battle's lock")
  near(c.MaxHealth, 255, "summon MaxHealth")
  local st = game:EnemyScale()
  eq(#st.locks, 1, "one lock for the battle"); eq(st.inherited, 1, "the summons encounter inherited")
  eq(st.locks[1].online, 1, "locked at 1 online"); eq(st.locks[1].encounters, 2, "two encounters in the battle")
  -- Seat 2 leaves again: still nothing changes.
  online = { 1 }
  near(b.MaxHealth, 255, "unchanged after a leave")
  -- The next battle locks at the count then.
  local d0 = step({ 1, 2 })
  local d = spawn("Brawler")
  near(d.MaxHealth, 255 * 1.5, "next battle at 2 online")
  near(a.MaxHealth, 255, "the old battle's unit still unchanged")
  eq(#game:EnemyScale().locks, 2, "two locks")
  local line = game:EnemyScaleLine()
  assert(line:match("battle=2 ") and line:match("locks=1:F_Combat01/Battle%d+:online=1:hp=1:damage=1:encounters=2:units=3,2:F_Combat01/" .. d0.Name .. ":online=2:hp=1%.500:damage=1:encounters=1:units=1 "), line)
  local rows = game:EnemyScaleRows()
  assert(#rows == 4 and rows[4]:match("k=1%.500 damage=1 lock=2 boss=false eligible=true$"), rows[4])
end)

check("D086 units set up before the battle (pending) get its lock once at the battle start, percentages kept", function()
  reset()
  online = { 1, 2 }
  local base = retail("Chronos")
  local boss = spawn("Chronos") -- set up before its encounter starts (no battle in the room)
  eq(boss.H2TScale.pending, true, "pending")
  near(boss.MaxHealth, base.MaxHealth, "retail until the battle starts")
  boss.Health = boss.MaxHealth * 0.9
  local dead = spawn("Brawler"); dead.IsDead = true
  local enc = { Name = "BossChronos01" }
  g.StartEncounter(g.CurrentRun, room, enc)
  near(boss.MaxHealth, base.MaxHealth * 1.5, "the lock applied at the battle start")
  near(boss.Health / boss.MaxHealth, 0.9, "percentage kept")
  near(boss.AIStages[5].NewMaxHealth, base.AIStages[5].NewMaxHealth * 1.5, "stage health")
  eq(boss.H2TScale.pending, nil, "no longer pending"); eq(boss.H2TScale.lock, 1, "lock 1")
  eq(dead.H2TScale.pending, true, "a dead unit is left as it is")
  online = { 1 }
  local later = spawn("Brawler")
  near(later.MaxHealth, 255 * 1.5, "later unit uses the 2-online lock after a leave")
  near(boss.MaxHealth, base.MaxHealth * 1.5, "guardian unchanged after a leave")
  eq(game:EnemyScale().applied, 1, "one pending unit applied")
end)

check("D086 group health bar set up before StartEncounter is recomputed after scaling pending units", function()
  reset()
  online = { 1, 2 }
  local a = spawn("Scylla")
  local b = spawn("SirenDrummer")
  local c = spawn("SirenKeytarist")
  local unscaledMax = a.MaxHealth + b.MaxHealth + c.MaxHealth
  local enc = {
    Name = "BossScylla01",
    HealthBarUnitIds = { a.ObjectId, b.ObjectId, c.ObjectId },
    GroupMaxHealth = unscaledMax,
    GroupHealth = unscaledMax,
  }
  g.StartEncounter(g.CurrentRun, room, enc)
  near(enc.GroupMaxHealth, unscaledMax * 1.5, "GroupMaxHealth scaled to sum of scaled band")
  near(enc.GroupHealth, unscaledMax * 1.5, "GroupHealth matches scaled band")
  near((a.MaxHealth * 0.5 + b.MaxHealth * 0.5 + c.MaxHealth * 0.5) / enc.GroupMaxHealth, 0.5, "50% band hits 0.500 group threshold")
end)

check("damage factor: a retail outgoing modifier on hero victims only, fixed per battle", function()
  reset({ scale = { hp = { 1, 1 }, damage = { 1, 2, 3 } } })
  step({ 1 })
  local unit = spawn("Brawler")
  local other = spawn("Brawler")
  local function hit(attacker, victim) return g.CalculateDamageMultipliers(attacker, victim, nil, { SourceWeapon = "BrawlerPunch" }) end
  local one = hit(unit, hero)
  online = { 1, 2 }
  near(hit(unit, hero), one, "mid-battle join: unchanged")
  step({ 1, 2 })
  local two = spawn("Brawler")
  near(hit(two, hero), one * 2, "2-online battle: hits on a hero x2")
  near(hit(two, other), hit(unit, other), "hits on a non-hero unchanged")
  step({ 1, 2, 3 })
  near(hit(spawn("Brawler"), hero), one * 3, "3-online battle: x3")
  local mods = 0
  for _, m in ipairs(two.OutgoingDamageModifiers) do if m.Name == Scale.MODIFIER then mods = mods + 1 end end
  eq(mods, 1, "one modifier")
  assert(g.EnemyData.Brawler.OutgoingDamageModifiers == nil or #g.EnemyData.Brawler.OutgoingDamageModifiers == 0, "EnemyData untouched")
end)

check("disabled: nothing scaled", function()
  reset({ scale = { enabled = false } })
  step({ 1, 2, 3, 4 })
  local base = retail("Brawler")
  local unit = spawn("Brawler")
  near(unit.MaxHealth, base.MaxHealth, "MaxHealth retail")
end)

print(("%d passed, %d failed"):format(passed, failed))
if failed > 0 then os.exit(1) end
