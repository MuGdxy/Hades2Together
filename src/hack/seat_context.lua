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
-- "lowest-live" (the lowest seat whose hero exists, is not dead and has
-- health) or a seat number (that seat while live, else lowest-live).
--
-- Value at rest (between tasks, where H2T's own step code runs): the primary
-- hero table, as retail. P3 moves the rest value to the representative seat
-- once H2T's own readers of CurrentRun.Hero are rewritten.
--
-- Seats: the primary hero and every bound guest seat hero that has the
-- retail per-hero fields (Ctx.ready); a seat hero without them is never
-- switched to (counted as seatNotReady, listed as notReady).
--
-- Guards (P3 seeds, not complete): RequestSave runs with the rest hero (the
-- save holds CurrentRun); UpdateHealthUI / UpdateManaMeterUI / UpdateLifePips
-- run with the authority window's own seat hero.
--
-- Invariants (counters in Ctx.line, all 0 in a correct run):
--   leak          a seat hero other than the rest hero in CurrentRun.Hero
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
-- while a non-primary seat was the context.
--
-- Telling an engine trigger from thread(): debug.getinfo(2, "f").func is the
-- function Main.lua defined as dispatch (the engine keeps that function and
-- never calls the global by name; live run 1 of the research). Hell2Modding
-- keeps the standard debug library (retail Main.lua itself calls
-- debug.sethook; guest_splash uses debug.getupvalue). Without it the module
-- uses the call shape: retail dispatch passes one argument after func,
-- thread() always passes five (arg1..arg5, nils included). With getinfo both
-- are computed and a disagreement is counted.
local Ctx = {}

Ctx.MODES = { off = true, on = true }
local VIEW_FUNCTIONS = { "UpdateHealthUI", "UpdateManaMeterUI", "UpdateLifePips" }
local SUBJECT_TABLES = { "Victim", "AttackerTable", "OwnerTable", "UserTable", "TriggeredByTable" }
local SUBJECT_IDS = { "triggeredById", "AttackerId", "OwnerId" }

local function bump(s, key, by) s.n[key] = (s.n[key] or 0) + (by or 1) end

local function validRepresentative(value)
  return value == "lowest-live" or (type(value) == "number" and value >= 1 and value == math.floor(value))
end

function Ctx.new(mode, representative)
  mode = mode or "off"
  assert(Ctx.MODES[mode], "seatContext must be \"off\" or \"on\"")
  representative = representative or "lowest-live"
  assert(validRepresentative(representative), "seatContextRepresentative must be \"lowest-live\" or a seat number")
  return {
    mode = mode, representative = representative, module = Ctx, installed = false, wrapped = {},
    detect = nil, engineDispatch = nil,
    primary = nil, primaryRun = nil, hostSeat = nil, rep = nil, repSeat = nil,
    seatOf = {}, idHero = {}, seats = {},
    ctxOf = setmetatable({}, { __mode = "k" }),
    notReady = {}, seatInfo = {}, frames = 0, mainScopes = 0, maxFrames = 0,
    n = {}, byHandler = {}, last = nil,
  }
end

function Ctx.active(s) return type(s) == "table" and s.mode == "on" and s.installed == true end

local function stockRun(g)
  local run = g.CurrentRun
  if type(run) == "table" and type(run.Hero) == "table" then return run end
end

local function isGuest(s, hero) return hero ~= nil and hero ~= s.primary and s.seatOf[hero] ~= nil end
local function isSeatHero(s, hero) return hero ~= nil and (hero == s.primary or s.seatOf[hero] ~= nil) end

local function inMain()
  local _, main = coroutine.running()
  return main == true
end

-- The hero for "no subject": the representative seat's hero this step, else
-- the rest hero.
local function representativeHero(s, run)
  if s.rep and run == s.primaryRun then return s.rep end
  return run.Hero
end

-- The seat hero a trigger's arguments name, or nil. The primary counts: an
-- engine trigger fired synchronously inside a guest scope must switch back
-- for a primary-subject event. Unknown units never switch.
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
function Ctx.scoped(s, run, hero, f, ...)
  local previous = run.Hero
  local main = inMain()
  run.Hero = hero
  if main then s.mainScopes = s.mainScopes + 1 end
  local results = table.pack(pcall(f, ...))
  if main then s.mainScopes = s.mainScopes - 1 end
  if run.Hero ~= hero then
    bump(s, "foreignWrite")
    s.last = "CurrentRun.Hero assigned inside a seat scope"
  end
  run.Hero = previous
  if not results[1] then fail(s, results[2], isGuest(s, hero)) end
  return table.unpack(results, 2, results.n)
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
    if want ~= previous then
      bump(s, fromDispatch and "dispatchSwitch" or "threadSwitch")
      if fromDispatch then
        local name = handlerName(func)
        s.byHandler[name] = (s.byHandler[name] or 0) + 1
      end
    end
    if isGuest(s, want) then
      bump(s, "taskStartGuest")
      local info = s.seatInfo[s.seatOf[want]]
      if info then info.switches = info.switches + 1 end
    end
  else
    bump(s, "resume")
    local saved = s.ctxOf[co]
    if saved ~= nil and not isSeatHero(s, saved) then
      bump(s, "staleContext") -- that seat's hero left (room change, new run)
      saved = nil
    end
    want = saved or representativeHero(s, run)
    if want ~= previous then bump(s, isGuest(s, want) and "resumeToGuest" or "resumeToPrimary") end
    if isGuest(s, want) then
      local info = s.seatInfo[s.seatOf[want]]
      if info then info.switches = info.switches + 1 end
    end
  end
  run.Hero = want
  s.frames = s.frames + 1
  if s.frames > s.maxFrames then s.maxFrames = s.frames end
  local results = table.pack(pcall(original, co, threads, func, ...))
  s.frames = s.frames - 1
  local at = run.Hero
  if at ~= want then
    if isSeatHero(s, at) then
      bump(s, "scopeAcrossYield") -- a scope open at the yield, or closed after it
    else
      bump(s, "foreignWrite")
      s.last = "CurrentRun.Hero assigned inside a seat task"
      at = want
    end
  end
  s.ctxOf[co] = at
  run.Hero = previous
  if not results[1] then
    s.ctxOf[co] = nil
    fail(s, results[2], isGuest(s, want) or isGuest(s, at))
  end
  return table.unpack(results, 2, results.n)
end

function Ctx.onDamage(s, g, original, victim, args, ...)
  local run = stockRun(g)
  if not run then return original(victim, args, ...) end
  local subject = Ctx.damageSubject(s, victim, args)
  if not subject or run.Hero == subject then return original(victim, args, ...) end
  bump(s, "damageScope")
  return Ctx.scoped(s, run, subject, original, victim, args, ...)
end

-- RequestSave (class C): the rest hero, the one CurrentRun is saved with.
function Ctx.onSave(s, g, original, ...)
  local run = stockRun(g)
  if run and run == s.primaryRun and s.primary and run.Hero ~= s.primary then
    bump(s, "saveGuard")
    return Ctx.scoped(s, run, s.primary, original, ...)
  end
  return original(...)
end

-- HUD (class D): this window's own seat hero.
function Ctx.onView(s, g, original, ...)
  local run = stockRun(g)
  local own = s.hostSeat and s.seats[s.hostSeat]
  if run and run == s.primaryRun and own and run.Hero ~= own then
    bump(s, "viewGuard")
    return Ctx.scoped(s, run, own, original, ...)
  end
  return original(...)
end

-- Which detector says this task start is an engine trigger.
function Ctx.detectDispatch(s, caller, ...)
  local byShape = select("#", ...) == 1
  if s.detect ~= "getinfo" then return byShape end
  local byCaller = caller == s.engineDispatch
  if byCaller ~= byShape then bump(s, "detectMismatch") end
  return byCaller
end

-- Picks the task-start detector once. The engine's dispatch is the global
-- Main.lua defined (nothing in src/ wraps it).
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

local function wrap(s, g, name, make)
  local current = g[name]
  if type(current) ~= "function" or s.wrapped[name] then return end
  local wrapper = make(current)
  s.wrapped[name] = { wrapper = wrapper, original = current }
  g[name] = wrapper
end

-- Installs the wrappers once per state (they call s.module, the newest copy
-- after a reload, and pass straight through while the mode is off).
function Ctx.install(s, g)
  s.module = Ctx
  if s.installed then return true end
  if type(g.resume) ~= "function" or type(g.Damage) ~= "function" then return false, "retail Main.lua/CombatLogic not loaded" end
  chooseDetector(s, g)
  local getinfo = debug and debug.getinfo
  wrap(s, g, "resume", function(original)
    return function(co, threads, func, ...)
      if s.mode ~= "on" then return original(co, threads, func, ...) end
      local fromDispatch = false
      if func ~= nil then
        local caller = s.detect == "getinfo" and getinfo(2, "f").func or nil
        fromDispatch = s.module.detectDispatch(s, caller, ...)
      end
      return s.module.onResume(s, g, original, fromDispatch, co, threads, func, ...)
    end
  end)
  wrap(s, g, "Damage", function(original)
    return function(victim, args, ...)
      if s.mode ~= "on" then return original(victim, args, ...) end
      return s.module.onDamage(s, g, original, victim, args, ...)
    end
  end)
  wrap(s, g, "RequestSave", function(original)
    return function(...)
      if s.mode ~= "on" then return original(...) end
      return s.module.onSave(s, g, original, ...)
    end
  end)
  for _, name in ipairs(VIEW_FUNCTIONS) do
    wrap(s, g, name, function(original)
      return function(...)
        if s.mode ~= "on" then return original(...) end
        return s.module.onView(s, g, original, ...)
      end
    end)
  end
  s.installed = true
  return true
end

-- A seat hero other than the rest hero left in CurrentRun.Hero outside every
-- task and scope: counted and put back. Uses the seats of the last refresh
-- (the binding of a leaked guest may no longer resolve). Call before reading
-- the seat bindings.
function Ctx.repair(s, g)
  if not s.installed then return end
  if s.frames ~= 0 or s.mainScopes ~= 0 then
    bump(s, "openAtRefresh")
    s.frames, s.mainScopes = 0, 0
  end
  local run = stockRun(g)
  if run and run == s.primaryRun and s.primary and run.Hero ~= s.primary and s.seatOf[run.Hero] then
    bump(s, "leak")
    s.last = "seat hero left in CurrentRun.Hero at rest"
    run.Hero = s.primary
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

-- P2 minimum (pulled into P1): what retail SetupHeroObject does for the hero
-- table at every room start (RoomLogic.lua:1686-1709, the per-room block)
-- and retail UpdateHeroTraitDictionary (TraitLogic.lua:600), run for a guest
-- seat hero in its own context, once per room load. The engine-side part of
-- SetupHeroObject (AttachLua, HeroTeam, weapons, light, costume, light bar)
-- belongs to the guest unit's binding and is not repeated here; trait setup
-- functions, mana regen and cooldowns are P2.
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

local function roomSetup(g, hero)
  for key, value in pairs(ROOM_RESET) do hero[key] = value(hero) end
  for _, key in ipairs(ROOM_CLEAR) do hero[key] = nil end
  g.UpdateHeroTraitDictionary()
end

function Ctx.setupSeat(s, g, run, seat, hero)
  local load = type(g.SessionState) == "table" and g.SessionState.MapLoads or 0
  local info = s.seatInfo[seat]
  if not info or info.hero ~= hero or info.load ~= load then
    info = { hero = hero, load = load, boundAt = tonumber(g._worldTime) or 0, setups = 0, switches = 0 }
    s.seatInfo[seat] = info
  end
  if info.setupDone or info.setupFailed or type(g.UpdateHeroTraitDictionary) ~= "function" then return info end
  local ok, err = pcall(Ctx.scoped, s, run, hero, roomSetup, g, hero)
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

local function live(hero)
  return type(hero) == "table" and not hero.IsDead and (type(hero.Health) ~= "number" or hero.Health > 0)
end

-- Once per authority step, outside every task. hostSeat = the seat whose hero
-- is the rest hero (nil on a dedicated server); bound = { [seat] = hero } for
-- the other seats bound in this room.
function Ctx.refresh(s, g, hostSeat, bound)
  if not s.installed then return end
  Ctx.repair(s, g)
  local run = stockRun(g)
  local seats, seatOf, idHero, notReady = {}, {}, {}, {}
  for seat, hero in pairs(bound or {}) do
    if type(hero) == "table" and seat ~= hostSeat then
      local info = run and s.mode == "on" and Ctx.setupSeat(s, g, run, seat, hero)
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
  s.hostSeat = hostSeat
  if run then
    s.primary, s.primaryRun = run.Hero, run
    if hostSeat then seats[hostSeat] = run.Hero end
  else
    s.primary, s.primaryRun = nil, nil
  end
  for seat, hero in pairs(seats) do
    seatOf[hero] = seat
    if hero.ObjectId ~= nil then idHero[hero.ObjectId] = hero end
  end
  if run and idHero[run.Hero.ObjectId] == nil and run.Hero.ObjectId ~= nil then idHero[run.Hero.ObjectId] = run.Hero end
  s.seats, s.seatOf, s.idHero = seats, seatOf, idHero
  -- Representative seat.
  local order = {}
  for seat in pairs(seats) do order[#order + 1] = seat end
  table.sort(order)
  local repSeat
  if type(s.representative) == "number" and live(seats[s.representative]) then
    repSeat = s.representative
  else
    if type(s.representative) == "number" then bump(s, "representativeFallback") end
    for _, seat in ipairs(order) do
      if live(seats[seat]) then repSeat = seat; break end
    end
  end
  s.repSeat = repSeat
  s.rep = repSeat and seats[repSeat] or (run and run.Hero) or nil
end

-- The rest hero (the primary hero table), whatever the current task context.
function Ctx.primaryHero(s, g)
  local run = stockRun(g)
  if not run then return nil end
  if Ctx.active(s) and run == s.primaryRun and s.primary then return s.primary end
  return run.Hero
end

-- off | on. Installs the wrappers the first time the mode is on, so a mode
-- that was never on leaves every retail function untouched.
function Ctx.setMode(s, g, mode)
  if not Ctx.MODES[mode] then return nil, "mode must be on or off" end
  if mode == "on" then
    local ok, why = Ctx.install(s, g)
    if not ok then return nil, why end
  else
    for co in pairs(s.ctxOf) do s.ctxOf[co] = nil end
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
  out[#out + 1] = "seatContextSeats host=" .. tostring(s.hostSeat or "-") .. " seats=" .. (#seats > 0 and table.concat(seats, ",") or "none")
    .. " notReady=" .. (#waiting > 0 and table.concat(waiting, ",") or "none")
    .. (s.detectWhy and (" detectWhy=" .. s.detectWhy:gsub("%s", "_")) or "")
    .. (s.last and (" last=" .. tostring(s.last):gsub("%s", "_")) or "")
  local infos = {}
  for seat, info in pairs(s.seatInfo or {}) do
    infos[#infos + 1] = ("seat%d=load:%s,setups:%d,setup:%s,readyAfter:%s,guestTasks:%d"):format(seat, tostring(info.load),
      info.setups, info.setupDone and "ok" or (info.setupFailed and ("error:" .. tostring(info.setupError):gsub("[%s,]", "_")) or "none"),
      info.readyAt and ("%.2fs"):format(info.readyAt - info.boundAt) or "never", info.switches)
  end
  table.sort(infos)
  out[#out + 1] = "seatContextSetup " .. (#infos > 0 and table.concat(infos, " ") or "none")
  local handlers = {}
  for k, v in pairs(s.byHandler) do handlers[#handlers + 1] = k .. "=" .. v end
  table.sort(handlers)
  out[#out + 1] = "seatContextHandlers " .. (#handlers > 0 and table.concat(handlers, ",") or "none")
  return out
end

return Ctx
