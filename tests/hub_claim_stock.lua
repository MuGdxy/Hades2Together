-- World write requests from the local Crossroads (hub H5; src/hack/hub_claim.lua;
-- docs/research/hub-local.md §1.3 (a)) on the installed retail scripts
-- (tests/lib/stock_world.lua): a garden harvest claimed by seat 2 runs retail
-- UseGardenPlot in seat 2's context (the real hack/seat_context.lua and
-- perseat partitions) and must write what retail's own single-player
-- harvest writes from the same pre-state: the plot's state and the harvest in
-- the harvesting seat's wallet (and nobody else's). A second claim on the
-- same plot is denied by retail's own condition.
--   luatex --luaonly tests/hub_claim_stock.lua <Content/Scripts>
local scripts = assert(arg[1], "pass the installed Content/Scripts directory")
local g = dofile("tests/lib/stock_world.lua")(scripts)
local function noop() end
for _, name in ipairs({ "ResourceGainPresentation", "ResourceSpendPresentation", "PlayVoiceLines", "CheckQuestStatus", "PlaySound",
    "CheckProgressAchievements", "CheckSeedStatus", "GardenHarvestStartPresentation", "GardenHarvestEndPresentation",
    "GardenBonusSeedPresentation", "UpdateAffordabilityStatus", "Destroy", "SetAnimation", "RandomSynchronize" }) do
  g[name] = noop
end
g.wait, g.waitUntil = noop, noop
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
local Session = env.import("protocol/session.lua")
local Claim = env.import("hack/hub_claim.lua")
local Buy = env.import("hack/world_purchase.lua")
local Clock = env.import("hack/world_clock.lua")

local passed, failed = 0, 0
local function eq(a, b, what) if a ~= b then error(("%s: expected %s, got %s"):format(what, tostring(b), tostring(a)), 2) end end
local function check(name, fn)
  local ok, err = xpcall(fn, debug.traceback)
  if ok then passed = passed + 1; print("ok   " .. name) else failed = failed + 1; print("FAIL " .. name .. "\n" .. tostring(err)) end
end

-- A seed and one of its outcomes from the retail garden data: the first in
-- sorted key order, so every run picks the same one (pairs order changes per
-- process).
local function sortedKeys(t)
  local keys = {}
  for k in pairs(t) do keys[#keys + 1] = k end
  table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
  return keys
end
local seedName, outcomeKey, outcome
for _, name in ipairs(sortedKeys(g.GardenData.Seeds)) do
  local outcomes = g.GardenData.Seeds[name].RandomOutcomes or {}
  for _, key in ipairs(sortedKeys(outcomes)) do
    local o = outcomes[key]
    if o.AddResources and next(o.AddResources) then seedName, outcomeKey, outcome = name, key, o; break end
  end
  if seedName then break end
end
assert(seedName, "a retail seed with an outcome")
local PLOT = g.GardenData.PlotOrder[1]

local function newWorld()
  g.GameState = {}
  g.GameStateInit()
  g.CurrentRun = {}
  g.RunStateInit()
  g.MapStateInit()
  g.SessionMapStateInit()
  g.CurrentRun.CurrentRoom = { Name = "Hub_Main", Encounter = {} }
  -- Pre-state: a ripe plot (what GardenPlantSeed and GardenTimeTick leave).
  g.GameState.GardenPlots[PLOT] = { ObjectId = PLOT, Name = "GardenPlot", SeedName = seedName, OutcomeKey = outcomeKey,
    ReadyForHarvest = true, GrowTimeRemaining = 0, PlantId = 9001, OnUsedFunctionName = "UseGardenPlot" }
end

local function plotState(plot)
  return ("SeedName=%s ReadyForHarvest=%s UseText=%s"):format(tostring(plot.SeedName), tostring(plot.ReadyForHarvest), tostring(plot.UseText))
end

-- ---- retail's own harvest, one player ------------------------------------------
newWorld()
local refHero = g.CreateNewHero(nil, { WeaponName = g.HeroData.DefaultWeapon })
refHero.ObjectId = 40009
g.CurrentRun.Hero = refHero
local before = {}
for res in pairs(outcome.AddResources) do before[res] = g.GameState.Resources[res] or 0 end
g.UseGardenPlot(g.GameState.GardenPlots[PLOT], {}, refHero)
local reference = { plot = plotState(g.GameState.GardenPlots[PLOT]), gained = {} }
for res in pairs(outcome.AddResources) do reference.gained[res] = (g.GameState.Resources[res] or 0) - before[res] end

-- ---- the same harvest as seat 2's claim -----------------------------------------
newWorld()
local heroes = {}
for seat = 1, 2 do
  heroes[seat] = g.CreateNewHero(nil, { WeaponName = g.HeroData.DefaultWeapon })
  heroes[seat].ObjectId = 40000 + seat
  Ctx.scoped(Ctx.new(), g.CurrentRun, heroes[seat], g.UpdateHeroTraitDictionary)
end
g.CurrentRun.Hero = heroes[1]
local s = Ctx.new("off")
local reg = Hooks.new()
assert(Ctx.setMode(s, g, "on", reg))
Ctx.refresh(s, g, 1, { [2] = heroes[2] }, { [1] = true, [2] = true }, { [1] = "A", [2] = "B" })

local sent, commits = {}, {}
local P = s.personal
local game = setmetatable({ session = Session.new("serve") }, { __index = function(_, k) return Claim.methods[k] or Buy.methods[k]
  or Clock.methods[k] end })
function game:SeatContext() return s end
function game:SeatHero(seat) return heroes[seat] end
function game:OnlineSeats() return { 1, 2 } end
function game:HubMode() return "local", "Hub_Main" end
function game:MirrorCommit(seat, info) commits[#commits + 1] = seat .. ":" .. info.kind .. ":" .. info.part; return #commits end
function game:SeatSend(seat, msg) sent[#sent + 1] = { seat = seat, msg = msg } end
local P = s.personal
-- A seat's wallet: through its context when not parked; while parked (local
-- mode) the live tables are nobody's, so its stored partition.
local function amount(seat, name)
  if P.parked then return (Personal.value(P, g, seat, "GameState", "Resources") or {})[name] or 0 end
  return Ctx.scoped(s, g.CurrentRun, heroes[seat], g.GetResourceAmount, name)
end

check("a harvest claim runs retail UseGardenPlot in the claimant's context: the same plot state and harvest as retail's own", function()
  local had1, had2 = {}, {}
  for res in pairs(outcome.AddResources) do had1[res], had2[res] = amount(1, res), amount(2, res) end
  -- Park (local mode: the authority's own tables are nobody's); the claim's task lifts it.
  Personal.park(P, g)
  eq(game:HubClaim(2, { id = 7, kind = "harvest", target = PLOT }, 1), "queued")
  eq(plotState(g.GameState.GardenPlots[PLOT]), reference.plot, "plot state as retail's harvest")
  for res, n in pairs(reference.gained) do
    eq(amount(2, res) - had2[res], n, "seat 2 got retail's harvest of " .. res)
    eq(amount(1, res) - had1[res], 0, "seat 1 got nothing of " .. res)
  end
  eq(P.parked, true, "parked again after the claim's task")
  eq(table.concat(commits, ","), "2:reinstall:all,1:reinstall:world", "the claimant gets world + its partition, the other seat the world")
  eq(sent[1].seat, 2); eq(sent[1].msg.t, "hubClaimResult"); eq(sent[1].msg.ok, true); eq(sent[1].msg.v, 1)
end)

check("a second claim on the same plot is denied by retail's own condition, with the world to judge again on", function()
  sent, commits = {}, {}
  game:HubClaim(1, { id = 3, kind = "harvest", target = PLOT }, 2)
  eq(sent[1].seat, 1); eq(sent[1].msg.ok, false); eq(sent[1].msg.why, "not planted")
  eq(table.concat(commits, ","), "1:reinstall:world", "the denied seat gets the current world")
  assert(game:HubClaimLines()[1]:match("^hubClaim served=1 denied=1 failed=0 queued=0 "), game:HubClaimLines()[1])
end)

-- ---- planting: the claim's data steps against retail's GardenPlantSeed ------------------
-- Retail's randomness pinned the same way for both (the grow time and the outcome).
for _, name in ipairs({ "CloseInventoryScreen", "SpawnObstacle", "StopStatusAnimation", "GardenPlantSeedPresentation", "AddInputBlock",
    "RemoveInputBlock" }) do
  g[name] = noop
end
g.RandomInt = function(a) return a end
g.GetRandomValueFromWeightedList = function(list)
  local keys = {}
  for k in pairs(list) do keys[#keys + 1] = k end
  table.sort(keys)
  return keys[1]
end
local function plotFields(plot)
  return ("SeedName=%s StartingGrowTime=%s GrowTimeRemaining=%s TimesUsed=%s UseText=%s OutcomeKey=%s Icon=%s"):format(
    tostring(plot.SeedName), tostring(plot.StartingGrowTime), tostring(plot.GrowTimeRemaining), tostring(plot.TimesUsed),
    tostring(plot.UseText), tostring(plot.OutcomeKey), tostring(plot.ResourceIconPath))
end

check("a plant claim's data steps write what retail GardenPlantSeed writes, the seed from the planting seat's wallet", function()
  -- Retail's own planting from a pre-state: an empty plot, two seeds.
  local saved = { gs = g.GameState, run = g.CurrentRun, hero = g.CurrentRun.Hero }
  local refGs, refRun = {}, {}
  g.GameState, g.CurrentRun = refGs, refRun
  g.GameStateInit(); g.RunStateInit()
  g.CurrentRun.Hero = refHero
  g.GameState.Resources.SeedMystery = 2
  local refPlot = { ObjectId = PLOT, TimesUsed = 0 }
  g.GameState.GardenPlots[PLOT] = refPlot
  g.GardenPlantSeed({ Args = { PlantTarget = refPlot } }, { ResourceData = g.ResourceData.SeedMystery }, {})
  local reference = { plot = plotFields(refPlot), seeds = g.GameState.Resources.SeedMystery, last = g.GameState.GardenLastSeedPlanted }
  g.GameState, g.CurrentRun = saved.gs, saved.run
  -- The same as seat 2's claim (the world of the claims above; the plot is empty after its harvest).
  Personal.setResource(P, g, 2, "SeedMystery", 2)
  local plot = g.GameState.GardenPlots[PLOT]
  plot.TimesUsed = 0
  sent, commits = {}, {}
  game:HubClaim(2, { id = 9, kind = "plant", target = PLOT, arg = "SeedMystery" }, 3)
  eq(sent[1] and sent[1].msg.ok, true, "served: " .. tostring(sent[1] and sent[1].msg.why))
  eq(plotFields(g.GameState.GardenPlots[PLOT]), reference.plot, "the plot as retail's planting")
  eq(amount(2, "SeedMystery"), reference.seeds, "seat 2 spent its seed as retail")
  eq(g.GameState.GardenLastSeedPlanted, reference.last, "last seed planted")
  -- A seat without the seed is refused in its own context; the plot is unchanged.
  g.GameState.GardenPlots[558337] = { ObjectId = 558337, TimesUsed = 0 }
  Personal.setResource(P, g, 1, "SeedMystery", 0)
  sent = {}
  game:HubClaim(1, { id = 10, kind = "plant", target = 558337, arg = "SeedMystery" }, 4)
  eq(sent[1].msg.ok, false); eq(sent[1].msg.why, "no seed SeedMystery")
  eq(g.GameState.GardenPlots[558337].SeedName, nil, "nothing planted")
end)

check("a world purchase while the authority is parked (local mode) charges every seat its own price", function()
  local item = "WorldUpgradeToolsShop"
  g.WorldUpgradeData[item].GameStateRequirements = nil
  g.GameState.WorldUpgrades[item], g.GameState.WorldUpgradesAdded[item] = nil, nil
  if P.parked then Personal.unpark(P, g, 1) end
  Personal.setResource(P, g, 1, "PlantFMoly", 1)
  Personal.setResource(P, g, 2, "PlantFMoly", 2)
  Personal.park(P, g)
  game.worldBuy, game.worldBuyLast = nil, nil
  assert(game:WorldBuy("start", 1, item))
  local r = game:WorldBuy("confirm", 2)
  eq(r and r.result, "done", "bought: " .. tostring(r and (r.reason or r.result)))
  eq(amount(1, "PlantFMoly"), 0, "seat 1 paid 1")
  eq(amount(2, "PlantFMoly"), 1, "seat 2 paid 1")
  eq(P.parked, true, "parked again after the purchase")
end)

check("local mode: a guest seat whose hub hero is not the seat context's still pays from its own wallet (live run 34)", function()
  local item = "WorldUpgradeToolsShop"
  g.GameState.WorldUpgrades[item], g.GameState.WorldUpgradesAdded[item] = nil, nil
  if P.parked then Personal.unpark(P, g, 1) end
  Personal.setResource(P, g, 1, "PlantFMoly", 1)
  Personal.setResource(P, g, 2, "PlantFMoly", 2)
  Personal.park(P, g)
  -- In the Crossroads a guest seat's unit carries a plain hero table the seat
  -- context does not map to the seat (live run 34: seat 2 listed as paid, never charged).
  local hubHero = g.CreateNewHero(nil, { WeaponName = g.HeroData.DefaultWeapon })
  hubHero.ObjectId = 40092
  local bound = game.SeatHero
  game.SeatHero = function(self, seat) if seat == 2 then return hubHero end return bound(self, seat) end
  game.worldBuy, game.worldBuyLast = nil, nil
  assert(game:WorldBuy("start", 1, item))
  local r = game:WorldBuy("confirm", 2)
  game.SeatHero = bound
  eq(r and r.result, "done", "bought: " .. tostring(r and (r.reason or r.result)))
  eq(amount(1, "PlantFMoly"), 0, "seat 1 paid 1")
  eq(amount(2, "PlantFMoly"), 1, "seat 2 paid 1 from its own wallet")
  eq(P.parked, true, "parked again"); eq(P.pin, nil, "no seat pinned after the tasks")
end)

check("nested seat tasks (a team gift charges seat 2 while the giver's seat-1 task runs) stack their pins", function()
  if P.parked then Personal.unpark(P, g, 1) end
  Personal.setResource(P, g, 1, "PlantFMoly", 3)
  Personal.setResource(P, g, 2, "PlantFMoly", 3)
  Personal.park(P, g)
  Personal.hold(P, g, 1) -- the giver's task (still running)
  game:InSeatContext(2, g.SpendResources, { PlantFMoly = 1 }, "test", { SkipQuestStatusCheck = true })
  g.SpendResources({ PlantFMoly = 1 }, "test", { SkipQuestStatusCheck = true }) -- the giver pays, back in its own context
  Personal.release(P, g)
  eq(amount(1, "PlantFMoly"), 2, "seat 1 paid once")
  eq(amount(2, "PlantFMoly"), 2, "seat 2 paid once, in its own wallet")
  eq(P.parked, true); eq(P.pin, nil)
end)

-- ---- the vow altar's lease (§1.3 (b)): its close runs the screen's data steps ----------------
for _, name in ipairs({ "ShrineScreenUpdateSkellyText", "ShrineScreenRankUpPresentation", "ShrineScreenRankDownPresentation",
    "ShrineScreenResetPresentation", "ShrineScreenAlreadyAtMaxPresentation", "ShrineScreenAlreadyAtMinPresentation" }) do
  g[name] = noop
end
-- Three vows that rank up at least twice on a fresh world (retail's own eligibility).
local vows = {}
for _, name in ipairs(g.ShrineUpgradeOrder) do
  local data = g.MetaUpgradeData[name]
  if data and g.GetShrineUpgradeMaxRank(data) >= 2 and #vows < 3 then vows[#vows + 1] = name end
end
assert(#vows == 3, "three retail vows with two ranks")
local A, B, C = vows[1], vows[2], vows[3]
local acts = { { op = "up", name = A }, { op = "up", name = A }, { op = "up", name = B }, { op = "down", name = A },
  { op = "down", name = C } }
for _ = 1, 8 do acts[#acts + 1] = { op = "up", name = C } end -- past its max rank: retail clamps
acts[#acts + 1] = { op = "reset" }
acts[#acts + 1] = { op = "up", name = B }

local function vowState()
  local out = {}
  for _, name in ipairs(g.ShrineUpgradeOrder) do
    local rank = g.GameState.ShrineUpgrades[name]
    if rank and rank ~= 0 then out[#out + 1] = name .. "=" .. rank end
  end
  return table.concat(out, ",") .. " spent=" .. tostring(g.GameState.SpentShrinePointsCache)
end

-- Retail's screen functions, pressed in the same order (the selected item is the button pressed).
-- On a fresh world of its own (the seat context keeps the claims' world: restored after).
local function freshWorld()
  local saved = { gs = g.GameState, run = g.CurrentRun }
  g.GameState, g.CurrentRun = {}, {}
  g.GameStateInit(); g.RunStateInit()
  return function() g.GameState, g.CurrentRun = saved.gs, saved.run end
end
local function retailVows()
  local restore = freshWorld()
  local screen = { Components = {}, NumItems = 0 }
  for i, name in ipairs(g.ShrineUpgradeOrder) do
    screen.Components["ItemButton" .. i] = { Data = g.MetaUpgradeData[name] or { Name = name } }
    screen.NumItems = i
  end
  screen.Components.ResetAllButton = { Id = 1 }
  local trail = {}
  for _, act in ipairs(acts) do
    if act.op == "reset" then g.ShrineLogicResetAll(screen, screen.Components.ResetAllButton)
    else
      screen.SelectedItem = { Data = g.MetaUpgradeData[act.name] }
      if act.op == "up" then g.ShrineScreenRankUp(screen) else g.ShrineScreenRankDown(screen) end
    end
    trail[#trail + 1] = vowState()
  end
  restore()
  return trail
end

check("the vow altar's close: each screen action's data steps write what retail's screen function writes", function()
  local reference = retailVows()
  local restore = freshWorld()
  for i, act in ipairs(acts) do
    Claim.shrineStep(g, act)
    eq(vowState(), reference[i], "after action " .. i .. " (" .. act.op .. " " .. tostring(act.name) .. ")")
  end
  restore()
  assert(reference[#reference]:find(B .. "=1", 1, true), reference[#reference])
end)

check("the vow altar's lease: one holder; a second seat is refused; the close runs its actions in its context, every seat gets the world", function()
  g.GameState.ShrineUpgrades[A] = nil
  sent, commits = {}, {}
  local online = { 1, 2 }
  game.OnlineSeats = function() return online end
  eq(game:HubClaim(1, { id = 1, kind = "shrine", target = 589694 }, 1), "queued")
  eq(sent[1].msg.ok, true, "seat 1 holds the lease"); eq(table.concat(commits, ","), "1:reinstall:world", "the holder gets the world only")
  game:HubClaim(2, { id = 1, kind = "shrine", target = 589694 }, 2)
  eq(sent[2].seat, 2); eq(sent[2].msg.ok, false); eq(sent[2].msg.why, "held by seat 1")
  game:HubClaim(2, { id = 2, kind = "shrineClose", target = 589694, acts = { { op = "up", name = A } } }, 2)
  eq(sent[3].msg.ok, false, "only the holder closes"); eq(g.GameState.ShrineUpgrades[A] or 0, 0)
  commits = {}
  game:HubClaim(1, { id = 2, kind = "shrineClose", target = 589694, acts = { { op = "up", name = A }, { op = "up", name = A } } }, 3)
  eq(sent[4].seat, 1); eq(sent[4].msg.ok, true); eq(g.GameState.ShrineUpgrades[A], 2, "the holder's actions, by retail's data steps")
  eq(table.concat(commits, ","), "1:reinstall:all,2:reinstall:world", "one commit for every seat")
  assert(game:HubClaimLines()[1]:find("shrine=none leaseLast=1:closed:2/2", 1, true), game:HubClaimLines()[1])
  -- A holder that goes offline releases it (no duration); the next seat gets it.
  game:HubClaim(1, { id = 3, kind = "shrine", target = 589694 }, 4)
  online = { 2 }
  game:HubClaimStep(5)
  assert(game:HubClaimLines()[1]:find("shrine=none leaseLast=1:released:offline", 1, true), game:HubClaimLines()[1])
  game:HubClaim(2, { id = 3, kind = "shrine", target = 589694 }, 6)
  eq(sent[#sent].seat, 2); eq(sent[#sent].msg.ok, true)
  game.OnlineSeats = function() return { 1, 2 } end
end)

-- ---- the world clock (hack/world_clock.lua; serialcheck 2026-12-02) --------------------------
local MAILBOX = 900001
local function mailbox(seat)
  local t = P.parked and Personal.value(P, g, seat, "GameState", "MailboxStatus")
    or Ctx.scoped(s, g.CurrentRun, heroes[seat], function() return g.GameState.MailboxStatus end)
  return t and t[MAILBOX] and t[MAILBOX].TimeRemaining
end
local function setMailbox(seat, n)
  Personal.applyOps(P, g, seat, { { op = "set", path = { "GameState", "MailboxStatus", MAILBOX }, value = { TimeRemaining = n } } })
end
local function growing()
  local out = {}
  for _, id in ipairs({ 558335, 558337 }) do
    g.GameState.GardenPlots[id] = { ObjectId = id, SeedName = "SeedMystery", GrowTimeRemaining = 5, ReadyForHarvest = false }
  end
  g.GameState.GardenPlots[558336] = { ObjectId = 558336, SeedName = "SeedMystery", GrowTimeRemaining = 2, ReadyForHarvest = false }
  return out
end
local function plots()
  local out = {}
  for _, id in ipairs({ 558335, 558336, 558337 }) do
    local p = g.GameState.GardenPlots[id]
    out[#out + 1] = id .. ":" .. tostring(p.GrowTimeRemaining) .. ":" .. tostring(p.ReadyForHarvest)
  end
  return table.concat(out, ",")
end

check("a time claim: retail's GardenTimeTick once on the authority, the plots as retail's own tick; every seat gets the commit", function()
  -- Retail's own: one player's tick of 3 from the same plots.
  local restore = freshWorld()
  g.GameState.GardenPlots = {}
  growing()
  g.GardenTimeTick({ Ticks = 3 })
  local reference = plots()
  restore()
  g.GameState.GardenPlots = {}
  growing()
  sent, commits = {}, {}
  game:HubClaim(1, { id = 20, kind = "time", target = 3, arg = "GardenTimeTick" }, 1)
  eq(sent[1].msg.ok, true, tostring(sent[1].msg.why))
  eq(plots(), reference, "the plots as retail's own tick, once")
  eq(reference, "558335:2:false,558336:0:true,558337:2:false")
  eq(table.concat(commits, ","), "1:reinstall:all,2:reinstall:all", "every seat: the world and its own mailbox")
  sent = {}
  game:HubClaim(2, { id = 21, kind = "time", target = 3, arg = "Kill" }, 2)
  eq(sent[1].msg.ok, false, "only retail's clock functions")
  game:HubClaim(2, { id = 22, kind = "time", target = 65, arg = "GardenTimeTick" }, 3)
  eq(sent[2].msg.ok, false, "a bounded tick count")
  eq(plots(), reference, "nothing ticked by the refused claims")
end)

check("the mailbox is each seat's: retail's night GamePhaseTick ticks every online seat's mailbox once, the garden once", function()
  if P.parked then Personal.unpark(P, g, 1) end
  setMailbox(1, 4); setMailbox(2, 6)
  g.GameState.GardenPlots = {}
  growing()
  -- The authority's hook (hack/world_clock.lua WorldClockHooks) around retail MailboxTimeTick.
  local retailMailbox = g.MailboxTimeTick
  g.MailboxTimeTick = function(...) return game:WorldClockMailbox(retailMailbox, ...) end
  g.GamePhaseTick()
  g.MailboxTimeTick = retailMailbox
  eq(mailbox(1), 3, "seat 1's mailbox ticked once"); eq(mailbox(2), 5, "seat 2's mailbox ticked once")
  eq(plots(), "558335:4:false,558336:1:false,558337:4:false", "the garden ticked once")
  -- In local mode (parked) too, through the time claim.
  Personal.park(P, g)
  g.MailboxTimeTick = function(...) return game:WorldClockMailbox(retailMailbox, ...) end
  sent, commits = {}, {}
  game:HubClaim(2, { id = 23, kind = "time", target = 2, arg = "MailboxTimeTick" }, 4)
  g.MailboxTimeTick = retailMailbox
  eq(sent[1].msg.ok, true, tostring(sent[1].msg.why))
  eq(mailbox(1), 1); eq(mailbox(2), 3)
  eq(P.parked, true, "parked again")
  assert(game:WorldClockLines()[1]:find("mailboxSeats=2", 1, true), game:WorldClockLines()[1])
end)

-- ---- D089: ConcludeFlashback data steps equal retail FlashbackPresentation.lua:788 -----------
check("D089: concludeFlashbackData writes the same state and LoadMap as retail ConcludeFlashback", function()
  local HubMode = env.import("hack/hub_mode.lua")
  assert(type(g.ConcludeFlashback) == "function", "retail FlashbackPresentation.lua ConcludeFlashback loaded")
  local function setupFlashback()
    g.SessionState = { MapLoads = 7, InFlashback = true }
    g.AudioState = { SecretMusicId = 123, SecretMusicName = "/Music/Test" }
    g.CurrentHubRoom = g.HubRoomData.Flashback_Hub_Main
    g.CurrentRun.Hero = g.CreateNewHero(nil, { WeaponName = g.HeroData.DefaultWeapon })
    g.CurrentRun.Hero.SubtitleColor = { 10, 20, 30, 255 }
    g.CurrentRun.Hero.LineHistoryName = "PlayerUnit_Flashback"
    g.CurrentRun.Hero.AttachedAnimationName = "LaurelCindersSpawner_Young"
    g.CurrentRun.Hero.Portrait = "Portrait_Mel_Child_01"
  end
  local function snap(loadArg)
    return ("%s|%s|%s|%s|%s|%s|%s"):format(
      tostring(g.SessionState.InFlashback),
      tostring(g.CurrentRun.Hero.SubtitleColor == g.HeroData.SubtitleColor),
      tostring(g.CurrentRun.Hero.LineHistoryName),
      tostring(g.CurrentRun.Hero.AttachedAnimationName),
      tostring(g.CurrentRun.Hero.Portrait),
      tostring(g.CurrentHubRoom),
      tostring(loadArg and loadArg.Name))
  end
  -- Stub presentation-only calls of retail ConcludeFlashback.
  local saved = {}
  for _, name in ipairs({ "AddInputBlock", "RemoveInputBlock", "StopSound", "AdjustRadialBlurDistance", "AdjustRadialBlurStrength",
      "FullScreenFadeOutAnimation", "AdjustColorGrading", "DestroyCameraWalls", "ShowCombatUI", "RequestSave",
      "CreateDevSaveName", "UnloadPackages", "ResumeMusic", "LoadMap" }) do
    saved[name] = g[name]
    g[name] = noop
  end
  local retailLoad, dataLoad
  g.LoadMap = function(args) retailLoad = args end
  local restore = freshWorld()
  setupFlashback()
  g.ConcludeFlashback()
  local reference = snap(retailLoad)
  restore()

  g.LoadMap = function(args) dataLoad = args end
  restore = freshWorld()
  setupFlashback()
  HubMode.concludeFlashbackData(g)
  local actual = snap(dataLoad)
  restore()
  for name, fn in pairs(saved) do g[name] = fn end

  eq(actual, reference, "concludeFlashbackData matches retail ConcludeFlashback data mutations")
  eq(dataLoad and dataLoad.Name, "Hub_Main", "loads Hub_Main")
  eq(dataLoad and dataLoad.ResetBinks, false, "ResetBinks=false")
end)

-- ---- cook claim: cauldron recipe collection in Hub local mode --------------------
check("cook claim: world product (MixerShadow) clears CookStatus and grants once; personal product goes to all payers", function()
  local restore = freshWorld()
  g.CurrentRun.CurrentRoom = { Name = "Hub_Main", Encounter = {} }
  Personal.park(P, g)
  local CAULDRON = 558175
  -- 1. World product (WorldUpgradeMixerShadow -> MixerShadow)
  g.GameState.Resources.MixerShadow = 0
  g.GameState.CookStatus[CAULDRON] = { ItemName = "WorldUpgradeMixerShadow", TimeRemaining = 2, H2TPayers = { "A", "B" } }
  sent, commits = {}, {}
  game:HubClaim(2, { id = 30, kind = "cook", target = CAULDRON }, 10)
  eq(sent[1].msg.ok, false, "denied while TimeRemaining > 0")
  g.GameState.CookStatus[CAULDRON].TimeRemaining = 0
  sent, commits = {}, {}
  game:HubClaim(2, { id = 31, kind = "cook", target = CAULDRON }, 11)
  eq(sent[1].msg.ok, true, tostring(sent[1].msg.why))
  eq(g.GameState.CookStatus[CAULDRON], nil, "CookStatus cleared")
  eq(g.GameState.Resources.MixerShadow, 1, "MixerShadow granted once to world inventory")
  sent, commits = {}, {}
  game:HubClaim(1, { id = 32, kind = "cook", target = CAULDRON }, 12)
  eq(sent[1].msg.ok, false, "second claim denied")
  -- 2. Personal product (WorldUpgradeFamiliarPoints -> FamiliarPoints +3) goes to every payer
  local before1, before2 = amount(1, "FamiliarPoints"), amount(2, "FamiliarPoints")
  g.GameState.CookStatus[CAULDRON] = { ItemName = "WorldUpgradeFamiliarPoints", TimeRemaining = 0, H2TPayers = { "A", "B" } }
  sent, commits = {}, {}
  game:HubClaim(1, { id = 33, kind = "cook", target = CAULDRON }, 13)
  eq(sent[1].msg.ok, true, tostring(sent[1].msg.why))
  eq(g.GameState.CookStatus[CAULDRON], nil, "CookStatus cleared")
  eq(amount(1, "FamiliarPoints"), before1 + 3, "collector seat 1 got FamiliarPoints +3")
  eq(amount(2, "FamiliarPoints"), before2 + 3, "other payer seat 2 got FamiliarPoints +3")
  restore()
end)

print(("hub_claim_stock: %d passed, %d failed"):format(passed, failed))
if failed > 0 then os.exit(1) end
