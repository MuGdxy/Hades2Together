-- Dialogue state on the authority (D075, revising D056/D063): pure state, no
-- game calls (hack/dialogue.lua is the binding to the stock narrative).
--
-- Three routes for a stock PlayTextLines (docs/research/dialogue-local.md):
--   local   a non main story dialogue started by one seat's own action plays
--           on that seat's guest (its own stock narrative, its own window and
--           records). The authority only keeps the open call: one per seat at
--           most (Dialogue.localStart .. localEnd), so the gathering knows who
--           is talking and the seat's input is neutral meanwhile.
--   shared  main story dialogues and gifts (D066, D064 supplement) and
--           dialogues no seat's own action started (room events, boss intros,
--           cutscenes, D047-3) play on the authority: one at a time, every
--           seat draws it (snap2 room.dlg) and is blocked; its initiator (`by`)
--           advances (offline initiator: the representative seat, the lowest
--           online seat). A choice line: the initiator chooses, unless it is a
--           main story choice (D057 vote of every online seat, the countdown
--           of config.exitVoteSeconds):
--     * every online seat voted -> majority at once;
--     * deadline -> majority of the votes cast;
--     * a tie -> the initiator's vote; if it has none among the tied
--       options, the representative seat's; else the lowest tied option;
--     * deadline and no vote at all -> the initiator decides (its first vote
--       after the deadline); initiator offline -> the representative seat.
--     Offline seats (D022) do not take part: a dropped seat's vote is cleared.
--   gather  a main story dialogue a seat starts at an NPC waits until every
--           online seat has ended its dialogue and stands in the NPC's use
--           reach (D066), then plays shared.
--
-- The caller supplies the online seats and the clock, and delivers a decided
-- advance or choice to the stock waiter once (Dialogue.take).

local Dialogue = { DURATION = 30, KEEP_CALLS = 8 }
-- Resident state schema (src/reload.lua, docs/modules.md): the talk state kept on
-- the Game instance (game.talk). 2: D075 stage 2 (one shared session, local
-- calls) replaced stage 1's per-seat sessions; a hot reload across it is refused.
Dialogue.STATE_SCHEMA = 2

function Dialogue.new()
  return { serial = 0, lines = 0, counts = {}, shared = {}, calls = {}, open = {} }
end

local function bump(d, key)
  d.counts[key] = (d.counts[key] or 0) + 1
end

local function contains(list, seat)
  for _, value in ipairs(list or {}) do
    if value == seat then return true end
  end
  return false
end

-- The seat that acts for an offline initiator (lowest online seat).
local function representative(online)
  local best
  for _, seat in ipairs(online or {}) do
    if not best or seat < best then best = seat end
  end
  return best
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
    line.vote = { t0 = now, deadline = now + (duration or Dialogue.DURATION), votes = {} }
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
  return contains(online, cur.by) and cur.by or representative(online)
end

-- op advance: only the initiator (or the representative) moves the line on.
function Dialogue.advance(d, seat, online)
  if not contains(online, seat) then bump(d, "rejected"); return nil, "seat " .. tostring(seat) .. " is offline" end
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

local function tally(vote, count, online)
  local n = {}
  for _, seat in ipairs(online) do
    local k = vote.votes[seat]
    if k then n[k] = (n[k] or 0) + 1 end
  end
  local best, tied = 0, {}
  for k = 1, count do
    local v = n[k] or 0
    if v > best then best, tied = v, { k } elseif v == best and v > 0 then tied[#tied + 1] = k end
  end
  return best, tied
end

local function decide(d, line, k, reason, now, tick)
  line.result, line.reason, line.decidedAt, line.decidedTick = k, reason, now, tick
  if line.vote then line.vote.result, line.vote.reason = k, reason end
  d.shared.pending = { kind = "choice", line = line, k = k }
  bump(d, "decided")
  return "decided"
end

-- Applies the D057 rules to the shared main story vote.
local function evaluate(d, online, now, tick)
  local s = d.shared
  local line = s.line
  local vote = line and line.vote
  if not vote or line.result then return nil end
  local by = s.current.by
  vote.online = { table.unpack(online) }
  for seat in pairs(vote.votes) do
    if not contains(online, seat) then vote.votes[seat] = nil; vote.dropped = (vote.dropped or 0) + 1 end
  end
  if #online == 0 then return nil end
  local who = decider(d, online)
  local all = true
  for _, seat in ipairs(online) do
    if not vote.votes[seat] then all = false end
  end
  local expired = now >= vote.deadline
  if vote.waitTalker then
    local k = vote.votes[who]
    if k then return decide(d, line, k, "talker", now, tick) end
    return nil
  end
  if not all and not expired then return nil end
  local best, tied = tally(vote, #line.choices, online)
  if best == 0 then
    vote.waitTalker = true
    return nil
  end
  if #tied == 1 then return decide(d, line, tied[1], expired and not all and "deadline majority" or "majority", now, tick) end
  for _, seat in ipairs({ by, who }) do
    local k = vote.votes[seat]
    if k and contains(tied, k) then return decide(d, line, k, "tie talker", now, tick) end
  end
  return decide(d, line, tied[1], "tie lowest", now, tick)
end

-- op vote (choose is the same) of option k (1-based) on the shared choice
-- line: every online seat's vote on a main story choice, else the initiator's
-- choice.
function Dialogue.vote(d, seat, k, online, now, tick)
  if not contains(online, seat) then bump(d, "rejected"); return nil, "seat " .. tostring(seat) .. " is offline" end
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
  if vote.waitTalker then
    local who = decider(d, online)
    if seat ~= who then
      bump(d, "rejected")
      return nil, "time is up: seat " .. tostring(who) .. " decides"
    end
  end
  vote.votes[seat] = k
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
  if not contains(online, seat) then return -1 end
  return vote.votes[seat] or 0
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
      local left = line.result and 0 or math.max(0, vote.deadline - now)
      out.vote = { left = math.floor(left * 10 + 0.5) / 10, votes = votes, res = line.result,
        dec = vote.waitTalker and not line.result and (contains(vote.online, cur.by) and cur.by
          or representative(vote.online)) or nil }
    end
  end
  return out
end

-- D066 gathering: one at a time. reasons per seat: ok | talking | far | offline.
Dialogue.GATHER_REASONS = { ok = true, talking = true, far = true, offline = true }

function Dialogue.gatherStart(d, seat, npc, npcId, name, now, tick)
  if d.gather and not d.gather.result then return nil, "seat " .. d.gather.by .. " is gathering for " .. d.gather.name end
  d.serial = d.serial + 1
  d.gather = { id = d.serial, by = seat, npc = npc, npcId = npcId, name = name, t0 = now, startTick = tick, wait = {} }
  bump(d, "gathers")
  return d.gather
end

-- reasons: { [seat] = reason } for every seat; ready when every online seat is ok.
function Dialogue.gatherUpdate(d, reasons, now, tick)
  local gt = d.gather
  if not gt or gt.result then return nil end
  gt.wait = reasons
  local ready = true
  for _, why in pairs(reasons) do
    if why ~= "ok" and why ~= "offline" then ready = false end
  end
  if ready then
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
      tostring(line.advanced or "none"), vote and ("%.1f"):format(math.max(0, vote.deadline - now)) or "none",
      voteList(vote, maxPlayers), tostring(line.result or "none"), words(line.reason),
      tostring(vote ~= nil and vote.waitTalker == true), tostring(line.shownTick))
  end
  local last = s.last
  if last then
    out[#out + 1] = ("talkLast seat=%d id=%d name=%s lines=%d startTick=%s endTick=%s elapsed=%.3f"):format(last.by,
      last.id, words(last.name), last.n, tostring(last.startTick), tostring(last.endTick),
      (last.endedAt or 0) - (last.t0 or 0))
  end
  local ll = s.lastLine
  if ll and last then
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
