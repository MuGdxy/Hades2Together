-- G222 legacy and hot-reload contracts using an isolated stock-shaped room.
package.path = "./src/?.lua;" .. package.path
import = function(path) return require((path:gsub("%.lua$", ""):gsub("/", "."))) end
-- D029: the Guardian scope ships only in stage packages.
package.preload["hack.guardian_scope"] = function() return dofile("tools/stages/guardian-scope.lua") end

local Session = import("protocol/session.lua")
local oldAdapter, frozen = assert(arg[1]), assert(arg[2])
local file = assert(io.open(frozen, "r"))
local snapshot = file:read("*a")
file:close()
for _, text in ipairs({ "generation=222", "map=F_PostBoss01", "encounter=Story_Chronos_01", "required=1",
  "token=c7803", "pressed=false", "focus=none", "distance=376", "step=780" }) do
  assert(snapshot:find(text, 1, true), text)
end
if arg[3] then
  file = assert(io.open(arg[3], "r"))
  local readback = file:read("*a")
  file:close()
  local diagnostic = assert(readback:match("campaignFact=npcApproachReadback[^\r\n]*"))
  for _, text in ipairs({ "spawned=false", "sameNativeTable=true", "requiredPresent=true",
    "textEligible=true", "queuedRequired=true", "oldAckMatches=true", "oldAckPressed=false" }) do
    assert(diagnostic:find(text, 1, true), text)
  end
end
if arg[4] then
  file = assert(io.open(arg[4], "r"))
  local offsets = file:read("*a")
  file:close()
  local ack = assert(offsets:match("campaignAck=rbe0392ad75be423d99a8e8aa906f62fa[^\r\n]*"))
  for _, text in ipairs({ "token=c7804", "step=610", "distance=376", "pressed=false",
    "dispatched=false", "neutralized=true", "navigation=stock_npc_offset_walk" }) do assert(ack:find(text, 1, true), text) end
end

local function find(rows, field, value)
  for _, row in ipairs(rows) do
    if row[field] == value then return row end
  end
end

local function quote(rows, kind)
  for _, row in ipairs(rows) do
    if row.campaignOffer and row.kind == kind then return row end
  end
end

local function fixture(stationary, firstVisit, title)
  local adapter = firstVisit and "tools/stages/campaign-actions.lua" or title and assert(arg[5]) or oldAdapter
  local campaign = dofile(adapter)
  local generation, night = title and 259 or 222, title and 22 or 20
  local session = Session.new("serve")
  config = { stageName = "Campaign", stageMap = "F_Opening01", stagePlayerSeats = {} }
  for seat = 1, 4 do
    local name = "Player" .. seat
    assert(Session.join(session, name, seat))
    config.stagePlayerSeats[name] = seat
  end
  local hero = { ObjectId = 40000 }
  local room = { Name = "F_PostBoss01", Encounter = { Name = "Story_Chronos_01", Completed = true } }
  local npc = { ObjectId = 561902, Name = "NPC_Chronos_01", OnUsedFunctionName = "UseNPC", ManualRecordUse = true,
    NextInteractLines = { Name = title or "ChronosFirstMeeting", OnQueuedFunctionName = "ChronosNPCSetup",
      OnQueuedFunctionArgs = { RequiredRoomInteraction = true } } }
  local mapState, screen, ready = {}, nil, false
  local g = {
    CurrentRun = { Hero = hero, CurrentRoom = room },
    SessionState = { MapLoads = generation }, SessionMapState = mapState,
    MapState = { RoomRequiredObjects = { [npc.ObjectId] = npc } }, ActiveEnemies = { [npc.ObjectId] = npc },
    GameState = { UseRecord = {}, Resources = {}, TextLinesRecord = {} }, NotifyResultsTable = {},
    GetConfigOptionValue = function() return false end, GetUseTargetId = function() return -1 end,
    IdExists = function() return true end, IsUseable = function() return true end, IsAlive = function() return true end,
    IsTextLineEligible = function() return true end,
    GetTopScreen = function() return screen end,
    HasWaitUntil = function(event) return event == "NarrativeLineNextInput" and ready end,
  }
  rom = { game = g }
  local load = { room = room, mapState = mapState, name = room.Name }
  local x, y, tx, ty = firstVisit and 10315 or 10981, 10219, 11338, 10340
  if title then x, y = 10339.2109375, 10085.818359375 end
  local steer, lineIndex = firstVisit, 0
  local presses, calls, offsets, worker = 0, 0, {}, nil
  local game = { session = session, hostSeat = 1,
    ActiveRoom = function() return room end, LoadedRoom = function() return load end,
    NightStatus = function() return { phase = "active", generation = night, roomId = generation } end,
    InputAllowed = function() return screen == nil end, PrimaryAlive = function() return true end,
    BindHero = function(_, seat) return seat == 1 and hero.ObjectId or nil end,
    ReadActors = function() return { enemies = {} } end,
    location = function(_, id) if id == hero.ObjectId then return x, y else return tx, ty end end,
  }
  g.GetDistance = function() return math.sqrt((x - tx)^2 + (y - ty)^2) end
  g.IsLocationBlocked = function(args)
    local px, py = x + args.OffsetX, y + args.OffsetY
    return px > 11000 and py < 10470
  end
  g.Halt = function() end
  g.thread = function(fn) assert(not worker); worker = fn end
  g.Move = function(args)
    assert(args.Id == hero.ObjectId and args.DestinationId == npc.ObjectId)
    offsets[#offsets + 1] = { args.OffsetX, args.OffsetY }
    if not stationary and args.OffsetY >= 189 then
      x, y = tx + args.OffsetX, ty + args.OffsetY
      mapState.ActiveUseTarget = npc
    end
  end
  g.UseNPC = function(object, _, user)
    assert(object == npc and user == hero and (stationary or mapState.ActiveUseTarget == npc))
    if title then assert(g.GetDistance() <= 390) end
    calls = calls + 1
    screen = { Name = "Dialog", Source = npc, ClipboardText = npc.NextInteractLines.Name }
  end
  g.DisplayTextLine = function() end
  g.CancelNotify = function(args) assert(args.Name == "NarrativeLineNextInput") end
  g.notifyExistingWaiters = function(event)
    assert(event == "NarrativeLineNextInput" and ready and screen)
    if lineIndex == 3 then
      g.GameState.TextLinesRecord[npc.NextInteractLines.Name] = true
      g.MapState.RoomRequiredObjects[npc.ObjectId] = nil
      screen, ready = nil, false
    else
      lineIndex = lineIndex + 1
      g.DisplayTextLine(screen, npc, npc.NextInteractLines[lineIndex])
    end
  end
  function game:SubmitInput(_, seat, sample)
    assert(seat == 1)
    if steer then x, y = x + 40 * sample.moveX, y + 40 * sample.moveY end
    if sample.buttons == 16 then
      presses = presses + 1
      g.UseNPC(npc, nil, hero)
    end
    return true
  end
  local function publish()
    local parts, rows = {}, {}
    campaign.write({ write = function(_, ...) parts[#parts + 1] = table.concat({...}) end }, game)
    for line in table.concat(parts):gmatch("[^\n]+") do
      local row = {}
      for key, value in line:gmatch("(%w+)=([^%s]+)") do row[key] = value end
      rows[#rows + 1] = row
    end
    return rows
  end
  local function submit(id, token)
    return campaign.submit(game, "campaign", { "env", "campaign", id, tostring(generation), token })
  end
  local visit = { g = g, npc = npc, offsets = offsets, publish = publish, submit = submit,
    reload = function() campaign = dofile("tools/stages/campaign-actions.lua") end,
    wait = function(source) screen.Source, ready = source, true end,
    enableSteering = function() steer = true end,
    firstLine = function()
      ready, lineIndex = true, 1
      g.DisplayTextLine(screen, npc, npc.NextInteractLines[lineIndex])
    end,
    runWorker = function() assert(worker); worker() end,
    queued = function() return worker ~= nil end,
    moveAway = function() x = x - 200 end,
    calls = function() return calls, presses end }
  if firstVisit or title then return visit end
  local old = assert(quote(publish(), "dialogue"))
  assert(old.required == "true" and old.focused == "false" and old.distance == "376")
  assert(submit("original", old.campaignOffer))
  local rows
  for _ = 1, 784 do rows = publish() end
  local failed = assert(find(rows, "campaignAck", "original"))
  assert(failed.reason == "stock_target_unreachable" and failed.pressed == "false" and calls == 0)
  assert(not quote(rows, "dialogue"))
  visit.old, visit.failed = old, failed
  return visit
end

for _, moveAfterQuote in ipairs({ false, true }) do
  local f = fixture(true)
  f.reload()
  local walk = assert(quote(f.publish(), "dialogue"))
  assert(f.submit("offset", walk.campaignOffer))
  local rows
  for _ = 1, 1855 do rows = f.publish() end
  local offset = assert(find(rows, "campaignAck", "offset"))
  assert(offset.pressed == "false" and offset.dispatched == "false" and offset.neutralized == "true",
    table.concat({offset.state or "unknown", offset.reason or "unknown", offset.navigation or "none",
      offset.pressed or "none", offset.dispatched or "none", offset.neutralized or "none"}, "/"))
  assert(offset.reason == "stock_target_unreachable" and offset.navigation == "stock_npc_offset_walk")
  if moveAfterQuote then
    f.moveAway()
    assert(not quote(f.publish(), "dialogue"))
    break
  end
  local direct = assert(quote(rows, "dialogue"))
  assert(direct.npcNavigation == "stock_use" and direct.requiredUseRoot == "original"
    and direct.requiredUseRetryFor == "offset" and direct.distance == "376" and direct.directRange == "390")
  assert(f.submit("direct", direct.campaignOffer))
  f.publish()
  f.publish()
  local walks = #f.offsets
  f.runWorker()
  assert(#f.offsets == walks and f.calls() == 1 and select(2, f.calls()) == 0)
  assert(find(f.publish(), "campaignAck", "direct").state == "accepted")
  f.wait(f.npc)
  rows = f.publish()
  local verified = assert(find(rows, "campaignAck", "direct"))
  assert(verified.state == "completed" and verified.reason == "stock_npc_dialogue_observed")
  assert(verified.pressed == "false" and verified.dispatched == "true" and verified.distance == "376")
  assert(verified.requiredUseRoot == "original" and verified.requiredUseRetryFor == "offset")
  assert(verified.sourceId == "561902" and quote(rows, "advance") and not f.submit("direct-again", direct.campaignOffer))
  local after = assert(find(rows, "campaignAck", "offset"))
  for key, value in pairs(offset) do assert(after[key] == value) end
end

do
  local f = fixture(true, true)
  local first = assert(quote(f.publish(), "dialogue"))
  assert(first.npcNavigation == "stock_use" and tonumber(first.distance) > tonumber(first.directRange))
  assert(not first.requiredUseRetryFor and not first.requiredUseRoot and f.submit("first-visit", first.campaignOffer))
  f.publish()
  assert(f.g.GetDistance() > 390 and not f.queued() and f.calls() == 0)
  for _ = 1, 25 do
    f.publish()
    if f.queued() then break end
  end
  assert(f.g.GetDistance() <= 390 and f.queued())
  f.runWorker()
  assert(f.calls() == 1 and select(2, f.calls()) == 0 and #f.offsets == 0)
  f.wait(f.npc)
  local ack = assert(find(f.publish(), "campaignAck", "first-visit"))
  assert(ack.state == "completed" and ack.reason == "stock_npc_dialogue_observed")
  assert(ack.npcNavigation == "stock_use" and ack.pressed == "false" and ack.dispatched == "true")
  assert(not ack.requiredUseRetryFor and not ack.requiredUseRoot)
end

do
  local f = fixture()
  f.reload()
  local rows = f.publish()
  local diagnostic = assert(find(rows, "campaignFact", "npcApproachReadback"))
  assert(diagnostic.revision == "1" and diagnostic.sameNativeTable == "true" and diagnostic.spawned == "false")
  assert(diagnostic.oldSpent == "true" and diagnostic.oldAckMatches == "true" and diagnostic.candidateRevision == "1")
  local proof = assert(find(rows, "campaignFact", "requiredDialogueRetry"))
  assert(proof.key == "original" and proof.value == "stock_unstarted" and proof.id == "561902")
  local fresh = assert(quote(rows, "dialogue"))
  assert(fresh.requiredUseRetryFor == "original" and fresh.npcNavigationRevision == "1")
  assert(not f.submit("stale", f.old.campaignOffer) and f.submit("new", fresh.campaignOffer))
  for _ = 1, 600 do
    rows = f.publish()
    if f.calls() > 0 then break end
  end
  assert(f.calls() == 1 and #f.offsets > 1)
  assert(find(f.publish(), "campaignAck", "new").state == "accepted")
  f.wait({ Name = f.npc.Name, ObjectId = f.npc.ObjectId })
  assert(find(f.publish(), "campaignAck", "new").state == "accepted")
  f.wait(f.npc)
  rows = f.publish()
  local ack = assert(find(rows, "campaignAck", "new"))
  assert(ack.state == "completed" and ack.reason == "stock_npc_dialogue_observed" and ack.pressed == "true")
  assert(ack.dialogue == fresh.key and ack.sourceId == "561902" and ack.waiter == "NarrativeLineNextInput")
  assert(ack.requiredUseRetryFor == "original" and quote(rows, "advance") and not quote(rows, "exit"))
  local previous = assert(find(rows, "campaignAck", "original"))
  for key, value in pairs(f.failed) do assert(previous[key] == value) end
end

do
  local f = fixture()
  f.g.MapState.RoomRequiredObjects[561902] = nil
  f.reload()
  local rows = f.publish()
  assert(not find(rows, "campaignFact", "requiredDialogueRetry"))
  local diagnostic = assert(find(rows, "campaignFact", "npcApproachReadback"))
  assert(diagnostic.activePresent == "true" and diagnostic.requiredPresent == "false")
end

print("ok same original Chronos, bounded stock offset approaches, and exact native dialogue head")

if not arg[6] then return end
local file = assert(io.open(arg[6], "r"))
local native = file:read("*a")
file:close()
local terminal = assert(native:match("campaignAck=rbd9029d3481b4a3aaf36fb50591e1b3e[^\r\n]*"))
for _, field in ipairs({ "token=c8981", "generation=259", "key=ChronosMeeting02", "distance=1031",
  "navigation=stock_npc_offset_walk", "pressed=false", "dispatched=false", "neutralized=true" }) do
  assert(terminal:find(field, 1, true), field)
end
file = assert(io.open(assert(arg[7]) .. "/NPCData_Chronos.lua", "r"))
local chronos = file:read("*a")
file:close()
local lines = assert(chronos:match("ChronosMeeting02 =%s*{(.-)ChronosReveal01%s*="))
local cues = { "Chronos_0144", "MelinoeField_0244", "Chronos_0145" }
local function modernFailure()
  local f = fixture(true, false, "ChronosMeeting02")
  for index, cue in ipairs(cues) do
    assert(lines:find('Cue = "/VO/' .. cue .. '"', 1, true))
    f.npc.NextInteractLines[index] = { Cue = cue }
  end
  local offer = assert(quote(f.publish(), "dialogue"))
  assert(offer.key == "ChronosMeeting02" and offer.npcNavigationRevision == "1" and not offer.npcNavigation)
  assert(f.submit("modern-offset", offer.campaignOffer))
  local rows
  for _ = 1, 1855 do rows = f.publish() end
  local failed = assert(find(rows, "campaignAck", "modern-offset"))
  assert(failed.reason == "stock_target_unreachable" and failed.navigation == "stock_npc_offset_walk"
    and failed.pressed == "false" and failed.dispatched == "false" and failed.neutralized == "true"
    and math.abs(tonumber(failed.distance) - 1031) <= 1 and not failed.requiredUseRetryFor and f.calls() == 0)
  return f, failed
end

do
  local f, original = modernFailure()
  f.reload()
  local rows = f.publish()
  local offer = assert(quote(rows, "dialogue"))
  local proof = assert(find(rows, "campaignFact", "requiredDialogueRetry"))
  assert(offer.npcNavigation == "stock_use" and offer.npcRecovery == "offset_unpressed"
    and offer.distance == original.distance and offer.directRange == "390" and offer.stockRange == "300"
    and offer.requiredUseRetryFor == "modern-offset" and not offer.requiredUseRoot)
  assert(proof.key == "modern-offset" and proof.value == "stock_unstarted" and proof.npcRecovery == offer.npcRecovery
    and proof.dialogue == offer.key and proof.distance == offer.distance and not proof.requiredUseRoot)
  assert(find(rows, "campaignFact", "npcApproachReadback").key == offer.key)
  f.enableSteering()
  assert(f.submit("meeting", offer.campaignOffer))
  f.publish()
  assert(f.g.GetDistance() > 390 and not f.queued() and f.calls() == 0)
  for _ = 1, 40 do
    f.publish()
    if f.queued() then break end
  end
  assert(f.g.GetDistance() <= 390 and f.queued())
  f.runWorker()
  assert(f.calls() == 1 and select(2, f.calls()) == 0)
  f.firstLine()
  rows = f.publish()
  local ack = assert(find(rows, "campaignAck", "meeting"))
  assert(ack.state == "completed" and ack.reason == "stock_npc_dialogue_observed" and ack.dialogue == offer.key
    and ack.sourceId == "561902" and ack.npcRecovery == "offset_unpressed" and ack.requiredUseRetryFor == "modern-offset"
    and not ack.requiredUseRoot and ack.dispatched == "true" and ack.pressed == "false")
  for key, value in pairs(original) do assert(find(rows, "campaignAck", "modern-offset")[key] == value) end
  for index = 1, 3 do
    local line = assert(quote(rows, "advance"))
    assert(line.key == offer.key and f.g.MapState.RoomRequiredObjects[561902] == f.npc)
    assert(f.submit("line-" .. index, line.campaignOffer))
    rows = f.publish()
    assert(find(rows, "campaignAck", "line-" .. index).reason == "stock_dialogue_advanced")
  end
  assert(not quote(rows, "advance") and f.g.GameState.TextLinesRecord.ChronosMeeting02
    and not f.g.MapState.RoomRequiredObjects[561902])
end

do
  local f = modernFailure()
  f.g.IsTextLineEligible = function() return false end
  f.reload()
  assert(not find(f.publish(), "campaignFact", "requiredDialogueRetry"))
end

do
  local f = fixture(true, true, "ChronosReveal01")
  local quoteRow = assert(quote(f.publish(), "dialogue"))
  assert(quoteRow.key == "ChronosReveal01" and quoteRow.npcNavigation == "stock_use"
    and not quoteRow.requiredUseRetryFor and not quoteRow.requiredUseRoot)
end

print("ok G259 modern unpressed Chronos outcome with exact subsequent stock lines")
