local Messages = import("protocol/messages.lua")
local Actions = import("protocol/actions.lua")
local Aim = import("hack/aim.lua")

local Input = {}

function Input.parse(words, first)
  local moveX, moveY = tonumber(words[first]), tonumber(words[first + 1])
  if not Messages.validAxis(moveX) or not Messages.validAxis(moveY) then
    return nil, "input axes must be numbers in [-1,1]"
  end
  -- A trailing `aim <degrees>` (stock angle frame, 90 = up the screen) is a
  -- mouse-mode sample: aimX/aimY (hack/aim.lua, D044).
  local last, aimX, aimY = #words, 0, 0
  if last >= first + 3 and words[last - 1] == "aim" then
    local degrees = tonumber(words[last])
    if not degrees or degrees ~= degrees or math.abs(degrees) == math.huge then
      return nil, "aim must be an angle in degrees"
    end
    aimX, aimY = Aim.axes(degrees)
    last = last - 2
  end
  local action = {}
  for i = first + 2, last do action[#action + 1] = words[i] end
  local buttons, unknown = Actions.mask(action, 1)
  if not buttons then return nil, "unknown input action " .. unknown end
  return { moveX = moveX, moveY = moveY, buttons = buttons, aimX = aimX, aimY = aimY }
end

function Input.frame(tick, playerId, state, seq)
  if state ~= nil and type(state) ~= "table" then
    return nil
  end
  state = state or {}
  return Messages.input(
    tick,
    playerId,
    state.moveX == nil and 0 or state.moveX,
    state.moveY == nil and 0 or state.moveY,
    state.buttons,
    state.aimX,
    state.aimY,
    seq,
    Input.taps(state.taps)
  )
end

-- A taps array worth sending: at least one press edge, else nil.
function Input.taps(taps)
  if type(taps) ~= "table" then return nil end
  local out, any = {}, false
  for index = 1, Actions.COUNT do
    local n = math.min(Messages.MAX_TAPS, math.max(0, math.floor(tonumber(taps[index]) or 0)))
    out[index] = n
    if n > 0 then any = true end
  end
  return any and out or nil
end

return Input
