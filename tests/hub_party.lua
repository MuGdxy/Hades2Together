-- Each invocation has its own game and session. Engine and sampler calls are modeled.
local scenario = arg[1]
assert(scenario == "room" or scenario == "seats" or scenario == "reconnect",
  "usage: texlua tests/hub_party.lua room|seats|reconnect")
local env = setmetatable({ _PLUGIN = { plugins_mod_folder_path = "src" } }, { __index = _G })
local modules = {}
function env.import(path)
  if not modules[path] then modules[path] = assert(loadfile("src/" .. path, "t", env))() end
  return modules[path]
end

local Session = env.import("protocol/session.lua")
local Game = env.import("hack/game.lua")
local session = Session.new("serve")
local authority = Game.new(session)
local preLoad, anyLoad
local hub = { Name = "Hub_Main", BlockCombat = true }
local combat = { Name = "F_Combat01", Encounter = { Name = "OldCombat", Completed = true }, Leaving = true }
local primary = { ObjectId = 90, Health = 30, MaxHealth = 30, IsDead = true }
local run = { Hero = primary, CurrentRoom = combat }
local positions, units, markerNames, markerSeq = {}, {}, {}, 1000
local function place(id)
  positions[id] = { X = id + 0.25, Y = -id }
end
for _, id in ipairs({ 90, 91, 92, 93, 94 }) do place(id) end
local stock = {
  GameState = {}, -- the authority has a world before it seats anyone (D087 Game:JoinFacts)
  HubRoomData = { Hub_Main = hub },
  CurrentRun = run, SessionState = { MapLoads = 1 },
  SessionMapState = { DeferredObstacleInitializationFinished = true },
  MapState = {},
  ActiveEnemies = { [94] = { ObjectId = 94, Health = 10, MaxHealth = 10 } },
  OnPreThingCreation = function(args) preLoad = args[1] end,
  OnAnyLoad = function(args) anyLoad = args[1] end,
  GetConfigOptionValue = function(args) assert(args.Name == "AllowSaveLoad"); return false end,
  IsInputAllowed = function() return true end,
  IdExists = function(args) return positions[args.Id] ~= nil end,
  IsAlive = function(args) return positions[args.Id] ~= nil end,
  GetLocation = function(args) return positions[args.Id] end,
  GetName = function(args)
    if markerNames[args.Id] then return markerNames[args.Id] end
    return args.Id == 94 and "Guard" or "_PlayerUnit"
  end,
  SpawnObstacle = function(args)
    markerSeq = markerSeq + 1
    positions[markerSeq] = { X = args.LocationX, Y = args.LocationY }
    markerNames[markerSeq] = args.Name
    return markerSeq
  end,
  Destroy = function(args)
    positions[args.Id], markerNames[args.Id] = nil, nil
  end,
  GetIds = function(args)
    if args.Name == "EnemyTeam" then return { 94 } end
    error("unexpected GetIds(" .. tostring(args.Name) .. ")")
  end,
  GetClosest = function() error("SpawnPoints GetClosest must not be called") end,
  IsLocationBlocked = function() return false end,
  HeroData = { DefaultWeapon = "WeaponStaffSwing" },
  CreateNewHero = function(_, args)
    return { Health = 30, MaxHealth = 30, Weapons = { [args.WeaponName] = true } }
  end,
  AttachLua = function(args) units[args.Id] = args.Table end,
}

local connected, cleared, samples, guests = {}, {}, {}, {}
local function connect(seat, token, online)
  if online then
    assert(not connected[seat])
    connected[seat], cleared[seat] = token, nil
  else
    assert(connected[seat] == token)
    connected[seat], cleared[seat] = nil, nil
  end
  return true
end
local function submit(seat, token, seq, x, y, aimX, aimY, buttons)
  assert(connected[seat] == token and cleared[seat])
  assert(aimX == 0 and aimY == 0 and buttons == 0)
  samples[seat] = { seq = seq, x = x, y = y }
  return true
end
local readyTrace = { outcome = "complete", owner_same = true, stock_same = true,
  direct_neutral = true, sample_neutral = true, handler_neutral = true }
local native = {
  register_file_redirect = function() end,
  h2t_sampler_install = function() return "ready" end,
  h2t_sampler_observe = function(id) assert(id == primary.ObjectId); return readyTrace end,
  h2t_sampler_resume = function() return true end,
  h2t_sampler_arm = function() error("sampler already observes the stock owner") end,
  h2t_active_bind = function(id, load, seat)
    assert(id == primary.ObjectId and load == stock.SessionState.MapLoads and seat == 1)
    return true
  end,
  h2t_active_connect = function(token) return connect(1, token, true) end,
  h2t_active_disconnect = function(token) return connect(1, token, false) end,
  h2t_active_clear = function(token) cleared[1] = connected[1] == token; return cleared[1] end,
  h2t_active_audit = function() return { valid = true, complete = true, batch = 1 } end,
  h2t_active_revoke = function() connected[1], cleared[1] = nil, nil; return true end,
  h2t_active_submit = function(...) return submit(1, ...) end,
  h2t_guest_capacity = function() return 4 end,
  h2t_guest_owner = function(id, load, point, retain, _, seat, reserve)
    if not retain then
      assert(id == 0 and guests[seat].load == load and reserve)
      guests[seat], connected[seat], cleared[seat] = nil, nil, nil
      return { epoch = 0 }
    end
    if point ~= 0 then
      assert(id == primary.ObjectId and not guests[seat])
      local object = 90 + seat - 1
      positions[object], units[object] = positions[point], nil
      guests[seat] = { id = object, load = load, publication = load * 10 + seat, inputBound = true }
    end
    return guests[seat] or { status = "empty" }
  end,
  h2t_guest_actor = function(seat)
    local guest = guests[seat]
    if not guest then return end
    local actor = units[guest.id]
    return { id = guest.id, load = guest.load, actor = actor, empty = actor == nil }
  end,
  h2t_guest_connection = function(load, publication, token, online, seat)
    assert(load == guests[seat].load and publication == guests[seat].publication)
    return connect(seat, token, online)
  end,
  h2t_guest_clear = function(publication, token, seat)
    assert(publication == guests[seat].publication)
    cleared[seat] = connected[seat] == token
    return cleared[seat]
  end,
  h2t_guest_submit = function(load, publication, token, seq, x, y, aimX, aimY, buttons, seat)
    assert(load == guests[seat].load and publication == guests[seat].publication)
    return submit(seat, token, seq, x, y, aimX, aimY, buttons)
  end,
}
env.rom = { game = stock, data = native }
authority:Install()
if scenario == "room" then
  anyLoad({ name = combat.Name })
  authority:SyncRoomOffers()
  local ended = authority:ReadActors()
  assert(ended.room.name == combat.Name and ended.room.encounter.name == "OldCombat")
  assert(not ended.heroes[1].alive and ended.enemies[1].id == 94)
  stock.SessionState.MapLoads = 2
  stock.SessionMapState = { DeferredObstacleInitializationFinished = true }
  assert(not authority:ReadActors().room and #authority:ReadActors().heroes == 0)
end
primary.ObjectId = nil -- Stock RunStateInit clears it at pre-thing creation.
stock.SetupHeroObject = function(room)
  assert(room == stock.CurrentHubRoom)
  primary.ObjectId = 90
  units[90] = primary
  return "stock return", nil, true
end
-- The next control pump hooks the hub setup now that the script defined it
-- (the registry attaches a pending name, hack/hooks.lua).
authority:Install()
anyLoad({ name = hub.Name })
assert(authority:ReadActors().room == nil and #authority:ReadActors().heroes == 0)
stock.CurrentHubRoom = hub
local first, second, third = stock.SetupHeroObject(hub)
assert(first == "stock return" and second == nil and third)
local opening = authority:ReadActors()
assert(opening.room and opening.room.name == hub.Name and run.CurrentRoom == combat)
assert(opening.room.encounter == nil and opening.room.rewards == nil and #opening.enemies == 0)
assert(#opening.heroes == 1 and opening.heroes[1].alive and primary.IsDead)

local function changeWorld()
  stock.SessionState.MapLoads = stock.SessionState.MapLoads + 1
  stock.SessionMapState = {}
end
local function assertAbsent()
  local actors = authority:ReadActors()
  assert(not actors.room and #actors.heroes == 0 and #actors.enemies == 0)
  assert(not authority:BindHero(1) and not authority:BindHero(3))
end

if scenario == "room" then
  changeWorld()
  assertAbsent()
  -- The same hub source table can recur. The old setup receipt is insufficient.
  anyLoad({ name = hub.Name })
  stock.SessionMapState.DeferredObstacleInitializationFinished = true
  assertAbsent()
  -- Conversely, stale CurrentHubRoom must not supersede the actual combat load.
  run.CurrentRoom = { Name = "F_Combat01", Encounter = { Name = "NewCombat", Completed = false } }
  primary.IsDead = false
  anyLoad({ name = run.CurrentRoom.Name })
  authority:SyncRoomOffers()
  local resumed = authority:ReadActors()
  assert(resumed.room.id > opening.room.id and resumed.room.name == "F_Combat01")
  assert(resumed.room.encounter.name == "NewCombat" and #resumed.enemies == 1)
  assert(#resumed.heroes == 1 and resumed.heroes[1].id == 90)

  changeWorld()
  stock.SessionMapState.DeferredObstacleInitializationFinished = true
  primary.ObjectId = nil
  stock.SetupHeroObject(hub)
  anyLoad({ name = hub.Name })
  local returned = authority:ReadActors()
  assert(returned.room.name == hub.Name and returned.room.id > resumed.room.id)
  assert(#returned.heroes == 1 and returned.heroes[1].id == 90)
  print("modeled Crossroads identity, conflicting stock tables, and room invalidation passed")
  return
end

local socket = require("socket")
local Server = env.import("authority/server.lua")
local Client = env.import("client/connection.lua")
local View = env.import("client/view.lua")
local server = assert(Server.live(socket, 0, authority))
local clients = {}
local function pumpUntil(check)
  -- check() is the completion signal; 30 s only guards a dead socket (D079 for tests).
  local deadline = socket.gettime() + 30
  repeat
    authority:UpdateInputOwner()
    assert(server:step())
    for _, client in pairs(clients) do
      local events, failure = client:poll()
      assert(not failure, failure)
      for _, event in ipairs(events) do
        assert(event.kind ~= "error", event.msg.reason)
      end
    end
    if check() then return end
    socket.sleep(0.005)
  until socket.gettime() > deadline
  error("timed out waiting for party lifecycle")
end
local function join(seat)
  clients[seat] = assert(Client.connect(socket, server:port(), "CLI " .. seat, nil, nil, View.new()))
  pumpUntil(function() return clients[seat].playerId ~= nil end)
  assert(clients[seat].playerId == seat)
end
local seats = scenario == "seats" and 4 or 2
for seat = 1, seats do join(seat) end
-- The authority projection every snap2 is built from, and each client's
-- newest snap2 of the same room instance.
local function seesParty(offlineSeat)
  local actors = authority:ReadActors()
  if not actors.room or #actors.heroes ~= seats then return false end
  assert(actors.room.id == opening.room.id and actors.room.name == hub.Name and #actors.enemies == 0)
  for seat, entry in ipairs(actors.heroes) do
    assert(entry.playerId == seat and entry.id == 89 + seat and entry.alive)
    if entry.connected ~= (seat ~= offlineSeat) then return false end
  end
  for _, client in pairs(clients) do
    local newest = client.view.snaps[#client.view.snaps]
    if not newest or newest.room.inst ~= opening.room.id or newest.room.name ~= hub.Name then return false end
  end
  return true
end
pumpUntil(function()
  for seat = 1, seats do if not cleared[seat] then return false end end
  return seesParty()
end)
for seat, client in ipairs(clients) do
  local newest = client.view.snaps[#client.view.snaps]
  assert(newest.room.name == "Hub_Main" and newest.room.inst == opening.room.id)
  assert(authority:BindHero(seat) == 89 + seat)
  assert(client:sendInput({ moveX = seat / 4, moveY = -seat / 4 }))
end
pumpUntil(function()
  for seat = 1, seats do if not samples[seat] then return false end end
  return true
end)
for seat, sample in ipairs(samples) do assert(sample.seq == 1 and sample.x == seat / 4 and sample.y == -seat / 4) end

if scenario == "reconnect" then
  local slot, retained = session.slots[2], authority:BoundGuestUnit(2)
  clients[2]:close()
  clients[2] = nil
  pumpUntil(function() return seesParty(2) and not connected[2] end)
  assert(authority:BoundGuestUnit(2) == retained)
  assert(not authority:SubmitInput(1, 2, {}))
  join(2)
  pumpUntil(function() return seesParty() and cleared[2] end)
  assert(connected[2] == 2 and session.slots[2] == slot and authority:BoundGuestUnit(2) == retained)
  assert(clients[2]:sendInput({}))
  pumpUntil(function() return samples[2].seq == 2 end)
  print("retained Crossroads seat, actor, and input ownership across TCP reconnect passed")
else
  -- Old stock and native tables persist during the change of world.
  changeWorld()
  assertAbsent()
  assert(not authority:SubmitInput(1, 1, {}) and not authority:SubmitInput(1, 3, {}))
  pumpUntil(function()
    local actors = authority:ReadActors()
    return not actors.room and #actors.heroes == 0 and clients[1].view.noRoom ~= nil
  end)
  assert(not connected[1] and not connected[3])
  print("four independent Crossroads TCP seats, input routes, and snapshot invalidation passed")
end
for _, client in pairs(clients) do client:close() end
server:close()
