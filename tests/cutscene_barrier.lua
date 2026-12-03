-- Locking cutscene / presentation global synchronization barrier (D093 + D093
-- addendum): pure state machine, protocol & codec validation, authority world
-- lock (input block + enemy freeze + hero invulnerability + BossIntro / SetupAI
-- coroutine hold + D080 offline exemption + D079 timeout guard), guest stock
-- UI & D065 localization (en + zh-CN), hot-reload migration, and D040 gate.
--   texlua tests/cutscene_barrier.lua

local root = (arg and arg[0] or ""):match("^(.*)[/\\]tests[/\\]cutscene_barrier%.lua$") or "."

local logs = {}
local env = setmetatable({
  _PLUGIN = { plugins_mod_folder_path = root .. "/src" },
  config = { cutsceneTimeout = 60, diagnostics = true },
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
local Session = env.import("protocol/session.lua")
local Cutscene = env.import("authority/cutscene.lua")
local Server = env.import("authority/server.lua")
local Game = env.import("hack/game.lua")
local Util = env.import("hack/game_util.lua")
local WorldView = env.import("hack/world_view.lua")
local Connection = env.import("client/connection.lua")
local View = env.import("client/view.lua")
local Own = env.import("client/own_seat.lua")
local CutsceneView = env.import("client/cutscene_view.lua")
local GuestUi = env.import("client/guest_ui.lua")
local Gate = env.import("hack/guest_gate.lua")
local GateStatus = env.import("hack/guest_gate_status.lua")
local Strings = env.import("ui/strings.lua")
local Console = env.import("dev/console.lua")
local Menu = env.import("hack/menu.lua")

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

local function join(list)
  local out = {}
  for _, v in ipairs(list or {}) do out[#out + 1] = tostring(v) end
  return table.concat(out, ",")
end

local function inLanguage(lang, fn)
  local before = env.GetLanguage
  env.GetLanguage = lang and function() return lang end or nil
  local ok, err = pcall(fn)
  env.GetLanguage = before
  if not ok then error(err, 0) end
end

-- ----------------------------------------------------- 1. Pure state machine
test("pure state machine: 2-seat and 3-seat skip/done flow, idempotency, wire and status line", function()
  eq(Cutscene.STATE_SCHEMA, 1, "hot-reload STATE_SCHEMA declared")
  local st = Cutscene.new()
  eq(st.active, false)
  eq(Cutscene.wire(st, 10), nil)

  -- 3-seat BossIntro: seat 1 skips, seat 2 & 3 still watching -> active stays true.
  local id, active = Cutscene.start(st, "BossIntro", { 3, 1, 2 }, 100, 60, 7)
  eq(id, 1); eq(active, true); eq(st.active, true)
  eq(join(Cutscene.pending(st)), "1,2,3")

  local ok1, s1 = Cutscene.report(st, 1, "skip", 102)
  eq(ok1, true); eq(s1, "skipped")
  eq(st.active, true, "barrier stays locked while seat 2 and 3 watch")
  eq(join(Cutscene.pending(st)), "2,3")

  -- Duplicate report from seat 1 is idempotent and does not change "skipped" to "done".
  local okDup, sDup = Cutscene.report(st, 1, "done", 103)
  eq(okDup, true); eq(sDup, "already")
  eq(st.states[1], "skipped")

  local wire = Cutscene.wire(st, 105, 7)
  eq(wire.id, 1); eq(wire.kind, "BossIntro"); eq(wire.left, 55)
  eq(wire.states[1], "skipped"); eq(wire.states[2], "watching"); eq(wire.states[3], "watching")
  eq(Cutscene.wire(st, 105, 8), nil, "different room inst gets nil")

  local line = Cutscene.line(st)
  eq(line:match("active=(%S+)"), "true")
  eq(line:match("id=(%S+)"), "1")
  eq(line:match("kind=(%S+)"), "BossIntro")
  eq(line:match("watching=(%S+)"), "2,3")
  eq(line:match("skipped=(%S+)"), "1")
  eq(line:match("done=(%S+)"), "none")

  -- Seat 2 reports done -> seat 3 still watching.
  local ok2, s2 = Cutscene.report(st, 2, "done", 106)
  eq(ok2, true); eq(s2, "done"); eq(st.active, true); eq(join(Cutscene.pending(st)), "3")

  -- Seat 3 reports done -> immediate all_done release.
  local ok3, s3 = Cutscene.report(st, 3, "done", 108)
  eq(ok3, true); eq(s3, "all_done"); eq(st.active, false); eq(st.reason, "all_done")
  eq(join(Cutscene.pending(st)), "")
  eq(Cutscene.wire(st, 108, 7), nil)
  local doneLine = Cutscene.line(st)
  eq(doneLine:match("active=(%S+)"), "false")
  eq(doneLine:match("reason=(%S+)"), "all_done")
  eq(doneLine:match("done=(%S+)"), "2,3")
  eq(doneLine:match("skipped=(%S+)"), "1")
  eq(doneLine:match("holds=(%S+)"), "1")

  -- No online seats -> zero blocking.
  local id2, active2, reason2 = Cutscene.start(st, "StoryCutscene", {}, 200, 60)
  eq(id2, 2); eq(active2, false); eq(reason2, "no_guests"); eq(st.active, false)
end)

test("pure state machine: D080 offline exemption releases immediately when last watching seat drops", function()
  local st = Cutscene.new()
  Cutscene.start(st, "PhaseTransition", { 1, 2 }, 10, 60)
  Cutscene.report(st, 1, "skipped", 12)
  eq(st.active, true)
  eq(join(Cutscene.pending(st)), "2")
  -- Seat 2 disconnects -> only seat 1 remains online (already skipped) -> immediate release.
  local released, reason = Cutscene.syncOnline(st, { 1 }, 13)
  eq(released, true); eq(reason, "all_done"); eq(st.active, false); eq(st.reason, "all_done")
  eq(st.states[2], nil, "offline seat pruned from states")
end)

test("pure state machine: D079 timeout guard releases with reason=timeout and records missing seats", function()
  local st = Cutscene.new()
  Cutscene.start(st, "BossIntro", { 1, 2, 3 }, 50, 30)
  Cutscene.report(st, 1, "skipped", 55)
  eq(Cutscene.step(st, 79.9), false, "still active before timeout")
  eq(st.active, true)
  local released, reason = Cutscene.step(st, 80.0)
  eq(released, true); eq(reason, "timeout"); eq(st.active, false); eq(st.reason, "timeout")
  eq(join(st.missing), "2,3", "missing lists seats still watching at timeout")
  eq(Cutscene.line(st):match("reason=(%S+)"), "timeout")
  eq(Cutscene.line(st):match("missing=(%S+)"), "2,3")
end)

-- ----------------------------------------------------- 2. Protocol & Codec
test("protocol & codec: Messages.cutscene, snap2.room.cut, whitelist, localized rejection", function()
  eq(Connection.SEND.cutscene, "ready", "cutscene whitelisted in Client.SEND")

  local mSkip = Messages.cutscene(3, "skip")
  local mDone = Messages.cutscene(3, "done")
  eq(Messages.validCutscene(mSkip), true)
  eq(Messages.validCutscene(mDone), true)
  eq(Messages.validCutscene(assert(Codec.decode(Codec.encode(mSkip)))), true)
  eq(Messages.validCutscene(assert(Codec.decode(Codec.encode(mDone)))), true)
  eq(Messages.validCutscene({ t = "cutscene", id = 0, op = "skip" }), false, "id must be positive")
  eq(Messages.validCutscene({ t = "cutscene", id = 1.5, op = "skip" }), false, "id must be integer")
  eq(Messages.validCutscene({ t = "cutscene", id = 1, op = "skipped" }), false, "op must be done|skip")
  eq(Messages.validCutscene({ t = "cutscene", id = 1, op = "skip", seat = 2 }), false, "seat not on wire")

  -- Sparse seat map (e.g. seats 2 and 4 online) survives Codec and passes validation.
  local snap = Messages.snap2(5, 2.0, {
    name = "F_Boss01", inst = 3, exits = false, combat = true, sync = "running",
    cut = { id = 2, kind = "BossIntro", states = { [2] = "skipped", [4] = "watching" }, left = 48.5 },
  }, { 0, 1, 0, 2 }, {}, { false, false, false, false }, { false, "P2", false, "P4" })
  eq(Messages.validSnap2(snap), true)
  local rt = assert(Codec.decode(Codec.encode(snap)))
  eq(Messages.validSnap2(rt), true, "sparse states round-trip")
  eq(rt.room.cut.id, 2)
  eq(rt.room.cut.states[2], "skipped")
  eq(rt.room.cut.states[4], "watching")

  -- Reject localized strings or invalid state values.
  snap.room.cut.kind = "首领开场"
  eq(Messages.validSnap2(snap), false, "localized kind rejected")
  snap.room.cut.kind = "BossIntro"
  snap.room.cut.states[4] = "观看中"
  eq(Messages.validSnap2(snap), false, "localized state rejected")
  snap.room.cut.states[4] = "watching"
  snap.room.cut.states = {}
  eq(Messages.validSnap2(snap), false, "empty states rejected")
end)

-- ----------------------------------------------------- 3. Authority + Server + BossIntro + SeatBlock
local function header(length)
  return string.char(math.floor(length / 16777216), math.floor(length / 65536) % 256,
    math.floor(length / 256) % 256, length % 256)
end

local function frame(msg)
  local bytes = Codec.encode(msg)
  return header(#bytes) .. bytes
end

local function frames(data)
  local out, index = {}, 1
  while index + 3 <= #data do
    local a, b, c, d = data:byte(index, index + 3)
    local length = ((a * 256 + b) * 256 + c) * 256 + d
    out[#out + 1] = assert(Codec.decode(data:sub(index + 4, index + 3 + length)))
    index = index + 4 + length
  end
  return out
end

local function socketApi()
  local api = { queue = {}, now = 100 }
  function api.gettime() return api.now end
  function api.tcp()
    local listener = {}
    function listener:bind() return true end
    function listener:listen() return true end
    function listener:settimeout() return true end
    function listener:getsockname() return "127.0.0.1", 27780 end
    function listener:close() end
    function listener:accept()
      local client = table.remove(api.queue, 1)
      if client then return client end
      return nil, "timeout"
    end
    return listener
  end
  function api.connect(msg)
    local conn = { incoming = msg and frame(msg) or "", sent = "" }
    function conn:settimeout() return true end
    function conn:receive(n)
      if self.closed then return nil, "closed" end
      local bytes = self.incoming:sub(1, n)
      self.incoming = self.incoming:sub(#bytes + 1)
      if #bytes == n then return bytes end
      return nil, "timeout", bytes
    end
    function conn:send(data) self.sent = self.sent .. data; return #data end
    function conn:close() self.closed = true end
    function conn:read()
      local out = frames(self.sent)
      self.sent = ""
      return out
    end
    api.queue[#api.queue + 1] = conn
    return conn
  end
  return api
end

local function buildAuthorityWorld(timeout)
  local api = socketApi()
  local waiters = {}
  local hero1 = { ObjectId = 40001, Health = 50, MaxHealth = 50, InvulnerableFlags = {} }
  local hero2 = { ObjectId = 40002, Health = 50, MaxHealth = 50, InvulnerableFlags = {} }
  local boss = { ObjectId = 50001, Name = "Hecate", Health = 1000, MaxHealth = 1000, SpeedMultiplier = 1.0 }
  local room = { Name = "F_Boss01", Encounter = { Name = "BossHecate01", Completed = false } }
  local stock = {
    _worldTime = 10,
    GameState = {},
    SessionState = { MapLoads = 1 },
    SessionMapState = {},
    MapState = { OfferedExitDoors = {}, ActiveObstacles = {} },
    LootObjects = {},
    ActiveEnemies = { [50001] = boss },
    CurrentRun = { Hero = hero1, CurrentRoom = room },
    _props = {},
    _stops = {},
    _invuln = {},
    _inputBlocks = {},
    _timerBlocks = {},
    _aiStarted = 0,
    _attacks = 0,
  }
  for _, name in ipairs(WorldView.WRAPPED) do stock[name] = function() end end
  function stock.GetLocation() return { X = 100, Y = 200 } end
  function stock.IdExists() return true end
  function stock.OnProjectileCreation() end
  function stock.OnProjectileDeath() end
  function stock.IsInputAllowed() return next(stock._inputBlocks) == nil end
  function stock.AddInputBlock(args) if args and args.Name then stock._inputBlocks[args.Name] = true end end
  function stock.RemoveInputBlock(args) if args and args.Name then stock._inputBlocks[args.Name] = nil end end
  function stock.AddTimerBlock(_, name) stock._timerBlocks[name] = true end
  function stock.RemoveTimerBlock(_, name) stock._timerBlocks[name] = nil end
  function stock.SetInvulnerable(args) stock._invuln[args.Id] = true end
  function stock.SetVulnerable(args) stock._invuln[args.Id] = false end
  function stock.Stop(args) stock._stops[args.Id] = (stock._stops[args.Id] or 0) + 1 end
  function stock.Halt(args) stock._stops[args.Id] = (stock._stops[args.Id] or 0) + 1 end
  function stock.SetThingProperty(args)
    if args.Property == "ElapsedTimeMultiplier" then
      if args.DestinationId then stock._props[args.DestinationId] = args.Value end
      if args.AllProjectiles then stock._props.AllProjectiles = args.Value end
      if args.DestinationNames then stock._props.EnemyTeam = args.Value end
    end
  end
  function stock.wait() coroutine.yield() end
  function stock.waitUntil(name)
    local co = coroutine.running()
    waiters[name] = waiters[name] or {}
    waiters[name][#waiters[name] + 1] = co
    coroutine.yield()
  end
  function stock.notifyExistingWaiters(name)
    local list = waiters[name]
    if not list then return end
    waiters[name] = nil
    for _, co in ipairs(list) do
      if coroutine.status(co) == "suspended" then
        local ok, err = coroutine.resume(co)
        if not ok then error(err, 0) end
      end
    end
  end
  function stock.thread(fn, ...)
    local co = coroutine.create(fn)
    local ok, err = coroutine.resume(co, ...)
    if not ok then error(err, 0) end
    return co
  end
  function stock.SetupAI(enemy) stock._aiStarted = stock._aiStarted + 1; enemy.AIBehavior = "BossAI" end
  function stock.DoAttack() stock._attacks = stock._attacks + 1 end
  function stock.AIWait() end
  function stock.BossIntro()
    stock.AddInputBlock({ Name = "BossIntro" })
    stock.thread(stock.SetupAI, boss)
    stock.RemoveInputBlock({ Name = "BossIntro" })
  end

  env.rom.game = stock
  env.config.cutsceneTimeout = timeout or 60
  local session = Session.new("serve", 4)
  local game = Game.new(session)
  game.inputSequences = {}
  game._pushed = {}
  game.roomLoad = { room = room, name = room.Name, generation = 1, mapState = stock.SessionMapState,
    run = stock.CurrentRun, encounters = {}, encounterSerial = 0 }
  local roomInst = Util.roomInstance(game, game.roomLoad)
  function game:ActiveRoom() return room end
  function game:LoadedRoom() return self.roomLoad end
  function game:StockHero() return hero1 end
  function game:SeatHero(seat) return seat == 1 and hero1 or (seat == 2 and hero2 or nil) end
  function game:SeatOfHero(u) return u == hero1 and 1 or (u == hero2 and 2 or nil) end
  function game:PushInput(seat, frame) game._pushed[#game._pushed + 1] = { seat = seat, frame = frame }; return true end
  function game:ReadActors()
    local heroes = {}
    for s, slot in pairs(self.session.slots) do
      if Session.slotOnline(slot) then
        local h = self:SeatHero(s)
        if h then heroes[#heroes + 1] = { id = h.ObjectId, kind = "_PlayerUnit", x = 10 * s, y = 20, hp = h.Health, maxHp = h.MaxHealth, alive = true, playerId = s, facing = 0 } end
      end
    end
    return {
      heroes = heroes,
      enemies = { { id = boss.ObjectId, kind = "Hecate", x = 500, y = 500, hp = boss.Health, maxHp = boss.MaxHealth, alive = true, facing = 180 } },
      room = { id = roomInst, name = room.Name, exitsUnlocked = false, leaving = false, encounter = { id = 1, name = "BossHecate01", completed = false } },
    }
  end

  local server = assert(Server.live(api, 27780, game))
  game:InstallHooks()
  return server, api, game, stock, hero1, hero2, boss
end

local function lastSnap2(conn)
  local last
  for _, msg in ipairs(conn:read()) do if msg.t == "snap2" then last = msg end end
  return last
end

test("authority integration: BossIntro holds SetupAI, freezes enemies, blocks all seat inputs, releases on skip+done", function()
  local server, api, game, stock, hero1, hero2, boss = buildAuthorityWorld(60)
  local p1 = api.connect(Messages.hello("Alice", nil, 2))
  local p2 = api.connect(Messages.hello("Bob", nil, 2))
  assert(server:step())
  p1:read(); p2:read()

  -- Run retail BossIntro inside a coroutine (as StartRoom does).
  local co = coroutine.create(function() stock.BossIntro({}, {}) end)
  assert(coroutine.resume(co))
  eq(coroutine.status(co), "suspended", "BossIntro held by cutscene barrier")
  eq(game:CutsceneBarrierActive(), true)
  eq(stock._aiStarted, 0, "SetupAI held until cutscene barrier releases")
  eq(stock._props[boss.ObjectId], 0.0, "boss frozen (ElapsedTimeMultiplier=0)")
  eq(stock._props.EnemyTeam, 0.0, "EnemyTeam frozen")
  eq(stock._props.AllProjectiles, 0.0, "projectiles frozen")
  eq(hero1.InvulnerableFlags.H2TCutsceneBarrier, true, "hero 1 invulnerable")
  eq(hero2.InvulnerableFlags.H2TCutsceneBarrier, true, "hero 2 invulnerable")
  eq(stock._invuln[hero1.ObjectId], true)
  eq(stock._invuln[hero2.ObjectId], true)
  eq(stock.IsInputAllowed(), false, "IsInputAllowed false while locked")

  -- SeatInputBlock stops both seats and neutralizes submitted input.
  local blk1 = game:SeatInputBlock(1)
  local blk2 = game:SeatInputBlock(2)
  eq(blk1 ~= nil and blk1.stop == true and blk1.reasons.cutsceneBarrier == true, true, "seat 1 blocked by cutsceneBarrier")
  eq(blk2 ~= nil and blk2.stop == true and blk2.reasons.cutsceneBarrier == true, true, "seat 2 blocked by cutsceneBarrier")
  assert(game:SubmitInput(1, 1, { moveX = 1, moveY = -1, buttons = 7 }))
  local pushed = game._pushed[#game._pushed].frame
  eq(pushed.moveX, 0, "blocked moveX neutralized")
  eq(pushed.moveY, 0, "blocked moveY neutralized")
  eq(pushed.buttons, 0, "blocked buttons neutralized")

  -- Step server -> snap2 carries room.cut and hud.blk="cutsceneBarrier".
  assert(server:step())
  local snap1 = lastSnap2(p1)
  eq(snap1.room.cut.id, 1); eq(snap1.room.cut.kind, "BossIntro")
  eq(snap1.room.cut.states[1], "watching"); eq(snap1.room.cut.states[2], "watching")
  eq(snap1.hud[1].blk[1], "cutsceneBarrier")

  -- Seat 1 sends skip -> barrier stays active, enemies still frozen, both seats still blocked.
  p1.incoming = frame(Messages.cutscene(1, "skip"))
  assert(server:step())
  eq(coroutine.status(co), "suspended", "still held while seat 2 watches")
  eq(game:CutsceneBarrierActive(), true)
  eq(stock._aiStarted, 0, "boss AI still held after only seat 1 skipped")
  local snapAfterSkip = lastSnap2(p1)
  eq(snapAfterSkip.room.cut.states[1], "skipped")
  eq(snapAfterSkip.room.cut.states[2], "watching")

  -- Seat 2 sends done -> immediate release, SetupAI resumes, world lock restored!
  p2.incoming = frame(Messages.cutscene(1, "done"))
  assert(server:step())
  eq(game:CutsceneBarrierActive(), false)
  eq(coroutine.status(co), "dead", "BossIntro resumed cleanly")
  eq(stock._aiStarted, 1, "SetupAI woke and started after release")
  eq(stock._props[boss.ObjectId], 1.0, "boss unfrozen")
  eq(stock._props.EnemyTeam, 1.0, "EnemyTeam unfrozen")
  eq(stock._props.AllProjectiles, 1.0, "projectiles unfrozen")
  eq(hero1.InvulnerableFlags.H2TCutsceneBarrier, nil, "hero 1 vulnerability restored")
  eq(hero2.InvulnerableFlags.H2TCutsceneBarrier, nil, "hero 2 vulnerability restored")
  eq(stock._invuln[hero1.ObjectId], false)
  eq(stock._invuln[hero2.ObjectId], false)
  eq(game:SeatInputBlock(1), nil, "seat 1 input block cleared")
  eq(game:SeatInputBlock(2), nil, "seat 2 input block cleared")
  eq(stock.IsInputAllowed(), true, "IsInputAllowed restored")
  assert(game:SubmitInput(2, 1, { moveX = 1, moveY = 0, buttons = 1 }))
  eq(game._pushed[#game._pushed].frame.moveX, 1, "input flows freely after release")
  eq(lastSnap2(p1).room.cut, nil, "snap2.room.cut cleared")
end)

test("authority integration: D080 disconnect releases live barrier & console command shares same path (D037)", function()
  local server, api, game, stock, hero1, hero2, boss = buildAuthorityWorld(60)
  local p1 = api.connect(Messages.hello("Alice", nil, 2))
  local p2 = api.connect(Messages.hello("Bob", nil, 2))
  assert(server:step())
  p1:read(); p2:read()

  -- Start via console command (D037).
  local console = Console.new(game.session)
  local handlers = Menu.handlers(game, 1, env.config)
  local startReply = Console.execute(console, "cutscene start StoryCutscene", handlers)
  assert(startReply:find("OK cutscene start id=1 kind=StoryCutscene active=true", 1, true), startReply)
  eq(game:CutsceneBarrierActive(), true)

  -- Seat 1 skips via CLI.
  local skipReply = Console.execute(console, "cutscene skip 1", handlers)
  assert(skipReply:find("OK cutscene skip seat=1 status=skipped", 1, true), skipReply)
  eq(game:CutsceneBarrierActive(), true)

  -- Seat 2 disconnects -> UpdateCutsceneBarrier releases immediately without blocking Seat 1!
  p2:close()
  assert(server:step())
  game:UpdateCutsceneBarrier()
  eq(game:CutsceneBarrierActive(), false, "released immediately after seat 2 disconnected")
  eq(game.cutsceneBarrier.reason, "all_done")
  eq(stock._props[boss.ObjectId], 1.0, "boss unfrozen after offline release")
  eq(game:SeatInputBlock(1), nil, "seat 1 input restored after offline release")

  -- Solo / no live server: BossIntro never holds.
  game.roomSyncClock = nil
  local coSolo = coroutine.create(function() stock.BossIntro({}, {}) end)
  assert(coroutine.resume(coSolo))
  eq(coroutine.status(coSolo), "dead", "no live server -> zero blocking")
end)

-- ----------------------------------------------------- 4. Guest UI, D065, Hot Reload, D040 Gate
local function mockGuestGame(lang)
  local nextId = 95000
  local alive, texts, waiters, notifyResults = {}, {}, {}, {}
  local g = {
    ScreenCenterX = 960, ScreenCenterY = 540,
    NotifyResultsTable = notifyResults,
    SessionState = {}, SessionMapState = {}, GameState = {},
    MapState = { ActiveObstacles = {}, RoomRequiredObjects = {} },
    CurrentRun = { Hero = { ObjectId = 40000, Health = 50, MaxHealth = 50, InvulnerableFlags = {} }, CurrentRoom = { Name = "F_Boss01" }, RoomHistory = {}, RoomCreations = {} },
    _alive = alive, _texts = texts,
  }
  g.GetLanguage = function() return lang or "en" end
  g.CreateScreenObstacle = function(args)
    nextId = nextId + 1
    alive[nextId] = { Name = args.Name, Animation = args.Animation, Group = args.Group, X = args.X, Y = args.Y }
    return nextId
  end
  g.IdExists = function(args) return args and args.Id and alive[args.Id] ~= nil or false end
  g.Destroy = function(args)
    if args and args.Id then alive[args.Id] = nil; texts[args.Id] = nil end
  end
  g.CreateTextBox = function(args) if args and args.Id then texts[args.Id] = args end end
  g.DestroyTextBox = function(args) if args and args.Id then texts[args.Id] = nil end end
  g.UseableOn = function(args) if args and args.Id and alive[args.Id] then alive[args.Id].useable = true end end
  g.PlaySound = function() end
  g.GetLocation = function() return { X = 100, Y = 200 } end
  g.GetIdsByType = function() return {} end
  g.thread = function(fn)
    local co = coroutine.create(fn)
    assert(coroutine.resume(co))
  end
  g.NotifyOnInteract = function(args) waiters[args.Notify] = { ids = args.Ids } end
  g.waitUntil = function(notify)
    waiters[notify] = waiters[notify] or {}
    waiters[notify].co = coroutine.running()
    coroutine.yield()
  end
  g._triggerInteract = function(notify, hitId)
    local w = assert(waiters[notify], "no waiter " .. tostring(notify))
    notifyResults[notify] = hitId
    local co = w.co; w.co = nil
    assert(coroutine.resume(co))
  end
  g._aliveCount = function()
    local n = 0; for _ in pairs(alive) do n = n + 1 end; return n
  end
  for _, list in ipairs({ Gate.REJECT, Gate.LOAD_REJECT, Gate.PLATFORM, Gate.PERSIST }) do
    for _, fnName in ipairs(list) do if g[fnName] == nil then g[fnName] = function() end end end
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

test("guest cutscene view: zh-CN & en prompts, skip button click -> Client:cutscene, waiting names teammate, clean teardown + D040 gate", function()
  for _, lang in ipairs({ "zh-CN", "en" }) do
    local g = mockGuestGame(lang)
    local gate = Gate.new()
    Gate.install(gate, g, "load")

    local sent = {}
    local view = View.new()
    view.cutscene = function(id, op) sent[#sent + 1] = { id = id, op = op }; return true end

    inLanguage(lang, function()
      Gate.follow(g, "F_Boss01", 5, view.stream)
      Gate.bind(g, "F_Boss01", 5, view.stream)

      -- 1. Both seats watching -> skip button shown + 0/2 progress.
      local snap1 = Messages.snap2(10, 1.0, {
        name = "F_Boss01", inst = 5, exits = false, combat = true, sync = "running",
        cut = { id = 4, kind = "BossIntro", states = { [1] = "watching", [2] = "watching" }, left = 58.0 },
      }, { 0, 0 }, {}, { { hp = 50, mhp = 50, mp = 0, mmp = 0 }, { hp = 50, mhp = 50, mp = 0, mmp = 0 } }, { "Alice", "Bob" })
      View.snapshot(view, snap1, 1.0)
      View.update(view, g, 1.5, 1, 40000, "F_Boss01")
      eq(view.cutsceneView.shown, true)
      eq(view.cutsceneView.phase, "watching")
      eq(view.cutsceneView.skipBtnId ~= nil, true, "skip button created")

      -- Click Skip Cutscene button via NotifyOnInteract -> calls Client:cutscene(4, "skip").
      g._triggerInteract(view.cutsceneView.notifyName, view.cutsceneView.skipBtnId)
      eq(#sent, 1); eq(sent[1].id, 4); eq(sent[1].op, "skip")

      -- 2. Authority broadcasts seat 1 skipped, seat 2 still watching -> skip button removed, waiting banner names Bob (1/2).
      local snap2 = Messages.snap2(11, 2.0, {
        name = "F_Boss01", inst = 5, exits = false, combat = true, sync = "running",
        cut = { id = 4, kind = "BossIntro", states = { [1] = "skipped", [2] = "watching" }, left = 57.0 },
      }, { 0, 0 }, {}, { { hp = 50, mhp = 50, mp = 0, mmp = 0 }, { hp = 50, mhp = 50, mp = 0, mmp = 0 } }, { "Alice", "Bob" })
      View.snapshot(view, snap2, 2.0)
      View.update(view, g, 2.5, 1, 40000, "F_Boss01")
      eq(view.cutsceneView.phase, "waiting")
      eq(view.cutsceneView.skipBtnId, nil, "skip button destroyed after skipping")
      local statusText = g._texts[view.cutsceneView.ids.status].RawText
      if lang == "zh-CN" then
        eq(statusText, "正在等待 Bob 结束过场动画（1/2）")
      else
        eq(statusText, "Waiting for Bob to finish cutscene (1/2)")
      end

      -- Verify view-status.txt readback line format.
      local lines = {}
      CutsceneView.lines(view.cutsceneView, g, lines)
      eq(lines[1]:match("^cutscene id=4 kind=BossIntro own=skipped watching=2 ") ~= nil, true, lines[1])

      -- Legacy ImGui draw shells removed in D102 Bucket A.
      eq(GuestUi.draw, nil, "GuestUi.draw removed")
      eq(CutsceneView.draw, nil, "CutsceneView.draw removed")

      -- 3. Barrier released (room.cut == nil) -> all obstacles cleanly destroyed.
      local snap3 = Messages.snap2(12, 3.0, {
        name = "F_Boss01", inst = 5, exits = false, combat = true, sync = "running",
      }, { 0, 0 }, {}, { { hp = 50, mhp = 50, mp = 0, mmp = 0 }, { hp = 50, mhp = 50, mp = 0, mmp = 0 } }, { "Alice", "Bob" })
      View.snapshot(view, snap3, 3.0)
      View.update(view, g, 3.5, 1, 40000, "F_Boss01")
      eq(view.cutsceneView.shown, false)
      eq(view.cutsceneView.phase, "none")
      eq(g._aliveCount(), 0, "all cutscene UI obstacles destroyed on release")
    end)

    eq(view.errors or 0, 0)
    eq(view.cutsceneView.errors, 0)
    eq(GateStatus.total(gate, Gate.PERSIST), 0, "D040 persist == 0")
    eq(GateStatus.total(gate, Gate.PLATFORM), 0, "D040 platform == 0")
    eq(GateStatus.total(gate, Gate.REJECT), 0, "D040 reject == 0")
    Gate.uninstall(gate, g)
  end
end)

test("D093 exit channel isolation: combat/movement blocked without AddInputBlock swallowing skip button on guest", function()
  local g = mockGuestGame("zh-CN")
  local calls = { addInput = 0, combatOff = 0, moveOff = 0, combatClear = 0, moveOn = 0 }
  g.AddInputBlock = function() calls.addInput = calls.addInput + 1 end
  g.RemoveInputBlock = function() end
  g.ToggleCombatControl = function(_, enabled) if not enabled then calls.combatOff = calls.combatOff + 1 end end
  g.ClearCombatControlBlock = function() calls.combatClear = calls.combatClear + 1 end
  g.TogglePlayerMove = function(enabled) if not enabled then calls.moveOff = calls.moveOff + 1 else calls.moveOn = calls.moveOn + 1 end end
  g.Teleport = function() end

  local view = View.new()
  local own = Own.new({})
  local skipped = 0
  view.cutscene = function(id, op) if id == 9 and op == "skip" then skipped = skipped + 1 end; return true end

  inLanguage("zh-CN", function()
    Gate.follow(g, "F_Boss01", 8, view.stream)
    Gate.bind(g, "F_Boss01", 8, view.stream)
    local snapCut = Messages.snap2(1, 1.0, {
      name = "F_Boss01", inst = 8, exits = false, combat = true, sync = "running",
      cut = { id = 9, kind = "BossIntro", states = { [1] = "watching", [2] = "watching" }, left = 55 },
    }, { 0, 0 }, { { k = "8:1", c = "hero", s = 1, x = 100, y = 200 } },
      { { hp = 50, mhp = 50, mp = 0, mmp = 0, blk = { "cutsceneBarrier" } }, { hp = 50, mhp = 50, mp = 0, mmp = 0, blk = { "cutsceneBarrier" } } },
      { "Alice", "Bob" })
    View.snapshot(view, snapCut, 1.0)
    View.update(view, g, 1.2, 1, 40000, "F_Boss01")
    Own.frame(own, g, 1.2, snapCut, 1, 40000, false, view)

    -- Combat & movement are locked on the guest, WITHOUT AddInputBlock swallowing the UI skip button!
    eq(own.blockMode, "combat", "combat-only block mode during cutscene barrier")
    eq(calls.addInput, 0, "AddInputBlock NOT called while cutscene skip button is active")
    eq(calls.combatOff, 1, "ToggleCombatControl disabled combat controls")
    eq(calls.moveOff, 1, "TogglePlayerMove disabled movement")

    -- Skip button click channel works cleanly while combat/movement is locked.
    g._triggerInteract(view.cutsceneView.notifyName, view.cutsceneView.skipBtnId)
    eq(skipped, 1, "skip button click reached Client:cutscene without being swallowed")

    -- Release barrier -> combat/movement controls cleanly restored.
    local snapFree = Messages.snap2(2, 2.0, {
      name = "F_Boss01", inst = 8, exits = false, combat = true, sync = "running",
    }, { 0, 0 }, { { k = "8:1", c = "hero", s = 1, x = 100, y = 200 } },
      { { hp = 50, mhp = 50, mp = 0, mmp = 0 }, { hp = 50, mhp = 50, mp = 0, mmp = 0 } },
      { "Alice", "Bob" })
    View.snapshot(view, snapFree, 2.0)
    View.update(view, g, 2.2, 1, 40000, "F_Boss01")
    Own.frame(own, g, 2.2, snapFree, 1, 40000, false, view)
    eq(own.blockMode, nil, "combat block cleared on release")
    eq(calls.combatClear, 1, "ClearCombatControlBlock restored combat controls")
    eq(calls.moveOn, 1, "TogglePlayerMove restored movement")
  end)
end)

test("hot-reload compatibility: View.migrate adds cutsceneView to an older view state", function()
  local legacy = View.new()
  legacy.cutsceneView = nil
  local added = View.migrate(legacy)
  eq(added >= 1, true, "migrate added missing cutsceneView")
  eq(type(legacy.cutsceneView), "table")
  eq(legacy.cutsceneView.phase, "none")
end)

test("B13 + Bucket C: resolveAutoCutscenes derives EnemyData transitions and world lock routes through seat_block", function()
  local CutsceneHack = env.import("hack/cutscene.lua")
  local derived = CutsceneHack.resolveAutoCutscenes({
    EnemyData = {
      CustomBoss = {
        AIStages = {
          { TransitionFunction = "CustomBossPhaseTwo" },
          { ThreadedEvents = { { FunctionName = "CustomStageTransitionEM" } } },
        },
      },
    },
  })
  eq(derived.BossIntro, "BossIntro")
  eq(derived.CustomBossPhaseTwo, "PhaseTransition")
  eq(derived.CustomStageTransitionEM, "PhaseTransition")

  -- Route cutscene AddInputBlock/RemoveInputBlock through SeatBlockNamedEntry.
  local server, api, game, stock, hero1, hero2 = buildAuthorityWorld(60)
  local p1 = api.connect(Messages.hello("Alice", nil, 2))
  local p2 = api.connect(Messages.hello("Bob", nil, 2))
  assert(server:step())
  p1:read(); p2:read()
  -- Activate seatContext so SeatBlock records all-seat input blocks.
  game.seatContext = { seats = { [1] = hero1, [2] = hero2 }, seatOf = { [hero1] = 1, [hero2] = 2 }, run = stock.CurrentRun }
  local id, active = game:StartCutsceneBarrier("BossIntro", 60)
  eq(active, true)
  local sb = game:SeatBlockState()
  eq(sb.all["input:" .. CutsceneHack.BLOCK_NAME], true, "cutscene input block recorded in seat_block all-seat map")
  local blk = game:SeatInputBlock(1)
  eq(blk.reasons.cutsceneBarrier, true)
  eq(blk.reasons["stock:" .. CutsceneHack.BLOCK_NAME], true)
  eq(blk.first, "cutsceneBarrier", "cutsceneBarrier remains leading reason")
  -- Releasing the barrier clears seat_block holding cleanly.
  assert(game:CutsceneReport(1, id, "done", 10))
  assert(game:CutsceneReport(2, id, "done", 10))
  eq(sb.all["input:" .. CutsceneHack.BLOCK_NAME], nil, "seat_block holding cleared on barrier release")
  eq(game:SeatInputBlock(1), nil)
end)

print(("cutscene_barrier: %d passed, %d failed"):format(passed, failures))
if failures > 0 then os.exit(1) end
