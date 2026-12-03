-- Gifts (perseat phase 2; D064 and its supplement, D066 supplement;
-- docs/perseat.md §10). Part of the Game class. Authority only.
--
-- A gift is given in the giver's context with retail GiveGift
-- (GiftLogic.lua:171): it pays from the giver's wallet and writes the gift
-- records, which are personal (D064-1). A gift whose dialogue is a main story
-- tier (gameplay/mainline_choices.lua `gifts`: the tiers M0's gates read and
-- the tiers before them) is a team event:
--   1. every online seat must afford the gift (its own wallet); one short
--      refuses the whole gift and reads the shortfall back;
--   2. the initiator gives it with retail GiveGift, the dialogue shared
--      (dialog: Game:RunSharedDialogue, played for everyone, the initiator
--      advances);
--   3. every other online seat pays in its own context (retail
--      SpendResources) and gets the same gift records (Game:GiftRecords);
--   4. a seat offline at the event gets the records when it comes back,
--      without paying (dialog's main story ledger calls
--      Game:TalkMainlinePerSeatWrite).
-- The records retail writes for one gift (GiftLogic.lua:201-228, the dialogue
-- record NarrativeLogic.lua:356-357) are written for the other seats by
-- Game:GiftRecords; tests/seat_gift.lua checks they equal what retail
-- GiveGift writes for the giver.
local SeatContext = import("hack/seat_context.lua")
local Session = import("protocol/session.lua")
local AuthSink = import("hack/auth_sink.lua")
local okMainline, Mainline = pcall(import, "gameplay/mainline_choices.lua")
if not okMainline or type(Mainline) ~= "table" then Mainline = { gifts = {} } end

local Part = { methods = {} }
local Game = Part.methods

-- Every main story gift tier: the gate tiers, the tiers before them, and any
-- mainline dialogue triggered through GiveGift (e.g. MorosTaverna02, HecateFishing02).
local mainlineGift = {}
for name, flag in pairs(Mainline.dialogues or {}) do
  if flag == true then mainlineGift[name] = true end
end
for tier, before in pairs(Mainline.gifts or {}) do
  mainlineGift[tier] = true
  for _, earlier in ipairs(before) do mainlineGift[earlier] = true end
end
Part.MAINLINE_GIFT = mainlineGift

local function ctx(self) return self:SeatContext() end
local function active(self)
  local s = ctx(self)
  return s and SeatContext.active(s) and s.personal and s.personal.attached
end

-- B10: run retail GiveGift (GiftLogic.lua:171-273) directly inside
-- AuthSink.withSeat + AuthSink.runHeadless for secondary/catch-up seats so
-- GiftResourceRecord, GiftRecord, GiftTextLinesOrderRecord, TextLinesRecord,
-- SpendResources (when pay=true), and return keepsake GiftPresentation /
-- NewKeepsakeItem (when keepsake=true) all come from retail code (zero clones).
local GIFT_HEADLESS_SINKS = {
  AddTimerBlock = true,
  RemoveTimerBlock = true,
  AddInputBlock = true,
  RemoveInputBlock = true,
  SetPlayerInvulnerable = true,
  SetPlayerVulnerable = true,
  AddPlayerImmuneToForce = true,
  RemovePlayerImmuneToForce = true,
  HideUseButton = true,
  FreezePlayerUnit = true,
  UnfreezePlayerUnit = true,
  MarkObjectiveComplete = true,
  ClearObjectives = true,
  RecordMapState = true,
  ReceivedGiftPresentation = true,
  ReceivedGiftPresentationPost = true,
  SelectCodexEntry = true,
  CheckCodexUnlock = true,
  SetAvailableUseText = true,
  SetStatusAnimationFromTextLines = true,
  PlayerReceivedGiftPresentation = true,
  CheckAchievement = true,
  ShowCombatUI = true,
}

local function runRetailGiftHeadless(self, seat, target, resource, amount, lines, opts)
  local g = rom.game
  opts = opts or {}
  local hero = self:SeatHero(seat)
  if type(hero) == "table" and hero.UntargetableFlags == nil then hero.UntargetableFlags = {} end
  local savedScreenState = g.ScreenState
  if savedScreenState == nil then g.ScreenState = {} end
  local savedReceiving, savedGifted = target.ReceivingGift, target.GiftedThisRun
  local savedGiftData
  if not opts.keepsake then
    savedGiftData = g.GiftData
    g.GiftData = {}
  end

  local extraSinks = {}
  for k, v in pairs(GIFT_HEADLESS_SINKS) do extraSinks[k] = v end
  if not opts.pay then extraSinks.SpendResources = true end

  local grantedKeepsake
  local ok, err = pcall(AuthSink.withSeat, self, seat, function()
    local beforeKeepsakes = {}
    if opts.keepsake and type(g.GameState.GiftPresentation) == "table" then
      for k, v in pairs(g.GameState.GiftPresentation) do if v then beforeKeepsakes[k] = true end end
    end
    self.giftPass = target
    local okRun, errRun = pcall(AuthSink.runHeadless, g, {
      hooks = type(self.Hooks) == "function" and self:Hooks() or nil,
      skipWaits = true,
      extraSinks = extraSinks,
      overrides = {
        PlayTextLines = function(_, _, tl)
          local tlName = type(tl) == "table" and tl.Name or nil
          if tlName then
            g.GameState.TextLinesRecord[tlName] = true
            if type(g.CurrentRun) == "table" and type(g.CurrentRun.TextLinesRecord) == "table" then
              g.CurrentRun.TextLinesRecord[tlName] = true
            end
          end
        end,
      },
    }, g.GiveGift, target, resource, amount, lines)
    self.giftPass = nil
    if not okRun then error(errRun, 0) end
    if opts.keepsake and type(g.GameState.GiftPresentation) == "table" then
      for k, v in pairs(g.GameState.GiftPresentation) do
        if v and not beforeKeepsakes[k] then grantedKeepsake = k; break end
      end
    end
  end)

  target.ReceivingGift, target.GiftedThisRun = savedReceiving, savedGifted
  if not opts.keepsake then g.GiftData = savedGiftData end
  if savedScreenState == nil then g.ScreenState = nil end
  if not ok then error(err, 0) end
  return grantedKeepsake
end

-- Gift records for a seat (returning offline seat catch-up or test): runs
-- retail GiveGift headlessly with payment and keepsake disabled.
function Game:GiftRecords(seat, npc, resource, amount, linesName)
  local target = { Name = npc, ObjectId = 0 }
  local lines = linesName and { Name = linesName } or { Name = "H2TGiftCatchUp" }
  runRetailGiftHeadless(self, seat, target, resource, amount, lines, { pay = false, keepsake = false })
end

local function findNpc(g, npc)
  if type(npc) == "table" then return npc end
  local id = tonumber(npc)
  for _, unit in pairs(type(g.ActiveEnemies) == "table" and g.ActiveEnemies or {}) do
    if type(unit) == "table" and (unit.ObjectId == id or unit.Name == npc or (g.GetGenusName and g.GetGenusName(unit) == npc)) then
      return unit
    end
  end
end

local function finish(self, result, extra)
  local last = { result = result }
  for k, v in pairs(extra or {}) do last[k] = v end
  self.giftLast = last
  self.giftCount = self.giftCount or {}
  self.giftCount[result] = (self.giftCount[result] or 0) + 1
  return last
end

-- gift <seat> <npc> <resource> [amount] (D037: the CLI and the gift menu's
-- choice reach this). Returns the result record, or nil and why.
function Game:TeamGift(seat, npc, resource, amount, chosenLines)
  local g = rom.game
  if not self.session or not Session.isAuthority(self.session) then return nil, "requires the authority" end
  if not active(self) then return nil, "seat context is off (no per-seat wallets)" end
  amount = amount or 1
  local target = findNpc(g, npc)
  if not target then return nil, "no npc " .. tostring(npc) .. " here" end
  if type(self:SeatHero(seat)) ~= "table" then return nil, "seat " .. seat .. " has no hero here" end
  local name = g.GetGenusName(target)
  local spending = { [resource] = amount }
  -- The tier retail would play, chosen in the giver's context (GiftLogic.lua:217).
  -- the dialogue the gift menu chose, or the one retail would choose (GiftLogic.lua:217)
  local lines = chosenLines or self:InSeatContext(seat, function()
    if not g.CanReceiveGift(target) then return nil end
    return g.GetRandomEligibleTextLines(target, target.GiftTextLineSets, g.GetNarrativeDataValue(target, "GiftTextLinePriorities"),
      { Spending = spending })
  end)
  if type(lines) ~= "table" then return finish(self, "refused", { reason = "no eligible gift dialogue", npc = name, seat = seat }) end
  local team = mainlineGift[lines.Name] == true
  local seats = team and self:OnlineSeats() or { seat }
  local short = {}
  for _, s in ipairs(seats) do
    for _, row in ipairs(self:WorldBuyShortfall(s, spending)) do short[#short + 1] = row end
  end
  if #short > 0 then
    return finish(self, "refused", { reason = "short", shortfall = short, npc = name, lines = lines.Name, team = team, seat = seat })
  end
  -- 2. the initiator: retail GiveGift (pays, records, plays; shared for the team)
  -- retail GiveGift runs as itself (the route below lets this one call through)
  -- (retail thread() resumes the task at once, Main.lua:413-418: the call
  -- reaches GiveGift before this returns, so the token never outlives it);
  -- a team gift's dialogue is shared (dialog's Game:RunSharedDialogue).
  self.giftPass = target
  if team and type(self.RunSharedDialogue) == "function" then
    self:RunSharedDialogue(seat, self.ThreadInSeatContext, self, seat, g.GiveGift, target, resource, amount, lines)
  else
    self:ThreadInSeatContext(seat, g.GiveGift, target, resource, amount, lines)
  end
  self.giftPass = nil
  local others, keepsakes = {}, {}
  if team then
    -- 3. every other online seat: retail GiveGift headlessly in its context
    -- (pays its share, writes gift/textlines records, and grants its return keepsake)
    for _, s in ipairs(seats) do
      if s ~= seat then
        local keepsake = runRetailGiftHeadless(self, s, target, resource, amount, lines,
          { pay = true, keepsake = target.GiftFunctionName == nil })
        if keepsake then keepsakes[#keepsakes + 1] = s .. ":" .. keepsake end
        others[#others + 1] = s
      end
    end
    -- 4. the ledger (dialog): the event of this dialogue carries the gift for the absent seats
    local events = self.talk and self.talk.mainline
    local event = type(events) == "table" and events[#events] or nil
    if event and event.name == lines.Name then
      event.gift = { npc = name, resource = resource, amount = amount, lines = lines.Name }
    end
  end
  return finish(self, "given", { npc = name, lines = lines.Name, team = team, seat = seat, others = others, keepsakes = keepsakes })
end

-- Retail GiveGift on the authority (the gift menu's choice, SelectGift ->
-- inventory screen -> GiveGift) goes through the same function as the CLI
-- (D037/D078): Game:TeamGift, which then lets its own retail call through.
function Game:RouteGiveGift(nextFn, target, resourceName, resourceQuantity, textLines, ...)
  if self.giftPass ~= nil and self.giftPass == target then
    self.giftPass = nil
    return nextFn(target, resourceName, resourceQuantity, textLines, ...)
  end
  local g = rom.game
  local seat = active(self) and #self:OnlineSeats() > 0 and self:SeatOfHero(SeatContext.taskHero(g)) or nil
  if not seat then return nextFn(target, resourceName, resourceQuantity, textLines, ...) end
  self.giftRouted = (self.giftRouted or 0) + 1
  return self:TeamGift(seat, target, resourceName, resourceQuantity, textLines)
end

function Game:GiftHooks()
  return { { "GiveGift", function(nextFn, ...) return self:RouteGiveGift(nextFn, ...) end } }
end

-- dialog's main story ledger (Game:TalkMainlineCatchUp): a seat offline at
-- the event gets its per-seat records now, without paying (D066 supplement).
-- A main story dialogue's own records are world (one copy, seen by all);
-- a gift's records are per seat.
function Game:TalkMainlinePerSeatWrite(seat, event)
  if not active(self) or type(event) ~= "table" then return false end
  local gift = event.gift
  if type(gift) ~= "table" then return false end
  self:GiftRecords(seat, gift.npc, gift.resource, gift.amount, gift.lines)
  self.giftCatchUp = (self.giftCatchUp or 0) + 1
  return true
end

function Game:GiftLine()
  local last = self.giftLast
  local text = "none"
  if last then
    text = ("%s npc=%s lines=%s team=%s by=%s others=%s keepsakes=%s reason=%s shortfall=%s"):format(last.result, tostring(last.npc),
      tostring(last.lines), tostring(last.team), tostring(last.seat), last.others and table.concat(last.others, ",") or "-",
      last.keepsakes and #last.keepsakes > 0 and table.concat(last.keepsakes, ",") or "-",
      tostring(last.reason or "-"), last.shortfall and table.concat(last.shortfall, ",") or "-")
  end
  local counts = {}
  for k, v in pairs(self.giftCount or {}) do counts[#counts + 1] = k .. "=" .. v end
  table.sort(counts)
  return ("teamGift last=%s counts=%s catchUp=%d"):format(text, #counts > 0 and table.concat(counts, ",") or "none", self.giftCatchUp or 0)
end

-- Console: gift <seat> <npc> <resource> [amount] | gift status.
function Game:TeamGiftCommand(words)
  local req = words[#words] and words[#words]:match("^req=([%w_%-]+)$")
  local n = req and #words - 1 or #words
  local tail = req and (" req=" .. req) or ""
  -- the request token ends the header line (the trio control channel matches it there)
  if words[2] == "status" and n == 2 then return "OK gift status" .. tail .. "\n  " .. self:GiftLine() end
  local seat, npc, resource, amount = tonumber(words[2] or ""), words[3], words[4], tonumber(words[5] or "1")
  if not seat or not npc or not resource or (n ~= 4 and n ~= 5) or not resource:match("^[%w_]+$") or not amount then
    return "ERR usage: gift <seat> <npc> <resource> [amount] | gift status" .. tail
  end
  local result, why = self:TeamGift(seat, npc, resource, amount)
  if not result then return "ERR gift seat=" .. seat .. " " .. tostring(why) .. tail end
  return ("OK gift seat=%d state=%s%s\n  %s"):format(seat, result.result, tail, self:GiftLine())
end

return Part
