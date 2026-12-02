-- Offline acceptance probes. Run from repo root with luatex --luaonly.
-- Optional first argument is the retail Content/Scripts directory.
local scripts = arg[1] or "C:/Program Files (x86)/Steam/steamapps/common/Hades II/Content/Scripts"
local function importModule(path)
  return assert(loadfile("src/" .. path, "t", setmetatable({
    import = function(child) return importModule(child) end,
  }, { __index = _G })))()
end
local Gate = importModule("hack/guest_gate.lua")
local GateStatus = importModule("hack/guest_gate_status.lua")
local View = importModule("client/view.lua")
local Puppet = importModule("hack/puppet.lua")
local failed = 0
local function check(label, expected, actual)
  local ok = expected == actual
  print(("%s %s expected=%s actual=%s"):format(ok and "PASS" or "FAIL", label, tostring(expected), tostring(actual)))
  if not ok then failed = failed + 1 end
end
-- Load complete, unmodified top-level functions from the installed game
-- without importing the engine's callback registration code.
local function retail(g, file, name)
  local f = assert(io.open(scripts .. "/" .. file, "r"))
  local body = ("\n" .. f:read("*a")):match("\n(function " .. name .. "%s*%b().-\nend)%s")
  f:close()
  assert(load(assert(body, name), "@" .. file .. "/" .. name, "t", g))()
end
local noop = function() end
local previous = { RoomCreations = {} }
local g = setmetatable({
  CurrentRun = { RoomCreations = {}, CurrentRoom = previous, BiomeDepthCache = 1,
    Hero = { Health = 30, ObjectId = 1, InvulnerableFlags = {} }, TotalDamageTaken = 0 },
  RoomData = { BaseRoom = { MetaRewardStandSpawnChance = 0, MetaRewardStandSpawnChanceIncreasePerChamber = 0 },
    F_Combat01 = { Name = "F_Combat01" } },
  GameState = { QuestStatus = {}, QuestsCompleted = {} }, SessionState = {}, SessionMapState = {},
  SetInvulnerable = noop, SetVulnerable = noop, IsEmpty = function(t) return next(t) == nil end,
  IsInputAllowed = function() return true end, GetConfigOptionValue = function() return false end,
  ConfigOptionCache = {}, MapState = { ActiveObstacles = {}, RoomRequiredObjects = {} }, AttachLua = noop,
  QuestOrderData = { "Eligible" }, QuestData = { Eligible = { Name = "Eligible" } },
  IsGameStateEligible = function() return true end,
  DeepCopyTable = function(t) local r = {}; for k,v in pairs(t) do r[k] = v end; return r end,
  LoadMap = noop, thread = function(fn) fn() end, StartRoom = noop,
}, { __index = _G })
local draws = 0
g.GetGlobalRng = function() return { Random = function() draws = draws + 1; return 0.5 end } end
retail(g, "RunLogic.lua", "RoomInit")
retail(g, "RunLogic.lua", "CreateRoom")
retail(g, "RandomLogic.lua", "RandomChance")
retail(g, "QuestLogLogic.lua", "CheckQuestStatus")
retail(g, "InteractLogic.lua", "SacrificeHealth")
retail(g, "WeaponLogic.lua", "CheckAutoSprint")
retail(g, "CombatLogic.lua", "SetPlayerInvulnerable")
retail(g, "CombatLogic.lua", "SetPlayerVulnerable")
retail(g, "RunLogic.lua", "SetupObstacle")
local state = Gate.new()
Gate.install(state, g, "initial")
Gate.follow(state, g, "F_Combat01")
check("run room creation count", 0, g.CurrentRun.RoomCreations.F_Combat01 or 0)
check("departing room creation count", 0, previous.RoomCreations.F_Combat01 or 0)
check("guest global RNG draws", 0, draws)
g.CheckQuestStatus({ Silent = true })
check("eligible quest completion", nil, g.GameState.QuestStatus.Eligible)
g.StartRoom(g.CurrentRun, g.CurrentRun.CurrentRoom)
assert(g.CurrentRun.Hero.InvulnerableFlags.H2TGuest)
g.CheckAutoSprint()
check("first dash persisted preference", nil, g.GameState.SprintAutoHoldDetected)
g.SacrificeHealth({ SacrificeHealth = 3, DeductHealth = true, Silent = true })
check("guarded hero HP", 30, g.CurrentRun.Hero.Health)
-- Start with a map-placed, initialized fountain, as in RoomLogic OnAnyLoad.
g.SetupObstacle({ Name = "HealthFountain", BlockExitUntilUsed = true, ObjectId = 42 })
g.GetName = function() return "HealthFountain" end
g.IdExists = function(a) return a.Id == 42 end
g.Activate = noop
local fountain = Puppet.ensure(Puppet.new(), g, { k = "1:3", c = "obj", n = "HealthFountain", id = 42 }, 1)
assert(fountain.native)
check("native puppet in required registry", false, g.MapState.RoomRequiredObjects[fountain.id] ~= nil)
Gate.uninstall(state, g)
check("restored BlockSpawns", nil, g.SessionState.BlockSpawns)
check("restored BlockHeroDeath", nil, g.SessionState.BlockHeroDeath)
Gate.install(state, g, "reload")
local lines = {}
GateStatus.lines(state, g, lines)
check("first installation order after reload", true, table.concat(lines):find("installedBeforeStartRoom=true", 1, true) ~= nil)

-- Normal room transition. At t=0.11, rendering trails the newest sample.
local view = View.new()
local function sample(tick, inst, name)
  return { t = "snap2", v = 2, tick = tick, time = tick * 0.05,
    ack = {0}, hud = {false}, ents = {}, room = {inst = inst, name = name, combat = false, exits = false} }
end
for i = 1, 3 do
  local msg = sample(i, i == 3 and 2 or 1, i == 3 and "B" or "A")
  View.snapshot(view, msg, msg.time)
end
check("already on B during interpolation", nil, View.update(view, {}, 0.16, 1, 1, "B"))
check("instance monotonicity", nil, View.snapshot(view, sample(4, 1, "A"), 0.20))
print(("Failed invariants: %d"):format(failed))
os.exit(failed == 0 and 0 or 1)
