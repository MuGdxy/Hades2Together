-- Run with installed retail scripts and a Hub_Main package created by the public stage CLI.
local scripts, milestone, packageRoot = assert(arg[1]), assert(arg[2]), assert(arg[3])
local recipes = {
  surface_cured = { "WorldUpgradeSurfacePenaltyCure", "MorosGrantsSurfacePenaltyCure01" },
  surface_open = { "WorldUpgradeAltRunDoor", "HecateAboutHermes01" },
  storm_stop = { "WorldUpgradeStormStop", "HecateAboutStormStop01" },
  time_stop = { "WorldUpgradeTimeStop", "ChronosBossWonAgainstHim01" },
}
local selected = assert(recipes[milestone], "Unknown milestone")
local recipe, dialogue = table.unpack(selected)

local function read(path)
  local file = assert(io.open(path, "rb"))
  local text = file:read("*a")
  file:close()
  return (text:gsub("\r\n", "\n"))
end

local function noop() end
local stock = { GameData = {}, ScreenData = {}, GlobalVoiceLines = {}, HeroVoiceLines = {} }
stock._G = stock
setmetatable(stock, { __index = _G })
local sources = {}
local function source(module)
  if not sources[module] then sources[module] = read(scripts .. "/" .. module .. ".lua") end
  return sources[module]
end
local function runChunk(body, name)
  return assert(load(body, "retail " .. name, "t", stock))()
end
local function functions(module, ...)
  for _, name in ipairs({ ... }) do
    local body = assert(source(module):match("(function " .. name .. "%s*%b()%s.-\nend)"), name)
    runChunk(body, name)
  end
end

-- Load untouched recipes and the retail resource order/data, without the unrelated inventory screen.
runChunk(source("WorldUpgradeData"), "WorldUpgradeData")
runChunk(assert(source("ResourceData"):match("^(.-)\nScreenData%.InventoryScreen")), "ResourceData")
local item = assert(stock.WorldUpgradeData[recipe])
local ingredients = {}
local charged = {}
for _, key in ipairs(stock.ResourceDisplayOrderData) do
  if item.Cost[key] then
    assert(not charged[key], "Duplicate resource in stock cauldron order: " .. key)
    charged[key] = true
    ingredients[#ingredients + 1] = key
  end
end
for key in pairs(item.Cost) do
  assert(charged[key], "Not charged by stock cauldron resource order: " .. key)
end

if packageRoot == "--prerequisites" then
  for _, key in ipairs(ingredients) do print(("resource:%s=%d"):format(key, 2 * item.Cost[key])) end
  print("dialogue:" .. dialogue)
  return
end

assert(read(packageRoot .. "/stage-name.txt"):match("^Hub_Main%s*$"))
local bootstrap = assert(read(packageRoot .. "/Content/Scripts/RoomLogic.lua")
  :match("(local stagePrerequisitesApplied = false.-)\nlocal stageInitialized"))

-- Presentation, engine callbacks, and unrelated systems are test doubles. All
-- purchase, affordability, spend, and upgrade functions are installed Lua.
for name in ([[
  Import Flash PlaySound DoRumble PlayVoiceLines CreateAnimation SetAnimation SetAlpha Move
  CreateTextBox CreateTextBoxWithScreenFormat Destroy DestroyTextBox Attach AttachLua
  SetInteractProperty ModifyTextBox AddInputBlock RemoveInputBlock GenericMouseOverPresentation
  AddResourceCostDisplay CheckQuestStatus CheckProgressAchievements ResourceSpendPresentation
  AltAspectRatioFramesHide FreezePlayerUnit UnfreezePlayerUnit PanCamera FocusCamera ShakeScreen
  AdjustFullscreenBloom AdjustColorGrading NotifyOnAnimationTimeRemaining CauldronCastingPresentation
  DisplayInfoBanner ShowCombatUI GhostAdminScreenClosedPresentation StopFlashing StartFlashing
  killWaitUntilThreads UseableOn UseableOff DebugPrint RemoveStoreItemPin wait
]]):gmatch("%S+") do stock[name] = noop end
stock.Color = {}
stock.GetConfigOptionValue = function() return false end
stock.IsScreenOpen = function() return true end
stock.IsInputAllowed = stock.IsScreenOpen
stock.IsUseable = stock.IsScreenOpen
stock.HasStoreItemPin = function() return false end
stock.DebugAssert = function(args) assert(args.Condition, args.Text) end
stock.round = function(n) return math.floor(n + 0.5) end
stock.thread = function(fn, ...) return fn(...) end
stock.OverwriteTableKeys = function(dest, src) for k, v in pairs(src) do dest[k] = v end end
stock.UIData = { PinIconListOffsetY = 0 }
stock.ScreenCenterNativeOffsetX, stock.ScreenCenterNativeOffsetY = 0, 0
stock.ScreenCenterX, stock.ScreenCenterY, stock.ScreenScaleX, stock.ScreenScaleY = 0, 0, 1, 1
stock.ActiveScreens, stock.NotifyResultsTable = {}, {}
local nextId = 0
stock.CreateScreenComponent = function()
  nextId = nextId + 1
  return { Id = nextId }
end
stock.CloseScreen = function(_, _, screen) screen.KeepOpen = false end
stock.OnScreenCloseStarted = function(screen) screen.Closing = true end
stock.OnScreenCloseFinished = noop
stock.GetAllIds = function() return {} end

functions("UtilityLogic", "IsEmpty", "CombineTables", "ContainsAnyKey", "DeepCopyTable", "ShallowCopyTable", "Lerp")
functions("RequirementsLogic", "IsGameStateEligible", "RequiredConfigOptions")
functions("ResourceLogic", "GetResourceAmount", "HasResource", "HasResources", "SpendResource")
functions("EventLogic", "CallFunctionName")
functions("RunData", "ProcessDataInheritance", "DeepInheritData")
runChunk(assert(source("RunData"):match("local (inheritanceIgnores%s*=%s*%b{})")), "inheritanceIgnores")
item.Name = recipe
stock.ProcessDataInheritance(item, stock.WorldUpgradeData)
runChunk(source("GhostAdminData"), "GhostAdminData")
runChunk(source("GhostAdminData_Items"), "GhostAdminData_Items")
functions("GhostAdminLogic", "GhostAdminAllowViewItem", "GhostAdminDisplayCategory", "GhostAdminUpdateVisibility",
  "CloseGhostAdminScreen", "HandleGhostAdminPurchase", "DoGhostAdminPurchase", "AddWorldUpgrade")
functions("GhostAdminPresentation", "GhostAdminScreenRevealNewItemsPresentation", "MouseOverGhostAdminItem",
  "UpdateGhostAdminInteractionText", "GhostAdminUpdateScrollbarPresentation", "GhostAdminItemPurchasedPresentation",
  "PreActivateCriticalItemBackgroundPresentation", "PreActivateCriticalItemPresentation", "CauldronSceneSetup",
  "CauldronResourceSpendPresentation", "CauldronIncantationPresentation", "PostIncantationPresentationUnlockText",
  "PostActivateCriticalItemPresentation")
functions("UIPresentation", "ScreenCantAffordPresentation")
functions("UILogic", "HandleScreenInput", "GetComponentById")
functions("CosmeticsLogic", "ActivateConditionalItem")
functions("HubPresentation", "UnblockHubExitForNarrative")

local nativeScreen = stock.ScreenData.GhostAdmin
local category
for _, candidate in ipairs(nativeScreen.ItemCategories) do
  for _, name in ipairs(candidate) do if name == recipe then category = candidate end end
end
assert(category, "Recipe not in the installed Ghost Admin menu")

local curseEvent
if milestone == "surface_cured" then
  local encounter = assert(source("EncounterData_Opening"):match("OpeningGeneratedN%s*=%s*(%b{})"))
  local events = runChunk("return " .. assert(encounter:match("UnthreadedEvents%s*=%s*(%b{})")), "OpeningGeneratedN events")
  for _, event in ipairs(events) do
    if event.FunctionName == "AddTraitToHeroSource" and event.Args.TraitName == "SurfacePenalty" then
      curseEvent = event
    end
  end
  assert(curseEvent, "Missing installed surface penalty event")
end

local function fresh()
  stock.GameState = {
    Resources = {}, LifetimeResourcesGained = {}, LifetimeResourcesSpent = {}, TextLinesRecord = {},
    WorldUpgrades = {}, WorldUpgradesAdded = {}, WorldUpgradesViewed = {}, WorldUpgradesRevealed = {},
    StoryResetCount = 0, CookStatus = {},
  }
  stock.CurrentRun = { Hero = { ObjectId = 1 }, ScreenViewRecord = {}, ViewableWorldUpgrades = {},
    ResourcesSpent = {}, WorldUpgradesAdded = {}, WorldUpgradesAffordable = {}, WorldUpgradesRevealed = {},
    WorldUpgradesViewed = {},
  }
  stock.SessionMapState = { CauldronBackgroundIllustration = { Id = 2 }, RequirementChecksThisFrame = 0 }
  stock.MapState = { ActiveObstacles = { [391697] = { BlockedByNarrative = true } } }
  stock.TextLinesCache = { [dialogue] = {} }
  stock.EnemyData, stock.ObstacleData, stock.ConsumableData = {}, {}, {}
  local apply = assert(load(bootstrap .. "\nreturn applyStagePrerequisites", "Hub_Main bootstrap", "t", stock))()
  apply()
  local state = stock.GameState
  assert(#state.H2TStagePrerequisites == #ingredients + 1, "Package contains unrelated prerequisites")
  assert(state.TextLinesRecord[dialogue] == true)
  assert(next(state.WorldUpgrades) == nil and next(state.WorldUpgradesAdded) == nil)
  for _, key in ipairs(ingredients) do
    assert(stock.GetResourceAmount(key) == 2 * item.Cost[key], "Incorrect starting wallet: " .. key)
  end
  return state, apply
end

local function openRecipe()
  local screen = stock.DeepCopyTable(nativeScreen)
  screen.Name = "GhostAdmin"
  screen.OpenedFrom = { ObjectId = 558175 }
  screen.Components = {}
  for _, name in ipairs({ "CategoryTitleText", "Scrollbar", "ScrollbarSlider", "ScrollUp", "ScrollDown",
    "SelectButton", "PinButton", "InfoBoxBacking", "InfoBoxDescription", "InfoBoxFlavor", "ResourceCostBacking" }) do
    screen.Components[name] = stock.CreateScreenComponent()
  end
  screen.ActiveCategoryIndex, screen.ScrollOffset, screen.ButtonIds = 0, 0, {}
  -- Only this recipe is displayed. Stock category policy and component generation still run.
  screen.ItemCategories = { { recipe, Name = category.Name, OneRevealPerRun = category.OneRevealPerRun } }
  stock.GhostAdminDisplayCategory(screen, { CategoryIndex = 1, IconShiftRequests = {} })
  return screen, screen.Components[recipe .. "Button"]
end

local function press(screen, button, offered)
  stock.SessionMapState.CauldronBackgroundIllustration = { Id = 2 }
  local registered
  stock.NotifyOnInteractOrControlPressed = function(args)
    registered = false
    for _, id in ipairs(args.Ids) do if id == button.Id then registered = true end end
    stock.NotifyResultsTable[args.Notify] = button.Id
  end
  stock.waitUntil = function(notify)
    if notify == "ScreenInputGhostAdmin" then screen.KeepOpen = false end
  end
  stock.HandleScreenInput(screen)
  assert(registered == offered, "Unexpected input registration")
end

local function wallet()
  local balances = {}
  for _, key in ipairs(ingredients) do balances[key] = stock.GetResourceAmount(key) end
  return balances
end

local state = fresh()
state.TextLinesRecord[dialogue] = nil
local _, lockedButton = openRecipe()
assert(not lockedButton, "Recipe appeared without the prerequisite dialogue")
print("check=prerequisite-required offered=false dialogue=" .. dialogue)
if milestone == "time_stop" then
  state = fresh()
  state.LifetimeResourcesGained.MixerIBoss = nil
  local _, noLifetimeButton = openRecipe()
  assert(not noLifetimeButton, "Time Stop appeared without any lifetime Zodiac Sand")
  print("check=lifetime-zodiac-sand-required offered=false")
end

for _, shortage in ipairs(ingredients) do
  state = fresh()
  state.Resources[shortage] = item.Cost[shortage] - 1
  local screen, button = openRecipe()
  assert(button and not stock.HasResources(item.Cost))
  stock.MouseOverGhostAdminItem(button)
  press(screen, button, true)
  assert(next(state.WorldUpgrades) == nil and next(state.WorldUpgradesAdded) == nil and
    next(state.LifetimeResourcesSpent) == nil and next(stock.CurrentRun.ResourcesSpent) == nil and
    state.LastGhostAdminPurchase == nil)
  for _, key in ipairs(ingredients) do
    local before = key == shortage and item.Cost[key] - 1 or 2 * item.Cost[key]
    assert(stock.GetResourceAmount(key) == before, "Partial debit on rejected purchase")
  end
  print(("check=shortage-rejected ingredient=%s available=%d required=%d spent=0 upgrade=false"):format(
    shortage, state.Resources[shortage], item.Cost[shortage]))
end

local reseed
state, reseed = fresh()
local screen, button = openRecipe()
assert(button and stock.HasResources(item.Cost) and not button.Purchased)
local before = wallet()
if curseEvent then
  assert(stock.IsGameStateEligible(curseEvent, curseEvent.GameStateRequirements))
end
stock.MouseOverGhostAdminItem(button)
press(screen, button, true)
local after = wallet()
assert(screen.Closing and state.LastGhostAdminPurchase == recipe)
assert(state.WorldUpgrades[recipe] == true and state.WorldUpgradesAdded[recipe] == true and
  stock.CurrentRun.WorldUpgradesAdded[recipe] == true)
print("check=upgrade-record before=false owned=true lifetimeAdded=true runAdded=true")
if curseEvent then
  assert(not stock.IsGameStateEligible(curseEvent, curseEvent.GameStateRequirements))
  print("check=OpeningGeneratedN.SurfacePenalty eligibleBefore=true eligibleAfter=false")
end
if milestone == "time_stop" then
  assert(not stock.MapState.ActiveObstacles[391697].BlockedByNarrative)
  print("check=UnblockHubExitForNarrative blockedBefore=true blockedAfter=false")
end

-- The remaining wallet could fund a second purchase. Reopen the menu and drive
-- the stock input dispatcher with the purchased item ID anyway.
reseed()
assert(stock.HasResources(item.Cost))
local reopened, purchased = openRecipe()
assert(purchased and purchased.Purchased and purchased.OnPressedFunctionName == nil)
press(reopened, purchased, false)
for _, key in ipairs(ingredients) do
  local cost = item.Cost[key]
  assert(before[key] - after[key] == cost and stock.GetResourceAmount(key) == after[key] and
    state.LifetimeResourcesSpent[key] == cost and
    stock.CurrentRun.ResourcesSpent[key] == cost)
  print(("settlement resource=%s before=%d cost=%d after=%d lifetimeSpent=%d runSpent=%d afterRepeat=%d"):format(
    key, before[key], cost, after[key], state.LifetimeResourcesSpent[key],
    stock.CurrentRun.ResourcesSpent[key], stock.GetResourceAmount(key)))
end
print("check=reopen-purchased repeatRegistered=false affordable=true chargeCount=1")
local restart = fresh()
assert(not restart.WorldUpgradesAdded[recipe] and stock.HasResources(item.Cost))
print("check=same-package-new-initialization owned=false affordable=true")
print(("milestoneEvidence=%s source=installed-script scope=%s outcome=verified"):format(milestone, recipe))
