-- Local, save-disabled setup. Requests hold the original room and native
-- generation; status never looks up their object IDs in a different load.
local Session = import("protocol/session.lua")
local StockBoon = import("hack/stock_boon.lua")
local GuestBoon = import("hack/guest_boon.lua")
local Scene = {}

local verbs = { "enemy", "boon", "door" }
local fixtures = { enemy = "Combat", boon = "BoonReady", door = "DoorReady" }
local enemyTypes = { Brawler = true, Guard = true, Mage = true }
local maxId = 2147483647

local function decimal(word, minimum, maximum)
  local n = word and word:match("^%d+$") and tonumber(word)
  if n and n >= minimum and n <= maximum then return n end
end

local function parse(verb, words)
  local generation = decimal(words[#words]:match("^@(%d+)$"), 1, maxId)
  if not generation then return nil, "map-generation-required" end
  if verb == "enemy" and #words == 6 then
    local count, hp = decimal(words[4], 1, 8), decimal(words[5], 1, 1000000)
    if enemyTypes[words[3]] and count and hp then
      return { enemyType = words[3], count = count, hp = hp, targets = {} }, generation
    end
    return nil, "expected-Brawler-Guard-Mage-count-1..8-hp-1..1000000"
  elseif verb == "boon" and #words == 5 then
    local seed = decimal(words[3], 0, maxId)
    -- Any GodLoot pool name; boon() checks it against the stock LootData.
    if seed and #words[4] <= 128 and words[4]:match("^[%a][%w_]*$") then return { seed = seed, pool = words[4] }, generation end
    return nil, "expected-seed-0..2147483647-LootData-boon-name"
  elseif verb == "door" and #words == 4 then
    local id = decimal(words[3], 1, maxId)
    if id then return { object = id }, generation end
    return nil, "expected-door-id-1..2147483647"
  end
  return nil, "invalid-arguments"
end

local function mapWorld(game, g)
  if not config or config.stageName ~= "F_Combat01"
    or g.GetConfigOptionValue({ Name = "AllowSaveLoad" }) ~= false then return end
  local room = game:ActiveRoom(g)
  local load = room and room.Name == "F_Combat01" and game:LoadedRoom(room)
  local run = g.CurrentRun
  local hero = run and run.Hero
  if not load or g.CurrentHubRoom or run.CurrentRoom ~= room or room.Leaving or game.enterRequest
    or load.mapState.HandlingDeath or not hero or hero.IsDead or type(hero.ObjectId) ~= "number"
    or g.IdExists({ Id = hero.ObjectId }) ~= true or g.IsAlive({ Id = hero.ObjectId }) ~= true
    or type(room.Encounter) ~= "table" or type(g.MapState) ~= "table"
    or type(g.ActiveEnemies) ~= "table" then return end
  return { load = load, room = room, encounter = room.Encounter, run = run, hero = hero, heroId = hero.ObjectId,
    map = g.MapState, enemies = g.ActiveEnemies, loot = g.LootObjects }
end

local function current(game, g, world)
  return world and config and config.stageName == world.load.name
    and game.roomLoad == world.load and game:ActiveRoom(g) == world.room and game:LoadedRoom(world.room) == world.load
    and not game.enterRequest and not world.room.Leaving and not world.load.mapState.HandlingDeath
    and world.room.Encounter == world.encounter and g.CurrentRun == world.run and world.run.Hero == world.hero
    and not world.hero.IsDead and world.hero.ObjectId == world.heroId and g.MapState == world.map
    and g.IdExists({ Id = world.heroId }) == true and g.IsAlive({ Id = world.heroId }) == true
    and g.ActiveEnemies == world.enemies and g.LootObjects == world.loot
    and g.GetConfigOptionValue({ Name = "AllowSaveLoad" }) == false
end

local function groupContains(g, name, id)
  for _, member in ipairs(g.GetIds({ Name = name }) or {}) do
    if member == id then return true end
  end
  return false
end

local function nativeObject(g, id, name)
  return type(id) == "number" and id > 0 and g.IdExists({ Id = id }) == true and g.GetName({ Id = id }) == name
end

local function pointValid(game, g, id)
  if type(id) ~= "number" or id < 1 or not g.IdExists({ Id = id }) then return false end
  local x, y = game:location(id)
  return x and y and math.abs(x) < math.huge and math.abs(y) < math.huge
end

local function readEnemy(game, g, world, unit)
  local id = unit.ObjectId
  if not id or world.enemies[id] ~= unit or not nativeObject(g, id, unit.Name)
    or g.IsAlive({ Id = id }) ~= true or g.IsCharmed({ Id = id }) ~= false
    or not groupContains(g, "EnemyTeam", id) or groupContains(g, "HeroTeam", id) then return end
  local x, y = game:location(id)
  if not x or not y or not (math.abs(x) < math.huge and math.abs(y) < math.huge)
    or type(unit.Health) ~= "number" or type(unit.MaxHealth) ~= "number" then return end
  return { id = id, hp = unit.Health, maxHp = unit.MaxHealth, x = x, y = y }
end

local function enemy(game, g, request, world)
  local data = g.EnemyData[request.enemyType]
  if not data or not data.AddToEnemyTeam or data.IsUnitGroup then return "stock-enemy-data-unavailable" end
  local points = {}
  local seen = {}
  for _, id in ipairs(world.map.SpawnPoints or {}) do
    if not seen[id] and pointValid(game, g, id)
      and g.IsSpawnPointEligible(id, {}, world.room, { CheckRewardPointsUsed = true })
      and g.IsLocationValid({ Id = world.heroId, DestinationId = id, CheckObstacles = true, CheckUnits = true }) == true then
      points[#points + 1] = id
      seen[id] = true
    end
  end
  if #points < request.count then return "insufficient-valid-spawn-points" end
  table.sort(points)
  if not g.GameData.MissingPackages[request.enemyType] then
    g.LoadPackages({ Name = request.enemyType })
  end
  for i = 1, request.count do
    local point = points[i]
    if not current(game, g, world) then return "room-changed" end
    if not g.IsSpawnPointEligible(point, {}, world.room, { CheckRewardPointsUsed = true })
      or g.IsLocationValid({ Id = world.heroId, DestinationId = point, CheckObstacles = true, CheckUnits = true }) ~= true then
      return "spawn-point-became-occupied"
    end
    local unit = g.DeepCopyTable(data)
    -- SetupUnit initializes Health from MaxHealth before starting stock AI.
    -- This unit belongs to the dev request, independently of the room waves.
    unit.MaxHealth, unit.UseShrineUpgrades, unit.SkipModifiers = request.hp, false, true
    unit.RequiredKill, unit.OccupyingSpawnPointId = false, point
    unit.ObjectId = g.SpawnUnit({ Name = request.enemyType, Group = "Standing",
      DestinationId = point, ForceToValidLocation = true })
    if not nativeObject(g, unit.ObjectId, request.enemyType) then return "stock-spawn-unconfirmed" end
    local target = { id = unit.ObjectId, unit = unit }
    request.targets[#request.targets + 1] = target
    g.SetupUnit(unit, world.run, { SkipAISetup = true })
    if not current(game, g, world) then return "room-changed" end
    local actual = readEnemy(game, g, world, unit)
    if not actual or g.IsLocationValid({ Id = unit.ObjectId, CheckObstacles = true, CheckUnits = false }) ~= true
      or actual.hp ~= request.hp or actual.maxHp ~= request.hp then return "enemy-initial-state-unconfirmed" end
    target.initial = actual
    g.thread(g.SetupAI, unit)
  end
end

-- CreateLoot only uses the default stream here. Substitute a private stream
-- until its synchronous constructor returns, with a hard no-yield boundary.
-- The retail default RNG object's seed and cursor are never changed.
local function createSeededLoot(g, world, seat, request, point)
  local getRng, synchronize = g.GetGlobalRng, g.RandomSynchronize
  local forced = world.room.ForceLootTableFirstRun
  local rng = GuestBoon.stream(request.seed, 0, 0, seat, 1)
  local proxy = { Random = function(_, low, high)
    local n = rng()
    if low == nil then return n end
    if high == nil then low, high = 1, low end
    -- Stock GetRandomValue may draw on an empty pool and discard the result.
    if high < low then return low end
    return low + math.floor(n * (high - low + 1))
  end }
  local construction = coroutine.create(function()
    return g.CreateLoot({ Name = request.pool, SpawnPoint = point, AutoLoadPackages = true })
  end)
  world.room.ForceLootTableFirstRun = nil
  g.GetGlobalRng = function() return proxy end
  g.RandomSynchronize = function() end
  local ok, source = coroutine.resume(construction)
  g.GetGlobalRng, g.RandomSynchronize = getRng, synchronize
  world.room.ForceLootTableFirstRun = forced
  if coroutine.status(construction) ~= "dead" then
    if coroutine.close then coroutine.close(construction) end
    return nil, "stock-loot-constructor-yielded"
  end
  if not ok then
    if rom.log then rom.log.warning("[H2T scene boon] " .. tostring(source)) end
    return nil, "stock-loot-constructor-failed"
  end
  return source
end

local function boon(game, g, request, world)
  local map, load = world.map, world.load
  if load.sceneBoon or load.boonOffer or load.encounterDrop or next(world.loot) or g.HasRoomRequiredObject() then
    return "room-already-has-loot"
  end
  if g.AreScreensActive() or not game:InputAllowed() then return "stock-input-blocked" end
  local members, occupied = {}, {}
  for seat, slot in pairs(game.session.slots) do
    local unit = seat == game.hostSeat and world.hero or game:BoundGuestUnit(seat)
    if slot.connected and unit and not occupied[unit.ObjectId] and g.IsAlive({ Id = unit.ObjectId }) then
      members[seat], occupied[unit.ObjectId] = { slot = slot, unit = unit, id = unit.ObjectId }, true
    end
  end
  if not next(members) then return "no-live-bound-seats" end
  local point = g.SelectLootSpawnPoint(world.room, {})
  if not pointValid(game, g, point) or map.RewardPointsUsed[point] then
    return "no-valid-unused-loot-point"
  end
  local pool = g.LootData[request.pool]
  if type(pool) ~= "table" or pool.GodLoot ~= true then return "not-a-stock-boon-pool" end
  if not g.IsGameStateEligible(pool, pool.GameStateRequirements) then
    return "stock-pool-ineligible"
  end
  local source, reason = createSeededLoot(g, world, game.hostSeat, request, point)
  if not source then return reason or "stock-loot-unconfirmed" end
  request.object, request.seeded = source.ObjectId, true
  if not current(game, g, world) or source.Name ~= request.pool or type(source.UpgradeOptions) ~= "table"
    or world.loot[request.object] ~= source or map.RoomRequiredObjects[request.object] ~= source
    or not nativeObject(g, request.object, request.pool)
    or not pointValid(game, g, request.object) then return "stock-loot-unconfirmed" end
  -- Preserve the seeded initial choices for this one fixture. Stock pickup
  -- and its usual screen and grant callbacks still own any actual award.
  source.BlockReroll = true
  map.RewardPointsUsed[point] = request.object
  load.sceneBoon = { source = source, point = point, encounter = world.encounter,
    seed = request.seed, members = members }
  request.source = source
  game:RoomRewards() -- Observe the actual stock object and initialize its scoped entitlement.
  if not load.boonOffer or load.boonOffer.source ~= source then return "stock-offer-unconfirmed" end
  request.reward = tostring(load.id) .. "/" .. load.boonOffer.id
end

local function doorBlocker(g, world, door)
  local useEvent
  for _, event in ipairs(door.OnUseEvents or {}) do
    if event.FunctionName == "AttemptUseDoor" then useEvent = true end
  end
  if not useEvent or door.SkipUnlock or door.EncounterCost or door.OnUnlockThreadedFunctionName
    or door.PreExitsUnlockedFunctionName or door.ReturnToPreviousRoom or door.ReturnToPreviousRoomName then
    return "unsupported-special-door"
  end
  if door.InUse then return "door-in-use" end
  if g.CheckRoomExitsReady(world.room) ~= true then return "stock-room-exit-blocked" end
  return g.CheckSpecialDoorRequirement(door)
end

local function offeredDoor(g, world, id)
  local door = (world.map.OfferedExitDoors or {})[id]
  if door and door.ObjectId == id and nativeObject(g, id, door.Name) then return door end
end

local function doorInactive(g, id)
  for _, inactive in ipairs(g.GetInactiveIds({ Name = "ExitDoors" }) or {}) do
    if inactive == id then return true end
  end
  return false
end

local function doorUseBlocker(g, world, door, useable)
  local reason = doorBlocker(g, world, door)
  if reason then return reason end
  if not door.Room then return "no-stock-destination" end
  if not g.RoomData[door.Room.Name] then return "unknown-stock-destination" end
  if door.ReadyToUse ~= true then return "door-not-ready" end
  if not useable then return "door-not-useable" end
  if not groupContains(g, "ExitDoors", door.ObjectId) or doorInactive(g, door.ObjectId) then
    return "door-not-active"
  end
end

local function door(game, g, request, world)
  local offered = world.map.OfferedExitDoors
  local object = offeredDoor(g, world, request.object)
  if not object then return "not-a-current-offered-door" end
  request.door = object
  local reason = doorBlocker(g, world, object)
  if reason then return reason end
  if not object.Room then
    local forced = object.ForceRoomName
      or (world.room.PredeterminedDoorRooms or {})[request.object]
      or (world.room.PersistentRoomForDoors and world.room.ExitDoorRooms[request.object])
    local candidates = {}
    for _, candidate in pairs(offered) do candidates[#candidates + 1] = candidate end
    table.sort(candidates, function(a, b) return a.ObjectId < b.ObjectId end)
    local data = forced and g.RoomData[forced]
    if not forced then
      local args = g.DeepCopyTable(object.ChooseRoomArgs or {})
      args.ExcludedNames = args.ExcludedNames or {}
      args.ExcludedNames[world.room.Name] = true
      data = g.ChooseNextRoomData(world.run, args, candidates)
    end
    if not data or data == g.RoomData[world.room.Name] then return "no-compatible-stock-destination" end
    local destination = g.CreateRoom(data, {
      SkipChooseReward = true, SkipChooseEncounter = true, RoomOverrides = world.room.NextRoomOverrides,
    })
    local store = destination.IndividualRewardStore
    local override = destination.ForcedRewardStore
    if not store and override and not g.Contains(g.RewardStoreData.InvalidOverrides, override) then store = override end
    store = store or world.run.NextRewardStoreName or g.ChooseNextRewardStore(world.run)
    if not store then return "no-stock-reward-store" end
    destination.NeedsReward, destination.RewardStoreName = true, store
    local chosen = {}
    destination.ChosenRewardType = g.ChooseRoomReward(world.run, destination, store, chosen, { Door = object })
    if destination.ChosenRewardType then
      g.SetupRoomReward(world.run, destination, chosen, { Door = object, IgnoreForceLootName = destination.IgnoreForceLootName })
    end
    destination.NeedsReward = false
    if destination.UseOptionalOverrides then
      for key, value in pairs(destination.OptionalOverrides) do destination[key] = value end
    end
    if not current(game, g, world) or offeredDoor(g, world, request.object) ~= object then return "room-changed" end
    g.AssignRoomToExitDoor(object, destination)
  end
  if not g.RoomData[object.Room.Name] then return "unknown-stock-destination" end
  if not object.ReadyToUse then
    g.CreateDoorRewardPreview(object)
    if not current(game, g, world) or offeredDoor(g, world, request.object) ~= object then return "room-changed" end
    object.ReadyToUse = true
    g.thread(g.ExitDoorUnlockedPresentation, object)
  end
  if doorInactive(g, request.object) then g.Activate({ Id = request.object }) end
  if not current(game, g, world) or offeredDoor(g, world, request.object) ~= object then return "room-changed" end
  if g.IsUseable({ Id = request.object }) ~= true then g.UseableOn({ Id = request.object }) end
  g.RefreshUseButton(request.object, object)
  if not current(game, g, world) or offeredDoor(g, world, request.object) ~= object then return "room-changed" end
  return doorUseBlocker(g, world, object, g.IsUseable({ Id = request.object }) == true)
end

local operations = { enemy = enemy, boon = boon, door = door }

function Scene.submit(game, verb, words)
  if not operations[verb] then return nil, "unknown-operation" end
  if not game.session or not Session.isAuthority(game.session) then return nil, "local-authority-required" end
  local request, generation = parse(verb, words)
  if not request then return nil, generation end
  local g = rom.game
  local ok, world = pcall(mapWorld, game, g)
  if not ok or not world then return nil, "loaded-save-disabled-F_Combat01-required" end
  if world.load.generation ~= generation then return nil, "map-generation-changed" end
  if (config.stageCombatState or "Combat") ~= fixtures[verb] then
    return nil, "requires-fixture-" .. fixtures[verb]
  end
  if verb ~= "enemy" and (world.room.H2TStageEmptyRoom ~= true or world.encounter.Name ~= "Empty"
    or next(world.room.ActiveEncounters) ~= nil) then return nil, "initial-empty-fixture-required" end
  game.sceneRequests = game.sceneRequests or {}
  local prior = game.sceneRequests[verb]
  if prior and prior.pending and current(game, g, prior.world) then return nil, "request-still-pending" end
  game:RoomRewards() -- Assign the authority room serial, if required.
  request.id = (game.sceneRequestSerial or 0) + 1
  game.sceneRequestSerial = request.id
  request.pending, request.world, request.verb = true, world, verb
  request.room, request.instance = world.load.name, world.load.id
  request.generation, request.fixture = generation, fixtures[verb]
  game.sceneRequests[verb] = request
  local scheduled = pcall(g.thread, function()
    if not current(game, g, world) then
      request.reason = "room-changed"
    else
      local returned, reason = pcall(operations[verb], game, g, request, world)
      request.reason = returned and reason or nil
      if not returned then request.reason = "stock-operation-failed" end
      if not returned and rom.log then rom.log.warning("[H2T scene " .. verb .. "] " .. tostring(reason)) end
    end
    request.pending = false
  end)
  if not scheduled then request.pending, request.reason = false, "stock-scheduler-failed" end
  return request.id
end

local function trim(value)
  return tostring(value):gsub("[^%w_./:-]", "-")
end

local function list(rows)
  return #rows > 0 and table.concat(rows, ",") or "none"
end

local function enemyReadback(game, g, world, request)
  local present, initial, unchanged = {}, {}, 0
  for _, target in ipairs(request.targets) do
    if target.initial then
      initial[#initial + 1] = table.concat({ target.id, target.initial.hp, target.initial.maxHp }, ":")
    end
    local actual = world and readEnemy(game, g, world, target.unit)
    if actual then
      present[#present + 1] = table.concat({ actual.id, actual.hp, actual.maxHp, actual.x, actual.y }, ":")
      if actual.hp == request.hp and actual.maxHp == request.hp then unchanged = unchanged + 1 end
    end
  end
  local fields = ("requested=%d type=%s hp=%d confirmed=%d present=%d enemies=%s initial=%s"):format(
    request.count, request.enemyType, request.hp, #initial, #present, list(present), list(initial))
  if #initial == request.count then
    return unchanged == request.count and "ready" or "changed", fields
  end
  return #request.targets > 0 and "partial" or "failed", fields
end

local function drawText(options, rarities)
  local rows = {}
  for _, option in ipairs(options or {}) do rows[#rows + 1] = option .. ":" .. (rarities[option] or "unknown") end
  return #rows > 0 and table.concat(rows, "+") or "none"
end

local function boonReadback(game, g, world, request)
  local seats, draws, drawErrors, hostUse, hostTarget = {}, {}, {}, false, false
  local offer = world and world.load.boonOffer
  local source = request.source
  local present = source and offer and offer.source == source and world.loot[request.object] == source
    and world.map.RoomRequiredObjects[request.object] == source and nativeObject(g, request.object, source.Name)
  if offer and offer.source == source and offer.reward then
    local reward = StockBoon.readOptions(game, g, world.load, offer.reward)
    local hostRarities, hostOptions = {}, {}
    for _, option in ipairs(source.UpgradeOptions) do
      hostOptions[#hostOptions + 1], hostRarities[option.ItemName] = option.ItemName, option.Rarity
    end
    local host = offer.scene.members[game.hostSeat]
    if host then draws[#draws + 1] = game.hostSeat .. "/" .. host.id .. "/" .. drawText(hostOptions, hostRarities) end
    for seat, member in pairs(offer.reward.guests or {}) do
      local roll = member.rolls[member.round]
      draws[#draws + 1] = seat .. "/" .. member.actorId .. "/" .. drawText(roll.options, roll.rarities)
      if roll.reason then drawErrors[#drawErrors + 1] = seat .. "/" .. trim(roll.reason) end
      local entry = reward and reward.seats and reward.seats[seat]
      if entry and entry.options and not entry.consumed then
        for _, option in ipairs(entry.options) do
          if StockBoon.guestGrantRound(reward, seat, option) then
            seats[#seats + 1] = seat
            break
          end
        end
      end
    end
    local entry = reward and reward.seats and reward.seats[game.hostSeat]
    local target = world.load.mapState.ActiveUseTarget
    hostTarget = target == source
    hostUse = present and g.IsUseable({ Id = request.object }) == true and not g.AreScreensActive() and game:InputAllowed()
    if hostUse and not world.room.AlwaysAllowLootInteraction then
      for _, unit in pairs(world.enemies) do
        if unit.BlocksLootInteraction then
          hostUse = false
          break
        end
      end
    end
    local hostMenu = entry and not entry.consumed and StockBoon.hostMenu(game, g, offer)
    if (entry and entry.options and not entry.consumed and hostUse and host and host.slot.connected) or hostMenu then
      seats[#seats + 1] = game.hostSeat
    end
  end
  table.sort(seats)
  table.sort(draws)
  table.sort(drawErrors)
  local fields = ("seed=%d pool=%s object=%s reward=%s eligible=%s hostRng=%s hostUseAllowed=%s hostUseTarget=%s draws=%s drawErrors=%s"):format(
    request.seed, request.pool, request.object or "none", request.reward or "none", list(seats),
    request.seeded and "seeded" or "none", tostring(hostUse == true), tostring(hostTarget), list(draws), list(drawErrors))
  local ready = present and #seats > 0 and #seats == #draws
  local reason = present and not ready and "one-or-more-bound-seats-ineligible"
  return ready and "ready" or present and "partial" or request.reward and "changed" or "failed", fields, reason
end

local function doorReadback(_, g, world, request)
  local door = world and request.door
  local present = door and offeredDoor(g, world, request.object) == door
  local destination = present and door.Room and door.Room.Name
  local ready, useable = present and door.ReadyToUse == true, present and g.IsUseable({ Id = request.object }) == true
  local reason = "not-a-current-offered-door"
  if present then reason = doorUseBlocker(g, world, door, useable) end
  local eligible = reason == nil
  local target = present and world.load.mapState.ActiveUseTarget == door
  local fields = ("id=%d destination=%s readyToUse=%s useable=%s eligible=%s hostUseTarget=%s"):format(
    request.object, destination or "none", tostring(ready == true), tostring(useable == true),
    tostring(eligible), tostring(target == true))
  local state = eligible and "ready" or request.wasReady and "changed" or "failed"
  request.wasReady = eligible or request.wasReady
  return state, fields, reason
end

local readbacks = { enemy = enemyReadback, boon = boonReadback, door = doorReadback }

function Scene.receipts(game)
  local lines, g = {}, rom.game
  for _, verb in ipairs(verbs) do
    local request = game.sceneRequests and game.sceneRequests[verb]
    if request then
      local live = not request.stale and current(game, g, request.world)
      if not live then
        request.stale, request.pending, request.world = true, false, nil
        request.source, request.door = nil, nil
        for _, target in ipairs(request.targets or {}) do target.unit = nil end
      end
      local ok, state, fields, reason = pcall(readbacks[verb], game, g, request.world, request)
      if not ok then state, fields, reason = "failed", "", "stock-readback-unavailable" end
      if not live then state, reason = "stale", "room-changed"
      elseif request.pending then state = "pending"
      elseif request.reason then
        state = state == "ready" and "partial" or state
        reason = request.reason
      end
      local status = state == "ready" or state == "pending" or state == "changed"
      lines[#lines + 1] = ("%s env %s request=%d state=%s room=%s instance=%s mapGeneration=%d fixture=%s %s%s"):format(
        status and "OK" or "ERR", verb, request.id, state, request.room, request.instance or "none",
        request.generation, request.fixture, fields, reason and (" reason=" .. trim(reason)) or "")
    end
  end
  return lines
end

return Scene
