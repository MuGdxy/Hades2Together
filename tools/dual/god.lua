-- Test-only seat invulnerability for the dual authority (tools/dual, D036).
-- prepare.ps1 copies this file into the authority's staged plugin as
-- dual_god.lua; authority-probe.lua drives it. Never part of src/.
--
-- God on: the stock SetUnitInvulnerable(unit, "H2TDualGod") on the seat's
-- unit, and every update raises Health back to the value it had when god
-- was switched on (or when the seat's unit changed). God off: the stock
-- SetUnitVulnerable with the same flag; other invulnerability flags stay.
-- God lock (seat parity, docs/four-player-run.md): no invulnerability, so the
-- stock Damage path computes and applies every hit; the stock unit field
-- CannotDieFromDamage (CombatLogic.lua Damage) keeps a hit from killing, and
-- every update raises Health back as with god on.

local God = { FLAG = "H2TDualGod" }

function God.new()
  return { seats = {}, saved = nil }
end

local function seatUnit(g, game, seat)
  if seat == (game.hostSeat or 1) then
    return type(g.CurrentRun) == "table" and g.CurrentRun.Hero or nil
  end
  if type(game.BoundGuestUnit) == "function" then
    local ok, unit = pcall(game.BoundGuestUnit, game, seat)
    if ok then return unit end
  end
end

local function seatsOf(game, target)
  if target ~= "all" then return { target } end
  local list = {}
  for seat in pairs(game.session and game.session.slots or {}) do list[#list + 1] = seat end
  table.sort(list)
  return list
end

local function release(g, entry)
  if not entry.unit then return end
  if entry.lock then
    entry.unit.CannotDieFromDamage = entry.cannotDie
  elseif type(g.SetUnitVulnerable) == "function" then
    pcall(g.SetUnitVulnerable, entry.unit, God.FLAG)
  end
end

local function protect(g, entry, unit)
  if entry.unit == unit then return end
  release(g, entry)
  entry.unit, entry.hp = unit, unit and unit.Health or nil
  if unit and entry.lock then
    entry.cannotDie = unit.CannotDieFromDamage
    unit.CannotDieFromDamage = true
  elseif unit and type(g.SetUnitInvulnerable) == "function" then
    g.SetUnitInvulnerable(unit, God.FLAG, { Silent = true })
  end
end

-- target: seat number or "all"; lock = HP lock without invulnerability.
-- Returns the seats changed.
function God.set(state, g, game, target, on, lock)
  local changed = {}
  for _, seat in ipairs(seatsOf(game, target)) do
    local entry = state.seats[seat]
    if on and entry and (entry.lock or false) ~= (lock or false) then
      release(g, entry)
      state.seats[seat], entry = nil, nil
    end
    if on and not entry then
      entry = { lock = lock or nil }
      state.seats[seat] = entry
      protect(g, entry, seatUnit(g, game, seat))
      changed[#changed + 1] = seat
    elseif not on and entry then
      release(g, entry)
      state.seats[seat] = nil
      changed[#changed + 1] = seat
    end
  end
  return changed
end

-- Every authority step: follow a replaced unit (new room) and lock HP.
function God.update(state, g, game)
  for seat, entry in pairs(state.seats) do
    local unit = seatUnit(g, game, seat)
    protect(g, entry, unit)
    if unit and type(unit.Health) == "number" and entry.hp and unit.Health < entry.hp then
      unit.Health = entry.hp
    end
  end
end

-- Remember who has god on, then switch every joined seat on (dual enter).
function God.push(state, g, game)
  if state.saved then return end
  state.saved = {}
  for seat in pairs(state.seats) do state.saved[seat] = true end
  God.set(state, g, game, "all", true)
end

-- Restore the state from before God.push.
function God.pop(state, g, game)
  local saved = state.saved
  if not saved then return end
  state.saved = nil
  local seats = {}
  for seat in pairs(state.seats) do seats[#seats + 1] = seat end
  for _, seat in ipairs(seats) do
    if not saved[seat] then God.set(state, g, game, seat, false) end
  end
end

function God.line(state, g, game)
  local parts = {}
  for _, seat in ipairs(seatsOf(game, "all")) do
    local unit = seatUnit(g, game, seat)
    local hp = unit and unit.Health
    parts[#parts + 1] = ("seat%d=%s:%s"):format(seat, state.seats[seat] and (state.seats[seat].lock and "lock" or "on") or "off", hp and tostring(math.floor(hp + 0.5)) or "-")
  end
  return table.concat(parts, " ")
end

return God
