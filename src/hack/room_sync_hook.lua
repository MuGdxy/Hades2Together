-- Room-entry barrier (D036) wiring: the barrier state and the hold inside
-- the stock StartRoom. Part of the Game class (hack/game.lua).

local okCfg, Config = pcall(import, "config.lua")
Config = (okCfg and type(Config) == "table") and Config or nil
local Session = import("protocol/session.lua")
local RoomSync = import("multiplayer/room_sync.lua")
local MpApi = import("multiplayer/mp_api.lua")
local Fallback = MpApi.Fallback

local Part = { methods = {} }
local Game = Part.methods

local ROOM_SYNC_EVENT = "H2TRoomSync"

local function notifyRoomSync()
  local g = rom and rom.game
  if type(g) == "table" and type(g.notifyExistingWaiters) == "function" then
    g.notifyExistingWaiters(ROOM_SYNC_EVENT)
  end
end

-- Room-entry barrier (D036, multiplayer/room_sync.lua). State lives on this
-- persistent instance and survives a Lua reload.
function Game:RoomSync()
  self.roomSync = self.roomSync or RoomSync.new()
  return self.roomSync
end

-- The player server, once per step: required = seats that must report
-- roomReady, roomId = the room instance it read this step (or nil).
function Game:UpdateRoomSync(required, now, tick, roomId, present)
  local sync = self:RoomSync()
  local active = sync.phase == "waiting" and sync.room and self:ActiveRoom(rom.game)
  -- The held room was left (its coroutine killed by another load): stop reporting it.
  if active and active ~= sync.room then
    RoomSync.abandon(sync, now, tick)
    notifyRoomSync()
    return
  end
  RoomSync.update(sync, active and roomId or nil, required, now, tick, present)
  if not RoomSync.holding(sync, now) then notifyRoomSync() end
end

-- Status line (h2t.ps1 status, dual status, control page).
function Game:RoomSyncLine()
  local sync = self.roomSync
  local line = RoomSync.line(sync)
  local counts = {}
  for key, value in pairs(sync and sync.readyMessages or {}) do counts[#counts + 1] = key:gsub("%s", "_") .. ":" .. value end
  table.sort(counts)
  local enemies = 0
  for _ in pairs(type(rom.game.ActiveEnemies) == "table" and rom.game.ActiveEnemies or {}) do enemies = enemies + 1 end
  return line .. " messages=" .. (#counts > 0 and table.concat(counts, ",") or "none") .. " activeEnemies=" .. enemies
end

-- A guest's roomReady (Server:poll, arrival time now).
-- The player server closed (Server:close): a held room start goes on at once.
function Game:RoomSyncClosed(now)
  if self.roomSync then
    RoomSync.closed(self.roomSync, now)
    notifyRoomSync()
  end
end

function Game:RoomSyncReady(seat, inst, now)
  local sync = self:RoomSync()
  local counted, why = RoomSync.ready(sync, seat, inst, now)
  local key = counted and "counted" or why
  sync.readyMessages = sync.readyMessages or {}
  sync.readyMessages[key] = (sync.readyMessages[key] or 0) + 1
  if not RoomSync.holding(sync, now) then notifyRoomSync() end
  return counted, why
end

local function resolveRoomEntranceFn(g, run, room)
  if type(room) ~= "table" then return "RoomEntranceStandard", nil end
  local roomData = (type(g.RoomData) == "table" and room.Name and g.RoomData[room.Name]) or room
  local okPrev, prevRoom = false, nil
  if type(g.GetPreviousRoom) == "function" and type(run) == "table" then
    okPrev, prevRoom = pcall(g.GetPreviousRoom, run)
    if not okPrev then prevRoom = nil end
  end
  local prevRoomData = (type(prevRoom) == "table" and type(g.RoomData) == "table" and prevRoom.Name)
    and g.RoomData[prevRoom.Name] or nil
  local nextFn = prevRoomData and prevRoomData.NextRoomEntranceFunctionName or nil
  local nextArgs = prevRoomData and prevRoomData.NextRoomEntranceFunctionArgs or nil
  if type(prevRoom) == "table" then
    nextFn = prevRoom.NextRoomEntranceFunctionNameOverride or nextFn
    nextArgs = prevRoom.NextRoomEntranceFunctionArgsOverride or nextArgs
  end
  local fn = room.ForcedEntranceFunctionName
    or (type(roomData) == "table" and roomData.EntranceFunctionName)
    or nextFn
    or "RoomEntranceStandard"
  local args = room.ForcedEntranceFunctionArgs
    or (type(roomData) == "table" and roomData.EntranceFunctionArgs)
    or nextArgs
  local priorities = type(g.RoomEventData) == "table" and g.RoomEventData.EntranceFunctionNamePriorities or nil
  if type(priorities) == "table" then
    for _, priority in ipairs(priorities) do
      if prevRoomData ~= nil and priority == nextFn then
        fn, args = nextFn, nextArgs
        break
      elseif type(roomData) == "table" and priority == roomData.EntranceFunctionName then
        fn, args = roomData.EntranceFunctionName, roomData.EntranceFunctionArgs
        break
      end
    end
  end
  return fn, args
end

-- Runs inside the stock StartRoom coroutine, right before
-- SetupPreActivatedEnemies: the map is loaded, SetupHeroObject and
-- SwitchActiveUnit ran, no map-placed unit is activated and no encounter has
-- started. Only a player server (Server.live sets roomSyncClock) holds.
function Game:HoldRoomStart(room)
  local g = rom.game
  local clock = self.roomSyncClock
  -- The game's Lua 5.2 has no coroutine.isyieldable: inside a stock thread
  -- coroutine.running() returns that coroutine and false (not the main one).
  local co, main = coroutine.running()
  local useWaitUntil = type(g.waitUntil) == "function" and type(g.notifyExistingWaiters) == "function"
  if not clock or not Session.isAuthority(self.session) or (not useWaitUntil and type(g.wait) ~= "function")
    or not co or main then return end
  -- Select the room's exact retail entrance point BEFORE holding at the barrier
  -- so stockHero sits at the final chosen door from tick 0 (and StartRoomPresentation
  -- later sees room.HeroStartPoint ~= nil and keeps the exact same door without
  -- re-rolling, matching RoomPresentation.lua:1135).
  if type(room) == "table" then
    if room.HeroStartPoint == nil and type(g.GatherRoomPresentationObjects) == "function" then
      pcall(g.GatherRoomPresentationObjects, g.CurrentRun, room)
    end
    local hero = type(self.StockHero) == "function" and self:StockHero() or (type(g.CurrentRun) == "table" and g.CurrentRun.Hero)
    if type(room.HeroStartPoint) == "number" and type(g.Teleport) == "function" then
      local startExists = type(g.IdExists) ~= "function" or g.IdExists({ Id = room.HeroStartPoint }) == true
      if type(hero) == "table" and type(hero.ObjectId) == "number" and startExists then
        pcall(g.Teleport, { Id = hero.ObjectId, DestinationId = room.HeroStartPoint, OnlyIfDestinationExits = true })
      end
    end
    local entFn, entArgs = resolveRoomEntranceFn(g, g.CurrentRun, room)
    if entFn == "RoomEntranceMaterialize" then
      local goalAngle = (type(entArgs) == "table" and type(entArgs.HeroGoalAngle) == "number") and entArgs.HeroGoalAngle or 270
      self.preMaterializeRoom = room
      self.preMaterializeAngle = goalAngle
      if type(hero) == "table" and type(hero.ObjectId) == "number" then
        if type(g.SetAlpha) == "function" then
          pcall(g.SetAlpha, { Id = hero.ObjectId, Fraction = 0 })
          if hero.AttachedLightId ~= nil then
            pcall(g.SetAlpha, { Id = hero.AttachedLightId, Fraction = 0 })
          end
        end
        if type(g.SetGoalAngle) == "function" then
          pcall(g.SetGoalAngle, { Id = hero.ObjectId, Angle = goalAngle, CompleteAngle = true })
        end
      end
    else
      self.preMaterializeRoom = nil
      self.preMaterializeAngle = nil
      -- Pre-align stockHero along HeroStartPoint -> HeroEndPoint at tick 0 before holding
      -- at the D036 barrier so Frame 1 of standard dungeon entrances does not start at a
      -- stale/map-default facing (e.g. 274 deg) before snapping to entrance angle (~35 deg).
      if type(hero) == "table" and type(hero.ObjectId) == "number"
        and type(room.HeroStartPoint) == "number" and type(room.HeroEndPoint) == "number"
        and room.HeroStartPoint ~= room.HeroEndPoint
        and type(self.location) == "function" then
        local sx, sy = self:location(room.HeroStartPoint)
        local ex, ey = self:location(room.HeroEndPoint)
        if type(sx) == "number" and type(sy) == "number" and type(ex) == "number" and type(ey) == "number" then
          local edx, edy = ex - sx, ey - sy
          if (edx * edx + edy * edy) > 4 then
            local entAngle = (math.deg(math.atan2(-edy, edx)) % 360)
            if type(g.SetAngle) == "function" then
              pcall(g.SetAngle, { Id = hero.ObjectId, Angle = entAngle })
            end
            if type(g.SetGoalAngle) == "function" then
              pcall(g.SetGoalAngle, { Id = hero.ObjectId, Angle = entAngle, CompleteAngle = true })
            end
          end
        end
      end
    end
    -- Bind secondary guest seat native units on the chosen entrance domain before
    -- holding at the D036 barrier so tick 0 of the new room contains all online heroes.
    if self.h2tRestoreChecked and type(self.UpdateInputOwner) == "function"
      and type(self.OnlineSeats) == "function" and #self:OnlineSeats() > 1 then
      pcall(self.UpdateInputOwner, self)
    end
  end
  local sync = self:RoomSync()
  RoomSync.hold(sync, room, clock(), sync.tick, config and config.roomSyncTimeout, config and config.roomSyncIdleSeconds)
  sync.seen = clock() -- the server step that follows refreshes it
  sync.waitMode = useWaitUntil and "event" or "poll_fallback"
  if useWaitUntil then
    -- B15: event-driven waitUntil wakeup via notifyExistingWaiters("H2TRoomSync")
    -- instead of 1ms busy-polling. A single idle-guard thread wakes the waiter if
    -- the player server stops stepping completely (D079).
    if type(g.thread) == "function" and type(g.wait) == "function"
      and type(sync.idleSeconds) == "number" and sync.idleSeconds > 0 then
      local guardGen = (sync.guardGen or 0) + 1
      sync.guardGen = guardGen
      g.thread(function()
        while sync.guardGen == guardGen and RoomSync.holding(sync, clock()) do
          local rem = (sync.seen or clock()) + sync.idleSeconds - clock()
          g.wait(math.max(0.05, rem), "H2TRoomSyncGuard")
        end
        if sync.guardGen == guardGen then notifyRoomSync() end
      end)
    end
    while RoomSync.holding(sync, clock()) do g.waitUntil(ROOM_SYNC_EVENT, "H2TRoomSync") end
    sync.guardGen = (sync.guardGen or 0) + 1
  else
    if RoomSync.holding(sync, clock()) then
      self.fallbacks = self.fallbacks or Fallback.newBucket()
      Fallback.record(self.fallbacks, "room_sync_wait_poll_fallback",
        "room=" .. tostring(type(room) == "table" and room.Name or room),
        type(rom) == "table" and type(rom.log) == "table" and type(rom.log.warning) == "function"
          and function(msg) rom.log.warning(msg) end or nil)
    end
    local pollSec = (type(Config) == "table" and type(Config.resolve) == "function"
      and Config.resolve(type(config) == "table" and config or nil, "roomSyncWaitPollSec"))
      or (type(Config) == "table" and type(Config.SCHEMA) == "table"
        and Config.SCHEMA.roomSyncWaitPollSec and Config.SCHEMA.roomSyncWaitPollSec.default)
      or nil
    while RoomSync.holding(sync, clock()) do g.wait(pollSec, "H2TRoomSync") end
  end
  RoomSync.released(sync, clock(), sync.tick)
  rom.log.info("[H2T-sync] " .. RoomSync.line(sync))
end

-- Registry hooks (owner "roomSync", Game:InstallHooks). Only the
-- SetupPreActivatedEnemies call of this StartRoom holds; the
-- RestoreUnlockRoomExits path (exits already unlocked) never does.
--
-- Also guards UnlockRoomExits while a new room is still loading (between
-- LoadMap and the end of StartRoomPresentation) or held at the D036 barrier:
-- transitions that call LoadMap directly without LeaveRoom/killTaggedThreads
-- (e.g. ChronosSanctumExitPresentation -> I_ChronosFlashback01) leave the
-- previous room's UseNPCPostTextLines wait(0.2, RoomThreadName) alive across
-- LoadMap; if it wakes up while HoldRoomStart pauses StartRoom before
-- AssignObstacles, retail UnlockRoomExits sets room.ExitsUnlocked = true and
-- returns early on empty MapState.OfferedExitDoors, leaving door 420896
-- permanently locked (ReadyToUse=false).
function Game:RoomSyncHooks()
  return {
    { "LoadMap", function(nextFn, args, ...)
      local g = rom.game
      local cur = type(g.CurrentRun) == "table" and g.CurrentRun.CurrentRoom or nil
      if type(cur) == "table" then self.roomPendingExits = cur end
      self.preMaterializeRoom = nil
      self.preMaterializeAngle = nil
      local out = table.pack(nextFn(args, ...))
      if self.guestInputs and type(self.UpdateGuestSeats) == "function" then
        pcall(self.UpdateGuestSeats, self, rom and rom.data or nil)
      end
      return table.unpack(out, 1, out.n)
    end },
    { "DoShadeMercActivations", function(nextFn, room, args, ...)
      local g = rom.game
      if g.CurrentHubRoom ~= nil or type(room) ~= "table"
        or (type(g.CurrentRun) == "table" and g.CurrentRun.CurrentRoom ~= room) then
        return
      end
      return nextFn(room, args, ...)
    end },
    { "StartRoom", function(nextFn, run, room, ...)
      self.roomSyncArmed = room
      if type(room) == "table" then self.roomPendingExits = room end
      local out = table.pack(nextFn(run, room, ...))
      if self.roomPendingExits == room then self.roomPendingExits = nil end
      return table.unpack(out, 1, out.n)
    end },
    { "SetupPreActivatedEnemies", function(nextFn, source, ...)
      if source ~= nil and self.roomSyncArmed == source then
        self.roomSyncArmed = nil
        local ok, err = pcall(self.HoldRoomStart, self, source)
        if not ok then rom.log.warning("[H2T-sync] hold failed: " .. tostring(err)) end
      end
      return nextFn(source, ...)
    end },
    { "StartRoomPresentation", function(nextFn, run, room, ...)
      local trackEntrance = type(self.EnterRoomEntranceScope) == "function"
      if trackEntrance then self:EnterRoomEntranceScope(1) end
      local ok, out = pcall(function(...)
        return table.pack(nextFn(run, room, ...))
      end, ...)
      if trackEntrance then self:EnterRoomEntranceScope(-1) end
      if self.preMaterializeRoom == room then
        self.preMaterializeRoom = nil
        self.preMaterializeAngle = nil
      end
      if room ~= nil and self.roomPendingExits == room then self.roomPendingExits = nil end
      if not ok then error(out, 0) end
      if type(self.SyncPostEntranceSeats) == "function" then
        pcall(self.SyncPostEntranceSeats, self, room)
      end
      return table.unpack(out, 1, out.n)
    end },
    { "UnlockRoomExits", function(nextFn, run, room, ...)
      local sync = self.roomSync
      if type(room) == "table" and (self.roomPendingExits == room
        or (sync and sync.phase == "waiting" and sync.room == room)) then
        return
      end
      return nextFn(run, room, ...)
    end },
  }
end


return Part
