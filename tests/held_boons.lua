local function tmpname() -- Windows tmpname() yields an unwritable "\name" in the drive root.
  local name = os.tmpname()
  if name:match("^[\\/][^\\/]*$") then name = (os.getenv("TEMP") or os.getenv("TMP") or ".") .. name end
  return name
end
-- State after an offline guest acquired a replacement room Unit. No grant or input callbacks.
package.path = "src/?.lua;" .. package.path
function import(path) return require((path:gsub("%.lua$", ""):gsub("/", "."))) end
local Session, Game = import("protocol/session.lua"), import("hack/game.lua")
local Menu = import("hack/menu.lua")
local weapon, special = "PoseidonWeaponBoon", "PoseidonSpecialBoon"
local hero = { ObjectId=40000, Health=20, MaxHealth=30, Traits={} }
local guest = { ObjectId=900, Health=24, MaxHealth=30, Traits={
  [1]={ Name=weapon, Rarity="Rare", StackNum=2 }, [3]={ Name=special, Rarity="Common" }, [4]={ Name="Other" },
} }
local room = { Name="F_Combat01" }
local binding = { id=900, actor=guest, load=8 }
rom = { game={ CurrentRun={ CurrentRoom=room, Hero=hero }, SessionState={ MapLoads=8 },
  SessionMapState={ DeferredObstacleInitializationFinished=true },
  GetName=function() return "_PlayerUnit" end, IsAlive=function() return true end,
  GetLocation=function() return { X=10, Y=20 } end },
  data={ h2t_guest_capacity=true, h2t_guest_actor=function(seat) assert(seat == 3); return binding end } }
-- heldBoons lists traits offered by a GodLoot pool (stock LootData_<God>.lua).
rom.game.LootData = { PoseidonUpgrade={ GodLoot=true, PriorityUpgrades={ weapon, special } } }
local session = Session.new("serve")
for seat, name in ipairs({ "Host", "Pending", "Guest" }) do Session.join(session, name, seat) end
Session.release(session, 3)
local game = Game.new(session)
game:OnMap(room.Name)
game.guestInputs = { [2]={ id=899, load=7, publication=10, reason="retiring" },
  [3]={ session=session, slot=session.slots[3], room=room, hero=hero, load=8,
  publication=13, id=900, actor=guest, reason="offline" } }
-- Held boons are read from the bound seat hero table itself (D047 P2: the
-- run's seat hero keeps its traits; there is no separate holdings record).
local actors = game:ReadActors()
assert(#actors.heroes == 2 and not actors.room.rewards)
local host, remote = table.unpack(actors.heroes)
assert(host.playerId == 1 and #host.heldBoons == 0)
assert(remote.playerId == 3 and remote.id == 900 and remote.connected == false and #remote.heldBoons == 2)
local a, b = table.unpack(remote.heldBoons)
assert(a.name == special and a.rarity == "Common" and a.stacks == 1)
assert(b.name == weapon and b.rarity == "Rare" and b.stacks == 2)

local control = Menu.new(session)
control.statusPath = arg[1] and (arg[1] .. "/polling.txt") or tmpname()
Menu.publish(control, game, "polling")
assert(control.statusWrites == 1 and (control.statusSkipped or 0) == 0, "initial status.txt write")
assert(Menu.publish(control, game, "polling") == false and control.statusWrites == 1 and control.statusSkipped == 1,
  "unchanged status.txt write skipped")
assert(Menu.publish(control, game, "polling", true) == true and control.statusWrites == 2 and control.statusSkipped == 1,
  "forced flush writes immediately")
assert(Menu.publish(control, game, "changed") == true and control.statusWrites == 3,
  "changed content flushes immediately")
assert(Menu.publish(control, game, "polling") == true and control.statusWrites == 4,
  "restored content flushes immediately")
local report = assert(io.open(control.statusPath, "rb"))
local polling = report:read("*a")
report:close()
assert(polling:find("unbound seat=2", 1, true))
if not arg[1] then os.remove(control.statusPath) end
for _, status in ipairs({ polling }) do
  assert(status:find("seat=3 connected=false heldBoons=" .. special .. ":Common:1," .. weapon .. ":Rare:2", 1, true))
  assert(status:find("seat=1 connected=true heldBoons=none", 1, true) and not status:find("claim reward=", 1, true))
end
binding.load = 7
assert(#game:ReadHeroes() == 1) -- old World, recycled numeric ID and a retained run inventory
print("held-boons: bound offline seat 3 Common x1 / Rare x2; host empty; stale binding excluded")
