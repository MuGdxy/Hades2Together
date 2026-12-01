-- tools/dual/aim.lua: the stock UseMouse switch and readback for h2t.ps1 bots.
--   texlua tests/dual_aim.lua
local Aim = assert(loadfile("tools/dual/aim.lua"))()

local function eq(actual, expected, label)
  if actual ~= expected then
    error((label or "assert") .. ": expected " .. tostring(expected) .. ", got " .. tostring(actual), 2)
  end
end

-- Stock config option semantics: SetConfigOption stores, GetConfigOptionValue
-- reads, UpdateConfigOptionCache copies into ConfigOptionCache.
local options, cacheUpdates = { UseMouse = true }, 0
local g = {}
function g.SetConfigOption(args) options[args.Name] = args.Value end
function g.GetConfigOptionValue(args) return options[args.Name] end
function g.UpdateConfigOptionCache() cacheUpdates = cacheUpdates + 1 end

eq(Aim.read(g), true, "read")
eq(Aim.read({}), nil, "no stock api")

-- An in-memory io for the command and state files.
local files = {}
local fakeIo = {}
function fakeIo.open(path, mode)
  if mode:sub(1, 1) == "r" then
    if not files[path] then return nil end
    return { read = function() return files[path] end, close = function() end }
  end
  local parts = {}
  return { write = function(_, ...) for _, v in ipairs({ ... }) do parts[#parts + 1] = v end end,
    close = function() files[path] = table.concat(parts) end }
end
local removed = {}
local realRemove = os.remove
os.remove = function(path) removed[#removed + 1] = path; files[path] = nil end

local state = Aim.new()
Aim.step(state, g, "R\\", 1.0, fakeIo)
eq(files["R\\dual-aim-state.txt"], "useMouse=true applied=none appliedAt=none commands=0 error=none\n", "initial state")

files["R\\dual-aim.txt"] = "usemouse off\r\n"
Aim.step(state, g, "R\\", 1.1, fakeIo)
eq(options.UseMouse, false, "set off")
eq(cacheUpdates, 1, "cache updated")
eq(removed[1], "R\\dual-aim.txt", "command file removed")
eq(files["R\\dual-aim.txt"], nil)
-- A command writes the state at once (not after the 0.5 s throttle).
eq(files["R\\dual-aim-state.txt"], "useMouse=false applied=off appliedAt=1.100 commands=1 error=none\n", "after off")

files["R\\dual-aim.txt"] = "usemouse on\nbogus\n"
Aim.step(state, g, "R\\", 1.2, fakeIo)
eq(options.UseMouse, true, "set on")
eq(files["R\\dual-aim-state.txt"], "useMouse=true applied=on appliedAt=1.200 commands=2 error=bad_command\n", "bad line")

-- Throttle: no new state write within 0.5 s, then one.
files["R\\dual-aim-state.txt"] = "old"
Aim.step(state, g, "R\\", 1.3, fakeIo)
eq(files["R\\dual-aim-state.txt"], "old", "throttled")
Aim.step(state, g, "R\\", 1.71, fakeIo)
eq(files["R\\dual-aim-state.txt"] ~= "old", true, "written again")

-- A failing stock call is reported, not raised.
local broken = { GetConfigOptionValue = g.GetConfigOptionValue,
  SetConfigOption = function() error("no config") end }
local s2 = Aim.new()
eq(Aim.command(s2, broken, "usemouse off", 2.0), false, "failure returned")
eq(s2.error ~= nil and s2.error:find("no_config", 1, true) ~= nil, true, "error recorded")

-- readOnly (the guest probe): the command file is left alone, only the readback.
local s3 = Aim.new()
files["R\\dual-aim.txt"] = "usemouse off\n"
options.UseMouse = true
Aim.step(s3, g, "R\\", 3.0, fakeIo, true)
eq(options.UseMouse, true, "read only: not switched")
eq(files["R\\dual-aim.txt"], "usemouse off\n", "read only: command file kept")
eq(files["R\\dual-aim-state.txt"], "useMouse=true applied=none appliedAt=none commands=0 error=none\n", "read only state")

os.remove = realRemove
print("dual_aim ok")
