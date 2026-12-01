-- texlua tests/guardian_scylla_settlement.lua "<installed Content/Scripts>" [adapter] [replacement|reconnect|interact_point|no_focus] [trace]
package.path = "./src/?.lua;" .. package.path
import = function(path) return require((path:gsub("%.lua$", ""):gsub("/", "."))) end
-- D029: the Guardian scope ships only in stage packages.
package.preload["hack.guardian_scope"] = function() return dofile("tools/stages/guardian-scope.lua") end
local Session, Actions = import("protocol/session.lua"), import("protocol/actions.lua")
local campaign = dofile(arg[2] or "tools/stages/campaign-actions.lua")
local stock = assert(arg[1], "installed scripts required")
local variant = arg[3]
local authoredPoint = variant == "interact_point" or variant == "no_focus"

local function read(path)
  local f = assert(io.open(path, "rb"))
  local result = f:read("*a"):gsub("\r\n", "\n")
  f:close()
  return result
end

local function copy(value)
  if type(value) ~= "table" then return value end
  local result = {}
  for k, item in pairs(value) do result[k] = copy(item) end
  return result
end

local function noop() end
local g = setmetatable({ Color = {}, EncounterSets = {} }, { __index = _G })
g._G = g
rom = { game = g }
config = { stageName = "Guardian", stageMap = "G_Boss01", stagePlayerSeats = {},
  stageGuardian = { name = "Scylla", encounter = "BossScylla01" } }
local function retail(file)
  return read(stock .. "/" .. file .. ".lua")
end

local function functions(file, names)
  local text = retail(file)
  for _, name in ipairs(names) do
    local source = assert(text:match("(\nfunction " .. name .. "%b().-\nend)\n"), name)
    assert(load(source, file .. "." .. name, "t", g))()
  end
end

local function data(file, key)
  local value = assert(retail(file):match("\n%s*" .. key .. "%s*=%s*(%b{})"), key)
  return assert(load("return " .. value, file .. "." .. key, "t", g))()
end

local hero = { ObjectId = 40000, Health = 30, Traits = {} }
local boss = data("RoomDataG", "G_Boss01")
boss.Name, boss.RoomSetName = "G_Boss01", "G"
local postBoss = data("RoomDataG", "G_PostBoss01")
postBoss.Name, postBoss.RoomSetName = "G_PostBoss01", "G"
local encounter = data("EncounterData_Boss", "BossScylla01")
local baseBoss = data("EncounterData", "BossEncounter")
assert(baseBoss.EncounterType == "Boss")
encounter.Name, encounter.EncounterType, encounter.InProgress = "BossScylla01", baseBoss.EncounterType, true
g.RoomData = { G_Boss01 = boss, G_PostBoss01 = postBoss, BaseRoom = {} }
g.EncounterData = { BossScylla01 = encounter }
g.GetConfigOptionValue = function(args)
  assert(args.Name == "AllowSaveLoad")
  return false
end
g.DebugAssert = function(args) assert(args.Condition, args.Text) end
g.DeepCopyTable, g.ShallowCopyTable = copy, copy
g.IsEmpty = function(value) return not value or next(value) == nil end
g.IsGameStateEligible = function(_, requirements) return requirements == nil end
g.GameState = { UseRecord = {}, ClearedRunsCache = 0 }
functions("RewardLogic", {"ChooseRoomReward", "SpawnRoomReward"})
functions("RunLogic", {"ChooseNextRoomData"})
functions("RoomLogic", {"AssignRoomToExitDoor", "UnlockRoomExits", "HasRoomRequiredObject",
  "CheckRoomExitsReady", "CheckSpecialDoorRequirement", "AttemptUseDoor"})
functions("InteractLogic", {"CreateConsumableItem", "CreateConsumableItemFromData", "RecordUse", "UseConsumableItem"})
functions("PresentationBiomeG", {"UseScyllaPearl"})
functions("EventLogic", {"RunEventsGeneric", "CallFunctionName"})
local onUsed
g.OnUsed = function(args) onUsed = args[1] end
assert(load(assert(retail("InteractLogic"):match("(OnUsed%s*%b{})")), "stock OnUsed", "t", g))()
local consumable = data("ConsumableData", "MixerGBossDrop")
local baseResource = data("ConsumableData", "BaseSuperResource")
assert(consumable.InheritFrom[1] == "BaseSuperResource" and baseResource.CanDuplicate == false)
consumable.Name, consumable.CanDuplicate = "MixerGBossDrop", baseResource.CanDuplicate
g.ConsumableData = { MixerGBossDrop = consumable }
g.GlobalVoiceLines = { AcquireMixerForCirceQuestVoiceLines = {
  GameStateRequirements = { PathTrue = { "GameState", "Flags", "CirceQuest" } },
} }

local origin
g.StartNewRun = function(previous, args)
  assert(not previous and args.RoomName == boss.Name and args.StartingBiome == "G" and args.Encounter == encounter)
  origin = copy(boss)
  origin.Encounter, origin.ActiveEncounters = encounter, { encounter }
  origin.ExitDoorRooms, origin.UseRecord = {}, {}
  for k, v in pairs(args.StartingRoomOverrides) do origin[k] = v end
  local run = { CurrentRoom = origin, Hero = hero, UseRecord = {}, BiomeUseRecord = {}, ForceNextEncounterData = encounter }
  for k, v in pairs(args.RunOverrides) do run[k] = v end
  g.CurrentRun = run
  origin.ChosenRewardType = g.ChooseRoomReward(run, origin, "RunProgress", nil, args)
  return run
end
local startup = read("tools/stages/guardian-start.lua")
  :gsub("__H2T_GUARDIAN__", "Scylla"):gsub("__H2T_ENCOUNTER__", encounter.Name)
assert(load(startup .. "\nreturn startGuardianStage", "guardian start", "t", g))()(boss.Name)
local run = g.CurrentRun
assert(run.EnteredBiomes == 1 and run.BiomeVisitOrder[1] == "G" and not run.ForceNextEncounterData)
assert(origin.H2TGuardianVariant == "Scylla" and origin.ChosenRewardType == "MixerGBossDrop")
local door = data("ObstacleDataG", "OceanusExitDoor")
assert(door.InheritFrom[1] == "ExitDoor")
door.ObjectId, door.Name = 560572, "OceanusExitDoor"
door.OnUseEvents = data("ObstacleData", "ExitDoor").OnUseEvents
local pearlId = 2000001
local occupied, points = { [hero.ObjectId] = true, [door.ObjectId] = true }, { [hero.ObjectId] = 0, [door.ObjectId] = 1800 }
local map = { RoomRequiredObjects = {}, ActiveObstacles = {}, OfferedExitDoors = {}, RewardPointsUsed = {} }
local mapState = { DeferredObstacleInitializationFinished = true }
g.MapState, g.SessionMapState, g.SessionState = map, mapState, { MapLoads = 1 }
g.ActiveEnemies, g.ActiveScreens, g.RewardData, g.NotifyResultsTable = {}, {}, {}, {}
g.CurrentRun.RoomHistory = {}

for _, name in ipairs({"AddToGroup", "RefreshUseButton", "RoomRewardPreSpawnPresentation",
  "RoomRewardSpawnPresentation", "AttachLua", "UpdateCostText", "SetupResourceText",
  "ApplyConsumableItemResourceMultiplier", "CheckShrineBounties", "CheckRandomBounties", "PlaySound",
  "ConsumableUsedPresentation", "RemoveScreenEdgeIndicator", "CheckQuestStatus", "InstantUseMoneyDrops",
  "RecordObjectState", "RequestSave", "CreateDevSaveName", "ValidateCheckpoint", "SetPlayerInvulnerable",
  "SetPlayerVulnerable", "AddTimerBlock", "RemoveTimerBlock", "wait"}) do g[name] = noop end
g.thread = function(fn, ...) return fn(...) end
g.GetRampedConsumableData = copy
g.GetShopCostMultiplier = function() return 1 end
g.GetIds = function() return {} end
g.GetLocation = function(args) return { X = points[args.Id], Y = 0 } end
g.GetAngle = function() return 0 end
g.HasResources = function(cost) return not cost or cost.Money == 0 end
g.GetName = function(args) return args.Id == pearlId and consumable.Name or door.Name end
g.CheckPackagedBountyCompletion = function() return false end
g.CheckDreamBiomeCompletion = function() return false end
g.DoUnlockRoomExits = function(currentRun, room)
  assert(currentRun == run and room == origin and room.ExitsUnlocked and not g.HasRoomRequiredObject())
  door.ReadyToUse = true
end
g.SpawnObstacle = function(args)
  assert(args.Name == "MixerGBossDrop" and args.DestinationId == hero.ObjectId
    and args.Group == "Standing" and args.OffsetX == 0 and args.OffsetY == 0)
  occupied[pearlId], points[pearlId] = true, 800
  return pearlId
end
g.Destroy = function(args) occupied[args.Id] = nil end
g.UseableOff = function(args) assert(args.Id == pearlId) end
g.IdExists = function(args) return occupied[args.Id] == true end
g.IsUseable = function(args)
  local exit = map.OfferedExitDoors[args.Id]
  return occupied[args.Id] == true and (not exit or exit.ReadyToUse == true)
end
local wallet = 0
g.GetResourceAmount = function(key) return key == "MixerGBoss" and wallet or 0 end
g.AddResource = function(key, amount, name, args)
  assert(key == "MixerGBoss" and amount == 1 and name == consumable.Name and args.ApplyMultiplier)
  wallet = wallet + amount
end
g.SelectRoomRewardSpawnPoint = function() return nil end

local load = { name = boss.Name, generation = 1, room = origin, mapState = mapState }
local session = Session.new("serve")
local actors = { hero.ObjectId, 101, 102, 103 }
for seat = 1, 4 do
  local name = "Player" .. seat
  assert(Session.join(session, name, seat))
  config.stagePlayerSeats[name] = seat
end
local game = { session = session, hostSeat = 1 }
function game:ActiveRoom() return run.CurrentRoom end
function game:LoadedRoom(room) return load and load.room == room and load end
function game:NightStatus() return { phase = "active", generation = 1, roomId = g.SessionState.MapLoads } end
function game:PrimaryAlive(room, unit) return unit == hero and hero.Health > 0 and not hero.IsDead end
function game:InputAllowed() return not run.CurrentRoom.Leaving end
function game:ReadActors()
  local heroes = {}
  for seat, id in ipairs(actors) do heroes[seat] = { playerId = seat, id = id, alive = true } end
  return { enemies = {}, heroes = heroes, room = load and { name = load.name, id = load.generation } }
end
function game:BindHero(seat) return actors[seat] end
function game:IsRoomReady(mapName) return load and load.name == mapName and load.room == run.CurrentRoom end
function game:location(id) return points[id], 0 end
g.GetDistance = function(args) return math.abs(points[args.Id] - points[args.DestinationId]) end
g.GetUseTargetId = function()
  return mapState.ActiveUseTarget and mapState.ActiveUseTarget.ObjectId or -1
end
g.IsLocationBlocked = function() return authoredPoint and wallet == 1 end
if authoredPoint then
  g.GetInteractDataValue = function(args)
    return ({ Distance = 200, OffsetX = -20, OffsetY = 0 })[args.Property]
  end
end
local teleports, presses, leaves = {}, {}, 0
g.Teleport = function(args)
  assert(args.Id == hero.ObjectId and args.OnlyIfDestinationExits)
  points[args.Id] = points[args.DestinationId] + args.OffsetX
  teleports[#teleports + 1] = args.DestinationId
end
function game:SubmitInput(generation, seat, sample)
  assert(generation == 1 and seat == 1 and sample.moveX == 0 and sample.moveY == 0)
  if sample.buttons == Actions.bit("Use") then
    local target = assert(mapState.ActiveUseTarget)
    assert(g.IdExists({ Id = target.ObjectId }) and g.IsUseable({ Id = target.ObjectId }))
    assert(g.GetDistance({ Id = hero.ObjectId, DestinationId = target.ObjectId }) <= 180)
    presses[#presses + 1] = target.ObjectId
    onUsed({ TriggeredByTable = target, UserTable = hero })
  else
    assert(sample.buttons == 0)
  end
  return true
end
g.LeaveRoom = function(currentRun, target)
  assert(currentRun == run and currentRun.CurrentRoom == origin and target == door and door.InUse)
  assert(target.Room.Name == boss.LinkedRoom and wallet == 1)
  leaves, origin.Leaving = leaves + 1, true
  run.RoomHistory[#run.RoomHistory + 1] = origin
end

local stageSource = read("tools/stages/stage-report.lua"):gsub("__H2T_STAGE__", "Guardian")
local stage = assert(_G.load(stageSource, "guardian stage report"))()
local trace = arg[4] and assert(io.open(arg[4], "w"))
local function publish(label)
  local pieces, rows = {}, {}
  local output = { write = function(_, ...) pieces[#pieces + 1] = table.concat({...}) end }
  campaign.write(output, game)
  stage.write(output, game)
  local raw = table.concat(pieces)
  if trace and label then trace:write("[" .. label .. "]\n" .. raw) end
  for line in raw:gmatch("[^\n]+") do
    local row = {}
    for k, v in line:gmatch("(%w+)=([^%s]+)") do row[k] = v end
    rows[#rows + 1] = row
  end
  return rows
end

local function find(rows, field, value, kind)
  for _, row in ipairs(rows) do
    if row[field] == value and (not kind or row.kind == kind and row.guardianOffer) then return row end
  end
end

local function submit(request, token)
  return campaign.submit(game, "guardian", {"env", "guardian", request, "1", token})
end

local destination = copy(g.ChooseNextRoomData(run, door.ChooseRoomArgs, {}))
assert(destination.Name == "G_PostBoss01")
g.AssignRoomToExitDoor(door, destination)
local rows = publish()
assert(find(rows, "guardianWorld", "1").scoped == "true" and not find(rows, "key", destination.Name, "exit"))
encounter.InProgress, encounter.Completed = false, true
local pearl = g.SpawnRoomReward(origin, { SpawnRewardOnId = hero.ObjectId })
assert(pearl == map.RoomRequiredObjects[pearlId] and pearl == map.ActiveObstacles[pearlId] and pearl.ResourceCosts.Money == 0)
assert(not g.CheckRoomExitsReady(origin))
local unrequired = copy(pearl)
unrequired.ObjectId = 777
map.ActiveObstacles[777], occupied[777] = unrequired, true
origin.H2TGuardianVariant = nil
assert(not find(publish(), "key", "MixerGBossDrop", "interact"))
origin.H2TGuardianVariant = "Scylla"
rows = publish("pearl-offer")
local offer = assert(find(rows, "key", "MixerGBossDrop", "interact"), "Guardian lost native Scylla pearl offer")
assert(offer.id == tostring(pearlId) and offer.resource == "MixerGBoss" and offer.grantAmount == "1")
assert(not find(rows, "key", destination.Name, "exit") and not find(rows, "id", "777", "interact"))
assert(submit("pearl", offer.guardianOffer))
publish()
assert(teleports[1] == pearlId and #presses == 0 and wallet == 0)
mapState.ActiveUseTarget = pearl
publish()
publish()
rows = publish("pearl-confirmed-door-offer")
local reward = assert(find(rows, "guardianAck", "pearl"))
assert(reward.state == "completed" and reward.reason == "stock_scylla_pearl_observed" and reward.itemRemoved == "true")
assert(reward.resourceBefore == "0" and reward.resourceAfter == "1" and reward.handlerObserved == "UseScyllaPearl")
assert(not g.IdExists({ Id = pearlId }) and not next(map.RoomRequiredObjects) and not map.ActiveObstacles[pearlId])

local badDoor = copy(door)
badDoor.ObjectId, badDoor.Room = 778, postBoss
map.OfferedExitDoors[778], occupied[778] = badDoor, true
local wrongDestination, wrongDoor = copy(postBoss), copy(door)
wrongDestination.Name, wrongDoor.ObjectId = "G_Intro", 779
occupied[779] = true
g.AssignRoomToExitDoor(wrongDoor, wrongDestination)
local exit = assert(find(rows, "key", destination.Name, "exit"))
assert(exit.id == tostring(door.ObjectId) and exit.destinationMode == "assigned")
rows = publish()
assert(not find(rows, "id", "778", "exit") and not find(rows, "id", "779", "exit"))
local originalX = points[hero.ObjectId]
assert(submit("exit", exit.guardianOffer))
publish()
assert(teleports[2] == door.ObjectId and #presses == 1 and leaves == 0)
if authoredPoint then
  assert(find(publish(), "guardianAck", "exit").approachMethod == "stock_guardian_interact_point")
end
if variant == "no_focus" then
  for _ = 1, 55 do rows = publish() end
  local failed = find(rows, "guardianAck", "exit")
  assert(failed.state == "failed" and failed.pressed == "false" and failed.placementReturned == "true")
  assert(points[hero.ObjectId] == originalX and #teleports == 3 and #presses == 1 and leaves == 0)
  assert(not find(rows, "key", destination.Name, "exit"))
  assert(not submit("different-request", exit.guardianOffer))
  points[hero.ObjectId] = points[hero.ObjectId] + 100
  local fresh = assert(find(publish(), "key", destination.Name, "exit"))
  assert(fresh.guardianOffer ~= exit.guardianOffer and #teleports == 3 and leaves == 0)
  print("Guardian probe restored actual position; no Use or new token until the actor moved")
  return
end
mapState.ActiveUseTarget = door
publish()
publish()
local departing = assert(find(publish("door-departing"), "guardianAck", "exit"))
assert(departing.state == "accepted" and departing.departureObserved == "true" and not departing.arrivedGeneration)
assert(departing.sourceId == tostring(door.ObjectId) and departing.handlerObserved == "AttemptUseDoor" and leaves == 1)
run.CurrentRoom, load, g.SessionState.MapLoads = destination, nil, 2
assert(find(publish(), "guardianAck", "exit").state == "accepted")

if variant == "replacement" then run.CurrentRoom = copy(destination) end
if variant == "reconnect" then session.slots[4].connectionGeneration = session.slots[4].connectionGeneration + 1 end
load = { name = destination.Name, generation = 2, room = run.CurrentRoom, mapState = {} }
g.SessionMapState = load.mapState
rows = publish()
local arrival = assert(find(rows, "guardianAck", "exit"))
if variant == "replacement" then
  assert(arrival.state == "failed" and arrival.reason == "stock_exit_transition_unconfirmed")
elseif variant == "reconnect" then
  assert(arrival.state == "failed" and arrival.reason == "stock_exit_transition_scope_changed")
else
  assert(arrival.state == "completed" and arrival.reason == "stock_exit_arrival_observed")
  assert(arrival.destination == "G_PostBoss01" and arrival.arrivedGeneration == "2" and arrival.arrivedInstance == "2")
  assert(arrival.arrivedNight == "1" and arrival.pressed == "true")
end
local world = find(rows, "guardianWorld", "1")
assert(world.map == "G_PostBoss01" and world.generation == "2" and world.scoped == "false")
assert(find(rows, "stage", "Guardian").roomReady == "true")
assert(find(rows, "stage", "Guardian").partyReady == "false", "arrival isn't proof of rebound actors")
game.hostInput, game.guestInputs = { id = actors[1], slot = session.slots[1], phase = "ready" }, {}
for seat = 2, 4 do game.guestInputs[seat] = { id = actors[seat], slot = session.slots[seat], ready = true } end
rows = publish("arrival-with-bindings")
assert(find(rows, "stage", "Guardian").partyReady == "true")
for seat, id in ipairs(actors) do
  local row = assert(find(rows, "stageSeat", tostring(seat)))
  assert(row.connected == "true" and row.inputBound == "true" and row.eligible == "true" and row.actor == tostring(id))
end
run.RoomHistory = {}
assert(find(publish(), "stage", "Guardian").roomReady == "false")
assert(not find(rows, "key", destination.Name, "exit") and not submit("new-exit", exit.guardianOffer))
assert(#presses == 2 and #teleports == 2 and leaves == 1)
if trace then trace:close() end
print("Guardian Scylla stock pearl and linked door; fixture arrival=" .. (variant or "same-room-table") .. " " .. arrival.state)
