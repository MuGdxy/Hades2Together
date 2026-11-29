local Session = import("protocol/session.lua")
local GuestInput = import("hack/guest_input.lua")
local StockQuest = {}

local ledgerKey = "H2TStockQuestCashouts"
local hooks = {
  CashOutQuest = "ObserveQuestCashOut",
  AddResource = "ObserveQuestResource",
  CallFunctionName = "ObserveQuestCallback",
  QuestCashedOutPresentation = "ObserveQuestPresentation",
  OnScreenOpened = "ObserveQuestScreenOpened",
}
local wallet
local function getWallet()
  if wallet == nil then
    -- A candidate can load while the wallet module is being installed. The
    -- active runtime will fail closed on a shared cashout until both are loaded.
    local ok, module = pcall(import, "hack/hub_wallet.lua")
    wallet = ok and module or false
  end
  return wallet
end

local function authority(game)
  return game.session and Session.isAuthority(game.session)
end

local function fixedReward(data)
  return type(data.RewardResourceName) == "string" and data.RewardResourceName:match("^[%w_]+$")
    and type(data.RewardResourceAmount) == "number" and data.RewardResourceAmount > 0
    and data.RewardResourceAmount <= 9007199254740991 and data.RewardResourceAmount % 1 == 0
end

local catalog
local function quests(g)
  if catalog and catalog.data == g.QuestData and catalog.order == g.QuestOrderData then return catalog end
  local byName, names = {}, {}
  local function add(name, data)
    if not byName[name] then
      byName[name] = data
      names[#names + 1] = name
    end
  end
  for _, name in ipairs(g.QuestOrderData or {}) do
    local data = g.QuestData and g.QuestData[name]
    if data and fixedReward(data) then
      add(name, data)
      -- The retail Fates setup can present the same definition under another
      -- Name. CashOutQuest keys both its guard and the stock transition by Name.
      for _, event in ipairs(data.SetupEvents or {}) do
        if event.FunctionName == "OverwriteSelf" and event.Args and event.Args.Name then
          add(event.Args.Name, data)
        end
      end
    end
  end
  table.sort(names)
  catalog = { data = g.QuestData, order = g.QuestOrderData, byName = byName, names = names }
  return catalog
end

local function scope(game, g)
  local room, run, state = g.CurrentHubRoom, g.CurrentRun, g.GameState
  if not authority(game) or not room or room.Name ~= "Hub_Main" or room.Leaving
    or game.enterRequest or not run or not state or not state.QuestStatus
    or not g.SessionState or not g.SessionMapState
    or game:ActiveRoom(g) ~= room then return end
  return { session = game.session, state = state, run = run, room = room,
    generation = g.SessionState.MapLoads, map = g.SessionMapState }
end

local function current(game, g, world)
  return game.session == world.session and g.GameState == world.state and g.CurrentRun == world.run
    and g.CurrentHubRoom == world.room and not world.room.Leaving and not game.enterRequest
    and g.SessionMapState == world.map and g.SessionState and g.SessionState.MapLoads == world.generation
end

local function questScreen(g)
  local screen = g.ScreenAnchors and g.ScreenAnchors.QuestLogScreen
  if screen and screen.Name == "QuestLog" and g.ActiveScreens and g.ActiveScreens.QuestLog == screen
    and screen.KeepOpen and screen.Components then return screen end
end

local function buttonQuest(g, screen, button)
  if not button or button.Screen ~= screen or type(button.Index) ~= "number"
    or button.OnPressedFunctionName ~= "CashOutQuest"
    or screen.Components["QuestButton" .. button.Index] ~= button then return end
  local data = button.Data
  local definition = data and quests(g).byName[data.Name]
  -- OpenQuestLogScreen uses shallow copies for some SetupEvents quests.
  if definition and data.RewardResourceName == definition.RewardResourceName
    and data.RewardResourceAmount == definition.RewardResourceAmount then return data.Name end
end

local function occurrence(g, quest)
  local count = g.GameState and g.GameState.StoryResetCount
  if type(count) == "number" and count > 0 and count % 1 == 0 then
    for _, resetQuest in ipairs(g.StoryResetData and g.StoryResetData.Quests or {}) do
      if resetQuest == quest then return quest .. ":reset:" .. string.format("%.0f", count) end
    end
  end
  return quest
end

local function readEntry(state, key)
  return state and state[ledgerKey] and state[ledgerKey][key]
end

local function writeEntry(state, key, entry)
  state[ledgerKey] = state[ledgerKey] or {}
  state[ledgerKey][key] = entry
end

local function eventId(key)
  return "quest:" .. key
end

local function reconcile(game, g, key, entry)
  local store = getWallet()
  if not store then return end
  local outcomes = {}
  for seat in pairs(entry.captured.members) do outcomes[seat] = { [entry.resource] = entry.amount } end
  local ok, receipts, reason = pcall(store.settle, game, g, entry.captured, eventId(key), outcomes)
  if ok and receipts then
    entry.phase, entry.captured, entry.reason = "settled", nil, nil
  else
    entry.reason = (ok and reason) or "wallet-settlement-error"
  end
end

local function attemptOnThisThread(game)
  local attempt = game.stockQuestPending
  if attempt and attempt.thread == coroutine.running() then return attempt end
end

local function currentAttempt(game, g, attempt)
  return current(game, g, attempt.world) and attempt.key == occurrence(g, attempt.quest)
end

local function balances(world, resource)
  local state = world.state
  return state.Resources[resource] or 0, state.LifetimeResourcesGained[resource] or 0,
    world.run.ResourcesGained[resource] or 0
end

local function observeGrant(attempt)
  local grant, entry = attempt.grant, attempt.entry
  local walletBefore, lifetimeBefore, gainedBefore = grant.wallet, grant.lifetime, grant.gained
  local walletNow, lifetimeNow, gainedNow = balances(attempt.world, entry.resource)
  local amount = entry.amount
  if not grant.interleaved and walletNow == walletBefore + amount and lifetimeNow == lifetimeBefore + amount
    and gainedNow == gainedBefore + amount then
    entry.phase = "stock-granted"
    writeEntry(attempt.world.state, attempt.key, entry)
  elseif walletNow ~= walletBefore or lifetimeNow ~= lifetimeBefore or gainedNow ~= gainedBefore then
    entry.phase = "unverified"
    writeEntry(attempt.world.state, attempt.key, entry)
  end
end

function StockQuest.onCashOut(game, g, original, screen, button, ...)
  if not authority(game) or not screen or questScreen(g) ~= screen then return original(screen, button, ...) end
  local quest = buttonQuest(g, screen, button)
  if not quest then return original(screen, button, ...) end
  local world = scope(game, g)
  if not world then return end
  local key = occurrence(g, quest)
  if game.stockQuestPending or readEntry(world.state, key)
    or world.state.QuestStatus[quest] == "CashedOut" then return end

  local store = getWallet()
  local captured, reason
  if store then captured, reason = store.capture(game, g) end
  if not captured then
    game.stockQuestFailure = { key = key, state = world.state, screen = screen,
      reason = reason or "wallet-unavailable" }
    return
  end

  local entry = { resource = button.Data.RewardResourceName, amount = button.Data.RewardResourceAmount,
    captured = captured }
  local attempt = { thread = coroutine.running(), world = world, quest = quest, key = key,
    entry = entry, screen = screen, button = button }
  game.stockQuestFailure = nil
  game.stockQuestPending = attempt

  local results = table.pack(pcall(original, screen, button, ...))
  if game.stockQuestPending == attempt then game.stockQuestPending = nil end
  if not results[1] then error(results[2], 0) end
  return table.unpack(results, 2, results.n)
end

-- This is the direct AddResource in retail CashOutQuest, on its coroutine,
-- after stock disabled the observed button. The stock caller owns the grant.
function StockQuest.onAddResource(game, g, original, ...)
  local name, amount, source, args = ...
  local attempt = game.stockQuestPending
  if not attempt then return original(...) end
  if attempt.grant and attempt.grant.args and name == attempt.entry.resource then
    attempt.grant.interleaved = true
  end
  if attempt.thread ~= coroutine.running() or attempt.grant or not currentAttempt(game, g, attempt)
    or name ~= attempt.entry.resource or amount ~= attempt.entry.amount or source ~= "Quest"
    or type(args) ~= "table" or args.SkipVoiceLines ~= true or args.NoLifetimeEffect
    or attempt.button.OnPressedFunctionName ~= nil then return original(...) end

  local before, lifetime, gained = balances(attempt.world, name)
  local data = g.ResourceData and g.ResourceData[name]
  local grant = { wallet = before, lifetime = lifetime, gained = gained, args = args,
    callback = data and data.OnAddedFunctionName }
  attempt.grant = grant

  local results = table.pack(pcall(original, ...))
  grant.args = nil
  grant.returned = results[1]
  if currentAttempt(game, g, attempt) and not attempt.entry.phase then
    if data and not grant.callback then
      -- Callback-free retail resources only do bookkeeping and schedule
      -- objective/UI work. A resource callback is captured earlier, below.
      observeGrant(attempt)
    else
      local walletNow, lifetimeNow, gainedNow = balances(attempt.world, name)
      if walletNow ~= before or lifetimeNow ~= lifetime or gainedNow ~= gained then
        attempt.entry.phase = "unverified"
        writeEntry(attempt.world.state, attempt.key, attempt.entry)
      end
    end
  end
  if not results[1] then error(results[2], 0) end
  return table.unpack(results, 2, results.n)
end

-- Retail AddResource updates all three counters before calling the optional
-- OnAddedFunctionName. Inspect the exact args before that callback can do work.
function StockQuest.onCallback(game, g, original, ...)
  local callback, name, amount, source, args = ...
  local attempt = attemptOnThisThread(game)
  local grant = attempt and attempt.grant
  if grant and grant.args and grant.args == args and grant.callback == callback
    and name == attempt.entry.resource and amount == attempt.entry.amount and source == "Quest"
    and not attempt.entry.phase and currentAttempt(game, g, attempt) then
    observeGrant(attempt)
  end
  return original(...)
end

-- The next synchronous call from CashOutQuest occurs after its CashedOut write,
-- including before any quest interstitial. Pending wallet work is save-safe.
function StockQuest.onPresentation(game, g, original, screen, button, ...)
  local attempt = attemptOnThisThread(game)
  if attempt and attempt.screen == screen and attempt.button == button
    and currentAttempt(game, g, attempt) and attempt.world.state.QuestStatus[attempt.quest] == "CashedOut" then
    if attempt.entry.phase == "stock-granted" and attempt.grant.returned then
      attempt.entry.phase = "pending-wallet"
      reconcile(game, g, attempt.key, attempt.entry)
    elseif not attempt.entry.phase then
      attempt.entry.phase = "unverified"
      writeEntry(attempt.world.state, attempt.key, attempt.entry)
    end
  end
  return original(screen, button, ...)
end

function StockQuest.onScreenOpened(game, g, original, screen, ...)
  local request = game.stockQuestRequest
  if request and request.openThread == coroutine.running() and screen and screen.Name == "QuestLog"
    and g.ScreenAnchors and g.ScreenAnchors.QuestLogScreen == screen then
    request.openedScreen = screen
  end
  return original(screen, ...)
end

function StockQuest.install(game, g)
  if not authority(game) then return end
  local installed = game.stockQuestHooks or {}
  for name in pairs(hooks) do
    if not installed[name] and type(g[name]) ~= "function" then return end
  end
  game.stockQuestHooks = installed
  for name, method in pairs(hooks) do
    -- Later wrappers can delegate to our callback. Installing an outer copy
    -- would observe the same stock cashout or AddResource twice.
    if not installed[name] then
      local original, observe = g[name], method
      installed[name] = function(...) return game[observe](game, g, original, ...) end
      g[name] = installed[name]
    end
  end
end

local function readReceipts(game, g, quest, entry)
  local receipts = {}
  local store = getWallet()
  if store and entry and entry.phase == "settled" and g.GameState.QuestStatus[quest] == "CashedOut" then
    for seat in pairs(game.session.slots) do
      receipts[seat] = store.receipt(game, g, seat, eventId(occurrence(g, quest)))
    end
  end
  return receipts
end

local function readBalances(game, g, resource)
  local values = {}
  local store = getWallet()
  if store then
    for seat in pairs(game.session.slots) do values[seat] = store.balance(game, g, seat, resource) end
  end
  return values
end

local logRequirements = { NamedRequirements = { "QuestLogUnlocked" } }
local needsStockScreen = "eligibility-checked-by-stock-screen"

local function questRequirements(g, data)
  if not g.IsGameStateEligible(data, data.UnlockGameStateRequirements) then return "quest-locked" end
  if not g.IsGameStateEligible(data, data.CompleteGameStateRequirements) then return "quest-requirements-unmet" end
end

local function payableButton(g, screen, quest)
  for index = 1, screen.NumItems or 0 do
    local button = screen.Components["QuestButton" .. index]
    if buttonQuest(g, screen, button) == quest and not questRequirements(g, button.Data) then return button end
  end
end

local function readiness(g, definition, quest, screen)
  if not g.IsGameStateEligible(nil, logRequirements) then return "quest-log-locked" end
  if definition.SetupEvents then
    if not screen then return needsStockScreen end
    if not payableButton(g, screen, quest) then return "stock-cashout-button-unavailable" end
  else
    return questRequirements(g, definition)
  end
end

local function stockStatus(g, quest)
  local state = g.GameState
  return state and state.QuestStatus and state.QuestStatus[quest] or "Locked"
end

local function activeRequest(request)
  return request and (request.phase == "scheduled" or request.phase == "running")
end

local function fail(g, request, reason)
  request.phase, request.reason = "failed", reason
  if g.GameState == request.world.state and g.SessionMapState == request.world.map then
    local definition = quests(g).byName[request.quest]
    request.failureStatus = stockStatus(g, request.quest)
    request.failureReady = definition and readiness(g, definition, request.quest, questScreen(g)) == nil
  end
end

function StockQuest.status(game, g, quest, skipBalances)
  local view = { quest = quest, status = stockStatus(g, quest), state = "unavailable", receipts = {}, balances = {} }
  local definition = quests(g).byName[quest]
  if not authority(game) or not definition then
    view.reason = "unsupported-quest"
    return view
  end
  local key = occurrence(g, quest)
  local entry = readEntry(g.GameState, key)
  view.resource = entry and entry.resource or definition.RewardResourceName
  view.amount = entry and entry.amount or definition.RewardResourceAmount
  if not skipBalances and g.GameState and g.GameState.Resources then view.balances = readBalances(game, g, view.resource) end
  if entry then view.receipts = readReceipts(game, g, quest, entry) end

  local request = game.stockQuestRequest
  if request and (request.key ~= key or not currentAttempt(game, g, request)) then request = nil end
  if request then view.request = request.id end
  local failure, pending = game.stockQuestFailure, game.stockQuestPending
  if entry and entry.phase == "settled" then
    if view.status == "CashedOut" then
      view.state = "settled"
    else
      view.state, view.reason = "failed", "stock-status-mismatch"
    end
  elseif entry and entry.phase == "pending-wallet" then
    view.state, view.reason = "running", entry.reason or "wallet-settlement-pending"
  elseif pending and pending.key == key and currentAttempt(game, g, pending) then
    view.state = "running"
  elseif entry then
    view.state, view.reason = "failed", "stock-grant-without-confirmed-settlement"
  elseif view.status == "CashedOut" then
    view.state = "already-cashed-out"
  elseif activeRequest(request) then
    view.state, view.reason = request.phase, request.reason
  elseif not scope(game, g) then
    view.reason = "crossroads-unavailable"
  else
    local screen = questScreen(g)
    view.reason = readiness(g, definition, quest, screen)
    local ready = view.reason == nil
    if request and request.phase == "failed" and request.failureStatus == view.status
      and request.failureReady == ready then
      view.state, view.reason = "failed", request.reason
    elseif failure and failure.key == key and failure.state == g.GameState
      and failure.screen == screen and ready then
      view.state, view.reason = "failed", failure.reason
    elseif ready then
      view.state = "available"
    end
  end
  return view
end

function StockQuest.stageStatuses(game, g)
  local statuses = {}
  for _, quest in ipairs(quests(g).names) do statuses[#statuses + 1] = StockQuest.status(game, g, quest, true) end
  return statuses
end

local function isolated(g)
  return config and (config.stageName == "QuestUnlockMoros" or config.stageName == "Hub_Main")
    and g.GetConfigOptionValue({ Name = "AllowSaveLoad" }) == false
end

local function logObstacle(g, requireUsable)
  local obstacles = g.MapState and g.MapState.ActiveObstacles
  local obstacle = obstacles and obstacles[560662] -- retail Hub_Main Fated List
  if obstacle and obstacle.Name == "QuestLog" and obstacle.OnUsedFunctionName == "UseQuestLog"
    and obstacle.ObjectId == 560662
    and g.IdExists({ Id = obstacle.ObjectId }) == true
    and (not obstacle.UnuseableWhenDead or not obstacle.IsDead)
    and g.IsGameStateEligible(obstacle, obstacle.OnUsedGameStateRequirements)
    and (not requireUsable or g.IsUseable({ Id = obstacle.ObjectId }) == true) then return obstacle end
end

local function seatActor(game, world, seat)
  if seat == game.hostSeat then
    local hero = world.run.Hero
    if hero and game:BindHero(seat) == hero.ObjectId then return hero end
    return
  end
  local state = GuestInput.states(game)[seat]
  if state and state.session == game.session and state.slot == game.session.slots[seat] then
    local actor = game:BoundGuestUnit(seat)
    if actor and not actor.IsDead then return actor end
  end
end

local function memberFailure(game, g, world, member, requireUsable)
  local slot = game.session.slots[member.seat]
  if slot ~= member.slot or not slot.connected or slot.connectionGeneration ~= member.generation then
    return "quest-connection-changed"
  end
  local load = game:LoadedRoom(world.room)
  if not load or load.id ~= member.roomId then return "stale-crossroads-room" end
  local actor = seatActor(game, world, member.seat)
  if not actor or actor ~= member.actor or actor.ObjectId ~= member.actorId
    or g.IdExists({ Id = member.actorId }) ~= true or g.IsAlive({ Id = member.actorId }) ~= true then
    return "live-quest-actor-required"
  end
  local obstacle = logObstacle(g, requireUsable)
  if not obstacle or obstacle ~= member.obstacle then return "quest-log-unavailable" end
  local distance = g.GetDistance({ Id = member.actorId, DestinationId = obstacle.ObjectId })
  local reach = obstacle.InteractDistance
  if type(reach) ~= "number" or reach <= 0 or reach == math.huge or type(distance) ~= "number"
    or not (distance >= 0 and distance <= reach) then return "quest-log-out-of-range" end
  if g.PlayingTextLines then return "other-screen-or-input-blocked" end
end

local function submit(game, g, quest, world, member)
  local definition = quests(g).byName[quest]
  if not definition then return nil, "unsupported-quest" end
  local key = occurrence(g, quest)
  if stockStatus(g, quest) == "CashedOut" then return nil, "already-cashed-out" end
  if readEntry(world.state, key) then return nil, "prior-stock-grant-unconfirmed" end
  local prior = game.stockQuestRequest
  if game.stockQuestPending or activeRequest(prior)
    or (prior and prior.openThread and current(game, g, prior.world)) then return nil, "cashout-in-progress" end
  if not game.stockQuestHooks or not game.stockQuestHooks.OnScreenOpened or not getWallet() then
    return nil, "cashout-hooks-unavailable"
  end
  local screen = questScreen(g)
  local reason = readiness(g, definition, quest, screen)
  if reason and reason ~= needsStockScreen then return nil, reason end
  if screen and member then return nil, "other-screen-or-input-blocked" end
  local obstacle
  if not screen then
    if next(g.ActiveScreens) or not g.IsInputAllowed({}) then return nil, "other-screen-or-input-blocked" end
    obstacle = member and member.obstacle or logObstacle(g, true)
    if not obstacle then return nil, "quest-log-unavailable" end
  end

  local id = (prior and prior.id or 0) + 1
  local request = { id = id, quest = quest, key = key, world = world, phase = "scheduled", screen = screen,
    member = member, startedAt = g.GetTime({}) }
  game.stockQuestFailure = nil
  game.stockQuestRequest = request
  if obstacle then
    local scheduled = pcall(g.thread, function()
      if not activeRequest(request) then return end
      if not currentAttempt(game, g, request) or (not member and not isolated(g)) then
        return fail(g, request, "crossroads-changed")
      end
      if next(g.ActiveScreens) or not g.IsInputAllowed({}) then return fail(g, request, "other-screen-or-input-blocked") end
      if member then
        local failure = memberFailure(game, g, world, member, true)
        if failure then return fail(g, request, failure) end
      elseif logObstacle(g, true) ~= obstacle then
        return fail(g, request, "quest-log-unavailable")
      end
      request.openThread = coroutine.running()
      local ok = pcall(g.UseQuestLog, obstacle)
      request.openThread = nil
      if not ok and activeRequest(request) then fail(g, request, "stock-quest-log-failed") end
    end)
    if not scheduled then fail(g, request, "stock-scheduler-failed") end
  end
  return id
end

function StockQuest.submit(game, g, quest)
  if not authority(game) or not isolated(g) then return nil, "isolated-crossroads-required" end
  local world = scope(game, g)
  if not world then return nil, "crossroads-unavailable" end
  return submit(game, g, quest, world)
end

function StockQuest.claim(game, g, seat, quest, roomId)
  local world = scope(game, g)
  if not world then return nil, "crossroads-unavailable" end
  local load = game:LoadedRoom(world.room)
  if type(roomId) ~= "number" or not load or load.id ~= roomId then return nil, "stale-crossroads-room" end
  if not Session.validSeat(seat, Session.capacity(game.session)) then return nil, "invalid-quest-seat" end
  local slot = game.session.slots[seat]
  if not slot or not slot.connected then return nil, "quest-connection-changed" end
  local actor = seatActor(game, world, seat)
  if not actor or type(actor.ObjectId) ~= "number" or actor.ObjectId <= 0 then return nil, "live-quest-actor-required" end
  local member = { seat = seat, slot = slot, generation = slot.connectionGeneration, roomId = roomId,
    actor = actor, actorId = actor.ObjectId, obstacle = logObstacle(g, true) }
  local failure = memberFailure(game, g, world, member, true)
  if failure then return nil, failure end
  return submit(game, g, quest, world, member)
end

local function selectButton(g, screen, quest)
  local button = payableButton(g, screen, quest)
  if not button then return end
  local page = math.floor((button.Index - 1) / screen.ItemsPerPage) * screen.ItemsPerPage
  if screen.ScrollOffset ~= page then
    screen.ScrollOffset = page
    g.QuestLogUpdateVisibility(screen)
    return nil, true
  end
  if g.IsUseable({ Id = button.Id }) then return button.Id end
end

local function inputEvent(g, screen)
  local input = "ScreenInput" .. screen.Name
  if not g.HasWaitUntil(input) or not g.IsInputAllowed({}) then return end
  for _, other in pairs(g.ActiveScreens) do
    if other ~= screen and other.IgnoreOtherScreenInput then return end
  end
  return input
end

local function dispatchButton(g, input, id)
  -- HandleScreenInput checks the live component and usability before invoking it.
  g.CancelNotify({ Name = input })
  g.NotifyResultsTable[input] = id
  g.notifyExistingWaiters(input)
end

local function updateRequest(game, g, request)
  if not activeRequest(request) then return end
  if not currentAttempt(game, g, request) or (not request.member and not isolated(g)) then
    return fail(g, request, "crossroads-changed")
  end
  local entry = readEntry(g.GameState, request.key)
  if entry and (entry.phase == "settled" or entry.phase == "pending-wallet") then
    request.phase = "stock-confirmed"
    return
  end
  if game.stockQuestPending then return end
  if request.phase == "running" then
    local failure = game.stockQuestFailure
    return fail(g, request, failure and failure.key == request.key and failure.reason or "stock-cashout-unconfirmed")
  end
  if stockStatus(g, request.quest) == "CashedOut" then return fail(g, request, "already-cashed-out") end
  if g.GetTime({}) - request.startedAt > 10 then return fail(g, request, "stock-screen-not-ready") end
  if request.member then
    -- This request already required a usable obstacle to open the list.
    -- UseQuestLog itself disables it while its stock screen is open.
    local failure = memberFailure(game, g, request.world, request.member, not request.openThread)
    if failure then return fail(g, request, failure) end
  end
  local screen = questScreen(g)
  if request.screen and request.screen ~= screen then return fail(g, request, "stock-screen-closed") end
  if not screen then return end
  if not request.screen and request.openedScreen ~= screen then return fail(g, request, "stock-screen-changed") end
  request.screen = screen
  local input = inputEvent(g, screen)
  if not input then return end
  if not g.IsGameStateEligible(nil, logRequirements) then return fail(g, request, "quest-log-locked") end
  local id, scrolled = selectButton(g, screen, request.quest)
  if scrolled then return end
  if not id then return fail(g, request, "stock-cashout-button-unavailable") end
  request.phase = "running"
  dispatchButton(g, input, id)
end

local function closeOwnedScreen(game, g, request)
  if not request or activeRequest(request) or not request.openedScreen
    or not current(game, g, request.world) then return end
  local screen = questScreen(g)
  if screen ~= request.openedScreen or request.closing then return end
  for _, other in pairs(g.ActiveScreens) do
    if other ~= screen then return end
  end
  local input = inputEvent(g, screen)
  local close = screen.Components.CloseButton
  if input and close and close.OnPressedFunctionName == "CloseQuestLogScreen" and g.IsUseable({ Id = close.Id }) then
    request.closing = true
    dispatchButton(g, input, close.Id)
  end
end

function StockQuest.update(game, g)
  if not authority(game) then return end
  local pending = game.stockQuestPending
  if pending and not currentAttempt(game, g, pending) then game.stockQuestPending = nil end
  local state = g.GameState
  if state and state.QuestStatus and state[ledgerKey] then
    for key, entry in pairs(state[ledgerKey]) do
      -- A later retail story reset does not change a previously witnessed
      -- cashout or the recipients and event key attached to that occurrence.
      if entry.phase == "pending-wallet" and scope(game, g) then
        reconcile(game, g, key, entry)
      end
    end
  end
  updateRequest(game, g, game.stockQuestRequest)
  closeOwnedScreen(game, g, game.stockQuestRequest)
end

-- Add only wire-safe copies. The actor snapshot remains useful with no open
-- quest screen, and shows the same stock status to every reserved recipient.
function StockQuest.project(game, g, view, includeWallet)
  if not authority(game) or not g.GameState or not g.GameState.QuestStatus then return end
  view.quests = {}
  if includeWallet then view.questBalances = {} end
  local catalog = quests(g)
  local logUnlocked = type(g.IsGameStateEligible) == "function" and g.IsGameStateEligible(nil, logRequirements)
  local screen = logUnlocked and questScreen(g)
  for _, quest in ipairs(catalog.names) do
    local definition = catalog.byName[quest]
    local status = stockStatus(g, quest)
    local entry = readEntry(g.GameState, occurrence(g, quest))
    local resource = entry and entry.resource or definition.RewardResourceName
    local amount = entry and entry.amount or definition.RewardResourceAmount
    local row = { quest = quest, status = status, resource = resource, amount = amount }
    if logUnlocked and definition.SetupEvents and status ~= "CashedOut" and not entry
      and (not screen or payableButton(g, screen, quest)) then
      row.screenEligibility = true
    end
    if entry then row.settlement = entry.phase end
    if includeWallet and entry and entry.phase == "settled" then
      row.receipts = {}
      local receipts = readReceipts(game, g, quest, entry)
      for seat = 1, Session.capacity(game.session) do
        local receipt = receipts[seat]
        if receipt then row.receipts[#row.receipts + 1] = { seat = seat, status = receipt.status } end
      end
    end
    view.quests[#view.quests + 1] = row
    if includeWallet and (status ~= "Locked" or quest == "QuestUnlockMoros") and not view.questBalances[resource] then
      local values, rows = readBalances(game, g, resource), {}
      for seat = 1, Session.capacity(game.session) do
        if values[seat] ~= nil then rows[#rows + 1] = { seat = seat, amount = values[seat] } end
      end
      view.questBalances[resource] = rows
    end
  end
end

return StockQuest
