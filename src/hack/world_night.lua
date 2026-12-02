-- The stock run table outlives the combat rooms and remains in the hub until
-- EndRun archives it on departure. MapLoads identifies rooms within that run.
local SeatContext = import("hack/seat_context.lua")
local HubRoom = import("hack/hub_room.lua")
local Night = {}

function Night.observe(authority, stock, load)
  local night = authority.worldNight
  local run, map = stock.CurrentRun, stock.SessionMapState
  -- The night ends with the retail death loop (HandlingDeath) or a dead
  -- representative (the run's "the hero", D049).
  local hero = type(authority.Representative) == "function" and authority:Representative() or SeatContext.taskHero(stock)
  local ending = map and map.HandlingDeath or hero and hero.IsDead
  local hub = load and HubRoom.isMap(stock, load.name)
  if night and (run ~= night.run or ending or hub) then
    night.retired = true
  end

  local phase = "transition"
  if hub then
    phase = night and "retired" or "hub"
  elseif load then
    if not night or run ~= night.run then
      night = { run = run, generation = night and night.generation + 1 or 1, retired = ending == true }
      authority.worldNight = night
    end
    if night.retired then
      phase = "retired"
    elseif not load.room.Leaving then
      phase = "active"
    end
  elseif night and run == night.run and night.retired then
    phase = "retired"
  end

  return {
    phase = phase, generation = night and night.generation,
    room = load and load.name, roomGeneration = load and load.generation,
  }
end

return Night
