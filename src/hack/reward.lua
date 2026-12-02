-- Room rewards: the reward CLI backend (D037), boon selection and claims
-- per seat, and the stock reward observation. Part of the Game class (hack/game.lua).

local PrimaryDown = import("hack/primary_down.lua")
local Boon = import("gameplay/boon.lua")
local StockBoon = import("hack/stock_boon.lua")
local StockReward = import("hack/stock_reward.lua")
local Session = import("protocol/session.lua")
local Util = import("hack/game_util.lua")
local stockName = Util.stockName
local stockId = Util.stockId
local readRoom = import("hack/actors.lua").readRoom

local Part = { methods = {} }
local Game = Part.methods

Game.ObserveTraitGrant = StockBoon.onGrant

Game.GrantGuestBoon = StockBoon.grantGuest

-- Reward CLI / control page backend (D037); boon choices end in Game:ClaimBoon.
Game.RewardList = StockReward.list

Game.RewardTake = StockReward.take

Game.RewardChoose = StockReward.choose

Game.RewardCommand = StockReward.command

-- Authority intent only. The caller supplies the authenticated seat; only an
-- independently observed grant can turn this selection into a consumed claim.
function Game:SelectBoon(roomId, rewardId, seat, choice, round)
  local run = rom.game.CurrentRun
  local load = run and self:LoadedRoom(run.CurrentRoom)
  if not self.session or not Session.isAuthority(self.session) or not load or load.id ~= roomId then return nil end
  local slot = self.session.slots[seat]
  if not slot or not slot.connected then return nil end
  local reward = StockBoon.reward(load, rewardId)
  if not reward or reward.id ~= rewardId or not StockBoon.readOptions(self, rom.game, load, reward) then return nil end
  if round ~= nil then
    if StockBoon.guestGrantRound(reward, seat, choice) ~= round then return nil end
    local entry = reward.seats and reward.seats[seat]
    if entry and entry.consumed == choice then
      local member = reward.guests[seat]
      if entry.slot == slot and self:BoundGuestUnit(seat) == member.unit then return entry.grantedSelection end
      return nil
    end
  end
  local selection = Boon.select(self.session, reward, seat, self:BindHero(seat), choice)
  local member = selection and reward.guests and reward.guests[seat]
  if member then
    local roll = member.rolls[member.round]
    -- Pre-upgrade rolls contain weights only. Never redraw an existing item.
    local rarity = roll.rarities and roll.rarities[choice]
    if rarity then
      return selection, { Type = "Trait", ItemName = choice, Rarity = rarity }
    end
  end
  return selection
end

function Game:ClaimGuestBoon(seat, room, reward, round, choice)
  local selection = self:SelectBoon(room, reward, seat, choice, round)
  if not selection then return nil, "option unavailable for this seat or opportunity" end
  return self:GrantGuestBoon(room, reward, seat, selection)
end

function Game:ClaimBoon(seat, room, reward, round, choice)
  if seat == self.hostSeat then
    if PrimaryDown.active(self, rom.game) then return nil, "primary down" end
    return StockBoon.chooseHost(self, seat, room, reward, round, choice)
  end
  return self:ClaimGuestBoon(seat, room, reward, round, choice)
end

function Game:RoomRewards()
  local g = rom.game
  local room = g.CurrentRun and g.CurrentRun.CurrentRoom
  local load = self.roomLoad
  if not room or not ((room.Encounter and room.Encounter.Name == "HealthRestore")
    or (load and (load.encounterDrop or load.boonClaims))) then return end
  local view = readRoom(self, g, room, true)
  return view and view.rewards
end

-- A normal encounter passes itself to SpawnRoomReward. The stock function can
-- yield. Keep only its actual registered return in the same loaded room: any
-- loot object (boon of any god, hammer, pom, ...) or free room consumable
-- (RewardLogic.lua SpawnRoomReward sets IgnorePurchase on the latter).
function Game:ObserveRoomReward(original, encounter, ...)
  local g = rom.game
  local room = g.CurrentRun and g.CurrentRun.CurrentRoom
  local load = room and self:LoadedRoom(room)
  if not load or not encounter or encounter ~= room.Encounter or encounter.Name == "HealthRestore" then
    return original(encounter, ...)
  end
  local result = table.pack(original(encounter, ...))
  local reward = result[1]
  local registered = type(reward) == "table" and stockId(reward.ObjectId) and stockName(reward.Name)
    and ((g.LootObjects and g.LootObjects[reward.ObjectId] == reward)
      or (g.MapState and g.MapState.ActiveObstacles and g.MapState.ActiveObstacles[reward.ObjectId] == reward
        and reward.IgnorePurchase == true and reward.PurchaseRequirements == nil))
  if registered and g.CurrentRun and g.CurrentRun.CurrentRoom == room and self:LoadedRoom(room) == load
    and not room.Leaving and room.Encounter == encounter then
    local map = g.MapState
    if map and map.RoomRequiredObjects and map.RoomRequiredObjects[reward.ObjectId] == reward then
      for point, id in pairs(map.RewardPointsUsed or {}) do
        if id == reward.ObjectId and stockId(point) then
          load.encounterDrop = { encounter = encounter, source = reward, point = point }
          break
        end
      end
    end
  end
  return table.unpack(result, 1, result.n)
end


return Part
