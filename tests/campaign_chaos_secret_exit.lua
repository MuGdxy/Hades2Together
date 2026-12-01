-- Exercise the original secret-door callback and separate room-arrival receipt.
package.path = "./src/?.lua;" .. package.path
import = function(path) return require((path:gsub("%.lua$", ""):gsub("/", "."))) end
-- D029: the Guardian scope ships only in stage packages.
package.preload["hack.guardian_scope"] = function() return dofile("tools/stages/guardian-scope.lua") end

local Session = import("protocol/session.lua")
local stock, base, frozen, geometry = assert(arg[1]), assert(arg[2]), assert(arg[3]), assert(arg[4])
local function read(path)
  local file = assert(io.open(path, "r"))
  local data = file:read("*a")
  file:close()
  return data
end

local observed = read(frozen)
for _, id in ipairs({ "r3070682d8fed4430b704deffd6a31c8b", "r009dfa2d184a400a884334b30a5d1ced" }) do
  local ack = assert(observed:match("campaignAck=" .. id .. "[^\r\n]+"))
  assert(ack:find("reason=stock_target_unreachable", 1, true) and ack:find("distance=1847", 1, true)
    and ack:find("pressed=false", 1, true) and ack:find("key=F_Combat12", 1, true))
end
local obstacles = read(geometry)
assert(obstacles:find('Name = "SecretExitDoor"', 1, true) and obstacles:find('InheritFrom = "SecretDoor"', 1, true)
  and obstacles:find("Distance = 180.0", 1, true))
local source = read(stock .. "/RoomLogic.lua")
local stockDoor = source:sub(assert(source:find("function AttemptUseDoor(", 1, true)),
  assert(source:find("function CheckSpecialDoorRequirement(", 1, true)) - 1)

local function fixture(legacy)
  local adapter = dofile(legacy and base or "tools/stages/campaign-actions.lua")
  local session, generation = Session.new("serve"), 253
  config = { stageName = "Campaign", stageMap = "F_Opening01", stagePlayerSeats = {} }
  for seat = 1, 4 do
    local name = "Player" .. seat
    assert(Session.join(session, name, seat))
    config.stagePlayerSeats[name] = seat
  end
  local hero = { ObjectId = 40000, Health = 17 }
  local party = { hero, { ObjectId = 1000001, Health = 26 }, { ObjectId = 1000002, Health = 30 },
    { ObjectId = 1000003, Health = 30 } }
  local points = { [40000] = { 7319.7065, 5341.2373 }, [1000001] = { 6950.0181, 5725.5220 },
    [1000002] = { 7759.6069, 4960.2671 }, [1000003] = { 8764.1895, 4394.0752 },
    [571041] = { 8970, 4512 }, [561966] = { 8549, 4292 } }
  local target = { ObjectId = 571041, Name = "SecretExitDoor", Room = { Name = "F_Combat12" },
    ReadyToUse = true, ExitFunctionName = "LeaveRoomSecretExitDoorPresentation",
    OnUseEvents = { { FunctionName = "AttemptUseDoor" } } }
  local other = { ObjectId = 561966, Name = "SecretExitDoor", Room = { Name = "F_Combat07" },
    ReadyToUse = true, ExitFunctionName = target.ExitFunctionName, OnUseEvents = target.OnUseEvents }
  local room = { Name = "Chaos_01", RoomSetName = "Chaos", Encounter = { Name = "Empty_Chaos", Completed = true } }
  local run, map = { CurrentRoom = room, Hero = hero }, {}
  local loadRoom = { room = room, name = room.Name, run = run, mapState = map }
  local departures, movement, pressed = 0, 0, 0
  local function noop() end
  local g = setmetatable({
    CurrentRun = run, SessionState = { MapLoads = generation }, SessionMapState = map,
    MapState = { RoomRequiredObjects = {}, OfferedExitDoors = { [571041] = target, [561966] = other } },
    GameState = { Resources = {} }, ActiveEnemies = {},
    GetConfigOptionValue = function() return false end, IdExists = function() return true end,
    IsAlive = function() return true end, IsUseable = function() return true end,
    GetUseTargetId = function() return -1 end, GetTopScreen = function() end,
    CheckSpecialDoorRequirement = noop,
    thread = function(fn, ...) return fn(...) end,
    AddTimerBlock = noop, RemoveTimerBlock = noop, SetPlayerInvulnerable = noop, SetPlayerVulnerable = noop,
    PlaySound = noop, RoomData = { BaseRoom = {} },
  }, { __index = _G })
  rom = { game = g }
  g.CheckRoomExitsReady = function(r) return r == room and next(g.MapState.RoomRequiredObjects) == nil end
  g.GetDistance = function(args)
    local p, q = points[args.Id], points[args.DestinationId]
    return math.sqrt((p[1] - q[1])^2 + (p[2] - q[2])^2)
  end
  g.LeaveRoom = function(current, door)
    assert(current == run and door == target and door.InUse and g.CheckRoomExitsReady(room))
    assert(g.GetDistance({ Id = 1000003, DestinationId = target.ObjectId }) <= 180)
    departures = departures + 1
    room.Leaving = true
  end
  assert(load(stockDoor, "installed AttemptUseDoor", "t", g))()
  local game = { session = session, hostSeat = 1, guestInputs = {},
    ActiveRoom = function() return room end, LoadedRoom = function() return loadRoom end,
    NightStatus = function() return { phase = "active", generation = 22, roomId = generation } end,
    InputAllowed = function() return not room.Leaving end, PrimaryAlive = function() return true end,
    BindHero = function(_, seat) return party[seat].ObjectId end,
    BoundGuestUnit = function(_, seat) return party[seat] end,
    ReadActors = function() return { enemies = {} } end,
    location = function(_, id) return table.unpack(points[id]) end }
  for seat = 2, 4 do
    local slot, actor = session.slots[seat], party[seat]
    game.guestInputs[seat] = { seatId = seat, session = session, slot = slot, ready = true, actor = actor,
      id = actor.ObjectId, connectionGeneration = slot.connectionGeneration, hero = hero, run = run,
      room = room, load = generation }
  end
  function game:SubmitInput(_, seat, sample)
    if sample.buttons ~= 0 then pressed = pressed + 1 end
    if seat == 4 and (sample.moveX ~= 0 or sample.moveY ~= 0) then
      local point = points[1000003]
      point[1], point[2] = point[1] + 40 * sample.moveX, point[2] + 40 * sample.moveY
      movement = movement + 1
    end
    return true
  end
  local function publish()
    local parts, rows = {}, {}
    adapter.write({ write = function(_, ...) parts[#parts + 1] = table.concat({...}) end }, game)
    for line in table.concat(parts):gmatch("[^\n]+") do
      local row = {}
      for key, value in line:gmatch("(%w+)=([^%s]+)") do row[key] = value end
      rows[#rows + 1] = row
    end
    return rows
  end
  local function find(rows, key, value)
    for _, row in ipairs(rows) do if row[key] == value then return row end end
  end
  local function submit(id, action)
    return adapter.submit(game, "campaign", { "env", "campaign", id, tostring(generation), action.campaignOffer })
  end
  local older = {}
  if legacy then
    for _, id in ipairs({ "first-walk", "second-walk" }) do
      assert(submit(id, assert(find(publish(), "id", "571041"))))
      local rows
      for _ = 1, 782 do rows = publish() end
      local ack = assert(find(rows, "campaignAck", id))
      assert(ack.reason == "stock_target_unreachable" and ack.pressed == "false" and ack.retryable == "true")
      older[id] = ack
    end
    assert(departures == 0 and pressed == 0 and movement == 0)
    adapter = dofile("tools/stages/campaign-actions.lua")
  end
  local rows = publish()
  local offer, alternative = assert(find(rows, "id", "571041")), assert(find(rows, "id", "561966"))
  assert(offer.purpose == "chaosSecretExit" and offer.doorNavigation == "stock_exit" and offer.useSeat == "4"
    and offer.useActor == "1000003" and offer.stockRange == "180" and offer.stockOffsetY == "0"
    and tonumber(offer.distance) > 180 and offer.destination == "F_Combat12" and alternative.destination == "F_Combat07")
  if legacy then
    local proof = assert(find(rows, "campaignFact", "chaosExitRetry"))
    assert(proof.key == "second-walk" and proof.exitRetryRoot == "first-walk" and proof.id == "571041"
      and proof.value == "stock_unpressed" and offer.exitRetryFor == proof.key and offer.exitRetryRoot == proof.exitRetryRoot)
    assert(not alternative.exitRetryFor)
  else
    assert(not offer.exitRetryFor and not offer.exitRetryRoot)
  end
  assert(submit("native-exit", offer))
  local approaching = assert(find(publish(), "campaignAck", "native-exit"))
  assert(approaching.dispatched == "false" and departures == 0 and movement == 1)
  for _ = 1, 5 do rows = publish() end
  local departure = assert(find(rows, "campaignAck", "native-exit"))
  assert(departure.state == "accepted" and departure.departureObserved == "true" and departures == 1
    and departure.dispatched == "true" and departure.pressed == "false" and not departure.arrivedGeneration)
  assert(not submit("duplicate", offer) and pressed == 0)
  assert(departure.handlerObserved == "AttemptUseDoor" and departure.sourceId == "571041"
    and departure.sourceName == "SecretExitDoor" and tonumber(departure.distance) <= 180)
  room, generation = target.Room, 254
  run.CurrentRoom, g.SessionState.MapLoads = room, generation
  loadRoom = { room = room, name = room.Name, run = run, mapState = map }
  g.MapState.OfferedExitDoors = {}
  rows = publish()
  local arrived = assert(find(rows, "campaignAck", "native-exit"))
  assert(arrived.state == "completed" and arrived.reason == "stock_exit_arrival_observed"
    and arrived.destination == "F_Combat12" and arrived.arrivedGeneration == "254" and arrived.arrivedNight == "22")
  for id, old in pairs(older) do
    local row = assert(find(rows, "campaignAck", id))
    for key, value in pairs(old) do assert(row[key] == value) end
  end
end

fixture(false)
fixture(true)
print("ok G253 D walks into original SecretExitDoor range, original departure and exact adjacent arrival")
