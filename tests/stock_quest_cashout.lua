-- Offline replay. Run from the repository root with the installed Content/Scripts path.
local scripts = assert(arg[1], "pass the installed Content/Scripts directory")
package.path = "src/?.lua;" .. package.path
import = function(path) return require((path:gsub("%.lua$", ""):gsub("/", "."))) end
local Session = import("protocol/session.lua")
local Quest = import("hack/stock_quest.lua")
local name, resource = "QuestUnlockMoros", "GiftPoints"
local function noop() end

local g = setmetatable({
  Import = noop, OnControlPressed = noop, thread = noop, GetTime = function() return 1 end,
  GetConfigOptionValue = function() return 0 end, randomseed = function(_, id) return id end,
  randomint = function(low, high) assert(low == high); return low end,
  Color = {}, UIData = { ActionBarY = 0 }, GameData = {}, ScreenCenterX = 0, ScreenCenterY = 0,
  ScreenData = { GhostAdmin = { ItemCategories = {} }, Shrine = {} },
  ActiveEnemies = {}, HeroVoiceLines = {}, RequiredKillEnemies = {},
  GetClosestUnitOfType = function() return 1 end,
  GetTotalHeroTraitValue = function(trait) assert(trait == "GiftPointHealthMultiplier"); return 0 end,
  CheckObjectiveSet = noop, StopFlashing = noop, ModifyTextBox = noop, SetAlpha = noop,
  SetAnimation = noop, PlaySound = noop,
  DebugAssert = function(args) assert(args.Condition, args.Text) end,
}, { __index = _G })
g._G = g
g.ToLookup = function(values)
  local lookup = {}
  for _, value in pairs(values) do lookup[value] = true end
  return lookup
end
local rngCalls, sample = 0, nil
g.random = function(id)
  assert(id == 1 and sample ~= nil, "unexpected stock random draw")
  rngCalls = rngCalls + 1
  return sample
end
for _, file in ipairs({ "RandomLogic", "UtilityLogic", "RequirementsData", "RequirementsLogic",
  "QuestData", "ResourceData", "ResourceLogic", "EventLogic", "QuestLogLogic", "QuestPresentation",
  "GardenData", "GardenLogic" }) do
  assert(loadfile(scripts .. "/" .. file .. ".lua", "t", g))()
end

local definition = assert(g.QuestData[name])
assert(definition.RewardResourceName == resource and definition.RewardResourceAmount == 1)
-- ProcessDataStore supplies Name in game. Limit CheckQuestStatus to this quest.
definition.Name, g.QuestOrderData = name, { name }
local retailCashOut, retailPresentation = g.CashOutQuest, g.QuestCashedOutPresentation
local game, stockCalls, presentations

local function reset(role, primarySeat)
  g.GameState = {
    Resources = {}, LifetimeResourcesGained = {}, LifetimeResourcesSpent = {}, QuestStatus = {}, QuestsCompleted = {},
    TextLinesRecord = { MorosGrantsQuestLog = true }, WorldUpgrades = { WorldUpgradeQuestLog = true },
  }
  -- Stock hub entry can leave the ended run's combat room in CurrentRun.
  g.CurrentHubRoom, g.SessionState = { Name = "Hub_Main" }, { MapLoads = 2 }
  g.SessionMapState, g.ActiveScreens, g.ScreenAnchors = { RequirementChecksThisFrame = 0 }, {}, {}
  g.CurrentRun = { CurrentRoom = { Name = "F_Combat01" }, Hero = { ObjectId = 40000 },
    TextLinesRecord = {}, ResourcesGained = {}, ResourcesSpent = {} }
  game = { session = Session.new(role, 8), hostSeat = primarySeat,
    BindHero = function(_, seat) if seat == primarySeat then return g.CurrentRun.Hero.ObjectId end end,
    ActiveRoom = function() return g.CurrentHubRoom end }
  stockCalls, presentations = 0, 0
  g.CheckObjectiveSet, g.PlaySound = noop, noop
end

local function stockCashOut(...)
  stockCalls = stockCalls + 1
  return retailCashOut(...)
end

g.CashOutQuest = function(...) return Quest.onCashOut(game, g, stockCashOut, ...) end
local retailAddResource, retailCallFunction = g.AddResource, g.CallFunctionName
g.AddResource = function(...) return Quest.onAddResource(game, g, retailAddResource, ...) end
g.CallFunctionName = function(...) return Quest.onCallback(game, g, retailCallFunction, ...) end
g.QuestCashedOutPresentation = function(...)
  return Quest.onPresentation(game, g, function(...)
    presentations = presentations + 1
    return retailPresentation(...)
  end, ...)
end

local function questButton()
  local screen = { Name = "QuestLog", KeepOpen = true, JustCashedOutFormat = {}, Components = {
    RewardText = { Id = 1 }, RewardClaimedIcon = { Id = 2, AnimationName = "Claimed" },
    Strikethrough1 = { Id = 3 }, SelectButton = { Id = 4 },
  } }
  local button = { Id = 5, Index = 1, Data = definition, Screen = screen, OnPressedFunctionName = "CashOutQuest" }
  screen.Components.QuestButton1 = button
  g.ActiveScreens.QuestLog, g.ScreenAnchors.QuestLogScreen = screen, screen
  return screen, button
end

local function complete()
  g.GameState.TextLinesRecord.MorosFirstMeeting = true
  g.CheckQuestStatus({ Silent = true })
  assert(g.GameState.QuestStatus[name] == "Complete" and g.GameState.QuestsCompleted[name])
end

local function receipt(seat)
  return Quest.status(game, g, name).receipts[seat]
end

local function expectReceipt(seat, status)
  local r = assert(receipt(seat))
  assert(r.eventId == "quest:" .. name and r.resources[resource] == 1 and r.seat == seat and r.status == status)
  return r
end

local function expectCredit(amount)
  assert(g.GetResourceAmount(resource) == amount)
  assert((g.GameState.LifetimeResourcesGained[resource] or 0) == amount)
  assert((g.CurrentRun.ResourcesGained[resource] or 0) == amount)
end

local function remoteParty(seats)
  reset("serve", 1)
  for _, seat in ipairs(seats) do assert(Session.join(game.session, "Seat " .. seat, seat) == seat) end
  return game.session
end

local function pauseCashout()
  g.CheckObjectiveSet = function() coroutine.yield("before status") end
  g.PlaySound = function() coroutine.yield("in presentation") end
  local cashout = coroutine.create(function() g.CashOutQuest(questButton()) end)
  return function(expected)
    local ok, result = coroutine.resume(cashout)
    assert(ok, result)
    assert(result == expected)
    if expected == nil then assert(coroutine.status(cashout) == "dead") end
  end
end

local cases = {}

function cases.confirmed()
  remoteParty({ 1 })
  complete()
  assert(not receipt(1))
  g.CashOutQuest(questButton())
  assert(g.GameState.QuestStatus[name] == "CashedOut" and stockCalls == 1 and presentations == 1)
  expectCredit(1)
  expectReceipt(1, "stock-credited")
end

function cases.replay()
  remoteParty({ 1, 5 })
  complete()
  local advance = pauseCashout()
  advance("before status")
  expectCredit(1)
  assert(g.GameState.QuestStatus[name] == "Complete" and not receipt(1))
  g.CashOutQuest(questButton())
  assert(stockCalls == 1)
  advance("in presentation")
  expectReceipt(1, "stock-credited")
  expectReceipt(5, "credited")
  g.CashOutQuest(questButton())
  assert(stockCalls == 1 and presentations == 1)
  advance(nil)
  for _ = 1, 4 do
    g.CashOutQuest(questButton())
    expectReceipt(5, "credited")
  end
  assert(stockCalls == 1 and presentations == 1 and rngCalls == 0)
  expectCredit(1)
  -- A new reservation name gets no credit from the historical stock state.
  game.session = Session.new("serve", 8)
  assert(Session.join(game.session, "New session", 1) == 1)
  g.CashOutQuest(questButton())
  assert(not receipt(1) and presentations == 1)
  expectCredit(1)
end

function cases.pending()
  remoteParty({ 1, 8 })
  local screen, button = questButton()
  g.CheckQuestStatus({ Silent = true })
  assert(g.GameState.QuestStatus[name] == "Unlocked" and not g.GameState.QuestsCompleted[name])
  g.CashOutQuest(screen, button)
  assert(button.OnPressedFunctionName == "CashOutQuest" and stockCalls == 1 and presentations == 0)
  assert(not receipt(1) and not receipt(8))
  expectCredit(0)
  complete()
  assert(not receipt(1))
  g.CashOutQuest(screen, button)
  expectReceipt(8, "credited")
  expectCredit(1)
  reset("play", 1)
  assert(Session.join(game.session, "Peer", 1) == 1)
  complete()
  g.CashOutQuest(questButton())
  assert(not receipt(1))
  expectCredit(1)
end

function cases.beneficiaries()
  -- Seat 1 is remote in serve but controls the original hero.
  remoteParty({ 8, 1, 5, 3 })
  complete()
  g.CashOutQuest(questButton())
  expectReceipt(1, "stock-credited")
  for _, seat in ipairs({ 3, 5, 8 }) do expectReceipt(seat, "credited") end
  for _, seat in ipairs({ 2, 4, 6, 7 }) do assert(not receipt(seat)) end
  expectCredit(1)
  assert(g.HasResource(resource, 1) and not g.HasResource(resource, 2))
  local view = Quest.status(game, g, name)
  for _, seat in ipairs({ 1, 3, 5, 8 }) do assert(view.balances[seat] == 1) end
  reset("serve", nil)
  assert(Session.join(game.session, "Guest only", 1) == 1)
  complete()
  g.CashOutQuest(questButton())
  expectCredit(1)
  expectReceipt(1, "credited")
end

function cases.reconnect()
  local session = remoteParty({ 8, 1, 5, 3 })
  local retained = session.slots[8]
  assert(Session.release(session, 8))
  complete()
  local advance = pauseCashout()
  advance("before status")
  assert(Session.join(session, "Late", 2) == 2)
  advance("in presentation")
  expectReceipt(8, "credited")
  local seat, joined = Session.join(session, "Seat 8")
  assert(seat == 8 and joined == "rejoined" and session.slots[8] == retained and retained.connectionGeneration == 2)
  local credited = expectReceipt(8, "credited")
  credited.resources[resource], credited.status = 99, "stock-credited"
  expectReceipt(8, "credited")
  advance(nil)
  assert(not receipt(2))
  -- Session uses release for ordinary disconnects. A forced replacement at
  -- an existing numeric seat exercises the reservation identity guard.
  assert(Session.drop(session, 5) and Session.join(session, "Replacement", 5) == 5)
  assert(not receipt(5))
  expectCredit(1)
end

function cases.context()
  for _, change in ipairs({
    function() g.CurrentHubRoom = nil end,
    function() g.CurrentHubRoom = { Name = "Hub_Main" } end,
    function() g.SessionState.MapLoads = g.SessionState.MapLoads + 1 end,
  }) do
    remoteParty({ 1 })
    complete()
    g.CheckObjectiveSet = function() coroutine.yield() end
    local cashout = coroutine.create(function() g.CashOutQuest(questButton()) end)
    local ok, err = coroutine.resume(cashout)
    assert(ok, err)
    assert(coroutine.status(cashout) == "suspended")
    change()
    g.CashOutQuest(questButton())
    assert(stockCalls == 1)
    ok, err = coroutine.resume(cashout)
    assert(ok, err)
    assert(g.GameState.QuestStatus[name] == "CashedOut" and not receipt(1))
    expectCredit(1)
  end
  remoteParty({ 1 })
  complete()
  g.CurrentRun.CurrentRoom, g.CurrentHubRoom = { Name = "Hub_Main" }, nil
  g.CashOutQuest(questButton())
  assert(not receipt(1))
  for _, change in ipairs({
    function(button) button.Screen.Components.QuestButton1 = {} end,
    function(button) button.Screen = {} end,
  }) do
    remoteParty({ 1 })
    complete()
    local screen, button = questButton()
    change(button)
    g.CashOutQuest(screen, button)
    assert(not receipt(1))
  end
end

function cases.failures()
  remoteParty({ 1 })
  complete()
  local giftDefinition, debugAssert = g.ResourceData[resource], g.DebugAssert
  g.ResourceData[resource] = nil
  g.DebugAssert = function(args) assert(args.Condition == false and args.Text == "Missing ResourceData for GiftPoints") end
  g.CashOutQuest(questButton())
  g.ResourceData[resource], g.DebugAssert = giftDefinition, debugAssert
  assert(g.GameState.QuestStatus[name] == "CashedOut" and presentations == 1 and not receipt(1))
  expectCredit(0)

  remoteParty({ 1 })
  complete()
  g.PlaySound = function() error("presentation interrupted") end
  local ok, err = pcall(g.CashOutQuest, questButton())
  assert(not ok and err:find("presentation interrupted", 1, true))
  g.PlaySound = noop
  g.CashOutQuest(questButton())
  expectReceipt(1, "stock-credited")
  expectCredit(1)

  remoteParty({ 1 })
  complete()
  g.CheckObjectiveSet = function() error("credit interrupted") end
  ok, err = pcall(g.CashOutQuest, questButton())
  assert(not ok and err:find("credit interrupted", 1, true))
  g.CheckObjectiveSet = noop
  g.CashOutQuest(questButton())
  assert(stockCalls == 1 and presentations == 0 and not receipt(1))
  expectCredit(1)
end

local seed = "SeedMystery"
local outcomes = g.GardenData.Seeds[seed].RandomOutcomes
local function plant(fraction, unlocked)
  g.GameState.LifetimeResourcesGained = unlocked
  g.GameState.Resources[seed] = 1
  local plot = { ObjectId = g.GardenData.PlotOrder[1], TimesUsed = 0 }
  g.GameState.GardenPlots = { [plot.ObjectId] = plot }
  local before = rngCalls
  sample = fraction
  g.GardenPlantSeed({ Args = { PlantTarget = plot } }, { ResourceData = { Name = seed } })
  sample = nil
  assert(g.GetResourceAmount(seed) == 0 and rngCalls == before + 1 and plot.StartingGrowTime == 11)
  return assert(plot.OutcomeKey)
end

function cases.random()
  -- Genuine Crossroads source. The installed planting function and weighted
  -- picker run with explicit samples at the native RNG boundary.
  reset("serve", nil)
  g.AddInputBlock, g.RemoveInputBlock, g.CloseInventoryScreen, g.StopStatusAnimation = noop, noop, noop, noop
  g.SpawnObstacle = function() return 9 end
  g.GardenPlantSeedPresentation = noop
  assert(#outcomes == 8)
  local unlocked, counts = {}, {}
  for _, outcome in ipairs(outcomes) do unlocked[outcome.BonusSeedName] = 1 end
  assert(plant(0.99, {}) == 1)
  for i = 0, 19 do
    local key = plant((i + 0.5) / 20, unlocked)
    counts[key] = (counts[key] or 0) + 1
  end
  for key, expected in ipairs({ 4, 3, 2, 1, 4, 3, 2, 1 }) do
    assert(outcomes[key].Weight == expected and counts[key] == expected)
    local plantName = g.GetFirstKey(outcomes[key].AddResources)
    assert(outcomes[key].AddResources[plantName] == 1)
  end

  -- The test supplies and stores each reservation's sample. Replay in reverse
  -- with one seat offline, then read its cached outcome when it rejoins.
  local gardenSession = Session.new("serve", 8)
  local samples, forward, reverse = {}, {}, {}
  for seat, fraction in pairs({ [1] = 0.025, [3] = 0.975, [5] = 0.525, [8] = 0.025 }) do
    assert(Session.join(gardenSession, "Garden " .. seat, seat) == seat)
    samples[gardenSession.slots[seat]] = fraction
  end
  for _, id in ipairs({ 1, 3, 5, 8 }) do
    local slot = gardenSession.slots[id]
    forward[slot] = plant(samples[slot], unlocked)
  end
  assert(Session.release(gardenSession, 8))
  for _, id in ipairs({ 8, 5, 3, 1 }) do
    local slot = gardenSession.slots[id]
    reverse[slot] = plant(samples[slot], unlocked)
    assert(reverse[slot] == forward[slot])
  end
  assert(reverse[gardenSession.slots[1]] == reverse[gardenSession.slots[8]])
  assert(reverse[gardenSession.slots[1]] ~= reverse[gardenSession.slots[3]])
  local draws = rngCalls
  assert(Session.join(gardenSession, "Garden 8") == 8)
  assert(reverse[gardenSession.slots[8]] == forward[gardenSession.slots[8]] and rngCalls == draws)
end

local function run(case)
  assert(cases[case], "unknown case " .. case)()
  print("ok   stock quest " .. case)
end

if arg[2] then
  run(arg[2])
else
  for _, case in ipairs({ "confirmed", "replay", "pending", "beneficiaries", "reconnect", "context", "failures", "random" }) do
    run(case)
  end
end
