-- Isolated authority and retail-port doubles. Run with texlua from the repo root.
package.path = "./src/?.lua;" .. package.path
import = function(path) return require((path:gsub("%.lua$", ""):gsub("/", "."))) end
-- D029: the Guardian scope ships only in stage packages.
package.preload["hack.guardian_scope"] = function() return dofile("tools/stages/guardian-scope.lua") end

local Campaign = dofile("tools/stages/campaign-actions.lua")
local Game = import("hack/game.lua")
-- D029: the campaign authority ships only in stage packages.
Game.InstallStageAuthority(dofile("tools/stages/campaign-authority.lua"))
local Session = import("protocol/session.lua")
local session = Session.new("serve")
for i = 1, 4 do assert(Session.join(session, "Player" .. i, i)) end
config = { stageName = "Campaign", stageMap = "F_Opening01", stagePlayerSeats = {} }
for seat = 1, 4 do config.stagePlayerSeats[session.slots[seat].name] = seat end

local hero = { ObjectId = 1 }
local encounter = { Name = "OpeningGeneratedF", InProgress = true, CurrentWaveNum = 1 }
local room = { Name = "F_Opening01", Encounter = encounter, ActiveEncounters = { encounter }, Kills = {} }
local mapState = { DeferredObstacleInitializationFinished = true }
local load = { room = room, generation = 1, mapState = mapState, name = room.Name }
local drop = { Name = "MetaCurrencyDrop", ObjectId = 7, OnUsedFunctionName = "UseConsumableItem" }
local blocked = { Name = "LockedDoor", ObjectId = 8, OnUsedFunctionName = "UseEscapeDoor",
  OnUsedGameStateRequirements = "deny" }
local g = {
  CurrentRun = { Hero = hero, CurrentRoom = room }, SessionState = { MapLoads = 1 },
  SessionMapState = mapState, MapState = { ActiveObstacles = {[7] = drop, [8] = blocked} },
  GameState = { UseRecord = {}, Resources = {}, WorldUpgrades = {}, TextLinesRecord = {}, QuestStatus = {} },
  ActiveEnemies = {}, NotifyResultsTable = {},
  GetConfigOptionValue = function() return false end,
  GetUseTargetId = function() return -1 end,
  IdExists = function() return true end,
  IsUseable = function() return true end,
  IsAlive = function() return true end,
  IsCharmed = function() return false end,
  GetLifeDataValue = function() return false end,
  IsGameStateEligible = function(_, requirement) return requirement ~= "deny" end,
  HasResources = function() return false end,
  GetResourceAmount = function() return 0 end,
  GetIds = function() return {} end,
}
rom = { game = g }

local game = { session = session, hostSeat = 1,
  ActiveRoom = function() return room end, LoadedRoom = function() return load end,
  NightStatus = function() return { phase = "active", generation = 1, roomId = load.generation } end,
  InputAllowed = function() return true end,
  PrimaryAlive = function() return true end,
  ReadActors = function() return { enemies = {} } end,
  location = function(_, id) return id * 10, 10 end,
}
local samples = {}
function game:SubmitInput(_, _, sample)
  samples[#samples + 1] = sample
  if sample.buttons == 16 then g.GameState.UseRecord[drop.Name] = 1 end
  return true
end

local function publish()
  local parts = {}
  Campaign.write({ write = function(_, ...) parts[#parts + 1] = table.concat({...}) end }, game)
  local rows = {}
  for text in table.concat(parts):gmatch("[^\n]+") do
    local row = {}
    for k, value in text:gmatch("(%w+)=([^%s]+)") do row[k] = value end
    rows[#rows + 1] = row
  end
  return rows
end

local function guardianConfig(name, map, encounterName)
  local seats = {}
  for seat = 1, 4 do seats[session.slots[seat].name] = seat end
  return { stageName = "Guardian", stageMap = map, stagePlayerSeats = seats,
    stageGuardian = { name = name, encounter = encounterName } }
end

local function find(rows, field, value, kind)
  for _, row in ipairs(rows) do
    if row[field] == value and (not kind or row.kind == kind) then return row end
  end
end

local function submit(request, generation, token)
  return Campaign.submit(game, "campaign", { "env", "campaign", request, tostring(generation), token })
end

local rows = publish()
assert(not find(rows, "key", "LockedDoor", "exit"))
assert(find(rows, "key", "LockedDoor", "locked"))
local initial = assert(find(rows, "key", drop.Name, "interact")).campaignOffer
assert(Session.release(session, 4) and Session.join(session, "Player4", 4))
assert(not submit("reconnected", 1, initial))
initial = assert(find(publish(), "key", drop.Name, "interact")).campaignOffer
assert(submit("r1", 1, initial) == "r1")
assert(not submit("busy", 1, initial))
rows = publish()
assert(#samples == 1 and samples[1].moveX > 0 and samples[1].buttons == 0)
assert(find(rows, "campaignAck", "r1").state == "accepted")
local busy = assert(find(rows, "campaignAck", "busy"))
assert(busy.reason == "request_busy" and busy.dispatched == "false" and busy.pressed == "false")
assert(busy.workerStarted == "0" and busy.workerPending == "0" and busy.workerInFlight == "0")
mapState.ActiveUseTarget = drop
publish()
publish()
rows = publish()
assert(#samples == 4 and samples[2].buttons == 0 and samples[3].buttons == 16 and samples[4].buttons == 0)
assert(find(rows, "campaignAck", "r1").state == "completed")
assert(find(rows, "campaignWorld", "1").nativeFocus == "-1")
for _, row in ipairs(rows) do
  assert(not row.campaignOffer or row.key ~= drop.Name)
end
assert(submit("r1", 1, initial) == "r1")
assert(not submit("replayed-token", 1, initial))

local choice = { Id = 51, OnPressedFunctionName = "HandleGhostAdminPurchase",
  Data = { Name = "WorldUpgradeTimeStop", Cost = { MixerIBoss = 1 } } }
local quest = { Id = 54, OnPressedFunctionName = "CashOutQuest",
  Data = { Name = "QuestRescueFatesTrue" } }
local screen = { Name = "GhostAdmin", KeepOpen = true, Components = { choice } }
local waiter = "ScreenInputGhostAdmin"
g.GetTopScreen = function() return screen end
g.HasWaitUntil = function(name) return name == waiter end
g.CancelNotify = function(args) assert(args.Name == waiter) end
g.notifyExistingWaiters = function(name)
  assert(name == waiter and g.NotifyResultsTable[name] == quest.Id)
  g.GameState.QuestStatus.QuestRescueFatesTrue = "CashedOut"
end
rows = publish()
assert(not find(rows, "key", "WorldUpgradeTimeStop", "recipe"))
assert(find(rows, "key", "WorldUpgradeTimeStop", "locked"))
g.HasResources = function() return true end
local recipe = assert(find(publish(), "key", "WorldUpgradeTimeStop", "recipe")).campaignOffer
screen = { Name = "QuestLog", KeepOpen = true, Components = { quest } }
waiter = "ScreenInputQuestLog"
g.GameState.QuestStatus.QuestRescueFatesTrue = "Complete"
publish() -- The earlier quote has retired from the live index.
assert(not submit("stale-screen", 1, recipe))
assert(not submit("unknown-quote", 1, "never-offered"))
rows = publish()
local expiredQuote = assert(find(rows, "campaignAck", "stale-screen"))
assert(expiredQuote.kind == "recipe" and expiredQuote.key == "WorldUpgradeTimeStop" and expiredQuote.quotedId == "51")
assert(expiredQuote.quotedGeneration == "1" and expiredQuote.reason == "offer_stale_or_unavailable")
assert(expiredQuote.dispatched == "false" and expiredQuote.pressed == "false" and expiredQuote.workerStarted == "0")
local unknownQuote = assert(find(rows, "campaignAck", "unknown-quote"))
assert(unknownQuote.kind == "unknown" and unknownQuote.key == "unknown" and unknownQuote.quotedId == nil)
assert(unknownQuote.dispatched == "false" and unknownQuote.pressed == "false" and unknownQuote.workerStarted == "0")
local cashout = assert(find(publish(), "key", "QuestRescueFatesTrue", "claim")).campaignOffer
assert(submit("cashout", 1, cashout))
load = { room = room, generation = 2, mapState = mapState, name = room.Name }
g.SessionState.MapLoads = 2
rows = publish()
assert(find(rows, "campaignAck", "cashout").generation == "1")
assert(find(rows, "campaignAck", "cashout").state == "completed")
assert(find(rows, "campaignFact", "quest", "quest").value == "CashedOut")
assert(find(rows, "campaignEvent", "1").map == room.Name)
assert(not submit("wrong-map", 1, cashout))
config.stageName = "RoomBoundary"
assert(not submit("ambient", 2, cashout) and #publish() == 0)
config.stageName = "Campaign"

local authority = setmetatable({ session = session, roomLoad = load, map = room.Name,
  ActiveRoom = game.ActiveRoom, LoadedRoom = game.LoadedRoom, PrimaryAlive = game.PrimaryAlive }, { __index = Game })
local phased = { Name = "Hecate", ObjectId = 2, Health = 100, MaxHealth = 100, Phases = 2,
  CurrentPhase = 1, AIEndHealthThreshold = 0.66, Encounter = encounter }
local ordinary = { Name = "Enemy", ObjectId = 3, Health = 20, Encounter = encounter }
local objective = { Name = "SoulPylon", ObjectId = 4, Health = 30 }
g.ActiveEnemies = {[2] = phased, [3] = ordinary, [4] = objective}
g.GetIds = function(args) return args.Name == "EnemyTeam" and {2, 4} or {1} end
g.GetName = function(args) return g.ActiveEnemies[args.Id].Name end
local scheduled = {}
g.thread = function(fn) scheduled[#scheduled + 1] = fn end
g.Damage = function(unit, args)
  assert(unit == phased and args.AttackerTable == hero and args.AttackerId == hero.ObjectId)
  assert(math.abs(args.DamageAmount - 35) < 0.00001)
  phased.Health, phased.ReachedAIStageEnd = 65, true
end
local killed
g.Kill = function(unit) killed = unit end
local targets, why, locked = authority:CampaignKillTargets(2)
assert(not why and #targets == 1 and targets[1].unit == phased and locked[4].name == objective.Name)
assert(authority:KillAll(2, targets))
scheduled[1]()
assert(authority:KillAllReceipt().completed == 1 and phased.Health == 65 and not killed)
g.GetIds = function(args) return args.Name == "EnemyTeam" and {2, 3, 4} or {1} end
targets = assert(authority:CampaignKillTargets(2))
assert(#targets == 1 and targets[1].unit == ordinary)
assert(authority:KillAll(2, targets))
encounter.CurrentWaveNum = 2
scheduled[2]()
assert(authority:KillAllReceipt().canceled == 1 and not killed)
targets = assert(authority:CampaignKillTargets(2))
assert(authority:KillAll(2, targets))
scheduled[3]()
assert(authority:KillAllReceipt().completed == 1 and killed == ordinary)
ordinary.IsDead = true

phased.CurrentPhase, phased.ReachedAIStageEnd, phased.AIEndHealthThreshold = 2, nil, 0
g.GetLifeDataValue = function(args) return args.Id == phased.ObjectId end
targets, why, locked = authority:CampaignKillTargets(2)
assert(not why and locked[phased.ObjectId])
g.GetLifeDataValue = function() return false end
targets = assert(authority:CampaignKillTargets(2))
assert(targets[1].unit == phased and targets[1].phase == 2)
killed = nil
g.Damage = function(unit, args)
  assert(unit == phased and args.AttackerTable == hero and args.DamageAmount == 66)
  unit.IsDead = true
end
assert(authority:KillAll(2, targets))
scheduled[4]()
assert(authority:KillAllReceipt().completed == 1 and phased.IsDead and not killed)

-- Retail ActivatePrePlaced inserts bosses into RequiredKillEnemies without an
-- Encounter field. Hecate also carries the NPCs group during her fight.
encounter.EncounterType, encounter.WipeEnemiesOnKill = "Boss", "Hecate"
phased.Encounter, phased.IsDead, phased.IsBoss = nil, nil, true
phased.Groups, phased.AIStages, phased.AIStageActive = {"NPCs"}, {}, 1
g.RequiredKillEnemies = {[2] = phased}
g.GetIds = function(args) return args.Name == "EnemyTeam" and {2} or {1} end
targets = assert(authority:CampaignKillTargets(2))
assert(#targets == 1 and targets[1].unit == phased and targets[1].stage == 1)
assert(authority:KillAll(2, targets))
phased.AIStageActive = 2
scheduled[5]()
assert(authority:KillAllReceipt().canceled == 1 and not phased.IsDead)
assert(authority:KillAll())
assert(authority:KillAllReceipt().state == "empty" and not phased.IsDead)

do
  local campaignConfig = config
  config = guardianConfig("Hecate", "F_Boss01", "BossHecate01")
  room.Name, load.name, authority.map = "F_Boss01", "F_Boss01", "F_Boss01"
  encounter.Name, room.H2TGuardianVariant = "BossHecate01", "Hecate"
  local targets = assert(authority:CampaignKillTargets(2))
  assert(targets[1].unit == phased and targets[1].mode == "damage")
  assert(not authority:KillAll() and not authority:CampaignKillTargets(1))
  g.GetLifeDataValue = function(args) return args.Id == phased.ObjectId end
  local unavailable, _, blocked = authority:CampaignKillTargets(2)
  assert(#unavailable == 0 and blocked[phased.ObjectId].reason == "enemy_native_invulnerable")
  local spawned = { Name = "HecateSpawns01", InProgress = true, CurrentWaveNum = 1 }
  local originalIds = g.GetIds
  g.GetIds = function(args) return args.Name == "EnemyTeam" and {2, 3} or {1} end
  ordinary.Encounter, ordinary.IsDead = spawned, nil
  room.ActiveEncounters[2] = spawned
  local unowned = assert(authority:CampaignKillTargets(2))
  assert(#unowned == 0)
  phased.SpawnedEncounter = spawned
  local adds = assert(authority:CampaignKillTargets(2))
  assert(#adds == 1 and adds[1].unit == ordinary and adds[1].encounter == spawned,
    "the original Guardian's active stock reinforcement encounter must be actionable")
  assert(adds[1].guardianOwner == phased and adds[1].guardianActor == phased.ObjectId
    and adds[1].guardianParent == encounter)
  config = campaignConfig
  adds = assert(authority:CampaignKillTargets(2))
  assert(#adds == 1 and adds[1].guardianOwner == phased and adds[1].guardianParent == encounter)
  local started = #scheduled
  phased.SpawnedEncounter = { Name = spawned.Name }
  assert(not authority:KillAll(2, adds) and #scheduled == started)
  phased.SpawnedEncounter = spawned
  assert(authority:KillAll(2, adds))
  phased.SpawnedEncounter = nil
  scheduled[#scheduled]()
  local canceled = authority:KillAllReceipt()
  assert(canceled.canceled == 1 and canceled.workerStarted == 0 and not ordinary.IsDead)
  config = guardianConfig("Hecate", "F_Boss01", "BossHecate01")
  phased.SpawnedEncounter, room.ActiveEncounters[2] = nil, nil
  ordinary.Encounter, ordinary.IsDead, g.GetIds = encounter, true, originalIds
  g.GetLifeDataValue = function() return false end
  assert(authority:KillAll(2, targets))
  room.H2TGuardianVariant = nil
  scheduled[#scheduled]()
  assert(authority:KillAllReceipt().canceled == 1 and not phased.IsDead)
  assert(not authority:CampaignKillTargets(2))
  room.H2TGuardianVariant = "Hecate"
  assert(authority:KillAll(2, assert(authority:CampaignKillTargets(2))))
  scheduled[#scheduled]()
  local receipt = authority:KillAllReceipt()
  assert(phased.IsDead and receipt.completed == 1 and receipt.workerSettled)
  assert(receipt.workerStarted == 1 and receipt.workerReturned == 1)
  phased.IsDead, room.H2TGuardianVariant = nil, nil
  room.Name, load.name, authority.map = "F_Opening01", "F_Opening01", "F_Opening01"
  config = campaignConfig
end

local brawler = { Name = "Brawler", ObjectId = 5, Health = 255, Encounter = encounter }
g.ActiveEnemies[5] = brawler
g.GetIds = function(args) return args.Name == "EnemyTeam" and {5} or {1} end
encounter.Name, encounter.EncounterType, encounter.PreSpawning = "FIntroFight", "Default", true
g.GetLifeDataValue = function() end
targets, why, locked = authority:CampaignKillTargets(2)
assert(not why and #targets == 0 and locked[5].reason == "enemy_pre_spawn_not_aggroed")
brawler.IsAggroed = true
targets = assert(authority:CampaignKillTargets(2))
assert(#targets == 1 and targets[1].unit == brawler and targets[1].mode == "kill")
g.GetLifeDataValue = function() return true end
targets, why, locked = authority:CampaignKillTargets(2)
assert(not why and #targets == 0 and locked[5].reason == "enemy_native_invulnerable")
g.GetLifeDataValue = function() return false end

local screamer = { Name = "Screamer", ObjectId = 12, Health = 130, MaxHealth = 130,
  Encounter = encounter, IsAggroed = true, OnDamagedFunctionName = "SurroundAIRetaliate",
  OnDamagedFunctionNames = {}, OnDamagedEvents = {} }
g.ActiveEnemies[12] = screamer
g.GetIds = function(args) return args.Name == "EnemyTeam" and {5, 12} or {1} end
targets = assert(authority:CampaignKillTargets(2))
assert(#targets == 2 and targets[2].unit == screamer and targets[2].mode == "kill")
screamer.OnDamagedFunctionNames = { "UnclassifiedStockCallback" }
g.GetIds = function(args) return args.Name == "EnemyTeam" and {12} or {1} end
targets = assert(authority:CampaignKillTargets(2))
assert(#targets == 1 and targets[1].unit == screamer and targets[1].mode == "damage")
screamer.OnDamagedFunctionNames, screamer.HitShields = nil, 1
targets = assert(authority:CampaignKillTargets(2))
assert(#targets == 1 and targets[1].unit == screamer and targets[1].mode == "damage")

local armored = { Name = "Radiator_Elite", ObjectId = 10, Health = 45, MaxHealth = 45, HealthBuffer = 85,
  Encounter = encounter, IsAggroed = true }
g.ActiveEnemies[10] = armored
screamer.HitShields = nil
g.GetIds = function(args) return args.Name == "EnemyTeam" and {5, 10, 12} or {1} end
targets = assert(authority:CampaignKillTargets(2))
assert(#targets == 2 and targets[1].unit == brawler and targets[2].unit == screamer)
local stockGroupStart = #scheduled
g.Kill = function(unit)
  assert(unit == brawler or unit == screamer)
  unit.IsDead = true
end
assert(authority:KillAll(2, targets))
for i = stockGroupStart + 1, #scheduled do scheduled[i]() end
assert(authority:KillAllReceipt().completed == 2 and armored.HealthBuffer == 85 and not armored.IsDead)
targets = assert(authority:CampaignKillTargets(2))
assert(#targets == 1 and targets[1].unit == armored and targets[1].mode == "damage")
local armorHits = 0
g.Damage = function(unit)
  assert(unit == armored)
  unit.HealthBuffer = 0
  armorHits = armorHits + 1
end
assert(authority:KillAll(2, targets))
scheduled[#scheduled]()
assert(authority:KillAllReceipt().completed == 1 and armorHits == 1)

local guard = { Name = "Guard", ObjectId = 6, MaxHealth = 60, Encounter = encounter }
g.ActiveEnemies[6] = guard
g.GetIds = function(args) return args.Name == "EnemyTeam" and {6} or {1} end
encounter.Name, encounter.PreSpawning = "FCastTutorialFight", false
local aliveCount
targets, why, locked, aliveCount = authority:CampaignKillTargets(2)
assert(not why and #targets == 0 and locked[6].reason == "enemy_activation_pending" and aliveCount == 1)
guard.ActivationFinished = true
targets = assert(authority:CampaignKillTargets(2))
assert(#targets == 1 and targets[1].unit == guard and targets[1].mode == "kill")
guard.Phases, guard.CurrentPhase = 2, 1
targets, why, locked = authority:CampaignKillTargets(2)
assert(not why and #targets == 0 and locked[6].reason == "enemy_health_unavailable")

guard.Phases, guard.CurrentPhase = nil, nil
local concurrent = { Name = "OtherEncounter", InProgress = true, CurrentWaveNum = encounter.CurrentWaveNum }
room.ActiveEncounters[2] = concurrent
local otherGuard = { Name = "Guard", ObjectId = 8, Encounter = concurrent, Health = 60 }
g.ActiveEnemies[8] = otherGuard
g.GetIds = function(args) return args.Name == "EnemyTeam" and {6, 8} or {1} end
local issuedWave = assert(authority:CampaignKillTargets(2))
assert(#issuedWave == 1 and issuedWave[1].unit == guard)
local awakened = { Name = "Guard", ObjectId = 10, Encounter = encounter, Health = 60, ActivationFinished = true }
local spawning = { Name = "Guard", ObjectId = 11, Encounter = encounter, MaxHealth = 60 }
g.ActiveEnemies[10], g.ActiveEnemies[11] = awakened, spawning
g.GetIds = function(args) return args.Name == "EnemyTeam" and {6, 8, 10, 11} or {1} end
local waveKills = {}
g.Kill = function(victim) waveKills[victim] = true end
local queueStart = #scheduled
assert(authority:KillAll(2, issuedWave))
assert(#scheduled == queueStart + 2)
for i = queueStart + 1, #scheduled do scheduled[i]() end
assert(authority:KillAllReceipt().completed == 2)
assert(waveKills[guard] and waveKills[awakened] and not waveKills[otherGuard] and not waveKills[spawning])
encounter.CurrentWaveNum = encounter.CurrentWaveNum + 1
assert(not authority:KillAll(2, issuedWave))
do
  local numbered = encounter.CurrentWaveNum
  encounter.CurrentWaveNum = nil
  local unnumbered = assert(authority:CampaignKillTargets(2))
  assert(#unnumbered > 0 and unnumbered[1].wave == nil)
  encounter.CurrentWaveNum = numbered
  assert(not authority:KillAll(2, unnumbered))
end

authority.hostSeat = 1
authority.primaryDown = { session = session, run = g.CurrentRun, hero = hero, room = room,
  mapState = mapState, generation = 2 }
authority.PrimaryAlive = function() return false end
authority.guestInputs = {}
local guests = {}
for seat = 2, 4 do
  local actor, slot = { ObjectId = 20 + seat, Health = 10 }, session.slots[seat]
  guests[seat] = actor
  authority.guestInputs[seat] = { session = session, slot = slot, ready = true, connectionGeneration = slot.connectionGeneration,
    actor = actor, id = actor.ObjectId, load = 2, room = room, hero = hero, seatId = seat, run = g.CurrentRun }
end
local actorless = {}
rom.data = { h2t_guest_capacity = 4, h2t_guest_actor = function(seat)
  if actorless[seat] then return end
  return { id = guests[seat].ObjectId, actor = guests[seat], load = 2 }
end }
phased.Encounter, phased.Health, phased.IsDead = encounter, 65, nil
encounter.EncounterType = "Boss"
g.GetIds = function(args) return args.Name == "EnemyTeam" and {2} or {1, 22, 23, 24} end
assert(authority:CampaignPrimaryDown(room))
local survivorTargets = assert(authority:CampaignKillTargets(2))
assert(survivorTargets[1].survivorSeat == 2 and survivorTargets[1].survivorActor == 22)
assert(not authority:KillAll())
assert(authority:KillAll(2, survivorTargets))
local survivorDamage = 0
g.Damage = function(unit, args)
  assert(unit == phased and args.AttackerTable == guests[2] and args.AttackerId == 22)
  survivorDamage = survivorDamage + 1
  phased.Health = 40
end
assert(Session.release(session, 2) and Session.join(session, "Player2", 2))
scheduled[#scheduled]()
assert(authority:KillAllReceipt().canceled == 1 and survivorDamage == 0)
assert(not authority:KillAll(2, survivorTargets))
authority.guestInputs[2].connectionGeneration = session.slots[2].connectionGeneration
survivorTargets = assert(authority:CampaignKillTargets(2))
assert(authority:KillAll(2, survivorTargets))
scheduled[#scheduled]()
assert(authority:KillAllReceipt().completed == 1 and survivorDamage == 1)

actorless[2], actorless[3] = true, true
assert(not authority:CampaignActorlessDownSeats(room) and not authority:CampaignKillTargets(2))
guests[2].Health, guests[3].Health = 0, 0
assert(authority:CampaignActorlessDownSeats(room) == "2/3")
local lastSurvivor = assert(authority:CampaignKillTargets(2))
assert(lastSurvivor[1].survivorSeat == 4 and lastSurvivor[1].survivorActor == 24)
local survivorDrop = { ObjectId = 74, Name = "Upgrade", OnUsedFunctionName = "UseLoot" }
local purchased = { ObjectId = 75, Name = "PaidUpgrade", OnUsedFunctionName = "UseLoot", ResourceCosts = { Money = 1 } }
g.MapState.RoomRequiredObjects = { [74] = survivorDrop, [75] = purchased }
g.IsInputAllowed = function() return true end
local distance = 200
g.GetDistance = function(args) assert(args.Id == 24 and args.DestinationId == 74) return distance end
local previousScreen = screen
screen, hero.Health = nil, 0
local lease = assert(authority:CampaignSurvivorUse(2))
assert(lease.seat == 4 and lease.actor == guests[4] and lease.targets[74].object == survivorDrop and not lease.targets[75])
assert(not authority:UseWhilePrimaryDown(4, 74, lease))
assert(not lease.useStarted and not lease.dispatched)
g.RecordUse = function(id, name) assert(id == 74 and name == "Upgrade") end
g.RunEventsGeneric = function() end
local survivorUses = 0
g.CallFunctionName = function(name, object, _, actor)
  assert(name == "UseLoot" and object == survivorDrop and actor == guests[4] and hero.Health == 0)
  survivorUses = survivorUses + 1
end
distance = 100
assert(authority:UseWhilePrimaryDown(4, 74, lease))
assert(Session.release(session, 3) and Session.join(session, "Player3", 3))
scheduled[#scheduled]()
assert(not lease.dispatched and survivorUses == 0)
lease = assert(authority:CampaignSurvivorUse(2))
assert(authority:UseWhilePrimaryDown(4, 74, lease))
scheduled[#scheduled]()
assert(lease.dispatched and survivorUses == 1 and not authority:UseWhilePrimaryDown(4, 74, lease))

actorless[3], actorless[4] = nil, true
guests[3].Health, guests[4].Health = 26, 0
authority.guestInputs[3].connectionGeneration = session.slots[3].connectionGeneration
local freeCosts = { Money = 0 }
local manaDrop = { ObjectId = 2000146, Name = "MaxManaDrop", OnUsedFunctionName = "UseConsumableItem",
  ResourceCosts = freeCosts, ManualRecordUse = true }
local malformed = { ObjectId = 76, Name = "MalformedDrop", OnUsedFunctionName = "UseConsumableItem", ResourceCosts = { Money = "0" } }
local negative = { ObjectId = 77, Name = "NegativeDrop", OnUsedFunctionName = "UseConsumableItem", ResourceCosts = { Money = -1 } }
local mixedFree = { ObjectId = 78, Name = "MixedFreeDrop", OnUsedFunctionName = "UseConsumableItem",
  ResourceCosts = { Money = 0, OreFSilver = 0 } }
local disabled = { ObjectId = 79, Name = "DisabledDrop", OnUsedFunctionName = "UseConsumableItem", BlockUse = true }
g.MapState.RoomRequiredObjects = { [manaDrop.ObjectId] = manaDrop, [75] = purchased, [76] = malformed,
  [77] = negative, [78] = mixedFree, [79] = disabled }
local originalHasResources = g.HasResources
g.HasResources = function(costs) return costs == freeCosts or costs == mixedFree.ResourceCosts end
g.GetDistance = function(args) assert(args.Id == 23 and args.DestinationId == manaDrop.ObjectId) return 75 end
lease = assert(authority:CampaignSurvivorUse(2))
assert(authority:CampaignActorlessDownSeats(room) == "2/4" and lease.seat == 3 and lease.actor == guests[3])
assert(lease.targets[manaDrop.ObjectId].zeroCosts == "Money/0" and lease.targets[78].zeroCosts == "Money/0+OreFSilver/0")
assert(lease.blocked[75].reason == "stock_resource_cost_paid" and not lease.targets[75])
assert(lease.blocked[76].reason == "stock_resource_cost_invalid" and not lease.targets[76])
assert(lease.blocked[77].reason == "stock_resource_cost_invalid" and not lease.targets[77])
assert(lease.blocked[79].reason == "stock_object_busy" and not lease.targets[79])
g.RecordUse = function() error("stock consumable owns its own use record") end
g.CallFunctionName = function(name, object, _, actor)
  assert(name == "UseConsumableItem" and object == manaDrop and actor == guests[3])
  assert(object.ResourceCosts == freeCosts and object.ResourceCosts.Money == 0 and hero.Health == 0)
  survivorUses = survivorUses + 1
end
assert(authority:UseWhilePrimaryDown(3, manaDrop.ObjectId, lease))
freeCosts.Money = 1
scheduled[#scheduled]()
assert(not lease.dispatched and survivorUses == 1)
freeCosts.Money = 0
lease = assert(authority:CampaignSurvivorUse(2))
assert(authority:UseWhilePrimaryDown(3, manaDrop.ObjectId, lease))
scheduled[#scheduled]()
assert(lease.dispatched and survivorUses == 2 and freeCosts.Money == 0)
g.HasResources = originalHasResources

do
  local oldName, oldMap, oldLoadName, oldEncounter = room.Name, authority.map, authority.roomLoad.name, room.Encounter
  local oldRequired, oldObstacles, oldDistance = g.MapState.RoomRequiredObjects, g.MapState.ActiveObstacles, g.GetDistance
  local oldHandler, oldDispatch = g.UseScyllaPearl, g.CallFunctionName
  room.Name, authority.map, authority.roomLoad.name = "G_Boss01", "G_Boss01", "G_Boss01"
  room.Encounter = { Name = "BossScylla01", Completed = true }
  local pearl = { ObjectId = 821, Name = "MixerGBossDrop", OnUsedFunctionName = "UseScyllaPearl",
    AddResources = { MixerGBoss = 1 }, ManualRecordUse = true }
  g.MapState.RoomRequiredObjects, g.MapState.ActiveObstacles = { [821] = pearl }, { [821] = pearl }
  local range = 160
  g.GetDistance = function(args) assert(args.Id == 23 and args.DestinationId == 821); return range end
  local pickups = 0
  g.UseScyllaPearl = function(object, _, actor)
    assert(object == pearl and actor == guests[3])
    pickups = pickups + 1
  end
  g.CallFunctionName = function(name, ...) assert(name == "UseScyllaPearl"); g[name](...) end
  local pearlLease = assert(authority:CampaignSurvivorUse(2))
  assert(pearlLease.targets[821].object == pearl and not authority:UseWhilePrimaryDown(3, 821, pearlLease))
  range = 100
  assert(not authority:UseWhilePrimaryDown(3, 821)) -- no Campaign scope
  assert(authority:UseWhilePrimaryDown(3, 821, pearlLease))
  g.MapState.ActiveObstacles[821] = {}
  scheduled[#scheduled]()
  assert(pickups == 0 and not pearlLease.dispatched)
  g.MapState.ActiveObstacles[821] = pearl
  pearlLease = assert(authority:CampaignSurvivorUse(2))
  assert(authority:UseWhilePrimaryDown(3, 821, pearlLease))
  scheduled[#scheduled]()
  assert(pickups == 1 and pearlLease.dispatched and not authority:UseWhilePrimaryDown(3, 821, pearlLease))
  room.Name, authority.map, authority.roomLoad.name, room.Encounter = oldName, oldMap, oldLoadName, oldEncounter
  g.MapState.RoomRequiredObjects, g.MapState.ActiveObstacles, g.GetDistance = oldRequired, oldObstacles, oldDistance
  g.UseScyllaPearl, g.CallFunctionName = oldHandler, oldDispatch
end

local savedDown, queueThread = authority.primaryDown, g.thread
authority.primaryDown = nil
authority.PrimaryAlive = function() return authority.primaryDown == nil end
hero.Health = 26
assert(authority:CampaignActorlessDownSeats(room) == "2/4")
authority.guestInputs[4].run = {}
assert(authority:CampaignActorlessDownSeats(room) == nil)
authority.guestInputs[4].run = g.CurrentRun
guests[4].Health = 1
assert(authority:CampaignActorlessDownSeats(room) == nil)
guests[4].Health = 0
hero.Health = 0
assert(authority:CampaignActorlessDownSeats(room) == nil)
local worker
g.thread = function(fn)
  worker = coroutine.create(fn)
  assert(coroutine.resume(worker))
end
phased.Health = 65
g.Damage = function(unit, args)
  assert(unit == phased and args.AttackerTable == hero)
  coroutine.yield()
  unit.Health = 52
end
local primaryTargets = assert(authority:CampaignKillTargets(2))
assert(authority:KillAll(2, primaryTargets))
authority.primaryDown = savedDown
local working = authority:KillAllReceipt()
assert(working.pending == 1 and working.workerInFlight == 1 and not working.workerSettled)
assert(working.workerStarted == 1 and working.workerReturned == 0 and working.completed == 0)
assert(not authority:KillAll(2, assert(authority:CampaignKillTargets(2))))
assert(coroutine.resume(worker))
local drained = authority:KillAllReceipt()
assert(drained.state == "failed" and drained.reason == "stock_clear_attacker_changed" and drained.workerSettled)
assert(drained.workerPending == 0 and drained.workerInFlight == 0 and drained.workerReturned == 1)
assert(drained.completed == 1 and phased.Health == 52)

authority.primaryDown = nil
phased.Health = 65
assert(authority:KillAll(2, assert(authority:CampaignKillTargets(2))))
g.SessionState.MapLoads = 3
local left = authority:KillAllReceipt()
assert(left.state == "failed" and left.reason == "stock_clear_room_departed" and not left.workerSettled)
assert(left.workerPending == 1 and left.workerInFlight == 1 and left.workerReturned == 0)
g.SessionState.MapLoads, g.thread = 2, queueThread
screen, hero.Health = previousScreen, nil
g.MapState.RoomRequiredObjects, g.GetDistance = nil, nil
authority.primaryDown, authority.PrimaryAlive = nil, game.PrimaryAlive
encounter.EncounterType = "Default"

-- The stock collision port is a relative query. The movement double applies
-- native-style samples against a wall, and sets focus only across that wall.
screen = nil
local door = { Name = "ErebusExitDoor", ObjectId = 9, Room = { Name = "F_Combat02" }, ReadyToUse = true,
  OnUseEvents = { { FunctionName = "AttemptUseDoor" } } }
g.MapState.OfferedExitDoors = {[9] = door}
g.CheckRoomExitsReady = function() return true end
g.CheckSpecialDoorRequirement = function() end
local x, y, doorX, doorY = 0, 0, 500, 0
local function wall(px, py) return px >= 140 and px <= 240 and math.abs(py) < 190 end
local presses, queries = 0, 0
game.location = function(_, id)
  if id == hero.ObjectId then return x, y end
  return doorX, doorY
end
g.IsLocationBlocked = function(args)
  assert(args.Id == hero.ObjectId and type(args.CheckUnits) == "boolean")
  queries = queries + 1
  return wall(x + args.OffsetX, y + args.OffsetY)
end
g.GetDistance = function()
  return math.sqrt((x - doorX)^2 + (y - doorY)^2)
end
function game:SubmitInput(_, _, input)
  local nextX, nextY = x + input.moveX * 18, y + input.moveY * 18
  if not wall(nextX, nextY) then x, y = nextX, nextY end
  mapState.ActiveUseTarget = g.GetDistance() < 135 and door or nil
  if input.buttons == 16 then
    assert(mapState.ActiveUseTarget == door)
    presses = presses + 1
    g.GameState.UseRecord[door.Name] = presses
  end
  return true
end
local exit = assert(find(publish(), "key", door.Room.Name, "exit"))
assert(exit.targetX == "500" and exit.distance == "500" and exit.focused == "false")
assert(exit.destination == "F_Combat02" and exit.destinationMode == "assigned")
assert(submit("navigate", 2, exit.campaignOffer))
for _ = 1, 140 do
  rows = publish()
  if find(rows, "campaignAck", "navigate").state ~= "accepted" then break end
end
local arrival = assert(find(rows, "campaignAck", "navigate"))
assert(queries > 0 and arrival.navigation == "stock_collision_grid" and presses == 1)
assert(arrival.state == "completed" and arrival.pressed == "true" and arrival.retryable == "false")

x, y, mapState.ActiveUseTarget = 0, 0, nil
local other = { Name = door.Name, ObjectId = 10, Room = door.Room, ReadyToUse = true, OnUseEvents = door.OnUseEvents }
g.MapState.OfferedExitDoors = {[10] = other}
local first = assert(find(publish(), "key", other.Room.Name, "exit")).campaignOffer
g._worldTime = 0
assert(submit("walk-timeout", 2, first))
g._worldTime = 21
rows = publish()
local timeout = assert(find(rows, "campaignAck", "walk-timeout"))
assert(timeout.state == "failed" and timeout.pressed == "false" and timeout.retryable == "true")
local fresh = assert(find(publish(), "key", other.Room.Name, "exit")).campaignOffer
assert(fresh and fresh ~= first and not submit("old-exit-token", 2, first) and presses == 1)

local stair = { Name = "PreRunExit", ObjectId = 391697, AutoActivate = true,
  OnUsedFunctionName = "DeathAreaSwitchRoom", OnUsedFunctionArgs = { Name = "Hub_PreRun" } }
g.MapState.OfferedExitDoors = {}
g.MapState.ActiveObstacles = {[391697] = stair}
local departures = 0
local inputAllowed = true
game.InputAllowed = function() return inputAllowed end
g.DeathAreaSwitchRoom = function(source, args)
  assert(source == stair and args.Name == "Hub_PreRun")
  inputAllowed = false
  departures = departures + 1
end
function game:SubmitInput(_, _, input)
  assert(input.buttons == 0)
  if input.moveX ~= 0 and departures == 0 then g.DeathAreaSwitchRoom(stair, stair.OnUsedFunctionArgs) end
  return true
end
local stairs = assert(find(publish(), "key", "Hub_PreRun", "exit"))
assert(stairs.autoActivate == "true" and stairs.destination == "Hub_PreRun")
assert(submit("stairs", 2, stairs.campaignOffer))
rows = publish()
assert(departures == 1 and find(rows, "campaignAck", "stairs").state == "accepted")
rows = publish()
local inTransit = find(rows, "campaignAck", "stairs")
assert(inTransit.departureObserved == "true" and inTransit.state == "accepted")
room = { Name = "Hub_PreRun", ActiveEncounters = {}, Kills = {} }
load = { room = room, generation = 3, mapState = mapState, name = room.Name }
g.SessionState.MapLoads = 3
rows = publish()
local stairsReceipt = find(rows, "campaignAck", "stairs")
assert(stairsReceipt.state == "completed" and stairsReceipt.reason == "stock_auto_transition_observed")
assert(stairsReceipt.generation == "2" and stairsReceipt.arrivedGeneration == "3"
  and stairsReceipt.destination == "Hub_PreRun" and stairsReceipt.pressed == "false")

inputAllowed = true
room.Encounter = { Name = "H_ProximityEncounter", InProgress = true, ProximitySpawnTriggerId = 88 }
g.MapState.ActiveObstacles = {}
g.GetName = function(args) if args.Id == 88 then return "SpawnPortal" end end
local portalWaiting = true
g.HasWaitUntil = function(name) return name == "PortalWithinDistance" and portalWaiting end
function game:SubmitInput(_, _, input)
  assert(input.buttons == 0)
  if input.moveX ~= 0 then portalWaiting = false end
  return true
end
local portal = assert(find(publish(), "key", "SpawnPortal", "move"))
assert(portal.required == "true" and portal.range == "300")
assert(submit("portal", 3, portal.campaignOffer))
publish()
rows = publish()
assert(find(rows, "campaignAck", "portal").reason == "stock_proximity_waiter_resolved")

local launch = { Name = "NewRunDoor", ObjectId = 420947, OnUsedFunctionName = "UseEscapeDoor",
  OnUsedFunctionArgs = { StartingBiome = "F" } }
g.MapState.ActiveObstacles = {[420947] = launch}
g.CurrentHubRoom = room
mapState.ActiveUseTarget = launch
local night = 1
game.NightStatus = function()
  return { phase = g.CurrentHubRoom and "retired" or "active", generation = night, roomId = load.generation }
end
local launches = 0
g.UseEscapeDoor = function(source, args)
  assert(source == launch and args.StartingBiome == "F")
  launches = launches + 1
  inputAllowed = false
end
function game:SubmitInput(_, _, input)
  if input.buttons == 16 then g.UseEscapeDoor(launch, launch.OnUsedFunctionArgs) end
  return true
end
local departure = assert(find(publish(), "key", launch.Name, "exit"))
assert(departure.route == "underworld" and departure.startingBiome == "F")
assert(submit("depart", 3, departure.campaignOffer))
publish()
publish()
rows = publish()
assert(launches == 1 and find(rows, "campaignAck", "depart").departureObserved == "true")
assert(find(rows, "campaignAck", "depart").state == "accepted")
night, inputAllowed = 2, true
room = { Name = "F_Opening01", RoomSetName = "F", ActiveEncounters = {}, Kills = {} }
load = { room = room, generation = 4, mapState = mapState, name = room.Name }
g.SessionState.MapLoads = 4
g.CurrentRun = { Hero = hero, CurrentRoom = room, RunDepthCache = 1 }
g.CurrentHubRoom, mapState.ActiveUseTarget = nil, nil
rows = publish()
local departed = assert(find(rows, "campaignAck", "depart"))
assert(departed.state == "completed" and departed.reason == "stock_departure_observed" and departed.pressed == "true")
assert(departed.arrivedNight == "2" and departed.arrivedGeneration == "4" and departed.destination == room.Name)

local loot = { Name = "DemeterUpgrade", ObjectId = 2000036, OnUsedFunctionName = "UseLoot" }
g.LootObjects = {[loot.ObjectId] = loot}
g.MapState.RoomRequiredObjects = {[loot.ObjectId] = loot}
g.MapState.ActiveObstacles = {}
mapState.ActiveUseTarget = loot
local pickups = 0
local expectedLoot = loot
g.UseLoot = function(source)
  assert(source == expectedLoot)
  pickups, inputAllowed = pickups + 1, false
  g.GameState.UseRecord[source.Name] = (g.GameState.UseRecord[source.Name] or 0) + 1
end
local pickupSamples = 0
function game:SubmitInput(_, _, input)
  pickupSamples = pickupSamples + 1
  if input.buttons == 16 then g.UseLoot(expectedLoot) end
  return true
end
local pickup = assert(find(publish(), "key", loot.Name, "interact"))
assert(submit("pickup", 4, pickup.campaignOffer))
publish()
publish()
rows = publish()
assert(pickups == 1 and find(rows, "campaignAck", "pickup").state == "accepted")
g.CurrentLootData = loot
screen = { Name = "Dialog", ClipboardText = "DemeterFirstPickUp", Source = loot }
g.HasWaitUntil = function() return false end
rows = publish()
assert(find(rows, "campaignWorld", "1").pickupId == "2000036")
assert(find(rows, "campaignAck", "pickup").state == "accepted")
assert(pickupSamples == 3 and pickups == 1)
g.HasWaitUntil = function(name) return name == "NarrativeLineNextInput" end
screen.Source = { Name = loot.Name, ObjectId = loot.ObjectId }
rows = publish()
assert(find(rows, "campaignAck", "pickup").state == "accepted")
screen.Source = loot
rows = publish()
local pickupWorld = assert(find(rows, "campaignWorld", "1"))
assert(pickupWorld.pickupId == "2000036" and pickupWorld.pickupName == "DemeterUpgrade")
assert(pickupWorld.pickupWaiter == "NarrativeLineNextInput" and pickupSamples == 3 and pickups == 1)
local pickupAck = assert(find(rows, "campaignAck", "pickup"))
assert(pickupAck.state == "completed" and pickupAck.reason == "stock_presentation_observed")
assert(pickupAck.sourceId == "2000036" and pickupAck.sourceName == loot.Name and pickupAck.pressed == "true")
assert(find(rows, "key", "DemeterFirstPickUp", "advance"))

local secondLoot = { Name = "PoseidonUpgrade", ObjectId = 2000037, OnUsedFunctionName = "UseLoot" }
expectedLoot, screen, inputAllowed = secondLoot, nil, true
g.LootObjects = {[secondLoot.ObjectId] = secondLoot}
g.MapState.RoomRequiredObjects = {[secondLoot.ObjectId] = secondLoot}
mapState.ActiveUseTarget = secondLoot
local secondPickup = assert(find(publish(), "key", secondLoot.Name, "interact"))
assert(submit("choice-pickup", 4, secondPickup.campaignOffer))
publish()
publish()
rows = publish()
assert(find(rows, "campaignAck", "choice-pickup").state == "accepted")
g.CurrentLootData = secondLoot
screen = { Name = "UpgradeChoice", Source = secondLoot, KeepOpen = true, Components = {} }
g.ScreenAnchors = { ChoiceScreen = screen }
g.HasWaitUntil = function() return false end
rows = publish()
assert(find(rows, "campaignAck", "choice-pickup").state == "accepted")
g.HasWaitUntil = function(name) return name == "ScreenInputUpgradeChoice" end
rows = publish()
assert(find(rows, "campaignWorld", "1").pickupWaiter == "ScreenInputUpgradeChoice")
assert(find(rows, "campaignAck", "choice-pickup").state == "completed")
assert(pickupSamples == 6 and pickups == 2)

screen, inputAllowed = nil, true
mapState.ActiveUseTarget = nil
g.CurrentLootData, g.LootObjects = nil, {}
g.MapState.RoomRequiredObjects = {}
room.Encounter = encounter
local herb = { Name = "HarvestPoint", ObjectId = 557873, OnUsedFunctionName = "UseHarvestPoint",
  AddResources = { PlantFMoly = 1 } }
g.MapState.ActiveObstacles = {[herb.ObjectId] = herb}
local count, herbExists = 0, true
g.IdExists = function(args) return args.Id ~= herb.ObjectId or herbExists end
game.CampaignKillTargets = function()
  local target = { id = guard.ObjectId, unit = guard, mode = "kill", encounter = encounter }
  return count == 0 and {} or { target }, nil, {}, count
end
local lastButtons, lastMove
function game:SubmitInput(_, _, input)
  lastButtons, lastMove = input.buttons, input.moveX
  return true
end
local harvest = assert(find(publish(), "key", herb.Name, "interact"))
assert(harvest.optional == "true" and harvest.required == "false")
assert(submit("optional-preempt", 4, harvest.campaignOffer))
publish()
assert(lastMove ~= 0 and lastButtons == 0)
count = 1
rows = publish()
local preempted = find(rows, "campaignAck", "optional-preempt")
assert(preempted.state == "rejected" and preempted.reason == "stock_combat_preempted")
assert(preempted.pressed == "false" and preempted.dispatched == "false" and preempted.neutralized == "true")
assert(lastMove == 0 and lastButtons == 0 and find(rows, "key", encounter.Name, "clear").campaignOffer)
count = 0
local again = assert(find(publish(), "key", herb.Name, "interact"))
assert(again.campaignOffer ~= harvest.campaignOffer and submit("optional-removed", 4, again.campaignOffer))
herbExists = false
rows = publish()
local removed = find(rows, "campaignAck", "optional-removed")
assert(removed.state == "rejected" and removed.reason == "stock_object_unavailable")
assert(removed.pressed == "false" and removed.dispatched == "false" and removed.neutralized == "true")

local readyTargets = {{id = guard.ObjectId, unit = guard, encounter = encounter, mode = "kill", wave = encounter.CurrentWaveNum}}
game.CampaignKillTargets = function() return readyTargets, nil, {}, #readyTargets end
local clearId = 0
function game:KillAll(generation, selected)
  assert(generation == 4 and #selected == 2)
  clearId = clearId + 1
  return clearId
end
function game:KillAllReceipt()
  return {id = clearId, pending = 0, state = "completed", total = 2, completed = 2}
end
local initialClear = assert(find(publish(), "key", encounter.Name, "clear")).campaignOffer
readyTargets[2] = {id = awakened.ObjectId, unit = awakened, encounter = encounter, mode = "kill", wave = encounter.CurrentWaveNum}
assert(find(publish(), "key", encounter.Name, "clear").campaignOffer == initialClear)
assert(submit("current-wave", 4, initialClear))
assert(find(publish(), "campaignAck", "current-wave").state == "completed")
local remaining = assert(find(publish(), "key", encounter.Name, "clear"))
assert(remaining.campaignOffer ~= initialClear and not submit("spent-wave", 4, initialClear) and clearId == 1)

game.CampaignPrimaryDown = function() return true end
game.PrimaryAlive = function() return false end
readyTargets[1].survivorSeat, readyTargets[1].survivorActor = 2, 22
rows = publish()
assert(find(rows, "campaignWorld", "1").primaryDown == "true")
assert(find(rows, "campaignWorld", "1").phase == "active")
local survivorOffer = assert(find(rows, "key", encounter.Name, "clear"))
assert(survivorOffer.survivorSeat == "2" and survivorOffer.survivorActor == "22")
assert(survivorOffer.campaignOffer ~= remaining.campaignOffer and submit("survivor-wave", 4, survivorOffer.campaignOffer))
local survivorAck = assert(find(publish(), "campaignAck", "survivor-wave"))
assert(survivorAck.state == "completed" and survivorAck.survivorSeat == "2" and survivorAck.survivorActor == "22")

do
  local name, numbered = encounter.Name, encounter.CurrentWaveNum
  encounter.Name, encounter.CurrentWaveNum = "ArachneCombatF", nil
  readyTargets[1].wave, readyTargets[2].wave = nil, nil
  game.CampaignPrimaryDown = function() return false end
  game.PrimaryAlive = function() return true end
  readyTargets[1].survivorSeat, readyTargets[1].survivorActor = nil, nil
  rows = publish()
  local interrupted = assert(find(rows, "key", encounter.Name, "clear"))
  assert(interrupted.wave == "none" and find(rows, "campaignWorld", "1").wave == "none")
  assert(submit("draining-wave", 4, interrupted.campaignOffer))
  local workers = { id = clearId, pending = 1, workerPending = 1, workerInFlight = 1,
    workerStarted = 1, workerReturned = 0, workerSettled = false, total = 2, completed = 0 }
  function game:KillAllReceipt() return workers end
  game.CampaignPrimaryDown = function() return true end
  game.PrimaryAlive = function() return false end
  readyTargets[1].survivorSeat, readyTargets[1].survivorActor = 4, 24
  rows = publish()
  assert(find(rows, "campaignAck", "draining-wave").workerInFlight == "1")
  for _, row in ipairs(rows) do assert(not row.campaignOffer or row.kind ~= "clear") end
  workers.pending, workers.workerPending, workers.workerInFlight = 0, 0, 0
  workers.workerReturned, workers.workerSettled, workers.completed = 1, true, 1
  workers.state, workers.reason = "failed", "stock_clear_attacker_changed"
  rows = publish()
  local settledWave = assert(find(rows, "campaignAck", "draining-wave"))
  assert(settledWave.reason == workers.reason and settledWave.workerSettled == "true" and settledWave.resolved == "1")
  local recoveredWave = assert(find(publish(), "key", encounter.Name, "clear"))
  assert(recoveredWave.clearSettled == "draining-wave" and recoveredWave.survivorSeat == "4"
    and recoveredWave.wave == "none" and recoveredWave.campaignOffer ~= interrupted.campaignOffer)

  local second = readyTargets[2]
  readyTargets[1].mode, readyTargets[2] = "damage", nil
  local pendingItsDamage = assert(find(publish(), "key", encounter.Name, "clear"))
  assert(pendingItsDamage.wave == "none" and pendingItsDamage.method == "damage" and pendingItsDamage.survivorSeat == "4")
  local another = { Name = encounter.Name, InProgress = true }
  room.Encounter, readyTargets[1].encounter = another, another
  publish()
  assert(not submit("different-unnumbered-encounter", 4, pendingItsDamage.campaignOffer))
  room.Encounter, readyTargets[1].encounter = encounter, encounter
  readyTargets[1].mode, readyTargets[2] = "kill", second
  encounter.Name, encounter.CurrentWaveNum = name, numbered
  readyTargets[1].wave, readyTargets[2].wave = numbered, numbered
end

do
  local numbered, generated, encounterType = encounter.CurrentWaveNum, encounter.Generated, encounter.EncounterType
  encounter.Generated, encounter.EncounterType = true, "Default"
  local sourceWave = assert(find(publish(), "key", encounter.Name, "clear"))
  assert(sourceWave.wave == tostring(numbered) and sourceWave.survivorSeat == "4")
  assert(submit("adjacent-wave-source", 4, sourceWave.campaignOffer))
  local workers = { id = clearId, state = "scheduled", total = 2, completed = 0,
    pending = 1, workerPending = 1, workerInFlight = 1, workerStarted = 1, workerReturned = 0, workerSettled = false }
  function game:KillAllReceipt() return workers end
  encounter.CurrentWaveNum = numbered + 1
  readyTargets[1].wave, readyTargets[2].wave = numbered + 1, numbered + 1
  readyTargets[1].survivorSeat, readyTargets[1].survivorActor = 3, 23
  rows = publish()
  for _, row in ipairs(rows) do assert(not row.campaignOffer or row.kind ~= "clear") end
  assert(find(rows, "campaignAck", "adjacent-wave-source").workerInFlight == "1")

  workers.pending, workers.workerPending, workers.workerInFlight = 0, 0, 0
  workers.workerReturned, workers.workerSettled, workers.completed = 1, true, 1
  workers.state, workers.reason = "failed", "stock_clear_attacker_changed"
  publish()
  local nextWave = assert(find(publish(), "key", encounter.Name, "clear"))
  assert(nextWave.clearPriorWave == "adjacent-wave-source" and nextWave.clearSettled == nil)
  assert(nextWave.wave == tostring(numbered + 1) and nextWave.survivorSeat == "3")
  local predecessor = assert(find(rows, "campaignAck", "adjacent-wave-source"))
  assert(predecessor.state == "accepted") -- The earlier receipt snapshot remains unchanged.
  assert(find(publish(), "campaignAck", "adjacent-wave-source").state == "failed")

  local replacement = { Name = encounter.Name, InProgress = true, Generated = true,
    EncounterType = "Default", CurrentWaveNum = numbered + 1 }
  room.Encounter, readyTargets[1].encounter, readyTargets[2].encounter = replacement, replacement, replacement
  assert(find(publish(), "key", encounter.Name, "clear").clearPriorWave == nil)
  room.Encounter, readyTargets[1].encounter, readyTargets[2].encounter = encounter, encounter, encounter
  encounter.CurrentWaveNum = numbered + 2
  readyTargets[1].wave, readyTargets[2].wave = numbered + 2, numbered + 2
  assert(find(publish(), "key", encounter.Name, "clear").clearPriorWave == nil)

  encounter.CurrentWaveNum = numbered + 1
  readyTargets[1].wave, readyTargets[2].wave = numbered + 1, numbered + 1
  local oldLoad = load
  load = { room = room, generation = 5, mapState = mapState, name = room.Name }
  g.SessionState.MapLoads = 5
  assert(find(publish(), "key", encounter.Name, "clear").clearPriorWave == nil)
  load, g.SessionState.MapLoads = oldLoad, 4
  encounter.CurrentWaveNum, encounter.Generated, encounter.EncounterType = numbered, generated, encounterType
  readyTargets[1].wave, readyTargets[2].wave = numbered, numbered
  readyTargets[1].survivorSeat, readyTargets[1].survivorActor = 4, 24
end

do
  local oldReceipt, oldNight = game.KillAllReceipt, game.NightStatus
  local first, second = readyTargets[1], readyTargets[2]
  local originalWave = encounter.CurrentWaveNum
  local function currentClear(method)
    for _, row in ipairs(publish()) do
      if row.kind == "clear" and row.campaignOffer and row.method == method then return row end
    end
  end

  for _, sample in ipairs({
    { id = "g47", started = 1, wave = 1 },
    { id = "g56", started = 8, wave = 1 },
    { id = "advanced-sustained", started = 8, wave = 2 },
    { id = "changed-sustained-night", started = 8, wave = 1, newNight = true },
    { id = "changed-sustained-table", started = 1, wave = 1, newTable = true },
    { id = "undrained-sustained", started = 8, wave = 1, undrained = true },
  }) do
    game.campaignActions.clearSettled = nil
    game.CampaignPrimaryDown = function() return false end
    game.PrimaryAlive = function() return true end
    first.survivorSeat, first.survivorActor = nil, nil
    first.mode, readyTargets[2] = "kill", second
    room.Encounter, first.encounter, second.encounter = encounter, encounter, encounter
    encounter.CurrentWaveNum, first.wave, second.wave = 1, 1, 1
    game.NightStatus = oldNight
    function game:CampaignEncounterTargets(_, lease, scopeOnly)
      if scopeOnly then
        if self:CampaignPrimaryDown() then return nil, "stock_clear_attacker_changed" end
        return {}
      end
      return readyTargets, nil, lease or { encounter = encounter, wave = encounter.CurrentWaveNum }
    end
    local sustained = assert(currentClear("encounter"))
    assert(sustained.wave == "1" and not sustained.survivorSeat and submit(sample.id, 4, sustained.campaignOffer))
    local worker = { id = clearId, state = "scheduled", total = sample.started, completed = 0, pending = 1,
      workerPending = 1, workerInFlight = 1, workerStarted = sample.started,
      workerReturned = sample.started - 1, workerSettled = false, deaths = 0, armorSteps = 0 }
    game.KillAllReceipt = function() return worker end
    game.CampaignPrimaryDown = function() return true end
    game.PrimaryAlive = function() return false end
    first.survivorSeat, first.survivorActor = 2, 22
    assert(not currentClear("kill"))
    assert(find(publish(), "campaignAck", sample.id).workerInFlight == "1")
    if sample.newNight then
      game.NightStatus = function()
        local night = oldNight()
        night.generation = night.generation + 1
        return night
      end
    elseif sample.newTable then
      local replacement = { Name = encounter.Name, InProgress = true, CurrentWaveNum = 1 }
      room.Encounter, first.encounter, second.encounter = replacement, replacement, replacement
    end
    encounter.CurrentWaveNum, first.wave, second.wave = sample.wave, sample.wave, sample.wave
    worker.pending, worker.state, worker.reason = 0, "failed", "stock_clear_attacker_changed"
    if not sample.undrained then
      worker.workerPending, worker.workerInFlight, worker.workerSettled = 0, 0, true
      worker.workerReturned, worker.completed, worker.deaths = sample.started, sample.started, sample.started
    end
    local ack = assert(find(publish(), "campaignAck", sample.id))
    assert(ack.state == "failed" and ack.reason == worker.reason and ack.method == "encounter" and ack.wave == "1")
    assert(ack.encounterCompleted == "false")
    local fresh = assert(currentClear("kill"))
    if sample.newNight or sample.newTable or sample.undrained then
      assert(fresh.clearSettled == nil and fresh.clearPriorWave == nil)
    else
      assert(ack.workerSettled == "true" and ack.lastWave == tostring(sample.wave))
      assert(fresh.clearSettled == sample.id and fresh.clearPriorWave == nil and fresh.survivorSeat == "2"
        and fresh.wave == ack.lastWave and fresh.campaignOffer ~= sustained.campaignOffer)
      first.mode, readyTargets[2] = "damage", nil
      local armored = assert(currentClear("damage"))
      assert(armored.clearSettled == sample.id and armored.campaignOffer ~= fresh.campaignOffer)
      assert(not submit("stale-" .. sample.id, 4, fresh.campaignOffer))
      assert(currentClear("damage").clearSettled == sample.id)
      if sample.id == "g47" then
        first.mode, readyTargets[2] = "kill", second
        local nextBatch = assert(currentClear("kill"))
        assert(submit("g47-next-batch", 4, nextBatch.campaignOffer))
        game.KillAllReceipt = function()
          return { id = clearId, pending = 0, state = "completed", total = 2, completed = 2 }
        end
        local after = publish()
        assert(find(after, "campaignAck", "g47-next-batch").state == "completed")
        assert(find(after, "campaignAck", sample.id).state == "failed" and not currentClear("kill").clearSettled)
      elseif sample.wave > 1 then
        encounter.Generated, encounter.EncounterType = true, "Default"
        encounter.CurrentWaveNum, first.wave = sample.wave + 1, sample.wave + 1
        local newer = assert(currentClear("damage"))
        assert(newer.clearPriorWave == sample.id and newer.clearSettled == nil)
        encounter.Generated, encounter.EncounterType = nil, nil
      end
    end
  end
  game.campaignActions.clearSettled = nil
  game.CampaignEncounterTargets, game.KillAllReceipt, game.NightStatus = nil, oldReceipt, oldNight
  room.Encounter, first.encounter, second.encounter = encounter, encounter, encounter
  encounter.CurrentWaveNum, first.wave, second.wave = originalWave, originalWave, originalWave
  first.mode, readyTargets[2] = "kill", second
  first.survivorSeat, first.survivorActor = 4, 24
  print("ok sustained attacker loss hands the drained native wave to the next surviving seat")
end

local survivorLease = { seat = 4, slot = session.slots[4], actor = { ObjectId = 24 }, range = 150,
  targets = { [secondLoot.ObjectId] = { object = secondLoot, handler = "UseLoot", zeroCosts = "Money/0" } },
  blocked = { [purchased.ObjectId] = { object = purchased, handler = "UseLoot", reason = "stock_resource_cost_paid" } } }
secondLoot.ResourceCosts = { Money = 0 }
secondLoot.GodLoot = true
local priorSubmit, priorLocation, priorDistance = game.SubmitInput, game.location, g.GetDistance
game.CampaignActorlessDownSeats = function() return "2/3" end
game.CampaignSurvivorUse = function(_, gen, seat, prior)
  assert(gen == 4 and (not seat or seat == 4) and (not prior or prior == survivorLease))
  return survivorLease
end
game.BindHero = function(_, seat) return seat == 4 and 24 or seat == 1 and 1 or nil end
g.LootObjects = {[secondLoot.ObjectId] = secondLoot}
g.MapState.RoomRequiredObjects = {[secondLoot.ObjectId] = secondLoot}
local guestX = 0
game.location = function(_, id) return id == 24 and guestX or 610, 0 end
g.GetDistance = function(args) return args.Id == 24 and math.abs(610 - guestX) or 500 end
function game:SubmitInput(_, seat, sample)
  assert(seat == 4 and sample.buttons == 0)
  guestX = guestX + 250 * sample.moveX
  return true
end
local guestUses = 0
function game:UseWhilePrimaryDown(seat, id, bound)
  assert(seat == 4 and id == secondLoot.ObjectId and bound == survivorLease and guestX == 500)
  guestUses = guestUses + 1
  return true
end
rows = publish()
local guestUse = assert(find(rows, "key", secondLoot.Name, "interact"))
assert(guestUse.mode == "survivorUse" and guestUse.survivorSeat == "4" and guestUse.survivorActor == "24")
assert(guestUse.zeroCosts == "Money/0" and guestUse.cost == nil)
assert(not guestUse.godLoot and not guestUse.requiredLootRetry)
local paidReason = assert(find(rows, "key", purchased.Name, "survivorBlocked"))
assert(paidReason.value == "stock_resource_cost_paid" and paidReason.id == tostring(purchased.ObjectId))
assert(find(rows, "campaignWorld", "1").downSeats == "2/3")
assert(submit("survivor-use", 4, guestUse.campaignOffer))
for i = 1, 6 do rows = publish() end
assert(guestUses == 1 and find(rows, "campaignAck", "survivor-use").dispatched == "false")
survivorLease.dispatched = true
g.UseLoot(secondLoot)
g.CurrentLootData = secondLoot
screen = { Name = "Dialog", ClipboardText = "PoseidonFirstPickUp", Source = secondLoot }
g.HasWaitUntil = function(name) return name == "NarrativeLineNextInput" end
local guestUseAck = assert(find(publish(), "campaignAck", "survivor-use"))
assert(guestUseAck.state == "completed" and guestUseAck.reason == "stock_presentation_observed")
assert(guestUseAck.dispatched == "true" and guestUseAck.pressed == "false" and guestUseAck.handlerObserved == "UseLoot")
assert(guestUseAck.sourceId == tostring(secondLoot.ObjectId) and guestUseAck.sourceName == secondLoot.Name)
assert(guestUseAck.zeroCosts == "Money/0" and secondLoot.ResourceCosts.Money == 0)
screen, inputAllowed = nil, true
game.CampaignPrimaryDown = function() return false end
game.PrimaryAlive = function() return true end
rows = publish()
assert(find(rows, "campaignWorld", "1").downSeats == "2/3" and find(rows, "campaignWorld", "1").primaryDown == "false")
local ordinaryPickup = assert(find(rows, "key", secondLoot.Name, "interact"))
assert(ordinaryPickup.mode == "use" and ordinaryPickup.required == "true" and ordinaryPickup.cost == "Money/0")
assert(ordinaryPickup.purpose == "godBoonPickup" and ordinaryPickup.godLoot == "true"
  and ordinaryPickup.useApproachRange == "120" and not ordinaryPickup.requiredLootRetry)
game.CampaignSurvivorUse, game.CampaignActorlessDownSeats, game.BindHero = nil, nil, nil
game.SubmitInput, game.location, g.GetDistance = priorSubmit, priorLocation, priorDistance
g.CurrentLootData, g.LootObjects, g.MapState.RoomRequiredObjects = nil, {}, {}

game.CampaignPrimaryDown = function() return false end
game.PrimaryAlive = function() return true end
local dora = { Name = "NPC_Dora_01", ObjectId = 566832, OnUsedFunctionName = "UseNPC",
  InteractOffsetY = 20, NextInteractLines = { Name = "DoraAboutTask01", InteractDistance = 230 } }
local otherNpc = { Name = "NPC_Dora_01", ObjectId = 566833, OnUsedFunctionName = "UseNPC",
  NextInteractLines = { Name = "DoraAboutTask01" } }
g.MapState.ActiveObstacles = {[dora.ObjectId] = dora, [otherNpc.ObjectId] = otherNpc}
g._worldTime = 0
local chat = assert(find(publish(), "id", "566832", "dialogue"))
assert(chat.optional == "true" and chat.targetX and chat.offsetY == "20" and chat.range == "230")
assert(submit("optional-dialogue", 4, chat.campaignOffer))
g._worldTime = 21
rows = publish()
local deferred = assert(find(rows, "campaignAck", "optional-dialogue"))
assert(deferred.state == "failed" and deferred.reason == "stock_target_unreachable")
assert(deferred.optional == "true" and deferred.pressed == "false"
  and deferred.dispatched == "false" and deferred.neutralized == "true")
rows = publish()
assert(not find(rows, "id", "566832", "dialogue") and find(rows, "id", "566833", "dialogue"))
load = { room = room, generation = 5, mapState = mapState, name = room.Name }
g.SessionState.MapLoads = 5
assert(find(publish(), "id", "566832", "dialogue"))

x, y, mapState.ActiveUseTarget = 0, 0, nil
game.BindHero = function(_, seat) return seat == 1 and hero.ObjectId or seat == 2 and 22 end
game.location = function(_, id)
  if id == hero.ObjectId then return x, y end
  if id == 22 then return x + 20, y + 6 end
  return 500, 0
end
local stockWalks, stockStops = 0, 0
g.Move = function(args)
  assert(args.Id == hero.ObjectId and args.DestinationId == otherNpc.ObjectId and args.AvoidUnits == true)
  stockWalks = stockWalks + 1
  x, y, mapState.ActiveUseTarget = 450, 0, otherNpc
end
g.Halt = function(args) assert(args.Id == hero.ObjectId); stockStops = stockStops + 1 end
function game:SubmitInput(_, _, input)
  if input.buttons == 16 then
    assert(stockStops == 1 and mapState.ActiveUseTarget == otherNpc)
    g.GameState.UseRecord[otherNpc.Name] = 1
  end
  return true
end
local walkingOffer = assert(find(publish(), "id", "566833", "dialogue"))
assert(walkingOffer.navigationRevision == "1")
assert(submit("use-stock-walk", 5, walkingOffer.campaignOffer))
for _ = 1, 55 do
  rows = publish()
  if find(rows, "campaignAck", "use-stock-walk").state ~= "accepted" then break end
end
local walkReceipt = assert(find(rows, "campaignAck", "use-stock-walk"))
assert(walkReceipt.state == "completed" and stockWalks == 1 and stockStops == 1)
assert(walkReceipt.nearActor == "22" and walkReceipt.nearDistance == "20" and walkReceipt.nearOffsetY == "6")
g.Move, g.Halt = nil, nil

screen = { Name = "GhostAdmin", KeepOpen = true, ActiveCategoryIndex = 1, NumCategories = 1,
  ItemCategories = {{Name = "Incantations"}}, NumItems = 3, ItemsPerPage = 5, ScrollOffset = 0,
  Components = {
    Category1 = { Id = 70, CategoryIndex = 1, OnPressedFunctionName = "GhostAdminSelectCategory" },
    Next = { Id = 71, OnPressedFunctionName = "GhostAdminNextCategory" },
    Previous = { Id = 72, OnPressedFunctionName = "GhostAdminPrevCategory" },
    Up = { Id = 73, OnPressedFunctionName = "GhostAdminScrollUp" },
    Down = { Id = 74, OnPressedFunctionName = "GhostAdminScrollDown" },
    Close = { Id = 75, OnPressedFunctionName = "CloseGhostAdminScreen" },
  },
}
inputAllowed = true
g.HasWaitUntil = function(name) return name == "ScreenInputGhostAdmin" end
rows = publish()
local menu = assert(find(rows, "campaignWorld", "1"))
assert(menu.menuReady == "true" and menu.menuCategory == "1" and menu.menuOffset == "0")
assert(menu.menuNumCategories == "1" and menu.menuNumItems == "3" and menu.menuMaxOffset == "0")
assert(find(rows, "key", "GhostAdmin", "close"))
for _, row in ipairs(rows) do assert(not row.campaignOffer or row.kind ~= "browse") end

screen.NumCategories, screen.NumItems, screen.ScrollOffset = 2, 12, 5
screen.ItemCategories[2] = { Name = "Cosmetics" }
screen.Components.Category2 = { Id = 76, CategoryIndex = 2, OnPressedFunctionName = "GhostAdminSelectCategory" }
rows = publish()
assert(find(rows, "campaignWorld", "1").menuInstance == menu.menuInstance)
assert(find(rows, "campaignWorld", "1").menuMaxOffset == "10")
assert(find(rows, "id", "76", "browse").targetCategory == "2")
assert(find(rows, "id", "71", "browse").targetCategory == "2")
assert(find(rows, "id", "72", "browse").targetCategory == "2")
assert(find(rows, "id", "73", "browse").targetOffset == "0")
local nextPage = assert(find(rows, "id", "74", "browse"))
assert(nextPage.targetOffset == "10")
screen.ScrollOffset = 10
assert(not submit("past-final-page", 5, nextPage.campaignOffer))
rows = publish()
assert(not find(rows, "id", "74", "browse") and find(rows, "id", "73", "browse"))
inputAllowed = false
rows = publish()
assert(find(rows, "campaignWorld", "1").menuReady == "false" and not find(rows, "id", "73", "browse"))

local shopSource = { ObjectId = 558210, Name = "WeaponShop", OnUsedFunctionName = "UseWeaponShop" }
local tool = { Id = 2000138, Index = 1, Data = { Name = "ToolPickaxe", Cost = { MetaCardPointsCommon = 1 } },
  OnPressedFunctionName = "HandleWeaponShopPurchase", OnMouseOverFunctionName = "MouseOverWeaponShopItem" }
screen = { Name = "WeaponShop", KeepOpen = true, ActiveCategoryIndex = 8,
  OpenedFrom = shopSource, Components = { PurchaseButton1 = tool } }
tool.Screen, inputAllowed, g.CurrentHubRoom = screen, true, room
g.MapState.ActiveObstacles = {[shopSource.ObjectId] = shopSource}
g.IsUseable = function(args) return args.Id ~= shopSource.ObjectId end
g.GameState.WeaponsUnlocked, g.CurrentRun.WeaponsUnlocked = {}, {}
local stockBalance, purchases, loops, reenables = 5, 0, 0, 0
g.GameState.LifetimeResourcesSpent = { MetaCardPointsCommon = 7 }
g.CurrentRun.ResourcesSpent = { MetaCardPointsCommon = 2 }
g.GetResourceAmount = function(key) return key == "MetaCardPointsCommon" and stockBalance or 0 end
local waiting, shopThread
g.HasWaitUntil = function(event) return event == "ScreenInputWeaponShop" and waiting end
g.HandleScreenInput = function(exact)
  assert(exact == screen)
  loops, waiting = loops + 1, true
  coroutine.yield()
end
g.thread = function(fn)
  shopThread = coroutine.create(fn)
  assert(coroutine.resume(shopThread))
end
g.UseableOn = function(args)
  assert(args.Id == shopSource.ObjectId)
  reenables = reenables + 1
end
g.MouseOverWeaponShopItem = function(exact)
  assert(exact == tool)
  screen.SelectedItem = tool
  screen.Components.ResourceIconBackingMetaCardPointsCommon = { Id = 2000567 }
end
g.CancelNotify = function(args) assert(args.Name == "ScreenInputWeaponShop") end
g.notifyExistingWaiters = function(event)
  assert(event == "ScreenInputWeaponShop" and g.NotifyResultsTable[event] == tool.Id)
  assert(screen.SelectedItem == tool and screen.Components.ResourceIconBackingMetaCardPointsCommon.Id == 2000567)
  purchases, stockBalance = purchases + 1, stockBalance - 1
  g.GameState.WeaponsUnlocked.ToolPickaxe, g.CurrentRun.WeaponsUnlocked.ToolPickaxe = true, true
  waiting, screen.KeepOpen = false, false
  assert(coroutine.resume(shopThread))
end
local legacy = { request = "legacy-craft", token = "old-tool", generation = "5", kind = "craft", key = "ToolPickaxe",
  state = "failed", reason = "[string \"WeaponShopLogic\"]:510: attempt to index field '?' (a nil value)" }
game.campaignActions.acks[#game.campaignActions.acks + 1] = legacy
publish()
rows = publish()
local repair = assert(find(rows, "key", "legacy-craft", "stockPreDebit"))
assert(repair.value == "restored" and repair.id == tostring(tool.Id) and repair.wallet == "5")
assert(repair.lifetimeSpent == "7" and repair.runSpent == "2" and loops == 1 and purchases == 0)
assert(find(rows, "campaignAck", "legacy-craft").state == "failed")
local craft = assert(find(rows, "key", "ToolPickaxe", "craft")).campaignOffer
assert(submit("focused-craft", 5, craft))
assert(purchases == 1 and stockBalance == 4 and reenables == 1 and loops == 1)

screen, inputAllowed, g.CurrentHubRoom = nil, true, nil
game.CampaignPrimaryDown = function() return true end
game.PrimaryAlive = function() return false end
survivorLease.dispatched = nil
survivorLease.targets = {[door.ObjectId] = { object = door, handler = "AttemptUseDoor" }}
game.CampaignSurvivorUse = function(_, gen)
  if gen == 5 and inputAllowed then return survivorLease end
end
g.MapState.OfferedExitDoors = {[door.ObjectId] = door}
g.GetDistance = function(args)
  assert(args.Id == 24 and args.DestinationId == door.ObjectId)
  return 140
end
function game:SubmitInput(_, seat, sample)
  assert(seat == 4 and sample.moveX == 0 and sample.moveY == 0 and sample.buttons == 0)
  return true
end
local guestDoorUses = 0
g.AttemptUseDoor = function(target)
  assert(target == door and survivorLease.dispatched)
  guestDoorUses, inputAllowed = guestDoorUses + 1, false
end
function game:UseWhilePrimaryDown(seat, id, bound)
  assert(seat == 4 and id == door.ObjectId and bound == survivorLease)
  assert(not game.primaryDown.usePending)
  bound.dispatched = true
  g.AttemptUseDoor(door, {})
  return true
end
local down = { session = session, run = g.CurrentRun, hero = hero, usePending = secondLoot }
game.primaryDown = down
rows = publish()
local premature = find(rows, "key", door.Room.Name, "exit")
assert(not premature or not premature.campaignOffer, "a stock pickup worker still holds survivor Use")
local pendingUse = assert(find(rows, "key", "survivorUse", "blocked"))
assert(pendingUse.value == "stock_survivor_use_pending" and pendingUse.id == tostring(secondLoot.ObjectId))
down.usePending = nil
local guestDoor = assert(find(publish(), "key", door.Room.Name, "exit"))
assert(guestDoor.destinationMode == "assigned" and guestDoor.destination == door.Room.Name)
assert(submit("survivor-exit", 5, guestDoor.campaignOffer))
publish()
down.usePending = secondLoot
local waitingDoor = assert(find(publish(), "campaignAck", "survivor-exit"))
assert(guestDoorUses == 0 and waitingDoor.state == "accepted" and waitingDoor.dispatched == "false")
assert(waitingDoor.blockedReason == "stock_survivor_use_pending")
down.usePending = nil
publish()
local guestLeaving = assert(find(publish(), "campaignAck", "survivor-exit"))
assert(guestDoorUses == 1 and guestLeaving.state == "accepted" and guestLeaving.dispatched == "true")
room = { Name = door.Room.Name, RoomSetName = "F", ActiveEncounters = {}, Kills = {} }
g.CurrentRun.CurrentRoom, g.SessionState.MapLoads = room, 6
load = { room = room, generation = 6, mapState = mapState, name = room.Name }
local guestArrival = assert(find(publish(), "campaignAck", "survivor-exit"))
assert(guestArrival.state == "completed" and guestArrival.reason == "stock_exit_arrival_observed")
assert(guestArrival.destination == room.Name and guestArrival.arrivedGeneration == "6" and guestArrival.arrivedNight == "2")
assert(guestArrival.sourceId == tostring(door.ObjectId) and guestArrival.sourceName == door.Name)
assert(guestArrival.handlerObserved == "AttemptUseDoor" and guestArrival.pressed == "false" and guestDoorUses == 1)

local function testSurvivorReward(needsDirect)
  local drop = { Name = "MetaCurrencyDrop", ObjectId = 2000126, OnUsedFunctionName = "UseConsumableItem",
    AddResources = { MetaCurrency = 50 }, ResourceCosts = { Money = 0 }, CanDuplicate = true, ManualRecordUse = true }
  local savedEncounter, savedTargets = room.Encounter, survivorLease.targets
  local savedWallet, savedExistence, savedUseable = g.GetResourceAmount, g.IdExists, g.IsUseable
  local savedMove, savedHalt, savedHandler = g.Move, g.Halt, g.UseConsumableItem
  local savedKillTargets, savedBind = game.CampaignKillTargets, game.BindHero
  local savedThread, savedDown, savedHP = g.thread, game.primaryDown, hero.Health
  local savedBlocked, savedLocation = g.IsLocationBlocked, game.location
  local amount, removed, moved, halted, presses = 100, false, 0, 0, 0
  local stockWorker
  local suffix = needsDirect and "-direct" or ""
  room.Encounter = { Name = "GeneratedF", Completed = true, CurrentWaveNum = 3 }
  game.campaignActions.survivorPickupRecovery = nil
  game.CampaignKillTargets = nil
  game.BindHero = function(_, seat) return seat == 4 and survivorLease.actor.ObjectId or seat == 1 and hero.ObjectId end
  game.primaryDown = { session = session, run = g.CurrentRun, hero = hero, room = room, generation = 6, mapState = mapState }
  g.thread = function(fn) stockWorker = fn end
  hero.Health = 0
  inputAllowed, g._worldTime, survivorLease.dispatched = true, 0, nil
  g.MapState.RoomRequiredObjects = { [drop.ObjectId] = drop }
  survivorLease.targets = { [drop.ObjectId] = { object = drop, handler = drop.OnUsedFunctionName, zeroCosts = "Money/0" } }
  game.CampaignSurvivorUse = function(_, gen, seat)
    if gen == 6 and (not seat or seat == 4) then return survivorLease end
  end
  g.GetDistance = function() return (moved == 0 or needsDirect) and 1227 or 140 end
  g.IsLocationBlocked = function() return true end
  game.location = function(_, id) return id * 10, 0 end
  g.GetResourceAmount = function(key) return key == "MetaCurrency" and amount or 0 end
  g.IdExists = function(args) return args.Id ~= drop.ObjectId or not removed end
  g.IsUseable = g.IdExists
  g.Move = function(args)
    assert(args.Id == survivorLease.actor.ObjectId and args.DestinationId == drop.ObjectId and args.AvoidUnits)
    moved = moved + 1
  end
  g.Halt = function(args)
    assert(args.Id == survivorLease.actor.ObjectId)
    halted = halted + 1
  end
  game.campaignNativeObservers.wrappers.UseConsumableItem = nil
  g.UseConsumableItem = function(source, _, actor)
    assert(source == drop and actor == survivorLease.actor and moved == 1 and halted == 1)
    amount, removed = amount + drop.AddResources.MetaCurrency, true
    g.MapState.RoomRequiredObjects[drop.ObjectId] = nil
    survivorLease.targets = {}
  end
  function game:UseWhilePrimaryDown(seat, id, lease)
    assert(seat == 4 and id == drop.ObjectId and lease == survivorLease)
    presses, lease.dispatched = presses + 1, true
    g.UseConsumableItem(drop, {}, lease.actor)
    return true
  end
  local function findOffer()
    for _, row in ipairs(publish()) do
      if row.campaignOffer and row.id == tostring(drop.ObjectId) then return row end
    end
  end
  local original = assert(findOffer())
  local failedAxis, walkRequest = "reward-stalled" .. suffix, "reward-stock-walk" .. suffix
  assert(not original.requiredUseRetryFor and submit(failedAxis, 6, original.campaignOffer))
  g._worldTime = 21
  local failedRows = publish()
  local failedWorld = assert(find(failedRows, "campaignWorld", "1"))
  assert(failedWorld.hostiles == "0")
  local failure = assert(find(failedRows, "campaignAck", failedAxis))
  assert(failure.reason == "stock_target_unreachable" and failure.dispatched == "false" and failure.pressed == "false")
  local retry = assert(findOffer())
  assert(retry.campaignOffer ~= original.campaignOffer and retry.requiredUseRetryFor == failedAxis)
  assert(retry.survivorNavigation == "stock_walk" and retry.resource == "MetaCurrency" and retry.grantAmount == "50")
  assert(submit(walkRequest, 6, retry.campaignOffer))
  for _ = 1, 4 do publish() end
  local command = walkRequest
  if needsDirect then
    g._worldTime = 42
    local failure = assert(find(publish(), "campaignAck", walkRequest))
    assert(failure.reason == "stock_target_unreachable" and failure.dispatched == "false", tostring(failure.reason))
    assert(failure.distance == "1227" and failure.startDistance == "1227" and presses == 0)
    retry = assert(findOffer())
    assert(retry.requiredUseRoot == failedAxis and retry.requiredUseRetryFor == walkRequest
      and retry.survivorNavigation == "stock_use")
    command = "reward-stock-use-direct"
    assert(submit(command, 6, retry.campaignOffer))
    local waiting = assert(find(publish(), "campaignAck", command))
    assert(not removed and waiting.workerPending == "1" and waiting.dispatched == "false")
    assert(not submit("parallel-reward-use", 6, retry.campaignOffer))
    stockWorker()
  end
  local ack = assert(find(publish(), "campaignAck", command))
  assert(ack.reason == "stock_required_use_observed" and ack.dispatched == "true" and ack.pressed == "false",
    tostring(ack.state) .. " " .. tostring(ack.reason))
  if needsDirect then
    assert(ack.requiredUseRoot == failedAxis and ack.requiredUseRetryFor == walkRequest and ack.survivorNavigation == "stock_use")
    assert(ack.workerStarted == "1" and ack.workerReturned == "1" and ack.workerSettled == "true")
  else
    assert(ack.requiredUseRetryFor == failedAxis and ack.survivorNavigation == "stock_walk")
  end
  assert(ack.sourceId == tostring(drop.ObjectId) and ack.sourceName == drop.Name and ack.handlerObserved == "UseConsumableItem")
  assert(ack.resourceBefore == "100" and ack.resourceAfter == "150" and ack.resourceDelta == "50" and ack.requiredRemoved == "true")
  assert(moved == 1 and halted == 1 and presses == (needsDirect and 0 or 1) and not findOffer())
  assert(not submit("reward-replay" .. suffix, 6, retry.campaignOffer))
  if needsDirect then
    local from, fromLoad, oldDoors = room, load, g.MapState.OfferedExitDoors
    local oldExit, oldLeave, oldReady, oldSpecial = g.AttemptUseDoor, g.LeaveRoom, g.CheckRoomExitsReady, g.CheckSpecialDoorRequirement
    local event = { FunctionName = "AttemptUseDoor", Args = {} }
    local doors = {}
    for _, id in ipairs({593700, 593702}) do
      local object = { ObjectId = id, Name = "ErebusExitDoor", ReadyToUse = true, Room = { Name = "F_PreBoss01" }, OnUseEvents = {event} }
      doors[id] = object
      survivorLease.targets[id] = { object = object, handler = "AttemptUseDoor" }
    end
    g.MapState.OfferedExitDoors = doors
    g.CheckRoomExitsReady = function(active) return active == from end
    g.CheckSpecialDoorRequirement = function() return nil end
    g.GetDistance = function() return 1557 end
    survivorLease.dispatched = nil
    local usedDoor
    g.AttemptUseDoor = function(object, args)
      assert(object == doors[593702] and args == event.Args and game.primaryDown.usePending == object)
      assert(not usedDoor)
      usedDoor = object
      g.LeaveRoom(g.CurrentRun, object)
    end
    g.LeaveRoom = function(run, object)
      assert(run.CurrentRoom == from and object == usedDoor)
      from.Leaving = true
    end
    game.campaignNativeObservers.wrappers.AttemptUseDoor = nil
    game.campaignNativeObservers.wrappers.LeaveRoom = nil
    local function doorOffer(id)
      for _, row in ipairs(publish()) do
        if row.campaignOffer and row.id == tostring(id) then return row end
      end
    end
    local first = assert(doorOffer(593700))
    assert(not first.survivorExitRetryFor and submit("original-door-approach", 6, first.campaignOffer))
    g._worldTime = g._worldTime + 21
    local stalled = assert(find(publish(), "campaignAck", "original-door-approach"))
    assert(stalled.reason == "stock_target_unreachable" and stalled.dispatched == "false" and not usedDoor)
    local nextDoor = assert(doorOffer(593702))
    assert(nextDoor.survivorExitRetryFor == "original-door-approach" and nextDoor.survivorNavigation == "stock_exit")
    assert(submit("original-door-stock-exit", 6, nextDoor.campaignOffer))
    local queued = assert(find(publish(), "campaignAck", "original-door-stock-exit"))
    assert(queued.state == "accepted" and queued.dispatched == "false" and not usedDoor)
    stockWorker()
    local departed = assert(find(publish(), "campaignAck", "original-door-stock-exit"))
    assert(departed.state == "accepted" and departed.dispatched == "true" and departed.departureObserved == "true",
      table.concat({departed.state, departed.reason or "-", departed.dispatched or "-", departed.departureObserved or "-",
        tostring(usedDoor ~= nil), departed.handlerObserved or "-"}, "/"))
    room = { Name = "F_PreBoss01", RoomSetName = "F", ActiveEncounters = {}, Kills = {} }
    g.CurrentRun.CurrentRoom, g.SessionState.MapLoads = room, 7
    load = { room = room, generation = 7, mapState = mapState, name = room.Name }
    local arrival = assert(find(publish(), "campaignAck", "original-door-stock-exit"))
    assert(arrival.reason == "stock_exit_arrival_observed" and arrival.pressed == "false")
    assert(arrival.arrivedGeneration == "7" and arrival.destination == room.Name and arrival.sourceId == "593702")
    assert(arrival.handlerObserved == "AttemptUseDoor" and arrival.survivorExitRetryFor == "original-door-approach")
    assert(not submit("original-door-repeated", 6, nextDoor.campaignOffer) and moved == 1)
    room, load, from.Leaving = from, fromLoad, nil
    g.CurrentRun.CurrentRoom, g.SessionState.MapLoads = room, 6
    g.MapState.OfferedExitDoors = oldDoors
    g.AttemptUseDoor, g.LeaveRoom, g.CheckRoomExitsReady, g.CheckSpecialDoorRequirement = oldExit, oldLeave, oldReady, oldSpecial
    game.campaignNativeObservers.wrappers.AttemptUseDoor, game.campaignNativeObservers.wrappers.LeaveRoom = nil, nil
  end
  room.Encounter, survivorLease.targets = savedEncounter, savedTargets
  game.CampaignKillTargets, game.BindHero = savedKillTargets, savedBind
  g.GetResourceAmount, g.IdExists, g.IsUseable = savedWallet, savedExistence, savedUseable
  g.Move, g.Halt, g.UseConsumableItem = savedMove, savedHalt, savedHandler
  g.thread, game.primaryDown, hero.Health = savedThread, savedDown, savedHP
  g.IsLocationBlocked, game.location = savedBlocked, savedLocation
  game.campaignNativeObservers.wrappers.UseConsumableItem = nil
end
testSurvivorReward(false)
testSurvivorReward(true)

inputAllowed, g.CurrentHubRoom, game.primaryDown = true, nil, nil
game.CampaignPrimaryDown, game.CampaignSurvivorUse = nil, nil
game.PrimaryAlive = function() return true end
local mine = { Name = "PickaxePoint", ObjectId = 558089, ResourceName = "OreFSilver", Health = 3,
  OnUsedFunctionName = "UsePickaxePoint" }
g.MapState.OfferedExitDoors, g.MapState.ActiveObstacles = {}, {[mine.ObjectId] = mine}
mapState.ActiveUseTarget = mine
g.GetDistance = function() return 40 end
g.HasAccessToTool = function(name) return name == "ToolPickaxe" end
local ore, mineCalls, stockCooldown = 0, 0, true
g.PickaxePointData = { WeightedOptions = {{ ResourceName = mine.ResourceName }} }
g.GetResourceAmount = function(key) return key == mine.ResourceName and ore or 0 end
g.CheckCooldownNoTrigger = function(name, seconds, unmodified)
  assert(name == "UsePickaxePoint" and seconds == 0.75 and unmodified)
  return stockCooldown
end
local function stockUsePickaxePoint(source)
  assert(source == mine)
  mineCalls, inputAllowed = mineCalls + 1, false
end
g.UsePickaxePoint = stockUsePickaxePoint
function game:SubmitInput(_, seat, sample)
  assert(seat == 1)
  if sample.buttons == 16 then g.UsePickaxePoint(mine) end
  return true
end
rows = publish()
local rock = assert(find(rows, "key", "PickaxePoint", "interact"))
assert(rock.resource == mine.ResourceName and rock.nodeHealth == "3")
assert(find(rows, "key", mine.ResourceName, "resource").value == "0")
local miningWrapper = g.UsePickaxePoint
Campaign = dofile("tools/stages/campaign-actions.lua")
publish()
assert(g.UsePickaxePoint == miningWrapper)
assert(submit("mine-swing", 6, rock.campaignOffer))
publish()
publish()
mine.Health, stockCooldown = 2, false
rows = publish()
assert(find(rows, "campaignAck", "mine-swing").state == "accepted" and mineCalls == 1)
ore, inputAllowed = 1, true
rows = publish()
local mined = assert(find(rows, "campaignAck", "mine-swing"))
assert(mined.state == "completed" and mined.reason == "stock_pickaxe_observed" and mined.handlerObserved == "UsePickaxePoint")
assert(mined.nodeHealthBefore == "3" and mined.nodeHealthAfter == "2" and mined.resourceBefore == "0" and mined.resourceAfter == "1")
for _, row in ipairs(rows) do assert(not row.campaignOffer or row.key ~= "PickaxePoint") end
stockCooldown = true
local nextSwing = assert(find(publish(), "key", "PickaxePoint", "interact"))
assert(nextSwing.nodeHealth == "2" and nextSwing.campaignOffer ~= rock.campaignOffer)
assert(not submit("mine-replay", 6, rock.campaignOffer) and mineCalls == 1)

-- Simulate adoption in the already-running world, with a retained legacy
-- wrapper and an exact native first swing whose old receipt timed out.
local legacyState, obsoleteObservations = game.campaignActions, 0
local legacySwing = { request = "legacy-swing", generation = "6", token = "old-node", state = "failed",
  reason = "stock_pickaxe_result_unconfirmed", pressed = true, retryable = false, kind = "interact", key = mine.Name }
legacyState.acks[#legacyState.acks + 1] = legacySwing
legacyState.requests[legacySwing.request], legacyState.miningFenced[mine] = legacySwing, true
g.UsePickaxePoint = function(source)
  if legacyState.pending then obsoleteObservations = obsoleteObservations + 1 end
  return stockUsePickaxePoint(source)
end
legacyState.useHooks, game.campaignNativeObservers = { UsePickaxePoint = g.UsePickaxePoint }, nil
mine.MaxHealth, inputAllowed = 3, false
room.UseRecord, room.ObjectStates = { [mine.Name] = 1 }, {[mine.ObjectId] = { Health = 3 }}
rows = publish()
assert(game.campaignActions ~= legacyState)
local beforeRead = assert(find(rows, "key", tostring(mine.ObjectId), "nodeHealth"))
assert(beforeRead.value == "2" and beforeRead.recordedHealth == "3" and beforeRead.swingSettled == "false")
assert(beforeRead.resource == mine.ResourceName and beforeRead.generation == "6" and beforeRead.map == room.Name)
inputAllowed = true
rows = publish()
for _, row in ipairs(rows) do assert(not row.campaignOffer or row.key ~= mine.Name) end
room.ObjectStates[mine.ObjectId].Health = 2
rows = publish()
local afterRead = assert(find(rows, "key", tostring(mine.ObjectId), "nodeHealth"))
assert(afterRead.value == "2" and afterRead.recordedHealth == "2" and afterRead.swingSettled == "true")
assert(find(rows, "campaignAck", "legacy-swing").state == "failed" and not submit("legacy-swing", 6, "old-node"))
local reopened = assert(find(rows, "key", mine.Name, "interact"))
assert(reopened.campaignOffer ~= nextSwing.campaignOffer and reopened.nodeHealth == "2" and mineCalls == 1)
miningWrapper = g.UsePickaxePoint
Campaign = dofile("tools/stages/campaign-actions.lua")
publish()
assert(g.UsePickaxePoint == miningWrapper)
assert(submit("next-real-swing", 6, reopened.campaignOffer))
publish()
publish()
assert(mineCalls == 2 and obsoleteObservations == 0)
mine.Health, ore, inputAllowed = 1, 2, true
room.ObjectStates[mine.ObjectId].Health = 1
rows = publish()
assert(find(rows, "campaignAck", "next-real-swing").reason == "stock_pickaxe_observed")
assert(find(rows, "campaignAck", "legacy-swing").reason == "stock_pickaxe_result_unconfirmed")

local function testRequiredPresentation()
  local ash = { Name = "MetaCardPointsCommonDrop", ObjectId = 2000097, OnUsedFunctionName = "UseConsumableItem",
    ResourceCosts = { Money = 0 }, AddResources = { MetaCardPointsCommon = 5 } }
  g.MapState.ActiveObstacles, g.MapState.RoomRequiredObjects = {}, {}
  local function offerRequired(target)
    g.MapState.ActiveObstacles[target.ObjectId] = target
    g.MapState.RoomRequiredObjects[target.ObjectId] = target
    mapState.ActiveUseTarget = target
  end
  offerRequired(ash)
  g.HasResources = function() return true end
  local ashUsed, neutralSamples = 0, 0
  g.UseConsumableItem = function(target)
    assert(target == ash and target.ResourceCosts.Money == 0)
    ashUsed = ashUsed + 1
    g.MapState.ActiveObstacles[target.ObjectId], g.MapState.RoomRequiredObjects[target.ObjectId] = nil, nil
    g.GameState.UseRecord[target.Name] = (g.GameState.UseRecord[target.Name] or 0) + 1
  end
  function game:SubmitInput(_, seat, sample)
    assert(seat == 1 and sample.moveX == 0 and sample.moveY == 0)
    if sample.buttons == 16 then
      assert(inputAllowed and not screen)
      local target = mapState.ActiveUseTarget
      g[target.OnUsedFunctionName](target)
    else
      assert(sample.buttons == 0)
      neutralSamples = neutralSamples + 1
    end
    return true
  end
  local ashOffer = assert(find(publish(), "key", ash.Name, "interact"))
  assert(ashOffer.required == "true" and ashOffer.cost == "Money/0")
  g._worldTime = 200
  assert(submit("pause-required", 6, ashOffer.campaignOffer))
  publish()
  inputAllowed, mapState.ActiveUseTarget, g._worldTime = false, nil, 201
  for i = 1, 3 do rows = publish() end
  assert(find(rows, "campaignAck", "pause-required").state == "accepted" and ashUsed == 0 and neutralSamples == 2)
  inputAllowed, mapState.ActiveUseTarget, g._worldTime = true, ash, 225
  publish()
  assert(ashUsed == 0 and neutralSamples == 3)
  publish()
  rows = publish()
  local ashAck = assert(find(rows, "campaignAck", "pause-required"))
  assert(ashAck.token == ashOffer.campaignOffer and ashAck.state == "completed" and ashUsed == 1)

  offerRequired(ash)
  local expireOffer = assert(find(publish(), "key", ash.Name, "interact"))
  assert(submit("wait-expired", 6, expireOffer.campaignOffer))
  publish()
  inputAllowed = false
  for i = 1, 241 do rows = publish() end
  local expireAck = assert(find(rows, "campaignAck", "wait-expired"))
  assert(expireAck.state == "rejected" and expireAck.reason == "action_scope_changed" and expireAck.interrupted == "true")
  assert(expireAck.dispatched == "false" and expireAck.pressed == "false" and expireAck.neutralized == "true")
  assert(expireAck.quotedId == tostring(ash.ObjectId) and expireAck.quotedHandler == "UseConsumableItem" and ashUsed == 1)
  inputAllowed = true
  local changedOffer = assert(find(publish(), "key", ash.Name, "interact"))
  assert(changedOffer.campaignOffer ~= expireOffer.campaignOffer and submit("cost-changed-in-pause", 6, changedOffer.campaignOffer))
  publish()
  inputAllowed = false
  publish()
  ash.ResourceCosts.Money, inputAllowed = 1, true
  rows = publish()
  local paidAfterPause = assert(find(rows, "campaignAck", "cost-changed-in-pause"))
  assert(paidAfterPause.state == "rejected" and paidAfterPause.interrupted == nil and ashUsed == 1)

  local artemis = { Name = "NPC_Artemis_Field_01", ObjectId = 1000098, OnUsedFunctionName = "UseLoot",
    GenusName = "NPC_Artemis_01" }
  expectedLoot = artemis
  g.LootObjects = {}
  offerRequired(artemis)
  local artemisOffer = assert(find(publish(), "key", artemis.Name, "interact"))
  assert(artemisOffer.object == artemis.Name and submit("artemis-npc-pickup", 6, artemisOffer.campaignOffer))
  publish()
  publish()
  g.CurrentLootData, screen = artemis, { Name = "Dialog", Source = artemis, ClipboardText = "ArtemisFirstMeeting" }
  g.HasWaitUntil = function(name) return name == "NarrativeLineNextInput" end
  rows = publish()
  local artemisAck = assert(find(rows, "campaignAck", "artemis-npc-pickup"))
  assert(artemisAck.state == "completed" and artemisAck.reason == "stock_presentation_observed")
  assert(artemisAck.sourceId == tostring(artemis.ObjectId) and artemisAck.sourceName == artemis.Name)
end
testRequiredPresentation()

local function testGuardianPresentations(scope)
  local campaignConfig = config
  local offerField, ackField, worldField = scope .. "Offer", scope .. "Ack", scope .. "World"
  local function submit(request, generation, token)
    return Campaign.submit(game, scope, { "env", scope, request, tostring(generation), token })
  end
  local pendingWorkers, target, notified
  local waiters = {}
  g.HasWaitUntil = function(event) return waiters[event] == true end
  g.CancelNotify = function(args) assert(waiters[args.Name]) end
  g.notifyExistingWaiters = function(event)
    assert(waiters[event])
    waiters[event], notified = false, g.NotifyResultsTable[event]
  end
  g.DisplayTextLine = function() end
  for _, name in ipairs({"DisplayTextLine", "OpenTraitTrayScreen", "CloseRunClearScreen"}) do
    game.campaignNativeObservers.wrappers[name] = nil
  end
  g.OpenTraitTrayScreen = function()
    local tray = { Name = "TraitTrayScreen", KeepOpen = true, IgnoreOtherScreenInput = false }
    g.ActiveScreens.TraitTrayScreen = tray
    screen = tray
    return tray
  end
  g.CloseRunClearScreen = function(exact, button)
    assert(exact == g.ActiveScreens.RunClear and button == exact.Components.CloseButton)
    g.ActiveScreens.TraitTrayScreen.KeepOpen = false
    g.ActiveScreens.TraitTrayScreen = nil
    exact.KeepOpen = false
  end
  game.CampaignKillTargets = function() return {target}, nil, {}, 1 end
  game.KillAll = function(_, _, targets)
    assert(#targets == 1 and targets[1] == target)
    pendingWorkers = { id = 30, pending = 1, workerPending = 1, workerInFlight = 1,
      workerStarted = 1, workerReturned = 0, total = 1, completed = 0 }
    return 30
  end
  game.KillAllReceipt = function() return pendingWorkers end
  game.CampaignPrimaryDown = function() return false end
  game.PrimaryAlive = function() return true end

  local function begin(map, name, boss, request)
    screen, inputAllowed, notified, g.PlayingTextLines = nil, true, nil, nil
    g.ActiveScreens, g.ActiveEnemies, g.MapState.RoomRequiredObjects = {}, {}, {}
    g.MapState.ActiveObstacles, mapState.ActiveUseTarget = {}, nil
    room.Name, load.name = map, map
    room.Encounter, g.CurrentRun.CurrentRoom = encounter, room
    encounter.Name, encounter.InProgress, encounter.Completed, encounter.EncounterType = name, true, false, "Boss"
    if scope == "guardian" then
      config = guardianConfig(boss, map, name)
      room.H2TGuardianVariant = nil
      local world = assert(find(publish(), worldField, "1"))
      assert(world.map == map and world.encounter == name and world.scoped == "false",
        table.concat({world.map or "nil", world.encounter or "nil", world.scoped or "nil"}, "/"))
      assert(not find(publish(), "key", name, "clear"))
      room.H2TGuardianVariant = boss
    end
    local unit = { Name = boss, ObjectId = 69, IsBoss = true, Health = 1 }
    target = { id = 69, unit = unit, encounter = encounter, mode = "damage", wave = 1 }
    local clear = assert(find(publish(), "key", name, "clear"))
    if scope == "guardian" then
      assert(not Campaign.submit(game, "campaign", { "env", "campaign", "wrong-scope", tostring(load.generation), clear[offerField] }))
      assert(not submit("wrong-gen-" .. boss, load.generation - 1, clear[offerField]))
      assert(not find(publish(), "campaignWorld", "1"))
    end
    assert(clear.targetId == "69" and submit(request, load.generation, clear[offerField]))
    unit.Health, unit.IsDead = 0, true
    return unit
  end

  local function returnWorker()
    pendingWorkers.pending, pendingWorkers.workerPending, pendingWorkers.workerInFlight = 0, 0, 0
    pendingWorkers.workerReturned, pendingWorkers.completed = 1, 1
    pendingWorkers.workerSettled, pendingWorkers.state = true, "completed"
  end

  local hecate = begin("F_Boss01", "BossHecate01", "Hecate", "guardian-hecate")
  local event = "NarrativeLineNextInput"
  screen = { Name = "Dialog", ClipboardText = "HecateBossOutro01" }
  g.ActiveScreens.Dialog, waiters[event] = screen, true
  g.DisplayTextLine(screen, { Name = "Hecate", ObjectId = 69 }, {})
  assert(not find(publish(), "key", "HecateBossOutro01", "advance"))
  g.DisplayTextLine(screen, hecate, {})
  local firstLine = assert(find(publish(), "key", "HecateBossOutro01", "advance"))
  assert(firstLine.parentRequest == "guardian-hecate" and firstLine.sourceId == "69" and firstLine.line)
  assert(submit("guardian-line-one", load.generation, firstLine[offerField]) and notified == "ContinueText")
  rows = publish()
  assert(find(rows, ackField, "guardian-hecate").state == "accepted")
  assert(find(rows, ackField, "guardian-line-one").state == "accepted")
  assert(not submit("guardian-repeated-line", load.generation, firstLine[offerField]))
  g.DisplayTextLine(screen, hecate, {})
  waiters[event] = true
  rows = publish()
  local advanced = assert(find(rows, ackField, "guardian-line-one"))
  assert(advanced.reason == "stock_dialogue_advanced" and tonumber(advanced.observedLine) > tonumber(firstLine.line))
  assert(advanced.observedGeneration == tostring(load.generation) and advanced.observedMap == "F_Boss01")
  local nextLine = assert(find(publish(), "key", "HecateBossOutro01", "advance"))
  assert(nextLine[offerField] ~= firstLine[offerField] and nextLine.screenInstance == firstLine.screenInstance)
  assert(submit("guardian-line-two", load.generation, nextLine[offerField]))
  screen, g.ActiveScreens.Dialog = nil, nil
  rows = publish()
  assert(find(rows, ackField, "guardian-line-two").screenClosed == "true")
  assert(find(rows, ackField, "guardian-hecate").state == "accepted")
  returnWorker()
  local returned = assert(find(publish(), ackField, "guardian-hecate"))
  assert(returned.reason == "stock_clear_returned" and returned.workerReturned == "1")
  assert(not returned.guardianParent and not returned.guardianActor and not returned.targetId)

  for wave, name in ipairs({"HecateSpawns01", "HecateSpawns02"}) do
    local child = { Name = name }
    local unit = { Name = "Mage2", ObjectId = 70, Health = 10 }
    local method = wave == 1 and "kill" or "damage"
    local owner = { Name = hecate.Name, ObjectId = hecate.ObjectId, SpawnedEncounter = child }
    target = { id = unit.ObjectId, unit = unit, encounter = child, mode = method, wave = wave,
      guardianOwner = owner, guardianActor = owner.ObjectId, guardianParent = encounter }
    local quote = assert(find(publish(), "key", name, "clear"))
    assert(quote.guardianParent == "BossHecate01" and quote.guardianActor == "69")
    assert(quote.method == method and quote.wave == tostring(wave))
    if method == "damage" then assert(quote.targetId == "70" and quote.targetName == "Mage2") end
    local stale = "stale-" .. name
    target.guardianOwner = { Name = owner.Name, ObjectId = owner.ObjectId, SpawnedEncounter = child }
    assert(not submit(stale, load.generation, quote[offerField]))
    local rejected = assert(find(publish(), ackField, stale))
    assert(rejected.guardianParent == quote.guardianParent and rejected.guardianActor == quote.guardianActor)
    assert(rejected.key == name and rejected.quotedWave == quote.wave and rejected.quotedMethod == method)
    assert(rejected.quotedId == quote.targetId and rejected.reason == "offer_stale_or_unavailable")
    assert(rejected.workerStarted == "0" and rejected.dispatched == "false")
    quote = assert(find(publish(), "key", name, "clear"))
    assert(submit(name, load.generation, quote[offerField]))
    returnWorker()
    local cleared = assert(find(publish(), ackField, name))
    assert(cleared.reason == "stock_clear_returned" and cleared.key == name)
    assert(cleared.guardianParent == quote.guardianParent and cleared.guardianActor == quote.guardianActor)
    assert(cleared.method == method and cleared.wave == quote.wave)
    assert(cleared.targetId == quote.targetId and cleared.targetName == quote.targetName)
    assert(cleared.workerStarted == "1" and cleared.workerReturned == "1" and cleared.workerSettled == "true")
  end

  begin("I_Boss01", "BossChronos01", "Chronos", "guardian-chronos")
  local button = { Id = 179, OnPressedFunctionName = "CloseRunClearScreen" }
  local runClear = { Name = "RunClear", Components = { CloseButton = button }, KeepOpen = true }
  g.ActiveScreens.RunClear, waiters.ScreenInputRunClear, waiters.ScreenInputTraitTrayScreen = runClear, true, true
  g.OpenTraitTrayScreen({})
  assert(not find(publish(), "key", "RunClear", "close"))
  g.OpenTraitTrayScreen({ SkipInputHandlers = true, AutoPin = true, HideCloseButton = true, HideBounty = true,
    OverwriteSelf = { IgnoreOtherScreenInput = false } })
  rows = publish()
  local close = assert(find(rows, "key", "RunClear", "close"))
  local clearWorld = assert(find(rows, worldField, "1"))
  assert(clearWorld.screen == "RunClear" and clearWorld.screenInstance == close.screenInstance)
  assert(close.parentRequest == "guardian-chronos" and close.id == "179" and close.event == "ScreenInputRunClear")
  assert(submit("guardian-close", load.generation, close[offerField]) and notified == button.Id)
  assert(find(publish(), ackField, "guardian-close").state == "accepted")
  g.CloseRunClearScreen(runClear, button)
  assert(find(publish(), ackField, "guardian-close").state == "accepted")
  screen, g.ActiveScreens.RunClear = nil, nil
  rows = publish()
  local closed = assert(find(rows, ackField, "guardian-close"))
  assert(closed.reason == "stock_run_clear_closed" and closed.screenClosed == "true")
  assert(closed.handlerObserved == "CloseRunClearScreen" and closed.dispatched == "true" and closed.pressed == "false")
  assert(closed.observedMap == "I_Boss01" and find(rows, ackField, "guardian-chronos").state == "accepted")
  assert(waiters.ScreenInputTraitTrayScreen)
  returnWorker()
  assert(find(publish(), ackField, "guardian-chronos").reason == "stock_clear_returned")
  config = campaignConfig
end
testGuardianPresentations("campaign")
testGuardianPresentations("guardian")

local function testPalaceReturn()
  screen, inputAllowed = nil, true
  room = { Name = "Q_Story01", RoomSetName = "Q", ActiveEncounters = {}, Kills = {} }
  load = { room = room, generation = 7, mapState = mapState, name = room.Name }
  g.CurrentRun.CurrentRoom, g.SessionState.MapLoads = room, 7
  local first = { Name = "PalaceBoonExit01", {}, { PostLineThreadedFunctionName = "KillHero" } }
  local repeatable = { Name = "PalaceBoonExitRepeatable01", { PostLineThreadedFunctionName = "KillHero" } }
  local invalid = { Name = "DifferentDialogue", { PostLineThreadedFunctionName = "KillHero" } }
  local palace = { Name = "EndRunBoon", ObjectId = 792347, OnUsedFunctionName = "UseDummyLoot",
    OnUsedGameStateRequirements = { palaceTalks = true },
    InteractTextLineSets = { [first.Name] = first, [repeatable.Name] = repeatable, [invalid.Name] = invalid } }
  mapState.ActiveUseTarget = palace
  g.MapState.ActiveObstacles, g.MapState.RoomRequiredObjects = {[palace.ObjectId] = palace}, {}
  local apolloActivated, metPalaceNpc, eligibleLine = false, false, false
  g.IsUseable = function(args) return args.Id ~= palace.ObjectId or apolloActivated end
  g.IsGameStateEligible = function(source, requirement)
    assert(source == palace and requirement == palace.OnUsedGameStateRequirements)
    return metPalaceNpc
  end
  g.IsTextLineEligible = function(run, source, text)
    assert(run == g.CurrentRun and source == palace)
    return eligibleLine and text == repeatable
  end
  g.GetRandomEligibleTextLines = function() error("stock selects only after normal Use") end
  g.KillHero = function() error("only the original later dialogue can return") end
  local waiter, uses = false, 0
  g.UseDummyLoot = function(source)
    assert(source == palace)
    uses, inputAllowed = uses + 1, false
  end
  g.HasWaitUntil = function(event) return waiter and event == "NarrativeLineNextInput" end
  function game:SubmitInput(_, seat, sample)
    assert(seat == 1 and sample.moveX == 0 and sample.moveY == 0)
    if sample.buttons == 16 then g.UseDummyLoot(palace)
    else assert(sample.buttons == 0) end
    return true
  end
  assert(not find(publish(), "key", palace.Name, "interact"))
  apolloActivated = true
  assert(not find(publish(), "key", palace.Name, "interact"))
  metPalaceNpc = true
  assert(not find(publish(), "key", palace.Name, "interact"))
  eligibleLine = true
  local offer = assert(find(publish(), "key", palace.Name, "interact"))
  assert(offer.id == "792347" and offer.purpose == "palaceReturn" and offer.palaceTexts == repeatable.Name)
  assert(submit("palace-return", 7, offer.campaignOffer))
  publish()
  publish()
  screen = { Name = "Dialog", Source = { Name = palace.Name, ObjectId = palace.ObjectId,
    OnUsedFunctionName = "UseDummyLoot", InteractTextLineSets = palace.InteractTextLineSets }, ClipboardText = repeatable.Name }
  waiter = true
  assert(find(publish(), "campaignAck", "palace-return").state == "accepted" and uses == 1)
  screen.Source, screen.ClipboardText = palace, first.Name
  assert(find(publish(), "campaignAck", "palace-return").state == "accepted")
  screen.ClipboardText, waiter = repeatable.Name, false
  assert(find(publish(), "campaignAck", "palace-return").state == "accepted")
  waiter = true
  local settled = publish()
  local ack = assert(find(settled, "campaignAck", "palace-return"))
  local world = assert(find(settled, "campaignWorld", "1"))
  assert(ack.state == "completed" and ack.reason == "stock_palace_presentation_observed" and uses == 1)
  assert(ack.sourceId == offer.id and ack.sourceName == palace.Name and ack.handlerObserved == "UseDummyLoot")
  assert(ack.dialogue == repeatable.Name and ack.waiter == "NarrativeLineNextInput")
  assert(world.dialogueSourceId == offer.id and world.dialogueSourceName == palace.Name)
  assert(find(settled, "key", repeatable.Name, "advance"))
  assert(g.CurrentRun.CurrentRoom == room and g.SessionState.MapLoads == 7)
end
testPalaceReturn()

do
  local function testFinaleItems()
    screen, inputAllowed = nil, true
    room = { Name = "G_Boss02", RoomSetName = "G", ActiveEncounters = {}, Kills = {} }
    load = { room = room, generation = 8, mapState = mapState, name = room.Name }
    g.CurrentRun.CurrentRoom, g.SessionState.MapLoads = room, 8
    local pearl = { Name = "MixerGBossDrop", ObjectId = 2000821, OnUsedFunctionName = "UseScyllaPearl",
      AddResources = { MixerGBoss = 1 }, ResourceCosts = { Money = 20 }, ManualRecordUse = true }
    g.MapState.ActiveObstacles = {[pearl.ObjectId] = pearl}
    g.MapState.RoomRequiredObjects = {[pearl.ObjectId] = pearl}
    mapState.ActiveUseTarget = pearl
    local available, exists, uses, pearls = true, true, 0, 0
    g.IsUseable = function(args) return args.Id ~= pearl.ObjectId or available end
    g.IdExists = function(args) return args.Id ~= pearl.ObjectId or exists end
    g.HasResources = function(cost) return cost.Money == 0 end
    g.GetResourceAmount = function(name) return name == "MixerGBoss" and pearls or 0 end
    g.UseScyllaPearl = function(source)
      assert(source == pearl and source.ResourceCosts.Money == 0)
      uses, inputAllowed, available = uses + 1, false, false
    end
    function game:SubmitInput(_, seat, sample)
      assert(seat == 1 and sample.moveX == 0 and sample.moveY == 0)
      if sample.buttons == 16 then
        local target = mapState.ActiveUseTarget
        g[target.OnUsedFunctionName](target)
      else
        assert(sample.buttons == 0)
      end
      return true
    end
    assert(not find(publish(), "key", pearl.Name, "interact"))
    pearl.ResourceCosts.Money = 0
    local quote = assert(find(publish(), "key", pearl.Name, "interact"))
    assert(quote.required == "true" and quote.resource == "MixerGBoss" and quote.grantAmount == "1")
    assert(submit("scylla-pearl", 8, quote.campaignOffer))
    publish()
    publish()
    assert(find(publish(), "campaignAck", "scylla-pearl").state == "accepted" and uses == 1)
    pearls = 1
    assert(find(publish(), "campaignAck", "scylla-pearl").state == "accepted")
    g.MapState.ActiveObstacles, g.MapState.RoomRequiredObjects, inputAllowed = {}, {}, true
    assert(find(publish(), "campaignAck", "scylla-pearl").state == "accepted")
    exists = false
    local collected = assert(find(publish(), "campaignAck", "scylla-pearl"))
    assert(collected.state == "completed" and collected.itemRemoved == "true" and uses == 1)
    assert(collected.reason == "stock_scylla_pearl_observed" and collected.handlerObserved == "UseScyllaPearl")
    assert(collected.sourceId == quote.id and collected.resource == "MixerGBoss"
      and collected.resourceBefore == "0" and collected.resourceAfter == "1")

    local function testSurvivorPearl(circe)
      local Down = import("hack/primary_down.lua")
      local priorAlive, priorDown, priorUse = game.PrimaryAlive, game.CampaignPrimaryDown, game.CampaignSurvivorUse
      local priorBind, priorSubmit, priorDistance = game.BindHero, game.SubmitInput, g.GetDistance
      local priorGuestUse, priorResources = game.UseWhilePrimaryDown, g.GameState.Resources
      local priorEligible, priorBalance = g.IsGameStateEligible, g.GetResourceAmount
      local priorVoiceLines = g.GlobalVoiceLines
      local down = { session = session, run = g.CurrentRun, hero = hero }
      local actor = { ObjectId = 24 }
      local lease = { seat = 4, actor = actor, slot = session.slots[4] }
      local request = circe and "survivor-circe-pearl" or "survivor-ordinary-pearl"
      local id, credit = pearl.ObjectId, 0
      local eligibility = {}
      local cinemated = false
      room.Encounter = { Name = "BossScylla02", Completed = true }
      game.primaryDown = down
      game.PrimaryAlive = function() return false end
      game.CampaignPrimaryDown = function() return true end
      game.BindHero = function(_, seat) return seat == 1 and hero.ObjectId or seat == 4 and actor.ObjectId end
      game.SubmitInput = function(_, _, seat, sample)
        assert(seat == 4 and sample.buttons == 0)
        return true
      end
      g.GetDistance = function(args) assert(args.Id == actor.ObjectId and args.DestinationId == id); return 100 end
      game.CampaignSurvivorUse = function()
        lease.targets, lease.range, lease.blocked = Down.campaignUseTargets(g)
        return lease
      end
      g.GameState.Resources = { MixerOBoss = 3 }
      g.GetResourceAmount = function(name) return g.GameState.Resources[name] or 0 end
      g.IsGameStateEligible = function(_, requirements) return requirements == eligibility and circe end
      g.GlobalVoiceLines = { AcquireMixerForCirceQuestVoiceLines = { GameStateRequirements = eligibility } }
      local function grant(source)
        assert(source == pearl)
        credit = credit + 1
        g.GameState.Resources.MixerGBoss = credit
        g.MapState.ActiveObstacles[id], g.MapState.RoomRequiredObjects[id] = nil, nil
        available, exists = false, false
      end
      local stock = setmetatable({ IsGameStateEligible = g.IsGameStateEligible, GlobalVoiceLines = g.GlobalVoiceLines,
        UseConsumableItem = grant,
        ScyllaQuestPearlPresentation = function(source, args, user)
          assert(source == pearl and user == actor)
          cinemated, inputAllowed, available = true, false, false
          coroutine.yield()
          grant(source)
          coroutine.yield()
          inputAllowed = true
        end }, { __index = _G })
      if arg[1] then
        local handle = assert(io.open(arg[1] .. "/PresentationBiomeG.lua", "r"))
        local source = handle:read("*a")
        handle:close()
        local first = assert(source:find("function UseScyllaPearl(", 1, true))
        local last = assert(source:find("function ScyllaQuestPearlPresentation(", first, true))
        assert(_G.load(source:sub(first, last - 1), "retail UseScyllaPearl", "t", stock))()
      else
        stock.UseScyllaPearl = function(source, args, user)
          if circe then stock.ScyllaQuestPearlPresentation(source, args, user) else stock.UseConsumableItem(source) end
        end
      end
      g.UseScyllaPearl = stock.UseScyllaPearl
      game.campaignNativeObservers.wrappers.UseScyllaPearl = nil
      local worker
      game.UseWhilePrimaryDown = function(_, seat, target, original)
        assert(seat == 4 and target == id and original == lease and not down.usePending)
        lease.dispatched, down.usePending = true, pearl
        worker = coroutine.create(function()
          g.UseScyllaPearl(pearl, nil, actor)
          down.usePending = nil
        end)
        assert(coroutine.resume(worker))
        return true
      end
      g.MapState.ActiveObstacles, g.MapState.RoomRequiredObjects = { [id] = pearl }, { [id] = pearl }
      available, exists = true, true
      local function pearlQuote(view)
        for _, row in ipairs(view) do
          if row.campaignOffer and row.kind == "interact" and row.key == pearl.Name then return row end
        end
      end
      pearl.ResourceCosts.Money = 1
      assert(not pearlQuote(publish()))
      pearl.ResourceCosts.Money = 0
      g.MapState.ActiveObstacles[id] = { ObjectId = id }
      assert(not pearlQuote(publish()))
      g.MapState.ActiveObstacles[id] = pearl
      local view = publish()
      for key, value in pairs({ MixerHBoss = "0", MixerNBoss = "0", MixerOBoss = "3", MixerPBoss = "0" }) do
        assert(find(view, "key", key, "resource").value == value)
      end
      local offered = assert(pearlQuote(view))
      assert(offered.mode == "survivorUse" and offered.survivorActor == "24" and offered.zeroCosts == "Money/0")
      assert(offered.resource == "MixerGBoss" and offered.grantAmount == "1" and submit(request, 8, offered.campaignOffer))
      publish()
      publish()
      if circe then
        assert(cinemated and credit == 0 and find(publish(), "campaignAck", request).state == "accepted")
        assert(coroutine.resume(worker))
        assert(credit == 1 and find(publish(), "campaignAck", request).state == "accepted")
        assert(coroutine.resume(worker))
      end
      local ack = assert(find(publish(), "campaignAck", request))
      assert(ack.state == "completed" and ack.reason == "stock_scylla_pearl_observed" and credit == 1,
        table.concat({ ack.state, ack.reason or "no reason", credit }, "/"))
      assert(ack.pressed == "false" and ack.dispatched == "true" and ack.survivorSeat == "4" and ack.zeroCosts == "Money/0")
      assert(ack.sourceId == offered.id and ack.itemRemoved == "true" and ack.handlerObserved == "UseScyllaPearl")
      assert(ack.resourceBefore == "0" and ack.resourceAfter == "1")
      game.primaryDown, game.PrimaryAlive, game.CampaignPrimaryDown, game.CampaignSurvivorUse = nil, priorAlive, priorDown, priorUse
      game.BindHero, game.SubmitInput, g.GetDistance = priorBind, priorSubmit, priorDistance
      game.UseWhilePrimaryDown, g.GameState.Resources = priorGuestUse, priorResources
      g.IsGameStateEligible, g.GetResourceAmount = priorEligible, priorBalance
      g.GlobalVoiceLines = priorVoiceLines
    end
    testSurvivorPearl(false)
    testSurvivorPearl(true)

    local rescue = { Name = "RestoredHouseRescue", ObjectId = 774464, OnUsedFunctionName = "FamilyRescuePresentation",
      UseText = "UseFamilyRescue", OnUsedFunctionArgs = { PanId = 774464, TextLineSet = { TrueEnding02 = {} } } }
    local zagreus = { Name = "NPC_Zagreus_01", ObjectId = 774442 }
    room = { Name = "I_DeathAreaRestored", RoomSetName = "I", ActiveEncounters = {}, Kills = {} }
    load = { room = room, generation = 9, mapState = mapState, name = room.Name }
    g.CurrentRun.CurrentRoom, g.SessionState.MapLoads = room, 9
    g.ActiveEnemies = {[zagreus.ObjectId] = zagreus}
    g.MapState.ActiveObstacles = {[rescue.ObjectId] = rescue}
    mapState.ActiveUseTarget = rescue
    local familyUses, waiter = 0, false
    g.FamilyRescuePresentation = function(source)
      assert(source == rescue)
      familyUses, inputAllowed = familyUses + 1, false
    end
    g.HasWaitUntil = function(name) return waiter and name == "NarrativeLineNextInput" end
    local rescueOffer = assert(find(publish(), "key", rescue.UseText, "interact"))
    assert(rescueOffer.id == "774464" and rescueOffer.purpose == "familyRescue" and rescueOffer.required == "true")
    assert(submit("family-rescue", 9, rescueOffer.campaignOffer))
    publish()
    publish()
    screen = { Name = "Dialog", Source = rescue, ClipboardText = "TrueEnding02" }
    waiter = true
    assert(find(publish(), "campaignAck", "family-rescue").state == "accepted" and familyUses == 1)
    screen.Source, waiter = zagreus, false
    assert(find(publish(), "campaignAck", "family-rescue").state == "accepted")
    waiter = true
    local story = publish()
    local family = assert(find(story, "campaignAck", "family-rescue"))
    assert(family.state == "completed" and family.reason == "stock_family_rescue_presentation_observed" and familyUses == 1)
    assert(family.sourceId == rescueOffer.id and family.sourceName == rescue.Name and family.dialogue == "TrueEnding02")
    assert(family.dialogueSourceId == "774442" and find(story, "campaignWorld", "1").dialogueSourceId == "774442")
    assert(find(story, "key", "TrueEnding02", "advance") and not g.GameState.ReachedTrueEnding)
  end
  testFinaleItems()
end

local function testSeleneSpell(survivor)
  local source = { Name = "SpellDrop", ObjectId = survivor and 2000152 or 2000036, OnUsedFunctionName = "OpenSpellScreen",
    ResourceCosts = { Money = 0 } }
  local wrongSource = { Name = source.Name, ObjectId = source.ObjectId, OnUsedFunctionName = source.OnUsedFunctionName }
  local spell = { Name = "Polymorph", TraitName = "SpellPolymorphTrait" }
  local alternate = { Name = "Potion", TraitName = "SpellPotionTrait" }
  local menu = { Name = "SpellScreen", Source = source, KeepOpen = true, Components = {} }
  local choice = { Id = 2000037, Screen = menu, SpellName = spell.Name,
    TraitName = spell.TraitName, OnPressedFunctionName = "AcceptAndCloseSpellScreen" }
  local otherChoice = { Id = 2000038, Screen = menu, SpellName = alternate.Name,
    TraitName = alternate.TraitName, OnPressedFunctionName = choice.OnPressedFunctionName }
  local invalid = { Id = 2000039, Screen = menu, SpellName = spell.Name,
    TraitName = alternate.TraitName, OnPressedFunctionName = choice.OnPressedFunctionName }
  menu.Components.PurchaseButton1, menu.Components.PurchaseButton2 = choice, otherChoice
  menu.Components.PurchaseButton3 = invalid
  menu.Components.OtherButton = { Id = 2000040, Screen = menu, SpellName = alternate.Name,
    TraitName = alternate.TraitName, OnPressedFunctionName = choice.OnPressedFunctionName }
  local screen, waiter, trait
  local opened, callbacks, dispatched, removed = 0, 0, 0, false
  local acceptedButton
  game.campaignActions = nil
  game.PrimaryAlive = function() return not survivor end
  game.CampaignPrimaryDown = function() return survivor end
  game.InputAllowed = function() return true end
  g.CurrentLootData, g.PlayingTextLines = nil, false
  g.LootObjects = {}
  g.MapState = { ActiveObstacles = { [source.ObjectId] = source }, RoomRequiredObjects = { [source.ObjectId] = source } }
  g.ActiveScreens = {}
  g.SpellData = { [spell.Name] = spell, [alternate.Name] = alternate }
  g.GetHeroTrait = function(name) if trait and name == trait.Name then return trait end end
  g.IdExists = function(args) return args.Id ~= source.ObjectId or not removed end
  g.IsUseable = function() return true end
  g.HasResources = function(costs) return costs.Money == 0 end
  g.GetTopScreen = function() return screen end
  g.HasWaitUntil = function(name) return name == waiter end
  g.CancelNotify = function(args) assert(args.Name == waiter) end
  local actor = { ObjectId = 1000011, Health = 9 }
  g.OpenSpellScreen = function(object, _, user)
    assert(object == source and user == (survivor and actor or nil))
    opened = opened + 1
  end
  if game.campaignNativeObservers then
    game.campaignNativeObservers.wrappers.OpenSpellScreen = nil
    game.campaignNativeObservers.wrappers.AcceptAndCloseSpellScreen = nil
  end
  g.AcceptAndCloseSpellScreen = function(nativeScreen, button)
    assert(nativeScreen == menu and button == choice)
    callbacks = callbacks + 1
  end
  g.notifyExistingWaiters = function(name)
    assert(name == waiter and name == "ScreenInputSpellScreen")
    acceptedButton = g.NotifyResultsTable[name]
    waiter, dispatched = nil, dispatched + 1
  end
  function game:SubmitInput(_, seat, sample)
    if survivor then assert(seat == 4 and sample.buttons == 0) end
    if sample.buttons == 16 then g.OpenSpellScreen(source) end
    return true
  end
  g.CurrentRun.Hero.SlottedSpell = nil
  local generation = g.SessionState.MapLoads
  if survivor then
    local Down = import("hack/primary_down.lua")
    room.Encounter = { Name = "GeneratedF", Completed = true, CurrentWaveNum = 1 }
    local slot = session.slots[4]
    game.primaryDown = { session = session, run = g.CurrentRun, room = room, hero = hero,
      generation = generation, mapState = load.mapState }
    import("hack/guest_input.lua").states(game)[4] = {
      session = session, slot = slot, ready = true, connectionGeneration = slot.connectionGeneration or 1 }
    game.BoundGuestUnit = function(_, seat) if seat == 4 then return actor end end
    local lease = { seat = 4, actor = actor, slot = slot }
    game.CampaignSurvivorUse = function()
      lease.targets, lease.range, lease.blocked = Down.campaignUseTargets(g)
      return lease
    end
    g.GetDistance = function(args) assert(args.Id == actor.ObjectId); return 95 end
    game.UseWhilePrimaryDown = function(_, seat, target, bound)
      assert(seat == 4 and target == source.ObjectId and bound == lease and not lease.dispatched)
      lease.dispatched, game.primaryDown.usePending = true, source
      g.OpenSpellScreen(source, nil, actor)
      return true
    end
  end
  mapState.ActiveUseTarget = source
  source.ResourceCosts.Money = 100
  assert(find(publish(), "key", source.Name, survivor and "survivorBlocked" or "locked"))
  source.ResourceCosts.Money = 0
  local drop = assert(find(publish(), "key", source.Name, "interact"))
  assert(drop.id == tostring(source.ObjectId) and drop.required == "true")
  assert(drop[survivor and "zeroCosts" or "cost"] == "Money/0")
  assert(drop.mode == (survivor and "survivorUse" or "use"))
  assert(drop.purpose == "seleneSpell" and drop.handler == "OpenSpellScreen")
  assert(submit("selene-pickup", generation, drop.campaignOffer))
  publish()
  publish()
  assert(opened == 1)
  screen = { Name = "Dialog", Source = source, ClipboardText = "SeleneFirstPickUp" }
  assert(find(publish(), "campaignAck", "selene-pickup").state == "accepted")
  waiter, screen.Source = "NarrativeLineNextInput", wrongSource
  assert(find(publish(), "campaignAck", "selene-pickup").state == "accepted")
  screen.Source = source
  local dialogue = publish()
  local pickup = assert(find(dialogue, "campaignAck", "selene-pickup"))
  assert(pickup.state == "completed" and pickup.reason == "stock_spell_presentation_observed")
  assert(pickup.pressed == tostring(not survivor))
  if survivor then assert(pickup.dispatched == "true" and pickup.survivorActor == tostring(actor.ObjectId)) end
  assert(pickup.screen == "Dialog" and pickup.waiter == waiter and pickup.dialogue == "SeleneFirstPickUp")
  assert(pickup.sourceId == tostring(source.ObjectId) and pickup.handlerObserved == "OpenSpellScreen")
  assert(find(publish(), "key", "SeleneFirstPickUp", "advance"))

  screen, waiter = menu, "ScreenInputSpellScreen"
  g.ActiveScreens.SpellScreen = menu
  g.MapState.RoomRequiredObjects[source.ObjectId] = nil
  local waiting = publish()
  local world = assert(find(waiting, "campaignWorld", "1"))
  assert(world.pickupId == tostring(source.ObjectId) and world.pickupName == source.Name and world.pickupWaiter == waiter)
  local first, count = nil, 0
  for _, row in ipairs(waiting) do
    if row.campaignOffer and row.kind == "spell" then
      count = count + 1
      if row.key == spell.Name then first = row end
    end
  end
  assert(count == 2 and first and first.traitName == spell.TraitName and first.sourceId == tostring(source.ObjectId))
  assert(first.required == "true" and first.event == waiter)
  if survivor then
    assert(first.survivorSeat == "4" and first.survivorActor == tostring(actor.ObjectId))
    assert(first.spellOwnerSeat == tostring(game.hostSeat) and first.spellOwnerActor == tostring(hero.ObjectId))
    actor.Health = 0
    assert(not find(publish(), "key", spell.Name, "spell"))
    actor.Health = 9
    first = assert(find(publish(), "key", spell.Name, "spell"))
  end
  menu.Components.PurchaseButton1 = nil
  assert(not submit("selene-stale", generation, first.campaignOffer))
  assert(dispatched == 0)
  menu.Components.PurchaseButton1 = choice
  first = assert(find(publish(), "key", spell.Name, "spell"))
  assert(submit("selene-spell", generation, first.campaignOffer))
  assert(dispatched == 1 and acceptedButton == choice.Id and callbacks == 0)
  assert(submit("selene-spell", generation, first.campaignOffer) and dispatched == 1)
  assert(find(publish(), "campaignAck", "selene-spell").state == "accepted")
  g.AcceptAndCloseSpellScreen(menu, choice)
  assert(callbacks == 1 and find(publish(), "campaignAck", "selene-spell").state == "accepted")
  screen, g.ActiveScreens.SpellScreen, removed = nil, nil, true
  g.CurrentRun.Hero.SlottedSpell = { Name = spell.Name, TraitName = spell.TraitName }
  assert(find(publish(), "campaignAck", "selene-spell").state == "accepted")
  trait = { Name = spell.TraitName }
  g.MapState.RoomRequiredObjects[source.ObjectId] = wrongSource
  assert(find(publish(), "campaignAck", "selene-spell").state == "accepted")
  g.MapState.RoomRequiredObjects[source.ObjectId] = nil
  local settled = publish()
  local earned = assert(find(settled, "campaignAck", "selene-spell"))
  assert(earned.state == "completed" and earned.reason == "stock_spell_selected")
  assert(earned.traitAcquired == "true" and earned.requiredCleared == "true" and earned.itemRemoved == "true")
  assert(earned.buttonId == tostring(choice.Id) and earned.sourceId == tostring(source.ObjectId))
  assert(earned.spellName == spell.Name and earned.traitName == spell.TraitName and earned.handlerObserved == choice.OnPressedFunctionName)
  assert(find(settled, "key", spell.Name, "spell").value == spell.TraitName)
  if survivor then
    assert(earned.survivorSeat == "4" and earned.survivorActor == tostring(actor.ObjectId))
    assert(earned.spellOwnerSeat == tostring(game.hostSeat) and earned.spellOwnerActor == tostring(hero.ObjectId))
    assert(actor.SlottedSpell == nil)
  end
end
testSeleneSpell(false)
testSeleneSpell(true)

local function verifyRetailScripts(scriptRoot)
  local function retail(file)
    local handle = assert(io.open(scriptRoot .. "/" .. file .. ".lua", "r"))
    local source = handle:read("*a")
    handle:close()
    return source
  end
  local function has(source, fragment)
    assert(source:find(fragment, 1, true), "installed stock anchor missing: " .. fragment)
  end
  local damage = retail("CombatLogic")
  has(damage, "function Damage( victim, triggerArgs )")
  has(damage, "local remainingThresholdHealth = (victim.Health - healthThreshold) + 1")
  has(damage, "AIHealthThresholdReached(victim)")
  has(damage, "victim.CurrentPhase < victim.Phases")
  local ui = retail("UILogic")
  has(ui, "local inputResult = NotifyResultsTable[notifyName]")
  has(ui, "if button ~= nil and button.OnPressedFunctionName ~= nil and IsUseable({ Id = button.Id })")
  local narrative = retail("NarrativeLogic")
  local playText = assert(narrative:find("function PlayTextLines( source, textLines, args )", 1, true))
  local openDialog = assert(narrative:find("OnScreenOpened( screen )", playText, true))
  local waitForInput = assert(narrative:find('waitUnmodified( line.InputDelay or 0.17 )', openDialog, true))
  assert(narrative:find('notifyName = "NarrativeLineNextInput"', waitForInput, true))
  has(narrative, 'notifyName = "NarrativeLineNextInput"')
  has(narrative, 'notifyName = "NarrativeLineChoiceInput"')
  has(retail("PresentationBiomeF"), "PlayTextLines( unit, textLines )")
  has(retail("RunClearLogic"), "thread( HandleScreenInput, traitTrayScreen )")
  has(retail("RunClearLogic"), "HandleScreenInput( screen )")
  has(retail("RunClearData"), 'OnPressedFunctionName = "CloseRunClearScreen"')
  has(retail("QuestLogLogic"), 'OnPressedFunctionName = "CashOutQuest"')
  local ghostAdmin = retail("GhostAdminLogic")
  has(ghostAdmin, "if screen.NumCategories <= 1 then")
  has(ghostAdmin, "if button.CategoryIndex == screen.ActiveCategoryIndex then")
  has(ghostAdmin, "if screen.ScrollOffset + screen.ItemsPerPage >= screen.NumItems then")
  has(retail("ObstacleDataO"), 'FunctionName = "UseShipWheelForward"')
  has(retail("EnemyData_Traps"), "SoulPylon =")
  has(retail("EnemyData_Hecate"), 'Groups = { "NPCs"')
  has(retail("EnemyData_Hecate"), 'SpawnEncounter = "HecateSpawns01"')
  has(retail("EnemyData_Hecate"), 'SpawnEncounter = "HecateSpawns02"')
  has(retail("EnemyAILogic"), "enemy.SpawnedEncounter = encounter")
  has(retail("EnemyAILogic"), "if enemy.SpawnedEncounter.Completed then")
  has(retail("EncounterData"), 'WipeEnemiesOnKill = "Hecate"')
  has(retail("EncounterData"), 'Name = "Brawler"')
  has(retail("EnemyData_Screamer"), 'OnDamagedFunctionName = "SurroundAIRetaliate"')
  has(retail("EnemyData_Radiator"), "HealthBuffer = 85")
  has(retail("EnemyAILogic"), "enemy.DoSurroundAIRetaliate = true")
  has(retail("GiftLogic"), "if not nativelyInvulnerable then")
  has(retail("RoomLogic"), "RequiredKillEnemies[unit.ObjectId] = unit")
  local setup = retail("RoomLogic")
  local start = assert(setup:find("function SetupUnit( unit, currentRun, args )", 1, true))
  local registry = assert(setup:find("ActiveEnemies[unit.ObjectId] = unit", start, true))
  local presentation = assert(setup:find("UnitActivatePresentation( unit, args )", registry, true))
  local activated = assert(setup:find("unit.ActivationFinished = true", presentation, true))
  assert(setup:find("unit.Health = unit.MaxHealth", activated, true))
  has(retail("DeathLoopData"), 'AutoActivate = true')
  has(retail("DeathLoopLogic"), 'function DeathAreaSwitchRoom( source, args )')
  has(retail("DeathLoopLogic"), 'function UseEscapeDoor( usee, args )')
  has(retail("DeathLoopLogic"), 'currentRun = StartNewRun( currentRun,')
  has(retail("EncounterLogic"), 'local spawnTriggerNotify = "PortalWithinDistance"')
  has(retail("InteractLogic"), "CurrentLootData = loot")
  has(retail("EncounterLogic"), 'DeepCopyTable( EnemyData.NPC_Artemis_Field_01 )')
  has(retail("EncounterLogic"), "MapState.RoomRequiredObjects[newUnit.ObjectId] = newUnit")
  has(retail("UpgradeChoiceLogic"), "screen.Source = source")
  has(retail("RoomDataQ"), 'OnUsedFunctionName = "UseDummyLoot"')
  has(retail("RoomDataQ"), 'HasAny = { "NPC_Zeus_Story_01", "NPC_Chronos_02" }')
  has(retail("RoomDataQ"), 'PathTrue = { "CurrentRun", "CurrentRoom", "UseRecord", "NPC_Demeter_Story_01" }')
  has(retail("NPCData"), 'PostLineThreadedFunctionName = "ActivatePalaceExitPoint"')
  has(retail("PresentationBiomeQ"), "PlayTextLines( usee, textLines,")
  has(retail("ConsumableData"), 'OnUsedFunctionName = "UseScyllaPearl"')
  has(retail("PresentationBiomeG"), "UseConsumableItem( usee )")
  has(retail("RoomDataG"), 'ForcedReward = "MixerGBossDrop"')
  has(retail("RoomDataI"), 'OnUsedFunctionName = "FamilyRescuePresentation"')
  has(retail("PresentationBiomeI"), "PlayFirstEligibleTextLines( zagreus, args.TextLineSet )")
  has(retail("NarrativeLogic"), "screen.Source = source")
  has(retail("InteractLogic"), "MapState.RoomRequiredObjects[used.ObjectId] = nil")
  has(retail("InteractLogic"), "MapState.RoomRequiredObjects[consumableItem.ObjectId] = nil")
  has(retail("InteractLogic"), "consumableItem.ResourceCosts = { Money = costOverride }")
  has(retail("RoomLogic"), "CreateConsumableItem( consumableId, lootData.Name, 0, args )")
  has(retail("ResourceLogic"), "if amount == 0 then")
  has(retail("ResourceLogic"), "return GameState.Resources[name] or 0")
  has(retail("HarvestLogic"), "AddResource( source.ResourceName, resourceCount * resourceTimes, source.Name )")
  has(retail("HarvestLogic"), 'RemoveInputBlock({ Name = "UsePickaxePoint" })')
  has(retail("RoomLogic"), "room.ObjectStates[id][property] = value")
  has(retail("HarvestData"), 'ResourceName = "OreFSilver"')
  has(retail("RoomLogic"), "function AttemptUseDoor( door, args )")
  has(retail("RoomLogic"), "AttachLua({ Id = lootId, Table = loot })")
  has(retail("EventPresentation"), "PlayTextLines( loot, textLines, args )")
  has(retail("WeaponShopPresentation"), "AddResourceCostDisplay( button.Screen, button.Data.Cost, button.Screen.CostDisplay )")
  has(retail("WeaponShopLogic"), 'TargetId = screen.Components["ResourceIconBacking"..resourceName].Id')
  has(retail("LootData_Selene"), 'OnUsedFunctionName = "OpenSpellScreen"')
  has(retail("LootData_Selene"), 'SeleneFirstPickUp =')
  has(retail("SpellScreenData"), "ScreenData.SpellScreen =")
  has(retail("RunData"), "spellData.Name = spellName")
  local reward = retail("RewardLogic")
  has(reward, "reward = CreateConsumableItem( consumableId, rewardType, 0,")
  has(reward, "MapState.RoomRequiredObjects[consumableId] = reward")
  local interact = retail("InteractLogic")
  has(interact, "ConsumableData[consumableName] or LootData[consumableName] or ObstacleData[consumableName]")
  has(interact, "AttachLua({ Id = consumableId, Table = consumableItem })")
  has(interact, "MapState.ActiveObstacles[consumableItem.ObjectId] = consumableItem")
  local spell = retail("SpellScreenLogic")
  has(spell, 'SpendResources( spellItem.ResourceCosts, spellItem.Name or "Loot" )')
  has(spell, "screen.Source = spellItem")
  has(spell, "MapState.RoomRequiredObjects[spellItem.ObjectId] = nil")
  has(spell, 'button.OnPressedFunctionName = "AcceptAndCloseSpellScreen"')
  has(spell, "Destroy({ Id = screen.Source.ObjectId })")
  has(spell, "AddTraitToHero({ TraitName = button.TraitName, SkipNewTraitHighlight = true })")
  has(spell, "CurrentRun.Hero.SlottedSpell = DeepCopyTable( SpellData[button.SpellName] )")
  print("ok installed retail action and phase dispatch anchors")
end
if arg and arg[1] then verifyRetailScripts(arg[1]) end
print("ok campaign offer eligibility, native Use samples, scope, menu, receipts and phased clear doubles")
