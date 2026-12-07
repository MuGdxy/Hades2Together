-- The Fated List (命运之书, M0 G11; D060-2, D068-3, D066 supplement;
-- docs/story.md §1). Part of the Game class. Authority only.
--
-- Two actions, both world writes (multiplayer/seat_state.lua: QuestsViewed
-- once, QuestStatus exclusive), run here in the acting seat's context with
-- retail's own rules and data (D078: the authority runs the data part,
-- windows present):
--   view <quest>     retail QuestScreenShowDescription (QuestPresentation.lua
--                    :43-113) when a quest's entry is selected: the entry
--                    must be listed (OpenQuestLogScreen, QuestLogLogic.lua:
--                    31-49: cashed out, or its UnlockGameStateRequirements
--                    hold), then QuestsViewed[quest] = true and
--                    QuestsUpdated[quest] = nil (112-113). M0 4.3 reads it
--                    (QuestUnlockMoros reveals MorosUnlock). The voice line and
--                    the toast (OnViewedVoiceLines, OnViewedFunctionName =
--                    DisplayInfoToast) are presentation.
--   cashout <quest>  retail CashOutQuest (QuestLogLogic.lua:211-224): the
--                    entry is listed and its CompleteGameStateRequirements
--                    hold (judged in the acting seat's context, else in any
--                    online seat's: the records it reads are personal since
--                    D068-1, and the team completes a quest, D060-2/D061-7)
--                    and it is not CashedOut; then the reward
--                    (RewardResourceName x RewardResourceAmount, retail
--                    AddResource "Quest") and QuestStatus = "CashedOut" once.
--                    D060-2: every online seat gets the reward, each in its
--                    own context (its own wallet); D066 supplement: a seat
--                    of the session that is offline gets it written into its
--                    personal partition now, so it has it when it is back
--                    (the same as perseat's products for an absent payer,
--                    hack/world_purchase.lua Game:GiveProduct). A second
--                    cash out of the same quest is refused (the status is
--                    exclusive: one cash out, one reward per seat).
-- Not a gathering (D068-3): one seat does it, the others see the result.
-- The CLI (questlog <seat> view|cashout <quest>) and the retail screen's
-- buttons on the authority (CashOutQuest, QuestScreenShowDescription, routed
-- below) reach the same Game:QuestLog (D037). In the Crossroads' local mode
-- the guest's own quest log sends the same request as a hub claim
-- (quest:<name>, hub task; docs/story.md §1.4).
local SeatContext = import("hack/seat_context.lua")
local Personal = import("hack/seat_personal.lua")
local Session = import("protocol/session.lua")
local TaskAlias = import("hack/task_alias.lua")
local AuthSink = import("hack/auth_sink.lua")

local Part = { methods = {} }
local Game = Part.methods

Part.OPS = { view = true, cashout = true }

local function ctx(self) return self:SeatContext() end
local function attached(self)
  local s = ctx(self)
  return s and SeatContext.active(s) and s.personal and s.personal.attached
end

local function seatActs(self, seat)
  return AuthSink.canAct(self, seat)
end

-- Headless screen stub whose Components auto-supply dummy Ids for retail
-- QuestScreenShowDescription / CashOutQuest UI calls sunk under AuthSink.
local function headlessQuestScreen()
  local components = setmetatable({}, {
    __index = function(t, k)
      local c = { Id = 0, AnimationName = "", SpecialAnimationName = "", Data = { ButtonOffsetX = 0, ButtonOffsetY = 0 } }
      t[k] = c
      return c
    end,
  })
  return { JustCashedOutFormat = {}, Components = components }
end

-- Retail's quest entry as the screen builds it (QuestLogLogic.lua:35-39:
-- SetupEvents run on a shallow copy).
local function questEntry(g, name)
  local data = type(g.QuestData) == "table" and g.QuestData[name] or nil
  if type(data) ~= "table" or data.DebugOnly then return nil end
  local listed = false
  for _, n in ipairs(type(g.QuestOrderData) == "table" and g.QuestOrderData or {}) do
    if n == name then listed = true end
  end
  if not listed then return nil end
  if data.SetupEvents ~= nil then
    data = g.ShallowCopyTable(data)
    g.RunEventsGeneric(data.SetupEvents, data)
  end
  return data
end

-- Where retail's screen puts the entry, in the current context:
-- cashedout | ready | incomplete | hidden (QuestLogLogic.lua:40-48).
local function standing(g, data)
  local status = g.GameState.QuestStatus or {}
  if status[data.Name] == "CashedOut" then return "cashedout" end
  if not g.IsGameStateEligible(data, data.UnlockGameStateRequirements) then return "hidden" end
  if g.IsGameStateEligible(data, data.CompleteGameStateRequirements) then return "ready" end
  return "incomplete"
end

local function finish(self, rec)
  self.questLast = rec
  self.questCount = self.questCount or {}
  local key = rec.op .. ":" .. rec.result
  self.questCount[key] = (self.questCount[key] or 0) + 1
  return rec
end

-- questlog <seat> view|cashout <quest>. Returns the result record
-- { op, seat, quest, result = viewed|cashedout|refused, reason, ... }, or nil
-- and why when the request cannot be made at all.
function Game:QuestLog(seat, op, quest)
  local g = rom.game
  if not self.session or not Session.isAuthority(self.session) then return nil, "requires the authority" end
  if not Part.OPS[op] then return nil, "op must be view or cashout" end
  if type(quest) ~= "string" or not quest:match("^[%w_]+$") then return nil, "bad quest name" end
  if not attached(self) then return nil, "seat context is off (no per-seat wallets)" end
  if not seatActs(self, seat) then return nil, "seat " .. tostring(seat) .. " has no hero here" end
  local rec = { op = op, seat = seat, quest = quest }
  local data = questEntry(g, quest)
  if not data then
    rec.result, rec.reason = "refused", "not a quest of the list"
    return finish(self, rec)
  end
  -- The entry's standing in the acting seat's context (its requirements may
  -- read the hero; the team views of perseat apply to resource holdings).
  local where = self:InSeatContext(seat, standing, g, data)
  -- Completion is the team's (D060-2: the team completes a quest; D061-7: a
  -- holding condition holds when any online seat holds it). Its requirements
  -- read records that are personal since D068-1 (the dialogue lines said,
  -- QuestData's HasAll on TextLinesRecord): any online seat's context that
  -- finds it complete makes it ready.
  if where == "incomplete" then
    for _, s in ipairs(self:OnlineSeats()) do
      if s ~= seat and seatActs(self, s) and self:InSeatContext(s, TaskAlias.wrap(function()
        return g.IsGameStateEligible(data, data.CompleteGameStateRequirements)
      end, g.IsGameStateEligible)) then
        where, rec.completeBy = "ready", s
        break
      end
    end
  end
  rec.standing = where
  if where == "hidden" then
    rec.result, rec.reason = "refused", "not listed"
    return finish(self, rec)
  end
  if op == "view" then
    rec.first = not g.GameState.QuestsViewed[quest]
    -- B10: run retail QuestScreenShowDescription (QuestPresentation.lua:44-116)
    -- headlessly in the acting seat's context so retail writes QuestsViewed / QuestsUpdated.
    local screen = headlessQuestScreen()
    local button = { Id = 0, Index = 1, Data = data, Screen = screen }
    self.questViewPass = true
    local ok, err = pcall(AuthSink.withSeat, self, seat, AuthSink.runHeadless, g, {
      hooks = type(self.Hooks) == "function" and self:Hooks() or nil,
      skipWaits = true,
      extraSinks = {
        QuestScreenRemoveDescription = true,
        GenericMouseOverPresentation = true,
        ShowQuestProgress = true,
        Teleport = true,
        thread = true,
      },
    }, g.QuestScreenShowDescription, button)
    self.questViewPass = nil
    if not ok then error(err, 0) end
    rec.result = "viewed"
    return finish(self, rec)
  end
  if where == "cashedout" then
    rec.result, rec.reason = "refused", "already cashed out"
    return finish(self, rec)
  end
  if where ~= "ready" then
    rec.result, rec.reason = "refused", "not complete"
    return finish(self, rec)
  end
  local resource, amount = data.RewardResourceName, data.RewardResourceAmount
  rec.resource, rec.amount = resource, amount
  -- B10: run retail CashOutQuest (QuestLogLogic.lua:211-240) headlessly in the
  -- completing seat's context (writes QuestStatus = "CashedOut" and calls retail
  -- AddResource for that seat), then fan out the reward to every other seat.
  local completer = rec.completeBy or seat
  local screen = headlessQuestScreen()
  local button = { Id = 0, Data = data }
  self.questCashoutPass = true
  local ok, err = pcall(AuthSink.withSeat, self, completer, AuthSink.runHeadless, g, {
    hooks = type(self.Hooks) == "function" and self:Hooks() or nil,
    skipWaits = true,
    extraSinks = {
      QuestCashedOutPresentation = true,
      QuestLogUpdateVisibility = true,
    },
  }, g.CashOutQuest, screen, button)
  self.questCashoutPass = nil
  if not ok then error(err, 0) end
  rec.rewarded, rec.absent = {}, {}
  if resource ~= nil and amount ~= nil then
    local online = {}
    for _, s in ipairs(self:OnlineSeats()) do
      if seatActs(self, s) then
        online[s] = true
        if s ~= completer then
          AuthSink.grantResourceToSeat(self, g, s, resource, amount, "Quest", { SkipVoiceLines = true })
        end
        rec.rewarded[#rec.rewarded + 1] = s
      end
    end
    local seats = {}
    for s in pairs(ctx(self).personal.seatId) do seats[#seats + 1] = s end
    table.sort(seats)
    for _, s in ipairs(seats) do
      if not online[s] and AuthSink.grantResourceToSeat(self, g, s, resource, amount, "Quest") == "offline" then
        rec.absent[#rec.absent + 1] = s
      end
    end
  end
  rec.result = "cashedout"
  return finish(self, rec)
end

-- In the Crossroads' local mode every window runs its own copy of the world
-- (hub, D068): a Fated List write made on the authority (the CLI, the
-- authority's own screen) is committed to every online seat's stream, the
-- world part for a view, everything for a cash out (each seat's reward is in
-- its own partition). A hub claim's answer commits itself (hack/hub_claim.lua).
function Game:QuestLogPublish(rec)
  if type(rec) ~= "table" or rec.result == "refused" or type(self.HubMode) ~= "function" then return 0 end
  local mode, map = self:HubMode()
  if mode ~= "local" then return 0 end
  local n = 0
  for _, s in ipairs(self:OnlineSeats()) do
    if self:MirrorCommit(s, { kind = "reinstall", part = rec.result == "cashedout" and "all" or "world", map = map }) then n = n + 1 end
  end
  rec.published = n
  return n
end

-- Retail's screen buttons on the authority (a debug window, D078) go through
-- the same function: the data part here, then retail's own presentation of
-- the result (CashOutQuest finds the status CashedOut and only updates the
-- screen; QuestCashedOutPresentation is called for a cash out made now).
function Game:RouteCashOutQuest(nextFn, screen, button, ...)
  if self.questCashoutPass then
    self.questCashoutPass = nil
    return nextFn(screen, button, ...)
  end
  local g = rom.game
  local data = type(button) == "table" and button.Data or nil
  local seat = attached(self) and self:SeatOfHero(SeatContext.taskHero(g)) or nil
  if not seat or type(data) ~= "table" then return nextFn(screen, button, ...) end
  self.questRouted = (self.questRouted or 0) + 1
  local rec = self:QuestLog(seat, "cashout", data.Name)
  if not rec or rec.result ~= "cashedout" then return nil end
  self:QuestLogPublish(rec)
  if type(g.QuestCashedOutPresentation) == "function" then g.QuestCashedOutPresentation(screen, button) end
  return nextFn(screen, button, ...)
end

function Game:RouteQuestView(nextFn, button, ...)
  if self.questViewPass then
    self.questViewPass = nil
    return nextFn(button, ...)
  end
  local g = rom.game
  local data = type(button) == "table" and button.Data or nil
  local seat = attached(self) and self:SeatOfHero(SeatContext.taskHero(g)) or nil
  -- retail first (its toast plays on a first view only, decided by the record it then writes)
  local results = table.pack(nextFn(button, ...))
  if seat and type(data) == "table" then
    self.questRouted = (self.questRouted or 0) + 1
    self:QuestLogPublish(self:QuestLog(seat, "view", data.Name))
  end
  return table.unpack(results, 1, results.n)
end

function Game:QuestLogHooks()
  return {
    { "CashOutQuest", function(nextFn, ...) return self:RouteCashOutQuest(nextFn, ...) end },
    { "QuestScreenShowDescription", function(nextFn, ...) return self:RouteQuestView(nextFn, ...) end },
  }
end

-- The world record of one quest and each seat's amount of its reward.
function Game:QuestLogLine(quest)
  local g = rom.game
  local last = self.questLast
  local text = "none"
  if last then
    text = ("%s:%s seat=%s quest=%s standing=%s completeBy=%s reason=%s first=%s reward=%s:%s rewarded=%s absent=%s published=%s"):format(last.op,
      last.result, tostring(last.seat), last.quest, tostring(last.standing or "-"), tostring(last.completeBy or "-"), tostring(last.reason or "-"):gsub("%s", "_"),
      tostring(last.first == nil and "-" or last.first), tostring(last.resource or "-"), tostring(last.amount or "-"),
      last.rewarded and #last.rewarded > 0 and table.concat(last.rewarded, ",") or "-",
      last.absent and #last.absent > 0 and table.concat(last.absent, ",") or "-", tostring(last.published or "-"))
  end
  local counts = {}
  for k, v in pairs(self.questCount or {}) do counts[#counts + 1] = k .. "=" .. v end
  table.sort(counts)
  local line = ("questLog last=%s counts=%s routed=%d"):format(text, #counts > 0 and table.concat(counts, ",") or "none",
    self.questRouted or 0)
  quest = quest or (last and last.quest)
  if quest and type(g.GameState) == "table" then
    local gs = g.GameState
    local data = type(g.QuestData) == "table" and g.QuestData[quest] or nil
    local resource = data and data.RewardResourceName
    local wallets = {}
    if resource and attached(self) then
      local seats = {}
      for s in pairs(self.session and self.session.slots or {}) do seats[#seats + 1] = s end
      table.sort(seats)
      for _, s in ipairs(seats) do
        local w = Personal.value(ctx(self).personal, g, s, "GameState", "Resources")
        wallets[#wallets + 1] = s .. ":" .. tostring((type(w) == "table" and w[resource]) or 0)
      end
    end
    line = line .. ("\n  questState quest=%s status=%s viewed=%s updated=%s completed=%s reward=%s wallets=%s"):format(quest,
      tostring((gs.QuestStatus or {})[quest] or "nil"), tostring((gs.QuestsViewed or {})[quest] == true),
      tostring((gs.QuestsUpdated or {})[quest] == true), tostring((gs.QuestsCompleted or {})[quest] == true),
      tostring(resource or "-"), #wallets > 0 and table.concat(wallets, ",") or "-")
  end
  return line
end

-- Console: questlog <seat> view|cashout <quest> | questlog status [quest] [req=<token>].
function Game:QuestLogCommand(words)
  local req = words[#words] and words[#words]:match("^req=([%w_%-]+)$")
  local n = req and #words - 1 or #words
  local tail = req and (" req=" .. req) or ""
  if words[2] == "status" and (n == 2 or n == 3) then
    return "OK questlog status" .. tail .. "\n  " .. self:QuestLogLine(n == 3 and words[3] or nil)
  end
  local seat, op, quest = tonumber(words[2] or ""), words[3], words[4]
  if not seat or n ~= 4 or not Part.OPS[op] or not tostring(quest):match("^[%w_]+$") then
    return "ERR usage: questlog <seat> view|cashout <quest> | questlog status [quest]" .. tail
  end
  local rec, why = self:QuestLog(seat, op, quest)
  if not rec then return "ERR questlog seat=" .. seat .. " " .. tostring(why) .. tail end
  self:QuestLogPublish(rec)
  return ("OK questlog %s seat=%d state=%s%s\n  %s"):format(op, seat, rec.result, tail, self:QuestLogLine(quest))
end

return Part
