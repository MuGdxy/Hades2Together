-- Test package entry (D029). tools/dual/plugin.ps1 copies tools/testpkg/*.lua
-- into the staged plugin as test/*.lua and sets config.testPackage = true;
-- src/reload.lua then imports this module with every candidate and calls
-- install on the candidate's modules (a hot reload installs it again on the
-- fresh copies). The release mod (thunderstore.toml copies only src/) has no
-- test/ directory and never sets config.testPackage.
--
-- What it adds (the CLI and the control page keep their commands, D037):
--   authority: Game:KillAll / KillAllReceipt, Game:Enter / CheckEnter and the
--              console commands env kill-all and enter [map] (test/authority.lua);
--              npc queue|spawn|bring|list (test/npc.lua, dialogue pre-states);
--   guest:     the own-input.txt CLI script for the own seat (test/own_input.lua).
--   shared:    teleport <seat> <x>,<y> | near <object> [dist] (test/teleport.lua).
--   authority: seatblock ... (test/seat_block.lua, per-seat retail input blocks, P7).
--   authority: fault scripterror (test/fault.lua, one stock script error, shotiso).
--   authority: aggro force, effect, bossmp status|heroteam|notify (test/bossmp.lua,
--              world events on every seat, D081).
--   authority: serialtrace on|off|status|dump|fault (test/serialtrace.lua, the
--              runtime execution trace of tools/research/serialcheck.py, D076).

local Authority = import("test/authority.lua")
local OwnInput = import("test/own_input.lua")
local Npc = import("test/npc.lua")
local Console = import("dev/console.lua")
local Session = import("protocol/session.lua")
local Teleport = import("test/teleport.lua")
local SeatBlockProbe = import("test/seat_block.lua")
local Fault = import("test/fault.lua")
local Bossmp = import("test/bossmp.lua")
local SerialTrace = import("test/serialtrace.lua")
local PresDemo = import("test/pres_demo.lua")
local SeatNavCmd = import("test/seatnav.lua")
local Legible = import("test/legible_actions.lua")
local CanonicalInvariant = import("test/canonical_invariant.lua")

local TestPackage = {
  LEGIBLE_ACTIONS = Legible.REGISTRY,
  CANONICAL_INVARIANT = CanonicalInvariant,
}

-- candidate: the reload candidate (Game, Menu, Session, and Play on a play client).
function TestPackage.install(candidate)
  local Game = candidate.Game
  for name, method in pairs(Teleport.methods) do Game[name] = method end
  for name, method in pairs(Authority.methods) do Game[name] = method end
  for name, method in pairs(Npc.methods) do Game[name] = method end
  for name, method in pairs(SeatBlockProbe.methods) do Game[name] = method end
  for name, method in pairs(Bossmp.methods) do Game[name] = method end
  for name, method in pairs(SerialTrace.methods) do Game[name] = method end
  Bossmp.wrapAggro(Game)
  -- A queued enter runs before each step, as the control pump did before D029.
  local step = Game.Step
  function Game:Step(...)
    if self.session and Session.isAuthority(self.session) then
      local ok, err = pcall(self.UpdateEnter, self, os.clock())
      if not ok then self.enterResult = "failed " .. tostring(err):gsub("%c", " ") end
    end
    return step(self, ...)
  end
  Game.SubmitLocalPad = OwnInput.submitLocalPad
  Console.extend("env", Authority.env)
  Console.extend("teleport", Teleport.teleport)
  Console.extend("enter", Authority.enter)
  Console.extend("weapon", Authority.weapon)
  Console.extend("trait", Authority.trait)
  Console.extend("wallet", Authority.wallet)
  Console.extend("perseat", Authority.perseat)
  Console.extend("npc", Npc.npc)
  Console.extend("mainline", Npc.mainline)
  Console.extend("burn", Authority.burn)
  Console.extend("mana", Authority.mana)
  Console.extend("rerolls", Authority.rerolls)
  Console.extend("seatfield", Authority.seatfield)
  Console.extend("seatblock", SeatBlockProbe.seatblock)
  Console.extend("fault", Fault.fault)
  Console.extend("story", Authority.story)
  Console.extend("runclear", Authority.runclear)
  Console.extend("effect", Bossmp.effect)
  Console.extend("bossmp", Bossmp.bossmp)
  Console.extend("serialtrace", SerialTrace.console)
  Console.extend("presdemo", PresDemo.cmd)
  Console.extend("seatnav", SeatNavCmd.cmd)
  -- A guest: the gate state (its hook registry) for the guest trace, captured
  -- each frame (Gate.watchFollow runs every frame with it, client/guest.lua).
  local Gate = candidate.Gate
  if Gate and type(Gate.watchFollow) == "function" and not Gate.serialTraceWrapped then
    local watch = Gate.watchFollow
    Gate.watchFollow = function(state, ...)
      SerialTrace.captureGate(state)
      return watch(state, ...)
    end
    Gate.serialTraceWrapped = true
  end
  if candidate.Play then candidate.Play.scriptSample = OwnInput.playSample end
  return true
end

return TestPackage
