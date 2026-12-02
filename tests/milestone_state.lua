-- tools/milestone/state.lua and persist.lua (M0 G2/G3) and the S0-S2 presets.
--   texlua tests/milestone_state.lua
local State = assert(loadfile("tools/milestone/state.lua"))()
local Persist = assert(loadfile("tools/milestone/persist.lua"))()

local function eq(actual, expected, label)
  if actual ~= expected then
    error((label or "assert") .. ": expected " .. tostring(expected) .. ", got " .. tostring(actual), 2)
  end
end

local function has(list, pattern, label)
  for _, line in ipairs(list or {}) do if line:find(pattern) then return line end end
  error((label or "missing") .. ": no line matching '" .. pattern .. "' in " .. table.concat(list or {}, " | "), 2)
end

local function writes(...)
  local out = {}
  for _, text in ipairs({ ... }) do out[#out + 1] = assert(State.parseAssignment(text)) end
  return out
end

-- The stock name tables the invariants consult (fake subsets).
local data = {
  RoomData = { F_Opening01 = {}, F_Combat01 = {}, I_Boss01 = {} }, HubRoomData = { Hub_Main = {} },
  EncounterData = { OpeningEmpty = {}, FIntroFight = {}, BossChronos01 = {} },
  WorldUpgradeData = { WorldUpgradeAltRunDoor = {}, WorldUpgradeQuestLog = {} },
  ResourceData = { PlantFMoly = {}, MixerFBoss = {} }, EnemyData = { Chronos = {} },
}

-- noNames: no stock name tables (the presets use names outside the fake subsets;
-- tests/milestone_presets_stock.lua checks them against the real scripts).
local function fresh(noNames)
  local runStateInit = function(run)
    run.ActivationRecord = run.ActivationRecord or {}
    run.TextLinesRecord = run.TextLinesRecord or {}
    run.RunDepthCache = run.RunDepthCache or 1
  end
  return { GameState = { TextLinesRecord = {}, WorldUpgrades = {}, WorldUpgradesAdded = {}, WorldUpgradesViewed = {},
      WorldUpgradesRevealed = {}, RunHistory = {}, CompletedRunsCache = 0, ClearedRunsCache = 0, Resources = {} },
    CurrentRun = { TextLinesRecord = {}, WorldUpgradesAdded = {} }, data = not noNames and data or nil, runStateInit = runStateInit }
end

-- Paths and values.
do
  local p = assert(State.parsePath("GameState.RunHistory[2].TextLinesRecord.ApolloFirstPickUp"))
  eq(p.root, "GameState"); eq(#p.keys, 4); eq(p.keys[2], 2); eq(p.keys[4], "ApolloFirstPickUp")
  eq(State.pathText(p.root, p.keys), "GameState.RunHistory[2].TextLinesRecord.ApolloFirstPickUp")
  eq(assert(State.parsePath('CurrentRun["odd-key"]')).keys[1], "odd-key")
  assert(not State.parsePath("MapState.X"), "only GameState and CurrentRun")
  assert(not State.parsePath("GameState..X"), "bad path")
  eq(State.parseValue("true"), true); eq(State.parseValue("false"), false); eq(State.parseValue("nil"), State.NIL)
  eq(State.parseValue("12"), 12); eq(State.parseValue("-0.5"), -0.5); eq(State.parseValue("Name_1"), "Name_1")
  eq(State.parseValue('"two words"'), "two words"); eq(type(State.parseValue("{}")), "table")
  assert(not State.parseValue("0x10"), "no hex"); assert(not State.parseValue("a b"), "no spaces unquoted")
  assert(not State.parseAssignment("GameState=1"), "cannot replace a root")
end

-- A write that keeps the invariants; get reads it back.
do
  local env = fresh()
  local ok = assert(State.apply(env, writes("GameState.TextLinesRecord.ApolloFirstPickUp=true",
    "CurrentRun.TextLinesRecord.ApolloFirstPickUp=true", "GameState.Resources.PlantFMoly=3")))
  eq(ok.writes, 3)
  eq(State.get(env, assert(State.parsePath("CurrentRun.TextLinesRecord.ApolloFirstPickUp"))), true)
  eq(env.GameState.Resources.PlantFMoly, 3)
end

-- Run records are part of lifetime records (NarrativeLogic.lua:356-357 ...): reject and roll back.
do
  local env = fresh()
  env.GameState.TextLinesRecord.Kept = true
  local ok, errors = State.apply(env, writes("GameState.Resources.PlantFMoly=2", "CurrentRun.TextLinesRecord.HecateFirstMeeting=true"))
  assert(not ok, "run line without the lifetime line")
  has(errors, "CurrentRun.TextLinesRecord.HecateFirstMeeting=true exceeds GameState.TextLinesRecord.HecateFirstMeeting=nil")
  eq(env.CurrentRun.TextLinesRecord.HecateFirstMeeting, nil, "rolled back")
  eq(env.GameState.Resources.PlantFMoly, nil, "the whole transaction rolled back")
  eq(env.GameState.TextLinesRecord.Kept, true, "untouched fields stay")
  env.GameState.EncountersCompletedCache = { OpeningEmpty = 1 }
  ok, errors = State.apply(env, writes("CurrentRun.EncountersCompletedCache.OpeningEmpty=2"))
  has(errors, "CurrentRun.EncountersCompletedCache.OpeningEmpty=2 exceeds GameState.EncountersCompletedCache.OpeningEmpty=1")
  ok, errors = State.apply(env, writes("GameState.EncountersCompletedCache.OpeningEmpty=0"))
  has(errors, "whole number >= 1")
  ok, errors = State.apply(env, writes("GameState.TextLinesRecord.X=1"))
  has(errors, "record flag is true or absent")
  ok, errors = State.apply(env, writes("GameState.EncountersCompletedCache.NotAnEncounter=1"))
  has(errors, "EncountersCompletedCache key NotAnEncounter is not a stock name")
  ok, errors = State.apply(env, writes("GameState.RoomsEntered.Hub_Main=1", "GameState.RoomsEntered.Nowhere=1"))
  has(errors, "RoomsEntered key Nowhere is not a stock name")
  assert(not errors[2], "hub maps are stock room names")
  -- HubTextLinesRecord implies TextLinesRecord of the run (NarrativeLogic.lua:357-359).
  ok, errors = State.apply(env, writes("GameState.TextLinesRecord.L=true", "CurrentRun.HubTextLinesRecord.L=true"))
  has(errors, "CurrentRun.HubTextLinesRecord.L without CurrentRun.TextLinesRecord.L")
  assert(State.apply(env, writes("GameState.TextLinesRecord.L=true", "CurrentRun.TextLinesRecord.L=true", "CurrentRun.HubTextLinesRecord.L=true")))
end

-- World upgrades: added only when viewed (GhostAdminLogic.lua:550); owned implies added.
do
  local env = fresh()
  local ok, errors = State.apply(env, writes("GameState.WorldUpgrades.WorldUpgradeAltRunDoor=true"))
  has(errors, "WorldUpgrades.WorldUpgradeAltRunDoor without WorldUpgradesAdded")
  ok, errors = State.apply(env, writes("GameState.WorldUpgrades.WorldUpgradeAltRunDoor=true", "GameState.WorldUpgradesAdded.WorldUpgradeAltRunDoor=true"))
  has(errors, "asserts it was viewed, GhostAdminLogic.lua:550")
  eq(env.GameState.WorldUpgrades.WorldUpgradeAltRunDoor, nil)
  assert(State.apply(env, writes("GameState.WorldUpgradesViewed.WorldUpgradeAltRunDoor=true", "GameState.WorldUpgradesRevealed.WorldUpgradeAltRunDoor=true",
    "GameState.WorldUpgradesAdded.WorldUpgradeAltRunDoor=true", "GameState.WorldUpgrades.WorldUpgradeAltRunDoor=true",
    "CurrentRun.WorldUpgradesAdded.WorldUpgradeAltRunDoor=true")))
  ok, errors = State.apply(env, writes("CurrentRun.WorldUpgradesAdded.WorldUpgradeQuestLog=true"))
  has(errors, "CurrentRun.WorldUpgradesAdded.WorldUpgradeQuestLog=true exceeds")
  ok, errors = State.apply(env, writes("GameState.WorldUpgradesViewed.Nope=true"))
  has(errors, "world upgrade Nope is not a stock name")
end

-- Resources: numbers >= 0 with stock names.
do
  local env = fresh()
  local ok, errors = State.apply(env, writes("GameState.Resources.PlantFMoly=-1"))
  has(errors, "a number >= 0")
  ok, errors = State.apply(env, writes("GameState.Resources.Gold=3"))
  has(errors, "resource Gold is not a stock name")
end

-- Run history: caches are derived (RunLogic.lua:1848,1941,2015); entries become stock run tables.
do
  local env = fresh()
  local ok, errors = State.apply(env, writes("GameState.CompletedRunsCache=1"))
  has(errors, "derived from RunHistory")
  ok = assert(State.apply(env, writes("GameState.RunHistory[1].RunResult=2", "GameState.RunHistory[2].RunResult=1",
    "GameState.RunHistory[2].Cleared=true")))
  eq(env.GameState.CompletedRunsCache, 2, "recomputed")
  eq(env.GameState.ClearedRunsCache, 1); eq(env.GameState.ClearedUnderworldRunsCache, 1); eq(env.GameState.ClearedSurfaceRunsCache, 0)
  eq(type(env.GameState.RunHistory[1].Hero), "table", "Hero table (SaveLogic.lua:150)")
  eq(type(env.GameState.RunHistory[2].ActivationRecord), "table", "stock RunStateInit ran on the entry (EventLogic.lua:406)")
  ok, errors = State.apply(env, writes("GameState.RunHistory[4].RunResult=2"))
  has(errors, "without holes")
  eq(env.GameState.RunHistory[4], nil, "rolled back"); eq(env.GameState.CompletedRunsCache, 2)
  ok, errors = State.apply(env, writes("GameState.RunHistory[3].RunResult=99"))
  has(errors, "RunHistory%[3%]%.RunResult=99 is not a RunResultData value")
  eq(#env.GameState.RunHistory, 2, "rolled back")
  -- Deleting the last run recomputes the caches again.
  assert(State.apply(env, writes("GameState.RunHistory[2]=nil")))
  eq(env.GameState.CompletedRunsCache, 1); eq(env.GameState.ClearedRunsCache, 0)
end

-- {} makes sure a table exists and never clears one; a non-table on the path is an error.
do
  local env = fresh()
  env.GameState.CookStatus = { [558175] = { TimeRemaining = 3 } }
  assert(State.apply(env, writes("GameState.CookStatus={}", "GameState.QuestsViewed={}")))
  eq(env.GameState.CookStatus[558175].TimeRemaining, 3); eq(type(env.GameState.QuestsViewed), "table")
  local ok, errors = State.apply(env, writes("GameState.CompletedRunsCache2=1", "GameState.CompletedRunsCache2.X=1"))
  has(errors, "GameState.CompletedRunsCache2 is number, not a table")
  eq(env.GameState.CompletedRunsCache2, nil, "rolled back")
  -- Phase filter: only the writes of one root.
  local errs0
  ok, errs0 = State.apply(env, writes("GameState.TextLinesRecord.A=true", "CurrentRun.TextLinesRecord.A=true"), { root = "GameState" })
  assert(ok, table.concat(errs0 or {}, "; "))
  eq(ok.writes, 1); eq(env.CurrentRun.TextLinesRecord.A, nil)
end

-- Presets: cumulative chains from tools/milestone/presets.
local function readPreset(name)
  local f = io.open("tools/milestone/presets/" .. name .. ".lua", "rb")
  if not f then return nil end
  local text = f:read("*a"); f:close(); return text
end
do
  local chain = assert(State.loadPreset(readPreset, "P2"))
  eq(table.concat(chain.names, ","), "P0,P1-pre,P1,P2a,P2")
  local env = fresh(true)
  local ok = assert(State.apply(env, chain.writes))
  assert(ok.writes > 30, "writes " .. ok.writes)
  local gs = env.GameState
  eq(#gs.RunHistory, 2); eq(gs.CompletedRunsCache, 2); eq(gs.ClearedRunsCache, 1); eq(gs.ClearedUnderworldRunsCache, 1)
  eq(gs.RunHistory[2].TextLinesRecord.HecateAboutChronosBossW01, true, "P2 merges into the P2a run")
  eq(gs.RunHistory[2].TextLinesRecord.ZagreusPastFirstMeeting, true)
  eq(gs.TextLinesRecord.ApolloFirstPickUp, true, "P1-pre")
  eq(gs.TextLinesRecord.HecateAboutChronosBossW01, true)
  eq(gs.LastBossHealthBarRecord.Chronos, 0)
  eq(gs.EncountersCompletedCache.FCastTutorialFight, 1)
  -- Every S0-S2 preset is valid on a fresh state (what reset new checks first).
  for _, name in ipairs({ "P0", "P1-pre", "P1", "P2a", "P2" }) do
    local c = assert(State.loadPreset(readPreset, name))
    local valid, errs = State.validate(c.writes, nil)
    assert(valid, name .. ": " .. table.concat(errs or {}, "; "))
  end
  local p2a = assert(State.loadPreset(readPreset, "P2a"))
  local env2 = fresh(true)
  assert(State.apply(env2, p2a.writes))
  eq(env2.GameState.TextLinesRecord.HecateAboutChronosBossW01, nil, "P2a stops before the hub line")
  -- Bad presets.
  local files = { A = 'return { base = "B" }', B = 'return { base = "A" }', C = 'return { Junk = 1 }', D = 'return os.exit()',
    E = 'return { GameState = { CompletedRunsCache = 3 } }' }
  local read = function(n) return files[n] end
  assert(select(2, State.loadPreset(read, "A")):match("cycle"))
  assert(select(2, State.loadPreset(read, "C")):match("unknown key Junk"))
  assert(select(2, State.loadPreset(read, "D")):match("preset D"), "no globals in a preset")
  assert(select(2, State.loadPreset(read, "Z")):match("no preset Z"))
  local e = assert(State.loadPreset(read, "E"))
  local _, errs = State.validate(e.writes, nil)
  has(errs, "derived from RunHistory")
end

-- Dump: key fields, cumulative against a base, round trip through apply.
do
  local chain = assert(State.loadPreset(readPreset, "P2"))
  local env = fresh(true)
  assert(State.apply(env, chain.writes))
  -- Progress after P2: one more line and an upgrade bought.
  assert(State.apply(env, writes("GameState.TextLinesRecord.HecateAboutHermes01=true", "GameState.WorldUpgradesViewed.WorldUpgradeQuestLog=true",
    "GameState.WorldUpgradesAdded.WorldUpgradeQuestLog=true", "GameState.WorldUpgrades.WorldUpgradeQuestLog=true", "GameState.Resources.PlantFMoly=4")))
  local text = State.dump(env, { base = "P2", baseWrites = chain.writes, header = { "test dump" } })
  assert(text:match("^%-%- test dump\nreturn {\n  base = \"P2\",\n"), text)
  assert(text:find("HecateAboutHermes01 = true", 1, true), text)
  assert(not text:find("ApolloFirstPickUp", 1, true), "base fields are not repeated:\n" .. text)
  assert(not text:find("PlantFMoly", 1, true), "resources are not in presets")
  assert(not text:find("CompletedRunsCache", 1, true), "derived caches are not dumped")
  -- The dump is a preset: base chain + dump rebuilds the same key fields.
  local files = setmetatable({ P3x = text }, { __index = function(_, n) return readPreset(n) end })
  local again = assert(State.loadPreset(function(n) return files[n] end, "P3x"))
  local env2 = fresh(true)
  assert(State.apply(env2, again.writes))
  local full1 = State.dump(env, {})
  local full2 = State.dump(env2, {})
  eq(full2, full1, "round trip")
  -- --run adds CurrentRun records; paths add any field.
  env.CurrentRun.RemainingClockworkGoals = 0
  local withRun = State.dump(env, { run = true, paths = { assert(State.parsePath("GameState.Resources.PlantFMoly")) } })
  assert(withRun:find("RemainingClockworkGoals = 0", 1, true), withRun)
  assert(withRun:find("PlantFMoly = 4", 1, true), withRun)
end

-- Dump against a cold boot: stock automatic unlocks and the tables RunStateInit
-- adds to RunHistory entries are part of the base, not of the dump.
do
  local function boot()
    local e = fresh(true)
    e.GameState.WorldUpgrades.Cosmetic_Auto = true
    e.GameState.WorldUpgradesAdded.Cosmetic_Auto = true
    e.GameState.WorldUpgradesViewed.Cosmetic_Auto = true
    e.GameState.CookStatus = {}
    return e
  end
  local freshState = State.copy(boot().GameState)
  local chain = assert(State.loadPreset(readPreset, "P2"))
  local env = boot()
  assert(State.apply(env, chain.writes))
  assert(State.apply(env, writes("GameState.TextLinesRecord.HecateAboutHermes01=true")))
  local text = State.dump(env, { base = "P2", baseWrites = chain.writes, fresh = freshState })
  assert(text:find("HecateAboutHermes01 = true", 1, true), text)
  assert(not text:find("Cosmetic_Auto", 1, true), "stock unlocks are in the base:\n" .. text)
  assert(not text:find("ActivationRecord", 1, true) and not text:find("RunDepthCache", 1, true), "normalised stubs are in the base:\n" .. text)
  assert(not text:find("CookStatus", 1, true), "empty GameStateInit tables are in the base")
  -- Without a base preset the cold boot alone is the base.
  local plain = State.dump(env, { fresh = freshState })
  assert(plain:find("ApolloFirstPickUp = true", 1, true) and not plain:find("Cosmetic_Auto", 1, true), plain)
end

-- State.command: the probe channel's get/set/apply/dump on game globals, and the views.
do
  local g = { GameState = { TextLinesRecord = { A = true }, Resources = { PlantFMoly = 2 }, RunHistory = {}, CompletedRunsCache = 0,
      ClearedRunsCache = 0, WorldUpgrades = {}, WorldUpgradesAdded = {}, WorldUpgradesViewed = {} },
    CurrentRun = { CurrentRoom = { Name = "F_Combat01" }, TextLinesRecord = {}, Hero = { UntargetableFlags = {} } },
    RunStateInit = function() end, RunResultData = { UnderworldSuccess = 1, UnderworldFail = 2 } }
  local dumps = {}
  local io2 = { readPreset = readPreset, writeDump = function(n, t) dumps[n] = t; return true end, now = function() return "T" end }
  local function cmd(line)
    local w = {}
    for x in line:gmatch("%S+") do w[#w + 1] = x end
    return State.command(g, w, io2)
  end
  local ok, summary, rows = cmd("get GameState.TextLinesRecord.A GameState.Resources map credits CurrentRun.Nope")
  assert(ok, summary)
  eq(rows[1], "GameState.TextLinesRecord.A=true"); eq(rows[2], "GameState.Resources={PlantFMoly=2}")
  eq(rows[3], "map=F_Combat01"); eq(rows[4], "credits=none"); eq(rows[5], "CurrentRun.Nope=nil")
  g.CurrentHubRoom = { Name = "Hub_Main" }
  _, _, rows = cmd("get map")
  eq(rows[1], "map=Hub_Main", "the hub room first")
  g.CurrentHubRoom = nil
  g.CurrentRun.CurrentRoom.Name = "EndCredits01"
  eq(select(3, cmd("get credits"))[1], "credits=rolling")
  g.CurrentRun.PlayedTrueEnding = true
  eq(select(3, cmd("get credits"))[1], "credits=done")
  ok, summary = cmd("set GameState.TextLinesRecord.B=true CurrentRun.TextLinesRecord.B=true")
  assert(ok, summary); eq(summary, "set writes=2"); eq(g.CurrentRun.TextLinesRecord.B, true)
  ok, summary, rows = cmd("set CurrentRun.TextLinesRecord.C=true")
  assert(not ok); assert(summary:match("^rejected 1 writes: 1 violations"), summary); has(rows, "exceeds")
  ok, summary = cmd("apply P1 GameState.Resources.PlantFMoly=5")
  assert(ok, summary); assert(summary:match("preset=P0>P1%-pre>P1$"), summary)
  eq(g.GameState.CompletedRunsCache, 1); eq(g.GameState.Resources.PlantFMoly, 5)
  ok, summary = cmd("apply Missing")
  assert(not ok and summary:match("no preset Missing"), summary)
  ok, summary = cmd("dump P1x base=P1 path=GameState.Resources")
  assert(ok, summary); assert(summary:match("^dump name=P1x bytes=%d+ dropped=0$"), summary)
  assert(dumps.P1x:match('base = "P1"') and dumps.P1x:find("PlantFMoly = 5", 1, true) and dumps.P1x:find("B = true", 1, true), dumps.P1x)
  assert(dumps.P1x:find("in EndCredits01", 1, true), "header names the map")
  assert(not cmd("dump bad/name"), "preset names only")
  assert(not cmd("frobnicate"), "unknown command")
end

-- Persist: graph round trip (shared tables, cycles, odd keys and values).
do
  local shared = { n = 1.5, s = "a b%\n" }
  local root = { run = { a = shared, list = { shared, 2, "x" } }, gameState = { b = shared, [7] = true, [2.5] = false }, map = "F_Combat01",
    seed = 123456789, fn = function() end, big = 2 ^ 60, neg = -3 }
  root.run.self = root.run
  local text, skipped = Persist.encode(root)
  eq(skipped, 1, "the function is left out")
  local back = assert(Persist.decode(text))
  eq(back.map, "F_Combat01"); eq(back.seed, 123456789); eq(back.big, 2 ^ 60); eq(back.neg, -3)
  eq(back.run.self, back.run, "cycle")
  eq(back.run.a, back.gameState.b, "shared table stays shared")
  eq(back.run.list[1], back.run.a); eq(back.run.list[3], "x")
  eq(back.run.a.s, "a b%\n"); eq(back.run.a.n, 1.5)
  eq(back.gameState[7], true); eq(back.gameState[2.5], false); eq(back.fn, nil)
  assert(not Persist.decode("junk"), "header checked")
  assert(not Persist.decode(Persist.HEADER .. "\n1 s:x q:1\n"), "bad value rejected")
  eq(Persist.encode(back), (Persist.encode(back)), "deterministic per table")
end

print("milestone_state ok")
