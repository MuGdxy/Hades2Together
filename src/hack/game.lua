-- Live game binding for the real hero and the local control queue.

local Engine = import("hack/engine.lua")
local GuestInput = import("hack/guest_input.lua")
local HubRewards = import("dev/hub_rewards.lua")
local GuestSplash = import("hack/guest_splash.lua")
local SeatScope = import("hack/seat_scope.lua")
local SeatContext = import("hack/seat_context.lua")
local HostInput = import("hack/host_input.lua")
local Aim = import("hack/aim.lua")
local HubRoom = import("hack/hub_room.lua")
local WorldNight = import("hack/world_night.lua")
local PrimaryDown = import("hack/primary_down.lua")
local HubGarden = import("hack/hub_garden.lua")
local HubWallet = import("hack/hub_wallet.lua")
local HubWalletGift = import("hack/hub_wallet_gift.lua")
local Boon = import("gameplay/boon.lua")
local StockBoon = import("hack/stock_boon.lua")
local StockReward = import("hack/stock_reward.lua")
local StockQuest = import("hack/stock_quest.lua")
local Actions = import("protocol/actions.lua")
local Input = import("client/input.lua")
local Inputs = import("dev/inputs.lua")
local Messages = import("protocol/messages.lua")
local Session = import("protocol/session.lua")
local Scene = import("hack/scene.lua")
local Profile = import("hack/crossroads_profile.lua")
local WorldView = import("hack/world_view.lua")
local RoomSync = import("authority/room_sync.lua")
local ExitVote = import("authority/exit_vote.lua")
local ExitPrompt = import("client/exit_prompt.lua")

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
-- Requests that only the stage-only campaign authority can serve (D029).
local UNSUPPORTED = "unsupported"
Game.ObserveTraitGrant = StockBoon.onGrant
Game.GrantGuestBoon = StockBoon.grantGuest
-- Reward CLI / control page backend (D037); boon choices end in Game:ClaimBoon.
Game.RewardList = StockReward.list
Game.RewardTake = StockReward.take
Game.RewardChoose = StockReward.choose
Game.RewardCommand = StockReward.command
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
  -- The primary hero table, not the running task's seat (seat context).
  local primary = self:PrimaryHero()
  if not room or room ~= state.room or primary ~= state.hero
      or not game.SessionState or game.SessionState.MapLoads ~= state.load then return end
  local bound = GuestInput.actor(rom.data, playerId)
  if bound and bound.id == state.id and bound.actor == state.actor and bound.load == state.load
    and state.actor.ObjectId == state.id and state.actor ~= primary then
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
      if StockBoon.isBoonLoot(game, reward) and game.LootObjects and game.LootObjects[reward.ObjectId] == reward then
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

-- Stock kill-all for the developer menu. Stage packages that install
-- hack/campaign_authority.lua extend it with the phase-aware campaign scope.
local function killRoom(self)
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
  return { load = load, run = run, hero = hero, heroId = hero.ObjectId, map = g.MapState, enemies = g.ActiveEnemies,
    attacker = hero, attackerId = hero.ObjectId }, room
end

local function killWorld(self)
  local world, room = killRoom(self)
  if not world then return end
  local ok, alive = gameCall("IsAlive", { Id = world.heroId })
  if ok and alive == true and self:PrimaryAlive(room, world.hero) then return world end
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

local function killTargets(self, world)
  local members, heroes = groupIds("EnemyTeam"), groupIds("HeroTeam")
  if not members or not heroes then return nil, "cannot read EnemyTeam or HeroTeam" end
  local targets = {}
  for id in pairs(members) do
    local unit = not heroes[id] and activeEnemy(world.enemies, id)
    local eligible, reason = killTarget(self, world, id, unit, false)
    if eligible == nil then return nil, reason .. " id=" .. id end
    if eligible then targets[#targets + 1] = { id = id, unit = unit } end
  end
  table.sort(targets, function(a, b) return a.id < b.id end)
  return targets
end

-- Phase-aware campaign arguments need the stage-only extension.
function Game:KillAll(campaignGeneration)
  if not self.session or not Session.isAuthority(self.session) then return nil, "requires local authority" end
  if campaignGeneration ~= nil then return nil, UNSUPPORTED end
  local prior = self:KillAllReceipt()
  if prior and prior.pending > 0 then return nil, "request=" .. prior.id .. " still scheduled" end
  local g = rom.game
  local schedule, kill = g.thread, g.Kill
  if type(schedule) ~= "function" or type(kill) ~= "function" then return nil, "stock Kill or scheduler unavailable" end
  local world = killWorld(self)
  if not world then return nil, "wait for a loaded room and live hero" end
  local targets, reason = killTargets(self, world)
  if not targets then return nil, reason end
  local request = { id = prior and prior.id + 1 or 1, room = world.load.name,
    total = #targets, pending = #targets, completed = 0, skipped = 0, failed = 0, canceled = 0, world = world }
  self.killAllRequest = request

  -- Stock thread starts immediately and retains a coroutine when Kill yields.
  -- Schedule from the fixed snapshot because even its first resume can change ActiveEnemies.
  for _, target in ipairs(targets) do
    local ok = pcall(schedule, function()
      if request.pending == 0 then return end
      if not sameKillRoom(self, world) then
        settleKill(request, "canceled", "room changed or became unavailable")
        return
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
      local eligible, reason = killTarget(self, world, target.id, target.unit, false)
      if eligible == nil then
        settleKill(request, "failed", reason .. " id=" .. target.id)
        return
      end
      if not eligible then
        settleKill(request, "skipped")
        return
      end
      -- Preserve the stock victim's presentation identity and body-retention flag.
      local returned, err = pcall(kill, target.unit, { triggeredById = target.id, SkipDestroy = target.unit.SkipDestroy })
      -- A receipt can retire this scope while a suspended stock call drains.
      if request.pending == 0 then return end
      if returned then
        settleKill(request, "completed")
      else
        local detail = tostring(err):gsub("%c", " "):sub(1, 200)
        settleKill(request, "failed", "stock Kill failed id=" .. target.id .. " " .. detail)
      end
    end)
    if not ok then settleKill(request, "failed", "stock scheduler failed id=" .. target.id) end
  end
  return request.id
end

function Game:KillAllReceipt()
  local request = self.killAllRequest
  if not request then return end
  if request.pending > 0 and not sameKillRoom(self, request.world) then
    request.canceled = request.canceled + request.pending
    request.pending = 0
    request.reason = request.reason or "room changed before stock Kill returned"
  end
  if request.pending == 0 then request.world = nil end
  local state = "completed"
  if request.pending > 0 then
    state = "scheduled"
  elseif request.failed + request.canceled > 0 then
    state = "failed"
  elseif request.total == 0 then
    state = "empty"
  end
  return { id = request.id, room = request.room, total = request.total, pending = request.pending,
    completed = request.completed, skipped = request.skipped, failed = request.failed, canceled = request.canceled,
    reason = request.reason, state = state }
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

-- A campaign survivor lease needs the stage-only extension.
function Game:UseWhilePrimaryDown(seat, targetId, lease)
  if lease then return false, UNSUPPORTED end
  return PrimaryDown.use(self, rom.game, seat, targetId)
end

function Game:InputOwner()
  local localPad = self.localPad
  if not localPad and (not self.session or not Session.isAuthority(self.session)) then return end
  local g = rom.game
  local run = g.CurrentRun
  local hero, room = run and run.Hero, self:ActiveRoom(g)
  local load = g.SessionState and g.SessionState.MapLoads
  local slot = localPad and localPad.slot or self.session.slots[self.hostSeat]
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
-- The seat's hero table lives for the run (hack/seat_context.lua seatHero, D047
-- P2): retail keeps CurrentRun.Hero across rooms and binds each room's unit to
-- it (SetupHeroObject). Its traits, health, mana and weapons stay with it; a
-- seat that went down in the room it left comes back with 1 HP (D026,
-- hack/guest_transition.lua). Outside a combat run (hub) the table is a fresh
-- CreateNewHero result, as before.
function Game:EnsureGuestActor(state)
  local binding = GuestInput.actor(state.native, state.seatId)
  if not binding or binding.id ~= state.id or binding.load ~= state.load then return false end
  if binding.empty and not state.attachAttempted then
    local g = rom.game
    if type(g.HeroData) ~= "table" or not stockName(g.HeroData.DefaultWeapon) then return false end
    state.attachAttempted = true
    local run = self:GuestCombatRun(state.room)
    local actor
    if run and state.run == run and state.slot then
      actor = SeatContext.seatHero(self:SeatContext(), g, run, state.slot)
    else
      actor = g.CreateNewHero(nil, { WeaponName = g.HeroData.DefaultWeapon })
    end
    if type(actor) ~= "table" or actor == state.hero then return false end
    actor.ObjectId = state.id
    if run and state.run == run and state.health then
      actor.Health = state.health.hp
      -- Old retained death records carried no maximum. In that case keep
      -- the table's maximum.
      actor.MaxHealth = state.health.maxHp or actor.MaxHealth
      if actor.Health and actor.Health > 0 then actor.IsDead = nil end
    end
    g.AttachLua({ Id = state.id, Table = actor })
    binding = GuestInput.actor(state.native, state.seatId)
    if not binding or binding.actor ~= actor or binding.id ~= state.id or binding.load ~= state.load then return false end
    state.actor = actor
  end
  return state.actor ~= nil and binding.actor == state.actor and binding.actor.ObjectId == state.id, state.attachError
end

-- Guest view (play client, no session): the local stock hero is this seat's
-- prediction (client/own_seat.lua). The same checked stock pad sampler as the
-- authority's first seat (hack/host_input.lua) drives it from CLI samples, so
-- a CLI sample takes the stock sampling path of a real pad. The owner is the
-- local hero of the room the guest gate started (room.H2TGuestStarted).
function Game:UpdateLocalPad()
  if self.session then return end
  self.localPad = self.localPad or { slot = { connected = true, connectionGeneration = 1 } }
  self:EnforceAimMode()
  HostInput.update(self, rom.data)
  local state = self.hostInput
  return state and (state.failure or state.phase) or "waiting for a started room and hero", state and state.applied
end

function Game:PadRoomReady(room)
  if self.localPad then return type(room) == "table" and room.H2TGuestStarted == true end
  return self:LoadedRoom(room)
end

function Game:LocalHeroLocation()
  local id = self:HeroId()
  if type(id) ~= "number" then return end
  local ok, p = pcall(rom.game.GetLocation, { Id = id })
  if ok and type(p) == "table" and finite(p.X) and finite(p.Y) then return p.X, p.Y end
end

-- The local hero's stock facing (GetAngle), for own seat reconciliation.
function Game:LocalHeroFacing()
  return Aim.facing(rom.game, self:HeroId())
end

-- Own seat HUD (client/own_seat.lua): shows the authority hud[seat] on the
-- local hero and redraws the stock HUD. Display values only: the local hero
-- stays invulnerable, the gate keeps BlockHeroDeath, and no damage or death
-- path runs. Returns the local readback and the number of writes.
function Game:ApplyOwnHud(values)
  local g = rom.game
  local hero = g.CurrentRun and g.CurrentRun.Hero
  if type(hero) ~= "table" then return nil, 0 end
  local writes = 0
  if hero.Health ~= values.hp or hero.MaxHealth ~= values.mhp then
    hero.Health, hero.MaxHealth = values.hp, values.mhp
    if type(g.UpdateHealthUI) == "function" and type(g.thread) == "function" then pcall(g.thread, g.UpdateHealthUI) end
    writes = writes + 1
  end
  if values.mmp > 0 and (hero.Mana ~= values.mp or hero.MaxMana ~= values.mmp) then
    hero.Mana, hero.MaxMana = values.mp, values.mmp
    if type(g.UpdateManaMeterUI) == "function" then pcall(g.UpdateManaMeterUI) end
    writes = writes + 1
  end
  return { hp = hero.Health, mhp = hero.MaxHealth, mp = hero.Mana, mmp = hero.MaxMana,
    tooltip = g.CurrentRun.TooltipHeroHealth }, writes
end

function Game:SubmitLocalPad(state, seq)
  if not self.localPad then return false, "no local pad" end
  local frame = { seq = seq, moveX = state.moveX or 0, moveY = state.moveY or 0,
    aimX = state.aimX or 0, aimY = state.aimY or 0, buttons = state.buttons or 0 }
  return HostInput.submit(self, frame)
end

-- D044 (hack/aim.lua): an H2T session runs with stock UseMouse false in
-- memory, so stock never aims at the system cursor. Authority: every
-- UpdateInputOwner of a session; guest view: every UpdateLocalPad.
function Game:EnforceAimMode()
  self.aimMode = self.aimMode or Aim.newMode()
  return Aim.enforce(rom.game, self.aimMode)
end

-- Turn a seat's unit to an input frame's aim before its press is sampled
-- (hack/host_input.lua, hack/guest_input.lua). Counts in self.aimState.
function Game:FaceUnit(id, angle)
  self.aimState = self.aimState or {}
  return Aim.face(rom.game, id, angle, self.aimState)
end

function Game:AimModeLine()
  return Aim.modeLine(self.aimMode, self.aimState)
end

function Game:UpdateInputOwner()
  if self.session and Session.isAuthority(self.session) then self:EnforceAimMode() end
  HostInput.update(self, rom.data)
  GuestInput.update(self, rom.data)
end

-- Snapshot v2 for view = 2 connections (authority only). The first call
-- installs the Lua event wrappers; WorldView.drain(self) takes their events.
function Game:ViewSnapshot(actors, tick, ack)
  if not self.session or not Session.isAuthority(self.session) then return nil end
  return WorldView.snapshot(self, rom.game, actors, tick, Session.capacity(self.session), ack)
end

function Game:ViewEvents()
  return WorldView.drain(self)
end

-- Room-entry barrier (D036, authority/room_sync.lua). State lives on this
-- persistent instance and survives a Lua reload.
function Game:RoomSync()
  self.roomSync = self.roomSync or RoomSync.new()
  return self.roomSync
end

-- The player server, once per step: required = seats that must report
-- roomReady, roomId = the room instance it read this step (or nil).
function Game:UpdateRoomSync(required, now, tick, roomId, present)
  local sync = self:RoomSync()
  local active = sync.phase == "waiting" and sync.room and self:ActiveRoom(rom.game)
  -- The held room was left (its coroutine killed by another load): stop reporting it.
  if active and active ~= sync.room then return RoomSync.abandon(sync, now, tick) end
  RoomSync.update(sync, active and roomId or nil, required, now, tick, present)
end

-- Status line (h2t.ps1 status, dual status, control page).
function Game:RoomSyncLine()
  local sync = self.roomSync
  local line = RoomSync.line(sync)
  local counts = {}
  for key, value in pairs(sync and sync.readyMessages or {}) do counts[#counts + 1] = key:gsub("%s", "_") .. ":" .. value end
  table.sort(counts)
  local enemies = 0
  for _ in pairs(type(rom.game.ActiveEnemies) == "table" and rom.game.ActiveEnemies or {}) do enemies = enemies + 1 end
  return line .. " messages=" .. (#counts > 0 and table.concat(counts, ",") or "none") .. " activeEnemies=" .. enemies
end

-- A guest's roomReady (Server:poll, arrival time now).
function Game:RoomSyncReady(seat, inst, now)
  local sync = self:RoomSync()
  local counted, why = RoomSync.ready(sync, seat, inst, now)
  local key = counted and "counted" or why
  sync.readyMessages = sync.readyMessages or {}
  sync.readyMessages[key] = (sync.readyMessages[key] or 0) + 1
  return counted, why
end

-- Runs inside the stock StartRoom coroutine, right before
-- SetupPreActivatedEnemies: the map is loaded, SetupHeroObject and
-- SwitchActiveUnit ran, no map-placed unit is activated and no encounter has
-- started. Only a player server (Server.live sets roomSyncClock) holds.
function Game:HoldRoomStart(room)
  local g = rom.game
  local clock = self.roomSyncClock
  -- The game's Lua 5.2 has no coroutine.isyieldable: inside a stock thread
  -- coroutine.running() returns that coroutine and false (not the main one).
  local co, main = coroutine.running()
  if not clock or not Session.isAuthority(self.session) or type(g.wait) ~= "function"
    or not co or main then return end
  local sync = self:RoomSync()
  RoomSync.hold(sync, room, clock(), sync.tick, config and config.roomSyncTimeout)
  sync.seen = clock() -- the server step that follows refreshes it
  while RoomSync.holding(sync, clock()) do g.wait(0.001, "H2TRoomSync") end
  RoomSync.released(sync, clock(), sync.tick)
  rom.log.info("[H2T-sync] " .. RoomSync.line(sync))
end

function Game:InstallRoomSync()
  local g = rom.game
  if self.roomSyncHooks or not self.session or not Session.isAuthority(self.session) then return end
  local start, preActivate = g.StartRoom, g.SetupPreActivatedEnemies
  if type(start) ~= "function" or type(preActivate) ~= "function" then return end
  self.roomSyncHooks = true
  -- Only the SetupPreActivatedEnemies call of this StartRoom holds; the
  -- RestoreUnlockRoomExits path (exits already unlocked) never does.
  g.StartRoom = function(run, room, ...)
    self.roomSyncArmed = room
    return start(run, room, ...)
  end
  g.SetupPreActivatedEnemies = function(source, ...)
    if source ~= nil and self.roomSyncArmed == source then
      self.roomSyncArmed = nil
      local ok, err = pcall(self.HoldRoomStart, self, source)
      if not ok then rom.log.warning("[H2T-sync] hold failed: " .. tostring(err)) end
    end
    return preActivate(source, ...)
  end
end

-- Cross-room exit vote (D039, authority/exit_vote.lua). State lives on this
-- persistent instance. Game:ExitVote is the one authority entry: the host's
-- stock door use (InterceptDoorUse), the control queue (exit ... CLI, control
-- page, the host's prompt buttons) and the guests' exitVote messages
-- (authority/server.lua) all call it.
function Game:ExitVoteState()
  self.exitVote = self.exitVote or ExitVote.new()
  return self.exitVote
end

local function exitClock(self)
  return self.roomSyncClock and self.roomSyncClock() or os.clock()
end

local function exitTick(self)
  return self.roomSync and self.roomSync.tick or 0
end

-- D022: online = seats whose connection is up (the host seat always is).
function Game:ExitVoteOnline()
  local seats = {}
  for seat, slot in pairs(self.session and self.session.slots or {}) do
    if slot.connected then seats[#seats + 1] = seat end
  end
  table.sort(seats)
  return seats
end

-- The room instance id (same as snap2 room.inst), the stock room and its name.
function Game:ExitVoteRoom()
  local room = self:ActiveRoom(rom.game)
  local load = room and self:LoadedRoom(room)
  if not load then return nil end
  return roomInstance(self, load), room, load.name
end

-- The stock usability of an offered exit door (RoomLogic.lua AttemptUseDoor
-- 751-759: InUse, ReadyToUse, CheckRoomExitsReady 3100, CheckSpecialDoorRequirement
-- 876; an EncounterCost door starts an encounter instead of leaving, 761-806).
-- Returns the door table, or nil and why.
function Game:ExitDoorCheck(id)
  local g = rom.game
  local map = g.MapState
  local door = stockId(id) and type(map) == "table" and type(map.OfferedExitDoors) == "table" and map.OfferedExitDoors[id]
  if type(door) ~= "table" or door.ObjectId ~= id then return nil, "door " .. tostring(id) .. " is not an offered exit" end
  local room = g.CurrentRun and g.CurrentRun.CurrentRoom
  if type(room) ~= "table" or room.Leaving then return nil, "room is being left" end
  if self.roomSync and self.roomSync.phase == "waiting" then return nil, "room is still starting (D036 barrier)" end
  if door.InUse then return nil, "door is in use" end
  if not door.ReadyToUse then return nil, "exit is locked (ReadyToUse=false)" end
  if type(g.CheckRoomExitsReady) == "function" and not g.CheckRoomExitsReady(room) then
    return nil, "room exits not ready (CheckRoomExitsReady)"
  end
  if type(g.CheckSpecialDoorRequirement) == "function" then
    local why = g.CheckSpecialDoorRequirement(door)
    if why ~= nil then return nil, "special door requirement " .. tostring(why) end
  end
  if door.EncounterCost ~= nil then return nil, "door has an encounter cost" end
  return door
end

-- exit start without a door: the usable offered door with the lowest id.
function Game:ExitDefaultDoor()
  local map = rom.game.MapState
  local ids = {}
  for id in pairs(type(map) == "table" and type(map.OfferedExitDoors) == "table" and map.OfferedExitDoors or {}) do
    if stockId(id) then ids[#ids + 1] = id end
  end
  table.sort(ids)
  local last
  for _, id in ipairs(ids) do
    local door, why = self:ExitDoorCheck(id)
    if door then return id end
    last = why
  end
  return nil, last or "no offered exit door"
end

-- seat: 1..maxPlayers; op: start | confirm | cancel; door: object id (start
-- only, optional); source: door | cli | guest | button. Returns the status
-- (started, joined, confirm, cancel, go, void, timeout) or nil and why.
function Game:ExitVote(seat, op, door, source)
  local ev = self:ExitVoteState()
  local now, tick = exitClock(self), exitTick(self)
  local inst = self:ExitVoteRoom()
  local status, why
  if not inst then
    why = "no loaded room"
  elseif op == "start" then
    if door == nil and not ev.vote then door, why = self:ExitDefaultDoor() end
    if door ~= nil or ev.vote then
      status, why = ExitVote.start(ev, seat, door, inst, self:ExitVoteOnline(), now, tick, function(id)
        local usable, reason = self:ExitDoorCheck(id)
        return usable ~= nil, reason
      end, config and config.exitVoteSeconds)
    end
  else
    status, why = ExitVote.cast(ev, seat, op, inst, self:ExitVoteOnline(), now, tick)
  end
  ev.requests = ev.requests or {}
  ev.requests[seat] = { op = op, door = door, source = source or "cli", status = status, why = why, at = now, tick = tick,
    n = ((ev.requests[seat] and ev.requests[seat].n) or 0) + 1 }
  if status then self:CarryExitVote() end
  return status, why
end

-- Timeout (D039 rule 5): every online hero to the door, side by side in front
-- of it (stock Teleport with DestinationId and offsets). Returns the readback
-- seat:distance list (distance from the door right after the teleport).
function Game:GatherAtDoor(door)
  local g = rom.game
  local seats = self:ExitVoteOnline()
  local dx, dy = self:location(door.ObjectId)
  local parts = {}
  for index, seat in ipairs(seats) do
    local id = self:BindHero(seat)
    if id and type(g.Teleport) == "function" then
      pcall(g.Teleport, { Id = id, DestinationId = door.ObjectId,
        OffsetX = (index - (#seats + 1) / 2) * 90, OffsetY = 140 })
      local x, y = self:location(id)
      local distance = (x and dx) and math.sqrt((x - dx) ^ 2 + (y - dy) ^ 2) or nil
      parts[#parts + 1] = seat .. ":" .. (distance and ("%.1f"):format(distance) or "unknown")
    else
      parts[#parts + 1] = seat .. ":nohero"
    end
  end
  return #parts > 0 and table.concat(parts, ",") or "none"
end

-- Carries out a go/timeout decision once: the stock AttemptUseDoor (the full
-- stock path: HealthCost, presentation, ReturnToPreviousRoom, OnUseSetRunData,
-- then LeaveRoom; RoomLogic.lua 749-874) in a stock thread, as the engine's
-- use event would have run it.
function Game:CarryExitVote()
  local ev = self.exitVote
  local vote = ev and ExitVote.take(ev)
  if not vote then return end
  local g = rom.game
  local door, why = self:ExitDoorCheck(vote.door)
  local now, tick = exitClock(self), exitTick(self)
  if not door then return ExitVote.executed(ev, vote, false, why, now, tick) end
  if vote.result == "timeout" then vote.teleport = self:GatherAtDoor(door) end
  local original = self.exitDoorOriginal or g.AttemptUseDoor
  if type(g.thread) ~= "function" or type(original) ~= "function" then
    return ExitVote.executed(ev, vote, false, "stock thread or AttemptUseDoor unavailable", now, tick)
  end
  g.thread(original, door, {})
  ExitVote.executed(ev, vote, true, nil, now, tick)
  if rom.log then rom.log.info("[H2T-exit] " .. table.concat(ExitVote.lines(ev, now, Session.capacity(self.session)), " | ")) end
end

-- Once per update (Game:Step).
function Game:UpdateExitVote()
  local ev = self.exitVote
  if not ev then return end
  local inst, _, name = self:ExitVoteRoom()
  local now, tick = exitClock(self), exitTick(self)
  ExitVote.arrived(ev, inst, name, now, tick)
  -- While a map loads there is no room: a running vote waits for the next one.
  if inst then ExitVote.update(ev, inst, self:ExitVoteOnline(), now, tick) end
  self:CarryExitVote()
end

-- snap2 room.exit (hack/world_view.lua) with the door's stock preview.
function Game:ExitVoteView(inst, maxPlayers)
  local ev = self.exitVote
  if not ev then return nil end
  local vote = ev.vote or ev.last
  if vote and not vote.preview then
    local map = rom.game.MapState
    local door = type(map) == "table" and type(map.OfferedExitDoors) == "table" and map.OfferedExitDoors[vote.door]
    local room = type(door) == "table" and door.Room
    if type(room) == "table" then
      local reward = room.ForceLootName or room.ChosenRewardType
      vote.preview = { to = Messages.validResourceName(room.Name) and room.Name or nil,
        reward = Messages.validResourceName(reward) and reward or nil }
    end
  end
  return ExitVote.view(ev, inst, exitClock(self), maxPlayers, vote and vote.preview)
end

-- The authority window's own prompt (client/exit_prompt.lua); only with a
-- player server (without one the stock door use is unchanged).
function Game:UpdateExitPrompt()
  if not self.roomSyncClock then return end
  local inst = self:ExitVoteRoom()
  local exit = inst and self:ExitVoteView(inst, Session.capacity(self.session))
  local names = {}
  for seat, slot in pairs(self.session.slots) do names[seat] = slot.name end
  self.exitPrompt = self.exitPrompt or ExitPrompt.new()
  local now = exitClock(self)
  ExitPrompt.update(self.exitPrompt, rom.game, exit or nil, self.hostSeat, now, now, names)
end

-- The host's prompt buttons (reload.lua ImGui) call this: the same function as the CLI.
function Game:DrawExitPrompt(ui)
  if not self.exitPrompt then return end
  ExitPrompt.draw(self.exitPrompt, ui, function(op) return self:ExitVote(self.hostSeat, op, nil, "button") end)
end

function Game:ExitVoteLines()
  local lines = ExitVote.lines(self.exitVote, exitClock(self), Session.capacity(self.session))
  local requests = self.exitVote and self.exitVote.requests or {}
  local seats = {}
  for seat in pairs(requests) do seats[#seats + 1] = seat end
  table.sort(seats)
  for _, seat in ipairs(seats) do
    local r = requests[seat]
    lines[#lines + 1] = ("exitRequest seat=%d n=%d op=%s door=%s source=%s status=%s why=%s tick=%s at=%.3f"):format(
      seat, r.n, r.op, tostring(r.door or "none"), r.source, tostring(r.status or "rejected"),
      r.why and (tostring(r.why):gsub("%s", "_")) or "none", tostring(r.tick), r.at)
  end
  lines[#lines + 1] = ("exitDoorHook installed=%s hostDoorUses=%d"):format(tostring(self.exitDoorHook == true),
    self.exitDoorUses or 0)
  ExitPrompt.lines(self.exitPrompt, rom.game, lines)
  return lines
end

-- Console: exit start <seat> [door] | exit confirm|cancel <seat> | exit status [req=<token>].
-- Only the host seat goes through the control queue; a guest seat votes from
-- its own client (exitVote message). Both paths reach Game:ExitVote.
function Game:ExitVoteCommand(words)
  local req = words[#words] and words[#words]:match("^req=([%w_%-]+)$")
  local n = req and #words - 1 or #words
  local tail = req and (" req=" .. req) or ""
  local verb = words[2]
  local function reply(head)
    local out = { head .. tail }
    for _, line in ipairs(self:ExitVoteLines()) do out[#out + 1] = "  " .. line end
    return table.concat(out, "\n")
  end
  if verb == "status" and n == 2 then return reply("OK exit status") end
  local seat = tonumber((words[3] or ""):match("^[1-9]%d*$") or "")
  local door = n == 4 and tonumber((words[4] or ""):match("^[1-9]%d*$") or "") or nil
  local usage = "ERR usage: exit start <seat> [door] | exit confirm <seat> | exit cancel <seat> | exit status" .. tail
  if not seat or not Messages.EXIT_OPS[verb] or (verb == "start" and n ~= 3 and n ~= 4) or (verb ~= "start" and n ~= 3)
    or (n == 4 and not door) then return usage end
  if seat ~= self.hostSeat then
    return "ERR exit " .. verb .. " seat=" .. seat .. " is a guest seat: it votes from its own client" .. tail
  end
  local status, why = self:ExitVote(seat, verb, door, "cli")
  local request = "exit " .. verb .. " seat=" .. seat .. (door and (" door=" .. door) or "")
  if not status then return reply("ERR " .. request .. " " .. tostring(why)) end
  return reply("OK " .. request .. " status=" .. status)
end

function Game:InstallExitVote()
  local g = rom.game
  if self.exitDoorHook or not self.session or not Session.isAuthority(self.session) then return end
  local original = g.AttemptUseDoor
  if type(original) ~= "function" then return end
  self.exitDoorHook, self.exitDoorOriginal = true, original
  -- ObstacleData.lua:251-254 OnUseEvents { FunctionName = "AttemptUseDoor" } and
  -- the RoomData OnUsedFunctionName entries reach the global by name
  -- (EventLogic.lua CallFunctionName 62-73), so the wrapper sees every stock door use.
  g.AttemptUseDoor = function(door, args, ...) return self:InterceptDoorUse(original, door, args, ...) end
end

-- The host's stock door use. Without a player server, or for a door the stock
-- function refuses (or that starts an encounter), the stock function runs as
-- is (its own CannotUseDoorPresentation). Otherwise it starts or joins the vote.
function Game:InterceptDoorUse(original, door, args, ...)
  if not self.roomSyncClock or type(door) ~= "table" or not stockId(door.ObjectId)
    or not self:ExitDoorCheck(door.ObjectId) then
    return original(door, args, ...)
  end
  self.exitDoorUses = (self.exitDoorUses or 0) + 1
  local status, why = self:ExitVote(self.hostSeat, "start", door.ObjectId, "door")
  if not status and rom.log then rom.log.info("[H2T-exit] host door use: " .. tostring(why)) end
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
  if self.worldView then WorldView.adopt(self, rom.game) end
  if self.session and Session.isAuthority(self.session) then
    local ok, err = pcall(self.UpdateExitVote, self)
    if ok then ok, err = pcall(self.UpdateExitPrompt, self) end
    if not ok and err ~= self.exitVoteError then rom.log.warning("[H2T-exit] " .. tostring(err)) end
    self.exitVoteError = not ok and err or nil
  end
  StockQuest.update(self, rom.game)
  -- Console commands can drop and replace the slot within a single pump.
  HostInput.checkOwner(self)
  GuestInput.check(self)
  PrimaryDown.update(self, rom.game)
  HubGarden.update(self, rom.game)
  if self.session and Session.isAuthority(self.session) then self:RefreshSeatContext() end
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
  self:InstallRoomSync()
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

function Game:InstallHubObserver()
  self.hubObservation = hubRoomObservation or self.hubObservation or {}
  HubRoom.adopt(self.hubObservation, self)
  HubRoom.install(self.hubObservation, rom.game)
end

-- Every seat is a stock hero under the same damage rules: retail
-- CalculateDamageMultipliers runs with CurrentRun.Hero = the guest seat hero
-- of the hit (hack/seat_scope.lua). Authority only.
function Game:GuestSeatOf(unit)
  for seat in pairs(GuestInput.states(self)) do
    if self:BoundGuestUnit(seat) == unit then return seat end
  end
end

function Game:SeatDamageMultipliers(original, attacker, victim, ...)
  local g = rom.game
  local run = g.CurrentRun
  -- The primary hero table, also inside a task running for another seat.
  local primary = type(run) == "table" and run.Hero and self:PrimaryHero()
  if not primary then return original(attacker, victim, ...) end
  self.seatScope = self.seatScope or SeatScope.new()
  local seat = SeatScope.pick(primary, attacker, victim, function(unit) return self:GuestSeatOf(unit) end)
  if not seat then return original(attacker, victim, ...) end
  -- The seat context (hack/seat_context.lua) owns this seat while it is on.
  if self:SeatContextYield("SeatScope", seat) then return original(attacker, victim, ...) end
  return SeatScope.call(self.seatScope, run, seat, original, attacker, victim, ...)
end

function Game:SeatScopeLine()
  return SeatScope.line(self.seatScope or SeatScope.new())
end

function Game:InstallSeatScope()
  local g = rom.game
  if self.seatScopeOriginal or type(g.CalculateDamageMultipliers) ~= "function" then return end
  local original = g.CalculateDamageMultipliers
  self.seatScopeOriginal = original
  -- Reload replaces this instance's methods while the wrapper stays installed.
  g.CalculateDamageMultipliers = function(...) return self:SeatDamageMultipliers(original, ...) end
end

-- Seat context (D047 P1, hack/seat_context.lua). Authority only; the state
-- lives on this instance and survives a reload (the wrappers call the newest
-- module). config.seatContext = "off" | "on" is the start mode; the control
-- queue switches it (seatctx on|off|status).
function Game:SeatContext()
  if not self.seatContext then
    self.seatContext = SeatContext.new(config and config.seatContext or "off",
      config and config.seatContextRepresentative or "lowest-live")
  end
  self.seatContext.module = SeatContext
  return self.seatContext
end

-- True when the seat context is on and switches for `unit` (the seat hero the
-- patch would serve): the per-symptom patch named `which` (SeatScope,
-- GuestSplash) passes straight through and is counted. A seat the context
-- does not handle (its hero is not retail-ready) keeps the old patch.
function Game:SeatContextYield(which, unit)
  local s = self.seatContext
  if not SeatContext.handles(s, unit) or unit == self:PrimaryHero() then return false end
  s.n["yield" .. which] = (s.n["yield" .. which] or 0) + 1
  return true
end

-- Once per step, outside every task: the seat heroes of this room.
function Game:RefreshSeatContext()
  local s = self.seatContext
  if not s or not s.installed then return end
  SeatContext.repair(s, rom.game)
  local bound = {}
  for seat in pairs(GuestInput.states(self)) do
    local unit = self:BoundGuestUnit(seat)
    if type(unit) == "table" then bound[seat] = unit end
  end
  SeatContext.refresh(s, rom.game, self.hostSeat, bound)
end

-- The primary hero table whatever the running task's seat (tools, status).
function Game:PrimaryHero()
  return SeatContext.primaryHero(self.seatContext, rom.game)
end

function Game:SeatContextLines()
  return SeatContext.lines(self:SeatContext())
end

-- Console: seatctx on|off|status | seatctx representative lowest-live|<seat>
-- | seatctx clear [req=<token>].
function Game:SeatContextCommand(words)
  local req = words[#words] and words[#words]:match("^req=([%w_%-]+)$")
  local n = req and #words - 1 or #words
  local tail = req and (" req=" .. req) or ""
  local s = self:SeatContext()
  local function reply(head)
    local out = { head .. tail }
    for _, line in ipairs(SeatContext.lines(s)) do out[#out + 1] = "  " .. line end
    return table.concat(out, "\n")
  end
  local verb = words[2]
  if not self.session or not Session.isAuthority(self.session) then return "ERR seatctx requires the authority" .. tail end
  if (verb == "on" or verb == "off") and n == 2 then
    local ok, why = SeatContext.setMode(s, rom.game, verb)
    if not ok then return reply("ERR seatctx " .. verb .. " " .. tostring(why)) end
    self:RefreshSeatContext()
    return reply("OK seatctx " .. verb)
  elseif verb == "status" and n == 2 then
    return reply("OK seatctx status")
  elseif verb == "clear" and n == 2 then
    SeatContext.clear(s)
    return reply("OK seatctx clear")
  elseif verb == "integrity" and (n == 2 or n == 3) then
    -- Key sets of the primary hero table and each bound guest seat hero (P2).
    local g = rom.game
    local run, map = g.CurrentRun, g.SessionMapState
    local out = { "OK seatctx integrity" .. tail,
      ("  run room=%s handlingDeath=%s hub=%s primaryDown=%s"):format(
        tostring(type(run) == "table" and run.CurrentRoom and run.CurrentRoom.Name or "none"),
        tostring(type(map) == "table" and map.HandlingDeath == true), tostring(g.CurrentHubRoom and g.CurrentHubRoom.Name or "none"),
        tostring(PrimaryDown.active(self, g) ~= nil)),
      "  primary " .. SeatContext.heroSummary(self:PrimaryHero()) }
    local seats = {}
    for seat in pairs(GuestInput.states(self)) do
      if n == 2 or tostring(seat) == words[3] then seats[#seats + 1] = seat end
    end
    table.sort(seats)
    for _, seat in ipairs(seats) do
      local unit = self:BoundGuestUnit(seat)
      out[#out + 1] = "  seat" .. seat .. " " .. (unit and SeatContext.heroSummary(unit) or "unbound")
      for _, row in ipairs(unit and SeatContext.integrityRows(self:PrimaryHero(), unit) or {}) do
        out[#out + 1] = "    " .. row
      end
    end
    return table.concat(out, "\n")
  elseif verb == "representative" and n == 3 then
    local ok, why = SeatContext.setRepresentative(s, words[3])
    if not ok then return reply("ERR seatctx representative " .. tostring(why)) end
    self:RefreshSeatContext()
    return reply("OK seatctx representative " .. words[3])
  end
  return "ERR usage: seatctx on | off | status | clear | integrity [seat] | representative lowest-live|<seat>" .. tail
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
  if self.session and Session.isAuthority(self.session) then
    self:InstallSeatScope()
    local s = self:SeatContext()
    -- Start mode "on" (config): install once the retail scheduler exists.
    if s.mode == "on" and not s.installed and SeatContext.install(s, rom.game) then self:RefreshSeatContext() end
  end
  if self.session and Session.isAuthority(self.session) and not self.guestSplashInstalled then
    local g = rom.game
    local original = g.CheckOnDamagedPowers
    if type(original) == "function" then
      g.CheckOnDamagedPowers = function(victim, attacker, args, ...)
        if not attacker or not attacker.TraitDictionary or self:SeatContextYield("GuestSplash", attacker)
          or attacker == g.CurrentRun.Hero then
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
  self:InstallRoomSync()
  self:InstallExitVote()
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

-- D029 extension point. The release mod answers the campaign and Guardian
-- stage requests with "unsupported". A stage package that installs
-- hack/campaign_authority.lua sets config.stageCampaignAuthority; the module's
-- install(Game, kit) then replaces these methods and extends KillAll,
-- KillAllReceipt and UseWhilePrimaryDown. A reload imports it again with game.lua.
for _, name in ipairs({ "CampaignPrimaryDown", "CampaignActorlessDownSeats", "CampaignKillTargets",
  "CampaignEncounterTargets", "CampaignSurvivorUse" }) do
  Game[name] = function() return nil, UNSUPPORTED end
end

function Game.InstallStageAuthority(module)
  assert(type(module) == "table" and type(module.install) == "function",
    "hack/campaign_authority.lua must export install")
  return module.install(Game, {
    gameCall = gameCall, finite = finite, stockId = stockId, stockName = stockName,
    activeEnemy = activeEnemy, groupIds = groupIds, killRoom = killRoom, sameKillRoom = sameKillRoom,
    killTarget = killTarget, settleKill = settleKill,
  })
end

if config and config.stageCampaignAuthority then
  Game.InstallStageAuthority(import("hack/campaign_authority.lua"))
end

return Game
