-- NPC dialogue as state (D056/D063, each seat on its own) and the main story
-- choice vote (D057) on the authority: the binding to the stock narrative functions. Part of the Game class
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
-- dialogue and every line. The authority's dialogue runs unchanged in its
-- talker's task; its state (the talker, the line shown, the choices and a
-- main story vote) goes into snap2 room.dlg, one entry per talking seat, and
-- the talker's guest window draws it (client/dialogue_view.lua). Advancing and choosing reach the stock waiter
-- the way the stock AutoAdvanceNarration does (notifyExistingWaiters), with
-- the chosen component id in NotifyResultsTable for a choice.

local Session = import("protocol/session.lua")
local Messages = import("protocol/messages.lua")
local Dialogue = import("authority/dialogue.lua")
local SeatContext = import("hack/seat_context.lua")
local Hooks = import("hack/hooks.lua")
local Mainline = import("gameplay/mainline_choices.lua")

local Part = { methods = {} }
local Game = Part.methods

-- Reach of a seat's NPC use without the NPC's own InteractDistance (SeatUse's USE_REACH).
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

-- The lowest online seat (no host seat, D049).
local function lowestOnline(self)
  return self:ExitVoteOnline()[1]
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

-- Registry hooks (owner "talk", Game:InstallHooks, hack/hooks.lua).
-- D063: every seat talks on its own, several at once. The stock narrative was
-- written for one player, so the globals it shares are kept per seat here:
--   PlayTextLines      the talker (the seat of the running task's hero, or the
--                      seat whose Use started it) opens its own session; a
--                      second dialogue of another seat is not queued behind
--                      this one (PlayingTextLines is reset for the call and
--                      kept as "some seat talks" afterwards).
--   waitUntil          NarrativeLineNextInput / NarrativeLineChoiceInput of a
--                      dialogue task wait under <event>#<seat>, so advancing
--                      or choosing wakes that seat's line only.
--   AddInputBlock, RemoveInputBlock, FreezePlayerUnit, UnfreezePlayerUnit
--                      called in a dialogue task (any flag: PlayTextLines, the
--                      dialogue screen's "Dialog", line functions): engine-wide
--                      (the one engine player's controls) and would stop the
--                      stock seat whoever talks; with a player server the
--                      talker is blocked through Game:SeatInputBlock (reason talk).
--   AutoAdvanceNarration  the authority's own player setting would move every
--                      line on without its talker (live run 2: the server
--                      profile has it on); only a line the script marks
--                      AutoAdvance advances by itself, for its seat.
-- Without a player server (stock single player) every hook passes through.
function Game:TalkHooks()
  -- Every engine-wide freeze or input block of a dialogue task (PlayTextLines' own
  -- "PlayTextLines", the dialogue screen's OnScreenOpened FreezePlayerUnit("Dialog"),
  -- UILogic.lua:611, and whatever its line functions add) stops the one engine
  -- player, i.e. the stock seat, whoever talks (live run 12). The talker is
  -- blocked through SeatInputBlock instead.
  local function block(nextFn, name, args, ...)
    if self.roomSyncClock and self:TalkTaskSeat() then
      local t = self:TalkState()
      t.counts["engineBlockSkipped"] = (t.counts["engineBlockSkipped"] or 0) + 1
      return
    end
    return nextFn(args, ...)
  end
  return {
    { "PlayTextLines", function(nextFn, ...) return self:TalkPlay(nextFn, ...) end },
    { "DisplayTextLine", function(nextFn, ...) return self:TalkLine(nextFn, ...) end },
    { "AutoAdvanceNarration", function(nextFn, ...) return self:TalkAutoAdvance(nextFn, ...) end },
    { "waitUntil", function(nextFn, event, ...)
      if (event == NEXT or event == CHOICE) and self.talkCo then
        local seat = self.talkCo[coroutine.running()]
        if seat then event = event .. "#" .. seat end
      end
      return nextFn(event, ...)
    end },
    { "AddInputBlock", function(nextFn, args, ...) return block(nextFn, "AddInputBlock", args, ...) end },
    { "RemoveInputBlock", function(nextFn, args, ...) return block(nextFn, "RemoveInputBlock", args, ...) end },
    { "FreezePlayerUnit", function(nextFn, flag, ...) return block(nextFn, "FreezePlayerUnit", flag, ...) end },
    { "UnfreezePlayerUnit", function(nextFn, flag, ...) return block(nextFn, "UnfreezePlayerUnit", flag, ...) end },
  }
end

-- The seat whose dialogue task is running now (nil outside one).
function Game:TalkTaskSeat()
  return self.talkCo and self.talkCo[coroutine.running()] or nil
end

-- D064 team events (perseat): a dialogue `seat` starts inside fn is shared:
-- every seat watches it and is blocked, only that seat moves it on.
function Game:RunSharedDialogue(seat, fn, ...)
  self.talkSharedNext = seat
  local results = table.pack(pcall(fn, ...))
  self.talkSharedNext = nil
  if not results[1] then error(results[2], 0) end
  return table.unpack(results, 2, results.n)
end

-- Main story choice (D063): the choice result is read by a main story gate
-- (gameplay/mainline_choices.lua from the static check
-- docs/research/dialogue-choice-gates.md), or a test marked it (talk mainline).
-- A main story dialogue's choices are voted as well.
function Game:TalkMainline(textLinesName)
  if textLinesName == nil then return false end
  if self.talkMainlineTest and self.talkMainlineTest[textLinesName] ~= nil then return self.talkMainlineTest[textLinesName] end
  return Mainline.choices[textLinesName] == true or self:TalkMainlineDialogue(textLinesName)
end

-- Main story dialogue (D066): M0 reads its TextLinesRecord (static list), or a
-- test marked it. Started at an NPC, it gathers the team, then plays shared.
function Game:TalkMainlineDialogue(textLinesName)
  if textLinesName == nil then return false end
  if self.talkMainlineTest and self.talkMainlineTest[textLinesName] ~= nil then return self.talkMainlineTest[textLinesName] end
  return Mainline.dialogues[textLinesName] == true or Mainline.gifts[textLinesName] ~= nil
end

-- The one "in reach" test of a seat's Use (p5use hack/seat_use.lua exports
-- Game:SeatInUseReach; until it is merged, the same rule here: the NPC's or
-- its queued line's retail InteractDistance, else 200; merging p5use keeps
-- its function and drops this one). Returns in-reach, distance, reach.
function Game:SeatInUseReach(seat, object)
  local hero = self:SeatHero(seat)
  if type(hero) ~= "table" or not hero.ObjectId or type(object) ~= "table" or not object.ObjectId then return false end
  local x, y = self:location(hero.ObjectId)
  local ox, oy = self:location(object.ObjectId)
  local reach = object.InteractDistance or (type(object.NextInteractLines) == "table" and object.NextInteractLines.InteractDistance)
    or Part.USE_REACH
  if not x or not ox then return false, nil, reach end
  local distance = math.sqrt((ox - x) ^ 2 + (oy - y) ^ 2)
  return distance <= reach, distance, reach
end

-- D066: why each seat is awaited by the gathering at `npc` (ok | talking | far | offline).
function Game:TalkGatherReasons(npc)
  local reasons = {}
  local online = {}
  for _, seat in ipairs(self:ExitVoteOnline()) do online[seat] = true end
  for seat in pairs(self.session and self.session.slots or {}) do
    if not online[seat] then reasons[seat] = "offline"
    elseif self.talk and Dialogue.playing(self.talk, seat) then reasons[seat] = "talking"
    elseif not self:SeatInUseReach(seat, npc) then reasons[seat] = "far"
    else reasons[seat] = "ok" end
  end
  return reasons
end

-- D066 ledger of main story events: who was online, what it wrote, which of
-- that is per seat (gameplay/mainline_choices.lua perSeat). A seat offline at
-- the event gets its per-seat records when it takes its seat again
-- (Game:TalkMainlineCatchUp; perseat writes them, Game.TalkMainlinePerSeatWrite);
-- no resource is taken from it (gifts and world purchases charge the seats
-- online at the time).
function Game:TalkMainlineEventStart(seat, textLinesName)
  local t = self:TalkState()
  t.mainline = t.mainline or {}
  local online, present, absent = {}, {}, {}
  for _, s in ipairs(self:ExitVoteOnline()) do online[s] = true end
  for s in pairs(self.session and self.session.slots or {}) do
    if online[s] then present[#present + 1] = s else absent[#absent + 1] = s end
  end
  table.sort(present); table.sort(absent)
  local kind = Mainline.gifts[textLinesName] ~= nil and "gift" or "dialogue"
  local event = { id = #t.mainline + 1, name = textLinesName, talker = seat, kind = kind, present = present, absent = absent,
    perSeat = Mainline.perSeat[kind] or {}, applied = {}, startTick = tick(self) }
  t.mainline[#t.mainline + 1] = event
  return event
end

function Game:TalkMainlineEventEnd(event)
  local g = rom.game
  local gs = g.GameState or {}
  event.records = {}
  if type(gs.TextLinesRecord) == "table" and gs.TextLinesRecord[event.name] then
    event.records[#event.records + 1] = "TextLinesRecord." .. event.name
  end
  local choice = type(gs.TextLinesChoiceRecord) == "table" and gs.TextLinesChoiceRecord[event.name]
  if choice then event.records[#event.records + 1] = "TextLinesChoiceRecord." .. event.name .. "=" .. tostring(choice) end
  event.endTick = tick(self)
end

-- A seat that comes back online: the main story events it missed, once each.
-- Returns the events handed over.
function Game:TalkMainlineCatchUp(seat)
  local t = self.talk
  local out = {}
  for _, event in ipairs(t and t.mainline or {}) do
    local missed = false
    for _, s in ipairs(event.absent) do if s == seat then missed = true end end
    if missed and event.endTick and not event.applied[seat] then
      if type(self.TalkMainlinePerSeatWrite) == "function" then self:TalkMainlinePerSeatWrite(seat, event) end
      event.applied[seat] = tick(self)
      t.counts.catchUp = (t.counts.catchUp or 0) + 1
      out[#out + 1] = event
    end
  end
  return out
end

-- D066: a main story dialogue started at an NPC waits in its talker's retail
-- task until the team is gathered (Game:UpdateTalk decides). Returns true to
-- play it (shared), false when it was cancelled or another gathering runs.
function Game:TalkGather(seat, source, textLines)
  local g = rom.game
  local t = self:TalkState()
  local gt, why = Dialogue.gatherStart(t, seat, name(source.Name) or "NPC", source.ObjectId,
    name(textLines.Name) or "Unnamed", clock(self), tick(self))
  if not gt then
    t.counts.gatherRefused = (t.counts.gatherRefused or 0) + 1
    t.lastGatherRefused = why
    self.talkRestore = { npc = source, lines = textLines }
    return false
  end
  gt.source, gt.lines = source, textLines
  Dialogue.gatherUpdate(t, self:TalkGatherReasons(source), clock(self), tick(self))
  while not gt.result do g.wait(0.1) end
  Dialogue.gatherEnd(t)
  if gt.result ~= "ready" then
    -- Cancelled: the stock UseNPC drops NextInteractLines when this returns; put the line back next step.
    self.talkRestore = { npc = source, lines = textLines }
    return false
  end
  return true
end

-- The stock PlayTextLines in the talker's task. A call while the same seat's
-- dialogue plays is queued by stock (its own line 228) and stays part of it.
function Game:TalkPlay(original, source, textLines, args, ...)
  local g = rom.game
  if type(textLines) ~= "table" then return original(source, textLines, args, ...) end
  local t = self:TalkState()
  local run = g.CurrentRun
  local co = coroutine.running()
  local seat = (self.talkCo and self.talkCo[co]) or self.talkUser or self:SeatOfHero(run and run.Hero)
    or self:RepresentativeSeat() or lowestOnline(self)
  if seat == nil or Dialogue.playing(t, seat) then return original(source, textLines, args, ...) end
  local shared = self.talkSharedNext == seat
  -- D066: a main story dialogue a seat starts at an NPC gathers the team first, then plays shared.
  if self.roomSyncClock and self.talkUser == seat and type(source) == "table" and source.ObjectId
    and self:TalkMainlineDialogue(textLines.Name) then
    if not self:TalkGather(seat, source, textLines) then return nil end
    shared = true
  end
  local event = shared and self:TalkMainlineDialogue(textLines.Name) and self:TalkMainlineEventStart(seat, textLines.Name) or nil
  local mine = Dialogue.start(t, seat, name(textLines.Name) or "Unnamed",
    type(source) == "table" and name(source.Name) or nil, clock(self), tick(self), shared)
  self.talkCo = self.talkCo or setmetatable({}, { __mode = "k" })
  local outer = self.talkCo[co]
  self.talkCo[co] = seat
  -- Another seat's dialogue must not queue this one (stock 227-230).
  if self.roomSyncClock then g.PlayingTextLines = false end
  local results = table.pack(pcall(original, source, textLines, args, ...))
  self.talkCo[co] = outer
  local s = Dialogue.session(t, seat)
  if s and s.current == mine then Dialogue.finish(t, seat, clock(self), tick(self)) end
  if event then self:TalkMainlineEventEnd(event) end
  if self.roomSyncClock and Dialogue.anyPlaying(t) then g.PlayingTextLines = true end
  if not results[1] then error(results[2], 0) end
  return table.unpack(results, 2, results.n)
end

-- The seat of a dialogue screen (the stock screen table of PlayTextLines).
local function screenSeat(t, screen)
  for seat, s in pairs(t and t.sessions or {}) do
    if s.current and s.screen == screen then return seat end
  end
end

-- The stock AutoAdvanceNarration thread of a line: with a player server only
-- a line the script marks AutoAdvance moves on by itself (stock 1103-1115:
-- after its voice cue, or 3 s for /EmptyCue), for its own seat.
function Game:TalkAutoAdvance(original, screen, source, cue, ...)
  local t = self.talk
  if not self.roomSyncClock or not t then return original(screen, source, cue, ...) end
  local seat = screenSeat(t, screen)
  local s = seat and Dialogue.session(t, seat)
  local line = s and s.line
  if not (line and line.auto) then
    t.counts.autoSkipped = (t.counts.autoSkipped or 0) + 1
    return
  end
  local g = rom.game
  if cue ~= nil then
    if cue == "/EmptyCue" then g.wait(3.0, g.NarrativeThreadName) else g.waitUntil(cue) end
  end
  if s.line == line and not line.advanced then
    line.advanced = seat
    s.pending = { kind = "advance", line = line, seat = seat, by = "auto" }
    self:DeliverTalk()
  end
end

-- The stock DisplayTextLine in the talker's task: one line until it is advanced or chosen.
function Game:TalkLine(original, screen, source, line, parentLine, ...)
  local t = self.talk
  local seat = self:TalkTaskSeat()
  if not t or not seat or not Dialogue.playing(t, seat) or type(line) ~= "table" then
    return original(screen, source, line, parentLine, ...)
  end
  local ok, info = pcall(Part.lineInfo, rom.game, source, line, parentLine)
  if not ok then info = { wait = line.Choices and "choice" or "advance", choices = line.Choices and {} or nil } end
  local mainline = info.wait == "choice" and self:TalkMainline(type(parentLine) == "table" and parentLine.Name or nil)
  local shown = Dialogue.showLine(t, seat, info, clock(self), tick(self), config and config.exitVoteSeconds, mainline)
  local s = Dialogue.session(t, seat)
  if shown then shown.screen = screen; s.screen = screen end
  local results = table.pack(pcall(original, screen, source, line, parentLine, ...))
  if shown and s.line == shown then Dialogue.lineDone(t, seat, clock(self), tick(self)) end
  if not results[1] then error(results[2], 0) end
  return table.unpack(results, 2, results.n)
end

-- Delivers each decided advance or choice once that seat's stock line waits
-- for it (its <event>#<seat>).
function Game:DeliverTalk()
  local t = self.talk
  if not t then return end
  local g = rom.game
  for _, p in ipairs(Dialogue.take(t)) do
    local base = p.kind == "advance" and NEXT or CHOICE
    local event = base .. "#" .. p.seat
    if type(g.HasWaitUntil) ~= "function" or not g.HasWaitUntil(event) then
      p.waiting = (p.waiting or 0) + 1 -- the stock line is not listening yet (input delay)
    else
      local ready = true
      if p.kind == "choice" then
        local ids = p.line.screen and p.line.screen.ChoiceIds
        local id = type(ids) == "table" and ids[p.k]
        if id == nil then p.failed = "no choice component " .. tostring(p.k); ready = false
        else g.NotifyResultsTable[base] = id end
      end
      if ready then
        Dialogue.delivered(t, p, clock(self), tick(self))
        g.notifyExistingWaiters(event)
      end
    end
  end
end

-- Once per update (Game:Step).
function Game:UpdateTalk()
  local t = self.talk
  if not t then return end
  -- D066: seats back online get the main story events they missed.
  local online = {}
  for _, s in ipairs(self:ExitVoteOnline()) do online[s] = true end
  for s in pairs(online) do
    if t.onlinePrev and not t.onlinePrev[s] then self:TalkMainlineCatchUp(s) end
  end
  t.onlinePrev = online
  local gt = t.gather
  if gt and not gt.result and gt.source then
    Dialogue.gatherUpdate(t, self:TalkGatherReasons(gt.source), clock(self), tick(self))
  end
  -- A cancelled or refused main story dialogue goes back to its NPC (stock SetNextInteractLines).
  local restore = self.talkRestore
  if restore and not (t.gather and not t.gather.result) then
    self.talkRestore = nil
    local g = rom.game
    if restore.npc.NextInteractLines ~= restore.lines and type(g.SetNextInteractLines) == "function" then
      restore.npc.NextInteractLines = nil
      pcall(g.SetNextInteractLines, restore.npc, restore.lines)
      t.counts.restored = (t.counts.restored or 0) + 1
    end
  end
  if Dialogue.anyPlaying(t) then
    Dialogue.update(t, self:ExitVoteOnline(), clock(self), tick(self))
    -- "Some seat talks" for the stock readers of PlayingTextLines (a seat's stock end set it false).
    if self.roomSyncClock then rom.game.PlayingTextLines = true end
  end
  self:DeliverTalk()
end

-- seat: 1..maxPlayers; op: advance | vote (choose is vote); k: option.
-- source: cli | guest. Returns the status or nil and why.
function Game:Talk(seat, op, k, source)
  local t = self:TalkState()
  local now, tk = clock(self), tick(self)
  local status, why
  if op == "advance" then
    status, why = Dialogue.advance(t, seat, self:ExitVoteOnline())
  elseif op == "cancel" then
    status, why = Dialogue.gatherCancel(t, seat, now, tk)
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

-- Audit B #5, D063: a dialogue blocks its talker only; a shared dialogue
-- (D064) blocks every seat. The reason talk of Game:SeatInputBlock.
function Game:TalkBlocks(seat)
  local t = self.talk
  return t ~= nil and (Dialogue.playing(t, seat) or Dialogue.sharedPlaying(t))
end

function Game:TalkView(maxPlayers)
  if not self.talk then return nil end
  return Dialogue.view(self.talk, clock(self), maxPlayers)
end

-- snap2 room.gat (D066).
function Game:TalkGatherView(maxPlayers)
  if not self.talk then return nil end
  return Dialogue.gatherView(self.talk, maxPlayers)
end

-- The stock NPCs of the loaded room a seat can use (stock OnUsedFunctionName
-- UseNPC, NPCData.lua NPC_Neutral), nearest first within reach.
function Game:TalkNpc(seat, target)
  local g = rom.game
  local hero = self:SeatHero(seat)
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
  local hero = self:SeatHero(seat)
  if type(run) ~= "table" or type(hero) ~= "table" then return nil, "no run or seat hero" end
  -- D063: other seats may be talking; this seat may not start a second dialogue of its own.
  if self.talk and Dialogue.playing(self.talk, seat) then return nil, "seat " .. seat .. " is in a dialogue" end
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
  -- The OnUsed body (and the eligibility checks of UseNPC / PlayTextLines, D064)
  -- runs in the seat's context: a stock thread started inside the seat's scope.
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
  -- D066: a main story dialogue waits for the team first.
  if t.gather and not t.gather.result and t.gather.by == seat and t.gather.id > before then return "gathering" end
  return t.serial ~= before and "started" or "used"
end

function Game:TalkLines()
  local t = self.talk
  local lines = Dialogue.lines(t, clock(self), Session.capacity(self.session))
  lines[#lines + 1] = Dialogue.gatherLine(t, Session.capacity(self.session))
  for _, event in ipairs(t and t.mainline or {}) do
    local applied = {}
    for s, at in pairs(event.applied) do applied[#applied + 1] = s .. "@" .. at end
    table.sort(applied)
    lines[#lines + 1] = ("talkMainline id=%d name=%s kind=%s talker=%d present=%s absent=%s records=%s perSeat=%s applied=%s"):format(
      event.id, event.name, event.kind, event.talker, table.concat(event.present, ",") ~= "" and table.concat(event.present, ",") or "none",
      #event.absent > 0 and table.concat(event.absent, ",") or "none",
      event.records and #event.records > 0 and table.concat(event.records, "|") or "none",
      #event.perSeat > 0 and table.concat(event.perSeat, "|") or "none", #applied > 0 and table.concat(applied, ",") or "none")
  end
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
  for _, p in ipairs(t and Dialogue.take(t) or {}) do
    lines[#lines + 1] = ("talkPending seat=%d kind=%s k=%s waiting=%d failed=%s"):format(p.seat, p.kind,
      tostring(p.k or "none"), p.waiting or 0, p.failed and p.failed:gsub("%s", "_") or "none")
  end
  local g = rom.game
  local waits = {}
  for seat in pairs(self.session and self.session.slots or {}) do
    for _, event in ipairs({ NEXT, CHOICE }) do
      if type(g.HasWaitUntil) == "function" and g.HasWaitUntil(event .. "#" .. seat) then
        waits[#waits + 1] = seat .. ":" .. (event == NEXT and "next" or "choice")
      end
    end
  end
  table.sort(waits)
  local hooks = {}
  for _, fn in ipairs({ "PlayTextLines", "DisplayTextLine", "AutoAdvanceNarration", "waitUntil", "AddInputBlock" }) do
    hooks[#hooks + 1] = Hooks.has(self:Hooks(), fn, "talk") and "1" or "0"
  end
  lines[#lines + 1] = ("talkStock playing=%s hooks=%s blockedInputs=%d waits=%s"):format(
    tostring(g.PlayingTextLines == true), table.concat(hooks, ""), self.seatBlockedInputs or 0,
    #waits > 0 and table.concat(waits, ",") or "none")
  if type(self.SeatInputBlockLine) == "function" then lines[#lines + 1] = self:SeatInputBlockLine() end
  return lines
end

-- Console: talk use <seat> [npc] | talk advance <seat> | talk vote|choose <seat> <k>
-- | talk status [req=<token>]. Any seat in the roster (no host seat, D049; the
-- same Game:Talk as a seat's own client message).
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
  local usage = "ERR usage: talk use <seat> [npc] | talk advance <seat> | talk vote <seat> <k> | talk cancel <seat> | talk status" .. tail
  if not seat then return usage end
  if verb == "use" and (n == 3 or n == 4) then
    local target = words[4] and (tonumber(words[4]:match("^%d+$") or "") or words[4]:match("^[%w_]+$")) or nil
    if n == 4 and not target then return usage end
    local status, why = self:SeatUse(seat, target)
    if not status then return reply("ERR talk use seat=" .. seat .. " " .. tostring(why)) end
    return reply("OK talk use seat=" .. seat .. " status=" .. status)
  end
  local k = verb ~= "advance" and n == 4 and tonumber((words[4] or ""):match("^%d+$") or "") or nil
  if not (((verb == "advance" or verb == "cancel") and n == 3) or ((verb == "vote" or verb == "choose") and k)) then return usage end
  if not (self.session and self.session.slots[seat]) then
    return "ERR talk " .. verb .. " seat=" .. seat .. " is not in the roster" .. tail
  end
  local status, why = self:Talk(seat, verb, k, "cli")
  local request = "talk " .. verb .. " seat=" .. seat .. (k and (" k=" .. k) or "")
  if not status then return reply("ERR " .. request .. " " .. tostring(why)) end
  return reply("OK " .. request .. " status=" .. status)
end

return Part
