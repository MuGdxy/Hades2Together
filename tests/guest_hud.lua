-- D096: Guest stock combat HUD & trait sidebar regression tests.
--   lua tests/guest_hud.lua                      pure/repo-only checks
--   lua tests/guest_hud.lua <Content/Scripts>    + real retail HUDLogic.lua,
--     TraitLogic.lua, TraitTrayLogic.lua, SpellLogic.lua, SpellPresentation.lua,
--     and RunLogic.lua UpdateTimers under the real guest gate (D040 invariants)
local scripts = arg and arg[1]
local root = (arg and arg[0] or ""):match("^(.*)[/\\]tests[/\\]guest_hud%.lua$") or "."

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

local function noop() end
local function makeEnv(g)
  local env = setmetatable({ config = {}, rom = { game = g or {}, log = { warning = noop, info = noop }, data = {} } },
    { __index = _G })
  local modules = {}
  function env.import(path)
    if not modules[path] then modules[path] = assert(loadfile(root .. "/src/" .. path, "t", env))() end
    return modules[path]
  end
  return env
end

-- ------------------------------------------------------------------ pure ----

test("Gate.follow and Gate.startRoom clear CurrentHubRoom/PreviousDeathAreaRoom/IsDead when entering dungeon", function()
  local g = {
    HubRoomData = { Hub_Main = { Name = "Hub_Main" }, Hub_PreRun = { Name = "Hub_PreRun" } },
    RoomData = { F_Opening01 = { Name = "F_Opening01" } },
    CurrentHubRoom = { Name = "Hub_Main" },
    PreviousDeathAreaRoom = { Name = "Hub_PreRun" },
    CurrentRun = {
      Hero = { ObjectId = 40000, Health = 30, MaxHealth = 30, IsDead = true, Traits = {}, InvulnerableFlags = {} },
      CurrentRoom = { Name = "Hub_Main" },
      RoomHistory = {},
    },
    SessionState = {},
    SessionMapState = { WeaponsDisabled = true },
    MapState = { ActiveObstacles = {}, RoomRequiredObjects = {}, CombatUIHide = { StartOver = true } },
    CombatControlsDefaults = { "Attack1" },
    thread = function(fn, ...) return fn(...) end,
    LoadMap = function() end,
    SetupHeroObject = function() end,
    SwitchActiveUnit = function() end,
    SetPlayerInvulnerable = noop,
    DisableRoomTraps = noop,
    LoadSpawnPackages = noop,
    FadeOut = noop,
    SetupRoomArt = noop,
    SetConfigOption = noop,
    GetDefaultClampIds = function() return {} end,
    SetCameraClamp = noop,
    LockCamera = noop,
    AdjustZoom = noop,
    FadeIn = noop,
    AddInputBlock = noop,
    RemoveInputBlock = noop,
    UpdateWeaponMana = noop,
    RefillMana = noop,
    ToggleCombatControl = noop,
    CheckDashOverride = noop,
    ValidateMaxHealth = noop,
    ValidateMaxMana = noop,
  }
  local showCombatCalls = 0
  g.ShowCombatUI = function()
    showCombatCalls = showCombatCalls + 1
    assert(g.CurrentHubRoom == nil, "CurrentHubRoom must be nil inside ShowCombatUI")
    assert(next(g.MapState.CombatUIHide) == nil, "CombatUIHide must be empty inside ShowCombatUI")
    assert(g.SessionMapState.WeaponsDisabled == nil, "WeaponsDisabled must be nil inside ShowCombatUI")
    g.ShowingCombatUI = true
  end

  local env = makeEnv(g)
  local Gate = env.import("hack/guest_gate.lua")
  local state = Gate.new()
  Gate.install(state, g, "test")

  eq(Gate.follow(state, g, "F_Opening01", 10), "loading")
  eq(g.CurrentHubRoom, nil, "Gate.follow clears CurrentHubRoom")
  eq(g.PreviousDeathAreaRoom, nil, "Gate.follow clears PreviousDeathAreaRoom")

  -- Simulate stale hub state arriving before StartRoom too.
  g.CurrentHubRoom = g.HubRoomData.Hub_Main
  g.PreviousDeathAreaRoom = g.HubRoomData.Hub_PreRun
  g.CurrentRun.Hero.IsDead = true
  g.SessionMapState.WeaponsDisabled = true
  g.MapState.CombatUIHide = { Leftover = true }

  Gate.startRoom(state, g, g.CurrentRun, g.CurrentRun.CurrentRoom)
  eq(g.CurrentHubRoom, nil, "Gate.startRoom clears CurrentHubRoom for dungeon")
  eq(g.PreviousDeathAreaRoom, nil, "Gate.startRoom clears PreviousDeathAreaRoom for dungeon")
  eq(g.CurrentRun.Hero.IsDead, false, "Gate.startRoom clears stale Hero.IsDead")
  eq(g.CurrentRun.SpellCharge, 0, "Gate.startRoom initializes SpellCharge")
  eq(g.SessionMapState.BlockSpellCharge, true, "Gate.startRoom blocks local spell charge")
  eq(g.SessionMapState.WeaponsDisabled, nil, "Gate.startRoom clears WeaponsDisabled")
  -- D136 S2: visual projection runs independently on the render pass, never inside Gate.startRoom.
  eq(showCombatCalls, 0, "Gate.startRoom makes zero visual ShowCombatUI calls")
  Gate.projectRoomVisuals(state, g)
  eq(showCombatCalls, 1, "Gate.projectRoomVisuals runs ShowCombatUI once")
  eq(g.ShowingCombatUI, true)

  -- Hub path in Gate.startRoom still passes hub to SetupHeroObject without corrupting hub mode.
  local seenHubInSetup
  g.SetupHeroObject = function() seenHubInSetup = g.CurrentHubRoom end
  Gate.startRoom(state, g, g.CurrentRun, g.CurrentRun.CurrentRoom, g.HubRoomData.Hub_Main)
  eq(seenHubInSetup, g.HubRoomData.Hub_Main, "hub StartRoom exposes hub during SetupHeroObject")
end)

test("HubLocal.leave clears CurrentHubRoom and HubLocal.install restores it", function()
  local g = {
    HubRoomData = { Hub_Main = { Name = "Hub_Main" }, Hub_PreRun = { Name = "Hub_PreRun" } },
    CurrentHubRoom = nil,
    PreviousDeathAreaRoom = nil,
    SessionState = {},
    GameState = { Resources = {} },
    CurrentRun = { Hero = { ObjectId = 40000, Traits = {} } },
    thread = function(fn, ...) return fn(...) end,
    LoadMap = noop,
  }
  local env = makeEnv(g)
  local Gate = env.import("hack/guest_gate.lua")
  local HubLocal = env.import("client/hub_local.lua")
  local gateState = Gate.new()
  Gate.install(gateState, g, "test")
  local st = HubLocal.new()
  st.ready = {
    id = 1, serial = 1,
    head = { kind = "resume", map = "Hub_Main", current = "Hub_Main", previous = "Hub_PreRun" },
    value = { GameState = { Resources = {} }, CurrentRun = { Hero = { ObjectId = 40000, Traits = {} } } },
  }
  HubLocal.install(st, g, Gate, gateState, nil)
  eq(g.CurrentHubRoom, g.HubRoomData.Hub_Main, "install restores CurrentHubRoom")
  eq(g.PreviousDeathAreaRoom, g.HubRoomData.Hub_PreRun, "install restores PreviousDeathAreaRoom")
  eq(gateState.mode, "local")

  HubLocal.leave(st, g, Gate, gateState, nil)
  eq(g.CurrentHubRoom, nil, "leave clears CurrentHubRoom")
  eq(g.PreviousDeathAreaRoom, nil, "leave clears PreviousDeathAreaRoom")
  eq(gateState.mode, "view")
end)

test("WalletHud mirrors own.wal.r into in-memory GameState.Resources and drives native ShowResourceUIs/UpdateMoneyUI without hand-drawn overlay", function()
  local updateCalls, showResCalls, obstacleCalls = 0, 0, 0
  local alive = { [777] = true }
  local g = {
    CurrentHubRoom = nil,
    ShowingCombatUI = true,
    ConfigOptionCache = { HUDOpacity = 1.0, ShowUIAnimations = true },
    GameState = { Resources = { Money = 0 } },
    MapState = { MoneyUI = { LastValue = 0, Floating = 0 } },
    CurrentRun = { CurrentRoom = { Name = "F_Combat01" } },
    HUDScreen = { Components = { MoneyIcon = { Id = 777 } } },
    IdExists = function(args) return alive[args.Id] == true end,
    CreateScreenObstacle = function() obstacleCalls = obstacleCalls + 1; return 900 + obstacleCalls end,
    CreateTextBox = noop,
    DestroyTextBox = noop,
    ShowResourceUIs = function() showResCalls = showResCalls + 1 end,
    UpdateMoneyUI = function(force)
      eq(force, true, "UpdateMoneyUI called with force=true")
      updateCalls = updateCalls + 1
    end,
  }
  local env = makeEnv(g)
  local WalletHud = env.import("client/wallet_hud.lua")
  local st = WalletHud.new()
  WalletHud.update(st, g, { s = 2, v = 1, r = { Money = 245, MetaCurrency = 12 } })
  eq(g.GameState.Resources.Money, 245, "Money mirrored into in-memory GameState.Resources")
  eq(g.GameState.Resources.MetaCurrency, 12, "MetaCurrency mirrored into in-memory GameState.Resources")
  eq(g.HUDScreen.H2TMoneySynced, nil, "HUDScreen not polluted with H2TMoneySynced (D102 B8)")
  eq(obstacleCalls, 0, "no redundant (1880, 980) hand-drawn obstacle created")
  eq(showResCalls, 1, "ShowResourceUIs called once")
  eq(updateCalls, 1, "UpdateMoneyUI called once")
  eq(st.shown, true)
  -- Idempotent on same value & HUDScreen.
  WalletHud.update(st, g, { s = 2, v = 1, r = { Money = 245, MetaCurrency = 12 } })
  eq(updateCalls, 1, "no redundant UpdateMoneyUI calls")
  -- Amount changes -> mirrors new value and calls UpdateMoneyUI again.
  WalletHud.update(st, g, { s = 2, v = 2, r = { Money = 310 } })
  eq(g.GameState.Resources.Money, 310)
  eq(g.GameState.Resources.MetaCurrency, nil, "removed resource cleared from mirror")
  eq(updateCalls, 2, "UpdateMoneyUI re-synced on amount change")
  -- On a room transition (new HUDScreen table), LastValue anchors and UpdateMoneyUI re-syncs cleanly.
  g.HUDScreen = { Components = { MoneyIcon = { Id = 888 } } }
  alive[888] = true
  WalletHud.update(st, g, { s = 2, v = 2, r = { Money = 310 } })
  eq(g.MapState.MoneyUI.LastValue, 310, "LastValue anchored on room transition")
  eq(updateCalls, 3, "new room MoneyIcon updated via UpdateMoneyUI")
  eq(obstacleCalls, 0, "still zero hand-drawn obstacles")
end)

-- ----------------------------------------------------------------- retail ----
if scripts then
  local loading = true
  local function auto()
    return setmetatable({}, { __index = function(t, k) local v = auto(); rawset(t, k, v); return v end, __call = noop })
  end
  local leaves = {}
  local STATE_GLOBALS = { CurrentHubRoom = true, PreviousDeathAreaRoom = true, ShowingCombatUI = true, HUDScreen = true }
  local stock = setmetatable({}, { __index = function(t, key)
    if key:match("^On%u") then return noop end
    if _G[key] ~= nil then return _G[key] end
    if STATE_GLOBALS[key] then return nil end
    if loading and key:match("^%u") then local v = auto(); rawset(t, key, v); return v end
    if not loading and key:match("^%u") and not key:match("Data$") and not key:match("Lookup$") then
      local fn = function() leaves[key] = (leaves[key] or 0) + 1 end
      rawset(t, key, fn)
      return fn
    end
  end })
  stock._G, stock.Import = stock, noop
  stock.Color = setmetatable({}, { __index = function() return { 1, 1, 1, 1 } end })
  stock.ScreenWidth, stock.ScreenHeight, stock.ScreenCenterX, stock.ScreenCenterY = 1920, 1080, 960, 540
  stock.TraitData, stock.TraitSetData, stock.LootData, stock.LootSetData = {}, {}, { TrialUpgrade = { PermanentTraits = {} } }, {}
  stock.ScreenData = {
    TraitTrayScreen = {
      TraitStartX = 48, TraitStartBottomOffset = 940, TraitSpacingY = 100, TraitSpacingX = 100,
      ComponentData = { DefaultGroup = "Combat_Menu_TraitTray" },
      ItemCategories = { {}, {}, { GameStateRequirements = {} }, { GameStateRequirements = {} } },
    },
  }
  stock.CombatUI = { AutoHideEnabled = false, HideDelay = 5, HideThreadName = "HideCombatUI" }
  stock.SpellChargeData = { EnemySpellChargeRadius = 900, EnemySpellChargeYScale = 0.6 }
  stock.ToLookup = function(list) local out = {} for _, v in ipairs(list) do out[v] = true end return out end
  stock.GetTime = function() return 1 end
  stock._worldTime = 10
  stock._istool = function() return true end
  stock.GetConfigOptionValue = function(args)
    if type(args) == "table" and args.Name == "ShowUIAnimations" then return true end
    return 0
  end
  local rng = {}
  stock.randomseed = function(s, id) rng[id] = math.abs(math.floor(s)) % 2147483647 + 1; return id end
  stock.random = function(id) rng[id] = (rng[id] * 48271) % 2147483647; return (rng[id] - 1) / 2147483646 end
  stock.randomint = function(a, b, id) return a + math.floor(stock.random(id) * (b - a + 1)) end

  for _, script in ipairs({
    "UtilityLogic", "RandomLogic", "EventLogic", "WeaponSets", "WeaponLogic", "TraitLogic",
    "EffectData", "TraitData", "TraitData_Apollo", "TraitData_Zeus", "TraitData_Poseidon",
    "TraitData_Keepsake", "TraitData_Spell", "TraitData_Chaos", "TraitData_Demeter",
    "CombatLogic", "PowersLogic", "RunLogic", "HeroData", "UpgradeLogic", "HealthLogic", "ManaLogic",
    "ShrineLogic", "RoomLogic", "RequirementsLogic", "UIData", "UpgradeChoiceLogic", "HUDData", "HUDLogic",
    "TraitTrayLogic", "SpellLogic", "SpellPresentation", "ObjectiveLogic", "Main",
  }) do
    assert(loadfile(scripts .. "/" .. script .. ".lua", "t", stock))()
  end
  loading = false

  -- Resolve TraitSetData merge and InheritFrom inheritance (as retail RunData.lua ProcessDataStore does).
  for _, setTbl in pairs(stock.TraitSetData) do
    if type(setTbl) == "table" then
      for k, v in pairs(setTbl) do if type(v) == "table" and stock.TraitData[k] == nil then stock.TraitData[k] = v end end
    end
  end
  local function inherit(data, store, seen)
    if type(data) ~= "table" or type(data.InheritFrom) ~= "table" then return end
    seen = seen or {}
    if seen[data] then return end
    seen[data] = true
    for _, parentName in ipairs(data.InheritFrom) do
      local parent = store[parentName]
      if type(parent) == "table" then
        inherit(parent, store, seen)
        for k, v in pairs(parent) do
          if data[k] == nil and k ~= "DebugOnly" then data[k] = v end
        end
      end
    end
  end
  for name, data in pairs(stock.TraitData) do
    if type(data) == "table" then
      data.Name = data.Name or name
      inherit(data, stock.TraitData)
    end
  end
  -- Disable AutoHide in synchronous mock (where waitUnmodified is a no-op so HideAfterDelay would fire at 0ms).
  if type(stock.CombatUI) == "table" then stock.CombatUI.AutoHideEnabled = false end

  stock.FieldLootData = {}
  stock.TraitRequirements = rawget(stock, "TraitRequirements") or {}
  stock.MetaUpgradeData = { EnemyDamageShrineUpgrade = { ChangeValue = 1 }, BanUnpickedBoonsShrineUpgrade = { ChangeValue = 0 },
    BoonManaReserveShrineUpgrade = { ChangeValue = 0 } }
  stock.ConfigOptionCache = { DamageMultiplier = 1.0, DamageTakenMultiplier = 1.0, ShowUIAnimations = true, HUDOpacity = 1.0 }
  stock.SessionState = { MapLoads = 1, GlobalCooldowns = {}, GlobalCounts = {} }
  stock.SessionMapState = { ElapsedTimeMultiplierIgnores = {}, PlayerControlBlocks = {}, HUDTraitsShown = {} }
  stock.MapState = { SpellSummons = {}, EquippedWeapons = {}, ChargedManaWeapons = {}, CombatUIHide = {}, ObjectiveUIHide = {},
    ActiveObstacles = {}, RoomRequiredObjects = {}, BlockTimerFlags = {}, MoneyUI = { LastValue = 0, Floating = 0 } }
  stock.GameState = { TraitsTaken = {}, WeaponsUnlocked = {}, WeaponsTouched = {}, LootPickups = {}, WorldUpgrades = {},
    RunHistory = {}, Resources = { Money = 0 }, TotalTime = 0, GameplayTime = 0 }
  stock.ScreenState = { ActiveObjectives = {} }
  stock.ScreenAnchors = { LifePipIds = {} }
  stock.FrameState, stock.ActiveScreens, stock.UIScriptsDeferred = {}, {}, { ManaMeterDirty = false }
  stock.ActiveEnemies = {}
  stock.WeaponData = setmetatable({}, { __index = function(t, k) local v = { Name = k, ManaSpendCost = 100 }; rawset(t, k, v); return v end })
  stock.WeaponData.WeaponStaffSwing.SecondaryWeapon = "WeaponStaffBall"
  stock.WeaponSetLookups = { HeroSpellWeapons = {} }
  stock.TraitRarityData = { RarityValues = { Common = 1, Rare = 2, Epic = 3, Heroic = 4, Legendary = 5, Duo = 5 } }
  stock.TraitElementData = { Fire = { BaseElement = true }, Water = { BaseElement = true }, Earth = { BaseElement = true },
    Air = { BaseElement = true }, Aether = { BaseElement = false } }
  stock.PropertyOrderingValuesLookup = {}
  stock.RandomChance = function() return false end
  stock.IsScreenOpen = function() return false end
  stock.IsGameStateEligible = function() return true end
  stock.GetCompletedRuns = function() return 3 end
  stock.GetResourceAmount = function(name) return (stock.GameState.Resources and stock.GameState.Resources[name]) or 0 end
  stock.AddLinkedWeapons = function(list) return list end
  stock.GetUnitDataValue = function() return 1 end
  stock.GetWeaponDataValue = function() return 0 end
  stock.GetBaseDataValue = function() return 1 end
  stock.GetClosest = function() return nil end
  stock.IsBiomeTimerPaused = function() return false end
  stock.HasTimerBlock = function() return false end
  stock.UnzeroMouseTether = noop
  stock.ZeroMouseTether = noop
  stock.thread = function(fn, ...) if type(fn) == "function" then return fn(...) end end
  stock.wait = noop
  stock.waitUnmodified = noop
  stock.SetThreadWait = function() return false end
  stock.killTaggedThreads = noop

  -- Recording engine UI primitives.
  local nextObjId = 50000
  local alphaById = {}
  local equippedWeapons = {}
  local destroyedIds = {}
  local sideEffects = {}
  local function recordSideEffect(name) sideEffects[name] = (sideEffects[name] or 0) + 1 end

  stock.CreateScreenComponent = function(args)
    nextObjId = nextObjId + 1
    alphaById[nextObjId] = args and args.Alpha or 0
    return { Id = nextObjId, Name = args and args.Name }
  end
  stock.CreateScreenObstacle = function(args)
    nextObjId = nextObjId + 1
    alphaById[nextObjId] = args and args.Alpha or 0
    return nextObjId
  end
  stock.SetAlpha = function(args)
    if type(args) ~= "table" then return end
    if args.Id then alphaById[args.Id] = args.Fraction end
    for _, id in ipairs(args.Ids or {}) do alphaById[id] = args.Fraction end
  end
  stock.Destroy = function(args)
    if type(args) ~= "table" then return end
    if args.Id then destroyedIds[args.Id] = true; alphaById[args.Id] = nil end
    for _, id in ipairs(args.Ids or {}) do destroyedIds[id] = true; alphaById[id] = nil end
  end
  stock.IdExists = function(args) return type(args) == "table" and args.Id ~= nil and not destroyedIds[args.Id] end
  stock.EquipWeapon = function(args)
    if type(args) == "table" and args.Name then equippedWeapons[args.Name] = (equippedWeapons[args.Name] or 0) + 1 end
  end
  for _, name in ipairs({ "AttachLua", "SetAnimation", "CreateAnimation", "StopAnimation", "SetAnimationFrameTarget",
      "CreateTextBox", "ModifyTextBox", "DestroyTextBox", "UseableOn", "UseableOff", "Attach", "Move", "Teleport",
      "PlaySound", "DebugPrint", "DebugAssert", "LoadPackages", "SetThingProperty", "SetLifeProperty",
      "SetUnitProperty", "SetWeaponProperty", "SetProjectileProperty", "SetEffectProperty", "RunWeaponMethod",
      "UnequipWeapon", "SwapWeapon", "HandleWeaponAnimSwaps", "InCombatTextArgs", "ToggleControl",
      "MaxHealthIncreaseText", "SetupElementalTraitUpdatedPresentation", "HUDTraitAddedPresentation",
      "RemoveStoreItemPin", "PulseText", "UpdateWeaponMana", "ClearHealthShroud", "CreateVignette",
      "FadeOut", "FadeIn", "LockCamera", "AdjustZoom", "SetCameraClamp", "GetDefaultClampIds",
      "SetupRoomArt", "LoadSpawnPackages", "DisableRoomTraps", "SwitchActiveUnit", "ToggleCombatControl",
      "CheckDashOverride", "AddInputBlock", "RemoveInputBlock", "LoadMapInternal" }) do
    stock[name] = noop
  end
  -- Watch dangerous timer / gameplay expiry functions that must NEVER fire on the guest.
  for _, name in ipairs({ "EndTimedBuff", "TimedBuffExpiredPresentation", "ReduceTraitUses", "Heal",
      "ChaosTimerAboutToExpirePresentation", "ChaosTimerExpirePresentation", "ChaosTimerReallyAboutToExpirePresentation",
      "ChaosTimerReallyAboutToExpirePing" }) do
    stock[name] = function() recordSideEffect(name) end
  end

  local function buildHudScreen()
    local hud = stock.DeepCopyTable(stock.ScreenData.HUD)
    hud.Components = {}
    for _, compName in ipairs({
      "HealthBack", "HealthFalloff", "HealthFill", "HealthBuffer", "HealthReserve",
      "HealthHighIndicator", "HealthLowIndicator",
      "ManaMeterBack", "ManaMeterFill", "ManaMeterReserve", "ManaLowIndicator",
      "ResourceBackingShadow", "InventoryIcon", "MoneyIcon", "RerollIcon",
      "TraitCount", "MetaUpgradeCount", "ShrinePointCount", "BountyActive", "DreamActive",
      "WeaponSlotIcon", "FamiliarSlotIcon", "AttackSlotIcon", "SpecialSlotIcon",
      "CastSlotIcon", "DashSlotIcon", "ManaSlotIcon",
    }) do
      nextObjId = nextObjId + 1
      hud.Components[compName] = { Id = nextObjId, X = 100, Y = 100, ShowAlpha = 0.5, UpdateDelay = 0, UpdateDuration = 0.1 }
      alphaById[nextObjId] = 0
    end
    stock.HUDScreen = hud
    return hud
  end

  stock.RoomData = { F_Opening01 = { Name = "F_Opening01" }, F_Combat01 = { Name = "F_Combat01" } }
  stock.HubRoomData = { Hub_Main = { Name = "Hub_Main" } }
  stock.CombatControlsDefaults = { "Attack1" }

  local hero = stock.CreateNewHero(nil)
  hero.ObjectId, hero.MaxHealth, hero.Health, hero.MaxMana, hero.Mana = 40000, 50, 50, 100, 100
  hero.InvulnerableFlags = {}
  hero.IsDead = true
  stock.CurrentRun = {
    Hero = hero,
    CurrentRoom = { Name = "F_Opening01", Encounter = {} },
    RoomHistory = {}, BannedTraits = {}, PickedTraits = {}, WeaponsUnlocked = {},
    BlockTimerFlags = {}, GameplayTime = 0, TotalTime = 0,
  }
  stock.UpdateHeroTraitDictionary()

  local env = makeEnv(stock)
  local Gate = env.import("hack/guest_gate.lua")
  local OwnConfig = env.import("hack/own_config.lua")
  local Config = env.import("multiplayer/seat_config.lua")
  local gate = Gate.new()
  local engine = {}
  -- Recording engine leaves for every name the gate guards.
  for _, list in ipairs({ Gate.REJECT, Gate.LOAD_REJECT, Gate.PLATFORM, Gate.PERSIST, Gate.LOCAL_SPAWN, Gate.INTERACT,
      Gate.SPAWN_WATCH }) do
    for _, name in ipairs(list) do
      if type(rawget(stock, name)) ~= "function" then rawset(stock, name, function() engine[name] = (engine[name] or 0) + 1 end) end
    end
  end
  Gate.install(gate, stock, "test")
  local cfgState = OwnConfig.newState()

  local function guarded(list)
    local n = 0
    for _, name in ipairs(list) do n = n + (gate.rejected[name] or 0) end
    return n
  end
  local function compNames(tbl)
    local names = {}
    for _, comp in pairs(tbl or {}) do
      if type(comp) == "table" and type(comp.TraitData) == "table" then names[#names + 1] = comp.TraitData.Name end
    end
    table.sort(names)
    return table.concat(names, ",")
  end

  test("retail negative control: stale CurrentHubRoom hides all 5 core slot icons and slotted traits in ShowTraitUI", function()
    local hud = buildHudScreen()
    stock.CurrentHubRoom = stock.HubRoomData.Hub_Main
    stock.ShowingCombatUI = true
    local sample = stock.GetProcessedTraitData({ Unit = hero, TraitName = "ApolloWeaponBoon", Rarity = "Common" })
    stock.AddTraitToHero({ TraitData = sample, SkipNewTraitHighlight = true, SkipQuestStatusCheck = true, SkipAddToHUD = true })
    stock.ShowTraitUI({})
    eq(alphaById[hud.Components.AttackSlotIcon.Id], 0, "AttackSlotIcon stays hidden when CurrentHubRoom ~= nil")
    eq(alphaById[hud.Components.ManaSlotIcon.Id], 0, "ManaSlotIcon stays hidden when CurrentHubRoom ~= nil")
    eq(alphaById[hero.Traits[1].AnchorId], 0, "slotted trait stays hidden when CurrentHubRoom ~= nil")
    -- Clean up before the D096 test.
    stock.RemoveTraitData(hero, hero.Traits[1], { SkipExpire = true })
  end)

  test("retail D096: entering dungeon clears CurrentHubRoom and lights up Attack/Special/Dash/Mana/Keepsake/Spell/Chaos sidebar", function()
    local hud = buildHudScreen()
    stock.CurrentHubRoom = stock.HubRoomData.Hub_Main
    stock.PreviousDeathAreaRoom = stock.HubRoomData.Hub_Main
    hero.IsDead = true
    stock.SetupHeroObject = function()
      stock.UpdateHeroTraitDictionary()
      stock.ApplyTraitSetupFunctions(hero)
    end
    Gate.startRoom(gate, stock, stock.CurrentRun, stock.CurrentRun.CurrentRoom)
    Gate.projectRoomVisuals(gate, stock)
    eq(stock.CurrentHubRoom, nil)
    eq(hero.IsDead, false)
    eq(stock.ShowingCombatUI, true)
    for _, slotComp in ipairs({ "AttackSlotIcon", "SpecialSlotIcon", "CastSlotIcon", "DashSlotIcon", "ManaSlotIcon" }) do
      eq(alphaById[hud.Components[slotComp].Id], 1.0, slotComp .. " faded in")
    end

    local cfg = {
      w = "WeaponStaffSwing",
      tr = {
        { n = "ApolloWeaponBoon", r = "Common" },
        { n = "ZeusSpecialBoon", r = "Rare" },
        { n = "PoseidonSprintBoon", r = "Epic" },
        { n = "ZeusManaBoon", r = "Common" },
        { n = "BlockDeathKeepsake", r = "Common" },
        { n = "TimedBuffKeepsake", r = "Rare" },
        { n = "SpellLaserTrait" },
        { n = "SpellPotionTrait" },
        { n = "ChaosTimeCurse" },
      },
    }
    local changes = OwnConfig.apply(cfgState, stock, cfg)
    eq(changes, 9, "all 9 traits applied")
    eq(#cfgState.errors, 0, table.concat(cfgState.errors, ";"))
    eq(cfgState.hudRefreshErrors, 0)
    assert(cfgState.hudRefreshes >= 1, "HUD refreshed after apply")

    -- Slotted traits visible in HUDScreen.SlottedTraitComponents.
    eq(compNames(hud.SlottedTraitComponents), "ApolloWeaponBoon,PoseidonSprintBoon,ZeusManaBoon,ZeusSpecialBoon")
    -- Active traits (Keepsake, TimedBuffKeepsake, Spells, ChaosTimeCurse) visible in HUDScreen.ActiveTraitComponents.
    eq(compNames(hud.ActiveTraitComponents), "BlockDeathKeepsake,ChaosTimeCurse,SpellLaserTrait,SpellPotionTrait,TimedBuffKeepsake")

    -- Every slotted & active trait AnchorId is faded in (> 0).
    for _, comp in pairs(hud.SlottedTraitComponents) do
      eq(alphaById[comp.TraitData.AnchorId], 1.0, "slotted visible: " .. comp.TraitData.Name)
    end
    for _, comp in pairs(hud.ActiveTraitComponents) do
      eq(alphaById[comp.TraitData.AnchorId], 1.0, "active visible: " .. comp.TraitData.Name)
    end

    -- Spell weapons were NEVER equipped locally on the guest hero.
    eq(equippedWeapons.WeaponSpellLaser, nil, "WeaponSpellLaser never equipped locally")
    eq(equippedWeapons.WeaponSpellPotion, nil, "WeaponSpellPotion never equipped locally")

    -- GuestHudLine reports accurate diagnostic summary.
    local hudLine = OwnConfig.guestHudLine(cfgState, stock)
    assert(hudLine:find("hub=none dead=false showing=true hudScreen=true", 1, true), hudLine)
    assert(hudLine:find("slotted=4:ApolloWeaponBoon,PoseidonSprintBoon,ZeusManaBoon,ZeusSpecialBoon", 1, true), hudLine)
    assert(hudLine:find("active=5:BlockDeathKeepsake,ChaosTimeCurse,SpellLaserTrait,SpellPotionTrait,TimedBuffKeepsake", 1, true), hudLine)
  end)

  test("retail D096: UpdateTimers and ApplyTraitSetupFunctions trigger ZERO local side effects on display-only traits", function()
    local dispatched = {}
    local origCall = stock.CallFunctionName
    stock.CallFunctionName = function(name) dispatched[#dispatched + 1] = name end
    stock.ApplyTraitSetupFunctions(hero)
    stock.CallFunctionName = origCall
    for _, name in ipairs(dispatched) do
      assert(Config.KEEP_SETUP[name], "unexpected setup function dispatched: " .. tostring(name))
    end

    -- Run UpdateTimers across small and huge deltas (30s, 10s, 0s thresholds).
    stock.UpdateTimers(0.5)
    stock.UpdateTimers(30)
    stock.UpdateTimers(250)
    stock.UpdateTimers(500)
    for k, n in pairs(sideEffects) do
      error("forbidden local side effect ran: " .. k .. "=" .. tostring(n))
    end
    eq(guarded(Gate.INTERACT), 0, "no SacrificeHealth reached gate")
  end)

  test("retail D096: rarity/level upgrade replaces icon cleanly with no orphan or duplicate components", function()
    local cfg = {
      w = "WeaponStaffSwing",
      tr = {
        { n = "ApolloWeaponBoon", r = "Heroic", l = 3 },
        { n = "ZeusSpecialBoon", r = "Rare" },
        { n = "ZeusManaBoon", r = "Epic" },
        { n = "BlockDeathKeepsake", r = "Common" },
      },
    }
    OwnConfig.apply(cfgState, stock, cfg)
    eq(#cfgState.errors, 0, table.concat(cfgState.errors, ";"))
    eq(compNames(stock.HUDScreen.SlottedTraitComponents), "ApolloWeaponBoon,ZeusManaBoon,ZeusSpecialBoon")
    eq(compNames(stock.HUDScreen.ActiveTraitComponents), "BlockDeathKeepsake")
    local count = 0
    for _ in pairs(stock.HUDScreen.SlottedTraitComponents) do count = count + 1 end
    eq(count, 3, "exactly 3 slotted components, no duplicates or orphans")
  end)

  test("retail D096: room transition preserves sanitized traits across LoadMap and repopulates new HUDScreen", function()
    local oldHud = stock.HUDScreen
    local stashedDuringLoad
    stock.LoadMapInternal = function()
      stashedDuringLoad = #hero.Traits
    end
    -- Re-point the gate's underlying LoadMap original is already stock.LoadMap (which calls LoadMapInternal).
    eq(Gate.follow(gate, stock, "F_Combat01", 20), "loading")
    eq(stashedDuringLoad, 0, "hero.Traits stashed during LoadMap so DoPatches cannot re-add unfiltered stock copies")
    -- Engine recreates HUDScreen on OnAnyLoad, then StartRoom runs.
    local newHud = buildHudScreen()
    assert(newHud ~= oldHud)
    Gate.startRoom(gate, stock, stock.CurrentRun, stock.CurrentRun.CurrentRoom)
    Gate.projectRoomVisuals(gate, stock)
    eq(stock.CurrentHubRoom, nil)
    eq(compNames(newHud.SlottedTraitComponents), "ApolloWeaponBoon,ZeusManaBoon,ZeusSpecialBoon")
    eq(compNames(newHud.ActiveTraitComponents), "BlockDeathKeepsake")
    -- Verify sanitized trait still has H2TDisplayOnly and no SetupFunction resurrected.
    local manaTrait = hero.TraitDictionary.ZeusManaBoon and hero.TraitDictionary.ZeusManaBoon[1]
    assert(manaTrait and manaTrait.H2TDisplayOnly == true and manaTrait.SetupFunction == nil, "ZeusManaBoon stayed sanitized")
  end)

  test("retail D096: D040 invariants hold across full HUD lifecycle", function()
    eq(guarded(Gate.PERSIST), 0, "gatePersist")
    eq(guarded(Gate.PLATFORM), 0, "gatePlatform")
    eq(guarded(Gate.REJECT), 0, "gateRejected")
    eq(guarded(Gate.LOCAL_SPAWN), 0, "localSpawn")
    eq(guarded(Gate.INTERACT), 0, "interact")
    eq(gate.spawns.passed + gate.spawns.hidden, 0, "engine spawns")
    for name, n in pairs(engine) do
      if name ~= "SetConfigOption" then error("unexpected guarded engine call: " .. name .. "=" .. tostring(n)) end
    end
  end)

  test("retail Bucket C: resolveWeaponUiTraits derives all aspect gauge traits from TraitData_Aspect.lua", function()
    local aspectEnv = setmetatable({
      TraitData = {},
      WeaponData = {},
      TraitSetData = {},
      OverwriteTableKeys = function(dst, src)
        for k, v in pairs(src or {}) do dst[k] = v end
      end,
      CombineTables = function(a, b)
        local out = {}
        for k, v in pairs(a or {}) do out[k] = v end
        for k, v in pairs(b or {}) do out[k] = v end
        return out
      end,
      rad = math.rad,
      Color = setmetatable({}, { __index = function() return {} end }),
      UIData = setmetatable({}, { __index = function() return {} end }),
      GameData = setmetatable({}, { __index = function() return {} end }),
      WeaponSets = setmetatable({}, { __index = function() return {} end }),
      LootSetData = setmetatable({}, { __index = function() return {} end }),
      PropertyChanges = {},
      ScreenData = setmetatable({}, { __index = function() return {} end }),
      HeroData = setmetatable({}, { __index = function() return {} end }),
    }, { __index = _G })
    assert(loadfile(scripts .. "/TraitData_Aspect.lua", "t", aspectEnv))()
    -- TraitData_Aspect.lua populates TraitSetData.Aspects; mirror it into TraitData as retail does.
    local td = {}
    for k, v in pairs(aspectEnv.TraitSetData.Aspects or {}) do td[k] = v end
    local byWeapon = OwnConfig.resolveWeaponUiTraits({ TraitData = td })
    eq(table.concat(byWeapon.WeaponAxe or {}, ","), "AxePerfectCriticalAspect,AxeRallyAspect")
    eq(table.concat(byWeapon.WeaponLob or {}, ","), "LobGunAspect,LobImpulseAspect")
    eq(table.concat(byWeapon.WeaponDagger or {}, ","), "DaggerBlockAspect")
    eq(table.concat(byWeapon.WeaponSuit or {}, ","), "SuitComboAspect,SuitMarkCritAspect")
  end)
end

test("Bucket C: own_config derives weapon UI gauge traits dynamically from TraitData and WeaponData", function()
  local hidden = {}
  local heroTraits = { CustomAxeGaugeAspect = true }
  local g = {
    HUDScreen = {},
    CurrentRun = { Hero = { ObjectId = 40000, Weapons = { WeaponAxe = true }, Traits = {} } },
    ScreenAnchors = { AmmoIndicatorUI = 1, AxeUI = 2, LobUI = 3, DaggerUI = 4, SuitUI = 5 },
    WeaponData = { WeaponAxe = {}, CustomAmmoWeapon = { MaxAmmo = 3 } },
    TraitData = {
      CustomAxeGaugeAspect = { RequiredWeapon = "WeaponAxe", SetupFunction = { Name = "SetupCustomAxeUI" } },
      CustomSuitAspect = { RequiredWeapon = "WeaponSuit", SetupFunction = { Name = "SetupSuitUI" } },
      CustomDaggerAspect = { RequiredWeapon = "WeaponDagger", SetupFunction = { Name = "DaggerBlockSetup" } },
      OrdinaryAxeTrait = { RequiredWeapon = "WeaponAxe" },
    },
    HeroHasTrait = function(name) return heroTraits[name] == true end,
    HideAmmoUI = function() hidden.ammo = true end,
    HideAxeUI = function() hidden.axe = true end,
    HideLobUI = function() hidden.lob = true end,
    HideDaggerUI = function() hidden.dagger = true end,
    HideSuitUI = function() hidden.suit = true end,
    ShowCombatUI = function() end,
  }
  local env = makeEnv(g)
  local OwnConfig = env.import("hack/own_config.lua")
  local byWeapon = OwnConfig.resolveWeaponUiTraits(g)
  eq(table.concat(byWeapon.WeaponAxe or {}, ","), "CustomAxeGaugeAspect")
  eq(OwnConfig.hasAmmoWeapon(g, { CustomAmmoWeapon = true }), true)
  eq(OwnConfig.hasAmmoWeapon(g, { WeaponAxe = true }), false)

  OwnConfig.refreshHud(OwnConfig.newState(), g, true)
  eq(hidden.axe, nil, "AxeUI kept because hero holds CustomAxeGaugeAspect derived from TraitData")
  eq(hidden.ammo, true, "AmmoIndicatorUI hidden when no MaxAmmo weapon equipped")
  eq(hidden.lob, true, "LobUI hidden")
  eq(hidden.dagger, true, "DaggerUI hidden")
  eq(hidden.suit, true, "SuitUI hidden")
end)

print(("guest_hud: %d passed, %d failed"):format(passed, failures))
if failures > 0 then os.exit(1) end
