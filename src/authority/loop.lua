local Engine = import("hack/engine.lua")
local Party = import("gameplay/party.lua")
local Messages = import("protocol/messages.lua")
local Room = import("protocol/room.lua")

local Authority = {}

-- The engine runs the stock rules. This loop only forwards input and observes
-- the engine's state after each step; it issues no gameplay commands.
function Authority.start(engine, options)
  Engine.assert(engine)
  options = options or {}
  return {
    engine = engine,
    party = Party.new(options.maxPlayers),
    tick = 0,
  }
end

function Authority.addPlayer(auth, playerId, spec)
  local ok, err = Party.add(auth.party, playerId)
  if not ok then
    return false, err
  end
  auth.engine:BindHero(playerId, spec)
  return true
end

function Authority.step(auth, inputs)
  auth.tick = auth.tick + 1
  for _, frame in ipairs(inputs or {}) do
    auth.engine:PushInput(frame.playerId, frame)
  end

  local actors = auth.engine:ReadActors()
  local room = actors.room
  if room ~= nil then
    assert(Room.valid(room, auth.party.maxPlayers), "invalid authoritative room projection")
    assert(not auth.roomId or room.id >= auth.roomId, "authoritative room instance regressed")
    auth.roomId = room.id
  end
  return {
    snapshot = Messages.snapshot(auth.tick, actors.heroes, actors.enemies, room),
    commands = {},
  }
end

return Authority
