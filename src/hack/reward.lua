-- Room rewards: the reward CLI backend (D037), boon selection and claims
-- per seat, and the stock reward observation. Part of the Game class (hack/game.lua).

local SeatContext = import("hack/seat_context.lua")
local Boon = import("multiplayer/boon.lua")
local StockBoon = import("hack/stock_boon.lua")
local StockReward = import("hack/stock_reward.lua")
local Session = import("protocol/session.lua")
local Util = import("hack/game_util.lua")
local stockName = Util.stockName
local stockId = Util.stockId
local readRoomPure = import("hack/actors.lua").readRoomPure

local Part = { methods = {} }
local Game = Part.methods

-- Reward CLI / control page backend (D037); boon choices end in Game:ClaimBoon.
Game.RewardList = StockReward.list

Game.RewardTake = StockReward.take

Game.RewardChoose = StockReward.choose

Game.RewardCommand = StockReward.command

-- D037: the guest's `boon` network message enters the same StockReward.choose
-- function as CLI `reward choose`.
function Game:ChooseBoon(seat, choice, op)
  return StockReward.choose(self, seat, choice, op)
end

-- Per-seat open boon/hammer/pom share as snap2 own.boon state (D041).
function Game:SeatBoons(maxPlayers)
  if not (self.session and Session.isAuthority(self.session)) then return {} end
  local out = {}
  for seat = 1, maxPlayers do
    if self.session.slots[seat] then
      local ok, boon = pcall(StockReward.openBoon, self, seat)
      if ok and boon then out[seat] = boon end
    end
  end
  return out
end

-- Records the latest confirmed reward grant for `seat` so the guest plays its
-- local reward presentation once (snap2 own.gr, D040/D041).
function Game:NoteSeatGrant(seat, loot, trait)
  if type(seat) ~= "number" or type(loot) ~= "string" then return end
  self.seatGrants = self.seatGrants or { serial = 0, bySeat = {} }
  self.seatGrants.serial = self.seatGrants.serial + 1
  local entry = { seq = self.seatGrants.serial, loot = loot }
  if type(trait) == "string" then entry.n = trait end
  self.seatGrants.bySeat[seat] = entry
end

function Game:SeatGrants(maxPlayers)
  local bySeat = self.seatGrants and self.seatGrants.bySeat
  if not bySeat then return {} end
  local out = {}
  for seat = 1, maxPlayers do
    if bySeat[seat] then out[seat] = bySeat[seat] end
  end
  return out
end

-- Authority intent only. The caller supplies the authenticated seat; only a
-- confirmed retail grant turns this selection into a consumed claim.
function Game:SelectBoon(roomId, rewardId, seat, choice, round)
  local run = rom.game.CurrentRun
  local load = run and self:LoadedRoom(run.CurrentRoom)
  if not self.session or not Session.isAuthority(self.session) or not load or load.id ~= roomId then return nil end
  local slot = self.session.slots[seat]
  if not slot or not Session.slotOnline(slot) then return nil end
  local reward = StockBoon.reward(load, rewardId)
  if not reward or reward.id ~= rewardId or not StockBoon.readOptions(self, rom.game, load, reward) then return nil end
  if StockBoon.seatGrantRound(reward, seat, choice) ~= round then return nil end
  local entry = reward.seats and reward.seats[seat]
  local member = reward.shares and reward.shares[seat]
  if entry and entry.consumed == choice then
    if entry.slot == slot and member and self:SeatHero(seat) == member.unit then return entry.grantedSelection end
    return nil
  end
  local selection = Boon.select(self.session, reward, seat, self:BindHero(seat), choice)
  if selection and member then
    local roll = member.rolls[member.round]
    -- Pre-upgrade rolls contain weights only. Never redraw an existing item.
    local rarity = roll.rarities and roll.rarities[choice]
    if rarity then
      return selection, { Type = "Trait", ItemName = choice, Rarity = rarity }
    end
  end
  return selection
end

-- One claim path for every seat (D049): its own share, granted by retail in
-- its context (hack/stock_boon.lua).
function Game:ClaimBoon(seat, room, reward, round, choice)
  if self:SeatIsDown(seat) then return nil, "seat down" end
  local selection = self:SelectBoon(room, reward, seat, choice, round)
  if not selection then return nil, "option unavailable for this seat or opportunity" end
  return self:GrantSeatBoon(room, reward, seat, selection)
end

-- The retail grant of a selected option (hack/stock_boon.lua).
Game.GrantSeatBoon = StockBoon.grantSeat

-- Registry hooks (owner "reward", Game:InstallHooks): the retail reward
-- drop of a normal encounter, and any retail use of a tracked boon drop,
-- which opens the user's own share (the same function as `reward take` and
-- a seat's Use).
function Game:RewardHooks()
  return {
    { "SpawnRoomReward", function(nextFn, ...) return self:ObserveRoomReward(nextFn, ...) end },
    { "CreateLoot", function(nextFn, ...) return self:ObserveCreatedLoot(nextFn, ...) end },
    { "UseLoot", function(nextFn, usee, args, user, ...)
      local seat = self:TrackedLootSeat(usee, user)
      if not seat then return nextFn(usee, args, user, ...) end
      local result, why = StockReward.take(self, seat, usee.ObjectId)
      self.lootUseLast = ("seat=%d %s"):format(seat, tostring(result or why))
      return result ~= nil
    end },
  }
end

-- The seat whose use of `usee` opens its own share: usee is a standing loot
-- share of this room (the room reward's, or a registered one, lead 1B) and
-- the user (or the running task's hero) is a seat hero.
function Game:TrackedLootSeat(usee, user)
  local g = rom.game
  local load = g.CurrentRun and self:LoadedRoom(g.CurrentRun.CurrentRoom)
  local offer = load and type(usee) == "table" and StockBoon.offerOf(g, load, usee.ObjectId)
  if not offer or usee ~= offer.source then return end
  return self:SeatOfHero(user) or self:SeatOfHero(SeatContext.taskHero(g))
end

function Game:RoomRewards()
  local g = rom.game
  local room = g.CurrentRun and g.CurrentRun.CurrentRoom
  local load = self.roomLoad
  if not room or not ((room.Encounter and room.Encounter.Name == "HealthRestore")
    or (load and (load.encounterDrop or load.shares))) then return end
  local view = readRoomPure(self, g, room, true)
  return view and view.rewards
end

-- A normal encounter passes itself to SpawnRoomReward. The stock function can
-- yield (e.g. OpeningGeneratedF/N passes WaitUntilPickup = true and blocks on
-- waitUntil(UIData.BoonMenuId) before returning). Keep only its actual
-- registered return in the same loaded room: any loot object (boon of any god,
-- hammer, pom, ...) or free room consumable (RewardLogic.lua SpawnRoomReward
-- sets IgnorePurchase on the latter).
function Game:ObserveRoomReward(original, encounter, args, ...)
  local g = rom.game
  local room = g.CurrentRun and g.CurrentRun.CurrentRoom
  local load = room and self:LoadedRoom(room)
  -- Normal encounters pass room.Encounter; Fields cages (RoomLogic.lua:5700
  -- SpawnRewardCages) pass room itself and spawn multiple rewards in one room.
  local isEncounter = encounter ~= nil and encounter == room.Encounter
  local isRoomCage = encounter ~= nil and encounter == room
  if not load or (not isEncounter and not isRoomCage) or encounter.Name == "HealthRestore" then
    return original(encounter, args, ...)
  end
  local waitPickup = type(args) == "table" and args.WaitUntilPickup == true
  load.spawnRoomRewardDepth = (load.spawnRoomRewardDepth or 0) + 1
  if waitPickup then load.waitUntilPickupDepth = (load.waitUntilPickupDepth or 0) + 1 end
  local okCall, result = pcall(function(...) return table.pack(original(encounter, args, ...)) end, ...)
  load.spawnRoomRewardDepth = math.max(0, (load.spawnRoomRewardDepth or 1) - 1)
  if waitPickup then load.waitUntilPickupDepth = math.max(0, (load.waitUntilPickupDepth or 1) - 1) end
  if not okCall then error(result, 0) end
  local reward = result[1]
  local registered = type(reward) == "table" and stockId(reward.ObjectId) and stockName(reward.Name)
    and ((g.LootObjects and g.LootObjects[reward.ObjectId] == reward)
      or (g.MapState and g.MapState.ActiveObstacles and g.MapState.ActiveObstacles[reward.ObjectId] == reward
        and reward.IgnorePurchase == true and reward.PurchaseRequirements == nil))
  if registered and g.CurrentRun and g.CurrentRun.CurrentRoom == room and self:LoadedRoom(room) == load
    and not room.Leaving then
    if isEncounter and room.Encounter == encounter
      and not (load.lootOffers and load.lootOffers[reward.ObjectId]) then
      local map = g.MapState
      if map and map.RoomRequiredObjects and map.RoomRequiredObjects[reward.ObjectId] == reward then
        for point, id in pairs(map.RewardPointsUsed or {}) do
          if id == reward.ObjectId and stockId(point) then
            load.encounterDrop = { encounter = encounter, source = reward, point = point }
            self:SyncRoomOffers(room)
            break
          end
        end
      end
    elseif isRoomCage and StockBoon.isShareLoot(g, reward) and g.LootObjects and g.LootObjects[reward.ObjectId] == reward
      and (not load.lootOffers or not load.lootOffers[reward.ObjectId]) then
      StockBoon.register(self, g, load, reward)
    end
  end
  return table.unpack(result, 1, result.n)
end

-- Free shareable loots created either inside SpawnRoomReward(WaitUntilPickup)
-- (F_Opening01/N_Opening01, where SpawnRoomReward yields until pickup before
-- returning) or outside SpawnRoomReward (e.g. HermesFirstPickUp -> GiveLoot
-- HermesUpgrade): register as per-seat shares immediately so D078 never
-- deadlocks opening rooms or NPC boon drops. Shop items (BoughtFromShop or
-- ResourceCosts > 0) and normal non-WaitUntilPickup SpawnRoomReward drops
-- keep their existing paths.
function Game:ObserveCreatedLoot(original, args, ...)
  local result = table.pack(original(args, ...))
  local loot = result[1]
  local g = rom.game
  local room = g.CurrentRun and g.CurrentRun.CurrentRoom
  local load = room and self:LoadedRoom(room)
  if not load or room.Leaving then return table.unpack(result, 1, result.n) end
  if (load.spawnRoomRewardDepth or 0) > 0 and (load.waitUntilPickupDepth or 0) == 0 then
    return table.unpack(result, 1, result.n)
  end
  if type(loot) == "table" and stockId(loot.ObjectId) and stockName(loot.Name)
    and not loot.BoughtFromShop and not (type(args) == "table" and args.BoughtFromShop)
    and StockBoon.isShareLoot(g, loot)
    and g.LootObjects and g.LootObjects[loot.ObjectId] == loot
    and not (load.lootOffers and load.lootOffers[loot.ObjectId])
    and not (load.boonOffer and load.boonOffer.source == loot) then
    StockBoon.register(self, g, load, loot)
  end
  return table.unpack(result, 1, result.n)
end


return Part
