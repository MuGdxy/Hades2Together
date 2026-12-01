-- Exercise the public Campaign token and receipt API with native room doubles.
package.path = "./src/?.lua;" .. package.path
import = function(path) return require((path:gsub("%.lua$", ""):gsub("/", "."))) end
-- D029: the Guardian scope ships only in stage packages.
package.preload["hack.guardian_scope"] = function() return dofile("tools/stages/guardian-scope.lua") end

local Campaign = dofile("tools/stages/campaign-actions.lua")
local Session = import("protocol/session.lua")
local retailPath = arg and arg[1]
local function retail(name)
  local file = assert(io.open(retailPath .. "/" .. name .. ".lua", "r"))
  local text = file:read("*a")
  file:close()
  return text
end
local nativeKill = retailPath and assert(retail("CombatLogic"):match("(function Kill%( victim, triggerArgs %).-[\r\n]end)"))
local session = Session.new("serve")
config = { stageName = "Campaign", stageMap = "F_Opening01", stagePlayerSeats = {} }
for seat = 1, 4 do
  local name = "Player" .. seat
  assert(Session.join(session, name, seat))
  config.stagePlayerSeats[name] = seat
end

local function fixture(biome, withEnemy, actingSeat, sham)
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
    CoocoonIds = { 11, 13 }, ObjectStates = {}, Kills = {} }
  local map = { ActiveObstacles = { [11] = cocoon, [12] = decoy, [13] = foreign },
    RoomRequiredObjects = { [15] = pylon }, AggroedUnits = {}, RewardPointsUsed = {} }
  local sessionMap, generation, waiting, distance = {}, 62, true, 250
  local roomLoad = { name = room.Name, room = room, generation = generation, mapState = sessionMap }
  local enemy = { ObjectId = 21, Name = "Swarmer", Encounter = encounter }
  local enemies = withEnemy and { { id = 21 } } or {}
  local samples, workers, kills, spawns = {}, {}, {}, {}
  local neutralAllowed = true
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
    HasLineOfSight = function() return true end,
    HasWaitUntil = function(event) return event == "ArachneRewardFound" and waiting end,
    thread = function(worker) workers[#workers + 1] = coroutine.create(worker) end,
  }
  local reward = { ObjectId = 31, Name = "MetaCurrencyDrop", IgnorePurchase = true, OnUsedFunctionName = "UseConsumableItem" }
  local env = { CurrentRun = g.CurrentRun, SessionMapState = sessionMap, MapState = map, ActiveEnemies = g.ActiveEnemies,
    EncounterData = {}, EnemyData = { Swarmer = { Name = "Swarmer" } }, RequiredKillEnemies = {}, ipairs = ipairs, pairs = pairs,
    ClearEffect = function() end, EffectPostClearAll = function() end, KillEnemy = function() end,
    CheckOnKillWeaponUpgrades = function() end, CheckMoneyDrop = function() end, KillPresentation = function() end,
    RecordObjectState = function(source, id, key, value)
      assert(source == room and id == 11 and key == "Destroyed")
      source.ObjectStates[id] = { [key] = value }
    end,
    CallFunctionName = function(name, source)
      assert(name == "SpawnRoomReward" and source == cocoon)
      map.ActiveObstacles[31], map.RoomRequiredObjects[31], map.RewardPointsUsed[11] = reward, reward, 31
      waiting, encounter.Completed = false, true
    end,
    DeepCopyTable = function(data) return { Name = data.Name } end,
    SpawnUnit = function(args)
      assert(args.Name == "Swarmer" and args.DestinationId == 11)
      spawns[#spawns + 1] = args
      return 22
    end,
    SetupUnit = function(unit, run) assert(unit.ObjectId == 22 and run == g.CurrentRun) end,
    thread = function(callback, ...) callback(...) end,
    wait = function() coroutine.yield() end,
    Destroy = function(args) assert(args.Id == 11) end,
  }
  if withEnemy then
    cocoon.SpawnUnitOnDeath = "Swarmer"
  else
    cocoon.OnDeathFunctionName = "SpawnRoomReward"
  end
  if nativeKill then assert(load(nativeKill, "@installed CombatLogic.Kill", "t", env))() end
  g.Kill = function(object, args)
    assert(object == cocoon and args.AttackerTable == actor and args.AttackerId == actorId)
    assert(args.SourceWeapon == nil and args.Killed == nil)
    assert(#samples == 1 and samples[1].buttons == 0)
    kills[#kills + 1] = object
    if sham then return end
    if env.Kill then
      env.Kill(object, args)
    else
      object.IsDead, room.ObjectStates[11], map.ActiveObstacles[11] = true, { Destroyed = true }, nil
      if withEnemy then env.SpawnUnit({ Name = "Swarmer", DestinationId = 11 }) else env.CallFunctionName("SpawnRoomReward", object) end
      coroutine.yield()
    end
  end
  rom = { game = g }
  local game = {
    session = session, hostSeat = 1, ActiveRoom = function() return room end, LoadedRoom = function() return roomLoad end,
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
      assert(sample.buttons == 0 and sample.moveX == 0 and sample.moveY == 0)
      samples[#samples + 1] = sample
      return neutralAllowed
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
    assert(target.mode == "directCocoon" and submit("break", target.campaignOffer))
    assert(find(publish(), "campaignAck", "break").state == "accepted")
    assert(#workers == 1 and #samples == 0 and #kills == 0)
    return target
  end
  local function ack()
    return assert(find(publish(), "campaignAck", "break"))
  end
  return { g = g, hero = hero, cocoon = cocoon, decoy = decoy, room = room, map = map, encounter = encounter,
    find = find, publish = publish, submit = submit, start = start, ack = ack, samples = samples,
    kills = kills, spawns = spawns, neutralRefused = function() neutralAllowed = false end,
    game = game,
    runWorker = function() assert(coroutine.resume(assert(workers[1]))) end }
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
  target = f.start()
  f.runWorker()
  local active = f.ack()
  assert(active.state == "accepted" and active.workerInFlight == "1" and active.workerReturned == "0")
  assert(active.neutralized == "true" and active.pressed == "false")
  f.runWorker()
  local result = f.ack()
  assert(result.state == "completed" and result.reason == "stock_cocoon_direct_broken")
  assert(result.pressed == "false" and result.sourceId == "11" and result.sourceName == target.key)
  assert(result.actorId == "1" and not result.sourceWeapon and result.dispatched == "true")
  assert(result.workerSettled == "true" and result.workerStarted == "1" and result.workerReturned == "1")
  assert(result.workerPending == "0" and result.workerInFlight == "0")
  assert(f.submit("break", target.campaignOffer) == "break")
  assert(#f.samples == 1 and #f.kills == 1 and f.cocoon.HealthTicks == 2 and not f.decoy.IsDead)
  local current = f.publish()
  assert(not f.find(current, "purpose", "arachneCocoon"))
  assert(f.find(current, "campaignFact", "cocoon").value == "destroyed")
  local decoy = { ObjectId = 32, Name = "MetaCurrencyDrop", IgnorePurchase = true, OnUsedFunctionName = "UseConsumableItem" }
  f.map.ActiveObstacles[32], f.map.RoomRequiredObjects[32] = decoy, decoy
  f.map.RewardPointsUsed[12] = 32
  local observedReward = f.find(f.publish(), "campaignFact", "arachneReward")
  if case[2] then
    assert(#f.spawns == 1 and not observedReward and not f.encounter.Completed)
  else
    assert(observedReward and observedReward.key == "31" and observedReward.cocoon == "11" and f.encounter.Completed)
  end
end

local noop = fixture("F", false, 1, true)
noop.start()
noop.runWorker()
assert(noop.ack().reason == "stock_direct_cocoon_break_unconfirmed")
local refused = fixture("F", false)
refused.start()
refused.neutralRefused()
refused.runWorker()
assert(refused.ack().reason == "stock_direct_cocoon_neutral_refused" and #refused.kills == 0)
local departed = fixture("F", false)
departed.start()
departed.g.SessionState.MapLoads = 63
departed.runWorker()
assert(departed.ack().reason == "stock_direct_cocoon_scope_changed" and #departed.kills == 0)
local replaced = fixture("F", false)
replaced.start()
replaced.map.ActiveObstacles[11] = { ObjectId = 11, Name = replaced.cocoon.Name }
replaced.runWorker()
assert(replaced.ack().reason == "stock_direct_cocoon_target_unavailable" and #replaced.kills == 0)

local guest = fixture("F", false, 3)
local guestOffer = assert(guest.find(guest.publish(), "purpose", "arachneCocoon"))
assert(guestOffer.actorSeat == "3" and guestOffer.actorId == "201")
assert(guestOffer.survivorSeat == "3" and guestOffer.survivorActor == "201")
guestOffer = guest.start()
guest.runWorker()
guest.runWorker()
local guestResult = guest.ack()
assert(guestResult.reason == "stock_cocoon_direct_broken" and guestResult.actorSeat == "3" and guestResult.actorId == "201")
local samples = #guest.samples
assert(guest.submit("break", guestOffer.campaignOffer) == "break")
guest.publish()
assert(#guest.samples == samples)

local reloaded = fixture("F", false)
local oldToken = assert(reloaded.find(reloaded.publish(), "purpose", "arachneCocoon")).campaignOffer
local retained = reloaded.game.campaignActions
local oldAction = retained.byToken[oldToken]
oldAction.fields.mode, oldAction.spent, oldAction.spentRequest = "strike", true, "previous-strike"
local oldReceipt = { request = "previous-strike", token = oldToken, generation = "62", kind = "objective",
  key = oldAction.key, state = "failed", reason = "stock_cocoon_break_unconfirmed", pressed = true }
retained.requests[oldReceipt.request], retained.acks[1] = oldReceipt, oldReceipt
local fresh = reloaded.start()
assert(fresh.campaignOffer ~= oldToken and fresh.id == tostring(oldAction.id))
assert(not reloaded.submit("previous-strike", oldToken))
reloaded.runWorker()
reloaded.runWorker()
assert(reloaded.ack().reason == "stock_cocoon_direct_broken")
local prior = assert(reloaded.find(reloaded.publish(), "campaignAck", "previous-strike"))
assert(prior.state == "failed" and prior.reason == oldReceipt.reason and prior.pressed == "true")

if retailPath then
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

print("ok native Campaign direct cocoon tokens, single stock Kill and exact obstacle receipts")
