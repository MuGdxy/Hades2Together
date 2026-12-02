-- The loaded room: which stock room this Game tracks per map load (combat
-- rooms and the Crossroads hub). Part of the Game class (hack/game.lua).

local HubRoom = import("hack/hub_room.lua")
local PrimaryDown = import("hack/primary_down.lua")
local Util = import("hack/game_util.lua")
local gameCall = Util.gameCall
local stockName = Util.stockName
local stockId = Util.stockId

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

function Game:InstallHubObserver()
  self.hubObservation = hubRoomObservation or self.hubObservation or {}
  HubRoom.adopt(self.hubObservation, self)
  HubRoom.install(self.hubObservation, rom.game)
end

Part.trackRoom = trackRoom

return Part
