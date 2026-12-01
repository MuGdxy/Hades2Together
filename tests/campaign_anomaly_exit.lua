-- Run with texlua tests/campaign_anomaly_exit.lua <installed scripts> <legacy adapter>.
package.path = "./src/?.lua;" .. package.path
import = function(path) return require((path:gsub("%.lua$", ""):gsub("/", "."))) end
-- D029: the Guardian scope ships only in stage packages.
package.preload["hack.guardian_scope"] = function() return dofile("tools/stages/guardian-scope.lua") end
local Session = import("protocol/session.lua")
local current = "tools/stages/campaign-actions.lua"
local stock, legacy = assert(arg[1]), assert(arg[2])
local output = arg[3] and assert(io.open(arg[3], "w"))

local function retail(name)
  local f = assert(io.open(stock .. "/" .. name .. ".lua", "rb"))
  local source = f:read("*a")
  f:close()
  return source
end

local roomLogic = retail("RoomLogic")
local attemptUseDoor = assert(roomLogic:match("(function AttemptUseDoor%b().-)function CheckSpecialDoorRequirement"))
assert(roomLogic:find("CallFunctionName( exitFunctionName, currentRun, door, exitFunctionArgs )", 1, true))
assert(roomLogic:find("table.insert( currentRun.RoomHistory, currentRun.CurrentRoom )", 1, true))
assert(roomLogic:find("LoadMap({ Name = nextRoom.Name", 1, true))
local exitPresentation = assert(retail("RoomPresentation"):match("function ExitToAnomalyPresentation(.-)\nfunction "))
assert(exitPresentation:find("PlayTextLines( chronos, textLines )", 1, true))
assert(retail("RunLogic"):find('nextRoomData.PrevRoomExitFunctionName = "ExitToAnomalyPresentation"', 1, true))
assert(retail("RoomDataAnomaly"):find("B_Combat06 =", 1, true))

local root, event = "rb7b2af600ae64032bacfd9214c02c287", "NarrativeLineNextInput"
local function fixture(upgrade, alternate, mismatch)
  local campaign = dofile(upgrade and legacy or current)
  local session = Session.new("serve")
  config = { stageName = "Campaign", stageMap = "F_Opening01", stagePlayerSeats = {} }
  for seat = 1, 4 do
    local name = "Player" .. seat
    assert(Session.join(session, name, seat))
    config.stagePlayerSeats[name] = seat
  end
  local hero = { ObjectId = 40000, Health = 2, MaxHealth = 55 }
  local encounter = { Name = "TurtleIntro", Completed = true, CurrentWaveNum = 3 }
  local origin = { Name = "G_Combat05", Encounter = encounter }
  local destination = { Name = "B_Combat06", PrevRoomExitFunctionName = "ExitToAnomalyPresentation" }
  local door = { ObjectId = 568792, Name = "OceanusExitDoor", Room = destination, ReadyToUse = true,
    OnUseEvents = {{ FunctionName = "AttemptUseDoor" }} }
  local speaker = { ObjectId = 2000013, Name = "NPC_Chronos_01" }
  local dialog = { Name = "Dialog", Source = speaker,
    ClipboardText = alternate and "ChronosAnomalyIntro01_B" or "ChronosAnomalyIntro01" }
  local mapState = { ActiveUseTarget = door }
  local run = { Hero = hero, CurrentRoom = origin, RoomHistory = {} }
  local loaded = { room = origin, generation = 262, mapState = mapState, name = origin.Name }
  local g = setmetatable({ CurrentRun = run, SessionMapState = mapState, SessionState = { MapLoads = 262 },
    MapState = { OfferedExitDoors = { [door.ObjectId] = door }, RoomRequiredObjects = {} },
    ActiveEnemies = {}, ActiveScreens = {}, NotifyResultsTable = {}, GameState = { Resources = {} },
    RoomData = { BaseRoom = {} }, _worldTime = 0 }, { __index = _G })
  rom = { game = g }
  local line, presses, loads, notifications = 0, 0, 0, 0
  local worker, waiter
  g.GetConfigOptionValue = function() return false end
  g.IdExists, g.IsUseable = function() return true end, function() return true end
  g.CheckRoomExitsReady = function(room) return room == origin end
  g.CheckSpecialDoorRequirement = function() end
  g.SetPlayerInvulnerable, g.SetPlayerVulnerable, g.PlaySound = function() end, function() end, function() end
  g.AddTimerBlock, g.RemoveTimerBlock = function() end, function() end
  g.IsGameStateEligible = function() return true end
  g.GetDistance = function() return 170 end
  g.GetUseTargetId = function() return -1 end
  g.GetTopScreen = function() return g.ActiveScreens.Dialog end
  g.HasWaitUntil = function(name) return waiter == true and name == event end
  g.CancelNotify = function(args) assert(args.Name == event and waiter) end
  g.DisplayTextLine = function() end
  g.notifyExistingWaiters = function(name)
    assert(name == event and g.NotifyResultsTable[name] == "ContinueText" and waiter)
    notifications = notifications + 1
    assert(coroutine.resume(worker))
  end
  g.ExitToAnomalyPresentation = function(actualRun, actualDoor)
    assert(actualRun == run and actualDoor == door and origin.Leaving and door.InUse)
    g.ActiveScreens.Dialog, g.ActiveEnemies[speaker.ObjectId] = dialog, speaker
    for _ = 1, 3 do
      line, waiter = line + 1, true
      g.DisplayTextLine(dialog, speaker, {})
      coroutine.yield()
    end
    g.ActiveScreens.Dialog, waiter = nil, false
    coroutine.yield()
  end
  g.LeaveRoom = function(actualRun, actualDoor)
    assert(actualRun == run and actualDoor == door)
    origin.Leaving = true
    g.ExitToAnomalyPresentation(run, door)
    g.MapState.OfferedExitDoors = {}
    run.RoomHistory[1], run.CurrentRoom, door.InUse = origin, destination, false
    g.LoadMap({ Name = destination.Name })
  end
  g.LoadMap = function(args)
    assert(args.Name == destination.Name)
    loads = loads + 1
  end
  assert(load(attemptUseDoor, "installed AttemptUseDoor", "t", g))()
  local game = { session = session, hostSeat = 1,
    ActiveRoom = function() return loaded and loaded.room end,
    LoadedRoom = function() return loaded end,
    NightStatus = function() return { phase = "active", generation = 22, roomId = g.SessionState.MapLoads } end,
    InputAllowed = function() return not origin.Leaving end,
    PrimaryAlive = function() return true end, BindHero = function(_, seat) return seat == 1 and hero.ObjectId end,
    ReadActors = function() return { enemies = {} } end,
    location = function(_, id) return id == hero.ObjectId and 0 or 170, 0 end }
  function game:SubmitInput(_, _, input)
    if input.buttons == 16 then
      presses = presses + 1
      worker = coroutine.create(function() g.AttemptUseDoor(door) end)
      local ok, reason = coroutine.resume(worker)
      assert(ok, reason)
    end
    return true
  end
  local function publish()
    local parts, rows = {}, {}
    campaign.write({ write = function(_, ...) parts[#parts + 1] = table.concat({...}) end }, game)
    local raw = table.concat(parts)
    for text in raw:gmatch("[^\n]+") do
      local row, key = {}, text:match("^(%w+)=")
      for field, value in text:gmatch("(%w+)=([^%s]+)") do row[field] = value end
      rows[key .. "/" .. row[key]] = row
    end
    return rows, raw
  end
  local function find(rows, prefix, value)
    for key, row in pairs(rows) do
      if key:match(prefix) and row.key == value then return row end
    end
  end
  local function submit(id, token)
    return campaign.submit(game, "campaign", { "env", "campaign", id, "262", token })
  end
  local function record(label)
    if not output or not upgrade or mismatch then return end
    local _, raw = publish()
    output:write("\n[" .. label .. "]\n" .. raw)
  end
  publish()
  game.campaignActions.serial, game.campaignActions.dialogueSerial = 9043, 467
  game.campaignActions.scope = nil
  local quote = assert(find(publish(), "^campaignOffer/", destination.Name))
  assert(quote.kind == "exit" and quote.id == tostring(door.ObjectId) and quote.campaignOffer == "c9044")
  assert(submit(root, quote.campaignOffer))
  local rows
  for _ = 1, 910 do rows = publish() end
  local parentKey = "campaignAck/" .. root
  local parent = assert(rows[parentKey])
  assert(presses == 1 and line == 1 and loads == 0, parent.reason)
  if upgrade then
    assert(parent.state == "failed" and parent.reason == "stock_exit_transition_unconfirmed", parent.state)
    assert(parent.pressed == "true" and parent.departureObserved == "true" and parent.retryable == "false")
    local oldQuote = assert(find(rows, "^campaignOffer/", dialog.ClipboardText))
    campaign = dofile(current)
    if mismatch == "speaker" then
      g.ActiveEnemies[speaker.ObjectId] = { Name = speaker.Name, ObjectId = speaker.ObjectId }
      rows = publish()
      assert(not rows["campaignFact/anomalyExit"])
      assert(not find(rows, "^campaignOffer/", dialog.ClipboardText).parentRequest)
      return
    end
    local fresh = assert(find(publish(), "^campaignOffer/", dialog.ClipboardText))
    assert(fresh.campaignOffer ~= oldQuote.campaignOffer and not submit("old-line", oldQuote.campaignOffer))
  else
    assert(parent.state == "accepted", parent.reason)
  end
  local instance
  for index = 1, 3 do
    rows = publish()
    record("line-" .. index .. "-offer")
    local q = assert(find(rows, "^campaignOffer/", dialog.ClipboardText))
    local world, fact = rows["campaignWorld/1"], assert(rows["campaignFact/anomalyExit"])
    instance = instance or q.screenInstance
    assert(q.screenInstance == instance and world.screenInstance == instance and world.sourceId == q.sourceId)
    assert(q.sourceId == tostring(speaker.ObjectId) and q.line == world.line and q.line == fact.line)
    assert(q.parentRequest == root and q.purpose == "anomalyExit" and q.doorId == tostring(door.ObjectId))
    assert(fact.value == "dialogue" and fact.destination == destination.Name)
    local request = "anomaly-line-" .. index
    assert(submit(request, q.campaignOffer))
    rows = publish()
    record("line-" .. index .. "-ack")
    local ack = assert(rows["campaignAck/" .. request])
    assert(ack.state == "completed" and ack.reason == "stock_dialogue_advanced", ack.reason)
    assert(ack.parentRequest == root and ack.purpose == "anomalyExit" and ack.screenInstance == instance)
    assert(ack.sourceId == q.sourceId and ack.doorId == q.doorId and ack.destination == q.destination)
    assert(ack.pressed == "false" and ack.dispatched == "true" and ack.observedGeneration == "262")
    assert(ack.observedNight == "22" and ack.observedInstance == "262" and ack.observedMap == origin.Name)
    assert(index == 3 and ack.screenClosed == "true" or tonumber(ack.observedLine) > tonumber(ack.line))
    assert(submit(request, q.campaignOffer) and notifications == index)
    assert(not submit(request .. "-duplicate", q.campaignOffer) and notifications == index)
  end
  assert(presses == 1 and loads == 0)
  g.LoadMap({ Name = destination.Name }) -- Same name without the stock room history is insufficient.
  assert(publish()["campaignFact/anomalyExit"].value == "departing")
  if mismatch == "load" then
    run.RoomHistory[1], run.CurrentRoom = origin, destination
  else
    assert(coroutine.resume(worker) and loads == 2)
    assert(publish()["campaignFact/anomalyExit"].value == "departing") -- LoadMap is still in progress.
  end
  local nextMap = {}
  g.SessionMapState, g.SessionState.MapLoads = nextMap, 263
  loaded = { room = destination, generation = 263, mapState = nextMap, name = destination.Name }
  rows = publish()
  if mismatch == "load" then
    assert(not rows["campaignFact/anomalyExit"] and rows[parentKey].state == "failed")
    return
  end
  record("arrived")
  local fact = assert(rows["campaignFact/anomalyExit"])
  assert(fact.value == "arrived" and fact.parentRequest == root and fact.loadObserved == "true")
  assert(fact.arrivedGeneration == "263" and fact.arrivedNight == "22" and fact.arrivedInstance == "263")
  assert(fact.arrivedMap == destination.Name and fact.originMap == origin.Name)
  local final = assert(rows[parentKey])
  if upgrade then
    for key, value in pairs(parent) do assert(final[key] == value, key) end
    for key, value in pairs(final) do assert(parent[key] == value, key) end
  else
    assert(final.state == "completed" and final.reason == "stock_exit_arrival_observed", final.reason)
    assert(final.loadObserved == "true" and final.arrivedGeneration == "263" and final.arrivedInstance == "263")
  end
end

fixture(true)
fixture(false, true)
fixture(true, false, "speaker")
fixture(false, false, "load")
if output then output:close() end
print("ok G262 old pressed failure, first-use anomaly, three native continuations and target load")
