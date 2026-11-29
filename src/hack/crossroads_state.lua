-- Persist only stock records needed by Crossroads rewards and their eligibility.
local State = {}
State.wallet = "Hades2TogetherHubWallet"
State.garden = "Hades2TogetherHubGarden"
State.quests = "H2TStockQuestCashouts"
local stockMaps = {
  "Resources", "LifetimeResourcesGained", "LifetimeResourcesSpent", "ResourcesInEscrow",
  "QuestStatus", "QuestsViewed", "QuestsCompleted", "QuestsUpdated",
  "TextLinesRecord", "UseRecord", "Flags", "WeaponsUnlocked", "WeaponUnlocks",
  "WorldUpgrades", "WorldUpgradesAdded", "WorldUpgradesRevealed", "WorldUpgradesViewed",
  "CosmeticsPurchasedCountCache",
  "GiftResourceRecord", "GiftPresentation", "NewKeepsakeItem", "KeepsakeChambers",
}
local stockValues = { "StoryResetCount", "GardenLastSeedPlanted", "LastAwardTrait" }

local function scalar(value)
  local kind = type(value)
  return kind == "string" or kind == "boolean" or kind == "number" and value == value and math.abs(value) < math.huge
end

local function plain(value)
  return type(value) == "table" and getmetatable(value) == nil
end

local function scalarMap(value)
  assert(plain(value), "invalid stock record")
  local copy = {}
  for key, item in pairs(value) do
    assert(type(key) == "string" and scalar(item), "non-scalar stock record")
    copy[key] = item
  end
  return copy
end

local function array(value, itemType)
  assert(plain(value), "invalid checkpoint array")
  local copy = {}
  for index, item in pairs(value) do
    assert(type(index) == "number" and index % 1 == 0 and index >= 1 and index <= #value
      and type(item) == itemType, "invalid checkpoint array item")
    copy[index] = item
  end
  for i = 1, #value do assert(copy[i] ~= nil, "sparse checkpoint array") end
  return copy
end

local function packGifts(value)
  local copy = {}
  for npc, record in pairs(value) do
    local counts, order = {}, {}
    for key, item in pairs(record) do
      if type(key) == "number" then order[key] = item else counts[key] = item end
    end
    copy[npc] = { counts = scalarMap(counts), order = array(order, "string") }
  end
  return copy
end

local function giftLines(value)
  local copy = {}
  for npc, lines in pairs(value) do copy[npc] = array(lines, "string") end
  return copy
end

local function plotRecord(g, plot)
  local record = { TimesUsed = plot.TimesUsed or 0 }
  assert(type(record.TimesUsed) == "number" and record.TimesUsed >= 0 and record.TimesUsed % 1 == 0,
    "invalid plot occurrence")
  if plot.SeedName then
    local seed = g.GardenData.Seeds[plot.SeedName]
    local outcome = seed and seed.RandomOutcomes[plot.OutcomeKey]
    assert(outcome and type(plot.StartingGrowTime) == "number" and type(plot.GrowTimeRemaining) == "number"
      and plot.GrowTimeRemaining >= 0 and plot.GrowTimeRemaining <= plot.StartingGrowTime
      and (plot.ReadyForHarvest == true) == (plot.GrowTimeRemaining == 0), "invalid planted crop")
    record.SeedName, record.OutcomeKey = plot.SeedName, plot.OutcomeKey
    record.StartingGrowTime, record.GrowTimeRemaining = plot.StartingGrowTime, plot.GrowTimeRemaining
    record.ReadyForHarvest = plot.ReadyForHarvest == true
    -- Derived from retail data, with the live PlantId and other map fields rebuilt by SetupGardenPlot.
    local resource = g.GetFirstKey(outcome.AddResources)
    record.ResourceIconPath = g.ResourceData[resource].IconPath
  end
  return record
end

local function gardenKeys(values, order, restoring)
  local copy, indices = {}, {}
  for index, id in ipairs(order) do indices[id] = index end
  for key, value in pairs(values) do
    local plot, serial = key:match("^garden:(%d+):(%d+)$")
    if plot then
      local mapped = restoring and order[tonumber(plot)] or (not restoring and indices[tonumber(plot)])
      assert(mapped, "checkpoint garden event has unknown plot")
      key = "garden:" .. mapped .. ":" .. serial
    end
    copy[key] = value
  end
  return copy
end

local function wallet(saved, names, plotOrder, restoring)
  if saved == nil then return end
  assert(saved.version == 1 and plain(saved.balances) and plain(saved.events) and plain(saved.spends),
    "invalid wallet checkpoint")
  local seats = {}
  for i, name in ipairs(names) do seats[name] = i end
  for name in pairs(saved.balances) do
    assert(seats[name] and seats[name] ~= 1, "wallet balance has unknown guest")
  end
  for _, entries in pairs(saved.events) do
    for name, entry in pairs(entries) do
      assert(seats[name] and entry.status == (seats[name] == 1 and "stock-credited" or "credited"),
        "wallet receipt does not match reserved seat")
    end
  end
  for _, paid in pairs(saved.spends) do
    assert(seats[paid.name] and seats[paid.name] ~= 1, "wallet spend has unknown guest")
  end
  return { version = 1, balances = saved.balances, spends = saved.spends,
    events = gardenKeys(saved.events, plotOrder, restoring) }
end

local function garden(saved, names, plotOrder, restoring)
  if saved == nil then return end
  assert(saved.version == 1 and type(saved.salt) == "number" and plain(saved.records)
    and plain(saved.pending) and not next(saved.pending), "garden harvest settlement is incomplete")
  local records = {}
  for key, entry in pairs(gardenKeys(saved.records, plotOrder, restoring)) do
    assert(plain(entry) and plain(entry.captured) and plain(entry.captured.members)
      and plain(entry.outcomes), "garden planting has no confirmed roster")
    local record = { captured = { members = {} }, outcomes = {}, hostKey = entry.hostKey,
      basis = entry.basis, phase = entry.phase, primaryBonus = entry.primaryBonus and scalarMap(entry.primaryBonus),
      bonuses = entry.bonuses and {} }
    for seat, name in ipairs(names) do
      local member = entry.captured.members[seat]
      local outcome = entry.outcomes[seat]
      assert(member and member.name == name and member.primary == (seat == 1)
        and plain(outcome) and scalar(outcome.key) and type(outcome.bonusSeed) == "string",
        "garden planting does not match reserved roster")
      record.captured.members[seat] = { name = name, primary = seat == 1 }
      record.outcomes[seat] = { key = outcome.key, bonusSeed = outcome.bonusSeed, resources = scalarMap(outcome.resources) }
      if entry.bonuses then
        local bonus = entry.bonuses[restoring and tostring(seat) or seat]
        if bonus then record.bonuses[restoring and seat or tostring(seat)] = scalarMap(bonus) end
      end
    end
    records[key] = record
  end
  return { version = 1, salt = saved.salt, records = records, pending = {} }
end

local function paired(stock, ledgers)
  local walletState = ledgers.wallet
  for occurrence, entry in pairs(ledgers.quests or {}) do
    local quest = occurrence:match("^([^:]+)")
    assert(entry.phase == "settled" and walletState and walletState.events["quest:" .. occurrence],
      "quest settlement is incomplete")
    if occurrence == quest then
      -- A story reset can reopen the original occurrence while preserving its old receipts.
      assert(stock.QuestStatus[quest] == "CashedOut" or (stock.StoryResetCount or 0) > 0,
        "quest cashout and stock status disagree")
    end
  end
  for id, entry in pairs(ledgers.garden and ledgers.garden.records or {}) do
    if entry.phase then
      assert(entry.phase == "settled" and walletState and walletState.events[id],
        "garden harvest and wallet settlement disagree")
    end
  end
  if walletState and walletState.spends["gift:dora-first"] then
    local order = stock.GiftTextLinesOrderRecord.NPC_Dora_01 or {}
    local record = stock.GiftRecord.NPC_Dora_01
    local conversation
    for _, line in ipairs(order) do if line == "DoraGift01" then conversation = true end end
    assert(record and (record.counts.GiftPoints or 0) > 0 and conversation and stock.TextLinesRecord.DoraGift01
      and stock.GiftPresentation.DoorHealReserveKeepsake, "Dora gift payment and original effect disagree")
  end
end

function State.capture(g, profile)
  local state, order = g.GameState, g.GardenData.PlotOrder
  local stock = {}
  for _, key in ipairs(stockMaps) do stock[key] = scalarMap(state[key] or {}) end
  for _, key in ipairs(stockValues) do
    assert(state[key] == nil or scalar(state[key]), "invalid stock value")
    stock[key] = state[key]
  end
  stock.GiftRecord = packGifts(state.GiftRecord)
  stock.GiftTextLinesOrderRecord = giftLines(state.GiftTextLinesOrderRecord)
  local plots = {}
  for index, id in ipairs(order) do
    plots[index] = plotRecord(g, state.GardenPlots[id] or {})
  end
  local ledgers = {
    wallet = wallet(state[State.wallet], profile.names, order, false),
    garden = garden(state[State.garden], profile.names, order, false),
    quests = state[State.quests],
  }
  paired(stock, ledgers)
  return { version = 1, profile = profile.name, names = profile.names, primary = 1,
    stock = stock, plots = plots, ledgers = ledgers }
end

function State.restore(g, profile, save)
  assert(save.version == 1 and save.profile == profile.name and save.primary == 1
    and #save.names == #profile.names, "checkpoint version, profile or primary mismatch")
  for i, name in ipairs(profile.names) do assert(save.names[i] == name, "checkpoint roster mismatch") end
  local state, order = g.GameState, g.GardenData.PlotOrder
  local stock, ledgers = save.stock, save.ledgers
  paired(stock, ledgers)
  local restored = {}
  for _, key in ipairs(stockMaps) do restored[key] = scalarMap(stock[key]) end
  for _, key in ipairs(stockValues) do
    assert(stock[key] == nil or scalar(stock[key]), "invalid saved stock value")
    restored[key] = stock[key]
  end
  restored.GiftTextLinesOrderRecord = giftLines(stock.GiftTextLinesOrderRecord)
  restored.GiftRecord = {}
  for npc, gift in pairs(stock.GiftRecord) do
    local record = scalarMap(gift.counts)
    for i, resource in ipairs(array(gift.order, "string")) do record[i] = resource end
    restored.GiftRecord[npc] = record
  end
  assert(#save.plots == #order, "checkpoint plot layout mismatch")
  restored.GardenPlots = {}
  for index, id in ipairs(order) do
    local record = plotRecord(g, save.plots[index])
    if record.SeedName or record.TimesUsed > 0 then restored.GardenPlots[id] = record end
  end
  restored[State.wallet] = wallet(ledgers.wallet, profile.names, order, true)
  restored[State.garden] = garden(ledgers.garden, profile.names, order, true)
  restored[State.quests] = ledgers.quests
  for key, value in pairs(restored) do state[key] = value end
  for _, key in ipairs(stockValues) do state[key] = restored[key] end
  state[State.wallet], state[State.garden], state[State.quests] = restored[State.wallet], restored[State.garden], restored[State.quests]
end

return State
