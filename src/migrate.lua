-- Hot reload state migration (audit B #8). A live state table made by an
-- earlier copy of a module outlives the reload; before the new copy uses it,
-- every field of the new module's fresh state (its `new()`) that the old one
-- lacks gets its default. A field the old state has is kept (counters, live
-- ids); a nested table present on both sides is filled the same way.

local Migrate = {}

-- Fills state from defaults in place. Returns the number of fields added.
function Migrate.fill(state, defaults, depth)
  if type(state) ~= "table" or type(defaults) ~= "table" then return 0 end
  depth = depth or 3
  local added = 0
  for key, value in pairs(defaults) do
    local current = state[key]
    if current == nil then
      state[key] = value
      added = added + 1
    elseif depth > 1 and type(value) == "table" and type(current) == "table" and getmetatable(current) == nil then
      added = added + Migrate.fill(current, value, depth - 1)
    end
  end
  return added
end

return Migrate
