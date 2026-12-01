-- texlua tests/guardian_typhon_reward.lua "<retail Content/Scripts>" "<prepared Guardian stage>"
package.path = "./src/?.lua;" .. package.path
local Guardian = dofile("tools/stages/guardian-scope.lua")
local scripts, packageRoot = assert(arg[1]), assert(arg[2])

local function read(path)
  local f = assert(io.open(path, "rb"))
  local text = f:read("*a")
  f:close()
  return (text:gsub("\r\n", "\n"))
end

local function original(env, file, name)
  local body = assert(read(scripts .. "/" .. file .. ".lua"):match("(\nfunction " .. name .. "%b().-\nend)\n"))
  assert(load(body, file .. "." .. name, "t", env))()
end

local function bootstrap(env)
  local run = read(packageRoot .. "/Content/Scripts/RunLogic.lua")
  local block = assert(run:match("(local stagePrerequisitesApplied = false.-)\nfunction StartNewGame"))
  return assert(load(block .. "\nreturn applyStagePrerequisites", "prepared prerequisites", "t", env))()
end

local data = read(scripts .. "/RoomDataQ.lua")
local roomBlock = assert(data:match("Q_Boss01%s*=%s*(%b{})"))
assert(roomBlock:find('OnRoomRewardSpawnedFunctionName = "CheckTyphonReward"', 1, true))
local options = assert(load("return " .. assert(roomBlock:match("OnRoomRewardSpawnedFunctionArgs%s*=%s*(%b{})"))))()
local gs = { WorldUpgrades = {}, WorldUpgradesViewed = {}, WorldUpgradesRevealed = {}, WorldUpgradesAdded = {},
  Resources = {}, LifetimeResourcesGained = {}, LifetimeResourcesSpent = {} }
local room = { Name = "Q_Boss01", H2TGuardianVariant = "Typhon" }
local env = setmetatable({
  GameState = gs, CurrentRun = { CurrentRoom = room }, MapState = { ActiveObstacles = {}, RoomRequiredObjects = {} },
  ResourceData = { MixerQBoss = {}, MixerMythic = {} }, RoomData = { Q_Boss01 = {
    OnRoomRewardSpawnedFunctionName = "CheckTyphonReward", OnRoomRewardSpawnedFunctionArgs = options } },
  ConsumableData = { MixerMythicDrop = {} },
  GetConfigOptionValue = function(args) assert(args.Name == "AllowSaveLoad"); return false end,
  wait = function() end, thread = function() end,
}, { __index = _G })
original(env, "GhostAdminLogic", "UnlockWorldUpgrade")
original(env, "PresentationBiomeQ", "CheckTyphonReward")
local apply = bootstrap(env)
env.WorldUpgradeData = {}
assert(not pcall(apply), "An unknown world upgrade was accepted")
assert(not gs.H2TStagePrerequisites and not next(gs.Resources))
local upgrade = assert(read(scripts .. "/WorldUpgradeData.lua"):match("WorldUpgradeStormStop%s*=%s*(%b{})"))
env.WorldUpgradeData.WorldUpgradeStormStop = assert(load("return " .. upgrade, "installed world upgrade", "t", env))()

local state, counter = {}, 0
local ctx = { run = env.CurrentRun, room = room, g = env }
local function monitor(name, ...)
  return Guardian.observeTyphonReward(state, env, name, ...)
end

local function create(id, name, cost, args)
  monitor("CreateConsumableItem", id, name, cost, args)
  local item = {Name=name,ObjectId=id,CanDuplicate=false}
  env.MapState.ActiveObstacles[id] = item
  env.MapState.RoomRequiredObjects[id] = item
  return item
end

-- The installed callback supplies its actual option table to the spawn.
-- A concurrently created namesake, with another origin, is deliberately present.
env.GiveRandomConsumables = function(args)
  assert(args.LootOptions == options.LootOptions and args.ForceToValidLocation and args.KeepCollision)
  counter = counter + 1
  create(501, "MixerMythicDrop", 0, {LootOptions = {}})
  create(502, args.LootOptions[1].Name, 0, args)
end

local function reward()
  monitor("CheckTyphonReward", room, options)
  env.CheckTyphonReward(room, options)
  monitor("CheckTyphonRewardReturned", room, options)
end
reward()
assert(counter == 0 and not gs.TyphonDefeatedWithStormStop and not Guardian.typhonReward(state, ctx))
apply()
assert(gs.WorldUpgradesAdded.WorldUpgradeStormStop and gs.WorldUpgrades.WorldUpgradeStormStop)
assert(gs.WorldUpgradesViewed.WorldUpgradeStormStop and not env.CurrentRun.WorldUpgradesAdded)
assert(not gs.TyphonDefeatedWithStormStop and not gs.Resources.MixerMythic)
local seededUpgrade
for _, prerequisite in ipairs(gs.H2TStagePrerequisites) do
  if prerequisite.kind == "world-upgrade" and prerequisite.key == "WorldUpgradeStormStop" then
    assert(not seededUpgrade)
    seededUpgrade = prerequisite
  end
end
assert(seededUpgrade and seededUpgrade.seeded == true)
reward()
local bonus = assert(Guardian.typhonReward(state, ctx))
assert(counter == 1 and gs.TyphonDefeatedWithStormStop and bonus.ObjectId == 502 and bonus ~= env.MapState.ActiveObstacles[501])
assert(not Guardian.typhonReward(state, {run=env.CurrentRun, room={}, g=env}))
assert(not Guardian.typhonReward(state, {run=env.CurrentRun, room=room, g={MapState={}}}))
reward()
assert(counter == 1 and Guardian.typhonReward(state, ctx) == bonus)
print("Installed UnlockWorldUpgrade seeds ownership, retains the unmet kill and empty balance; original CheckTyphonReward returns one exact required bonus and does not duplicate it.")
