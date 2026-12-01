-- Test-only stock aim mode switch for the dual pair (tools/dual, docs/bots.md).
-- prepare.ps1 copies this file into both staged plugins as dual_aim.lua; the
-- authority and guest probes call Aim.step every step. Never part of src/.
--
-- Stock aims hero weapons at the mouse cursor while the config option
-- UseMouse is true (WeaponLogic.lua and SpellLogic.lua read it; Debug.lua
-- AutoPlayOn sets it false for scripted play). With the stock launch option
-- /AllowControlHotSwap=false (dual.ps1, required by the guest seat sampler)
-- a virtual pad never switches it, so a seat driven by the virtual pad
-- swings toward wherever the cursor sits on the window.
--
-- `h2t.ps1 bots` writes <USERPROFILE>\Hades2Together\dual-aim.txt:
--   usemouse on|off    stock SetConfigOption UseMouse + UpdateConfigOptionCache
-- dual-aim-state.txt (every 0.5 s): the stock GetConfigOptionValue readback.

local Aim = {}

function Aim.new()
  return { applied = "none", appliedAt = nil, error = nil, nextState = 0, commands = 0 }
end

-- The stock value, or nil when it cannot be read.
function Aim.read(g)
  if type(g) ~= "table" or type(g.GetConfigOptionValue) ~= "function" then return nil end
  local ok, value = pcall(g.GetConfigOptionValue, { Name = "UseMouse" })
  if ok and type(value) == "boolean" then return value end
  return nil
end

-- Apply one command line; returns true when it was understood.
function Aim.command(state, g, line, now)
  local mode = type(line) == "string" and line:match("^usemouse (%a+)%s*$")
  if mode ~= "on" and mode ~= "off" then
    state.error = "bad_command"
    return false
  end
  state.commands = state.commands + 1
  local ok, err = pcall(function()
    g.SetConfigOption({ Name = "UseMouse", Value = mode == "on" })
    if type(g.UpdateConfigOptionCache) == "function" then g.UpdateConfigOptionCache() end
  end)
  state.applied, state.appliedAt = mode, now
  state.error = (not ok) and tostring(err):gsub("%s", "_"):sub(1, 80) or nil
  return ok
end

function Aim.line(state, g)
  local value = Aim.read(g)
  return ("useMouse=%s applied=%s appliedAt=%s commands=%d error=%s"):format(
    value == nil and "unknown" or tostring(value), state.applied,
    state.appliedAt and ("%.3f"):format(state.appliedAt) or "none", state.commands, state.error or "none")
end

-- Read and remove the command file, write the state file at most every 0.5 s.
-- readOnly (the guest probe): no command file, only the readback. The guest's
-- default-deny gate refuses SetConfigOption UseMouse and counts it in
-- gatePersist, so the guest is never switched.
function Aim.step(state, g, root, now, io_, readOnly)
  io_ = io_ or io
  local file = (not readOnly) and io_.open(root .. "dual-aim.txt", "rb") or nil
  if file then
    local text = file:read("*a") or ""
    file:close()
    os.remove(root .. "dual-aim.txt")
    for line in text:gmatch("[^\r\n]+") do Aim.command(state, g, line, now) end
    state.nextState = 0
  end
  if now >= state.nextState then
    state.nextState = now + 0.5
    local out = io_.open(root .. "dual-aim-state.txt", "w")
    if out then out:write(Aim.line(state, g), "\n"); out:close() end
  end
end

return Aim
