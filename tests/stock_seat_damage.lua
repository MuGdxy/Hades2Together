-- Seat parity of the installed damage rules (docs/four-player-run.md).
-- Runs retail Damage / CalculateDamageMultipliers with a primary hero and a
-- guest seat hero, both made by retail CreateNewHero, against retail enemy
-- data. Only engine/presentation leaves are fixtures.
--   arg[1] = installed Content/Scripts
--   arg[2] = "stock" checks the unpatched retail result (the guest is a
--            non-player there: BaseVulnerability x10), else the H2T install.
local scripts = assert(arg[1], "pass the installed Content/Scripts directory")
local mode = arg[2] or "h2t"
local function noop() end
local loading = true
-- Data tables the loaded scripts only read at load time (ConstantsData...).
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
for _, script in ipairs({ "UtilityLogic", "EventLogic", "WeaponSets", "WeaponLogic", "TraitLogic",
    "CombatLogic", "RunLogic", "HeroData", "EnemyData", "EnemyData_Brawler", "EnemyData_Lovesick" }) do
  assert(loadfile(scripts .. "/" .. script .. ".lua", "t", stock))()
end
loading = false

-- Engine/presentation leaves.
stock.MetaUpgradeData = { EnemyDamageShrineUpgrade = { ChangeValue = 1 } }
stock.ConfigOptionCache = { DamageMultiplier = 1.0, DamageTakenMultiplier = 1.0 }
stock.SessionState = { MapLoads = 1, GlobalCooldowns = {}, GlobalCounts = {} }
stock.SessionMapState = { FirstHitRecord = {}, ExProjectileIds = {}, DashVolleys = {}, AmmoVolleys = {},
  PulseAmmoVolleys = {}, SummonFirstHitRecord = {}, ConsecutiveMoonBeamHits = {}, LobGunSpecialHits = {},
  DoubleStrikeProjectiles = {} }
stock.MapState = { SpellSummons = {} }
stock.GameState = { DamageDealtByHeroRecord = {}, DamageDealtByEnemiesRecord = {},
  DamageDealtByCharmedEnemiesRecord = {}, WeaponsUnlocked = {}, WeaponsTouched = {} }
stock.ScreenState = { ActiveObjectives = {} }
stock.WeaponData = { WeaponStaffSwing = { Name = "WeaponStaffSwing" } }
stock.ProjectileData = { ProjectileStaffSwing1 = { Name = "ProjectileStaffSwing1" },
  BrawlerPunch = { Name = "BrawlerPunch" } }
stock.EffectData = {}
stock._worldTime = 10
stock.RandomChance = function() return false end -- crit / double damage off: deterministic
for _, name in ipairs({ "GenericDamagePresentation", "CreateHealthBar", "UpdateHealthBar", "SetAnimation",
    "BlockedDamageInvulnerablePresentation", "CheckOnDamagedPowers", "CalculateManaGain", "CancelFishing",
    "CheckInvulnerabilityFrameTrigger", "UpdateHealthUI", "Kill", "Shake", "PlaySound", "CreateAnimation",
    "thread" }) do
  stock[name] = noop
end
stock.IsScreenOpen = function() return false end
stock.IsCharmed = function() return false end

local host = stock.CreateNewHero(nil, { WeaponName = stock.HeroData.DefaultWeapon })
local guest = stock.CreateNewHero(nil, { WeaponName = stock.HeroData.DefaultWeapon })
host.ObjectId, guest.ObjectId = 40000, 1000002
for _, hero in ipairs({ host, guest }) do hero.HeroTraitValuesCache.OnDamageEnemyFunction = {} end -- live: trait cache
local room = { Name = "F_Combat01", Encounter = {} }
stock.CurrentRun = { Hero = host, CurrentRoom = room, DamageDealtByHeroRecord = {},
  DamageDealtByEnemiesRecord = {}, DamageDealtByCharmedEnemiesRecord = {}, TotalDamageTaken = 0 }
stock.ActiveEnemies = {}

-- A retail F enemy: BaseVulnerableEnemy carries IncomingDamageModifiers
-- BaseVulnerability { NonPlayerMultiplier = 10, Multiplicative = true }.
local function enemy(id, name, outgoing)
  local data = stock.EnemyData[name]
  local unit = { ObjectId = id, Name = name, MaxHealth = data.MaxHealth, Health = data.MaxHealth,
    EarlyExit = true, SkipDamageText = true, SkipDamagePresentation = true,
    IncomingDamageModifiers = stock.DeepCopyTable(stock.EnemyData.BaseVulnerableEnemy.IncomingDamageModifiers),
    OutgoingDamageModifiers = outgoing }
  stock.ActiveEnemies[id] = unit
  return unit
end
assert(stock.EnemyData.BaseVulnerableEnemy.IncomingDamageModifiers[1].NonPlayerMultiplier == 10)

-- The H2T authority with seat 2 bound to `guest` in this room (as
-- stock_guest_splash.lua). "stock" mode never installs the H2T hooks.
stock.SessionState.MapLoads = 1
local env = setmetatable({ rom = { game = stock, log = { warning = error }, data = {
  h2t_guest_capacity = true, h2t_guest_actor = function(seat)
    if seat == 2 then return { actor = guest, id = guest.ObjectId, load = 1 } end
  end,
} } }, { __index = _G })
local modules = {}
function env.import(path)
  if not modules[path] then modules[path] = assert(loadfile("src/" .. path, "t", env))() end
  return modules[path]
end
local Session = env.import("protocol/session.lua")
local session = Session.new("serve")
assert(Session.join(session, "Host") == 1) -- seat 1: the retail player unit's seat
local game = env.import("hack/game.lua").new(session)
assert(Session.join(session, "Guest2", 2))
game.guestInputs = { [2] = { seatId = 2, actor = guest, id = guest.ObjectId, hero = host, room = room, load = 1,
  slot = session.slots[2], session = session } }
assert(game:ActiveRoom(stock) == room and game:BoundGuestUnit(2) == guest, "fixture: guest not bound")
local retail = stock.CalculateDamageMultipliers
if mode ~= "stock" then
  game:Install()
  game:Install() -- idempotent (plugin reload)
  assert(stock.CalculateDamageMultipliers ~= retail)
end

-- Seat hero -> enemy: one staff swing (ProjectileStaffSwing1 Damage = 20).
local function swing(attacker, victim)
  local before = victim.Health
  stock.Damage(victim, { AttackerTable = attacker, AttackerId = attacker.ObjectId, SourceWeapon = "WeaponStaffSwing",
    SourceProjectile = "ProjectileStaffSwing1", DamageAmount = 20, ProjectileId = 1 })
  assert(stock.CurrentRun.Hero == host, "primary hero not restored")
  return before - victim.Health
end
local nextId = 80
local function brawler() nextId = nextId + 1; return enemy(nextId, "Brawler") end
local hostHit = swing(host, brawler())
local guestHit = swing(guest, brawler())

-- Enemy -> seat hero, multiplier only (the hero branch of Damage needs the
-- live HUD). Elite attribute: PlayerMultiplier 2.0 (EnemyData.lua:338);
-- LovesickHeart mine: OutgoingDamageModifiers FriendImmunity
-- { FriendMultiplier = 0 } (EnemyData_Lovesick.lua:176).
local function incoming(attacker, victim)
  local m = stock.CalculateDamageMultipliers(attacker, victim, nil, { AttackerTable = attacker,
    SourceWeapon = "BrawlerPunch", SourceProjectile = "BrawlerPunch", DamageAmount = 10 })
  assert(stock.CurrentRun.Hero == host, "primary hero not restored")
  return m
end
local elite = enemy(83, "Brawler", { { PlayerMultiplier = 2.0 } })
local crawler = enemy(84, "LovesickHeart", stock.DeepCopyTable(stock.EnemyData.LovesickHeart.OutgoingDamageModifiers))
local function hasFriend(list)
  for _, m in ipairs(list or {}) do if m.FriendMultiplier == 0 then return true end end
end
assert(hasFriend(crawler.OutgoingDamageModifiers), "retail LovesickHeart FriendMultiplier 0 expected")
local eliteHost, eliteGuest = incoming(elite, host), incoming(elite, guest)
local crawlerHost, crawlerGuest = incoming(crawler, host), incoming(crawler, guest)
-- An unbound hero-shaped table (e.g. a seat that left) is never scoped.
local stray = stock.CreateNewHero(nil, { WeaponName = stock.HeroData.DefaultWeapon })
stray.ObjectId = 1000003
stray.HeroTraitValuesCache.OnDamageEnemyFunction = {}
local strayElite = incoming(elite, stray)

print(("mode=%s swing Brawler host=%s guest=%s; elite x host=%s guest=%s unbound=%s; mine x host=%s guest=%s"):format(
  mode, hostHit, guestHit, eliteHost, eliteGuest, strayElite, crawlerHost, crawlerGuest))
assert(hostHit == 20 and eliteHost == 2 and crawlerHost == 1, "primary hero baseline changed")
assert(strayElite == 1, "unbound hero table must keep the retail result")
if mode == "stock" then
  assert(guestHit == 200 and eliteGuest == 1 and crawlerGuest == 0, "retail guest result changed")
  print("seat damage parity: stock reproduces the guest x10 (BaseVulnerability) and missing player rules")
  return
end
assert(guestHit == hostHit, "guest swing differs from the primary hero")
assert(eliteGuest == eliteHost and crawlerGuest == crawlerHost, "enemy damage to the guest differs")

-- Seat-owned trait modifiers. Retail keepsake shape (TraitData_Keepsake.lua:
-- 1416, DecayingBoostKeepsake): AddOutgoingDamageModifiers { UseTraitValue =
-- "CurrentKeepsakeDamageBonus" } on the unit, value read from the trait via
-- GetTotalHeroTraitValue (CurrentRun.Hero) when attacker == CurrentRun.Hero.
local function keepsake(unit, value)
  unit.Traits[#unit.Traits + 1] = { Name = "DecayingBoostKeepsake", CurrentKeepsakeDamageBonus = value }
  unit.OutgoingDamageModifiers = { { UseTraitValue = "CurrentKeepsakeDamageBonus" } }
end
local function clear(unit) unit.Traits, unit.OutgoingDamageModifiers = {}, nil end
keepsake(guest, 1.5)
local ownGuest, ownHost = swing(guest, brawler()), swing(host, brawler())
clear(guest); keepsake(host, 2.0)
local hostOnlyHost, hostOnlyGuest = swing(host, brawler()), swing(guest, brawler())
clear(host)
-- Retail incoming UseTraitValue (victim == CurrentRun.Hero): a damage-taken
-- modifier on the victim, value from the victim's own trait.
local function ward(unit, value)
  unit.Traits[#unit.Traits + 1] = { Name = "H2TTestWard", TestWardValue = value }
  unit.IncomingDamageModifiers[#unit.IncomingDamageModifiers + 1] = { Name = "H2TTestWard", UseTraitValue = "TestWardValue" }
end
ward(guest, 0.5)
local wardGuest, wardHost = incoming(elite, guest), incoming(elite, host)
print(("seat traits: guest keepsake 1.5 -> guest=%s host=%s; host keepsake 2.0 -> host=%s guest=%s; guest ward 0.5 vs elite -> guest=%s host=%s"):format(
  ownGuest, ownHost, hostOnlyHost, hostOnlyGuest, wardGuest, wardHost))
assert(ownGuest == 30 and ownHost == 20, "a guest's own damage trait must apply to that guest only")
assert(hostOnlyHost == 40 and hostOnlyGuest == 20, "the primary hero's damage trait must not apply to the guest")
assert(wardGuest == 1 and wardHost == 2, "a guest's damage-taken trait must apply to that guest only")

-- Scope bookkeeping: every enter restored, no error; an error inside the
-- retail function still restores the primary hero and is re-raised.
local line = game:SeatScopeLine()
assert(line:match("^seatScope enter=(%d+) restore=(%d+) error=0$"), line)
local enter, restore = line:match("enter=(%d+) restore=(%d+)")
assert(enter == restore and tonumber(enter) > 0, line)
local broken = { ObjectId = 85, Name = "Brawler", IncomingDamageModifiers = { { ValidWeaponMultiplier = 2, ValidWeaponsLookup = 7 } } }
local ok = pcall(stock.CalculateDamageMultipliers, guest, broken, nil, { AttackerTable = guest, SourceWeapon = "WeaponStaffSwing" })
assert(not ok and stock.CurrentRun.Hero == host, "error path must restore the primary hero")
assert(game:SeatScopeLine():match("error=1"), game:SeatScopeLine())
print(line)
print("seat damage parity: " .. mode .. " passed")
