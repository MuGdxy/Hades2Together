local GuestInput = import("hack/guest_input.lua")
local Session = import("protocol/session.lua")
local Boundary = config.stageBoundary and import("hack/boundary_fixture.lua")

local StageReport = {}
local stage = "__H2T_STAGE__"
local morosState = "__H2T_MOROS_STATE__"
local combatState = "__H2T_COMBAT_STATE__"
local gardenState = "__H2T_GARDEN_STATE__"
local questName = "QuestUnlockMoros"
local stageMap = config.stageMap
local questLogId = 560662 -- Hub_Main obstacle in retail DeathLoopData.lua.

local function isOrdinaryDoor(stock, door, id)
  if not door or door.SkipUnlock or door.EncounterCost ~= nil or door.OnUnlockThreadedFunctionName ~= nil
    or stock.GetName({ Id = id }) ~= door.Name or stock.IsUseable({ Id = id }) ~= true
    or stock.CheckSpecialDoorRequirement(door) ~= nil then return false end
  for _, event in ipairs(door.OnUseEvents or {}) do
    if event.FunctionName == "AttemptUseDoor" then return true end
  end
  return false
end

local function doorState(report, stock, room, emptyRoomReady)
  local current = stock.CurrentRun and stock.CurrentRun.CurrentRoom
  local allowed = emptyRoomReady and stock.CheckRoomExitsReady(current) == true
  local offered = stock.MapState and stock.MapState.OfferedExitDoors
  local ready = false
  for _, exit in ipairs(room and room.exits or {}) do
    local eligible = allowed and not exit.inUse and isOrdinaryDoor(stock, offered and offered[exit.id], exit.id)
    ready = ready or eligible
    report:write(("stageDoor=%d readyToUse=%s inUse=%s destination=%s eligible=%s\n"):format(
      exit.id, tostring(exit.readyToUse), tostring(exit.inUse), exit.destination or "none", tostring(eligible)))
  end
  return ready
end

local function boonState(stock, current)
  if current.AlwaysAllowLootInteraction then return true end
  for _, enemy in pairs(stock.ActiveEnemies) do
    if enemy.BlocksLootInteraction then return false end
  end
  return true
end

local function questState(report, stock)
  local profile, run = stock.GameState, stock.CurrentRun
  local quest = stock.QuestData and stock.QuestData[questName]
  if not profile or not run or not quest or type(stock.IsGameStateEligible) ~= "function" then
    report:write("quest=", questName, " status=unavailable\n")
    return false, false
  end

  local logUnlocked = stock.IsGameStateEligible(nil, { NamedRequirements = { "QuestLogUnlocked" } })
  local unlocked = stock.IsGameStateEligible(quest, quest.UnlockGameStateRequirements)
  local complete = stock.IsGameStateEligible(quest, quest.CompleteGameStateRequirements)
  local status = profile.QuestStatus[questName] or "Locked"
  local resource = quest.RewardResourceName
  local wallet = stock.GetResourceAmount(resource)
  local lifetime = profile.LifetimeResourcesGained[resource] or 0
  local gained = run.ResourcesGained[resource] or 0
  local obstacles = stock.MapState and stock.MapState.ActiveObstacles
  local log = obstacles and obstacles[questLogId]
  local logPresent = log ~= nil and log.OnUsedFunctionName == "UseQuestLog"
    and stock.IdExists({ Id = questLogId }) == true
  report:write(("quest=%s status=%s logUnlocked=%s logPresent=%s unlockEligible=%s completeEligible=%s reward=%s amount=%d wallet=%d lifetimeGained=%d runGained=%d\n"):format(
    questName, status, tostring(logUnlocked), tostring(logPresent), tostring(unlocked), tostring(complete),
    resource, quest.RewardResourceAmount, wallet, lifetime, gained))
  local unclaimed = logUnlocked and logPresent and unlocked and wallet == 0 and lifetime == 0 and gained == 0
  return unclaimed and complete and status == "Complete", unclaimed and not complete and status == "Unlocked"
end

local function writePrerequisites(report, stock)
  local profile, run = stock.GameState, stock.CurrentRun
  for _, row in ipairs(profile and profile.H2TStagePrerequisites or {}) do
    local key = row.key
    local record = profile[row.field]
    local current = record and record[key]
    local boolean = row.kind == "dialogue" or row.kind == "world-upgrade"
    if boolean then current = current == true else current = current or 0 end
    report:write(("stagePrerequisite=%s key=%s requested=%s seeded=%s current=%s"):format(
      row.kind, key, tostring(row.requested), tostring(row.seeded), tostring(current)))
    if row.kind == "resource" then
      report:write((" lifetimeSeeded=%d lifetimeCurrent=%d runGained=%d runSpent=%d"):format(row.lifetimeSeeded,
        profile.LifetimeResourcesGained[key] or 0, run and run.ResourcesGained and run.ResourcesGained[key] or 0,
        run and run.ResourcesSpent and run.ResourcesSpent[key] or 0))
    else
      local runRecord = run and run[row.field]
      local runValue = runRecord and runRecord[key]
      if boolean then runValue = runValue == true else runValue = runValue or 0 end
      report:write(" run=", tostring(runValue))
      if row.kind == "world-upgrade" then report:write(" owned=", tostring(profile.WorldUpgrades[key] == true)) end
    end
    report:write("\n")
  end
end

local function guardianArrival(stock, room)
  local guardian = stage == "Guardian" and config.stageGuardian
  if not guardian then return false end
  local run = stock.CurrentRun
  local history = run and run.RoomHistory
  local previous = history and history[#history]
  local encounter = previous and previous.Encounter
  if not previous or previous.Name ~= stageMap or previous.H2TGuardianVariant ~= guardian.name
    or not encounter or encounter.Name ~= guardian.encounter or encounter.Completed ~= true
    or previous.LinkedRoom and previous.LinkedRoom ~= room.name then return false end
  for _, destination in pairs(previous.ExitDoorRooms or {}) do
    if destination == room.name then return true end
  end
  return false
end

function StageReport.write(report, game, doraReady)
  local stock = rom.game
  local actors = game:ReadActors()
  local room = actors.room
  local saveDisabled = type(stock.GetConfigOptionValue) == "function"
    and stock.GetConfigOptionValue({ Name = "AllowSaveLoad" }) == false
  if saveDisabled then writePrerequisites(report, stock) end
  local expectedMap = room and (stage == "Campaign" or room.name == stageMap or guardianArrival(stock, room)
    or stage == "EndingCredits" and (room.name == "EndCredits01" or room.name == "Hub_Main")
    or stage == "RoomBoundary" and stageMap == "F_Combat01" and room.name == "F_Combat02")
  local roomReady = saveDisabled and expectedMap and game:IsRoomReady(room.name) or false
  local inputAllowed = roomReady and game:InputAllowed()
  local bySeat, seen, readyCount = {}, {}, 0
  for _, actor in ipairs(actors.heroes) do
    if actor.playerId then bySeat[actor.playerId] = actor end
  end

  local capacity = Session.capacity(game.session)
  for seat = 1, capacity do
    local slot, actor = game.session.slots[seat], bySeat[seat]
    local id = actor and game:BindHero(seat) == actor.id and actor.id or nil
    local input = GuestInput.states(game)[seat]
    if seat == game.hostSeat then input = game.hostInput end
    local bound = id ~= nil
    local inputBound = bound and input ~= nil and input.id == id and input.slot == slot
      and (seat == game.hostSeat and input.phase == "ready" and not input.failure
        or seat ~= game.hostSeat and input.ready == true)
    local eligible = inputAllowed and slot ~= nil and slot.connected and inputBound and actor.alive == true
    if eligible and not seen[id] then
      readyCount = readyCount + 1
      seen[id] = true
    end
    local reason = not bound and input and input.reason
    report:write(("stageSeat=%d reserved=%s connected=%s actor=%s inputBound=%s eligible=%s%s\n"):format(
      seat, tostring(slot ~= nil), tostring(slot ~= nil and slot.connected),
      tostring(id or "none"), tostring(inputBound), tostring(eligible),
      reason and (" reason=" .. reason:gsub("%c", " ")) or ""))
  end
  local partyReady = roomReady and capacity == 4 and readyCount == 4
  local doorReady, boonReady = false, false
  local gardenReady, gardenCaptured = false, false
  local questReady, ready = false, partyReady or stage == "F_Combat01" and roomReady
  if Boundary then
    ready = Boundary.report(report, game, actors, roomReady)
  elseif stage == "DoraGift" then
    ready = roomReady and doraReady == true
  elseif stage == questName then
    local claimable, unmet = questState(report, stock)
    questReady = roomReady and claimable
    ready = morosState == "Ready" and questReady or morosState == "Unmet" and roomReady and unmet
  elseif stage == "MysteryGarden" and roomReady then
    local fixture = stock.GameState.Hades2TogetherGardenFixture
    local check = fixture and game:GardenPlotStatus(fixture.plot)
    gardenReady = check ~= nil and check.state ~= "unavailable"
    gardenCaptured = gardenReady and (check.basis == "fixture" or check.serial > fixture.serial)
    ready = gardenReady
  elseif combatState == "DoorReady" or combatState == "BoonReady" then
    local current = stock.CurrentRun and stock.CurrentRun.CurrentRoom
    local emptyRoomReady = inputAllowed and current and current.H2TStageEmptyRoom == true
      and current.Encounter and current.Encounter.Name == "Empty"
      and next(current.ActiveEncounters) == nil and not stock.HasRoomRequiredObject()
    if combatState == "DoorReady" then
      doorReady = doorState(report, stock, room, emptyRoomReady == true)
      ready = doorReady
    else
      boonReady = emptyRoomReady == true and boonState(stock, current)
      ready = boonReady
    end
  end
  local mapGeneration = room and stock.SessionState and stock.SessionState.MapLoads
  report:write(("stage=%s state=%s scene=%s map=%s instance=%s saveDisabled=%s roomReady=%s partyReady=%s questReady=%s morosState=%s mapGeneration=%s combatState=%s doorReady=%s boonReady=%s gardenState=%s gardenReady=%s gardenCaptured=%s scopedEnv=%s\n"):format(
    stage, ready and "ready" or "running", room and "native" or "unconfirmed",
    room and room.name or "unconfirmed", room and room.id or "none",
    tostring(saveDisabled), tostring(roomReady), tostring(partyReady), tostring(questReady), morosState,
    tostring(mapGeneration or "none"), combatState, tostring(doorReady), tostring(boonReady),
    gardenState, tostring(gardenReady), tostring(gardenCaptured), tostring(stage ~= "Guardian")))
end

return StageReport
