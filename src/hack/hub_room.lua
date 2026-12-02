-- Observe the stock hero attachment before either order of the load callbacks.
local Messages = import("protocol/messages.lua")
local SeatContext = import("hack/seat_context.lua")
local HubRoom = { name = "Hub_Main" }

function HubRoom.isMap(game, name)
  return type(game.HubRoomData) == "table" and type(game.HubRoomData[name]) == "table"
end

local function identity(game)
  return { room = game.CurrentHubRoom, generation = game.SessionState and game.SessionState.MapLoads,
    mapState = game.SessionMapState, run = game.CurrentRun }
end

local function capture(game, original, room, ...)
  local before = identity(game)
  local results = table.pack(original(room, ...))
  local after = identity(game)
  -- The hero retail just attached (the hook runs as the stock unit's hero).
  after.hero = SeatContext.taskHero(game)
  after.id = after.hero and after.hero.ObjectId
  return { room = room, before = before, after = after }, results
end

local function confirmed(facts)
  local room, before, after = facts.room, facts.before, facts.after
  if type(room) == "table" and before.room == room and after.room == room
    and before.run == after.run and before.mapState == after.mapState and before.generation == after.generation
    and Messages.validTick(after.generation) and after.generation > 0
    and Messages.validTick(after.id) and after.id > 0 then
    return after
  end
end

-- The stock SetupHeroObject of the hub (registry owner "hubRoom",
-- Game:ObserveHeroSetup): records the hero attachment of this hub load.
function HubRoom.observe(state, game, original, room, ...)
  if type(room) ~= "table" or room ~= game.CurrentHubRoom or not HubRoom.isMap(game, room.Name) then
    return original(room, ...)
  end
  local facts, results = capture(game, original, room, ...)
  state.setup = confirmed(facts) or state.setup
  return table.unpack(results, 1, results.n)
end

return HubRoom
