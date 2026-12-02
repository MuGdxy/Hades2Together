-- Seat context (D047, hack/seat_context.lua) on the Game, and the older
-- per-symptom seat damage patches it yields to (hack/seat_scope.lua,
-- hack/guest_splash.lua). Part of the Game class (hack/game.lua).

local GuestInput = import("hack/guest_input.lua")
local GuestSplash = import("hack/guest_splash.lua")
local SeatScope = import("hack/seat_scope.lua")
local SeatContext = import("hack/seat_context.lua")
local PrimaryDown = import("hack/primary_down.lua")
local Session = import("protocol/session.lua")

local Part = { methods = {} }
local Game = Part.methods

Game.ApplyGuestSplash = GuestSplash.apply

function Game:SeatDamageMultipliers(original, attacker, victim, ...)
  local g = rom.game
  local run = g.CurrentRun
  -- The primary hero table, also inside a task running for another seat.
  local primary = type(run) == "table" and run.Hero and self:PrimaryHero()
  if not primary then return original(attacker, victim, ...) end
  self.seatScope = self.seatScope or SeatScope.new()
  local seat = SeatScope.pick(primary, attacker, victim, function(unit) return self:GuestSeatOf(unit) end)
  if not seat then return original(attacker, victim, ...) end
  -- The seat context (hack/seat_context.lua) owns this seat while it is on.
  if self:SeatContextYield("SeatScope", seat) then return original(attacker, victim, ...) end
  return SeatScope.call(self.seatScope, run, seat, original, attacker, victim, ...)
end

function Game:SeatScopeLine()
  return SeatScope.line(self.seatScope or SeatScope.new())
end

function Game:InstallSeatScope()
  local g = rom.game
  if self.seatScopeOriginal or type(g.CalculateDamageMultipliers) ~= "function" then return end
  local original = g.CalculateDamageMultipliers
  self.seatScopeOriginal = original
  -- Reload replaces this instance's methods while the wrapper stays installed.
  g.CalculateDamageMultipliers = function(...) return self:SeatDamageMultipliers(original, ...) end
end

-- Seat context (D047 P1, hack/seat_context.lua). Authority only; the state
-- lives on this instance and survives a reload (the wrappers call the newest
-- module). config.seatContext = "off" | "on" is the start mode; the control
-- queue switches it (seatctx on|off|status).
function Game:SeatContext()
  if not self.seatContext then
    self.seatContext = SeatContext.new(config and config.seatContext or "off",
      config and config.seatContextRepresentative or "lowest-live")
  end
  self.seatContext.module = SeatContext
  return self.seatContext
end

-- True when the seat context is on and switches for `unit` (the seat hero the
-- patch would serve): the per-symptom patch named `which` (SeatScope,
-- GuestSplash) passes straight through and is counted. A seat the context
-- does not handle (its hero is not retail-ready) keeps the old patch.
function Game:SeatContextYield(which, unit)
  local s = self.seatContext
  if not SeatContext.handles(s, unit) or unit == self:PrimaryHero() then return false end
  s.n["yield" .. which] = (s.n["yield" .. which] or 0) + 1
  return true
end

-- Once per step, outside every task: the seat heroes of this room.
function Game:RefreshSeatContext()
  local s = self.seatContext
  if not s or not s.installed then return end
  SeatContext.repair(s, rom.game)
  local bound = {}
  for seat in pairs(GuestInput.states(self)) do
    local unit = self:BoundGuestUnit(seat)
    if type(unit) == "table" then bound[seat] = unit end
  end
  SeatContext.refresh(s, rom.game, self.hostSeat, bound)
end

-- The primary hero table whatever the running task's seat (tools, status).
function Game:PrimaryHero()
  return SeatContext.primaryHero(self.seatContext, rom.game)
end

function Game:SeatContextLines()
  return SeatContext.lines(self:SeatContext())
end

-- Console: seatctx on|off|status | seatctx representative lowest-live|<seat>
-- | seatctx clear [req=<token>].
function Game:SeatContextCommand(words)
  local req = words[#words] and words[#words]:match("^req=([%w_%-]+)$")
  local n = req and #words - 1 or #words
  local tail = req and (" req=" .. req) or ""
  local s = self:SeatContext()
  local function reply(head)
    local out = { head .. tail }
    for _, line in ipairs(SeatContext.lines(s)) do out[#out + 1] = "  " .. line end
    return table.concat(out, "\n")
  end
  local verb = words[2]
  if not self.session or not Session.isAuthority(self.session) then return "ERR seatctx requires the authority" .. tail end
  if (verb == "on" or verb == "off") and n == 2 then
    local ok, why = SeatContext.setMode(s, rom.game, verb)
    if not ok then return reply("ERR seatctx " .. verb .. " " .. tostring(why)) end
    self:RefreshSeatContext()
    return reply("OK seatctx " .. verb)
  elseif verb == "status" and n == 2 then
    return reply("OK seatctx status")
  elseif verb == "clear" and n == 2 then
    SeatContext.clear(s)
    return reply("OK seatctx clear")
  elseif verb == "integrity" and (n == 2 or n == 3) then
    -- Key sets of the primary hero table and each bound guest seat hero (P2).
    local g = rom.game
    local run, map = g.CurrentRun, g.SessionMapState
    local out = { "OK seatctx integrity" .. tail,
      ("  run room=%s handlingDeath=%s hub=%s primaryDown=%s"):format(
        tostring(type(run) == "table" and run.CurrentRoom and run.CurrentRoom.Name or "none"),
        tostring(type(map) == "table" and map.HandlingDeath == true), tostring(g.CurrentHubRoom and g.CurrentHubRoom.Name or "none"),
        tostring(PrimaryDown.active(self, g) ~= nil)),
      "  primary " .. SeatContext.heroSummary(self:PrimaryHero()) }
    local seats = {}
    for seat in pairs(GuestInput.states(self)) do
      if n == 2 or tostring(seat) == words[3] then seats[#seats + 1] = seat end
    end
    table.sort(seats)
    for _, seat in ipairs(seats) do
      local unit = self:BoundGuestUnit(seat)
      out[#out + 1] = "  seat" .. seat .. " " .. (unit and SeatContext.heroSummary(unit) or "unbound")
      for _, row in ipairs(unit and SeatContext.integrityRows(self:PrimaryHero(), unit) or {}) do
        out[#out + 1] = "    " .. row
      end
    end
    return table.concat(out, "\n")
  elseif verb == "representative" and n == 3 then
    local ok, why = SeatContext.setRepresentative(s, words[3])
    if not ok then return reply("ERR seatctx representative " .. tostring(why)) end
    self:RefreshSeatContext()
    return reply("OK seatctx representative " .. words[3])
  end
  return "ERR usage: seatctx on | off | status | clear | integrity [seat] | representative lowest-live|<seat>" .. tail
end


return Part
