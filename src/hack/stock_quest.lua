local Session = import("protocol/session.lua")
local StockQuest = {}

local questName, resource, amount = "QuestUnlockMoros", "GiftPoints", 1

local function authoritySession(game)
  return game.session and Session.isAuthority(game.session) and game.session or nil
end

local function entryFor(session)
  return session and session.stockQuestCashouts and session.stockQuestCashouts[questName]
end

local function isMorosButton(g, screen, button)
  local definition = g.QuestData and g.QuestData[questName]
  return definition and definition.Name == questName and definition.RewardResourceName == resource
    and definition.RewardResourceAmount == amount and button and button.Data == definition
    and button.Screen == screen
end

local function balances(state, run)
  return state.Resources[resource] or 0, state.LifetimeResourcesGained[resource] or 0,
    run.ResourcesGained[resource] or 0
end

local function sameContext(g, pending)
  return g.GameState == pending.state and g.CurrentRun == pending.run
    and g.CurrentHubRoom == pending.hub and g.CurrentHubRoom.Name == "Hub_Main"
    and g.SessionState and g.SessionState.MapLoads == pending.mapLoad
end

local function captureRoster(game, session, run)
  local members = {}
  local primarySeat = game.hostSeat
  local primaryActor = run.Hero and run.Hero.ObjectId
  local primary = session.slots[primarySeat]
  if primary and (not primaryActor or game:BindHero(primarySeat) ~= primaryActor) then primary = nil end
  for seat, slot in pairs(session.slots) do
    members[slot] = {
      quest = questName,
      seat = seat,
      resource = resource,
      amount = amount,
      status = slot == primary and "stock-credited" or "entitled",
    }
  end
  return members
end

-- The original checks quest completion, performs the stock grant and marks the
-- status. Snapshot the reserved roster before any of that work can yield.
function StockQuest.onCashOut(game, g, original, screen, button, ...)
  local session = authoritySession(game)
  if not session or not isMorosButton(g, screen, button) then return original(screen, button, ...) end

  local state, run = g.GameState, g.CurrentRun
  local status = state.QuestStatus[questName]
  local entry = entryFor(session)
  if entry and entry.pending then return end
  if status == "CashedOut" then return original(screen, button, ...) end
  if entry then return end

  local hub, mapLoad = g.CurrentHubRoom, g.SessionState and g.SessionState.MapLoads
  if not hub or hub.Name ~= "Hub_Main" or type(mapLoad) ~= "number" then
    return original(screen, button, ...)
  end
  local wallet, lifetime, gained = balances(state, run)
  local pending = {
    state = state, run = run, hub = hub, mapLoad = mapLoad,
    wallet = wallet, lifetime = lifetime, gained = gained,
    screen = screen, button = button, members = captureRoster(game, session, run),
  }
  entry = { pending = pending }
  session.stockQuestCashouts = session.stockQuestCashouts or {}
  session.stockQuestCashouts[questName] = entry

  local results = table.pack(pcall(original, screen, button, ...))
  entry.pending = nil
  -- A rejected or failed attempt with no stock mutation can be retried. If
  -- stock partially credited before failing, keep the entry to block replay.
  if not entry.receipts and sameContext(g, pending) and state.QuestStatus[questName] == status then
    local current, total, runGained = balances(state, run)
    if current == wallet and total == lifetime and runGained == gained then
      session.stockQuestCashouts[questName] = nil
    end
  end
  if not results[1] then error(results[2], 0) end
  return table.unpack(results, 2, results.n)
end

-- Stock CashOutQuest calls this synchronously after the resource grant and
-- CashedOut transition. Record the result before presentation starts.
function StockQuest.onPresentation(game, g, original, screen, button, ...)
  local entry = entryFor(authoritySession(game))
  local pending = entry and entry.pending
  if pending and not entry.receipts and pending.screen == screen and pending.button == button
    and sameContext(g, pending) and pending.state.QuestStatus[questName] == "CashedOut" then
    local wallet, lifetime, gained = balances(pending.state, pending.run)
    if wallet == pending.wallet + amount and lifetime == pending.lifetime + amount
      and gained == pending.gained + amount then
      entry.receipts = pending.members
    end
  end
  return original(screen, button, ...)
end

-- The reservation object is the beneficiary key. It survives reconnects but
-- cannot be inherited by a later occupant of the same numeric seat.
function StockQuest.receipt(game, seat)
  local session = authoritySession(game)
  local entry = entryFor(session)
  local receipt = entry and entry.receipts and entry.receipts[session.slots[seat]]
  if not receipt then return end
  return { quest = receipt.quest, seat = receipt.seat, resource = receipt.resource,
    amount = receipt.amount, status = receipt.status }
end

return StockQuest
