-- Seat hero integrity (D047 P2, docs/seat-context.md §9) against the installed
-- retail scripts: the guest seat's hero table is created once per run, set up
-- per room by retail SetupHeroObject/StartRoom per-hero segments in its own
-- context, draws its own boon roll with retail SetTraitsOnLoot and receives
-- the boon through retail AddTraitToHero; retail combat then applies the boon
-- for that seat only. H2T is the real hack/game.lua install; only engine
-- leaves are fixtures.
--   arg[1] = installed Content/Scripts
local scripts = assert(arg[1], "pass the installed Content/Scripts directory")
local function noop() end
local loading = true
local function auto() return setmetatable({}, { __index = function(t, k) local v = auto(); rawset(t, k, v); return v end, __call = noop }) end
local stock = setmetatable({}, { __index = function(t, key)
  if key:match("^On%u") then return noop end -- engine trigger registration
  if _G[key] ~= nil then return _G[key] end
  if loading and key:match("^%u") then local v = auto(); rawset(t, key, v); return v end
end })
stock._G, stock.Import = stock, noop
stock.Color = setmetatable({}, { __index = function() return {} end })
stock.TraitData, stock.TraitSetData, stock.LootData, stock.LootSetData = {}, {}, { TrialUpgrade = { PermanentTraits = {} } }, {}
stock.ToLookup = function(list)
  local lookup = {}
  for _, value in ipairs(list) do lookup[value] = true end
  return lookup
end
-- Engine RNG leaves of RandomLogic.lua (a deterministic LCG per rng id).
local engineRng, worldDraws = {}, 0
stock.GetTime = function() return 1 end
stock._istool = function() return true end
stock.GetConfigOptionValue = function() return 0 end
stock.randomseed = function(s, id) engineRng[id] = math.abs(math.floor(s)) % 2147483647 + 1; return id end
stock.random = function(id)
  worldDraws = worldDraws + 1
  engineRng[id] = (engineRng[id] * 48271) % 2147483647
  return (engineRng[id] - 1) / 2147483646
end
stock.randomint = function(a, b, id) return a + math.floor(stock.random(id) * (b - a + 1)) end
local traitFiles = {}
for _, god in ipairs({ "Aphrodite", "Apollo", "Ares", "Demeter", "Duo", "Hephaestus", "Hera", "Hestia", "Poseidon",
    "Zeus", "Elementals", "Chaos", "Hermes" }) do traitFiles[#traitFiles + 1] = "TraitData_" .. god end
for _, script in ipairs({ "UtilityLogic", "RandomLogic", "EventLogic", "WeaponSets", "WeaponLogic", "TraitLogic",
    "EffectData", "TraitData", table.unpack(traitFiles) }) do
  assert(loadfile(scripts .. "/" .. script .. ".lua", "t", stock))()
end
for _, script in ipairs({ "CombatLogic", "PowersLogic", "RunLogic",
    "HeroData", "EnemyData", "EnemyData_Brawler", "UpgradeLogic", "ManaLogic", "ShrineLogic", "UpgradeChoiceLogic",
    "RoomLogic", "RequirementsLogic", "CostumeLogic", "LootData", "LootData_Apollo", "LootData_Zeus", "LootData_Poseidon", "Main" }) do
  assert(loadfile(scripts .. "/" .. script .. ".lua", "t", stock))()
end
loading = false

-- Boot data the retail RunData builds (SetupRunData): trait names, god loot
-- with its TraitIndex, inheritance of the traits used here.
for name, data in pairs(stock.TraitData) do if type(data) == "table" then data.Name = data.Name or name end end
for _, set in pairs(stock.LootSetData) do
  for name, loot in pairs(set) do
    loot.Name = loot.Name or name
    local index = {}
    for _, key in ipairs({ "PriorityUpgrades", "WeaponUpgrades", "Traits", "PermanentTraits", "TemporaryTraits" }) do
      for _, trait in ipairs(loot[key] or {}) do index[trait] = true end
    end
    loot.TraitIndex = index
    stock.LootData[name] = loot
  end
end
stock.FieldLootData = {}
stock.TraitRequirements = rawget(stock, "TraitRequirements") or {}

-- Engine / presentation leaves.
stock.MetaUpgradeData = { EnemyDamageShrineUpgrade = { ChangeValue = 1 }, BanUnpickedBoonsShrineUpgrade = { ChangeValue = 0 },
  BoonManaReserveShrineUpgrade = { ChangeValue = 0 } }
stock.ConfigOptionCache = { DamageMultiplier = 1.0, DamageTakenMultiplier = 1.0 }
stock.SessionState = { MapLoads = 1, GlobalCooldowns = {}, GlobalCounts = {} }
stock.SessionMapState = { FirstHitRecord = {}, ExProjectileIds = {}, DashVolleys = {}, AmmoVolleys = {},
  PulseAmmoVolleys = {}, SummonFirstHitRecord = {}, ConsecutiveMoonBeamHits = {}, LobGunSpecialHits = {},
  DoubleStrikeProjectiles = {}, ElapsedTimeMultiplierIgnores = {}, PresentationQueue = {}, DestroyRequests = {},
  ChargeStageManaSpend = {}, RequirementChecksThisFrame = 0 }
stock.MapState = { SpellSummons = {}, EquippedWeapons = {}, ChargedManaWeapons = {} }
stock.GameState = { DamageDealtByHeroRecord = {}, DamageDealtByEnemiesRecord = {}, TraitsTaken = {}, CompletedRunsCache = 3,
  WeaponsUnlocked = {}, WeaponsTouched = {},
  DamageDealtByCharmedEnemiesRecord = {}, WeaponsUnlocked = {}, WeaponsTouched = {}, RunHistory = {}, LootPickups = {} }
stock.ScreenState = { ActiveObjectives = {} }
stock.FrameState, stock.ActiveScreens, stock.UIScriptsDeferred = {}, {}, {}
stock.ScreenData = { UpgradeChoice = { MaxChoices = 3 } }
-- Weapon data fixture: every weapon a boon names exists (retail WeaponData.lua).
stock.WeaponData = setmetatable({}, { __index = function(t, k) local v = { Name = k }; rawset(t, k, v); return v end })
stock.WeaponData.WeaponStaffSwing.SecondaryWeapon = "WeaponStaffBall" -- retail WeaponData
stock.ProjectileData = { ProjectileStaffSwing1 = { Name = "ProjectileStaffSwing1" },
  BrawlerPunch = { Name = "BrawlerPunch" }, ProjectileStaffBall = { Name = "ProjectileStaffBall" } }
stock.WeaponSetLookups = { HeroSpellWeapons = {} }
stock.TraitRarityData = rawget(stock, "TraitRarityData") or { RarityValues = {} }
stock.RandomChance = function() return false end -- crit / double damage off in combat (draws restore their own)
local retailRandomChance = function(chance, rng)
  if chance == nil then return false end
  return (rng or stock.GetGlobalRng()):Random() <= chance
end
for _, name in ipairs({ "GenericDamagePresentation", "CreateHealthBar", "UpdateHealthBar", "SetAnimation",
    "BlockedDamageInvulnerablePresentation", "CalculateManaGain", "CancelFishing", "Kill", "Shake", "PlaySound",
    "CreateAnimation", "InvulnerabilityFramePresentationStart", "InvulnerabilityFramePresentationEnd", "PlayVoiceLines",
    "HeroDamagePresentation", "draw", "DebugPrint", "MarkObjectiveFailed", "DebugAssert", "UpdateTimers",
    "ValidateCheckpoint", "SpecialHitPresentation", "DamagePresentation", "PerfectClearObjectiveFailedPresentation",
    "CheckLastStand", "CheckQuestStatus", "TraitUIAdd", "HUDTraitAddedPresentation", "TraitUIActivateTrait",
    "RemoveStoreItemPin", "LoadVoiceBank", "LoadPackages", "UpdateManaMeterUI", "MaxHealthIncreaseText",
    "SetupElementalTraitUpdatedPresentation", "TraitSacrificedPresentation", "SetThingProperty", "SetUnitProperty",
    "SetLifeProperty", "RunWeaponMethod", "ClipEvent", "UpdateWeaponMana" }) do
  stock[name] = noop
end
stock.IsScreenOpen = function() return false end
stock.IsShownInHUD = function() return true end
stock.AddLinkedWeapons = function(list) return list end
stock.TraitElementData = rawget(stock, "TraitElementData") or {}
stock.IsCharmed = function() return false end
stock.GetCompletedRuns = function() return 3 end
stock.IsFateValid = function() return false end
-- Weapon and projectile property changes reach the engine on a unit id.
local properties = {}
local function property(kind) return function(args) properties[#properties + 1] = { kind = kind, id = args.DestinationId, weapon = args.WeaponName, property = args.Property or args.WeaponProperty, value = args.Value } end end
stock.SetWeaponProperty, stock.SetProjectileProperty, stock.SetEffectProperty = property("weapon"), property("projectile"), property("effect")
stock.EquipWeapon = function() end
stock.GetUnitDataValue = noop
stock.GetWeaponDataValue = function() return 0 end
stock.GetBaseDataValue = function() return 1 end
local engineInvulnerable = {}
stock.SetInvulnerable = function(args) engineInvulnerable[args.Id] = true end
stock.SetVulnerable = function(args) engineInvulnerable[args.Id] = nil end
local shots = {}
stock.CreateProjectileFromUnit = function(args) shots[#shots + 1] = args end
local effects = {}
stock.ApplyEffect = function(args) effects[#effects + 1] = args end

local function eq(a, b, what) if a ~= b then error(("%s: expected %s, got %s"):format(what, tostring(b), tostring(a)), 2) end end

-- The primary: retail run start (CreateNewHero + UpdateHeroTraitDictionary).
local host = stock.CreateNewHero(nil) -- retail first run: default weapon and its secondary
host.ObjectId, host.MaxHealth, host.Health = 40000, 100, 100
local room = { Name = "F_Combat01", Encounter = {} }
local run = { Hero = host, CurrentRoom = room, DamageDealtByHeroRecord = {}, BannedTraits = {}, PickedTraits = {},
  DamageDealtByEnemiesRecord = {}, DamageDealtByCharmedEnemiesRecord = {}, TotalDamageTaken = 0, RoomHistory = {} }
stock.CurrentRun = run
stock.UpdateHeroTraitDictionary()
stock.ActiveEnemies = {}

-- Native guest binding fixture: the unit the room spawned for a seat, empty
-- until AttachLua gives it a table (hack/guest_input.lua, EnsureGuestActor).
local units = {}
stock.AttachLua = function(args)
  for _, unit in pairs(units) do if unit.id == args.Id then unit.actor = args.Table end end
end
local native = { h2t_guest_capacity = true, h2t_guest_actor = function(seat)
  local unit = units[seat]
  if unit then return { actor = unit.actor, id = unit.id, load = unit.load, empty = unit.actor == nil } end
end }
local config = { seatContext = "off" }
local env = setmetatable({ config = config, rom = { game = stock, log = { warning = error, info = noop }, data = native } },
  { __index = _G })
local modules = {}
function env.import(path)
  if not modules[path] then modules[path] = assert(loadfile("src/" .. path, "t", env))() end
  return modules[path]
end
local Session = env.import("protocol/session.lua")
local session = Session.new("serve")
assert(Session.join(session, "Host") == 1)
local game = env.import("hack/game.lua").new(session)
assert(Session.join(session, "Guest2", 2))
local slot = session.slots[2]
game:Install()
local Ctx = modules["hack/seat_context.lua"]
local GuestBoon = modules["hack/guest_boon.lua"]
local s = game:SeatContext()

-- A room load for seat 2: a new unit, a new binding state (guest_input).
local function arrive(load, id, health)
  stock.SessionState.MapLoads = load
  units[2] = { id = id, load = load }
  game.guestInputs = game.guestInputs or {}
  game.guestInputs[2] = { seatId = 2, id = id, hero = host, room = room, load = load, slot = slot, session = session,
    native = native, run = run, health = health }
  local ok, why = game:EnsureGuestActor(game.guestInputs[2])
  assert(ok, "bind seat 2: " .. tostring(why))
  assert(game:BoundGuestUnit(2) == units[2].actor, "fixture: seat 2 bound")
  return units[2].actor
end

------------------------------------------------------------------------------
-- 1. The seat's hero table: created once per run with the retail run-start
-- steps, in its own context.
local guest = arrive(1, 1000002)
assert(guest ~= host, "a hero table of its own")
eq(guest.ObjectId, 1000002, "bound to the room's unit")
eq(Ctx.seatHeroOf(s, run, slot), guest, "kept for the run under the roster slot")
local cacheKeys = 0
for key in pairs(stock.PreCacheTraitValues) do
  eq(type(guest.HeroTraitValuesCache[key]), "table", "run start cache " .. key)
  cacheKeys = cacheKeys + 1
end
eq(stock.CurrentRun.Hero, host, "rest value after the run-start scope")
print("seat hero: created for the run, HeroTraitValuesCache keys=" .. cacheKeys)

------------------------------------------------------------------------------
-- 2. On: the retail per-room setup in the seat's context, once per load.
-- The primary gets the same per-hero segments (retail SetupHeroObject does
-- them live) so the key sets can be compared.
Ctx.heroRoomSetup(stock, host, room, true)
local reply = game:SeatContextCommand({ "seatctx", "on" })
assert(reply:match("^OK seatctx on"), reply)
game:RefreshSeatContext()
local lines = table.concat(Ctx.lines(s), "\n")
assert(lines:find("seatContextSetup seat2=load:1,setups:1,setup:ok,", 1, true), lines)
assert(lines:find("seats=1:40000,2:1000002 notReady=none", 1, true), lines)
assert(lines:find("seatContextIntegrity seat2=ready:yes,traits:0,", 1, true), lines)
assert(lines:find(",unexplained:none", 1, true), lines)
eq(s.n.seatSetupError, nil, "retail setup raised nothing")
eq(stock.CurrentRun.Hero, host, "rest value after the setup scope")
eq(guest.Frozen, false, "per-room state set")
eq(type(guest.ManaRegenSources.Innate), type(host.ManaRegenSources.Innate), "innate mana regen as the primary")
local check = Ctx.integrity(host, guest)
eq(check.unexplained, 0, "integrity: no unexplained key difference")
for _, row in ipairs(Ctx.integrityRows(host, guest)) do print("integrity " .. row) end
local integrityReply = game:SeatContextCommand({ "seatctx", "integrity", "2" })
assert(integrityReply:find("OK seatctx integrity\n  run room=F_Combat01 handlingDeath=false hub=none down=none representative=1\n  down seats=1:standing,2:standing inert=none downs=0 revived=0 lastRevived=none ended=none killHero=0 killHeroAs=none\n  stock seat1 id=40000 hp=", 1, true)
  and integrityReply:find("\n  seat2 id=1000002 hp=", 1, true)
  and integrityReply:find("missing=0 extra=0 unexplained=0", 1, true), integrityReply)
print(integrityReply)
game:RefreshSeatContext()
assert(table.concat(Ctx.lines(s), "\n"):find("setups:1,", 1, true), "setup once per room load")

------------------------------------------------------------------------------
-- 3. The seat's own roll: retail SetTraitsOnLoot in its context, private RNG.
local function lootObject(name, id)
  local loot = stock.DeepCopyTable(stock.LootData[name])
  loot.ObjectId = id
  return loot
end
local apollo = lootObject("ApolloUpgrade", 901)
local drawsBefore = worldDraws
local roll = GuestBoon.roll(game, stock, run, { id = 1, source = apollo }, guest, 7931, 1, 2, 1)
assert(not roll.reason, tostring(roll.reason))
eq(worldDraws, drawsBefore, "the seat's draw does not touch the world RNG")
eq(stock.CurrentRun.Hero, host, "rest value after the draw")
eq(#roll.options, 3, "three choices (ScreenData.UpgradeChoice.MaxChoices)")
for _, name in ipairs(roll.options) do
  assert(stock.LootData.ApolloUpgrade.TraitIndex[name], name .. " is an Apollo boon")
  eq(roll.data[name].Name, name, "button data for " .. name)
end
local again = GuestBoon.roll(game, stock, run, { id = 1, source = apollo }, guest, 7931, 1, 2, 1)
eq(table.concat(again.options, ","), table.concat(roll.options, ","), "same opportunity, same seat: same roll")
local other = GuestBoon.roll(game, stock, run, { id = 1, source = apollo }, guest, 7931, 1, 3, 1)
print("roll seat2=" .. table.concat(roll.options, ",") .. " seat3=" .. table.concat(other.options or {}, ","))
-- The weapon boon (a damage multiplier) for the effect check below: the
-- first salt whose roll offers it.
local salt = 7931
while not roll.data.ApolloWeaponBoon do
  salt = salt + 1
  roll = GuestBoon.roll(game, stock, run, { id = 1, source = apollo }, guest, salt, 1, 2, 1)
  assert(salt < 8031, "no roll offered ApolloWeaponBoon")
end

------------------------------------------------------------------------------
-- 4. The grant: retail AddTraitToHero in the seat's context.
local hostTraits = #host.Traits
local propertiesBefore = #properties
local trait = assert(GuestBoon.grant(game, stock, run, guest, roll, "ApolloWeaponBoon", true))
eq(guest.TraitDictionary.ApolloWeaponBoon[1], trait, "TraitDictionary holds the retail trait")
eq(guest.Traits[#guest.Traits], trait, "Traits holds it")
eq(guest.SlottedTraits.Melee, "ApolloWeaponBoon", "melee slot")
eq(host.TraitDictionary.ApolloWeaponBoon, nil, "the primary does not hold it")
eq(#host.Traits, hostTraits, "the primary's traits unchanged")
eq(stock.CurrentRun.Hero, host, "rest value after the grant")
for i = propertiesBefore + 1, #properties do
  eq(properties[i].id, guest.ObjectId, "property change on the guest unit (" .. tostring(properties[i].property) .. ")")
end
print(("grant: ApolloWeaponBoon rarity=%s id=%s; guest traits=%d host traits=%d; property changes on guest unit=%d"):format(
  tostring(trait.Rarity), tostring(trait.Id), #guest.Traits, #host.Traits, #properties - propertiesBefore))

------------------------------------------------------------------------------
-- 5. Its effect, for that seat only: retail CalculateDamageMultipliers reads
-- the seat's own ValidWeaponMultiplier inside its context.
local nextId = 80
local function brawler()
  nextId = nextId + 1
  local data = stock.EnemyData.Brawler
  local unit = { ObjectId = nextId, Name = "Brawler", MaxHealth = data.MaxHealth, Health = data.MaxHealth,
    EarlyExit = true, SkipDamageText = true, SkipDamagePresentation = true, TriggersOnDamageEffects = true,
    IncomingDamageModifiers = stock.DeepCopyTable(stock.EnemyData.BaseVulnerableEnemy.IncomingDamageModifiers) }
  stock.ActiveEnemies[nextId] = unit
  return unit
end
local engineDispatch = stock.dispatch
local function onHit(args) return select(2, assert(xpcall(stock.Damage, debug.traceback, args.Victim, args))) end
local projectileId = 1000
local function hit(victim, attacker, amount, weapon, projectile)
  projectileId = projectileId + 1
  engineDispatch(onHit, { Victim = victim, AttackerTable = attacker, AttackerId = attacker.ObjectId,
    DamageAmount = amount, SourceWeapon = weapon, SourceProjectile = projectile, ProjectileId = projectileId,
    ImpactAngle = 30 })
  eq(stock.CurrentRun.Hero, host, "rest value after a dispatch")
end
local function swing(attacker)
  local victim = brawler()
  local before = victim.Health
  hit(victim, attacker, 20, "WeaponStaffSwing", "ProjectileStaffSwing1")
  return before - victim.Health
end
local modifier = trait.AddOutgoingDamageModifiers
local multiplier = modifier and modifier.ValidWeaponMultiplier
local held = false
for _, entry in ipairs(guest.OutgoingDamageModifiers or {}) do if entry.Name == "ApolloWeaponBoon" then held = true end end
assert(held, "retail AddTraitData put the modifier on the guest's OutgoingDamageModifiers")
for _, entry in ipairs(host.OutgoingDamageModifiers or {}) do assert(entry.Name ~= "ApolloWeaponBoon", "not on the primary") end
assert(type(multiplier) == "number" and multiplier > 1, "Apollo weapon multiplier " .. tostring(multiplier))
local guestSwing, hostSwing = swing(guest), swing(host)
assert(guestSwing > 20, "guest swing carries the Apollo multiplier: " .. guestSwing)
eq(hostSwing, 20, "primary swing unchanged")
print(("effect: swing guest=%s host=%s (Apollo ValidWeaponMultiplier=%s)"):format(guestSwing, hostSwing, multiplier))

------------------------------------------------------------------------------
-- 6. A second room: the same hero table, traits and HP kept, the retail
-- setup runs again for the new unit; a Poseidon special (on-hit) is granted.
guest.Health = 63
guest.Mana = 17
local guestTable = guest
guest = arrive(2, 1000010, { hp = guest.Health, maxHp = guest.MaxHealth })
eq(guest, guestTable, "the same hero table in the next room")
eq(guest.ObjectId, 1000010, "bound to the new unit")
eq(guest.Health, 63, "HP kept")
eq(guest.Mana, 17, "mana kept")
eq(guest.TraitDictionary.ApolloWeaponBoon[1], trait, "boon kept")
eq(guest.Weapons.WeaponStaffSwing, true, "weapon kept")
eq(guest.Weapons.WeaponStaffBall, true, "secondary weapon kept (retail default hero)")
propertiesBefore = #properties
game:RefreshSeatContext()
lines = table.concat(Ctx.lines(s), "\n")
assert(lines:find("seat2=load:2,setups:1,setup:ok,", 1, true) and lines:find("roomSetups:2", 1, true), lines)
assert(lines:find("seats=1:40000,2:1000010 notReady=none", 1, true), lines)
for i = propertiesBefore + 1, #properties do
  eq(properties[i].id, 1000010, "trait property changes re-applied on the new unit")
end
eq(swing(guest), guestSwing, "effect kept after the room change")
eq(swing(host), 20, "primary still unchanged")
local poseidon = lootObject("PoseidonUpgrade", 902)
local proll
salt = 100
repeat
  salt = salt + 1
  proll = GuestBoon.roll(game, stock, run, { id = 2, source = poseidon }, guest, salt, 2, 2, 1)
until (proll.data and proll.data.PoseidonSpecialBoon) or salt > 300
assert(proll.data and proll.data.PoseidonSpecialBoon, "no roll offered PoseidonSpecialBoon: " .. tostring(proll.reason))
propertiesBefore = #properties
local special = assert(GuestBoon.grant(game, stock, run, guest, proll, "PoseidonSpecialBoon", true))
eq(guest.TraitDictionary.PoseidonSpecialBoon[1], special, "second boon held")
eq(guest.TraitDictionary.ApolloWeaponBoon[1], trait, "first boon still held")
for i = propertiesBefore + 1, #properties do
  eq(properties[i].id, guest.ObjectId, "Poseidon property change on the guest unit")
end
-- A pom (StackUpgrade, StackOnly; D062, D078): the same per-seat share as a
-- boon. Retail SetTraitsOnLoot in the seat's context offers traits the seat
-- holds; the grant levels the seat's own trait (retail IncreaseTraitLevel).
do
  local pom = lootObject("StackUpgrade", 903)
  assert(pom.StackOnly, "StackUpgrade is StackOnly")
  pom.StackNum = pom.StackNum or 1
  stock.PercentFormatNamesLookup = rawget(stock, "PercentFormatNamesLookup") or {} -- RunData boot lookup read by IncreaseTraitLevel
  stock.MapState.TemporaryHealthBufferSources = stock.MapState.TemporaryHealthBufferSources or {} -- per map (RoomLogic.lua:344)
  for _, hud in ipairs({ "TraitUIRemove", "TraitUIAdd" }) do -- HUD leaves (D class)
    if type(rawget(stock, hud)) ~= "function" then stock[hud] = function() end end
  end
  local pomRoll = GuestBoon.roll(game, stock, run, { id = 3, source = pom }, guest, 4242, 3, 2, 1)
  assert(not pomRoll.reason, tostring(pomRoll.reason))
  for _, name in ipairs(pomRoll.options) do
    assert(guest.TraitDictionary[name], "the pom offers only traits the seat holds: " .. name)
  end
  local name = pomRoll.options[1]
  local held = guest.TraitDictionary[name][1]
  local before = held.StackNum or 1
  local hostBefore = host.TraitDictionary[name] and (host.TraitDictionary[name][1].StackNum or 1)
  local leveled = assert(GuestBoon.grant(game, stock, run, guest, pomRoll, name, true, "h2t/pom/seat2"))
  eq(leveled.Name, name, "the grant returns the leveled trait")
  local now = guest.TraitDictionary[name][1]
  eq(#guest.TraitDictionary[name], 1, "still one copy of the trait")
  eq(now.StackNum, before + pom.StackNum, "retail IncreaseTraitLevel on seat 2's trait")
  eq(host.TraitDictionary[name] and (host.TraitDictionary[name][1].StackNum or 1), hostBefore, "the primary's trait level unchanged")
  eq(stock.CurrentRun.Hero, host, "rest value after the pom grant")
  print(("pom: seat 2 offered %s; %s level %d -> %d"):format(table.concat(pomRoll.options, ","), name, before, now.StackNum))
end
-- On-hit: retail CheckOnDamagedPowers fires the seat's own Poseidon splash
-- from its unit (RunData builds these lookups at boot).
do
  local action = stock.TraitData.PoseidonSpecialBoon.OnEnemyDamagedAction
  for _, owner in ipairs({ action, special.OnEnemyDamagedAction }) do
    owner.ValidWeaponsLookup = stock.ToLookup(owner.ValidWeapons)
    for _, key in ipairs({ "MultihitWeaponWhitelist", "MultihitProjectileWhitelist" }) do
      owner.Args[key .. "Lookup"] = stock.ToLookup(owner.Args[key])
    end
  end
end
local specialWeapon = stock.WeaponSets.HeroSecondaryWeapons[1]
local function specialHit(attacker)
  local before = #shots
  stock._worldTime = (stock._worldTime or 10) + 5 -- past the splash cooldown
  hit(brawler(), attacker, 20, specialWeapon, "ProjectileStaffBall")
  local fired = {}
  for i = before + 1, #shots do fired[#fired + 1] = shots[i] end
  return fired
end
local guestShots, hostShots = specialHit(guest), specialHit(host)
eq(#guestShots, 1, "guest special hit: one Poseidon splash")
eq(guestShots[1].Id, guest.ObjectId, "splash fired from the guest unit")
eq(#hostShots, 0, "primary special hit: no splash (it holds no Poseidon)")
print(("room 2: Poseidon special on-hit splash guest=%d host=%d (weapon %s)"):format(#guestShots, #hostShots, specialWeapon))
print(("room 2: same table, HP=%d mana=%d, boons=%d, %s"):format(guest.Health, guest.Mana, #guest.Traits,
  lines:match("roomSetups:%d+")))

------------------------------------------------------------------------------
-- 7. The seat's health lives on its run hero table: a rebind in the next
-- room keeps it (no per-room health record; hack/down.lua brings a down seat
-- back with 1 HP, tests/stock_seat_down.lua).
guest.Health = 9
guest = arrive(3, 1000020)
eq(guest, guestTable, "same table in the next room")
eq(guest.Health, 9, "health carried by the table")
eq(#guest.Traits, 2, "boons kept")
game:RefreshSeatContext()

------------------------------------------------------------------------------
-- 8. Seat 2's lethal hit in its own context while seat 1 is alive: seat 2 is
-- held down (D026, lead A-Q7), retail Kill does not run, seat 1 is untouched.
local killedAs
local probe = function(victim) killedAs = stock.CurrentRun.Hero end
local Down = modules["hack/down.lua"]
local hpBefore = host.Health
guest.Health = 0
Ctx.scoped(s, run, guest, function() Down.kill(game, stock, probe, guest, { Killed = true }) end)
eq(killedAs, nil, "retail Kill did not run")
eq(game:SeatIsDown(2), true, "seat 2 is down")
eq(game:SeatIsDown(1), false, "seat 1 is not down")
eq(host.Health, hpBefore, "seat 1 untouched")
eq(guest.IsDead, nil, "seat 2's hero table stays")
eq(stock.CurrentRun.Hero, host, "rest value after the seat's down")
eq(table.concat(modules["hack/hooks.lua"].chain(game:Hooks(), "Kill"), ","), "seatWorld,seatDown", "Kill hooked in order")

------------------------------------------------------------------------------
-- 9. A new run: a new seat hero table.
local run2 = { Hero = host, CurrentRoom = room, BannedTraits = {}, PickedTraits = {}, RoomHistory = {} }
stock.CurrentRun = run2
local fresh = Ctx.createSeatHero(s, stock, run2, slot)
assert(fresh ~= guestTable and #fresh.Traits == 0, "a new run starts the seat with a new hero table")
stock.CurrentRun = run

print(("seat hero: passed (setup errors=%d, caught=%d, error=%d)"):format(s.n.seatSetupError or 0, s.n.caught or 0, s.n.error or 0))
eq(s.n.error or 0, 0, "no error through the seat context")
