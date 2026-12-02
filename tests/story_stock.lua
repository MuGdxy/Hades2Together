-- The story scenes (M0 G11-G13; src/hack/quest_log.lua, flashback.lua,
-- credits.lua, src/gameplay/credits_time.lua; docs/story.md) on the installed
-- retail scripts: retail QuestData, CashOutQuest, SetupFlashback03,
-- MelBackToBedroomPresentation, SpawnCredit unchanged; the seat context is
-- the real one.
--   luatex --luaonly tests/story_stock.lua <Content/Scripts>
local scripts = assert(arg[1], "pass the installed Content/Scripts directory")
local g = dofile("tests/lib/stock_world.lua")(scripts)
local function noop() end
for _, name in ipairs({ "PlayVoiceLines", "CheckQuestStatus", "AddInputBlock", "RemoveInputBlock", "CheckAchievement",
    "QuestCashedOutPresentation", "DisplayInfoBanner", "NightmareScreenEffects", "PlayVoiceLine", "SecretMusicPlayer",
    "StartRoomAmbience", "CheckConversations", "FullScreenFadeInAnimation", "ShowMemorySequence", "ResourceGainPresentation",
    "HideCombatUI", "ShowCombatUI", "AltAspectRatioFramesShow", "AltAspectRatioFramesHide", "MusicPlayer", "TwinsSingingStart" }) do
  g[name] = noop
end
-- The engine's game time: waits add up here (a retail thread runs to its end at once).
local clock = 0
g.wait = function(t) clock = clock + (tonumber(t) or 0) end
g.waitUnmodified = g.wait
g.waitUntil = noop
-- A retail thread runs to its end at once; its waits are its own (not the caller's game time).
g.thread = function(f, ...)
  local w = g.wait
  g.wait = noop
  local out = table.pack(pcall(f, ...))
  g.wait = w
  if not out[1] then error(out[2], 0) end
  return table.unpack(out, 2, out.n)
end
local alphas = {}
g.SetAlpha = function(args)
  for _, id in ipairs(args.Ids or { args.Id }) do alphas[id] = args.Fraction end
end
g.GetIdsByType = function() return {} end
g.GetIds = function() return {} end
g.ScreenCenterNativeOffsetX, g.ScreenCenterNativeOffsetY, g.ScreenHeight = 0, 0, 1080
local teleports = {}
g.Teleport = function(args) teleports[#teleports + 1] = args end
local env = setmetatable({ config = {}, rom = { game = g, log = { warning = error, info = noop } } }, { __index = _G })
local modules = {}
function env.import(path)
  if not modules[path] then modules[path] = assert(loadfile("src/" .. path, "t", env))() end
  return modules[path]
end
local Ctx = env.import("hack/seat_context.lua")
local Hooks = env.import("hack/hooks.lua")
local Personal = env.import("hack/seat_personal.lua")
local Session = env.import("protocol/session.lua")
local Messages = env.import("protocol/messages.lua")
local CreditsTime = env.import("gameplay/credits_time.lua")
local Buy = env.import("hack/world_purchase.lua")
local Quest = env.import("hack/quest_log.lua")
local Flashback = env.import("hack/flashback.lua")
local Credits = env.import("hack/credits.lua")
local Claim = env.import("hack/hub_claim.lua")

local passed, failed = 0, 0
local function eq(a, b, what) if a ~= b then error(("%s: expected %s, got %s"):format(what, tostring(b), tostring(a)), 2) end end
local function check(name, fn)
  local ok, err = xpcall(fn, debug.traceback)
  if ok then passed = passed + 1; print("ok   " .. name) else failed = failed + 1; print("FAIL " .. name .. "\n" .. tostring(err)) end
end

g.GameState = {}
g.GameStateInit()
g.CurrentRun = {}
g.RunStateInit()
g.MapStateInit()
g.SessionMapStateInit()
g.SessionState = g.SessionState or {}
g.SessionState.MapLoads = 1
local heroes = {}
for seat = 1, 3 do
  heroes[seat] = g.CreateNewHero(nil, { WeaponName = g.HeroData.DefaultWeapon })
  heroes[seat].ObjectId = 40000 + seat
  heroes[seat].UntargetableFlags = {}
  Ctx.scoped(Ctx.new(), g.CurrentRun, heroes[seat], g.UpdateHeroTraitDictionary)
end
g.CurrentRun.Hero = heroes[1]
g.CurrentRun.CurrentRoom = { Name = "Hub_Main", Encounter = {} }

local s = Ctx.new("off")
assert(Ctx.setMode(s, g, "on", Hooks.new()))
local online = { [1] = true, [2] = true, [3] = true }
local function refresh() Ctx.refresh(s, g, 1, { [2] = heroes[2], [3] = heroes[3] }, online, { [1] = "A", [2] = "B", [3] = "C" }) end
refresh()
local session = Session.new("serve")
for seat = 1, 3 do session.slots[seat] = { name = ({ "A", "B", "C" })[seat] } end
local methods = {}
for _, part in ipairs({ Buy, Quest, Flashback, Credits, Claim }) do
  for k, v in pairs(part.methods) do methods[k] = v end
end
local game = setmetatable({ session = session }, { __index = methods })
function game:SeatContext() return s end
function game:SeatHero(seat) return heroes[seat] end
function game:OnlineSeats()
  local out = {}
  for seat in pairs(online) do out[#out + 1] = seat end
  table.sort(out)
  return out
end
function game:SeatOfHero(hero) for seat, h in pairs(heroes) do if h == hero then return seat end end end
function game:RepresentativeSeat() return (self:OnlineSeats())[1] end
function game:location() return 0, 0 end
local P = s.personal
local function value(seat, root, key) return Personal.value(P, g, seat, root, key) end
for seat = 1, 3 do value(seat, "GameState", "Resources") end
local function amount(seat, name) return (value(seat, "GameState", "Resources") or {})[name] or 0 end

-- ------------------------------------------------------------- Fated List

-- QuestUnlockMoros (QuestData.lua:161-203): listed while this night has no
-- MorosGrantsQuestLog record, complete once MorosFirstMeeting was said; its
-- reward GiftPoints x1.
local QUEST = "QuestUnlockMoros"
local function questPre(listed, complete)
  g.CurrentRun.TextLinesRecord.MorosGrantsQuestLog = (not listed) or nil
  g.GameState.TextLinesRecord.MorosFirstMeeting = complete or nil
  g.GameState.QuestStatus[QUEST] = nil
  g.GameState.QuestsViewed[QUEST] = nil
  g.GameState.QuestsUpdated[QUEST] = true
end

check("questlog view: a listed quest is recorded viewed once for the world (QuestPresentation.lua:112-113)", function()
  questPre(true, false)
  local r = assert(game:QuestLog(2, "view", QUEST))
  eq(r.result, "viewed", r.reason); eq(r.first, true, "first view"); eq(r.standing, "incomplete", "standing")
  eq(g.GameState.QuestsViewed[QUEST], true, "QuestsViewed"); eq(g.GameState.QuestsUpdated[QUEST], nil, "QuestsUpdated cleared")
  r = assert(game:QuestLog(1, "view", QUEST))
  eq(r.result, "viewed"); eq(r.first, false, "second view is not first")
end)

check("questlog view: an unlisted quest is refused (retail's screen does not show it)", function()
  questPre(false, false)
  local r = assert(game:QuestLog(1, "view", QUEST))
  eq(r.result, "refused"); eq(r.reason, "not listed")
  eq(g.GameState.QuestsViewed[QUEST], nil, "not viewed")
  r = assert(game:QuestLog(1, "view", "NoSuchQuest"))
  eq(r.reason, "not a quest of the list")
end)

check("questlog cashout: refused while not complete; nobody rewarded", function()
  questPre(true, false)
  local before = amount(1, "GiftPoints")
  local r = assert(game:QuestLog(1, "cashout", QUEST))
  eq(r.result, "refused"); eq(r.reason, "not complete")
  eq(g.GameState.QuestStatus[QUEST], nil, "status untouched"); eq(amount(1, "GiftPoints"), before, "no reward")
end)

check("questlog cashout = retail CashOutQuest for the acting seat (status and wallet)", function()
  -- retail's own button on a fresh pre-state, in seat 1's context
  questPre(true, true)
  for seat = 1, 3 do Personal.setResource(P, g, seat, "GiftPoints", 0) end
  local screen = { JustCashedOutFormat = {}, Components = { RewardText = { Id = 1 }, RewardClaimedIcon = { Id = 2, AnimationName = "x" } } }
  local button = { Id = 3, Data = g.QuestData[QUEST] }
  Ctx.scoped(s, g.CurrentRun, heroes[1], g.CashOutQuest, screen, button)
  local retailStatus, retailWallet = g.GameState.QuestStatus[QUEST], amount(1, "GiftPoints")
  -- the same through Game:QuestLog
  questPre(true, true)
  Personal.setResource(P, g, 1, "GiftPoints", 0)
  value(1, "GameState", "LifetimeResourcesGained").GiftPoints = 0
  local r = assert(game:QuestLog(1, "cashout", QUEST))
  eq(r.result, "cashedout", r.reason)
  eq(g.GameState.QuestStatus[QUEST], retailStatus, "status as retail")
  eq(amount(1, "GiftPoints"), retailWallet, "seat 1 wallet as retail")
  eq(value(1, "GameState", "LifetimeResourcesGained").GiftPoints, 1, "lifetime gain +1 (retail AddResource)")
end)

check("questlog cashout: every online seat rewarded in its context, an offline seat in its partition, once (D060-2)", function()
  questPre(true, true)
  online[3] = nil; refresh()
  for seat = 1, 3 do Personal.setResource(P, g, seat, "GiftPoints", 5) end
  local r = assert(game:QuestLog(2, "cashout", QUEST))
  eq(r.result, "cashedout", r.reason)
  eq(r.completeBy, 1, "complete in seat 1's records (team view): seat 2 never met Moros")
  eq(table.concat(r.rewarded, ","), "1,2", "online seats"); eq(table.concat(r.absent, ","), "3", "offline seat")
  for seat = 1, 3 do eq(amount(seat, "GiftPoints"), 6, "seat " .. seat .. " +1") end
  eq(g.GameState.QuestStatus[QUEST], "CashedOut", "status once")
  -- the second cash out (another seat, the same quest) is refused: no second reward
  r = assert(game:QuestLog(1, "cashout", QUEST))
  eq(r.result, "refused"); eq(r.reason, "already cashed out")
  for seat = 1, 3 do eq(amount(seat, "GiftPoints"), 6, "seat " .. seat .. " unchanged") end
  online[3] = true; refresh()
  print("     " .. game:QuestLogLine(QUEST):gsub("\n", "\n     "))
end)

check("retail's screen button on the authority reaches Game:QuestLog (D037)", function()
  questPre(true, true)
  for seat = 1, 3 do Personal.setResource(P, g, seat, "GiftPoints", 0) end
  local reg = Hooks.new()
  Hooks.sync(reg, g, "questLog", game:QuestLogHooks())
  local screen = { JustCashedOutFormat = {}, Components = { RewardText = { Id = 1 }, RewardClaimedIcon = { Id = 2, AnimationName = "x" } } }
  Ctx.scoped(s, g.CurrentRun, heroes[3], g.CashOutQuest, screen, { Id = 3, Data = g.QuestData[QUEST] })
  Hooks.uninstall(reg, g)
  eq(game.questLast.seat, 3, "routed as seat 3"); eq(game.questLast.result, "cashedout", "cashed out")
  for seat = 1, 3 do eq(amount(seat, "GiftPoints"), 1, "seat " .. seat .. " rewarded once") end
end)

check("a quest claim from the local Crossroads (hub claim kind quest) and its message", function()
  local msg = Messages.hubClaim(7, "quest", QUEST, "cashout")
  eq(Messages.validHubClaim(msg), true, "valid")
  eq(Messages.validHubClaim(Messages.hubClaim(7, "quest", QUEST, "eat")), false, "op checked")
  eq(Messages.validHubClaim(Messages.hubClaim(7, "harvest", QUEST)), false, "a plot id is still a number")
  questPre(true, true)
  local judged = Claim.KINDS.quest.judge(g, QUEST, "cashout")
  local claim = { seat = 2, target = QUEST, arg = "cashout" }
  local done = false
  Claim.KINDS.quest.run(game, g, 2, judged, function() done = true end, claim)
  eq(done, true, "ran"); eq(claim.why, nil, "accepted"); eq(claim.othersPersonal, true, "every seat's partition changed")
  claim = { seat = 1, target = QUEST, arg = "cashout" }
  Claim.KINDS.quest.run(game, g, 1, judged, noop, claim)
  eq(claim.why, "already cashed out", "a second claim is refused with retail's reason")
end)

-- ------------------------------------------------------------ remembrance

check("flashback: the initiator plays Chronos (retail SetupFlashback03 in its context), the others hidden and held", function()
  g.SessionState.InFlashback = nil
  for k in pairs(alphas) do alphas[k] = nil end
  g.SetupFlashback03 = g.SetupFlashback03 -- retail
  -- seat 2's dialogue task builds the room (ChronosSanctumExitPresentation; its
  -- presentation and map load are the engine's, a stand-in under the hook here)
  local reg0 = Hooks.new()
  local retailExit = g.ChronosSanctumExitPresentation
  g.ChronosSanctumExitPresentation = noop
  Hooks.sync(reg0, g, "flashback", game:FlashbackHooks())
  Ctx.scoped(s, g.CurrentRun, heroes[2], g.ChronosSanctumExitPresentation, {}, {})
  Hooks.uninstall(reg0, g)
  g.ChronosSanctumExitPresentation = retailExit
  local reg = Hooks.new()
  Hooks.sync(reg, g, "flashback", game:FlashbackHooks())
  eq(game.flashbackInitiator and game.flashbackInitiator.seat, 2, "initiator recorded")
  g.SessionState.MapLoads = 2
  -- the room's entrance runs at the top level (the representative, seat 1)
  g.SetupFlashback03(g.CurrentRun.CurrentRoom, {})
  local fb = assert(game:Flashback())
  eq(fb.by, 2, "actor"); eq(fb.why, "initiator", "why")
  eq(g.SessionState.InFlashback, true, "retail ran")
  eq(heroes[2].SubtitleColor, g.Color.ChronosVoice, "seat 2's hero dressed (retail SetupFlashbackPlayerUnitChronos)")
  eq(heroes[1].SubtitleColor ~= g.Color.ChronosVoice, true, "seat 1's hero not dressed")
  eq(alphas[40001], 0, "seat 1 hidden"); eq(alphas[40003], 0, "seat 3 hidden"); eq(alphas[40002], nil, "the actor shown")
  eq(game:FlashbackHolds(1), true, "seat 1 held"); eq(game:FlashbackHolds(2), false, "the actor acts")
  eq(game:FlashbackUseRefusal(2), nil, "the actor may use")
  eq(type(game:FlashbackUseRefusal(3)), "string", "a watcher's use is refused")
  local view = game:FlashbackView()
  eq(Messages.validFlashback(view), true, "snap2 room.fb valid"); eq(view.by, 2, "room.fb.by")
  -- the end: retail MelBackToBedroomPresentation (dressed back in the actor's context), the others beside it
  for k in pairs(teleports) do teleports[k] = nil end
  g.MelBackToBedroomPresentation({}, {})
  Hooks.uninstall(reg, g)
  eq(game:Flashback(), nil, "ended")
  eq(heroes[2].SubtitleColor, g.HeroData.SubtitleColor, "seat 2 dressed back (retail)")
  eq(alphas[40001], 1, "seat 1 shown"); eq(alphas[40003], 1, "seat 3 shown")
  -- retail teleports the actor to the bed (PresentationBiomeI.lua:1626); then the two watchers beside it
  local beside = {}
  for _, t in ipairs(teleports) do if t.DestinationId == 40002 then beside[#beside + 1] = t.Id end end
  eq(table.concat(beside, ","), "40001,40003", "both watchers beside the actor")
  eq(game.flashbackLast.ended, "back", "ended by retail")
  for _, line in ipairs(game:FlashbackLines()) do print("     " .. line) end
end)

check("flashback: entered without an initiator (the CLI) the representative plays; a map load ends it", function()
  g.SessionState.MapLoads = 3
  game.flashbackInitiator = nil
  local reg = Hooks.new()
  Hooks.sync(reg, g, "flashback", game:FlashbackHooks())
  g.SetupFlashback03(g.CurrentRun.CurrentRoom, {})
  Hooks.uninstall(reg, g)
  local fb = assert(game:Flashback())
  eq(fb.by, 1, "representative"); eq(fb.why, "representative", "why")
  g.SessionState.MapLoads = 4
  eq(game:Flashback(), nil, "the map load ended it"); eq(game.flashbackLast.ended, "map", "why")
  eq(game:FlashbackHolds(2), false, "nobody held")
  -- the test package's pre-state: the next CLI entry takes seat 3
  assert(game:FlashbackSetInitiator(3))
  eq(game:FlashbackActor(), 3, "pre-state initiator")
  game.flashbackInitiator = nil
end)

-- ----------------------------------------------------------- end credits

check("credits: the schedule is retail SpawnCredit's own game time, and the scroll outlasts the song", function()
  local sched = assert(CreditsTime.schedule(g.CreditsData))
  -- retail's loop (PresentationBiomeI.lua:2364, 2378-2380) with waits adding up
  clock = 0
  local starts = {}
  g.wait(g.CreditsData.PreSongDelay)
  local layout = { StartY = 0 }
  for i, credit in ipairs(g.CreditsData.ScrollingCredits) do
    starts[i] = clock - g.CreditsData.PreSongDelay
    g.SpawnCredit(credit, g.CreditsData.ScrollingCredits[i + 1], layout)
  end
  eq(math.abs(clock - sched.total) < 1e-6, true, ("total %.4f vs retail %.4f"):format(sched.total, clock))
  for i = 1, #starts do
    if math.abs(starts[i] - sched.entries[i].start) > 1e-6 then error(("entry %d start %.4f vs retail %.4f"):format(i, sched.entries[i].start, starts[i])) end
  end
  eq(sched.total >= g.CreditsData.SongDuration, true, ("scroll %.1f s >= song %d s (EndCreditsExitTimer waits the song, then the scroll)"):format(sched.total, g.CreditsData.SongDuration))
  local i, lead = CreditsTime.resume(sched, 100)
  eq(sched.entries[i].start >= 100 and (i == 1 or sched.entries[i - 1].start < 100), true, "resume at the first entry not begun")
  eq(math.abs(lead - (sched.entries[i].start - 100)) < 1e-9, true, "lead")
  print(("     scroll=%.2f s song=%d s entries=%d"):format(sched.total, g.CreditsData.SongDuration, #sched.entries))
end)

check("credits: phases from retail's own functions, every seat's hero hidden, the true ending read back", function()
  g.SessionState.MapLoads = 10
  for k in pairs(alphas) do alphas[k] = nil end
  local reg = Hooks.new()
  Hooks.sync(reg, g, "credits", game:CreditsHooks())
  g._worldTime = 1000
  g.SetupEndingCredits()
  eq(game:Credits().ph, "finale", "finale")
  g.roomData = g.RoomData.EndCredits01 -- a global retail's entrance reads (PresentationBiomeI.lua:2237), set by the engine's room flow
  g.RoomEntranceEndCredits(g.CurrentRun, g.CurrentRun.CurrentRoom, { ChariotId = 780625, CameraLockId = 780636 })
  for seat = 1, 3 do eq(alphas[40000 + seat], 0, "seat " .. seat .. " hidden") end
  -- the scroll: retail EndingCreditsPresentation; its exit timer runs too (waits are game time here)
  local exitTimer = g.EndCreditsExitTimer
  g.EndCreditsExitTimer = noop -- run below, after the scroll, as the engine would interleave them
  local sched = game:CreditsSchedule()
  local scrollAt
  local spawn = g.SpawnCredit
  g.SpawnCredit = function(...) scrollAt = scrollAt or g._worldTime; return spawn(...) end
  local waitFn = g.wait
  g.wait = function(t) g._worldTime = g._worldTime + (tonumber(t) or 0) end
  g.EndingCreditsPresentation(nil, { CameraPanId = 780638, CameraZoom = 0.75, ChariotId = 780625 })
  eq(game:Credits().ph, "ended", "CreditsScrollEnded")
  local view = game:CreditsView()
  eq(Messages.validCredits(view), true, "snap2 room.cr valid")
  eq(math.abs(view.el - (sched.total - sched.pre)) < 1e-6, true, "el at the end = the schedule")
  g.Kill = noop
  exitTimer()
  g.wait, g.SpawnCredit, g.EndCreditsExitTimer = waitFn, spawn, exitTimer
  Hooks.uninstall(reg, g)
  eq(game:Credits().ph, "done", "PlayedTrueEnding read")
  eq(g.GameState.ReachedTrueEnding, true, "retail wrote the true ending")
  local lines = game:CreditsLines()
  for _, line in ipairs(lines) do print("     " .. line) end
  eq(lines[1]:match("scrollSeconds=([%d.]+)"), ("%.2f"):format(sched.total), "measured scroll = schedule")
  g.SessionState.MapLoads = 11
  eq(game:Credits(), nil, "a map load ends the scene")
end)

check("snap2 room fields fb/cr validate", function()
  eq(Messages.validFlashback({ by = 1, form = "Chronos", ph = "on" }), true, "fb")
  eq(Messages.validFlashback({ by = 1, form = "Chronos", ph = "x" }), false, "fb ph")
  eq(Messages.validCredits({ ph = "scroll", el = 1.5, dur = 300 }), true, "cr")
  eq(Messages.validCredits({ ph = "scroll", el = -1 }), false, "cr el")
end)

print(("story_stock: %d passed, %d failed"):format(passed, failed))
os.exit(failed == 0 and 0 or 1)
