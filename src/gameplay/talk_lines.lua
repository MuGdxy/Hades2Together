-- The line functions of a stock TextLines table, walked the same way on the
-- authority and on the guest (D075: a guest names a line function it may not
-- run by its occurrence, the authority finds the same call in its own copy of
-- the stock data). Pure.
--
-- Fields and their arguments (NarrativeLogic.lua: 233 PreEvent, 259
-- PrePortraitExit, 327 End, 488 PreLineThreaded, 491 PreLine, 535 PostLine,
-- 538 PostLineThreaded with PostLineFunctionArgs as fallback); a choice is
-- played as a line (DisplayTextLine 1069-1072), so it has the same fields.

local TalkLines = {}

TalkLines.FIELDS = {
  PreEventFunctionName = "PreEventFunctionArgs",
  PrePortraitExitFunctionName = "PrePortraitExitFunctionArgs",
  EndFunctionName = "EndFunctionArgs",
  PreLineThreadedFunctionName = "PreLineThreadedFunctionArgs",
  PreLineFunctionName = "PreLineFunctionArgs",
  PostLineFunctionName = "PostLineFunctionArgs",
  PostLineThreadedFunctionName = "PostLineThreadedFunctionArgs",
}

local function keyLess(a, b)
  local ta, tb = type(a), type(b)
  if ta ~= tb then return ta == "number" end
  return a < b
end

-- Every { holder, field, args } of `fn` in textLines, in a fixed order
-- (number keys ascending, then string keys sorted; depth first).
function TalkLines.occurrences(textLines, fn)
  local out, seen = {}, {}
  local function walk(t, depth)
    if type(t) ~= "table" or seen[t] or depth > 12 then return end
    seen[t] = true
    local keys = {}
    for k in pairs(t) do
      if type(k) == "number" or type(k) == "string" then keys[#keys + 1] = k end
    end
    table.sort(keys, keyLess)
    for _, k in ipairs(keys) do
      local v = t[k]
      if TalkLines.FIELDS[k] and v == fn then
        local args = t[TalkLines.FIELDS[k]]
        if args == nil and k == "PostLineThreadedFunctionName" then args = t.PostLineFunctionArgs end
        out[#out + 1] = { holder = t, field = k, args = args }
      elseif type(v) == "table" then
        walk(v, depth + 1)
      end
    end
  end
  walk(textLines, 0)
  return out
end

-- The occurrence number of a call of fn with `args` (nil when not found);
-- skip: occurrence numbers already used in this dialogue.
function TalkLines.occurrenceOf(textLines, fn, args, skip)
  local first
  for i, o in ipairs(TalkLines.occurrences(textLines, fn)) do
    if rawequal(o.args, args) then
      if not (skip and skip[i]) then return i end
      first = first or i
    end
  end
  return first
end

function TalkLines.find(textLines, fn, occ)
  return TalkLines.occurrences(textLines, fn)[occ]
end

return TalkLines
