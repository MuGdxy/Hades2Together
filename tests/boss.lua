-- tools/milestone/boss.lua (M0 G8/G9, docs/milestone.md §7): guardian phases
-- through Damage and the run-clear screen, on a fake game whose Damage keeps
-- the retail rules the module relies on (one call ends 1 HP past the
-- AIEndHealthThreshold line, MinHealth, invulnerable flags, Phases).
-- tests/boss_stock.lua runs the same module on the installed retail scripts.
--   texlua tests/boss.lua
local Boss = assert(loadfile("tools/milestone/boss.lua"))()

local function eq(actual, expected, label)
  if actual ~= expected then
    error((label or "assert") .. ": expected " .. tostring(expected) .. ", got " .. tostring(actual), 2)
  end
end

local function has(list, pattern, label)
  for _, line in ipairs(list or {}) do if line:find(pattern) then return line end end
  error((label or "missing") .. ": no line matching '" .. pattern .. "' in " .. table.concat(list or {}, " | "), 2)
end

local function field(line, key) return line:match("[ ^]" .. key .. "=(%S+)") end

-- The retail rules of Damage/DamageEnemy the module depends on (CombatLogic.lua:1138-1600).
local function fakeGame()
  local g = { ActiveEnemies = {}, RequiredKillEnemies = {}, calls = {}, killed = {}, notified = {},
    CurrentRun = { CurrentRoom = { Name = "F_Boss01", Encounter = { Name = "BossHecate01", InProgress = true } },
      EncountersCompletedCache = {}, EnemyKills = {} },
    GameState = { EncountersCompletedCache = {}, EnemyKills = {} }, ActiveScreens = {} }
  g.multiplier = 1
  function g.Kill(unit, _)
    unit.IsDead = true
    g.killed[#g.killed + 1] = unit.Name
    g.ActiveEnemies[unit.ObjectId], g.RequiredKillEnemies[unit.ObjectId] = nil, nil
  end
  function g.Damage(victim, args)
    g.calls[#g.calls + 1] = args
    if victim.InvulnerableFlags and next(victim.InvulnerableFlags) then return end
    -- retail ProcessHealthBuffer: a hit shield takes the whole hit (CombatLogic.lua:1647)
    if (victim.HitShields or 0) > 0 then victim.HitShields = victim.HitShields - 1; return end
    local amount = math.floor(args.DamageAmount * (args.AttackerTable and g.multiplier or 1) + 0.5)
    if victim.AIEndHealthThreshold then
      local remaining = victim.Health - victim.MaxHealth * victim.AIEndHealthThreshold + 1
      if amount > remaining then amount = remaining end
    end
    victim.Health = victim.Health - amount
    if args.MinHealth and victim.Health < args.MinHealth then victim.Health = args.MinHealth end
    if victim.Health < 0 then victim.Health = 0 end
    if victim.AIEndHealthThreshold and victim.Health / victim.MaxHealth <= victim.AIEndHealthThreshold then
      if victim.Health > 0 or (victim.Phases and victim.CurrentPhase < victim.Phases) then
        victim.InvulnerableFlags = { AIStageTransition = true }
        victim.ReachedAIStageEnd = true
      end
    end
    if victim.Health <= 0 then
      if victim.Phases and victim.CurrentPhase < victim.Phases then return end
      g.Kill(victim, args)
    end
  end
  function g.HasWaitUntil(name) return g.waiters and g.waiters[name] == true end
  function g.notifyExistingWaiters(name) g.notified[#g.notified + 1] = name end
  return g
end

local function unit(g, id, name, maxHealth, extra)
  local u = { ObjectId = id, Name = name, IsBoss = true, MaxHealth = maxHealth, Health = maxHealth }
  for k, v in pairs(extra or {}) do u[k] = v end
  g.ActiveEnemies[id], g.RequiredKillEnemies[id] = u, u
  return u
end

local hecateStages = { { AIData = { AIEndHealthThreshold = 0.66 } }, { AIData = { AIEndWithSpawnedEncounter = true } },
  { AIData = { AIEndHealthThreshold = 0.33 } }, { AIData = { AIEndWithSpawnedEncounter = true } }, { AIData = { AIEndHealthThreshold = 0 } } }

-- Selection: the main guardian, all, by name, by id; status rows.
do
  local g = fakeGame()
  local hecate = unit(g, 500, "Hecate", 3000, { AIStages = hecateStages, AIStageActive = 1, AIEndHealthThreshold = 0.66 })
  local copy = unit(g, 501, "HecateCopy", 100)
  g.ActiveEnemies[600] = { ObjectId = 600, Name = "LightRanged", MaxHealth = 50, Health = 50 } -- not a guardian
  local state = {}
  eq(Boss.select(g, state, nil)[1], hecate, "main = the one with AIStages")
  eq(#Boss.select(g, state, "all"), 2, "all guardians")
  eq(Boss.select(g, state, "HecateCopy")[1], copy, "by name")
  eq(Boss.select(g, state, "501")[1], copy, "by id")
  assert(not Boss.select(g, state, "Nobody"), "unknown name")
  eq(table.concat(Boss.lines(hecate), ","), "1:0.660,3:0.330,5:0", "health lines of the stages")
  local ok, summary, rows = Boss.command(g, { "boss", "status" }, { state = state })
  assert(ok, summary)
  local row = has(rows, "^unit id=500 ")
  eq(field(row, "stage"), "1"); eq(field(row, "end"), "health:0.660"); eq(field(row, "pct"), "1.0000"); eq(field(row, "dead"), "false")
  has(rows, "^room map=F_Boss01 encounter=BossHecate01 ")
  has(rows, "^screen runClear=false ")
  -- Scylla's band: the group bar owner is the main guardian.
  local g2 = fakeGame()
  unit(g2, 10, "SirenDrummer", 4000, { AIStages = {} })
  local scylla = unit(g2, 11, "Scylla", 2000, { AIStages = {}, GroupHealthBarOwner = true })
  eq(Boss.select(g2, {}, nil)[1], scylla, "group health bar owner first")
  -- No guardian: status still answers, actions refuse.
  local g3 = fakeGame()
  ok, summary = Boss.command(g3, { "boss", "status" }, {})
  assert(ok and summary:find("^boss none"), summary)
  ok, summary = Boss.command(g3, { "boss", "kill" }, {})
  assert(not ok and summary:find("no live guardian"), summary)
end

-- hp: lands on a target between two lines (MinHealth), with or without a seat attacker.
do
  local g = fakeGame()
  local hecate = unit(g, 500, "Hecate", 3000, { AIStages = hecateStages, AIStageActive = 1, AIEndHealthThreshold = 0.66 })
  local ok, summary, rows = Boss.command(g, { "boss", "hp", "80%" }, {})
  assert(ok, summary)
  eq(hecate.Health, 2400, "hp 80%")
  local d = has(rows, "^damage id=500 ")
  eq(field(d, "stop"), "reached"); eq(field(d, "calls"), "1")
  eq(g.calls[1].AttackerTable, nil, "no attacker"); eq(g.calls[1].MinHealth, 2400, "MinHealth = target")
  -- A seat hero whose damage is multiplied x1.4: MinHealth clamps the overshoot.
  local hero = { ObjectId = 40000 }
  g.multiplier = 1.4
  ok, summary, rows = Boss.command(g, { "boss", "hp", "2100", "--seat", "1" }, { seatUnit = function(seat) return seat == 1 and hero or nil end })
  assert(ok, summary)
  eq(hecate.Health, 2100, "hp 2100 from seat 1")
  eq(g.calls[2].AttackerTable, hero, "seat hero is the attacker"); eq(g.calls[2].SourceWeapon, "WeaponStaffSwing")
  assert(summary:find("attacker=seat1"), summary)
  -- A x0.5 attacker: the loop asks again with the observed ratio.
  g.multiplier = 0.5
  ok, summary, rows = Boss.command(g, { "boss", "hp", "2050", "--seat", "1" }, { seatUnit = function() return hero end })
  assert(ok, summary)
  eq(hecate.Health, 2050, "two calls reach the target"); eq(field(has(rows, "^damage "), "calls"), "2")
  -- Unknown seat, bad target.
  ok, summary = Boss.command(g, { "boss", "hp", "10%", "--seat", "2" }, { seatUnit = function() return nil end })
  assert(not ok and summary:find("no hero for seat 2"), summary)
  ok, summary = Boss.command(g, { "boss", "hp", "abc" }, {})
  assert(not ok and summary:find("bad health target"), summary)
  ok, summary = Boss.command(g, { "boss", "hp", "101%" }, {})
  assert(not ok, "101% refused")
  ok, summary = Boss.command(g, { "boss", "hp", "5%", "--bogus", "1" }, {})
  assert(not ok and summary:find("unknown option"), summary)
end

-- hp below a line: the retail clamp ends the call on the line and the loop
-- stops there (one action never crosses two lines).
do
  local g = fakeGame()
  local hecate = unit(g, 500, "Hecate", 3000, { AIStages = hecateStages, AIStageActive = 1, AIEndHealthThreshold = 0.66 })
  local ok, summary, rows = Boss.command(g, { "boss", "hp", "10%" }, {})
  assert(ok, summary)
  eq(hecate.Health, 3000 * 0.66 - 1, "clamped 1 HP past the 0.66 line")
  eq(field(has(rows, "^damage "), "stop"), "line")
  eq(hecate.ReachedAIStageEnd, true)
  -- The guardian is invulnerable now (AIHealthThresholdReached): the next request is blocked.
  ok, summary, rows = Boss.command(g, { "boss", "hp", "10%" }, {})
  assert(ok, summary)
  eq(field(has(rows, "^damage "), "stop"), "blocked:AIStageTransition")
end

-- phase k: only from stage k-1 and only over a health line; lands 1 HP past it.
do
  local g = fakeGame()
  local hecate = unit(g, 500, "Hecate", 3000, { AIStages = hecateStages, AIStageActive = 1, AIEndHealthThreshold = 0.66 })
  local ok, summary = Boss.command(g, { "boss", "phase", "3" }, {})
  assert(not ok and summary:find("stage 1; phase 3 crosses the line that ends stage 2"), summary)
  ok, summary = Boss.command(g, { "boss", "phase", "1" }, {})
  assert(not ok and summary:find(">= 2"), summary)
  local rows
  ok, summary, rows = Boss.command(g, { "boss", "phase", "2" }, {})
  assert(ok, summary)
  eq(hecate.Health, 1979, "phase 2 lands 1 HP past 0.66 of 3000")
  eq(field(has(rows, "^damage "), "stop"), "line")
  -- The retail StagedAI moves to stage 2 (spawned encounter): phase 3 is refused there.
  hecate.AIStageActive, hecate.AIEndHealthThreshold, hecate.AIEndWithSpawnedEncounter = 2, nil, true
  hecate.InvulnerableFlags, hecate.ReachedAIStageEnd = nil, nil
  hecate.SpawnedEncounter = { Name = "HecateSpawns01" }
  ok, summary = Boss.command(g, { "boss", "phase", "3" }, {})
  assert(not ok and summary:find("ends on spawned:HecateSpawns01") and summary:find("boss spawns"), summary)
  -- spawns: retail Kill of the units the spawned encounter made, nothing else.
  local a = unit(g, 700, "LightRanged", 50, { IsBoss = false, Encounter = hecate.SpawnedEncounter })
  local b = unit(g, 701, "LightRanged", 50, { IsBoss = false, Encounter = hecate.SpawnedEncounter })
  local other = unit(g, 702, "LightRanged", 50, { IsBoss = false, Encounter = { Name = "Other" } })
  ok, summary, rows = Boss.command(g, { "boss", "spawns" }, {})
  assert(ok and summary == "boss spawns killed=2", summary)
  assert(a.IsDead and b.IsDead and not other.IsDead, "only the spawned encounter's units")
  eq(field(has(rows, "^unit "), "spawnedAlive"), "0")
  -- Final stage ends at 0 HP: phase refuses (that is the kill), kill kills.
  hecate.AIStageActive, hecate.AIEndWithSpawnedEncounter, hecate.AIEndHealthThreshold = 5, nil, 0
  ok, summary = Boss.command(g, { "boss", "phase", "6" }, {})
  assert(not ok and summary:find("boss kill"), summary)
  local state = {}
  ok, summary, rows = Boss.command(g, { "boss", "kill" }, { state = state })
  assert(ok, summary)
  eq(hecate.IsDead, true); eq(g.killed[#g.killed], "Hecate")
  eq(field(has(rows, "^damage "), "stop"), "dead")
  -- After the kill the guardian left ActiveEnemies; status still reads it (state.last).
  ok, summary, rows = Boss.command(g, { "boss", "status" }, { state = state })
  assert(ok, summary)
  eq(field(has(rows, "^unit id=500 "), "dead"), "true")
  ok, summary = Boss.command(g, { "boss", "kill" }, { state = state })
  assert(not ok and summary:find("already dead"), summary)
  -- By name and by id too (live run all1: the kill poll by name found nothing after the death).
  ok, summary, rows = Boss.command(g, { "boss", "status", "--unit", "Hecate" }, { state = state })
  assert(ok and field(has(rows, "^unit id=500 "), "dead") == "true", summary)
  ok, summary, rows = Boss.command(g, { "boss", "status", "--unit", "500" }, { state = state })
  assert(ok and field(has(rows, "^unit id=500 "), "dead") == "true", summary)
end

-- Phases (Chronos): 0 HP below the last phase is not a kill; the retail keeps
-- it invulnerable for the phase transition. phase k crosses it, kill does not.
do
  local g = fakeGame()
  local chronos = unit(g, 900, "Chronos", 10000, { AIStages = {}, AIStageActive = 4, AIEndHealthThreshold = 0, Phases = 2, CurrentPhase = 1 })
  chronos.Health = 2400
  local ok, summary, rows = Boss.command(g, { "boss", "phase", "5" }, {})
  assert(ok, summary)
  eq(chronos.Health, 0); eq(chronos.IsDead, nil, "not killed while CurrentPhase < Phases")
  eq(field(has(rows, "^damage "), "stop"), "zero")
  eq(field(has(rows, "^unit "), "invulnerable"), "AIStageTransition")
end

-- Scylla's band: phase over each member's own line (--unit all).
do
  local g = fakeGame()
  local members = {}
  for i, name in ipairs({ "Scylla", "SirenDrummer", "SirenKeytarist" }) do
    members[i] = unit(g, 10 + i, name, 2000 * i, { AIStages = {}, AIStageActive = 1, AIEndHealthThreshold = 0.5, GroupHealthBarOwner = name == "Scylla" })
  end
  local ok, summary, rows = Boss.command(g, { "boss", "phase", "2", "--unit", "all" }, {})
  assert(ok, summary)
  for _, u in ipairs(members) do eq(u.Health, u.MaxHealth * 0.5 - 1, u.Name .. " 1 HP past its 0.5 line") end
  local n = 0
  for _, row in ipairs(rows) do if row:find("^damage ") then n = n + 1 end end
  eq(n, 3, "one damage row per member")
end

-- The run-clear screen: closed by delivering its CloseButton to the retail waiter.
do
  local g = fakeGame()
  local ok, summary = Boss.command(g, { "screen", "close", "runclear" }, {})
  assert(not ok and summary:find("no run%-clear screen"), summary)
  g.ActiveScreens.RunClear = { Name = "RunClear", KeepOpen = true, Components = { CloseButton = { Id = 77, OnPressedFunctionName = "CloseRunClearScreen" } } }
  g.ActiveScreens.TraitTrayScreen = {}
  g.waiters = {}
  ok, summary = Boss.command(g, { "screen", "close", "runclear" }, {})
  assert(not ok and summary:find("no ScreenInputRunClear waiter"), summary)
  g.waiters.ScreenInputRunClear = true
  local rows
  ok, summary, rows = Boss.command(g, { "screen", "close", "runclear" }, {})
  assert(ok, summary)
  eq(g.NotifyResultsTable.ScreenInputRunClear, 77, "the close button id"); eq(g.notified[1], "ScreenInputRunClear")
  local row = has(rows, "^screen ")
  eq(field(row, "runClear"), "true"); eq(field(row, "closeButton"), "77"); eq(field(row, "traitTray"), "true")
  ok, summary, rows = Boss.command(g, { "screen", "status" }, {})
  assert(ok and rows[1]:find("^screen runClear=true"), summary)
  ok, summary = Boss.command(g, { "screen", "close", "other" }, {})
  assert(not ok, "only runclear")
end

-- With the retail scheduler: Kill waits in its death presentation (a yield),
-- so Damage and Kill run in thread(); the health and the death land before the wait.
do
  local g = fakeGame()
  local threads = {}
  function g.thread(fn, ...)
    local co = coroutine.create(fn)
    assert(coroutine.resume(co, ...))
    if coroutine.status(co) ~= "dead" then threads[#threads + 1] = co end
  end
  local kill = g.Kill
  function g.Kill(unit, args) kill(unit, args); coroutine.yield() end
  local hecate = unit(g, 500, "Hecate", 3000, { AIStages = hecateStages, AIStageActive = 5, AIEndHealthThreshold = 0 })
  hecate.Health = 400
  local spawn = unit(g, 700, "LightRanged", 50, { IsBoss = false, Encounter = { Name = "S" } })
  hecate.SpawnedEncounter = spawn.Encounter
  local ok, summary = Boss.command(g, { "boss", "spawns" }, {})
  assert(ok and summary == "boss spawns killed=1", summary)
  local rows
  ok, summary, rows = Boss.command(g, { "boss", "kill" }, {})
  assert(ok, summary)
  eq(hecate.IsDead, true, "dead before the presentation's wait"); eq(field(has(rows, "^damage "), "stop"), "dead")
  eq(#threads, 2, "both waits kept by the scheduler")
end

-- bossmp: a named non-guardian enemy (a mini-boss) is selectable; boss weapon
-- writes the retail ForcedNextWeapon the AI reads.
do
  local g = fakeGame()
  g.WeaponData = { ChronosUltimate = {}, FogEmitterSlam = {} }
  local chronos = unit(g, 700, "Chronos", 20000, { AIStages = hecateStages, AIStageActive = 5 })
  g.ActiveEnemies[710] = { ObjectId = 710, Name = "FogEmitter_Elite", MaxHealth = 900, Health = 900 }
  local state = {}
  eq(Boss.select(g, state, "FogEmitter_Elite")[1].ObjectId, 710, "a mini-boss by name")
  eq(Boss.select(g, state, "710")[1].ObjectId, 710, "a mini-boss by id")
  eq(Boss.select(g, state, nil)[1], chronos, "the main guardian is still a guardian only")
  local ok, summary, rows = Boss.command(g, { "boss", "weapon", "ChronosUltimate" }, { state = state })
  assert(ok, summary)
  eq(chronos.ForcedNextWeapon, "ChronosUltimate", "forced next weapon")
  eq(field(has(rows, "^weapon "), "forced"), "ChronosUltimate", "readback")
  ok, summary = Boss.command(g, { "boss", "weapon", "NoSuchWeapon" }, { state = state })
  eq(ok, false, "unknown weapon refused"); eq(summary, "no retail weapon NoSuchWeapon")
end

-- bossmp D6: a hit shield (Chronos' battle standards on the vow Typhon) takes one whole hit; the probe
-- counts it and hits again instead of reading "blocked".
do
  local g = fakeGame()
  local head = unit(g, 800, "TyphonHead", 65000, { AIStages = hecateStages, AIStageActive = 1, AIEndHealthThreshold = 0.66, HitShields = 2 })
  local ok, summary, rows = Boss.command(g, { "boss", "hp", "60000" }, {})
  assert(ok, summary)
  local d = has(rows, "^damage ")
  eq(field(d, "shields"), "2", "two shields spent"); eq(head.Health, 60000, "then the hit landed")
  eq(field(d, "stop"), "reached", "not blocked")
end

-- The guest view probe that writes view-boss.txt compiles (it is spliced into
-- client/play.lua of each guest; a syntax error stops the guests' reload).
assert(loadfile("tools/trace/view-probe.lua"))

print("boss: ok")
