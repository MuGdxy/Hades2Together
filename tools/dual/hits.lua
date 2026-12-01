-- Test-only hit attribution for the dual authority (tools/dual, docs/bots.md).
-- prepare.ps1 copies this file into the authority's staged plugin as
-- dual_hits.lua; authority-probe.lua drives it. Never part of src/.
--
-- The ev2 `dmg` event has no attacker. The stock combat path does: Damage
-- (CombatLogic.lua:1138) calls DamageEnemy(victim, triggerArgs) (1420), which
-- lowers victim.Health (1516); triggerArgs.AttackerId / AttackerTable is the
-- attacking unit (OnHit, 3444). Damage then calls Kill when Health <= 0
-- (1453). Hits wraps the global DamageEnemy (not Damage, which world_view.lua
-- wraps) and records one line per call that lowered Health:
--   hit <time> <seat> <attackerId> <victimId> <victimName> <amount> <weapon> <killed> <base> <mult> <crit> <final>
-- base = triggerArgs.DamageAmount the engine passed in (projectile Damage),
-- mult = what stock CalculateDamageMultipliers returned for this hit (Damage,
-- CombatLogic.lua:1170; wrapped outermost, after H2T's seat scope), crit =
-- triggerArgs.IsCrit, final = triggerArgs.DamageAmount DamageEnemy applied.
-- Enemy -> seat hero (seat parity, docs/four-player-run.md):
--   hurt <time> <victimSeat> <victimId> <attackerId> <attackerName> <amount> <weapon> <base> <mult> <crit>
-- from DamageEnemy (guest seat victims take the non-hero branch of Damage)
-- and DamageHero (the primary hero); amount = triggerArgs.DamageAmount.
-- seat = the seat whose hero unit is the attacker (seat 1 = CurrentRun.Hero,
-- guests = Game:BoundGuestUnit), 0 for anything else (traps, allies, enemies).
-- Damage numbers (stock DisplayDamageText, CombatPresentation.lua:1302):
--   textq <time> <seat> <victimId> <amount> <queued 0|1> <why>
-- after every DamageEnemy that lowered Health: whether DamageEnemy put
-- DisplayDamageText on SessionMapState.PresentationQueue (CombatLogic.lua:
-- 1530-1537); why = queued | SkipDamageText | Silent | SkipDamageTextIfNoDamage.
--   text <time> <seat> <attackerId> <victimId> <amount> <result> <attackerGroups> <victimBlockGroups>
-- for every DisplayDamageText call (the queue calls it by global name, Main.lua
-- 524): result = shown, or the first stock early return that ends it, in the
-- stock order (ShowDamageNumbers, ShowUIAnimations, victim, SkipDamageText,
-- BlockSelfDamageNumbers, BlockDamageNumbersByGroups, ProjectileSkipDamageText,
-- EffectSkipDamageText).

local Hits = {}

function Hits.new()
  return { wrapper = nil, multWrapper = nil, heroWrapper = nil, calls = 0, hits = 0, hurts = 0, errors = 0 }
end

local function finite(v) return type(v) == "number" and v == v and math.abs(v) < math.huge end

-- The seat whose hero unit has this object id, or 0.
function Hits.seatOf(game, g, attackerId)
  if type(attackerId) ~= "number" or type(game) ~= "table" then return 0 end
  local host = game.hostSeat or 1
  -- The primary hero table, not the running task's seat (seat context, D047).
  local hero
  if type(game.PrimaryHero) == "function" then
    local ok, primary = pcall(game.PrimaryHero, game)
    if ok then hero = primary end
  end
  if hero == nil then hero = type(g.CurrentRun) == "table" and g.CurrentRun.Hero or nil end
  if type(hero) == "table" and hero.ObjectId == attackerId then return host end
  local seats = {}
  for seat in pairs(game.session and game.session.slots or {}) do seats[#seats + 1] = seat end
  table.sort(seats)
  for _, seat in ipairs(seats) do
    if seat ~= host and type(game.BoundGuestUnit) == "function" then
      local ok, unit = pcall(game.BoundGuestUnit, game, seat)
      if ok and type(unit) == "table" and unit.ObjectId == attackerId then return seat end
    end
  end
  return 0
end

local function word(v)
  local text = tostring(v == nil and "-" or v):gsub("%s", "_")
  return text:sub(1, 64)
end

local function num(v)
  if type(v) ~= "number" then return "-" end
  return (v == math.floor(v)) and ("%d"):format(v) or ("%.4f"):format(v)
end

local function probe(args)
  return ("%s\t%s\t%d"):format(num(args.H2TProbeBase), num(args.H2TProbeMult), args.IsCrit and 1 or 0)
end

-- Enemy (or anything not that seat) damaging a seat hero, or nil. branch =
-- "DamageHero" | "DamageEnemy" (which retail branch of Damage ran); passed to
-- state.onBranch(branch, victim, args) when a probe set it (seatctx).
function Hits.hurt(state, game, g, victim, args, now, branch)
  if type(victim) ~= "table" or type(args) ~= "table" then return nil end
  local seat = Hits.seatOf(game, g, victim.ObjectId)
  local amount = args.DamageAmount
  if seat == 0 or not finite(amount) or amount <= 0 then return nil end
  if branch and state.onBranch then pcall(state.onBranch, branch, victim, args) end
  local attacker = type(args.AttackerTable) == "table" and args.AttackerTable or nil
  local attackerId = args.AttackerId
  if type(attackerId) ~= "number" and attacker then attackerId = attacker.ObjectId end
  state.hurts = state.hurts + 1
  return ("hurt\t%.6f\t%d\t%s\t%s\t%s\t%s\t%s\t%s"):format(now or 0, seat, word(victim.ObjectId), word(attackerId),
    word(attacker and attacker.Name or args.AttackerName), num(amount), word(args.SourceWeapon or args.SourceProjectile), probe(args))
end

-- One record (or nil when Health did not drop).
function Hits.record(state, game, g, victim, args, before, now)
  if type(victim) ~= "table" or not finite(before) or not finite(victim.Health) then return nil end
  local amount = before - victim.Health
  if amount <= 0 then return nil end
  args = type(args) == "table" and args or {}
  local attackerId = args.AttackerId
  if type(attackerId) ~= "number" and type(args.AttackerTable) == "table" then attackerId = args.AttackerTable.ObjectId end
  local seat = Hits.seatOf(game, g, attackerId)
  local killed = before > 0 and victim.Health <= 0
  state.hits = state.hits + 1
  return ("hit\t%.6f\t%d\t%s\t%s\t%s\t%s\t%s\t%d\t%s\t%s"):format(now or 0, seat, word(attackerId), word(victim.ObjectId),
    word(victim.Name), (amount == math.floor(amount)) and tostring(amount) or ("%.2f"):format(amount),
    word(args.SourceWeapon or args.SourceProjectile), killed and 1 or 0, probe(args), num(args.DamageAmount))
end

local function containsAny(list, wanted)
  if type(list) ~= "table" or type(wanted) ~= "table" then return false end
  for _, a in pairs(list) do
    for _, b in pairs(wanted) do if a == b then return true end end
  end
  return false
end

local function groups(list)
  if type(list) ~= "table" then return "-" end
  local out = {}
  for _, v in pairs(list) do out[#out + 1] = tostring(v) end
  table.sort(out)
  return #out > 0 and table.concat(out, ",") or "empty"
end

-- The first stock DisplayDamageText early return for these arguments
-- (CombatPresentation.lua:1302-1338, same order), or "shown".
function Hits.textGate(g, victim, args)
  local cache = type(g.ConfigOptionCache) == "table" and g.ConfigOptionCache or {}
  if not cache.ShowDamageNumbers then return "ShowDamageNumbers" end
  if not cache.ShowUIAnimations then return "ShowUIAnimations" end
  if victim == nil then return "victim" end
  if victim.SkipDamageText then return "SkipDamageText" end
  if victim.BlockSelfDamageNumbers and args.AttackerId == victim.ObjectId then return "BlockSelfDamageNumbers" end
  local attacker = args.AttackerTable
  if victim.BlockDamageNumbersByGroups and attacker ~= nil and containsAny(attacker.Groups, victim.BlockDamageNumbersByGroups)
    and not args.ProjectileDeflected and not attacker.UseUniqueDamageColors then return "BlockDamageNumbersByGroups" end
  local projectiles = type(g.ProjectileData) == "table" and g.ProjectileData or {}
  local p = args.SourceProjectile ~= nil and projectiles[args.SourceProjectile]
  if type(p) == "table" and p.SkipDamageText then return "ProjectileSkipDamageText" end
  local effects = type(g.EffectData) == "table" and g.EffectData or {}
  local e = args.EffectName and effects[args.EffectName]
  if type(e) == "table" and e.SkipDamageText then return "EffectSkipDamageText" end
  return "shown"
end

local function attackerOf(args)
  local attackerId = args.AttackerId
  if type(attackerId) ~= "number" and type(args.AttackerTable) == "table" then attackerId = args.AttackerTable.ObjectId end
  return attackerId
end

-- textq: did DamageEnemy queue the stock damage text for this hit?
function Hits.queued(state, game, g, victim, args, before, now)
  if type(victim) ~= "table" or type(args) ~= "table" or not finite(before) or not finite(victim.Health) then return nil end
  local amount = before - victim.Health
  if amount <= 0 then return nil end
  local queue = type(g.SessionMapState) == "table" and g.SessionMapState.PresentationQueue
  local queued = false
  for _, item in pairs(type(queue) == "table" and queue or {}) do
    if type(item) == "table" and item.FunctionName == "DisplayDamageText" and item.Args == args then queued = true end
  end
  local why = "queued"
  if not queued then
    if victim.SkipDamageText then why = "SkipDamageText"
    elseif args.Silent then why = "Silent"
    else why = "SkipDamageTextIfNoDamage" end
  end
  state.queued = (state.queued or 0) + (queued and 1 or 0)
  local seat = Hits.seatOf(game, g, attackerOf(args))
  state.queueBy = state.queueBy or {}
  state.queueBy[seat .. ":" .. why] = (state.queueBy[seat .. ":" .. why] or 0) + 1
  return ("textq\t%.6f\t%d\t%s\t%s\t%d\t%s"):format(now or 0, seat, word(victim.ObjectId), num(amount), queued and 1 or 0, why)
end

-- text: one stock DisplayDamageText call and its outcome.
function Hits.text(state, game, g, victim, args, now)
  args = type(args) == "table" and args or {}
  local result = Hits.textGate(g, victim, args)
  local seat = Hits.seatOf(game, g, attackerOf(args))
  state.texts = (state.texts or 0) + 1
  state.textBy = state.textBy or {}
  state.textBy[seat .. ":" .. result] = (state.textBy[seat .. ":" .. result] or 0) + 1
  return ("text\t%.6f\t%d\t%s\t%s\t%s\t%s\t%s\t%s"):format(now or 0, seat, word(attackerOf(args)),
    word(type(victim) == "table" and victim.ObjectId or nil), num(args.DamageAmount), result,
    word(groups(type(args.AttackerTable) == "table" and args.AttackerTable.Groups or nil)),
    word(groups(type(victim) == "table" and victim.BlockDamageNumbersByGroups or nil)))
end

local function emit(state, sink, ok, line)
  if ok and line then pcall(sink, line) elseif not ok then state.errors = state.errors + 1 end
end

-- Wraps g.DamageEnemy, g.CalculateDamageMultipliers and g.DamageHero once
-- each (again only if something replaced a wrapper). getGame() returns the
-- H2T Game, clock() the time, sink(line) stores a line. Returns true when
-- DamageEnemy was (re)wrapped.
function Hits.install(state, g, getGame, clock, sink)
  -- The wrappers call the newest copy (a dual reload re-imports this file
  -- while the wrappers stay installed).
  state.module = Hits
  if type(g.CalculateDamageMultipliers) == "function" and g.CalculateDamageMultipliers ~= state.multWrapper then
    local original = g.CalculateDamageMultipliers
    state.multWrapper = function(attacker, victim, weaponData, args, ...)
      local base = type(args) == "table" and args.DamageAmount or nil
      local results = table.pack(original(attacker, victim, weaponData, args, ...))
      if type(args) == "table" then args.H2TProbeBase, args.H2TProbeMult = base, results[1] end
      return table.unpack(results, 1, results.n)
    end
    g.CalculateDamageMultipliers = state.multWrapper
  end
  if type(g.DamageHero) == "function" and g.DamageHero ~= state.heroWrapper then
    local original = g.DamageHero
    state.heroWrapper = function(victim, args, ...)
      emit(state, sink, pcall(function() return state.module.hurt(state, getGame(), g, victim, args, clock(), "DamageHero") end))
      return original(victim, args, ...)
    end
    g.DamageHero = state.heroWrapper
  end
  local current = g.DamageEnemy
  if type(current) ~= "function" or current == state.wrapper then return false end
  local original = current
  state.wrapper = function(victim, args, ...)
    local before = type(victim) == "table" and victim.Health or nil
    local results = table.pack(original(victim, args, ...))
    state.calls = state.calls + 1
    emit(state, sink, pcall(function() return state.module.record(state, getGame(), g, victim, args, before, clock()) end))
    emit(state, sink, pcall(function() return state.module.hurt(state, getGame(), g, victim, args, clock(), "DamageEnemy") end))
    emit(state, sink, pcall(function() return state.module.queued(state, getGame(), g, victim, args, before, clock()) end))
    return table.unpack(results, 1, results.n)
  end
  g.DamageEnemy = state.wrapper
  return true
end

-- dual reset: counters back to zero; the wrappers stay.
function Hits.clear(state)
  state.calls, state.hits, state.hurts, state.errors = 0, 0, 0, 0
  state.queued, state.texts, state.queueBy, state.textBy = 0, 0, {}, {}
end

-- Wraps the global DisplayDamageText (the presentation queue calls it by
-- name, Main.lua 524). Returns true when (re)wrapped.
function Hits.installText(state, g, getGame, clock, sink)
  state.module = Hits
  local current = g.DisplayDamageText
  if type(current) ~= "function" or current == state.textWrapper then return false end
  local original = current
  state.textWrapper = function(victim, args, ...)
    emit(state, sink, pcall(function() return state.module.text(state, getGame(), g, victim, args, clock()) end))
    return original(victim, args, ...)
  end
  g.DisplayDamageText = state.textWrapper
  return true
end

function Hits.line(state, game)
  local scope = ""
  if type(game) == "table" and type(game.SeatScopeLine) == "function" then
    local ok, line = pcall(game.SeatScopeLine, game)
    if ok and type(line) == "string" then scope = " " .. line end
  end
  local function list(t)
    local out = {}
    for k, n in pairs(t or {}) do out[#out + 1] = k .. "=" .. n end
    table.sort(out)
    return #out > 0 and table.concat(out, ",") or "none"
  end
  return ("hits installed=%s calls=%d hits=%d hurts=%d errors=%d textQueued=%d queueBy=%s text=%d textBy=%s%s"):format(
    tostring(state.wrapper ~= nil), state.calls, state.hits, state.hurts, state.errors, state.queued or 0, list(state.queueBy),
    state.texts or 0, list(state.textBy), scope)
end

return Hits
