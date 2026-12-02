-- Test-only fault injection (shotiso, D040): `fault scripterror` makes the
-- stock thread scheduler raise one script error, the pre-state of the
-- screenshot guard (src/hack/shot_guard.lua). The stock `thread`
-- (Main.lua:413) resumes the function at once; it waits, so the error comes
-- from a later resume by the engine's own thread update: Main.lua:169
-- `assert(status, info)` in `resume`, the same path as the script errors
-- that used to leave screenshots in the real Saved Games. Nothing of ours is
-- on that stack, so no pcall of this mod catches it.
--
-- After the error the engine runs its bug report (App::ReportBug) and the
-- loader stops the game thread with its fatal error box: the instance must
-- be restarted (trio run does that in its end health check).
local Fault = {}

Fault.MESSAGE = "H2T test fault (shotiso): stock script error"

-- g: the game globals (rom.game). Returns true once scheduled.
function Fault.scheduleScriptError(g, seconds)
  if type(g.thread) ~= "function" or type(g.wait) ~= "function" then return false, "no stock thread/wait" end
  g.thread(function()
    g.wait(seconds or 0.2)
    error(Fault.MESSAGE)
  end)
  return true
end

-- flaky (D079): `fault stall <seconds>` blocks this instance's game thread for
-- that long (a busy loop on the wall clock, os.time: whole seconds), the way a
-- loaded machine or a long map load stalls the authority. Nothing else runs
-- meanwhile: no server step, no scheduler thread. Capped at 20 s.
Fault.STALL_MAX = 20
function Fault.stall(seconds, clock)
  clock = clock or os.time
  local started = clock()
  local spins = 0
  while clock() - started < seconds do spins = spins + 1 end
  return clock() - started, spins
end

-- Console: fault scripterror [req=<id>] | fault stall <seconds> [req=<id>]
function Fault.fault(console, words, handlers)
  local req = words[#words] and words[#words]:match("^req=([%w_%-]+)$")
  local tail = req and (" req=" .. req) or ""
  if words[2] == "stall" and #words == (req and 4 or 3) then
    local seconds = tonumber(words[3])
    if not seconds or seconds <= 0 or seconds > Fault.STALL_MAX then return "ERR usage: fault stall <1-" .. Fault.STALL_MAX .. ">" .. tail end
    local stalled = Fault.stall(seconds)
    return ("OK fault stall seconds=%d at=%d"):format(stalled, os.time()) .. tail
  end
  if not (words[2] == "scripterror" and #words == (req and 3 or 2)) then return "ERR usage: fault scripterror | fault stall <seconds>" .. tail end
  local ok, why = Fault.scheduleScriptError(rom.game)
  if not ok then return "ERR fault " .. tostring(why) .. tail end
  return "OK fault scripterror scheduled" .. tail
end

return Fault
