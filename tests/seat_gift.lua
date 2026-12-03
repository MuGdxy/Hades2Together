-- Gifts per seat and main story gifts as team events (perseat phase 2;
-- src/hack/team_gift.lua; D064 and supplement, D066 supplement) on the
-- installed retail scripts: retail GiveGift, GetRandomEligibleTextLines,
-- SpendResources unchanged; the seat context is the real one.
--   luatex --luaonly tests/seat_gift.lua <Content/Scripts>
local scripts = assert(arg[1], "pass the installed Content/Scripts directory")
local g = dofile("tests/lib/stock_world.lua")(scripts)
local function noop() end
-- Presentation, input blocks and the dialogue playback are not under test:
-- PlayTextLines writes its record (NarrativeLogic.lua:356-357) and returns.
for _, name in ipairs({ "ResourceGainPresentation", "ResourceSpendPresentation", "PlayVoiceLines", "CheckQuestStatus",
    "ReceivedGiftPresentation", "ReceivedGiftPresentationPost", "HideUseButton", "FreezePlayerUnit", "UnfreezePlayerUnit",
    "MarkObjectiveComplete", "ClearObjectives", "RecordMapState", "SelectCodexEntry", "CheckCodexUnlock",
    "AddTimerBlock", "RemoveTimerBlock", "AddInputBlock", "RemoveInputBlock", "SetPlayerInvulnerable",
    "SetPlayerVulnerable", "AddPlayerImmuneToForce", "RemovePlayerImmuneToForce", "CheckAchievement" }) do
  g[name] = noop
end
g.PlayTextLines = function(source, textLines)
  g.GameState.TextLinesRecord[textLines.Name] = true
  g.CurrentRun.TextLinesRecord[textLines.Name] = true
end
g.wait, g.waitUntil = noop, noop
-- A retail thread runs to its end at once here (its waits are no-ops).
g.thread = function(f, ...) return f(...) end
local env = setmetatable({ config = {}, rom = { game = g, log = { warning = error, info = noop } } }, { __index = _G })
local modules = {}
function env.import(path)
  if not modules[path] then modules[path] = assert(loadfile("src/" .. path, "t", env))() end
  return modules[path]
end
local Ctx = env.import("hack/seat_context.lua")
local Hooks = env.import("hack/hooks.lua")
local Personal = env.import("hack/seat_personal.lua")
local SeatState = env.import("gameplay/seat_state.lua")
local Session = env.import("protocol/session.lua")
local Buy = env.import("hack/world_purchase.lua")
local Gift = env.import("hack/team_gift.lua")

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
local heroes = {}
for seat = 1, 3 do
  heroes[seat] = g.CreateNewHero(nil, { WeaponName = g.HeroData.DefaultWeapon })
  heroes[seat].ObjectId = 40000 + seat
  heroes[seat].UntargetableFlags = {} -- per-room hero flags (SetupHeroObject)
  Ctx.scoped(Ctx.new(), g.CurrentRun, heroes[seat], g.UpdateHeroTraitDictionary)
end
g.CurrentRun.Hero = heroes[1]
g.CurrentRun.CurrentRoom = { Name = "Hub_Main", Encounter = {} }
-- The NPC: two gift tiers (one ordinary, one a main story tier for this test).
local npc = { Name = "NPC_Test_01", ObjectId = 600, GiftTextLineSets = {
  TestGiftPrivate01 = { Name = "TestGiftPrivate01", Cost = { GiftPoints = 1 }, PlayOnce = true },
  TestGiftMain01 = { Name = "TestGiftMain01", Cost = { GiftPoints = 2 }, PlayOnce = true },
} }
g.ActiveEnemies = { [600] = npc }
g.CanReceiveGift = function() return true end
Gift.MAINLINE_GIFT.TestGiftMain01 = true

local s = Ctx.new("off")
assert(Ctx.setMode(s, g, "on", Hooks.new()))
local online = { [1] = true, [2] = true, [3] = true }
local function refresh() Ctx.refresh(s, g, 1, { [2] = heroes[2], [3] = heroes[3] }, online, { [1] = "A", [2] = "B", [3] = "C" }) end
refresh()
local session = Session.new("serve")
local methods = {}
for k, v in pairs(Buy.methods) do methods[k] = v end
for k, v in pairs(Gift.methods) do methods[k] = v end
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
local P = s.personal
local function value(seat, root, key) return Personal.value(P, g, seat, root, key) end
for seat = 1, 3 do value(seat, "GameState", "Resources") end -- every player made now (from the template / a copy of it)
local function amount(seat, name) return (value(seat, "GameState", "Resources") or {})[name] or 0 end
local function setWallet(seat, name, n) Personal.setResource(P, g, seat, name, n) end
-- A seat's gift part of its partition (what the records are about).
local function giftPart(seat)
  local out = {}
  for _, root in ipairs({ "GameState", "CurrentRun" }) do
    for _, key in ipairs({ "GiftRecord", "GiftResourceRecord", "GiftTextLinesOrderRecord", "TextLinesRecord" }) do
      local v = value(seat, root, key)
      if v ~= nil then out[root .. "." .. key] = v end
    end
  end
  return SeatState.encode(out)
end

check("GiftRecords for another seat = what retail GiveGift writes for the giver", function()
  -- equal pre-state: seats 1 and 2 without gift records
  local before1, before2 = giftPart(1), giftPart(2)
  eq(before1, before2, "same before")
  local lines = npc.GiftTextLineSets.TestGiftPrivate01
  setWallet(1, "GiftPoints", 3)
  game:InSeatContext(1, g.GiveGift, npc, "GiftPoints", 1, lines)
  game:GiftRecords(2, "NPC_Test_01", "GiftPoints", 1, "TestGiftPrivate01")
  eq(giftPart(2), giftPart(1), "same records")
  eq(amount(1, "GiftPoints"), 2, "the giver paid (retail)")
end)

check("an ordinary gift is the giver's alone", function()
  setWallet(3, "GiftPoints", 1)
  local before2 = giftPart(2)
  npc.GiftTextLineSets.TestGiftPrivate01.PlayOnce = nil
  local main = npc.GiftTextLineSets.TestGiftMain01
  npc.GiftTextLineSets.TestGiftMain01 = nil -- only the ordinary tier offered
  local r = assert(game:TeamGift(3, "NPC_Test_01", "GiftPoints", 1))
  npc.GiftTextLineSets.TestGiftMain01 = main
  eq(r.result, "given", r.reason); eq(r.team, false, "not a team event")
  eq(amount(3, "GiftPoints"), 0, "seat 3 paid")
  eq(giftPart(2), before2, "seat 2 untouched")
  eq(value(3, "GameState", "GiftRecord").NPC_Test_01.GiftPoints, 1, "seat 3's record")
end)

check("a main story tier with one seat short: refused, nobody pays", function()
  npc.GiftTextLineSets.TestGiftPrivate01 = nil -- only the main story tier is offered now
  setWallet(1, "GiftPoints", 2); setWallet(2, "GiftPoints", 1); setWallet(3, "GiftPoints", 5)
  local r = assert(game:TeamGift(1, "NPC_Test_01", "GiftPoints", 2))
  eq(r.result, "refused"); eq(r.reason, "short"); eq(r.team, true, "team event")
  eq(table.concat(r.shortfall, ","), "2:GiftPoints:1/2", "shortfall")
  eq(amount(1, "GiftPoints"), 2, "seat 1 unchanged"); eq(amount(3, "GiftPoints"), 5, "seat 3 unchanged")
end)

check("a main story tier: every online seat pays and gets the records; the offline seat later, without paying", function()
  online[3] = nil; refresh()
  setWallet(2, "GiftPoints", 2)
  -- the dialog ledger as dialog's TalkPlay starts it (hack/dialogue.lua TalkMainlineEventStart)
  game.talk = { mainline = {}, counts = {} }
  local event = { id = 1, name = "TestGiftMain01", talker = 1, kind = "gift", present = { 1, 2 }, absent = { 3 }, applied = {} }
  game.talk.mainline[1] = event
  local before3 = amount(3, "GiftPoints")
  local record3 = value(3, "GameState", "GiftRecord").NPC_Test_01.GiftPoints -- 1: seat 3's ordinary gift above
  local r = assert(game:TeamGift(1, "NPC_Test_01", "GiftPoints", 2))
  eq(r.result, "given", tostring(r.reason)); eq(r.team, true, "team")
  eq(table.concat(r.others, ","), "2", "seat 2 paid and recorded")
  eq(amount(1, "GiftPoints"), 0, "seat 1 paid 2"); eq(amount(2, "GiftPoints"), 0, "seat 2 paid 2")
  for seat = 1, 2 do
    eq(value(seat, "GameState", "TextLinesRecord").TestGiftMain01, true, "seat " .. seat .. " dialogue record")
    eq(value(seat, "GameState", "GiftRecord").NPC_Test_01.GiftPoints >= 2, true, "seat " .. seat .. " gift record")
  end
  eq(value(3, "GameState", "TextLinesRecord").TestGiftMain01, nil, "the offline seat not yet")
  eq(event.gift and event.gift.lines, "TestGiftMain01", "the ledger carries the gift")
  -- seat 3 comes back: dialog's catch-up calls the per-seat write
  online[3] = true; refresh()
  eq(game:TalkMainlinePerSeatWrite(3, event), true, "written")
  eq(value(3, "GameState", "TextLinesRecord").TestGiftMain01, true, "seat 3 dialogue record")
  eq(value(3, "GameState", "GiftRecord").NPC_Test_01.GiftPoints, record3 + 2, "seat 3 gift record +2")
  eq(amount(3, "GiftPoints"), before3, "seat 3 paid nothing")
  print("     " .. game:GiftLine())
end)

check("phase 3: the return keepsake for every paying online seat; retail GiveGift routed to the team gift", function()
  -- a keepsake level of this NPC unlocked by the main story tier (retail GiftData shape)
  g.GiftData = g.GiftData or {}
  g.GiftData.NPC_Test_01 = { { Gift = "TestKeepsake01", GameStateRequirements = {
    { PathTrue = { "GameState", "TextLinesRecord", "TestGiftMain02" } } } } }
  npc.GiftTextLineSets = { TestGiftMain02 = { Name = "TestGiftMain02", Cost = { GiftPoints = 1 }, PlayOnce = true } }
  Gift.MAINLINE_GIFT.TestGiftMain02 = true
  g.PlayerReceivedGiftPresentation = noop
  online = { [1] = true, [2] = true }; refresh()
  for seat = 1, 3 do setWallet(seat, "GiftPoints", 1) end
  -- the gift menu's retail call on the authority (seat 2 gives) goes through TeamGift
  local reg = Hooks.new()
  Hooks.sync(reg, g, "perseat", game:GiftHooks())
  game.talk = { mainline = { { id = 2, name = "TestGiftMain02", talker = 2, kind = "gift", present = { 1, 2 }, absent = { 3 }, applied = {} } }, counts = {} }
  Ctx.scoped(s, g.CurrentRun, heroes[2], g.GiveGift, npc, "GiftPoints", 1, npc.GiftTextLineSets.TestGiftMain02)
  Hooks.uninstall(reg, g)
  eq(game.giftRouted, 1, "routed"); eq(game.giftLast.team, true, "team gift")
  eq(amount(1, "GiftPoints"), 0, "seat 1 paid"); eq(amount(2, "GiftPoints"), 0, "seat 2 paid")
  eq(value(2, "GameState", "GiftPresentation").TestKeepsake01, true, "the giver's keepsake (retail)")
  eq(value(1, "GameState", "GiftPresentation").TestKeepsake01, true, "seat 1 paid: its own keepsake")
  eq(value(1, "GameState", "NewKeepsakeItem").TestKeepsake01, true, "seat 1: new keepsake mark")
  eq((value(3, "GameState", "GiftPresentation") or {}).TestKeepsake01, nil, "offline seat 3 did not pay: no keepsake")
  eq(table.concat(game.giftLast.keepsakes, ","), "1:TestKeepsake01", "readback")
end)

check("mainline Taverna/Fishing gift dialogues (MorosTaverna02, HecateFishing02) are in MAINLINE_GIFT", function()
  eq(Gift.MAINLINE_GIFT.MorosTaverna02, true, "MorosTaverna02 is a team gift")
  eq(Gift.MAINLINE_GIFT.HecateFishing02, true, "HecateFishing02 is a team gift")
  eq(Gift.MAINLINE_GIFT.HecateBathHouse02, true, "HecateBathHouse02 is a team gift")
  eq(Gift.MAINLINE_GIFT.HecateGift08, true, "HecateGift08 is a team gift")
end)

print(("seat_gift: %d passed, %d failed"):format(passed, failed))
os.exit(failed == 0 and 0 or 1)
