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
  -- The outermost scope remembers the rest hero, so Ctx.primaryHero answers
  -- inside it also while the mode is off (H2T's own seat scopes: a guest's
  -- boon draw and grant, its per-run setup).
  local outermost = (s.scopeDepth or 0) == 0
  if outermost then s.scopeRest, s.scopeRun = previous, run end
  s.scopeDepth = (s.scopeDepth or 0) + 1
  run.Hero = hero
  if main then s.mainScopes = s.mainScopes + 1 end
  local results = table.pack(pcall(f, ...))
  if main then s.mainScopes = s.mainScopes - 1 end
  s.scopeDepth = s.scopeDepth - 1
  if outermost then s.scopeRest, s.scopeRun = nil, nil end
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

-- Seat hero tables (D047 P2). Retail builds CurrentRun.Hero once per run
-- (StartNewRun, RunLogic.lua:439: CreateNewHero ... UpdateHeroTraitDictionary)
-- and keeps that table across every room; each room only binds a new unit to
-- it (SetupHeroObject). A guest seat does the same: one hero table per run and
-- roster slot, created here, kept in s.heroes, bound to the seat's unit of
-- each room. Its traits, health, mana and weapons therefore stay with it.
-- `key` is the roster slot table (it survives disconnects; ObjectId and the
-- connection generation do not identify the owner of a run's hero).
function Ctx.seatHero(s, g, run, key)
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
  if type(s) == "table" and (s.scopeDepth or 0) > 0 and s.scopeRun == run and s.scopeRest then return s.scopeRest end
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
  out[#out + 1] = "seatContextSeats host=" .. tostring(s.hostSeat or "-") .. " seats=" .. (#seats > 0 and table.concat(seats, ",") or "none")
    .. " notReady=" .. (#waiting > 0 and table.concat(waiting, ",") or "none")
    .. (s.detectWhy and (" detectWhy=" .. s.detectWhy:gsub("%s", "_")) or "")
    .. (s.last and (" last=" .. tostring(s.last):gsub("%s", "_")) or "")
  local infos, checks = {}, {}
  for seat, info in pairs(s.seatInfo or {}) do
    infos[#infos + 1] = ("seat%d=load:%s,setups:%d,setup:%s,readyAfter:%s,guestTasks:%d,roomSetups:%d"):format(seat,
      tostring(info.load), info.setups,
      info.setupDone and "ok" or (info.setupFailed and ("error:" .. tostring(info.setupError):gsub("[%s,]", "_")) or "none"),
      info.readyAt and ("%.2fs"):format(info.readyAt - info.boundAt) or "never", info.switches, info.total or 0)
    local result = s.primary and Ctx.integrity(s.primary, info.hero)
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
  return out
end

return Ctx
