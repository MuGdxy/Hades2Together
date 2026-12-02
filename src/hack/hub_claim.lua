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
local TaskAlias = import("hack/task_alias.lua")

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
    return self:ThreadInSeatContext(seat, TaskAlias.wrap(function()
      if type(g.ResetCooldown) == "function" then g.ResetCooldown("UsedGardenPlot") end
      g.UseGardenPlot(plot, plot.OnUsedFunctionArgs or {}, hero)
      done()
    end, g.UseGardenPlot))
  end,
}
-- GardenLogic.lua:74-124 GardenPlantSeed, its data steps (the inventory
-- screen's callback mixes them with UI: CloseInventoryScreen, the plant
-- object, animations and GardenPlantSeedPresentation stay with the clients;
-- like perseat's world purchase, tests/hub_claim_stock.lua compares these
-- steps with retail's own function on the same pre-state). In the planting
-- seat's context: its seeds, its wallet.
function Part.plantData(g, target, seedName, multi)
  local seedData = g.GardenData.Seeds[seedName]
  local spentSeeds = 0
  local plots = {}
  if multi then
    for _, plot in pairs(g.GameState.GardenPlots) do
      if plot ~= target and plot.SeedName == nil then table.insert(plots, plot) end
    end
    table.sort(plots, g.GardenSortPlots)
  end
  table.insert(plots, 1, target)
  for _, plot in ipairs(plots) do
    if g.HasResource(seedName, spentSeeds + 1) then
      plot.SeedName = seedName
      plot.StartingGrowTime = g.RandomInt(seedData.GrowTimeMin, seedData.GrowTimeMax)
      plot.GrowTimeRemaining = plot.StartingGrowTime
      plot.TimesUsed = (plot.TimesUsed or 0) + 1
      plot.UseText = "UseGardenPlotNotReady"
      plot.TalkOnlyIfNoGiftOrSpecial = true
      local weightedList = {}
      for k, option in pairs(seedData.RandomOutcomes) do
        if option.GameStateRequirements == nil or g.IsGameStateEligible(option, option.GameStateRequirements) then
          weightedList[k] = option.Weight or 1
        end
      end
      plot.OutcomeKey = g.GetRandomValueFromWeightedList(weightedList)
      local outcomeData = seedData.RandomOutcomes[plot.OutcomeKey]
      local resourceName = g.GetFirstKey(outcomeData.AddResources)
      plot.ResourceIconPath = g.ResourceData[resourceName].IconPath
      spentSeeds = spentSeeds + 1
    end
  end
  g.SpendResource(seedName, spentSeeds, "Garden")
  g.GameState.GardenLastSeedPlanted = seedName
  return spentSeeds
end

-- GardenLogic.lua:15-24 (an empty plot opens the planting screen) and 95
-- (the seed must be held): an empty plot, a retail seed.
KINDS.plant = {
  judge = function(g, target, arg)
    local plots = g.GameState and g.GameState.GardenPlots
    local plot = type(plots) == "table" and plots[target] or nil
    if type(plot) ~= "table" then return nil, "no plot " .. tostring(target) end
    if plot.SeedName ~= nil then return nil, "already planted" end
    if not (g.GardenData and g.GardenData.Seeds and g.GardenData.Seeds[arg]) then return nil, "not a seed: " .. tostring(arg) end
    return plot
  end,
  run = function(self, g, seat, plot, done, claim)
    -- retail GardenPlantSeed's data steps (plantData) in the seat's context
    return self:ThreadInSeatContext(seat, TaskAlias.wrap(function()
      -- The seed is the seat's: judged in its context (retail HasResource, line 95).
      if not g.HasResource(claim.arg, 1) then claim.why = "no seed " .. claim.arg; done(); return end
      claim.planted = Part.plantData(g, plot, claim.arg, claim.multi)
      done()
    end, g.GardenPlantSeed))
  end,
}

-- The Fated List (M0 G11, hack/quest_log.lua): a quest viewed or cashed out
-- on the seat's local list. Judged and run by Game:QuestLog in the seat's
-- context (retail's listing, completion and reward rules; the reward for
-- every seat, D060-2); a refusal is answered with retail's reason.
KINDS.quest = {
  judge = function(g, target, arg)
    if type(g.QuestData) ~= "table" or type(g.QuestData[target]) ~= "table" then return nil, "no quest " .. tostring(target) end
    return { name = target, op = arg }
  end,
  run = function(self, g, seat, quest, done, claim)
    local rec, why = self:QuestLog(seat, quest.op, quest.name)
    if not rec then claim.why = why
    elseif rec.result == "refused" then claim.why = rec.reason
    elseif rec.result == "cashedout" then claim.othersPersonal = true end
    done()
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
  c.queue[#c.queue + 1] = { seat = seat, id = msg.id, kind = msg.kind, target = msg.target, arg = msg.arg, multi = msg.multi, at = now }
  self:HubClaimStep(now)
  return "queued"
end

local function answer(self, claim, ok, why, now)
  local c = self:HubClaimState()
  local _, map = self:HubMode()
  local info = { kind = "reinstall", part = ok and "all" or "world", map = map }
  local v = self:MirrorCommit(claim.seat, info, now)
  if ok then
    -- The other local seats: the world part (their retail sees the plot
    -- harvested); all of it when the claim also wrote their own partitions
    -- (a quest's reward goes to every seat, D060-2).
    local others = claim.othersPersonal and "all" or "world"
    for _, seat in ipairs(self:OnlineSeats()) do
      if seat ~= claim.seat then self:MirrorCommit(seat, { kind = "reinstall", part = others, map = map }, now) end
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
      local obj, why = kind.judge(g, claim.target, claim.arg)
      if not obj then
        c.denied = c.denied + 1
        answer(self, claim, false, why, now)
        table.remove(c.queue, 1)
      else
        claim.state = "running"
        local ok, err = pcall(kind.run, self, g, claim.seat, obj, function() claim.ran = true end, claim)
        if not ok or err == false then
          c.failed = c.failed + 1
          answer(self, claim, false, "run: " .. tostring(err), now)
          table.remove(c.queue, 1)
        end
      end
    elseif claim.ran and claim.why then
      -- Judged in the seat's context and refused there (a seed it does not hold).
      c.denied = c.denied + 1
      answer(self, claim, false, claim.why, now)
      table.remove(c.queue, 1)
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
