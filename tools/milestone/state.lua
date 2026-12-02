-- Test-only milestone pre-states (docs/milestone.md, M0 G2, D035): write stock
-- GameState / CurrentRun fields, apply cumulative area presets, dump the key
-- fields as a preset. tools/dual/plugin.ps1 stages this file on the trio
-- server as dual_state.lua; tools/dual/authority-probe.lua and reset.lua drive
-- it. Never part of src/ (D029); guests never load it (D040).
--
-- A write is { root = "GameState"|"CurrentRun", keys = {...}, value = v }.
-- Writes are applied in one transaction: every write, then the stock
-- normalisation of run history stubs, then the invariants below over what was
-- touched. A violation rolls every write back and returns the reasons.
--
-- Stock invariants kept (Hades II v1.143476 scripts):
--   records   CurrentRun.<F>[k] is part of GameState.<F>[k]: the stock writes
--             both together, so a run value never exceeds the lifetime value:
--             TextLinesRecord NarrativeLogic.lua:356-357, UseRecord
--             InteractLogic.lua:295-296, EnemyKills CombatLogic.lua:2908-2909,
--             RoomsEntered RoomLogic.lua:1086-1087, RoomCountCache
--             RunLogic.lua:1874-1876, EncountersOccurredCache RoomLogic.lua:4455-4456,
--             EncountersCompletedCache RoomLogic.lua:1926-1927, SpeechRecord
--             AudioLogic.lua:857-864, WorldUpgradesAdded GhostAdminLogic.lua:555-556.
--             CurrentRun.HubTextLinesRecord[k] implies CurrentRun.TextLinesRecord[k]
--             (NarrativeLogic.lua:357-359).
--   upgrades  GameState.WorldUpgrades[k] implies WorldUpgradesAdded[k] (AddWorldUpgrade
--             and UnlockWorldUpgrade set both, GhostAdminLogic.lua:553-563), and
--             WorldUpgradesAdded[k] implies WorldUpgradesViewed[k] (the DebugAssert of
--             AddWorldUpgrade, GhostAdminLogic.lua:550; UnlockWorldUpgrade :564).
--   runs      GameState.CompletedRunsCache = #RunHistory (EndRun RunLogic.lua:1848-1849,
--             GetCompletedRuns :1940-1942); Cleared/ClearedUnderworld/ClearedSurface
--             RunsCache count the successful runs (RunLogic.lua:1971-2018). These
--             caches are never written directly: a RunHistory write recomputes them.
--             Every RunHistory entry is a run table as StartNewRun builds it:
--             RunStateInit tables (RunLogic.lua:326) and a Hero table (StripRunForSave
--             SaveLogic.lua:150 and EventLogic.lua:406 index them on the last run).
--   names     keys of name-indexed tables must be stock names when the stock table
--             is known (ResourceData, EncounterData, RoomData/HubRoomData,
--             WorldUpgradeData, EnemyData); resources are numbers >= 0.

local State = {}

-- The value that deletes a field (`--set path=nil`).
State.NIL = setmetatable({}, { __tostring = function() return "nil" end })

local ROOTS = { GameState = true, CurrentRun = true }

local RECORDS = {
  TextLinesRecord = { kind = "flag" },
  UseRecord = { kind = "count" },
  EnemyKills = { kind = "count", names = "EnemyData" },
  RoomsEntered = { kind = "count", names = "Rooms" },
  RoomCountCache = { kind = "count", names = "Rooms" },
  EncountersOccurredCache = { kind = "count", names = "EncounterData" },
  EncountersCompletedCache = { kind = "count", names = "EncounterData" },
  SpeechRecord = { kind = "count" },
  WorldUpgradesAdded = { kind = "flag", names = "WorldUpgradeData" },
}
local UPGRADES = { WorldUpgrades = true, WorldUpgradesAdded = true, WorldUpgradesViewed = true, WorldUpgradesRevealed = true }
-- GameState caches recomputed from RunHistory (written only through RunHistory).
local DERIVED = { CompletedRunsCache = true, ClearedRunsCache = true, ClearedUnderworldRunsCache = true, ClearedSurfaceRunsCache = true }
-- RunResultData (RunHistoryData.lua:645-657).
local RESULT = { UnderworldSuccess = 1, UnderworldFail = 2, SurfaceSuccess = 3, SurfaceFail = 4, BountySuccess = 5, BountyFail = 6,
  UnderworldRandomBountySuccess = 7, SurfaceRandomBountySuccess = 8, DreamSuccess = 9, DreamFail = 10 }

-- What `state dump` exports by default: lifetime records and progress flags.
-- Resources are not part of a preset (M0 §4.2: each test writes the wallets it
-- needs); `--path GameState.Resources` adds them to one dump.
State.DUMP_GAMESTATE = {
  "TextLinesRecord", "UseRecord", "EnemyKills", "RoomsEntered", "RoomCountCache", "EncountersOccurredCache",
  "EncountersCompletedCache", "WorldUpgrades", "WorldUpgradesAdded", "WorldUpgradesViewed", "WorldUpgradesRevealed",
  "QuestsViewed", "QuestsCompleted", "LifetimeResourcesGained", "LastBossHealthBarRecord", "CookStatus",
  "ReachedTrueEnding", "TyphonDefeatedWithStormStop", "RunHistory",
}
-- `state dump --run` also exports these CurrentRun fields.
State.DUMP_CURRENTRUN = {
  "TextLinesRecord", "HubTextLinesRecord", "UseRecord", "EnemyKills", "RoomsEntered", "RoomCountCache",
  "EncountersOccurredCache", "EncountersCompletedCache", "WorldUpgradesAdded", "Cleared", "SpawnRecord",
  "RemainingClockworkGoals",
}
-- Fields kept of a past run when it is not the last one (the stock strip
-- whitelists, SaveLogic.lua:17-57); the game's own lists are used when present.
local RUN_KEEP = {
  "RunResult", "WeaponsCache", "TraitCache", "MetaUpgradeCostCache", "ShrineUpgradesCache", "ShrinePointsCache",
  "KeepsakeCache", "KilledByName", "EasyModeLevel", "EndingRoomName", "GameplayTime", "ActiveBounty", "VictoryMessage",
  "UsedStoryReset", "BiomeVisitOrder", "Cleared", "BountyCleared", "IsDreamRun", "DreamCleared", "BiomeStateChangeCount",
  "EncountersOccurredCache", "RoomCountCache", "RoomsEntered", "SpawnRecord", "TextLinesRecord", "WorldUpgradesAdded",
  "UseRecord", "SpeechRecord", "EnemyKills", "EncounterClearStats", "BiomesReached", "ResourcesGained", "WeaponsUnlocked",
  "NemesisTakeExitRecord", "SpecialInteractRecord",
}

local function copy(value, seen)
  if type(value) ~= "table" or value == State.NIL then return value end
  seen = seen or {}
  if seen[value] then return seen[value] end
  local out = {}
  seen[value] = out
  for k, v in pairs(value) do out[copy(k, seen)] = copy(v, seen) end
  return out
end
State.copy = copy

local function keyText(k)
  if type(k) == "number" then return "[" .. ("%d"):format(k) .. "]" end
  if type(k) == "string" and k:match("^[%a_][%w_]*$") then return "." .. k end
  return '["' .. tostring(k) .. '"]'
end

function State.pathText(root, keys)
  local parts = { root }
  for _, k in ipairs(keys) do parts[#parts + 1] = keyText(k) end
  return table.concat(parts)
end

-- "GameState.RunHistory[1].RunResult" -> { root, keys, text }.
function State.parsePath(text)
  if type(text) ~= "string" then return nil, "path must be text" end
  local root, rest = text:match("^([%a_][%w_]*)(.*)$")
  if not root or not ROOTS[root] then return nil, "path must start with GameState or CurrentRun: " .. text end
  local keys, pos = {}, 1
  while pos <= #rest do
    local name, after = rest:match("^%.([%a_][%w_]*)()", pos)
    if not name then
      local index
      index, after = rest:match("^%[(%d+)%]()", pos)
      name = index and tonumber(index)
      if not name then
        name, after = rest:match('^%["([^"%c]+)"%]()', pos)
      end
    end
    if not name then return nil, "bad path at '" .. rest:sub(pos) .. "' in " .. text end
    keys[#keys + 1], pos = name, after
  end
  return { root = root, keys = keys, text = text }
end

-- true/false/nil/{}/number/"quoted"/BareName.
function State.parseValue(text)
  if text == "true" then return true end
  if text == "false" then return false end
  if text == "nil" then return State.NIL end
  if text == "{}" then return {} end
  if type(text) ~= "string" then return nil, "bad value" end
  if text:match("^%-?%d+$") or text:match("^%-?%d*%.%d+$") then return tonumber(text) end
  local quoted = text:match('^"([^"%c]*)"$')
  if quoted then return quoted end
  if text:match("^[%a_][%w_]*$") then return text end
  return nil, "bad value '" .. text .. "' (true, false, nil, {}, a number, a name or \"text\")"
end

-- "path=value" -> write.
function State.parseAssignment(text)
  local pathText, valueText = tostring(text):match("^([^=]+)=(.*)$")
  if not pathText then return nil, "expected path=value: " .. tostring(text) end
  local path, err = State.parsePath(pathText)
  if not path then return nil, err end
  if #path.keys == 0 then return nil, "cannot replace " .. path.root .. " itself" end
  local value, verr = State.parseValue(valueText)
  if value == nil then return nil, verr end
  return { root = path.root, keys = path.keys, value = value, text = path.text }
end

local function sortedKeys(t)
  local keys = {}
  for k in pairs(t) do keys[#keys + 1] = k end
  table.sort(keys, function(a, b)
    local ta, tb = type(a), type(b)
    if ta ~= tb then return ta == "number" end
    if ta == "number" or ta == "string" then return a < b end
    return tostring(a) < tostring(b)
  end)
  return keys
end
State.sortedKeys = sortedKeys

-- Leaf writes of a preset part; an empty table is a write that makes sure the
-- table exists.
local function flatten(root, t, prefix, out)
  for _, k in ipairs(sortedKeys(t)) do
    local v = t[k]
    local keys = {}
    for i, p in ipairs(prefix) do keys[i] = p end
    keys[#keys + 1] = k
    if type(v) == "table" and next(v) ~= nil then
      flatten(root, v, keys, out)
    else
      out[#out + 1] = { root = root, keys = keys, value = type(v) == "table" and {} or v, text = State.pathText(root, keys) }
    end
  end
  return out
end
State.flatten = flatten

local PRESET_KEYS = { base = true, doc = true, GameState = true, CurrentRun = true }
State.PRESET_NAME = "^[%w_%-]+$"

-- One preset file's text -> table (data only: no globals).
function State.readPreset(text, name)
  local load = load
  local chunk, err = load(text, "=preset " .. tostring(name), "t", {})
  if not chunk then return nil, "preset " .. tostring(name) .. ": " .. tostring(err) end
  local ok, preset = pcall(chunk)
  if not ok then return nil, "preset " .. tostring(name) .. ": " .. tostring(preset) end
  if type(preset) ~= "table" then return nil, "preset " .. tostring(name) .. " does not return a table" end
  for k, v in pairs(preset) do
    if not PRESET_KEYS[k] then return nil, "preset " .. name .. ": unknown key " .. tostring(k) end
    if (k == "GameState" or k == "CurrentRun") and type(v) ~= "table" then return nil, "preset " .. name .. ": " .. k .. " must be a table" end
  end
  if preset.base ~= nil and (type(preset.base) ~= "string" or not preset.base:match(State.PRESET_NAME)) then
    return nil, "preset " .. name .. ": bad base"
  end
  return preset
end

-- The cumulative chain of name (base first) as writes. read(name) -> text|nil.
function State.loadPreset(read, name)
  local chain, seen, n = {}, {}, name
  while n do
    if type(n) ~= "string" or not n:match(State.PRESET_NAME) then return nil, "bad preset name " .. tostring(n) end
    if seen[n] then return nil, "preset base cycle at " .. n end
    seen[n] = true
    local text = read(n)
    if not text then return nil, "no preset " .. n end
    local preset, err = State.readPreset(text, n)
    if not preset then return nil, err end
    table.insert(chain, 1, { name = n, preset = preset })
    n = preset.base
  end
  local writes, names = {}, {}
  for _, link in ipairs(chain) do
    names[#names + 1] = link.name
    for _, root in ipairs({ "GameState", "CurrentRun" }) do
      if link.preset[root] then flatten(root, link.preset[root], {}, writes) end
    end
  end
  return { names = names, writes = writes }
end

-- The live state of the game globals g: the two roots, the stock name tables
-- and the stock RunStateInit run on a given run table.
function State.env(g)
  local whitelists
  if type(g.PermanentRunSaveWhitelist) == "table" then
    whitelists = { g.PermanentRunSaveWhitelist, g.MainRunSaveWhitelist or {}, g.RecentRunSaveWhitelist or {},
      g.RecentRunTablesSaveWhitelist or {} }
  end
  local runStateInit
  if type(g.RunStateInit) == "function" then
    runStateInit = function(run)
      local saved = g.CurrentRun
      g.CurrentRun = run
      local ok, err = pcall(g.RunStateInit)
      g.CurrentRun = saved
      if not ok then error(err, 0) end
    end
  end
  return { GameState = g.GameState, CurrentRun = g.CurrentRun, runStateInit = runStateInit,
    data = { RoomData = g.RoomData, HubRoomData = g.HubRoomData, EncounterData = g.EncounterData,
      WorldUpgradeData = g.WorldUpgradeData, ResourceData = g.ResourceData, EnemyData = g.EnemyData,
      RunResultData = g.RunResultData, runWhitelists = whitelists } }
end

-- Readbacks that are not one field (`state get <name>`, trio wait):
--   map       the hub room when in the hub (DeathAreaRoomTransition sets
--             CurrentHubRoom, RoomLogic.lua:248-255), else the run's room
--   credits   done once EndCreditsExitTimer marked the true ending
--             (PresentationBiomeI.lua:2465), rolling in EndCredits01, else none
State.VIEWS = {
  map = function(g)
    local hub = type(g.CurrentHubRoom) == "table" and g.CurrentHubRoom.Name
    local run = type(g.CurrentRun) == "table" and type(g.CurrentRun.CurrentRoom) == "table" and g.CurrentRun.CurrentRoom.Name
    return hub or run or "none"
  end,
  credits = function(g)
    local run = type(g.CurrentRun) == "table" and g.CurrentRun or {}
    if run.PlayedTrueEnding then return "done" end
    return State.VIEWS.map(g) == "EndCredits01" and "rolling" or "none"
  end,
}

-- --------------------------------------------------------------- apply ----

local function isCount(v) return type(v) == "number" and v >= 1 and v == math.floor(v) end

local function stockNames(env, kind)
  local data = env.data or {}
  if kind == "Rooms" then
    if not data.RoomData then return nil end
    return function(k) return data.RoomData[k] ~= nil or (data.HubRoomData or {})[k] ~= nil end
  end
  local t = data[kind]
  return t and function(k) return t[k] ~= nil end or nil
end

local function resultValue(env, name)
  local data = env.data and env.data.RunResultData
  return (data and data[name]) or RESULT[name]
end

-- Stock run caches from RunHistory (and the current run once it is cleared).
function State.runCaches(env)
  local gs, run = env.GameState, env.CurrentRun
  local history = type(gs.RunHistory) == "table" and gs.RunHistory or {}
  local under, surface = 0, 0
  local function count(r)
    local res = r.RunResult
    if res == resultValue(env, "UnderworldSuccess") or res == resultValue(env, "UnderworldRandomBountySuccess") then under = under + 1
    elseif res == resultValue(env, "SurfaceSuccess") or res == resultValue(env, "SurfaceRandomBountySuccess") then surface = surface + 1 end
  end
  for _, r in ipairs(history) do if type(r) == "table" then count(r) end end
  if type(run) == "table" and run.Cleared then count(run) end
  return { CompletedRunsCache = #history, ClearedRunsCache = under + surface, ClearedUnderworldRunsCache = under,
    ClearedSurfaceRunsCache = surface }
end

local function setField(undo, t, k, v)
  undo[#undo + 1] = { t, k, t[k] }
  t[k] = v
end

local function rollback(undo)
  for i = #undo, 1, -1 do
    local u = undo[i]
    u[1][u[2]] = u[3]
  end
end

-- RunHistory entries become run tables as StartNewRun leaves them: the stock
-- RunStateInit on the entry (env.runStateInit) and a Hero table.
local function normaliseHistory(env, undo)
  local history = env.GameState.RunHistory
  if type(history) ~= "table" then return end
  for i, r in ipairs(history) do
    if type(r) == "table" then
      if type(r.Hero) ~= "table" then setField(undo, r, "Hero", {}) end
      if env.runStateInit then
        local before = {}
        for k, v in pairs(r) do before[k] = v end
        env.runStateInit(r)
        for k, v in pairs(r) do if before[k] == nil then undo[#undo + 1] = { r, k, nil } end end
      end
    end
  end
  for name, value in pairs(State.runCaches(env)) do setField(undo, env.GameState, name, value) end
end

local function checkRecord(env, family, key, out)
  local spec = RECORDS[family]
  local gs = type(env.GameState[family]) == "table" and env.GameState[family] or {}
  local cr = type(env.CurrentRun) == "table" and type(env.CurrentRun[family]) == "table" and env.CurrentRun[family] or {}
  local life, run = gs[key], cr[key]
  for _, side in ipairs({ { "GameState", life }, { "CurrentRun", run } }) do
    local v = side[2]
    if v ~= nil then
      if spec.kind == "flag" and v ~= true then
        out[#out + 1] = ("%s.%s.%s=%s: a record flag is true or absent"):format(side[1], family, tostring(key), tostring(v))
      elseif spec.kind == "count" and not isCount(v) then
        out[#out + 1] = ("%s.%s.%s=%s: a record count is a whole number >= 1 or absent"):format(side[1], family, tostring(key), tostring(v))
      end
    end
  end
  if run ~= nil and (life == nil or (type(run) == "number" and type(life) == "number" and run > life)) then
    out[#out + 1] = ("CurrentRun.%s.%s=%s exceeds GameState.%s.%s=%s (the stock writes the run record into the lifetime record)")
      :format(family, tostring(key), tostring(run), family, tostring(key), tostring(life))
  end
  local known = spec.names and stockNames(env, spec.names)
  if known and not known(key) then out[#out + 1] = ("%s key %s is not a stock name"):format(family, tostring(key)) end
end

local function checkUpgrade(env, key, out)
  local gs = env.GameState
  local function has(f) return type(gs[f]) == "table" and gs[f][key] == true end
  if has("WorldUpgrades") and not has("WorldUpgradesAdded") then
    out[#out + 1] = ("GameState.WorldUpgrades.%s without WorldUpgradesAdded.%s (AddWorldUpgrade sets both)"):format(key, key)
  end
  if has("WorldUpgradesAdded") and not has("WorldUpgradesViewed") then
    out[#out + 1] = ("GameState.WorldUpgradesAdded.%s without WorldUpgradesViewed.%s (AddWorldUpgrade asserts it was viewed, GhostAdminLogic.lua:550)"):format(key, key)
  end
  for _, f in ipairs({ "WorldUpgrades", "WorldUpgradesViewed", "WorldUpgradesRevealed" }) do
    local v = type(gs[f]) == "table" and gs[f][key]
    if v ~= nil and v ~= true and v ~= false then out[#out + 1] = ("GameState.%s.%s=%s: true, false or absent"):format(f, key, tostring(v)) end
  end
  local known = stockNames(env, "WorldUpgradeData")
  if known and not known(key) then out[#out + 1] = ("world upgrade %s is not a stock name"):format(key) end
end

local function checkRuns(env, out)
  local gs = env.GameState
  if gs.RunHistory ~= nil and type(gs.RunHistory) ~= "table" then out[#out + 1] = "GameState.RunHistory must be a list"; return end
  local valid = {}
  for name in pairs(RESULT) do valid[resultValue(env, name)] = true end
  for i, r in ipairs(gs.RunHistory or {}) do
    if type(r) ~= "table" then out[#out + 1] = ("GameState.RunHistory[%d] is not a run table"):format(i)
    elseif not valid[r.RunResult] then
      out[#out + 1] = ("GameState.RunHistory[%d].RunResult=%s is not a RunResultData value"):format(i, tostring(r.RunResult))
    end
  end
  local n = 0
  for _ in pairs(gs.RunHistory or {}) do n = n + 1 end
  if n ~= #(gs.RunHistory or {}) then out[#out + 1] = "GameState.RunHistory must be a list without holes" end
  for name, value in pairs(State.runCaches(env)) do
    if gs[name] ~= value then
      out[#out + 1] = ("GameState.%s=%s but RunHistory gives %d (RunLogic.lua:1848,2015)"):format(name, tostring(gs[name]), value)
    end
  end
end

-- Invariants over what the writes touched; returns a list of violations.
function State.check(env, touched)
  local out = {}
  for family, keys in pairs(touched.records) do
    for key in pairs(keys) do checkRecord(env, family, key, out) end
  end
  for key in pairs(touched.upgrades) do checkUpgrade(env, key, out) end
  for key in pairs(touched.hubLines) do
    local cr = env.CurrentRun or {}
    if type(cr.HubTextLinesRecord) == "table" and cr.HubTextLinesRecord[key] and not (type(cr.TextLinesRecord) == "table" and cr.TextLinesRecord[key]) then
      out[#out + 1] = ("CurrentRun.HubTextLinesRecord.%s without CurrentRun.TextLinesRecord.%s"):format(key, key)
    end
  end
  for key in pairs(touched.resources) do
    local v = type(env.GameState.Resources) == "table" and env.GameState.Resources[key]
    if v ~= nil and (type(v) ~= "number" or v < 0) then out[#out + 1] = ("GameState.Resources.%s=%s: a number >= 0"):format(key, tostring(v)) end
    local known = stockNames(env, "ResourceData")
    if known and not known(key) then out[#out + 1] = ("resource %s is not a stock name"):format(key) end
  end
  if touched.runs then checkRuns(env, out) end
  table.sort(out)
  return out
end

-- Applies writes (only those of opts.root when given) to env.GameState /
-- env.CurrentRun as one transaction. Returns a summary, or nil and the
-- violations (everything rolled back).
function State.apply(env, writes, opts)
  opts = opts or {}
  local undo, errors = {}, {}
  local touched = { records = {}, upgrades = {}, hubLines = {}, resources = {}, runs = false }
  local count = 0
  for _, w in ipairs(writes) do
    if not opts.root or w.root == opts.root then
      local text = w.text or State.pathText(w.root, w.keys)
      local base = env[w.root]
      local first, second = w.keys[1], w.keys[2]
      if type(base) ~= "table" then
        errors[#errors + 1] = text .. ": " .. w.root .. " does not exist"
      elseif #w.keys == 0 then
        errors[#errors + 1] = text .. ": cannot replace " .. w.root
      elseif w.root == "GameState" and DERIVED[first] then
        errors[#errors + 1] = text .. ": derived from RunHistory (RunLogic.lua:1848,1941,2015); write RunHistory entries instead"
      else
        local t, ok = base, true
        for i = 1, #w.keys - 1 do
          local k = w.keys[i]
          if t[k] == nil then setField(undo, t, k, {})
          elseif type(t[k]) ~= "table" then
            errors[#errors + 1] = ("%s: %s is %s, not a table"):format(text, State.pathText(w.root, { table.unpack(w.keys, 1, i) }), type(t[k]))
            ok = false
            break
          end
          t = t[k]
        end
        if ok then
          local last, v = w.keys[#w.keys], w.value
          if v == State.NIL then setField(undo, t, last, nil)
          elseif type(v) == "table" then
            -- {} makes sure a table is there; it never clears one.
            if next(v) ~= nil then setField(undo, t, last, copy(v))
            elseif type(t[last]) ~= "table" then setField(undo, t, last, {}) end
          else setField(undo, t, last, v) end
          count = count + 1
          if RECORDS[first] and #w.keys >= 2 then
            touched.records[first] = touched.records[first] or {}
            touched.records[first][second] = true
          elseif RECORDS[first] and type(t[last]) == "table" then
            touched.records[first] = touched.records[first] or {}
            for k in pairs(t[last]) do touched.records[first][k] = true end
          end
          if w.root == "GameState" and UPGRADES[first] and second ~= nil then touched.upgrades[second] = true end
          if w.root == "CurrentRun" and first == "HubTextLinesRecord" and second ~= nil then touched.hubLines[second] = true end
          if w.root == "GameState" and (first == "Resources") and second ~= nil then touched.resources[second] = true end
          if w.root == "GameState" and first == "RunHistory" then touched.runs = true end
        end
      end
    end
  end
  if #errors == 0 and touched.runs then normaliseHistory(env, undo) end
  if #errors == 0 then errors = State.check(env, touched) end
  if #errors > 0 then
    rollback(undo)
    return nil, errors
  end
  return { writes = count, undo = undo }
end

-- Dry run against a fresh state (empty records, as after GameStateInit): the
-- check `reset new --preset` does before it loads anything.
function State.validate(writes, data, runStateInit)
  local env = { GameState = {}, CurrentRun = {}, data = data, runStateInit = runStateInit }
  local ok, errors = State.apply(env, writes)
  if not ok then return nil, errors end
  return true
end

function State.get(env, path)
  local t = env[path.root]
  for _, k in ipairs(path.keys) do
    if type(t) ~= "table" then return nil end
    t = t[k]
  end
  return t
end

-- ---------------------------------------------------------------- dump ----

local function numberText(n)
  if n ~= n then return "0/0" end
  if n == math.huge then return "math.huge" end
  if n == -math.huge then return "-math.huge" end
  if n == math.floor(n) and math.abs(n) < 2 ^ 53 then return ("%d"):format(n) end
  return ("%.17g"):format(n)
end

-- Lua literal of a data value (sorted keys, two-space indent). Functions,
-- userdata and cycles are left out (as the stock save does, SaveLogic.lua:230).
function State.literal(value, indent, seen)
  indent, seen = indent or "", seen or {}
  local t = type(value)
  if t == "string" then return ("%q"):format(value):gsub("\\\n", "\\n") end
  if t == "number" then return numberText(value) end
  if t == "boolean" then return tostring(value) end
  if t ~= "table" or seen[value] then return nil end
  seen[value] = true
  local keys, lines = sortedKeys(value), {}
  for _, k in ipairs(keys) do
    local v = State.literal(value[k], indent .. "  ", seen)
    local kt = type(k)
    local key
    if kt == "string" and k:match("^[%a_][%w_]*$") then key = k
    elseif kt == "string" then key = "[" .. ("%q"):format(k) .. "]"
    elseif kt == "number" then key = "[" .. numberText(k) .. "]" end
    if v ~= nil and key then lines[#lines + 1] = indent .. "  " .. key .. " = " .. v .. "," end
  end
  seen[value] = nil
  if #lines == 0 then return "{}" end
  return "{\n" .. table.concat(lines, "\n") .. "\n" .. indent .. "}"
end

local function keepRun(env, r)
  local keep = {}
  local lists = env.data and env.data.runWhitelists
  if lists then
    for _, list in ipairs(lists) do for k in pairs(list) do keep[k] = true end end
  else
    for _, k in ipairs(RUN_KEEP) do keep[k] = true end
  end
  local out = {}
  for k, v in pairs(r) do
    if keep[k] and type(v) ~= "function" then out[k] = copy(v) end
  end
  return out
end

-- The key fields of the current state as a nested table { GameState, CurrentRun }.
function State.capture(env, opts)
  opts = opts or {}
  local out = { GameState = {} }
  for _, name in ipairs(State.DUMP_GAMESTATE) do
    local v = env.GameState[name]
    if name == "RunHistory" and type(v) == "table" then
      local runs = {}
      for i, r in ipairs(v) do runs[i] = keepRun(env, r) end
      out.GameState.RunHistory = runs
    elseif v ~= nil then
      out.GameState[name] = copy(v)
    end
  end
  if opts.run and type(env.CurrentRun) == "table" then
    out.CurrentRun = {}
    for _, name in ipairs(State.DUMP_CURRENTRUN) do
      if env.CurrentRun[name] ~= nil then out.CurrentRun[name] = copy(env.CurrentRun[name]) end
    end
  end
  for _, extra in ipairs(opts.paths or {}) do
    local v = State.get(env, extra)
    if v ~= nil then
      local t = out[extra.root] or {}
      out[extra.root] = t
      for i = 1, #extra.keys - 1 do
        t[extra.keys[i]] = type(t[extra.keys[i]]) == "table" and t[extra.keys[i]] or {}
        t = t[extra.keys[i]]
      end
      t[extra.keys[#extra.keys]] = copy(v)
    end
  end
  return out
end

-- Nested table built from writes (the resolved value of a preset chain).
function State.build(writes)
  local out = {}
  for _, w in ipairs(writes) do
    if w.value ~= State.NIL then
      out[w.root] = out[w.root] or {}
      local t = out[w.root]
      for i = 1, #w.keys - 1 do
        t[w.keys[i]] = type(t[w.keys[i]]) == "table" and t[w.keys[i]] or {}
        t = t[w.keys[i]]
      end
      local last = w.keys[#w.keys]
      if type(w.value) == "table" then t[last] = type(t[last]) == "table" and t[last] or {} else t[last] = w.value end
    end
  end
  return out
end

-- Leaves of current that differ from base (both nested tables); dropped lists
-- the leaves base has and current lacks (a merge cannot remove them).
local function diff(current, base, prefix, dropped)
  if type(current) ~= "table" then
    if current ~= base then return current end
    return nil
  end
  local out, any = {}, false
  for k, v in pairs(current) do
    local d = diff(v, type(base) == "table" and base[k] or nil, prefix .. keyText(k), dropped)
    if d ~= nil then out[k], any = d, true end
  end
  if type(base) == "table" then
    for k, v in pairs(base) do
      if current[k] == nil and type(v) ~= "table" then dropped[#dropped + 1] = prefix .. keyText(k) end
    end
  end
  if not any then
    if type(base) ~= "table" then return {} end
    return nil
  end
  return out
end

-- Preset file text for the current state. opts: name, base (name), baseWrites
-- (the resolved base chain), fresh (the GameState of a cold boot before any
-- write), run, paths, header (comment lines).
-- What a cold boot plus the base chain already gives is left out: the base is
-- built the way reset new builds it (fresh GameState, the base writes applied
-- with the same normalisation), so stock automatic unlocks and the tables
-- RunStateInit adds to RunHistory entries do not reappear in the dump.
function State.dump(env, opts)
  opts = opts or {}
  local captured = State.capture(env, opts)
  local preset, dropped = {}, {}
  if opts.baseWrites or opts.fresh then
    local baseEnv = { GameState = copy(opts.fresh or {}), CurrentRun = {}, runStateInit = env.runStateInit }
    if opts.baseWrites then
      local ok, errors = State.apply(baseEnv, opts.baseWrites)
      if not ok then error("base preset does not apply to a fresh state: " .. table.concat(errors, "; "), 0) end
    end
    local base = State.capture(baseEnv, opts)
    for _, root in ipairs({ "GameState", "CurrentRun" }) do
      if captured[root] then preset[root] = diff(captured[root], base[root], root, dropped) end
    end
  else
    preset.GameState, preset.CurrentRun = captured.GameState, captured.CurrentRun
  end
  local lines = {}
  for _, line in ipairs(opts.header or {}) do lines[#lines + 1] = "-- " .. line end
  table.sort(dropped)
  for _, path in ipairs(dropped) do lines[#lines + 1] = "-- dropped (in base, absent now; not expressible as a merge): " .. path end
  lines[#lines + 1] = "return {"
  if opts.base then lines[#lines + 1] = ("  base = %q,"):format(opts.base) end
  for _, root in ipairs({ "GameState", "CurrentRun" }) do
    if preset[root] and next(preset[root]) ~= nil then lines[#lines + 1] = "  " .. root .. " = " .. State.literal(preset[root], "  ") .. "," end
  end
  lines[#lines + 1] = "}"
  return table.concat(lines, "\n") .. "\n", { dropped = dropped }
end

-- ------------------------------------------------------------- command ----

-- One `state` command line of the probe channel (tools/dual/authority-probe.lua):
--   get <path|map|credits>...           values, one row each: <path>=<value>
--   set <path=value>...                 one transaction
--   apply <preset> [<path=value>...]    the preset chain, then the writes, one transaction
--   dump <name> [base=<preset>] [run] [path=<path>]...
-- io: { readPreset(name) -> text|nil, writeDump(name, text) -> ok, err, now() -> text,
--       fresh = the GameState of the last cold boot (dump base),
--       partition = the per-seat partition while the seat context is on (perseat,
--       hack/seat_personal.lua Personal.stateIO): classify(root, keys) ->
--       "personal"|"world", value(seat, root, keys), apply(seat, ops) ->
--       { applied, refused }, view(seat) -> GameState, CurrentRun }.
-- seat=<n> anywhere after the op names the seat a personal path belongs to
-- (trio state ... --seat n). With a partition, a personal path without a seat
-- is refused (it would write whichever seat holds the world now); a personal
-- write goes to that seat's partition through Game:SeatPersonalApply, a world
-- path as before (one transaction with the invariants). get reads the seat's
-- values, dump exports the seat's view.
-- Returns ok (boolean), summary (one line), rows (list of lines).

-- A personal write -> one SeatState op at the "table + key" grain: deeper
-- keys rewrite that entry (a copy of the seat's entry with the leaf set).
local function personalOp(part, seat, w)
  local root, top, entry = w.root, w.keys[1], w.keys[2]
  if #w.keys == 1 then
    if w.value == State.NIL then return { op = "del", path = { root, top } } end
    return { op = "set", path = { root, top }, value = copy(w.value) }
  end
  if #w.keys == 2 then
    if w.value == State.NIL then return { op = "del", path = { root, top, entry } } end
    return { op = "set", path = { root, top, entry }, value = copy(w.value) }
  end
  local current = part.value(seat, root, { top, entry })
  local value = type(current) == "table" and copy(current) or {}
  local t = value
  for i = 3, #w.keys - 1 do
    local k = w.keys[i]
    if type(t[k]) ~= "table" then t[k] = {} end
    t = t[k]
  end
  local last = w.keys[#w.keys]
  if w.value == State.NIL then t[last] = nil else t[last] = copy(w.value) end
  return { op = "set", path = { root, top, entry }, value = value }
end

-- set/apply with a partition: world writes in one transaction, then the
-- personal ops of the seat (a refusal rolls the world writes back).
local function applyPartitioned(env, writes, part, seat)
  local world, ops, errors = {}, {}, {}
  for _, w in ipairs(writes) do
    if part.classify(w.root, w.keys) == "personal" then
      if not seat then errors[#errors + 1] = (w.text or State.pathText(w.root, w.keys)) .. ": a personal path needs --seat n (perseat)"
      else ops[#ops + 1] = personalOp(part, seat, w) end
    else
      world[#world + 1] = w
    end
  end
  if #errors > 0 then return nil, errors end
  local result = { writes = 0, undo = {} }
  if #world > 0 then
    local r, errs = State.apply(env, world)
    if not r then return nil, errs end
    result = r
  end
  if #ops > 0 then
    local r, why = part.apply(seat, ops)
    if not r then rollback(result.undo); return nil, { "seat " .. seat .. ": " .. tostring(why) } end
    if #r.refused > 0 then rollback(result.undo); return nil, r.refused end
    result.writes = result.writes + r.applied
    result.personal = r.applied
  end
  return result
end

function State.command(g, words, io)
  local op = words[1]
  local env = State.env(g)
  local part = io and io.partition or nil
  local seat
  do
    local kept = {}
    for i, w in ipairs(words) do
      local n = i > 1 and tostring(w):match("^seat=(%d+)$")
      if n then seat = tonumber(n) else kept[#kept + 1] = w end
    end
    words = kept
  end
  if seat and not part then return false, "seat=" .. seat .. " needs the seat context on (perseat partition)", {} end
  if op == "get" then
    if #words < 2 then return false, "get needs a path", {} end
    local rows = {}
    for i = 2, #words do
      local view = State.VIEWS[words[i]]
      if view then rows[#rows + 1] = words[i] .. "=" .. view(g)
      else
        local path, err = State.parsePath(words[i])
        if not path then return false, err, rows end
        local value
        if part and seat and #path.keys > 0 and part.classify(path.root, path.keys) == "personal" then
          value = part.value(seat, path.root, path.keys)
        else
          value = State.get(env, path)
        end
        rows[#rows + 1] = path.text .. "=" .. (value == nil and "nil" or State.short(value))
      end
    end
    return true, "get " .. (#words - 1) .. (seat and (" seat=" .. seat) or ""), rows
  end
  if op == "set" or op == "apply" then
    local writes, preset = {}, nil
    local first = 2
    if op == "apply" then
      preset = words[2]
      if not preset then return false, "apply needs a preset name", {} end
      local chain, err = State.loadPreset(io.readPreset, preset)
      if not chain then return false, err, {} end
      for _, w in ipairs(chain.writes) do writes[#writes + 1] = w end
      preset = table.concat(chain.names, ">")
      first = 3
    end
    for i = first, #words do
      local w, err = State.parseAssignment(words[i])
      if not w then return false, err, {} end
      writes[#writes + 1] = w
    end
    if #writes == 0 then return false, op .. " has no writes", {} end
    local result, errors
    if part then result, errors = applyPartitioned(env, writes, part, seat)
    else result, errors = State.apply(env, writes) end
    if not result then return false, ("rejected %d writes: %d violations"):format(#writes, #errors), errors end
    return true, ("%s writes=%d%s%s"):format(op, result.writes, preset and (" preset=" .. preset) or "",
      result.personal and (" personal=%d seat=%d"):format(result.personal, seat) or ""), {}
  end
  if op == "dump" then
    local name = words[2]
    if not name or not name:match(State.PRESET_NAME) then return false, "dump needs a preset name", {} end
    local opts = { header = {}, paths = {} }
    for i = 3, #words do
      local w = words[i]
      local base, path = w:match("^base=(.+)$"), w:match("^path=(.+)$")
      if base then
        local chain, err = State.loadPreset(io.readPreset, base)
        if not chain then return false, err, {} end
        opts.base, opts.baseWrites = base, chain.writes
      elseif path then
        local p, err = State.parsePath(path)
        if not p then return false, err, {} end
        opts.paths[#opts.paths + 1] = p
      elseif w == "run" then opts.run = true
      else return false, "unknown dump option " .. w, {} end
    end
    opts.fresh = io.fresh
    opts.header = { ("%s: trio state dump %s at %s in %s%s"):format(name, table.concat(words, " ", 2), io.now and io.now() or "?",
      State.VIEWS.map(g), io.fresh and "" or " (no cold-boot baseline: stock defaults included)") }
    if seat then
      -- The seat's view: its personal values with the world's (perseat).
      local gs, run = part.view(seat)
      env = { GameState = gs, CurrentRun = run, runStateInit = env.runStateInit, data = env.data }
      opts.header[#opts.header + 1] = "seat " .. seat .. ": personal values of that seat (perseat partition)"
      -- and every personal key of that seat (wallet, loadout, gifts, private records)
      for _, key in ipairs(part.personalKeys and part.personalKeys() or {}) do
        local p = State.parsePath("GameState." .. key)
        if p then opts.paths[#opts.paths + 1] = p end
      end
    end
    local text, info = State.dump(env, opts)
    local ok, err = io.writeDump(name, text)
    if not ok then return false, "dump not written: " .. tostring(err), {} end
    return true, ("dump name=%s bytes=%d dropped=%d"):format(name, #text, #info.dropped), info.dropped
  end
  return false, "unknown state command " .. tostring(op), {}
end

-- Compact one-line text of a value for readbacks (tables: sorted k=v).
function State.short(value, limit)
  limit = limit or 400
  local text
  if type(value) == "table" then
    local parts = {}
    for _, k in ipairs(sortedKeys(value)) do
      local v = value[k]
      parts[#parts + 1] = tostring(k) .. "=" .. (type(v) == "table" and "{..}" or tostring(v))
    end
    text = "{" .. table.concat(parts, ",") .. "}"
  else
    text = tostring(value)
  end
  text = text:gsub("%s", "_")
  if #text > limit then text = text:sub(1, limit) .. "..." end
  return text
end

return State
