-- A seat's wallet as state sent to that seat's window (perseat; D057-2,
-- docs/testing.md rule 9: each guest window shows its own wallet). Pure.
--
--   wal = { v = <version>, r = { <resource> = <amount>, ... } }
--
-- * The authority reads each seat's wallet (hack/seat_personal.lua: its own
--   entries plus the world inventory, which every seat holds) and tracks a
--   version that grows with every change (Wallet.track). It rides in `own`
--   of the snap2 for that seat's connection only (like the prediction
--   configuration, multiplayer/seat_config.lua): the full table with a new
--   version and every REFRESH seconds, otherwise only the version.
-- * The guest keeps the newest version (client/view.lua) and draws one HUD
--   line (client/wallet_hud.lua): display only (D073).
local SeatState = import("multiplayer/seat_state.lua")

local Wallet = { REFRESH = 5, MAX = 256 }

-- The entries worth sending: positive finite numbers under a resource name.
function Wallet.clean(t)
  local out, n = {}, 0
  for name, amount in pairs(t or {}) do
    if type(name) == "string" and name:match("^[%w_]+$") and #name <= 64 and type(amount) == "number"
      and amount == amount and amount > 0 and amount < 1e15 and n < Wallet.MAX then
      out[name] = amount
      n = n + 1
    end
  end
  return out
end

-- tracker[seat] = { sig, v, r }; the version starts at 1 and grows by one per change.
function Wallet.track(tracker, seat, wallet)
  local r = Wallet.clean(wallet)
  local sig = SeatState.digest(r)
  local record = tracker[seat]
  if not record then
    record = { sig = sig, v = 1, r = r }
    tracker[seat] = record
  elseif record.sig ~= sig then
    record.sig, record.v, record.r = sig, record.v + 1, r
  end
  return record
end

-- The `wal` field for one connection. sent = the connection's memory.
function Wallet.ownField(record, sent, now)
  if not record then return nil end
  local wal = { v = record.v }
  if sent.v ~= record.v or not sent.at or now - sent.at >= Wallet.REFRESH then
    wal.r = record.r
    sent.v, sent.at = record.v, now
  end
  return wal
end

-- Guest: the newest wallet from an incoming `wal` and the kept one.
function Wallet.receive(kept, wal, seat)
  if type(wal) ~= "table" then return kept end
  if kept and kept.s == seat and wal.v < kept.v then return kept end
  local r = wal.r or (kept and kept.s == seat and kept.v == wal.v and kept.r) or nil
  return { s = seat, v = wal.v, r = r }
end

-- Sorted { name, amount } pairs.
function Wallet.items(r)
  local out = {}
  for name, amount in pairs(r or {}) do out[#out + 1] = { name, amount } end
  table.sort(out, function(a, b) return a[1] < b[1] end)
  return out
end

-- "name=amount,..." for readbacks.
function Wallet.text(r)
  local parts = {}
  for _, item in ipairs(Wallet.items(r)) do parts[#parts + 1] = item[1] .. "=" .. ("%.10g"):format(item[2]) end
  return #parts > 0 and table.concat(parts, ",") or "none"
end

return Wallet
