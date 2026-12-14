-- Story Remembrance Camera helper (client/view.lua, client/story_view.lua):
--   * Normal gameplay: 100% vanilla Hades II single-hero camera (zero
--     LockCamera / AdjustZoom calls; GuestStartRoom and View.align lock onto
--     own heroId once at room start, and retail handles pans/zooms natively).
--   * Story remembrance (`story.only`): focuses the remembrance actor via
--     LockCamera / AdjustZoom (Duration = 0.4, LerpTime = 0.4) and smoothly
--     restores own heroId once when `story.only` ends.

local Part = {}

local function call(g, name, ...)
  local fn = g[name]
  if type(fn) ~= "function" then return false, "no " .. name end
  return pcall(fn, ...)
end

function Part.new()
  return { applied = 0, held = 0 }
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

local function applySmoothCamera(state, g, id, fraction, now, why, scene)
  local idStr = tostring(id)
  local okLock, errLock = call(g, "LockCamera", { Ids = { id }, Duration = 0.4, Retarget = true })
  local okZoom, errZoom = call(g, "AdjustZoom", { Fraction = fraction, LerpTime = 0.4 })
  state.scene = scene
  if okLock and okZoom then
    state.error = nil
    state.key, state.fraction, state.at, state.why = idStr, fraction, now, why
    state.applied = (state.applied or 0) + 1
    return true
  end
  state.error = tostring(not okLock and errLock or errZoom)
  return false
end

local function storyActorId(heroId, seat, snap, puppets, only)
  if only == seat and type(heroId) == "number" then
    return heroId
  end
  for _, ent in ipairs(snap and snap.ents or {}) do
    if ent.c == "hero" and ent.s == only and ent.al ~= false
      and (type(ent.hp) ~= "number" or ent.hp > 0) then
      local p = puppets and puppets.byKey and puppets.byKey[ent.k]
      if p and type(p.id) == "number" then return p.id end
    end
  end
  return nil
end

-- story (client/story_view.lua): { only = seat } focuses that remembrance
-- actor; { hold = why } leaves the camera to the scene; nil is normal play.
function Part.guest(state, g, heroId, seat, snap, puppets, roomName, now, story)
  local only = story and story.only
  local storyHold = story and story.hold
  local scene = snap and snap.room and snap.room.inst
  local base = baseZoom(g, roomName)
  local hold = storyHold or Part.hold(g)

  if only ~= nil then
    local targetId = storyActorId(heroId, seat, snap, puppets, only)
    local targetKey = targetId and tostring(targetId) or ""
    local plan = {
      mode = targetId and "follow" or "none",
      key = targetKey,
      seats = targetId and tostring(only) or nil,
      fraction = base,
      base = base,
      hold = hold,
    }
    state.plan = plan
    state.storyOnly = only
    if hold then
      state.held = (state.held or 0) + 1
      return plan
    end
    if targetId and (state.scene ~= scene or state.key ~= targetKey) then
      applySmoothCamera(state, g, targetId, base, now, "story-only", scene)
    else
      state.scene = scene
    end
    return plan
  end

  local ownKey = type(heroId) == "number" and tostring(heroId) or ""
  local plan = {
    mode = type(heroId) == "number" and "follow" or "none",
    key = ownKey,
    seats = type(heroId) == "number" and tostring(seat) or nil,
    fraction = base,
    base = base,
    hold = hold,
  }
  state.plan = plan
  if state.scene ~= scene then
    state.storyOnly = nil
    state.key = nil
    state.fraction = nil
  end
  if hold then
    state.held = (state.held or 0) + 1
    return plan
  end
  state.scene = scene
  if state.storyOnly ~= nil and type(heroId) == "number" then
    if applySmoothCamera(state, g, heroId, base, now, "story-restore", scene) then
      state.storyOnly = nil
    end
  end
  return plan
end

function Part.line(state, prefix)
  local plan = (type(state) == "table" and state.plan) or {}
  local applied = type(state) == "table" and state.applied or 0
  local held = type(state) == "table" and state.held or 0
  return ("%s mode=%s ids=%s seats=%s fraction=%s base=%s applied=%d why=%s hold=%s held=%d error=%s"):format(
    prefix or "camera", tostring(plan.mode or "none"), tostring(plan.key and plan.key ~= "" and plan.key or "none"),
    tostring(plan.seats or "none"),
    plan.fraction and ("%.3f"):format(plan.fraction) or "none", plan.base and ("%.3f"):format(plan.base) or "none",
    applied, tostring(state and state.why or "none"), tostring(plan.hold or "none"), held,
    tostring(state and state.error or "none"):gsub("%s", "_"))
end

return Part
