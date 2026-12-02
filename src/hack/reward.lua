-- Room rewards: the reward CLI backend (D037), boon selection and claims
-- per seat, and the stock reward observation. Part of the Game class (hack/game.lua).

local SeatContext = import("hack/seat_context.lua")
local Boon = import("gameplay/boon.lua")
local StockBoon = import("hack/stock_boon.lua")
local StockReward = import("hack/stock_reward.lua")
local Session = import("protocol/session.lua")
local Util = import("hack/game_util.lua")
local stockName = Util.stockName
local stockId = Util.stockId
local readRoom = import("hack/actors.lua").readRoom
-- Reach of a seat's Use when the object names no InteractDistance (200, the
-- common value in ObstacleData.lua).
local USE_REACH = 200

local Part = { methods = {} }
local Game = Part.methods

-- Reward CLI / control page backend (D037); boon choices end in Game:ClaimBoon.
Game.RewardList = StockReward.list

Game.RewardTake = StockReward.take

Game.RewardChoose = StockReward.choose

Game.RewardCommand = StockReward.command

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
    { "UseLoot", function(nextFn, usee, args, user, ...)
      local seat = self:TrackedLootSeat(usee, user)
      if not seat then return nextFn(usee, args, user, ...) end
      local result, why = StockReward.take(self, seat, usee.ObjectId)
      self.lootUseLast = ("seat=%d %s"):format(seat, tostring(result or why))
      return result ~= nil
    end },
  }
end

-- The seat whose use of `usee` opens its own share: usee is this room's
-- tracked boon drop and the user (or the running task's hero) is a seat hero.
function Game:TrackedLootSeat(usee, user)
  local g = rom.game
  local load = g.CurrentRun and self:LoadedRoom(g.CurrentRun.CurrentRoom)
  local offer = load and StockBoon.current(g, load)
  if not offer or type(usee) ~= "table" or usee ~= offer.source then return end
  return self:SeatOfHero(user) or self:SeatOfHero(SeatContext.taskHero(g))
end

-- A seat's Use (its input's Use press; D049: the same for every seat): the
-- closest useable thing in reach, of its tracked boon drop (opens the seat's
-- share), the room's offered exits (starts or joins the exit vote) and the
-- room's stock NPCs (the stock OnUsed/UseNPC in the seat's context, D056/D057,
-- hack/dialogue.lua). target (CLI `talk use <seat> <npc>`): only that NPC (id
-- or stock name). Returns what it did, or nil and why.
function Game:SeatUse(seat, target)
  local g = rom.game
  local hero = self:SeatHero(seat)
  if not hero or not hero.ObjectId then return nil, "seat has no hero here" end
  local x, y = self:location(hero.ObjectId)
  if not x then return nil, "seat hero has no location" end
  local best, bestDistance
  local function consider(kind, id, reach)
    local ox, oy = self:location(id)
    if not ox then return end
    local distance = math.sqrt((ox - x) ^ 2 + (oy - y) ^ 2)
    if distance <= reach and (not bestDistance or distance < bestDistance) then best, bestDistance = { kind, id }, distance end
  end
  if target ~= nil then
    local npc, why = self:TalkNpc(seat, target)
    if not npc then return nil, why end
    best = { "npc", npc.ObjectId, npc }
  else
    local load = g.CurrentRun and self:LoadedRoom(g.CurrentRun.CurrentRoom)
    local offer = load and StockBoon.current(g, load)
    if offer then consider("loot", offer.objectId, offer.source.InteractDistance or USE_REACH) end
    local map = g.MapState
    for id, door in pairs(type(map) == "table" and type(map.OfferedExitDoors) == "table" and map.OfferedExitDoors or {}) do
      if self:ExitDoorCheck(id) then consider("door", id, door.InteractDistance or USE_REACH) end
    end
    local npc = self:TalkNpc(seat)
    if npc then
      local nearest = best
      consider("npc", npc.ObjectId, math.huge)
      if best ~= nearest then best[3] = npc end
    end
  end
  if not best then return nil, "nothing to use in reach" end
  if best[1] == "npc" then
    local status, why = self:UseNpc(seat, best[3])
    return status and ("npc " .. best[3].Name .. " " .. status) or nil, why
  end
  if best[1] == "loot" then
    local result, why = StockReward.take(self, seat, best[2])
    return result and ("loot " .. result) or nil, why
  end
  local status, why = self:ExitVote(seat, "start", best[2], "use")
  return status and ("door " .. status) or nil, why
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
