-- Selene Hex spell offers and Path of Stars talent investment sessions (D137).
-- Part of the Game class (hack/game.lua). Authority only.
--
-- Lifecycle invariants (aligned with retail SpellScreenLogic.lua & TalentScreenLogic.lua):
--   spell   pre-pickup `SessionMapState.SelectedSpells` and global `SpellData` are
--           never claimable offers; claims require an active, unconsumed per-seat
--           offer (registered via OpenSpellOffer or hooked CreateSpellButtons) or a
--           live unconsumed SpellScreen owned by that seat. Consuming via network
--           closes/detaches the live screen and blocks retail AcceptAndCloseSpellScreen
--           from double-granting (and vice versa).
--   talent  ReadOnly inspection screens always reject investing (including payGold
--           and extra NumTalentPoints). Free 1-point base selections require an
--           open, non-ReadOnly, non-closed reward session in the current room;
--           blocking retail OpenTalentScreen closes the session on return.

local Hooks = import("hack/hooks.lua")
local SeatUse = import("hack/seat_use.lua")

local Part = { methods = {} }
local Game = Part.methods

local currentLoad = SeatUse.currentLoad
local runInSeat = SeatUse.runInSeat
local recordInteractDispatch = SeatUse.recordInteractDispatch
local deepCopyTable = SeatUse.deepCopyTable
local resourceAmountOf = SeatUse.resourceAmountOf
local spendResources = SeatUse.spendResources

-- Extract ordered spell options from a live retail SpellScreen (PurchaseButton1..N).
local function extractSpellOptionsFromScreen(screen)
  if type(screen) ~= "table" or screen.Closing == true or screen._h2tSpellOfferConsumed == true then
    return nil
  end
  local comps = type(screen.Components) == "table" and screen.Components or nil
  if not comps then return nil end
  local out = {}
  for i = 1, 8 do
    local btn = comps["PurchaseButton" .. i]
    if type(btn) == "table" then
      local spellData = type(btn.SpellData) == "table" and btn.SpellData or nil
      local sName = (type(btn.SpellName) == "string" and btn.SpellName ~= "" and btn.SpellName)
        or (spellData and (spellData.SpellName or spellData.Name))
        or nil
      if type(sName) == "string" and sName ~= "" then
        out[#out + 1] = {
          SpellName = sName,
          TraitName = (type(btn.TraitName) == "string" and btn.TraitName ~= "" and btn.TraitName)
            or (spellData and spellData.TraitName)
            or nil,
          BonusTalentPoints = tonumber(btn.BonusTalentPoints) or tonumber(btn.TalentPoints) or 0,
        }
      end
    end
  end
  return #out > 0 and out or nil
end

local function currentSeatForScreenHook(self, g)
  local run = type(g) == "table" and type(g.CurrentRun) == "table" and g.CurrentRun or nil
  if run and type(run.Hero) == "table" and type(self.SeatOfHero) == "function" then
    local seat = self:SeatOfHero(run.Hero)
    if type(seat) == "number" then return seat end
  end
  if type(self.RepresentativeSeat) == "function" then
    local seat = self:RepresentativeSeat()
    if type(seat) == "number" then return seat end
  end
  if type(self.StockSeat) == "function" then
    local seat = self:StockSeat()
    if type(seat) == "number" then return seat end
  end
  if type(self.session) == "table" and type(self.session.slots) == "table" and self.session.slots[1] ~= nil then
    return 1
  end
  return nil
end

local function detachSpellScreen(g, screen)
  if type(g.ActiveScreens) == "table" and g.ActiveScreens.SpellScreen == screen then
    g.ActiveScreens.SpellScreen = nil
  end
  if type(g.ScreenAnchors) == "table" and g.ScreenAnchors.SpellScreen == screen then
    g.ScreenAnchors.SpellScreen = nil
  end
end

local function detachTalentScreen(g, screen)
  if type(g.ActiveScreens) == "table" and g.ActiveScreens.TalentScreen == screen then
    g.ActiveScreens.TalentScreen = nil
  end
  if type(g.ScreenAnchors) == "table" and g.ScreenAnchors.TalentScreen == screen then
    g.ScreenAnchors.TalentScreen = nil
  end
end

-- Non-yielding equivalent of retail UILogic.lua:943-955 CloseScreen (which calls
-- waitUnmodified twice and crashes with "attempt to yield from outside a coroutine"
-- if called synchronously from the non-yielding authority frame).
local function destroyScreenComponentsSync(g, ids)
  if type(g) ~= "table" then return end
  if type(g.HideTopMenuScreenTooltips) == "function" then
    pcall(g.HideTopMenuScreenTooltips, {})
  end
  if type(ids) == "table" and #ids > 0 then
    if type(g.ModifyTextBox) == "function" then
      pcall(g.ModifyTextBox, { Ids = ids, BlockTooltip = true })
    end
    if type(g.Destroy) == "function" then
      local okBatch = pcall(g.Destroy, { Ids = ids })
      if not okBatch then
        for i = 1, #ids do
          pcall(g.Destroy, { Id = ids[i] })
        end
      end
    end
  end
  if type(g.ClearUseTarget) == "function" then
    pcall(g.ClearUseTarget, {})
  end
end

local function destroyScreenUiComponents(g, screen)
  if type(g) ~= "table" or type(screen) ~= "table" or screen._h2tComponentsDestroyed == true then
    return
  end
  screen._h2tComponentsDestroyed = true
  local comps = type(screen.Components) == "table" and screen.Components or nil
  if not comps then return end
  local ids = {}
  local seen = {}
  local function addId(id)
    if type(id) == "number" and not seen[id] then
      seen[id] = true
      ids[#ids + 1] = id
    end
  end
  local function addList(src)
    if type(src) ~= "table" then return end
    for _, id in pairs(src) do
      addId(id)
    end
  end
  local collectedViaApi = false
  if type(g.GetAllIds) == "function" then
    local okIds, allIds = pcall(g.GetAllIds, comps)
    if okIds and type(allIds) == "table" then
      addList(allIds)
      collectedViaApi = true
    end
  end
  if not collectedViaApi then
    for _, comp in pairs(comps) do
      if type(comp) == "table" then
        addId(comp.Id)
      end
    end
  end
  addList(comps.TalentIds)
  addList(comps.TalentFrameIds)
  addList(comps.LinkObjects)
  for _, comp in pairs(comps) do
    if type(comp) == "table" and type(comp.BadgeId) == "number" then
      addId(comp.BadgeId)
    end
  end
  destroyScreenComponentsSync(g, ids)
end

local function currentRoomContext(self, g)
  local load = type(g) == "table" and currentLoad(self, g) or nil
  local run = type(g) == "table" and type(g.CurrentRun) == "table" and g.CurrentRun or nil
  local curRoomInst = load and load.id or nil
  local curRoom = (load and load.room) or (run and run.CurrentRoom) or nil
  local curMapState = type(g) == "table" and type(g.SessionMapState) == "table" and g.SessionMapState or nil
  return curRoomInst, curRoom, curMapState
end

local function isRoomTagStale(tagRoomInst, tagRoom, tagMapState, curRoomInst, curRoom, curMapState)
  if tagRoomInst ~= nil and curRoomInst ~= nil and tagRoomInst ~= curRoomInst then
    return true
  end
  if tagRoom ~= nil and curRoom ~= nil and tagRoom ~= curRoom then
    return true
  end
  if tagMapState ~= nil and curMapState ~= nil and tagMapState ~= curMapState then
    return true
  end
  return false
end

local function isInFlightEntryStale(entry, curRoomInst, curRoom, curMapState)
  if type(entry) ~= "table" then
    return false
  end
  if isRoomTagStale(entry.roomInst, entry.room, entry.mapState, curRoomInst, curRoom, curMapState) then
    return true
  end
  if type(entry.co) == "thread" and coroutine.status(entry.co) == "dead" then
    return true
  end
  return false
end

local function isTalentScreenClosed(screen)
  return type(screen) ~= "table"
    or screen.Closing == true
    or screen._h2tTalentSessionConsumed == true
    or screen._h2tScreenClosedOnce == true
    or screen._h2tTalentScreenClosed == true
end

local function isAnyTalentScreenLive(screen, curRoomInst, curRoom, curMapState)
  if type(screen) ~= "table" or screen.Name ~= "TalentScreen" then
    return false
  end
  if isTalentScreenClosed(screen) then
    return false
  end
  if isRoomTagStale(
    screen._h2tTalentRoomInst or screen._h2tScreenRoomInst,
    screen._h2tTalentRoom or screen._h2tScreenRoom,
    screen._h2tTalentMapState or screen._h2tScreenMapState,
    curRoomInst, curRoom, curMapState
  ) then
    return false
  end
  return true
end

local function isTalentScreenLive(screen, curRoomInst, curRoom, curMapState)
  return isAnyTalentScreenLive(screen, curRoomInst, curRoom, curMapState) and screen.ReadOnly ~= true
end

local function getScreenOrderRank(self, screen)
  local list = self._screenOrderList
  if type(list) ~= "table" or type(screen) ~= "table" then return 0 end
  for i = #list, 1, -1 do
    if list[i].screen == screen then
      return i
    end
  end
  return 0
end

local function isScreenRankedHigher(self, a, b)
  if type(a) ~= "table" or type(b) ~= "table" then return false end
  return getScreenOrderRank(self, a) > getScreenOrderRank(self, b)
end

local function isTalentScreenInStack(self, screen)
  if type(self.talentScreenStack) ~= "table" or type(screen) ~= "table" then return false end
  for i = #self.talentScreenStack, 1, -1 do
    if self.talentScreenStack[i] == screen then
      return true
    end
  end
  return false
end

local function pushTalentScreen(self, g, screen, hintSeat, moveToTop)
  if type(screen) ~= "table" or screen.Name ~= "TalentScreen" or screen.perSeat == true then return end
  if not isAnyTalentScreenLive(screen) then return end
  local load = type(g) == "table" and currentLoad(self, g) or nil
  local run = type(g) == "table" and type(g.CurrentRun) == "table" and g.CurrentRun or nil
  local seat = hintSeat or screen._h2tTalentSessionSeat or screen._h2tTalentStackSeat
    or screen.seat or screen.Seat or currentSeatForScreenHook(self, g)
  if type(seat) == "number" then
    screen._h2tTalentStackSeat = seat
  end
  if screen._h2tTalentHero == nil then
    local hero = (type(seat) == "number" and type(self.SeatHero) == "function" and self:SeatHero(seat))
      or (run and type(run.Hero) == "table" and run.Hero)
      or nil
    if type(hero) == "table" then
      screen._h2tTalentHero = hero
    end
  end
  if screen._h2tTalentRoomInst == nil and load and load.id ~= nil then
    screen._h2tTalentRoomInst = load.id
  end
  if screen._h2tTalentRoom == nil then
    screen._h2tTalentRoom = (load and load.room) or (run and run.CurrentRoom) or nil
  end
  if screen._h2tTalentMapState == nil and type(g) == "table" and type(g.SessionMapState) == "table" then
    screen._h2tTalentMapState = g.SessionMapState
  end
  self.talentScreenStack = self.talentScreenStack or {}
  local foundIdx = nil
  for i = #self.talentScreenStack, 1, -1 do
    if self.talentScreenStack[i] == screen then
      if moveToTop ~= false then
        table.remove(self.talentScreenStack, i)
      else
        foundIdx = i
      end
    end
  end
  if foundIdx == nil then
    if moveToTop ~= false then
      self.talentScreenStack[#self.talentScreenStack + 1] = screen
    else
      local rank = getScreenOrderRank(self, screen)
      local insertIdx = #self.talentScreenStack + 1
      if rank > 0 then
        while insertIdx > 1 and getScreenOrderRank(self, self.talentScreenStack[insertIdx - 1]) > rank do
          insertIdx = insertIdx - 1
        end
      end
      table.insert(self.talentScreenStack, insertIdx, screen)
    end
  end
end

local function removeTalentScreenFromStack(self, screen)
  if type(self.talentScreenStack) ~= "table" or type(screen) ~= "table" then return end
  for i = #self.talentScreenStack, 1, -1 do
    if self.talentScreenStack[i] == screen then
      table.remove(self.talentScreenStack, i)
    end
  end
end

local function pickHighestTalentScreenForSeat(self, seat, excludeScreen)
  if type(seat) ~= "number" or type(self.talentScreenStack) ~= "table" then return nil end
  local bestScreen, bestRank = nil, -1
  for i = 1, #self.talentScreenStack do
    local sc = self.talentScreenStack[i]
    if sc ~= excludeScreen and isTalentScreenLive(sc) then
      local scSeat = sc._h2tTalentSessionSeat or sc._h2tTalentStackSeat or sc.seat or sc.Seat
      if scSeat == seat then
        local rank = getScreenOrderRank(self, sc)
        if bestScreen == nil or rank >= bestRank then
          bestScreen = sc
          bestRank = rank
        end
      end
    end
  end
  return bestScreen
end

local function registerOpenTalentScreen(self, g, seat, screen)
  if type(seat) ~= "number" or type(screen) ~= "table" or screen.perSeat == true then return end
  if not isTalentScreenLive(screen) then return end
  screen._h2tTalentSessionSeat = seat
  pushTalentScreen(self, g, screen, seat, false)
  self.openTalentScreens = self.openTalentScreens or {}
  local cur = self.openTalentScreens[seat]
  local load = type(g) == "table" and currentLoad(self, g) or nil
  local curRoomInst = load and load.id or nil
  local curRoom = (load and load.room)
    or (type(g) == "table" and type(g.CurrentRun) == "table" and g.CurrentRun.CurrentRoom)
    or nil
  if cur ~= nil and cur ~= screen and isTalentScreenLive(cur, curRoomInst, curRoom)
    and isScreenRankedHigher(self, cur, screen) then
    return
  end
  self.openTalentScreens[seat] = screen
end

local function unregisterOpenTalentScreen(self, screen, hintSeat)
  if type(screen) ~= "table" then return end
  removeTalentScreenFromStack(self, screen)
  if type(self.openTalentScreens) ~= "table" then return end
  local clearedSeats = {}
  if type(hintSeat) == "number" and self.openTalentScreens[hintSeat] == screen then
    self.openTalentScreens[hintSeat] = nil
    clearedSeats[hintSeat] = true
  end
  local stampedSeat = screen._h2tTalentSessionSeat or screen.seat or screen.Seat
  if type(stampedSeat) == "number" and self.openTalentScreens[stampedSeat] == screen then
    self.openTalentScreens[stampedSeat] = nil
    clearedSeats[stampedSeat] = true
  end
  for s, sc in pairs(self.openTalentScreens) do
    if sc == screen then
      self.openTalentScreens[s] = nil
      clearedSeats[s] = true
    end
  end
  for s in pairs(clearedSeats) do
    local surviving = pickHighestTalentScreenForSeat(self, s, screen)
    if surviving ~= nil then
      self.openTalentScreens[s] = surviving
    end
  end
end

local function pickRemainingOpenTalentScreen(self, g, excludeScreen)
  local curRoomInst, curRoom, curMapState = currentRoomContext(self, g)
  if type(self.talentScreenStack) == "table" then
    for i = #self.talentScreenStack, 1, -1 do
      local sc = self.talentScreenStack[i]
      if sc ~= excludeScreen and not isAnyTalentScreenLive(sc, curRoomInst, curRoom, curMapState) then
        table.remove(self.talentScreenStack, i)
        if type(self.openTalentScreens) == "table" then
          for s, osc in pairs(self.openTalentScreens) do
            if osc == sc then self.openTalentScreens[s] = nil end
          end
        end
      end
    end
    local bestStackScreen, bestStackSeat, bestStackRank = nil, nil, -1
    for i = 1, #self.talentScreenStack do
      local sc = self.talentScreenStack[i]
      if sc ~= excludeScreen then
        local rank = getScreenOrderRank(self, sc)
        if bestStackScreen == nil or rank >= bestStackRank then
          bestStackScreen = sc
          bestStackSeat = sc._h2tTalentStackSeat or sc._h2tTalentSessionSeat or sc.seat or sc.Seat
          bestStackRank = rank
        end
      end
    end
    if bestStackScreen ~= nil then
      return bestStackScreen, bestStackSeat
    end
  end
  if type(self.openTalentScreens) ~= "table" then return nil, nil end
  local bestSeat, bestScreen, bestRank = nil, nil, -1
  for s, sc in pairs(self.openTalentScreens) do
    if sc == excludeScreen then
      -- Skip the screen currently closing.
    elseif not isTalentScreenLive(sc, curRoomInst, curRoom, curMapState) then
      self.openTalentScreens[s] = nil
    else
      local rank = getScreenOrderRank(self, sc)
      if bestScreen == nil or rank > bestRank
        or (rank == bestRank and type(s) == "number" and type(bestSeat) == "number" and s < bestSeat) then
        bestSeat, bestScreen, bestRank = s, sc, rank
      end
    end
  end
  return bestScreen, bestSeat
end

local function ensureScreenOrderContains(orderTbl, name)
  if type(orderTbl) ~= "table" or type(name) ~= "string" then return end
  for i = 1, #orderTbl do
    if orderTbl[i] == name then return end
  end
  orderTbl[#orderTbl + 1] = name
end

local function rebuildOrderTable(orderTbl, list)
  if type(orderTbl) ~= "table" then return end
  for i = #orderTbl, 1, -1 do
    orderTbl[i] = nil
  end
  for i = 1, #list do
    orderTbl[i] = list[i].name
  end
end

local function rebuildGameScreenOrder(self, g)
  if type(g) ~= "table" or type(self._screenOrderList) ~= "table" then return end
  rebuildOrderTable(g.ActiveScreenOrder, self._screenOrderList)
  rebuildOrderTable(g.ScreenOrder, self._screenOrderList)
end

local function syncScreenOrderFromGame(self, g)
  if type(g) ~= "table" then return end
  self._screenOrderList = self._screenOrderList or {}
  local orderTbl = type(g.ActiveScreenOrder) == "table" and g.ActiveScreenOrder or nil
  if orderTbl == nil then
    self._screenOrderRef = nil
    return
  end
  if self._screenOrderRef ~= orderTbl then
    self._screenOrderRef = orderTbl
    self._screenOrderList = {}
  end
  local list = self._screenOrderList
  if #orderTbl == 0 then
    if #list > 0 then
      self._screenOrderList = {}
    end
    return
  end
  if #list == 0 then
    local lastIdxByName = {}
    for i = 1, #orderTbl do
      local name = orderTbl[i]
      if type(name) == "string" and name ~= "" then
        lastIdxByName[name] = i
      end
    end
    for i = 1, #orderTbl do
      local name = orderTbl[i]
      if type(name) == "string" and name ~= "" then
        local sc = (lastIdxByName[name] == i and type(g.ActiveScreens) == "table") and g.ActiveScreens[name] or nil
        list[#list + 1] = { screen = sc, name = name }
      end
    end
  end
end

local function recordScreenOpened(self, g, screen)
  if type(screen) ~= "table" or type(screen.Name) ~= "string" or screen.Name == "" then return end
  local curRoomInst, curRoom, curMapState = currentRoomContext(self, g)
  if curRoomInst ~= nil and screen._h2tScreenRoomInst == nil then
    screen._h2tScreenRoomInst = curRoomInst
  end
  if curRoom ~= nil and screen._h2tScreenRoom == nil then
    screen._h2tScreenRoom = curRoom
  end
  if curMapState ~= nil and screen._h2tScreenMapState == nil then
    screen._h2tScreenMapState = curMapState
  end
  self._screenOrderList = self._screenOrderList or {}
  local list = self._screenOrderList
  for i = #list, 1, -1 do
    if list[i].screen == screen then
      table.remove(list, i)
    end
  end
  list[#list + 1] = {
    screen = screen,
    name = screen.Name,
    roomInst = curRoomInst,
    room = curRoom,
    mapState = curMapState,
  }
  rebuildGameScreenOrder(self, g)
end

local function recordScreenClosed(self, g, screen)
  if type(screen) ~= "table" then return false end
  local list = self._screenOrderList
  if type(list) ~= "table" or #list == 0 then return false end
  local removed = false
  for i = #list, 1, -1 do
    if list[i].screen == screen then
      table.remove(list, i)
      removed = true
    end
  end
  if not removed and type(screen.Name) == "string" and screen.Name ~= "" then
    for i = #list, 1, -1 do
      if list[i].screen == nil and list[i].name == screen.Name then
        table.remove(list, i)
        removed = true
        break
      end
    end
  end
  rebuildGameScreenOrder(self, g)
  return removed
end

local function isScreenInOrderList(self, screen)
  local list = self._screenOrderList
  if type(list) ~= "table" or type(screen) ~= "table" then return false end
  for i = #list, 1, -1 do
    if list[i].screen == screen then
      return true
    end
  end
  return false
end

local function getTopScreenOrderEntry(self)
  local list = self._screenOrderList
  if type(list) == "table" and #list > 0 then
    return list[#list]
  end
  return nil
end

local function isScreenTopOfOrder(self, g, screen)
  if type(screen) ~= "table" then return false end
  local topEntry = getTopScreenOrderEntry(self)
  if topEntry ~= nil then
    if topEntry.screen ~= nil then
      return topEntry.screen == screen
    end
    return topEntry.name == screen.Name
  end
  if type(g) == "table" and type(g.GetTopScreen) == "function" then
    local top = g.GetTopScreen()
    if top ~= nil then
      return top == screen
    end
  end
  if type(g) == "table" and type(g.ActiveScreens) == "table" and type(screen.Name) == "string" then
    return g.ActiveScreens[screen.Name] == screen
  end
  return true
end

local function getActualTopScreen(self, g)
  local topEntry = getTopScreenOrderEntry(self)
  if topEntry ~= nil then
    if type(topEntry.screen) == "table" then
      return topEntry.screen
    end
    if type(g) == "table" and type(g.ActiveScreens) == "table" and type(topEntry.name) == "string" then
      return g.ActiveScreens[topEntry.name]
    end
  end
  if type(g) == "table" and type(g.GetTopScreen) == "function" then
    return g.GetTopScreen()
  end
  return nil
end

local function isScreenEntryLive(sc, excludeScreen)
  if type(sc) ~= "table" or sc == excludeScreen then
    return false
  end
  if sc.Closing == true
    or sc._h2tScreenClosedOnce == true
    or sc._h2tTalentScreenClosed == true
    or sc._h2tTalentSessionConsumed == true
    or sc._h2tSpellScreenClosed == true
    or (sc._h2tSpellOfferConsumed == true and sc._h2tSpellLocalAcceptInFlight ~= true) then
    return false
  end
  return true
end

local function isScreenLiveForHudFlag(sc)
  if not isScreenEntryLive(sc, nil) then return false end
  if sc.TraitTrayOpened == true then return false end
  return true
end

local function isSpellScreenClosed(screen)
  return type(screen) ~= "table"
    or screen.Closing == true
    or (screen._h2tSpellOfferConsumed == true and screen._h2tSpellLocalAcceptInFlight ~= true)
    or screen._h2tScreenClosedOnce == true
    or screen._h2tSpellScreenClosed == true
end

local function isSpellOfferSourceUnavailable(screen)
  return isSpellScreenClosed(screen) or screen._h2tSpellOfferConsumed == true
end

local function findSurvivingScreenByName(self, g, screenName, excludeScreen)
  if type(screenName) ~= "string" or screenName == "" then return nil end
  local curRoomInst, curRoom, curMapState = currentRoomContext(self, g)
  local list = self._screenOrderList
  if type(list) == "table" then
    for i = #list, 1, -1 do
      local entry = list[i]
      if type(entry) == "table" and entry.name == screenName then
        local sc = entry.screen
        if isScreenEntryLive(sc, excludeScreen)
          and not isRoomTagStale(
            entry.roomInst or sc._h2tScreenRoomInst,
            entry.room or sc._h2tScreenRoom,
            entry.mapState or sc._h2tScreenMapState,
            curRoomInst, curRoom, curMapState
          ) then
          return sc
        end
      end
    end
  end
  if type(g) == "table" and type(g.ActiveScreens) == "table" then
    local active = g.ActiveScreens[screenName]
    if isScreenEntryLive(active, excludeScreen)
      and not isRoomTagStale(
        active._h2tScreenRoomInst,
        active._h2tScreenRoom,
        active._h2tScreenMapState,
        curRoomInst, curRoom, curMapState
      ) then
      return active
    end
  end
  return nil
end

local function findSurvivingScreenByNameForSeat(self, screenName, seat, excludeScreen)
  if type(screenName) ~= "string" or screenName == "" or type(seat) ~= "number" then return nil end
  local list = self._screenOrderList
  if type(list) ~= "table" then return nil end
  for i = #list, 1, -1 do
    local entry = list[i]
    if type(entry) == "table" and entry.name == screenName and isScreenEntryLive(entry.screen, excludeScreen) then
      local scSeat = entry.screen._h2tScreenOwnerSeat or entry.screen._h2tSpellOfferSeat
        or entry.screen.seat or entry.screen.Seat
      if scSeat == seat then
        return entry.screen
      end
    end
  end
  return nil
end

local function currentSeatHoldsInputBlock(self, name)
  local st = type(self) == "table" and type(self.seatBlock) == "table" and self.seatBlock or nil
  if not st or name == nil then return nil end
  local seat = type(self.SeatBlockSubject) == "function" and self:SeatBlockSubject() or nil
  local k = "input:" .. tostring(name)
  if seat ~= nil and type(st.seats) == "table" and type(st.seats[seat]) == "table" and st.seats[seat][k] then
    return true
  end
  if type(st.all) == "table" and st.all[k] then
    return true
  end
  if type(st.seats) == "table" then
    for s, keys in pairs(st.seats) do
      if s ~= seat and type(keys) == "table" and keys[k] then
        return false
      end
    end
  end
  return nil
end

-- Check whether the currently executing seat still holds a move/control lock for `flag`
-- in SeatBlock. Returns false when the current seat has already released it while another
-- seat still holds it (so a redundant UnfreezePlayerUnit must NOT trigger removeOther).
local function currentSeatHoldsBlock(self, flag)
  local st = type(self) == "table" and type(self.seatBlock) == "table" and self.seatBlock or nil
  if not st or flag == nil then return nil end
  local seat = type(self.SeatBlockSubject) == "function" and self:SeatBlockSubject() or nil
  local moveK = "move:" .. tostring(flag)
  local ctrlSuffix = ":" .. tostring(flag)
  local function hasIn(keys)
    if type(keys) ~= "table" then return false end
    if keys[moveK] then return true end
    for k in pairs(keys) do
      if type(k) == "string" and k:sub(1, 8) == "control:" and k:sub(-#ctrlSuffix) == ctrlSuffix then
        return true
      end
    end
    return false
  end
  if seat ~= nil and hasIn(st.seats and st.seats[seat]) then
    return true
  end
  if hasIn(st.all) then
    return true
  end
  if type(st.seats) == "table" then
    for s, keys in pairs(st.seats) do
      if s ~= seat and hasIn(keys) then
        return false
      end
    end
  end
  return nil
end

-- Re-establish screen-name-keyed cursor and timer locks without touching global
-- foreground gamepad navigation or per-seat FreezePlayerUnit locks.
local function restoreScreenKeyedState(g, candidate, fallbackName)
  if type(g) ~= "table" or type(candidate) ~= "table" then return end
  local scName = (type(candidate.Name) == "string" and candidate.Name ~= "" and candidate.Name) or fallbackName
  if type(scName) ~= "string" or scName == "" then return end
  if type(g.EnableGamepadCursor) == "function" then
    g.EnableGamepadCursor(scName)
  end
  if candidate._h2tSkipBlockTimer ~= true
    and type(g.AddTimerBlock) == "function"
    and type(g.CurrentRun) == "table" then
    g.AddTimerBlock(g.CurrentRun, scName, { MapState = true })
  end
end

local function restoreTalentScreenKeyedState(g, candidate)
  restoreScreenKeyedState(g, candidate, "TalentScreen")
end

-- Re-establish generic retail OnScreenOpened foreground UI/navigation state
-- ONLY when `candidate` is the actual topmost active screen.
local function restoreSurvivingTopScreenUiState(g, candidate, fallbackName)
  if type(g) ~= "table" or type(candidate) ~= "table" then return end
  local scName = (type(candidate.Name) == "string" and candidate.Name ~= "" and candidate.Name) or fallbackName
  if type(scName) == "string" and scName ~= "" and type(g.ZeroMouseTether) == "function" then
    g.ZeroMouseTether(scName)
  end
  if type(g.HideAllUseButtons) == "function" then
    g.HideAllUseButtons()
  end
  if (scName == "SpellScreen" or scName == "UpgradeChoice" or scName == "TalentScreen")
    and type(g.AltAspectRatioFramesShow) == "function" then
    g.AltAspectRatioFramesShow()
  end
  if type(g.SetConfigOption) == "function" then
    g.SetConfigOption({ Name = "ScreenEdgeIndicatorOpacity", Value = 0.0 })
    g.SetConfigOption({ Name = "UseOcclusion", Value = false })
    g.SetConfigOption({ Name = "LuaGCStepSize", Value = 50.0 })
  end
  if type(g.SetGamepadNavigation) == "function" then
    g.SetGamepadNavigation(candidate)
  end
end

-- Re-establish global foreground UI/navigation state ONLY when `candidate` is the actual
-- topmost active screen. Never calls FreezePlayerUnit (per-seat SeatBlock locks for the
-- remaining seat are already intact; calling FreezePlayerUnit here would re-freeze the
-- closing seat in its execution context).
local function restoreForegroundTalentScreenUiState(g, candidate)
  if type(g) ~= "table" or type(candidate) ~= "table" then return end
  local scName = (type(candidate.Name) == "string" and candidate.Name ~= "" and candidate.Name) or "TalentScreen"
  if type(g.ZeroMouseTether) == "function" then
    g.ZeroMouseTether(scName)
  end
  if type(g.HideAllUseButtons) == "function" then
    g.HideAllUseButtons()
  end
  if type(g.HideCombatUI) == "function" then
    g.HideCombatUI(scName)
  end
  if type(g.AltAspectRatioFramesShow) == "function" then
    g.AltAspectRatioFramesShow()
  end
  if type(g.SetConfigOption) == "function" then
    g.SetConfigOption({ Name = "ScreenEdgeIndicatorOpacity", Value = 0.0 })
    g.SetConfigOption({ Name = "UseOcclusion", Value = false })
    g.SetConfigOption({ Name = "LuaGCStepSize", Value = 50.0 })
  end
  if type(g.SetGamepadNavigation) == "function" then
    g.SetGamepadNavigation(candidate)
  end
end

local function restoreForegroundTalentScreen(self, g, closingScreen, prevActive, wasTopScreen)
  if type(g) ~= "table" or type(g.ActiveScreens) ~= "table" then return nil end
  local load = currentLoad(self, g)
  local curRoomInst = load and load.id or nil
  local curRoom = (load and load.room)
    or (type(g.CurrentRun) == "table" and g.CurrentRun.CurrentRoom)
    or nil
  local candidate = nil
  if type(prevActive) == "table" and prevActive ~= closingScreen
    and isAnyTalentScreenLive(prevActive, curRoomInst, curRoom) then
    candidate = prevActive
  end
  if candidate == nil then
    candidate = pickRemainingOpenTalentScreen(self, g, closingScreen)
  end
  local actualTop = getActualTopScreen(self, g)
  if candidate ~= nil then
    g.ActiveScreens.TalentScreen = candidate
    local scName = (type(candidate.Name) == "string" and candidate.Name ~= "" and candidate.Name) or "TalentScreen"
    if not isScreenInOrderList(self, candidate) then
      ensureScreenOrderContains(g.ActiveScreenOrder, scName)
      ensureScreenOrderContains(g.ScreenOrder, scName)
    end
    restoreTalentScreenKeyedState(g, candidate)
    local retailTop = type(g.GetTopScreen) == "function" and g.GetTopScreen() or nil
    local isCandidateTop = (actualTop == nil or actualTop == candidate)
      and (retailTop == nil or retailTop == candidate)
    if isCandidateTop then
      restoreForegroundTalentScreenUiState(g, candidate)
    elseif wasTopScreen == true and type(actualTop) == "table" and type(g.SetGamepadNavigation) == "function" then
      g.SetGamepadNavigation(actualTop)
    end
  elseif wasTopScreen == true and type(actualTop) == "table" and type(g.SetGamepadNavigation) == "function" then
    g.SetGamepadNavigation(actualTop)
  end
  return candidate
end

local function findLiveTalentScreenForHero(self, g, hero, seat, excludeScreen)
  if type(self.talentScreenStack) ~= "table" then return nil, nil, nil end
  local load = type(g) == "table" and currentLoad(self, g) or nil
  local curRoomInst = load and load.id or nil
  local curRoom = (load and load.room)
    or (type(g) == "table" and type(g.CurrentRun) == "table" and g.CurrentRun.CurrentRoom)
    or nil
  for i = #self.talentScreenStack, 1, -1 do
    local sc = self.talentScreenStack[i]
    if sc ~= excludeScreen then
      if not isAnyTalentScreenLive(sc, curRoomInst, curRoom) then
        table.remove(self.talentScreenStack, i)
      else
        local scHero = sc._h2tTalentHero
        local scSeat = sc._h2tTalentStackSeat or sc._h2tTalentSessionSeat or sc.seat or sc.Seat
        if (hero ~= nil and scHero == hero) or (type(seat) == "number" and scSeat == seat) then
          return sc, scHero or hero, scSeat or seat
        end
      end
    end
  end
  return nil, nil, nil
end

-- Re-apply retail TalentScreenLogic.lua:9-11 hero protections when an older or
-- concurrent TalentScreen close clears shared "TalentScreen" flags on a hero
-- that still owns another live TalentScreen (or in-flight OpenTalentScreen).
local function applyTalentHeroProtections(g, hero, screenName)
  if type(g) ~= "table" or type(hero) ~= "table" then return end
  local flag = (type(screenName) == "string" and screenName ~= "" and screenName) or "TalentScreen"
  hero.UntargetableFlags = hero.UntargetableFlags or {}
  hero.UntargetableFlags[flag] = true
  if type(g.SetPlayerInvulnerable) == "function" then
    g.SetPlayerInvulnerable(flag)
  else
    hero.InvulnerableFlags = hero.InvulnerableFlags or {}
    hero.InvulnerableFlags[flag] = true
  end
  if type(g.AddPlayerImmuneToForce) == "function" then
    g.AddPlayerImmuneToForce(flag)
  else
    hero.ImmuneToForceFlags = hero.ImmuneToForceFlags or {}
    hero.ImmuneToForceFlags[flag] = true
  end
  if type(hero.InvulnerableFlags) == "table" then
    hero.InvulnerableFlags[flag] = true
  end
  if type(hero.ImmuneToForceFlags) == "table" then
    hero.ImmuneToForceFlags[flag] = true
  end
end

local function resolveTalentScreenOwnerSeatAndHero(self, g, screen)
  if type(screen) ~= "table" then return nil, nil end
  local run = type(g) == "table" and type(g.CurrentRun) == "table" and g.CurrentRun or nil
  local seat = screen._h2tTalentStackSeat or screen._h2tTalentSessionSeat
    or screen.seat or screen.Seat
  local hero = screen._h2tTalentHero
  if type(seat) ~= "number" and type(hero) == "table" and type(self.SeatOfHero) == "function" then
    seat = self:SeatOfHero(hero)
  end
  if type(seat) ~= "number" then
    seat = currentSeatForScreenHook(self, g)
  end
  if type(hero) ~= "table" then
    if type(seat) == "number" and type(self.SeatHero) == "function" then
      hero = self:SeatHero(seat)
    end
    if type(hero) ~= "table" and run and type(run.Hero) == "table" then
      local runSeat = type(self.SeatOfHero) == "function" and self:SeatOfHero(run.Hero) or nil
      if seat == nil or runSeat == nil or runSeat == seat then
        hero = run.Hero
      end
    end
  end
  return seat, hero
end

local function hasOtherLiveTalentScreenForSeat(self, g, screen, seat, hero)
  if seat == nil and hero == nil then
    seat, hero = resolveTalentScreenOwnerSeatAndHero(self, g, screen)
  end
  local liveScreen, targetHero, targetSeat = findLiveTalentScreenForHero(self, g, hero, seat, screen)
  if liveScreen ~= nil then
    return true, liveScreen, targetSeat or seat, targetHero or hero
  end
  return false, nil, nil, nil
end

-- Re-apply FreezePlayerUnit ONLY inside the surviving screen's OWN seat context when
-- the SAME seat still owns another live TalentScreen (e.g. ReadOnly inspection + paid drop).
-- Never freezes a different seat.
local function restoreSameSeatTalentFreezeIfLive(self, g, closingScreen)
  if type(g) ~= "table" or type(g.FreezePlayerUnit) ~= "function" or type(closingScreen) ~= "table" then
    return false
  end
  local ownerSeat, ownerHero = resolveTalentScreenOwnerSeatAndHero(self, g, closingScreen)
  local hasOther, liveScreen, targetSeat = hasOtherLiveTalentScreenForSeat(self, g, closingScreen, ownerSeat, ownerHero)
  if not hasOther or type(liveScreen) ~= "table" then
    return false
  end
  local freezeSeat = type(targetSeat) == "number" and targetSeat or ownerSeat
  if type(freezeSeat) ~= "number" then
    return false
  end
  local scName = (type(liveScreen.Name) == "string" and liveScreen.Name ~= "" and liveScreen.Name) or "TalentScreen"
  runInSeat(self, freezeSeat, function()
    g.FreezePlayerUnit(scName, liveScreen.FreezePlayerArgs)
  end)
  return true
end

local function resolveSpellScreenOwnerSeatAndHero(self, g, screen)
  if type(screen) ~= "table" then return nil, nil end
  local run = type(g) == "table" and type(g.CurrentRun) == "table" and g.CurrentRun or nil
  local seat = screen._h2tSpellOfferSeat or screen._h2tScreenOwnerSeat
    or screen.seat or screen.Seat
  local hero = screen._h2tSpellHero
  if type(seat) ~= "number" and type(hero) == "table" and type(self.SeatOfHero) == "function" then
    seat = self:SeatOfHero(hero)
  end
  if type(seat) ~= "number" then
    seat = currentSeatForScreenHook(self, g)
  end
  if type(hero) ~= "table" then
    if type(seat) == "number" and type(self.SeatHero) == "function" then
      hero = self:SeatHero(seat)
    end
    if type(hero) ~= "table" and run and type(run.Hero) == "table" then
      local runSeat = type(self.SeatOfHero) == "function" and self:SeatOfHero(run.Hero) or nil
      if seat == nil or runSeat == nil or runSeat == seat then
        hero = run.Hero
      end
    end
  end
  return seat, hero
end

local function findLiveSpellScreenForHero(self, g, hero, seat, excludeScreen)
  local curRoomInst, curRoom, curMapState = currentRoomContext(self, g)
  local list = self._screenOrderList
  if type(list) == "table" then
    for i = #list, 1, -1 do
      local entry = list[i]
      if type(entry) == "table" and entry.name == "SpellScreen"
        and isScreenEntryLive(entry.screen, excludeScreen) then
        local sc = entry.screen
        if not isRoomTagStale(
          entry.roomInst or sc._h2tScreenRoomInst,
          entry.room or sc._h2tScreenRoom,
          entry.mapState or sc._h2tScreenMapState,
          curRoomInst, curRoom, curMapState
        ) then
          local scHero = sc._h2tSpellHero
          local scSeat = sc._h2tSpellOfferSeat or sc._h2tScreenOwnerSeat or sc.seat or sc.Seat
          if (hero ~= nil and scHero == hero) or (type(seat) == "number" and scSeat == seat) then
            return sc, scHero or hero, scSeat or seat
          end
        end
      end
    end
  end
  if type(g) == "table" and type(g.ActiveScreens) == "table" then
    local active = g.ActiveScreens.SpellScreen
    if isScreenEntryLive(active, excludeScreen)
      and not isRoomTagStale(
        active._h2tScreenRoomInst,
        active._h2tScreenRoom,
        active._h2tScreenMapState,
        curRoomInst, curRoom, curMapState
      ) then
      local scHero = active._h2tSpellHero
      local scSeat = active._h2tSpellOfferSeat or active._h2tScreenOwnerSeat or active.seat or active.Seat
      if (hero ~= nil and scHero == hero) or (type(seat) == "number" and scSeat == seat) then
        return active, scHero or hero, scSeat or seat
      end
    end
  end
  return nil, nil, nil
end

local function hasOtherLiveSpellScreenForSeat(self, g, screen, seat, hero)
  if seat == nil and hero == nil then
    seat, hero = resolveSpellScreenOwnerSeatAndHero(self, g, screen)
  end
  local liveScreen, targetHero, targetSeat = findLiveSpellScreenForHero(self, g, hero, seat, screen)
  if liveScreen ~= nil then
    return true, liveScreen, targetSeat or seat, targetHero or hero
  end
  return false, nil, nil, nil
end

local function applySpellHeroProtections(g, hero, screenName)
  if type(g) ~= "table" or type(hero) ~= "table" then return end
  local flag = (type(screenName) == "string" and screenName ~= "" and screenName) or "SpellScreen"
  hero.UntargetableFlags = hero.UntargetableFlags or {}
  hero.UntargetableFlags[flag] = true
  if type(g.SetPlayerInvulnerable) == "function" then
    g.SetPlayerInvulnerable(flag)
  else
    hero.InvulnerableFlags = hero.InvulnerableFlags or {}
    hero.InvulnerableFlags[flag] = true
  end
  if type(g.AddPlayerImmuneToForce) == "function" then
    g.AddPlayerImmuneToForce(flag)
  else
    hero.ImmuneToForceFlags = hero.ImmuneToForceFlags or {}
    hero.ImmuneToForceFlags[flag] = true
  end
  if type(hero.InvulnerableFlags) == "table" then
    hero.InvulnerableFlags[flag] = true
  end
  if type(hero.ImmuneToForceFlags) == "table" then
    hero.ImmuneToForceFlags[flag] = true
  end
end

local function restoreSameSeatSpellProtectionsIfLive(self, g, closingScreen)
  if type(g) ~= "table" or type(closingScreen) ~= "table" then return false end
  local run = type(g.CurrentRun) == "table" and g.CurrentRun or nil
  local ownerSeat, ownerHero = resolveSpellScreenOwnerSeatAndHero(self, g, closingScreen)
  local hasOther, liveScreen, targetSeat, targetHero = hasOtherLiveSpellScreenForSeat(self, g, closingScreen, ownerSeat, ownerHero)
  if not hasOther or type(liveScreen) ~= "table" or type(targetHero) ~= "table" then
    return false
  end
  local flagName = (type(liveScreen.Name) == "string" and liveScreen.Name ~= "" and liveScreen.Name) or "SpellScreen"
  local protSeat = type(targetSeat) == "number" and targetSeat or ownerSeat
  if run and run.Hero == targetHero then
    applySpellHeroProtections(g, targetHero, flagName)
  elseif type(protSeat) == "number" then
    runInSeat(self, protSeat, function()
      applySpellHeroProtections(g, targetHero, flagName)
    end)
  else
    return false
  end
  return true
end

local function restoreSameSeatSpellFreezeIfLive(self, g, closingScreen)
  if type(g) ~= "table" or type(g.FreezePlayerUnit) ~= "function" or type(closingScreen) ~= "table" then
    return false
  end
  local ownerSeat, ownerHero = resolveSpellScreenOwnerSeatAndHero(self, g, closingScreen)
  local hasOther, liveScreen, targetSeat = hasOtherLiveSpellScreenForSeat(self, g, closingScreen, ownerSeat, ownerHero)
  if not hasOther or type(liveScreen) ~= "table" then
    return false
  end
  local freezeSeat = type(targetSeat) == "number" and targetSeat or ownerSeat
  if type(freezeSeat) ~= "number" then
    return false
  end
  local scName = (type(liveScreen.Name) == "string" and liveScreen.Name ~= "" and liveScreen.Name) or "SpellScreen"
  runInSeat(self, freezeSeat, function()
    g.FreezePlayerUnit(scName, liveScreen.FreezePlayerArgs)
  end)
  return true
end

local function hasSurvivingLiveScreenForHudFlag(self, g, flag)
  if type(flag) ~= "string" or flag == "" then return false end
  if flag == "TalentScreen" then
    local rem = pickRemainingOpenTalentScreen(self, g, nil)
    if rem ~= nil and isScreenLiveForHudFlag(rem) then
      return true
    end
  end
  if type(self._openerHudHolders) == "table" and type(self._openerHudHolders[flag]) == "table" then
    local curRoomInst, curRoom, curMapState = currentRoomContext(self, g)
    for tr in pairs(self._openerHudHolders[flag]) do
      if type(tr) == "table" and tr.kind == "talent" and tr.screen == nil
        and type(self._inFlightOpeners) == "table" and self._inFlightOpeners[tr] == true
        and not isInFlightEntryStale(tr, curRoomInst, curRoom, curMapState)
        and (type(tr.co) ~= "thread" or coroutine.status(tr.co) ~= "dead") then
        return true
      end
    end
  end
  local list = self._screenOrderList
  if type(list) == "table" then
    for i = #list, 1, -1 do
      local entry = list[i]
      if type(entry) == "table" and entry.name == flag and isScreenLiveForHudFlag(entry.screen) then
        return true
      end
    end
  end
  if type(g) == "table" and type(g.ActiveScreens) == "table" then
    local active = g.ActiveScreens[flag]
    if isScreenLiveForHudFlag(active) then
      return true
    end
  end
  return false
end

local function restoreHeroTalentProtectionsIfLive(self, g, closingScreen)
  if type(g) ~= "table" or type(closingScreen) ~= "table" then return false end
  local run = type(g.CurrentRun) == "table" and g.CurrentRun or nil
  local seat, hero = resolveTalentScreenOwnerSeatAndHero(self, g, closingScreen)
  local liveScreen, targetHero, targetSeat = findLiveTalentScreenForHero(self, g, hero, seat, closingScreen)
  local flagName = nil
  if liveScreen ~= nil then
    flagName = (type(liveScreen.Name) == "string" and liveScreen.Name ~= "" and liveScreen.Name) or "TalentScreen"
  elseif type(seat) == "number" and type(self.seatTalentSessions) == "table" then
    local sess = self.seatTalentSessions[seat]
    if type(sess) == "table" and sess.openedInCall == true and sess.closed ~= true
      and sess.source ~= closingScreen then
      flagName = "TalentScreen"
      targetSeat = seat
      targetHero = hero or (type(self.SeatHero) == "function" and self:SeatHero(seat)) or nil
    end
  end
  if flagName == nil and type(self._openerProtHolders) == "table"
    and type(self._openerProtHolders.talent) == "table" then
    local sKey = type(seat) == "number" and seat or "__global__"
    local holders = self._openerProtHolders.talent[sKey]
    if type(holders) == "table" then
      local curRoomInst, curRoom, curMapState = currentRoomContext(self, g)
      for tr in pairs(holders) do
        if type(tr) == "table" and tr.screen == nil
          and type(self._inFlightOpeners) == "table" and self._inFlightOpeners[tr] == true
          and not isInFlightEntryStale(tr, curRoomInst, curRoom, curMapState)
          and (type(tr.co) ~= "thread" or coroutine.status(tr.co) ~= "dead") then
          flagName = "TalentScreen"
          targetSeat = seat
          targetHero = hero or (type(seat) == "number" and type(self.SeatHero) == "function" and self:SeatHero(seat))
            or (run and type(run.Hero) == "table" and run.Hero) or nil
          break
        end
      end
    end
  end
  if flagName == nil or type(targetHero) ~= "table" then
    return false
  end
  if run and run.Hero == targetHero then
    applyTalentHeroProtections(g, targetHero, flagName)
  elseif type(targetSeat) == "number" then
    runInSeat(self, targetSeat, function()
      applyTalentHeroProtections(g, targetHero, flagName)
    end)
  else
    applyTalentHeroProtections(g, targetHero, flagName)
  end
  return true
end

local function isCurrentCoRoomStale(self, g)
  local co = coroutine.running()
  local coStart = co ~= nil and type(self._coStartRoom) == "table" and self._coStartRoom[co] or nil
  if type(coStart) ~= "table" then return false end
  local curRoomInst, curRoom, curMapState = currentRoomContext(self, g)
  return isRoomTagStale(coStart.roomInst, coStart.room, coStart.mapState, curRoomInst, curRoom, curMapState)
end

local STALE_ROOM_ABORT = {}
local releaseUnhookedWeaponKitBlocks
local cleanupUnhookedBlockClaim
local isUnhookedClaimLive
local seatHasOtherLiveUnhookedClaim
local seatHasOtherLiveBlockOwner
local restoreWeaponShopPurchaseRollback
local cleanupCancelledWeaponShopPurchase

local function abortIfStaleRoomCo(self, g)
  local co = coroutine.running()
  if co ~= nil and type(self._coAbortable) == "table" and self._coAbortable[co] == true
    and isCurrentCoRoomStale(self, g) then
    if type(self._coUnhookedWeaponKit) == "table" and self._coUnhookedWeaponKit[co] ~= nil then
      local rec = self._coUnhookedWeaponKit[co]
      self._coUnhookedWeaponKit[co] = nil
      self._coAbortable[co] = false
      cleanupUnhookedBlockClaim(self, g, rec)
      self._coAbortable[co] = true
    end
    error(STALE_ROOM_ABORT, 0)
  end
end

local hasInFlightLocalSpellAccept
local hasInFlightLocalSpellAcceptForSeat
local restoreInterruptedWeaponAspect

local function seatHoldsInputBlockForRelease(self, name)
  return currentSeatHoldsInputBlock(self, name) ~= false
end

local function seatHoldsMoveBlockForRelease(self, flag)
  return currentSeatHoldsBlock(self, flag) ~= false
end

local GLOBAL_HOLDER_KEY = "__global__"

local function pickupHolderSeatKey(self, seat)
  if type(self.seatBlock) == "table" and type(seat) == "number" then
    return seat
  end
  return GLOBAL_HOLDER_KEY
end

local function protHolderSeatKey(seat)
  if type(seat) == "number" then
    return seat
  end
  return GLOBAL_HOLDER_KEY
end

local function isOpenerHolderLive(self, tr, curRoomInst, curRoom, curMapState)
  if type(tr) ~= "table" then return false end
  local inFlight = (type(self._inFlightOpeners) == "table" and self._inFlightOpeners[tr] == true)
    or (type(self._inFlightPickupPresentations) == "table" and self._inFlightPickupPresentations[tr] == true)
    or (type(self._inFlightLootPickups) == "table" and self._inFlightLootPickups[tr] == true)
    or (type(self._inFlightUseLoots) == "table" and self._inFlightUseLoots[tr] == true)
    or (type(self._inFlightInteractAnims) == "table" and self._inFlightInteractAnims[tr] == true)
    or (type(self._inFlightWeaponKitPickups) == "table" and self._inFlightWeaponKitPickups[tr] == true)
    or (type(self._inFlightWeaponShopHolders) == "table" and self._inFlightWeaponShopHolders[tr] == true)
  if not inFlight then
    return false
  end
  if isInFlightEntryStale(tr, curRoomInst, curRoom, curMapState) then
    return false
  end
  if tr.kind == "interact_anim" then
    if tr.done == true then
      return false
    end
    if type(tr.removerCo) == "thread" then
      if coroutine.status(tr.removerCo) == "dead" then
        return false
      end
    elseif type(tr.ownerCo) == "thread" then
      if coroutine.status(tr.ownerCo) == "dead" then
        return false
      end
    end
  end
  if type(tr.co) == "thread" and coroutine.status(tr.co) == "dead" then
    return false
  end
  return true
end

local function pruneOpenerHolderSet(self, holders, curRoomInst, curRoom, curMapState)
  if type(holders) ~= "table" then return false, false end
  local prunedAny = false
  for tr in pairs(holders) do
    if not isOpenerHolderLive(self, tr, curRoomInst, curRoom, curMapState) then
      holders[tr] = nil
      if type(tr) == "table" and tr.kind == "interact_anim" and type(self._inFlightInteractAnims) == "table" then
        self._inFlightInteractAnims[tr] = nil
        tr.done = true
      elseif type(tr) == "table" and tr.kind == "pickup_weapon_kit" and type(self._inFlightWeaponKitPickups) == "table" then
        self._inFlightWeaponKitPickups[tr] = nil
        local g = type(rom) == "table" and rom.game or nil
        restoreInterruptedWeaponAspect(self, g, tr)
      elseif type(tr) == "table" and tr.kind == "weapon_shop_purchase" and type(self._inFlightWeaponShopHolders) == "table" then
        self._inFlightWeaponShopHolders[tr] = nil
        local g = type(rom) == "table" and rom.game or nil
        restoreWeaponShopPurchaseRollback(self, g, tr)
      end
      prunedAny = true
    end
  end
  return next(holders) ~= nil, prunedAny
end

local function snapshotOpenerPreState(self, g, kind, seat, isReadOnly, spellItem)
  local run = type(g) == "table" and type(g.CurrentRun) == "table" and g.CurrentRun or nil
  local curRoomInst, curRoom, curMapState = currentRoomContext(self, g)
  local addedExtra = 0
  if kind == "talent" and not isReadOnly and type(spellItem) == "table" and spellItem.AddTalentPoints then
    local rawAdd = tonumber(spellItem.AddTalentPoints)
    if type(rawAdd) == "number" and rawAdd > 1 then
      addedExtra = math.floor(rawAdd - 1)
    end
  end
  local snap = {
    kind = kind,
    seat = seat,
    readOnly = isReadOnly == true,
    spellItem = spellItem,
    addedExtra = addedExtra,
    session = nil,
    screen = nil,
    co = coroutine.running(),
    roomInst = curRoomInst,
    room = curRoom,
    mapState = curMapState,
    pickupSeatKey = nil,
    protSeatKey = nil,
    hudScreenName = (kind == "talent") and "TalentScreen" or "SpellScreen",
    pickupWaitDone = false,
    timerWaitDone = false,
    startRun = run,
    hadNumTalentPoints = false,
    prevNumTalentPoints = nil,
    prevInvestedTalentPoints = 0,
  }
  local function readPointsState()
    local seatRun = type(g) == "table" and type(g.CurrentRun) == "table" and g.CurrentRun or run
    if seatRun ~= nil then
      snap.startRun = seatRun
    end
    if kind == "talent" and seatRun ~= nil then
      if type(seatRun.NumTalentPoints) == "number" then
        snap.hadNumTalentPoints = true
        snap.prevNumTalentPoints = seatRun.NumTalentPoints
      end
      snap.prevInvestedTalentPoints = tonumber(seatRun.InvestedTalentPoints) or 0
    end
  end
  if type(seat) == "number" and type(g) == "table" then
    runInSeat(self, seat, readPointsState)
  else
    readPointsState()
  end
  return snap
end

local function registerOpenerPickupHolder(self, g, tracker)
  if type(tracker) ~= "table" or tracker.spellItem == nil then return end
  local seat = tracker.seat
  local curRoomInst, curRoom, curMapState = currentRoomContext(self, g)
  local pKey = pickupHolderSeatKey(self, seat)
  self._openerPickupHoldersBySeat = self._openerPickupHoldersBySeat or {}
  self._openerPickupExternalBySeat = self._openerPickupExternalBySeat or {}
  self._openerPickupDeferredReleaseBySeat = self._openerPickupDeferredReleaseBySeat or {}
  local currentlyHeld = false
  local function readPickup()
    currentlyHeld = currentSeatHoldsInputBlock(self, "LootPickupFunction") == true
  end
  if type(seat) == "number" and type(g) == "table" then
    runInSeat(self, seat, readPickup)
  else
    readPickup()
  end
  local pHolders = self._openerPickupHoldersBySeat[pKey]
  local hasLive = type(pHolders) == "table" and pruneOpenerHolderSet(self, pHolders, curRoomInst, curRoom, curMapState)
  if not currentlyHeld then
    -- If SeatBlock does not currently hold LootPickupFunction, no prior opener holds it
    -- (e.g. a sibling opener took the PlayTextLines branch); start a fresh 0->1 ownership epoch.
    pHolders = {}
    self._openerPickupHoldersBySeat[pKey] = pHolders
    self._openerPickupExternalBySeat[pKey] = false
    self._openerPickupDeferredReleaseBySeat[pKey] = nil
  elseif not hasLive then
    pHolders = {}
    self._openerPickupHoldersBySeat[pKey] = pHolders
    self._openerPickupExternalBySeat[pKey] = true
    self._openerPickupDeferredReleaseBySeat[pKey] = nil
  end
  pHolders[tracker] = true
  tracker.pickupSeatKey = pKey
end

local function registerOpenerTimerHolder(self, g, tracker)
  if type(tracker) ~= "table" or tracker.kind ~= "talent" or tracker.spellItem == nil then return end
  local seat = tracker.seat
  local curRoomInst, curRoom, curMapState = currentRoomContext(self, g)
  local run = type(g) == "table" and type(g.CurrentRun) == "table" and g.CurrentRun or nil
  local mapState = type(g) == "table" and type(g.MapState) == "table" and g.MapState or nil
  self._openerTimerHolders = self._openerTimerHolders or {}
  if not pruneOpenerHolderSet(self, self._openerTimerHolders, curRoomInst, curRoom, curMapState) then
    local extTimer = false
    local function readTimer()
      local seatRun = type(g) == "table" and type(g.CurrentRun) == "table" and g.CurrentRun or run
      local runBlock = seatRun ~= nil and type(seatRun.BlockTimerFlags) == "table"
        and seatRun.BlockTimerFlags.OpenTalentScreen == true
      local mapBlock = mapState ~= nil and type(mapState.BlockTimerFlags) == "table"
        and mapState.BlockTimerFlags.OpenTalentScreen == true
      extTimer = runBlock or mapBlock
    end
    if type(seat) == "number" and type(g) == "table" then
      runInSeat(self, seat, readTimer)
    else
      readTimer()
    end
    self._openerTimerExternal = extTimer
    self._openerTimerDeferredRelease = nil
  end
  self._openerTimerHolders[tracker] = true
end

local function registerHandleLootTimerHolder(self, g, holder)
  if type(holder) ~= "table" then return end
  local seat = holder.seat
  local curRoomInst, curRoom, curMapState = currentRoomContext(self, g)
  local run = (type(holder.startRun) == "table" and holder.startRun)
    or (type(g) == "table" and type(g.CurrentRun) == "table" and g.CurrentRun)
    or nil
  local mapState = type(g) == "table" and type(g.MapState) == "table" and g.MapState or nil
  self._handleLootTimerHolders = self._handleLootTimerHolders or {}
  if self._handleLootTimerHolders[holder] == true then
    return
  end
  if not pruneOpenerHolderSet(self, self._handleLootTimerHolders, curRoomInst, curRoom, curMapState) then
    local extTimer = false
    local function readTimer()
      local seatRun = (type(g) == "table" and type(g.CurrentRun) == "table" and g.CurrentRun) or run
      local runBlock = seatRun ~= nil and type(seatRun.BlockTimerFlags) == "table"
        and seatRun.BlockTimerFlags.HandleLootPickup == true
      local mapBlock = mapState ~= nil and type(mapState.BlockTimerFlags) == "table"
        and mapState.BlockTimerFlags.HandleLootPickup == true
      extTimer = runBlock or mapBlock
    end
    if type(seat) == "number" and type(g) == "table" then
      runInSeat(self, seat, readTimer)
    else
      readTimer()
    end
    self._handleLootTimerExternal = extTimer
    self._handleLootTimerDeferredRelease = nil
  end
  self._handleLootTimerHolders[holder] = true
end

local function registerOpenerHolders(self, g, tracker)
  if type(tracker) ~= "table" then return end
  registerOpenerPickupHolder(self, g, tracker)
  local seat = tracker.seat
  local screenName = tracker.hudScreenName or ((tracker.kind == "talent") and "TalentScreen" or "SpellScreen")
  local curRoomInst, curRoom, curMapState = currentRoomContext(self, g)
  local run = type(g) == "table" and type(g.CurrentRun) == "table" and g.CurrentRun or nil
  local mapState = type(g) == "table" and type(g.MapState) == "table" and g.MapState or nil

  local sKey = protHolderSeatKey(seat)
  self._openerProtHolders = self._openerProtHolders or {}
  self._openerProtExternal = self._openerProtExternal or {}
  self._openerProtHolders[tracker.kind] = self._openerProtHolders[tracker.kind] or {}
  self._openerProtExternal[tracker.kind] = self._openerProtExternal[tracker.kind] or {}
  local protHolders = self._openerProtHolders[tracker.kind][sKey]
  if type(protHolders) ~= "table" or not pruneOpenerHolderSet(self, protHolders, curRoomInst, curRoom, curMapState) then
    local extProt = { freeze = false, untargetable = false, invuln = false, immuneForce = false }
    local function readProt()
      local seatRun = type(g) == "table" and type(g.CurrentRun) == "table" and g.CurrentRun or run
      extProt.freeze = currentSeatHoldsBlock(self, screenName) == true
      local hero = (type(seat) == "number" and type(self.SeatHero) == "function" and self:SeatHero(seat))
        or (seatRun and type(seatRun.Hero) == "table" and seatRun.Hero)
        or nil
      if type(hero) == "table" then
        extProt.untargetable = type(hero.UntargetableFlags) == "table" and hero.UntargetableFlags[screenName] == true
        extProt.invuln = type(hero.InvulnerableFlags) == "table" and hero.InvulnerableFlags[screenName] == true
        extProt.immuneForce = type(hero.ImmuneToForceFlags) == "table" and hero.ImmuneToForceFlags[screenName] == true
      end
    end
    if type(seat) == "number" and type(g) == "table" then
      runInSeat(self, seat, readProt)
    else
      readProt()
    end
    self._openerProtExternal[tracker.kind][sKey] = extProt
    protHolders = {}
    self._openerProtHolders[tracker.kind][sKey] = protHolders
  end
  protHolders[tracker] = true
  tracker.protSeatKey = sKey

  self._openerHudHolders = self._openerHudHolders or {}
  self._openerHudExternal = self._openerHudExternal or {}
  local hudHolders = self._openerHudHolders[screenName]
  if type(hudHolders) ~= "table" or not pruneOpenerHolderSet(self, hudHolders, curRoomInst, curRoom, curMapState) then
    local extHud = (mapState ~= nil and type(mapState.CombatUIHide) == "table"
      and mapState.CombatUIHide[screenName] == true) or false
    self._openerHudExternal[screenName] = extHud
    hudHolders = {}
    self._openerHudHolders[screenName] = hudHolders
  end
  hudHolders[tracker] = true
  tracker.hudScreenName = screenName
end

local function releaseOpenerPickupAndTimerBlocks(self, g, tracker, shouldUnwind)
  if type(tracker) ~= "table" then return end
  local doUnwindFlag = shouldUnwind ~= false
  local seat = tracker.seat
  local curRoomInst, curRoom, curMapState = currentRoomContext(self, g)

  local releasePickup = false
  local pKey = tracker.pickupSeatKey or pickupHolderSeatKey(self, seat)
  if type(self._openerPickupHoldersBySeat) == "table" then
    local pHolders = self._openerPickupHoldersBySeat[pKey]
    if type(pHolders) == "table" then
      local wasHolder = pHolders[tracker] == true
      pHolders[tracker] = nil
      local hasRemaining, prunedAny = pruneOpenerHolderSet(self, pHolders, curRoomInst, curRoom, curMapState)
      if not hasRemaining then
        local extPickup = type(self._openerPickupExternalBySeat) == "table"
          and self._openerPickupExternalBySeat[pKey] == true or false
        local hadDeferred = type(self._openerPickupDeferredReleaseBySeat) == "table"
          and self._openerPickupDeferredReleaseBySeat[pKey] == true or false
        self._openerPickupHoldersBySeat[pKey] = nil
        if type(self._openerPickupExternalBySeat) == "table" then
          self._openerPickupExternalBySeat[pKey] = nil
        end
        if type(self._openerPickupDeferredReleaseBySeat) == "table" then
          self._openerPickupDeferredReleaseBySeat[pKey] = nil
        end
        if not extPickup and ((wasHolder and (doUnwindFlag or hadDeferred)) or prunedAny) then
          releasePickup = true
        end
      end
    end
  end

  local releaseTimer = false
  if tracker.kind == "talent" and type(self._openerTimerHolders) == "table" then
    local wasHolder = self._openerTimerHolders[tracker] == true
    self._openerTimerHolders[tracker] = nil
    local hasRemaining, prunedAny = pruneOpenerHolderSet(self, self._openerTimerHolders, curRoomInst, curRoom, curMapState)
    if not hasRemaining then
      local extTimer = self._openerTimerExternal == true
      local hadDeferredTimer = self._openerTimerDeferredRelease == true
      self._openerTimerExternal = nil
      self._openerTimerDeferredRelease = nil
      if not extTimer and ((wasHolder and (doUnwindFlag or hadDeferredTimer)) or prunedAny) then
        releaseTimer = true
      end
    end
  end

  if (not releasePickup and not releaseTimer) or type(g) ~= "table" then
    return
  end

  local function doRelease()
    if releasePickup and type(g.RemoveInputBlock) == "function"
      and seatHoldsInputBlockForRelease(self, "LootPickupFunction") then
      g.RemoveInputBlock({ Name = "LootPickupFunction" })
    end
    if releaseTimer then
      if tracker.startRun == nil or g.CurrentRun == tracker.startRun then
        if type(g.RemoveTimerBlock) == "function" and type(g.CurrentRun) == "table" then
          g.RemoveTimerBlock(g.CurrentRun, "OpenTalentScreen")
        end
        if type(g.CurrentRun) == "table" and type(g.CurrentRun.BlockTimerFlags) == "table" then
          g.CurrentRun.BlockTimerFlags.OpenTalentScreen = nil
        end
      end
      if type(g.MapState) == "table" and type(g.MapState.BlockTimerFlags) == "table" then
        g.MapState.BlockTimerFlags.OpenTalentScreen = nil
      end
    end
  end
  if type(seat) == "number" then
    runInSeat(self, seat, doRelease)
  else
    doRelease()
  end
end

local function releaseHandleLootTimerBlock(self, g, holder, shouldUnwind)
  if type(holder) ~= "table" then return end
  local doUnwindFlag = shouldUnwind ~= false
  local seat = holder.seat
  local curRoomInst, curRoom, curMapState = currentRoomContext(self, g)

  local releaseTimer = false
  if type(self._handleLootTimerHolders) == "table" then
    local wasHolder = self._handleLootTimerHolders[holder] == true
    self._handleLootTimerHolders[holder] = nil
    local hasRemaining, prunedAny = pruneOpenerHolderSet(self, self._handleLootTimerHolders, curRoomInst, curRoom, curMapState)
    if not hasRemaining then
      local extTimer = self._handleLootTimerExternal == true
      local hadDeferredTimer = self._handleLootTimerDeferredRelease == true
      self._handleLootTimerExternal = nil
      self._handleLootTimerDeferredRelease = nil
      if not extTimer and ((wasHolder and (doUnwindFlag or hadDeferredTimer)) or prunedAny) then
        releaseTimer = true
      end
    end
  end

  if not releaseTimer or type(g) ~= "table" then
    return
  end

  local function doRelease()
    if holder.startRun == nil or g.CurrentRun == holder.startRun then
      if type(g.RemoveTimerBlock) == "function" and type(g.CurrentRun) == "table" then
        g.RemoveTimerBlock(g.CurrentRun, "HandleLootPickup")
      end
      if type(g.CurrentRun) == "table" and type(g.CurrentRun.BlockTimerFlags) == "table" then
        g.CurrentRun.BlockTimerFlags.HandleLootPickup = nil
      end
    end
    if type(g.MapState) == "table" and type(g.MapState.BlockTimerFlags) == "table" then
      g.MapState.BlockTimerFlags.HandleLootPickup = nil
    end
  end
  if type(seat) == "number" then
    runInSeat(self, seat, doRelease)
  else
    doRelease()
  end
end

local function registerHandleLootProtHolder(self, g, holder)
  if type(holder) ~= "table" then return end
  local seat = holder.seat
  local curRoomInst, curRoom, curMapState = currentRoomContext(self, g)
  local run = (type(holder.startRun) == "table" and holder.startRun)
    or (type(g) == "table" and type(g.CurrentRun) == "table" and g.CurrentRun)
    or nil
  local sKey = protHolderSeatKey(seat)
  self._handleLootProtHoldersBySeat = self._handleLootProtHoldersBySeat or {}
  self._handleLootProtExternalBySeat = self._handleLootProtExternalBySeat or {}
  local holders = self._handleLootProtHoldersBySeat[sKey]
  if type(holders) ~= "table" or not pruneOpenerHolderSet(self, holders, curRoomInst, curRoom, curMapState) then
    local extInvuln = false
    local function readProt()
      local seatRun = (type(g) == "table" and type(g.CurrentRun) == "table" and g.CurrentRun) or run
      local hero = (type(seat) == "number" and type(self.SeatHero) == "function" and self:SeatHero(seat))
        or (seatRun and type(seatRun.Hero) == "table" and seatRun.Hero)
        or nil
      if type(hero) == "table" and type(hero.InvulnerableFlags) == "table" then
        extInvuln = hero.InvulnerableFlags.HandleLootPickup == true
      end
    end
    if type(seat) == "number" and type(g) == "table" then
      runInSeat(self, seat, readProt)
    else
      readProt()
    end
    holders = {}
    self._handleLootProtHoldersBySeat[sKey] = holders
    self._handleLootProtExternalBySeat[sKey] = extInvuln
  end
  holders[holder] = true
  holder.protSeatKey = sKey
end

local function releaseHandleLootProtHolder(self, g, holder, shouldUnwind)
  if type(holder) ~= "table" then return end
  local doUnwindFlag = shouldUnwind == true
  local seat = holder.seat
  local curRoomInst, curRoom, curMapState = currentRoomContext(self, g)
  local sKey = holder.protSeatKey or protHolderSeatKey(seat)
  local unwindProt = false
  local keepLiveProt = false
  if type(self._handleLootProtHoldersBySeat) == "table" then
    local holders = self._handleLootProtHoldersBySeat[sKey]
    if type(holders) == "table" then
      local wasHolder = holders[holder] == true
      holders[holder] = nil
      local hasRemaining, prunedAny = pruneOpenerHolderSet(self, holders, curRoomInst, curRoom, curMapState)
      if hasRemaining then
        if not doUnwindFlag then
          keepLiveProt = true
        end
      else
        local extInvuln = type(self._handleLootProtExternalBySeat) == "table"
          and self._handleLootProtExternalBySeat[sKey] == true or false
        self._handleLootProtHoldersBySeat[sKey] = nil
        if type(self._handleLootProtExternalBySeat) == "table" then
          self._handleLootProtExternalBySeat[sKey] = nil
        end
        if doUnwindFlag and not extInvuln and (wasHolder or prunedAny) then
          unwindProt = true
        end
      end
    end
  end
  if (not unwindProt and not keepLiveProt) or type(g) ~= "table" then
    return
  end
  local function applyProt()
    local run = type(g.CurrentRun) == "table" and g.CurrentRun or nil
    local hero = (type(seat) == "number" and type(self.SeatHero) == "function" and self:SeatHero(seat))
      or (run and type(run.Hero) == "table" and run.Hero)
      or nil
    if keepLiveProt then
      if type(g.SetPlayerInvulnerable) == "function" then
        g.SetPlayerInvulnerable("HandleLootPickup")
      elseif type(hero) == "table" then
        hero.InvulnerableFlags = hero.InvulnerableFlags or {}
        hero.InvulnerableFlags.HandleLootPickup = true
      end
    elseif unwindProt and type(hero) == "table" then
      if type(g.SetPlayerVulnerable) == "function" then
        g.SetPlayerVulnerable("HandleLootPickup")
      end
      if type(hero.InvulnerableFlags) == "table" then
        hero.InvulnerableFlags.HandleLootPickup = nil
      end
    end
  end
  if type(seat) == "number" then
    runInSeat(self, seat, applyProt)
  else
    applyProt()
  end
end

local function cleanupCancelledHandleLootPickup(self, g, holder, shouldUnwindProt)
  if type(holder) ~= "table" then return end
  if holder.co ~= nil and type(self._inFlightPickupPresentations) == "table" then
    local coTokens = nil
    for tok in pairs(self._inFlightPickupPresentations) do
      if type(tok) == "table" and tok.co == holder.co then
        self._inFlightPickupPresentations[tok] = nil
        coTokens = coTokens or {}
        coTokens[#coTokens + 1] = tok
      end
    end
    if coTokens ~= nil then
      for i = 1, #coTokens do
        releaseOpenerPickupAndTimerBlocks(self, g, coTokens[i], true)
      end
    end
  end
  releaseHandleLootTimerBlock(self, g, holder, true)
  if type(g) == "table" and holder.extHandleLootInput ~= true and type(g.RemoveInputBlock) == "function" then
    local function releaseInput()
      if seatHoldsInputBlockForRelease(self, "HandleLootPickup") then
        g.RemoveInputBlock({ Name = "HandleLootPickup" })
      end
    end
    if type(holder.seat) == "number" then
      runInSeat(self, holder.seat, releaseInput)
    else
      releaseInput()
    end
  end
  releaseHandleLootProtHolder(self, g, holder, shouldUnwindProt == true)
end

local function registerInteractAnimHolders(self, g, run, opts)
  opts = type(opts) == "table" and opts or {}
  local hasInput = opts.hasInput ~= false
  local hasTimer = opts.hasTimer ~= false
  local assumeOwnInput = opts.assumeOwnInput == true
  local seat = currentSeatForScreenHook(self, g)
  local curRoomInst, curRoom, curMapState = currentRoomContext(self, g)
  local startRun = (type(run) == "table" and run)
    or (type(g) == "table" and type(g.CurrentRun) == "table" and g.CurrentRun)
    or nil
  local pKey = pickupHolderSeatKey(self, seat)
  local mapState = type(g) == "table" and type(g.MapState) == "table" and g.MapState or nil
  local co = coroutine.running()
  local tok = {
    kind = "interact_anim",
    seat = seat,
    ownerCo = opts.ownerCo ~= nil and opts.ownerCo or co,
    removerCo = opts.removerCo,
    hasInput = hasInput,
    hasTimer = hasTimer,
    done = false,
    startRun = startRun,
    roomInst = curRoomInst,
    room = curRoom,
    mapState = curMapState,
    inputSeatKey = pKey,
    inputReleased = not hasInput,
    timerReleased = not hasTimer,
  }
  self._inFlightInteractAnims = self._inFlightInteractAnims or {}
  self._inFlightInteractAnims[tok] = true

  if hasInput then
    self._interactInputHoldersBySeat = self._interactInputHoldersBySeat or {}
    self._interactInputExternalBySeat = self._interactInputExternalBySeat or {}
    self._interactInputDeferredReleaseBySeat = self._interactInputDeferredReleaseBySeat or {}
    local iHolders = self._interactInputHoldersBySeat[pKey]
    local hasLiveInput, prunedAnyInput = false, false
    if type(iHolders) == "table" then
      hasLiveInput, prunedAnyInput = pruneOpenerHolderSet(self, iHolders, curRoomInst, curRoom, curMapState)
    end
    if assumeOwnInput then
      if not hasLiveInput then
        local prevExt = prunedAnyInput and self._interactInputExternalBySeat[pKey] == true or false
        iHolders = {}
        self._interactInputHoldersBySeat[pKey] = iHolders
        self._interactInputExternalBySeat[pKey] = prevExt
        self._interactInputDeferredReleaseBySeat[pKey] = nil
      end
    else
      local currentlyHeld = false
      local function readInput()
        currentlyHeld = currentSeatHoldsInputBlock(self, "MelinoeInteractEquip") == true
      end
      if type(seat) == "number" and type(g) == "table" then
        runInSeat(self, seat, readInput)
      else
        readInput()
      end
      if not currentlyHeld then
        iHolders = {}
        self._interactInputHoldersBySeat[pKey] = iHolders
        self._interactInputExternalBySeat[pKey] = false
        self._interactInputDeferredReleaseBySeat[pKey] = nil
      elseif not hasLiveInput then
        local prevExt = prunedAnyInput and self._interactInputExternalBySeat[pKey] == true or false
        iHolders = {}
        self._interactInputHoldersBySeat[pKey] = iHolders
        self._interactInputExternalBySeat[pKey] = prunedAnyInput and prevExt or true
        self._interactInputDeferredReleaseBySeat[pKey] = nil
      end
    end
    iHolders[tok] = true
  end

  if hasTimer then
    self._interactTimerHolders = self._interactTimerHolders or {}
    local hasLiveTimer, prunedAnyTimer = pruneOpenerHolderSet(self, self._interactTimerHolders, curRoomInst, curRoom, curMapState)
    if not hasLiveTimer then
      if prunedAnyTimer then
        self._interactTimerExternal = self._interactTimerExternal == true
      else
        local extTimer = false
        local function readTimer()
          local seatRun = (type(g) == "table" and type(g.CurrentRun) == "table" and g.CurrentRun) or startRun
          local runBlock = seatRun ~= nil and type(seatRun.BlockTimerFlags) == "table"
            and seatRun.BlockTimerFlags.MelinoeInteractEquip == true
          local mapBlock = mapState ~= nil and type(mapState.BlockTimerFlags) == "table"
            and mapState.BlockTimerFlags.MelinoeInteractEquip == true
          extTimer = runBlock or mapBlock
        end
        if type(seat) == "number" and type(g) == "table" then
          runInSeat(self, seat, readTimer)
        else
          readTimer()
        end
        self._interactTimerExternal = extTimer
      end
      self._interactTimerDeferredRelease = nil
    end
    self._interactTimerHolders[tok] = true
  end
  return tok
end

local function releaseInteractAnimHolders(self, g, tok, shouldUnwind)
  if type(tok) ~= "table" then return end
  tok.done = true
  local doUnwindFlag = shouldUnwind ~= false
  local seat = tok.seat
  local curRoomInst, curRoom, curMapState = currentRoomContext(self, g)

  local releaseInput = false
  local pKey = tok.inputSeatKey or pickupHolderSeatKey(self, seat)
  if tok.hasInput ~= false and type(self._interactInputHoldersBySeat) == "table" then
    local iHolders = self._interactInputHoldersBySeat[pKey]
    if type(iHolders) == "table" then
      local wasHolder = iHolders[tok] == true
      iHolders[tok] = nil
      local hasRemaining, prunedAny = pruneOpenerHolderSet(self, iHolders, curRoomInst, curRoom, curMapState)
      if not hasRemaining then
        local extInput = type(self._interactInputExternalBySeat) == "table"
          and self._interactInputExternalBySeat[pKey] == true or false
        local hadDeferred = type(self._interactInputDeferredReleaseBySeat) == "table"
          and self._interactInputDeferredReleaseBySeat[pKey] == true or false
        self._interactInputHoldersBySeat[pKey] = nil
        if type(self._interactInputExternalBySeat) == "table" then
          self._interactInputExternalBySeat[pKey] = nil
        end
        if type(self._interactInputDeferredReleaseBySeat) == "table" then
          self._interactInputDeferredReleaseBySeat[pKey] = nil
        end
        if not extInput and ((wasHolder and (doUnwindFlag or hadDeferred)) or prunedAny) then
          if not seatHasOtherLiveUnhookedClaim(self, pKey, "MelinoeInteractEquip", nil, curRoomInst, curRoom, curMapState) then
            releaseInput = true
          end
        end
      end
    end
  end

  local releaseTimer = false
  if tok.hasTimer == true and type(self._interactTimerHolders) == "table" then
    local wasHolder = self._interactTimerHolders[tok] == true
    self._interactTimerHolders[tok] = nil
    local hasRemaining, prunedAny = pruneOpenerHolderSet(self, self._interactTimerHolders, curRoomInst, curRoom, curMapState)
    if not hasRemaining then
      local extTimer = self._interactTimerExternal == true
      local hadDeferred = self._interactTimerDeferredRelease == true
      self._interactTimerExternal = nil
      self._interactTimerDeferredRelease = nil
      if not extTimer and ((wasHolder and (doUnwindFlag or hadDeferred)) or prunedAny) then
        releaseTimer = true
      end
    end
  end

  if (not releaseInput and not releaseTimer) or type(g) ~= "table" then
    return
  end

  local function doRelease()
    if releaseInput and type(g.RemoveInputBlock) == "function"
      and seatHoldsInputBlockForRelease(self, "MelinoeInteractEquip") then
      g.RemoveInputBlock({ Name = "MelinoeInteractEquip" })
    end
    if releaseTimer then
      if tok.startRun == nil or g.CurrentRun == tok.startRun then
        if type(g.RemoveTimerBlock) == "function" and type(g.CurrentRun) == "table" then
          g.RemoveTimerBlock(g.CurrentRun, "MelinoeInteractEquip")
        end
        if type(g.CurrentRun) == "table" and type(g.CurrentRun.BlockTimerFlags) == "table" then
          g.CurrentRun.BlockTimerFlags.MelinoeInteractEquip = nil
        end
      end
      if type(g.MapState) == "table" and type(g.MapState.BlockTimerFlags) == "table" then
        g.MapState.BlockTimerFlags.MelinoeInteractEquip = nil
      end
    end
  end
  if type(seat) == "number" then
    runInSeat(self, seat, doRelease)
  else
    doRelease()
  end
end

local function cleanupCancelledInteractAnim(self, g, tok)
  if type(tok) ~= "table" then return end
  tok.done = true
  if type(self._inFlightInteractAnims) == "table" then
    self._inFlightInteractAnims[tok] = nil
  end
  releaseInteractAnimHolders(self, g, tok, true)
end

local function cleanupInteractAnimsForCo(self, g, co)
  if co == nil or type(self._inFlightInteractAnims) ~= "table" then return end
  local coTokens = nil
  for tok in pairs(self._inFlightInteractAnims) do
    if type(tok) == "table" and tok.ownerCo == co then
      self._inFlightInteractAnims[tok] = nil
      coTokens = coTokens or {}
      coTokens[#coTokens + 1] = tok
    end
  end
  if coTokens ~= nil then
    for i = 1, #coTokens do
      releaseInteractAnimHolders(self, g, coTokens[i], true)
    end
  end
end

local function registerPickupWeaponKitHolder(self, g, holder)
  if type(holder) ~= "table" then return end
  local seat = holder.seat
  local curRoomInst, curRoom, curMapState = currentRoomContext(self, g)
  local pKey = pickupHolderSeatKey(self, seat)
  self._pickupWeaponKitHoldersBySeat = self._pickupWeaponKitHoldersBySeat or {}
  self._pickupWeaponKitExternalBySeat = self._pickupWeaponKitExternalBySeat or {}
  self._pickupWeaponKitDeferredReleaseBySeat = self._pickupWeaponKitDeferredReleaseBySeat or {}
  local wHolders = self._pickupWeaponKitHoldersBySeat[pKey]
  local hasLive, prunedAny = false, false
  if type(wHolders) == "table" then
    hasLive, prunedAny = pruneOpenerHolderSet(self, wHolders, curRoomInst, curRoom, curMapState)
  end
  local currentlyHeld = false
  local function readInput()
    currentlyHeld = currentSeatHoldsInputBlock(self, "PickupWeaponKit") == true
  end
  if type(seat) == "number" and type(g) == "table" then
    runInSeat(self, seat, readInput)
  else
    readInput()
  end
  if not currentlyHeld then
    wHolders = {}
    self._pickupWeaponKitHoldersBySeat[pKey] = wHolders
    self._pickupWeaponKitExternalBySeat[pKey] = false
    self._pickupWeaponKitDeferredReleaseBySeat[pKey] = nil
  elseif not hasLive then
    local prevExt = prunedAny and self._pickupWeaponKitExternalBySeat[pKey] == true or false
    wHolders = {}
    self._pickupWeaponKitHoldersBySeat[pKey] = wHolders
    self._pickupWeaponKitExternalBySeat[pKey] = prunedAny and prevExt or true
    self._pickupWeaponKitDeferredReleaseBySeat[pKey] = nil
  end
  wHolders[holder] = true
  holder.inputSeatKey = pKey
end

local function releasePickupWeaponKitHolder(self, g, holder, shouldUnwind)
  if type(holder) ~= "table" then return end
  local doUnwindFlag = shouldUnwind ~= false
  local seat = holder.seat
  local curRoomInst, curRoom, curMapState = currentRoomContext(self, g)
  local pKey = holder.inputSeatKey or pickupHolderSeatKey(self, seat)
  local releaseInput = false
  if type(self._pickupWeaponKitHoldersBySeat) == "table" then
    local wHolders = self._pickupWeaponKitHoldersBySeat[pKey]
    if type(wHolders) == "table" then
      local wasHolder = wHolders[holder] == true
      wHolders[holder] = nil
      local hasRemaining, prunedAny = pruneOpenerHolderSet(self, wHolders, curRoomInst, curRoom, curMapState)
      if not hasRemaining then
        local extInput = type(self._pickupWeaponKitExternalBySeat) == "table"
          and self._pickupWeaponKitExternalBySeat[pKey] == true or false
        local hadDeferred = type(self._pickupWeaponKitDeferredReleaseBySeat) == "table"
          and self._pickupWeaponKitDeferredReleaseBySeat[pKey] == true or false
        self._pickupWeaponKitHoldersBySeat[pKey] = nil
        if type(self._pickupWeaponKitExternalBySeat) == "table" then
          self._pickupWeaponKitExternalBySeat[pKey] = nil
        end
        if type(self._pickupWeaponKitDeferredReleaseBySeat) == "table" then
          self._pickupWeaponKitDeferredReleaseBySeat[pKey] = nil
        end
        if not extInput and ((wasHolder and (doUnwindFlag or hadDeferred)) or prunedAny) then
          if not seatHasOtherLiveUnhookedClaim(self, pKey, "PickupWeaponKit", nil, curRoomInst, curRoom, curMapState) then
            releaseInput = true
          end
        end
      end
    end
  end
  if not releaseInput or type(g) ~= "table" or type(g.RemoveInputBlock) ~= "function" then
    return
  end
  local function doRelease()
    if seatHoldsInputBlockForRelease(self, "PickupWeaponKit") then
      g.RemoveInputBlock({ Name = "PickupWeaponKit" })
    end
  end
  if type(seat) == "number" then
    runInSeat(self, seat, doRelease)
  else
    doRelease()
  end
end

local function registerWeaponShopActivateHolder(self, g, holder)
  if type(holder) ~= "table" then return end
  local seat = holder.seat
  local curRoomInst, curRoom, curMapState = currentRoomContext(self, g)
  local pKey = pickupHolderSeatKey(self, seat)
  self._weaponShopActivateHoldersBySeat = self._weaponShopActivateHoldersBySeat or {}
  self._weaponShopActivateExternalBySeat = self._weaponShopActivateExternalBySeat or {}
  self._weaponShopActivateExtFreezeBySeat = self._weaponShopActivateExtFreezeBySeat or {}
  self._weaponShopActivateExtUiHideBySeat = self._weaponShopActivateExtUiHideBySeat or {}
  self._weaponShopActivateExtNoEquipInputBySeat = self._weaponShopActivateExtNoEquipInputBySeat or {}
  self._weaponShopActivateExtNoEquipUiHideBySeat = self._weaponShopActivateExtNoEquipUiHideBySeat or {}
  self._weaponShopActivateDeferredReleaseBySeat = self._weaponShopActivateDeferredReleaseBySeat or {}
  local sHolders = self._weaponShopActivateHoldersBySeat[pKey]
  local hasLive, prunedAny = false, false
  if type(sHolders) == "table" then
    hasLive, prunedAny = pruneOpenerHolderSet(self, sHolders, curRoomInst, curRoom, curMapState)
  end
  if not hasLive then
    local currentlyHeld = false
    local currentlyFrozen = false
    local currentlyHidden = false
    local currentlyNoEquipHeld = false
    local currentlyNoEquipHidden = false
    local function readState()
      currentlyHeld = currentSeatHoldsInputBlock(self, "WeaponShopActivate") == true
      currentlyFrozen = currentSeatHoldsBlock(self, "WeaponShopActivate") == true
      currentlyNoEquipHeld = currentSeatHoldsInputBlock(self, "WeaponShopPurchaseNoEquipPresentation") == true
      local uiHide = type(g) == "table" and type(g.MapState) == "table"
        and type(g.MapState.CombatUIHide) == "table" and g.MapState.CombatUIHide or nil
      currentlyHidden = uiHide ~= nil and uiHide.WeaponShopActivate ~= nil
      currentlyNoEquipHidden = uiHide ~= nil and uiHide.WeaponShopPurchaseNoEquipPresentation ~= nil
    end
    if type(seat) == "number" and type(g) == "table" then
      runInSeat(self, seat, readState)
    else
      readState()
    end
    sHolders = {}
    self._weaponShopActivateHoldersBySeat[pKey] = sHolders
    self._weaponShopActivateDeferredReleaseBySeat[pKey] = nil
    if not currentlyHeld then
      self._weaponShopActivateExternalBySeat[pKey] = false
    else
      local prevExt = prunedAny and self._weaponShopActivateExternalBySeat[pKey] == true or false
      self._weaponShopActivateExternalBySeat[pKey] = prunedAny and prevExt or true
    end
    if not currentlyFrozen then
      self._weaponShopActivateExtFreezeBySeat[pKey] = false
    else
      local prevExtF = prunedAny and self._weaponShopActivateExtFreezeBySeat[pKey] == true or false
      self._weaponShopActivateExtFreezeBySeat[pKey] = prunedAny and prevExtF or true
    end
    if not currentlyHidden then
      self._weaponShopActivateExtUiHideBySeat[pKey] = false
    else
      local prevExtU = prunedAny and self._weaponShopActivateExtUiHideBySeat[pKey] == true or false
      self._weaponShopActivateExtUiHideBySeat[pKey] = prunedAny and prevExtU or true
    end
    if not currentlyNoEquipHeld then
      self._weaponShopActivateExtNoEquipInputBySeat[pKey] = false
    else
      local prevExtNI = prunedAny and self._weaponShopActivateExtNoEquipInputBySeat[pKey] == true or false
      self._weaponShopActivateExtNoEquipInputBySeat[pKey] = prunedAny and prevExtNI or true
    end
    if not currentlyNoEquipHidden then
      self._weaponShopActivateExtNoEquipUiHideBySeat[pKey] = false
    else
      local prevExtNU = prunedAny and self._weaponShopActivateExtNoEquipUiHideBySeat[pKey] == true or false
      self._weaponShopActivateExtNoEquipUiHideBySeat[pKey] = prunedAny and prevExtNU or true
    end
  end
  sHolders[holder] = true
  holder.inputSeatKey = pKey
end

local function releaseWeaponShopActivateHolder(self, g, holder, shouldUnwind)
  if type(holder) ~= "table" then return end
  local doUnwindFlag = shouldUnwind ~= false
  local seat = holder.seat
  local curRoomInst, curRoom, curMapState = currentRoomContext(self, g)
  local pKey = holder.inputSeatKey or pickupHolderSeatKey(self, seat)
  local releaseAny = false
  local extInput, extFreeze, extUiHide = false, false, false
  local extNoEquipInput, extNoEquipUiHide = false, false
  if type(self._weaponShopActivateHoldersBySeat) == "table" then
    local sHolders = self._weaponShopActivateHoldersBySeat[pKey]
    if type(sHolders) == "table" then
      local wasHolder = sHolders[holder] == true
      sHolders[holder] = nil
      local hasRemaining, prunedAny = pruneOpenerHolderSet(self, sHolders, curRoomInst, curRoom, curMapState)
      if not hasRemaining then
        extInput = type(self._weaponShopActivateExternalBySeat) == "table"
          and self._weaponShopActivateExternalBySeat[pKey] == true or false
        extFreeze = type(self._weaponShopActivateExtFreezeBySeat) == "table"
          and self._weaponShopActivateExtFreezeBySeat[pKey] == true or false
        extUiHide = type(self._weaponShopActivateExtUiHideBySeat) == "table"
          and self._weaponShopActivateExtUiHideBySeat[pKey] == true or false
        extNoEquipInput = type(self._weaponShopActivateExtNoEquipInputBySeat) == "table"
          and self._weaponShopActivateExtNoEquipInputBySeat[pKey] == true or false
        extNoEquipUiHide = type(self._weaponShopActivateExtNoEquipUiHideBySeat) == "table"
          and self._weaponShopActivateExtNoEquipUiHideBySeat[pKey] == true or false
        local hadDeferred = type(self._weaponShopActivateDeferredReleaseBySeat) == "table"
          and self._weaponShopActivateDeferredReleaseBySeat[pKey] == true or false
        self._weaponShopActivateHoldersBySeat[pKey] = nil
        if type(self._weaponShopActivateExternalBySeat) == "table" then
          self._weaponShopActivateExternalBySeat[pKey] = nil
        end
        if type(self._weaponShopActivateExtFreezeBySeat) == "table" then
          self._weaponShopActivateExtFreezeBySeat[pKey] = nil
        end
        if type(self._weaponShopActivateExtUiHideBySeat) == "table" then
          self._weaponShopActivateExtUiHideBySeat[pKey] = nil
        end
        if type(self._weaponShopActivateExtNoEquipInputBySeat) == "table" then
          self._weaponShopActivateExtNoEquipInputBySeat[pKey] = nil
        end
        if type(self._weaponShopActivateExtNoEquipUiHideBySeat) == "table" then
          self._weaponShopActivateExtNoEquipUiHideBySeat[pKey] = nil
        end
        if type(self._weaponShopActivateDeferredReleaseBySeat) == "table" then
          self._weaponShopActivateDeferredReleaseBySeat[pKey] = nil
        end
        if ((wasHolder and (doUnwindFlag or hadDeferred)) or prunedAny)
          and not seatHasOtherLiveUnhookedClaim(self, pKey, "WeaponShopActivate", nil, curRoomInst, curRoom, curMapState) then
          releaseAny = true
        end
      end
    end
  end
  if not releaseAny or type(g) ~= "table" then
    return
  end
  local function doRelease()
    if not extInput and type(g.RemoveInputBlock) == "function"
      and seatHoldsInputBlockForRelease(self, "WeaponShopActivate") then
      pcall(g.RemoveInputBlock, { Name = "WeaponShopActivate" })
    end
    if not extFreeze and type(g.UnfreezePlayerUnit) == "function"
      and seatHoldsMoveBlockForRelease(self, "WeaponShopActivate") then
      pcall(g.UnfreezePlayerUnit, "WeaponShopActivate")
    end
    if not extUiHide and type(g.ShowCombatUI) == "function"
      and type(g.MapState) == "table" and type(g.MapState.CombatUIHide) == "table"
      and g.MapState.CombatUIHide.WeaponShopActivate ~= nil then
      pcall(g.ShowCombatUI, "WeaponShopActivate")
    end
    if (not extInput or not extFreeze or not extUiHide)
      and type(g.MapState) == "table" and g.MapState.CosmeticPresentationActive == true then
      g.MapState.CosmeticPresentationActive = false
    end
    if doUnwindFlag then
      if not extNoEquipInput and type(g.RemoveInputBlock) == "function"
        and seatHoldsInputBlockForRelease(self, "WeaponShopPurchaseNoEquipPresentation") then
        pcall(g.RemoveInputBlock, { Name = "WeaponShopPurchaseNoEquipPresentation" })
      end
      if not extNoEquipUiHide and type(g.ShowCombatUI) == "function"
        and type(g.MapState) == "table" and type(g.MapState.CombatUIHide) == "table"
        and g.MapState.CombatUIHide.WeaponShopPurchaseNoEquipPresentation ~= nil then
        pcall(g.ShowCombatUI, "WeaponShopPurchaseNoEquipPresentation")
      end
    end
  end
  if type(seat) == "number" then
    runInSeat(self, seat, doRelease)
  else
    doRelease()
  end
end

local function getCurrentEquippedWeaponName(g)
  if type(g) ~= "table" then return nil end
  if type(g.GetEquippedWeapon) == "function" then
    local okCall, w = pcall(g.GetEquippedWeapon)
    if okCall and type(w) == "string" and w ~= "" then
      return w
    end
  end
  local gs = type(g.GameState) == "table" and g.GameState or nil
  if type(gs) == "table" and type(gs.PrimaryWeaponName) == "string" and gs.PrimaryWeaponName ~= "" then
    return gs.PrimaryWeaponName
  end
  return nil
end

local function heroHasTraitInList(hero, traitName)
  if type(hero) ~= "table" or type(traitName) ~= "string" or traitName == "" then
    return false
  end
  if type(hero.Traits) == "table" then
    for i = 1, #hero.Traits do
      local tr = hero.Traits[i]
      if type(tr) == "table" and tr.Name == traitName then
        return true
      end
    end
  end
  return false
end

local function heroHasWeaponTrait(g, hero, traitName)
  if type(traitName) ~= "string" or traitName == "" then
    return false
  end
  if type(g) == "table" and type(g.HeroHasTrait) == "function" then
    local okCall, has = pcall(g.HeroHasTrait, traitName)
    if okCall and has == true then
      return true
    end
  end
  return heroHasTraitInList(hero, traitName)
end

local function safeCopyWeaponTrait(g, tr)
  if type(tr) ~= "table" then return tr end
  if type(g) == "table" and type(g.DeepCopyTable) == "function" then
    local okCopy, cp = pcall(g.DeepCopyTable, tr)
    if okCopy and type(cp) == "table" then
      return cp
    end
  end
  local out = {}
  for k, v in pairs(tr) do
    out[k] = v
  end
  return out
end

local function snapshotHeroWeaponEnchantments(g, hero)
  local weapon = getCurrentEquippedWeaponName(g)
  local gs = type(g) == "table" and type(g.GameState) == "table" and g.GameState or nil
  local lastUpgrades = type(gs) == "table" and type(gs.LastWeaponUpgradeName) == "table" and gs.LastWeaponUpgradeName or nil
  local aspectName = (lastUpgrades ~= nil and weapon ~= nil and type(lastUpgrades[weapon]) == "string" and lastUpgrades[weapon] ~= "")
    and lastUpgrades[weapon] or nil
  local hadPrevAspect = (aspectName ~= nil and heroHasWeaponTrait(g, hero, aspectName)) or false
  local enchantments = nil
  local linkedSpellTraits = nil
  local linkedSpellWeapons = nil
  local seenSpellWeapons = nil
  local eqMap = type(g) == "table" and type(g.MapState) == "table" and type(g.MapState.EquippedWeapons) == "table"
    and g.MapState.EquippedWeapons or nil
  local function recordSpellTraitWeapons(tr)
    if type(tr) ~= "table" or type(tr.PreEquipWeapons) ~= "table" then return end
    for _, wName in pairs(tr.PreEquipWeapons) do
      if type(wName) == "string" and wName ~= "" and (eqMap == nil or eqMap[wName] == true) then
        seenSpellWeapons = seenSpellWeapons or {}
        if not seenSpellWeapons[wName] then
          seenSpellWeapons[wName] = true
          linkedSpellWeapons = linkedSpellWeapons or {}
          linkedSpellWeapons[#linkedSpellWeapons + 1] = {
            weaponName = wName,
            traitName = tr.Name,
          }
        end
      end
    end
  end
  local slottedSpell = nil
  if type(hero) == "table" and type(hero.Traits) == "table" then
    local spellData = type(g) == "table" and type(g.SpellData) == "table" and g.SpellData or nil
    for i = 1, #hero.Traits do
      local tr = hero.Traits[i]
      if type(tr) == "table" and tr.Slot == "Spell" then
        recordSpellTraitWeapons(tr)
      end
      if type(tr) == "table" and tr.IsWeaponEnchantment == true and type(tr.Name) == "string" and tr.Name ~= "" then
        enchantments = enchantments or {}
        enchantments[#enchantments + 1] = {
          name = tr.Name,
          rarity = tr.Rarity,
          linkedSpell = tr.LinkedSpell,
          traitData = safeCopyWeaponTrait(g, tr),
        }
        if tr.LinkedSpell ~= nil then
          if type(hero.SlottedSpell) == "table" and slottedSpell == nil then
            slottedSpell = deepCopyTable(hero.SlottedSpell)
          end
          local spellDef = spellData ~= nil and spellData[tr.LinkedSpell] or nil
          local spellTraitName = type(spellDef) == "table" and spellDef.TraitName or nil
          if type(spellTraitName) == "string" and spellTraitName ~= "" then
            for j = 1, #hero.Traits do
              local st = hero.Traits[j]
              if type(st) == "table" and st.Name == spellTraitName then
                linkedSpellTraits = linkedSpellTraits or {}
                linkedSpellTraits[#linkedSpellTraits + 1] = {
                  name = st.Name,
                  rarity = st.Rarity,
                  traitData = safeCopyWeaponTrait(g, st),
                }
                recordSpellTraitWeapons(st)
                break
              end
            end
          end
        end
      end
    end
  end
  return {
    weapon = weapon,
    aspectName = aspectName,
    hadPrevAspect = hadPrevAspect,
    enchantments = enchantments,
    linkedSpellTraits = linkedSpellTraits,
    linkedSpellWeapons = linkedSpellWeapons,
    slottedSpell = slottedSpell,
  }
end

local function snapshotWeaponKitPreState(self, g, holder, weaponKit)
  if type(holder) ~= "table" then return end
  local hero = type(g) == "table" and type(g.CurrentRun) == "table" and type(g.CurrentRun.Hero) == "table"
    and g.CurrentRun.Hero or nil
  local prevWeapon = getCurrentEquippedWeaponName(g)
  local gs = type(g) == "table" and type(g.GameState) == "table" and g.GameState or nil
  local lastUpgrades = type(gs) == "table" and type(gs.LastWeaponUpgradeName) == "table" and gs.LastWeaponUpgradeName or nil
  local prevAspect = (lastUpgrades ~= nil and prevWeapon ~= nil and type(lastUpgrades[prevWeapon]) == "string" and lastUpgrades[prevWeapon] ~= "")
    and lastUpgrades[prevWeapon] or nil
  holder.startRun = type(g) == "table" and type(g.CurrentRun) == "table" and g.CurrentRun or nil
  holder.prevPrimaryWeapon = prevWeapon
  holder.prevAspectName = prevAspect
  holder.hadPrevAspect = (prevAspect ~= nil and heroHasWeaponTrait(g, hero, prevAspect)) or false
  holder.newWeaponName = type(weaponKit) == "table" and weaponKit.Name or nil
  holder.unequippedAspect = false
  holder.equippedNewWeapon = false
  holder.equippedNewAspect = false
  holder.aspectRestored = false
end

local function recordRemovedWeaponEnchantments(holder, g, hero, preSnap, callFailed)
  if type(holder) ~= "table" then return end
  holder.unequippedAspect = true
  if type(preSnap) ~= "table" then return end
  if preSnap.weapon ~= nil then
    holder.prevPrimaryWeapon = preSnap.weapon
  end
  if holder.prevAspectName == nil and preSnap.aspectName ~= nil then
    holder.prevAspectName = preSnap.aspectName
  end
  if preSnap.hadPrevAspect == true and (holder.prevAspectName == nil or holder.prevAspectName == preSnap.aspectName) then
    holder.hadPrevAspect = true
  end
  if type(preSnap.enchantments) == "table" then
    local removed = nil
    for i = 1, #preSnap.enchantments do
      local ench = preSnap.enchantments[i]
      if not heroHasWeaponTrait(g, hero, ench.name) then
        removed = removed or {}
        removed[#removed + 1] = ench
      end
    end
    if removed ~= nil then
      holder.removedEnchantments = removed
    end
  end
  if type(preSnap.linkedSpellTraits) == "table" then
    local removedSpells = nil
    for i = 1, #preSnap.linkedSpellTraits do
      local st = preSnap.linkedSpellTraits[i]
      if not heroHasWeaponTrait(g, hero, st.name) then
        removedSpells = removedSpells or {}
        removedSpells[#removedSpells + 1] = st
      end
    end
    if removedSpells ~= nil then
      holder.removedLinkedSpellTraits = removedSpells
    end
  end
  if preSnap.slottedSpell ~= nil and type(hero) == "table" and hero.SlottedSpell == nil then
    holder.removedSlottedSpell = preSnap.slottedSpell
  end
  if type(preSnap.linkedSpellWeapons) == "table" then
    local eqMap = type(g) == "table" and type(g.MapState) == "table" and type(g.MapState.EquippedWeapons) == "table"
      and g.MapState.EquippedWeapons or nil
    if eqMap ~= nil or callFailed == true then
      local existing = nil
      if type(holder.unequippedSpellWeapons) == "table" then
        existing = {}
        for i = 1, #holder.unequippedSpellWeapons do
          local e = holder.unequippedSpellWeapons[i]
          if type(e) == "table" and type(e.weaponName) == "string" then
            existing[e.weaponName] = e
          end
        end
      end
      for i = 1, #preSnap.linkedSpellWeapons do
        local sw = preSnap.linkedSpellWeapons[i]
        if type(sw) == "table" and type(sw.weaponName) == "string" and sw.weaponName ~= ""
          and (callFailed == true or (eqMap ~= nil and eqMap[sw.weaponName] ~= true)) then
          existing = existing or {}
          local prevEntry = existing[sw.weaponName]
          if prevEntry == nil then
            local entry = {
              weaponName = sw.weaponName,
              traitName = sw.traitName,
              forceReequip = (callFailed == true) or nil,
            }
            existing[sw.weaponName] = entry
            holder.unequippedSpellWeapons = holder.unequippedSpellWeapons or {}
            holder.unequippedSpellWeapons[#holder.unequippedSpellWeapons + 1] = entry
          elseif callFailed == true then
            prevEntry.forceReequip = true
          end
        end
      end
    end
  end
end

local function restoreSingleWeaponTrait(g, hero, entry)
  if type(entry) ~= "table" or type(entry.name) ~= "string" or entry.name == "" then
    return
  end
  if heroHasWeaponTrait(g, hero, entry.name) then
    return
  end
  if type(g.AddTraitToHero) == "function" then
    pcall(g.AddTraitToHero, {
      TraitData = safeCopyWeaponTrait(g, entry.traitData),
      TraitName = entry.name,
      Rarity = entry.rarity,
      SkipNewTraitHighlight = true,
      SkipQuestStatusCheck = true,
    })
  end
  if not heroHasWeaponTrait(g, hero, entry.name) and type(hero) == "table" then
    local cp = safeCopyWeaponTrait(g, entry.traitData) or { Name = entry.name, Rarity = entry.rarity }
    cp.Name = cp.Name or entry.name
    hero.Traits = hero.Traits or {}
    hero.Traits[#hero.Traits + 1] = cp
    if type(hero.TraitDictionary) == "table" then
      hero.TraitDictionary[cp.Name] = hero.TraitDictionary[cp.Name] or {}
      hero.TraitDictionary[cp.Name][#hero.TraitDictionary[cp.Name] + 1] = cp
    end
    if type(g.UpdateHeroTraitDictionary) == "function" then
      pcall(g.UpdateHeroTraitDictionary)
    end
  end
end

local function reconcileHeroPrimaryWeapons(g, hero, committedWeapon, prevWeapon)
  if type(hero) ~= "table" or type(hero.Weapons) ~= "table" then return end
  if type(committedWeapon) ~= "string" or committedWeapon == "" then return end
  if hero.Weapons[committedWeapon] ~= true then return end
  local wd = type(g) == "table" and type(g.WeaponData) == "table" and g.WeaponData or nil
  local weaponSets = type(g) == "table" and type(g.WeaponSets) == "table"
    and type(g.WeaponSets.HeroWeaponSets) == "table"
    and g.WeaponSets.HeroWeaponSets or nil
  local keepSet = { [committedWeapon] = true }
  local committedData = wd and wd[committedWeapon]
  if type(committedData) == "table" and type(committedData.SecondaryWeapon) == "string" then
    keepSet[committedData.SecondaryWeapon] = true
  end
  if weaponSets ~= nil and type(weaponSets[committedWeapon]) == "table" then
    for i = 1, #weaponSets[committedWeapon] do
      local sub = weaponSets[committedWeapon][i]
      if type(sub) == "string" and sub ~= "" then
        keepSet[sub] = true
      end
    end
  end
  local staleList, staleSeen = {}, {}
  local function addStale(wName)
    if type(wName) ~= "string" or wName == "" or keepSet[wName] then return end
    hero.Weapons[wName] = nil
    if not staleSeen[wName] then
      staleSeen[wName] = true
      staleList[#staleList + 1] = wName
    end
  end
  local function addStalePrimary(wName)
    if type(wName) ~= "string" or wName == "" or wName == committedWeapon then return end
    addStale(wName)
    local wData = wd and wd[wName]
    if type(wData) == "table" and type(wData.SecondaryWeapon) == "string" then
      addStale(wData.SecondaryWeapon)
    end
    if weaponSets ~= nil and type(weaponSets[wName]) == "table" then
      for i = 1, #weaponSets[wName] do
        addStale(weaponSets[wName][i])
      end
    end
  end
  addStalePrimary(prevWeapon)
  local primarySet = type(g) == "table" and type(g.WeaponSets) == "table"
    and type(g.WeaponSets.HeroPrimaryWeapons) == "table"
    and g.WeaponSets.HeroPrimaryWeapons or nil
  if primarySet ~= nil then
    for i = 1, #primarySet do
      addStalePrimary(primarySet[i])
    end
  end
  if #staleList > 0 then
    local eqMap = type(g) == "table" and type(g.MapState) == "table"
      and type(g.MapState.EquippedWeapons) == "table"
      and g.MapState.EquippedWeapons or nil
    local needsNativeUnequip = false
    if eqMap ~= nil then
      for i = 1, #staleList do
        if eqMap[staleList[i]] then
          needsNativeUnequip = true
          break
        end
      end
    end
    if needsNativeUnequip then
      local unequipOk = true
      if type(g.UnequipWeapon) == "function" and hero.ObjectId ~= nil then
        unequipOk = pcall(g.UnequipWeapon, {
          DestinationId = hero.ObjectId,
          Names = staleList,
          UnloadPackages = false,
        })
      end
      if unequipOk then
        for i = 1, #staleList do
          eqMap[staleList[i]] = nil
        end
      end
    end
  end
end

local function removeSpecificHeroTrait(g, hero, targetTrait, skipWeaponUnequip)
  if type(hero) ~= "table" or type(targetTrait) ~= "table" then return false end
  local allUnequipped = true
  if not skipWeaponUnequip and type(targetTrait.PreEquipWeapons) == "table" then
    local eqMap = type(g) == "table" and type(g.MapState) == "table"
      and type(g.MapState.EquippedWeapons) == "table"
      and g.MapState.EquippedWeapons or nil
    for i = 1, #targetTrait.PreEquipWeapons do
      local wName = targetTrait.PreEquipWeapons[i]
      if type(wName) == "string" and wName ~= "" then
        local okUnequip = true
        if type(g) == "table" and type(g.UnequipWeapon) == "function" and hero.ObjectId ~= nil then
          okUnequip = pcall(g.UnequipWeapon, { DestinationId = hero.ObjectId, Name = wName, UnloadPackages = true })
        end
        if okUnequip then
          if eqMap ~= nil then
            eqMap[wName] = nil
          end
        else
          allUnequipped = false
        end
      end
    end
  end
  if not allUnequipped then
    return false
  end
  if type(g) == "table" and type(g.RemoveTraitData) == "function" then
    pcall(g.RemoveTraitData, hero, targetTrait)
  end
  if type(hero.Traits) == "table" then
    for i = #hero.Traits, 1, -1 do
      if hero.Traits[i] == targetTrait then
        table.remove(hero.Traits, i)
      end
    end
  end
  if type(hero.TraitDictionary) == "table" and type(targetTrait.Name) == "string" then
    local bucket = hero.TraitDictionary[targetTrait.Name]
    if type(bucket) == "table" then
      for i = #bucket, 1, -1 do
        if bucket[i] == targetTrait then
          table.remove(bucket, i)
        end
      end
      if #bucket == 0 then
        hero.TraitDictionary[targetTrait.Name] = nil
      end
    end
  end
  if type(g) == "table" and type(g.TraitUIRemove) == "function" then
    pcall(g.TraitUIRemove, targetTrait)
  end
  return true
end

local function clearDanglingHeroLinkedSpells(g, hero, expectedSpellName)
  if type(hero) ~= "table" or type(hero.Traits) ~= "table" or type(g) ~= "table" then return end
  local spellData = type(g.SpellData) == "table" and g.SpellData or nil
  for i = 1, #hero.Traits do
    local tr = hero.Traits[i]
    if type(tr) == "table" and tr.IsWeaponEnchantment and type(tr.LinkedSpell) == "string" and tr.LinkedSpell ~= "" then
      local mismatchesLive = (expectedSpellName ~= nil and tr.LinkedSpell ~= expectedSpellName)
      local sp = spellData and spellData[tr.LinkedSpell] or nil
      local linkedTraitName = type(sp) == "table" and type(sp.TraitName) == "string" and sp.TraitName ~= "" and sp.TraitName or nil
      local missingTrait = (linkedTraitName ~= nil and not heroHasWeaponTrait(g, hero, linkedTraitName))
      if mismatchesLive or missingTrait then
        tr.LinkedSpell = nil
      end
    end
  end
end

restoreInterruptedWeaponAspect = function(self, g, holder)
  if type(holder) ~= "table" or type(g) ~= "table" then return end
  if holder.unequippedAspect ~= true or holder.equippedNewAspect == true or holder.aspectRestored == true then
    return
  end
  if type(holder.startRun) == "table" and g.CurrentRun ~= holder.startRun then
    return
  end
  local seat = holder.seat
  local function doRestore()
    local hero = type(g.CurrentRun) == "table" and type(g.CurrentRun.Hero) == "table" and g.CurrentRun.Hero or nil
    if hero == nil then return end
    local gs = type(g.GameState) == "table" and g.GameState or nil
    local gsPrimary = type(gs) == "table" and type(gs.PrimaryWeaponName) == "string" and gs.PrimaryWeaponName ~= ""
      and gs.PrimaryWeaponName or nil
    if gsPrimary ~= nil and gsPrimary ~= holder.prevPrimaryWeapon
      and (holder.newWeaponName == nil or gsPrimary == holder.newWeaponName) then
      reconcileHeroPrimaryWeapons(g, hero, gsPrimary, holder.prevPrimaryWeapon)
    end
    local curWeapon = getCurrentEquippedWeaponName(g)
    local co = coroutine.running()
    local savedAbortable = co ~= nil and type(self._coAbortable) == "table" and self._coAbortable[co] or nil
    local prevRestoring = self._restoringWeaponAspect
    if co ~= nil and type(self._coAbortable) == "table" then
      self._coAbortable[co] = false
    end
    self._restoringWeaponAspect = true
    pcall(function()
      if curWeapon == holder.prevPrimaryWeapon or (curWeapon == nil and holder.equippedNewWeapon ~= true) then
        holder.aspectRestored = true
        local targetWeaponForUpgrade = curWeapon or holder.prevPrimaryWeapon
        local configuredAspect = (type(gs) == "table" and type(gs.LastWeaponUpgradeName) == "table"
          and type(targetWeaponForUpgrade) == "string"
          and type(gs.LastWeaponUpgradeName[targetWeaponForUpgrade]) == "string"
          and gs.LastWeaponUpgradeName[targetWeaponForUpgrade] ~= "")
          and gs.LastWeaponUpgradeName[targetWeaponForUpgrade] or nil
        local removedEnchNames = nil
        if type(holder.removedEnchantments) == "table" then
          removedEnchNames = {}
          for i = 1, #holder.removedEnchantments do
            local re = holder.removedEnchantments[i]
            if type(re) == "table" and type(re.name) == "string" then
              removedEnchNames[re.name] = true
            end
          end
        end
        local aspectSuperseded = (configuredAspect ~= nil and holder.prevAspectName ~= nil
          and configuredAspect ~= holder.prevAspectName)
        if not aspectSuperseded and type(hero.Traits) == "table" then
          for i = 1, #hero.Traits do
            local tr = hero.Traits[i]
            if type(tr) == "table" and tr.IsWeaponEnchantment == true and type(tr.Name) == "string" and tr.Name ~= "" then
              local isOldPrev = (tr.Name == holder.prevAspectName)
                or (removedEnchNames ~= nil and removedEnchNames[tr.Name] == true)
              if not isOldPrev then
                aspectSuperseded = true
                break
              end
            end
          end
        end
        if aspectSuperseded then
          if configuredAspect ~= nil and not heroHasWeaponTrait(g, hero, configuredAspect)
            and type(g.EquipWeaponUpgrade) == "function" then
            local prevMana = (hero.Mana ~= nil) and tonumber(hero.Mana) or nil
            local sms = type(g.SessionMapState) == "table" and g.SessionMapState or nil
            local prevCumulativeManaRegen = sms ~= nil and sms.CumulativeManaRegen or nil
            pcall(g.EquipWeaponUpgrade, hero, { SkipTraitHighlight = true, SkipQuestStatusCheck = true })
            if prevMana ~= nil then
              local maxMana = tonumber(hero.MaxMana)
              hero.Mana = (maxMana ~= nil and math.min(prevMana, maxMana)) or prevMana
              if sms ~= nil then
                sms.CumulativeManaRegen = prevCumulativeManaRegen
              end
              if type(g.UpdateManaMeterUI) == "function" then
                pcall(g.UpdateManaMeterUI)
              end
              if type(g.UpdateWeaponMana) == "function" then
                pcall(g.UpdateWeaponMana, 0)
              end
            end
          end
          return
        end
        local liveSpellRef = (type(hero.SlottedSpell) == "table") and hero.SlottedSpell or nil
        local liveSpellTraitName = nil
        if liveSpellRef ~= nil then
          if type(liveSpellRef.TraitName) == "string" and liveSpellRef.TraitName ~= "" then
            liveSpellTraitName = liveSpellRef.TraitName
          elseif type(liveSpellRef.Name) == "string" and type(g.SpellData) == "table"
            and type(g.SpellData[liveSpellRef.Name]) == "table"
            and type(g.SpellData[liveSpellRef.Name].TraitName) == "string" then
            liveSpellTraitName = g.SpellData[liveSpellRef.Name].TraitName
          end
        end
        local needsPrevAspect = (holder.hadPrevAspect == true and holder.prevAspectName ~= nil
          and not heroHasWeaponTrait(g, hero, holder.prevAspectName))
        local hasRemovedEnch = type(holder.removedEnchantments) == "table" and #holder.removedEnchantments > 0
        local needsRemovedEnch = false
        if hasRemovedEnch then
          for i = 1, #holder.removedEnchantments do
            if not heroHasWeaponTrait(g, hero, holder.removedEnchantments[i].name) then
              needsRemovedEnch = true
              break
            end
          end
        end
        local aspectToRestore = configuredAspect or holder.prevAspectName
        local aspectTraitDef = (type(aspectToRestore) == "string" and type(g.TraitData) == "table")
          and g.TraitData[aspectToRestore] or nil
        local aspectLinkedSpell = (type(aspectTraitDef) == "table" and type(aspectTraitDef.LinkedSpell) == "string"
          and aspectTraitDef.LinkedSpell ~= "") and aspectTraitDef.LinkedSpell or nil
        local conflictsWithLiveSpell = (liveSpellRef ~= nil and aspectLinkedSpell ~= nil
          and aspectLinkedSpell ~= liveSpellRef.Name)
        local equipUpgradeRan = false
        local preTraitRefs, preTraitNames = nil, nil
        if (needsPrevAspect or needsRemovedEnch) and conflictsWithLiveSpell then
          equipUpgradeRan = true
          if type(aspectToRestore) == "string" and aspectToRestore ~= ""
            and not heroHasWeaponTrait(g, hero, aspectToRestore) then
            local rarity = nil
            if type(g.GetWeaponUpgradeLevel) == "function"
              and type(g.TraitRarityData) == "table"
              and type(g.TraitRarityData.WeaponRarityUpgradeOrder) == "table" then
              local okLvl, numRanks = pcall(g.GetWeaponUpgradeLevel, aspectToRestore)
              if okLvl and type(numRanks) == "number" then
                rarity = g.TraitRarityData.WeaponRarityUpgradeOrder[numRanks]
              end
            end
            if type(g.AddTraitToHero) == "function" then
              pcall(g.AddTraitToHero, {
                SkipNewTraitHighlight = true,
                SkipQuestStatusCheck = true,
                TraitName = aspectToRestore,
                Rarity = rarity,
              })
            end
            if type(g.UpdateWeaponKitUpgrade) == "function" and type(targetWeaponForUpgrade) == "string" then
              pcall(g.UpdateWeaponKitUpgrade, targetWeaponForUpgrade, aspectToRestore, {
                SkipTraitHighlight = true,
                SkipQuestStatusCheck = true,
              })
            end
            if type(g.RemoveTrait) == "function" and type(g.WeaponSets) == "table"
              and type(g.WeaponSets.HeroPrimaryWeapons) == "table" and type(g.WeaponData) == "table" then
              for i = 1, #g.WeaponSets.HeroPrimaryWeapons do
                local wd = g.WeaponData[g.WeaponSets.HeroPrimaryWeapons[i]]
                if type(wd) == "table" and type(wd.DummyTraitName) == "string" and wd.DummyTraitName ~= "" then
                  pcall(g.RemoveTrait, hero, wd.DummyTraitName)
                end
              end
            end
          end
          clearDanglingHeroLinkedSpells(g, hero, liveSpellRef.Name)
          if type(g.UpdateHeroTraitDictionary) == "function" then
            pcall(g.UpdateHeroTraitDictionary)
          end
        elseif (needsPrevAspect or needsRemovedEnch) and type(g.EquipWeaponUpgrade) == "function" then
          equipUpgradeRan = true
          if liveSpellRef ~= nil and type(hero.Traits) == "table" then
            preTraitRefs = {}
            preTraitNames = {}
            for i = 1, #hero.Traits do
              local tr = hero.Traits[i]
              if type(tr) == "table" then
                preTraitRefs[tr] = true
                if type(tr.Name) == "string" then
                  preTraitNames[tr.Name] = true
                end
              end
            end
          end
          local prevMana = (hero.Mana ~= nil) and tonumber(hero.Mana) or nil
          local sms = type(g.SessionMapState) == "table" and g.SessionMapState or nil
          local prevCumulativeManaRegen = sms ~= nil and sms.CumulativeManaRegen or nil
          pcall(g.EquipWeaponUpgrade, hero, { SkipTraitHighlight = true, SkipQuestStatusCheck = true })
          if prevMana ~= nil then
            local maxMana = tonumber(hero.MaxMana)
            hero.Mana = (maxMana ~= nil and math.min(prevMana, maxMana)) or prevMana
            if sms ~= nil then
              sms.CumulativeManaRegen = prevCumulativeManaRegen
            end
            if type(g.UpdateManaMeterUI) == "function" then
              pcall(g.UpdateManaMeterUI)
            end
            if type(g.UpdateWeaponMana) == "function" then
              pcall(g.UpdateWeaponMana, 0)
            end
          end
          if liveSpellRef ~= nil and type(preTraitRefs) == "table" and type(hero.Traits) == "table" then
            local linkedTraitNames = {}
            for i = 1, #hero.Traits do
              local tr = hero.Traits[i]
              if type(tr) == "table" and not preTraitRefs[tr] and type(tr.LinkedSpell) == "string" then
                local sp = type(g.SpellData) == "table" and g.SpellData[tr.LinkedSpell] or nil
                if type(sp) == "table" and type(sp.TraitName) == "string" and sp.TraitName ~= "" then
                  linkedTraitNames[sp.TraitName] = true
                end
              end
            end
            local unwanted = {}
            for i = 1, #hero.Traits do
              local tr = hero.Traits[i]
              if type(tr) == "table" and not preTraitRefs[tr] then
                local isSpellSideEffect = (tr.Slot == "Spell")
                  or (type(tr.Name) == "string" and linkedTraitNames[tr.Name] == true)
                if isSpellSideEffect then
                  local isNeededLiveTrait = (liveSpellTraitName ~= nil
                    and tr.Name == liveSpellTraitName
                    and preTraitNames[liveSpellTraitName] ~= true)
                  if not isNeededLiveTrait then
                    unwanted[#unwanted + 1] = tr
                  end
                end
              end
            end
            if #unwanted > 0 then
              for i = 1, #unwanted do
                local tr = unwanted[i]
                removeSpecificHeroTrait(g, hero, tr, liveSpellTraitName ~= nil and tr.Name == liveSpellTraitName)
              end
              clearDanglingHeroLinkedSpells(g, hero, liveSpellRef.Name)
              if type(g.UpdateHeroTraitDictionary) == "function" then
                pcall(g.UpdateHeroTraitDictionary)
              end
            end
          end
        end
        if hasRemovedEnch then
          for i = 1, #holder.removedEnchantments do
            restoreSingleWeaponTrait(g, hero, holder.removedEnchantments[i])
          end
          if liveSpellRef ~= nil then
            clearDanglingHeroLinkedSpells(g, hero, liveSpellRef.Name)
          end
        end
        local restoreLinkedSpellTraits = (liveSpellRef == nil)
          or (type(holder.removedSlottedSpell) == "table"
            and liveSpellRef.Name == holder.removedSlottedSpell.Name)
        if restoreLinkedSpellTraits and type(holder.removedLinkedSpellTraits) == "table" then
          for i = 1, #holder.removedLinkedSpellTraits do
            restoreSingleWeaponTrait(g, hero, holder.removedLinkedSpellTraits[i])
          end
        end
        if liveSpellRef ~= nil then
          if hero.SlottedSpell ~= liveSpellRef then
            hero.SlottedSpell = liveSpellRef
            if type(g.UpdateTalentPointInvestedCache) == "function" then
              pcall(g.UpdateTalentPointInvestedCache)
            end
            if type(g.UpdateSpellActiveStatus) == "function" then
              pcall(g.UpdateSpellActiveStatus)
            end
          elseif equipUpgradeRan then
            if type(g.UpdateTalentPointInvestedCache) == "function" then
              pcall(g.UpdateTalentPointInvestedCache)
            end
            if type(g.UpdateSpellActiveStatus) == "function" then
              pcall(g.UpdateSpellActiveStatus)
            end
          end
        elseif type(holder.removedSlottedSpell) == "table" then
          hero.SlottedSpell = deepCopyTable(holder.removedSlottedSpell)
          if type(g.UpdateTalentPointInvestedCache) == "function" then
            pcall(g.UpdateTalentPointInvestedCache)
          end
          if type(g.UpdateSpellActiveStatus) == "function" then
            pcall(g.UpdateSpellActiveStatus)
          end
        end
        if type(holder.unequippedSpellWeapons) == "table" and #holder.unequippedSpellWeapons > 0 then
          local eqMap = type(g.MapState) == "table" and type(g.MapState.EquippedWeapons) == "table"
            and g.MapState.EquippedWeapons or nil
          local curSpellRef = (type(hero.SlottedSpell) == "table") and hero.SlottedSpell or nil
          local curSpellTraitName = nil
          if curSpellRef ~= nil then
            if type(curSpellRef.TraitName) == "string" and curSpellRef.TraitName ~= "" then
              curSpellTraitName = curSpellRef.TraitName
            elseif type(curSpellRef.Name) == "string" and type(g.SpellData) == "table"
              and type(g.SpellData[curSpellRef.Name]) == "table"
              and type(g.SpellData[curSpellRef.Name].TraitName) == "string" then
              curSpellTraitName = g.SpellData[curSpellRef.Name].TraitName
            end
          end
          for i = 1, #holder.unequippedSpellWeapons do
            local entry = holder.unequippedSpellWeapons[i]
            local wName = type(entry) == "table" and entry.weaponName or nil
            local tName = type(entry) == "table" and entry.traitName or nil
            local forceReequip = type(entry) == "table" and entry.forceReequip == true
            if type(wName) == "string" and wName ~= "" and (forceReequip or eqMap == nil or eqMap[wName] ~= true) then
              local traitStillActive = (tName ~= nil and heroHasWeaponTrait(g, hero, tName))
                or (curSpellTraitName ~= nil and tName == curSpellTraitName)
              local spellCompatible = (curSpellRef == nil)
                or (curSpellTraitName == nil)
                or (tName == nil)
                or (curSpellTraitName == tName)
              if traitStillActive and spellCompatible then
                local equipped = false
                if not forceReequip and type(g.EquipReferencedWeapons) == "function" and tName ~= nil
                  and type(g.GameData) == "table" and type(g.GameData.MissingPackages) == "table" then
                  local liveTrait = nil
                  if type(hero.Traits) == "table" then
                    for j = 1, #hero.Traits do
                      if type(hero.Traits[j]) == "table" and hero.Traits[j].Name == tName then
                        liveTrait = hero.Traits[j]
                        break
                      end
                    end
                  end
                  if liveTrait ~= nil then
                    local okRef = pcall(g.EquipReferencedWeapons, liveTrait)
                    if okRef and (eqMap == nil or eqMap[wName] == true) then
                      equipped = true
                    end
                  end
                end
                if not equipped and type(g.EquipWeapon) == "function" and hero.ObjectId ~= nil then
                  local okEq = pcall(g.EquipWeapon, { DestinationId = hero.ObjectId, Name = wName })
                  if okEq and eqMap ~= nil then
                    eqMap[wName] = true
                  end
                end
              end
            end
          end
        end
      elseif curWeapon ~= nil and (holder.newWeaponName == nil or curWeapon == holder.newWeaponName) then
        holder.aspectRestored = true
        reconcileHeroPrimaryWeapons(g, hero, curWeapon, holder.prevPrimaryWeapon)
        if type(g.EquipWeaponUpgrade) == "function" then
          local lastUpgrades = type(gs) == "table" and type(gs.LastWeaponUpgradeName) == "table"
            and gs.LastWeaponUpgradeName or nil
          local newAspect = (lastUpgrades ~= nil and type(lastUpgrades[curWeapon]) == "string"
            and lastUpgrades[curWeapon] ~= "") and lastUpgrades[curWeapon] or nil
          if newAspect == nil or not heroHasWeaponTrait(g, hero, newAspect) then
            pcall(g.EquipWeaponUpgrade, hero, { SkipTraitHighlight = true, SkipQuestStatusCheck = true })
          end
        end
      end
    end)
    self._restoringWeaponAspect = prevRestoring
    if co ~= nil and type(self._coAbortable) == "table" then
      self._coAbortable[co] = savedAbortable
    end
  end
  if type(seat) == "number" then
    runInSeat(self, seat, doRestore)
  else
    doRestore()
  end
end

local function cleanupCancelledPickupWeaponKit(self, g, holder)
  if type(holder) ~= "table" then return end
  if type(self._inFlightWeaponKitPickups) == "table" then
    self._inFlightWeaponKitPickups[holder] = nil
  end
  restoreInterruptedWeaponAspect(self, g, holder)
  releasePickupWeaponKitHolder(self, g, holder, true)
end

restoreWeaponShopPurchaseRollback = function(self, g, holder)
  if type(holder) ~= "table" or type(g) ~= "table" then return end
  local samePrimaryUnfinished = (holder.shopTargetWeapon ~= nil
    and holder.shopTargetWeapon == holder.prevPrimaryWeapon
    and getCurrentEquippedWeaponName(g) == holder.prevPrimaryWeapon)
  local curWriteGen = (type(self._weaponUpgradeWriteGen) == "table" and type(holder.shopTargetWeapon) == "string")
    and (self._weaponUpgradeWriteGen[holder.shopTargetWeapon] or 0) or 0
  if (holder.startRun == nil or g.CurrentRun == holder.startRun)
    and holder.skipAutoEquip ~= true
    and holder.equipFailedPreCommit == true
    and holder.startWriteGen ~= nil
    and curWriteGen == holder.startWriteGen
    and (holder.equippedNewWeapon ~= true or samePrimaryUnfinished)
    and holder.equippedNewAspect ~= true
    and holder.hadPrevLastWeaponUpgradeName == true
    and type(holder.shopTargetWeapon) == "string"
    and type(holder.shopTargetAspect) == "string" then
    local gs = type(g.GameState) == "table" and g.GameState or nil
    if type(gs) == "table" and type(gs.LastWeaponUpgradeName) == "table"
      and gs.LastWeaponUpgradeName[holder.shopTargetWeapon] == holder.shopTargetAspect then
      gs.LastWeaponUpgradeName[holder.shopTargetWeapon] = holder.prevLastWeaponUpgradeName
    end
  end
  restoreInterruptedWeaponAspect(self, g, holder)
end

cleanupCancelledWeaponShopPurchase = function(self, g, holder)
  if type(holder) ~= "table" then return end
  if type(self._inFlightWeaponShopHolders) == "table" then
    self._inFlightWeaponShopHolders[holder] = nil
  end
  restoreWeaponShopPurchaseRollback(self, g, holder)
  releaseWeaponShopActivateHolder(self, g, holder, true)
end

local function registerUseLootHolders(self, g, holder)
  if type(holder) ~= "table" then return end
  local seat = holder.seat
  local curRoomInst, curRoom, curMapState = currentRoomContext(self, g)
  local run = (type(holder.startRun) == "table" and holder.startRun)
    or (type(g) == "table" and type(g.CurrentRun) == "table" and g.CurrentRun)
    or nil

  local pKey = pickupHolderSeatKey(self, seat)
  self._useLootInputHoldersBySeat = self._useLootInputHoldersBySeat or {}
  self._useLootInputExternalBySeat = self._useLootInputExternalBySeat or {}
  self._useLootInputDeferredReleaseBySeat = self._useLootInputDeferredReleaseBySeat or {}
  local currentlyHeld = false
  local function readInput()
    currentlyHeld = currentSeatHoldsInputBlock(self, "UseLoot") == true
  end
  if type(seat) == "number" and type(g) == "table" then
    runInSeat(self, seat, readInput)
  else
    readInput()
  end
  local uHolders = self._useLootInputHoldersBySeat[pKey]
  local hasLiveInput = type(uHolders) == "table" and pruneOpenerHolderSet(self, uHolders, curRoomInst, curRoom, curMapState)
  if not currentlyHeld then
    uHolders = {}
    self._useLootInputHoldersBySeat[pKey] = uHolders
    self._useLootInputExternalBySeat[pKey] = false
    self._useLootInputDeferredReleaseBySeat[pKey] = nil
  elseif not hasLiveInput then
    uHolders = {}
    self._useLootInputHoldersBySeat[pKey] = uHolders
    self._useLootInputExternalBySeat[pKey] = true
    self._useLootInputDeferredReleaseBySeat[pKey] = nil
  end
  uHolders[holder] = true
  holder.inputSeatKey = pKey

  local sKey = protHolderSeatKey(seat)
  self._useLootProtHoldersBySeat = self._useLootProtHoldersBySeat or {}
  self._useLootProtExternalBySeat = self._useLootProtExternalBySeat or {}
  local protHolders = self._useLootProtHoldersBySeat[sKey]
  if type(protHolders) ~= "table" or not pruneOpenerHolderSet(self, protHolders, curRoomInst, curRoom, curMapState) then
    local extProt = { untargetable = false, invuln = false, immuneForce = false }
    local function readProt()
      local seatRun = (type(g) == "table" and type(g.CurrentRun) == "table" and g.CurrentRun) or run
      local hero = (type(seat) == "number" and type(self.SeatHero) == "function" and self:SeatHero(seat))
        or (seatRun and type(seatRun.Hero) == "table" and seatRun.Hero)
        or nil
      if type(hero) == "table" then
        extProt.untargetable = type(hero.UntargetableFlags) == "table" and hero.UntargetableFlags.UseLoot == true
        extProt.invuln = type(hero.InvulnerableFlags) == "table" and hero.InvulnerableFlags.UseLoot == true
        extProt.immuneForce = type(hero.ImmuneToForceFlags) == "table" and hero.ImmuneToForceFlags.UseLoot == true
      end
    end
    if type(seat) == "number" and type(g) == "table" then
      runInSeat(self, seat, readProt)
    else
      readProt()
    end
    protHolders = {}
    self._useLootProtHoldersBySeat[sKey] = protHolders
    self._useLootProtExternalBySeat[sKey] = extProt
  end
  protHolders[holder] = true
  holder.protSeatKey = sKey
end

local function releaseUseLootInputBlock(self, g, holder, shouldUnwind)
  if type(holder) ~= "table" then return end
  local doUnwindFlag = shouldUnwind ~= false
  local seat = holder.seat
  local curRoomInst, curRoom, curMapState = currentRoomContext(self, g)
  local pKey = holder.inputSeatKey or pickupHolderSeatKey(self, seat)
  local releaseInput = false
  if type(self._useLootInputHoldersBySeat) == "table" then
    local uHolders = self._useLootInputHoldersBySeat[pKey]
    if type(uHolders) == "table" then
      local wasHolder = uHolders[holder] == true
      uHolders[holder] = nil
      local hasRemaining, prunedAny = pruneOpenerHolderSet(self, uHolders, curRoomInst, curRoom, curMapState)
      if not hasRemaining then
        local extInput = type(self._useLootInputExternalBySeat) == "table"
          and self._useLootInputExternalBySeat[pKey] == true or false
        local hadDeferred = type(self._useLootInputDeferredReleaseBySeat) == "table"
          and self._useLootInputDeferredReleaseBySeat[pKey] == true or false
        self._useLootInputHoldersBySeat[pKey] = nil
        if type(self._useLootInputExternalBySeat) == "table" then
          self._useLootInputExternalBySeat[pKey] = nil
        end
        if type(self._useLootInputDeferredReleaseBySeat) == "table" then
          self._useLootInputDeferredReleaseBySeat[pKey] = nil
        end
        if not extInput and ((wasHolder and (doUnwindFlag or hadDeferred)) or prunedAny) then
          releaseInput = true
        end
      end
    end
  end
  if not releaseInput or type(g) ~= "table" then
    return
  end
  local function doRelease()
    if type(g.RemoveInputBlock) == "function" and seatHoldsInputBlockForRelease(self, "UseLoot") then
      g.RemoveInputBlock({ Name = "UseLoot" })
    end
  end
  if type(seat) == "number" then
    runInSeat(self, seat, doRelease)
  else
    doRelease()
  end
end

local function releaseUseLootProtHolders(self, g, holder, shouldUnwind)
  if type(holder) ~= "table" then return end
  local doUnwindFlag = shouldUnwind == true
  local seat = holder.seat
  local curRoomInst, curRoom, curMapState = currentRoomContext(self, g)
  local sKey = holder.protSeatKey or protHolderSeatKey(seat)
  local unwindProt = false
  local keepLiveProt = false
  local extProt = nil
  if type(self._useLootProtHoldersBySeat) == "table" then
    local protHolders = self._useLootProtHoldersBySeat[sKey]
    if type(protHolders) == "table" then
      local wasHolder = protHolders[holder] == true
      protHolders[holder] = nil
      local hasRemaining, prunedAny = pruneOpenerHolderSet(self, protHolders, curRoomInst, curRoom, curMapState)
      if hasRemaining then
        if not doUnwindFlag then
          keepLiveProt = true
          self._useLootProtDeferredBySeat = self._useLootProtDeferredBySeat or {}
          self._useLootProtDeferredBySeat[sKey] = true
        end
      else
        extProt = type(self._useLootProtExternalBySeat) == "table"
          and self._useLootProtExternalBySeat[sKey] or nil
        local hadDeferred = type(self._useLootProtDeferredBySeat) == "table"
          and self._useLootProtDeferredBySeat[sKey] == true or false
        self._useLootProtHoldersBySeat[sKey] = nil
        if type(self._useLootProtExternalBySeat) == "table" then
          self._useLootProtExternalBySeat[sKey] = nil
        end
        if type(self._useLootProtDeferredBySeat) == "table" then
          self._useLootProtDeferredBySeat[sKey] = nil
        end
        if (doUnwindFlag or (hadDeferred and holder.returnedFalse == true)) and (wasHolder or prunedAny) then
          unwindProt = true
        end
      end
    end
  end
  if (not unwindProt and not keepLiveProt) or type(g) ~= "table" then
    return
  end
  local function applyProt()
    local run = type(g.CurrentRun) == "table" and g.CurrentRun or nil
    local hero = (type(seat) == "number" and type(self.SeatHero) == "function" and self:SeatHero(seat))
      or (run and type(run.Hero) == "table" and run.Hero)
      or nil
    if type(hero) ~= "table" then return end
    if keepLiveProt then
      hero.UntargetableFlags = hero.UntargetableFlags or {}
      hero.UntargetableFlags.UseLoot = true
      if type(g.SetPlayerInvulnerable) == "function" then
        g.SetPlayerInvulnerable("UseLoot")
      else
        hero.InvulnerableFlags = hero.InvulnerableFlags or {}
        hero.InvulnerableFlags.UseLoot = true
      end
      if type(g.AddPlayerImmuneToForce) == "function" then
        g.AddPlayerImmuneToForce("UseLoot")
      else
        hero.ImmuneToForceFlags = hero.ImmuneToForceFlags or {}
        hero.ImmuneToForceFlags.UseLoot = true
      end
    elseif unwindProt then
      if not (extProt and extProt.untargetable) and type(hero.UntargetableFlags) == "table" then
        hero.UntargetableFlags.UseLoot = nil
      end
      if not (extProt and extProt.invuln) then
        if type(g.SetPlayerVulnerable) == "function" then
          g.SetPlayerVulnerable("UseLoot")
        end
        if type(hero.InvulnerableFlags) == "table" then
          hero.InvulnerableFlags.UseLoot = nil
        end
      end
      if not (extProt and extProt.immuneForce) then
        if type(g.RemovePlayerImmuneToForce) == "function" then
          g.RemovePlayerImmuneToForce("UseLoot")
        end
        if type(hero.ImmuneToForceFlags) == "table" then
          hero.ImmuneToForceFlags.UseLoot = nil
        end
      end
    end
  end
  if type(seat) == "number" then
    runInSeat(self, seat, applyProt)
  else
    applyProt()
  end
end

local function cleanupCancelledUseLoot(self, g, holder, shouldUnwindProt)
  if type(holder) ~= "table" then return end
  if holder.co ~= nil then
    cleanupInteractAnimsForCo(self, g, holder.co)
  end
  releaseUseLootInputBlock(self, g, holder, true)
  releaseUseLootProtHolders(self, g, holder, shouldUnwindProt == true)
end

local function releaseOpenerProtAndHudHolders(self, g, tracker, shouldUnwind)
  if type(tracker) ~= "table" then return end
  local doUnwindFlag = shouldUnwind ~= false
  local seat = tracker.seat
  local screenName = tracker.hudScreenName or ((tracker.kind == "talent") and "TalentScreen" or "SpellScreen")
  local curRoomInst, curRoom, curMapState = currentRoomContext(self, g)

  local unwindProt = false
  local extProt = nil
  local sKey = tracker.protSeatKey or protHolderSeatKey(seat)
  if type(self._openerProtHolders) == "table" and type(self._openerProtHolders[tracker.kind]) == "table" then
    local protHolders = self._openerProtHolders[tracker.kind][sKey]
    if type(protHolders) == "table" then
      local wasHolder = protHolders[tracker] == true
      protHolders[tracker] = nil
      local hasRemaining, prunedAny = pruneOpenerHolderSet(self, protHolders, curRoomInst, curRoom, curMapState)
      if not hasRemaining then
        local extMap = type(self._openerProtExternal) == "table" and self._openerProtExternal[tracker.kind] or nil
        extProt = type(extMap) == "table" and extMap[sKey] or nil
        self._openerProtHolders[tracker.kind][sKey] = nil
        if type(extMap) == "table" then
          extMap[sKey] = nil
        end
        if doUnwindFlag and (wasHolder or prunedAny) then
          unwindProt = true
        end
      end
    end
  end

  local unwindHud = false
  if type(self._openerHudHolders) == "table" then
    local hudHolders = self._openerHudHolders[screenName]
    if type(hudHolders) == "table" then
      local wasHolder = hudHolders[tracker] == true
      hudHolders[tracker] = nil
      local hasRemaining, prunedAny = pruneOpenerHolderSet(self, hudHolders, curRoomInst, curRoom, curMapState)
      if not hasRemaining then
        local extHud = type(self._openerHudExternal) == "table"
          and self._openerHudExternal[screenName] == true or false
        self._openerHudHolders[screenName] = nil
        if type(self._openerHudExternal) == "table" then
          self._openerHudExternal[screenName] = nil
        end
        if doUnwindFlag and (wasHolder or prunedAny) and not extHud then
          unwindHud = true
        end
      end
    end
  end

  if (not unwindProt and not unwindHud) or type(g) ~= "table" then
    return
  end

  local function doUnwind()
    if unwindProt then
      local hasLiveSameSeat
      if tracker.kind == "talent" then
        if type(seat) == "number" then
          hasLiveSameSeat = hasOtherLiveTalentScreenForSeat(self, g, tracker.screen, seat, nil)
        else
          hasLiveSameSeat = pickRemainingOpenTalentScreen(self, g, tracker.screen) ~= nil
        end
      else
        if type(seat) == "number" then
          hasLiveSameSeat = hasOtherLiveSpellScreenForSeat(self, g, tracker.screen, seat, nil)
        else
          hasLiveSameSeat = findSurvivingScreenByName(self, g, "SpellScreen", tracker.screen) ~= nil
        end
      end
      if not hasLiveSameSeat then
        if not (extProt and extProt.freeze) and type(g.UnfreezePlayerUnit) == "function"
          and seatHoldsMoveBlockForRelease(self, screenName) then
          g.UnfreezePlayerUnit(screenName)
        end
        local run = type(g.CurrentRun) == "table" and g.CurrentRun or nil
        local hero = (type(seat) == "number" and type(self.SeatHero) == "function" and self:SeatHero(seat))
          or (run and type(run.Hero) == "table" and run.Hero)
          or nil
        if type(hero) == "table" then
          if not (extProt and extProt.untargetable) and type(hero.UntargetableFlags) == "table" then
            hero.UntargetableFlags[screenName] = nil
          end
          if not (extProt and extProt.invuln) then
            if type(g.SetPlayerVulnerable) == "function" then
              g.SetPlayerVulnerable(screenName)
            end
            if type(hero.InvulnerableFlags) == "table" then
              hero.InvulnerableFlags[screenName] = nil
            end
          end
          if not (extProt and extProt.immuneForce) then
            if type(g.RemovePlayerImmuneToForce) == "function" then
              g.RemovePlayerImmuneToForce(screenName)
            end
            if type(hero.ImmuneToForceFlags) == "table" then
              hero.ImmuneToForceFlags[screenName] = nil
            end
          end
        end
      end
    end
    if unwindHud then
      local hasSurvivingAny
      if tracker.kind == "talent" then
        hasSurvivingAny = pickRemainingOpenTalentScreen(self, g, tracker.screen) ~= nil
          or findSurvivingScreenByName(self, g, "TalentScreen", tracker.screen) ~= nil
      else
        hasSurvivingAny = findSurvivingScreenByName(self, g, "SpellScreen", tracker.screen) ~= nil
      end
      if not hasSurvivingAny then
        if type(g.ShowCombatUI) == "function" then
          g.ShowCombatUI(screenName)
        elseif type(g.UnblockCombatUI) == "function" then
          g.UnblockCombatUI(screenName)
        end
      end
    end
  end
  if type(seat) == "number" then
    runInSeat(self, seat, doUnwind)
  else
    doUnwind()
  end
end

local function rollbackOpenerTalentPoints(self, g, tracker, liveScreen, openedSession)
  if type(tracker) ~= "table" or tracker.kind ~= "talent" or tracker.readOnly == true then return false end
  if tracker.consumableRecorded == true then return false end
  if tracker.pointsRolledBack == true or not tracker.hadNumTalentPoints then return false end
  local addedExtra = tonumber(tracker.addedExtra) or 0
  if addedExtra <= 0 then return false end
  local sess = openedSession or tracker.session
  local sc = liveScreen or tracker.screen
  local rolledBack = false
  local function doRollback()
    local seatRun = type(g) == "table" and type(g.CurrentRun) == "table" and g.CurrentRun or nil
    if type(seatRun) ~= "table" then return end
    if tracker.startRun ~= nil and seatRun ~= tracker.startRun then
      tracker.pointsRolledBack = true
      return
    end
    local curInvested = tonumber(seatRun.InvestedTalentPoints) or 0
    local investedInCall = (type(sess) == "table" and sess.consumed == true)
      or (type(sc) == "table" and (curInvested ~= tracker.prevInvestedTalentPoints
        or sc._h2tBaseConsumed == true
        or (type(sc.QueuedTalents) == "table" and next(sc.QueuedTalents) ~= nil)))
    if not investedInCall then
      local curPts = tonumber(seatRun.NumTalentPoints) or 0
      seatRun.NumTalentPoints = math.max(0, curPts - addedExtra)
      tracker.pointsRolledBack = true
      rolledBack = true
    end
  end
  if type(tracker.seat) == "number" and type(g) == "table" then
    runInSeat(self, tracker.seat, doRollback)
  else
    doRollback()
  end
  return rolledBack
end

local function unwindOpenerPreScreenEffects(self, g, tracker)
  if type(tracker) ~= "table" then return end
  releaseOpenerPickupAndTimerBlocks(self, g, tracker, true)
  releaseOpenerProtAndHudHolders(self, g, tracker, true)
end

local teardownFailedUpgradeChoiceMenu

local function cleanupCancelledInFlightOpener(self, g, tracker)
  if type(tracker) ~= "table" then return end
  if tracker.kind == "boon" then
    local curRoomInst, curRoom, curMapState = currentRoomContext(self, g)
    local isStale = isInFlightEntryStale(tracker, curRoomInst, curRoom, curMapState)
    if isStale then
      if type(tracker.screen) == "table" then
        tracker.screen.Closing = true
        tracker.screen.KeepOpen = false
        tracker.screen._h2tScreenClosedOnce = true
      end
      return
    end
    if type(teardownFailedUpgradeChoiceMenu) == "function" then
      teardownFailedUpgradeChoiceMenu(self, g, tracker, false)
    end
    return
  end
  if tracker.kind == "talent" and not tracker.readOnly and tracker.screen == nil
    and tracker.consumableRecorded ~= true then
    rollbackOpenerTalentPoints(self, g, tracker, nil, tracker.session)
  end
  if type(tracker.session) == "table" then
    tracker.session.openedInCall = false
    tracker.session.awaitingScreen = false
    tracker.session.baseAvailable = false
    tracker.session.consumed = true
    tracker.session.closed = true
    if type(tracker.seat) == "number" and type(self.seatTalentSessions) == "table"
      and self.seatTalentSessions[tracker.seat] == tracker.session then
      self.seatTalentSessions[tracker.seat] = nil
    end
  end
  unwindOpenerPreScreenEffects(self, g, tracker)
end

local function cleanupCancelledInFlightSpellAccept(self, g, sc, entry)
  if type(g) ~= "table" then return end
  local seat = (type(entry) == "table" and entry.seat)
    or (type(sc) == "table" and (sc._h2tSpellOfferSeat or sc._h2tScreenOwnerSeat or sc.seat or sc.Seat))
    or nil
  local function doCleanup()
    if type(g.RemoveInputBlock) == "function" then
      local usePerSeatInput = type(self.seatBlock) == "table" and type(seat) == "number"
      local hasOtherInFlight
      if usePerSeatInput then
        hasOtherInFlight = hasInFlightLocalSpellAcceptForSeat(self, g, seat, sc)
      else
        hasOtherInFlight = hasInFlightLocalSpellAccept(self, g, sc)
      end
      if not hasOtherInFlight and seatHoldsInputBlockForRelease(self, "AcceptAndCloseSpellScreen") then
        g.RemoveInputBlock({ Name = "AcceptAndCloseSpellScreen" })
      end
    end
    if type(g.UnfreezePlayerUnit) == "function" and seatHoldsMoveBlockForRelease(self, "SpellScreen") then
      local hasLive
      if type(seat) == "number" then
        hasLive = hasOtherLiveSpellScreenForSeat(self, g, sc, seat, nil)
      else
        hasLive = findSurvivingScreenByName(self, g, "SpellScreen", sc) ~= nil
      end
      if not hasLive then
        g.UnfreezePlayerUnit("SpellScreen")
      end
    end
  end
  if type(seat) == "number" then
    runInSeat(self, seat, doCleanup)
  else
    doCleanup()
  end
end

local function pruneStaleInFlightTable(self, g, tbl, closedKey, flagKey, curRoomInst, curRoom, curMapState, onStale)
  if type(tbl) ~= "table" then return end
  local staleItems = nil
  for sc, entry in pairs(tbl) do
    local isStale = isInFlightEntryStale(entry, curRoomInst, curRoom, curMapState)
    if entry == nil or entry == false or type(sc) ~= "table"
      or sc[closedKey] == true
      or isStale then
      tbl[sc] = nil
      if type(sc) == "table" then
        sc[flagKey] = nil
      end
      if isStale and type(onStale) == "function" then
        staleItems = staleItems or {}
        staleItems[#staleItems + 1] = { sc = sc, entry = entry }
      end
    end
  end
  if staleItems ~= nil then
    for i = 1, #staleItems do
      onStale(self, g, staleItems[i].sc, staleItems[i].entry)
    end
  end
end

local function pruneStaleRoomProgressionState(self, g)
  if type(g) ~= "table" then return end
  local curRoomInst, curRoom, curMapState = currentRoomContext(self, g)
  pruneStaleInFlightTable(
    self, g, self._inFlightLocalSpellAccepts, "_h2tSpellScreenClosed", "_h2tSpellLocalAcceptInFlight",
    curRoomInst, curRoom, curMapState, cleanupCancelledInFlightSpellAccept
  )
  pruneStaleInFlightTable(
    self, g, self._inFlightLocalTalentCloses, "_h2tTalentScreenClosed", "_h2tTryCloseActive",
    curRoomInst, curRoom, curMapState, nil
  )
  local staleOpeners = nil
  if type(self._inFlightOpeners) == "table" then
    for tr in pairs(self._inFlightOpeners) do
      if type(tr) ~= "table" or isInFlightEntryStale(tr, curRoomInst, curRoom, curMapState) then
        self._inFlightOpeners[tr] = nil
        if type(tr) == "table" then
          staleOpeners = staleOpeners or {}
          staleOpeners[#staleOpeners + 1] = tr
        end
      end
    end
  end
  local stalePickups = nil
  if type(self._inFlightPickupPresentations) == "table" then
    for tok in pairs(self._inFlightPickupPresentations) do
      if type(tok) ~= "table" or isInFlightEntryStale(tok, curRoomInst, curRoom, curMapState) then
        self._inFlightPickupPresentations[tok] = nil
        if type(tok) == "table" then
          stalePickups = stalePickups or {}
          stalePickups[#stalePickups + 1] = tok
        end
      end
    end
  end
  local staleLootPickups = nil
  if type(self._inFlightLootPickups) == "table" then
    for h in pairs(self._inFlightLootPickups) do
      if type(h) ~= "table" or isInFlightEntryStale(h, curRoomInst, curRoom, curMapState) then
        self._inFlightLootPickups[h] = nil
        if type(h) == "table" then
          staleLootPickups = staleLootPickups or {}
          staleLootPickups[#staleLootPickups + 1] = h
        end
      end
    end
  end
  local staleUseLoots = nil
  if type(self._inFlightUseLoots) == "table" then
    for h in pairs(self._inFlightUseLoots) do
      if type(h) ~= "table" or isInFlightEntryStale(h, curRoomInst, curRoom, curMapState) then
        self._inFlightUseLoots[h] = nil
        if type(h) == "table" then
          staleUseLoots = staleUseLoots or {}
          staleUseLoots[#staleUseLoots + 1] = h
        end
      end
    end
  end
  local staleInteractAnims = nil
  if type(self._inFlightInteractAnims) == "table" then
    for tok in pairs(self._inFlightInteractAnims) do
      if type(tok) ~= "table" or isInFlightEntryStale(tok, curRoomInst, curRoom, curMapState) then
        self._inFlightInteractAnims[tok] = nil
        if type(tok) == "table" then
          staleInteractAnims = staleInteractAnims or {}
          staleInteractAnims[#staleInteractAnims + 1] = tok
        end
      end
    end
  end
  local staleWeaponKitPickups = nil
  if type(self._inFlightWeaponKitPickups) == "table" then
    for h in pairs(self._inFlightWeaponKitPickups) do
      if type(h) ~= "table"
        or isInFlightEntryStale(h, curRoomInst, curRoom, curMapState)
        or (type(h.co) == "thread" and coroutine.status(h.co) == "dead") then
        self._inFlightWeaponKitPickups[h] = nil
        if type(h) == "table" then
          staleWeaponKitPickups = staleWeaponKitPickups or {}
          staleWeaponKitPickups[#staleWeaponKitPickups + 1] = h
        end
      end
    end
  end
  local staleWeaponShops = nil
  if type(self._inFlightWeaponShopHolders) == "table" then
    for h in pairs(self._inFlightWeaponShopHolders) do
      if type(h) ~= "table"
        or isInFlightEntryStale(h, curRoomInst, curRoom, curMapState)
        or (type(h.co) == "thread" and coroutine.status(h.co) == "dead") then
        self._inFlightWeaponShopHolders[h] = nil
        if type(h) == "table" then
          staleWeaponShops = staleWeaponShops or {}
          staleWeaponShops[#staleWeaponShops + 1] = h
        end
      end
    end
  end
  if staleOpeners ~= nil then
    for i = 1, #staleOpeners do
      cleanupCancelledInFlightOpener(self, g, staleOpeners[i])
    end
  end
  if stalePickups ~= nil then
    for i = 1, #stalePickups do
      releaseOpenerPickupAndTimerBlocks(self, g, stalePickups[i], true)
    end
  end
  if staleLootPickups ~= nil then
    for i = 1, #staleLootPickups do
      cleanupCancelledHandleLootPickup(self, g, staleLootPickups[i], false)
    end
  end
  if staleUseLoots ~= nil then
    for i = 1, #staleUseLoots do
      cleanupCancelledUseLoot(self, g, staleUseLoots[i], false)
    end
  end
  if staleInteractAnims ~= nil then
    for i = 1, #staleInteractAnims do
      cleanupCancelledInteractAnim(self, g, staleInteractAnims[i])
    end
  end
  if staleWeaponKitPickups ~= nil then
    for i = 1, #staleWeaponKitPickups do
      cleanupCancelledPickupWeaponKit(self, g, staleWeaponKitPickups[i])
    end
  end
  if staleWeaponShops ~= nil then
    for i = 1, #staleWeaponShops do
      cleanupCancelledWeaponShopPurchase(self, g, staleWeaponShops[i])
    end
  end
  if type(self._unhookedBlockClaims) == "table" then
    local staleUnhooked = nil
    for rec in pairs(self._unhookedBlockClaims) do
      if not isUnhookedClaimLive(rec, curRoomInst, curRoom, curMapState) then
        self._unhookedBlockClaims[rec] = nil
        if type(rec) == "table" then
          rec.active = false
          local co = type(rec.coRef) == "table" and rec.coRef.co or nil
          if co ~= nil and coroutine.status(co) == "dead" and type(self._coUnhookedWeaponKit) == "table"
            and self._coUnhookedWeaponKit[co] == rec then
            self._coUnhookedWeaponKit[co] = nil
          end
          staleUnhooked = staleUnhooked or {}
          staleUnhooked[#staleUnhooked + 1] = rec
        end
      end
    end
    if staleUnhooked ~= nil then
      for i = 1, #staleUnhooked do
        cleanupUnhookedBlockClaim(self, g, staleUnhooked[i])
      end
    end
  end
  local roomChanged = isRoomTagStale(
    self._lastProgRoomInst, self._lastProgRoom, self._lastProgMapState,
    curRoomInst, curRoom, curMapState
  )
  if not roomChanged then
    if self._lastProgRoomInst == nil and curRoomInst ~= nil then self._lastProgRoomInst = curRoomInst end
    if self._lastProgRoom == nil and curRoom ~= nil then self._lastProgRoom = curRoom end
    if self._lastProgMapState == nil and curMapState ~= nil then self._lastProgMapState = curMapState end
    return
  end
  self._lastProgRoomInst = curRoomInst
  self._lastProgRoom = curRoom
  self._lastProgMapState = curMapState

  if type(self._screenOrderList) == "table" then
    local removedAny = false
    for i = #self._screenOrderList, 1, -1 do
      local entry = self._screenOrderList[i]
      local sc = type(entry) == "table" and entry.screen or nil
      local stale = type(entry) ~= "table"
        or isRoomTagStale(
          entry.roomInst or (type(sc) == "table" and sc._h2tScreenRoomInst or nil),
          entry.room or (type(sc) == "table" and sc._h2tScreenRoom or nil),
          entry.mapState or (type(sc) == "table" and sc._h2tScreenMapState or nil),
          curRoomInst, curRoom, curMapState
        )
        or (type(sc) == "table" and (type(g.ActiveScreens) ~= "table" or g.ActiveScreens[entry.name] ~= sc))
      if stale then
        table.remove(self._screenOrderList, i)
        removedAny = true
      end
    end
    if removedAny then
      rebuildGameScreenOrder(self, g)
    end
  end

  if type(self.seatSpellOfferStack) == "table" then
    for s, stack in pairs(self.seatSpellOfferStack) do
      if type(stack) == "table" then
        for i = #stack, 1, -1 do
          local entry = stack[i]
          if type(entry) ~= "table"
            or isRoomTagStale(entry.roomInst, entry.room, entry.mapState, curRoomInst, curRoom, curMapState) then
            if type(entry) == "table" then entry.consumed = true end
            table.remove(stack, i)
          end
        end
        if #stack == 0 then self.seatSpellOfferStack[s] = nil end
      end
    end
  end

  if type(self.seatSpellOffers) == "table" then
    for s, offer in pairs(self.seatSpellOffers) do
      if type(offer) == "table"
        and isRoomTagStale(offer.roomInst, offer.room, offer.mapState, curRoomInst, curRoom, curMapState) then
        offer.consumed = true
        self.seatSpellOffers[s] = nil
      end
    end
  end

  if type(self.talentScreenStack) == "table" then
    for i = #self.talentScreenStack, 1, -1 do
      local sc = self.talentScreenStack[i]
      if not isAnyTalentScreenLive(sc, curRoomInst, curRoom, curMapState) then
        table.remove(self.talentScreenStack, i)
      end
    end
  end

  if type(self.openTalentScreens) == "table" then
    for s, sc in pairs(self.openTalentScreens) do
      if not isTalentScreenLive(sc, curRoomInst, curRoom, curMapState) then
        self.openTalentScreens[s] = nil
      end
    end
  end

  if type(self.seatTalentSessions) == "table" then
    for s, sess in pairs(self.seatTalentSessions) do
      if type(sess) == "table"
        and isRoomTagStale(sess.roomInst, sess.room, sess.mapState, curRoomInst, curRoom, curMapState) then
        sess.baseAvailable = false
        sess.closed = true
        sess.openedInCall = false
        self.seatTalentSessions[s] = nil
      end
    end
  end

  if self._pendingExitUnlockRoom ~= nil and curRoom ~= nil and self._pendingExitUnlockRoom ~= curRoom then
    self._pendingExitUnlockRoom = nil
  end
end

hasInFlightLocalSpellAccept = function(self, g, excludeScreen)
  if type(self._inFlightLocalSpellAccepts) ~= "table" then return false end
  if g == nil and type(rom) == "table" then g = rom.game end
  local curRoomInst, curRoom, curMapState = currentRoomContext(self, g)
  pruneStaleInFlightTable(
    self, g, self._inFlightLocalSpellAccepts, "_h2tSpellScreenClosed", "_h2tSpellLocalAcceptInFlight",
    curRoomInst, curRoom, curMapState, cleanupCancelledInFlightSpellAccept
  )
  for sc in pairs(self._inFlightLocalSpellAccepts) do
    if sc ~= excludeScreen then
      return true
    end
  end
  return false
end

hasInFlightLocalSpellAcceptForSeat = function(self, g, seat, excludeScreen)
  if type(self._inFlightLocalSpellAccepts) ~= "table" then return false end
  if g == nil and type(rom) == "table" then g = rom.game end
  local curRoomInst, curRoom, curMapState = currentRoomContext(self, g)
  pruneStaleInFlightTable(
    self, g, self._inFlightLocalSpellAccepts, "_h2tSpellScreenClosed", "_h2tSpellLocalAcceptInFlight",
    curRoomInst, curRoom, curMapState, cleanupCancelledInFlightSpellAccept
  )
  for sc, entry in pairs(self._inFlightLocalSpellAccepts) do
    if sc ~= excludeScreen then
      local scSeat = (type(entry) == "table" and entry.seat)
        or (type(sc) == "table" and (sc._h2tSpellOfferSeat or sc._h2tScreenOwnerSeat or sc.seat or sc.Seat))
        or nil
      if seat == nil or scSeat == nil or scSeat == seat then
        return true
      end
    end
  end
  return false
end

local function hasInFlightLocalTalentClose(self, g, excludeScreen)
  if type(self._inFlightLocalTalentCloses) ~= "table" then return false end
  if g == nil and type(rom) == "table" then g = rom.game end
  local curRoomInst, curRoom, curMapState = currentRoomContext(self, g)
  local found = false
  for sc, entry in pairs(self._inFlightLocalTalentCloses) do
    if entry == nil or entry == false or type(sc) ~= "table"
      or sc._h2tTalentScreenClosed == true
      or isInFlightEntryStale(entry, curRoomInst, curRoom, curMapState) then
      self._inFlightLocalTalentCloses[sc] = nil
      if type(sc) == "table" then sc._h2tTryCloseActive = nil end
    elseif sc ~= excludeScreen then
      found = true
    end
  end
  return found
end

local function hasAnyOpenTalentOrSpellScreen(self, g, excludeScreen)
  if hasInFlightLocalSpellAccept(self, g, excludeScreen) then
    return true
  end
  if hasInFlightLocalTalentClose(self, g, excludeScreen) then
    return true
  end
  if pickRemainingOpenTalentScreen(self, g, excludeScreen) ~= nil then
    return true
  end
  if findSurvivingScreenByName(self, g, "SpellScreen", excludeScreen) ~= nil then
    return true
  end
  if type(g) == "table" and type(g.ActiveScreens) == "table" then
    local curRoomInst, curRoom, curMapState = currentRoomContext(self, g)
    local activeTalent = g.ActiveScreens.TalentScreen
    if type(activeTalent) == "table" and activeTalent ~= excludeScreen
      and isAnyTalentScreenLive(activeTalent, curRoomInst, curRoom, curMapState) then
      return true
    end
  end
  return false
end

local function hasAnyActiveScreen(g)
  if type(g) ~= "table" then return false end
  if type(g.ActiveScreens) == "table" and next(g.ActiveScreens) ~= nil then
    return true
  end
  if type(g.ActiveScreenOrder) == "table" and #g.ActiveScreenOrder > 0 then
    return true
  end
  if type(g.ScreenOrder) == "table" and #g.ScreenOrder > 0 then
    return true
  end
  return false
end

-- Retail SpellScreenLogic.lua:400-402 & TalentScreenLogic.lua:589-591 exit unlock check.
-- Retail UnlockRoomExits (RoomLogic.lua:3778-3845) calls wait(), so dispatch via g.thread
-- when available to keep the authority frame strictly non-yielding.
-- If unlocking is deferred by a still-open screen (e.g. a ReadOnly TalentScreen or
-- TraitTrayScreen), record `self._pendingExitUnlockRoom` so closing that screen retries it.
local function unlockRoomExitsIfReady(self, g, run, room)
  if type(g) ~= "table" or type(room) ~= "table" then
    return false
  end
  pruneStaleRoomProgressionState(self, g)
  if self._pendingExitUnlockRoom ~= nil and self._pendingExitUnlockRoom ~= room then
    self._pendingExitUnlockRoom = nil
  end
  if room.ExitsUnlocked == true then
    if self._pendingExitUnlockRoom == room then
      self._pendingExitUnlockRoom = nil
    end
    return false
  end
  if hasAnyOpenTalentOrSpellScreen(self, g) then
    self._pendingExitUnlockRoom = room
    return false
  end
  if type(g.CheckRoomExitsReady) ~= "function" or type(g.UnlockRoomExits) ~= "function" then
    return false
  end
  if g.CheckRoomExitsReady(room) ~= true then
    if hasAnyActiveScreen(g) then
      self._pendingExitUnlockRoom = room
    elseif self._pendingExitUnlockRoom == room then
      self._pendingExitUnlockRoom = nil
    end
    return false
  end
  if self._pendingExitUnlockRoom == room then
    self._pendingExitUnlockRoom = nil
  end
  if type(g.thread) == "function" then
    g.thread(g.UnlockRoomExits, run, room)
  else
    g.UnlockRoomExits(run, room)
  end
  return true
end

local function retryPendingExitUnlock(self, g)
  if self._pendingExitUnlockRoom == nil or type(g) ~= "table" or type(g.CurrentRun) ~= "table" then
    return false
  end
  local curRoom = g.CurrentRun.CurrentRoom
  if curRoom ~= self._pendingExitUnlockRoom then
    self._pendingExitUnlockRoom = nil
    return false
  end
  if curRoom.ExitsUnlocked == true then
    self._pendingExitUnlockRoom = nil
    return false
  end
  if hasAnyOpenTalentOrSpellScreen(self, g) then
    return false
  end
  return unlockRoomExitsIfReady(self, g, g.CurrentRun, curRoom)
end

-- Release retail SpellScreen hero/UI/input state (SpellScreenLogic.lua:35-49, 337-358).
-- Idempotent via `screen._h2tSpellScreenReleased` so repeated close/guard paths run once.
local function releaseSpellScreenState(self, g, screen)
  if type(screen) ~= "table" then return end
  screen._h2tSpellOfferConsumed = true
  screen.Closing = true
  screen.KeepOpen = false
  if screen._h2tSpellScreenReleased == true then return end
  screen._h2tSpellScreenReleased = true
  if type(g) ~= "table" then return end

  local screenName = (type(screen.Name) == "string" and screen.Name ~= "" and screen.Name) or "SpellScreen"
  local hasOtherScreen = hasAnyActiveScreen(g) or hasAnyOpenTalentOrSpellScreen(self, g, screen)
  if not hasOtherScreen then
    if type(g.SetConfigOption) == "function" then
      pcall(g.SetConfigOption, { Name = "FreeFormSelectWrapY", Value = false })
      pcall(g.SetConfigOption, { Name = "ExclusiveInteractGroup", Value = nil })
    end
    if type(g.AltAspectRatioFramesHide) == "function" then
      pcall(g.AltAspectRatioFramesHide)
    end
  end

  local ownerSeat, ownerHero = resolveSpellScreenOwnerSeatAndHero(self, g, screen)
  local hasOtherSameSeat = hasOtherLiveSpellScreenForSeat(self, g, screen, ownerSeat, ownerHero)
  if hasOtherSameSeat then
    restoreSameSeatSpellProtectionsIfLive(self, g, screen)
    restoreSameSeatSpellFreezeIfLive(self, g, screen)
  else
    local function clearHeroProtections(hero)
      if type(hero) ~= "table" then return end
      if type(hero.UntargetableFlags) == "table" then
        hero.UntargetableFlags[screenName] = nil
      end
      if type(g.SetPlayerVulnerable) == "function" then
        pcall(g.SetPlayerVulnerable, screenName)
      end
      if type(hero.InvulnerableFlags) == "table" then
        hero.InvulnerableFlags[screenName] = nil
      end
      if type(g.RemovePlayerImmuneToForce) == "function" then
        pcall(g.RemovePlayerImmuneToForce, screenName)
      end
      if type(hero.ImmuneToForceFlags) == "table" then
        hero.ImmuneToForceFlags[screenName] = nil
      end
    end
    local run = type(g.CurrentRun) == "table" and g.CurrentRun or nil
    local hero = ownerHero or (run and type(run.Hero) == "table" and run.Hero) or nil
    if hero then
      if run and run.Hero == hero then
        clearHeroProtections(hero)
      elseif type(ownerSeat) == "number" then
        runInSeat(self, ownerSeat, function()
          clearHeroProtections(hero)
        end)
      else
        clearHeroProtections(hero)
      end
    end
    local function unfreezeOwner()
      if type(g.UnfreezePlayerUnit) == "function" and currentSeatHoldsBlock(self, screenName) ~= false then
        pcall(g.UnfreezePlayerUnit, screenName)
      end
    end
    if type(ownerSeat) == "number" then
      runInSeat(self, ownerSeat, unfreezeOwner)
    else
      unfreezeOwner()
    end
  end
  if type(g.RemoveInputBlock) == "function" then
    local function releaseAcceptBlock()
      local usePerSeatInput = type(self.seatBlock) == "table" and type(ownerSeat) == "number"
      local hasOtherInFlight
      if usePerSeatInput then
        hasOtherInFlight = hasInFlightLocalSpellAcceptForSeat(self, g, ownerSeat, screen)
      else
        hasOtherInFlight = hasInFlightLocalSpellAccept(self, g, screen)
      end
      if not hasOtherInFlight and seatHoldsInputBlockForRelease(self, "AcceptAndCloseSpellScreen") then
        pcall(g.RemoveInputBlock, { Name = "AcceptAndCloseSpellScreen" })
      end
    end
    if type(ownerSeat) == "number" then
      runInSeat(self, ownerSeat, releaseAcceptBlock)
    else
      releaseAcceptBlock()
    end
  end
  if findSurvivingScreenByName(self, g, screenName, screen) == nil then
    if screen._h2tScreenClosedOnce ~= true then
      if type(g.DisableGamepadCursor) == "function" then
        pcall(g.DisableGamepadCursor, screenName)
      end
      if type(g.UnzeroMouseTether) == "function" then
        pcall(g.UnzeroMouseTether, screenName)
      end
      if type(g.RemoveTimerBlock) == "function" and type(g.CurrentRun) == "table" then
        pcall(g.RemoveTimerBlock, g.CurrentRun, screenName)
      end
    end
    if type(g.ShowCombatUI) == "function" then
      pcall(g.ShowCombatUI, screenName)
    elseif type(g.UnblockCombatUI) == "function" then
      pcall(g.UnblockCombatUI, screenName)
    end
  end
  if type(g.notifyExistingWaiters) == "function" then
    if type(g.UIData) == "table" and g.UIData.SpellMenuId ~= nil then
      pcall(g.notifyExistingWaiters, g.UIData.SpellMenuId)
    end
    pcall(g.notifyExistingWaiters, "ScreenInput" .. screenName)
  end
end

local function closeConsumedSpellScreen(self, g, screen, forceDetach)
  if type(screen) ~= "table" then return end
  screen._h2tSpellOfferConsumed = true
  screen.Closing = true
  screen.KeepOpen = false
  if type(g) ~= "table" then return end
  syncScreenOrderFromGame(self, g)
  local wasTopScreen = isScreenTopOfOrder(self, g, screen)
  local hasCloseApi = type(g.OnScreenCloseStarted) == "function"
    or type(g.CloseScreen) == "function"
    or type(g.OnScreenCloseFinished) == "function"
  if screen._h2tSpellScreenClosed ~= true then
    screen._h2tSpellScreenClosed = true
    local hasSurvivingSpell = findSurvivingScreenByName(self, g, "SpellScreen", screen) ~= nil
    if wasTopScreen and not hasSurvivingSpell and type(g.SetConfigOption) == "function" then
      g.SetConfigOption({ Name = "FreeFormSelectWrapY", Value = false })
      g.SetConfigOption({ Name = "ExclusiveInteractGroup", Value = nil })
    end
    if type(g.OnScreenCloseStarted) == "function" and screen._h2tCloseStartedOnce ~= true then
      g.OnScreenCloseStarted(screen)
    end
    screen._h2tCloseStartedOnce = true
    if type(g.Destroy) == "function" and type(screen.Source) == "table" and screen.Source.ObjectId ~= nil then
      g.Destroy({ Id = screen.Source.ObjectId })
    end
    pcall(destroyScreenUiComponents, g, screen)
    if forceDetach == true or hasCloseApi then
      detachSpellScreen(g, screen)
    end
    if type(g.OnScreenCloseFinished) == "function" and screen._h2tScreenClosedOnce ~= true then
      g.OnScreenCloseFinished(screen)
    end
    screen._h2tScreenClosedOnce = true
    recordScreenClosed(self, g, screen)
    releaseSpellScreenState(self, g, screen)
    restoreSameSeatSpellProtectionsIfLive(self, g, screen)
    restoreSameSeatSpellFreezeIfLive(self, g, screen)
  else
    recordScreenClosed(self, g, screen)
    releaseSpellScreenState(self, g, screen)
    if forceDetach == true then
      detachSpellScreen(g, screen)
    end
    restoreSameSeatSpellProtectionsIfLive(self, g, screen)
    restoreSameSeatSpellFreezeIfLive(self, g, screen)
  end
end

-- Release retail TalentScreen hero/UI/input state (TalentScreenLogic.lua:9-15, 535-588).
-- Strictly non-yielding and idempotent via `screen._h2tTalentScreenReleased`.
local function releaseTalentScreenState(self, g, screen)
  if type(screen) ~= "table" then return end
  screen._h2tTalentSessionConsumed = true
  screen._h2tBaseConsumed = true
  screen.AllInvested = true
  screen.Closing = true
  screen.KeepOpen = false
  if screen._h2tTalentScreenReleased == true then return end
  screen._h2tTalentScreenReleased = true
  if type(g) ~= "table" then return end

  local screenName = (type(screen.Name) == "string" and screen.Name ~= "" and screen.Name) or "TalentScreen"
  local hasOtherScreen = hasAnyActiveScreen(g) or hasAnyOpenTalentOrSpellScreen(self, g, screen)
  if not hasOtherScreen then
    if type(g.SetConfigOption) == "function" then
      pcall(g.SetConfigOption, { Name = "FreeFormSelectWrapY", Value = false })
      pcall(g.SetConfigOption, { Name = "ExclusiveInteractGroup", Value = nil })
    end
    if type(g.AltAspectRatioFramesHide) == "function" then
      pcall(g.AltAspectRatioFramesHide)
    end
  end

  local run = type(g.CurrentRun) == "table" and g.CurrentRun or nil
  if type(screen.Source) == "table" and run and run.AllSpellInvestedCache then
    screen.Source.CanDuplicate = false
  end

  local ownerSeat, ownerHero = resolveTalentScreenOwnerSeatAndHero(self, g, screen)
  local hero = ownerHero or (run and type(run.Hero) == "table" and run.Hero) or nil
  if hero then
    local function clearHeroProtections(h)
      if type(h.UntargetableFlags) == "table" then
        h.UntargetableFlags[screenName] = nil
      end
      if type(g.SetPlayerVulnerable) == "function" then
        pcall(g.SetPlayerVulnerable, screenName)
      end
      if type(h.InvulnerableFlags) == "table" then
        h.InvulnerableFlags[screenName] = nil
      end
      if type(g.RemovePlayerImmuneToForce) == "function" then
        pcall(g.RemovePlayerImmuneToForce, screenName)
      end
      if type(h.ImmuneToForceFlags) == "table" then
        h.ImmuneToForceFlags[screenName] = nil
      end
    end
    if run and run.Hero == hero then
      clearHeroProtections(hero)
    elseif type(ownerSeat) == "number" then
      runInSeat(self, ownerSeat, function()
        clearHeroProtections(hero)
      end)
    else
      clearHeroProtections(hero)
    end
  end

  if type(g.UnfreezePlayerUnit) == "function"
    and not hasOtherLiveTalentScreenForSeat(self, g, screen, ownerSeat, ownerHero) then
    local function unfreezeOwner()
      if currentSeatHoldsBlock(self, screenName) ~= false then
        pcall(g.UnfreezePlayerUnit, screenName)
      end
    end
    if type(ownerSeat) == "number" then
      runInSeat(self, ownerSeat, unfreezeOwner)
    else
      unfreezeOwner()
    end
  end
  if pickRemainingOpenTalentScreen(self, g, screen) == nil
    and findSurvivingScreenByName(self, g, screenName, screen) == nil then
    if screen._h2tScreenClosedOnce ~= true then
      if type(g.DisableGamepadCursor) == "function" then
        pcall(g.DisableGamepadCursor, screenName)
      end
      if type(g.UnzeroMouseTether) == "function" then
        pcall(g.UnzeroMouseTether, screenName)
      end
      if type(g.RemoveTimerBlock) == "function" and type(g.CurrentRun) == "table" then
        pcall(g.RemoveTimerBlock, g.CurrentRun, screenName)
      end
    end
    if not hasSurvivingLiveScreenForHudFlag(self, g, screenName) then
      if type(g.ShowCombatUI) == "function" then
        pcall(g.ShowCombatUI, screenName)
      elseif type(g.UnblockCombatUI) == "function" then
        pcall(g.UnblockCombatUI, screenName)
      end
    end
  end
  if type(g.notifyExistingWaiters) == "function" then
    if type(g.UIData) == "table" and g.UIData.TalentMenuId ~= nil then
      pcall(g.notifyExistingWaiters, g.UIData.TalentMenuId)
    end
    pcall(g.notifyExistingWaiters, "ScreenInput" .. screenName)
  end
end

local function isTalentTreeComplete(talents)
  if type(talents) ~= "table" then return false end
  local hasNode = false
  for _, column in ipairs(talents) do
    if type(column) == "table" then
      for _, talent in pairs(column) do
        if type(talent) == "table" then
          hasNode = true
          if talent.Invested ~= true and talent.QueuedInvested ~= true then
            return false
          end
        end
      end
    end
  end
  return hasNode
end

local function hasTalentButtonComponents(screen, talents)
  local comps = type(screen) == "table" and type(screen.Components) == "table" and screen.Components or nil
  if not comps or type(talents) ~= "table" then return false end
  local count = 0
  for i, column in ipairs(talents) do
    if type(column) == "table" then
      for s, node in pairs(column) do
        if type(node) == "table" then
          local obj = comps["TalentObject" .. i .. "_" .. s]
          if type(obj) ~= "table" or type(obj.Data) ~= "table" then
            return false
          end
          count = count + 1
        end
      end
    end
  end
  return count > 0
end

-- Non-yielding refresh of a still-open TalentScreen after an incomplete-tree pick
-- (TalentScreenLogic.lua:269-278, 287-394): updates dependent button.Valid flags
-- and remaining TalentPointText without teleporting the host cursor.
local function refreshOpenTalentScreen(g, screen, talents, payGold)
  if type(g) ~= "table" or type(screen) ~= "table" then return end
  if screen.ReadOnly == true or screen.Closing == true or screen._h2tTalentSessionConsumed == true then
    return
  end
  if type(g.UpdateTalentButtons) == "function" and hasTalentButtonComponents(screen, talents) then
    g.UpdateTalentButtons(screen, true)
  end
  if not payGold and type(g.UpdateAdditionalTalentPointButton) == "function"
    and type(screen.Components) == "table"
    and type(screen.Components.TalentPointText) == "table" then
    g.UpdateAdditionalTalentPointButton(screen)
  end
end

local function dispatchTalentAcquireFunction(g, baseTraitData, traitData)
  local acquireFnName = (type(baseTraitData) == "table" and baseTraitData.AcquireFunctionName)
    or (type(traitData) == "table" and traitData.AcquireFunctionName)
    or nil
  if type(acquireFnName) ~= "string" or acquireFnName == "" then return end
  local acquireArgs = (type(baseTraitData) == "table" and baseTraitData.AcquireFunctionArgs)
    or (type(traitData) == "table" and traitData.AcquireFunctionArgs)
    or nil
  if type(g.CallFunctionName) == "function" then
    if type(g.thread) == "function" then
      g.thread(g.CallFunctionName, acquireFnName, acquireArgs, traitData)
    else
      g.CallFunctionName(acquireFnName, acquireArgs, traitData)
    end
  elseif type(g[acquireFnName]) == "function" then
    if type(g.thread) == "function" then
      g.thread(g[acquireFnName], acquireArgs, traitData)
    else
      g[acquireFnName](acquireArgs, traitData)
    end
  end
end

-- Retail TalentScreenLogic.lua:520-533 trait grant / repeatable level-up parity.
local function applyTalentTraitGrant(g, hero, talentInfo)
  if type(g) ~= "table" or type(talentInfo) ~= "table" then return end
  local traitName = talentInfo.Name
  if type(traitName) ~= "string" or traitName == "" then return end
  local baseTraitData = type(g.TraitData) == "table" and g.TraitData[traitName] or nil
  if type(baseTraitData) == "table" and baseTraitData.IsDuoBoon
    and type(hero) == "table" and type(hero.SlottedSpell) == "table" then
    hero.SlottedSpell.ObtainedDuoTalent = true
  end
  if type(g.HeroHasTrait) == "function" and g.HeroHasTrait(traitName)
    and type(g.GetHeroTrait) == "function" and type(g.IncreaseTraitLevel) == "function" then
    local traitData = g.GetHeroTrait(traitName)
    g.IncreaseTraitLevel(traitData)
    dispatchTalentAcquireFunction(g, baseTraitData, traitData)
  elseif type(g.AddTraitToHero) == "function" then
    g.AddTraitToHero({ TraitName = traitName, Rarity = talentInfo.Rarity, FromLoot = true })
  end
end

local function flushQueuedTalents(g, screen)
  if type(g) ~= "table" or type(screen) ~= "table" or type(screen.QueuedTalents) ~= "table" then
    return
  end
  local run = type(g.CurrentRun) == "table" and g.CurrentRun or nil
  local hero = run and type(run.Hero) == "table" and run.Hero or nil
  local flushedAny = false
  for _, talentInfo in pairs(screen.QueuedTalents) do
    if type(talentInfo) == "table" and talentInfo.Invested ~= true then
      talentInfo.Invested = true
      flushedAny = true
      applyTalentTraitGrant(g, hero, talentInfo)
    end
  end
  screen.QueuedTalents = {}
  if flushedAny and type(g.UpdateTalentPointInvestedCache) == "function" then
    g.UpdateTalentPointInvestedCache()
  end
end

local function closeConsumedTalentScreen(self, g, screen, forceDetach)
  if type(screen) ~= "table" then return end
  screen._h2tTalentSessionConsumed = true
  screen._h2tBaseConsumed = true
  screen.AllInvested = true
  screen.Closing = true
  screen.KeepOpen = false
  unregisterOpenTalentScreen(self, screen)
  if type(g) ~= "table" then return end
  flushQueuedTalents(g, screen)
  syncScreenOrderFromGame(self, g)
  local wasTopScreen = isScreenTopOfOrder(self, g, screen)
  local prevActive = type(g.ActiveScreens) == "table" and g.ActiveScreens.TalentScreen or nil
  local hasCloseApi = type(g.OnScreenCloseStarted) == "function"
    or type(g.CloseScreen) == "function"
    or type(g.OnScreenCloseFinished) == "function"
  if screen._h2tTalentScreenClosed ~= true then
    screen._h2tTalentScreenClosed = true
    if wasTopScreen and type(g.SetConfigOption) == "function" then
      g.SetConfigOption({ Name = "FreeFormSelectWrapY", Value = false })
      g.SetConfigOption({ Name = "ExclusiveInteractGroup", Value = nil })
    end
    if type(g.OnScreenCloseStarted) == "function" and screen._h2tCloseStartedOnce ~= true then
      g.OnScreenCloseStarted(screen)
    end
    screen._h2tCloseStartedOnce = true
    if type(g.Destroy) == "function" and type(screen.Source) == "table"
      and screen.Source.DestroySourceOnClose and screen.Source.ObjectId ~= nil then
      g.Destroy({ Id = screen.Source.ObjectId })
    end
    pcall(destroyScreenUiComponents, g, screen)
    if forceDetach == true or hasCloseApi then
      detachTalentScreen(g, screen)
    end
    local ranCloseFinished = false
    if type(g.OnScreenCloseFinished) == "function" and screen._h2tScreenClosedOnce ~= true then
      g.OnScreenCloseFinished(screen)
      ranCloseFinished = true
    end
    screen._h2tScreenClosedOnce = true
    recordScreenClosed(self, g, screen)
    releaseTalentScreenState(self, g, screen)
    restoreForegroundTalentScreen(self, g, screen, prevActive, not ranCloseFinished and wasTopScreen)
    restoreHeroTalentProtectionsIfLive(self, g, screen)
    restoreSameSeatTalentFreezeIfLive(self, g, screen)
  else
    recordScreenClosed(self, g, screen)
    releaseTalentScreenState(self, g, screen)
    if forceDetach == true then
      detachTalentScreen(g, screen)
    end
    restoreForegroundTalentScreen(self, g, screen, prevActive, false)
    restoreHeroTalentProtectionsIfLive(self, g, screen)
    restoreSameSeatTalentFreezeIfLive(self, g, screen)
  end
end

local function isTalentSessionExhausted(g, sess)
  if type(sess) ~= "table" then return false end
  if sess.consumed == true or sess.closed == true then return true end
  if sess.baseAvailable == false then
    local run = type(g) == "table" and type(g.CurrentRun) == "table" and g.CurrentRun or nil
    local hero = run and type(run.Hero) == "table" and run.Hero or nil
    local remainingPts = (run and tonumber(run.NumTalentPoints)) or (hero and tonumber(hero.NumTalentPoints)) or 0
    if remainingPts <= 0 then return true end
  end
  return false
end

local MAIN_TALENT_CO = {}
local function talentCoKey()
  return coroutine.running() or MAIN_TALENT_CO
end

local function findInFlightTalentSession(self, g, screen)
  -- Priority 1: Exact coroutine currently executing retail OpenTalentScreen.
  local byCo = type(self._inFlightTalentByCo) == "table" and self._inFlightTalentByCo[talentCoKey()] or nil
  if type(byCo) == "table" and type(byCo.session) == "table" and byCo.session.openedInCall == true then
    return byCo.seat, byCo.session, byCo
  end

  if type(self.seatTalentSessions) == "table" then
    -- Priority 2: Exact object-identity match on screen or screen.Source / screen.SpellItem.
    local srcObj = type(screen) == "table" and (screen.Source or screen.SpellItem) or nil
    if srcObj ~= nil or type(screen) == "table" then
      for s, sess in pairs(self.seatTalentSessions) do
        if type(sess) == "table" and sess.openedInCall == true then
          if sess.source == screen
            or (srcObj ~= nil and (sess.source == srcObj or sess.spellItem == srcObj)) then
            return s, sess, nil
          end
        end
      end
    end

    -- Priority 3: Active seat from currentSeatForScreenHook if it has an in-flight call.
    local hookSeat = currentSeatForScreenHook(self, g)
    if type(hookSeat) == "number" then
      local hookSess = self.seatTalentSessions[hookSeat]
      if type(hookSess) == "table" and hookSess.openedInCall == true then
        return hookSeat, hookSess, nil
      end
    end

    -- Priority 4: Unambiguous single in-flight call across all seats.
    local onlySeat, onlySess, count = nil, nil, 0
    for s, sess in pairs(self.seatTalentSessions) do
      if type(sess) == "table" and sess.openedInCall == true then
        count = count + 1
        if count > 1 then
          onlySeat, onlySess = nil, nil
          break
        end
        onlySeat, onlySess = s, sess
      end
    end
    if count == 1 and onlySess ~= nil then
      return onlySeat, onlySess, nil
    end
  end

  return nil, nil, nil
end

local function bindInFlightTalentScreen(self, g, screen)
  if type(screen) ~= "table" or screen.Name ~= "TalentScreen" then return nil end
  if screen.ReadOnly == true or screen.Closing == true then return nil end
  local ownerSeat, inFlightSess, byCo = findInFlightTalentSession(self, g, screen)
  if type(inFlightSess) == "table" then
    if type(byCo) == "table" then
      byCo.screen = screen
    end
    if screen.perSeat ~= true and type(ownerSeat) == "number" then
      screen._h2tTalentSessionSeat = ownerSeat
    end
    if isTalentSessionExhausted(g, inFlightSess) then
      inFlightSess.source = screen
      inFlightSess.sourceIsScreen = true
      inFlightSess.awaitingScreen = false
      inFlightSess.closed = true
      inFlightSess.openedInCall = false
      if type(ownerSeat) == "number" and type(self.seatTalentSessions) == "table"
        and self.seatTalentSessions[ownerSeat] == inFlightSess then
        self.seatTalentSessions[ownerSeat] = nil
      end
      closeConsumedTalentScreen(self, g, screen, true)
      return ownerSeat
    end
    inFlightSess.source = screen
    inFlightSess.sourceIsScreen = true
    inFlightSess.awaitingScreen = false
    registerOpenTalentScreen(self, g, ownerSeat, screen)
    if type(ownerSeat) == "number" and type(self.seatTalentSessions) == "table" then
      local curSess = self.seatTalentSessions[ownerSeat]
      if curSess == nil or curSess.closed == true then
        self.seatTalentSessions[ownerSeat] = inFlightSess
      elseif curSess ~= inFlightSess then
        local curSrc = curSess.sourceIsScreen == true and type(curSess.source) == "table" and curSess.source or nil
        if curSrc == nil or not isTalentScreenLive(curSrc) or isScreenRankedHigher(self, screen, curSrc) then
          self.seatTalentSessions[ownerSeat] = inFlightSess
        end
      end
    end
    return ownerSeat
  end
  if screen.perSeat ~= true then
    local seat = screen._h2tTalentSessionSeat or currentSeatForScreenHook(self, g)
    if type(seat) == "number" then
      registerOpenTalentScreen(self, g, seat, screen)
      return seat
    end
  end
  return nil
end

-- ---- Retail Screen Hooks ---------------------------------------------------

local MAIN_SPELL_CO = {}
local function spellCoKey()
  return coroutine.running() or MAIN_SPELL_CO
end

local function restoreSurvivingSpellScreenAfterClose(self, g, closingScreen, wasTopScreen)
  if type(g) ~= "table" then return nil end
  local surviving = findSurvivingScreenByName(self, g, "SpellScreen", closingScreen)
  local actualTop = getActualTopScreen(self, g)
  if surviving ~= nil and type(g.ActiveScreens) == "table" then
    g.ActiveScreens.SpellScreen = surviving
    if not isScreenInOrderList(self, surviving) then
      ensureScreenOrderContains(g.ActiveScreenOrder, "SpellScreen")
      ensureScreenOrderContains(g.ScreenOrder, "SpellScreen")
    end
    restoreScreenKeyedState(g, surviving, "SpellScreen")
    local retailTop = type(g.GetTopScreen) == "function" and g.GetTopScreen() or nil
    local isSurvivingTop = (actualTop == nil or actualTop == surviving)
      and (retailTop == nil or retailTop == surviving)
    if isSurvivingTop then
      restoreSurvivingTopScreenUiState(g, surviving, "SpellScreen")
    end
  elseif wasTopScreen == true and type(actualTop) == "table" and type(g.SetGamepadNavigation) == "function" then
    g.SetGamepadNavigation(actualTop)
  end
  return surviving
end

function Game:SeatUseOpenSpellScreen(nextFn, spellItem, args, user, ...)
  local g = type(rom) == "table" and rom.game or nil
  abortIfStaleRoomCo(self, g)
  pruneStaleRoomProgressionState(self, g)
  local seat = currentSeatForScreenHook(self, g)
  local startRoomInst, startRoom, startMapState = currentRoomContext(self, g)
  local co = coroutine.running()
  local key = spellCoKey()
  self._inFlightSpellByCo = self._inFlightSpellByCo or setmetatable({}, { __mode = "k" })
  self._inFlightOpeners = self._inFlightOpeners or {}
  local prevTracker = self._inFlightSpellByCo[key]
  local tracker = snapshotOpenerPreState(self, g, "spell", seat, false, spellItem)
  self._inFlightSpellByCo[key] = tracker
  self._inFlightOpeners[tracker] = true
  registerOpenerHolders(self, g, tracker)
  local prevCoRoom = nil
  local prevCoAbortable = nil
  if co ~= nil then
    self._coStartRoom = self._coStartRoom or setmetatable({}, { __mode = "k" })
    self._coAbortable = self._coAbortable or setmetatable({}, { __mode = "k" })
    prevCoRoom = self._coStartRoom[co]
    prevCoAbortable = self._coAbortable[co]
    if prevCoAbortable == true and type(prevCoRoom) == "table" then
      startRoomInst, startRoom, startMapState = prevCoRoom.roomInst, prevCoRoom.room, prevCoRoom.mapState
      tracker.roomInst, tracker.room, tracker.mapState = startRoomInst, startRoom, startMapState
    else
      self._coStartRoom[co] = { roomInst = startRoomInst, room = startRoom, mapState = startMapState }
    end
    self._coAbortable[co] = true
  end
  -- Cleanup + rethrow: ensure consumed SpellScreen never leaves KeepOpen/untargetable behind.
  local okCall, r1, r2, r3 = pcall(nextFn, spellItem, args, user, ...)
  if co ~= nil and type(self._coAbortable) == "table" then
    self._coAbortable[co] = false
  end
  local function restoreCoAbort()
    if co ~= nil then
      if type(self._coStartRoom) == "table" then
        self._coStartRoom[co] = prevCoRoom
      end
      if type(self._coAbortable) == "table" then
        self._coAbortable[co] = prevCoAbortable
      end
    end
  end
  self._inFlightSpellByCo[key] = prevTracker
  self._inFlightOpeners[tracker] = nil
  local endRoomInst, endRoom, endMapState = currentRoomContext(self, g)
  local isStaleRoom = isRoomTagStale(startRoomInst, startRoom, startMapState, endRoomInst, endRoom, endMapState)
  -- Only treat a screen actually opened by THIS call as owned; never fall back to
  -- an already-open ActiveScreens.SpellScreen when nextFn throws before OnScreenOpened.
  local openedScreen = tracker.screen
  if not okCall and r1 == STALE_ROOM_ABORT then
    if type(openedScreen) == "table" then
      openedScreen.KeepOpen = false
      openedScreen.Closing = true
      openedScreen._h2tSpellScreenClosed = true
      openedScreen._h2tSpellScreenReleased = true
    end
    releaseOpenerPickupAndTimerBlocks(self, g, tracker, true)
    releaseOpenerProtAndHudHolders(self, g, tracker, false)
    if type(openedScreen) == "table" then
      restoreSameSeatSpellProtectionsIfLive(self, g, openedScreen)
      restoreSameSeatSpellFreezeIfLive(self, g, openedScreen)
    end
    restoreCoAbort()
    if prevCoAbortable == true then
      error(STALE_ROOM_ABORT, 0)
    end
    return nil
  end
  if isStaleRoom then
    if type(openedScreen) == "table" then
      openedScreen.KeepOpen = false
      openedScreen.Closing = true
      openedScreen._h2tSpellScreenClosed = true
      openedScreen._h2tSpellScreenReleased = true
    end
    releaseOpenerPickupAndTimerBlocks(self, g, tracker, true)
    releaseOpenerProtAndHudHolders(self, g, tracker, false)
    if type(openedScreen) == "table" then
      restoreSameSeatSpellProtectionsIfLive(self, g, openedScreen)
      restoreSameSeatSpellFreezeIfLive(self, g, openedScreen)
    end
    restoreCoAbort()
    if not okCall then
      error(r1, 0)
    end
    if prevCoAbortable == true then
      error(STALE_ROOM_ABORT, 0)
    end
    return r1, r2, r3
  end
  if type(openedScreen) == "table" and openedScreen._h2tSpellOfferConsumed == true
    and openedScreen._h2tSpellLocalAcceptInFlight ~= true then
    openedScreen.KeepOpen = false
    recordScreenClosed(self, g, openedScreen)
    releaseSpellScreenState(self, g, openedScreen)
    detachSpellScreen(g, openedScreen)
    restoreSameSeatSpellProtectionsIfLive(self, g, openedScreen)
    restoreSameSeatSpellFreezeIfLive(self, g, openedScreen)
  end
  if not okCall then
    releaseOpenerPickupAndTimerBlocks(self, g, tracker, true)
    if type(openedScreen) == "table" then
      releaseOpenerProtAndHudHolders(self, g, tracker, false)
      syncScreenOrderFromGame(self, g)
      local wasTopScreen = isScreenTopOfOrder(self, g, openedScreen)
      openedScreen._h2tSpellScreenClosed = true
      openedScreen.Closing = true
      openedScreen.KeepOpen = false
      recordScreenClosed(self, g, openedScreen)
      detachSpellScreen(g, openedScreen)
      releaseSpellScreenState(self, g, openedScreen)
      self:CloseSpellOffer(nil, openedScreen)
      restoreSurvivingSpellScreenAfterClose(self, g, openedScreen, wasTopScreen)
      restoreSameSeatSpellProtectionsIfLive(self, g, openedScreen)
      restoreSameSeatSpellFreezeIfLive(self, g, openedScreen)
      retryPendingExitUnlock(self, g)
      pcall(destroyScreenUiComponents, g, openedScreen)
    else
      releaseOpenerProtAndHudHolders(self, g, tracker, true)
    end
    restoreCoAbort()
    error(r1, 0)
  end
  releaseOpenerPickupAndTimerBlocks(self, g, tracker, false)
  releaseOpenerProtAndHudHolders(self, g, tracker, false)
  restoreCoAbort()
  return r1, r2, r3
end

local MAIN_BOON_CO = {}
local function boonCoKey()
  return coroutine.running() or MAIN_BOON_CO
end

function Game:SeatUseOnScreenOpened(nextFn, screen, args, ...)
  local g = type(rom) == "table" and rom.game or nil
  abortIfStaleRoomCo(self, g)
  pruneStaleRoomProgressionState(self, g)
  syncScreenOrderFromGame(self, g)
  local preSpellByCo = nil
  local preTalentByCo = nil
  local preBoonByCo = nil
  if type(screen) == "table" then
    screen._h2tSkipBlockTimer = type(args) == "table" and args.SkipBlockTimer == true or false
    local openSeat = currentSeatForScreenHook(self, g)
    if type(openSeat) == "number" and screen._h2tScreenOwnerSeat == nil then
      screen._h2tScreenOwnerSeat = openSeat
    end
    if screen.Name == "SpellScreen" then
      preSpellByCo = type(self._inFlightSpellByCo) == "table" and self._inFlightSpellByCo[spellCoKey()] or nil
      if type(preSpellByCo) == "table" then
        preSpellByCo.screen = screen
      end
      if screen.perSeat ~= true and screen._h2tSpellOfferSeat == nil then
        local seat = (type(preSpellByCo) == "table" and preSpellByCo.seat)
          or screen._h2tScreenOwnerSeat
          or openSeat
        if type(seat) == "number" then
          screen._h2tSpellOfferSeat = seat
          screen._h2tScreenOwnerSeat = seat
        end
      end
      if screen._h2tSpellHero == nil then
        local seat = screen._h2tSpellOfferSeat or screen._h2tScreenOwnerSeat
        local run = type(g) == "table" and type(g.CurrentRun) == "table" and g.CurrentRun or nil
        local hero = (type(seat) == "number" and type(self.SeatHero) == "function" and self:SeatHero(seat))
          or (run and type(run.Hero) == "table" and run.Hero)
          or nil
        if type(hero) == "table" then
          screen._h2tSpellHero = hero
        end
      end
    elseif screen.Name == "TalentScreen" then
      preTalentByCo = type(self._inFlightTalentByCo) == "table" and self._inFlightTalentByCo[talentCoKey()] or nil
      if type(preTalentByCo) == "table" then
        preTalentByCo.screen = screen
        releaseOpenerPickupAndTimerBlocks(self, g, preTalentByCo, false)
      end
      local ownerSeat = (type(preTalentByCo) == "table" and preTalentByCo.seat)
        or screen._h2tTalentSessionSeat
        or screen._h2tScreenOwnerSeat
        or openSeat
      if type(ownerSeat) == "number" then
        if screen._h2tScreenOwnerSeat == nil then
          screen._h2tScreenOwnerSeat = ownerSeat
        end
        if screen.perSeat ~= true and screen.ReadOnly ~= true and screen._h2tTalentSessionSeat == nil then
          screen._h2tTalentSessionSeat = ownerSeat
        end
      end
      if screen._h2tTalentHero == nil then
        local run = type(g) == "table" and type(g.CurrentRun) == "table" and g.CurrentRun or nil
        local hero = (type(ownerSeat) == "number" and type(self.SeatHero) == "function" and self:SeatHero(ownerSeat))
          or (run and type(run.Hero) == "table" and run.Hero)
          or nil
        if type(hero) == "table" then
          screen._h2tTalentHero = hero
        end
      end
    elseif screen.Name == "UpgradeChoice" then
      preBoonByCo = type(self._inFlightBoonByCo) == "table" and self._inFlightBoonByCo[boonCoKey()] or nil
      if type(preBoonByCo) == "table" then
        preBoonByCo.screen = screen
      end
      local ownerSeat = (type(preBoonByCo) == "table" and preBoonByCo.seat)
        or screen._h2tScreenOwnerSeat
        or openSeat
      if type(ownerSeat) == "number" and screen._h2tScreenOwnerSeat == nil then
        screen._h2tScreenOwnerSeat = ownerSeat
      end
    end
  end
  local r1, r2, r3 = nextFn(screen, args, ...)
  if type(screen) == "table" then
    screen._h2tSkipBlockTimer = type(args) == "table" and args.SkipBlockTimer == true or false
    local openSeat = currentSeatForScreenHook(self, g)
    if type(openSeat) == "number" and screen._h2tScreenOwnerSeat == nil then
      screen._h2tScreenOwnerSeat = openSeat
    end
    recordScreenOpened(self, g, screen)
    if screen.Name == "SpellScreen" then
      local byCo = preSpellByCo
        or (type(self._inFlightSpellByCo) == "table" and self._inFlightSpellByCo[spellCoKey()])
        or nil
      if type(byCo) == "table" then
        byCo.screen = screen
      end
      if screen.perSeat ~= true and screen._h2tSpellOfferSeat == nil then
        local seat = (type(byCo) == "table" and byCo.seat)
          or screen._h2tScreenOwnerSeat
          or currentSeatForScreenHook(self, g)
        if type(seat) == "number" then
          screen._h2tSpellOfferSeat = seat
          screen._h2tScreenOwnerSeat = seat
        end
      end
      if screen._h2tSpellHero == nil then
        local seat = screen._h2tSpellOfferSeat or screen._h2tScreenOwnerSeat
        local run = type(g) == "table" and type(g.CurrentRun) == "table" and g.CurrentRun or nil
        local hero = (type(seat) == "number" and type(self.SeatHero) == "function" and self:SeatHero(seat))
          or (run and type(run.Hero) == "table" and run.Hero)
          or nil
        if type(hero) == "table" then
          screen._h2tSpellHero = hero
        end
      end
    elseif screen.Name == "TalentScreen" then
      local byCo = preTalentByCo
        or (type(self._inFlightTalentByCo) == "table" and self._inFlightTalentByCo[talentCoKey()])
        or nil
      if type(byCo) == "table" then
        byCo.screen = screen
      end
      if screen.ReadOnly == true then
        local roSeat = (type(byCo) == "table" and byCo.seat) or currentSeatForScreenHook(self, g)
        pushTalentScreen(self, g, screen, roSeat, true)
      else
        local ownerSeat = bindInFlightTalentScreen(self, g, screen)
        if not isTalentScreenClosed(screen) then
          pushTalentScreen(self, g, screen, ownerSeat, true)
        end
      end
    elseif screen.Name == "UpgradeChoice" then
      local byCo = preBoonByCo
        or (type(self._inFlightBoonByCo) == "table" and self._inFlightBoonByCo[boonCoKey()])
        or nil
      if type(byCo) == "table" then
        byCo.screen = screen
      end
      local ownerSeat = (type(byCo) == "table" and byCo.seat)
        or screen._h2tScreenOwnerSeat
        or openSeat
      if type(ownerSeat) == "number" and screen._h2tScreenOwnerSeat == nil then
        screen._h2tScreenOwnerSeat = ownerSeat
      end
    end
  end
  return r1, r2, r3
end

function Game:SeatUseHandleScreenInput(nextFn, screen, ...)
  local g = type(rom) == "table" and rom.game or nil
  abortIfStaleRoomCo(self, g)
  if type(screen) == "table" then
    if screen.Name == "SpellScreen"
      and ((screen._h2tSpellOfferConsumed == true and screen._h2tSpellLocalAcceptInFlight ~= true)
        or screen.Closing == true) then
      screen.KeepOpen = false
      recordScreenClosed(self, g, screen)
      releaseSpellScreenState(self, g, screen)
      detachSpellScreen(g, screen)
      restoreSameSeatSpellProtectionsIfLive(self, g, screen)
      restoreSameSeatSpellFreezeIfLive(self, g, screen)
      return
    elseif screen.Name == "TalentScreen" then
      if screen._h2tTalentSessionConsumed == true or screen.Closing == true then
        screen.KeepOpen = false
        unregisterOpenTalentScreen(self, screen)
        recordScreenClosed(self, g, screen)
        releaseTalentScreenState(self, g, screen)
        detachTalentScreen(g, screen)
        restoreForegroundTalentScreen(self, g, screen, nil, false)
        restoreHeroTalentProtectionsIfLive(self, g, screen)
        restoreSameSeatTalentFreezeIfLive(self, g, screen)
        return
      end
      bindInFlightTalentScreen(self, g, screen)
      if screen._h2tTalentSessionConsumed == true or screen.Closing == true then
        screen.KeepOpen = false
        unregisterOpenTalentScreen(self, screen)
        recordScreenClosed(self, g, screen)
        releaseTalentScreenState(self, g, screen)
        detachTalentScreen(g, screen)
        restoreForegroundTalentScreen(self, g, screen, nil, false)
        restoreHeroTalentProtectionsIfLive(self, g, screen)
        restoreSameSeatTalentFreezeIfLive(self, g, screen)
        return
      end
    end
  end
  return nextFn(screen, ...)
end

function Game:SeatUseCreateSpellButtons(nextFn, screen, ...)
  local g = type(rom) == "table" and rom.game or nil
  abortIfStaleRoomCo(self, g)
  local preByCo = type(self._inFlightSpellByCo) == "table" and self._inFlightSpellByCo[spellCoKey()] or nil
  if type(preByCo) == "table" then
    releaseOpenerPickupAndTimerBlocks(self, g, preByCo, false)
  end
  local r1, r2, r3 = nextFn(screen, ...)
  if type(screen) == "table" then
    local byCo = preByCo
      or (type(self._inFlightSpellByCo) == "table" and self._inFlightSpellByCo[spellCoKey()])
      or nil
    if type(byCo) == "table" and screen.Name == "SpellScreen" then
      byCo.screen = screen
    end
    local opts = extractSpellOptionsFromScreen(screen)
    if opts and #opts > 0 then
      local seat = (type(byCo) == "table" and byCo.seat)
        or screen._h2tSpellOfferSeat
        or screen._h2tScreenOwnerSeat
        or currentSeatForScreenHook(self, g)
      if seat then
        if screen.perSeat ~= true then
          screen._h2tSpellOfferSeat = seat
          if screen._h2tScreenOwnerSeat == nil then
            screen._h2tScreenOwnerSeat = seat
          end
        end
        if screen._h2tSpellHero == nil then
          local run = type(g) == "table" and type(g.CurrentRun) == "table" and g.CurrentRun or nil
          local hero = (type(self.SeatHero) == "function" and self:SeatHero(seat))
            or (run and type(run.Hero) == "table" and run.Hero)
            or nil
          if type(hero) == "table" then
            screen._h2tSpellHero = hero
          end
        end
        local load = g and currentLoad(self, g) or nil
        local sourceIsScreen = (screen.Name == "SpellScreen")
          or isScreenInOrderList(self, screen)
          or (type(g) == "table" and type(g.ActiveScreens) == "table" and g.ActiveScreens.SpellScreen == screen)
        self:OpenSpellOffer(seat, opts, {
          roomInst = load and load.id or nil,
          room = (load and load.room) or (g and type(g.CurrentRun) == "table" and g.CurrentRun.CurrentRoom) or nil,
          source = screen,
          sourceIsScreen = sourceIsScreen,
        })
      end
    end
  end
  return r1, r2, r3
end

function Game:SeatUseAcceptAndCloseSpellScreen(nextFn, screen, button, ...)
  local g = type(rom) == "table" and rom.game or nil
  abortIfStaleRoomCo(self, g)
  pruneStaleRoomProgressionState(self, g)
  local startRoomInst, startRoom, startMapState = currentRoomContext(self, g)
  if type(screen) == "table" then
    if screen._h2tSpellLocalAcceptInFlight == true then
      return
    end
    if screen._h2tSpellOfferConsumed == true then
      closeConsumedSpellScreen(self, g, screen, true)
      self:CloseSpellOffer(nil, screen)
      return
    end
    local ownerSeat = resolveSpellScreenOwnerSeatAndHero(self, g, screen)
    screen._h2tSpellLocalAcceptInFlight = true
    screen._h2tSpellOfferConsumed = true
    self._inFlightLocalSpellAccepts = self._inFlightLocalSpellAccepts or {}
    self._inFlightLocalSpellAccepts[screen] = {
      roomInst = startRoomInst,
      room = startRoom,
      mapState = startMapState,
      co = coroutine.running(),
      seat = ownerSeat,
    }
    self:CloseSpellOffer(nil, screen)
  end
  local co = coroutine.running()
  local prevCoRoom = nil
  local prevCoAbortable = nil
  if co ~= nil then
    self._coStartRoom = self._coStartRoom or setmetatable({}, { __mode = "k" })
    self._coAbortable = self._coAbortable or setmetatable({}, { __mode = "k" })
    prevCoRoom = self._coStartRoom[co]
    prevCoAbortable = self._coAbortable[co]
    if prevCoAbortable == true and type(prevCoRoom) == "table" then
      startRoomInst, startRoom, startMapState = prevCoRoom.roomInst, prevCoRoom.room, prevCoRoom.mapState
      if type(screen) == "table" and type(self._inFlightLocalSpellAccepts) == "table"
        and type(self._inFlightLocalSpellAccepts[screen]) == "table" then
        self._inFlightLocalSpellAccepts[screen].roomInst = startRoomInst
        self._inFlightLocalSpellAccepts[screen].room = startRoom
        self._inFlightLocalSpellAccepts[screen].mapState = startMapState
      end
    else
      self._coStartRoom[co] = { roomInst = startRoomInst, room = startRoom, mapState = startMapState }
    end
    self._coAbortable[co] = true
  end
  local okCall, r1, r2, r3 = pcall(nextFn, screen, button, ...)
  if co ~= nil and type(self._coAbortable) == "table" then
    self._coAbortable[co] = false
  end
  local function restoreCoAbort()
    if co ~= nil then
      if type(self._coStartRoom) == "table" then
        self._coStartRoom[co] = prevCoRoom
      end
      if type(self._coAbortable) == "table" then
        self._coAbortable[co] = prevCoAbortable
      end
    end
  end
  local endRoomInst, endRoom, endMapState = currentRoomContext(self, g)
  local isStaleRoom = isRoomTagStale(startRoomInst, startRoom, startMapState, endRoomInst, endRoom, endMapState)
  if type(screen) == "table" then
    screen._h2tSpellLocalAcceptInFlight = nil
    if type(self._inFlightLocalSpellAccepts) == "table" then
      self._inFlightLocalSpellAccepts[screen] = nil
    end
    screen._h2tSpellOfferConsumed = true
    screen.Closing = true
    screen.KeepOpen = false
    self:CloseSpellOffer(nil, screen)
  end
  if not okCall and r1 == STALE_ROOM_ABORT then
    if type(screen) == "table" then
      screen._h2tSpellScreenClosed = true
      screen._h2tSpellScreenReleased = true
      cleanupCancelledInFlightSpellAccept(self, g, screen, nil)
      restoreSameSeatSpellProtectionsIfLive(self, g, screen)
      restoreSameSeatSpellFreezeIfLive(self, g, screen)
    elseif type(g) == "table" and type(g.RemoveInputBlock) == "function"
      and not hasInFlightLocalSpellAccept(self, g, screen)
      and seatHoldsInputBlockForRelease(self, "AcceptAndCloseSpellScreen") then
      g.RemoveInputBlock({ Name = "AcceptAndCloseSpellScreen" })
    end
    restoreCoAbort()
    if prevCoAbortable == true then
      error(STALE_ROOM_ABORT, 0)
    end
    return nil
  end
  if not okCall then
    if type(screen) == "table" then
      local wasTopScreen = not isStaleRoom and isScreenTopOfOrder(self, g, screen) or false
      screen._h2tSpellScreenClosed = true
      if not isStaleRoom then
        recordScreenClosed(self, g, screen)
        detachSpellScreen(g, screen)
        releaseSpellScreenState(self, g, screen)
        restoreSurvivingSpellScreenAfterClose(self, g, screen, wasTopScreen)
        restoreSameSeatSpellProtectionsIfLive(self, g, screen)
        restoreSameSeatSpellFreezeIfLive(self, g, screen)
        pcall(destroyScreenUiComponents, g, screen)
      else
        cleanupCancelledInFlightSpellAccept(self, g, screen, nil)
        restoreSameSeatSpellProtectionsIfLive(self, g, screen)
        restoreSameSeatSpellFreezeIfLive(self, g, screen)
      end
    elseif type(g) == "table" and type(g.RemoveInputBlock) == "function"
      and not hasInFlightLocalSpellAccept(self, g, screen) then
      g.RemoveInputBlock({ Name = "AcceptAndCloseSpellScreen" })
    end
    if not isStaleRoom then
      retryPendingExitUnlock(self, g)
    end
    restoreCoAbort()
    error(r1, 0)
  end
  if isStaleRoom then
    if type(screen) == "table" then
      screen._h2tSpellScreenClosed = true
      screen._h2tSpellScreenReleased = true
      cleanupCancelledInFlightSpellAccept(self, g, screen, nil)
      restoreSameSeatSpellProtectionsIfLive(self, g, screen)
      restoreSameSeatSpellFreezeIfLive(self, g, screen)
    elseif type(g) == "table" and type(g.RemoveInputBlock) == "function"
      and not hasInFlightLocalSpellAccept(self, g, screen)
      and seatHoldsInputBlockForRelease(self, "AcceptAndCloseSpellScreen") then
      g.RemoveInputBlock({ Name = "AcceptAndCloseSpellScreen" })
    end
    restoreCoAbort()
    if prevCoAbortable == true then
      error(STALE_ROOM_ABORT, 0)
    end
    return r1, r2, r3
  end
  if type(screen) == "table" then
    screen._h2tSpellScreenReleased = true
    restoreSameSeatSpellProtectionsIfLive(self, g, screen)
    restoreSameSeatSpellFreezeIfLive(self, g, screen)
  end
  if type(g) == "table" and type(g.CurrentRun) == "table" then
    unlockRoomExitsIfReady(self, g, g.CurrentRun, g.CurrentRun.CurrentRoom)
  else
    retryPendingExitUnlock(self, g)
  end
  restoreCoAbort()
  return r1, r2, r3
end

local function hasOtherInFlightBoonOpener(self, g, excludeTracker, seatFilter, includeClosing)
  if type(self._inFlightOpeners) ~= "table" then return false end
  local curRoomInst, curRoom, curMapState = currentRoomContext(self, g)
  for tr in pairs(self._inFlightOpeners) do
    if type(tr) == "table" and tr ~= excludeTracker and tr.kind == "boon"
      and isOpenerHolderLive(self, tr, curRoomInst, curRoom, curMapState) then
      local isActive = (tr.screen == nil)
        or (isScreenEntryLive(tr.screen, nil) and tr.screen.KeepOpen ~= false)
        or (includeClosing == true and type(tr.screen) == "table" and tr.screen._h2tScreenClosedOnce ~= true)
      if isActive and (seatFilter == nil or tr.seat == nil or tr.seat == seatFilter) then
        return true
      end
    end
  end
  return false
end

teardownFailedUpgradeChoiceMenu = function(self, g, tracker, shouldRetryExits)
  if type(tracker) ~= "table" or type(g) ~= "table" then return end
  local seat = tracker.seat
  local screen = type(tracker.screen) == "table" and tracker.screen or nil
  local leakedChoiceScreen = nil
  if screen ~= nil then
    syncScreenOrderFromGame(self, g)
    local wasTopScreen = isScreenTopOfOrder(self, g, screen)
    screen.Closing = true
    screen.KeepOpen = false
    screen._h2tScreenClosedOnce = true
    recordScreenClosed(self, g, screen)
    local survivingAny = findSurvivingScreenByName(self, g, "UpgradeChoice", screen)
    local survivingSameSeat = findSurvivingScreenByNameForSeat(self, "UpgradeChoice", seat, screen)
    local otherInFlightAny = hasOtherInFlightBoonOpener(self, g, tracker, nil)
    local otherInFlightSameSeat = hasOtherInFlightBoonOpener(self, g, tracker, seat)
    if type(g.ActiveScreens) == "table" and g.ActiveScreens.UpgradeChoice == screen then
      g.ActiveScreens.UpgradeChoice = survivingAny
    end
    if type(g.ScreenAnchors) == "table" and g.ScreenAnchors.ChoiceScreen == screen then
      g.ScreenAnchors.ChoiceScreen = survivingAny
    end
    if survivingAny ~= nil then
      if type(g.ActiveScreens) == "table" then
        g.ActiveScreens.UpgradeChoice = survivingAny
      end
      if type(g.ScreenAnchors) == "table" then
        g.ScreenAnchors.ChoiceScreen = survivingAny
      end
      if not isScreenInOrderList(self, survivingAny) then
        ensureScreenOrderContains(g.ActiveScreenOrder, "UpgradeChoice")
        ensureScreenOrderContains(g.ScreenOrder, "UpgradeChoice")
      end
      pcall(restoreScreenKeyedState, g, survivingAny, "UpgradeChoice")
      local actualTop = getActualTopScreen(self, g)
      local retailTop = type(g.GetTopScreen) == "function" and g.GetTopScreen() or nil
      if (actualTop == nil or actualTop == survivingAny) and (retailTop == nil or retailTop == survivingAny) then
        pcall(restoreSurvivingTopScreenUiState, g, survivingAny, "UpgradeChoice")
      end
    end
    local function doRelease()
      local run = type(g.CurrentRun) == "table" and g.CurrentRun or nil
      local hero = (type(seat) == "number" and type(self.SeatHero) == "function" and self:SeatHero(seat))
        or (run and type(run.Hero) == "table" and run.Hero)
        or nil
      if survivingSameSeat == nil and not otherInFlightSameSeat then
        if type(g.WeaponSetLookups) == "table" and type(g.WeaponSetLookups.HeroSecondaryWeaponsLinked) == "table"
          and type(g.MapState) == "table" and type(g.MapState.EquippedWeapons) == "table"
          and type(g.SetWeaponProperty) == "function" and type(hero) == "table" and hero.ObjectId ~= nil then
          for weaponName in pairs(g.WeaponSetLookups.HeroSecondaryWeaponsLinked) do
            if g.MapState.EquippedWeapons[weaponName] then
              pcall(g.SetWeaponProperty, { WeaponName = weaponName, DestinationId = hero.ObjectId, Property = "Enabled", Value = true })
            end
          end
        end
        if not tracker.extFreeze and type(g.UnfreezePlayerUnit) == "function"
          and seatHoldsMoveBlockForRelease(self, "UpgradeChoice") then
          pcall(g.UnfreezePlayerUnit, "UpgradeChoice")
        end
        if not tracker.extBoonInvuln then
          if type(g.SetPlayerVulnerable) == "function" then
            pcall(g.SetPlayerVulnerable, "BoonMenuOpen")
          end
          if type(hero) == "table" and type(hero.InvulnerableFlags) == "table" then
            hero.InvulnerableFlags.BoonMenuOpen = nil
          end
        end
      end
      if survivingAny == nil and not otherInFlightAny then
        if screen.MovedRerollUIGroup then
          screen.MovedRerollUIGroup = nil
          if type(g.ScreenAnchors) == "table" and g.ScreenAnchors.Reroll ~= nil then
            if type(g.RemoveFromGroup) == "function" then
              pcall(g.RemoveFromGroup, { Id = g.ScreenAnchors.Reroll, Names = { "Combat_Menu_Overlay" } })
            end
            if type(g.AddToGroup) == "function" then
              pcall(g.AddToGroup, { Id = g.ScreenAnchors.Reroll, Name = "Combat_UI", DrawGroup = true })
            end
          end
        end
        if type(g.DisableGamepadCursor) == "function" then
          pcall(g.DisableGamepadCursor, "UpgradeChoice")
        end
        if type(g.UnzeroMouseTether) == "function" then
          pcall(g.UnzeroMouseTether, "UpgradeChoice")
        end
        if not tracker.extTimerBlock then
          if tracker.startRun == nil or g.CurrentRun == tracker.startRun then
            if type(g.RemoveTimerBlock) == "function" and type(g.CurrentRun) == "table" then
              pcall(g.RemoveTimerBlock, g.CurrentRun, "UpgradeChoice")
            end
            if type(g.CurrentRun) == "table" and type(g.CurrentRun.BlockTimerFlags) == "table" then
              g.CurrentRun.BlockTimerFlags.UpgradeChoice = nil
            end
          end
          if type(g.MapState) == "table" and type(g.MapState.BlockTimerFlags) == "table" then
            g.MapState.BlockTimerFlags.UpgradeChoice = nil
          end
        end
        if not tracker.extHudHide then
          if type(g.ShowCombatUI) == "function" then
            pcall(g.ShowCombatUI, "UpgradeChoice")
          elseif type(g.UnblockCombatUI) == "function" then
            pcall(g.UnblockCombatUI, "UpgradeChoice")
          end
        end
      end
      local hasOther = hasAnyActiveScreen(g) or hasAnyOpenTalentOrSpellScreen(self, g, screen) or otherInFlightAny
      if not hasOther then
        if type(g.ShowAllUseButtons) == "function" then
          pcall(g.ShowAllUseButtons)
        end
        if type(g.SetConfigOption) == "function" then
          pcall(g.SetConfigOption, { Name = "UseOcclusion", Value = true })
          pcall(g.SetConfigOption, { Name = "ScreenEdgeIndicatorOpacity", Value = 1.0 })
          pcall(g.SetConfigOption, { Name = "LuaGCStepSize", Value = "Default" })
        end
        if type(g.AltAspectRatioFramesHide) == "function" then
          pcall(g.AltAspectRatioFramesHide)
        end
      else
        local actualTop = getActualTopScreen(self, g)
        local curRoomInst, curRoom, curMapState = currentRoomContext(self, g)
        if type(actualTop) == "table" and actualTop.Name == "TalentScreen"
          and isAnyTalentScreenLive(actualTop, curRoomInst, curRoom, curMapState) then
          pcall(restoreTalentScreenKeyedState, g, actualTop)
          pcall(restoreForegroundTalentScreenUiState, g, actualTop)
        elseif wasTopScreen and type(actualTop) == "table" and actualTop ~= survivingAny
          and type(g.SetGamepadNavigation) == "function" then
          pcall(g.SetGamepadNavigation, actualTop)
        end
      end
    end
    if type(seat) == "number" then
      runInSeat(self, seat, doRelease)
    else
      doRelease()
    end
    if shouldRetryExits == true then
      retryPendingExitUnlock(self, g)
    end
    pcall(destroyScreenUiComponents, g, screen)
  else
    local survivingAny = findSurvivingScreenByName(self, g, "UpgradeChoice", nil)
    local survivingSameSeat = findSurvivingScreenByNameForSeat(self, "UpgradeChoice", seat, nil)
    local otherInFlightAny = hasOtherInFlightBoonOpener(self, g, tracker, nil)
    local otherInFlightSameSeat = hasOtherInFlightBoonOpener(self, g, tracker, seat)
    if type(g.ScreenAnchors) == "table" and g.ScreenAnchors.ChoiceScreen ~= tracker.prevChoiceScreen then
      local curChoice = g.ScreenAnchors.ChoiceScreen
      if type(curChoice) == "table" and curChoice ~= survivingAny then
        leakedChoiceScreen = curChoice
        curChoice.Closing = true
        curChoice.KeepOpen = false
      end
      g.ScreenAnchors.ChoiceScreen = survivingAny or tracker.prevChoiceScreen
    end
    local function doPreRelease()
      local run = type(g.CurrentRun) == "table" and g.CurrentRun or nil
      local hero = (type(seat) == "number" and type(self.SeatHero) == "function" and self:SeatHero(seat))
        or (run and type(run.Hero) == "table" and run.Hero)
        or nil
      if survivingSameSeat == nil and not otherInFlightSameSeat then
        if not tracker.extFreeze and type(g.UnfreezePlayerUnit) == "function"
          and seatHoldsMoveBlockForRelease(self, "UpgradeChoice") then
          pcall(g.UnfreezePlayerUnit, "UpgradeChoice")
        end
        if not tracker.extBoonInvuln then
          if type(g.SetPlayerVulnerable) == "function" then
            pcall(g.SetPlayerVulnerable, "BoonMenuOpen")
          end
          if type(hero) == "table" and type(hero.InvulnerableFlags) == "table" then
            hero.InvulnerableFlags.BoonMenuOpen = nil
          end
        end
      end
      if survivingAny == nil and not otherInFlightAny then
        if not tracker.extHudHide then
          if type(g.ShowCombatUI) == "function" then
            pcall(g.ShowCombatUI, "UpgradeChoice")
          elseif type(g.UnblockCombatUI) == "function" then
            pcall(g.UnblockCombatUI, "UpgradeChoice")
          end
        end
        if not hasAnyActiveScreen(g) and not hasAnyOpenTalentOrSpellScreen(self, g, nil)
          and type(g.AltAspectRatioFramesHide) == "function" then
          pcall(g.AltAspectRatioFramesHide)
        end
      end
    end
    if type(seat) == "number" then
      runInSeat(self, seat, doPreRelease)
    else
      doPreRelease()
    end
    if shouldRetryExits == true then
      retryPendingExitUnlock(self, g)
    end
    if leakedChoiceScreen ~= nil then
      pcall(destroyScreenUiComponents, g, leakedChoiceScreen)
    end
  end
end

function Game:SeatUseOpenUpgradeChoiceMenu(nextFn, source, args, ...)
  local g = type(rom) == "table" and rom.game or nil
  abortIfStaleRoomCo(self, g)
  pruneStaleRoomProgressionState(self, g)
  local seat = currentSeatForScreenHook(self, g)
  local startRoomInst, startRoom, startMapState = currentRoomContext(self, g)
  local startRun = type(g) == "table" and type(g.CurrentRun) == "table" and g.CurrentRun or nil
  local prevChoiceScreen = type(g) == "table" and type(g.ScreenAnchors) == "table" and g.ScreenAnchors.ChoiceScreen or nil
  local hadLiveAnyAtEntry = findSurvivingScreenByName(self, g, "UpgradeChoice", nil) ~= nil
    or hasOtherInFlightBoonOpener(self, g, nil, nil, true)
  local hadLiveSameSeatAtEntry = findSurvivingScreenByNameForSeat(self, "UpgradeChoice", seat, nil) ~= nil
    or hasOtherInFlightBoonOpener(self, g, nil, seat, true)
  local hadBoonInvuln = false
  local hadFreeze = false
  local hadHudHide = type(g) == "table" and type(g.MapState) == "table"
    and type(g.MapState.CombatUIHide) == "table" and g.MapState.CombatUIHide.UpgradeChoice == true or false
  local hadTimerBlock = type(g) == "table" and type(g.MapState) == "table"
    and type(g.MapState.BlockTimerFlags) == "table" and g.MapState.BlockTimerFlags.UpgradeChoice == true or false
  local function readPreState()
    local seatRun = type(g) == "table" and type(g.CurrentRun) == "table" and g.CurrentRun or startRun
    if seatRun ~= nil then
      startRun = seatRun
      if type(seatRun.BlockTimerFlags) == "table" and seatRun.BlockTimerFlags.UpgradeChoice == true then
        hadTimerBlock = true
      end
    end
    hadFreeze = currentSeatHoldsBlock(self, "UpgradeChoice") == true
    local hero = (type(seat) == "number" and type(self.SeatHero) == "function" and self:SeatHero(seat))
      or (seatRun and type(seatRun.Hero) == "table" and seatRun.Hero)
      or nil
    if type(hero) == "table" and type(hero.InvulnerableFlags) == "table" then
      hadBoonInvuln = hero.InvulnerableFlags.BoonMenuOpen == true
    end
  end
  if type(seat) == "number" and type(g) == "table" then
    runInSeat(self, seat, readPreState)
  else
    readPreState()
  end
  local co = coroutine.running()
  local key = boonCoKey()
  local prevCoRoom = nil
  local prevCoAbortable = nil
  if co ~= nil then
    self._coStartRoom = self._coStartRoom or setmetatable({}, { __mode = "k" })
    self._coAbortable = self._coAbortable or setmetatable({}, { __mode = "k" })
    prevCoRoom = self._coStartRoom[co]
    prevCoAbortable = self._coAbortable[co]
    if prevCoAbortable == true and type(prevCoRoom) == "table" then
      startRoomInst, startRoom, startMapState = prevCoRoom.roomInst, prevCoRoom.room, prevCoRoom.mapState
    end
  end
  local tracker = {
    kind = "boon",
    seat = seat,
    screen = nil,
    co = co,
    startRun = startRun,
    roomInst = startRoomInst,
    room = startRoom,
    mapState = startMapState,
    prevChoiceScreen = prevChoiceScreen,
    extBoonInvuln = hadBoonInvuln and not hadLiveSameSeatAtEntry,
    extFreeze = hadFreeze and not hadLiveSameSeatAtEntry,
    extHudHide = hadHudHide and not hadLiveAnyAtEntry,
    extTimerBlock = hadTimerBlock and not hadLiveAnyAtEntry,
  }
  self._inFlightBoonByCo = self._inFlightBoonByCo or setmetatable({}, { __mode = "k" })
  self._inFlightOpeners = self._inFlightOpeners or {}
  local prevTracker = self._inFlightBoonByCo[key]
  self._inFlightBoonByCo[key] = tracker
  self._inFlightOpeners[tracker] = true
  if co ~= nil then
    if not (prevCoAbortable == true and type(prevCoRoom) == "table") then
      self._coStartRoom[co] = { roomInst = startRoomInst, room = startRoom, mapState = startMapState }
    end
    self._coAbortable[co] = true
  end
  local okCall, r1, r2, r3 = pcall(nextFn, source, args, ...)
  if co ~= nil and type(self._coAbortable) == "table" then
    self._coAbortable[co] = false
  end
  local function restoreCoAbort()
    if co ~= nil then
      if type(self._coStartRoom) == "table" then
        self._coStartRoom[co] = prevCoRoom
      end
      if type(self._coAbortable) == "table" then
        self._coAbortable[co] = prevCoAbortable
      end
    end
  end
  if type(self._inFlightBoonByCo) == "table" then
    self._inFlightBoonByCo[key] = prevTracker
  end
  self._inFlightOpeners[tracker] = nil
  local endRoomInst, endRoom, endMapState = currentRoomContext(self, g)
  local isStaleRoom = isRoomTagStale(startRoomInst, startRoom, startMapState, endRoomInst, endRoom, endMapState)
  if not okCall and r1 == STALE_ROOM_ABORT then
    if type(tracker.screen) == "table" then
      tracker.screen.Closing = true
      tracker.screen.KeepOpen = false
      tracker.screen._h2tScreenClosedOnce = true
    end
    restoreCoAbort()
    if prevCoAbortable == true then
      error(STALE_ROOM_ABORT, 0)
    end
    return nil
  end
  if isStaleRoom then
    if type(tracker.screen) == "table" then
      tracker.screen.Closing = true
      tracker.screen.KeepOpen = false
      tracker.screen._h2tScreenClosedOnce = true
    end
    restoreCoAbort()
    if not okCall then
      error(r1, 0)
    end
    if prevCoAbortable == true then
      error(STALE_ROOM_ABORT, 0)
    end
    return r1, r2, r3
  end
  if not okCall then
    teardownFailedUpgradeChoiceMenu(self, g, tracker, true)
    restoreCoAbort()
    error(r1, 0)
  end
  restoreCoAbort()
  return r1, r2, r3
end

function Game:SeatUseCloseUpgradeChoiceScreen(nextFn, screen, button, ...)
  local g = type(rom) == "table" and rom.game or nil
  local r1, r2, r3 = nextFn(screen, button, ...)
  if type(g) == "table" then
    local surviving = findSurvivingScreenByName(self, g, "UpgradeChoice", screen)
    if surviving ~= nil then
      if type(g.ActiveScreens) == "table" then
        g.ActiveScreens.UpgradeChoice = surviving
      end
      if type(g.ScreenAnchors) == "table" then
        g.ScreenAnchors.ChoiceScreen = surviving
      end
      restoreScreenKeyedState(g, surviving, "UpgradeChoice")
      local actualTop = getActualTopScreen(self, g)
      local retailTop = type(g.GetTopScreen) == "function" and g.GetTopScreen() or nil
      if (actualTop == nil or actualTop == surviving) and (retailTop == nil or retailTop == surviving) then
        restoreSurvivingTopScreenUiState(g, surviving, "UpgradeChoice")
      end
      if type(screen) == "table" and type(g.SetPlayerInvulnerable) == "function" then
        local closingSeat = screen._h2tScreenOwnerSeat or screen.seat or screen.Seat
        local sameSeatSurviving = findSurvivingScreenByNameForSeat(self, "UpgradeChoice", closingSeat, screen)
        if sameSeatSurviving ~= nil and type(closingSeat) == "number" then
          runInSeat(self, closingSeat, function()
            g.SetPlayerInvulnerable("BoonMenuOpen")
          end)
        end
      end
    end
  end
  return r1, r2, r3
end

function Game:SeatUseShowCombatUI(nextFn, flag, ...)
  local g = type(rom) == "table" and rom.game or nil
  abortIfStaleRoomCo(self, g)
  if type(flag) == "string" and flag ~= "" and hasSurvivingLiveScreenForHudFlag(self, g, flag) then
    return
  end
  return nextFn(flag, ...)
end

function Game:SeatUseUnblockCombatUI(nextFn, flag, ...)
  local g = type(rom) == "table" and rom.game or nil
  abortIfStaleRoomCo(self, g)
  if type(flag) == "string" and flag ~= "" and hasSurvivingLiveScreenForHudFlag(self, g, flag) then
    return
  end
  return nextFn(flag, ...)
end

function Game:SeatUseAddTraitToHero(nextFn, ...)
  local g = type(rom) == "table" and rom.game or nil
  abortIfStaleRoomCo(self, g)
  return nextFn(...)
end

function Game:SeatUseAltAspectRatioFramesHide(nextFn, ...)
  local g = type(rom) == "table" and rom.game or nil
  abortIfStaleRoomCo(self, g)
  return nextFn(...)
end

function Game:SeatUseCloseSpellScreenPresentation(nextFn, ...)
  local g = type(rom) == "table" and rom.game or nil
  abortIfStaleRoomCo(self, g)
  return nextFn(...)
end

function Game:SeatUseTalentScreenCloseFinishedPresentation(nextFn, ...)
  local g = type(rom) == "table" and rom.game or nil
  abortIfStaleRoomCo(self, g)
  return nextFn(...)
end

local MAIN_PICKUP_CO = {}
local function pickupCoKey()
  return coroutine.running() or MAIN_PICKUP_CO
end

local MAIN_USE_LOOT_CO = {}
local function useLootCoKey()
  return coroutine.running() or MAIN_USE_LOOT_CO
end

function Game:SeatUseUseLoot(nextFn, usee, args, user, ...)
  local g = type(rom) == "table" and rom.game or nil
  abortIfStaleRoomCo(self, g)
  pruneStaleRoomProgressionState(self, g)
  local seat = currentSeatForScreenHook(self, g)
  if seat == nil and user ~= nil and type(self.SeatOfHero) == "function" then
    seat = self:SeatOfHero(user)
  end
  local startRoomInst, startRoom, startMapState = currentRoomContext(self, g)
  local startRun = type(g) == "table" and type(g.CurrentRun) == "table" and g.CurrentRun or nil
  if type(seat) == "number" and type(g) == "table" then
    runInSeat(self, seat, function()
      if type(g.CurrentRun) == "table" then
        startRun = g.CurrentRun
      end
    end)
  end
  local co = coroutine.running()
  local prevCoRoom = nil
  local prevCoAbortable = nil
  if co ~= nil then
    self._coStartRoom = self._coStartRoom or setmetatable({}, { __mode = "k" })
    self._coAbortable = self._coAbortable or setmetatable({}, { __mode = "k" })
    prevCoRoom = self._coStartRoom[co]
    prevCoAbortable = self._coAbortable[co]
    if prevCoAbortable == true and type(prevCoRoom) == "table" then
      startRoomInst, startRoom, startMapState = prevCoRoom.roomInst, prevCoRoom.room, prevCoRoom.mapState
    end
  end
  local uCoKey = useLootCoKey()
  local holder = {
    kind = "use_loot",
    seat = seat,
    usee = usee,
    co = co,
    startRun = startRun,
    roomInst = startRoomInst,
    room = startRoom,
    mapState = startMapState,
    inputSeatKey = nil,
    protSeatKey = nil,
  }
  self._inFlightUseLootByCo = self._inFlightUseLootByCo or setmetatable({}, { __mode = "k" })
  self._inFlightUseLoots = self._inFlightUseLoots or {}
  local prevUseLootByCo = self._inFlightUseLootByCo[uCoKey]
  self._inFlightUseLootByCo[uCoKey] = holder
  self._inFlightUseLoots[holder] = true
  registerUseLootHolders(self, g, holder)
  if co ~= nil then
    if not (prevCoAbortable == true and type(prevCoRoom) == "table") then
      self._coStartRoom[co] = { roomInst = startRoomInst, room = startRoom, mapState = startMapState }
    end
    self._coAbortable[co] = true
  end
  local okCall, r1, r2, r3 = pcall(nextFn, usee, args, user, ...)
  if co ~= nil and type(self._coAbortable) == "table" then
    self._coAbortable[co] = false
  end
  local function restoreCoAbort()
    if co ~= nil then
      if type(self._coStartRoom) == "table" then
        self._coStartRoom[co] = prevCoRoom
      end
      if type(self._coAbortable) == "table" then
        self._coAbortable[co] = prevCoAbortable
      end
    end
  end
  if type(self._inFlightUseLootByCo) == "table" then
    self._inFlightUseLootByCo[uCoKey] = prevUseLootByCo
  end
  self._inFlightUseLoots[holder] = nil
  local endRoomInst, endRoom, endMapState = currentRoomContext(self, g)
  local isStaleRoom = isRoomTagStale(startRoomInst, startRoom, startMapState, endRoomInst, endRoom, endMapState)
  if not okCall and r1 == STALE_ROOM_ABORT then
    cleanupCancelledUseLoot(self, g, holder, false)
    restoreCoAbort()
    if prevCoAbortable == true then
      error(STALE_ROOM_ABORT, 0)
    end
    return nil
  end
  if isStaleRoom then
    cleanupCancelledUseLoot(self, g, holder, false)
    restoreCoAbort()
    if not okCall then
      error(r1, 0)
    end
    if prevCoAbortable == true then
      error(STALE_ROOM_ABORT, 0)
    end
    return r1, r2, r3
  end
  if not okCall then
    cleanupCancelledUseLoot(self, g, holder, true)
    restoreCoAbort()
    error(r1, 0)
  end
  if r1 == false then
    holder.returnedFalse = true
  end
  releaseUseLootInputBlock(self, g, holder, false)
  releaseUseLootProtHolders(self, g, holder, false)
  restoreCoAbort()
  return r1, r2, r3
end

local MAIN_PLAY_INTERACT_CO = {}
local function playInteractCoKey()
  return coroutine.running() or MAIN_PLAY_INTERACT_CO
end

local MAIN_WEAPON_KIT_CO = {}
local function weaponKitCoKey()
  return coroutine.running() or MAIN_WEAPON_KIT_CO
end

local MAIN_INTERACT_REMOVER_CO = {}
local function interactRemoverCoKey()
  return coroutine.running() or MAIN_INTERACT_REMOVER_CO
end

local function isCallerCoActive(ownerCo, curCo)
  if ownerCo == nil then return false end
  if ownerCo == curCo then return true end
  return type(ownerCo) == "thread" and coroutine.status(ownerCo) == "normal"
end

function Game:SeatUsePlayInteractAnimation(nextFn, interactableObjectId, args, ...)
  local g = type(rom) == "table" and rom.game or nil
  abortIfStaleRoomCo(self, g)
  pruneStaleRoomProgressionState(self, g)
  local seat = currentSeatForScreenHook(self, g)
  local startRoomInst, startRoom, startMapState = currentRoomContext(self, g)
  local co = coroutine.running()
  local pKey = playInteractCoKey()
  local prevCoRoom = nil
  local prevCoAbortable = nil
  if co ~= nil then
    self._coStartRoom = self._coStartRoom or setmetatable({}, { __mode = "k" })
    self._coAbortable = self._coAbortable or setmetatable({}, { __mode = "k" })
    prevCoRoom = self._coStartRoom[co]
    prevCoAbortable = self._coAbortable[co]
    if prevCoAbortable == true and type(prevCoRoom) == "table" then
      startRoomInst, startRoom, startMapState = prevCoRoom.roomInst, prevCoRoom.room, prevCoRoom.mapState
    end
  end
  local frame = {
    kind = "play_interact",
    seat = seat,
    ownerCo = co,
    tokens = nil,
    roomInst = startRoomInst,
    room = startRoom,
    mapState = startMapState,
  }
  self._inFlightPlayInteractByCo = self._inFlightPlayInteractByCo or setmetatable({}, { __mode = "k" })
  self._inFlightPlayInteractFrames = self._inFlightPlayInteractFrames or {}
  local prevFrame = self._inFlightPlayInteractByCo[pKey]
  self._inFlightPlayInteractByCo[pKey] = frame
  self._inFlightPlayInteractFrames[frame] = true
  if co ~= nil then
    if not (prevCoAbortable == true and type(prevCoRoom) == "table") then
      self._coStartRoom[co] = { roomInst = startRoomInst, room = startRoom, mapState = startMapState }
    end
    self._coAbortable[co] = true
  end
  local okCall, r1, r2, r3 = pcall(nextFn, interactableObjectId, args, ...)
  if co ~= nil and type(self._coAbortable) == "table" then
    self._coAbortable[co] = false
  end
  if type(self._inFlightPlayInteractByCo) == "table" then
    self._inFlightPlayInteractByCo[pKey] = prevFrame
  end
  self._inFlightPlayInteractFrames[frame] = nil
  local function restoreCoAbort()
    if co ~= nil then
      if type(self._coStartRoom) == "table" then
        self._coStartRoom[co] = prevCoRoom
      end
      if type(self._coAbortable) == "table" then
        self._coAbortable[co] = prevCoAbortable
      end
    end
  end
  local function cleanupUnspawned()
    if type(frame.tokens) == "table" then
      for i = 1, #frame.tokens do
        local tok = frame.tokens[i]
        if type(tok) == "table" and tok.removerCo == nil and tok.done ~= true then
          cleanupCancelledInteractAnim(self, g, tok)
        end
      end
    end
  end
  local endRoomInst, endRoom, endMapState = currentRoomContext(self, g)
  local isStaleRoom = isRoomTagStale(startRoomInst, startRoom, startMapState, endRoomInst, endRoom, endMapState)
  cleanupUnspawned()
  restoreCoAbort()
  if not okCall and r1 == STALE_ROOM_ABORT then
    if prevCoAbortable == true then
      error(STALE_ROOM_ABORT, 0)
    end
    return nil
  end
  if isStaleRoom then
    if not okCall then
      error(r1, 0)
    end
    if prevCoAbortable == true then
      error(STALE_ROOM_ABORT, 0)
    end
    return r1, r2, r3
  end
  if not okCall then
    error(r1, 0)
  end
  return r1, r2, r3
end

local WEAPON_KIT_HOOK_NAMES = {
  "UseWeaponKit",
  "PickupWeaponKit",
  "PickupWeaponKitInteractPresentation",
  "UnequipWeaponUpgrade",
  "EquipPlayerWeapon",
  "EquipWeaponUpgrade",
  "DoWeaponShopPurchase",
  "WeaponShopPurchasePreActivatePresentation",
}

local WEAPON_KIT_CO_HOOKS = {
  "UseWeaponKit",
  "PickupWeaponKit",
  "PickupWeaponKitInteractPresentation",
  "UnequipWeaponUpgrade",
  "EquipPlayerWeapon",
  "EquipWeaponUpgrade",
  "DoWeaponShopPurchase",
  "WeaponShopPurchasePreActivatePresentation",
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
  DoWeaponShopPurchase = true,
  WeaponShopPurchasePreActivatePresentation = true,
}

isUnhookedClaimLive = function(rec, curRoomInst, curRoom, curMapState)
  if type(rec) ~= "table" or rec.active ~= true or rec.blocksReleased == true then
    return false
  end
  local co = type(rec.coRef) == "table" and rec.coRef.co or nil
  if type(co) ~= "thread" or coroutine.status(co) == "dead" then
    return false
  end
  if isRoomTagStale(rec.roomInst, rec.room, rec.mapState, curRoomInst, curRoom, curMapState) then
    return false
  end
  if type(rec.blocks) ~= "table" or next(rec.blocks) == nil then
    return false
  end
  return true
end

local function consumeUnhookedBlockClaim(self, pKey, blockName, parentCo, curRoomInst, curRoom, curMapState)
  if type(self._unhookedBlockClaims) ~= "table" then return nil end
  local chosen = nil
  if parentCo ~= nil and type(self._coUnhookedWeaponKit) == "table" then
    local prec = self._coUnhookedWeaponKit[parentCo]
    if type(prec) == "table" and prec.seatKey == pKey
      and type(prec.blocks) == "table" and prec.blocks[blockName] == true
      and isUnhookedClaimLive(prec, curRoomInst, curRoom, curMapState) then
      chosen = prec
    end
  end
  if chosen == nil then
    local bestSeq = nil
    for rec in pairs(self._unhookedBlockClaims) do
      if type(rec) == "table" and rec.seatKey == pKey
        and type(rec.blocks) == "table" and rec.blocks[blockName] == true
        and isUnhookedClaimLive(rec, curRoomInst, curRoom, curMapState) then
        local seq = (type(rec.blockSeq) == "table" and rec.blockSeq[blockName]) or rec.seq or 0
        if bestSeq == nil or seq < bestSeq then
          bestSeq = seq
          chosen = rec
        end
      end
    end
  end
  if chosen == nil then return nil end
  chosen.blocks[blockName] = nil
  if type(chosen.blockSeq) == "table" then
    chosen.blockSeq[blockName] = nil
  end
  if blockName == "PickupWeaponKit" then
    chosen.aspectHolder = nil
  end
  if next(chosen.blocks) == nil then
    chosen.active = false
    self._unhookedBlockClaims[chosen] = nil
    local ownerCo = type(chosen.coRef) == "table" and chosen.coRef.co or nil
    if ownerCo ~= nil then
      if type(self._coUnhookedWeaponKit) == "table" and self._coUnhookedWeaponKit[ownerCo] == chosen then
        self._coUnhookedWeaponKit[ownerCo] = nil
      end
      if chosen.stampedCoRoom == true then
        if type(self._coStartRoom) == "table" then self._coStartRoom[ownerCo] = nil end
        if type(self._coAbortable) == "table" then self._coAbortable[ownerCo] = nil end
      end
    end
  end
  return chosen
end

seatHasOtherLiveUnhookedClaim = function(self, pKey, blockName, excludeClaim, curRoomInst, curRoom, curMapState)
  if type(self._unhookedBlockClaims) ~= "table" then return false end
  for rec in pairs(self._unhookedBlockClaims) do
    if rec ~= excludeClaim and type(rec) == "table" and rec.seatKey == pKey
      and type(rec.blocks) == "table" and rec.blocks[blockName] == true
      and isUnhookedClaimLive(rec, curRoomInst, curRoom, curMapState) then
      return true
    end
  end
  return false
end

seatHasOtherLiveBlockOwner = function(self, g, seat, blockName, excludeClaim)
  local curRoomInst, curRoom, curMapState = currentRoomContext(self, g)
  local pKey = pickupHolderSeatKey(self, seat)
  local holdersBySeat = nil
  if blockName == "PickupWeaponKit" then
    holdersBySeat = self._pickupWeaponKitHoldersBySeat
  elseif blockName == "MelinoeInteractEquip" then
    holdersBySeat = self._interactInputHoldersBySeat
  elseif blockName == "WeaponShopActivate" then
    holdersBySeat = self._weaponShopActivateHoldersBySeat
  end
  if type(holdersBySeat) == "table" and type(holdersBySeat[pKey]) == "table" then
    if pruneOpenerHolderSet(self, holdersBySeat[pKey], curRoomInst, curRoom, curMapState) then
      return true
    end
  end
  return seatHasOtherLiveUnhookedClaim(self, pKey, blockName, excludeClaim, curRoomInst, curRoom, curMapState)
end

releaseUnhookedWeaponKitBlocks = function(self, g, rec)
  if type(rec) ~= "table" or rec.blocksReleased == true or type(rec.blocks) ~= "table" then return end
  rec.blocksReleased = true
  rec.active = false
  if type(self._unhookedBlockClaims) == "table" then
    self._unhookedBlockClaims[rec] = nil
  end
  if type(g) ~= "table" then return end
  local curRoomInst, curRoom, curMapState = currentRoomContext(self, g)
  local seat = rec.seat
  local pKey = rec.seatKey or pickupHolderSeatKey(self, seat)
  local function releaseOne(blockName, holdersBySeat, extBySeat)
    if rec.blocks[blockName] ~= true then return end
    local hasLiveHooked = false
    if type(holdersBySeat) == "table" and type(holdersBySeat[pKey]) == "table" then
      hasLiveHooked = pruneOpenerHolderSet(self, holdersBySeat[pKey], curRoomInst, curRoom, curMapState)
    end
    if hasLiveHooked then
      if type(extBySeat) == "table" and extBySeat[pKey] == true then
        extBySeat[pKey] = false
      end
      return
    end
    if seatHasOtherLiveUnhookedClaim(self, pKey, blockName, rec, curRoomInst, curRoom, curMapState) then
      return
    end
    local function doRem()
      if type(g.RemoveInputBlock) == "function" and seatHoldsInputBlockForRelease(self, blockName) then
        pcall(g.RemoveInputBlock, { Name = blockName })
      end
      if blockName == "WeaponShopActivate" then
        if type(g.UnfreezePlayerUnit) == "function" and seatHoldsMoveBlockForRelease(self, "WeaponShopActivate") then
          pcall(g.UnfreezePlayerUnit, "WeaponShopActivate")
        end
        if type(g.ShowCombatUI) == "function"
          and type(g.MapState) == "table" and type(g.MapState.CombatUIHide) == "table"
          and g.MapState.CombatUIHide.WeaponShopActivate ~= nil then
          pcall(g.ShowCombatUI, "WeaponShopActivate")
        end
      end
    end
    if type(seat) == "number" then
      runInSeat(self, seat, doRem)
    else
      doRem()
    end
  end
  releaseOne("PickupWeaponKit", self._pickupWeaponKitHoldersBySeat, self._pickupWeaponKitExternalBySeat)
  releaseOne("MelinoeInteractEquip", self._interactInputHoldersBySeat, self._interactInputExternalBySeat)
  releaseOne("WeaponShopActivate", self._weaponShopActivateHoldersBySeat, self._weaponShopActivateExternalBySeat)
end

cleanupUnhookedBlockClaim = function(self, g, rec)
  if type(rec) ~= "table" then return end
  rec.active = false
  if type(self._unhookedBlockClaims) == "table" then
    self._unhookedBlockClaims[rec] = nil
  end
  if type(rec.aspectHolder) == "table" then
    local ah = rec.aspectHolder
    if ah.unequippedAspect ~= true and type(ah.preSnap) == "table" and type(g) == "table" then
      local function finalizeSnap()
        if type(ah.startRun) == "table" and g.CurrentRun ~= ah.startRun then return end
        local hero = type(g.CurrentRun) == "table" and type(g.CurrentRun.Hero) == "table"
          and g.CurrentRun.Hero or nil
        if hero ~= nil then
          recordRemovedWeaponEnchantments(ah, g, hero, ah.preSnap, false)
        end
      end
      if type(ah.seat) == "number" then
        runInSeat(self, ah.seat, finalizeSnap)
      else
        finalizeSnap()
      end
    end
    restoreInterruptedWeaponAspect(self, g, ah)
  end
  releaseUnhookedWeaponKitBlocks(self, g, rec)
end

function Game:OnSeatBlockAddInput(seat, args)
  if type(args) ~= "table" then return end
  local blockName = args.Name
  if blockName ~= "PickupWeaponKit" and blockName ~= "MelinoeInteractEquip" and blockName ~= "WeaponShopActivate" then
    return
  end
  local co = coroutine.running()
  if co == nil then return end
  local g = type(rom) == "table" and rom.game or nil
  if type(g) ~= "table" then return end
  local startRoomInst, startRoom, startMapState = currentRoomContext(self, g)
  self._coStartRoom = self._coStartRoom or setmetatable({}, { __mode = "k" })
  self._coAbortable = self._coAbortable or setmetatable({}, { __mode = "k" })
  local stampedCoRoom = false
  if self._coStartRoom[co] == nil then
    self._coStartRoom[co] = { roomInst = startRoomInst, room = startRoom, mapState = startMapState }
    self._coAbortable[co] = true
    stampedCoRoom = true
  end
  local hasHookedOuter = false
  if blockName == "PickupWeaponKit" then
    hasHookedOuter = type(self._inFlightWeaponKitPickupByCo) == "table"
      and self._inFlightWeaponKitPickupByCo[co] ~= nil
      and self._inFlightWeaponKitPickupByCo[co].isShopPurchase ~= true
  elseif blockName == "MelinoeInteractEquip" then
    hasHookedOuter = (type(self._inFlightWeaponKitByCo) == "table" and self._inFlightWeaponKitByCo[co] ~= nil)
      or (type(self._inFlightPlayInteractByCo) == "table" and self._inFlightPlayInteractByCo[co] ~= nil)
      or (type(self._inFlightWeaponKitPickupByCo) == "table" and self._inFlightWeaponKitPickupByCo[co] ~= nil
        and self._inFlightWeaponKitPickupByCo[co].isShopPurchase ~= true)
  elseif blockName == "WeaponShopActivate" then
    hasHookedOuter = type(self._inFlightWeaponShopByCo) == "table"
      and self._inFlightWeaponShopByCo[co] ~= nil
  end
  if not hasHookedOuter then
    self._coUnhookedWeaponKit = self._coUnhookedWeaponKit or setmetatable({}, { __mode = "k" })
    self._unhookedBlockClaims = self._unhookedBlockClaims or {}
    self._unhookedBlockClaimSeq = (self._unhookedBlockClaimSeq or 0) + 1
    local seq = self._unhookedBlockClaimSeq
    local rec = self._coUnhookedWeaponKit[co]
    if rec == nil or rec.active ~= true then
      local coStart = self._coStartRoom[co]
      local resolvedSeat = (type(seat) == "number") and seat or currentSeatForScreenHook(self, g)
      rec = {
        seq = seq,
        seat = resolvedSeat,
        seatKey = pickupHolderSeatKey(self, resolvedSeat),
        coRef = setmetatable({ co = co }, { __mode = "v" }),
        roomInst = coStart.roomInst,
        room = coStart.room,
        mapState = coStart.mapState,
        blocks = {},
        blockSeq = {},
        blocksReleased = false,
        stampedCoRoom = stampedCoRoom,
        aspectHolder = nil,
        active = true,
      }
      self._coUnhookedWeaponKit[co] = rec
    elseif stampedCoRoom then
      rec.stampedCoRoom = true
    end
    self._unhookedBlockClaims[rec] = true
    rec.blocks[blockName] = true
    rec.blockSeq = rec.blockSeq or {}
    rec.blockSeq[blockName] = seq
    rec.blocksReleased = false
    if blockName == "PickupWeaponKit" and type(rec.aspectHolder) ~= "table" then
      local holder = {
        kind = "unhooked_weapon_kit",
        seat = rec.seat,
        roomInst = rec.roomInst,
        room = rec.room,
        mapState = rec.mapState,
      }
      snapshotWeaponKitPreState(self, g, holder, nil)
      local hero = type(g.CurrentRun) == "table" and type(g.CurrentRun.Hero) == "table" and g.CurrentRun.Hero or nil
      holder.preSnap = snapshotHeroWeaponEnchantments(g, hero)
      rec.aspectHolder = holder
    end
  end
end

function Game:SeatUseResume(nextFn, co, threads, func, ...)
  if co ~= nil then
    if func ~= nil then
      local oldRec = type(self._coUnhookedWeaponKit) == "table" and self._coUnhookedWeaponKit[co] or nil
      if type(self._coUnhookedWeaponKit) == "table" then
        self._coUnhookedWeaponKit[co] = nil
      end
      if type(self._inFlightWeaponShopByCo) == "table" then self._inFlightWeaponShopByCo[co] = nil end
      if type(self._inFlightShopPresByCo) == "table" then self._inFlightShopPresByCo[co] = nil end
      if type(self._shopPresChildRoom) == "table" then self._shopPresChildRoom[co] = nil end
      if type(self._coStartRoom) == "table" then self._coStartRoom[co] = nil end
      if type(self._coAbortable) == "table" then self._coAbortable[co] = nil end
      if type(oldRec) == "table" and oldRec.active == true then
        local g = type(rom) == "table" and rom.game or nil
        cleanupUnhookedBlockClaim(self, g, oldRec)
      end
      local parentCo = coroutine.running()
      if parentCo ~= nil and parentCo ~= co then
        self._coParentCo = self._coParentCo or setmetatable({}, { __mode = "kv" })
        self._coParentCo[co] = parentCo
        local inheritedShopRoom = (type(self._inFlightShopPresByCo) == "table" and self._inFlightShopPresByCo[parentCo])
          or (type(self._shopPresChildRoom) == "table" and self._shopPresChildRoom[parentCo])
          or nil
        if inheritedShopRoom ~= nil then
          self._shopPresChildRoom = self._shopPresChildRoom or setmetatable({}, { __mode = "k" })
          self._shopPresChildRoom[co] = inheritedShopRoom
        end
      elseif type(self._coParentCo) == "table" then
        self._coParentCo[co] = nil
      end
      return nextFn(co, threads, func, ...)
    end
    local childShopRoom = type(self._shopPresChildRoom) == "table" and self._shopPresChildRoom[co] or nil
    if type(childShopRoom) == "table" then
      local g = type(rom) == "table" and rom.game or nil
      if type(g) == "table" then
        local curRoomInst, curRoom, curMapState = currentRoomContext(self, g)
        if isRoomTagStale(childShopRoom.roomInst, childShopRoom.room, childShopRoom.mapState, curRoomInst, curRoom, curMapState) then
          self._shopPresChildRoom[co] = nil
          return nil
        end
      end
    end
    local rec = type(self._coUnhookedWeaponKit) == "table" and self._coUnhookedWeaponKit[co] or nil
    if rec ~= nil then
      local g = type(rom) == "table" and rom.game or nil
      if type(g) == "table" then
        local curRoomInst, curRoom, curMapState = currentRoomContext(self, g)
        if isRoomTagStale(rec.roomInst, rec.room, rec.mapState, curRoomInst, curRoom, curMapState) then
          self._coUnhookedWeaponKit[co] = nil
          if type(self._coStartRoom) == "table" then self._coStartRoom[co] = nil end
          if type(self._coAbortable) == "table" then self._coAbortable[co] = nil end
          cleanupUnhookedBlockClaim(self, g, rec)
          return nil
        end
      end
    end
    local shopHolder = type(self._inFlightWeaponShopByCo) == "table" and self._inFlightWeaponShopByCo[co] or nil
    if shopHolder ~= nil then
      local g = type(rom) == "table" and rom.game or nil
      if type(g) == "table" then
        local curRoomInst, curRoom, curMapState = currentRoomContext(self, g)
        if isInFlightEntryStale(shopHolder, curRoomInst, curRoom, curMapState) then
          self._inFlightWeaponShopByCo[co] = nil
          if type(self._inFlightShopPresByCo) == "table" then self._inFlightShopPresByCo[co] = nil end
          if type(self._inFlightWeaponKitPickupByCo) == "table"
            and self._inFlightWeaponKitPickupByCo[co] == shopHolder then
            self._inFlightWeaponKitPickupByCo[co] = nil
          end
          if type(self._coStartRoom) == "table" then self._coStartRoom[co] = nil end
          if type(self._coAbortable) == "table" then self._coAbortable[co] = nil end
          cleanupCancelledWeaponShopPurchase(self, g, shopHolder)
          return nil
        end
      end
    end
  end
  return nextFn(co, threads, func, ...)
end

local MAIN_PICKUP_WEAPON_KIT_CO = {}
local function pickupWeaponKitCoKey()
  return coroutine.running() or MAIN_PICKUP_WEAPON_KIT_CO
end

function Game:SeatUseDoWeaponShopPurchase(nextFn, screen, button, ...)
  local g = type(rom) == "table" and rom.game or nil
  abortIfStaleRoomCo(self, g)
  pruneStaleRoomProgressionState(self, g)
  if type(self.hooks) == "table" and type(g) == "table" then
    Hooks.ensureNames(self.hooks, g, WEAPON_KIT_HOOK_NAMES, true)
  end
  local kKey = pickupWeaponKitCoKey()
  self._inFlightWeaponKitPickupByCo = self._inFlightWeaponKitPickupByCo or setmetatable({}, { __mode = "k" })
  local prevHolder = self._inFlightWeaponKitPickupByCo[kKey]
  if prevHolder ~= nil then
    return nextFn(screen, button, ...)
  end
  local seat = currentSeatForScreenHook(self, g)
  local startRoomInst, startRoom, startMapState = currentRoomContext(self, g)
  local co = coroutine.running()
  local prevCoRoom = nil
  local prevCoAbortable = nil
  if co ~= nil then
    self._coStartRoom = self._coStartRoom or setmetatable({}, { __mode = "k" })
    self._coAbortable = self._coAbortable or setmetatable({}, { __mode = "k" })
    prevCoRoom = self._coStartRoom[co]
    prevCoAbortable = self._coAbortable[co]
    if prevCoAbortable == true and type(prevCoRoom) == "table" then
      startRoomInst, startRoom, startMapState = prevCoRoom.roomInst, prevCoRoom.room, prevCoRoom.mapState
    end
  end
  local itemData = type(button) == "table" and type(button.Data) == "table" and button.Data or nil
  local targetWeapon = nil
  local shopTargetAspect = nil
  if type(itemData) == "table" and type(g) == "table" then
    local td = type(g.TraitData) == "table" and g.TraitData[itemData.TraitUpgrade or itemData.Name] or nil
    if type(td) == "table" and type(td.RequiredWeapon) == "string" and td.RequiredWeapon ~= "" then
      targetWeapon = td.RequiredWeapon
      shopTargetAspect = td.Name or itemData.TraitUpgrade or itemData.Name
    elseif type(g.WeaponData) == "table" and type(g.WeaponData[itemData.Name]) == "table" then
      targetWeapon = itemData.Name
    end
  end
  local gs = type(g) == "table" and type(g.GameState) == "table" and g.GameState or nil
  local hadPrevLastUpgrade = (type(gs) == "table" and type(gs.LastWeaponUpgradeName) == "table" and targetWeapon ~= nil)
  local prevLastUpgrade = hadPrevLastUpgrade and gs.LastWeaponUpgradeName[targetWeapon] or nil
  local skipAutoEquip = type(itemData) == "table" and itemData.SkipAutoEquip == true
  self._weaponUpgradeWriteGen = self._weaponUpgradeWriteGen or {}
  local startWriteGen = nil
  if type(targetWeapon) == "string" and targetWeapon ~= "" and type(shopTargetAspect) == "string" and shopTargetAspect ~= "" then
    self._weaponUpgradeWriteGen[targetWeapon] = (self._weaponUpgradeWriteGen[targetWeapon] or 0) + 1
    startWriteGen = self._weaponUpgradeWriteGen[targetWeapon]
  end
  local holder = {
    kind = "weapon_shop_purchase",
    seat = seat,
    co = co,
    roomInst = startRoomInst,
    room = startRoom,
    mapState = startMapState,
    isShopPurchase = true,
    skipAutoEquip = skipAutoEquip,
    equipFailedPreCommit = false,
    startWriteGen = startWriteGen,
    shopTargetWeapon = targetWeapon,
    shopTargetAspect = shopTargetAspect,
    hadPrevLastWeaponUpgradeName = hadPrevLastUpgrade,
    prevLastWeaponUpgradeName = prevLastUpgrade,
  }
  snapshotWeaponKitPreState(self, g, holder, targetWeapon and { Name = targetWeapon } or nil)
  self._inFlightWeaponShopHolders = self._inFlightWeaponShopHolders or {}
  self._inFlightWeaponShopByCo = self._inFlightWeaponShopByCo or setmetatable({}, { __mode = "k" })
  self._inFlightShopPresByCo = self._inFlightShopPresByCo or setmetatable({}, { __mode = "k" })
  local prevShopByCo = co ~= nil and self._inFlightWeaponShopByCo[co] or nil
  local prevShopPresByCo = co ~= nil and self._inFlightShopPresByCo[co] or nil
  self._inFlightWeaponKitPickupByCo[kKey] = holder
  self._inFlightWeaponShopHolders[holder] = true
  if co ~= nil then
    self._inFlightWeaponShopByCo[co] = holder
    self._inFlightShopPresByCo[co] = { roomInst = startRoomInst, room = startRoom, mapState = startMapState }
  end
  registerWeaponShopActivateHolder(self, g, holder)
  if co ~= nil then
    if not (prevCoAbortable == true and type(prevCoRoom) == "table") then
      self._coStartRoom[co] = { roomInst = startRoomInst, room = startRoom, mapState = startMapState }
    end
    self._coAbortable[co] = true
  end
  local okCall, r1, r2, r3 = pcall(nextFn, screen, button, ...)
  if co ~= nil and type(self._coAbortable) == "table" then
    self._coAbortable[co] = false
  end
  if type(self._inFlightWeaponKitPickupByCo) == "table" then
    self._inFlightWeaponKitPickupByCo[kKey] = prevHolder
  end
  if co ~= nil and type(self._inFlightWeaponShopByCo) == "table" then
    self._inFlightWeaponShopByCo[co] = prevShopByCo
  end
  if co ~= nil and type(self._inFlightShopPresByCo) == "table" then
    self._inFlightShopPresByCo[co] = prevShopPresByCo
  end
  self._inFlightWeaponShopHolders[holder] = nil
  local function restoreCoAbort()
    if co ~= nil then
      if type(self._coStartRoom) == "table" then
        self._coStartRoom[co] = prevCoRoom
      end
      if type(self._coAbortable) == "table" then
        self._coAbortable[co] = prevCoAbortable
      end
    end
  end
  local endRoomInst, endRoom, endMapState = currentRoomContext(self, g)
  local isStaleRoom = isRoomTagStale(startRoomInst, startRoom, startMapState, endRoomInst, endRoom, endMapState)
  if not okCall and r1 == STALE_ROOM_ABORT then
    cleanupCancelledWeaponShopPurchase(self, g, holder)
    restoreCoAbort()
    if prevCoAbortable == true then
      error(STALE_ROOM_ABORT, 0)
    end
    return nil
  end
  if isStaleRoom then
    cleanupCancelledWeaponShopPurchase(self, g, holder)
    restoreCoAbort()
    if not okCall then
      error(r1, 0)
    end
    if prevCoAbortable == true then
      error(STALE_ROOM_ABORT, 0)
    end
    return r1, r2, r3
  end
  if not okCall then
    cleanupCancelledWeaponShopPurchase(self, g, holder)
    restoreCoAbort()
    error(r1, 0)
  end
  if type(targetWeapon) == "string" and targetWeapon ~= "" and type(shopTargetAspect) == "string" and shopTargetAspect ~= "" then
    self._weaponUpgradeWriteGen[targetWeapon] = (self._weaponUpgradeWriteGen[targetWeapon] or 0) + 1
  end
  releaseWeaponShopActivateHolder(self, g, holder, false)
  restoreCoAbort()
  return r1, r2, r3
end

function Game:SeatUseWeaponShopPurchasePreActivatePresentation(nextFn, screen, button, saleData, weaponData, ...)
  local g = type(rom) == "table" and rom.game or nil
  abortIfStaleRoomCo(self, g)
  local co = coroutine.running()
  local prevShopPres = nil
  if co ~= nil then
    self._inFlightShopPresByCo = self._inFlightShopPresByCo or setmetatable({}, { __mode = "k" })
    prevShopPres = self._inFlightShopPresByCo[co]
    if prevShopPres == nil then
      local startRoomInst, startRoom, startMapState = currentRoomContext(self, g)
      self._inFlightShopPresByCo[co] = { roomInst = startRoomInst, room = startRoom, mapState = startMapState }
    end
  end
  local okCall, r1, r2, r3 = pcall(nextFn, screen, button, saleData, weaponData, ...)
  if co ~= nil and type(self._inFlightShopPresByCo) == "table" then
    self._inFlightShopPresByCo[co] = prevShopPres
  end
  if not okCall then
    error(r1, 0)
  end
  abortIfStaleRoomCo(self, g)
  return r1, r2, r3
end

function Game:SeatUseCallFunctionName(nextFn, fnName, ...)
  local g = type(rom) == "table" and rom.game or nil
  if type(fnName) == "string" and type(self.hooks) == "table" and type(g) == "table" then
    if WEAPON_KIT_ENTRY_NAMES[fnName] then
      Hooks.ensureNames(self.hooks, g, WEAPON_KIT_CO_HOOKS, true)
    elseif type(self.hooks.chains) == "table" and self.hooks.chains[fnName] ~= nil then
      Hooks.ensureNames(self.hooks, g, { fnName }, true)
    end
  end
  return nextFn(fnName, ...)
end

function Game:SeatUseLoadMap(nextFn, ...)
  local g = type(rom) == "table" and rom.game or nil
  if type(self.hooks) == "table" and type(g) == "table" then
    Hooks.ensureNames(self.hooks, g, WEAPON_KIT_CO_HOOKS, true)
  end
  local okCall, r1, r2, r3 = pcall(nextFn, ...)
  pruneStaleRoomProgressionState(self, g)
  if not okCall then
    error(r1, 0)
  end
  return r1, r2, r3
end

function Game:SeatUseUseWeaponKit(nextFn, weaponKit, args, user, ...)
  local g = type(rom) == "table" and rom.game or nil
  abortIfStaleRoomCo(self, g)
  pruneStaleRoomProgressionState(self, g)
  if type(self.hooks) == "table" and type(g) == "table" then
    Hooks.ensureNames(self.hooks, g, WEAPON_KIT_HOOK_NAMES, true)
  end
  if type(g) == "table" and type(weaponKit) == "table" and type(weaponKit.Name) == "string" and weaponKit.Name ~= "" then
    local hero = type(g.CurrentRun) == "table" and type(g.CurrentRun.Hero) == "table" and g.CurrentRun.Hero or nil
    if hero ~= nil and type(hero.Weapons) == "table" and hero.Weapons[weaponKit.Name] == true then
      reconcileHeroPrimaryWeapons(g, hero, weaponKit.Name, nil)
    end
  end
  local startRoomInst, startRoom, startMapState = currentRoomContext(self, g)
  local co = coroutine.running()
  local prevCoRoom = nil
  local prevCoAbortable = nil
  if co ~= nil then
    self._coStartRoom = self._coStartRoom or setmetatable({}, { __mode = "k" })
    self._coAbortable = self._coAbortable or setmetatable({}, { __mode = "k" })
    prevCoRoom = self._coStartRoom[co]
    prevCoAbortable = self._coAbortable[co]
    if prevCoAbortable == true and type(prevCoRoom) == "table" then
      startRoomInst, startRoom, startMapState = prevCoRoom.roomInst, prevCoRoom.room, prevCoRoom.mapState
    else
      self._coStartRoom[co] = { roomInst = startRoomInst, room = startRoom, mapState = startMapState }
    end
    self._coAbortable[co] = true
  end
  local okCall, r1, r2, r3 = pcall(nextFn, weaponKit, args, user, ...)
  if co ~= nil and type(self._coAbortable) == "table" then
    self._coAbortable[co] = false
  end
  local function restoreCoAbort()
    if co ~= nil then
      if type(self._coStartRoom) == "table" then
        self._coStartRoom[co] = prevCoRoom
      end
      if type(self._coAbortable) == "table" then
        self._coAbortable[co] = prevCoAbortable
      end
    end
  end
  local endRoomInst, endRoom, endMapState = currentRoomContext(self, g)
  local isStaleRoom = isRoomTagStale(startRoomInst, startRoom, startMapState, endRoomInst, endRoom, endMapState)
  restoreCoAbort()
  if not okCall and r1 == STALE_ROOM_ABORT then
    if prevCoAbortable == true then
      error(STALE_ROOM_ABORT, 0)
    end
    return nil
  end
  if isStaleRoom then
    if not okCall then
      error(r1, 0)
    end
    if prevCoAbortable == true then
      error(STALE_ROOM_ABORT, 0)
    end
    return r1, r2, r3
  end
  if not okCall then
    error(r1, 0)
  end
  return r1, r2, r3
end

function Game:SeatUsePickupWeaponKit(nextFn, weaponKit, args, ...)
  local g = type(rom) == "table" and rom.game or nil
  abortIfStaleRoomCo(self, g)
  pruneStaleRoomProgressionState(self, g)
  if type(self.hooks) == "table" and type(g) == "table" then
    Hooks.ensureNames(self.hooks, g, WEAPON_KIT_HOOK_NAMES, true)
  end
  local seat = currentSeatForScreenHook(self, g)
  local startRoomInst, startRoom, startMapState = currentRoomContext(self, g)
  local co = coroutine.running()
  local kKey = pickupWeaponKitCoKey()
  local prevCoRoom = nil
  local prevCoAbortable = nil
  if co ~= nil then
    self._coStartRoom = self._coStartRoom or setmetatable({}, { __mode = "k" })
    self._coAbortable = self._coAbortable or setmetatable({}, { __mode = "k" })
    prevCoRoom = self._coStartRoom[co]
    prevCoAbortable = self._coAbortable[co]
    if prevCoAbortable == true and type(prevCoRoom) == "table" then
      startRoomInst, startRoom, startMapState = prevCoRoom.roomInst, prevCoRoom.room, prevCoRoom.mapState
    end
  end
  local holder = {
    kind = "pickup_weapon_kit",
    seat = seat,
    weaponKit = weaponKit,
    co = co,
    roomInst = startRoomInst,
    room = startRoom,
    mapState = startMapState,
    inputSeatKey = nil,
  }
  snapshotWeaponKitPreState(self, g, holder, weaponKit)
  self._inFlightWeaponKitPickupByCo = self._inFlightWeaponKitPickupByCo or setmetatable({}, { __mode = "k" })
  self._inFlightWeaponKitPickups = self._inFlightWeaponKitPickups or {}
  local prevHolder = self._inFlightWeaponKitPickupByCo[kKey]
  self._inFlightWeaponKitPickupByCo[kKey] = holder
  self._inFlightWeaponKitPickups[holder] = true
  registerPickupWeaponKitHolder(self, g, holder)
  if co ~= nil then
    if not (prevCoAbortable == true and type(prevCoRoom) == "table") then
      self._coStartRoom[co] = { roomInst = startRoomInst, room = startRoom, mapState = startMapState }
    end
    self._coAbortable[co] = true
  end
  local okCall, r1, r2, r3 = pcall(nextFn, weaponKit, args, ...)
  if co ~= nil and type(self._coAbortable) == "table" then
    self._coAbortable[co] = false
  end
  if type(self._inFlightWeaponKitPickupByCo) == "table" then
    self._inFlightWeaponKitPickupByCo[kKey] = prevHolder
  end
  self._inFlightWeaponKitPickups[holder] = nil
  local function restoreCoAbort()
    if co ~= nil then
      if type(self._coStartRoom) == "table" then
        self._coStartRoom[co] = prevCoRoom
      end
      if type(self._coAbortable) == "table" then
        self._coAbortable[co] = prevCoAbortable
      end
    end
  end
  local endRoomInst, endRoom, endMapState = currentRoomContext(self, g)
  local isStaleRoom = isRoomTagStale(startRoomInst, startRoom, startMapState, endRoomInst, endRoom, endMapState)
  if not okCall and r1 == STALE_ROOM_ABORT then
    cleanupCancelledPickupWeaponKit(self, g, holder)
    restoreCoAbort()
    if prevCoAbortable == true then
      error(STALE_ROOM_ABORT, 0)
    end
    return nil
  end
  if isStaleRoom then
    cleanupCancelledPickupWeaponKit(self, g, holder)
    restoreCoAbort()
    if not okCall then
      error(r1, 0)
    end
    if prevCoAbortable == true then
      error(STALE_ROOM_ABORT, 0)
    end
    return r1, r2, r3
  end
  if not okCall then
    cleanupCancelledPickupWeaponKit(self, g, holder)
    restoreCoAbort()
    error(r1, 0)
  end
  releasePickupWeaponKitHolder(self, g, holder, false)
  restoreCoAbort()
  return r1, r2, r3
end

function Game:SeatUseUnequipWeaponUpgrade(nextFn, ...)
  local g = type(rom) == "table" and rom.game or nil
  abortIfStaleRoomCo(self, g)
  local tok = type(self._inFlightWeaponKitPickupByCo) == "table"
    and self._inFlightWeaponKitPickupByCo[pickupWeaponKitCoKey()] or nil
  if tok == nil then
    local co = coroutine.running()
    local rec = co ~= nil and type(self._coUnhookedWeaponKit) == "table" and self._coUnhookedWeaponKit[co] or nil
    if type(rec) == "table" and rec.active == true then
      if type(rec.aspectHolder) ~= "table" then
        rec.aspectHolder = {
          kind = "unhooked_weapon_kit",
          seat = rec.seat,
          roomInst = rec.roomInst,
          room = rec.room,
          mapState = rec.mapState,
        }
        snapshotWeaponKitPreState(self, g, rec.aspectHolder, nil)
      end
      tok = rec.aspectHolder
    end
  end
  local hero = type(g) == "table" and type(g.CurrentRun) == "table" and type(g.CurrentRun.Hero) == "table"
    and g.CurrentRun.Hero or nil
  clearDanglingHeroLinkedSpells(g, hero, nil)
  local preSnap = nil
  if type(tok) == "table" then
    preSnap = snapshotHeroWeaponEnchantments(g, hero)
  end
  local okCall, r1, r2, r3 = pcall(nextFn, ...)
  if type(tok) == "table" then
    recordRemovedWeaponEnchantments(tok, g, hero, preSnap, not okCall)
  end
  if not okCall then
    error(r1, 0)
  end
  return r1, r2, r3
end

function Game:SeatUseEquipPlayerWeapon(nextFn, weaponKit, ...)
  local g = type(rom) == "table" and rom.game or nil
  abortIfStaleRoomCo(self, g)
  local tok = type(self._inFlightWeaponKitPickupByCo) == "table"
    and self._inFlightWeaponKitPickupByCo[pickupWeaponKitCoKey()] or nil
  if tok == nil then
    local co = coroutine.running()
    local rec = co ~= nil and type(self._coUnhookedWeaponKit) == "table" and self._coUnhookedWeaponKit[co] or nil
    if type(rec) == "table" and rec.active == true and type(rec.aspectHolder) == "table" then
      tok = rec.aspectHolder
    end
  end
  local livePrimary = getCurrentEquippedWeaponName(g)
    or (type(tok) == "table" and tok.prevPrimaryWeapon)
    or nil
  local newWeaponName = (type(weaponKit) == "table" and type(weaponKit.Name) == "string" and weaponKit.Name ~= "")
    and weaponKit.Name or nil
  if type(tok) == "table" and tok.newWeaponName == nil and newWeaponName ~= nil then
    tok.newWeaponName = newWeaponName
  end
  local preHero = type(g) == "table" and type(g.CurrentRun) == "table" and type(g.CurrentRun.Hero) == "table"
    and g.CurrentRun.Hero or nil
  local prevHeroWeapons = (type(preHero) == "table" and type(preHero.Weapons) == "table")
    and deepCopyTable(preHero.Weapons) or nil
  local preGs = type(g) == "table" and type(g.GameState) == "table" and g.GameState or nil
  local preRun = type(g) == "table" and type(g.CurrentRun) == "table" and g.CurrentRun or nil
  local hadPrevTouchedMap = (preGs ~= nil and type(preGs.WeaponsTouched) == "table")
  local prevWeaponTouched = (hadPrevTouchedMap and newWeaponName ~= nil) and preGs.WeaponsTouched[newWeaponName] or nil
  local hadPrevGsUnlockedMap = (preGs ~= nil and type(preGs.WeaponsUnlocked) == "table")
  local prevGsWeaponUnlocked = (hadPrevGsUnlockedMap and newWeaponName ~= nil) and preGs.WeaponsUnlocked[newWeaponName] or nil
  local hadPrevRunUnlockedMap = (preRun ~= nil and type(preRun.WeaponsUnlocked) == "table")
  local prevRunWeaponUnlocked = (hadPrevRunUnlockedMap and newWeaponName ~= nil) and preRun.WeaponsUnlocked[newWeaponName] or nil
  local eqMap = type(g) == "table" and type(g.MapState) == "table" and type(g.MapState.EquippedWeapons) == "table"
    and g.MapState.EquippedWeapons or nil
  local hadEquippedWeaponsMap = (eqMap ~= nil)
  local prevLiveInMapEquipped = hadEquippedWeaponsMap and livePrimary ~= nil and eqMap[livePrimary] == true or false
  local prevTargetInMapEquipped = hadEquippedWeaponsMap and newWeaponName ~= nil and eqMap[newWeaponName] == true or false
  local okCall, r1, r2, r3 = pcall(nextFn, weaponKit, ...)
  if not okCall then
    if r1 ~= STALE_ROOM_ABORT and type(g) == "table" then
      local hero = type(g.CurrentRun) == "table" and type(g.CurrentRun.Hero) == "table" and g.CurrentRun.Hero or nil
      local gs = type(g.GameState) == "table" and g.GameState or nil
      local targetWeapon = newWeaponName
        or (type(gs) == "table" and type(gs.PrimaryWeaponName) == "string" and gs.PrimaryWeaponName ~= "" and gs.PrimaryWeaponName)
        or nil
      local curEqMap = type(g.MapState) == "table" and type(g.MapState.EquippedWeapons) == "table"
        and g.MapState.EquippedWeapons or nil
      local nativeDidNotCommit = hadEquippedWeaponsMap
        and prevLiveInMapEquipped == true
        and curEqMap ~= nil
        and livePrimary ~= nil
        and targetWeapon ~= nil
        and targetWeapon ~= livePrimary
        and not prevTargetInMapEquipped
        and curEqMap[livePrimary] == true
        and curEqMap[targetWeapon] ~= true
      local samePrimaryFailed = (livePrimary ~= nil and targetWeapon == livePrimary
        and (not hadEquippedWeaponsMap or (curEqMap ~= nil and curEqMap[livePrimary] == true)))
      if type(tok) == "table" and (nativeDidNotCommit or samePrimaryFailed) then
        tok.equipFailedPreCommit = true
      end
      if nativeDidNotCommit then
        if type(gs) == "table" then
          gs.PrimaryWeaponName = livePrimary
          if hadPrevTouchedMap and type(gs.WeaponsTouched) == "table" then
            gs.WeaponsTouched[targetWeapon] = prevWeaponTouched
          end
          if hadPrevGsUnlockedMap and type(gs.WeaponsUnlocked) == "table" then
            gs.WeaponsUnlocked[targetWeapon] = prevGsWeaponUnlocked
          end
        end
        if type(g.CurrentRun) == "table" and hadPrevRunUnlockedMap and type(g.CurrentRun.WeaponsUnlocked) == "table" then
          g.CurrentRun.WeaponsUnlocked[targetWeapon] = prevRunWeaponUnlocked
        end
        if type(hero) == "table" and type(hero.Weapons) == "table" then
          if type(prevHeroWeapons) == "table" then
            for k in pairs(hero.Weapons) do
              if prevHeroWeapons[k] == nil then
                hero.Weapons[k] = nil
              end
            end
            for k, v in pairs(prevHeroWeapons) do
              hero.Weapons[k] = v
            end
          else
            hero.Weapons[targetWeapon] = nil
            local wd = type(g.WeaponData) == "table" and g.WeaponData[targetWeapon] or nil
            if type(wd) == "table" and type(wd.SecondaryWeapon) == "string" then
              hero.Weapons[wd.SecondaryWeapon] = nil
            end
            hero.Weapons[livePrimary] = true
          end
        end
      elseif hero ~= nil and targetWeapon ~= nil and type(gs) == "table" and gs.PrimaryWeaponName == targetWeapon
        and (not prevLiveInMapEquipped or (curEqMap ~= nil and curEqMap[targetWeapon] == true)) then
        reconcileHeroPrimaryWeapons(g, hero, targetWeapon, livePrimary)
      end
    end
    error(r1, 0)
  end
  if type(tok) == "table" then
    tok.equippedNewWeapon = true
    tok.newWeaponName = tok.newWeaponName or getCurrentEquippedWeaponName(g)
  end
  return r1, r2, r3
end

function Game:SeatUseEquipWeaponUpgrade(nextFn, ...)
  if self._restoringWeaponAspect == true then
    return nextFn(...)
  end
  local g = type(rom) == "table" and rom.game or nil
  abortIfStaleRoomCo(self, g)
  local r1, r2, r3 = nextFn(...)
  local tok = type(self._inFlightWeaponKitPickupByCo) == "table"
    and self._inFlightWeaponKitPickupByCo[pickupWeaponKitCoKey()] or nil
  if tok == nil then
    local co = coroutine.running()
    local rec = co ~= nil and type(self._coUnhookedWeaponKit) == "table" and self._coUnhookedWeaponKit[co] or nil
    if type(rec) == "table" and rec.active == true and type(rec.aspectHolder) == "table" then
      tok = rec.aspectHolder
    end
  end
  if type(tok) == "table" then
    tok.equippedNewAspect = true
  end
  return r1, r2, r3
end

function Game:SeatUsePickupWeaponKitInteractPresentation(nextFn, weaponKit, ...)
  local g = type(rom) == "table" and rom.game or nil
  abortIfStaleRoomCo(self, g)
  pruneStaleRoomProgressionState(self, g)
  local seat = currentSeatForScreenHook(self, g)
  local startRoomInst, startRoom, startMapState = currentRoomContext(self, g)
  local co = coroutine.running()
  local wKey = weaponKitCoKey()
  local prevCoRoom = nil
  local prevCoAbortable = nil
  if co ~= nil then
    self._coStartRoom = self._coStartRoom or setmetatable({}, { __mode = "k" })
    self._coAbortable = self._coAbortable or setmetatable({}, { __mode = "k" })
    prevCoRoom = self._coStartRoom[co]
    prevCoAbortable = self._coAbortable[co]
    if prevCoAbortable == true and type(prevCoRoom) == "table" then
      startRoomInst, startRoom, startMapState = prevCoRoom.roomInst, prevCoRoom.room, prevCoRoom.mapState
    end
  end
  local tok = registerInteractAnimHolders(self, g, nil, {
    hasInput = true,
    hasTimer = false,
    ownerCo = co,
    removerCo = nil,
  })
  local frame = {
    kind = "weapon_kit_interact",
    seat = seat,
    ownerCo = co,
    tok = tok,
    roomInst = startRoomInst,
    room = startRoom,
    mapState = startMapState,
  }
  self._inFlightWeaponKitByCo = self._inFlightWeaponKitByCo or setmetatable({}, { __mode = "k" })
  self._inFlightWeaponKitFrames = self._inFlightWeaponKitFrames or {}
  local prevFrame = self._inFlightWeaponKitByCo[wKey]
  self._inFlightWeaponKitByCo[wKey] = frame
  self._inFlightWeaponKitFrames[frame] = true
  if co ~= nil then
    if not (prevCoAbortable == true and type(prevCoRoom) == "table") then
      self._coStartRoom[co] = { roomInst = startRoomInst, room = startRoom, mapState = startMapState }
    end
    self._coAbortable[co] = true
  end
  local okCall, r1, r2, r3 = pcall(nextFn, weaponKit, ...)
  if co ~= nil and type(self._coAbortable) == "table" then
    self._coAbortable[co] = false
  end
  if type(self._inFlightWeaponKitByCo) == "table" then
    self._inFlightWeaponKitByCo[wKey] = prevFrame
  end
  self._inFlightWeaponKitFrames[frame] = nil
  local endRoomInst, endRoom, endMapState = currentRoomContext(self, g)
  local isStaleRoom = isRoomTagStale(startRoomInst, startRoom, startMapState, endRoomInst, endRoom, endMapState)
  if type(tok) == "table" and tok.done ~= true and (tok.removerCo == nil or isStaleRoom) then
    cleanupCancelledInteractAnim(self, g, tok)
  end
  if co ~= nil then
    if type(self._coStartRoom) == "table" then
      self._coStartRoom[co] = prevCoRoom
    end
    if type(self._coAbortable) == "table" then
      self._coAbortable[co] = prevCoAbortable
    end
  end
  if not okCall and r1 == STALE_ROOM_ABORT then
    if prevCoAbortable == true then
      error(STALE_ROOM_ABORT, 0)
    end
    return nil
  end
  if isStaleRoom then
    if not okCall then
      error(r1, 0)
    end
    if prevCoAbortable == true then
      error(STALE_ROOM_ABORT, 0)
    end
    return r1, r2, r3
  end
  if not okCall then
    error(r1, 0)
  end
  return r1, r2, r3
end

function Game:SeatUseRemoveInteractAnimationInputBlock(nextFn, ...)
  local g = type(rom) == "table" and rom.game or nil
  abortIfStaleRoomCo(self, g)
  local startRoomInst, startRoom, startMapState = currentRoomContext(self, g)
  local co = coroutine.running()
  local rKey = interactRemoverCoKey()
  local seat = currentSeatForScreenHook(self, g)
  local pKey = pickupHolderSeatKey(self, seat)

  -- If spawned by a stale PlayInteractAnimation or PickupWeaponKitInteractPresentation
  -- coroutine that woke up after a direct room load, bail immediately without touching
  -- the new room's blocks.
  if type(self._inFlightPlayInteractFrames) == "table" then
    for frame in pairs(self._inFlightPlayInteractFrames) do
      if type(frame) == "table" and isCallerCoActive(frame.ownerCo, co)
        and isInFlightEntryStale(frame, startRoomInst, startRoom, startMapState) then
        return nil
      end
    end
  end
  if type(self._inFlightWeaponKitFrames) == "table" then
    for frame in pairs(self._inFlightWeaponKitFrames) do
      if type(frame) == "table" and isCallerCoActive(frame.ownerCo, co)
        and isInFlightEntryStale(frame, startRoomInst, startRoom, startMapState) then
        return nil
      end
    end
  end

  local parentCo = co ~= nil and type(self._coParentCo) == "table" and self._coParentCo[co] or nil
  local parentUnhookedRec = parentCo ~= nil and type(self._coUnhookedWeaponKit) == "table"
    and self._coUnhookedWeaponKit[parentCo] or nil
  local hasParentUnhookedEquip = type(parentUnhookedRec) == "table"
    and parentUnhookedRec.seatKey == pKey
    and type(parentUnhookedRec.blocks) == "table"
    and parentUnhookedRec.blocks.MelinoeInteractEquip == true
    and isUnhookedClaimLive(parentUnhookedRec, startRoomInst, startRoom, startMapState)
  local boundTok = nil
  if not hasParentUnhookedEquip and type(self._inFlightInteractAnims) == "table" then
    for tok in pairs(self._inFlightInteractAnims) do
      if type(tok) == "table" and tok.done ~= true and tok.removerCo == nil
        and tok.inputSeatKey == pKey
        and isCallerCoActive(tok.ownerCo, co)
        and isOpenerHolderLive(self, tok, startRoomInst, startRoom, startMapState) then
        boundTok = tok
        break
      end
    end
  end
  if boundTok ~= nil then
    boundTok.removerCo = co or rKey
  else
    -- Unhooked input-only caller (e.g. dynamically loaded PickupWeaponKitInteractPresentation):
    -- bind an input-only holder (hasTimer = false) so LoadMap / LoadMapInternal unwinds
    -- stock:MelinoeInteractEquip cleanly while never stealing another caller's timer holder.
    local currentlyHeld = false
    local function readInput()
      currentlyHeld = currentSeatHoldsInputBlock(self, "MelinoeInteractEquip") == true
    end
    if type(seat) == "number" and type(g) == "table" then
      runInSeat(self, seat, readInput)
    else
      readInput()
    end
    if currentlyHeld then
      consumeUnhookedBlockClaim(self, pKey, "MelinoeInteractEquip", parentCo, startRoomInst, startRoom, startMapState)
      boundTok = registerInteractAnimHolders(self, g, nil, {
        hasInput = true,
        hasTimer = false,
        assumeOwnInput = true,
        ownerCo = co or rKey,
        removerCo = co or rKey,
      })
    end
  end

  self._inFlightInteractRemoversByCo = self._inFlightInteractRemoversByCo or setmetatable({}, { __mode = "k" })
  self._interactRemoverTokenByCo = self._interactRemoverTokenByCo or setmetatable({}, { __mode = "k" })
  local prevIsRemover = self._inFlightInteractRemoversByCo[rKey]
  local prevBoundTok = self._interactRemoverTokenByCo[rKey]
  self._inFlightInteractRemoversByCo[rKey] = true
  self._interactRemoverTokenByCo[rKey] = boundTok

  local prevCoRoom = nil
  local prevCoAbortable = nil
  if co ~= nil then
    self._coStartRoom = self._coStartRoom or setmetatable({}, { __mode = "k" })
    self._coAbortable = self._coAbortable or setmetatable({}, { __mode = "k" })
    prevCoRoom = self._coStartRoom[co]
    prevCoAbortable = self._coAbortable[co]
    if prevCoAbortable == true and type(prevCoRoom) == "table" then
      startRoomInst, startRoom, startMapState = prevCoRoom.roomInst, prevCoRoom.room, prevCoRoom.mapState
    else
      self._coStartRoom[co] = { roomInst = startRoomInst, room = startRoom, mapState = startMapState }
    end
    self._coAbortable[co] = true
  end
  local okCall, r1, r2, r3 = pcall(nextFn, ...)
  if co ~= nil and type(self._coAbortable) == "table" then
    self._coAbortable[co] = false
  end
  if type(self._inFlightInteractRemoversByCo) == "table" then
    self._inFlightInteractRemoversByCo[rKey] = prevIsRemover
  end
  if type(self._interactRemoverTokenByCo) == "table" then
    self._interactRemoverTokenByCo[rKey] = prevBoundTok
  end
  local function restoreCoAbort()
    if co ~= nil then
      if type(self._coStartRoom) == "table" then
        self._coStartRoom[co] = prevCoRoom
      end
      if type(self._coAbortable) == "table" then
        self._coAbortable[co] = prevCoAbortable
      end
    end
  end
  local endRoomInst, endRoom, endMapState = currentRoomContext(self, g)
  local isStaleRoom = isRoomTagStale(startRoomInst, startRoom, startMapState, endRoomInst, endRoom, endMapState)
  if not okCall and r1 == STALE_ROOM_ABORT then
    if boundTok ~= nil then
      cleanupCancelledInteractAnim(self, g, boundTok)
    end
    restoreCoAbort()
    if prevCoAbortable == true then
      error(STALE_ROOM_ABORT, 0)
    end
    return nil
  end
  if isStaleRoom then
    if boundTok ~= nil then
      cleanupCancelledInteractAnim(self, g, boundTok)
    end
    restoreCoAbort()
    if not okCall then
      error(r1, 0)
    end
    if prevCoAbortable == true then
      error(STALE_ROOM_ABORT, 0)
    end
    return r1, r2, r3
  end
  if not okCall then
    if boundTok ~= nil then
      cleanupCancelledInteractAnim(self, g, boundTok)
    end
    restoreCoAbort()
    error(r1, 0)
  end
  if boundTok ~= nil then
    if type(self._inFlightInteractAnims) == "table" then
      self._inFlightInteractAnims[boundTok] = nil
    end
    releaseInteractAnimHolders(self, g, boundTok, false)
  end
  restoreCoAbort()
  return r1, r2, r3
end

local MAIN_LOOT_PICKUP_CO = {}
local function lootPickupCoKey()
  return coroutine.running() or MAIN_LOOT_PICKUP_CO
end

function Game:SeatUseHandleLootPickup(nextFn, currentRun, loot, args, ...)
  local g = type(rom) == "table" and rom.game or nil
  abortIfStaleRoomCo(self, g)
  pruneStaleRoomProgressionState(self, g)
  local seat = currentSeatForScreenHook(self, g)
  local startRoomInst, startRoom, startMapState = currentRoomContext(self, g)
  local startRun = (type(currentRun) == "table" and currentRun)
    or (type(g) == "table" and type(g.CurrentRun) == "table" and g.CurrentRun)
    or nil
  local co = coroutine.running()
  local prevCoRoom = nil
  local prevCoAbortable = nil
  if co ~= nil then
    self._coStartRoom = self._coStartRoom or setmetatable({}, { __mode = "k" })
    self._coAbortable = self._coAbortable or setmetatable({}, { __mode = "k" })
    prevCoRoom = self._coStartRoom[co]
    prevCoAbortable = self._coAbortable[co]
    if prevCoAbortable == true and type(prevCoRoom) == "table" then
      startRoomInst, startRoom, startMapState = prevCoRoom.roomInst, prevCoRoom.room, prevCoRoom.mapState
    end
  end
  local extHandleLootInput = false
  local function readExtInput()
    extHandleLootInput = currentSeatHoldsInputBlock(self, "HandleLootPickup") == true
  end
  if type(seat) == "number" and type(g) == "table" then
    runInSeat(self, seat, readExtInput)
  else
    readExtInput()
  end
  local lCoKey = lootPickupCoKey()
  local holder = {
    kind = "loot_pickup",
    seat = seat,
    loot = loot,
    co = co,
    startRun = startRun,
    roomInst = startRoomInst,
    room = startRoom,
    mapState = startMapState,
    timerWaitDone = false,
    extHandleLootInput = extHandleLootInput,
    protSeatKey = nil,
  }
  self._inFlightLootPickupByCo = self._inFlightLootPickupByCo or setmetatable({}, { __mode = "k" })
  self._inFlightLootPickups = self._inFlightLootPickups or {}
  local prevLootByCo = self._inFlightLootPickupByCo[lCoKey]
  self._inFlightLootPickupByCo[lCoKey] = holder
  self._inFlightLootPickups[holder] = true
  registerHandleLootTimerHolder(self, g, holder)
  registerHandleLootProtHolder(self, g, holder)
  if co ~= nil then
    if not (prevCoAbortable == true and type(prevCoRoom) == "table") then
      self._coStartRoom[co] = { roomInst = startRoomInst, room = startRoom, mapState = startMapState }
    end
    self._coAbortable[co] = true
  end
  local okCall, r1, r2, r3 = pcall(nextFn, currentRun, loot, args, ...)
  if co ~= nil and type(self._coAbortable) == "table" then
    self._coAbortable[co] = false
  end
  local function restoreCoAbort()
    if co ~= nil then
      if type(self._coStartRoom) == "table" then
        self._coStartRoom[co] = prevCoRoom
      end
      if type(self._coAbortable) == "table" then
        self._coAbortable[co] = prevCoAbortable
      end
    end
  end
  if type(self._inFlightLootPickupByCo) == "table" then
    self._inFlightLootPickupByCo[lCoKey] = prevLootByCo
  end
  self._inFlightLootPickups[holder] = nil
  local endRoomInst, endRoom, endMapState = currentRoomContext(self, g)
  local isStaleRoom = isRoomTagStale(startRoomInst, startRoom, startMapState, endRoomInst, endRoom, endMapState)
  if not okCall and r1 == STALE_ROOM_ABORT then
    cleanupCancelledHandleLootPickup(self, g, holder, false)
    restoreCoAbort()
    if prevCoAbortable == true then
      error(STALE_ROOM_ABORT, 0)
    end
    return nil
  end
  if isStaleRoom then
    cleanupCancelledHandleLootPickup(self, g, holder, false)
    restoreCoAbort()
    if not okCall then
      error(r1, 0)
    end
    if prevCoAbortable == true then
      error(STALE_ROOM_ABORT, 0)
    end
    return r1, r2, r3
  end
  if not okCall then
    cleanupCancelledHandleLootPickup(self, g, holder, true)
    restoreCoAbort()
    error(r1, 0)
  end
  releaseHandleLootTimerBlock(self, g, holder, false)
  releaseHandleLootProtHolder(self, g, holder, false)
  restoreCoAbort()
  return r1, r2, r3
end

function Game:SeatUseLootPickupPresentation(nextFn, loot, args, ...)
  local g = type(rom) == "table" and rom.game or nil
  abortIfStaleRoomCo(self, g)
  pruneStaleRoomProgressionState(self, g)
  local skipBoon = type(args) == "table" and args.SkipBoonInteractPresentation == true
  local token = nil
  local pCoKey = nil
  local prevPickupByCo = nil
  if not skipBoon and type(g) == "table" then
    local seat = currentSeatForScreenHook(self, g)
    local pKey = pickupHolderSeatKey(self, seat)
    local co = coroutine.running()
    local talentByCo = type(self._inFlightTalentByCo) == "table" and self._inFlightTalentByCo[talentCoKey()] or nil
    local spellByCo = type(self._inFlightSpellByCo) == "table" and self._inFlightSpellByCo[spellCoKey()] or nil
    local pHolders = type(self._openerPickupHoldersBySeat) == "table" and self._openerPickupHoldersBySeat[pKey] or nil
    local alreadyTracked = type(pHolders) == "table"
      and ((type(talentByCo) == "table" and pHolders[talentByCo] == true)
        or (type(spellByCo) == "table" and pHolders[spellByCo] == true))
    if not alreadyTracked then
      local curRoomInst, curRoom, curMapState = currentRoomContext(self, g)
      token = {
        kind = "pickup",
        seat = seat,
        spellItem = loot or true,
        co = co,
        roomInst = curRoomInst,
        room = curRoom,
        mapState = curMapState,
        pickupSeatKey = nil,
      }
      pCoKey = pickupCoKey()
      self._inFlightPickupByCo = self._inFlightPickupByCo or setmetatable({}, { __mode = "k" })
      self._inFlightPickupPresentations = self._inFlightPickupPresentations or {}
      prevPickupByCo = self._inFlightPickupByCo[pCoKey]
      self._inFlightPickupByCo[pCoKey] = token
      self._inFlightPickupPresentations[token] = true
      registerOpenerPickupHolder(self, g, token)
    end
  end
  if token == nil then
    local r1, r2, r3 = nextFn(loot, args, ...)
    abortIfStaleRoomCo(self, g)
    return r1, r2, r3
  end
  local okCall, r1, r2, r3 = pcall(nextFn, loot, args, ...)
  if type(self._inFlightPickupByCo) == "table" then
    self._inFlightPickupByCo[pCoKey] = prevPickupByCo
  end
  if type(self._inFlightPickupPresentations) == "table" then
    self._inFlightPickupPresentations[token] = nil
  end
  local co = coroutine.running()
  local savedAbortable = co ~= nil and type(self._coAbortable) == "table" and self._coAbortable[co] or nil
  if not okCall then
    if co ~= nil and type(self._coAbortable) == "table" then
      self._coAbortable[co] = false
    end
    releaseOpenerPickupAndTimerBlocks(self, g, token, true)
    if co ~= nil and type(self._coAbortable) == "table" then
      self._coAbortable[co] = savedAbortable
    end
    error(r1, 0)
  end
  local isStale = isCurrentCoRoomStale(self, g)
  if co ~= nil and type(self._coAbortable) == "table" then
    self._coAbortable[co] = false
  end
  releaseOpenerPickupAndTimerBlocks(self, g, token, isStale)
  if co ~= nil and type(self._coAbortable) == "table" then
    self._coAbortable[co] = savedAbortable
  end
  abortIfStaleRoomCo(self, g)
  return r1, r2, r3
end

function Game:SeatUseRecordConsumableItem(nextFn, item, ...)
  local g = type(rom) == "table" and rom.game or nil
  abortIfStaleRoomCo(self, g)
  local r1, r2, r3 = nextFn(item, ...)
  local coKey = talentCoKey()
  local byCo = type(self._inFlightTalentByCo) == "table" and self._inFlightTalentByCo[coKey] or nil
  if type(byCo) == "table" then
    byCo.consumableRecorded = true
  end
  if type(item) == "table" then
    local curRoomInst, curRoom, curMapState = currentRoomContext(self, g)
    self._coRecordedConsumable = self._coRecordedConsumable or setmetatable({}, { __mode = "k" })
    self._coRecordedConsumable[coKey] = {
      item = item,
      objectId = item.ObjectId,
      roomInst = curRoomInst,
      room = curRoom,
      mapState = curMapState,
    }
  end
  return r1, r2, r3
end

function Game:SeatUseSelectSpellPresentation(nextFn, screen, button, ...)
  local g = type(rom) == "table" and rom.game or nil
  abortIfStaleRoomCo(self, g)
  local r1, r2, r3 = nextFn(screen, button, ...)
  abortIfStaleRoomCo(self, g)
  return r1, r2, r3
end

function Game:SeatUseSetConfigOption(nextFn, args, ...)
  local g = type(rom) == "table" and rom.game or nil
  abortIfStaleRoomCo(self, g)
  return nextFn(args, ...)
end

function Game:SeatUseRemoveInputBlock(nextFn, args, ...)
  local g = type(rom) == "table" and rom.game or nil
  abortIfStaleRoomCo(self, g)
  local blockName = type(args) == "table" and args.Name or nil
  local removedUnhookedRec = nil
  local removedHookedInteract = false
  if blockName == "PickupWeaponKit" or blockName == "MelinoeInteractEquip" or blockName == "WeaponShopActivate" then
    local co = coroutine.running()
    if co ~= nil and type(self._coUnhookedWeaponKit) == "table" and type(self._coUnhookedWeaponKit[co]) == "table" then
      local rec = self._coUnhookedWeaponKit[co]
      if type(rec.blocks) == "table" and rec.blocks[blockName] == true then
        removedUnhookedRec = rec
        rec.blocks[blockName] = nil
        if type(rec.blockSeq) == "table" then
          rec.blockSeq[blockName] = nil
        end
        if blockName == "PickupWeaponKit" then
          rec.aspectHolder = nil
        end
        if next(rec.blocks) == nil then
          rec.active = false
          if type(self._unhookedBlockClaims) == "table" then
            self._unhookedBlockClaims[rec] = nil
          end
          self._coUnhookedWeaponKit[co] = nil
          if rec.stampedCoRoom == true then
            if type(self._coStartRoom) == "table" then self._coStartRoom[co] = nil end
            if type(self._coAbortable) == "table" then self._coAbortable[co] = nil end
          end
        end
      end
    end
  end
  if blockName == "LootPickupFunction"
    and type(self._openerPickupHoldersBySeat) == "table" then
    local co = coroutine.running()
    local talentByCo = type(self._inFlightTalentByCo) == "table" and self._inFlightTalentByCo[talentCoKey()] or nil
    local spellByCo = type(self._inFlightSpellByCo) == "table" and self._inFlightSpellByCo[spellCoKey()] or nil
    local pickupByCo = type(self._inFlightPickupByCo) == "table" and self._inFlightPickupByCo[pickupCoKey()] or nil
    local coTracker = talentByCo or spellByCo or pickupByCo
    local seat = (type(coTracker) == "table" and coTracker.seat) or currentSeatForScreenHook(self, g)
    local pKey = (type(coTracker) == "table" and coTracker.pickupSeatKey) or pickupHolderSeatKey(self, seat)
    local holders = self._openerPickupHoldersBySeat[pKey]
    if type(holders) == "table" then
      local removedSelf = false
      if type(talentByCo) == "table" then
        if holders[talentByCo] == true then removedSelf = true end
        holders[talentByCo] = nil
        talentByCo.pickupWaitDone = true
      end
      if type(spellByCo) == "table" then
        if holders[spellByCo] == true then removedSelf = true end
        holders[spellByCo] = nil
        spellByCo.pickupWaitDone = true
      end
      if type(pickupByCo) == "table" then
        if holders[pickupByCo] == true then removedSelf = true end
        holders[pickupByCo] = nil
        pickupByCo.pickupWaitDone = true
      end
      if co ~= nil then
        for tr in pairs(holders) do
          if type(tr) == "table" and tr.co == co then
            removedSelf = true
            holders[tr] = nil
            tr.pickupWaitDone = true
          end
        end
      end
      local isTrackedCaller = removedSelf or (coTracker ~= nil)
      local curRoomInst, curRoom, curMapState = currentRoomContext(self, g)
      if pruneOpenerHolderSet(self, holders, curRoomInst, curRoom, curMapState) then
        self._openerPickupDeferredReleaseBySeat = self._openerPickupDeferredReleaseBySeat or {}
        self._openerPickupDeferredReleaseBySeat[pKey] = true
        if not isTrackedCaller and type(self._openerPickupExternalBySeat) == "table"
          and self._openerPickupExternalBySeat[pKey] == true then
          self._openerPickupExternalBySeat[pKey] = false
        end
        return
      end
      self._openerPickupHoldersBySeat[pKey] = nil
      if type(self._openerPickupExternalBySeat) == "table" then
        self._openerPickupExternalBySeat[pKey] = nil
      end
      if type(self._openerPickupDeferredReleaseBySeat) == "table" then
        self._openerPickupDeferredReleaseBySeat[pKey] = nil
      end
    end
  elseif blockName == "UseLoot"
    and type(self._useLootInputHoldersBySeat) == "table" then
    local co = coroutine.running()
    local useByCo = type(self._inFlightUseLootByCo) == "table" and self._inFlightUseLootByCo[useLootCoKey()] or nil
    local seat = (type(useByCo) == "table" and useByCo.seat) or currentSeatForScreenHook(self, g)
    local pKey = (type(useByCo) == "table" and useByCo.inputSeatKey) or pickupHolderSeatKey(self, seat)
    local holders = self._useLootInputHoldersBySeat[pKey]
    if type(holders) == "table" then
      local removedSelf = false
      if type(useByCo) == "table" then
        if holders[useByCo] == true then removedSelf = true end
        holders[useByCo] = nil
      end
      if co ~= nil then
        for h in pairs(holders) do
          if type(h) == "table" and h.co == co then
            removedSelf = true
            holders[h] = nil
          end
        end
      end
      local isTrackedCaller = removedSelf or (useByCo ~= nil)
      local curRoomInst, curRoom, curMapState = currentRoomContext(self, g)
      if pruneOpenerHolderSet(self, holders, curRoomInst, curRoom, curMapState) then
        self._useLootInputDeferredReleaseBySeat = self._useLootInputDeferredReleaseBySeat or {}
        self._useLootInputDeferredReleaseBySeat[pKey] = true
        if not isTrackedCaller and type(self._useLootInputExternalBySeat) == "table"
          and self._useLootInputExternalBySeat[pKey] == true then
          self._useLootInputExternalBySeat[pKey] = false
        end
        return
      end
      self._useLootInputHoldersBySeat[pKey] = nil
      if type(self._useLootInputExternalBySeat) == "table" then
        self._useLootInputExternalBySeat[pKey] = nil
      end
      if type(self._useLootInputDeferredReleaseBySeat) == "table" then
        self._useLootInputDeferredReleaseBySeat[pKey] = nil
      end
    end
  elseif blockName == "MelinoeInteractEquip"
    and type(self._interactInputHoldersBySeat) == "table" then
    local co = coroutine.running()
    local rKey = interactRemoverCoKey()
    local isRemover = type(self._inFlightInteractRemoversByCo) == "table"
      and self._inFlightInteractRemoversByCo[rKey] == true
    local boundTok = type(self._interactRemoverTokenByCo) == "table"
      and self._interactRemoverTokenByCo[rKey] or nil
    local seat = (type(boundTok) == "table" and boundTok.seat) or currentSeatForScreenHook(self, g)
    local pKey = (type(boundTok) == "table" and boundTok.inputSeatKey) or pickupHolderSeatKey(self, seat)
    local holders = self._interactInputHoldersBySeat[pKey]
    if type(holders) == "table" then
      local curRoomInst, curRoom, curMapState = currentRoomContext(self, g)
      pruneOpenerHolderSet(self, holders, curRoomInst, curRoom, curMapState)
      local removedSelf = false
      if isRemover then
        if type(boundTok) == "table" and boundTok.hasInput ~= false and holders[boundTok] == true then
          removedSelf = true
          holders[boundTok] = nil
          boundTok.inputReleased = true
          if boundTok.timerReleased == true and type(self._inFlightInteractAnims) == "table" then
            self._inFlightInteractAnims[boundTok] = nil
            boundTok.done = true
          end
        end
      elseif co ~= nil then
        for tok in pairs(holders) do
          if type(tok) == "table" and tok.ownerCo == co then
            removedSelf = true
            holders[tok] = nil
            tok.inputReleased = true
            if tok.timerReleased == true and type(self._inFlightInteractAnims) == "table" then
              self._inFlightInteractAnims[tok] = nil
              tok.done = true
            end
          end
        end
      end
      if removedSelf then
        removedHookedInteract = true
      end
      -- Never steal another caller's surviving holder.
      if pruneOpenerHolderSet(self, holders, curRoomInst, curRoom, curMapState) then
        if removedSelf then
          self._interactInputDeferredReleaseBySeat = self._interactInputDeferredReleaseBySeat or {}
          self._interactInputDeferredReleaseBySeat[pKey] = true
        elseif not isRemover and type(self._interactInputExternalBySeat) == "table"
          and self._interactInputExternalBySeat[pKey] == true then
          self._interactInputExternalBySeat[pKey] = false
        end
        return
      end
      self._interactInputHoldersBySeat[pKey] = nil
      if type(self._interactInputExternalBySeat) == "table" then
        self._interactInputExternalBySeat[pKey] = nil
      end
      if type(self._interactInputDeferredReleaseBySeat) == "table" then
        self._interactInputDeferredReleaseBySeat[pKey] = nil
      end
    end
  elseif blockName == "PickupWeaponKit" then
    local co = coroutine.running()
    local kKey = pickupWeaponKitCoKey()
    local kitByCo = type(self._inFlightWeaponKitPickupByCo) == "table"
      and self._inFlightWeaponKitPickupByCo[kKey] or nil
    if type(self._pickupWeaponKitHoldersBySeat) == "table" then
      local seat = (type(kitByCo) == "table" and kitByCo.seat) or currentSeatForScreenHook(self, g)
      local pKey = (type(kitByCo) == "table" and kitByCo.inputSeatKey) or pickupHolderSeatKey(self, seat)
      local holders = self._pickupWeaponKitHoldersBySeat[pKey]
      if type(holders) == "table" then
        local removedSelf = false
        if type(kitByCo) == "table" then
          if holders[kitByCo] == true then removedSelf = true end
          holders[kitByCo] = nil
        end
        if co ~= nil then
          for h in pairs(holders) do
            if type(h) == "table" and h.co == co then
              removedSelf = true
              holders[h] = nil
            end
          end
        end
        local isTrackedCaller = removedSelf or (kitByCo ~= nil)
        local curRoomInst, curRoom, curMapState = currentRoomContext(self, g)
        if pruneOpenerHolderSet(self, holders, curRoomInst, curRoom, curMapState) then
          self._pickupWeaponKitDeferredReleaseBySeat = self._pickupWeaponKitDeferredReleaseBySeat or {}
          self._pickupWeaponKitDeferredReleaseBySeat[pKey] = true
          if not isTrackedCaller and type(self._pickupWeaponKitExternalBySeat) == "table"
            and self._pickupWeaponKitExternalBySeat[pKey] == true then
            self._pickupWeaponKitExternalBySeat[pKey] = false
          end
          return
        end
        self._pickupWeaponKitHoldersBySeat[pKey] = nil
        if type(self._pickupWeaponKitExternalBySeat) == "table" then
          self._pickupWeaponKitExternalBySeat[pKey] = nil
        end
        if type(self._pickupWeaponKitDeferredReleaseBySeat) == "table" then
          self._pickupWeaponKitDeferredReleaseBySeat[pKey] = nil
        end
      end
    end
  elseif blockName == "WeaponShopActivate" then
    local co = coroutine.running()
    local shopByCo = co ~= nil and type(self._inFlightWeaponShopByCo) == "table"
      and self._inFlightWeaponShopByCo[co] or nil
    if type(self._weaponShopActivateHoldersBySeat) == "table" then
      local seat = (type(shopByCo) == "table" and shopByCo.seat) or currentSeatForScreenHook(self, g)
      local pKey = (type(shopByCo) == "table" and shopByCo.inputSeatKey) or pickupHolderSeatKey(self, seat)
      local holders = self._weaponShopActivateHoldersBySeat[pKey]
      if type(holders) == "table" then
        local removedSelf = false
        if type(shopByCo) == "table" then
          if holders[shopByCo] == true then removedSelf = true end
          holders[shopByCo] = nil
        end
        if co ~= nil then
          for h in pairs(holders) do
            if type(h) == "table" and h.co == co then
              removedSelf = true
              holders[h] = nil
            end
          end
        end
        local isTrackedCaller = removedSelf or (shopByCo ~= nil)
        local curRoomInst, curRoom, curMapState = currentRoomContext(self, g)
        if pruneOpenerHolderSet(self, holders, curRoomInst, curRoom, curMapState) then
          self._weaponShopActivateDeferredReleaseBySeat = self._weaponShopActivateDeferredReleaseBySeat or {}
          self._weaponShopActivateDeferredReleaseBySeat[pKey] = true
          if not isTrackedCaller and type(self._weaponShopActivateExternalBySeat) == "table"
            and self._weaponShopActivateExternalBySeat[pKey] == true then
            self._weaponShopActivateExternalBySeat[pKey] = false
          end
          return
        end
        self._weaponShopActivateHoldersBySeat[pKey] = nil
        if type(self._weaponShopActivateExternalBySeat) == "table" then
          self._weaponShopActivateExternalBySeat[pKey] = nil
        end
        if type(self._weaponShopActivateExtFreezeBySeat) == "table" then
          self._weaponShopActivateExtFreezeBySeat[pKey] = nil
        end
        if type(self._weaponShopActivateExtUiHideBySeat) == "table" then
          self._weaponShopActivateExtUiHideBySeat[pKey] = nil
        end
        if type(self._weaponShopActivateExtNoEquipInputBySeat) == "table" then
          self._weaponShopActivateExtNoEquipInputBySeat[pKey] = nil
        end
        if type(self._weaponShopActivateExtNoEquipUiHideBySeat) == "table" then
          self._weaponShopActivateExtNoEquipUiHideBySeat[pKey] = nil
        end
        if type(self._weaponShopActivateDeferredReleaseBySeat) == "table" then
          self._weaponShopActivateDeferredReleaseBySeat[pKey] = nil
        end
      end
    end
  end
  if blockName == "PickupWeaponKit" or blockName == "MelinoeInteractEquip" or blockName == "WeaponShopActivate" then
    local seat = (type(removedUnhookedRec) == "table" and removedUnhookedRec.seat)
      or currentSeatForScreenHook(self, g)
    if blockName == "MelinoeInteractEquip" and removedUnhookedRec == nil and not removedHookedInteract then
      local co = coroutine.running()
      local parentCo = co ~= nil and type(self._coParentCo) == "table" and self._coParentCo[co] or nil
      local curRoomInst, curRoom, curMapState = currentRoomContext(self, g)
      local pKey = pickupHolderSeatKey(self, seat)
      removedUnhookedRec = consumeUnhookedBlockClaim(self, pKey, "MelinoeInteractEquip", parentCo, curRoomInst, curRoom, curMapState)
    end
    if seatHasOtherLiveBlockOwner(self, g, seat, blockName, removedUnhookedRec) then
      return
    end
  end
  return nextFn(args, ...)
end

function Game:SeatUseAddTimerBlock(nextFn, run, flag, ...)
  local g = type(rom) == "table" and rom.game or nil
  abortIfStaleRoomCo(self, g)
  if flag == "OpenTalentScreen" then
    local talentByCo = type(self._inFlightTalentByCo) == "table" and self._inFlightTalentByCo[talentCoKey()] or nil
    if type(talentByCo) == "table" and type(self._inFlightOpeners) == "table" and self._inFlightOpeners[talentByCo] == true then
      registerOpenerTimerHolder(self, g, talentByCo)
    end
  elseif flag == "HandleLootPickup" then
    local lootByCo = type(self._inFlightLootPickupByCo) == "table" and self._inFlightLootPickupByCo[lootPickupCoKey()] or nil
    if type(lootByCo) == "table" and type(self._inFlightLootPickups) == "table" and self._inFlightLootPickups[lootByCo] == true then
      registerHandleLootTimerHolder(self, g, lootByCo)
    end
  elseif flag == "MelinoeInteractEquip" then
    local tok = registerInteractAnimHolders(self, g, run, { hasInput = true, hasTimer = true })
    local playFrame = type(self._inFlightPlayInteractByCo) == "table"
      and self._inFlightPlayInteractByCo[playInteractCoKey()] or nil
    if type(playFrame) == "table" then
      playFrame.tokens = playFrame.tokens or {}
      playFrame.tokens[#playFrame.tokens + 1] = tok
    end
  end
  return nextFn(run, flag, ...)
end

function Game:SeatUseRemoveTimerBlock(nextFn, run, flag, ...)
  local g = type(rom) == "table" and rom.game or nil
  abortIfStaleRoomCo(self, g)
  if flag == "OpenTalentScreen" and type(self._openerTimerHolders) == "table" then
    local co = coroutine.running()
    local talentByCo = type(self._inFlightTalentByCo) == "table" and self._inFlightTalentByCo[talentCoKey()] or nil
    local removedSelf = false
    if type(talentByCo) == "table" then
      if self._openerTimerHolders[talentByCo] == true then removedSelf = true end
      self._openerTimerHolders[talentByCo] = nil
      talentByCo.timerWaitDone = true
    end
    if co ~= nil then
      for tr in pairs(self._openerTimerHolders) do
        if type(tr) == "table" and tr.co == co then
          removedSelf = true
          self._openerTimerHolders[tr] = nil
          tr.timerWaitDone = true
        end
      end
    end
    local isTrackedCaller = removedSelf or (talentByCo ~= nil)
    local curRoomInst, curRoom, curMapState = currentRoomContext(self, g)
    if pruneOpenerHolderSet(self, self._openerTimerHolders, curRoomInst, curRoom, curMapState) then
      self._openerTimerDeferredRelease = true
      if not isTrackedCaller and self._openerTimerExternal == true then
        self._openerTimerExternal = false
      end
      return
    end
    self._openerTimerExternal = nil
    self._openerTimerDeferredRelease = nil
  elseif flag == "HandleLootPickup" and type(self._handleLootTimerHolders) == "table" then
    local co = coroutine.running()
    local lootByCo = type(self._inFlightLootPickupByCo) == "table" and self._inFlightLootPickupByCo[lootPickupCoKey()] or nil
    local removedSelf = false
    if type(lootByCo) == "table" then
      if self._handleLootTimerHolders[lootByCo] == true then removedSelf = true end
      self._handleLootTimerHolders[lootByCo] = nil
      lootByCo.timerWaitDone = true
    end
    if co ~= nil then
      for h in pairs(self._handleLootTimerHolders) do
        if type(h) == "table" and h.co == co then
          removedSelf = true
          self._handleLootTimerHolders[h] = nil
          h.timerWaitDone = true
        end
      end
    end
    local isTrackedCaller = removedSelf or (lootByCo ~= nil)
    local curRoomInst, curRoom, curMapState = currentRoomContext(self, g)
    if pruneOpenerHolderSet(self, self._handleLootTimerHolders, curRoomInst, curRoom, curMapState) then
      self._handleLootTimerDeferredRelease = true
      if not isTrackedCaller and self._handleLootTimerExternal == true then
        self._handleLootTimerExternal = false
      end
      return
    end
    self._handleLootTimerExternal = nil
    self._handleLootTimerDeferredRelease = nil
  elseif flag == "MelinoeInteractEquip" and type(self._interactTimerHolders) == "table" then
    local co = coroutine.running()
    local rKey = interactRemoverCoKey()
    local isRemover = type(self._inFlightInteractRemoversByCo) == "table"
      and self._inFlightInteractRemoversByCo[rKey] == true
    local boundTok = type(self._interactRemoverTokenByCo) == "table"
      and self._interactRemoverTokenByCo[rKey] or nil
    local curRoomInst, curRoom, curMapState = currentRoomContext(self, g)
    pruneOpenerHolderSet(self, self._interactTimerHolders, curRoomInst, curRoom, curMapState)
    local removedSelf = false
    if isRemover then
      if type(boundTok) == "table" and boundTok.hasTimer == true and self._interactTimerHolders[boundTok] == true then
        removedSelf = true
        self._interactTimerHolders[boundTok] = nil
        boundTok.timerReleased = true
        if boundTok.inputReleased == true and type(self._inFlightInteractAnims) == "table" then
          self._inFlightInteractAnims[boundTok] = nil
          boundTok.done = true
        end
      end
    elseif co ~= nil then
      for tok in pairs(self._interactTimerHolders) do
        if type(tok) == "table" and tok.ownerCo == co then
          removedSelf = true
          self._interactTimerHolders[tok] = nil
          tok.timerReleased = true
          if tok.inputReleased == true and type(self._inFlightInteractAnims) == "table" then
            self._inFlightInteractAnims[tok] = nil
            tok.done = true
          end
        end
      end
    end
    -- Never steal another caller's surviving timer holder.
    if pruneOpenerHolderSet(self, self._interactTimerHolders, curRoomInst, curRoom, curMapState) then
      if removedSelf then
        self._interactTimerDeferredRelease = true
      elseif not isRemover and self._interactTimerExternal == true then
        self._interactTimerExternal = false
      end
      return
    end
    self._interactTimerExternal = nil
    self._interactTimerDeferredRelease = nil
  end
  return nextFn(run, flag, ...)
end

function Game:SeatUseOpenTalentScreen(nextFn, args, spellItem, ...)
  local g = type(rom) == "table" and rom.game or nil
  abortIfStaleRoomCo(self, g)
  pruneStaleRoomProgressionState(self, g)
  local seat = currentSeatForScreenHook(self, g)
  local isReadOnly = type(args) == "table" and args.ReadOnly == true
  local startRoomInst, startRoom, startMapState = currentRoomContext(self, g)
  local co = coroutine.running()
  local coKey = talentCoKey()
  local tracker = snapshotOpenerPreState(self, g, "talent", seat, isReadOnly, spellItem)
  if not isReadOnly and type(self._coRecordedConsumable) == "table" then
    local rec = self._coRecordedConsumable[coKey]
    if type(rec) == "table" then
      local recStale = isRoomTagStale(rec.roomInst, rec.room, rec.mapState, startRoomInst, startRoom, startMapState)
      if recStale then
        self._coRecordedConsumable[coKey] = nil
      elseif type(spellItem) == "table"
        and (rec.item == spellItem or (rec.objectId ~= nil and rec.objectId == spellItem.ObjectId)) then
        tracker.consumableRecorded = true
        self._coRecordedConsumable[coKey] = nil
      end
    end
  end
  local openedSession = nil
  local prevSeatSession = (seat and not isReadOnly and type(self.seatTalentSessions) == "table")
    and self.seatTalentSessions[seat] or nil
  if seat and not isReadOnly then
    local addPts = (type(spellItem) == "table" and tonumber(spellItem.AddTalentPoints)) or 1
    local load = g and currentLoad(self, g) or nil
    openedSession = self:OpenTalentOffer(seat, addPts, {
      alreadyAddedExtra = true,
      roomInst = load and load.id or nil,
      room = (load and load.room) or (g and type(g.CurrentRun) == "table" and g.CurrentRun.CurrentRoom) or nil,
      source = spellItem,
      spellItem = spellItem,
      coroutine = co,
      openedInCall = true,
      awaitingScreen = true,
    })
    tracker.session = openedSession
  end
  self._inFlightTalentByCo = self._inFlightTalentByCo or setmetatable({}, { __mode = "k" })
  self._inFlightOpeners = self._inFlightOpeners or {}
  local prevCoTracker = self._inFlightTalentByCo[coKey]
  self._inFlightTalentByCo[coKey] = tracker
  self._inFlightOpeners[tracker] = true
  registerOpenerHolders(self, g, tracker)
  local prevCoRoom = nil
  local prevCoAbortable = nil
  if co ~= nil then
    self._coStartRoom = self._coStartRoom or setmetatable({}, { __mode = "k" })
    self._coAbortable = self._coAbortable or setmetatable({}, { __mode = "k" })
    prevCoRoom = self._coStartRoom[co]
    prevCoAbortable = self._coAbortable[co]
    if prevCoAbortable == true and type(prevCoRoom) == "table" then
      startRoomInst, startRoom, startMapState = prevCoRoom.roomInst, prevCoRoom.room, prevCoRoom.mapState
      tracker.roomInst, tracker.room, tracker.mapState = startRoomInst, startRoom, startMapState
    else
      self._coStartRoom[co] = { roomInst = startRoomInst, room = startRoom, mapState = startMapState }
    end
    self._coAbortable[co] = true
  end
  -- Cleanup + rethrow: clear per-coroutine tracker, openedInCall/awaitingScreen and unwind on error.
  local okCall, r1, r2, r3 = pcall(nextFn, args, spellItem, ...)
  if co ~= nil and type(self._coAbortable) == "table" then
    self._coAbortable[co] = false
  end
  local function restoreCoAbort()
    if co ~= nil then
      if type(self._coStartRoom) == "table" then
        self._coStartRoom[co] = prevCoRoom
      end
      if type(self._coAbortable) == "table" then
        self._coAbortable[co] = prevCoAbortable
      end
    end
  end
  if type(self._inFlightTalentByCo) == "table" then
    self._inFlightTalentByCo[coKey] = prevCoTracker
  end
  self._inFlightOpeners[tracker] = nil
  local endRoomInst, endRoom, endMapState = currentRoomContext(self, g)
  local isStaleRoom = isRoomTagStale(startRoomInst, startRoom, startMapState, endRoomInst, endRoom, endMapState)
  if type(openedSession) == "table" then
    openedSession.openedInCall = false
    openedSession.awaitingScreen = false
  end
  if not okCall and r1 == STALE_ROOM_ABORT then
    local staleScreen = (type(tracker.screen) == "table" and tracker.screen)
      or (type(openedSession) == "table" and openedSession.sourceIsScreen == true
        and type(openedSession.source) == "table" and openedSession.source)
      or nil
    if not isReadOnly and tracker.screen == nil and tracker.consumableRecorded ~= true then
      rollbackOpenerTalentPoints(self, g, tracker, staleScreen, openedSession)
    end
    if type(staleScreen) == "table" then
      staleScreen._h2tTalentScreenClosed = true
      staleScreen._h2tTalentScreenReleased = true
      staleScreen.Closing = true
      staleScreen.KeepOpen = false
      unregisterOpenTalentScreen(self, staleScreen, seat)
    end
    if type(openedSession) == "table" then
      openedSession.baseAvailable = false
      openedSession.consumed = true
      openedSession.closed = true
      if seat and type(self.seatTalentSessions) == "table" and self.seatTalentSessions[seat] == openedSession then
        self.seatTalentSessions[seat] = nil
      end
    end
    releaseOpenerPickupAndTimerBlocks(self, g, tracker, true)
    releaseOpenerProtAndHudHolders(self, g, tracker, false)
    if type(staleScreen) == "table" then
      restoreHeroTalentProtectionsIfLive(self, g, staleScreen)
      restoreSameSeatTalentFreezeIfLive(self, g, staleScreen)
    end
    restoreCoAbort()
    if prevCoAbortable == true then
      error(STALE_ROOM_ABORT, 0)
    end
    return nil
  end
  if isStaleRoom then
    local staleScreen = (type(tracker.screen) == "table" and tracker.screen)
      or (type(openedSession) == "table" and openedSession.sourceIsScreen == true
        and type(openedSession.source) == "table" and openedSession.source)
      or nil
    if not isReadOnly and tracker.screen == nil and tracker.consumableRecorded ~= true then
      rollbackOpenerTalentPoints(self, g, tracker, staleScreen, openedSession)
    end
    if type(staleScreen) == "table" then
      staleScreen._h2tTalentScreenClosed = true
      staleScreen._h2tTalentScreenReleased = true
      staleScreen.Closing = true
      staleScreen.KeepOpen = false
      unregisterOpenTalentScreen(self, staleScreen, seat)
    end
    if type(openedSession) == "table" then
      openedSession.baseAvailable = false
      openedSession.consumed = true
      openedSession.closed = true
      if seat and type(self.seatTalentSessions) == "table" and self.seatTalentSessions[seat] == openedSession then
        self.seatTalentSessions[seat] = nil
      end
    end
    releaseOpenerPickupAndTimerBlocks(self, g, tracker, true)
    releaseOpenerProtAndHudHolders(self, g, tracker, false)
    if type(staleScreen) == "table" then
      restoreHeroTalentProtectionsIfLive(self, g, staleScreen)
      restoreSameSeatTalentFreezeIfLive(self, g, staleScreen)
    end
    restoreCoAbort()
    if not okCall then
      error(r1, 0)
    end
    if prevCoAbortable == true then
      error(STALE_ROOM_ABORT, 0)
    end
    return r1, r2, r3
  end
  if not okCall then
    local liveScreen = (type(tracker.screen) == "table" and tracker.screen)
      or (type(openedSession) == "table" and openedSession.sourceIsScreen == true
        and type(openedSession.source) == "table" and openedSession.source)
      or nil
    rollbackOpenerTalentPoints(self, g, tracker, liveScreen, openedSession)
    releaseOpenerPickupAndTimerBlocks(self, g, tracker, true)
    if type(liveScreen) == "table" then
      releaseOpenerProtAndHudHolders(self, g, tracker, false)
      syncScreenOrderFromGame(self, g)
      local wasTopScreen = isScreenTopOfOrder(self, g, liveScreen)
      liveScreen._h2tTalentScreenClosed = true
      liveScreen._h2tTalentSessionConsumed = true
      liveScreen.Closing = true
      liveScreen.KeepOpen = false
      unregisterOpenTalentScreen(self, liveScreen, seat)
      recordScreenClosed(self, g, liveScreen)
      detachTalentScreen(g, liveScreen)
      releaseTalentScreenState(self, g, liveScreen)
      restoreForegroundTalentScreen(self, g, liveScreen, nil, wasTopScreen)
      restoreHeroTalentProtectionsIfLive(self, g, liveScreen)
      restoreSameSeatTalentFreezeIfLive(self, g, liveScreen)
      retryPendingExitUnlock(self, g)
      pcall(destroyScreenUiComponents, g, liveScreen)
    else
      releaseOpenerProtAndHudHolders(self, g, tracker, true)
    end
    if seat and type(openedSession) == "table" then
      openedSession.baseAvailable = false
      openedSession.consumed = true
      openedSession.closed = true
      openedSession.openedInCall = false
      if type(self.seatTalentSessions) == "table" and self.seatTalentSessions[seat] == openedSession then
        if type(prevSeatSession) == "table" and prevSeatSession.closed ~= true
          and prevSeatSession.sourceIsScreen == true and isTalentScreenLive(prevSeatSession.source) then
          self.seatTalentSessions[seat] = prevSeatSession
        else
          self.seatTalentSessions[seat] = nil
        end
      end
    end
    restoreCoAbort()
    error(r1, 0)
  end
  releaseOpenerPickupAndTimerBlocks(self, g, tracker, false)
  releaseOpenerProtAndHudHolders(self, g, tracker, false)
  if seat and not isReadOnly and type(openedSession) == "table" then
    local trackedScreen = (tracker and type(tracker.screen) == "table" and tracker.screen)
      or ((openedSession.sourceIsScreen == true and type(openedSession.source) == "table") and openedSession.source)
      or nil
    if trackedScreen and trackedScreen._h2tTalentSessionConsumed == true then
      trackedScreen.KeepOpen = false
      unregisterOpenTalentScreen(self, trackedScreen, seat)
      recordScreenClosed(self, g, trackedScreen)
      releaseTalentScreenState(self, g, trackedScreen)
      detachTalentScreen(g, trackedScreen)
      restoreForegroundTalentScreen(self, g, trackedScreen, nil, false)
      restoreHeroTalentProtectionsIfLive(self, g, trackedScreen)
      restoreSameSeatTalentFreezeIfLive(self, g, trackedScreen)
    end
    local seatOpen = type(self.openTalentScreens) == "table" and self.openTalentScreens[seat] or nil
    if seatOpen ~= nil and not isTalentScreenLive(seatOpen) then
      self.openTalentScreens[seat] = nil
      seatOpen = nil
    end
    local activeLive = (type(g) == "table" and type(g.ActiveScreens) == "table"
      and type(g.ActiveScreens.TalentScreen) == "table") and g.ActiveScreens.TalentScreen or nil
    local activeOwner = activeLive and (activeLive._h2tTalentSessionSeat or activeLive.seat or activeLive.Seat) or nil
    local liveScreen = seatOpen
      or ((activeLive ~= nil and (activeOwner == nil or activeOwner == seat)) and activeLive)
      or nil
    local stillCurrent = self.seatTalentSessions and self.seatTalentSessions[seat] == openedSession
    if stillCurrent and not openedSession.closed and liveScreen ~= nil and isTalentScreenLive(liveScreen) then
      openedSession.source = liveScreen
      openedSession.sourceIsScreen = true
      openedSession.awaitingScreen = false
      registerOpenTalentScreen(self, g, seat, liveScreen)
    elseif stillCurrent then
      if trackedScreen ~= nil then
        unregisterOpenTalentScreen(self, trackedScreen, seat)
      end
      self:CloseTalentOffer(seat)
    else
      if trackedScreen ~= nil then
        unregisterOpenTalentScreen(self, trackedScreen, seat)
      end
      openedSession.baseAvailable = false
      openedSession.consumed = true
      openedSession.closed = true
    end
  end
  restoreCoAbort()
  return r1, r2, r3
end

local function markLocalTalentBaseSpent(self, g, screen)
  if type(screen) ~= "table" or screen.ReadOnly == true or screen.AllInvested == true then return end
  local run = type(g) == "table" and type(g.CurrentRun) == "table" and g.CurrentRun or nil
  local pts = run and tonumber(run.NumTalentPoints) or 0
  if pts > 0 then return end
  local seat = screen._h2tTalentSessionSeat or screen.seat or screen.Seat or currentSeatForScreenHook(self, g)
  if screen.perSeat == true then
    if type(seat) == "number" then
      screen._h2tBaseConsumedBy = screen._h2tBaseConsumedBy or {}
      screen._h2tBaseConsumedBy[seat] = true
    end
  else
    screen._h2tBaseConsumed = true
  end
  if type(seat) == "number" and type(self.seatTalentSessions) == "table" then
    local sess = self.seatTalentSessions[seat]
    if type(sess) == "table" and (sess.source == nil or sess.source == screen or sess.openedInCall == true) then
      sess.baseAvailable = false
      sess.consumed = true
    end
  end
end

function Game:SeatUseOnTalentPressed(nextFn, screen, button, ...)
  local g = type(rom) == "table" and rom.game or nil
  abortIfStaleRoomCo(self, g)
  if type(screen) == "table" and (screen._h2tTalentSessionConsumed == true or screen.Closing == true) then
    closeConsumedTalentScreen(self, g, screen, true)
    if screen.ReadOnly ~= true then
      self:CloseTalentOffer(nil, screen)
    end
    return
  end
  if type(screen) == "table" and screen.ReadOnly ~= true and screen.AllInvested ~= true
    and type(button) == "table" and button.Valid == true then
    local run = type(g) == "table" and type(g.CurrentRun) == "table" and g.CurrentRun or nil
    local talents = run and type(run.Hero) == "table" and type(run.Hero.SlottedSpell) == "table"
      and type(run.Hero.SlottedSpell.Talents) == "table" and run.Hero.SlottedSpell.Talents or nil
    local col = type(talents) == "table" and talents[button.TalentColumn] or nil
    local selected = type(col) == "table" and col[button.TalentRow] or nil
    if type(selected) == "table" and not selected.Invested and not selected.QueuedInvested then
      markLocalTalentBaseSpent(self, g, screen)
    end
  end
  return nextFn(screen, button, ...)
end

function Game:SeatUseTryCloseTalentTree(nextFn, screen, button, ...)
  local g = type(rom) == "table" and rom.game or nil
  abortIfStaleRoomCo(self, g)
  pruneStaleRoomProgressionState(self, g)
  local startRoomInst, startRoom, startMapState = currentRoomContext(self, g)
  local _, isMain = coroutine.running()
  if type(screen) == "table" and (screen._h2tTalentSessionConsumed == true or screen.Closing == true
    or (screen._h2tTryCloseActive == true and (isMain == true or screen.AllInvested == true))) then
    local screenStale = isRoomTagStale(
      screen._h2tTalentRoomInst or screen._h2tScreenRoomInst,
      screen._h2tTalentRoom or screen._h2tScreenRoom,
      screen._h2tTalentMapState or screen._h2tScreenMapState,
      startRoomInst, startRoom, startMapState
    )
    if not screenStale then
      closeConsumedTalentScreen(self, g, screen, true)
      if screen.ReadOnly ~= true then
        self:CloseTalentOffer(nil, screen)
        if type(g) == "table" and type(g.CurrentRun) == "table" then
          unlockRoomExitsIfReady(self, g, g.CurrentRun, g.CurrentRun.CurrentRoom)
        end
      end
    end
    return
  end
  if type(screen) == "table" and screen.ReadOnly ~= true and screen.AllInvested ~= true
    and screen.SelectedTalent ~= nil then
    markLocalTalentBaseSpent(self, g, screen)
  end
  if type(screen) == "table" then
    local ownerSeat = resolveTalentScreenOwnerSeatAndHero(self, g, screen)
    screen._h2tTryCloseActive = true
    self._inFlightLocalTalentCloses = self._inFlightLocalTalentCloses or {}
    self._inFlightLocalTalentCloses[screen] = {
      roomInst = startRoomInst,
      room = startRoom,
      mapState = startMapState,
      co = coroutine.running(),
      seat = ownerSeat,
    }
  end
  local co = coroutine.running()
  local prevCoRoom = nil
  local prevCoAbortable = nil
  if co ~= nil then
    self._coStartRoom = self._coStartRoom or setmetatable({}, { __mode = "k" })
    self._coAbortable = self._coAbortable or setmetatable({}, { __mode = "k" })
    prevCoRoom = self._coStartRoom[co]
    prevCoAbortable = self._coAbortable[co]
    if prevCoAbortable == true and type(prevCoRoom) == "table" then
      startRoomInst, startRoom, startMapState = prevCoRoom.roomInst, prevCoRoom.room, prevCoRoom.mapState
      if type(screen) == "table" and type(self._inFlightLocalTalentCloses) == "table"
        and type(self._inFlightLocalTalentCloses[screen]) == "table" then
        self._inFlightLocalTalentCloses[screen].roomInst = startRoomInst
        self._inFlightLocalTalentCloses[screen].room = startRoom
        self._inFlightLocalTalentCloses[screen].mapState = startMapState
      end
    else
      self._coStartRoom[co] = { roomInst = startRoomInst, room = startRoom, mapState = startMapState }
    end
    self._coAbortable[co] = true
  end
  local okCall, r1, r2, r3 = pcall(nextFn, screen, button, ...)
  if co ~= nil and type(self._coAbortable) == "table" then
    self._coAbortable[co] = false
  end
  local function restoreCoAbort()
    if co ~= nil then
      if type(self._coStartRoom) == "table" then
        self._coStartRoom[co] = prevCoRoom
      end
      if type(self._coAbortable) == "table" then
        self._coAbortable[co] = prevCoAbortable
      end
    end
  end
  local endRoomInst, endRoom, endMapState = currentRoomContext(self, g)
  local isStaleRoom = isRoomTagStale(startRoomInst, startRoom, startMapState, endRoomInst, endRoom, endMapState)
  if type(screen) == "table" then
    screen._h2tTryCloseActive = nil
    if type(self._inFlightLocalTalentCloses) == "table" then
      self._inFlightLocalTalentCloses[screen] = nil
    end
  end
  if not okCall and r1 == STALE_ROOM_ABORT then
    if type(screen) == "table" then
      screen._h2tTalentScreenClosed = true
      screen._h2tTalentSessionConsumed = true
      screen._h2tTalentScreenReleased = true
      screen.Closing = true
      screen.KeepOpen = false
      unregisterOpenTalentScreen(self, screen)
      restoreHeroTalentProtectionsIfLive(self, g, screen)
      restoreSameSeatTalentFreezeIfLive(self, g, screen)
    end
    restoreCoAbort()
    if prevCoAbortable == true then
      error(STALE_ROOM_ABORT, 0)
    end
    return nil
  end
  if not okCall then
    if type(screen) == "table" then
      local wasTopScreen = not isStaleRoom and isScreenTopOfOrder(self, g, screen) or false
      screen._h2tTalentScreenClosed = true
      screen._h2tTalentSessionConsumed = true
      screen.Closing = true
      screen.KeepOpen = false
      unregisterOpenTalentScreen(self, screen)
      if not isStaleRoom then
        recordScreenClosed(self, g, screen)
        detachTalentScreen(g, screen)
        if screen.ReadOnly ~= true then
          self:CloseTalentOffer(nil, screen)
        end
        releaseTalentScreenState(self, g, screen)
        restoreForegroundTalentScreen(self, g, screen, nil, wasTopScreen)
        restoreHeroTalentProtectionsIfLive(self, g, screen)
        restoreSameSeatTalentFreezeIfLive(self, g, screen)
        pcall(destroyScreenUiComponents, g, screen)
      else
        restoreHeroTalentProtectionsIfLive(self, g, screen)
        restoreSameSeatTalentFreezeIfLive(self, g, screen)
      end
    end
    if not isStaleRoom then
      retryPendingExitUnlock(self, g)
    end
    restoreCoAbort()
    error(r1, 0)
  end
  if isStaleRoom then
    if type(screen) == "table" then
      screen._h2tTalentSessionConsumed = true
      screen._h2tTalentScreenReleased = true
      screen.Closing = true
      screen.KeepOpen = false
      unregisterOpenTalentScreen(self, screen)
      restoreHeroTalentProtectionsIfLive(self, g, screen)
      restoreSameSeatTalentFreezeIfLive(self, g, screen)
    end
    restoreCoAbort()
    if prevCoAbortable == true then
      error(STALE_ROOM_ABORT, 0)
    end
    return r1, r2, r3
  end
  if type(screen) == "table" then
    local stampedSeat = screen._h2tTalentSessionSeat or screen.seat or screen.Seat
    local stillOpen = (type(g) == "table" and type(g.ActiveScreens) == "table" and g.ActiveScreens.TalentScreen == screen)
      or (type(stampedSeat) == "number" and type(self.openTalentScreens) == "table"
        and self.openTalentScreens[stampedSeat] == screen)
      or isTalentScreenInStack(self, screen)
    if screen.Closing == true or screen.KeepOpen == false or screen._h2tScreenClosedOnce == true or not stillOpen then
      local alreadySyncClosed = screen._h2tTalentScreenClosed == true
      screen._h2tTalentSessionConsumed = true
      screen._h2tTalentScreenReleased = true
      screen.Closing = true
      screen.KeepOpen = false
      unregisterOpenTalentScreen(self, screen)
      if screen.ReadOnly ~= true then
        self:CloseTalentOffer(nil, screen)
        if not alreadySyncClosed and type(g) == "table" and type(g.CurrentRun) == "table" then
          unlockRoomExitsIfReady(self, g, g.CurrentRun, g.CurrentRun.CurrentRoom)
        end
      end
      restoreHeroTalentProtectionsIfLive(self, g, screen)
    end
  end
  retryPendingExitUnlock(self, g)
  restoreCoAbort()
  return r1, r2, r3
end

function Game:SeatUseCloseScreen(nextFn, componentIds, delay, screen, args, ...)
  local g = type(rom) == "table" and rom.game or nil
  abortIfStaleRoomCo(self, g)
  local isManaged = type(screen) == "table" and (screen.Name == "TalentScreen" or screen.Name == "SpellScreen")
  if isManaged then
    if screen._h2tScreenClosedOnce == true or screen._h2tTalentScreenClosed == true or screen._h2tSpellScreenClosed == true then
      return
    end
  end
  local r1, r2, r3 = nextFn(componentIds, delay, screen, args, ...)
  if isManaged then
    screen._h2tComponentsDestroyed = true
  end
  return r1, r2, r3
end

function Game:SeatUseOnScreenCloseStarted(nextFn, screen, ...)
  local g = type(rom) == "table" and rom.game or nil
  abortIfStaleRoomCo(self, g)
  local isTalent = type(screen) == "table" and screen.Name == "TalentScreen"
  local isSpell = type(screen) == "table" and screen.Name == "SpellScreen"
  if isTalent or isSpell then
    if screen._h2tCloseStartedOnce == true then
      return
    end
    screen._h2tCloseStartedOnce = true
  end
  local r1, r2, r3 = nextFn(screen, ...)
  if isSpell then
    self:CloseSpellOffer(nil, screen)
  elseif isTalent then
    if screen.ReadOnly ~= true then
      self:CloseTalentOffer(nil, screen)
    end
  end
  if type(screen) == "table" and type(g) == "table" and type(g.EnableGamepadCursor) == "function" then
    local scName = type(screen.Name) == "string" and screen.Name ~= "" and screen.Name or nil
    if scName ~= nil then
      local surviving = isTalent and pickRemainingOpenTalentScreen(self, g, screen)
        or findSurvivingScreenByName(self, g, scName, screen)
      if surviving ~= nil then
        local keepName = (type(surviving.Name) == "string" and surviving.Name ~= "" and surviving.Name) or scName
        g.EnableGamepadCursor(keepName)
      end
    end
  end
  return r1, r2, r3
end

function Game:SeatUseOnScreenCloseFinished(nextFn, screen, ...)
  local g = type(rom) == "table" and rom.game or nil
  abortIfStaleRoomCo(self, g)
  local isTalent = type(screen) == "table" and screen.Name == "TalentScreen"
  local isSpell = type(screen) == "table" and screen.Name == "SpellScreen"
  if isTalent or isSpell then
    if screen._h2tScreenClosedOnce == true then
      if isTalent then
        restoreHeroTalentProtectionsIfLive(self, g, screen)
        restoreSameSeatTalentFreezeIfLive(self, g, screen)
      elseif isSpell then
        restoreSameSeatSpellProtectionsIfLive(self, g, screen)
        restoreSameSeatSpellFreezeIfLive(self, g, screen)
      end
      return
    end
    screen._h2tScreenClosedOnce = true
  end
  syncScreenOrderFromGame(self, g)
  local wasTopScreen = isScreenTopOfOrder(self, g, screen)
  local prevActive = (isTalent and type(g) == "table" and type(g.ActiveScreens) == "table")
    and g.ActiveScreens.TalentScreen or nil
  local r1, r2, r3 = nextFn(screen, ...)
  if type(screen) == "table" then
    screen._h2tScreenClosedOnce = true
    recordScreenClosed(self, g, screen)
  end
  if isSpell then
    self:CloseSpellOffer(nil, screen)
  end
  if isTalent then
    unregisterOpenTalentScreen(self, screen)
    if screen.ReadOnly ~= true then
      self:CloseTalentOffer(nil, screen)
    end
    restoreForegroundTalentScreen(self, g, screen, prevActive, wasTopScreen)
    restoreHeroTalentProtectionsIfLive(self, g, screen)
    restoreSameSeatTalentFreezeIfLive(self, g, screen)
  elseif type(g) == "table" then
    local scName = type(screen) == "table" and type(screen.Name) == "string" and screen.Name ~= "" and screen.Name or nil
    local survivingSameName = scName ~= nil and findSurvivingScreenByName(self, g, scName, screen) or nil
    local actualTop = getActualTopScreen(self, g)
    if survivingSameName ~= nil and type(g.ActiveScreens) == "table" then
      g.ActiveScreens[scName] = survivingSameName
      if scName == "UpgradeChoice" and type(g.ScreenAnchors) == "table" then
        g.ScreenAnchors.ChoiceScreen = survivingSameName
      end
      if not isScreenInOrderList(self, survivingSameName) then
        ensureScreenOrderContains(g.ActiveScreenOrder, scName)
        ensureScreenOrderContains(g.ScreenOrder, scName)
      end
      restoreScreenKeyedState(g, survivingSameName, scName)
      local retailTop = type(g.GetTopScreen) == "function" and g.GetTopScreen() or nil
      local isSurvivingTop = (actualTop == nil or actualTop == survivingSameName)
        and (retailTop == nil or retailTop == survivingSameName)
      if isSurvivingTop then
        restoreSurvivingTopScreenUiState(g, survivingSameName, scName)
      end
      if isSpell then
        restoreSameSeatSpellProtectionsIfLive(self, g, screen)
        restoreSameSeatSpellFreezeIfLive(self, g, screen)
      elseif type(g.FreezePlayerUnit) == "function" and type(screen) == "table" then
        local closingSeat = screen._h2tScreenOwnerSeat or screen._h2tSpellOfferSeat or screen.seat or screen.Seat
        local sameSeatSurviving = findSurvivingScreenByNameForSeat(self, scName, closingSeat, screen)
        if sameSeatSurviving ~= nil and type(closingSeat) == "number" then
          runInSeat(self, closingSeat, function()
            g.FreezePlayerUnit(scName, sameSeatSurviving.FreezePlayerArgs)
          end)
        end
      end
    elseif isSpell then
      restoreSameSeatSpellProtectionsIfLive(self, g, screen)
      restoreSameSeatSpellFreezeIfLive(self, g, screen)
    end
    local load = currentLoad(self, g)
    local curRoomInst = load and load.id or nil
    local curRoom = (load and load.room)
      or (type(g.CurrentRun) == "table" and g.CurrentRun.CurrentRoom)
      or nil
    if type(actualTop) == "table" and actualTop.Name == "TalentScreen"
      and isAnyTalentScreenLive(actualTop, curRoomInst, curRoom) then
      restoreTalentScreenKeyedState(g, actualTop)
      restoreForegroundTalentScreenUiState(g, actualTop)
    elseif wasTopScreen and type(actualTop) == "table" and actualTop ~= survivingSameName
      and type(g.SetGamepadNavigation) == "function" then
      g.SetGamepadNavigation(actualTop)
    end
  end
  if not isCurrentCoRoomStale(self, g) then
    retryPendingExitUnlock(self, g)
  end
  return r1, r2, r3
end

function Game:SeatUseKillNonPersistentThreads(nextFn, ...)
  local g = type(rom) == "table" and rom.game or nil
  local r1, r2, r3 = nextFn(...)
  if type(self._inFlightLocalSpellAccepts) == "table" then
    local cancelled = {}
    for sc, entry in pairs(self._inFlightLocalSpellAccepts) do
      if type(sc) == "table" then
        sc._h2tSpellLocalAcceptInFlight = nil
      end
      self._inFlightLocalSpellAccepts[sc] = nil
      cancelled[#cancelled + 1] = { sc = sc, entry = entry }
    end
    for i = 1, #cancelled do
      cleanupCancelledInFlightSpellAccept(self, g, cancelled[i].sc, cancelled[i].entry)
    end
  end
  if type(self._inFlightLocalTalentCloses) == "table" then
    for sc in pairs(self._inFlightLocalTalentCloses) do
      if type(sc) == "table" then
        sc._h2tTryCloseActive = nil
      end
      self._inFlightLocalTalentCloses[sc] = nil
    end
  end
  if type(self._inFlightSpellByCo) == "table" then
    for k in pairs(self._inFlightSpellByCo) do
      self._inFlightSpellByCo[k] = nil
    end
  end
  if type(self._inFlightTalentByCo) == "table" then
    for k in pairs(self._inFlightTalentByCo) do
      self._inFlightTalentByCo[k] = nil
    end
  end
  if type(self._inFlightPickupByCo) == "table" then
    for k in pairs(self._inFlightPickupByCo) do
      self._inFlightPickupByCo[k] = nil
    end
  end
  if type(self._inFlightLootPickupByCo) == "table" then
    for k in pairs(self._inFlightLootPickupByCo) do
      self._inFlightLootPickupByCo[k] = nil
    end
  end
  if type(self._inFlightUseLootByCo) == "table" then
    for k in pairs(self._inFlightUseLootByCo) do
      self._inFlightUseLootByCo[k] = nil
    end
  end
  if type(self._inFlightBoonByCo) == "table" then
    for k in pairs(self._inFlightBoonByCo) do
      self._inFlightBoonByCo[k] = nil
    end
  end
  if type(self._inFlightPlayInteractByCo) == "table" then
    for k in pairs(self._inFlightPlayInteractByCo) do
      self._inFlightPlayInteractByCo[k] = nil
    end
  end
  if type(self._inFlightPlayInteractFrames) == "table" then
    for k in pairs(self._inFlightPlayInteractFrames) do
      self._inFlightPlayInteractFrames[k] = nil
    end
  end
  if type(self._inFlightWeaponKitByCo) == "table" then
    for k in pairs(self._inFlightWeaponKitByCo) do
      self._inFlightWeaponKitByCo[k] = nil
    end
  end
  if type(self._inFlightWeaponKitFrames) == "table" then
    for k in pairs(self._inFlightWeaponKitFrames) do
      self._inFlightWeaponKitFrames[k] = nil
    end
  end
  if type(self._inFlightWeaponKitPickupByCo) == "table" then
    for k in pairs(self._inFlightWeaponKitPickupByCo) do
      self._inFlightWeaponKitPickupByCo[k] = nil
    end
  end
  if type(self._inFlightWeaponShopByCo) == "table" then
    for k in pairs(self._inFlightWeaponShopByCo) do
      self._inFlightWeaponShopByCo[k] = nil
    end
  end
  if type(self._inFlightShopPresByCo) == "table" then
    for k in pairs(self._inFlightShopPresByCo) do
      self._inFlightShopPresByCo[k] = nil
    end
  end
  if type(self._inFlightInteractRemoversByCo) == "table" then
    for k in pairs(self._inFlightInteractRemoversByCo) do
      self._inFlightInteractRemoversByCo[k] = nil
    end
  end
  if type(self._interactRemoverTokenByCo) == "table" then
    for k in pairs(self._interactRemoverTokenByCo) do
      self._interactRemoverTokenByCo[k] = nil
    end
  end
  if type(self._coRecordedConsumable) == "table" then
    for k in pairs(self._coRecordedConsumable) do
      self._coRecordedConsumable[k] = nil
    end
  end
  local cancelledOpeners = nil
  if type(self._inFlightOpeners) == "table" then
    for tr in pairs(self._inFlightOpeners) do
      self._inFlightOpeners[tr] = nil
      cancelledOpeners = cancelledOpeners or {}
      cancelledOpeners[#cancelledOpeners + 1] = tr
    end
  end
  local cancelledPickups = nil
  if type(self._inFlightPickupPresentations) == "table" then
    for tok in pairs(self._inFlightPickupPresentations) do
      self._inFlightPickupPresentations[tok] = nil
      cancelledPickups = cancelledPickups or {}
      cancelledPickups[#cancelledPickups + 1] = tok
    end
  end
  local cancelledLootPickups = nil
  if type(self._inFlightLootPickups) == "table" then
    for h in pairs(self._inFlightLootPickups) do
      self._inFlightLootPickups[h] = nil
      cancelledLootPickups = cancelledLootPickups or {}
      cancelledLootPickups[#cancelledLootPickups + 1] = h
    end
  end
  local cancelledUseLoots = nil
  if type(self._inFlightUseLoots) == "table" then
    for h in pairs(self._inFlightUseLoots) do
      self._inFlightUseLoots[h] = nil
      cancelledUseLoots = cancelledUseLoots or {}
      cancelledUseLoots[#cancelledUseLoots + 1] = h
    end
  end
  local cancelledInteractAnims = nil
  if type(self._inFlightInteractAnims) == "table" then
    for tok in pairs(self._inFlightInteractAnims) do
      self._inFlightInteractAnims[tok] = nil
      cancelledInteractAnims = cancelledInteractAnims or {}
      cancelledInteractAnims[#cancelledInteractAnims + 1] = tok
    end
  end
  local cancelledWeaponKitPickups = nil
  if type(self._inFlightWeaponKitPickups) == "table" then
    for h in pairs(self._inFlightWeaponKitPickups) do
      self._inFlightWeaponKitPickups[h] = nil
      cancelledWeaponKitPickups = cancelledWeaponKitPickups or {}
      cancelledWeaponKitPickups[#cancelledWeaponKitPickups + 1] = h
    end
  end
  local cancelledWeaponShops = nil
  if type(self._inFlightWeaponShopHolders) == "table" then
    for h in pairs(self._inFlightWeaponShopHolders) do
      self._inFlightWeaponShopHolders[h] = nil
      cancelledWeaponShops = cancelledWeaponShops or {}
      cancelledWeaponShops[#cancelledWeaponShops + 1] = h
    end
  end
  local deadUnhookedClaims = nil
  if type(self._unhookedBlockClaims) == "table" then
    local curRoomInst, curRoom, curMapState = currentRoomContext(self, g)
    for rec in pairs(self._unhookedBlockClaims) do
      if not isUnhookedClaimLive(rec, curRoomInst, curRoom, curMapState) then
        self._unhookedBlockClaims[rec] = nil
        if type(rec) == "table" then
          rec.active = false
          local co = type(rec.coRef) == "table" and rec.coRef.co or nil
          if co ~= nil and coroutine.status(co) == "dead" and type(self._coUnhookedWeaponKit) == "table"
            and self._coUnhookedWeaponKit[co] == rec then
            self._coUnhookedWeaponKit[co] = nil
          end
          deadUnhookedClaims = deadUnhookedClaims or {}
          deadUnhookedClaims[#deadUnhookedClaims + 1] = rec
        end
      end
    end
  end
  if cancelledOpeners ~= nil then
    for i = 1, #cancelledOpeners do
      cleanupCancelledInFlightOpener(self, g, cancelledOpeners[i])
    end
  end
  if cancelledPickups ~= nil then
    for i = 1, #cancelledPickups do
      releaseOpenerPickupAndTimerBlocks(self, g, cancelledPickups[i], true)
    end
  end
  if cancelledLootPickups ~= nil then
    for i = 1, #cancelledLootPickups do
      cleanupCancelledHandleLootPickup(self, g, cancelledLootPickups[i], true)
    end
  end
  if cancelledUseLoots ~= nil then
    for i = 1, #cancelledUseLoots do
      cleanupCancelledUseLoot(self, g, cancelledUseLoots[i], true)
    end
  end
  if cancelledInteractAnims ~= nil then
    for i = 1, #cancelledInteractAnims do
      cleanupCancelledInteractAnim(self, g, cancelledInteractAnims[i])
    end
  end
  if cancelledWeaponKitPickups ~= nil then
    for i = 1, #cancelledWeaponKitPickups do
      cleanupCancelledPickupWeaponKit(self, g, cancelledWeaponKitPickups[i])
    end
  end
  if cancelledWeaponShops ~= nil then
    for i = 1, #cancelledWeaponShops do
      cleanupCancelledWeaponShopPurchase(self, g, cancelledWeaponShops[i])
    end
  end
  if deadUnhookedClaims ~= nil then
    for i = 1, #deadUnhookedClaims do
      cleanupUnhookedBlockClaim(self, g, deadUnhookedClaims[i])
    end
  end
  return r1, r2, r3
end

function Game:SeatUseCheckRoomExitsReady(nextFn, room, ...)
  local g = type(rom) == "table" and rom.game or nil
  abortIfStaleRoomCo(self, g)
  if type(g) == "table" then
    if isCurrentCoRoomStale(self, g) then
      return false
    end
    pruneStaleRoomProgressionState(self, g)
    if hasAnyOpenTalentOrSpellScreen(self, g, nil) then
      if type(room) == "table" and room.ExitsUnlocked ~= true then
        local curRoom = type(g.CurrentRun) == "table" and g.CurrentRun.CurrentRoom or nil
        if curRoom == nil or room == curRoom then
          self._pendingExitUnlockRoom = room
        end
      end
      return false
    end
  end
  return nextFn(room, ...)
end

function Game:PruneStaleRoomProgressionState(g)
  pruneStaleRoomProgressionState(self, g or (type(rom) == "table" and rom.game or nil))
end

function Game:SeatProgressionHooks()
  if type(self.SeatBlockState) == "function" then
    local st = self:SeatBlockState()
    if type(st) == "table" then
      st.onAddBlock = function(seat, args)
        return self:OnSeatBlockAddInput(seat, args)
      end
    end
  end
  local g = type(rom) == "table" and rom.game or nil
  if type(g) == "table" then
    local mt = getmetatable(g)
    if mt == nil then
      local inDeferredHook = false
      local deferredMt
      deferredMt = {
        _h2tDeferredHooks = true,
        _h2tGame = self,
        __newindex = function(t, k, v)
          rawset(t, k, v)
          if inDeferredHook or type(v) ~= "function" then return end
          local owner = deferredMt._h2tGame
          local reg = type(owner) == "table" and type(owner.hooks) == "table" and owner.hooks or nil
          if reg == nil or type(reg.chains) ~= "table" then return end
          if reg.chains[k] == nil then return end
          if type(reg.dispatchers) == "table" and reg.dispatchers[v] then return end
          inDeferredHook = true
          local okEnsure, errEnsure = pcall(Hooks.ensure, reg, t, false)
          inDeferredHook = false
          if not okEnsure then error(errEnsure, 0) end
        end,
      }
      setmetatable(g, deferredMt)
    elseif type(mt) == "table" and mt._h2tDeferredHooks == true then
      mt._h2tGame = self
    end
  end
  return {
    { "OpenSpellScreen", function(nextFn, ...) return self:SeatUseOpenSpellScreen(nextFn, ...) end },
    { "OnScreenOpened", function(nextFn, ...) return self:SeatUseOnScreenOpened(nextFn, ...) end },
    { "HandleScreenInput", function(nextFn, ...) return self:SeatUseHandleScreenInput(nextFn, ...) end },
    { "CreateSpellButtons", function(nextFn, ...) return self:SeatUseCreateSpellButtons(nextFn, ...) end },
    { "AcceptAndCloseSpellScreen", function(nextFn, ...) return self:SeatUseAcceptAndCloseSpellScreen(nextFn, ...) end },
    { "OpenUpgradeChoiceMenu", function(nextFn, ...) return self:SeatUseOpenUpgradeChoiceMenu(nextFn, ...) end },
    { "CloseUpgradeChoiceScreen", function(nextFn, ...) return self:SeatUseCloseUpgradeChoiceScreen(nextFn, ...) end },
    { "ShowCombatUI", function(nextFn, ...) return self:SeatUseShowCombatUI(nextFn, ...) end },
    { "UnblockCombatUI", function(nextFn, ...) return self:SeatUseUnblockCombatUI(nextFn, ...) end },
    { "AddTraitToHero", function(nextFn, ...) return self:SeatUseAddTraitToHero(nextFn, ...) end },
    { "AltAspectRatioFramesHide", function(nextFn, ...) return self:SeatUseAltAspectRatioFramesHide(nextFn, ...) end },
    { "CloseSpellScreenPresentation", function(nextFn, ...) return self:SeatUseCloseSpellScreenPresentation(nextFn, ...) end },
    { "TalentScreenCloseFinishedPresentation", function(nextFn, ...) return self:SeatUseTalentScreenCloseFinishedPresentation(nextFn, ...) end },
    { "UseLoot", function(nextFn, ...) return self:SeatUseUseLoot(nextFn, ...) end },
    { "PlayInteractAnimation", function(nextFn, ...) return self:SeatUsePlayInteractAnimation(nextFn, ...) end },
    { "UseWeaponKit", function(nextFn, ...) return self:SeatUseUseWeaponKit(nextFn, ...) end },
    { "PickupWeaponKit", function(nextFn, ...) return self:SeatUsePickupWeaponKit(nextFn, ...) end },
    { "UnequipWeaponUpgrade", function(nextFn, ...) return self:SeatUseUnequipWeaponUpgrade(nextFn, ...) end },
    { "EquipPlayerWeapon", function(nextFn, ...) return self:SeatUseEquipPlayerWeapon(nextFn, ...) end },
    { "EquipWeaponUpgrade", function(nextFn, ...) return self:SeatUseEquipWeaponUpgrade(nextFn, ...) end },
    { "DoWeaponShopPurchase", function(nextFn, ...) return self:SeatUseDoWeaponShopPurchase(nextFn, ...) end },
    { "WeaponShopPurchasePreActivatePresentation", function(nextFn, ...) return self:SeatUseWeaponShopPurchasePreActivatePresentation(nextFn, ...) end },
    { "PickupWeaponKitInteractPresentation", function(nextFn, ...) return self:SeatUsePickupWeaponKitInteractPresentation(nextFn, ...) end },
    { "RemoveInteractAnimationInputBlock", function(nextFn, ...) return self:SeatUseRemoveInteractAnimationInputBlock(nextFn, ...) end },
    { "HandleLootPickup", function(nextFn, ...) return self:SeatUseHandleLootPickup(nextFn, ...) end },
    { "LootPickupPresentation", function(nextFn, ...) return self:SeatUseLootPickupPresentation(nextFn, ...) end },
    { "RecordConsumableItem", function(nextFn, ...) return self:SeatUseRecordConsumableItem(nextFn, ...) end },
    { "SelectSpellPresentation", function(nextFn, ...) return self:SeatUseSelectSpellPresentation(nextFn, ...) end },
    { "SetConfigOption", function(nextFn, ...) return self:SeatUseSetConfigOption(nextFn, ...) end },
    { "RemoveInputBlock", function(nextFn, ...) return self:SeatUseRemoveInputBlock(nextFn, ...) end },
    { "AddTimerBlock", function(nextFn, ...) return self:SeatUseAddTimerBlock(nextFn, ...) end },
    { "RemoveTimerBlock", function(nextFn, ...) return self:SeatUseRemoveTimerBlock(nextFn, ...) end },
    { "OpenTalentScreen", function(nextFn, ...) return self:SeatUseOpenTalentScreen(nextFn, ...) end },
    { "OnTalentPressed", function(nextFn, ...) return self:SeatUseOnTalentPressed(nextFn, ...) end },
    { "TryCloseTalentTree", function(nextFn, ...) return self:SeatUseTryCloseTalentTree(nextFn, ...) end },
    { "CloseScreen", function(nextFn, ...) return self:SeatUseCloseScreen(nextFn, ...) end },
    { "OnScreenCloseStarted", function(nextFn, ...) return self:SeatUseOnScreenCloseStarted(nextFn, ...) end },
    { "OnScreenCloseFinished", function(nextFn, ...) return self:SeatUseOnScreenCloseFinished(nextFn, ...) end },
    { "KillNonPersistentThreads", function(nextFn, ...) return self:SeatUseKillNonPersistentThreads(nextFn, ...) end },
    { "CallFunctionName", function(nextFn, ...) return self:SeatUseCallFunctionName(nextFn, ...) end },
    { "LoadMap", function(nextFn, ...) return self:SeatUseLoadMap(nextFn, ...) end },
    { "resume", function(nextFn, ...) return self:SeatUseResume(nextFn, ...) end },
    { "CheckRoomExitsReady", function(nextFn, ...) return self:SeatUseCheckRoomExitsReady(nextFn, ...) end },
  }
end

-- ---- Selene Spell Offers ---------------------------------------------------

local function isOfferValidForSeat(self, offer, seat, curRoomInst, curRoom, activeSpellScreen, curMapState)
  if type(offer) ~= "table" or offer.consumed == true then return false end
  if offer.seat ~= nil and offer.seat ~= seat then return false end
  if isRoomTagStale(offer.roomInst, offer.room, offer.mapState, curRoomInst, curRoom, curMapState) then
    return false
  end
  if offer.sourceIsScreen == true then
    local screenLive = (activeSpellScreen == offer.source) or isScreenInOrderList(self, offer.source)
    if not screenLive then return false end
  end
  if type(offer.source) == "table" and isSpellOfferSourceUnavailable(offer.source) then
    return false
  end
  return type(offer.options) == "table" and #offer.options > 0
end

local function pickHighestRankedSeatSpellOffer(self, g, seat, excludeOfferOrScreen, curRoomInst, curRoom, activeSpellScreen, curMapState)
  if type(seat) ~= "number" or type(self.seatSpellOfferStack) ~= "table" then
    return nil
  end
  local stack = self.seatSpellOfferStack[seat]
  if type(stack) ~= "table" then return nil end
  local validateRoom = (curRoomInst ~= nil or curRoom ~= nil or curMapState ~= nil)
  if activeSpellScreen == nil and type(g) == "table" then
    activeSpellScreen = (type(g.ActiveScreens) == "table" and type(g.ActiveScreens.SpellScreen) == "table" and g.ActiveScreens.SpellScreen)
      or (type(g.ScreenAnchors) == "table" and type(g.ScreenAnchors.SpellScreen) == "table" and g.ScreenAnchors.SpellScreen)
      or nil
  end
  for i = #stack, 1, -1 do
    local entry = stack[i]
    local isExcluded = (entry == excludeOfferOrScreen)
      or (excludeOfferOrScreen ~= nil and type(entry) == "table" and entry.source == excludeOfferOrScreen)
    local dead = type(entry) ~= "table"
      or isExcluded
      or entry.consumed == true
      or (type(entry.source) == "table" and isSpellOfferSourceUnavailable(entry.source))
    if not dead and validateRoom then
      if not isOfferValidForSeat(self, entry, seat, curRoomInst, curRoom, activeSpellScreen, curMapState) then
        dead = true
      end
    end
    if dead then
      if type(entry) == "table" and (isExcluded or validateRoom) then
        entry.consumed = true
      end
      table.remove(stack, i)
    end
  end
  if #stack == 0 then
    self.seatSpellOfferStack[seat] = nil
    return nil
  end
  local bestOffer, bestOrderRank, bestActiveRank = nil, -1, -1
  for i = 1, #stack do
    local entry = stack[i]
    local orderRank = (type(entry.source) == "table") and getScreenOrderRank(self, entry.source) or 0
    local activeRank = (activeSpellScreen ~= nil and entry.source == activeSpellScreen) and 1 or 0
    if bestOffer == nil
      or orderRank > bestOrderRank
      or (orderRank == bestOrderRank and activeRank >= bestActiveRank) then
      bestOffer = entry
      bestOrderRank = orderRank
      bestActiveRank = activeRank
    end
  end
  return bestOffer
end

local function promoteRemainingSeatSpellOffer(self, seat, excludeOfferOrScreen, g)
  if type(seat) ~= "number" then
    return nil
  end
  if g == nil and type(rom) == "table" then
    g = rom.game
  end
  if type(g) == "table" then
    syncScreenOrderFromGame(self, g)
  end
  local bestScreenOffer = pickHighestRankedSeatSpellOffer(self, g, seat, excludeOfferOrScreen)
  self.seatSpellOffers = self.seatSpellOffers or {}
  if bestScreenOffer ~= nil then
    self.seatSpellOffers[seat] = bestScreenOffer
    return bestScreenOffer
  end
  local cur = self.seatSpellOffers[seat]
  if cur == nil then
    return nil
  end
  local curDead = type(cur) ~= "table"
    or cur == excludeOfferOrScreen
    or (excludeOfferOrScreen ~= nil and cur.source == excludeOfferOrScreen)
    or cur.consumed == true
    or (type(cur.source) == "table" and isSpellOfferSourceUnavailable(cur.source))
  if curDead then
    if type(cur) == "table" then cur.consumed = true end
    self.seatSpellOffers[seat] = nil
    return nil
  end
  return cur
end

-- Register an authoritative, ordered, single-use spell offer for `seat`
-- (up to 3 choices per retail SpellScreenLogic.lua:166-169).
function Game:OpenSpellOffer(seat, options, meta)
  if type(seat) ~= "number" or type(options) ~= "table" or #options == 0 then
    return nil, "invalid_spell_offer"
  end
  local ordered = {}
  local maxChoices = (type(meta) == "table" and tonumber(meta.maxChoices)) or 3
  for i = 1, math.min(#options, maxChoices) do
    if options[i] ~= nil then
      ordered[#ordered + 1] = deepCopyTable(options[i])
    end
  end
  if #ordered == 0 then
    return nil, "invalid_spell_offer"
  end
  local g = type(rom) == "table" and rom.game or nil
  local curRoomInst, curRoom, curMapState = currentRoomContext(self, g)
  self.seatSpellOffers = self.seatSpellOffers or {}
  local offer = {
    seat = seat,
    options = ordered,
    consumed = false,
    roomInst = (type(meta) == "table" and meta.roomInst) or curRoomInst,
    room = (type(meta) == "table" and meta.room) or curRoom,
    mapState = (type(meta) == "table" and meta.mapState) or curMapState,
    source = type(meta) == "table" and meta.source or nil,
    sourceIsScreen = type(meta) == "table" and meta.sourceIsScreen == true or false,
  }
  if type(offer.source) == "table" and offer.source.perSeat ~= true then
    offer.source._h2tSpellOfferSeat = seat
  end
  if offer.sourceIsScreen == true and type(offer.source) == "table" then
    if type(g) == "table" then
      syncScreenOrderFromGame(self, g)
    end
    self.seatSpellOfferStack = self.seatSpellOfferStack or {}
    local stack = self.seatSpellOfferStack[seat]
    if type(stack) ~= "table" then
      stack = {}
      self.seatSpellOfferStack[seat] = stack
    end
    for i = #stack, 1, -1 do
      local entry = stack[i]
      if type(entry) ~= "table" or entry.consumed == true or entry.source == offer.source
        or (type(entry.source) == "table" and isSpellOfferSourceUnavailable(entry.source)) then
        table.remove(stack, i)
      end
    end
    stack[#stack + 1] = offer
    promoteRemainingSeatSpellOffer(self, seat, nil, g)
  else
    local bestScreenOffer = promoteRemainingSeatSpellOffer(self, seat, nil, g)
    if bestScreenOffer == nil or bestScreenOffer.sourceIsScreen ~= true then
      self.seatSpellOffers[seat] = offer
    end
  end
  return offer
end

function Game:CloseSpellOffer(seat, sourceScreen)
  local function closeSeatEntry(s)
    local offer = type(self.seatSpellOffers) == "table" and self.seatSpellOffers[s] or nil
    if type(offer) == "table" and (sourceScreen == nil or offer.source == sourceScreen) then
      offer.consumed = true
      self.seatSpellOffers[s] = nil
    end
    if type(self.seatSpellOfferStack) == "table" and type(self.seatSpellOfferStack[s]) == "table" then
      local stack = self.seatSpellOfferStack[s]
      if sourceScreen == nil then
        for i = #stack, 1, -1 do
          if type(stack[i]) == "table" then stack[i].consumed = true end
        end
        self.seatSpellOfferStack[s] = nil
      else
        promoteRemainingSeatSpellOffer(self, s, sourceScreen)
      end
    end
  end
  if seat ~= nil then
    closeSeatEntry(seat)
    return
  end
  local seen = {}
  if type(self.seatSpellOffers) == "table" then
    for s in pairs(self.seatSpellOffers) do seen[s] = true end
  end
  if type(self.seatSpellOfferStack) == "table" then
    for s in pairs(self.seatSpellOfferStack) do seen[s] = true end
  end
  for s in pairs(seen) do
    closeSeatEntry(s)
  end
end

local function resolveSpellScreenOwner(self, activeSpellScreen, seat, localScreenOwnerSeat)
  local screenSeat = activeSpellScreen._h2tSpellOfferSeat or activeSpellScreen._h2tScreenOwnerSeat
    or activeSpellScreen.seat or activeSpellScreen.Seat
  if screenSeat ~= nil or activeSpellScreen.perSeat == true then
    return screenSeat
  end
  if type(self.seatSpellOffers) == "table" then
    for otherSeat, otherOffer in pairs(self.seatSpellOffers) do
      if otherSeat ~= seat and type(otherOffer) == "table" and otherOffer.source == activeSpellScreen
        and otherOffer.consumed ~= true then
        return otherSeat
      end
    end
  end
  return type(localScreenOwnerSeat) == "number" and localScreenOwnerSeat or nil
end

local function findTopmostBlockingSpellScreenForSeat(
  self, g, seat, curRoomInst, curRoom, curMapState, activeSpellScreen, localScreenOwnerSeat
)
  if type(seat) ~= "number" then return nil, false end
  -- 1. Any current-room in-flight local AcceptAndCloseSpellScreen for this seat
  --    blocks same-seat network claims (never falls through to a lower SpellScreen).
  if type(self._inFlightLocalSpellAccepts) == "table" then
    pruneStaleInFlightTable(
      self, g, self._inFlightLocalSpellAccepts, "_h2tSpellScreenClosed", "_h2tSpellLocalAcceptInFlight",
      curRoomInst, curRoom, curMapState, cleanupCancelledInFlightSpellAccept
    )
    for sc, entry in pairs(self._inFlightLocalSpellAccepts) do
      local scSeat = (type(entry) == "table" and entry.seat)
        or sc._h2tSpellOfferSeat or sc._h2tScreenOwnerSeat or sc.seat or sc.Seat
      if scSeat == seat then
        return sc, true
      end
    end
  end
  -- 2. Highest-ranked live SpellScreen in _screenOrderList owned by `seat`
  --    (including pre-buttons screens still in LootPickupPresentation/dialogue).
  local list = self._screenOrderList
  if type(list) == "table" then
    for i = #list, 1, -1 do
      local entry = list[i]
      if type(entry) == "table" and entry.name == "SpellScreen" and type(entry.screen) == "table" then
        local sc = entry.screen
        if not isRoomTagStale(
          entry.roomInst or sc._h2tScreenRoomInst,
          entry.room or sc._h2tScreenRoom,
          entry.mapState or sc._h2tScreenMapState,
          curRoomInst, curRoom, curMapState
        ) then
          local scSeat = resolveSpellScreenOwner(self, sc, seat, localScreenOwnerSeat)
          local ownedBySeat = (sc.perSeat == true) or (scSeat == seat)
          if ownedBySeat then
            if sc._h2tSpellLocalAcceptInFlight == true and sc._h2tSpellScreenClosed ~= true then
              return sc, true
            end
            local scConsumed = (sc._h2tSpellOfferConsumed == true)
              or (type(sc._h2tSpellOfferConsumedBy) == "table" and sc._h2tSpellOfferConsumedBy[seat] == true)
            if not isSpellScreenClosed(sc) and not scConsumed then
              return sc, false
            end
          end
        end
      end
    end
  end
  -- 3. Fallback for unhooked ActiveScreens.SpellScreen (e.g. unit tests without OnScreenOpened hook).
  if type(activeSpellScreen) == "table"
    and not isRoomTagStale(
      activeSpellScreen._h2tScreenRoomInst,
      activeSpellScreen._h2tScreenRoom,
      activeSpellScreen._h2tScreenMapState,
      curRoomInst, curRoom, curMapState
    ) then
    local scSeat = resolveSpellScreenOwner(self, activeSpellScreen, seat, localScreenOwnerSeat)
    local ownedBySeat = (activeSpellScreen.perSeat == true) or (scSeat == seat)
    if ownedBySeat then
      if activeSpellScreen._h2tSpellLocalAcceptInFlight == true and activeSpellScreen._h2tSpellScreenClosed ~= true then
        return activeSpellScreen, true
      end
      local scConsumed = (activeSpellScreen._h2tSpellOfferConsumed == true)
        or (type(activeSpellScreen._h2tSpellOfferConsumedBy) == "table" and activeSpellScreen._h2tSpellOfferConsumedBy[seat] == true)
      if not isSpellScreenClosed(activeSpellScreen) and not scConsumed then
        return activeSpellScreen, false
      end
    end
  end
  return nil, false
end

local function findValidSeatSpellOfferForScreen(self, g, seat, screen, curRoomInst, curRoom, activeSpellScreen, curMapState)
  if type(seat) ~= "number" or type(screen) ~= "table" then return nil end
  if activeSpellScreen == nil and type(g) == "table" then
    activeSpellScreen = (type(g.ActiveScreens) == "table" and type(g.ActiveScreens.SpellScreen) == "table" and g.ActiveScreens.SpellScreen)
      or (type(g.ScreenAnchors) == "table" and type(g.ScreenAnchors.SpellScreen) == "table" and g.ScreenAnchors.SpellScreen)
      or nil
  end
  if type(self.seatSpellOfferStack) == "table" and type(self.seatSpellOfferStack[seat]) == "table" then
    local stack = self.seatSpellOfferStack[seat]
    for i = #stack, 1, -1 do
      local entry = stack[i]
      if type(entry) == "table" and entry.source == screen then
        if isOfferValidForSeat(self, entry, seat, curRoomInst, curRoom, activeSpellScreen, curMapState) then
          return entry
        else
          entry.consumed = true
          table.remove(stack, i)
        end
      end
    end
    if #stack == 0 then
      self.seatSpellOfferStack[seat] = nil
    end
  end
  local cur = type(self.seatSpellOffers) == "table" and self.seatSpellOffers[seat] or nil
  if type(cur) == "table" and cur.source == screen then
    if isOfferValidForSeat(self, cur, seat, curRoomInst, curRoom, activeSpellScreen, curMapState) then
      return cur
    else
      cur.consumed = true
      self.seatSpellOffers[seat] = nil
    end
  end
  return nil
end

function Game:HandleSpellChoose(seat, msg)
  if type(msg) ~= "table" or msg.t ~= "E_SPELL_CHOOSE" then
    return nil, "invalid E_SPELL_CHOOSE"
  end
  local g = type(rom) == "table" and rom.game or nil
  if type(g) ~= "table" then
    return recordInteractDispatch(self, seat, msg.spellIdx, "spell_choose", nil, "no_game")
  end
  local spellIdx = msg.spellIdx
  -- Capture local screen owner BEFORE runInSeat swaps CurrentRun.Hero to `seat`.
  local localScreenOwnerSeat = currentSeatForScreenHook(self, g)

  local function execute()
    pruneStaleRoomProgressionState(self, g)
    local run = type(g.CurrentRun) == "table" and g.CurrentRun or nil
    local curRoomInst, room, curMapState = currentRoomContext(self, g)
    local hero = (type(self.SeatHero) == "function" and self:SeatHero(seat)) or (run and run.Hero) or nil
    if type(hero) ~= "table" then
      return nil, "no_seat_hero"
    end

    syncScreenOrderFromGame(self, g)
    local activeSpellScreen = (type(g.ActiveScreens) == "table" and type(g.ActiveScreens.SpellScreen) == "table" and g.ActiveScreens.SpellScreen)
      or (type(g.ScreenAnchors) == "table" and type(g.ScreenAnchors.SpellScreen) == "table" and g.ScreenAnchors.SpellScreen)
      or nil

    local topSpellScreen, topInFlight = findTopmostBlockingSpellScreenForSeat(
      self, g, seat, curRoomInst, room, curMapState, activeSpellScreen, localScreenOwnerSeat
    )
    local offer = nil
    if topSpellScreen ~= nil then
      if topInFlight == true or topSpellScreen._h2tSpellLocalAcceptInFlight == true then
        return nil, "no_spell_offer:spell_accept_in_flight"
      end
      offer = findValidSeatSpellOfferForScreen(
        self, g, seat, topSpellScreen, curRoomInst, room, activeSpellScreen, curMapState
      )
      if offer == nil then
        local screenConsumed = (topSpellScreen._h2tSpellOfferConsumed == true)
          or (type(topSpellScreen._h2tSpellOfferConsumedBy) == "table" and topSpellScreen._h2tSpellOfferConsumedBy[seat] == true)
        if not screenConsumed then
          local screenOpts = extractSpellOptionsFromScreen(topSpellScreen)
          if screenOpts and #screenOpts > 0 then
            self:OpenSpellOffer(seat, screenOpts, {
              roomInst = curRoomInst,
              room = room,
              mapState = curMapState,
              source = topSpellScreen,
              sourceIsScreen = true,
            })
            offer = findValidSeatSpellOfferForScreen(
              self, g, seat, topSpellScreen, curRoomInst, room, activeSpellScreen, curMapState
            )
          end
        end
      end
      if offer == nil then
        -- Topmost SpellScreen for this seat has no buttons yet (pickup dialogue/presentation).
        -- Never fall through to a hidden lower SpellScreen.
        return nil, "spell_screen_not_ready"
      end
      self.seatSpellOffers = self.seatSpellOffers or {}
      self.seatSpellOffers[seat] = offer
    else
      offer = pickHighestRankedSeatSpellOffer(self, g, seat, nil, curRoomInst, room, activeSpellScreen, curMapState)
      if offer ~= nil then
        self.seatSpellOffers = self.seatSpellOffers or {}
        self.seatSpellOffers[seat] = offer
      else
        local fallbackOffer = type(self.seatSpellOffers) == "table" and self.seatSpellOffers[seat] or nil
        if fallbackOffer ~= nil then
          if isOfferValidForSeat(self, fallbackOffer, seat, curRoomInst, room, activeSpellScreen, curMapState) then
            offer = fallbackOffer
          else
            if type(fallbackOffer) == "table" then fallbackOffer.consumed = true end
            self.seatSpellOffers[seat] = nil
          end
        end
      end
    end

    if not offer then
      return nil, "no_spell_offer"
    end

    local entry = offer.options[spellIdx]
    if entry == nil then
      return nil, "invalid_spell_idx"
    end

    local spellName = type(entry) == "table" and (entry.SpellName or entry.Name) or tostring(entry)
    local baseSpellData = (type(g.SpellData) == "table" and type(g.SpellData[spellName]) == "table" and g.SpellData[spellName])
      or (type(entry) == "table" and entry)
      or { Name = spellName }
    local traitName = (type(entry) == "table" and entry.TraitName) or baseSpellData.TraitName or spellName

    if type(g.AddTraitToHero) ~= "function" then
      return nil, "missing_add_trait_to_hero"
    end
    g.AddTraitToHero({ TraitName = traitName, SkipNewTraitHighlight = true })

    local slotted = deepCopyTable(baseSpellData)
    slotted.Name = slotted.Name or spellName
    slotted.TraitName = slotted.TraitName or traitName
    -- Match retail SpellScreenLogic.lua:362 HasDuoTalent initialization.
    local duoMap = type(g.SessionMapState) == "table"
      and type(g.SessionMapState.DuoTalentEligibleSpell) == "table"
      and g.SessionMapState.DuoTalentEligibleSpell or nil
    local duoCandidate = (duoMap and duoMap[spellName])
      or (type(entry) == "table" and entry.HasDuoTalent)
      or nil
    if duoCandidate then
      local serveReqs = type(g.SpellTalentData) == "table" and g.SpellTalentData.ServeDuoGameRequirements or nil
      local spellSource = type(offer.source) == "table" and (offer.source.Source or offer.source) or nil
      if type(g.IsGameStateEligible) == "function" then
        slotted.HasDuoTalent = g.IsGameStateEligible(spellSource, serveReqs) == true
      elseif serveReqs == nil then
        slotted.HasDuoTalent = true
      else
        slotted.HasDuoTalent = false
      end
    end
    if type(g.CreateTalentTree) == "function" then
      local tree = g.CreateTalentTree(baseSpellData)
      if type(tree) == "table" then
        slotted.Talents = deepCopyTable(tree)
      end
    end
    hero.SlottedSpell = slotted

    local bonusPts = (type(entry) == "table" and tonumber(entry.BonusTalentPoints)) or 0
    if bonusPts > 0 and run then
      run.NumTalentPoints = (tonumber(run.NumTalentPoints) or 0) + bonusPts
    end
    if type(g.UpdateTalentPointInvestedCache) == "function" then
      g.UpdateTalentPointInvestedCache()
    end

    -- Consume/clear the authoritative offer and underlying screen immediately.
    offer.consumed = true
    if type(offer.source) == "table" then
      if offer.source.perSeat == true then
        offer.source._h2tSpellOfferConsumedBy = offer.source._h2tSpellOfferConsumedBy or {}
        offer.source._h2tSpellOfferConsumedBy[seat] = true
      else
        offer.source._h2tSpellOfferConsumed = true
        if offer.sourceIsScreen == true or offer.source == activeSpellScreen then
          closeConsumedSpellScreen(self, g, offer.source, false)
        end
      end
    end
    if self.seatSpellOffers and self.seatSpellOffers[seat] == offer then
      self.seatSpellOffers[seat] = nil
    end
    promoteRemainingSeatSpellOffer(self, seat, offer)
    unlockRoomExitsIfReady(self, g, run, room)
    return "spell:" .. tostring(spellName)
  end

  local res, why = runInSeat(self, seat, execute)
  return recordInteractDispatch(self, seat, spellIdx, "spell_choose", res, why)
end

-- ---- Path of Stars Talent Sessions -----------------------------------------

-- Open an authoritative Path of Stars talent reward session (TalentScreenLogic.lua:5-7, 275, 496-508):
-- `AddTalentPoints - 1` adds to `CurrentRun.NumTalentPoints`, while the session grants
-- 1 base pick even when `NumTalentPoints == 0`.
function Game:OpenTalentOffer(seat, addTalentPoints, opts)
  if type(seat) ~= "number" then return nil, "invalid_seat" end
  local g = type(rom) == "table" and rom.game or nil
  local function openInSeat()
    local run = type(g) == "table" and type(g.CurrentRun) == "table" and g.CurrentRun or nil
    local room = run and type(run.CurrentRoom) == "table" and run.CurrentRoom or nil
    local load = g and currentLoad(self, g) or nil
    local hero = (type(self.SeatHero) == "function" and self:SeatHero(seat)) or (run and run.Hero) or nil
    local talents = type(hero) == "table" and type(hero.SlottedSpell) == "table" and hero.SlottedSpell.Talents or nil
    local addPts = math.max(1, math.floor(tonumber(addTalentPoints) or 1))
    if run and not (type(opts) == "table" and opts.alreadyAddedExtra == true) then
      local extra = addPts - 1
      if extra > 0 then
        run.NumTalentPoints = (tonumber(run.NumTalentPoints) or 0) + extra
      end
    end
    local curRoomInst, curRoom, curMapState = currentRoomContext(self, g)
    self.seatTalentSessions = self.seatTalentSessions or {}
    local session = {
      seat = seat,
      talents = talents,
      baseAvailable = true,
      consumed = false,
      closed = false,
      explicit = true,
      openedInCall = type(opts) == "table" and opts.openedInCall == true or false,
      awaitingScreen = type(opts) == "table" and opts.awaitingScreen == true or false,
      roomInst = (type(opts) == "table" and opts.roomInst) or curRoomInst,
      room = (type(opts) == "table" and opts.room) or curRoom or room,
      mapState = (type(opts) == "table" and opts.mapState) or curMapState,
      source = type(opts) == "table" and opts.source or nil,
      spellItem = type(opts) == "table" and opts.spellItem or nil,
      coroutine = type(opts) == "table" and opts.coroutine or nil,
      sourceIsScreen = type(opts) == "table" and opts.sourceIsScreen == true or false,
    }
    self.seatTalentSessions[seat] = session
    return session
  end
  if g then return runInSeat(self, seat, openInSeat) end
  return openInSeat()
end

function Game:CloseTalentOffer(seat, sourceScreen)
  if type(self.seatTalentSessions) ~= "table" then return end
  local function matchesSource(s, sess)
    if sourceScreen == nil or sess.source == sourceScreen then
      return true
    end
    if type(sourceScreen) == "table" then
      if sourceScreen.ReadOnly == true then
        return false
      end
      local scrSeat = sourceScreen._h2tTalentSessionSeat or sourceScreen.seat or sourceScreen.Seat
      if scrSeat ~= nil then
        return scrSeat == s and (sess.sourceIsScreen ~= true or sess.source == sourceScreen)
      end
      local srcObj = sourceScreen.Source or sourceScreen.SpellItem
      if srcObj ~= nil and (sess.source == srcObj or sess.spellItem == srcObj) then
        return true
      end
    end
    return false
  end
  local function closeEntry(s, sess)
    if type(sess) == "table" and matchesSource(s, sess) then
      sess.baseAvailable = false
      sess.consumed = true
      sess.closed = true
      sess.openedInCall = false
      self.seatTalentSessions[s] = nil
    end
  end
  if seat ~= nil then
    closeEntry(seat, self.seatTalentSessions[seat])
    return
  end
  for s, sess in pairs(self.seatTalentSessions) do
    closeEntry(s, sess)
  end
end

local function resolveTalentScreenOwner(self, activeScreen, seat, localScreenOwnerSeat)
  local screenSeat = activeScreen._h2tTalentSessionSeat or activeScreen._h2tTalentStackSeat
    or activeScreen._h2tScreenOwnerSeat or activeScreen.seat or activeScreen.Seat
  if screenSeat ~= nil or activeScreen.perSeat == true then
    return screenSeat
  end
  if type(self.seatTalentSessions) == "table" then
    local srcObj = activeScreen.Source or activeScreen.SpellItem
    for otherSeat, otherSess in pairs(self.seatTalentSessions) do
      if type(otherSess) == "table" and otherSess.closed ~= true
        and (otherSess.source == activeScreen
          or (srcObj ~= nil and (otherSess.source == srcObj or otherSess.spellItem == srcObj))) then
        return otherSeat
      end
    end
    local onlySeat, count = nil, 0
    for otherSeat, otherSess in pairs(self.seatTalentSessions) do
      if type(otherSess) == "table" and otherSess.closed ~= true and otherSess.openedInCall == true then
        count = count + 1
        onlySeat = otherSeat
      end
    end
    if count == 1 and onlySeat ~= nil then
      return onlySeat
    end
  end
  return type(localScreenOwnerSeat) == "number" and localScreenOwnerSeat or nil
end

local function findTopmostBlockingTalentScreenForSeat(
  self, g, seat, curRoomInst, curRoom, curMapState, activeScreen, localScreenOwnerSeat
)
  if type(seat) ~= "number" then return nil, false end
  -- 1. Current-room in-flight TryCloseTalentTree that has already entered Closing
  --    blocks all invests for this seat (never falls through to a lower TalentScreen).
  if type(self._inFlightLocalTalentCloses) == "table" then
    for sc, entry in pairs(self._inFlightLocalTalentCloses) do
      if entry == nil or entry == false or type(sc) ~= "table"
        or sc._h2tTalentScreenClosed == true
        or isInFlightEntryStale(entry, curRoomInst, curRoom, curMapState) then
        self._inFlightLocalTalentCloses[sc] = nil
        if type(sc) == "table" then sc._h2tTryCloseActive = nil end
      else
        local scSeat = (type(entry) == "table" and entry.seat)
          or sc._h2tTalentStackSeat or sc._h2tTalentSessionSeat or sc._h2tScreenOwnerSeat
          or sc.seat or sc.Seat
        if scSeat == seat and sc.Closing == true then
          return sc, true
        end
      end
    end
  end
  -- 2. Highest-ranked live TalentScreen (including ReadOnly) in _screenOrderList owned by `seat`.
  local list = self._screenOrderList
  if type(list) == "table" then
    for i = #list, 1, -1 do
      local entry = list[i]
      if type(entry) == "table" and entry.name == "TalentScreen" and type(entry.screen) == "table" then
        local sc = entry.screen
        if not isRoomTagStale(
          entry.roomInst or sc._h2tTalentRoomInst or sc._h2tScreenRoomInst,
          entry.room or sc._h2tTalentRoom or sc._h2tScreenRoom,
          entry.mapState or sc._h2tTalentMapState or sc._h2tScreenMapState,
          curRoomInst, curRoom, curMapState
        ) and isAnyTalentScreenLive(sc, curRoomInst, curRoom, curMapState) then
          local scSeat = resolveTalentScreenOwner(self, sc, seat, localScreenOwnerSeat)
          if sc.perSeat == true or scSeat == seat then
            return sc, false
          end
        end
      end
    end
  end
  -- 3. Highest-ranked live TalentScreen in talentScreenStack owned by `seat`.
  if type(self.talentScreenStack) == "table" then
    for i = #self.talentScreenStack, 1, -1 do
      local sc = self.talentScreenStack[i]
      if isAnyTalentScreenLive(sc, curRoomInst, curRoom, curMapState) then
        local scSeat = resolveTalentScreenOwner(self, sc, seat, localScreenOwnerSeat)
        if sc.perSeat == true or scSeat == seat then
          return sc, false
        end
      end
    end
  end
  -- 4. Fallback for unhooked ActiveScreens.TalentScreen.
  if type(activeScreen) == "table" and isAnyTalentScreenLive(activeScreen, curRoomInst, curRoom, curMapState) then
    local scSeat = resolveTalentScreenOwner(self, activeScreen, seat, localScreenOwnerSeat)
    if activeScreen.perSeat == true or scSeat == seat then
      return activeScreen, false
    end
  end
  return nil, false
end

local function resolveTalentSession(self, g, room, seat, talents, localScreenOwnerSeat, topTalentScreen, topTalentClosing, payGold)
  local activeScreen = type(g.ActiveScreens) == "table" and type(g.ActiveScreens.TalentScreen) == "table"
    and g.ActiveScreens.TalentScreen or nil
  local curRoomInst, curRoom, curMapState = currentRoomContext(self, g)
  local effRoom = room or curRoom
  if topTalentClosing == true then
    return nil, "no_talent_points:talent_close_in_flight"
  end
  if topTalentScreen ~= nil then
    if topTalentScreen.ReadOnly == true then
      return nil, "talent_screen_readonly"
    end
    if topTalentScreen._h2tTryCloseActive == true and not payGold then
      return nil, "no_talent_points:talent_close_in_flight"
    end
  end
  local seatOpenScreen = topTalentScreen
    or (type(self.openTalentScreens) == "table" and self.openTalentScreens[seat] or nil)
  if seatOpenScreen ~= nil and not isTalentScreenLive(seatOpenScreen, curRoomInst, effRoom, curMapState) then
    if type(self.openTalentScreens) == "table" and self.openTalentScreens[seat] == seatOpenScreen then
      self.openTalentScreens[seat] = nil
    end
    seatOpenScreen = nil
  end
  if activeScreen and activeScreen.ReadOnly == true and seatOpenScreen == nil then
    return nil, "talent_screen_readonly"
  end

  self.seatTalentSessions = self.seatTalentSessions or {}
  local session = self.seatTalentSessions[seat]
  if type(session) == "table" then
    local sourceClosed = type(session.source) == "table" and (
      session.source.Closing == true
      or session.source._h2tTalentSessionConsumed == true
      or session.source._h2tScreenClosedOnce == true
      or session.source._h2tTalentScreenClosed == true
    )
    local stale = session.closed == true
      or isRoomTagStale(session.roomInst, session.room, session.mapState, curRoomInst, effRoom, curMapState)
      or sourceClosed
    if stale then
      session.baseAvailable = false
      session.closed = true
      if session.sourceIsScreen == true and type(session.source) == "table" then
        unregisterOpenTalentScreen(self, session.source, seat)
      end
      self.seatTalentSessions[seat] = nil
      session = nil
    end
  end

  -- Never fall through to a hidden lower TalentScreen while a newer same-seat
  -- OpenTalentScreen is still awaiting its screen in LootPickupPresentation.
  -- Allow an unhooked OpenTalentScreen that already created ActiveScreens.TalentScreen
  -- (not a previously registered lower screen) to bind here.
  if type(session) == "table" and session.openedInCall == true and session.awaitingScreen == true then
    local unhookedNewScreen = (seatOpenScreen ~= nil
      and seatOpenScreen == activeScreen
      and not isTalentScreenInStack(self, seatOpenScreen)
      and not (type(self.openTalentScreens) == "table" and self.openTalentScreens[seat] == seatOpenScreen))
    if not unhookedNewScreen then
      return nil, "talent_screen_not_ready"
    end
    if seatOpenScreen.perSeat ~= true then
      seatOpenScreen._h2tTalentSessionSeat = seat
    end
  end

  if seatOpenScreen ~= nil then
    local screenConsumed = (seatOpenScreen._h2tBaseConsumed == true)
      or (type(seatOpenScreen._h2tBaseConsumedBy) == "table" and seatOpenScreen._h2tBaseConsumedBy[seat] == true)
    if not session then
      session = {
        seat = seat,
        talents = talents,
        baseAvailable = not screenConsumed,
        consumed = screenConsumed,
        closed = false,
        explicit = true,
        roomInst = curRoomInst,
        room = effRoom,
        mapState = curMapState,
        source = seatOpenScreen,
        sourceIsScreen = true,
      }
      self.seatTalentSessions[seat] = session
    elseif session.source ~= seatOpenScreen then
      session.source = seatOpenScreen
      session.sourceIsScreen = true
      session.awaitingScreen = false
      session.talents = talents
      if screenConsumed then
        session.baseAvailable = false
        session.consumed = true
      end
    else
      session.talents = talents
    end
    return session
  end

  if activeScreen and activeScreen.ReadOnly ~= true and not isTalentScreenClosed(activeScreen) then
    local screenSeat = resolveTalentScreenOwner(self, activeScreen, seat, localScreenOwnerSeat)
    if screenSeat ~= nil and screenSeat ~= seat then
      if type(session) == "table" and session.explicit == true and session.closed ~= true
        and session.source ~= activeScreen then
        if session.openedInCall == true and session.awaitingScreen == true then
          return nil, "talent_screen_not_ready"
        end
        if session.talents == nil or session.talents == talents then
          session.talents = talents
          return session
        end
      end
      return nil, "no_talent_points"
    end
    if activeScreen.perSeat ~= true then
      activeScreen._h2tTalentSessionSeat = seat
    end
    local screenConsumed = (activeScreen._h2tBaseConsumed == true)
      or (type(activeScreen._h2tBaseConsumedBy) == "table" and activeScreen._h2tBaseConsumedBy[seat] == true)
    if not session then
      session = {
        seat = seat,
        talents = talents,
        baseAvailable = not screenConsumed,
        consumed = screenConsumed,
        closed = false,
        explicit = true,
        roomInst = curRoomInst,
        room = room,
        source = activeScreen,
        sourceIsScreen = true,
      }
      self.seatTalentSessions[seat] = session
    elseif session.source ~= activeScreen then
      if session.openedInCall == true then
        session.source = activeScreen
        session.sourceIsScreen = true
        session.awaitingScreen = false
        session.talents = talents
      else
        session = {
          seat = seat,
          talents = talents,
          baseAvailable = not screenConsumed,
          consumed = screenConsumed,
          closed = false,
          explicit = true,
          roomInst = curRoomInst,
          room = room,
          source = activeScreen,
          sourceIsScreen = true,
        }
        self.seatTalentSessions[seat] = session
      end
    else
      session.talents = talents
    end
    return session
  end

  if type(session) == "table" and session.explicit == true and session.closed ~= true then
    if session.openedInCall == true and session.awaitingScreen == true then
      return nil, "talent_screen_not_ready"
    end
    if session.talents == nil or session.talents == talents then
      session.talents = talents
      return session
    end
  end

  return nil
end

function Game:HandleTalentInvest(seat, msg)
  if type(msg) ~= "table" or msg.t ~= "E_TALENT_INVEST" then
    return nil, "invalid E_TALENT_INVEST"
  end
  local g = type(rom) == "table" and rom.game or nil
  if type(g) ~= "table" then
    return recordInteractDispatch(self, seat, msg.col, "talent_invest", nil, "no_game")
  end
  local col, row, payGold = msg.col, msg.row, msg.payGold == true
  -- Capture local screen owner BEFORE runInSeat swaps CurrentRun.Hero to `seat`.
  local localScreenOwnerSeat = currentSeatForScreenHook(self, g)

  local function execute()
    pruneStaleRoomProgressionState(self, g)
    syncScreenOrderFromGame(self, g)
    local run = type(g.CurrentRun) == "table" and g.CurrentRun or nil
    local curRoomInst, room, curMapState = currentRoomContext(self, g)
    local hero = (type(self.SeatHero) == "function" and self:SeatHero(seat)) or (run and run.Hero) or nil
    if type(hero) ~= "table" then
      return nil, "no_seat_hero"
    end
    local activeScreen = type(g.ActiveScreens) == "table" and type(g.ActiveScreens.TalentScreen) == "table"
      and g.ActiveScreens.TalentScreen or nil
    local topTalentScreen, topTalentClosing = findTopmostBlockingTalentScreenForSeat(
      self, g, seat, curRoomInst, room, curMapState, activeScreen, localScreenOwnerSeat
    )
    if topTalentClosing == true then
      return nil, "no_talent_points:talent_close_in_flight"
    end
    if topTalentScreen ~= nil then
      if topTalentScreen.ReadOnly == true then
        return nil, "talent_screen_readonly"
      end
      if topTalentScreen._h2tTryCloseActive == true and not payGold then
        return nil, "no_talent_points:talent_close_in_flight"
      end
    end
    local seatOpenScreen = topTalentScreen
      or (type(self.openTalentScreens) == "table" and self.openTalentScreens[seat] or nil)
    if seatOpenScreen ~= nil and not isTalentScreenLive(seatOpenScreen, curRoomInst, room, curMapState) then
      if type(self.openTalentScreens) == "table" and self.openTalentScreens[seat] == seatOpenScreen then
        self.openTalentScreens[seat] = nil
      end
      seatOpenScreen = nil
    end
    if activeScreen and activeScreen.ReadOnly == true and seatOpenScreen == nil then
      return nil, "talent_screen_readonly"
    end
    local talents = type(hero.SlottedSpell) == "table" and type(hero.SlottedSpell.Talents) == "table"
      and hero.SlottedSpell.Talents or nil
    if type(talents) ~= "table" then
      return nil, "no_slotted_spell_talents"
    end
    local node = type(talents[col]) == "table" and talents[col][row] or nil
    if type(node) ~= "table" then
      return nil, "invalid_talent_node"
    end
    if node.Invested == true or node.QueuedInvested == true then
      return nil, "talent_already_invested"
    end

    -- Prerequisite check (TalentScreenLogic.lua:304-321).
    local hasPrereqs = true
    if type(node.LinkFrom) == "table" and next(node.LinkFrom) ~= nil then
      hasPrereqs = false
      for _, preIdx in pairs(node.LinkFrom) do
        local preNode = type(talents[col - 1]) == "table" and talents[col - 1][preIdx] or nil
        if type(preNode) == "table" and (preNode.Invested == true or preNode.QueuedInvested == true) then
          hasPrereqs = true
          break
        end
      end
    end
    if not hasPrereqs and type(node.LinkTo) == "table" and node.Bidirectional then
      for _, nextIdx in pairs(node.LinkTo) do
        local nextNode = type(talents[col + 1]) == "table" and talents[col + 1][nextIdx] or nil
        if type(nextNode) == "table" and (nextNode.Invested == true or nextNode.QueuedInvested == true) then
          hasPrereqs = true
          break
        end
      end
    end
    if not hasPrereqs then
      return nil, "talent_prereq_unmet"
    end

    local hasNodeTrait = type(node.Name) == "string" and node.Name ~= ""
    local canLevelExisting = hasNodeTrait
      and type(g.HeroHasTrait) == "function" and g.HeroHasTrait(node.Name)
      and type(g.GetHeroTrait) == "function" and type(g.IncreaseTraitLevel) == "function"

    local session, sessionErr = resolveTalentSession(
      self, g, room, seat, talents, localScreenOwnerSeat, topTalentScreen, topTalentClosing, payGold
    )
    if sessionErr then
      return nil, sessionErr
    end

    local goldCost, pts, useBaseChoice = nil, 0, false
    if payGold then
      goldCost = tonumber(node.GoldCost) or tonumber(node.Cost)
        or (type(g.TalentScreenData) == "table" and tonumber(g.TalentScreenData.ExtraTalentPointCost))
        or 50
      if resourceAmountOf(g, "Money") < goldCost then
        return nil, "insufficient_Money"
      end
    else
      pts = (run and tonumber(run.NumTalentPoints)) or tonumber(hero.NumTalentPoints) or 0
      if pts <= 0 then
        if session and session.baseAvailable == true then
          useBaseChoice = true
        else
          return nil, "no_talent_points"
        end
      end
    end

    if hasNodeTrait and not canLevelExisting and type(g.AddTraitToHero) ~= "function" then
      return nil, "missing_add_trait_to_hero"
    end

    if payGold then
      spendResources(g, { Money = goldCost }, node.Name or "TalentInvest")
    elseif not useBaseChoice then
      if run and type(run.NumTalentPoints) == "number" then
        run.NumTalentPoints = run.NumTalentPoints - 1
      else
        hero.NumTalentPoints = pts - 1
      end
    else
      session.baseAvailable = false
      session.consumed = true
      if type(session.source) == "table" and session.sourceIsScreen == true then
        if session.source.perSeat == true then
          session.source._h2tBaseConsumedBy = session.source._h2tBaseConsumedBy or {}
          session.source._h2tBaseConsumedBy[seat] = true
        else
          session.source._h2tBaseConsumed = true
        end
      end
    end

    node.Invested = true
    if run then
      run.InvestedTalentPoints = (tonumber(run.InvestedTalentPoints) or 0) + 1
    end
    if hasNodeTrait then
      applyTalentTraitGrant(g, hero, node)
    end
    if type(g.UpdateTalentPointInvestedCache) == "function" then
      g.UpdateTalentPointInvestedCache()
    end

    local targetScreen = seatOpenScreen
    if targetScreen == nil and type(session) == "table" then
      targetScreen = (session.sourceIsScreen == true and type(session.source) == "table" and session.source)
        or (activeScreen ~= nil and activeScreen == session.source and activeScreen)
        or nil
    end
    if targetScreen == nil and activeScreen ~= nil and activeScreen.ReadOnly ~= true then
      local owner = resolveTalentScreenOwner(self, activeScreen, seat, localScreenOwnerSeat)
      if owner == seat then
        targetScreen = activeScreen
      end
    end
    local remainingPts = (run and tonumber(run.NumTalentPoints)) or tonumber(hero.NumTalentPoints) or 0
    local treeComplete = isTalentTreeComplete(talents)
    local shouldClose = treeComplete or (not payGold and type(session) == "table" and useBaseChoice and remainingPts <= 0)
    if shouldClose then
      if type(session) == "table" then
        session.baseAvailable = false
        session.consumed = true
      end
      if type(targetScreen) == "table" and targetScreen.perSeat ~= true then
        targetScreen.AllInvested = true
        if type(session) == "table" then
          session.closed = true
          session.openedInCall = false
          if self.seatTalentSessions and self.seatTalentSessions[seat] == session then
            self.seatTalentSessions[seat] = nil
          end
        end
        closeConsumedTalentScreen(self, g, targetScreen, true)
        if targetScreen.ReadOnly ~= true then
          unlockRoomExitsIfReady(self, g, run, room)
        end
      elseif treeComplete and type(session) == "table" then
        session.closed = true
        session.openedInCall = false
        if self.seatTalentSessions and self.seatTalentSessions[seat] == session then
          self.seatTalentSessions[seat] = nil
        end
      end
    elseif type(targetScreen) == "table" and targetScreen.ReadOnly ~= true and targetScreen.Closing ~= true then
      refreshOpenTalentScreen(g, targetScreen, talents, payGold)
    end
    return ("talent:%s@%d_%d"):format(tostring(node.Name or "node"), col, row)
  end

  local res, why = runInSeat(self, seat, execute)
  return recordInteractDispatch(self, seat, col, "talent_invest", res, why)
end

return Part
