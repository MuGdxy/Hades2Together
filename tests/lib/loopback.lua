-- Test helper (D029: not part of the release mod).
-- Two in-memory endpoints. What one sends, the other drains.
-- TCP uses the same send/drain shape.

local Loopback = {}

function Loopback.pair()
  local toRight = {}
  local toLeft = {}

  local left = {
    send = function(_, msg, opts)
      toRight[#toRight + 1] = { kind = msg and msg.t, msg = msg, opts = opts }
      return true
    end,
    drain = function()
      local items = toLeft
      toLeft = {}
      return items
    end,
  }

  local right = {
    send = function(_, msg, opts)
      toLeft[#toLeft + 1] = { kind = msg and msg.t, msg = msg, opts = opts }
      return true
    end,
    drain = function()
      local items = toRight
      toRight = {}
      return items
    end,
  }

  return left, right
end

return Loopback
