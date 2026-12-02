-- Per-seat world fields (D047 P4, src/hack/seat_fields.lua,
-- docs/seat-context.md §11) against the installed retail scripts: the
-- scheduler (Main.lua), Damage / DamageHero / CheckInvulnerabilityFrameTrigger
-- (CombatLogic.lua, its file-level recentHeroDamage), SurfaceHealthPenalty
-- (MetaUpgrades.lua), MapStateInit / SessionMapStateInit (RoomLogic.lua) run
-- unchanged; only engine leaves are fixtures. H2T is the real hack/game.lua
-- install with the seat context on.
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
stock._istool = function() return true end
stock.GetConfigOptionValue = function() return false end
-- Engine RNG leaves of RandomLogic.lua (a deterministic LCG per rng id, as tests/seat_hero.lua).
local engineRng = {}
stock.GetTime = function() return 1 end
stock.randomseed = function(seed, id) engineRng[id] = math.abs(math.floor(tonumber(seed) or 1)) % 2147483647 + 1; return id end
stock.random = function(id)
  engineRng[id] = ((engineRng[id] or 1) * 48271) % 2147483647
  return (engineRng[id] - 1) / 2147483646
end
stock.randomint = function(a, b, id) return a + math.floor(stock.random(id) * (b - a + 1)) end
for _, script in ipairs({ "UtilityLogic", "RandomLogic", "UpgradeChoiceLogic", "EventLogic", "WeaponSets", "WeaponLogic", "TraitLogic", "TraitData",
    "CombatLogic", "PowersLogic", "RunLogic", "HeroData", "EnemyData", "EnemyData_Brawler", "UpgradeLogic",
    "ManaLogic", "ShrineLogic", "RoomLogic", "RequirementsLogic", "MetaUpgrades", "Main" }) do
  assert(loadfile(scripts .. "/" .. script .. ".lua", "t", stock))()
end
loading = false

stock.MetaUpgradeData = { EnemyDamageShrineUpgrade = { ChangeValue = 1 } }
stock.ConfigOptionCache = { DamageMultiplier = 1.0, DamageTakenMultiplier = 1.0 }
stock.SessionState = { MapLoads = 1, GlobalCooldowns = {}, GlobalCounts = {},
  PropertyChangeList = { WeaponChanges = {}, ProjectileChanges = {}, EffectChanges = {} } }
stock.GameState = { DamageDealtByHeroRecord = {}, DamageDealtByEnemiesRecord = {}, CompletedRunsCache = 3,
  DamageDealtByCharmedEnemiesRecord = {}, WeaponsUnlocked = {}, WeaponsTouched = {}, RunHistory = {} }
stock.ScreenState = { ActiveObjectives = {} }
stock.FrameState, stock.ActiveScreens = {}, {}
stock.WeaponData = { WeaponStaffSwing = { Name = "WeaponStaffSwing" } }
stock.ProjectileData = { BrawlerPunch = { Name = "BrawlerPunch" } }
stock.EffectData = {}
stock.WeaponSetLookups = { HeroSpellWeapons = {} }
stock.FieldLootData = {}
stock.RandomChance = function() return false end
for _, name in ipairs({ "GenericDamagePresentation", "CreateHealthBar", "UpdateHealthBar", "SetAnimation",
    "BlockedDamageInvulnerablePresentation", "CalculateManaGain", "CancelFishing", "Kill", "Shake", "PlaySound",
    "CreateAnimation", "InvulnerabilityFramePresentationStart", "InvulnerabilityFramePresentationEnd",
    "PlayVoiceLines", "HeroDamagePresentation", "draw", "DebugPrint", "MarkObjectiveFailed", "DebugAssert",
    "UpdateTimers", "ValidateCheckpoint", "SpecialHitPresentation", "DamagePresentation",
    "PerfectClearObjectiveFailedPresentation", "CheckLastStand", "SetWeaponProperty", "SetProjectileProperty",
    "SetEffectProperty", "SetThingProperty", "SetUnitProperty", "UpdateWeaponMana", "LoadVoiceBank", "LoadPackages",
    "EquipWeapon", "BiomeDamagePresentation", "StopSound", "RequestSave", "UpdateHealthUI" }) do
  stock[name] = noop
end
stock.IsScreenOpen = function() return false end
stock.GetBaseDataValue = function() return 1 end
stock.GetWeaponDataValue = function() return 0 end
stock.GetUnitDataValue = noop
stock.GetResourceAmount = function() return 0 end -- MapStateInit's money UI
stock.GetIds = function() return {} end
stock.GetIdsByType = function() return {} end
stock.IsShownInHUD = function() return true end
stock.AddLinkedWeapons = function(list) return list end
stock.TraitElementData = rawget(stock, "TraitElementData") or {}
stock.TraitRarityData = rawget(stock, "TraitRarityData") or { RarityValues = {} }
stock.IsCharmed = function() return false end
stock.SetInvulnerable, stock.SetVulnerable = noop, noop

-- A room: retail MapStateInit / SessionMapStateInit build the world tables.
stock.MapStateInit()
stock.SessionMapStateInit()
local host = stock.CreateNewHero(nil, { WeaponName = stock.HeroData.DefaultWeapon })
local guest = stock.CreateNewHero(nil, { WeaponName = stock.HeroData.DefaultWeapon })
host.ObjectId, guest.ObjectId = 40000, 1000002
for _, hero in ipairs({ host, guest }) do hero.MaxHealth, hero.Health = 30, 30 end
local room = { Name = "F_Combat01", Encounter = {}, ChallengeEncounter = {}, BloodDropCount = 0, BloodDropBonus = 0 }
local previous = { Name = "F_Opening01", BloodDropCount = 0, BloodDropBonus = 0 }
local run = { Hero = host, CurrentRoom = room, RoomHistory = { previous }, DamageDealtByHeroRecord = {}, DamageDealtByEnemiesRecord = {},
  DamageDealtByCharmedEnemiesRecord = {}, TotalDamageTaken = 0, SpellCharge = 0, BlockTimerFlags = {} }
stock.CurrentRun = run
stock.ActiveEnemies = {}
local e = { ObjectId = 81, Name = "Brawler", MaxHealth = 100, Health = 100 }
stock.ActiveEnemies[81] = e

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
assert(Session.join(session, "P1") == 1)
local game = env.import("hack/game.lua").new(session)
assert(Session.join(session, "P2", 2))
game.guestInputs = { [2] = { seatId = 2, actor = guest, id = guest.ObjectId, hero = host, room = room, load = 1,
  slot = session.slots[2], session = session } }
game:Install()
local Ctx = modules["hack/seat_context.lua"]
local Fields = modules["hack/seat_fields.lua"]
local Hooks = modules["hack/hooks.lua"]
local s = game:SeatContext()

local passed = 0
local function eq(a, b, what) if a ~= b then error(("%s: expected %s, got %s"):format(what, tostring(b), tostring(a)), 2) end end
local function check(name, fn) fn(); passed = passed + 1; print("ok   " .. name) end
local function console(line)
  local words = {}
  for w in line:gmatch("%S+") do words[#words + 1] = w end
  return game:SeatContextCommand(words)
end
local function tick(dt)
  local now = (stock._worldTime or 0) + dt
  stock.update(now, now)
  eq(stock.CurrentRun.Hero, host, "CurrentRun.Hero at rest after update")
  game:RefreshSeatContext()
end
local engineDispatch = stock.dispatch
local function onHit(args) return select(2, assert(xpcall(stock.Damage, debug.traceback, args.Victim, args))) end
local function hit(victim, amount)
  engineDispatch(onHit, { Victim = victim, AttackerTable = e, AttackerId = e.ObjectId, DamageAmount = amount,
    SourceProjectile = "BrawlerPunch", ImpactAngle = 30 })
end
-- The retail function holding recentHeroDamage, under the hook chain.
local function recent()
  local fn = Hooks.original(game:Hooks(), stock, "CheckInvulnerabilityFrameTrigger")
  for i = 1, 60 do
    local name, value = debug.getupvalue(fn, i)
    if name == "recentHeroDamage" then return value, fn, i end
    if not name then break end
  end
  error("recentHeroDamage not found")
end
-- A seat's values through the console readback.
local function fieldsRow(seat, ...)
  local reply = console(("seatctx fields %d %s"):format(seat, table.concat({ ... }, " ")))
  assert(reply:match("^OK seatctx fields"), reply)
  return assert(reply:match("seat" .. seat .. " ([^\n]*)"), reply)
end
stock.UpdateHeroTraitDictionary()
Ctx.scoped(Ctx.new(), run, guest, stock.UpdateHeroTraitDictionary)
local reply = console("seatctx on")
assert(reply:match("^OK seatctx on"), reply)
eq(stock.CurrentRun.Hero, host, "rest: seat 1 (lowest live)")

check("the list: every field is unique and its retail write site names it", function()
  local seen = {}
  for _, spec in ipairs(Fields.LIST) do
    local key = spec[1] .. "." .. spec[2]
    assert(not seen[key], "duplicate " .. key)
    seen[key] = true
    local file, line = spec[4]:match("^([%w_]+%.lua):(%d+)$")
    local n, text = 0, nil
    for l in io.lines(scripts .. "/" .. file) do
      n = n + 1
      if n == tonumber(line) then text = l; break end
    end
    assert(text and text:find(spec[2], 1, true), key .. ": " .. spec[4] .. " does not name it: " .. tostring(text))
    if spec[3] == Fields.TABLE then assert(text:find("{%s*}"), key .. ": init {} but " .. text) end
    if type(spec[3]) == "table" and spec[3].heroTrait then
      assert(text:find("GetTotalHeroTraitValue", 1, true) and text:find(spec[3].heroTrait, 1, true),
        key .. ": init from the hero's " .. spec[3].heroTrait .. " but " .. text)
    end
    if type(spec[3]) == "number" then
      assert(text:find("=%s*" .. spec[3] .. "%s*$") or text:find("or " .. spec[3]), key .. ": init " .. spec[3] .. " but " .. text)
    end
  end
  eq(Hooks.depth(game:Hooks(), stock, "CheckInvulnerabilityFrameTrigger"), 1, "the local's retail function: one hook layer")
  eq(table.concat(Hooks.chain(game:Hooks(), "CheckInvulnerabilityFrameTrigger"), ","), "seatContext", "its chain")
  local line = Ctx.lines(s)[#Ctx.lines(s)]
  assert(line:find("seatFields fields=" .. #Fields.LIST, 1, true) and line:find("locals=ok", 1, true), line)
end)

-- Every field, table-driven: seat 1 writes A, seat 2 starts at retail's
-- value and writes B, each seat then reads its own.
local function containerOf(spec)
  return assert(Fields.containers(stock)[spec[1]], "fixture has no " .. spec[1])
end
local function get(spec)
  if spec[1] == "local" then return (recent()) end
  return containerOf(spec)[spec[2]]
end
local function put(spec, value)
  if spec[1] == "local" then local _, fn, i = recent(); debug.setupvalue(fn, i, value); return end
  containerOf(spec)[spec[2]] = value
end
-- Same value, or two tables with the same keys and the same values (deep).
local function same(a, b)
  if type(a) ~= "table" or type(b) ~= "table" then return a == b end
  for k, v in pairs(a) do if not same(v, b[k]) then return false end end
  for k in pairs(b) do if a[k] == nil then return false end end
  return true
end
local function startValue(spec)
  if spec[3] == Fields.TABLE then return {} end
  if type(spec[3]) == "table" and spec[3].heroTrait then
    local run, value = stock.CurrentRun, nil
    local previous = run.Hero
    run.Hero = guest
    value = stock.GetTotalHeroTraitValue(spec[3].heroTrait)
    run.Hero = previous
    return value
  end
  if type(spec[3]) == "function" then return spec[3]() end
  return spec[3]
end
local function inScope(hero, f) return Ctx.scoped(s, stock.CurrentRun, hero, f) end

check("each field: seat 1 and seat 2 do not disturb each other", function()
  local A, B = {}, {}
  -- Seat 2's own retail room setup (P2) already set some of its values
  -- (UpdateHeroTraitDictionary: TorchPrimaryCacheDirty): start it at retail's.
  inScope(guest, function() for _, spec in ipairs(Fields.LIST) do put(spec, startValue(spec)) end end)
  for i, spec in ipairs(Fields.LIST) do
    A[i], B[i] = { seat = 1, i = i }, { seat = 2, i = i }
    put(spec, A[i])
  end
  inScope(guest, function()
    for i, spec in ipairs(Fields.LIST) do
      assert(same(get(spec), startValue(spec)), spec[2] .. ": seat 2 starts at retail's value, got " .. Fields.show(get(spec)))
      put(spec, B[i])
    end
  end)
  for i, spec in ipairs(Fields.LIST) do eq(get(spec), A[i], spec[2] .. ": seat 1's value back") end
  inScope(guest, function()
    for i, spec in ipairs(Fields.LIST) do eq(get(spec), B[i], spec[2] .. ": seat 2's value kept") end
    -- nested: seat 1 inside seat 2's scope
    inScope(host, function()
      for i, spec in ipairs(Fields.LIST) do eq(get(spec), A[i], spec[2] .. ": seat 1 nested") end
    end)
    for i, spec in ipairs(Fields.LIST) do eq(get(spec), B[i], spec[2] .. ": seat 2 after the nested scope") end
  end)
  -- Back to retail's values for the rest of the test.
  for _, spec in ipairs(Fields.LIST) do put(spec, startValue(spec)) end
  inScope(guest, function() for _, spec in ipairs(Fields.LIST) do put(spec, startValue(spec)) end end)
end)

check("a task keeps its seat's values across a wait; another seat's task in between sees its own", function()
  local seen = {}
  engineDispatch(function()
    stock.SessionMapState.SprintActive = "guest"
    stock.wait(0.2)
    seen[#seen + 1] = "guest:" .. tostring(stock.SessionMapState.SprintActive)
  end, { Victim = guest })
  eq(stock.SessionMapState.SprintActive, nil, "rest (seat 1): the guest's sprint is not seat 1's")
  engineDispatch(function()
    stock.SessionMapState.SprintActive = "host"
    stock.wait(0.1)
    seen[#seen + 1] = "host:" .. tostring(stock.SessionMapState.SprintActive)
  end, { Victim = host })
  tick(0.15); tick(0.1)
  eq(table.concat(seen, " "), "host:host guest:guest", "each task reads its own seat's value after the wait")
  eq(stock.SessionMapState.SprintActive, "host", "rest: seat 1's")
  eq(fieldsRow(2, "SprintActive"), "SprintActive=guest", "console readback of seat 2")
  eq(fieldsRow(1, "SprintActive"), "SprintActive=host", "console readback of seat 1")
  stock.SessionMapState.SprintActive = nil
  inScope(guest, function() stock.SessionMapState.SprintActive = nil end)
end)

check("retail invulnerability frames: two seats hit in the same frame each sum only their own damage", function()
  local threshold = math.max(30 * host.InvulnerableFrameThreshold, host.InvulnerableFrameMinDamage or 0)
  eq(threshold, 15, "retail threshold for 30 max HP (HeroData.lua:42-43)")
  -- Seat 1 10, seat 2 10 in one frame: 10 + 10 would cross 15 if shared.
  hit(host, 10); hit(guest, 10)
  eq(host.InvulnerableFlags.Frame, nil, "seat 1: 10 < 15, no frame")
  eq(guest.InvulnerableFlags.Frame, nil, "seat 2: its own 10 < 15, no frame (shared: 20 >= 15)")
  eq(("%d/%d"):format(host.Health, guest.Health), "20/20", "both took their 10")
  eq(fieldsRow(1, "recentHeroDamage") .. " " .. fieldsRow(2, "recentHeroDamage"),
    "recentHeroDamage=10 recentHeroDamage=10", "each seat's sum")
  -- Seat 1 again within the window: its own sum crosses the threshold.
  hit(host, 10)
  eq(host.InvulnerableFlags.Frame, true, "seat 1: 10 + 10 >= 15, frame")
  eq(guest.InvulnerableFlags.Frame, nil, "seat 2 still without a frame")
  eq(fieldsRow(1, "recentHeroDamage") .. " " .. fieldsRow(2, "recentHeroDamage"),
    "recentHeroDamage=0 recentHeroDamage=10", "seat 1's sum reset by its frame, seat 2's kept")
  -- After the cumulative window (0.6 s) seat 2's sum falls back to 0 in its own task.
  tick(0.7)
  eq(fieldsRow(2, "recentHeroDamage"), "recentHeroDamage=0", "seat 2's window ended in its own context")
  tick(1.0)
  eq(host.InvulnerableFlags.Frame, nil, "seat 1's frame ended")
  local line = Ctx.lines(s)[#Ctx.lines(s)]
  assert(tonumber(line:match("entry=(%d+)")) >= 3, line)
  host.Health, guest.Health = 30, 30
end)

check("control: without the per-seat swap the shared sum gives seat 2 a frame (the bug P4 removes)", function()
  local switch = Fields.switch
  Fields.switch = function(F, g, run, to) F.owner, F.set, F.run = to, to, run end
  hit(host, 10); hit(guest, 10)
  eq(guest.InvulnerableFlags.Frame, true, "shared: seat 2's 10 crossed 15 with seat 1's 10")
  tick(2.0)
  Fields.switch = switch
  host.Health, guest.Health = 30, 30
  local _, fn, i = recent()
  debug.setupvalue(fn, i, 0)
  game:RefreshSeatContext()
end)

check("a new room: every seat starts the new MapState / SessionMapState / CurrentRoom at retail's values; run fields carry", function()
  stock.MapState.WeaponCharge.WeaponStaffSwing = 2
  stock.CurrentRun.SurfacePenaltyCumulativeDamage = 3
  inScope(guest, function()
    stock.MapState.WeaponCharge.WeaponStaffSwing = 1
    stock.MapState.SprintShields = 4
    stock.CurrentRun.CurrentRoom.BloodDropCount = 5
    stock.CurrentRun.SurfacePenaltyCumulativeDamage = 7
  end)
  -- Room load: retail rebuilds the world tables (RoomLogic.lua:139/185) and a new room.
  stock.MapStateInit(); stock.SessionMapStateInit()
  stock.CurrentRun.CurrentRoom = { Name = "F_Combat02", Encounter = {}, BloodDropCount = 0, BloodDropBonus = 0 }
  stock.SessionState.MapLoads = 2
  -- seat 2's unit binds in the new room (its binding follows the load)
  game.guestInputs[2].load, game.guestInputs[2].room = 2, stock.CurrentRun.CurrentRoom
  env.rom.data.h2t_guest_actor = function(seat)
    if seat == 2 then return { actor = guest, id = guest.ObjectId, load = 2 } end
  end
  game:RefreshSeatContext()
  assert(Ctx.lines(s)[3]:find("seats=1:40000,2:1000002 ", 1, true), Ctx.lines(s)[3])
  eq(next(stock.MapState.WeaponCharge), nil, "seat 1: retail's new WeaponCharge")
  eq(stock.CurrentRun.SurfacePenaltyCumulativeDamage, 3, "seat 1: run field kept")
  inScope(guest, function()
    eq(next(stock.MapState.WeaponCharge), nil, "seat 2: the new room's WeaponCharge, not its old one")
    eq(stock.MapState.SprintShields, 0, "seat 2: MapStateInit's SprintShields")
    eq(stock.CurrentRun.CurrentRoom.BloodDropCount, 0, "seat 2: the new room's BloodDropCount")
    eq(stock.CurrentRun.SurfacePenaltyCumulativeDamage, 7, "seat 2: its run field kept across the room")
  end)
  local line = Ctx.lines(s)[#Ctx.lines(s)]
  assert(tonumber(line:match("reset=(%d+)")) >= 1, line)
  stock.CurrentRun.SurfacePenaltyCumulativeDamage = nil
  inScope(guest, function() stock.CurrentRun.SurfacePenaltyCumulativeDamage = nil end)
end)

check("a CurrentRun.Hero H2T did not set is adopted (new hero table from retail)", function()
  local before = tonumber(Ctx.lines(s)[#Ctx.lines(s)]:match("adopt=(%d+)"))
  local other = stock.CreateNewHero(nil, { WeaponName = stock.HeroData.DefaultWeapon })
  other.ObjectId, other.MaxHealth, other.Health = 40001, 30, 30
  stock.CurrentRun.Hero = other        -- as a hub load or a checkpoint restore does
  stock.MapState.LobCharge = "other's"
  game:RefreshSeatContext()            -- stock hero re-identified, the world adopted as its
  inScope(guest, function() eq(stock.MapState.LobCharge, nil, "seat 2 does not see the new stock hero's value") end)
  eq(stock.MapState.LobCharge, "other's", "the new stock hero keeps its value")
  assert(tonumber(Ctx.lines(s)[#Ctx.lines(s)]:match("adopt=(%d+)")) > before, "adopt counted")
  stock.MapState.LobCharge = nil
  stock.CurrentRun.Hero = host
  game:RefreshSeatContext()
  eq(stock.CurrentRun.Hero, host, "back")
end)

check("off: no swap; switching off gives the world back to the stock hero", function()
  inScope(guest, function() stock.SessionMapState.SpellInProgress = "guest" end)
  stock.SessionMapState.SpellInProgress = "host"
  local swaps = tonumber(Ctx.lines(s)[#Ctx.lines(s)]:match("swaps=(%d+)"))
  inScope(guest, function() eq(stock.SessionMapState.SpellInProgress, "guest", "on: seat 2's") end)
  eq(console("seatctx off"):match("^OK seatctx off") ~= nil, true, "off")
  eq(stock.SessionMapState.SpellInProgress, "host", "off: the stock hero's value in the world")
  local mid = tonumber(Ctx.lines(s)[#Ctx.lines(s)]:match("swaps=(%d+)"))
  inScope(guest, function() eq(stock.SessionMapState.SpellInProgress, "host", "off: shared as retail") end)
  hit(guest, 1)
  eq(tonumber(Ctx.lines(s)[#Ctx.lines(s)]:match("swaps=(%d+)")), mid, "off: no swap")
  assert(mid >= swaps + 2)
  assert(console("seatctx on"):match("^OK seatctx on"))
  inScope(guest, function() eq(stock.SessionMapState.SpellInProgress, "guest", "on again: seat 2's kept value") end)
  stock.SessionMapState.SpellInProgress = nil
  inScope(guest, function() stock.SessionMapState.SpellInProgress = nil end)
  guest.Health = 30
end)

-- Retail mana regen (ManaLogic.lua:203/305): a spend kills "ManaRegenInterval"
-- and starts ManaRegen, which returns when a thread named "ManaRegenStartup"
-- already waits (SetThreadWait) or "ManaRegenInterval" runs (HasThread).
local function manaRun(label)
  for _, name in ipairs({ "UpdateManaMeterUI", "ManaRegenPresentation", "ChargeSpell", "UpdateWeaponMana" }) do
    if rawget(stock, name) == nil or name ~= "UpdateWeaponMana" then stock[name] = noop end
  end
  stock.MapState.ManaChargeIndicatorIds = stock.MapState.ManaChargeIndicatorIds or {}
  for _, hero in ipairs({ host, guest }) do
    hero.MaxMana, hero.Mana, hero.ManaRegenSources, hero.ManaDrain = 100, 100, { Test = { Value = 10 } }, {}
  end
  inScope(host, function() stock.ManaDelta(-50) end)
  inScope(guest, function() stock.ManaDelta(-50) end)
  for _ = 1, 41 do tick(0.05) end -- 2.05 s: 1.0 s startup (HeroData.lua:28), then +1 every 0.1 s
  local gained = { host.Mana - 50, guest.Mana - 50 }
  print(("  %s: mana regen over 2.05 s seat 1 +%d, seat 2 +%d"):format(label, gained[1], gained[2]))
  for _, hero in ipairs({ host, guest }) do hero.ManaRegenSources, hero.Mana = {}, 100 end
  tick(0.2)
  return gained
end

check("retail mana regen: each seat's named regen threads are its own (§9.8), both seats regenerate", function()
  local before = tonumber(Ctx.lines(s)[#Ctx.lines(s)]:match("seatTags=(%d+)"))
  local gained = manaRun("per-seat tags")
  -- (a 0.1 s wait resumes on the first 0.05 s tick after it: about 6 in 1.05 s)
  assert(gained[1] >= 4 and gained[1] <= 11, "seat 1 regenerated " .. gained[1])
  assert(gained[2] >= 4 and gained[2] <= 11, "seat 2 regenerated " .. gained[2])
  assert(math.abs(gained[1] - gained[2]) <= 1, "both seats at the same rate")
  assert(tonumber(Ctx.lines(s)[#Ctx.lines(s)]:match("seatTags=(%d+)")) > before, "seat tags counted")
  eq(Hooks.depth(game:Hooks(), stock, "wait"), 1, "wait: one hook layer")
  -- Control: without per-seat tags the second seat's ManaRegen finds the
  -- first seat's "ManaRegenStartup" thread and returns.
  local isSeatTag = Fields.isSeatTag
  Fields.isSeatTag = function() return false end
  local shared = manaRun("shared tags (control)")
  Fields.isSeatTag = isSeatTag
  eq(shared[2], 0, "shared tags: seat 2 does not regenerate")
end)

check("per-seat tags: trait-named tags and the time-multiplier ignore table", function()
  eq(Fields.isSeatTag(host, "ManaRegenInterval"), true, "listed tag")
  eq(Fields.isSeatTag(host, "RoomThread"), false, "world tag")
  host.TraitDictionary.TestTimedTrait = { {} }
  eq(Fields.isSeatTag(host, "TestTimedTraitHUD"), true, "<Trait>HUD of a held trait")
  eq(Fields.isSeatTag(guest, "TestTimedTraitHUD"), false, "not held by seat 2")
  host.TraitDictionary.TestTimedTrait = nil
  stock.SessionMapState.ElapsedTimeMultiplierIgnores = { SupayAttackAutofire = true }
  game:RefreshSeatContext()
  eq(stock.SessionMapState.ElapsedTimeMultiplierIgnores["SupayAttackAutofire@seat2"], true, "suffix reads the base entry")
  eq(stock.SessionMapState.ElapsedTimeMultiplierIgnores["Other@seat2"], nil, "absent stays absent")
end)

check("took damage per seat (lead item 1A): retail DamageHero marks only the hit seat's encounter flag", function()
  local room = stock.CurrentRun.CurrentRoom
  room.ChallengeEncounter = room.ChallengeEncounter or {}
  room.Encounter.InProgress, room.ChallengeEncounter.InProgress = true, true
  hit(guest, 5)
  eq(fieldsRow(2, "Encounter.PlayerTookDamage"), "Encounter.PlayerTookDamage=true", "seat 2 took damage")
  eq(fieldsRow(1, "Encounter.PlayerTookDamage"), "Encounter.PlayerTookDamage=nil", "seat 1 did not")
  eq(fieldsRow(2, "ChallengeEncounter.PlayerTookDamage"), "ChallengeEncounter.PlayerTookDamage=true", "challenge flag too")
  eq(room.Encounter.PlayerTookDamage, nil, "rest (seat 1): the world shows seat 1's")
  room.Encounter.InProgress, room.ChallengeEncounter.InProgress = nil, nil
  inScope(guest, function() room.Encounter.PlayerTookDamage, room.ChallengeEncounter.PlayerTookDamage = nil, nil end)
  guest.Health = 30
  tick(2.0)
end)

check("the room left behind: retail CarryOverBloodDropBonus in each seat reads its own previous-room value", function()
  stock.UpdateBloodDropSpeed = noop
  stock.ConsumableData = { BloodDrop = { SpeedBonus = 0.01 } }
  local current = stock.CurrentRun.CurrentRoom
  current.BloodDropCount = 3
  inScope(guest, function() stock.CurrentRun.CurrentRoom.BloodDropCount = 7 end)
  -- Room change: the current room goes to the history, a new room starts at 0 (RunLogic.lua:585).
  table.insert(stock.CurrentRun.RoomHistory, current)
  stock.CurrentRun.CurrentRoom = { Name = "F_Combat03", Encounter = {}, BloodDropCount = 0, BloodDropBonus = 0 }
  local args = { Multiplier = 1, Cap = 20 } -- TraitData_Duo.lua:1428
  inScope(guest, function() stock.CarryOverBloodDropBonus(guest, args) end)
  inScope(host, function() stock.CarryOverBloodDropBonus(host, args) end)
  eq(stock.CurrentRun.CurrentRoom.BloodDropCount, 3, "seat 1 carried its own 3")
  inScope(guest, function() eq(stock.CurrentRun.CurrentRoom.BloodDropCount, 7, "seat 2 carried its own 7") end)
  inScope(guest, function() eq(stock.GetPreviousRoom(stock.CurrentRun).BloodDropCount, 0, "retail cleared seat 2's previous value") end)
  eq(current.BloodDropCount, 0, "and seat 1's")
  stock.CurrentRun.CurrentRoom = current
  table.remove(stock.CurrentRun.RoomHistory)
  current.BloodDropCount = 0
  inScope(guest, function() stock.CurrentRun.CurrentRoom.BloodDropCount = 0 end)
end)

check("LeaveRoom carry: every other seat's timed-buff start times go into its own value of the next room", function()
  inScope(guest, function() stock.SessionMapState.TimedBuffStartTimes = { 11.5 } end)
  stock.SessionMapState.TimedBuffStartTimes = {}
  local nextRoom = { Name = "F_Combat04", Encounter = {}, BloodDropCount = 0, BloodDropBonus = 0 }
  local retailRanAs
  Ctx.onLeaveRoom(s, stock, function() retailRanAs = stock.CurrentRun.Hero end, stock.CurrentRun, { Room = nextRoom })
  eq(retailRanAs, host, "retail LeaveRoom as the representative")
  assert(table.concat(Hooks.chain(game:Hooks(), "LeaveRoom"), ","):find("seatContext", 1, true), "LeaveRoom hooked")
  local current = stock.CurrentRun.CurrentRoom
  stock.CurrentRun.CurrentRoom = nextRoom
  eq(nextRoom.TimedBuffStartTimes, nil, "seat 1 had none")
  inScope(guest, function() eq(stock.CurrentRun.CurrentRoom.TimedBuffStartTimes[1], 11.5, "seat 2's carried") end)
  stock.CurrentRun.CurrentRoom = current
  inScope(guest, function() stock.SessionMapState.TimedBuffStartTimes = {} end)
end)

check("retail StartEncounterEffects once, its per-hero segments for every other seat in that seat's context", function()
  local saw = {}
  stock.H2TTestEncounterStart = function(hero) saw[#saw + 1] = (hero == guest and "guest" or "host") .. ":" ..
    (stock.CurrentRun.Hero == guest and "guest" or "host") end
  local trait = { Name = "H2TTestTrait", OnEncounterStartFunction = { Name = "H2TTestEncounterStart" } }
  table.insert(guest.Traits, trait)
  host.HitShields, guest.HitShields = 4, 4
  stock.SessionMapState.SpellUsed = true
  inScope(guest, function() stock.SessionMapState.SpellUsed = true end)
  local encounter = { Name = "TestEncounter", EncounterType = "Default" }
  stock.StartEncounterEffects(encounter)
  tick(0.05)
  eq(host.HitShields .. "/" .. guest.HitShields, "0/0", "both seats' hit shields reset")
  eq(stock.SessionMapState.SpellUsed, nil, "seat 1's spell-used reset")
  inScope(guest, function() eq(stock.SessionMapState.SpellUsed, nil, "seat 2's spell-used reset") end)
  eq(table.concat(saw, " "), "guest:guest", "seat 2's trait ran once, for seat 2, in its context")
  assert(Ctx.lines(s)[2]:find("encounterStartSeat=1", 1, true), Ctx.lines(s)[2])
  table.remove(guest.Traits)
end)

check("retail EndEncounterEffects once, its per-hero segments for every other seat (phase 3)", function()
  for _, name in ipairs({ "LaserHoldClear", "ClearEffect", "CheckCodexUnlock", "AdvanceKeepsake", "EncounterEndPresentation",
      "EndSpellTransform", "RecreateLifePips", "ExpireProjectiles", "TraitUIUpdateText", "CheckChamberTraits",
      "TraitUIRemove", "TraitUIAdd", "TraitUIActivateTrait", "RemoveHealthBufferSource", "UpdateHealthUI", "UpdateManaMeterUI" }) do
    if rawget(stock, name) == nil then stock[name] = noop end
  end
  stock.CodexData = rawget(stock, "CodexData") or {}
  stock.CalcNumCodexEntriesUnlocked = stock.CalcNumCodexEntriesUnlocked or function() return 0 end
  local lifeCalls = {}
  stock.SetLifeProperty = function(args) lifeCalls[#lifeCalls + 1] = args.DestinationId end
  local room = stock.CurrentRun.CurrentRoom
  for _, hero in ipairs({ host, guest }) do
    table.insert(hero.Traits, { Name = "H2TEncounterUseTrait", RemainingUses = 1, UsesAsEncounters = true })
  end
  inScope(guest, function() stock.SessionMapState.SpellDodge = true; stock.MapState.ExCastCount = 3 end)
  stock.SessionMapState.SpellDodge, stock.MapState.ExCastCount = nil, 5
  stock.EndEncounterEffects(stock.CurrentRun, room, room.Encounter)
  tick(0.05)
  local function holds(hero)
    for _, trait in ipairs(hero.Traits) do if trait.Name == "H2TEncounterUseTrait" then return true end end
    return false
  end
  eq(holds(host), false, "seat 1's last encounter use spent (retail)")
  eq(holds(guest), false, "seat 2's last encounter use spent (per seat)")
  eq(table.concat(lifeCalls, ","), tostring(guest.ObjectId), "only seat 2 had a hex dodge buff to take back")
  eq(stock.MapState.ExCastCount, 0, "seat 1's ex-cast count reset")
  inScope(guest, function() eq(stock.MapState.ExCastCount, 0, "seat 2's ex-cast count reset") end)
  inScope(guest, function() stock.SessionMapState.SpellDodge = nil end)
  assert(Ctx.lines(s)[2]:find("encounterEndSeat=1", 1, true), Ctx.lines(s)[2])
end)

check("rerolls and talent points per seat: a new seat starts at its own hero's trait total, spends its own", function()
  local total = stock.GetTotalHeroTraitValue
  stock.GetTotalHeroTraitValue = function(name, ...)
    if name == "RerollCount" then return stock.CurrentRun.Hero == guest and 3 or 1 end
    if name == "TalentPointCount" then return stock.CurrentRun.Hero == guest and 2 or 0 end
    return total(name, ...)
  end
  -- A new run (RunLogic.lua:489-490 for the hero StartNewRun runs as, seat 1).
  local oldRun = stock.CurrentRun
  local run = {}
  for k, v in pairs(oldRun) do run[k] = v end
  run.NumRerolls, run.NumTalentPoints = stock.GetTotalHeroTraitValue("RerollCount"), stock.GetTotalHeroTraitValue("TalentPointCount")
  stock.CurrentRun = run
  game:RefreshSeatContext()
  eq(fieldsRow(2, "NumRerolls") .. " " .. fieldsRow(2, "NumTalentPoints"), "NumRerolls=3 NumTalentPoints=2",
    "seat 2 starts at its own hero's totals")
  eq(fieldsRow(1, "NumRerolls"), "NumRerolls=1", "seat 1 at its own")
  stock.AddRerolls = stock.AddRerolls or function(_, args) stock.CurrentRun.NumRerolls = stock.CurrentRun.NumRerolls + args.Amount end
  inScope(guest, function() stock.CurrentRun.NumRerolls = stock.CurrentRun.NumRerolls - 1 end) -- a spend (InteractLogic.lua:1366)
  inScope(host, function() stock.AddRerolls(nil, { Amount = 2 }) end)                          -- a gain (ResourceLogic.lua:1075)
  eq(fieldsRow(1, "NumRerolls") .. " " .. fieldsRow(2, "NumRerolls"), "NumRerolls=3 NumRerolls=2", "each seat's own count")
  stock.GetTotalHeroTraitValue = total
  stock.CurrentRun = oldRun
  game:RefreshSeatContext()
end)

check("retail surface curse (D061-4): each seat's SurfaceHealthPenalty grows its own cumulative damage", function()
  local args = { Damage = 1, Interval = 5.0, DamageIncrementPerTick = 1 } -- TraitData.lua:1225-1227
  -- The trait's SetupFunction runs in each seat's own context (P2 room setup).
  inScope(host, function() stock.StartSurfaceHealthPenalty(host, args) end)
  inScope(guest, function() stock.StartSurfaceHealthPenalty(guest, args) end)
  tick(0.2)  -- first tick of each: cumulative 1, damage 1 + 1
  eq(("%d/%d"):format(host.Health, guest.Health), "28/28", "first tick: 2 each")
  tick(5.1)  -- second: cumulative 2, damage 3
  eq(("%d/%d"):format(host.Health, guest.Health), "25/25", "second tick: 3 each (shared: 4 and 5)")
  eq(fieldsRow(1, "SurfacePenaltyCumulativeDamage") .. " " .. fieldsRow(2, "SurfacePenaltyCumulativeDamage"),
    "SurfacePenaltyCumulativeDamage=2 SurfacePenaltyCumulativeDamage=2", "each seat's cumulative")
  host.IsDead, guest.IsDead = true, true -- ends both loops (MetaUpgrades.lua:52)
  tick(5.2) -- past the loops' 5 s wait (the scheduler resumes strictly after it)
  host.IsDead, guest.IsDead = nil, nil
end)

check("encounter grants to the hero (retail AddTraitToHeroSource, AwardContractTrait): every online seat gets its own", function()
  for _, name in ipairs({ "TraitUIAdd", "TraitUIActivateTrait", "TraitUIRemove", "UpdateHealthUI", "UpdateManaMeterUI",
      "ShowTraitUI", "CheckActivatedTraits", "SortPriorityTraits", "UpdateTraitNumber", "TraitUIUpdateText",
      "HUDTraitAddedPresentation", "StartSurfacePenaltyPresentation" }) do
    if rawget(stock, name) == nil then stock[name] = noop end
  end
  for _, name in ipairs({ "SurfacePenalty", "InfernalContractBoon" }) do
    assert(stock.TraitData[name], "trait data " .. name)
    stock.TraitData[name].Name = stock.TraitData[name].Name or name -- RunData names traits at boot
  end
  stock.CheckQuestStatus = stock.CheckQuestStatus or noop
  stock.GameState.TraitsTaken = stock.GameState.TraitsTaken or {}
  stock.CurrentRun.PickedTraits = stock.CurrentRun.PickedTraits or {}
  for _, hero in ipairs({ host, guest }) do
    hero.Health, hero.IsDead = 30, nil
    inScope(hero, function() stock.CurrentRun.SurfacePenaltyCumulativeDamage = nil end)
  end
  -- The encounter's event task (EncounterData_Opening.lua:34), started for the representative.
  stock.thread(stock.AddTraitToHeroSource, nil, { TraitName = "SurfacePenalty" })
  tick(0.05)
  eq(host.TraitDictionary.SurfacePenalty ~= nil, true, "seat 1 holds the curse (retail)")
  eq(guest.TraitDictionary.SurfacePenalty ~= nil, true, "seat 2 holds its own curse")
  tick(0.2)
  eq(fieldsRow(1, "SurfacePenaltyCumulativeDamage") .. " " .. fieldsRow(2, "SurfacePenaltyCumulativeDamage"),
    "SurfacePenaltyCumulativeDamage=1 SurfacePenaltyCumulativeDamage=1", "each seat's curse runs in its own context")
  stock.thread(stock.AwardContractTrait)
  tick(0.05)
  eq(host.TraitDictionary.InfernalContractBoon ~= nil and guest.TraitDictionary.InfernalContractBoon ~= nil, true,
    "the boss contract boon for both seats")
  assert(Ctx.lines(s)[2]:find("heroEventSeat=2", 1, true), Ctx.lines(s)[2])
  host.IsDead, guest.IsDead = true, true -- end both curse loops
  tick(5.2)
  for _, hero in ipairs({ host, guest }) do
    inScope(hero, function()
      for i = #hero.Traits, 1, -1 do
        local name = hero.Traits[i].Name
        if name == "SurfacePenalty" or name == "InfernalContractBoon" then table.remove(hero.Traits, i) end
      end
      hero.TraitDictionary.SurfacePenalty, hero.TraitDictionary.InfernalContractBoon = nil, nil -- fixture cleanup
      stock.CurrentRun.SurfacePenaltyCumulativeDamage = nil
    end)
    hero.IsDead, hero.Health = nil, 30
  end
end)

check("hot reload: the hooks stay one layer, the per-seat values stay", function()
  inScope(guest, function() stock.MapState.LobCharge = "kept" end)
  for _ = 1, 5 do game:InstallHooks() end
  eq(Hooks.depth(game:Hooks(), stock, "CheckInvulnerabilityFrameTrigger"), 1, "one layer after reloads")
  inScope(guest, function() eq(stock.MapState.LobCharge, "kept", "seat 2's value") end)
  inScope(guest, function() stock.MapState.LobCharge = nil end)
end)

check("invariants: no leak, no foreign write, no error", function()
  local line = table.concat(Ctx.lines(s), " ")
  for _, key in ipairs({ "leak=0", "foreignWrite=0", "openAtRefresh=0", "caught=0", "error=0" }) do
    assert(line:find(key, 1, true), "expected " .. key .. " in " .. line)
  end
  print("  " .. Ctx.lines(s)[#Ctx.lines(s)])
end)

-- Cost of one swap (informative): every field out of the world and in.
do
  local F, n = s.fields, 5000
  local t0 = os.clock()
  for _ = 1, n do
    Fields.switch(F, stock, stock.CurrentRun, guest, function(name) return Hooks.original(game:Hooks(), stock, name) end)
    stock.CurrentRun.Hero = guest
    Fields.switch(F, stock, stock.CurrentRun, host, function(name) return Hooks.original(game:Hooks(), stock, name) end)
    stock.CurrentRun.Hero = host
  end
  print(("cost one swap of %d fields: %.1f us"):format(#Fields.LIST, (os.clock() - t0) / (2 * n) * 1e6))
end
print(("seat fields: %d passed"):format(passed))
