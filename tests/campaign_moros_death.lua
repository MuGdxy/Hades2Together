-- Run with texlua tests/campaign_moros_death.lua <installed scripts> [fixture output].
package.path = "./src/?.lua;" .. package.path
import = function(path) return require((path:gsub("%.lua$", ""):gsub("/", "."))) end
-- D029: the Guardian scope ships only in stage packages.
package.preload["hack.guardian_scope"] = function() return dofile("tools/stages/guardian-scope.lua") end
local Session = import("protocol/session.lua")
local stock, output = assert(arg[1]), arg[2] and assert(io.open(arg[2], "w"))
local title, event = "MorosPostRunAboutMorosKeepsake02", "NarrativeLineNextInput"
local function retail(file)
  local stream = assert(io.open(stock .. "/" .. file .. ".lua", "rb"))
  local text = stream:read("*a")
  stream:close()
  return text
end
local presentation = retail("RoomPresentation")
local doom = assert(presentation:match("(function DoomAppearancePresentation%b().-)function DoomContextArtPresentation"))
assert(presentation:find("DoomAppearancePresentation( SessionMapState.PrevRequiredKillEnemies )", 1, true))
assert(retail("DeathLoopLogic"):find("DeathPresentation( CurrentRun, killer, triggerArgs )", 1, true))
local authored = assert(retail("NPCData_Moros"):match(title .. "%s*=%s*{(.-)EndVoiceLines"))
local lineCount = 0
for _ in authored:gmatch('Cue = "') do lineCount = lineCount + 1 end
assert(lineCount == 3)

local campaign = dofile("tools/stages/campaign-actions.lua")
local session = Session.new("serve")
config = { stageName = "Campaign", stageMap = "F_Opening01", stagePlayerSeats = {} }
for seat = 1, 4 do
  local name = "Player" .. seat
  assert(Session.join(session, name, seat))
  config.stagePlayerSeats[name] = seat
end
local members = {
  { ObjectId = 40000, Health = 0, MaxHealth = 55, IsDead = true },
  { ObjectId = 1000007, Health = 1 }, { ObjectId = 1000008, Health = 23 }, { ObjectId = 1000009, Health = 1 },
}
local room = { Name = "G_Combat08", UsedBlockDeath = true,
  Encounter = { Name = "GeneratedG", InProgress = true, CurrentWaveNum = 1 } }
local mapState = { HandlingDeath = true }
local loaded = { room = room, generation = 282, mapState = mapState, name = room.Name }
local run = { Hero = members[1], CurrentRoom = room, TextLinesRecord = {} }
local textLines = { Name = title }
local sourceId = 600001 -- The frozen G282 speaker ID was not published.
local g = setmetatable({ CurrentRun = run, SessionState = { MapLoads = 282 }, SessionMapState = mapState,
  MapState = { RoomRequiredObjects = {} }, GameState = { TextLinesRecord = {} },
  EnemyData = { NPC_Moros_01 = { Name = "NPC_Moros_01", DeathPresentationTextLineSets = { [title] = textLines } } },
  NarrativeData = { NPC_Moros_01 = { DeathPresentationTextLinePriorities = { title } } },
  AudioState = {}, Color = {}, ActiveEnemies = {}, ActiveScreens = {}, NotifyResultsTable = {},
  ScreenAnchors = { DeathBacking = 601000, DeathBackground = 601001 } }, { __index = _G })
rom = { game = g }
for _, name in ipairs({
  "HideGameplayTimers", "SetAudioEffectState", "LoadPackages", "SetAlpha", "wait", "AltAspectRatioFramesShow",
  "SecretMusicPlayer", "DoomContextArtPresentation", "PlayVoiceLines", "AddToGroup", "RemoveInputBlock",
  "AddInputBlock", "RemoveFromGroup", "FadeOut", "StopSound", "PanCamera", "PlaySound", "DisplayTextLine",
}) do g[name] = function() end end
g.DeepCopyTable = function(tbl)
  local copy = {}
  for key, value in pairs(tbl) do copy[key] = value end
  return copy
end
g.GetRandomEligibleTextLines = function(_, choices) return choices[title] end
g.SpawnUnit = function(args) assert(args.Name == "NPC_Moros_01" and args.DestinationId == 40000); return sourceId end
g.SetupUnit = function(source, current, args)
  assert(current == run and args.IgnoreAI and source.ObjectId == sourceId)
  g.ActiveEnemies[sourceId] = source
end
g.GetConfigOptionValue = function() return false end
g.GetTopScreen = function() return g.ActiveScreens.Dialog end
g.GetUseTargetId = function() return -1 end
g.GetIds = function() return {} end
g.IdExists = function(args) return args.Id == 40000 or g.ActiveEnemies[args.Id] ~= nil end
local waiting, inputCount
g.HasWaitUntil = function(name) return waiting and name == event end
g.PlayTextLines = function(source, text, args)
  assert(text == textLines and args.ScreenArgs.SkipQuestStatusCheck == true)
  local screen = { Name = "Dialog", Source = source, ClipboardText = text.Name, SkipQuestStatusCheck = true }
  g.ActiveScreens.Dialog, g.PlayingTextLines = screen, true
  run.TextLinesRecord[title], g.GameState.TextLinesRecord[title] = true, true
  for _ = 1, lineCount do
    waiting = true
    g.DisplayTextLine(screen, source, {})
    coroutine.yield()
  end
  g.ActiveScreens.Dialog, g.PlayingTextLines, waiting = nil, false, false
end
local game = { session = session, hostSeat = 1, ActiveRoom = function() return room end,
  LoadedRoom = function() return loaded end,
  NightStatus = function() return { phase = "active", generation = 23, roomId = 282 } end,
  BindHero = function(_, seat) return members[seat].ObjectId end, InputAllowed = function() return false end,
  ReadActors = function() return { enemies = {} } end, SubmitInput = function() error("No combat input") end }
assert(load(doom, "installed DoomAppearancePresentation", "t", g))()
local worker = coroutine.create(g.DoomAppearancePresentation)
g.CancelNotify = function(args) assert(args.Name == event and waiting) end
g.notifyExistingWaiters = function(name)
  assert(name == event and g.NotifyResultsTable[name] == "ContinueText")
  inputCount = (inputCount or 0) + 1
  local ok, reason = coroutine.resume(worker)
  assert(ok, reason)
end
local function publish(label)
  local parts, rows = {}, {}
  campaign.write({ write = function(_, ...) parts[#parts + 1] = table.concat({...}) end }, game)
  local raw = table.concat(parts)
  for line in raw:gmatch("[^\n]+") do
    local row, prefix = {}, line:match("^(%w+)=")
    for k, v in line:gmatch("(%w+)=([^%s]+)") do row[k] = v end
    rows[prefix .. "/" .. row[prefix]] = row
  end
  if output and label then output:write("\n[" .. label .. "]\n" .. raw) end
  return rows
end
local factKey = "campaignFact/deathDialogue"
assert(not publish()[factKey])
game.campaignActions.serial, game.campaignActions.dialogueSerial = 9692, 510
local ok, reason = coroutine.resume(worker)
assert(ok, reason)
local screen = assert(g.ActiveScreens.Dialog)
mapState.HandlingDeath = false
assert(not publish()[factKey])
mapState.HandlingDeath = true
local original = g.ActiveEnemies[sourceId]
g.ActiveEnemies[sourceId] = { Name = original.Name, ObjectId = sourceId }
assert(not publish()[factKey])
g.ActiveEnemies[sourceId] = original
screen.SkipQuestStatusCheck = false
assert(not publish()[factKey])
screen.SkipQuestStatusCheck = true
for index = 1, lineCount do
  local rows = publish("line-" .. index)
  local fact, world = assert(rows[factKey]), rows["campaignWorld/1"]
  local token = "c" .. (9692 + index)
  local offer = assert(rows["campaignOffer/" .. token])
  assert(fact.key == title and fact.dialogue == title and fact.line == tostring(510 + index))
  assert(fact.sourceId == tostring(sourceId) and fact.sourceName == "NPC_Moros_01")
  assert(world.dialogueSourceId == fact.sourceId and world.line == fact.line and world.waiter == event)
  assert(fact.primaryActor == "40000" and fact.primarySeat == "1" and fact.generation == "282")
  assert(fact.handlingDeath == "true" and fact.heroDead == "true" and fact.usedBlockDeath == "true")
  assert(fact.handler == "DeathPresentation" and fact.presentation == "DoomAppearancePresentation")
  assert(offer.kind == "advance" and offer.key == title and offer.event == event and not offer.parentRequest)
  local request = "moros-line-" .. index
  assert(campaign.submit(game, "campaign", {"env", "campaign", request, "282", token}))
  assert(campaign.submit(game, "campaign", {"env", "campaign", request, "282", token}) and inputCount == index)
end
assert(not publish("closed")[factKey] and coroutine.status(worker) == "dead")
assert(members[2].Health == 1 and members[3].Health == 23 and members[4].Health == 1)
if output then output:close() end
print("ok G282 stock Moros death source, three native waiters and unchanged living guest health")
