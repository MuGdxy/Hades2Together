-- The loaded room: which stock room this Game tracks per map load (combat
-- rooms and the Crossroads hub). Part of the Game class (hack/game.lua).

local HubRoom = import("hack/hub_room.lua")
local Down = import("hack/down.lua")
local Util = import("hack/game_util.lua")
local gameCall = Util.gameCall
local stockName = Util.stockName
local stockId = Util.stockId
local roomInstance = Util.roomInstance

local Part = { methods = {} }
local Game = Part.methods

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
    local observation = self.hubObservation
    local setup = observation and observation.setup
    local hero = self:StockHero()
    if not setup or not hero or room ~= game.CurrentHubRoom or setup.run ~= run
      or setup.hero ~= hero or setup.id ~= hero.ObjectId then return nil end
    local ok, exists = gameCall("IdExists", { Id = setup.id })
    if not ok or exists ~= true then return nil end
  elseif room ~= run.CurrentRoom then
    return nil
  end
  return load
end

-- D137 W7-A (Astra Blocker #1): Resolve the authoritative room instance ID using the
-- exact same allocator (`Util.roomInstance`) as `hack/actors.lua` as soon as the tracked
-- `roomLoad` becomes ready (e.g. after DeferredObstacleInitializationFinished flips true).
function Game:ResolveRoomInstance(room)
  local load = self:LoadedRoom(room)
  if not load then return nil end
  return roomInstance(self, load)
end

-- D137 W7-A / W8-A (Astra Blocker #1 & Note #6): True when a map load / room transition is in
-- flight and room identity has not yet resolved (including the pre-OnMap window after retail
-- RoomLogic.lua replaces CurrentRun.CurrentRoom before calling LoadMap, or while
-- DeferredObstacleInitializationFinished == false), so the authority pauses side-effectful inputs.
function Game:IsRoomTransitionPending(room)
  local game = type(rom) == "table" and rom.game or nil
  if type(game) ~= "table" then return false end
  if room == nil then
    local run = type(game.CurrentRun) == "table" and game.CurrentRun or nil
    room = (HubRoom.isMap(game, self.map) and game.CurrentHubRoom)
      or (run and run.CurrentRoom)
      or nil
  end
  if type(room) == "table" and self:LoadedRoom(room) ~= nil then
    return false
  end
  if type(game.SessionMapState) == "table" and game.SessionMapState.DeferredObstacleInitializationFinished == false then
    return true
  end
  if type(self.roomLoad) == "table" then
    if self.roomLoad.id == nil then
      return true
    end
    if type(room) == "table" then
      if self.roomLoad.room ~= nil then
        if self.roomLoad.room ~= room then
          return true
        end
      elseif self.roomLoad.name ~= nil and self.roomLoad.name ~= room.Name then
        return true
      end
    end
    if type(game.CurrentRun) == "table" and self.roomLoad.run ~= nil and self.roomLoad.run ~= game.CurrentRun then
      return true
    end
    if type(game.SessionState) == "table" and self.roomLoad.generation ~= nil
      and game.SessionState.MapLoads ~= nil and self.roomLoad.generation ~= game.SessionState.MapLoads then
      return true
    end
    return false
  end
  if self.map ~= nil then
    return true
  end
  return false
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

local function trackRoom(self, name, room, generation, mapState, run)
  if self.roomLoad or type(room) ~= "table" or not stockName(name) or room.Name ~= name
    or not stockId(generation) or type(mapState) ~= "table" then return end
  self.roomLoad = {
    room = room, name = name, generation = generation, mapState = mapState, run = run,
    encounters = {}, encounterSerial = 0,
  }
end

function Game:TrackHubRoom()
  local observation = self.hubObservation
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
  local results = table.pack(HubRoom.observe(self:InstallHubObserver(), stock, original, room, ...))
  if run == stock.CurrentRun and map == stock.SessionMapState then Down.heroSetup(self, stock, room) end
  return table.unpack(results, 1, results.n)
end

-- The hub hero attachment facts (hack/hub_room.lua); the SetupHeroObject
-- hook is registered with the others (Game:InstallHooks).
function Game:InstallHubObserver()
  self.hubObservation = self.hubObservation or {}
  return self.hubObservation
end

Part.trackRoom = trackRoom

return Part
