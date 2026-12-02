-- Dialogue as state (D056) and the choice vote (D057) on the authority: the
-- binding to the stock narrative functions. Part of the Game class
-- (hack/game.lua); the state machine is authority/dialogue.lua.
--
-- Stock flow (Steam v1.143476 Content/Scripts, NarrativeLogic.lua):
--   PlayTextLines(source, textLines, args) 190   PlayingTextLines = true 243,
--                                                 false again 302
--   PlayTextLine(screen, textLines, ...) 350     TextLinesRecord written 356-362
--   DisplayTextLine(screen, source, line, ...) 652  one line on screen; waits
--     for NarrativeLineNextInput (no choices, 985-987) or
--     NarrativeLineChoiceInput (choices, 989-1006: NotifyResultsTable holds
--     the pressed choice component, screen.ChoiceIds in option order).
-- Both are global functions called by name, so a wrapper sees every
-- dialogue and every line. The authority's dialogue runs unchanged; its
-- state (who started it, the line shown, the choices and the vote) goes
-- into snap2 room.dlg, and the guest windows draw the same line
-- (client/dialogue_view.lua). Advancing and choosing reach the stock waiter
-- the way the stock AutoAdvanceNarration does (notifyExistingWaiters), with
-- the chosen component id in NotifyResultsTable for a choice.

local Session = import("protocol/session.lua")
local Messages = import("protocol/messages.lua")
local Dialogue = import("authority/dialogue.lua")
local SeatContext = import("hack/seat_context.lua")
local DialogueView = import("client/dialogue_view.lua")

local Part = { methods = {} }
local Game = Part.methods

-- Reach of a seat's NPC use without the NPC's own InteractDistance (P3's SeatUse).
Part.USE_REACH = 200
local NEXT = "NarrativeLineNextInput"
local CHOICE = "NarrativeLineChoiceInput"

function Game:TalkState()
  self.talk = self.talk or Dialogue.new()
  return self.talk
end

local function clock(self)
  return self.roomSyncClock and self.roomSyncClock() or os.clock()
end

local function tick(self)
  return self.roomSync and self.roomSync.tick or 0
end

local function name(value)
  return Messages.validResourceName(value) and value or nil
end

-- The seat's hero table (the primary hero for the host seat).
function Game:TalkSeatHero(seat)
  if seat == self.hostSeat then return self:PrimaryHero() end
  return self:BoundGuestUnit(seat)
end

function Game:TalkSeatOf(hero)
  if type(hero) ~= "table" then return nil end
  if hero == self:PrimaryHero() then return self.hostSeat end
  for seat in pairs(self.session and self.session.slots or {}) do
    if seat ~= self.hostSeat and self:BoundGuestUnit(seat) == hero then return seat end
  end
end

-- What the stock DisplayTextLine shows for `line` (NarrativeLogic.lua 655-703,
-- 801-868, 949-965): the speaker label, the text (help text id from the cue,
-- else the raw text), the portrait, the box, narration or speech, the choices
-- and what the line waits for.
function Part.lineInfo(g, source, line, parentLine)
  local info = {}
  local src = source
  if line.Source ~= nil then
    src = (g.EnemyData and g.EnemyData[line.Source]) or (g.LootData and g.LootData[line.Source])
      or (g.ConsumableData and g.ConsumableData[line.Source]) or source
  elseif line.UsePlayerSource and g.CurrentRun then
    src = g.CurrentRun.Hero
  end
  src = type(src) == "table" and src or {}
  info.speaker = name(line.SpeakerNameplateId or line.Speaker or src.Speaker or src.Name)
  local portrait = line.Portrait or src.Portrait
  if type(src.PortraitSwapMap) == "table" and portrait ~= nil then portrait = src.PortraitSwapMap[portrait] or portrait end
  info.portrait = (not line.SkipPortrait) and name(portrait) or nil
  local key, raw
  if line.Cue ~= nil then
    key = line.Cue ~= "/EmptyCue" and type(line.Cue) == "string" and line.Cue:sub(5) or line.Cue
    local has = type(g.HasDisplayName) == "function" and g.HasDisplayName({ Text = key })
    if not has then key, raw = nil, line.Text end
  elseif line.IgnoreRawText then
    key = line.Text
  else
    raw = line.Text
  end
  info.key = name(key)
  if not info.key and Messages.validRawText(raw or key) then info.raw = raw or key end
  info.narration = (portrait == nil or line.IsNarration or (type(parentLine) == "table" and parentLine.IsNarration)) and true or nil
  info.box = name(line.BoxAnimation or (not info.narration and src.BoxAnimation) or nil)
  if type(line.Choices) == "table" and #line.Choices > 0 then
    info.choices = {}
    for k, choice in ipairs(line.Choices) do
      if k > Messages.MAX_TALK_CHOICES then break end
      info.choices[k] = name(type(choice) == "table" and choice.ChoiceText) or ("Choice" .. k)
    end
    info.wait = "choice"
  elseif line.SkipDialogue then
    info.wait = "none"
  else
    info.wait = "advance"
  end
  -- A line the script itself advances (line.AutoAdvance, 977-978); the
  -- player setting AutoAdvanceNarration is not the line's.
  info.auto = line.AutoAdvance == true or nil
  return info
end

function Game:InstallDialogue()
  local g = rom.game
  if not self.session or not Session.isAuthority(self.session) then return end
  if not self.talkPlayHook and type(g.PlayTextLines) == "function" then
    local original = g.PlayTextLines
    self.talkPlayHook = true
    -- Reload replaces this instance's methods while the wrapper stays installed.
    g.PlayTextLines = function(...) return self:TalkPlay(original, ...) end
  end
  -- The authority window's own player setting AutoAdvanceNarration
  -- (NarrativeLogic.lua:977-978 starts AutoAdvanceNarration for it) would move
  -- every line on without its initiator (D057-1; live run 2: the server
  -- profile has it on). With a player server only the line's own AutoAdvance runs.
  if not self.talkAutoHook and type(g.AutoAdvanceNarration) == "function" then
    local original = g.AutoAdvanceNarration
    self.talkAutoHook = true
    g.AutoAdvanceNarration = function(...) return self:TalkAutoAdvance(original, ...) end
  end
  if not self.talkLineHook and type(g.DisplayTextLine) == "function" then
    local original = g.DisplayTextLine
    self.talkLineHook = true
    g.DisplayTextLine = function(...) return self:TalkLine(original, ...) end
  end
end

-- The stock PlayTextLines. A call while one plays is queued by stock (its
-- own line 228): it is part of the running dialogue.
function Game:TalkPlay(original, source, textLines, args, ...)
  local g = rom.game
  if g.PlayingTextLines == true or type(textLines) ~= "table" then return original(source, textLines, args, ...) end
  local t = self:TalkState()
  local run = g.CurrentRun
  local seat = self.talkUser or self:TalkSeatOf(run and run.Hero) or self.hostSeat
  local mine = Dialogue.start(t, name(textLines.Name) or "Unnamed", seat,
    type(source) == "table" and name(source.Name) or nil, clock(self), tick(self))
  local results = table.pack(pcall(original, source, textLines, args, ...))
  if t.current == mine then Dialogue.finish(t, clock(self), tick(self)) end
  if not results[1] then error(results[2], 0) end
  return table.unpack(results, 2, results.n)
end

-- The stock AutoAdvanceNarration thread of the current line: runs for a line
-- the script marks AutoAdvance, or without a player server (stock single
-- player); otherwise the line waits for its initiator (counted autoSkipped).
function Game:TalkAutoAdvance(original, ...)
  local t = self.talk
  local line = t and t.line
  if self.roomSyncClock and t and t.current and not (line and line.auto) then
    t.counts.autoSkipped = (t.counts.autoSkipped or 0) + 1
    return
  end
  return original(...)
end

-- The stock DisplayTextLine: one line on screen until it is advanced/chosen.
function Game:TalkLine(original, screen, source, line, parentLine, ...)
  local t = self.talk
  if not t or not t.current or type(line) ~= "table" then return original(screen, source, line, parentLine, ...) end
  local ok, info = pcall(Part.lineInfo, rom.game, source, line, parentLine)
  if not ok then info = { wait = line.Choices and "choice" or "advance", choices = line.Choices and {} or nil } end
  local shown = Dialogue.showLine(t, info, clock(self), tick(self), config and config.exitVoteSeconds)
  if shown then shown.screen = screen end
  local results = table.pack(pcall(original, screen, source, line, parentLine, ...))
  if shown and t.line == shown then Dialogue.lineDone(t, clock(self), tick(self)) end
  if not results[1] then error(results[2], 0) end
  return table.unpack(results, 2, results.n)
end

-- Delivers a decided advance or choice once the stock line waits for it.
function Game:DeliverTalk()
  local t = self.talk
  local p = t and Dialogue.take(t)
  if not p then return end
  local g = rom.game
  local event = p.kind == "advance" and NEXT or CHOICE
  if type(g.HasWaitUntil) ~= "function" or not g.HasWaitUntil(event) then
    p.waiting = (p.waiting or 0) + 1 -- the stock line is not listening yet (input delay)
    return
  end
  if p.kind == "choice" then
    local ids = p.line.screen and p.line.screen.ChoiceIds
    local id = type(ids) == "table" and ids[p.k]
    if id == nil then p.failed = "no choice component " .. tostring(p.k); return end
    g.NotifyResultsTable[event] = id
  end
  Dialogue.delivered(t, p, clock(self), tick(self))
  g.notifyExistingWaiters(event)
end

-- Once per update (Game:Step).
function Game:UpdateTalk()
  local t = self.talk
  if not t then return end
  if t.current then Dialogue.update(t, self:ExitVoteOnline(), clock(self), tick(self)) end
  self:DeliverTalk()
end

-- seat: 1..maxPlayers; op: advance | vote (choose is vote); k: option.
-- source: cli | guest | button. Returns the status or nil and why.
function Game:Talk(seat, op, k, source)
  local t = self:TalkState()
  local now, tk = clock(self), tick(self)
  local status, why
  if op == "advance" then
    status, why = Dialogue.advance(t, seat, self:ExitVoteOnline())
  elseif op == "vote" or op == "choose" then
    status, why = Dialogue.vote(t, seat, k, self:ExitVoteOnline(), now, tk)
  else
    why = "unknown op " .. tostring(op)
  end
  t.requests = t.requests or {}
  t.requests[seat] = { op = op, k = k, source = source or "cli", status = status, why = why, at = now, tick = tk,
    n = ((t.requests[seat] and t.requests[seat].n) or 0) + 1 }
  if status then self:DeliverTalk() end
  return status, why
end

-- Audit B #5 / D047-3: during a dialogue every seat's input is blocked (the
-- stock blocks its one player with AddInputBlock "PlayTextLines").
function Game:TalkBlocks(seat)
  return self.talk ~= nil and self.talk.current ~= nil
end

function Game:TalkView(maxPlayers)
  if not self.talk then return nil end
  return Dialogue.view(self.talk, clock(self), maxPlayers)
end

-- The stock NPCs of the loaded room a seat can use (stock OnUsedFunctionName
-- UseNPC, NPCData.lua NPC_Neutral), nearest first within reach.
function Game:TalkNpc(seat, target)
  local g = rom.game
  local hero = self:TalkSeatHero(seat)
  if type(hero) ~= "table" or not hero.ObjectId then return nil, "seat " .. tostring(seat) .. " has no hero here" end
  local x, y = self:location(hero.ObjectId)
  if not x then return nil, "seat hero has no location" end
  local best, bestDistance, named
  for id, unit in pairs(type(g.ActiveEnemies) == "table" and g.ActiveEnemies or {}) do
    if type(unit) == "table" and unit.ObjectId == id and unit.OnUsedFunctionName == "UseNPC"
      and (target == nil or target == id or target == unit.Name) then
      named = unit
      local ox, oy = self:location(id)
      if ox then
        local distance = math.sqrt((ox - x) ^ 2 + (oy - y) ^ 2)
        local reach = unit.InteractDistance or (unit.NextInteractLines and unit.NextInteractLines.InteractDistance)
          or Part.USE_REACH
        if distance <= reach and (not bestDistance or distance < bestDistance) then best, bestDistance = unit, distance end
      end
    end
  end
  if best then return best, bestDistance end
  if named and target ~= nil then return nil, "npc " .. tostring(named.Name) .. " is out of reach of seat " .. tostring(seat) end
  return nil, target and ("no npc " .. tostring(target) .. " in this room") or "no npc in reach"
end

-- The stock OnUsed handler for an NPC (InteractLogic.lua 303-353: RecordUse,
-- OnUseEvents, OnUsedGameStateRequirements, OnUsedFunctionName = UseNPC with
-- the user), run as the seat uses it: a stock thread in the seat's context
-- (D047, D057 "NPC 对话在交互方席位上下文里跑原版流程"), so the dialogue's
-- hero is that seat's and the dialogue's initiator is that seat.
function Game:UseNpc(seat, npc)
  local g = rom.game
  local run = g.CurrentRun
  local hero = self:TalkSeatHero(seat)
  if type(run) ~= "table" or type(hero) ~= "table" then return nil, "no run or seat hero" end
  if g.PlayingTextLines == true or (self.talk and self.talk.current) then return nil, "a dialogue is playing" end
  if type(g.thread) ~= "function" or type(g.CallFunctionName) ~= "function" then return nil, "stock thread unavailable" end
  local function onUsed()
    if not npc.ManualRecordUse and npc.ObjectId ~= nil and type(g.RecordUse) == "function" then g.RecordUse(npc.ObjectId, npc.Name) end
    if type(g.RunEventsGeneric) == "function" then g.RunEventsGeneric(npc.OnUseEvents, npc) end
    if npc.OnUsedGameStateRequirements == nil or g.IsGameStateEligible(npc, npc.OnUsedGameStateRequirements) then
      if npc.UseSound ~= nil then g.PlaySound({ Name = npc.UseSound, Id = npc.ObjectId }) end
      if npc.OnUsedFunctionName ~= nil then g.CallFunctionName(npc.OnUsedFunctionName, npc, npc.OnUsedFunctionArgs, hero) end
      if npc.NotifyName ~= nil then g.notifyExistingWaiters(npc.NotifyName) end
    elseif npc.OnUsedFailedPresentation ~= nil then
      g.CallFunctionName(npc.OnUsedFailedPresentation, npc, npc.OnUsedFailedPresentationArgs, hero)
    end
  end
  local t = self:TalkState()
  local before = t.serial
  local s = self:SeatContext()
  self.talkUser = seat
  local ok, err = pcall(function()
    if SeatContext.active(s) and run.Hero ~= hero then
      SeatContext.scoped(s, run, hero, g.thread, onUsed)
    else
      g.thread(onUsed)
    end
  end)
  self.talkUser = nil
  t.lastUse = { seat = seat, npc = npc.Name, id = npc.ObjectId, ok = ok, error = not ok and tostring(err) or nil,
    started = t.serial ~= before, at = clock(self), tick = tick(self) }
  if not ok then return nil, "use failed: " .. tostring(err) end
  return t.serial ~= before and "started" or "used"
end

-- A seat's Use (P3 owns the full version: loot, exit doors; this branch adds
-- the NPC case and is merged into P3's function). target: an NPC id or stock
-- name (CLI), nil = the nearest in reach (the Use press).
function Game:SeatUse(seat, target)
  local npc, why = self:TalkNpc(seat, target)
  if not npc then return nil, why end
  local status, reason = self:UseNpc(seat, npc)
  return status and ("npc " .. npc.Name .. " " .. status) or nil, reason
end

-- The authority window's own buttons (reload.lua ImGui), only with a player
-- server and a seat of its own: the same Game:Talk as the CLI. The stock
-- dialogue itself is on this window already.
function Game:DrawTalk(ui)
  if not self.roomSyncClock or not self.session or not self.session.slots[self.hostSeat] then return end
  self.talkButtons = self.talkButtons or DialogueView.new()
  self.talkButtons.dlg, self.talkButtons.seat = self:TalkView(Session.capacity(self.session)), self.hostSeat
  DialogueView.draw(self.talkButtons, ui, function(op, k) return self:Talk(self.hostSeat, op, k, "button") end)
end

function Game:TalkLines()
  local t = self.talk
  local lines = Dialogue.lines(t, clock(self), Session.capacity(self.session))
  local requests = t and t.requests or {}
  local seats = {}
  for seat in pairs(requests) do seats[#seats + 1] = seat end
  table.sort(seats)
  for _, seat in ipairs(seats) do
    local r = requests[seat]
    lines[#lines + 1] = ("talkRequest seat=%d n=%d op=%s k=%s source=%s status=%s why=%s tick=%s"):format(seat, r.n,
      r.op, tostring(r.k or "none"), r.source, tostring(r.status or "rejected"),
      r.why and (tostring(r.why):gsub("%s", "_")) or "none", tostring(r.tick))
  end
  local use = t and t.lastUse
  if use then
    lines[#lines + 1] = ("talkUse seat=%d npc=%s id=%s ok=%s started=%s tick=%s error=%s"):format(use.seat,
      tostring(use.npc), tostring(use.id), tostring(use.ok), tostring(use.started), tostring(use.tick),
      use.error and use.error:gsub("%s", "_"):sub(1, 120) or "none")
  end
  local p = t and t.pending
  if p and not p.taken then
    lines[#lines + 1] = ("talkPending kind=%s k=%s waiting=%d failed=%s"):format(p.kind, tostring(p.k or "none"),
      p.waiting or 0, p.failed and p.failed:gsub("%s", "_") or "none")
  end
  local g = rom.game
  local function waiting(event) return type(g.HasWaitUntil) == "function" and g.HasWaitUntil(event) == true end
  lines[#lines + 1] = ("talkStock playing=%s hooks=%s,%s blockedInputs=%d waitNext=%s waitChoice=%s"):format(
    tostring(g.PlayingTextLines == true), tostring(self.talkPlayHook == true), tostring(self.talkLineHook == true),
    self.talkBlockedInputs or 0, tostring(waiting(NEXT)), tostring(waiting(CHOICE)))
  return lines
end

-- Console: talk use <seat> [npc] | talk advance <seat> | talk vote|choose <seat> <k>
-- | talk status [req=<token>]. Only the host seat advances or votes through the
-- control queue; a guest seat does it from its own client (talk message).
function Game:TalkCommand(words)
  local req = words[#words] and words[#words]:match("^req=([%w_%-]+)$")
  local n = req and #words - 1 or #words
  local tail = req and (" req=" .. req) or ""
  local verb = words[2]
  local function reply(head)
    local out = { head .. tail }
    for _, line in ipairs(self:TalkLines()) do out[#out + 1] = "  " .. line end
    return table.concat(out, "\n")
  end
  if verb == "status" and n == 2 then return reply("OK talk status") end
  local seat = tonumber((words[3] or ""):match("^[1-9]%d*$") or "")
  local usage = "ERR usage: talk use <seat> [npc] | talk advance <seat> | talk vote <seat> <k> | talk status" .. tail
  if not seat then return usage end
  if verb == "use" and (n == 3 or n == 4) then
    local target = words[4] and (tonumber(words[4]:match("^%d+$") or "") or words[4]:match("^[%w_]+$")) or nil
    if n == 4 and not target then return usage end
    local status, why = self:SeatUse(seat, target)
    if not status then return reply("ERR talk use seat=" .. seat .. " " .. tostring(why)) end
    return reply("OK talk use seat=" .. seat .. " status=" .. status)
  end
  local k = verb ~= "advance" and n == 4 and tonumber((words[4] or ""):match("^%d+$") or "") or nil
  if not ((verb == "advance" and n == 3) or ((verb == "vote" or verb == "choose") and k)) then return usage end
  if seat ~= self.hostSeat then
    return "ERR talk " .. verb .. " seat=" .. seat .. " is a guest seat: it talks from its own client" .. tail
  end
  local status, why = self:Talk(seat, verb, k, "cli")
  local request = "talk " .. verb .. " seat=" .. seat .. (k and (" k=" .. k) or "")
  if not status then return reply("ERR " .. request .. " " .. tostring(why)) end
  return reply("OK " .. request .. " status=" .. status)
end

return Part
