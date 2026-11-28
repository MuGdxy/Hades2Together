-- Only the authority calls this module. The active GameState is the profile
-- boundary; save data contains strings, numbers and plain tables.
local Messages = import("protocol/messages.lua")
local Session = import("protocol/session.lua")
local Wallet = {}

local namespace = "Hades2TogetherHubWallet"

local function copy(source)
  local result = {}
  for key, value in pairs(source) do result[key] = value end
  return result
end

local function plain(value)
  return type(value) == "table" and getmetatable(value) == nil
end

local function validName(name)
  return type(name) == "string" and name ~= ""
end

local function eventKey(key)
  return type(key) == "string" and #key > 0 and #key <= 160 and key:match("^[%w_:%-%.]+$")
end

local function store(game, g)
  if not game.session or not Session.isAuthority(game.session) then return nil, "requires authority" end
  if not plain(g.GameState) then return nil, "wallet profile unavailable" end
  local saved = g.GameState[namespace]
  if saved == nil then return { version = 1, balances = {}, events = {}, spends = {} } end
  if not plain(saved) or saved.version ~= 1 or not plain(saved.balances)
    or not plain(saved.events) or not plain(saved.spends) then return nil, "wallet save unreadable" end
  return saved
end

local function quantities(values, positive)
  if not plain(values) then return false end
  for resource, amount in pairs(values) do
    if type(resource) ~= "string" or not resource:match("^[%w_]+$")
      or not Messages.validTick(amount) or (positive and amount == 0) then return false end
  end
  return not positive or next(values) ~= nil
end

local function resourceMap(saved, name)
  local values = saved.balances[name]
  if values == nil then return {} end
  if quantities(values) then return values end
  return nil, "guest balance unreadable"
end

local function primary(game, g, seat)
  if seat ~= game.hostSeat then return false end
  local hero = g.CurrentRun and g.CurrentRun.Hero
  if hero and Messages.validTick(hero.ObjectId) and hero.ObjectId > 0
    and game:BindHero(seat) == hero.ObjectId then return true end
  return nil, "stock hero binding unavailable"
end

function Wallet.capture(game, g)
  local saved, reason = store(game, g)
  if not saved then return nil, reason end
  local members, seen = {}, {}
  for seat, slot in pairs(game.session.slots) do
    if not Session.validSeat(seat, Session.capacity(game.session)) or not validName(slot.name)
      or seen[slot.name] then return nil, "reserved roster unreadable" end
    local isPrimary, failure = primary(game, g, seat)
    if isPrimary == nil then return nil, failure end
    members[seat] = { name = slot.name, primary = isPrimary }
    seen[slot.name] = true
  end
  return { members = members }
end

local function reservation(game, seat)
  if not Session.validSeat(seat, Session.capacity(game.session)) then return nil, "invalid seat" end
  local slot = game.session.slots[seat]
  if slot and validName(slot.name) and Session.findSeat(game.session, slot.name) == seat then return slot end
  return nil, "seat has no reserved identity"
end

function Wallet.balance(game, g, seat, resource)
  local saved, reason = store(game, g)
  if not saved then return nil, reason end
  local slot, failure = reservation(game, seat)
  if not slot then return nil, failure end
  if type(resource) ~= "string" or not resource:match("^[%w_]+$") then return nil, "invalid resource" end
  local isPrimary, bindingFailure = primary(game, g, seat)
  if isPrimary == nil then return nil, bindingFailure end
  if isPrimary then
    local native = g.GameState.Resources
    if not plain(native) then return nil, "stock balance unreadable" end
    local amount = native[resource]
    if amount == nil then return 0 end
    if Messages.validTick(amount) then return amount end
    return nil, "stock balance unreadable"
  end
  local values, unreadable = resourceMap(saved, slot.name)
  if not values then return nil, unreadable end
  return values[resource] or 0
end

local function validOutcome(entry)
  return plain(entry) and (entry.status == "credited" or entry.status == "stock-credited")
    and quantities(entry.resources, true)
end

local function receipt(eventId, seat, entry)
  return { eventId = eventId, seat = seat, status = entry.status, resources = copy(entry.resources) }
end

function Wallet.receipt(game, g, seat, eventId)
  local saved, reason = store(game, g)
  if not saved then return nil, reason end
  local slot, failure = reservation(game, seat)
  if not slot then return nil, failure end
  local event = saved.events[eventId]
  if event == nil then return end
  if not plain(event) then return nil, "reward event unreadable" end
  local entry = event[slot.name]
  if entry == nil then return end
  if not validOutcome(entry) then return nil, "reward receipt unreadable" end
  return receipt(eventId, seat, entry)
end

local function equalMap(left, right)
  for key, value in pairs(left) do if right[key] ~= value then return false end end
  for key in pairs(right) do if left[key] == nil then return false end end
  return true
end

-- The caller witnesses the original reward and supplies the captured roster of
-- that occurrence within this profile. Freeze even an empty beneficiary set.
function Wallet.settle(game, g, captured, eventId, outcomes)
  local saved, reason = store(game, g)
  if not saved then return nil, reason end
  if not eventKey(eventId) or not plain(captured) or not plain(captured.members) or not plain(outcomes) then
    return nil, "invalid reward settlement"
  end
  local event, seats = {}, {}
  for seat, amounts in pairs(outcomes) do
    local member = captured.members[seat]
    if not Session.validSeat(seat) or not plain(member) or not validName(member.name)
      or type(member.primary) ~= "boolean" or event[member.name] or not quantities(amounts, true) then
      return nil, "invalid reward recipient or amounts"
    end
    event[member.name] = { status = member.primary and "stock-credited" or "credited", resources = copy(amounts) }
    seats[member.name] = seat
  end

  local prior = saved.events[eventId]
  if prior ~= nil then
    if not plain(prior) then return nil, "reward event unreadable" end
    for name, entry in pairs(prior) do
      if not validOutcome(entry) then return nil, "reward receipt unreadable" end
      local proposed = event[name]
      if not proposed or entry.status ~= proposed.status or not equalMap(entry.resources, proposed.resources) then
        return nil, "reward event already settled with different outcomes"
      end
    end
    for name in pairs(event) do
      if not prior[name] then return nil, "reward event already settled with different outcomes" end
    end
  else
    local balances, events = copy(saved.balances), copy(saved.events)
    for name, entry in pairs(event) do
      if entry.status == "credited" then
        local values, failure = resourceMap(saved, name)
        if not values then return nil, failure end
        local updated = copy(values)
        for resource, amount in pairs(entry.resources) do
          local balance = (updated[resource] or 0) + amount
          if not Messages.validTick(balance) then return nil, "guest balance overflow" end
          updated[resource] = balance
        end
        balances[name] = updated
      end
    end
    events[eventId] = event
    g.GameState[namespace] = { version = 1, balances = balances, events = events, spends = saved.spends }
  end
  local receipts = {}
  for name, entry in pairs(event) do receipts[seats[name]] = receipt(eventId, seats[name], entry) end
  return receipts
end

function Wallet.paidUse(game, g, action)
  local saved, reason = store(game, g)
  if not saved then return nil, reason end
  local paid = saved.spends[action]
  if paid == nil then return end
  if not plain(paid) or not validName(paid.name) or not quantities(paid.cost, true) then
    return nil, "guest payment unreadable"
  end
  return { name = paid.name, cost = copy(paid.cost) }
end

-- Internal stock-payment boundary. The approved gameplay adapter supplies
-- both the live reservation and the cost read from retail data.
function Wallet.debit(game, g, seat, slot, action, cost)
  local saved, reason = store(game, g)
  if not saved then return nil, reason end
  if seat == game.hostSeat or not slot or reservation(game, seat) ~= slot or not slot.connected
    or not eventKey(action) or not quantities(cost, true) then return nil, "invalid guest payment" end
  if saved.spends[action] ~= nil then return nil, "shared action already paid" end
  local values, failure = resourceMap(saved, slot.name)
  if not values then return nil, failure end
  local updated = copy(values)
  for resource, amount in pairs(cost) do
    local available = updated[resource] or 0
    if available < amount then return nil, "insufficient guest resources" end
    updated[resource] = available - amount
  end
  local balances, spends = copy(saved.balances), copy(saved.spends)
  balances[slot.name] = updated
  spends[action] = { name = slot.name, cost = copy(cost) }
  g.GameState[namespace] = { version = 1, balances = balances, events = saved.events, spends = spends }
  return true
end

return Wallet
