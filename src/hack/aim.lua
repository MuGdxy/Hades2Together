-- Attack direction (D044, docs/input.md "出招方向"). The facing of a seat is
-- authority state (snap2 hero `a`); the aim of a player is input, carried by
-- every input frame like the stick.
--
-- * Aim axes: `aimX/aimY` of an input frame are a direction in the world
--   frame of `moveX/moveY` (x right, y down). Both zero: no aim, the stock pad
--   rule applies (the hero faces its stick). A nonzero aim needs a length of
--   at least MIN; it is normalized.
-- * Facing: before a frame that holds an attack reaches the stock sampler,
--   the seat's unit is turned to the aim (stock SetAngle and SetGoalAngle
--   CompleteAngle, the calls the stock scripts use to turn a unit at once).
--   The native samplers keep refusing nonzero aim axes: the frame they get
--   has aim 0. While an attack is held with an aim, the stick given to the
--   sampler points along the aim (Aim.STICK): stock turns a pad hero to its
--   stick when the weapon fires (SetCompleteAngleOnFire), and the staff
--   swing blocks movement (BlockMoveInput), so the stick only sets the
--   direction there.
-- * Control mode: with stock UseMouse true the hero swings toward the system
--   cursor, the player's own desktop mouse (WeaponLogic.lua, SpellLogic.lua).
--   An H2T session sets UseMouse false in memory in both processes (Aim.enforce)
--   and re-sets it when something changes it back. No stock script saves
--   the config; live, the real GlobalSettingsWin.sjson kept its hash across
--   runs and a normal close with UseMouse still false (docs/bots.md).

local Aim = {
  MIN = 0.05, -- shortest nonzero aim vector
  STICK = true, -- hold the sampler stick along the aim while an attack is held
  OPTIONS = { UseMouse = false },
}

local function finite(v) return type(v) == "number" and v == v and math.abs(v) < math.huge end
local atan2 = math.atan2 or math.atan -- Lua 5.2 in game, 5.3 offline

-- Attack1 | Attack2 | Attack3 (protocol/actions.lua bits 0..2).
function Aim.attacking(buttons)
  return type(buttons) == "number" and buttons % 8 >= 1
end

-- Stock angle (degrees, 0 = +x, 90 = up the screen) of an aim, nil for none.
-- Second result: an error for an aim that is neither zero nor usable.
function Aim.angle(aimX, aimY)
  aimX, aimY = aimX or 0, aimY or 0
  if not finite(aimX) or not finite(aimY) then return nil, "aim is not a number" end
  if aimX == 0 and aimY == 0 then return nil end
  if aimX * aimX + aimY * aimY < Aim.MIN * Aim.MIN then return nil, "aim shorter than " .. Aim.MIN end
  return math.deg(atan2(-aimY, aimX)) % 360
end

-- Aim axes (unit, 6 decimals) of a stock angle in degrees.
function Aim.axes(degrees)
  if not finite(degrees) then return nil end
  local r = math.rad(degrees)
  local function round(v)
    local s = math.floor(v * 1000000 + 0.5) / 1000000
    return s == 0 and 0 or s -- no -0
  end
  return round(math.cos(r)), round(-math.sin(r))
end

-- Is the aim of a frame acceptable (zero or at least MIN long)?
function Aim.valid(aimX, aimY)
  local _, err = Aim.angle(aimX, aimY)
  return err == nil
end

-- Difference of two angles in degrees, 0..180.
function Aim.diff(a, b)
  return math.abs((a - b + 180) % 360 - 180)
end

-- The frame for a stock sampler and the facing to set first. frame is not
-- changed. Returns nativeFrame, angle (nil: leave the facing to stock), err.
function Aim.prepare(frame)
  local angle, err = Aim.angle(frame.aimX, frame.aimY)
  if err then return nil, nil, err end
  local out = { seq = frame.seq, tick = frame.tick, playerId = frame.playerId,
    moveX = frame.moveX, moveY = frame.moveY, aimX = 0, aimY = 0, buttons = frame.buttons }
  if not angle or not Aim.attacking(frame.buttons) then return out, nil end
  if Aim.STICK then
    local x, y = Aim.axes(angle)
    out.moveX, out.moveY = x, y
  end
  return out, angle
end

-- Turn a unit to angle (stock calls). state counts calls and failures.
function Aim.face(g, id, angle, state)
  state = state or {}
  if type(id) ~= "number" or not finite(angle) then return false end
  local ok = pcall(function()
    g.SetAngle({ Id = id, Angle = angle })
    if type(g.SetGoalAngle) == "function" then g.SetGoalAngle({ Id = id, Angle = angle, CompleteAngle = true }) end
  end)
  state.faced = (state.faced or 0) + (ok and 1 or 0)
  state.faceFailed = (state.faceFailed or 0) + (ok and 0 or 1)
  state.lastAngle, state.lastId = angle, id
  return ok
end

-- The stock facing of a unit (GetAngle), nil when unreadable.
function Aim.facing(g, id)
  if type(id) ~= "number" or type(g.GetAngle) ~= "function" then return nil end
  local ok, a = pcall(g.GetAngle, { Id = id })
  if ok and finite(a) then return a % 360 end
end

------------------------------------------------------------ control mode ----
function Aim.newMode()
  return { sets = 0, failures = 0, checks = 0, before = {} }
end

-- Keep Aim.OPTIONS in the running config (memory only). Called every step
-- of an H2T session (authority and guest). Returns true when all match.
function Aim.enforce(g, mode)
  if type(g) ~= "table" or type(g.GetConfigOptionValue) ~= "function" or type(g.SetConfigOption) ~= "function" then
    mode.error = "stock config api unavailable"
    return false
  end
  mode.checks = mode.checks + 1
  local all = true
  for name, want in pairs(Aim.OPTIONS) do
    local ok, value = pcall(g.GetConfigOptionValue, { Name = name })
    if mode.before[name] == nil and ok then mode.before[name] = value end
    if not ok or value ~= want then
      local set = pcall(function()
        g.SetConfigOption({ Name = name, Value = want })
        if type(g.UpdateConfigOptionCache) == "function" then g.UpdateConfigOptionCache() end
      end)
      local ok2, now = pcall(g.GetConfigOptionValue, { Name = name })
      if set and ok2 and now == want then
        mode.sets = mode.sets + 1
      else
        mode.failures, all = mode.failures + 1, false
        mode.error = "SetConfigOption " .. name .. " did not take"
      end
    end
    mode[name] = select(2, pcall(g.GetConfigOptionValue, { Name = name }))
  end
  return all
end

function Aim.modeLine(mode, aim)
  aim = aim or {}
  local before = mode and mode.before or {}
  return ("aimMode useMouse=%s useMouseBefore=%s sets=%d failures=%d checks=%d error=%s faced=%d faceFailed=%d lastAngle=%s"):format(
    tostring(mode and mode.UseMouse), tostring(before.UseMouse), mode and mode.sets or 0, mode and mode.failures or 0,
    mode and mode.checks or 0, (tostring(mode and mode.error or "none"):gsub("%s", "_")),
    aim.faced or 0, aim.faceFailed or 0, aim.lastAngle and ("%.1f"):format(aim.lastAngle) or "none")
end

return Aim
