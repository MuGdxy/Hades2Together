-- The seat's wallet as state for its own window (perseat,
-- src/multiplayer/seat_wallet.lua; protocol own.wal in src/protocol/messages.lua).
--   lua tests/seat_wallet.lua
local modules = {}
local env = setmetatable({}, { __index = _G })
function env.import(path)
  if not modules[path] then modules[path] = assert(loadfile("src/" .. path, "t", env))() end
  return modules[path]
end
local Wallet = env.import("multiplayer/seat_wallet.lua")
local Messages = env.import("protocol/messages.lua")
local Codec = env.import("protocol/codec.lua")

local function eq(a, b, what) if a ~= b then error(("%s: expected %s, got %s"):format(what, tostring(b), tostring(a)), 2) end end
local n = 0
local function check(name, fn) fn(); n = n + 1; print("ok   " .. name) end

check("versions grow only with a change", function()
  local tracker = {}
  eq(Wallet.track(tracker, 2, { MetaCurrency = 5 }).v, 1, "first")
  eq(Wallet.track(tracker, 2, { MetaCurrency = 5 }).v, 1, "same wallet")
  eq(Wallet.track(tracker, 2, { MetaCurrency = 6 }).v, 2, "changed")
  eq(Wallet.track(tracker, 2, { MetaCurrency = 6, Bad = 0 / 0, Zero = 0 }).v, 2, "NaN and zero entries are not sent")
end)

check("own.wal: full with a new version or a refresh, else the version only", function()
  local tracker, sent = {}, {}
  local record = Wallet.track(tracker, 1, { MixerFBoss = 1 })
  local wal = Wallet.ownField(record, sent, 0)
  eq(wal.v, 1, "version")
  eq(wal.r.MixerFBoss, 1, "full first")
  eq(Wallet.ownField(record, sent, 1).r, nil, "version only")
  assert(Wallet.ownField(record, sent, 1 + Wallet.REFRESH).r, "refresh")
  Wallet.track(tracker, 1, { MixerFBoss = 2 })
  eq(Wallet.ownField(record, sent, 7).r.MixerFBoss, 2, "new version full")
end)

check("protocol: snap2 own.wal validates and encodes", function()
  local snap = Messages.snap2(10, 1.5, nil, { 0, 0 }, {}, { false, false }, nil)
  snap.own = { s = 2, v = 1, wal = { v = 3, r = { MetaCurrency = 107, MixerFBoss = 1 } } }
  assert(Messages.validSnap2(snap), "valid")
  assert(Codec.encode(snap), "encodes")
  snap.own.wal.r["bad name"] = 1
  assert(not Messages.validSnap2(snap), "resource names are checked")
  snap.own.wal = { v = 3 }
  assert(Messages.validSnap2(snap), "version only")
end)

check("guest keeps the newest version", function()
  local kept = Wallet.receive(nil, { v = 2, r = { A = 1 } }, 2)
  kept = Wallet.receive(kept, { v = 1, r = { A = 9 } }, 2)
  eq(kept.r.A, 1, "older version ignored")
  kept = Wallet.receive(kept, { v = 2 }, 2)
  eq(kept.r.A, 1, "version only keeps the table")
  eq(Wallet.text({ B = 2, A = 1 }), "A=1,B=2", "readback text")
end)

print(("seat_wallet: %d passed"):format(n))
