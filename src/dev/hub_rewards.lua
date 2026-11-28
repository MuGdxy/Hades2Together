local Messages = import("protocol/messages.lua")
local Session = import("protocol/session.lua")

local Hub = { action = "gift:dora-first" }
local plots = { 558335, 558337, 583640, 583641, 583642, 583643 }

local function field(parts, key, value)
  if value ~= nil then parts[#parts + 1] = key .. "=" .. tostring(value) end
end

local function row(label, value, source, keys)
  local parts = { label .. "=" .. tostring(value) }
  for _, key in ipairs(keys) do field(parts, key, source[key]) end
  if source.reason then field(parts, "reason", tostring(source.reason):gsub("%c", " "):sub(1, 240)) end
  return table.concat(parts, " ")
end

local function amounts(values, names)
  local parts = {}
  for resource, amount in pairs(values or {}) do
    if names then names[resource] = true end
    parts[#parts + 1] = resource .. ":" .. amount
  end
  table.sort(parts)
  return table.concat(parts, ",")
end

function Hub.walletResult(game, stock, seat, request)
  local result = { t = "wallet-result", op = request.op, generation = request.generation }
  local receipt, reason
  if Hub.generation(game, stock) ~= request.generation then
    reason = "stale Hub_Main generation"
  elseif request.op == "quote" then
    receipt, reason = game:QuoteHubWalletSpend(seat, request.action)
  else
    receipt, reason = game:SpendHubWallet(seat, request.action, request.quote)
  end
  if request.op == "quote" and receipt then result.quote = receipt.id end
  result.line = row("walletResult", request.op, {
    seat = seat, generation = request.generation, quote = result.quote or request.quote,
    status = receipt and (receipt.status or "quoted") or "rejected",
    balance = receipt and receipt.balance, target = receipt and receipt.target,
    cost = receipt and amounts(receipt.cost), reason = reason or (receipt and receipt.reason),
  }, { "seat", "generation", "quote", "status", "balance", "target", "cost" })
  return result
end

local function credit(out, label, target, seat, receipt, names)
  if receipt then
    out[#out + 1] = row(label, target, { seat = seat, event = receipt.eventId, status = receipt.status,
      resources = amounts(receipt.resources, names) }, { "seat", "event", "status", "resources" })
  end
end

function Hub.generation(game, stock)
  if not stock or type(game.ActiveRoom) ~= "function" then return end
  local room = game:ActiveRoom(stock)
  local load = room and room.Name == "Hub_Main" and not room.Leaving and game:LoadedRoom(room)
  if load and Messages.validTick(load.generation) and load.generation > 0 then
    local private = game.privateCrossroads
    return load.generation + (private and private.requestBase or 0)
  end
end

function Hub.lines(game, stock, viewer, quests)
  local out = {}
  local seats, names = {}, { GiftPoints = true }
  for seat = 1, Session.capacity(game.session) do
    if game.session.slots[seat] and (not viewer or viewer == seat) then seats[#seats + 1] = seat end
  end
  -- Production quest rows already travel through the per-peer quest projection.
  for _, quest in ipairs(quests or {}) do
    out[#out + 1] = row("hubQuest", quest.quest, quest, { "status", "state", "request", "resource", "amount" })
    if quest.resource then names[quest.resource] = true end
    for _, seat in ipairs(seats) do credit(out, "hubQuestCredit", quest.quest, seat, quest.receipts[seat], names) end
  end
  for _, plot in ipairs(plots) do
    local status = game:GardenPlotStatus(plot)
    if status.state ~= "unavailable" then
      out[#out + 1] = row("gardenPlot", plot, status, { "serial", "seed", "ready", "eventId", "state", "request", "basis" })
      for _, seat in ipairs(seats) do
        local outcome = status.outcomes[seat]
        if outcome then
          local bonus = outcome.bonus or {}
          out[#out + 1] = row("gardenOutcome", plot, { seat = seat, crop = outcome.key,
            resources = amounts(outcome.resources, names), bonusChance = bonus.chance, bonusWon = bonus.won,
            bonusSeed = bonus.seed, bonusState = bonus.state },
            { "seat", "crop", "resources", "bonusChance", "bonusWon", "bonusSeed", "bonusState" })
        end
        credit(out, "gardenCredit", plot, seat, status.receipts[seat], names)
      end
    end
  end
  local orderedNames = {}
  for resource in pairs(names) do orderedNames[#orderedNames + 1] = resource end
  table.sort(orderedNames)
  for _, seat in ipairs(seats) do
    for _, resource in ipairs(orderedNames) do
      local balance, reason = game:HubWalletBalance(seat, resource)
      out[#out + 1] = row("hubWallet", seat, { resource = resource, balance = balance,
        owner = seat == game.hostSeat and "stock" or "guest", reason = reason }, { "resource", "balance", "owner" })
    end
    local receipt = game:HubWalletSpendReceipt(seat, Hub.action)
    if receipt then
      out[#out + 1] = row("hubSpend", seat, {
        status = receipt.status, payer = receipt.payer, cost = amounts(receipt.cost), target = receipt.target,
        giftRecorded = receipt.giftRecorded, conversationRecorded = receipt.conversationRecorded,
        keepsakeUnlocked = receipt.keepsakeUnlocked, reason = receipt.reason,
      }, { "status", "payer", "cost", "target", "giftRecorded", "conversationRecorded", "keepsakeUnlocked" })
    end
  end
  local profile = stock.GameState
  if profile then
    out[#out + 1] = row("hubGift", Hub.action, {
      conversationRecorded = profile.TextLinesRecord and profile.TextLinesRecord.DoraGift01 == true,
      keepsakeUnlocked = profile.GiftPresentation and profile.GiftPresentation.DoorHealReserveKeepsake == true,
    }, { "conversationRecorded", "keepsakeUnlocked" })
  end
  return out
end

function Hub.stageCommand(game, stock, config, words)
  local generation = tonumber((words[5] or ""):match("^@([1-9]%d*)$"))
  if not generation or generation ~= Hub.generation(game, stock) then return nil, "stale Hub_Main generation" end
  if not config or stock.GetConfigOptionValue({ Name = "AllowSaveLoad" }) ~= false then
    return nil, "requires isolated Crossroads authority"
  end
  local verb, target = words[3], words[4]
  if words[2] == "quest" and #words == 5 and verb == "cash-out"
    and (config.stageName == "Hub_Main" or config.stageName == "QuestUnlockMoros")
    and #target <= 128 and target:match("^[%w_]+$") then
    return game:CashOutQuest(target)
  end
  if words[2] == "garden" and #words == 6 and config.stageName == "MysteryGarden" then
    local plot = tonumber(target:match("^[1-9]%d*$"))
    if not Messages.validTick(plot) or plot > 2147483647 then return nil, "invalid plot ID" end
    local expectedSerial = tonumber(words[6]:match("^#(%d+)$"))
    local status = game:GardenPlotStatus(plot)
    if expectedSerial ~= (status.serial or 0) then return nil, "stale garden planting" end
    if verb == "plant" then return game:PlantMysterySeed(plot) end
    if verb == "harvest" then return game:HarvestGardenPlot(plot) end
  end
  return nil, "invalid isolated hub action"
end

return Hub
