-- The world clock (hub, serialcheck 2026-12-02; docs/research/hub-local.md
-- §1.3): retail's time passage. Part of the Game class; authority.
--
-- Retail advances time in ticks, never by the wall clock: GamePhaseTick on
-- entering a room not yet visited this night (RoomLogic.lua:4207,
-- DeathLoopLogic.lua:776) and the hub events whose line functions pass time
-- (TimePassesPresentation, LoungeRevelryPresentation, BecomingCloserPresentation,
-- HypnosDream01EndPresentation; HubPresentation.lua 1279, 1575, 1994, 3185).
-- A tick runs three retail functions:
--   GardenTimeTick   GameState.GardenPlots  (world, exclusive)  GardenLogic.lua:160
--   CookTimeTick     GameState.CookStatus   (world, exclusive)  GhostAdminLogic.lua:702
--   MailboxTimeTick  GameState.MailboxStatus (personal)         MailboxLogic.lua:384
-- Time passes once for the whole team, on the authority only: a guest's
-- local call is a claim (hub_claim.lua KINDS.time; the gate's route), never a
-- local write (two seats would advance it twice, and their writes would not
-- agree). The world tables tick once; the mailbox is each seat's own, so it
-- ticks once for every online seat, in that seat's context.

local Part = { methods = {} }
local Game = Part.methods

Part.NAMES = { GardenTimeTick = true, CookTimeTick = true, MailboxTimeTick = true }
-- Retail passes at most 20 ticks (TimeTicks / TimerTicks in its data); a
-- request beyond this bound is refused.
Part.MAX_TICKS = 64

function Game:WorldClockState()
  self.worldClock = self.worldClock or { ticks = {}, calls = 0 }
  return self.worldClock
end

-- Retail MailboxTimeTick for every online seat, each in its own context (one
-- call of it advances one seat's mailboxes: the live personal table).
function Game:WorldClockMailbox(nextFn, args, ...)
  if self.worldClockSeat ~= nil or type(self.OnlineSeats) ~= "function" or type(self.InSeatContext) ~= "function" then
    return nextFn(args, ...)
  end
  local seats = self:OnlineSeats()
  if #seats == 0 then return nextFn(args, ...) end
  local c = self:WorldClockState()
  for _, seat in ipairs(seats) do
    self.worldClockSeat = seat
    local ok, err = pcall(self.InSeatContext, self, seat, nextFn, args, ...)
    self.worldClockSeat = nil
    if not ok then c.error = "mailbox seat " .. seat .. ": " .. tostring(err) end
  end
  c.mailboxSeats = #seats
end

-- A time passage asked by a seat (its local retail called `name`): retail's
-- own function on the authority, once.
function Game:WorldClockTick(seat, name, ticks)
  if not Part.NAMES[name] then return nil, "not a clock function: " .. tostring(name) end
  if type(ticks) ~= "number" or ticks < 1 or ticks > Part.MAX_TICKS or ticks % 1 ~= 0 then return nil, "ticks " .. tostring(ticks) end
  local g = rom.game
  local fn = g[name]
  if type(fn) ~= "function" then return nil, "no retail " .. name end
  local c = self:WorldClockState()
  c.calls = c.calls + 1
  c.ticks[name] = (c.ticks[name] or 0) + ticks
  c.last = ("%d:%s:%d"):format(seat, name, ticks)
  fn({ Ticks = ticks })
  return true
end

function Game:WorldClockHooks()
  return { { "MailboxTimeTick", function(nextFn, ...) return self:WorldClockMailbox(nextFn, ...) end } }
end

function Game:WorldClockLines(lines)
  lines = lines or {}
  local c = self:WorldClockState()
  local names = {}
  for name in pairs(Part.NAMES) do names[#names + 1] = name end
  table.sort(names)
  local ticks = {}
  for _, name in ipairs(names) do ticks[#ticks + 1] = name .. "=" .. (c.ticks[name] or 0) end
  lines[#lines + 1] = ("worldClock calls=%d %s mailboxSeats=%s last=%s error=%s"):format(c.calls, table.concat(ticks, " "),
    tostring(c.mailboxSeats or "none"), tostring(c.last or "none"), tostring(c.error or "none"):gsub("%s", "_"))
  return lines
end

return Part
