-- Test-only probe for the seatctx research (docs/research/seat-context.md).
-- prepare.ps1 / dual reload copy this file into the authority's staged plugin
-- as dual_seatctx.lua; authority-probe.lua drives it. Never part of src/.
--
-- "Seat context": while retail Lua runs for one seat's hero, CurrentRun.Hero
-- IS that hero. The switch happens at the boundaries where a unit enters Lua,
-- not inside the rules:
--   resume(co, table, func, ...)  Main.lua:157, the one place every Lua task
--                                 starts (thread 413, dispatch 246) or continues
--                                 after wait / waitUntil / notify (update 501,
--                                 notify 261). The context is a per-task value:
--                                 set on entry, remembered at the yield, the
--                                 caller's put back after.
--     start from dispatch         (the engine's trigger entry: OnHit,
--                                 OnWeaponFired, OnUsed, ...): the seat hero
--                                 triggerArgs names (Victim, AttackerTable,
--                                 OwnerTable, UserTable, TriggeredByTable, then
--                                 ids); none named: the caller's context.
--     start from thread()         the starting task's context.
--     continue                    the context in effect where it yielded.
--   Damage(victim, args)          CombatLogic.lua:1138, call scope for Lua that
--                                 damages a seat hero synchronously (traps,
--                                 retaliation, `dual hurt`).
-- Guards (things that must not follow the subject):
--   RequestSave                   always the primary hero (class C).
--   UpdateHealthUI, UpdateManaMeterUI, UpdateLifePips
--                                 always the window's own hero (class D).
-- Everything else in the retail scripts runs unchanged.
--
-- Control file <profile>\Hades2Together\dual-seatctx.txt (one command a line):
--   on | off                      switch the context mechanism
--   scope bypass | scope normal   bypass H2T's seat_scope (CalculateDamageMultipliers
--                                 wrapper) to prove the multiplier holds without it
--   prep <seat>                   give a guest hero the per-room fields retail
--                                 SetupHeroObject (RoomLogic.lua:1647) sets on
--                                 the primary hero (InvulnerableFlags, ...)
--   grant <seat> <Trait> [Rarity] retail AddTraitToHero run in that seat's context
--   aggro <seat>                  every live enemy AI task continues in that seat's
--                                 context (its GetTargetId reads that hero)
--   aggro off                     enemy AI tasks back to the primary context
--   watch <EffectName>            log ApplyEffect calls of that effect
--   catch on | off                log (not raise) retail errors raised under a
--                                 guest context (default off)
--   clear                         zero counters and logs
-- Readback: dual-seatctx-state.txt (Ctx.line), events in dual-seatctx.tsv:
--   branch <t> <seat> DamageHero|DamageEnemy <amount> <ctxSeat>
--   iframe <t> <seat> on|off
--   effect <t> <srcSeat> <effect> <destId> <ctxSeat>
--   grant <t> <seat> <trait> <ok> <count> <primaryCount>  (held copies after the grant)
--   view <t> <fn> <ctxSeat>       a D function entered under a guest context (guarded)
--   save <t> <ctxSeat>            RequestSave under a guest context (guarded)
--   error <t> <ctxSeat> <message> retail error under a guest context (catch on)
--
-- With the product module (src/hack/seat_context.lua, D047 P1) on the
-- authority, authority-probe.lua sets s.product to the Game's seat context
-- state: the probe then installs no switch of its own (h2t.ps1 seatctx
-- on|off switches the product), grant/prep run in the product's scope,
-- aggro marks the product's task contexts, and only the effect watch,
-- branch and iframe readback stay here.
local Ctx = {}

local WATCH_DEFAULT = "DamageEchoEffect"
local VIEW_FUNCTIONS = { "UpdateHealthUI", "UpdateManaMeterUI", "UpdateLifePips" }
-- SetupHeroObject's per-room hero fields (RoomLogic.lua:1687-1710).
local ROOM_FIELDS = { "InvulnerableFlags", "UntargetableFlags", "ImmuneToForceFlags", "PhasingFlags",
  "QueuedVoiceLines", "SpeechParams", "ReserveManaSources", "ReserveHealthSources", "ActiveEffects" }

function Ctx.new()
  return {
    on = false, bypass = false, module = Ctx, primary = nil, primaryRun = nil,
    guests = {}, guestIds = {}, seats = {}, ctxOf = setmetatable({}, { __mode = "k" }),
    watch = { [WATCH_DEFAULT] = true }, wrapped = {}, depth = 0, maxDepth = 0,
    n = {}, byHandler = {}, flags = {}, aggro = nil, events = 0, last = nil,
  }
end

local function bump(s, key, by) s.n[key] = (s.n[key] or 0) + (by or 1) end

local function seatOf(s, hero)
  if hero == nil then return 0 end
  if hero == s.primary then return s.hostSeat or 1 end
  return s.guests[hero] or 0
end

-- The seat hero a trigger's arguments name, or nil. The primary hero counts:
-- an engine trigger fired synchronously inside a guest scope (Lua -> engine
-- -> dispatch) must switch back to the primary for a primary-subject event.
function Ctx.subject(s, args)
  if type(args) ~= "table" then return nil end
  for _, key in ipairs({ "Victim", "AttackerTable", "OwnerTable", "UserTable", "TriggeredByTable" }) do
    local unit = args[key]
    if unit ~= nil and (s.guests[unit] or unit == s.primary) then return unit end
  end
  for _, key in ipairs({ "triggeredById", "AttackerId", "OwnerId" }) do
    local id = args[key]
    if id ~= nil then
      local unit = s.guestIds[id]
      if unit then return unit end
      if s.primary and id == s.primary.ObjectId then return s.primary end
    end
  end
end

local function handlerName(func)
  if type(func) ~= "function" or not debug or not debug.getinfo then return "?" end
  local info = debug.getinfo(func, "S")
  return ((info.short_src or "?"):match("([^/\\]+)$") or "?") .. ":" .. tostring(info.linedefined)
end

-- Runs f(...) with run.Hero = hero and puts the previous hero back on every
-- return or error path. A nested scope saves and restores its own previous
-- value, so scopes stack.
function Ctx.scoped(s, run, hero, f, ...)
  local previous = run.Hero
  run.Hero = hero
  s.depth = s.depth + 1
  if s.depth > s.maxDepth then s.maxDepth = s.depth end
  local results = table.pack(pcall(f, ...))
  s.depth = s.depth - 1
  if run.Hero ~= hero then
    -- Something assigned CurrentRun.Hero inside the scope (retail StartNewRun
    -- builds a new CurrentRun instead, so this should stay 0).
    bump(s, "foreignWrite")
    s.last = "CurrentRun.Hero assigned inside a seat scope"
  end
  run.Hero = previous
  if not results[1] then
    bump(s, "scopeError")
    s.last = tostring(results[2]):sub(1, 160)
    if s.catch and hero ~= s.primary then
      -- Live probe (`catch on`): a retail error raised while a guest hero is
      -- "the hero" is logged, not passed to the engine (Main.lua resume
      -- asserts; the task is already dead). Which retail code still fails as
      -- a guest is part of the evidence.
      bump(s, "caught")
      Ctx.event(s, ("error\t%.4f\t%d\t%s"):format(s.clock(), seatOf(s, hero),
        tostring(results[2]):gsub("%s+", " "):sub(1, 240)))
      return
    end
    error(results[2], 0)
  end
  return table.unpack(results, 2, results.n)
end

local function stockRun(g)
  local run = g.CurrentRun
  if type(run) == "table" and type(run.Hero) == "table" then return run end
end

-- Wraps g[name] once per probe state and never again: other probes re-wrap
-- whatever is not on top (hits.lua does it every step), so "rewrap when not on
-- top" would stack a layer per step.
local function wrap(s, g, name, make)
  local current = g[name]
  if type(current) ~= "function" or s.wrapped[name] then return false end
  local wrapper = make(current)
  s.wrapped[name] = wrapper
  g[name] = wrapper
  bump(s, "wrap:" .. name)
  return true
end

-- Installs the wrappers once. They call s.module (the newest copy after a dual
-- reload) and pass through while s.on is false. DamageHero / DamageEnemy are
-- not wrapped here (hits.lua owns them); hits.lua calls Ctx.onBranch through
-- its onBranch hook instead.
-- In product mode: the product's scope (its state, its counters).
local function seatScoped(s, run, hero, f, ...)
  if s.product then return s.product.module.scoped(s.product, run, hero, f, ...) end
  return Ctx.scoped(s, run, hero, f, ...)
end

local function contexts(s) return s.product and s.product.ctxOf or s.ctxOf end

function Ctx.install(s, g, clock, sink)
  s.module, s.clock, s.sink = Ctx, clock or os.clock, sink or function() end
  if s.product then
    wrap(s, g, "ApplyEffect", function(original)
      return function(args, ...)
        if type(args) == "table" and s.watch[args.EffectName] then
          pcall(s.module.onEffect, s, g, args)
        end
        return original(args, ...)
      end
    end)
    return
  end
  -- The function Main.lua defined as dispatch (what the engine calls): a task
  -- start whose caller is it is an engine trigger.
  if s.engineDispatch == nil and type(g.dispatch) == "function" then s.engineDispatch = g.dispatch end
  wrap(s, g, "dispatch", function(original)
    return function(func, args, ...)
      if not s.on then return original(func, args, ...) end
      return s.module.onDispatch(s, g, original, func, args, ...)
    end
  end)
  wrap(s, g, "resume", function(original)
    return function(co, threads, func, ...)
      if not s.on then return original(co, threads, func, ...) end
      local fromDispatch = func ~= nil and debug.getinfo(2, "f").func == s.engineDispatch
      return s.module.onResume(s, g, original, fromDispatch, co, threads, func, ...)
    end
  end)
  wrap(s, g, "Damage", function(original)
    return function(victim, args, ...)
      if not s.on then return original(victim, args, ...) end
      return s.module.onDamage(s, g, original, victim, args, ...)
    end
  end)
  wrap(s, g, "RequestSave", function(original)
    return function(...)
      local run = stockRun(g)
      if s.on and run and run == s.primaryRun and run.Hero ~= s.primary then
        bump(s, "saveGuard")
        s.module.event(s, ("save\t%.4f\t%d"):format(s.clock(), seatOf(s, run.Hero)))
        return s.module.scoped(s, run, s.primary, original, ...)
      end
      return original(...)
    end
  end)
  for _, name in ipairs(VIEW_FUNCTIONS) do
    wrap(s, g, name, function(original)
      return function(...)
        local run = stockRun(g)
        if s.on and run and run == s.primaryRun and run.Hero ~= s.primary then
          bump(s, "viewGuard")
          s.module.event(s, ("view\t%.4f\t%s\t%d"):format(s.clock(), name, seatOf(s, run.Hero)))
          return s.module.scoped(s, run, s.primary, original, ...)
        end
        return original(...)
      end
    end)
  end
  wrap(s, g, "ApplyEffect", function(original)
    return function(args, ...)
      if type(args) == "table" and s.watch[args.EffectName] then
        pcall(s.module.onEffect, s, g, args)
      end
      return original(args, ...)
    end
  end)
end

function Ctx.event(s, line)
  s.events = s.events + 1
  pcall(s.sink, line)
end

-- The global dispatch is only counted: live (2026-12-01 run 1) the engine
-- never called it by name (it keeps the function Main.lua defined), so the
-- subject switch happens where dispatch starts its task: in resume, below.
function Ctx.onDispatch(s, g, original, func, args, ...)
  bump(s, "dispatchByName")
  return original(func, args, ...)
end

-- Every task start and every continuation. The context is a per-task
-- variable: set CurrentRun.Hero to the task's hero, run it until it yields
-- or ends, remember the hero in effect at that point (a yield inside an
-- inner call scope keeps that scope's hero), put the caller's hero back.
--   start from dispatch (engine trigger): the seat hero its triggerArgs name,
--                                         else the caller's context
--   start from thread():                  the starting task's context
--   continue (wait/waitUntil/notify):     the context remembered at the yield
function Ctx.onResume(s, g, original, fromDispatch, co, threads, func, ...)
  local run = stockRun(g)
  if not run then return original(co, threads, func, ...) end
  local previous = run.Hero
  local want = previous
  if func ~= nil then
    bump(s, "taskStart")
    if fromDispatch then
      bump(s, "dispatch")
      if s.depth > 0 then bump(s, "dispatchNested") end
      local subject = Ctx.subject(s, (...))
      if subject and not (subject == s.primary and run ~= s.primaryRun) then want = subject end
      if want ~= previous then
        bump(s, "dispatchSwitch")
        local name = handlerName(func)
        s.byHandler[name] = (s.byHandler[name] or 0) + 1
      end
    end
    if s.guests[want] then bump(s, "taskStartGuest") end
  else
    bump(s, "resume")
    local saved = s.ctxOf[co]
    if saved ~= nil and saved ~= s.primary and not s.guests[saved] then
      bump(s, "staleContext") -- the seat's hero left (room change): primary
      saved = nil
    end
    if saved ~= nil then want = saved elseif run == s.primaryRun and s.primary then want = s.primary end
    if want ~= previous then bump(s, s.guests[want] and "resumeToGuest" or "resumeToPrimary") end
  end
  run.Hero = want
  local results = table.pack(pcall(original, co, threads, func, ...))
  local at = run.Hero
  if at ~= want then bump(s, "scopeAcrossYield") end -- a scope open at the yield, or closed after it
  s.ctxOf[co] = s.guests[at] and at or nil
  run.Hero = previous
  if not results[1] then
    bump(s, "scopeError")
    s.last = tostring(results[2]):sub(1, 160)
    if s.catch and (s.guests[want] or s.guests[at]) then
      bump(s, "caught")
      Ctx.event(s, ("error\t%.4f\t%d\t%s"):format(s.clock(), seatOf(s, s.guests[at] and at or want),
        tostring(results[2]):gsub("%s+", " "):sub(1, 240)))
      return
    end
    error(results[2], 0)
  end
  return table.unpack(results, 2, results.n)
end

function Ctx.onDamage(s, g, original, victim, args, ...)
  local run = stockRun(g)
  if not run then return original(victim, args, ...) end
  local subject
  if s.guests[victim] then subject = victim
  elseif victim ~= s.primary and type(args) == "table" and s.guests[args.AttackerTable] then subject = args.AttackerTable
  elseif victim == s.primary and run == s.primaryRun then subject = s.primary end
  if not subject or run.Hero == subject then return original(victim, args, ...) end
  bump(s, "damageScope")
  return Ctx.scoped(s, run, subject, original, victim, args, ...)
end

-- Which branch of retail Damage (CombatLogic.lua:1295 `victim == CurrentRun.Hero`)
-- a seat hero's hit took; recorded on and off (the off run is the baseline).
function Ctx.onBranch(s, g, branch, victim, args)
  local seat = seatOf(s, victim)
  if seat == 0 then return end
  local run = stockRun(g)
  bump(s, branch .. ":" .. seat)
  Ctx.event(s, ("branch\t%.4f\t%d\t%s\t%s\t%d"):format(s.clock(), seat, branch,
    tostring(type(args) == "table" and args.DamageAmount or "-"), seatOf(s, run and run.Hero)))
end

function Ctx.onEffect(s, g, args)
  local run = stockRun(g)
  local source = s.guestIds[args.Id] and s.guests[s.guestIds[args.Id]]
    or (s.primary and args.Id == s.primary.ObjectId and (s.hostSeat or 1)) or 0
  bump(s, "effect:" .. tostring(args.EffectName) .. ":" .. source)
  Ctx.event(s, ("effect\t%.4f\t%d\t%s\t%s\t%d"):format(s.clock(), source, tostring(args.EffectName),
    tostring(args.DestinationId), seatOf(s, run and run.Hero)))
end

-- Every authority step, outside any Lua task: the primary hero and the bound
-- guest heroes (bound = { [seat] = heroTable }). A guest hero still in
-- CurrentRun.Hero here is a leaked scope: counted and repaired.
function Ctx.refresh(s, g, hostSeat, bound)
  local run = stockRun(g)
  s.hostSeat = hostSeat
  local guests, ids, seats = {}, {}, {}
  for seat, hero in pairs(bound or {}) do
    if type(hero) == "table" and seat ~= hostSeat then
      guests[hero] = seat
      seats[seat] = hero
      if hero.ObjectId ~= nil then ids[hero.ObjectId] = hero end
    end
  end
  s.guests, s.guestIds, s.seats = guests, ids, seats
  if not run then s.primary, s.primaryRun = nil, nil; return end
  if guests[run.Hero] and not s.product then
    bump(s, "leak")
    s.last = "guest hero left in CurrentRun.Hero outside any scope"
    if s.primaryRun == run and s.primary then run.Hero = s.primary end
  end
  if s.product and s.product.primary and s.product.primaryRun == run then
    s.primary, s.primaryRun = s.product.primary, run
  elseif run ~= s.primaryRun or run.Hero ~= s.primary then
    s.primary, s.primaryRun = run.Hero, run
  end
  -- Invulnerability-frame transitions (SetPlayerInvulnerable("Frame")).
  local heroes = { [hostSeat] = s.primary }
  for seat, hero in pairs(seats) do heroes[seat] = hero end
  for seat, hero in pairs(heroes) do
    local on = type(hero.InvulnerableFlags) == "table" and hero.InvulnerableFlags.Frame == true
    if (s.flags[seat] or false) ~= on then
      s.flags[seat] = on
      bump(s, "iframe:" .. seat .. ":" .. (on and "on" or "off"))
      Ctx.event(s, ("iframe\t%.4f\t%d\t%s"):format(s.clock(), seat, on and "on" or "off"))
    end
  end
  if s.aggro then Ctx.applyAggro(s, g) end
end

-- Enemy AI tasks continue in s.aggro's context. AI threads park in _threads
-- (wait) with tag = the enemy's AIThreadName, or in _eventListeners (waitUntil).
function Ctx.applyAggro(s, g)
  local hero = s.seats[s.aggro]
  if not hero then return end
  local names = {}
  for _, enemy in pairs(g.ActiveEnemies or {}) do
    if type(enemy) == "table" and type(enemy.AIThreadName) == "string" then names[enemy.AIThreadName] = true end
  end
  local n = 0
  for _, info in ipairs(g._threads or {}) do
    if type(info) == "table" and names[info.tag] and contexts(s)[info.thread] ~= hero then
      contexts(s)[info.thread] = hero; n = n + 1
    end
  end
  for _, listeners in pairs(g._eventListeners or {}) do
    for _, info in pairs(type(listeners) == "table" and listeners or {}) do
      if type(info) == "table" and names[info.Tag] and info.Thread and contexts(s)[info.Thread] ~= hero then
        contexts(s)[info.Thread] = hero; n = n + 1
      end
    end
  end
  if n > 0 then bump(s, "aggroTasks", n) end
end

local function clearAggro(s, g)
  local ctxOf = contexts(s)
  for co, hero in pairs(ctxOf) do
    if s.guests[hero] then ctxOf[co] = nil end
  end
  s.aggro = nil
end

-- One control line. game = the H2T Game (for SeatDamageMultipliers bypass).
function Ctx.command(s, g, game, line)
  local word, rest = line:match("^(%S+)%s*(.*)$")
  if (word == "on" or word == "off") and s.product then
    return "seatctx: the product module is installed; use h2t.ps1 seatctx " .. word
  elseif word == "on" or word == "off" then
    s.on = word == "on"
    if not s.on then clearAggro(s, g) end
    return "seatctx " .. word
  elseif word == "scope" then
    s.bypass = rest == "bypass"
    if type(game) == "table" then
      if s.bypass then
        -- Instance field shadows Game:SeatDamageMultipliers (game.lua), which
        -- the installed CalculateDamageMultipliers wrapper calls by name.
        game.SeatDamageMultipliers = function(_, original, ...)
          bump(s, "scopeBypassed")
          return original(...)
        end
      else
        game.SeatDamageMultipliers = nil
      end
    end
    return "scope " .. (s.bypass and "bypass" or "normal")
  elseif word == "prep" then
    local hero = s.seats[tonumber(rest)]
    if not hero then return "prep: no guest hero for seat " .. rest end
    local added = {}
    for _, key in ipairs(ROOM_FIELDS) do
      if hero[key] == nil then hero[key] = {}; added[#added + 1] = key end
    end
    -- Retail UpdateHeroTraitDictionary (TraitLogic.lua) rebuilds the caches of
    -- CurrentRun.Hero only (HeroTraitValuesCache, FirstTraitWithPropertyCache,
    -- TraitDictionary); retail DamageHero reads them directly. Run it as this
    -- seat's hero, as SetupHeroObject does for the primary.
    local run = stockRun(g)
    local ok, err = true, nil
    if run and type(g.UpdateHeroTraitDictionary) == "function" then
      ok, err = pcall(seatScoped, s, run, hero, g.UpdateHeroTraitDictionary)
    end
    local caches = 0
    for _ in pairs(type(hero.HeroTraitValuesCache) == "table" and hero.HeroTraitValuesCache or {}) do caches = caches + 1 end
    return "prep seat=" .. rest .. " added=" .. (#added > 0 and table.concat(added, ",") or "none")
      .. " traitCaches=" .. caches .. " update=" .. tostring(ok) .. (ok and "" or (" err=" .. tostring(err):gsub("%s", "_"):sub(1, 100)))
  elseif word == "grant" then
    local seat, trait, rarity = rest:match("^(%d+)%s+(%w+)%s*(%w*)$")
    seat = tonumber(seat)
    local run = stockRun(g)
    local hero = seat and (seat == s.hostSeat and s.primary or s.seats[seat])
    if not hero or not run or type(g.AddTraitToHero) ~= "function" then return "grant: no hero/run for " .. rest end
    local ok, err = pcall(seatScoped, s, run, hero, g.AddTraitToHero,
      { TraitName = trait, Rarity = rarity ~= "" and rarity or "Common", SkipUIUpdate = true })
    -- Count in the hero's own Traits list (retail AddTraitData appends there;
    -- TraitDictionary is rebuilt later by UpdateHeroTraitDictionary).
    local count = 0
    for _, held in ipairs(type(hero.Traits) == "table" and hero.Traits or {}) do
      if type(held) == "table" and held.Name == trait then count = count + 1 end
    end
    local primaryCount = 0
    for _, held in ipairs(s.primary and type(s.primary.Traits) == "table" and s.primary.Traits or {}) do
      if type(held) == "table" and held.Name == trait then primaryCount = primaryCount + 1 end
    end
    Ctx.event(s, ("grant\t%.4f\t%d\t%s\t%s\t%d\t%d"):format(s.clock(), seat, trait, tostring(ok), count, primaryCount))
    return ("grant seat=%d trait=%s ok=%s count=%d primaryCount=%d%s"):format(seat, trait, tostring(ok), count, primaryCount,
      ok and "" or (" err=" .. tostring(err):gsub("%s", "_"):sub(1, 120)))
  elseif word == "aggro" then
    if rest == "off" then clearAggro(s, g); return "aggro off" end
    if not s.seats[tonumber(rest)] then return "aggro: no guest hero for seat " .. rest end
    s.aggro = tonumber(rest)
    Ctx.applyAggro(s, g)
    return "aggro seat=" .. rest
  elseif word == "catch" then
    s.catch = rest == "on"
    return "catch " .. (s.catch and "on" or "off")
  elseif word == "watch" then
    s.watch[rest] = true
    return "watch " .. rest
  elseif word == "clear" then
    s.n, s.byHandler, s.maxDepth, s.last = {}, {}, s.depth, nil
    return "clear"
  end
  return "unknown: " .. line
end

function Ctx.line(s)
  local keys = {}
  for k in pairs(s.n) do keys[#keys + 1] = k end
  table.sort(keys)
  local parts = {}
  for _, k in ipairs(keys) do parts[#parts + 1] = k .. "=" .. s.n[k] end
  local handlers = {}
  for k, v in pairs(s.byHandler) do handlers[#handlers + 1] = k .. "=" .. v end
  table.sort(handlers)
  local guests = {}
  for seat, hero in pairs(s.seats) do guests[#guests + 1] = seat .. ":" .. tostring(hero.ObjectId) end
  table.sort(guests)
  return ("seatctx product=%s on=%s catch=%s bypass=%s aggro=%s guests=%s openScopes=%d maxDepth=%d events=%d %s handlers=%s%s"):format(
    tostring(s.product ~= nil), tostring(s.on), tostring(s.catch == true), tostring(s.bypass), tostring(s.aggro or "-"), #guests > 0 and table.concat(guests, ",") or "none",
    s.depth, s.maxDepth, s.events, table.concat(parts, " "), #handlers > 0 and table.concat(handlers, ",") or "none",
    s.last and (" last=" .. tostring(s.last):gsub("%s", "_")) or "")
end

return Ctx
