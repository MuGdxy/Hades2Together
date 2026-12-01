-- Repro (src audit A, not a registered test): with the seat context on, a
-- guest seat hero that takes lethal damage reaches stock Kill while it IS
-- CurrentRun.Hero, so retail Kill (CombatLogic.lua:4096 `if victim ==
-- CurrentRun.Hero`) would run KillHero: the whole run ends although the
-- primary hero is alive. With the context off the guest takes the enemy
-- branch instead. Fixture: the lines 10-137 of tests/seat_context.lua
-- (retail Main/CombatLogic/TraitLogic/PowersLogic, real hack/game.lua);
-- only stock Kill is replaced by a recorder.
--   texlua tools/research/repro/guest_lethal_seatctx.lua "<Hades II>/Content/Scripts"
-- Run from the repository root.
local scripts = assert(arg[1], "pass the installed Content/Scripts directory")
local function noop() end
local loading = true
local function auto() return setmetatable({}, { __index = function(t, k) local v = auto(); rawset(t, k, v); return v end }) end
local stock = setmetatable({}, { __index = function(t, key)
  if key:match("^On%u") then return noop end -- engine trigger registration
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
for _, script in ipairs({ "UtilityLogic", "EventLogic", "WeaponSets", "WeaponLogic", "TraitLogic", "TraitData",
    "TraitData_Poseidon", "CombatLogic", "PowersLogic", "RunLogic", "HeroData", "EnemyData", "EnemyData_Brawler",
    "Main" }) do
  assert(loadfile(scripts .. "/" .. script .. ".lua", "t", stock))()
end
loading = false

-- Engine / presentation leaves.
stock.MetaUpgradeData = { EnemyDamageShrineUpgrade = { ChangeValue = 1 } }
stock.ConfigOptionCache = { DamageMultiplier = 1.0, DamageTakenMultiplier = 1.0 }
stock.SessionState = { MapLoads = 1, GlobalCooldowns = {}, GlobalCounts = {} }
stock.SessionMapState = { FirstHitRecord = {}, ExProjectileIds = {}, DashVolleys = {}, AmmoVolleys = {},
  PulseAmmoVolleys = {}, SummonFirstHitRecord = {}, ConsecutiveMoonBeamHits = {}, LobGunSpecialHits = {},
  DoubleStrikeProjectiles = {}, ElapsedTimeMultiplierIgnores = {}, PresentationQueue = {}, DestroyRequests = {},
  ChargeStageManaSpend = {} }
stock.MapState = { SpellSummons = {} }
stock.GameState = { DamageDealtByHeroRecord = {}, DamageDealtByEnemiesRecord = {},
  DamageDealtByCharmedEnemiesRecord = {}, WeaponsUnlocked = {}, WeaponsTouched = {}, RunHistory = {} }
stock.ScreenState = { ActiveObjectives = {} }
stock.FrameState, stock.ActiveScreens = {}, {}
stock.WeaponData = { WeaponStaffSwing = { Name = "WeaponStaffSwing" }, WeaponStaffBall = { Name = "WeaponStaffBall" } }
stock.ProjectileData = { ProjectileStaffSwing1 = { Name = "ProjectileStaffSwing1" },
  BrawlerPunch = { Name = "BrawlerPunch" }, ProjectileStaffBall = { Name = "ProjectileStaffBall" } }
stock.EffectData = {}
stock.WeaponSetLookups = { HeroSpellWeapons = {} }
stock.FieldLootData = {}
stock.RandomChance = function() return false end -- crit / double damage off: deterministic
for _, name in ipairs({ "GenericDamagePresentation", "CreateHealthBar", "UpdateHealthBar", "SetAnimation",
    "BlockedDamageInvulnerablePresentation", "CalculateManaGain", "CancelFishing",
    "Kill", "Shake", "PlaySound", "CreateAnimation", "InvulnerabilityFramePresentationStart",
    "InvulnerabilityFramePresentationEnd", "PlayVoiceLines", "HeroDamagePresentation", "draw", "DebugPrint",
    "MarkObjectiveFailed", "DebugAssert", "UpdateTimers", "ValidateCheckpoint", "SpecialHitPresentation",
    "DamagePresentation", "PerfectClearObjectiveFailedPresentation", "CheckLastStand" }) do
  stock[name] = noop
end
stock.IsScreenOpen = function() return false end
stock.IsShownInHUD = function() return true end -- HUD leaf of retail UpdateHeroTraitDictionary
stock.AddLinkedWeapons = function(list) return list end
stock.TraitElementData = rawget(stock, "TraitElementData") or {}
stock.TraitRarityData = rawget(stock, "TraitRarityData") or { RarityValues = {} }
stock.IsCharmed = function() return false end
local engineInvulnerable = {}
stock.SetInvulnerable = function(args) engineInvulnerable[args.Id] = true end
stock.SetVulnerable = function(args) engineInvulnerable[args.Id] = nil end
local shots = {}
stock.CreateProjectileFromUnit = function(args) shots[#shots + 1] = args end
-- Retail RequestSave / UpdateHealthUI leaves: record which hero they saw.
local saw = {}
stock.RequestSave = function() saw.save = stock.CurrentRun.Hero end
stock.UpdateHealthUI = function() saw.hud = stock.CurrentRun.Hero end

local host = stock.CreateNewHero(nil, { WeaponName = stock.HeroData.DefaultWeapon })
local guest = stock.CreateNewHero(nil, { WeaponName = stock.HeroData.DefaultWeapon })
host.ObjectId, guest.ObjectId = 40000, 1000002
for _, hero in ipairs({ host, guest }) do hero.MaxHealth, hero.Health = 100, 100 end
local room = { Name = "F_Combat01", Encounter = {} }
local run = { Hero = host, CurrentRoom = room, DamageDealtByHeroRecord = {},
  DamageDealtByEnemiesRecord = {}, DamageDealtByCharmedEnemiesRecord = {}, TotalDamageTaken = 0 }
stock.CurrentRun = run
stock.ActiveEnemies = {}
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

-- Which retail branch of Damage a hero hit took.
local branches = {}
for _, name in ipairs({ "DamageHero", "DamageEnemy" }) do
  local original = stock[name]
  stock[name] = function(victim, args, ...)
    branches[#branches + 1] = (victim == guest and "guest" or victim == host and "host" or "enemy") .. ":" .. name
    return original(victim, args, ...)
  end
end
-- Poseidon splash admissions (both the retail path and H2T's guest_splash
-- record the hit before they fire): a second admission is a doubled boon.
local admissions, recordHit = {}, stock.ProjectileRecordUnitHit
stock.ProjectileRecordUnitHit = function(id, key)
  if key == "CheckPoseidonSplash" then admissions[id] = (admissions[id] or 0) + 1 end
  return recordHit(id, key)
end

-- The H2T authority, seat 2 bound to `guest` in this room.
local config = { seatContext = "off" }
local env = setmetatable({ config = config, rom = { game = stock, log = { warning = error, info = noop }, data = {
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
local session = Session.new("serve+play")
assert(Session.join(session, "Host") == 1)
local game = env.import("hack/game.lua").new(session, 1)
assert(Session.join(session, "Guest2", 2))
game.guestInputs = { [2] = { seatId = 2, actor = guest, id = guest.ObjectId, hero = host, room = room, load = 1,
  slot = session.slots[2], session = session } }
assert(game:ActiveRoom(stock) == room and game:BoundGuestUnit(2) == guest, "fixture: guest not bound")
local retail = { resume = stock.resume, Damage = stock.Damage, RequestSave = stock.RequestSave,
  UpdateHealthUI = stock.UpdateHealthUI, CalculateDamageMultipliers = stock.CalculateDamageMultipliers,
  CheckOnDamagedPowers = stock.CheckOnDamagedPowers }

-- Replace the stock Kill leaf AFTER the fixture noop'd it, BEFORE game:Install
-- wraps it (primary_down hooks Kill and calls this as the original).
local kills = {}
stock.Kill = function(victim, args)
  kills[#kills + 1] = { victim = victim, heroAtKill = stock.CurrentRun.Hero, killed = args and args.Killed }
end
game:Install()
-- Retail trait caches for both heroes (as tests/seat_context.lua does).
stock.UpdateHeroTraitDictionary()
modules["hack/seat_context.lua"].scoped(modules["hack/seat_context.lua"].new(), run, guest, stock.UpdateHeroTraitDictionary)
local now = 0
local function tick(dt)
  now = now + dt
  stock.update(now, now)
  game:RefreshSeatContext()
end
local engineDispatch = stock.dispatch
local function onHit(args) return select(2, assert(xpcall(stock.Damage, debug.traceback, args.Victim, args))) end
local function lethal(victim, attacker)
  victim.Health, victim.MaxHealth = 10, 100
  engineDispatch(onHit, { Victim = victim, AttackerTable = attacker, AttackerId = attacker.ObjectId,
    DamageAmount = 50, SourceProjectile = "BrawlerPunch", ProjectileId = 7000 + #kills, ImpactAngle = 30 })
end
local function name(unit) return unit == guest and "guest" or unit == host and "primary" or tostring(unit) end
local function words(line) local w = {} for x in line:gmatch("%S+") do w[#w + 1] = x end return w end

-- off
lethal(guest, brawler())
local off = kills[#kills]
print(("off: Kill victim=%s CurrentRun.Hero at Kill=%s -> retail branch=%s"):format(
  off and name(off.victim) or "none", off and name(off.heroAtKill) or "none",
  off and (off.victim == off.heroAtKill and "KillHero (run ends)" or "enemy (unit destroyed)") or "none"))

-- on
guest.IsDead = nil
assert(game:SeatContextCommand(words("seatctx on")):match("^OK"))
tick(0.01)
lethal(guest, brawler())
local on = kills[#kills]
print(("on:  Kill victim=%s CurrentRun.Hero at Kill=%s -> retail branch=%s"):format(
  on and name(on.victim) or "none", on and name(on.heroAtKill) or "none",
  on and (on.victim == on.heroAtKill and "KillHero (run ends)" or "enemy (unit destroyed)") or "none"))
print("primary alive: Health=" .. tostring(host.Health))
