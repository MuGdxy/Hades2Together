-- env cage (test package, doorfid part 2): a Fields room's reward cages are
-- opened one at a time through their stock use (StartFieldsEncounter, run in
-- a game thread), never while a cage encounter runs; CageProgress counts
-- total/started/done from CurrentRoom.CageRewards (what trio env clear reads).
--   lua tests/env_cage.lua
local root = (arg and arg[0] or ""):match("^(.*)[/\\]tests[/\\]env_cage%.lua$") or "."
local environment = setmetatable({}, { __index = _G })
local modules = {}
function environment.import(path)
  if not modules[path] then
    local file = path:match("^test/(.*)$")
    modules[path] = assert(loadfile(file and (root .. "/tools/testpkg/" .. file) or (root .. "/src/" .. path), "t", environment))()
  end
  return modules[path]
end
local function eq(actual, expected, label)
  if actual ~= expected then error((label or "assert") .. ": expected " .. tostring(expected) .. ", got " .. tostring(actual), 2) end
end

-- A stock world double: three cages, the stock StartFieldsEncounter marks the encounter started.
local started = {}
local stock = { MapState = { ActiveObstacles = {} } }
local encounters = { { Name = "CageA" }, { Name = "CageB" }, { Name = "CageC" } }
stock.CurrentRun = { CurrentRoom = { Name = "H_Combat04", CageRewards = {
  { RewardType = "Boon", Encounter = encounters[1] }, { RewardType = "MaxHealthDrop", Encounter = encounters[2] },
  { RewardType = "RoomMoneyDrop", Encounter = encounters[3] } } } }
for i, encounter in ipairs(encounters) do
  local id = 700 + i
  stock.MapState.ActiveObstacles[id] = { ObjectId = id, Name = "FieldsRewardCage", OnUsedFunctionName = "StartFieldsEncounter", Encounter = encounter }
end
stock.MapState.ActiveObstacles[900] = { ObjectId = 900, Name = "Breakable_H" }
function stock.thread(fn, ...) return fn(...) end
function stock.StartFieldsEncounter(cage)
  started[#started + 1] = cage.ObjectId
  cage.Encounter.InProgress, cage.Encounter.Completed = true, false
end
environment.rom = { game = stock }
local Session = environment.import("protocol/session.lua")
local Authority = environment.import("test/authority.lua")
local session = Session.new("serve")
local game = setmetatable({ session = session }, { __index = Authority.methods })

local p = game:CageProgress()
eq(p.total, 3); eq(p.started, 0); eq(p.done, 0)
eq(game:OpenCage(), 701, "the lowest unopened cage first")
eq(started[1], 701, "through the stock StartFieldsEncounter")
local id, reason = game:OpenCage()
eq(id, nil); eq(reason, "a cage encounter is running", "one cage encounter at a time")
encounters[1].InProgress, encounters[1].Completed = false, true
eq(game:OpenCage(), 702)
encounters[2].InProgress, encounters[2].Completed = false, true
eq(game:OpenCage(), 703)
encounters[3].InProgress, encounters[3].Completed = false, true
p = game:CageProgress()
eq(p.started, 3); eq(p.done, 3, "every cage encounter completed")
id, reason = game:OpenCage()
eq(reason, "no unopened cage")
-- The console line.
local reply = Authority.env({ session = session }, { "env", "cage" }, { game = game })
eq(reply, "ERR env cage no unopened cage")
-- A room without cages.
stock.CurrentRun.CurrentRoom = { Name = "F_Combat01" }
eq(game:CageProgress(), nil)
eq(select(2, game:OpenCage()), "no reward cages in this room")
print("env_cage ok")
