-- G222 legacy and hot-reload contracts using an isolated stock-shaped room.
package.path = "./src/?.lua;" .. package.path
import = function(path) return require((path:gsub("%.lua$", ""):gsub("/", "."))) end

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

local function fixture()
  local campaign = dofile(oldAdapter)
  local session = Session.new("serve")
  config = { stageName = "Campaign", stageMap = "F_Opening01", stagePlayerSeats = {} }
  for seat = 1, 4 do
    local name = "Player" .. seat
    assert(Session.join(session, name, seat))
    config.stagePlayerSeats[name] = seat
  end
  local hero = { ObjectId = 40000 }
  local room = { Name = "F_PostBoss01", Encounter = { Name = "Story_Chronos_01", Completed = true } }
  local npc = { ObjectId = 561902, Name = "NPC_Chronos_01", OnUsedFunctionName = "UseNPC",
    NextInteractLines = { Name = "ChronosFirstMeeting", OnQueuedFunctionName = "ChronosNPCSetup",
      OnQueuedFunctionArgs = { RequiredRoomInteraction = true } } }
  local mapState, screen, ready = {}, nil, false
  local g = {
    CurrentRun = { Hero = hero, CurrentRoom = room },
    SessionState = { MapLoads = 222 }, SessionMapState = mapState,
    MapState = { RoomRequiredObjects = { [npc.ObjectId] = npc } }, ActiveEnemies = { [npc.ObjectId] = npc },
    GameState = { UseRecord = {}, Resources = {}, TextLinesRecord = {} }, NotifyResultsTable = {},
    GetConfigOptionValue = function() return false end, GetUseTargetId = function() return -1 end,
    IdExists = function() return true end, IsUseable = function() return true end,
    IsTextLineEligible = function() return true end,
    GetTopScreen = function() return screen end,
    HasWaitUntil = function(event) return event == "NarrativeLineNextInput" and ready end,
  }
  rom = { game = g }
  local load = { room = room, mapState = mapState, name = room.Name }
  local x, y, tx, ty = 10981, 10219, 11338, 10340
  local presses, calls, offsets = 0, 0, {}
  local game = { session = session, hostSeat = 1,
    ActiveRoom = function() return room end, LoadedRoom = function() return load end,
    NightStatus = function() return { phase = "active", generation = 20, roomId = 222 } end,
    InputAllowed = function() return screen == nil end, PrimaryAlive = function() return true end,
    ReadActors = function() return { enemies = {} } end,
    location = function(_, id) if id == hero.ObjectId then return x, y else return tx, ty end end,
  }
  g.GetDistance = function() return math.sqrt((x - tx)^2 + (y - ty)^2) end
  g.IsLocationBlocked = function(args)
    local px, py = x + args.OffsetX, y + args.OffsetY
    return px > 11000 and py < 10470
  end
  g.Halt = function() end
  g.Move = function(args)
    assert(args.Id == hero.ObjectId and args.DestinationId == npc.ObjectId)
    offsets[#offsets + 1] = { args.OffsetX, args.OffsetY }
    if args.OffsetY >= 189 then
      x, y = tx + args.OffsetX, ty + args.OffsetY
      mapState.ActiveUseTarget = npc
    end
  end
  g.UseNPC = function(object, _, user)
    assert(object == npc and user == hero and mapState.ActiveUseTarget == npc)
    calls = calls + 1
    screen = { Name = "Dialog", Source = npc, ClipboardText = npc.NextInteractLines.Name }
  end
  function game:SubmitInput(_, seat, sample)
    assert(seat == 1)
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
    return campaign.submit(game, "campaign", { "env", "campaign", id, "222", token })
  end
  local old = assert(quote(publish(), "dialogue"))
  assert(old.required == "true" and old.focused == "false" and old.distance == "376")
  assert(submit("original", old.campaignOffer))
  local rows
  for _ = 1, 784 do rows = publish() end
  local failed = assert(find(rows, "campaignAck", "original"))
  assert(failed.reason == "stock_target_unreachable" and failed.pressed == "false" and calls == 0)
  assert(not quote(rows, "dialogue"))
  return { g = g, npc = npc, old = old, failed = failed, offsets = offsets, publish = publish, submit = submit,
    reload = function() campaign = dofile("tools/stages/campaign-actions.lua") end,
    wait = function(source) screen.Source, ready = source, true end,
    calls = function() return calls, presses end }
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
