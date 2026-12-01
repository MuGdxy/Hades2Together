-- Installed only in disposable stage packages.
local Session = import("protocol/session.lua")
local GuestInput = import("hack/guest_input.lua")
local StockBoon = import("hack/stock_boon.lua")
local SeatContext = import("hack/seat_context.lua")
local Bridge = import("dev/bridge.lua")

local Boundary = {}
local weapon, special = "PoseidonWeaponBoon", "PoseidonSpecialBoon"
local downedSeats = { HandoffGuestDown = 2, HandoffPrimaryDown = 1 }
local seats = {
  { 23, 40, {} },
  { 14, 35, { { weapon, "Rare" } } },
  { 9, 31, { { special, "Common" } } },
  { 18, 44, { { weapon, "Common" }, { special, "Epic" } } },
}

local function scoped(game, stock)
  if not config.stageName or config.stagePlayerSeats == nil or game.privateCrossroads
    or not Session.isAuthority(game.session)
    or stock.GetConfigOptionValue({ Name = "AllowSaveLoad" }) ~= false then return end
  local room = game:ActiveRoom(stock)
  local load = room and not room.Leaving and game:LoadedRoom(room)
  if load and load.generation == stock.SessionState.MapLoads then return load end
end

local function traits(stock, unit, seat, generation, options)
  local list = {}
  for _, option in ipairs(options) do
    local name, rarity = table.unpack(option)
    local trait = stock.GetProcessedTraitData({ Unit = unit, TraitName = name, Rarity = rarity, StackNum = 1 })
    assert(trait and trait.Name == name and trait.Rarity == rarity and trait.StackNum == 1, "fixture trait unavailable")
    trait.Id = ("h2t-fixture/%d/%d/%s"):format(generation, seat, name)
    trait.SourceName = "PoseidonUpgrade"
    list[#list + 1] = trait
  end
  return list
end

local function seed(game, stock, fixture, load)
  local run = stock.CurrentRun
  local units, prepared = {}, {}
  for seat, row in ipairs(seats) do
    local unit = seat == game.hostSeat and run.Hero or game:BoundGuestUnit(seat)
    if not unit or unit.IsDead or not game:BindHero(seat) then return end
    units[seat] = unit
    prepared[seat] = traits(stock, unit, seat, load.generation, row[3])
  end
  if scoped(game, stock) ~= load or stock.CurrentRun ~= run then return end
  for seat, unit in ipairs(units) do
    if game:BindHero(seat) ~= unit.ObjectId then return end
  end
  if config.stageBoundary == "HandoffPrimaryDown" then
    -- The primary uses the stock inventory, including its ordinary boon setup.
    stock.AddTraitToHero({ TraitName = weapon, Rarity = "Rare", StackNum = 1,
      SkipUIUpdate = true, SkipNewTraitHighlight = true })
    local held = StockBoon.readHeld(run.Hero)
    assert(held and #held == 1 and held[1].name == weapon and held[1].rarity == "Rare", "primary fixture boon unavailable")
    if scoped(game, stock) ~= load or stock.CurrentRun ~= run then return end
  end
  for seat, row in ipairs(seats) do
    local unit = units[seat]
    if seat ~= game.hostSeat then
      -- A guest seat's hero table keeps its traits for the run (D047 P2): grant
      -- them the retail way, in that seat's context.
      for _, trait in ipairs(prepared[seat]) do
        SeatContext.scoped(game:SeatContext(), run, unit, stock.AddTraitToHero,
          { TraitData = trait, PreProcessedForDisplay = true, SkipAddToHUD = true, SkipNewTraitHighlight = true })
      end
    end
    unit.Health, unit.MaxHealth = row[1], row[2]
  end
  fixture.seeded, fixture.seedLoad = true, load
end

function Boundary.reserve(game)
  if not config.stageBoundary or game.stageBoundary then return end
  local fixture = {}
  game.stageBoundary = fixture
  if not config.stagePlayerSeats or game.privateCrossroads or not Session.isAuthority(game.session)
    or Session.capacity(game.session) ~= 4 or rom.game.GetConfigOptionValue({ Name = "AllowSaveLoad" }) ~= false then
    fixture.reason = "isolated-stage-required"
    return
  end
  for seat = 1, 4 do
    local slot = game.session.slots[seat]
    if slot and slot.name ~= "Player" .. string.char(64 + seat) then
      fixture.reason = "unexpected-seat-owner"
      return
    end
  end
  for seat = 1, 4 do
    if not game.session.slots[seat] then
      local name = "Player" .. string.char(64 + seat)
      assert(Session.join(game.session, name, seat) == seat)
      Session.release(game.session, seat)
    end
  end
end

local function survivor(game)
  local inputs = GuestInput.states(game)
  for seat = 1, 4 do
    local slot, input = game.session.slots[seat], inputs[seat]
    local unit = seat ~= game.hostSeat and slot and slot.connected and input and input.ready
      and input.session == game.session and input.slot == slot
      and input.connectionGeneration == (slot.connectionGeneration or 1) and game:BoundGuestUnit(seat)
    if unit and unit.Health > 0 and not unit.IsDead and rom.game.IsAlive({ Id = unit.ObjectId }) == true then
      return seat, unit
    end
  end
end

function Boundary.update(game)
  local fixture, stock = game.stageBoundary, rom.game
  if not fixture or fixture.reason or fixture.request or config.stageName ~= "RoomBoundary" then return end
  local load = scoped(game, stock)
  if not load or load.name ~= config.stageMap or not load.room.H2TStageEmptyRoom then return end
  if not fixture.seeded then
    local ok = pcall(seed, game, stock, fixture, load)
    if not ok then fixture.reason = "initial-seat-setup-failed" end
  end
  if fixture.seedLoad ~= load or fixture.downed then return end
  if config.stageBoundary == "HandoffGuestDown" then
    local unit = game:BoundGuestUnit(downedSeats.HandoffGuestDown)
    if not unit then return end
    unit.Health, unit.IsDead = 0, true
    fixture.downed = true
  elseif config.stageBoundary == "HandoffPrimaryDown" and survivor(game) then
    if not game.StagePrimaryDown then
      fixture.reason = "primary-down-adapter-unavailable"
      return
    end
    local ok, reason = game:StagePrimaryDown()
    if ok then fixture.downed = true else fixture.reason = reason or "primary-down-rejected" end
  end
end

local function ordinaryDoor(stock)
  local selected
  for id, door in pairs(stock.MapState.OfferedExitDoors or {}) do
    if door.ObjectId == id and not door.InUse and not door.SkipUnlock and not door.EncounterCost
      and not door.HealthCost and not door.OnUnlockThreadedFunctionName and not door.PreExitsUnlockedFunctionName
      and not door.ReturnToPreviousRoom and not door.ReturnToPreviousRoomName
      and stock.IdExists({ Id = id }) and stock.GetName({ Id = id }) == door.Name
      and stock.CheckSpecialDoorRequirement(door) == nil then
      for _, event in ipairs(door.OnUseEvents or {}) do
        if event.FunctionName == "AttemptUseDoor" and (not selected or id < selected.ObjectId) then
          selected = door
        end
      end
    end
  end
  return selected
end

local function handoffReady(game, stock, fixture, load, night)
  local downed = downedSeats[config.stageBoundary]
  local primaryDown = downed == game.hostSeat
  local seat = primaryDown and survivor(game)
  if config.stageName == "RoomBoundary" and fixture and fixture.seedLoad == load and not fixture.request
    and load and load.name == "F_Combat01" and load.room.H2TStageEmptyRoom and night
    and night.phase == "active" and night.generation and night.roomGeneration == load.generation
    and (not downed or fixture.downed)
    and (not primaryDown or seat and game.UseWhilePrimaryDown) and game:InputAllowed()
    and stock.CheckRoomExitsReady(load.room) == true then
    return ordinaryDoor(stock), seat
  end
end

local function seatActor(actors, wanted)
  for _, actor in ipairs(actors.heroes) do
    if actor.playerId == wanted then return actor end
  end
end

local function revived(after, request)
  local before = seatActor(request.before, request.downed)
  if not after.alive or after.hp ~= 1 or after.maxHp ~= before.maxHp
    or not after.heldBoons or #after.heldBoons ~= #before.heldBoons then return "unconfirmed" end
  for index, left in ipairs(before.heldBoons) do
    local right = after.heldBoons[index]
    if left.name ~= right.name or left.rarity ~= right.rarity or left.stacks ~= right.stacks then return "unconfirmed" end
  end
  return "confirmed"
end

function Boundary.submit(game, verb, words)
  local stock = rom.game
  local generation = #words == 3 and words[3]:match("^@([1-9]%d*)$")
  if not generation then return nil, "map-generation-required" end
  local load = scoped(game, stock)
  if not load or load.generation ~= tonumber(generation) then return nil, "map-generation-changed" end
  if verb == "kill-all" then return game:KillAll() end
  local fixture = game.stageBoundary
  local night = game.NightStatus and game:NightStatus()
  local door, survivorSeat = handoffReady(game, stock, fixture, load, night)
  if not door then return nil, "handoff-preconditions-unavailable" end
  local before = game:ReadActors()
  if #before.heroes ~= 4 or not before.room then return nil, "four-bound-seats-required" end
  local downed = downedSeats[config.stageBoundary]
  if downed then
    local actor = seatActor(before, downed)
    if not actor or actor.alive ~= false or actor.hp ~= 0 or not actor.heldBoons or #actor.heldBoons == 0 then
      return nil, "downed-seat-readback-needed"
    end
  end
  local request = { before = before, run = stock.CurrentRun, roomGeneration = load.generation,
    nightGeneration = night.generation, state = "pending", door = door.ObjectId, downed = downed }
  fixture.request = request
  local scheduled = pcall(stock.thread, function()
    if scoped(game, stock) ~= load or stock.CurrentRun ~= request.run or ordinaryDoor(stock) ~= door
      or stock.CheckRoomExitsReady(load.room) ~= true then
      request.state, request.reason = "rejected", "handoff-scope-changed"
      return
    end
    local ok = pcall(function()
      local destination = stock.CreateRoom(stock.RoomData.F_Combat02, {
        SkipChooseEncounter = true, SkipChooseReward = true,
        RoomOverrides = { H2TStageEmptyRoom = true, NoReward = true, SkipSave = true,
          Encounter = stock.DeepCopyTable(stock.EncounterData.Empty) },
      })
      if scoped(game, stock) ~= load or stock.CurrentRun ~= request.run or ordinaryDoor(stock) ~= door then
        request.state, request.reason = "rejected", "handoff-scope-changed"
        return
      end
      stock.AssignRoomToExitDoor(door, destination)
      door.ReadyToUse = true
      request.destination = destination
      if survivorSeat then
        local seat, unit = survivor(game)
        if seat ~= survivorSeat then
          request.state, request.reason = "rejected", "survivor-binding-changed"
          return
        end
        for _, id in ipairs(stock.GetInactiveIds({ Name = "ExitDoors" }) or {}) do
          if id == door.ObjectId then
            stock.Activate({ Id = id })
            break
          end
        end
        if stock.IsUseable({ Id = door.ObjectId }) ~= true then stock.UseableOn({ Id = door.ObjectId }) end
        stock.Teleport({ Id = unit.ObjectId, DestinationId = door.ObjectId, OffsetY = 40 })
        if scoped(game, stock) ~= load or stock.CurrentRun ~= request.run then
          request.state, request.reason = "rejected", "handoff-scope-changed"
          return
        end
        local used, reason = game:UseWhilePrimaryDown(seat, door.ObjectId)
        if not used then request.state, request.reason = "rejected", reason or "survivor-door-rejected" end
      else
        stock.AttemptUseDoor(door, {})
      end
      if not survivorSeat and request.run.CurrentRoom ~= destination then
        request.state, request.reason = "rejected", "stock-door-did-not-leave"
      end
    end)
    if not ok then request.state, request.reason = "failed", "stock-door-dispatch-failed" end
  end)
  if not scheduled then request.state, request.reason = "failed", "stock-scheduler-failed" end
  return 1
end

function Boundary.report(report, game, actors, roomReady)
  local fixture, stock = game.stageBoundary, rom.game
  if not fixture then return end
  local load = scoped(game, stock)
  local night = game.NightStatus and game:NightStatus()
  local request = fixture.request
  local door = handoffReady(game, stock, fixture, load, night)
  local basis = config.stageName == "RoomBoundary" and "independent-seed" or "direct-start"
  if config.stageBoundary == "Returned" then basis = "prepared-hub" end
  local ready = roomReady and load and load.name == config.stageMap
    and (config.stageName ~= "RoomBoundary" or fixture.seeded)
  local downed = downedSeats[config.stageBoundary]
  local downActor = downed and seatActor(actors, downed)
  local waitingSurvivor = config.stageBoundary == "HandoffPrimaryDown" and not fixture.downed and not survivor(game)
  local revival = "none"
  if downed then ready = ready and fixture.downed and downActor and downActor.hp == 0 and downActor.alive == false end
  local departureDoor
  if config.stageBoundary == "DepartureReady" then
    local id = 420947 -- Retail Underworld departure in Hub_PreRun.
    local object = stock.MapState and (stock.MapState.ActiveObstacles or {})[id]
    if ready and object and object.OnUsedFunctionName == "UseEscapeDoor"
      and stock.IdExists({ Id = id }) and stock.IsUseable({ Id = id }) == true then departureDoor = id end
    ready = departureDoor ~= nil and night and night.phase == "hub" and night.room == "Hub_PreRun"
  elseif config.stageBoundary == "Departed" then
    ready = ready and night and night.phase == "active" and night.room == "F_Opening01"
  elseif config.stageBoundary == "Returned" then
    ready = ready and night and (night.phase == "hub" or night.phase == "retired")
      and night.room == "Hub_Main" and stock.CurrentRun.Hero.IsDead == true
  end
  if request then
    local destination = load and load.name == "F_Combat02" and load.room == request.destination
      and load.generation > request.roomGeneration
    local confirmedRoom = destination and actors.room and actors.room.id ~= request.before.room.id
    if request.state == "pending" and load and load.generation ~= request.roomGeneration then
      if not destination then
        request.state, request.reason = "failed", "unexpected-destination"
      elseif confirmedRoom and night and night.roomGeneration == load.generation then
        if night.phase == "active" and night.generation == request.nightGeneration and stock.CurrentRun == request.run then
          request.state = "committed"
        else
          request.state, request.reason = "failed", "night-changed"
        end
      end
    end
    basis = "stock-door"
    ready = request.state == "committed" and confirmedRoom and roomReady
    if ready and request.downed and not request.arrival then
      local actor = seatActor(actors, request.downed)
      if actor and actor.id and actor.heldBoons and type(actor.alive) == "boolean" then
        request.arrival, request.revival = actor, revived(actor, request)
      end
    end
    if request.state == "committed" and request.downed then revival = request.revival or "waiting" end
    report:write(("boundaryBefore=%s instance=%d mapGeneration=%d nightGeneration=%d\n"):format(
      request.before.room.name, request.before.room.id, request.roomGeneration, request.nightGeneration))
    for _, actor in ipairs(request.before.heroes) do
      report:write(Bridge.actorLine("hero", actor):gsub("^hero ", "boundaryBeforeHero "), "\n")
    end
    if request.arrival then
      report:write(Bridge.actorLine("hero", request.arrival):gsub("^hero ", "boundaryArrivalHero "), "\n")
    end
  end
  local reason = request and request.reason or fixture.reason
  local state = request and request.state or fixture.reason and "failed" or ready and "ready" or "starting"
  report:write(("boundary=%s basis=%s state=%s handoffReady=%s door=%s departureDoor=%s reviveSeat=%s waitingSurvivor=%s revival=%s%s\n"):format(
    config.stageBoundary, basis, state,
    tostring(door ~= nil and ready == true), door and door.ObjectId or request and request.door or "none", departureDoor or "none",
    downed or "none", tostring(waitingSurvivor), revival, reason and (" reason=" .. reason:gsub("%c", " ")) or ""))
  return ready == true
end

return Boundary
