-- A seat's use of anything in the room (D047 P5, M0 G6; D037: the CLI `use`,
-- the seat window's Use press and a retail use all reach Game:SeatUse).
-- Part of the Game class (hack/game.lua). Authority only.
--
-- Retail has one player: the engine's use event runs the OnUsed handler
-- (InteractLogic.lua:303-353: RecordUse, OnUseEvents, OnUsedGameStateRequirements,
-- DisableOnUse, then CallFunctionName(usee.OnUsedFunctionName, usee, args,
-- user)) with CurrentRun.Hero as the user. Here a seat uses an object and the
-- same handler body runs as a retail task in that seat's context (D047-3: the
-- user is the subject of everything it starts, presentations included):
--
--   share     the room's tracked boon drop: the seat's own share
--             (hack/stock_reward.lua take; D001/D025/D049)
--   door      an offered exit door: starts or joins the exit vote (D039)
--   vote      a use that leaves the room or changes the night for everyone
--             (D061-1: the ship's wheel, the Crossroads run and room doors):
--             starts or joins the same vote; a go or timeout runs the
--             retail use as the initiator (hack/exit_door.lua)
--   share     (also) a hammer or pom room reward: the same per-seat share as a
--             boon (D062, D078: rolled and granted by retail in the seat's
--             context, chosen with `reward choose`; no retail menu opens on
--             the authority)
--   pickup    a non-loot room reward (D062: consumables): one per seat, each
--             granted by retail in that seat's context; the object stays until
--             every online seat took its own
--   loot      any other loot (shop, bonus): refused -- its retail use opens a
--             choice menu on the authority (D078: the authority shows nothing)
--   npc       an NPC (UseNPC): the dialogue's Game:UseNpc (hack/dialogue.lua:
--             its talk session, D066 gathering) around the same retail use
--   object    anything else with a retail use (bed, mirror, cage,
--             EndRunBoon, cauldron ...): once, in the user's context
--
-- While a seat's use runs a retail presentation that freezes "the player"
-- (FreezePlayerUnit / an input block), every seat is frozen: its input is
-- neutral (Game:SeatInputBlock reason "cutscene", hack/input_route.lua), so the
-- others hold still and watch the initiator's presentation (D047-3).

local MpApi = import("gameplay/mp_api.lua")
local SeatContext = import("hack/seat_context.lua")
local Session = import("protocol/session.lua")
local StockBoon = import("hack/stock_boon.lua")
local Shares = import("gameplay/shares.lua")
local Util = import("hack/game_util.lua")
local AuthSink = import("hack/auth_sink.lua")
local stockId = Util.stockId

local Part = { methods = {} }
local Game = Part.methods

-- Reach of a Use press when the object names no InteractDistance (200, the
-- common value in ObstacleData.lua).
Part.USE_REACH = 200

-- Uses that leave the room or start the night for everyone (D061-1): the
-- ship's wheel (OnUseEvents UseShipWheel*, PresentationBiomeO.lua:880-940),
-- the Crossroads run door and room doors (UseEscapeDoor, DeathAreaSwitchRoom).
Part.VOTE_EVENTS = { UseShipWheelForward = true, UseShipWheelLeft = true, UseShipWheelRight = true }
Part.VOTE_FUNCTIONS = { UseEscapeDoor = true, DeathAreaSwitchRoom = true, UseDreamRunDoor = true }

local function isVote(object)
  if Part.VOTE_FUNCTIONS[object.OnUsedFunctionName] then return true end
  for _, event in ipairs(type(object.OnUseEvents) == "table" and object.OnUseEvents or {}) do
    if type(event) == "table" and Part.VOTE_EVENTS[event.FunctionName] then return true end
  end
  return false
end

local function hasUse(object)
  return type(object) == "table" and (type(object.OnUsedFunctionName) == "string" or type(object.OnUseEvents) == "table")
end

local function costly(object)
  for _, amount in pairs(type(object.ResourceCosts) == "table" and object.ResourceCosts or {}) do
    if type(amount) == "number" and amount > 0 then return true end
  end
  return false
end

local function currentLoad(self, g)
  local run = g.CurrentRun
  return run and run.CurrentRoom and self:LoadedRoom(run.CurrentRoom)
end

-- What `object` is to a seat's use (see the header), or nil.
function Game:UseKind(object, load)
  local g = rom.game
  local map = g.MapState or {}
  local id = object.ObjectId
  -- The room reward's loot or a registered loot share (lead 1B: a challenge switch's pom).
  if load and StockBoon.offerOf(g, load, id) then return "share" end
  if type(map.OfferedExitDoors) == "table" and map.OfferedExitDoors[id] == object then return "door" end
  if isVote(object) then return "vote" end
  if object.OnUsedFunctionName == "UseNPC" then return "npc" end
  local loot = type(g.LootObjects) == "table" and g.LootObjects[id] == object
  local required = type(map.RoomRequiredObjects) == "table" and map.RoomRequiredObjects[id] == object
  local record = load and Shares.find(load, id)
  if loot or object.OnUsedFunctionName == "UseLoot" then return "loot" end
  if (record and record.share == "pickup") or (required and object.OnUsedFunctionName == "UseConsumableItem" and not costly(object)) then
    return "pickup"
  end
  return "object"
end

-- Every object of this room a seat could use now: retail world objects
-- (MapState.ActiveObstacles), loot (LootObjects) and NPCs (ActiveEnemies)
-- with a retail use, useable by the engine; offered exit doors.
function Game:UseCandidates(load)
  local g = rom.game
  local rows, seen = {}, {}
  local function consider(id, object)
    if seen[id] or not stockId(id) or not hasUse(object) or object.ObjectId ~= id then return end
    if object.IsDead and object.UnuseableWhenDead then return end
    if g.IdExists({ Id = id }) ~= true then return end
    seen[id] = true
    local kind = self:UseKind(object, load)
    if kind == "door" and not self:ExitDoorCheck(id) then return end
    if kind == "vote" and not self:VoteTargetCheck(id) then return end
    if kind ~= "share" and kind ~= "door" and g.IsUseable({ Id = id }) ~= true then return end
    rows[#rows + 1] = { id = id, object = object, name = object.Name, kind = kind }
  end
  local map = g.MapState or {}
  for id, object in pairs(type(map.ActiveObstacles) == "table" and map.ActiveObstacles or {}) do consider(id, object) end
  for id, object in pairs(type(g.LootObjects) == "table" and g.LootObjects or {}) do consider(id, object) end
  for id, object in pairs(type(g.ActiveEnemies) == "table" and g.ActiveEnemies or {}) do
    if object.OnUsedFunctionName == "UseNPC" then consider(id, object) end
  end
  for id, door in pairs(type(map.OfferedExitDoors) == "table" and map.OfferedExitDoors or {}) do consider(id, door) end
  table.sort(rows, function(a, b) return a.id < b.id end)
  return rows
end

local function reachOf(object)
  return object.InteractDistance or (type(object.NextInteractLines) == "table" and object.NextInteractLines.InteractDistance)
    or Part.USE_REACH
end

-- The one "in reach" test (a Use press, D066 gathering): the seat's hero is
-- within the object's retail interaction distance. Returns in-reach, the
-- distance and the reach (nil distance: no location).
function Game:SeatInUseReach(seat, object)
  local hero = self:SeatHero(seat)
  if type(hero) ~= "table" or not hero.ObjectId or type(object) ~= "table" or not object.ObjectId then return false end
  local x, y = self:location(hero.ObjectId)
  local ox, oy = self:location(object.ObjectId)
  local reach = reachOf(object)
  if not x or not ox then return false, nil, reach end
  local distance = math.sqrt((ox - x) ^ 2 + (oy - y) ^ 2)
  return distance <= reach, distance, reach
end

-- The seat's target: `target` an object id or a retail name (the closest of
-- that name, reach not checked), or nil: the closest useable thing in reach
-- (a Use press). filter(row): only candidates it accepts (an NPC use).
function Game:UseTarget(seat, target, load, filter)
  local hero = self:SeatHero(seat)
  if type(hero) ~= "table" or not hero.ObjectId then return nil, "seat " .. tostring(seat) .. " has no hero here" end
  local x, y = self:location(hero.ObjectId)
  if not x then return nil, "seat hero has no location" end
  local best, bestDistance, named
  for _, row in ipairs(self:UseCandidates(load)) do
    if (target == nil or target == row.id or target == row.name) and (filter == nil or filter(row)) then
      named = row
      local ox, oy = self:location(row.id)
      local distance = ox and math.sqrt((ox - x) ^ 2 + (oy - y) ^ 2) or math.huge
      if (target ~= nil or distance <= reachOf(row.object)) and (not bestDistance or distance < bestDistance) then
        best, bestDistance = row, distance
      end
    end
  end
  if best then
    best.distance = bestDistance
    return best
  end
  if target == nil then return nil, "nothing to use in reach" end
  return nil, named and "not useable" or ("no useable " .. tostring(target) .. " in this room")
end

-- The retail OnUsed handler body (InteractLogic.lua:303-353) for `usee` with
-- `user` (the seat's hero) as the engine passes it; runs inside a retail task.
local function stockUse(g, usee, user, done, prelude)
  local ok, err = pcall(function()
    if prelude then prelude() end
    if usee.UnuseableWhenDead and usee.IsDead then return end
    if not usee.ManualRecordUse and usee.ObjectId ~= nil then g.RecordUse(usee.ObjectId, usee.Name) end
    if g.SessionMapState and g.SessionMapState.SprintActive and g.SessionMapState.WaitUntilAutoSprintInput then
      g.EndAutoSprint({ Halt = true, EndWeapon = true })
    end
    g.RunEventsGeneric(usee.OnUseEvents, usee)
    if usee.OnUsedGameStateRequirements == nil or g.IsGameStateEligible(usee, usee.OnUsedGameStateRequirements) then
      if usee.DisableOnUse then g.UseableOff({ Id = usee.ObjectId }) end
      if usee.UseSound ~= nil then g.PlaySound({ Name = usee.UseSound, Id = usee.ObjectId }) end
      if usee.ShakeSelf ~= nil then g.Shake({ Id = usee.ObjectId, Distance = 2, Speed = 300, Duration = 0.15 }) end
      if usee.OnUsedVoiceLines ~= nil then g.thread(g.PlayVoiceLines, usee.OnUsedVoiceLines, true) end
      if usee.OnUsedGlobalVoiceLines ~= nil and g.GlobalVoiceLines then
        g.thread(g.PlayVoiceLines, g.GlobalVoiceLines[usee.OnUsedGlobalVoiceLines], true)
      end
      if usee.OnUsedFunctionName ~= nil then
        g.CallFunctionName(usee.OnUsedFunctionName, usee, usee.OnUsedFunctionArgs, user)
      end
      if usee.NotifyName ~= nil then g.notifyExistingWaiters(usee.NotifyName) end
    elseif usee.OnUsedFailedPresentation ~= nil then
      g.CallFunctionName(usee.OnUsedFailedPresentation, usee, usee.OnUsedFailedPresentationArgs, user)
    end
  end)
  if done then done(ok, err) end
  if not ok then error(err, 0) end
end
Part.stockUse = stockUse

-- The retail use of `object` by `seat` as a retail task in the seat's
-- context (started inside the seat's scope, the task keeps that context).
-- The task is tracked (Game:CutsceneBlock, the use rows) until it returns.
-- `prelude` (optional) runs first in the same task (an NPC's per-seat lines).
-- `afterDone` (optional) runs right after `stockUse` finishes (even on error).
function Game:RunStockUse(seat, object, kind, usee, prelude, afterDone)
  local g = rom.game
  local hero = self:SeatHero(seat)
  local run = g.CurrentRun
  local s = self:SeatContext()
  local P = s and s.personal
  -- In the Crossroads local mode the authority's personal tables are parked and
  -- there is no per-seat combat hero: ThreadInSeatContext lifts park into
  -- `seat`'s partition and uses CurrentRun.Hero as the engine's user (D068/D089).
  local parked = P ~= nil and (P.parked == true or P.parkSuspended == true)
  local user = parked and (type(run) == "table" and type(run.Hero) == "table" and run.Hero or nil)
    or (type(hero) == "table" and hero or nil)
  if type(user) ~= "table" or type(run) ~= "table" then return nil, "no run or seat hero" end
  if type(g.thread) ~= "function" or type(g.CallFunctionName) ~= "function" then return nil, "retail thread unavailable" end
  local st = self:UseState()
  st.serial = st.serial + 1
  local task = { serial = st.serial, seat = seat, name = object.Name, id = object.ObjectId, kind = kind, running = true,
    started = self:UseClock() }
  st.tasks[#st.tasks + 1] = task
  while #st.tasks > 8 do table.remove(st.tasks, 1) end
  local function done(ok, err)
    task.running, task.ok, task.ended = false, ok, self:UseClock()
    if not ok then task.error = tostring(err):gsub("%s+", " "):sub(1, 160) end
    if afterDone then afterDone(ok, err) end
  end
  local ok = AuthSink.threadWithSeat(self, seat, stockUse, g, usee or object, user, done, prelude)
  if not ok then return nil, "seat context unavailable" end
  return task
end

function Game:UseState()
  self.useState = self.useState or { serial = 0, tasks = {}, requests = {}, protected = {}, intercepted = 0 }
  if not self.useState.protected then self.useState.protected = {} end
  return self.useState
end

-- B14: shared consumable lifecycle interception. While a non-last seat's
-- UseConsumableItem runs on a shared pickup, its ObjectId is protected so
-- retail Destroy / UseableOff are suppressed and ActiveObstacles /
-- RewardsToRestore are restored once the use ends; the last seat clears
-- protection so retail retires the real object cleanly.
local function protectPickup(self, g, object)
  local st = self:UseState()
  local id = object.ObjectId
  local map = g.MapState
  local enc = g.CurrentRun and g.CurrentRun.CurrentRoom and g.CurrentRun.CurrentRoom.Encounter
  local entry = st.protected[id]
  if not entry then
    entry = {
      object = object,
      active = 0,
      hadObstacle = type(map) == "table" and type(map.ActiveObstacles) == "table" and map.ActiveObstacles[id] == object,
      restoreMap = type(enc) == "table" and type(enc.RewardsToRestore) == "table" and enc.RewardsToRestore or nil,
      restoreVal = type(enc) == "table" and type(enc.RewardsToRestore) == "table" and enc.RewardsToRestore[id] or nil,
    }
    st.protected[id] = entry
  end
  entry.active = entry.active + 1
  return entry
end

local function restoreProtectedEntry(g, id, entry)
  local map = type(g) == "table" and g.MapState
  if entry.hadObstacle and type(map) == "table" and type(map.ActiveObstacles) == "table" then
    map.ActiveObstacles[id] = entry.object
  end
  if entry.restoreVal ~= nil and type(entry.restoreMap) == "table" then
    entry.restoreMap[id] = entry.restoreVal
  end
end

local function releasePickupProtection(self, g, id)
  local st = self:UseState()
  local entry = st.protected[id]
  if not entry then return end
  restoreProtectedEntry(g, id, entry)
  entry.active = entry.active - 1
  if entry.active <= 0 then
    st.protected[id] = nil
  end
end

local function clearPickupProtection(self, id)
  local st = self.useState
  if st and st.protected then st.protected[id] = nil end
end

local function filterProtected(self, nextFn, args, restoreOnBlock, ...)
  local st = self.useState
  local prot = st and st.protected
  if not prot or next(prot) == nil or type(args) ~= "table" then
    return nextFn(args, ...)
  end
  local g = rom and rom.game
  if type(args.Ids) == "table" then
    local kept, blocked = {}, false
    for _, id in ipairs(args.Ids) do
      if prot[id] then
        blocked = true
        if restoreOnBlock then restoreProtectedEntry(g, id, prot[id]) end
      else
        kept[#kept + 1] = id
      end
    end
    if not blocked then return nextFn(args, ...) end
    st.intercepted = (st.intercepted or 0) + 1
    if #kept == 0 then return nil end
    local copy = {}
    for k, v in pairs(args) do copy[k] = v end
    copy.Ids = kept
    return nextFn(copy, ...)
  elseif args.Id ~= nil and prot[args.Id] then
    if restoreOnBlock then restoreProtectedEntry(g, args.Id, prot[args.Id]) end
    st.intercepted = (st.intercepted or 0) + 1
    return nil
  end
  return nextFn(args, ...)
end

function Game:SeatUseDestroy(nextFn, args, ...)
  -- Retail UseConsumableItem clears ActiveObstacles/RewardsToRestore right
  -- before calling Destroy and then yields on wait(0.2, "CheckRoomExitsReady");
  -- restoring immediately here keeps the pickup visible across that wait too.
  return filterProtected(self, nextFn, args, true, ...)
end

function Game:SeatUseUseableOff(nextFn, args, ...)
  return filterProtected(self, nextFn, args, false, ...)
end

local function extractSpellOptionsFromScreen(screen)
  if type(screen) ~= "table" or screen.Closing == true or screen._h2tSpellOfferConsumed == true then
    return nil
  end
  local comps = type(screen.Components) == "table" and screen.Components or nil
  if not comps then return nil end
  local function scanPrefix(prefix)
    local out = {}
    for i = 1, 8 do
      local btn = comps[prefix .. i]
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
  return scanPrefix("PurchaseButton") or scanPrefix("SpellButton")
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

local function closeConsumedSpellScreen(self, g, screen, forceDetach)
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
      pcall(g.OnScreenCloseStarted, screen)
    end
    if type(g.CloseScreen) == "function" then
      local ids = (type(g.GetAllIds) == "function" and type(screen.Components) == "table")
        and g.GetAllIds(screen.Components) or nil
      if ids ~= nil then
        pcall(g.CloseScreen, ids, 0.25)
      end
    end
    if forceDetach == true or hasCloseApi then
      if type(g.ActiveScreens) == "table" and g.ActiveScreens.SpellScreen == screen then
        g.ActiveScreens.SpellScreen = nil
      end
      if type(g.ScreenAnchors) == "table" and g.ScreenAnchors.SpellScreen == screen then
        g.ScreenAnchors.SpellScreen = nil
      end
    end
    if type(g.OnScreenCloseFinished) == "function" then
      pcall(g.OnScreenCloseFinished, screen)
    end
    if type(g.notifyExistingWaiters) == "function" and type(g.UIData) == "table" and g.UIData.SpellMenuId ~= nil then
      pcall(g.notifyExistingWaiters, g.UIData.SpellMenuId)
    end
  elseif forceDetach == true then
    if type(g.ActiveScreens) == "table" and g.ActiveScreens.SpellScreen == screen then
      g.ActiveScreens.SpellScreen = nil
    end
    if type(g.ScreenAnchors) == "table" and g.ScreenAnchors.SpellScreen == screen then
      g.ScreenAnchors.SpellScreen = nil
    end
  end
end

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
    closeConsumedSpellScreen(self, g, screen, true)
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
    else
      if stillCurrent then
        self:CloseTalentOffer(seat)
      else
        openedSession.baseAvailable = false
        openedSession.consumed = true
        openedSession.closed = true
      end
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

function Game:SeatUseHooks()
  return {
    { "Destroy", function(nextFn, ...) return self:SeatUseDestroy(nextFn, ...) end },
    { "UseableOff", function(nextFn, ...) return self:SeatUseUseableOff(nextFn, ...) end },
    { "CreateSpellButtons", function(nextFn, ...) return self:SeatUseCreateSpellButtons(nextFn, ...) end },
    { "AcceptAndCloseSpellScreen", function(nextFn, ...) return self:SeatUseAcceptAndCloseSpellScreen(nextFn, ...) end },
    { "OpenTalentScreen", function(nextFn, ...) return self:SeatUseOpenTalentScreen(nextFn, ...) end },
    { "OnScreenCloseStarted", function(nextFn, ...) return self:SeatUseOnScreenClose(nextFn, ...) end },
    { "OnScreenCloseFinished", function(nextFn, ...) return self:SeatUseOnScreenClose(nextFn, ...) end },
  }
end

function Game:UseClock()
  return self.roomSyncClock and self.roomSyncClock() or os.clock()
end

-- Online seats with a hero here (the seats a pickup waits for).
function Game:UseSeats()
  local seats = {}
  for seat, slot in pairs(self.session and self.session.slots or {}) do
    if Session.slotOnline(slot) and self:SeatHero(seat) then seats[#seats + 1] = seat end
  end
  table.sort(seats)
  return seats
end

-- The encounter whose reward `object` is: the room's encounter when retail
-- SpawnRoomReward placed it on a reward point (MapState.RewardPointsUsed).
local function rewardEncounter(g, object)
  local room = g.CurrentRun and g.CurrentRun.CurrentRoom
  local map = g.MapState
  for _, id in pairs(type(map) == "table" and type(map.RewardPointsUsed) == "table" and map.RewardPointsUsed or {}) do
    if id == object.ObjectId then return room and room.Encounter end
  end
end

-- The share record of a consumable room reward (gameplay/shares.lua).
function Game:PickupRecord(load, object)
  return Shares.find(load, object.ObjectId)
    or Shares.new(load, "pickup", object, { id = object.ObjectId, encounter = rewardEncounter(rom.game, object) })
end

-- The room reward object leaves the world after its last share was taken by
-- a seat whose kind is not the object's: the removal of retail
-- UseConsumableItem (InteractLogic.lua:1110-1116).
local function retire(g, object)
  local map = g.MapState
  if type(g.UseableOff) == "function" then g.UseableOff({ Id = object.ObjectId }) end
  if type(map) == "table" then
    if type(map.RoomRequiredObjects) == "table" then map.RoomRequiredObjects[object.ObjectId] = nil end
    if type(map.ActiveObstacles) == "table" and map.ActiveObstacles[object.ObjectId] == object then
      map.ActiveObstacles[object.ObjectId] = nil
    end
  end
  local encounter = g.CurrentRun and g.CurrentRun.CurrentRoom and g.CurrentRun.CurrentRoom.Encounter
  if type(encounter) == "table" and type(encounter.RewardsToRestore) == "table" then
    encounter.RewardsToRestore[object.ObjectId] = nil
  end
  if type(g.Destroy) == "function" then g.Destroy({ Id = object.ObjectId }) end
end

-- B10 / B14: build the retail consumable `kind` bound to the real reward's
-- `objectId` by invoking retail CreateConsumableItem (InteractLogic.lua:819-914)
-- inside AuthSink.withSeat + AuthSink.runHeadless, sinking AttachLua / AddToGroup /
-- packages and preserving MapState.ActiveObstacles[objectId] so the real room
-- reward obstacle is never clobbered.
function Game:SeatKindItem(seat, kind, objectId)
  local g = rom.game
  local function build()
    local map = type(g.MapState) == "table" and g.MapState or nil
    local obstacles = map and type(map.ActiveObstacles) == "table" and map.ActiveObstacles or nil
    local prevObstacle = obstacles and obstacles[objectId] or nil
    local ok, item = pcall(AuthSink.runHeadless, g, {
      hooks = type(self.Hooks) == "function" and self:Hooks() or nil,
      skipWaits = true,
      extraSinks = {
        AddToGroup = true,
        LoadVoiceBanks = true,
        LoadPackages = true,
        UpdateCostText = true,
        DebugAssert = true,
      },
    }, g.CreateConsumableItem, objectId, kind, nil, { IgnoreSounds = true, RunProgressUpgradeEligible = true })
    if obstacles then obstacles[objectId] = prevObstacle end
    if not ok then error(item, 0) end
    if type(item) ~= "table" then return nil end
    item.IgnorePurchase = true
    item.PurchaseRequirements = nil
    item.ResourceCosts = nil
    item.ManualRecordUse = nil
    if type(g.ApplyConsumableItemResourceMultiplier) == "function" then
      g.ApplyConsumableItemResourceMultiplier(g.CurrentRun.CurrentRoom, item)
    end
    if item.ExtractValues ~= nil and type(g.ExtractValues) == "function" then
      g.ExtractValues(g.CurrentRun.Hero, item, item)
    end
    return item
  end
  return AuthSink.withSeat(self, seat, build)
end

-- lead 1B / B14: `seat`'s share of a room reward is another kind than the
-- object (record.kinds, hack/reward_kinds.lua: e.g. consolation prize). The
-- seat runs retail UseConsumableItem on a pure consumable data table referencing
-- the real object's ObjectId (no BlankObstacle stand-in); Destroy/UseableOff
-- interception keeps the real object alive until no online seat waits for it
-- (or `after(record)` retires a loot share).
function Game:UseOwnKind(seat, record, object, after)
  local g = rom.game
  if Shares.taken(record, seat) then return nil, "already-taken seat=" .. seat end
  local hero = self:SeatHero(seat)
  if not hero or hero.IsDead or self:SeatIsDown(seat) then return nil, "hero is down" end
  if g.AreScreensActive() then return nil, "a retail screen is open" end
  local kind = Shares.kind(record, seat)
  if kind == Shares.NONE then return nil, "seat " .. seat .. " has no share of this reward" end
  local built, item = pcall(self.SeatKindItem, self, seat, kind, object.ObjectId)
  if not built or type(item) ~= "table" then
    return nil, "no retail consumable " .. tostring(kind) .. (built and "" or (": " .. tostring(item)))
  end
  local map = g.MapState
  local waiting = Shares.waiting(record, self:UseSeats(), seat)
  local last = (not after) and (#waiting == 0)
  local required = record.firstClaim == nil and type(map) == "table" and type(map.RoomRequiredObjects) == "table"
    and map.RoomRequiredObjects[object.ObjectId] or nil
  if required then map.RoomRequiredObjects[object.ObjectId] = nil end
  Shares.claim(record, seat, kind)
  local id = object.ObjectId
  local afterDone
  if last then
    clearPickupProtection(self, id)
  else
    protectPickup(self, g, object)
    afterDone = function() releasePickupProtection(self, g, id) end
  end
  local task, why = self:RunStockUse(seat, object, "pickup", item, nil, afterDone)
  if not task then
    if not last then releasePickupProtection(self, g, id) end
    Shares.unclaim(record, seat)
    if required then map.RoomRequiredObjects[object.ObjectId] = required end
    return nil, why
  end
  if after then
    if #waiting == 0 then clearPickupProtection(self, id) end
    after(record)
  elseif last and g.IdExists({ Id = id }) == true then
    retire(g, object)
  end
  return ("own kind=%s object=%s seat=%d waiting=%s"):format(tostring(kind), tostring(object.Name), seat,
    #waiting > 0 and table.concat(waiting, ",") or "none")
end

-- D062 / B14: `seat` takes its own copy of a consumable room reward
-- (UseConsumableItem). Retail runs directly on the real reward object in the
-- seat's context (no BlankObstacle stand-in). For seats before the last,
-- Destroy / UseableOff are intercepted via SeatUseHooks and ActiveObstacles /
-- RewardsToRestore are preserved while RoomRequiredObjects is released on the
-- first claim so exits unlock; the last seat clears protection so retail
-- disables and destroys the object cleanly. A seat whose share is another kind
-- (lead 1B) takes its own (Game:UseOwnKind).
function Game:UsePickup(seat, row, load)
  local g = rom.game
  local object = row.object
  -- The reward's share record (gameplay/shares.lua).
  local record = self:PickupRecord(load, object)
  if Shares.taken(record, seat) then return nil, "already-taken seat=" .. seat end
  if Shares.otherKind(record, seat) then
    local result, why = self:UseOwnKind(seat, record, object)
    if not result then return nil, why end
    return ("pickup name=%s handler=%s %s"):format(tostring(object.Name), tostring(object.OnUsedFunctionName), result)
  end
  local hero = self:SeatHero(seat)
  if not hero or hero.IsDead or self:SeatIsDown(seat) then return nil, "hero is down" end
  if g.AreScreensActive() then return nil, "a retail screen is open" end
  local waiting = Shares.waiting(record, self:UseSeats(), seat)
  local last = #waiting == 0
  local first = record.firstClaim == nil
  local map = g.MapState
  local id = object.ObjectId
  local required = first and type(map) == "table" and type(map.RoomRequiredObjects) == "table"
    and map.RoomRequiredObjects[id] or nil
  local afterDone
  if last then
    clearPickupProtection(self, id)
  else
    protectPickup(self, g, object)
    if required then map.RoomRequiredObjects[id] = nil end
    afterDone = function() releasePickupProtection(self, g, id) end
  end
  Shares.claim(record, seat, object.Name)
  local task, why = self:RunStockUse(seat, object, "pickup", object, nil, afterDone)
  if not task then
    if not last then releasePickupProtection(self, g, id) end
    Shares.unclaim(record, seat)
    if required then map.RoomRequiredObjects[id] = required end
    return nil, why
  end
  return ("pickup name=%s handler=%s seat=%d %s waiting=%s"):format(tostring(object.Name),
    tostring(object.OnUsedFunctionName), seat, last and "last" or "kept",
    #waiting > 0 and table.concat(waiting, ",") or "none")
end

-- Lookup a world object by id across obstacles, doors, loot, and enemies.
local function findWorldObject(g, id)
  if type(g) ~= "table" or id == nil then return nil end
  local map = type(g.MapState) == "table" and g.MapState or nil
  if map then
    if type(map.ActiveObstacles) == "table" and map.ActiveObstacles[id] then return map.ActiveObstacles[id] end
    if type(map.OfferedExitDoors) == "table" and map.OfferedExitDoors[id] then return map.OfferedExitDoors[id] end
  end
  if type(g.LootObjects) == "table" and g.LootObjects[id] then return g.LootObjects[id] end
  if type(g.ActiveEnemies) == "table" and g.ActiveEnemies[id] then return g.ActiveEnemies[id] end
  return nil
end

local function canActInSeat(self, seat)
  local okAct, can = pcall(AuthSink.canAct, self, seat)
  return okAct and can == true
end

local function recordInteractDispatch(self, seat, target, kind, result, why)
  local st = self:UseState()
  st.requests[seat] = {
    target = tostring(target or "press"),
    id = type(target) == "number" and target or nil,
    kind = kind,
    result = result,
    why = not result and why or nil,
    at = self:UseClock(),
    n = ((st.requests[seat] and st.requests[seat].n) or 0) + 1,
  }
  return result, why
end

-- D137 W7-B (Astra Major #4): Expose authoritative boon reroll on Game mixin
-- (invoked by Server:step for E_BOON_CHOOSE(reroll=true) and HandleInteract).
function Game:RerollBoon(seat, offerOp)
  local StockReward = import("hack/stock_reward.lua")
  return StockReward.reroll(self, type(rom) == "table" and rom.game or nil, seat, offerOp)
end

-- D137 v0.2.0 (Astra #5): Dispatch validated E_INTERACT semantically by kind
-- (`use`/`gift`/`reroll`/`sell`/`buy`/`garden_plant`/`harvest_start`/`special`)
-- to its real retail entry point without folding gift/reroll/sell/buy into SeatUse!
function Game:HandleInteract(seat, msg)
  if type(msg) ~= "table" or msg.t ~= "E_INTERACT" then
    return nil, "invalid E_INTERACT"
  end
  local g = type(rom) == "table" and rom.game or nil
  local target = msg.targetObjectId
  local kind = msg.interactKind or msg.kind or "use"

  if kind == "gift" then
    local resource = msg.itemName or "GiftPoints"
    local amount = msg.amount or 1
    if type(self.TeamGift) == "function" then
      local s = type(self.SeatContext) == "function" and self:SeatContext() or nil
      if s and SeatContext.active(s) and s.personal and s.personal.attached then
        local res, why = self:TeamGift(seat, target, resource, amount)
        return recordInteractDispatch(self, seat, target, "gift", res and ("gift:" .. tostring(res.result or "given")) or nil, why)
      end
    end
    local targetObj = findWorldObject(g, target)
    if type(g) == "table" and type(g.GiveGift) == "function" and targetObj then
      if canActInSeat(self, seat) then
        AuthSink.withSeat(self, seat, g.GiveGift, targetObj, resource, amount)
      else
        g.GiveGift(targetObj, resource, amount)
      end
      return recordInteractDispatch(self, seat, target, "gift", "gift:" .. tostring(resource))
    end
    return recordInteractDispatch(self, seat, target, "gift", nil, "gift unavailable")
  end

  if kind == "reroll" then
    local targetObj = findWorldObject(g, target)
    if type(self.RerollBoon) == "function" then
      local res, why = self:RerollBoon(seat, target)
      if res then return recordInteractDispatch(self, seat, target, "reroll", "reroll:boon") end
      if why == "no_rerolls" or why == "reroll_blocked" then
        return recordInteractDispatch(self, seat, target, "reroll", nil, why)
      end
    end
    if type(g) == "table" then
      local hero = type(self.SeatHero) == "function" and self:SeatHero(seat) or nil
      local runFn = function()
        if type(g.AttemptReroll) == "function" then
          g.AttemptReroll(g.CurrentRun, targetObj)
          return "reroll:attempt"
        end
        if type(targetObj) == "table" and type(targetObj.RerollFunctionName) == "string"
          and type(g.CallFunctionName) == "function" then
          g.CallFunctionName(targetObj.RerollFunctionName, targetObj, targetObj.RerollFunctionArgs, hero)
          return "reroll:" .. targetObj.RerollFunctionName
        end
        if type(g.RerollBoonLoot) == "function" and targetObj then
          g.RerollBoonLoot(targetObj)
          return "reroll:loot"
        end
        return nil
      end
      local res = canActInSeat(self, seat) and AuthSink.withSeat(self, seat, runFn) or runFn()
      if res then
        return recordInteractDispatch(self, seat, target, "reroll", res)
      end
    end
    return recordInteractDispatch(self, seat, target, "reroll", nil, "reroll unavailable")
  end

  if kind == "buy" then
    local itemName = msg.itemName
    if type(self.WorldBuy) == "function" and type(itemName) == "string" and itemName ~= "" then
      local res, why = self:WorldBuy("start", seat, itemName)
      return recordInteractDispatch(self, seat, target, "buy", res and ("buy:" .. itemName) or nil, why)
    end
    local targetObj = findWorldObject(g, target)
    if type(g) == "table" then
      local runFn = function()
        if type(g.PurchaseConsumableItem) == "function" and targetObj then
          g.PurchaseConsumableItem(g.CurrentRun, targetObj)
          return "buy:consumable"
        elseif type(g.UseStoreItem) == "function" and targetObj then
          g.UseStoreItem(targetObj)
          return "buy:store"
        end
        return nil
      end
      local res = canActInSeat(self, seat) and AuthSink.withSeat(self, seat, runFn) or runFn()
      if res then return recordInteractDispatch(self, seat, target, "buy", res) end
    end
    return recordInteractDispatch(self, seat, target, "buy", nil, "buy unavailable")
  end

  if kind == "sell" then
    local targetObj = findWorldObject(g, target)
    if type(g) == "table" then
      local runFn = function()
        if type(g.SellTrait) == "function" and msg.itemName then
          g.SellTrait(g.CurrentRun, msg.itemName)
          return "sell:" .. tostring(msg.itemName)
        elseif type(g.HandleSellChoice) == "function" then
          g.HandleSellChoice(g.CurrentRun, targetObj, msg.itemName)
          return "sell:choice"
        end
        return nil
      end
      local res = canActInSeat(self, seat) and AuthSink.withSeat(self, seat, runFn) or runFn()
      if res then return recordInteractDispatch(self, seat, target, "sell", res) end
    end
    return recordInteractDispatch(self, seat, target, "sell", nil, "sell unavailable")
  end

  if kind == "garden_plant" then
    if type(self.HubClaim) == "function" and target and msg.itemName then
      local res, why = self:HubClaim(seat, { kind = "plant", target = target, arg = msg.itemName, multi = msg.multiMode }, self:UseClock())
      return recordInteractDispatch(self, seat, target, "garden_plant", res and "garden_plant:claim" or nil, why)
    end
    if type(g) == "table" and type(g.GardenPlantSeed) == "function" then
      local targetObj = findWorldObject(g, target)
      local runFn = function() g.GardenPlantSeed(targetObj, msg.itemName) end
      if canActInSeat(self, seat) then AuthSink.withSeat(self, seat, runFn) else runFn() end
      return recordInteractDispatch(self, seat, target, "garden_plant", "garden_plant:retail")
    end
    return self:SeatUse(seat, target)
  end

  -- "use" / "special" / "harvest_start"
  return self:SeatUse(seat, target)
end

local function resolveShopItem(g, room, shopKind, slotIdx)
  if type(room) == "table" and type(room.Store) == "table" then
    if type(room.Store.StoreOptions) == "table" and room.Store.StoreOptions[slotIdx] ~= nil then
      return room.Store.StoreOptions[slotIdx], room.Store.StoreOptions, slotIdx
    end
    if type(room.Store.SpawnedStoreItems) == "table" and room.Store.SpawnedStoreItems[slotIdx] ~= nil then
      return room.Store.SpawnedStoreItems[slotIdx], room.Store.SpawnedStoreItems, slotIdx
    end
  end
  if shopKind == "world" and type(g) == "table" and type(g.MapState) == "table" and type(g.MapState.ActiveObstacles) == "table" then
    local items = {}
    for id, obj in pairs(g.MapState.ActiveObstacles) do
      if type(obj) == "table" and (obj.OnUsedFunctionName == "UseStoreItem" or obj.OnUsedFunctionName == "PurchaseConsumableItem" or (obj.ResourceCosts ~= nil and obj.Purchased ~= true)) then
        items[#items + 1] = { id = id, obj = obj }
      end
    end
    table.sort(items, function(a, b) return a.id < b.id end)
    if items[slotIdx] then
      return items[slotIdx].obj, nil, nil
    end
  end
  return nil, nil, nil
end

local function shopCostsOf(item)
  if type(item) ~= "table" then return nil end
  if type(item.ResourceCosts) == "table" then return item.ResourceCosts end
  if type(item.Cost) == "number" and item.Cost > 0 then
    return { Money = item.Cost }
  end
  return nil
end

local function resourceAmountOf(g, resName)
  if type(g) ~= "table" then return 0 end
  if type(g.GetResourceAmount) == "function" then
    local ok, val = pcall(g.GetResourceAmount, resName)
    if ok and type(val) == "number" then return val end
  end
  if type(g.GameState) == "table" and type(g.GameState.Resources) == "table" then
    return tonumber(g.GameState.Resources[resName]) or 0
  end
  return 0
end

local function spendShopCosts(g, costs, sourceName)
  if type(costs) ~= "table" then return true end
  if type(g.SpendResources) == "function" then
    g.SpendResources(costs, sourceName or "ShopOp", { SkipQuestStatusCheck = true })
    return true
  end
  if type(g.SpendResource) == "function" then
    for resName, amount in pairs(costs) do
      if type(amount) == "number" and amount > 0 then
        g.SpendResource(resName, amount, sourceName or "ShopOp", { SkipQuestStatusCheck = true })
      end
    end
    return true
  end
  if type(g.GameState) == "table" then
    g.GameState.Resources = g.GameState.Resources or {}
    for resName, amount in pairs(costs) do
      if type(amount) == "number" and amount > 0 then
        g.GameState.Resources[resName] = math.max(0, (tonumber(g.GameState.Resources[resName]) or 0) - amount)
      end
    end
    return true
  end
  return false
end

local function addResourceAmount(g, resName, amount, sourceName)
  local amt = tonumber(amount) or 0
  if amt <= 0 or type(resName) ~= "string" or resName == "" then return false end
  if type(g.AddResource) == "function" then
    g.AddResource(resName, amt, sourceName or "AuthorityOp")
    return true
  end
  if type(g.GameState) == "table" then
    g.GameState.Resources = g.GameState.Resources or {}
    g.GameState.Resources[resName] = (tonumber(g.GameState.Resources[resName]) or 0) + amt
    return true
  end
  return false
end

local function canAffordCosts(g, costs)
  if type(costs) ~= "table" then return true, nil end
  for resName, amount in pairs(costs) do
    if type(amount) == "number" and amount > 0 and resourceAmountOf(g, resName) < amount then
      return false, "insufficient_" .. tostring(resName)
    end
  end
  return true, nil
end

local function deliverShopItem(self, g, run, seat, item)
  if type(g.PurchaseConsumableItem) == "function" and item.ObjectId ~= nil then
    g.PurchaseConsumableItem(run, item)
  elseif type(g.UseStoreItem) == "function" and item.ObjectId ~= nil then
    g.UseStoreItem(item)
  elseif item.Type == "Trait" and type(g.AddTraitToHero) == "function" then
    g.AddTraitToHero({ TraitName = item.Name })
  elseif type(g.AddConsumableItem) == "function" then
    g.AddConsumableItem(run, item)
  elseif type(item.AddResources) == "table" and type(g.AddResources) == "function" then
    g.AddResources(item.AddResources, item.Name or "ShopOp")
  else
    local hero = (type(self.SeatHero) == "function" and self:SeatHero(seat)) or (run and run.Hero) or nil
    if type(hero) == "table" then
      if item.Type == "Trait" and type(item.Name) == "string" then
        hero.Traits = hero.Traits or {}
        hero.Traits[#hero.Traits + 1] = { Name = item.Name }
      end
      if type(item.HealAmount) == "number" and item.HealAmount > 0 and type(hero.Health) == "number" then
        local maxHp = type(hero.MaxHealth) == "number" and hero.MaxHealth or (hero.Health + item.HealAmount)
        hero.Health = math.min(maxHp, hero.Health + item.HealAmount)
      end
    end
    if type(item.AddResources) == "table" and type(g.GameState) == "table" then
      g.GameState.Resources = g.GameState.Resources or {}
      for rName, rAmt in pairs(item.AddResources) do
        g.GameState.Resources[rName] = (tonumber(g.GameState.Resources[rName]) or 0) + (tonumber(rAmt) or 0)
      end
    end
  end
end

local function deepCopyTable(value, seen)
  if type(value) ~= "table" then return value end
  seen = seen or {}
  if seen[value] then return seen[value] end
  local out = {}
  seen[value] = out
  for k, v in pairs(value) do
    out[deepCopyTable(k, seen)] = deepCopyTable(v, seen)
  end
  return out
end

-- D137 W7-B (Astra Major #8): Deep-copy and normalize a Hermes surface-shop delivery item
-- per retail SurfaceShopLogic.lua:478-490 & StoreLogic.lua:624-674 so delivered items spawn
-- with 0 cost and PendingShopItem=true (never re-listed as full-price SpawnedStoreItems).
local function normalizeSurfaceDeliveryItem(item)
  local copy = deepCopyTable(item)
  if type(copy) ~= "table" then return copy end
  copy.Cost = 0
  copy.ResourceCosts = { Money = 0 }
  copy.CostOverride = 0
  copy.PendingShopItem = true
  copy.Purchased = nil
  copy.PendingDelivery = nil
  copy.BoughtFromShop = nil
  if type(copy.Args) == "table" then
    copy.Args.Cost = 0
    copy.Args.ResourceCosts = { Money = 0 }
    copy.Args.CostOverride = 0
    copy.Args.PendingShopItem = true
    copy.Args.BoughtFromShop = nil
  end
  return copy
end

local function isWorldSpawnableSurfaceItem(item)
  if type(item) ~= "table" then return false end
  return item.Name == "WeaponUpgradeDrop"
    or item.Name == "ShopHermesUpgrade"
    or item.Type == "Consumable"
    or item.Type == "Boon"
end

local function removePendingDeliveryTrait(g, hero, trait)
  if not trait then return end
  if type(g.RemoveTraitData) == "function" then
    pcall(g.RemoveTraitData, hero, trait, { SkipExpire = true })
    return
  end
  if type(hero) == "table" and type(hero.TraitDictionary) == "table"
    and type(hero.TraitDictionary.StorePendingDeliveryItem) == "table" then
    local list = hero.TraitDictionary.StorePendingDeliveryItem
    for k, v in pairs(list) do
      if v == trait then
        if type(k) == "number" then
          table.remove(list, k)
        else
          list[k] = nil
        end
        break
      end
    end
  end
  if type(hero) == "table" and type(hero.Traits) == "table" then
    for i = #hero.Traits, 1, -1 do
      if hero.Traits[i] == trait then
        table.remove(hero.Traits, i)
        break
      end
    end
  end
end

local function collapseArray(g, tbl)
  if type(g.CollapseTable) == "function" then
    local okC, res = pcall(g.CollapseTable, tbl)
    if okC and type(res) == "table" then return res end
  end
  local keys, out = {}, {}
  for k in pairs(tbl) do
    if type(k) == "number" then keys[#keys + 1] = k end
  end
  table.sort(keys)
  for i = 1, #keys do
    out[#out + 1] = tbl[keys[i]]
  end
  return out
end

-- D137 W5-A/W6-A (Astra Major #8, #3, #4): Execute validated & deduplicated E_SHOP_OP
-- (`buy` | `speedup` | `sell` | `reroll`) in the seat's context with real resource
-- deduction/credit, Hermes surface-shop speedup delivery, and crash-free headless reroll.
function Game:HandleShopOp(seat, msg, adjRes)
  if type(msg) ~= "table" or msg.t ~= "E_SHOP_OP" then
    return nil, "invalid E_SHOP_OP"
  end
  local g = type(rom) == "table" and rom.game or nil
  if type(g) ~= "table" then
    return recordInteractDispatch(self, seat, msg.slotIdx, "shop:" .. tostring(msg.op), nil, "no_game")
  end
  local op = msg.op
  local shopKind = msg.shopKind
  local slotIdx = msg.slotIdx

  local function execute()
    local run = type(g.CurrentRun) == "table" and g.CurrentRun or nil
    local room = run and type(run.CurrentRoom) == "table" and run.CurrentRoom or nil

    if op == "buy" then
      local item, container, containerKey = resolveShopItem(g, room, shopKind, slotIdx)
      if type(item) ~= "table" or item.Purchased == true then
        return nil, "shop_slot_empty"
      end
      local costs = shopCostsOf(item)
      local canAfford, affordErr = canAffordCosts(g, costs)
      if not canAfford then
        return nil, affordErr
      end
      spendShopCosts(g, costs, item.Name or "ShopOp")

      -- Hermes Shrine (SurfaceShopLogic.lua:346, 366-369, 477-495): delayed surface items
      -- remain in StoreOptions with Purchased=true until delivered or rushed via `speedup`.
      local isDelayedSurface = (shopKind == "surface")
        and (type(item.SpeedUpResourceCosts) == "table" or (type(item.RoomDelay) == "number" and item.RoomDelay > 0))
      if isDelayedSurface then
        item.Purchased = true
        item.PendingDelivery = true
        if run then
          run.SurfaceShopPurchases = (run.SurfaceShopPurchases or 0) + 1
        end
        if type(g.GameState) == "table" then
          g.GameState.SurfaceShopPurchases = (g.GameState.SurfaceShopPurchases or 0) + 1
        end
        if type(g.TraitData) == "table" and type(g.TraitData.StorePendingDeliveryItem) == "table"
          and type(g.AddTraitToHero) == "function" then
          local shopTrait = deepCopyTable(g.TraitData.StorePendingDeliveryItem)
          shopTrait.RemainingUses = item.RoomDelay
          shopTrait.ShopItemName = item.Name
          shopTrait.AcquiredDepth = run and run.RunDepthCache or nil
          shopTrait.OnExpire = { SpawnShopItem = normalizeSurfaceDeliveryItem(item) }
          if item.Name == "SpellDrop" and run then
            run.PendingSpellDrop = true
          end
          pcall(g.AddTraitToHero, { TraitData = shopTrait, SkipUIUpdate = true })
        end
        return "shop:buy:" .. tostring(item.Name or slotIdx)
      end

      deliverShopItem(self, g, run, seat, item)
      item.Purchased = true
      if container ~= nil and containerKey ~= nil then
        container[containerKey] = nil
      end
      if room and type(containerKey) == "number" then
        room.IndexesPurchased = room.IndexesPurchased or {}
        room.IndexesPurchased[#room.IndexesPurchased + 1] = containerKey
      end
      if run then
        run.WellPurchases = (run.WellPurchases or 0) + 1
      end
      return "shop:buy:" .. tostring(item.Name or slotIdx)
    end

    -- D137 W6-A (Astra Major #4): Surface shop delivery rush (SurfaceShopLogic.lua:317-369, 521-547).
    if op == "speedup" then
      if shopKind ~= "surface" then
        return nil, "speedup_requires_surface_shop"
      end
      local item, container, containerKey = resolveShopItem(g, room, shopKind, slotIdx)
      if type(item) ~= "table" then
        return nil, "shop_slot_empty"
      end
      if item.Purchased ~= true then
        return nil, "not_purchased"
      end
      if item.Delivered == true or item.SpeedUpCompleted == true then
        return nil, "already_delivered"
      end
      local costs = type(item.SpeedUpResourceCosts) == "table" and item.SpeedUpResourceCosts
        or (type(item.SpeedUpCost) == "number" and item.SpeedUpCost > 0 and { Money = item.SpeedUpCost })
        or nil
      local canAfford, affordErr = canAffordCosts(g, costs)
      if not canAfford then
        return nil, affordErr
      end

      local hero = (type(self.SeatHero) == "function" and self:SeatHero(seat)) or (run and run.Hero) or nil
      local matchedTrait = nil
      if type(hero) == "table" and type(hero.TraitDictionary) == "table"
        and type(hero.TraitDictionary.StorePendingDeliveryItem) == "table" then
        for _, trait in pairs(hero.TraitDictionary.StorePendingDeliveryItem) do
          if type(trait) == "table" and trait.ShopItemName == item.Name then
            matchedTrait = trait
            break
          end
        end
      end

      local rawSpawnItem = (matchedTrait and type(matchedTrait.OnExpire) == "table" and type(matchedTrait.OnExpire.SpawnShopItem) == "table")
        and matchedTrait.OnExpire.SpawnShopItem
        or item
      local spawnPayload = normalizeSurfaceDeliveryItem(rawSpawnItem)
      local useWorldSpawn = (type(g.SpawnStoreItemInWorld) == "function")
        and (isWorldSpawnableSurfaceItem(spawnPayload) or type(spawnPayload.AddResources) ~= "table")

      if useWorldSpawn then
        local spawnPointId = type(g.SelectSurfaceItemSpawnPoint) == "function" and g.SelectSurfaceItemSpawnPoint() or nil
        local okSpawn, spawnedItem = pcall(g.SpawnStoreItemInWorld, spawnPayload, spawnPointId)
        if not okSpawn or spawnedItem == nil then
          return nil, "surface_delivery_spawn_failed"
        end
        if type(spawnedItem) == "table" then
          spawnedItem.BlockBoughtTextLines = true
        end
        spendShopCosts(g, costs, item.Name or "SurfaceShopSpeedUp")
        if matchedTrait then
          removePendingDeliveryTrait(g, hero, matchedTrait)
        end
      else
        spendShopCosts(g, costs, item.Name or "SurfaceShopSpeedUp")
        deliverShopItem(self, g, run, seat, item)
        if matchedTrait then
          removePendingDeliveryTrait(g, hero, matchedTrait)
        end
      end

      item.Delivered = true
      item.SpeedUpCompleted = true
      item.PendingDelivery = false
      if container ~= nil and containerKey ~= nil then
        container[containerKey] = nil
      end
      if run then
        run.SurfaceShopPurchases = (run.SurfaceShopPurchases or 0) + 1
      end
      if type(g.GameState) == "table" then
        g.GameState.SurfaceShopPurchases = (g.GameState.SurfaceShopPurchases or 0) + 1
      end
      return "shop:speedup:" .. tostring(item.Name or slotIdx)
    end

    if op == "sell" then
      local sellOpts = room and type(room.SellOptions) == "table" and room.SellOptions or nil
      local sellData = sellOpts and sellOpts[slotIdx] or nil
      if type(sellData) ~= "table" then
        return nil, "sell_slot_empty"
      end
      local traitName = sellData.Name or sellData.UpgradeName
      local sellValue = tonumber(sellData.Value) or 0
      if type(g.RemoveWeaponTrait) == "function" and traitName then
        g.RemoveWeaponTrait(traitName, { Silent = true })
      elseif type(g.RemoveTrait) == "function" and run and run.Hero and traitName then
        g.RemoveTrait(run.Hero, traitName)
      elseif type(g.SellTrait) == "function" and traitName then
        g.SellTrait(run, traitName)
      else
        local hero = (type(self.SeatHero) == "function" and self:SeatHero(seat)) or (run and run.Hero) or nil
        if type(hero) == "table" and type(hero.Traits) == "table" and traitName then
          for i = #hero.Traits, 1, -1 do
            local tr = hero.Traits[i]
            if (type(tr) == "table" and tr.Name == traitName) or tr == traitName then
              table.remove(hero.Traits, i)
              break
            end
          end
        end
      end
      if sellValue > 0 then
        addResourceAmount(g, "Money", sellValue, "TraitSell")
      end
      sellOpts[slotIdx] = nil
      room.TraitsSold = (room.TraitsSold or 0) + 1
      return "shop:sell:" .. tostring(traitName or slotIdx)
    end

    -- D137 W6-A (Astra Blocker #3): Headless retail store reroll (StoreLogic.lua:261-278).
    -- NEVER passes nil `screen` into retail `RerollStore` / `DestroyStoreButtons`, and
    -- ONLY decrements `NumRerolls` AFTER the new inventory commits cleanly.
    if op == "reroll" then
      if run and type(run.NumRerolls) == "number" and run.NumRerolls <= 0 then
        return nil, "no_rerolls"
      end
      if shopKind == "sell" and type(g.GenerateSellTraitShop) == "function" and room then
        local prevSell = room.SellOptions
        local okSell, errSell = pcall(function()
          room.SellOptions = nil
          g.GenerateSellTraitShop(room, {})
        end)
        if not okSell then
          room.SellOptions = prevSell
          return nil, "sell_reroll_failed:" .. tostring(errSell)
        end
        if run and type(run.NumRerolls) == "number" then run.NumRerolls = run.NumRerolls - 1 end
        return "shop:reroll:sell"
      end

      -- Preferred headless path matching retail StoreLogic.lua:262-276 without UI widgets.
      if room and type(room.Store) == "table"
        and (type(g.FillInShopOptions) == "function" or type(g.GetRerollStoreItems) == "function") then
        local curOpts = room.Store.StoreOptions
        if type(curOpts) ~= "table" or next(curOpts) == nil then
          return nil, "shop_empty"
        end
        local exclusionNames = nil
        if type(g.GetRandomValue) == "function" then
          local okRand, picked = pcall(g.GetRandomValue, curOpts)
          if okRand and type(picked) == "table" and type(picked.Name) == "string" then
            exclusionNames = { picked.Name }
          end
        end
        if not exclusionNames then
          for _, opt in pairs(curOpts) do
            if type(opt) == "table" and type(opt.Name) == "string" then
              exclusionNames = { opt.Name }
              break
            end
          end
        end
        local storeData = nil
        if type(g.StoreData) == "table" then
          storeData = (shopKind == "surface") and (g.StoreData.SurfaceShop or g.StoreData.WorldShop) or g.StoreData.RoomShop
        end
        storeData = storeData or room.Store
        local okFill, res
        if type(g.FillInShopOptions) == "function" then
          okFill, res = pcall(g.FillInShopOptions, {
            StoreData = storeData,
            RoomName = room.Name,
            ExclusionNames = exclusionNames,
          })
        else
          okFill, res = pcall(g.GetRerollStoreItems, {
            StoreData = storeData,
            RoomName = room.Name,
            ExclusionNames = exclusionNames,
          })
        end
        local newOptions = nil
        if okFill and type(res) == "table" then
          if type(res.StoreOptions) == "table" then
            newOptions = res.StoreOptions
          elseif next(res) ~= nil then
            newOptions = res
          end
        end
        if not okFill or type(newOptions) ~= "table" or next(newOptions) == nil then
          return nil, "shop_reroll_failed"
        end
        if type(room.IndexesPurchased) == "table" and next(room.IndexesPurchased) ~= nil then
          for _, idx in pairs(room.IndexesPurchased) do
            newOptions[idx] = nil
          end
          newOptions = collapseArray(g, newOptions)
        end
        room.Store.StoreOptions = newOptions
        if run and type(run.NumRerolls) == "number" then run.NumRerolls = run.NumRerolls - 1 end
        return "shop:reroll:headless"
      end

      -- Fallback when FillInShopOptions is absent (e.g. lightweight test mocks or custom RerollStore):
      -- NEVER pass nil screen; guard with pcall and commit NumRerolls strictly on success!
      if type(g.RerollStore) == "function" then
        local headlessScreen = { Name = "Store", Components = {} }
        local okReroll, errReroll = pcall(g.RerollStore, headlessScreen, { Data = room and room.Store or nil })
        if not okReroll then
          return nil, "shop_reroll_failed:" .. tostring(errReroll)
        end
        if run and type(run.NumRerolls) == "number" then run.NumRerolls = run.NumRerolls - 1 end
        return "shop:reroll:store"
      elseif type(g.AttemptReroll) == "function" then
        local okAtt, errAtt = pcall(g.AttemptReroll, run, room and room.Store or room)
        if not okAtt then
          return nil, "shop_reroll_failed:" .. tostring(errAtt)
        end
        return "shop:reroll:attempt"
      end
      return nil, "shop_reroll_unavailable"
    end

    return nil, "unsupported_shop_op:" .. tostring(op)
  end

  local res, why
  if canActInSeat(self, seat) then
    res, why = AuthSink.withSeat(self, seat, execute)
  else
    res, why = execute()
  end
  return recordInteractDispatch(self, seat, slotIdx, "shop:" .. tostring(op), res, why)
end

-- D137 W7-B / W8-B (Astra Major #5 / R5 Blocker #1): Register an authoritative,
-- ordered, single-use spell offer for `seat` (up to 3 options per retail
-- SpellScreenLogic.lua:166-169) bound to the active room and screen/source.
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

-- D137 W8-B (Astra R5 Blocker #1): Close/invalidate stale seat spell offers when
-- SpellScreen closes or room changes.
function Game:CloseSpellOffer(seat, sourceScreen)
  if type(self.seatSpellOffers) ~= "table" then return end
  if seat ~= nil then
    local offer = self.seatSpellOffers[seat]
    if type(offer) == "table" and (sourceScreen == nil or offer.source == sourceScreen) then
      offer.consumed = true
      self.seatSpellOffers[seat] = nil
    end
    return
  end
  for s, offer in pairs(self.seatSpellOffers) do
    if type(offer) == "table" and (sourceScreen == nil or offer.source == sourceScreen) then
      offer.consumed = true
      self.seatSpellOffers[s] = nil
    end
  end
end

local function extractSpellOfferOptions(raw, seat, curRoomInst, curRoom)
  if type(raw) ~= "table" then return nil, nil end
  if raw.consumed == true then return nil, nil end
  if type(raw.consumedBy) == "table" and raw.consumedBy[seat] == true then return nil, nil end
  if raw.seat ~= nil and raw.seat ~= seat then return nil, nil end
  if raw.roomInst ~= nil and curRoomInst ~= nil and raw.roomInst ~= curRoomInst then return nil, nil end
  if raw.room ~= nil and curRoom ~= nil and raw.room ~= curRoom then return nil, nil end
  if type(raw.source) == "table" and (raw.source.Closing == true or raw.source._h2tSpellOfferConsumed == true) then
    return nil, nil
  end
  if type(raw.options) == "table" then
    return (#raw.options > 0) and raw.options or nil, raw
  end
  if type(raw.Options) == "table" then
    return (#raw.Options > 0) and raw.Options or nil, raw
  end
  if #raw > 0 then
    return raw, nil
  end
  return nil, nil
end

-- D137 W6-A / W7-B / W8-B (Astra R5 Blocker #1): Execute validated & deduplicated
-- E_SPELL_CHOOSE (Selene Hex selection, aligned with retail LootData_Selene.lua:26,44,
-- SpellLogic.lua:2816, SpellScreenLogic.lua:140-311, 360-384).
-- NEVER treats pre-pickup `SessionMapState.SelectedSpells` or global `SpellData` as a
-- claimable offer; requires an active unconsumed per-seat offer or live `SpellScreen`
-- button list populated by `CreateSpellButtons`.
function Game:HandleSpellChoose(seat, msg, adjRes)
  if type(msg) ~= "table" or msg.t ~= "E_SPELL_CHOOSE" then
    return nil, "invalid E_SPELL_CHOOSE"
  end
  local g = type(rom) == "table" and rom.game or nil
  if type(g) ~= "table" then
    return recordInteractDispatch(self, seat, msg.spellIdx, "spell_choose", nil, "no_game")
  end
  local spellIdx = msg.spellIdx
  -- Capture local screen owner BEFORE AuthSink.withSeat swaps CurrentRun.Hero to `seat`.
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

    local candidates, offerMeta, sourceKind = nil, nil, nil
    if type(self.seatSpellOffers) == "table" and self.seatSpellOffers[seat] ~= nil then
      local existing = self.seatSpellOffers[seat]
      local screenClosed = type(existing) == "table" and existing.sourceIsScreen == true and activeSpellScreen ~= existing.source
      if screenClosed then
        existing.consumed = true
        self.seatSpellOffers[seat] = nil
      else
        candidates, offerMeta = extractSpellOfferOptions(existing, seat, curRoomInst, room)
        if candidates then
          sourceKind = "seat"
        else
          -- Purge stale / wrong-room / closed seat offer immediately.
          if type(existing) == "table" and (existing.consumed == true
            or (existing.roomInst ~= nil and curRoomInst ~= nil and existing.roomInst ~= curRoomInst)
            or (existing.room ~= nil and room ~= nil and existing.room ~= room)
            or (type(existing.source) == "table" and (existing.source.Closing == true or existing.source._h2tSpellOfferConsumed == true))) then
            self.seatSpellOffers[seat] = nil
          end
        end
      end
    end
    if not candidates and activeSpellScreen then
      local screenSeat = activeSpellScreen._h2tSpellOfferSeat or activeSpellScreen.seat or activeSpellScreen.Seat
      if screenSeat == nil and activeSpellScreen.perSeat ~= true and type(self.seatSpellOffers) == "table" then
        for otherSeat, otherOffer in pairs(self.seatSpellOffers) do
          if otherSeat ~= seat and type(otherOffer) == "table" and otherOffer.source == activeSpellScreen
            and otherOffer.consumed ~= true then
            screenSeat = otherSeat
            break
          end
        end
      end
      if screenSeat == nil and activeSpellScreen.perSeat ~= true and type(localScreenOwnerSeat) == "number" then
        screenSeat = localScreenOwnerSeat
      end
      local screenConsumed = (activeSpellScreen._h2tSpellOfferConsumed == true)
        or (type(activeSpellScreen._h2tSpellOfferConsumedBy) == "table" and activeSpellScreen._h2tSpellOfferConsumedBy[seat] == true)
      if not screenConsumed and (screenSeat == nil or screenSeat == seat) then
        local screenOpts = extractSpellOptionsFromScreen(activeSpellScreen)
        if screenOpts and #screenOpts > 0 then
          local registered = self:OpenSpellOffer(seat, screenOpts, {
            roomInst = curRoomInst,
            room = room,
            source = activeSpellScreen,
            sourceIsScreen = true,
          })
          if registered then
            candidates, offerMeta, sourceKind = registered.options, registered, "seat"
          end
        end
      end
    end
    if not candidates and room and room.SpellOffer ~= nil then
      candidates, offerMeta = extractSpellOfferOptions(room.SpellOffer, seat, curRoomInst, room)
      if candidates then sourceKind = "roomOffer" end
    end
    if not candidates and room and room.SpellOptions ~= nil then
      candidates, offerMeta = extractSpellOfferOptions(room.SpellOptions, seat, curRoomInst, room)
      if candidates then sourceKind = "room" end
    end
    if not candidates and type(g.CurrentLootData) == "table" and g.CurrentLootData.SpellOptions ~= nil then
      candidates, offerMeta = extractSpellOfferOptions(g.CurrentLootData.SpellOptions, seat, curRoomInst, room)
      if candidates then sourceKind = "loot" end
    end

    if type(candidates) ~= "table" or #candidates == 0 then
      return nil, "no_spell_offer"
    end

    local entry = candidates[spellIdx]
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
      hero.Traits = hero.Traits or {}
      hero.Traits[#hero.Traits + 1] = { Name = traitName, IsSpell = true }
      hero.TraitDictionary = hero.TraitDictionary or {}
      hero.TraitDictionary[traitName] = hero.TraitDictionary[traitName] or {}
      hero.TraitDictionary[traitName][#hero.TraitDictionary[traitName] + 1] = hero.Traits[#hero.Traits]
    end

    local slotted = deepCopyTable(baseSpellData)
    slotted.Name = slotted.Name or spellName
    slotted.TraitName = slotted.TraitName or traitName
    if type(g.CreateTalentTree) == "function" then
      local okTree, tree = pcall(g.CreateTalentTree, baseSpellData)
      if okTree and type(tree) == "table" then
        slotted.Talents = deepCopyTable(tree)
      end
    end
    hero.SlottedSpell = slotted

    local bonusPts = (type(entry) == "table" and tonumber(entry.BonusTalentPoints)) or 0
    if bonusPts > 0 and run then
      run.NumTalentPoints = (tonumber(run.NumTalentPoints) or 0) + bonusPts
    end
    if type(g.UpdateTalentPointInvestedCache) == "function" then
      pcall(g.UpdateTalentPointInvestedCache)
    end

    -- Immediately consume/clear the authoritative offer & underlying screen to prevent second claims.
    if type(offerMeta) == "table" then
      if offerMeta.perSeat == true then
        offerMeta.consumedBy = offerMeta.consumedBy or {}
        offerMeta.consumedBy[seat] = true
      else
        offerMeta.consumed = true
      end
      if type(offerMeta.source) == "table" then
        if offerMeta.source.perSeat == true then
          offerMeta.source._h2tSpellOfferConsumedBy = offerMeta.source._h2tSpellOfferConsumedBy or {}
          offerMeta.source._h2tSpellOfferConsumedBy[seat] = true
        else
          offerMeta.source._h2tSpellOfferConsumed = true
          if offerMeta.sourceIsScreen == true or offerMeta.source == activeSpellScreen then
            closeConsumedSpellScreen(self, g, offerMeta.source, false)
          end
        end
      end
    end
    if sourceKind == "seat" and self.seatSpellOffers then
      self.seatSpellOffers[seat] = nil
    elseif sourceKind == "room" and room then
      if not (type(offerMeta) == "table" and offerMeta.perSeat == true) then
        room.SpellOptions = nil
      end
    elseif sourceKind == "roomOffer" and room then
      if not (type(offerMeta) == "table" and offerMeta.perSeat == true) then
        room.SpellOffer = nil
      end
    elseif sourceKind == "loot" and type(g.CurrentLootData) == "table" then
      g.CurrentLootData.SpellOptions = nil
    end
    return "spell:" .. tostring(spellName)
  end

  local res, why
  if canActInSeat(self, seat) then
    res, why = AuthSink.withSeat(self, seat, execute)
  else
    res, why = execute()
  end
  return recordInteractDispatch(self, seat, spellIdx, "spell_choose", res, why)
end

-- D137 W7-B / W8-B (Astra R5 Major #4): Open an authoritative Path of Stars talent
-- reward session per retail TalentScreenLogic.lua:5-7, 275, 496-508:
-- `AddTalentPoints - 1` adds to `CurrentRun.NumTalentPoints` (extra points), while the
-- reward session itself grants 1 base selection even when `NumTalentPoints == 0`.
function Game:OpenTalentOffer(seat, addTalentPoints, opts)
  if type(seat) ~= "number" then return nil, "invalid_seat" end
  local g = type(rom) == "table" and rom.game or nil
  local function openInSeat()
    local run = type(g) == "table" and type(g.CurrentRun) == "table" and g.CurrentRun or nil
    local room = run and type(run.CurrentRoom) == "table" and run.CurrentRoom or nil
    local load = g and currentLoad(self, g) or nil
    local hero = (type(self.SeatHero) == "function" and self:SeatHero(seat)) or (run and run.Hero) or nil
    local talents = (type(hero) == "table" and type(hero.SlottedSpell) == "table" and hero.SlottedSpell.Talents)
      or (room and room.TalentTree)
      or nil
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
  if g and canActInSeat(self, seat) then
    return AuthSink.withSeat(self, seat, openInSeat)
  end
  return openInSeat()
end

-- D137 W8-B / W9 (Astra R5 Major #4, R6 #3): Close/invalidate an investable Path of Stars session
-- when TalentScreen closes (including during blocking retail OpenTalentScreen -> HandleScreenInput)
-- or room changes.
function Game:CloseTalentOffer(seat, sourceScreen)
  if type(self.seatTalentSessions) ~= "table" then return end
  local function matchesSource(s, sess)
    if sourceScreen == nil then return true end
    if sess.source == sourceScreen then return true end
    if sess.openedInCall == true then return true end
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

local function resolveTalentSession(self, g, run, room, seat, talents)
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

  -- Check for an explicit non-ReadOnly room-level TalentOffer / TalentSession.
  local roomOffer = room and (type(room.TalentOffer) == "table" and room.TalentOffer
    or (type(room.TalentSession) == "table" and room.TalentSession)) or nil
  if type(roomOffer) == "table" then
    if roomOffer.ReadOnly == true then
      return nil, "talent_screen_readonly"
    end
    local seatConsumed = (roomOffer.consumed == true)
      or (type(roomOffer.consumedBy) == "table" and roomOffer.consumedBy[seat] == true)
    local seatOwned = (roomOffer.seat == nil or roomOffer.seat == seat)
    if seatOwned then
      if not session or session.source ~= roomOffer then
        if not seatConsumed then
          local addPts = tonumber(roomOffer.AddTalentPoints) or 1
          if addPts > 1 and not roomOffer._extraApplied and run then
            run.NumTalentPoints = (tonumber(run.NumTalentPoints) or 0) + (addPts - 1)
            roomOffer._extraApplied = true
          end
        end
        session = {
          seat = seat,
          talents = talents,
          baseAvailable = (not seatConsumed) and (roomOffer.baseAvailable ~= false),
          consumed = seatConsumed,
          closed = false,
          explicit = true,
          roomInst = curRoomInst,
          room = room,
          source = roomOffer,
          sourceIsScreen = false,
        }
        self.seatTalentSessions[seat] = session
      else
        session.talents = talents
      end
      return session
    end
  end

  -- Check for a live, non-ReadOnly, non-Closing retail TalentScreen.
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

  if type(session) == "table" and session.explicit == true and session.closed ~= true then
    if session.talents == nil or session.talents == talents then
      session.talents = talents
      return session
    end
  end

  -- NEVER fabricate a free base point when no investable talent session is active!
  return nil
end

-- D137 W6-A / W7-B / W8-B (Astra R5 Major #4): Execute validated & deduplicated E_TALENT_INVEST
-- (Path of Stars node investment, aligned with retail TalentScreenLogic.lua:5-7, 275, 301-325, 408, 492-538).
function Game:HandleTalentInvest(seat, msg, adjRes)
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
    -- Retail TalentScreenLogic.lua:212, 408, 495: ReadOnly inspection screen NEVER permits investing!
    local activeScreen = type(g.ActiveScreens) == "table" and type(g.ActiveScreens.TalentScreen) == "table"
      and g.ActiveScreens.TalentScreen or nil
    if activeScreen and activeScreen.ReadOnly == true then
      return nil, "talent_screen_readonly"
    end
    local talents = (type(hero.SlottedSpell) == "table" and type(hero.SlottedSpell.Talents) == "table" and hero.SlottedSpell.Talents)
      or (room and type(room.TalentTree) == "table" and room.TalentTree)
      or nil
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

    -- Prerequisite check (TalentScreenLogic.lua:304-321)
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
      spendShopCosts(g, { Money = goldCost }, node.Name or "TalentInvest")
    else
      local session, sessionErr = resolveTalentSession(self, g, run, room, seat, talents)
      if sessionErr then
        return nil, sessionErr
      end
      local pts = (run and tonumber(run.NumTalentPoints)) or tonumber(hero.NumTalentPoints) or 0
      if pts > 0 then
        -- Retail TryCloseTalentTree (TalentScreenLogic.lua:506-508): consume extra NumTalentPoints
        -- first while keeping the reward session's 1 base choice open.
        if run and type(run.NumTalentPoints) == "number" then
          run.NumTalentPoints = run.NumTalentPoints - 1
        else
          hero.NumTalentPoints = pts - 1
        end
      elseif session and session.baseAvailable == true then
        -- Base 1-point selection of the active Path of Stars reward (NumTalentPoints == 0).
        session.baseAvailable = false
        session.consumed = true
        if type(session.source) == "table" then
          if session.sourceIsScreen == true then
            if session.source.perSeat == true then
              session.source._h2tBaseConsumedBy = session.source._h2tBaseConsumedBy or {}
              session.source._h2tBaseConsumedBy[seat] = true
            else
              session.source._h2tBaseConsumed = true
            end
          elseif room and (session.source == room.TalentOffer or session.source == room.TalentSession) then
            if session.source.perSeat == true then
              session.source.consumedBy = session.source.consumedBy or {}
              session.source.consumedBy[seat] = true
            else
              session.source.consumed = true
              session.source.baseAvailable = false
            end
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
        hero.Traits = hero.Traits or {}
        hero.Traits[#hero.Traits + 1] = { Name = node.Name, Rarity = node.Rarity, IsTalent = true }
        hero.TraitDictionary = hero.TraitDictionary or {}
        hero.TraitDictionary[node.Name] = hero.TraitDictionary[node.Name] or {}
        hero.TraitDictionary[node.Name][#hero.TraitDictionary[node.Name] + 1] = hero.Traits[#hero.Traits]
      end
    end
    if type(g.UpdateTalentPointInvestedCache) == "function" then
      pcall(g.UpdateTalentPointInvestedCache)
    end
    return ("talent:%s@%d_%d"):format(tostring(node.Name or "node"), col, row)
  end

  local res, why
  if canActInSeat(self, seat) then
    res, why = AuthSink.withSeat(self, seat, execute)
  else
    res, why = execute()
  end
  return recordInteractDispatch(self, seat, col, "talent_invest", res, why)
end

-- D137 W7-B / W8-B (Astra R5 Major #5): Strictly resolve market items ONLY from live
-- generated run/state stock (`CurrentRun.MarketItems` / `GameState.MarketItems`, per
-- retail MarketLogic.lua:10-42, 554-557). Enforces symmetric `FlipSides` buy vs sell
-- direction on EVERY category and EVERY lookup path (including `slotIdx`) and NEVER
-- falls back to or mutates static `ScreenData`.
local function findMarketItem(g, run, mode, itemKey, slotIdx)
  if mode ~= "buy" and mode ~= "sell_one" and mode ~= "sell_all" then
    return nil
  end
  local isSell = (mode == "sell_one" or mode == "sell_all")
  local staticCategories = type(g.ScreenData) == "table"
    and type(g.ScreenData.MarketScreen) == "table"
    and type(g.ScreenData.MarketScreen.ItemCategories) == "table"
    and g.ScreenData.MarketScreen.ItemCategories or nil

  local function isItemEntry(tbl)
    if type(tbl) ~= "table" then return false end
    return tbl.BuyName ~= nil or tbl.SellName ~= nil or type(tbl.Cost) == "table" or tbl.BuyAmount ~= nil
  end

  local function categoryEligible(catIdx)
    if not staticCategories or type(catIdx) ~= "number" then return true end
    local cat = staticCategories[catIdx]
    if type(cat) ~= "table" then return true end
    if type(cat.GameStateRequirements) == "table" and type(g.IsGameStateEligible) == "function"
      and not g.IsGameStateEligible(cat, cat.GameStateRequirements) then
      return false
    end
    return true
  end

  local function resolveFlipSides(catIdx, containerEntry, item)
    if type(item) == "table" and type(item.FlipSides) == "boolean" then
      return item.FlipSides
    end
    if type(containerEntry) == "table" and type(containerEntry.FlipSides) == "boolean" then
      return containerEntry.FlipSides
    end
    if staticCategories and type(catIdx) == "number" and type(staticCategories[catIdx]) == "table" then
      return staticCategories[catIdx].FlipSides == true
    end
    return false
  end

  local function directionMatches(catIdx, containerEntry, item)
    local flipSides = resolveFlipSides(catIdx, containerEntry, item)
    if isSell then
      return flipSides == true
    end
    return flipSides ~= true
  end

  local function itemEligible(item)
    if item.HasUnmetRequirements == true then return false end
    if type(item.GameStateRequirements) == "table" and type(g.IsGameStateEligible) == "function"
      and not g.IsGameStateEligible(item, item.GameStateRequirements) then
      return false
    end
    return true
  end

  local function matchesEntry(item)
    if not isItemEntry(item) then return false end
    if isSell then
      if type(item.Cost) == "table" and item.Cost[itemKey] ~= nil then return true end
      if item.SellName == itemKey or item.Name == itemKey then return true end
      return false
    end
    return item.BuyName == itemKey or item.Name == itemKey
  end

  local containers = {}
  if type(run) == "table" and type(run.MarketItems) == "table" then
    containers[#containers + 1] = run.MarketItems
  end
  if type(g.GameState) == "table" and type(g.GameState.MarketItems) == "table" then
    containers[#containers + 1] = g.GameState.MarketItems
  end

  local soldOutMatch = nil
  local function consider(candidate, catIdx, containerEntry)
    if type(candidate) ~= "table" then return nil end
    if not directionMatches(catIdx, containerEntry, candidate) then return nil end
    if not matchesEntry(candidate) then return nil end
    if not itemEligible(candidate) then return nil end
    if candidate.SoldOut == true then
      soldOutMatch = soldOutMatch or candidate
      return nil
    end
    return candidate
  end

  local function sortedKeys(tbl)
    local numKeys, otherKeys = {}, {}
    for k in pairs(tbl) do
      if type(k) == "number" then
        numKeys[#numKeys + 1] = k
      else
        otherKeys[#otherKeys + 1] = k
      end
    end
    table.sort(numKeys)
    table.sort(otherKeys, function(a, b) return tostring(a) < tostring(b) end)
    for i = 1, #otherKeys do numKeys[#numKeys + 1] = otherKeys[i] end
    return numKeys
  end

  for _, root in ipairs(containers) do
    for _, catKey in ipairs(sortedKeys(root)) do
      local entry = root[catKey]
      if type(entry) == "table" and categoryEligible(catKey) then
        if isItemEntry(entry) then
          if slotIdx == nil or catKey == slotIdx then
            local direct = consider(entry, catKey, nil)
            if direct then return direct end
          end
        else
          -- Category list: enforce direction & slotIdx inside this category; never bypass via root[slotIdx]!
          if type(slotIdx) == "number" then
            local sub = entry[slotIdx]
            local slotHit = consider(sub, catKey, entry)
            if slotHit then return slotHit end
          else
            for _, subKey in ipairs(sortedKeys(entry)) do
              local subHit = consider(entry[subKey], catKey, entry)
              if subHit then return subHit end
            end
          end
        end
      end
    end
  end
  return soldOutMatch
end

-- D137 W6-A (Astra Major #7): Execute validated & deduplicated E_HUB_CLAIM
-- (`market_trade` | `garden_plant` | `cauldron_cook` | `shrine_lease` | `mailbox_order` | `familiar_equip`)
-- with real authority wallet/world mutations (never silently returning true!).
function Game:HandleHubClaim(seat, msg, adjRes)
  if type(msg) ~= "table" or msg.t ~= "E_HUB_CLAIM" or type(msg.payload) ~= "table" then
    return nil, "invalid E_HUB_CLAIM"
  end
  local g = type(rom) == "table" and rom.game or nil
  if type(g) ~= "table" then
    return recordInteractDispatch(self, seat, msg.opToken, "hub_claim", nil, "no_game")
  end
  local p = msg.payload
  local kind = p.kind
  local isLocalHub = (type(self.HubMode) == "function" and self:HubMode() == "local")

  local function execute()
    local run = type(g.CurrentRun) == "table" and g.CurrentRun or nil

    if kind == "market_trade" then
      local mode, itemKey, slotIdx = p.mode, p.itemKey, p.slotIdx
      local item = findMarketItem(g, run, mode, itemKey, slotIdx)
      if type(item) ~= "table" then
        return nil, "market_item_not_found"
      end
      if item.SoldOut == true then
        return nil, "market_item_sold_out"
      end
      local buyName = item.BuyName or itemKey
      local buyAmount = tonumber(item.BuyAmount) or 1
      local costs = type(item.Cost) == "table" and item.Cost or nil

      if mode == "sell_all" then
        local sellKey = nil
        local unitCost = 1
        if type(costs) == "table" then
          if costs[itemKey] ~= nil then
            sellKey, unitCost = itemKey, tonumber(costs[itemKey]) or 1
          else
            for k, v in pairs(costs) do
              sellKey, unitCost = k, tonumber(v) or 1
              break
            end
          end
        else
          sellKey = itemKey
        end
        if not sellKey or unitCost <= 0 then
          return nil, "invalid_market_cost"
        end
        local have = resourceAmountOf(g, sellKey)
        local count = math.floor(have / unitCost)
        if count <= 0 then
          return nil, "insufficient_" .. tostring(sellKey)
        end
        spendShopCosts(g, { [sellKey] = unitCost * count }, "ResourceShop")
        addResourceAmount(g, buyName, buyAmount * count, "ResourceShop")
        item.SoldOut = true
      else
        local canAfford, affordErr = canAffordCosts(g, costs)
        if not canAfford then
          return nil, affordErr
        end
        spendShopCosts(g, costs, "ResourceShop")
        addResourceAmount(g, buyName, buyAmount, "ResourceShop")
        if not item.Priority then
          item.SoldOut = true
        end
      end
      if type(g.GameState) == "table" then
        g.GameState.MarketSales = (tonumber(g.GameState.MarketSales) or 0) + 1
      end
      return "hub_claim:market_trade:" .. tostring(itemKey)
    end

    if kind == "garden_plant" then
      if isLocalHub and type(self.HubClaim) == "function" then
        return self:HubClaim(seat, {
          id = msg.opToken,
          kind = "plant",
          target = p.plotId,
          arg = p.seedName,
          multi = p.multiMode,
        }, self:UseClock())
      end
      local plots = type(g.GameState) == "table" and type(g.GameState.GardenPlots) == "table" and g.GameState.GardenPlots or nil
      local plot = plots and plots[p.plotId] or nil
      if type(plot) ~= "table" then
        return nil, "no_plot_" .. tostring(p.plotId)
      end
      if plot.SeedName ~= nil then
        return nil, "already_planted"
      end
      if resourceAmountOf(g, p.seedName) < 1 then
        return nil, "insufficient_" .. tostring(p.seedName)
      end
      spendShopCosts(g, { [p.seedName] = 1 }, "GardenPlant")
      plot.SeedName = p.seedName
      plot.GrowTimeRemaining = (type(g.GardenData) == "table" and type(g.GardenData.Seeds) == "table"
        and type(g.GardenData.Seeds[p.seedName]) == "table" and g.GardenData.Seeds[p.seedName].GrowTime) or 1
      plot.ReadyForHarvest = false
      return "hub_claim:garden_plant:" .. tostring(p.seedName)
    end

    if kind == "cauldron_cook" then
      local cookStatus = type(g.GameState) == "table" and type(g.GameState.CookStatus) == "table" and g.GameState.CookStatus or nil
      if cookStatus then
        local matchKey, matchRec = nil, nil
        if type(cookStatus[p.recipeId]) == "table" then
          matchKey, matchRec = p.recipeId, cookStatus[p.recipeId]
        else
          for k, rec in pairs(cookStatus) do
            if type(rec) == "table" and rec.ItemName == p.recipeId then
              matchKey, matchRec = k, rec
              break
            end
          end
        end
        if matchRec then
          if isLocalHub and type(self.HubClaim) == "function" then
            return self:HubClaim(seat, { id = msg.opToken, kind = "cook", target = matchKey }, self:UseClock())
          end
          if (tonumber(matchRec.TimeRemaining) or 0) > 0 then
            return nil, "cauldron_not_ready"
          end
          local itemName = matchRec.ItemName or p.recipeId
          local recipeData = type(g.WorldUpgradeData) == "table" and g.WorldUpgradeData[itemName] or nil
          cookStatus[matchKey] = nil
          if type(recipeData) == "table" and type(recipeData.AddResources) == "table" then
            for rName, rAmt in pairs(recipeData.AddResources) do
              addResourceAmount(g, rName, rAmt, "CauldronCook")
            end
          end
          if type(g.GameState) == "table" then
            g.GameState.WorldUpgradesAdded = g.GameState.WorldUpgradesAdded or {}
            g.GameState.WorldUpgradesAdded[itemName] = true
          end
          return "hub_claim:cauldron_cook:" .. tostring(itemName)
        end
      end
      local recipe = type(g.WorldUpgradeData) == "table" and g.WorldUpgradeData[p.recipeId] or nil
      if type(recipe) == "table" then
        local canAfford, affordErr = canAffordCosts(g, recipe.Cost)
        if not canAfford then return nil, affordErr end
        spendShopCosts(g, recipe.Cost, p.recipeId)
        if type(g.GameState) == "table" then
          g.GameState.CookStatus = g.GameState.CookStatus or {}
          g.GameState.CookStatus[p.recipeId] = { ItemName = p.recipeId, TimeRemaining = tonumber(recipe.CookTime) or 0 }
        end
        return "hub_claim:cauldron_cook:" .. tostring(p.recipeId)
      end
      return nil, "cauldron_recipe_not_found"
    end

    if kind == "shrine_lease" then
      if isLocalHub and type(self.HubClaim) == "function" then
        local mapped = (p.op == "acquire") and "shrine" or "shrineClose"
        return self:HubClaim(seat, { id = msg.opToken, kind = mapped, target = 1 }, self:UseClock())
      end
      local c = type(self.HubClaimState) == "function" and self:HubClaimState() or nil
      if not c then
        self.hubClaims = self.hubClaims or { queue = {}, served = 0, denied = 0, failed = 0 }
        c = self.hubClaims
      end
      if p.op == "acquire" then
        if c.shrine and c.shrine.seat ~= seat then
          return nil, "held_by_seat_" .. tostring(c.shrine.seat)
        end
        c.shrine = { seat = seat, id = msg.opToken, load = g.SessionState and g.SessionState.MapLoads }
        return "hub_claim:shrine_lease:acquire"
      elseif p.op == "release" or p.op == "commit" then
        if not c.shrine or c.shrine.seat ~= seat then
          return nil, "no_shrine_lease"
        end
        c.shrine = nil
        return "hub_claim:shrine_lease:" .. tostring(p.op)
      end
      return nil, "invalid_shrine_lease_op"
    end

    if kind == "mailbox_order" then
      local item = nil
      if type(run) == "table" and type(run.MailboxItems) == "table" then
        for _, entry in pairs(run.MailboxItems) do
          if type(entry) == "table" and (entry.BuyName == p.orderId or entry.Name == p.orderId) then
            item = entry; break
          end
        end
      end
      if not item and type(g.MailboxData) == "table" and type(g.MailboxData[p.orderId]) == "table" then
        item = g.MailboxData[p.orderId]
      end
      if type(item) ~= "table" then
        return nil, "mailbox_order_not_found"
      end
      if item.SoldOut == true then
        return nil, "mailbox_order_sold_out"
      end
      local canAfford, affordErr = canAffordCosts(g, item.Cost)
      if not canAfford then return nil, affordErr end
      spendShopCosts(g, item.Cost, "MailboxOrder")
      item.SoldOut = true
      if item.BuyName then
        addResourceAmount(g, item.BuyName, tonumber(item.BuyAmount) or 1, "MailboxOrder")
      end
      if type(g.GameState) == "table" then
        g.GameState.MailboxSales = (tonumber(g.GameState.MailboxSales) or 0) + 1
      end
      return "hub_claim:mailbox_order:" .. tostring(p.orderId)
    end

    if kind == "familiar_equip" then
      if type(g.FamiliarData) == "table" and next(g.FamiliarData) ~= nil and g.FamiliarData[p.familiarId] == nil then
        return nil, "unknown_familiar"
      end
      if type(g.GameState) == "table" and type(g.GameState.FamiliarsUnlocked) == "table"
        and next(g.GameState.FamiliarsUnlocked) ~= nil and not g.GameState.FamiliarsUnlocked[p.familiarId] then
        return nil, "familiar_locked"
      end
      if type(g.EquipFamiliar) == "function" then
        local famObj = type(g.FamiliarData) == "table" and g.FamiliarData[p.familiarId] or { Name = p.familiarId }
        pcall(g.EquipFamiliar, famObj, { FamiliarName = p.familiarId, EnableAI = true })
      end
      if type(g.GameState) == "table" then
        g.GameState.EquippedFamiliar = p.familiarId
      end
      return "hub_claim:familiar_equip:" .. tostring(p.familiarId)
    end

    return nil, "unsupported_hub_claim:" .. tostring(kind)
  end

  local res, why
  if canActInSeat(self, seat) then
    res, why = AuthSink.withSeat(self, seat, execute)
  else
    res, why = execute()
  end
  return recordInteractDispatch(self, seat, msg.opToken, "hub_claim:" .. tostring(kind), res, why)
end

-- A seat's use (D037: the CLI `use`, E_INTERACT and the reward CLI all end here).
-- Returns what it did, or nil and why.
function Game:SeatUse(seat, target)
  local g = rom.game
  if not self.session or not Session.isAuthority(self.session) then return nil, "requires the authority" end
  if not self.session.slots[seat] then return nil, "seat " .. tostring(seat) .. " is not in the roster" end
  -- The remembrance (hack/flashback.lua, D061-8): only Chronos acts.
  local held = type(self.FlashbackUseRefusal) == "function" and self:FlashbackUseRefusal(seat)
  if held then return nil, held end
  local load = currentLoad(self, g) or nil
  local row, why = self:UseTarget(seat, target, load)
  local st = self:UseState()
  local result
  if row then
    if row.kind == "share" then
      local StockReward = import("hack/stock_reward.lua")
      local taken, reason = StockReward.take(self, seat, row.id)
      result, why = taken and ("share " .. taken) or nil, reason
    elseif row.kind == "door" or row.kind == "vote" then
      local status, reason = MpApi.authorityCall(self, "exitVote", "start", seat, row.id, "use")
      result, why = status and (row.kind .. " " .. status) or nil, reason
    elseif row.kind == "npc" then
      -- NPC dialogue (D056/D057/D063/D066, hack/dialogue.lua): its talk session
      -- around the one retail OnUsed (Game:RunStockUse).
      local status, reason = self:UseNpc(seat, row.object)
      result, why = status and ("npc " .. tostring(row.name) .. " " .. status) or nil, reason
    elseif row.kind == "loot" then
      why = "loot outside the room's reward: its retail use opens a choice menu on the authority (D078)"
    elseif row.kind == "pickup" then
      if not load then
        why = "no loaded room"
      else
        result, why = self:UsePickup(seat, row, load)
      end
    else
      if self:SeatIsDown(seat) then
        why = "hero is down"
      else
        local task, reason = self:RunStockUse(seat, row.object, "object")
        result, why = task and ("object name=" .. tostring(row.name) .. " started task=" .. task.serial) or nil, reason
      end
    end
  end
  st.requests[seat] = { target = tostring(target or "press"), id = row and row.id, name = row and row.name,
    kind = row and row.kind, result = result, why = not result and why or nil, at = self:UseClock(),
    n = ((st.requests[seat] and st.requests[seat].n) or 0) + 1 }
  return result, why
end

-- Presentation freeze (D047-3): a seat's use task runs and retail, in that
-- task, stopped or held the user (FreezePlayerUnit, an input block: recorded
-- for the user's seat since P7, Game:SeatStockBlocks, hack/seat_block.lua).
-- Then every seat holds still (reason cutscene of Game:SeatInputBlock).
-- Returns frozen and the running task.
function Game:CutsceneBlock()
  local st = self.useState
  if not st then return false end
  local running
  for _, task in ipairs(st.tasks) do
    if task.running and task.kind ~= "pickup" then running = task end
  end
  if not running then return false end
  local block = type(self.SeatStockBlocks) == "function" and self:SeatStockBlocks(running.seat)
  return block ~= nil and (block.stop or block.move) == true, running
end

function Game:UseLines()
  local st = self.useState
  local lines = {}
  if not st then return { "use tasks=0 frozen=false by=none" } end
  local frozen, by = self:CutsceneBlock()
  lines[1] = ("use tasks=%d frozen=%s by=%s"):format(st.serial, tostring(frozen),
    by and (by.seat .. ":" .. tostring(by.name)) or "none")
  for _, task in ipairs(st.tasks) do
    lines[#lines + 1] = ("useTask n=%d seat=%d kind=%s name=%s id=%s running=%s ok=%s error=%s"):format(task.serial,
      task.seat, task.kind, tostring(task.name), tostring(task.id), tostring(task.running), tostring(task.ok),
      task.error and task.error:gsub("%s", "_") or "none")
  end
  local seats = {}
  for seat in pairs(st.requests) do seats[#seats + 1] = seat end
  table.sort(seats)
  for _, seat in ipairs(seats) do
    local r = st.requests[seat]
    lines[#lines + 1] = ("useRequest seat=%d n=%d target=%s id=%s name=%s kind=%s result=%s why=%s"):format(seat, r.n,
      r.target, tostring(r.id), tostring(r.name), tostring(r.kind), r.result and r.result:gsub("%s", "_") or "none",
      r.why and tostring(r.why):gsub("%s", "_") or "none")
  end
  local g = rom.game
  local load = g.CurrentRun and currentLoad(self, g)
  -- Every room reward's per-seat shares, boons and pickups alike (gameplay/shares.lua).
  for _, record in ipairs(load and Shares.list(load) or {}) do
    local alive = record.object and stockId(record.object.ObjectId) and g.IdExists({ Id = record.object.ObjectId }) == true
    lines[#lines + 1] = Shares.row(record, alive)
  end
  return lines
end

-- Console: use <seat> [<object id>|<retail name>] [req=<token>]. Without a
-- target: what the seat's Use press would use. `use list <seat>`: the
-- candidates with their kind and distance.
function Game:UseCommand(words)
  local req = words[#words] and words[#words]:match("^req=([%w_%-]+)$")
  local n = req and #words - 1 or #words
  local tail = req and (" req=" .. req) or ""
  local usage = "ERR usage: use <seat> [objectId|name] | use list <seat>" .. tail
  if words[2] == "list" then
    local seat = n == 3 and tonumber((words[3] or ""):match("^[1-9]%d*$") or "")
    if not seat then return usage end
    local g = rom.game
    local load = currentLoad(self, g) or nil
    local hero = self:SeatHero(seat)
    local hx, hy
    if hero and hero.ObjectId then hx, hy = self:location(hero.ObjectId) end
    local out = { "OK use list seat=" .. seat .. tail }
    for _, row in ipairs(self:UseCandidates(load)) do
      local x, y = self:location(row.id)
      local distance = (x and hx) and ("%.0f"):format(math.sqrt((x - hx) ^ 2 + (y - hy) ^ 2)) or "unknown"
      out[#out + 1] = ("  object id=%d name=%s kind=%s handler=%s distance=%s reach=%s"):format(row.id, tostring(row.name),
        row.kind, tostring(row.object.OnUsedFunctionName or "events"), distance, tostring(reachOf(row.object)))
    end
    return table.concat(out, "\n")
  end
  local seat = tonumber((words[2] or ""):match("^[1-9]%d*$") or "")
  if not seat or (n ~= 2 and n ~= 3) then return usage end
  local target
  if n == 3 then
    if #words[3] > 128 or not words[3]:match("^[%w_]+$") then return usage end
    target = tonumber(words[3]:match("^%d+$") or "") or words[3]
  end
  local result, why = self:SeatUse(seat, target)
  local request = "use seat=" .. seat .. " target=" .. tostring(target or "press")
  if not result then return "ERR " .. request .. " " .. tostring(why) .. tail end
  return "OK " .. request .. " " .. result .. tail
end

return Part
