-- Test package (D029): pre-states and probes for the per-seat retail input
-- blocks (hack/seat_block.lua, combat-risk M1/R2, P7).
--   seatblock status
--   seatblock <seat> add|remove <Name>
--       the retail pickup pair in the seat's context: AddInputBlock({ Name })
--       + FreezePlayerUnit(Name), and RemoveInputBlock + UnfreezePlayerUnit
--       (the opening and closing of retail ZeusManaPickup, PowersLogic.lua:1972)
--   seatblock all add|remove <Name>
--       the same inside a class C all-seats entry
--   seatblock engine add|remove input|move|control <Name>
--       the engine primitive itself, past every hook (the native-layer probe:
--       does an engine-wide AddInputBlock / ToggleMove / ToggleControl reach
--       the native guest sampler?): AddInputBlock({ Name }), ToggleMove,
--       ToggleControl({ Names = { Name } })
--   seatblock clear [seat]   drop the records (never the engine)
local Session = import("protocol/session.lua")
local SeatContext = import("hack/seat_context.lua")
local Hooks = import("hack/hooks.lua")

local Probe = { methods = {} }
local Game = Probe.methods

local function request(words)
  local req = words[#words] and words[#words]:match("^req=([%w_%-]+)$")
  local out = {}
  for i = 1, req and #words - 1 or #words do out[i] = words[i] end
  return out, req and (" req=" .. req) or ""
end

local function retailPair(g, adding, name)
  if adding then
    g.AddInputBlock({ Name = name })
    g.FreezePlayerUnit(name)
  else
    g.RemoveInputBlock({ Name = name })
    g.UnfreezePlayerUnit(name)
  end
end

function Game:TestSeatBlock(target, op, name)
  local g = rom.game
  local adding = op == "add"
  if target == "all" then
    self:SeatBlockNamedEntry("entry", retailPair, g, adding, name)
    return "all"
  end
  local seat = tonumber(target)
  local hero, run = self:SeatHero(seat), g.CurrentRun
  if type(hero) ~= "table" or type(run) ~= "table" then return nil, "seat " .. tostring(target) .. " has no hero" end
  SeatContext.scoped(self:SeatContext(), run, hero, retailPair, g, adding, name)
  return "seat" .. seat
end

function Game:TestEngineBlock(op, kind, name)
  local g = rom.game
  local enabled = op ~= "add"
  if kind == "input" then
    local fn = Hooks.original(self:Hooks(), g, enabled and "RemoveInputBlock" or "AddInputBlock")
      or g[enabled and "RemoveInputBlock" or "AddInputBlock"]
    fn({ Name = name })
  elseif kind == "move" then
    g.ToggleMove({ Enabled = enabled })
  else
    g.ToggleControl({ Names = { name }, Enabled = enabled })
  end
  return ("engine %s %s %s engineInputAllowed=%s"):format(op, kind, name, tostring(self:EngineInputAllowed()))
end

function Probe.seatblock(console, words, handlers)
  local tail
  words, tail = request(words)
  local game = handlers.game
  if not Session.isAuthority(console.session) or not game then return "ERR seatblock requires local authority" .. tail end
  local usage = "ERR usage: seatblock status | <seat>|all add|remove <Name> | engine add|remove input|move|control <Name>"
    .. " | clear [seat]" .. tail
  local function lines() return table.concat(game:SeatBlockLines(), " | ") end
  local head = words[2]
  if head == nil or head == "status" then
    return ("OK seatblock engineInputAllowed=%s %s%s"):format(tostring(game:EngineInputAllowed()), lines(), tail)
  end
  if head == "clear" then
    local st, seat = game:SeatBlockState(), tonumber(words[3] or "")
    if seat then st.seats[seat] = nil else st.seats, st.all = {}, {} end
    return "OK seatblock cleared " .. lines() .. tail
  end
  if head == "engine" then
    local op, kind, name = words[3], words[4], words[5]
    if #words ~= 5 or (op ~= "add" and op ~= "remove") or (kind ~= "input" and kind ~= "move" and kind ~= "control")
      or not name:match("^[%w_]+$") then return usage end
    local ok, result = pcall(game.TestEngineBlock, game, op, kind, name)
    if not ok then return "ERR seatblock " .. tostring(result):gsub("%s", "_") .. tail end
    return "OK seatblock " .. result .. tail
  end
  local op, name = words[3], words[4]
  if #words ~= 4 or (head ~= "all" and not tonumber(head)) or (op ~= "add" and op ~= "remove")
    or not name:match("^[%w_]+$") then return usage end
  local ok, who, why = pcall(game.TestSeatBlock, game, head, op, name)
  if not ok or not who then return "ERR seatblock " .. tostring(why or who):gsub("%s", "_") .. tail end
  return ("OK seatblock %s %s %s engineInputAllowed=%s %s%s"):format(who, op, name, tostring(game:EngineInputAllowed()),
    lines(), tail)
end

return Probe
