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
-- seat hero bound in this room and not the current CurrentRun.Hero,
-- CurrentRun.Hero is that seat's hero (a seat context scope,
-- hack/seat_context.lua). The function is synchronous (no thread, no wait).
--
-- Which seat when both sides are seat heroes (no retail path makes heroes hit
-- each other; self-hits are attacker == victim): the victim's. The rules that
-- read "the player" as victim are damage-taken rules (PlayerMultiplier,
-- incoming UseTraitValue) and protect the hero being hurt. Every seat is
-- treated the same; the one whose hero is current needs no scope.
local SeatContext = import("hack/seat_context.lua")
local Scope = {}

function Scope.new()
  return { enter = 0, restore = 0, error = 0, active = nil, last = nil }
end

local function heroTable(unit)
  return type(unit) == "table" and unit.HeroTraitValuesCache ~= nil
end

-- The seat hero to scope this call to, or nil. seatOf(unit) returns the seat
-- whose hero in the current room is unit.
function Scope.pick(attacker, victim, seatOf)
  if heroTable(victim) and seatOf(victim) then return victim end
  if heroTable(attacker) and seatOf(attacker) then return attacker end
end

-- Calls original(...) with CurrentRun.Hero = hero (a seat context scope).
-- Errors are re-raised after the previous hero is back.
function Scope.call(state, ctx, run, hero, original, ...)
  if state.active then
    -- A previous scope never returned (it would have yielded): never stack.
    state.error = state.error + 1
    state.last = "entered while another seat scope is active"
    return original(...)
  end
  state.enter = state.enter + 1
  state.active = true
  local results = table.pack(pcall(SeatContext.scoped, ctx, run, hero, original, ...))
  state.active = nil
  state.restore = state.restore + 1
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
