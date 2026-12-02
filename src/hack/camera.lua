-- Frame-all camera (D047 P5; the rule is gameplay/camera.lua) on both kinds
-- of window: the authority's (its seats' units) and a guest's (its own local
-- hero and the puppets of the other seats' heroes, client/view.lua). Retail
-- camera calls only: LockCamera with every live seat's unit, AdjustZoom.
-- Part of the Game class (hack/game.lua) for the authority; Part.guest for a
-- guest view.
--
-- The camera is left alone while retail directs it: an input block (a
-- presentation, FreezePlayerUnit), an open screen, a dialogue, the death
-- presentation or a room being left. When that ends it is applied again
-- (`fresh`), as after every map load.

local Camera = import("gameplay/camera.lua")
local SeatContext = import("hack/seat_context.lua")
local Session = import("protocol/session.lua")

local Part = { methods = {} }
local Game = Part.methods

local function call(g, name, ...)
  local fn = g[name]
  if type(fn) ~= "function" then return false, "no " .. name end
  return pcall(fn, ...)
end

-- Why retail directs the camera now, or nil.
function Part.hold(g)
  local ok, allowed = call(g, "IsInputAllowed", {})
  if ok and allowed == false then return "input-blocked" end
  local okScreens, screens = call(g, "AreScreensActive")
  if okScreens and screens == true then return "screen" end
  if g.PlayingTextLines == true then return "dialogue" end
  local map = g.SessionMapState
  if type(map) == "table" and map.HandlingDeath then return "death" end
  local run = g.CurrentRun
  local room = type(run) == "table" and run.CurrentRoom
  if type(room) == "table" and room.Leaving then return "leaving" end
end

local function baseZoom(g, roomName)
  local data = type(g.RoomData) == "table" and roomName and g.RoomData[roomName]
  local run = g.CurrentRun
  local room = type(run) == "table" and run.CurrentRoom
  local value = (type(room) == "table" and room.Name == roomName and room.ZoomFraction)
    or (type(data) == "table" and data.ZoomFraction) or 1.0
  return type(value) == "number" and value > 0 and value or 1.0
end

local function locate(g, id)
  local ok, point = call(g, "GetLocation", { Id = id })
  if ok and type(point) == "table" and type(point.X) == "number" and type(point.Y) == "number" then
    return { point.X, point.Y }
  end
end

-- One frame of a window's camera: `units` = { {seat=, id=}, ... } to frame;
-- `scene` changes on every map load / room instance. Returns the plan.
function Part.frame(state, g, units, roomName, scene, now)
  local hold = Part.hold(g)
  local ids, points, seats = {}, {}, {}
  for _, unit in ipairs(units) do
    local point = locate(g, unit.id)
    if point then
      ids[#ids + 1], points[#points + 1], seats[#seats + 1] = unit.id, point, tostring(unit.seat)
    end
  end
  local base = baseZoom(g, roomName)
  local fraction, cx, cy, dx, dy, fits = Camera.fit(points, base)
  local plan = { mode = #ids > 1 and "frame" or (#ids == 1 and "follow" or "none"), key = Camera.key(ids),
    seats = #seats > 0 and table.concat(seats, ",") or nil, cx = cx, cy = cy, dx = dx, dy = dy,
    fraction = fraction, base = base, fits = fits, hold = hold }
  state.plan = plan
  local fresh = state.scene ~= scene or (state.wasHeld and not hold)
  state.wasHeld = hold ~= nil
  if hold then
    state.held = state.held + 1
    return plan
  end
  if #ids == 0 then return plan end
  local why = Camera.due(state, ids, fraction, now, fresh)
  if not why then return plan end
  local okLock, errLock = call(g, "LockCamera", { Ids = ids, Duration = why == "fresh" and 0 or 0.4, Retarget = true })
  local okZoom, errZoom = call(g, "AdjustZoom", { Fraction = fraction, LerpTime = why == "fresh" and 0 or 0.4 })
  state.scene = scene
  if okLock and okZoom then
    state.error = nil
    Camera.applied(state, ids, fraction, now, why)
  else
    state.error = tostring(not okLock and errLock or errZoom)
  end
  return plan
end

-- A guest window: its own local hero and the puppets of the other seats'
-- live heroes (client/view.lua, snapshot `a` at render time).
function Part.guest(state, g, heroId, seat, snap, puppets, roomName, now)
  local units = {}
  if type(heroId) == "number" then units[1] = { seat = seat, id = heroId } end
  for _, ent in ipairs(snap and snap.ents or {}) do
    if ent.c == "hero" and ent.s ~= seat and ent.al ~= false and (type(ent.hp) ~= "number" or ent.hp > 0) then
      local p = puppets and puppets.byKey and puppets.byKey[ent.k]
      if p and type(p.id) == "number" then units[#units + 1] = { seat = ent.s, id = p.id } end
    end
  end
  return Part.frame(state, g, units, roomName, snap and snap.room and snap.room.inst, now)
end

function Part.line(state, prefix)
  return Camera.line(state, prefix)
end

-- The authority window (a dedicated server sits nobody, D049): every online,
-- live, standing seat's unit. Called every step (Game:Step).
function Game:UpdateCamera()
  if not self.session or not Session.isAuthority(self.session) then return end
  local g = rom.game
  local room = self:ActiveRoom(g)
  self.camera = self.camera or Camera.new()
  if not room then return end
  local units = {}
  local seats = {}
  for seat in pairs(self.session.slots) do seats[#seats + 1] = seat end
  table.sort(seats)
  for _, seat in ipairs(seats) do
    local hero = self.session.slots[seat].connected and self:SeatHero(seat)
    if type(hero) == "table" and type(hero.ObjectId) == "number" and SeatContext.live(hero) and not self:SeatIsDown(seat) then
      units[#units + 1] = { seat = seat, id = hero.ObjectId }
    end
  end
  local load = g.SessionState and g.SessionState.MapLoads
  local now = self.roomSyncClock and self.roomSyncClock() or os.clock()
  Part.frame(self.camera, g, units, room.Name, load, now)
end

function Game:CameraLines()
  return { Camera.line(self.camera or Camera.new(), "camera") }
end

return Part
