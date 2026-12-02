-- Dialogue as state (D056) and the dialogue choice vote (D057), authority
-- side. Pure state; no game calls (hack/dialogue.lua is the binding to the
-- stock narrative functions).
--
-- idle -> playing { id, name, initiator, line } -> idle. While a stock line
-- waits for input (NarrativeLogic.lua DisplayTextLine 985-1006):
--   wait = "advance"  only the initiator advances (D057: a line without
--                     choices is moved on by the seat that started it; the
--                     other seats watch);
--   wait = "choice"   every online seat votes (D057, the same countdown
--                     configuration as the exit vote, config.exitVoteSeconds):
--     * every online seat voted -> majority at once;
--     * deadline -> majority of the votes cast;
--     * a tie -> the initiator's vote; if it has none among the tied options,
--       the representative seat's (lowest online seat); else the lowest tied
--       option;
--     * deadline and no vote at all -> the initiator decides: its first vote
--       after the deadline is the result (as the stock single-player dialogue
--       waits for its player). If the initiator is offline, the
--       representative seat (lowest online seat) decides instead.
--     Offline seats (D022) do not take part: their vote is cleared when they
--     drop; a reconnected seat is undecided.
-- Every choice line is voted: a choice's result is shared world state
-- (GameState.TextLinesChoiceRecord, the relationship events of D057-3), so no
-- line is told apart as "main story" or not.
--
-- The caller supplies the online seats, the clock, and delivers a decided
-- advance or choice to the stock waiter once (Dialogue.take).

local Dialogue = { DURATION = 30, SHOW_RESULT = 3 }

function Dialogue.new()
  return { phase = "idle", serial = 0, lines = 0, counts = {} }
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

-- A stock PlayTextLines started: name = textLines.Name, initiator = the seat
-- whose context runs it, source = the speaking unit's stock name.
function Dialogue.start(d, name, initiator, source, now, tick)
  d.serial = d.serial + 1
  d.current = { id = d.serial, name = name, initiator = initiator, source = source, t0 = now, startTick = tick, n = 0 }
  d.phase = "playing"
  d.line, d.pending = nil, nil
  bump(d, "started")
  return d.current
end

-- The stock PlayTextLines returned.
function Dialogue.finish(d, now, tick)
  local cur = d.current
  if not cur then return end
  cur.endedAt, cur.endTick = now, tick
  d.last, d.current, d.line, d.pending = cur, nil, nil, nil
  d.phase = "idle"
  bump(d, "finished")
end

-- A stock DisplayTextLine started showing a line. info: speaker, key, raw,
-- portrait, box, narration, choices (list of ChoiceText keys), wait
-- ("advance" | "choice" | "auto").
function Dialogue.showLine(d, info, now, tick, duration)
  local cur = d.current
  if not cur then return nil end
  -- A choice's branch is shown from inside the choice line (stock
  -- DisplayTextLine 1069-1072 PlayTextLine): the choice line is over.
  if d.line then
    d.line.doneAt, d.line.doneTick = now, tick
    d.lastLine = d.line
  end
  cur.n = cur.n + 1
  d.lines = d.lines + 1
  local line = { n = cur.n, speaker = info.speaker, key = info.key, raw = info.raw, portrait = info.portrait,
    box = info.box, narration = info.narration, choices = info.choices, wait = info.wait, auto = info.auto,
    shownAt = now, shownTick = tick }
  if line.wait == "choice" then
    line.vote = { t0 = now, deadline = now + (duration or Dialogue.DURATION), votes = {} }
  end
  d.line, d.pending = line, nil
  return line
end

-- The stock DisplayTextLine returned (the line is over).
function Dialogue.lineDone(d, now, tick)
  local line = d.line
  if not line then return end
  line.doneAt, line.doneTick = now, tick
  d.lastLine, d.line, d.pending = line, nil, nil
end

-- The seat that decides when the initiator cannot (D057 note: lowest online).
local function representative(online)
  local best
  for _, seat in ipairs(online or {}) do
    if not best or seat < best then best = seat end
  end
  return best
end

-- op advance: seat asks the waiting line to move on.
function Dialogue.advance(d, seat, online)
  local line = d.line
  if not d.current or not line then bump(d, "rejected"); return nil, "no dialogue line" end
  if not contains(online, seat) then bump(d, "rejected"); return nil, "seat " .. tostring(seat) .. " is offline" end
  if line.wait == "choice" then bump(d, "rejected"); return nil, "line has choices: vote" end
  if line.wait ~= "advance" then bump(d, "rejected"); return nil, "line advances by itself" end
  local by = d.current.initiator
  if not contains(online, by) then by = representative(online) end
  if seat ~= by then
    bump(d, "rejected")
    return nil, "only the initiator (seat " .. tostring(by) .. ") advances"
  end
  if line.advanced then return "pending" end
  line.advanced = seat
  d.pending = { kind = "advance", line = line, seat = seat }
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
  local vote = line.vote
  vote.result, vote.reason, vote.decidedAt, vote.decidedTick = k, reason, now, tick
  d.pending = { kind = "choice", line = line, k = k }
  bump(d, "decided")
  return "decided"
end

-- Applies the D057 rules to the current choice line.
local function evaluate(d, online, now, tick)
  local line = d.line
  local vote = line and line.vote
  if not vote or vote.result then return nil end
  vote.online = { table.unpack(online) }
  for seat in pairs(vote.votes) do
    if not contains(online, seat) then vote.votes[seat] = nil; vote.dropped = (vote.dropped or 0) + 1 end
  end
  if #online == 0 then return nil end
  local initiator = d.current.initiator
  local decider = contains(online, initiator) and initiator or representative(online)
  local all = true
  for _, seat in ipairs(online) do
    if not vote.votes[seat] then all = false end
  end
  local expired = now >= vote.deadline
  if vote.waitInitiator then
    -- Deadline passed with no vote: the initiator's (or representative's) vote decides.
    local k = vote.votes[decider]
    if k then return decide(d, line, k, "initiator", now, tick) end
    return nil
  end
  if not all and not expired then return nil end
  local best, tied = tally(vote, #line.choices, online)
  if best == 0 then
    vote.waitInitiator = true
    return nil
  end
  if #tied == 1 then return decide(d, line, tied[1], expired and not all and "deadline majority" or "majority", now, tick) end
  for _, seat in ipairs({ initiator, decider }) do
    local k = vote.votes[seat]
    if k and contains(tied, k) then return decide(d, line, k, "tie initiator", now, tick) end
  end
  return decide(d, line, tied[1], "tie lowest", now, tick)
end

-- op vote (choose is the same): seat votes option k (1-based) of the line.
function Dialogue.vote(d, seat, k, online, now, tick)
  local line = d.line
  if not d.current or not line then bump(d, "rejected"); return nil, "no dialogue line" end
  if line.wait ~= "choice" then bump(d, "rejected"); return nil, "line has no choices" end
  if not contains(online, seat) then bump(d, "rejected"); return nil, "seat " .. tostring(seat) .. " is offline" end
  if type(k) ~= "number" or k % 1 ~= 0 or k < 1 or k > #line.choices then
    bump(d, "rejected")
    return nil, "no option " .. tostring(k) .. " (1-" .. #line.choices .. ")"
  end
  local vote = line.vote
  if vote.result then bump(d, "rejected"); return nil, "already decided (option " .. vote.result .. ")" end
  if vote.waitInitiator then
    local decider = contains(online, d.current.initiator) and d.current.initiator or representative(online)
    if seat ~= decider then
      bump(d, "rejected")
      return nil, "time is up: seat " .. tostring(decider) .. " decides"
    end
  end
  vote.votes[seat] = k
  bump(d, "votes")
  return evaluate(d, online, now, tick) or "voted"
end

-- Once per step.
function Dialogue.update(d, online, now, tick)
  return evaluate(d, online, now, tick)
end

-- The advance or choice to deliver to the stock waiter, once.
function Dialogue.take(d)
  local p = d.pending
  if not p or p.taken then return nil end
  return p
end

function Dialogue.delivered(d, p, now, tick)
  p.taken, p.at, p.tick = true, now, tick
  if p.kind == "advance" then p.line.advancedAt, p.line.advancedTick = now, tick
  else p.line.vote.deliveredAt, p.line.vote.deliveredTick = now, tick end
  d.delivered = (d.delivered or 0) + 1
  bump(d, p.kind == "advance" and "deliveredAdvance" or "deliveredChoice")
end

local function seatVote(vote, seat, online)
  if not contains(online, seat) then return -1 end
  return vote.votes[seat] or 0
end

-- snap2 room.dlg (D041: the dialogue is state): nil without a dialogue.
function Dialogue.view(d, now, maxPlayers)
  local cur, line = d and d.current, d and d.line
  if not cur then return nil end
  local out = { id = cur.id, name = cur.name, by = cur.initiator, src = cur.source, n = cur.n }
  if line then
    out.sp, out.key, out.raw, out.pt, out.box = line.speaker, line.key, line.raw, line.portrait, line.box
    out.nar = line.narration or nil
    out.wait = line.wait
    if line.choices and #line.choices > 0 then out.ch = { table.unpack(line.choices) } end
    local vote = line.vote
    if vote then
      local votes = {}
      for seat = 1, maxPlayers do votes[seat] = seatVote(vote, seat, vote.online or {}) end
      local left = vote.result and 0 or math.max(0, vote.deadline - now)
      out.vote = { left = math.floor(left * 10 + 0.5) / 10, votes = votes, res = vote.result,
        dec = vote.waitInitiator and not vote.result and (contains(vote.online, cur.initiator) and cur.initiator
          or representative(vote.online)) or nil }
    end
  end
  return out
end

local function stamp(value)
  return value and ("%.3f"):format(value) or "none"
end

local function words(value)
  return value == nil and "none" or (tostring(value):gsub("%s", "_"))
end

-- Status lines (status.txt, talk status).
function Dialogue.lines(d, now, maxPlayers)
  local counts = {}
  for key, n in pairs(d and d.counts or {}) do counts[#counts + 1] = key .. ":" .. n end
  table.sort(counts)
  local out = { ("talk phase=%s serial=%d lines=%d counts=%s"):format(d and d.phase or "idle", d and d.serial or 0,
    d and d.lines or 0, #counts > 0 and table.concat(counts, ",") or "none") }
  local cur = d and d.current
  if cur then
    out[#out + 1] = ("talkCurrent id=%d name=%s initiator=%s source=%s n=%d startTick=%s"):format(cur.id, words(cur.name),
      tostring(cur.initiator), words(cur.source), cur.n, tostring(cur.startTick))
  end
  local line = d and d.line
  if line then
    local vote = line.vote
    local votes = "none"
    if vote then
      local parts = {}
      for seat = 1, maxPlayers do parts[#parts + 1] = seat .. ":" .. seatVote(vote, seat, vote.online or {}) end
      votes = table.concat(parts, ",")
    end
    out[#out + 1] = ("talkLine n=%d wait=%s speaker=%s key=%s portrait=%s narration=%s choices=%s advanced=%s left=%s votes=%s result=%s reason=%s waitInitiator=%s shownTick=%s"):format(
      line.n, tostring(line.wait), words(line.speaker), words(line.key or (line.raw and "raw")), words(line.portrait),
      tostring(line.narration == true), line.choices and #line.choices > 0 and table.concat(line.choices, "|") or "none",
      tostring(line.advanced or "none"), vote and ("%.1f"):format(math.max(0, vote.deadline - now)) or "none", votes,
      tostring(vote and vote.result or "none"), words(vote and vote.reason), tostring(vote and vote.waitInitiator == true),
      tostring(line.shownTick))
  end
  local last = d and d.last
  if last then
    out[#out + 1] = ("talkLast id=%d name=%s initiator=%s lines=%d startTick=%s endTick=%s elapsed=%.3f"):format(last.id,
      words(last.name), tostring(last.initiator), last.n, tostring(last.startTick), tostring(last.endTick),
      (last.endedAt or 0) - (last.t0 or 0))
  end
  local ll = d and d.lastLine
  if ll then
    local vote = ll.vote
    out[#out + 1] = ("talkLastLine n=%d wait=%s key=%s advanced=%s advancedTick=%s result=%s reason=%s deliveredTick=%s doneTick=%s"):format(
      ll.n, tostring(ll.wait), words(ll.key or (ll.raw and "raw")), tostring(ll.advanced or "none"),
      tostring(ll.advancedTick or "none"), tostring(vote and vote.result or "none"), words(vote and vote.reason),
      tostring(vote and vote.deliveredTick or "none"), tostring(ll.doneTick))
  end
  return out
end

Dialogue.stamp = stamp
return Dialogue
