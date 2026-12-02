-- Room-entry barrier (D036) wiring: the barrier state and the hold inside
-- the stock StartRoom. Part of the Game class (hack/game.lua).

local Session = import("protocol/session.lua")
local RoomSync = import("authority/room_sync.lua")

local Part = { methods = {} }
local Game = Part.methods

-- Room-entry barrier (D036, authority/room_sync.lua). State lives on this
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
  if active and active ~= sync.room then return RoomSync.abandon(sync, now, tick) end
  RoomSync.update(sync, active and roomId or nil, required, now, tick, present)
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
  if self.roomSync then RoomSync.closed(self.roomSync, now) end
end

function Game:RoomSyncReady(seat, inst, now)
  local sync = self:RoomSync()
  local counted, why = RoomSync.ready(sync, seat, inst, now)
  local key = counted and "counted" or why
  sync.readyMessages = sync.readyMessages or {}
  sync.readyMessages[key] = (sync.readyMessages[key] or 0) + 1
  return counted, why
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
  if not clock or not Session.isAuthority(self.session) or type(g.wait) ~= "function"
    or not co or main then return end
  local sync = self:RoomSync()
  RoomSync.hold(sync, room, clock(), sync.tick, config and config.roomSyncTimeout, config and config.roomSyncIdleSeconds)
  sync.seen = clock() -- the server step that follows refreshes it
  while RoomSync.holding(sync, clock()) do g.wait(0.001, "H2TRoomSync") end
  RoomSync.released(sync, clock(), sync.tick)
  rom.log.info("[H2T-sync] " .. RoomSync.line(sync))
end

-- Registry hooks (owner "roomSync", Game:InstallHooks). Only the
-- SetupPreActivatedEnemies call of this StartRoom holds; the
-- RestoreUnlockRoomExits path (exits already unlocked) never does.
function Game:RoomSyncHooks()
  return {
    { "StartRoom", function(nextFn, run, room, ...)
      self.roomSyncArmed = room
      return nextFn(run, room, ...)
    end },
    { "SetupPreActivatedEnemies", function(nextFn, source, ...)
      if source ~= nil and self.roomSyncArmed == source then
        self.roomSyncArmed = nil
        local ok, err = pcall(self.HoldRoomStart, self, source)
        if not ok then rom.log.warning("[H2T-sync] hold failed: " .. tostring(err)) end
      end
      return nextFn(source, ...)
    end },
  }
end


return Part
