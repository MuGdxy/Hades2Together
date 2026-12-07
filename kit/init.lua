-- Centralized test kit entry (D029). Test harnesses stage kit/*.lua into the
-- plugin as kit/*.lua and set config.testPackage = true; src/reload.lua then
-- imports this module with every candidate and calls install on the candidate's
-- modules (a hot reload installs it again on the fresh copies). The release mod
-- (thunderstore.toml copies only src/) has no kit/ directory and never sets
-- config.testPackage.
--
-- Centralized test-only modules in kit/:
--   kit/enemy.lua      enemy list | lock | unlock | spawn (monster lock & combat target kit)
--   kit/teleport.lua   teleport <seat> <x>,<y> | near <object> [dist]
--   kit/own_input.lua  per-seat own-input-<seat>.txt / shared own-input.txt CLI script driver
--   kit/authority.lua  env kill-all|keep-one|cage|wheel, enter, weapon, trait, wallet set, etc.
--   kit/npc.lua        npc queue|spawn|bring|list|play, mainline (dialogue pre-states)
--   kit/bossmp.lua     aggro force, effect, bossmp status|where|heroteam|notify|damage
--   kit/seatnav.lua    seatnav overlap|gather|spawnoverlap|stage-gather|status|actions|invariant
--   kit/seat_block.lua seatblock (per-seat retail input blocks, P7)
--   kit/fault.lua      fault scripterror (shotiso probe)
--   kit/pres_demo.lua  presdemo (D099 presentation mirror probe)
--   kit/serialtrace.lua serialtrace on|off|status|dump|fault (D076 runtime trace)

local Authority = import("kit/authority.lua")
local Enemy = import("kit/enemy.lua")
local OwnInput = import("kit/own_input.lua")
local Npc = import("kit/npc.lua")
local Console = import("dev/console.lua")
local Session = import("protocol/session.lua")
local Teleport = import("kit/teleport.lua")
local SeatBlockProbe = import("kit/seat_block.lua")
local Fault = import("kit/fault.lua")
local Bossmp = import("kit/bossmp.lua")
local SerialTrace = import("kit/serialtrace.lua")
local PresDemo = import("kit/pres_demo.lua")
local SeatNavCmd = import("kit/seatnav.lua")
local Legible = import("kit/legible_actions.lua")
local CanonicalInvariant = import("kit/canonical_invariant.lua")

local Kit = {
  LEGIBLE_ACTIONS = Legible.REGISTRY,
  CANONICAL_INVARIANT = CanonicalInvariant,
}

-- candidate: the reload candidate (Game, Menu, Session, and Play on a play client).
function Kit.install(candidate)
  local Game = candidate.Game
  for name, method in pairs(Teleport.methods) do Game[name] = method end
  for name, method in pairs(Enemy.methods) do Game[name] = method end
  for name, method in pairs(Authority.methods) do Game[name] = method end
  for name, method in pairs(Npc.methods) do Game[name] = method end
  for name, method in pairs(SeatBlockProbe.methods) do Game[name] = method end
  for name, method in pairs(Bossmp.methods) do Game[name] = method end
  for name, method in pairs(SerialTrace.methods) do Game[name] = method end
  Bossmp.wrapAggro(Game)
  -- Maintain locked enemy pins and queued enter requests before each Game:Step.
  local step = Game.Step
  function Game:Step(...)
    if self.session and Session.isAuthority(self.session) then
      pcall(self.UpdateLockedEnemies, self)
      local ok, err = pcall(self.UpdateEnter, self, os.clock())
      if not ok then self.enterResult = "failed " .. tostring(err):gsub("%c", " ") end
    end
    return step(self, ...)
  end
  Console.extend("env", Authority.env)
  Console.extend("enemy", Enemy.enemy)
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

return Kit
