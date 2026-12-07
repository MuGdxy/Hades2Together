-- World purchases (perseat phase 2; D058-2, D061-6 with its clarification,
-- D061-7, D066 gathering style; docs/perseat.md §9). Part of the Game class.
-- Authority only.
--
-- A world purchase (a cauldron incantation: WorldUpgradeData) changes the
-- world once but is paid by every online seat at the retail price. It is a
-- sync point: a seat starts it, every online seat confirms (offline seats
-- are not waited for and pay nothing, D022/D066 supplement), then the
-- authority runs the data part of retail's purchase:
--   1. every online seat, in its own context, must afford the cost (retail
--      HasResources on its wallet) and the item's PurchaseRequirements must
--      hold; one seat short refuses the whole purchase, nothing is spent, and
--      the shortfall per seat is read back (D058-2: "not enough: gather first");
--   2. every online seat pays in its own context (retail SpendResources);
--   3. the world effect once, in the initiator's context: retail
--      AddWorldUpgrade, RemoveCosmetics, OnPurchasedFunctionName, then the
--      data steps of DoGhostAdminPurchase (LastGhostAdminPurchase,
--      OnActivateFunctionName, ActivateConditionalItem, ActivateUnits,
--      CookStatus, OnActivateFinishedFunctionName);
--   4. a product (ResourceGiftedPresentation / FamiliarPointsGiftedPresentation
--      as OnActivateFinishedFunctionName): an ordinary resource goes to every
--      paying seat, in its own context; a world-inventory key once (D061-6
--      clarification, lead 2026-12-02).
-- Root cause (原版机制不支持): retail pays inside a presentation function
-- (GhostAdminPresentation.lua:194 CauldronResourceSpendPresentation, called by
-- DoGhostAdminPurchase -> PreActivateCriticalItemPresentation) with one payer,
-- "the hero"; so the authority runs the data steps itself (D078: the
-- authority runs data functions, clients present) instead of retail's
-- screen path. tests/seat_world_buy.lua compares one seat's purchase with
-- retail's own path on the installed scripts.
--
-- Team view (D061-7): retail "can buy" checks (RequireAffordableGhostAdminItems)
-- hold when every online seat can afford; holding conditions in data
-- requirements (paths into GameState.Resources / LifetimeResourcesGained /
-- LifetimeResourcesSpent) are evaluated on the team's holding: per resource
-- the largest amount any online seat holds (any seat satisfies "has at
-- least"; "has none" means no seat has any).
local MpApi = import("gameplay/mp_api.lua")
local Hooks = import("hack/hooks.lua")
local SeatContext = import("hack/seat_context.lua")
local Personal = import("hack/seat_personal.lua")
local Session = import("protocol/session.lua")
local SeatState = import("gameplay/seat_state.lua")
local AuthSink = import("hack/auth_sink.lua")

local Part = { methods = {} }
local Game = Part.methods

-- Retail functions that hand the purchased product to "the hero".
Part.PRODUCT_FUNCTIONS = { ResourceGiftedPresentation = "GiftPointsRare", FamiliarPointsGiftedPresentation = "GiftPointsRare" }
-- GameState tables a holding condition reads through the team view.
Part.TEAM_TABLES = { Resources = true, LifetimeResourcesGained = true, LifetimeResourcesSpent = true }
-- Derives the Crossroads cauldron ObjectId semantically from the active screen,
-- active obstacles, or retail HubRoomData.Hub_Main.ObstacleData (Name == "GhostAdmin"
-- or OnUsedFunctionName == "UseGhostAdmin").
local function findCauldronIn(obstacles)
  if type(obstacles) ~= "table" then return nil end
  for id, obj in pairs(obstacles) do
    if type(id) == "number" and type(obj) == "table"
      and (obj.Name == "GhostAdmin" or obj.OnUsedFunctionName == "UseGhostAdmin"
        or obj.OnUsedFunctionName == "UseCauldronCookComplete"
        or obj.OnUsedFunctionName == "UseCauldronCookActivePresentation") then
      return id
    end
  end
  return nil
end

local function cauldronId(g)
  local screen = type(g.ActiveScreens) == "table" and g.ActiveScreens.GhostAdmin
  if type(screen) == "table" and type(screen.OpenedFrom) == "table" and type(screen.OpenedFrom.ObjectId) == "number" then
    return screen.OpenedFrom.ObjectId
  end
  local id = findCauldronIn(type(g.MapState) == "table" and g.MapState.ActiveObstacles)
  if id then return id end
  local hub = type(g.HubRoomData) == "table" and g.HubRoomData.Hub_Main
  return findCauldronIn(type(hub) == "table" and hub.ObstacleData)
end
Part.cauldronId = cauldronId

local function ctx(self) return self:SeatContext() end
local function active(self)
  local s = ctx(self)
  return s and SeatContext.active(s) and s.personal and s.personal.attached
end

local function sortedOnline(self)
  local out = {}
  for _, seat in ipairs(self:OnlineSeats()) do out[#out + 1] = seat end
  table.sort(out)
  return out
end

local WEAPON_KIT_CO_HOOKS = {
  "UseWeaponKit",
  "PickupWeaponKit",
  "PickupWeaponKitInteractPresentation",
  "UnequipWeaponUpgrade",
  "EquipPlayerWeapon",
  "EquipWeaponUpgrade",
  "PlayInteractAnimation",
  "RemoveInteractAnimationInputBlock",
  "CheckRoomExitsReady",
}

local WEAPON_KIT_ENTRY_NAMES = {
  UseWeaponKit = true,
  PickupWeaponKit = true,
  PickupWeaponKitInteractPresentation = true,
  UnequipWeaponUpgrade = true,
  EquipPlayerWeapon = true,
  EquipWeaponUpgrade = true,
}

local function resolveSeatContextEntry(self, f)
  local targetFn = f
  if type(self.hooks) == "table" and type(rom) == "table" and type(rom.game) == "table" then
    local attachedName
    targetFn, attachedName = Hooks.resolveEntry(self.hooks, rom.game, f)
    Hooks.ensure(self.hooks, rom.game, false)
    if attachedName ~= nil and WEAPON_KIT_ENTRY_NAMES[attachedName] then
      Hooks.ensureNames(self.hooks, rom.game, WEAPON_KIT_CO_HOOKS, true)
    end
  end
  return targetFn
end

-- f(...) in seat `seat`'s context (delegates to unified AuthSink.withSeat).
function Game:InSeatContext(seat, f, ...)
  return AuthSink.withSeat(self, seat, resolveSeatContextEntry(self, f), ...)
end

-- A retail task started in seat `seat`'s context (delegates to AuthSink.threadWithSeat).
function Game:ThreadInSeatContext(seat, f, ...)
  return AuthSink.threadWithSeat(self, seat, resolveSeatContextEntry(self, f), ...)
end

local function itemData(name)
  local data = rom.game.WorldUpgradeData
  return type(data) == "table" and type(name) == "string" and data[name] or nil
end

-- "seat:resource:have/need" for every shortfall of `seat`.
function Game:WorldBuyShortfall(seat, cost)
  local g = rom.game
  local out = {}
  self:InSeatContext(seat, function()
    for name, need in pairs(cost or {}) do
      local have = g.GetResourceAmount(name) or 0
      if have < need then out[#out + 1] = ("%d:%s:%s/%s"):format(seat, name, tostring(have), tostring(need)) end
    end
  end)
  table.sort(out)
  return out
end

local function finish(self, result, extra)
  local p = self.worldBuy
  local last = { item = p and p.item, initiator = p and p.initiator, result = result, at = self.worldBuyClock or 0 }
  for k, v in pairs(extra or {}) do last[k] = v end
  self.worldBuyLast = last
  self.worldBuyCount = self.worldBuyCount or {}
  self.worldBuyCount[result] = (self.worldBuyCount[result] or 0) + 1
  self.worldBuy = nil
  return last
end

-- B10: run retail HandleGhostAdminPurchase + DoGhostAdminPurchase
-- (GhostAdminLogic.lua:477-534) directly inside AuthSink.runHeadless in the
-- initiator's context. Payment was already collected per seat (multiplayer
-- cost rule), so button.Free = true and PreActivateCriticalItemPresentation
-- (retail's single-payer spend) is sunk; CookStatus.H2TPayers and multi-payer
-- personal product fan-out are layered cleanly around the retail call.
local function worldEffect(g, data, payers, initiator, game)
  local cid = cauldronId(g)
  local screen = { OpenedFrom = { ObjectId = cid }, Components = {} }
  local button = { Data = data, Free = true, Id = 0 }
  game.worldBuyPass = data.Name
  local ok, err = pcall(AuthSink.runHeadless, g, {
    hooks = type(game.Hooks) == "function" and game:Hooks() or nil,
    skipWaits = true,
    extraSinks = {
      GhostAdminItemPurchasedPresentation = true,
      RemoveStoreItemPin = true,
      CloseGhostAdminScreen = true,
      PreActivateCriticalItemPresentation = true,
      PostActivateCriticalItemPresentation = true,
      SetupCauldronCookStatus = true,
      CantPurchasePresentation = true,
      ScreenCantAffordPresentation = true,
      killTaggedThreads = true,
      CheckObjectiveSet = true,
    },
    overrides = {
      -- Run DoGhostAdminPurchase inline inside the same headless scope so its
      -- presentations stay sunk and `last.effectDone` fires after it completes.
      thread = function(origThread, fn, ...)
        if fn == g.DoGhostAdminPurchase then return fn(...) end
        return origThread(fn, ...)
      end,
    },
  }, g.HandleGhostAdminPurchase, screen, button)
  game.worldBuyPass = nil
  if not ok then error(err, 0) end

  if data.CookTime ~= nil then
    if cid ~= nil and type(g.GameState.CookStatus[cid]) == "table" then
      local payerIds = {}
      for _, seat in ipairs(payers) do payerIds[#payerIds + 1] = game:SeatIdentity(seat) end
      g.GameState.CookStatus[cid].H2TPayers = payerIds
    end
  else
    -- Retail DoGhostAdminPurchase already granted any immediate product to the
    -- initiator; for personal resources fan out to every other paying seat.
    local fnName = data.OnActivateFinishedFunctionName
    local default = fnName and Part.PRODUCT_FUNCTIONS[fnName]
    if default then
      local args = data.OnActivateFinishedFunctionArgs or {}
      local resource = args.ResourceName or default
      if not SeatState.SPLITS.resources.world(resource) then
        for _, seat in ipairs(payers) do
          if seat ~= initiator then
            AuthSink.threadWithSeat(game, seat, g.CallFunctionName, fnName, args)
          end
        end
      end
    end
  end
end

-- Runs the purchase now (every online seat confirmed). Returns the result record.
function Game:WorldBuyExecute()
  local g = rom.game
  local p = self.worldBuy
  local data = itemData(p.item)
  if not data then return finish(self, "refused", { reason = "unknown item" }) end
  local seats = sortedOnline(self)
  if #seats == 0 then return finish(self, "refused", { reason = "nobody online" }) end
  if g.GameState.WorldUpgradesAdded[p.item] and not data.Repeatable then
    return finish(self, "refused", { reason = "already added" })
  end
  local cost = data.Cost or data.ResourceCost or {}
  for _, seat in ipairs(seats) do
    if type(self:SeatHero(seat)) ~= "table" then return finish(self, "refused", { reason = "seat " .. seat .. " has no hero here" }) end
  end
  -- 1. every online seat affords, the item's purchase requirements hold
  local short = {}
  for _, seat in ipairs(seats) do
    for _, row in ipairs(self:WorldBuyShortfall(seat, cost)) do short[#short + 1] = row end
  end
  if #short > 0 then return finish(self, "refused", { reason = "short", shortfall = short }) end
  if data.PurchaseRequirements ~= nil
    and not self:InSeatContext(p.initiator, g.IsGameStateEligible, data, data.PurchaseRequirements) then
    return finish(self, "refused", { reason = "requirements" })
  end
  -- 2. every online seat pays personal resources in its own context; world-inventory
  -- keys (e.g. MixerShadow, HadesSpearPoints) are shared across the team and spent once.
  local personalCost, worldCost, hasPersonal, hasWorld = {}, {}, false, false
  for res, amt in pairs(cost) do
    if SeatState.SPLITS.resources.world(res) then
      worldCost[res], hasWorld = amt, true
    else
      personalCost[res], hasPersonal = amt, true
    end
  end
  local paid = {}
  for _, seat in ipairs(seats) do
    if hasPersonal then
      self:InSeatContext(seat, g.SpendResources, personalCost, p.item, { SkipQuestStatusCheck = true })
    end
    paid[#paid + 1] = seat
  end
  if hasWorld then
    self:InSeatContext(p.initiator, g.SpendResources, worldCost, p.item, { SkipQuestStatusCheck = true })
  end
  local initiator = p.initiator
  local last = finish(self, "done", { paid = paid })
  -- The screen lists an item before it can be bought and marks it viewed
  -- (retail AddWorldUpgrade asserts it, GhostAdminLogic.lua:550).
  g.GameState.WorldUpgradesViewed[data.Name] = true
  -- 3./4. the world effect once, in the initiator's task
  local ok, err = pcall(self.ThreadInSeatContext, self, initiator, function(...)
    worldEffect(...)
    last.effectDone = true -- the world effect's task ended (hub H7: then the seats get the world)
  end, g, data, paid, initiator, self)
  if not ok then last.effectError = tostring(err):gsub("%s+", " "):sub(1, 160) end
  return last
end

-- buy start|confirm|cancel (D037: the CLI and a window's button call this).
function Game:WorldBuy(op, seat, item)
  if not self.session or not Session.isAuthority(self.session) then return nil, "requires the authority" end
  if not active(self) then return nil, "seat context is off (no per-seat wallets)" end
  local online = {}
  for _, s in ipairs(self:OnlineSeats()) do online[s] = true end
  if not online[seat] then return nil, "seat " .. tostring(seat) .. " is not online" end
  local p = self.worldBuy
  if op == "start" then
    if p then return nil, "a world purchase is pending: " .. p.item end
    local data = itemData(item)
    if not data then return nil, "no WorldUpgradeData." .. tostring(item) end
    if rom.game.GameState.WorldUpgradesAdded[item] and not data.Repeatable then return nil, "already added" end
    -- Offered at all: the cauldron lists an item whose GameStateRequirements
    -- hold (the team view applies, D061-7).
    if data.GameStateRequirements ~= nil
      and not self:InSeatContext(seat, rom.game.IsGameStateEligible, data, data.GameStateRequirements) then
      return nil, "not offered (GameStateRequirements)"
    end
    self.worldBuy = { item = item, initiator = seat, confirmed = { [seat] = true }, started = self.worldBuyClock or 0 }
  elseif op == "confirm" then
    if not p then return nil, "no world purchase pending" end
    p.confirmed[seat] = true
  elseif op == "cancel" then
    if not p then return nil, "no world purchase pending" end
    return finish(self, "cancelled", { by = seat })
  else
    return nil, "op must be start, confirm or cancel"
  end
  return self:UpdateWorldBuy()
end

-- Once per step: runs the pending purchase when every online seat confirmed;
-- a pending purchase older than config.worldBuySeconds is cancelled
-- (timeout protection, D079; the purchase itself never waits on time).
function Game:UpdateWorldBuy(now)
  self.worldBuyClock = now or os.clock()
  local p = self.worldBuy
  if not p then return self.worldBuyLast end
  if not active(self) then return finish(self, "cancelled", { reason = "seat context off" }) end
  local limit = tonumber(config and config.worldBuySeconds) or 60
  if self.worldBuyClock - p.started > limit then return finish(self, "timeout", { reason = "timeout" }) end
  local online = sortedOnline(self)
  if not online[1] then return finish(self, "cancelled", { reason = "nobody online" }) end
  for _, s in ipairs(online) do
    if not p.confirmed[s] then return p end
  end
  -- In the Crossroads local mode every seat's increments go up first (their
  -- wallets are what pays; hub H7, hack/hub_talk.lua HubBuyBeforeExecute).
  if type(self.HubBuyBeforeExecute) == "function" and self:HubBuyBeforeExecute(p, self.worldBuyClock) then return p end
  return self:WorldBuyExecute()
end

function Game:WorldBuyLine()
  local p, last = self.worldBuy, self.worldBuyLast
  local pending = "none"
  if p then
    local c = {}
    for s in pairs(p.confirmed) do c[#c + 1] = s end
    table.sort(c)
    pending = ("%s by=%d confirmed=%s"):format(p.item, p.initiator, table.concat(c, ","))
  end
  local lastText = "none"
  if last then
    lastText = ("%s item=%s by=%s reason=%s paid=%s shortfall=%s effectError=%s"):format(last.result, tostring(last.item),
      tostring(last.initiator), tostring(last.reason or "-"), last.paid and table.concat(last.paid, ",") or "-",
      last.shortfall and table.concat(last.shortfall, ",") or "-", last.effectError and last.effectError:gsub("%s", "_") or "none")
  end
  local counts = {}
  for k, v in pairs(self.worldBuyCount or {}) do counts[#counts + 1] = k .. "=" .. v end
  table.sort(counts)
  return ("worldBuy pending=%s last=%s counts=%s"):format(pending, lastText, #counts > 0 and table.concat(counts, ",") or "none")
end

-- Console: buy start <seat> <WorldUpgrade> | buy confirm <seat> | buy cancel <seat> | buy status [req=<token>].
function Game:WorldBuyCommand(words)
  local req = words[#words] and words[#words]:match("^req=([%w_%-]+)$")
  local n = req and #words - 1 or #words
  local tail = req and (" req=" .. req) or ""
  local op, seat, item = words[2], tonumber(words[3] or ""), words[4]
  -- the request token ends the header line (the trio control channel matches it there)
  if op == "status" and n == 2 then return "OK buy status" .. tail .. "\n  " .. self:WorldBuyLine() end
  local usage = "ERR usage: buy start <seat> <WorldUpgrade> | buy confirm <seat> | buy cancel <seat> | buy status" .. tail
  if not seat or (op == "start" and (n ~= 4 or not tostring(item):match("^[%w_]+$"))) or (op ~= "start" and n ~= 3) then
    return usage
  end
  local result, why = MpApi.authorityCall(self, "hubMerge", "buy", op, seat, item)
  if not result then return "ERR buy " .. op .. " seat=" .. seat .. " " .. tostring(why) .. tail end
  return ("OK buy %s seat=%d state=%s%s\n  %s"):format(op, seat, result.result or "pending", tail, self:WorldBuyLine())
end

-- ---- team view (D061-7) --------------------------------------------------

local PATH_KEYS = { "Path", "PathTrue", "PathFalse", "PathEmpty", "PathNotEmpty" }
local function teamPath(requirement)
  if type(requirement) ~= "table" or requirement.PathFromSource or requirement.PathFromArgs then return false end
  for _, key in ipairs(PATH_KEYS) do
    local path = requirement[key]
    if type(path) == "table" and path[1] == "GameState" and Part.TEAM_TABLES[path[2]] then return true end
  end
  return false
end

-- The team's holding of one GameState table: per key, the largest number
-- any online seat holds (world entries as they are).
function Game:TeamTable(name)
  local g = rom.game
  local P = ctx(self).personal
  local out = {}
  for _, seat in ipairs(sortedOnline(self)) do
    local t = Personal.value(P, g, seat, "GameState", name)
    for k, v in pairs(type(t) == "table" and t or {}) do
      if type(v) == "number" then
        if type(out[k]) ~= "number" or v > out[k] then out[k] = v end
      elseif out[k] == nil then out[k] = v end
    end
  end
  for k, v in pairs(Personal.worldEntries(g, "GameState", name)) do out[k] = v end
  return out
end

-- IsGameStateEligible: the requirements that read a team table run on the
-- team view (alone, no function requirement among them: a path check reads
-- and returns); every other requirement runs as retail wrote it.
function Game:TeamEligible(nextFn, source, requirements, args, ...)
  if type(requirements) ~= "table" or not active(self) or #self:OnlineSeats() == 0 then
    return nextFn(source, requirements, args, ...)
  end
  local team, rest
  for i, requirement in ipairs(requirements) do
    if teamPath(requirement) then
      team = team or {}
      team[#team + 1] = requirement
    end
  end
  if not team then return nextFn(source, requirements, args, ...) end
  rest = {}
  for k, v in pairs(requirements) do
    if type(k) ~= "number" then rest[k] = v end
  end
  for _, requirement in ipairs(requirements) do
    if not teamPath(requirement) then rest[#rest + 1] = requirement end
  end
  self.teamViewChecks = (self.teamViewChecks or 0) + 1
  if not nextFn(source, rest, args, ...) then return false end
  local g = rom.game
  local gs = g.GameState
  local saved = {}
  for name in pairs(Part.TEAM_TABLES) do saved[name] = gs[name]; gs[name] = self:TeamTable(name) end
  local ok, result = pcall(nextFn, source, team, args, ...)
  for name, t in pairs(saved) do gs[name] = t end
  if not ok then error(result, 0) end
  return result
end

-- RequireAffordableGhostAdminItems: "the team can buy an item" = every
-- online seat can buy it. Retail's own check runs per item and per seat (in
-- that seat's context): HasAny holds when some item is affordable by every
-- seat, HasNone when no item is.
function Game:TeamAffordable(nextFn, source, args, ...)
  if not active(self) or #self:OnlineSeats() == 0 or type(args) ~= "table" then return nextFn(source, args, ...) end
  local list = args.HasAny or args.HasNone
  if type(list) ~= "table" then return nextFn(source, args, ...) end
  local seats = sortedOnline(self)
  local anyAll = false
  for _, itemName in ipairs(list) do
    local one = { HasAny = { itemName }, CategoryIndex = args.CategoryIndex }
    local all = true
    for _, seat in ipairs(seats) do
      if not self:InSeatContext(seat, nextFn, source, one, ...) then all = false; break end
    end
    if all then anyAll = true; break end
  end
  if args.HasAny ~= nil then return anyAll end
  return not anyAll
end

-- Retail's screen purchase (HandleGhostAdminPurchase) on the authority would
-- charge one payer: it starts the world purchase instead, initiated by the
-- running seat (the same function as `buy start`, D037).
function Game:RouteGhostAdminPurchase(nextFn, screen, button, ...)
  local data = type(button) == "table" and button.Data
  if self.worldBuyPass ~= nil and type(data) == "table" and data.Name == self.worldBuyPass then
    self.worldBuyPass = nil
    return nextFn(screen, button, ...)
  end
  if not active(self) or #self:OnlineSeats() == 0 then return nextFn(screen, button, ...) end
  local seat = self:SeatOfHero(SeatContext.taskHero(rom.game))
  if type(data) ~= "table" or not seat then return nextFn(screen, button, ...) end
  self.worldBuyRouted = (self.worldBuyRouted or 0) + 1
  return MpApi.authorityCall(self, "hubMerge", "buy", "start", seat, data.Name)
end

function Game:SeatIdentity(seat) return Personal.identity(ctx(self).personal, seat) end

-- The product of an ordinary resource for one paying player: online seats run
-- retail's product function in their own context; offline players receive the
-- resource via AuthSink.grantResourceByIdentity.
function Game:GiveProduct(id, fnName, args)
  local g = rom.game
  local P = ctx(self).personal
  local default = Part.PRODUCT_FUNCTIONS[fnName]
  local resource, amount = args.ResourceName or default, args.ResourceAmount or 1
  for _, seat in ipairs(self:OnlineSeats()) do
    if Personal.identity(P, seat) == id and AuthSink.canAct(self, seat) then
      if type(self:SeatHero(seat)) == "table" then
        return AuthSink.threadWithSeat(self, seat, function()
          local savedHero = type(g.CurrentRun) == "table" and g.CurrentRun.Hero or nil
          if type(g.CurrentRun) == "table" and savedHero == nil then g.CurrentRun.Hero = self:SeatHero(seat) end
          local ok, err = pcall(AuthSink.runHeadless, g, {
            hooks = type(self.Hooks) == "function" and self:Hooks() or nil,
            skipWaits = true,
            extraSinks = { killTaggedThreads = true, CheckObjectiveSet = true },
          }, g.CallFunctionName, fnName, args)
          if type(g.CurrentRun) == "table" and savedHero == nil then g.CurrentRun.Hero = nil end
          if not ok then error(err, 0) end
        end)
      end
      return AuthSink.grantResourceToSeat(self, g, seat, resource, amount, "Item",
        { Silent = true, SkipVoiceLines = true, SkipInventoryObjective = true }) ~= nil
    end
  end
  return AuthSink.grantResourceByIdentity(self, g, id, resource, amount, "Item",
    { Silent = true, SkipVoiceLines = true, SkipInventoryObjective = true }) ~= nil
end

-- Shared multi-payer personal product fan-out after retail UseCauldronCookComplete
-- runs for the collector (called by Game:CookComplete hook and hub_claim cook).
function Game:DistributeCookProduct(collectorSeat, status, data)
  if type(status) ~= "table" or status._h2tDistributed or type(data) ~= "table" then return false end
  local payers = status.H2TPayers
  local fnName = data.OnActivateFinishedFunctionName
  local default = fnName and Part.PRODUCT_FUNCTIONS[fnName]
  local fargs = data.OnActivateFinishedFunctionArgs or {}
  status._h2tDistributed = true
  self.cookProducts = (self.cookProducts or 0) + 1
  if type(payers) ~= "table" or not default or not active(self) then return false end
  if SeatState.SPLITS.resources.world(fargs.ResourceName or default) then return false end
  local collectorId = collectorSeat and self:SeatIdentity(collectorSeat) or nil
  for _, id in ipairs(payers) do
    if id ~= collectorId then self:GiveProduct(id, fnName, fargs) end
  end
  return true
end

-- UseCauldronCookComplete: retail hands the product to the seat collecting
-- it; every other payer of that purchase gets one as well (D061-6
-- clarification). A world-inventory product stays once (retail's one call).
function Game:CookComplete(nextFn, source, args, ...)
  local g = rom.game
  local status = type(source) == "table" and g.GameState.CookStatus[source.ObjectId]
  local data = type(status) == "table" and itemData(status.ItemName)
  local results = table.pack(nextFn(source, args, ...))
  if type(status) == "table" and data and active(self) then
    local collector = self:SeatOfHero(SeatContext.taskHero(g))
    self:DistributeCookProduct(collector, status, data)
  end
  return table.unpack(results, 1, results.n)
end

-- ---- story reset (phase 3 item 3) ----------------------------------------
-- Retail DoStoryReset (StoryResetLogic.lua:179-187) puts the two boss
-- materials of "the" wallet in escrow and zeroes them; the credits'
-- HubPostCreditsStartPresentation (HubPresentation.lua:5666-5673) gives the
-- escrow back. Root cause (原版机制不支持): one wallet; with a wallet per
-- player the story reset - a world event - must do the same for every
-- player's wallet, online or not. Retail runs as is for the seat whose
-- context runs it; every other player gets the same data steps.
Part.ESCROW = { "MixerIBoss", "MixerQBoss" }

local function playerSeat(P, id)
  for seat, other in pairs(P.seatId) do if other == id then return seat end end
end

-- A player's GameState table `key` (its seat's live or stored table; a
-- player without a seat now: its stored table), made when missing.
local function playerTable(P, g, id, key)
  local seat = playerSeat(P, id)
  if seat then
    local t = Personal.value(P, g, seat, "GameState", key)
    if type(t) ~= "table" then t = {}; Personal.writeOne(P, g, seat, "GameState", key, nil, t) end
    return t
  end
  local player = P.players[id]
  if type(player.GameState[key]) ~= "table" then player.GameState[key] = {} end
  return player.GameState[key]
end

function Game:StoryResetEscrow(nextFn, ...)
  local results = table.pack(nextFn(...))
  if not active(self) then return table.unpack(results, 1, results.n) end
  local g = rom.game
  local P = ctx(self).personal
  local runner = self:SeatOfHero(SeatContext.taskHero(g))
  for id in pairs(P.players) do
    local seat = playerSeat(P, id)
    if not (seat and seat == runner) then
      local wallet = playerTable(P, g, id, "Resources")
      local escrow = playerTable(P, g, id, "ResourcesInEscrow")
      for _, name in ipairs(Part.ESCROW) do
        if (wallet[name] or 0) > 0 then escrow[name] = wallet[name] end
        wallet[name] = 0
      end
      self.escrowed = (self.escrowed or 0) + 1
    end
  end
  return table.unpack(results, 1, results.n)
end

-- The credits give every other player's escrow back via AuthSink.grantResourceByIdentity
-- (online: retail AddResource in seat context; offline: personal partition).
function Game:StoryResetReturn(nextFn, ...)
  local results = table.pack(nextFn(...))
  if not active(self) then return table.unpack(results, 1, results.n) end
  local g = rom.game
  local P = ctx(self).personal
  local runner = self:SeatOfHero(SeatContext.taskHero(g))
  for id in pairs(P.players) do
    local seat = playerSeat(P, id)
    if not (seat and seat == runner) then
      local escrow = playerTable(P, g, id, "ResourcesInEscrow")
      for _, name in ipairs(Part.ESCROW) do
        local amount = escrow[name]
        if amount ~= nil then
          AuthSink.grantResourceByIdentity(self, g, id, name, amount, "Escrow", { Silent = true, SkipVoiceLines = true })
          escrow[name] = nil
        end
      end
      self.escrowReturned = (self.escrowReturned or 0) + 1
    end
  end
  return table.unpack(results, 1, results.n)
end

function Game:PerseatHooks()
  local specs = {
    { "IsGameStateEligible", function(nextFn, ...) return self:TeamEligible(nextFn, ...) end },
    { "RequireAffordableGhostAdminItems", function(nextFn, ...) return self:TeamAffordable(nextFn, ...) end },
    { "HandleGhostAdminPurchase", function(nextFn, ...) return self:RouteGhostAdminPurchase(nextFn, ...) end },
    { "UseCauldronCookComplete", function(nextFn, ...) return self:CookComplete(nextFn, ...) end },
    { "DoStoryReset", function(nextFn, ...) return self:StoryResetEscrow(nextFn, ...) end },
    { "HubPostCreditsStartPresentation", function(nextFn, ...) return self:StoryResetReturn(nextFn, ...) end },
  }
  -- the authority's own save at every retail autosave moment (hack/h2t_save.lua, D083)
  if type(self.H2TAutoSave) == "function" then
    specs[#specs + 1] = { "RequestSave", function(nextFn, ...) return self:H2TAutoSave(nextFn, ...) end }
  end
  -- retail gifts on the authority go through the team gift (hack/team_gift.lua)
  if type(self.GiftHooks) == "function" then
    for _, spec in ipairs(self:GiftHooks()) do specs[#specs + 1] = spec end
  end
  return specs
end

return Part
