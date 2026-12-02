-- NPC dialogue as state (D056, D063) and the main-story choice vote (D057),
-- authority side. Pure state; no game calls (hack/dialogue.lua is the binding
-- to the stock narrative functions).
--
-- D063: every seat talks on its own. One session per seat (the seat that used
-- the NPC, its "talker"): idle -> playing { id, name, line } -> idle. Several
-- seats can be in a dialogue at once; a dialogue blocks only its talker. The
-- record of a line stays one per world (the stock TextLinesRecord: whoever
-- talks first hears it).
-- While a stock line waits for input (NarrativeLogic.lua DisplayTextLine 985-1006):
--   wait = "advance"  the talker advances (offline talker: the representative
--                     seat, the lowest online seat, so a dialogue never hangs);
--   wait = "choice"   the talker chooses (D063), unless the choice is a main
--                     story choice (its result is read by a main story gate,
--                     docs/research/dialogue-choice-gates.md): then every
--                     online seat votes (D057, the countdown of config.exitVoteSeconds):
--     * every online seat voted -> majority at once;
--     * deadline -> majority of the votes cast;
--     * a tie -> the talker's vote; if it has none among the tied options,
--       the representative seat's (lowest online seat); else the lowest tied option;
--     * deadline and no vote at all -> the talker decides: its first vote
--       after the deadline is the result (as the stock single-player dialogue
--       waits for its player); talker offline -> the representative seat.
--     Offline seats (D022) do not take part: a dropped seat's vote is cleared.
--
-- The caller supplies the online seats, the clock, and delivers a decided
-- advance or choice to the stock waiter of that seat once (Dialogue.take).

local Dialogue = { DURATION = 30 }

function Dialogue.new()
  return { serial = 0, lines = 0, counts = {}, sessions = {} }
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

-- The seat that acts for an offline talker (lowest online seat).
local function representative(online)
  local best
  for _, seat in ipairs(online or {}) do
    if not best or seat < best then best = seat end
  end
  return best
end

local function sortedSeats(d)
  local seats = {}
  for seat in pairs(d.sessions) do seats[#seats + 1] = seat end
  table.sort(seats)
  return seats
end

-- The session of a seat (nil without one).
function Dialogue.session(d, seat)
  return d and d.sessions[seat]
end

-- True while the seat is in a dialogue of its own.
function Dialogue.playing(d, seat)
  local s = d and d.sessions[seat]
  return s ~= nil and s.current ~= nil
end

-- True while some seat's shared dialogue plays (it blocks every seat).
function Dialogue.sharedPlaying(d)
  for _, s in pairs(d and d.sessions or {}) do
    if s.current and s.current.shared then return true end
  end
  return false
end

function Dialogue.anyPlaying(d)
  for _, s in pairs(d and d.sessions or {}) do
    if s.current then return true end
  end
  return false
end

-- A stock PlayTextLines started in the talker's context. shared (D064 team
-- events): every seat watches and is blocked; only the talker moves it on.
function Dialogue.start(d, seat, name, source, now, tick, shared)
  d.serial = d.serial + 1
  local s = d.sessions[seat] or {}
  d.sessions[seat] = s
  s.current = { id = d.serial, name = name, talker = seat, source = source, t0 = now, startTick = tick, n = 0,
    shared = shared or nil }
  s.line, s.pending = nil, nil
  bump(d, "started")
  return s.current
end

-- The stock PlayTextLines of that seat returned.
function Dialogue.finish(d, seat, now, tick)
  local s = d.sessions[seat]
  local cur = s and s.current
  if not cur then return end
  cur.endedAt, cur.endTick = now, tick
  s.last, s.current, s.line, s.pending = cur, nil, nil, nil
  bump(d, "finished")
end

-- A stock DisplayTextLine of that seat started showing a line. info: speaker,
-- key, raw, portrait, box, narration, choices, wait, auto; mainline: the
-- choices are a main story choice (vote).
function Dialogue.showLine(d, seat, info, now, tick, duration, mainline)
  local s = d.sessions[seat]
  local cur = s and s.current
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

-- The stock DisplayTextLine of that seat returned (the line is over).
function Dialogue.lineDone(d, seat, now, tick)
  local s = d.sessions[seat]
  local line = s and s.line
  if not line then return end
  line.doneAt, line.doneTick = now, tick
  s.lastLine, s.line, s.pending = line, nil, nil
end

-- The session a seat acts on: its own, else one whose talker is offline and
-- for which this seat is the representative.
local function actingSession(d, seat, online)
  local s = d.sessions[seat]
  if s and s.current and s.line then return s, seat end
  if not contains(online, seat) or representative(online) ~= seat then return nil end
  for _, owner in ipairs(sortedSeats(d)) do
    local other = d.sessions[owner]
    if other.current and other.line and not contains(online, owner) then return other, owner end
  end
end

-- op advance: the seat moves its own waiting line on.
function Dialogue.advance(d, seat, online)
  if not contains(online, seat) then bump(d, "rejected"); return nil, "seat " .. tostring(seat) .. " is offline" end
  local s, owner = actingSession(d, seat, online)
  if not s then bump(d, "rejected"); return nil, "seat " .. tostring(seat) .. " has no dialogue line" end
  local line = s.line
  if line.wait == "choice" then bump(d, "rejected"); return nil, "line has choices: choose" end
  if line.wait ~= "advance" then bump(d, "rejected"); return nil, "line advances by itself" end
  if line.advanced then return "pending" end
  line.advanced = seat
  s.pending = { kind = "advance", line = line, seat = owner, by = seat }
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

local function decide(d, s, owner, line, k, reason, now, tick)
  line.result, line.reason, line.decidedAt, line.decidedTick = k, reason, now, tick
  if line.vote then line.vote.result, line.vote.reason = k, reason end
  s.pending = { kind = "choice", line = line, k = k, seat = owner }
  bump(d, "decided")
  return "decided"
end

-- Applies the D057 rules to a session's main story vote.
local function evaluate(d, s, owner, online, now, tick)
  local line = s.line
  local vote = line and line.vote
  if not vote or line.result then return nil end
  vote.online = { table.unpack(online) }
  for seat in pairs(vote.votes) do
    if not contains(online, seat) then vote.votes[seat] = nil; vote.dropped = (vote.dropped or 0) + 1 end
  end
  if #online == 0 then return nil end
  local decider = contains(online, owner) and owner or representative(online)
  local all = true
  for _, seat in ipairs(online) do
    if not vote.votes[seat] then all = false end
  end
  local expired = now >= vote.deadline
  if vote.waitTalker then
    local k = vote.votes[decider]
    if k then return decide(d, s, owner, line, k, "talker", now, tick) end
    return nil
  end
  if not all and not expired then return nil end
  local best, tied = tally(vote, #line.choices, online)
  if best == 0 then
    vote.waitTalker = true
    return nil
  end
  if #tied == 1 then return decide(d, s, owner, line, tied[1], expired and not all and "deadline majority" or "majority", now, tick) end
  for _, seat in ipairs({ owner, decider }) do
    local k = vote.votes[seat]
    if k and contains(tied, k) then return decide(d, s, owner, line, k, "tie talker", now, tick) end
  end
  return decide(d, s, owner, line, tied[1], "tie lowest", now, tick)
end

-- The main story vote this seat takes part in: its own session's, else the
-- lowest talker's open vote.
local function voteSession(d, seat)
  local own = d.sessions[seat]
  if own and own.line and own.line.vote and not own.line.result then return own, seat end
  for _, owner in ipairs(sortedSeats(d)) do
    local s = d.sessions[owner]
    if s.line and s.line.vote and not s.line.result then return s, owner end
  end
end

-- op vote (choose is the same) of option k (1-based): the talker's choice on
-- its own choice line (D063), or this seat's vote on an open main story vote.
function Dialogue.vote(d, seat, k, online, now, tick)
  if not contains(online, seat) then bump(d, "rejected"); return nil, "seat " .. tostring(seat) .. " is offline" end
  local s, owner = voteSession(d, seat)
  if not s then
    s, owner = actingSession(d, seat, online)
    if not s or s.line.wait ~= "choice" then bump(d, "rejected"); return nil, "seat " .. tostring(seat) .. " has no choice to make" end
  end
  local line = s.line
  if type(k) ~= "number" or k % 1 ~= 0 or k < 1 or k > #line.choices then
    bump(d, "rejected")
    return nil, "no option " .. tostring(k) .. " (1-" .. #line.choices .. ")"
  end
  if line.result then bump(d, "rejected"); return nil, "already decided (option " .. line.result .. ")" end
  local vote = line.vote
  if not vote then
    -- D063: the talker's own choice.
    bump(d, "chosen")
    return decide(d, s, owner, line, k, seat == owner and "talker choice" or "representative choice", now, tick)
  end
  if vote.waitTalker then
    local decider = contains(online, owner) and owner or representative(online)
    if seat ~= decider then
      bump(d, "rejected")
      return nil, "time is up: seat " .. tostring(decider) .. " decides"
    end
  end
  vote.votes[seat] = k
  bump(d, "votes")
  return evaluate(d, s, owner, online, now, tick) or "voted"
end

-- Once per step: every session's main story vote.
function Dialogue.update(d, online, now, tick)
  for _, owner in ipairs(sortedSeats(d)) do evaluate(d, d.sessions[owner], owner, online, now, tick) end
end

-- The advances and choices to deliver to the stock waiters, each once.
function Dialogue.take(d)
  local out = {}
  for _, owner in ipairs(sortedSeats(d)) do
    local p = d.sessions[owner].pending
    if p and not p.taken then out[#out + 1] = p end
  end
  return out
end

function Dialogue.delivered(d, p, now, tick)
  p.taken, p.at, p.tick = true, now, tick
  if p.kind == "advance" then p.line.advancedAt, p.line.advancedTick = now, tick
  else p.line.deliveredAt, p.line.deliveredTick = now, tick end
  bump(d, p.kind == "advance" and "deliveredAdvance" or "deliveredChoice")
end

local function seatVote(vote, seat, online)
  if not contains(online, seat) then return -1 end
  return vote.votes[seat] or 0
end

local function sessionView(s, now, maxPlayers)
  local cur, line = s.current, s.line
  local out = { id = cur.id, name = cur.name, by = cur.talker, src = cur.source, n = cur.n, sh = cur.shared }
  if line then
    out.sp, out.key, out.raw, out.pt, out.box = line.speaker, line.key, line.raw, line.portrait, line.box
    out.nar = line.narration or nil
    out.wait = line.wait
    if line.choices and #line.choices > 0 then out.ch = { table.unpack(line.choices) } end
    local vote = line.vote
    if vote then
      local votes = {}
      for seat = 1, maxPlayers do votes[seat] = seatVote(vote, seat, vote.online or {}) end
      local left = line.result and 0 or math.max(0, vote.deadline - now)
      out.vote = { left = math.floor(left * 10 + 0.5) / 10, votes = votes, res = line.result,
        dec = vote.waitTalker and not line.result and (contains(vote.online, cur.talker) and cur.talker
          or representative(vote.online)) or nil }
    end
  end
  return out
end

-- snap2 room.dlg (D041: the dialogue is state): one entry per seat in a
-- dialogue, by seat; nil without any.
function Dialogue.view(d, now, maxPlayers)
  local out = {}
  for _, owner in ipairs(sortedSeats(d or { sessions = {} })) do
    local s = d.sessions[owner]
    if s.current then out[#out + 1] = sessionView(s, now, maxPlayers) end
  end
  return #out > 0 and out or nil
end

-- D066 gathering: a main story dialogue a seat starts at an NPC waits until
-- every online seat has ended its own dialogue and stands within the NPC's
-- use reach; then it plays as a shared dialogue. One gathering at a time.
-- reasons per seat: ok | talking | far | offline. The talker may cancel.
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

-- The talker cancels its gathering (the dialogue does not play).
function Dialogue.gatherCancel(d, seat, now, tick)
  local gt = d.gather
  if not gt or gt.result then bump(d, "rejected"); return nil, "no gathering" end
  if gt.by ~= seat then bump(d, "rejected"); return nil, "only the talker (seat " .. gt.by .. ") cancels" end
  gt.result, gt.doneAt, gt.doneTick = "cancelled", now, tick
  bump(d, "gatherCancelled")
  return "cancelled"
end

-- The gathering is over (its dialogue started, or it was cancelled and handled).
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

local function stamp(value)
  return value and ("%.3f"):format(value) or "none"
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

-- Status lines (status.txt, talk status): per seat with a session,
-- talkCurrent/talkLine/talkLast/talkLastLine carry seat=<talker>.
function Dialogue.lines(d, now, maxPlayers)
  local counts = {}
  for key, n in pairs(d and d.counts or {}) do counts[#counts + 1] = key .. ":" .. n end
  table.sort(counts)
  local playing = {}
  for _, owner in ipairs(sortedSeats(d or { sessions = {} })) do
    if d.sessions[owner].current then playing[#playing + 1] = owner end
  end
  local out = { ("talk phase=%s seats=%s serial=%d lines=%d counts=%s"):format(#playing > 0 and "playing" or "idle",
    #playing > 0 and table.concat(playing, ",") or "none", d and d.serial or 0, d and d.lines or 0,
    #counts > 0 and table.concat(counts, ",") or "none") }
  for _, owner in ipairs(sortedSeats(d or { sessions = {} })) do
    local s = d.sessions[owner]
    local cur = s.current
    if cur then
      out[#out + 1] = ("talkCurrent seat=%d id=%d name=%s source=%s n=%d shared=%s startTick=%s"):format(owner, cur.id,
        words(cur.name), words(cur.source), cur.n, tostring(cur.shared == true), tostring(cur.startTick))
    end
    local line = s.line
    if line then
      local vote = line.vote
      out[#out + 1] = ("talkLine seat=%d n=%d wait=%s speaker=%s key=%s portrait=%s narration=%s choices=%s mainline=%s advanced=%s left=%s votes=%s result=%s reason=%s waitTalker=%s shownTick=%s"):format(
        owner, line.n, tostring(line.wait), words(line.speaker), words(line.key or (line.raw and "raw")),
        words(line.portrait), tostring(line.narration == true),
        line.choices and #line.choices > 0 and table.concat(line.choices, "|") or "none", tostring(vote ~= nil),
        tostring(line.advanced or "none"), vote and ("%.1f"):format(math.max(0, vote.deadline - now)) or "none",
        voteList(vote, maxPlayers), tostring(line.result or "none"), words(line.reason),
        tostring(vote ~= nil and vote.waitTalker == true), tostring(line.shownTick))
    end
    local last = s.last
    if last then
      out[#out + 1] = ("talkLast seat=%d id=%d name=%s lines=%d startTick=%s endTick=%s elapsed=%.3f"):format(owner,
        last.id, words(last.name), last.n, tostring(last.startTick), tostring(last.endTick),
        (last.endedAt or 0) - (last.t0 or 0))
    end
    local ll = s.lastLine
    if ll then
      out[#out + 1] = ("talkLastLine seat=%d n=%d wait=%s key=%s mainline=%s advanced=%s advancedTick=%s result=%s reason=%s deliveredTick=%s doneTick=%s"):format(
        owner, ll.n, tostring(ll.wait), words(ll.key or (ll.raw and "raw")), tostring(ll.vote ~= nil),
        tostring(ll.advanced or "none"), tostring(ll.advancedTick or "none"), tostring(ll.result or "none"),
        words(ll.reason), tostring(ll.deliveredTick or "none"), tostring(ll.doneTick))
    end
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

Dialogue.stamp = stamp
return Dialogue
