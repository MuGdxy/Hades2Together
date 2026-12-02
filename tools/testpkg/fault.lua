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

-- Console: fault scripterror [req=<id>]
function Fault.fault(console, words, handlers)
  local req = words[#words] and words[#words]:match("^req=([%w_%-]+)$")
  local tail = req and (" req=" .. req) or ""
  if not (words[2] == "scripterror" and #words == (req and 3 or 2)) then return "ERR usage: fault scripterror" .. tail end
  local ok, why = Fault.scheduleScriptError(rom.game)
  if not ok then return "ERR fault " .. tostring(why) .. tail end
  return "OK fault scripterror scheduled" .. tail
end

return Fault
