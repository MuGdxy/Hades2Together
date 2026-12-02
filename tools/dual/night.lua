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
local Night = { MAX = 80 }
local reachedFrom

-- Stock routes (each biome's BiomeStartRoom, NextRoomSet chain):
-- F_Opening01 RoomDataF.lua:370 -> G_Intro RoomDataG.lua:1294 -> H_Intro
-- RoomDataH.lua:508 -> I_Intro RoomDataI.lua:441; N_Opening01 RoomDataN.lua:425
-- -> O_Intro -> P_Intro -> Q_Intro.
Night.ROUTES = { { "F", "G", "H", "I" }, { "N", "O", "P", "Q" } }

local function routeOf(biome)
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

-- A room whose NextRoomSet leads into another biome (F_Opening01's { "F" }
-- does not): its exit door goes to that biome's Starting room. The map's
-- door carries this (F_PostBoss01 -> G_Intro, G_PostBoss01 -> H_Intro,
-- H_PostBoss01 -> I_Intro), not RoomData: from the scripts alone the stale
-- BiomeDepthCache of the old biome also lets G_PreBoss01 (ForceAtBiomeDepthMin
-- 8) and G_MiniBoss03 be forced out of F_PostBoss01.
local function biomeExit(from)
  local sets = from.ForceNextRoomSet and { from.ForceNextRoomSet } or from.NextRoomSet
  if type(sets) ~= "table" then return nil end
  for _, set in ipairs(sets) do
    if set ~= from.RoomSetName then return sets end
  end
end

-- The rooms the stock ChooseNextRoomData (RunLogic.lua:782-857, no args) can
-- return when leaving `from`, as eligible/forced sets: whether `target` is one.
-- Forced by chance (ForceAt*DepthMin..Max) counts as possibly forced; a room
-- surely forced shuts every other non-forced room out.
--
-- relaxed: the target's own GameStateRequirements keep only the entries on
-- the night (Path/PathTrue/PathFalse under CurrentRun: depth, rooms entered,
-- encounter depth). The others are the save's content gates (GameState:
-- F_Reprieve01's WorldUpgradeErebusReprieve) or the map (RequiredMinExits
-- counts the live room's doors, F_Shop01): no walk changes them, and the CLI
-- asked for that room.
local function nightOnly(requirements)
  local kept = {}
  for _, entry in ipairs(requirements or {}) do
    local path = type(entry) == "table" and (entry.Path or entry.PathTrue or entry.PathFalse)
    if type(path) == "table" and path[1] == "CurrentRun" then kept[#kept + 1] = entry end
  end
  return kept
end

-- The stock door choice out of `from` without drawing: { eligible = {name},
-- possible = {name} (forced or forced by chance), sure = a room is surely
-- forced, any = something can be chosen }.
function Night.doorChoice(g, run, from)
  local choice = { eligible = {}, possible = {}, sure = false, any = false }
  local saved = run.CurrentRoom
  run.CurrentRoom = from
  local ok, err = pcall(function()
    if g.ForceNextRoom ~= nil and g.RoomData[g.ForceNextRoom] ~= nil then
      choice.eligible[g.ForceNextRoom], choice.any = true, true
      return
    end
    local exit = biomeExit(from)
    if exit then
      for _, set in ipairs(exit) do
        local eligible, forced = startingRooms(g, run, from, set)
        for _, data in ipairs(#forced > 0 and forced or eligible) do choice.eligible[data.Name], choice.any = true, true end
      end
      return
    end
    local fromData = dataOf(g, from)
    local names, current = {}, from
    if fromData.LinkedRoom ~= nil and fromData.LinkedRooms == nil then
      choice.eligible[fromData.LinkedRoom], choice.any = true, true
      return
    elseif fromData.LinkedRooms ~= nil then
      current = fromData
      for _, name in ipairs(g.CollapseTableOrdered(fromData.LinkedRooms)) do names[#names + 1] = name end
    else
      local sets = {}
      if from.ForceNextRoomSet ~= nil then sets = { from.ForceNextRoomSet }
      elseif from.NextRoomSet ~= nil then sets = from.NextRoomSet
      elseif from.UsePreviousRoomSet then sets = { (g.GetPreviousRoom(run) or from).RoomSetName }
      else sets = { from.RoomSetName or "F" } end
      for _, set in ipairs(sets) do
        for _, name in ipairs(g.RoomSets[set] or {}) do names[#names + 1] = name end
      end
    end
    for _, name in ipairs(names) do
      local data = g.RoomData[name]
      if g.IsRoomEligible(run, current, data) then
        choice.eligible[name], choice.any = true, true
        if withChance(g, false, g.IsRoomForced, run, current, data) then choice.sure = true end
        if withChance(g, true, g.IsRoomForced, run, current, data) then choice.possible[name] = true end
      end
    end
  end)
  run.CurrentRoom = saved
  if not ok then error(err, 0) end
  return choice
end

function Night.offered(g, run, from, target, relaxed)
  local targetData = g.RoomData[target]
  if type(from) ~= "table" or type(targetData) ~= "table" then return false end
  local requirements = targetData.GameStateRequirements
  if relaxed and requirements ~= nil then targetData.GameStateRequirements = nightOnly(requirements) end
  local ok, choice = pcall(Night.doorChoice, g, run, from)
  targetData.GameStateRequirements = requirements
  if not ok then error(choice, 0) end
  if not choice.eligible[target] then return false end
  return not choice.sure or choice.possible[target] == true or biomeExit(from) ~= nil
    or (dataOf(g, from).LinkedRoom ~= nil and dataOf(g, from).LinkedRooms == nil)
end

-- Room-start functions that only write the night's records (the rest of a
-- room's StartUnthreadedEvents is presentation, spawning, dialogue):
-- EndBiomeRecords (RunLogic.lua:1912-1930, G/H/I_Intro) and
-- InitClockworkGoalReward (RewardLogic.lua:277-280, I_Intro: the clockwork
-- goals I rooms are chosen by).
Night.RECORD_EVENTS = { EndBiomeRecords = true, InitClockworkGoalReward = true }
-- Reward spawns that only write records: the clockwork goal
-- (RewardData.lua:57, SpawnClockworkGoalReward RewardLogic.lua:282-287).
Night.RECORD_SPAWNS = { SpawnClockworkGoalReward = true }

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
    if Night.RECORD_EVENTS[event.FunctionName] and (event.GameStateRequirements == nil
        or g.IsGameStateEligible(room, event.GameStateRequirements)) then
      g[event.FunctionName](room, event.Args)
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

-- One stock exit door out of `from` (DoUnlockRoomExits for a single door).
local function nextRoom(g, run, from)
  run.CurrentRoom = from
  g.RandomSynchronize()
  local door = { ObjectId = -1 } -- ChooseNextRoomData's otherDoors (AlwaysForceOncePerRoom)
  local data
  local exit = biomeExit(from)
  if exit then
    local eligible, forced = startingRooms(g, run, from, g.GetRandomValue(exit))
    data = #forced > 0 and g.GetRandomValue(forced) or g.GetRandomValue(eligible)
  elseif Night.doorChoice(g, run, from).any then
    data = g.ChooseNextRoomData(run, nil, { door })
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
  return room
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
    while true do
      run.CurrentRoom = room
      Night.enterRecords(g, run, room)
      rewardSpawned(g, run, room)
      status.rooms = status.rooms + 1
      status.last = room
      if reached(room) then status.result = "walked"; return end
      local _, at = routeOf(room.RoomSetName)
      if status.rooms >= Night.MAX or (at and at > k) or not at then status.result = "unreached"; return end
      local after = nextRoom(g, run, room)
      if not after then status.result = "unreached"; return end
      leave(g, run, room)
      playEncounters(g, run, after, status)
      reseed(g)
      room = after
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
    run.CurrentRoom = run.RoomHistory[#run.RoomHistory]
    g.UpdateRunHistoryCache(run)
    local offered = reachedFrom(g, run, current, map, status)
    unleave(g, run, room, undo)
    return offered
  end
  walk(g, run, route, k, withTail, status)
  if status.last then leave(g, run, status.last) end
  for _, old in ipairs(tail) do table.insert(run.RoomHistory, old) end
  run.CurrentRoom = run.RoomHistory[#run.RoomHistory] or current
  g.UpdateRunHistoryCache(run)
  run.CurrentRoom = current
  status.last = nil
  return status
end

-- One word for status lines: walked:12:F_Opening01..F_Combat03 / kept / jump ...
function Night.text(status)
  if type(status) ~= "table" then return "none" end
  local text = status.result .. ":" .. status.rooms
  if status.gated then text = text .. ":gated" end
  if status.noEncounter > 0 then text = text .. ":noEncounter=" .. status.noEncounter end
  if status.error then text = text .. ":" .. status.error:gsub("%s", "_"):sub(1, 160) end
  return text
end

return Night
