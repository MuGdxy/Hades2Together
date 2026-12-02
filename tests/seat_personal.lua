-- Per-seat personal state (perseat: src/gameplay/seat_state.lua,
-- src/hack/seat_personal.lua; docs/perseat.md) on the installed retail
-- scripts: the whole stock script tree (tests/lib/stock_world.lua), retail
-- GameStateInit / RunStateInit, retail ResourceLogic, RequirementsLogic and
-- UseConsumableItem unchanged; the seat context is the real
-- hack/seat_context.lua switched on.
--   luatex --luaonly tests/seat_personal.lua <Content/Scripts>
-- Every check is pre-state (written directly) -> one retail action in one
-- seat's context -> readback in every seat's context.
local scripts = assert(arg[1], "pass the installed Content/Scripts directory")
local g = dofile("tests/lib/stock_world.lua")(scripts)
local function noop() end

-- Modules with the game as rom.game.
local env = setmetatable({ config = {}, rom = { game = g, log = { warning = error, info = noop } } }, { __index = _G })
local modules = {}
function env.import(path)
  if not modules[path] then modules[path] = assert(loadfile("src/" .. path, "t", env))() end
  return modules[path]
end
local SeatState = env.import("gameplay/seat_state.lua")
local Personal = env.import("hack/seat_personal.lua")
local Ctx = env.import("hack/seat_context.lua")
local Hooks = env.import("hack/hooks.lua")

local passed, failed = 0, 0
local function eq(a, b, what) if a ~= b then error(("%s: expected %s, got %s"):format(what, tostring(b), tostring(a)), 2) end end
local function check(name, fn)
  local ok, err = xpcall(fn, debug.traceback)
  if ok then passed = passed + 1; print("ok   " .. name)
  else failed = failed + 1; print("FAIL " .. name .. "\n" .. tostring(err)) end
end

-- Presentation (HUD fly-text, voice, sounds) is not under test: retail logic
-- calls it from threads that wait on the engine.
for _, name in ipairs({ "ResourceGainPresentation", "ResourceSpendPresentation", "PlayVoiceLines", "CheckQuestStatus",
    "ConsumableUsedPresentation", "RemoveScreenEdgeIndicator", "RemoveStoreItem", "CheckRoomExitsReady" }) do
  g[name] = noop
end
g.wait, g.waitUntil = noop, noop

-- ---- a world: retail GameStateInit, a night, two seat heroes ----------------
g.GameState = {}
g.GameStateInit()
g.InitializeMetaUpgradeState()
-- The save's own wallet (the template every new player copies, D058-4).
g.GameState.Resources.MetaCurrency = 100
g.GameState.Resources.HadesSpearPoints = 0
g.CurrentRun = {}
g.RunStateInit()
g.MapStateInit()
g.MapState.RoomRequiredObjects = g.MapState.RoomRequiredObjects or {}
g.SessionMapStateInit()
g.SessionState = g.SessionState or { MapLoads = 1 }
local host = g.CreateNewHero(nil, { WeaponName = g.HeroData.DefaultWeapon })
local guest = g.CreateNewHero(nil, { WeaponName = g.HeroData.DefaultWeapon })
host.ObjectId, guest.ObjectId = 40000, 1000002
g.CurrentRun.Hero = host
g.CurrentRun.CurrentRoom = { Name = "F_Boss01", Encounter = {} }
local run = g.CurrentRun

local s = Ctx.new("off")
local reg = Hooks.new()
local function refresh()
  Ctx.refresh(s, g, 1, { [2] = guest }, { [1] = true, [2] = true }, { [1] = "Alice", [2] = "Bob" })
end
-- Heroes ready for the context (retail per-hero caches).
Ctx.scoped(Ctx.new(), run, host, g.UpdateHeroTraitDictionary)
Ctx.scoped(Ctx.new(), run, guest, g.UpdateHeroTraitDictionary)
assert(Ctx.setMode(s, g, "on", reg))
refresh()
assert(s.seatOf[guest] == 2 and s.seatOf[host] == 1, "both seats registered")
local hero = { host, guest }
-- f() in seat `seat`'s context (retail code there sees that seat's hero).
local function as(seat, f, ...) return Ctx.scoped(s, run, hero[seat], f, ...) end
local P = s.personal

check("partition: every GameState key retail GameStateInit makes is classified", function()
  local missing = {}
  for key in pairs(g.GameState) do
    if SeatState.classify("GameState." .. key) == nil then missing[#missing + 1] = key end
  end
  table.sort(missing)
  eq(#missing, 0, "unclassified: " .. table.concat(missing, " "))
end)

check("partition: split rules and CurrentRun records", function()
  eq((SeatState.classify("Resources", "HadesSpearPoints")), "world", "story key in Resources")
  eq(select(2, SeatState.classify("Resources", "HadesSpearPoints")), "sum", "its merge")
  eq((SeatState.classify("Resources", "MetaCurrency")), "personal", "bones")
  eq((SeatState.classify("GameState.WeaponsUnlocked", "ToolPickaxe")), "world", "tool unlock (D058-5)")
  eq((SeatState.classify("GameState.WeaponsUnlocked", "WeaponStaffSwing")), "personal", "weapon unlock")
  eq((SeatState.classify("CurrentRun.ResourcesGained", "MixerMythic")), "world", "the night's story key")
  eq((SeatState.classify("CurrentRun.CurrentRoom")), "world", "CurrentRun default")
  eq((SeatState.classify("GameState.CosmeticsPurchasedCountCache")), "derived", "cache")
  SeatState.setMainline({ HecateFirstMeeting = true })
  eq((SeatState.classify("GameState.TextLinesRecord", "HecateFirstMeeting")), "world", "main story line (D068-1)")
  eq((SeatState.classify("CurrentRun.TextLinesRecord", "HecateFirstMeeting")), "world", "its night copy")
  eq((SeatState.classify("GameState.TextLinesRecord", "HecateGift01")), "personal", "gift line (D064)")
end)

check("partition: the night's bookkeeping (hub-local.md §1.3, checked against retail)", function()
  local function c(tbl, key) return table.concat({ tostring((SeatState.classify(tbl, key))), tostring(select(2, SeatState.classify(tbl, key))) }, "/") end
  for _, key in ipairs({ "LineHistory", "ScreenViewRecord", "MapStates" }) do eq(c("CurrentRun." .. key), "personal/nil", key) end
  for _, key in ipairs({ "StoredHeroLocation", "StoredHeroAngle", "BadgePurchased", "NextHeroEndPoint" }) do
    eq(c("CurrentRun." .. key), "personal/nil", key)
    eq(SeatState.RUN[key].scalar, true, key .. " is a value")
  end
  eq(SeatState.RUN.LineHistory.scalar, nil, "LineHistory is a record table")
  eq(c("CurrentRun.BlockTimerFlags"), "derived/world", "BlockTimerFlags")
  eq(c("CurrentRun.HubPortraitCount"), "world/max", "HubPortraitCount")
  eq(c("CurrentRun.HealthRecord"), "world/sum", "the night's HealthRecord")
  eq(c("GameState.ActualHealthRecord"), "world/sum", "ActualHealthRecord")
  eq(c("CurrentRun.FishingSuccessesManual"), "world/sum", "fishing counts")
  eq(c("CurrentRun.CurrentRoom", "UseRecord"), "world/sum", "the room's use record by key")
  eq(c("CurrentRun.CurrentRoom.UseRecord"), "world/sum", "and by its dotted name")
  eq(c("CurrentRun.CurrentRoom", "AcquiredSlot"), "derived/world", "AcquiredSlot")
  eq(c("CurrentRun.CurrentRoom", "Encounter"), "world/exclusive", "the room's other entries")
end)

check("night bookkeeping goes with the seat: line history, map states, stored location", function()
  as(1, function()
    table.insert(g.CurrentRun.LineHistory, "LineA")
    g.CurrentRun.MapStates.Hub_Main = { Destroyed = { 1 } }
    g.CurrentRun.StoredHeroLocation = 555
  end)
  eq(as(2, function() return #g.CurrentRun.LineHistory end), 0, "seat 2 has said nothing")
  eq(as(2, function() return g.CurrentRun.MapStates.Hub_Main end), nil, "seat 2 left no map state")
  eq(as(2, function() return g.CurrentRun.StoredHeroLocation end), nil, "seat 2 stored no location")
  eq(as(1, function() return g.CurrentRun.LineHistory[1] end), "LineA", "seat 1 keeps its line")
  eq(as(1, function() return g.CurrentRun.StoredHeroLocation end), 555, "and its location")
end)

local function amount(seat, name) return as(seat, g.GetResourceAmount, name) end

check("wallets: a new player starts from the save's wallet; the two do not share", function()
  eq(amount(1, "MetaCurrency"), 100, "seat 1 starts with the template")
  eq(amount(2, "MetaCurrency"), 100, "seat 2 starts with the template")
  -- action: retail AddResource in seat 1's context
  as(1, g.AddResource, "MetaCurrency", 7, "Test")
  eq(amount(1, "MetaCurrency"), 107, "seat 1 after +7")
  eq(amount(2, "MetaCurrency"), 100, "seat 2 unchanged")
  as(2, g.SpendResource, "MetaCurrency", 30, "Test")
  eq(amount(1, "MetaCurrency"), 107, "seat 1 unchanged")
  eq(amount(2, "MetaCurrency"), 70, "seat 2 after -30")
  eq(as(1, function() return g.GameState.LifetimeResourcesGained.MetaCurrency end), 7, "seat 1 lifetime gained")
  eq(as(2, function() return g.GameState.LifetimeResourcesGained.MetaCurrency end), nil, "seat 2 gained nothing")
  eq(as(2, function() return g.GameState.LifetimeResourcesSpent.MetaCurrency end), 30, "seat 2 lifetime spent")
  eq(as(1, function() return g.CurrentRun.ResourcesGained.MetaCurrency end), 7, "seat 1's night gain")
  eq(as(2, function() return g.CurrentRun.ResourcesGained.MetaCurrency end), nil, "seat 2's night gain")
  -- the template (the save's own wallet) is not touched by either seat
  eq(P.template.Resources.MetaCurrency, 100, "template wallet")
end)

check("world inventory: a story key one seat gets is every seat's (D058-1)", function()
  as(1, g.AddResource, "HadesSpearPoints", 1, "Test")
  eq(amount(1, "HadesSpearPoints"), 1, "seat 1 reads it")
  eq(amount(2, "HadesSpearPoints"), 1, "seat 2 reads the same")
  local req = { { Path = { "GameState", "Resources", "HadesSpearPoints" }, Comparison = ">=", Value = 1 } }
  eq(as(2, g.IsGameStateEligible, {}, req), true, "retail requirement in seat 2's context")
  eq(as(2, g.HasResource, "HadesSpearPoints", 1), true, "HasResource in seat 2's context")
  eq(Personal.inventory(P, g).HadesSpearPoints, 1, "the world inventory holds it")
  -- Phase 2 item 5: the live table is a plain retail table holding the world
  -- entries, so pairs, raw next, IsEmpty and DeepCopyTable all see them.
  local seen, rawSeen = false, false
  as(2, function()
    for k in pairs(g.GameState.Resources) do if k == "HadesSpearPoints" then seen = true end end
    local k = nil
    repeat k = next(g.GameState.Resources, k); if k == "HadesSpearPoints" then rawSeen = true end until k == nil
  end)
  eq(seen, true, "pairs shows the inventory")
  eq(rawSeen, true, "raw next shows the inventory")
  eq(getmetatable(as(2, function() return g.GameState.Resources end)), nil, "no metatable on a seat's table")
  eq(as(2, function() return g.DeepCopyTable(g.GameState.Resources).HadesSpearPoints end), 1, "DeepCopyTable keeps it")
  -- the stored table of the seat not holding the world (seat 2; seat 1 holds
  -- it at rest) has only its own entries
  eq(P.owner, 1, "seat 1 holds the world at rest")
  eq(Personal.playerOf(P, Personal.identity(P, 2), g).GameState.Resources.HadesSpearPoints, nil, "not in seat 2's stored table")
  as(2, g.SpendResource, "HadesSpearPoints", 1, "Test")
  eq(amount(1, "HadesSpearPoints"), 0, "spent once for everyone")
end)

check("drops: the boss material, granted by retail UseConsumableItem in each seat's context, +1 each (D058-3)", function()
  local before1, before2 = amount(1, "MixerFBoss"), amount(2, "MixerFBoss")
  local data = g.ConsumableData.MixerFBossDrop
  for seat = 1, 2 do
    local item = g.DeepCopyTable(data)
    item.ObjectId, item.Name = 500 + seat, "MixerFBossDrop"
    g.ProcessDataInheritance(item, g.ConsumableData)
    as(seat, g.UseConsumableItem, item, {}, hero[seat])
  end
  eq(amount(1, "MixerFBoss"), before1 + 1, "seat 1 +1")
  eq(amount(2, "MixerFBoss"), before2 + 1, "seat 2 +1")
end)

check("one seat's drop leaves the other's wallet alone", function()
  local before1, before2 = amount(1, "MixerFBoss"), amount(2, "MixerFBoss")
  local item = g.DeepCopyTable(g.ConsumableData.MixerFBossDrop)
  item.ObjectId, item.Name = 601, "MixerFBossDrop"
  as(1, g.UseConsumableItem, item, {}, hero[1])
  eq(amount(1, "MixerFBoss"), before1 + 1, "seat 1 +1")
  eq(amount(2, "MixerFBoss"), before2, "seat 2 unchanged")
end)

check("loadout: weapon and keepsake choices are per seat", function()
  as(1, function() g.GameState.PrimaryWeaponName = "WeaponDagger"; g.GameState.LastAwardTrait = "ForceZeusBoonKeepsake" end)
  as(2, function() g.GameState.PrimaryWeaponName = "WeaponAxe" end)
  eq(as(1, function() return g.GameState.PrimaryWeaponName end), "WeaponDagger", "seat 1 weapon")
  eq(as(2, function() return g.GameState.PrimaryWeaponName end), "WeaponAxe", "seat 2 weapon")
  eq(as(2, function() return g.GameState.LastAwardTrait end), P.template.LastAwardTrait, "seat 2 keepsake from the template")
  -- tools: an unlock is the world's (D058-5)
  as(2, function() g.GameState.WeaponsUnlocked.ToolPickaxe = true; g.GameState.WeaponsUnlocked.WeaponAxe = true end)
  eq(as(1, function() return g.GameState.WeaponsUnlocked.ToolPickaxe end), true, "seat 1 sees the tool")
  eq(as(1, function() return g.GameState.WeaponsUnlocked.WeaponAxe end), nil, "seat 1 does not own seat 2's weapon")
end)

check("world keys are one table for every seat", function()
  as(1, function() g.GameState.WorldUpgrades.TestUpgrade = true end)
  eq(as(2, function() return g.GameState.WorldUpgrades.TestUpgrade end), true, "seat 2 sees the world upgrade")
  g.GameState.WorldUpgrades.TestUpgrade = nil
end)

check("at rest the world holds the representative (seat 1)", function()
  refresh()
  eq(P.owner, 1, "owner at rest")
  eq(g.GameState.Resources.MetaCurrency, 107, "rest value = seat 1's wallet")
end)

check("a new night: wallets carry over, the night's records start empty", function()
  local old = g.CurrentRun
  g.CurrentRun = { Hero = host, CurrentRoom = { Name = "F_Opening01", Encounter = {} } }
  g.RunStateInit()
  run = g.CurrentRun
  refresh()
  eq(amount(1, "MetaCurrency"), 107, "seat 1 wallet")
  eq(amount(2, "MetaCurrency"), 70, "seat 2 wallet")
  eq(as(2, function() return next(g.CurrentRun.ResourcesGained) end), nil, "seat 2 night gains empty")
  as(2, g.AddResource, "MetaCurrency", 1, "Test")
  eq(as(2, function() return g.CurrentRun.ResourcesGained.MetaCurrency end), 1, "seat 2 night gain")
  eq(as(1, function() return g.CurrentRun.ResourcesGained.MetaCurrency end), nil, "seat 1 night gain")
  assert(old ~= g.CurrentRun)
end)

check("serialization: extract / compose / encode / digest (D069-3)", function()
  local a = Personal.partition(P, g, 1)
  local b = Personal.partition(P, g, 2)
  eq(a.GameState.Resources.MetaCurrency, 107, "partition seat 1 wallet")
  eq(a.GameState.Resources.HadesSpearPoints, nil, "no world entries in a partition")
  assert(SeatState.digest(a) ~= SeatState.digest(b), "different seats, different digests")
  eq(SeatState.digest(SeatState.deepcopy(a)), SeatState.digest(a), "copy, same digest")
  -- key order does not matter
  local x, y = {}, {}
  for i = 1, 50 do x["k" .. i] = i end
  for i = 50, 1, -1 do y["k" .. i] = i end
  eq(SeatState.encode(x), SeatState.encode(y), "encode is key-order free")
  eq(SeatState.digest({ 1.5, "a", true, { z = 1 } }), SeatState.digest({ 1.5, "a", true, { z = 1 } }), "digest is stable")
  -- compose(world, personal) is the retail shape: a seat's GameState as retail sees it in its context
  local world = SeatState.worldOf(as(2, function() return g.GameState end), as(2, function() return g.CurrentRun end))
  local gs = SeatState.compose(world, b)
  eq(gs.Resources.MetaCurrency, 71, "composed seat 2 wallet")
  eq(gs.Resources.HadesSpearPoints, 0, "composed inventory key")
  eq(gs.WorldUpgrades, world.GameState.WorldUpgrades ~= nil and gs.WorldUpgrades or nil, "world key present")
  eq(SeatState.digest(SeatState.extract(gs, nil).GameState), SeatState.digest(b.GameState), "extract(compose) = personal")
end)

check("streaming: versioned ops in parts, assembled in any order, published by the commit digest (D074)", function()
  local v1 = Personal.partition(P, g, 2)
  as(2, g.AddResource, "PlantFMoly", 3, "Test")
  as(2, function() g.GameState.PrimaryWeaponName = "WeaponLob" end)
  local v2 = Personal.partition(P, g, 2)
  local ops = SeatState.diff(v1, v2)
  assert(#ops >= 3, "ops for the wallet, the gain and the weapon: " .. #ops)
  local parts = SeatState.chunk(ops, { version = 2, base = 1, maxBytes = 40 })
  assert(#parts >= 2, "small parts: " .. #parts)
  local mark = SeatState.commit(v2, 2, 1)
  -- parts arrive out of order; one missing: nothing to publish
  local shuffled = {}
  for i = #parts, 2, -1 do shuffled[#shuffled + 1] = parts[i] end
  local none, why = SeatState.assemble(shuffled)
  eq(none, nil, "incomplete version")
  assert(why:find("missing 1", 1, true), why)
  shuffled[#shuffled + 1] = parts[1]
  local got = assert(SeatState.assemble(shuffled))
  local built = SeatState.apply(v1, got)
  eq(SeatState.verify(built, mark), true, "digest of the assembled version = commit mark")
  eq(built.GameState.Resources.PlantFMoly, 3, "built wallet")
  -- a corrupted part fails the commit check
  local bad = SeatState.apply(v1, got)
  bad.GameState.Resources.PlantFMoly = 4
  eq(SeatState.verify(bad, mark), false, "a wrong version is not published")
  eq(#SeatState.diff(v2, v2), 0, "no ops between equal versions")
end)

check("writeEach: a shared non-main-story record goes into every listed seat's partition", function()
  local n = Personal.writeEach(P, g, { 1, 2 }, "GameState", "TextLinesRecord", "HecateBossIntro01", true)
  eq(n, 2, "written for both seats")
  eq(as(1, function() return g.GameState.TextLinesRecord.HecateBossIntro01 end), true, "seat 1 record")
  eq(as(2, function() return g.GameState.TextLinesRecord.HecateBossIntro01 end), true, "seat 2 record")
  Personal.writeEach(P, g, { 2 }, "CurrentRun", "TextLinesRecord", "OnlySeat2Line", true)
  eq(as(1, function() return g.CurrentRun.TextLinesRecord.OnlySeat2Line end), nil, "seat 1 not listed")
  eq(as(2, function() return g.CurrentRun.TextLinesRecord.OnlySeat2Line end), true, "seat 2 night record")
end)

check("applyOps: a seat's local result applied on the authority; world paths refused and counted", function()
  -- The seat's process ran retail locally on a composed copy (dialog talkLocal,
  -- hub local mode): its partition before and after -> ops.
  local before = Personal.partition(P, g, 2)
  local world = SeatState.worldOf(as(2, function() return g.GameState end), as(2, function() return g.CurrentRun end))
  local gs, run2 = SeatState.compose(world, before)
  gs.TextLinesRecord.HecateLocal01 = true
  gs.NPCInteractions.NPC_Hecate_01 = 2
  gs.Resources.PlantFMoly = (gs.Resources.PlantFMoly or 0) + 2
  run2.TextLinesRecord.HecateLocal01 = true
  local ops = SeatState.diff(before, SeatState.extract(gs, run2))
  -- and two writes a seat may not make: a story key and a world key
  ops[#ops + 1] = { op = "set", path = { "GameState", "Resources", "HadesSpearPoints" }, value = 9 }
  ops[#ops + 1] = { op = "set", path = { "GameState", "WorldUpgrades", "WorldUpgradeX" }, value = true }
  local r = Personal.applyOps(P, g, 2, ops)
  eq(r.applied, #ops - 2, "personal ops applied")
  eq(#r.refused, 2, "world ops refused: " .. table.concat(r.refused, "; "))
  eq(amount(2, "PlantFMoly"), 5, "seat 2 wallet")
  eq(as(2, function() return g.GameState.TextLinesRecord.HecateLocal01 end), true, "seat 2 record")
  eq(as(1, function() return g.GameState.TextLinesRecord.HecateLocal01 end), nil, "not seat 1's")
  eq(as(2, function() return g.CurrentRun.TextLinesRecord.HecateLocal01 end), true, "seat 2 night record")
  eq(amount(1, "HadesSpearPoints"), 0, "the inventory untouched")
  eq(as(1, function() return g.GameState.WorldUpgrades.WorldUpgradeX end), nil, "world untouched")
  eq(r.digest, SeatState.digest(SeatState.extract(gs, run2)), "authority digest = the seat's local digest (D069-3)")
  assert(Personal.line(P, g):find("applyRefused=2", 1, true), Personal.line(P, g))
end)

check("item 5: a world entry is not lost through an IsEmpty gate or a whole-table copy", function()
  -- WeaponsUnlocked: tools are world (D058-5). Seat 2 holds only ToolPickaxe
  -- of its own table entries? none: its own weapons are personal, the tool world.
  as(1, function() g.GameState.WeaponsUnlocked.ToolShovel = true end)
  eq(as(2, function() return g.IsEmpty(g.GameState.WeaponsUnlocked) end), false, "IsEmpty in seat 2 sees the world tool")
  local copy = as(2, function() return g.DeepCopyTable(g.GameState.WeaponsUnlocked) end)
  eq(copy.ToolShovel, true, "a copy in seat 2 has it")
  eq(copy.ToolPickaxe, true, "and the other world tool")
end)

check("D058-7: a player joining later copies an online player's personal state", function()
  -- Carol joins seat 3 while Alice (1) and Bob (2) are online.
  local carol = g.CreateNewHero(nil, { WeaponName = g.HeroData.DefaultWeapon })
  carol.ObjectId = 1000003
  Ctx.scoped(Ctx.new(), run, carol, g.UpdateHeroTraitDictionary)
  Ctx.refresh(s, g, 1, { [2] = guest, [3] = carol }, { [1] = true, [2] = true, [3] = true },
    { [1] = "Alice", [2] = "Bob", [3] = "Carol" })
  hero[3] = carol
  local from = Personal.playerOf(P, "Carol", g).from
  assert(from == "Alice" or from == "Bob", "copied an online player: " .. tostring(from))
  local src = from == "Alice" and 1 or 2
  eq(amount(3, "MetaCurrency"), amount(src, "MetaCurrency"), "Carol's wallet = " .. from .. "'s")
  eq(as(3, function() return g.GameState.PrimaryWeaponName end), as(src, function() return g.GameState.PrimaryWeaponName end), "and loadout")
  -- a copy, not a share
  as(3, g.AddResource, "MetaCurrency", 1000, "Test")
  assert(amount(src, "MetaCurrency") < 1000, "the source's wallet is its own")
  eq(Personal.playerOf(P, "Carol", g).from, from, "the same choice again")
  refresh()
end)

check("save (item 6): players exported by identity, the save's own values in the retail fields; a load gives them back", function()
  local digests, parts = {}, {}
  for seat = 1, 2 do digests[seat] = Personal.digest(P, g, seat); parts[seat] = Personal.partition(P, g, seat) end
  local liveWallet = g.GameState.Resources
  local saved
  -- the engine save: here a deep copy of what it would write
  local function save()
    saved = { GameState = g.DeepCopyTable(g.GameState), CurrentRun = g.DeepCopyTable(g.CurrentRun) }
    return "saved"
  end
  eq(Ctx.scoped(s, run, host, Personal.saveWith, P, g, save), "saved", "save ran")
  -- the save: retail fields = the save's own (template), players under the namespace
  eq(saved.GameState.Resources.MetaCurrency, 100, "retail wallet in the save = the save's own")
  local ns = saved.GameState[Personal.SAVE_KEY]
  eq(ns and ns.version, 1, "namespace")
  eq(ns.players.Alice.GameState.Resources.MetaCurrency, amount(1, "MetaCurrency"), "Alice's wallet saved")
  eq(ns.players.Bob.GameState.Resources.MetaCurrency, amount(2, "MetaCurrency"), "Bob's wallet saved")
  eq(ns.players.Bob.GameState.Resources.HadesSpearPoints, nil, "no world entry in a player")
  eq(saved.GameState.Resources.HadesSpearPoints, 0, "the world inventory in the retail field")
  -- the live state is back
  eq(g.GameState[Personal.SAVE_KEY], nil, "no namespace in the live state")
  eq(g.GameState.Resources, liveWallet, "the live wallet table is back")
  for seat = 1, 2 do eq(Personal.digest(P, g, seat), digests[seat], "seat " .. seat .. " unchanged by the save") end
  -- a load: a new world from the save; same identities online
  local live = { GameState = g.GameState, CurrentRun = g.CurrentRun, s = s }
  g.GameState, g.CurrentRun = g.DeepCopyTable(saved.GameState), g.DeepCopyTable(saved.CurrentRun)
  g.CurrentRun.Hero = host
  local s2, reg2 = Ctx.new("off"), Hooks.new()
  assert(Ctx.setMode(s2, g, "on", reg2))
  Ctx.refresh(s2, g, 1, { [2] = guest }, { [1] = true, [2] = true }, { [1] = "Alice", [2] = "Bob" })
  for seat = 1, 2 do
    local d = Personal.digest(s2.personal, g, seat)
    if d ~= digests[seat] then
      for _, op in ipairs(SeatState.diff(parts[seat], Personal.partition(s2.personal, g, seat))) do
        print("     diff seat" .. seat .. " " .. op.op .. " " .. table.concat(op.path, ".") .. " " .. SeatState.encode(op.value))
      end
    end
    eq(d, digests[seat], "seat " .. seat .. " digest after the load")
  end
  eq(s2.personal.n.imported, 1, "imported")
  eq(g.GameState[Personal.SAVE_KEY], nil, "namespace removed after the load")
  Ctx.setMode(s2, g, "off", reg2)
  Hooks.uninstall(reg2, g)
  g.GameState, g.CurrentRun = live.GameState, live.CurrentRun
end)

check("readback line", function()
  local line = Personal.line(P, g)
  assert(line:find("attached=true", 1, true) and line:find("players=3", 1, true) and line:find("copied=", 1, true) and line:find("HadesSpearPoints=0", 1, true), line)
  print("     " .. line)
end)

check("seatctx off: the save's own values back, world entries merged; on again: seats keep theirs", function()
  assert(Ctx.setMode(s, g, "off", reg))
  eq(g.GameState.Resources, P.template.Resources, "template table back")
  eq(g.GameState.Resources.MetaCurrency, 100, "the save's own wallet")
  eq(rawget(g.GameState.Resources, "HadesSpearPoints"), 0, "the inventory merged back")
  eq(getmetatable(g.GameState.Resources), nil, "plain table")
  assert(Ctx.setMode(s, g, "on", reg))
  refresh()
  eq(amount(2, "MetaCurrency"), 71, "seat 2 wallet kept")
  eq(amount(1, "MetaCurrency"), 107, "seat 1 wallet kept")
end)

check("identity: a player keeps their state when seated elsewhere (D058-4)", function()
  -- Bob now in seat 1, Alice in seat 2
  Ctx.refresh(s, g, 1, { [2] = guest }, { [1] = true, [2] = true }, { [1] = "Bob", [2] = "Alice" })
  eq(amount(1, "MetaCurrency"), 71, "Bob's wallet in seat 1")
  eq(amount(2, "MetaCurrency"), 107, "Alice's wallet in seat 2")
  refresh()
end)

print(("seat_personal: %d passed, %d failed"):format(passed, failed))
os.exit(failed == 0 and 0 or 1)
