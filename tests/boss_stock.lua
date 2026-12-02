-- tools/milestone/boss.lua on the installed retail scripts (M0 G8,
-- docs/milestone.md §7): retail Damage / DamageEnemy / AIHealthThresholdReached
-- (CombatLogic.lua) on the four underworld guardians built from retail
-- EnemyData with retail inheritance (RunData.lua ProcessDataInheritance) and
-- the stage data StagedAI writes (OverwriteTableKeys of AIStages[k].AIData,
-- EnemyAILogic.lua:5613-5633). Only engine/presentation leaves are fixtures.
--   texlua tests/boss_stock.lua <Hades II>/Content/Scripts
local scripts = assert(arg[1], "pass the installed Content/Scripts directory")
local Boss = assert(loadfile("tools/milestone/boss.lua"))()

local function eq(actual, expected, label)
  if actual ~= expected then
    error((label or "assert") .. ": expected " .. tostring(expected) .. ", got " .. tostring(actual), 2)
  end
end
local function near(actual, expected, label)
  if type(actual) ~= "number" or math.abs(actual - expected) > 1e-6 then
    error((label or "assert") .. ": expected " .. tostring(expected) .. ", got " .. tostring(actual), 2)
  end
end
local function has(list, pattern, label)
  for _, line in ipairs(list or {}) do if line:find(pattern) then return line end end
  error((label or "missing") .. ": no line matching '" .. pattern .. "' in " .. table.concat(list or {}, " | "), 2)
end
local function field(line, key) return line:match("[ ^]" .. key .. "=(%S+)") end

local function noop() end
local loading = true
local function auto() return setmetatable({}, { __index = function(t, k) local v = auto(); rawset(t, k, v); return v end }) end
local stock = setmetatable({}, { __index = function(t, key)
  if key:match("^On%u") then return noop end -- engine registration
  if _G[key] ~= nil then return _G[key] end
  if loading and key:match("^%u") then local v = auto(); rawset(t, key, v); return v end
end })
stock._G, stock.Import = stock, noop
stock.Color = setmetatable({}, { __index = function() return {} end })
stock.TraitData, stock.TraitSetData, stock.LootData = {}, {}, { TrialUpgrade = { PermanentTraits = {} } }
stock.ToLookup = function(list)
  local lookup = {}
  for _, value in ipairs(list) do lookup[value] = true end
  return lookup
end
stock.EnemyData = {}
for _, script in ipairs({ "UtilityLogic", "EventLogic", "WeaponSets", "WeaponLogic", "TraitLogic", "CombatLogic", "RunLogic",
    "HeroData", "EnemyData", "EnemyData_Hecate", "EnemyData_Scylla", "EnemyData_SirenDrummer", "EnemyData_SirenKeytarist",
    "EnemyData_InfestedCerberus", "EnemyData_Chronos" }) do
  assert(loadfile(scripts .. "/" .. script .. ".lua", "t", stock))()
end
loading = false
-- Retail inheritance (RunData.lua: inheritanceIgnores, ProcessDataInheritance,
-- DeepInheritData). The rest of RunData.lua sets up the whole run at load, so
-- only this part of its source is loaded.
do
  local file = assert(io.open(scripts .. "/RunData.lua", "rb"))
  local text = file:read("*a")
  file:close()
  local from = assert(text:find("local inheritanceIgnores", 1, true), "RunData.lua: inheritanceIgnores")
  local stop = assert(text:find("function ProcessTextLines", from, true), "RunData.lua: end of DeepInheritData")
  local part = text:sub(from, stop - 1) -- function definitions only (ProcessDataStore is not called)
  assert(load(part, "=RunData.lua(inheritance)", "t", stock))()
end
for _, name in ipairs({ "Hecate", "Scylla", "SirenDrummer", "SirenKeytarist", "InfestedCerberus", "Chronos" }) do
  local data = assert(stock.EnemyData[name], name)
  data.Name = name
  stock.ProcessDataInheritance(data, stock.EnemyData)
end

-- Engine/presentation leaves.
stock.ConfigOptionCache = { DamageMultiplier = 1.0, DamageTakenMultiplier = 1.0 }
stock.SessionState = { MapLoads = 1, GlobalCooldowns = {}, GlobalCounts = {} }
stock.SessionMapState = { FirstHitRecord = {}, ExProjectileIds = {}, DashVolleys = {}, AmmoVolleys = {}, PresentationQueue = {},
  PulseAmmoVolleys = {}, SummonFirstHitRecord = {}, ConsecutiveMoonBeamHits = {}, LobGunSpecialHits = {}, DoubleStrikeProjectiles = {} }
stock.MapState = { SpellSummons = {}, GroupHealthWaiters = {} }
stock.GameState = { DamageDealtByHeroRecord = {}, DamageDealtByEnemiesRecord = {}, DamageDealtByCharmedEnemiesRecord = {},
  EncountersCompletedCache = {}, EnemyKills = {} }
stock.EffectData, stock.ProjectileData, stock.WeaponData = {}, {}, {}
stock.RandomChance = function() return false end -- crit / double damage off: deterministic
local killed = {}
stock.Kill = function(victim) victim.IsDead = true; killed[#killed + 1] = victim.Name; stock.ActiveEnemies[victim.ObjectId] = nil end
for _, name in ipairs({ "GenericDamagePresentation", "CreateHealthBar", "UpdateHealthBar", "SetAnimation", "DamagePresentation",
    "SpecialHitPresentation", "ArmorDamagePresentation", "BlockedDamageInvulnerablePresentation", "CheckOnDamagedPowers",
    "SetThreadWait", "notifyExistingWaiters", "killTaggedThreads", "killWaitUntilThreads", "Halt", "SetInvulnerable",
    "ClearEffect", "EffectPostClearAll", "StopAnimation", "ExpireProjectiles", "PlayVoiceLines", "CreateAnimation", "DebugAssert" }) do
  stock[name] = noop
end
stock.IsCharmed = function() return false end
-- The retail scheduler's thread(): the function starts at once; a wait keeps the coroutine.
stock.thread = function(fn, ...)
  local co = coroutine.create(fn)
  local ok, err = coroutine.resume(co, ...)
  if not ok then error(err, 0) end
end
stock.MetaUpgradeData = { EnemyDamageShrineUpgrade = { ChangeValue = 1 } }
stock.GameState.WeaponsUnlocked, stock.GameState.WeaponsTouched = {}, {}
stock.ScreenState = { ActiveObjectives = {} }
stock._worldTime = 10
for _, name in ipairs({ "CalculateManaGain", "CancelFishing", "CheckInvulnerabilityFrameTrigger", "UpdateHealthUI", "Shake", "PlaySound" }) do
  stock[name] = noop
end
stock.IsScreenOpen = function() return false end
-- The retail hero (CurrentRun.Hero; the attackerless Damage reads its trait caches).
local hero = stock.CreateNewHero(nil, { WeaponName = stock.HeroData.DefaultWeapon })
hero.ObjectId = 40000
hero.HeroTraitValuesCache.OnDamageEnemyFunction = {}
stock.CurrentRun = { Hero = hero,
  CurrentRoom = { Name = "F_Boss01", Encounter = { Name = "BossHecate01" } }, DamageDealtByHeroRecord = {}, DamageDealtByEnemiesRecord = {},
  DamageDealtByCharmedEnemiesRecord = {}, EncountersCompletedCache = {}, EnemyKills = {} }
stock.ActiveEnemies, stock.RequiredKillEnemies = {}, {}

-- A guardian as SpawnUnit + StagedAI leave it in stage k (EnemyAILogic.lua:5613-5633, RoomLogic.lua:3425).
local nextId = 500
local function guardian(name, stage)
  nextId = nextId + 1
  local u = stock.DeepCopyTable(stock.EnemyData[name])
  u.ObjectId, u.Health = nextId, u.MaxHealth
  if u.Phases then u.CurrentPhase = 1 end
  u.AIStageActive = stage
  for _, key in ipairs({ "AIEndHealthThreshold", "AIEndWithSpawnedEncounter", "AIEndGroupHealthThreshold", "AIEndRequirements" }) do u[key] = nil end
  stock.OverwriteTableKeys(u, u.AIStages[stage].AIData)
  stock.ActiveEnemies[u.ObjectId], stock.RequiredKillEnemies[u.ObjectId] = u, u
  return u
end

-- The health lines of the retail stage tables (M0 S2: 0.66/0.33, 0.5/group/0.2, 0.5, 0.75/0.5/0.25 and Phases).
eq(table.concat(Boss.lines(stock.EnemyData.Hecate), ","), "1:0.660,3:0.330,5:0", "Hecate lines")
eq(table.concat(Boss.lines(stock.EnemyData.Scylla), ","), "1:0.500,2:group0.500,3:0.200,5:0", "Scylla lines")
eq(table.concat(Boss.lines(stock.EnemyData.SirenDrummer), ","), "1:0.500,2:group0.500,3:0", "SirenDrummer lines")
eq(table.concat(Boss.lines(stock.EnemyData.InfestedCerberus), ","), "1:0.500,3:0", "Cerberus lines")
eq(table.concat(Boss.lines(stock.EnemyData.Chronos), ","), "1:0.750,2:0.500,3:0.250,4:0,5:0.500,6:0,7:0.500,8:0", "Chronos lines")
eq(stock.EnemyData.Chronos.Phases, 2, "Chronos Phases"); eq(stock.EnemyData.Hecate.IsBoss, true, "BaseBossEnemy inherited")

-- Hecate stage 1: hp lands between lines; phase 2 ends 1 HP past 0.66 through the retail clamp
-- and AIHealthThresholdReached makes her invulnerable with ReachedAIStageEnd (CombatLogic.lua:5098-5104).
do
  local hecate = guardian("Hecate", 1)
  local max = hecate.MaxHealth
  local ok, summary, rows = Boss.command(stock, { "boss", "hp", "80%" }, {})
  assert(ok, summary)
  eq(hecate.Health, math.floor(max * 0.8 + 0.5), "hp 80% through retail Damage + MinHealth")
  eq(hecate.InvulnerableFlags, nil, "no line crossed")
  ok, summary, rows = Boss.command(stock, { "boss", "phase", "2" }, {})
  assert(ok, summary)
  near(hecate.Health, max * 0.66 - 1, "1 HP past the 0.66 line")
  eq(hecate.ReachedAIStageEnd, true, "retail AIHealthThresholdReached")
  eq(hecate.InvulnerableFlags.Generic, true, "retail SetUnitInvulnerable")
  eq(field(has(rows, "^damage "), "stop"), "line")
  -- Invulnerable while StagedAI runs the transition: the retail Damage returns early.
  local before = hecate.Health
  ok, summary, rows = Boss.command(stock, { "boss", "hp", "10%" }, {})
  assert(ok, summary)
  eq(hecate.Health, before, "blocked"); eq(field(has(rows, "^damage "), "stop"), "blocked:Generic")
  stock.ActiveEnemies[hecate.ObjectId], stock.RequiredKillEnemies[hecate.ObjectId] = nil, nil
end

-- hp below a line stops on the line (one action, one line): Hecate stage 3, 0.33.
do
  local hecate = guardian("Hecate", 3)
  local ok, summary = Boss.command(stock, { "boss", "hp", "5%" }, {})
  assert(ok, summary)
  near(hecate.Health, hecate.MaxHealth * 0.33 - 1, "stopped on the 0.33 line")
  -- Final stage (0 HP line): kill is the retail Kill.
  stock.ActiveEnemies[hecate.ObjectId], stock.RequiredKillEnemies[hecate.ObjectId] = nil, nil
  local final = guardian("Hecate", 5)
  final.Health = math.floor(final.MaxHealth * 0.2)
  ok, summary = Boss.command(stock, { "boss", "phase", "6" }, {})
  assert(not ok and summary:find("boss kill"), summary)
  local rows
  ok, summary, rows = Boss.command(stock, { "boss", "kill" }, {})
  assert(ok, summary)
  eq(final.IsDead, true); eq(killed[#killed], "Hecate", "retail Kill")
  eq(field(has(rows, "^damage "), "stop"), "dead")
end

-- Chronos stage 4 (0 HP line, Phases 2): 0 HP is not a kill; the retail keeps
-- him invulnerable for ChronosPhaseTransition (CombatLogic.lua:1440-1445).
do
  stock.CurrentRun.CurrentRoom = { Name = "I_Boss01", Encounter = { Name = "BossChronos01" } }
  local chronos = guardian("Chronos", 4)
  chronos.Health = math.floor(chronos.MaxHealth * 0.2)
  local before = #killed
  local ok, summary, rows = Boss.command(stock, { "boss", "phase", "5" }, {})
  assert(ok, summary)
  eq(chronos.Health, 0); eq(chronos.IsDead, nil, "not dead"); eq(#killed, before, "no Kill")
  eq(chronos.InvulnerableFlags.Generic, true, "invulnerable for the phase transition")
  eq(field(has(rows, "^unit "), "phase"), "1"); eq(field(has(rows, "^unit "), "phases"), "2")
  stock.ActiveEnemies[chronos.ObjectId], stock.RequiredKillEnemies[chronos.ObjectId] = nil, nil
end

-- Scylla's band in stage 1: each member over its own 0.5 line (--unit all); the
-- main guardian is the group health bar owner.
do
  stock.CurrentRun.CurrentRoom = { Name = "G_Boss01", Encounter = { Name = "BossScylla01" } }
  local members = { guardian("Scylla", 1), guardian("SirenDrummer", 1), guardian("SirenKeytarist", 1) }
  eq(Boss.select(stock, {}, nil)[1], members[1], "Scylla owns the group bar")
  local ok, summary = Boss.command(stock, { "boss", "phase", "2", "--unit", "all" }, {})
  assert(ok, summary)
  for _, u in ipairs(members) do
    near(u.Health, u.MaxHealth * 0.5 - 1, u.Name .. " 1 HP past 0.5")
    eq(u.ReachedAIStageEnd, true, u.Name .. " stage end")
  end
end

-- reset new's night position (tools/dual/reset.lua Reset.nightPosition, D035
-- pre-states of guardian rooms) on the retail room data: RoomSetName as
-- RunData.lua:498-502 sets it, BiomeStartRoom through retail inheritance.
do
  local Reset = assert(loadfile("tools/dual/reset.lua"))()
  loading = true
  stock.RoomSetData, stock.RoomData = {}, {}
  stock.AddTableKeysCheckDupes = function(into, from) for k, v in pairs(from or {}) do into[k] = v end end
  for _, script in ipairs({ "RoomData", "RoomDataF", "RoomDataG", "RoomDataH", "RoomDataI", "RoomDataN", "RoomDataO", "RoomDataP", "RoomDataQ" }) do
    assert(loadfile(scripts .. "/" .. script .. ".lua", "t", stock))()
  end
  loading = false
  local rooms = {}
  for setName, set in pairs(stock.RoomSetData) do
    for name, data in pairs(set) do
      if type(data) == "table" then data.RoomSetName = setName; rooms[name] = data end
    end
  end
  -- BiomeStartRoom as retail inheritance gives a scalar (DeepInheritData: the
  -- room's own value, else its InheritFrom parents' in order). The full
  -- ProcessDataInheritance would walk tables the load left as stubs.
  local function inherited(data, key, depth)
    if data[key] ~= nil or depth > 10 then return data[key] end
    for _, parent in ipairs(type(data.InheritFrom) == "table" and data.InheritFrom or {}) do
      local value = rooms[parent] and inherited(rooms[parent], key, depth + 1)
      if value ~= nil then return value end
    end
  end
  for _, data in pairs(rooms) do data.BiomeStartRoom = inherited(data, "BiomeStartRoom", 0) end
  -- Every biome start room of the two routes is a BiomeStartRoom (the routes' premise).
  for _, name in ipairs({ "F_Opening01", "G_Intro", "H_Intro", "I_Intro", "N_Opening01", "O_Intro", "P_Intro", "Q_Intro" }) do
    eq(rooms[name] and rooms[name].BiomeStartRoom, true, name .. " is a BiomeStartRoom")
  end
  local expect = { F_Boss01 = "EnteredBiomes=1 BiomesReached=none", F_PreBoss01 = "EnteredBiomes=1 BiomesReached=none",
    G_Boss01 = "EnteredBiomes=2 BiomesReached=F", G_PreBoss01 = "EnteredBiomes=2 BiomesReached=F",
    H_Boss01 = "EnteredBiomes=3 BiomesReached=F+G", H_PreBoss01 = "EnteredBiomes=3 BiomesReached=F+G",
    I_Boss01 = "EnteredBiomes=4 BiomesReached=F+G+H", I_PreBoss01 = "EnteredBiomes=4 BiomesReached=F+G+H",
    N_Boss01 = "EnteredBiomes=1 BiomesReached=none", O_Boss01 = "EnteredBiomes=2 BiomesReached=N",
    P_Boss01 = "EnteredBiomes=3 BiomesReached=N+O", Q_Boss01 = "EnteredBiomes=4 BiomesReached=N+O+P",
    G_Intro = "EnteredBiomes=1 BiomesReached=F", I_Intro = "EnteredBiomes=3 BiomesReached=F+G+H" }
  for map, want in pairs(expect) do
    local g = { RoomData = rooms, CurrentRun = {}, GameState = {} }
    eq(Reset.nightPosition(g, map), want, map .. " night position")
  end
end

print("boss_stock: ok")
