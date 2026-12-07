-- Per-seat retail input blocks (combat-risk M1/R2/O5, P7, hack/seat_block.lua)
-- on the installed retail scripts: Main.lua's scheduler (thread, wait,
-- update), InteractLogic.lua / UILogic.lua (TogglePlayerMove,
-- ToggleCombatControl, ClearCombatControlBlock, FreezePlayerUnit,
-- UnfreezePlayerUnit), EnemyAILogic.lua PolyphemusPickup,
-- PresentationBiomeN.lua's grab presentations, EffectLogic.lua
-- MatiHypnosisApply/Clear, CombatLogic.lua CheckLastStand and CleanupEnemy,
-- CombatPresentation.lua GenericBossKillPresentation run unchanged. The engine
-- is a fixture that keeps the named blocks, ToggleMove and ToggleControl of
-- its one player. H2T is the real hack/game.lua with the seat context on.
--   arg[1] = installed Content/Scripts
local scripts = assert(arg[1], "pass the installed Content/Scripts directory")
local function noop() end
local loading = true
local function auto()
  return setmetatable({}, { __index = function(t, k) local v = auto(); rawset(t, k, v); return v end, __call = noop })
end
local stock = setmetatable({}, { __index = function(t, key)
  if key:match("^On%u") then return noop end -- engine trigger registration
  if _G[key] ~= nil then return _G[key] end
  if key:match("^%u") then local v = auto(); rawset(t, key, v); return v end
end })
stock._G, stock.Import = stock, noop
stock.Color = setmetatable({}, { __index = function() return {} end })
stock.ToLookup = function(list)
  local lookup = {}
  for _, value in ipairs(list) do lookup[value] = true end
  return lookup
end
stock._istool = function() return false end
stock._isdebug = function() return false end
stock.GetConfigOptionValue = function() return false end
for _, script in ipairs({ "UtilityLogic", "UIData", "InteractLogic", "UILogic", "EffectLogic", "PresentationBiomeN",
    "EnemyAILogic", "CombatLogic", "CombatPresentation", "Main" }) do
  assert(loadfile(scripts .. "/" .. script .. ".lua", "t", stock))()
end
loading = false

-- The engine's one player: named input blocks (IsInputAllowed), ToggleMove, ToggleControl.
local engine = { blocks = {}, move = true, controls = {}, calls = {} }
local function engineCall(what) engine.calls[#engine.calls + 1] = what end
stock.AddInputBlock = function(args) engineCall("add:" .. args.Name); engine.blocks[args.Name] = true end
stock.RemoveInputBlock = function(args)
  if args.All then engine.blocks = {}; engineCall("removeAll") return end
  engineCall("remove:" .. args.Name); engine.blocks[args.Name] = nil
end
stock.IsInputAllowed = function() return next(engine.blocks) == nil end
stock.ToggleMove = function(args) engineCall("move:" .. tostring(args.Enabled)); engine.move = args.Enabled end
stock.ToggleControl = function(args)
  local names = type(args.Names) == "table" and args.Names or { args.Names }
  for _, name in ipairs(names) do engine.controls[name] = args.Enabled end
  engineCall("control:" .. table.concat(names, "+") .. ":" .. tostring(args.Enabled))
end
local function engineState()
  local blocks, controls = {}, {}
  for name in pairs(engine.blocks) do blocks[#blocks + 1] = name end
  for name, on in pairs(engine.controls) do if on == false then controls[#controls + 1] = name end end
  table.sort(blocks); table.sort(controls)
  return table.concat(blocks, ",") .. "|move=" .. tostring(engine.move) .. "|off=" .. table.concat(controls, ",")
end

-- Retail-ready seat heroes (seat_context.lua Ctx.ready).
local function hero(id)
  return { ObjectId = id, Name = "PlayerUnit", Health = 30, MaxHealth = 30, Mana = 50, MaxMana = 100, UntargetableFlags = {}, Traits = {},
    TraitDictionary = {}, HeroTraitValuesCache = {}, InvulnerableFlags = {}, ImmuneToForceFlags = {}, PhasingFlags = {},
    IncomingDamageModifiers = {}, LastStands = {} }
end
local host, guest = hero(40000), hero(1000002)
local room = { Name = "N_Boss01", Encounter = { Name = "BossTest" }, ZoomFraction = 1.0, LastStandsUsed = {} }
local run = { Hero = host, CurrentRoom = room, ExpiredKeepsakes = {} }
stock.CurrentRun = run
stock.GameState = {}
stock.SessionState = { MapLoads = 1 }
-- Retail per-map state: a missing field is an empty table (presentation bookkeeping).
local function newMap()
  return setmetatable({ RequirementChecksThisFrame = 0, SecondaryEffectsThisFrame = 0, ElapsedTimeMultiplierIgnores = {},
    PlayerControlBlocks = {}, PlayerMoveBlocks = {} }, { __index = function(t, k) local v = {}; rawset(t, k, v); return v end })
end
stock.SessionMapState = newMap()
stock.MapState = {}
stock.ActiveScreens, stock.ActiveEnemies = {}, {}
stock.EffectData = { PolyphemusPlayerGrab = { EffectData = {} } }
stock.GlobalVoiceLines = {}
stock.EncounterData = { BossTest = {} }
stock.RecordEncounterClearStats = noop
stock.GetHeroTrait = function() return nil end
stock.HasHeroTraitValue = function() return false end
stock.GetTotalHeroTraitValue = function() return 0 end
stock.GetHeroTraitValues = function() return {} end
stock.GetFarthest = function() return nil end
stock.GetClosest = function() return nil end
stock.SetThreadWait = function() return false end
stock.RandomChance = function() return false end
stock.Damage = noop -- the seat context install needs the global
stock.GetAngle = function() return 0 end
stock.GetAngleBetween = function() return 0 end
stock.IsWithinDistance = function() return true end
stock.IsInvulnerable = function() return false end
stock.LeaveRoom = function()
  stock.AddInputBlock({ Name = "LeaveRoom" })
  stock.wait(0.05)
  stock.RemoveInputBlock({ Name = "LeaveRoom" })
end
stock.DebugPrint = function(args) if os.getenv("H2T_DEBUG") then print("DebugPrint", args and args.Text) end end

-- The H2T authority: seat 1 = the retail unit (stock seat), seat 2 bound to `guest`, seat context on.
local config = { seatContext = "on", exitVoteSeconds = 30 }
local env = setmetatable({ config = config, rom = { game = stock, log = { warning = error, info = noop }, data = {
  h2t_guest_capacity = true, h2t_guest_actor = function(seat)
    if seat == 2 then return { actor = guest, id = guest.ObjectId, load = 1 } end
  end,
} } }, { __index = _G })
local modules = {}
function env.import(path)
  if not modules[path] then
    local file = path:match("^kit/(.*)$") or path:match("^test/(.*)$")
    modules[path] = assert(loadfile(file and ("kit/" .. file) or ("src/" .. path), "t", env))()
  end
  return modules[path]
end
local Session = env.import("protocol/session.lua")
local Hooks = env.import("hack/hooks.lua")
local Ctx = env.import("hack/seat_context.lua")
local Route = env.import("hack/input_route.lua")
local Probe = env.import("kit/seat_block.lua")
local session = Session.new("serve")
assert(Session.join(session, "Host") == 1)
local Game = env.import("hack/game.lua")
local game = Game.new(session)
for k, f in pairs(Probe.methods) do game[k] = f end
assert(Session.join(session, "Guest2", 2))
game.guestInputs = { [2] = { seatId = 2, actor = guest, id = guest.ObjectId, hero = host, room = room, load = 1,
  slot = session.slots[2], session = session } }
function game:ActiveRoom() return room end
-- What reaches each seat's channel (the sampler itself is native).
local pushed = {}
function game:PushInput(seat, frame) pushed[seat] = frame; return true end
game:Install()
game:RefreshSeatContext()
assert(game:BoundGuestUnit(2) == guest, "fixture: guest not bound")
assert(Ctx.active(game:SeatContext()), "fixture: seat context on")

local failures, passed = 0, 0
local function test(name, fn)
  local ok, err = xpcall(fn, debug.traceback)
  if ok then passed = passed + 1; print("ok   " .. name)
  else failures = failures + 1; print("FAIL " .. name .. "\n" .. tostring(err)) end
end
local function eq(a, b, what) if a ~= b then error(("%s: expected %s, got %s"):format(what, tostring(b), tostring(a)), 2) end end

local function frame(dt)
  local t = (stock._worldTime or 0) + (dt or 1 / 30)
  stock.update(t, t)
  game:RefreshSeatContext()
end
local function frames(seconds) for _ = 1, math.ceil(seconds * 30) do frame() end end

-- A retail task of `seat` (the P5 AI task of an enemy aiming at it, an
-- engine trigger naming it): started in its context.
local function seatTask(seat, fn, ...)
  local args = table.pack(...)
  Ctx.scoped(game:SeatContext(), run, game:SeatHero(seat), stock.thread, function() fn(table.unpack(args, 1, args.n)) end)
end
-- A seat's reasons, sorted ("" when free).
local function reasons(seat)
  local block = game:SeatInputBlock(seat)
  if not block then return "" end
  local list = {}
  for name in pairs(block.reasons) do list[#list + 1] = name end
  table.sort(list)
  return table.concat(list, ",")
end
-- Evaluate a seat's move + cast intent under SeatInputBlock (D137 Layer-1 Phi).
local Phi = env.import("input/phi.lua")
local function submit(seat)
  local base = {
    move = { x = 1, y = 0 },
    aimAngle = 0,
    holds = { cast = true },
    actions = { { kind = "attack_tap", slot = "cast" } },
  }
  local out = Route.blockIntent(game:SeatInputBlock(seat), base)
  local atk = (#(out.actions or {}) > 0) and 1 or 0
  return ("%d,%d,%d"):format(out.move.x, out.move.y, atk)
end
local function inSeat(seat, fn, ...) return Ctx.scoped(game:SeatContext(), run, game:SeatHero(seat), fn, ...) end
local function reset()
  local st = game:SeatBlockState()
  st.seats, st.all = {}, {}
  engine.blocks, engine.move, engine.controls, engine.calls = {}, true, {}, {}
  stock.SessionMapState.PlayerControlBlocks, stock.SessionMapState.PlayerMoveBlocks = {}, {}
end

test("hooks: one layer per block primitive and gameplay flow entry (zero visual hooks, D137 V-05), after hot reload too", function()
  local names = { "AddInputBlock", "RemoveInputBlock", "TogglePlayerMove", "ToggleCombatControl", "ClearCombatControlBlock",
    "AddControlBlock", "RemoveControlBlock", "IsInputAllowed", "thread", "LeaveRoom" }
  local before = {}
  for _, name in ipairs(names) do
    eq(Hooks.depth(game:Hooks(), stock, name), 1, name .. " one layer")
    before[name] = stock[name]
  end
  eq(Hooks.depth(game:Hooks(), stock, "GenericBossKillPresentation"), 0, "D137 V-05: visual presentation never hooked")
  local class = getmetatable(game).__index
  for _ = 1, 3 do
    setmetatable(game, { __index = setmetatable({}, { __index = class }) })
    game:RefreshHooks()
  end
  for _, name in ipairs(names) do
    eq(Hooks.depth(game:Hooks(), stock, name), 1, name .. " one layer after reloads")
    eq(stock[name], before[name], name .. " same dispatcher")
  end
  eq(table.concat(Hooks.chain(game:Hooks(), "AddInputBlock"), ","), "seatBlock", "only the per-seat block (D075 stage 2: the dialogue no longer hooks engine blocks)")
end)

test("O5 grab of seat 2 (retail PolyphemusPickup + grab presentations): seat 1 moves, the engine is untouched", function()
  reset()
  local polyphemus = { ObjectId = 600, Name = "Polyphemus", AIThreadName = "AI600", ActiveInputBlocks = {} }
  stock.ActiveEnemies[600] = polyphemus
  seatTask(2, stock.PolyphemusPickup, polyphemus, { TargetId = guest.ObjectId, AIPickupDuration = 3.5 })
  -- The effect trigger names seat 2 (Victim): its apply presentation runs in seat 2's context.
  seatTask(2, stock.PolyphemusPlayerGrabApplyPresentation, { Victim = guest }, {})
  frames(0.4) -- BeginPickupDuration
  eq(reasons(2), "stock:PolyphemusPlayerGrab,stock:PolyphemusPlayerPreGrab", "seat 2 blocked")
  eq(reasons(1), "", "seat 1 free")
  eq(engineState(), "|move=true|off=", "the engine player (seat 1's) is not blocked")
  eq(submit(1), "1,0,1", "seat 1's move and attack reach its channel")
  eq(submit(2), "0,0,0", "seat 2's input is neutral")
  eq(inSeat(2, stock.IsInputAllowed, {}), false, "retail IsInputAllowed in seat 2's task")
  eq(inSeat(1, stock.IsInputAllowed, {}), true, "retail IsInputAllowed in seat 1's task")
  frames(4.5)
  eq(reasons(2), "stock:PolyphemusPlayerGrab", "the pickup ended (RemoveInputBlock PreGrab)")
  seatTask(2, stock.PolyphemusPlayerGrabClearPresentation, { Victim = guest }, {})
  frames(2)
  eq(reasons(2), "", "the clear presentation released seat 2")
  eq(submit(2), "1,0,1", "seat 2 moves again")
  eq(#engine.calls, 0, "no engine call at all")
end)

test("O5 grab of seat 1 (the retail unit's seat): the engine blocks it, seat 2 moves", function()
  reset()
  seatTask(1, stock.PolyphemusPlayerGrabApplyPresentation, { Victim = host }, {})
  eq(reasons(1), "stock:PolyphemusPlayerGrab"); eq(reasons(2), "")
  eq(engineState(), "PolyphemusPlayerGrab|move=true|off=", "engine mirrors seat 1")
  eq(submit(2), "1,0,1", "seat 2 moves")
  eq(submit(1), "0,0,0", "seat 1 neutral")
  seatTask(1, stock.PolyphemusPlayerGrabClearPresentation, { Victim = host }, {})
  frames(2)
  eq(reasons(1), ""); eq(engineState(), "|move=true|off=", "released symmetrically")
end)

test("a seat's block removed from another seat's task (Polyphemus dies, CleanupEnemy in the killer's context)", function()
  reset()
  local polyphemus = { ObjectId = 601, Name = "Polyphemus", AIThreadName = "AI601", ActiveInputBlocks = {} }
  stock.ActiveEnemies[601] = polyphemus
  seatTask(2, stock.PolyphemusPickup, polyphemus, { TargetId = guest.ObjectId, AIPickupDuration = 3.5 })
  frames(0.4)
  eq(reasons(2), "stock:PolyphemusPlayerPreGrab")
  local before = game:SeatBlockState().n.removeOther or 0
  inSeat(1, stock.CleanupEnemy, polyphemus)
  eq(reasons(2), "", "seat 2 released by name")
  eq((game:SeatBlockState().n.removeOther or 0) - before, 1, "counted removeOther")
end)

test("O5 Mati hypnosis of seat 2 (retail MatiHypnosisApply/Clear in its trigger context)", function()
  reset()
  seatTask(2, stock.MatiHypnosisApply, { Victim = guest, Duration = 3 })
  eq(reasons(2), "stock:MatiHypnosis"); eq(reasons(1), ""); eq(engineState(), "|move=true|off=")
  seatTask(2, stock.MatiHypnosisClear, { Victim = guest })
  eq(reasons(2), "")
end)

test("FreezePlayerUnit / UnfreezePlayerUnit of seat 2 (the pickup pair): move + controls, symmetric release", function()
  reset()
  inSeat(2, function() stock.AddInputBlock({ Name = "ZeusManaPickup" }); stock.FreezePlayerUnit("ZeusManaPickup") end)
  eq(reasons(2), "stock:ZeusManaPickup"); eq(reasons(1), "")
  eq(next(stock.SessionMapState.PlayerMoveBlocks), nil, "retail bookkeeping (the engine player's) untouched")
  eq(next(stock.SessionMapState.PlayerControlBlocks), nil, "retail control bookkeeping untouched")
  eq(engineState(), "|move=true|off=")
  inSeat(2, function() stock.RemoveInputBlock({ Name = "ZeusManaPickup" }) end)
  eq(reasons(2), "stock:ZeusManaPickup", "still frozen (move and controls)")
  eq(game:SeatInputBlock(2).stop, nil); eq(game:SeatInputBlock(2).move, true)
  eq(submit(2), "0,0,0", "frozen: no move, Attack1 blocked")
  inSeat(2, stock.UnfreezePlayerUnit, "ZeusManaPickup")
  eq(reasons(2), ""); eq(submit(2), "1,0,1")
  -- The same on seat 1 reaches the retail bookkeeping and the engine.
  inSeat(1, stock.FreezePlayerUnit, "ZeusManaPickup")
  eq(stock.SessionMapState.PlayerMoveBlocks.ZeusManaPickup, true, "seat 1: retail bookkeeping")
  eq(engine.move, false, "seat 1: engine ToggleMove"); eq(engine.controls.Attack1, false)
  eq(submit(2), "1,0,1", "seat 2 unaffected")
  inSeat(1, stock.UnfreezePlayerUnit, "ZeusManaPickup")
  eq(engineState(), "|move=true|off=", "released"); eq(next(stock.SessionMapState.PlayerMoveBlocks), nil)
end)

test("O5 last stand of seat 2 (retail ToggleCombatControl(CombatControlsDefaults)): attacks off, movement on", function()
  reset()
  inSeat(2, stock.ToggleCombatControl, stock.CombatControlsDefaults, false, "LastStand")
  local block = game:SeatInputBlock(2)
  eq(reasons(2), "stock:LastStand"); eq(block.move, nil, "may move"); eq(block.buttons.Attack1, true)
  eq(submit(2), "1,0,0", "moves, Attack1 cleared")
  eq(engineState(), "|move=true|off=", "seat 1's controls untouched")
  inSeat(2, stock.ToggleCombatControl, stock.CombatControlsDefaults, true, "LastStand")
  eq(reasons(2), ""); eq(submit(2), "1,0,1")
end)

test("O5 retail CheckLastStand of seat 2 (final Chronos' infinite death defiance): only seat 2's attacks are off", function()
  reset()
  stock.SessionMapState.InfiniteDeathDefiance = true
  -- Between retail's ToggleCombatControl(..., false) and (..., true) it restores mana (ManaDelta):
  -- what the seats hold at that moment.
  local seen = ""
  local manaDelta = stock.ManaDelta
  stock.ManaDelta = function()
    seen = reasons(2) .. " move=" .. tostring(game:SeatInputBlock(2) and game:SeatInputBlock(2).move) .. " seat1=" .. reasons(1)
  end
  local run_ = { done = false }
  seatTask(2, function() stock.CheckLastStand(guest, { Victim = guest }); run_.done = true end)
  for _ = 1, 30 * 20 do
    if run_.done then break end
    frame()
  end
  stock.ManaDelta = manaDelta
  eq(seen, "stock:LastStand move=nil seat1=", "while the last stand plays")
  eq(run_.done, true, "CheckLastStand returned"); eq(reasons(2), "", "released")
  eq(engineState(), "|move=true|off=", "the engine player untouched")
  stock.SessionMapState.InfiniteDeathDefiance = nil
end)

test("D137 V-05 all-seats entry: pure visual GenericBossKillPresentation never blocks H-17; gameplay flow LeaveRoom blocks both seats and releases both", function()
  reset()
  local boss = { ObjectId = 700, Name = "Polyphemus", AIThreadName = "AI700", DeathPanSettings = {} }
  seatTask(2, stock.GenericBossKillPresentation, boss, {})
  -- D137 V-05: visual presentation names are strictly unbound from H-17!
  eq(reasons(1):find("GenericBossKillPresentation", 1, true), nil, "D137 V-05: seat 1 not blocked by visual kill presentation")
  eq(reasons(2):find("GenericBossKillPresentation", 1, true), nil, "D137 V-05: seat 2 not blocked by visual kill presentation")
  for _ = 1, 30 * 30 do frame(); if reasons(1) == "" and reasons(2) == "" then break end end
  reset()
  -- Genuine gameplay flow entry (LeaveRoom) blocks both seats via SeatBlockNamedEntry and releases cleanly.
  local function flowBlock()
    stock.AddInputBlock({ Name = "LeaveRoom" })
    stock.wait(0.1)
    stock.RemoveInputBlock({ Name = "LeaveRoom" })
  end
  seatTask(2, game.SeatBlockNamedEntry, game, "LeaveRoom", flowBlock)
  eq(reasons(1), "stock:LeaveRoom", "seat 1 blocked by LeaveRoom")
  eq(reasons(2), "stock:LeaveRoom", "seat 2 blocked by LeaveRoom")
  eq(engine.blocks.LeaveRoom, true, "the engine player too")
  frames(0.3)
  eq(reasons(1), "", "seat 1 released"); eq(reasons(2), "", "seat 2 released")
  eq(engineState(), "|move=true|off=", "engine released")
end)

test("a thread started inside an all-seats entry is inside it", function()
  reset()
  local probe = function() stock.thread(function() stock.wait(0.1); stock.AddInputBlock({ Name = "Later" }) end) end
  inSeat(2, game.SeatBlockNamedEntry, game, "entry", probe)
  eq(reasons(1), "", "nothing yet")
  frames(0.3)
  eq(reasons(1), "stock:Later"); eq(reasons(2), "stock:Later")
  -- Removed from seat 2's task (not inside the entry): the all-seats holding ends.
  inSeat(2, stock.RemoveInputBlock, { Name = "Later" })
  eq(reasons(1), ""); eq(reasons(2), ""); eq(engineState(), "|move=true|off=")
end)

test("own block + all block of one name; RemoveInputBlock{All}; a map load drops move/control holdings", function()
  reset()
  inSeat(2, stock.AddInputBlock, { Name = "X" })
  inSeat(1, game.SeatBlockNamedEntry, game, "entry", stock.AddInputBlock, { Name = "X" })
  inSeat(2, stock.RemoveInputBlock, { Name = "X" })
  eq(reasons(2), "stock:X", "seat 2's own ended, the all-seats one holds")
  inSeat(1, game.SeatBlockNamedEntry, game, "entry", stock.RemoveInputBlock, { Name = "X" })
  eq(reasons(1), ""); eq(reasons(2), "")
  inSeat(2, stock.AddInputBlock, { Name = "Y" })
  stock.RemoveInputBlock({ All = true })
  eq(reasons(2), "", "All clears every seat")
  inSeat(2, stock.TogglePlayerMove, false, "M")
  eq(reasons(2), "stock:M")
  stock.SessionMapState = newMap()
  eq(reasons(2), "", "a new map's state: move/control blocks gone")
end)

test("snap2 hud: blk carries every reason, bmv when the seat may still move; valid on the wire", function()
  reset()
  local WorldView = env.import("hack/world_view.lua")
  local Messages = env.import("protocol/messages.lua")
  local Codec = env.import("protocol/codec.lua")
  inSeat(2, stock.AddInputBlock, { Name = "PolyphemusPlayerGrab" })
  inSeat(1, stock.ToggleCombatControl, stock.CombatControlsDefaults, false, "LastStand")
  local actors = { heroes = { { playerId = 1, hp = 30, maxHp = 30 }, { playerId = 2, hp = 20, maxHp = 30 } } }
  local snap = WorldView.snapshot(game, stock, actors, 7, 2, { 0, 0 })
  eq(table.concat(snap.hud[2].blk, ","), "stock:PolyphemusPlayerGrab", "seat 2 reasons"); eq(snap.hud[2].bmv, nil, "seat 2 stands")
  eq(table.concat(snap.hud[1].blk, ","), "stock:LastStand", "seat 1 reasons"); eq(snap.hud[1].bmv, true, "seat 1 may move")
  eq(Messages.validSnap2(snap), true, "valid")
  local decoded = assert(Codec.decode(Codec.encode(snap)))
  eq(Messages.validSnap2(decoded), true, "codec round trip"); eq(decoded.hud[2].blk[1], "stock:PolyphemusPlayerGrab")
  -- The guest's own seat: a seat that may move is not paused, a stopped one is.
  local Own = env.import("client/own_seat.lua")
  local function action(seat)
    local own = Own.new()
    local s2 = { tick = 5, ents = { { k = "7:1", c = "hero", s = seat, x = 10, y = 20 } }, ack = { 0, 0 }, hud = decoded.hud }
    return Own.reconcile(own, s2, seat, 1, false).kind
  end
  eq(action(2), "pause", "seat 2's local hero stands"); eq(action(1) ~= "pause", true, "seat 1's local hero is not paused")
  inSeat(2, stock.RemoveInputBlock, { Name = "PolyphemusPlayerGrab" })
  inSeat(1, stock.ToggleCombatControl, stock.CombatControlsDefaults, true, "LastStand")
  snap = WorldView.snapshot(game, stock, actors, 8, 2, { 0, 0 })
  eq(snap.hud[1].blk, nil); eq(snap.hud[2].blk, nil, "released")
end)

test("test package: seatblock <seat>|all add|remove, engine add|remove, status, clear", function()
  reset()
  local console, handlers = { session = session }, { game = game }
  local reply = Probe.seatblock(console, { "seatblock", "2", "add", "ZeusManaPickup", "req=t1" }, handlers)
  eq(reply:match("^OK seatblock seat2 add ZeusManaPickup engineInputAllowed=true") ~= nil, true, reply)
  eq(reply:find("seatBlockHold seat2 ", 1, true) ~= nil and reply:find("control:Attack1:ZeusManaPickup", 1, true) ~= nil, true, reply)
  eq(reply:sub(-6), "req=t1", "request token echoed")
  eq(reasons(2), "stock:ZeusManaPickup"); eq(reasons(1), "")
  reply = Probe.seatblock(console, { "seatblock", "2", "remove", "ZeusManaPickup" }, handlers)
  eq(reasons(2), "", reply)
  reply = Probe.seatblock(console, { "seatblock", "1", "add", "ZeusManaPickup" }, handlers)
  eq(reply:match("engineInputAllowed=false") ~= nil, true, "seat 1's block reaches the engine: " .. reply)
  Probe.seatblock(console, { "seatblock", "1", "remove", "ZeusManaPickup" }, handlers)
  eq(engineState(), "|move=true|off=", "released")
  Probe.seatblock(console, { "seatblock", "all", "add", "BossTest" }, handlers)
  eq(reasons(1) .. "/" .. reasons(2), "stock:BossTest/stock:BossTest", "all seats")
  Probe.seatblock(console, { "seatblock", "all", "remove", "BossTest" }, handlers)
  eq(reasons(1) .. "/" .. reasons(2) .. "/" .. engineState(), "//|move=true|off=", "all released")
  reply = Probe.seatblock(console, { "seatblock", "engine", "add", "input", "H2TProbe" }, handlers)
  eq(engine.blocks.H2TProbe, true, reply); eq(reasons(1) .. reasons(2), "", "the engine probe records nothing")
  Probe.seatblock(console, { "seatblock", "engine", "remove", "input", "H2TProbe" }, handlers)
  Probe.seatblock(console, { "seatblock", "engine", "add", "move", "H2TProbe" }, handlers)
  Probe.seatblock(console, { "seatblock", "engine", "add", "control", "Move" }, handlers)
  eq(engine.move, false); eq(engine.controls.Move, false)
  Probe.seatblock(console, { "seatblock", "engine", "remove", "move", "H2TProbe" }, handlers)
  Probe.seatblock(console, { "seatblock", "engine", "remove", "control", "Move" }, handlers)
  eq(engineState(), "|move=true|off=", "engine probes undone")
  inSeat(2, stock.AddInputBlock, { Name = "Left" })
  reply = Probe.seatblock(console, { "seatblock", "clear" }, handlers)
  eq(reasons(2), "", reply)
  eq(Probe.seatblock(console, { "seatblock", "3x", "add", "A" }, handlers):match("^ERR usage") ~= nil, true, "usage")
end)

test("the channels read only SeatInputBlock: an engine-wide block does not stop a free seat", function()
  reset()
  engine.blocks.SomethingElse = true -- e.g. made before the hooks
  eq(submit(2), "1,0,1", "seat 2's channel ignores the engine's IsInputAllowed")
  local blocked = Route.blockIntent({ stop = true }, {
    move = { x = 1, y = 1 }, aimAngle = 45,
    holds = { cast = true }, actions = { { kind = "attack_tap", slot = "primary" } },
  })
  eq(blocked.move.x .. blocked.move.y .. #blocked.actions .. blocked.aimAngle, "00045", "stop keeps only aim")
  local partial = Route.blockIntent({ buttons = { Attack2 = true } }, {
    move = { x = 1, y = 0 }, aimAngle = 0,
    holds = { cast = true },
    actions = { { kind = "attack_tap", slot = "cast" }, { kind = "attack_tap", slot = "primary" } },
  })
  eq(#partial.actions, 1, "Attack2 (primary) filtered out while cast kept")
  eq(partial.actions[1].slot, "cast")
  engine.blocks = {}
end)

print(("seat_block_stock: %d passed, %d failed"):format(passed, failures))
if failures > 0 then os.exit(1) end
