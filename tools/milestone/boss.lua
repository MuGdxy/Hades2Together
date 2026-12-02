-- Test-only guardian phases and the run-clear screen (docs/milestone.md §7,
-- M0 G8/G9, D035). tools/dual/plugin.ps1 stages this file on the trio server
-- as dual_boss.lua; tools/dual/authority-probe.lua runs Boss.command for the
-- `boss ...` and `screen ...` lines of the milestone state channel. Never part
-- of src/ (D029); guests never load it (D040).
--
-- Nothing here writes a stage, phase or health field. Every health change is
-- one retail Damage call (CombatLogic.lua:1138) and every transition is what
-- the retail scripts do with it (Hades II v1.143476):
--   - Damage and DamageEnemy clamp one call to 1 HP past the current
--     AIEndHealthThreshold line (CombatLogic.lua:1229-1235, 1505-1514), so a
--     call crosses at most one line; DamageEnemy then calls
--     AIHealthThresholdReached (CombatLogic.lua:1556-1558, 5098), which makes
--     the boss invulnerable and wakes its StagedAI thread; StagedAI runs the
--     next stage's TransitionFunction and sets AIStageActive
--     (EnemyAILogic.lua:5601-5760). A group line (AIEndGroupHealthThreshold,
--     Scylla's band) is checked by the same DamageEnemy over
--     MapState.GroupHealthWaiters (CombatLogic.lua:1583-1594).
--   - A unit with Phases (Chronos) at 0 HP and CurrentPhase < Phases is made
--     invulnerable instead of killed (CombatLogic.lua:1440-1445); its next
--     stage's ChronosPhaseTransition restores it (PresentationBiomeI.lua:704-716).
--   - MinHealth is a retail Damage argument (MetaUpgrades.lua:17,
--     InteractLogic.lua:1292): DamageEnemy keeps the victim at or above it
--     (CombatLogic.lua:1516-1518). It lands a request on a health target
--     between two lines.
--   - A stage that ends with its spawned encounter (Hecate, Cerberus) waits for
--     enemy.SpawnedEncounter.Completed (EnemyAILogic.lua:5823-5830); the
--     spawned units carry unit.Encounter == that encounter
--     (EncounterLogic.lua:878/995). `boss spawns` kills them with retail Kill,
--     the CLI clear of D035 ("CLI 清怪"), never by fighting.
--   - The run-clear screen (OpenRunClearScreen, RunClearLogic.lua:1) waits in
--     retail HandleScreenInput on "ScreenInputRunClear" (UILogic.lua:883-931);
--     `screen close runclear` delivers its CloseButton (RunClearData.lua:1736,
--     OnPressedFunctionName CloseRunClearScreen) to that waiter, which is what
--     a press does.
--
-- Selectors: (none) the main guardian; `all` every live guardian of the room;
-- a unit name (`SirenDrummer`); an object id. A name or id that is no
-- guardian selects a live enemy of the room with health (a mini-boss such as
-- FogEmitter_Elite, bossmp L4).
--
-- `boss weapon <WeaponName> [--unit <sel>]` (bossmp, combat-risk §5.1): the
-- unit's next attack is that weapon, through the retail field the AI reads
-- (enemy.ForcedNextWeapon, EnemyAILogic.lua:1246); the AI fires it itself.

local Boss = {}

-- Retail Damage and Kill can wait (Kill's death presentation, a guardian's
-- OnDeathFunctionName), which needs a coroutine of the retail scheduler: the
-- stock thread() starts the function at once and keeps the coroutine when it
-- waits (as src/hack/game.lua's kill worker uses it). The health change and
-- the stage-end call happen before any wait, so the readback right after sees
-- them. Without a scheduler (offline tests) the call is direct.
local function run(g, fn, ...)
  if type(g.thread) == "function" then return g.thread(fn, ...) end
  return fn(...)
end

local function num(v)
  if type(v) ~= "number" then return tostring(v) end
  if v == math.floor(v) then return ("%d"):format(v) end
  return ("%.3f"):format(v)
end

local function sortedKeys(t)
  local keys = {}
  for k in pairs(type(t) == "table" and t or {}) do keys[#keys + 1] = tostring(k) end
  table.sort(keys)
  return keys
end

local function isGuardian(unit)
  return type(unit) == "table" and unit.IsBoss == true and type(unit.ObjectId) == "number"
    and type(unit.MaxHealth) == "number" and unit.MaxHealth > 0
end

-- Live guardians of the room, sorted by object id.
function Boss.live(g)
  local seen, out = {}, {}
  for _, name in ipairs({ "ActiveEnemies", "RequiredKillEnemies" }) do
    for _, unit in pairs(type(g[name]) == "table" and g[name] or {}) do
      if isGuardian(unit) and not unit.IsDead and not seen[unit] then seen[unit] = true; out[#out + 1] = unit end
    end
  end
  table.sort(out, function(a, b) return a.ObjectId < b.ObjectId end)
  return out
end

-- The main guardian: the group health bar owner (Scylla), else one with
-- AIStages, else the largest MaxHealth; ties by object id.
function Boss.main(list)
  local best
  local function rank(u)
    return (u.GroupHealthBarOwner and 4 or 0) + (type(u.AIStages) == "table" and 2 or 0)
  end
  for _, u in ipairs(list) do
    if not best or rank(u) > rank(best) or (rank(u) == rank(best) and u.MaxHealth > best.MaxHealth) then best = u end
  end
  return best
end

-- Units for a selector; state.last (the last main guardian) and state.seen
-- (every guardian seen) keep a dead guardian readable: it leaves ActiveEnemies on Kill.
function Boss.select(g, state, selector)
  local live = Boss.live(g)
  -- Every guardian seen stays readable after its death (it leaves ActiveEnemies on Kill).
  state.seen = state.seen or {}
  for _, u in ipairs(live) do state.seen[u.ObjectId] = u end
  if selector == nil or selector == "main" then
    local main = Boss.main(live)
    if main then state.last = main end
    if main then return { main } end
    if state.last and state.last.IsDead then return { state.last } end
    return nil, "no live guardian in the room"
  end
  if selector == "all" then
    if #live == 0 then return nil, "no live guardian in the room" end
    return live
  end
  local id = tonumber(selector)
  local out = {}
  for _, u in ipairs(live) do
    if (id and u.ObjectId == id) or u.Name == selector then out[#out + 1] = u end
  end
  if #out == 0 then
    for seenId, u in pairs(state.seen) do
      if u.IsDead and (u.Name == selector or seenId == id) then out[#out + 1] = u end
    end
    table.sort(out, function(a, b) return a.ObjectId < b.ObjectId end)
  end
  if #out == 0 then
    for oid, u in pairs(type(g.ActiveEnemies) == "table" and g.ActiveEnemies or {}) do
      if type(u) == "table" and not u.IsDead and (oid == id or u.Name == selector) and type(u.MaxHealth) == "number"
        and u.MaxHealth > 0 and u.ObjectId == oid then out[#out + 1] = u end
    end
    table.sort(out, function(a, b) return a.ObjectId < b.ObjectId end)
  end
  if #out == 0 then return nil, "no guardian " .. tostring(selector) end
  return out
end

-- How the unit's current AI stage ends (the AIData fields StagedAI wrote).
function Boss.stageEnd(unit)
  if type(unit.AIEndHealthThreshold) == "number" then return "health", unit.AIEndHealthThreshold end
  if type(unit.AIEndGroupHealthThreshold) == "number" then return "group", unit.AIEndGroupHealthThreshold end
  if unit.AIEndWithSpawnedEncounter then
    local enc = type(unit.SpawnedEncounter) == "table" and unit.SpawnedEncounter or nil
    return "spawned", enc and tostring(enc.Name) or "none"
  end
  if unit.AIEndRequirements ~= nil then return "requirements", "-" end
  return "none", "-"
end

-- The health lines of the unit's AIStages in order (AIData.AIEndHealthThreshold
-- or the group threshold), e.g. Hecate 1:0.66,3:0.33,5:0.
function Boss.lines(unit)
  local out = {}
  for k, stage in ipairs(type(unit.AIStages) == "table" and unit.AIStages or {}) do
    local data = type(stage) == "table" and stage.AIData or nil
    if type(data) == "table" then
      if type(data.AIEndHealthThreshold) == "number" then out[#out + 1] = k .. ":" .. num(data.AIEndHealthThreshold)
      elseif type(data.AIEndGroupHealthThreshold) == "number" then out[#out + 1] = k .. ":group" .. num(data.AIEndGroupHealthThreshold) end
    end
  end
  return out
end

local function invulnerable(unit)
  local flags = sortedKeys(unit.InvulnerableFlags)
  return #flags > 0 and table.concat(flags, ",") or "none"
end

-- Live units the stage's spawned encounter made.
function Boss.spawned(g, unit)
  local enc = type(unit.SpawnedEncounter) == "table" and unit.SpawnedEncounter or nil
  local out = {}
  if not enc then return out, nil end
  for _, e in pairs(type(g.ActiveEnemies) == "table" and g.ActiveEnemies or {}) do
    if type(e) == "table" and e ~= unit and e.Encounter == enc and not e.IsDead and type(e.ObjectId) == "number" then out[#out + 1] = e end
  end
  table.sort(out, function(a, b) return a.ObjectId < b.ObjectId end)
  return out, enc
end

function Boss.unitRow(g, unit)
  local kind, value = Boss.stageEnd(unit)
  local spawned, enc = Boss.spawned(g, unit)
  local lines = Boss.lines(unit)
  return ("unit id=%d name=%s hp=%s armor=%s maxHp=%s pct=%s dead=%s stage=%s stages=%s end=%s:%s reachedEnd=%s inTransition=%s invulnerable=%s phase=%s phases=%s spawnedEncounter=%s spawnedDone=%s spawnedAlive=%d lines=%s"):format(
    unit.ObjectId, tostring(unit.Name), num(unit.Health), num(unit.HealthBuffer or 0), num(unit.MaxHealth),
    type(unit.Health) == "number" and ("%.4f"):format(unit.Health / unit.MaxHealth) or "none",
    tostring(unit.IsDead == true), tostring(unit.AIStageActive or "none"),
    type(unit.AIStages) == "table" and #unit.AIStages or 0, kind, num(value), tostring(unit.ReachedAIStageEnd == true),
    tostring(unit.InTransition == true), invulnerable(unit), tostring(unit.CurrentPhase or "none"), tostring(unit.Phases or "none"),
    enc and tostring(enc.Name) or "none", tostring(enc and enc.Completed == true or false), #spawned,
    #lines > 0 and table.concat(lines, ",") or "none")
end

local function count(t, key)
  return type(t) == "table" and t[key] or 0
end

-- The room, encounter and records a guardian kill writes.
function Boss.roomRow(g, units)
  local run = type(g.CurrentRun) == "table" and g.CurrentRun or {}
  local state = type(g.GameState) == "table" and g.GameState or {}
  local room = type(run.CurrentRoom) == "table" and run.CurrentRoom or {}
  local enc = type(room.Encounter) == "table" and room.Encounter or {}
  local name = units and units[1] and units[1].Name
  local group = type(enc.GroupHealth) == "number" and type(enc.GroupMaxHealth) == "number" and enc.GroupMaxHealth > 0
    and ("%.4f"):format(enc.GroupHealth / enc.GroupMaxHealth) or "none"
  return ("room map=%s encounter=%s inProgress=%s completed=%s group=%s completedCache=%s/%s kills=%s/%s exitsUnlocked=%s cleared=%s live=%d"):format(
    tostring(room.Name), tostring(enc.Name), tostring(enc.InProgress == true), tostring(enc.Completed == true), group,
    tostring(count(run.EncountersCompletedCache, enc.Name)), tostring(count(state.EncountersCompletedCache, enc.Name)),
    tostring(name and count(run.EnemyKills, name) or 0), tostring(name and count(state.EnemyKills, name) or 0),
    tostring(room.ExitsUnlocked == true), tostring(run.Cleared == true), #Boss.live(g))
end

local function screenRow(g)
  local screens = type(g.ActiveScreens) == "table" and g.ActiveScreens or {}
  local s = screens.RunClear
  local button = type(s) == "table" and type(s.Components) == "table" and s.Components.CloseButton or nil
  local waiting = type(g.HasWaitUntil) == "function" and g.HasWaitUntil("ScreenInputRunClear") or "unknown"
  return ("screen runClear=%s keepOpen=%s closeButton=%s waiter=%s traitTray=%s screens=%s"):format(
    tostring(s ~= nil), tostring(type(s) == "table" and s.KeepOpen == true), tostring(button and button.Id or "none"),
    tostring(waiting), tostring(screens.TraitTrayScreen ~= nil), table.concat(sortedKeys(screens), ","):gsub("^$", "none"))
end

-- A health target: n (absolute) or p% of MaxHealth.
function Boss.parseTarget(text)
  if type(text) ~= "string" then return nil end
  local pct = text:match("^(%d+%.?%d*)%%$")
  if pct then
    pct = tonumber(pct)
    if pct and pct >= 0 and pct <= 100 then return { pct = pct / 100 } end
    return nil
  end
  local n = text:match("^%d+%.?%d*$") and tonumber(text)
  if n and n >= 0 then return { abs = n } end
  return nil
end

function Boss.targetHealth(unit, target)
  if target.pct then return math.floor(unit.MaxHealth * target.pct + 0.5) end
  return math.min(target.abs, unit.MaxHealth)
end

-- Retail Damage on unit until its health is at or below `target`, a line is
-- crossed, or a call deals nothing (invulnerable, dodge, clamp). One action
-- never crosses two lines: the retail clamp ends the call on the line and the
-- loop stops there. attacker: a seat hero (its seat context applies) or nil.
function Boss.damage(g, unit, target, attacker, serial)
  local r = { id = unit.ObjectId, name = unit.Name, before = unit.Health, stageBefore = unit.AIStageActive,
    phaseBefore = unit.CurrentPhase, target = target, calls = 0, requested = 0, stop = "reached" }
  local ratio = 1
  for _ = 1, 8 do
    if unit.IsDead then r.stop = "dead"; break end
    if type(unit.Health) ~= "number" or unit.Health <= target then r.stop = "reached"; break end
    local before, line = unit.Health, unit.AIEndHealthThreshold
    local need = math.max(1, math.ceil((before - target) / ratio))
    local args = { DamageAmount = need, MinHealth = target > 0 and target or nil, ProjectileId = -(serial or 1) }
    if attacker then
      args.AttackerTable, args.AttackerId = attacker, attacker.ObjectId
      args.SourceWeapon, args.SourceProjectile = "WeaponStaffSwing", "ProjectileStaffSwing1"
    end
    r.calls, r.requested = r.calls + 1, r.requested + need
    local armor = tonumber(unit.HealthBuffer) or 0
    local shields = tonumber(unit.HitShields) or 0
    run(g, g.Damage, unit, args)
    -- A hit shield takes one whole hit (retail ProcessHealthBuffer, CombatLogic.lua:1647; Chronos' battle
    -- standards give them, BattleStandardAoE AddEnemyHitShield): that hit is spent, the next one lands.
    if (tonumber(unit.HitShields) or 0) < shields and unit.Health == before then
      r.shields = (r.shields or 0) + 1
      goto continue
    end
    -- An elite's armor (HealthBuffer) takes a hit before its health: a hit on armor is dealt too.
    local armorDealt = armor - (tonumber(unit.HealthBuffer) or 0)
    if armorDealt > 0 then r.armorDealt = (r.armorDealt or 0) + armorDealt end
    local dealt = before - (unit.Health or before) + math.max(0, armorDealt)
    if unit.IsDead or (unit.Health or 1) <= 0 then r.stop = unit.IsDead and "dead" or "zero"; break end
    if dealt <= 0 then
      r.stop = invulnerable(unit) ~= "none" and ("blocked:" .. invulnerable(unit)) or "blocked"
      break
    end
    if (type(line) == "number" and unit.Health / unit.MaxHealth <= line) or unit.ReachedAIStageEnd
      or unit.AIStageActive ~= r.stageBefore then
      r.stop = "line"
      break
    end
    ratio = math.max(0.05, dealt / need)
    r.stop = "steps"
    ::continue::
  end
  r.after, r.dead = unit.Health, unit.IsDead == true
  return r
end

local function damageRow(r)
  return ("damage id=%d name=%s before=%s after=%s target=%s calls=%d requested=%d stop=%s dead=%s armorDealt=%s shields=%d stageBefore=%s phaseBefore=%s"):format(
    r.id, tostring(r.name), num(r.before), num(r.after), num(r.target), r.calls, r.requested, r.stop, tostring(r.dead), num(r.armorDealt or 0), r.shields or 0,
    tostring(r.stageBefore or "none"), tostring(r.phaseBefore or "none"))
end

-- --seat <s> / --unit <selector> options after the verb's own words.
local function options(words, from)
  local o, rest = {}, {}
  local i = from
  while i <= #words do
    local w = words[i]
    if (w == "--seat" or w == "--unit") and words[i + 1] then o[w:sub(3)] = words[i + 1]; i = i + 2
    elseif w:sub(1, 2) == "--" then return nil, "unknown option " .. w
    else rest[#rest + 1] = w; i = i + 1 end
  end
  return o, nil, rest
end

local function attackerOf(ctx, o)
  if not o.seat then return nil end
  local seat = tonumber(o.seat)
  if not seat or not ctx.seatUnit then return false, "bad seat " .. tostring(o.seat) end
  local unit = ctx.seatUnit(seat)
  if type(unit) ~= "table" or type(unit.ObjectId) ~= "number" then return false, "no hero for seat " .. o.seat end
  return unit
end

local function statusRows(g, units)
  local rows = {}
  for _, u in ipairs(units or {}) do rows[#rows + 1] = Boss.unitRow(g, u) end
  rows[#rows + 1] = Boss.roomRow(g, units)
  rows[#rows + 1] = screenRow(g)
  return rows
end

Boss.USAGE = "boss status [--unit <sel>] | boss hp <n|p%> [--unit <sel>] [--seat <s>] | boss phase <k> [--unit <sel>] [--seat <s>]"
  .. " | boss kill [--unit <sel>] [--seat <s>] | boss spawns [--unit <sel>] | boss weapon <WeaponName> [--unit <sel>]"
  .. " | screen status | screen close runclear"

-- words: { "boss"|"screen", ... }. ctx: { state = <table kept across calls>,
-- seatUnit = function(seat) -> hero unit }. Returns ok, summary, rows.
function Boss.command(g, words, ctx)
  ctx = ctx or {}
  local state = ctx.state or {}
  ctx.state = state
  if words[1] == "screen" then
    if words[2] == "status" and #words == 2 then return true, "screen", { screenRow(g) } end
    if words[2] == "close" and words[3] == "runclear" and #words == 3 then
      local screen = type(g.ActiveScreens) == "table" and g.ActiveScreens.RunClear or nil
      if type(screen) ~= "table" then return false, "no run-clear screen open", { screenRow(g) } end
      local button = type(screen.Components) == "table" and screen.Components.CloseButton or nil
      if type(button) ~= "table" or button.OnPressedFunctionName ~= "CloseRunClearScreen" then
        return false, "run-clear screen has no CloseRunClearScreen button", { screenRow(g) }
      end
      if screen.KeepOpen ~= true then return false, "run-clear screen is not taking input yet (KeepOpen)", { screenRow(g) } end
      if type(g.HasWaitUntil) == "function" and not g.HasWaitUntil("ScreenInputRunClear") then
        return false, "no ScreenInputRunClear waiter yet", { screenRow(g) }
      end
      g.NotifyResultsTable = type(g.NotifyResultsTable) == "table" and g.NotifyResultsTable or {}
      g.NotifyResultsTable.ScreenInputRunClear = button.Id
      g.notifyExistingWaiters("ScreenInputRunClear")
      return true, "screen close runclear button=" .. tostring(button.Id), { screenRow(g) }
    end
    return false, Boss.USAGE, {}
  end
  if words[1] ~= "boss" then return false, Boss.USAGE, {} end
  local verb = words[2]
  local o, err, rest = options(words, 3)
  if not o then return false, err, {} end
  if verb == "status" then
    if #rest > 0 then return false, Boss.USAGE, {} end
    local units, why = Boss.select(g, state, o.unit)
    if not units then return true, "boss none " .. why, statusRows(g, {}) end
    return true, ("boss units=%d"):format(#units), statusRows(g, units)
  end
  local attacker, aerr = attackerOf(ctx, o)
  if attacker == false then return false, aerr, {} end
  if verb == "hp" or verb == "kill" or verb == "phase" then
    if (verb == "kill" and #rest ~= 0) or (verb ~= "kill" and #rest ~= 1) then return false, Boss.USAGE, {} end
    local units, why = Boss.select(g, state, o.unit)
    if not units then return false, why, {} end
    local targets = {}
    if verb == "hp" then
      local t = Boss.parseTarget(rest[1])
      if not t then return false, "bad health target " .. tostring(rest[1]) .. " (n or p%)", {} end
      for i, u in ipairs(units) do targets[i] = Boss.targetHealth(u, t) end
    elseif verb == "kill" then
      for i, u in ipairs(units) do
        if u.IsDead then return false, ("%s is already dead"):format(tostring(u.Name)), statusRows(g, units) end
        targets[i] = 0
      end
    else
      local k = rest[1]:match("^%d+$") and tonumber(rest[1])
      if not k or k < 2 then return false, "phase needs a stage number >= 2", {} end
      for i, u in ipairs(units) do
        local stage = u.AIStageActive
        if stage ~= k - 1 then
          return false, ("%s is in stage %s; phase %d crosses the line that ends stage %d"):format(tostring(u.Name), tostring(stage), k, k - 1),
            statusRows(g, units)
        end
        local kind, value = Boss.stageEnd(u)
        if kind ~= "health" then
          return false, ("stage %d of %s ends on %s:%s, not a health line%s"):format(k - 1, tostring(u.Name), kind, tostring(value),
            kind == "spawned" and " (boss spawns)" or ""), statusRows(g, units)
        end
        if value <= 0 and not (u.Phases and (u.CurrentPhase or 1) < u.Phases) then
          return false, ("stage %d of %s ends at 0 HP: that is the kill (boss kill)"):format(k - 1, tostring(u.Name)), statusRows(g, units)
        end
        -- Retail clamp: one call ends 1 HP past the line (MaxHealth * threshold - 1).
        targets[i] = math.max(0, u.MaxHealth * value - 1)
      end
    end
    local rows = {}
    for i, u in ipairs(units) do
      state.serial = (state.serial or 0) + 1
      rows[#rows + 1] = damageRow(Boss.damage(g, u, targets[i], attacker, state.serial))
    end
    for _, row in ipairs(statusRows(g, units)) do rows[#rows + 1] = row end
    return true, ("boss %s %s units=%d attacker=%s"):format(verb, rest[1] or "", #units, attacker and ("seat" .. o.seat) or "none"), rows
  end
  if verb == "weapon" then
    if #rest ~= 1 or not rest[1]:match("^[%w_]+$") then return false, Boss.USAGE, {} end
    local units, why = Boss.select(g, state, o.unit)
    if not units then return false, why, {} end
    if type(g.WeaponData) == "table" and g.WeaponData[rest[1]] == nil then return false, "no retail weapon " .. rest[1], {} end
    local rows = {}
    for _, u in ipairs(units) do
      u.ForcedNextWeapon = rest[1]
      rows[#rows + 1] = ("weapon id=%d name=%s forced=%s"):format(u.ObjectId, tostring(u.Name), rest[1])
    end
    for _, row in ipairs(statusRows(g, units)) do rows[#rows + 1] = row end
    return true, ("boss weapon %s units=%d"):format(rest[1], #units), rows
  end
  if verb == "spawns" then
    if #rest ~= 0 then return false, Boss.USAGE, {} end
    local units, why = Boss.select(g, state, o.unit)
    if not units then return false, why, {} end
    local killed, rows = 0, {}
    for _, u in ipairs(units) do
      local spawned, enc = Boss.spawned(g, u)
      for _, e in ipairs(spawned) do
        run(g, g.Kill, e, {})
        killed = killed + 1
      end
      rows[#rows + 1] = ("spawns id=%d encounter=%s killed=%d"):format(u.ObjectId, enc and tostring(enc.Name) or "none", #spawned)
    end
    for _, row in ipairs(statusRows(g, units)) do rows[#rows + 1] = row end
    return true, ("boss spawns killed=%d"):format(killed), rows
  end
  return false, Boss.USAGE, {}
end

return Boss
