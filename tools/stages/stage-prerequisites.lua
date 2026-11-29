-- Inserted only into a disposable package's initial stock script.
local stagePrerequisitesApplied = false

local function applyStagePrerequisites()
  if stagePrerequisitesApplied then return end
  assert(GetConfigOptionValue({ Name = "AllowSaveLoad" }) == false,
    "Stage prerequisites require /AllowSaveLoad=false")
  assert(GameState and GameState.H2TStagePrerequisites == nil,
    "Stage prerequisites require a fresh profile")

  local rows = {
__H2T_PREREQUISITES__
  }
  local fields = {
    resource = "Resources", uses = "UseRecord", ["enemy-kills"] = "EnemyKills",
    ["npc-conversations"] = "NPCInteractions", dialogue = "TextLinesRecord", ["world-upgrade"] = "WorldUpgradesAdded",
  }
  -- Validate all subjects before setting any starting value.
  for _, row in ipairs(rows) do
    local key = row.key
    local valid
    if row.kind == "resource" then
      local resource = ResourceData[key]
      valid = resource and not resource.RunResource
    elseif row.kind == "dialogue" then
      valid = TextLinesCache and TextLinesCache[key]
    elseif row.kind == "world-upgrade" then
      valid = WorldUpgradeData and WorldUpgradeData[key] and type(UnlockWorldUpgrade) == "function"
        and type(GameState.WorldUpgrades) == "table" and type(GameState.WorldUpgradesViewed) == "table"
        and type(GameState.WorldUpgradesRevealed) == "table"
    elseif row.kind == "uses" then
      valid = EnemyData[key] or ObstacleData[key] or ConsumableData[key]
    else
      valid = EnemyData[key]
    end
    row.field = fields[row.kind]
    assert(valid and type(GameState[row.field]) == "table",
      "Unsupported retail stage prerequisite: " .. row.kind .. ":" .. key)
  end

  for _, row in ipairs(rows) do
    local key = row.key
    local record = GameState[row.field]
    -- Lua treats zero as true. Keep the stock absent-entry representation.
    if row.kind == "world-upgrade" then
      UnlockWorldUpgrade(key)
    else
      record[key] = row.requested ~= 0 and row.requested or nil
    end
    row.seeded = record[key] or 0
    if row.kind == "resource" then
      local gained, spent = GameState.LifetimeResourcesGained, GameState.LifetimeResourcesSpent
      gained[key] = math.max(gained[key] or 0, row.requested + (spent[key] or 0))
      row.lifetimeSeeded = gained[key]
    end
  end
  GameState.H2TStagePrerequisites = rows
  stagePrerequisitesApplied = true
end
