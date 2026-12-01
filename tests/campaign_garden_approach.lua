-- Isolated Campaign double for the two adjacent ripe plots seen in G93.
package.path = "./src/?.lua;" .. package.path
import = function(path) return require((path:gsub("%.lua$", ""):gsub("/", "."))) end
-- D029: the Guardian scope ships only in stage packages.
package.preload["hack.guardian_scope"] = function() return dofile("tools/stages/guardian-scope.lua") end

local Session = import("protocol/session.lua")
local session = Session.new("serve")
config = { stageName = "Campaign", stageMap = "F_Opening01", stagePlayerSeats = {} }
for seat = 1, 4 do
  local name = "Player" .. string.char(64 + seat)
  assert(Session.join(session, name, seat))
  config.stagePlayerSeats[name] = seat
end

local crop, seed = "PlantFNightshade", "PlantFNightshadeSeed"
local function plot(id)
  return { ObjectId = id, Name = "HubGardenPlot", SeedName = seed, ReadyForHarvest = true,
    TimesUsed = 1, OutcomeKey = 1, InteractDistance = 200, OnUsedFunctionName = "UseGardenPlot" }
end
local target, neighbor = plot(558335), plot(558337)
local plots = {[target.ObjectId] = target, [neighbor.ObjectId] = neighbor}
local room = { Name = "Hub_Main", ActiveEncounters = {} }
local map = { ActiveUseTarget = neighbor, DeferredObstacleInitializationFinished = true }
local load = { room = room, name = room.Name, generation = 93, mapState = map }
local hero = { ObjectId = 40000, Health = 30, IsDead = true }
local xy = { [hero.ObjectId] = {8110.08, 10142.23}, [target.ObjectId] = {8271, 10176}, [neighbor.ObjectId] = {8047, 10283} }
local balance, pressed, inputAllowed = 0, 0, true
local g = {
  CurrentHubRoom = room, CurrentRun = { Hero = hero, CurrentRoom = room }, SessionMapState = map,
  SessionState = { MapLoads = 93 }, MapState = { ActiveObstacles = plots },
  GameState = { GardenPlots = plots, Resources = {}, UseRecord = {}, WorldUpgrades = {}, TextLinesRecord = {} },
  GardenData = { Seeds = { [seed] = { RandomOutcomes = { { AddResources = { [crop] = 1 } } } } } },
  ActiveEnemies = {},
  _worldTime = 1,
  GetConfigOptionValue = function() return false end,
  IdExists = function(args) return xy[args.Id] ~= nil end,
  IsUseable = function() return true end,
  IsLocationBlocked = function() return false end,
  GetResourceAmount = function(name) return name == crop and balance or 0 end,
  GetDistance = function(args)
    local origin, goal = xy[args.Id], xy[args.DestinationId]
    return math.sqrt((origin[1] - goal[1])^2 + (origin[2] - goal[2])^2)
  end,
  UseGardenPlot = function(source)
    assert(source == target)
    pressed, inputAllowed = pressed + 1, false
  end,
}
rom = { game = g }
local game = {
  session = session, hostSeat = 1,
  ActiveRoom = function() return room end, LoadedRoom = function() return load end,
  NightStatus = function() return { phase = "retired", generation = 13, roomId = 93 } end,
  InputAllowed = function() return inputAllowed end,
  PrimaryAlive = function() return true end,
  ReadActors = function() return { enemies = {} } end,
  location = function(_, id) if xy[id] then return table.unpack(xy[id]) end end,
}

function game:SubmitInput(_, seat, sample)
  assert(seat == 1)
  if sample.buttons == 16 then
    assert(map.ActiveUseTarget == target and inputAllowed)
    g.UseGardenPlot(map.ActiveUseTarget)
  else
    assert(sample.buttons == 0)
    local position = xy[hero.ObjectId]
    position[1], position[2] = position[1] + sample.moveX * 8, position[2] + sample.moveY * 8
    local first = g.GetDistance({Id = hero.ObjectId, DestinationId = target.ObjectId})
    local other = g.GetDistance({Id = hero.ObjectId, DestinationId = neighbor.ObjectId})
    map.ActiveUseTarget = first < other and target or neighbor
  end
  return true
end

local Campaign
local function read()
  local output = {}
  Campaign.write({ write = function(_, ...) output[#output + 1] = table.concat({...}) end }, game)
  local rows = {}
  for line in table.concat(output):gmatch("[^\n]+") do
    local row = {}
    for key, value in line:gmatch("(%w+)=([^%s]+)") do row[key] = value end
    rows[#rows + 1] = row
  end
  return rows
end

local function find(rows, key, value)
  for _, row in ipairs(rows) do
    if row[key] == value then return row end
  end
end

local function submit(request, offer)
  return Campaign.submit(game, "campaign", { "env", "campaign", request, "93", offer.campaignOffer })
end

local legacy = arg and arg[1]
local old, oldAck
if legacy then
  Campaign = dofile(legacy)
  old = assert(find(read(), "id", "558335"))
  assert(old.ready == "true" and old.optional == nil and old.gardenNavigationRevision == nil)
  assert(submit("retained-old-g93", old))
  g._worldTime = 21
  local failed = read()
  oldAck = assert(find(failed, "campaignAck", "retained-old-g93"))
  assert(oldAck.reason == "stock_target_unreachable" and oldAck.pressed == "false")
  assert(not find(read(), "id", "558335") and pressed == 0)
end

Campaign = dofile("tools/stages/campaign-actions.lua")
local rows = read()
assert(find(rows, "campaignWorld", "1").gardenNavigationRevision == "2")
local offer = assert(find(rows, "id", "558335"))
local neighboring = assert(find(rows, "id", "558337"))
assert(offer.gardenNavigationRevision == "2" and offer.resource == crop and offer.plotSerial == "1")
assert(offer.optional == "true" and offer.grantAmount == "1" and offer.seed == seed and not offer.cost)
assert(neighboring.focused == "true" and offer.focused == "false")
if old then
  assert(offer.campaignOffer ~= old.campaignOffer and not submit("retained-old-g93", old))
  local retained = assert(find(read(), "campaignAck", "retained-old-g93"))
  for key, value in pairs(oldAck) do assert(retained[key] == value) end
  for key, value in pairs(retained) do assert(oldAck[key] == value) end
end

assert(submit("exact-crop", offer))
rows = read()
local moving = assert(find(rows, "campaignAck", "exact-crop"))
assert(moving.competingPlot == "558337" and tonumber(moving.gardenGoalX) > xy[target.ObjectId][1])
assert(pressed == 0)
for _ = 1, 60 do
  rows = read()
  if pressed == 1 then break end
end
assert(pressed == 1 and map.ActiveUseTarget == target)
assert(find(rows, "campaignAck", "exact-crop").state == "accepted")
balance = 1
assert(find(read(), "campaignAck", "exact-crop").state == "accepted")
target.SeedName, target.ReadyForHarvest, inputAllowed = nil, false, true
local ack = assert(find(read(), "campaignAck", "exact-crop"))
assert(ack.reason == "stock_garden_harvest_observed" and ack.pressed == "true" and ack.plotCleared == "true")
assert(ack.sourceId == "558335" and ack.handlerObserved == "UseGardenPlot" and ack.plotSerial == "1")
assert(ack.resourceBefore == "0" and ack.resourceAfter == "1" and neighbor.SeedName == seed)
local empty = assert(find(read(), "id", "558335"))
assert(empty.purpose == nil and empty.optional == nil and empty.gardenNavigationRevision == nil)

local stillMature = assert(find(read(), "id", "558337"))
assert(submit("neighbor-no-use", stillMature))
g._worldTime = g._worldTime + 31
local unpressed = assert(find(read(), "campaignAck", "neighbor-no-use"))
assert(unpressed.reason == "stock_target_unreachable" and unpressed.quotedId == "558337")
assert(unpressed.pressed == "false" and unpressed.dispatched == "false" and unpressed.neutralized == "true")
assert(unpressed.plotSerial == "1" and unpressed.seed == seed and unpressed.resource == crop)
rows = read()
assert(find(rows, "id", "558335") and not find(rows, "id", "558337") and pressed == 1 and balance == 1)
neighbor.SeedName, neighbor.ReadyForHarvest = nil, false
assert(find(read(), "id", "558337").purpose == nil)
print("ok scoped mature garden navigation, exact native focus, immutable legacy failure and stock harvest")
