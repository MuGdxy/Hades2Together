-- Enemy target choice among seats (D047 P5, B class; user rule from the
-- question sheet: "high chance to attack the one who last attacked it, low
-- chance to pick someone else"). Pure: no game calls.
--
-- At every retail decision point (GetTargetId) an enemy picks one seat from
-- the candidates (online, live, targetable seat heroes):
--   only one candidate                -> that seat ("only")
--   the seat that last damaged it is a candidate
--                                     -> that seat with probability p
--                                        ("attacker"), else one of the other
--                                        candidates, uniformly ("other")
--   nobody damaged it yet (or that seat is no candidate)
--                                     -> the closest candidate ("closest"),
--                                        retail's distance rule for one hero
-- p is config.aggroLastAttacker (default 0.8).
--
-- The draws use a private Park-Miller stream (D001/D025: H2T never draws
-- from the world's random sequence), so a fixed seed gives a fixed sequence
-- on any Lua (every product is exact in a double).
local Aggro = { DEFAULT_P = 0.8 }

local M = 2147483647
local A = 16807

function Aggro.rng(seed)
  local x = math.floor(tonumber(seed) or 1) % M
  if x <= 0 then x = x + M - 1 end
  return { x = x, draws = 0 }
end

-- A uniform number in [0, 1).
function Aggro.next(rng)
  rng.x = (A * rng.x) % M
  rng.draws = rng.draws + 1
  return (rng.x - 1) / (M - 1)
end

-- p from the config value: a number in [0, 1], else the default.
function Aggro.probability(value)
  if type(value) == "number" and value >= 0 and value <= 1 then return value end
  return Aggro.DEFAULT_P
end

-- seats: sorted candidate seat numbers; last: the seat that last damaged the
-- enemy (or nil); closest(): the closest candidate seat (or nil).
-- Returns the seat and why.
function Aggro.pick(rng, seats, last, p, closest)
  if #seats == 0 then return nil, "none" end
  if #seats == 1 then return seats[1], "only" end
  local isCandidate = false
  for _, seat in ipairs(seats) do if seat == last then isCandidate = true end end
  if isCandidate then
    if Aggro.next(rng) < Aggro.probability(p) then return last, "attacker" end
    local others = {}
    for _, seat in ipairs(seats) do if seat ~= last then others[#others + 1] = seat end end
    local index = math.floor(Aggro.next(rng) * #others) + 1
    if index > #others then index = #others end
    return others[index], "other"
  end
  local seat = closest and closest()
  for _, candidate in ipairs(seats) do
    if candidate == seat then return seat, "closest" end
  end
  return seats[1], "closest"
end

-- D137 §5.2 (XH-01): deterministic snapshot & restore of private Park-Miller aggro PRNG stream.
function Aggro.snapshot(rng)
  if type(rng) ~= "table" then return nil end
  return { x = rng.x, draws = rng.draws or 0 }
end

function Aggro.restore(snap)
  if type(snap) ~= "table" or type(snap.x) ~= "number" then return Aggro.rng(1) end
  local x = math.floor(snap.x) % M
  if x <= 0 then x = x + M - 1 end
  return { x = x, draws = math.floor(tonumber(snap.draws) or 0) }
end

return Aggro
