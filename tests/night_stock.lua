-- CLI-built nights on the installed stock scripts (doorfid, docs/milestone.md
-- §1 "本夜记录"): every night reset new / enter / door build leaves through
-- the stock exit door (ChooseNextRoomData, CreateRoom, reward choice,
-- LeaveRoom's ChooseEncounter) without the "No encounters available" assert
-- (RunLogic.lua:1071), and its records are those of a stock night.
--   texlua tests/night_stock.lua <Hades II>/Content/Scripts [trials]
local scripts = assert(arg[1], "pass the installed Content/Scripts directory")
local TRIALS = tonumber(arg[2]) or 12
local g = dofile("tests/lib/stock_world.lua")(scripts)
local Reset = assert(loadfile("tools/dual/reset.lua"))()
local Night = assert(loadfile("tools/dual/night.lua"))()
local State = assert(loadfile("tools/milestone/state.lua"))()

-- In the game, enter runs the walk in the server step and reset new in the
-- stock OnPreThingCreation, neither in a coroutine: a stock wait() inside
-- the walk would fail there ("attempt to yield from outside a coroutine").
local inWalk, waitsInWalk = false, 0
local stockWait = g.wait
g.wait = function(...) if inWalk then waitsInWalk = waitsInWalk + 1 end return stockWait(...) end
-- Nor does it start game threads (they would run on the live map: presentation, triggers).
local threadsInWalk, stockThread = {}, g.thread
g.thread = function(f, ...)
  if inWalk then
    local info = debug.getinfo(f, "S")
    threadsInWalk[#threadsInWalk + 1] = info.short_src .. ":" .. info.linedefined
  end
  return stockThread(f, ...)
end
for _, name in ipairs({ "forNew", "forEnter" }) do
  local f = Night[name]
  Night[name] = function(...)
    inWalk = true
    local ok, a = pcall(f, ...)
    inWalk = false
    if not ok then error(a, 0) end
    return a
  end
end

local failures = {}
local function check(ok, label)
  if not ok then failures[#failures + 1] = label; print("FAIL " .. label) end
  return ok
end
local function eq(actual, expected, label)
  if actual ~= expected then error((label or "assert") .. ": expected " .. tostring(expected) .. ", got " .. tostring(actual), 2) end
end

-- ---- engine side of a map load, the stock order -----------------------------
-- LoadMap -> OnPreThingCreation (RandomInit first; StartNewGame when GameState
-- is nil, RoomLogic.lua:126-155) -> OnAnyLoad -> StartRoom (its records).
local function startRoom()
  Night.enterRecords(g, g.CurrentRun, g.CurrentRun.CurrentRoom)
end
g.LoadMap = function(args)
  g.RandomInit()
  if g.GameState == nil then g.StartNewGame(args.Name) end
  startRoom()
end
-- The stock LeaveRoom records (RoomLogic.lua:4372-4395) and the next map load.
local function leaveRoom(door)
  local run, nextRoom = g.CurrentRun, door.Room
  table.insert(run.RoomHistory, run.CurrentRoom)
  g.UpdateRunHistoryCache(run, run.CurrentRoom)
  if nextRoom.Encounter == nil and nextRoom.Encounters == nil then
    if nextRoom.MultipleEncountersData ~= nil then
      g.SetupRoomMultipleEncountersData(nextRoom)
    else
      nextRoom.Encounter = g.ChooseEncounter(run, nextRoom) -- the stock assert of the bug
      g.RecordEncounter(run, nextRoom.Encounter)
    end
  end
  for _, reward in ipairs(nextRoom.CageRewards or {}) do
    reward.Encounter = g.ChooseEncounter(run, nextRoom, { LegalEncounters = g.ObstacleData.FieldsRewardCage.LegalEncounters })
    g.RecordEncounter(run, reward.Encounter)
  end
  -- StartRoom of a Fields room spawns its cages (SpawnRewardCages indexes CageRewards).
  if nextRoom.MaxCageRewards ~= nil and type(nextRoom.CageRewards) ~= "table" then
    error("Fields room " .. nextRoom.Name .. " without CageRewards (SpawnRewardCages RoomLogic.lua:5689)")
  end
  run.CurrentRoom = nextRoom
  g.RandomSetNextInitSeed()
  g.RandomInit()
  startRoom()
end
-- The stock exit doors of the current room (DoUnlockRoomExits RoomLogic.lua:3871-3960).
local function offerDoors(n)
  local run, room = g.CurrentRun, g.CurrentRun.CurrentRoom
  g.RandomSynchronize()
  local doors = {}
  for i = 1, n do doors[i] = { ObjectId = 500 + i } end
  local store = run.NextRewardStoreName or g.ChooseNextRewardStore(run)
  local chosen = {}
  for _, door in ipairs(doors) do
    local data = g.ChooseNextRoomData(run, door.ChooseRoomArgs, doors)
    door.Room = g.CreateRoom(data, { SkipChooseReward = true, SkipChooseEncounter = true, RoomOverrides = room.NextRoomOverrides })
    door.Room.RewardStoreName = door.Room.ForcedRewardStore or store
    door.Room.ChosenRewardType = g.ChooseRoomReward(run, door.Room, door.Room.RewardStoreName, chosen, { Door = door })
    if door.Room.ChosenRewardType ~= nil then
      g.SetupRoomReward(run, door.Room, chosen, { Door = door })
      table.insert(chosen, { RewardType = door.Room.ChosenRewardType, ForceLootName = door.Room.ForceLootName })
    end
    Night.cageRewards(g, run, room, door.Room)
  end
  return doors
end

-- ---- the test tools' pre-state commands --------------------------------------
local resetState = Reset.new()
resetState.State, resetState.Night = State, Night
local game = { session = {} }
Reset.install(resetState, g, function() return game end, (function() local H = assert(loadfile("src/hack/hooks.lua"))(); return { Hooks = H, reg = H.new() } end)())
local function readPreset(name)
  local f = io.open("tools/milestone/presets/" .. name .. ".lua", "rb")
  if not f then return nil end
  local text = f:read("*a"); f:close(); return text
end
local seed = 1000
-- trio reset new <map> [--preset P] / reset safe (the bare cold boot).
local function resetNew(map, preset)
  seed = seed + 1
  g.NextSeeds[1] = seed
  local writes
  if preset then writes = assert(State.loadPreset(readPreset, preset)).writes end
  local target = map == "safe" and "safe" or "new"
  local ok, request = pcall(Reset.request, resetState, g, game, target, "t" .. seed, 0, { map = map ~= "safe" and map or nil, writes = writes })
  -- The room-entry barrier's release is not part of this test.
  if resetState.request then resetState.request.finished = true end
  if not ok then error(request, 0) end
  assert(request, "reset refused")
  if request.failure then error("reset failed: " .. request.failure) end
  -- The reset's RandomInit seeds from the clock in the game; a fixed seed here.
  return request
end
-- trio enter <map> (authority-probe.lua): the night made legal for the
-- door (Night.forEnter), the room behind one offered door replaced by
-- CreateRoom(RoomData[map]), then the stock LeaveRoom.
local function enter(map, opts)
  local status
  if opts and opts.old then
    leaveRoom({ ObjectId = 600, Room = g.CreateRoom(g.RoomData[map]) })
    return
  end
  status = Night.forEnter(g, g.CurrentRun, map)
  leaveRoom({ ObjectId = 600, Room = Night.doorRoom(g, map) })
  return status
end

local function copy(v) return Reset.copy(v) end

-- Exit through the stock door TRIALS times from the current state (each trial
-- from a copy): every door's room gets an encounter (stock assert), and none
-- is a Starting room of the night's first biome (the night entered it).
-- depthChain: after the exit, keep exiting that many rooms further.
local function exits(label, depthChain)
  local baseState, baseRun = copy(g.GameState), copy(g.CurrentRun)
  local failed, starts, rooms = 0, 0, {}
  local firstError
  for i = 1, TRIALS do
    g.GameState, g.CurrentRun = copy(baseState), copy(baseRun)
    g.NextSeeds[1] = 7919 * i
    g.RandomInit()
    local ok, err = pcall(function()
      for step = 1, 1 + (depthChain or 0) do
        local doors = offerDoors(2)
        local snapshot = { copy(g.GameState), copy(g.CurrentRun) }
        for d, door in ipairs(doors) do
          local data = g.RoomData[door.Room.Name]
          if step == 1 then rooms[door.Room.Name] = (rooms[door.Room.Name] or 0) + 1 end
          if data.Starting and (data.RoomSetName == "F" or data.RoomSetName == "N") then starts = starts + 1 end
          if d < #doors then
            g.GameState, g.CurrentRun = copy(snapshot[1]), copy(snapshot[2])
            leaveRoom(door)
            g.GameState, g.CurrentRun = copy(snapshot[1]), copy(snapshot[2])
          else
            leaveRoom(door)
          end
        end
        -- A stock room is left only after its encounter (and reward) is done.
        local room = g.CurrentRun.CurrentRoom
        for _, encounter in ipairs(room.Encounters or { room.Encounter }) do
          g.CurrentRun.EncountersCompletedCache[encounter.Name] = (g.CurrentRun.EncountersCompletedCache[encounter.Name] or 0) + 1
          g.GameState.EncountersCompletedCache[encounter.Name] = (g.GameState.EncountersCompletedCache[encounter.Name] or 0) + 1
        end
      end
    end)
    if not ok then failed = failed + 1; firstError = firstError or err end
  end
  g.GameState, g.CurrentRun = baseState, baseRun
  local list = {}
  for name, n in pairs(rooms) do list[#list + 1] = name .. ":" .. n end
  table.sort(list)
  print(("  %s: %d/%d trials failed, %d opening doors; doors %s"):format(label, failed, TRIALS, starts, table.concat(list, " ")))
  if firstError then print("    first error: " .. tostring(firstError):gsub("\n.*", "")) end
  return failed, starts
end

local function history(run)
  local names = {}
  for _, room in ipairs(run.RoomHistory) do names[#names + 1] = room.Name end
  return table.concat(names, ",")
end
local function apolloUsed()
  g.GameState.UseRecord.ApolloUpgrade = 1
  g.CurrentRun.UseRecord.ApolloUpgrade = 1
end

-- ---- 1. the p3 hang, reproduced without the fix --------------------------------
print("1. reset safe + enter (no night records) + Apollo used: the stock door forces F_Opening01")
resetNew("safe")
eq(g.CurrentRun.CurrentRoom.Name, "F_Reprieve01")
enter("F_Combat01", { old = true })
apolloUsed()
local failed, starts = exits("old enter F_Combat01")
check(failed == TRIALS and starts > 0, "reproduced: every exit hits 'No encounters available for F_Opening01'")

-- ---- 2. reset safe + enter with the night made legal --------------------------
print("2. reset safe + enter <room> (Night.forEnter) + Apollo used")
for _, map in ipairs({ "F_Combat01", "F_Combat05", "F_Combat12" }) do
  resetNew("safe")
  local status = enter(map)
  apolloUsed()
  local run = g.CurrentRun
  print(("  enter %s: night=%s history=%s depth=%s/%s EnteredBiomes=%s"):format(map, Night.text(status), history(run),
    tostring(run.RunDepthCache), tostring(run.BiomeDepthCache), tostring(run.EnteredBiomes)))
  check(status.result == "walked", map .. " night walked")
  check(run.RoomHistory[1].Name:match("^F_Opening0%d$") ~= nil, map .. " night starts at the F opening")
  check(run.RoomHistory[#run.RoomHistory].Name == "F_Reprieve01", map .. " the reset room is the room before")
  check(run.RunDepthCache == #run.RoomHistory + 1, map .. " RunDepthCache from RoomHistory")
  check(run.EnteredBiomes == 1 and run.BiomesReached.F == true, map .. " F entered once")
  failed, starts = exits("enter " .. map, 3)
  check(failed == 0 and starts == 0, map .. " exits legal")
  -- A second enter in the same night: kept (offered) or a reported jump, records unchanged.
  local before = #run.RoomHistory
  local second = Night.forEnter(g, run, "F_Combat03")
  check(second.result == "kept" or second.result == "jump", map .. " second enter keeps the night (" .. second.result .. ")")
  check(#run.RoomHistory == before, map .. " second enter adds no rooms")
end

-- ---- 3. reset new <room class> for F/G/H/I, presets P0/P1/P2 ------------------
print("3. reset new <room> (Night.forNew), then the stock exit door")
local classes = {
  { "F_Opening01", "opening" }, { "F_Combat01", "walked" }, { "F_Combat07", "walked" }, { "F_Reprieve01", "walked" },
  { "F_MiniBoss01", "walked" }, { "F_Shop01", "walked" }, { "F_PreBoss01", "walked" }, { "F_Boss01", "walked" },
  { "F_PostBoss01", "walked" }, { "G_Intro", "walked" }, { "G_Combat01", "walked" }, { "G_Combat10", "walked" },
  { "G_PreBoss01", "walked" }, { "G_Boss01", "walked" }, { "H_Intro", "walked" }, { "H_Combat01", "walked" },
  { "H_Bridge01", "walked" }, { "H_PreBoss01", "walked" }, { "H_Boss01", "walked" }, { "I_Intro", "walked" },
  { "I_Combat01", "walked" }, { "I_PreBoss01", "walked" }, { "I_Boss01", "walked" },
}
local biomeIndex = { F = 1, G = 2, H = 3, I = 4 }
for _, preset in ipairs({ "P0", "P1", "P2" }) do
  for _, class in ipairs(classes) do
    local map, want = class[1], class[2]
    if g.RoomData[map] then
      local ok, err = pcall(function()
        local request = resetNew(map, preset ~= "P0" and preset or nil)
        local run = g.CurrentRun
        eq(run.CurrentRoom.Name, map, map .. " loaded")
        local label = ("%s %s"):format(preset, map)
        print(("  %s: derived=%s history=%s depth=%s/%s EnteredBiomes=%s encounter=%s"):format(label, tostring(request.derived),
          #run.RoomHistory, tostring(run.RunDepthCache), tostring(run.BiomeDepthCache), tostring(run.EnteredBiomes),
          tostring(run.CurrentRoom.Encounter and run.CurrentRoom.Encounter.Name)))
        check(tostring(request.derived):match("^" .. want) ~= nil, label .. " night " .. want .. " (" .. tostring(request.derived) .. ")")
        check(run.CurrentRoom.MaxCageRewards == nil or type(run.CurrentRoom.CageRewards) == "table", label .. " Fields room has its cage rewards")
        if want == "walked" then
          local first = g.RoomData[run.RoomHistory[1].Name]
          check(first.Starting and first.RoomSetName == "F", label .. " history starts at the F opening")
          check(run.RunDepthCache == #run.RoomHistory + 1, label .. " RunDepthCache")
          local data = g.RoomData[map]
          local entered = biomeIndex[data.RoomSetName] - ((data.BiomeStartRoom and 1) or 0)
          -- The target's own StartRoom has run (LoadMap), so a BiomeStartRoom counts itself.
          check(run.EnteredBiomes == biomeIndex[data.RoomSetName], label .. " EnteredBiomes " .. tostring(run.EnteredBiomes))
          check(entered >= 0, label)
          -- Every biome before is reached (BiomesReached.F: underworld clear records, RunLogic.lua:2090).
          for biome, index in pairs(biomeIndex) do
            check((run.BiomesReached[biome] == true) == (index <= biomeIndex[data.RoomSetName]), label .. " BiomesReached." .. biome)
          end
          check(run.RoomsEntered[run.RoomHistory[1].Name] == 1 and g.GameState.RoomsEntered[run.RoomHistory[1].Name] >= 1,
            label .. " the opening is entered in the night and lifetime records")
        end
        local f = exits(label, 2)
        check(f == 0, label .. " exits legal")
      end)
      check(ok, preset .. " " .. map .. ": " .. tostring(err))
    end
  end
end

-- ---- 4. checkpoint of a reset new night, then enter ----------------------------
print("4. reset new F_Combat01 -> copy (checkpoint) -> enter F_Combat04 -> exits")
resetNew("F_Combat01", "P1")
local saved = { copy(g.GameState), copy(g.CurrentRun) }
g.GameState, g.CurrentRun = saved[1], saved[2]
local status = enter("F_Combat04")
apolloUsed()
print("  enter F_Combat04: night=" .. Night.text(status) .. " history=" .. history(g.CurrentRun))
check(status.result == "kept", "a walked night is kept by enter")
check(exits("checkpoint enter F_Combat04", 2) == 0, "checkpoint + enter exits legal")

check(#threadsInWalk == 0, "the walk starts no game thread (" .. table.concat(threadsInWalk, ", "):sub(1, 300) .. ")")
check(waitsInWalk == 0, "the walk never calls the stock wait (" .. waitsInWalk .. ")")

if #failures > 0 then
  print(#failures .. " failure(s)")
  os.exit(1)
end
print("night_stock ok")
