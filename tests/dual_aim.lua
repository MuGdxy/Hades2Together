-- tools/dual/aim.lua: the attack direction readback of the dual probes (D044).
--   texlua tests/dual_aim.lua
local Aim = assert(loadfile("tools/dual/aim.lua"))()

local function eq(actual, expected, label)
  if actual ~= expected then
    error((label or "assert") .. ": expected " .. tostring(expected) .. ", got " .. tostring(actual), 2)
  end
end

local options, sets = { UseMouse = true }, 0
local angle = 45
local g = { CurrentRun = { Hero = { ObjectId = 7 }, WeaponsFiredRecord = { WeaponStaffSwing = 2 } } }
function g.SetConfigOption() sets = sets + 1 end
function g.GetConfigOptionValue(args) return options[args.Name] end
function g.GetAngle(args) assert(args.Id == 7); return angle end

eq(Aim.read(g), true, "read")
eq(Aim.read({}), nil, "no stock api")
eq(Aim.firedCount(g), 2, "fired")

-- An in-memory io.
local files = {}
local fakeIo = {}
function fakeIo.open(path, mode)
  local parts = {}
  if mode == "a" then parts[1] = files[path] or "" end
  return { write = function(_, ...) for _, v in ipairs({ ... }) do parts[#parts + 1] = v end end,
    close = function() files[path] = table.concat(parts) end }
end

-- Authority: readback only; trueSteps counts steps that saw UseMouse true.
local state = Aim.new()
Aim.step(state, g, "R\\", 1.0, { io = fakeIo, modeLine = "aimMode useMouse=false" })
eq(files["R\\dual-aim-state.txt"], "useMouse=true steps=1 trueSteps=1 fires=0 aimMode useMouse=false\n", "state")
options.UseMouse = false
Aim.step(state, g, "R\\", 1.1, { io = fakeIo })
eq(files["R\\dual-aim-state.txt"]:sub(1, 15), "useMouse=true s", "throttled 0.5 s")
Aim.step(state, g, "R\\", 1.6, { io = fakeIo })
eq(files["R\\dual-aim-state.txt"], "useMouse=false steps=3 trueSteps=1 fires=0 aimMode=none\n", "after")
eq(sets, 0, "the probe never sets a config option")
eq(files["R\\dual-ownfire.tsv"], nil, "no fire log without own")

-- Guest: a growth of WeaponsFiredRecord logs, SETTLE (0.1) wall seconds
-- later, the facing at the count, the authority facing the own seat last saw
-- and the settled facing.
local guest, own = Aim.new(), { authA = 50 }
Aim.step(guest, g, "G\\", 2.0, { io = fakeIo, own = own, clock = 100.5 })
eq(files["G\\dual-ownfire.tsv"], nil, "first step: baseline only")
g.CurrentRun.WeaponsFiredRecord.WeaponStaffSwing = 3
Aim.step(guest, g, "G\\", 2.05, { io = fakeIo, own = own, clock = 100.55 })
eq(files["G\\dual-ownfire.tsv"], nil, "not settled yet")
angle = 60 -- the fire's own turn lands after the count
own.authA = nil
g.CurrentRun.WeaponsFiredRecord.WeaponStaffSwing2 = 1
Aim.step(guest, g, "G\\", 2.1, { io = fakeIo, own = own, clock = 100.60 })
eq(files["G\\dual-ownfire.tsv"], nil, "0.05 s: still pending")
angle = 400
Aim.step(guest, g, "G\\", 2.2, { io = fakeIo, own = own, clock = 100.66 })
eq(files["G\\dual-ownfire.tsv"], "fire\t100.550\t45.0\t50.0\t3\t40.0\n", "first settled")
Aim.step(guest, g, "G\\", 2.3, { io = fakeIo, own = own, clock = 100.71 })
eq(files["G\\dual-ownfire.tsv"], "fire\t100.550\t45.0\t50.0\t3\t40.0\nfire\t100.600\t60.0\tnone\t4\t40.0\n", "second fire")
eq(guest.fires, 2, "fires")

print("dual_aim ok")
