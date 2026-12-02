-- Test package (D029): pre-states, probes and readbacks for world events on
-- every seat (bossmp: D081, combat-risk §5.1 L1-L6; hack/seat_world.lua).
-- Everything here only writes retail fields or calls retail/engine functions.
--
--   aggro force <enemy name|id> <seat> | aggro force off
--       the enemy's next target choices (P5, Game:AggroPick) are that seat
--       while it is a candidate (a deterministic pre-state for "the AI aims
--       at seat 2"); readback aggroEnemy ... why=forced.
--   effect <seat> <EffectName> --from <unit name|id>
--       retail ApplyEffect({ DestinationId = <seat's unit>, Id = <source>,
--       EffectName, DataProperties }) with the retail data: EffectData's
--       DataProperties/EffectData, else the projectile effect a retail weapon
--       carries (PROJECTILE_EFFECTS, from Game/Projectiles/*.sjson). The
--       engine's apply trigger runs the retail OnApplyFunctionName for the
--       victim (seat context: the Victim's seat).
--   bossmp status
--       per seat: unit id, position, InvulnerableFlags, ImmuneToForceFlags,
--       health, the seat's polymorph fields (P4), its retail weapons, input
--       block reasons; then the seatWorld and seatTimeScale lines.
--   bossmp where <object id|name|seat:n>
--       the object's position and each seat's distance to it (L6: did every
--       seat walk to the capture point, MoveHeroToRoomPosition on a native
--       guest unit).
--   bossmp heroteam <multiplier>
--       native probe: the engine ElapsedTimeMultiplier of the group HeroTeam
--       (what retail GameplaySetElapsedTimeMultiplier sets,
--       CombatLogic.lua:4657), past every hook and past the Lua time state:
--       does it reach the native guest unit? (`bossmp heroteam 1` restores.)
--   bossmp notify within|outside <Distance> <Timeout>
--       native probe of the widened engine notifications: retail
--       NotifyWithinDistanceAny / NotifyOutsideDistanceAll with every seat's
--       unit as DestinationIds and seat 1's unit as Id; readback
--       `bossmp notified` (fired, wasTimeout, after how long).

local Session = import("protocol/session.lua")
local SeatContext = import("hack/seat_context.lua")
local Hooks = import("hack/hooks.lua")

local Bossmp = { methods = {} }
local Game = Bossmp.methods

-- Effects that retail applies from a projectile (no Lua DataProperties):
-- the projectile's Effects entry (Enemy_BiomeF_Projectiles.sjson
-- HecatePolymorph -> HecatePolymorphStun).
Bossmp.PROJECTILE_EFFECTS = {
  HecatePolymorphStun = { Type = "SPEED", Duration = 12, Modifier = 1, DisableMove = false, DisableRotate = false,
    DisableAttack = false, Active = true, CanAffectInvulnerable = true },
}

local function request(words)
  local req = words[#words] and words[#words]:match("^req=([%w_%-]+)$")
  local out = {}
  for i = 1, req and #words - 1 or #words do out[i] = words[i] end
  return out, req and (" req=" .. req) or ""
end

local function sorted(t)
  local keys = {}
  for k, v in pairs(type(t) == "table" and t or {}) do if v then keys[#keys + 1] = tostring(k) end end
  table.sort(keys)
  return #keys > 0 and table.concat(keys, ",") or "none"
end

-- An active enemy by name or id (lowest id first).
function Game:TestEnemy(selector)
  local g = rom.game
  local id = tonumber(selector)
  local best
  for oid, enemy in pairs(type(g.ActiveEnemies) == "table" and g.ActiveEnemies or {}) do
    if type(enemy) == "table" and (oid == id or enemy.Name == selector) and not enemy.IsDead and (not best or oid < best.ObjectId) then
      best = enemy
    end
  end
  return best
end

-- aggro force: wraps the rule's pick (P5). Installed by TestPackage.install.
function Bossmp.wrapAggro(GameClass)
  local pick, command = GameClass.AggroPick, GameClass.AggroCommand
  if type(pick) ~= "function" or type(command) ~= "function" then return end
  GameClass.AggroPick = function(self, enemy)
    local forced = self.aggroForce and enemy and self.aggroForce[enemy.ObjectId]
    if forced then
      local seats = self:AggroCandidates()
      for _, seat in ipairs(seats) do
        if seat == forced then
          local st = self:AggroState()
          local rec = st.enemies[enemy] or {}
          -- keep the readback of the rule's own records (enemyRecord is local to hack/aggro.lua)
          local seat0, hero0, why0, rec0 = pick(self, enemy)
          rec0 = rec0 or rec
          if seat0 ~= forced then
            rec0.picks[seat0] = rec0.picks[seat0] - 1
            if rec0.picks[seat0] == 0 then rec0.picks[seat0] = nil end
            rec0.picks[forced] = (rec0.picks[forced] or 0) + 1
          end
          rec0.lastPick, rec0.lastWhy = forced, "forced"
          st.forced = (st.forced or 0) + 1
          return forced, self:SeatHero(forced), "forced", rec0
        end
      end
    end
    return pick(self, enemy)
  end
  GameClass.AggroCommand = function(self, words)
    if words[2] ~= "force" then return command(self, words) end
    local tail
    words, tail = request(words)
    if not self.session or not Session.isAuthority(self.session) then return "ERR aggro requires the authority" .. tail end
    self.aggroForce = self.aggroForce or {}
    if words[3] == "off" and #words == 3 then
      self.aggroForce = {}
      return "OK aggro force off" .. tail
    end
    local seat = tonumber(words[4] or "")
    if #words ~= 4 or not seat then return "ERR usage: aggro force <enemy name|id> <seat> | aggro force off" .. tail end
    local enemy = self:TestEnemy(words[3])
    if not enemy then return "ERR aggro force: no live enemy " .. tostring(words[3]) .. tail end
    if not self:SeatHero(seat) then return "ERR aggro force: seat " .. seat .. " has no hero" .. tail end
    self.aggroForce[enemy.ObjectId] = seat
    return ("OK aggro force enemy=%d name=%s seat=%d%s"):format(enemy.ObjectId, tostring(enemy.Name), seat, tail)
  end
end

function Game:TestApplyEffect(seat, name, from)
  local g = rom.game
  local hero = self:SeatHero(seat)
  if type(hero) ~= "table" or not hero.ObjectId then return nil, "seat " .. seat .. " has no hero" end
  local source = self:TestEnemy(from)
  if not source then return nil, "no live unit " .. tostring(from) end
  local data = type(g.EffectData) == "table" and g.EffectData[name] or nil
  local props = data and (data.DataProperties or data.EffectData) or Bossmp.PROJECTILE_EFFECTS[name]
  if not props then return nil, "no retail data for effect " .. name end
  g.ApplyEffect({ DestinationId = hero.ObjectId, Id = source.ObjectId, EffectName = name, DataProperties = props })
  return ("seat=%d unit=%d effect=%s from=%d:%s"):format(seat, hero.ObjectId, name, source.ObjectId, tostring(source.Name))
end

function Bossmp.effect(console, words, handlers)
  local tail
  words, tail = request(words)
  local game = handlers.game
  if not Session.isAuthority(console.session) or not game then return "ERR effect requires local authority" .. tail end
  local seat = tonumber(words[2] or "")
  if #words ~= 5 or not seat or not words[3]:match("^[%w_]+$") or words[4] ~= "--from" or not words[5]:match("^[%w_]+$") then
    return "ERR usage: effect <seat> <EffectName> --from <unit name|id>" .. tail
  end
  local ok, result, why = pcall(game.TestApplyEffect, game, seat, words[3], words[5])
  if not ok or not result then return "ERR effect " .. tostring(why or result):gsub("%s", "_") .. tail end
  return "OK effect " .. result .. tail
end

-- One row per seat (status readback).
function Game:TestBossmpRows()
  local g = rom.game
  local s = self:SeatContext()
  local rows = {}
  local seats = {}
  for seat in pairs(self.session and self.session.slots or {}) do seats[#seats + 1] = seat end
  table.sort(seats)
  for _, seat in ipairs(seats) do
    local hero = self:SeatHero(seat)
    if type(hero) == "table" and hero.ObjectId then
      local x, y = self:location(hero.ObjectId)
      local block = self:SeatInputBlock(seat)
      local reasons = {}
      for reason in pairs(block and block.reasons or {}) do reasons[#reasons + 1] = reason end
      table.sort(reasons)
      local fields = SeatContext.fieldsOf(s, g, hero, { "HostilePolymorph", "BlockWeaponFailedToFire" })
      rows[#rows + 1] = ("bossmpSeat seat=%d id=%d x=%s y=%s hp=%s dead=%s inv=%s force=%s weapons=%s blk=%s %s"):format(
        seat, hero.ObjectId, x and ("%.0f"):format(x) or "none", y and ("%.0f"):format(y) or "none", tostring(hero.Health),
        tostring(hero.IsDead == true), sorted(hero.InvulnerableFlags), sorted(hero.ImmuneToForceFlags), sorted(hero.Weapons),
        #reasons > 0 and table.concat(reasons, "+") or "none", tostring(fields):gsub("%s+", " "))
    end
  end
  for _, line in ipairs(self:SeatWorldLines()) do rows[#rows + 1] = line end
  for _, line in ipairs(self:SeatBlockLines()) do rows[#rows + 1] = line end
  local st = self.bossmpNotify
  if st then
    rows[#rows + 1] = ("bossmpNotify kind=%s fired=%s timeout=%s after=%s"):format(st.kind, tostring(st.fired),
      tostring(st.timeout), st.after and ("%.2f"):format(st.after) or "none")
  end
  return rows
end

function Game:TestNotifyProbe(kind, distance, timeout)
  local g = rom.game
  local reg = self:Hooks()
  local ids = {}
  for _, entry in ipairs(self:SeatWorldSeats()) do ids[#ids + 1] = entry.hero.ObjectId end
  local first = self:SeatHero(1)
  if #ids < 2 or not first then return nil, "needs two live seats" end
  local name = kind == "within" and "NotifyWithinDistanceAny" or "NotifyOutsideDistanceAll"
  local fn = Hooks.original(reg, g, name) or g[name]
  local notifyName = "H2TBossmpProbe" .. kind
  local st = { kind = kind, start = g._worldTime or 0 }
  self.bossmpNotify = st
  g.thread(function()
    g.waitUntil(notifyName)
    st.fired = true
    st.timeout = g._eventTimeoutRecord and g._eventTimeoutRecord[notifyName] == true
    st.after = (g._worldTime or 0) - st.start
  end)
  fn({ Id = first.ObjectId, DestinationIds = ids, Distance = distance, Notify = notifyName, Timeout = timeout })
  return ("%s ids=%s distance=%s timeout=%s"):format(name, table.concat(ids, "+"), tostring(distance), tostring(timeout))
end

-- One retail damage on `unit` by seat `who` (a number) or nobody ("none"),
-- readback of everything retail uses (bossmp damage <unit> <seat|none> <amount>).
-- The multiplier is retail CalculateDamageMultipliers computed where retail
-- Damage computes it: in the attacker's seat context (seat_context.lua's
-- Damage scope makes the attacking seat CurrentRun.Hero), as the single hero
-- of retail single-player is. Then one retail Damage call (the same args) and
-- the health/armor it took.
function Game:TestDamageProbe(selector, who, amount)
  local g = rom.game
  local victim = self:TestEnemy(selector)
  if not victim then return nil, "no live unit " .. tostring(selector) end
  local attacker = who ~= "none" and self:SeatHero(tonumber(who)) or nil
  if who ~= "none" and type(attacker) ~= "table" then return nil, "seat " .. tostring(who) .. " has no hero" end
  local function args()
    local a = { DamageAmount = amount, ProjectileId = -7 }
    if attacker then
      a.AttackerTable, a.AttackerId = attacker, attacker.ObjectId
      a.SourceWeapon, a.SourceProjectile = "WeaponStaffSwing", "ProjectileStaffSwing1"
    end
    return a
  end
  local s, run = self:SeatContext(), SeatContext.heroRun(g)
  local measured = {}
  local function measure()
    local hero = run and run.Hero
    measured.heroSeat = hero and (self:SeatOfHero(hero) or "?") or "none"
    measured.attackerIsHero = attacker ~= nil and attacker == hero
    local a = args()
    local weaponData = type(g.GetWeaponData) == "function" and g.GetWeaponData(attacker, a.SourceWeapon) or nil
    local ok, m = pcall(g.CalculateDamageMultipliers, attacker, victim, weaponData, a)
    measured.multipliers = ok and m or ("error:" .. tostring(m):gsub("%s", "_"):sub(1, 80))
  end
  if attacker and run then SeatContext.scoped(s, run, attacker, measure) else measure() end
  local mods = {}
  for _, mod in ipairs(type(victim.IncomingDamageModifiers) == "table" and victim.IncomingDamageModifiers or {}) do
    local parts = {}
    for k, v in pairs(mod) do if type(v) ~= "table" then parts[#parts + 1] = k .. ":" .. tostring(v) end end
    table.sort(parts)
    mods[#mods + 1] = "{" .. table.concat(parts, ",") .. "}"
  end
  local before, armor0 = victim.Health, tonumber(victim.HealthBuffer) or 0
  -- every retail gate of Damage/DamageEnemy/ProcessHealthBuffer (CombatLogic.lua:1138, 1495, 1637)
  local function gates()
    return ("ignoreDamage=%s hitShields=%s healthTicks=%s dodgeCooldown=%s earlyExit=%s handlingDeath=%s reachedEnd=%s stage=%s"):format(
      tostring(victim.IgnoreDamage), tostring(victim.HitShields), tostring(victim.HealthTicks), tostring(victim.DodgeCooldown),
      tostring(victim.EarlyExit), tostring(type(g.SessionMapState) == "table" and g.SessionMapState.HandlingDeath),
      tostring(victim.ReachedAIStageEnd), tostring(victim.AIStageActive))
  end
  local gates0 = gates()
  local a = args()
  local ok, err = pcall(g.thread, g.Damage, victim, a)
  local after, armor1 = victim.Health, tonumber(victim.HealthBuffer) or 0
  return ("gatesBefore=[" .. gates0 .. "] gatesAfter=[" .. gates() .. "] unit=%d:%s attacker=%s heroInScope=%s attackerIsHero=%s multipliers=%s requested=%s computedAmount=%s hp=%s->%s armor=%s->%s line=%s phase=%s/%s invulnerable=%s damage=%s incoming=%s"):format(
    victim.ObjectId, tostring(victim.Name), tostring(who), tostring(measured.heroSeat), tostring(measured.attackerIsHero),
    tostring(measured.multipliers), tostring(amount), tostring(a.DamageAmount), tostring(before), tostring(after),
    tostring(armor0), tostring(armor1), tostring(victim.AIEndHealthThreshold), tostring(victim.CurrentPhase), tostring(victim.Phases),
    sorted(victim.InvulnerableFlags), ok and "ok" or ("error:" .. tostring(err):gsub("%s", "_"):sub(1, 80)), table.concat(mods, ";"))
end

function Bossmp.bossmp(console, words, handlers)
  local tail
  words, tail = request(words)
  local game = handlers.game
  if not Session.isAuthority(console.session) or not game then return "ERR bossmp requires local authority" .. tail end
  local usage = "ERR usage: bossmp status | bossmp where <object> | bossmp heroteam <multiplier> | bossmp notify within|outside <distance> <timeout>" .. tail
  local verb = words[2]
  if verb == nil or verb == "status" then
    return "OK bossmp status" .. tail .. "\n  " .. table.concat(game:TestBossmpRows(), "\n  ")
  end
  if verb == "damage" and #words == 5 and words[3]:match("^[%w_]+$") and (words[4] == "none" or tonumber(words[4]))
    and tonumber(words[5]) then
    local ok, result, why = pcall(game.TestDamageProbe, game, words[3], words[4], tonumber(words[5]))
    if not ok or not result then return "ERR bossmp damage " .. tostring(why or result):gsub("%s", "_") .. tail end
    return "OK bossmp damage " .. result .. tail
  end
  if verb == "where" and #words == 3 and words[3]:match("^[%w_:]+$") then
    local found = game.TestTeleportTarget and game:TestTeleportTarget(words[3])
    -- a map id (a spawn point, MoveHeroToRoomPosition's destination) is no tracked object
    if not found and tonumber(words[3]) then found = { id = tonumber(words[3]), name = "map" } end
    if not found then return "ERR bossmp where: no object " .. words[3] .. tail end
    local ox, oy = game:location(found.id)
    if not ox then return "ERR bossmp where: no position for " .. tostring(found.id) .. tail end
    local parts = {}
    for _, entry in ipairs(game:SeatWorldSeats()) do
      local x, y = game:location(entry.hero.ObjectId)
      if x then parts[#parts + 1] = ("seat%d=%.0f"):format(entry.seat, math.sqrt((x - ox) ^ 2 + (y - oy) ^ 2)) end
    end
    return ("OK bossmp where id=%d name=%s x=%.0f y=%.0f %s%s"):format(found.id, found.name, ox, oy, table.concat(parts, " "), tail)
  end
  if verb == "heroteam" and #words == 3 and tonumber(words[3]) then
    local g = rom.game
    g.SetThingProperty({ Property = "ElapsedTimeMultiplier", Value = tonumber(words[3]), ValueChangeType = "Absolute",
      DataValue = false, DestinationNames = { "HeroTeam" } })
    return "OK bossmp heroteam " .. words[3] .. tail
  end
  if verb == "notify" and #words == 5 and (words[3] == "within" or words[3] == "outside") and tonumber(words[4]) and tonumber(words[5]) then
    local ok, result, why = pcall(game.TestNotifyProbe, game, words[3], tonumber(words[4]), tonumber(words[5]))
    if not ok or not result then return "ERR bossmp notify " .. tostring(why or result):gsub("%s", "_") .. tail end
    return "OK bossmp notify " .. result .. tail
  end
  return usage
end

return Bossmp
