-- Enemy target choice among seats (D047 P5, B class; the rule is
-- gameplay/aggro.lua). Part of the Game class (hack/game.lua). Authority only.
--
-- Retail enemy AI knows one hero, CurrentRun.Hero (EnemyAILogic.lua
-- GetTargetId 5372: the target is CurrentRun.Hero.ObjectId unless the AI
-- data names another kind of target; 5590 TargetPlayerIfNoTarget; every
-- distance, angle and line-of-sight check of the AI functions reads the same
-- value). The seat context makes that value per task (hack/seat_context.lua),
-- so the whole choice is: at each retail decision point pick a seat, and run
-- the enemy's AI task as that seat until its next decision. Registry hooks,
-- owner "aggro":
--
--   SetAI          marks the running coroutine as that enemy's AI task (every
--                  retail AI task starts as thread(SetAI, name, enemy, ...)).
--   GetTargetId    picks a seat (online, live, not down, targetable); in the
--                  enemy's own AI task the task's context becomes that seat
--                  (Ctx.retask, kept across waits); anywhere else (a damaged
--                  enemy's OnDamagedFireProjectiles, PowersLogic.lua:89) the
--                  one call runs in a scope of that seat. With the context
--                  off, a retail answer naming the stock hero is mapped to
--                  the chosen seat's unit.
--   Damage         records the seat whose hero attacked an enemy last.
--   IsAIActive     "cut on hero death" (EnemyAILogic.lua:5783) only once
--                  every seat is down: a task whose context is a dead seat
--                  asks as the live representative. StagedAI's per-stage
--                  check (5605) reads the task's context, which the seat
--                  context hands to a live seat at the task's next resume
--                  (seat_context.lua aiFollowLive).
--
-- Readback (status.txt, `aggro status`): one line for the rule and one per
-- enemy with its decisions: picks per seat (the rule's choice) and targeted
-- per seat (retail's answer was that seat's unit).

local Aggro = import("gameplay/aggro.lua")
local SeatContext = import("hack/seat_context.lua")
local Session = import("protocol/session.lua")

local Part = { methods = {} }
local Game = Part.methods

function Game:AggroState()
  local st = self.aggro
  if not st then
    st = { enemies = setmetatable({}, { __mode = "k" }), tasks = setmetatable({}, { __mode = "k" }),
      rng = Aggro.rng(config and config.aggroSeed or (os.time and os.time()) or 1), decisions = 0,
      reasons = {}, serial = 0 }
    self.aggro = st
  end
  return st
end

local function enemyRecord(st, enemy)
  local rec = st.enemies[enemy]
  if not rec then
    st.serial = st.serial + 1
    rec = { serial = st.serial, picks = {}, targeted = {}, decisions = 0 }
    st.enemies[enemy] = rec
  end
  return rec
end

-- An enemy of this room: retail's ActiveEnemies entry, not a seat hero.
local function activeEnemy(self, g, enemy)
  return type(enemy) == "table" and enemy.ObjectId ~= nil and type(g.ActiveEnemies) == "table"
    and g.ActiveEnemies[enemy.ObjectId] == enemy and self:SeatOfHero(enemy) == nil
end

local function empty(t)
  return type(t) ~= "table" or next(t) == nil
end

-- The seats an enemy may target now, sorted: online, the hero bound here,
-- live (not dead, health > 0), not held down; targetable (retail GetTargetId
-- skips a hero with UntargetableFlags) unless no seat is.
function Game:AggroCandidates()
  local g = rom.game
  local live, targetable = {}, {}
  for seat, slot in pairs(self.session and self.session.slots or {}) do
    local hero = Session.slotOnline(slot) and self:SeatHero(seat)
    if type(hero) == "table" and hero.ObjectId and SeatContext.live(hero) and not self:SeatIsDown(seat) then
      live[#live + 1] = seat
      if empty(hero.UntargetableFlags) then targetable[#targetable + 1] = seat end
    end
  end
  local seats = #targetable > 0 and targetable or live
  table.sort(seats)
  return seats, g
end

-- The rule's pick for `enemy` now, recorded. Returns the seat, its hero and why.
function Game:AggroPick(enemy)
  local seats, g = self:AggroCandidates()
  if #seats == 0 then return end
  local st = self:AggroState()
  local rec = enemyRecord(st, enemy)
  local function closest()
    local ids, seatOf = {}, {}
    for _, seat in ipairs(seats) do
      local hero = self:SeatHero(seat)
      ids[#ids + 1] = hero.ObjectId
      seatOf[hero.ObjectId] = seat
    end
    local ok, id = pcall(g.GetClosest, { Id = enemy.ObjectId, DestinationIds = ids })
    return ok and seatOf[id] or nil
  end
  local seat, why = Aggro.pick(st.rng, seats, rec.lastSeat, config and config.aggroLastAttacker, closest)
  rec.decisions = rec.decisions + 1
  rec.picks[seat] = (rec.picks[seat] or 0) + 1
  rec.lastPick, rec.lastWhy = seat, why
  st.decisions = st.decisions + 1
  st.reasons[why] = (st.reasons[why] or 0) + 1
  return seat, self:SeatHero(seat), why, rec
end

-- GetTargetId(enemy, aiData) (registry owner "aggro").
function Game:AggroTarget(nextFn, enemy, aiData, ...)
  local g = rom.game
  if not activeEnemy(self, g, enemy) then return nextFn(enemy, aiData, ...) end
  local seat, hero, _, rec = self:AggroPick(enemy)
  if not hero then return nextFn(enemy, aiData, ...) end
  local st = self:AggroState()
  local s = self:SeatContext()
  local run = SeatContext.heroRun(g)
  local id
  if SeatContext.active(s) and run then
    local co = coroutine.running()
    if co and st.tasks[co] == enemy and SeatContext.retask(s, g, hero) then
      id = nextFn(enemy, aiData, ...)
    elseif run.Hero ~= hero then
      st.scoped = (st.scoped or 0) + 1
      id = SeatContext.scoped(s, run, hero, nextFn, enemy, aiData, ...)
    else
      id = nextFn(enemy, aiData, ...)
    end
  else
    id = nextFn(enemy, aiData, ...)
    local stock = self:StockHero()
    if stock and hero ~= stock and id == stock.ObjectId then
      id = hero.ObjectId
      st.mapped = (st.mapped or 0) + 1
    end
  end
  if id == hero.ObjectId then rec.targeted[seat] = (rec.targeted[seat] or 0) + 1 end
  return id
end

-- SetAI(name, enemy, args): the enemy's AI task (owner "aggro").
function Game:AggroTask(nextFn, name, enemy, ...)
  local co = coroutine.running()
  local st = self:AggroState()
  if not co or type(enemy) ~= "table" then return nextFn(name, enemy, ...) end
  local previous = st.tasks[co]
  local s = self.seatContext
  local prevEnemy = s and s.enemyTask and s.enemyTask[co]
  st.tasks[co] = enemy
  SeatContext.setEnemyTask(s, co, true)
  local results = table.pack(pcall(nextFn, name, enemy, ...))
  st.tasks[co] = previous
  SeatContext.setEnemyTask(s, co, prevEnemy)
  if not results[1] then error(results[2], 0) end
  return table.unpack(results, 2, results.n)
end

-- Damage(victim, args): the seat whose hero attacked an enemy last.
function Game:AggroDamage(nextFn, victim, args, ...)
  local g = rom.game
  if type(args) == "table" and activeEnemy(self, g, victim) then
    local attacker = args.AttackerTable
    local seat = self:SeatOfHero(attacker)
    if not seat and args.AttackerId ~= nil then
      for other in pairs(self.session and self.session.slots or {}) do
        local hero = self:SeatHero(other)
        if hero and hero.ObjectId == args.AttackerId then seat = other end
      end
    end
    if seat then
      local rec = enemyRecord(self:AggroState(), victim)
      rec.lastSeat = seat
      rec.hits = (rec.hits or 0) + 1
    end
  end
  return nextFn(victim, args, ...)
end

-- IsAIActive(enemy): retail stops an enemy on the hero's death; with seats,
-- only when every seat is down.
function Game:AggroActive(nextFn, ...)
  local g = rom.game
  local s = self.seatContext
  local run = SeatContext.heroRun(g)
  local hero = run and run.Hero
  if SeatContext.active(s) and hero and hero.IsDead and self:SeatOfHero(hero) then
    local rep = self:Representative()
    if rep and rep ~= hero and SeatContext.live(rep) then
      local st = self:AggroState()
      st.activeLive = (st.activeLive or 0) + 1
      return SeatContext.worldScoped(s, run, rep, nextFn, ...)
    end
  end
  return nextFn(...)
end

-- Registry hooks (owner "aggro", Game:InstallHooks).
function Game:AggroHooks()
  return {
    { "SetAI", function(nextFn, ...) return self:AggroTask(nextFn, ...) end },
    { "GetTargetId", function(nextFn, ...) return self:AggroTarget(nextFn, ...) end },
    { "Damage", function(nextFn, ...) return self:AggroDamage(nextFn, ...) end },
    { "IsAIActive", function(nextFn, ...) return self:AggroActive(nextFn, ...) end },
  }
end

local function seatCounts(t)
  local seats = {}
  for seat in pairs(t) do seats[#seats + 1] = seat end
  table.sort(seats)
  local parts = {}
  for _, seat in ipairs(seats) do parts[#parts + 1] = seat .. ":" .. t[seat] end
  return #parts > 0 and table.concat(parts, ",") or "none"
end

-- Status rows: the rule, then one row per enemy still in this room.
function Game:AggroLines()
  local st = self.aggro
  local g = rom.game
  local reasons = st and st.reasons or {}
  local lines = { ("aggro p=%.2f decisions=%d attacker=%d other=%d closest=%d only=%d scoped=%d mapped=%d activeLive=%d draws=%d"):format(
    Aggro.probability(config and config.aggroLastAttacker), st and st.decisions or 0, reasons.attacker or 0,
    reasons.other or 0, reasons.closest or 0, reasons.only or 0, st and st.scoped or 0, st and st.mapped or 0,
    st and st.activeLive or 0, st and st.rng.draws or 0) }
  if not st then return lines end
  local rows = {}
  for enemy, rec in pairs(st.enemies) do
    if activeEnemy(self, g, enemy) and not enemy.IsDead then rows[#rows + 1] = { enemy = enemy, rec = rec } end
  end
  table.sort(rows, function(a, b) return a.enemy.ObjectId < b.enemy.ObjectId end)
  for _, row in ipairs(rows) do
    local rec = row.rec
    lines[#lines + 1] = ("aggroEnemy id=%d name=%s last=%s hits=%d decisions=%d picks=%s targeted=%s lastPick=%s why=%s"):format(
      row.enemy.ObjectId, tostring(row.enemy.Name), tostring(rec.lastSeat or "none"), rec.hits or 0, rec.decisions,
      seatCounts(rec.picks), seatCounts(rec.targeted), tostring(rec.lastPick or "none"), tostring(rec.lastWhy or "none"))
  end
  return lines
end

-- status.txt rows of D047 P5: enemy targets, seat uses.
function Game:P5Lines()
  local lines = self:AggroLines()
  for _, part in ipairs({ "UseLines", "RewardKindLines" }) do
    if type(self[part]) == "function" then
      for _, line in ipairs(self[part](self)) do lines[#lines + 1] = line end
    end
  end
  return lines
end

-- Console: aggro status | aggro clear (counts only; the last attacker stays)
-- | aggro seed <n> (the private stream; tests).
function Game:AggroCommand(words)
  local req = words[#words] and words[#words]:match("^req=([%w_%-]+)$")
  local n = req and #words - 1 or #words
  local tail = req and (" req=" .. req) or ""
  if not self.session or not Session.isAuthority(self.session) then return "ERR aggro requires the authority" .. tail end
  local verb = words[2]
  local st = self:AggroState()
  if verb == "clear" and n == 2 then
    for _, rec in pairs(st.enemies) do rec.picks, rec.targeted, rec.decisions = {}, {}, 0 end
    st.decisions, st.reasons = 0, {}
  elseif verb == "seed" and n == 3 and words[3]:match("^%d+$") then
    st.rng = Aggro.rng(tonumber(words[3]))
  elseif not (verb == "status" and n == 2) then
    return "ERR usage: aggro status | aggro clear | aggro seed <n>" .. tail
  end
  local out = { "OK aggro " .. verb .. tail }
  for _, line in ipairs(self:AggroLines()) do out[#out + 1] = "  " .. line end
  return table.concat(out, "\n")
end

return Part
