-- The authority projection of the loaded room: heroes, enemies, room view
-- (exits, encounter, rewards and their per-seat claims) and the snap2/ev2
-- source (hack/world_view.lua). Part of the Game class (hack/game.lua).

local SeatContext = import("hack/seat_context.lua")
local HubRoom = import("hack/hub_room.lua")
local Down = import("hack/down.lua")
local Boon = import("gameplay/boon.lua")
local StockBoon = import("hack/stock_boon.lua")
local Shares = import("gameplay/shares.lua")
local Messages = import("protocol/messages.lua")
local Session = import("protocol/session.lua")
local WorldView = import("hack/world_view.lua")
local Util = import("hack/game_util.lua")
local gameCall = Util.gameCall
local finite = Util.finite
local stockName = Util.stockName
local stockId = Util.stockId
local activeEnemy = Util.activeEnemy
local roomInstance = Util.roomInstance

local Part = { methods = {} }
local Game = Part.methods

-- The retail player unit's id: on a guest client its local hero (what the
-- local pad and the own seat drive), on the authority the stock seat's unit.
function Game:HeroId()
  local hero = self.session and self:StockHero() or SeatContext.taskHero(rom and rom.game)
  return type(hero) == "table" and hero.ObjectId or nil
end

local function readExits(map)
  if type(map) ~= "table" or type(map.OfferedExitDoors) ~= "table" then
    return nil
  end
  local exits = {}
  for id, door in pairs(map.OfferedExitDoors) do
    if stockId(id) and type(door) == "table" and door.ObjectId == id then
      local ok, exists = gameCall("IdExists", { Id = id })
      if not ok or type(exists) ~= "boolean" then
        return nil
      end
      if exists then
        local destination = type(door.Room) == "table" and door.Room.Name
        exits[#exits + 1] = {
          id = id, readyToUse = door.ReadyToUse == true, inUse = door.InUse == true,
          destination = stockName(destination) and destination or nil,
        }
      end
    end
  end
  table.sort(exits, function(a, b) return a.id < b.id end)
  return exits
end

local function readAnchoredReward(game, room, encounter, drop)
  local map = game.MapState
  local point
  if encounter.Name == "HealthRestore" then
    point = room.SpawnRewardOnId
  elseif drop and drop.encounter == encounter then
    point = drop.point
  end
  if not stockId(point) or type(map) ~= "table" or type(map.RewardPointsUsed) ~= "table"
    or type(map.RoomRequiredObjects) ~= "table" then
    return nil
  end
  local id = map.RewardPointsUsed[point]
  if not stockId(id) then
    return nil
  end
  local reward = map.RoomRequiredObjects[id]
  if encounter.Name ~= "HealthRestore" and reward ~= drop.source then return end
  if type(reward) ~= "table" or reward.ObjectId ~= id
    or reward.SpawnPointId ~= nil or not stockName(reward.Name) then
    return nil
  end
  -- Store kit placement also writes RewardPointsUsed. Require the original
  -- object registered as required loot or a free stock room consumable.
  local loot = type(game.LootObjects) == "table" and game.LootObjects[id] == reward
  local consumable = type(map.ActiveObstacles) == "table" and map.ActiveObstacles[id] == reward
  if loot == consumable then
    return nil
  end
  if consumable and (reward.IgnorePurchase ~= true or reward.PurchaseRequirements ~= nil) then
    return nil
  end
  local args = { Id = id }
  local found, exists = gameCall("IdExists", args)
  if not found or exists ~= true then
    return nil
  end
  local useRead, useable = gameCall("IsUseable", args)
  if not useRead or useable ~= true then
    return nil
  end
  local nameRead, name = gameCall("GetName", args)
  if nameRead and name == reward.Name then
    return reward, point
  end
end

local function projectOptions(roomId, reward, claim)
  if claim.state == "consumed" then return end
  for _, option in ipairs(claim.options or {}) do
    local round = StockBoon.seatGrantRound(reward, claim.playerId, option)
    if round then
      if not claim.grantOptions then
        claim.opportunity = table.concat({ roomId, reward.id, round }, "/")
        claim.grantOptions, claim.grantOption = {}, option
      end
      claim.grantOptions[#claim.grantOptions + 1] = option
    end
  end
end

-- Explicit offer/encounter registration step (B15): registers newly observed
-- encounters, anchored room rewards, loot shares and cross-reload offer links
-- on `load`. Separated from `readRoomPure` so projection reads stay side-effect
-- free.
local function syncRoomOffers(self, game, room)
  local load = self:LoadedRoom(room)
  if not load or HubRoom.isMap(game, load.name) then return nil end
  local encounter = room.Encounter
  if type(encounter) == "table" and stockName(encounter.Name) then
    local reward, point = readAnchoredReward(game, room, encounter, load.encounterDrop)
    local hasCompletion = type(encounter.Completed) == "boolean"
    local id = load.encounters[encounter]
    if not id and (hasCompletion or reward) then
      load.encounterSerial = load.encounterSerial + 1
      id = load.encounterSerial
      load.encounters[encounter] = id
    end
    if reward then
      load.offers = load.offers or {}
      local offerId = load.offers[reward]
      local firstObservation = offerId == nil
      if firstObservation then
        load.offerSerial = (load.offerSerial or 0) + 1
        offerId = load.offerSerial
        load.offers[reward] = offerId
      end
      if StockBoon.isShareLoot(game, reward) and game.LootObjects and game.LootObjects[reward.ObjectId] == reward then
        if not load.boonOffer or load.boonOffer.source ~= reward or load.boonOffer.encounter ~= encounter then
          load.boonOffer = { source = reward, objectId = reward.ObjectId, encounter = encounter,
            id = offerId, encounterId = id, point = encounter.Name ~= "HealthRestore" and point or nil }
          if firstObservation then StockBoon.openShares(self, game, load) end
        end
      end
    end
  end
  -- Link a visible offer retained across reload before projecting each receipt.
  if self.session and Session.isAuthority(self.session) then StockBoon.reward(load) end
  return load
end

-- Pure read projection of the loaded room (B15): never mutates `load`,
-- encounter/offer serials, `boonOffer`, or share records. Call
-- `Game:SyncRoomOffers(room)` first when new rewards may have appeared.
local function readRoomPure(self, game, room, rewardsOnly)
  local load = self:LoadedRoom(room)
  if not load then return nil end
  local view = {
    id = roomInstance(self, load), name = load.name,
    leaving = room.Leaving == true, exitsUnlocked = room.ExitsUnlocked == true,
  }
  if HubRoom.isMap(game, load.name) then return view end
  if not rewardsOnly then view.exits = readExits(game.MapState) end
  local visibleReward
  local encounter = room.Encounter
  if type(encounter) == "table" and stockName(encounter.Name) then
    local reward = readAnchoredReward(game, room, encounter, load.encounterDrop)
    local hasCompletion = type(encounter.Completed) == "boolean"
    local id = load.encounters[encounter]
    if hasCompletion and id then
      view.encounter = { id = id, name = encounter.Name, completed = encounter.Completed }
    end
    if reward then
      local offerId = load.offers and load.offers[reward]
      if offerId then
        visibleReward = { id = offerId, encounterId = id, objectId = reward.ObjectId, kind = reward.Name }
        if not rewardsOnly then
          local x, y = self:location(reward.ObjectId)
          if finite(x) and finite(y) then visibleReward.x, visibleReward.y = x, y end
        end
      end
    end
  end
  for _, receipt in ipairs(Shares.list(load, "loot")) do
    local available = StockBoon.readOptions(self, game, load, receipt)
    local claims = Boon.claims(receipt, not available)
    if #claims > 0 then
      if available then
        for _, claim in ipairs(claims) do projectOptions(view.id, receipt, claim) end
      end
      local row = { id = receipt.id, kind = receipt.kind, encounterId = receipt.encounterId, claims = claims }
      if visibleReward and visibleReward.id == row.id then
        row.x, row.y = visibleReward.x, visibleReward.y
        row.objectId, visibleReward = visibleReward.objectId, nil
      end
      view.rewards = view.rewards or {}
      view.rewards[#view.rewards + 1] = row
    end
  end
  if visibleReward then
    view.rewards = view.rewards or {}
    view.rewards[#view.rewards + 1] = visibleReward
  end
  return view
end

-- Compatibility wrapper for callers not yet migrated to explicit
-- `Game:SyncRoomOffers(room)` + `Part.readRoomPure` (e.g. hack/reward.lua,
-- scheduled for D104).
local function readRoom(self, game, room, rewardsOnly)
  syncRoomOffers(self, game, room)
  return readRoomPure(self, game, room, rewardsOnly)
end

function Game:SyncRoomOffers(room)
  local game = rom and rom.game
  room = room or self:ActiveRoom(game)
  if not room then return nil end
  return syncRoomOffers(self, game, room)
end

function Game:ReadRoom(room, rewardsOnly)
  local game = rom and rom.game
  room = room or self:ActiveRoom(game)
  if not room then return nil end
  return readRoomPure(self, game, room, rewardsOnly)
end

local function readActor(self, unit, ignoreRunDeath)
  if type(unit) ~= "table" then
    return nil
  end
  local id, hp, maxHp = unit.ObjectId, unit.Health, unit.MaxHealth
  if not finite(id) or id <= 0 or id % 1 ~= 0
      or not finite(hp) or hp < 0 or not finite(maxHp) or maxHp <= 0 then
    return nil
  end

  local args = { Id = id }
  local nameRead, kind = gameCall("GetName", args)
  local lifeRead, alive = gameCall("IsAlive", args)
  local x, y = self:location(id)
  if not nameRead or type(kind) ~= "string" or kind == "" or not lifeRead
      or type(alive) ~= "boolean" or not finite(x) or not finite(y) then
    return nil
  end
  local facingRead, facing = gameCall("GetAngle", args)
  return {
    id = id, kind = kind, x = x, y = y, hp = hp, maxHp = maxHp,
    alive = alive and (ignoreRunDeath or not unit.IsDead),
    facing = facingRead and finite(facing) and facing or nil,
  }
end

-- A room NPC (stock OnUsedFunctionName UseNPC, NPCData.lua NPC_Neutral): not
-- in EnemyTeam and without health; id, stock name, position and facing.
local function readNpc(self, unit)
  local id = type(unit) == "table" and unit.ObjectId
  if not finite(id) or id <= 0 or id % 1 ~= 0 then return nil end
  local args = { Id = id }
  local nameRead, kind = gameCall("GetName", args)
  local x, y = self:location(id)
  if not nameRead or type(kind) ~= "string" or kind == "" or not finite(x) or not finite(y) then return nil end
  local facingRead, facing = gameCall("GetAngle", args)
  return { id = id, kind = kind, x = x, y = y, alive = not unit.IsDead, npc = true,
    facing = facingRead and finite(facing) and facing or nil }
end

local function appendHero(game, heroes, unit, seat, slot, ignoreRunDeath)
  local actor = readActor(game, unit, ignoreRunDeath)
  if actor then
    actor.heldBoons = StockBoon.readHeld(unit)
    actor.playerId = seat
    if slot then
      actor.connected = Session.slotOnline(slot)
      if Messages.validPlayerName(slot.name) then actor.displayName = slot.name end
    end
    heroes[#heroes + 1] = actor
    return actor
  end
end

-- Every seat's hero in this room, the same way for every seat (D049). The
-- local roster can have a native id pending attachment: record verified
-- bindings separately when requested, even if health/position is unavailable.
-- A play client (no session) reads its local hero only.
function Game:ReadHeroes(boundIds)
  local heroes = {}
  local game = rom and rom.game
  local room = self:ActiveRoom(game)
  if not room then return heroes end
  local hub = HubRoom.isMap(game, room.Name)
  if not self.session or not Session.isAuthority(self.session) then
    appendHero(self, heroes, SeatContext.taskHero(game), nil, nil, hub)
    return heroes
  end
  local seats = {}
  for seat in pairs(self.session.slots) do seats[#seats + 1] = seat end
  table.sort(seats)
  -- Before anyone joined, the retail player unit belongs to no seat yet.
  if not self:StockSeat() then appendHero(self, heroes, self:StockHero(), nil, nil, hub) end
  for _, seat in ipairs(seats) do
    local slot = self.session.slots[seat]
    local unit = self:SeatHero(seat)
    if unit then
      if boundIds then boundIds[seat] = unit.ObjectId end
      local actor = appendHero(self, heroes, unit, seat, slot, hub)
      if actor and Down.active(self, game, unit) then actor.hp, actor.alive = 0, false end
    end
  end
  return heroes
end

function Game:ReadActors()
  local actors = { heroes = self:ReadHeroes(), enemies = {}, npcs = {} }
  local game = rom and rom.game
  local room = self:ActiveRoom(game)
  if not room then return actors end
  self:SyncRoomOffers(room)
  actors.room = readRoomPure(self, game, room, false)
  if HubRoom.isMap(game, room.Name) then return actors end
  local activeEnemies = game.ActiveEnemies
  local teamRead, teamIds = gameCall("GetIds", { Name = "EnemyTeam" })
  if type(activeEnemies) ~= "table" or not teamRead or type(teamIds) ~= "table" then
    return actors
  end
  local seen = {}
  local heroes = {}
  for _, hero in ipairs(actors.heroes) do heroes[hero.id] = true end
  for _, id in ipairs(teamIds) do
    if finite(id) and not seen[id] and not heroes[id] then
      seen[id] = true
      local unit = activeEnemy(activeEnemies, id)
      if unit then
        local enemy = readActor(self, unit)
        if enemy and enemy.alive then
          actors.enemies[#actors.enemies + 1] = enemy
        end
      end
    end
  end
  table.sort(actors.enemies, function(a, b) return a.id < b.id end)
  -- The room's NPCs (D075: a guest's private dialogue speaks through the NPC's
  -- puppet; every window shows them like the enemies).
  for id, unit in pairs(activeEnemies) do
    if type(unit) == "table" and unit.OnUsedFunctionName == "UseNPC" and unit.ObjectId == id and not seen[id] and not heroes[id] then
      local npc = readNpc(self, unit)
      if npc then actors.npcs[#actors.npcs + 1] = npc end
    end
  end
  table.sort(actors.npcs, function(a, b) return a.id < b.id end)
  return actors
end

-- Snapshot v2 for view = 2 connections (authority only). The first call
-- installs the Lua event wrappers; WorldView.drain(self) takes their events.
function Game:ViewSnapshot(actors, tick, ack)
  if not self.session or not Session.isAuthority(self.session) then return nil end
  local snap = WorldView.snapshot(self, rom.game, actors, tick, Session.capacity(self.session), ack)
  if snap and snap.room and type(self.CutsceneView) == "function" then
    snap.room.cut = self:CutsceneView(snap.room.inst)
  end
  return snap
end

function Game:ViewEvents()
  return WorldView.drain(self)
end

Part.syncRoomOffers = syncRoomOffers
Part.readRoomPure = readRoomPure
Part.readRoom = readRoom

return Part
