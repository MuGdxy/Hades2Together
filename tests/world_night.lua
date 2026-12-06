-- Model engine map publication and stock run identity without playing a night.
local modules = {}
local env = setmetatable({}, { __index = _G })
function env.import(path)
  if not modules[path] then modules[path] = assert(loadfile("src/" .. path, "t", env))() end
  return modules[path]
end

local main = { Name = "Hub_Main" }
local preRun = { Name = "Hub_PreRun" }
local hero = { ObjectId = 1, IsDead = true, Health = 30, MaxHealth = 30 }
local run = { Hero = hero, CurrentRoom = { Name = "F_Combat01" } }
local onLoad
local stock = {
  CurrentRun = run,
  SessionState = { MapLoads = 0 },
  HubRoomData = { Hub_Main = main, Hub_PreRun = preRun },
  OnAnyLoad = function(args) onLoad = args[1] end,
  IdExists = function(args) return args.Id == 1 end,
  IsAlive = function(args) return args.Id == 1 end,
  GetName = function() return "_PlayerUnit" end,
  GetLocation = function() return { X = 20, Y = 30 } end,
  GetConfigOptionValue = function(args) assert(args.Name == "AllowSaveLoad"); return false end,
}
function stock.SetupHeroObject(room)
  assert(room == stock.CurrentHubRoom)
  stock.CurrentRun.Hero.ObjectId = 1
  return "attached", nil, true
end
env.rom = { game = stock }
local Session = env.import("protocol/session.lua")
local session = Session.new("serve")
assert(Session.join(session, "Primary") == 1)
local authority = env.import("hack/game.lua").new(session)
authority:Install()

local menu = env.import("hack/menu.lua")
local control = { statusPath = "isolated-status.txt", console = { session = session } }
local function statusText()
  local lines = {}
  env.io = { open = function(path, mode)
    assert(path == control.statusPath and mode == "wb")
    return {
      write = function(_, line) lines[#lines + 1] = line end,
      close = function() end,
    }
  end }
  menu.publish(control, authority, "test")
  return table.concat(lines)
end

local function preLoad()
  stock.SessionState.MapLoads = stock.SessionState.MapLoads + 1
  stock.SessionMapState = { DeferredObstacleInitializationFinished = true }
  stock.CurrentRun.Hero.ObjectId = nil
end

local function expect(phase, generation, room, roomGeneration)
  local status = authority:NightStatus()
  assert(status.phase == phase, status.phase .. " ~= " .. phase)
  assert(status.generation == generation and status.room == room and status.roomGeneration == roomGeneration)
  assert(status.roomId == (room and authority:ReadActors().room.id))
end

preLoad()
stock.CurrentHubRoom = main
stock.SetupHeroObject(main)
onLoad({ name = main.Name })
assert(authority:ReadActors().room.name == main.Name)
expect("hub", nil, main.Name, 1)

preLoad()
onLoad({ name = preRun.Name })
assert(not authority:ReadActors().room)
stock.CurrentHubRoom = preRun
stock.SetupHeroObject(preRun)
local actors = authority:ReadActors()
assert(actors.room and actors.room.name == preRun.Name,
  "Hub_PreRun stock setup completed but authority room is missing")
assert(actors.heroes[1].alive and authority:StockSeat() == 1 and select(2, authority:SeatWorld()) == hero)
local prepId = actors.room.id
onLoad({ name = main.Name }) -- Late notification from the prior room.
onLoad({ name = preRun.Name })
assert(authority:ReadActors().room.id == prepId and authority:HeroStands(preRun, hero))
expect("hub", nil, preRun.Name, 2)
local ready = statusText()
assert(ready:find("\nnight=hub generation=none room=Hub_PreRun roomGeneration=2\n", 1, true))
assert(ready:find("\nroom=Hub_PreRun id=" .. prepId .. "\n", 1, true))

stock.CurrentRun, stock.CurrentHubRoom = nil, nil -- Stock EndRun.
expect("transition")
assert(statusText():find("\nroom=unavailable\n", 1, true))
local first = { Name = "F_Combat01" }
run = { Hero = { Health = 30, MaxHealth = 30 }, CurrentRoom = first } -- Stock StartNewRun.
stock.CurrentRun = run
onLoad({ name = preRun.Name })
expect("transition")
assert(not authority:ReadActors().room)

preLoad()
onLoad({ name = first.Name })
expect("transition") -- Wait for the primary to attach in this map.
run.Hero.ObjectId = 1
expect("active", 1, first.Name, 3)
local firstId = authority:ReadActors().room.id

first.Leaving = true
expect("transition", 1, first.Name, 3)
local nextRoom = { Name = first.Name } -- A same-map instance still needs its own generation.
run.CurrentRoom = nextRoom
onLoad({ name = first.Name })
assert(not authority:LoadedRoom(first) and not authority:LoadedRoom(nextRoom))
expect("transition", 1)
preLoad()
onLoad({ name = nextRoom.Name })
run.Hero.ObjectId = 1
expect("active", 1, nextRoom.Name, 4)
assert(authority:ReadActors().room.id > firstId)

stock.SessionMapState.HandlingDeath = true
run.Hero.IsDead = true
expect("retired", 1, nextRoom.Name, 4)
preLoad()
expect("retired", 1)
stock.CurrentHubRoom = main
local a, b, c = stock.SetupHeroObject(main)
assert(a == "attached" and b == nil and c)
onLoad({ name = main.Name })
expect("retired", 1, main.Name, 5)
assert(stock.CurrentRun == run and run.CurrentRoom == nextRoom and authority:ReadActors().heroes[1].alive)

local late = coroutine.create(function()
  authority:ObserveHeroSetup(function() coroutine.yield() end, main)
end)
assert(coroutine.resume(late))
preLoad()
stock.CurrentHubRoom = preRun
stock.SetupHeroObject(preRun)
onLoad({ name = preRun.Name })
assert(coroutine.resume(late))
onLoad({ name = nextRoom.Name })
expect("retired", 1, preRun.Name, 6)
assert(authority:ReadActors().room.name == preRun.Name)

local ended = run
stock.GameState = { RunHistory = { ended } }
stock.CurrentRun, stock.CurrentHubRoom = nil, nil
expect("transition", 1)
run = { Hero = { ObjectId = 1 }, CurrentRoom = { Name = first.Name } }
stock.CurrentRun = run
onLoad({ name = first.Name }) -- Same engine generation as the previous hub.
expect("transition", 1)
preLoad()
run.Hero.ObjectId = 1
onLoad({ name = first.Name })
onLoad({ name = first.Name })
onLoad({ name = preRun.Name })
expect("active", 2, first.Name, 7)
assert(stock.CurrentRun == run and #stock.GameState.RunHistory == 1 and stock.GameState.RunHistory[1] == ended)
print("world night boundary passed")
