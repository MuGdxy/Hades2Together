-- Own seat prediction (src/client/own_seat.lua): ack alignment and error,
-- smoothing numbers, threshold snap, pause/resume, HUD override and the CLI
-- script (offline, repository only).
--   lua tests/own_seat.lua
local root = (arg and arg[0] or ""):match("^(.*)[/\\]tests[/\\]own_seat%.lua$") or "."

local environment = setmetatable({}, { __index = _G })
local modules = {}
function environment.import(path)
  if not modules[path] then
    -- kit/... is the centralized test kit (kit/, D029).
    local file = path:match("^kit/(.*)$") or path:match("^test/(.*)$")
    modules[path] = assert(loadfile(file and (root .. "/kit/" .. file) or (root .. "/src/" .. path), "t", environment))()
  end
  return modules[path]
end
local Own = environment.import("client/own_seat.lua")
local OwnInput = environment.import("kit/own_input.lua")
local Phi = environment.import("input/phi.lua")

local failures, passed = 0, 0
local function test(name, fn)
  local ok, err = pcall(fn)
  if ok then passed = passed + 1; print("ok   " .. name)
  else failures = failures + 1; print("FAIL " .. name); print(tostring(err)) end
end
local function eq(actual, expected, label)
  if actual ~= expected then
    error((label or "assert") .. ": expected " .. tostring(expected) .. ", got " .. tostring(actual), 2)
  end
end
local function near(actual, expected, label, tol)
  if type(actual) ~= "number" or math.abs(actual - expected) > (tol or 1e-9) then
    error((label or "assert") .. ": expected " .. tostring(expected) .. ", got " .. tostring(actual), 2)
  end
end

local SEAT = 2
local function snap(tick, ack, x, y, hud)
  return { tick = tick, time = tick * 0.05, room = { name = "F_Combat01", inst = 3 },
    ack = { 10, ack }, hud = { false, hud or { hp = 30, mhp = 30, mp = 50, mmp = 100 } },
    ents = { { k = "3:1", c = "hero", s = 1, x = 0, y = 0 }, { k = "3:2", c = "hero", s = SEAT, x = x, y = y } } }
end

-- Records seq 1..5 moving right 10 units per step from x = 100.
local function walked()
  local own = Own.new({})
  for seq = 1, 5 do Own.record(own, seq, 100 + 10 * (seq - 1), 200, seq * 0.05, true) end
  return own
end

-- ------------------------------------------------------------ reconcile ----

test("the ack selects the local record of that seq and the error is authority minus it", function()
  local own = walked()
  local action = Own.reconcile(own, snap(40, 3, 126, 204), SEAT, 1)
  -- record 3 is (120, 200): error (6, 4), |e| = sqrt(52)
  eq(action.kind, "smooth")
  near(action.dx, 6, "dx"); near(action.dy, 4, "dy")
  near(action.err, math.sqrt(52), "err")
  near(own.localAtAckX, 120, "local at ack")
  eq(own.samples, 1, "samples")
  -- settled records are dropped, later ones shifted by the error
  eq(own.history[3], nil, "record 3 dropped")
  near(own.history[4].x, 136, "record 4 shifted"); near(own.history[4].y, 204)
end)

test("a missing exact seq uses the newest record before it", function()
  local own = Own.new({})
  Own.record(own, 2, 50, 50, 0.1); Own.record(own, 5, 80, 50, 0.25)
  local rec, at = Own.lookup(own, 4)
  eq(at, 2); near(rec.x, 50)
  eq(Own.lookup(own, 1), nil, "nothing before the first record")
end)

test("an error within the deadband changes nothing", function()
  local own = walked()
  local action = Own.reconcile(own, snap(40, 2, 113, 200), SEAT, 1) -- record 2 = 110: error 3
  eq(action.kind, "none")
  near(own.history[3].x, 120, "later records not shifted")
  eq(Own.schedule(own, action), nil)
  eq(own.smoothed, 0)
end)

test("smoothing contracts error via framerate-invariant exponential decay over tau = own.smooth", function()
  local own = walked()
  local action = Own.reconcile(own, snap(40, 3, 140, 200), SEAT, 1) -- error 20
  Own.schedule(own, action)
  eq(own.smoothed, 1)
  local x1 = Own.step(own, 0.025)
  local x2 = Own.step(own, 0.025)
  -- Two 25ms steps must exactly equal one 50ms step (framerate-invariance: 1 - exp(-0.05/0.10)).
  near(x1 + x2, 20 * (1 - math.exp(-0.05 / 0.10)), "two 25ms steps match 50ms exponential decay", 1e-6)
  local x3 = Own.step(own, 0.8) -- long horizon absorbs sub-pixel tail completely
  near(x1 + x2 + x3, 20, "converged completely", 1e-6)
  local x4 = Own.step(own, 0.016)
  eq(x4, 0, "done")
  -- a record during the smoothing includes the still pending part
  local own2 = walked()
  Own.schedule(own2, Own.reconcile(own2, snap(40, 3, 140, 200), SEAT, 1))
  local stepped = Own.step(own2, 0.05)
  Own.record(own2, 6, 150, 200, 0.3)
  near(own2.history[6].x, 150 + (20 - stepped), "record = local + pending", 1e-6)
end)

test("the smoothing seconds, threshold and deadband come from config", function()
  local own = Own.new({ ownSmoothSeconds = 0.2, ownSnapThreshold = 50, ownDeadband = 1 })
  eq(own.smooth, 0.2); eq(own.threshold, 50); eq(own.deadband, 1)
  for seq = 1, 3 do Own.record(own, seq, 0, 0, seq) end
  Own.schedule(own, Own.reconcile(own, snap(5, 1, 10, 0), SEAT, 1))
  near(Own.step(own, 0.05), 10 * (1 - math.exp(-0.05 / 0.2)), "exponential decay with tau=0.2s", 1e-6)
  -- record 2 carries the first correction (+10): authority 70 is an error of 60 > 50
  eq(Own.reconcile(own, snap(6, 2, 70, 0), SEAT, 1).kind, "snap", "60 > 50 snaps")
end)

test("an error above the threshold jumps at once, pending smoothing folded in", function()
  local own = walked()
  Own.schedule(own, Own.reconcile(own, snap(40, 2, 120, 200), SEAT, 1)) -- +10 smooth
  local action = Own.reconcile(own, snap(41, 4, 130 + 10 + 150, 200), SEAT, 1)
  -- record 4 was 130, shifted +10 to 140; authority 290: error 150 > 96
  eq(action.kind, "snap"); eq(action.reason, "threshold")
  near(action.dx, 150)
  local jx = Own.schedule(own, action)
  near(jx, 160, "jump = error + pending 10")
  eq(own.snapped, 1)
  eq(own.rx, 0); eq(Own.step(own, 0.05), 0, "nothing left to smooth")
end)

test("after a hit on the seat sub-threshold knockback converges smoothly via exponential observer (no snap thrashing)", function()
  local own = walked()
  own.hitUntil = 1.5
  local action = Own.reconcile(own, snap(40, 3, 130, 200), SEAT, 1) -- error 10
  eq(action.kind, "smooth")
  near(action.dx, 10)
end)

test("causal end-of-step sealing (Play:ownSent -> Own.seal) yields zero error on start, walk, stop and direction reversal", function()
  local Play = environment.import("client/play.lua")
  local play = Play.new(nil, { playerName = "G1" })
  play.client = { seq = 0 }
  local localX, localY = 100, 200
  local game = {
    LocalHeroLocation = function() return localX, localY end,
    LocalHeroFacing = function() return 0 end,
  }
  -- Step 1: start moving right (+25 px over step 1)
  play.client.seq = 1
  play:ownSent(game, 0.00, { move = { x = 1, y = 0 }, holds = {}, actions = {} }, false)
  localX = 125
  -- Step 2: send seq=2 at t=0.05 (seals seq=1 at x=125); reverse left (-25 px over step 2)
  play.client.seq = 2
  play:ownSent(game, 0.05, { move = { x = -1, y = 0 }, holds = {}, actions = {} }, false)
  localX = 100
  -- Step 3: send seq=3 at t=0.10 (seals seq=2 at x=100); stop (0 px over step 3)
  play.client.seq = 3
  play:ownSent(game, 0.10, { move = { x = 0, y = 0 }, holds = {}, actions = {} }, false)
  -- Authority acks seq=1 (post-step x=125), seq=2 (post-step x=100), seq=3 (live x=100): ALL 0.00 px error!
  play.own.localX, play.own.localY = localX, localY
  local a1 = Own.reconcile(play.own, snap(10, 1, 125, 200), SEAT, 0.06)
  eq(a1.kind, "none"); near(a1.err, 0, "start error")
  local a2 = Own.reconcile(play.own, snap(11, 2, 100, 200), SEAT, 0.11)
  eq(a2.kind, "none"); near(a2.err, 0, "reversal error")
  local a3 = Own.reconcile(play.own, snap(12, 3, 100, 200), SEAT, 0.13)
  eq(a3.kind, "none"); near(a3.err, 0, "stop/sub-period error")
end)

test("down (hud hp 0) and an open menu pause; old acks and missing records skip", function()
  local own = walked()
  local action = Own.reconcile(own, snap(40, 3, 500, 600, { hp = 0, mhp = 30, mp = 0, mmp = 100 }), SEAT, 1)
  eq(action.kind, "pause"); eq(action.reason, "down"); near(action.x, 500); near(action.y, 600)
  eq(Own.reconcile(own, snap(41, 3, 500, 600), SEAT, 1, true).reason, "menu")
  eq(Own.reconcile(own, snap(42, 3, 120, 200), SEAT, 1).kind, "none", "resumed")
  eq(Own.reconcile(own, snap(43, 2, 120, 200), SEAT, 1).reason, "old ack")
  eq(Own.reconcile(own, snap(44, 0, 120, 200), SEAT, 1).reason, "no ack")
  local empty = Own.new({})
  eq(Own.reconcile(empty, snap(45, 9, 1, 1), SEAT, 1).reason, "no record")
  local s = snap(46, 4, 1, 1); s.ents[2].x = nil
  eq(Own.reconcile(own, s, SEAT, 1).reason, "no authority position")
end)


test("percentiles use the nearest rank", function()
  local list = { 5, 1, 4, 2, 3, 10, 9, 8, 7, 6 }
  eq(Own.percentile(list, 0.5), 5); eq(Own.percentile(list, 0.95), 10); eq(Own.percentile(list, 1), 10)
  eq(Own.percentile({}, 0.5), nil)
end)

-- ---------------------------------------------------------- engine frame ----

local function engine(x, y)
  local g = { calls = {}, pos = { x = x, y = y } }
  g.CurrentRun = { Hero = { ObjectId = 40000, Health = 30, MaxHealth = 30, Mana = 100, MaxMana = 100, InvulnerableFlags = {} } }
  g.GetLocation = function(args) return { X = g.pos.x, Y = g.pos.y } end
  g.Teleport = function(args)
    g.calls[#g.calls + 1] = ("Teleport %.1f %.1f"):format(args.OffsetX, args.OffsetY)
    g.pos.x, g.pos.y = args.OffsetX, args.OffsetY
  end
  g.AddInputBlock = function(args) g.calls[#g.calls + 1] = "AddInputBlock " .. args.Name end
  g.RemoveInputBlock = function(args) g.calls[#g.calls + 1] = "RemoveInputBlock " .. args.Name end
  g.thread = function(fn, ...) return fn(...) end
  g.UpdateHealthUI = function() g.CurrentRun.TooltipHeroHealth = g.CurrentRun.Hero.Health; g.calls[#g.calls + 1] = "UpdateHealthUI" end
  g.UpdateManaMeterUI = function() g.calls[#g.calls + 1] = "UpdateManaMeterUI" end
  for _, name in ipairs({ "Kill", "DamageHero", "KillHero", "HandleDeath", "SetupHeroObject" }) do
    g[name] = function() error(name .. " must not run") end
  end
  return g
end

-- Same steps as Game:ApplyOwnHud (src/hack/game.lua) on the engine double.
local function hudWriter(g)
  return function(values)
    local hero, writes = g.CurrentRun.Hero, 0
    if hero.Health ~= values.hp or hero.MaxHealth ~= values.mhp then
      hero.Health, hero.MaxHealth = values.hp, values.mhp
      g.thread(g.UpdateHealthUI); writes = writes + 1
    end
    if values.mmp > 0 and (hero.Mana ~= values.mp or hero.MaxMana ~= values.mmp) then
      hero.Mana, hero.MaxMana = values.mp, values.mmp
      g.UpdateManaMeterUI(); writes = writes + 1
    end
    return { hp = hero.Health, mhp = hero.MaxHealth, mp = hero.Mana, mmp = hero.MaxMana,
      tooltip = g.CurrentRun.TooltipHeroHealth }, writes
  end
end

local function count(calls, prefix)
  local n = 0
  for _, c in ipairs(calls) do if c:sub(1, #prefix) == prefix then n = n + 1 end end
  return n
end

test("a frame applies the exponential smooth correction to the engine hero over the following frames", function()
  local own = Own.new({})
  local g = engine(120, 200)
  Own.record(own, 3, 120, 200, 0)
  local s = snap(40, 3, 140, 200)
  Own.frame(own, g, 1.000, s, SEAT, 40000, false, nil, hudWriter(g))
  eq(own.lastAction, "smooth")
  for i = 1, 30 do Own.frame(own, g, 1.000 + i * 0.025, s, SEAT, 40000, false, nil, hudWriter(g)) end
  near(g.pos.x, 140, "hero converged to local + error", 1e-6)
  assert(count(g.calls, "Teleport") > 1 and own.rx == 0, "converged smoothly and stopped issuing Teleports")
end)

test("bossmp M4: the local hero runs at the snapshot's time scale (room.tm), back to 1 without it", function()
  local own = Own.new({})
  local g = engine(120, 200)
  local scales = {}
  g.SetThingProperty = function(args)
    eq(args.Property, "ElapsedTimeMultiplier"); eq(args.DestinationId, 40000); eq(args.ValueChangeType, "Absolute")
    scales[#scales + 1] = args.Value
  end
  local slow = snap(40, nil, 120, 200)
  slow.room.tm = 0.3
  Own.frame(own, g, 1.0, slow, SEAT, 40000, false, nil, hudWriter(g))
  local again = snap(41, nil, 120, 200)
  again.room.tm = 0.3
  Own.frame(own, g, 1.05, again, SEAT, 40000, false, nil, hudWriter(g))
  eq(table.concat(scales, ","), "0.3", "applied once while it holds")
  Own.frame(own, g, 1.1, snap(42, nil, 120, 200), SEAT, 40000, false, nil, hudWriter(g))
  eq(table.concat(scales, ","), "0.3,1", "back to 1")
  eq(Own.timeScale({ room = { tm = 1.5 } }), 1, "out of range reads as 1")
  local lines = {}
  Own.lines(own, 2, lines)
  eq(table.concat(lines, " | "):match("ownTimeScale value=1 applied=2") ~= nil, true, "readback")
end)

test("a frame pauses with an input block on down, puts the hero on the authority and resumes", function()
  local own = Own.new({})
  local g = engine(120, 200)
  Own.record(own, 3, 120, 200, 0)
  Own.frame(own, g, 1, snap(40, 3, 300, 310, { hp = 0, mhp = 30, mp = 0, mmp = 100 }), SEAT, 40000, false, nil, hudWriter(g))
  eq(g.calls[#g.calls - 1] or g.calls[1], "AddInputBlock H2TOwnSeat")
  eq(g.calls[#g.calls], "Teleport 300.0 310.0")
  eq(own.blocked, true); eq(own.paused, 1); eq(own.pausedBy, "down")
  eq(g.CurrentRun.Hero.Health, 0, "HUD shows the authority 0")
  Own.frame(own, g, 1.05, snap(41, 3, 300, 310, { hp = 0, mhp = 30, mp = 0, mmp = 100 }), SEAT, 40000, false, nil, hudWriter(g))
  eq(own.paused, 1, "one pause, not one per snapshot")
  Own.frame(own, g, 1.10, snap(42, 3, 300, 310, { hp = 12, mhp = 30, mp = 0, mmp = 100 }), SEAT, 40000, false, nil, hudWriter(g))
  eq(own.blocked, nil, "resumed")
  eq(count(g.calls, "RemoveInputBlock H2TOwnSeat"), 1)
end)

test("an open menu pauses the same way", function()
  local own = Own.new({})
  local g = engine(0, 0)
  Own.frame(own, g, 1, snap(40, 3, 5, 5), SEAT, 40000, true, nil, hudWriter(g))
  eq(own.pausedBy, "menu"); eq(own.blocked, true)
  Own.frame(own, g, 1.05, snap(41, 3, 5, 5), SEAT, 40000, false, nil, hudWriter(g))
  eq(own.blocked, nil)
end)

test("HUD: the local hero shows hud[seat], redraws the stock HUD and runs no death path", function()
  local own = Own.new({})
  local g = engine(0, 0)
  Own.frame(own, g, 1, snap(40, 0, 0, 0, { hp = 17, mhp = 30, mp = 40, mmp = 100 }), SEAT, 40000, false, nil, hudWriter(g))
  local hero = g.CurrentRun.Hero
  eq(hero.Health, 17); eq(hero.MaxHealth, 30); eq(hero.Mana, 40); eq(hero.MaxMana, 100)
  eq(count(g.calls, "UpdateHealthUI"), 1); eq(count(g.calls, "UpdateManaMeterUI"), 1)
  eq(g.CurrentRun.TooltipHeroHealth, 17, "stock HUD read the value")
  eq(own.hudLocal.hp, own.hudAuthority.hp)
  Own.frame(own, g, 1.05, snap(41, 0, 0, 0, { hp = 17, mhp = 30, mp = 40, mmp = 100 }), SEAT, 40000, false, nil, hudWriter(g))
  eq(count(g.calls, "UpdateHealthUI"), 1, "no redraw without a change")
  Own.frame(own, g, 1.10, snap(42, 0, 0, 0, { hp = 9, mhp = 30, mp = 40, mmp = 100 }), SEAT, 40000, false, nil, hudWriter(g))
  eq(hero.Health, 9); eq(count(g.calls, "UpdateHealthUI"), 2)
end)

test("a hit on the own key (view.ownHits) records telemetry and converges smoothly without snapping", function()
  local own = Own.new({})
  local g = engine(120, 200)
  local view = { alignedInst = 3, alignments = 1, ownHits = 0 }
  Own.frame(own, g, 0.9, nil, SEAT, 40000, false, view, hudWriter(g))
  Own.record(own, 3, 120, 200, 0)
  view.ownHits = 1
  Own.frame(own, g, 1.0, snap(40, 3, 130, 200), SEAT, 40000, false, view, hudWriter(g))
  eq(own.hits, 1); eq(own.lastAction, "smooth")
  assert(g.pos.x > 120 and g.pos.x < 130, "smoothed partway on first frame rather than snapping")
end)

test("a new alignment drops the records of the previous room", function()
  local own = walked()
  local g = engine(0, 0)
  Own.frame(own, g, 1, nil, SEAT, 40000, false, { alignedInst = 4, alignments = 2 }, hudWriter(g))
  eq(#own.order, 0); eq(next(own.history), nil)
end)

-- ----------------------------------------------- CLI (test package) ----

test("the command file parses into semantic segments and plays them in order", function()
  local cmd = OwnInput.parseCommand("17\n1 0 none 0.5\n0 0 attack 0.1\n-0.5 0.5 none 1\n")
  eq(cmd.id, 17); eq(#cmd.segments, 3); near(cmd.segments[3].moveX, -0.5)
  eq(OwnInput.parseCommand("x\n"), nil)
  assert(select(2, OwnInput.parseCommand("1\n2 0 none 1\n")):find("bad segment line 2", 1, true), "axis out of range")
  assert(select(2, OwnInput.parseCommand("1\n0 0 256 1\n")):find("bad segment line 2", 1, true), "numeric mask rejected")
  eq(OwnInput.parseCommand("1\n0 0 dash 1\n").segments[1].tokens[1], "dash", "semantic dash reaches Phi")
  local own = Own.new({})
  OwnInput.start(own, cmd, 10)
  eq(own.run, 17)
  near(OwnInput.sample(own, 10.2).move.x, 1)
  local atk = OwnInput.sample(own, 10.55)
  eq(atk.actions[1] and atk.actions[1].kind, "attack_fire")
  near(OwnInput.sample(own, 10.7).move.y, 0.5)
  local last, ended = OwnInput.sample(own, 11.7)
  eq(ended, true); eq(last.move.x, 0); eq(#last.actions, 0)
  eq(OwnInput.sample(own, 11.75), nil, "script over")
  local stop = OwnInput.parseCommand("18\n")
  OwnInput.start(own, stop, 12)
  eq(own.segments, nil, "id alone stops")
  local rel, relEnded = OwnInput.sample(own, 12.05)
  eq(relEnded, true, "0-segment stop emits one neutral release frame")
  eq(rel.move.x, 0); eq(rel.move.y, 0); eq(#rel.actions, 0)
  eq(OwnInput.sample(own, 12.1), nil, "after release frame, sample returns nil")
end)

test("poll starts a script only for a new id", function()
  local path = os.tmpname()
  local f = assert(io.open(path, "wb")); f:write("5\n1 0 none 1\n"); f:close()
  local own = Own.new({})
  eq(OwnInput.poll(own, 1, path), true)
  eq(OwnInput.poll(own, 1.05, path), nil, "rate limited")
  eq(OwnInput.poll(own, 1.2, path), nil, "same id")
  os.remove(path)
end)

test("status lines carry the own seat fields", function()
  local own = walked()
  Own.schedule(own, Own.reconcile(own, snap(40, 3, 140, 200), SEAT, 1))
  local lines = {}
  Own.lines(own, 5, lines)
  assert(lines[1]:match("^ownSeat "), lines[1])
  assert(lines[1]:match(" smooth=1 "), lines[1])
  assert(lines[1]:match(" errMax=20.00 "), lines[1])
  assert(lines[1]:match(" pauseMoves=0 "), lines[1])
  assert(lines[2]:match("^ownInput "), lines[2])
end)

-- ----------------------------------------- D125 pause physical velocity ----

test("D125 pauseDrive decides move/stop/snap/local_pres purely", function()
  local own = Own.new({ ownSnapThreshold = 96 })
  local mv = Own.pauseDrive(own, 100, 100, { kind = "pause", reason = "blocked", x = 140, y = 100 }, false)
  eq(mv.kind, "move")
  near(mv.dist, 40); near(mv.moveX, 1.0); near(mv.moveY, 0.0)
  local st = Own.pauseDrive(own, 100, 100, { kind = "pause", reason = "blocked", x = 106, y = 100 }, false)
  eq(st.kind, "stop")
  local tp = Own.pauseDrive(own, 100, 100, { kind = "pause", reason = "blocked", x = 130, y = 100, tpChanged = true }, false)
  eq(tp.kind, "snap"); eq(tp.reason, "teleport")
  local big = Own.pauseDrive(own, 100, 100, { kind = "pause", reason = "blocked", x = 250, y = 100 }, false)
  eq(big.kind, "snap"); eq(big.reason, "threshold")
  local dn = Own.pauseDrive(own, 100, 100, { kind = "pause", reason = "down", x = 120, y = 100 }, false)
  eq(dn.kind, "snap"); eq(dn.reason, "down")
  local lp = Own.pauseDrive(own, 100, 100, { kind = "pause", reason = "blocked", x = 140, y = 100 }, true)
  eq(lp.kind, "local_pres")
end)

test("D125 pause uses engine Move/Stop with reusable H2TView marker (zero Teleport slide, clean unlock)", function()
  local own = Own.new({})
  local g = engine(100, 100)
  local nextId = 9000
  local markers, moveCalls, stopCalls, destroyed, animCalls = {}, {}, {}, {}, {}
  g.SpawnObstacle = function(args)
    eq(args.Name, "InvisibleTarget", "marker obstacle name")
    eq(args.H2TView, true, "marker carries H2TView tag")
    nextId = nextId + 1
    markers[nextId] = { x = args.LocationX, y = args.LocationY, alive = true }
    return nextId
  end
  g.IdExists = function(args) return markers[args.Id] and markers[args.Id].alive == true or false end
  g.Destroy = function(args)
    if markers[args.Id] then markers[args.Id].alive = false end
    destroyed[#destroyed + 1] = args.Id
  end
  local origTp = g.Teleport
  local heroTeleports = 0
  g.Teleport = function(args)
    if args.Id == 40000 then
      heroTeleports = heroTeleports + 1
      return origTp(args)
    elseif markers[args.Id] then
      markers[args.Id].x, markers[args.Id].y = args.OffsetX, args.OffsetY
    end
  end
  g.Move = function(args) moveCalls[#moveCalls + 1] = args end
  g.Stop = function(args) stopCalls[#stopCalls + 1] = args.Id end
  g.SetAnimation = function(args) animCalls[#animCalls + 1] = args.Name end
  g.GetAngle = function() return 180 end
  g.SetGoalAngle = function() end

  local function mkSnap(tick, x, y, blk, tp)
    local s = snap(tick, 0, x, y, { hp = 30, mhp = 30, mp = 50, mmp = 100, blk = blk })
    s.ents[2].tp = tp or 0
    s.ents[2].a = 0
    return s
  end

  -- 1. Authority begins locked walk: hero moves via Move(), ZERO Teleport on hero, ZERO SetAnimation hack.
  Own.frame(own, g, 1.00, mkSnap(10, 140, 100, { "seatNav" }, 0), SEAT, 40000, false, nil, hudWriter(g))
  eq(own.blocked, true, "AddInputBlock shields human input")
  eq(heroTeleports, 0, "no Teleport slide during smooth pause walk")
  eq(#animCalls, 0, "no fake SetAnimation hack")
  eq(#moveCalls, 1, "engine Move issued")
  eq(moveCalls[1].Id, 40000)
  eq(moveCalls[1].DestinationId, 9001)
  eq(own.pauseMoving, true)

  -- 2. Next snapshot advances authority further: reuses same marker (no duplicate spawn) with ContinueToGoal=true.
  g.pos.x = 128
  Own.frame(own, g, 1.05, mkSnap(11, 170, 100, { "seatNav" }, 0), SEAT, 40000, false, nil, hudWriter(g))
  eq(nextId, 9001, "marker reused without respawning")
  eq(markers[9001].x, 170, "marker updated to new authority target")
  eq(#moveCalls, 2)
  eq(moveCalls[2].ContinueToGoal, true, "continuous motion while authority is walking")
  eq(heroTeleports, 0)

  -- 3. Authority stops at 170, hero runs into deadzone -> after PAUSE_SETTLE_GRACE (0.10s), Stop() brakes cleanly to idle.
  g.pos.x = 164
  Own.frame(own, g, 1.16, mkSnap(12, 170, 100, { "seatNav" }, 0), SEAT, 40000, false, nil, hudWriter(g))
  eq(#stopCalls, 1, "Stop called when settled within deadzone")
  eq(own.pauseMoving, nil)

  -- 4. Explicit authority Teleport (tp bumped) snaps immediately via Stop+Teleport, never walks through walls.
  Own.frame(own, g, 1.21, mkSnap(13, 200, 100, { "seatNav" }, 1), SEAT, 40000, false, nil, hudWriter(g))
  eq(heroTeleports, 1, "explicit tpChanged snapped hero directly")
  near(g.pos.x, 200)

  -- 5. Unlock cleans up marker, clears pause state, and removes input block.
  Own.frame(own, g, 1.26, mkSnap(14, 200, 100, nil, 1), SEAT, 40000, false, nil, hudWriter(g))
  eq(own.blocked, nil, "input block removed on unlock")
  eq(own.pauseMarker, nil, "marker reference cleared")
  eq(#destroyed, 1, "marker destroyed on unlock")
  eq(destroyed[1], 9001)
  eq(count(g.calls, "RemoveInputBlock H2TOwnSeat"), 1)
end)

test("D137 Play:ownSent records canonical Layer-1 Intent without touching localPad", function()
  local Play = environment.import("client/play.lua")
  local play = Play.new(nil, { playerName = "G1" })
  play.client = { seq = 1 }
  local game = {
    LocalHeroLocation = function() return 100, 100 end,
    LocalHeroFacing = function() return 0 end,
  }
  play:ownSent(game, 1.0, { move = { x = 1, y = 0 }, holds = {}, actions = {} }, true)
  eq(play.own.sentSeq, 1)
  eq(play.own.wasMoving, true)
  eq(#play.own.starts, 1)

  play.client.seq = 2
  play:ownSent(game, 1.05, Phi.empty(), true)
  eq(play.own.sentSeq, 2)
  eq(play.own.wasMoving, false)

  play.client.seq = 3
  play:ownSent(game, 1.10, { move = { x = -1, y = 0 }, holds = {}, actions = {} }, true)
  eq(play.own.sentSeq, 3)
  eq(play.own.wasMoving, true)
  eq(#play.own.starts, 2)
end)

test("D125 Own.frame 60Hz closed-loop localPad pause tracking eliminates Move/Stop divergence", function()
  local own = Own.new()
  local g = engine(100, 100)
  local heroTeleports = 0
  local moveCalls = 0
  local stopCalls = 0
  local combatBlocks = {}
  g.Teleport = function(a)
    if a.Id == 40000 then
      heroTeleports = heroTeleports + 1
      g.pos.x, g.pos.y = a.OffsetX, a.OffsetY
    end
  end
  g.Move = function() moveCalls = moveCalls + 1 end
  g.Stop = function() stopCalls = stopCalls + 1 end
  g.ToggleCombatControl = function(keys, enabled, name)
    combatBlocks[#combatBlocks + 1] = { enabled = enabled, name = name, count = #keys }
  end
  g.ClearCombatControlBlock = function(name)
    combatBlocks[#combatBlocks + 1] = { cleared = true, name = name }
  end

  local padLog = {}
  local padDriver = {
    ready = function() return true end,
    drive = function(mx, my, seq)
      padLog[#padLog + 1] = { mx = mx, my = my, seq = seq }
      -- Simulate physical hero run speed (~8 px per 16ms frame at full stick)
      g.pos.x = g.pos.x + mx * 8
      g.pos.y = g.pos.y + my * 8
      return true
    end,
  }

  local function mkSnap(tick, x, y, blk, a)
    local s = snap(tick, 0, x, y, { hp = 30, mhp = 30, mp = 50, mmp = 50, blk = blk })
    s.ents[2].a = a or 315
    return s
  end

  -- Snapshot 1: authority starts seatNav walk southeast (+24, +24) -> localPad takes over, ZERO Move(), ZERO Teleport!
  local s1 = mkSnap(10, 124, 124, { "seatNav" }, 315)
  Own.frame(own, g, 1.000, s1, SEAT, 40000, false, nil, hudWriter(g), padDriver)
  eq(own.blocked, true)
  eq(own.blockMode, "pad_drive", "pad_drive mode active for localPad")
  eq(moveCalls, 0, "did not use AI Move() when localPad ready")
  eq(heroTeleports, 0, "zero Teleport glide")
  eq(own.pausePadDriving, true)
  assert(#padLog == 1 and padLog[1].mx > 0.5 and padLog[1].my > 0.5, "submitted proportional southeast stick")

  -- Intermediate 60Hz frames with NO new snapshot still run closed-loop tracking and converge inside PAUSE_DEADZONE!
  for step = 1, 8 do
    Own.frame(own, g, 1.000 + step * 0.016, s1, SEAT, 40000, false, nil, hudWriter(g), padDriver)
  end
  local rem = math.sqrt((g.pos.x - 124) ^ 2 + (g.pos.y - 124) ^ 2)
  assert(rem <= Own.PAUSE_DEADZONE, "converged within PAUSE_DEADZONE: rem=" .. tostring(rem))
  eq(own.pausePadDriving, nil, "released pad stick once inside deadzone")
  eq(padLog[#padLog].mx, 0, "neutral release submitted")
  eq(padLog[#padLog].my, 0, "neutral release submitted")
  assert(stopCalls >= 1, "Stop braked residual momentum")
  eq(own.blockMode, "input", "re-engaged full AddInputBlock once stationary")

  -- Unlock cleanly removes all blocks and resets pause state.
  Own.frame(own, g, 1.200, mkSnap(11, 124, 124, nil, 315), SEAT, 40000, false, nil, hudWriter(g), padDriver)
  eq(own.blocked, nil)
  eq(own.pausePadDriving, nil)
  eq(heroTeleports, 0)
end)

test("D125 Play:step silences ReadLocalInput while localPad pause tracking is active (no feedback echo)", function()
  local Play = environment.import("client/play.lua")
  local now = 10.0
  local play = Play.new({ gettime = function() return now end }, { playerName = "G1" })
  local sent = {}
  play.client = {
    playerId = 1,
    seq = 0,
    streamMark = function() return 0 end,
    poll = function() return {} end,
    sendBoundaries = function(self, events)
      self.seq = self.seq + 1
      local pose
      for _, ev in ipairs(events or {}) do
        if ev.t == "E_POSE" then pose = ev end
      end
      sent[#sent + 1] = { vx = pose and pose.vx or 0, vy = pose and pose.vy or 0 }
      return true
    end,
    keepStream = function() return true end,
  }
  local Phi = environment.import("input/phi.lua")
  local readCalls = 0
  local game = {
    SampleIntent = function()
      readCalls = readCalls + 1
      return Phi.fromCli(nil, { moveX = 1, moveY = -1, aimDeg = 315 })
    end,
    LocalHeroLocation = function() return 100, 100 end,
    LocalHeroFacing = function() return 315 end,
  }

  -- Active pausePadDriving: must NOT read back local input or echo (1,-1) to authority.
  play.own.pausePadDriving = true
  play.own.pauseNeutralUntil = now + 0.15
  play:step(game, false)
  eq(readCalls, 0, "SampleIntent bypassed while pausePadDriving")
  eq(#sent, 1)
  eq(sent[1].vx, 0); eq(sent[1].vy, 0)

  -- Right after releasing pausePadDriving (within pauseNeutralUntil grace): still neutral!
  play.own.pausePadDriving = nil
  now = 10.05
  play:step(game, false)
  eq(readCalls, 0, "SampleIntent bypassed during post-release neutral grace")
  eq(sent[2].vx, 0); eq(sent[2].vy, 0)

  -- Once grace expires, normal SampleIntent resumes.
  now = 10.25
  play:step(game, false)
  eq(readCalls, 1, "SampleIntent resumes cleanly after grace")
  assert(sent[3].vx > 0 and sent[3].vy < 0, "resumed pose moves (+X,-Y)")
end)

test("Own.release clears H2TOwnSeat block upon returning from down state to Crossroads hub.mode == local", function()
  local Guest = environment.import("client/guest.lua")
  local Play = environment.import("client/play.lua")
  local now = 50.0
  local cfg = { playerName = "Host", diagnostics = false, welcomeSeconds = 20 }
  local play = Play.new({ gettime = function() return now end }, cfg)
  play.seat = SEAT
  play.client = {
    playerId = SEAT, seq = 0, maxPlayers = 4,
    streamMark = function() return 0 end,
    poll = function() return {}, nil end,
    sendBoundaries = function(c, events) c.seq = c.seq + 1; return true end,
    keepStream = function() return false end,
    close = function() end,
  }
  local g = engine(120, 200)
  Own.record(play.own, 3, 120, 200, 0)
  Own.frame(play.own, g, 1.0, snap(40, 3, 300, 310, { hp = 0, mhp = 30, mp = 0, mmp = 100 }), SEAT, 40000, false, nil, hudWriter(g))
  eq(play.own.blocked, true, "down blocks own seat input")
  eq(play.own.blockMode, "input", "AddInputBlock H2TOwnSeat active")
  eq(count(g.calls, "AddInputBlock H2TOwnSeat"), 1)
  eq(count(g.calls, "RemoveInputBlock H2TOwnSeat"), 0)

  -- Transition back to Crossroads Hub_Main in local mode: Guest.frame must release H2TOwnSeat!
  g.CurrentHubRoom = { Name = "Hub_Main" }
  g.HubRoomData = { Hub_Main = { Name = "Hub_Main" } }
  play.view.hub = {
    mode = "local", map = "Hub_Main", peers = {},
    installs = 1, leaves = 0, chunks = 0, bytes = 0, versions = 0, commits = 0, nacks = 0, errors = 0, staged = {}, stagedV = 0, checks = 0, reinstalls = 0,
  }
  play.view.snaps = { { tick = 41, room = { name = "Hub_Main", mode = "local" }, ents = {} } }
  Guest.frame(Guest.new(), {
    g = g, play = play,
    game = {
      ReadLocalInput = function() return { moveX = 0, moveY = 0, buttons = 0 } end,
      SampleLocalControls = function() end,
      UpdateLocalPad = function() error("human mode must not call UpdateLocalPad") end,
      HeroId = function() return 40000 end,
      LocalHeroLocation = function() return 300, 310 end,
      LocalHeroFacing = function() return 0 end,
    },
    gateState = nil,
    modules = { View = { names = function() return {} end }, Own = Own },
    config = cfg, log = { warning = function() end }, puppetReport = function() end,
    gui = { is_open = function() return false end }, generation = 1, now = now,
  })
  eq(count(g.calls, "RemoveInputBlock H2TOwnSeat"), 1, "RemoveInputBlock H2TOwnSeat called in Hub_Main local mode")
  eq(play.own.blocked, nil, "own.blocked cleared on return to Crossroads")
  eq(play.own.blockMode, nil, "own.blockMode cleared on return to Crossroads")
  eq(play.own.pausedBy, nil, "own.pausedBy cleared on return to Crossroads")
  eq(play.own.padPhase, "d137-predictor", "D137 pad-less client predictor phase")
end)

test("BoonMenu / menuOpen forces combat-only block (never AddInputBlock or pad_drive) even when hud.blk ~= nil", function()
  local function engineCombat(x, y)
    local g = engine(x, y)
    g.ToggleCombatControl = function(keys, enabled, name)
      g.calls[#g.calls + 1] = ("ToggleCombatControl %s %s"):format(tostring(enabled), tostring(name))
    end
    g.TogglePlayerMove = function(enabled, name)
      g.calls[#g.calls + 1] = ("TogglePlayerMove %s %s"):format(tostring(enabled), tostring(name))
    end
    g.ClearCombatControlBlock = function(name)
      g.calls[#g.calls + 1] = "ClearCombatControlBlock " .. tostring(name)
    end
    return g
  end

  -- Case 1: menuOpen == true, hud.blk == nil (reason == "menu") -> combat only, no AddInputBlock, resumes when closed.
  local own1 = Own.new({})
  local g1 = engineCombat(100, 100)
  Own.frame(own1, g1, 1.0, snap(40, 3, 100, 100), SEAT, 40000, true, nil, hudWriter(g1))
  eq(own1.pausedBy, "menu")
  eq(own1.blockMode, "combat", "menuOpen with hud.blk == nil uses combat block")
  eq(count(g1.calls, "AddInputBlock"), 0, "AddInputBlock must NOT be called when menuOpen == true")
  eq(count(g1.calls, "ToggleCombatControl false H2TOwnSeat"), 1)
  eq(count(g1.calls, "TogglePlayerMove false H2TOwnSeat"), 1)
  Own.frame(own1, g1, 1.05, snap(41, 3, 100, 100), SEAT, 40000, false, nil, hudWriter(g1))
  eq(own1.blocked, nil, "block cleared when menuOpen returns false")
  eq(own1.blockMode, nil)
  eq(count(g1.calls, "ClearCombatControlBlock H2TOwnSeat"), 1)
  eq(count(g1.calls, "TogglePlayerMove true H2TOwnSeat"), 1)

  -- Case 2: menuOpen == true AND hud.blk ~= nil (reason == "blocked", real multiplayer BoonMenu!):
  -- even after an earlier AddInputBlock frame and with an active padDriver, must switch to combat, remove H2TOwnSeat, and never drive pad.
  local own2 = Own.new({})
  local g2 = engineCombat(100, 100)
  local padCalls = 0
  local padDriver = {
    ready = function() return true end,
    drive = function() padCalls = padCalls + 1; return true end,
  }
  Own.frame(own2, g2, 1.0, snap(50, 3, 100, 100, { hp = 30, mhp = 30, mp = 0, mmp = 0, blk = { boon = true } }), SEAT, 40000, false, nil, hudWriter(g2), padDriver)
  eq(own2.blockMode, "input", "without menuOpen, authority blk starts input block")
  eq(count(g2.calls, "AddInputBlock H2TOwnSeat"), 1)

  Own.frame(own2, g2, 1.05, snap(51, 3, 100, 100, { hp = 30, mhp = 30, mp = 0, mmp = 0, blk = { boon = true } }), SEAT, 40000, true, nil, hudWriter(g2), padDriver)
  eq(own2.pausedBy, "blocked")
  eq(own2.blockMode, "combat", "menuOpen + hud.blk must switch from input to combat")
  eq(own2.pauseAllowPad, nil, "pad_drive disabled while menuOpen == true")
  eq(padCalls, 0, "virtual pad never called while menuOpen == true")
  eq(count(g2.calls, "AddInputBlock H2TOwnSeat"), 1, "no new AddInputBlock while menuOpen == true")
  eq(count(g2.calls, "RemoveInputBlock H2TOwnSeat"), 1, "prior AddInputBlock removed immediately")

  -- Closing BoonMenu and releasing authority blk resumes normal play cleanly.
  Own.frame(own2, g2, 1.10, snap(52, 3, 100, 100), SEAT, 40000, false, nil, hudWriter(g2), padDriver)
  eq(own2.blocked, nil)
  eq(own2.blockMode, nil)
end)

test("D137 pad-less: src/client/local_seat.lua is retired and Predictor replaces localPad", function()
  local f = io.open("src/client/local_seat.lua", "rb")
  if f then f:close() end
  eq(f, nil, "src/client/local_seat.lua must not exist in D137")
  local Predictor = environment.import("client/predictor.lua")
  local p = Predictor.new({ seat = 2, x = 10, y = 20 })
  eq(p.seat, 2)
end)

test("scripted locomotion drives native Unit Move with reusable InvisibleTarget marker instead of ApplyForce drift", function()
  local own = Own.new({})
  local heroX, heroY = 1000, 2000
  local heroSpeed = 0 -- simulates interrupted HubPresentation leaving Speed=0
  local nextMarkerId = 70001
  local markers = {}
  local moveCalls, stopCalls, haltCalls, forceCalls, animCalls, moveBlocks = 0, 0, 0, 0, 0, {}
  local lastMoveArgsLoco = nil
  local g = {
    SessionState = { MapLoads = 1 },
    ActiveScreens = {},
    GetLocation = function(args)
      if args.Id == 40000 then return { X = heroX, Y = heroY } end
      if markers[args.Id] then return { X = markers[args.Id].x, Y = markers[args.Id].y } end
    end,
    GetAngle = function() return 0 end,
    IdExists = function(args) return args.Id == 40000 or markers[args.Id] ~= nil end,
    SpawnObstacle = function(args)
      local id = nextMarkerId
      nextMarkerId = nextMarkerId + 1
      markers[id] = { x = args.LocationX, y = args.LocationY, name = args.Name }
      return id
    end,
    Teleport = function(args)
      if markers[args.Id] then
        markers[args.Id].x, markers[args.Id].y = args.OffsetX, args.OffsetY
      end
    end,
    Destroy = function(args) markers[args.Id] = nil end,
    GetUnitDataValue = function(args)
      if args.Id == 40000 and args.Property == "Speed" then return heroSpeed end
    end,
    SetUnitProperty = function(args)
      if args.DestinationId == 40000 and args.Property == "Speed" then
        heroSpeed = args.Value
      end
    end,
    AddInputBlock = function(args)
      moveBlocks[#moveBlocks + 1] = "add:" .. tostring(args and args.Name)
    end,
    RemoveInputBlock = function(args)
      moveBlocks[#moveBlocks + 1] = "rem:" .. tostring(args and args.Name)
    end,
    Move = function(args)
      if args.Id == 40000 then
        moveCalls = moveCalls + 1
        lastMoveArgsLoco = args
      end
    end,
    Stop = function(args)
      if args.Id == 40000 then stopCalls = stopCalls + 1 end
    end,
    Halt = function(args)
      if args.Id == 40000 then haltCalls = haltCalls + 1 end
    end,
    ApplyForce = function() forceCalls = forceCalls + 1 end,
    SetAnimation = function() animCalls = animCalls + 1 end,
  }

  -- Frame 1: walk +x at normal speed -> repairs Speed=0 to 540, spawns 1 InvisibleTarget at (1320, 2000), calls g.Move
  own.scriptedDrive = true
  own.scriptedMove = { x = 1.0, y = 0.0, sprint = false }
  Own.driveScriptedLocal(own, g, 40000, 1.0, { ObjectId = 40000 })
  eq(forceCalls, 0, "must not use ApplyForce knockback when Unit::Move + SpawnObstacle exist")
  eq(animCalls, 0, "must let C++ Unit::Move drive StartGraphic/MoveGraphic natively")
  eq(moveCalls, 1)
  eq(lastMoveArgsLoco.SuccessDistance, 32, "stepScriptedLocomotion must pass SuccessDistance=32 (never 6)")
  eq(lastMoveArgsLoco.LookAheadMultiplier, 2.0, "stepScriptedLocomotion must pass LookAheadMultiplier=2.0")
  eq(lastMoveArgsLoco.ContinueToGoal, true)
  eq(heroSpeed, 540, "repairs Speed=0 to 540")
  eq(moveBlocks[1], "add:H2TScriptedMove", "engages AddInputBlock like retail MoveHeroToRoomPosition while Unit::Move runs")
  eq(own.scriptedMarker, 70001)
  eq(markers[70001].x, 1320)
  eq(markers[70001].y, 2000)

  -- Frame 2 (+16ms, moved 9px along +x, same heading): does NOT spam g.Move or spawn new marker
  heroX = 1009
  Own.driveScriptedLocal(own, g, 40000, 1.016, { ObjectId = 40000 })
  eq(moveCalls, 1, "steady straight run does not re-issue g.Move every 16ms frame")
  eq(nextMarkerId, 70002, "reuses single room marker")

  -- Frame 2b (+0.25s elapsed with 2-deg heading jitter, still >128px from marker): does NOT spam g.Move every 0.22s
  heroX = 1135
  own.scriptedMove = { x = math.cos(math.rad(2.0)), y = math.sin(math.rad(2.0)), sprint = false }
  Own.driveScriptedLocal(own, g, 40000, 1.25, { ObjectId = 40000 })
  eq(moveCalls, 1, "2-deg heading jitter and 0.25s elapsed must not restart C++ A*")

  -- Frame 3: turn heading to +y with sprint=true -> reuses marker 70001, updates Speed to 675, issues g.Move immediately
  own.scriptedMove = { x = 0.0, y = 1.0, sprint = true }
  Own.driveScriptedLocal(own, g, 40000, 1.266, { ObjectId = 40000 })
  eq(moveCalls, 2, "heading change immediately steers marker and updates g.Move")
  eq(nextMarkerId, 70002, "still reuses single marker 70001")
  eq(heroSpeed, 675, "sprint scales unit Speed to 675")
  eq(markers[70001].x, 1135)
  eq(markers[70001].y, 2320)

  -- Frame 4: stop -> restores base Speed 540 and calls Stop + Halt
  own.scriptedMove = { x = 0.0, y = 0.0, sprint = false }
  Own.driveScriptedLocal(own, g, 40000, 1.282, { ObjectId = 40000 })
  eq(heroSpeed, 540, "restores base Speed 540 on stop")
  eq(stopCalls, 1)
  eq(haltCalls, 1)
  eq(own.scriptedMoving, false)
  eq(moveBlocks[#moveBlocks], "rem:H2TScriptedMove", "releases H2TScriptedMove immediately on stop")

  -- Frame 5-7: direct engine navigation goal (Own.setNavGoal) delegates DestinationId directly to C++ Move
  local lastMoveArgs, facedTarget = nil, nil
  local inputAllowedExt = true
  g.IsInputAllowed = function() return inputAllowedExt end
  g.AngleTowardTarget = function(args) facedTarget = args.DestinationId end
  g.Move = function(args)
    if args.Id == 40000 then
      moveCalls = moveCalls + 1
      lastMoveArgs = args
    end
  end
  markers[560662] = { x = 1600, y = 2000, name = "QuestLog" }
  assert(Own.setNavGoal(own, { targetId = 560662, successDist = 180 }))
  Own.driveScriptedLocal(own, g, 40000, 2.0, { ObjectId = 40000 })
  eq(moveCalls, 3, "setNavGoal issues single engine Move to targetId")
  eq(lastMoveArgs.DestinationId, 560662, "hands targetId directly to C++ Unit::Move")
  eq(lastMoveArgs.LookAheadMultiplier, 2.0)
  eq(own.scriptedMoveBlocked, true)

  -- Temporary external DistanceTriggers presentation (IsInputAllowed == false) pauses and resumes cleanly
  inputAllowedExt = false
  Own.driveScriptedLocal(own, g, 40000, 2.2, { ObjectId = 40000 })
  eq(own.scriptedMoveBlocked, nil, "releases H2TScriptedMove during external presentation lock")
  inputAllowedExt = true
  heroX = 1320
  Own.driveScriptedLocal(own, g, 40000, 2.5, { ObjectId = 40000 })
  eq(moveCalls, 4, "automatically resumes engine Move after external presentation lock")

  -- Arrival within successDist stops unit, faces targetId natively, and clears goal
  heroX = 1440
  Own.driveScriptedLocal(own, g, 40000, 3.0, { ObjectId = 40000 })
  eq(own.scriptedNavGoal, nil, "clears navGoal on arrival")
  eq(own.scriptedMoveBlocked, nil, "releases H2TScriptedMove on arrival")
  eq(facedTarget, 560662, "uses native AngleTowardTarget on arrival")

  -- Room reload in HubLocal (MapLoads increments) clears stale scriptedNavGoal & H2TScriptedMove
  assert(Own.setNavGoal(own, { x = 7800, y = 10800, successDist = 120 }))
  Own.driveScriptedLocal(own, g, 40000, 3.2, { ObjectId = 40000 })
  assert(own.scriptedNavGoal ~= nil)
  g.SessionState.MapLoads = 2
  Own.driveScriptedLocal(own, g, 40000, 3.4, { ObjectId = 40000 })
  eq(own.scriptedNavGoal, nil, "HubLocal MapLoads change clears stale scriptedNavGoal")
  eq(own.scriptedMoveBlocked, nil, "HubLocal MapLoads change releases H2TScriptedMove")
end)

test("sub-tick duplicate viewTick pose records and nav_engine reconciliation never cancel C++ Unit::Move", function()
  local own = Own.new({ ownDeadband = 6, ownSnapThreshold = 96 })
  -- Two 60Hz client frames within the same 30Hz authority viewTick=2210:
  Own.record(own, 2210, 6350.0, 8830.0, 1.000, true, 26.5)
  Own.seal(own, 2210, 6350.0, 8830.0, 1.000, 26.5)
  Own.record(own, 2210, 6359.0, 8826.0, 1.016, true, 26.5)
  Own.seal(own, 2210, 6359.0, 8826.0, 1.016, 26.5)
  eq(#own.order, 1, "does not push duplicate seq into own.order")

  -- Authority first acks Frame A (6350, 8830) with ack=2210: 0 error, no backward -9px pull!
  local a1 = Own.reconcile(own, snap(2211, 2210, 6350.0, 8830.0), SEAT, 1.020)
  eq(a1.kind, "none", "first sub-tick ack matches segment start with zero spurious drift")
  near(a1.err, 0, "first sub-tick err")
  assert(own.history[2210] ~= nil, "retains seq=2210 record for second sub-tick ack")

  -- Authority next acks Frame B (6359, 8826) with ack=2210: 0 error, record settled!
  local a2 = Own.reconcile(own, snap(2212, 2210, 6359.0, 8826.0), SEAT, 1.036)
  eq(a2.kind, "none", "second sub-tick ack matches segment end with zero drift")
  near(a2.err, 0, "second sub-tick err")
  eq(own.history[2210], nil, "drops seq=2210 after final sub-tick ack")

  -- While nav_engine is active, sub-threshold smooth drift never calls g.Teleport on heroId
  local teleports, moveCalls = 0, 0
  local hx, hy = 6400.0, 8800.0
  local g = {
    GetLocation = function(args)
      if args.Id == 40000 then return { X = hx, Y = hy } end
      return { X = 6900.0, Y = 8740.0 }
    end,
    IdExists = function() return true end,
    SpawnObstacle = function() return 99001 end,
    Teleport = function(args)
      if args.Id == 40000 then
        teleports = teleports + 1
        hx, hy = args.OffsetX, args.OffsetY
      end
    end,
    Move = function(args)
      if args.Id == 40000 then moveCalls = moveCalls + 1 end
    end,
    AddInputBlock = function() end,
    RemoveInputBlock = function() end,
    SetUnitProperty = function() end,
    GetUnitDataValue = function() return 540 end,
  }
  assert(Own.setNavGoal(own, { x = 6900.0, y = 8740.0, successDist = 44.0 }))
  Own.record(own, 2215, 6400.0, 8800.0, 1.10, true, 0)
  Own.seal(own, 2215, 6400.0, 8800.0, 1.10, 0)
  Own.frame(own, g, 1.12, snap(2216, 2215, 6385.0, 8800.0), SEAT, 40000, false)
  Own.frame(own, g, 1.14, snap(2216, 2215, 6385.0, 8800.0), SEAT, 40000, false)
  eq(moveCalls, 1, "issues C++ Unit::Move")
  eq(teleports, 0, "never calls g.Teleport micro-smoothing on heroId during active nav_engine Move")
end)

test("continueToGoal waypoint pass-through and seamless nav_engine -> move handoff never issue Stop/Halt or hero Teleport", function()
  local own = Own.new({ ownDeadband = 6, ownSnapThreshold = 96 })
  local hx, hy = 6000.0, 8800.0
  local moveLog, stopCalls, haltCalls, heroTeleports = {}, 0, 0, 0
  local markers = {}
  local g = {
    SessionState = { MapLoads = 1 },
    GetLocation = function(args)
      if args.Id == 40000 then return { X = hx, Y = hy } end
      if markers[args.Id] then return { X = markers[args.Id].x, Y = markers[args.Id].y } end
    end,
    GetAngle = function() return 0 end,
    IdExists = function(args) return args.Id == 40000 or markers[args.Id] ~= nil end,
    SpawnObstacle = function(args)
      markers[91001] = { x = args.LocationX, y = args.LocationY }
      return 91001
    end,
    Teleport = function(args)
      if args.Id == 40000 then
        heroTeleports = heroTeleports + 1
        hx, hy = args.OffsetX, args.OffsetY
      elseif markers[args.Id] then
        markers[args.Id].x, markers[args.Id].y = args.OffsetX, args.OffsetY
      end
    end,
    Move = function(args)
      if args.Id == 40000 then moveLog[#moveLog + 1] = args end
    end,
    Stop = function(args)
      if args.Id == 40000 then stopCalls = stopCalls + 1 end
    end,
    Halt = function(args)
      if args.Id == 40000 then haltCalls = haltCalls + 1 end
    end,
    AddInputBlock = function() end,
    RemoveInputBlock = function() end,
    SetUnitProperty = function() end,
    GetUnitDataValue = function() return 540 end,
  }

  -- 1. Intermediate pass-through waypoint (continueToGoal = true) sets ContinueToGoal=true on C++ Move
  assert(Own.setNavGoal(own, { x = 6200.0, y = 8800.0, successDist = 48.0, continueToGoal = true }))
  Own.frame(own, g, 2.00, snap(100, 99, 6000.0, 8800.0), SEAT, 40000, false)
  eq(#moveLog, 1, "issues initial waypoint Move")
  eq(moveLog[1].ContinueToGoal, true, "pass-through waypoint sets ContinueToGoal=true")
  eq(moveLog[1].SuccessDistance, 48, "pass-through waypoint preserves >=32px SuccessDistance (prevents 6px overshoot boomerang)")

  -- 2. Crossing inside successDist (dist=10 <= 24) does NOT call Stop or Halt while waiting for next subgoal
  hx = 6190.0
  Own.frame(own, g, 2.05, snap(101, 100, 6190.0, 8800.0), SEAT, 40000, false)
  eq(stopCalls, 0, "zero Stop calls on intermediate waypoint arrival")
  eq(haltCalls, 0, "zero Halt calls on intermediate waypoint arrival")
  assert(own.scriptedNavGoal ~= nil, "keeps pass-through goal alive during handoff grace")

  -- 3. Updating to next waypoint steers marker & re-issues Move with zero Stop/Halt
  assert(Own.setNavGoal(own, { x = 6500.0, y = 8800.0, successDist = 24.0, continueToGoal = true }))
  Own.frame(own, g, 2.08, snap(102, 101, 6195.0, 8800.0), SEAT, 40000, false)
  eq(#moveLog, 2, "steers C++ Move to next waypoint")
  eq(stopCalls, 0, "zero Stop calls across waypoint handoff")
  eq(haltCalls, 0, "zero Halt calls across waypoint handoff")

  -- 4. Seamless transition from nav_engine -> scriptedMove ("move") issues ContinueToGoal Move in same frame with zero Stop/Halt
  own.scriptedDrive = true
  own.scriptedMove = { x = 1.0, y = 0.0, sprint = false }
  Own.record(own, 103, 6210.0, 8800.0, 2.10, true, 0)
  Own.seal(own, 103, 6210.0, 8800.0, 2.10, 0)
  hx = 6210.0
  -- Include sub-threshold 18px authority lag to verify "move" mode ALSO suppresses hero Teleport micro-smoothing
  Own.frame(own, g, 2.12, snap(104, 103, 6192.0, 8800.0), SEAT, 40000, false)
  Own.frame(own, g, 2.14, snap(104, 103, 6192.0, 8800.0), SEAT, 40000, false)
  eq(own.scriptedMoveMode, "move", "transitions cleanly to move mode")
  eq(own.scriptedNavGoal, nil, "clears navGoal on move handoff")
  eq(#moveLog, 3, "re-issues Unit::Move(ContinueToGoal=true) in same handoff frame")
  eq(moveLog[3].ContinueToGoal, true, "move mode keeps ContinueToGoal=true")
  eq(stopCalls, 0, "zero Stop calls on nav_engine -> move handoff")
  eq(haltCalls, 0, "zero Halt calls on nav_engine -> move handoff")
  eq(heroTeleports, 0, "zero hero Teleport micro-smoothing while scriptedMoveMode == move")
end)

test("pauseDrive settleGrace suppresses 17-33ms Move/Stop chatter and caches unchanged pauseMarker coordinates", function()
  local own = Own.new({ ownPauseSettleGraceSec = 0.08 })
  local g = engine(100, 100)
  local markers, markerTeleports, moveCalls, stopCalls = {}, 0, 0, 0
  g.SessionState = { MapLoads = 3 }
  g.SpawnObstacle = function(args)
    markers[9501] = { x = args.LocationX, y = args.LocationY }
    return 9501
  end
  g.IdExists = function(args) return markers[args.Id] ~= nil end
  g.Teleport = function(args)
    if markers[args.Id] then
      markerTeleports = markerTeleports + 1
      markers[args.Id].x, markers[args.Id].y = args.OffsetX, args.OffsetY
    end
  end
  g.Move = function() moveCalls = moveCalls + 1 end
  g.Stop = function() stopCalls = stopCalls + 1 end
  g.GetAngle = function() return 0 end
  g.SetGoalAngle = function() end

  local function mkPauseSnap(tick, x, y)
    local s = snap(tick, 0, x, y, { hp = 30, mhp = 30, mp = 50, mmp = 100, blk = { "LeaveRoom" } })
    s.ents[2].a = 0
    return s
  end

  -- Snapshot 1 (t=1.00): start pause walk toward (130, 100)
  Own.frame(own, g, 1.00, mkPauseSnap(10, 130, 100), SEAT, 40000, false, nil, hudWriter(g))
  eq(moveCalls, 1, "initial pause Move issued")
  eq(markerTeleports, 0, "spawned marker at target without redundant Teleport")

  -- Snapshot 2 (t=1.03): authority advances to (160, 100), setting own.pauseMovedAt = 1.03
  g.pos.x = 128
  Own.frame(own, g, 1.03, mkPauseSnap(11, 160, 100), SEAT, 40000, false, nil, hudWriter(g))
  eq(moveCalls, 2, "steered pause Move to new target")
  eq(markerTeleports, 1, "teleported marker when target coordinates changed")

  -- Snapshot 3 (t=1.05, +20ms < 80ms settleGrace): hero enters deadzone while authority sample repeats (160, 100) -> MUST NOT chatter Stop!
  g.pos.x = 157
  Own.frame(own, g, 1.05, mkPauseSnap(12, 160, 100), SEAT, 40000, false, nil, hudWriter(g))
  eq(stopCalls, 0, "settleGrace prevents 20ms intermediate Stop chatter during doorway walk")
  eq(own.pauseMoving, true, "keeps pauseMoving active inside settleGrace")

  -- Snapshot 4 (t=1.07, still target 160,100 while outside deadzone): unchanged marker coordinate skips redundant Teleport
  g.pos.x = 150
  Own.frame(own, g, 1.07, mkPauseSnap(13, 160, 100), SEAT, 40000, false, nil, hudWriter(g))
  eq(markerTeleports, 1, "reuses pauseMarker without redundant Teleport when target rounded coords unchanged")

  -- Snapshot 5 (t=1.15, +120ms >= 80ms settleGrace): authority truly settled -> Stop brakes cleanly once
  g.pos.x = 157
  Own.frame(own, g, 1.15, mkPauseSnap(14, 160, 100), SEAT, 40000, false, nil, hudWriter(g))
  eq(stopCalls, 1, "Stop fires once after settleGrace expires")
  eq(own.pauseMoving, nil, "clears pauseMoving after true settle")
end)

test("RoomEntrance finish-hyperplane crossing never issues 180-deg reverse Move; off-NavMesh portal activates on Frame 0", function()
  -- Part A: Geometric finish-hyperplane crossing (even at 35px > 24px, inside threshold) + pause release authA alignment
  local own = Own.new({ ownPauseSettleGraceSec = 0.08 })
  local g = engine(100, 100)
  local moveCalls, stopCalls = 0, 0
  local heroAngle = 35
  g.SessionState = { MapLoads = 4 }
  g.SpawnObstacle = function() return 9601 end
  g.IdExists = function(args) return args.Id == 9601 or args.Id == 40000 end
  g.Teleport = function(args)
    if args.Id == 40000 then g.pos.x, g.pos.y = args.OffsetX, args.OffsetY end
  end
  g.Move = function()
    moveCalls = moveCalls + 1
  end
  g.Stop = function() stopCalls = stopCalls + 1 end
  g.GetAngle = function() return heroAngle end
  g.SetAngle = function(args) if args.Id == 40000 then heroAngle = args.Angle end end
  g.SetGoalAngle = function(args) if args.Id == 40000 then heroAngle = args.Angle end end

  local function mkEntSnap(tick, x, y, blk, ang)
    local s = snap(tick, 0, x, y, { hp = 30, mhp = 30, mp = 50, mmp = 100, blk = blk })
    s.ents[2].a = ang or 35
    return s
  end

  -- Frame 1-2: walking along +x toward (200, 100)
  Own.frame(own, g, 1.00, mkEntSnap(10, 150, 100, { "RoomEntrance" }, 35), SEAT, 40000, false, nil, hudWriter(g))
  g.pos.x = 148
  Own.frame(own, g, 1.03, mkEntSnap(11, 200, 100, { "RoomEntrance" }, 35), SEAT, 40000, false, nil, hudWriter(g))
  eq(moveCalls, 2)

  -- Frame 3: authority settles at (200, 100) (authMoved == false), while local ContinueToGoal momentum skidded 35px past to (235, 100)!
  g.pos.x = 235
  Own.frame(own, g, 1.06, mkEntSnap(12, 200, 100, { "RoomEntrance" }, 35), SEAT, 40000, false, nil, hudWriter(g))
  eq(moveCalls, 2, "must NOT issue a 3rd reverse Move backward across finish hyperplane from 235 -> 200")

  -- Frame 4: RoomEntrance unlocks -> aligns facing to authA (35 deg) even if local angle drifted
  heroAngle = 258.5
  Own.frame(own, g, 1.10, mkEntSnap(13, 200, 100, nil, 35), SEAT, 40000, false, nil, hudWriter(g))
  near(heroAngle, 35, "pause release restores authority entrance facing 35 deg")

  -- Part B1: Outward exit portal past outer NavMesh boundary (x > 7872.5) activates on Frame 0 and locks Thing.Graphic = MelinoeRun -> Default
  local ownExit = Own.new({})
  local gExit = engine(7872.5, 8426.0)
  local exitAnim = nil
  local exitGraphic = nil
  local exitMoveCalls = 0
  gExit.SessionState = { MapLoads = 4 }
  gExit.SpawnObstacle = function() return 9602 end
  gExit.IdExists = function() return true end
  gExit.IsLocationBlocked = function(args)
    local baseX = (args.Id == 9602 and (ownExit.pauseMarkerX or 7900.0)) or gExit.pos.x
    return (baseX + (args.OffsetX or 0)) > 7872.5
  end
  gExit.GetUnitDataValue = function(args)
    if args.Id == 40000 and args.Property == "Speed" then return 600 end
  end
  gExit.Teleport = function(args)
    if args.Id == 40000 then gExit.pos.x, gExit.pos.y = args.OffsetX, args.OffsetY end
  end
  gExit.Move = function() exitMoveCalls = exitMoveCalls + 1 end
  gExit.Stop = function() end
  gExit.SetAnimation = function(args) exitAnim = args.Name end
  gExit.SetThingProperty = function(args)
    if args.DestinationId == 40000 and args.Property == "Graphic" then exitGraphic = args.Value end
  end
  gExit.GetAngle = function() return 39 end
  gExit.SetAngle = function() end
  gExit.SetGoalAngle = function() end

  Own.frame(ownExit, gExit, 2.000, mkEntSnap(20, 7900.0, 8404.0, { "stock:LeaveRoom" }, 39), SEAT, 40000, false, nil, hudWriter(gExit))
  eq(ownExit.pausePortalDirect, true, "Frame 0 past outer NavMesh boundary activates collision-free portal motion")
  eq(exitMoveCalls, 0, "must never issue a NavMesh-clamped Move onto exterior void")
  eq(exitAnim, "MelinoeRun", "portal glide starts MelinoeRun animation on Frame 0")
  eq(exitGraphic, "MelinoeRun", "portal glide binds Thing.Graphic = MelinoeRun so _PlayerUnit never reverts to Idle")

  Own.frame(ownExit, gExit, 2.018, mkEntSnap(21, 7928.5, 8380.5, { "stock:LeaveRoom" }, 39), SEAT, 40000, false, nil, hudWriter(gExit))
  assert(gExit.pos.x > 7880.0 and gExit.pos.y < 8420.0, "hero advances smoothly on very next frame at live unit Speed=600")
  Own.release(ownExit, gExit, nil, 40000, 2.040)
  eq(exitGraphic, "Default", "releasing portal glide restores Thing.Graphic = Default")

  -- Part B2: Inward RoomEntranceStandard starting off-NavMesh at HeroStartPoint (5838.5, 9882) toward walkable floor (x >= 5940)
  -- MUST drive 100% native C++ Unit::Move from Frame 0 (zero pausePortalDirect / Teleport idle drift!)
  local ownEnt = Own.new({})
  local gEnt = engine(5838.5, 9882.0)
  local entMoveCalls = 0
  local entHeroTeleports = 0
  gEnt.SessionState = { MapLoads = 5 }
  gEnt.SpawnObstacle = function() return 9603 end
  gEnt.IdExists = function() return true end
  gEnt.IsLocationBlocked = function(args)
    local baseX = (args.Id == 9603 and (ownEnt.pauseMarkerX or 5846.0)) or gEnt.pos.x
    return (baseX + (args.OffsetX or 0)) < 5940.0
  end
  gEnt.Teleport = function(args)
    if args.Id == 40000 then
      entHeroTeleports = entHeroTeleports + 1
      gEnt.pos.x, gEnt.pos.y = args.OffsetX, args.OffsetY
    end
  end
  gEnt.Move = function() entMoveCalls = entMoveCalls + 1 end
  gEnt.Stop = function() end
  gEnt.GetAngle = function() return 35 end
  gEnt.SetAngle = function() end
  gEnt.SetGoalAngle = function() end

  -- Frame 1: both hero (5838.5) and first 30Hz snapshot marker (5846.0) are still behind the entrance archway (< 5940),
  -- while walkable floor (>= 5940) lies ahead along the forward travel ray!
  local lastEntMoveArgs = nil
  gEnt.Move = function(args)
    entMoveCalls = entMoveCalls + 1
    lastEntMoveArgs = args
  end
  Own.frame(ownEnt, gEnt, 3.000, mkEntSnap(30, 5846.0, 9876.5, { "stock:RoomEntrance" }, 35), SEAT, 40000, false, nil, hudWriter(gEnt))
  eq(ownEnt.pausePortalDirect, nil, "inward room entrance must NOT enter pausePortalDirect")
  eq(ownEnt.pauseDriveMode, "move_fallback", "inward room entrance drives native C++ Unit::Move from Frame 0")
  eq(entMoveCalls, 1, "issues native C++ Unit::Move on Frame 0")
  eq(entHeroTeleports, 0, "zero hero Teleport drift during room entrance")
  assert((ownEnt.pauseMarkerX or 0) >= 5940.0, "off-NavMesh entrance intermediate snapshot projects pauseMarker onto walkable floor >= 5940")
  eq(lastEntMoveArgs and lastEntMoveArgs.ContinueToGoal, true, "projected inward entrance Move sets ContinueToGoal=true")

  -- Part B3: Retail RoomEntranceStandard HeroStart -> HeroEnd single-shot latch across closed doorway rock barrier
  -- (e.g. F_Combat01: HeroStart=(5838.5,9882) sits in an exterior pocket outside a 280px doorway rock cluster,
  -- HeroEnd=(6174.7,9647.2) sits inside the main room; must issue Move(..., DestinationId=HeroEnd, SuccessDistance=32)
  -- ONCE at Speed=540 without re-issuing Move mid-rock across intermediate 30Hz doorway snapshots)
  local ownLatch = Own.new({})
  local gLatch = engine(5838.5, 9882.0)
  local latchMoves = {}
  local unitProps = { Speed = 600 }
  gLatch.SessionState = { MapLoads = 8 }
  gLatch.CurrentRun.CurrentRoom = { Name = "F_Combat01" }
  gLatch.RoomData = { F_Combat01 = {} }
  gLatch.IdExists = function() return true end
  gLatch.GetIdsByType = function(args)
    if args.Name == "HeroStart" then return { 710001 } end
    if args.Name == "HeroEnd" then return { 710002 } end
    return {}
  end
  gLatch.GetClosest = function(args)
    return args.DestinationIds and args.DestinationIds[1] or nil
  end
  local baseGetLoc = gLatch.GetLocation
  gLatch.GetLocation = function(args)
    if args.Id == 710001 then return { X = 5838.5, Y = 9882.0 } end
    if args.Id == 710002 then return { X = 6174.7, Y = 9647.2 } end
    return baseGetLoc(args)
  end
  gLatch.GetUnitDataValue = function(args)
    if args.Property == "Speed" then return unitProps.Speed end
    return nil
  end
  gLatch.SetUnitProperty = function(args)
    if args.DestinationId == 40000 then unitProps[args.Property] = args.Value end
  end
  gLatch.Move = function(args)
    latchMoves[#latchMoves + 1] = args
  end
  gLatch.Stop = function() end
  gLatch.Halt = function() end
  gLatch.GetAngle = function() return 35 end
  gLatch.SetAngle = function() end
  gLatch.SetGoalAngle = function() end

  local doorwaySteps = {
    { 40, 3.000, 5846.0, 9876.5 },
    { 41, 3.033, 5890.5, 9846.0 },
    { 42, 3.066, 5934.5, 9815.0 },
    { 43, 3.100, 5993.5, 9773.5 },
    { 44, 3.133, 6030.5, 9748.0 },
    { 45, 3.166, 6082.0, 9711.5 },
    { 46, 3.200, 6126.5, 9681.0 },
    { 47, 3.233, 6148.5, 9665.5 },
  }
  for _, st in ipairs(doorwaySteps) do
    Own.frame(ownLatch, gLatch, st[2], mkEntSnap(st[1], st[3], st[4], { "stock:RoomEntrance" }, 35), SEAT, 40000, false, nil, hudWriter(gLatch))
    gLatch.pos.x, gLatch.pos.y = st[3], st[4]
  end
  eq(#latchMoves, 1, "HeroStart -> HeroEnd entrance issues single-shot C++ Unit::Move across all 8 intermediate doorway snapshots")
  eq(latchMoves[1].DestinationId, 710002, "single-shot entrance Move targets map HeroEnd obstacle directly")
  eq(latchMoves[1].SuccessDistance, 32, "single-shot entrance Move uses retail MoveHeroToRoomPosition SuccessDistance=32")
  eq(unitProps.Speed, 540, "entrance Move clamps unit Speed to retail default 540")
  Own.release(ownLatch, gLatch, nil, 40000, 3.400)
  eq(unitProps.Speed, 600, "releasing entrance latch restores hero's original Speed=600")

  -- Part B4: When StopsUnits doorway rock blocks HeroStart -> HeroEnd on Client (F_Combat01),
  -- entrance latches collision-free 60Hz MelinoeRun portal traversal from Frame 0 (zero NavMesh rock detour)
  -- and survives jitter-buffer view.alignedInst catch-up for the same room.inst without yanking/resetting.
  local ownRockEnt = Own.new({})
  local gRockEnt = engine(5838.5, 9882.0)
  local rockMoveCalls = 0
  local rockGraphic = "Default"
  gRockEnt.SessionState = { MapLoads = 9 }
  gRockEnt.CurrentRun.CurrentRoom = { Name = "F_Combat01" }
  gRockEnt.RoomData = { F_Combat01 = {} }
  gRockEnt.IdExists = function() return true end
  gRockEnt.GetIdsByType = function(args)
    if args.Name == "HeroStart" then return { 710001 } end
    if args.Name == "HeroEnd" then return { 710002 } end
    return {}
  end
  gRockEnt.GetClosest = function(args)
    return args.DestinationIds and args.DestinationIds[1] or nil
  end
  local baseRockLoc = gRockEnt.GetLocation
  gRockEnt.GetLocation = function(args)
    if args.Id == 710001 then return { X = 5838.5, Y = 9882.0 } end
    if args.Id == 710002 then return { X = 6174.7, Y = 9647.2 } end
    return baseRockLoc(args)
  end
  gRockEnt.HasLineOfSight = function() return false end
  gRockEnt.Move = function() rockMoveCalls = rockMoveCalls + 1 end
  gRockEnt.Stop = function() end
  gRockEnt.SetAnimation = function() end
  gRockEnt.SetThingProperty = function(args)
    if args.DestinationId == 40000 and args.Property == "Graphic" then rockGraphic = args.Value end
  end
  local rockAngle = 38.5
  gRockEnt.GetAngle = function() return rockAngle end
  gRockEnt.SetAngle = function(args) if args.Id == 40000 then rockAngle = args.Angle end end
  gRockEnt.SetGoalAngle = function(args) if args.Id == 40000 then rockAngle = args.Angle end end

  local mockView = { alignedInst = nil, alignments = 0 }
  local portalSteps = {
    { 40, 3.000, 5853.2, 9871.7 },
    { 41, 3.033, 5867.9, 9861.4 },
    { 42, 3.066, 5882.7, 9851.1 },
    { 43, 3.100, 5897.4, 9840.8 },
    { 44, 3.133, 5912.2, 9830.5 },
    { 45, 3.166, 5926.9, 9820.2 },
    { 46, 3.200, 5941.7, 9809.9 },
    { 47, 3.233, 5956.4, 9799.6 },
  }
  for idx, st in ipairs(portalSteps) do
    if idx == 3 then
      -- Simulate jitter-buffered view.alignedInst catching up to inst=1 mid-entrance
      mockView.alignedInst, mockView.alignments = 1, 1
    end
    local snapCur = mkEntSnap(st[1], st[3], st[4], { "stock:RoomEntrance" }, 35)
    Own.frame(ownRockEnt, gRockEnt, st[2], snapCur, SEAT, 40000, false, mockView, hudWriter(gRockEnt))
    Own.frame(ownRockEnt, gRockEnt, st[2] + 0.016, snapCur, SEAT, 40000, false, mockView, hudWriter(gRockEnt))
  end
  eq(rockMoveCalls, 0, "obstructed HeroStart -> HeroEnd doorway never invokes NavMesh A* g.Move around rocks")
  eq(ownRockEnt.pauseDriveMode, "portal_direct", "obstructed doorway holds portal_direct across all snapshots + alignment catch-up")
  eq(rockGraphic, "MelinoeRun", "obstructed doorway binds Thing.Graphic=MelinoeRun continuously without mid-walk reset")
  assert(gRockEnt.pos.x > 5930.0 and gRockEnt.pos.y < 9820.0, "hero advances smoothly along 35-deg doorway corridor at 540px/s")
  assert(math.abs(rockAngle - 35.0) < 2.0, "hero local facing holds monotonic ~35 deg with zero 121/293 deg rock spin")
  Own.release(ownRockEnt, gRockEnt, nil, 40000, 3.400)
  eq(rockGraphic, "Default", "releasing obstructed doorway entrance restores Thing.Graphic=Default")
end)

test("Game:ApplyOwnHud updates CurrentRun.Hero.Health, runs UpdateHealthUI, survives half-built HUDScreen, and refreshes recreated HUDScreen", function()
  local prevRom = environment.rom
  local healthUiRuns, manaUiRuns = 0, 0
  local mockG = {
    CurrentRun = {
      Hero = { Health = 30, MaxHealth = 30, Mana = 50, MaxMana = 50 },
      TooltipHeroHealth = 30,
    },
    FrameState = {},
    UIScriptsDeferred = {},
    HUDScreen = { Components = {} }, -- half-constructed: HealthBack/HealthFill not yet attached
    thread = function(fn) fn() end,
  }
  mockG.UpdateHealthUI = function()
    mockG.CurrentRun.TooltipHeroHealth = mockG.CurrentRun.Hero.Health
    -- Simulate retail HUDLogic.lua:357 indexing HealthBack.Id directly when HUDScreen ~= nil
    if mockG.HUDScreen ~= nil then
      assert(mockG.HUDScreen.Components.HealthBack.Id ~= nil)
    end
    healthUiRuns = healthUiRuns + 1
  end
  mockG.UpdateManaMeterUI = function()
    assert(mockG.HUDScreen.Components.ManaMeterBack.Id ~= nil)
    manaUiRuns = manaUiRuns + 1
  end
  environment.rom = { game = mockG }

  local Game = environment.import("hack/game.lua")
  local game = Game.new(nil)
  local own = Own.new({})
  local writer = function(values)
    if type(game.ApplyOwnHud) == "function" then
      return game:ApplyOwnHud(values)
    end
    return nil, 0
  end

  -- Step 1: Damage arrives while HUDScreen is half-built -> updates Hero.Health safely without crashing UpdateHealthUI
  Own.applyHud(own, { hp = 14, mhp = 30, mp = 35, mmp = 50 }, writer)
  eq(mockG.CurrentRun.Hero.Health, 14, "Hero.Health updated to 14")
  eq(healthUiRuns, 0, "UpdateHealthUI deferred until HealthBack/HealthFill exist")
  assert(own.hudWrites >= 2, "hudWrites preserves multi-return write count")

  -- Step 2: ShowHealthUI finishes attaching HealthBack/HealthFill -> next 30Hz snapshot refreshes HUD immediately!
  mockG.HUDScreen.Components.HealthBack = { Id = 701 }
  mockG.HUDScreen.Components.HealthFill = { Id = 702 }
  mockG.HUDScreen.Components.ManaMeterBack = { Id = 703 }
  mockG.HUDScreen.Components.ManaMeterFill = { Id = 704 }
  Own.applyHud(own, { hp = 14, mhp = 30, mp = 35, mmp = 50 }, writer)
  eq(healthUiRuns, 1, "UpdateHealthUI executes once HealthBack/HealthFill are ready")
  eq(manaUiRuns, 1, "UpdateManaMeterUI executes once ManaMeterBack/ManaMeterFill are ready")
  eq(mockG.CurrentRun.TooltipHeroHealth, 14, "TooltipHeroHealth matches live 14 HP")

  -- Step 3: Room transition recreates HUDScreen while HP is still 14/30 -> automatically refreshes new HUDScreen!
  mockG.CurrentRun.TooltipHeroHealth = 30
  mockG.HUDScreen = {
    Components = {
      HealthBack = { Id = 801 },
      HealthFill = { Id = 802 },
      ManaMeterBack = { Id = 803 },
      ManaMeterFill = { Id = 804 },
    },
  }
  Own.applyHud(own, { hp = 14, mhp = 30, mp = 35, mmp = 50 }, writer)
  eq(healthUiRuns, 2, "recreated HUDScreen triggers immediate UpdateHealthUI refresh")
  eq(mockG.CurrentRun.TooltipHeroHealth, 14, "recreated HUDScreen TooltipHeroHealth synced to 14")

  environment.rom = prevRom
end)

print(("own_seat: %d passed, %d failed"):format(passed, failures))
if failures > 0 then os.exit(1) end
