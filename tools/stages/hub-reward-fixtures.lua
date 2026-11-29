-- Loaded only in a private, save-disabled authority package.
local HubRewards = import("dev/hub_rewards.lua")
local Wallet = import("hack/hub_wallet.lua")
local Fixtures = {}

local dora = "NPC_Dora_01"
local logId = 560662
local current

local function activeDora(stock)
  for id, unit in pairs(stock.ActiveEnemies or {}) do
    if type(unit) == "table" and unit.Name == dora and unit.ObjectId == id and not unit.IsDead
      and stock.IdExists({ Id = id }) then return id, unit end
  end
end

local function prepareDora(stock, setup)
  local id, target = activeDora(stock)
  if not id and not setup.activationRequested then
    -- Retail can omit Dora from the rotation. Activate a single real preplaced
    -- unit through the same setup path as EventLogic.ActivatePrePlaced.
    local active = stock.GetIdsByType({ Name = dora }) or {}
    local inactive = stock.GetInactiveIdsByType({ Name = dora }) or {}
    if #active == 0 and #inactive > 0 then
      table.sort(inactive)
      setup.activationRequested = true
      stock.Activate({ Id = inactive[1] })
      stock.thread(stock.SetupUnits, { inactive[1] }, { EventSourceName = "Hub_Main" })
    end
  end
  if not target then return end
  local gift = target.GiftTextLineSets and target.GiftTextLineSets.DoraGift01
  if not target.CanReceiveGift or not gift or gift.Name ~= "DoraGift01"
    or not gift.Cost or gift.Cost.GiftPoints ~= 1 then return end
  return id
end

local function logTarget(stock)
  local log = stock.MapState and stock.MapState.ActiveObstacles and stock.MapState.ActiveObstacles[logId]
  if log and log.OnUsedFunctionName == "UseQuestLog" and stock.IdExists({ Id = logId }) then return logId end
end

function Fixtures.update(game)
  local stage, variant = config.stageName, config.stageDoraState
  if stage ~= "DoraGift" and stage ~= "QuestUnlockMoros" then return end
  local stock = rom.game
  local generation = HubRewards.generation(game, stock)
  if not generation or stock.GetConfigOptionValue({ Name = "AllowSaveLoad" }) ~= false then return end
  if not current or current.generation ~= generation or current.profile ~= stock.GameState then
    current = { generation = generation, profile = stock.GameState, positioned = {} }
  end
  local target
  if stage == "DoraGift" then
    target = prepareDora(stock, current)
  else
    target = logTarget(stock)
  end
  current.target = target
  if not target then return end
  for name, seat in pairs(config.stagePlayerSeats) do
    local slot = game.session.slots[seat]
    local guest = seat ~= game.hostSeat and slot and slot.connected and slot.name == name and game:BoundGuestUnit(seat)
    if guest and current.positioned[guest] ~= slot then
      if stage == "DoraGift" and variant ~= "Unaffordable" then
        local capture, reason = Wallet.capture(game, stock)
        if not capture then
          current.reason = reason
          return
        end
        local _, failure = Wallet.settle(game, stock, capture, "fixture:dora:" .. seat, { [seat] = { GiftPoints = 1 } })
        if failure then
          current.reason = failure
          return
        end
      end
      -- This is a one-time placement of each newly bound actor. All later
      -- movement, range checks and action requests use the real connection.
      stock.Teleport({ Id = guest.ObjectId, DestinationId = target, OffsetX = (seat - 3) * 55, OffsetY = 60 })
      current.positioned[guest] = slot
      current.reason = nil
    end
  end
end

function Fixtures.write(report, game)
  local stage, variant = config.stageName, config.stageDoraState
  if stage ~= "DoraGift" and stage ~= "QuestUnlockMoros" then return end
  local stock = rom.game
  local generation = HubRewards.generation(game, stock)
  local setup = current and current.generation == generation and current.profile == stock.GameState and current
  local target = setup and setup.target
  if stage == "DoraGift" then
    local priorUse = setup and (stock.GameState.UseRecord[dora] or 0) > 0 or false
    local initialBalance = variant == "Unaffordable" and 0 or 1
    report:write(("giftFixture=%s ready=%s target=%s priorUse=%s initialGuestBalance=%d\n"):format(
      variant, tostring(not not target), tostring(target or "none"), tostring(priorUse), initialBalance))
  end
  if not target then return end
  local range = stage == "DoraGift" and 150 or 200
  for seat, slot in pairs(game.session.slots) do
    local guest = slot.connected and seat ~= game.hostSeat and game:BoundGuestUnit(seat)
    if guest then
      local distance = stock.GetDistance({ Id = guest.ObjectId, DestinationId = target })
      if type(distance) == "number" then
        report:write(("hubProximity=%d target=%d distance=%.2f inRange=%s\n"):format(
          seat, target, distance, tostring(distance >= 0 and distance <= range)))
      end
    end
  end
  if setup.reason then report:write("ERR hub fixture reason=", tostring(setup.reason):gsub("%c", " "), "\n") end
  return stage == "DoraGift"
end

return Fixtures
