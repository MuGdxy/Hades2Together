-- Observe the stock hero attachment before either order of the load callbacks.
local Messages = import("protocol/messages.lua")
local HubRoom = { name = "Hub_Main" }

function HubRoom.observe(state, game, original, room, ...)
  if room ~= game.CurrentHubRoom or type(room) ~= "table" or room.Name ~= HubRoom.name then
    return original(room, ...)
  end
  local generation = game.SessionState and game.SessionState.MapLoads
  local mapState, run = game.SessionMapState, game.CurrentRun
  state.setup = nil
  local results = table.pack(original(room, ...))
  local hero = run and run.Hero
  local id = hero and hero.ObjectId
  if game.CurrentRun == run and game.CurrentHubRoom == room and game.SessionMapState == mapState
    and game.SessionState and game.SessionState.MapLoads == generation
    and Messages.validTick(id) and id > 0 then
    state.setup = { room = room, run = run, hero = hero, id = id, generation = generation, mapState = mapState }
  end
  return table.unpack(results, 1, results.n)
end

function HubRoom.install(state, game)
  if state.installed then return end
  local original = game.SetupHeroObject
  if type(original) == "function" then
    game.SetupHeroObject = function(...) return HubRoom.observe(state, game, original, ...) end
    state.installed = true
  elseif not state.waiting and type(game.OnPreThingCreation) == "function" then
    -- RoomLogic defines SetupHeroObject before the native map-load callbacks.
    game.OnPreThingCreation({ function() HubRoom.install(state, game) end })
    state.waiting = true
  end
end

return HubRoom
