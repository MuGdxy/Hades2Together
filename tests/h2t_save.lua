-- The authority's own save (D083; src/hack/h2t_save.lua) on the installed
-- retail scripts: written at a retail RequestSave, atomic files with digests,
-- a path under Saved Games refused, restored once per authority start with
-- the world and every player's partition equal to the save.
--   luatex --luaonly tests/h2t_save.lua <Content/Scripts> <scratch dir>
local scripts = assert(arg[1], "pass the installed Content/Scripts directory")
local dir = assert(arg[2], "pass a scratch directory")
local g = dofile("tests/lib/stock_world.lua")(scripts)
local function noop() end
for _, name in ipairs({ "ResourceGainPresentation", "ResourceSpendPresentation", "PlayVoiceLines", "CheckQuestStatus" }) do g[name] = noop end
local config = { h2tSaveDir = dir, h2tSaveEnabled = true, h2tSaveRestore = true }
local env = setmetatable({ config = config, rom = { game = g, log = { warning = error, info = noop } } }, { __index = _G })
local modules = {}
function env.import(path)
  if not modules[path] then modules[path] = assert(loadfile("src/" .. path, "t", env))() end
  return modules[path]
end
local Ctx = env.import("hack/seat_context.lua")
local Hooks = env.import("hack/hooks.lua")
local Personal = env.import("hack/seat_personal.lua")
local Session = env.import("protocol/session.lua")
local Save = env.import("hack/h2t_save.lua")

local passed, failed = 0, 0
local function eq(a, b, what) if a ~= b then error(("%s: expected %s, got %s"):format(what, tostring(b), tostring(a)), 2) end end
local function check(name, fn)
  local ok, err = xpcall(fn, debug.traceback)
  if ok then passed = passed + 1; print("ok   " .. name) else failed = failed + 1; print("FAIL " .. name .. "\n" .. tostring(err)) end
end

local heroes = {}
local function boot()
  g.GameState = {}
  g.GameStateInit()
  g.CurrentRun = {}
  g.RunStateInit()
  g.MapStateInit()
  g.SessionMapStateInit()
  for seat = 1, 2 do
    heroes[seat] = g.CreateNewHero(nil, { WeaponName = g.HeroData.DefaultWeapon })
    heroes[seat].ObjectId = 40000 + seat
    Ctx.scoped(Ctx.new(), g.CurrentRun, heroes[seat], g.UpdateHeroTraitDictionary)
  end
  g.CurrentRun.Hero = heroes[1]
  g.CurrentRun.CurrentRoom = { Name = "F_Combat01", Encounter = {} }
  -- an authority process: a Game with a seat context
  local s = Ctx.new()
  local reg = Hooks.new()
  assert(Ctx.setMode(s, g, "on", reg))
  local game = setmetatable({ session = Session.new("serve") }, { __index = Save.methods })
  function game:SeatContext() return s end
  function game:Hooks() return reg end
  function game.refresh()
    game:H2TSaveRestoreOnce()
    Ctx.refresh(s, g, 1, { [2] = heroes[2] }, { [1] = true, [2] = true }, { [1] = "Alice", [2] = "Bob" })
  end
  return game, s, reg
end

local game, s, reg = boot()
game.refresh()
local P = s.personal
local function as(seat, f, ...) return Ctx.scoped(s, g.CurrentRun, heroes[seat], f, ...) end

check("no save yet: the first start restores nothing and never jumps to Hub_PreRun", function()
  eq(game.h2tRestore.result, "none", "restore")
  eq(game.h2tRestore.mapLoadTriggered, nil, "no forced LoadMap on brand-new save")
  eq(game.h2tRestore.targetMap, nil, "no forced Hub_PreRun targetMap")
end)

local saved
check("a retail RequestSave writes the save (world, players by identity, night) with digests", function()
  as(1, g.AddResource, "MetaCurrency", 11, "Test")
  as(2, g.AddResource, "MetaCurrency", 22, "Test")
  as(2, function() g.GameState.PrimaryWeaponName = "WeaponAxe" end)
  g.GameState.WorldUpgradesViewed.WorldUpgradeToolsShop = true
  g.GameState.WorldUpgradesAdded.WorldUpgradeToolsShop = true
  g.GameState.WorldUpgrades.WorldUpgradeToolsShop = true
  -- retail's autosave moment, with the authority's hook (as Game:PerseatHooks registers it)
  local retailSaves = 0
  local retail = g.RequestSave
  g.RequestSave = function(...) return game:H2TAutoSave(function() retailSaves = retailSaves + 1 end, ...) end
  g.RequestSave({ StartNextMap = "F_Combat02" })
  g.RequestSave = retail
  eq(retailSaves, 1, "retail's own request still runs")
  eq(game.h2tSaveError, nil, "no error")
  saved = game.h2tSave
  eq(saved.seq, 1, "seq"); eq(saved.map, "F_Combat02", "map")
  local now = game:H2TSaveDigests()
  eq(saved.world, now.world, "saved world digest = the live one")
  eq(saved.live.world, saved.world, "the live-view digest at the save moment = the file's")
  eq(saved.live.players.Bob, saved.digests.players.Bob, "and Bob's")
  eq(saved.digests.players.Alice, now.players.Alice, "Alice")
  eq(saved.digests.players.Bob, now.players.Bob, "Bob")
  eq(g.GameState[Personal.SAVE_KEY], nil, "no namespace left in the live state")
  local f = io.open(dir .. "\\h2tsave.cur", "rb"); assert(f, "file written"); f:close()
  eq(io.open(dir .. "\\h2tsave.tmp", "rb"), nil, "no temporary file left")
  -- a second save keeps the first as .prev
  assert(game:H2TSave("F_Combat02"))
  local p = io.open(dir .. "\\h2tsave.prev", "rb"); assert(p, "previous kept"); p:close()
end)

check("off unless the config turns it on: a harness's own config writes and reads nothing", function()
  local before = game.h2tSave and game.h2tSave.seq
  config.h2tSaveEnabled, config.h2tSaveRestore = nil, nil
  local retail = g.RequestSave
  g.RequestSave = function(...) return game:H2TAutoSave(function() end, ...) end
  g.RequestSave({ StartNextMap = "F_Combat02" })
  g.RequestSave = retail
  eq(game.h2tSave and game.h2tSave.seq, before, "no save written")
  local probe = setmetatable({ session = Session.new("serve") }, { __index = Save.methods })
  function probe:SeatContext() return s end
  probe:H2TSaveRestoreOnce()
  eq(probe.h2tRestore, nil, "no restore attempted")
  config.h2tSaveEnabled, config.h2tSaveRestore = true, true
end)

check("a seat nobody has named plays as a placeholder that is not saved or copied from", function()
  -- seat 2 as at an authority start before its player's hello: bound, unnamed
  -- (a named seat stays named, Personal.bind)
  as(1, function() end)
  P.seatId[2] = nil
  as(2, g.AddResource, "MetaCurrency", 5, "Test")
  as(1, function() end)
  assert(P.players.seat2, "the placeholder plays")
  eq(Personal.isPlaceholder(P, "seat2"), true, "placeholder")
  local r = assert(game:H2TSave("F_Combat02"))
  eq(r.digests.players.seat2, nil, "not saved")
  eq(r.live.players.seat2, nil, "not digested")
  eq(r.digests.players.Alice ~= nil and r.digests.players.Bob ~= nil, true, "the named players are")
  -- the hello names seat 2 Carol: a new player copies a named player, never the placeholder
  Ctx.refresh(s, g, 1, { [2] = heroes[2] }, { [1] = true, [2] = true }, { [1] = "Alice", [2] = "Carol" })
  as(2, function() end)
  eq(P.players.Carol.from, "Alice", "Carol copies Alice")
  eq(Personal.isPlaceholder(P, "Bob"), false, "a named player is not one")
  -- back to Bob in seat 2 for the restart below
  as(1, function() end)
  P.seatId[2] = "Bob"
end)

check("a path under Saved Games is refused", function()
  eq((Save.pathAllowed("C:\\Users\\someone\\Saved Games\\Hades II\\h2tsave.cur")), false, "Saved Games")
  eq((Save.pathAllowed("C:/Users/someone/saved games/x")), false, "any case, any slash")
  eq((Save.pathAllowed(dir .. "\\h2tsave.cur")), true, "the scratch directory")
  local old = config.h2tSaveDir
  config.h2tSaveDir = "C:\\Users\\someone\\Saved Games\\Hades II"
  local r, why = game:H2TSave("F_Combat02")
  config.h2tSaveDir = old
  eq(r, nil, "refused"); assert(why:find("Saved Games", 1, true), why)
end)

check("a restart: the world and every player's partition come back, digests equal", function()
  local want = game:H2TSaveDigests()
  Ctx.detach(s, g); Hooks.uninstall(reg, g)
  -- the new authority process boots a fresh world (/DirectLoad)
  local game2, s2, reg2 = boot()
  game2.refresh()
  eq(game2.h2tRestore.result, "restored", "restored: " .. tostring(game2.h2tRestore.reason))
  eq(game2.h2tRestore.world, game2.h2tRestore.digests.world, "the restored world's digest at once = the save's")
  local got = game2:H2TSaveDigests()
  eq(got.world, want.world, "world digest")
  eq(got.players.Alice, want.players.Alice, "Alice digest")
  eq(got.players.Bob, want.players.Bob, "Bob digest")
  eq(g.GameState.WorldUpgrades.WorldUpgradeToolsShop, true, "world upgrade back")
  eq(Personal.value(s2.personal, g, 2, "GameState", "PrimaryWeaponName"), "WeaponAxe", "Bob's weapon")
  eq(g.GameState[Personal.SAVE_KEY], nil, "namespace removed after the restore")
  -- once per process: a later refresh does not restore again
  game2.h2tRestore.result = "checked"
  game2.refresh()
  eq(game2.h2tRestore.result, "checked", "once")
  print("     " .. game2:H2TSaveLine())
  Ctx.detach(s2, g); Hooks.uninstall(reg2, g)
end)

check("a damaged newest file: the previous one is used", function()
  local f = assert(io.open(dir .. "\\h2tsave.cur", "wb")); f:write("h2t-graph 1\n1 s:kind s:h2tsave\n"); f:close()
  local game3, s3, reg3 = boot()
  game3.refresh()
  eq(game3.h2tRestore.result, "restored", "restored from prev")
  eq(game3.h2tRestore.from, "prev", "from .prev")
  Ctx.detach(s3, g); Hooks.uninstall(reg3, g)
end)

check("a save of the old format (h2t-graph 1, digests in the writer's locale order) is refused as such", function()
  local f = assert(io.open(dir .. "\\h2tsave.prev", "rb")); local text = f:read("*a"); f:close()
  local old = text:gsub("^h2t%-graph 2\n", "h2t-graph 1\n", 1)
  for _, which in ipairs({ "cur", "prev" }) do
    local out = assert(io.open(dir .. "\\h2tsave." .. which, "wb")); out:write(old); out:close()
  end
  local game4, s4, reg4 = boot()
  game4.refresh()
  eq(game4.h2tRestore.result, "none", "nothing restored")
  assert(tostring(game4.h2tRestore.reason):find("cur: old format (h2t-graph 1", 1, true), game4.h2tRestore.reason)
  assert(tostring(game4.h2tRestore.reason):find("prev: old format (h2t-graph 1", 1, true), game4.h2tRestore.reason)
  Ctx.detach(s4, g); Hooks.uninstall(reg4, g)
end)

check("H2TSave records hub, seed, and auto-backfills map when nil", function()
  local gameH, sH, regH = boot()
  gameH:H2TSaveRestoreOnce()
  Ctx.refresh(sH, g, 1, { [2] = heroes[2] }, { [1] = true, [2] = true }, { [1] = "Alice", [2] = "Bob" })
  g.NextSeeds = { [1] = 987654 }
  -- 1. Dungeon room backfill when map is nil
  g.CurrentHubRoom = nil
  g.CurrentRun.CurrentRoom = { Name = "F_Combat03", Encounter = {} }
  local rDungeon = assert(gameH:H2TSave())
  eq(rDungeon.map, "F_Combat03", "dungeon map auto-backfilled")
  local docDungeon = assert(gameH:H2TSaveRead())
  eq(docDungeon.map, "F_Combat03", "saved doc map")
  eq(docDungeon.seed, 987654, "saved doc seed")
  eq(docDungeon.hub, nil, "no hub outside Crossroads")

  -- 2. Crossroads hub backfill + hub session fields
  g.CurrentHubRoom = g.HubRoomData.Hub_Main
  g.PreviousDeathAreaRoom = g.HubRoomData.Hub_PreRun
  local rHub = assert(gameH:H2TSave())
  eq(rHub.map, "Hub_Main", "hub map auto-backfilled")
  local docHub = assert(gameH:H2TSaveRead())
  eq(docHub.map, "Hub_Main", "saved hub map")
  eq(docHub.hub.current, "Hub_Main", "saved hub.current")
  eq(docHub.hub.previous, "Hub_PreRun", "saved hub.previous")
  g.CurrentHubRoom, g.PreviousDeathAreaRoom = nil, nil
  Ctx.detach(sH, g); Hooks.uninstall(regH, g)
end)

check("H2TSaveRestoreOnce without LoadMap/thread restores GameState cleanly with mapLoadTriggered=false", function()
  local gameS, sS, regS = boot()
  Ctx.refresh(sS, g, 1, { [2] = heroes[2] }, { [1] = true, [2] = true }, { [1] = "Alice", [2] = "Bob" })
  g.GameState.WorldUpgrades.WorldUpgradeToolsShop = true
  g.CurrentRun.CurrentRoom = { Name = "F_Combat02", Encounter = {} }
  assert(gameS:H2TSave("F_Combat02"))
  Ctx.detach(sS, g); Hooks.uninstall(regS, g)

  local savedLoadMap, savedThread = g.LoadMap, g.thread
  g.LoadMap = nil
  local gameNoLoad, sNoLoad, regNoLoad = boot()
  gameNoLoad.refresh()
  eq(gameNoLoad.h2tRestore.result, "restored", "restored without LoadMap")
  eq(gameNoLoad.h2tRestore.targetMap, "F_Combat02", "targetMap recorded")
  eq(gameNoLoad.h2tRestore.mapLoadTriggered, false, "mapLoadTriggered=false without LoadMap")
  eq(g.GameState.WorldUpgrades.WorldUpgradeToolsShop, true, "GameState restored without LoadMap")
  g.LoadMap, g.thread = savedLoadMap, savedThread
  Ctx.detach(sNoLoad, g); Hooks.uninstall(regNoLoad, g)
end)

check("H2TSaveRestoreOnce restores full dungeon run + map + seed via OnPreThingCreation and LoadMap", function()
  local gameD, sD, regD = boot()
  Ctx.refresh(sD, g, 1, { [2] = heroes[2] }, { [1] = true, [2] = true }, { [1] = "Alice", [2] = "Bob" })
  g.GameState.WorldUpgrades.WorldUpgradeToolsShop = true
  g.NextSeeds = { [1] = 424242 }
  g.CurrentHubRoom, g.PreviousDeathAreaRoom = nil, nil
  g.CurrentRun.CurrentRoom = { Name = "F_Combat02", Encounter = { Name = "GeneratedF" } }
  g.CurrentRun.RoomHistory = { { Name = "F_Combat01" } }
  assert(gameD:H2TSave("F_Combat02"))
  local savedRunId = g.CurrentRun.H2TRunId
  assert(type(savedRunId) == "string" and savedRunId ~= "", "H2TSave assigned H2TRunId")
  Ctx.detach(sD, g); Hooks.uninstall(regD, g)

  -- Fresh authority boot on F_Reprieve01 with stale SessionState flags and input blocks
  local savedLoadInternal = g.LoadMapInternal
  local savedRemoveInputBlock = g.RemoveInputBlock
  local savedSetConfig = g.SetConfigOption
  local savedGetConfig = g.GetConfigOptionValue
  local loadedMaps, removedAllInputBlocks = {}, 0
  g.GetConfigOptionValue = function(args)
    if args and args.Name == "X" then return 1920 elseif args and args.Name == "Y" then return 1080 end
    return savedGetConfig(args)
  end
  g.RemoveInputBlock = function(args)
    if type(args) == "table" and args.All then removedAllInputBlocks = removedAllInputBlocks + 1 end
  end
  g.SetConfigOption = noop
  g.LoadMapInternal = function(args)
    loadedMaps[#loadedMaps + 1] = args.Name
    for _, fn in ipairs(g.Handlers.OnPreThingCreation or {}) do
      fn({ name = args.Name })
    end
  end

  local gameR, sR, regR = boot()
  g.CurrentRun.CurrentRoom = { Name = "F_Reprieve01", Encounter = {} }
  g.SessionState.InFlashback = true
  g.SessionState.InDreamSequence = true
  g.NextSeeds = { [1] = 111111 }
  function gameR:Hooks() return regR end
  gameR.refresh()

  eq(gameR.h2tRestore.result, "restored", "dungeon restored")
  eq(gameR.h2tRestore.targetMap, "F_Combat02", "targetMap")
  eq(gameR.h2tRestore.mapLoadTriggered, true, "mapLoadTriggered=true")
  eq(gameR.h2tRestore.mapApplied, true, "mapApplied=true")
  eq(#loadedMaps, 1, "LoadMap called once")
  eq(loadedMaps[1], "F_Combat02", "loaded saved dungeon map")
  eq(g.CurrentRun.CurrentRoom.Name, "F_Combat02", "CurrentRun restored at OnPreThingCreation")
  eq(g.CurrentRun.H2TRunId, savedRunId, "saved run id restored")
  eq(#g.CurrentRun.RoomHistory, 1, "saved RoomHistory restored")
  eq(g.NextSeeds[1], 424242, "saved seed restored")
  eq(g.SessionState.InFlashback, nil, "InFlashback cleared")
  eq(g.SessionState.InDreamSequence, nil, "InDreamSequence cleared")
  assert(removedAllInputBlocks >= 1, "RemoveInputBlock({ All = true }) called")
  eq(gameR.h2tPendingRestore, nil, "one-shot pending restore cleared")

  g.LoadMapInternal = savedLoadInternal
  g.RemoveInputBlock = savedRemoveInputBlock
  g.SetConfigOption = savedSetConfig
  g.GetConfigOptionValue = savedGetConfig
  Ctx.detach(sR, g); Hooks.uninstall(regR, g)
end)

check("H2TSaveRestoreOnce restores Hub_Main + CurrentHubRoom + PreviousDeathAreaRoom via OnPreThingCreation", function()
  local gameH, sH, regH = boot()
  Ctx.refresh(sH, g, 1, { [2] = heroes[2] }, { [1] = true, [2] = true }, { [1] = "Alice", [2] = "Bob" })
  Ctx.scoped(sH, g.CurrentRun, heroes[1], function() end)
  Ctx.scoped(sH, g.CurrentRun, heroes[2], function() end)
  g.CurrentHubRoom = g.HubRoomData.Hub_Main
  g.PreviousDeathAreaRoom = g.HubRoomData.Hub_PreRun
  g.CurrentRun.Hero.IsDead = true
  g.NextSeeds = { [1] = 777888 }
  assert(gameH:H2TSave())
  Ctx.detach(sH, g); Hooks.uninstall(regH, g)

  local savedLoadInternal = g.LoadMapInternal
  local savedGetConfig = g.GetConfigOptionValue
  local loadedMaps = {}
  g.GetConfigOptionValue = function(args)
    if args and args.Name == "X" then return 1920 elseif args and args.Name == "Y" then return 1080 end
    return savedGetConfig(args)
  end
  g.LoadMapInternal = function(args)
    loadedMaps[#loadedMaps + 1] = args.Name
    for _, fn in ipairs(g.Handlers.OnPreThingCreation or {}) do
      fn({ name = args.Name })
    end
  end

  local gameHR, sHR, regHR = boot()
  g.CurrentHubRoom, g.PreviousDeathAreaRoom = nil, nil
  g.CurrentRun.CurrentRoom = { Name = "F_Reprieve01", Encounter = {} }
  function gameHR:Hooks() return regHR end
  gameHR.refresh()

  eq(gameHR.h2tRestore.result, "restored", "hub restored")
  eq(gameHR.h2tRestore.targetMap, "Hub_Main", "targetMap=Hub_Main")
  eq(gameHR.h2tRestore.mapLoadTriggered, true, "mapLoadTriggered=true for hub")
  eq(gameHR.h2tRestore.mapApplied, true, "mapApplied=true for hub")
  eq(#loadedMaps, 1, "LoadMap called once for Hub_Main")
  eq(loadedMaps[1], "Hub_Main", "loaded Hub_Main")
  eq(g.CurrentHubRoom, g.HubRoomData.Hub_Main, "CurrentHubRoom restored")
  eq(g.PreviousDeathAreaRoom, g.HubRoomData.Hub_PreRun, "PreviousDeathAreaRoom restored")
  eq(g.CurrentRun.Hero.IsDead, true, "Hero.IsDead kept true for hub OnPreThingCreation")
  eq(g.NextSeeds[1], 777888, "hub seed restored")

  -- Refuses Saved Games path check remains intact
  eq((Save.pathAllowed("C:\\Users\\someone\\Saved Games\\Hades II\\h2tsave.cur")), false, "Saved Games still refused")

  -- Web statusSnapshot exposes h2tSave.lastMap and h2tSave.players
  local Web = env.import("authority/web.lua")
  local snap = Web.statusSnapshot({ game = gameHR, clock = function() return 100 end, port = function() return 27781 end }, 100)
  eq(snap.h2tSave.lastMap, "Hub_Main", "web h2tSave.lastMap")
  eq(#snap.h2tSave.players, 2, "web h2tSave.players count")
  eq(snap.h2tSave.players[1], "Alice", "web h2tSave.players[1]")
  eq(snap.h2tSave.players[2], "Bob", "web h2tSave.players[2]")

  g.LoadMapInternal = savedLoadInternal
  g.GetConfigOptionValue = savedGetConfig
  g.CurrentHubRoom, g.PreviousDeathAreaRoom = nil, nil
  Ctx.detach(sHR, g); Hooks.uninstall(regHR, g)
end)

check("StartOver -> StartNewRun -> RequestSave without refresh preserves fresh Hero.Traits and restores cleanly", function()
  local gameSO, sSO, regSO = boot()
  g.CurrentHubRoom = g.HubRoomData.Hub_PreRun
  g.PreviousDeathAreaRoom = g.HubRoomData.Hub_Main
  g.CurrentRun.CurrentRoom = { Name = "Hub_PreRun", Encounter = {} }
  Ctx.refresh(sSO, g, 1, { [2] = heroes[2] }, { [1] = true, [2] = true }, { [1] = "Alice", [2] = "Bob" })

  Ctx.scoped(sSO, g.CurrentRun, heroes[1], function() end)
  Ctx.scoped(sSO, g.CurrentRun, heroes[2], function() end)
  Ctx.scoped(sSO, g.CurrentRun, heroes[1], g.AddResource, "MetaCurrency", 11, "Test")
  Ctx.scoped(sSO, g.CurrentRun, heroes[2], g.AddResource, "MetaCurrency", 22, "Test")

  -- Exact retail DeathLoopLogic.StartOver sequence (EndRun -> StartNewRun -> RequestSave)
  -- in a single step WITHOUT calling SeatContext.refresh in between.
  local oldRun = g.CurrentRun
  local oldHero = sSO.stock
  assert(oldHero == heroes[1], "s.stock starts as old run hero")
  g.EndRun(oldRun)
  g.CurrentHubRoom, g.PreviousDeathAreaRoom = nil, nil
  eq(oldHero.Traits, nil, "EndRun -> StripRunHistoryForSave wipes PrevRun.Hero.Traits")
  eq(oldHero.TraitDictionary, nil, "EndRun -> StripRunHistoryForSave wipes PrevRun.Hero.TraitDictionary")

  g.CurrentRun = {}
  g.RunStateInit()
  local newHero = g.CreateNewHero(oldRun, { WeaponName = g.HeroData.DefaultWeapon })
  newHero.ObjectId = 40011
  Ctx.scoped(Ctx.new(), g.CurrentRun, newHero, g.UpdateHeroTraitDictionary)
  g.CurrentRun.Hero = newHero
  g.CurrentRun.CurrentRoom = { Name = "F_Opening01", Encounter = {} }
  assert(newHero ~= oldHero, "StartNewRun builds a fresh Hero distinct from stripped oldHero")
  eq(type(newHero.Traits), "table", "fresh Hero.Traits is a table")

  local retailSaves = 0
  local savedRequestSave = g.RequestSave
  g.RequestSave = function(...) return gameSO:H2TAutoSave(function() retailSaves = retailSaves + 1 end, ...) end
  g.RequestSave({ StartNextMap = "F_Opening01" })
  g.RequestSave = savedRequestSave

  eq(retailSaves, 1, "retail RequestSave still ran")
  eq(gameSO.h2tSaveError, nil, "no h2tSaveError")
  local want = gameSO:H2TSaveDigests()

  local doc = assert(gameSO:H2TSaveRead())
  eq(doc.map, "F_Opening01", "saved map is F_Opening01")
  assert(type(doc.run) == "table" and type(doc.run.Hero) == "table", "decoded doc.run.Hero present")
  eq(type(doc.run.Hero.Traits), "table", "decoded doc.run.Hero.Traits must be a table")
  assert(doc.run.Hero ~= doc.gameState.RunHistory[#doc.gameState.RunHistory].Hero,
    "decoded doc.run.Hero must not alias stripped PrevRun.Hero")
  eq(doc.gameState.RunHistory[#doc.gameState.RunHistory].Hero.Traits, nil,
    "PrevRun.Hero remains stripped in saved RunHistory")
  Ctx.detach(sSO, g); Hooks.uninstall(regSO, g)

  -- Fresh authority process restoring the F_Opening01 save via H2TSaveRestoreOnce + H2TSaveApplyPending + DoPatches
  local savedLoadInternal = g.LoadMapInternal
  local savedRemoveInputBlock = g.RemoveInputBlock
  local savedSetConfig = g.SetConfigOption
  local savedGetConfig = g.GetConfigOptionValue
  local savedDoPatches = g.DoPatches
  local loadedMaps, doPatchesCount = {}, 0
  g.GetConfigOptionValue = function(args)
    if args and args.Name == "X" then return 1920 elseif args and args.Name == "Y" then return 1080 end
    return savedGetConfig(args)
  end
  g.RemoveInputBlock = noop
  g.SetConfigOption = noop
  g.DoPatches = function(...)
    doPatchesCount = doPatchesCount + 1
    return savedDoPatches(...)
  end
  g.LoadMapInternal = function(args)
    loadedMaps[#loadedMaps + 1] = args.Name
    for _, fn in ipairs(g.Handlers.OnPreThingCreation or {}) do
      fn({ name = args.Name })
    end
  end

  local gameR, sR, regR = boot()
  g.CurrentHubRoom = g.HubRoomData.Hub_PreRun
  g.CurrentRun.CurrentRoom = { Name = "Hub_PreRun", Encounter = {} }
  function gameR:Hooks() return regR end
  gameR.refresh()

  eq(gameR.h2tRestore.result, "restored", "F_Opening01 restored")
  eq(gameR.h2tRestore.targetMap, "F_Opening01", "targetMap=F_Opening01")
  eq(gameR.h2tRestore.mapLoadTriggered, true, "mapLoadTriggered=true")
  eq(gameR.h2tRestore.mapApplied, true, "mapApplied=true")
  eq(#loadedMaps, 1, "LoadMap called once")
  eq(loadedMaps[1], "F_Opening01", "loaded F_Opening01")
  eq(doPatchesCount, 1, "retail DoPatches() ran during OnPreThingCreation after H2TSaveApplyPending")
  eq(type(g.CurrentRun.Hero.Traits), "table", "restored Hero.Traits is a table")
  eq(g.TableLength(g.CurrentRun.Hero.Traits), #g.CurrentRun.Hero.Traits, "PatchLogic TableLength(Traits) check passes")
  eq(Personal.value(sR.personal, g, 1, "GameState", "Resources").MetaCurrency, 11, "Alice MetaCurrency preserved")
  eq(Personal.value(sR.personal, g, 2, "GameState", "Resources").MetaCurrency, 22, "Bob MetaCurrency preserved")
  local got = gameR:H2TSaveDigests()
  eq(gameR.h2tRestore.world, want.world, "restored world digest matches")
  eq(gameR.h2tRestore.digests.world, want.world, "saved world digest matches")
  eq(got.players.Alice, want.players.Alice, "restored Alice digest matches")
  eq(got.players.Bob, want.players.Bob, "restored Bob digest matches")

  g.LoadMapInternal = savedLoadInternal
  g.RemoveInputBlock = savedRemoveInputBlock
  g.SetConfigOption = savedSetConfig
  g.GetConfigOptionValue = savedGetConfig
  g.DoPatches = savedDoPatches
  g.CurrentHubRoom, g.PreviousDeathAreaRoom = nil, nil
  Ctx.detach(sR, g); Hooks.uninstall(regR, g)
end)

check("StartNewGame hook translates HubRoomData maps to nil + Hero.IsDead and passes RoomData maps through", function()
  local gameN, sN, regN = boot()
  Hooks.sync(regN, g, "h2tSave", gameN:H2TSaveHooks())
  local savedStartNewGame = g.StartNewGame
  local calls = {}
  g.StartNewGame = function(mapName)
    calls[#calls + 1] = mapName == nil and "<nil>" or mapName
    g.GameState = { fresh = true }
    g.CurrentRun = { Hero = { ObjectId = 40001 } }
  end
  Hooks.ensure(regN, g, true)

  g.StartNewGame("Hub_PreRun")
  eq(calls[1], "<nil>", "Hub_PreRun translates to nil")
  eq(g.CurrentRun.Hero.IsDead, true, "Hub_PreRun sets Hero.IsDead = true")

  g.StartNewGame("Hub_Main")
  eq(calls[2], "<nil>", "Hub_Main translates to nil")
  eq(g.CurrentRun.Hero.IsDead, true, "Hub_Main sets Hero.IsDead = true")

  g.StartNewGame("F_Opening01")
  eq(calls[3], "F_Opening01", "F_Opening01 passes through unchanged")
  eq(g.CurrentRun.Hero.IsDead, nil, "F_Opening01 leaves Hero.IsDead unset")

  Hooks.uninstall(regN, g)
  g.StartNewGame = savedStartNewGame
  Ctx.detach(sN, g)
end)

check("cold-boot RandomInit restores matching dungeon & hub saves directly with 0 LoadMap calls and mismatched map falls back to 1 LoadMap", function()
  -- 1. Create a dungeon save on F_Combat02 with Alice + Bob resources
  local gameS, sS, regS = boot()
  Ctx.refresh(sS, g, 1, { [2] = heroes[2] }, { [1] = true, [2] = true }, { [1] = "Alice", [2] = "Bob" })
  Ctx.scoped(sS, g.CurrentRun, heroes[1], function() end)
  Ctx.scoped(sS, g.CurrentRun, heroes[2], function() end)
  Ctx.scoped(sS, g.CurrentRun, heroes[1], g.AddResource, "MetaCurrency", 33, "Test")
  Ctx.scoped(sS, g.CurrentRun, heroes[2], g.AddResource, "MetaCurrency", 44, "Test")
  g.CurrentHubRoom, g.PreviousDeathAreaRoom = nil, nil
  g.CurrentRun.CurrentRoom = { Name = "F_Combat02", Encounter = { Name = "GeneratedF" } }
  g.CurrentRun.RoomHistory = { { Name = "F_Combat01" } }
  assert(gameS:H2TSave("F_Combat02"))
  local want = gameS:H2TSaveDigests()
  Ctx.detach(sS, g); Hooks.uninstall(regS, g)

  -- 2. Cold boot matching bootMap == "F_Combat02": direct restore inside RandomInit (0 LoadMap calls)
  local savedRandomInit = g.RandomInit
  local savedGetMapName = g.GetMapName
  local savedLoadMap = g.LoadMap
  local loadMapCalls = 0
  g.RandomInit = function() end
  g.GetMapName = function() return "F_Combat02" end
  g.LoadMap = function() loadMapCalls = loadMapCalls + 1 end
  g.GameState = nil
  g.CurrentRun = nil
  g.CurrentHubRoom, g.PreviousDeathAreaRoom = nil, nil

  local sCold = Ctx.new()
  local regCold = Hooks.new()
  local gameCold = setmetatable({ session = Session.new("serve") }, { __index = Save.methods })
  function gameCold:SeatContext() return sCold end
  function gameCold:Hooks() return regCold end
  Hooks.sync(regCold, g, "h2tSave", gameCold:H2TSaveHooks())

  -- OnPreThingCreation calls RandomInit() before GameState exists
  g.RandomInit()
  eq(loadMapCalls, 0, "matching cold boot must trigger 0 LoadMap calls")
  eq(gameCold.h2tRestore and gameCold.h2tRestore.result, "restored", "cold boot restored directly")
  eq(gameCold.h2tRestore.mapLoadTriggered, false, "mapLoadTriggered=false on direct cold boot")
  eq(gameCold.h2tRestore.mapApplied, true, "mapApplied=true on direct cold boot")
  eq(gameCold.h2tPendingRestore, nil, "pending restore consumed immediately")
  assert(type(g.GameState) == "table" and type(g.CurrentRun) == "table", "GameState and CurrentRun populated")
  eq(g.CurrentRun.CurrentRoom.Name, "F_Combat02", "restored F_Combat02 room directly")
  eq(sCold.personal.attached, true, "Personal.attach ran before SeatContext refresh")
  eq(sCold.personal.players.Alice.GameState.Resources.MetaCurrency, 33, "Alice MetaCurrency imported before SeatContext refresh")
  eq(sCold.personal.players.Bob.GameState.Resources.MetaCurrency, 44, "Bob MetaCurrency imported before SeatContext refresh")

  -- Later SeatContext refresh + H2TSaveRestoreOnce is an idempotent no-op
  gameCold:H2TSaveRestoreOnce()
  assert(Ctx.setMode(sCold, g, "on", regCold))
  Ctx.refresh(sCold, g, 1, { [2] = heroes[2] }, { [1] = true, [2] = true }, { [1] = "Alice", [2] = "Bob" })
  eq(Personal.value(sCold.personal, g, 1, "GameState", "Resources").MetaCurrency, 33, "Alice MetaCurrency preserved after SeatContext refresh")
  eq(Personal.value(sCold.personal, g, 2, "GameState", "Resources").MetaCurrency, 44, "Bob MetaCurrency preserved after SeatContext refresh")
  local got = gameCold:H2TSaveDigests()
  eq(got.world, want.world, "cold-boot world digest matches after refresh")
  eq(got.players.Alice, want.players.Alice, "cold-boot Alice digest matches after refresh")
  eq(got.players.Bob, want.players.Bob, "cold-boot Bob digest matches after refresh")
  Ctx.detach(sCold, g); Hooks.uninstall(regCold, g)

  -- 2b. Cold boot matching via H2T_BOOT_MAP env var when GetMapName is absent
  local savedOs = env.os
  env.os = setmetatable({
    getenv = function(k)
      if k == "H2T_BOOT_MAP" then return "F_Combat02" end
      return savedOs.getenv(k)
    end,
  }, { __index = savedOs })
  g.GetMapName = nil
  g.GameState, g.CurrentRun = nil, nil
  local sEnv = Ctx.new()
  local regEnv = Hooks.new()
  local gameEnv = setmetatable({ session = Session.new("serve") }, { __index = Save.methods })
  function gameEnv:SeatContext() return sEnv end
  function gameEnv:Hooks() return regEnv end
  Hooks.sync(regEnv, g, "h2tSave", gameEnv:H2TSaveHooks())
  g.RandomInit()
  eq(loadMapCalls, 0, "H2T_BOOT_MAP matching cold boot triggers 0 LoadMap calls")
  eq(gameEnv.h2tRestore and gameEnv.h2tRestore.result, "restored", "H2T_BOOT_MAP cold boot restored directly")
  eq(gameEnv.h2tRestore.mapLoadTriggered, false, "H2T_BOOT_MAP mapLoadTriggered=false")
  eq(gameEnv.h2tRestore.mapApplied, true, "H2T_BOOT_MAP mapApplied=true")
  Hooks.uninstall(regEnv, g)
  env.os = savedOs

  -- 3. Cold boot mismatch (GetMapName() == "F_Opening01" while doc.map == "F_Combat02"):
  -- RandomInit skips direct restore; H2TSaveRestoreOnce falls back to single LoadMap.
  g.GetMapName = function() return "F_Opening01" end
  g.LoadMap = savedLoadMap
  g.GameState = nil
  g.CurrentRun = nil
  local sMis = Ctx.new()
  local regMis = Hooks.new()
  local gameMis = setmetatable({ session = Session.new("serve") }, { __index = Save.methods })
  function gameMis:SeatContext() return sMis end
  function gameMis:Hooks() return regMis end
  Hooks.sync(regMis, g, "h2tSave", gameMis:H2TSaveHooks())

  g.RandomInit()
  eq(g.GameState, nil, "mismatched cold boot leaves GameState nil for StartNewGame")
  eq(gameMis.h2tRestore, nil, "mismatched cold boot defers restore to H2TSaveRestoreOnce")
  eq(gameMis.h2tRestoreChecked, nil, "h2tRestoreChecked stays nil on mismatch")

  -- Simulate StartNewGame("F_Opening01") then H2TSaveRestoreOnce()
  local savedLoadInternal = g.LoadMapInternal
  local savedGetConfig = g.GetConfigOptionValue
  local loadedMaps = {}
  g.GetConfigOptionValue = function(args)
    if args and args.Name == "X" then return 1920 elseif args and args.Name == "Y" then return 1080 end
    return savedGetConfig(args)
  end
  g.LoadMapInternal = function(args)
    loadedMaps[#loadedMaps + 1] = args.Name
    g.RandomInit()
  end
  g.GameState = {}; g.GameStateInit()
  g.CurrentRun = {}; g.RunStateInit()
  g.CurrentRun.Hero = heroes[1]
  g.CurrentRun.CurrentRoom = { Name = "F_Opening01", Encounter = {} }
  assert(Ctx.setMode(sMis, g, "on", regMis))
  gameMis:H2TSaveRestoreOnce()
  eq(gameMis.h2tRestore.result, "restored", "mismatch fallback restored")
  eq(gameMis.h2tRestore.mapLoadTriggered, true, "mismatch fallback triggered LoadMap")
  eq(gameMis.h2tRestore.mapApplied, true, "mismatch fallback applied in RandomInit")
  eq(#loadedMaps, 1, "mismatch fallback called LoadMap once")
  eq(loadedMaps[1], "F_Combat02", "mismatch fallback loaded doc.map")
  Ctx.detach(sMis, g); Hooks.uninstall(regMis, g)

  -- 4. Cold boot matching Hub_PreRun save directly inside RandomInit
  local gameHS, sHS, regHS = boot()
  Ctx.refresh(sHS, g, 1, { [2] = heroes[2] }, { [1] = true, [2] = true }, { [1] = "Alice", [2] = "Bob" })
  g.CurrentHubRoom = g.HubRoomData.Hub_PreRun
  g.PreviousDeathAreaRoom = g.HubRoomData.Hub_Main
  g.CurrentRun.Hero.IsDead = true
  assert(gameHS:H2TSave())
  Ctx.detach(sHS, g); Hooks.uninstall(regHS, g)

  local hubLoadCalls = 0
  g.GetMapName = function() return "Hub_PreRun" end
  g.LoadMap = function() hubLoadCalls = hubLoadCalls + 1 end
  g.GameState, g.CurrentRun, g.CurrentHubRoom, g.PreviousDeathAreaRoom = nil, nil, nil, nil

  local sHubCold = Ctx.new()
  local regHubCold = Hooks.new()
  local gameHubCold = setmetatable({ session = Session.new("serve") }, { __index = Save.methods })
  function gameHubCold:SeatContext() return sHubCold end
  function gameHubCold:Hooks() return regHubCold end
  Hooks.sync(regHubCold, g, "h2tSave", gameHubCold:H2TSaveHooks())

  g.RandomInit()
  eq(hubLoadCalls, 0, "Hub_PreRun cold boot triggers 0 LoadMap calls")
  eq(gameHubCold.h2tRestore.result, "restored", "Hub_PreRun restored directly")
  eq(gameHubCold.h2tRestore.mapLoadTriggered, false, "Hub_PreRun mapLoadTriggered=false")
  eq(gameHubCold.h2tRestore.mapApplied, true, "Hub_PreRun mapApplied=true")
  eq(g.CurrentHubRoom, g.HubRoomData.Hub_PreRun, "CurrentHubRoom restored to Hub_PreRun")
  eq(g.PreviousDeathAreaRoom, g.HubRoomData.Hub_Main, "PreviousDeathAreaRoom restored to Hub_Main")
  eq(g.CurrentRun.Hero.IsDead, true, "Hub_PreRun keeps Hero.IsDead = true")

  Hooks.uninstall(regHubCold, g)
  g.RandomInit = savedRandomInit
  g.GetMapName = savedGetMapName
  g.LoadMap = savedLoadMap
  g.LoadMapInternal = savedLoadInternal
  g.GetConfigOptionValue = savedGetConfig
  g.CurrentHubRoom, g.PreviousDeathAreaRoom = nil, nil
end)

print(("h2t_save: %d passed, %d failed"):format(passed, failed))
os.exit(failed == 0 and 0 or 1)
