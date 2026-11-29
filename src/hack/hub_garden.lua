local Session = import("protocol/session.lua")
local Wallet = import("hack/hub_wallet.lua")
local Guest = import("hack/guest_boon.lua")
local Garden = {}
local seedName, ledgerKey = "SeedMystery", "Hades2TogetherHubGarden"

local function authority(game)
  return game.session and Session.isAuthority(game.session)
end

local function world(game, g)
  if not authority(game) or not g.GameState or not g.GameState.GardenPlots
    or not game:IsRoomReady("Hub_Main") or not g.CurrentHubRoom or not g.CurrentRun
    or not game:PrimaryAlive(g.CurrentHubRoom, g.CurrentRun.Hero) then return end
  return { state = g.GameState, run = g.CurrentRun, hub = g.CurrentHubRoom,
    load = g.SessionState and g.SessionState.MapLoads }
end

local function current(g, scope)
  return g.GameState == scope.state and g.CurrentRun == scope.run and g.CurrentHubRoom == scope.hub
    and g.SessionState and g.SessionState.MapLoads == scope.load
end

local function ledger(state)
  local saved = state[ledgerKey]
  if type(saved) == "table" and saved.version == 1 and type(saved.records) == "table"
    and type(saved.pending) == "table" and type(saved.salt) == "number" then return saved end
end

local function ensureLedger(game, state)
  local saved = ledger(state)
  if state[ledgerKey] == nil then
    saved = { version = 1, salt = game.guestBoonSeed, records = {}, pending = {} }
    state[ledgerKey] = saved
  end
  return saved
end

local function eventId(plot)
  return ("garden:%d:%d"):format(plot.ObjectId, plot.TimesUsed)
end

local function serial(plot)
  local n = plot.TimesUsed
  return type(n) == "number" and n >= 0 and n <= 9007199254740991 and n % 1 == 0 and n or nil
end

local function mysteryData(g)
  return g.GardenData.Seeds[seedName]
end

local function weights(g)
  local weighted = {}
  for key, option in pairs(mysteryData(g).RandomOutcomes) do
    local value = option.Weight or 1
    if value > 0 and (not option.GameStateRequirements or g.IsGameStateEligible(option, option.GameStateRequirements)) then
      weighted[key] = value
    end
  end
  return weighted
end

local function copy(source)
  local result = {}
  for key, value in pairs(source) do result[key] = value end
  return result
end

local function stream(saved, plot, seat, member, purpose)
  return Guest.stream(saved.salt, plot.ObjectId, plot.TimesUsed, seat, purpose .. ":" .. member.name)
end

local function recordFor(state, plot)
  local saved = ledger(state)
  if saved and serial(plot) then return saved.records[eventId(plot)] end
end

local function remember(game, g, scope, plot, captured, weighted, basis)
  if not serial(plot) or recordFor(scope.state, plot) ~= nil then return end
  local options = mysteryData(g).RandomOutcomes
  if not options[plot.OutcomeKey] or not next(weighted) then return end
  local saved = ensureLedger(game, scope.state)
  if not saved then return end
  local entry = { captured = captured, hostKey = plot.OutcomeKey, basis = basis, outcomes = {} }
  for seat, member in pairs(captured.members) do
    local key = plot.OutcomeKey
    if not member.primary then
      local draw = stream(saved, plot, seat, member, "garden-crop")
      key = g.GetRandomValueFromWeightedList(weighted, { Random = draw })
    end
    local option = options[key]
    entry.outcomes[seat] = { key = key, resources = copy(option.AddResources), bonusSeed = option.BonusSeedName or seedName }
  end
  saved.records[eventId(plot)] = entry
end

local function livePlot(g, state, id)
  for _, known in ipairs(g.GardenData.PlotOrder) do
    if known == id then
      local plot = state.GardenPlots[id]
      local obstacles = g.MapState and g.MapState.ActiveObstacles
      if plot and plot.ObjectId == id and plot.OnUsedFunctionName == "UseGardenPlot"
        and obstacles and obstacles[id] == plot and g.IdExists({ Id = id }) then return plot end
      return
    end
  end
end

local function active(game, g, kind)
  local operation = game.gardenOperation
  if operation and operation.kind == kind and operation.coroutine == coroutine.running()
    and current(g, operation.scope) then return operation end
end

local function changedPlots(g, operation)
  local changed = {}
  for id, previous in pairs(operation.empty) do
    local plot = livePlot(g, operation.scope.state, id)
    if plot and plot.SeedName == seedName and plot.TimesUsed == previous + 1 then
      changed[#changed + 1] = plot
    end
  end
  return changed
end

-- Capture before stock populates the plots and before closing the inventory yields.
function Garden.onPlant(game, g, original, screen, button, ...)
  local scope = world(game, g)
  local target = screen and screen.Args and screen.Args.PlantTarget
  if not scope or not target or livePlot(g, scope.state, target.ObjectId) ~= target
    or not button or not button.ResourceData or button.ResourceData.Name ~= seedName then
    return original(screen, button, ...)
  end
  if game.gardenOperation then return end
  if target.SeedName ~= nil then return end
  local captured = Wallet.capture(game, g)
  local operation = { kind = "plant", scope = scope, coroutine = coroutine.running(),
    captured = captured, weights = weights(g), empty = {} }
  for id, plot in pairs(scope.state.GardenPlots) do
    if plot.SeedName == nil and serial(plot) then operation.empty[id] = plot.TimesUsed end
  end
  game.gardenOperation = operation
  local result = table.pack(pcall(original, screen, button, ...))
  if current(g, scope) then
    for _, plot in ipairs(changedPlots(g, operation)) do
      if recordFor(scope.state, plot) == nil then
        -- A newly observed planting without a confirmed payment/roster must
        -- not be mistaken for a pre-mod saved plot by the migration path.
        local saved = ensureLedger(game, scope.state)
        if saved then saved.records[eventId(plot)] = false end
      end
    end
  end
  if game.gardenOperation == operation then game.gardenOperation = nil end
  if not result[1] then error(result[2], 0) end
  return table.unpack(result, 2, result.n)
end

-- GardenPlantSeed spends the total for one or more changed plots, after the
-- inventory close and before the planting presentation. Only paid plots count.
function Garden.onSpend(game, g, original, name, amount, source, ...)
  local paid = original(name, amount, source, ...)
  local operation = active(game, g, "plant")
  if paid and operation and operation.captured and name == seedName and source == "Garden" then
    local changed = changedPlots(g, operation)
    if #changed == amount then
      for _, plot in ipairs(changed) do
        remember(game, g, operation.scope, plot, operation.captured, operation.weights, "planted")
      end
    end
  end
  return paid
end

local function settle(game, g, saved, id, entry)
  local outcomes = {}
  for seat, outcome in pairs(entry.outcomes) do
    local amounts = copy(outcome.resources)
    local bonus = entry.bonuses and entry.bonuses[seat]
    if bonus and bonus.won then amounts[bonus.seed] = (amounts[bonus.seed] or 0) + 1 end
    outcomes[seat] = amounts
  end
  local receipts, reason = Wallet.settle(game, g, entry.captured, id, outcomes)
  entry.failure = reason
  if receipts then
    entry.phase, saved.pending[id] = "settled", nil
  end
end

-- Retail synchronizes immediately after the crop AddResource calls for this
-- plot and immediately before checking the separate bonus-seed upgrade.
function Garden.onSynchronize(game, g, original, offset, rng, ...)
  local result = table.pack(original(offset, rng, ...))
  local operation = active(game, g, "harvest")
  if operation and rng == nil then
    local id = g.GardenData.PlotOrder[offset]
    local target = operation.targets[id]
    local entry = target and target.entry
    if entry and target.plot.SeedName == seedName and target.plot.ReadyForHarvest
      and target.plot.TimesUsed == target.serial and target.plot.OutcomeKey == entry.hostKey then
      target.synchronized = true
      if entry.bonuses == nil then
        local bonuses = {}
        if operation.scope.state.WorldUpgrades.WorldUpgradeHarvestUpgrade then
          local chance = g.WorldUpgradeData.WorldUpgradeHarvestUpgrade.SeedChance
          for seat, member in pairs(entry.captured.members) do
            if not member.primary then
              local draw = stream(operation.saved, target.plot, seat, member, "garden-bonus")
              local roll = draw()
              local won = chance ~= nil and roll <= chance
              bonuses[seat] = { chance = chance, roll = roll, won = won,
                seed = won and entry.outcomes[seat].bonusSeed or nil }
            end
          end
        end
        entry.bonuses = bonuses
      end
    end
  end
  return table.unpack(result, 1, result.n)
end

-- Retail thread() enters GardenGiveBonusSeed immediately. Capture the completed
-- crop award's occurrence here, before entering the separate presentation.
function Garden.onBonus(game, g, original, plot, args, user, ...)
  local operation = game.gardenOperation
  local target = operation and operation.kind == "harvest" and plot and operation.targets[plot.ObjectId]
  if not target or not target.synchronized or target.plot ~= plot or target.serial ~= plot.TimesUsed
    or not current(g, operation.scope) or user ~= operation.user or type(args) ~= "table" then
    return original(plot, args, user, ...)
  end
  local entry = target.entry
  local seat
  for capturedSeat, member in pairs(entry.captured.members) do
    if member.primary then
      seat = capturedSeat
      break
    end
  end
  if not seat or entry.primaryBonus or args.SeedName ~= entry.outcomes[seat].bonusSeed then
    return original(plot, args, user, ...)
  end

  local thread = coroutine.running()
  game.gardenBonusAwards = game.gardenBonusAwards or {}
  local awards = game.gardenBonusAwards
  local award = { entry = entry, state = operation.scope.state, seat = seat, seed = args.SeedName,
    source = plot.Name, delay = args.PresentationDelay }
  local previous = awards[thread]
  awards[thread] = award
  local result = table.pack(pcall(original, plot, args, user, ...))
  awards[thread] = previous
  if not result[1] then error(result[2], 0) end
  return table.unpack(result, 2, result.n)
end

function Garden.onBonusResource(game, g, original, name, amount, source, args, ...)
  local awards = game.gardenBonusAwards
  local award = awards and awards[coroutine.running()]
  if not award or award.entry.primaryBonus or award.state ~= g.GameState or name ~= award.seed or amount ~= 1
    or source ~= award.source or type(args) ~= "table" or args.Text ~= "GainBonusResource"
    or args.PresentationDelay ~= award.delay or args.HoldOffsetY ~= -370 or args.FlyDuration ~= 0.8 then
    return original(name, amount, source, args, ...)
  end

  -- The retail garden seeds have no OnAddedFunctionName. AddResource updates
  -- all three counters synchronously and schedules the delayed UI separately.
  local data = g.ResourceData[name]
  if not data or data.OnAddedFunctionName then return original(name, amount, source, args, ...) end
  local state, run = award.state, g.CurrentRun
  local balance = state.Resources[name] or 0
  local lifetime = state.LifetimeResourcesGained[name] or 0
  local gained = run.ResourcesGained[name] or 0
  local result = table.pack(pcall(original, name, amount, source, args, ...))
  if g.GameState == state and g.CurrentRun == run and state.Resources[name] == balance + 1
    and state.LifetimeResourcesGained[name] == lifetime + 1 and run.ResourcesGained[name] == gained + 1 then
    award.entry.primaryBonus = { seat = award.seat, seed = name }
  end
  if not result[1] then error(result[2], 0) end
  return table.unpack(result, 2, result.n)
end

local function isolated(g)
  return type(g.GetConfigOptionValue) == "function" and g.GetConfigOptionValue({ Name = "AllowSaveLoad" }) == false
end

local function fixtureRoster(game)
  if Session.capacity(game.session) ~= 4 then return false end
  for seat = 1, 4 do
    local slot = game.session.slots[seat]
    if not slot or slot.name ~= "Player" .. string.char(64 + seat) then return false end
  end
  return true
end

local function harvestIncludes(state, selected, plot)
  return plot.ReadyForHarvest and (plot == selected or state.WorldUpgrades.WorldUpgradeGardenHarvestAll)
end

local function adopt(game, g, scope, harvestPlot)
  if Session.count(game.session) == 0 then return end
  local captured
  local fixture = scope.state.Hades2TogetherGardenFixture
  for id, plot in pairs(scope.state.GardenPlots) do
    if (not harvestPlot or harvestIncludes(scope.state, harvestPlot, plot))
      and plot.SeedName == seedName and serial(plot) and recordFor(scope.state, plot) == nil
      and livePlot(g, scope.state, id) == plot then
      local prepared = fixture and fixture.plot == id and fixture.serial == plot.TimesUsed
      if not prepared or (isolated(g) and fixtureRoster(game)) then
        captured = captured or Wallet.capture(game, g)
        if not captured then return end
        remember(game, g, scope, plot, captured, weights(g), prepared and "fixture" or "adopted")
      end
    end
  end
end

function Garden.onUse(game, g, original, plot, args, user, ...)
  local scope = plot and plot.ReadyForHarvest and world(game, g)
  if not scope or livePlot(g, scope.state, plot.ObjectId) ~= plot then return original(plot, args, user, ...) end
  if game.gardenOperation then return end
  -- Native use can reach a saved ripe plot before the first authority tick.
  adopt(game, g, scope, plot)
  local saved, targets = ledger(scope.state), {}
  local fixture = scope.state.Hades2TogetherGardenFixture
  for id, other in pairs(scope.state.GardenPlots) do
    if other.SeedName == seedName and harvestIncludes(scope.state, plot, other) then
      local entry = recordFor(scope.state, other)
      if entry and not entry.phase and entry.hostKey == other.OutcomeKey then
        targets[id] = { plot = other, serial = other.TimesUsed, entry = entry }
      elseif fixture and fixture.plot == id and fixture.serial == other.TimesUsed and not entry then
        return -- The isolated pre-planted occurrence is still awaiting its fixture roster.
      end
    end
  end
  if not next(targets) then return original(plot, args, user, ...) end
  local operation = { kind = "harvest", scope = scope, coroutine = coroutine.running(),
    saved = saved, targets = targets, user = user }
  game.gardenOperation = operation
  local result = table.pack(pcall(original, plot, args, user, ...))
  if game.gardenOperation == operation then game.gardenOperation = nil end
  if current(g, scope) then
    for id, target in pairs(targets) do
      local other, entry = target.plot, target.entry
      if target.synchronized and scope.state.GardenPlots[id] == other and other.TimesUsed == target.serial
        and other.SeedName == nil and other.ReadyForHarvest == false then
        local key = eventId(other)
        entry.phase, saved.pending[key] = "pending-wallet", true
        settle(game, g, saved, key, entry)
      end
    end
  end
  if not result[1] then error(result[2], 0) end
  return table.unpack(result, 2, result.n)
end

local function pending(request)
  return request and (request.phase == "scheduled" or request.phase == "running")
end

local function fail(request, reason)
  request.phase, request.reason = "failed", reason
end

local function updateRequest(g, request)
  if not pending(request) then return end
  if not current(g, request.scope) or not isolated(g) then return fail(request, "crossroads-changed") end
  if g.GetTime({}) > request.started + 8 then return fail(request, "stock-garden-timeout") end
  if request.verb ~= "plant" or request.phase ~= "scheduled" then return end
  local screen = g.ActiveScreens[g.ScreenData.InventoryScreen.Name]
  if not screen or not screen.KeepOpen or not screen.Args or screen.Args.PlantTarget ~= request.plot then return end
  local button = screen.Components[seedName]
  if not button or button.Screen ~= screen or button.OnPressedFunctionName ~= "GardenPlantSeed"
    or not g.IsUseable({ Id = button.Id }) then return fail(request, "stock-mystery-button-unavailable") end
  local input = "ScreenInput" .. screen.Name
  if not g.HasWaitUntil(input) or not g.IsInputAllowed({}) then return end
  for _, other in pairs(g.ActiveScreens) do
    if other ~= screen and other.IgnoreOtherScreenInput then return end
  end
  request.phase = "running"
  g.CancelNotify({ Name = input })
  g.NotifyResultsTable[input] = button.Id
  g.notifyExistingWaiters(input)
end

function Garden.update(game, g)
  if not game.gardenHooks then return end
  local operation = game.gardenOperation
  if operation and not current(g, operation.scope) then game.gardenOperation = nil end
  local scope = world(game, g)
  if scope then
    local saved = ledger(scope.state)
    if saved then
      for id in pairs(saved.pending) do settle(game, g, saved, id, saved.records[id]) end
    end
    if not game.gardenOperation then adopt(game, g, scope) end
  end
  updateRequest(g, game.gardenRequest)
end

function Garden.submit(game, g, verb, id)
  local scope = world(game, g)
  if not scope or not isolated(g) then return nil, "isolated-crossroads-required" end
  if not game.gardenHooks then return nil, "garden-hooks-unavailable" end
  if pending(game.gardenRequest) or game.gardenOperation then return nil, "garden-busy" end
  local plot = livePlot(g, scope.state, id)
  if not plot or not serial(plot) or not g.IsUseable({ Id = id }) then return nil, "garden-plot-unavailable" end
  if next(g.ActiveScreens) or not game:InputAllowed() then return nil, "screen-or-input-blocked" end
  if verb == "plant" then
    if plot.SeedName ~= nil or not g.HasResource(seedName, 1) then return nil, "empty-plot-and-mystery-seed-required" end
    local captured, reason = Wallet.capture(game, g)
    if not captured then return nil, reason end
  else
    if plot.SeedName ~= seedName or not plot.ReadyForHarvest then return nil, "mystery-crop-not-harvestable" end
    if not recordFor(scope.state, plot) then return nil, "garden-occurrence-not-captured" end
  end
  local request = { id = (game.gardenRequestId or 0) + 1, scope = scope, plot = plot, verb = verb,
    phase = "scheduled", serial = plot.TimesUsed, started = g.GetTime({}) }
  game.gardenRequestId, game.gardenRequest = request.id, request
  local scheduled = pcall(g.thread, function()
    if not pending(request) then return end
    if not current(g, scope) or not isolated(g) or livePlot(g, scope.state, id) ~= plot
      or plot.TimesUsed ~= request.serial or not g.IsUseable({ Id = id }) or next(g.ActiveScreens)
      or not game:InputAllowed() then return fail(request, "garden-context-changed") end
    if verb == "harvest" then request.phase = "running" end
    local ok = pcall(g.UseGardenPlot, plot, {}, scope.run.Hero)
    if not pending(request) then return end
    local entry = current(g, scope) and recordFor(scope.state, plot)
    if entry and (verb == "plant" and plot.TimesUsed == request.serial + 1
      or verb == "harvest" and plot.TimesUsed == request.serial and entry.phase) then
      request.phase = "done"
    else
      fail(request, ok and "stock-garden-did-not-commit" or "stock-garden-failed")
    end
  end)
  if not scheduled then fail(request, "stock-garden-scheduler-failed") end
  return request.id
end

local function primaryBonusView(game, g, entry, originalSeat)
  local bonus = entry.primaryBonus
  if bonus and bonus.seat == originalSeat then
    return { state = "confirmed", won = true, seed = bonus.seed }
  end
  for _, award in pairs(game.gardenBonusAwards or {}) do
    if award.entry == entry and award.seat == originalSeat and award.state == g.GameState then
      return { state = "pending" }
    end
  end
end

function Garden.receipt(game, g, seat, id)
  local receipt, reason = Wallet.receipt(game, g, seat, id)
  if not receipt or receipt.status ~= "stock-credited" then return receipt, reason end
  local saved = ledger(g.GameState)
  local entry = saved and saved.records[id]
  local bonus = entry and entry.phase and entry.primaryBonus
  if bonus and entry.captured.members[bonus.seat].name == game.session.slots[seat].name then
    local amounts = receipt.resources
    amounts[bonus.seed] = (amounts[bonus.seed] or 0) + 1
  end
  return receipt
end

function Garden.status(game, g, id)
  local result = { plotId = id, state = "unavailable", outcomes = {}, receipts = {} }
  local scope = world(game, g)
  local plot = scope and livePlot(g, scope.state, id)
  if not plot or not serial(plot) then return result end
  result.serial, result.seed, result.ready = plot.TimesUsed, plot.SeedName, plot.ReadyForHarvest == true
  result.state = plot.SeedName == nil and "empty" or result.ready and "harvestable" or "seeded"
  local entry = recordFor(scope.state, plot)
  if entry then
    result.eventId, result.basis = eventId(plot), entry.basis
    result.state, result.reason = entry.phase or result.state, entry.failure
    for seat, slot in pairs(game.session.slots) do
      for originalSeat, member in pairs(entry.captured.members) do
        if member.name == slot.name then
          local outcome = entry.outcomes[originalSeat]
          local bonus
          if entry.phase then
            local guestBonus = entry.bonuses and entry.bonuses[originalSeat]
            if member.primary then
              bonus = primaryBonusView(game, g, entry, originalSeat)
            elseif guestBonus then
              bonus = { chance = guestBonus.chance, won = guestBonus.won, seed = guestBonus.seed }
            end
          end
          result.outcomes[seat] = { key = outcome.key, resources = copy(outcome.resources), bonus = bonus }
          result.receipts[seat] = Garden.receipt(game, g, seat, result.eventId)
          break
        end
      end
    end
  elseif plot.SeedName == seedName then
    result.reason = "garden-occurrence-not-captured"
  end
  local request = game.gardenRequest
  if request and request.plot == plot and current(g, request.scope)
    and (request.serial == plot.TimesUsed or request.verb == "plant" and request.serial + 1 == plot.TimesUsed) then
    result.request = request.id
    if pending(request) or request.phase == "failed" then
      result.state, result.reason = request.phase, request.reason
    end
  end
  return result
end

local function installHooks(game, g, key, hooks)
  if game[key] then return end
  for name in pairs(hooks) do if type(g[name]) ~= "function" then return end end
  for name, method in pairs(hooks) do
    local original = g[name]
    g[name] = function(...) return game[method](game, g, original, ...) end
  end
  game[key] = true
end

function Garden.install(game, g)
  if not authority(game) then return end
  installHooks(game, g, "gardenHooks", { GardenPlantSeed = "ObserveGardenPlant", SpendResource = "ObserveGardenSpend",
    UseGardenPlot = "ObserveGardenUse", RandomSynchronize = "ObserveGardenSynchronize" })
  installHooks(game, g, "gardenBonusHooks",
    { GardenGiveBonusSeed = "ObserveGardenBonus", AddResource = "ObserveGardenBonusResource" })
end

return Garden
