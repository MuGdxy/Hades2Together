-- The night's room records of a CLI-built night (test-only, docs/milestone.md
-- §1 "本夜记录"; prepare.ps1 / dual reload stage it for the authority as
-- dual_night.lua). Never part of src/ (D029).
--
-- A cold boot (reset new <map>) or a test door (dual/trio enter, door) puts
-- the hero in a room the stock night never walked to: RoomHistory is empty or
-- misses the rooms before, so the stock door choice (ChooseNextRoomData,
-- RunLogic.lua:782-857) sees a night that has not entered its biome's
-- opening room. F_Opening01 is then eligible (MaxAppearancesThisBiome reads
-- BiomeRoomCountCache) and forced (ForceIfUnseenForRuns), and its encounters
-- need a fresh save (OpeningEmpty: no UseRecord.ApolloUpgrade) or a completed
-- OpeningEmpty, so ChooseEncounter stops at its DebugAssert (RunLogic.lua:1071
-- "No encounters available for F_Opening01").
--
-- A legal night stub is the record a stock night leaves on its way to the
-- room, made by the stock functions along a stock path:
--   path     the route's opening (the stock ChooseStartingRoom selection,
--            RunLogic.lua:535-559), then one stock exit door per room
--            (DoUnlockRoomExits RoomLogic.lua:3906-3960: ChooseNextRoomData,
--            CreateRoom without encounter and reward, the stock reward
--            choice), until the target room is one the stock door choice can
--            return from the walk's position (Night.offered).
--   records  per walked room what the stock writes when it is played:
--            StartRoom (RoomLogic.lua:1080-1087, 1280-1283: depth caches,
--            BiomesReached/BiomeVisits, RoomsEntered, EnteredBiomes and
--            BiomeVisitOrder in a BiomeStartRoom, the room's RunOverrides),
--            its StartUnthreadedEvents EndBiomeRecords (G/H/I_Intro), the
--            encounter (LeaveRoom's ChooseEncounter + RecordEncounter,
--            RoomLogic.lua:4376-4383) and its completion
--            (RoomLogic.lua:1925-1927), and LeaveRoom (RoomHistory insert +
--            UpdateRunHistoryCache, RoomLogic.lua:4372-4374), so the depth
--            caches are the stock ones computed from RoomHistory.
--   not      rewards taken (the hero's traits and resources are the test's own
--            pre-state), the map (no room is loaded), presentation.
-- A walked room's encounter is chosen with today's GameState (the stub is
-- written after the fact): when no legal encounter is eligible now (e.g.
-- the opening's OpeningEmpty after Apollo was used), the room keeps no
-- encounter instead of hitting the stock assert; status noEncounter=<n>.
--
-- Two uses:
--   Night.forNew(g, run, map)      reset new <map>: inside the stock
--       StartNewRun, right before CreateRoom(<map>) chooses its encounter.
--       The walk's last room is left the stock way, so <map> is created
--       from it as through its door.
--   Night.forEnter(g, run, map)    enter/door <map> from the current room C:
--       kept as it is when the night starts at a route opening and the stock
--       door of C can offer <map>; a night without an opening (a bare cold
--       boot such as reset safe, or a checkpoint of one) gets the walk put
--       in front of its history, until <map> is offered from C. A night that
--       starts legally but where C cannot offer <map> is a jump (reported,
--       records unchanged).
-- Both return a status table { result=..., rooms=n, ... }; Night.text makes it one word.
local Night = { MAX = 120 }
local reachedFrom

-- Stock routes (each biome's BiomeStartRoom, NextRoomSet chain):
-- F_Opening01 RoomDataF.lua:370 -> G_Intro RoomDataG.lua:1294 -> H_Intro
-- RoomDataH.lua:508 -> I_Intro RoomDataI.lua:441; N_Opening01 RoomDataN.lua:425
-- -> O_Intro -> P_Intro -> Q_Intro.
Night.ROUTES = { { "F", "G", "H", "I" }, { "N", "O", "P", "Q" } }
-- Room sets inside a biome (Ephyra's small rooms behind N_SubRoomDoor).
Night.SET_BIOME = { N_SubRooms = "N" }
-- The exit door types of each room's map (tools/dual/night_doors.lua, generated
-- from Content/Maps/bin by night_doors_gen.lua); the caller sets it.
Night.DOORS = nil

local function routeOf(biome)
  biome = Night.SET_BIOME[biome] or biome
  for _, route in ipairs(Night.ROUTES) do
    for k, name in ipairs(route) do
      if name == biome then return route, k end
    end
  end
end

local function dataOf(g, room)
  return type(room) == "table" and (g.RoomData[room.Name] or room) or nil
end

-- Calls f with stock RandomChance answering `answer` (no draw).
local function withChance(g, answer, f, ...)
  local chance = g.RandomChance
  g.RandomChance = function() return answer end
  local ok, a = pcall(f, ...)
  g.RandomChance = chance
  if not ok then error(a, 0) end
  return a
end

-- The Starting rooms of a biome the stock can choose (ChooseStartingRoom's
-- loop, RunLogic.lua:537-555): eligible and forced lists.
local function startingRooms(g, run, from, biome)
  local eligible, forced = {}, {}
  for _, name in ipairs(g.RoomSets[biome] or {}) do
    local data = g.RoomData[name]
    if data.Starting and g.IsRoomEligible(run, from, data) then
      eligible[#eligible + 1] = data
      if g.IsRoomForced(run, from, data) then forced[#forced + 1] = data end
    end
  end
  return eligible, forced
end


-- relaxed (Night.offered): the target's own GameStateRequirements keep only
-- the entries on the night (Path/PathTrue/PathFalse under CurrentRun: depth,
-- rooms entered, encounter depth). The others are the save's content gates
-- (GameState: F_Reprieve01's WorldUpgradeErebusReprieve) or the map
-- (RequiredMinExits counts the live room's doors, F_Shop01): no walk changes
-- them, and the CLI asked for that room.
local function nightOnly(requirements)
  local kept = {}
  for _, entry in ipairs(requirements or {}) do
    local path = type(entry) == "table" and (entry.Path or entry.PathTrue or entry.PathFalse)
    if type(path) == "table" and path[1] == "CurrentRun" then kept[#kept + 1] = entry end
  end
  return kept
end

-- An ObstacleData field through InheritFrom (the door types are read as data).
local function doorField(g, name, key, depth)
  local data = g.ObstacleData[name]
  if type(data) ~= "table" or (depth or 0) > 10 then return nil end
  if data[key] ~= nil then return data[key] end
  for _, parent in ipairs(data.InheritFrom or {}) do
    local value = doorField(g, parent, key, (depth or 0) + 1)
    if value ~= nil then return value end
  end
end

-- The exit doors of a room, one per door type in its map (Night.DOORS), with
-- the routing fields the stock door use reads (AttemptUseDoor
-- RoomLogic.lua:826-860, DoUnlockRoomExits 3903-3915): ForceRoomName,
-- ChooseRoomArgs, ReturnToPreviousRoom, ReturnToPreviousRoomName; a door
-- whose AvailableRequirements fail (EphyraExitBossDoor: SpawnRecord.SoulPylon
-- >= 6) is not offered. A room missing from the table has one plain door; a
-- room listed without doors (I_PostBoss01) has none.
function Night.doors(g, run, room)
  local types = Night.DOORS and Night.DOORS[room.Name]
  if types == nil then return { { ObjectId = -1 } } end
  local doors = {}
  for i, name in ipairs(types) do
    local door = { ObjectId = -i, Name = name, ChooseRoomArgs = doorField(g, name, "ChooseRoomArgs"),
      ForceRoomName = doorField(g, name, "ForceRoomName"), ReturnToPreviousRoom = doorField(g, name, "ReturnToPreviousRoom"),
      ReturnToPreviousRoomName = doorField(g, name, "ReturnToPreviousRoomName") }
    local available = doorField(g, name, "AvailableRequirements")
    local ok = available == nil or g.IsGameStateEligible(door, available)
    -- Map doors with a fixed room (RoomData PredeterminedDoorRooms by door id,
    -- DoUnlockRoomExits RoomLogic.lua:3905-3906: N_Hub's doors to N_Combat01-22,
    -- an Ephyra room's subroom doors to N_Sub*): the door ids are the map's, so
    -- a door of a type takes the fixed rooms of the set it leads to (its
    -- ForceNextRoomSet, else the room's set) that were not entered this night
    -- (a used door is closed for the run, CloseDoorForRun).
    local fixed = dataOf(g, room).PredeterminedDoorRooms
    if ok and fixed and not door.ForceRoomName and not door.ReturnToPreviousRoom and not door.ReturnToPreviousRoomName then
      local set = door.ChooseRoomArgs and door.ChooseRoomArgs.ForceNextRoomSet or room.RoomSetName
      local rooms = {}
      for _, target in pairs(fixed) do
        local data = g.RoomData[target]
        if type(target) == "string" and data and data.RoomSetName == set and not (run.RoomCountCache and run.RoomCountCache[target]) then
          rooms[#rooms + 1] = target
        end
      end
      table.sort(rooms)
      if #rooms > 0 then door.Predetermined = rooms else ok = false end
    end
    if ok then doors[#doors + 1] = door end
  end
  return doors
end

-- The room a returning door leads back to (AttemptUseDoor RoomLogic.lua:826-860):
-- the previous room, or the latest room of that name in RoomHistory.
local function returnTarget(g, run, door)
  if door.ReturnToPreviousRoom then return g.GetPreviousRoom(run) end
  if door.ReturnToPreviousRoomName then
    for i = #run.RoomHistory, 1, -1 do
      if run.RoomHistory[i].Name == door.ReturnToPreviousRoomName then return run.RoomHistory[i] end
    end
  end
end

-- The rooms the stock ChooseNextRoomData (RunLogic.lua:782-857) can return
-- when leaving `from` through a door with `args` (its ChooseRoomArgs), without
-- drawing: { eligible = {name}, possible = {name} (forced or forced by
-- chance), sure = a room is surely forced, any = something can be chosen }.
function Night.doorChoice(g, run, from, args)
  args = args or {}
  local choice = { eligible = {}, possible = {}, sure = false, any = false }
  local saved = run.CurrentRoom
  run.CurrentRoom = from
  local ok, err = pcall(function()
    if g.ForceNextRoom ~= nil and g.RoomData[g.ForceNextRoom] ~= nil then
      choice.eligible[g.ForceNextRoom], choice.any = true, true
      return
    end
    local fromData = dataOf(g, from)
    local names, current = {}, from
    local linked = (fromData.LinkedRoom ~= nil or fromData.LinkedRooms ~= nil) and args.ForceNextRoomSet == nil
    if linked and fromData.LinkedRooms == nil then
      choice.eligible[fromData.LinkedRoom], choice.any = true, true
      return
    elseif linked then
      current = fromData
      for _, name in ipairs(g.CollapseTableOrdered(fromData.LinkedRooms)) do names[#names + 1] = name end
    else
      local sets
      if args.ForceNextRoomSet ~= nil or from.ForceNextRoomSet ~= nil then sets = { args.ForceNextRoomSet or from.ForceNextRoomSet }
      elseif from.NextRoomSet ~= nil then sets = from.NextRoomSet
      elseif from.UsePreviousRoomSet then sets = { (g.GetPreviousRoom(run) or from).RoomSetName }
      else sets = { args.RoomSetName or from.RoomSetName or "F" } end
      for _, set in ipairs(sets) do
        for _, name in ipairs(g.RoomSets[set] or {}) do names[#names + 1] = name end
      end
    end
    for _, name in ipairs(names) do
      local data = g.RoomData[name]
      if g.IsRoomEligible(run, current, data, args) then
        choice.eligible[name], choice.any = true, true
        if withChance(g, false, g.IsRoomForced, run, current, data, args) then choice.sure = true end
        if withChance(g, true, g.IsRoomForced, run, current, data, args) then choice.possible[name] = true end
      end
    end
  end)
  run.CurrentRoom = saved
  if not ok then error(err, 0) end
  return choice
end

-- Whether one of the doors of `from` can lead to `target`.
function Night.offered(g, run, from, target, relaxed)
  local targetData = g.RoomData[target]
  if type(from) ~= "table" or type(targetData) ~= "table" then return false end
  local requirements = targetData.GameStateRequirements
  if relaxed and requirements ~= nil then targetData.GameStateRequirements = nightOnly(requirements) end
  local ok, result = pcall(function()
    local fromData = dataOf(g, from)
    local plainLink = fromData.LinkedRoom ~= nil and fromData.LinkedRooms == nil
    for _, door in ipairs(Night.doors(g, run, from)) do
      local back = (door.ReturnToPreviousRoom or door.ReturnToPreviousRoomName) and returnTarget(g, run, door)
      if back then
        if back.Name == target then return true end
      elseif door.Predetermined then
        for _, name in ipairs(door.Predetermined) do if name == target then return true end end
      elseif door.ForceRoomName then
        if door.ForceRoomName == target then return true end
      else
        local choice = Night.doorChoice(g, run, from, door.ChooseRoomArgs)
        if choice.eligible[target] and (not choice.sure or choice.possible[target] == true or plainLink) then return true end
      end
    end
    return false
  end)
  targetData.GameStateRequirements = requirements
  if not ok then error(result, 0) end
  return result
end

-- Every room-start function the two routes use (RoomData StartUnthreadedEvents
-- of the F-I and N-Q room sets), classified by what it leaves in a night the
-- walk writes without loading maps. tests/night_stock.lua fails on a function
-- the stock scripts use that is not classified here (a new script version).
--   record  only writes run/save records: the walk calls the stock function
--           (EndBiomeRecords RunLogic.lua:1912-1930; InitClockworkGoalReward
--           RewardLogic.lua:277-280, the clockwork goals I rooms are chosen by).
--   spawn   spawns a unit whose lasting trace is SetupUnit's SpawnRecord count
--           (RoomLogic.lua:3284-3285): the walk writes the count. Ephyra's soul
--           pylon (RoomDataN.lua:376-379); the hub's boss door opens at six
--           (EphyraExitBossDoor AvailableRequirements SpawnRecord.SoulPylon >= 6).
--   hero    changes the hero, the test's own pre-state (CompleteSurfaceShopItems
--           removes delivered Hermes traits, SurfaceShopLogic.lua:613).
--   map     needs the loaded map, units or screens and leaves no night record:
--           presentation, dialogue, map objects (cages, shops, NPCs), music,
--           biome states the walk never starts (EndAllBiomeStates ends what
--           CheckBiomeStateStart began in a threaded event).
Night.START_EVENTS = {
  EndBiomeRecords = "record", InitClockworkGoalReward = "record",
  SpawnSoulPylon = "spawn",
  CompleteSurfaceShopItems = "hero",
  ActivateObjects = "map", ActivatePrePlaced = "map", ActivatePrePlacedObstacles = "map", CheckConversations = "map",
  CheckPriorityConversations = "map", DionysusRandomizeLeopards = "map", DistanceTrigger = "map", EndAllBiomeStates = "map",
  GenericPresentation = "map", HandleEndingCreditsWrapping = "map", HandleNHubWingDimmers = "map", HideGameplayTimers = "map",
  MirrorOffPresentation = "map", MusicPlayerEvent = "map", PostBossFirstFloorPresentation = "map", SetupPalaceExitPoint = "map",
  SetupPalaceForcefield = "map", SetupWorldShop = "map", ShowRunIntro = "map", SpawnErisForCurse = "map",
  SpawnPassiveFieldsEnemies = "map", SpawnRewardCages = "map", SpawnZagContract = "map", SpawnZagContractRewards = "map",
}
-- The unit a "spawn" start function makes when its Args name none.
Night.SPAWN_UNITS = { SpawnSoulPylon = "SoulPylon" }
-- Reward spawns that only write records: the clockwork goal
-- (RewardData.lua:57, SpawnClockworkGoalReward RewardLogic.lua:282-287).
Night.RECORD_SPAWNS = { SpawnClockworkGoalReward = true }
-- Traits an encounter adds to the hero (UnthreadedEvents AddTraitToHeroSource;
-- tests/night_stock.lua fails on one not listed here): only the surface curse of
-- the surface opening (OpeningGeneratedN, EncounterData_Opening.lua:34-51,
-- unless WorldUpgradeSurfacePenaltyCure).
-- The walk only notes them (status.traits): adding one runs its effect on the
-- hero unit (SurfacePenalty damages it), which does not exist while the night is
-- written. Night.grantTraits adds them with the stock AddTraitToHero once the
-- room has loaded (reset new when ready, enter when arrived).
Night.ENCOUNTER_TRAITS = { SurfacePenalty = true }

-- The traits the walked encounters gave (status.traits) to the room's hero:
-- the stock AddTraitToHero in a game thread (its HUD update), those the hero
-- lacks. Returns the names granted.
function Night.grantTraits(g, traits)
  local granted = {}
  for trait in pairs(traits or {}) do
    if not g.HeroHasTrait(trait) then
      g.thread(g.AddTraitToHero, { TraitName = trait })
      granted[#granted + 1] = trait
    end
  end
  table.sort(granted)
  return granted
end

-- The map load of a room (RoomLogic.lua:126-139 OnPreThingCreation ->
-- DoPatches, PatchLogic.lua:687-689): UpdateRunHistoryCache(CurrentRun) with
-- the new room already current (LeaveRoom set it before LoadMap). A room with
-- NextRoomSet (an opening, a PostBoss room) gets BiomeDepthCache 1 here: the
-- next biome's intro is the room its doors can offer (G_Intro
-- ForceAtBiomeDepthMin 0; Q_Intro ForceAtBiomeDepth 1, "Typhon assume[s] the
-- preceding room has a biome depth of 1", DeathLoopData.lua:7067), while
-- G_PreBoss01 (ForceAtBiomeDepthMin 8) and the minibosses are not eligible.
function Night.mapLoad(g, run, room)
  run.CurrentRoom = room
  g.UpdateRunHistoryCache(run)
end

-- The stock StartRoom records of a room entered on the walk.
function Night.enterRecords(g, run, room)
  local state = g.GameState
  if room.RunOverrides then g.OverwriteTableKeys(run, room.RunOverrides) end
  run.RunDepthCache = run.RunDepthCache or g.GetRunDepth(run)
  run.BiomeDepthCache = run.BiomeDepthCache or g.GetBiomeDepth(run)
  local set = room.RoomSetName
  if set ~= nil then
    if not run.BiomesReached[set] then state.BiomeVisits[set] = (state.BiomeVisits[set] or 0) + 1 end
    run.BiomesReached[set] = true
  end
  run.RoomsEntered[room.Name] = (run.RoomsEntered[room.Name] or 0) + 1
  state.RoomsEntered[room.Name] = (state.RoomsEntered[room.Name] or 0) + 1
  if room.BiomeStartRoom then
    g.IncrementTableValue(run, "EnteredBiomes")
    table.insert(run.BiomeVisitOrder, set)
  end
  for _, event in ipairs(dataOf(g, room).StartUnthreadedEvents or {}) do
    local eligible = event.GameStateRequirements == nil or g.IsGameStateEligible(room, event.GameStateRequirements)
    local class = Night.START_EVENTS[event.FunctionName]
    if class == "record" and eligible then
      g[event.FunctionName](room, event.Args)
    elseif class == "spawn" and eligible then
      local name = event.Args and event.Args.SpawnName or Night.SPAWN_UNITS[event.FunctionName]
      state.SpawnRecord[name] = (state.SpawnRecord[name] or 0) + 1
      run.SpawnRecord[name] = (run.SpawnRecord[name] or 0) + 1
    end
  end
end

-- The room's reward spawned when its encounter ended (SpawnRoomReward,
-- RewardLogic.lua:303-431): a reward type with a SpawnFunctionName runs it
-- and returns, the others count BiomeRewardsSpawned (I rooms read it).
-- Taking the reward is not part of the stub.
local function rewardSpawned(g, run, room)
  if room.ChosenRewardType == nil then return end
  local data = g.RewardData[room.ChosenRewardType]
  if data ~= nil and data.SpawnFunctionName ~= nil then
    if Night.RECORD_SPAWNS[data.SpawnFunctionName] then g[data.SpawnFunctionName](data, room, {}) end
    return
  end
  run.BiomeRewardsSpawned = (run.BiomeRewardsSpawned or 0) + 1
end

-- Whether the stock ChooseEncounter finds an encounter for room (else it
-- asserts, RunLogic.lua:1071): the same eligibility loop.
local function hasEncounter(g, run, room, args)
  local legal = args and args.LegalEncounters or room.LegalEncounters
  if legal ~= nil then
    for _, name in pairs(legal) do
      local data = g.EncounterData[name]
      if data and g.IsEncounterEligible(run, room, data, args) then return true end
    end
    return false
  end
  for _, data in pairs(g.EncounterData) do
    if g.IsEncounterEligible(run, room, data, args) then return true end
  end
  return false
end

-- LeaveRoom's encounter choice for the next room (RoomLogic.lua:4376-4383),
-- then the stock completion records (RoomLogic.lua:1925-1927).
-- The door's cage rewards of a Fields room (MaxCageRewards; DoUnlockRoomExits
-- RoomLogic.lua:3933-3985): how many the room being left offers
-- (MinDoorCageRewards..MaxDoorCageRewards, SelectFieldsDoorCageCount), each
-- reward chosen by the stock ChooseRoomReward/SetupRoomReward. The room's
-- StartRoom spawns them (SpawnRewardCages RoomLogic.lua:5683-5689 indexes
-- room.CageRewards: a room made without its door stops the game there).
function Night.cageRewards(g, run, from, room)
  if room.MaxCageRewards == nil then return end
  local fromData = type(from) == "table" and dataOf(g, from) or nil
  if fromData and fromData.MinDoorCageRewards ~= nil and fromData.MaxDoorCageRewards ~= nil then
    from.MaxDoorCageRewards = math.min(fromData.MaxDoorCageRewards, room.MaxCageRewards)
    if from.MaxDoorDepthChanceTable then
      from.NumDoorCageRewards = g.SelectFieldsDoorCageCount(run, from)
    else
      from.NumDoorCageRewards = g.RandomInt(from.MinDoorCageRewards or fromData.MinDoorCageRewards, from.MaxDoorCageRewards)
    end
  end
  local chosen, cages = {}, {}
  room.CageRewards = cages
  for _ = 1, (type(from) == "table" and from.NumDoorCageRewards) or 2 do
    local cage = g.DeepCopyTable(room)
    cage.NeedsReward, cage.NoReward = true, false
    cage.ChosenRewardType = g.ChooseRoomReward(run, cage, cage.RewardStoreName, chosen)
    g.SetupRoomReward(run, cage, chosen, { IgnoreForceLootName = cage.IgnoreForceLootName })
    local reward = { RewardType = cage.ChosenRewardType, ForceLootName = cage.ForceLootName }
    table.insert(chosen, reward)
    table.insert(cages, reward)
  end
end

-- LeaveRoom's encounters of the cage rewards (RoomLogic.lua:4384-4389).
local function cageEncounters(g, run, room, status)
  local args = { LegalEncounters = g.ObstacleData.FieldsRewardCage.LegalEncounters }
  for _, reward in ipairs(room.CageRewards or {}) do
    if reward.Encounter == nil then
      if status and not hasEncounter(g, run, room, args) then status.noEncounter = status.noEncounter + 1; return end
      reward.Encounter = g.ChooseEncounter(run, room, args)
      g.RecordEncounter(run, reward.Encounter)
    end
  end
end

local function playEncounters(g, run, room, status)
  if room.Encounter == nil and room.Encounters == nil then
    if room.MultipleEncountersData ~= nil then
      for _, entry in ipairs(room.MultipleEncountersData) do
        if not hasEncounter(g, run, room, entry) then status.noEncounter = status.noEncounter + 1; return end
      end
      g.SetupRoomMultipleEncountersData(room)
    else
      if not hasEncounter(g, run, room) then status.noEncounter = status.noEncounter + 1; return end
      room.Encounter = g.ChooseEncounter(run, room)
      g.RecordEncounter(run, room.Encounter)
    end
  end
  cageEncounters(g, run, room, status)
  local list = room.Encounters or { room.Encounter }
  for _, reward in ipairs(room.CageRewards or {}) do
    if reward.Encounter then list[#list + 1] = reward.Encounter end
  end
  for _, encounter in ipairs(list) do
    -- StartEncounter's records (RoomLogic.lua:1896-1902): room eligibility reads
    -- BiomeEncounterDepth (e.g. F_Combat05 needs >= 5).
    room.EncountersOccurredCache[encounter.Name] = true
    if encounter.CountsForRoomEncounterDepth then
      room.EncounterDepth = (room.EncounterDepth or 1) + 1
      run.BiomeEncounterDepth = (run.BiomeEncounterDepth or 1) + 1
      run.EncounterDepth = (run.EncounterDepth or 1) + 1
    end
    encounter.Completed = true
    run.EncountersCompletedCache[encounter.Name] = (run.EncountersCompletedCache[encounter.Name] or 0) + 1
    g.GameState.EncountersCompletedCache[encounter.Name] = (g.GameState.EncountersCompletedCache[encounter.Name] or 0) + 1
    for _, event in ipairs(encounter.UnthreadedEvents or {}) do
      local trait = event.FunctionName == "AddTraitToHeroSource" and type(event.Args) == "table" and event.Args.TraitName
      if trait and Night.ENCOUNTER_TRAITS[trait]
          and (event.GameStateRequirements == nil or g.IsGameStateEligible(encounter, event.GameStateRequirements)) then
        status.traits = status.traits or {}
        status.traits[trait] = true
      end
    end
  end
end

-- LeaveRoom's history record (RoomLogic.lua:4372-4374), with what a trial
-- leave needs to take it back.
local function leave(g, run, room)
  local state = g.GameState
  local undo = { n = #run.RoomHistory, run = run.RunDepthCache, biome = run.BiomeDepthCache,
    count = run.RoomCountCache and run.RoomCountCache[room.Name],
    biomeCount = run.BiomeRoomCountCache and run.BiomeRoomCountCache[room.Name],
    life = state.RoomCountCache[room.Name], current = run.CurrentRoom }
  run.CurrentRoom = room
  table.insert(run.RoomHistory, room)
  g.UpdateRunHistoryCache(run, room)
  return undo
end

local function unleave(g, run, room, undo)
  for i = #run.RoomHistory, undo.n + 1, -1 do run.RoomHistory[i] = nil end
  run.RunDepthCache, run.BiomeDepthCache = undo.run, undo.biome
  run.RoomCountCache[room.Name], run.BiomeRoomCountCache[room.Name] = undo.count, undo.biomeCount
  g.GameState.RoomCountCache[room.Name] = undo.life
  run.CurrentRoom = undo.current
end

-- The map load of a walked room: its RNG seed as LeaveRoom sets it (RandomSetNextInitSeed, RandomInit).
local function reseed(g)
  if type(g.RandomSetNextInitSeed) == "function" and type(g.RandomInit) == "function" then
    g.RandomSetNextInitSeed()
    g.RandomInit()
  end
end

-- The route opening, chosen as ChooseStartingRoom does (eligible, forced),
-- created by the stock CreateRoom with its reward (StartNewRun creates the
-- first room with one) and its encounter guarded.
local function opening(g, run, biome, status)
  local eligible, forced = startingRooms(g, run, nil, biome)
  local data = #forced > 0 and g.GetRandomValue(forced) or g.GetRandomValue(eligible)
  if not data then return nil end
  local room = g.CreateRoom(data, { SkipChooseEncounter = true })
  playEncounters(g, run, room, status)
  return room
end

-- One stock exit door out of `from`: the walk takes one of its map's doors
-- (Night.doors; the player's pick, drawn with the stock RNG) and that door
-- leads where the stock door leads (AttemptUseDoor, DoUnlockRoomExits for that
-- door): back to a room of the history (a returning door: a copy of it, one
-- visit more), to its ForceRoomName, or to ChooseNextRoomData with its
-- ChooseRoomArgs; a new room gets its reward and a Fields room its cages.
-- Night.roomBehind: the room behind one door (and whether it is a return).
function Night.roomBehind(g, run, from, door, doors)
  -- A returning door without a room to return to keeps the room the exits
  -- offered it (AttemptUseDoor only replaces door.Room when it finds one).
  local back = (door.ReturnToPreviousRoom or door.ReturnToPreviousRoomName) and returnTarget(g, run, door)
  if back then
    local room = g.ShallowCopyTable(back)
    for key, value in pairs(g.RoomData[room.Name] or {}) do
      if room[key] == nil then room[key] = value end
    end
    room.TimesVisited = (room.TimesVisited or 0) + 1
    return room, true
  end
  local data
  if door.Predetermined then
    data = g.RoomData[door.Predetermined[#door.Predetermined > 1 and g.RandomInt(1, #door.Predetermined) or 1]]
  elseif door.ForceRoomName ~= nil then
    data = g.RoomData[door.ForceRoomName]
  elseif Night.doorChoice(g, run, from, door.ChooseRoomArgs).any then
    data = g.ChooseNextRoomData(run, door.ChooseRoomArgs, doors)
  end -- else the stock choice would assert ("No eligible rooms for exit door!", RunLogic.lua:854)
  if not data then return nil end
  local room = g.CreateRoom(data, { SkipChooseReward = true, SkipChooseEncounter = true, RoomOverrides = from.NextRoomOverrides })
  local store = run.NextRewardStoreName or g.ChooseNextRewardStore(run)
  if room.IndividualRewardStore ~= nil then store = room.IndividualRewardStore
  elseif room.ForcedRewardStore ~= nil and not g.Contains(g.RewardStoreData.InvalidOverrides, room.ForcedRewardStore) then
    store = room.ForcedRewardStore
  end
  room.RewardStoreName = store
  -- No door object: a walked door is not in the map (the stock setup would start
  -- the door's presentation, e.g. SetupClockworkGoalReward's distance trigger).
  room.ChosenRewardType = g.ChooseRoomReward(run, room, store, {}, {})
  if room.ChosenRewardType ~= nil then
    g.SetupRoomReward(run, room, {}, { IgnoreForceLootName = room.IgnoreForceLootName })
  end
  Night.cageRewards(g, run, from, room)
  return room, false
end

local function nextRoom(g, run, from)
  run.CurrentRoom = from
  g.RandomSynchronize()
  local doors = Night.doors(g, run, from)
  if #doors == 0 then return nil end
  local door = doors[#doors > 1 and g.RandomInt(1, #doors) or 1]
  return Night.roomBehind(g, run, from, door, doors)
end

-- The walk. reached(w) is asked with w the walk's current room (entered, not
-- left); it returns true when the target is offered from there. Returns the
-- status and the last room (not left).
local function walk(g, run, route, k, reached, status)
  local forced, forcedData = g.ForceNextEncounter, run.ForceNextEncounterData
  g.ForceNextEncounter, run.ForceNextEncounterData = nil, nil
  local ok, err = xpcall(function()
    run.CurrentRoom = nil
    local room = opening(g, run, route[1], status)
    if not room then status.result = "noopening"; return end
    local returned = false
    while true do
      Night.mapLoad(g, run, room)
      -- A room returned to has its exits unlocked: its map load restores them
      -- (OnAnyLoad RestoreUnlockRoomExits, RoomLogic.lua:236-239), no StartRoom.
      if not returned then
        Night.enterRecords(g, run, room)
        rewardSpawned(g, run, room)
      end
      status.rooms = status.rooms + 1
      status.last = room
      if reached(room) then status.result = "walked"; return end
      local _, at = routeOf(room.RoomSetName)
      if status.rooms >= Night.MAX or (at and at > k) or not at then status.result = "unreached"; return end
      local after, back = nextRoom(g, run, room)
      if not after then status.result = "unreached"; return end
      -- Never past the target's biome: an unreached target keeps the night in its biome.
      local _, next = routeOf(after.RoomSetName)
      if next and next > k then status.result = "unreached"; return end
      room.ExitsUnlocked = true -- a stock room is left through its unlocked exits
      leave(g, run, room)
      if not back then playEncounters(g, run, after, status) end
      reseed(g)
      room, returned = after, back
    end
  end, debug.traceback)
  g.ForceNextEncounter, run.ForceNextEncounterData = forced, forcedData
  if not ok then status.result, status.error = "error", tostring(err) end
  return status
end

-- The target offered from `from`: by the stock rules, else with only its
-- night requirements (status.gated: the save's content gates were not met).
reachedFrom = function(g, run, from, map, status)
  if Night.offered(g, run, from, map) then status.gated = nil; return true end
  if Night.offered(g, run, from, map, true) then status.gated = true; return true end
  return false
end

local function newStatus(map) return { result = "none", rooms = 0, noEncounter = 0, map = map } end

-- reset new <map>: called inside the stock StartNewRun right before
-- CreateRoom(RoomData[map]) (CurrentRoom nil, RoomHistory empty).
function Night.forNew(g, run, map)
  local status = newStatus(map)
  local data = g.RoomData[map]
  local route, k = routeOf(data and data.RoomSetName)
  if not route then status.result = "offroute"; return status end
  if k == 1 and data.Starting then status.result = "opening"; return status end
  walk(g, run, route, k, function(room) return reachedFrom(g, run, room, map, status) end, status)
  -- The last walked room is left the stock way; <map> is created from it as through its door.
  if status.last then leave(g, run, status.last) end
  status.last = nil
  return status
end

-- The stock CreateRoom of the target after a walk, in the order of its door:
-- the reward first (CreateRoom chooses it; DoUnlockRoomExits before the
-- leave), then LeaveRoom's encounter choice (RoomLogic.lua:4376-4383). The
-- stock CreateRoom of a cold boot chooses the encounter before the reward,
-- so encounters that require the room's reward (H_Bridge01's BridgeShop:
-- RequireRoomReward Shop) could not be chosen and the boot would stop at the
-- same assert.
-- (Fields rooms also get the door's cage rewards, Night.cageRewards, and their encounters.)
function Night.createLikeDoor(g, create, data, args)
  args = args or {}
  local skip = args.SkipChooseEncounter
  args.SkipChooseEncounter = true
  local from = g.CurrentRun.CurrentRoom
  local room = create(data, args)
  args.SkipChooseEncounter = skip
  Night.cageRewards(g, g.CurrentRun, from, room)
  if not skip and room.Encounter == nil and room.Encounters == nil then
    if room.MultipleEncountersData ~= nil then
      g.SetupRoomMultipleEncountersData(room)
    else
      room.Encounter = g.ChooseEncounter(g.CurrentRun, room)
      g.RecordEncounter(g.CurrentRun, room.Encounter)
    end
  end
  if not skip then cageEncounters(g, g.CurrentRun, room) end
  return room
end

-- The room behind a test door (enter/door <map>) as the stock door offer
-- makes it (DoUnlockRoomExits): CreateRoom without the encounter (the stock
-- LeaveRoom chooses it after recording the room left, RoomLogic.lua:4376),
-- with its reward and a Fields room's cage rewards.
function Night.doorRoom(g, map)
  local run = g.CurrentRun
  local room = g.CreateRoom(g.RoomData[map], { SkipChooseEncounter = true })
  Night.cageRewards(g, run, run.CurrentRoom, room)
  return room
end

-- Whether the night starts at a route opening: RoomHistory[1] (or the current
-- room when the history is empty) is a Starting room of a route's first biome.
function Night.started(g, run)
  local first = run.RoomHistory and run.RoomHistory[1] or run.CurrentRoom
  local data = dataOf(g, first)
  if not data or not data.Starting then return false end
  local _, k = routeOf(data.RoomSetName)
  return k == 1
end

-- enter/door <map> from the current room (before the test door's CreateRoom).
function Night.forEnter(g, run, map)
  local status = newStatus(map)
  local current = run.CurrentRoom
  local data = g.RoomData[map]
  local route, k = routeOf(data and data.RoomSetName)
  if type(current) ~= "table" then status.result = "noroom"; return status end
  if Night.started(g, run) then
    status.result = reachedFrom(g, run, current, map, status) and "kept" or "jump"
    return status
  end
  if not route then status.result = "offroute"; return status end
  -- A night without its opening: the walk goes in front of the history.
  local tail = run.RoomHistory
  run.RoomHistory = {}
  local function withTail(room)
    -- Trial: leave the walk's room, the old history after it, then ask from the current room.
    local undo = leave(g, run, room)
    for _, old in ipairs(tail) do table.insert(run.RoomHistory, old) end
    Night.mapLoad(g, run, current) -- the caches the current room's doors see
    local offered = reachedFrom(g, run, current, map, status)
    unleave(g, run, room, undo)
    return offered
  end
  walk(g, run, route, k, withTail, status)
  if status.last then leave(g, run, status.last) end
  for _, old in ipairs(tail) do table.insert(run.RoomHistory, old) end
  Night.mapLoad(g, run, current)
  status.last = nil
  return status
end

-- One word for status lines: walked:12:F_Opening01..F_Combat03 / kept / jump ...
function Night.text(status)
  if type(status) ~= "table" then return "none" end
  local text = status.result .. ":" .. status.rooms
  if status.gated then text = text .. ":gated" end
  if status.traits then
    local names = {}
    for name in pairs(status.traits) do names[#names + 1] = name end
    table.sort(names)
    text = text .. ":traits=" .. table.concat(names, "+")
  end
  if status.noEncounter > 0 then text = text .. ":noEncounter=" .. status.noEncounter end
  if status.error then text = text .. ":" .. status.error:gsub("%s", "_"):sub(1, 600) end
  return text
end

return Night
