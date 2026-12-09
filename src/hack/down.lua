-- A seat down in a combat room, and the end of a night (D026, D061-3, D080, D084).
-- One rule for every seat (D049, D050): nothing here asks which seat holds the
-- retail player unit.
--
--   down     a seat hero takes an ordinary lethal hit (retail Kill from Damage,
--            Killed, not forced) while another roster seat is not down (online
--            or offline, D084): the seat is held down. Its hero table stays (traits, max health, weapons),
--            Health = 0, its unit stays in the room inert (below). Retail Kill
--            and KillHero do not run (lead A-Q7: no removal and rebuild).
--   night end  a lethal hit leaves no seat that is not down (D084: a
--            disconnect never ends the night; a seat whose player is offline
--            and that is not down keeps it open until the player is back), or the hit is forced
--            (IgnoreLastStand, CauseOfDeathOverride), or the run is past its
--            combat (Cleared, true ending, dream): retail Kill runs once, in
--            the context of the seat that went down last (D061-3), so retail
--            KillHero, its death presentation and every CurrentRun.Hero read
--            on the way are that seat's. Retail scripted KillHero (story,
--            endings) runs as retail and ends every down record.
--   revive   the team enters the next room through the room's exit (the room
--            it left is Leaving): every down seat comes back with 1 HP, same
--            max health and boons (D026). A same-room reload keeps it down.
--   offline  a seat whose player is offline (protocol/presence.lua) is not
--            down and does not come back: its unit stays where it was, inert,
--            and it counts as not down (D084). When the player is back the
--            unit is restored in place.
--
-- Inert unit (down or offline): the retail per-hero flag helpers, run in the
-- seat's context so they act on that seat's hero and unit: SetPlayerInvulnerable,
-- UntargetableFlags (retail GetTargetId skips such a hero), the engine's
-- SetUntargetable, SetPlayerPhasing (CollideWithUnits off), Stop. Every flag
-- is the one name FLAG; retail SetupHeroObject (and the seat room setup, P2)
-- clears the tables per room, so the step re-applies what is still wanted.
-- Clients draw a down seat from the snapshot (al = false, hack/actors.lua).
--
-- The representative seat (hack/seat_context.lua, D049) is the lowest online
-- seat whose hero is live (Health > 0): a down or offline seat hands its class
-- C duties ("the hero" of retail code without a subject) to the next one
-- (problem graph hostdown=transfer). Enemies choose among standing seats
-- (hack/aggro.lua).
local HubRoom = import("hack/hub_room.lua")
local Session = import("protocol/session.lua")
local SeatContext = import("hack/seat_context.lua")
local Down = {}

Down.FLAG = "H2TInert"

-- The down state on the Game: seats = { [seat] = record (session, run, hero,
-- room, generation, mapState, lethal, order) }, serial, inert = { [seat] =
-- { hero, id, why } }, ended = { seat, reason, run, hero }, ending (the run
-- whose end is under way), setup, and
-- the counters of the readback (Down.line).
local function state(game)
  local d = game.downs
  if not d then
    d = { seats = {}, inert = {}, serial = 0 }
    game.downs = d
  end
  d.seats, d.inert, d.serial = d.seats or {}, d.inert or {}, d.serial or 0
  return d
end

local function valid(game, stock, rec)
  return rec.session == game.session and rec.run == stock.CurrentRun and not rec.hero.IsDead
    and not (stock.SessionMapState and stock.SessionMapState.HandlingDeath)
    and not stock.CurrentHubRoom
end

-- The down record of `hero` (or of any seat when hero is nil, the latest),
-- if it is still the current run's and session's; and its seat.
function Down.active(game, stock, hero)
  local d = game.downs
  local best, bestSeat
  for seat, rec in pairs(d and d.seats or {}) do
    if (hero == nil or hero == rec.hero) and valid(game, stock, rec)
      and (not best or rec.order > best.order) then
      best, bestSeat = rec, seat
    end
  end
  return best, bestSeat
end

-- The down seats, sorted.
function Down.seats(game, stock)
  local seats = {}
  for seat, rec in pairs(game.downs and game.downs.seats or {}) do
    if valid(game, stock, rec) then seats[#seats + 1] = seat end
  end
  table.sort(seats)
  return seats
end

local function clearAll(game)
  local d = state(game)
  for seat in pairs(d.seats) do d.seats[seat] = nil end
end

-- The run room the team is in (not a hub, not being handled as a death),
-- loaded or still loading: where a seat goes down.
local function here(game, stock)
  local run = stock.CurrentRun
  local room = type(run) == "table" and run.CurrentRoom
  local map = stock.SessionMapState
  if not game.session or not Session.isAuthority(game.session) or stock.CurrentHubRoom
    or type(room) ~= "table" or HubRoom.isMap(stock, room.Name) or type(map) ~= "table" or map.HandlingDeath then return end
  return { room = room, mapState = map,
    generation = stock.SessionState and tonumber(stock.SessionState.MapLoads) or 0 }
end

-- The loaded combat room (not a hub, not being handled as a death).
local function world(game, stock)
  if not game.session or not Session.isAuthority(game.session) or stock.CurrentHubRoom then return end
  local room = game:ActiveRoom(stock)
  local load = room and not HubRoom.isMap(stock, room.Name) and game:LoadedRoom(room)
  if load and not load.mapState.HandlingDeath then return load end
end

-- `seat` is down: its record is still this night's.
local function seatDown(game, stock, seat)
  local rec = game.downs and game.downs.seats[seat]
  return rec ~= nil and valid(game, stock, rec)
end

-- `seat` is not down (D084): a roster seat without a down record, online or
-- not. A seat whose player is offline holds the night open (its unit inert,
-- waiting for the reconnect); so does an online seat whose unit is not bound
-- yet (a room just loaded, a rejoin).
local function alive(game, stock, seat)
  local slot = game.session.slots[seat]
  if not slot or seatDown(game, stock, seat) then return false end
  local hero = game:SeatHero(seat)
  return not (hero and hero.IsDead)
end

local function anyAlive(game, stock, except)
  local seats = {}
  for seat in pairs(game.session.slots) do seats[#seats + 1] = seat end
  table.sort(seats)
  for _, seat in ipairs(seats) do
    if seat ~= except and alive(game, stock, seat) then return seat end
  end
end

local function call(stock, name, args)
  local f = stock[name]
  if type(f) == "function" then return pcall(f, args) end
end

local function empty(t) return type(t) ~= "table" or next(t) == nil end

-- The retail per-hero flags of an inert unit, in the seat's own context.
local function setInert(game, stock, hero, on)
  local run = stock.CurrentRun
  if type(run) ~= "table" or type(hero) ~= "table" or not hero.ObjectId then return end
  hero.InvulnerableFlags = hero.InvulnerableFlags or {}
  hero.UntargetableFlags = hero.UntargetableFlags or {}
  hero.PhasingFlags = hero.PhasingFlags or {}
  SeatContext.scoped(game:SeatContext(), run, hero, function()
    local id = hero.ObjectId
    if on then
      if type(stock.SetPlayerInvulnerable) == "function" then stock.SetPlayerInvulnerable(Down.FLAG) end
      hero.UntargetableFlags[Down.FLAG] = true
      call(stock, "SetUntargetable", { Id = id })
      if type(stock.SetPlayerPhasing) == "function" then stock.SetPlayerPhasing(Down.FLAG) end
      call(stock, "Stop", { Id = id, StopRotation = true })
    else
      if type(stock.SetPlayerVulnerable) == "function" then stock.SetPlayerVulnerable(Down.FLAG) end
      hero.UntargetableFlags[Down.FLAG] = nil
      if empty(hero.UntargetableFlags) then call(stock, "SetTargetable", { Id = id }) end
      if type(stock.SetPlayerUnphasing) == "function" then stock.SetPlayerUnphasing(Down.FLAG) end
    end
  end)
end

-- Why `seat`'s unit is inert now: "down", "offline", or nil.
local function inertWhy(game, stock, seat, hero)
  if seatDown(game, stock, seat) then return "down" end
  local slot = game.session.slots[seat]
  if slot and not Session.slotOnline(slot) then return "offline" end
end

-- Bring every seat's unit in this room to what it should be (inert or not).
local function present(game, stock)
  local d = state(game)
  local seen = {}
  if world(game, stock) then
    for seat in pairs(game.session.slots) do
      local hero = game:SeatHero(seat)
      if type(hero) == "table" and hero.ObjectId then
        seen[seat] = true
        local why = inertWhy(game, stock, seat, hero)
        local rec = d.inert[seat]
        local applied = rec and rec.hero == hero and rec.id == hero.ObjectId
          and type(hero.InvulnerableFlags) == "table" and hero.InvulnerableFlags[Down.FLAG] == true
        if why and not applied then
          setInert(game, stock, hero, true)
          d.inert[seat] = { hero = hero, id = hero.ObjectId, why = why }
        elseif why then
          rec.why = why
        elseif rec then
          if rec.hero == hero and rec.id == hero.ObjectId then setInert(game, stock, hero, false) end
          d.inert[seat] = nil
        end
      end
    end
  end
  for seat in pairs(d.inert) do
    if not seen[seat] then d.inert[seat] = nil end -- that unit left with its room
  end
end

local function begin(game, stock, seat, load, hero, args)
  local d = state(game)
  d.serial = d.serial + 1
  d.seats[seat] = { session = game.session, run = stock.CurrentRun, hero = hero, seat = seat,
    room = load.room, generation = load.generation, mapState = load.mapState, lethal = args, order = d.serial }
  d.downs = (d.downs or 0) + 1
  hero.Health = 0
  if stock.FrameState then stock.FrameState.RequestUpdateHealthUI = true end
  present(game, stock)
end

-- The night ends (D061-3): retail Kill of `hero` (under every hook: the down
-- hook would hold it again), so retail takes it for "the hero" (victim ==
-- CurrentRun.Hero) and runs KillHero and the death presentation as that seat.
-- It runs as a retail task started inside a scope of `hero`, so the task's own
-- context is that seat (hack/seat_context.lua: a thread started in a scope
-- inherits it) and stays so across the presentation's waits and the load into
-- the hub; no scope is held open across a yield (live run 3: a scope held
-- across the hub load restored a hero table the hub had replaced,
-- foreignWrite). Once per run: a later lethal hit on any seat is held.
local function endNight(game, stock, seat, hero, args, reason)
  local d = state(game)
  local run = stock.CurrentRun
  if d.ending == run then return end
  d.ending = run
  d.ended = { seat = seat, reason = reason, run = run }
  local s = game:SeatContext()
  local function kill()
    if stock.CurrentRun ~= run or hero.IsDead then return end
    if SeatContext.taskHero(stock) == hero then return game:RetailKill(hero, args) end
    -- When running under a minimal test harness without the resume hook installed,
    -- scope the call directly to the seat hero.
    return SeatContext.scoped(s, run, hero, game.RetailKill, game, hero, args)
  end
  -- D085: the night's end is that seat's event: a dialogue its presentation
  -- plays (Moros's main story lines) has it as initiator, gathering no one; a
  -- non main story one is its own (hack/dialogue.lua Game:RunSeatEvent).
  if seat and type(game.RunSeatEvent) == "function" then
    return game:RunSeatEvent(seat, SeatContext.scoped, s, run, hero, stock.thread, kill)
  end
  SeatContext.scoped(s, run, hero, stock.thread, kill)
end

function Down.kill(game, stock, original, victim, args, ...)
  local run = stock.CurrentRun
  local seat = run and victim and game.session and game:SeatOfHero(victim)
  if not seat then return original(victim, args, ...) end
  if Down.active(game, stock, victim) or state(game).ending == run then return end
  local ordinary = args and args.Killed == true and not args.IgnoreLastStand
    and not (stock.SessionMapState and stock.SessionMapState.CauseOfDeathOverride)
  local load = here(game, stock)
  local combat = load and not run.Cleared and not run.PlayedTrueEnding and not run.IsDreamRun
  if ordinary and combat and type(victim.Health) == "number" and victim.Health <= 0
    and anyAlive(game, stock, seat) then
    begin(game, stock, seat, load, victim, args)
    return
  end
  local reason = not ordinary and "forced" or not combat and "retail" or "all-down"
  return endNight(game, stock, seat, victim, args, reason)
end

-- Retail KillHero (a death, a story kill, an ending): the night ends, every
-- down record with it.
function Down.killHero(game, stock, original, victim, ...)
  local d = state(game)
  clearAll(game)
  if not d.ended or d.ended.run ~= stock.CurrentRun then
    d.ended = { seat = game.session and game:SeatOfHero(victim), reason = "retail", run = stock.CurrentRun }
  end
  -- Readback: the seat retail KillHero runs as (its CurrentRun.Hero, D061-3).
  d.ended.hero = game.session and game:SeatOfHero(SeatContext.taskHero(stock)) or nil
  d.ends = (d.ends or 0) + 1
  return original(victim, ...)
end

-- A down hero is held at 0: no heal.
function Down.health(game, stock, original, victim, ...)
  if victim and Down.active(game, stock, victim) then return end
  return original(victim, ...)
end

local function resolveHeroSeat(game, unit, hintSeat)
  if type(unit) ~= "table" then return nil end
  if type(hintSeat) == "number" then
    if type(game.SeatHero) == "function" and game:SeatHero(hintSeat) == unit then
      return hintSeat
    end
    local gi = type(game.guestInputs) == "table" and game.guestInputs[hintSeat]
    if type(gi) == "table" and gi.actor == unit then
      return hintSeat
    end
  end
  if type(game.guestInputs) == "table" then
    for s, gi in pairs(game.guestInputs) do
      if type(gi) == "table" and gi.actor == unit then return s end
    end
  end
  local seat = type(game.SeatOfHero) == "function" and game:SeatOfHero(unit) or nil
  if not seat and type(game.SeatHero) == "function" then
    for s in pairs(game.session and game.session.slots or {}) do
      if game:SeatHero(s) == unit then seat = s; break end
    end
  end
  return seat
end

-- A down or offline seat's hero takes no damage (its unit is inert); forced
-- damage (IgnoreLastStand, CauseOfDeathOverride) is retail's.
-- D137 §3.3 (Astra Blocker #1 / Opus Blocker N-2):
--   1. Hero victims: suppress authority-native Damage / DamageHero on remote seats
--      unless the call is an authority-adjudicated hurt inside withAuthorityDamage
--      with H2TAdjudicated == true.
--   2. Non-hero (enemy) victims: suppress authority-native Damage inflicted by a
--      remote seat hero unless H2TAdjudicated == true (from E_HIT) OR the weapon /
--      projectile is an authority-owned sustained field / parabolic projectile.
function Down.damage(game, stock, original, victim, args, ...)
  if args and (args.IgnoreLastStand or (stock.SessionMapState and stock.SessionMapState.CauseOfDeathOverride)) then
    return original(victim, args, ...)
  end
  if victim and game.session and Session.isAuthority(game.session) then
    local isAdjudicated = type(args) == "table" and args.H2TAdjudicated == true
    local hintSeat = isAdjudicated and args.H2TAdjudicatedSeat or nil
    local seat = resolveHeroSeat(game, victim, hintSeat)
    if seat then
      if game.adjudicate and type(game.adjudicate.shouldSuppressNativeDamageHero) == "function" then
        local inAuthHurt = type(game.adjudicate.isApplyingAuthorityHurt) == "function"
          and game.adjudicate:isApplyingAuthorityHurt(seat)
        if (not isAdjudicated or not inAuthHurt) and game.adjudicate:shouldSuppressNativeDamageHero(seat) then
          if not isAdjudicated and type(game.AdjudicateNativeHeroHit) == "function" then
            game:AdjudicateNativeHeroHit(seat, victim, args, stock)
          end
          return
        end
      end
    elseif not isAdjudicated
      and game.adjudicate
      and type(game.adjudicate.shouldSuppressNativeEnemyDamage) == "function"
      and type(args) == "table" then
      local attackerSeat = resolveHeroSeat(game, args.AttackerTable)
      local attackerId = args.AttackerId
      if not attackerSeat and type(attackerId) == "number" and type(game.SeatHero) == "function" then
        for s in pairs(game.session.slots or {}) do
          local h = game:SeatHero(s)
          if type(h) == "table" and h.ObjectId == attackerId then attackerSeat = s; break end
        end
      end
      if attackerSeat then
        local weaponName = args.SourceWeapon or args.WeaponName
        local projName = args.SourceProjectile
        if game.adjudicate:shouldSuppressNativeEnemyDamage(attackerSeat, weaponName, projName, args) then
          return
        end
      end
    end
    local d = game.downs
    for s, rec in pairs(d and d.inert or {}) do
      if rec.hero == victim and rec.id == victim.ObjectId and inertWhy(game, stock, s, victim) then return end
    end
  end
  return Down.health(game, stock, original, victim, args, ...)
end
Down.damageHero = Down.damage

-- Retail SetupHeroObject of the retail player unit in a new room: remember the
-- load; Down.confirm (also on the map load callback) revives once both agree.
function Down.heroSetup(game, stock, room)
  local down = Down.active(game, stock)
  local map = stock.SessionMapState
  local generation = stock.SessionState and stock.SessionState.MapLoads
  if not down or not room or room ~= down.run.CurrentRoom or HubRoom.isMap(stock, room.Name)
    or not map or map.DeferredObstacleInitializationFinished ~= true or map == down.mapState
    or not generation or generation <= down.generation then return end
  state(game).setup = { room = room, mapState = map, generation = generation }
  Down.confirm(game, stock)
end

-- The new room is loaded: down seats of the room the team left come back with
-- 1 HP (D026); a reload of the same room keeps them down.
function Down.confirm(game, stock)
  local d = game.downs
  local setup = d and d.setup
  local load = setup and game:LoadedRoom(setup.room)
  if not load or load.mapState ~= setup.mapState or load.generation ~= setup.generation then return end
  d.setup = nil
  for seat, rec in pairs(d.seats) do
    if valid(game, stock, rec) and setup.generation > rec.generation then
      if setup.room ~= rec.room and rec.room.Leaving then
        d.seats[seat] = nil
        rec.hero.Health = 1
        d.revived = (d.revived or 0) + 1
        d.lastRevived = seat
        if stock.FrameState then stock.FrameState.RequestUpdateHealthUI = true end
      elseif setup.room == rec.room then
        rec.mapState, rec.generation = setup.mapState, setup.generation
        rec.hero.Health = 0
      end
    end
  end
end

-- Every step on the authority: drop stale records, hold down heroes at 0,
-- present inert units. The step never ends the night (D084: only a lethal
-- hit that leaves no seat standing, or retail's own KillHero).
function Down.update(game, stock)
  if not game.session or not Session.isAuthority(game.session) then return end
  local d = state(game)
  for seat, rec in pairs(d.seats) do
    if not valid(game, stock, rec) then d.seats[seat] = nil end
  end
  local load = world(game, stock)
  for _, rec in pairs(d.seats) do
    if load and load.room == rec.room and load.mapState == rec.mapState then rec.hero.Health = 0 end
  end
  present(game, stock)
end

-- down seats=<seat:standing|unbound|down|down+offline|offline|dead,...> inert=<seat:why,...> downs=<n> revived=<n>
-- lastRevived=<seat> ended=<seat>:<reason>|none killHero=<n> killHeroAs=<seat KillHero ran as>|none
function Down.line(game, stock)
  local parts = {}
  local seats = {}
  for seat in pairs(game.session and game.session.slots or {}) do seats[#seats + 1] = seat end
  table.sort(seats)
  local d = game.downs or {}
  for _, seat in ipairs(seats) do
    local hero = game:SeatHero(seat)
    local slot = game.session.slots[seat]
    local word = seatDown(game, stock, seat) and "down" or (not Session.slotOnline(slot) and "offline")
      or (alive(game, stock, seat) and (hero and "standing" or "unbound")) or "dead"
    if word == "down" and not Session.slotOnline(slot) then word = "down+offline" end
    parts[#parts + 1] = seat .. ":" .. word
  end
  local inert = {}
  for _, seat in ipairs(seats) do
    local rec = d.inert and d.inert[seat]
    if rec then inert[#inert + 1] = seat .. ":" .. rec.why end
  end
  local ended = d.ended and (tostring(d.ended.seat) .. ":" .. d.ended.reason) or "none"
  return ("down seats=%s inert=%s downs=%d revived=%d lastRevived=%s ended=%s killHero=%d killHeroAs=%s"):format(
    #parts > 0 and table.concat(parts, ",") or "none", #inert > 0 and table.concat(inert, ",") or "none",
    d.downs or 0, d.revived or 0, tostring(d.lastRevived or "none"), ended, d.ends or 0,
    tostring(d.ended and d.ended.hero or "none"))
end

-- D137 §5.1a (H-08) & §10 Q1: Closed 3-state lifeState projection stripping live
-- mapState references: { status = "alive"|"downed"|"hub_dead", downMeta? }.
function Down.lifeState(game, stock, seat)
  local hero = game and type(game.SeatHero) == "function" and game:SeatHero(seat) or nil
  if (stock and stock.CurrentHubRoom ~= nil) or (type(hero) == "table" and hero.IsDead == true) then
    return { status = "hub_dead" }
  end
  local rec = game and game.downs and game.downs.seats and game.downs.seats[seat]
  if rec and valid(game, stock, rec) then
    local lethal = type(rec.lethal) == "table" and rec.lethal or nil
    return {
      status = "downed",
      downMeta = {
        runId = (type(rec.run) == "table" and rec.run.H2TRunId) or 0,
        roomName = (type(rec.room) == "table" and rec.room.Name) or "",
        generation = rec.generation or 0,
        lethalSourceName = lethal and (lethal.AttackerName or lethal.SourceWeapon) or nil,
        lethalEffectName = lethal and lethal.EffectName or nil,
        order = rec.order or 0,
      },
    }
  end
  return { status = "alive" }
end

return Down
