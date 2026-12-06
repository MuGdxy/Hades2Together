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

local SeatUse = import("hack/seat_use.lua")

local Part = { methods = {} }
local Game = Part.methods

local currentLoad = SeatUse.currentLoad
local runInSeat = SeatUse.runInSeat
local recordInteractDispatch = SeatUse.recordInteractDispatch
local deepCopyTable = SeatUse.deepCopyTable
local resourceAmountOf = SeatUse.resourceAmountOf
local spendResources = SeatUse.spendResources

local function appendFallbackTrait(hero, entry)
  hero.Traits = hero.Traits or {}
  hero.Traits[#hero.Traits + 1] = entry
  hero.TraitDictionary = hero.TraitDictionary or {}
  hero.TraitDictionary[entry.Name] = hero.TraitDictionary[entry.Name] or {}
  hero.TraitDictionary[entry.Name][#hero.TraitDictionary[entry.Name] + 1] = entry
end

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

local function closeConsumedSpellScreen(g, screen, forceDetach)
  if type(screen) ~= "table" then return end
  screen._h2tSpellOfferConsumed = true
  screen.Closing = true
  if type(g) ~= "table" then return end
  local hasCloseApi = type(g.OnScreenCloseStarted) == "function"
    or type(g.CloseScreen) == "function"
    or type(g.OnScreenCloseFinished) == "function"
  if screen._h2tSpellScreenClosed ~= true then
    screen._h2tSpellScreenClosed = true
    if type(g.OnScreenCloseStarted) == "function" then
      g.OnScreenCloseStarted(screen)
    end
    if type(g.CloseScreen) == "function" and type(g.GetAllIds) == "function" and type(screen.Components) == "table" then
      local ids = g.GetAllIds(screen.Components)
      if ids ~= nil then
        g.CloseScreen(ids, 0.25)
      end
    end
    if forceDetach == true or hasCloseApi then
      detachSpellScreen(g, screen)
    end
    if type(g.OnScreenCloseFinished) == "function" then
      g.OnScreenCloseFinished(screen)
    end
    if type(g.notifyExistingWaiters) == "function" and type(g.UIData) == "table" and g.UIData.SpellMenuId ~= nil then
      g.notifyExistingWaiters(g.UIData.SpellMenuId)
    end
  elseif forceDetach == true then
    detachSpellScreen(g, screen)
  end
end

-- ---- Retail Screen Hooks ---------------------------------------------------

function Game:SeatUseCreateSpellButtons(nextFn, screen, ...)
  local r1, r2, r3 = nextFn(screen, ...)
  local g = type(rom) == "table" and rom.game or nil
  if type(screen) == "table" then
    local opts = extractSpellOptionsFromScreen(screen)
    if opts and #opts > 0 then
      local seat = currentSeatForScreenHook(self, g)
      if seat then
        if screen.perSeat ~= true then
          screen._h2tSpellOfferSeat = seat
        end
        local load = g and currentLoad(self, g) or nil
        self:OpenSpellOffer(seat, opts, {
          roomInst = load and load.id or nil,
          room = (load and load.room) or (g and type(g.CurrentRun) == "table" and g.CurrentRun.CurrentRoom) or nil,
          source = screen,
          sourceIsScreen = (type(g) == "table" and type(g.ActiveScreens) == "table" and g.ActiveScreens.SpellScreen == screen) or false,
        })
      end
    end
  end
  return r1, r2, r3
end

function Game:SeatUseAcceptAndCloseSpellScreen(nextFn, screen, button, ...)
  if type(screen) == "table" and screen._h2tSpellOfferConsumed == true then
    local g = type(rom) == "table" and rom.game or nil
    closeConsumedSpellScreen(g, screen, true)
    self:CloseSpellOffer(nil, screen)
    return
  end
  if type(screen) == "table" then
    screen._h2tSpellOfferConsumed = true
    self:CloseSpellOffer(nil, screen)
  end
  local r1, r2, r3 = nextFn(screen, button, ...)
  if type(screen) == "table" then
    screen._h2tSpellOfferConsumed = true
    screen.Closing = true
    self:CloseSpellOffer(nil, screen)
  end
  return r1, r2, r3
end

function Game:SeatUseOpenTalentScreen(nextFn, args, spellItem, ...)
  local g = type(rom) == "table" and rom.game or nil
  local seat = currentSeatForScreenHook(self, g)
  local isReadOnly = type(args) == "table" and args.ReadOnly == true
  local openedSession = nil
  if seat and not isReadOnly then
    local addPts = (type(spellItem) == "table" and tonumber(spellItem.AddTalentPoints)) or 1
    local load = g and currentLoad(self, g) or nil
    openedSession = self:OpenTalentOffer(seat, addPts, {
      alreadyAddedExtra = true,
      roomInst = load and load.id or nil,
      room = (load and load.room) or (g and type(g.CurrentRun) == "table" and g.CurrentRun.CurrentRoom) or nil,
      source = spellItem,
      openedInCall = true,
    })
  end
  -- Cleanup + rethrow: clear openedInCall and close the session if retail throws.
  local okCall, r1, r2, r3 = pcall(nextFn, args, spellItem, ...)
  if type(openedSession) == "table" then
    openedSession.openedInCall = false
  end
  if not okCall then
    if seat and type(openedSession) == "table" then
      self:CloseTalentOffer(seat)
    end
    error(r1, 0)
  end
  if seat and not isReadOnly and type(openedSession) == "table" then
    local liveScreen = (type(g) == "table" and type(g.ActiveScreens) == "table"
      and type(g.ActiveScreens.TalentScreen) == "table") and g.ActiveScreens.TalentScreen or nil
    local stillCurrent = self.seatTalentSessions and self.seatTalentSessions[seat] == openedSession
    if stillCurrent and not openedSession.closed and liveScreen
      and liveScreen.ReadOnly ~= true and liveScreen.Closing ~= true then
      openedSession.source = liveScreen
      openedSession.sourceIsScreen = true
      if liveScreen.perSeat ~= true then
        liveScreen._h2tTalentSessionSeat = seat
      end
    elseif stillCurrent then
      self:CloseTalentOffer(seat)
    else
      openedSession.baseAvailable = false
      openedSession.consumed = true
      openedSession.closed = true
    end
  end
  return r1, r2, r3
end

function Game:SeatUseOnScreenClose(nextFn, screen, ...)
  local r1, r2, r3 = nextFn(screen, ...)
  if type(screen) == "table" then
    if screen.Name == "SpellScreen" then
      self:CloseSpellOffer(nil, screen)
    elseif screen.Name == "TalentScreen" then
      self:CloseTalentOffer(nil, screen)
    end
  end
  return r1, r2, r3
end

function Game:SeatProgressionHooks()
  return {
    { "CreateSpellButtons", function(nextFn, ...) return self:SeatUseCreateSpellButtons(nextFn, ...) end },
    { "AcceptAndCloseSpellScreen", function(nextFn, ...) return self:SeatUseAcceptAndCloseSpellScreen(nextFn, ...) end },
    { "OpenTalentScreen", function(nextFn, ...) return self:SeatUseOpenTalentScreen(nextFn, ...) end },
    { "OnScreenCloseStarted", function(nextFn, ...) return self:SeatUseOnScreenClose(nextFn, ...) end },
    { "OnScreenCloseFinished", function(nextFn, ...) return self:SeatUseOnScreenClose(nextFn, ...) end },
  }
end

-- ---- Selene Spell Offers ---------------------------------------------------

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
  local load = g and currentLoad(self, g) or nil
  local run = g and type(g.CurrentRun) == "table" and g.CurrentRun or nil
  self.seatSpellOffers = self.seatSpellOffers or {}
  local offer = {
    seat = seat,
    options = ordered,
    consumed = false,
    roomInst = (type(meta) == "table" and meta.roomInst) or (load and load.id) or nil,
    room = (type(meta) == "table" and meta.room) or (load and load.room) or (run and run.CurrentRoom) or nil,
    source = type(meta) == "table" and meta.source or nil,
    sourceIsScreen = type(meta) == "table" and meta.sourceIsScreen == true or false,
  }
  if type(offer.source) == "table" and offer.source.perSeat ~= true then
    offer.source._h2tSpellOfferSeat = seat
  end
  self.seatSpellOffers[seat] = offer
  return offer
end

function Game:CloseSpellOffer(seat, sourceScreen)
  if type(self.seatSpellOffers) ~= "table" then return end
  local function closeEntry(s, offer)
    if type(offer) == "table" and (sourceScreen == nil or offer.source == sourceScreen) then
      offer.consumed = true
      self.seatSpellOffers[s] = nil
    end
  end
  if seat ~= nil then
    closeEntry(seat, self.seatSpellOffers[seat])
    return
  end
  for s, offer in pairs(self.seatSpellOffers) do
    closeEntry(s, offer)
  end
end

local function isOfferValidForSeat(offer, seat, curRoomInst, curRoom, activeSpellScreen)
  if type(offer) ~= "table" or offer.consumed == true then return false end
  if offer.seat ~= nil and offer.seat ~= seat then return false end
  if offer.roomInst ~= nil and curRoomInst ~= nil and offer.roomInst ~= curRoomInst then return false end
  if offer.room ~= nil and curRoom ~= nil and offer.room ~= curRoom then return false end
  if offer.sourceIsScreen == true and activeSpellScreen ~= offer.source then return false end
  if type(offer.source) == "table" and (offer.source.Closing == true or offer.source._h2tSpellOfferConsumed == true) then
    return false
  end
  return type(offer.options) == "table" and #offer.options > 0
end

local function resolveSpellScreenOwner(self, activeSpellScreen, seat, localScreenOwnerSeat)
  local screenSeat = activeSpellScreen._h2tSpellOfferSeat or activeSpellScreen.seat or activeSpellScreen.Seat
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
    local run = type(g.CurrentRun) == "table" and g.CurrentRun or nil
    local room = run and type(run.CurrentRoom) == "table" and run.CurrentRoom or nil
    local load = currentLoad(self, g)
    local curRoomInst = load and load.id or nil
    local hero = (type(self.SeatHero) == "function" and self:SeatHero(seat)) or (run and run.Hero) or nil
    if type(hero) ~= "table" then
      return nil, "no_seat_hero"
    end

    local activeSpellScreen = (type(g.ActiveScreens) == "table" and type(g.ActiveScreens.SpellScreen) == "table" and g.ActiveScreens.SpellScreen)
      or (type(g.ScreenAnchors) == "table" and type(g.ScreenAnchors.SpellScreen) == "table" and g.ScreenAnchors.SpellScreen)
      or nil

    local offer = type(self.seatSpellOffers) == "table" and self.seatSpellOffers[seat] or nil
    if offer ~= nil and not isOfferValidForSeat(offer, seat, curRoomInst, room, activeSpellScreen) then
      if type(offer) == "table" then offer.consumed = true end
      self.seatSpellOffers[seat] = nil
      offer = nil
    end

    if not offer and activeSpellScreen then
      local screenSeat = resolveSpellScreenOwner(self, activeSpellScreen, seat, localScreenOwnerSeat)
      local screenConsumed = (activeSpellScreen._h2tSpellOfferConsumed == true)
        or (type(activeSpellScreen._h2tSpellOfferConsumedBy) == "table" and activeSpellScreen._h2tSpellOfferConsumedBy[seat] == true)
      if not screenConsumed and (screenSeat == nil or screenSeat == seat) then
        local screenOpts = extractSpellOptionsFromScreen(activeSpellScreen)
        if screenOpts and #screenOpts > 0 then
          offer = self:OpenSpellOffer(seat, screenOpts, {
            roomInst = curRoomInst,
            room = room,
            source = activeSpellScreen,
            sourceIsScreen = true,
          })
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

    if type(g.AddTraitToHero) == "function" then
      g.AddTraitToHero({ TraitName = traitName, SkipNewTraitHighlight = true })
    else
      appendFallbackTrait(hero, { Name = traitName, IsSpell = true })
    end

    local slotted = deepCopyTable(baseSpellData)
    slotted.Name = slotted.Name or spellName
    slotted.TraitName = slotted.TraitName or traitName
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
          closeConsumedSpellScreen(g, offer.source, false)
        end
      end
    end
    if self.seatSpellOffers then
      self.seatSpellOffers[seat] = nil
    end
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
    self.seatTalentSessions = self.seatTalentSessions or {}
    local session = {
      seat = seat,
      talents = talents,
      baseAvailable = true,
      consumed = false,
      closed = false,
      explicit = true,
      openedInCall = type(opts) == "table" and opts.openedInCall == true or false,
      roomInst = (type(opts) == "table" and opts.roomInst) or (load and load.id) or nil,
      room = (type(opts) == "table" and opts.room) or (load and load.room) or room,
      source = type(opts) == "table" and opts.source or nil,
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
    if sourceScreen == nil or sess.source == sourceScreen or sess.openedInCall == true then
      return true
    end
    if type(sourceScreen) == "table" then
      if sourceScreen._h2tTalentSessionSeat == s then return true end
      if sess.source ~= nil and (sourceScreen.Source == sess.source or sourceScreen.SpellItem == sess.source) then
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

local function resolveTalentSession(self, g, room, seat, talents)
  local activeScreen = type(g.ActiveScreens) == "table" and type(g.ActiveScreens.TalentScreen) == "table"
    and g.ActiveScreens.TalentScreen or nil
  if activeScreen and activeScreen.ReadOnly == true then
    return nil, "talent_screen_readonly"
  end

  local load = currentLoad(self, g)
  local curRoomInst = load and load.id or nil

  self.seatTalentSessions = self.seatTalentSessions or {}
  local session = self.seatTalentSessions[seat]
  if type(session) == "table" then
    local stale = session.closed == true
      or (session.roomInst ~= nil and curRoomInst ~= nil and session.roomInst ~= curRoomInst)
      or (session.room ~= nil and room ~= nil and session.room ~= room)
      or (type(session.source) == "table" and session.source.Closing == true)
      or (session.sourceIsScreen == true and activeScreen ~= session.source)
    if stale then
      session.baseAvailable = false
      session.closed = true
      self.seatTalentSessions[seat] = nil
      session = nil
    end
  end

  if activeScreen and activeScreen.ReadOnly ~= true and activeScreen.Closing ~= true then
    local screenSeat = activeScreen._h2tTalentSessionSeat or activeScreen.seat or activeScreen.Seat
    if screenSeat == nil or screenSeat == seat then
      local screenConsumed = (activeScreen._h2tBaseConsumed == true)
        or (type(activeScreen._h2tBaseConsumedBy) == "table" and activeScreen._h2tBaseConsumedBy[seat] == true)
      if not session or session.source ~= activeScreen then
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
      else
        session.talents = talents
      end
      return session
    end
  end

  if type(session) == "table" and session.explicit == true and session.closed ~= true
    and (session.talents == nil or session.talents == talents) then
    session.talents = talents
    return session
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

  local function execute()
    local run = type(g.CurrentRun) == "table" and g.CurrentRun or nil
    local room = run and type(run.CurrentRoom) == "table" and run.CurrentRoom or nil
    local hero = (type(self.SeatHero) == "function" and self:SeatHero(seat)) or (run and run.Hero) or nil
    if type(hero) ~= "table" then
      return nil, "no_seat_hero"
    end
    local activeScreen = type(g.ActiveScreens) == "table" and type(g.ActiveScreens.TalentScreen) == "table"
      and g.ActiveScreens.TalentScreen or nil
    if activeScreen and activeScreen.ReadOnly == true then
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
    if node.Invested == true then
      return nil, "talent_already_invested"
    end

    -- Prerequisite check (TalentScreenLogic.lua:304-321).
    local hasPrereqs = true
    if type(node.LinkFrom) == "table" and next(node.LinkFrom) ~= nil then
      hasPrereqs = false
      for _, preIdx in pairs(node.LinkFrom) do
        local preNode = type(talents[col - 1]) == "table" and talents[col - 1][preIdx] or nil
        if type(preNode) == "table" and preNode.Invested == true then
          hasPrereqs = true
          break
        end
      end
    end
    if not hasPrereqs and type(node.LinkTo) == "table" and node.Bidirectional then
      for _, nextIdx in pairs(node.LinkTo) do
        local nextNode = type(talents[col + 1]) == "table" and talents[col + 1][nextIdx] or nil
        if type(nextNode) == "table" and nextNode.Invested == true then
          hasPrereqs = true
          break
        end
      end
    end
    if not hasPrereqs then
      return nil, "talent_prereq_unmet"
    end

    if payGold then
      local goldCost = tonumber(node.GoldCost) or tonumber(node.Cost)
        or (type(g.TalentScreenData) == "table" and tonumber(g.TalentScreenData.ExtraTalentPointCost))
        or 50
      if resourceAmountOf(g, "Money") < goldCost then
        return nil, "insufficient_Money"
      end
      spendResources(g, { Money = goldCost }, node.Name or "TalentInvest")
    else
      local session, sessionErr = resolveTalentSession(self, g, room, seat, talents)
      if sessionErr then
        return nil, sessionErr
      end
      local pts = (run and tonumber(run.NumTalentPoints)) or tonumber(hero.NumTalentPoints) or 0
      if pts > 0 then
        if run and type(run.NumTalentPoints) == "number" then
          run.NumTalentPoints = run.NumTalentPoints - 1
        else
          hero.NumTalentPoints = pts - 1
        end
      elseif session and session.baseAvailable == true then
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
      else
        return nil, "no_talent_points"
      end
    end

    node.Invested = true
    if run then
      run.InvestedTalentPoints = (tonumber(run.InvestedTalentPoints) or 0) + 1
    end
    if type(node.Name) == "string" and node.Name ~= "" then
      local baseTrait = type(g.TraitData) == "table" and g.TraitData[node.Name] or nil
      if type(baseTrait) == "table" and baseTrait.IsDuoBoon and type(hero.SlottedSpell) == "table" then
        hero.SlottedSpell.ObtainedDuoTalent = true
      end
      if type(g.HeroHasTrait) == "function" and g.HeroHasTrait(node.Name)
        and type(g.GetHeroTrait) == "function" and type(g.IncreaseTraitLevel) == "function" then
        g.IncreaseTraitLevel(g.GetHeroTrait(node.Name))
      elseif type(g.AddTraitToHero) == "function" then
        g.AddTraitToHero({ TraitName = node.Name, Rarity = node.Rarity, FromLoot = true })
      else
        appendFallbackTrait(hero, { Name = node.Name, Rarity = node.Rarity, IsTalent = true })
      end
    end
    if type(g.UpdateTalentPointInvestedCache) == "function" then
      g.UpdateTalentPointInvestedCache()
    end
    return ("talent:%s@%d_%d"):format(tostring(node.Name or "node"), col, row)
  end

  local res, why = runInSeat(self, seat, execute)
  return recordInteractDispatch(self, seat, col, "talent_invest", res, why)
end

return Part
