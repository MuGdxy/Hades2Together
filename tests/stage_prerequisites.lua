-- texlua tests/stage_prerequisites.lua "<retail Content/Scripts>" "<prepared Moros package>"
local scripts, packageRoot = assert(arg[1]), assert(arg[2])

local function read(path)
  local file = assert(io.open(path, "r"))
  local text = file:read("*a")
  file:close()
  return (text:gsub("\r\n", "\n"))
end

local stage = read(packageRoot .. "/Content/Scripts/RoomLogic.lua")
local bootstrap = assert(stage:match("(local stagePrerequisitesApplied = false.-)\nlocal stageInitialized"))
local dora = read(scripts .. "/NPCData_Dora.lua")
assert(dora:find("DoraFirstMeeting =", 1, true))
local threshold = assert(dora:match("DoraAboutShades01%s*=.-GameStateRequirements%s*=%s*{%s*(%b{})"))
local requirement = assert(load("return " .. threshold, "retail Dora threshold"))()
assert(requirement.Value == 4 and requirement.Path[3] == "NPC_Dora_01")

local state = {
  Resources = {}, LifetimeResourcesGained = {}, LifetimeResourcesSpent = {}, UseRecord = {},
  NPCInteractions = {}, EnemyKills = {}, TextLinesRecord = {}, QuestStatus = { QuestUnlockMoros = "Complete" },
}
local run = { ResourcesGained = {}, ResourcesSpent = {}, UseRecord = {}, BiomeUseRecord = {},
  CurrentRoom = { UseRecord = {} }, TextLinesRecord = {} }
local savesAllowed = true
local function noop() end
local stock = {
  GameState = state, CurrentRun = run, EnemyData = { NPC_Dora_01 = {} }, ObstacleData = {},
  ConsumableData = {}, ResourceData = { MetaCurrency = {}, GiftPoints = {} },
  TextLinesCache = { DoraFirstMeeting = {} },
  GetConfigOptionValue = function() return savesAllowed end,
  Import = noop, IsEmpty = function(value) return value == nil or next(value) == nil end,
  round = function(value) return value end, thread = noop, CheckObjectiveSet = noop,
  QuestCashedOutPresentation = noop, StopFlashing = noop, ModifyTextBox = noop, SetAlpha = noop, SetAnimation = noop,
}
stock._G = stock
setmetatable(stock, { __index = _G })

local function loadStockFunction(module, name)
  local source = read(scripts .. "/" .. module .. ".lua")
  local body = assert(source:match("(function " .. name .. "%s*%b()%s.-\nend)"), name)
  assert(load(body, "retail " .. name, "t", stock))()
end
loadStockFunction("RequirementsLogic", "IsGameStateEligible")
for _, name in ipairs({ "AddResource", "GetResourceAmount", "SpendResource" }) do
  loadStockFunction("ResourceLogic", name)
end
loadStockFunction("QuestLogLogic", "CashOutQuest")
loadStockFunction("InteractLogic", "RecordUse")

local apply = assert(load(bootstrap .. "\nreturn applyStagePrerequisites", "packaged bootstrap", "t", stock))()
assert(not pcall(apply) and next(state.Resources) == nil, "save-enabled scope was mutated")
savesAllowed = false
stock.TextLinesCache.DoraFirstMeeting = nil
assert(not pcall(apply) and next(state.Resources) == nil and next(state.UseRecord) == nil,
  "unknown runtime key must reject the entire seed")
stock.TextLinesCache.DoraFirstMeeting = {}
apply()
assert(stock.GetResourceAmount("MetaCurrency") == 100 and stock.GetResourceAmount("GiftPoints") == 0)
assert(state.TextLinesRecord.DoraFirstMeeting and not run.TextLinesRecord.DoraFirstMeeting)
assert(not stock.IsGameStateEligible(nil, { requirement }), "preset already met the retail count threshold")

local reportEnv = {
  rom = { game = stock }, config = {},
  import = function(path)
    if path == "protocol/session.lua" then return { capacity = function() return 0 end } end
    return { states = function() return {} end }
  end,
}
setmetatable(reportEnv, { __index = _G })
local StageReport = assert(load(read("tools/stages/stage-report.lua"), "stage-report", "t", reportEnv))()
local function receipt()
  local parts = {}
  local report = { write = function(_, ...) for _, part in ipairs({ ... }) do parts[#parts + 1] = part end end }
  StageReport.write(report, { ReadActors = function() return { heroes = {} } end })
  return table.concat(parts)
end
local before = receipt()
assert(before:find("stagePrerequisite=uses key=NPC_Dora_01 requested=3 seeded=3 current=3 run=0", 1, true))
assert(before:find("stagePrerequisite=dialogue key=DoraFirstMeeting requested=true seeded=true current=true run=false", 1, true))
assert(before:find("lifetimeSeeded=100 lifetimeCurrent=100 runGained=0 runSpent=0", 1, true))

stock.RecordUse(566832, "NPC_Dora_01")
assert(stock.IsGameStateEligible(nil, { requirement }), "one stock use did not satisfy the real count threshold")
assert(stock.SpendResource("MetaCurrency", 1, "test", { SkipQuestStatusCheck = true }))
-- Use the installed button callback and prove its independent stock grant.
local quest = read(scripts .. "/QuestData.lua")
local reward, amount = quest:match('QuestUnlockMoros%s*=.-RewardResourceName%s*=%s*"([^"]+)".-RewardResourceAmount%s*=%s*(%d+)')
assert(reward == "GiftPoints" and tonumber(amount) == 1)
local screen = { JustCashedOutFormat = {}, Components = { RewardText = {}, RewardClaimedIcon = {} } }
stock.CashOutQuest(screen, { Data = { Name = "QuestUnlockMoros", RewardResourceName = reward, RewardResourceAmount = 1 } })
apply() -- No reseeding during the same launch.
local after = receipt()
assert(after:find("stagePrerequisite=uses key=NPC_Dora_01 requested=3 seeded=3 current=4 run=1", 1, true))
assert(after:find("seeded=100 current=99 lifetimeSeeded=100 lifetimeCurrent=100 runGained=0 runSpent=1", 1, true))
assert(state.QuestStatus.QuestUnlockMoros == "CashedOut" and stock.GetResourceAmount("GiftPoints") == 1)
print("Prepared count 3 is below the installed Dora threshold; one installed RecordUse crosses to 4. Stock spend and quest grant are independent.")
