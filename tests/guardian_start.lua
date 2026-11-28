-- Run with texlua tests/guardian_start.lua "<retail Content/Scripts>".
local function source(path)
  local file = assert(io.open(path, "r"))
  local text = file:read("*a")
  file:close()
  return text
end

local shrine = source(assert(arg[1]) .. "/ShrineLogic.lua")
local requirement = assert(shrine:match("(function IsBossDifficultyShrineUpgradeActive%b()%s.-\nend)"))
local encounter = { Name = "BossHecate01", EncounterType = "Boss" }
local run
local stock = {
  RoomData = { F_Boss01 = { LegalEncounters = { encounter.Name } } },
  EncounterData = { [encounter.Name] = encounter },
  GetConfigOptionValue = function() return false end,
  StartNewRun = function(previous, args)
    assert(previous == nil and args.RoomName == "F_Boss01" and args.StartingBiome == "F")
    assert(args.Encounter == encounter and args.StartingRoomOverrides.H2TGuardianVariant == "Hecate")
    run = { EnteredBiomes = 0, BiomeVisitOrder = {}, ForceNextEncounterData = args.Encounter }
    for key, value in pairs(args.RunOverrides or {}) do run[key] = value end
    return run
  end,
}
setmetatable(stock, { __index = _G })
local bootstrap = source("tools/stages/guardian-start.lua")
  :gsub("__H2T_GUARDIAN__", "Hecate"):gsub("__H2T_ENCOUNTER__", encounter.Name)
assert(load(bootstrap .. "\nreturn startGuardianStage", "Guardian", "t", stock))()("F_Boss01")
stock.CurrentRun, stock.GameState = run, { ShrineUpgrades = {} }
assert(load(requirement, "retail ShrineLogic", "t", stock))()
assert(not stock.IsBossDifficultyShrineUpgradeActive(), "normal direct-start enables the stock boss difficulty")
assert(run.EnteredBiomes == 1 and #run.BiomeVisitOrder == 1 and run.BiomeVisitOrder[1] == "F")
assert(run.ForceNextEncounterData == nil)
print("Guardian starts in one actual biome with the normal retail boss difficulty.")
