-- Exercise the native anomaly switch, proximity tracker and reward decision.
package.path = "./src/?.lua;" .. package.path
import = function(path) return require((path:gsub("%.lua$", ""):gsub("/", "."))) end
-- D029: the Guardian scope ships only in stage packages.
package.preload["hack.guardian_scope"] = function() return dofile("tools/stages/guardian-scope.lua") end
local Campaign = dofile("tools/stages/campaign-actions.lua")
local Session = import("protocol/session.lua")
local stockPath = assert(arg[1])
local function retail(name)
  local file = assert(io.open(stockPath .. "/" .. name .. ".lua"))
  local result = file:read("*a")
  file:close()
  return result
end
local function bind(g, source, name, following)
  local start = assert(source:find("function " .. name .. "(", 1, true))
  local stop = assert(source:find("function " .. following .. "(", start + 1, true))
  assert(load(source:sub(start, stop - 1), name, "t", setmetatable(g, { __index = _G })))()
end
local native = retail("EncounterLogic")
assert(retail("RoomDataAnomaly"):find("B_Combat06 =", 1, true))
assert(retail("EncounterData_Challenge"):find("StartingCaptureProgress = 15", 1, true))
assert(retail("ObstacleData"):find('OnUsedFunctionName = "StartCapturePointEncounter"', 1, true))

local function scenario(win, invalidate)
  local session = Session.new("serve")
  config = { stageName = "Campaign", stageMap = "F_Opening01", stagePlayerSeats = {} }
  for seat = 1, 4 do
    local name = "Player" .. seat
    assert(Session.join(session, name, seat))
    config.stagePlayerSeats[name] = seat
  end
  local hero = { ObjectId = 1, Health = 25 }
  local encounter = { Name = "GeneratedAnomalyB", InProgress = true, CurrentWaveNum = 1,
    StartingCaptureProgress = 15, CapturePointTickAmountMultiplier = 1 }
  local room = { Name = "B_Combat06", Encounter = encounter, ActiveEncounters = { encounter } }
  local mapState = { DeferredObstacleInitializationFinished = true }
  local load = { room = room, generation = 263, mapState = mapState, name = room.Name }
  local switch = { ObjectId = 2, Name = "CapturePointSwitch", OnUsedFunctionName = "StartCapturePointEncounter" }
  local circle = { ObjectId = 3, Name = "CapturePoint" }
  local positions = { [1] = 0, [2] = 100, [3] = 600 }
  local waiting, target, started, samples, reward = true, nil, 0, {}, nil
  local tracker
  local function noop() end
  local g = {
    CurrentRun = { Hero = hero, CurrentRoom = room }, SessionState = { MapLoads = 263 },
    SessionMapState = mapState, MapState = { ActiveObstacles = { [2] = switch } },
    GameState = { UseRecord = {}, Resources = {}, WorldUpgrades = {}, TextLinesRecord = {}, QuestStatus = {} },
    GetConfigOptionValue = function() return false end, GetIds = function() return {} end, GetTopScreen = function() end,
    GetName = function(args) return args.Id == 2 and switch.Name or args.Id == 3 and circle.Name end,
    IdExists = function(args) return args.Id == 1 or args.Id == 2 or target and args.Id == 3 or false end,
    IsUseable = function(args) return args.Id == 2 and waiting end,
    GetUseTargetId = function() return 2 end,
    HasWaitUntil = function(name) return name == "StartCapturePoint" and waiting end,
    GetDistance = function(args) return math.abs(positions[args.Id] - positions[args.DestinationId]) end,
    UseableOff = function(args) assert(args.Id == 2) end,
    CapturePointEncounterStartPresentation = function(found, source) assert(found == encounter and source == switch) end,
    SpawnObstacle = function(args)
      assert(args.Name == "CapturePoint" and args.DestinationId == 2)
      started, target = started + 1, true
      return 3
    end,
    notifyExistingWaiters = function(name) if name == "StartCapturePoint" then waiting = false end end,
    MarkObjectiveComplete = function(name) if name == "CapturePointProgress" then encounter.won = true end end,
    MarkObjectiveFailed = function(name) assert(name == "CapturePointProgress") encounter.lost = true end,
    CheckObjectiveSet = noop, StopAnimation = noop, SetAnimation = noop, CheckCooldown = function() return false end,
    UpdateObjective = noop, UpdateObjectiveDescription = noop, SetThreadWait = noop,
    NotifyWithinDistance = noop, NotifyOutsideDistance = noop, CapturePointEncounterEndPresentation = noop,
    Destroy = function(args) assert(args.Id == 3) target = nil end,
    SpawnRoomReward = function(found) assert(found == encounter) reward = {} return reward end,
    _eventTimeoutRecord = {}, waitUntil = coroutine.yield, _worldTime = 0,
  }
  function g.thread(fn, ...)
    if fn == g.TrackCapturePointChallengeProgressReal then
      tracker = coroutine.create(fn)
      local ok, event = coroutine.resume(tracker, ...)
      assert(ok, event)
      g.captureWait = event
    elseif fn == g.MarkObjectiveComplete or fn == g.MarkObjectiveFailed then fn(...) end
  end
  bind(g, native, "StartCapturePointEncounter", "HandleCapturePointMovement")
  bind(g, native, "TrackCapturePointChallengeProgressReal", "StartChronosPolymorphChallenge")
  bind(g, native, "EndCapturePointChallengeEncounter", "HandleHazardSpawns")
  rom = { game = g }
  local game = { session = session, hostSeat = 1, map = room.Name,
    ActiveRoom = function() return room end, LoadedRoom = function() return load end,
    NightStatus = function() return { phase = "active", generation = 22, roomId = load.generation } end,
    InputAllowed = function() return true end, PrimaryAlive = function() return hero.Health > 0 end,
    BindHero = function(_, seat) return seat end, ReadActors = function() return { enemies = {} } end,
    location = function(_, id) return positions[id], 0 end,
  }
  function game:SubmitInput(generation, seat, sample)
    assert(generation == 263 and seat == 1)
    samples[#samples + 1] = sample
    if sample.buttons == 16 then g.StartCapturePointEncounter(switch, nil, hero)
    elseif win then positions[1] = positions[1] + sample.moveX * 100 end
    return true
  end
  local function report(field, value)
    local parts = {}
    Campaign.write({ write = function(_, ...) parts[#parts + 1] = table.concat({ ... }) end }, game)
    for line in table.concat(parts):gmatch("[^\n]+") do
      local row = {}
      for key, content in line:gmatch("(%w+)=([^%s]+)") do row[key] = content end
      if row[field] == value then return row end
    end
  end
  local function submit(id, quote)
    return Campaign.submit(game, "campaign", { "env", "campaign", id, "263", quote.campaignOffer })
  end
  local untouched = assert(report("campaignFact", "anomalyCapture"))
  assert(untouched.value == "waiting" and untouched.captureId == nil)
  local start = assert(report("purpose", "anomalyStart"))
  assert(start.required == "true" and start.handler == "StartCapturePointEncounter")
  assert(submit("start-anomaly", start))
  mapState.ActiveUseTarget = switch
  report("campaignAck", "start-anomaly")
  report("campaignAck", "start-anomaly")
  local startAck = assert(report("campaignAck", "start-anomaly"))
  assert(startAck.state == "completed" and startAck.reason == "stock_anomaly_started" and startAck.captureId == "3"
    and startAck.actorId == "1" and startAck.sourceId == "2" and started == 1)
  assert(submit("start-anomaly", start) and started == 1)
  local follow = assert(report("purpose", "anomalyCapture"))
  assert(follow.actorSeat == "1" and follow.captureId == "3" and submit("follow-anomaly", follow))
  assert(report("campaignAck", "follow-anomaly").state == "accepted" and samples[#samples].moveX > 0)
  if invalidate then
    encounter.CapturePointId = 4
    local rejected = assert(report("campaignAck", "follow-anomaly"))
    assert(rejected.state == "rejected" and rejected.reason == "stock_anomaly_capture_changed")
    return
  end
  for frame = 1, 120 do
    if frame == 12 and win then positions[3] = 850 end -- original moving-circle location changed
    local inside = math.abs(positions[1] - positions[3]) <= 205
    local event = g.captureWait
    g._eventTimeoutRecord[event] = (event == "CapturePointProgress" and inside)
      or (event == "WaitForWithinCapturePoint" and not inside) or nil
    local ok, nextEvent = coroutine.resume(tracker)
    assert(ok, nextEvent)
    g.captureWait = nextEvent
    if coroutine.status(tracker) == "dead" then
      local ending = report("campaignAck", "follow-anomaly")
      assert(ending.state == "accepted") -- tracker ended but stock reward/completion is independent
      g.EndCapturePointChallengeEncounter(encounter)
      encounter.Completed = true -- returned from original unthreaded event list
      break
    end
    assert(report("campaignAck", "follow-anomaly").state == "accepted")
  end
  local fact = assert(report("campaignFact", "anomalyCapture"))
  local terminal = assert(report("campaignAck", "follow-anomaly"))
  assert(terminal.captureId == "3" and terminal.actorId == "1")
  if win then
    assert(terminal.state == "completed" and terminal.reason == "stock_anomaly_capture_completed")
    assert(tonumber(terminal.captureProgress) == 100 and fact.value == "complete" and encounter.won and reward)
  else
    assert(terminal.state == "failed" and terminal.reason == "stock_anomaly_capture_failed")
    assert(tonumber(terminal.captureProgress) == 0 and fact.value == "failed" and encounter.lost and not reward)
  end
end

scenario(true)
scenario(false)
scenario(true, true)
print("ok native switch, moving circle, stock success/failure reward decision and exact circle rejection")
