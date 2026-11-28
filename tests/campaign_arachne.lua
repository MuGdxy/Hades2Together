-- Exercise the public Campaign token and receipt API with native room doubles.
package.path = "./src/?.lua;" .. package.path
import = function(path) return require((path:gsub("%.lua$", ""):gsub("/", "."))) end

local Campaign = dofile("tools/stages/campaign-actions.lua")
local Session = import("protocol/session.lua")
local session = Session.new("serve")
config = { stageName = "Campaign", stageMap = "F_Opening01", stagePlayerSeats = {} }
for seat = 1, 4 do
  local name = "Player" .. seat
  assert(Session.join(session, name, seat))
  config.stagePlayerSeats[name] = seat
end

local function fixture(biome, withEnemy, actingSeat)
  actingSeat = actingSeat or 1
  local actorId = actingSeat * 100 - 99
  local suffix = biome == "G" and "_G" or ""
  local hero = { ObjectId = 1, Health = actingSeat == 1 and 30 or 0 }
  local actor = actingSeat == 1 and hero or { ObjectId = actorId, Health = 20 }
  local cocoon = { ObjectId = 11, Name = "ArachneCocoonMedium" .. suffix,
    Health = 0, HealthTicks = 2, OnHitFunctionName = "CocoonHitPresentation" }
  local decoy = { ObjectId = 12, Name = cocoon.Name, HealthTicks = 2, OnHitFunctionName = cocoon.OnHitFunctionName }
  local foreign = { ObjectId = 13, Name = "TrainingDummy", HealthTicks = 2 }
  local pylon = { ObjectId = 15, Name = "SoulPylon" }
  local encounter = { Name = "ArachneCombat" .. biome, EncounterType = "ArachneCombat", InProgress = true }
  local room = { Name = biome .. "_Combat20", Encounter = encounter, ActiveEncounters = { encounter },
    CoocoonIds = { 11, 13 }, ObjectStates = {} }
  local map = { ActiveObstacles = { [11] = cocoon, [12] = decoy, [13] = foreign },
    RoomRequiredObjects = { [15] = pylon } }
  local sessionMap, generation, waiting, distance = {}, 62, true, 250
  local load = { name = room.Name, room = room, generation = generation, mapState = sessionMap }
  local enemy = { ObjectId = 21, Name = "Swarmer", Encounter = encounter }
  local enemies = withEnemy and { { id = 21 } } or {}
  local aim, samples = nil, {}
  local g = {
    CurrentRun = { Hero = hero, CurrentRoom = room }, SessionState = { MapLoads = generation },
    SessionMapState = sessionMap, MapState = map, ActiveEnemies = withEnemy and { [21] = enemy } or {},
    GameState = {}, RoomData = { [room.Name] = { LegalEncountersDictionary = { [encounter.Name] = true } } },
    GetConfigOptionValue = function() return false end,
    GetIds = function() return {} end,
    IdExists = function(args) return args.Id == 1 or args.Id == actorId or args.Id == 15 or map.ActiveObstacles[args.Id] ~= nil end,
    IsAlive = function() return true end,
    IsUseable = function(args) return args.Id == 31 or args.Id == 32 end,
    GetLifeDataValue = function() return false end,
    GetDistance = function(args)
      assert(args.Id == actorId and (args.DestinationId == 11 or args.DestinationId == 31 or args.DestinationId == 32))
      return distance
    end,
    GetAngleBetween = function(args) assert(args.Id == actorId and args.DestinationId == 11); return 45 end,
    SetGoalAngle = function(args) assert(args.Id == actorId and args.CompleteAngle and args.Angle == 45); aim = 45 end,
    HasLineOfSight = function() return true end,
    HasWaitUntil = function(event) return event == "ArachneRewardFound" and waiting end,
    WeaponSetLookups = { HeroPrimaryWeaponsLinked = { WeaponStaffSwing = true } },
    HealthTickDecrementPresentation = function() end,
    Kill = function() end, -- tests control each stock effect independently of the observer
  }
  rom = { game = g }
  local game = {
    session = session, hostSeat = 1, ActiveRoom = function() return room end, LoadedRoom = function() return load end,
    NightStatus = function() return { roomId = 4, generation = 9, phase = "active" } end,
    BindHero = function(_, seat) return seat == 1 and 1 end,
    InputAllowed = function() return true end, PrimaryAlive = function() return actingSeat == 1 end,
    CampaignPrimaryDown = function() return actingSeat ~= 1 end,
    ReadActors = function() return { enemies = enemies } end,
    CampaignKillTargets = function()
      return withEnemy and {{ encounter = encounter, unit = enemy, id = 21, mode = "kill" }} or {},
        nil, {}, #enemies
    end,
    location = function(_, id) return id == actorId and 0 or 250, 0 end,
    SubmitInput = function(_, tick, seat, sample)
      assert(tick == g.SessionState.MapLoads and seat == actingSeat)
      if sample.buttons == 1 then assert(aim == 45 and sample.moveX == 0 and sample.moveY == 0); aim = nil end
      samples[#samples + 1] = sample
      return true
    end,
  }
  if actingSeat ~= 1 then
    local slot = session.slots[actingSeat]
    game.primaryDown = { session = session, run = g.CurrentRun, hero = hero,
      room = room, generation = generation, mapState = sessionMap }
    game.guestInputs = { [actingSeat] = { session = session, slot = slot, ready = true,
      connectionGeneration = slot.connectionGeneration } }
    game.BoundGuestUnit = function(_, seat) return seat == actingSeat and actor or nil end
  end

  local function publish()
    local parts, rows = {}, {}
    Campaign.write({ write = function(_, ...) parts[#parts + 1] = table.concat({ ... }) end }, game)
    for line in table.concat(parts):gmatch("[^\n]+") do
      local row = {}
      for k, value in line:gmatch("(%w+)=([^%s]+)") do row[k] = value end
      rows[#rows + 1] = row
    end
    return rows
  end
  local function find(rows, field, value)
    for _, row in ipairs(rows) do if row[field] == value then return row end end
  end
  local function submit(request, token, mapGeneration)
    return Campaign.submit(game, "campaign", { "env", "campaign", request, tostring(mapGeneration or generation), token })
  end
  local function start()
    local target = assert(find(publish(), "purpose", "arachneCocoon"))
    assert(submit("strike", target.campaignOffer))
    publish()
    assert(samples[#samples].moveX > 0 and samples[#samples].buttons == 0)
    distance = 100
    for _ = 1, 12 do
      publish()
      if samples[#samples].buttons == 1 then return end
    end
    error("no Attack1 sample in one pulse interval")
  end
  local function ack()
    return assert(find(publish(), "campaignAck", "strike"))
  end
  return { g = g, hero = hero, cocoon = cocoon, decoy = decoy, room = room, map = map, encounter = encounter,
    find = find, publish = publish, submit = submit, start = start, ack = ack, samples = samples,
    actor = actor, endWait = function() waiting = false end }
end

for _, case in ipairs({ { "F", false }, { "G", true } }) do
  local f = fixture(case[1], case[2])
  local offers = f.publish()
  local target = assert(f.find(offers, "purpose", "arachneCocoon"))
  assert(target.id == "11" and target.required == "true" and target.distance == "250")
  for _, row in ipairs(offers) do
    if row.campaignOffer then assert(row.id ~= "12" and row.id ~= "13") end
  end
  assert((f.find(offers, "kind", "clear") ~= nil) == case[2])
  assert(f.find(offers, "key", "SoulPylon").mode == "strike")
  assert(not f.submit("stale-world", target.campaignOffer, 61) and #f.samples == 0)
  f.room.ActiveEncounters[1] = { Name = f.encounter.Name, InProgress = true }
  assert(not f.submit("stale-encounter", target.campaignOffer) and #f.samples == 0)
  f.room.ActiveEncounters[1] = f.encounter
  target = assert(f.find(f.publish(), "purpose", "arachneCocoon"))
  f.map.ActiveObstacles[11] = nil
  assert(not f.submit("stale-target", target.campaignOffer) and #f.samples == 0)
  f.map.ActiveObstacles[11] = f.cocoon
  f.start()

  local trigger = { AttackerTable = f.hero, AttackerId = 1, SourceWeapon = "WeaponStaffSwing", Killed = true }
  f.g.Kill(f.decoy, trigger)
  f.g.Kill(f.cocoon, trigger) -- unchanged stock health ticks
  assert(f.ack().state == "accepted")
  f.cocoon.HealthTicks = 0
  f.g.Kill(f.cocoon, trigger)
  f.cocoon.IsDead, f.room.ObjectStates[11] = true, { Destroyed = true }
  assert(f.ack().state == "accepted") -- registered body has not been removed yet
  f.map.ActiveObstacles[11] = nil
  f.endWait()
  f.encounter.Completed = true
  local result = f.ack()
  assert(result.state == "completed" and result.reason == "stock_cocoon_broken")
  assert(result.pressed == "true" and result.targetId == "11" and result.targetName == target.key)
  assert(result.actorId == "1" and result.sourceWeapon == "WeaponStaffSwing" and result.ticksAfter == "0")
  assert(f.samples[#f.samples].buttons == 0)
  local current = f.publish()
  assert(not f.find(current, "purpose", "arachneCocoon"))
  assert(f.find(current, "campaignFact", "cocoon").value == "destroyed")
  local reward = { ObjectId = 31, Name = "MetaCurrencyDrop", IgnorePurchase = true,
    OnUsedFunctionName = "UseConsumableItem" }
  local decoy = { ObjectId = 32, Name = reward.Name, IgnorePurchase = true,
    OnUsedFunctionName = reward.OnUsedFunctionName }
  f.map.ActiveObstacles[31], f.map.RoomRequiredObjects[31] = reward, reward
  f.map.ActiveObstacles[32], f.map.RoomRequiredObjects[32] = decoy, decoy
  f.map.RewardPointsUsed = { [11] = 31, [12] = 32 }
  local observedReward = assert(f.find(f.publish(), "campaignFact", "arachneReward"))
  assert(observedReward.key == "31" and observedReward.name == reward.Name and observedReward.cocoon == "11")
end

local wrong = fixture("F", false)
wrong.start()
wrong.cocoon.HealthTicks = 0
wrong.g.Kill(wrong.cocoon, { AttackerTable = { ObjectId = 1 }, AttackerId = 1,
  SourceWeapon = "WeaponStaffSwing", Killed = true })
wrong.cocoon.IsDead, wrong.room.ObjectStates[11], wrong.map.ActiveObstacles[11] = true, { Destroyed = true }, nil
assert(wrong.ack().reason == "stock_cocoon_other_attacker")
local late = fixture("F", false)
late.start()
late.cocoon.HealthTicks = 0
assert(late.ack().state == "accepted") -- the hit spent its final tick while death was still in progress
late.cocoon.IsDead, late.room.ObjectStates[11], late.map.ActiveObstacles[11] = true, { Destroyed = true }, nil
assert(late.ack().reason == "stock_cocoon_break_observed")
local departed = fixture("F", false)
departed.start()
departed.g.SessionState.MapLoads = 63
assert(departed.ack().reason == "stock_cocoon_scope_changed")

local guest = fixture("F", false, 3)
local guestOffer = assert(guest.find(guest.publish(), "purpose", "arachneCocoon"))
assert(guestOffer.actorSeat == "3" and guestOffer.actorId == "201")
assert(guestOffer.survivorSeat == "3" and guestOffer.survivorActor == "201")
guest.start()
guest.cocoon.HealthTicks = 0
guest.g.HealthTickDecrementPresentation(guest.cocoon, { AttackerTable = guest.actor, AttackerId = 201,
  SourceWeapon = "WeaponStaffSwing" })
guest.cocoon.IsDead, guest.room.ObjectStates[11], guest.map.ActiveObstacles[11] = true, { Destroyed = true }, nil
local guestResult = guest.ack()
assert(guestResult.reason == "stock_cocoon_broken" and guestResult.actorSeat == "3" and guestResult.actorId == "201")
local samples = #guest.samples
assert(guest.submit("strike", guestOffer.campaignOffer) == "strike")
guest.publish()
assert(#guest.samples == samples)

if arg and arg[1] then
  local function retail(name)
    local file = assert(io.open(arg[1] .. "/" .. name .. ".lua", "r"))
    local text = file:read("*a")
    file:close()
    return text
  end
  local function ordered(source, ...)
    local offset = 1
    for _, anchor in ipairs({ ... }) do
      offset = assert(source:find(anchor, offset, true), "missing installed stock anchor " .. anchor) + #anchor
    end
  end
  local room = retail("RoomLogic")
  ordered(room, "RunEventsGeneric( encounterData.StartRoomUnthreadedEvents, currentRoom.Encounter )")
  ordered(room, "function StartEncounter(", "encounter.InProgress = true", "RunEvents( encounter, encounterData )",
    "encounter.Completed = true", "CheckRoomExitsReady( currentRoom )", "UnlockRoomExits( currentRun, currentRoom )")
  local run = retail("RunLogic")
  ordered(run, "function SetupObstacle(", "AttachLua({ Id = obstacle.ObjectId, Table = obstacle",
    "MapState.ActiveObstacles[obstacle.ObjectId] = obstacle", "obstacle.Health = obstacle.MaxHealth")
  local data = retail("RunData")
  ordered(data, "ProcessDataInheritance( roomData, RoomData )",
    "roomData.LegalEncountersDictionary[encounterName] = true")
  local encounter = retail("EncounterLogic")
  ordered(encounter, "function SetupArachneCombatEncounter(", "SpawnArachneCocoons( eventSource, args )",
    'NofifyWaitersName = "ArachneRewardFound"', "function SpawnArachneCocoons(",
    "SetupObstacle( cocoon )", "AddAutoLockTarget({ Id = cocoonId })",
    "CurrentRun.CurrentRoom.CoocoonIds = cocoonIds", 'waitUntil("ArachneRewardFound")')
  local dataArachne = retail("EncounterData_Arachne")
  ordered(dataArachne, 'EncounterType = "ArachneCombat"', "UnthreadedEvents = EncounterSets.EncounterEventsArachneCombat",
    'FunctionName = "SetupArachneCombatEncounter"', "ArachneCombatF =", "ArachneCombatG =",
    'FunctionName = "SetupArachneCombatEncounter"', '"ArachneCocoonLarge_G"')
  local sets = retail("EncounterSets")
  ordered(sets, "FEncountersDefault =", '"ArachneCombatF"', "GEncountersDefault =", '"ArachneCombatG"',
    "EncounterEventsArachneCombat =", '"BeginArachneEncounter"', '"WaitForArachneRewardFound"')
  for _, biome in ipairs({ "F", "G" }) do
    ordered(retail("RoomData" .. biome), "LegalEncounters = EncounterSets." .. biome .. "EncountersDefault",
      "Base" .. biome .. "_Combat =", biome .. "_Combat20 =", '"Base' .. biome .. '_Combat"')
  end
  ordered(retail("ObstacleData"), "ArachneCocoon =", 'OnHitFunctionName = "CocoonHitPresentation"',
    "CannotDieFromDamage = true", "MaxHealth = 0", "HealthTicks = 1", "SpawnUnitFromBiomeEnemySet")
  local combat = retail("CombatLogic")
  ordered(combat, "function ProcessHealthBuffer(", "enemy.HealthTicks = enemy.HealthTicks - tickLoss",
    "enemy.CannotDieFromDamage = false", "HealthTickDecrementPresentation( enemy, damageEventArgs )")
  ordered(combat, "function Kill(", 'RecordObjectState( CurrentRun.CurrentRoom, obstacle.ObjectId, "Destroyed", true )',
    "MapState.ActiveObstacles[victim.ObjectId] = nil")
  ordered(retail("CombatPresentation"), "function CocoonHitPresentation(", "function HealthTickDecrementPresentation(")
  ordered(retail("RewardLogic"), "function SpawnRoomReward(", "notifyExistingWaiters(args.NofifyWaitersName)",
    "MapState.RoomRequiredObjects[consumableId] = reward", "MapState.RewardPointsUsed[lootPointId] = reward.ObjectId")
  print("ok installed Arachne room registration, hit ticks, destruction and reward anchors")
end

print("ok native Campaign cocoon tokens, Attack1 aim and exact obstacle receipts")
