-- World write requests from the local Crossroads (D069-2; hub H5,
-- docs/research/hub-local.md §1.3 (a)). Part of the Game class; authority.
--
-- A seat's local use of an interaction whose world write is exclusive (a
-- garden plot) is refused on its guest and sent here as a claim. Claims are
-- served one at a time in arrival order (that order is the serial order,
-- D071). Each is judged by retail's own condition on the authority's world;
-- an eligible one runs retail's function in the claiming seat's context (the
-- data part is retail's: no traced write is replayed, lead 2026-12-02); its
-- presentation is the clients' (D078: authlean removes the authority's).
-- Then the claimant gets the world and its own partition (its wallet got the
-- harvest), the other local seats the world, and the claimant the result
-- with the version that carries it. A denied claim is answered with why and
-- the current world, on which the guest's retail judges again by itself
-- (the plot is no longer ready: retail does nothing).

local Messages = import("protocol/messages.lua")

local Part = { methods = {} }
local Game = Part.methods

local KINDS = {}

-- GardenLogic.lua:15-27: UseGardenPlot harvests a plot that has a seed and is
-- ready (its other branches: plant, or nothing).
KINDS.harvest = {
  judge = function(g, target)
    local plots = g.GameState and g.GameState.GardenPlots
    local plot = type(plots) == "table" and plots[target] or nil
    if type(plot) ~= "table" then return nil, "no plot " .. tostring(target) end
    if plot.SeedName == nil then return nil, "not planted" end
    if not plot.ReadyForHarvest then return nil, "not ready" end
    return plot
  end,
  -- Retail UseGardenPlot in the seat's context. Its press debounce
  -- (CheckCooldown UsedGardenPlot, line 17) is the pressing seat's and was
  -- applied on its guest; here it would only make one seat wait for another.
  run = function(self, g, seat, plot, done)
    if type(g.SessionState) == "table" and type(g.SessionState.GlobalCooldowns) == "table" then
      g.SessionState.GlobalCooldowns.UsedGardenPlot = nil
    end
    local hero = self:SeatHero(seat)
    return self:ThreadInSeatContext(seat, function()
      g.UseGardenPlot(plot, plot.OnUsedFunctionArgs or {}, hero)
      done()
    end)
  end,
}
Part.KINDS = KINDS

function Game:HubClaimState()
  self.hubClaims = self.hubClaims or { queue = {}, served = 0, denied = 0, failed = 0 }
  return self.hubClaims
end

function Game:HubClaim(seat, msg, now)
  if self:HubMode() ~= "local" then return nil, "not in local mode" end
  if not KINDS[msg.kind] then return nil, "unknown claim " .. tostring(msg.kind) end
  local c = self:HubClaimState()
  c.queue[#c.queue + 1] = { seat = seat, id = msg.id, kind = msg.kind, target = msg.target, at = now }
  self:HubClaimStep(now)
  return "queued"
end

local function answer(self, claim, ok, why, now)
  local c = self:HubClaimState()
  local _, map = self:HubMode()
  local info = { kind = "reinstall", part = ok and "all" or "world", map = map }
  local v = self:MirrorCommit(claim.seat, info, now)
  if ok then
    -- The other local seats: the world part (their retail sees the plot harvested).
    for _, seat in ipairs(self:OnlineSeats()) do
      if seat ~= claim.seat then self:MirrorCommit(seat, { kind = "reinstall", part = "world", map = map }, now) end
    end
  end
  self:SeatSend(claim.seat, Messages.hubClaimResult(claim.id, ok, why, v))
  claim.result = ok and "ok" or ("denied:" .. tostring(why))
  c.last = ("%d:%s:%s:%d:%s"):format(claim.seat, claim.kind, tostring(claim.target), v or 0, claim.result:gsub("%s", "_"))
end

-- One step: the claim at the head of the queue (judge -> run -> answer).
function Game:HubClaimStep(now)
  local c = self:HubClaimState()
  local g = rom.game
  local claim = c.queue[1]
  while claim do
    if not claim.state then
      local kind = KINDS[claim.kind]
      local obj, why = kind.judge(g, claim.target)
      if not obj then
        c.denied = c.denied + 1
        answer(self, claim, false, why, now)
        table.remove(c.queue, 1)
      else
        claim.state = "running"
        local ok, err = pcall(kind.run, self, g, claim.seat, obj, function() claim.ran = true end)
        if not ok or err == false then
          c.failed = c.failed + 1
          answer(self, claim, false, "run: " .. tostring(err), now)
          table.remove(c.queue, 1)
        end
      end
    elseif claim.ran then
      c.served = c.served + 1
      answer(self, claim, true, nil, now)
      table.remove(c.queue, 1)
    else
      return -- the head runs (retail's task waits); the next claim after it
    end
    claim = c.queue[1]
  end
end

function Game:HubClaimLines(lines)
  lines = lines or {}
  local c = self:HubClaimState()
  lines[#lines + 1] = ("hubClaim served=%d denied=%d failed=%d queued=%d last=%s"):format(c.served, c.denied, c.failed, #c.queue,
    tostring(c.last or "none"))
  return lines
end

return Part
