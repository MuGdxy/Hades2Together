-- Offline negative controls for the gatefix review. From repo root:
-- luatex --luaonly tests/challenge_guest_gate_recheck.lua [Content/Scripts]
local scripts = arg[1] or "C:/Program Files (x86)/Steam/steamapps/common/Hades II/Content/Scripts"
local modules = {}
local function importModule(path)
  if not modules[path] then
    local env = setmetatable({ import = function(child) return importModule(child) end }, { __index = _G })
    modules[path] = assert(loadfile("src/" .. path, "t", env))()
  end
  return modules[path]
end
local Gate = importModule("hack/guest_gate.lua")
local Client = importModule("client/connection.lua")
local Puppet = importModule("hack/puppet.lua")
local View = importModule("client/view.lua")
local failures = 0
local function check(label, actual, expected)
  local ok = actual == expected
  print(("%s %s expected=%s actual=%s"):format(ok and "PASS" or "FAIL", label, tostring(expected), tostring(actual)))
  if not ok then failures = failures + 1 end
end
local hero = { ObjectId = 1, Health = 30, InvulnerableFlags = { H2TGuest = true }, WeaponDataOverride = {},
  HeroTraitValuesCache = { OnWeaponFiredFunctions = {} } }
local room = { Name = "F_Combat01" }
local noop = function() end
local g = setmetatable({
  CurrentRun = { Hero = hero, CurrentRoom = room, WeaponsFiredRecord = {} },
  GameState = { WeaponsFiredRecord = {} }, MapState = {},
  StartRoom = noop, RequestSave = noop, SetupHeroObject = function() error("hero setup failed") end,
  WeaponData = { WeaponStaffSwing = { Name = "WeaponStaffSwing" } },
  CheckPlayerOnFirePowers = noop, CheckDamageOnFire = noop, GetManaCost = function() return 0 end,
  thread = noop, IdExists = function() return true end,
}, { __index = _G })
local state = Gate.new()
Gate.install(state, g, "test")
local f = assert(io.open(scripts .. "/CombatLogic.lua", "r"))
local callback = assert(f:read("*a"):match("\nOnWeaponFired{%s*(function%s*%b().-\n\tend)\n}"))
f:close()
local fired = assert(load("return " .. callback, "@CombatLogic.lua/OnWeaponFired", "t", g))()
fired({ name = "WeaponStaffSwing", OwnerTable = hero })
check("one shot: GameState records", g.GameState.WeaponsFiredRecord.WeaponStaffSwing or 0, 0)
check("one shot: CurrentRun records", g.CurrentRun.WeaponsFiredRecord.WeaponStaffSwing or 0, 0)
g.StartRoom(g.CurrentRun, room)
assert(state.failures.SetupHeroObject:find("hero setup failed", 1, true))
local sent
local client = { playerId = 2, socket = { gettime = os.clock }, sendRoomReady = function(_, inst) sent = inst; return true end }
client.loadedRoom = { inst = 1, name = room.Name, g = g }
Client.checkRoomReady(client)
check("ready after hero setup error", sent, nil)
-- The second case starts from a genuinely ready old instance.
state.failures.SetupHeroObject = nil
g.SetupHeroObject = noop
g.StartRoom(g.CurrentRun, room)
client.roomReadyInst, sent = 1, nil
client.loadedRoom = { inst = 2, name = room.Name, g = g }
Client.checkRoomReady(client)
check("second instance acknowledged with first room marker", sent, nil)

state.hashBaseline = Gate.digest(g)
hero.Health = 0
hero.IsDead = true
room.ExitsUnlocked = true
check("audit sees loss of HP, death or unlocking", #Gate.audit(state, g) > 0, true)

local plate = { label = { id = 14, text = "Previous", attachedTo = 12 }, id = 12 }
Puppet.label(Puppet.new(), g, plate, nil)
check("absent name cleared", plate.label == nil, true)

-- A coroutine or another installed observer may retain a callable.
local captured = g.RequestSave
Gate.uninstall(state, g)
check("retained wrapper callable after uninstall", pcall(captured), true)
-- Schema of Gate.new at a345142, before the first follow.
local previous = { installed = false, originals = {}, wrappers = {}, rejected = {}, stock = {},
  seq = 0, startRoom = 0, steps = {}, failures = {}, log = {} }
g.RoomData = { B = { Name = "B" } }
g.LoadMap = noop
Gate.install(previous, g, "hot reload")
local before = g.CurrentRun.CurrentRoom
local followed, err = pcall(Gate.follow, previous, g, "B")
check("hot reload from previous release follows", followed, true)
if not followed then
  print("Gate.follow error: " .. tostring(err))
  check("failed migrated follow kept original room", g.CurrentRun.CurrentRoom == before, true)
end
local view = View.new()
view.pendingClip = { ["1:7"] = { k = "anim", e = "1:7", clip = "MelinoeRun" } }
View.reset(view)
check("reconnect clears pending clips of old authority", next(view.pendingClip or {}) == nil, true)
os.exit(failures == 0 and 0 or 1)
