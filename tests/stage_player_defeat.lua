-- Run with texlua tests/stage_player_defeat.lua from the repository root.
package.path = "./src/?.lua;" .. package.path
import = function(path) return require((path:gsub("%.lua$", ""):gsub("/", "."))) end
local Session = import("protocol/session.lua")
local Defeat = dofile("tools/stages/player-defeat.lua")
local session = Session.new("serve")
config = { stageKillPlayer = true, stagePlayerSeats = {} }
local units = {}
for seat = 1, 4 do
  local name = "Player" .. seat
  assert(Session.join(session, name, seat) == seat)
  config.stagePlayerSeats[name] = seat
  units[seat] = { ObjectId = 40000 + seat, Health = 30 }
end
local room = { Name = "F_Boss01" }
local load = { room = room, name = room.Name, generation = 7, mapState = {} }
local run = { CurrentRoom = room, Hero = units[1] }
local pending, called, useLastStand
local phase = "active"
rom = { game = {
  CurrentRun = run, SessionState = { MapLoads = 7 },
  GetConfigOptionValue = function() return false end,
  IsAlive = function() return true end,
  thread = function(fn) pending = fn end,
  Damage = function(target, args)
    assert(args.Victim == target and args.triggeredById == target.ObjectId and args.DamageAmount == target.Health + 1)
    assert(args.PureDamage and not args.IgnoreLastStand)
    called = target
    if useLastStand then
      args.LastStandUsed, target.Health = { Name = "LastStand" }, 12
    else
      args.Killed, target.Health, target.IsDead = true, 0, true
    end
  end,
} }
local game = { session = session, hostSeat = 1,
  ActiveRoom = function() return room end,
  LoadedRoom = function() return load end,
  InputAllowed = function() return true end,
  BindHero = function(_, seat) return units[seat].ObjectId end,
  BoundGuestUnit = function(_, seat) return units[seat] end,
  KillAllReceipt = function() end,
  NightStatus = function() return { phase = phase, generation = 2 } end,
  ReadHeroes = function()
    local heroes = {}
    for seat, unit in ipairs(units) do
      heroes[seat] = { playerId = seat, alive = not unit.IsDead, hp = unit.Health, connected = true }
    end
    return heroes
  end,
}
local function publish()
  local lines = {}
  Defeat.write({ write = function(_, line) lines[#lines + 1] = line end }, game)
  return table.concat(lines)
end
local function submit(serial, seat, generation, actor)
  local request = string.format("%032x", serial)
  return Defeat.submit(game, { "env", "kill-player", request, tostring(generation or load.generation),
    tostring(seat), tostring(actor or units[seat].ObjectId) })
end

assert(not submit(1, 2, 6) and not submit(1, 2, 7, units[3].ObjectId) and not called)
assert(submit(2, 2))
assert(not submit(3, 3))
assert(Session.release(session, 2) and Session.join(session, "Player2", 2))
pending()
assert(not called and publish():find("result=target%-changed"))

assert(submit(4, 2))
pending()
local receipt = publish()
assert(called == units[2] and units[1].Health == 30 and units[3].Health == 30)
assert(receipt:find("result=down") and receipt:find("livingSeats=1/3/4", 1, true))

useLastStand = true
assert(submit(5, 1))
pending()
receipt = publish()
assert(called == units[1] and receipt:find("result=revived") and receipt:find("revival=stock%-last%-stand"))

room = { Name = "F_PostBoss01" }
load = { room = room, name = room.Name, generation = 8, mapState = {} }
run.CurrentRoom, rom.game.SessionState.MapLoads = room, 8
units[2].Health, units[2].IsDead = 1, false
assert(publish():find("revival=room%-handoff") and publish():find("arrival=F_PostBoss01", 1, true))

useLastStand = nil
assert(submit(6, 1))
pending()
phase = "retired"
room = { Name = "Hub_Main" }
load = { room = room, name = room.Name, generation = 9, mapState = {} }
rom.game.CurrentHubRoom, rom.game.SessionState.MapLoads = room, 9
assert(publish():find("arrival=Hub_Main arrivalGeneration=9", 1, true))
assert(not submit(7, 3))
print("Player defeat is scoped to the target, reports stock revival, and observes the real room or hub arrival.")
