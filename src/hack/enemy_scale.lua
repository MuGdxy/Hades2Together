-- Enemy difficulty by the number of online players (D058-7; the rule is
-- gameplay/enemy_scale.lua, docs/scale.md). Authority only. Part of the Game
-- class (hack/game.lua).
--
-- The factors in force (state.hp, state.damage) change in one place, the
-- authority step (Game:UpdateEnemyScale), from the one online state (D080,
-- Game:OnlineSeats). Every unit retail sets up meanwhile is scaled with the
-- factors in force (the ApplyEnemyTraits hook inside retail SetupUnit), and a change rescales the prepared
-- units in the room, so all of them always carry the factors in force. The
-- encounter's group health bar (SetupGroupHealthBar sums the members'
-- MaxHealth) is rescaled by the same ratio.

local Scale = import("gameplay/enemy_scale.lua")
local Session = import("protocol/session.lua")

local Part = { methods = {} }
local Game = Part.methods

local function num(v)
  if type(v) ~= "number" then return tostring(v) end
  if v == math.floor(v) then return ("%d"):format(v) end
  return ("%.3f"):format(v)
end

function Game:EnemyScaleSettings()
  return Scale.settings(config and config.scale)
end

local function onlineCount(self)
  return #self:OnlineSeats()
end

-- The resident record: the factors in force and the counters.
function Game:EnemyScale()
  local st = self.enemyScale
  if not st then
    local online = onlineCount(self)
    local hp, d = Scale.factors(self:EnemyScaleSettings(), online)
    st = { hp = hp, damage = d, online = online, prepared = 0, rescaled = 0, changes = 0, last = "none" }
    self.enemyScale = st
  end
  return st
end

local function template(g, unit)
  local data = type(g.EnemyData) == "table" and g.EnemyData or nil
  return data and type(unit.Name) == "string" and data[unit.Name] or nil
end

-- Retail SetupUnit (RoomLogic.lua) calls ApplyEnemyTraits(currentRun, unit)
-- once, right before its health block: the unit's health data times the
-- factor in force there (gameplay/enemy_scale.lua, why this point).
function Game:PrepareEnemyScale(unit)
  local st = self:EnemyScale()
  if Scale.prepare(unit, st.hp, st.damage, template(rom.game, unit)) then st.prepared = st.prepared + 1 end
end

-- Registry hooks (owner "scale", Game:InstallHooks).
function Game:EnemyScaleHooks()
  return {
    { "ApplyEnemyTraits", function(nextFn, currentRun, unit, ...)
      nextFn(currentRun, unit, ...)
      local ok, err = pcall(self.PrepareEnemyScale, self, unit)
      if not ok then self:EnemyScale().error = tostring(err):gsub("%s+", " "):sub(1, 160) end
    end },
  }
end

-- Authority step: the online count changed the factors -> rescale the room.
function Game:UpdateEnemyScale()
  if not self.session or not Session.isAuthority(self.session) then return end
  local st = self:EnemyScale()
  local online = onlineCount(self)
  local hp, d = Scale.factors(self:EnemyScaleSettings(), online)
  st.online = online
  if hp == st.hp and d == st.damage then return end
  local g = rom.game
  local ratio = hp / st.hp
  local n = 0
  for _, unit in pairs(type(g.ActiveEnemies) == "table" and g.ActiveEnemies or {}) do
    if type(unit) == "table" and not unit.IsDead and Scale.rescale(unit, hp, d, template(g, unit)) ~= nil then n = n + 1 end
  end
  local run = g.CurrentRun
  local enc = type(run) == "table" and type(run.CurrentRoom) == "table" and run.CurrentRoom.Encounter or nil
  if type(enc) == "table" and type(enc.GroupMaxHealth) == "number" and ratio ~= 1 then
    enc.GroupMaxHealth = enc.GroupMaxHealth * ratio
    if type(enc.GroupHealth) == "number" then enc.GroupHealth = enc.GroupHealth * ratio end
  end
  st.changes = st.changes + 1
  st.rescaled = st.rescaled + n
  st.last = ("hp:%s->%s,damage:%s->%s,online:%d,units:%d"):format(num(st.hp), num(hp),
    num(st.damage), num(d), online, n)
  st.hp, st.damage = hp, d
end

local function values(t)
  local out = {}
  for i = 1, #t do out[#out + 1] = num(t[i]) end
  return table.concat(out, ",")
end

-- scale enabled=<b> online=<n> hp=<factor> damage=<factor> table=hp:<..>;damage:<..>
-- units=<prepared units alive> prepared=<n> rescaled=<n> changes=<n> last=<change>
function Game:EnemyScaleLine()
  local st = self:EnemyScale()
  local s = self:EnemyScaleSettings()
  local units = 0
  for _, unit in pairs(type(rom.game.ActiveEnemies) == "table" and rom.game.ActiveEnemies or {}) do
    if type(unit) == "table" and not unit.IsDead and type(unit.H2TScale) == "table" then units = units + 1 end
  end
  return ("scale enabled=%s online=%d hp=%s damage=%s table=hp:%s;damage:%s units=%d prepared=%d rescaled=%d changes=%d last=%s%s"):format(
    tostring(s.enabled), st.online, num(st.hp), num(st.damage), values(s.hp), values(s.damage), units, st.prepared,
    st.rescaled, st.changes, st.last, st.error and (" error=" .. st.error:gsub("%s", "_")) or "")
end

-- unit id=<id> name=<name> hp=<Health> maxHp=<MaxHealth> pct=<Health/MaxHealth>
-- armor=<HealthBuffer> maxArmor=<MaxHealthBuffer> base=<MaxHealth data before the factor> k=<hp factor>
-- damage=<factor> boss=<b> eligible=<b: the rule applies, UseShrineUpgrades>; units with health only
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
    rows[#rows + 1] = ("unit id=%d name=%s hp=%s maxHp=%s pct=%s armor=%s maxArmor=%s base=%s k=%s damage=%s boss=%s eligible=%s"):format(
      unit.ObjectId, tostring(unit.Name), num(unit.Health), num(unit.MaxHealth),
      type(unit.Health) == "number" and unit.MaxHealth > 0 and ("%.4f"):format(unit.Health / unit.MaxHealth) or "none",
      num(unit.HealthBuffer or 0), num(unit.MaxHealthBuffer or 0), num(rec.base or "none"), num(rec.hp or "none"),
      num(rec.damage or "none"), tostring(unit.IsBoss == true), tostring(Scale.eligible(unit)))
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
