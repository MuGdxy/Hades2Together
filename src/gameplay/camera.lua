-- Frame-all camera (D047 P5, question sheet: camera = frame-all): every
-- window's camera holds all online live seats. Pure: no game calls.
--
-- Retail follows one unit (LockCamera on the hero at room start) at the
-- room's zoom (RoomData ZoomFraction, AdjustZoom). With seats the camera is
-- locked on every live seat's unit (retail LockCamera with several Ids, as
-- the guardian intros frame the hero and the guardian, EncounterLogic.lua
-- 1949) and zoomed out from the room's zoom just as far as the seats'
-- spread needs: at zoom f the view shows VIEW_W/f x VIEW_H/f world units, and
-- every seat stays within MARGIN of the half view from the seats' centre.
-- Never closer than the room's zoom, never farther than MIN_FRACTION (then
-- `fits` reads false).
local Camera = { VIEW_W = 1920, VIEW_H = 1080, MARGIN = 0.8, MIN_FRACTION = 0.5,
  ZOOM_STEP = 0.03, REFRESH = 3.0 }

-- points: { {x, y}, ... }; base: the room's zoom. Returns the fraction, the
-- centre (x, y), the spread (largest |dx|, |dy| from the centre) and whether
-- every point is inside the margin at that fraction.
function Camera.fit(points, base)
  base = (type(base) == "number" and base > 0) and base or 1.0
  if #points == 0 then return base, nil, nil, 0, 0, false end
  local minX, maxX, minY, maxY = math.huge, -math.huge, math.huge, -math.huge
  for _, p in ipairs(points) do
    minX, maxX = math.min(minX, p[1]), math.max(maxX, p[1])
    minY, maxY = math.min(minY, p[2]), math.max(maxY, p[2])
  end
  local cx, cy = (minX + maxX) / 2, (minY + maxY) / 2
  local dx, dy = (maxX - minX) / 2, (maxY - minY) / 2
  local fraction = base
  if dx > 0 then fraction = math.min(fraction, Camera.MARGIN * (Camera.VIEW_W / 2) / dx) end
  if dy > 0 then fraction = math.min(fraction, Camera.MARGIN * (Camera.VIEW_H / 2) / dy) end
  local floor = math.min(base, Camera.MIN_FRACTION)
  if fraction < floor then fraction = floor end
  local fits = Camera.inside(points, cx, cy, fraction)
  return fraction, cx, cy, dx, dy, fits
end

-- True when every point is within the view (no margin) at `fraction` around (cx, cy).
function Camera.inside(points, cx, cy, fraction)
  local halfW, halfH = (Camera.VIEW_W / 2) / fraction, (Camera.VIEW_H / 2) / fraction
  for _, p in ipairs(points) do
    if math.abs(p[1] - cx) > halfW or math.abs(p[2] - cy) > halfH then return false end
  end
  return true
end

local function key(ids)
  local sorted = {}
  for _, id in ipairs(ids) do sorted[#sorted + 1] = id end
  table.sort(sorted)
  return table.concat(sorted, ",")
end
Camera.key = key

-- Whether to apply now: the seat set changed, the zoom moved by ZOOM_STEP,
-- a map load or a presentation ended (`fresh`), or REFRESH seconds passed
-- (retail re-locks the camera on its own units). Returns why, or nil.
function Camera.due(state, ids, fraction, now, fresh)
  local k = key(ids)
  if state.key ~= k then return "ids" end
  if fresh then return "fresh" end
  if not state.fraction or math.abs(state.fraction - fraction) >= Camera.ZOOM_STEP then return "zoom" end
  if not state.at or now - state.at >= Camera.REFRESH then return "refresh" end
end

function Camera.new()
  return { applied = 0, held = 0 }
end

-- Records an application.
function Camera.applied(state, ids, fraction, now, why)
  state.key, state.fraction, state.at, state.why = key(ids), fraction, now, why
  state.applied = state.applied + 1
end

function Camera.line(state, prefix)
  local plan = state.plan or {}
  return ("%s mode=%s ids=%s seats=%s center=%s spread=%s fraction=%s base=%s fits=%s applied=%d why=%s hold=%s held=%d error=%s"):format(
    prefix or "camera", tostring(plan.mode or "none"), tostring(plan.key ~= "" and plan.key or "none"),
    tostring(plan.seats or "none"),
    plan.cx and ("%.0f,%.0f"):format(plan.cx, plan.cy) or "none",
    plan.dx and ("%.0f,%.0f"):format(plan.dx, plan.dy) or "none",
    plan.fraction and ("%.3f"):format(plan.fraction) or "none", plan.base and ("%.3f"):format(plan.base) or "none",
    tostring(plan.fits), state.applied, tostring(state.why or "none"), tostring(plan.hold or "none"), state.held,
    tostring(state.error or "none"):gsub("%s", "_"))
end

return Camera
