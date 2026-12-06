-- tools/trace/trace.lua info reads the trace file format of docs/view-protocol.md.
--   texlua tests/trace_info.lua <scratch dir>
local scratch = assert(arg[1], "usage: texlua tests/trace_info.lua <scratch dir>")
package.path = "src/?.lua;" .. package.path
function import(path) return require((path:gsub("%.lua$", ""):gsub("/", "."))) end
local BinWire = import("protocol/bin_wire.lua")
local Codec = import("protocol/codec.lua")
local Messages = import("protocol/messages.lua")

local function u32(n)
  return string.char(math.floor(n / 16777216) % 256, math.floor(n / 65536) % 256, math.floor(n / 256) % 256, n % 256)
end

local function room(exits) return { name = "F_Combat01", inst = 3, exits = exits, combat = not exits } end
local hud = { { hp = 30, mhp = 30, mp = 50, mmp = 50 }, false }
local function snap(tick, exits, extra)
  local ents = {
    { k = "3:1", id = 40, c = "hero", n = "_PlayerUnit", s = 1, x = 0, y = 0 },
    { k = "3:3", id = 557401, c = "obj", n = "FieldsExitDoor", sub = "door", st = exits and "unlocked" or "locked" },
  }
  for _, e in ipairs(extra or {}) do ents[#ents + 1] = e end
  return Messages.snap2(tick, tick / 20, room(exits), { 0, 0 }, ents, hud)
end
local messages = {
  { t = "welcome", protocol = 1, watch = true, bin = BinWire.VERSION },
  snap(10, false, { { k = "3:2", id = 50, c = "unit", n = "Brawler", hp = 255, mhp = 255 } }),
  Messages.ev2(11, {
    { k = "anim", e = "3:2", clip = "Enemy_Brawler_MeleePreAttack" },
    { k = "anim", e = "3:2", clip = "Enemy_Brawler_MeleePreAttack" },
    { k = "fx", e = "3:2", op = "create", name = "EnemyDeathFxIris" },
    { k = "proj", p = "3:p1", n = "BrawlerMelee", o = "3:2" },
    { k = "pend", p = "3:p1" },
  }),
  snap(12, true, { { k = "3:4", id = 600, c = "obj", n = "ApolloUpgrade", sub = "loot", st = "present" } }),
}
local enc = BinWire.newEncoder()
local path = scratch .. "/sample.h2tt"
local file = assert(io.open(path, "wb"))
file:write("H2T-TRACE 2 2 10 2\n")
for index, msg in ipairs(messages) do
  local body
  if msg.t == "snap2" then
    body = BinWire.encodeSnap(enc, msg)
  elseif msg.t == "ev2" then
    body = BinWire.encodeEv2(enc, msg)
  else
    body = Codec.encode(msg)
  end
  file:write(u32(index * 50), u32(#body), body)
end
file:close()

local lines = {}
local realPrint = print
print = function(line) lines[#lines + 1] = line end
arg = { [0] = "tools/trace/trace.lua", "info", path }
dofile("tools/trace/trace.lua")
print = realPrint
local text = table.concat(lines, "\n")
local function expect(pattern)
  if not text:find(pattern) then error("missing " .. pattern .. " in:\n" .. text) end
end
expect("header version=2 seat=2 startTick=10 maxPlayers=2")
expect("frames=4 durationMs=200 ticks=10%.%.12 invalid=0")
expect("messages ev2=1 snap2=2 welcome=1")
expect("entities hero=1 unit=1 obj=2 proj=0")
expect("door 3:3 id=557401 states=locked@10,unlocked@12")
expect("loot 3:4 id=600 n=ApolloUpgrade firstTick=12")
expect("events anim=2 fx=1 proj=1 pend=1 dmg=0 ui=0")
expect("anim unit:Brawler Enemy_Brawler_MeleePreAttackx2")
expect("fxname unit:Brawler create:EnemyDeathFxIrisx1")
realPrint("trace_info: ok")
