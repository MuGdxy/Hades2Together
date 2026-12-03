-- Per-seat retail input blocks (combat-risk M1/R2, P7). Part of the Game
-- class (hack/game.lua); authority only.
--
-- Retail blocks "the player" through engine-wide state: AddInputBlock /
-- RemoveInputBlock (named blocks the engine's IsInputAllowed reads), and the
-- Lua bookkeeping over the engine's ToggleMove / ToggleControl:
-- TogglePlayerMove (SessionMapState.PlayerMoveBlocks), ToggleCombatControl,
-- ClearCombatControlBlock, AddControlBlock, RemoveControlBlock
-- (SessionMapState.PlayerControlBlocks); FreezePlayerUnit / UnfreezePlayerUnit
-- are made of these (UILogic.lua:848-881). With one engine player these stop
-- every seat whoever retail meant (a grab of seat 2 froze seat 1).
--
-- Here every such call is recorded for a seat instead:
--   in a task with a seat subject (CurrentRun.Hero is a seat's hero: the seat
--   context, D047)        -> that seat only (reason stock:<name or flag>);
--   inside a class C "all seats" entry (Part.ALL_ENTRIES, and every thread
--   started inside one) -> every seat.
-- The engine (and retail's SessionMapState bookkeeping) holds only what the
-- retail unit's seat (Game:StockSeat) holds: the original runs when that
-- seat's holding of a key starts or ends. Nobody holding a removed key
-- (blocks made before the hooks, or with no seat) passes straight through.
--
-- Removal by name (retail removes "the" block of a name, often from another
-- task: Polyphemus' death clears its grab blocks in the killer's context,
-- CombatLogic.lua:3389): inside an all entry from every seat; else from the
-- running seat when it holds the key itself; else the all-seats holding;
-- else from every seat holding it (counted removeOther).
--
-- The input channels read only Game:SeatInputBlock(seat) (hack/input_route.lua),
-- never the engine's IsInputAllowed. Retail's own IsInputAllowed readers in a
-- seat's task get that seat's answer (Game:SeatInputAllowed).
--
-- Move and control blocks are retail per-map state (SessionMapState is new
-- after every load): they are dropped with it. Named input blocks are engine
-- state and live across loads (MapLoad is added before a load, removed after).

local Hooks = import("hack/hooks.lua")
local SeatContext = import("hack/seat_context.lua")
local Session = import("protocol/session.lua")
local TaskAlias = import("hack/task_alias.lua")

local Part = { methods = {} }
local Game = Part.methods

-- Class C "all seats" entries (D081-3: a world presentation freezes every
-- seat). Generated from the retail scripts by tools/research/input_block_entries.py
-- (combat-risk R7/M5 rule: kill presentations named by EnemyData
-- OnDeathFunctionName, the stage/phase transitions named by EnemyData, that
-- call an input block primitive, directly or through another listed entry)
-- plus the world flow (FLOW); `--check` fails when the scripts drift from it.
Part.ALL_ENTRIES = {
  -- generated: kill presentations (EnemyData OnDeathFunctionName)
  "ChronosKillPresentation", "CrawlerMiniBossKillPresentation", "ErisKillPresentation", "GenericBossKillPresentation",
  "HecateKillPresentation", "InfestedCerberusKillPresentation", "PrometheusKillPresentation", "ScyllaKillPresentation",
  "TyphonHeadKillPresentation", "ZagreusKillPresentation",
  -- generated: stage and phase transitions (EnemyData TransitionFunction / FunctionName)
  "ChronosPhaseTransition", "TyphonFakeDeathTransition", "TyphonHeadStageTransition", "TyphonHeadStageTransitionEM",
  "ZagreusDeathDefiancePresentation",
  -- flow: a guardian's intro, the last kill of an encounter, the room change and the map load
  "BossIntro", "LastKillPresentation", "LeaveRoom", "LoadMap",
}

Part.FLOW_ENTRIES = { "BossIntro", "LastKillPresentation", "LeaveRoom", "LoadMap" }

-- Dynamically derives all-seats boss kill/transition presentations from retail
-- EnemyData when available (same selection rule as input_block_entries.py:
-- OnDeathFunctionName ending in KillPresentation, AIStages TransitionFunction,
-- and FunctionName ending in StageTransition/StageTransitionEM), merged with
-- FLOW_ENTRIES. Falls back to Part.ALL_ENTRIES when EnemyData is absent.
function Part.resolveAllEntries(g)
  local enemyData = type(g) == "table" and rawget(g, "EnemyData")
  if type(enemyData) ~= "table" or next(enemyData) == nil then
    return Part.ALL_ENTRIES
  end
  local seen, names = {}, {}
  local function add(name)
    if type(name) == "string" and name ~= "" and not seen[name] then
      seen[name] = true
      names[#names + 1] = name
    end
  end
  local function scanEvents(events)
    if type(events) ~= "table" then return end
    for i = 1, #events do
      local ev = rawget(events, i)
      local fn = type(ev) == "table" and rawget(ev, "FunctionName")
      if type(fn) == "string"
        and (fn:match("StageTransition$") or fn:match("StageTransitionEM$")) then
        add(fn)
      end
    end
  end
  for _, data in pairs(enemyData) do
    if type(data) == "table" then
      local onDeath = rawget(data, "OnDeathFunctionName")
      if type(onDeath) == "string" and onDeath:match("KillPresentation$") then
        add(onDeath)
      end
      local stages = rawget(data, "AIStages")
      if type(stages) == "table" then
        for i = 1, #stages do
          local stage = rawget(stages, i)
          if type(stage) == "table" then
            local trans = rawget(stage, "TransitionFunction")
            if type(trans) == "string" then add(trans) end
            scanEvents(rawget(stage, "ThreadedEvents"))
            scanEvents(rawget(stage, "UnthreadedEvents"))
          end
        end
      end
    end
  end
  -- Ensure every fallback entry that blocks input in retail scripts is included
  -- (e.g. GenericBossKillPresentation called indirectly, or stubbed tests).
  for _, name in ipairs(Part.ALL_ENTRIES) do add(name) end
  for _, name in ipairs(Part.FLOW_ENTRIES) do add(name) end
  table.sort(names)
  return names
end
-- The retail controls an input frame carries (protocol/actions.lua order)
-- and Move: a block of any other control (AdvancedTooltip, Codex, ...) is
-- recorded but does not stop a seat.
Part.SEAT_CONTROLS = { Move = true, Attack1 = true, Attack2 = true, Attack3 = true, Rush = true, Use = true, Shout = true }

local function new()
  return { seats = {}, all = {}, n = {}, allCo = setmetatable({}, { __mode = "k" }), allMain = 0, last = nil }
end

local function bump(st, key) st.n[key] = (st.n[key] or 0) + 1 end

-- Keys: input:<Name>, move:<flag>, control:<Control>:<flag>.
local function inputKey(name) return "input:" .. tostring(name) end
local function moveKey(flag) return "move:" .. tostring(flag) end
local function controlKey(control, flag) return "control:" .. tostring(control) .. ":" .. tostring(flag) end

-- Does `seat` hold `key` (its own, or the all-seats holding)?
local function holds(st, seat, key)
  local own = seat ~= nil and st.seats[seat]
  return (own and own[key]) == true or st.all[key] == true
end

local function heldAnywhere(st, key)
  if st.all[key] then return true end
  for _, keys in pairs(st.seats) do if keys[key] then return true end end
  return false
end

-- Records `key` for `seat`, or for every seat (seat == "all"). Returns
-- whether the stock seat's holding started.
local function add(st, key, seat, stockSeat)
  local before = holds(st, stockSeat, key)
  if seat == "all" then
    st.all[key] = true
  else
    st.seats[seat] = st.seats[seat] or {}
    st.seats[seat][key] = true
  end
  return not before and holds(st, stockSeat, key)
end

-- Removes `key` by the rule in the header. Returns whether the stock seat's
-- holding ended, and whether nobody held it (pass straight through).
local function remove(st, key, seat, inAll, stockSeat)
  if not heldAnywhere(st, key) then return false, true end
  local before = holds(st, stockSeat, key)
  local own = seat ~= nil and st.seats[seat]
  if inAll then
    st.all[key] = nil
    for _, keys in pairs(st.seats) do keys[key] = nil end
  elseif own and own[key] then
    own[key] = nil
  elseif st.all[key] then
    st.all[key] = nil
  else
    for _, keys in pairs(st.seats) do keys[key] = nil end
    bump(st, "removeOther")
  end
  return before and not holds(st, stockSeat, key), false
end

Part.add, Part.remove, Part.holds, Part.new = add, remove, holds, new

-- The per-seat block state on the Game (kept across hot reloads). Move and
-- control holdings are dropped with the retail map state they mirror.
function Game:SeatBlockState()
  local st = self.seatBlock or new()
  self.seatBlock = st
  local g = rom and rom.game
  local map = g and g.SessionMapState
  if map ~= nil and st.map ~= map then
    if st.map ~= nil then
      local function drop(keys)
        for key in pairs(keys) do
          if key:match("^move:") or key:match("^control:") then keys[key] = nil end
        end
      end
      drop(st.all)
      for _, keys in pairs(st.seats) do drop(keys) end
      bump(st, "mapReset")
    end
    st.map = map
  end
  return st
end

-- The all-seats entry the running code is inside (nil outside every one).
function Game:SeatBlockEntryName()
  if not self:SeatBlockInAll() then return nil end
  return Part.entryName(self:SeatBlockState())
end

-- True while the running code is inside a class C all-seats entry (or a
-- thread started inside one).
function Game:SeatBlockInAll()
  local st = self:SeatBlockState()
  local co, main = coroutine.running()
  if co == nil or main then return st.allMain > 0 end
  return (st.allCo[co] or 0) > 0
end

-- name: the entry entered (readback of where an all-seats holding came from).
local function enterAll(st, by, name)
  local co, main = coroutine.running()
  st.allName = st.allName or setmetatable({}, { __mode = "k" })
  if co == nil or main then
    st.allMain = st.allMain + by
    if by > 0 and st.allMain == 1 then st.allMainName = name end
  else
    local depth = (st.allCo[co] or 0) + by
    st.allCo[co] = depth > 0 and depth or nil
    if by > 0 and depth == 1 then st.allName[co] = name elseif depth <= 0 then st.allName[co] = nil end
  end
end

-- The all-seats entry the running code is inside (for the readback).
local function entryName(st)
  local co, main = coroutine.running()
  if co == nil or main then return st.allMainName end
  return st.allName and st.allName[co]
end

-- The seat of the running task's hero (the seat context's subject), or nil
-- (no run, or a hero that is no seat's: retail as is).
function Game:SeatBlockSubject()
  local s = self.seatContext
  local g = rom.game
  local hero = SeatContext.taskHero(g)
  if type(s) ~= "table" or hero == nil or g.CurrentRun ~= s.run then return nil end
  return s.seatOf[hero]
end

-- Who a block call goes to: "all", a seat, or nil (pass through).
function Game:SeatBlockTarget()
  if not self.session or not Session.isAuthority(self.session) then return nil end
  local s = self.seatContext
  if type(s) ~= "table" or next(s.seats or {}) == nil then return nil end
  if self:SeatBlockInAll() then return "all", true end
  return self:SeatBlockSubject(), false
end

-- Runs the retail original with the hooks of this owner passed straight
-- through (ClearCombatControlBlock calls ToggleCombatControl, FreezePlayerUnit
-- both TogglePlayerMove and ToggleCombatControl). None of them waits.
local function passing(st, fn, ...)
  st.passing = (st.passing or 0) + 1
  local results = table.pack(pcall(fn, ...))
  st.passing = st.passing - 1
  if not results[1] then error(results[2], 0) end
  return table.unpack(results, 2, results.n)
end

local function note(st, verb, key, target)
  st.last = verb .. ":" .. key .. "@" .. tostring(target) .. (target == "all" and ("(" .. tostring(entryName(st)) .. ")") or "")
  -- Where an all-seats holding came from (readback seatBlockLastAll): the
  -- entry and the retail call stack, to tell a world presentation from a
  -- task that only inherited the entry.
  if target == "all" and verb == "add" then
    local trace = debug and debug.traceback and debug.traceback("", 3) or ""
    local co = coroutine.running()
    local wrapped = co and st.insideFunc and st.insideFunc[co] or "-"
    st.lastAll = st.last .. " wrapped=" .. wrapped .. " " .. trace:gsub("%s+", " "):gsub("stack traceback:", ""):sub(1, 1500)
  end
end
Part.entryName = entryName

-- AddInputBlock / RemoveInputBlock ({ Name = ... }).
function Game:SeatInputBlockCall(nextFn, adding, args, ...)
  local st = self:SeatBlockState()
  if (st.passing or 0) > 0 then return nextFn(args, ...) end
  -- RemoveInputBlock({ All = true }) (Debug.lua, the test reset): every named
  -- block of every seat ends, the engine's too.
  if not adding and type(args) == "table" and args.All then
    local function drop(keys) for key in pairs(keys) do if key:match("^input:") then keys[key] = nil end end end
    drop(st.all)
    for _, keys in pairs(st.seats) do drop(keys) end
    bump(st, "removeAll")
    return nextFn(args, ...)
  end
  local target, inAll = self:SeatBlockTarget()
  local name = type(args) == "table" and args.Name or nil
  if name == nil then return nextFn(args, ...) end
  if target == nil then
    -- A removal outside any seat's task still ends a seat's holding of that
    -- name (the header's rule). Retail StartOver adds its block in the
    -- departing seat's task, then StartNewRun makes a new CurrentRun and the
    -- removal runs with no seat subject (DeathLoopLogic.lua:550-602; hub live
    -- runs 18-19: seatInputBlock 1:stock:StartOver stayed and seat 2's unit
    -- never appeared in the new night's first room).
    local key = inputKey(name)
    if not adding and heldAnywhere(st, key) then
      bump(st, "removeNoSeat")
      note(st, "remove", key, "none")
      remove(st, key, nil, false, self:StockSeat())
    end
    return nextFn(args, ...)
  end
  local key, stockSeat = inputKey(name), self:StockSeat()
  if adding then
    bump(st, inAll and "addAll" or "addSeat")
    note(st, "add", key, target)
    if add(st, key, target, stockSeat) then bump(st, "engine"); return nextFn(args, ...) end
    return
  end
  bump(st, "remove")
  note(st, "remove", key, target)
  local ended, unknown = remove(st, key, target ~= "all" and target or nil, inAll, stockSeat)
  if ended then bump(st, "engine") end
  if ended or unknown then return nextFn(args, ...) end
end

-- TogglePlayerMove(enabled, flag).
function Game:SeatMoveBlockCall(nextFn, enabled, flag, ...)
  local st = self:SeatBlockState()
  if (st.passing or 0) > 0 or flag == nil then return nextFn(enabled, flag, ...) end
  local target, inAll = self:SeatBlockTarget()
  if target == nil then return nextFn(enabled, flag, ...) end
  local key, stockSeat = moveKey(flag), self:StockSeat()
  local run
  if not enabled then
    bump(st, inAll and "addAll" or "addSeat")
    note(st, "add", key, target)
    run = add(st, key, target, stockSeat)
  else
    bump(st, "remove")
    note(st, "remove", key, target)
    local ended, unknown = remove(st, key, target ~= "all" and target or nil, inAll, stockSeat)
    run = ended or unknown
  end
  if run then bump(st, "engine"); return passing(st, nextFn, enabled, flag, ...) end
end

-- The controls of `names` whose stock holding changes: the original runs with those.
local function controlCall(self, st, names, enabled, flag, target, inAll)
  local stockSeat, forStock = self:StockSeat(), {}
  for _, control in pairs(type(names) == "table" and names or { names }) do
    local key = controlKey(control, flag)
    if not enabled then
      if add(st, key, target, stockSeat) then forStock[#forStock + 1] = control end
    else
      local ended, unknown = remove(st, key, target ~= "all" and target or nil, inAll, stockSeat)
      if ended or unknown then forStock[#forStock + 1] = control end
    end
  end
  return forStock
end

-- ToggleCombatControl(controlNames, enabled, flag).
function Game:SeatControlBlockCall(nextFn, names, enabled, flag, ...)
  local st = self:SeatBlockState()
  if (st.passing or 0) > 0 then return nextFn(names, enabled, flag, ...) end
  local target, inAll = self:SeatBlockTarget()
  if target == nil or type(names) ~= "table" then return nextFn(names, enabled, flag, ...) end
  flag = flag or "Generic"
  bump(st, enabled and "remove" or (inAll and "addAll" or "addSeat"))
  note(st, enabled and "remove" or "add", controlKey("*", flag), target)
  local forStock = controlCall(self, st, names, enabled, flag, target, inAll)
  if #forStock > 0 then bump(st, "engine"); return passing(st, nextFn, forStock, enabled, flag, ...) end
end

-- AddControlBlock(controlName, flag) / RemoveControlBlock(controlName, flag).
function Game:SeatOneControlCall(nextFn, adding, control, flag, ...)
  local st = self:SeatBlockState()
  if (st.passing or 0) > 0 or control == nil or flag == nil then return nextFn(control, flag, ...) end
  local target, inAll = self:SeatBlockTarget()
  if target == nil then return nextFn(control, flag, ...) end
  bump(st, adding and (inAll and "addAll" or "addSeat") or "remove")
  note(st, adding and "add" or "remove", controlKey(control, flag), target)
  local forStock = controlCall(self, st, { control }, not adding, flag, target, inAll)
  if #forStock > 0 then bump(st, "engine"); return passing(st, nextFn, control, flag, ...) end
end

-- ClearCombatControlBlock(flag): every control the flag blocks, by the removal rule.
function Game:SeatClearControlCall(nextFn, flag, ...)
  local st = self:SeatBlockState()
  if (st.passing or 0) > 0 then return nextFn(flag, ...) end
  local target, inAll = self:SeatBlockTarget()
  if target == nil then return nextFn(flag, ...) end
  flag = flag or "Generic"
  local controls, seen = {}, {}
  local function collect(keys)
    for key in pairs(keys) do
      local control, f = key:match("^control:([^:]+):(.+)$")
      if control and f == flag and not seen[control] then seen[control] = true; controls[#controls + 1] = control end
    end
  end
  collect(st.all)
  for _, keys in pairs(st.seats) do collect(keys) end
  bump(st, "remove")
  note(st, "remove", controlKey("*", flag), target)
  local forStock = controlCall(self, st, controls, true, flag, target, inAll)
  -- The retail bookkeeping may hold flags H2T never recorded (made before the hooks).
  local map = rom.game.SessionMapState
  local unrecorded = false
  for control, data in pairs(type(map) == "table" and type(map.PlayerControlBlocks) == "table" and map.PlayerControlBlocks or {}) do
    if type(data) == "table" and data[flag] and not seen[control] then unrecorded = true end
  end
  if #forStock > 0 then
    -- only the controls whose stock holding ended (the stock seat may keep others of the flag)
    bump(st, "engine")
    passing(st, rom.game.ToggleCombatControl, forStock, true, flag)
  end
  if unrecorded then return passing(st, nextFn, flag, ...) end
end

-- A class C all-seats entry: every block call inside it (and in the threads
-- it starts) goes to every seat.
function Game:SeatBlockNamedEntry(name, nextFn, ...)
  local st = self:SeatBlockState()
  bump(st, "allEntry")
  enterAll(st, 1, name)
  local results = table.pack(pcall(nextFn, ...))
  enterAll(st, -1)
  if not results[1] then error(results[2], 0) end
  return table.unpack(results, 2, results.n)
end

-- The functions an enemy's AI task starts with: retail SetupAI
-- (RoomLogic.lua:3557) starts it as thread(StagedAI, enemy) for a staged
-- guardian (3572) or thread(SetAI, name, enemy) otherwise (3581, 3586). Its
-- source digest is in Fields.RETAIL_BASIS (drift check).
Part.AI_TASKS = { "SetAI", "StagedAI" }

-- thread(func, ...) inside an all-seats entry: the new task is inside it too,
-- except an enemy's AI task (Part.AI_TASKS): the enemy is its own actor with
-- its own subject (P5), not part of the presentation that woke it. Retail
-- BossIntro (an all-seats entry) starts the guardian's AI
-- (EncounterLogic.lua:1932 thread(SetupAI)); before this the whole fight ran
-- "inside the entry" and a grab of seat 2 blocked every seat (bossmp live
-- runs 1-5, L2; run 5's readback: wrapped=EnemyAILogic:5601, StagedAI).
function Game:SeatBlockThread(nextFn, func, ...)
  local st = self.seatBlock
  if st == nil or type(func) ~= "function" or not self:SeatBlockInAll() then return nextFn(func, ...) end
  local g = rom.game
  for _, name in ipairs(Part.AI_TASKS) do
    if func == g[name] then bump(st, "allThreadAi"); return nextFn(func, ...) end
  end
  bump(st, "allThread")
  local name = entryName(st)
  local where = "?"
  if debug and debug.getinfo then
    local info = debug.getinfo(func, "S")
    where = ((info.short_src or "?"):match("([^/\\]+)$") or "?") .. ":" .. tostring(info.linedefined)
  end
  local function inside(...)
    st.insideFunc = st.insideFunc or setmetatable({}, { __mode = "k" })
    st.insideFunc[coroutine.running()] = where
    enterAll(st, 1, name)
    local results = table.pack(pcall(func, ...))
    enterAll(st, -1)
    if not results[1] then error(results[2], 0) end
    return table.unpack(results, 2, results.n)
  end
  return nextFn(TaskAlias.wrap(inside, func), ...)
end

-- The engine's own answer (the retail unit's seat and blocks H2T never recorded).
function Game:EngineInputAllowed()
  local g = rom.game
  local original = Hooks.original(self:Hooks(), g, "IsInputAllowed") or g.IsInputAllowed
  if type(original) ~= "function" then return false end
  local ok, allowed = pcall(original, {})
  return ok and allowed == true
end

-- Retail IsInputAllowed in a seat's task: that seat's answer (no full block:
-- input block, dialogue, cutscene); the retail unit's seat also needs the
-- engine's. Outside a seat's task: the engine's.
function Game:SeatInputAllowed(nextFn, ...)
  if type(self.CutsceneBarrierActive) == "function" and self:CutsceneBarrierActive() then
    return false
  end
  local target = self:SeatBlockTarget()
  if target == nil or target == "all" then return nextFn(...) end
  local block = self:SeatInputBlock(target)
  if block and block.stop then return false end
  if target == self:StockSeat() then return nextFn(...) end
  return true
end

function Game:SeatBlockHooks()
  local specs = {
    { "AddInputBlock", function(nextFn, args, ...) return self:SeatInputBlockCall(nextFn, true, args, ...) end },
    { "RemoveInputBlock", function(nextFn, args, ...) return self:SeatInputBlockCall(nextFn, false, args, ...) end },
    { "TogglePlayerMove", function(nextFn, ...) return self:SeatMoveBlockCall(nextFn, ...) end },
    { "ToggleCombatControl", function(nextFn, ...) return self:SeatControlBlockCall(nextFn, ...) end },
    { "AddControlBlock", function(nextFn, ...) return self:SeatOneControlCall(nextFn, true, ...) end },
    { "RemoveControlBlock", function(nextFn, ...) return self:SeatOneControlCall(nextFn, false, ...) end },
    { "ClearCombatControlBlock", function(nextFn, ...) return self:SeatClearControlCall(nextFn, ...) end },
    { "IsInputAllowed", function(nextFn, ...) return self:SeatInputAllowed(nextFn, ...) end },
    { "thread", function(nextFn, ...) return self:SeatBlockThread(nextFn, ...) end },
  }
  for _, name in ipairs(Part.resolveAllEntries(rom and rom.game)) do
    specs[#specs + 1] = { name, function(nextFn, ...) return self:SeatBlockNamedEntry(name, nextFn, ...) end }
  end
  return specs
end

-- The retail blocks a seat holds now: reasons (stock:<name or flag>), and
-- what they stop: stop (every input), move, buttons (control names).
function Game:SeatStockBlocks(seat)
  local st = self:SeatBlockState()
  local reasons, stop, move, buttons
  local function take(keys)
    for key in pairs(keys) do
      local kind, a, b = key:match("^(%a+):([^:]+):?(.*)$")
      local reason
      if kind == "input" then stop = true; reason = a
      elseif kind == "move" then move = true; reason = a
      elseif kind == "control" and Part.SEAT_CONTROLS[a] then
        if a == "Move" then move = true else buttons = buttons or {}; buttons[a] = true end
        reason = b
      end
      if reason then reasons = reasons or {}; reasons["stock:" .. reason] = true end
    end
  end
  take(st.all)
  if st.seats[seat] then take(st.seats[seat]) end
  if not reasons then return nil end
  return { reasons = reasons, stop = stop or nil, move = (stop or move) or nil, buttons = buttons }
end

function Game:SeatBlockLines()
  local st = self:SeatBlockState()
  local keys = {}
  for key in pairs(st.n) do keys[#keys + 1] = key end
  table.sort(keys)
  local counts = {}
  for _, key in ipairs(keys) do counts[#counts + 1] = key .. "=" .. st.n[key] end
  local lines = { ("seatBlock inAll=%s last=%s %s"):format(tostring(self:SeatBlockInAll()),
    st.last and st.last:gsub("%s", "_") or "none", table.concat(counts, " ")) }
  if st.lastAll then lines[#lines + 1] = "seatBlockLastAll " .. st.lastAll end
  local function row(label, holding)
    local list = {}
    for key in pairs(holding) do list[#list + 1] = key end
    if #list == 0 then return end
    table.sort(list)
    lines[#lines + 1] = ("seatBlockHold %s %s"):format(label, table.concat(list, ","))
  end
  row("all", st.all)
  local seats = {}
  for seat in pairs(st.seats) do seats[#seats + 1] = seat end
  table.sort(seats)
  for _, seat in ipairs(seats) do row("seat" .. seat, st.seats[seat]) end
  return lines
end

return Part
