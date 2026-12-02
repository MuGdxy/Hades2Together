-- A seat's personal state changes from its guest (D068-1, D069-1;
-- docs/research/hub-local.md §3, H4).
--
-- The one authority-side receiver of the seat uplink (client/seat_uplink.lua):
-- a private dialogue's records (D075) and the Crossroads local play both
-- arrive here. Per seat: the version the authority holds (v), the parts of
-- the version being received (by its base), and counts. A commit is taken
-- when its base is the seat's version, its parts assemble and their digest
-- matches; only paths of the seat's own partition are written (perseat
-- gameplay/seat_state.lua classify; a world path is refused and counted:
-- world writes are requests, D069-2/D070), through perseat's one write entry
-- Game:SeatPersonalApply. The answer is seatAck (resend: the seat's version,
-- the guest sends the same ops again on top of it).
--
-- Also the per-seat outbox the server takes every step (SeatSend,
-- TakeSeatMessages): seatAck and the dialogue's talkLocal.

local SeatState = import("gameplay/seat_state.lua")
local WorldMerge = import("gameplay/world_merge.lua")
local Messages = import("protocol/messages.lua")

local Part = { methods = {} }
local Game = Part.methods

function Game:SeatUplink(seat)
  self.seatUplinks = self.seatUplinks or {}
  local p = self.seatUplinks[seat]
  if not p then
    p = { v = 0, parts = {}, commits = 0, applied = 0, rejected = 0, resends = 0, merged = 0 }
    self.seatUplinks[seat] = p
  end
  return p
end

-- Messages to one seat's guest (taken by the server every step).
function Game:SeatSend(seat, msg)
  self.seatOut = self.seatOut or {}
  self.seatOut[seat] = self.seatOut[seat] or {}
  local out = self.seatOut[seat]
  out[#out + 1] = msg
end

function Game:TakeSeatMessages(seat)
  local out = self.seatOut and self.seatOut[seat]
  if not out or #out == 0 then return nil end
  self.seatOut[seat] = {}
  return out
end

local function resend(self, seat, p, why)
  p.resends = p.resends + 1
  p.lastWhy = (tostring(why):gsub("[^%w_]", "_"))
  self:SeatSend(seat, Messages.seatAck(p.v, true, p.lastWhy))
  return nil, why
end

-- seatDelta / seatCommit from `seat`'s guest. Returns "part" | "applied", or
-- nil and why (a resend answer was sent).
function Game:SeatUplinkMessage(seat, msg)
  local p = self:SeatUplink(seat)
  if msg.t == "seatDelta" then
    if msg.base ~= p.v then return resend(self, seat, p, "base " .. msg.base .. " is not the seat's version " .. p.v) end
    p.parts[msg.v] = p.parts[msg.v] or {}
    p.parts[msg.v][#p.parts[msg.v] + 1] = msg
    return "part"
  end
  if msg.t ~= "seatCommit" then return nil, "unknown " .. tostring(msg.t) end
  local parts = p.parts[msg.v]
  p.parts[msg.v] = nil
  if msg.base ~= p.v then return resend(self, seat, p, "base " .. msg.base .. " is not the seat's version " .. p.v) end
  local ops, why = SeatState.assemble(parts or {})
  -- Transfer check: the digest of the ops (the state digest is the sync check's, D069-3).
  if ops and SeatState.digest(ops) ~= msg.digest then ops, why = nil, "digest mismatch" end
  if not ops then return resend(self, seat, p, why) end
  -- The seat's own partition (set/del), and the increments of commutative
  -- world keys (merge ops, D070 class 2), reduced into the world by their
  -- operator. Any other world write is refused and counted (a request, D069-2).
  local accepted = {}
  for _, op in ipairs(ops) do
    if Messages.SEAT_MERGE_OPS[op.op] then
      local ok, why = false, "no GameState"
      if op.path[1] == "GameState" and type(rom.game.GameState) == "table" then ok, why = WorldMerge.apply(rom.game.GameState, op) end
      if ok then p.merged = (p.merged or 0) + 1
      else p.rejected = p.rejected + 1; p.lastRejected = table.concat(op.path, ".", 1, #op.path) .. ":" .. tostring(why) end
    else
      local part = SeatState.classify(op.path[1] .. "." .. tostring(op.path[2]), op.path[3])
      if part == "personal" then accepted[#accepted + 1] = op
      else p.rejected = p.rejected + 1; p.lastRejected = table.concat(op.path, ".", 1, #op.path) end
    end
  end
  if type(self.SeatPersonalApply) ~= "function" then
    p.rejected, p.error = p.rejected + #accepted, "no per-seat partitions (perseat)"
  else
    local result, err = self:SeatPersonalApply(seat, accepted)
    if result then
      p.applied = p.applied + (result.applied or 0)
      -- perseat lists the refused paths with their reason.
      local refused = type(result.refused) == "table" and result.refused or {}
      p.rejected = p.rejected + #refused
      if refused[1] then p.lastRejected = tostring(refused[#refused]):gsub("%s", "_") end
      p.digest, p.error = result.digest, nil
    else
      -- The partition did not take them (seat context off): refused, counted and reported.
      p.rejected, p.error = p.rejected + #accepted, tostring(err)
    end
  end
  p.v, p.commits = msg.v, p.commits + 1
  p.lastOps = {}
  for i, op in ipairs(accepted) do
    if i > 6 then break end
    p.lastOps[#p.lastOps + 1] = op.op .. ":" .. table.concat(op.path, ".", 1, #op.path)
  end
  self:SeatSend(seat, Messages.seatAck(p.v))
  return "applied"
end

-- Status lines: one per seat with an uplink.
function Game:SeatUplinkLines(lines)
  lines = lines or {}
  local seats = {}
  for seat in pairs(self.seatUplinks or {}) do seats[#seats + 1] = seat end
  table.sort(seats)
  for _, seat in ipairs(seats) do
    local p = self.seatUplinks[seat]
    lines[#lines + 1] = ("seatUplink seat=%d v=%d commits=%d applied=%d merged=%d rejected=%d resends=%d digest=%s error=%s last=%s rejectedLast=%s why=%s"):format(
      seat, p.v, p.commits, p.applied, p.merged or 0, p.rejected, p.resends, tostring(p.digest or "none"),
      p.error and p.error:gsub("%s", "_") or "none",
      p.lastOps and #p.lastOps > 0 and table.concat(p.lastOps, ",") or "none", tostring(p.lastRejected or "none"),
      tostring(p.lastWhy or "none"))
  end
  return lines
end

return Part
