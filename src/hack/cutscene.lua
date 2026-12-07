-- D137 MP-05 Optional Cutscene Consensus Coordinator (authority wiring).
-- Part of the Game class (hack/game.lua).
--
-- D137 §5.3 MP-05 & §9.4 V-02 invariants:
--   1. Runs ONLY over the explicit protocol-subscribed seat set (`subscribedSeats`).
--      When `subscribedSeats` is empty (e.g. headless authority or zero subscribers),
--      consensus passes instantaneously with `active = false, reason = "no_subscribers"`.
--   2. NEVER freezes enemies, projectiles, or gameplay timers (`XH-03`) and NEVER
--      hooks retail presentation / AI callbacks (`SetupAI`, `DoAttack`, `AIWait`,
--      `BossIntro`, `PhaseTransition`, `MAJOR_CUTSCENES`) to reverse-lock authority T.
--   3. Pure Layer-2 protocol state (`MP-05`): `partial T / partial V == 0`.

local Cutscene = import("multiplayer/cutscene.lua")
local Messages = import("protocol/messages.lua")
local Session = import("protocol/session.lua")
local MpApi = import("multiplayer/mp_api.lua")
local Util = import("hack/game_util.lua")
local roomInstance = Util.roomInstance

local Part = { methods = {} }
local Game = Part.methods

Part.BLOCK_NAME = "H2TCutsceneConsensus"
Part.NOTIFY_DONE = "H2TCutsceneConsensusDone"

local function cutsceneClock(self)
  return self.roomSyncClock and self.roomSyncClock() or os.clock()
end

local function cutsceneTimeout(override, minDefault)
  if type(override) == "number" and override == override and override > 0 and override < math.huge then
    return override
  end
  local cfg = config and config.cutsceneTimeout
  local base = Cutscene.timeout(cfg)
  if type(minDefault) == "number" and minDefault > base and base >= Cutscene.TIMEOUT then
    return minDefault
  end
  return base
end

local function currentInst(self)
  local g = rom and rom.game
  if type(g) ~= "table" then return nil end
  if type(self.ActiveRoom) ~= "function" or type(self.LoadedRoom) ~= "function" then return nil end
  local room = self:ActiveRoom(g)
  local load = room and self:LoadedRoom(room)
  return load and roomInstance(self, load) or nil
end

local function notifyDone(g, id)
  if type(g) ~= "table" or type(g.notifyExistingWaiters) ~= "function" then return end
  pcall(g.notifyExistingWaiters, Part.NOTIFY_DONE)
  if id ~= nil then
    pcall(g.notifyExistingWaiters, Part.NOTIFY_DONE .. "#" .. tostring(id))
  end
end

local function normalizeSubscribedList(self, explicit)
  local onlineSet
  if type(self.OnlineSeats) == "function" then
    local online = self:OnlineSeats()
    if type(online) == "table" then
      onlineSet = {}
      for i = 1, #online do onlineSet[online[i]] = true end
    end
  end
  local seen, out = {}, {}
  local function addSeat(seat)
    if type(seat) == "number" and seat >= 1 and seat % 1 == 0 and not seen[seat] then
      if onlineSet == nil or onlineSet[seat] then
        seen[seat] = true
        out[#out + 1] = seat
      end
    end
  end
  if type(explicit) == "table" then
    if #explicit > 0 then
      for i = 1, #explicit do addSeat(explicit[i]) end
    else
      for seat, enabled in pairs(explicit) do
        if enabled == true then addSeat(seat) end
      end
    end
  else
    for seat, enabled in pairs(self.cutsceneSubscribedSeats or {}) do
      if enabled == true then addSeat(seat) end
    end
  end
  table.sort(out)
  return out
end

function Game:CutsceneState()
  self.cutsceneBarrier = self.cutsceneBarrier or Cutscene.new()
  self.cutsceneSubscribedSeats = self.cutsceneSubscribedSeats or {}
  return self.cutsceneBarrier
end

-- Explicit MP-05 protocol subscription management (never infers from visual/headless mode).
function Game:CutsceneSubscribe(seat, subscribed)
  if type(seat) ~= "number" or seat < 1 or seat % 1 ~= 0 then
    return false, "invalid seat"
  end
  self:CutsceneState()
  if subscribed == false then
    self.cutsceneSubscribedSeats[seat] = nil
  else
    self.cutsceneSubscribedSeats[seat] = true
  end
  return true, self:CutsceneSubscribedSeats()
end

function Game:CutsceneSubscribedSeats()
  return normalizeSubscribedList(self, nil)
end

function Game:CutsceneBarrierActive()
  local st = self.cutsceneBarrier
  return st ~= nil and st.active == true
end

-- MP-05: only subscribed seats currently in "watching" state have optional观影共识 active;
-- unsubscribed seats are NEVER blocked.
function Game:CutsceneBarrierBlocks(seat)
  local st = self.cutsceneBarrier
  if not st or st.active ~= true then return false end
  if seat == nil then return false end
  return type(st.states) == "table" and st.states[seat] == "watching"
end

-- Starts an MP-05 consensus strictly over explicit `subscribedSeats` (defaults to
-- `self:CutsceneSubscribedSeats()`). Never applies world freeze or mutates XH-03 timers.
-- Returns id, active, reason.
function Game:StartCutsceneBarrier(kind, timeout, cue, subscribedSeats)
  if not self.session or not Session.isAuthority(self.session) then
    return nil, false, "requires local authority"
  end
  kind = kind or "StoryCutscene"
  if not Messages.validResourceName(kind) then
    return nil, false, "invalid cutscene kind"
  end
  if cue ~= nil and not Messages.validCutsceneCue(cue) then
    return nil, false, "invalid cutscene cue"
  end
  local st = self:CutsceneState()
  local participants = normalizeSubscribedList(self, subscribedSeats)
  if #participants == 0 then
    local id = Cutscene.start(st, kind, {}, cutsceneClock(self), cutsceneTimeout(timeout), currentInst(self), cue)
    st.reason = "no_subscribers"
    notifyDone(rom and rom.game, id)
    return id, false, "no_subscribers"
  end
  local id, active, reason = Cutscene.start(
    st, kind, participants, cutsceneClock(self), cutsceneTimeout(timeout), currentInst(self), cue
  )
  if not active then
    notifyDone(rom and rom.game, id)
  elseif rom and rom.log and rom.log.info then
    local line = "[H2T-cutscene] " .. Cutscene.line(st)
    pcall(function() rom.log.info(line) end)
  end
  return id, active, reason
end

-- Records an explicit MP-05 E_CUTSCENE(cutId, "done"|"skip") report from a subscribed seat.
function Game:CutsceneReport(seat, id, op, now, source)
  local st = self:CutsceneState()
  local t = now or cutsceneClock(self)
  local wasActive, activeId = st.active, st.id
  local ok, status
  if id ~= nil and st.id ~= nil and id ~= st.id then
    st.counts = st.counts or {}
    st.counts.stale = (st.counts.stale or 0) + 1
    ok, status = false, "stale id"
  else
    ok, status = Cutscene.report(st, seat, op, t)
  end
  st.requests = st.requests or {}
  st.requests[seat] = {
    seat = seat, id = id or activeId, op = op, source = source or "cli",
    ok = ok == true, status = status, at = t,
    n = ((st.requests[seat] and st.requests[seat].n) or 0) + 1,
  }
  if wasActive and not st.active then
    notifyDone(rom and rom.game, activeId)
    if rom and rom.log and rom.log.info then
      local line = "[H2T-cutscene] " .. Cutscene.line(st)
      pcall(function() rom.log.info(line) end)
    end
  end
  return ok, status
end

-- Per-frame MP-05 update: prunes offline/unsubscribed seats and checks deadlineSec.
-- Never freezes enemies, projectiles, or gameplay timers.
function Game:UpdateCutsceneBarrier()
  local st = self.cutsceneBarrier
  if not st or not st.active then return end
  local now = cutsceneClock(self)
  local activeId = st.id
  local inst = currentInst(self)
  if st.inst ~= nil and inst ~= nil and inst ~= st.inst then
    Cutscene.abandon(st, "abandoned", now)
    notifyDone(rom and rom.game, activeId)
    return
  end
  local activeSubscribers = normalizeSubscribedList(self, nil)
  Cutscene.syncOnline(st, activeSubscribers, now)
  if st.active then
    Cutscene.step(st, now)
  end
  if not st.active then
    notifyDone(rom and rom.game, activeId)
  end
end

function Game:CutsceneAbandon(reason, now)
  local st = self.cutsceneBarrier
  if not st or not st.active then return false end
  local activeId = st.id
  Cutscene.abandon(st, reason or "abandoned", now or cutsceneClock(self))
  notifyDone(rom and rom.game, activeId)
  return true
end

function Game:CutsceneClosed(now)
  return self:CutsceneAbandon("server_closed", now)
end

-- snap2 room.cut wire view (only non-nil while explicit MP-05 consensus is active).
function Game:CutsceneView(inst)
  local st = self.cutsceneBarrier
  if not st or not st.active then return nil end
  return Cutscene.wire(st, cutsceneClock(self), inst)
end

-- D137 V-02: Zero reverse-locking hooks on retail AI / presentation entries!
-- Authority simulation T never pauses or freezes waiting on client rendering callbacks.
function Game:CutsceneHooks()
  return {}
end

function Game:CutsceneLines()
  local st = self.cutsceneBarrier
  local subs = self:CutsceneSubscribedSeats()
  local subStr = #subs > 0 and table.concat(subs, ",") or "none"
  local lines = {
    Cutscene.line(st) .. (" subscribed=%s worldLock=false"):format(subStr),
  }
  local requests = st and st.requests or {}
  local seats = {}
  for seat in pairs(requests) do seats[#seats + 1] = seat end
  table.sort(seats)
  for _, seat in ipairs(seats) do
    local r = requests[seat]
    lines[#lines + 1] = ("cutsceneRequest seat=%d n=%d id=%s op=%s source=%s ok=%s status=%s at=%.3f"):format(
      seat, r.n, tostring(r.id or "none"), tostring(r.op), tostring(r.source),
      tostring(r.ok), tostring(r.status or "none"):gsub("%s", "_"), r.at or 0)
  end
  return lines
end

-- Console: cutscene status | subscribe <seat> | unsubscribe <seat> | start [kind] [timeout] | done|skip <seat> [id]
function Game:CutsceneCommand(words)
  local req = words[#words] and words[#words]:match("^req=([%w_%-]+)$")
  local n = req and #words - 1 or #words
  local tail = req and (" req=" .. req) or ""
  local verb = words[2]
  local function reply(head)
    local out = { head .. tail }
    for _, line in ipairs(self:CutsceneLines()) do out[#out + 1] = "  " .. line end
    return table.concat(out, "\n")
  end
  if verb == "status" and n == 2 then
    return reply("OK cutscene status")
  end
  if (verb == "subscribe" or verb == "unsubscribe") and n == 3 then
    local seat = tonumber((words[3] or ""):match("^[1-9]%d*$") or "")
    if not seat then
      return "ERR usage: cutscene subscribe|unsubscribe <seat>" .. tail
    end
    local ok, why = self:CutsceneSubscribe(seat, verb == "subscribe")
    if not ok then return "ERR cutscene " .. verb .. " " .. tostring(why) .. tail end
    return reply(("OK cutscene %s seat=%d"):format(verb, seat))
  end
  if verb == "start" and n >= 2 and n <= 4 then
    local kind = n >= 3 and words[3] or "StoryCutscene"
    local timeout = n == 4 and tonumber(words[4]) or nil
    if n == 4 and (not timeout or timeout <= 0) then
      return "ERR cutscene start invalid timeout" .. tail
    end
    local id, active, reason = self:StartCutsceneBarrier(kind, timeout)
    if not id then return "ERR cutscene start " .. tostring(reason) .. tail end
    return reply(("OK cutscene start id=%d kind=%s active=%s"):format(id, kind, tostring(active)))
  end
  if (verb == "done" or verb == "skip") and (n == 3 or n == 4) then
    local seat = tonumber((words[3] or ""):match("^[1-9]%d*$") or "")
    local id = n == 4 and tonumber((words[4] or ""):match("^[1-9]%d*$") or "") or nil
    if not seat or (n == 4 and not id) then
      return "ERR usage: cutscene done|skip <seat> [id]" .. tail
    end
    if not (self.session and self.session.slots[seat]) then
      return "ERR cutscene " .. verb .. " seat=" .. seat .. " is not in the roster" .. tail
    end
    local ok, status = MpApi.authorityCall(self, "cutsceneBarrier", "report", seat, id, verb, nil, "cli")
    if not ok then
      return reply("ERR cutscene " .. verb .. " seat=" .. seat .. " " .. tostring(status))
    end
    return reply("OK cutscene " .. verb .. " seat=" .. seat .. " status=" .. tostring(status))
  end
  return "ERR usage: cutscene status | cutscene subscribe|unsubscribe <seat> | cutscene start [kind] [timeout] | cutscene done|skip <seat> [id]" .. tail
end

return Part
