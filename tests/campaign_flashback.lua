-- Public Campaign adapter fixture for the stock childhood flashback.
package.path = "./src/?.lua;" .. package.path
import = function(path) return require((path:gsub("%.lua$", ""):gsub("/", "."))) end
-- D029: the Guardian scope ships only in stage packages.
package.preload["hack.guardian_scope"] = function() return dofile("tools/stages/guardian-scope.lua") end
local Campaign = dofile("tools/stages/campaign-actions.lua")
local Session = import("protocol/session.lua")

local function fixture()
  local session = Session.new("serve")
  config = { stageName = "Campaign", stageMap = "F_Opening01", stagePlayerSeats = {} }
  for i = 1, 4 do
    local name = "Player" .. i
    assert(Session.join(session, name, i))
    config.stagePlayerSeats[name] = i
  end
  local child = { ObjectId = 40000, IsDead = true, Name = "PlayerMelFlashback" }
  local hecate = { ObjectId = 583639, Name = "NPC_Hecate_Story_01", OnUsedFunctionName = "UseNPC",
    NextInteractLines = { Name = "HecateHideAndSeek01" } }
  local inspect = { ObjectId = 583651, Name = "InspectPoint", OnUsedFunctionName = "UseInspectPoint",
    InteractTextLineSets = { InspectHomerReveal01 = { Name = "InspectHomerReveal01" } } }
  local room = { Name = "Flashback_Hub_Main" }
  local map = { ActiveObstacles = { [583651] = inspect }, InspectPoints = { [583651] = inspect } }
  local sessionMap = { ActiveUseTarget = hecate }
  local load = { name = room.Name, room = room, mapState = sessionMap }
  local known = { [40000] = child, [583639] = hecate, [583651] = inspect }
  local screen, waiter, useable, inspectDistance = nil, nil, true, 350
  local samples, presses = {}, 0
  local g = {
    CurrentRun = { Hero = child }, CurrentHubRoom = room, SessionState = { MapLoads = 40, InFlashback = true },
    SessionMapState = sessionMap, MapState = map, ActiveEnemies = { [583639] = hecate },
    GameState = { TextLinesRecord = {}, UseRecord = {} }, GetConfigOptionValue = function() return false end,
    GetName = function(args) return known[args.Id].Name end,
    IdExists = function(args) return known[args.Id] ~= nil end,
    IsUseable = function(args) return args.Id ~= inspect.ObjectId or useable end,
    GetDistance = function(args) assert(args.Id == child.ObjectId); return args.DestinationId == 583639 and 3021 or inspectDistance end,
    IsTextLineEligible = function(_, object, text)
      return object == inspect and text == inspect.InteractTextLineSets.InspectHomerReveal01
    end,
    GetTopScreen = function() return screen end,
    HasWaitUntil = function(name) return waiter == name end,
    UseNPC = function() end,
    UseInspectPoint = function() useable = false end,
    DisplayTextLine = function() end,
    GetIds = function() return {} end,
  }
  rom = { game = g }
  local game = {
    session = session, hostSeat = 1, ActiveRoom = function() return room end, LoadedRoom = function() return load end,
    NightStatus = function() return { phase = "retired", generation = 5, roomId = 40 } end,
    InputAllowed = function() return true end, PrimaryAlive = function() return true end,
    BindHero = function(_, seat) return seat == 1 and child.ObjectId end,
    ReadActors = function() return { enemies = {} } end,
    location = function(_, objectId) return objectId == child.ObjectId and 8551 or 5550, 9012 end,
    SubmitInput = function(_, generation, seat, sample)
      assert(generation == 40 and seat == 1)
      samples[#samples + 1] = sample
      if sample.buttons == 16 then
        presses = presses + 1
        g.UseInspectPoint(inspect, nil, child)
      end
      return true
    end,
  }
  local function publish(field, value)
    local lines = {}
    Campaign.write({ write = function(_, ...) lines[#lines + 1] = table.concat({ ... }) end }, game)
    for line in table.concat(lines):gmatch("[^\n]+") do
      local row = {}
      for k, v in line:gmatch("(%w+)=([^%s]+)") do row[k] = v end
      if row[field] == value then return row end
    end
  end
  local function submit(request, token)
    return Campaign.submit(game, "campaign", { "env", "campaign", request, "40", token })
  end
  return { g = g, child = child, hecate = hecate, inspect = inspect, map = map, samples = samples,
    publish = publish, submit = submit, presses = function() return presses end,
    approach = function()
      sessionMap.ActiveUseTarget, inspectDistance = inspect, 105
    end,
    dialogue = function(source)
      screen, waiter = { Name = "Dialog", Source = source, ClipboardText = "InspectHomerReveal01" }, "NarrativeLineNextInput"
      g.DisplayTextLine(screen, source, {})
    end }
end

local far = fixture()
local target = assert(far.publish("key", "HecateHideAndSeek01"))
assert(target.focused == "true" and target.distance == "3021" and target.useApproachRange == "120")
assert(far.submit("hecate", target.campaignOffer))
assert(far.publish("campaignAck", "hecate").state == "accepted")
assert(far.samples[1].buttons == 0 and far.samples[1].moveX < 0 and far.presses() == 0)

local f = fixture()
assert(not f.publish("key", "InspectHomerReveal01"))
f.g.GameState.TextLinesRecord.HypnosHideAndSeek01 = true
local inspector = assert(f.publish("key", "InspectHomerReveal01"))
assert(inspector.campaignOffer and inspector.id == "583651" and inspector.handler == "UseInspectPoint")
assert(inspector.purpose == "flashbackInspect" and inspector.mode == "use")
f.map.InspectPoints[583651] = { ObjectId = 583651 }
assert(not f.submit("stale", inspector.campaignOffer))
f.map.InspectPoints[583651] = f.inspect
f.g.SessionState.InFlashback = false
local past = f.publish("key", "InspectHomerReveal01")
assert(not past or not past.campaignOffer)
f.g.SessionState.InFlashback = true
inspector = assert(f.publish("key", "InspectHomerReveal01"))
assert(f.submit("inspect", inspector.campaignOffer))
f.approach()
f.publish("campaignWorld", "1")
f.publish("campaignWorld", "1")
assert(f.presses() == 1)
f.dialogue(f.hecate)
assert(f.publish("campaignAck", "inspect").state == "accepted")
f.dialogue(f.inspect)
local ack = assert(f.publish("campaignAck", "inspect"))
assert(ack.state == "completed" and ack.reason == "stock_flashback_presentation_observed" and ack.pressed == "true")
assert(ack.sourceId == "583651" and ack.sourceName == "InspectPoint" and ack.handlerObserved == "UseInspectPoint")
local world = f.publish("campaignWorld", "1")
assert(world.flashback == "true" and world.flashbackRevision == "1")
assert(world.dialogueSourceId == "583651" and world.dialogueSourceName == "InspectPoint" and world.dialogue == inspector.key)
assert(f.publish("kind", "advance").key == inspector.key)

if arg and arg[1] then
  local function installed(name, ...)
    local file = assert(io.open(arg[1] .. "/" .. name .. ".lua", "r"))
    local source = file:read("*a")
    file:close()
    local offset = 1
    for _, anchor in ipairs({ ... }) do
      offset = assert(source:find(anchor, offset, true), "missing installed " .. name .. " anchor " .. anchor) + #anchor
    end
  end
  installed("DeathLoopData", "Flashback_Hub_Main =", 'HeroUnitName = "PlayerMelFlashback"',
    '"HypnosHideAndSeek01"', 'FunctionName = "SetupFlashback01"', "Ids = { 583639 }",
    "[583651] =", "InspectHomerReveal01 =", "PostLineFunctionArgs = { InspectPoint = true }")
  installed("RoomLogic", "function SetupInspectPoint(", "MapState.ActiveObstacles[inspectPoint.ObjectId] = inspectPoint",
    "MapState.InspectPoints[inspectPoint.ObjectId] = inspectPoint")
  installed("InteractLogic", "function UseInspectPoint(", "UseableOff({ Id = inspectPoint.ObjectId })",
    "PlayFirstEligibleTextLines( inspectPoint, inspectPoint.InteractTextLineSets )",
    "local user = triggerArgs.UserTable", "CallFunctionName( usee.OnUsedFunctionName, usee, usee.OnUsedFunctionArgs, user )")
  installed("NPCData_Hypnos", "HypnosHideAndSeek01 =", 'EndFunctionName = "UpdateHubMainFlashback"',
    "EndFunctionArgs = { Hypnos = true }")
  installed("NPCData_Hecate", "HecateHideAndSeek01 =", 'EndFunctionName = "HecateHideAndSeekExit"',
    "HecateHideAndSeek02 =", 'EndFunctionName = "HecateHideAndSeekExit"',
    "HecateHideAndSeek03 =", 'PostLineThreadedFunctionName = "ConcludeFlashback"')
  installed("FlashbackPresentation", "function SetupFlashback01(", "SessionState.InFlashback = true",
    "function HecateHideAndSeekExit(", "Teleport({ Id = source.ObjectId, DestinationId = args.TeleportId })",
    "function ConcludeFlashback()", "SessionState.InFlashback = false", "CurrentHubRoom = nil",
    'LoadMap({ Name = "Hub_Main", ResetBinks = false })')
  print("ok installed childhood flashback setup, original Use and native conclusion anchors")
end

print("ok native flashback inspection quote, child range and exact narrative waiter")
