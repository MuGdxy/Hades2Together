-- Seat context product module (src/hack/seat_context.lua, D047 P1) against
-- the installed retail scheduler, damage and boon rules: Main.lua's thread /
-- dispatch / resume / wait / notify / update, CombatLogic's Damage /
-- DamageHero / DamageEnemy / CheckInvulnerabilityFrameTrigger /
-- CalculateDamageMultipliers, PowersLogic's CheckOnDamagedPowers and the
-- Poseidon boon data run unchanged; only engine leaves are fixtures. H2T is
-- the real hack/game.lua install (the seat context wiring and its console command).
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
stock.TraitData, stock.TraitSetData, stock.LootData = {}, {}, { TrialUpgrade = { PermanentTraits = {} } }
stock.ToLookup = function(list)
  local lookup = {}
  for _, value in ipairs(list) do lookup[value] = true end
  return lookup
end
stock._istool = function() return true end -- RoomLogic.lua's load-time UI setup
stock.GetConfigOptionValue = function() return false end
-- UpgradeLogic, ManaLogic, ShrineLogic, RoomLogic: the retail per-room hero
-- setup a guest seat runs in its context (P2).
for _, script in ipairs({ "UtilityLogic", "EventLogic", "WeaponSets", "WeaponLogic", "TraitLogic", "TraitData",
    "TraitData_Poseidon", "CombatLogic", "PowersLogic", "RunLogic", "HeroData", "EnemyData", "EnemyData_Brawler",
    "UpgradeLogic", "ManaLogic", "ShrineLogic", "RoomLogic", "RequirementsLogic", "Main" }) do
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
  ChargeStageManaSpend = {}, RequirementChecksThisFrame = 0 }
stock.MapState = { SpellSummons = {}, EquippedWeapons = {}, ChargedManaWeapons = {} }
stock.GameState = { DamageDealtByHeroRecord = {}, DamageDealtByEnemiesRecord = {}, CompletedRunsCache = 3,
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
    "DamagePresentation", "PerfectClearObjectiveFailedPresentation", "CheckLastStand",
    "SetWeaponProperty", "SetProjectileProperty", "SetEffectProperty", "SetThingProperty", "SetUnitProperty",
    "UpdateWeaponMana", "LoadVoiceBank", "LoadPackages", "EquipWeapon" }) do
  stock[name] = noop
end
stock.IsScreenOpen = function() return false end
stock.GetBaseDataValue = function() return 1 end
stock.GetWeaponDataValue = function() return 0 end
stock.GetUnitDataValue = noop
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
local session = Session.new("serve")
assert(Session.join(session, "Host") == 1)
local game = env.import("hack/game.lua").new(session)
assert(Session.join(session, "Guest2", 2))
game.guestInputs = { [2] = { seatId = 2, actor = guest, id = guest.ObjectId, hero = host, room = room, load = 1,
  slot = session.slots[2], session = session } }
assert(game:ActiveRoom(stock) == room and game:BoundGuestUnit(2) == guest, "fixture: guest not bound")
local retail = { resume = stock.resume, Damage = stock.Damage, RequestSave = stock.RequestSave,
  UpdateHealthUI = stock.UpdateHealthUI, CalculateDamageMultipliers = stock.CalculateDamageMultipliers,
  CheckOnDamagedPowers = stock.CheckOnDamagedPowers }
game:Install()
game:Install() -- idempotent (plugin reload)
-- What the off install leaves (primary_down wraps Damage, world hooks...).
local h2t = { resume = stock.resume, Damage = stock.Damage, RequestSave = stock.RequestSave,
  UpdateHealthUI = stock.UpdateHealthUI }
local Ctx = modules["hack/seat_context.lua"]
local s = game:SeatContext()

local function eq(a, b, what) if a ~= b then error(("%s: expected %s, got %s"):format(what, tostring(b), tostring(a)), 2) end end
local function console(line)
  local words = {}
  for w in line:gmatch("%S+") do words[#words + 1] = w end
  return game:SeatContextCommand(words)
end
local function clearBranches() for i = #branches, 1, -1 do branches[i] = nil end end
local now = 0
local function tick(dt)
  now = (stock._worldTime or 0) + dt
  stock.update(now, now)
  eq(stock.CurrentRun.Hero, host, "CurrentRun.Hero at rest after update")
  game:RefreshSeatContext()
end
-- The engine keeps the dispatch Main.lua defined (the global is never called by name).
local engineDispatch = stock.dispatch
-- The engine's OnHit handler reduced to its Damage call (CombatLogic.lua:3424).
local function onHit(args) return select(2, assert(xpcall(stock.Damage, debug.traceback, args.Victim, args))) end
local projectileId = 1000
local function hit(victim, attacker, amount, weapon, projectile)
  projectileId = projectileId + 1
  engineDispatch(onHit, { Victim = victim, AttackerTable = attacker, AttackerId = attacker.ObjectId,
    DamageAmount = amount, SourceWeapon = weapon, SourceProjectile = projectile, ProjectileId = projectileId,
    ImpactAngle = 30 })
  eq(stock.CurrentRun.Hero, host, "CurrentRun.Hero at rest after a dispatch")
  return projectileId
end
local function swing(attacker)
  local victim = brawler()
  local before = victim.Health
  hit(victim, attacker, 20, "WeaponStaffSwing", "ProjectileStaffSwing1")
  return before - victim.Health
end

-- Retail trait caches: SetupHeroObject builds them for the primary; a guest
-- seat hero gets the same retail UpdateHeroTraitDictionary in its context
-- (P2 makes this part of the seat binding).
stock.UpdateHeroTraitDictionary()
Ctx.scoped(Ctx.new(), run, guest, stock.UpdateHeroTraitDictionary)
eq(stock.CurrentRun.Hero, host, "fixture scope restored")

-- Poseidon (retail data): RunData prepares these lookups at boot.
local poseidon = "PoseidonWeaponBoon"
do
  local data = stock.TraitData[poseidon]
  data.Name = poseidon
  local action = data.OnEnemyDamagedAction
  action.ValidWeaponsLookup = stock.ToLookup(action.ValidWeapons)
  for _, key in ipairs({ "MultihitWeaponWhitelist", "MultihitProjectileWhitelist" }) do
    action.Args[key .. "Lookup"] = stock.ToLookup(action.Args[key])
  end
end
-- Held boon: the trait list and dictionary as retail AddTraitToHero leaves
-- them (the full UpdateHeroTraitDictionary needs the HUD scripts).
local function equip(unit, name)
  local trait = stock.GetProcessedTraitData({ Unit = unit, TraitName = name, StackNum = 1, Rarity = "Rare" })
  unit.Traits[#unit.Traits + 1] = trait
  unit.TraitDictionary[name] = { trait }
end
local function unequip(unit, name)
  for i = #unit.Traits, 1, -1 do if unit.Traits[i].Name == name then table.remove(unit.Traits, i) end end
  unit.TraitDictionary[name] = nil
end
local function splash(attacker)
  local before = #shots
  local victim = brawler()
  stock._worldTime = (stock._worldTime or 10) + 5 -- past the splash cooldown
  local id = hit(victim, attacker, 20, "WeaponStaffSwing", "ProjectileStaffSwing1")
  local fired = {}
  for i = before + 1, #shots do fired[#fired + 1] = shots[i] end
  return admissions[id] or 0, fired
end

------------------------------------------------------------------------------
-- 1. Off (the control group): nothing of the seat context is installed.
eq(s.mode, "off", "config default")
eq(s.installed, false, "off: no wrapper installed")
eq(stock.resume, retail.resume, "off: retail resume untouched")
eq(h2t.resume, retail.resume, "off: nothing in H2T wraps resume")
eq(h2t.RequestSave, retail.RequestSave, "off: retail RequestSave untouched")
eq(h2t.UpdateHealthUI, retail.UpdateHealthUI, "off: retail UpdateHealthUI untouched")
eq(stock.Damage, h2t.Damage, "off: Damage as h2t-development installs it")
eq(stock.CalculateDamageMultipliers, retail.CalculateDamageMultipliers, "off: retail CalculateDamageMultipliers untouched")
eq(stock.CheckOnDamagedPowers, retail.CheckOnDamagedPowers, "off: retail CheckOnDamagedPowers untouched")
local e = brawler()
hit(guest, e, 30, nil, "BrawlerPunch")
eq(branches[1], "guest:DamageEnemy", "off: a guest hit takes the non-hero branch")
eq(guest.InvulnerableFlags.Frame, nil, "off: no invulnerability frame for the guest")
local offGuestSwing, offHostSwing = swing(guest), swing(host)
eq(offGuestSwing, 200, "off: guest swing gets retail non-player x10 without seat context")
eq(offHostSwing, 20, "off: primary swing")
equip(guest, poseidon)
local hostAdmit = splash(host)
eq(hostAdmit, 0, "off: the primary holds no Poseidon: no splash")
print(("off: guest hit branch=%s frame=%s; swing guest=%d host=%d"):format(
  branches[1], tostring(guest.InvulnerableFlags.Frame), offGuestSwing, offHostSwing))

------------------------------------------------------------------------------
-- 2. On through the console (the control queue path).
local reply = console("seatctx on req=t1")
assert(reply:match("^OK seatctx on req=t1\n"), reply)
assert(reply:find("seatContext mode=on installed=true detect=getinfo representative=lowest-live repSeat=1", 1, true), reply)
-- One registry layer per global (hack/hooks.lua): Damage keeps its dispatcher;
-- the seat context is the outermost hook on it.
local Hooks = modules["hack/hooks.lua"]
assert(stock.resume ~= retail.resume and stock.Damage == h2t.Damage, "on: hooks installed in the registry")
eq(table.concat(Hooks.chain(game:Hooks(), "Damage"), ","), "seatContext,aggro,seatDown", "Damage chain order")
eq(Hooks.depth(game:Hooks(), stock, "Damage"), 1, "Damage: one layer")
eq(Hooks.depth(game:Hooks(), stock, "resume"), 1, "resume: one layer")
local installedResume = stock.resume

-- 2a. Regression (live p1 run 2, 2026-12-01 22:35:55): a guest hero table
-- without the retail per-hero setup. Forced to be "the hero", retail
-- CheckOnDamagedPowers fails exactly as the engine reported...
local savedCache = guest.HeroTraitValuesCache.AddSummonWeaponsToTraits
guest.HeroTraitValuesCache.AddSummonWeaponsToTraits = nil
local raw = Ctx.new()
local okRaw, errRaw = pcall(Ctx.scoped, raw, run, guest, function(...) return select(2, assert(xpcall(stock.CheckOnDamagedPowers, debug.traceback, ...))) end, brawler(), guest,
  { SourceWeapon = "WeaponStaffSwing", SourceProjectile = "ProjectileStaffSwing1", DamageAmount = 1, ProjectileId = 999, AttackerTable = guest, AttackerId = guest.ObjectId })
eq(okRaw, false, "unprepared guest as the hero: retail error")
-- (the game's Lua 5.2 says "bad argument #1 to 'ipairs'"; luatex's 5.3 indexes nil in the same loop)
assert(tostring(errRaw):find("PowersLogic.lua:136", 1, true), tostring(errRaw))
eq(stock.CurrentRun.Hero, host, "restored after the forced error")
-- ... while the product never switches to it as it is. When its retail
-- setup fails, the seat stays notReady: listed with the missing field, and
-- nothing errors.
-- A new room load (the guest's binding follows it).
local boundData = env.rom.data.h2t_guest_actor
local function setLoad(n)
  stock.SessionState.MapLoads = n
  game.guestInputs[2].load = n
  env.rom.data.h2t_guest_actor = function(seat) local b = boundData(seat); if b then b.load = n end; return b end
end
for _, key in ipairs({ "PhasingFlags", "ImmuneToForceFlags" }) do guest[key] = nil end
local retailUpdate = stock.UpdateHeroTraitDictionary
stock.UpdateHeroTraitDictionary = function() error("setup refused (test)") end
setLoad(2)
game:RefreshSeatContext()
local seatsRow = Ctx.lines(s)[3]
assert(seatsRow:find("seats=1:40000 ", 1, true) and seatsRow:find("notReady=2:HeroTraitValuesCache.AddSummonWeaponsToTraits", 1, true), seatsRow)
assert(Ctx.lines(s)[4]:find("seat2=load:2,setups:1,setup:error:", 1, true) and Ctx.lines(s)[4]:find("readyAfter:never", 1, true), Ctx.lines(s)[4])
local errorsBefore0 = s.n.error or 0
clearBranches()
guest.Health = 100
hit(guest, e, 30, nil, "BrawlerPunch")
eq(branches[1], "guest:DamageEnemy", "not ready: guest hit keeps the non-hero branch")
eq(s.n.error or 0, errorsBefore0, "not ready: no error")
-- The normal case: the next room load (MapLoads 3) runs the retail setup in
-- the guest's own context (per-room hero block + UpdateHeroTraitDictionary)
-- and the seat is ready at once.
stock.UpdateHeroTraitDictionary = retailUpdate
setLoad(3)
guest.Frozen = true -- a stale per-room value
game:RefreshSeatContext()
assert(Ctx.lines(s)[3]:find("seats=1:40000,2:1000002 notReady=none", 1, true), Ctx.lines(s)[3])
assert(Ctx.lines(s)[4]:find("seat2=load:3,setups:1,setup:ok,readyAfter:0.00s", 1, true), Ctx.lines(s)[4])
eq(type(guest.HeroTraitValuesCache.AddSummonWeaponsToTraits), "table", "retail UpdateHeroTraitDictionary rebuilt the cache")
eq(type(guest.PhasingFlags), "table", "per-room flags set")
eq(guest.Frozen, false, "per-room values reset as retail does")
eq(stock.CurrentRun.Hero, host, "setup scope restored")
eq(host.Frozen, nil, "the primary untouched by the guest's setup")
game:RefreshSeatContext()
assert(Ctx.lines(s)[4]:find("setups:1,", 1, true), "setup once per room load")
guest.Health = 100
guest.InvulnerableFlags = {}
clearBranches()
guest.Health = 100
hit(guest, e, 30, nil, "BrawlerPunch")
eq(branches[1], "guest:DamageHero", "on: a guest hit takes the hero branch")
eq(guest.Health, 70, "on: guest HP")
eq(guest.InvulnerableFlags.Frame, true, "on: the guest's own frame")
eq(engineInvulnerable[guest.ObjectId], true, "on: engine SetInvulnerable on the guest unit")
eq(host.InvulnerableFlags.Frame, nil, "on: the primary has no frame")
eq(engineInvulnerable[host.ObjectId], nil, "on: the primary unit not invulnerable")
-- CheckInvulnerabilityFrameTrigger waits 1.3 s and continues as the guest.
tick(1.0)
eq(guest.InvulnerableFlags.Frame, true, "on: frame still up at 1.0 s")
tick(0.5)
eq(guest.InvulnerableFlags.Frame, nil, "on: the guest's frame ends after the wait")
eq(engineInvulnerable[guest.ObjectId], nil, "on: engine SetVulnerable on the guest unit")
eq(host.InvulnerableFlags.Frame, nil, "on: the primary untouched")
clearBranches()
host.Health = 100
hit(host, e, 30, nil, "BrawlerPunch")
eq(branches[1], "host:DamageHero", "on: primary branch unchanged")
eq(host.Health, 70, "on: primary HP")
eq(host.InvulnerableFlags.Frame, true, "on: primary frame")
eq(guest.InvulnerableFlags.Frame, nil, "on: guest not affected by the primary's hit")
tick(1.5)
eq(host.InvulnerableFlags.Frame, nil, "on: primary frame ends")
-- Damage multiplier 1 for the guest using untouched retail CalculateDamageMultipliers.
local onGuestSwing, onHostSwing = swing(guest), swing(host)
eq(onGuestSwing, 20, "on: guest swing x1")
eq(onHostSwing, 20, "on: primary swing")
eq(stock.CalculateDamageMultipliers, retail.CalculateDamageMultipliers, "on: retail CalculateDamageMultipliers untouched")
-- On-hit boon: retail CheckOnDamagedPowers reads the guest's own traits.
local onAdmit, onShots = splash(guest)
eq(onAdmit, 1, "on: guest Poseidon splash admitted once (retail only)")
eq(#onShots, 1, "on: exactly one splash projectile")
eq(onShots[1].Id, guest.ObjectId, "on: splash fired from the guest")
eq(splash(host), 0, "on: the primary (no Poseidon) gets no splash")
-- Per-seat cooldown isolation (P6): both seats holding PoseidonWeaponBoon hit
-- at the exact same _worldTime; seat 1's PoseidonSplash cooldown does not block
-- seat 2, and vice versa.
equip(host, poseidon)
stock._worldTime = (stock._worldTime or 10) + 5
local tSame = stock._worldTime
local beforeSame = #shots
local id1 = hit(brawler(), host, 20, "WeaponStaffSwing", "ProjectileStaffSwing1")
local id2 = hit(brawler(), guest, 20, "WeaponStaffSwing", "ProjectileStaffSwing1")
eq(stock._worldTime, tSame, "same _worldTime for both seats")
eq(admissions[id1] or 0, 1, "on: seat 1 Poseidon splash fires at tSame")
eq(admissions[id2] or 0, 1, "on: seat 2 Poseidon splash fires at tSame (not blocked by seat 1 cooldown)")
eq(#shots - beforeSame, 2, "on: two splash projectiles at tSame")
-- Reverse order (seat 2 first, then seat 1) at a new timestamp:
stock._worldTime = tSame + 5
local beforeRev = #shots
local id2b = hit(brawler(), guest, 20, "WeaponStaffSwing", "ProjectileStaffSwing1")
local id1b = hit(brawler(), host, 20, "WeaponStaffSwing", "ProjectileStaffSwing1")
eq(admissions[id2b] or 0, 1, "on: seat 2 Poseidon splash fires first")
eq(admissions[id1b] or 0, 1, "on: seat 1 Poseidon splash fires at same time (not blocked by seat 2)")
eq(#shots - beforeRev, 2, "on: two splash projectiles in reverse order")
-- Cooldown helper family (CheckCooldown / CheckCooldownNoTrigger / TriggerCooldown /
-- ResetCooldown / CheckCountInWindow) isolated per seat, while world and enemy AI
-- tasks stay shared.
stock._worldTime = stock._worldTime + 10
local function inSeat(hero, fn)
  return Ctx.scoped(s, run, hero, fn)
end
eq(inSeat(host, function() return stock.CheckCooldown("P6TestCD", 5) end), true, "cd: seat 1 first trigger")
eq(inSeat(host, function() return stock.CheckCooldown("P6TestCD", 5) end), false, "cd: seat 1 blocked during cooldown")
eq(inSeat(guest, function() return stock.CheckCooldownNoTrigger("P6TestCD", 5) end), true, "cd: seat 2 not blocked by seat 1 (NoTrigger)")
eq(inSeat(guest, function() return stock.CheckCooldown("P6TestCD", 5) end), true, "cd: seat 2 first trigger unaffected by seat 1")
eq(inSeat(guest, function() return stock.CheckCooldown("P6TestCD", 5) end), false, "cd: seat 2 blocked during its own cooldown")
inSeat(host, function() stock.ResetCooldown("P6TestCD") end)
eq(inSeat(host, function() return stock.CheckCooldownNoTrigger("P6TestCD", 5) end), true, "cd: seat 1 reset clears seat 1")
eq(inSeat(guest, function() return stock.CheckCooldownNoTrigger("P6TestCD", 5) end), false, "cd: seat 1 reset does not clear seat 2")
inSeat(guest, function() stock.TriggerCooldown("P6TrigCD") end)
eq(inSeat(guest, function() return stock.CheckCooldownNoTrigger("P6TrigCD", 5) end), false, "cd: seat 2 TriggerCooldown blocks seat 2")
eq(inSeat(host, function() return stock.CheckCooldownNoTrigger("P6TrigCD", 5) end), true, "cd: seat 2 TriggerCooldown does not block seat 1")
eq(inSeat(host, function() return stock.CheckCountInWindow("P6WinCD", 5, 2) end), false, "win: seat 1 count 1")
eq(inSeat(host, function() return stock.CheckCountInWindow("P6WinCD", 5, 2) end), true, "win: seat 1 hits threshold 2")
eq(inSeat(guest, function() return stock.CheckCountInWindow("P6WinCD", 5, 2) end), false, "win: seat 2 count 1 unaffected by seat 1")
eq(inSeat(guest, function() return stock.CheckCountInWindow("P6WinCD", 5, 2) end), true, "win: seat 2 hits threshold 2")
-- World scope and enemy AI task stay on the shared (unprefixed) key.
eq(Ctx.worldScoped(s, run, host, function() return stock.CheckCooldown("P6WorldCD", 5) end), true, "cd: world scope first trigger")
eq(Ctx.worldScoped(s, run, guest, function() return stock.CheckCooldown("P6WorldCD", 5) end), false, "cd: world scope shared across seats")
local enemyCd1, enemyCd2
local enemyCo = coroutine.create(function()
  Ctx.setEnemyTask(s, coroutine.running(), true)
  Ctx.retask(s, stock, host)
  enemyCd1 = stock.CheckCooldown("P6EnemyCD", 5)
  Ctx.retask(s, stock, guest)
  enemyCd2 = stock.CheckCooldown("P6EnemyCD", 5)
end)
assert(coroutine.resume(enemyCo))
eq(enemyCd1, true, "cd: enemy AI first trigger")
eq(enemyCd2, false, "cd: enemy AI cooldown stays shared across target seats")
assert((s.n.cooldownSeat or 0) > 0, "cd: cooldownSeat counter incremented")
-- The primary's boon is the primary's only.
unequip(guest, poseidon)
eq(splash(guest), 0, "on: the primary's Poseidon does not fire on a guest hit")
local hostOwn, hostShots = splash(host)
eq(hostOwn, 1, "on: the primary's own Poseidon fires once")
eq(hostShots[1].Id, host.ObjectId, "on: primary splash from the primary")
unequip(host, poseidon)
print(("on: guest hit branch=DamageHero frame own on/off; swing guest=%d host=%d; guest splash admissions=%d shots=%d from %d; cooldownSeat=%d"):format(
  onGuestSwing, onHostSwing, onAdmit, #onShots, onShots[1].Id, s.n.cooldownSeat or 0))

------------------------------------------------------------------------------
-- 3. Tasks: both seats interleave across waits, notify, nested dispatch.
local seen = {}
local function record(tag)
  local hero = stock.CurrentRun.Hero
  seen[#seen + 1] = tag .. "=" .. (hero == guest and "guest" or hero == host and "host" or "?")
end
engineDispatch(function()
  record("g0"); stock.wait(0.2); record("g1"); stock.wait(0.2); record("g2")
  stock.notify("H2TTestEvent"); record("g3")
  engineDispatch(function() record("nestedHost") end, { Victim = host })
  engineDispatch(function() record("nestedNone") end, { Victim = e })
  stock.thread(function() record("child0"); stock.wait(0.05); record("child1") end)
  record("g4")
end, { AttackerTable = guest })
stock.thread(function() record("h0"); stock.wait(0.1); record("h1"); stock.waitUntil("H2TTestEvent"); record("h2") end)
eq(stock.CurrentRun.Hero, host, "after starting both tasks")
tick(0.15); tick(0.1); tick(0.25); tick(0.1)
local order = table.concat(seen, " ")
print("interleave: " .. order)
eq(order, "g0=guest h0=host h1=host g1=guest g2=guest h2=host g3=guest nestedHost=host nestedNone=guest child0=guest g4=guest child1=guest",
  "every task continues in its own seat context")
-- A wait inside a synchronous scope: kept for that task, invisible to others.
seen = {}
stock.thread(function()
  record("t0")
  Ctx.scoped(s, stock.CurrentRun, guest, function() record("in0"); stock.wait(0.1); record("in1") end)
  record("t1")
end)
stock.thread(function() stock.wait(0.05); record("other") end)
eq(stock.CurrentRun.Hero, host, "a yield inside a scope does not leak")
game:RefreshSeatContext()
tick(0.07); tick(0.1)
eq(table.concat(seen, " "), "t0=host in0=guest other=host in1=guest t1=host", "inner scope hero kept across the wait")
-- The Damage scope from the top level (as `dual hurt`): retail DamageHero
-- starts the frame thread inside the scope; it continues as the guest.
guest.Health = 100
stock.Damage(guest, { AttackerTable = e, AttackerId = e.ObjectId, DamageAmount = 30 })
eq(guest.Health, 70, "top-level Damage scope: guest HP")
eq(guest.InvulnerableFlags.Frame, true, "top-level Damage scope: guest frame")
eq(stock.CurrentRun.Hero, host, "top-level Damage scope restored")
tick(1.5)
eq(guest.InvulnerableFlags.Frame, nil, "top-level Damage scope: frame thread ended as the guest")

-- H2T's own seat lookups inside a guest task: the binding still resolves.
local inside
engineDispatch(function() inside = { hero = stock.CurrentRun.Hero, bound = game:BoundGuestUnit(2),
  stock = game:StockHero(), seat1 = game:SeatHero(1), seat2 = game:SeatHero(2), rep = game:Representative() } end,
  { Victim = guest })
eq(inside.hero, guest, "guest task context")
eq(inside.bound, guest, "BoundGuestUnit inside a guest task")
eq(inside.stock, host, "StockHero inside a guest task")
eq(inside.seat1, host, "SeatHero(1) inside a guest task")
eq(inside.seat2, guest, "SeatHero(2) inside a guest task")
eq(inside.rep, host, "Representative inside a guest task")

------------------------------------------------------------------------------
-- 4. Errors: restored and re-raised; `caught` counts guest-context errors.
local errorsBefore, caughtBefore = s.n.error or 0, s.n.caught or 0
local ok, err = pcall(engineDispatch, function() error("boom") end, { Victim = guest })
eq(ok, false, "error re-raised")
assert(tostring(err):find("boom", 1, true), tostring(err))
eq(stock.CurrentRun.Hero, host, "primary restored after an error in a guest task")
ok = pcall(stock.Damage, guest, { AttackerTable = e, DamageAmount = "x" })
eq(ok, false, "error inside a Damage scope re-raised")
eq(stock.CurrentRun.Hero, host, "primary restored after an error in a Damage scope")
eq(s.mainScopes, 0, "scope depth restored after an error")
ok = pcall(engineDispatch, function() error("boom-host") end, { Victim = host })
eq(ok, false, "primary task error re-raised")
eq((s.n.error or 0) - errorsBefore >= 3, true, "errors counted")
eq((s.n.caught or 0) - caughtBefore, 2, "guest-context errors counted as caught")
eq(s.n.leak, nil, "no leak after errors")

------------------------------------------------------------------------------
-- 5. Stale context and leak repair.
seen = {}
engineDispatch(function() stock.wait(0.1); record("orphan") end, { Victim = guest })
game.guestInputs[2].actor = nil -- seat 2 unbound (room change)
game:RefreshSeatContext()
tick(0.2)
eq(seen[1], "orphan=host", "a task whose seat left continues as the representative seat")
eq(s.n.staleContext, 1, "staleContext counted")
game.guestInputs[2].actor = guest
game:RefreshSeatContext()
stock.CurrentRun.Hero = guest -- a leaked swap (what research run 1 hit)
game:RefreshSeatContext()
eq(stock.CurrentRun.Hero, host, "leak repaired at refresh")
eq(s.n.leak, 1, "leak counted")

-- 5a. The night end's task (hack/down.lua endNight, D061-3): a retail task
-- started inside a scope of the seat runs as that seat across its waits (the
-- death presentation), with no scope held open across a yield; if the seat
-- leaves meanwhile (the load into the hub) it continues as the representative
-- (staleContext), never as a restored foreign table (live down run 3:
-- foreignWrite from a scope held across the hub load).
local foreign0 = s.n.foreignWrite or 0
seen = {}
Ctx.scoped(s, stock.CurrentRun, guest, stock.thread, function()
  record("end0"); stock.wait(0.1); record("end1"); stock.wait(0.1); record("end2")
end)
eq(stock.CurrentRun.Hero, host, "rest value after starting the night-end task")
tick(0.05); tick(0.1)
game.guestInputs[2].actor = nil -- the seat's unit leaves with the room
game:RefreshSeatContext()
tick(0.1); tick(0.1)
eq(table.concat(seen, " "), "end0=guest end1=guest end2=host", "the night-end task runs as its seat, then as the representative")
eq(s.n.foreignWrite or 0, foreign0, "no foreign write")
game.guestInputs[2].actor = guest
game:RefreshSeatContext()

------------------------------------------------------------------------------
-- 6. Representative seat (D049): tasks with no subject at the top level.
seen = {}
host.Health = 0 -- seat 1 down: the lowest live seat is 2
game:RefreshSeatContext()
eq(s.repSeat, 2, "lowest-live skips a seat with no health")
eq(stock.CurrentRun.Hero, guest, "P3: the value at rest is the representative's hero")
eq(game:StockHero(), host, "P3: the stock hero is still seat 1's")
stock.thread(function() record("noSubject") end)
engineDispatch(function() record("noSubjectTrigger") end, { Victim = e })
stock.thread(function() stock.wait(0.05); record("later") end)
host.Health = 100
game:RefreshSeatContext()
eq(s.repSeat, 1, "seat 1 back")
tick(0.1)
eq(table.concat(seen, " "), "noSubject=guest noSubjectTrigger=guest later=guest", "no-subject tasks take the representative")
assert(console("seatctx representative 2"):match("^OK seatctx representative 2"), "numeric representative")
eq(s.repSeat, 2, "representative 2")
seen = {}
stock.thread(function() record("rep2") end)
assert(console("seatctx representative 5"):match("^OK"), "representative 5")
eq(s.repSeat, 1, "an unbound representative falls back to lowest-live")
assert(console("seatctx representative lowest-live"):match("^OK"))
eq(seen[1], "rep2=guest", "numeric representative applies")
eq(stock.CurrentRun.Hero, host, "rest value = the representative (seat 1 again)")
-- A disconnected seat is not live: seat 1 offline makes seat 2 the representative.
Session.release(session, 1)
game:RefreshSeatContext()
eq(s.repSeat, 2, "an offline seat is not the representative")
eq(stock.CurrentRun.Hero, guest, "rest value follows the representative")
Session.join(session, "Host")
game:RefreshSeatContext()
eq(s.repSeat, 1, "seat 1 back online")

------------------------------------------------------------------------------
-- 7. D guard: the HUD refresh runs as the window's seat; the dedicated
-- server sits nobody, so as the representative (seat 1 here). The C guards,
-- the save guard and UpdateTimers: tests/seat_guards.lua.
saw = {}
engineDispatch(function() stock.UpdateHealthUI() end, { Victim = guest })
eq(saw.hud, host, "UpdateHealthUI runs as the representative on a dedicated server")

------------------------------------------------------------------------------
-- 8. The detector without debug.getinfo: the call shape gives the same tasks.
eq(s.detect, "getinfo", "detector")
eq(s.n.detectMismatch, nil, "getinfo and call shape agreed on every task start")
-- Without debug.getinfo the module picks the call shape.
local saved = debug.getinfo
debug.getinfo = nil
local bare = Ctx.new("on")
assert(Ctx.install(bare, setmetatable({}, { __index = stock, __newindex = function() end })))
debug.getinfo = saved
eq(bare.detect, "shape", "no debug.getinfo: shape detector chosen")
eq(bare.detectWhy, "no debug.getinfo", "detector reason")
-- Live the engine loads Main.lua as a string chunk named "Main" (p1 run 3:
-- short_src `[string "Main"]`); that is still Main.lua's dispatch.
local function detectorFor(chunkName)
  local probe = Ctx.new("on")
  local fake = setmetatable({ dispatch = assert(load("return function() end", chunkName))() },
    { __index = stock, __newindex = function(t, k, v) rawset(t, k, v) end })
  assert(Ctx.install(probe, fake))
  return probe.detect, probe.detectWhy
end
eq(detectorFor("Main"), "getinfo", "string chunk \"Main\" is Main.lua")
eq(detectorFor("@C:/game/Content/Scripts/Main.lua"), "getinfo", "file chunk Main.lua")
eq(detectorFor("OtherMod"), "shape", "a dispatch from elsewhere falls back to the call shape")
s.detect = "shape"
seen = {}
engineDispatch(function() record("sg"); stock.wait(0.1); record("sg1") end, { AttackerTable = guest })
stock.thread(function() record("sh") end)
tick(0.15)
eq(table.concat(seen, " "), "sg=guest sh=host sg1=guest", "shape detector")
s.detect = "getinfo"

------------------------------------------------------------------------------
-- 8b. SetupHeroForEnding (LeavePostPresentationEvents) runs after room.Leaving
-- has retired guest units betweenRooms (bound={}), so it must still clear
-- boons and restore HP on every persistent run hero in s.heroes.byKey.
do
  local endRun = stock.CurrentRun
  local slot2 = { name = "Guest2" }
  local gHero = { ObjectId = 1000001, Health = 12, MaxHealth = 30, Traits = { { Name = "ZeusWeaponBoon" } },
    TraitDictionary = { ZeusWeaponBoon = { { Name = "ZeusWeaponBoon" } } } }
  local prevHeroes = s.heroes
  local prevSetup = stock.SetupHeroForEnding
  local prevDict = stock.UpdateHeroTraitDictionary
  stock.SetupHeroForEnding = function()
    local h = stock.CurrentRun.Hero
    h.PreDeathTraits = h.Traits
    h.Traits = {}
    h.OnFireWeapons = {}
    h.SpeechParams.Chipmunk = nil
    h.Health = h.MaxHealth
  end
  stock.UpdateHeroTraitDictionary = function()
    local h = stock.CurrentRun.Hero
    h.TraitDictionary = {}
    for _, t in ipairs(h.Traits or {}) do h.TraitDictionary[t.Name] = { t } end
  end
  assert(Ctx.install(s, stock, s.registry))
  endRun.Hero.SpeechParams = {}
  endRun.Hero.Traits = { { Name = "ApolloWeaponBoon" } }
  endRun.Hero.Health, endRun.Hero.MaxHealth = 10, 30
  s.heroes = { run = endRun, byKey = { [slot2] = gHero }, fresh = {} }
  -- Simulate room.Leaving: guest unit retired betweenRooms (bound empty).
  Ctx.refresh(s, stock, 1, {}, { [1] = true, [2] = true })
  stock.SetupHeroForEnding()
  eq(#endRun.Hero.Traits, 0, "SetupHeroForEnding clears stock hero traits")
  eq(endRun.Hero.Health, 30, "SetupHeroForEnding restores stock hero HP")
  eq(#gHero.Traits, 0, "SetupHeroForEnding clears betweenRooms guest hero traits")
  eq(gHero.TraitDictionary.ZeusWeaponBoon, nil, "SetupHeroForEnding updates guest TraitDictionary")
  eq(gHero.Health, 30, "SetupHeroForEnding restores betweenRooms guest hero HP")
  assert(type(gHero.PreDeathTraits) == "table" and gHero.PreDeathTraits[1].Name == "ZeusWeaponBoon",
    "SetupHeroForEnding keeps guest PreDeathTraits")
  -- Restore previous state for section 9.
  s.heroes = prevHeroes
  Ctx.refresh(s, stock, 1, { [2] = guest }, { [1] = true, [2] = true })
  stock.SetupHeroForEnding = prevSetup
  stock.UpdateHeroTraitDictionary = prevDict
  assert(Ctx.install(s, stock, s.registry))
end

------------------------------------------------------------------------------
-- 9. Off again: the wrappers pass through, nothing is counted.
local counters = Ctx.line(s)
local taskStarts = s.n.taskStart
assert(console("seatctx off"):match("^OK seatctx off"))
clearBranches()
hit(guest, e, 5, nil, "BrawlerPunch")
eq(branches[1], "guest:DamageEnemy", "off again: retail non-hero branch")
eq(s.n.taskStart, taskStarts, "off again: no bookkeeping")
eq(swing(guest), 200, "off again: retail non-player multiplier")
local reply2 = console("seatctx status req=x")
assert(reply2:match("^OK seatctx status req=x\n  seatContext mode=off installed=true"), reply2)

-- Invariant counters of the whole run: leak 1 (the injected one), staleContext 2 (5, 5a),
-- errors as provoked (2 guest tasks + the refused guest setup = caught 3), nothing else.
local line = table.concat(Ctx.lines(s), " ")
print(line)
for _, key in ipairs({ "leak=1", "foreignWrite=0", "staleContext=2", "openAtRefresh=0", "detectMismatch=0", "caught=3", "seatSetupError=1" }) do
  assert(line:find(key, 1, true), "expected " .. key .. " in " .. line)
end
for _, row in ipairs(Ctx.lines(s)) do print(row) end

------------------------------------------------------------------------------
-- 10. Cost per task start and per continuation (informative): retail only,
-- installed but off, on without a switch, on with a switch.
local function bench(label, setup)
  setup()
  local t0 = os.clock()
  for _ = 1, 20000 do engineDispatch(noop, { Victim = guest }) end
  local start = (os.clock() - t0) / 20000 * 1e6
  local t1 = os.clock()
  for _ = 1, 20000 do engineDispatch(noop, { Victim = e }) end
  local same = (os.clock() - t1) / 20000 * 1e6
  print(("cost %-14s dispatch with switch %.2f us, without %.2f us"):format(label, start, same))
  return start, same
end
bench("retail", function() stock.resume = retail.resume end)
stock.resume = installedResume
bench("installed-off", function() s.mode = "off" end)
bench("on", function() s.mode = "on" end)
s.mode = "off"
assert(counters)
print("seat context: passed")
