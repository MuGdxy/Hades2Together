-- Run from a new, disposable profile directory. PowerShell owns publication.
local tools = assert(arg[0]:match("^(.*)[\\/]"), "expected an absolute script path")
package.path = tools .. "/../src/?.lua;" .. package.path
import = function(path) return require((path:gsub("%.lua$", ""):gsub("/", "."))) end

local Journal = import("hack/crossroads_checkpoint.lua")
local Profile = import("hack/crossroads_profile.lua")
local Messages = import("protocol/messages.lua")
local slot, name = tonumber(arg[1]), arg[2]
local frame, reason = Journal.readSlot("source", slot)
assert(frame, reason or "checkpoint slot missing")
local value = frame.value
assert(value.version == 1 and value.primary == 1 and type(value.profile) == "string"
  and #value.profile <= 48 and value.profile:match("^[a-z0-9][a-z0-9_%-]*$")
  and type(value.names) == "table" and #value.names == 4
  and type(value.stock) == "table" and type(value.plots) == "table" and #value.plots > 0
  and type(value.ledgers) == "table", "unsupported private Crossroads checkpoint")
local seen = {}
for _, player in ipairs(value.names) do
  assert(Messages.validHello(Messages.hello(player)) and not player:find("%c") and not seen[player],
    "invalid checkpoint roster")
  seen[player] = true
end
local summary = Profile.committedSummary({ value = value, names = value.names })
assert(not summary:gsub("\n", ""):find("%c"), "invalid checkpoint summary")
local sourceName = value.profile
value.profile = name
assert(Journal.commit(".", frame.generation, Journal.encode(value)))

local function write(path, data)
  local file = assert(io.open(path, "wb"))
  assert(file:write(data))
  assert(file:close())
end
write("roster.txt", table.concat(value.names, "\n") .. "\n")
write("import-summary.txt", summary)
write("import-source.txt", ("%s\n%.0f\n"):format(sourceName, frame.generation))
