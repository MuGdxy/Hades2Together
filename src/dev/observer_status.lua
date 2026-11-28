local Bridge = import("dev/bridge.lua")
local Nameplates = import("hack/nameplates.lua")

local ObserverStatus = {}

local function actorLines(lines, label, actors)
  for _, actor in ipairs(actors) do
    lines[#lines + 1] = Bridge.actorLine(label, actor)
  end
end

local function questLines(lines, room)
  for _, quest in ipairs(room.quests or {}) do
    if quest.status ~= "Locked" or quest.quest == "QuestUnlockMoros" or quest.settlement then
      local settlement = quest.settlement and " settlement=" .. quest.settlement or ""
      lines[#lines + 1] = ("quest=%s status=%s resource=%s amount=%d%s"):format(
        quest.quest, quest.status, quest.resource, quest.amount, settlement)
      for _, receipt in ipairs(quest.receipts or {}) do
        lines[#lines + 1] = ("questCredit=%s seat=%d status=%s resource=%s amount=%d"):format(
          quest.quest, receipt.seat, receipt.status, quest.resource, quest.amount)
      end
    end
  end
  local resources = {}
  for resource in pairs(room.questBalances or {}) do resources[#resources + 1] = resource end
  table.sort(resources)
  for _, resource in ipairs(resources) do
    for _, row in ipairs(room.questBalances[resource]) do
      lines[#lines + 1] = ("questBalance=%s seat=%d amount=%d"):format(resource, row.seat, row.amount)
    end
  end
end

local function roomLines(lines, room)
  if not room then
    lines[#lines + 1] = "room=unavailable"
    return
  end
  lines[#lines + 1] = "room=" .. room.name .. " id=" .. room.id
    .. " leaving=" .. tostring(room.leaving) .. " exitsUnlocked=" .. tostring(room.exitsUnlocked)
  local encounter = room.encounter
  lines[#lines + 1] = encounter and ("encounter=" .. encounter.name .. " id=" .. encounter.id
    .. " completed=" .. tostring(encounter.completed)) or "encounter=unavailable"

  if not room.exits then
    lines[#lines + 1] = "doors=unavailable"
  elseif #room.exits == 0 then
    lines[#lines + 1] = "doors=none"
  else
    for _, door in ipairs(room.exits) do
      local destination = door.destination and " destination=" .. door.destination or ""
      lines[#lines + 1] = "door id=" .. door.id .. " readyToUse=" .. tostring(door.readyToUse)
        .. " inUse=" .. tostring(door.inUse) .. destination
    end
  end

  for _, reward in ipairs(room.rewards or {}) do
    local object = reward.objectId and " objectId=" .. reward.objectId or ""
    if reward.x ~= nil and reward.y ~= nil then object = object .. " x=" .. reward.x .. " y=" .. reward.y end
    if reward.hostUseTarget ~= nil then object = object .. " hostUseTarget=" .. tostring(reward.hostUseTarget) end
    lines[#lines + 1] = "reward id=" .. reward.id .. " kind=" .. reward.kind
      .. " encounterId=" .. reward.encounterId .. object
  end
  for _, line in ipairs(Bridge.claimLines(room.rewards)) do lines[#lines + 1] = line end
  questLines(lines, room)
  for _, line in ipairs(room.hubRows or {}) do lines[#lines + 1] = line end
end

function ObserverStatus.format(snapshot, player)
  local lines = { "control=observer", "Read-only observer" }
  if player then
    lines = { "control=play", "connection=" .. player.connection, "sentSeq=" .. player.sentSeq }
    if player.seat then lines[#lines + 1] = "seat=" .. player.seat end
    if player.reason then lines[#lines + 1] = "reason=" .. player.reason:gsub("[%c]", " ") end
    if player.questFeedback then lines[#lines + 1] = player.questFeedback end
    if player.walletResult then lines[#lines + 1] = player.walletResult.line end
  end
  if snapshot then
    lines[#lines + 1] = string.format("tick=%.0f", snapshot.tick)
    roomLines(lines, snapshot.room)
    if #snapshot.heroes == 0 then
      lines[#lines + 1] = "hero=unavailable"
    end
    if #snapshot.enemies == 0 then
      lines[#lines + 1] = "enemies=none"
    end
    actorLines(lines, "hero", snapshot.heroes)
    actorLines(lines, "enemy", snapshot.enemies)
  else
    lines[#lines + 1] = "snapshot=waiting"
  end
  if player and snapshot then Nameplates.write(player.nameplates, snapshot.heroes, lines) end
  -- Readers only display a complete report if they race a Windows file write.
  lines[#lines + 1] = "observerStatus=complete"
  return table.concat(lines, "\n") .. "\n"
end

function ObserverStatus.publish(snapshot, player)
  local text = ObserverStatus.format(snapshot, player)
  local report, openError = io.open(Bridge.controlRoot() .. "\\status.txt", "wb")
  if not report then
    return nil, openError
  end
  local written, writeError = report:write(text)
  local closed, closeError = report:close()
  if not written or not closed then
    return nil, writeError or closeError
  end
  return true
end

return ObserverStatus
