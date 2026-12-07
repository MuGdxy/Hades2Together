-- Reward CLI (D037) against the installed game's Lua: a room reward spawned by
-- stock SpawnRoomReward, "reward take" running the stock OnUsed -> UseLoot ->
-- HandleLootPickup -> OpenUpgradeChoiceMenu -> HandleScreenInput chain, and
-- "reward choose" pressing the stock button (HandleUpgradeChoiceSelection ->
-- AddTraitToHero -> CloseUpgradeChoiceScreen -> CheckRoomExitsReady ->
-- UnlockRoomExits). Engine (C++) calls are doubles; every Lua function and the
-- boon/trait data come from <scripts>.
--   texlua tests/reward_cli.lua "<Hades II>/Content/Scripts" [ApolloUpgrade|PoseidonUpgrade|TrialUpgrade|MaxHealthDrop]
--     [first-run|perfect-clear|perfect-clear-all|challenge|challenge-all]  (challenge: StackUpgrade|MaxHealthDrop)
local scripts = assert(arg[1], "pass the installed Content/Scripts directory")
local pool = arg[2] or "ApolloUpgrade"
-- "first-run": F_Combat01's fixed first-run table (RoomDataF.lua:1296-1298), empty run history.
local firstRun = arg[3] == "first-run"
-- "perfect-clear" / "perfect-clear-all": the reward of a PerfectClear encounter (lead 1B).
local perfectClear = arg[3] == "perfect-clear" or arg[3] == "perfect-clear-all"
-- "challenge" / "challenge-all": an opened PerfectClear challenge switch (lead 1B).
local challenge = arg[3] == "challenge" or arg[3] == "challenge-all"

-- Hang dump (flaky, lead 2026-12-02): one run of "ApolloUpgrade first-run" hung
-- once under a heavy parallel load and never again in 660 runs. If a run loops,
-- this guard (protection only, 90 s; a run takes about 0.5 s) prints where it is
-- (Lua traceback), the RNG seed and this process's hash order, then fails.
-- A run blocked outside Lua (no instructions) is caught by tests/all.py instead.
local hangGuard, hangSeed, hangStarted = tonumber(os.getenv("H2T_HANG_GUARD") or "") or 90, nil, os.time()
local function hashOrder()
  local keys = {}
  for k in pairs({ ApolloUpgrade = 1, PoseidonUpgrade = 1, MaxHealthDrop = 1, StackUpgrade = 1, ApolloWeaponBoon = 1, ApolloSprintBoon = 1, ApolloManaBoon = 1 }) do
    keys[#keys + 1] = k
  end
  return table.concat(keys, ",")
end
local rawSethook, rawCreate = debug.sethook, coroutine.create
local hangEvery = 10000 -- instructions between two looks at the clock
local function watch()
  if os.time() - hangStarted < hangGuard then return end
  io.stdout:write(("HANG reward_cli %s %s: running %d s; rng seed now %s; hash order %s\n%s\n"):format(
    tostring(arg[2]), tostring(arg[3]), os.time() - hangStarted, tostring(hangSeed and hangSeed()), hashOrder(),
    debug.traceback("hang guard", 2)))
  io.stdout:flush()
  os.exit(3)
end
-- Hooks are per coroutine, and retail setupDebugHooks (Main.lua 234-243) clears the
-- caller's hook with debug.sethook() on every thread(): keep the guard on the main
-- thread and on every coroutine (test only).
debug.sethook = function(...)
  if select("#", ...) == 0 then return rawSethook(watch, "", hangEvery) end
  return rawSethook(...)
end
coroutine.create = function(fn)
  local co = rawCreate(fn)
  rawSethook(co, watch, "", hangEvery)
  return co
end
rawSethook(watch, "", hangEvery)

local function read(path)
  local file = assert(io.open(path, "rb"))
  local text = file:read("*a")
  file:close()
  return text
end

-- ---- stock Lua world ------------------------------------------------------
local nextId = 3000000
local objects = {}          -- id -> { name, useable, alive }
local engineCalls = {}
local function noop() end
local g
g = setmetatable({}, { __index = function(_, key)
  local value = _G[key]
  if value ~= nil then return value end
  -- Unknown capitalized globals are engine (C++) entry points: presentation,
  -- audio, input blocks. They do nothing here.
  if type(key) == "string" and key:match("^%u") then
    engineCalls[key] = true
    return noop
  end
end })
g._G = g
g._istool = function() return true end
g.Import = noop
g.Color = setmetatable({}, { __index = function() return { 0, 0, 0, 255 } end })
local function spawn(name)
  nextId = nextId + 1
  objects[nextId] = { name = name, useable = true }
  return nextId
end
g.SpawnObstacle = function(args) return spawn(args.Name) end
g.SpawnScreenObstacle = function(args) return spawn(args.Name or "Component") end
g.IdExists = function(args) return objects[args.Id] ~= nil end
g.IsUseable = function(args) return objects[args.Id] ~= nil and objects[args.Id].useable end
g.UseableOff = function(args)
  for _, id in ipairs(args.Ids or { args.Id }) do if objects[id] then objects[id].useable = false end end
end
g.UseableOn = function(args) if objects[args.Id] then objects[args.Id].useable = true end end
g.Destroy = function(args)
  for _, id in ipairs(args.Ids or { args.Id }) do objects[id] = nil end
end
g.GetName = function(args) return objects[args.Id] and objects[args.Id].name end
g.GetLocation = function() return { X = 0, Y = 0 } end
g.IsAlive = function(args) return objects[args.Id] ~= nil end
g.GetConfigOptionValue = function() return false end
g.IsInputAllowed = function() return true end
g.GetIdsByType = function() return {} end
g.GetIds = function() return {} end
g.GetClosestIds = function() return {} end
g.GetAngleBetween = function() return 0 end
g.RandomFloat = function() return 0.5 end
g.RandomInt = function(low) return low end
g.RandomChance = function() return false end
g.GetDistance = function() return 100 end
g.GetDisplayName = function(args) return args.Text end
g.GetTextBoxWidth = function() return 0 end
g.GetTraitTooltip = function() return "" end

for _, name in ipairs({ "Main", "EventLogic", "UtilityLogic", "UILogic", "TraitLogic", "UpgradeChoiceLogic",
  "InteractLogic", "RoomLogic", "RewardLogic", "RunLogic", "ResourceLogic" }) do
  assert(loadfile(scripts .. "/" .. name .. ".lua", "t", g))()
end

-- Data: the gods' LootData_<God>.lua / TraitData_<God>.lua with stock inheritance.
local runData = read(scripts .. "/RunData.lua")
local inherit = runData:sub(assert(runData:find("function ProcessDataInheritance(", 1, true)),
  assert(runData:find("function DeepInheritData(", 1, true)) - 1)
local deep = runData:sub((assert(runData:find("function DeepInheritData(", 1, true))))
deep = deep:sub(1, (assert(deep:find("\nend%s")))) .. "\nend\n"
g.inheritanceIgnores = { "DebugOnly" } -- RunData.lua local of the same name
-- Main.lua resume() asserts on a failed thread; keep the thread's traceback.
local stockResume = g.resume
g.resume = function(thread, ...)
  local ok, err = pcall(stockResume, thread, ...)
  if not ok then error(tostring(err) .. "\n" .. debug.traceback(thread), 0) end
end
assert(load(inherit .. deep, "RunData inheritance", "t", g))()

g.LootSetData, g.TraitSetData, g.LootData, g.TraitData = {}, {}, {}, {}
-- Data tables the god files only read while defining voice lines and presets.
local bagMeta = {}
local function bag() return setmetatable({}, bagMeta) end
local function zero() return 0 end
bagMeta.__index = function(t, k) local v = bag(); rawset(t, k, v); return v end
bagMeta.__add, bagMeta.__sub, bagMeta.__mul, bagMeta.__div, bagMeta.__unm = zero, zero, zero, zero, zero
bagMeta.__concat = function() return "" end
bagMeta.__lt, bagMeta.__le = function() return false end, function() return false end
for _, name in ipairs({ "GameData", "PresetEventArgs", "GlobalVoiceLines", "HeroVoiceLines", "WeaponSets",
  "LinkedTraitData", "ScreenData", "EffectData", "WeaponData", "ProjectileData", "MetaUpgradeData",
  "HeroData", "UIData", "EnemyData", "ResourceData", "WorldUpgradeData", "NamedRequirementsData",
  "HUDScreen", "ConfigOptionCache", "CombatUI", "ShowingCombatUI", "TraitTrayData", "WeaponSetLookups",
  "PercentFormatNamesLookup", "PropertyOrderingValuesLookup", "TextFormats", "Keywords", "HotLoadInfo",
  "GamepadNavigationDefaults" }) do
  g[name] = bag()
end
-- Shrine settings read by the stock roll and choice: none active.
g.MetaUpgradeData.BanUnpickedBoonsShrineUpgrade.ChangeValue = 0
g.MetaUpgradeData.EnemyDamageShrineUpgrade.ChangeValue = 0
g.RoomData = { F_Combat01 = {} } -- plain room data: no loot-point override
g.EncounterData = {}
for _, name in ipairs({ "LootData", "LootData_Apollo", "LootData_Poseidon", "LootData_Zeus", "LootData_Hera",
  "LootData_Demeter", "LootData_Aphrodite", "LootData_Hestia", "LootData_Hephaestus", "LootData_Ares" }) do
  assert(loadfile(scripts .. "/" .. name .. ".lua", "t", g))()
end
if pool == "TrialUpgrade" then
  assert(loadfile(scripts .. "/LootData_Chaos.lua", "t", g))()
end
for _, name in ipairs({ "ScreenCenterX", "ScreenCenterY", "ScreenWidth", "ScreenHeight", "ScreenCenterNativeOffsetX",
  "ScreenCenterNativeOffsetY", "ScreenScaleX", "ScreenScaleY", "ScreenWidthOverride", "ScreenHeightOverride" }) do
  g[name] = 0
end
g.LootData.TrialUpgrade =g.LootData.TrialUpgrade or { PermanentTraits = {} }
for _, name in ipairs({ "WeaponSets", "TraitData", "TraitData_Apollo", "TraitData_Poseidon", "TraitData_Zeus",
  "TraitData_Hera", "TraitData_Demeter", "TraitData_Aphrodite", "TraitData_Hestia", "TraitData_Hephaestus",
  "TraitData_Ares", "TraitData_Duo", "TraitData_Elementals", "TraitData_Staff", "HeroData", "ConsumableData",
  "RewardData", "UpgradeChoiceData" }) do
  local ok, err = pcall(assert(loadfile(scripts .. "/" .. name .. ".lua", "t", g)))
  if not ok then print("load " .. name .. ": " .. tostring(err)) end
end
if pool == "TrialUpgrade" then
  assert(loadfile(scripts .. "/TraitData_Chaos.lua", "t", g))()
end
-- RunData's ProcessDataStore(ScreenData) names each screen after its key.
assert(rawget(g.ScreenData, "UpgradeChoice"), "UpgradeChoiceData.lua did not define ScreenData.UpgradeChoice")
g.ScreenData.UpgradeChoice.Name = g.ScreenData.UpgradeChoice.Name or "UpgradeChoice"
for _, store in ipairs({ g.TraitData, g.LootData, g.ConsumableData }) do
  for name, data in pairs(store) do if type(data) == "table" then data.Name = name end end
  for _, data in pairs(store) do if type(data) == "table" then g.ProcessDataInheritance(data, store) end end
end
-- RunData.lua:928-972 TraitIndex per loot (read by IsGodTrait).
for _, data in pairs(g.LootData) do
  if type(data) == "table" then
    data.TraitIndex = {}
    for _, key in ipairs({ "WeaponUpgrades", "Traits", "PermanentTraits", "TemporaryTraits" }) do
      for _, name in pairs(data[key] or {}) do data.TraitIndex[name] = true end
    end
  end
end
g.FieldLootData = {}
local lootData = g.LootData[pool] or g.ConsumableData[pool]
assert(lootData, "unknown reward " .. pool)
local isBoon = lootData.GodLoot == true
local isTransforming = lootData.TransformingTraits == true
local isShareLoot = isBoon or isTransforming
if isBoon then assert(lootData.OnUsedFunctionName == "UseLoot" and #lootData.PriorityUpgrades > 0) end
if isTransforming then
  assert(lootData.OnUsedFunctionName == "UseLoot" and #lootData.PermanentTraits > 0 and #lootData.TemporaryTraits > 0)
end

-- ---- run, room and the mod -------------------------------------------------
local function newHero()
  local hero = g.CreateNewHero(nil, { WeaponName = "WeaponStaffSwing" })
  hero.ObjectId = spawn("_PlayerUnit")
  hero.UntargetableFlags = hero.UntargetableFlags or {}
  return hero
end
local host, guest = newHero(), newHero()
local door = { ObjectId = spawn("ErebusExitDoor"), Name = "ErebusExitDoor", Room = { Name = "F_Combat02" },
  OnUseEvents = { { FunctionName = "AttemptUseDoor" } } }
local encounter = { Name = "GeneratedF", Completed = false }
local room = { Name = "F_Combat01", Encounter = encounter, ChosenRewardType = isBoon and "Boon" or pool,
  ForceLootName = isShareLoot and pool or nil, SpawnPoints = {}, UseRecord = {}, ActiveEncounters = {} }
local firstRunTable = { "ApolloWeaponBoon", "ApolloSprintBoon", "ApolloManaBoon" }
if firstRun then room.ForceLootTableFirstRun, room.ForceCommonLootFirstRun = firstRunTable, true end
local spawnPoint = spawn("SpawnPoint")
g.GetClosest = function() return spawnPoint end
-- Deterministic engine RNG object (Lua's stock helpers call rng:Random(low, high)).
local seed = pool == "PoseidonUpgrade" and 17 or 5
hangSeed = function() return seed end
local rng = { Random = function(_, low, high)
  seed = (seed * 48271) % 2147483647
  local n = (seed - 1) / 2147483646
  if low == nil then return n end
  if high == nil then low, high = 1, low end
  if high < low then return low end
  return low + math.floor(n * (high - low + 1))
end }
g.GetGlobalRng = function() return rng end
g.CurrentRun = { Hero = host, CurrentRoom = room, LootTypeHistory = {}, LootBiomeRecord = {}, PickedTraits = {},
  BannedTraits = {}, ConsumableRecord = {}, RoomHistory = {}, NumRerolls = 0, BiomeRewardsSpawned = 0,
  TextLinesRecord = {}, EnemyUpgrades = {}, BlockTimerFlags = {}, UseRecord = {}, BiomeUseRecord = {}, ScreenViewRecord = {} }
g.GameState = { TraitsTaken = {}, LootPickups = {}, UseRecord = {}, ItemInteractions = {}, Resources = {},
  RunHistory = {}, TextLinesRecord = {}, Flags = {}, ScreensViewed = {}, TraitsSeen = {}, StoreItemPins = {}, ClearedRunsCache = 0 }
g.MapState = { RoomRequiredObjects = {}, RewardPointsUsed = {}, ActiveObstacles = {},
  OfferedExitDoors = { [door.ObjectId] = door }, EquippedWeapons = {}, BlockTimerFlags = {} }
g.SessionState = { MapLoads = 1 }
g.SessionMapState = { DeferredObstacleInitializationFinished = true, ElapsedTimeMultiplierIgnores = {},
  PresentationQueue = {}, DestroyRequests = {}, PlayerControlBlocks = {} }
-- Per-frame block and record tables the stock UI code creates on demand in a live game.
setmetatable(g.SessionMapState, { __index = function(t, k)
  if type(k) == "string" and (k:match("Blocks$") or k:match("Flags$") or k:match("Record$")) then
    local v = {}; rawset(t, k, v); return v
  end
end })
g.FrameState = {}
-- Main.lua's draw() presentation flushes are engine-side here.
g.DeferredCombatPresentation, g.DeferredUIScripts, g.DeferredAudioScripts = noop, noop, noop
g.UpdateTimers = noop -- run clock (RunLogic), unrelated to rewards
g.ExtractValues, g.SetTraitTextData = noop, noop -- tooltip text (reads engine weapon data)
g.GetShopCostMultiplier = function() return 1 end -- StoreLogic shop pricing (no shop traits)
g.ScreenState, g.ActiveScreenOrder, g.GamepadCursorRequests = {}, {}, {}
-- Screen layout (UILogic CreateScreenFromData) is presentation: one component per entry.
g.CreateScreenFromData = function(screen, componentData)
  screen.Components = screen.Components or {}
  for name in pairs(componentData or {}) do screen.Components[name] = { Id = spawn(name) } end
end
g.LootObjects, g.ActiveEnemies, g.ActiveScreens, g.ScreenAnchors = {}, {}, {}, {}

local native = { h2t_guest_capacity = true, h2t_guest_actor = function(seat)
  if seat == 2 then return { actor = guest, id = guest.ObjectId, load = 1 } end
end }
local env = setmetatable({ config = { seatContext = "on" }, rom = { game = g, data = native, log = { warning = print } } }, { __index = _G })
local modules = {}
function env.import(path)
  if not modules[path] then modules[path] = assert(loadfile("src/" .. path, "t", env))() end
  return modules[path]
end
local Session, Game, Console = env.import("protocol/session.lua"), env.import("hack/game.lua"), env.import("dev/console.lua")
local session = Session.new("serve")
assert(Session.join(session, "Host", 1) and Session.join(session, "Guest", 2))
local game = Game.new(session)
game.guestBoonSeed = 4242
game:OnMap(room.Name)
game.guestInputs = { [2] = { session = session, slot = session.slots[2], hero = host, room = room, load = 1,
  actor = guest, id = guest.ObjectId } }
assert(game:BoundGuestUnit(2) == guest)
game:Install()
-- The seat context is on as in the game (config seatContext = "on"): a seat's
-- use is a retail task that keeps the seat's hero across its waits.
game:RefreshSeatContext()
assert(env.import("hack/seat_context.lua").active(game:SeatContext()), "seat context on")
local console = Console.new(session)
local function cli(line)
  local reply = Console.execute(console, line, { command = function(words) return game:RewardCommand(words) end })
  print("> " .. line .. "\n" .. reply)
  return reply
end

-- DoUnlockRoomExits (RoomLogic.lua:3871) rolls the next rooms' rewards and
-- opens the doors; this test ends at the stock call into it.
local unlocked = 0
g.DoUnlockRoomExits = function(run, unlockedRoom)
  assert(run == g.CurrentRun and unlockedRoom == room)
  unlocked = unlocked + 1
  door.ReadyToUse = true
end

local clock = 0
local function advance(seconds)
  for _ = 1, math.floor((seconds or 3) / 0.05) do
    clock = clock + 0.05
    g.update(clock, clock)
  end
end

-- The room's one required object (the reward retail placed). Asserted to be
-- the only one: with several, "the last pairs entry" would depend on hash order.
local function onlyRequiredObject()
  local found, count = nil, 0
  for _, object in pairs(g.MapState.RoomRequiredObjects) do found, count = object, count + 1 end
  assert(count == 1, "expected exactly one room required object, got " .. count)
  return found
end

-- lead 1B: an opened PerfectClear challenge switch (retail HandleChallengeLoot)
-- with the reward `pool` (StackUpgrade: a pom; MaxHealthDrop) and one
-- LootDrops consumable (GiftDrop). "challenge": seat 2 took damage and opens
-- it, seat 1 did not; "challenge-all": both did.
if challenge then
  local Ctx = env.import("hack/seat_context.lua")
  local Shares = env.import("multiplayer/shares.lua")
  local s = game:SeatContext()
  local all = arg[3] == "challenge-all"
  local consolation = "RoomRewardConsolationPrize"
  local heals = {}
  g.CalculateHealingMultiplier = function() return 1 end
  g.Heal = function(unit, args)
    heals[#heals + 1] = { unit = unit, hero = g.CurrentRun.Hero, amount = args.HealAmount }
    unit.Health = math.min(unit.MaxHealth, unit.Health + args.HealAmount)
  end
  local function healsOf(unit)
    local list = {}
    for _, heal in ipairs(heals) do
      if heal.unit == unit then
        assert(heal.hero == unit, "a heal ran outside the healed seat's context")
        list[#list + 1] = heal.amount
      end
    end
    return list
  end
  for _, unit in ipairs({ host, guest }) do unit.MaxHealth, unit.Health = 30, 25 end
  -- ExtractValues (tooltip values, engine weapon data) is a double here; the
  -- pom roll (GetAllUpgradeableGodTraits) compares a trait's values with its
  -- next level's: a value that grows with the stack.
  g.ExtractValues = function(_, trait, dest) dest.ExtractData = { Level = trait.StackNum or 1 } end
  -- The drop (GiftDrop) adds a resource (ResourceLogic AddResource).
  g.GameState.LifetimeResourcesGained, g.CurrentRun.ResourcesGained = {}, {}
  -- A pom levels a held boon: each seat holds one (retail AddTraitToHero in its context).
  g.AddTraitToHero({ TraitName = "ApolloWeaponBoon", Rarity = "Common" })
  Ctx.scoped(s, g.CurrentRun, guest, g.AddTraitToHero, { TraitName = "ApolloWeaponBoon", Rarity = "Common" })
  assert(host.TraitDictionary.ApolloWeaponBoon and guest.TraitDictionary.ApolloWeaponBoon, "each seat holds a boon")
  local challengeEncounter = { Name = "PerfectClearChallengeF", EncounterType = "PerfectClear",
    LootDrops = { GiftDrop = { DropCount = 1 } } }
  room.ChallengeEncounter = challengeEncounter
  local switch = { ObjectId = spawn("PerfectClearChallengeSwitch"), Name = "PerfectClearChallengeSwitch", RewardType = pool,
    CurrentValue = 1 }
  -- ChallengeEncounter.PlayerTookDamage is per seat: seat 2's hit in its context.
  Ctx.scoped(s, g.CurrentRun, guest, function() challengeEncounter.PlayerTookDamage = true end)
  if all then challengeEncounter.PlayerTookDamage = true end
  assert((challengeEncounter.PlayerTookDamage == true) == all, "seat 1's own value")
  -- Seat 2 opens the switch (its retail use runs HandleChallengeLoot in its context).
  Ctx.scoped(s, g.CurrentRun, guest, g.HandleChallengeLoot, switch, challengeEncounter)
  advance(1)
  local line = table.concat(game:RewardKindLines(), "\n")
  print(line)
  local load = game.roomLoad
  local function recordNamed(name)
    for _, record in ipairs(Shares.list(load)) do
      if record.kind == name then return record end
    end
  end
  if all then
    -- Every seat took damage: retail as is, as the opener; the consolation
    -- prize for each seat, no drops.
    assert(line:find("kinds=1:" .. consolation .. ",2:" .. consolation .. " drops=1:none,2:none opener=2 runsAs=2 spawned="
      .. consolation .. ":%d+:pickup$"), line)
    assert(switch.RewardType == consolation, "retail consolation")
    local record = assert(recordNamed(consolation), "consolation share")
    assert(record.kinds == nil, "every share is the object's")
    local id = record.object.ObjectId
    assert(cli("reward take 2 " .. id):match("^OK reward take"))
    advance(3)
    assert(cli("reward take 1 " .. id):match("^OK reward take"))
    advance(3)
    assert(#healsOf(guest) == 1 and #healsOf(host) == 1, "each seat its own consolation")
    assert(not g.IdExists({ Id = id }), "the last take removed it")
    print(("reward-cli %s challenge-all: retail consolation, seat 1 +%d, seat 2 +%d HP"):format(pool, healsOf(host)[1], healsOf(guest)[1]))
    return
  end
  -- Seat 1 took no damage: retail runs as seat 1, the reward and the drop spawn.
  assert(line:find("kinds=1:" .. pool .. ",2:" .. consolation .. " drops=1:yes,2:none opener=2 runsAs=1 spawned=", 1, true), line)
  assert(switch.RewardType == pool, "no retail consolation")
  local main = assert(recordNamed(pool), "the reward's share")
  local drop = assert(recordNamed("GiftDrop"), "the drop's share")
  local isLoot = main.share == "loot"
  assert(isLoot == (pool == "StackUpgrade"), "a pom is a loot share, got " .. main.share)
  assert(Shares.kindsText(main.kinds) == "1:" .. pool .. ",2:" .. consolation, Shares.kindsText(main.kinds))
  assert(Shares.kindsText(drop.kinds) == "1:GiftDrop,2:none", Shares.kindsText(drop.kinds))
  local mainId, dropId = main.object.ObjectId, drop.object.ObjectId
  local list2 = cli("reward list 2")
  local function row(list, id)
    for line in list:gmatch("[^\n]+") do
      if line:find("reward id=" .. id .. " ", 1, true) then return line end
    end
    return ""
  end
  assert(row(list2, mainId):find("seatKind=" .. consolation .. " object=" .. pool, 1, true), list2)
  assert(row(list2, dropId):find("seatKind=none object=GiftDrop", 1, true), list2)
  -- Seat 2: its consolation prize in its context; no drop share.
  assert(cli("reward take 2 " .. mainId):match("own kind=" .. consolation), "seat 2 takes its consolation")
  advance(3)
  assert(#healsOf(guest) == 1 and healsOf(guest)[1] == 1, "seat 2 healed by its consolation")
  assert(cli("reward take 2 " .. dropId):match("^ERR .*has no share"), "seat 2 has no drop share")
  assert(g.IdExists({ Id = mainId }), "the reward stays for seat 1")
  -- Seat 1: the reward, then the drop.
  if isLoot then
    local opened = cli("reward take 1 " .. mainId)
    assert(opened:match("^OK reward take seat=1 id=%d+ opened name=StackUpgrade options="), opened)
    local option = assert(cli("reward list 1"):match("option name=([%w_]+)"), "seat 1 pom options")
    local before = host.TraitDictionary[option] and host.TraitDictionary[option][1].StackNum or 1
    assert(cli("reward choose 1 " .. option):match("^OK reward choose seat=1 option=" .. option .. " state=granted"))
    assert((host.TraitDictionary[option][1].StackNum or 1) == before + 1, "seat 1's " .. option .. " levelled")
  else
    assert(cli("reward take 1 " .. mainId):match("^OK reward take"))
    advance(3)
    assert(host.TraitDictionary.RoomRewardMaxHealthTrait, "seat 1 got its MaxHealthDrop")
  end
  advance(3)
  assert(not g.IdExists({ Id = mainId }), "every share taken: the reward is gone")
  assert(cli("reward take 1 " .. dropId):match("^OK reward take"), "seat 1 takes its drop")
  advance(3)
  assert(not g.IdExists({ Id = dropId }), "the only drop share taken: the drop is gone")
  assert(#healsOf(host) == 0, "seat 1 got no consolation")
  print(Shares.row(main, false))
  print(Shares.row(drop, false))
  print(("reward-cli %s challenge: seat 2 (took damage) +%d HP consolation, no drop; seat 1 the %s and the drop")
    :format(pool, healsOf(guest)[1], pool))
  return
end

-- lead 1B: a PerfectClear encounter's reward, the kind decided per seat
-- (hack/reward_kinds.lua). "perfect-clear": seat 2 took damage, seat 1 did
-- not; "perfect-clear-all": both did.
if perfectClear then
  local Ctx = env.import("hack/seat_context.lua")
  local Shares = env.import("multiplayer/shares.lua")
  local s = game:SeatContext()
  local all = arg[3] == "perfect-clear-all"
  local consolation = "RoomRewardConsolationPrize"
  -- HealthLogic.lua is not loaded: its Heal and multiplier are doubles that
  -- record who was healed and in whose context.
  local heals = {}
  g.CalculateHealingMultiplier = function() return 1 end
  g.Heal = function(unit, args)
    heals[#heals + 1] = { unit = unit, hero = g.CurrentRun.Hero, amount = args.HealAmount }
    unit.Health = math.min(unit.MaxHealth, unit.Health + args.HealAmount)
  end
  for _, unit in ipairs({ host, guest }) do unit.MaxHealth, unit.Health = 30, 25 end
  -- Encounter.PlayerTookDamage is per seat (hack/seat_fields.lua): seat 2's
  -- hit, written in its context; seat 1's only in the -all variant.
  Ctx.scoped(s, g.CurrentRun, guest, function() encounter.PlayerTookDamage = true end)
  if all then encounter.PlayerTookDamage = true end
  assert(Ctx.scoped(s, g.CurrentRun, guest, function() return encounter.PlayerTookDamage end) == true, "seat 2 took damage")
  assert((encounter.PlayerTookDamage == true) == all, "seat 1's own value")
  g.thread(g.SpawnPerfectClearRoomReward, encounter)
  advance(1)
  encounter.Completed = true
  local reward = onlyRequiredObject()
  local kindLines = table.concat(game:RewardKindLines(), "\n")
  print(kindLines)
  local function healsOf(unit)
    local list = {}
    for _, heal in ipairs(heals) do
      if heal.unit == unit then
        assert(heal.hero == unit, "a heal ran outside the healed seat's context")
        list[#list + 1] = heal.amount
      end
    end
    return list
  end
  if all then
    -- Every seat earned the consolation: retail as is (ChangeReward), one
    -- consolation object, each seat its own (D062).
    assert(reward and reward.Name == consolation, "retail consolation object, got " .. tostring(reward and reward.Name))
    assert(room.ChangeReward == consolation, "retail ChangeReward")
    assert(kindLines:find("kinds=1:" .. consolation .. ",2:" .. consolation .. " spawned=retail", 1, true), kindLines)
    assert(cli("reward take 2 " .. reward.ObjectId):match("^OK reward take"))
    advance(3)
    assert(cli("reward take 1 " .. reward.ObjectId):match("^OK reward take"))
    advance(3)
    assert(#healsOf(guest) == 1 and #healsOf(host) == 1, "each seat healed once")
    assert(not g.IdExists({ Id = reward.ObjectId }), "the last take removed the object")
    assert(unlocked == 1, "exits unlocked once")
    print(("reward-cli %s perfect-clear-all: retail consolation, seat 1 +%d, seat 2 +%d HP"):format(pool, healsOf(host)[1], healsOf(guest)[1]))
    return
  end
  -- Seat 1 earned the normal reward: the normal object spawns; seat 2's
  -- share is the consolation prize.
  assert(reward and reward.Name == pool, "the normal object spawns, got " .. tostring(reward and reward.Name))
  assert(room.ChangeReward == nil, "no retail ChangeReward")
  assert(kindLines:find("kinds=1:" .. pool .. ",2:" .. consolation .. " spawned=" .. pool .. " object=" .. reward.ObjectId, 1, true), kindLines)
  local list2 = cli("reward list 2")
  assert(list2:find("seatKind=" .. consolation .. " object=" .. pool, 1, true), list2)
  assert(not list2:find("share=seat2", 1, true), "seat 2 has no " .. pool .. " options")
  local list1 = cli("reward list 1")
  assert(not list1:find("seatKind=", 1, true), list1)
  local function takeConsolation(last)
    local before = #guest.Traits
    local reply = cli("reward take 2 " .. reward.ObjectId)
    assert(reply:match("^OK reward take seat=2 id=%d+ .*own kind=" .. consolation .. " object=" .. pool .. " seat=2 waiting="
      .. (last and "none" or "1")), reply)
    advance(3)
    local got = healsOf(guest)
    assert(#got == 1 and got[1] == 1 and guest.Health == 26, "seat 2 got the consolation heal (1) in its context")
    assert(#guest.Traits == before, "seat 2 got nothing of " .. pool)
    -- Refused: already taken (or, after the last share, the object is gone).
    assert(cli("reward take 2 " .. reward.ObjectId):match(last and "^ERR " or "^ERR .*already%-taken"), "seat 2 took twice")
  end
  if isBoon then
    -- Seat 2 (consolation) first: the requirement goes, the exits open, the
    -- boon stays for seat 1.
    takeConsolation(false)
    assert(g.MapState.RoomRequiredObjects[reward.ObjectId] == nil, "the first take releases the requirement")
    assert(unlocked == 1 and room.ExitsUnlocked == true, "exits unlocked by the first take")
    assert(g.IdExists({ Id = reward.ObjectId }) and g.IsUseable({ Id = reward.ObjectId }), "the boon stays for seat 1")
    assert(cli("reward take 1 " .. reward.ObjectId):match("^OK reward take seat=1 id=%d+ opened name=" .. pool))
    local option = assert(cli("reward list 1"):match("option name=([%w_]+)"), "seat 1 options")
    assert(cli("reward choose 1 " .. option):match("^OK reward choose seat=1 option=" .. option .. " state=granted"))
    assert(host.TraitDictionary[option], "seat 1 holds " .. option)
    assert(g.GameState.LootPickups[pool] == 1, "the boon's world part ran at its first loot claim")
    advance(3)
    assert(not g.IdExists({ Id = reward.ObjectId }), "every seat took its share: the boon is gone")
    assert(#healsOf(host) == 0, "seat 1 got no consolation")
  else
    -- Seat 1 (normal) first on a stand-in; seat 2 (consolation) last: the
    -- object leaves after its share.
    local maxHealth = function(unit) return unit.TraitDictionary and unit.TraitDictionary.RoomRewardMaxHealthTrait end
    assert(cli("reward take 1 " .. reward.ObjectId):match("^OK reward take seat=1 .* kept waiting=2"))
    advance(3)
    assert(pool ~= "MaxHealthDrop" or maxHealth(host), "seat 1 got " .. pool)
    assert(g.IdExists({ Id = reward.ObjectId }), "the object stays for seat 2")
    takeConsolation(true)
    assert(pool ~= "MaxHealthDrop" or not maxHealth(guest), "seat 2 got no " .. pool)
    assert(not g.IdExists({ Id = reward.ObjectId }), "the last share retired the object")
    assert(g.MapState.ActiveObstacles[reward.ObjectId] == nil, "retired from ActiveObstacles")
  end
  assert(unlocked == 1, "exits unlocked once")
  local record = Shares.find(game.roomLoad, reward.ObjectId)
  local row = Shares.row(record, false)
  print(row)
  assert(row:find("kinds=1:" .. pool .. ",2:" .. consolation, 1, true) and row:find("2:" .. consolation, 1, true), row)
  local useLines = table.concat(game:UseLines(), "\n")
  assert(useLines:find("useTask n=%d+ seat=2 kind=pickup name=" .. pool .. " id=" .. reward.ObjectId .. " running=false ok=true"), useLines)
  print(("reward-cli %s perfect-clear: object %s; seat 2 (took damage) +%d HP consolation in its context; seat 1 its %s")
    :format(pool, reward.Name, healsOf(guest)[1], pool))
  return
end

-- The encounter's stock room reward.
g.thread(g.SpawnRoomReward, encounter)
advance(1)
encounter.Completed = true

-- ---- list / take / choose for the primary seat --------------------------------
local reward = onlyRequiredObject()
assert(reward and reward.Name == pool, "stock SpawnRoomReward did not place " .. pool)
local mainlinePlays = {}
if isTransforming then
  reward.ManualRecordUse = true
  reward.NextInteractLines = { Name = "ChaosAboutChronosNightmare01_B" }
  g.PlayTextLines = function(source, textLines)
    assert(not g.CurrentRun.UseRecord[source.Name], "RecordUse must not run before PlayTextLines (PathFalse UseRecord.TrialUpgrade)")
    mainlinePlays[#mainlinePlays + 1] = { source = source, name = textLines and textLines.Name, hero = g.CurrentRun.Hero }
  end
end
local listed = cli("reward list 1")
local rewardType = isBoon and "boon" or isTransforming and "loot" or "consumable"
assert(listed:find("reward id=" .. reward.ObjectId .. " type=" .. rewardType .. " name=" .. pool, 1, true))
assert(g.CheckRoomExitsReady(room) == false, "exits are ready before the reward is taken")
print("exits ready before take: false")
assert(cli("reward take 1 " .. reward.ObjectId):match("^OK reward take"))
advance(3)
if not isShareLoot then
  -- Room consumable, one per seat (D062): the retail UseConsumableItem runs in
  -- the taking seat's context; the first take releases the room's requirement
  -- (retail's own CheckRoomExitsReady unlocks the exits) while the object
  -- stays for the other seat, whose take removes it.
  local function maxHealthTrait(unit)
    local list = unit.TraitDictionary and unit.TraitDictionary.RoomRewardMaxHealthTrait
    return list and list[1]
  end
  local trait = maxHealthTrait(host)
  assert(pool ~= "MaxHealthDrop" or (trait and trait.PropertyChanges[1].ChangeValue == lootData.AddMaxHealth),
    "MaxHealthDrop trait missing on seat 1's hero")
  assert(pool ~= "MaxHealthDrop" or maxHealthTrait(guest) == nil, "seat 2 got seat 1's consumable")
  assert(g.MapState.RoomRequiredObjects[reward.ObjectId] == nil, "the first take releases the requirement")
  assert(g.IdExists({ Id = reward.ObjectId }) and g.IsUseable({ Id = reward.ObjectId }), "the object stays for seat 2")
  assert(g.CheckRoomExitsReady(room) == true and room.ExitsUnlocked == true)
  advance(3)
  assert(unlocked == 1 and door.ReadyToUse == true)
  assert(cli("reward take 1 " .. reward.ObjectId):match("^ERR .*already%-taken"), "seat 1 took the consumable twice")
  assert(cli("reward take 2 " .. reward.ObjectId):match("^OK reward take"), "seat 2 takes its own")
  advance(3)
  local guestTrait = maxHealthTrait(guest)
  assert(pool ~= "MaxHealthDrop" or (guestTrait and guestTrait.PropertyChanges[1].ChangeValue == lootData.AddMaxHealth),
    "MaxHealthDrop trait missing on seat 2's hero")
  assert(pool ~= "MaxHealthDrop" or #host.Traits == 1, "seat 1 got a second consumable")
  assert(not g.IdExists({ Id = reward.ObjectId }), "the last seat's take removes the object")
  assert(cli("reward take 2 " .. reward.ObjectId):match("^ERR "), "consumable taken twice by seat 2")
  assert(unlocked == 1, "exits unlocked once")
  print(("reward-cli %s: one per seat (D062): seat 1 %s, seat 2 %s; first take unlocked the exits; the last take removed it; repeats refused")
    :format(pool, trait and ("+" .. trait.PropertyChanges[1].ChangeValue) or "no trait",
      guestTrait and ("+" .. guestTrait.PropertyChanges[1].ChangeValue) or "no trait"))
  return
end
-- Every seat the same (P3, D049): seat 1 opened its own share; no retail
-- choice menu opens on the authority.
if isTransforming then
  assert(#mainlinePlays == 1 and mainlinePlays[1].name == "ChaosAboutChronosNightmare01_B"
    and mainlinePlays[1].hero == host, "mainline Chaos pickup dialogue did not play once in seat 1's context")
end
listed = cli("reward list 1")
assert(not g.ScreenAnchors.ChoiceScreen, "a retail choice menu opened on the authority")
assert(listed:find("share=seat1 round=1 state=open", 1, true), listed)
assert(g.GameState.UseRecord[pool] == 1, "loot take records GameState.UseRecord[" .. pool .. "] once")
assert(g.CurrentRun.LootTypeHistory[pool] == 1, "loot take records CurrentRun.LootTypeHistory[" .. pool .. "] once")
local option, rarity
for name, level in listed:gmatch("option name=([%w_]+) rarity=(%w+)") do
  if not option then option, rarity = name, level end
  local god = pool:gsub("Upgrade$", "")
  assert(name:find(god, 1, true) or g.LootData[pool].TraitIndex[name], "foreign option " .. name)
end
assert(option and rarity ~= "nil", "seat 1 roll has no option")
assert(g.IsUseable({ Id = reward.ObjectId }), "the world object stays useable while shares are open")

local function heldTrait(unit, optName)
  if not isTransforming then
    return unit.TraitDictionary and unit.TraitDictionary[optName] and unit.TraitDictionary[optName][1]
  end
  for _, trait in ipairs(unit.Traits or {}) do
    if type(trait.OnExpire) == "table" and type(trait.OnExpire.TraitData) == "table"
      and trait.OnExpire.TraitData.Name == optName then
      return trait
    end
  end
end

-- Seat 2 takes its own share.
local guestList = cli("reward list 2")
assert(guestList:find("type=" .. rewardType .. " name=" .. pool .. " share=seat2 round=1 state=available", 1, true), "no seat 2 share")
assert(cli("reward choose 2 " .. option):match("^ERR .*take the reward first"))
local opened = cli("reward take 2 " .. reward.ObjectId)
advance(3)
if isTransforming then
  assert(#mainlinePlays == 1, "mainline Chaos pickup dialogue replayed on seat 2 take")
end
local guestOptions = assert(opened:match("^OK reward take seat=2 id=%d+ opened name=" .. pool .. " options=([%w_,]+)"), opened)
guestList = cli("reward list 2")
local guestOption, guestRarity
for name, level in guestList:gmatch("option name=([%w_]+) rarity=(%w+)") do
  -- Prefer an option seat 1 is not taking, to show the shares are separate.
  if not guestOption or (guestOption == option and name ~= option) then guestOption, guestRarity = name, level end
end
assert(guestOption and guestRarity ~= "nil", "seat 2 roll has no rarity")
assert(cli("reward choose 2 NotAnOption"):match("^ERR "))

local function heldRarity(trait)
  if isTransforming then
    return trait and type(trait.OnExpire) == "table" and type(trait.OnExpire.TraitData) == "table"
      and trait.OnExpire.TraitData.Rarity or nil
  end
  return trait and trait.Rarity or nil
end

-- Seat 1 chooses first: retail grant in its context, then the world part of
-- the first claim (required object cleared, exits unlocked) at once.
local beforeHost = #host.Traits
local chose = cli("reward choose 1 " .. option)
assert(chose:match("^OK reward choose seat=1 option=" .. option .. " state=granted instance="), chose)
local held = heldTrait(host, option)
assert(held and (isTransforming or held.Name == option) and heldRarity(held) == rarity, "seat 1 does not hold " .. option)
assert(#host.Traits == beforeHost + 1)
assert(g.MapState.RoomRequiredObjects[reward.ObjectId] == nil, "reward still required after the first claim")
assert(g.CheckRoomExitsReady(room) == true, "exits not ready after the first claim")
advance(3)
assert(unlocked == 1 and door.ReadyToUse == true, "stock UnlockRoomExits did not reach DoUnlockRoomExits")
assert(g.IdExists({ Id = reward.ObjectId }) and g.IsUseable({ Id = reward.ObjectId }),
  "the object left before seat 2 claimed")
print(("seat 1 holds %s/%s; first claim: RoomRequiredObjects cleared, CheckRoomExitsReady=true, door.ReadyToUse=%s")
  :format(held.Name, tostring(heldRarity(held)), tostring(door.ReadyToUse)))
listed = cli("reward list 1")
if isBoon then
  assert(listed:find("held name=" .. held.Name .. " rarity=" .. rarity .. " stacks=1", 1, true))
else
  assert(listed:find("state=consumed choice=" .. option, 1, true))
end
assert(cli("reward choose 1 " .. option):match("^ERR .*already%-taken choice=" .. option), "repeat seat 1 choose accepted")
assert(cli("reward take 1 " .. reward.ObjectId):match("^ERR .*already%-taken"), "seat 1 took its share twice")

-- Seat 2's receipt protocol around the retail grant (D001/D025: its own roll,
-- claimed once). A reconnect keeps the roll.
local listedBefore = cli("reward list 2")
assert(Session.release(session, 2))
assert(Session.join(session, "Guest", 2) == 2)
assert(cli("reward list 2") == listedBefore, "reconnect changed seat 2's share")
-- An unbound seat cannot claim; the selection stays open.
local bound = native.h2t_guest_actor
native.h2t_guest_actor = function() end
assert(cli("reward choose 2 " .. guestOption):match("^ERR "), "unbound seat 2 claimed")
native.h2t_guest_actor = bound
-- A receipt refused after the retail grant: the trait is taken back the
-- retail way (RemoveTraitData in the seat's context), nothing is held.
local shareReward = game.roomLoad.boonOffer.reward
local expectedId = table.concat({ "h2t", game.roomLoad.id, shareReward.id, 2, guest.ObjectId }, "/")
shareReward.seats[1].instanceId, shareReward.seats[1].realId = expectedId, shareReward.seats[1].instanceId
local guestTraitsBefore = #guest.Traits
local refused = cli("reward choose 2 " .. guestOption)
assert(refused:match("^ERR .*grant not confirmed"), refused)
assert(#guest.Traits == guestTraitsBefore and not heldTrait(guest, guestOption), "refused grant left a trait")
shareReward.seats[1].instanceId, shareReward.seats[1].realId = shareReward.seats[1].realId, nil

-- Seat 2's share is unaffected by seat 1's grant and is granted once; the
-- last online seat's claim takes the object out of the world.
local hostTraits = #host.Traits
local hostCache = host.HeroTraitValuesCache
local granted = cli("reward choose 2 " .. guestOption)
assert(granted:find("instance=" .. expectedId, 1, true), "receipt id " .. granted)
-- Retail AddTraitToHero ran with CurrentRun.Hero = seat 2 (hack/guest_boon.lua):
-- its dictionary and caches were rebuilt for it, seat 1's are untouched.
assert(g.CurrentRun.Hero == host and host.HeroTraitValuesCache == hostCache, "seat 1 caches replaced")
local guestHeld = heldTrait(guest, guestOption)
assert(guest.SlottedTraits and guestHeld, "seat 2 dictionary not rebuilt")
assert(granted:match("^OK reward choose seat=2 option=" .. guestOption .. " state=granted instance="), granted)
assert(guestHeld and heldRarity(guestHeld) == guestRarity and #host.Traits == hostTraits)
assert(heldTrait(host, guestOption) ~= guestHeld)
assert(not heldTrait(guest, option) or option == guestOption, "seat 1 grant leaked to seat 2")
assert(cli("reward choose 2 " .. guestOption):match("^ERR .*already%-taken"), "repeat seat 2 choose accepted")
guestList = cli("reward list 2")
assert(guestList:find("state=consumed choice=" .. guestOption, 1, true))
if isBoon then
  assert(guestList:find("held name=" .. guestHeld.Name .. " rarity=" .. guestRarity, 1, true))
end
assert(not g.IdExists({ Id = reward.ObjectId }), "every online seat claimed: the object is gone")
assert(unlocked == 1, "exits unlocked once")
if firstRun then
  -- Both seats draw from the room's fixed first-run list, all Common (stock ForceCommonLootFirstRun).
  local allowed = {}
  for _, name in ipairs(firstRunTable) do allowed[name] = true end
  for name in listed:gmatch("option name=([%w_]+)") do assert(allowed[name], "seat 1 option outside the first-run table: " .. name) end
  for name in guestOptions:gmatch("[%w_]+") do assert(allowed[name], "seat 2 option outside the first-run table: " .. name) end
  assert(rarity == "Common" and guestRarity == "Common")
end
print(("reward-cli %s%s: seat 1 %s/%s, seat 2 %s/%s (options %s); exits unlocked at the first claim; object gone after the last; repeats refused")
  :format(pool, firstRun and " first-run" or "", option, rarity, guestOption, guestRarity, guestOptions))

-- Regression (M0 S3 3.2 & S5 5.1):
-- 1) Free CreateLoot outside SpawnRoomReward (e.g. HermesFirstPickUp -> GiveLoot)
--    registers as a per-seat share immediately, while BoughtFromShop stays excluded.
-- 2) SpawnRoomReward with WaitUntilPickup=true registers its loot before yielding
--    and firstClaim notifies UIData.BoonMenuId so the opening encounter resumes.
do
  local notified = {}
  local prevNotify = g.notifyExistingWaiters
  g.UIData = g.UIData or { BoonMenuId = "BoonMenu" }
  g.notifyExistingWaiters = function(name)
    notified[#notified + 1] = name
    if type(prevNotify) == "function" then return prevNotify(name) end
  end
  local shopLoot = g.CreateLoot({ Name = pool, SpawnPoint = 40055, BoughtFromShop = true })
  assert(not (game.roomLoad.lootOffers and game.roomLoad.lootOffers[shopLoot.ObjectId]),
    "shop loot must not register as a free share")
  local freeLoot = g.CreateLoot({ Name = pool, SpawnPoint = 40055 })
  assert(game.roomLoad.lootOffers and game.roomLoad.lootOffers[freeLoot.ObjectId],
    "free CreateLoot outside SpawnRoomReward must register as a per-seat share")
  local takeFree = cli("reward take 1 " .. freeLoot.ObjectId)
  local freeOpt = assert(takeFree:match("^OK reward take seat=1 id=%d+ opened name=" .. pool .. " options=([%w_]+)"), takeFree)
  freeLoot.MenuNotify = g.UIData.BoonMenuId
  local chooseFree = cli("reward choose 1 " .. freeOpt)
  assert(chooseFree:match("^OK reward choose seat=1 option=" .. freeOpt .. " state=granted"), chooseFree)
  local sawMenuNotify = false
  for _, n in ipairs(notified) do if n == g.UIData.BoonMenuId then sawMenuNotify = true end end
  assert(sawMenuNotify, "firstClaim must notify UIData.BoonMenuId for WaitUntilPickup encounters")
  g.notifyExistingWaiters = prevNotify
  print("reward-cli extra-loot: free CreateLoot registered, BoughtFromShop excluded, BoonMenuId notified")
end
