-- Per-seat retail input blocks (H-17, D137 V-05). Part of the Game class
-- (hack/game.lua); authority only.
--
-- D137 §5.1a H-17 & §9.4 V-05 constitutional remediation:
--   * Strictly unbinds visual presentation name lists from H-17!
--     Pure visual presentation names (BossIntro, *KillPresentation,
--     DisplayInfoBanner, ScyllaFinalStandPresentation, SpellChargePresentation,
--     etc.) NEVER block hero movement, attacks, or interaction and are NEVER
--     hooked as all-seats entries.
--   * ONLY genuine gameplay constraints write H-17:
--       1. grab         (e.g. PolyphemusGrab, enemy grapple/polymorph stun)
--       2. downed       (hero lifeState == "downed")
--       3. room_barrier (LeaveRoom, LoadMap, MapLoad, room-entry barrier)
--       4. xh03_protect (registered XH-03 gameplay lock timers such as
--                        DeathAreaRestoredEntrance, ContractExitPresentation,
--                        MajorQuestCompleted, FamiliarGuard, StartOver)
--       5. dialogue     (active shared/seat dialogue lock)
--   * Capability masks (moveBlocked, attackBlocked, interactBlocked) are
--     deterministically derived from the active H-17 reasons set.

local Hooks = import("hack/hooks.lua")
local SeatContext = import("hack/seat_context.lua")
local Session = import("protocol/session.lua")
local TaskAlias = import("hack/task_alias.lua")

local Part = { methods = {} }
local Game = Part.methods

-- D137 V-05: ONLY real room-transition barriers remain as all-seats flow hooks.
-- Zero presentation names (*KillPresentation, *StageTransition, BossIntro,
-- LastKillPresentation) may ever appear here!
Part.GAMEPLAY_FLOW_ENTRIES = { "LeaveRoom", "LoadMap" }
Part.FLOW_ENTRIES = Part.GAMEPLAY_FLOW_ENTRIES
Part.ALL_ENTRIES = Part.GAMEPLAY_FLOW_ENTRIES

-- Canonical H-17 gameplay constraint categories.
Part.GAMEPLAY_LOCK_KINDS = {
  grab = true,
  downed = true,
  room_barrier = true,
  xh03_protect = true,
  dialogue = true,
}

-- Explicitly recognized gameplay lock reasons (exact names) permitted to write H-17.
Part.GAMEPLAY_LOCK_REASONS = {
  -- room transition & loading barriers
  LeaveRoom = "room_barrier",
  LoadMap = "room_barrier",
  MapLoad = "room_barrier",
  StartOver = "room_barrier",
  RoomTransition = "room_barrier",
  room_barrier = "room_barrier",
  -- downed / defeat state
  downed = "downed",
  Downed = "downed",
  HeroDowned = "downed",
  -- enemy grabs / hard CC
  grab = "grab",
  PolyphemusGrab = "grab",
  PolyphemusChew = "grab",
  EnemyGrab = "grab",
  ChronosPolymorphStun = "grab",
  PolymorphGrab = "grab",
  -- XH-03 gameplay protection timers (§5.2 / §7.1)
  xh03_protect = "xh03_protect",
  DeathAreaRestoredEntrance = "xh03_protect",
  ContractExitPresentation = "xh03_protect",
  MajorQuestCompleted = "xh03_protect",
  MajorQuestCompletedPresentation = "xh03_protect",
  FamiliarGuard = "xh03_protect",
  -- active dialogue interaction lock
  dialogue = "dialogue",
  Narrative = "dialogue",
  PlayTextLines = "dialogue",
}

-- Pure visual presentation names explicitly forbidden from blocking H-17.
Part.FORBIDDEN_VISUAL_NAMES = {
  BossIntro = true,
  LastKillPresentation = true,
  ChronosKillPresentation = true,
  CrawlerMiniBossKillPresentation = true,
  ErisKillPresentation = true,
  GenericBossKillPresentation = true,
  HecateKillPresentation = true,
  InfestedCerberusKillPresentation = true,
  PrometheusKillPresentation = true,
  ScyllaKillPresentation = true,
  TyphonHeadKillPresentation = true,
  ZagreusKillPresentation = true,
  ChronosPhaseTransition = true,
  TyphonFakeDeathTransition = true,
  TyphonHeadStageTransition = true,
  TyphonHeadStageTransitionEM = true,
  ZagreusDeathDefiancePresentation = true,
  ScyllaFinalStandPresentation = true,
  SpellChargePresentation = true,
  DisplayInfoBanner = true,
  DisplayBiomeLocationBanner = true,
  DisplayInfoToast = true,
  RunInterstitialPresentation = true,
  BiomeMapPresentation = true,
  DeathPresentation = true,
  StartDeathLoopPresentation = true,
  HubPostCreditsStartPresentation = true,
  DeathAreaRestorationIllustrationPresentation = true,
  Flashback03MemoryPresentation = true,
  ShowMemorySequence = true,
}

-- Returns true if `name` is a pure visual presentation name that MUST NOT write H-17.
function Part.isVisualPresentationName(name)
  if type(name) ~= "string" or name == "" then return false end
  if Part.GAMEPLAY_LOCK_REASONS[name] ~= nil then return false end
  if Part.FORBIDDEN_VISUAL_NAMES[name] == true then return true end
  if name:match("Presentation$") or name:match("StageTransition$")
    or name:match("StageTransitionEM$") or name:match("PhaseTransition$")
    or name:match("Banner$") or name:match("Toast$") then
    return true
  end
  return false
end

-- Returns true iff `(reason, kind)` is a genuine gameplay constraint allowed to write H-17.
function Part.isGameplayConstraint(reason, kind)
  if kind ~= nil and Part.GAMEPLAY_LOCK_KINDS[kind] == true then
    if type(reason) == "string" and Part.isVisualPresentationName(reason) then
      return false
    end
    return true
  end
  if type(reason) ~= "string" or reason == "" then return false end
  if Part.GAMEPLAY_LOCK_REASONS[reason] ~= nil then return true end
  if Part.isVisualPresentationName(reason) then return false end
  -- Allow prefixed gameplay reasons (e.g. "grab:...", "xh03:...", "barrier:...", "downed:...")
  local prefix = reason:match("^([%a%d_]+):")
  if prefix and (prefix == "grab" or prefix == "downed" or prefix == "room_barrier"
    or prefix == "barrier" or prefix == "xh03" or prefix == "xh03_protect" or prefix == "dialogue") then
    return true
  end
  return false
end

-- D137 V-05: Never scans EnemyData for *KillPresentation / *StageTransition!
-- Returns only genuine gameplay flow barriers (`LeaveRoom`, `LoadMap`).
function Part.resolveAllEntries()
  local out = {}
  for i = 1, #Part.GAMEPLAY_FLOW_ENTRIES do
    out[i] = Part.GAMEPLAY_FLOW_ENTRIES[i]
  end
  return out
end

-- Semantic gameplay controls affected by per-seat locks (move / combat / interact).
Part.SEAT_CONTROLS = {
  Move = true, Attack1 = true, Attack2 = true, Attack3 = true,
  Rush = true, Use = true, Shout = true,
}

local function new()
  return {
    seats = {},
    all = {},
    n = {},
    allCo = setmetatable({}, { __mode = "k" }),
    allMain = 0,
    last = nil,
  }
end

local function bump(st, key) st.n[key] = (st.n[key] or 0) + 1 end

-- Keys: input:<Name>, move:<flag>, control:<Control>:<flag>.
local function inputKey(name) return "input:" .. tostring(name) end
local function moveKey(flag) return "move:" .. tostring(flag) end
local function controlKey(control, flag) return "control:" .. tostring(control) .. ":" .. tostring(flag) end

local function holds(st, seat, key)
  local own = seat ~= nil and st.seats[seat]
  return (own and own[key]) == true or st.all[key] == true
end

local function heldAnywhere(st, key)
  if st.all[key] then return true end
  for _, keys in pairs(st.seats) do if keys[key] then return true end end
  return false
end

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

function Game:SeatBlockEntryName()
  if not self:SeatBlockInAll() then return nil end
  return Part.entryName(self:SeatBlockState())
end

function Game:SeatBlockInAll()
  local st = self:SeatBlockState()
  local co, main = coroutine.running()
  if co == nil or main then return st.allMain > 0 end
  return (st.allCo[co] or 0) > 0
end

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

local function entryName(st)
  local co, main = coroutine.running()
  if co == nil or main then return st.allMainName end
  return st.allName and st.allName[co]
end
Part.entryName = entryName

function Game:SeatBlockSubject()
  local s = self.seatContext
  local g = rom and rom.game
  if type(g) ~= "table" then return nil end
  local hero = SeatContext.taskHero(g)
  if type(s) ~= "table" or hero == nil or g.CurrentRun ~= s.run then return nil end
  return s.seatOf[hero]
end

function Game:SeatBlockTarget()
  if not self.session or not Session.isAuthority(self.session) then return nil end
  local s = self.seatContext
  if type(s) ~= "table" or next(s.seats or {}) == nil then return nil end
  if self:SeatBlockInAll() then return "all", true end
  return self:SeatBlockSubject(), false
end

local function passing(st, fn, ...)
  st.passing = (st.passing or 0) + 1
  local results = table.pack(pcall(fn, ...))
  st.passing = st.passing - 1
  if not results[1] then error(results[2], 0) end
  return table.unpack(results, 2, results.n)
end

local function note(st, verb, key, target)
  st.last = verb .. ":" .. key .. "@" .. tostring(target) .. (target == "all" and ("(" .. tostring(entryName(st)) .. ")") or "")
end

-- D137 H-17 explicit gameplay-lock API: rejects visual presentation names,
-- sets H-17 ONLY for genuine gameplay constraints (grab / downed / room_barrier / xh03_protect / dialogue).
function Game:SeatBlockGameplay(seat, reason, kind)
  local st = self:SeatBlockState()
  if not Part.isGameplayConstraint(reason, kind) then
    bump(st, "visualRejected")
    note(st, "reject_visual", tostring(reason), seat)
    return false, "visual_presentation_rejected"
  end
  local target = seat == "all" and "all" or seat
  if target == nil then return false, "invalid_seat" end
  local key = inputKey(reason)
  bump(st, target == "all" and "addAll" or "addSeat")
  note(st, "add", key, target)
  add(st, key, target, type(self.StockSeat) == "function" and self:StockSeat() or nil)
  return true
end

function Game:SeatUnblockGameplay(seat, reason)
  local st = self:SeatBlockState()
  local key = inputKey(reason)
  local inAll = seat == "all"
  bump(st, "remove")
  note(st, "remove", key, seat)
  remove(st, key, not inAll and seat or nil, inAll, type(self.StockSeat) == "function" and self:StockSeat() or nil)
  return true
end

-- AddInputBlock / RemoveInputBlock ({ Name = ... }).
function Game:SeatInputBlockCall(nextFn, adding, args, ...)
  local st = self:SeatBlockState()
  if (st.passing or 0) > 0 then return nextFn(args, ...) end
  if not adding and type(args) == "table" and args.All then
    local function drop(keys) for key in pairs(keys) do if key:match("^input:") then keys[key] = nil end end end
    drop(st.all)
    for _, keys in pairs(st.seats) do drop(keys) end
    bump(st, "removeAll")
    return nextFn(args, ...)
  end
  local name = type(args) == "table" and args.Name or nil
  if name == nil then return nextFn(args, ...) end
  -- D137 V-05: pure visual presentation names NEVER write H-17!
  if adding and Part.isVisualPresentationName(name) then
    bump(st, "visualRejected")
    note(st, "reject_visual", inputKey(name), "ignored")
    return nil
  end
  local target, inAll = self:SeatBlockTarget()
  if target == nil then
    local key = inputKey(name)
    if not adding and heldAnywhere(st, key) then
      bump(st, "removeNoSeat")
      note(st, "remove", key, "none")
      remove(st, key, nil, false, self:StockSeat())
    end
    if adding and type(st.onAddBlock) == "function" then
      st.onAddBlock(nil, args)
    end
    return nextFn(args, ...)
  end
  local key, stockSeat = inputKey(name), self:StockSeat()
  if adding then
    bump(st, inAll and "addAll" or "addSeat")
    note(st, "add", key, target)
    local added = add(st, key, target, stockSeat)
    if type(st.onAddBlock) == "function" then
      st.onAddBlock(target, args)
    end
    if added then bump(st, "engine"); return nextFn(args, ...) end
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
  if not enabled and Part.isVisualPresentationName(flag) then
    bump(st, "visualRejected")
    note(st, "reject_visual", moveKey(flag), "ignored")
    return nil
  end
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
  flag = flag or "Generic"
  if not enabled and Part.isVisualPresentationName(flag) then
    bump(st, "visualRejected")
    note(st, "reject_visual", controlKey("*", flag), "ignored")
    return nil
  end
  local target, inAll = self:SeatBlockTarget()
  if target == nil or type(names) ~= "table" then return nextFn(names, enabled, flag, ...) end
  bump(st, enabled and "remove" or (inAll and "addAll" or "addSeat"))
  note(st, enabled and "remove" or "add", controlKey("*", flag), target)
  local forStock = controlCall(self, st, names, enabled, flag, target, inAll)
  if #forStock > 0 then bump(st, "engine"); return passing(st, nextFn, forStock, enabled, flag, ...) end
end

-- AddControlBlock(controlName, flag) / RemoveControlBlock(controlName, flag).
function Game:SeatOneControlCall(nextFn, adding, control, flag, ...)
  local st = self:SeatBlockState()
  if (st.passing or 0) > 0 or control == nil or flag == nil then return nextFn(control, flag, ...) end
  if adding and Part.isVisualPresentationName(flag) then
    bump(st, "visualRejected")
    note(st, "reject_visual", controlKey(control, flag), "ignored")
    return nil
  end
  local target, inAll = self:SeatBlockTarget()
  if target == nil then return nextFn(control, flag, ...) end
  bump(st, adding and (inAll and "addAll" or "addSeat") or "remove")
  note(st, adding and "add" or "remove", controlKey(control, flag), target)
  local forStock = controlCall(self, st, { control }, not adding, flag, target, inAll)
  if #forStock > 0 then bump(st, "engine"); return passing(st, nextFn, control, flag, ...) end
end

-- ClearCombatControlBlock(flag).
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
  local map = rom and rom.game and rom.game.SessionMapState
  local unrecorded = false
  for control, data in pairs(type(map) == "table" and type(map.PlayerControlBlocks) == "table" and map.PlayerControlBlocks or {}) do
    if type(data) == "table" and data[flag] and not seen[control] then unrecorded = true end
  end
  if #forStock > 0 then
    bump(st, "engine")
    passing(st, rom.game.ToggleCombatControl, forStock, true, flag)
  end
  if unrecorded then return passing(st, nextFn, flag, ...) end
end

-- Only genuine gameplay flow barriers (LeaveRoom / LoadMap) enter all-seats scope.
function Game:SeatBlockNamedEntry(name, nextFn, ...)
  if Part.isVisualPresentationName(name) then
    local st = self:SeatBlockState()
    bump(st, "visualRejected")
    return nextFn(...)
  end
  local st = self:SeatBlockState()
  bump(st, "allEntry")
  enterAll(st, 1, name)
  local results = table.pack(pcall(nextFn, ...))
  enterAll(st, -1)
  if not results[1] then error(results[2], 0) end
  return table.unpack(results, 2, results.n)
end

Part.AI_TASKS = { "SetAI", "StagedAI" }

function Game:SeatBlockThread(nextFn, func, ...)
  local st = self.seatBlock
  if st == nil or type(func) ~= "function" or not self:SeatBlockInAll() then return nextFn(func, ...) end
  local g = rom.game
  for _, name in ipairs(Part.AI_TASKS) do
    if func == g[name] then bump(st, "allThreadAi"); return nextFn(func, ...) end
  end
  bump(st, "allThread")
  local name = entryName(st)
  local function inside(...)
    enterAll(st, 1, name)
    local results = table.pack(pcall(func, ...))
    enterAll(st, -1)
    if not results[1] then error(results[2], 0) end
    return table.unpack(results, 2, results.n)
  end
  return nextFn(TaskAlias.wrap(inside, func), ...)
end

function Game:EngineInputAllowed()
  local g = rom.game
  local original = Hooks.original(self:Hooks(), g, "IsInputAllowed") or g.IsInputAllowed
  if type(original) ~= "function" then return false end
  local ok, allowed = pcall(original, {})
  return ok and allowed == true
end

function Game:SeatInputAllowed(nextFn, ...)
  local target = self:SeatBlockTarget()
  if target == nil or target == "all" then return nextFn(...) end
  local block = type(self.SeatInputBlock) == "function" and self:SeatInputBlock(target) or self:SeatStockBlocks(target)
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
  for _, name in ipairs(Part.resolveAllEntries()) do
    specs[#specs + 1] = { name, function(nextFn, ...) return self:SeatBlockNamedEntry(name, nextFn, ...) end }
  end
  return specs
end

-- D137 H-17 projection: active gameplay lock reasons + deterministically derived
-- capability masks (moveBlocked, attackBlocked, interactBlocked).
function Game:SeatStockBlocks(seat)
  local st = self:SeatBlockState()
  local reasons, stop, move, attack, interact, buttons
  local function take(keys)
    for key in pairs(keys) do
      local kind, a, b = key:match("^(%a+):([^:]+):?(.*)$")
      local reason
      if kind == "input" then
        stop, move, attack, interact = true, true, true, true
        reason = a
      elseif kind == "move" then
        move = true
        reason = a
      elseif kind == "control" and Part.SEAT_CONTROLS[a] then
        if a == "Move" then
          move = true
        elseif a == "Use" then
          interact = true
          buttons = buttons or {}
          buttons[a] = true
        else
          attack = true
          buttons = buttons or {}
          buttons[a] = true
        end
        reason = b
      end
      if reason then
        reasons = reasons or {}
        reasons["stock:" .. reason] = true
      end
    end
  end
  take(st.all)
  if st.seats[seat] then take(st.seats[seat]) end
  if not reasons then return nil end
  return {
    reasons = reasons,
    stop = stop or nil,
    move = (stop or move) or nil,
    moveBlocked = (stop or move) == true,
    attackBlocked = (stop or attack) == true,
    interactBlocked = (stop or interact) == true,
    buttons = buttons,
  }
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
