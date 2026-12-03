-- Seat context (D047 P1, docs/seat-context.md). Authority only.
--
-- Retail Lua finds "the hero" through the global CurrentRun.Hero. Here that
-- value is a per-task context: while retail Lua runs for one seat's event,
-- CurrentRun.Hero is that seat's hero, so every retail rule that reads it
-- (damage multipliers, invulnerability frames, on-hit boons, trait lookups,
-- data requirements) applies to that seat without changing the rule.
--
-- Switch points:
--   resume(co, threads, func, ...)  Main.lua: every Lua task starts here
--                                   (dispatch = engine triggers, thread) or
--                                   continues here (update after wait,
--                                   notify after waitUntil).
--     start, engine trigger         the seat hero triggerArgs names (Victim,
--                                   AttackerTable, OwnerTable, UserTable,
--                                   TriggeredByTable, then the ids); none and
--                                   started inside a task or scope: that
--                                   context; none at the top level: the
--                                   representative seat.
--     start, thread()               inside a task or scope: that context; at
--                                   the top level: the representative seat.
--     continue                      the context in effect where the task
--                                   yielded; none saved, or that seat left:
--                                   the representative seat.
--   Damage(victim, args)            synchronous scope: the victim if it is a
--                                   seat hero, else the attacker if it is one,
--                                   else no switch.
-- The representative seat (D049): config.seatContextRepresentative,
-- "lowest-live" (the lowest seat that is online and whose hero exists, is not
-- dead and has health) or a seat number (that seat while live, else
-- lowest-live). A disconnected seat is not live: its player is not playing.
--
-- No host seat (D048/D049, P3): every seat is a seat hero. The engine has one
-- retail player unit (_PlayerUnit, the table retail SetupHeroObject attaches
-- CurrentRun.Hero to); the seat it belongs to (stockSeat) is a binding fact
-- given by the Game, like the native guest channel of every other seat.
-- `stock` is that unit's hero table. Above the binding nothing tells seats
-- apart.
--
-- Value at rest (between tasks, where H2T's own step code and retail's
-- per-frame code run): the representative seat's hero. Retail code that
-- binds or sets up the retail player unit runs with the stock hero
-- (StartRoom, SetupHeroObject); every other guarded entry is listed below.
--
-- Seats: the stock hero and every bound guest seat hero that has the retail
-- per-hero fields (Ctx.ready); a seat hero without them is never switched to
-- (counted as seatNotReady, listed as notReady).
--
-- Guards (class C/D, entry functions, not references; installed with the
-- context):
--   C  representative: StartNewRun, EndRun, LeaveRoom, DoPatches (start or end
--      of a night, room change, save patches). Story runs with the task's
--      subject (D047-3: the initiator) or, without one, the representative.
--   C  stock unit: StartRoom, SetupHeroObject (the retail player unit's per-room
--      setup; guest seats get theirs from roomSetup, P2).
--   C  UpdateTimers (Main.lua update, every frame, outside every task): the
--      world part once as the representative; the per-hero timer traits once
--      per other seat in its own context (Ctx.onTimers).
--   D  refresh (UpdateHealthUI, UpdateManaMeterUI, UpdateLifePips): the
--      window's seat; a dedicated server has none and shows the representative.
--   D  per-trait HUD (TraitUIAdd, TraitUIActivateTrait, TraitUIRemove): only
--      for the window's seat (else skipped: another window shows it).
-- The save guard (RequestSave, SaveCheckpoint) is not a context switch and is
-- installed by the Game whatever the mode (hack/seat_context_game.lua).
--
-- Per-seat world fields (P4, hack/seat_fields.lua): retail state of "the
-- hero" kept outside the hero table (fields of CurrentRun, CurrentRoom,
-- MapState, SessionMapState, SessionState, and CombatLogic's file-level
-- recentHeroDamage) goes with CurrentRun.Hero: every assignment above is
-- setHero, which takes the leaving hero's values out of the world and puts
-- the arriving hero's in. The file-level local is swapped in the upvalue of
-- the retail function under the hook chain (CheckInvulnerabilityFrameTrigger,
-- hooked here, entry checks the world holds the running hero's values).
--
-- Invariants (counters in Ctx.line, all 0 in a correct run):
--   leak          a seat hero other than the rest value in CurrentRun.Hero
--                 outside every task and scope (repaired at the next refresh)
--   foreignWrite  CurrentRun.Hero assigned inside a switched task or scope to
--                 a table that is no seat hero (put back)
--   staleContext  a task continued whose saved seat hero left (room change):
--                 it continues as the representative seat (counted, by design
--                 not an error; 0 in one room)
--   openAtRefresh a switch frame still open when the step ran
--   detectMismatch the two task-start detectors disagreed (see below)
-- Errors inside a switch: CurrentRun.Hero is put back, then the error is
-- raised again unchanged (retail resume asserts). `caught` counts those raised
-- while a seat other than the stock seat was the context.
--
-- Telling an engine trigger from thread(): debug.getinfo(level, "f").func is
-- the function Main.lua defined as dispatch (the engine keeps that function
-- and never calls the global by name; live run 1 of the research). Hell2Modding
-- keeps the standard debug library (retail Main.lua itself calls
-- debug.sethook). Without it the module uses the call shape: retail dispatch
-- passes one argument after func, thread() always passes five (arg1..arg5,
-- nils included). With getinfo both are computed and a disagreement is counted.
local Hooks = import("hack/hooks.lua")
local Fields = import("hack/seat_fields.lua")
local Personal = import("hack/seat_personal.lua")
local Ctx = {}

Ctx.MODES = { off = true, on = true }
-- D refresh entries: run as the window's seat (the representative on a dedicated server).
Ctx.VIEW_REFRESH = { "UpdateHealthUI", "UpdateManaMeterUI", "UpdateLifePips" }
-- D per-trait HUD entries: only for the window's seat.
Ctx.VIEW_EVENT = { "TraitUIAdd", "TraitUIActivateTrait", "TraitUIRemove" }
-- C entries run as the representative seat.
Ctx.REPRESENTATIVE = { "StartNewRun", "EndRun", "LeaveRoom", "DoPatches" }
-- C entries of the retail player unit: run as its hero (the stock seat).
Ctx.STOCK_UNIT = { "StartRoom", "SetupHeroObject" }
-- The per-hero timer traits retail UpdateTimers reads (RunLogic.lua:2622-2684).
Ctx.TIMER_TRAITS = { "TimedBuffKeepsake", "ChaosTimeCurse" }
local SUBJECT_TABLES = { "Victim", "AttackerTable", "OwnerTable", "UserTable", "TriggeredByTable" }
local SUBJECT_IDS = { "triggeredById", "AttackerId", "OwnerId" }

local function bump(s, key, by) s.n[key] = (s.n[key] or 0) + (by or 1) end

-- The retail function under the hook chain (a file-level local lives in its
-- upvalues, hack/seat_fields.lua).
local function originalOf(s, g)
  return function(name) return Hooks.original(s.registry or Hooks.new(), g, name) end
end

-- The one switch point: every change of seat by the seat context goes
-- through here; while the context is on, the per-seat world fields (D047 P4)
-- and the seat's personal partition (perseat) go with the hero. Off (or a run
-- that is no longer the game's) it is the bare assignment. The only bare
-- assignments elsewhere put back a hero that a foreign write displaced: the
-- world still holds that hero's fields and partition, nothing is to switch.
local function setHero(s, run, hero)
  local g = s.g
  if g and s.fields and s.mode == "on" and s.installed and run == g.CurrentRun and hero ~= nil then
    Fields.switch(s.fields, g, run, hero, originalOf(s, g))
    -- perseat: the seat's personal GameState/CurrentRun keys (hack/seat_personal.lua).
    local seat = s.seatOf[hero] or (hero == s.stock and s.stockSeat) or nil
    if seat ~= nil and s.personal then Personal.switch(s.personal, g, seat) end
  end
  run.Hero = hero
end

local function validRepresentative(value)
  return value == "lowest-live" or (type(value) == "number" and value >= 1 and value == math.floor(value))
end

function Ctx.new(mode, representative)
  mode = mode or "off"
  assert(Ctx.MODES[mode], "seatContext must be \"off\" or \"on\"")
  representative = representative or "lowest-live"
  assert(validRepresentative(representative), "seatContextRepresentative must be \"lowest-live\" or a seat number")
  return {
    mode = mode, representative = representative, module = Ctx, installed = false,
    detect = nil, engineDispatch = nil,
    -- stock: the retail player unit's hero table; run: the run it belongs to;
    -- rest: the value H2T last set at rest; rep/repSeat: the representative.
    stock = nil, run = nil, rest = nil, stockSeat = nil, windowSeat = nil, rep = nil, repSeat = nil,
    seatOf = {}, idHero = {}, seats = {}, online = {},
    ctxOf = setmetatable({}, { __mode = "k" }),
    -- World tasks (bossmp, combat-risk M3/M6): tasks with no seat subject (a
    -- top-level start without a trigger subject, or started inside such a
    -- task outside every subject scope). worldOf[co] = true; subjectIn[co]
    -- the subject scopes open in that coroutine (a scope may stay open
    -- across a wait), mainSubject those on the main thread. enemyTask[co]
    -- marks an enemy AI task (SetAI / retask) and child threads it spawns,
    -- so cooldowns inside them stay shared rather than split per target seat.
    worldOf = setmetatable({}, { __mode = "k" }), subjectIn = setmetatable({}, { __mode = "k" }), mainSubject = 0,
    enemyTask = setmetatable({}, { __mode = "k" }), worldScopes = 0,
    notReady = {}, seatInfo = {}, frames = 0, mainScopes = 0, maxFrames = 0,
    n = {}, byHandler = {}, last = nil,
    -- P4: the per-seat world fields (hack/seat_fields.lua) that go with CurrentRun.Hero.
    fields = Fields.new(),
    -- perseat: personal GameState/CurrentRun keys per player (hack/seat_personal.lua).
    personal = Personal.new(),
  }
end

-- Fields a state made by an older copy lacks (hot reload): bossmp's world tasks.
function Ctx.adopt(s)
  if s.worldOf == nil then s.worldOf = setmetatable({}, { __mode = "k" }) end
  if s.subjectIn == nil then s.subjectIn = setmetatable({}, { __mode = "k" }) end
  if s.mainSubject == nil then s.mainSubject = 0 end
  if s.enemyTask == nil then s.enemyTask = setmetatable({}, { __mode = "k" }) end
  if s.worldScopes == nil then s.worldScopes = 0 end
end

-- Subject scopes open in the running coroutine (+by).
local function subjectOpen(s, by)
  local co, main = coroutine.running()
  if co == nil or main then
    s.mainSubject = (s.mainSubject or 0) + by
  else
    local n = (s.subjectIn[co] or 0) + by
    s.subjectIn[co] = n > 0 and n or nil
  end
end

function Ctx.active(s) return type(s) == "table" and s.mode == "on" and s.installed == true end

local function stockRun(g)
  local run = g.CurrentRun
  if type(run) == "table" and type(run.Hero) == "table" then return run end
end

-- A seat hero other than the stock seat's (counts `caught`, `taskStartGuest`).
local function isGuest(s, hero) return hero ~= nil and hero ~= s.stock and s.seatOf[hero] ~= nil end
local function isSeatHero(s, hero) return hero ~= nil and (hero == s.stock or s.seatOf[hero] ~= nil) end

-- A seat hero that is up: its table exists, not dead, health above 0
-- (hack/down.lua sets 0 when the retail unit's seat is down).
local function live(hero)
  return type(hero) == "table" and not hero.IsDead and (type(hero.Health) ~= "number" or hero.Health > 0)
end
Ctx.live = live

local function inMain()
  local _, main = coroutine.running()
  return main == true
end

-- The hero for "no subject": the representative seat's hero this step, else
-- the stock hero.
local function representativeHero(s, run)
  if run == s.run then return s.rep or s.stock or run.Hero end
  return run.Hero
end

-- The seat hero a trigger's arguments name, or nil. Every seat counts: an
-- engine trigger fired synchronously inside another seat's scope must switch
-- for its own subject. Unknown units never switch.
function Ctx.subject(s, args)
  if type(args) ~= "table" then return nil end
  for _, key in ipairs(SUBJECT_TABLES) do
    local unit = args[key]
    if unit ~= nil and isSeatHero(s, unit) then return unit end
  end
  for _, key in ipairs(SUBJECT_IDS) do
    local id = args[key]
    if id ~= nil then
      local unit = s.idHero[id]
      if unit then return unit end
    end
  end
end

-- The Damage scope's subject: the victim if it is a seat hero, else the
-- attacker if it is one (heroes never hit each other in retail; the victim's
-- damage-taken rules win), else nil.
function Ctx.damageSubject(s, victim, args)
  if isSeatHero(s, victim) then return victim end
  local attacker = type(args) == "table" and args.AttackerTable or nil
  if isSeatHero(s, attacker) then return attacker end
end

local function handlerName(func)
  if type(func) ~= "function" or not debug or type(debug.getinfo) ~= "function" then return "?" end
  local info = debug.getinfo(func, "S")
  return ((info.short_src or "?"):match("([^/\\]+)$") or "?") .. ":" .. tostring(info.linedefined)
end

local function fail(s, err, guest)
  bump(s, "error")
  if guest then bump(s, "caught") end
  s.last = tostring(err):gsub("%s+", " "):sub(1, 160)
  error(err, 0)
end

-- f(...) with run.Hero = hero; the previous value is put back on every
-- return and error path. Scopes nest. A wait inside a scope is safe: the
-- task's context is remembered by onResume at the yield.
local function scopedAs(s, run, hero, world, f, ...)
  local previous = run.Hero
  local main = inMain()
  -- The outermost scope remembers the rest value, so Ctx.stockHero answers
  -- inside it also while the mode is off (H2T's own seat scopes: a seat's
  -- boon draw and grant, its per-run setup).
  local outermost = (s.scopeDepth or 0) == 0
  if outermost then s.scopeRest, s.scopeRun = previous, run end
  s.scopeDepth = (s.scopeDepth or 0) + 1
  if previous ~= hero then setHero(s, run, hero) end
  if main then s.mainScopes = s.mainScopes + 1 end
  if not world then subjectOpen(s, 1) else s.worldScopes = (s.worldScopes or 0) + 1 end
  local results = table.pack(pcall(f, ...))
  if not world then subjectOpen(s, -1) else s.worldScopes = (s.worldScopes or 0) - 1 end
  if main then s.mainScopes = s.mainScopes - 1 end
  s.scopeDepth = s.scopeDepth - 1
  if outermost then s.scopeRest, s.scopeRun = nil, nil end
  if run.Hero ~= hero then
    bump(s, "foreignWrite")
    s.last = "CurrentRun.Hero assigned inside a seat scope"
    run.Hero = hero -- a repair, not a switch: the world's per-seat fields and partition are still hero's
  end
  if previous ~= hero then setHero(s, run, previous) end
  if not results[1] then fail(s, results[2], isGuest(s, hero)) end
  return table.unpack(results, 2, results.n)
end

-- f(...) with run.Hero = hero, a subject scope: the code inside (and the
-- tasks it starts) runs for that seat.
function Ctx.scoped(s, run, hero, f, ...) return scopedAs(s, run, hero, false, f, ...) end

-- The same as a world scope: hero only stands for "no subject" (a class C
-- guard runs as the representative or the retail unit's seat; a dead
-- task's question asked as the live representative). Tasks started inside
-- stay world tasks.
function Ctx.worldScoped(s, run, hero, f, ...) return scopedAs(s, run, hero, true, f, ...) end

-- A seat hero that is up for a task to follow: live and its seat online.
local function up(s, hero)
  if not live(hero) then return false end
  local seat = s.seatOf[hero] or (hero == s.stock and s.stockSeat) or nil
  return seat == nil or s.online[seat] == true
end
Ctx.up = up

-- Is the running code a world task: no seat subject (bossmp, combat-risk
-- M3/M6)? On the main thread: outside every subject scope. In a task: the
-- task is a world task and no subject scope opened since it resumed.
function Ctx.inWorld(s)
  if type(s) ~= "table" or s.worldOf == nil then return false end
  local co, main = coroutine.running()
  if co == nil or main then return (s.mainSubject or 0) == 0 end
  return s.worldOf[co] == true and s.subjectIn[co] == nil
end

-- Every task start and continuation while the mode is on.
function Ctx.onResume(s, g, original, fromDispatch, co, threads, func, ...)
  local run = stockRun(g)
  if not run then return original(co, threads, func, ...) end
  local previous = run.Hero
  local nested = not inMain() or s.mainScopes > 0
  local want
  if func ~= nil then
    bump(s, "taskStart")
    local subject
    if fromDispatch then
      bump(s, "dispatch")
      if nested then bump(s, "dispatchNested") end
      subject = Ctx.subject(s, (...))
    end
    if subject then want = subject
    elseif nested then want = previous
    else want = representativeHero(s, run) end
    -- A world task: no trigger subject, and started at the top level or
    -- inside a world task outside every subject scope.
    s.worldOf[co] = (not subject and (not nested or Ctx.inWorld(s))) or nil
    local parent, parentMain = coroutine.running()
    local fromEnemy = not parentMain and parent ~= nil
      and ((s.enemyTask and s.enemyTask[parent]) or (s.retasked and s.retasked[parent] ~= nil))
      and (s.subjectIn and s.subjectIn[parent] == nil)
    if s.enemyTask then s.enemyTask[co] = (not subject and nested and fromEnemy) or nil end
    if want ~= previous then
      bump(s, fromDispatch and "dispatchSwitch" or "threadSwitch")
      if fromDispatch then
        local name = handlerName(func)
        s.byHandler[name] = (s.byHandler[name] or 0) + 1
      end
    end
    if isGuest(s, want) then bump(s, "taskStartGuest") end
    local info = s.seatInfo[s.seatOf[want]]
    if info then info.switches = info.switches + 1 end
  else
    bump(s, "resume")
    local saved = s.ctxOf[co]
    if saved ~= nil and not isSeatHero(s, saved) then
      bump(s, "staleContext") -- that seat's hero left (room change, new run)
      saved = nil
    end
    -- An enemy AI task follows its target (Ctx.retask, P5), and a world task
    -- its representative (bossmp M6): a seat that is no longer up (dead,
    -- down, offline) hands the task to the live representative, so retail's
    -- "cut on hero death" checks (StagedAI, IsAIActive, a room thread's
    -- CurrentRun.Hero.IsDead) only fire once every seat is down.
    local target = s.retasked and s.retasked[co]
    local follows = (target ~= nil and target == saved) or s.worldOf[co] == true
    if saved ~= nil and follows and not up(s, saved) and s.rep and s.rep ~= saved and up(s, s.rep) then
      if target == saved then
        bump(s, "aiFollowLive")
        s.retasked[co] = s.rep
      else
        bump(s, "repFollowLive")
      end
      saved = s.rep
    end
    want = saved or representativeHero(s, run)
    if want ~= previous then bump(s, isGuest(s, want) and "resumeToGuest" or "resumeToStock") end
    local info = s.seatInfo[s.seatOf[want]]
    if info then info.switches = info.switches + 1 end
  end
  if want ~= previous then setHero(s, run, want) end
  s.frames = s.frames + 1
  if s.frames > s.maxFrames then s.maxFrames = s.frames end
  local results = table.pack(pcall(original, co, threads, func, ...))
  s.frames = s.frames - 1
  local at = run.Hero
  if at ~= want then
    if isSeatHero(s, at) and s.retasked and s.retasked[co] == at then
      -- the task's own retarget (Ctx.retask): its context from now on
    elseif isSeatHero(s, at) then
      bump(s, "scopeAcrossYield") -- a scope open at the yield, or closed after it
    else
      bump(s, "foreignWrite")
      s.last = "CurrentRun.Hero assigned inside a seat task"
      at = want
      run.Hero = want -- a repair, not a switch: the world's per-seat fields and partition are still want's
    end
  end
  s.ctxOf[co] = at
  if run.Hero ~= previous then setHero(s, run, previous) end
  if not results[1] then
    s.ctxOf[co] = nil
    s.worldOf[co] = nil
    if s.enemyTask then s.enemyTask[co] = nil end
    fail(s, results[2], isGuest(s, want) or isGuest(s, at))
  end
  return table.unpack(results, 2, results.n)
end

-- An enemy AI task's retarget (D047 P5, hack/aggro.lua): from here on the
-- running task's context is `hero` (retail GetTargetId and every later read
-- of CurrentRun.Hero in the task, across its waits, see that seat), until
-- its next retarget. Only directly in a task: inside a synchronous scope, on
-- the main thread, or for a hero the context does not handle it returns
-- false and the caller scopes the one call instead.
function Ctx.retask(s, g, hero)
  local run = stockRun(g)
  if not Ctx.active(s) or not run or inMain() or (s.scopeDepth or 0) > 0 or s.frames <= 0
    or not isSeatHero(s, hero) then return false end
  s.retasked = s.retasked or setmetatable({}, { __mode = "k" })
  if run.Hero ~= hero then bump(s, "retask") end
  -- through the switch point (serialcheck L2 trace: a bare assignment left the
  -- previous target's fields and partition in place, and a thread the task
  -- started in the same slice wrote seat 1's voice records into seat 2's)
  setHero(s, run, hero)
  local co = coroutine.running()
  s.retasked[co] = hero
  s.worldOf[co] = nil -- the task has a subject now (its target)
  if s.enemyTask then s.enemyTask[co] = true end
  return true
end

-- Marks or clears `co` as an enemy AI task (called by Game:AggroTask for SetAI).
function Ctx.setEnemyTask(s, co, value)
  if type(s) == "table" and s.enemyTask and co ~= nil then s.enemyTask[co] = value or nil end
end

function Ctx.onDamage(s, g, original, victim, args, ...)
  local run = stockRun(g)
  if not run then return original(victim, args, ...) end
  local subject = Ctx.damageSubject(s, victim, args)
  if not subject or run.Hero == subject then return original(victim, args, ...) end
  bump(s, "damageScope")
  return Ctx.scoped(s, run, subject, original, victim, args, ...)
end

-- f(...) as `hero` of this step's run (a guard), counted under `key`.
local function guarded(s, g, key, hero, original, ...)
  local run = stockRun(g)
  if run and run == s.run and hero and run.Hero ~= hero then
    bump(s, key)
    return Ctx.worldScoped(s, run, hero, original, ...)
  end
  return original(...)
end

-- Class C: start/end of a night, room change, save patches.
function Ctx.onRepresentative(s, g, original, ...)
  return guarded(s, g, "repGuard", s.rep or s.stock, original, ...)
end

-- The other online seats this step (not `hero`, the one retail runs as).
local function otherSeats(s, hero)
  local list = {}
  for seat, seatHero in pairs(s.seats) do
    if seatHero ~= hero and s.online[seat] and live(seatHero) then list[#list + 1] = { seat = seat, hero = seatHero } end
  end
  table.sort(list, function(a, b) return a.seat < b.seat end)
  return list
end

-- What retail LeaveRoom carries from the hero it runs as into the next room
-- (Fields.CARRY, RoomLogic.lua:4308): done here for every other seat, from
-- its own value, into its own value of the next room.
function Ctx.carryOnLeave(s, g, hero, door)
  local nextRoom = type(door) == "table" and type(door.Room) == "table" and door.Room or nil
  if not nextRoom or not s.fields then return 0 end
  local carried = 0
  for _, other in ipairs(otherSeats(s, hero)) do
    for _, carry in ipairs(Fields.CARRY) do
      local i = Fields.index(carry.from)
      local value = i and Fields.value(s.fields, g, other.hero, i, originalOf(s, g))
      if type(value) == "table" and next(value) ~= nil then
        local copy = {}
        for k, v in pairs(value) do copy[k] = v end
        Fields.put(s.fields, other.hero, nextRoom, carry.to, copy)
        carried = carried + 1
      end
    end
  end
  return carried
end

function Ctx.onLeaveRoom(s, g, original, currentRun, door, ...)
  local hero = s.rep or s.stock
  local run = stockRun(g)
  if run and run == s.run then Ctx.carryOnLeave(s, g, hero, door) end
  return guarded(s, g, "repGuard", hero, original, currentRun, door, ...)
end

-- The per-hero segments of retail StartEncounterEffects (RoomLogic.lua:2795),
-- run with CurrentRun.Hero == hero. The world segments (the encounter's start
-- time, the skip-encounter presentation, the familiar, the EncounterStart
-- notify) and the spell hint presentation (D) are left to the one retail
-- call.
local function encounterStartForHero(g, hero, encounter)
  hero.HitShields = 0                                                                            -- 2798
  if g.SessionMapState then g.SessionMapState.SpellUsed = nil end                                -- 2799
  for _, traitData in pairs(hero.Traits or {}) do                                                -- 2810
    if traitData.EncounterStartWeapon then
      g.FireWeaponFromUnit({ Weapon = traitData.EncounterStartWeapon, Id = hero.ObjectId, DestinationId = hero.ObjectId })
    end
    if traitData.EncounterStartEffect then
      local dataProperties = g.MergeTables(g.EffectData[traitData.EncounterStartEffect.Name].EffectData,
        traitData.EncounterStartEffect.EffectData)
      g.ApplyEffect({ DestinationId = hero.ObjectId, Id = hero.ObjectId, EffectName = traitData.EncounterStartEffect.Name,
        DataProperties = dataProperties })
    end
    if traitData.OnEncounterStartFunction then
      g.thread(g.CallFunctionName, traitData.OnEncounterStartFunction.Name, hero, traitData.OnEncounterStartFunction.Args)
    end
    if traitData.SetupFunction and traitData.SetupFunction.RepeatOnEncounterStart then
      g.thread(g.CallFunctionName, traitData.SetupFunction.Name, hero, traitData.SetupFunction.Args)
    end
    if g.IsTraitActive(traitData) and traitData.UniqueEncounterArgs
      and g.IsGameStateEligible(traitData, traitData.UniqueEncounterArgs.GameStateRequirements) then
      g.thread(g.CallFunctionName, traitData.UniqueEncounterArgs.EncounterThreadedFunctions.FunctionName, encounter,
        traitData.UniqueEncounterArgs.EncounterThreadedFunctions.Args)
    end
    if encounter.EncounterType == "Boss" and not encounter.SkipBossTraits and traitData.BossEncounterShieldHits then -- 2834
      g.MapState.BossShieldTriggers = traitData.BossEncounterShieldHits
      g.MapState.BossShieldFx = traitData.BossShieldFx
      if g.MapState.BossShieldFx then g.CreateAnimation({ Name = traitData.BossShieldFx, DestinationId = hero.ObjectId }) end
    end
  end
  for _, traitData in ipairs(hero.Traits or {}) do                                               -- 2848
    if not encounter.SkipBossTraits and traitData.EncounterPreDamage and g.IsTraitActive(traitData) then
      local damageData, validEnemy = traitData.EncounterPreDamage, false
      if damageData.EnemyType == "Boss" or g.Contains(damageData.ValidRooms, g.CurrentRun.CurrentRoom.Name) then
        for _, unit in pairs(g.ShallowCopyTable(g.ActiveEnemies or {})) do
          if unit.IsBoss then
            g.thread(g.PreDamageBoss, unit, unit.MaxHealth * damageData.PreDamage, damageData)
            validEnemy = true
          end
        end
        if validEnemy then g.ReduceTraitUses(traitData) end
      end
    end
    if traitData.RepeatSpawnEffectOnBoss and traitData.OnEnemySpawnFunction then
      for _, unit in pairs(g.ShallowCopyTable(g.ActiveEnemies or {})) do
        if unit.IsBoss then
          g.thread(g.CallFunctionName, traitData.OnEnemySpawnFunction.FunctionName, unit, traitData.OnEnemySpawnFunction.Args, true)
        end
      end
    end
  end
end
Ctx.encounterStartForHero = encounterStartForHero

-- Retail StartEncounterEffects runs once, as the running task's hero; its
-- per-hero segments then run once for every other online seat, in that
-- seat's context.
function Ctx.onEncounterStart(s, g, original, encounter, ...)
  local results = table.pack(original(encounter, ...))
  local run = stockRun(g)
  if run and run == s.run then
    local enc = encounter or (run.CurrentRoom and run.CurrentRoom.Encounter)
    if type(enc) == "table" then
      for _, other in ipairs(otherSeats(s, run.Hero)) do
        local ok, err = pcall(Ctx.scoped, s, run, other.hero, encounterStartForHero, g, other.hero, enc)
        bump(s, ok and "encounterStartSeat" or "encounterStartSeatError")
        if not ok then s.last = "encounter start seat" .. other.seat .. ": " .. tostring(err):gsub("%s+", " "):sub(1, 120) end
      end
    end
  end
  return table.unpack(results, 1, results.n)
end

-- The per-hero segments of retail EndEncounterEffects (RoomLogic.lua:2869),
-- run with CurrentRun.Hero == hero. Left to the one retail call: the raise-
-- dead and mana-urn cleanup, the assist projectiles, codex unlocks, the
-- familiar's events, the keepsake chamber of the profile (AdvanceKeepsake,
-- GameState: class C), EncounterOverride; and the HUD (TraitUIUpdateText,
-- RecreateLifePips, EncounterEndPresentation and the keepsake expiry
-- presentations: class D, the seat's own window shows its HUD).
local function encounterEndForHero(g, hero, currentRun, currentRoom, currentEncounter)
  if currentEncounter == nil or currentEncounter.EncounterType == "NonCombat" or currentEncounter.SkipEndEncounterEffects then
    return                                                                                       -- 2870
  end
  local sms, ms = g.SessionMapState, g.MapState
  if sms.LaserSpellDown then g.LaserHoldClear() end                                              -- 2873
  g.ClearEffect({ Id = hero.ObjectId, Name = "MiasmaSlow" })                                     -- 2876
  g.UpdateHeroTraitDictionary()
  if currentEncounter == currentRoom.Encounter or currentEncounter == currentRoom.ChallengeEncounter
    or currentEncounter == ms.EncounterOverride then                                             -- 2890
    g.ClearEffect({ Id = hero.ObjectId, Name = "KillDamageBonus" })
    ms.ExCastCount = 0
    if sms.SpellDodge then
      g.SetLifeProperty({ Property = "DodgeChance", Value = -g.GetTotalHeroTraitValue("HexUsedDodgeBuff"),
        ValueChangeType = "Add", DestinationId = hero.ObjectId, DataValue = false })
    end
    if sms.SpellSpeed then
      local totalMoveSpeedChange = g.GetTotalHeroTraitValue("HexUsedMoveSpeedBuff", { IsMultiplier = true })
      if not g.IsEmpty(ms.HexMoveSpeedPropertyChanges) and totalMoveSpeedChange ~= 1 then
        g.ApplyUnitPropertyChanges(hero, ms.HexMoveSpeedPropertyChanges, true, true)
      end
    end
  end
  if currentEncounter == currentRoom.Encounter or currentEncounter == ms.EncounterOverride then  -- 2928
    local traitsToRemove = {}
    local encounter = currentRun.CurrentRoom.Encounter
    for _, trait in ipairs(hero.Traits or {}) do
      if trait.EncounterEndFunctionName ~= nil then
        g.thread(g.CallFunctionName, trait.EncounterEndFunctionName, trait, trait.EncounterEndFunctionArgs)
      end
      if encounter.EncounterType == "Boss" and not encounter.SkipBossTraits then
        if trait.BossEncounterShieldHits and trait.BossShieldFx then
          g.StopAnimation({ Name = trait.BossShieldFx, DestinationId = hero, IncludeCreatedAnimations = true })
        end
        if trait.UsesAsBosses then
          trait.RemainingUses = trait.RemainingUses - 1
          if trait.RemainingUses <= 0 then traitsToRemove[#traitsToRemove + 1] = trait end
        end
        if trait.Name == "LowHealthCritKeepsake" and g.IsTraitActive(trait) then
          trait.CustomName = trait.ZeroBonusTrayText
          g.ReduceTraitUses(trait, { Force = true })
          trait.MaxHealthMultiplier = 1
          trait.CapMaxHealth = -1
          if trait.PropertyChanges and trait.PropertyChanges[1] then
            g.ApplyUnitPropertyChange(hero, trait.PropertyChanges[1], true, true)
            trait.PropertyChanges[1].ChangeValue = 1
          end
          g.ValidateMaxHealth()
        end
      end
      if not currentRoom.IgnoreEncounterUses and trait.RemainingUses ~= nil and trait.UsesAsEncounters
        and (not trait.UsesRequireSpawnMultiplier or (trait.UsesRequireSpawnMultiplier and not currentEncounter.BlockSpawnMultipliers)) then
        if trait.HoldRemainingRooms ~= nil and trait.HoldRemainingRooms > 0 then
          trait.HoldRemainingRooms = trait.HoldRemainingRooms - 1
        else
          trait.RemainingUses = trait.RemainingUses - 1
          if trait.RemainingUses <= 0 then traitsToRemove[#traitsToRemove + 1] = trait end
        end
      end
    end
    if not currentRoom.SkipRoomsPerUpgrade then                                                  -- 2977
      for _, traitData in ipairs(hero.Traits or {}) do
        if traitData.CurrentKeepsakeDamageBonus and traitData.CurrentKeepsakeDamageBonus > 1 then
          traitData.CurrentKeepsakeDamageBonus = traitData.CurrentKeepsakeDamageBonus - traitData.DecayRate
          if traitData.CurrentKeepsakeDamageBonus <= 1 then
            traitData.CustomTrayText = traitData.ZeroBonusTrayText
            traitData.CurrentKeepsakeDamageBonus = 1
            g.ReduceTraitUses(traitData, { Force = true })
          end
        end
        if traitData.EscalatingKeepsakeValue then
          traitData.EscalatingKeepsakeValue = traitData.EscalatingKeepsakeValue + traitData.EscalatingKeepsakeGrowthPerRoom
        end
        if traitData.EscalatingCostumeValue then
          traitData.EscalatingCostumeValue = traitData.EscalatingCostumeValue + traitData.EscalatingCostumeValueGrowthPerRoom
        end
      end
    end
    for _, trait in ipairs(traitsToRemove) do g.RemoveTraitData(hero, trait) end                 -- 2997
    if not currentRoom.SkipRoomsPerUpgrade then g.CheckChamberTraits() end
    if ms.TransformArgs then g.EndSpellTransform() end                                           -- 3006
    if ms.UsedBlockDeath then ms.UsedBlockDeath = nil end
  end
end
Ctx.encounterEndForHero = encounterEndForHero

-- Retail EndEncounterEffects runs once (as the running task's hero); its
-- per-hero segments then run once for every other online seat.
function Ctx.onEncounterEnd(s, g, original, currentRun, currentRoom, currentEncounter, ...)
  local run = stockRun(g)
  local ranAs = run and run.Hero
  local results = table.pack(original(currentRun, currentRoom, currentEncounter, ...))
  run = stockRun(g)
  if run and run == s.run and type(currentRoom) == "table" then
    for _, other in ipairs(otherSeats(s, ranAs)) do
      local ok, err = pcall(Ctx.scoped, s, run, other.hero, encounterEndForHero, g, other.hero, currentRun or run,
        currentRoom, currentEncounter)
      bump(s, ok and "encounterEndSeat" or "encounterEndSeatError")
      if not ok then s.last = "encounter end seat" .. other.seat .. ": " .. tostring(err):gsub("%s+", " "):sub(1, 120) end
    end
  end
  return table.unpack(results, 1, results.n)
end

-- Encounter and room events (RunEventsGeneric over encounter / room data)
-- that give something to "the hero": retail runs them once, for the hero of
-- the task that runs the event. Each name maps to what every other online
-- seat then gets, in its own context (the world part, waits and presentation
-- stay with the one retail call). Found by scanning the event lists of
-- EncounterData*/RoomData*/EncounterSets for functions whose body acts on
-- CurrentRun.Hero (docs/seat-context.md §11.10).
Ctx.HERO_EVENTS = {
  -- TraitLogic.lua:457: waits, presentation, then AddTraitToHero(args) (the
  -- surface curse of OpeningGeneratedN, EncounterData_Opening.lua:34).
  AddTraitToHeroSource = function(g, hero, source, args)
    local grant = {}
    for k, v in pairs(type(args) == "table" and args or {}) do grant[k] = v end
    grant.TraitData = nil
    g.AddTraitToHero(grant)
  end,
  -- EventLogic.lua: AddTraitToHero({ TraitName = "InfernalContractBoon" }) (EncounterData_Boss.lua:1590).
  AwardContractTrait = function(g, hero, ...) g.AwardContractTrait(...) end,
  -- BiomeStateLogic.lua: the hero part of a biome start room: the old
  -- biome-state traits off (RemoveAllBiomeStateTraits), the trait of the
  -- state retail just chose on (CurrentRun.BiomeStateName).
  CheckBiomeStateStart = function(g, hero, currentRoom)
    if type(currentRoom) ~= "table" or not currentRoom.BiomeStartRoom then return end
    g.RemoveAllBiomeStateTraits()
    local name = g.CurrentRun.BiomeStateName
    local data = name and g.BiomeStateData and g.BiomeStateData.BiomeStates and g.BiomeStateData.BiomeStates[name]
    if data and data.TraitName then
      g.AddTraitToHero({ TraitName = data.TraitName, SkipUIUpdate = true, SkipPriorityTray = true })
    end
    g.UpdateHeroTraitDictionary()
  end,
  -- RoomLogic.lua:2716: ending rooms (I_Story01, Q_Story01) clear boons/curses
  -- and restore HP for every seat's hero.
  SetupHeroForEnding = function(g, hero, ...)
    if type(hero) == "table" and type(hero.SpeechParams) ~= "table" then hero.SpeechParams = {} end
    g.SetupHeroForEnding(...)
    if type(g.UpdateHeroTraitDictionary) == "function" then g.UpdateHeroTraitDictionary() end
  end,
}

-- Hero events that run during LeavePostPresentationEvents (after room.Leaving
-- has retired guest units betweenRooms) or apply to every hero table of the
-- run regardless of live/bound state: fan out to s.heroes.byKey as well.
Ctx.HERO_EVENTS_ALL_RUN = { SetupHeroForEnding = true }

local function allRunHeroes(s, run, hero)
  local list, seen = {}, {}
  if hero then seen[hero] = true end
  for seat, seatHero in pairs(s.seats) do
    if type(seatHero) == "table" and not seen[seatHero] then
      seen[seatHero] = true
      list[#list + 1] = { seat = seat, hero = seatHero }
    end
  end
  local book = s.heroes
  if type(book) == "table" and book.run == run and type(book.byKey) == "table" then
    for _, seatHero in pairs(book.byKey) do
      if type(seatHero) == "table" and not seen[seatHero] then
        seen[seatHero] = true
        list[#list + 1] = { seat = s.seatOf[seatHero] or 0, hero = seatHero }
      end
    end
  end
  table.sort(list, function(a, b) return a.seat < b.seat end)
  return list
end

function Ctx.onHeroEvent(s, g, name, original, ...)
  local run = stockRun(g)
  local ranAs = run and run.Hero
  local results = table.pack(original(...))
  -- (original can wait: the run and the seats are read again after it)
  run = stockRun(g)
  local perSeat = s.module.HERO_EVENTS[name]
  if run and run == s.run and perSeat then
    -- With the global name inside perSeat calling retail again (whole-function
    -- events), the hook passes straight through: the guard flag below.
    if s.heroEventDepth then return table.unpack(results, 1, results.n) end
    s.heroEventDepth = true
    local targets = s.module.HERO_EVENTS_ALL_RUN and s.module.HERO_EVENTS_ALL_RUN[name]
      and allRunHeroes(s, run, ranAs) or otherSeats(s, ranAs)
    for _, other in ipairs(targets) do
      local ok, err = pcall(Ctx.scoped, s, run, other.hero, perSeat, g, other.hero, ...)
      bump(s, ok and "heroEventSeat" or "heroEventSeatError")
      s.heroEvents = s.heroEvents or {}
      s.heroEvents[name] = (s.heroEvents[name] or 0) + (ok and 1 or 0)
      if not ok then s.last = name .. " seat" .. other.seat .. ": " .. tostring(err):gsub("%s+", " "):sub(1, 120) end
    end
    s.heroEventDepth = nil
  end
  return table.unpack(results, 1, results.n)
end

-- The retail player unit's per-room setup.
function Ctx.onStockUnit(s, g, original, ...)
  return guarded(s, g, "stockGuard", s.stock, original, ...)
end

-- The window's own seat hero (D): none on a dedicated server, so the
-- representative's.
local function windowHero(s)
  local seat = s.windowSeat or s.repSeat
  return seat and s.seats[seat] or s.rep or s.stock
end

function Ctx.onView(s, g, original, ...)
  return guarded(s, g, "viewGuard", windowHero(s), original, ...)
end

-- A per-trait HUD entry for another seat than the window's: skipped (that
-- seat's own window shows it, D040/D041).
function Ctx.onViewEvent(s, g, original, ...)
  local run = stockRun(g)
  if run and run == s.run and isSeatHero(s, run.Hero) and run.Hero ~= windowHero(s) then
    bump(s, "viewSkipped")
    return nil
  end
  return original(...)
end

-- Retail update (Main.lua:481) calls UpdateTimers every frame outside every
-- task. Its world part (game and run time, biome timer) runs once, as the
-- representative; its per-hero part (timer traits, RunLogic.lua:2622-2684)
-- runs for each other live seat holding such a trait, in that seat's context,
-- with the world part held still (times put back, no biome timer).
function Ctx.onTimers(s, g, original, elapsed, ...)
  local run = stockRun(g)
  if not run or run ~= s.run then return original(elapsed, ...) end
  local rep = s.rep or s.stock
  guarded(s, g, "timerGuard", rep, original, elapsed, ...)
  for seat, hero in pairs(s.seats) do
    if hero ~= rep and not hero.IsDead and type(hero.TraitDictionary) == "table" then
      local holds = false
      for _, name in ipairs(Ctx.TIMER_TRAITS) do if hero.TraitDictionary[name] then holds = true end end
      if holds and g.GameState then
        local game, active = g.GameState, run.ActiveBiomeTimer
        local held = { game.TotalTime, game.GameplayTime, run.TotalTime, run.GameplayTime, run.BiomeTime }
        run.ActiveBiomeTimer = nil
        bump(s, "timerSeat")
        local ok, err = pcall(Ctx.scoped, s, run, hero, original, elapsed, ...)
        game.TotalTime, game.GameplayTime, run.TotalTime, run.GameplayTime, run.BiomeTime =
          held[1], held[2], held[3], held[4], held[5]
        run.ActiveBiomeTimer = active
        if not ok then s.last = "timers seat" .. seat .. ": " .. tostring(err):gsub("%s+", " "):sub(1, 120) end
      end
    end
  end
end

-- Entry of a retail function that uses a per-seat file-level local: the
-- world's per-seat values are the running hero's (a CurrentRun.Hero H2T did
-- not set is adopted).
function Ctx.onFieldEntry(s, g)
  local run = stockRun(g)
  if not run or not s.fields then return end
  s.fields.n.entry = s.fields.n.entry + 1
  setHero(s, run, run.Hero)
end

-- The tag a retail scheduler call uses: a hero tag while a seat hero runs
-- is that seat's own (Fields.seatTag); anything else is unchanged.
function Ctx.tagFor(s, g, tag)
  if tag == nil or not s.installed then return tag end
  local run = stockRun(g)
  local hero = run and run.Hero
  local seat = hero and s.seatOf[hero]
  if not seat or not Fields.isSeatTag(hero, tag) then return tag end
  s.fields.n.tags = (s.fields.n.tags or 0) + 1
  return Fields.seatTag(tag, seat)
end

-- The cooldown / count-window key for the running call (UtilityLogic.lua
-- CheckCooldown / CheckCooldownNoTrigger / TriggerCooldown / ResetCooldown /
-- CheckCountInWindow, reading SessionState.GlobalCooldowns / GlobalCounts).
-- Only tasks with a hero seat subject (active context, not a world task,
-- not an enemy AI task, not inside a class C/D world scope) get a seat
-- prefix, so per-seat boon cooldowns (PoseidonSplash, etc.) are isolated
-- while world and enemy AI cooldowns (NewOilSpawned, PrometheusForesight)
-- stay shared.
function Ctx.cooldownKey(s, g, name)
  if name == nil or not Ctx.active(s) then return name end
  local run = stockRun(g)
  if not run or run ~= s.run or (s.worldScopes or 0) > 0 or Ctx.inWorld(s) then return name end
  local co, main = coroutine.running()
  if not main and co ~= nil and ((s.enemyTask and s.enemyTask[co]) or (s.retasked and s.retasked[co] ~= nil)) then
    return name
  end
  local seat = s.seatOf[run.Hero]
  if not seat then return name end
  bump(s, "cooldownSeat")
  return "H2T/seat/" .. seat .. "/" .. tostring(name)
end

-- wait/waitUnmodified(duration, tag, persist), SetElapsedTimeMultiplier(m,
-- tag, args): the tag is argument 2; SetThreadWait(tag, duration),
-- HasThread, killTaggedThreads, hurryUpWaitingThreads: argument 1.
function Ctx.onTag(s, g, nextFn, position, a, b, c)
  if position == 1 then
    if a == nil then return nextFn(a, b, c) end
    return nextFn(Ctx.tagFor(s, g, a), b, c)
  end
  if b == nil then return nextFn(a, b, c) end
  return nextFn(a, Ctx.tagFor(s, g, b), c)
end

-- "key=value ..." of a seat hero's per-seat world fields (`keys` = names, or
-- nil for every field not at retail's start value).
function Ctx.fieldsOf(s, g, hero, keys)
  return Fields.describe(s.fields, g, hero, keys, originalOf(s, g))
end

-- Which detector says this task start is an engine trigger. byCaller: the
-- engine's dispatch is one of the callers above the hook (the registry's
-- dispatcher and chain are tail calls in between).
function Ctx.detectDispatch(s, byCaller, ...)
  local byShape = select("#", ...) == 1
  if s.detect ~= "getinfo" then return byShape end
  if byCaller ~= byShape then bump(s, "detectMismatch") end
  return byCaller
end

-- Levels above the hook function: the registry's chain and dispatcher are
-- tail calls (no frame in 5.2+; a "(tail call)" level in 5.1), then the
-- caller of the retail global.
local function calledByDispatch(s, getinfo)
  for level = 3, 6 do
    local info = getinfo(level, "f")
    if not info then return false end
    if info.func == s.engineDispatch then return true end
  end
  return false
end

-- Picks the task-start detector once. The engine's dispatch is the global
-- Main.lua defined (nothing in src/ hooks it).
local function chooseDetector(s, g)
  if s.detect then return end
  local getinfo = debug and debug.getinfo
  local dispatch = g.dispatch
  if type(getinfo) == "function" and type(dispatch) == "function" then
    local ok, info = pcall(getinfo, dispatch, "S")
    local src = ok and type(info) == "table" and tostring(info.short_src or info.source or "") or ""
    -- Live the engine loads Main.lua as a string chunk named "Main"
    -- (short_src `[string "Main"]`, p1 run 3); offline loadfile gives a path.
    local name = src:match('^%[string "(.-)"%]$') or src
    local file = (name:match("([^/\\]+)$") or ""):gsub("%.lua$", "")
    if file == "Main" then
      s.detect, s.engineDispatch = "getinfo", dispatch
      return
    end
    s.detectWhy = "dispatch is not Main.lua's (" .. src:sub(-40) .. ")"
  else
    s.detectWhy = "no debug.getinfo"
  end
  s.detect = "shape"
end

-- The context's hooks (registry owner "seatContext"). Each passes straight
-- through while the mode is off and calls s.module, the newest copy after a
-- reload.
function Ctx.hooks(s, g)
  local getinfo = debug and debug.getinfo
  local specs = {
    { "resume", function(nextFn, co, threads, func, ...)
      if s.mode ~= "on" then return nextFn(co, threads, func, ...) end
      local fromDispatch = false
      if func ~= nil then
        local byCaller = s.detect == "getinfo" and calledByDispatch(s, getinfo)
        fromDispatch = s.module.detectDispatch(s, byCaller, ...)
      end
      return s.module.onResume(s, g, nextFn, fromDispatch, co, threads, func, ...)
    end },
    { "Damage", function(nextFn, victim, args, ...)
      if s.mode ~= "on" then return nextFn(victim, args, ...) end
      return s.module.onDamage(s, g, nextFn, victim, args, ...)
    end },
    { "UpdateTimers", function(nextFn, ...)
      if s.mode ~= "on" then return nextFn(...) end
      return s.module.onTimers(s, g, nextFn, ...)
    end },
  }
  for _, name in ipairs({ "CheckCooldown", "CheckCooldownNoTrigger", "TriggerCooldown", "ResetCooldown",
      "CheckCountInWindow" }) do
    specs[#specs + 1] = { name, function(nextFn, key, ...)
      if s.mode ~= "on" or key == nil then return nextFn(key, ...) end
      return nextFn(s.module.cooldownKey(s, g, key), ...)
    end }
  end
  -- P4 (§11.8): the scheduler functions that take a thread tag. A hero tag
  -- (Fields.isSeatTag) gets the running seat as a suffix, so each seat has
  -- its own named threads (ManaRegenStartup, ManaRegenInterval, ...).
  for name, position in pairs({ wait = 2, waitUnmodified = 2, SetElapsedTimeMultiplier = 2, SetThreadWait = 1,
      HasThread = 1, killTaggedThreads = 1, hurryUpWaitingThreads = 1 }) do
    specs[#specs + 1] = { name, function(nextFn, ...)
      if s.mode ~= "on" then return nextFn(...) end
      return s.module.onTag(s, g, nextFn, position, ...)
    end }
  end
  -- P4: the retail functions that read and write a file-level local of
  -- "the hero" (hack/seat_fields.lua LOCALS). The registry keeps the retail
  -- original, whose upvalue the context swaps per seat; on entry the world
  -- is made to hold the running hero's values.
  for _, fnName in pairs(Fields.LOCALS) do
    specs[#specs + 1] = { fnName, function(nextFn, ...)
      if s.mode ~= "on" then return nextFn(...) end
      s.module.onFieldEntry(s, g)
      return nextFn(...)
    end }
  end
  local function add(names, method)
    for _, name in ipairs(names) do
      specs[#specs + 1] = { name, function(nextFn, ...)
        if s.mode ~= "on" then return nextFn(...) end
        return s.module[method](s, g, nextFn, ...)
      end }
    end
  end
  add(Ctx.REPRESENTATIVE, "onRepresentative")
  -- P4 phase 2: the per-seat halves of retail functions that act for one
  -- hero inside a world step (§11.9).
  for i, spec in ipairs(specs) do
    if spec[1] == "LeaveRoom" then
      specs[i] = { "LeaveRoom", function(nextFn, ...)
        if s.mode ~= "on" then return nextFn(...) end
        return s.module.onLeaveRoom(s, g, nextFn, ...)
      end }
    end
  end
  specs[#specs + 1] = { "StartEncounterEffects", function(nextFn, ...)
    if s.mode ~= "on" then return nextFn(...) end
    return s.module.onEncounterStart(s, g, nextFn, ...)
  end }
  specs[#specs + 1] = { "EndEncounterEffects", function(nextFn, ...)
    if s.mode ~= "on" then return nextFn(...) end
    return s.module.onEncounterEnd(s, g, nextFn, ...)
  end }
  for name, method in pairs(Ctx.HERO_EVENTS) do
    specs[#specs + 1] = { name, function(nextFn, ...)
      if s.mode ~= "on" then return nextFn(...) end
      return s.module.onHeroEvent(s, g, name, nextFn, ...)
    end }
  end
  add(Ctx.STOCK_UNIT, "onStockUnit")
  add(Ctx.VIEW_REFRESH, "onView")
  add(Ctx.VIEW_EVENT, "onViewEvent")
  return specs
end

-- Installs the hooks once per state into `reg` (the Game's registry; a
-- private one when none is given). Later calls re-sync them (a hot reload
-- rebuilds the chain, never stacks a layer).
function Ctx.install(s, g, reg)
  s.module = Ctx
  if not s.installed and (type(g.resume) ~= "function" or type(g.Damage) ~= "function") then
    return false, "retail Main.lua/CombatLogic not loaded"
  end
  chooseDetector(s, g)
  s.g = g
  s.fields = s.fields or Fields.new()
  s.registry = reg or s.registry or Hooks.new()
  Hooks.sync(s.registry, g, "seatContext", Ctx.hooks(s, g))
  s.installed = true
  return true
end

-- A seat hero other than the rest value left in CurrentRun.Hero outside
-- every task and scope: counted and put back. Uses the seats of the last
-- refresh (the binding of a leaked seat may no longer resolve). Call before
-- reading the seat bindings.
function Ctx.repair(s, g)
  if not s.installed then return end
  if s.frames ~= 0 or s.mainScopes ~= 0 then
    bump(s, "openAtRefresh")
    s.frames, s.mainScopes, s.mainSubject, s.worldScopes = 0, 0, 0, 0
  end
  Ctx.adopt(s)
  local run = stockRun(g)
  if run and run == s.run and s.rest and run.Hero ~= s.rest and isSeatHero(s, run.Hero) then
    bump(s, "leak")
    s.last = "seat hero left in CurrentRun.Hero at rest"
    setHero(s, run, s.rest)
  end
end

-- The retail per-hero fields a hero table needs before retail rules may run
-- with it as "the hero": SetupHeroObject's per-room flag tables
-- (RoomLogic.lua:1687) and UpdateHeroTraitDictionary's caches, one table per
-- PreCacheTraitValues key (HeroData.lua:261). Live 2026-12-01 (p1 run 2): a
-- guest hero without them, switched in by an OnHit, raised
-- PowersLogic.lua:136 ipairs(nil) in retail CheckOnDamagedPowers and the
-- engine stopped on the script error. A seat whose hero is not ready is not
-- switched to (P2 makes every seat hero ready through retail setup).
local READY_TABLES = { "Traits", "TraitDictionary", "HeroTraitValuesCache", "InvulnerableFlags", "UntargetableFlags",
  "ImmuneToForceFlags", "PhasingFlags" }

function Ctx.ready(g, hero)
  if type(hero) ~= "table" then return false, "hero" end
  for _, key in ipairs(READY_TABLES) do
    if type(hero[key]) ~= "table" then return false, key end
  end
  local cache = hero.HeroTraitValuesCache
  if type(g.PreCacheTraitValues) == "table" then
    local missing
    for key in pairs(g.PreCacheTraitValues) do
      if type(cache[key]) ~= "table" and (not missing or key < missing) then missing = key end
    end
    if missing then return false, "HeroTraitValuesCache." .. missing end
  end
  return true
end

-- True when the context switches for this hero (the primary, or a ready
-- guest seat hero registered at the last refresh).
function Ctx.handles(s, hero)
  return Ctx.active(s) and hero ~= nil and isSeatHero(s, hero)
end

-- Seat hero tables (D047 P2). Retail builds CurrentRun.Hero once per run
-- (StartNewRun, RunLogic.lua:439: CreateNewHero ... UpdateHeroTraitDictionary)
-- and keeps that table across every room; each room only binds a new unit to
-- it (SetupHeroObject). A guest seat does the same: one hero table per run and
-- roster slot, created here, kept in s.heroes, bound to the seat's unit of
-- each room. Its traits, health, mana and weapons therefore stay with it.
-- `key` is the roster slot table (it survives disconnects; ObjectId and the
-- connection generation do not identify the owner of a run's hero).
function Ctx.createSeatHero(s, g, run, key)
  local book = s.heroes
  if not book or book.run ~= run then
    book = { run = run, byKey = {}, fresh = setmetatable({}, { __mode = "k" }) }
    s.heroes = book
  end
  local hero = book.byKey[key]
  if hero then return hero, false end
  -- Retail's default branch (no previous run, no weapon argument): the
  -- default weapon and its SecondaryWeapon, as the primary's first run has
  -- (RunLogic.lua:18-23). The weapon-argument branch gives only the attack
  -- (live p2 run 6: Weapons.WeaponStaffBall missing on the seat).
  hero = g.CreateNewHero(nil)
  -- StartNewRun's per-hero steps after CreateNewHero. Keepsake, familiar,
  -- aspect, arcana and last stands come from the save profile (GameState of
  -- the primary player) and are not equipped on a guest seat (docs §P2 table).
  if type(g.UpdateHeroTraitDictionary) == "function" then Ctx.scoped(s, run, hero, g.UpdateHeroTraitDictionary) end
  book.byKey[key] = hero
  book.fresh[hero] = true
  return hero, true
end

-- The run's seat hero of a roster slot, if one was created.
function Ctx.seatHeroOf(s, run, key)
  local book = s.heroes
  return book and book.run == run and book.byKey[key] or nil
end

-- Retail per-room hero setup, segment by segment (docs/seat-context.md §P2
-- table). SetupHeroObject (RoomLogic.lua:1647) and the hero part of
-- StartRoom (RoomLogic.lua:1067), run for a guest seat hero in its own context
-- once per room load. The engine-side part (finding the _PlayerUnit, AttachLua,
-- HeroTeam, GatherAndEquipWeapons, light, costume, attachment textures, light
-- bar) is the guest unit's binding (native h2t_guest_owner, EquipGuestStaff)
-- and is not repeated here.
local ROOM_RESET = {
  InvulnerableFlags = function() return {} end, UntargetableFlags = function() return {} end,
  ImmuneToForceFlags = function() return {} end, PhasingFlags = function() return {} end,
  QueuedVoiceLines = function() return {} end, ReserveManaSources = function() return {} end,
  ReserveHealthSources = function() return {} end, ActiveEffects = function() return {} end,
  SpeechParams = function(hero) return hero.SpeechParams or {} end,
  ReserveHealthExtra = function(hero) return hero.ReserveHealthExtra or 0 end,
  Frozen = function() return false end, Mute = function() return false end, Reloading = function() return false end,
  ComboCount = function() return 0 end, ComboReady = function() return false end, VacuumRush = function() return false end,
}
local ROOM_CLEAR = { "PlayingVoiceLine", "StatusAnimation", "PrevStatusAnimation", "BlockStatusAnimations",
  "KillStealVictimId", "KillStolenFromId" }

-- Runs with CurrentRun.Hero == hero. firstSetup: the hero's first room of the
-- run (retail StartRoom: firstRoomOfRun applies Lua upgrades and validates
-- the maximums).
local function roomSetup(g, hero, room, firstSetup)
  -- SetupHeroObject
  if room and room.HeroOverwrites ~= nil then g.OverwriteSelf(hero, room.HeroOverwrites) end   -- 1659
  for key, value in pairs(ROOM_RESET) do hero[key] = value(hero) end                             -- 1686-1709
  for _, key in ipairs(ROOM_CLEAR) do hero[key] = nil end
  local mana = hero.ManaData
  if mana and mana.BaseManaRegen and mana.BaseManaRegen > 0 then                                -- 1710
    g.ManaRegenSetup(hero, { Name = "Innate", ManaRegenPerSecond = mana.BaseManaRegen })
  end
  if g.ConfigOptionCache and g.ConfigOptionCache.EasyMode then                                   -- 1714
    if not g.HeroHasTrait("GodModeTrait") then g.AddTraitToHero({ TraitName = "GodModeTrait", SkipUIUpdate = true }) end
  else
    g.RemoveTrait(hero, "GodModeTrait")
  end
  g.UpdateHeroTraitDictionary()                                                                  -- 1722
  g.CheckActivatedTraits(hero, { SkipPresentation = true })
  g.ApplyTraitUpgrade(hero, firstSetup)
  g.ApplyTraitSetupFunctions(hero)
  g.ApplyAllTraitWeapons(hero)
  for _, trait in ipairs(hero.Traits) do                                                         -- 1729
    if trait.RoomCooldown ~= nil then g.IncrementTraitCooldown(trait) end
    if trait.TimeCooldown ~= nil then g.IncrementTraitCooldown(trait, trait.TimeCooldown) end
  end
  g.ClampSprintSpeed(hero)
  g.CheckPrevTraitsManaReserveShrineUpgrade(hero)                                                -- 1748
  g.RunEventsGeneric(g.HeroData.SetupEvents, hero)
  -- StartRoom, hero part
  if firstSetup then g.ValidateMaxHealth(); g.ValidateMaxMana() end                             -- 1116
  for weaponName in pairs(hero.Weapons or {}) do                                                 -- 1186
    local data = g.GetWeaponData(hero, weaponName)
    if data ~= nil then g.RunEventsGeneric(data.StartRoomEvents, data) end
  end
  g.ApplyTraitSetupFunctions(hero, { Context = "StartRoom" })                                    -- 1199
  g.ApplyTraitSetupFunctions(hero, { Context = "EnterRoom" })
  g.RunTraitThreads(hero)                                                                        -- 1294
  g.UpdateWeaponMana()
end

-- Exposed for tests: the same segments for the primary (offline integrity).
Ctx.heroRoomSetup = roomSetup

function Ctx.setupSeat(s, g, run, seat, hero)
  local load = type(g.SessionState) == "table" and g.SessionState.MapLoads or 0
  local info = s.seatInfo[seat]
  if not info or info.hero ~= hero or info.load ~= load then
    info = { hero = hero, load = load, boundAt = tonumber(g._worldTime) or 0, setups = 0, switches = 0,
      total = info and info.hero == hero and info.total or 0 }
    s.seatInfo[seat] = info
  end
  if info.setupDone or info.setupFailed or type(g.UpdateHeroTraitDictionary) ~= "function" then return info end
  local book = s.heroes
  local firstSetup = book and book.run == run and book.fresh[hero] or false
  local ok, err = pcall(Ctx.scoped, s, run, hero, roomSetup, g, hero, run.CurrentRoom, firstSetup)
  if ok and firstSetup then book.fresh[hero] = nil end
  info.total = info.total + 1
  info.setups = info.setups + 1
  bump(s, ok and "seatSetup" or "seatSetupError")
  if ok then info.setupDone = true
  else
    info.setupFailed = true
    info.setupError = tostring(err):gsub("%s+", " "):sub(1, 120)
    s.last = "seat setup: " .. info.setupError
  end
  return info
end


-- Once per authority step, outside every task, whatever the mode (the
-- accessors below answer from it). stockSeat = the seat the retail player
-- unit belongs to (nil before anyone joined); bound = { [seat] = hero } for
-- the other seats bound in this room; online = { [seat] = true } for the
-- connected seats.
function Ctx.refresh(s, g, stockSeat, bound, online, identities)
  s.g = g
  s.fields = s.fields or Fields.new()
  s.personal = s.personal or Personal.new()
  Personal.bind(s.personal, g, identities, online)
  Fields.ensureIgnores(g)
  Ctx.repair(s, g)
  local run = stockRun(g)
  local seats, seatOf, idHero, notReady = {}, {}, {}, {}
  local guests = {}
  for seat, hero in pairs(bound or {}) do
    if type(hero) == "table" and seat ~= stockSeat then
      guests[hero] = true
      local info = run and Ctx.active(s) and Ctx.setupSeat(s, g, run, seat, hero)
      local ok, missing = Ctx.ready(g, hero)
      if ok then
        seats[seat] = hero
        if info and not info.readyAt then info.readyAt = tonumber(g._worldTime) or 0 end
      else
        notReady[seat] = missing
        if not (s.notReady and s.notReady[seat] == missing) then bump(s, "seatNotReady") end
      end
    end
  end
  s.notReady = notReady
  s.stockSeat = stockSeat
  -- The stock hero: what retail last put in CurrentRun.Hero (a new run, a
  -- hub load, a checkpoint restore), not a value H2T set at rest.
  if run then
    if run ~= s.run or (run.Hero ~= s.rest and not guests[run.Hero]) or not s.stock then
      if not guests[run.Hero] then s.stock = run.Hero end
    end
    s.run = run
    if stockSeat and s.stock then seats[stockSeat] = s.stock end
  else
    s.stock, s.run, s.rest = nil, nil, nil
  end
  for seat, hero in pairs(seats) do
    seatOf[hero] = seat
    if hero.ObjectId ~= nil then idHero[hero.ObjectId] = hero end
  end
  if s.stock and s.stock.ObjectId ~= nil and idHero[s.stock.ObjectId] == nil then idHero[s.stock.ObjectId] = s.stock end
  s.seats, s.seatOf, s.idHero = seats, seatOf, idHero
  s.online = online or {}
  -- Representative seat (D049): online and live.
  -- In the Crossroads (CurrentHubRoom set) retail keeps the ended night's
  -- IsDead = true on the stock hero: it is not a combat down-state, so the
  -- stock hero stays eligible and the rest hero stays s.stock (D089: Hub
  -- dialogues such as HecateHideAndSeek01..03 require CurrentRun.Hero.IsDead).
  local hub = rawget(g, "CurrentHubRoom")
  local inHub = type(hub) == "table" and type(rawget(hub, "Name")) == "string"
  local function eligible(seat)
    return s.online[seat] and (live(seats[seat]) or (inHub and seats[seat] == s.stock))
  end
  local order = {}
  for seat in pairs(seats) do order[#order + 1] = seat end
  table.sort(order)
  local repSeat
  if type(s.representative) == "number" and eligible(s.representative) then
    repSeat = s.representative
  else
    if type(s.representative) == "number" then bump(s, "representativeFallback") end
    for _, seat in ipairs(order) do
      if eligible(seat) then repSeat = seat; break end
    end
  end
  if repSeat ~= s.repSeat then bump(s, "representativeChange") end
  s.repSeat = repSeat
  s.rep = (inHub and s.stock) or (repSeat and seats[repSeat]) or s.stock
  -- Value at rest: the representative while the context is on.
  if run and Ctx.active(s) and s.rep then
    setHero(s, run, s.rep)
    s.rest = s.rep
  elseif run then
    s.rest = run.Hero
  end
end

-- The retail player unit's hero table, whatever the current task context.
function Ctx.stockHero(s, g)
  local run = stockRun(g)
  if not run then return nil end
  if type(s) == "table" and run == s.run and s.stock then return s.stock end
  if type(s) == "table" and (s.scopeDepth or 0) > 0 and s.scopeRun == run and s.scopeRest then return s.scopeRest end
  return run.Hero
end

-- The representative seat's hero (D049), whatever the current task context.
function Ctx.representative(s, g)
  local run = stockRun(g)
  if not run then return nil end
  if type(s) == "table" and run == s.run and s.rep then return s.rep, s.repSeat end
  return Ctx.stockHero(s, g)
end

-- The hero of the running task (CurrentRun.Hero now): retail's "the hero" of
-- the code that runs at this moment. Every H2T reader of the current value
-- goes through here (P3 audit); nil without a run.
function Ctx.taskHero(g)
  local run = type(g) == "table" and g.CurrentRun
  return type(run) == "table" and run.Hero or nil
end

-- The run of the running task, when it has a hero table.
Ctx.heroRun = stockRun

-- off | on. Installs the wrappers the first time the mode is on, so a mode
-- that was never on leaves every retail function untouched.
function Ctx.setMode(s, g, mode, reg)
  if not Ctx.MODES[mode] then return nil, "mode must be on or off" end
  if mode == "on" then
    local ok, why = Ctx.install(s, g, reg)
    if not ok then return nil, why end
  else
    for co in pairs(s.ctxOf) do s.ctxOf[co] = nil end
    -- Off: retail's own value at rest, the stock hero.
    local run = stockRun(g)
    -- (the world's per-seat fields back to the stock hero's while still on)
    if run and run == s.run and s.stock then setHero(s, run, s.stock); s.rest = s.stock end
    -- perseat: the save's own personal values back (the template, world entries merged).
    if s.personal then Personal.detach(s.personal, g) end
  end
  s.mode = mode
  return true
end

function Ctx.setRepresentative(s, value)
  if value == "lowest-live" then s.representative = value; return true end
  local seat = tonumber(value)
  if not validRepresentative(seat) then return nil, "representative must be lowest-live or a seat number" end
  s.representative = seat
  return true
end

function Ctx.clear(s)
  s.n, s.byHandler, s.last, s.maxFrames = {}, {}, nil, s.frames
end

-- Integrity (P2): the key sets of the primary hero table and a seat hero
-- table, top level and the nested tables retail builds per hero. A difference
-- with a reason here is expected; any other difference is "unexplained".
-- Keys are compared by presence (a non-nil value), not by value.
local NESTED = { "HeroTraitValuesCache", "Elements", "GodBoonRarities", "BoonData", "ManaData", "ManaRegenSources",
  "SlottedTraits", "Weapons" }
Ctx.INTEGRITY_REASONS = {
  -- Run start from the primary's save profile (StartNewRun): not equipped on a guest seat.
  LastStands = "profile: last stands (InitHeroLastStands, arcana)", MaxLastStands = "profile: last stands",
  -- Engine binding and presentation of the primary's unit (SetupHeroObject engine part).
  AttachedLightId = "presentation: SetupHeroLight on the primary unit",
  -- Values that exist once the hero did something (combat, input, deaths).
  LastKillTime = "event state", LastAttackTime = "event state", PrevPositionX = "event state",
  PrevPositionY = "event state", ["SlottedTraits.*"] = "held traits differ per seat",
  ["Weapons.*"] = "equipped weapons differ per seat",
  ["ManaRegenSources.*"] = "regen sources follow held traits",
  IsDead = "seat down state", KillStealVictimId = "event state",
  -- Retail sets these only for a hero that holds traits (live p2 run 1).
  AllUpgradableHammers = "UpdateHeroTraitDictionary sets it only with held traits (TraitLogic.lua:658)",
  UpgradableHammerCount = "UpdateHeroTraitDictionary sets it only with held traits (TraitLogic.lua:659)",
  TraitAnimationAnchors = "created by AddTraitData with the first trait (TraitLogic.lua:884)",
  -- On-demand lookup cache beyond PreCacheTraitValues (those keys are a readiness condition).
  ["HeroTraitValuesCache.*"] = "GetHeroTraitValues caches a key when it is first read (TraitLogic.lua:416)",
  -- Combat and voice state of the moment.
  OutgoingDamageModifiers = "created by AddTraitData for a trait with damage modifiers (TraitLogic.lua:975)",
  HealthBuffer = "combat state (CombatLogic.lua:1678)", HitShields = "combat state (CombatLogic.lua:4990)",
  Hits = "hit counter of the victim (CombatLogic.lua:3558)",
  PlayingVoiceLine = "voice line playing now (cleared per room, RoomLogic.lua:1691)",
  StatusAnimation = "status animation playing now (cleared per room, RoomLogic.lua:1697)",
}

local function present(t)
  local keys = {}
  for k, v in pairs(t) do if v ~= nil then keys[k] = true end end
  return keys
end

local function reasonFor(key)
  local reasons = Ctx.INTEGRITY_REASONS
  return reasons[key] or reasons[(key:match("^([^.]+)%.") or "") .. ".*"]
end

-- { missing = {key=reason|false}, extra = {...}, unexplained = n, sizes } for
-- `hero` against `primary` (missing: the primary has it, the seat does not).
function Ctx.integrity(primary, hero)
  local out = { missing = {}, extra = {}, unexplained = 0, primaryKeys = 0, seatKeys = 0 }
  if type(primary) ~= "table" or type(hero) ~= "table" then return nil end
  local function compare(a, b, prefix)
    local ka, kb = present(a), present(b)
    for k in pairs(ka) do
      if prefix == "" then out.primaryKeys = out.primaryKeys + 1 end
      if not kb[k] then out.missing[prefix .. tostring(k)] = reasonFor(prefix .. tostring(k)) or false end
    end
    for k in pairs(kb) do
      if prefix == "" then out.seatKeys = out.seatKeys + 1 end
      if not ka[k] then out.extra[prefix .. tostring(k)] = reasonFor(prefix .. tostring(k)) or false end
    end
  end
  compare(primary, hero, "")
  for _, key in ipairs(NESTED) do
    if type(primary[key]) == "table" and type(hero[key]) == "table" then compare(primary[key], hero[key], key .. ".") end
  end
  for _, side in ipairs({ out.missing, out.extra }) do
    for _, reason in pairs(side) do if not reason then out.unexplained = out.unexplained + 1 end end
  end
  return out
end

local function sortedKeys(t)
  local keys = {}
  for k in pairs(t) do keys[#keys + 1] = k end
  table.sort(keys)
  return keys
end

-- One row of what a hero table carries between rooms (`seatctx integrity`).
function Ctx.heroSummary(hero)
  if type(hero) ~= "table" then return "none" end
  local traits, weapons = {}, {}
  for _, trait in ipairs(type(hero.Traits) == "table" and hero.Traits or {}) do
    if type(trait) == "table" then traits[#traits + 1] = tostring(trait.Name) .. ":" .. tostring(trait.Rarity) end
  end
  for name, on in pairs(type(hero.Weapons) == "table" and hero.Weapons or {}) do if on then weapons[#weapons + 1] = tostring(name) end end
  table.sort(traits)
  table.sort(weapons)
  return ("id=%s hp=%s/%s mana=%s/%s dead=%s traits=%s weapons=%s"):format(tostring(hero.ObjectId), tostring(hero.Health),
    tostring(hero.MaxHealth), tostring(hero.Mana), tostring(hero.MaxMana), tostring(hero.IsDead == true),
    #traits > 0 and table.concat(traits, ",") or "none", #weapons > 0 and table.concat(weapons, ",") or "none")
end

-- Rows for `seatctx integrity`: one per difference, unexplained ones marked.
function Ctx.integrityRows(primary, hero)
  local result = Ctx.integrity(primary, hero)
  if not result then return { "integrity unavailable (no hero table)" } end
  local rows = { ("keys primary=%d seat=%d missing=%d extra=%d unexplained=%d"):format(result.primaryKeys,
    result.seatKeys, #sortedKeys(result.missing), #sortedKeys(result.extra), result.unexplained) }
  for _, side in ipairs({ "missing", "extra" }) do
    for _, key in ipairs(sortedKeys(result[side])) do
      local reason = result[side][key]
      rows[#rows + 1] = ("%s %s %s"):format(side, key, reason and ("reason=" .. reason:gsub("%s", "_")) or "UNEXPLAINED")
    end
  end
  return rows
end

local INVARIANTS = { "leak", "foreignWrite", "staleContext", "openAtRefresh", "detectMismatch", "caught", "error" }

function Ctx.line(s)
  local parts = {}
  for _, key in ipairs(INVARIANTS) do parts[#parts + 1] = key .. "=" .. (s.n[key] or 0) end
  return ("seatContext mode=%s installed=%s detect=%s representative=%s repSeat=%s %s"):format(
    s.mode, tostring(s.installed), tostring(s.detect or "-"), tostring(s.representative), tostring(s.repSeat or "-"),
    table.concat(parts, " "))
end

-- Status rows: the invariant line, every counter, the switched handlers.
function Ctx.lines(s)
  local out = { Ctx.line(s) }
  local keys = {}
  for k in pairs(s.n) do keys[#keys + 1] = k end
  table.sort(keys)
  local counters = {}
  for _, k in ipairs(keys) do counters[#counters + 1] = k .. "=" .. s.n[k] end
  out[#out + 1] = "seatContextCounters " .. (#counters > 0 and table.concat(counters, " ") or "none")
    .. " maxFrames=" .. s.maxFrames
  local seats = {}
  for seat, hero in pairs(s.seats) do seats[#seats + 1] = seat .. ":" .. tostring(hero.ObjectId) end
  table.sort(seats)
  local waiting = {}
  for seat, missing in pairs(s.notReady or {}) do waiting[#waiting + 1] = seat .. ":" .. missing end
  table.sort(waiting)
  local online = {}
  for seat in pairs(s.online or {}) do online[#online + 1] = seat end
  table.sort(online)
  out[#out + 1] = "seatContextSeats stockSeat=" .. tostring(s.stockSeat or "-") .. " online="
    .. (#online > 0 and table.concat(online, ",") or "none") .. " seats=" .. (#seats > 0 and table.concat(seats, ",") or "none")
    .. " notReady=" .. (#waiting > 0 and table.concat(waiting, ",") or "none")
    .. (s.detectWhy and (" detectWhy=" .. s.detectWhy:gsub("%s", "_")) or "")
    .. (s.last and (" last=" .. tostring(s.last):gsub("%s", "_")) or "")
  local infos, checks = {}, {}
  for seat, info in pairs(s.seatInfo or {}) do
    infos[#infos + 1] = ("seat%d=load:%s,setups:%d,setup:%s,readyAfter:%s,guestTasks:%d,roomSetups:%d"):format(seat,
      tostring(info.load), info.setups,
      info.setupDone and "ok" or (info.setupFailed and ("error:" .. tostring(info.setupError):gsub("[%s,]", "_")) or "none"),
      info.readyAt and ("%.2fs"):format(info.readyAt - info.boundAt) or "never", info.switches, info.total or 0)
    local result = s.stock and info.hero ~= s.stock and Ctx.integrity(s.stock, info.hero)
    if result then
      local unexplained = {}
      for _, side in ipairs({ "missing", "extra" }) do
        for key, reason in pairs(result[side]) do if not reason then unexplained[#unexplained + 1] = side:sub(1, 1) .. ":" .. key end end
      end
      table.sort(unexplained)
      checks[#checks + 1] = ("seat%d=ready:%s,traits:%d,keys:%d/%d,diff:%d,unexplained:%s"):format(seat,
        s.seats[seat] == info.hero and "yes" or "no", #(info.hero.Traits or {}), result.seatKeys, result.primaryKeys,
        #sortedKeys(result.missing) + #sortedKeys(result.extra),
        #unexplained > 0 and table.concat(unexplained, "+") or "none")
    end
  end
  table.sort(infos)
  table.sort(checks)
  out[#out + 1] = "seatContextSetup " .. (#infos > 0 and table.concat(infos, " ") or "none")
  out[#out + 1] = "seatContextIntegrity " .. (#checks > 0 and table.concat(checks, " ") or "none")
  local handlers = {}
  for k, v in pairs(s.byHandler) do handlers[#handlers + 1] = k .. "=" .. v end
  table.sort(handlers)
  out[#out + 1] = "seatContextHandlers " .. (#handlers > 0 and table.concat(handlers, ",") or "none")
  out[#out + 1] = Personal.line(s.personal or Personal.new(), s.g)
  local F = s.fields
  local owner = F and F.owner and (s.seatOf[F.owner] or (F.owner == s.stock and s.stockSeat)) or nil
  out[#out + 1] = s.g and Fields.line(F, s.g, originalOf(s, s.g), owner) or Fields.line(F, {}, nil, owner)
  return out
end

return Ctx
