-- Guest stock UI (guestui): protocol validation, authority run-clear state
-- machine & boss bar snapshot reader, all 7 stock guest UI modules (exit vote,
-- boss bar, shared dialogue buttons, boon menu + reconnect recovery + reward
-- presentation, downed notice, per-seat run-clear screen, ImGui gated on H2M
-- GUI), D037 same-function clicks, D065 window localization, and D040 zero
-- persistence/platform invariant under the real guest gate.
--   texlua tests/guest_ui.lua [Hades II/Content/Scripts]

local root = (arg and arg[0] or ""):match("^(.*)[/\\]tests[/\\]guest_ui%.lua$") or "."
local scriptsDir = arg and arg[1] or nil

local logs = {}
local env = setmetatable({
  _PLUGIN = { plugins_mod_folder_path = root .. "/src" },
  config = { exitVoteSeconds = 30, runClearSeconds = 30, diagnostics = true },
  rom = {
    log = {
      info = function(t) logs[#logs + 1] = tostring(t) end,
      warning = function(t) logs[#logs + 1] = "W " .. tostring(t) end,
    },
    data = {},
  },
}, { __index = _G })
env._G = env

local modules = {}
function env.import(path)
  if not modules[path] then
    modules[path] = assert(loadfile(root .. "/src/" .. path, "t", env))()
  end
  return modules[path]
end

local Codec = env.import("protocol/codec.lua")
local Messages = env.import("protocol/messages.lua")
local Connection = env.import("client/connection.lua")
local RunClear = env.import("authority/run_clear.lua")
local WorldView = env.import("hack/world_view.lua")
local ExitPrompt = env.import("client/exit_prompt.lua")
local DialogueView = env.import("client/dialogue_view.lua")
local BossBar = env.import("client/boss_bar.lua")
local BoonMenu = env.import("client/boon_menu.lua")
local RunClearView = env.import("client/run_clear_view.lua")
local MockRetailUi = dofile(root .. "/tests/lib/mock_retail_ui.lua")
local DownNotice = env.import("client/down_notice.lua")
local GuestUi = env.import("client/guest_ui.lua")
local View = env.import("client/view.lua")
local Gate = env.import("hack/guest_gate.lua")
local GateStatus = env.import("hack/guest_gate_status.lua")
local Strings = env.import("ui/strings.lua")

local failures, passed = 0, 0
local function test(name, fn)
  local ok, err = xpcall(fn, debug.traceback)
  if ok then
    passed = passed + 1
    print("ok   " .. name)
  else
    failures = failures + 1
    print("FAIL " .. name .. "\n" .. tostring(err))
  end
end

local function eq(actual, expected, label)
  if actual ~= expected then
    error((label or "assert") .. ": expected " .. tostring(expected) .. ", got " .. tostring(actual), 2)
  end
end

local function inLanguage(lang, fn)
  local before = env.GetLanguage
  env.GetLanguage = lang and function() return lang end or nil
  local ok, err = pcall(fn)
  env.GetLanguage = before
  if not ok then error(err, 0) end
end

-- Modeled stock engine surface for guest UI rendering + interactive clicks.
local function mockGame(lang)
  local nextId = 90000
  local alive = {}
  local texts = {}
  local frames = {}
  local sounds = {}
  local shakes = 0
  local colorGradings = {}
  local anims = {}
  local waiters = {}
  local notifyResults = {}

  local g = {
    ScreenCenterX = 960,
    ScreenCenterY = 540,
    ScreenWidth = 1920,
    ScreenHeight = 1080,
    NotifyResultsTable = notifyResults,
    SessionState = {},
    SessionMapState = {},
    GameState = { Flags = {} },
    MapState = { ActiveObstacles = {}, RoomRequiredObjects = {}, EquippedWeapons = {} },
    ActiveEnemies = {},
    ScreenAnchors = { BossHealthTitles = {} },
    EnemyHealthDisplayAnchors = {},
    CombatPresentationDeferredHealthBars = {},
    CurrentRun = {
      Hero = { ObjectId = 40000, Health = 50, MaxHealth = 50, InvulnerableFlags = {} },
      CurrentRoom = { Name = "F_Combat01" },
      RoomHistory = {},
      RoomCreations = {},
      BossHealthBarRecord = {},
    },
    TraitData = {
      ApolloWeaponBoon = { Icon = "Boon_Apollo_27" },
      ApolloSpecialBoon = { Icon = "Boon_Apollo_28" },
      ZeusWeaponBoon = { Icon = "Boon_Zeus_27" },
    },
    LootData = {
      ApolloUpgrade = { Color = { 1, 0.85, 0.3, 1 }, LootColor = { 1, 0.85, 0.3, 1 }, MenuTitle = "UpgradeChoiceMenu_Title" },
    },
    _alive = alive,
    _texts = texts,
    _frames = frames,
    _sounds = sounds,
    _anims = anims,
    _colorGradings = colorGradings,
    _waiters = waiters,
    _sideEffects = { addTrait = 0, recordRunCleared = 0, nonRuntimeCfg = 0, reroll = 0 },
    _nativeCalls = { boonOpen = 0, boonSelect = 0, grantPres = 0, runClearOpen = 0, bossCreate = 0, bossUpdate = 0, bossRemove = 0 },
  }

  g.GetLanguage = function() return lang or "en" end
  g.GetDisplayName = function(args)
    local dict = {
      en = {
        Hecate_Full = "Headmistress Hecate",
        ApolloUpgrade = "Apollo",
        ApolloWeaponBoon = "Nova Strike",
        ApolloSpecialBoon = "Nova Flourish",
        ZeusWeaponBoon = "Heaven Strike",
        ClearMessage_Default = "Night Conquered",
        Choice_A = "Accept",
        Choice_B = "Decline",
        TestLine = "Greetings, Melinoe.",
      },
      ["zh-CN"] = {
        Hecate_Full = "赫卡忒校长",
        ApolloUpgrade = "阿波罗",
        ApolloWeaponBoon = "新星打击",
        ApolloSpecialBoon = "新星特技",
        ZeusWeaponBoon = "天雷打击",
        ClearMessage_Default = "黑夜已征服",
        Choice_A = "接受",
        Choice_B = "拒绝",
        TestLine = "你好，墨利诺厄。",
      },
    }
    local t = dict[g.GetLanguage()] or dict.en
    return t[args and args.Text] or (args and args.Text) or ""
  end

  g.CreateScreenObstacle = function(args)
    nextId = nextId + 1
    alive[nextId] = { Name = args.Name, Animation = args.Animation, Group = args.Group, X = args.X, Y = args.Y }
    return nextId
  end
  g.IdExists = function(args) return args and args.Id and alive[args.Id] ~= nil or false end
  g.Destroy = function(args)
    if not args then return end
    if args.Id then alive[args.Id] = nil; texts[args.Id] = nil end
    if type(args.Ids) == "table" then
      for _, id in ipairs(args.Ids) do alive[id] = nil; texts[id] = nil end
    end
  end
  g.CreateTextBox = function(args)
    if args and args.Id then texts[args.Id] = args end
  end
  g.DestroyTextBox = function(args)
    if args and args.Id then texts[args.Id] = nil end
  end
  g.SetScale = function() end
  g.SetScaleX = function() end
  g.SetScaleY = function() end
  g.SetColor = function() end
  g.SetAlpha = function() end
  g.SetAnimation = function(args)
    if args and args.DestinationId and alive[args.DestinationId] then
      alive[args.DestinationId].Animation = args.Name
    end
  end
  g.SetAnimationFrameTarget = function(args)
    if args and args.DestinationId then
      frames[args.DestinationId] = args.Fraction
      if args.Name == "EnemyHealthBarFillSlowBoss" then
        g._lastFalloffInstant = args.Instant
      end
    end
  end
  g.UseableOn = function(args)
    if args and args.Id and alive[args.Id] then alive[args.Id].useable = true end
  end
  g.PlaySound = function(args) sounds[#sounds + 1] = args and args.Name end
  g.ShakeScreen = function() shakes = shakes + 1 end
  g.AdjustColorGrading = function(args) colorGradings[#colorGradings + 1] = args and args.Name end
  g.CreateAnimation = function(args) anims[#anims + 1] = args and args.Name end
  g.GetLocation = function() return { X = 100, Y = 200 } end
  g.GetIdsByType = function() return {} end
  g.AddTraitToHero = function() g._sideEffects.addTrait = g._sideEffects.addTrait + 1 end
  g.RerollBoonLoot = function() g._sideEffects.reroll = g._sideEffects.reroll + 1 end
  g.RecordRunCleared = function() g._sideEffects.recordRunCleared = g._sideEffects.recordRunCleared + 1 end
  g.OnScreenOpened = function() end
  g.OnScreenCloseStarted = function() end
  g.OnScreenCloseFinished = function() end
  g.AltAspectRatioFramesShow = function() end
  g.AltAspectRatioFramesHide = function() end
  g.ShowCombatUI = function() end
  g.CloseScreen = function(ids) g.Destroy({ Ids = ids }) end
  g.GetNumBossHealthBars = function() return 0 end
  -- Retail CreateBossHealthBar / UpdateHealthBar / RemoveEnemyHealthBar contracts (UILogic.lua / CombatPresentation.lua).
  g.CreateBossHealthBar = function(boss)
    g._nativeCalls.bossCreate = g._nativeCalls.bossCreate + 1
    g._lastBossBars = g.GetNumBossHealthBars()
    local back = g.CreateScreenObstacle({ Name = "BossHealthBarBack", Group = "Combat_UI" })
    local falloff = g.CreateScreenObstacle({ Name = "BossHealthBarFillFalloff", Group = "Combat_UI" })
    local fill = g.CreateScreenObstacle({ Name = "BossHealthBarFill", Group = "Combat_UI" })
    g.CreateTextBox({ Id = back, Text = boss.HealthBarTextId or boss.Name })
    g.ScreenAnchors.BossHealthTitles[boss.ObjectId] = back
    g.EnemyHealthDisplayAnchors[boss.ObjectId .. "back"] = back
    g.EnemyHealthDisplayAnchors[boss.ObjectId .. "falloff"] = falloff
    g.EnemyHealthDisplayAnchors[boss.ObjectId] = fill
    g.SetAnimationFrameTarget({ Name = "EnemyHealthBarFillBoss", Fraction = 1 - boss.Health / boss.MaxHealth, DestinationId = fill, Instant = true })
    g.SetAnimationFrameTarget({ Name = "EnemyHealthBarFillSlowBoss", Fraction = 1 - boss.Health / boss.MaxHealth, DestinationId = falloff })
  end
  g.UpdateHealthBar = function(enemy)
    g._nativeCalls.bossUpdate = g._nativeCalls.bossUpdate + 1
    local frac = enemy.Health / enemy.MaxHealth
    local fill = g.EnemyHealthDisplayAnchors[enemy.ObjectId]
    local falloff = g.EnemyHealthDisplayAnchors[enemy.ObjectId .. "falloff"]
    g.SetAnimationFrameTarget({ Name = "EnemyHealthBarFillBoss", Fraction = 1 - frac, DestinationId = fill, Instant = true })
    g.SetAnimationFrameTarget({ Name = "EnemyHealthBarFillSlowBoss", Fraction = 1 - frac, DestinationId = falloff })
  end
  g.RemoveEnemyHealthBar = function(enemy)
    g._nativeCalls.bossRemove = g._nativeCalls.bossRemove + 1
    local key = enemy.ObjectId
    g.Destroy({ Ids = { g.EnemyHealthDisplayAnchors[key], g.EnemyHealthDisplayAnchors[key .. "back"], g.EnemyHealthDisplayAnchors[key .. "falloff"] } })
    g.EnemyHealthDisplayAnchors[key] = nil
    g.EnemyHealthDisplayAnchors[key .. "back"] = nil
    g.EnemyHealthDisplayAnchors[key .. "falloff"] = nil
  end
  -- Retail OpenUpgradeChoiceMenu / CreateUpgradeChoiceButton / HandleUpgradeChoiceSelection / UpgradeAcquiredPresentation contracts.
  g.CreateUpgradeChoiceButton = function(screen, lootData, itemIndex, itemData)
    local id = g.CreateScreenObstacle({ Name = "BoonSlotBase", Group = "Combat_Menu" })
    g.CreateTextBox({ Id = id, Text = itemData.ItemName })
    local btn = { Id = id, Index = itemIndex, Data = { Name = itemData.ItemName, Rarity = itemData.Rarity }, UpgradeName = itemData.ItemName, LootData = lootData }
    screen.Components["PurchaseButton" .. itemIndex] = btn
    return btn
  end
  g.HandleUpgradeChoiceSelection = function(screen, button)
    g._nativeCalls.boonSelect = g._nativeCalls.boonSelect + 1
    g.AddTraitToHero({ TraitData = button.Data })
  end
  g.OpenUpgradeChoiceMenu = function(source)
    g._nativeCalls.boonOpen = g._nativeCalls.boonOpen + 1
    g._lastBoonSource = source
    g.InvalidateCheckpoint()
    local screen = { Name = "UpgradeChoice", Source = source, Components = {}, KeepOpen = true }
    g.OnScreenOpened(screen)
    local btnIds, byId = {}, {}
    for i, opt in ipairs(source.UpgradeOptions or {}) do
      local btn = g.CreateUpgradeChoiceButton(screen, source, i, opt)
      btnIds[#btnIds + 1] = btn.Id
      byId[btn.Id] = btn
    end
    g.NotifyOnInteract({ Ids = btnIds, Notify = "UpgradeChoiceInput" })
    g.waitUntil("UpgradeChoiceInput")
    local hit = g.NotifyResultsTable.UpgradeChoiceInput
    if hit and byId[hit] then g.HandleUpgradeChoiceSelection(screen, byId[hit]) end
  end
  g.UpgradeAcquiredPresentation = function(screen, upgradeData)
    g._nativeCalls.grantPres = g._nativeCalls.grantPres + 1
    g.PlaySound({ Name = upgradeData.ConfirmSound or "/SFX/Menu Sounds/GodBoonChoiceConfirm" })
    g.ShakeScreen({ Speed = 1000, Distance = 2, Duration = 0.3 })
  end
  -- Retail OpenRunClearScreen / CloseRunClearScreen contracts (RunClearLogic.lua).
  g.CloseRunClearScreen = function(screen)
    g.CloseScreen({ screen.Components.CloseButton.Id })
  end
  g.OpenRunClearScreen = function()
    g._nativeCalls.runClearOpen = g._nativeCalls.runClearOpen + 1
    g.SetConfigOption({ Name = "ShowGameplayTimer", Value = false })
    g.RecordRunCleared()
    local closeId = g.CreateScreenObstacle({ Name = "ContextualActionButton", Group = "Combat_Menu" })
    local screen = { Name = "RunClear", Components = { CloseButton = { Id = closeId } } }
    g.OnScreenOpened(screen)
    g.CreateScreenFromData(screen)
    g.NotifyOnInteract({ Ids = { closeId }, Notify = "RunClearInput" })
    g.waitUntil("RunClearInput")
    g.CloseRunClearScreen(screen)
  end
  g.CreateScreenFromData = function() end

  -- Synchronous coroutine scheduler for NotifyOnInteract / waitUntil.
  g.thread = function(fn)
    local co = coroutine.create(fn)
    local ok, err = coroutine.resume(co)
    if not ok then error(err) end
  end
  g.NotifyOnInteract = function(args)
    if args and args.Notify then
      waiters[args.Notify] = { ids = args.Ids }
    end
  end
  g._controlNotifies = {}
  g.NotifyOnControlPressed = function(args)
    if args and args.Notify then
      g._controlNotifies[args.Notify] = args
      waiters[args.Notify] = { names = args.Names }
    end
  end
  MockRetailUi.attachDisplayTextLine(g)
  g.waitUntil = function(notify)
    local co = coroutine.running()
    waiters[notify] = waiters[notify] or {}
    waiters[notify].co = co
    coroutine.yield()
  end
  g._triggerInteract = function(notify, hitId)
    local w = waiters[notify]
    if not w or not w.co then error("no waiter for " .. tostring(notify)) end
    notifyResults[notify] = hitId
    local co = w.co
    w.co = nil
    local ok, err = coroutine.resume(co)
    if not ok then error(err) end
  end
  g._aliveCount = function()
    local n = 0
    for _ in pairs(alive) do n = n + 1 end
    return n
  end
  g._shakes = function() return shakes end

  -- Stub all Gate.PERSIST / Gate.PLATFORM / Gate.REJECT functions so Gate.install wraps them.
  for _, list in ipairs({ Gate.REJECT, Gate.LOAD_REJECT, Gate.PLATFORM, Gate.PERSIST }) do
    for _, fnName in ipairs(list) do
      if g[fnName] == nil then g[fnName] = function() end end
    end
  end
  g.SetConfigOption = function() end
  g.LoadMap = function() end
  g.SetupObstacle = function() end
  g.RunEventsGeneric = function() end
  g.StartRoom = function() end
  g.RestoreUnlockRoomExits = function() end
  g.SetPlayerInvulnerable = function() end
  g.SetPlayerVulnerable = function() end
  return g
end

-- Helper to mark local room bound for View.update (matches Gate.bind after follow).
local function bindRoom(view, g, roomName, inst)
  Gate.follow(g, roomName, inst, view.stream)
  Gate.bind(g, roomName, inst, view.stream)
end

-- ------------------------------------------------------------------ 1. protocol
test("protocol: room.boss, room.clear, own.boon, own.gr, boon & runClear messages + whitelist", function()
  eq(Connection.SEND.boon, "choice")
  eq(Connection.SEND.runClear, "choice")

  local bm = Messages.boon("4/1/1", "ApolloWeaponBoon")
  eq(Messages.validBoon(bm), true)
  eq(Messages.validBoon(assert(Codec.decode(Codec.encode(bm)))), true, "boon codec")
  eq(Messages.validBoon({ t = "boon", op = "bad op", choice = "ApolloWeaponBoon" }), false)
  eq(Messages.validBoon({ t = "boon", op = "4/1/1", choice = "Nova Strike" }), false, "localized boon rejected")
  eq(Messages.validBoon({ t = "boon", op = "4/1/1", choice = "ApolloWeaponBoon", seat = 2 }), false, "transport supplies seat")

  local rcm = Messages.runClear("close")
  eq(Messages.validRunClearMsg(rcm), true)
  eq(Messages.validRunClearMsg(assert(Codec.decode(Codec.encode(rcm)))), true, "runClear codec")
  eq(Messages.validRunClearMsg({ t = "runClear", op = "open" }), false)
  eq(Messages.validRunClearMsg({ t = "runClear", op = "close", seat = 1 }), false)

  local snap = Messages.snap2(12, 5.5, {
    name = "F_Boss01", inst = 3, exits = false, combat = true, sync = "running",
    boss = {
      { id = 501, name = "Hecate_Full", hp = 1200, mhp = 2000, arm = 100, marm = 200, sh = 1, st = 2, sts = 3, ph = 2, phs = 2, inv = true },
    },
    clear = {
      id = 1, kind = "underworld", msg = "ClearMessage_Default",
      time = 640.25, shrine = 8, closed = { "closed", "open" }, left = 22.5,
    },
  }, { 1, 2 }, {}, { { hp = 50, mhp = 50, mp = 30, mmp = 30 }, { hp = 0, mhp = 50, mp = 0, mmp = 30 } }, { "P1", "P2" })
  snap.own = {
    s = 2, v = 3,
    boon = {
      op = "3/2/1", loot = "ApolloUpgrade",
      opts = {
        { n = "ApolloWeaponBoon", r = "Rare", l = 1 },
        { n = "ApolloSpecialBoon", r = "Epic", l = 2, rep = "ZeusWeaponBoon" },
      },
    },
    gr = { seq = 4, loot = "ApolloUpgrade", n = "ApolloWeaponBoon" },
  }
  eq(Messages.validSnap2(snap), true)
  local rt = assert(Codec.decode(Codec.encode(snap)))
  eq(Messages.validSnap2(rt), true, "snap2 codec round-trip")
  eq(rt.room.boss[1].name, "Hecate_Full")
  eq(rt.room.clear.closed[1], "closed")
  eq(rt.own.boon.opts[2].rep, "ZeusWeaponBoon")
  eq(rt.own.gr.seq, 4)

  -- Reject malformed fields / localized strings.
  snap.room.boss[1].name = "赫卡忒"
  eq(Messages.validSnap2(snap), false, "localized boss name rejected")
  snap.room.boss[1].name = "Hecate_Full"
  snap.room.clear.kind = "unknown"
  eq(Messages.validSnap2(snap), false, "unknown kind rejected")
  snap.room.clear.kind = "underworld"
  snap.own.boon.opts[1].n = "Nova Strike"
  eq(Messages.validSnap2(snap), false, "localized boon name rejected")
  snap.own.boon.opts[1].n = "ApolloWeaponBoon"
  snap.own.gr.loot = "阿波罗"
  eq(Messages.validSnap2(snap), false, "localized grant loot rejected")
end)

-- ---------------------------------------------------------- 2. run_clear state
test("authority/run_clear: D061-2 per-seat close + D039 countdown starts on first close + offline non-blocking", function()
  local rc = RunClear.new()
  eq(rc.phase, "idle")

  local cur = RunClear.open(rc, 9, {
    kind = "underworld", msg = "ClearMessage_Default", time = 321.5, shrine = 6,
  }, { 1, 2 }, 100, 10)
  eq(rc.phase, "open")
  eq(cur.deadline, nil, "no timer before first seat closes")
  local v0 = RunClear.view(rc, 9, 105, 2)
  eq(v0.left, nil)
  eq(v0.closed[1], "open"); eq(v0.closed[2], "open")

  -- Seat 1 closes -> timer starts at 110..140, seat 2 still open.
  eq(RunClear.close(rc, 1, 9, { 1, 2 }, 110, 20, 30), "closed")
  eq(rc.phase, "open", "seat 2 still reading")
  eq(rc.current.deadline, 140)
  local v1 = RunClear.view(rc, 9, 115, 2)
  eq(v1.closed[1], "closed"); eq(v1.closed[2], "open"); eq(v1.left, 25)

  -- Duplicate close from seat 1 is idempotent.
  eq(RunClear.close(rc, 1, 9, { 1, 2 }, 116, 21, 30), "already")

  -- Seat 2 closes -> finishes immediately.
  eq(RunClear.close(rc, 2, 9, { 1, 2 }, 120, 25, 30), "all")
  eq(rc.phase, "idle")
  eq(rc.last.result, "all")
  eq(RunClear.view(rc, 9, 121, 2), nil)

  -- Timeout case.
  RunClear.open(rc, 10, { kind = "surface", time = 400 }, { 1, 2 }, 200, 30)
  eq(RunClear.close(rc, 2, 10, { 1, 2 }, 205, 31, 30), "closed")
  eq(RunClear.update(rc, 10, { 1, 2 }, 234.9, 40), nil)
  eq(RunClear.update(rc, 10, { 1, 2 }, 235.0, 41), "timeout")
  eq(rc.phase, "idle")
  eq(rc.last.result, "timeout")

  -- Offline seat does not block.
  RunClear.open(rc, 11, { kind = "underworld", time = 500 }, { 1 }, 300, 50)
  eq(RunClear.close(rc, 1, 11, { 1 }, 301, 51, 30), "all", "only online seat closed -> immediate done")
  eq(rc.last.result, "all")

  -- Room change cancels cleanly.
  RunClear.open(rc, 12, { kind = "dream", time = 600 }, { 1, 2 }, 400, 60)
  eq(RunClear.update(rc, 13, { 1, 2 }, 402, 61), "room")
  eq(rc.phase, "idle")
  eq(rc.last.result, "room")
end)

-- --------------------------------------------------------- 3. WorldView boss
test("world_view: readBossBars handles single boss, group boss bar, and dead removal", function()
  -- Single boss + dead boss (omitted).
  local g1 = {
    CurrentRun = { CurrentRoom = { Name = "F_Boss01", Encounter = { Name = "BossHecate01" } } },
    ActiveEnemies = {
      [501] = { ObjectId = 501, Name = "Hecate", HealthBarTextId = "Hecate_Full", UseBossHealthBar = true,
        Health = 1500, MaxHealth = 3000, HealthBuffer = 200, MaxHealthBuffer = 500, HitShields = 2,
        InvulnerableFlags = { Phase = true }, AIStageActive = 2, AIStages = { {}, {}, {} }, CurrentPhase = 1, Phases = 2 },
      [502] = { ObjectId = 502, Name = "DeadBoss", UseBossHealthBar = true, Health = 0, MaxHealth = 1000, IsDead = true },
    },
  }
  local bars1 = WorldView.readBossBars(g1)
  eq(#bars1, 1, "one live single boss")
  eq(bars1[1].id, 501); eq(bars1[1].name, "Hecate_Full")
  eq(bars1[1].hp, 1500); eq(bars1[1].mhp, 3000); eq(bars1[1].arm, 200); eq(bars1[1].marm, 500)
  eq(bars1[1].sh, 2); eq(bars1[1].st, 2); eq(bars1[1].sts, 3); eq(bars1[1].ph, 1); eq(bars1[1].phs, 2); eq(bars1[1].inv, true)
  eq(Messages.validBossBar(bars1[1]), true)

  -- Scylla-style group boss bar.
  local g2 = {
    CurrentRun = { CurrentRoom = { Name = "G_Boss01", Encounter = {
      Name = "BossScylla01", UseGroupHealthBar = true, GroupHealth = 1000, GroupMaxHealth = 2000,
      HealthBarUnitIds = { 503, 504 },
    } } },
    EncounterData = { BossScylla01 = { HealthBarTextId = "Scylla_Group" } },
    ActiveEnemies = {
      [503] = { ObjectId = 503, Name = "Scylla", GroupHealthBarOwner = true, AIStageActive = 2, AIStages = { {}, {} } },
      [504] = { ObjectId = 504, Name = "SirenKeytarist" },
    },
  }
  local bars2 = WorldView.readBossBars(g2)
  eq(#bars2, 1)
  eq(bars2[1].name, "Scylla_Group"); eq(bars2[1].hp, 1000); eq(bars2[1].mhp, 2000); eq(bars2[1].grp, true)
  eq(bars2[1].st, 2); eq(bars2[1].sts, 2)
  eq(Messages.validBossBar(bars2[1]), true)

  -- Non-combat story NPC with UseBossHealthBar (NPC_Chronos_Story_01 in I_PostBoss01 /
  -- I_DeathAreaRestored) and destroyed units MUST NOT emit fake boss health bars.
  local g3 = {
    CurrentRun = { CurrentRoom = { Name = "I_PostBoss01", Encounter = { Name = "Story_Chronos" } } },
    IdExists = function(args) return args and args.Id ~= 507 end,
    ActiveEnemies = {
      [505] = { ObjectId = 505, Name = "NPC_Chronos_Story_01", HealthBarTextId = "Chronos_Full",
        UseBossHealthBar = true, EarlyExit = true, OnUsedFunctionName = "UseNPC", Health = 99999, MaxHealth = 99999 },
      [506] = { ObjectId = 506, Name = "NPC_Chronos_01", HealthBarTextId = "Chronos_Full",
        UseBossHealthBar = true, OnUsedFunctionName = "UseNPC", Health = 99999, MaxHealth = 99999 },
      [507] = { ObjectId = 507, Name = "DestroyedChronos", HealthBarTextId = "Chronos_Full",
        UseBossHealthBar = true, Health = 99999, MaxHealth = 99999 },
    },
  }
  eq(WorldView.readBossBars(g3), nil, "non-combat Chronos NPC & destroyed unit produce no fake boss bar")
  -- If HasHealthBar == true on an EarlyExit boss (real combat bar created), still shown.
  g3.ActiveEnemies[505].HasHealthBar = true
  local bars3 = WorldView.readBossBars(g3)
  eq(#bars3, 1, "active HasHealthBar unit still renders")
  eq(bars3[1].id, 505)
end)

-- ---------------------------------------------------------- 4. All 7 UI flows
test("exit prompt: stock Confirm/Cancel buttons call Client:exitVote (D037) and clear on result", function()
  local g = mockGame("zh-CN")
  local calls = {}
  local function exitVote(op) calls[#calls + 1] = op; return true end
  local state = ExitPrompt.new()
  local exit = { id = 1, door = 300, to = "F_Combat02", reward = "ApolloUpgrade", initiator = 1,
    t0 = 10, deadline = 40, left = 30, votes = { "confirm", "pending" } }
  inLanguage("zh-CN", function()
    env.GetDisplayName = g.GetDisplayName
    ExitPrompt.update(state, g, exit, 2, 10, 10, { "P1", "P2" }, exitVote)
    eq(state.shown, true)
    eq(state.buttons.confirm ~= nil, true)
    eq(state.buttons.cancel ~= nil, true)
    eq(g._texts[state.buttons.confirm].RawText, "确认")
    -- Click Confirm through NotifyOnInteract waiter.
    g._triggerInteract(state.notifyName, state.buttons.confirm)
    eq(#calls, 1); eq(calls[1], "confirm")
    -- Result arrives -> buttons removed.
    exit.res = "go"
    ExitPrompt.update(state, g, exit, 2, 11, 11, { "P1", "P2" }, exitVote)
    eq(next(state.buttons), nil, "buttons cleared once decided")
    -- Vote ends -> all obstacles destroyed.
    ExitPrompt.update(state, g, nil, 2, 12, 12, { "P1", "P2" }, exitVote)
    eq(g._aliveCount(), 0, "no leaked obstacles")
    env.GetDisplayName = nil
  end)
end)

test("boss bar: retail CreateBossHealthBar/UpdateHealthBar/RemoveEnemyHealthBar proxy without ActiveEnemies mutation", function()
  for _, lang in ipairs({ "en", "zh-CN" }) do
    local g = mockGame(lang)
    local state = BossBar.new()
    inLanguage(lang, function()
      env.GetDisplayName = g.GetDisplayName
      local bar1 = { id = 501, name = "Hecate_Full", hp = 1500, mhp = 3000, ph = 2, phs = 3 }
      BossBar.update(state, g, { bar1 }, 1)
      eq(#state.order, 1)
      eq(g._nativeCalls.bossCreate, 1, "retail CreateBossHealthBar called")
      eq(g._lastBossBars, 1, "GetNumBossHealthBars hooked to boss list count")
      eq(next(g.ActiveEnemies), nil, "ActiveEnemies stays empty on guest (D040)")
      local b = state.bars[501]
      eq(g._texts[b.back].Text, "Hecate_Full", "uses stock Text localization key")
      eq(g._frames[b.fill], 0.5, "fill animation frame = 1 - hp/mhp")
      eq(g._lastFalloffInstant, nil, "falloff preserves slow yellow decay (no Instant=true)")
      local sub = BossBar.subtitle(bar1)
      if lang == "zh-CN" then
        eq(sub:find("阶段 2/3", 1, true) ~= nil, true, sub)
      else
        eq(sub:find("Phase 2/3", 1, true) ~= nil, true, sub)
      end
      -- Boss takes damage -> retail UpdateHealthBar called.
      BossBar.update(state, g, {
        { id = 501, name = "Hecate_Full", hp = 600, mhp = 3000, ph = 2, phs = 3 },
      }, 1)
      eq(g._nativeCalls.bossUpdate, 1, "retail UpdateHealthBar called on HP change")
      eq(math.abs(g._frames[b.fill] - 0.8) < 1e-6, true, "fill frame updated on hp drop")
      eq(BossBar.summary(state), "Hecate_Full:600/3000:p2/3")
      -- Boss leaves / room changes -> retail RemoveEnemyHealthBar tears down cleanly.
      BossBar.update(state, g, nil, 1)
      eq(g._nativeCalls.bossRemove, 1, "retail RemoveEnemyHealthBar called on teardown")
      eq(BossBar.summary(state), "none")
      eq(g._aliveCount(), 0, "boss bar teardown leaked obstacles")
      env.GetDisplayName = nil
    end)
  end
end)

test("dialogue view: native DisplayTextLine advance (initiator only) and Choice vote buttons call Client:talk (D037/D136)", function()
  local g = mockGame("zh-CN")
  local calls = {}
  local function talk(op, k) calls[#calls + 1] = { op = op, k = k }; return true end

  inLanguage("zh-CN", function()
    env.GetDisplayName = g.GetDisplayName
    -- Advance line: seat 1 (initiator) gets NarrativeLineNextInput Confirm control; seat 2 does not.
    local adv = { id = 1, name = "Intro01", by = 1, n = 1, key = "TestLine", wait = "advance", sh = true }
    local s1 = DialogueView.new()
    DialogueView.update(s1, g, adv, 1, 10, 10, { "P1", "P2" }, talk)
    eq(s1.native, true, "opened via retail DisplayTextLine (D136 A4)")
    eq(g._controlNotifies.NarrativeLineNextInput ~= nil, true, "initiator gets Confirm advance binding")
    g._triggerInteract(s1.notifyName, nil)
    eq(#calls, 1); eq(calls[1].op, "advance")
    DialogueView.update(s1, g, nil, 1, 11, 11, { "P1", "P2" }, talk)
    eq(g._aliveCount(), 0)

    g._controlNotifies = {}
    local s2 = DialogueView.new()
    DialogueView.update(s2, g, adv, 2, 10, 10, { "P1", "P2" }, talk)
    eq(s2.native, true)
    eq(g._controlNotifies.NarrativeLineNextInput, nil, "non-initiator has no Confirm advance binding")
    DialogueView.update(s2, g, nil, 2, 11, 11, { "P1", "P2" }, talk)
    eq(g._aliveCount(), 0)

    -- Shared choice vote: both seats get clickable choice buttons via retail DisplayTextLine.
    local choice = { id = 2, name = "Choice01", by = 1, n = 1, key = "TestLine", nar = true, wait = "choice", sh = true,
      ch = { "Choice_A", "Choice_B" }, vote = { left = 20, votes = { 0, 0 } } }
    DialogueView.update(s2, g, choice, 2, 20, 20, { "P1", "P2" }, talk)
    eq(s2.native, true)
    eq(s2.buttons.choice1 ~= nil, true)
    eq(s2.buttons.choice2 ~= nil, true)
    g._triggerInteract(s2.notifyName, s2.buttons.choice2)
    eq(#calls, 2); eq(calls[2].op, "vote"); eq(calls[2].k, 2)
    DialogueView.update(s2, g, nil, 2, 21, 21, { "P1", "P2" }, talk)
    eq(g._aliveCount(), 0)
    env.GetDisplayName = nil
  end)
end)

test("boon menu: stock cards, D037 click -> Client:chooseBoon, split-snap stability, reconnect recovery, grant FX", function()
  local g = mockGame("zh-CN")
  local chosen = {}
  local view = View.new()
  view.chooseBoon = function(choice, op) chosen[#chosen + 1] = { choice = choice, op = op }; return true end

  local boonOffer = {
    op = "4/2/1", loot = "ApolloUpgrade",
    opts = {
      { n = "ApolloWeaponBoon", r = "Rare", l = 1 },
      { n = "ApolloSpecialBoon", r = "Epic", l = 2, rep = "ZeusWeaponBoon" },
    },
  }
  local snap1 = Messages.snap2(10, 1.0, { name = "F_Combat01", inst = 4, exits = true, combat = false },
    { 0, 0 }, {}, { { hp = 50, mhp = 50, mp = 30, mmp = 30 }, { hp = 50, mhp = 50, mp = 30, mmp = 30 } }, { "P1", "P2" })
  snap1.own = { s = 2, v = 1, boon = boonOffer }

  inLanguage("zh-CN", function()
    env.GetDisplayName = g.GetDisplayName
    bindRoom(view, g, "F_Combat01", 4)
    View.snapshot(view, snap1, 1.0, 2)
    View.update(view, g, 1.5, 2, 40000, "F_Combat01")
    eq(BoonMenu.isOpen(view.boonMenu), true)
    eq(view.boonMenu.native, true, "opened via retail OpenUpgradeChoiceMenu (D102 B2)")
    eq(g._nativeCalls.boonOpen, 1)
    eq(g._lastBoonSource.Name, "ApolloUpgrade", "proxy loot passed to OpenUpgradeChoiceMenu")
    eq(g._lastBoonSource.UpgradeOptions[2].TraitToReplace, "ZeusWeaponBoon", "replace trait forwarded in proxy")
    eq(GuestUi.modalOpen(view), true)
    eq(#view.boonMenu.buttons, 2)
    eq(g._texts[view.boonMenu.buttons[1].id].Text, "ApolloWeaponBoon", "option name uses stock HelpText key")

    -- Split snap2 part 2 (no `own`) must NOT clear ownBoon.
    local snapPart2 = Messages.snap2(10, 1.0, { name = "F_Combat01", inst = 4, exits = true, combat = false },
      { 0, 0 }, {}, { { hp = 50, mhp = 50, mp = 30, mmp = 30 }, { hp = 50, mhp = 50, mp = 30, mmp = 30 } }, { "P1", "P2" })
    snapPart2.part, snapPart2.parts = 2, 2
    View.snapshot(view, snapPart2, 1.51, 2)
    View.update(view, g, 1.6, 2, 40000, "F_Combat01")
    eq(BoonMenu.isOpen(view.boonMenu), true, "split snap2 part 2 preserves boon menu")

    -- Click card 2 via native UpgradeChoiceInput -> intercepted HandleUpgradeChoiceSelection forwards Client:chooseBoon, 0 AddTraitToHero!
    g._triggerInteract("UpgradeChoiceInput", view.boonMenu.buttons[2].id)
    eq(#chosen, 1); eq(chosen[1].choice, "ApolloSpecialBoon"); eq(chosen[1].op, "4/2/1")
    eq(g._sideEffects.addTrait, 0, "AddTraitToHero never executed locally on guest (D040)")

    -- Reconnect recovery: View.reset tears down, fresh snap2 with own.boon reopens cleanly.
    View.reset(view, g)
    eq(BoonMenu.isOpen(view.boonMenu), false)
    eq(g._aliveCount(), 0)
    bindRoom(view, g, "F_Combat01", 4)
    View.snapshot(view, snap1, 2.0, 2)
    View.update(view, g, 2.5, 2, 40000, "F_Combat01")
    eq(BoonMenu.isOpen(view.boonMenu), true, "boon menu restored from snap2 state after reconnect")

    -- Authority grants boon: own.boon clears, own.gr seq=1 triggers retail UpgradeAcquiredPresentation once.
    local snapGranted = Messages.snap2(11, 2.5, { name = "F_Combat01", inst = 4, exits = true, combat = false },
      { 0, 0 }, {}, { { hp = 50, mhp = 50, mp = 30, mmp = 30 }, { hp = 50, mhp = 50, mp = 30, mmp = 30 } }, { "P1", "P2" })
    snapGranted.own = { s = 2, v = 2, gr = { seq = 1, loot = "ApolloUpgrade", n = "ApolloSpecialBoon" } }
    View.snapshot(view, snapGranted, 2.6, 2)
    View.update(view, g, 3.0, 2, 40000, "F_Combat01")
    eq(BoonMenu.isOpen(view.boonMenu), false)
    eq(view.boonMenu.grantFxCount, 1)
    eq(g._nativeCalls.grantPres, 1, "retail UpgradeAcquiredPresentation invoked")
    eq(g._shakes(), 1)
    -- Same seq on next tick must not replay FX.
    View.snapshot(view, snapGranted, 3.1, 2)
    View.update(view, g, 3.5, 2, 40000, "F_Combat01")
    eq(view.boonMenu.grantFxCount, 1, "grant FX plays once per monotonic seq")
    eq(g._aliveCount(), 0)
    env.GetDisplayName = nil
  end)
end)

test("downed notice & per-seat run-clear view + ImGui strictly gated on H2M GUI", function()
  local g = mockGame("en")
  local closes = 0
  local view = View.new()
  view.closeRunClear = function() closes = closes + 1; return true end

  inLanguage("en", function()
    env.GetDisplayName = g.GetDisplayName
    bindRoom(view, g, "I_Boss01", 9)
    -- Seat 2 downed + run clear open.
    local snap = Messages.snap2(20, 10.0, {
      name = "I_Boss01", inst = 9, exits = false, combat = false,
      clear = { id = 1, kind = "underworld", msg = "ClearMessage_Default",
        time = 125.0, shrine = 4, closed = { "open", "open" } },
    }, { 0, 0 }, {}, { { hp = 50, mhp = 50, mp = 0, mmp = 0 }, { hp = 0, mhp = 50, mp = 0, mmp = 0 } }, { "P1", "P2" })
    View.snapshot(view, snap, 10.0, 2)
    View.update(view, g, 10.5, 2, 40000, "I_Boss01")
    eq(view.downNotice.shown, true, "downed notice shown when own hp <= 0")
    eq(view.runClear.phase, "open")
    eq(view.runClear.native, true, "opened via retail OpenRunClearScreen (D102 B4)")
    eq(g._nativeCalls.runClearOpen, 1)
    eq(g._sideEffects.recordRunCleared, 0, "RecordRunCleared suppressed on guest (D040)")
    eq(GuestUi.modalOpen(view), true)

    -- Legacy ImGui draw shells removed (D102 Bucket A).
    eq(GuestUi.draw, nil, "GuestUi.draw removed")
    eq(ExitPrompt.draw, nil, "ExitPrompt.draw removed")
    eq(DialogueView.draw, nil, "DialogueView.draw removed")
    local lineClosed = GuestUi.line(view, g)
    eq(lineClosed:find("clear=open:1", 1, true) ~= nil, true, lineClosed)
    eq(lineClosed:find("down=true", 1, true) ~= nil, true, lineClosed)
    eq(lineClosed:find("imgui=0", 1, true) ~= nil, true, lineClosed)

    -- Seat 2 clicks Close on native run-clear screen -> CloseRunClearScreen hook calls Client:closeRunClear.
    g._triggerInteract("RunClearInput", view.runClear.closeBtnId)
    eq(closes, 1)

    -- Authority marks seat 2 closed, seat 1 still open -> seat 2 transitions to compact waiting banner.
    local snap2 = Messages.snap2(21, 11.0, {
      name = "I_Boss01", inst = 9, exits = false, combat = false,
      clear = { id = 1, kind = "underworld", msg = "ClearMessage_Default",
        time = 125.0, shrine = 4, closed = { "open", "closed" }, left = 29 },
    }, { 0, 0 }, {}, { { hp = 50, mhp = 50, mp = 0, mmp = 0 }, { hp = 1, mhp = 50, mp = 0, mmp = 0 } }, { "P1", "P2" })
    View.snapshot(view, snap2, 11.0, 2)
    View.update(view, g, 11.5, 2, 40000, "I_Boss01")
    eq(view.downNotice.shown, false, "downed notice clears on revive")
    eq(view.runClear.phase, "waiting")
    eq(GuestUi.modalOpen(view), false, "waiting banner is non-modal")

    -- All seats closed -> clear = nil -> zero leaked obstacles.
    local snap3 = Messages.snap2(22, 12.0, {
      name = "I_Boss01", inst = 9, exits = false, combat = false,
    }, { 0, 0 }, {}, { { hp = 50, mhp = 50, mp = 0, mmp = 0 }, { hp = 1, mhp = 50, mp = 0, mmp = 0 } }, { "P1", "P2" })
    View.snapshot(view, snap3, 12.0, 2)
    View.update(view, g, 12.5, 2, 40000, "I_Boss01")
    eq(view.runClear.phase, "none")
    eq(g._aliveCount(), 0, "no leaked obstacles after run clear and revive")
    env.GetDisplayName = nil
  end)
end)

-- ---------------------------------------------------------- 5. Static ImGui audit
test("static audit: no legacy rom.gui.add_imgui sites in src/ and all Text.get keys exist", function()
  local f = assert(io.open(root .. "/src/reload.lua", "rb"))
  local src = f:read("*a"); f:close()
  eq(src:find("rom.gui.add_imgui", 1, true), nil, "reload.lua must not register retired legacy GuestUi add_imgui")

  -- No other src/ file may call rom.gui.add_imgui.
  local files = { "client/exit_prompt.lua", "client/dialogue_view.lua", "client/boss_bar.lua",
    "client/boon_menu.lua", "client/run_clear_view.lua", "client/down_notice.lua",
    "client/voice_subtitles.lua", "client/guest_ui.lua" }
  for _, rel in ipairs(files) do
    local fh = assert(io.open(root .. "/src/" .. rel, "rb"))
    local body = fh:read("*a"); fh:close()
    eq(body:find("add_imgui", 1, true), nil, rel .. " must not register add_imgui directly")
    for key in body:gmatch('Text%.get%("([%w%.]+)"') do
      if not key:match("%.$") then
        eq(Strings.en[key] ~= nil, true, rel .. " key missing in en: " .. key)
        eq(Strings["zh-CN"][key] ~= nil, true, rel .. " key missing in zh-CN: " .. key)
      end
    end
  end
end)

-- ---------------------------------------------------------- 6. D040 real Gate
test("D040: all 7 guest UI flows under real guest_gate produce 0 persist, 0 platform, 0 rejected, 0 viewGuard errors", function()
  local g = mockGame("zh-CN")
  if scriptsDir then
    local rcFile = io.open(scriptsDir .. "/RunClearLogic.lua", "rb")
    eq(rcFile ~= nil, true, "installed RunClearLogic.lua readable")
    if rcFile then rcFile:close() end
  end
  local gate = Gate.new()
  Gate.install(gate, g, "load")

  local view = View.new()
  view.exitVote = function() return true end
  view.talk = function() return true end
  view.chooseBoon = function() return true end
  view.closeRunClear = function() return true end

  inLanguage("zh-CN", function()
    env.GetDisplayName = g.GetDisplayName
    bindRoom(view, g, "F_Boss01", 5)
    local snap = Messages.snap2(30, 5.0, {
      name = "F_Boss01", inst = 5, exits = true, combat = true,
      exit = { id = 1, door = 300, to = "F_Combat02", reward = "ApolloUpgrade", initiator = 1, t0 = 5, deadline = 35, left = 30, votes = { "confirm", "pending" } },
      dlg = { id = 2, name = "Choice01", by = 1, n = 1, key = "TestLine", nar = true, wait = "choice", sh = true,
        ch = { "Choice_A", "Choice_B" }, vote = { left = 25, votes = { 0, 0 } } },
      boss = { { id = 501, name = "Hecate_Full", hp = 1500, mhp = 3000, st = 1, sts = 3 } },
      clear = { id = 1, kind = "underworld", msg = "ClearMessage_Default", time = 100, shrine = 2, closed = { "open", "open" } },
    }, { 0, 0 }, {}, { { hp = 50, mhp = 50, mp = 0, mmp = 0 }, { hp = 0, mhp = 50, mp = 0, mmp = 0 } }, { "P1", "P2" })
    snap.own = {
      s = 2, v = 1,
      boon = { op = "5/2/1", loot = "ApolloUpgrade", opts = { { n = "ApolloWeaponBoon", r = "Rare", l = 1 } } },
      gr = { seq = 1, loot = "ApolloUpgrade", n = "ApolloWeaponBoon" },
    }

    View.snapshot(view, snap, 5.0, 2)
    View.update(view, g, 5.5, 2, 40000, "F_Boss01")
    -- Exercise interactive clicks on all four clickable surfaces.
    g._triggerInteract(view.exitPrompt.notifyName, view.exitPrompt.buttons.confirm)
    g._triggerInteract(view.talkView.notifyName, view.talkView.buttons.choice1)
    g._triggerInteract("UpgradeChoiceInput", view.boonMenu.buttons[1].id)
    g._triggerInteract("RunClearInput", view.runClear.closeBtnId)

    -- Tear down everything on room change.
    View.reset(view, g)
    env.GetDisplayName = nil
  end)

  eq(g._aliveCount(), 0, "all obstacles destroyed on View.reset")
  eq(view.errors or 0, 0, "viewGuard errors")
  eq(view.exitPrompt.errors, 0, "exitPrompt errors")
  eq(view.talkView.errors, 0, "talkView errors")
  eq(view.bossBar.errors, 0, "bossBar errors")
  eq(view.boonMenu.errors, 0, "boonMenu errors")
  eq(view.runClear.errors, 0, "runClear errors")
  eq(view.downNotice.errors, 0, "downNotice errors")

  local statusLines = {}
  GateStatus.lines(gate, g, statusLines)
  eq(GateStatus.total(gate, Gate.PERSIST), 0, "D040 gatePersist total == 0")
  eq(GateStatus.total(gate, Gate.PLATFORM), 0, "D040 gatePlatform total == 0")
  eq(GateStatus.total(gate, Gate.REJECT), 0, "D040 gateRejected total == 0")

  Gate.uninstall(gate, g)
end)

test("Guest.frame passes post-View.update menuOpen to Own.frame on BoonMenu open frame and preserves gamepad cursor APIs", function()
  local Own = env.import("client/own_seat.lua")
  local Guest = env.import("client/guest.lua")
  local Play = env.import("client/play.lua")

  local g = mockGame("en")
  g._alive[40000] = { Name = "_PlayerUnit" }
  g.Teleport = function() end
  g.GetAngle = function() return 0 end
  local calls = {}
  local cursorEnabled, teleportedTo, handledScreens = 0, {}, 0
  g.ToggleCombatControl = function(_, enabled, name) calls[#calls + 1] = ("combat:%s:%s"):format(tostring(enabled), tostring(name)) end
  g.TogglePlayerMove = function(enabled, name) calls[#calls + 1] = ("move:%s:%s"):format(tostring(enabled), tostring(name)) end
  g.ClearCombatControlBlock = function(name) calls[#calls + 1] = "clearCombat:" .. tostring(name) end
  g.AddInputBlock = function(args) calls[#calls + 1] = "addInputBlock:" .. tostring(args and args.Name) end
  g.RemoveInputBlock = function(args) calls[#calls + 1] = "removeInputBlock:" .. tostring(args and args.Name) end
  g.EnableGamepadCursor = function() cursorEnabled = cursorEnabled + 1 end
  g.TeleportCursor = function(args) teleportedTo[#teleportedTo + 1] = args.DestinationId end
  g.HandleScreenInput = function() handledScreens = handledScreens + 1 end
  local origOpen = g.OpenUpgradeChoiceMenu
  g.OpenUpgradeChoiceMenu = function(source, ...)
    g.EnableGamepadCursor()
    g.TeleportCursor({ DestinationId = 99901, ForceUseCheck = true })
    g.HandleScreenInput(source)
    return origOpen(source, ...)
  end

  local now = 10.0
  local cfg = { playerName = "Host", diagnostics = false, welcomeSeconds = 20 }
  local play = Play.new({ gettime = function() return now end }, cfg)
  play.seat = 2
  g.CurrentRun.CurrentRoom = {
    Name = "F_Combat01",
    H2TGuestView = true,
    H2TGuestInst = 5,
    H2TGuestStream = play.view.stream,
    H2TGuestStarted = true,
  }
  play.client = {
    playerId = 2, seq = 0, maxPlayers = 4,
    streamMark = function() return 0 end,
    poll = function() return {}, nil end,
    sendInput = function(c, st) c.seq = c.seq + 1; return true end,
    keepStream = function() return false end,
    close = function() end,
  }
  local snap1 = Messages.snap2(9, 9.95, { name = "F_Combat01", inst = 5, exits = false, combat = true },
    { 0, 7 }, { { k = "5:2", c = "hero", s = 2, x = 100, y = 100 } },
    { false, { hp = 50, mhp = 50, mp = 0, mmp = 0 } }, { "Host1", "Host2" })
  local snap2 = Messages.snap2(10, 10.0, { name = "F_Combat01", inst = 5, exits = false, combat = true },
    { 0, 7 }, { { k = "5:2", c = "hero", s = 2, x = 100, y = 100 } },
    { false, { hp = 50, mhp = 50, mp = 0, mmp = 0, blk = { "upgrade" } } }, { "Host1", "Host2" })
  snap2.own = { s = 2, v = 1, boon = { op = "5/2/1", loot = "ApolloUpgrade", opts = { { n = "ApolloWeaponBoon", r = "Rare", l = 1 } } } }
  View.snapshot(play.view, snap1, now - 0.05, 2)
  View.snapshot(play.view, snap2, now, 2)

  local game = {
    HeroId = function() return 40000 end,
    SampleLocalControls = function() end,
    UpdateOwnConfig = function() end,
    LocalWeaponFires = function() return nil end,
    ApplyOwnHud = function() return nil, 0 end,
    LocalHeroLocation = function() return 100, 100 end,
    LocalHeroFacing = function() return 0 end,
  }
  Guest.frame(Guest.new(), {
    g = g, play = play, game = game, gateState = nil,
    modules = { View = View, Own = Own, GuestUi = GuestUi },
    config = cfg, log = { warning = function() end }, puppetReport = function() end,
    gui = { is_open = function() return false end }, generation = 1, now = now + 0.5,
  })
  eq(BoonMenu.isOpen(play.view.boonMenu), true, "BoonMenu opened inside Guest.frame")
  eq(play.own.blockMode, "combat", "same-frame Own.frame uses combat-only block when BoonMenu opens")
  for _, c in ipairs(calls) do
    assert(not c:match("^addInputBlock:"), "AddInputBlock forbidden on BoonMenu open frame: " .. c)
  end
  eq(cursorEnabled, 1, "EnableGamepadCursor not blocked")
  eq(#teleportedTo, 1, "TeleportCursor not blocked")
  eq(handledScreens, 1, "HandleScreenInput not blocked")
end)

test("VoiceSubtitles renders interim/final/agent overlays on Combat_Menu_Overlay, scrolls, expires, survives room changes, and passes D040 Gate", function()
  local VoiceSubtitles = env.import("client/voice_subtitles.lua")
  local PartyVoiceRelay = env.import("client/party_voice_relay.lua")
  local Guest = env.import("client/guest.lua")
  local Play = env.import("client/play.lua")

  local g = mockGame("zh-CN")
  local gate = Gate.new()
  Gate.install(gate, g, "load")
  g._alive[40000] = { Name = "_PlayerUnit" }
  g.Teleport = function() end
  g.GetAngle = function() return 0 end

  local view = View.new()
  view.partyVoice = PartyVoiceRelay.new()
  local now = 100.0

  -- Helper to collect live subtitle obstacles in order of Y coordinate
  local function liveSubtitles()
    local rows = {}
    for id, obs in pairs(g._alive) do
      if obs.Group == "Combat_Menu_Overlay" and g._texts[id] then
        rows[#rows + 1] = { id = id, y = obs.Y, obs = obs, tb = g._texts[id] }
      end
    end
    table.sort(rows, function(a, b) return a.y < b.y end)
    return rows
  end

  -- Seed room & snapshots
  g.CurrentRun.CurrentRoom = {
    Name = "F_Combat01", H2TGuestView = true, H2TGuestInst = 7, H2TGuestStream = view.stream, H2TGuestStarted = true,
  }
  local s1 = Messages.snap2(1, 99.95, { name = "F_Combat01", inst = 7, exits = false, combat = true },
    { 0, 0 }, { { k = "7:2", c = "hero", s = 2, x = 100, y = 100 } }, { false, false }, { "Player", "AI" })
  local s2 = Messages.snap2(2, 100.0, { name = "F_Combat01", inst = 7, exits = false, combat = true },
    { 0, 0 }, { { k = "7:2", c = "hero", s = 2, x = 100, y = 100 } }, { false, false }, { "Player", "AI" })
  View.snapshot(view, s1, now - 0.05, 2)
  View.snapshot(view, s2, now, 2)

  -- voice_descriptor is ignored
  view.partyVoice:onReceive({ kind = "voice_descriptor", seat = 1, senderName = "Player" }, now)
  View.update(view, g, now + 0.5, 2, 40000, "F_Combat01")
  eq(#liveSubtitles(), 0, "voice_descriptor produces no subtitle")

  -- 1) Interim -> 1 line (light blue-gray) -> Final (voice) replaces interim -> Agent final adds 2nd line below
  view.partyVoice:onReceive({
    kind = "interim", seat = 1, senderName = "Player", utteranceId = "u1",
    source = "voice", text = "正在收音...", done = false,
  }, now)
  View.update(view, g, now + 0.55, 2, 40000, "F_Combat01")
  local rows1 = liveSubtitles()
  eq(#rows1, 1, "interim renders 1 subtitle line")
  eq(rows1[1].y, VoiceSubtitles.LINE_Y[1])
  eq(rows1[1].tb.RawText, "[Player] 正在收音...")
  eq(rows1[1].tb.Color[1], VoiceSubtitles.COLOR_INTERIM[1])
  eq(rows1[1].tb.Font, "LatoBold")
  eq(rows1[1].tb.FontSize, 24)
  eq(rows1[1].tb.Width, 1100)

  view.partyVoice:onReceive({
    kind = "final", seat = 1, senderName = "Player", utteranceId = "u1",
    source = "voice", text = "帮我拿阿波罗祝福", done = true,
  }, now + 0.1)
  View.update(view, g, now + 0.65, 2, 40000, "F_Combat01")
  local rows2 = liveSubtitles()
  eq(#rows2, 1, "final replaces matching interim instead of duplicating")
  eq(rows2[1].tb.RawText, "[Player] 帮我拿阿波罗祝福")
  eq(rows2[1].tb.Color[1], VoiceSubtitles.COLOR_HUMAN[1], "human final uses cyan-white")

  view.partyVoice:onReceive({
    kind = "final", seat = 2, senderName = "零基础新手向导", utteranceId = "u-ai-1",
    source = "agent", text = "收到，这就去选阿波罗！", done = true,
  }, now + 0.2)
  View.update(view, g, now + 0.75, 2, 40000, "F_Combat01")
  local rows3 = liveSubtitles()
  eq(#rows3, 2, "human top + agent bottom = 2 lines")
  eq(rows3[1].y, 930)
  eq(rows3[1].tb.RawText, "[Player] 帮我拿阿波罗祝福")
  eq(rows3[1].tb.Color[1], VoiceSubtitles.COLOR_HUMAN[1])
  eq(rows3[2].y, 972)
  eq(rows3[2].tb.RawText, "[零基础新手向导] 收到，这就去选阿波罗！")
  eq(rows3[2].tb.Color[1], VoiceSubtitles.COLOR_AGENT[1], "agent final uses warm gold")

  -- 2) 3rd final scrolls and keeps newest 2 lines
  view.partyVoice:onReceive({
    kind = "final", seat = 1, senderName = "Player", utteranceId = "u2",
    source = "voice", text = "进下一扇门", done = true,
  }, now + 0.3)
  View.update(view, g, now + 0.85, 2, 40000, "F_Combat01")
  local rows4 = liveSubtitles()
  eq(#rows4, 2, "scrolls cleanly to keep newest 2 lines")
  eq(rows4[1].tb.RawText, "[零基础新手向导] 收到，这就去选阿波罗！")
  eq(rows4[2].tb.RawText, "[Player] 进下一扇门")

  -- 3) interim done=true with empty text removes interim without adding line
  view.partyVoice:onReceive({
    kind = "interim", seat = 1, senderName = "Player", utteranceId = "u3",
    source = "voice", text = "临时收音", done = false,
  }, now + 0.4)
  View.update(view, g, now + 0.90, 2, 40000, "F_Combat01")
  eq(#liveSubtitles(), 2)
  eq(liveSubtitles()[2].tb.RawText, "[Player] 临时收音")
  view.partyVoice:onReceive({
    kind = "interim", seat = 1, senderName = "Player", utteranceId = "u3",
    source = "voice", text = "", done = true,
  }, now + 0.45)
  View.update(view, g, now + 0.95, 2, 40000, "F_Combat01")
  local rows5 = liveSubtitles()
  eq(#rows5, 1, "done=true empty interim removes interim cleanly")
  eq(rows5[1].tb.RawText, "[Player] 进下一扇门")

  -- 4) Switching room instance destroys old obstacle IDs and rebuilds unexpired subtitles
  local oldId = rows5[1].id
  local createdBefore = view.voiceSubtitles.created
  local s3 = Messages.snap2(3, 100.5, { name = "F_Combat02", inst = 8, exits = false, combat = true },
    { 0, 0 }, { { k = "8:2", c = "hero", s = 2, x = 100, y = 100 } }, { false, false }, { "Player", "AI" })
  local s4 = Messages.snap2(4, 100.55, { name = "F_Combat02", inst = 8, exits = false, combat = true },
    { 0, 0 }, { { k = "8:2", c = "hero", s = 2, x = 100, y = 100 } }, { false, false }, { "Player", "AI" })
  g.CurrentRun.CurrentRoom = {
    Name = "F_Combat02", H2TGuestView = true, H2TGuestInst = 8, H2TGuestStream = view.stream, H2TGuestStarted = true,
  }
  View.snapshot(view, s3, now + 0.5, 2)
  View.snapshot(view, s4, now + 0.55, 2)
  View.update(view, g, now + 1.05, 2, 40000, "F_Combat02")
  eq(g.IdExists({ Id = oldId }), false, "old room subtitle obstacle destroyed on inst change")
  local rows6 = liveSubtitles()
  eq(#rows6, 1, "unexpired subtitle rebuilt in new room")
  eq(rows6[1].tb.RawText, "[Player] 进下一扇门")
  assert(view.voiceSubtitles.created > createdBefore, "new obstacle created for new room")

  -- 5) Crossroads hub.mode == "local" also updates VoiceSubtitles cleanly
  local play = Play.new({ gettime = function() return now + 1.2 end }, { playerName = "Player", diagnostics = false })
  play.seat = 2
  play.partyVoice = PartyVoiceRelay.new()
  play.view.partyVoice = play.partyVoice
  play.view.hub = {
    mode = "local", map = "Hub_Main", peers = {},
    installs = 1, leaves = 0, chunks = 0, bytes = 0, versions = 0, commits = 0, nacks = 0, errors = 0, staged = {}, stagedV = 0, checks = 0, reinstalls = 0,
  }
  play.view.snaps = { { tick = 10, room = { name = "Hub_Main", mode = "local" }, ents = {} } }
  play.client = {
    playerId = 2, seq = 0, maxPlayers = 4,
    streamMark = function() return 0 end,
    poll = function() return {}, nil end,
    sendInput = function(c) c.seq = c.seq + 1; return true end,
    keepStream = function() return false end,
    close = function() end,
  }
  g.CurrentHubRoom = { Name = "Hub_Main" }
  g.HubRoomData = { Hub_Main = { Name = "Hub_Main" } }
  play.view.partyVoice:onReceive({
    kind = "final", seat = 2, senderName = "AI", utteranceId = "u-hub", source = "agent", text = "十字路口见！",
  }, now + 1.2)
  Guest.frame(Guest.new(), {
    g = g, play = play,
    game = { ReadLocalInput = function() return { moveX = 0, moveY = 0, buttons = 0 } end, SampleLocalControls = function() end, HeroId = function() return 40000 end },
    gateState = gate, modules = { View = View, Own = env.import("client/own_seat.lua"), GuestUi = GuestUi, Gate = Gate },
    config = { diagnostics = false, showNetHud = false }, log = { warning = function() end }, puppetReport = function() end,
    gui = { is_open = function() return false end }, generation = 1, now = now + 1.2,
  })
  assert(play.view.voiceSubtitles and #play.view.voiceSubtitles.entries == 1, "Crossroads local mode updates VoiceSubtitles")
  eq(play.view.voiceSubtitles.entries[1].text, "[AI] 十字路口见！")

  -- 6) Exceeding TTL destroys all obstacles with zero leaks
  View.update(view, g, now + 20.0, 2, 40000, "F_Combat02")
  VoiceSubtitles.reset(play.view.voiceSubtitles, g)
  eq(#liveSubtitles(), 0, "all subtitle obstacles destroyed after TTL and reset")
  eq(view.voiceSubtitles.errors, 0)
  eq(GateStatus.total(gate, Gate.PERSIST), 0, "D040: 0 persist")
  eq(GateStatus.total(gate, Gate.PLATFORM), 0, "D040: 0 platform")
  eq(GateStatus.total(gate, Gate.REJECT), 0, "D040: 0 rejected")
  eq(view.errors or 0, 0, "0 viewGuard errors")

  Gate.uninstall(gate, g)
end)

test("LivePause: Play enables h2t_set_live_pause on join, resets on leave/disconnect, and Guest.frame suppresses local input without AddInputBlock", function()
  local Own = env.import("client/own_seat.lua")
  local Guest = env.import("client/guest.lua")
  local Play = env.import("client/play.lua")

  local savedData = env.rom.data
  local okAll, errAll = xpcall(function()
    -- 1. Safe fallback when native functions are absent.
    env.rom.data = {}
    local now = 20.0
    local playFallback = Play.new({ gettime = function() return now end }, { playerName = "P2", role = "play", diagnostics = false })
    playFallback:syncLivePause(true)
    eq(playFallback._livePauseEnabled, nil, "no native h2t_set_live_pause degrades safely")

    -- 2. Native mock: singleplayer / non-play role never enables live pause; play role enables on join & resets on disconnect/leave.
    local pauseMenuIsOpen = false
    local livePauseCalls = {}
    local livePauseState = false
    env.rom.data = {
      h2t_set_live_pause = function(enabled)
        livePauseState = (enabled == true)
        livePauseCalls[#livePauseCalls + 1] = livePauseState
      end,
      h2t_is_pause_menu_open = function()
        return pauseMenuIsOpen
      end,
    }

    local playServe = Play.new({ gettime = function() return now end }, { playerName = "Auth", role = "serve" })
    playServe:syncLivePause(true)
    eq(livePauseState, false, "non-play role never enables h2t_set_live_pause")

    local g = mockGame("en")
    g._alive[40000] = { Name = "_PlayerUnit" }
    g.Teleport = function() end
    g.GetAngle = function() return 0 end
    local ownCalls = {}
    g.ToggleCombatControl = function(_, enabled, name) ownCalls[#ownCalls + 1] = ("combat:%s:%s"):format(tostring(enabled), tostring(name)) end
    g.TogglePlayerMove = function(enabled, name) ownCalls[#ownCalls + 1] = ("move:%s:%s"):format(tostring(enabled), tostring(name)) end
    g.ClearCombatControlBlock = function(name) ownCalls[#ownCalls + 1] = "clearCombat:" .. tostring(name) end
    g.AddInputBlock = function(args) ownCalls[#ownCalls + 1] = "addInputBlock:" .. tostring(args and args.Name) end
    g.RemoveInputBlock = function(args) ownCalls[#ownCalls + 1] = "removeInputBlock:" .. tostring(args and args.Name) end

    local cfg = { playerName = "Host", role = "play", diagnostics = false, welcomeSeconds = 20 }
    local play = Play.new({ gettime = function() return now end }, cfg)
    eq(livePauseState, false, "live pause stays false before joining")

    local sentFrames, pollErr = {}, nil
    play.client = {
      playerId = 2, seq = 0, maxPlayers = 4,
      streamMark = function() return 0 end,
      poll = function() return {}, pollErr end,
      sendInput = function(c, st)
        c.seq = c.seq + 1
        sentFrames[#sentFrames + 1] = { moveX = st.moveX, moveY = st.moveY, buttons = st.buttons }
        return true
      end,
      keepStream = function() return true end,
      sendLeave = function() return true end,
      close = function() end,
    }
    g.CurrentRun.CurrentRoom = {
      Name = "F_Combat01", H2TGuestView = true, H2TGuestInst = 5,
      H2TGuestStream = play.view.stream, H2TGuestStarted = true,
    }

    local sampleCalls, readCalls = 0, 0
    local game = {
      localControls = { held = 1, taps = 1 },
      HeroId = function() return 40000 end,
      SampleLocalControls = function() sampleCalls = sampleCalls + 1 end,
      ReadLocalInput = function() readCalls = readCalls + 1; return { moveX = 1, moveY = 0, buttons = 1 } end,
      UpdateOwnConfig = function() end,
      LocalWeaponFires = function() return nil end,
      ApplyOwnHud = function() return nil, 0 end,
      LocalHeroLocation = function() return 100, 100 end,
      LocalHeroFacing = function() return 0 end,
    }

    local s0 = Messages.snap2(1, now - 0.10, { name = "F_Combat01", inst = 5, exits = false, combat = true },
      { 0, 0 }, { { k = "5:2", c = "hero", s = 2, x = 100, y = 100 } },
      { false, { hp = 50, mhp = 50, mp = 0, mmp = 0 } }, { "P1", "P2" })
    local s1 = Messages.snap2(2, now - 0.05, { name = "F_Combat01", inst = 5, exits = false, combat = true },
      { 0, 0 }, { { k = "5:2", c = "hero", s = 2, x = 100, y = 100 } },
      { false, { hp = 50, mhp = 50, mp = 0, mmp = 0 } }, { "P1", "P2" })
    View.snapshot(play.view, s0, now - 0.10, 2)
    View.snapshot(play.view, s1, now - 0.05, 2)

    local guestState = Guest.new()
    now = now + 0.10
    local ctx = {
      g = g, play = play, game = game, gateState = nil,
      modules = { View = View, Own = Own, GuestUi = GuestUi },
      config = cfg, log = { warning = function() end }, puppetReport = function() end,
      gui = { is_open = function() return false end }, data = env.rom.data, generation = 1, now = now,
    }

    -- Frame A: Joined with PauseScreen closed -> livePause enabled, local input sampled & sent.
    Guest.frame(guestState, ctx)
    eq(livePauseState, true, "joined play client enables h2t_set_live_pause(true)")
    eq(sampleCalls, 1, "SampleLocalControls runs when PauseScreen closed")
    eq(readCalls, 1, "ReadLocalInput runs when PauseScreen closed")
    eq(sentFrames[#sentFrames].moveX, 1)

    -- Frame B: PauseScreen opened -> stops SampleLocalControls & ReadLocalInput, sends neutral {}, uses combat block (NO AddInputBlock).
    pauseMenuIsOpen = true
    game.localControls.taps = 4
    now = now + 0.05
    ctx.now = now
    local s2 = Messages.snap2(3, now - 0.05, { name = "F_Combat01", inst = 5, exits = false, combat = true },
      { 0, 1 }, { { k = "5:2", c = "hero", s = 2, x = 100, y = 100 } },
      { false, { hp = 50, mhp = 50, mp = 0, mmp = 0 } }, { "P1", "P2" })
    View.snapshot(play.view, s2, now - 0.05, 2)
    Guest.frame(guestState, ctx)
    eq(sampleCalls, 1, "SampleLocalControls skipped while PauseScreen open")
    eq(readCalls, 1, "ReadLocalInput skipped while PauseScreen open")
    eq(game.localControls.taps, nil, "residual localControls.taps cleared while PauseScreen open")
    eq(sentFrames[#sentFrames].moveX, nil, "neutral empty frame sent upstream while PauseScreen open")
    eq(sentFrames[#sentFrames].buttons, nil, "no buttons sent upstream while PauseScreen open")
    eq(play.own.blockMode, "combat", "PauseScreen uses combat-only block")
    for _, c in ipairs(ownCalls) do
      assert(not c:match("^addInputBlock:"), "AddInputBlock forbidden while PauseScreen open: " .. c)
    end

    -- Frame C: Crossroads hub.mode == "local" with PauseScreen open -> skips SampleLocalControls & clears taps.
    play.view.hub = {
      mode = "local", map = "Hub_Main", peers = {},
      installs = 1, leaves = 0, chunks = 0, bytes = 0, versions = 0, commits = 0, nacks = 0, errors = 0, staged = {}, stagedV = 0, checks = 0, reinstalls = 0,
    }
    g.CurrentHubRoom = { Name = "Hub_Main" }
    g.HubRoomData = { Hub_Main = { Name = "Hub_Main" } }
    game.localControls.taps = 8
    now = now + 0.05
    ctx.now = now
    Guest.frame(guestState, ctx)
    eq(sampleCalls, 1, "SampleLocalControls skipped in Hub_Main local mode while PauseScreen open")
    eq(game.localControls.taps, nil, "localControls.taps cleared in Hub_Main local mode while PauseScreen open")

    -- Frame D: PauseScreen closed -> input sampling resumes cleanly.
    pauseMenuIsOpen = false
    play.view.hub = nil
    now = now + 0.05
    ctx.now = now
    local s3 = Messages.snap2(4, now - 0.05, { name = "F_Combat01", inst = 5, exits = false, combat = true },
      { 0, 2 }, { { k = "5:2", c = "hero", s = 2, x = 100, y = 100 } },
      { false, { hp = 50, mhp = 50, mp = 0, mmp = 0 } }, { "P1", "P2" })
    View.snapshot(play.view, s3, now - 0.05, 2)
    Guest.frame(guestState, ctx)
    eq(sampleCalls, 2, "SampleLocalControls resumes when PauseScreen closes")
    eq(readCalls, 2, "ReadLocalInput resumes when PauseScreen closes")
    eq(play.own.blockMode, nil, "combat block cleared when PauseScreen closes")

    -- 3. Leave & disconnect reset h2t_set_live_pause(false).
    play:leave()
    eq(livePauseState, false, "Play:leave resets h2t_set_live_pause(false)")

    play:rejoin()
    play.client = {
      playerId = 2, seq = 0, maxPlayers = 4,
      streamMark = function() return 0 end,
      poll = function() return {}, nil end,
      sendInput = function(c) c.seq = c.seq + 1; return true end,
      keepStream = function() return true end,
      close = function() end,
    }
    now = now + 0.06
    ctx.now = now
    Guest.frame(guestState, ctx)
    eq(livePauseState, true, "rejoined play client re-enables h2t_set_live_pause(true)")

    pollErr = "closed"
    play.client.poll = function() return {}, "closed" end
    now = now + 0.06
    ctx.now = now
    Guest.frame(guestState, ctx)
    eq(livePauseState, false, "disconnect resets h2t_set_live_pause(false)")
  end, debug.traceback)
  env.rom.data = savedData
  if not okAll then error(errAll, 0) end
end)

test("BoonMenu closes synchronously without yielding CloseScreen so UpgradeChoice freeze & linked weapons always release", function()
  local g = mockGame()
  g.ActiveScreens = {}
  g.SessionMapState = { PlayerMoveBlocks = {}, PlayerControlBlocks = { Attack1 = {}, Rush = {} } }
  g.CurrentRun = { Hero = { ObjectId = 40000 } }
  g.MapState = { EquippedWeapons = { WeaponStaffBall = true } }
  g.WeaponSetLookups = { HeroSecondaryWeaponsLinked = { WeaponStaffBall = true } }
  local weaponEnabled = { WeaponStaffBall = true }
  local closeScreenCalls = 0
  local closeFinishedCalls = 0
  local unfrozenFlags = {}

  g.SetWeaponProperty = function(args)
    if type(args) == "table" and args.WeaponName and args.Property == "Enabled" then
      weaponEnabled[args.WeaponName] = args.Value
    end
  end
  g.UnfreezePlayerUnit = function(flag)
    unfrozenFlags[#unfrozenFlags + 1] = flag
    g.SessionMapState.PlayerMoveBlocks[flag] = nil
    for _, blk in pairs(g.SessionMapState.PlayerControlBlocks) do blk[flag] = nil end
  end
  g.OnScreenOpened = function(screen)
    g.ActiveScreens[screen.Name] = screen
    g.SessionMapState.PlayerMoveBlocks[screen.Name] = true
    g.SessionMapState.PlayerControlBlocks.Attack1[screen.Name] = true
    g.SessionMapState.PlayerControlBlocks.Rush[screen.Name] = true
  end
  g.OnScreenCloseFinished = function(screen)
    closeFinishedCalls = closeFinishedCalls + 1
    g.ActiveScreens[screen.Name] = nil
    g.UnfreezePlayerUnit(screen.Name)
  end
  -- Retail CloseScreen yields via waitUnmodified(0.2): calling it inside HandleUpgradeChoiceSelection
  -- used to get killed by BoonMenu.clear on fast localhost grants before OnScreenCloseFinished ran!
  g.CloseScreen = function(ids)
    closeScreenCalls = closeScreenCalls + 1
    g.waitUnmodified(0.2)
    g.Destroy({ Ids = ids })
  end
  local origOpen = g.OpenUpgradeChoiceMenu
  g.OpenUpgradeChoiceMenu = function(source, ...)
    g.SetWeaponProperty({ WeaponName = "WeaponStaffBall", DestinationId = 40000, Property = "Enabled", Value = false })
    return origOpen(source, ...)
  end

  local bm = BoonMenu.new()
  local chosen = {}
  local boon = { op = "4/2/1", loot = "ApolloUpgrade", opts = { { n = "ApolloWeaponBoon", r = "Common" } } }
  BoonMenu.update(bm, g, boon, function(choice, op) chosen[#chosen + 1] = { c = choice, op = op } end, 4)
  eq(BoonMenu.isOpen(bm), true, "BoonMenu opened")
  eq(g.SessionMapState.PlayerMoveBlocks.UpgradeChoice, true, "UpgradeChoice freezes move while open")
  eq(weaponEnabled.WeaponStaffBall, false, "linked secondary weapon disabled while menu open")

  -- Player clicks boon card, then authority immediately sends own.boon=nil (16ms localhost grant).
  g._triggerInteract("UpgradeChoiceInput", bm.buttons[1].id)
  eq(#chosen, 1, "choice sent to authority")
  eq(closeScreenCalls, 0, "must not call yielding retail CloseScreen")
  eq(closeFinishedCalls, 1, "OnScreenCloseFinished ran synchronously before grant arrived")
  eq(g.SessionMapState.PlayerMoveBlocks.UpgradeChoice, nil, "UpgradeChoice move block released immediately")
  eq(g.SessionMapState.PlayerControlBlocks.Attack1.UpgradeChoice, nil, "UpgradeChoice Attack1 block released immediately")
  eq(g.SessionMapState.PlayerControlBlocks.Rush.UpgradeChoice, nil, "UpgradeChoice Rush block released immediately")
  eq(weaponEnabled.WeaponStaffBall, true, "linked secondary weapon re-enabled on close")

  -- Simulate stale UpgradeChoice freeze (e.g. coroutine killed mid-open before selection): BoonMenu.clear still releases it!
  g.SessionMapState.PlayerMoveBlocks.UpgradeChoice = true
  g.SessionMapState.PlayerControlBlocks.Rush.UpgradeChoice = true
  weaponEnabled.WeaponStaffBall = false
  BoonMenu.update(bm, g, nil, nil, 4)
  eq(BoonMenu.isOpen(bm), false, "BoonMenu cleared")
  eq(g.SessionMapState.PlayerMoveBlocks.UpgradeChoice, nil, "BoonMenu.clear defensively releases UpgradeChoice move block")
  eq(g.SessionMapState.PlayerControlBlocks.Rush.UpgradeChoice, nil, "BoonMenu.clear defensively releases UpgradeChoice combat block")
  eq(weaponEnabled.WeaponStaffBall, true, "BoonMenu.clear defensively re-enables linked secondary weapon")
end)

print(("%d passed, %d failed"):format(passed, failures))
if failures > 0 then os.exit(1) end
