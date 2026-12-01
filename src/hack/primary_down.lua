-- Keep stock CurrentRun.Hero attached for encounters, rewards, and exit
-- presentations. IsDead and HandlingDeath belong to the original death loop.
local HubRoom = import("hack/hub_room.lua")
local Session = import("protocol/session.lua")
local Guest = import("hack/guest_input.lua")
local SeatContext = import("hack/seat_context.lua")
local Down = {}

-- The primary hero table, also inside a task running for a guest seat (seat
-- context, D047): there CurrentRun.Hero is that seat's hero.
local function primaryHero(game, stock)
  if type(game.PrimaryHero) == "function" then return game:PrimaryHero() end
  return stock.CurrentRun and stock.CurrentRun.Hero
end

function Down.active(game, stock, hero)
  local down, run = game.primaryDown, stock.CurrentRun
  if down and down.session == game.session and down.run == run and primaryHero(game, stock) == down.hero
    and (hero == nil or hero == down.hero) and not down.hero.IsDead
    and not (stock.SessionMapState and stock.SessionMapState.HandlingDeath)
    and not stock.CurrentHubRoom then
    return down
  end
end

local function world(game, stock)
  if not game.session or not Session.isAuthority(game.session) or stock.CurrentHubRoom then return end
  local _, room, hero, generation = game:InputOwner()
  local load = room and not HubRoom.isMap(stock, room.Name) and game:LoadedRoom(room)
  if load and hero and not hero.IsDead and not load.mapState.HandlingDeath
    and stock.IdExists({ Id = hero.ObjectId }) then
    return load, hero, generation
  end
end

local function survivor(game, stock, seat, connected)
  local slot = game.session.slots[seat]
  local state = slot and Guest.states(game)[seat]
  if not state or state.session ~= game.session or state.slot ~= slot then return end
  if connected and (not slot.connected or not state.ready
    or state.connectionGeneration ~= (slot.connectionGeneration or 1)) then return end
  local actor = game:BoundGuestUnit(seat)
  if actor and not actor.IsDead and type(actor.Health) == "number" and actor.Health > 0
    and stock.IsAlive({ Id = actor.ObjectId }) == true then
    return actor, slot
  end
end

local function anySurvivor(game, stock, connected)
  for _, seat in ipairs(Guest.seats(game.hostSeat, game.session.slots)) do
    local actor = survivor(game, stock, seat, connected)
    if actor then return actor end
  end
end

local function begin(game, stock, load, hero, args)
  game.primaryDown = { session = game.session, run = stock.CurrentRun, hero = hero,
    room = load.room, generation = load.generation, mapState = load.mapState, lethal = args }
  hero.Health = 0
  if stock.FrameState then stock.FrameState.RequestUpdateHealthUI = true end
  if stock.Stop then stock.Stop({ Id = hero.ObjectId, StopRotation = true }) end
end

function Down.kill(game, stock, original, victim, args, ...)
  local run = stock.CurrentRun
  -- A guest seat hero killed in its own context: retail Kill would take it for
  -- "the hero" and run the death loop (KillHero). A guest seat goes down as it
  -- does without the seat context: retail Kill with the primary as
  -- CurrentRun.Hero (the unit dies; D026 brings the seat back with 1 HP in
  -- the next room, hack/guest_transition.lua).
  local primary = primaryHero(game, stock)
  if run and victim and primary and victim ~= primary and victim == run.Hero then
    return SeatContext.scoped(game:SeatContext(), run, primary, Down.kill, game, stock, original, victim, args, ...)
  end
  local ordinary = args and args.Killed == true and not args.IgnoreLastStand
    and not (stock.SessionMapState and stock.SessionMapState.CauseOfDeathOverride)
  if ordinary and run and victim and victim == run.Hero and victim.Health == 0 then
    if Down.active(game, stock, victim) then return end
    local load, hero = world(game, stock)
    if load and victim == hero and not run.Cleared and not run.PlayedTrueEnding and not run.IsDreamRun
      and anySurvivor(game, stock) then
      begin(game, stock, load, hero, args)
      return
    end
  end
  return original(victim, args, ...)
end

function Down.killHero(game, stock, original, victim, ...)
  if stock.CurrentRun and victim == primaryHero(game, stock) then
    game.primaryDown = nil
  end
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

function Down.target(game, stock, original, enemy, ...)
  local id = original(enemy, ...)
  local down = Down.active(game, stock)
  if down and id == down.hero.ObjectId and enemy and stock.ActiveEnemies
    and stock.ActiveEnemies[enemy.ObjectId] == enemy then
    local candidates = {}
    for _, seat in ipairs(Guest.seats(game.hostSeat, game.session.slots)) do
      local actor = survivor(game, stock, seat)
      if actor then candidates[#candidates + 1] = actor.ObjectId end
    end
    if #candidates > 0 then
      local closest = stock.GetClosest({ Id = enemy.ObjectId, DestinationIds = candidates })
      if closest and closest > 0 then return closest end
    end
  end
  return id
end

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
  local down = Down.active(game, stock)
  local setup = down and down.setup
  local load = setup and game:LoadedRoom(setup.room)
  if not load or load.mapState ~= setup.mapState or load.generation ~= setup.generation
    or down.hero.ObjectId ~= setup.id then return end

  if setup.room ~= down.room and down.room.Leaving then
    game.primaryDown = nil
    down.hero.Health = 1
    if stock.FrameState then stock.FrameState.RequestUpdateHealthUI = true end
  elseif setup.room == down.room then
    down.mapState, down.generation = setup.mapState, setup.generation
    down.hero.Health = 0
  end
  down.setup = nil
end

function Down.update(game, stock)
  local down = Down.active(game, stock)
  if not down then
    game.primaryDown = nil
    return
  end
  local load, hero = world(game, stock)
  if not load or load.room ~= down.room or load.mapState ~= down.mapState then return end
  hero.Health = 0
  if not down.wipeQueued and not anySurvivor(game, stock) then
    down.wipeQueued = true
    stock.thread(function()
      if Down.active(game, stock) ~= down then return end
      if world(game, stock) ~= load or anySurvivor(game, stock) then
        down.wipeQueued = nil
        return
      end
      -- Bypass the down interception once. Stock Kill still owns effects,
      -- trajectory into KillHero, and the ordinary return presentation.
      game.primaryDownHooks.Kill(hero, down.lethal)
    end)
  end
end

return Down
