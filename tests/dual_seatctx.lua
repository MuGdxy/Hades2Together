-- Seat context probe (tools/dual/seatctx.lua, docs/research/seat-context.md)
-- against the installed retail scheduler and damage rules: Main.lua's
-- thread / dispatch / resume / wait / notify / update and CombatLogic's
-- Damage / DamageHero / CheckInvulnerabilityFrameTrigger /
-- CalculateDamageMultipliers run unchanged; only engine leaves are fixtures.
--   arg[1] = installed Content/Scripts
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
for _, script in ipairs({ "UtilityLogic", "EventLogic", "WeaponSets", "WeaponLogic", "TraitLogic",
    "CombatLogic", "RunLogic", "HeroData", "EnemyData", "EnemyData_Brawler", "Main" }) do
  assert(loadfile(scripts .. "/" .. script .. ".lua", "t", stock))()
end
loading = false

-- Engine / presentation leaves.
stock.MetaUpgradeData = { EnemyDamageShrineUpgrade = { ChangeValue = 1 } }
stock.ConfigOptionCache = { DamageMultiplier = 1.0, DamageTakenMultiplier = 1.0 }
stock.SessionState = { MapLoads = 1, GlobalCooldowns = {}, GlobalCounts = {} }
stock.SessionMapState = { FirstHitRecord = {}, ExProjectileIds = {}, DashVolleys = {}, AmmoVolleys = {},
  PulseAmmoVolleys = {}, SummonFirstHitRecord = {}, ConsecutiveMoonBeamHits = {}, LobGunSpecialHits = {},
  DoubleStrikeProjectiles = {}, ElapsedTimeMultiplierIgnores = {}, PresentationQueue = {}, DestroyRequests = {} }
stock.MapState = { SpellSummons = {} }
stock.GameState = { DamageDealtByHeroRecord = {}, DamageDealtByEnemiesRecord = {},
  DamageDealtByCharmedEnemiesRecord = {}, WeaponsUnlocked = {}, WeaponsTouched = {} }
stock.ScreenState = { ActiveObjectives = {} }
stock.FrameState, stock.ActiveScreens = {}, {}
stock.WeaponData = { WeaponStaffSwing = { Name = "WeaponStaffSwing" } }
stock.ProjectileData = { ProjectileStaffSwing1 = { Name = "ProjectileStaffSwing1" },
  BrawlerPunch = { Name = "BrawlerPunch" } }
stock.EffectData = {}
stock.RandomChance = function() return false end -- crit / double damage off: deterministic
for _, name in ipairs({ "GenericDamagePresentation", "CreateHealthBar", "UpdateHealthBar", "SetAnimation",
    "BlockedDamageInvulnerablePresentation", "CheckOnDamagedPowers", "CalculateManaGain", "CancelFishing",
    "Kill", "Shake", "PlaySound", "CreateAnimation", "InvulnerabilityFramePresentationStart",
    "InvulnerabilityFramePresentationEnd", "PlayVoiceLines", "HeroDamagePresentation", "draw", "DebugPrint",
    "MarkObjectiveFailed", "DebugAssert", "UpdateTimers", "ValidateCheckpoint", "SpecialHitPresentation", "DamagePresentation", "PerfectClearObjectiveFailedPresentation", "CheckLastStand" }) do
  stock[name] = noop
end
stock.IsScreenOpen = function() return false end
stock.AddLinkedWeapons = function(list) return list end
stock.TraitElementData = rawget(stock, "TraitElementData") or {}
stock.TraitRarityData = rawget(stock, "TraitRarityData") or { RarityValues = {} }
stock.IsCharmed = function() return false end
local engineInvulnerable = {}
stock.SetInvulnerable = function(args) engineInvulnerable[args.Id] = true end
stock.SetVulnerable = function(args) engineInvulnerable[args.Id] = nil end
-- Retail RequestSave / UpdateHealthUI leaves: record which hero they saw.
local saw = {}
stock.RequestSave = function() saw.save = stock.CurrentRun.Hero end
stock.UpdateHealthUI = function() saw.hud = stock.CurrentRun.Hero end

local host = stock.CreateNewHero(nil, { WeaponName = stock.HeroData.DefaultWeapon })
local guest = stock.CreateNewHero(nil, { WeaponName = stock.HeroData.DefaultWeapon })
host.ObjectId, guest.ObjectId = 40000, 1000002
for _, hero in ipairs({ host, guest }) do
  hero.HeroTraitValuesCache.OnDamageEnemyFunction = {}
  hero.MaxHealth, hero.Health = 100, 100
end
local room = { Name = "F_Combat01", Encounter = {} }
stock.CurrentRun = { Hero = host, CurrentRoom = room, DamageDealtByHeroRecord = {},
  DamageDealtByEnemiesRecord = {}, DamageDealtByCharmedEnemiesRecord = {}, TotalDamageTaken = 0 }
stock.ActiveEnemies = {}
local nextId = 80
local function brawler()
  nextId = nextId + 1
  local data = stock.EnemyData.Brawler
  local unit = { ObjectId = nextId, Name = "Brawler", MaxHealth = data.MaxHealth, Health = data.MaxHealth,
    EarlyExit = true, SkipDamageText = true, SkipDamagePresentation = true,
    IncomingDamageModifiers = stock.DeepCopyTable(stock.EnemyData.BaseVulnerableEnemy.IncomingDamageModifiers) }
  stock.ActiveEnemies[nextId] = unit
  return unit
end

-- Branch bookkeeping (the live probe gets it from hits.lua's onBranch hook).
local Ctx = assert(loadfile("tools/dual/seatctx.lua"))()
local s = Ctx.new()
local events = {}
local branches = {}
for _, name in ipairs({ "DamageHero", "DamageEnemy" }) do
  local original = stock[name]
  stock[name] = function(victim, args, ...)
    branches[#branches + 1] = (victim == guest and "guest" or victim == host and "host" or "enemy") .. ":" .. name
    Ctx.onBranch(s, stock, name, victim, args)
    return original(victim, args, ...)
  end
end
local now = 0
-- The engine keeps the dispatch Main.lua defined (live: the global is never
-- called by name), so the fixture's "engine" calls that function.
local engineDispatch = stock.dispatch
Ctx.install(s, stock, function() return now end, function(line) events[#events + 1] = line end)
Ctx.install(s, stock, function() return now end, function(line) events[#events + 1] = line end) -- once only
local bound = { [2] = guest }
Ctx.refresh(s, stock, 1, bound)
-- Live, retail SetupHeroObject builds the primary hero's trait caches; the
-- probe's `prep` does the same for a guest hero, in its seat context.
stock.UpdateHeroTraitDictionary()
print(Ctx.command(s, stock, nil, "prep 2"))

local function eq(a, b, what) if a ~= b then error(("%s: expected %s, got %s"):format(what, tostring(b), tostring(a)), 2) end end
local function clearBranches() for i = #branches, 1, -1 do branches[i] = nil end end
-- The engine's OnHit handler, reduced to its Damage call (CombatLogic.lua:3424 -> Damage).
local function onHit(args) return select(2, assert(xpcall(stock.Damage, debug.traceback, args.Victim, args))) end
local function hit(victim, attacker, amount, weapon, projectile)
  engineDispatch(onHit, { Victim = victim, AttackerTable = attacker, AttackerId = attacker.ObjectId,
    DamageAmount = amount, SourceWeapon = weapon, SourceProjectile = projectile, ProjectileId = nextId })
  eq(stock.CurrentRun.Hero, host, "CurrentRun.Hero after a dispatch")
end
local function tick(dt)
  now = now + dt
  stock.update(now, now)
  eq(stock.CurrentRun.Hero, host, "CurrentRun.Hero after update")
  Ctx.refresh(s, stock, 1, bound)
end

-- 1. Off: the retail result the brief lists (guest = not "the hero").
s.on = false
local e = brawler()
hit(guest, e, 30, nil, "BrawlerPunch")
eq(branches[1], "guest:DamageEnemy", "off: a guest hit takes the non-hero branch")
eq(guest.InvulnerableFlags.Frame, nil, "off: no invulnerability frame for the guest")
local victim = brawler()
local before = victim.Health
hit(victim, guest, 20, "WeaponStaffSwing", "ProjectileStaffSwing1")
local offSwing = before - victim.Health
eq(offSwing, 200, "off: guest swing x10 (BaseVulnerability NonPlayerMultiplier)")
print(("off: guest hit branch=%s frame=%s; guest swing=%d"):format(branches[1], tostring(guest.InvulnerableFlags.Frame), offSwing))

-- 2. On: the same engine entries, nothing else changed.
s.on = true
clearBranches()
guest.Health = 100
hit(guest, e, 30, nil, "BrawlerPunch")
eq(branches[1], "guest:DamageHero", "on: a guest hit takes the hero branch")
eq(guest.Health, 70, "on: guest HP")
eq(guest.InvulnerableFlags.Frame, true, "on: the guest's own frame (SetPlayerInvulnerable in its thread)")
eq(engineInvulnerable[guest.ObjectId], true, "on: engine SetInvulnerable on the guest unit")
eq(host.InvulnerableFlags.Frame, nil, "on: the primary hero has no frame")
eq(engineInvulnerable[host.ObjectId], nil, "on: engine invulnerable not set on the primary")
Ctx.refresh(s, stock, 1, bound)
-- CheckInvulnerabilityFrameTrigger waits InvulnerableFrameDuration (1.3 s)
-- and continues in the guest's context: SetPlayerVulnerable clears the guest.
tick(1.0)
eq(guest.InvulnerableFlags.Frame, true, "on: frame still up at 1.0 s")
tick(0.5)
eq(guest.InvulnerableFlags.Frame, nil, "on: the guest's frame ends after the wait")
eq(engineInvulnerable[guest.ObjectId], nil, "on: engine SetVulnerable on the guest unit")
eq(host.InvulnerableFlags.Frame, nil, "on: the primary hero untouched")
-- The primary hero still gets its own frame.
clearBranches()
hit(host, e, 30, nil, "BrawlerPunch")
eq(branches[1], "host:DamageHero", "on: the primary hero branch unchanged")
eq(host.InvulnerableFlags.Frame, true, "on: primary frame")
eq(guest.InvulnerableFlags.Frame, nil, "on: guest not affected by the primary's hit")
tick(1.5)
eq(host.InvulnerableFlags.Frame, nil, "on: primary frame ends")
-- Damage multiplier without any H2T seat scope (none installed here).
victim = brawler(); before = victim.Health
hit(victim, guest, 20, "WeaponStaffSwing", "ProjectileStaffSwing1")
local onGuest = before - victim.Health
victim = brawler(); before = victim.Health
hit(victim, host, 20, "WeaponStaffSwing", "ProjectileStaffSwing1")
local onHost = before - victim.Health
eq(onGuest, 20, "on: guest swing x1")
eq(onHost, 20, "on: primary swing unchanged")
print(("on: guest frame on/off via its own thread; guest swing=%d host swing=%d"):format(onGuest, onHost))

-- 3. Coroutine safety: tasks of both seats interleave across waits, a guest
-- task notifies a primary waiter, nested dispatch inside a guest scope.
local seen = {}
local function record(tag) seen[#seen + 1] = tag .. "=" .. (stock.CurrentRun.Hero == guest and "guest" or "host") end
stock.dispatch(function()
  record("g0"); stock.wait(0.2); record("g1"); stock.wait(0.2); record("g2")
  stock.notify("H2TTestEvent"); record("g3")
  stock.dispatch(function() record("nestedHost") end, { Victim = host })
  stock.dispatch(function() record("nestedNone") end, { Victim = e })
  record("g4")
end, { AttackerTable = guest })
stock.thread(function() record("h0"); stock.wait(0.1); record("h1"); stock.waitUntil("H2TTestEvent"); record("h2") end)
eq(stock.CurrentRun.Hero, host, "after starting both tasks")
tick(0.15); tick(0.1); tick(0.25)
local order = table.concat(seen, " ")
print("interleave: " .. order)
eq(order, "g0=guest h0=host h1=host g1=guest g2=guest h2=host g3=guest nestedHost=host nestedNone=guest g4=guest",
  "every task continues in its own seat context")
-- A wait inside a synchronous call scope (live run 1: retail Damage yielded
-- inside the probe's Damage scope and left the guest in CurrentRun.Hero):
-- the task keeps the inner hero across the wait, nobody else sees it.
seen = {}
stock.thread(function()
  record("t0")
  Ctx.scoped(s, stock.CurrentRun, guest, function() record("in0"); stock.wait(0.1); record("in1") end)
  record("t1")
end)
eq(stock.CurrentRun.Hero, host, "a yield inside a scope does not leak")
tick(0.2)
eq(table.concat(seen, " "), "t0=host in0=guest in1=guest t1=host", "inner scope hero kept across the wait")
assert(Ctx.line(s):find("scopeAcrossYield=2", 1, true), Ctx.line(s)) -- opened before the wait, closed after it
-- A guest task that starts a thread: the child inherits the guest.
seen = {}
stock.dispatch(function() stock.thread(function() stock.wait(0.1); record("child") end) end, { OwnerTable = guest })
tick(0.2)
eq(seen[1], "child=guest", "thread() inherits the starting task's seat")

-- 4. Guards: save is the world's (primary), the HUD is the window's own seat.
saw = {}
stock.dispatch(function() stock.RequestSave(); stock.UpdateHealthUI() end, { Victim = guest })
eq(saw.save, host, "RequestSave runs as the primary hero")
eq(saw.hud, host, "UpdateHealthUI runs as the window's own hero")

-- 5. Error inside a guest scope: re-raised by retail resume, primary back.
local ok = pcall(stock.dispatch, function() error("boom") end, { Victim = guest })
eq(ok, false, "error re-raised")
eq(stock.CurrentRun.Hero, host, "primary restored after an error")
-- `catch on` (live probe): the same error under a guest context is logged.
s.catch = true
eq(pcall(stock.dispatch, function() error("boom2") end, { Victim = guest }), true, "catch: not raised")
eq(stock.CurrentRun.Hero, host, "catch: primary restored")
assert(events[#events]:match("^error	.*	2	.*boom2"), events[#events])
s.catch = false
-- A parked guest task whose seat left resumes as the primary hero.
seen = {}
stock.dispatch(function() stock.wait(0.1); record("orphan") end, { Victim = guest })
Ctx.refresh(s, stock, 1, {})
tick(0.2)
eq(seen[1], "orphan=host", "a task whose seat is gone continues as the primary")
Ctx.refresh(s, stock, 1, bound)
-- A leaked swap is detected and repaired at the next refresh.
stock.CurrentRun.Hero = guest
Ctx.refresh(s, stock, 1, bound)
eq(stock.CurrentRun.Hero, host, "leak repaired")

-- 6. Off again: wrappers pass through.
s.on = false
local nBefore = s.n.dispatch
stock.dispatch(function() record("off") end, { Victim = guest })
eq(s.n.dispatch, nBefore, "off: no bookkeeping")

-- Cost per dispatch, on vs off (informative).
local function bench(on)
  s.on = on
  local t0 = os.clock()
  for _ = 1, 20000 do stock.dispatch(noop, { Victim = guest }) end
  return (os.clock() - t0) / 20000 * 1e6
end
local offUs, onUs = bench(false), bench(true)
s.on = false
local line = Ctx.line(s)
print(line)
for _, key in ipairs({ "leak=1", "scopeError=2", "caught=1", "staleContext=1", "saveGuard=1", "viewGuard=1" }) do
  assert(line:find(key, 1, true), "expected " .. key .. " in " .. line)
end
assert(not line:find("foreignWrite", 1, true), "no CurrentRun.Hero assignment inside a scope")
print(("cost per dispatch: off %.2f us, on (switching) %.2f us"):format(offUs, onUs))
print("seat context: passed")
