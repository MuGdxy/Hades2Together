-- World purchases paid by every online seat and the team views (perseat
-- phase 2; src/hack/world_purchase.lua; D058-2, D061-6 clarification, D061-7)
-- on the installed retail scripts (tests/lib/stock_world.lua): retail
-- WorldUpgradeData, AddWorldUpgrade, SpendResources, IsGameStateEligible,
-- RequireAffordableGhostAdminItems, ResourceGiftedPresentation unchanged; the
-- seat context is the real hack/seat_context.lua.
--   luatex --luaonly tests/seat_world_buy.lua <Content/Scripts>
local scripts = assert(arg[1], "pass the installed Content/Scripts directory")
local g = dofile("tests/lib/stock_world.lua")(scripts)
local function noop() end
for _, name in ipairs({ "ResourceGainPresentation", "ResourceSpendPresentation", "PlayVoiceLines", "CheckQuestStatus",
    "PlaySound", "CheckProgressAchievements", "CheckSeedStatus" }) do
  g[name] = noop
end
g.wait, g.waitUntil = noop, noop
-- A retail thread runs to its end at once here (its waits are no-ops).
g.thread = function(f, ...) return f(...) end

local env = setmetatable({ config = { worldBuySeconds = 60 }, rom = { game = g, log = { warning = error, info = noop } } },
  { __index = _G })
local modules = {}
function env.import(path)
  if not modules[path] then modules[path] = assert(loadfile("src/" .. path, "t", env))() end
  return modules[path]
end
local Ctx = env.import("hack/seat_context.lua")
local Hooks = env.import("hack/hooks.lua")
local Personal = env.import("hack/seat_personal.lua")
local Session = env.import("protocol/session.lua")
local Part = env.import("hack/world_purchase.lua")

local passed, failed = 0, 0
local function eq(a, b, what) if a ~= b then error(("%s: expected %s, got %s"):format(what, tostring(b), tostring(a)), 2) end end
local function check(name, fn)
  local ok, err = xpcall(fn, debug.traceback)
  if ok then passed = passed + 1; print("ok   " .. name) else failed = failed + 1; print("FAIL " .. name .. "\n" .. tostring(err)) end
end

-- ---- a world with three seats ----------------------------------------------
local heroes
local function newWorld()
  g.GameState = {}
  g.GameStateInit()
  g.CurrentRun = {}
  g.RunStateInit()
  g.MapStateInit()
  g.SessionMapStateInit()
  g.GameState.Resources.PlantFMoly = 5
  -- Every item listed once (the cauldron screen marks what it shows as viewed).
  for k in pairs(g.WorldUpgradeData) do g.GameState.WorldUpgradesViewed[k] = true end
  if heroes then g.CurrentRun.Hero = heroes[1] end
  g.CurrentRun.CurrentRoom = { Name = "Hub_Main", Encounter = {} }
end
-- Pre-state: these items are offered (their story requirements are not the subject).
local function offered(...)
  for _, name in ipairs({ ... }) do g.WorldUpgradeData[name].GameStateRequirements = nil end
end
newWorld()
heroes = {}
for seat = 1, 3 do
  heroes[seat] = g.CreateNewHero(nil, { WeaponName = g.HeroData.DefaultWeapon })
  heroes[seat].ObjectId = 40000 + seat
  Ctx.scoped(Ctx.new(), g.CurrentRun, heroes[seat], g.UpdateHeroTraitDictionary)
end
g.CurrentRun.Hero = heroes[1]
g.CurrentRun.CurrentRoom = { Name = "Hub_Main", Encounter = {} }

local s = Ctx.new("off")
local reg = Hooks.new()
assert(Ctx.setMode(s, g, "on", reg))
local online = { [1] = true, [2] = true, [3] = true }
local function refresh()
  Ctx.refresh(s, g, 1, { [2] = heroes[2], [3] = heroes[3] }, online, { [1] = "A", [2] = "B", [3] = "C" })
end
refresh()

-- The Game part on a minimal Game: the seat accessors it uses.
local session = Session.new("serve")
local game = setmetatable({ session = session }, { __index = function(_, k) return Part.methods[k] end })
function game:SeatContext() return s end
function game:SeatHero(seat) return heroes[seat] end
function game:OnlineSeats()
  local out = {}
  for seat in pairs(online) do out[#out + 1] = seat end
  table.sort(out)
  return out
end
function game:SeatOfHero(hero) for seat, h in pairs(heroes) do if h == hero then return seat end end end
-- The perseat hooks on the retail globals (the authority's registry does this).
Hooks.sync(reg, g, "perseat", game:PerseatHooks())

local P = s.personal
local function amount(seat, name) return Ctx.scoped(s, g.CurrentRun, heroes[seat], g.GetResourceAmount, name) end
local function setWallet(seat, name, n) Personal.setResource(P, g, seat, name, n) end

check("one seat short: the whole purchase is refused, nobody pays, the shortfall is read back", function()
  setWallet(1, "PlantFMoly", 3); setWallet(2, "PlantFMoly", 0); setWallet(3, "PlantFMoly", 2)
  assert(game:WorldBuy("start", 1, "WorldUpgradeToolsShop"))
  assert(game:WorldBuy("confirm", 2))
  local r = game:WorldBuy("confirm", 3)
  eq(r.result, "refused", "result"); eq(r.reason, "short", "reason")
  eq(table.concat(r.shortfall, ","), "2:PlantFMoly:0/1", "shortfall")
  eq(amount(1, "PlantFMoly"), 3, "seat 1 unchanged"); eq(amount(3, "PlantFMoly"), 2, "seat 3 unchanged")
  eq(g.GameState.WorldUpgrades.WorldUpgradeToolsShop, nil, "not bought")
end)

check("everyone can: each seat pays the retail price once, the world upgrade is written once", function()
  setWallet(2, "PlantFMoly", 4)
  assert(game:WorldBuy("start", 2, "WorldUpgradeToolsShop"))
  eq(game.worldBuyLast.result ~= "done" or game.worldBuy == nil, true, "waits for confirmations")
  assert(game:WorldBuy("confirm", 1))
  local r = game:WorldBuy("confirm", 3)
  eq(r.result, "done", "result"); eq(table.concat(r.paid, ","), "1,2,3", "paid")
  eq(amount(1, "PlantFMoly"), 2, "seat 1 paid 1"); eq(amount(2, "PlantFMoly"), 3, "seat 2 paid 1"); eq(amount(3, "PlantFMoly"), 1, "seat 3 paid 1")
  eq(g.GameState.WorldUpgrades.WorldUpgradeToolsShop, true, "world upgrade")
  eq(g.GameState.WorldUpgradesAdded.WorldUpgradeToolsShop, true, "added")
  eq(g.GameState.LastGhostAdminPurchase, "WorldUpgradeToolsShop", "last purchase")
  local again, why = game:WorldBuy("start", 1, "WorldUpgradeToolsShop")
  eq(again, nil); eq(why, "already added")
end)

check("an offline seat is not waited for and pays nothing", function()
  online[3] = nil; refresh()
  offered("WorldUpgradeGarden")
  local data = g.WorldUpgradeData.WorldUpgradeGarden
  for res, n in pairs(data.Cost) do setWallet(1, res, n + 1); setWallet(2, res, n); setWallet(3, res, n + 5) end
  local before3 = amount(3, "PlantFMoly")
  assert(game:WorldBuy("start", 1, "WorldUpgradeGarden"))
  local r = game:WorldBuy("confirm", 2)
  eq(r.result, "done", "two online seats confirmed")
  eq(table.concat(r.paid, ","), "1,2", "paid")
  eq(amount(3, "PlantFMoly"), before3, "offline seat 3 untouched")
  online[3] = true; refresh()
end)

check("a product (an ordinary resource) goes to every paying seat; a world-inventory one once (D061-6 clarification)", function()
  offered("WorldUpgradeNectar", "WorldUpgradeMixerShadow")
  local data = g.WorldUpgradeData.WorldUpgradeNectar
  assert(data and data.OnActivateFinishedFunctionName == "ResourceGiftedPresentation", "nectar recipe is a product")
  local product = data.OnActivateFinishedFunctionArgs.ResourceName
  for seat = 1, 3 do for res, n in pairs(data.Cost) do setWallet(seat, res, n) end end
  local before = { amount(1, product), amount(2, product), amount(3, product) }
  assert(game:WorldBuy("start", 3, "WorldUpgradeNectar")); assert(game:WorldBuy("confirm", 1))
  local r = game:WorldBuy("confirm", 2)
  eq(r.result, "done", "bought"); eq(r.effectError, nil, "world effect")
  -- a cooked recipe: the product comes when the cooking completes
  local status = g.GameState.CookStatus[558175]
  eq(status and status.ItemName, "WorldUpgradeNectar", "cooking")
  eq(table.concat(status.H2TPayers, ","), "A,B,C", "payers kept")
  for seat = 1, 3 do eq(amount(seat, product), before[seat], "seat " .. seat .. ": nothing before the cooking completes") end
  status.TimeRemaining = 0
  -- seat 2 collects at the cauldron (retail UseCauldronCookComplete, presentation stubbed)
  g.UseCauldronCookCompletePresentation, g.SetupCauldronCookStatus, g.StopStatusAnimation = noop, noop, noop
  g.ActiveEnemies = g.ActiveEnemies or {}
  Ctx.scoped(s, g.CurrentRun, heroes[2], g.UseCauldronCookComplete, { ObjectId = 558175 }, {})
  for seat = 1, 3 do eq(amount(seat, product), before[seat] + (data.OnActivateFinishedFunctionArgs.ResourceAmount or 1), "seat " .. seat .. " product") end
  eq(g.GameState.CookStatus[558175], nil, "cooking done")
  local shadow = g.WorldUpgradeData.WorldUpgradeMixerShadow
  for seat = 1, 3 do for res, n in pairs(shadow.Cost) do setWallet(seat, res, n) end end
  local inv = Personal.inventory(P, g).MixerShadow or 0
  assert(game:WorldBuy("start", 1, "WorldUpgradeMixerShadow")); assert(game:WorldBuy("confirm", 2))
  eq(game:WorldBuy("confirm", 3).result, "done", "bought")
  if g.GameState.CookStatus[558175] then
    g.GameState.CookStatus[558175].TimeRemaining = 0
    Ctx.scoped(s, g.CurrentRun, heroes[1], g.UseCauldronCookComplete, { ObjectId = 558175 }, {})
  end
  eq(Personal.inventory(P, g).MixerShadow, inv + (shadow.OnActivateFinishedFunctionArgs.ResourceAmount or 1), "one shadow in the world inventory")
end)

check("equivalence: one seat's world purchase = retail's own purchase (GameState after, wallet and world)", function()
  -- retail: HandleGhostAdminPurchase + DoGhostAdminPurchase, one player (seat context off, hooks out)
  local function retailBuy(name)
    local data = g.WorldUpgradeData[name]
    local screen = { OpenedFrom = { ObjectId = 558175 }, Components = {}, ResourceSpendTextInitialOffsetY = 0,
      ResourceSpendTextSpacingY = 0, ResourceSpendTextOffsetY = 0 }
    g.CloseGhostAdminScreen, g.RemoveStoreItemPin = noop, noop
    -- Pure presentation (screen frames, the scene, the incantation, the
    -- reveal); retail's payment (CauldronResourceSpendPresentation) stays.
    for _, name in ipairs({ "PreActivateCriticalItemBackgroundPresentation", "CauldronSceneSetup",
        "CauldronIncantationPresentation", "PostActivateCriticalItemPresentation", "GhostAdminItemPurchasedPresentation" }) do
      g[name] = noop
    end
    g.HandleGhostAdminPurchase(screen, { Data = data, Id = 1 })
  end
  local function snapshot()
    local out = {}
    for _, key in ipairs({ "Resources", "WorldUpgrades", "WorldUpgradesAdded", "LastGhostAdminPurchase", "CookStatus",
        "LifetimeResourcesSpent" }) do out[key] = g.DeepCopyTable(g.GameState[key]) end
    return env.import("gameplay/seat_state.lua").encode(out)
  end
  local item = "WorldUpgradeQuestLog"
  offered(item)
  -- ours, one seat online
  Ctx.setMode(s, g, "off", reg); Hooks.remove(reg, g, "IsGameStateEligible", "perseat"); Hooks.remove(reg, g, "HandleGhostAdminPurchase", "perseat"); Hooks.remove(reg, g, "RequireAffordableGhostAdminItems", "perseat")
  newWorld(); for res, n in pairs(g.WorldUpgradeData[item].Cost) do g.GameState.Resources[res] = n + 2 end
  for k in pairs(g.WorldUpgradeData) do g.GameState.WorldUpgradesViewed[k] = true end
  retailBuy(item)
  local retail = snapshot()
  newWorld(); for res, n in pairs(g.WorldUpgradeData[item].Cost) do g.GameState.Resources[res] = n + 2 end
  for k in pairs(g.WorldUpgradeData) do g.GameState.WorldUpgradesViewed[k] = true end
  s = Ctx.new("off"); assert(Ctx.setMode(s, g, "on", reg)); P = nil
  online = { [1] = true }
  Ctx.refresh(s, g, 1, {}, online, { [1] = "A" })
  P = s.personal
  Hooks.sync(reg, g, "perseat", game:PerseatHooks())
  assert(game:WorldBuy("start", 1, item))
  eq(game.worldBuyLast.result, "done", "bought")
  eq(game.worldBuyLast.effectError, nil, "world effect")
  -- seat 1 holds the world at rest: GameState is its partition plus the world
  eq(s.personal.owner, 1, "seat 1 holds the world")
  eq(snapshot(), retail, "same GameState as retail")
  online = { [1] = true, [2] = true, [3] = true }
  refresh()
end)

check("team view (D061-7): a holding condition holds when any online seat holds it", function()
  setWallet(1, "MixerQBoss", 0); setWallet(2, "MixerQBoss", 2); setWallet(3, "MixerQBoss", 0)
  local has = { { Path = { "GameState", "Resources", "MixerQBoss" }, Comparison = ">=", Value = 1 } }
  local none = { { Path = { "GameState", "Resources", "MixerQBoss" }, Comparison = "<", Value = 1 } }
  local mixed = { { Path = { "GameState", "Resources", "MixerQBoss" }, Comparison = ">=", Value = 1 },
    { PathTrue = { "GameState", "WorldUpgrades", "WorldUpgradeQuestLog" } } } -- bought in the equivalence check
  for seat = 1, 3 do
    eq(Ctx.scoped(s, g.CurrentRun, heroes[seat], g.IsGameStateEligible, {}, has), true, "seat " .. seat .. ": the team holds it")
    eq(Ctx.scoped(s, g.CurrentRun, heroes[seat], g.IsGameStateEligible, {}, none), false, "seat " .. seat .. ": the team has some")
    eq(Ctx.scoped(s, g.CurrentRun, heroes[seat], g.IsGameStateEligible, {}, mixed), true, "seat " .. seat .. ": with a world condition")
  end
  setWallet(2, "MixerQBoss", 0)
  eq(Ctx.scoped(s, g.CurrentRun, heroes[2], g.IsGameStateEligible, {}, has), false, "nobody holds it")
  eq(g.GameState.Resources.MixerQBoss, 0, "the live wallet is back after the view")
end)

check("team view (D061-7): retail RequireAffordableGhostAdminItems holds only when every online seat can afford", function()
  local item = "WorldUpgradeTaverna"
  offered(item)
  local cost = g.WorldUpgradeData[item].Cost
  for seat = 1, 3 do for res, n in pairs(cost) do setWallet(seat, res, n) end end
  g.GameState.WorldUpgradesAdded[item] = nil
  g.GhostAdminAllowViewItem = function() return true end
  local args = { HasAny = { item }, CategoryIndex = 1 }
  eq(g.RequireAffordableGhostAdminItems({}, args), true, "all three can")
  local res = next(cost)
  setWallet(3, res, 0)
  eq(g.RequireAffordableGhostAdminItems({}, args), false, "seat 3 cannot: the team cannot")
  eq(g.RequireAffordableGhostAdminItems({}, { HasNone = { item }, CategoryIndex = 1 }), true, "HasNone")
end)

check("retail's screen purchase on the authority starts the world purchase (one entry, D037)", function()
  local item = "WorldUpgradeFishingPoint"
  offered(item)
  g.GameState.WorldUpgradesAdded[item] = nil
  local r = Ctx.scoped(s, g.CurrentRun, heroes[2], g.HandleGhostAdminPurchase, {}, { Data = g.WorldUpgradeData[item] })
  eq(game.worldBuy and game.worldBuy.item, item, "pending")
  eq(game.worldBuy.initiator, 2, "initiated by the running seat")
  assert(game:WorldBuy("cancel", 1))
  eq(game.worldBuyLast.result, "cancelled", "cancelled")
  assert(game:WorldBuyLine():find("worldBuy pending=none", 1, true), game:WorldBuyLine())
  print("     " .. game:WorldBuyLine())
end)

check("phase 3: the story reset puts every player's boss materials in escrow; the credits give them back", function()
  online = { [1] = true, [2] = true, [3] = nil }; refresh()
  setWallet(1, "MixerIBoss", 3); setWallet(2, "MixerIBoss", 2); setWallet(3, "MixerIBoss", 5)
  setWallet(1, "MixerQBoss", 1); setWallet(2, "MixerQBoss", 0); setWallet(3, "MixerQBoss", 4)
  -- retail's escrow (StoryResetLogic.lua:179-187) for the seat running it (seat 1)
  local function retailEscrow()
    local gs = g.GameState
    if gs.Resources.MixerIBoss > 0 then gs.ResourcesInEscrow.MixerIBoss = gs.Resources.MixerIBoss end
    if gs.Resources.MixerQBoss > 0 then gs.ResourcesInEscrow.MixerQBoss = gs.Resources.MixerQBoss end
    gs.Resources.MixerIBoss, gs.Resources.MixerQBoss = 0, 0
  end
  Ctx.scoped(s, g.CurrentRun, heroes[1], game.StoryResetEscrow, game, retailEscrow)
  for seat = 1, 3 do
    eq(amount(seat, "MixerIBoss"), 0, "seat " .. seat .. " IBoss in escrow"); eq(amount(seat, "MixerQBoss"), 0, "seat " .. seat .. " QBoss")
  end
  eq(Personal.value(P, g, 3, "GameState", "ResourcesInEscrow").MixerIBoss, 5, "offline seat 3's escrow")
  eq(Personal.value(P, g, 2, "GameState", "ResourcesInEscrow").MixerQBoss, nil, "nothing escrowed for a zero")
  -- retail's return (HubPresentation.lua:5666-5673) for the running seat; every other player too
  local function retailReturn()
    local gs = g.GameState
    if gs.ResourcesInEscrow.MixerIBoss ~= nil then g.AddResource("MixerIBoss", gs.ResourcesInEscrow.MixerIBoss, "Escrow", {}) end
    if gs.ResourcesInEscrow.MixerQBoss ~= nil then g.AddResource("MixerQBoss", gs.ResourcesInEscrow.MixerQBoss, "Escrow", {}) end
    gs.ResourcesInEscrow.MixerIBoss, gs.ResourcesInEscrow.MixerQBoss = nil, nil
  end
  Ctx.scoped(s, g.CurrentRun, heroes[1], game.StoryResetReturn, game, retailReturn)
  eq(amount(1, "MixerIBoss"), 3, "seat 1 back"); eq(amount(2, "MixerIBoss"), 2, "seat 2 back (online, retail AddResource)")
  eq(amount(3, "MixerIBoss"), 5, "seat 3 back (offline, written)"); eq(amount(3, "MixerQBoss"), 4, "seat 3 QBoss back")
  eq(next(Personal.value(P, g, 3, "GameState", "ResourcesInEscrow")), nil, "seat 3 escrow empty")
  online = { [1] = true, [2] = true, [3] = true }; refresh()
end)

check("console replies end their header line with the request token (trio control channel)", function()
  local Gift = env.import("hack/team_gift.lua")
  local function header(reply) return (reply:match("^[^\n]*")) end
  for _, line in ipairs({ "buy status req=abc123", "buy cancel 1 req=abc123", "buy start 1 NoSuchItem req=abc123" }) do
    local words = {}
    for w in line:gmatch("%S+") do words[#words + 1] = w end
    local h = header(game:WorldBuyCommand(words))
    assert(h:match("^OK .* req=abc123$") or h:match("^ERR .* req=abc123$"), line .. " -> " .. h)
  end
  local h = header(Gift.methods.TeamGiftCommand(setmetatable({ giftCount = {} }, { __index = Gift.methods }),
    { "gift", "status", "req=abc123" }))
  assert(h == "OK gift status req=abc123", h)
end)

check("world-inventory cost (MixerShadow in WorldUpgradeAltRunDoor) is spent once across all online seats", function()
  local item = "WorldUpgradeAltRunDoor"
  offered(item)
  g.GameState.WorldUpgradesAdded[item] = nil
  g.GameState.WorldUpgrades[item] = nil
  local cost = g.WorldUpgradeData[item].Cost
  assert(cost.MixerShadow and cost.MixerShadow > 0, "WorldUpgradeAltRunDoor costs MixerShadow")
  g.GameState.Resources.MixerShadow = cost.MixerShadow + 1
  for seat = 1, 3 do
    for res, n in pairs(cost) do
      if res ~= "MixerShadow" then setWallet(seat, res, n + 2) end
    end
  end
  assert(game:WorldBuy("start", 1, item))
  assert(game:WorldBuy("confirm", 2))
  local r = game:WorldBuy("confirm", 3)
  eq(r.result, "done", "result")
  eq(g.GameState.Resources.MixerShadow, 1, "world key MixerShadow spent once, not 3 times")
  for seat = 1, 3 do
    for res, n in pairs(cost) do
      if res ~= "MixerShadow" then eq(amount(seat, res), 2, "seat " .. seat .. " paid " .. res .. " once") end
    end
  end
end)

print(("seat_world_buy: %d passed, %d failed"):format(passed, failed))
os.exit(failed == 0 and 0 or 1)
