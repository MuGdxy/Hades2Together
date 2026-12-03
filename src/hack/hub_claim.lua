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
local Clock = import("hack/world_clock.lua")
local TaskAlias = import("hack/task_alias.lua")
local SeatState = import("gameplay/seat_state.lua")
local Personal = import("hack/seat_personal.lua")
local WorldPurchase = import("hack/world_purchase.lua")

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

-- The vow altar's lease (§1.3 (b), D068 rule 2): one writer of the vows at
-- a time. The seat that opens the altar holds it; its own retail screen runs
-- on its guest; on close the screen's actions come here and run as retail's
-- data steps in its context, one commit for every seat. The lease belongs to
-- the map load it was granted in and ends when its holder goes offline (no
-- duration, D079/D080).
function Game:HubLease()
  local c = self:HubClaimState()
  local lease = c.shrine
  if not lease then return nil end
  local g = rom.game
  local load = g.SessionState and g.SessionState.MapLoads
  local online = false
  for _, seat in ipairs(self:OnlineSeats()) do if seat == lease.seat then online = true end end
  local gone = not online and "offline" or (lease.load ~= load and "map load") or nil
  if gone then
    c.shrine = nil
    c.leaseLast = ("%d:released:%s"):format(lease.seat, gone:gsub("%s", "_"))
    return nil
  end
  return lease
end

-- ShrineLogic.lua:439-482, 875-893: the data lines of ShrineScreenRankDown,
-- ShrineScreenRankUp and ShrineLogicResetAll (the screen's selection, its
-- presentation and the skelly text stay on the holder's guest;
-- tests/hub_claim_stock.lua compares them with retail's own functions).
function Part.shrineStep(g, act)
  local gs = g.GameState
  local function spent() gs.SpentShrinePointsCache = g.GetTotalSpentShrinePoints() end
  if act.op == "reset" then
    if gs.SpentShrinePointsCache == 0 then return false end
    -- The screen's items are ShrineUpgradeOrder (OpenShrineScreen).
    for _, name in ipairs(g.ShrineUpgradeOrder or {}) do
      if (gs.ShrineUpgrades[name] or 0) >= 1 then
        gs.ShrineUpgrades[name] = 0
        g.ShrineUpgradeExtractValues(name)
      end
    end
    spent()
    return true
  end
  local upgradeData = g.MetaUpgradeData and g.MetaUpgradeData[act.name]
  if type(upgradeData) ~= "table" then return false end
  local listed = false
  for _, name in ipairs(g.ShrineUpgradeOrder or {}) do if name == act.name then listed = true end end
  if not listed then return false end
  local rank = gs.ShrineUpgrades[act.name] or 0
  if act.op == "down" then
    if rank <= 0 then return false end
    gs.ShrineUpgrades[act.name] = math.max(0, rank - 1)
  else
    local maxRank = g.GetShrineUpgradeMaxRank(upgradeData)
    if rank >= maxRank then return false end
    gs.ShrineUpgrades[act.name] = math.min(maxRank, rank + 1)
  end
  g.ShrineUpgradeExtractValues(act.name)
  spent()
  return true
end

-- ShrineLogic.lua:1 UseShrineObject: granted while nobody else holds it.
-- Answer: the holder gets the world (it edits the latest vows); the others
-- nothing (no world changed).
KINDS.shrine = {
  judge = function(g, target, arg, claim, self)
    local lease = self:HubLease()
    if lease and lease.seat ~= claim.seat then return nil, "held by seat " .. lease.seat end
    return { target = target }
  end,
  run = function(self, g, seat, obj, done, claim)
    local c = self:HubClaimState()
    c.shrine = { seat = seat, id = claim.id, target = obj.target, load = g.SessionState and g.SessionState.MapLoads }
    c.leaseLast = ("%d:granted:%d"):format(seat, claim.id)
    done()
  end,
  parts = { claimant = "world" },
}
-- The holder's close: its actions in order, in its context (rank limits read
-- its eligibility), then the lease ends.
KINDS.shrineClose = {
  judge = function(g, target, arg, claim, self)
    local lease = self:HubLease()
    if not lease or lease.seat ~= claim.seat then return nil, "no lease" end
    return lease
  end,
  run = function(self, g, seat, lease, done, claim)
    return self:ThreadInSeatContext(seat, TaskAlias.wrap(function()
      local applied = 0
      for _, act in ipairs(claim.acts or {}) do
        if Part.shrineStep(g, act) then applied = applied + 1 end
      end
      local c = self:HubClaimState()
      c.shrine = nil
      c.leaseLast = ("%d:closed:%d/%d"):format(seat, applied, #(claim.acts or {}))
      done()
    end, g.CloseShrineUpgradeScreen or Part.shrineStep))
  end,
}

-- Time passes once for the team, on the authority (hack/world_clock.lua):
-- retail's clock function; every seat gets the world and its own partition
-- (the mailbox is each seat's).
KINDS.time = {
  judge = function(g, target, arg)
    if not Clock.NAMES[arg] then return nil, "not a clock function: " .. tostring(arg) end
    if target > Clock.MAX_TICKS then return nil, "ticks " .. target .. " above " .. Clock.MAX_TICKS end
    return { name = arg, ticks = target }
  end,
  run = function(self, g, seat, obj, done, claim)
    local ok, why = self:WorldClockTick(seat, obj.name, obj.ticks)
    if not ok then claim.why = why end
    done()
  end,
  parts = { claimant = "all", others = "all" },
}

-- Finished cauldron recipe collection (GhostAdminLogic.lua:677-689):
-- data steps run on the authority so CookStatus is cleared once and world
-- products (e.g. MixerShadow) are added once while personal products go to
-- every paying seat (D061-6 clarification).
KINDS.cook = {
  judge = function(g, target)
    local status = g.GameState and type(g.GameState.CookStatus) == "table" and g.GameState.CookStatus[target] or nil
    if type(status) ~= "table" then return nil, "nothing cooking at " .. tostring(target) end
    if (status.TimeRemaining or 0) > 0 then return nil, "not ready" end
    local data = g.WorldUpgradeData and g.WorldUpgradeData[status.ItemName]
    if type(data) ~= "table" then return nil, "unknown cook item " .. tostring(status.ItemName) end
    return { id = target, status = status, data = data }
  end,
  run = function(self, g, seat, obj, done, claim)
    return self:ThreadInSeatContext(seat, TaskAlias.wrap(function()
      local status, data = obj.status, obj.data
      local fnName = data.OnActivateFinishedFunctionName
      local fargs = data.OnActivateFinishedFunctionArgs or {}
      local default = fnName and WorldPurchase.PRODUCT_FUNCTIONS[fnName]
      g.GameState.CookStatus[obj.id] = nil
      if default then
        local res = fargs.ResourceName or default
        local amt = fargs.ResourceAmount or 1
        g.AddResource(res, amt, "Item", { Silent = true, SkipVoiceLines = true, SkipInventoryObjective = true })
        if not SeatState.SPLITS.resources.world(res) and type(status.H2TPayers) == "table" then
          local s = type(self.SeatContext) == "function" and self:SeatContext() or nil
          local P = s and s.personal
          local collectorId = type(self.SeatIdentity) == "function" and self:SeatIdentity(seat) or nil
          if P then
            for _, payerId in ipairs(status.H2TPayers) do
              if payerId ~= collectorId then
                local onlineSeat
                for _, other in ipairs(self:OnlineSeats()) do
                  if Personal.identity(P, other) == payerId then onlineSeat = other; break end
                end
                if onlineSeat then
                  self:InSeatContext(onlineSeat, g.AddResource, res, amt, "Item", { Silent = true, SkipVoiceLines = true, SkipInventoryObjective = true })
                else
                  for otherSeat, otherId in pairs(P.seatId or {}) do
                    if otherId == payerId then
                      local t = Personal.value(P, g, otherSeat, "GameState", "Resources")
                      Personal.writeOne(P, g, otherSeat, "GameState", "Resources", res, ((t and t[res]) or 0) + amt)
                      local l = Personal.value(P, g, otherSeat, "GameState", "LifetimeResourcesGained")
                      Personal.writeOne(P, g, otherSeat, "GameState", "LifetimeResourcesGained", res, ((l and l[res]) or 0) + amt)
                      break
                    end
                  end
                end
              end
            end
          end
          claim.othersPersonal = true
        end
      elseif fnName then
        g.CallFunctionName(fnName, fargs)
      end
      self.cookProducts = (self.cookProducts or 0) + 1
      done()
    end, g.UseCauldronCookComplete or g.AddResource))
  end,
  parts = { claimant = "all", others = "all" },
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
  c.queue[#c.queue + 1] = { seat = seat, id = msg.id, kind = msg.kind, target = msg.target, arg = msg.arg, multi = msg.multi,
    acts = msg.acts, at = now }
  self:HubClaimStep(now)
  return "queued"
end

local function answer(self, claim, ok, why, now)
  local c = self:HubClaimState()
  local _, map = self:HubMode()
  local parts = ok and KINDS[claim.kind] and KINDS[claim.kind].parts or nil
  local info = { kind = "reinstall", part = parts and parts.claimant or (ok and "all" or "world"), map = map }
  local v = self:MirrorCommit(claim.seat, info, now)
  local others = parts and parts.others or (not parts and (claim.othersPersonal and "all" or "world") or nil)
  if ok and others then
    -- The other local seats: the world part (their retail sees the plot
    -- harvested); all of it when the claim also wrote their own partitions
    -- (a quest's reward goes to every seat, D060-2; the world clock's mailbox).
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
  self:HubLease() -- a lease whose holder left or whose map load ended is released
  local g = rom.game
  local claim = c.queue[1]
  while claim do
    if not claim.state then
      local kind = KINDS[claim.kind]
      local obj, why = kind.judge(g, claim.target, claim.arg, claim, self)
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
  local lease = self:HubLease()
  lines[#lines + 1] = ("hubClaim served=%d denied=%d failed=%d queued=%d last=%s shrine=%s leaseLast=%s"):format(c.served, c.denied,
    c.failed, #c.queue, tostring(c.last or "none"), lease and tostring(lease.seat) or "none", tostring(c.leaseLast or "none"))
  return lines
end

return Part
