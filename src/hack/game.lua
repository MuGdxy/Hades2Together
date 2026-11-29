-- Live game binding for the real hero and the local control queue.

local Engine = import("hack/engine.lua")
local GuestInput = import("hack/guest_input.lua")
local GuestTransition = import("hack/guest_transition.lua")
local Guardian = import("hack/guardian_scope.lua")
local HubRewards = import("dev/hub_rewards.lua")
local GuestSplash = import("hack/guest_splash.lua")
local HostInput = import("hack/host_input.lua")
local HubRoom = import("hack/hub_room.lua")
local WorldNight = import("hack/world_night.lua")
local PrimaryDown = import("hack/primary_down.lua")
local HubGarden = import("hack/hub_garden.lua")
local HubWallet = import("hack/hub_wallet.lua")
local HubWalletGift = import("hack/hub_wallet_gift.lua")
local Boon = import("gameplay/boon.lua")
local StockBoon = import("hack/stock_boon.lua")
local StockQuest = import("hack/stock_quest.lua")
local Actions = import("protocol/actions.lua")
local Input = import("client/input.lua")
local Inputs = import("dev/inputs.lua")
local Messages = import("protocol/messages.lua")
local Session = import("protocol/session.lua")
local Scene = import("hack/scene.lua")
local Profile = import("hack/crossroads_profile.lua")

assert(HubRoom.name == "Hub_Main" and type(HubRoom.install) == "function"
  and type(HubRoom.adopt) == "function" and type(HubRoom.observe) == "function"
  and type(HubRoom.isMap) == "function",
  "hack/hub_room.lua is incomplete")
assert(type(Profile.update) == "function", "hack/crossroads_profile.lua is missing update")
assert(type(WorldNight.observe) == "function", "hack/world_night.lua is missing night observation")
for _, method in ipairs({ "active", "stage", "kill", "killHero", "damage", "health", "target",
  "heroSetup", "confirm", "update", "use", "choose" }) do
  assert(type(PrimaryDown[method]) == "function", "hack/primary_down.lua is missing " .. method)
end

local Game = { hostSeat = 1 } -- Default for instances retained across plugin reload.
Game.ObserveTraitGrant = StockBoon.onGrant
Game.GrantGuestBoon = StockBoon.grantGuest
Game.ApplyGuestSplash = GuestSplash.apply
Game.PrepareScene = Scene.submit
Game.SceneReceipts = Scene.receipts
Game.ReadGiftResource = HubWalletGift.hasResource
Game.PayGiftResources = HubWalletGift.spendResources
Game.ObserveWalletGiftDialogue = HubWalletGift.observeDialogue

function Game:HubWalletBalance(seat, resource)
  return HubWallet.balance(self, rom.game, seat, resource)
end

function Game:HubWalletReceipt(seat, eventId)
  return HubGarden.receipt(self, rom.game, seat, eventId)
end

function Game:QuoteHubWalletSpend(seat, action)
  return HubWalletGift.quote(self, rom.game, seat, action)
end

function Game:SpendHubWallet(seat, action, quoteId)
  return HubWalletGift.spend(self, rom.game, seat, action, quoteId)
end

function Game:HubWalletSpendReceipt(seat, action)
  return HubWalletGift.receipt(self, rom.game, seat, action)
end

Game.ObserveGardenPlant = HubGarden.onPlant
Game.ObserveGardenSpend = HubGarden.onSpend
Game.ObserveGardenUse = HubGarden.onUse
Game.ObserveGardenSynchronize = HubGarden.onSynchronize
Game.ObserveGardenBonus = HubGarden.onBonus
Game.ObserveGardenBonusResource = HubGarden.onBonusResource

function Game:GardenPlotStatus(plotId)
  return HubGarden.status(self, rom.game, plotId)
end

function Game:PlantMysterySeed(plotId)
  return HubGarden.submit(self, rom.game, "plant", plotId)
end

function Game:HarvestGardenPlot(plotId)
  return HubGarden.submit(self, rom.game, "harvest", plotId)
end

function Game.new(session, hostSeat)
  return setmetatable({
    session = session,
    hostSeat = hostSeat,
    guestBoonSeed = os.time and os.time() or math.floor(os.clock() * 1000000),
    installed = false,
  }, { __index = Game })
end

local TEST_MAPS = { F_Test = true, F_Combat01 = true }
local MAIN_HUB = HubRoom.name
local ENTER_TIMEOUT = 20

local function gameCall(name, args)
  local fn = rom and rom.game[name]
  if type(fn) ~= "function" then
    return nil
  end
  return pcall(fn, args)
end

function Game:location(id)
  local ok, point = gameCall("GetLocation", { Id = id })
  if ok and type(point) == "table" then
    local x, y = point.X or point.x, point.Y or point.y
    if type(x) == "number" and type(y) == "number" then
      return x, y
    end
  end
end

local function later(name)
  return function()
    error("hack.game." .. name .. " is not implemented (phase 1)", 0)
  end
end

function Game:HeroId()
  local run = rom and rom.game.CurrentRun
  if type(run) ~= "table" or type(run.Hero) ~= "table" then
    return nil
  end
  return run.Hero.ObjectId
end

function Game:BindHero(playerId)
  if playerId == self.hostSeat then
    local game = rom and rom.game
    if game and (self.map or game.CurrentHubRoom) and not self:ActiveRoom(game) then return end
    return self:HeroId()
  end
  local unit = self:BoundGuestUnit(playerId)
  return unit and unit.ObjectId
end

function Game:BoundGuestUnit(playerId)
  if playerId == self.hostSeat then return end
  local state = GuestInput.states(self)[playerId]
  if not state or not state.actor then return end
  local game = rom.game
  local room = self:ActiveRoom(game)
  local run = game.CurrentRun
  if not room or room ~= state.room or run.Hero ~= state.hero
      or not game.SessionState or game.SessionState.MapLoads ~= state.load then return end
  local bound = GuestInput.actor(rom.data, playerId)
  if bound and bound.id == state.id and bound.actor == state.actor and bound.load == state.load
    and state.actor.ObjectId == state.id and state.actor ~= run.Hero then
    return state.actor
  end
end

local function finite(value)
  return type(value) == "number" and value == value and math.abs(value) < math.huge
end

local function stockName(value)
  return type(value) == "string" and #value > 0 and #value <= 128 and not value:find("%c")
end

local function stockId(value)
  return Messages.validTick(value) and value > 0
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

function Game:LoadedRoom(room)
  local game = rom.game
  if HubRoom.isMap(game, self.map) and room == game.CurrentHubRoom then self:TrackHubRoom() end
  local load = self.roomLoad
  local run, mapState = game.CurrentRun, game.SessionMapState
  -- LeaveRoom can assign the next room before the old map stops updating.
  if not room or not load or load.room ~= room or load.name ~= room.Name
    or type(run) ~= "table" or load.run and load.run ~= run
    or type(game.SessionState) ~= "table" or load.generation ~= game.SessionState.MapLoads
    or type(mapState) ~= "table" or load.mapState ~= mapState or mapState.DeferredObstacleInitializationFinished ~= true then
    return nil
  end
  if HubRoom.isMap(game, load.name) then
    local observation = hubRoomObservation or self.hubObservation
    local setup = observation and observation.setup
    if not setup or not run.Hero or room ~= game.CurrentHubRoom or setup.run ~= run
      or setup.hero ~= run.Hero or setup.id ~= run.Hero.ObjectId then return nil end
    local ok, exists = gameCall("IdExists", { Id = setup.id })
    if not ok or exists ~= true then return nil end
  elseif room ~= run.CurrentRoom then
    return nil
  end
  return load
end

function Game:ActiveRoom(game)
  local run = game and game.CurrentRun
  if type(run) ~= "table" then return end
  if HubRoom.isMap(game, self.map) then
    local room = game.CurrentHubRoom
    if self:LoadedRoom(room) then return room end
    return
  end
  local room = run.CurrentRoom
  if type(room) ~= "table" then return end
  if self.map then
    local load = self.roomLoad
    if not load or load.room ~= room or load.name ~= self.map or load.name ~= room.Name
      or load.run and load.run ~= run
      or not game.SessionState or load.generation ~= game.SessionState.MapLoads
      or load.mapState ~= game.SessionMapState then return end
  elseif game.CurrentHubRoom then
    return -- Wait for the load notification if the stock hub setup ran first.
  end
  return room
end

local function roomInstance(self, load)
  if not load.id then
    self.roomSerial = (self.roomSerial or 0) + 1
    load.id = self.roomSerial
  end
  return load.id
end

function Game:NightStatus()
  local game = rom.game
  local room = self:ActiveRoom(game)
  local load = room and stockId(self:HeroId()) and self:LoadedRoom(room)
  local status = WorldNight.observe(self, game, load or nil)
  if load then status.roomId = roomInstance(self, load) end
  return status
end

local function projectOptions(roomId, reward, claim, menu)
  if claim.state == "consumed" then return end
  for _, option in ipairs(claim.options or {}) do
    local round = menu and menu.buttons[option] and menu.round or StockBoon.guestGrantRound(reward, claim.playerId, option)
    if round then
      if not claim.grantOptions then
        claim.opportunity = table.concat({ roomId, reward.id, round }, "/")
        claim.grantOptions, claim.grantOption = {}, option
      end
      claim.grantOptions[#claim.grantOptions + 1] = option
      -- Existing single-option clients can still pick their original weapon boon.
      if option == "PoseidonWeaponBoon" then claim.grantOption = option end
    end
  end
end

local function readRoom(self, game, room, rewardsOnly, includeQuestWallet)
  local load = self:LoadedRoom(room)
  if not load then return nil end
  local view = {
    id = roomInstance(self, load), name = load.name,
    leaving = room.Leaving == true, exitsUnlocked = room.ExitsUnlocked == true,
  }
  if HubRoom.isMap(game, load.name) then
    if load.name == MAIN_HUB then StockQuest.project(self, game, view, includeQuestWallet) end
    return view
  end
  if not rewardsOnly then view.exits = readExits(game.MapState) end
  local visibleReward
  local encounter = room.Encounter
  if type(encounter) == "table" and stockName(encounter.Name) then
    local scene = load.sceneBoon
    local reward, point = readAnchoredReward(game, room, encounter, scene or load.encounterDrop)
    local hasCompletion = type(encounter.Completed) == "boolean"
    local id = load.encounters[encounter]
    if not id and (hasCompletion or reward) then
      load.encounterSerial = load.encounterSerial + 1
      id = load.encounterSerial
      load.encounters[encounter] = id
    end
    if hasCompletion then
      view.encounter = { id = id, name = encounter.Name, completed = encounter.Completed }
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
      if reward.Name == "PoseidonUpgrade" and game.LootObjects and game.LootObjects[reward.ObjectId] == reward then
        if not load.boonOffer or load.boonOffer.source ~= reward or load.boonOffer.encounter ~= encounter then
          load.boonOffer = { source = reward, objectId = reward.ObjectId, encounter = encounter,
            id = offerId, encounterId = id, point = encounter.Name ~= "HealthRestore" and point or nil,
            scene = scene and scene.source == reward and scene or nil }
          if firstObservation then StockBoon.openGuests(self, game, load) end
        end
      end
      visibleReward = { id = offerId, encounterId = id, objectId = reward.ObjectId, kind = reward.Name }
      if not rewardsOnly then
        local x, y = self:location(reward.ObjectId)
        if finite(x) and finite(y) then visibleReward.x, visibleReward.y = x, y end
        if game.SessionMapState then
          local target = game.SessionMapState.ActiveUseTarget
          visibleReward.hostUseTarget = type(target) == "table" and target.ObjectId == reward.ObjectId
        end
      end
    end
  end
  -- Link a visible offer retained across reload before projecting each receipt.
  if self.session and Session.isAuthority(self.session) then StockBoon.reward(load) end
  for _, receipt in ipairs(load.boonClaims or {}) do
    local available, hostOffer = StockBoon.readOptions(self, game, load, receipt)
    local menu = hostOffer and StockBoon.hostMenu(self, game, hostOffer)
    local claims = Boon.claims(receipt, not available)
    if #claims > 0 then
      if available then
        for _, claim in ipairs(claims) do
          projectOptions(view.id, receipt, claim, claim.playerId == self.hostSeat and menu)
        end
      end
      local row = { id = receipt.id, kind = receipt.kind, encounterId = receipt.encounterId, claims = claims }
      if visibleReward and visibleReward.id == row.id then
        row.x, row.y, row.hostUseTarget = visibleReward.x, visibleReward.y, visibleReward.hostUseTarget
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
    or (load and (load.sceneBoon or load.encounterDrop or load.boonClaims))) then return end
  local view = readRoom(self, g, room, true)
  return view and view.rewards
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

local function appendHero(game, heroes, unit, seat, slot, ignoreRunDeath)
  local actor = readActor(game, unit, ignoreRunDeath)
  if actor then
    actor.heldBoons = StockBoon.readHeld(unit)
    actor.playerId = seat
    if slot then
      actor.connected = slot.connected
      if Messages.validPlayerName(slot.name) then actor.displayName = slot.name end
    end
    heroes[#heroes + 1] = actor
    return actor
  end
end

-- The local roster can have a native id pending attachment. Record verified
-- bindings separately when requested, even if health/position is unavailable.
function Game:ReadHeroes(boundIds)
  local heroes = {}
  local game = rom and rom.game
  local room = self:ActiveRoom(game)
  if not room then return heroes end
  local run = game.CurrentRun
  local slots = self.session and self.session.slots
  local host = slots and slots[self.hostSeat]
  if boundIds and host and run.Hero then boundIds[self.hostSeat] = run.Hero.ObjectId end
  local primary = appendHero(self, heroes, run.Hero, host and self.hostSeat, host, HubRoom.isMap(game, room.Name))
  if primary and PrimaryDown.active(self, game) then primary.hp, primary.alive = 0, false end

  local native = rom.data
  local states = GuestInput.states(self)
  local seats
  if self.session then
    seats = GuestInput.seats(self.hostSeat, self.session.slots)
  elseif native and native.h2t_guest_seats then
    seats = native.h2t_guest_seats()
    table.sort(seats)
  else
    seats = { 2 } -- The legacy observer DLL can publish a single guest.
  end
  for _, seat in ipairs(seats) do
    local state = states[seat]
    if self.session and Session.isAuthority(self.session) then
      if state and state.session == self.session and state.slot == slots[seat] then
        local unit = self:BoundGuestUnit(seat)
        if boundIds and unit then boundIds[seat] = unit.ObjectId end
        appendHero(self, heroes, unit, seat, state.slot)
      end
    elseif not state or (state.room == room and state.hero == run.Hero) then
      local guest = GuestInput.actor(native, seat)
      if guest and guest.actor and guest.actor.ObjectId == guest.id and game.SessionState
          and guest.load == game.SessionState.MapLoads then
        appendHero(self, heroes, guest.actor, seat, slots and slots[seat])
      end
    end
  end
  return heroes
end

local function activeEnemy(activeEnemies, id)
  local unit = activeEnemies[id]
  if type(unit) == "table" and unit.ObjectId == id and not unit.IsDead then return unit end
end

-- Only the live sender requests wallet rows and scopes them to each peer.
-- A retained older sender uses the default public projection after reload.
function Game:ReadActors(includeQuestWallet)
  local actors = { heroes = self:ReadHeroes(), enemies = {} }
  local game = rom and rom.game
  local room = self:ActiveRoom(game)
  if not room then return actors end
  actors.room = readRoom(self, game, room, false, includeQuestWallet)
  if HubRoom.isMap(game, room.Name) then return actors end
  local activeEnemies = game.ActiveEnemies
  local teamRead, teamIds = gameCall("GetIds", { Name = "EnemyTeam" })
  if type(activeEnemies) ~= "table" or not teamRead or type(teamIds) ~= "table" then
    return actors
  end
  local seen = {}
  local heroId = self:HeroId()
  for _, id in ipairs(teamIds) do
    if finite(id) and not seen[id] and id ~= heroId then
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
  return actors
end

local function campaignRoomScope(load, generation)
  return config and config.stageName == "Campaign" and config.stageMap == "F_Opening01"
    and config.stagePlayerSeats and load and load.generation == generation
    and rom.game.GetConfigOptionValue({ Name = "AllowSaveLoad" }) == false
end

local function phaseAwareKillScope(load, generation)
  return campaignRoomScope(load, generation) or Guardian.room(config, rom.game, load, generation)
end

local function currentGuestDown(self, load, seat, slot)
  local state = GuestInput.states(self)[seat]
  local run = rom.game.CurrentRun
  if state and state.session == self.session and state.slot == slot and state.seatId == seat
    and state.room == load.room and state.load == load.generation and state.run == run
    and state.hero == run.Hero and GuestTransition.isDown(state.actor) then
    return state.actor
  end
end

local function campaignRoster(self, load, prior)
  local roster, seen = {}, {}
  for seat = 1, 4 do
    local slot = self.session.slots[seat]
    local id = slot and slot.connected and self:BindHero(seat)
    local read, exists
    if id then read, exists = gameCall("IdExists", { Id = id }) end
    if not slot or not slot.connected or config.stagePlayerSeats[slot.name] ~= seat then return end
    local down = seat ~= self.hostSeat and currentGuestDown(self, load, seat, slot)
    local actorless = not (stockId(id) and read and exists == true)
    if actorless then
      if not down or not stockId(down.ObjectId) then return end
      id = down.ObjectId
    end
    if seen[id] then return end
    local generation = slot.connectionGeneration or 1
    local member = prior and prior[seat]
    if prior and (not member or member.slot ~= slot or member.id ~= id or member.generation ~= generation) then return end
    seen[id] = true
    roster[seat] = { slot = slot, id = id, generation = generation, actorless = actorless }
  end
  return roster
end

local function campaignClearReservations(self, prior)
  if Session.capacity(self.session) ~= 4 or not config or not config.stagePlayerSeats then return end
  local members = prior or {}
  for seat = 1, 4 do
    local slot = self.session.slots[seat]
    if not slot or not slot.connected or config.stagePlayerSeats[slot.name] ~= seat then return end
    if prior then
      if not members[seat] or members[seat].slot ~= slot or members[seat].generation ~= slot.connectionGeneration then return end
    else
      members[seat] = { slot = slot, generation = slot.connectionGeneration }
    end
  end
  return members
end

function Game:CampaignPrimaryDown(room)
  local stock = rom.game
  local down = PrimaryDown.active(self, stock)
  local load = down and room and self:LoadedRoom(room)
  return load ~= nil and down.room == room and down.generation == load.generation and down.mapState == load.mapState
end

function Game:CampaignActorlessDownSeats(room)
  local g = rom.game
  local run = g.CurrentRun
  local hero = run and run.Hero
  local generation = g.SessionState and g.SessionState.MapLoads
  local load = room and self:LoadedRoom(room)
  if not self.session or not Session.isAuthority(self.session) or not campaignRoomScope(load, generation)
    or not hero or not stockId(hero.ObjectId) or run.CurrentRoom ~= room
    or g.CurrentHubRoom or room.Leaving or load.mapState.HandlingDeath then return end
  if not self:CampaignPrimaryDown(room) then
    local read, alive = gameCall("IsAlive", { Id = hero.ObjectId })
    if not self:PrimaryAlive(room, hero) or not finite(hero.Health) or hero.Health <= 0 or not read or alive ~= true then return end
  end
  local roster = campaignRoster(self, load)
  if not roster then return end
  local seats = {}
  for seat = 1, 4 do
    if roster[seat].actorless then seats[#seats + 1] = seat end
  end
  return #seats > 0 and table.concat(seats, "/") or "none"
end

local function killWorld(self, campaign, seat)
  local g = rom.game
  local room = self:ActiveRoom(g)
  local load = room and self:LoadedRoom(room)
  local run = g.CurrentRun
  local hero = run and run.Hero
  if not load or room.Leaving or load.mapState.HandlingDeath or self.enterRequest
    or (g.CurrentHubRoom or run.CurrentRoom) ~= room or not stockName(room.Name)
    or type(room.Kills) ~= "table" or type(room.ActiveEncounters) ~= "table"
    or type(g.ActiveEnemies) ~= "table" or type(g.MapState) ~= "table"
    or type(hero) ~= "table" or not stockId(hero.ObjectId) then return end
  local world = { load = load, run = run, hero = hero, heroId = hero.ObjectId, map = g.MapState, enemies = g.ActiveEnemies,
    campaign = campaign, attacker = hero, attackerId = hero.ObjectId }
  if campaign then
    world.session = self.session
    world.reservations = campaignClearReservations(self)
    if not world.reservations then return end
  end
  local ok, alive = gameCall("IsAlive", { Id = hero.ObjectId })
  if not ok or alive ~= true then return end
  if self:PrimaryAlive(room, hero) then return not seat and world or nil end
  if campaign and self:CampaignPrimaryDown(room) and type(PrimaryDown.connectedSurvivor) == "function" then
    local attacker, _, survivorSeat = PrimaryDown.connectedSurvivor(self, g, load, seat)
    local roster = attacker and campaignRoster(self, load)
    if roster and roster[survivorSeat].id == attacker.ObjectId then
      world.attacker, world.attackerId, world.survivorSeat, world.roster = attacker, attacker.ObjectId, survivorSeat, roster
      return world
    end
  end
end

local function sameKillRoom(self, world)
  local g = rom.game
  local load, room = world.load, world.load.room
  return self.roomLoad == load and self.map == load.name and not self.enterRequest
    and g.CurrentRun == world.run and world.run.Hero == world.hero and world.hero.ObjectId == world.heroId
    and (room.Name == MAIN_HUB or not world.hero.IsDead)
    and (g.CurrentHubRoom or world.run.CurrentRoom) == room and not room.Leaving
    and g.SessionState and g.SessionState.MapLoads == load.generation
    and g.SessionMapState == load.mapState and load.mapState.DeferredObstacleInitializationFinished == true
    and not load.mapState.HandlingDeath and g.MapState == world.map and g.ActiveEnemies == world.enemies
end

local function sameKillAttacker(self, world)
  if not world.campaign then return true end
  local g, load = rom.game, world.load
  local room = load.room
  if not world.survivorSeat then
    local read, alive = gameCall("IsAlive", { Id = world.attackerId })
    return read and alive == true and self:PrimaryAlive(room, world.hero)
  end
  if not config or not config.stagePlayerSeats or type(PrimaryDown.connectedSurvivor) ~= "function" then return false end
  local attacker = PrimaryDown.connectedSurvivor(self, g, load, world.survivorSeat)
  return attacker == world.attacker and attacker.ObjectId == world.attackerId
end

local function sameKillRoster(self, world)
  return (not world.campaign or self.session == world.session and campaignClearReservations(self, world.reservations) ~= nil)
    and (not world.survivorSeat or campaignRoster(self, world.load, world.roster) ~= nil)
end

local function killRoomDeparted(world)
  local g = rom.game
  local generation = g.SessionState and g.SessionState.MapLoads
  return type(generation) == "number" and generation > world.load.generation
end

local function retireClear(request)
  -- Retail can drop suspended nonpersistent threads on room change.
  request.departedWorkers, request.departedInFlight = request.pending, request.workerInFlight
  request.pending = 0
end

local function groupIds(name)
  local ok, ids = gameCall("GetIds", { Name = name })
  if not ok or type(ids) ~= "table" then return end
  local members = {}
  for _, id in ipairs(ids) do
    if stockId(id) then members[id] = true end
  end
  return members
end

local function killTarget(self, world, id, unit, stockBoss)
  if not unit or unit == world.hero or id == world.heroId or unit.Charmed or unit.AlwaysTraitor
    or unit.TrainingTarget or not stockName(unit.Name) or unit.Name:match("^NPC_") then return false end
  for _, group in ipairs(unit.Groups or {}) do
    if group == "HeroTeam" or group == "NPCs" and not stockBoss or group == "Summons" then return false end
  end
  local states = GuestInput.states(self)
  for _, seat in ipairs(GuestInput.seats(self.hostSeat, self.session.slots, states)) do
    local state = states[seat]
    if state and state.room == world.load.room and state.load == world.load.generation
      and (state.id == id or state.actor == unit) then return false end
    local guest = GuestInput.actor(rom.data, seat)
    if guest and guest.load == world.load.generation and (guest.id == id or guest.actor == unit) then return false end
  end
  local args = { Id = id }
  local existsRead, exists = gameCall("IdExists", args)
  if not existsRead or type(exists) ~= "boolean" then return nil, "cannot read enemy existence" end
  if not exists then return false end
  local nameRead, name = gameCall("GetName", args)
  local aliveRead, alive = gameCall("IsAlive", args)
  local charmRead, charmed = gameCall("IsCharmed", args)
  if not nameRead or not stockName(name) or not aliveRead or type(alive) ~= "boolean"
    or not charmRead or type(charmed) ~= "boolean" then return nil, "cannot verify live enemy identity or allegiance" end
  return name == unit.Name and alive and not charmed
end

local function settleKill(request, outcome, reason)
  if request.pending == 0 then return end
  request.pending = request.pending - 1
  request[outcome] = request[outcome] + 1
  request.reason = request.reason or reason
end

-- Only the disposable Campaign and Guardian stages request this policy. The retail Damage path
-- owns threshold transitions, hit shields, phase changes and final death.
local function activeCampaignEncounter(room, encounter)
  if room.Encounter == encounter then return true end
  for _, active in pairs(room.ActiveEncounters) do
    if active == encounter then return true end
  end
  return false
end

local function campaignEncounter(g, world, unit)
  local room = world.load.room
  if unit.Encounter then return unit.Encounter end
  local encounter = room.Encounter
  if not encounter or unit.RoomRequiredObject or unit.DamageType == "Ally" or unit.DamageType == "Neutral" then return end
  if g.RequiredKillEnemies and g.RequiredKillEnemies[unit.ObjectId] == unit then return encounter end
  -- Several guardians are restored through ActivatePrePlaced, which does not
  -- attach unit.Encounter. The encounter's exact stock boss is still scoped.
  if unit.IsBoss and encounter.EncounterType == "Boss" and encounter.WipeEnemiesOnKill == unit.Name then
    return encounter
  end
end

local function campaignBoss(g, world, unit)
  local encounter = unit and campaignEncounter(g, world, unit)
  return encounter and encounter.InProgress and not encounter.Completed and unit.IsBoss
    and encounter.EncounterType == "Boss" and encounter.WipeEnemiesOnKill == unit.Name
end

local campaignDamageScalarFields = {
  "OnDamagedWeaponInterrupt", "OnHealthBufferDepleteFunctionName", "OnDeathFunctionName",
  "OnDeathThreadedFunctionName", "SpawnObstaclesOnDeath", "SpawnUnitOnDeath", "RespawnAtIdOnDeath",
  "EndSpawnEncounterOnDeath", "SkipDeathFunction", "Phases", "AIStages", "AIEndHealthThreshold",
  "AIEndGroupHealthThreshold", "HealthTicks", "IsPolymorphed", "UseGroupHealthBar", "IsBoss", "IsSuperElite",
}
local campaignDamageTableFields = {
  "OnDamagedFunctionNames", "OnDamagedEvents", "OnDamagedFireProjectiles", "OnDeathFireWeapons", "LastStands",
}

local function fishmanRotationEffect(g, unit, name)
  local weapons = g.WeaponData or {}
  local weapon = unit.Name == "FishmanMelee" and weapons.FishmanImpale
    or unit.Name == "FishmanMelee_Elite" and weapons.FishmanImpale_Elite
  return weapon and weapon.AIData and weapon.AIData.PreAttackRotationDampening == 0.04
    and name == unit.Name .. "PreAttackRotationDampening"
end

local function screamerAttackEffect(g, unit, name)
  if unit.Name ~= "Screamer" and unit.Name ~= "Screamer_Elite" then return false end
  local cone = g.WeaponData and g.WeaponData.ScreamerCone
  local ai = cone and cone.AIData
  if not ai then return false end
  local clearsOnHit = false
  for _, clear in ipairs(unit.ClearEffectsOnHitStun or {}) do
    if clear == name then clearsOnHit = true break end
  end
  if not clearsOnHit then return false end
  if name == unit.Name .. "PreAttackRotationDampening" then return ai.PreAttackRotationDampening == 0.8 end
  if name == unit.Name .. "FireRotationDampening" then return ai.FireRotationDampening == 0.25 end
  local definitions, effectType, duration, modifier
  if name == "ScreamerChargeSlow" then
    definitions, effectType, duration, modifier = ai.ApplyEffectsOnPreAttackStart, "SPEED", 1, 0.8
  elseif name == "ScreamerFireSlow" then
    definitions, effectType, duration, modifier = ai.ApplyEffectsOnWeaponFire, "SPEED", 3.8, 1.05
  elseif name == "ScreamerGrip" then
    definitions, effectType, duration, modifier = ai.ApplyEffectsOnWeaponFire, "GRIP", 3.8, 1.3
  else
    return false
  end
  for _, effect in ipairs(definitions or {}) do
    local data = effect.DataProperties
    if effect.EffectName == name and effect.ClearEffectOnHit == true and data and data.Type == effectType
      and data.Duration == duration and data.Modifier == modifier and data.HaltOnEnd == (effectType == "GRIP" and true or nil) then
      -- The remaining keys are written by the native weapon during application.
      for key in pairs(effect) do
        if key ~= "EffectName" and key ~= "ClearEffectOnHit" and key ~= "DataProperties"
          and key ~= "Id" and key ~= "DestinationId" then return false end
      end
      for key in pairs(data) do
        if key ~= "Type" and key ~= "Duration" and key ~= "Modifier"
          and key ~= "HaltOnEnd" and key ~= "TimeModifierFraction" then return false end
      end
      return data.TimeModifierFraction == nil or data.TimeModifierFraction == 1
    end
  end
  return false
end

local function campaignDamageMechanics(g, unit, encounter, witchAchievement, fishmanIntro, fishmanDeathWeapon, continuous)
  local screamerEffects
  for name in pairs(unit.ActiveEffects or {}) do
    local effect = g.EffectData and g.EffectData[name]
    if effect == nil and continuous and screamerAttackEffect(g, unit, name) then
      screamerEffects = screamerEffects or {}
      screamerEffects[name] = true
    elseif (effect == nil and not (fishmanIntro and fishmanRotationEffect(g, unit, name)))
      or effect and effect.OnDamagedFunctionName then
      return "ActiveEffects." .. (tostring(name):gsub("[^%w_.-]", "_")):sub(1, 50)
    end
  end
  -- The ordinary Screamer callback only wakes its retaliation movement.
  if unit.OnDamagedFunctionName and unit.OnDamagedFunctionName ~= "SurroundAIRetaliate" then
    return "OnDamagedFunctionName"
  end
  for _, field in ipairs(campaignDamageScalarFields) do
    if unit[field] and (field ~= "OnDeathFunctionName" or not witchAchievement) then return field end
  end
  for _, field in ipairs(campaignDamageTableFields) do
    if next(unit[field] or {}) and (field ~= "OnDeathFireWeapons" or not fishmanDeathWeapon) then return field end
  end
  if encounter.GroupHealth then return "GroupHealth" end
  if encounter.EncounterType == "Boss" then return "BossEncounter" end
  return nil, screamerEffects
end

-- Reviewed retail families. An elite attribute or a live callback can still
-- move any of these to the individual Damage path.
local ordinaryArmorNames = {
  Guard = true, Guard_Elite = true,
  Radiator = true, Radiator_Elite = true,
  Screamer = true, Screamer_Elite = true,
}

local generatedErebusArmor = {
  Mage = true, Mage_Elite = true,
  Brawler = true, Brawler_Elite = true,
  SiegeVine = true, SiegeVine_Elite = true,
}

local fishmanArmor = {
  FishmanMelee = true, FishmanMelee_Elite = true,
  FishmanRanged = true, FishmanRanged_Elite = true,
}

local oceanusArmor = {
  FishSwarmer = true, FishSwarmer_Elite = true,
  Turtle = true, Turtle_Elite = true,
  Radiator2 = true, Radiator2_Elite = true,
  FishmanRanged = true, FishmanRanged_Elite = true,
}

local defaultEncounterEvents = {
  "EncounterAudio", "HandleEnemySpawns", "CheckForAllEnemiesDead", "PostCombatAudio", "SpawnRoomReward",
}

local function hasDefaultEncounterEvents(encounter)
  local events = encounter.UnthreadedEvents
  if type(events) ~= "table" or #events ~= #defaultEncounterEvents or events.Threaded
    or next(encounter.ThreadedEvents or {}) or next(encounter.PreUnthreadedEvents or {})
    or next(encounter.PostUnthreadedEvents or {}) then return false end
  for i, name in ipairs(defaultEncounterEvents) do
    local event = events[i]
    if type(event) ~= "table" or event.FunctionName ~= name or next(event) ~= "FunctionName"
      or next(event, "FunctionName") then return false end
  end
  return true
end

local function stockFishmanIntro(g, room, encounter)
  if encounter.Name ~= "FishmanIntro" or encounter.Generated or encounter.EncounterType ~= "Default"
    or encounter.ForceEnd or type(encounter.SpawnWaves) ~= "table" or #encounter.SpawnWaves ~= 3
    or not room.Name:match("^G_Combat%d%d$") then return false end
  local data = g.EncounterData and g.EncounterData[encounter.Name]
  if not data or not hasDefaultEncounterEvents(data) or not hasDefaultEncounterEvents(encounter) then return false end
  for _, name in ipairs(room.LegalEncounters or {}) do
    if name == encounter.Name then return true end
  end
  return false
end

local generatedIntros = {
  F = { RadiatorIntro = true, ScreamerIntro = true },
  G = { FishSwarmerIntro = true, TurtleIntro = true },
}

local function stockGeneratedIntro(biome, encounter, data)
  local names = generatedIntros[biome]
  if not names or not names[encounter.Name] or not data or type(data.InheritFrom) ~= "table"
    or encounter.ForceEnd or data.InheritFrom[1] ~= "BaseIntroEncounter"
    or data.InheritFrom[2] ~= "Generated" .. biome or data.InheritFrom[3] then return false end
  -- SetupEncounter can substitute an enemy introduction after the normal
  -- room selection, so these need not be listed in room.LegalEncounters.
  return hasDefaultEncounterEvents(data) and hasDefaultEncounterEvents(encounter)
end

local function oceanusClear(room, encounter, continuous)
  return continuous == encounter and room.Encounter == encounter and room.Name:match("^G_Combat%d%d$") ~= nil
end

local function fishmanDeathWeapon(unit)
  -- Stock Kill still runs HandleDeathWeapon, including its warning and hit.
  local weapons = unit.OnDeathFireWeapons
  return (unit.Name == "FishmanRanged" or unit.Name == "FishmanRanged_Elite")
    and weapons and next(weapons) == 1 and weapons[1] == "FishmanRangedSelfDestruct" and next(weapons, 1) == nil
end

local function hecateChild(encounter)
  return encounter.Name == "HecateSpawns01" or encounter.Name == "HecateSpawns02"
end

local function hecateWitch(unit, encounter, continuous)
  return continuous == encounter and hecateChild(encounter)
    and (unit.Name == "LightRanged" or unit.Name == "LightRanged_Elite")
    and unit.OnDeathFunctionName == "CheckAchievement"
    and unit.OnDeathFunctionArgs and unit.OnDeathFunctionArgs.Name == "AchKillWitchAsSheep"
end

local function campaignOrdinaryWave(room, unit, encounter, witchAchievement, fishmanIntro)
  -- ActiveSpawns is the native roster of the current wave, including any
  -- survivor that the generated encounter deliberately carries forward.
  return (witchAchievement or room.Encounter == encounter and (fishmanIntro and fishmanArmor[unit.Name]
    or encounter.Generated == true and encounter.EncounterType == "Default"))
    and not encounter.ProximitySpawnTriggerType and not encounter.OnKillFunctionName
    and not encounter.WipeEnemiesOnKill and not encounter.WipeEnemiesOnKillAllTypes
    and stockId(encounter.CurrentWaveNum) and unit.Encounter == encounter
    and encounter.ActiveSpawns and encounter.ActiveSpawns[unit.ObjectId] == true
    and unit.ActivationFinished == true and not unit.CannotDieFromDamage
end

local function campaignFogDeath(g, world, unit, encounter)
  local room, id = world.load.room, unit.ObjectId
  if world.run.IsDreamRun
    or world.load.name ~= "F_MiniBoss02" or room.Name ~= "F_MiniBoss02"
    or room.Encounter ~= encounter or encounter.Name ~= "MiniBossFogEmitter" or encounter.CurrentWaveNum ~= 2
    or unit.Name ~= "FogEmitter_Elite" or unit.Encounter ~= encounter or unit.ActivationFinished ~= true
    or not g.RequiredKillEnemies or g.RequiredKillEnemies[id] ~= unit
    or not encounter.ActiveSpawns or encounter.ActiveSpawns[id] ~= true
    or not unit.DefaultAIData or unit.DefaultAIData.FogRadius ~= 725
    or not unit.AdditionalAIFunctions or unit.AdditionalAIFunctions[1] ~= "FogAI"
    or unit.CannotDieFromDamage or (unit.HitShields or 0) > 0 then return false end
  -- FogAI's sole protection is the unqualified stock Generic flag. The
  -- standalone elite has no phase to advance through Damage.
  local flags = unit.InvulnerableFlags or {}
  return flags.Generic == true and next(flags) == "Generic" and next(flags, "Generic") == nil
    or not next(flags) and not g.GetLifeDataValue({ Id = id, Property = "Invulnerable" })
end

-- Only reviewed, self-contained stock death entries belong here. A boss name
-- alone cannot authorize abbreviated combat (e.g. split-body guardians).
local fastGuardian = {
  F_Boss01 = { encounter = "BossHecate01", name = "Hecate", death = "HecateKillPresentation" },
  F_Boss02 = { encounter = "BossHecate02", name = "Hecate", death = "HecateKillPresentation" },
  G_Boss01 = { encounter = "BossScylla01", name = "Scylla", death = "ScyllaKillPresentation", group = true },
  G_Boss02 = { encounter = "BossScylla02", name = "Scylla", death = "ScyllaKillPresentation", group = true },
  H_Boss01 = { encounter = "BossInfestedCerberus01", name = "InfestedCerberus", death = "InfestedCerberusKillPresentation" },
  H_Boss02 = { encounter = "BossInfestedCerberus02", name = "InfestedCerberus", death = "InfestedCerberusKillPresentation" },
  I_Boss01 = { encounter = "BossChronos01", alternate = "BossChronos02", name = "Chronos", death = "ChronosKillPresentation" },
  N_Boss01 = { encounter = "BossPolyphemus01", name = "Polyphemus", death = "GenericBossKillPresentation" },
  N_Boss02 = { encounter = "BossPolyphemus02", name = "Polyphemus", death = "GenericBossKillPresentation" },
  O_Boss01 = { encounter = "BossEris01", name = "Eris", death = "ErisKillPresentation" },
  O_Boss02 = { encounter = "BossEris02", name = "Eris", death = "ErisKillPresentation" },
  P_Boss01 = { encounter = "BossPrometheus01", alternate = "BossPrometheus02", name = "Prometheus", death = "PrometheusKillPresentation" },
  Q_Boss01 = { encounter = "BossTyphonHead01", name = "TyphonHead", death = "TyphonHeadKillPresentation" },
  Q_Boss02 = { encounter = "BossTyphonHead02", name = "TyphonHead", death = "TyphonHeadKillPresentation" },
}

local function guardianDeathReady(g, unit, encounter, guard)
  if not guard.group then
    return not encounter.UseGroupHealthBar and not unit.UseGroupHealthBar
  end
  -- Scylla owns the group death notification. Stock Kill wipes the band
  -- before Scylla's callback ends the concert and restores the room.
  if encounter.UseGroupHealthBar ~= true or unit.GroupHealthBarOwner ~= true
    or not finite(encounter.GroupHealth) or encounter.GroupHealth <= 0
    or not g.AudioState or type(g.AudioState.MusicName) ~= "string"
    or not g.GameState or type(g.GameState.ScyllaDefeatMusicRecord) ~= "table" then return false end
  for _, id in ipairs(encounter.HealthBarUnitIds or {}) do
    if id == unit.ObjectId then return true end
  end
  return false
end

local function campaignGuardianDeath(g, world, unit, encounter)
  local room, roster = world.load.room, g.RequiredKillEnemies
  local guard = fastGuardian[world.load.name]
  return guard and not world.run.IsDreamRun and room.Name == world.load.name and room.Encounter == encounter
    and (encounter.Name == guard.encounter or guard.alternate and encounter.Name == guard.alternate)
    and encounter.EncounterType == "Boss"
    and encounter.WipeEnemiesOnKill == guard.name and not encounter.BossKillPresentation
    and unit.Name == guard.name and unit.IsBoss == true and unit.ActivationFinished == true
    and unit.OnDeathFunctionName == guard.death and type(unit.OnDeathFunctionArgs) == "table"
    and type(g[guard.death]) == "function" and not unit.SkipDeathFunction
    and not unit.RoomRequiredObject and not (world.map.RoomRequiredObjects or {})[unit.ObjectId]
    and unit.DamageType ~= "Ally" and unit.DamageType ~= "Neutral"
    and not unit.InTransition and not unit.EarlyExit and not unit.IsDead
    and finite(unit.Health) and unit.Health > 0 and roster and roster[unit.ObjectId] == unit
    and guardianDeathReady(g, unit, encounter, guard)
end

local function campaignKillMode(g, world, unit, encounter, continuous, guardianOwner)
  local room = world.load.room
  if not encounter or not activeCampaignEncounter(room, encounter) then return nil, "enemy_encounter_unconfirmed" end
  if config and config.stageName == "Guardian" and encounter ~= room.Encounter and not guardianOwner then
    return nil, "outside_guardian_encounter"
  end
  if not encounter.InProgress or encounter.Completed then return nil, "enemy_encounter_inactive" end
  -- Kill performs stock wipe, child-encounter cleanup, dialogue and signaling.
  -- Do not wait for an AI stage or its damage threshold to become available.
  if not continuous and (Guardian.configuration(config) or config and config.stageName == "Campaign")
    and campaignGuardianDeath(g, world, unit, encounter) then return "kill", nil, false, nil, true end
  if encounter.PreSpawning and not unit.IsAggroed then return nil, "enemy_pre_spawn_not_aggroed" end
  if unit.RoomRequiredObject or (world.map.RoomRequiredObjects or {})[unit.ObjectId]
    or unit.DamageType == "Ally" or unit.DamageType == "Neutral"
    or unit.ActivateFuseOnDeath then return nil, "enemy_script_object_or_ally" end
  if unit.IgnoreDamage or unit.CannotDieFromDamage and (unit.HealthTicks or 0) <= 0 then
    return nil, "enemy_damage_disabled"
  end
  if unit.IsDead or unit.Health ~= nil and (not finite(unit.Health) or unit.Health <= 0) then
    return nil, "enemy_health_unavailable"
  end
  if unit.InTransition or unit.ReachedAIStageEnd or unit.EarlyExit then return nil, "enemy_ai_transition" end
  -- Retail uses the same truth test for this optional native life property.
  local flags = next(unit.InvulnerableFlags or {})
  local untargetable = next(unit.UntargetableFlags or {})
  if not untargetable and type(g.GetLifeDataValue) == "function" and not continuous and config
    and config.stageName == "Campaign" and unit.Name == "FogEmitter_Elite"
    and campaignFogDeath(g, world, unit, encounter)
    and not campaignDamageMechanics(g, unit, encounter) then
    return "kill", nil, false, true
  end
  if flags then return nil, "enemy_invulnerable_flags" end
  if untargetable then return nil, "enemy_untargetable_flags" end
  if type(g.GetLifeDataValue) ~= "function" then return nil, "enemy_native_life_unavailable" end
  if g.GetLifeDataValue({ Id = unit.ObjectId, Property = "Invulnerable" }) then return nil, "enemy_native_invulnerable" end
  local witchAchievement = hecateWitch(unit, encounter, continuous)
  local fishmanIntro = continuous == encounter and stockFishmanIntro(g, room, encounter)
  local oceanus = oceanusClear(room, encounter, continuous)
  local protected, screamerEffects = campaignDamageMechanics(g, unit, encounter, witchAchievement, fishmanIntro,
    oceanus and fishmanDeathWeapon(unit), continuous == encounter)
  protected = protected or (room.Encounter and room.Encounter.GroupHealth)
  local armored = (unit.HitShields or 0) > 0 or (unit.HealthBuffer or 0) > 0
  local ordinaryWave = not protected and campaignOrdinaryWave(room, unit, encounter, witchAchievement, fishmanIntro)
  if protected or armored or screamerEffects then
    if not finite(unit.Health) or not finite(unit.MaxHealth) or unit.MaxHealth <= 0 then
      return nil, "enemy_health_unavailable"
    end
    if unit.Phases and not finite(unit.CurrentPhase) or unit.AIStages and not finite(unit.AIStageActive) then
      return nil, "enemy_phase_unconfirmed"
    end
    if type(g.Damage) ~= "function" then return nil, "stock_damage_unavailable" end
    return "damage", nil, ordinaryWave and (witchAchievement or fishmanIntro or ordinaryArmorNames[unit.Name]
      or continuous and generatedErebusArmor[unit.Name] or oceanus and oceanusArmor[unit.Name]), nil, nil,
      ordinaryWave and screamerEffects
  end
  -- SetupUnit exposes the native unit before its activation presentation
  -- finishes, then initializes Health. Stock Kill does not require Health;
  -- an ordinary native-live unit still needs confirmed activation.
  if unit.Health == nil and unit.ActivationFinished ~= true then return nil, "enemy_activation_pending" end
  return "kill", nil, ordinaryWave
end

local function campaignKillTarget(g, world, unit, continuous)
  local room = world.load.room
  local encounter = campaignEncounter(g, world, unit)
  local owner = Guardian.spawnOwner(g, room, encounter)
  local mode, reason, ordinaryWave, fogDeath, guardianDeath, screamerEffects =
    campaignKillMode(g, world, unit, encounter, continuous, owner)
  if not mode then return nil, reason end
  return { mode = mode, encounter = encounter, wave = encounter.CurrentWaveNum,
    guardianOwner = owner, guardianActor = owner and owner.ObjectId, guardianParent = owner and room.Encounter,
    ordinaryWave = ordinaryWave == true, fogDeath = fogDeath == true, guardianDeath = guardianDeath == true,
    screamerEffects = screamerEffects,
    phase = not guardianDeath and unit.CurrentPhase or nil, stage = not guardianDeath and unit.AIStageActive or nil,
    threshold = not guardianDeath and unit.AIEndHealthThreshold or nil }
end

local function campaignWaveTargets(targets, anchor, method)
  local kills, ordinary, armor = {}, {}, false
  for _, target in ipairs(targets) do
    if not method and target.guardianDeath then return { target, method = "guardianKill" } end
    if target.encounter == anchor.encounter and target.wave == anchor.wave then
      if target.mode == "kill" and not target.guardianDeath then kills[#kills + 1] = target end
      if target.ordinaryWave then
        ordinary[#ordinary + 1] = target
        armor = armor or target.mode == "damage"
      end
    end
  end
  if method ~= "kill" and armor then
    ordinary.method = "ordinary"
    return ordinary
  end
  if method ~= "ordinary" and #kills > 0 then
    kills.method = "kill"
    return kills
  end
  if method then return {} end
  return { anchor, method = "damage" }
end

local function killTargets(self, world, campaign, group, continuous)
  local g = rom.game
  local room = world.load.room
  local oceanus = continuous and oceanusClear(room, continuous, continuous)
  local members, heroes = groupIds("EnemyTeam"), groupIds("HeroTeam")
  if not members or not heroes then return nil, "cannot read EnemyTeam or HeroTeam" end
  local targets, blocked, liveCount, protected = {}, {}, 0
  for id in pairs(members) do
    local unit = not heroes[id] and activeEnemy(world.enemies, id)
    local eligible, reason = killTarget(self, world, id, unit, campaign and campaignBoss(g, world, unit))
    if eligible == nil then return nil, reason .. " id=" .. id end
    if eligible then
      liveCount = liveCount + 1
      local target
      if campaign then target, reason = campaignKillTarget(g, world, unit, continuous) else target = {} end
      if continuous and unit.Encounter == continuous and (continuous.ActiveSpawns or {})[id] then
        local phase = unit.IsBoss or unit.IsSuperElite or unit.Phases or unit.AIStages or unit.UseGroupHealthBar
          or unit.AIEndHealthThreshold or unit.AIEndGroupHealthThreshold
        local script = unit.RoomRequiredObject or unit.ActivateFuseOnDeath or unit.HealthTicks
          or unit.EndSpawnEncounterOnDeath or next(unit.LastStands or {})
        local mechanism = campaignDamageMechanics(g, unit, continuous, hecateWitch(unit, continuous, continuous),
          stockFishmanIntro(g, room, continuous), oceanus and fishmanDeathWeapon(unit), true)
          or unit.ActivateFuseOnDeath and "ActivateFuseOnDeath"
          or unit.RoomRequiredObject and "RoomRequiredObject"
          or target and not target.ordinaryWave and (target.mode == "damage" and "unclassified_armor" or "ordinary_scope")
        if mechanism and (unit.ActivationFinished or phase or script) then
          local guard = { id = id, name = unit.Name, reason = mechanism, handoff = not (phase or script) }
          -- A phase or encounter-driving target can affect the whole batch.
          if not guard.handoff then return nil, "stock_encounter_clear_protected_enemy", guard end
          if not protected or id < protected.id then protected = guard end
          target = nil
        end
      end
      if continuous and target and not target.ordinaryWave then target = nil end
      if target then
        target.id, target.unit = id, unit
        if world.survivorSeat then
          target.survivorSeat, target.survivorActor = world.survivorSeat, world.attackerId
        end
        targets[#targets + 1] = target
      else
        blocked[id] = { name = unit.Name, reason = reason, encounter = unit.Encounter and unit.Encounter.Name,
          aggroed = unit.IsAggroed == true, hp = unit.Health, maxHp = unit.MaxHealth,
          activated = unit.ActivationFinished == true, aiStage = unit.AIStageActive }
      end
    end
  end
  table.sort(targets, function(a, b) return a.id < b.id end)
  if continuous then
    if #targets == 0 and protected then return nil, "stock_encounter_clear_protected_enemy", protected end
    targets.method, targets.reservations = "ordinary", world.reservations
  elseif campaign and targets[1] then
    targets = campaignWaveTargets(targets, group and group[1] or targets[1], group and (group.method or group[1].mode))
    targets.reservations = world.reservations
  end
  return targets, nil, blocked, liveCount
end

function Game:CampaignKillTargets(generation)
  if not self.session or not Session.isAuthority(self.session) then return nil, "requires local authority" end
  if not Guardian.configuration(config) and (not config or config.stageName ~= "Campaign" or not config.stagePlayerSeats) then
    return nil, "campaign room unavailable"
  end
  local world = killWorld(self, true)
  if not phaseAwareKillScope(world and world.load, generation) then return nil, "campaign room unavailable" end
  return killTargets(self, world, true)
end

local function sameGuardianOwner(a, b)
  return a.guardianOwner == b.guardianOwner and a.guardianActor == b.guardianActor
    and a.guardianParent == b.guardianParent
end

local function sameCampaignTargets(a, b)
  if not a or #a ~= #b then return false end
  for i, x in ipairs(a) do
    local y = b[i]
    if x.unit ~= y.unit or x.id ~= y.id or x.mode ~= y.mode or x.encounter ~= y.encounter or not sameGuardianOwner(x, y)
      or x.guardianDeath ~= y.guardianDeath or x.wave ~= y.wave
      or x.phase ~= y.phase or x.stage ~= y.stage or x.threshold ~= y.threshold then return false end
  end
  return true
end

local function damageCampaignEnemy(g, world, target)
  local unit = target.unit
  local amount = unit.Health + (unit.HealthBuffer or 0) + 1
  local encounter = target.encounter
  for _, threshold in pairs(g.MapState.GroupHealthWaiters or {}) do
    if finite(threshold) and finite(encounter.GroupHealth) and finite(encounter.GroupMaxHealth) then
      local gap = encounter.GroupHealth - encounter.GroupMaxHealth * threshold
      if gap > 0 then amount = math.min(amount, gap + 1) end
    end
  end
  if finite(unit.AIEndHealthThreshold) and finite(unit.MaxHealth) then
    local gap = unit.Health - unit.MaxHealth * unit.AIEndHealthThreshold
    amount = math.min(amount, math.max(1, gap + 1))
  end
  g.Damage(unit, { DamageAmount = amount, AttackerTable = world.attacker, AttackerId = world.attackerId,
    Victim = unit, triggeredById = target.id, SkipDestroy = unit.SkipDestroy })
end

local function stockArtemisEncounter(biome, name)
  if biome ~= "F" and biome ~= "G" and biome ~= "N" then return false end
  return name == "ArtemisCombat" .. biome or name == "ArtemisCombat" .. biome .. "2"
end

local function hasProtectedEncounterObject(g, lease)
  local required = lease.world.map.RoomRequiredObjects or {}
  local id, object = next(required)
  if not id then return false end
  local encounter = lease.encounter
  -- HandleArtemisSpawn registers this same stock ally while Use is disabled.
  -- The post-combat AI, loot interaction and exit checks retain its record.
  if not lease.artemis or not stockId(id) or id ~= encounter.ArtemisId or next(required, id)
    or type(object) ~= "table" or object.ObjectId ~= id or object.Name ~= "NPC_Artemis_Field_01"
    or object.RequiredRoomInteraction ~= true or object.OnUsedFunctionName ~= "UseLoot"
    or lease.world.enemies[id] ~= object or (encounter.ActiveSpawns or {})[id]
    or (g.RequiredKillEnemies or {})[id] then return true end
  local args = { Id = id }
  local named, name = gameCall("GetName", args)
  local checked, useable = gameCall("IsUseable", args)
  return not named or name ~= object.Name or not checked or useable ~= false
end

local function hecateDefeated(self, g, world, defeat)
  if not defeat or defeat.load ~= world.load or defeat.run ~= world.run
    or defeat.session ~= world.session or defeat.parent ~= world.load.room.Encounter
    or not campaignClearReservations(self, defeat.members) then
    return false
  end
  local boss = defeat.actor
  return boss.IsDead == true and world.enemies[boss.ObjectId] == nil
    and not (g.RequiredKillEnemies or {})[boss.ObjectId]
end

local function protectsFatesPin(g, world)
  if not (world.map.UsedBlockDeath or world.load.room.UsedBlockDeath or g.HeroHasTrait("BlockDeathKeepsake")) then
    return false
  end
  -- Outside the native Fates attempt, stock completion can cancel an
  -- active Pin timer. The native countdown and death logic still own it.
  return not (g.NamedRequirementsData and g.NamedRequirementsData.TrueFatesQuestCanBeCompleted
    and type(g.IsGameStateEligible) == "function" and g.IsGameStateEligible(nil,
      { NamedRequirements = { "TrueFatesQuestCanBeCompleted" } }) == false)
end

local function encounterClearScope(self, lease)
  local g, world, encounter = rom.game, lease.world, lease.encounter
  local load, room = world.load, world.load.room
  if self.CampaignEncounterTargets ~= lease.runtime or self.KillAll ~= lease.kill then
    return "stock_encounter_clear_reloaded"
  end
  if not campaignRoomScope(load, load.generation) or not sameKillRoom(self, world)
    or room.Encounter ~= (lease.parent or encounter) or encounter.Name ~= lease.name or world.run.IsDreamRun
    or (lease.defeat and (not hecateDefeated(self, g, world, lease.defeat) or encounter.ForceEnd
      or not encounter.Completed and not activeCampaignEncounter(room, encounter)))
    or (lease.fishman and not stockFishmanIntro(g, room, encounter))
    or (lease.generatedIntro and not stockGeneratedIntro(lease.biome, encounter,
      g.EncounterData and g.EncounterData[lease.name]))
    or (not lease.defeat and not lease.fishman and (encounter.Generated ~= true or encounter.EncounterType ~= "Default")) then
    return "stock_encounter_clear_scope_changed"
  end
  if not sameKillRoster(self, world) or not campaignRoster(self, load, lease.roster) then
    return "stock_clear_roster_changed"
  end
  if not sameKillAttacker(self, world) or not finite(world.attacker.Health) or world.attacker.Health <= 0 then
    return "stock_clear_attacker_changed"
  end
  if not stockId(encounter.CurrentWaveNum) or lease.parent and encounter.CurrentWaveNum ~= 1
    or lease.fishman and (encounter.CurrentWaveNum > 3 or encounter.Completed and encounter.CurrentWaveNum ~= 3)
    or encounter.CurrentWaveNum < lease.wave
    or encounter.CurrentWaveNum > lease.wave + 1 then return "stock_encounter_clear_wave_changed" end
  if load.mapState.IsPaused or world.map.IsPaused then return "stock_encounter_clear_paused" end
  if encounter.Completed == true then return "stock_encounter_clear_completed" end
  if g.PlayingTextLines or type(g.GetTopScreen) ~= "function" or g.GetTopScreen() then
    return "stock_encounter_clear_presentation"
  end
  if protectsFatesPin(g, world)
    or encounter.ProximitySpawnTriggerType or encounter.OnKillFunctionName or encounter.WipeEnemiesOnKill
    or encounter.WipeEnemiesOnKillAllTypes or encounter.GroupHealth
    or encounter.InProgress and hasProtectedEncounterObject(g, lease) then
    return "stock_encounter_clear_protected_room"
  end
  for _, active in pairs(room.ActiveEncounters) do
    if active ~= encounter and active ~= lease.parent and active.InProgress and not active.Completed
      and (not lease.defeat or not hecateChild(active)) then
      return "stock_encounter_clear_protected_room"
    end
  end
end

function Game:CampaignEncounterTargets(generation, lease, scopeOnly)
  local g = rom.game
  if not lease then
    if not self.session or not Session.isAuthority(self.session)
      or type(g.GetTopScreen) ~= "function" or type(g.HeroHasTrait) ~= "function" then return end
    local world = killWorld(self, true)
    local load = world and world.load
    if not campaignRoomScope(load, generation) or world.run.IsDreamRun then return end
    local room = load.room
    -- Fields, ships and Olympus have extra stock objectives or wave scripts.
    local biome = load.name:match("^([FGINQ])_Combat%d%d$")
    local encounter, defeat = room.Encounter, self.campaignHecateDefeat
    if hecateDefeated(self, g, world, defeat) and encounter.InProgress and not encounter.Completed then
      for _, child in ipairs(room.ActiveEncounters) do
        if hecateChild(child) and child.CurrentWaveNum == 1 and child.InProgress and not child.Completed and not child.ForceEnd then
          encounter = child
          break
        end
      end
    end
    if encounter == room.Encounter then defeat = nil end
    local data = encounter and g.EncounterData and g.EncounterData[encounter.Name]
    local artemis = biome and encounter and stockArtemisEncounter(biome, encounter.Name)
    local fishman = biome == "G" and data and stockFishmanIntro(g, room, encounter)
    local generatedIntro = biome and data and stockGeneratedIntro(biome, encounter, data)
    local generated = biome and data and (artemis or generatedIntro or encounter.Name == "Generated" .. biome)
      and encounter.Generated == true and encounter.EncounterType == "Default"
    if not (generated or fishman or defeat and data and encounter.CurrentWaveNum == 1) or encounter.InProgress ~= true
      or not stockId(encounter.CurrentWaveNum) or type(encounter.ActiveSpawns) ~= "table" then return end
    local roster = campaignRoster(self, load)
    if not roster or roster[world.survivorSeat or self.hostSeat].id ~= world.attackerId then return end
    lease = { world = world, encounter = encounter, name = encounter.Name, wave = encounter.CurrentWaveNum, roster = roster,
      artemis = artemis, fishman = fishman, generatedIntro = generatedIntro, biome = biome,
      defeat = defeat, parent = defeat and defeat.parent,
      runtime = self.CampaignEncounterTargets, kill = self.KillAll }
  end
  local reason = encounterClearScope(self, lease)
  if reason then return nil, reason end
  if scopeOnly or not lease.encounter.InProgress or not self:InputAllowed() then return {}, nil, lease end
  local targets, blocked, protected = killTargets(self, lease.world, true, nil, lease.encounter)
  return targets, blocked, lease, not targets and protected or nil
end

function Game:KillAll(campaignGeneration, expectedTargets, encounterLease)
  if not self.session or not Session.isAuthority(self.session) then return nil, "requires local authority" end
  local prior = self:KillAllReceipt()
  if prior and prior.pending > 0 then return nil, "request=" .. prior.id .. " still scheduled" end
  local g = rom.game
  local schedule, kill = g.thread, g.Kill
  if type(schedule) ~= "function" or type(kill) ~= "function" then return nil, "stock Kill or scheduler unavailable" end
  local first = campaignGeneration ~= nil and expectedTargets and expectedTargets[1]
  local guardianStage = config and config.stageName == "Guardian"
  if guardianStage and campaignGeneration == nil then return nil, "Guardian requires a live phase-aware offer" end
  if campaignGeneration ~= nil and not Guardian.configuration(config)
    and (not config or config.stageName ~= "Campaign" or not config.stagePlayerSeats) then
    return nil, "campaign room unavailable"
  end
  local world = encounterLease and encounterLease.world or killWorld(self, campaignGeneration ~= nil, first and first.survivorSeat)
  if not world then return nil, "wait for a loaded room and live hero" end
  if campaignGeneration ~= nil and not phaseAwareKillScope(world.load, campaignGeneration) then
    return nil, "campaign room unavailable"
  end
  if first and (first.survivorSeat ~= world.survivorSeat
    or world.survivorSeat and first.survivorActor ~= world.attackerId) then
    return nil, "campaign survivor changed"
  end
  if first and expectedTargets.reservations and not campaignClearReservations(self, expectedTargets.reservations) then
    return nil, "stock_clear_roster_changed"
  end
  local method = first and (expectedTargets.method or first.mode)
  local group = (method == "kill" or method == "ordinary") and expectedTargets or nil
  local reason = encounterLease and encounterClearScope(self, encounterLease)
  if reason then return nil, reason end
  local targets
  targets, reason = killTargets(self, world, campaignGeneration ~= nil, group, encounterLease and encounterLease.encounter)
  if not targets then return nil, reason end
  if campaignGeneration ~= nil and (not first or #targets == 0 or method ~= targets.method
    or not sameGuardianOwner(first, targets[1])
    or (not group or encounterLease) and not sameCampaignTargets(expectedTargets, targets)) then
    return nil, "campaign enemy scope changed"
  end
  local request = { id = prior and prior.id + 1 or 1, room = world.load.name,
    total = #targets, pending = #targets, completed = 0, skipped = 0, failed = 0, canceled = 0, world = world }
  if world.campaign then
    request.workerStarted, request.workerReturned, request.workerInFlight = 0, 0, 0
  end
  if method == "ordinary" then
    request.killTargets, request.damageTargets, request.killResolved, request.damageResolved = 0, 0, 0, 0
    for _, target in ipairs(targets) do
      local key = target.mode == "damage" and "damageTargets" or "killTargets"
      request[key] = request[key] + 1
    end
  end
  if encounterLease then request.deaths, request.armorSteps = 0, 0 end
  self.killAllRequest = request

  -- Stock thread starts immediately and retains a coroutine when Kill yields.
  -- Schedule from the fixed snapshot because even its first resume can change ActiveEnemies.
  for _, target in ipairs(targets) do
    local ok = pcall(schedule, function()
      if request.pending == 0 then return end
      if world.campaign and killRoomDeparted(world) then
        retireClear(request)
        return
      end
      if not sameKillRoom(self, world)
        or guardianStage and not Guardian.room(config, g, world.load, campaignGeneration) then
        settleKill(request, "canceled", "room changed or became unavailable")
        return
      end
      if not sameKillAttacker(self, world) then
        request.attackerChanged = true
        settleKill(request, "canceled", "stock_clear_attacker_changed")
        return
      end
      if not sameKillRoster(self, world) then
        request.rosterChanged = true
        settleKill(request, "canceled")
        return
      end
      if encounterLease then
        local reason = encounterClearScope(self, encounterLease)
        if reason then
          settleKill(request, reason == "stock_encounter_clear_completed" and "skipped" or "canceled", reason)
          return
        end
        if not self:InputAllowed() or not encounterLease.encounter.InProgress
          or target.wave ~= encounterLease.encounter.CurrentWaveNum then
          settleKill(request, "skipped")
          return
        end
      end
      local team, currentHeroes = groupIds("EnemyTeam"), groupIds("HeroTeam")
      if not team or not currentHeroes then
        settleKill(request, "failed", "cannot re-read EnemyTeam or HeroTeam")
        return
      end
      if not team[target.id] or currentHeroes[target.id] or activeEnemy(world.enemies, target.id) ~= target.unit then
        settleKill(request, "skipped")
        return
      end
      local eligible, reason = killTarget(self, world, target.id, target.unit,
        campaignGeneration ~= nil and campaignBoss(g, world, target.unit))
      if eligible == nil then
        settleKill(request, "failed", reason .. " id=" .. target.id)
        return
      end
      if not eligible then
        settleKill(request, "skipped")
        return
      end
      local returned, err, effectCleared
      local mode, screamerEffects = target.mode, target.screamerEffects
      local buffer, shields = target.unit.HealthBuffer, target.unit.HitShields
      if campaignGeneration ~= nil then
        local current = phaseAwareKillScope(world.load, campaignGeneration)
          and campaignKillTarget(g, world, target.unit, encounterLease and encounterLease.encounter)
        if not current or current.mode ~= target.mode and not (screamerEffects or current.screamerEffects)
          or method == "ordinary" and not current.ordinaryWave
          or current.encounter ~= target.encounter or not sameGuardianOwner(current, target)
          or current.phase ~= target.phase or current.stage ~= target.stage or current.wave ~= target.wave
          or current.threshold ~= target.threshold or current.fogDeath ~= target.fogDeath
          or current.guardianDeath ~= target.guardianDeath
          or target.guardianDeath and not self:InputAllowed() then
          settleKill(request, "canceled", "campaign enemy phase or eligibility changed")
          return
        end
        mode, screamerEffects = current.mode, current.screamerEffects
        if method == "ordinary" and mode ~= target.mode then
          local from = target.mode == "damage" and "damageTargets" or "killTargets"
          local to = mode == "damage" and "damageTargets" or "killTargets"
          request[from], request[to] = request[from] - 1, request[to] + 1
        end
      end
      if world.campaign then
        request.workerStarted, request.workerInFlight = request.workerStarted + 1, request.workerInFlight + 1
      end
      if mode == "damage" then
        local hp, ticks = target.unit.Health, target.unit.HealthTicks
        returned, err = pcall(damageCampaignEnemy, g, world, target)
        if encounterLease and returned then
          returned = target.unit.IsDead == true or (target.unit.HealthBuffer or 0) < (buffer or 0)
            or (target.unit.HitShields or 0) < (shields or 0)
          if not returned then
            for name in pairs(screamerEffects or {}) do
              if not (target.unit.ActiveEffects or {})[name] then effectCleared = true break end
            end
            err = "stock damage made no armor or death progress"
          end
        elseif returned and not target.unit.IsDead and target.unit.CurrentPhase == target.phase
          and target.unit.AIStageActive == target.stage
          and target.unit.Health == hp and target.unit.HealthBuffer == buffer
          and target.unit.HitShields == shields and target.unit.HealthTicks == ticks then
          returned, err = false, "stock damage made no health or phase progress"
        end
      else
        -- Preserve the stock victim's presentation identity and body-retention flag.
        local args = { triggeredById = target.id, SkipDestroy = target.unit.SkipDestroy }
        if world.survivorSeat or encounterLease or target.fogDeath or target.guardianDeath then
          args.AttackerTable, args.AttackerId = world.attacker, world.attackerId
        end
        local required = (target.fogDeath or target.guardianDeath) and g.RequiredKillEnemies
        local kills = target.guardianDeath and (world.load.room.Kills[target.unit.Name] or 0)
        returned, err = pcall(kill, target.unit, args)
        if returned and target.fogDeath and (target.unit.IsDead ~= true
          or world.enemies[target.id] ~= nil or required[target.id] ~= nil
          or target.encounter.ActiveSpawns[target.id]) then
          returned, err = false, "stock Kill did not retire the required fog enemy"
        elseif returned and target.guardianDeath then
          if target.unit.IsDead == true and world.enemies[target.id] == nil and required[target.id] == nil
            and world.load.room.Kills[target.unit.Name] == kills + 1 then
            request.targetDead = true
            if target.unit.Name == "Hecate" and (world.load.name == "F_Boss01" or world.load.name == "F_Boss02") then
              self.campaignHecateDefeat = { load = world.load, run = world.run, parent = target.encounter, session = world.session,
                actor = target.unit, members = world.reservations }
            end
          else
            returned, err = false, "stock Kill did not retire the required guardian"
          end
        elseif method == "ordinary" and returned and not target.unit.IsDead then
          returned, err = false, "stock Kill made no death progress"
        end
      end
      -- A receipt can retire this scope while a suspended stock call drains.
      if request.pending == 0 then return end
      if world.campaign then
        if killRoomDeparted(world) then
          retireClear(request)
          return
        end
        request.workerReturned, request.workerInFlight = request.workerReturned + 1, request.workerInFlight - 1
        if sameKillRoom(self, world) then
          if not sameKillAttacker(self, world) then request.attackerChanged = true end
          if not sameKillRoster(self, world) then request.rosterChanged = true end
        end
      end
      if returned then
        if encounterLease then
          local key = target.unit.IsDead and "deaths" or "armorSteps"
          request[key] = request[key] + 1
        end
        if method == "ordinary" then
          local key = mode == "damage" and "damageResolved" or "killResolved"
          request[key] = request[key] + 1
        end
        settleKill(request, "completed")
      elseif effectCleared then
        -- Stock hit-stun cleared a reviewed attack effect; no armor or death credit.
        settleKill(request, "skipped")
      else
        local detail = tostring(err):gsub("%c", " "):sub(1, 200)
        local path = mode == "damage" and "Damage" or "Kill"
        settleKill(request, "failed", "stock " .. path .. " failed id=" .. target.id .. " " .. detail)
      end
    end)
    if not ok then settleKill(request, "failed", "stock scheduler failed id=" .. target.id) end
  end
  return request.id
end

function Game:KillAllReceipt()
  local request = self.killAllRequest
  if not request then return end
  local measured = request.workerStarted ~= nil
  if request.pending > 0 then
    local world = request.world
    if measured then
      if killRoomDeparted(world) then
        retireClear(request)
      elseif sameKillRoom(self, world) then
        if not sameKillAttacker(self, world) then request.attackerChanged = true end
        if not sameKillRoster(self, world) then request.rosterChanged = true end
      end
    elseif not sameKillRoom(self, world) or not sameKillAttacker(self, world) or not sameKillRoster(self, world) then
      request.canceled = request.canceled + request.pending
      request.pending = 0
      request.reason = request.reason or "room changed before stock Kill returned"
    end
  end
  if request.pending == 0 then request.world = nil end
  local state = "completed"
  if request.pending > 0 then
    state = "scheduled"
  elseif request.failed + request.canceled > 0 or request.attackerChanged or request.rosterChanged or request.departedWorkers then
    state = "failed"
  elseif request.total == 0 then
    state = "empty"
  end
  local reason = request.departedWorkers and "stock_clear_room_departed"
    or request.attackerChanged and "stock_clear_attacker_changed"
    or request.rosterChanged and "stock_clear_roster_changed" or request.reason
  local receipt = { id = request.id, room = request.room, total = request.total, pending = request.pending,
    completed = request.completed, skipped = request.skipped, failed = request.failed, canceled = request.canceled,
    reason = reason, state = state }
  if measured then
    receipt.workerPending = request.departedWorkers or request.pending
    receipt.workerInFlight = request.departedInFlight or request.workerInFlight
    receipt.workerStarted, receipt.workerReturned = request.workerStarted, request.workerReturned
    receipt.workerSettled = receipt.workerPending == 0 and receipt.workerInFlight == 0
  end
  receipt.killTargets, receipt.damageTargets = request.killTargets, request.damageTargets
  receipt.killResolved, receipt.damageResolved = request.killResolved, request.damageResolved
  receipt.deaths, receipt.armorSteps = request.deaths, request.armorSteps
  receipt.targetDead = request.targetDead
  return receipt
end

local function held(readControl, name)
  return readControl({ Name = name }) and 1 or 0
end

function Game:ReadLocalInput()
  local game = rom and rom.game
  local readControl = game and game.IsControlDown
  if type(readControl) ~= "function" then
    return nil, "native control readback is unavailable"
  end
  if not self:HeroId() then
    return nil, "local hero is unavailable"
  end

  return {
    moveX = held(readControl, "Right") - held(readControl, "Left"),
    moveY = held(readControl, "Down") - held(readControl, "Up"),
    buttons = held(readControl, "Attack1") * Actions.bit("Attack1")
      + held(readControl, "Attack2") * Actions.bit("Attack2")
      + held(readControl, "Use") * Actions.bit("Use"),
  }
end

function Game:PushInput(playerId, frame)
  local guest = playerId ~= self.hostSeat and rom and GuestInput.supports(rom.data, playerId)
  if playerId ~= self.hostSeat and not guest then
    return false, "seat " .. tostring(playerId) .. " has no native player input slot"
  end
  if not rom or not rom.data or not rom.data.h2t_active_submit then
    return false, "the retail Lua API cannot submit native player movement"
  end
  if not self.session or not Messages.validInput(frame, Session.capacity(self.session)) or frame.playerId ~= playerId then
    return false, "invalid input frame for host seat"
  end
  if guest then
    local down = PrimaryDown.active(self, rom.game)
    if down then
      local use = Actions.bit("Use")
      local slot = self.session.slots[playerId]
      local generation = slot and (slot.connectionGeneration or 1)
      down.guestUse = down.guestUse or {}
      local old = down.guestUse[playerId]
      local pressed = frame.buttons >= use and frame.buttons <= use + 3 and frame.aimX == 0 and frame.aimY == 0
      down.guestUse[playerId] = pressed and { slot = slot, generation = generation } or nil
      if pressed then
        local edge = not old or old.slot ~= slot or old.generation ~= generation
        if edge and PrimaryDown.choose(self, rom.game, playerId, frame.moveY) then return true end
        local move = Input.frame(frame.tick, playerId, { moveX = frame.moveX, moveY = frame.moveY,
          buttons = frame.buttons - use }, frame.seq)
        local accepted, reason = GuestInput.submit(self, move)
        if not accepted or not edge then return accepted, reason end
        return self:UseWhilePrimaryDown(playerId)
      end
    end
    return GuestInput.submit(self, frame)
  end
  return HostInput.submit(self, frame)
end

function Game:StagePrimaryDown()
  if not config or config.stageName ~= "RoomBoundary" or config.stageBoundary ~= "HandoffPrimaryDown"
    or not config.stagePlayerSeats then return false, "downed primary fixture required" end
  return PrimaryDown.stage(self, rom.game, config.stageMap)
end

function Game:CampaignSurvivorUse(generation, seat, prior)
  local stock = rom.game
  local room = self:ActiveRoom(stock)
  local load = room and self:LoadedRoom(room)
  if not self.session or not Session.isAuthority(self.session)
    or not campaignRoomScope(load, generation) or not self:CampaignPrimaryDown(room)
    or room.Leaving
    or type(PrimaryDown.campaignUseTargets) ~= "function"
    or type(PrimaryDown.connectedSurvivor) ~= "function" then return nil, "stock_survivor_use_scope_unavailable" end
  if not self:InputAllowed() then return nil, "stock_input_blocked" end
  if stock.GetTopScreen and stock.GetTopScreen() then return nil, "stock_presentation_active" end
  local actor, slot, actingSeat = PrimaryDown.connectedSurvivor(self, stock, load, seat)
  if not actor then return nil, "stock_living_survivor_unavailable" end
  if prior and (prior.owner ~= self or prior.load ~= load or prior.run ~= stock.CurrentRun
      or prior.actor ~= actor or prior.slot ~= slot or prior.seat ~= actingSeat) then
    return nil, "stock_survivor_binding_changed"
  end
  local roster = campaignRoster(self, load, prior and prior.roster)
  if not roster or roster[actingSeat].actorless or roster[actingSeat].id ~= actor.ObjectId then
    return nil, "stock_survivor_roster_unconfirmed"
  end
  local targets, range, blocked = PrimaryDown.campaignUseTargets(stock)
  return { owner = self, load = load, run = stock.CurrentRun, actor = actor, slot = slot,
    seat = actingSeat, roster = roster, targets = targets, range = range, blocked = blocked }
end

function Game:UseWhilePrimaryDown(seat, targetId, lease)
  local stock = rom.game
  if not lease then return PrimaryDown.use(self, stock, seat, targetId) end
  local original = lease.targets and lease.targets[targetId]
  if lease.owner ~= self or lease.seat ~= seat or lease.useStarted or not original then
    return false, "campaign survivor use scope unavailable"
  end
  local checked = self:CampaignSurvivorUse(lease.load.generation, seat, lease)
  local entry = checked and checked.targets[targetId]
  if not entry or entry.object ~= original.object or entry.handler ~= original.handler
    or entry.zeroCosts ~= original.zeroCosts then
    return false, "campaign stock use target changed"
  end
  local used, reason = PrimaryDown.use(self, stock, seat, targetId, function(target, actor)
    local current = self:CampaignSurvivorUse(lease.load.generation, seat, lease)
    local entry = current and current.targets[targetId]
    if not entry or entry.handler ~= original.handler or entry.zeroCosts ~= original.zeroCosts
      or entry.object ~= target or target ~= original.object
      or actor ~= lease.actor or lease.dispatched then return false end
    lease.dispatched = true
    return true
  end)
  if used then lease.useStarted = true end
  return used, reason
end

function Game:InputOwner()
  if not self.session or not Session.isAuthority(self.session) then return end
  local g = rom.game
  local run = g.CurrentRun
  local hero, room = run and run.Hero, self:ActiveRoom(g)
  local load = g.SessionState and g.SessionState.MapLoads
  local slot = self.session.slots[self.hostSeat]
  if slot and room and not room.Leaving and hero
      and type(hero.ObjectId) == "number" and hero.ObjectId > 0
      and stockId(load) then
    local ok, allowSave = gameCall("GetConfigOptionValue", { Name = "AllowSaveLoad" })
    if ok and allowSave == false then return slot, room, hero, load end
  end
end

function Game:PrimaryAlive(room, hero)
  -- The stock return to the hub keeps the ended run's IsDead flag.
  if not HubRoom.isMap(rom.game, room.Name) then
    return not hero.IsDead and not PrimaryDown.active(self, rom.game, hero)
  end
  local ok, alive = gameCall("IsAlive", { Id = hero.ObjectId })
  return ok and alive == true
end

function Game:InputAllowed()
  local ok, allowed = gameCall("IsInputAllowed", {})
  return ok and allowed == true
end

function Game:ReleaseGuestSpawnPoint(state)
  local g, point = rom.game, state.spawnMarker
  state.spawnMarker = nil
  -- Unloading a room destroys its markers; an ID may belong to the next map.
  if point and self:ActiveRoom(g) == state.room and g.SessionState and g.SessionState.MapLoads == state.load
    and g.IdExists({ Id = point }) and g.GetName({ Id = point }) == "InvisibleTarget" then
    g.Destroy({ Id = point })
  end
end

function Game:GuestSpawnPoint(hero, joining)
  local g = rom.game
  local occupied = {}
  local room = joining and joining.room or self:ActiveRoom(g)
  local load = joining and joining.load or (g.SessionState and g.SessionState.MapLoads)
  local function occupy(id)
    if not g.IdExists({ Id = id }) then return false end
    local x, y = self:location(id)
    if not finite(x) or not finite(y) then return false end
    occupied[#occupied + 1] = { x, y }
    return true
  end
  local function separated(x, y, clearance)
    for _, xy in ipairs(occupied) do
      if (xy[1] - x)^2 + (xy[2] - y)^2 <= clearance * clearance then return false end
    end
    return true
  end
  if not occupy(hero) then return end
  for _, guest in pairs(GuestInput.states(self)) do
    if guest ~= joining and guest.room == room and guest.load == load then
      -- Include offline actors and joins queued for the same native input return.
      local id = guest.id or guest.pendingSpawn or guest.spawnMarker
      if id and not occupy(id) then return end
    end
  end
  local function usable(point)
    if not stockId(point) or not g.IdExists({ Id = point }) then return false end
    local x, y = self:location(point)
    return finite(x) and finite(y) and separated(x, y, 0)
      and g.IsLocationBlocked({ Id=point, CheckUnits=true }) == false
  end
  local id = g.GetClosest({ Id = hero, DestinationName = "SpawnPoints", RequiredLocationUnblocked = true })
  if usable(id) then return id end
  local available = {}
  for _, point in ipairs(g.GetIds({ Name = "SpawnPoints" }) or {}) do
    if point ~= id and usable(point) then available[#available + 1] = point end
  end
  if #available > 0 then
    local closest = g.GetClosest({ Id = hero, DestinationIds = available })
    for _, point in ipairs(available) do
      if point == closest then return point end
    end
  end
  -- Story rooms may provide fewer original spawn markers than there are
  -- guests. The stock guest owner still needs a real, free world object ID.
  if not joining or type(g.SpawnObstacle) ~= "function" or type(g.Destroy) ~= "function"
    or type(g.GetName) ~= "function" then return end
  if joining.spawnMarker then
    if usable(joining.spawnMarker) then return joining.spawnMarker end
    self:ReleaseGuestSpawnPoint(joining)
  end
  local hx, hy = occupied[1][1], occupied[1][2]
  for _, radius in ipairs({ 128, 224, 320 }) do
    for octant = 0, 7 do
      local angle = octant * math.pi / 4
      local dx, dy = math.floor(radius * math.cos(angle) + 0.5), math.floor(radius * math.sin(angle) + 0.5)
      if separated(hx + dx, hy + dy, 80) and g.IsLocationBlocked({ Id = hero,
        OffsetX = dx, OffsetY = dy, CheckUnits = true }) == false then
        local marker = g.SpawnObstacle({ Name = "InvisibleTarget", Group = "Scripting",
          LocationX = hx + dx, LocationY = hy + dy })
        if not stockId(marker) then return end
        joining.spawnMarker = marker
        local mx, my = self:location(marker)
        if finite(mx) and finite(my) and separated(mx, my, 80) and usable(marker) then return marker end
        self:ReleaseGuestSpawnPoint(joining)
      end
    end
  end
end

function Game:EquipGuestStaff(state)
  local g, native = rom.game, state.native
  if not native or not native.h2t_guest_equip_staff then return "guest weapon binding unavailable" end
  local actor = self:BoundGuestUnit(state.seatId)
  if not actor or not actor.Weapons or not actor.Weapons.WeaponStaffSwing then return "guest has no default staff" end
  local sets = g.WeaponSets and g.WeaponSets.HeroWeaponSets
  if not sets or not sets.WeaponStaffSwing then return "stock staff set unavailable" end
  local function equip()
    return native.h2t_guest_equip_staff(state.seatId, state.load, state.publication, actor.ObjectId, sets.WeaponStaffSwing)
  end
  local status = equip()
  if status == "staff package not loaded" then
    g.LoadPackages({ Name="WeaponStaffSwing", IgnoreAssert=true })
    if self:BoundGuestUnit(state.seatId) ~= actor then return "guest weapon owner changed" end
    status = equip()
  end
  return status
end

function Game:GuestCombatRun(room)
  local stock = rom.game
  local run = stock.CurrentRun
  if not run or not room or room == stock.CurrentHubRoom or room.Name == MAIN_HUB
    or (stock.HubRoomData and stock.HubRoomData[room.Name])
    or (stock.SessionMapState and stock.SessionMapState.HandlingDeath)
    or (run.Hero and run.Hero.IsDead) then return end
  return run
end

-- The original Thing destructor releases its attached Lua registry reference.
-- CreateNewHero's explicit weapon argument initializes this table locally.
function Game:EnsureGuestActor(state)
  local binding = GuestInput.actor(state.native, state.seatId)
  if not binding or binding.id ~= state.id or binding.load ~= state.load then return false end
  if binding.empty and not state.attachAttempted then
    local g = rom.game
    if type(g.HeroData) ~= "table" or not stockName(g.HeroData.DefaultWeapon) then return false end
    state.attachAttempted = true
    local actor = g.CreateNewHero(nil, { WeaponName = g.HeroData.DefaultWeapon })
    if type(actor) ~= "table" or actor.ObjectId ~= nil or actor == state.hero then return false end
    actor.ObjectId = state.id
    local run = self:GuestCombatRun(state.room)
    if run and state.run == run and state.health then
      actor.Health = state.health.hp
      -- Old retained death records carried no maximum. In that case keep
      -- CreateNewHero's default maximum.
      actor.MaxHealth = state.health.maxHp or actor.MaxHealth
    end
    local players = run and StockBoon.runHoldings(self, run)
    local restored, reason
    if players and players[state.slot] then
      restored, reason = StockBoon.restoreGuest(self, g, state, actor, players[state.slot])
      if not restored then
        state.attachError = "guest boon restore: " .. reason
        return false, state.attachError
      end
    end
    g.AttachLua({ Id = state.id, Table = actor })
    binding = GuestInput.actor(state.native, state.seatId)
    if not binding or binding.actor ~= actor or binding.id ~= state.id or binding.load ~= state.load then return false end
    state.actor = actor
    if restored then players[state.slot] = restored end
  end
  return state.actor ~= nil and binding.actor == state.actor and binding.actor.ObjectId == state.id, state.attachError
end

function Game:UpdateInputOwner()
  if not self.guestBoonHoldings and self.roomLoad and self.roomLoad.boonClaims then
    StockBoon.runHoldings(self, rom.game.CurrentRun)
  end
  HostInput.update(self, rom.data)
  GuestInput.update(self, rom.data)
end

function Game:UpdatePrivateCrossroads()
  Profile.update(self.privateCrossroads, self, rom.game)
end

function Game:SubmitInput(tick, playerId, state)
  local slot = self.session.slots[playerId]
  if not slot or not slot.connected then
    return false, "seat " .. playerId .. " is disconnected"
  end
  self.inputSequences = self.inputSequences or {}
  local seq = (self.inputSequences[playerId] or 0) + 1
  local frame = Input.frame(tick, playerId, state, seq)
  if not Messages.validInput(frame, Session.capacity(self.session)) then
    return false, "invalid sample"
  end
  self.inputSequences[playerId] = seq
  local accepted, reason = self:PushInput(playerId, frame)
  if accepted == false then
    return false, "unsupported " .. reason
  end
  return true
end

function Game:FinishEnter(result)
  self.enterRequest = nil
  self.enterResult = result
end

function Game:CheckEnter(now)
  local request = self.enterRequest
  if not request then
    return
  end
  if request.error then
    self:FinishEnter("failed " .. request.error .. "; restart the game if the room did not finish loading")
  elseif request.done and self:IsRoomReady(request.map) then
    self:FinishEnter("ready " .. request.map)
  elseif now >= request.deadline and not request.timedOut then
    -- The engine may still own a suspended LoadMap coroutine.
    request.timedOut = true
    self.enterResult = "failed " .. request.map .. " did not finish loading; restart with /AllowSaveLoad=false"
  end
end

function Game:IsRoomReady(mapName)
  local room = self:ActiveRoom(rom.game)
  if not room or room.Name ~= mapName or room.Leaving
    or (self.map and not self:LoadedRoom(room)) then return false end
  local hero = self:HeroId()
  return stockId(hero) and self:location(hero) ~= nil
end

function Game:HubRewardGeneration()
  return HubRewards.generation(self, rom.game)
end

function Game:HubRewardLines(viewer)
  local stock = rom.game
  if not HubRewards.generation(self, stock) then return {} end
  local quests = not viewer and StockQuest.stageStatuses(self, stock)
  return HubRewards.lines(self, stock, viewer, quests)
end

function Game:HubWalletRequest(seat, request)
  return HubRewards.walletResult(self, rom.game, seat, request)
end

function Game:RunStageHubAction(words)
  return HubRewards.stageCommand(self, rom.game, config, words)
end

function Game:Enter(mapName, now)
  if not TEST_MAPS[mapName] then
    self.enterResult = "failed unsupported map " .. tostring(mapName) .. "; use enter F_Test or enter F_Combat01"
    return true
  end
  if self.enterRequest then
    return true
  end
  local g = rom.game
  if type(g.LoadMap) ~= "function" or type(g.thread) ~= "function"
      or type(g.StartNewGame) ~= "function" or type(g.RoomData) ~= "table" then
    self.enterResult = "waiting for game scripts"
    return false
  end
  local room = g.RoomData[mapName]
  local saveOptionRead, allowSave = gameCall("GetConfigOptionValue", { Name = "AllowSaveLoad" })
  local mapPath = rom.paths.Content() .. "/Maps/" .. mapName .. ".map_text"
  local mapFile = io.open(mapPath, "rb")
  if mapFile then
    mapFile:close()
  end
  if not room or room.GameStart or not mapFile then
    self.enterResult = "failed " .. mapName .. " is unavailable for direct load; use packaged F_Combat01"
  elseif not saveOptionRead or allowSave ~= false then
    self.enterResult = "failed restart with /AllowSaveLoad=false"
  elseif self:IsRoomReady(mapName) then
    self.enterResult = "ready " .. mapName
  elseif g.GameState ~= nil or g.CurrentRun ~= nil then
    self.enterResult = "failed a run is already active; restart with /AllowSaveLoad=false"
  else
    local request = { map = mapName, deadline = now + ENTER_TIMEOUT }
    self.enterRequest = request
    self.enterResult = "loading " .. mapName
    local ok, err = pcall(g.thread, function()
      -- RoomLogic's direct-load path creates a fresh run during PreThingCreation.
      -- LoadMap yields twice, so use the game's coroutine scheduler.
      local loaded, loadError = pcall(g.LoadMap, { Name = mapName })
      if not loaded then
        request.error = tostring(loadError)
        gameCall("RemoveInputBlock", { Name = "LoadMap" })
      end
      request.done = loaded
    end)
    if not ok then
      request.error = tostring(err)
    end
    self:CheckEnter(now)
  end
  return true
end

local function playbackSeats(session, script)
  local seats = {}
  for id, steps in pairs(script.steps) do
    local slot = session.slots[id]
    if slot and slot.connected and #steps > 0 then
      seats[#seats + 1] = { id=id, slot=slot, generation=slot.connectionGeneration or 1 }
    end
  end
  table.sort(seats, function(a, b) return a.id < b.id end)
  return seats
end

local function sameConnection(session, member)
  local slot = session.slots[member.id]
  return slot == member.slot and slot.connected and (slot.connectionGeneration or 1) == member.generation
end

function Game:BeginPlayback(script)
  self.script = script
  self.playbackSeats = playbackSeats(self.session, script)
  self.playStarted = false
  self.playing = true
  self.playTime = 0
  self.playResult = nil
end

function Game:Step(dt, tick)
  StockQuest.update(self, rom.game)
  -- Console commands can drop and replace the slot within a single pump.
  HostInput.checkOwner(self)
  GuestInput.check(self)
  PrimaryDown.update(self, rom.game)
  HubGarden.update(self, rom.game)
  if not self.playing or not self.script then
    return
  end
  if not self:HeroId() then
    self.playResult = "waiting for hero; run enter"
    return
  end

  if not self.playStarted then
    -- Menu may have just reserved a new logical seat. Start its script clock
    -- only once the original owner has completed the neutral handshake.
    for _, member in ipairs(self.playbackSeats) do
      if sameConnection(self.session, member) and member.id ~= self.hostSeat
          and GuestInput.supports(rom.data, member.id) then
        local state = GuestInput.states(self)[member.id]
        if not state or not state.ready then
          self.playResult = "seat " .. member.id .. ": " ..
            ((state and state.reason) or "waiting for room owner")
          return
        end
      end
    end
    self.playStarted = true
    dt = 0 -- The preceding interval elapsed before this playback was ready.
  end
  self.playTime = (self.playTime or 0) + math.max(0, math.min(dt, 0.05))
  local active = false
  for _, member in ipairs(self.playbackSeats) do
    local playerId = member.id
    if sameConnection(self.session, member) then
      local mx, my, hasStep = Inputs.stick(self.script, playerId, self.playTime)
      local accepted, reason = self:SubmitInput(tick, playerId, { moveX = mx, moveY = my })
      if not accepted then
        self.playing = false
        self.playResult = reason
        return
      end
      active = active or hasStep
    end
  end
  self.playing = active == true
  self.playResult = self.playing and "running" or "finished"
end

local function positionText(self, id)
  local x, y = self:location(id)
  if x == nil then
    return ":location=unavailable"
  end
  return string.format(":x=%d:y=%d", math.floor(x), math.floor(y))
end

function Game:BodyReport()
  local heroId = self:BindHero(self.hostSeat)
  local parts = { "bodies hero=" .. (heroId and tostring(heroId) .. positionText(self, heroId) or "absent") }
  if PrimaryDown.active(self, rom.game) then parts[#parts + 1] = "primary=down" end
  if self.hostInput then
    parts[#parts + 1] = "hostInput=" .. (self.hostInput.failure or self.hostInput.phase)
    if heroId and self.hostInput.applied then
      parts[#parts + 1] = "appliedSeq=" .. self.hostInput.applied
    end
  end
  if self.enterResult then
    local readyMap = self.enterResult:match("^ready (%S+)$")
    if not readyMap or self:IsRoomReady(readyMap) then
      parts[#parts + 1] = "enter=" .. self.enterResult:gsub("[\r\n]+", " ")
    end
  end
  if self.playResult then
    parts[#parts + 1] = "play=" .. self.playResult
  end
  local room = self:ActiveRoom(rom.game)
  local map = room and room.Name or self.map
  if map then
    parts[#parts + 1] = "map=" .. map
  end
  for _, playerId in ipairs(GuestInput.seats(self.hostSeat, self.session and self.session.slots)) do
    local slot = self.session and self.session.slots[playerId]
    local guest = GuestInput.states(self)[playerId]
    if slot and guest then
      local unit = self:BoundGuestUnit(playerId)
      local position = unit and (" id=" .. unit.ObjectId .. positionText(self, unit.ObjectId)) or ""
      local receipt = unit and guest.sequence and (" appliedSeq=" .. guest.sequence) or ""
      local idle = unit and not slot.connected and guest.offlineBatch and (" offlineBatch=" .. guest.offlineBatch) or ""
      local binding = unit and (" load=" .. guest.load .. " publication=" .. guest.publication) or ""
      local staff = unit and guest.staffStatus and (" staff=" .. guest.staffStatus) or ""
      parts[#parts + 1] = playerId .. ":" .. slot.name .. ":" .. (guest.reason or "pending") .. position .. receipt .. idle .. binding .. staff
    elseif slot and slot.connected then
      local pending = GuestInput.supports(rom.data, playerId)
      parts[#parts + 1] = playerId .. ":" .. slot.name .. (pending and ":awaiting room owner" or ":unsupported")
    end
  end
  return table.concat(parts, " ")
end

local function trackRoom(self, name, room, generation, mapState, run)
  if self.roomLoad or type(room) ~= "table" or not stockName(name) or room.Name ~= name
    or not stockId(generation) or type(mapState) ~= "table" then return end
  self.roomLoad = {
    room = room, name = name, generation = generation, mapState = mapState, run = run,
    encounters = {}, encounterSerial = 0,
  }
end

function Game:TrackHubRoom()
  local observation = hubRoomObservation or self.hubObservation
  if observation and observation.pending then HubRoom.adopt(observation, self) end
  local setup = observation and observation.setup
  local game = rom.game
  -- OnAnyLoad and the stock hero setup can run in either order.
  if setup and game.SessionState and setup.generation == game.SessionState.MapLoads
    and setup.mapState == game.SessionMapState and setup.run == game.CurrentRun
    and setup.room == game.CurrentHubRoom and setup.generation == self.mapGeneration
    and setup.mapState == self.mapState then
    trackRoom(self, self.map, setup.room, setup.generation, setup.mapState, setup.run)
  end
end

function Game:ObserveHeroSetup(original, room, ...)
  local stock = rom.game
  local run, map = stock.CurrentRun, stock.SessionMapState
  local results = table.pack(HubRoom.observe(hubRoomObservation or self.hubObservation, stock, original, room, ...))
  if run == stock.CurrentRun and map == stock.SessionMapState then PrimaryDown.heroSetup(self, stock, room) end
  return table.unpack(results, 1, results.n)
end

local primaryHooks = { Kill = "kill", KillHero = "killHero", Damage = "damage", Heal = "health", GetTargetId = "target" }

function Game:ObservePrimaryDown(kind, original, ...)
  return PrimaryDown[kind](self, rom.game, original, ...)
end

function Game:InstallPrimaryDown()
  if not self.session or not Session.isAuthority(self.session) then return end
  local stock = rom.game
  self.primaryDownHooks = self.primaryDownHooks or {}
  for name, kind in pairs(primaryHooks) do
    local original = stock[name]
    if not self.primaryDownHooks[name] and type(original) == "function" then
      self.primaryDownHooks[name] = original
      stock[name] = function(...) return self:ObservePrimaryDown(kind, original, ...) end
    end
  end
end

Game.ObserveQuestCashOut = StockQuest.onCashOut
Game.ObserveQuestResource = StockQuest.onAddResource
Game.ObserveQuestCallback = StockQuest.onCallback
Game.ObserveQuestPresentation = StockQuest.onPresentation
Game.ObserveQuestScreenOpened = StockQuest.onScreenOpened

function Game:InstallQuestHooks()
  StockQuest.install(self, rom.game)
end

function Game:CashOutQuest(questName)
  return StockQuest.submit(self, rom.game, questName)
end

function Game:ClaimHubQuest(seat, questName, roomId)
  return StockQuest.claim(self, rom.game, seat, questName, roomId)
end

function Game:QuestCashOutStatus(questName)
  return StockQuest.status(self, rom.game, questName)
end

function Game:OnMap(name)
  self:InstallHubObserver()
  self:InstallQuestHooks()
  self:InstallPrimaryDown()
  local game = rom.game
  local run, session, mapState = game.CurrentRun, game.SessionState, game.SessionMapState
  local generation = type(session) == "table" and session.MapLoads
  local load = self.roomLoad
  -- A repeated notification cannot replace the world already bound to this load.
  if load and load.generation == generation and load.mapState == mapState then return end
  self.map = name
  StockBoon.runHoldings(self, run)
  self.roomLoad = nil
  if HubRoom.isMap(game, name) then
    self.mapGeneration, self.mapState = generation, mapState
    self:TrackHubRoom()
  else
    self.mapGeneration, self.mapState = nil, nil
    trackRoom(self, name, type(run) == "table" and run.CurrentRoom, generation, mapState, run)
  end
  PrimaryDown.confirm(self, game)
  self:NightStatus()
  local owner = self.hostInput
  if owner and (self:ActiveRoom(game) ~= owner.room or generation ~= owner.load or run.Hero ~= owner.hero) then
    HostInput.revoke(self, "map loaded")
  end
end

-- A normal encounter passes itself to SpawnRoomReward. The stock function can
-- yield. Keep only its actual registered return in the same loaded room.
function Game:ObserveRoomReward(original, encounter, ...)
  local g = rom.game
  local room = g.CurrentRun and g.CurrentRun.CurrentRoom
  local load = room and self:LoadedRoom(room)
  if not load or not encounter or encounter ~= room.Encounter or encounter.Name == "HealthRestore" then
    return original(encounter, ...)
  end
  local result = table.pack(original(encounter, ...))
  local reward = result[1]
  if type(reward) == "table" and reward.Name == "PoseidonUpgrade" and stockId(reward.ObjectId)
    and g.CurrentRun and g.CurrentRun.CurrentRoom == room and self:LoadedRoom(room) == load
    and not room.Leaving and room.Encounter == encounter and g.LootObjects and g.LootObjects[reward.ObjectId] == reward then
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

function Game:InstallHubObserver()
  self.hubObservation = hubRoomObservation or self.hubObservation or {}
  HubRoom.adopt(self.hubObservation, self)
  HubRoom.install(self.hubObservation, rom.game)
end

function Game:Install()
  self:InstallQuestHooks()
  self:InstallHubObserver()
  self:InstallPrimaryDown()
  HubWalletGift.install(self, rom.game)
  HubGarden.install(self, rom.game)
  if self.session and Session.isAuthority(self.session) and not self.roomRewardObserver then
    local original = rom.game.SpawnRoomReward
    if type(original) == "function" then
      rom.game.SpawnRoomReward = function(...) return self:ObserveRoomReward(original, ...) end
      self.roomRewardObserver = true
    end
  end
  if self.session and Session.isAuthority(self.session) and not self.guestSplashInstalled then
    local g = rom.game
    local original = g.CheckOnDamagedPowers
    if type(original) == "function" then
      g.CheckOnDamagedPowers = function(victim, attacker, args, ...)
        if not attacker or attacker == g.CurrentRun.Hero or not attacker.TraitDictionary then
          return original(victim, attacker, args, ...)
        end
        local results = table.pack(original(victim, attacker, args, ...))
        local ok, err = pcall(self.ApplyGuestSplash, self, g, victim, attacker, args)
        if not ok and self.guestSplashError ~= err then
          self.guestSplashError = err
          rom.log.warning("[Hades2Together] guest Poseidon splash: " .. tostring(err))
        end
        return table.unpack(results, 1, results.n)
      end
      self.guestSplashInstalled = true
    end
  end
  if self.session and Session.isAuthority(self.session) and not self.boonObserver then
    local g = rom.game
    local original = g.AddTraitData
    if type(original) == "function" then
      -- Reload replaces this instance's methods while the stock callback stays installed.
      g.AddTraitData = function(...) return self:ObserveTraitGrant(g, original, ...) end
      self.boonObserver = true
    end
  end
  if self.installed then
    return
  end
  local onAnyLoad = rom.game.OnAnyLoad
  if type(onAnyLoad) ~= "function" then
    return
  end
  self.installed = true
  onAnyLoad({ function(args)
    self:OnMap(args and args.name)
  end })
end

for _, name in ipairs(Engine.methods) do
  if Game[name] == nil then
    Game[name] = later(name)
  end
end

return Game
