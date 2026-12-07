-- The test kit's seat teleport (kit/teleport.lua, testing.md
-- rule 8): absolute position, next to a named object / id / another seat's
-- hero, the readback (position, distance, SeatInUseReach) and the refusals.
--   texlua tests/teleport.lua
local positions = { [40000] = { X = 0, Y = 0 }, [40002] = { X = 100, Y = 0 }, [500] = { X = 1000, Y = 0 }, [700] = { X = -400, Y = 50 } }
local calls = {}
local stock = {
  ActiveEnemies = { [500] = { ObjectId = 500, Name = "NPC_Nemesis_01", InteractDistance = 300 } },
  MapState = { ActiveObstacles = { [700] = { ObjectId = 700, Name = "HealDrop" } }, OfferedExitDoors = {} },
  LootObjects = {},
}
function stock.GetLocation(args)
  local p = positions[args.Id]
  return p and { X = p.X, Y = p.Y } or nil
end
function stock.Teleport(args)
  calls[#calls + 1] = args
  local base = args.DestinationId and positions[args.DestinationId] or { X = 0, Y = 0 }
  positions[args.Id] = { X = base.X + (args.OffsetX or 0), Y = base.Y + (args.OffsetY or 0) }
end
local env = setmetatable({ config = {}, rom = { game = stock, log = { info = print, warning = print } } }, { __index = _G })
local modules = {}
function env.import(path)
  if not modules[path] then
    local file = path:match("^kit/(.*)$") or path:match("^test/(.*)$")
    modules[path] = assert(loadfile(file and ("kit/" .. file) or ("src/" .. path), "t", env))()
  end
  return modules[path]
end
local Session = env.import("protocol/session.lua")
local Teleport = env.import("kit/teleport.lua")
local session = Session.new("serve")
local game = { session = session }
for k, f in pairs(Teleport.methods) do game[k] = f end
local heroes = { [1] = { ObjectId = 40000 }, [2] = { ObjectId = 40002 } }
function game:SeatHero(seat) return heroes[seat] end
function game:location(id)
  local p = stock.GetLocation({ Id = id })
  if p then return p.X, p.Y end
end
function game:SeatInUseReach(seat, object)
  local x, y = self:location(self:SeatHero(seat).ObjectId)
  local ox, oy = self:location(object.ObjectId)
  local reach = object.InteractDistance or 200
  local d = math.sqrt((ox - x) ^ 2 + (oy - y) ^ 2)
  return d <= reach, d, reach
end
local console = { session = session }
local function run(line)
  local words = {}
  for w in line:gmatch("%S+") do words[#words + 1] = w end
  return Teleport.teleport(console, words, { game = game })
end

local failures, passed = 0, 0
local function test(name, fn)
  local ok, err = xpcall(fn, debug.traceback)
  if ok then passed = passed + 1; print("ok   " .. name) else failures = failures + 1; print("FAIL " .. name .. "\n" .. tostring(err)) end
end
local function eq(a, b, what) if a ~= b then error(("%s: expected %s, got %s"):format(what or "eq", tostring(b), tostring(a)), 2) end end

test("absolute position: the stock Teleport without a destination", function()
  eq(run("teleport 2 350,-20 req=a"), "OK teleport seat=2 x=350.0 y=-20.0 target=none distance=none reach=none inReach=none req=a")
  eq(calls[#calls].Id, 40002); eq(calls[#calls].DestinationId, nil)
end)

test("near a named NPC: within its use reach, read back by SeatInUseReach", function()
  eq(run("teleport 2 near NPC_Nemesis_01"), "OK teleport seat=2 x=900.0 y=0.0 target=NPC_Nemesis_01:500 distance=100.0 reach=300.0 inReach=true")
  eq(calls[#calls].DestinationId, 500); eq(calls[#calls].OffsetX, -100)
  eq(run("teleport 2 near 500 600"):match("inReach=%a+"), "inReach=false", "600 away is out of reach")
end)

test("near an obstacle id or another seat's hero", function()
  eq(run("teleport 1 near 700 50"):match("^OK teleport seat=1 x=%-450.0 y=50.0 target=HealDrop:700 distance=50.0"), "OK teleport seat=1 x=-450.0 y=50.0 target=HealDrop:700 distance=50.0")
  eq(run("teleport 1 near seat:2 80"):match("target=seat2:40002 distance=80.0"), "target=seat2:40002 distance=80.0")
end)

test("refusals", function()
  eq(run("teleport 2 near Nobody"), "ERR teleport no_object_Nobody_in_this_room")
  eq(run("teleport 3 1,2"), "ERR teleport seat_3_has_no_hero_here")
  eq(run("teleport 2 1;2"):match("^ERR usage"), "ERR usage")
  eq(run("teleport x 1,2"):match("^ERR usage"), "ERR usage")
  eq(Teleport.teleport({ session = Session.new("play") }, { "teleport", "1", "1,2" }, { game = game }), "ERR teleport requires local authority")
end)

print(("teleport: %d passed, %d failed"):format(passed, failures))
if failures > 0 then os.exit(1) end
