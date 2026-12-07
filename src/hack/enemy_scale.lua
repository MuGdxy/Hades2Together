-- Enemy difficulty by the number of online players (D058-7, D086; the rule is
-- multiplayer/enemy_scale.lua, docs/scale.md). Authority only. Part of the Game
-- class (hack/game.lua).
--
-- D086 (user): the factor is fixed when a battle starts, from the online
-- count then (D080, Game:OnlineSeats), and every enemy of that battle uses it
-- (later waves, summons, every guardian stage); nothing changes during the
-- battle, whoever leaves or joins. The next battle fixes its own.
--
-- A battle: retail StartEncounter runs a whole encounter while it sits in
-- CurrentRoom.ActiveEncounters (RoomLogic.lua StartEncounter: inserted at its
-- start, removed at its end). A StartEncounter while no locked encounter of
-- the room is in progress starts a battle and takes the lock; one started
-- during a battle (a guardian stage's SpawnedEncounter, EnemyAILogic.lua; a
-- second encounter of the room) shares the lock in force. A unit retail sets
-- up during a battle is scaled with its lock (ApplyEnemyTraits hook inside
-- retail SetupUnit); one set up while no battle runs (preplaced units, a
-- guardian spawned before its encounter starts) waits as pending and is
-- scaled once when the next battle of the room takes its lock.

local Scale = import("multiplayer/enemy_scale.lua")
local Session = import("protocol/session.lua")

local Part = { methods = {} }
local Game = Part.methods

local KEEP_LOCKS = 8

local function num(v)
  if type(v) ~= "number" then return tostring(v) end
  if v == math.floor(v) then return ("%d"):format(v) end
  return ("%.3f"):format(v)
end

function Game:EnemyScaleSettings()
  return Scale.settings(config and config.scale)
end

-- The resident record: the locks taken (newest last) and the counters.
function Game:EnemyScale()
  local st = self.enemyScale
  if not st or type(st.locks) ~= "table" or type(st.byEncounter) ~= "table" then
    -- byEncounter: retail encounter table -> its lock, weak keys (nothing is written into the
    -- retail encounter, which the saves carry).
    st = { locks = {}, nextLock = 1, prepared = 0, pending = 0, applied = 0, inherited = 0,
      byEncounter = setmetatable({}, { __mode = "k" }) }
    self.enemyScale = st
  end
  return st
end

local function template(g, unit)
  local data = type(g.EnemyData) == "table" and g.EnemyData or nil
  return data and type(unit.Name) == "string" and data[unit.Name] or nil
end

local function currentRoom(g)
  local run = g.CurrentRun
  return type(run) == "table" and type(run.CurrentRoom) == "table" and run.CurrentRoom or nil
end

-- The lock of the battle in progress in `room` (a locked encounter in its
-- ActiveEncounters), or nil.
local function battleLock(st, room)
  for _, enc in ipairs(type(room) == "table" and type(room.ActiveEncounters) == "table" and room.ActiveEncounters or {}) do
    if type(enc) == "table" and st.byEncounter[enc] then return st.byEncounter[enc] end
  end
end

-- Retail StartEncounter(currentRun, currentRoom, encounter), before retail:
-- the encounter joins the battle in progress or starts one (the lock from the
-- online count now); a new lock scales the room's pending units once.
function Game:LockEnemyScale(room, enc)
  local st = self:EnemyScale()
  if type(enc) ~= "table" or enc.Completed or st.byEncounter[enc] then return end
  local inherited = battleLock(st, room)
  if inherited then
    st.byEncounter[enc] = inherited
    inherited.encounters = inherited.encounters + 1
    st.inherited = st.inherited + 1
    return
  end
  local online = #self:OnlineSeats()
  local hp, d = Scale.factors(self:EnemyScaleSettings(), online)
  local lock = { id = st.nextLock, room = type(room) == "table" and tostring(room.Name) or "none",
    encounter = tostring(enc.Name), online = online, hp = hp, damage = d, encounters = 1, units = 0 }
  st.nextLock = st.nextLock + 1
  st.byEncounter[enc] = lock
  local locks = st.locks
  locks[#locks + 1] = lock
  while #locks > KEEP_LOCKS do table.remove(locks, 1) end
  local g = rom.game
  for _, unit in pairs(type(g.ActiveEnemies) == "table" and g.ActiveEnemies or {}) do
    if type(unit) == "table" and not unit.IsDead and Scale.apply(unit, lock, template(g, unit)) then
      lock.units = lock.units + 1
      st.applied = st.applied + 1
    end
  end
  -- Retail SetupGroupHealthBar (EncounterLogic.lua:2418-2433) can run in
  -- StartRoomUnthreadedEvents before StartEncounter (BossScylla01/02, group
  -- minibosses), summing preplaced units' unscaled MaxHealth. Recompute the
  -- group totals after scaling pending units so GroupHealth / GroupMaxHealth
  -- thresholds (AIEndGroupHealthThreshold) stay on the scaled pool.
  if type(enc.HealthBarUnitIds) == "table" and type(enc.GroupMaxHealth) == "number" then
    local totalMax, totalCur = 0, 0
    for _, unitId in pairs(enc.HealthBarUnitIds) do
      local unit = type(g.ActiveEnemies) == "table" and g.ActiveEnemies[unitId] or nil
      if type(unit) == "table" and type(unit.MaxHealth) == "number" then
        totalMax = totalMax + unit.MaxHealth
        totalCur = totalCur + (type(unit.Health) == "number" and unit.Health or unit.MaxHealth)
      end
    end
    if totalMax > 0 then
      enc.GroupMaxHealth = totalMax
      enc.GroupHealth = totalCur
    end
  end
end

-- Retail SetupUnit (RoomLogic.lua) calls ApplyEnemyTraits(currentRun, unit)
-- once, right before its health block: the unit's health data times its
-- battle's factor there (multiplayer/enemy_scale.lua, why this point), or the
-- unit waits as pending when no battle runs.
function Game:PrepareEnemyScale(unit)
  local st = self:EnemyScale()
  local lock = battleLock(st, currentRoom(rom.game))
  if lock then
    if Scale.prepare(unit, lock, template(rom.game, unit)) then
      st.prepared = st.prepared + 1
      lock.units = lock.units + 1
    end
  elseif Scale.pend(unit) then
    st.pending = st.pending + 1
  end
end

-- Registry hooks (owner "scale", Game:InstallHooks).
function Game:EnemyScaleHooks()
  return {
    { "ApplyEnemyTraits", function(nextFn, currentRun, unit, ...)
      nextFn(currentRun, unit, ...)
      local ok, err = pcall(self.PrepareEnemyScale, self, unit)
      if not ok then self:EnemyScale().error = tostring(err):gsub("%s+", " "):sub(1, 160) end
    end },
    { "StartEncounter", function(nextFn, currentRun, room, enc, ...)
      local ok, err = pcall(self.LockEnemyScale, self, room, enc)
      if not ok then self:EnemyScale().error = tostring(err):gsub("%s+", " "):sub(1, 160) end
      return nextFn(currentRun, room, enc, ...)
    end },
  }
end

local function values(t)
  local out = {}
  for i = 1, #t do out[#out + 1] = num(t[i]) end
  return table.concat(out, ",")
end

local function lockText(lock)
  return ("%d:%s/%s:online=%d:hp=%s:damage=%s:encounters=%d:units=%d"):format(lock.id, lock.room, lock.encounter,
    lock.online, num(lock.hp), num(lock.damage), lock.encounters, lock.units)
end

-- scale enabled=<b> online=<n now> table=hp:<..>;damage:<..> battle=<lock in progress|none>
-- locks=<id:room/encounter:online=:hp=:damage=:encounters=:units=,...> prepared=<n> pending=<n> applied=<n> inherited=<n>
function Game:EnemyScaleLine()
  local st = self:EnemyScale()
  local s = self:EnemyScaleSettings()
  local battle = battleLock(st, currentRoom(rom.game))
  local locks = {}
  for _, lock in ipairs(st.locks) do locks[#locks + 1] = lockText(lock) end
  return ("scale enabled=%s online=%d table=hp:%s;damage:%s battle=%s locks=%s prepared=%d pending=%d applied=%d inherited=%d%s"):format(
    tostring(s.enabled), #self:OnlineSeats(), values(s.hp), values(s.damage), battle and tostring(battle.id) or "none",
    #locks > 0 and table.concat(locks, ",") or "none", st.prepared, st.pending, st.applied, st.inherited,
    st.error and (" error=" .. st.error:gsub("%s", "_")) or "")
end

-- unit id=<id> name=<name> hp=<Health> maxHp=<MaxHealth> pct=<Health/MaxHealth>
-- armor=<HealthBuffer> maxArmor=<MaxHealthBuffer> base=<MaxHealth data before the factor> k=<hp factor>
-- damage=<factor> lock=<battle lock id|pending|none> boss=<b> eligible=<b: the rule applies, UseShrineUpgrades>;
-- units with health only
function Game:EnemyScaleRows()
  local rows = {}
  local list = {}
  for _, unit in pairs(type(rom.game.ActiveEnemies) == "table" and rom.game.ActiveEnemies or {}) do
    if type(unit) == "table" and not unit.IsDead and type(unit.ObjectId) == "number" and type(unit.MaxHealth) == "number"
      and unit.MaxHealth > 0 then
      list[#list + 1] = unit
    end
  end
  table.sort(list, function(a, b) return a.ObjectId < b.ObjectId end)
  for _, unit in ipairs(list) do
    local rec = type(unit.H2TScale) == "table" and unit.H2TScale or {}
    rows[#rows + 1] = ("unit id=%d name=%s hp=%s maxHp=%s pct=%s armor=%s maxArmor=%s base=%s k=%s damage=%s lock=%s boss=%s eligible=%s"):format(
      unit.ObjectId, tostring(unit.Name), num(unit.Health), num(unit.MaxHealth),
      type(unit.Health) == "number" and ("%.4f"):format(unit.Health / unit.MaxHealth) or "none",
      num(unit.HealthBuffer or 0), num(unit.MaxHealthBuffer or 0), num(rec.base or "none"), num(rec.hp or "none"),
      num(rec.damage or "none"), rec.pending and "pending" or tostring(rec.lock or "none"), tostring(unit.IsBoss == true),
      tostring(Scale.eligible(unit)))
  end
  return rows
end

-- scale status: the line and one row per live enemy (readback; D037: the
-- control page shows the same line in status.txt).
function Game:ScaleCommand(words)
  local req = words[#words] and words[#words]:match("^req=([%w_%-]+)$")
  local n = req and #words - 1 or #words
  local tail = req and (" req=" .. req) or ""
  if not self.session or not Session.isAuthority(self.session) then return "ERR scale requires the authority" .. tail end
  if not (words[2] == "status" and n == 2) then return "ERR usage: scale status" .. tail end
  local out = { "OK scale status" .. tail, "  " .. self:EnemyScaleLine() }
  for _, row in ipairs(self:EnemyScaleRows()) do out[#out + 1] = "  " .. row end
  return table.concat(out, "\n")
end

return Part
