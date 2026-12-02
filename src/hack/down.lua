-- A seat down in a combat room (D026), kept per seat (D049: no seat is
-- special). The full symmetric down rule (hostdown=transfer, the night ends
-- only when every seat is down, the downed seat's unit while its player is
-- offline) is the `down` task; this module holds the structure and the two
-- engine facts it rests on:
--
--   the retail player unit's hero (the stock seat's) never runs retail
--   KillHero while another seat stands: it is held with Health = 0 and comes
--   back with 1 HP in the next room (its hero table stays CurrentRun's
--   stock hero, so encounters, rewards and exit presentations keep a hero);
--
--   any other seat's unit dies through retail Kill as a plain unit (not
--   "the hero"), and comes back with 1 HP in the next room
--   (hack/guest_transition.lua).
--
-- When no seat stands, the stock hero's retail Kill runs once and owns the
-- death loop. The representative seat (hack/seat_context.lua) skips down
-- seats (D047-2).
local HubRoom = import("hack/hub_room.lua")
local Session = import("protocol/session.lua")
local SeatContext = import("hack/seat_context.lua")
local Down = {}

local function stockHero(game, stock)
  if type(game.StockHero) == "function" then return game:StockHero() end
  return SeatContext.taskHero(stock)
end

-- The down record of `hero` (or of any seat when hero is nil), if it is
-- still the current run's, room's and session's.
function Down.active(game, stock, hero)
  for seat, down in pairs(game.seatDowns or {}) do
    if down.session == game.session and down.run == stock.CurrentRun and down.hero == stockHero(game, stock)
      and (hero == nil or hero == down.hero) and not down.hero.IsDead
      and not (stock.SessionMapState and stock.SessionMapState.HandlingDeath)
      and not stock.CurrentHubRoom then
      return down, seat
    end
  end
end

local function clear(game, seat)
  if game.seatDowns then game.seatDowns[seat] = nil end
end

-- The loaded combat room and the stock hero standing in it.
local function world(game, stock)
  if not game.session or not Session.isAuthority(game.session) or stock.CurrentHubRoom then return end
  local room, hero, generation = game:SeatWorld()
  local load = room and not HubRoom.isMap(stock, room.Name) and game:LoadedRoom(room)
  if load and hero and not hero.IsDead and not load.mapState.HandlingDeath
    and stock.IdExists({ Id = hero.ObjectId }) then
    return load, hero, generation
  end
end

-- A seat other than `except` whose hero stands in this room. connected:
-- only seats whose player is online.
local function standing(game, stock, seat, connected)
  local slot = game.session.slots[seat]
  if not slot or (connected and not Session.slotOnline(slot)) then return end
  local hero = game:SeatHero(seat)
  if hero and not hero.IsDead and type(hero.Health) == "number" and hero.Health > 0
    and not Down.active(game, stock, hero) and stock.IsAlive({ Id = hero.ObjectId }) == true then
    return hero, slot
  end
end

local function anyStanding(game, stock, except, connected)
  local seats = {}
  for seat in pairs(game.session.slots) do seats[#seats + 1] = seat end
  table.sort(seats)
  for _, seat in ipairs(seats) do
    if seat ~= except then
      local hero = standing(game, stock, seat, connected)
      if hero then return hero, seat end
    end
  end
end

local function begin(game, stock, seat, load, hero, args)
  game.seatDowns = game.seatDowns or {}
  game.seatDowns[seat] = { session = game.session, run = stock.CurrentRun, hero = hero, seat = seat,
    room = load.room, generation = load.generation, mapState = load.mapState, lethal = args }
  hero.Health = 0
  if stock.FrameState then stock.FrameState.RequestUpdateHealthUI = true end
  if stock.Stop then stock.Stop({ Id = hero.ObjectId, StopRotation = true }) end
end

function Down.kill(game, stock, original, victim, args, ...)
  local run = stock.CurrentRun
  local hero = stockHero(game, stock)
  -- Another seat's hero killed in its own context: retail Kill would take it
  -- for "the hero" and run the death loop (KillHero). It dies as a plain unit:
  -- retail Kill with the stock hero as CurrentRun.Hero (D026 brings the seat
  -- back with 1 HP in the next room, hack/guest_transition.lua).
  if run and victim and hero and victim ~= hero and victim == SeatContext.taskHero(stock) then
    return SeatContext.scoped(game:SeatContext(), run, hero, Down.kill, game, stock, original, victim, args, ...)
  end
  local ordinary = args and args.Killed == true and not args.IgnoreLastStand
    and not (stock.SessionMapState and stock.SessionMapState.CauseOfDeathOverride)
  if ordinary and run and victim and victim == hero and victim.Health == 0 then
    if Down.active(game, stock, victim) then return end
    local load, standingHero = world(game, stock)
    local seat = game:SeatOfHero(victim)
    if load and seat and victim == standingHero and not run.Cleared and not run.PlayedTrueEnding and not run.IsDreamRun
      and anyStanding(game, stock, seat) then
      begin(game, stock, seat, load, victim, args)
      return
    end
  end
  return original(victim, args, ...)
end

function Down.killHero(game, stock, original, victim, ...)
  local _, seat = Down.active(game, stock, victim)
  if seat then clear(game, seat) end
  return original(victim, ...)
end

function Down.health(game, stock, original, victim, ...)
  if victim and Down.active(game, stock, victim) then return end
  return original(victim, ...)
end

function Down.damage(game, stock, original, victim, args, ...)
  if args and (args.IgnoreLastStand or (stock.SessionMapState and stock.SessionMapState.CauseOfDeathOverride)) then
    return original(victim, args, ...)
  end
  return Down.health(game, stock, original, victim, args, ...)
end

-- An enemy aimed at a down seat's hero turns to the closest standing seat.
-- (Choosing targets among seats is P5; this only keeps enemies off a body.)
function Down.target(game, stock, original, enemy, ...)
  local id = original(enemy, ...)
  for seat, down in pairs(game.seatDowns or {}) do
    if Down.active(game, stock, down.hero) and id == down.hero.ObjectId and enemy and stock.ActiveEnemies
      and stock.ActiveEnemies[enemy.ObjectId] == enemy then
      local candidates = {}
      for other in pairs(game.session.slots) do
        local hero = other ~= seat and standing(game, stock, other)
        if hero then candidates[#candidates + 1] = hero.ObjectId end
      end
      if #candidates > 0 then
        local closest = stock.GetClosest({ Id = enemy.ObjectId, DestinationIds = candidates })
        if closest and closest > 0 then return closest end
      end
    end
  end
  return id
end

-- Retail SetupHeroObject in a new room for a held-down hero: confirm the room.
function Down.heroSetup(game, stock, room)
  local down = Down.active(game, stock)
  local map = stock.SessionMapState
  local generation = stock.SessionState and stock.SessionState.MapLoads
  if not down or not room or room ~= down.run.CurrentRoom or HubRoom.isMap(stock, room.Name)
    or not map or map.DeferredObstacleInitializationFinished ~= true or map == down.mapState
    or not generation or generation <= down.generation or not down.hero.ObjectId
    or not stock.IdExists({ Id = down.hero.ObjectId }) then return end

  down.setup = { room = room, mapState = map, generation = generation, id = down.hero.ObjectId }
  Down.confirm(game, stock)
end

function Down.confirm(game, stock)
  local down, seat = Down.active(game, stock)
  local setup = down and down.setup
  local load = setup and game:LoadedRoom(setup.room)
  if not load or load.mapState ~= setup.mapState or load.generation ~= setup.generation
    or down.hero.ObjectId ~= setup.id then return end

  if setup.room ~= down.room and down.room.Leaving then
    clear(game, seat)
    down.hero.Health = 1
    if stock.FrameState then stock.FrameState.RequestUpdateHealthUI = true end
  elseif setup.room == down.room then
    down.mapState, down.generation = setup.mapState, setup.generation
    down.hero.Health = 0
  end
  down.setup = nil
end

function Down.update(game, stock)
  local down, seat = Down.active(game, stock)
  if not down then
    game.seatDowns = nil
    return
  end
  local load, hero = world(game, stock)
  if not load or load.room ~= down.room or load.mapState ~= down.mapState then return end
  hero.Health = 0
  if not down.wipeQueued and not anyStanding(game, stock, seat) then
    down.wipeQueued = true
    stock.thread(function()
      if Down.active(game, stock) ~= down then return end
      if world(game, stock) ~= load or anyStanding(game, stock, seat) then
        down.wipeQueued = nil
        return
      end
      -- Bypass the down hook once: retail Kill under every hook owns
      -- effects, trajectory into KillHero and the return presentation.
      game:RetailKill(hero, down.lethal)
    end)
  end
end

return Down
