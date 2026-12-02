-- reset new Hub_Main|Hub_PreRun on the installed stock scripts (M0 G4,
-- docs/milestone.md §8): the hub pre-state is the state retail's own way into
-- the hub leaves.
--   texlua tests/hub_stock.lua <Hades II>/Content/Scripts
-- Reference ("stock"): a night built as reset new <room> builds it, then the
-- stock KillHero (its DeathPresentation, the death dialogue, replaced by a
-- no-op: T3's subject, not the pre-state's), its LoadMap caught; then the stock
-- map load handlers (OnPreThingCreation, OnAnyLoad) of the death map, and for
-- Hub_PreRun the stock DeathAreaSwitchRoom of Hub_Main's PreRunExit door and
-- the stock load of Hub_PreRun.
-- Under test ("reset"): trio reset new <hub> --night <room> [--cleared]
-- through the reset hooks (tools/dual/reset.lua) and the same stock handlers.
-- Both start from the same seed; every GameState and CurrentRun leaf is compared.
local scripts = assert(arg[1], "pass the installed Content/Scripts directory")
local g = dofile("tests/lib/stock_world.lua")(scripts)
local Reset = assert(loadfile("tools/dual/reset.lua"))()
local Night = assert(loadfile("tools/dual/night.lua"))()
Night.DOORS = assert(loadfile("tools/dual/night_doors.lua"))()
local State = assert(loadfile("tools/milestone/state.lua"))()
local Hub = assert(loadfile("tools/milestone/hub.lua"))()

local failures = {}
local function check(ok, label)
  if not ok then failures[#failures + 1] = label; print("FAIL " .. label) else print("ok   " .. label) end
  return ok
end
local function eq(actual, expected, label)
  return check(actual == expected, label .. " (expected " .. tostring(expected) .. ", got " .. tostring(actual) .. ")")
end

-- ---- the engine side of a map load ------------------------------------------
-- The map load handlers read the window size (UpdateConfigOptionCache, RunLogic.lua:2478).
local configValue = g.GetConfigOptionValue
g.GetConfigOptionValue = function(args)
  if args.Name == "X" then return 1920 elseif args.Name == "Y" then return 1080 end
  return configValue(args)
end
local loads = {}
local function runLoad(name)
  loads[#loads + 1] = name
  for _, fn in ipairs(g.Handlers.OnPreThingCreation) do fn({ name = name }) end
  -- A RoomData map would start its room here (StartRoom): only hub loads are run.
  if g.RoomData[name] == nil then
    for _, fn in ipairs(g.Handlers.OnAnyLoad) do fn({ name = name }) end
  end
end
local pendingLoad
g.LoadMap = function(args) pendingLoad = args.Name end
local saves = {}
g.RequestSave = function(args) saves[#saves + 1] = args.StartNextMap end
-- The hero setup of a load: the engine assigns the map's player unit.
g.GetIdsByType = function() return { 40000 } end
g.GetIds = function() return {} end
-- The stock DeathAreaRoomTransition and StartDeathLoop wait on presentation and input.
g.waitUntil = function() end
-- The hub map's population (DeathAreaRoomTransition DeathLoopLogic.lua:368-378:
-- the room's StartUnthreadedEvents, RunEvents, AssignObstacles, inspect points,
-- triggers) needs the map's objects, which the engine doubles do not have.
-- It runs the same in both paths (the same stock handler after the same
-- pre-load state), so it is left out of both; the comparison is of what
-- leads into it.
local stockRunEventsGeneric = g.RunEventsGeneric
g.RunEventsGeneric = function(events, source, ...)
  if g.CurrentHubRoom ~= nil and source == g.CurrentHubRoom and events == source.StartUnthreadedEvents then return end
  return stockRunEventsGeneric(events, source, ...)
end
-- Their presentation (camera, portraits, voice) likewise.
for _, name in ipairs({ "RunEvents", "AssignObstacles", "CheckInspectPoints", "StartTriggers", "StartRoomPreLoadBinks",
    "StartDeathLoopPresentation", "HubPostCreditsStartPresentation", "HubPostStoryResetStartPresentation",
    "StartRoomPresentation", "LeaveHubRoomPresentation", "SetupCamera" }) do
  g[name] = function() end
end
-- The death dialogue and its presentation (T3's subject, not the pre-state).
local deathPresentations = 0
g.DeathPresentation = function() deathPresentations = deathPresentations + 1 end

local resetState = Reset.new()
resetState.State, resetState.Night, resetState.Hub = State, Night, Hub
local game = { session = {} }
local H = assert(loadfile("src/hack/hooks.lua"))()
Reset.install(resetState, g, function() return game end, { Hooks = H, reg = H.new() })
local function readPreset(name)
  local f = io.open("tools/milestone/presets/" .. name .. ".lua", "rb")
  if not f then return nil end
  local text = f:read("*a"); f:close(); return text
end

-- The cold boot of reset new: RandomInit (the reset hook applies the pending
-- reset), then the stock StartNewGame when GameState is nil.
local function request(map, opts, seed)
  g.NextSeeds[1] = seed
  if resetState.request then resetState.request.finished = true end -- the previous reset is done
  local ok, req, why = pcall(Reset.request, resetState, g, game, "new", "t" .. seed, 0, opts)
  assert(ok and req, tostring(req) .. " " .. tostring(why))
  return req
end

-- ---- comparison ---------------------------------------------------------------
-- Derived lists the stock code builds by walking a hash table with pairs: their
-- element order is the hash order, which differs between processes (Lua 5.3
-- randomizes it), so they are compared as multisets, not by position. Each with
-- its retail source:
--   CurrentRun.Hero.AllLinkedWeaponsCache  TraitLogic.lua:602
--     AddLinkedWeapons(GetAllKeys(CurrentRun.Hero.Weapons)), GetAllKeys = pairs over Weapons
local SET_LISTS = {
  [".CurrentRun.Hero.AllLinkedWeaponsCache"] = "TraitLogic.lua:602",
}
local function multiset(list)
  local items = {}
  for _, v in pairs(list) do items[#items + 1] = tostring(v) end
  table.sort(items)
  return "<set " .. table.concat(items, ",") .. ">"
end

local function leaves(value, prefix, out, seen, depth)
  if type(value) ~= "table" then out[prefix] = type(value) == "function" and "function" or tostring(value); return end
  if SET_LISTS[prefix] then out[prefix] = multiset(value); return end
  if seen[value] then out[prefix] = "<ref " .. seen[value] .. ">"; return end
  seen[value] = prefix
  if depth > 8 then out[prefix] = "<deep>"; return end
  -- Sorted, so a table reached by two paths is named by the same one in both worlds.
  local keys = {}
  for k in pairs(value) do
    if type(k) == "string" or type(k) == "number" then keys[#keys + 1] = k end
  end
  table.sort(keys, function(a, b)
    if type(a) ~= type(b) then return type(a) == "number" end
    return a < b
  end)
  for _, k in ipairs(keys) do leaves(value[k], prefix .. "." .. tostring(k), out, seen, depth + 1) end
end
-- Runtime-only fields (object ids of the loaded map, clocks), and the
-- requirement definitions inside room copies: stock code writes into the
-- shared data tables (SetupRunData of every StartNewRun appends RoomDataI's
-- DebugOnly "Append" requirement again, RoomDataI.lua:425-437; requirement
-- evaluation fills in FunctionArgs defaults), so a room copy differs by what
-- this process ran before it was copied.
local IGNORE = { "%.ObjectId$", "Time$", "%.SessionId", "%.RunSeed", "^%.CurrentRun%.RoomHistory%.%d+%..*Requirements%." }
local function ignored(path)
  for _, p in ipairs(IGNORE) do if path:match(p) then return true end end
end
local function diff(a, b)
  local la, lb = {}, {}
  leaves(a, "", la, {}, 0)
  leaves(b, "", lb, {}, 0)
  local out = {}
  for k, v in pairs(la) do if lb[k] ~= v and not ignored(k) then out[#out + 1] = k .. " stock=" .. v .. " reset=" .. tostring(lb[k]) end end
  for k, v in pairs(lb) do if la[k] == nil and not ignored(k) then out[#out + 1] = k .. " stock=nil reset=" .. v end end
  table.sort(out)
  return out
end
local function world()
  return { GameState = Reset.copy(g.GameState), CurrentRun = Reset.copy(g.CurrentRun),
    hub = g.CurrentHubRoom and g.CurrentHubRoom.Name, previous = g.PreviousDeathAreaRoom and g.PreviousDeathAreaRoom.Name }
end
local function report(label, list, allowed)
  local unexpected = {}
  for _, line in ipairs(list) do
    local ok = false
    for _, p in ipairs(allowed or {}) do if line:match(p) then ok = true end end
    if not ok then unexpected[#unexpected + 1] = line end
  end
  if #unexpected > 0 then
    print("  differences (" .. #unexpected .. "):")
    for i = 1, math.min(#unexpected, 40) do print("    " .. unexpected[i]) end
  end
  check(#unexpected == 0, label)
end

do
  local a, b, c = {}, {}, {}
  leaves({ CurrentRun = { Hero = { AllLinkedWeaponsCache = { "WeaponSprint", "WeaponStaffSwing" } } } }, "", a, {}, 0)
  leaves({ CurrentRun = { Hero = { AllLinkedWeaponsCache = { "WeaponStaffSwing", "WeaponSprint" } } } }, "", b, {}, 0)
  leaves({ CurrentRun = { Hero = { AllLinkedWeaponsCache = { "WeaponStaffSwing", "WeaponDagger" } } } }, "", c, {}, 0)
  local key = ".CurrentRun.Hero.AllLinkedWeaponsCache"
  check(a[key] == b[key], "a set list: the same elements in another order compare equal")
  check(a[key] ~= c[key], "a set list: a different element still differs")
end

-- ---- stock reference ------------------------------------------------------------
-- A night as reset new <room> makes it (no hooks: the reset's night walk and
-- preset writes), its StartRoom records, then the stock KillHero and the death map load.
local function stockNight(night, preset, seed, cleared)
  -- Achievements are sent once per session (AchievementLogic.lua:19); each path is a session.
  g.SessionState.AchievementsUnlocked = {}
  local writes = preset and assert(State.loadPreset(readPreset, preset)).writes or nil
  request(night, { map = night, writes = writes }, seed)
  resetState.request.finished = true
  -- The stock OnPreThingCreation of the night room (RandomInit applies the reset, then StartNewGame).
  for _, fn in ipairs(g.Handlers.OnPreThingCreation) do fn({ name = night }) end
  assert(not resetState.request.failure, tostring(resetState.request.failure))
  local run = g.CurrentRun
  Night.enterRecords(g, run, run.CurrentRoom)
  run.CurrentRoom.SpawnThreads = run.CurrentRoom.SpawnThreads or {} -- StartRoom's
  -- The night room's OnAnyLoad (RoomLogic.lua:181-192).
  g.MapStateInit()
  g.ActiveEnemies, g.RequiredKillEnemies, g.ActiveGroupAIs, g.SurroundEnemiesAttacking, g.LootObjects = {}, {}, {}, {}, {}
  g.MapState.RoomRequiredObjects = {}
  if cleared then g.RecordRunCleared() end
  pendingLoad = nil
  g.KillHero(run.Hero, {})
  return pendingLoad
end

local function resetHub(target, night, preset, seed, cleared)
  g.SessionState.AchievementsUnlocked = {}
  local writes = preset and assert(State.loadPreset(readPreset, preset)).writes or nil
  local req = request(target, { map = target, writes = writes, night = night, cleared = cleared }, seed)
  eq(req.map, target, target .. " request map")
  -- The stock handler of the load: StartNewGame(<hub>) when GameState is nil.
  runLoad(target)
  return req
end

-- 1. Hub_Main after a lost night (P1-pre: the first return to the hub).
for _, case in ipairs({ { "F_Combat05", "P1-pre", false }, { "G_Combat03", "P1", false }, { "I_PostBoss01", "P1", true } }) do
  local night, preset, cleared = case[1], case[2], case[3]
  local tag = "Hub_Main after " .. night .. (cleared and " (cleared)" or "") .. " " .. preset
  g.GameState, g.CurrentRun, g.CurrentHubRoom, g.PreviousDeathAreaRoom = nil, nil, nil, nil
  local deathMap = stockNight(night, preset, 4242, cleared)
  eq(deathMap, "Hub_Main", tag .. ": stock KillHero loads Hub_Main")
  runLoad(deathMap)
  local stock = world()

  g.GameState, g.CurrentRun, g.CurrentHubRoom, g.PreviousDeathAreaRoom = nil, nil, nil, nil
  local req = resetHub("Hub_Main", night, preset, 4242, cleared)
  check(req.failure == nil, tag .. ": no failure (" .. tostring(req.failure) .. ")")
  check(tostring(req.hub):match("^ended:" .. night .. ":deathMap=Hub_Main") ~= nil, tag .. ": status " .. tostring(req.hub))
  local mine = world()
  eq(mine.hub, "Hub_Main", tag .. ": CurrentHubRoom")
  eq(g.CurrentRun.Hero.IsDead, true, tag .. ": the hero is dead (retail's hub hero)")
  eq(g.CurrentRun.RoomHistory[#g.CurrentRun.RoomHistory].Name, night, tag .. ": the night room is the last in RoomHistory")
  eq(g.GameState.BiomeVisits.Hub, stock.GameState.BiomeVisits.Hub, tag .. ": StartDeathLoop counted the visit")
  eq(g.GameState.CompletedRunsCache, stock.GameState.CompletedRunsCache, tag .. ": CompletedRunsCache (EndRun only at departure)")
  eq(g.CurrentRun.Cleared, stock.CurrentRun.Cleared, tag .. ": Cleared")
  eq(g.GameState.ClearedRunsCache, stock.GameState.ClearedRunsCache, tag .. ": ClearedRunsCache")
  report(tag .. ": every GameState and CurrentRun leaf equals the stock death", diff(stock, mine))
  -- The entry checkpoint is the hub's (a retail death save loads it).
  eq(resetState.entry and resetState.entry.map, "Hub_Main", tag .. ": entry checkpoint")
end

-- 2. Hub_PreRun: Hub_Main, then its PreRunExit door.
do
  local night, preset = "F_Combat05", "P1"
  local tag = "Hub_PreRun after " .. night
  g.GameState, g.CurrentRun, g.CurrentHubRoom, g.PreviousDeathAreaRoom = nil, nil, nil, nil
  runLoad(stockNight(night, preset, 777))
  local door = g.HubRoomData.Hub_Main.ObstacleData[Hub.PRERUN_DOOR]
  pendingLoad = nil
  g.DeathAreaSwitchRoom({ ObjectId = Hub.PRERUN_DOOR }, door.OnUsedFunctionArgs)
  eq(pendingLoad, "Hub_PreRun", tag .. ": the stock door loads Hub_PreRun")
  eq(saves[#saves], "Hub_PreRun", tag .. ": the stock door saves for Hub_PreRun")
  runLoad(pendingLoad)
  local stock = world()

  g.GameState, g.CurrentRun, g.CurrentHubRoom, g.PreviousDeathAreaRoom = nil, nil, nil, nil
  local req = resetHub("Hub_PreRun", night, preset, 777)
  check(req.failure == nil, tag .. ": no failure (" .. tostring(req.failure) .. ")")
  check(tostring(req.hub):match(":switched=Hub_Main$") ~= nil, tag .. ": status " .. tostring(req.hub))
  local mine = world()
  eq(mine.hub, "Hub_PreRun", tag .. ": CurrentHubRoom")
  eq(mine.previous, "Hub_Main", tag .. ": PreviousDeathAreaRoom")
  eq(g.CurrentRun.NextHeroStartPoint, 40009, tag .. ": the door's hero start point")
  report(tag .. ": every GameState and CurrentRun leaf equals the stock door", diff(stock, mine))
  eq(resetState.entry and resetState.entry.hub and resetState.entry.hub.current, "Hub_Main",
    tag .. ": the entry checkpoint keeps the hub door's session (CurrentHubRoom = Hub_Main)")
end

-- 3. A hub checkpoint: saved in the hub, restored by a fresh load.
do
  g.GameState, g.CurrentRun, g.CurrentHubRoom, g.PreviousDeathAreaRoom = nil, nil, nil, nil
  resetHub("Hub_PreRun", "F_Combat05", "P1", 99)
  resetState.request.finished = true
  local phase, why = Reset.save(resetState, g, "hubPre")
  eq(phase, "hub", "checkpoint save in the hub (" .. tostring(why) .. ")")
  local before = world()
  g.GameState.Resources.MetaCurrency = 999
  local req = assert(Reset.request(resetState, g, game, "hubPre", "cp", 0))
  eq(req.isHub, true, "hub checkpoint request is a hub load")
  runLoad("Hub_PreRun")
  eq(g.CurrentHubRoom and g.CurrentHubRoom.Name, "Hub_PreRun", "restored into Hub_PreRun")
  eq(g.PreviousDeathAreaRoom and g.PreviousDeathAreaRoom.Name, "Hub_Main", "restored the door's PreviousDeathAreaRoom")
  -- A load of a saved GameState is a legal load: the direct-load flag (set by
  -- the cold boot's handler after the save point, RoomLogic.lua:149-152) is not in it.
  report("restored state equals the saved one", diff(before, world()), { "^%.GameState%.IllegalConversationModification " })
end

-- 4. Refusals before anything loads.
do
  local function refused(opts, pattern, label)
    local ok, err = Reset.request(resetState, g, game, "new", "r", 0, opts)
    check(ok == nil and tostring(err):match(pattern) ~= nil, label .. " (" .. tostring(err) .. ")")
  end
  resetState.request = nil
  refused({ map = "Flashback_DeathArea" }, "not reachable", "other hub maps are refused")
  refused({ map = "Hub_Main", night = "Hub_PreRun" }, "night room", "a hub night room is refused")
  refused({ map = "Hub_Main", night = "Nowhere" }, "night room", "an unknown night room is refused")
  refused({ map = "F_Combat01", night = "F_Opening01" }, "options of a hub target", "night= on a room target is refused")
  refused({ map = "F_Combat01", cleared = true }, "options of a hub target", "cleared on a room target is refused")
end

print(#failures == 0 and "hub_stock: all passed" or ("hub_stock: " .. #failures .. " failed"))
os.exit(#failures == 0 and 0 or 1)
