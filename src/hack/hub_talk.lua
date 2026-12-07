-- Main story dialogue as a sync point in the local Crossroads (hub H7, D066;
-- docs/research/hub-local.md §4, lead 2026-12-02). Part of the Game class;
-- authority.
--
-- A seat's local retail chose main story lines at an NPC (the guest gate
-- refused the local play and sent hubTalk). The guests stay in local mode:
--   1. gather: every online seat on the NPC's map, within its use distance,
--      not in a dialogue (positions from the presence relay, D073; offline
--      seats are not waited for, D080);
--   2. hold and flush: the merge's flush (kind talk): every seat holds its
--      input and sends its increments up;
--   3. execute (D078: data only, in the initiator's context): dialog's
--      Game:UseNpc on the authority's own NPC, its main story gathering
--      already completed via multiplayer/barrier.lua + Dialogue.gatherComplete
--      (B11); the shared dialogue is room.dlg in snap2 and every guest
--      presents it in its own Crossroads;
--   4. end: when the dialogue is over, every seat gets the world and its own
--      partition (its records), and its hold ends.
-- An NPC the authority does not have on its map refuses the request (the
-- authority would have to load that map first; not needed yet).

local Session = import("protocol/session.lua")
local Messages = import("protocol/messages.lua")
local Barrier = import("multiplayer/barrier.lua")
local Dialogue = import("multiplayer/dialogue.lua")
local Mainline = import("gameplay/mainline_choices.lua")
local HubRoom = import("hack/hub_room.lua")

local GATHER_LABELS = { empty = "ready", ready = "ready" }

local Part = { methods = {} }
local Game = Part.methods

local DEFAULT_REACH = 200

-- The authority's NPC unit or object of that name on its map.
local function findNpc(g, name)
  for _, unit in pairs(g.ActiveEnemies or {}) do
    if type(unit) == "table" and unit.Name == name and unit.ObjectId then return unit end
  end
  for _, obj in pairs(g.MapState and g.MapState.ActiveObstacles or {}) do
    if type(obj) == "table" and obj.Name == name and obj.ObjectId then return obj end
  end
end

function Game:HubTalkState()
  self.hubTalk = self.hubTalk or { served = 0, refused = 0 }
  return self.hubTalk
end

-- A main story gift (perseat Game:TeamGift: every online seat pays its own
-- share, the giver's retail GiveGift plays its dialogue shared): the same
-- gathering, flush and end as a main story dialogue.
function Game:HubGift(seat, msg, now)
  local status, why = self:HubTalk(seat, { npc = msg.npc, lines = msg.lines, gift = msg }, now)
  return status, why
end

function Game:HubTalk(seat, msg, now)
  local s = self:HubTalkState()
  local mode, map = self:HubMode()
  if mode ~= "local" then return nil, "not in local mode" end
  if not msg.gift and (type(self.TalkMainlineDialogue) ~= "function" or not self:TalkMainlineDialogue(msg.lines)) then
    s.refused = s.refused + 1
    return nil, msg.lines .. " is not main story"
  end
  local g = rom.game
  local loads = g.SessionState and g.SessionState.MapLoads
  -- A sync point of an earlier map load is over (live run 38: one left
  -- playing by an aborted run was joined after a reset).
  if s.current and s.current.load ~= nil and s.current.load ~= loads and s.current.state ~= "done" then
    s.current.state, s.current.why = "failed", "map reloaded"
  end
  if s.current and s.current.state ~= "done" and s.current.state ~= "failed" then return "open" end
  local npc = findNpc(g, msg.npc)
  if not npc then
    s.refused = s.refused + 1
    return nil, "no " .. msg.npc .. " on " .. tostring(map)
  end
  local x, y = msg.x, msg.y
  if type(x) ~= "number" or type(y) ~= "number" then
    local p = type(g.GetLocation) == "function" and g.GetLocation({ Id = npc.ObjectId }) or nil
    x, y = p and (p.X or p.x), p and (p.Y or p.y)
  end
  if type(x) ~= "number" then s.refused = s.refused + 1; return nil, "no location for " .. msg.npc end
  local concludes = not msg.gift and Mainline.flashbackEnd ~= nil and Mainline.flashbackEnd[msg.lines] == true or nil
  s.serial = (s.serial or 0) + 1
  s.current = { id = s.serial, initiator = seat, npc = npc, name = msg.npc, lines = msg.lines, map = map, x = x, y = y,
    load = g.SessionState and g.SessionState.MapLoads, gift = msg.gift, concludes = concludes,
    reach = npc.InteractDistance or DEFAULT_REACH, state = "gathering", started = now, reasons = {},
    barrier = Barrier.new({ now = now }) }
  self:HubTalkStep(now)
  return "opened"
end

-- snap2 room.gat while a local-mode main story dialogue gathers (D065/D066/D089):
-- uses the same prompt keys as puppet-mode gathering (offline seats do not block).
function Game:HubTalkGatherView(maxPlayers)
  local d = self.hubTalk and self.hubTalk.current
  if not d or d.state ~= "gathering" then return nil end
  local cap = maxPlayers or Session.capacity(self.session)
  local on = {}
  for _, seat in ipairs(self:OnlineSeats()) do on[seat] = true end
  local wait = {}
  for s = 1, cap do
    if not on[s] then wait[s] = "offline"
    elseif d.reasons[s] == "ok" then wait[s] = "ok"
    elseif d.reasons[s] == "busy" then wait[s] = "talking"
    else wait[s] = "far" end
  end
  return { id = d.id, by = d.initiator, npc = d.name, name = d.lines, wait = wait }
end

local function reason(self, d, seat)
  local st = self:HubLocalState()
  local pos = st.positions and st.positions[seat]
  if not pos then return "unknown" end
  if pos.map ~= d.map then return "map" end
  if pos.busy then return "busy" end
  if math.sqrt((pos.x - d.x) ^ 2 + (pos.y - d.y) ^ 2) > d.reach then return "far" end
  return "ok"
end

function Game:HubTalkStep(now)
  local s = self:HubTalkState()
  local d = s.current
  if not d then return end
  -- A sync point belongs to the map load it was opened in (live runs 31, 38:
  -- one left open by an aborted run was joined after a reset). For D089
  -- (a dialogue whose ConcludeFlashback loads Hub_Main), the new hub map load
  -- IS the completion of the sync point (ObserveHubEntry committed Hub_Main).
  do
    local g = rom.game
    if d.state ~= "done" and d.state ~= "failed" and d.load ~= nil and g.SessionState and g.SessionState.MapLoads ~= d.load then
      if d.concludes and d.state == "playing" then
        local active = self:ActiveRoom(g)
        if not active then return end -- between Flashback_Hub_Main and Hub_Main
        if HubRoom.isMap(g, active.Name) and active.Name ~= d.map then
          local st = self:HubLocalState()
          local rec = d.rec
          if rec then
            rec.state, rec.ms = "done", math.floor(((now or 0) - (rec.started or 0)) * 1000 + 0.5)
            if st.mergesOpen then st.mergesOpen[rec.id] = nil end
          end
          d.state, d.toMap = "done", active.Name
          d.ms = math.floor(((now or 0) - (d.started or 0)) * 1000 + 0.5)
          s.served = s.served + 1
          return
        end
      end
      d.state, d.why = "failed", "map reloaded"
      local st = self:HubLocalState()
      if d.merge and st.mergesOpen then st.mergesOpen[d.merge] = nil end
      return
    end
  end
  if d.state == "gathering" then
    if not (self.session and Session.online(self.session, d.initiator)) then
      if d.barrier then Barrier.finish(d.barrier, "initiator offline", now, false) end
      d.state, d.why = "failed", "initiator offline"
      return
    end
    local online = self:OnlineSeats()
    d.reasons = {}
    for _, seat in ipairs(online) do d.reasons[seat] = reason(self, d, seat) end
    d.barrier = d.barrier or Barrier.new({ now = d.started or now })
    Barrier.syncReasons(d.barrier, d.reasons, online)
    if Barrier.check(d.barrier, now, GATHER_LABELS) then
      d.state, d.gatherMs = "flush", math.floor(((now or 0) - (d.started or 0)) * 1000 + 0.5)
      d.merge = self:HubMergeStart(d.map, online, now, "talk")
    end
  elseif d.state == "playing" then
    -- Positive signals (live run 37: a dialogue that was never seen playing
    -- left the sync point and the holds open): a talk is over when dialog
    -- counted a shared dialogue finished since the execution (or the use
    -- started none); a gift when every seat task it started has ended and no
    -- dialogue plays. For D089 (ConcludeFlashback), once concluded the map load
    -- to Hub_Main finishes the sync point (guests stay held until Hub_Main's commit).
    local st = self:HubLocalState()
    if d.concludes and st.concludedLoad ~= nil and st.concludedLoad == d.load then
      d.concluded = true
      return
    end
    local t = self.talk
    local playing = t ~= nil and Dialogue.playing(t)
    if playing then d.seen = true end
    local counts = t and t.counts or {}
    d.finished = (counts.finished or 0) - (d.finishedBefore or 0)
    d.startedN = (counts.started or 0) - (d.startedBefore or 0)
    local over
    if d.gift then
      local s = self.seatContext
      local P = s and s.personal
      over = not playing and (P == nil or (P.holds or 0) == 0)
    else
      over = not playing and not (t and t.gather) and (d.finished > 0 or (d.use ~= "started" and d.use ~= "gathering"))
    end
    if over then self:HubTalkFinish(now) end
  end
end

-- Look up a named line set on the authority's NPC (or its EnemyData).
local function findLines(g, npc, name)
  if type(npc) == "table" then
    if type(npc.InteractTextLineSets) == "table" and type(npc.InteractTextLineSets[name]) == "table" then
      return npc.InteractTextLineSets[name]
    end
    if type(npc.RepeatableTextLineSets) == "table" and type(npc.RepeatableTextLineSets[name]) == "table" then
      return npc.RepeatableTextLineSets[name]
    end
  end
  local data = type(g.EnemyData) == "table" and type(npc) == "table" and g.EnemyData[npc.Name] or nil
  if type(data) == "table" and type(data.InteractTextLineSets) == "table" and type(data.InteractTextLineSets[name]) == "table" then
    return data.InteractTextLineSets[name]
  end
end

-- The merge's flush is done (hub_mode mergeTry, kind talk): run the dialogue.
function Game:HubTalkExecute(rec, now)
  local s = self:HubTalkState()
  local d = s.current
  if not d or d.state ~= "flush" then return end
  d.rec = rec
  -- Record pre-completed gather on Dialogue state (B11: eliminates ad-hoc
  -- self.talkGathered bridge; Dialogue.gatherStart consumes it immediately).
  local talkState = type(self.TalkState) == "function" and self:TalkState() or self.talk
  if not talkState then
    talkState = Dialogue.new()
    self.talk = talkState
  end
  Dialogue.gatherComplete(talkState, d.initiator, d.npc and d.npc.ObjectId, d.name, d.lines, now, 0)
  local counts = (talkState and talkState.counts) or {}
  d.finishedBefore, d.startedBefore = counts.finished or 0, counts.started or 0
  local status, why
  if d.gift then
    local lines = type(d.npc.GiftTextLineSets) == "table" and d.npc.GiftTextLineSets[d.gift.lines] or nil
    local r
    r, why = self:TeamGift(d.initiator, d.npc, d.gift.resource, d.gift.amount, lines)
    status = r and r.result == "given" and "given" or nil
    why = why or (r and (r.reason or r.result))
    d.giftResult = r
  else
    local g = rom.game
    local lines = findLines(g, d.npc, d.lines)
    if lines then
      lines.Name = lines.Name or d.lines
      -- Judge eligibility by retail in the initiator's context (D069-2).
      local eligible, reqArgs = true, {}
      if type(g.IsTextLineEligible) == "function" then
        if type(self.InSeatContext) == "function" then
          local ok, res = pcall(self.InSeatContext, self, d.initiator, g.IsTextLineEligible, g.CurrentRun, d.npc, lines, nil, nil, reqArgs)
          if ok and res ~= nil then eligible = res == true end
        else
          eligible = g.IsTextLineEligible(g.CurrentRun, d.npc, lines, nil, nil, reqArgs) == true
        end
      end
      if not eligible then
        local detail = reqArgs.FirstFailedRequirement
          or (reqArgs.FailedRequirementIndex and ("req#" .. tostring(reqArgs.FailedRequirementIndex)) or nil)
        status, why = nil, d.lines .. " not eligible" .. (detail and (": " .. tostring(detail)) or "")
      else
        d.npc.H2TQueued = d.npc.H2TQueued or {}
        d.npc.H2TQueued[d.initiator] = lines
        status, why = self:UseNpc(d.initiator, d.npc)
      end
    else
      status, why = self:UseNpc(d.initiator, d.npc)
    end
  end
  if not status then
    Dialogue.gatherClearPre(talkState)
    d.state, d.why = "failed", tostring(why)
    self:HubTalkFinish(now)
    return
  end
  d.state, d.use = "playing", status
  -- The dialogue may already be playing (retail's thread resumes at once): seen now.
  if self.talk and Dialogue.playing(self.talk) then d.seen = true end
end

-- Every seat gets the world and its own partition; the holds end.
function Game:HubTalkFinish(now)
  local s = self:HubTalkState()
  local d = s.current
  if not d then return end
  local st = self:HubLocalState()
  local _, map = self:HubMode()
  local rec = d.rec
  for _, seat in ipairs(self:OnlineSeats()) do
    local v = self:MirrorCommit(seat, { kind = "reinstall", part = "all", map = map or d.map }, now)
    if v and rec then
      rec.done[seat] = v
      self:SeatSend(seat, Messages.hubMergeDone(rec.id, v))
    end
  end
  if rec then
    rec.state, rec.ms = "done", math.floor(((now or 0) - (rec.started or 0)) * 1000 + 0.5)
    if st.mergesOpen then st.mergesOpen[rec.id] = nil end
  end
  if d.state ~= "failed" then d.state = "done"; s.served = s.served + 1 end
  d.ms = math.floor(((now or 0) - (d.started or 0)) * 1000 + 0.5)
end

-- ---- a world purchase in the local Crossroads (H7; perseat hack/world_purchase.lua) ----
-- perseat's purchase (start, every online seat confirms, each pays its own
-- price, the world effect once) asks here before it runs: in local mode the
-- seats first hold and send their increments (their wallets pay); after it
-- ran (or was refused) every seat gets the world and its own partition and
-- its hold ends. Returns true while the purchase must wait.
function Game:HubBuyBeforeExecute(p, now)
  if self:HubMode() ~= "local" then return false end
  self.hubBuy = self.hubBuy or { done = 0 }
  local b = self.hubBuy
  local _, map = self:HubMode()
  if not b.current or b.current.p ~= p then
    b.current = { p = p, state = "flush", item = p.item, initiator = p.initiator }
    b.current.merge = self:HubMergeStart(map, self:OnlineSeats(), now, "buy")
    return true
  end
  if b.current.state == "flush" then return true end
  if b.current.state == "ready" then b.current.state = "executing"; return false end
  return false
end

function Game:HubBuyReady(rec, now)
  local b = self.hubBuy
  if b and b.current and b.current.state == "flush" then b.current.state, b.current.rec = "ready", rec end
end

-- After perseat ran it: its result, then (for a done purchase) the end of its
-- world effect's task; then the world and each seat's partition to every seat.
function Game:HubBuyStep(now)
  local b = self.hubBuy
  local d = b and b.current
  if not d or d.state ~= "executing" then return end
  local last = self.worldBuyLast
  if self.worldBuy == d.p or not last then return end
  if last.result == "done" and not last.effectDone then return end
  local st = self:HubLocalState()
  local _, map = self:HubMode()
  local rec = d.rec
  for _, seat in ipairs(self:OnlineSeats()) do
    local v = self:MirrorCommit(seat, { kind = "reinstall", part = "all", map = map }, now)
    if v and rec then
      rec.done[seat] = v
      self:SeatSend(seat, Messages.hubMergeDone(rec.id, v))
    end
  end
  if rec then
    rec.state = "done"
    if st.mergesOpen then st.mergesOpen[rec.id] = nil end
  end
  d.state, d.result = "done", last.result
  b.done = b.done + 1
end

function Game:HubTalkLines(lines)
  lines = lines or {}
  local s = self:HubTalkState()
  local d = s.current
  local ok, missing = {}, {}
  local seats = {}
  for seat in pairs(d and d.reasons or {}) do seats[#seats + 1] = seat end
  table.sort(seats)
  for _, seat in ipairs(seats) do
    if d.reasons[seat] == "ok" then ok[#ok + 1] = tostring(seat) else missing[#missing + 1] = seat .. ":" .. d.reasons[seat] end
  end
  lines[#lines + 1] = ("hubTalk served=%d refused=%d id=%s npc=%s lines=%s initiator=%s state=%s ok=%s missing=%s gatherMs=%s merge=%s use=%s talks=%s/%s ms=%s why=%s"):format(
    s.served, s.refused, tostring(d and d.id or "none"), tostring(d and d.name or "none"), tostring(d and d.lines or "none"),
    tostring(d and d.initiator or "none"), tostring(d and d.state or "none"), #ok > 0 and table.concat(ok, ",") or "none",
    #missing > 0 and table.concat(missing, ",") or "none", tostring(d and d.gatherMs or "none"), tostring(d and d.merge or "none"),
    tostring(d and d.use or "none"), tostring(d and d.startedN or "none"), tostring(d and d.finished or "none"),
    tostring(d and d.ms or "none"), tostring(d and d.why or "none"):gsub("%s", "_"))
  local b = self.hubBuy
  local d = b and b.current
  lines[#lines + 1] = ("hubBuy done=%d item=%s initiator=%s state=%s merge=%s result=%s"):format(b and b.done or 0,
    tostring(d and d.item or "none"), tostring(d and d.initiator or "none"), tostring(d and d.state or "none"),
    tostring(d and d.merge or "none"), tostring(d and d.result or "none"))
  return lines
end

return Part
