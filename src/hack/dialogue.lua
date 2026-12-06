-- NPC dialogue on the authority (D075, revising D056/D063; design
-- docs/research/dialogue-local.md): the binding to the stock narrative
-- functions. Part of the Game class (hack/game.lua); the state machine is
-- authority/dialogue.lua.
--
-- Stock flow (Steam v1.143476 Content/Scripts, NarrativeLogic.lua):
--   PlayTextLines(source, textLines, args) 190   the dialogue; input blocked,
--     hero untargetable and invulnerable 216-219; PlayingTextLines 243/302
--   PlayTextLine(screen, textLines, ...) 350     TextLinesRecord 356-362
--   DisplayTextLine(screen, source, line, ...) 652  one line; waits for
--     NarrativeLineNextInput (985-987) or NarrativeLineChoiceInput (989-1006:
--     NotifyResultsTable holds the pressed choice component).
--
-- Every stock PlayTextLines on the authority takes one of three routes:
--   local   not main story, started by one seat's own action (its NPC use:
--           Game:UseNpc marks the task): the authority does not play it. It
--           hands it to that seat's guest (talkLocal), which plays it with its
--           own stock narrative (client/talk_local.lua), and waits in the
--           stock task (waitUntil of the call's own event) until the guest
--           reports the end (talkDone) and its records (seatDelta/seatCommit,
--           perseat's gameplay/seat_state.lua ops). The seat's hero is
--           untargetable and invulnerable meanwhile, as stock does (218-219),
--           and its input neutral (SeatInputBlock talk). The line functions
--           the guest may not run (gameplay/talk_effects.lua A: they change
--           the room, the hero or the world) come back as talkEffect and run
--           here in the seat's context with the authority's NPC table, after
--           checking the call is in that dialogue's stock data; an NPC exit
--           waits until every online seat has talked with that NPC (lead,
--           D073). The rest of the stock UseNPC (next lines, codex,
--           SetAvailableUseText) then runs on as stock.
--   shared  main story dialogues and gifts, and dialogues no seat's action
--           started (room events, boss intros, cutscenes): the stock
--           PlayTextLines/PlayTextLine run here for their state (eligibility,
--           records, choice records, line functions that change state, the
--           next text lines), with no display (D078: the authority shows
--           nothing): DisplayTextLine is replaced by its data part (the line
--           goes into snap2 room.dlg, every window draws it by keys and every
--           seat is blocked; the initiator's advance or the choice decided by
--           authority/dialogue.lua moves it on; the choice record and branch as
--           stock 1001-1002, 1069-1072), and in the dialogue's tasks the
--           screen open/close, combat UI and the line functions that only
--           present (gameplay/talk_effects.lua L) are skipped. Records of a
--           non main story shared dialogue go to every online seat's personal
--           state; offline seats get them on their return (ledger).
--   gather  a main story dialogue a seat starts at an NPC first gathers the
--           team (D066), then plays shared.
-- A seat's own event (Game:RunSeatEvent: the night ending as that seat, D085)
-- is that seat's action for these routes, with no NPC to walk to: its non main
-- story dialogues are local on that seat's guest, a main story one plays shared
-- with that seat as initiator and gathers no one (a room event).
-- Without a player server (stock single player) every hook passes through.

local okCfg, Config = pcall(import, "config.lua")
Config = (okCfg and type(Config) == "table") and Config or nil
local Session = import("protocol/session.lua")
local Messages = import("protocol/messages.lua")
local Dialogue = import("authority/dialogue.lua")
local SeatContext = import("hack/seat_context.lua")
local Hooks = import("hack/hooks.lua")
local Mainline = import("gameplay/mainline_choices.lua")
local Effects = import("gameplay/talk_effects.lua")
local TalkLines = import("gameplay/talk_lines.lua")
local SeatState = import("gameplay/seat_state.lua")
local Personal = import("hack/seat_personal.lua")
local TaskAlias = import("hack/task_alias.lua")
local AuthSink = import("hack/auth_sink.lua")
local MpApi = import("gameplay/mp_api.lua")
local Fallback = MpApi.Fallback

local Part = { methods = {} }
local Game = Part.methods

-- Reach of a seat's NPC use without the NPC's own InteractDistance (SeatUse's USE_REACH).
Part.USE_REACH = 200
-- A local call whose guest neither ends it nor stays online is given up (s).
Part.LOCAL_TIMEOUT = 600
local NEXT = "NarrativeLineNextInput"
local CHOICE = "NarrativeLineChoiceInput"

-- The talk state's format is declared by authority/dialogue.lua STATE_SCHEMA
-- (a hot reload across a format change is refused, trio restarts).
function Game:TalkState()
  self.talk = self.talk or Dialogue.new()
  return self.talk
end

-- The map load in progress (stock SessionState.MapLoads): a dialogue belongs to it.
local function mapLoad()
  local state = rom.game.SessionState
  return type(state) == "table" and state.MapLoads or nil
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

local function online(self)
  local out = {}
  for _, s in ipairs(self:OnlineSeats()) do out[s] = true end
  return out
end

-- The lowest online seat (no host seat, D049).
local function lowestOnline(self)
  return self:OnlineSeats()[1]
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

-- Display entry points of the stock dialogue that the shared dialogue's
-- tasks skip on the authority (D078; PlayTextLines 216, 245-252, 285-303).
Part.SHARED_SKIP = { "OnScreenOpened", "OnScreenCloseStarted", "OnScreenCloseFinished", "HideCombatUI", "ShowCombatUI",
  "AltAspectRatioFramesShow", "AltAspectRatioFramesHide" }

-- The key of the running task (the main chunk has no coroutine in Lua 5.1).
local MAIN = {}
local function taskKey() return coroutine.running() or MAIN end

-- The initiator of a team event's shared dialogue (Game:RunSharedDialogue)
-- in this task, nil outside one: bound to the task that started the event and
-- the tasks it started, so a dialogue reached after waits is still shared.
function Game:TalkSharedBy()
  return self.talkSharedBy ~= nil and self.talkSharedBy[taskKey()] or nil
end

-- True in the shared dialogue's task and the tasks it started.
function Game:TalkSharedTask()
  return self.talkSharedTasks ~= nil and self.talkSharedTasks[coroutine.running()] == true
end

-- D078 switch (config.authorityPresentation, debug only): the stock display
-- of the shared dialogue runs on the authority window too. Off at run time.
function Game:TalkPresent()
  return config ~= nil and config.authorityPresentation == true
end

-- Skip a display entry here: off-switch and in the shared dialogue's tasks.
function Game:TalkSkipDisplay()
  return not self:TalkPresent() and self:TalkSharedTask()
end

-- Registry hooks (owner "talk", Game:InstallHooks, hack/hooks.lua):
--   PlayTextLines     the route (local, shared, gather);
--   DisplayTextLine   the shared dialogue's line: its data part only;
--   CallFunctionName  a line function of the shared dialogue that only
--                     presents (talk_effects L) is skipped;
--   Part.SHARED_SKIP  the dialogue screen and combat UI, skipped in the shared tasks;
--   thread            a task started inside a seat's use belongs to that seat
--                     (a dialogue it starts after a wait is still that
--                     seat's own); one started by the shared dialogue is part of it;
--                     one started inside a team event keeps its initiator.
function Game:TalkHooks()
  local hooks = {
    { "PlayTextLines", function(nextFn, ...) return self:TalkPlay(nextFn, ...) end },
    { "DisplayTextLine", function(nextFn, ...) return self:TalkLine(nextFn, ...) end },
    { "CallFunctionName", function(nextFn, fn, ...)
      if self:TalkSkipDisplay() and type(fn) == "string" then
        local entry = Effects[fn]
        if entry and entry.kind == "L" then
          local t = self:TalkState()
          t.counts.presentSkipped = (t.counts.presentSkipped or 0) + 1
          return nil
        end
      end
      return nextFn(fn, ...)
    end },
    { "thread", function(nextFn, fn, ...)
      local seat = self.talkUser or (self.talkOwner and self.talkOwner[coroutine.running()])
      local shared = self:TalkSharedTask()
      local event = seat and self:TalkActionEvent()
      local sharedBy = self:TalkSharedBy()
      if (seat or shared or sharedBy) and type(fn) == "function" then
        local owners, tasks, events, seatEvents = self.talkOwner, self.talkSharedTasks, self.talkSharedBy, self.talkEvents
        -- The stock scheduler pools its coroutines (Main.lua getCoroutine): the
        -- mark lasts while this task's function runs, not the coroutine's life.
        return nextFn(TaskAlias.wrap(function(...)
          local co = coroutine.running()
          if seat and owners then owners[co] = seat end
          if event and seatEvents then seatEvents[co] = true end
          if shared and tasks then tasks[co] = true end
          if sharedBy and events then events[co] = sharedBy end
          local results = table.pack(pcall(fn, ...))
          if event and seatEvents then seatEvents[co] = nil end
          if seat and owners and owners[co] == seat then owners[co] = nil end
          if shared and tasks and tasks[co] then tasks[co] = nil end
          if sharedBy and events and events[co] == sharedBy then events[co] = nil end
          if not results[1] then error(results[2], 0) end
          return table.unpack(results, 2, results.n)
        end, fn), ...)
      end
      return nextFn(fn, ...)
    end },
  }
  for _, fn in ipairs(Part.SHARED_SKIP) do
    hooks[#hooks + 1] = { fn, function(nextFn, ...)
      if self:TalkSkipDisplay() then
        local t = self:TalkState()
        t.counts.displaySkipped = (t.counts.displaySkipped or 0) + 1
        return nil
      end
      return nextFn(...)
    end }
  end
  return hooks
end

-- The seat whose own action runs the current task (nil: none).
function Game:TalkActionSeat()
  return self.talkUser or (self.talkOwner and self.talkOwner[coroutine.running()]) or nil
end

-- Whether the current task's action is a seat's event (Game:RunSeatEvent), not an NPC use.
function Game:TalkActionEvent()
  return self.talkEventUser == true or (self.talkEvents ~= nil and self.talkEvents[coroutine.running()] == true)
end

-- A seat's own event (D085: the night ends as `seat`, hack/down.lua): fn and
-- the tasks it starts (the thread hook carries the mark across their waits)
-- are that seat's action; a main story dialogue in them gathers no one.
function Game:RunSeatEvent(seat, fn, ...)
  self.talkOwner = self.talkOwner or setmetatable({}, { __mode = "k" })
  self.talkEvents = self.talkEvents or setmetatable({}, { __mode = "k" })
  local user, eventUser = self.talkUser, self.talkEventUser
  self.talkUser, self.talkEventUser = seat, true
  local results = table.pack(pcall(fn, ...))
  self.talkUser, self.talkEventUser = user, eventUser
  if not results[1] then error(results[2], 0) end
  return table.unpack(results, 2, results.n)
end

-- D064 team events (perseat): every dialogue played by the task running fn,
-- and by the tasks it starts (the thread hook), is shared with `seat` as its
-- initiator, however many waits come first (retail GiveGift waits before its
-- PlayTextLines; lead, hub h7gift). The mark belongs to those tasks, not to
-- "the next PlayTextLines call" of the whole game.
function Game:RunSharedDialogue(seat, fn, ...)
  self.talkSharedBy = self.talkSharedBy or setmetatable({}, { __mode = "k" })
  local marks, key = self.talkSharedBy, taskKey()
  local before = marks[key]
  marks[key] = seat
  local results = table.pack(pcall(fn, ...))
  marks[key] = before
  if not results[1] then error(results[2], 0) end
  return table.unpack(results, 2, results.n)
end

-- Main story choice: read by a main story gate (gameplay/mainline_choices.lua
-- from docs/research/dialogue-choice-gates.md), or a test marked it.
function Game:TalkMainline(textLinesName)
  if textLinesName == nil then return false end
  if self.talkMainlineTest and self.talkMainlineTest[textLinesName] ~= nil then return self.talkMainlineTest[textLinesName] end
  return Mainline.choices[textLinesName] == true or self:TalkMainlineDialogue(textLinesName)
end

-- Main story dialogue (D066): M0 reads its TextLinesRecord (static list), or a
-- test marked it.
function Game:TalkMainlineDialogue(textLinesName)
  if textLinesName == nil then return false end
  if self.talkMainlineTest and self.talkMainlineTest[textLinesName] ~= nil then return self.talkMainlineTest[textLinesName] end
  return Mainline.dialogues[textLinesName] == true or Mainline.gifts[textLinesName] ~= nil
end

-- D066: why each seat is awaited by the gathering at `npc` (ok | talking | far | offline).
function Game:TalkGatherReasons(npc)
  local reasons = {}
  local on = online(self)
  local t = self.talk
  for seat in pairs(self.session and self.session.slots or {}) do
    if not on[seat] then reasons[seat] = "offline"
    elseif t and Dialogue.localOpen(t, seat) then reasons[seat] = "talking"
    -- The remembrance (hack/flashback.lua, D061-8): a watcher is held and
    -- hidden and already watches the actor's scene; it is with the team.
    elseif type(self.FlashbackHolds) == "function" and self:FlashbackHolds(seat) then reasons[seat] = "ok"
    elseif not self:SeatInUseReach(seat, npc) then reasons[seat] = "far"
    else reasons[seat] = "ok" end
  end
  return reasons
end

-- A local dialogue's records reach the seat's partition through the seat's
-- one uplink (hack/seat_uplink.lua: version, parts, perseat's write entry
-- Game:SeatPersonalApply); shared dialogue records are written here with it.
-- Returns { applied, refused, version, digest } or nil and why (perseat).
function Game:TalkPersonalApply(seat, ops)
  if type(self.SeatPersonalApply) ~= "function" then return nil, "no per-seat partitions (perseat)" end
  return self:SeatPersonalApply(seat, ops)
end

-- D066 ledger of team events: who was online, what it wrote. A seat offline
-- at the event gets its records when it takes its seat again
-- (Game:TalkMainlineCatchUp); no resource is taken from it.
function Game:TalkMainlineEventStart(seat, textLinesName, kind)
  local t = self:TalkState()
  t.mainline = t.mainline or {}
  local on = online(self)
  local present, absent = {}, {}
  for s in pairs(self.session and self.session.slots or {}) do
    if on[s] then present[#present + 1] = s else absent[#absent + 1] = s end
  end
  table.sort(present); table.sort(absent)
  kind = kind or (Mainline.gifts[textLinesName] ~= nil and "gift" or "dialogue")
  local event = { id = #t.mainline + 1, name = textLinesName, talker = seat, kind = kind, present = present, absent = absent,
    perSeat = Mainline.perSeat[kind] or {}, applied = {}, startTick = tick(self) }
  t.mainline[#t.mainline + 1] = event
  return event
end

-- The personal records a shared dialogue leaves (the stock PlayTextLine
-- records 356-362): TextLinesRecord and the night's copy.
local function recordOps(textLinesName)
  return {
    { op = "set", path = { "GameState", "TextLinesRecord", textLinesName }, value = true },
    { op = "set", path = { "CurrentRun", "TextLinesRecord", textLinesName }, value = true },
  }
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
  -- Lead (D075 ③): a non main story shared dialogue is heard by every online seat.
  if event.kind == "shared" and event.records[1] then
    for _, s in ipairs(event.present) do
      if self:TalkPersonalApply(s, recordOps(event.name)) then event.applied[s] = tick(self) end
    end
  end
  event.endTick = tick(self)
end

-- A seat that comes back online: the team events it missed, once each.
function Game:TalkMainlineCatchUp(seat)
  local t = self.talk
  local out = {}
  for _, event in ipairs(t and t.mainline or {}) do
    local missed = false
    for _, s in ipairs(event.absent) do if s == seat then missed = true end end
    if missed and event.endTick and not event.applied[seat] then
      if event.kind == "shared" and event.records and event.records[1] and not self:TalkPersonalApply(seat, recordOps(event.name)) then
        t.counts.catchUpRefused = (t.counts.catchUpRefused or 0) + 1
      end
      if type(self.TalkMainlinePerSeatWrite) == "function" then self:TalkMainlinePerSeatWrite(seat, event) end
      event.applied[seat] = tick(self)
      t.counts.catchUp = (t.counts.catchUp or 0) + 1
      out[#out + 1] = event
    end
  end
  return out
end

local GATHER_EVENT = "H2TTalkGather"

local function notifyGather(g)
  if type(g) == "table" and type(g.notifyExistingWaiters) == "function" then
    g.notifyExistingWaiters(GATHER_EVENT)
  end
end

-- D066: a main story dialogue started at an NPC waits in its stock task until
-- the team is gathered (Game:UpdateTalk decides). Returns true to play it.
function Game:TalkGather(seat, source, textLines)
  local g = rom.game
  local t = self:TalkState()
  -- In the local Crossroads the team was gathered by positions from the
  -- presence relay (hub H7, hack/hub_talk.lua): this dialogue plays now.
  local pre = self.talkGathered
  if pre and pre.seat == seat and pre.npc == source then
    self.talkGathered = nil
    t.counts.gatheredByHub = (t.counts.gatheredByHub or 0) + 1
    return true
  end
  local gt, why = Dialogue.gatherStart(t, seat, name(source.Name) or "NPC", source.ObjectId,
    name(textLines.Name) or "Unnamed", clock(self), tick(self))
  if not gt then
    t.counts.gatherRefused = (t.counts.gatherRefused or 0) + 1
    t.lastGatherRefused = why
    self.talkRestore = { npc = source, lines = textLines }
    return false
  end
  gt.source, gt.lines, gt.load = source, textLines, mapLoad()
  Dialogue.gatherUpdate(t, self:TalkGatherReasons(source), clock(self), tick(self))
  -- B15: wake on gather completion/cancel/map-change via waitUntil + notifyExistingWaiters.
  local useWaitUntil = type(g.waitUntil) == "function" and type(g.notifyExistingWaiters) == "function"
  t.gatherWaitMode = useWaitUntil and "event" or "poll_fallback"
  if not useWaitUntil and not gt.result then
    self.fallbacks = self.fallbacks or Fallback.newBucket()
    Fallback.record(self.fallbacks, "talk_gather_wait_poll_fallback",
      "npc=" .. tostring(source and source.Name), rom and rom.log and rom.log.warning)
  end
  local pollSec = (type(Config) == "table" and type(Config.resolve) == "function"
    and Config.resolve(type(config) == "table" and config or nil, "talkGatherWaitPollSec"))
    or (type(Config) == "table" and type(Config.SCHEMA) == "table"
      and Config.SCHEMA.talkGatherWaitPollSec and Config.SCHEMA.talkGatherWaitPollSec.default)
    or nil
  while not gt.result do
    if useWaitUntil then g.waitUntil(GATHER_EVENT, "H2TTalkGather")
    else g.wait(pollSec) end
  end
  Dialogue.gatherEnd(t)
  if gt.result ~= "ready" then
    -- Cancelled: the stock UseNPC drops NextInteractLines when this returns; put the line back next step.
    self.talkRestore = { npc = source, lines = textLines }
    return false
  end
  return true
end

-- The stock PlayTextLines: the route.
function Game:TalkPlay(original, source, textLines, args, ...)
  if not self.roomSyncClock or type(textLines) ~= "table" then return original(source, textLines, args, ...) end
  local t = self:TalkState()
  local actionSeat = self:TalkActionSeat()
  local seat = actionSeat
  local mainline = self:TalkMainlineDialogue(textLines.Name)
  -- A main story dialogue a seat's use starts in another task of its own
  -- (retail threads it: live story run F2, young Melinoe in the remembrance,
  -- talkUse started=false) has no recorded user; the seat context carries
  -- the user's hero into that task, so its seat is the initiator (D047-3).
  -- Without a subject the task hero is the representative's: the same as below.
  -- In the remembrance only the actor acts (D061-8, hack/flashback.lua): its
  -- story lines are the actor's whichever task plays them.
  if seat == nil and mainline then
    local fb = type(self.Flashback) == "function" and self:Flashback() or nil
    if fb then seat = fb.by
    elseif type(self.SeatOfHero) == "function" then seat = self:SeatOfHero(SeatContext.taskHero(rom.game)) end
  end
  local sharedSeat = self:TalkSharedBy()
  if actionSeat and not mainline and not sharedSeat and online(self)[actionSeat] and type(source) == "table" then
    return self:TalkRemote(actionSeat, source, textLines, args)
  end
  -- One shared dialogue at a time: a second one is queued by stock (its own 227-230).
  if Dialogue.playing(t) then return original(source, textLines, args, ...) end
  local by = sharedSeat or seat or self:RepresentativeSeat() or lowestOnline(self)
  if by == nil then return original(source, textLines, args, ...) end
  -- Only an interactive NPC use (actionSeat from Game:UseNpc with
  -- OnUsedFunctionName == "UseNPC") gathers (D066): room events, loot pickups,
  -- and boss intros/outros (e.g. HecateBossOutro01, ChronosBossWonAgainstHim01)
  -- have no seat walking up to an NPC and often run under an input block where
  -- gathering deadlocks.
  if mainline and actionSeat ~= nil and actionSeat == by and type(source) == "table" and source.ObjectId
    and not self:TalkActionEvent() and source.OnUsedFunctionName == "UseNPC" then
    if not self:TalkGather(by, source, textLines) then return nil end
  end
  local event = self:TalkMainlineEventStart(by, name(textLines.Name) or "Unnamed",
    (not mainline and not sharedSeat) and "shared" or nil)
  local cur = Dialogue.start(t, by, name(textLines.Name) or "Unnamed",
    type(source) == "table" and name(source.Name) or nil, clock(self), tick(self), mainline)
  cur.load = mapLoad()
  local co = coroutine.running()
  self.talkSharedTasks = setmetatable({ [co] = true }, { __mode = "k" })
  local results = table.pack(pcall(original, source, textLines, args, ...))
  self.talkSharedTasks = nil
  if Dialogue.current(t) == cur then Dialogue.finish(t, clock(self), tick(self)) end
  self:TalkMainlineEventEnd(event)
  if not results[1] then error(results[2], 0) end
  return table.unpack(results, 2, results.n)
end

-- Local route: the dialogue plays on `seat`'s guest; this stock task waits.
function Game:TalkRemote(seat, source, textLines, args)
  local g = rom.game
  local t = self:TalkState()
  if Dialogue.localOpen(t, seat) then
    -- The seat is in a dialogue of its own already (stock would queue it behind).
    t.counts.localBusy = (t.counts.localBusy or 0) + 1
    return nil
  end
  local lines = name(textLines.Name) or "Unnamed"
  local call = Dialogue.localStart(t, seat, lines, name(source.Name), source.ObjectId, clock(self), tick(self))
  call.load = mapLoad()
  call.unit, call.lines, call.ran = source, textLines, {}
  call.event = "H2TTalkDone#" .. call.id
  local hero = self:SeatHero(seat)
  local function onSeat(fn, ...)
    if type(fn) ~= "function" then return end
    return pcall(AuthSink.withSeat, self, seat, fn, ...)
  end
  -- Stock 218-219 for the talker's hero on the authority.
  if type(hero) == "table" then
    hero.UntargetableFlags = hero.UntargetableFlags or {}
    hero.UntargetableFlags.PlayTextLines = true
    onSeat(g.SetPlayerInvulnerable, "PlayTextLines")
  end
  self:SeatSend(seat, Messages.talkLocal(call.id, lines, source.ObjectId, name(source.Name), name(source.H2TVariant),
    self:SeatUplink(seat).v))
  while call.state == "open" do
    if type(g.waitUntil) == "function" then g.waitUntil(call.event) else break end
  end
  if type(hero) == "table" then
    if type(hero.UntargetableFlags) == "table" then hero.UntargetableFlags.PlayTextLines = nil end
    onSeat(g.SetPlayerVulnerable, "PlayTextLines")
  end
  if call.state == "done" then self:TalkNpcTalked(source, seat) end
  return nil
end

-- Lead (D073): an NPC's exit waits until every online seat has talked with it.
-- The record of one NPC of this map load (an object id is reused after a
-- reset or in the next room: a record of an earlier load is not this NPC's).
function Game:TalkNpcRecord(npc)
  self.talkNpcs = self.talkNpcs or {}
  local rec = self.talkNpcs[npc.ObjectId]
  if not rec or rec.npc ~= npc or rec.load ~= mapLoad() then
    rec = { talked = {}, exits = {}, npc = npc, load = mapLoad() }
    self.talkNpcs[npc.ObjectId] = rec
  end
  return rec
end

function Game:TalkNpcTalked(npc, seat)
  if type(npc) ~= "table" or not npc.ObjectId then return end
  local rec = self:TalkNpcRecord(npc)
  if seat then rec.talked[seat] = true end
  self:TalkRunExits(rec)
end

function Game:TalkRunExits(rec)
  if #rec.exits == 0 then return end
  for s in pairs(online(self)) do
    if not rec.talked[s] then return end
  end
  local exits = rec.exits
  rec.exits = {}
  local t = self:TalkState()
  for _, e in ipairs(exits) do
    self:TalkRunEffect(e.seat, e.fn, e.occurrence, rec.npc, e.call)
    if e.call then Dialogue.localEffect(t, e.call, e.fn, "exit", "ran") end
  end
end

-- Runs a stock line function of a local call in the seat's context, as a
-- stock thread (it may wait).
function Game:TalkRunEffect(seat, fn, occurrence, source, call)
  local g = rom.game
  local f = g[fn]
  if type(f) ~= "function" or type(g.thread) ~= "function" then return false end
  local holder = occurrence.holder
  local function body()
    -- The arguments the stock caller passes (NarrativeLogic.lua 233-538); no screen on the authority.
    if occurrence.field == "PreLineFunctionName" or occurrence.field == "PreEventFunctionName" then
      return f(source, occurrence.args, holder)
    elseif occurrence.field == "PostLineFunctionName" or occurrence.field == "PostLineThreadedFunctionName" then
      return f(source, occurrence.args, call and call.lines or holder, nil)
    end
    return f(source, occurrence.args)
  end
  TaskAlias.wrap(body, f)
  local ok = pcall(AuthSink.threadWithSeat, self, seat, body)
  return ok
end

-- talkEffect from `seat`'s guest: an A or exit line function of its open call.
function Game:TalkEffect(seat, msg)
  local t = self:TalkState()
  local call = Dialogue.localCall(t, msg.id)
  if not call or call.seat ~= seat or call.state ~= "open" then return nil, "no open dialogue " .. tostring(msg.id) end
  local entry = Effects[msg.fn]
  local kind = entry and entry.kind or "unknown"
  if kind ~= "A" and kind ~= "exit" then
    Dialogue.localEffect(t, call, msg.fn, kind, "refused")
    return nil, msg.fn .. " is " .. kind .. ", not run by the authority"
  end
  local occurrence = TalkLines.find(call.lines, msg.fn, msg.occ)
  if not occurrence then
    Dialogue.localEffect(t, call, msg.fn, kind, "refused")
    return nil, msg.fn .. " #" .. msg.occ .. " is not in " .. call.name
  end
  local key = msg.fn .. "#" .. msg.occ
  if call.ran[key] then
    Dialogue.localEffect(t, call, msg.fn, kind, "repeated")
    return nil, key .. " already ran"
  end
  call.ran[key] = true
  if kind == "exit" then
    local rec = self:TalkNpcRecord(call.unit)
    rec.exits[#rec.exits + 1] = { seat = seat, fn = msg.fn, occurrence = occurrence, call = call }
    Dialogue.localEffect(t, call, msg.fn, kind, "deferred")
    return "deferred"
  end
  local ok = self:TalkRunEffect(seat, msg.fn, occurrence, call.unit, call)
  Dialogue.localEffect(t, call, msg.fn, kind, ok and "ran" or "failed")
  return ok and "ran" or nil, ok and nil or (msg.fn .. " failed")
end

-- talkEffect / talkDone from `seat`'s guest (its records come through the
-- seat uplink, hack/seat_uplink.lua).
function Game:TalkLocalMessage(seat, msg)
  local t = self:TalkState()
  local p = self:SeatUplink(seat)
  if msg.t == "talkEffect" then return self:TalkEffect(seat, msg) end
  if msg.t == "talkDone" then
    local call = Dialogue.localCall(t, msg.id)
    if not call or call.seat ~= seat or call.state ~= "open" then return nil, "no open dialogue " .. tostring(msg.id) end
    if msg.played and msg.v > p.v then return nil, "records v" .. msg.v .. " not committed (seat at v" .. p.v .. ")" end
    call.v = msg.v
    Dialogue.localEnd(t, call, msg.played and "done" or "aborted", clock(self), tick(self), msg.why)
    if type(rom.game.notifyExistingWaiters) == "function" then rom.game.notifyExistingWaiters(call.event) end
    return "done"
  end
  return nil, "unknown " .. tostring(msg.t)
end

-- The shared dialogue's DisplayTextLine. Its line goes into snap2 room.dlg
-- (every window draws it by keys, client/dialogue_view.lua) and waits for the
-- initiator's advance or the decided choice.
-- Switch off (run time, D078): the data part only, nothing drawn here; the
-- choice record (stock 1001-1002) and its branch (1069-1072) as stock.
-- Switch on (debug): the stock DisplayTextLine draws on the authority window
-- too, its choice delivered through its own ChoiceIds (Game:DeliverTalk);
-- the records are the stock's own, the same.
-- A line the script advances itself (line.AutoAdvance, stock after its voice
-- cue or 3 s for /EmptyCue, 1103-1110): its timing is presentation (D079),
-- so the reporting window (room.dlg ad: the initiator, or the representative
-- seat once the initiator is offline) plays it and reports its end (advance,
-- the same path). The authority keeps no presentation time; a silent
-- reporter only meets the timeout guard (config.talkAutoTimeout, auto-timeout).
-- B10: retail DisplayTextLine (NarrativeLogic.lua:652-1077) runs directly in
-- BOTH modes. With authorityPresentation off (default), AuthSink.runHeadless
-- sinks all portraits, boxes, speech cues, decorative waits, and local input
-- notifications while preserving retail LineHistory, waitUntil(NEXT/CHOICE),
-- TextLinesChoiceRecord, and chosen-branch PlayTextLine (which pauses the
-- display sink via AuthSink.pause so branch gameplay effects run intact).
local TALK_LINE_SINKS = {
  PlaySpeech = true,
  PlaySpeechCue = true,
  ShowContinueArrow = true,
  AutoAdvanceNarration = true,
  NotifyOnControlPressed = true,
  NotifyOnInteract = true,
  ToggleCombatControl = true,
  EnableGamepadCursor = true,
  DisableGamepadCursor = true,
  AddInputBlock = true,
  RemoveInputBlock = true,
  Destroy = true,
  FlipHorizontal = true,
  killTaggedThreads = true,
  killWaitUntilThreads = true,
}

function Game:TalkLine(original, screen, source, line, parentLine, nextLine, args, ...)
  local t = self.talk and self:TalkState()
  if not t or not Dialogue.playing(t) or not self:TalkSharedTask() or type(line) ~= "table" then
    return original(screen, source, line, parentLine, nextLine, args, ...)
  end
  local g = rom.game
  local ok, info = pcall(Part.lineInfo, g, source, line, parentLine)
  if not ok then info = { wait = line.Choices and "choice" or "advance", choices = line.Choices and {} or nil } end
  local mainline = info.wait == "choice" and self:TalkMainline(type(parentLine) == "table" and parentLine.Name or nil)
  local shown = Dialogue.showLine(t, info, clock(self), tick(self), config and config.exitVoteSeconds, mainline)
  if shown then shown.screen = screen end

  local results
  if self:TalkPresent() then
    results = table.pack(pcall(original, screen, source, line, parentLine, nextLine, args, ...))
  else
    local AudioDecouple = import("core/audio_decouple.lua")
    local function audioCtx()
      if type(g) ~= "table" then return nil end
      g.GameState = type(g.GameState) == "table" and g.GameState or {}
      g.CurrentRun = type(g.CurrentRun) == "table" and g.CurrentRun or {}
      g.CurrentRun.Hero = type(g.CurrentRun.Hero) == "table" and g.CurrentRun.Hero or {}
      g.CurrentRun.CurrentRoom = type(g.CurrentRun.CurrentRoom) == "table" and g.CurrentRun.CurrentRoom or {}
      return { state = { GameState = g.GameState, CurrentRun = g.CurrentRun }, env = nil }
    end
    results = table.pack(pcall(AuthSink.runHeadless, g, {
      hooks = type(self.Hooks) == "function" and self:Hooks() or nil,
      skipWaits = true,
      syntheticScreenIds = true,
      extraSinks = TALK_LINE_SINKS,
      overrides = {
        PlayTextLine = function(nextFn, ...)
          if shown and t.shared.line == shown then Dialogue.lineDone(t, clock(self), tick(self)) end
          return AuthSink.pause(nextFn, ...)
        end,
        PlayVoiceLines = function(_, voiceLines)
          local ctx = audioCtx()
          if ctx and type(voiceLines) == "table" then
            if type(voiceLines.Cue) == "string" and voiceLines.Cue ~= "" then
              if AudioDecouple.isLineEligible(ctx, voiceLines) then
                AudioDecouple.commitSpeechRecord(ctx, voiceLines)
              end
            else
              AudioDecouple.playVoiceLines(ctx, voiceLines, { context = voiceLines.PlayOnceContext })
            end
          end
          return nil
        end,
        PlayVoiceLine = function(_, voiceLine)
          local ctx = audioCtx()
          if ctx and type(voiceLine) == "table" and type(voiceLine.Cue) == "string" and voiceLine.Cue ~= "" then
            if AudioDecouple.isLineEligible(ctx, voiceLine) then
              AudioDecouple.commitSpeechRecord(ctx, voiceLine)
            end
          end
          return nil
        end,
      },
    }, original, screen, source, line, parentLine, nextLine, args, ...))
  end

  if shown and t.shared.line == shown then Dialogue.lineDone(t, clock(self), tick(self)) end
  if not results[1] then error(results[2], 0) end
  return table.unpack(results, 2, results.n)
end

-- Timeout guard of an auto line whose reporting window stays silent (s).
Part.AUTO_TIMEOUT = 30
function Part.autoTimeout()
  local value = config and tonumber(config.talkAutoTimeout)
  return value and value > 0 and value or Part.AUTO_TIMEOUT
end

-- Delivers the decided advance or choice once the stock line waits for it.
function Game:DeliverTalk()
  local t = self.talk and self:TalkState()
  if not t then return end
  local g = rom.game
  for _, p in ipairs(Dialogue.take(t)) do
    local event = p.kind == "advance" and NEXT or CHOICE
    if type(g.HasWaitUntil) ~= "function" or not g.HasWaitUntil(event) then
      p.waiting = (p.waiting or 0) + 1 -- the line is not waiting yet
    else
      local ready = true
      -- Switch on (debug): the stock line waits for one of its choice components.
      local ids = p.kind == "choice" and p.line.screen and p.line.screen.ChoiceIds
      if type(ids) == "table" then
        if ids[p.k] == nil then p.failed = "no choice component " .. tostring(p.k); ready = false
        else g.NotifyResultsTable[event] = ids[p.k] end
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
  if not self.talk then return end
  local t = self:TalkState()
  -- A map load ends the dialogues of the map left (p5use 9fdf00d, class 3):
  -- stock drops their tasks with the map, so a PlayTextLines or a waiting
  -- UseNPC never returns to end them, and their seats would stay blocked.
  local load = mapLoad()
  if load ~= nil then
    local function left(x) return x and x.load ~= nil and x.load ~= load end
    if left(t.shared.current) then
      Dialogue.finish(t, clock(self), tick(self))
      self.talkSharedTasks = nil
      t.counts.mapEnded = (t.counts.mapEnded or 0) + 1
    end
    for _, call in pairs(t.open) do
      if left(call) then
        Dialogue.localEnd(t, call, "aborted", clock(self), tick(self), "map")
        t.counts.mapEnded = (t.counts.mapEnded or 0) + 1
      end
    end
    if t.gather and not t.gather.result and left(t.gather) then
      t.gather.result = "map"
      Dialogue.gatherEnd(t)
      notifyGather(rom.game)
      t.counts.mapEnded = (t.counts.mapEnded or 0) + 1
    end
    for id, rec in pairs(self.talkNpcs or {}) do
      if rec.load ~= load then self.talkNpcs[id] = nil end
    end
  end
  local on = online(self)
  for s in pairs(on) do
    if t.onlinePrev and not t.onlinePrev[s] then self:TalkMainlineCatchUp(s) end
  end
  t.onlinePrev = on
  -- A local call whose seat dropped (or that never ends) is given up; its stock task goes on.
  local now = clock(self)
  for seat, call in pairs(t.open) do
    if not on[seat] or now - call.t0 > Part.LOCAL_TIMEOUT then
      Dialogue.localEnd(t, call, "aborted", now, tick(self), on[seat] and "timeout" or "offline")
      if type(rom.game.notifyExistingWaiters) == "function" then rom.game.notifyExistingWaiters(call.event) end
    end
  end
  -- An NPC exit waiting for seats that went offline may run now.
  for _, rec in pairs(self.talkNpcs or {}) do self:TalkRunExits(rec) end
  local gt = t.gather
  if gt and not gt.result and gt.source then
    Dialogue.gatherUpdate(t, self:TalkGatherReasons(gt.source), now, tick(self))
    if gt.result then notifyGather(rom.game) end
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
  if Dialogue.playing(t) then
    Dialogue.update(t, self:OnlineSeats(), now, tick(self))
    -- D079: an auto line whose reporting window stays silent: the timeout guard only.
    local line = t.shared.line
    if line and line.auto and not line.advanced and not t.shared.pending and now - line.shownAt >= Part.autoTimeout() then
      line.advanced = "auto-timeout"
      t.shared.pending = { kind = "advance", line = line, by = "auto-timeout" }
      t.counts["auto-timeout"] = (t.counts["auto-timeout"] or 0) + 1
    end
  end
  self:DeliverTalk()
end

-- seat: 1..maxPlayers; op: advance | vote (choose is vote) | cancel; k: option.
-- source: cli | guest. Returns the status or nil and why.
function Game:Talk(seat, op, k, source)
  local t = self:TalkState()
  local now, tk = clock(self), tick(self)
  local status, why
  if op == "advance" then
    status, why = Dialogue.advance(t, seat, self:OnlineSeats())
  elseif op == "cancel" then
    status, why = Dialogue.gatherCancel(t, seat, now, tk)
    if status then notifyGather(rom.game) end
  elseif op == "vote" or op == "choose" then
    status, why = Dialogue.vote(t, seat, k, self:OnlineSeats(), now, tk)
  else
    why = "unknown op " .. tostring(op)
  end
  t.requests = t.requests or {}
  t.requests[seat] = { op = op, k = k, source = source or "cli", status = status, why = why, at = now, tick = tk,
    n = ((t.requests[seat] and t.requests[seat].n) or 0) + 1 }
  if status then self:DeliverTalk() end
  return status, why
end

-- The reason talk of Game:SeatInputBlock: the shared dialogue blocks every
-- seat; a seat's own dialogue (played on its guest) blocks that seat.
function Game:TalkBlocks(seat)
  local t = self.talk and self:TalkState()
  return t ~= nil and (Dialogue.playing(t) or Dialogue.localOpen(t, seat) ~= nil)
end

function Game:TalkView(maxPlayers)
  if not self.talk then return nil end
  return Dialogue.view(self:TalkState(), clock(self), maxPlayers, self:OnlineSeats())
end

-- snap2 room.gat (D066/D089): in the Crossroads local mode, hub_talk's or
-- hub_depart's gathering uses the same prompt; otherwise dialog's own gathering.
function Game:TalkGatherView(maxPlayers)
  if type(self.HubTalkGatherView) == "function" then
    local hub = self:HubTalkGatherView(maxPlayers)
    if hub then return hub end
  end
  if type(self.HubDepartGatherView) == "function" then
    local dep = self:HubDepartGatherView(maxPlayers)
    if dep then return dep end
  end
  if not self.talk then return nil end
  return Dialogue.gatherView(self:TalkState(), maxPlayers)
end

-- The stock NPC a seat's use picks (lead decision: Game:UseTarget is the one
-- target choice, hack/seat_use.lua): `target` an id or retail name (no reach
-- check), or nil: the closest NPC in reach. Returns the NPC or nil and why.
function Game:TalkNpc(seat, target)
  local g = rom.game
  local load = g.CurrentRun and g.CurrentRun.CurrentRoom and self:LoadedRoom(g.CurrentRun.CurrentRoom) or nil
  local row, why = self:UseTarget(seat, target, load, function(r) return r.object.OnUsedFunctionName == "UseNPC" end)
  if not row then return nil, why end
  return row.object, row.distance
end

-- The stock OnUsed handler for an NPC (InteractLogic.lua 303-353: RecordUse,
-- OnUseEvents, OnUsedGameStateRequirements, OnUsedFunctionName = UseNPC with
-- the user), run as the seat uses it: a stock thread in the seat's context
-- (D047), marked as that seat's action (its dialogue is local, D075).
-- The NPC's next lines are the seat's: lines a test queued for the seat, else
-- a stock re-selection in the seat's context when another seat's dialogue
-- left none (the stock UseNPC returns at once without NextInteractLines, 94).
function Game:UseNpc(seat, npc)
  local g = rom.game
  local run = g.CurrentRun
  local hero = self:SeatHero(seat)
  local P = self.seatContext and self.seatContext.personal
  local parked = P ~= nil and (P.parked == true or P.parkSuspended == true) and type(run) == "table" and type(run.Hero) == "table"
  if type(run) ~= "table" or (type(hero) ~= "table" and not parked) then return nil, "no run or seat hero" end
  if self.talk and Dialogue.localOpen(self.talk, seat) then return nil, "seat " .. seat .. " is in a dialogue" end
  -- The NPC's next lines are the seat's, chosen inside the use's task before
  -- the retail OnUsed body (Game:RunStockUse `prelude`).
  local function prelude()
    local queued = type(npc.H2TQueued) == "table" and npc.H2TQueued[seat]
    if queued then
      npc.H2TQueued[seat] = nil
      npc.NextInteractLines = nil
      if type(g.SetNextInteractLines) == "function" then pcall(g.SetNextInteractLines, npc, queued) end
    elseif npc.NextInteractLines == nil and type(g.CheckAvailableTextLines) == "function" then
      pcall(g.CheckAvailableTextLines, npc)
    end
  end
  local t = self:TalkState()
  local before = t.serial
  -- The retail OnUsed body (and the eligibility checks of UseNPC / PlayTextLines,
  -- D064) in the seat's context: Game:RunStockUse, the one implementation
  -- (hack/seat_use.lua; lead decision). talkUser marks the task as the seat's
  -- action (the thread hook above).
  self.talkOwner = self.talkOwner or setmetatable({}, { __mode = "k" })
  self.talkUser = seat
  local ok, err = pcall(function()
    local task, why = self:RunStockUse(seat, npc, "npc", nil, prelude)
    if not task then error(why, 0) end
  end)
  self.talkUser = nil
  t.lastUse = { seat = seat, npc = npc.Name, id = npc.ObjectId, ok = ok, error = not ok and tostring(err) or nil,
    started = t.serial ~= before, at = clock(self), tick = tick(self) }
  if not ok then return nil, "use failed: " .. tostring(err) end
  if t.gather and not t.gather.result and t.gather.by == seat and t.gather.id > before then return "gathering" end
  if Dialogue.localOpen(t, seat) and Dialogue.localOpen(t, seat).id > before then return "local" end
  return t.serial ~= before and "started" or "used"
end

function Game:TalkLines()
  local t = self.talk and self:TalkState()
  local cap = Session.capacity(self.session)
  local lines = Dialogue.lines(t, clock(self), cap)
  lines[#lines + 1] = Dialogue.gatherLine(t, cap)
  for _, event in ipairs(t and t.mainline or {}) do
    local applied = {}
    for s, at in pairs(event.applied) do applied[#applied + 1] = s .. "@" .. at end
    table.sort(applied)
    lines[#lines + 1] = ("talkMainline id=%d name=%s kind=%s talker=%d present=%s absent=%s records=%s perSeat=%s applied=%s"):format(
      event.id, event.name, event.kind, event.talker, #event.present > 0 and table.concat(event.present, ",") or "none",
      #event.absent > 0 and table.concat(event.absent, ",") or "none",
      event.records and #event.records > 0 and table.concat(event.records, "|") or "none",
      #event.perSeat > 0 and table.concat(event.perSeat, "|") or "none", #applied > 0 and table.concat(applied, ",") or "none")
  end
  -- D068-1: each seat's own record of the private lines that ended (perseat partitions).
  local ctx = self:SeatContext()
  local P = ctx and ctx.personal
  local ended = {}
  for _, call in ipairs(t and t.calls or {}) do
    if call.state == "done" then ended[#ended + 1] = { id = call.id, seat = call.seat, name = call.name, kind = "local" } end
  end
  -- The last shared dialogue too: a main story record is world (every seat reads the same), a non main story one per seat.
  local last = t and t.shared and t.shared.last
  if last then ended[#ended + 1] = { id = last.id, seat = last.by, name = last.name, kind = "shared" } end
  for _, call in ipairs(ended) do
    if P then
      local roster = {}
      for s in pairs(self.session and self.session.slots or {}) do roster[#roster + 1] = s end
      table.sort(roster)
      -- A world entry (a main story line, perseat's split) is one value for the team, where
      -- perseat keeps it (the live table); a personal one is each seat's own.
      local function read(key)
        if SeatState.classify("GameState." .. key, call.name) == "world" then
          -- perseat keeps the world entries in the live table (they move with the holder).
          local w = rom.game.GameState and rom.game.GameState[key]
          return "world:" .. tostring(type(w) == "table" and w[call.name] or "none")
        end
        local out = {}
        for _, s in ipairs(roster) do
          local rec = Personal.value(P, rom.game, s, "GameState", key)
          out[#out + 1] = s .. ":" .. tostring(type(rec) == "table" and rec[call.name] or "none")
        end
        return table.concat(out, ",")
      end
      local texts, choices = { read("TextLinesRecord") }, { read("TextLinesChoiceRecord") }
      lines[#lines + 1] = ("talkRecord id=%d seat=%d kind=%s name=%s text=%s choice=%s"):format(call.id, call.seat, call.kind,
        call.name, table.concat(texts, ","), table.concat(choices, ","))
    end
  end
  for id, rec in pairs(self.talkNpcs or {}) do
    local talked = {}
    for s in pairs(rec.talked) do talked[#talked + 1] = s end
    table.sort(talked)
    local exits = {}
    for _, e in ipairs(rec.exits) do exits[#exits + 1] = e.fn .. "@" .. e.seat end
    lines[#lines + 1] = ("talkNpc id=%s name=%s talked=%s exitsWaiting=%s"):format(tostring(id), tostring(rec.npc and rec.npc.Name),
      #talked > 0 and table.concat(talked, ",") or "none", #exits > 0 and table.concat(exits, ",") or "none")
  end
  local requests = t and t.requests or {}
  local reqSeats = {}
  for seat in pairs(requests) do reqSeats[#reqSeats + 1] = seat end
  table.sort(reqSeats)
  for _, seat in ipairs(reqSeats) do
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
    lines[#lines + 1] = ("talkPending kind=%s k=%s waiting=%d failed=%s"):format(p.kind,
      tostring(p.k or "none"), p.waiting or 0, p.failed and p.failed:gsub("%s", "_") or "none")
  end
  local g = rom.game
  local waits = {}
  for _, event in ipairs({ NEXT, CHOICE }) do
    if type(g.HasWaitUntil) == "function" and g.HasWaitUntil(event) then waits[#waits + 1] = event == NEXT and "next" or "choice" end
  end
  local hooks = {}
  for _, fn in ipairs({ "PlayTextLines", "DisplayTextLine", "CallFunctionName", "thread" }) do
    hooks[#hooks + 1] = Hooks.has(self:Hooks(), fn, "talk") and "1" or "0"
  end
  lines[#lines + 1] = ("talkStock playing=%s hooks=%s blockedInputs=%d waits=%s"):format(
    tostring(g.PlayingTextLines == true), table.concat(hooks, ""), self.seatBlockedInputs or 0,
    #waits > 0 and table.concat(waits, ",") or "none")
  if type(self.SeatInputBlockLine) == "function" then lines[#lines + 1] = self:SeatInputBlockLine() end
  return lines
end

-- Console: talk use <seat> [npc] | talk advance <seat> | talk vote|choose <seat> <k>
-- | talk cancel <seat> | talk status [req=<token>]. Any seat in the roster (no
-- host seat, D049; the same Game:Talk as a seat's own client message).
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
  local status, why = MpApi.authorityCall(self, "dialogueSync", verb, seat, k, "cli")
  local request = "talk " .. verb .. " seat=" .. seat .. (k and (" k=" .. k) or "")
  if not status then return reply("ERR " .. request .. " " .. tostring(why)) end
  return reply("OK " .. request .. " status=" .. status)
end

return Part
