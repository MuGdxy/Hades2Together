-- Dialogue state on the authority (D075, revising D056/D063): pure state, no
-- game calls (hack/dialogue.lua is the binding to the stock narrative).
-- Main-story choice votes are backed by multiplayer/consensus.lua and gathering is
-- backed by multiplayer/barrier.lua (B11).

local Barrier = import("multiplayer/barrier.lua")
local Consensus = import("multiplayer/consensus.lua")

local Dialogue = { DURATION = 30, KEEP_CALLS = 8 }
-- Resident state schema (src/reload.lua, docs/modules.md): the talk state kept on
-- the Game instance (game.talk). 2: D075 stage 2 (one shared session, local
-- calls) replaced stage 1's per-seat sessions; a hot reload across it is refused.
Dialogue.STATE_SCHEMA = 2

local GATHER_LABELS = { empty = "ready", ready = "ready" }

function Dialogue.new()
  return { serial = 0, lines = 0, counts = {}, shared = {}, calls = {}, open = {} }
end

local function bump(d, key)
  d.counts[key] = (d.counts[key] or 0) + 1
end

-- The shared session (nil without a shared dialogue).
function Dialogue.current(d)
  return d and d.shared.current
end

-- True while a shared dialogue plays (it blocks every seat).
function Dialogue.playing(d)
  return d ~= nil and d.shared.current ~= nil
end

-- A stock PlayTextLines on the authority (shared route), started by seat `by`.
function Dialogue.start(d, by, name, source, now, tick, mainline)
  d.serial = d.serial + 1
  local s = d.shared
  s.current = { id = d.serial, name = name, by = by, source = source, t0 = now, startTick = tick, n = 0,
    mainline = mainline or nil }
  s.line, s.pending = nil, nil
  bump(d, "started")
  return s.current
end

-- That stock PlayTextLines returned.
function Dialogue.finish(d, now, tick)
  local s = d.shared
  local cur = s.current
  if not cur then return end
  cur.endedAt, cur.endTick = now, tick
  s.last, s.current, s.line, s.pending = cur, nil, nil, nil
  bump(d, "finished")
end

-- The stock DisplayTextLine started showing a line. info: speaker, key, raw,
-- portrait, box, narration, choices, wait, auto; mainline: a main story
-- choice (vote).
function Dialogue.showLine(d, info, now, tick, duration, mainline)
  local s = d.shared
  local cur = s.current
  if not cur then return nil end
  -- A choice's branch is shown from inside the choice line (stock
  -- DisplayTextLine 1069-1072 PlayTextLine): the choice line is over.
  if s.line then
    s.line.doneAt, s.line.doneTick = now, tick
    s.lastLine = s.line
  end
  cur.n = cur.n + 1
  d.lines = d.lines + 1
  local line = { n = cur.n, speaker = info.speaker, key = info.key, raw = info.raw, portrait = info.portrait,
    box = info.box, narration = info.narration, choices = info.choices, wait = info.wait, auto = info.auto,
    shownAt = now, shownTick = tick }
  if line.wait == "choice" and mainline then
    line.vote = Consensus.new({ now = now, duration = duration or Dialogue.DURATION, initiator = cur.by })
  end
  s.line, s.pending = line, nil
  return line
end

-- The stock DisplayTextLine returned (the line is over).
function Dialogue.lineDone(d, now, tick)
  local s = d.shared
  local line = s.line
  if not line then return end
  line.doneAt, line.doneTick = now, tick
  s.lastLine, s.line, s.pending = line, nil, nil
end

-- The seat that moves the shared dialogue on: its initiator, else (offline)
-- the representative seat.
local function decider(d, online)
  local cur = d.shared.current
  if not cur then return nil end
  return Consensus.decider(cur.by, online)
end

-- op advance: only the initiator (or the representative) moves the line on.
function Dialogue.advance(d, seat, online)
  if not Consensus.contains(online, seat) then bump(d, "rejected"); return nil, "seat " .. tostring(seat) .. " is offline" end
  local s = d.shared
  if not s.current or not s.line or decider(d, online) ~= seat then
    bump(d, "rejected")
    return nil, "seat " .. tostring(seat) .. " has no dialogue line"
  end
  local line = s.line
  if line.wait == "choice" then bump(d, "rejected"); return nil, "line has choices: choose" end
  if line.wait ~= "advance" then bump(d, "rejected"); return nil, "line advances by itself" end
  if line.advanced then return "pending" end
  line.advanced = seat
  s.pending = { kind = "advance", line = line, by = seat }
  bump(d, "advanced")
  return "advance"
end

local function decide(d, line, k, reason, now, tick)
  line.result, line.reason, line.decidedAt, line.decidedTick = k, reason, now, tick
  if line.vote then line.vote.result, line.vote.reason = k, reason end
  d.shared.pending = { kind = "choice", line = line, k = k }
  bump(d, "decided")
  return "decided"
end

-- Applies the D057 rules to the shared main story vote via Consensus.
local function evaluate(d, online, now, tick)
  local s = d.shared
  local line = s.line
  local vote = line and line.vote
  if not vote or line.result then return nil end
  vote.initiator = s.current.by
  local chosen, reason = Consensus.evaluateMajority(vote, #line.choices, online, now)
  vote.waitTalker = vote.waitDecider or nil
  if chosen ~= nil then return decide(d, line, chosen, reason, now, tick) end
  return nil
end

-- op vote (choose is the same) of option k (1-based) on the shared choice
-- line: every online seat's vote on a main story choice, else the initiator's
-- choice.
function Dialogue.vote(d, seat, k, online, now, tick)
  if not Consensus.contains(online, seat) then bump(d, "rejected"); return nil, "seat " .. tostring(seat) .. " is offline" end
  local s = d.shared
  local line = s.line
  if not s.current or not line or line.wait ~= "choice" or (not line.vote and decider(d, online) ~= seat) then
    bump(d, "rejected")
    return nil, "seat " .. tostring(seat) .. " has no choice to make"
  end
  if type(k) ~= "number" or k % 1 ~= 0 or k < 1 or k > #line.choices then
    bump(d, "rejected")
    return nil, "no option " .. tostring(k) .. " (1-" .. #line.choices .. ")"
  end
  if line.result then bump(d, "rejected"); return nil, "already decided (option " .. line.result .. ")" end
  local vote = line.vote
  if not vote then
    bump(d, "chosen")
    return decide(d, line, k, seat == s.current.by and "talker choice" or "representative choice", now, tick)
  end
  if vote.waitDecider then
    local who = decider(d, online)
    if seat ~= who then
      bump(d, "rejected")
      return nil, "time is up: seat " .. tostring(who) .. " decides"
    end
  end
  Consensus.cast(vote, seat, k)
  bump(d, "votes")
  return evaluate(d, online, now, tick) or "voted"
end

-- Once per step: the shared main story vote.
function Dialogue.update(d, online, now, tick)
  if d.shared.current then evaluate(d, online, now, tick) end
end

-- The advance or choice to deliver to the stock waiter, once.
function Dialogue.take(d)
  local p = d.shared.pending
  if p and not p.taken then return { p } end
  return {}
end

function Dialogue.delivered(d, p, now, tick)
  p.taken, p.at, p.tick = true, now, tick
  if p.kind == "advance" then p.line.advancedAt, p.line.advancedTick = now, tick
  else p.line.deliveredAt, p.line.deliveredTick = now, tick end
  bump(d, p.kind == "advance" and "deliveredAdvance" or "deliveredChoice")
end

-- Local route: a private dialogue handed to `seat`'s guest. One open call per
-- seat. Returns the call.
function Dialogue.localStart(d, seat, name, source, npcId, now, tick)
  d.serial = d.serial + 1
  local call = { id = d.serial, seat = seat, name = name, source = source, npc = npcId, state = "open", t0 = now,
    startTick = tick, effects = {} }
  d.calls[#d.calls + 1] = call
  if #d.calls > Dialogue.KEEP_CALLS then
    for i, old in ipairs(d.calls) do
      if old.state ~= "open" then table.remove(d.calls, i); break end
    end
  end
  d.open[seat] = call
  bump(d, "localStarted")
  return call
end

-- The seat's open local call (nil without one).
function Dialogue.localOpen(d, seat)
  return d and d.open[seat]
end

function Dialogue.localCall(d, id)
  for _, call in ipairs(d and d.calls or {}) do
    if call.id == id then return call end
  end
end

-- state: done (the guest reported its end and its records are applied) |
-- aborted (the seat went offline or the call timed out).
function Dialogue.localEnd(d, call, state, now, tick, why)
  if call.state ~= "open" then return end
  call.state, call.endedAt, call.endTick, call.why = state, now, tick, why
  if d.open[call.seat] == call then d.open[call.seat] = nil end
  bump(d, state == "done" and "localDone" or "localAborted")
end

-- A line function of the call the authority ran or refused: { fn, kind, status }.
function Dialogue.localEffect(d, call, fn, kind, status)
  call.effects[#call.effects + 1] = { fn = fn, kind = kind, status = status }
  bump(d, "effect" .. status:sub(1, 1):upper() .. status:sub(2))
end

local function seatVote(vote, seat, online)
  return Consensus.seatState(vote, seat, 0, -1, online)
end

-- snap2 room.dlg (D041: the dialogue is state): the shared dialogue, nil
-- without one. ad (an auto line, D079): the seat whose window reports the end
-- of its presentation: the initiator, else the representative seat.
function Dialogue.view(d, now, maxPlayers, online)
  local s = d and d.shared
  local cur = s and s.current
  if not cur then return nil end
  local line = s.line
  local out = { id = cur.id, name = cur.name, by = cur.by, src = cur.source, n = cur.n, sh = true }
  if line then
    out.sp, out.key, out.raw, out.pt, out.box = line.speaker, line.key, line.raw, line.portrait, line.box
    out.nar = line.narration or nil
    out.wait = line.wait
    out.au = line.auto or nil
    if line.auto and online then out.ad = decider(d, online) end
    if line.choices and #line.choices > 0 then out.ch = { table.unpack(line.choices) } end
    local vote = line.vote
    if vote then
      local votes = {}
      for seat = 1, maxPlayers do votes[seat] = seatVote(vote, seat, vote.online or {}) end
      out.vote = {
        left = Consensus.remaining(vote, now, line.result ~= nil, true),
        votes = votes,
        res = line.result,
        dec = vote.waitDecider and not line.result and Consensus.decider(cur.by, vote.online) or nil,
      }
    end
  end
  return out
end

-- D066 gathering: one at a time, backed by multiplayer/barrier.lua (B11).
-- reasons per seat: ok | talking | far | offline.
Dialogue.GATHER_REASONS = { ok = true, talking = true, far = true, offline = true }

-- Records a gather already completed by the local Crossroads relay (hub_talk.lua)
-- so the subsequent Dialogue.gatherStart consumes it and returns ready immediately.
function Dialogue.gatherComplete(d, seat, npcId, npc, name, now, tick)
  d.preGathered = { seat = seat, npcId = npcId, npc = npc, name = name, at = now, tick = tick }
end

function Dialogue.gatherClearPre(d)
  if d then d.preGathered = nil end
end

function Dialogue.gatherStart(d, seat, npc, npcId, name, now, tick)
  if d.gather and not d.gather.result then return nil, "seat " .. d.gather.by .. " is gathering for " .. d.gather.name end
  local pre = d.preGathered
  if pre and pre.seat == seat and (pre.npcId == nil or npcId == nil or pre.npcId == npcId) then
    d.preGathered = nil
    d.serial = d.serial + 1
    local b = Barrier.new({ now = now })
    Barrier.finish(b, "ready", now, false)
    d.gather = { id = d.serial, by = seat, npc = npc, npcId = npcId, name = name, t0 = now, startTick = tick,
      wait = {}, barrier = b, result = "ready", doneAt = now, doneTick = tick }
    bump(d, "gatheredByHub")
    return d.gather
  end
  d.serial = d.serial + 1
  d.gather = { id = d.serial, by = seat, npc = npc, npcId = npcId, name = name, t0 = now, startTick = tick,
    wait = {}, barrier = Barrier.new({ now = now }) }
  bump(d, "gathers")
  return d.gather
end

-- reasons: { [seat] = reason } for every seat; ready when every online seat is ok.
function Dialogue.gatherUpdate(d, reasons, now, tick)
  local gt = d.gather
  if not gt or gt.result then return nil end
  gt.wait = reasons
  gt.barrier = gt.barrier or Barrier.new({ now = gt.t0 or now })
  Barrier.syncReasons(gt.barrier, reasons)
  local done = Barrier.check(gt.barrier, now, GATHER_LABELS)
  if done then
    gt.result, gt.doneAt, gt.doneTick = "ready", now, tick
    bump(d, "gathered")
    return "ready"
  end
  return nil
end

-- The initiator cancels its gathering (the dialogue does not play).
function Dialogue.gatherCancel(d, seat, now, tick)
  local gt = d.gather
  if not gt or gt.result then bump(d, "rejected"); return nil, "no gathering" end
  if gt.by ~= seat then bump(d, "rejected"); return nil, "only the talker (seat " .. gt.by .. ") cancels" end
  if gt.barrier then Barrier.finish(gt.barrier, "cancelled", now, false) end
  gt.result, gt.doneAt, gt.doneTick = "cancelled", now, tick
  bump(d, "gatherCancelled")
  return "cancelled"
end

function Dialogue.gatherEnd(d)
  if d.gather then d.lastGather, d.gather = d.gather, nil end
end

-- snap2 room.gat: nil without a running gathering.
function Dialogue.gatherView(d, maxPlayers)
  local gt = d and d.gather
  if not gt or gt.result then return nil end
  local wait = {}
  for seat = 1, maxPlayers do wait[seat] = gt.wait[seat] or "offline" end
  return { id = gt.id, by = gt.by, npc = gt.npc, name = gt.name, wait = wait }
end

local function words(value)
  return value == nil and "none" or (tostring(value):gsub("%s", "_"))
end

local function voteList(vote, maxPlayers)
  if not vote then return "none" end
  local parts = {}
  for seat = 1, maxPlayers do parts[#parts + 1] = seat .. ":" .. seatVote(vote, seat, vote.online or {}) end
  return table.concat(parts, ",")
end

-- Status lines (status.txt, talk status). The shared dialogue's rows carry
-- seat=<initiator>; talkLocal rows list the recent local calls.
function Dialogue.lines(d, now, maxPlayers)
  local counts = {}
  for key, n in pairs(d and d.counts or {}) do counts[#counts + 1] = key .. ":" .. n end
  table.sort(counts)
  local s = d and d.shared or {}
  local localSeats = {}
  for seat in pairs(d and d.open or {}) do localSeats[#localSeats + 1] = seat end
  table.sort(localSeats)
  local out = { ("talk phase=%s shared=%s local=%s serial=%d lines=%d counts=%s"):format(
    (s.current or #localSeats > 0) and "playing" or "idle", s.current and tostring(s.current.by) or "none",
    #localSeats > 0 and table.concat(localSeats, ",") or "none", d and d.serial or 0, d and d.lines or 0,
    #counts > 0 and table.concat(counts, ",") or "none") }
  local cur = s.current
  if cur then
    out[#out + 1] = ("talkCurrent seat=%d id=%d name=%s source=%s n=%d shared=true mainline=%s startTick=%s"):format(cur.by,
      cur.id, words(cur.name), words(cur.source), cur.n, tostring(cur.mainline == true), tostring(cur.startTick))
  end
  local line = s.line
  if line and cur then
    local vote = line.vote
    out[#out + 1] = ("talkLine seat=%d n=%d wait=%s auto=%s speaker=%s key=%s portrait=%s narration=%s choices=%s mainline=%s advanced=%s left=%s votes=%s result=%s reason=%s waitTalker=%s shownTick=%s"):format(
      cur.by, line.n, tostring(line.wait), tostring(line.auto == true), words(line.speaker), words(line.key or (line.raw and "raw")),
      words(line.portrait), tostring(line.narration == true),
      line.choices and #line.choices > 0 and table.concat(line.choices, "|") or "none", tostring(vote ~= nil),
      tostring(line.advanced or "none"), vote and ("%.1f"):format(Consensus.remaining(vote, now, false, false)) or "none",
      voteList(vote, maxPlayers), tostring(line.result or "none"), words(line.reason),
      tostring(vote ~= nil and vote.waitDecider == true), tostring(line.shownTick))
  end
  local last = s.last
  if last then
    out[#out + 1] = ("talkLast seat=%d id=%d name=%s lines=%d startTick=%s endTick=%s elapsed=%.3f"):format(last.by,
      last.id, words(last.name), last.n, tostring(last.startTick), tostring(last.endTick),
      (last.endedAt or 0) - (last.t0 or 0))
  end
  local ll = s.lastLine
  if ll and (cur or last) then
    out[#out + 1] = ("talkLastLine seat=%d n=%d wait=%s key=%s mainline=%s advanced=%s advancedTick=%s result=%s reason=%s deliveredTick=%s doneTick=%s"):format(
      (cur or last).by, ll.n, tostring(ll.wait), words(ll.key or (ll.raw and "raw")), tostring(ll.vote ~= nil),
      tostring(ll.advanced or "none"), tostring(ll.advancedTick or "none"), tostring(ll.result or "none"),
      words(ll.reason), tostring(ll.deliveredTick or "none"), tostring(ll.doneTick))
  end
  for _, call in ipairs(d and d.calls or {}) do
    local effects = {}
    for _, e in ipairs(call.effects) do effects[#effects + 1] = e.fn .. ":" .. e.kind .. ":" .. e.status end
    out[#out + 1] = ("talkLocal id=%d seat=%d name=%s source=%s npc=%s state=%s v=%s effects=%s why=%s startTick=%s endTick=%s"):format(
      call.id, call.seat, words(call.name), words(call.source), tostring(call.npc or "none"), call.state,
      tostring(call.v or "none"), #effects > 0 and table.concat(effects, ",") or "none", words(call.why),
      tostring(call.startTick), tostring(call.endTick or "none"))
  end
  return out
end

-- The gathering status row.
function Dialogue.gatherLine(d, maxPlayers)
  local gt = d and (d.gather or d.lastGather)
  if not gt then return "talkGather none" end
  local parts = {}
  for seat = 1, maxPlayers do parts[#parts + 1] = seat .. ":" .. (gt.wait[seat] or "offline") end
  return ("talkGather active=%s id=%d by=%d npc=%s name=%s wait=%s result=%s startTick=%s doneTick=%s"):format(
    tostring(d.gather ~= nil and not gt.result), gt.id, gt.by, tostring(gt.npc), tostring(gt.name), table.concat(parts, ","),
    tostring(gt.result or "none"), tostring(gt.startTick), tostring(gt.doneTick or "none"))
end

return Dialogue
