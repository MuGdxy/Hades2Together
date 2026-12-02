local Actions = { VERSION = 1 }

-- Protocol V1 assigns bit 0 to the first name, bit 1 to the second, and so on.
local names = { "Attack1", "Attack2", "Attack3", "Rush", "Use", "Shout", "Select", "Cancel" }
local bits = {}
for index, name in ipairs(names) do
  bits[name] = 2 ^ (index - 1)
end
local maxMask = 2 ^ #names - 1
Actions.COUNT = #names

-- The buttons the native stock samplers of the nativeinput loader accept
-- (native/host-input/active-sample-core.hpp encode): Attack1, Attack2,
-- Attack3, Rush, Use and Shout on the first seat's sampler; Attack1, Attack2,
-- Attack3, Rush and Shout on a secondary seat's sampler (Use runs in Lua for
-- every seat via Game:SeatUse, hack/input_route.lua). Menu controls Select
-- and Cancel are never submitted to gameplay samplers.
Actions.NATIVE_FIRST = 1 + 2 + 4 + 8 + 16 + 32
Actions.NATIVE_SECONDARY = 1 + 2 + 4 + 8 + 32

function Actions.names()
  return table.concat(names, " ")
end

function Actions.bit(name)
  return bits[name]
end

function Actions.mask(words, first)
  local mask, seen = 0, {}
  for index = first, #words do
    local name = words[index]
    local bit = bits[name]
    if not bit then
      return nil, name
    end
    if not seen[name] then
      seen[name] = true
      mask = mask + bit
    end
  end
  return mask
end

function Actions.name(index)
  return names[index]
end

local function bitSet(mask, bit)
  return mask % (bit * 2) >= bit
end
Actions.has = bitSet

-- mask without the bits of `remove`.
function Actions.clear(mask, remove)
  local out = 0
  for index = 1, #names do
    local bit = 2 ^ (index - 1)
    if bitSet(mask, bit) and not bitSet(remove, bit) then out = out + bit end
  end
  return out
end

-- mask with only the bits of `keep`.
function Actions.keep(mask, keep)
  return mask - Actions.clear(mask, keep)
end

-- Press edges from `before` to `after` (both masks): taps array (one count
-- per bit) or nil when no button went down.
function Actions.edges(before, after, taps)
  for index = 1, #names do
    local bit = 2 ^ (index - 1)
    if bitSet(after, bit) and not bitSet(before, bit) then
      taps = taps or Actions.noTaps()
      taps[index] = taps[index] + 1
    end
  end
  return taps
end

function Actions.noTaps()
  local taps = {}
  for index = 1, #names do taps[index] = 0 end
  return taps
end

function Actions.validMask(mask)
  return type(mask) == "number" and mask >= 0 and mask <= maxMask and mask % 1 == 0
end

return Actions
