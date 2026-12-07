-- The seat's prediction configuration (pred2, audit B #1;
-- multiplayer/seat_config.lua, hack/own_config.lua, docs/view-protocol.md "本席配置").
--   lua tests/own_config.lua                      pure part (repository only)
--   lua tests/own_config.lua <Content/Scripts>    + the local rebuild with the
--     installed retail scripts under the real guest gate (D040 invariants)
local scripts = arg and arg[1]
local root = (arg and arg[0] or ""):match("^(.*)[/\\]tests[/\\]own_config%.lua$") or "."

local failures, passed = 0, 0
local function test(name, fn)
  local ok, err = pcall(fn)
  if ok then passed = passed + 1; print("ok   " .. name)
  else failures = failures + 1; print("FAIL " .. name); print(tostring(err)) end
end
local function eq(actual, expected, label)
  if actual ~= expected then
    error((label or "assert") .. ": expected " .. tostring(expected) .. ", got " .. tostring(actual), 2)
  end
end

local pure = setmetatable({}, { __index = _G })
local pureModules = {}
function pure.import(path)
  if not pureModules[path] then pureModules[path] = assert(loadfile(root .. "/src/" .. path, "t", pure))() end
  return pureModules[path]
end
local Config = pure.import("multiplayer/seat_config.lua")
local Messages = pure.import("protocol/messages.lua")
local Codec = pure.import("protocol/codec.lua")

local PRIMARY = { "WeaponStaffSwing", "WeaponAxe", "WeaponDagger" }

test("read: primary weapon and one sorted entry per trait instance", function()
  local hero = { Weapons = { WeaponDagger = true, WeaponBlink = true }, Traits = {
    { Name = "ZeusWeaponBoon", Rarity = "Epic", StackNum = 1 },
    { Name = "ApolloWeaponBoon", Rarity = "Common", StackNum = 3 },
    { Name = "bad name!" },
    { Name = "ChaosSpeedBlessing" } } }
  local cfg = Config.read(hero, PRIMARY)
  eq(cfg.w, "WeaponDagger")
  eq(#cfg.tr, 3, "the invalid name is skipped")
  eq(cfg.tr[1].n, "ApolloWeaponBoon"); eq(cfg.tr[1].l, 3)
  eq(cfg.tr[2].n, "ChaosSpeedBlessing"); eq(cfg.tr[2].r, nil); eq(cfg.tr[2].l, nil)
  eq(cfg.tr[3].r, "Epic"); eq(cfg.tr[3].l, nil, "level 1 is the default")
  eq(Config.read(nil, PRIMARY), nil)
end)

test("track: the version grows only when the configuration changes", function()
  local tracker = {}
  local a = { w = "WeaponStaffSwing", tr = { { n = "ZeusWeaponBoon", r = "Common" } } }
  eq(Config.track(tracker, 2, a).v, 1)
  eq(Config.track(tracker, 2, { w = "WeaponStaffSwing", tr = { { n = "ZeusWeaponBoon", r = "Common" } } }).v, 1)
  eq(Config.track(tracker, 2, { w = "WeaponStaffSwing", tr = { { n = "ZeusWeaponBoon", r = "Rare" } } }).v, 2, "rarity")
  eq(Config.track(tracker, 2, { w = "WeaponStaffSwing", tr = { { n = "ZeusWeaponBoon", r = "Rare", l = 2 } } }).v, 3, "level")
  eq(Config.track(tracker, 2, { w = "WeaponDagger", tr = { { n = "ZeusWeaponBoon", r = "Rare", l = 2 } } }).v, 4, "weapon")
  eq(Config.track(tracker, 1, a).v, 1, "per seat")
end)

test("own field: the configuration goes with a new version and every REFRESH seconds", function()
  local record = { v = 3, cfg = { tr = {} } }
  local sent = {}
  local own = Config.ownField(record, 2, sent, 100)
  eq(own.s, 2); eq(own.v, 3); assert(own.cfg, "first send carries it")
  eq(Config.ownField(record, 2, sent, 101).cfg, nil, "unchanged: version only")
  assert(Config.ownField(record, 2, sent, 100 + Config.REFRESH).cfg, "state refresh")
  record.v = 4
  assert(Config.ownField(record, 2, sent, 100 + Config.REFRESH + 0.1).cfg, "new version")
end)

test("protocol: snap2 own validates, round-trips and rejects bad fields", function()
  local cfg = { w = "WeaponStaffSwing", tr = { { n = "ZeusWeaponBoon", r = "Epic", l = 2 }, { n = "ChaosSpeedBlessing" } } }
  local snap = Messages.snap2(5, 1.5, nil, { 0, 0 }, {}, { false, false }, { false, false })
  snap.own = { s = 2, v = 7, cfg = cfg }
  eq(Messages.validSnap2(snap), true)
  local back = Codec.decode(Codec.encode(snap))
  eq(Messages.validSnap2(back), true, "after the codec")
  eq(back.own.cfg.tr[1].n, "ZeusWeaponBoon")
  snap.own = { s = 2, v = 7 }
  eq(Messages.validSnap2(snap), true, "version only")
  for label, bad in pairs({
    seat = { s = 0, v = 1 }, version = { s = 1, v = 0 }, extra = { s = 1, v = 1, x = 1 },
    name = { s = 1, v = 1, cfg = { tr = { { n = "Bad Name" } } } },
    level = { s = 1, v = 1, cfg = { tr = { { n = "A", l = 1 } } } },
    weapon = { s = 1, v = 1, cfg = { w = "../x", tr = {} } },
    sparse = { s = 1, v = 1, cfg = { tr = { [2] = { n = "A" } } } } }) do
    snap.own = bad
    eq(Messages.validSnap2(snap), false, label)
  end
end)

test("local build: display-only slots and UpdateTimers traits are included safely; unknown traits excluded", function()
  local data = { ZeusWeaponBoon = { Slot = "Melee" }, ZeusManaBoon = { Slot = "Mana" }, HexBoon = { Slot = "Spell" },
    LuckyKeepsake = { Slot = "Keepsake" }, ChaosTimeCurse = {}, ChaosSpeedBlessing = {} }
  local want, excluded = Config.wanted({ tr = { { n = "ZeusWeaponBoon" }, { n = "ZeusManaBoon" }, { n = "HexBoon" },
    { n = "LuckyKeepsake" }, { n = "ChaosTimeCurse" }, { n = "ChaosSpeedBlessing" }, { n = "Unknown" } } }, data)
  eq(#want, 6)
  eq(table.concat(excluded, " "), "Unknown(unknown trait)")
  eq(Config.isDisplayOnly("ZeusManaBoon", data.ZeusManaBoon), true)
  eq(Config.isDisplayOnly("HexBoon", data.HexBoon), true)
  eq(Config.isDisplayOnly("LuckyKeepsake", data.LuckyKeepsake), true)
  eq(Config.isDisplayOnly("ChaosTimeCurse", data.ChaosTimeCurse), true)
  eq(Config.isDisplayOnly("ZeusWeaponBoon", data.ZeusWeaponBoon), false)
end)

test("local copy strips gameplay triggers from display-only traits and keeps safe movement setups on others", function()
  local data = { Name = "StormSpawnBoon", SetupFunction = { Name = "CheckDemeterStormSpawn" },
    SetupFunctions = { { Name = "SetBaseChargeTimes" }, { Name = "PeriodicMark" } } }
  local copy, dropped = Config.localCopy(data)
  eq(copy.SetupFunction, nil)
  eq(copy.H2TLocalSafe, true)
  eq(#copy.SetupFunctions, 1); eq(copy.SetupFunctions[1].Name, "SetBaseChargeTimes")
  eq(table.concat(dropped, ","), "CheckDemeterStormSpawn,PeriodicMark")
  local mana = { Name = "ZeusManaBoon", Slot = "Mana", SetupFunction = { Name = "CheckZeusManaSpawn" },
    OnManaSpendAction = { FunctionName = "CheckClearCastManaRefund" }, AcquireFunctionName = "Foo" }
  local mCopy = Config.localCopy(mana)
  eq(mCopy.H2TDisplayOnly, true); eq(mCopy.SetupFunction, nil); eq(mCopy.OnManaSpendAction, nil); eq(mCopy.AcquireFunctionName, nil)
  local timer = { Name = "TimedBuffKeepsake", Slot = "Keepsake", StartingTime = 200, RemainingUses = 1, FromLootOnUpdate = true }
  local tCopy = Config.localCopy(timer)
  eq(tCopy.H2TDisplayOnly, true); eq(tCopy.StartingTime, nil); eq(tCopy.RemainingUses, nil); eq(tCopy.FromLootOnUpdate, nil)
  eq(tCopy.CurrentTime, -1, "UpdateTimers never crosses <= 0")
end)

test("diff: replace what differs in name, rarity or level; keep the rest", function()
  local want = { { n = "A", r = "Rare" }, { n = "B" }, { n = "B" }, { n = "C", r = "Common", l = 2 } }
  local traits = { { Name = "A", Rarity = "Common" }, { Name = "B" }, { Name = "C", Rarity = "Common", StackNum = 2 },
    { Name = "D" } }
  local d = Config.diff(want, traits)
  eq(table.concat(d.remove, ","), "4,1", "D and the Common A, highest index first")
  eq(#d.add, 2); eq(d.add[1].n, "A"); eq(d.add[1].r, "Rare"); eq(d.add[2].n, "B")
  eq(#Config.diff({}, {}).remove, 0)
end)

----------------------------------------------------------------------------
-- Retail part: the installed scripts, a fake engine, the real guest gate.
if scripts then
  local function noop() end
  local loading = true
  local function auto() return setmetatable({}, { __index = function(t, k) local v = auto(); rawset(t, k, v); return v end, __call = noop }) end
  -- After loading, any other capitalized name the scripts call is an engine
  -- or presentation leaf: a recording no-op (listed at the end).
  local leaves = {}
  local stock = setmetatable({}, { __index = function(t, key)
    if key:match("^On%u") then return noop end
    if _G[key] ~= nil then return _G[key] end
    if loading and key:match("^%u") then local v = auto(); rawset(t, key, v); return v end
    if not loading and key:match("^%u") and not key:match("Data$") and not key:match("Lookup$") then
      local fn = function() leaves[key] = (leaves[key] or 0) + 1 end
      rawset(t, key, fn)
      return fn
    end
  end })
  stock._G, stock.Import = stock, noop
  stock.Color = setmetatable({}, { __index = function() return {} end })
  stock.TraitData, stock.TraitSetData, stock.LootData, stock.LootSetData = {}, {}, { TrialUpgrade = { PermanentTraits = {} } }, {}
  stock.ToLookup = function(list) local out = {} for _, v in ipairs(list) do out[v] = true end return out end
  stock.GetTime = function() return 1 end
  stock._istool = function() return true end
  stock.GetConfigOptionValue = function() return 0 end
  local rng = {}
  stock.randomseed = function(s, id) rng[id] = math.abs(math.floor(s)) % 2147483647 + 1; return id end
  stock.random = function(id) rng[id] = (rng[id] * 48271) % 2147483647; return (rng[id] - 1) / 2147483646 end
  stock.randomint = function(a, b, id) return a + math.floor(stock.random(id) * (b - a + 1)) end
  local traitFiles = {}
  for _, god in ipairs({ "Aphrodite", "Apollo", "Ares", "Demeter", "Duo", "Hephaestus", "Hera", "Hestia", "Poseidon",
      "Zeus", "Elementals", "Chaos", "Hermes" }) do traitFiles[#traitFiles + 1] = "TraitData_" .. god end
  for _, script in ipairs({ "UtilityLogic", "RandomLogic", "EventLogic", "WeaponSets", "WeaponLogic", "TraitLogic",
      "EffectData", "TraitData", table.unpack(traitFiles) }) do
    assert(loadfile(scripts .. "/" .. script .. ".lua", "t", stock))()
  end
  for _, script in ipairs({ "CombatLogic", "PowersLogic", "RunLogic", "HeroData", "UpgradeLogic", "ManaLogic",
      "ShrineLogic", "RoomLogic", "RequirementsLogic", "UIData", "UpgradeChoiceLogic", "Main" }) do
    assert(loadfile(scripts .. "/" .. script .. ".lua", "t", stock))()
  end
  loading = false
  for name, data in pairs(stock.TraitData) do if type(data) == "table" then data.Name = data.Name or name end end
  stock.FieldLootData = {}
  stock.TraitRequirements = rawget(stock, "TraitRequirements") or {}
  stock.MetaUpgradeData = { EnemyDamageShrineUpgrade = { ChangeValue = 1 }, BanUnpickedBoonsShrineUpgrade = { ChangeValue = 0 },
    BoonManaReserveShrineUpgrade = { ChangeValue = 0 } }
  stock.ConfigOptionCache = { DamageMultiplier = 1.0, DamageTakenMultiplier = 1.0 }
  stock.SessionState = { MapLoads = 1, GlobalCooldowns = {}, GlobalCounts = {} }
  stock.SessionMapState = { ElapsedTimeMultiplierIgnores = {}, PlayerControlBlocks = {} }
  stock.MapState = { SpellSummons = {}, EquippedWeapons = {}, ChargedManaWeapons = {} }
  stock.GameState = { TraitsTaken = {}, WeaponsUnlocked = {}, WeaponsTouched = {}, LootPickups = {}, WorldUpgrades = {},
    RunHistory = {} }
  stock.ScreenState = { ActiveObjectives = {} }
  stock.FrameState, stock.ActiveScreens, stock.UIScriptsDeferred = {}, {}, {}
  stock.WeaponData = setmetatable({}, { __index = function(t, k) local v = { Name = k }; rawset(t, k, v); return v end })
  stock.WeaponData.WeaponStaffSwing.SecondaryWeapon = "WeaponStaffBall"
  stock.WeaponSetLookups = { HeroSpellWeapons = {} }
  stock.TraitRarityData = rawget(stock, "TraitRarityData") or { RarityValues = {} }
  stock.RandomChance = function() return false end
  stock.PropertyOrderingValuesLookup = {} -- RunData.lua SetupRunData builds it at boot
  -- Presentation and engine leaves (the guest draws its own HUD; no engine).
  for _, name in ipairs({ "SetAnimation", "CreateAnimation", "PlaySound", "DebugPrint", "DebugAssert", "TraitUIAdd",
      "TraitUIRemove", "HUDTraitAddedPresentation", "TraitUIActivateTrait", "TraitUIDeactivateTrait", "RemoveStoreItemPin",
      "LoadPackages", "UpdateManaMeterUI", "MaxHealthIncreaseText", "SetupElementalTraitUpdatedPresentation",
      "SetThingProperty", "SetLifeProperty", "RunWeaponMethod", "UpdateWeaponMana", "EquipWeapon", "UnequipWeapon",
      "SwapWeapon", "Destroy", "Attach", "HandleWeaponAnimSwaps", "UpdateHealthUI", "InCombatTextArgs",
      "SetWeaponProperty", "SetProjectileProperty", "SetEffectProperty", "ToggleControl" }) do
    stock[name] = noop
  end
  local unitProps = {}
  stock.SetUnitProperty = function(args) unitProps[#unitProps + 1] = args end
  stock.IsScreenOpen = function() return false end
  stock.IsShownInHUD = function() return true end
  stock.AddLinkedWeapons = function(list) return list end
  stock.GetUnitDataValue = function() return 1 end
  stock.GetWeaponDataValue = function() return 0 end
  stock.GetBaseDataValue = function() return 1 end
  stock.TraitElementData = rawget(stock, "TraitElementData") or {}
  stock.GetCompletedRuns = function() return 3 end
  stock.thread = function(fn, ...) if type(fn) == "function" then return fn(...) end end
  stock.wait = noop

  -- The guest's local hero: retail CreateNewHero, the default staff.
  local hero = stock.CreateNewHero(nil)
  hero.ObjectId, hero.MaxHealth, hero.Health = 40000, 30, 30
  stock.CurrentRun = { Hero = hero, CurrentRoom = { Name = "F_Combat01", Encounter = {} }, RoomHistory = {},
    BannedTraits = {}, PickedTraits = {}, WeaponsUnlocked = {} }
  stock.UpdateHeroTraitDictionary()

  -- The real guest gate, installed on these scripts as on a play client.
  local env = setmetatable({ config = {}, rom = { game = stock, log = { warning = noop, info = noop }, data = {} } },
    { __index = _G })
  local modules = {}
  function env.import(path)
    if not modules[path] then modules[path] = assert(loadfile(root .. "/src/" .. path, "t", env))() end
    return modules[path]
  end
  local Gate = env.import("hack/guest_gate.lua")
  local gate = Gate.new()
  -- Recording engine leaves for every name the gate guards, so a call
  -- through the gate is counted (state.rejected / spawns).
  local engine = {}
  for _, list in ipairs({ Gate.REJECT, Gate.LOAD_REJECT, Gate.PLATFORM, Gate.PERSIST, Gate.LOCAL_SPAWN, Gate.INTERACT,
      Gate.SPAWN_WATCH }) do
    for _, name in ipairs(list) do
      if type(rawget(stock, name)) ~= "function" then rawset(stock, name, function() engine[name] = (engine[name] or 0) + 1 end) end
    end
  end
  Gate.install(gate, stock, "test")
  local Part = env.import("hack/own_config.lua")
  local state = Part.newState()

  local function guarded(list)
    local n = 0
    for _, name in ipairs(list) do n = n + (gate.rejected[name] or 0) end
    return n
  end
  local function localTraits()
    local out = {}
    for _, t in ipairs(hero.Traits) do out[#out + 1] = ("%s:%s:%d"):format(t.Name, t.Rarity or "-", t.StackNum or 1) end
    table.sort(out)
    return table.concat(out, ",")
  end

  test("retail: the local hero is rebuilt from the configuration with stock functions", function()
    local cfg = { w = "WeaponStaffSwing", tr = { { n = "ApolloWeaponBoon", r = "Common", l = 2 },
      { n = "ChaosSpeedBlessing", r = "Rare" }, { n = "StormSpawnBoon" }, { n = "ZeusManaBoon", r = "Common" },
      { n = "ZeusWeaponBoon", r = "Epic" } } }
    local changes = Part.apply(state, stock, cfg)
    eq(changes, 5, "five traits added (incl. display-only ZeusManaBoon), the staff already equipped")
    eq(localTraits(), "ApolloWeaponBoon:Common:2,ChaosSpeedBlessing:Rare:1,StormSpawnBoon:-:1,ZeusManaBoon:Common:1,ZeusWeaponBoon:Epic:1")
    eq(table.concat(state.excluded, ","), "")
    assert(state.dropped["StormSpawnBoon.CheckDemeterStormSpawn"], "the storm spawn setup is not on the local copy")
    assert(state.dropped["ZeusManaBoon.CheckZeusManaSpawn"], "the Zeus mana spawn setup is stripped from display-only copy")
    eq(hero.TraitDictionary.ZeusManaBoon[1].H2TDisplayOnly, true, "ZeusManaBoon is display-only")
    eq(Part.compare(stock, cfg), "match")
    eq(hero.TraitDictionary.ZeusWeaponBoon ~= nil, true, "stock UpdateHeroTraitDictionary ran")
    local speed
    for _, p in ipairs(unitProps) do if p.Property == "Speed" and p.DestinationId == 40000 then speed = p end end
    assert(speed, "stock applied the blessing's unit Speed change to the local hero")
    print(("      speed change %s %s"):format(tostring(speed.ValueChangeType), tostring(speed.Value)))
    eq(#state.errors, 0, table.concat(state.errors, ";"))
  end)

  test("retail: a changed configuration replaces only what differs", function()
    local cfg = { w = "WeaponStaffSwing", tr = { { n = "ChaosSpeedBlessing", r = "Rare" }, { n = "StormSpawnBoon" },
      { n = "ZeusWeaponBoon", r = "Rare" } } }
    local removed, added = state.removed, state.added
    Part.apply(state, stock, cfg)
    eq(state.removed - removed, 3, "the Apollo boon, ZeusManaBoon, and the Epic Zeus boon")
    eq(state.added - added, 1, "the Rare Zeus boon")
    eq(localTraits(), "ChaosSpeedBlessing:Rare:1,StormSpawnBoon:-:1,ZeusWeaponBoon:Rare:1")
    eq(Part.apply(state, stock, cfg), 0, "idempotent")
  end)

  test("retail: the weapon goes through stock EquipPlayerWeapon", function()
    local cfg = { w = "WeaponDagger", tr = { { n = "ChaosSpeedBlessing", r = "Rare" } } }
    Part.apply(state, stock, cfg)
    eq(#state.errors, 0, table.concat(state.errors, ";"))
    eq(state.weapons, 1)
    eq(hero.Weapons.WeaponDagger, true); eq(hero.Weapons.WeaponStaffSwing, nil)
    eq(Part.compare(stock, cfg), "match")
  end)

  test("retail: stock per-room setup dispatches only the kept setup functions", function()
    Part.apply(state, stock, { w = "WeaponDagger", tr = { { n = "StormSpawnBoon" }, { n = "ZeusWeaponBoon", r = "Rare" } } })
    local called = {}
    local original = stock.CallFunctionName
    stock.CallFunctionName = function(name) called[#called + 1] = name end
    stock.ApplyTraitSetupFunctions(hero)
    stock.CallFunctionName = original
    for _, name in ipairs(called) do assert(Config.KEEP_SETUP[name], "dispatched " .. name) end
    -- Control: the unfiltered stock copy of the same trait has the spawn.
    local raw = stock.GetProcessedTraitData({ Unit = hero, TraitName = "StormSpawnBoon" })
    eq(raw.SetupFunction and raw.SetupFunction.Name, "CheckDemeterStormSpawn", "control: stock data has the spawn setup")
  end)

  test("retail: D040 invariants under the gate (no persistence, platform, gameplay or local spawn entry)", function()
    eq(guarded(Gate.PERSIST), 0, "gatePersist")
    eq(guarded(Gate.PLATFORM), 0, "gatePlatform")
    eq(guarded(Gate.REJECT), 0, "gateRejected")
    eq(guarded(Gate.LOCAL_SPAWN), 0, "local spawn")
    eq(guarded(Gate.INTERACT), 0, "interact")
    eq(gate.spawns.passed + gate.spawns.hidden, 0, "engine spawns")
    local load = {}
    for _, name in ipairs(Gate.LOAD_REJECT) do
      if gate.rejected[name] then load[#load + 1] = name .. ":" .. gate.rejected[name] end
    end
    -- stock EquipPlayerWeapon threads CheckQuestStatus (refused like on every map load).
    print("      load-path refusals " .. (#load > 0 and table.concat(load, ",") or "none"))
    for name, n in pairs(engine) do print(("      engine %s %d"):format(name, n)) end
    local names = {}
    for name in pairs(leaves) do names[#names + 1] = name end
    table.sort(names)
    print("      engine/presentation leaves called: " .. table.concat(names, ","))
  end)
end

print(("own_config: %d passed, %d failed"):format(passed, failures))
if failures > 0 then os.exit(1) end
