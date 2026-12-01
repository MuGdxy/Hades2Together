-- Offline adapter reload against a stock-shaped free, required Pom.
package.path = "./src/?.lua;" .. package.path
import = function(path) return require((path:gsub("%.lua$", ""):gsub("/", "."))) end
-- D029: the Guardian scope ships only in stage packages.
package.preload["hack.guardian_scope"] = function() return dofile("tools/stages/guardian-scope.lua") end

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

local function fixture(previousAdapter, variant, otherRoom)
  local adapter = dofile(previousAdapter or oldAdapter)
  local isSpell = variant == "spell"
  local isHeart = previousAdapter ~= nil and not isSpell
  local generation = isSpell and 137 or isHeart and 107 or 38
  local night = isSpell and 13 or isHeart and 11 or 5
  local seat = 1
  local session = Session.new("serve")
  config = { stageName = "Campaign", stageMap = "F_Opening01", stagePlayerSeats = {} }
  for i = 1, 4 do
    local name = "Player" .. i
    assert(Session.join(session, name, i))
    config.stagePlayerSeats[name] = i
  end
  local hero = { ObjectId = 40000, Health = 1, MaxHealth = 30 }
  local room = { Name = otherRoom or "F_PreBoss01",
    Encounter = { Name = otherRoom and "GeneratedF" or "Shop", Completed = true } }
  local pom = { ObjectId = 2000031, Name = "StackUpgrade", OnUsedFunctionName = "UseLoot", StackOnly = true }
  if isHeart then
    pom = { ObjectId = 2000031, Name = "MaxHealthDrop", OnUsedFunctionName = "UseConsumableItem",
      ResourceCosts = { Money = 0 }, BaseResourceCosts = { Money = 0 }, AddMaxHealth = 25 }
  elseif isSpell then
    pom = { ObjectId = 2000031, Name = "SpellDrop", OnUsedFunctionName = "OpenSpellScreen",
      ResourceCosts = { Money = 0 }, BaseResourceCosts = { Money = 0 } }
  end
  local door = { ObjectId = 42, Name = "ErebusExitDoor", OnUsedFunctionName = "AttemptUseDoor",
    ReadyToUse = true, Room = { Name = "F_Boss01" } }
  local mapState = { ActiveUseTarget = pom }
  local g = {
    CurrentRun = { Hero = hero, CurrentRoom = room }, SessionState = { MapLoads = generation }, SessionMapState = mapState,
    MapState = { RoomRequiredObjects = {[pom.ObjectId] = pom}, OfferedExitDoors = {[door.ObjectId] = door} },
    LootObjects = {[pom.ObjectId] = pom}, ActiveScreens = {}, ScreenAnchors = {},
    ActiveEnemies = {},
    GameState = { UseRecord = {}, Resources = { Money = isSpell and 444 or isHeart and 170 or 288 }, TextLinesRecord = {} },
    GetConfigOptionValue = function() return false end, GetUseTargetId = function() return -1 end,
    IdExists = function() return true end, IsUseable = function() return true end, HasResources = function() return true end,
    CheckSpecialDoorRequirement = function() end,
  }
  local removed = false
  if isHeart or isSpell then
    g.LootObjects, g.MapState.ActiveObstacles = {}, { [pom.ObjectId] = pom }
    g.GetResourceAmount = function(name) return g.GameState.Resources[name] or 0 end
    g.IdExists = function(args) return args.Id ~= pom.ObjectId or not removed end
  end
  if isHeart then
    g.AddMaxHealth = function(amount, source) assert(source == pom); hero.MaxHealth = hero.MaxHealth + amount end
    g.UseConsumableItem = function(source)
      assert(source == pom)
      g.AddMaxHealth(source.AddMaxHealth, source)
      g.MapState.RoomRequiredObjects[source.ObjectId] = nil
    end
  elseif isSpell then
    g.OpenSpellScreen = function(source)
      assert(source == pom)
      g.ActiveScreens.SpellScreen = { Name = "SpellScreen", Source = source, KeepOpen = true, Components = {} }
      g.MapState.RoomRequiredObjects[source.ObjectId] = nil
    end
  end
  rom = { game = g }
  function g.AreScreensActive() return next(g.ActiveScreens) ~= nil end
  function g.GetTopScreen() return g.ActiveScreens.UpgradeChoice or g.ActiveScreens.SpellScreen end
  function g.HasWaitUntil(event)
    local screen = g.GetTopScreen()
    return screen ~= nil and event == "ScreenInput" .. screen.Name
  end
  function g.CheckRoomExitsReady() return not next(g.MapState.RoomRequiredObjects) end
  local load = { name = room.Name, mapState = mapState }
  local position, presses, nativeCallbacks = 0, 0, 0
  local game = { session = session, hostSeat = seat,
    ActiveRoom = function() return room end, LoadedRoom = function() return load end,
    NightStatus = function() return { phase = "active", generation = night, roomId = generation } end,
    BindHero = function(_, player) if player == seat then return hero.ObjectId end end,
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
        if isHeart then
          g.UseConsumableItem(pom)
        elseif isSpell then
          g.OpenSpellScreen(pom)
        else
          local screen = { Name = "UpgradeChoice", Source = pom, KeepOpen = true }
          g.CurrentLootData, g.ActiveScreens.UpgradeChoice, g.ScreenAnchors.ChoiceScreen = pom, screen, screen
        end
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
    return adapter.submit(game, "campaign", {"env", "campaign", id, tostring(generation), token})
  end
  local first = assert(findOffer(publish(), "interact", pom.Name))
  assert(first.required == "true" and first.cost == ((isHeart or isSpell) and "Money/0" or nil)
    and first.distance == "1106" and first.focused == "true")
  assert(submit("original", first.campaignOffer))
  local rows
  for _ = 1, 610 do rows = publish() end
  local failed = assert(find(rows, "campaignAck", "original"))
  local reason = isSpell and "stock_spell_source_unconfirmed"
    or isHeart and "stock_use_unconfirmed" or "stock_pickup_source_unconfirmed"
  assert(failed.reason == reason and failed.pressed == "true")
  assert(presses == 1 and nativeCallbacks == 0)
  assert(not findOffer(rows, "interact", pom.Name) and not findOffer(rows, "exit"))
  return { g = g, game = game, pom = pom, room = room, map = mapState, original = first, failed = failed,
    publish = publish, submit = submit, reload = function() adapter = dofile(newAdapter) end,
    remove = function() g.MapState.ActiveObstacles[pom.ObjectId] = nil; removed = true end,
    counts = function() return presses, nativeCallbacks end }
end

if arg[3] then
  if arg[4] then
    local file = assert(io.open(arg[4], "r"))
    local snapshot = file:read("*a")
    file:close()
    for _, text in ipairs({ "generation=137", "map=F_PreBoss01", "focusedObject=2000031",
      "focusedKey=SpellDrop", "token=c4195", "pressed=true", "reason=stock_spell_source_unconfirmed", "distance=1106" }) do
      assert(snapshot:find(text, 1, true), text)
    end
  end
  for _, map in ipairs({ "F_PreBoss01", "F_Combat07" }) do
    local f = fixture(arg[3], "spell", map == "F_Combat07" and map or nil)
    f.reload()
    local rows = f.publish()
    local proof = assert(find(rows, "campaignFact", "requiredLootRetry"))
    assert(proof.key == "original" and proof.sourceName == "SpellDrop" and proof.handler == "OpenSpellScreen")
    assert(proof.spellOpened == "false" and proof.money == "444" and proof.map == map)
    local offer = assert(findOffer(rows, "interact", "SpellDrop"))
    assert(offer.requiredLootRetry == "original" and offer.useApproachRange == "120")
    assert(not f.submit("stale-spell", f.original.campaignOffer) and f.submit("retry-spell", offer.campaignOffer))
    f.publish()
    assert(f.g.GetDistance() < 1106 and f.counts() == 1)
    for _ = 1, 32 do rows = f.publish() end
    local ack = assert(find(rows, "campaignAck", "retry-spell"))
    assert(ack.state == "completed" and ack.reason == "stock_spell_presentation_observed" and ack.pressed == "true")
    assert(ack.sourceId == offer.id and ack.requiredLootRetry == "original" and ack.waiter == "ScreenInputSpellScreen")
    assert(not ack.traitAcquired and f.g.CurrentRun.Hero.SlottedSpell == nil)
    local original = assert(find(rows, "campaignAck", "original"))
    for key, value in pairs(f.failed) do assert(original[key] == value) end
    assert(f.g.GameState.Resources.Money == 444 and not findOffer(rows, "exit"))
    -- Even if the original object is retained after opening, do not issue another replay.
    f.g.ActiveScreens.SpellScreen, f.g.MapState.RoomRequiredObjects[f.pom.ObjectId] = nil, f.pom
    assert(not findOffer(f.publish(), "interact", "SpellDrop"))
  end

  for _, invalidate in ipairs({
    function(f) f.pom.ResourceCosts.Money = 100 end,
    function(f) f.pom.BaseResourceCosts.Money = 100 end,
    function(f) f.g.ActiveScreens.SpellScreen = { Name = "SpellScreen", Source = f.pom } end,
    function(f)
      local state = f.game.campaignActions
      state.spellPickup = { scope = state.scope, source = f.pom }
    end,
    function(f) f.g.MapState.RoomRequiredObjects[f.pom.ObjectId] = nil end,
    function(f)
      local ack = f.game.campaignActions.requests.original
      ack.key, ack.reason, ack.generation = "MaxHealthDrop", "stock_use_unconfirmed", "107"
    end,
  }) do
    local f = fixture(arg[3], "spell")
    invalidate(f)
    f.reload()
    assert(not find(f.publish(), "campaignFact", "requiredLootRetry"))
  end
  print("ok G137 stale focus reload, exact unchanged stock spell source and one new opening")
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

if arg[2] then
  local f = fixture(arg[2])
  f.reload()
  local rows = f.publish()
  local proof = assert(find(rows, "campaignFact", "requiredLootRetry"))
  assert(proof.key == "original" and proof.sourceName == "MaxHealthDrop" and proof.handler == "UseConsumableItem")
  assert(proof.healthActor == "40000" and proof.maxHp == "30" and proof.money == "170" and proof.cost == "Money/0")
  local offer = assert(findOffer(rows, "interact", f.pom.Name))
  assert(offer.requiredLootRetry == "original" and offer.useApproachRange == "120")
  assert(not f.submit("stale-heart", f.original.campaignOffer) and f.submit("retry-heart", offer.campaignOffer))
  f.publish()
  assert(f.g.GetDistance() < 1106 and f.counts() == 1)
  for _ = 1, 27 do f.publish() end
  assert(find(f.publish(), "campaignAck", "retry-heart").state == "accepted")
  assert(f.g.CurrentRun.Hero.MaxHealth == 55 and f.g.GameState.Resources.Money == 170)
  f.remove()
  rows = f.publish()
  local ack = assert(find(rows, "campaignAck", "retry-heart"))
  assert(ack.state == "completed" and ack.reason == "stock_max_health_pickup_observed")
  assert(ack.pressed == "true" and ack.requiredLootRetry == "original" and ack.healthActor == "40000")
  assert(ack.sourceId == offer.id and ack.handlerObserved == offer.handler and ack.sourceName == f.pom.Name)
  assert(ack.maxHpBefore == "30" and ack.maxHpAfter == "55" and ack.moneyBefore == "170" and ack.moneyAfter == "170")
  assert(ack.itemRemoved == "true" and ack.requiredCleared == "true")
  local previous = assert(find(rows, "campaignAck", "original"))
  for key, value in pairs(f.failed) do assert(previous[key] == value) end
  assert(findOffer(rows, "exit"))

  for _, invalidate in ipairs({
    function(candidate) candidate.pom.ResourceCosts.Money = 125 end,
    function(candidate) candidate.pom.BaseResourceCosts.Money = 125 end,
    function(candidate) candidate.pom.BlockUse = true end,
    function(candidate) candidate.g.MapState.ActiveObstacles[candidate.pom.ObjectId] = {} end,
  }) do
    local candidate = fixture(arg[2])
    invalidate(candidate)
    candidate.reload()
    assert(not find(candidate.publish(), "campaignFact", "requiredLootRetry"))
  end
  print("ok G107 heart recovery requires native health increase, zero debit and exact retirement")
end
