-- This seat's personal state changes, sent up to the authority (D068-1,
-- D069-1; docs/research/hub-local.md §3, H4).
--
-- The one guest-side sender of the seat's personal partition (perseat
-- multiplayer/seat_state.lua: extract before and after, diff, chunk): a private
-- dialogue's records (client/talk_local.lua, D075) and the Crossroads local
-- play (client/hub_local.lua) both go through it, so the seat has one version
-- counter. A version is seatDelta parts on top of the version the authority
-- holds (base) and a seatCommit with the digest of its ops; the authority
-- answers seatAck (hack/seat_uplink.lua). A resend answer gives the
-- authority's version: the same ops are sent again on top of it.
--
-- One version in flight at a time: the next one waits for the receipt.

local SeatState = import("multiplayer/seat_state.lua")
local Messages = import("protocol/messages.lua")

local SeatUplink = { MAX_BYTES = 4096 }

function SeatUplink.new()
  return { v = 0, acked = nil, resendFrom = nil, inflight = nil, commits = 0, resends = 0, acks = 0, lastWhy = nil }
end

-- seatAck from the authority (Client:accept).
function SeatUplink.receive(st, msg)
  st.acked = msg.v
  if msg.resend then
    st.lastWhy = msg.why
    -- One version can draw two resend answers (its parts and its commit):
    -- the version already rebuilt on that base is not sent a second time.
    if st.inflight and st.inflight.base == msg.v then return true end
    st.resends = st.resends + 1
    if st.inflight then st.resendFrom = msg.v else st.v = msg.v end
  else
    st.acks = st.acks + 1
    if msg.v > st.v then st.v = msg.v end
    if st.inflight and msg.v >= st.inflight.v then st.inflight = nil end
  end
  return true
end

-- Whether a new version can be sent now (none in flight, no resend owed).
function SeatUplink.idle(st)
  return st.inflight == nil and st.resendFrom == nil
end

local function emit(st, ops, send, owner)
  local base = st.v
  local v = base + 1
  for _, part in ipairs(SeatState.chunk(ops, { version = v, base = base, maxBytes = SeatUplink.MAX_BYTES })) do
    send(Messages.seatDelta(part.v, part.base, part.i, part.n, part.ops))
  end
  send(Messages.seatCommit(v, base, SeatState.digest(ops)))
  st.inflight = { v = v, base = base, ops = ops, owner = owner }
  st.commits = st.commits + 1
  return v
end

-- Sends `ops` (SeatState.diff) as the next version; returns it. A caller
-- whose ops are empty sends nothing (the version stays st.v). owner: who
-- resends it after a resend answer ("talk" | "hub").
function SeatUplink.send(st, ops, send, owner)
  if #ops == 0 then return st.v end
  return emit(st, ops, send, owner)
end

-- After a resend answer: the version in flight again, on top of the
-- authority's version. Returns the new version, or nil when nothing is owed.
function SeatUplink.resend(st, send)
  if not st.resendFrom then return nil end
  local from = st.resendFrom
  st.resendFrom = nil
  if not st.inflight then return nil end
  st.v = from
  return emit(st, st.inflight.ops, send, st.inflight.owner)
end

function SeatUplink.line(st)
  return ("seatUplink v=%d acked=%s inflight=%s commits=%d acks=%d resends=%d why=%s"):format(st.v, tostring(st.acked or "none"),
    tostring(st.inflight and st.inflight.v or "none"), st.commits, st.acks, st.resends, tostring(st.lastWhy or "none"))
end

return SeatUplink
