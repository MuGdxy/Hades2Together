-- Guest gate against the installed retail Lua: the stock map load path
-- (RoomLogic.lua OnAnyLoad), the stock OnUsed handler and the stock entry
-- points run unmodified under the gate in a fake engine.
--   luatex --luaonly tests/guest_gate_retail.lua <Hades II>/Content/Scripts
-- Every engine function the scripts call and no script defines is a recording
-- no-op (engine[name] counts the calls). A debug call hook counts every entry
-- into the original retail functions (body[name]); the gate must keep them at
-- 0. A negative control runs the same steps without the gate and must change
-- GameState, so the hash comparison is known to detect the change.
local scripts = arg[1] or "C:/Program Files (x86)/Steam/steamapps/common/Hades II/Content/Scripts"
local root = (arg and arg[0] or ""):match("^(.*)[/\\]tests[/\\]guest_gate_retail%.lua$") or "."

local function importModule(path)
  return assert(loadfile(root .. "/src/" .. path, "t", setmetatable({
    import = function(child) return importModule(child) end,
  }, { __index = _G })))()
end
local Gate = importModule("hack/guest_gate.lua")
local GateStatus = importModule("hack/guest_gate_status.lua")

local failed, passed = 0, 0
local function check(label, expected, actual)
  local ok = expected == actual
  print(("%s %s expected=%s actual=%s"):format(ok and "PASS" or "FAIL", label, tostring(expected), tostring(actual)))
  if ok then passed = passed + 1 else failed = failed + 1 end
end

local function read(file)
  local f = assert(io.open(scripts .. "/" .. file, "r"))
  local text = "\n" .. f:read("*a") .. "\n"
  f:close()
  return text
end

-- Loads one complete top-level retail function into g.
local function retail(g, file, name)
  local body = read(file):match("\n(function " .. name .. "%s*%b().-\nend)%s")
  assert(load(assert(body, name), "@" .. file .. "/" .. name, "t", g))()
end

-- Loads the handler function of an engine callback block (OnAnyLoad, OnUsed)
-- whose text contains `marker`.
local function handler(g, file, callback, marker)
  local text = read(file)
  for block in text:gmatch("\n" .. callback .. "%s*\n?{%s*(function%s*%b().-\n\tend)\n}") do
    if block:find(marker, 1, true) then
      return assert(load("return " .. block, "@" .. file .. "/" .. callback, "t", g))()
    end
  end
  error("no " .. callback .. " handler with " .. marker)
end

-- Globals that are tables (or nil) in the game, never engine functions.
local SAVED = { DeferredObstacleInitialization = true, ActiveEnemies = true, RequiredKillEnemies = true,
  LootObjects = true, PreviousDeathAreaRoom = true, ActiveGroupAIs = true, SurroundEnemiesAttacking = true,
  CombatPresentationDeferredHealthBars = true }
-- The stock save list (SaveLogic.lua:1-15).
local SAVE_LIST = { "GameState", "StoredGameState", "CurrentRun", "MapState", "AudioState", "CurrentHubRoom",
  "CodexStatus", "_worldTime", "_worldTimeUnmodified", "Revision", "RevisionFirstSave", "NextSeeds" }
for _, name in ipairs(SAVE_LIST) do SAVED[name] = true end

-- A canonical text of a value (sorted keys, cycles by first-visit index):
-- the test's own comparison of saved tables before and after a session.
local function canon(value, seen)
  seen = seen or { n = 0 }
  if type(value) ~= "table" then return type(value):sub(1, 1) .. tostring(value) end
  if seen[value] then return "r" .. seen[value] end
  seen.n = seen.n + 1
  seen[value] = seen.n
  local keys = {}
  for key in pairs(value) do keys[#keys + 1] = key end
  table.sort(keys, function(a, b)
    if type(a) ~= type(b) then return type(a) < type(b) end
    if type(a) == "number" or type(a) == "string" then return a < b end
    return false
  end)
  local parts = {}
  for _, key in ipairs(keys) do parts[#parts + 1] = canon(key, seen) .. "=" .. canon(value[key], seen) end
  return "{" .. table.concat(parts, ",") .. "}"
end

-- A fake engine around a set of retail functions. Returns g and the
-- recording tables.
local function world()
  local engine, body = {}, {}
  local g = {}
  g._G = g
  setmetatable(g, { __index = function(_, key)
    local value = _G[key]
    if value ~= nil then return value end
    -- Engine functions: capitalized names that are not data or save tables.
    if type(key) == "string" and key:match("^%u") and not SAVED[key] and (key:match("^Validate") or not key:match("Data$")) then
      local fn = function() engine[key] = (engine[key] or 0) + 1 end
      rawset(g, key, fn)
      return fn
    end
  end })
  g.thread = function(fn, ...) return fn(...) end
  g.wait = function() end
  g.waitUntil = function() end
  g.killTaggedThreads = function() end
  g.killWaitUntilThreads = function() end
  g.notifyExistingWaiters = function() end
  g.SetThreadWait = function() return false end
  g.IsEmpty = function(t) return next(t) == nil end
  g.ShallowCopyTable = function(t) local r = {}; for k, v in pairs(t) do r[k] = v end; return r end
  g.DeepCopyTable = function(t)
    local function copy(v) if type(v) ~= "table" then return v end; local r = {}; for k, x in pairs(v) do r[k] = copy(x) end; return r end
    return copy(t)
  end
  g.IsGameStateEligible = function() return true end
  g.GetConfigOptionValue = function() return false end
  g.IsInputAllowed = function() return true end
  g.ConfigOptionCache = {}
  g.Color = { Black = { 0, 0, 0, 1 } }
  -- Retail data the scripts read.
  g.GameState = { TotalTime = 0, GameplayTime = 0, QuestStatus = {}, QuestsCompleted = {}, AchievementsUnlocked = {}, BiomeVisits = {}, UseRecord = {},
    Resources = { MetaCurrency = 10 } }
  g.SessionState = { AchievementsUnlocked = {}, MapLoads = 1 }
  g.SessionMapState = {}
  g.QuestOrderData = { "QuestEligible" }
  g.QuestData = { QuestEligible = { Name = "QuestEligible" } }
  g.AchievementOrderData = { "AchievementEligible" }
  g.AchievementData = { AchievementEligible = { CompleteGameStateRequirements = {} } }
  g.ObstacleData = { HealthFountain = { Name = "HealthFountain", BlockExitUntilUsed = true, Activate = true,
    OnUsedFunctionName = "UseHealthFountain" } }
  g.RoomData = { F_Combat01 = { Name = "F_Combat01", PreObstacleSetupEvents = { { FunctionName = "ProbeRoomEvent" } } },
    F_Reprieve01 = { Name = "F_Reprieve01" } }
  g.HeroData = { SetupEvents = { { FunctionName = "ProbeHeroSetup" } } }
  g.HubRoomData = {
    Hub_Main = { RichPresence = "#RichPresence_Hub", LoadPackages = { "Moros" },
      OnLoadEvents = { { FunctionName = "StartDeathLoop", Args = {} }, { FunctionName = "DeathAreaRoomTransition", Args = {} } } },
    Flashback_Hub = { RichPresence = "#RichPresence_Dream" },
  }
  g.GameData = { HubMapName = "Hub_Main", MissingPackages = {} }
  g.CombatControlsDefaults = { "Attack1" }
  g.CurrentRun = { TotalTime = 0, GameplayTime = 0, BlockTimerFlags = {}, RoomCreations = {}, BiomesReached = {}, RoomHistory = {}, UseRecord = {}, BiomeUseRecord = {},
    TotalDamageTaken = 0, DamageTakenFromRecord = {},
    CurrentRoom = { Name = "F_Reprieve01", RoomCreations = {}, UseRecord = {} },
    Hero = { ObjectId = 40000, Health = 30, MaxHealth = 30, InvulnerableFlags = {}, Traits = {} } }
  g.MapState = { ActiveObstacles = {}, RoomRequiredObjects = {}, BlockTimerFlags = {} }
  g.MapStateInit = function() g.MapState = { ActiveObstacles = {}, RoomRequiredObjects = {}, BlockTimerFlags = {} } end
  g.ProbeRoomEvent = function() g.GameState.RoomEventRan = true end
  g.ProbeHeroSetup = function() g.heroSetupEvents = (g.heroSetupEvents or 0) + 1 end
  g.SetupHeroObject = function(room) g.RunEventsGeneric(g.HeroData.SetupEvents, g.CurrentRun.Hero) end
  g.UseHealthFountain = function() g.GameState.FountainUsed = true; g.CurrentRun.Hero.Health = 30 end
  g.LoadMapInternal = function(args) engine.LoadMapInternal = (engine.LoadMapInternal or 0) + 1; engine.lastMap = args.Name end
  g.StartRoom = function(_, room) g.GameState.StockStartRoom = true; g.SetupHeroObject(room) end
  g.RestoreUnlockRoomExits = function() g.GameState.StockRestore = true end
  for _, spec in ipairs({
    { "RunLogic.lua", "SetupObstacle" }, { "RunLogic.lua", "RequestSave" },
    { "QuestLogLogic.lua", "CheckQuestStatus" },
    { "AchievementLogic.lua", "CheckProgressAchievements" }, { "AchievementLogic.lua", "CheckAchievement" },
    { "EventLogic.lua", "RunEventsGeneric" }, { "EventLogic.lua", "CallFunctionName" },
    { "DeathLoopLogic.lua", "StartDeathLoop" }, { "DeathLoopLogic.lua", "DeathAreaRoomTransition" },
    { "DeathLoopLogic.lua", "DeathAreaSwitchRoom" },
    { "InteractLogic.lua", "RecordUse" }, { "InteractLogic.lua", "SacrificeHealth" },
    { "WeaponLogic.lua", "CheckAutoSprint" }, { "RunLogic.lua", "UpdateTimers" },
    { "CombatLogic.lua", "SetPlayerInvulnerable" }, { "CombatLogic.lua", "SetPlayerVulnerable" },
    { "Main.lua", "LoadMap" },
  }) do retail(g, spec[1], spec[2]) end
  g.OnAnyLoad = handler(g, "RoomLogic.lua", "OnAnyLoad", "MapStateInit()")
  g.OnUsed = handler(g, "InteractLogic.lua", "OnUsed", "RecordUse(")
  -- Original function objects, for the call hook.
  local watched = {}
  for _, list in ipairs({ Gate.ROUTED, Gate.REJECT, Gate.LOAD_REJECT, Gate.PLATFORM, Gate.PERSIST, Gate.INTERACT, Gate.SYNC_ENTRIES, Gate.LOCAL_CLAIMS }) do
    for _, name in ipairs(list) do
      local fn = rawget(g, name)
      if type(fn) == "function" then watched[fn] = name end
    end
  end
  return g, engine, body, watched
end

local function hook(body, watched, allow)
  debug.sethook(function()
    local info = debug.getinfo(2, "f")
    local name = info and watched[info.func]
    if name and not (allow and allow[name]) then body[name] = (body[name] or 0) + 1 end
  end, "c")
end

local function snapshot(g)
  local out = {}
  for _, name in ipairs(SAVE_LIST) do out[name] = canon(rawget(g, name)) end
  return out
end

local function diff(a, b, skip)
  local names = {}
  for _, name in ipairs(SAVE_LIST) do
    if a[name] ~= b[name] and not (skip and skip[name]) then names[#names + 1] = name end
  end
  return table.concat(names, ",")
end

-- The guest steps: two map loads (a combat room and Hub_Main by follow), a
-- hub without OnLoadEvents, a use of a set-up fountain, a dash, a health
-- cost, an achievement check, a hub door, a story-reset style LoadMap and
-- the platform entries called directly.
local function session(g, follow)
  g.DeferredObstacleInitialization = { [42] = "HealthFountain" }
  follow("F_Combat01")
  g.OnAnyLoad({ name = "F_Combat01" })
  local fountain = g.MapState.ActiveObstacles[42] or { Name = "HealthFountain", ObjectId = 42,
    OnUsedFunctionName = "UseHealthFountain" }
  g.OnUsed({ TriggeredByTable = fountain, triggeredById = 42 })
  g.CheckAutoSprint()
  g.SacrificeHealth({ SacrificeHealth = 3, DeductHealth = true, Silent = true, MinHealth = 1 })
  g.CheckAchievement(g.CurrentRun, { Name = "AchievementEligible" })
  g.DeathAreaSwitchRoom({ ObjectId = 77 }, { Name = "Hub_PreRun" })
  g.LoadMap({ Name = "Hub_Main" })
  g.UnlockAchievement({ Name = "AchievementEligible" })
  g.SetRichPresence({ Key = "status", Value = "x" })
  g.UpdateTimers(0.5) -- one frame of the stock clock (Main.lua:481)
  follow("Hub_Main")
  g.OnAnyLoad({ name = "Hub_Main" })
  g.OnAnyLoad({ name = "Flashback_Hub" })
end

-- ------------------------------------------------------ negative control ----
do
  local g, engine = world()
  local before = snapshot(g)
  session(g, function(name) g.CurrentRun.CurrentRoom = { Name = name, Encounter = { Name = "X" }, UseRecord = {} } end)
  local changed = diff(before, snapshot(g))
  check("control: stock session changes GameState", true, changed:find("GameState", 1, true) ~= nil)
  check("control: stock prophecy completed", "Complete", g.GameState.QuestStatus.QuestEligible)
  check("control: stock UnlockAchievement reached the engine", true, (engine.UnlockAchievement or 0) > 0)
  check("control: stock LoadMap reached the engine", true, (engine.LoadMapInternal or 0) > 0)
end

-- ------------------------------------------------------------- guest ----
do
  local g, engine, body, watched = world()
  local state = Gate.new()
  Gate.install(state, g, "test")
  local before = snapshot(g)
  local creations = canon(g.CurrentRun.RoomCreations)
  -- Retail originals the gate lets run: the follow's LoadMap, D136 S2 sandboxed
  -- StartRoom, the local hero's SetupEvents, and (D040: memory only) UpdateTimers.
  -- Any other entry into a retail original lands in body.
  hook(body, watched, { LoadMap = true, StartRoom = true, RunEventsGeneric = true, UpdateTimers = true })
  session(g, function(name)
    -- A hub map is not followed as a puppet room (D068 local mode; PatchLogic.lua:738,
    -- hub live run 3): the session still drives the hub load path below by OnAnyLoad.
    check("follow " .. name, g.HubRoomData[name] and "hub map" or "loading", Gate.follow(state, g, name))
  end)
  debug.sethook()
  local after = snapshot(g)
  -- D040: in-memory changes are no failure; only GameState (clocks
  -- only) and CurrentRun (the local hero host, the followed room) change.
  local skip = { MapState = true, AudioState = true }
  check("saved tables changed only in GameState and CurrentRun", "GameState,CurrentRun", diff(before, after, skip))
  check("run RoomCreations unchanged", creations, canon(g.CurrentRun.RoomCreations))
  -- Load path.
  check("prophecy not completed", nil, g.GameState.QuestStatus.QuestEligible)
  check("CheckQuestStatus refused (3 map loads)", 3, state.rejected.CheckQuestStatus)
  check("CheckProgressAchievements refused (3 map loads)", 3, state.rejected.CheckProgressAchievements)
  check("CheckAchievement refused", 1, state.rejected.CheckAchievement)
  check("room PreObstacleSetupEvents refused", nil, g.GameState.RoomEventRan)
  check("RunEventsGeneric refused (room events + OnUsed events)", true, (state.rejected.RunEventsGeneric or 0) >= 1)
  check("hub OnLoadEvents (StartDeathLoop) refused", 1, state.rejected.HubOnLoadEvents)
  check("StartDeathLoop never entered", nil, body.StartDeathLoop)
  check("DeathAreaRoomTransition routed", 1, state.rejected.DeathAreaRoomTransition)
  check("hero SetupEvents allowed (local hero host)", 3, g.heroSetupEvents)
  check("guest StartRoom ran for each load", 3, state.startRoom)
  check("BiomeVisits.Hub untouched", nil, g.GameState.BiomeVisits.Hub)
  check("SetupObstacle routed to its look", 1, state.rejected.SetupObstacle)
  check("fountain not in ActiveObstacles", nil, g.MapState.ActiveObstacles[42])
  check("fountain not in RoomRequiredObjects", nil, g.MapState.RoomRequiredObjects[42])
  check("fountain made unusable", true, (engine.UseableOff or 0) >= 1)
  check("fountain not bound to Lua", nil, engine.AttachLua)
  -- Platform.
  check("engine UnlockAchievement calls", nil, engine.UnlockAchievement)
  check("engine SetRichPresence calls", nil, engine.SetRichPresence)
  check("UnlockAchievement refused", 1, state.rejected.UnlockAchievement)
  check("SetRichPresence refused", 1, state.rejected.SetRichPresence)
  check("AchievementsUnlocked untouched", nil, next(g.GameState.AchievementsUnlocked))
  -- Map changes.
  check("engine map loads = follows (the hub map refused)", 1, engine.LoadMapInternal)
  check("last engine map load is the followed room", "F_Combat01", engine.lastMap)
  check("hub map follow refused and counted", 1, state.hubRefused)
  check("non-follow LoadMap refused", 1, state.rejected.LoadMap)
  check("DeathAreaSwitchRoom refused", 1, state.rejected.DeathAreaSwitchRoom)
  -- Interaction and health.
  check("RecordUse refused", 1, state.rejected.RecordUse)
  check("UseRecord untouched", nil, next(g.GameState.UseRecord))
  check("fountain use never dispatched", nil, g.GameState.FountainUsed)
  check("SacrificeHealth refused", 1, state.rejected.SacrificeHealth)
  check("hero HP", 30, g.CurrentRun.Hero.Health)
  check("CheckAutoSprint refused", 1, state.rejected.CheckAutoSprint)
  check("SprintAutoHoldDetected untouched", nil, g.GameState.SprintAutoHoldDetected)
  check("UpdateTimers runs as stock (memory-only clocks, D040)", nil, state.rejected.UpdateTimers)
  check("GameState.TotalTime advanced by the frame", 0.5, g.GameState.TotalTime)
  check("D040 persistence entries refused", 0, GateStatus.total(state, Gate.PERSIST))
  -- Body proof: no retail original was entered.
  local entered = {}
  for name, n in pairs(body) do entered[#entered + 1] = name .. "=" .. n end
  table.sort(entered)
  check("retail originals entered (call hook)", "", table.concat(entered, ","))
  local lines = {}
  GateStatus.lines(state, g, lines)
  local text = table.concat(lines, "\n")
  check("status gateLoadPath line", true, text:find("gateLoadPath HubOnLoadEvents=1 DeathAreaRoomTransition=1", 1, true) ~= nil)
  check("status gateRejected all zero", true,
    text:find("gateRejected StartEncounter=0 SetupUnit=0 Kill=0 SpawnRoomReward=0 UnlockRoomExits=0 "
      .. "SetupPreActivatedEnemies=0 LeaveRoom=0 DamageHero=0 PlayTextLines=0 PlayTextLine=0 "
      .. "RestoreUnlockRoomExits=0", 1, true) ~= nil)
  check("status gatePersist all zero", true,
    text:find("gatePersist RequestSave=0 SaveCheckpoint=0 Save=0 savebinary=0 ValidateCheckpoint=0 "
      .. "InvalidateCheckpoint=0 SaveProfile=0 SetConfigOption=0 total=0", 1, true) ~= nil)
  Gate.uninstall(state, g)
  check("uninstall restores retail StartDeathLoop", true, watched[rawget(g, "StartDeathLoop")] == "StartDeathLoop")
end

print(("%d passed, %d failed"):format(passed, failed))
os.exit(failed == 0 and 0 or 1)
