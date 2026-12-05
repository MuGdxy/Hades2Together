-- The Crossroads local mode on the authority (D068/D069, docs/research/hub-local.md
-- §0, §2). Part of the Game class (hack/game.lua).
--
-- D122 closed-source engine necessity: Hades II loads Hub_Main directly through
-- closed-source map load events (StartDeathLoop / DeathAreaRoomTransition) with
-- no native state-sync hook; wrapping these entry points on the authority is the
-- minimal engine boundary required to snapshot and commit pre-hub state.
--
-- While the authority's loaded room is a hub map and no sync point is running,
-- the room is in local mode: every seat runs its own Crossroads in its own
-- process (client/hub_local.lua), and the authority keeps the world and
-- arbitrates. snap2 marks the room mode = "local" (hack/world_view.lua).
--
-- D074 (§3.2): each connected seat's state is streamed ahead all the time,
-- in versions under a bandwidth budget (authority/hub_stream.lua; units: one
-- per GameState key, "R" for the whole CurrentRun); entering local mode is a
-- sync point that only commits a version (hubCommit), made visible by the
-- guest once all of it arrived and its digest matches.
--
-- What a seat installs (§2.2):
--   entry  the state at the hub's death load, before the retail StartDeathLoop
--          ran (captured by the hook below): the seat's process runs the
--          same retail StartDeathLoop itself (its return presentation and
--          records), so both sides end with the same records;
--   resume the current state with the hub session globals set: the seat's
--          retail hub load takes DeathAreaRoomTransition (a seat that joins
--          or reconnects in the hub, or comes back after a sync point).
-- Each seat installs the world plus its own personal partition (H1; perseat's
-- gameplay/seat_state.lua and hack/seat_personal.lua): world keys by
-- reference (shared tables stay shared in the value graph), the seat's
-- personal keys as its own copies, and a split table (Resources, TextLinesRecord
-- ...) as one plain table of the world entries and the seat's entries. With
-- no personal partition attached (seat context off) the whole state is sent.

local GraphCodec = import("gameplay/value_graph.lua")
local SeatState = import("gameplay/seat_state.lua")
local Personal = import("hack/seat_personal.lua")
local HubRoom = import("hack/hub_room.lua")
local Stream = import("authority/hub_stream.lua")
local HubLocal = import("client/hub_local.lua")
local Session = import("protocol/session.lua")
local Messages = import("protocol/messages.lua")
local TaskAlias = import("hack/task_alias.lua")
local AuthSink = import("hack/auth_sink.lua")

local Part = { methods = {} }
local Game = Part.methods
local commitNow -- below (the stream's commit of one seat)

function Game:HubLocalState()
  self.hubLocal = self.hubLocal or { streams = {}, entries = 0, errors = 0, commits = {} }
  return self.hubLocal
end

-- The hub map of the loaded room, when it is in local mode; else nil.
function Game:HubMode()
  local g = rom.game
  local room = self:ActiveRoom(g)
  if not room or not HubRoom.isMap(g, room.Name) then return nil end
  return "local", room.Name
end

-- Raw iteration of a seat table (it may carry perseat's forwarding metatable).
local function entries(t)
  local mt = getmetatable(t)
  if mt and mt.__pairs then return mt.__pairs(t) end
  return next, t, nil
end

-- The retail-shaped GameState/CurrentRun seat `seat` installs (see the header).
function Game:HubSeatView(seat)
  local g = rom.game
  local s = self.seatContext
  local P = s and s.personal
  if not P or not P.attached or P.gs ~= g.GameState then
    return { GameState = g.GameState, CurrentRun = g.CurrentRun }, "whole"
  end
  local personal = Personal.partition(P, g, seat)
  local view = {}
  for _, root in ipairs({ "GameState", "CurrentRun" }) do
    local src, out = g[root], {}
    for k, v in entries(src) do out[k] = v end
    for key, value in pairs(personal[root] or {}) do
      local _, _, row = SeatState.classify(root .. "." .. key)
      if row and row.split and type(value) == "table" then
        local only = {}
        only[root] = { [key] = src[key] }
        local world = SeatState.worldOf(only.GameState, only.CurrentRun)[root][key]
        local merged = type(world) == "table" and world or {}
        for k, v in pairs(value) do merged[k] = v end
        out[key] = merged
      else
        out[key] = value
      end
    end
    view[root] = out
  end
  return view, "seat"
end

local function sessionNames(g)
  local current, previous = g.CurrentHubRoom, g.PreviousDeathAreaRoom
  return { current = type(current) == "table" and current.Name or nil,
    previous = type(previous) == "table" and previous.Name or nil }
end

-- Stream budgets (config): background network bytes per second per seat,
-- encoded bytes scanned per server step (CPU), scan cycle period, and burst
-- network bytes per second for blocking sync-point commits.
local function budgets()
  local c = type(config) == "table" and config or {}
  local bgRate, burstRate = Stream.resolveRates(c)
  return bgRate, tonumber(c.hubStreamScanBytes) or 16 * 1024,
    tonumber(c.hubStreamPeriod) or 1, burstRate
end
Part.budgets = budgets

-- The unit list and encoder of a seat's view (one view per cycle; world
-- tables by reference, so later units of the cycle see later values).
local RUN_PERSONAL_SET
local function isRunPersonal(k)
  if not RUN_PERSONAL_SET then
    RUN_PERSONAL_SET = {}
    for _, key in ipairs(SeatState.personalKeys("CurrentRun")) do RUN_PERSONAL_SET[key] = true end
  end
  return RUN_PERSONAL_SET[k] == true
end

local function unitsOf(self, seat)
  local view = self:HubSeatView(seat)
  local function names()
    local list = {}
    for key in pairs(view.GameState or {}) do
      if type(key) == "string" then list[#list + 1] = "G." .. key end
    end
    table.sort(list)
    list[#list + 1] = "R"
    list[#list + 1] = "R$"
    list[#list + 1] = "Rp"
    return list
  end
  -- The run in three units: its personal keys ("Rp", small, needed by
  -- personal/all reinstalls), its remaining top-level scalars ("R$", timers
  -- change every frame) and its remaining world tables ("R", RoomHistory /
  -- CurrentRoom / Hero encoded together so shared references survive; only
  -- needed on entry/resume/mirror, never on reinstall).
  local function runPart(kind)
    local out = {}
    for k, v in pairs(view.CurrentRun or {}) do
      if type(v) ~= "function" and type(v) ~= "userdata" then
        local pers = isRunPersonal(k)
        if kind == "personal" then
          if pers then out[k] = v end
        elseif not pers then
          if (type(v) ~= "table") == (kind == "scalars") then out[k] = v end
        end
      end
    end
    return out
  end
  local function encode(name)
    if name == "R" then return GraphCodec.encode({ value = runPart("tables") }) end
    if name == "R$" then return GraphCodec.encode({ value = runPart("scalars") }) end
    if name == "Rp" then return GraphCodec.encode({ value = runPart("personal") }) end
    local key = name:sub(3)
    local value = view.GameState[key]
    if value == nil then return nil end
    return GraphCodec.encode({ value = value })
  end
  return names, encode
end

-- The stream of a seat's connection (a new connection starts from nothing).
function Game:HubStreamOf(seat, conn)
  local st = self:HubLocalState()
  local entry = st.streams[seat]
  if not entry or entry.conn ~= conn then
    entry = { conn = conn, stream = Stream.new() }
    st.streams[seat] = entry
    st.commits[seat] = nil
  end
  return entry.stream
end

-- A commit for a seat now (a consistent full version of this moment).
-- The one commit entry of the mirror (D074; lead: the local mirror is one
-- mechanism, used by the Crossroads and by dialog's local private talk):
-- a consistent full version of this seat's state now, made visible to the
-- guest by a commit marker once its chunks are out. info = { kind, map,
-- current, previous }. Returns the version or nil.
-- kind "mirror" (puppet mode): the guest puts the state in memory without a
-- map load; a consumer (dialog's talkLocal) names the version it needs and
-- the guest waits for it (HubLocal.mirrorReady).
function Game:MirrorCommit(seat, info, now)
  local st = self:HubLocalState()
  local entry = st.streams[seat]
  if not entry then return nil, "seat " .. tostring(seat) .. " has no stream" end
  return commitNow(self, seat, entry.conn, info, now or (self.roomSyncClock and self.roomSyncClock() or os.clock()))
end

function commitNow(self, seat, conn, info, now)
  local g = rom.game
  -- The map load this commit belongs to (a mirror is no hub load's).
  if info.kind ~= "mirror" and info.load == nil then info.load = g.SessionState and g.SessionState.MapLoads end
  local stream = self:HubStreamOf(seat, conn)
  local names, encode = unitsOf(self, seat)
  local list, partial = names(), nil
  if info.kind == "reinstall" then
    -- HubLocal.reinstall only installs GameState ("G.*") and (when part ~=
    -- "world") SeatState.personalKeys("CurrentRun") ("Rp"). Skipping the
    -- multi-MB world CurrentRun unit ("R" / "R$") avoids stalling hub talk /
    -- purchase / sync-repair reinstalls for 40+ s at the 64 KB/s stream budget.
    local only = {}
    for _, name in ipairs(list) do
      if name:sub(1, 2) == "G." or (info.part ~= "world" and name == "Rp") then
        only[#only + 1] = name
      end
    end
    list, partial = only, true
  end
  local ok, err = pcall(Stream.commitNow, stream, list, encode, info, now, partial)
  local st = self:HubLocalState()
  if not ok then st.errors, st.lastError = st.errors + 1, "commit " .. seat .. ": " .. tostring(err); return end
  -- A mirror commit is not a local-mode install of this load.
  if info.kind ~= "mirror" then
    st.commits[seat] = { load = g.SessionState and g.SessionState.MapLoads, conn = conn, kind = info.kind }
  end
  st.mirrors = (st.mirrors or 0) + (info.kind == "mirror" and 1 or 0)
  return stream.v
end

-- World values a hub load chooses at random. Every process that loads the
-- hub runs the same retail line, so without a decision each guest (and the
-- authority) rolls its own value of an exclusive world key (live H2.5 run 9:
-- W.NextBiomeStateName repaired twice per seat). The authority runs the
-- retail line before it commits the entry (D069-2: a world write is decided
-- once, by the authority); the line keeps a value already set, so the
-- guests' loads and the authority's own load keep the decided one.
local ENTRY_DECISIONS = {
  -- BiomeStateLogic.lua:2 PreGenerateNextBiomeState, run by the hub's
  -- StartUnthreadedEvents in DeathAreaRoomTransition (DeathLoopData.lua:2070
  -- Hub_Main, :5877 Hub_PreRun), after StartDeathLoop.
  { key = "NextBiomeStateName", decide = function(g)
    if type(g.GetNextBiomeStateName) ~= "function" then return false end
    g.GameState.NextBiomeStateName = g.GameState.NextBiomeStateName or g.GetNextBiomeStateName()
    return true
  end },
}
Game.HUB_ENTRY_DECISIONS = ENTRY_DECISIONS

-- While the room is in local mode the authority only stores and arbitrates
-- (D068 rule 6): its own process holds no seat, so its own stock hub writes
-- (voice lines, start points) go into no seat's partition (perseat
-- Personal.park; live run 12: they went into the rest seat 1's partition).
-- Leaving local mode, the rest seat holds the live tables again.
function Game:HubParkStep(localMode)
  local s = self.seatContext
  local P = s and s.personal
  if not P or not P.attached then return end
  local st = self:HubLocalState()
  -- Tasks of an earlier map load are gone with the map (e.g. ConcludeFlashback
  -- loading Hub_Main from inside a seat-context task): release their holds.
  local load = rom.game.SessionState and rom.game.SessionState.MapLoads
  if (P.holds or 0) > 0 and P.holdLoad ~= nil and load ~= nil and P.holdLoad ~= load then
    P.holds, P.parkSuspended, P.pin, P.pins, P.holdLoad = 0, nil, nil, nil, nil
  end
  -- A seat-context task holds park lifted (Personal.hold) until it ends.
  if (P.holds or 0) > 0 then return end
  if localMode and not P.parked then
    if Personal.park(P, rom.game) then st.parks = (st.parks or 0) + 1 end
  elseif not localMode and P.parked then
    if Personal.unpark(P, rom.game, s.stockSeat) then st.unparks = (st.unparks or 0) + 1 end
  end
end

-- Registry hooks (owner "hubLocal"): the first retail step of a hub map load
-- from outside the Crossroads (no hub room yet: a night's StartOver cleared
-- it, DeathLoopLogic.lua:570). Retail's map load runs the hub's OnLoadEvents
-- when it has them (Hub_Main: StartDeathLoop, DeathLoopLogic.lua:268) and
-- DeathAreaRoomTransition otherwise (RoomLogic.lua:248-254: Flashback_Hub_Main,
-- the first-death Crossroads; scale report: no entry was committed there);
-- StartDeathLoop calls DeathAreaRoomTransition too. The state before that first
-- step is the hub's entry state: committed now for every streaming seat (the
-- guests run the same steps themselves), after the authority decided the hub
-- load's random world values. Once per map load.
function Game:ObserveHubEntry(nextFn, source, args, ...)
  local g = rom.game
  local st = self:HubLocalState()
  local load = g.SessionState and g.SessionState.MapLoads
  if g.CurrentHubRoom ~= nil or (load ~= nil and st.entryLoad == load) then return nextFn(source, args, ...) end
  st.entryLoad = load
  local session = sessionNames(g)
  local now = self.roomSyncClock and self.roomSyncClock() or os.clock()
  st.entries = st.entries + 1
  st.entryMap = type(source) == "table" and source.Name or nil
  -- The hub is entered: from here the authority's process is nobody's.
  pcall(self.HubParkStep, self, true)
  if type(g.GameState) == "table" then
    for _, d in ipairs(ENTRY_DECISIONS) do
      local ok, done = pcall(d.decide, g)
      if not ok then st.errors, st.lastError = st.errors + 1, "decide " .. d.key .. ": " .. tostring(done)
      elseif done then st.decided = (st.decided or 0) + 1; st.lastDecided = d.key .. "=" .. tostring(g.GameState[d.key]) end
    end
  end
  for seat, entry in pairs(st.streams) do
    if self.session and Session.online(self.session, seat) then
      commitNow(self, seat, entry.conn, { kind = "entry", map = type(source) == "table" and source.Name or nil,
        current = session.current, previous = session.previous }, now)
    end
  end
  return nextFn(source, args, ...)
end

-- B10 / D089 / D078: run retail ConcludeFlashback (FlashbackPresentation.lua:788-828)
-- directly inside AuthSink.runHeadless so SessionState.InFlashback, HeroData
-- restoration, CurrentHubRoom = nil, and LoadMap("Hub_Main") come from retail
-- while audio, radial blur, fade waits, RequestSave, and voice lines are sunk.
function Part.concludeFlashbackData(g, stockHero, retailFn, hooks)
  local fn = retailFn or g.ConcludeFlashback
  assert(type(fn) == "function", "retail ConcludeFlashback unavailable")
  local out = table.pack(AuthSink.runHeadless(g, {
    hooks = hooks,
    skipWaits = true,
    extraSinks = {
      AddInputBlock = true,
      RemoveInputBlock = true,
      FullScreenFadeOutAnimation = true,
      RequestSave = true,
      CreateDevSaveName = true,
      UnloadPackages = true,
      ResumeMusic = true,
      thread = true,
    },
  }, fn))
  -- Multi-seat rule: retail restores CurrentRun.Hero; mirror the restored
  -- fields onto stockHero if the initiator was another seat.
  if type(stockHero) == "table" and type(g.CurrentRun) == "table" and type(g.CurrentRun.Hero) == "table"
    and stockHero ~= g.CurrentRun.Hero then
    local h = g.CurrentRun.Hero
    stockHero.SubtitleColor = h.SubtitleColor
    stockHero.LineHistoryName = h.LineHistoryName
    stockHero.AttachedAnimationName = h.AttachedAnimationName
    stockHero.Portrait = h.Portrait
  end
  return table.unpack(out, 1, out.n)
end

-- Hook of retail ConcludeFlashback on the authority (D089): runs once per map
-- load in the initiator's context; headless unless authorityPresentation is on.
function Game:HubConcludeFlashback(nextFn, ...)
  if not (self.session and Session.isAuthority(self.session)) then return nextFn(...) end
  local g = rom.game
  local st = self:HubLocalState()
  local load = g.SessionState and g.SessionState.MapLoads
  if load ~= nil and st.concludedLoad == load then return end
  st.concludedLoad = load
  st.concludes = (st.concludes or 0) + 1
  if type(self.TalkPresent) == "function" and self:TalkPresent() then return nextFn(...) end
  local stockHero = type(self.StockHero) == "function" and self:StockHero() or nil
  local hooks = type(self.Hooks) == "function" and self:Hooks() or nil
  return Part.concludeFlashbackData(g, stockHero, nextFn, hooks)
end

function Game:HubLocalHooks()
  return {
    { "StartDeathLoop", function(nextFn, ...) return self:ObserveHubEntry(nextFn, ...) end },
    { "DeathAreaRoomTransition", function(nextFn, ...) return self:ObserveHubEntry(nextFn, ...) end },
    { "DeathAreaSwitchRoom", function(nextFn, source, args, ...)
      if self.session and Session.isAuthority(self.session) then
        local mode = self:HubMode()
        local st = self:HubLocalState()
        local departing = st.depart and st.depart.state == "executing"
        if mode == "local" and not departing and type(source) == "table" and source.AutoActivate == true then
          return
        end
      end
      return nextFn(source, args, ...)
    end },
    { "ConcludeFlashback", function(nextFn, ...) return self:HubConcludeFlashback(nextFn, ...) end },
  }
end

-- Once per server step and seated view connection: the next scan step, a
-- resume commit when the room is local and this seat has none for this load
-- (it joined or reconnected in the hub, or a sync point ended), and the
-- messages this step's budget allows.
function Game:HubStreamStep(seat, conn, now, dt)
  if type(config) == "table" and config.hubStream == false then return {} end
  local g = rom.game
  if type(g.GameState) ~= "table" or type(g.CurrentRun) ~= "table" then return {} end
  local st = self:HubLocalState()
  local stream = self:HubStreamOf(seat, conn)
  local rate, cpu, period, commitRate = budgets()
  local mode, map = self:HubMode()
  local departing = st.depart and st.depart.state == "executing"
  self:HubParkStep(mode == "local" and not departing)
  if st.mergesOpen and next(st.mergesOpen) then self:HubMergeStep(now) end
  if st.depart and st.depart.state == "gathering" then self:HubDepartStep(now) end
  if departing then self:HubDepartStepExecute(now) end
  if self.hubClaims and (self.hubClaims.queue[1] or self.hubClaims.shrine) then self:HubClaimStep(now) end
  if self.hubTalk and self.hubTalk.current then self:HubTalkStep(now) end
  if self.hubBuy and self.hubBuy.current then self:HubBuyStep(now) end
  local load = g.SessionState and g.SessionState.MapLoads
  local commit = st.commits[seat]
  -- (Not while the departure runs: the authority's own way to the door is not the guests' map.)
  if mode == "local" and not departing and (not commit or commit.load ~= load or commit.conn ~= conn) then
    local session = sessionNames(g)
    commitNow(self, seat, conn, { kind = "resume", map = map, current = session.current or map, previous = session.previous }, now)
  elseif not stream.commit then
    -- The seat's view is built once per cycle (when the cycle begins).
    -- In local mode the seat only receives reinstalls ("G.*" + "Rp"); scanning
    -- the multi-MB world CurrentRun ("R") when a hub NPC use updates
    -- CurrentRun.UseRecord would clog the 64 KB/s queue behind 40+ s of night
    -- history and delay every hubTalk / hubBuy reinstall behind it.
    local scanPartial = mode == "local"
    local function names()
      local list, encode = unitsOf(self, seat)
      stream.encodeUnit = encode
      if scanPartial then
        local only = {}
        for _, name in ipairs(list()) do
          if name:sub(1, 2) == "G." or name == "Rp" then only[#only + 1] = name end
        end
        return only
      end
      return list()
    end
    local function encode(name) return stream.encodeUnit(name) end
    local ok, err = pcall(Stream.scan, stream, names, encode, cpu, now, period, scanPartial)
    if not ok then st.errors, st.lastError = st.errors + 1, "scan " .. seat .. ": " .. tostring(err) end
  end
  return Stream.take(stream, rate, now, dt, commitRate)
end

-- The digests of a seat's partitions on the authority (D069-3): personal =
-- the seat's personal partition (perseat), world = the world partition of
-- GameState (the night's CurrentRun is not compared: the seat's local hero
-- table legitimately differs).
function Game:HubDigests(seat)
  local g = rom.game
  local s = self.seatContext
  local P = s and s.personal
  local personalPart
  if P and P.attached and P.gs == g.GameState then personalPart = Personal.partition(P, g, seat)
  else personalPart = SeatState.extract(g.GameState, g.CurrentRun) end
  local worldPart = HubLocal.checkedWorld(g.GameState)
  return SeatState.digest(personalPart), SeatState.digest(worldPart), personalPart, worldPart
end

-- A guest's fixed-frame sync check (D069-3). A partition that differs is
-- reinstalled: a commit of the current state, kind reinstall (the guest
-- replaces the partition in memory). Returns ok, part.
function Game:HubCheck(seat, conn, msg, now)
  local st = self:HubLocalState()
  st.checks = st.checks or {}
  local c = st.checks[seat] or { checks = 0, mismatches = 0, personal = 0, world = 0 }
  st.checks[seat] = c
  c.checks = c.checks + 1
  -- A commit already on its way to the guest (or not yet acknowledged): the
  -- check compares a state that is about to be replaced.
  local stream = self:HubStreamOf(seat, conn)
  if stream.commit or stream.pendingAck then
    c.pending = (c.pending or 0) + 1
    c.last = { tick = msg.tick, v = msg.v, part = "pending" }
    return true, "pending"
  end
  local personal, world, personalPart, worldPart = self:HubDigests(seat)
  -- The two parts are judged independently (live run 7: a personal mismatch,
  -- normal before H4, hid a world mismatch that needed its repair).
  local personalBad, worldBad = personal ~= msg.personal, world ~= msg.world
  local part = (personalBad and worldBad) and "both" or (personalBad and "personal") or (worldBad and "world") or nil
  c.last = { tick = msg.tick, v = msg.v, part = part or "ok" }
  -- The keys that differ (the guest sent its per-key digests).
  if part and type(msg.keys) == "table" then
    local mine, diff = HubLocal.keyDigests(personalPart, worldPart), {}
    for k, d in pairs(mine) do if msg.keys[k] ~= d then diff[#diff + 1] = k end end
    for k in pairs(msg.keys) do if mine[k] == nil then diff[#diff + 1] = k end end
    table.sort(diff)
    c.diff = diff
    c.diffSeen = c.diffSeen or {}
    for _, k in ipairs(diff) do c.diffSeen[k] = (c.diffSeen[k] or 0) + 1 end
  end
  -- The seat's personal changes go up before its check (H4, the seat uplink),
  -- so a personal mismatch is a real divergence: repaired from the authority's
  -- copy like the world part (config.hubCheckPersonal = "report" only reports).
  local repairPersonal = personalBad and not (type(config) == "table" and config.hubCheckPersonal == "report")
  if part then
    c.mismatches = c.mismatches + 1
    if personalBad then c.personal = c.personal + 1 end
    if worldBad then c.world = c.world + 1 end
    local mode, map = self:HubMode()
    -- Which part the guest replaces in memory: only what is repaired.
    local repair = (worldBad and repairPersonal) and "all" or (worldBad and "world") or (repairPersonal and "personal") or nil
    if mode == "local" and repair then
      local session = sessionNames(rom.game)
      commitNow(self, seat, conn, { kind = "reinstall", part = repair, map = map, current = session.current or map,
        previous = session.previous }, now)
    end
  end
  return part == nil, part
end

-- A guest's receipt (hubAck: the version is visible; hubNack: its digest failed).
function Game:HubStreamReceipt(seat, conn, kind, v, now)
  local stream = self:HubStreamOf(seat, conn)
  if kind == "hubAck" then Stream.ack(stream, v, now)
  else
    Stream.nack(stream)
    self:HubLocalState().commits[seat] = nil -- committed again on the next step if still local
  end
end

-- The presence relay (H3, D073 display data): a seat's newest local position.
function Game:HubPosition(seat, msg, now)
  local st = self:HubLocalState()
  st.positions = st.positions or {}
  local before = st.positions[seat] and st.positions[seat].map
  st.positions[seat] = { map = msg.map, x = msg.x, y = msg.y, a = msg.a, busy = msg.busy, tp = msg.tp, wpn = msg.wpn, act = msg.act, aseq = msg.aseq, at = now }
  st.posSerial = (st.posSerial or 0) + 1
  -- A seat entered a map another seat is on: the merge sync point (D072).
  if before ~= nil and before ~= msg.map and self:HubMode() == "local" then
    local seats = { seat }
    for other, pos in pairs(st.positions) do
      if other ~= seat and pos.map == msg.map and self.session and Session.online(self.session, other) then seats[#seats + 1] = other end
    end
    if #seats > 1 then self:HubMergeStart(msg.map, seats, now) end
  end
end

-- ---- the merge sync point (D072; docs/research/hub-local.md §4.1, H3.5) ---------------
-- Every participant sends its increments up (personal deltas and the merge
-- ops of commutative world keys, the seat uplink) and holds its input; when
-- all online participants answer ready, the authority commits the reduced
-- world to each (a reinstall of the world part) and sends hubMergeDone with
-- that version; the guest releases its input once it holds it. A seat that
-- goes offline (presence, D080) leaves the merge; nothing waits on a time
-- (D079).
function Game:HubMergeStart(map, seats, now, kind)
  local st = self:HubLocalState()
  st.mergeSerial = (st.mergeSerial or 0) + 1
  table.sort(seats)
  local rec = { id = st.mergeSerial, map = map, seats = seats, ready = {}, done = {}, dropped = {}, state = "open", started = now,
    kind = kind or "merge" }
  st.mergesOpen = st.mergesOpen or {}
  st.mergesOpen[rec.id] = rec
  st.mergeLog = st.mergeLog or {}
  st.mergeLog[#st.mergeLog + 1] = rec
  while #st.mergeLog > 4 do table.remove(st.mergeLog, 1) end
  for _, s in ipairs(seats) do self:SeatSend(s, Messages.hubMergeReq(rec.id, map)) end
  return rec.id
end

local function mergeTry(self, rec, now)
  local st = self:HubLocalState()
  local live = {}
  for _, s in ipairs(rec.seats) do
    if self.session and Session.online(self.session, s) then
      if rec.ready[s] == nil then return false end
      live[#live + 1] = s
    else
      rec.dropped[s] = true
    end
  end
  if rec.kind == "buy" then
    -- Every seat holds and its increments are up: the purchase runs on perseat's next step.
    if rec.state ~= "running" then
      rec.state = "running"
      self:HubBuyReady(rec, now)
    end
    return true
  end
  if rec.kind == "talk" then
    -- Every seat holds and its increments are up: the dialogue runs; the
    -- holds end when it is over (hack/hub_talk.lua HubTalkFinish).
    if rec.state ~= "running" then
      rec.state = "running"
      self:HubTalkExecute(rec, now)
    end
    return true
  end
  if rec.kind == "depart" then
    -- Every seat's increments are on the authority: the departure runs; the
    -- guests keep holding their input until the new night's room ends local mode.
    rec.state, rec.ms = "done", math.floor(((now or 0) - (rec.started or 0)) * 1000 + 0.5)
    st.mergesOpen[rec.id] = nil
    st.mergesDone = (st.mergesDone or 0) + 1
    self:HubDepartExecute(now)
    return true
  end
  local g = rom.game
  local session = sessionNames(g)
  local _, map = self:HubMode()
  for _, s in ipairs(live) do
    local entry = st.streams[s]
    local v = entry and commitNow(self, s, entry.conn, { kind = "reinstall", part = "world", map = map or rec.map,
      current = session.current or map, previous = session.previous }, now)
    if v then
      rec.done[s] = v
      self:SeatSend(s, Messages.hubMergeDone(rec.id, v))
    end
  end
  rec.state, rec.ms = "done", math.floor(((now or 0) - (rec.started or 0)) * 1000 + 0.5)
  st.mergesOpen[rec.id] = nil
  st.mergesDone = (st.mergesDone or 0) + 1
  return true
end

-- hubMergeReady from `seat`: its uplink is at version msg.v.
function Game:HubMergeReady(seat, msg, now)
  local st = self:HubLocalState()
  local rec = st.mergesOpen and st.mergesOpen[msg.id]
  if not rec then return nil, "no open merge " .. tostring(msg.id) end
  rec.ready[seat] = msg.v
  rec.uplinkBehind = rec.uplinkBehind or {}
  if self:SeatUplink(seat).v < msg.v then rec.uplinkBehind[seat] = true end
  return mergeTry(self, rec, now) and "done" or "waiting"
end

-- ---- the departure sync point (D068; docs/research/hub-local.md §4, H6) ---------------
-- A seat's local departure door use (hubDepart) opens the departure: every
-- online seat must gather at that door (on its map, within its reach, not in
-- a dialogue; positions from the presence relay, D073). The readback names
-- what each seat still lacks (map | far | busy | unknown). An offline seat is
-- not waited for (D080); the initiator going offline cancels it.
function Game:HubDepart(seat, msg, now)
  local st = self:HubLocalState()
  if self:HubMode() ~= "local" then return nil, "not in local mode" end
  local d = st.depart
  if d and d.state ~= "cancelled" and d.state ~= "done" then
    d.repeats = (d.repeats or 0) + 1
    return "open"
  end
  st.departSerial = (st.departSerial or 0) + 1
  st.depart = { id = st.departSerial, kind = msg.kind, door = msg.door, map = msg.map, x = msg.x, y = msg.y, reach = msg.reach,
    load = rom.game.SessionState and rom.game.SessionState.MapLoads,
    initiator = seat, state = "gathering", started = now, reasons = {} }
  self:HubDepartStep(now)
  return "opened"
end

-- Why `seat` is not at the departure door yet, or "ok".
local function departReason(self, d, seat)
  local st = self:HubLocalState()
  local pos = st.positions and st.positions[seat]
  if not pos then return "unknown" end
  if pos.map ~= d.map then return "map" end
  if pos.busy then return "busy" end
  local dist = math.sqrt((pos.x - d.x) ^ 2 + (pos.y - d.y) ^ 2)
  if dist > d.reach then return "far" end
  return "ok"
end

function Game:HubDepartStep(now)
  local st = self:HubLocalState()
  local d = st.depart
  if not d or d.state ~= "gathering" then return end
  if not (self.session and Session.online(self.session, d.initiator)) then d.state = "cancelled"; d.why = "initiator offline"; return end
  -- A gathering belongs to the map load it was opened in.
  local loads = rom.game.SessionState and rom.game.SessionState.MapLoads
  if d.load ~= nil and loads ~= d.load then d.state = "cancelled"; d.why = "map reloaded"; return end
  local all = true
  d.reasons = {}
  for _, seat in ipairs(self:OnlineSeats()) do
    local why = departReason(self, d, seat)
    d.reasons[seat] = why
    if why ~= "ok" then all = false end
  end
  if all then
    d.state, d.gatheredAt = "gathered", now
    d.gatherMs = math.floor(((now or 0) - (d.started or 0)) * 1000 + 0.5)
    -- Every seat's increments go up first (the merge flush, input held), then it runs.
    if not (type(config) == "table" and config.hubDepartRun == false) then
      d.state = "flush"
      d.merge = self:HubMergeStart(d.map, self:OnlineSeats(), now, "depart")
    end
  end
end

-- snap2 room.gat while a local-mode departure door is gathering online seats:
-- reuses the DialogueView gather prompt so the initiator and teammates see why
-- departure is waiting instead of silent stasis.
function Game:HubDepartGatherView(maxPlayers)
  local st = self.hubLocal
  local d = st and st.depart
  if not d or d.state ~= "gathering" then return nil end
  local cap = maxPlayers or Session.capacity(self.session)
  local on = {}
  for _, seat in ipairs(self:OnlineSeats()) do on[seat] = true end
  local wait = {}
  for s = 1, cap do
    if not on[s] then wait[s] = "offline"
    elseif d.reasons and d.reasons[s] == "ok" then wait[s] = "ok"
    elseif d.reasons and d.reasons[s] == "busy" then wait[s] = "talking"
    else wait[s] = "far" end
  end
  local npcKey = d.kind == "dream" and "UseDreamRunDoor" or "UseEscapeDoor"
  return { id = d.id, by = d.initiator, npc = npcKey, name = d.map, wait = wait }
end

-- The departure on the authority (D078: data and the stock functions only):
-- the rest seat holds the live tables again (unpark: the stock departure in
-- the same context as outside the Crossroads), the authority goes to the
-- door's map through the stock hub door if it is not there, and uses the door
-- (stock UseEscapeDoor / UseDreamRunDoor -> StartOver -> the new night). The
-- new night's first room is not a hub map: local mode ends there and the
-- guests follow it (puppet mode).
local function findObstacle(g, test)
  for id, obj in pairs(g.MapState and g.MapState.ActiveObstacles or {}) do
    if test(id, obj) then return id, obj end
  end
end

function Game:HubDepartExecute(now)
  local st = self:HubLocalState()
  local d = st.depart
  if not d then return end
  local g = rom.game
  d.state = "executing"
  local s = self.seatContext
  if s and s.personal and s.personal.parked then
    if Personal.unpark(s.personal, g, s.stockSeat) then st.unparks = (st.unparks or 0) + 1 end
  end
  self:HubDepartStepExecute(now)
end

function Game:HubDepartStepExecute(now)
  local st = self:HubLocalState()
  local d = st.depart
  if not d or d.state ~= "executing" then return end
  local g = rom.game
  local room = self:ActiveRoom(g)
  -- Between two maps there is no room yet (live run 16: done was read there, room=none).
  if not room then return end
  if not HubRoom.isMap(g, room.Name) then
    d.state, d.doneAt = "done", now
    d.ms = math.floor(((now or 0) - (d.started or 0)) * 1000 + 0.5)
    d.room = room and room.Name
    return
  end
  if d.used then return end
  if room.Name ~= d.map then
    if d.switching == room.Name then return end
    local _, door = findObstacle(g, function(_, obj)
      local args = obj.OnUsedFunctionArgs
      return obj.OnUsedFunctionName == "DeathAreaSwitchRoom" and type(args) == "table" and args.Name == d.map
    end)
    if not door then d.state, d.why = "failed", "no hub door from " .. room.Name .. " to " .. d.map; return end
    d.switching = room.Name
    -- Spawn at HeroEndPoint (clear of Hub_PreRun's AutoActivate return door 421119)
    -- so D099's near-hero guest spawn cannot auto-bounce back to Hub_Main.
    local swArgs = {}
    for k, v in pairs(door.OnUsedFunctionArgs or {}) do swArgs[k] = v end
    if swArgs.HeroEndPoint then swArgs.HeroStartPoint = swArgs.HeroEndPoint end
    g.thread(g.DeathAreaSwitchRoom, door, swArgs)
    return
  end
  -- Disable AutoActivate hub return doors on the departure map while executing departure.
  if type(g.UseableOff) == "function" then
    for oid, o in pairs(g.MapState and g.MapState.ActiveObstacles or {}) do
      if type(o) == "table" and o.AutoActivate == true and o.OnUsedFunctionName == "DeathAreaSwitchRoom" then
        pcall(g.UseableOff, { Id = oid })
      end
    end
  end
  local obj = g.MapState and g.MapState.ActiveObstacles and g.MapState.ActiveObstacles[d.door]
  if not obj then return end -- the map's objects are still being set up
  local fn = d.kind == "dream" and g.UseDreamRunDoor or g.UseEscapeDoor
  if type(fn) ~= "function" then d.state, d.why = "failed", "no stock " .. d.kind .. " door function"; return end
  d.used = true
  -- In the initiator's context (§4: the authority executes in the initiator's
  -- context). Live run 18: run at rest, retail's StartOver input block was
  -- left on the stock seat (seatInputBlock 1:stock:StartOver) and seat 2's
  -- unit did not appear in the new night's room.
  local args = obj.OnUsedFunctionArgs or {}
  -- The night's Chaos trial is world-derived (§1.3, lead's coupling 1): the
  -- seats' local recomputations are their own display; here retail's own
  -- recomputation (ShrinePresentation.lua:641 UpdateShrineRunDoorArrow) runs
  -- once, on the world's vows and the initiator's weapon, before the door.
  local depart = TaskAlias.wrap(function(o, a)
    if type(g.UpdateShrineRunDoorArrow) == "function" then
      local ok, err = pcall(g.UpdateShrineRunDoorArrow, nil, { SkipPresentation = true })
      d.bounty = ok and tostring(g.GameState.ActiveShrineBounty or "none") or ("error:" .. tostring(err))
    end
    return fn(o, a)
  end, fn)
  if type(self.ThreadInSeatContext) ~= "function" or not self:ThreadInSeatContext(d.initiator, depart, obj, args) then
    g.thread(depart, obj, args)
  end
end

-- Each step: an open merge whose waiting seat went offline completes without it.
function Game:HubMergeStep(now)
  local st = self:HubLocalState()
  for _, rec in pairs(st.mergesOpen or {}) do mergeTry(self, rec, now) end
end

-- The hubPeers message for `seat` (every other online seat with a position),
-- or nil when nothing changed since the last one sent to it.
function Game:HubPeersFor(seat)
  local st = self:HubLocalState()
  if not st.positions or self:HubMode() ~= "local" then return nil end
  st.peersSent = st.peersSent or {}
  -- What the list is made of: the positions and who is online (live run 23: a
  -- seat that left kept being drawn, nothing had moved).
  local online = self.session and Session.onlineSeats(self.session) or {}
  table.sort(online)
  local key = tostring(st.posSerial) .. "|" .. table.concat(online, ",")
  if st.peersSent[seat] == key then return nil end
  st.peersSent[seat] = key
  local peers = {}
  for other, pos in pairs(st.positions) do
    local slot = self.session and self.session.slots[other]
    if other ~= seat and Session.slotOnline(slot) then
      peers[#peers + 1] = { s = other, map = pos.map, x = pos.x, y = pos.y, a = pos.a, busy = pos.busy, name = slot.name, tp = pos.tp, wpn = pos.wpn, act = pos.act, aseq = pos.aseq }
    end
  end
  table.sort(peers, function(a, b) return a.s < b.s end)
  return { t = "hubPeers", peers = peers }
end

function Game:HubLocalLines()
  local st = self:HubLocalState()
  local mode, map = self:HubMode()
  local rate = budgets()
  local P = self.seatContext and self.seatContext.personal
  local g = rom.game
  local lines = { ("hubLocal mode=%s map=%s entries=%d entryMap=%s errors=%d error=%s decided=%d lastDecided=%s parked=%s parks=%d unparks=%d flashback=%s concludes=%d"):format(tostring(mode or "view"),
    tostring(map or "none"), st.entries, tostring(st.entryMap or "none"), st.errors, st.lastError and tostring(st.lastError):gsub("%s", "_"):sub(1, 120) or "none",
    st.decided or 0, st.lastDecided and tostring(st.lastDecided):gsub("%s", "_"):sub(1, 80) or "none",
    tostring(P ~= nil and P.parked == true), st.parks or 0, st.unparks or 0,
    tostring(type(g.SessionState) == "table" and g.SessionState.InFlashback == true), st.concludes or 0) }
  local seats = {}
  for seat in pairs(st.streams) do seats[#seats + 1] = seat end
  table.sort(seats)
  for _, seat in ipairs(seats) do lines[#lines + 1] = Stream.line(st.streams[seat].stream, seat, rate) end
  local positions = {}
  for seat, pos in pairs(st.positions or {}) do
    positions[#positions + 1] = ("%d:%s:%d,%d"):format(seat, pos.map, math.floor(pos.x), math.floor(pos.y))
  end
  table.sort(positions)
  lines[#lines + 1] = "hubPositions " .. (#positions > 0 and table.concat(positions, " ") or "none")
  local checked = {}
  for seat in pairs(st.checks or {}) do checked[#checked + 1] = seat end
  table.sort(checked)
  for _, seat in ipairs(checked) do
    local c = st.checks[seat]
    local seen = {}
    for k, n in pairs(c.diffSeen or {}) do seen[#seen + 1] = k .. ":" .. n end
    table.sort(seen)
    lines[#lines + 1] = ("hubCheck seat=%d checks=%d mismatches=%d personal=%d world=%d pending=%d last=%s diff=%s diffSeen=%s"):format(seat, c.checks,
      c.mismatches, c.personal, c.world, c.pending or 0, c.last and (c.last.tick .. ":" .. c.last.v .. ":" .. c.last.part) or "none",
      c.diff and #c.diff > 0 and table.concat(c.diff, ",", 1, math.min(#c.diff, 12)) or "none",
      #seen > 0 and table.concat(seen, ",", 1, math.min(#seen, 24)) or "none")
  end
  for _, rec in ipairs(st.mergeLog or {}) do
    local ready, done, dropped = {}, {}, {}
    for _, seat in ipairs(rec.seats) do
      if rec.ready[seat] ~= nil then ready[#ready + 1] = seat .. "@" .. rec.ready[seat] end
      if rec.done[seat] then done[#done + 1] = seat .. "@" .. rec.done[seat] end
      if rec.dropped[seat] then dropped[#dropped + 1] = tostring(seat) end
    end
    lines[#lines + 1] = ("hubMerge id=%d map=%s seats=%s ready=%s done=%s dropped=%s state=%s ms=%s"):format(rec.id, rec.map,
      table.concat(rec.seats, ","), #ready > 0 and table.concat(ready, ",") or "none", #done > 0 and table.concat(done, ",") or "none",
      #dropped > 0 and table.concat(dropped, ",") or "none", rec.state, tostring(rec.ms or "none"))
  end
  local d = st.depart
  if d then
    local ok, missing = {}, {}
    local seats = {}
    for seat in pairs(d.reasons or {}) do seats[#seats + 1] = seat end
    table.sort(seats)
    for _, seat in ipairs(seats) do
      if d.reasons[seat] == "ok" then ok[#ok + 1] = tostring(seat) else missing[#missing + 1] = seat .. ":" .. d.reasons[seat] end
    end
    lines[#lines + 1] = ("hubDepart id=%d kind=%s door=%d map=%s initiator=%d state=%s ok=%s missing=%s gatherMs=%s merge=%s used=%s bounty=%s room=%s ms=%s why=%s"):format(d.id, d.kind,
      d.door, d.map, d.initiator, d.state, #ok > 0 and table.concat(ok, ",") or "none", #missing > 0 and table.concat(missing, ",") or "none",
      tostring(d.gatherMs or "none"), tostring(d.merge or "none"), tostring(d.used == true), tostring(d.bounty or "none"):gsub("%s", "_"), tostring(d.room or "none"), tostring(d.ms or "none"),
      tostring(d.why or "none"):gsub("%s", "_"))
  end
  return lines
end

return Part
