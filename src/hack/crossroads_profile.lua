local Journal = import("hack/crossroads_checkpoint.lua")
local State = import("hack/crossroads_state.lua")
local Messages = import("protocol/messages.lua")
local Profile = {}

local function boundedRead(path, count)
  local file, reason, code = io.open(path, "rb")
  if not file then return nil, reason, code end
  local text = file:read(count + 1)
  file:close()
  assert(text and #text <= count, "invalid private profile metadata")
  return text
end

local function clean(reason)
  return tostring(reason):gsub("%c", " "):sub(1, 260)
end

function Profile.new(session)
  local root, token = os.getenv("H2T_PRIVATE_ROOT"), os.getenv("H2T_PRIVATE_RUN")
  local epoch = tonumber(os.getenv("H2T_PRIVATE_EPOCH"))
  local name = root and root:match("[\\/]([a-z0-9_%-]+)$")
  assert(name and #name <= 48 and token and #token == 32 and token:match("^%x+$")
    and epoch and epoch >= 1 and epoch <= 4000000000 and epoch % 1 == 0
    and os.getenv("USERPROFILE") == root .. "\\sandbox", "private launcher environment required")
  assert(boundedRead(root .. "/profile.id", 48) == name, "private profile marker mismatch")
  assert(boundedRead(root .. "/active.run", 32) == token, "private launcher ownership mismatch")
  local roster = assert(boundedRead(root .. "/roster.txt", 260))
  local names, seen = {}, {}
  for player in roster:gmatch("[^\n]+") do
    assert(Messages.validHello(Messages.hello(player)) and not seen[player], "invalid private profile roster")
    names[#names + 1], seen[player] = player, true
  end
  assert(#names == 4 and roster == table.concat(names, "\n") .. "\n", "private profile requires four names")
  for seat, player in ipairs(names) do
    session.slots[seat] = { name = player, connected = false, connectionGeneration = 0 }
  end
  return { name = name, names = names, root = root, token = token, ioRoot = root .. "/" .. token,
    requestBase = epoch * 1000000, generation = 0,
    state = "starting", reason = "waiting for first stock Crossroads setup" }
end

function Profile.bootstrap(profile, game, g)
  local ok, reason = pcall(function()
    assert(g.GetConfigOptionValue({ Name = "AllowSaveLoad" }) == false and g.GameState == nil
      and g.CurrentRun == nil and g.HubRoomData.Hub_Main and not g.RoomData.Hub_Main and g.RoomData.F_Combat01,
      "private Crossroads requires a fresh save-disabled retail Hub_Main process")
    local start, initialize, deathLoop = g.StartNewGame, g.InitializeMetaUpgradeState, g.StartDeathLoop
    assert(type(start) == "function" and type(initialize) == "function" and type(deathLoop) == "function",
      "private Crossroads stock bootstrap functions unavailable")
    local checkpoint, readError = Journal.read(profile.root)
    if readError then
      assert(checkpoint, readError)
      profile.warning = "ignored unreadable checkpoint slot: " .. clean(readError)
    end
    local initialized, markerError, code = boundedRead(profile.root .. "/initialized", 1)
    assert(initialized == "1" or not initialized and code == 2, markerError or "invalid checkpoint marker")
    assert(checkpoint or not initialized, "private profile checkpoint missing")
    profile.generation = checkpoint and checkpoint.generation or 0
    profile.payload = checkpoint and checkpoint.payload
    profile.value = checkpoint and checkpoint.value
    profile.initialized = initialized == "1"

    -- RoomLogic calls StartNewGame in OnPreThingCreation. The retail function
    -- constructs GameState, calls InitializeMetaUpgradeState and then creates
    -- its hero. Restore in that gap before OnAnyLoad sets up anything in Hub_Main.
    g.StartNewGame = function(map, ...)
      assert(map == "Hub_Main" and g.GameState == nil and g.CurrentRun == nil,
        "private profile was started outside its empty Crossroads")
      g.StartNewGame = start
      local function restore()
        -- Each application receives a fresh copy of the committed value.
        State.restore(g, profile, assert(Journal.decode(checkpoint.payload)))
      end
      local initializedState = false
      g.InitializeMetaUpgradeState = function(...)
        g.InitializeMetaUpgradeState = initialize
        initialize(...)
        if checkpoint then restore() end
        initializedState = true
      end
      -- StartNewGame builds an equipment-aware run template before any hub
      -- gameplay. A reopen has already committed its economy. Suppress this
      -- template's resource effects before stock can mutate counters or queue
      -- presentations, then restore the complete allowlist after construction.
      local addResource, spendResource = g.AddResource, g.SpendResource
      if checkpoint then
        g.AddResource = function() end
        g.SpendResource = function() return false end
      end
      local started, failure = pcall(start, "F_Combat01", ...)
      g.InitializeMetaUpgradeState = initialize
      g.AddResource, g.SpendResource = addResource, spendResource
      if started and initializedState and checkpoint then started, failure = pcall(restore) end
      if not started or not initializedState or not g.CurrentRun or not g.CurrentRun.Hero then
        profile.failure = clean(failure or "private profile restore boundary missed")
        error(profile.failure, 0)
      end
      profile.restored = true
      -- The stock callback returns for a hub with a completed/ended run.
      g.CurrentRun.Hero.IsDead = true
    end

    -- OnAnyLoad runs ordinary obstacle/quest initialization first. Its initial
    -- hub event normally handles a death and modifies run history. Enter the
    -- ordinary Crossroads transition used by subsequent Hub_Main loads.
    g.StartDeathLoop = function(hub, ...)
      assert(profile.restored and hub == g.HubRoomData.Hub_Main and not g.CurrentHubRoom,
        "private Crossroads initial hub transition mismatch")
      g.StartDeathLoop = deathLoop
      profile.entering = true
      local entered, failure = pcall(g.DeathAreaRoomTransition, hub)
      if not entered then
        profile.failure = clean(failure)
        error(profile.failure, 0)
      end
      profile.entered = true
    end
    -- Private progression stays local. Both stock achievement paths call this
    -- platform function, and ordinary hub entry sets platform presence.
    g.UnlockAchievement = function() end
    g.SendProgressionEvents = function() end
    g.SetRichPresence = function() end
    game:Install()
    for _, name in ipairs({ "GiveGift", "GardenPlantSeed", "UseGardenPlot", "GardenGiveBonusSeed", "CashOutQuest",
      "HandleCosmeticShopPurchase", "DoCosmeticShopPurchase" }) do
      local original = assert(g[name], "missing private checkpoint boundary " .. name)
      g[name] = function(...)
        if not profile.restored or not g.CurrentHubRoom or g.CurrentHubRoom.Name ~= "Hub_Main" then
          return original(...)
        end
        profile.inFlight = (profile.inFlight or 0) + 1
        local results = table.pack(pcall(original, ...))
        profile.inFlight = profile.inFlight - 1
        if not results[1] then
          profile.failure = "unfinished stock " .. name .. ": " .. clean(results[2])
          error(results[2], 0)
        end
        return table.unpack(results, 2, results.n)
      end
    end
  end)
  if not ok then
    profile.state, profile.failure = "failed", clean(reason)
    error(reason, 0)
  end
end

local function quiet(profile, game, g)
  if not profile.entered or not game:IsRoomReady("Hub_Main") or not game:InputOwner()
    or g.GameState.Hades2TogetherGardenFixture then return nil, "waiting for the private Crossroads" end
  if g.GetConfigOptionValue({ Name = "AllowSaveLoad" }) ~= false then return nil, "stock save guard changed" end
  if g.StoredGameState then return nil, "waiting for the ordinary Crossroads state" end
  if (profile.inFlight or 0) > 0 or g.PlayingTextLines or next(g.ActiveScreens or {})
    or not game:InputAllowed() then return nil, "waiting for stock interactions to finish" end
  return true
end

local function fundsText(funds)
  local parts = {}
  for resource, amount in pairs(funds) do parts[#parts + 1] = resource .. "=" .. tostring(amount) end
  table.sort(parts)
  return table.concat(parts, " ")
end

function Profile.committedSummary(profile)
  local lines = {}
  local value = profile.value
  if not value then return "" end
  local wallet = value.ledgers.wallet or { balances = {}, events = {}, spends = {} }
  lines[#lines + 1] = "committedMoros=" .. tostring(value.stock.QuestStatus.QuestUnlockMoros or "unavailable")
  for seat, name in ipairs(profile.names) do
    local funds = seat == 1 and value.stock.Resources or wallet.balances[name] or {}
    lines[#lines + 1] = "committedWallet seat=" .. seat .. " " .. fundsText(funds)
  end
  for plot, row in ipairs(value.plots) do
    lines[#lines + 1] = ("committedPlot plot=%d serial=%d seed=%s ripe=%s"):format(
      plot, row.TimesUsed, row.SeedName or "none", tostring(row.ReadyForHarvest == true))
    local event = ("garden:%d:%d"):format(plot, row.TimesUsed)
    local record = value.ledgers.garden and value.ledgers.garden.records[event]
    if record then
      for seat, outcome in ipairs(record.outcomes) do
        local bonus = seat == 1 and record.primaryBonus or record.bonuses and record.bonuses[tostring(seat)]
        local line = ("committedOutcome plot=%d seat=%d crop=%s state=%s %s"):format(
          plot, seat, tostring(outcome.key), record.phase or "planted", fundsText(outcome.resources))
        if bonus and bonus.seed then line = line .. " bonus=" .. bonus.seed end
        lines[#lines + 1] = line
      end
    end
  end
  local paid = wallet.spends["gift:dora-first"]
  if paid then
    for seat, name in ipairs(profile.names) do
      if paid.name == name then lines[#lines + 1] = "committedDoraGift seat=" .. seat end
    end
  end
  return table.concat(lines, "\n") .. "\n"
end

local function currentRoster(profile, game)
  for seat, name in ipairs(profile.names) do
    assert(game.session.slots[seat] and game.session.slots[seat].name == name,
      "authority roster changed")
  end
  assert(game.hostSeat == 1 and #game.session.slots == #profile.names, "stock primary seat changed")
end

local function checkpoint(profile, game, g)
  currentRoster(profile, game)
  local value = State.capture(g, profile)
  local payload = Journal.encode(value)
  if payload ~= profile.payload then
    local generation = profile.generation + 1
    assert(boundedRead(profile.root .. "/active.run", 32) == profile.token, "lost private profile writer ownership")
    assert(Journal.commit(profile.root, generation, payload))
    profile.generation, profile.payload, profile.value = generation, payload, assert(Journal.decode(payload))
  end
  if not profile.initialized then
    assert(Journal.publish(profile.root .. "/initialized", profile.root .. "/initialized.tmp", "1"))
    profile.initialized = true
  end
end

function Profile.update(profile, game, g)
  if profile.frozen then
    if boundedRead(profile.ioRoot .. ".stop", 32) ~= profile.stopRequest then
      g.RemoveInputBlock({ Name = "H2TPrivateCheckpointStop" })
      profile.frozen, profile.stopRequest, profile.state = nil, nil, "committed"
    end
    return
  end
  if profile.failure then
    profile.state, profile.reason = "failed", profile.failure
    return
  end
  local now = os.clock()
  if now < (profile.nextCheck or 0) then return end
  profile.nextCheck = now + 0.25
  local ready, reason = quiet(profile, game, g)
  if not ready then
    profile.state, profile.reason = profile.entering and "pending" or "starting", reason
    return
  end
  local ok, err = pcall(checkpoint, profile, game, g)
  if not ok then
    profile.state, profile.reason = "failed", clean(err)
    return
  end
  profile.state, profile.reason = "committed", nil
  local request = boundedRead(profile.ioRoot .. ".stop", 32)
  if not request or #request ~= 32 or not request:match("^%x+$") then return end
  local receipt = ("privateStopProfile=%s run=%s request=%s checkpoint=%d\n"):format(
    profile.name, profile.token, request, profile.generation) .. Profile.committedSummary(profile) .. "privateStop=complete\n"
  g.AddInputBlock({ Name = "H2TPrivateCheckpointStop" })
  local published, failure = Journal.publish(profile.ioRoot .. ".ack", profile.ioRoot .. ".ack.tmp", receipt)
  if not published then
    g.RemoveInputBlock({ Name = "H2TPrivateCheckpointStop" })
    profile.state, profile.reason = "failed", "stop acknowledgement: " .. clean(failure)
    return
  end
  profile.frozen, profile.stopRequest, profile.state = true, request, "closing"
end

function Profile.report(profile, game, file)
  file:write(("privateProfile=%s run=%s checkpoint=%d checkpointState=%s\n"):format(
    profile.name, profile.token, profile.generation, profile.state))
  if profile.reason then file:write("checkpointReason=" .. profile.reason .. "\n") end
  if profile.warning then file:write("checkpointWarning=" .. profile.warning .. "\n") end
  if profile.listener then file:write("privateListener=" .. profile.listener .. "\n") end
  file:write(Profile.committedSummary(profile))
  for seat = 1, #profile.names do
    file:write(("profileSeat=%d connected=%s\n"):format(seat, tostring(game.session.slots[seat].connected)))
  end
  file:write("privateStatus=complete\n")
end

return Profile
