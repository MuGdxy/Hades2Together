-- Every seat is a stock hero under the same damage rules (docs/four-player-run.md).
--
-- Retail CalculateDamageMultipliers (CombatLogic.lua:500) decides "the
-- player" by `unit == CurrentRun.Hero` and reads trait modifiers through
-- CurrentRun.Hero (HeroHasTrait, GetTotalHeroTraitValue). A guest seat hero
-- is a retail CreateNewHero table (Game:EnsureGuestActor) but not
-- CurrentRun.Hero, so without this scope every F enemy's BaseVulnerability
-- (IncomingDamageModifiers NonPlayerMultiplier 10, EnemyData.lua:184) hit it
-- x10 when it attacked, and enemy PlayerMultiplier / FriendMultiplier (754,
-- 745) treated it as an enemy when it was hit.
--
-- While the retail function runs for a hit whose attacker or victim is a
-- guest seat hero bound in this room, CurrentRun.Hero is that seat's hero.
-- The function is synchronous (no thread, no wait); the swap is restored on
-- every return and error path and checked on entry and exit.
--
-- Which seat when both sides are seat heroes (no retail path makes heroes hit
-- each other; self-hits are attacker == victim): the victim's. The rules that
-- read "the player" as victim are damage-taken rules (PlayerMultiplier,
-- incoming UseTraitValue) and protect the hero being hurt; outgoing trait
-- rules against another player have no retail meaning. So: the victim seat if
-- the victim is a bound guest hero; else the attacker seat if the attacker is
-- one and the victim is not the primary hero; else no swap.
local Scope = {}

function Scope.new()
  return { enter = 0, restore = 0, error = 0, active = nil, last = nil }
end

local function heroTable(unit, primary)
  return type(unit) == "table" and unit ~= primary and unit.HeroTraitValuesCache ~= nil
end

-- The guest seat hero to scope this call to, or nil. bound(unit) returns the
-- seat whose bound hero in the current room is unit.
function Scope.pick(primary, attacker, victim, bound)
  if heroTable(victim, primary) and bound(victim) then return victim end
  if victim ~= primary and heroTable(attacker, primary) and bound(attacker) then return attacker end
end

-- Calls original(...) with run.Hero = seat. Errors are re-raised after the
-- primary hero is back.
function Scope.call(state, run, seat, original, ...)
  local primary = run.Hero
  local co = coroutine.running()
  if state.active then
    -- A previous scope never returned (it would have yielded): never stack.
    state.error = state.error + 1
    state.last = "entered while another seat scope is active"
    return original(...)
  end
  state.enter = state.enter + 1
  state.active = { co = co, primary = primary, seat = seat }
  run.Hero = seat
  local results = table.pack(pcall(original, ...))
  local swapped = run.Hero
  run.Hero = primary
  state.active = nil
  state.restore = state.restore + 1
  if swapped ~= seat or coroutine.running() ~= co then
    state.error = state.error + 1
    state.last = "CurrentRun.Hero changed inside the seat scope"
  end
  if run.Hero ~= primary then
    state.error = state.error + 1
    state.last = "primary hero not restored"
    run.Hero = primary
  end
  if not results[1] then
    state.error = state.error + 1
    state.last = tostring(results[2])
    error(results[2], 0)
  end
  return table.unpack(results, 2, results.n)
end

function Scope.line(state)
  return ("seatScope enter=%d restore=%d error=%d%s"):format(state.enter, state.restore, state.error,
    state.last and (" last=" .. tostring(state.last):gsub("%s", "_"):sub(1, 80)) or "")
end

return Scope
