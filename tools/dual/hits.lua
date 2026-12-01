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
--   hit <time> <seat> <attackerId> <victimId> <victimName> <amount> <weapon> <killed>
-- seat = the seat whose hero unit is the attacker (seat 1 = CurrentRun.Hero,
-- guests = Game:BoundGuestUnit), 0 for anything else (traps, allies, enemies).

local Hits = {}

function Hits.new()
  return { wrapper = nil, calls = 0, hits = 0, errors = 0 }
end

local function finite(v) return type(v) == "number" and v == v and math.abs(v) < math.huge end

-- The seat whose hero unit has this object id, or 0.
function Hits.seatOf(game, g, attackerId)
  if type(attackerId) ~= "number" or type(game) ~= "table" then return 0 end
  local host = game.hostSeat or 1
  local hero = type(g.CurrentRun) == "table" and g.CurrentRun.Hero or nil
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
  return ("hit\t%.6f\t%d\t%s\t%s\t%s\t%s\t%s\t%d"):format(now or 0, seat, word(attackerId), word(victim.ObjectId),
    word(victim.Name), (amount == math.floor(amount)) and tostring(amount) or ("%.2f"):format(amount),
    word(args.SourceWeapon or args.SourceProjectile), killed and 1 or 0)
end

-- Wraps g.DamageEnemy once (again only if something replaced the wrapper).
-- getGame() returns the H2T Game, clock() the time, sink(line) stores a line.
function Hits.install(state, g, getGame, clock, sink)
  local current = g.DamageEnemy
  if type(current) ~= "function" or current == state.wrapper then return false end
  local original = current
  state.wrapper = function(victim, args, ...)
    local before = type(victim) == "table" and victim.Health or nil
    local results = table.pack(original(victim, args, ...))
    state.calls = state.calls + 1
    local ok, line = pcall(function() return Hits.record(state, getGame(), g, victim, args, before, clock()) end)
    if ok and line then pcall(sink, line) elseif not ok then state.errors = state.errors + 1 end
    return table.unpack(results, 1, results.n)
  end
  g.DamageEnemy = state.wrapper
  return true
end

function Hits.line(state)
  return ("hits installed=%s calls=%d hits=%d errors=%d"):format(tostring(state.wrapper ~= nil), state.calls, state.hits, state.errors)
end

return Hits
