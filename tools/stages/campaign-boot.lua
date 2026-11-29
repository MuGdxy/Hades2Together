-- Retain the stock world identity on the authority instance across Lua reloads.
local CampaignBoot = {}

local function saveDisabled(stock)
  return type(stock.GetConfigOptionValue) == "function"
    and stock.GetConfigOptionValue({ Name = "AllowSaveLoad" }) == false
end

local function stockDefaults(stock, profile)
  local automatic = stock.GameData and stock.GameData.WorldUpgradeAutomaticUnlocks
  if type(automatic) ~= "table" then return end
  local allowed = {}
  for _, name in ipairs(automatic) do
    if profile.WorldUpgrades[name] ~= true or profile.WorldUpgradesAdded[name] ~= true then return end
    allowed[name] = true
  end
  for name in pairs(profile.WorldUpgrades) do
    if not allowed[name] then return end
  end
  for name in pairs(profile.WorldUpgradesAdded) do
    if not allowed[name] then return end
  end
  return #automatic
end

local function observe(game, stock)
  if game.campaignBoot then return game.campaignBoot end
  local profile = stock.GameState
  local room = game:ActiveRoom(stock)
  local generation = stock.SessionState and stock.SessionState.MapLoads
  local opening = stock.RoomData and stock.RoomData.F_Opening01
  if config.stageName ~= "Campaign" or not config.stageWorldId or not profile or not room
    or room.Name ~= "F_Opening01" or not opening or opening.GameStart ~= true
    or generation ~= 1 or not game:IsRoomReady(room.Name) or not saveDisabled(stock) then return end

  local defaults = stockDefaults(stock, profile)
  local fresh = profile.IllegalConversationModification ~= true
    and next(profile.RunHistory) == nil and next(profile.QuestStatus) == nil
    and next(profile.QuestsCompleted) == nil and defaults ~= nil
    and not profile.ReachedTrueEnding
  if fresh then
    game.campaignBoot = { profile = profile, generation = generation, stockWorldUpgrades = defaults }
    return game.campaignBoot
  end
end

function CampaignBoot.write(report, game)
  local stock = rom.game
  local boot = observe(game, stock)
  if not boot then return end
  report:write(("campaignBoot=%s source=new-game fresh=true map=F_Opening01 generation=%d illegal=false runs=0 questFlags=0 stockWorldUpgrades=%d nonDefaultWorldUpgrades=0 intact=%s\n")
    :format(config.stageWorldId, boot.generation, boot.stockWorldUpgrades,
      tostring(boot.profile == stock.GameState and saveDisabled(stock))))
end

function CampaignBoot.submit(campaign, game, verb, words)
  local stock = rom.game
  local boot = observe(game, stock)
  if not boot or boot.profile ~= stock.GameState or not saveDisabled(stock) then
    return nil, "campaign-world-unconfirmed"
  end
  return campaign.submit(game, verb, words)
end

return CampaignBoot
