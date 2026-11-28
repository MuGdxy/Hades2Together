local Messages = import("protocol/messages.lua")
local Session = import("protocol/session.lua")

local Room = {}

local function id(value)
  return Messages.validTick(value) and value > 0
end

local function name(value)
  return type(value) == "string" and #value > 0 and #value <= 128 and not value:find("%c")
end

-- Return the record keys so rewards can also check room membership.
local function unique(list, keyFor)
  if type(list) ~= "table" then
    return nil
  end
  local keys, count, length = {}, 0, #list
  for index, record in pairs(list) do
    if not id(index) or index > length then
      return nil
    end
    local key = keyFor(record)
    if not key or keys[key] then
      return nil
    end
    keys[key] = true
    count = count + 1
  end
  if count == length then
    return keys
  end
end

local function exitId(exit)
  if type(exit) == "table" and id(exit.id) and type(exit.readyToUse) == "boolean"
    and type(exit.inUse) == "boolean" and (exit.destination == nil or name(exit.destination)) then
    return exit.id
  end
end

local claimStates = { eligible = true, claiming = true, consumed = true }

local function validOptions(claim, roomId, reward)
  if claim.opportunity ~= nil or claim.grantOption ~= nil or claim.grantOptions ~= nil then
    local room, offer = Messages.boonScope(claim.opportunity)
    if room ~= roomId or offer ~= reward.id or not name(claim.grantOption) or claim.state == "consumed"
      or claim.options == nil or claim.selected and claim.selected ~= claim.grantOption then return false end
  end
  if claim.options == nil then return claim.selected == nil end
  local options = unique(claim.options, function(option) return name(option) and option end)
  if options and claim.grantOptions ~= nil then
    local grants = unique(claim.grantOptions, function(option)
      if options[option] and (not claim.selected or option == claim.selected) then return option end
    end)
    if not grants or not grants[claim.grantOption] then return false end
  end
  return options and (claim.grantOption == nil or options[claim.grantOption])
    and (claim.selected == nil or (claim.state == "claiming" and options[claim.selected]))
    and (claim.choice == nil or options[claim.choice])
end

local function rewardId(reward, participants, maxPlayers, roomId)
  if type(reward) ~= "table" or not id(reward.id) or not id(reward.encounterId)
    or not name(reward.kind) or (reward.objectId ~= nil and not id(reward.objectId)) then
    return nil
  end
  if reward.x ~= nil or reward.y ~= nil then
    if not reward.objectId or type(reward.x) ~= "number" or type(reward.y) ~= "number"
      or not (math.abs(reward.x) < math.huge and math.abs(reward.y) < math.huge) then return nil end
  end
  if reward.hostUseTarget ~= nil and (not reward.objectId or type(reward.hostUseTarget) ~= "boolean") then return nil end
  if reward.claims ~= nil and not unique(reward.claims, function(claim)
    if type(claim) == "table" and Session.validSeat(claim.playerId, maxPlayers) and claimStates[claim.state]
      and (not participants or participants[claim.playerId]) and validOptions(claim, roomId, reward)
      and (claim.choice == nil or claim.state == "consumed" and name(claim.choice)) then
      return claim.playerId
    end
  end) then
    return nil
  end
  return reward.id
end

local questStatuses = { Locked = true, Unlocked = true, Complete = true, CashedOut = true }
local questSettlements = { ["stock-granted"] = true, unverified = true, ["pending-wallet"] = true, settled = true }
local questCredits = { ["stock-credited"] = true, credited = true }

local function validQuests(room, maxPlayers)
  if room.quests ~= nil and not unique(room.quests, function(quest)
    if type(quest) ~= "table" or not name(quest.quest) or not questStatuses[quest.status]
      or not name(quest.resource) or not id(quest.amount)
      or (quest.screenEligibility ~= nil and quest.screenEligibility ~= true)
      or (quest.settlement ~= nil and not questSettlements[quest.settlement]) then return end
    if quest.receipts ~= nil and not unique(quest.receipts, function(receipt)
      if quest.settlement == "settled" and quest.status == "CashedOut" and type(receipt) == "table"
        and Session.validSeat(receipt.seat, maxPlayers) and questCredits[receipt.status] then return receipt.seat end
    end) then return end
    return quest.quest
  end) then return false end
  if room.questBalances == nil then return true end
  if type(room.questBalances) ~= "table" then return false end
  for resource, balances in pairs(room.questBalances) do
    if not name(resource) or not unique(balances, function(balance)
      if type(balance) == "table" and Session.validSeat(balance.seat, maxPlayers)
        and Messages.validTick(balance.amount) then return balance.seat end
    end) then return false end
  end
  return true
end

local function copy(record)
  local result = {}
  for key, value in pairs(record) do result[key] = value end
  return result
end

local function forSeat(list, seat)
  for _, row in ipairs(list) do
    if row.seat == seat then return { row } end
  end
  return {}
end

function Room.forQuestSeat(room, seat)
  local view = copy(room)
  view.quests, view.questBalances = {}, {}
  for index, row in ipairs(room.quests) do
    local projected = row
    if row.receipts then
      projected = copy(row)
      projected.receipts = forSeat(row.receipts, seat)
    end
    view.quests[index] = projected
  end
  for resource, rows in pairs(room.questBalances or {}) do
    view.questBalances[resource] = forSeat(rows, seat)
  end
  return view
end

function Room.valid(room, maxPlayers)
  if type(room) ~= "table" or not id(room.id) or not name(room.name)
    or type(room.exitsUnlocked) ~= "boolean" or type(room.leaving) ~= "boolean" then
    return false
  end
  local encounter = room.encounter
  if encounter ~= nil and (type(encounter) ~= "table" or not id(encounter.id)
    or not name(encounter.name) or type(encounter.completed) ~= "boolean") then
    return false
  end
  if maxPlayers == nil then
    maxPlayers = Session.MAX_PLAYERS
  elseif not Session.validSeat(maxPlayers) then
    return false
  end
  local participants = unique(room.participants, function(seat)
    if Session.validSeat(seat, maxPlayers) then
      return seat
    end
  end)
  if room.participants ~= nil and not participants then
    return false
  end
  return (room.exits == nil or unique(room.exits, exitId) ~= nil)
    and (room.rewards == nil or unique(room.rewards, function(reward)
      return rewardId(reward, participants, maxPlayers, room.id)
    end) ~= nil) and validQuests(room, maxPlayers)
end

return Room
