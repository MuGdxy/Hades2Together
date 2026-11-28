-- Offline adapter reload against a stock-shaped free, required Pom.
package.path = "./src/?.lua;" .. package.path
import = function(path) return require((path:gsub("%.lua$", ""):gsub("/", "."))) end

local Session = import("protocol/session.lua")
local oldAdapter = assert(arg[1], "pass the pre-fix campaign-actions.lua")
local newAdapter = "tools/stages/campaign-actions.lua"

local function find(rows, field, value, kind)
  for _, row in ipairs(rows) do
    if row[field] == value and (not kind or row.kind == kind) then return row end
  end
end

local function findOffer(rows, kind, key)
  for _, row in ipairs(rows) do
    if row.campaignOffer and row.kind == kind and (not key or row.key == key) then return row end
  end
end

local function fixture()
  local adapter = dofile(oldAdapter)
  local seat = 1
  local session = Session.new("serve")
  config = { stageName = "Campaign", stageMap = "F_Opening01", stagePlayerSeats = {} }
  for i = 1, 4 do
    local name = "Player" .. i
    assert(Session.join(session, name, i))
    config.stagePlayerSeats[name] = i
  end
  local hero = { ObjectId = 40000 }
  local room = { Name = "F_PreBoss01", Encounter = { Name = "Shop", Completed = true } }
  local pom = { ObjectId = 2000031, Name = "StackUpgrade", OnUsedFunctionName = "UseLoot", StackOnly = true }
  local door = { ObjectId = 42, Name = "ErebusExitDoor", OnUsedFunctionName = "AttemptUseDoor",
    ReadyToUse = true, Room = { Name = "F_Boss01" } }
  local mapState = { ActiveUseTarget = pom }
  local g = {
    CurrentRun = { Hero = hero, CurrentRoom = room }, SessionState = { MapLoads = 38 }, SessionMapState = mapState,
    MapState = { RoomRequiredObjects = {[pom.ObjectId] = pom}, OfferedExitDoors = {[door.ObjectId] = door} },
    LootObjects = {[pom.ObjectId] = pom}, ActiveScreens = {}, ScreenAnchors = {},
    ActiveEnemies = {},
    GameState = { UseRecord = {}, Resources = { Money = 288 }, TextLinesRecord = {} },
    GetConfigOptionValue = function() return false end, GetUseTargetId = function() return -1 end,
    IdExists = function() return true end, IsUseable = function() return true end, HasResources = function() return true end,
    CheckSpecialDoorRequirement = function() end,
  }
  rom = { game = g }
  function g.AreScreensActive() return next(g.ActiveScreens) ~= nil end
  function g.GetTopScreen() return g.ActiveScreens.UpgradeChoice end
  function g.HasWaitUntil(event) return event == "ScreenInputUpgradeChoice" and g.ActiveScreens.UpgradeChoice ~= nil end
  function g.CheckRoomExitsReady() return not next(g.MapState.RoomRequiredObjects) end
  local load = { name = room.Name, mapState = mapState }
  local position, presses, nativeCallbacks = 0, 0, 0
  local game = { session = session, hostSeat = seat,
    ActiveRoom = function() return room end, LoadedRoom = function() return load end,
    NightStatus = function() return { phase = "active", generation = 5, roomId = 38 } end,
    InputAllowed = function() return not g.AreScreensActive() end, PrimaryAlive = function() return true end,
    ReadActors = function() return { enemies = {} } end,
    location = function(_, id) return id == hero.ObjectId and position or 1106, 0 end,
  }
  function g.GetDistance() return math.abs(1106 - position) end
  function game:SubmitInput(_, sourceSeat, sample)
    assert(sourceSeat == seat)
    position = position + sample.moveX * 50
    if sample.buttons == 16 then
      presses = presses + 1
      if g.GetDistance() <= 120 and mapState.ActiveUseTarget == pom then
        nativeCallbacks = nativeCallbacks + 1
        local screen = { Name = "UpgradeChoice", Source = pom, KeepOpen = true }
        g.CurrentLootData, g.ActiveScreens.UpgradeChoice, g.ScreenAnchors.ChoiceScreen = pom, screen, screen
      end
    end
    return true
  end
  local function publish()
    local parts, rows = {}, {}
    adapter.write({ write = function(_, ...) parts[#parts + 1] = table.concat({...}) end }, game)
    for line in table.concat(parts):gmatch("[^\n]+") do
      local row = {}
      for k, value in line:gmatch("(%w+)=([^%s]+)") do row[k] = value end
      rows[#rows + 1] = row
    end
    return rows
  end
  local function submit(id, token)
    return adapter.submit(game, "campaign", {"env", "campaign", id, "38", token})
  end
  local first = assert(findOffer(publish(), "interact", pom.Name))
  assert(first.required == "true" and first.cost == nil and first.distance == "1106" and first.focused == "true")
  assert(submit("original", first.campaignOffer))
  local rows
  for _ = 1, 610 do rows = publish() end
  local failed = assert(find(rows, "campaignAck", "original"))
  assert(failed.reason == "stock_pickup_source_unconfirmed" and failed.pressed == "true")
  assert(presses == 1 and nativeCallbacks == 0)
  assert(not findOffer(rows, "interact", pom.Name) and not findOffer(rows, "exit"))
  return { g = g, game = game, pom = pom, room = room, map = mapState, original = first, failed = failed,
    publish = publish, submit = submit, reload = function() adapter = dofile(newAdapter) end,
    counts = function() return presses, nativeCallbacks end }
end

do
  local f = fixture()
  f.reload()
  local rows = f.publish()
  local proof = assert(find(rows, "campaignFact", "requiredLootRetry"))
  assert(proof.key == "original" and proof.value == "stock_unclaimed" and proof.sourceName == f.pom.Name)
  assert(proof.id == tostring(f.pom.ObjectId) and proof.handler == "UseLoot" and proof.free == "true"
    and proof.required == "true" and proof.purchased == "false" and proof.useable == "true")
  local fresh = assert(findOffer(rows, "interact", f.pom.Name))
  assert(fresh.requiredLootRetry == "original" and fresh.campaignOffer ~= f.original.campaignOffer)
  assert(fresh.distance == "1106" and fresh.focused == "true" and fresh.useApproachRange == "120")
  assert(not f.submit("stale", f.original.campaignOffer))
  assert(f.submit("new", fresh.campaignOffer))
  f.publish()
  assert(f.g.GetDistance() < 1106 and f.counts() == 1)
  f.map.ActiveUseTarget = { ObjectId = f.pom.ObjectId }
  for _ = 1, 24 do f.publish() end
  assert(f.g.GetDistance() <= 120 and f.counts() == 1)
  f.map.ActiveUseTarget = f.pom
  for _ = 1, 6 do rows = f.publish() end
  local observed = assert(find(rows, "campaignAck", "new"))
  assert(observed.reason == "stock_presentation_observed" and observed.sourceId == tostring(f.pom.ObjectId))
  assert(observed.requiredLootRetry == "original" and observed.pressed == "true")
  local previous = assert(find(rows, "campaignAck", "original"))
  for key, value in pairs(f.failed) do assert(previous[key] == value) end
  local presses, callbacks = f.counts()
  assert(presses == 2 and callbacks == 1 and f.g.GameState.Resources.Money == 288)
  -- Opening the upgrade UI cannot make the original required door usable.
  assert(f.g.MapState.RoomRequiredObjects[f.pom.ObjectId] == f.pom and not findOffer(rows, "exit"))
end

for _, invalidate in ipairs({
  function(f) f.pom.Purchased = true end,
  function(f) f.pom.ResourceCosts = { Money = 100 } end,
  function(f) f.pom.BaseResourceCosts = { Money = 0 } end,
  function(f) f.g.LootObjects[f.pom.ObjectId] = {} end,
  function(f) f.g.CurrentLootData = { ObjectId = f.pom.ObjectId } end,
  function(f) f.game.session.slots[4].connectionGeneration = 2 end,
}) do
  local f = fixture()
  invalidate(f)
  f.reload()
  local rows = f.publish()
  assert(not find(rows, "campaignFact", "requiredLootRetry"))
  assert(not find(rows, "requiredLootRetry", "original"))
  assert(find(rows, "campaignAck", "original").state == "failed" and f.counts() == 1)
end

print("ok required free Pom reload, distance and exact stock focus; receipt stays distinct from claim")
