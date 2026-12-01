-- Run with texlua tests/campaign_chronos_reveal.lua <installed scripts> [fixture output].
package.path = "./src/?.lua;" .. package.path
import = function(path) return require((path:gsub("%.lua$", ""):gsub("/", "."))) end
-- D029: the Guardian scope ships only in stage packages.
package.preload["hack.guardian_scope"] = function() return dofile("tools/stages/guardian-scope.lua") end
local Session = import("protocol/session.lua")
local stock, output, previous = assert(arg[1]), arg[2] and assert(io.open(arg[2], "w")), arg[3]
local secondAdapter = arg[4]
local title, intro, onHit = "ChronosRevealFollowUp", "ChronosReveal01", "DoChronosOnHitConversation"
local waiter = "NarrativeLineNextInput"

local function source(file)
  local stream = assert(io.open(stock .. "/" .. file .. ".lua", "rb"))
  local text = stream:read("*a")
  stream:close()
  return text
end

local presentation = source("RoomPresentation")
local retailHit = assert(presentation:match("(function DoChronosOnHitConversation%b().-)function StartChronosFakeBossMusic"))
local retailExit = assert(presentation:match("(function ChronosExit%b().-)function NemesisLeaveRoomPresentation"))
local stockNPC = source("NPCData_Chronos")
local stockFollowUp = assert(stockNPC:match("ChronosRevealFollowUp%s*=%s*{(.-)OnHitVoiceLines"))
assert(stockNPC:find('OnHitFunctionName = "DoChronosOnHitConversation"', 1, true))
assert(stockNPC:find("SkipClearRoomRequiredObject = true", 1, true))
assert(stockFollowUp:find('PostLineThreadedFunctionName = "ChronosExit"', 1, true))
assert(source("CombatLogic"):find("victim.OnHitFunctionArgs, triggerArgs )", 1, true))
local projectiles = assert(io.open(stock .. "/../Game/Projectiles/PlayerProjectiles.sjson", "rb"))
local staff = assert(projectiles:read("*a"):match('Name = "ProjectileStaffSwing1"(.-)Name = "ProjectileStaffSwing2"'))
projectiles:close()
assert(staff:match("Range%s*=%s*430") and staff:match("UnlimitedObstaclePenetration%s*=%s*true"))
assert(staff:match("ImpactLineOfSightFromOwner%s*=%s*false"))

local function fixture(case)
  local current = "tools/stages/campaign-actions.lua"
  local dialogueOnly = case == "dialogue"
  local recovering = case == "recover" or dialogueOnly
  local campaign = dofile(recovering and previous or current)
  local session = Session.new("serve")
  config = { stageName = "Campaign", stageMap = "F_Opening01", stagePlayerSeats = {} }
  for seat = 1, 4 do
    local name = "Player" .. seat
    assert(Session.join(session, name, seat))
    config.stagePlayerSeats[name] = seat
  end
  local hero = { ObjectId = 40000, Health = 27, MaxHealth = 55, Weapons = { WeaponStaffSwing = true } }
  local followUp = { Name = title }
  local npc = { ObjectId = 561902, Name = "NPC_Chronos_01", OnUsedFunctionName = "UseNPC",
    OnHitFunctionName = onHit, OnHitTextLineSets = { [title] = followUp }, Health = 99999, Hits = 0 }
  local room = { Name = "F_PostBoss01", Encounter = { Name = "Story_Chronos_01", Completed = true } }
  local profile, runText = { [intro] = true }, { [intro] = true }
  local run = { Hero = hero, CurrentRoom = room, TextLinesRecord = runText }
  local mapState = {}
  local loaded = { room = room, generation = 279, mapState = mapState, name = room.Name }
  local required = { [npc.ObjectId] = npc }
  local screen = { Name = "Dialog", ClipboardText = title, Source = npc }
  local g = setmetatable({
    SessionMapState = mapState, CurrentRun = run, SessionState = { MapLoads = 279 },
    MapState = { RoomRequiredObjects = required }, GameState = { TextLinesRecord = profile },
    ActiveEnemies = { [npc.ObjectId] = npc }, ActiveScreens = {}, NotifyResultsTable = {}, Color = { White = {} },
    WeaponSets = { LinkedWeaponUpgrades = { WeaponStaffSwing = { "WeaponStaffSwing2" } } },
  }, { __index = _G })
  rom = { game = g }
  local worker, waiting, armed, locked, aiming, exitThread
  local x, attackSamples, opened, unlocked, lines = 10949, 0, 0, 0, 0
  local nx, ny = 11338, 10340
  local y = ny
  if recovering then x, y = 10967.53125, 10222.41015625 end
  local function noop() end
  for _, name in ipairs({
    "Flash", "CreateAnimation", "PlaySound", "WaitForSpeechFinished", "RemoveEnemyUI",
    "ProcessTextLines", "ChronosInvincibubblePresentation", "StopSecretMusic", "UseableOff",
    "RefreshUseButton", "StopStatusAnimation", "SetAlpha", "SetUnitProperty", "SetThingProperty",
    "AdjustColorGrading", "CheckCodexUnlock",
  }) do g[name] = noop end
  g.GetConfigOptionValue = function() return false end
  g.GetUseTargetId = function() return -1 end
  g.GetIds = function() return {} end
  g.GetEquippedWeapon = function() return armed and "WeaponStaffSwing" end
  g.IsTextLineEligible = function(_, sourceNPC, text) return sourceNPC == npc and text == followUp end
  g.GetDistance = function() return math.sqrt((nx - x)^2 + (ny - y)^2) end
  g.GetAngleBetween = function(args)
    assert(args.Id == hero.ObjectId and args.DestinationId == npc.ObjectId)
    return 90
  end
  g.SetGoalAngle = function(args) assert(args.Angle == 90 and args.CompleteAngle); aiming = true end
  g.GetTopScreen = function() return g.ActiveScreens.Dialog end
  g.IdExists = function() return true end
  g.IsUseable = function() return false end
  g.HasWaitUntil = function(name) return waiting and name == waiter end
  g.CancelNotify = function(args) assert(args.Name == waiter and waiting) end
  g.DisplayTextLine = noop
  g.AddInputBlock = function() locked = true end
  g.RemoveInputBlock = function() locked = false end
  g.wait = noop
  g.thread = function(fn, ...)
    if fn == g.ChronosExit then
      exitThread = coroutine.create(fn)
      assert(coroutine.resume(exitThread, ...))
    end
  end
  g.GetNarrativeDataValue = function() return { "ChronosReveal01B", title } end
  g.GetRandomEligibleTextLines = function(sourceNPC) assert(sourceNPC == npc); return followUp end
  g.CheckRoomExitsReady = function(current) return current == room and next(required) == nil end
  g.UnlockRoomExits = function(current, area)
    assert(current == run and area == room and next(required) == nil)
    unlocked = unlocked + 1
  end
  g.PlayTextLines = function(sourceNPC, text)
    assert(sourceNPC == npc and text == followUp)
    g.ActiveScreens.Dialog, g.PlayingTextLines = screen, true
    runText[title], profile[title] = true, true
    opened = opened + 1
    for index = 1, 3 do
      lines, waiting = lines + 1, true
      g.DisplayTextLine(screen, npc, {})
      coroutine.yield()
      if index == 3 then g.thread(g.ChronosExit, npc, { WaitTime = 0.3, CheckCodex = true }, followUp, screen) end
    end
    g.ActiveScreens.Dialog, g.PlayingTextLines, waiting = nil, false, false
  end
  g.notifyExistingWaiters = function(name)
    assert(name == waiter and g.NotifyResultsTable[name] == "ContinueText")
    local ok, reason = coroutine.resume(worker)
    assert(ok, reason)
  end
  assert(load(retailHit, "installed DoChronosOnHitConversation", "t", g))()
  assert(load(retailExit, "installed ChronosExit", "t", g))()
  local game = { session = session, hostSeat = 1,
    ActiveRoom = function() return room end, LoadedRoom = function() return loaded end,
    NightStatus = function() return { phase = "active", generation = 23, roomId = 279 } end,
    InputAllowed = function() return not locked and not g.PlayingTextLines end,
    PrimaryAlive = function() return true end, BindHero = function(_, seat) return seat == 1 and hero.ObjectId end,
    ReadActors = function() return { enemies = {} } end,
    location = function(_, id)
      if id == hero.ObjectId then return x, y end
      return nx, ny
    end }
  function game:SubmitInput(_, seat, input)
    assert(seat == 1)
    if recovering and input.moveX ~= 0 then
      x, y = 10989.634765625, 10216.952148438
    elseif input.moveX > 0 then
      x = x + 20
    end
    if input.buttons ~= 0 then
      assert(aiming and g.GetDistance() <= 400 and required[npc.ObjectId] == npc)
      attackSamples = attackSamples + 1
      if dialogueOnly and attackSamples == 1 then return true end
      npc.Hits = npc.Hits + 1
      local hit = { Victim = npc, AttackerId = case == "foreign" and 1000001 or hero.ObjectId,
        SourceWeapon = case == "linked" and "WeaponStaffSwing2" or "WeaponStaffSwing", IsInvulnerable = true }
      worker = coroutine.create(g[onHit])
      local rawHit
      if not dialogueOnly then rawHit = hit end
      local ok, reason = coroutine.resume(worker, npc, hit, nil, rawHit)
      assert(ok, reason)
    end
    return true
  end
  local function publish(label)
    local parts, rows = {}, {}
    campaign.write({ write = function(_, ...) parts[#parts + 1] = table.concat({...}) end }, game)
    local raw = table.concat(parts)
    for text in raw:gmatch("[^\n]+") do
      local row, prefix = {}, text:match("^(%w+)=")
      for name, value in text:gmatch("(%w+)=([^%s]+)") do row[name] = value end
      local topic = prefix == "campaignFact" and row[prefix] or prefix
      rows[topic .. "/" .. (row.key or row[prefix])] = row
      if prefix == "campaignAck" then rows[prefix .. "/" .. row.request] = row end
    end
    if label and output and (dialogueOnly or not secondAdapter and (recovering or not previous and case == "root")) then
      output:write("\n[" .. label .. "]\n" .. raw)
    end
    return rows
  end
  local function submit(id, token)
    return campaign.submit(game, "campaign", {"env", "campaign", id, "279", token})
  end
  local offerKey = "campaignOffer/" .. title
  local function fact(rows) return rows["chronosRevealFollowUp/" .. title] end
  local rows = publish()
  assert(not rows[offerKey] and fact(rows).armed == "false")
  armed = true
  game.campaignActions.serial, game.campaignActions.dialogueSerial = 9666, 507
  rows = publish("ready")
  local quote = assert(rows[offerKey])
  assert(quote.kind == "objective" and quote.id == "561902" and quote.weapon == "WeaponStaffSwing")
  assert(fact(rows).id == quote.id and fact(rows).actorId == "40000" and quote.mode == "chronosHit")
  local original, prior = "r5090c8bd3ccd4afab5e6e17ae68048bf"
  if recovering then
    assert(quote.campaignOffer == "c9667" and submit(original, quote.campaignOffer))
    for _ = 1, 781 do rows = publish() end
    prior = assert(rows["campaignAck/" .. original])
    assert(prior.state == "failed" and prior.distance == "369" and prior.pressed == "false")
    assert(prior.attackSamples == "0" and prior.attacked == "false" and prior.hitObserved == "false")
    assert(not prior.handlerObserved and not prior.sourceWeapon and attackSamples == 0)
    campaign = dofile(dialogueOnly and secondAdapter or current)
    rows = publish("recovered-ready")
    local recovered = assert(rows[offerKey])
    assert(recovered.campaignOffer ~= quote.campaignOffer and recovered.chronosHitRetryFor == original)
    assert(fact(rows).chronosHitRetryFor == original and fact(rows).stockWeaponRange == "430")
    assert(not submit("stale", quote.campaignOffer))
    assert(submit("different", "missing") == nil and attackSamples == 0)
    quote = recovered
  end
  assert(quote.attackRange == "400" and quote.stockWeaponRange == "430" and quote.chronosHitNavigation == "stock_primary")
  local hitRequest = dialogueOnly and "r6a334b77cc9a449eb368399fb1690372" or "chronos-hit"
  local ackKey = "campaignAck/" .. hitRequest
  assert(submit(hitRequest, quote.campaignOffer))
  for _ = 1, 35 do
    rows = publish()
    if rows[ackKey].state ~= "accepted" then break end
  end
  rows = publish("hit")
  local ack = assert(rows[ackKey])
  assert(attackSamples == (dialogueOnly and 2 or 1) and opened == 1 and npc.Health == 99999)
  if case == "foreign" then
    assert(ack.state == "failed" and ack.hitObserved == "false" and not ack.sourceWeapon)
    return
  end
  if dialogueOnly then
    assert(ack.state == "failed" and ack.reason == "stock_chronos_hit_target_unavailable")
    assert(ack.attacked == "true" and ack.attackSamples == "2" and ack.pressed == "true")
    assert(ack.hitObserved == "false" and not ack.handlerObserved and not ack.sourceWeapon)
    assert(not fact(rows) and rows[offerKey].campaignOffer == "c9669")
    campaign = dofile(current)
    screen.Source = { ObjectId = npc.ObjectId, Name = npc.Name }
    assert(not fact(publish()))
    screen.Source = npc
    rows = publish("observed-dialogue")
    assert(rows[offerKey].campaignOffer == "c9669")
  else
    assert(ack.state == "completed" and ack.reason == "stock_chronos_follow_up_observed", ack.reason)
    assert(ack.sourceWeapon == (case == "linked" and "WeaponStaffSwing2" or "WeaponStaffSwing"))
    assert(ack.sourceWeaponBase == quote.weapon and ack.linkedWeapon == tostring(case == "linked"))
    assert(ack.attacked == "true" and ack.attackSamples == "1" and ack.hitObserved == "true")
  end
  if recovering then
    assert(ack.chronosHitRetryFor == original and ack.attackDistance == "369" and ack.attackRange == "400")
    local unchanged = rows["campaignAck/" .. original]
    for key, value in pairs(prior) do assert(unchanged[key] == value, key) end
    for key, value in pairs(unchanged) do assert(prior[key] == value, key) end
  else
    assert(not ack.chronosHitRetryFor)
  end
  assert(rows["campaignWorld/1"].dialogueSourceId == quote.id and rows["campaignWorld/1"].line == "508")
  assert(not submit("repeat-hit", quote.campaignOffer))
  for index = 1, 3 do
    rows = publish("line-" .. index)
    assert(required[npc.ObjectId] == npc and unlocked == 0)
    local advance = assert(rows[offerKey])
    assert(advance.kind == "advance")
    if dialogueOnly then
      local observed = assert(fact(rows))
      assert(observed.value == "dialogue" and observed.openingMode == "dialogue_only")
      assert(observed.line == tostring(507 + index) and observed.request == hitRequest)
      assert(observed.id == "561902" and observed.sourceId == observed.id and observed.actorId == "40000")
      assert(observed.attacked == "true" and observed.attackSamples == "2" and observed.hitObserved == "false")
    end
    assert(submit("line-" .. index, advance.campaignOffer))
  end
  rows = publish("exited")
  assert(lines == 3 and unlocked == 1 and next(required) == nil and npc.Exiting)
  assert(fact(rows).value == "exited" and fact(rows).requiredCleared == "true")
  assert(fact(rows).exitObserved == "true" and fact(rows).id == quote.id and fact(rows).actorId == quote.actorId)
  if dialogueOnly then
    assert(attackSamples == 2 and fact(rows).openingMode == "dialogue_only" and fact(rows).request == hitRequest)
    local unchanged = rows[ackKey]
    for key, value in pairs(ack) do assert(unchanged[key] == value, key) end
    for key, value in pairs(unchanged) do assert(ack[key] == value, key) end
  end
  assert(not rows[offerKey])
end

fixture("root")
fixture("linked")
fixture("foreign")
if previous then fixture("recover") end
if previous and secondAdapter then fixture("dialogue") end
if output then output:close() end
print("ok G279 armed stock hit, native three-line follow-up and original ChronosExit")
