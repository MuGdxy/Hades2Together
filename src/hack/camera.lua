-- Camera control (D047 P5 / D101; the fit math is multiplayer/camera.lua):
--   * Authority window (Part.authority / Part.updateAuthority, hack/menu.lua):
--     D101 bbox + margin frame-all across all online live seat heroes.
--   * Guest window (Part.guest, client/view.lua): by default, pure vanilla
--     single-hero follow on own heroId with zero LockCamera/AdjustZoom resets
--     (guest_gate.lua and View.align lock onto heroId once at room start, and
--     retail handles pans/zooms natively). Only overrides camera for
--     story.only remembrance actor focus (with smooth 0.4s restore afterward)
--     or when config.guestFrameAllCamera == true is explicitly opted in.
--
-- D122 closed-source engine necessity: Hades II camera framing is driven by
-- closed-source C++ LockCamera/AdjustZoom calls with no multi-seat camera API;
-- this module invokes stock camera primitives and marks `_inFrame` so
-- PresMirror distinguishes authority frame-all from retail presentation pans.

local Camera = import("multiplayer/camera.lua")

local Part = {}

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

local function buildPlan(g, units, roomName, hold)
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
  return plan, ids, fraction
end

local function applyCamera(state, g, ids, fraction, duration, lerpTime, now, why, scene)
  state._inFrame = true
  local okLock, errLock = call(g, "LockCamera", { Ids = ids, Duration = duration, Retarget = true })
  local okZoom, errZoom = call(g, "AdjustZoom", { Fraction = fraction, LerpTime = lerpTime })
  state._inFrame = false
  state.scene = scene
  if okLock and okZoom then
    state.error = nil
    Camera.applied(state, ids, fraction, now, why)
    return true
  end
  state.error = tostring(not okLock and errLock or errZoom)
  return false
end

-- One frame of a window's camera: `units` = { {seat=, id=}, ... } to frame;
-- `scene` changes on every map load / room instance. Returns the plan.
function Part.frame(state, g, units, roomName, scene, now, storyHold)
  local hold = storyHold or Part.hold(g)
  local plan, ids, fraction = buildPlan(g, units, roomName, hold)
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
  local dur = why == "fresh" and 0 or 0.4
  applyCamera(state, g, ids, fraction, dur, dur, now, why, scene)
  return plan
end

-- A guest window: pure vanilla single-hero follow on own heroId by default,
-- unless `story.only` focuses a remembrance actor or `guestFrameAllCamera` is
-- explicitly opted in via `opts.frameAll` / `config.guestFrameAllCamera`.
-- story (client/story_view.lua): { only = seat } frames that seat alone (the
-- remembrance's actor), { hold = why } leaves the camera to the scene.
function Part.guest(state, g, heroId, seat, snap, puppets, roomName, now, story, opts)
  local only = story and story.only
  local storyHold = story and story.hold
  local scene = snap and snap.room and snap.room.inst
  local frameAll = (type(opts) == "table" and opts.frameAll == true)
    or (opts == true)
    or ((opts == nil or (type(opts) == "table" and opts.frameAll == nil))
      and type(config) == "table" and config.guestFrameAllCamera == true)

  local units = {}
  if type(heroId) == "number" and (only == nil or only == seat) then
    units[1] = { seat = seat, id = heroId }
  end
  if frameAll or only ~= nil then
    for _, ent in ipairs(snap and snap.ents or {}) do
      if ent.c == "hero" and ent.s ~= seat and (only == nil or ent.s == only) and ent.al ~= false
        and (type(ent.hp) ~= "number" or ent.hp > 0) then
        local p = puppets and puppets.byKey and puppets.byKey[ent.k]
        if p and type(p.id) == "number" then units[#units + 1] = { seat = ent.s, id = p.id } end
      end
    end
  end

  if frameAll then
    state.wasFrameAll = true
    state.storyOnly = only
    return Part.frame(state, g, units, roomName, scene, now, storyHold)
  end

  if only ~= nil then
    state.storyOnly = only
    return Part.frame(state, g, units, roomName, scene, now, storyHold)
  end

  -- Default pure vanilla single-hero follow: never pull toward remote peers,
  -- and never fire Duration=0 LockCamera/AdjustZoom resets on hold flickers or
  -- normal room frames. Only smoothly restore own hero once if a story.only
  -- (or opt-in frame-all) override just ended in the same scene.
  local hold = storyHold or Part.hold(g)
  local plan, ids, fraction = buildPlan(g, units, roomName, hold)
  state.plan = plan
  if state.scene ~= scene then
    state.storyOnly = nil
    state.wasFrameAll = nil
    state.key = nil
    state.fraction = nil
  end
  state.wasHeld = hold ~= nil
  if hold then
    state.held = state.held + 1
    return plan
  end
  state.scene = scene
  if (state.storyOnly ~= nil or state.wasFrameAll) and #ids > 0 then
    local why = state.storyOnly ~= nil and "story-restore" or "follow-restore"
    if applyCamera(state, g, ids, fraction, 0.4, 0.4, now, why, scene) then
      state.storyOnly = nil
      state.wasFrameAll = nil
    end
  end
  return plan
end

-- Authority window (D101): frames all online live seat heroes by bbox + margin
-- (LockCamera + AdjustZoom), naturally degenerating to follow for a single seat.
function Part.authority(state, g, units, roomName, scene, now, storyHold)
  return Part.frame(state, g, units or {}, roomName, scene, now, storyHold)
end

-- Per-frame authority helper (hack/menu.lua): collects all online live seat
-- heroes and calls Part.authority without holding when retail directs the camera.
function Part.updateAuthority(game, now, gOverride)
  if type(game) ~= "table" or type(game.OnlineSeats) ~= "function" then return nil end
  local g = gOverride or (type(rom) == "table" and rom.game or nil)
  if type(g) ~= "table" then return nil end
  local room = type(game.ActiveRoom) == "function" and game:ActiveRoom(g) or nil
  local units = {}
  if type(room) == "table" then
    for _, seat in ipairs(game:OnlineSeats()) do
      local hero = type(game.SeatHero) == "function" and game:SeatHero(seat) or nil
      if type(hero) == "table" and type(hero.ObjectId) == "number" and hero.ObjectId > 0 then
        local alive = type(game.HeroStands) ~= "function" or game:HeroStands(room, hero)
        if alive then units[#units + 1] = { seat = seat, id = hero.ObjectId } end
      end
    end
  end
  local load = room and type(game.LoadedRoom) == "function" and game:LoadedRoom(room) or nil
  local scene = load and (tostring(load.generation) .. ":" .. tostring(load.name))
    or (type(room) == "table" and room.Name) or nil
  game.authorityCamera = game.authorityCamera or Camera.new()
  return Part.authority(game.authorityCamera, g, units, type(room) == "table" and room.Name or nil, scene, now)
end

function Part.line(state, prefix)
  return Camera.line(state, prefix)
end

return Part
