-- The H2T value graph (D083): a Lua value graph (shared tables and cycles
-- kept) as text. One format for every state H2T writes to disk: the
-- authority's own save (hack/h2t_save.lua) and the test checkpoints
-- (tools/milestone/persist.lua reuses this module, staged as dual_persist.lua).
-- The authority writes these files; a play window writes only its player's
-- closure (D088, client/closure_file.lua; otherwise guests persist nothing, D040).
--
-- Like the stock save (SaveLogic.lua:224-236) only data is kept: functions,
-- userdata and threads are left out (counted in `skipped`), metatables dropped.
--
-- Format, one entry per line:
--   h2t-graph 1                header
--   <id>                       table <id> exists (ids from 1, root is 1)
--   <id> <key> <value>         table <id>[key] = value
-- key/value: s:<escaped string> | n:<number> | b:0|1 | t:<table id>
-- Strings escape '%', space and control characters as %XX.

-- Format versions (the header). 2: written by builds whose SeatState digests
-- order string keys by bytes (multiplayer/seat_state.lua); 1: before, when the
-- digests followed the process locale (strcoll) and do not verify now. decode
-- reads both and returns the version; the readers that verify digests (the H2T
-- save, a player's closure) refuse version 1 as an old format. Test
-- checkpoints carry no digests and read either.
local Persist = { VERSION = 2, HEADER = "h2t-graph 2", READS = { ["h2t-graph 1"] = 1, ["h2t-graph 2"] = 2 } }

local function esc(s)
  return (s:gsub("[%%%s%z\1-\31\127]", function(c) return ("%%%02X"):format(c:byte()) end))
end

local function unesc(s)
  return (s:gsub("%%(%x%x)", function(h) return string.char(tonumber(h, 16)) end))
end

local function numberText(n)
  if n ~= n then return "nan" end
  if n == math.huge then return "inf" end
  if n == -math.huge then return "-inf" end
  if n == math.floor(n) and math.abs(n) < 2 ^ 53 then return ("%d"):format(n) end
  return ("%.17g"):format(n)
end

-- value (a table) -> text, skipped count.
function Persist.encode(root)
  assert(type(root) == "table", "Persist.encode needs a table")
  local ids, queue, lines, skipped = { [root] = 1 }, { root }, { Persist.HEADER }, 0
  local function enc(v)
    local t = type(v)
    if t == "string" then return "s:" .. esc(v) end
    if t == "number" then return "n:" .. numberText(v) end
    if t == "boolean" then return v and "b:1" or "b:0" end
    if t == "table" then
      local id = ids[v]
      if not id then
        id = #queue + 1
        ids[v] = id
        queue[id] = v
      end
      return "t:" .. id
    end
    return nil
  end
  local i = 1
  while queue[i] do
    local t = queue[i]
    lines[#lines + 1] = tostring(i)
    for k, v in next, t do
      local ke, ve = enc(k), enc(v)
      if ke and ve then lines[#lines + 1] = i .. " " .. ke .. " " .. ve else skipped = skipped + 1 end
    end
    i = i + 1
  end
  return table.concat(lines, "\n") .. "\n", skipped
end

-- text -> value, nil, format version; or nil and the reason.
function Persist.decode(text)
  if type(text) ~= "string" then return nil, "no text" end
  local tables = {}
  local function node(id)
    local t = tables[id]
    if not t then t = {}; tables[id] = t end
    return t
  end
  local function dec(e)
    local tag, body = e:sub(1, 1), e:sub(3)
    if tag == "s" then return unesc(body) end
    if tag == "n" then
      if body == "nan" then return 0 / 0 elseif body == "inf" then return math.huge elseif body == "-inf" then return -math.huge end
      return tonumber(body)
    end
    if tag == "b" then return body == "1" end
    if tag == "t" then return node(tonumber(body)) end
    return nil
  end
  local first, version = true, nil
  for line in text:gmatch("[^\n]+") do
    if first then
      version = Persist.READS[line]
      if not version then return nil, "not a checkpoint file (header " .. line:sub(1, 40) .. ")" end
      first = false
    else
      local id, k, v = line:match("^(%d+) (%S+) (%S+)$")
      if id then
        local key, value = dec(k), dec(v)
        if key == nil or value == nil then return nil, "bad entry: " .. line:sub(1, 80) end
        node(tonumber(id))[key] = value
      elseif line:match("^%d+$") then
        node(tonumber(line))
      else
        return nil, "bad line: " .. line:sub(1, 80)
      end
    end
  end
  if first then return nil, "empty file" end
  return tables[1] or {}, nil, version
end

return Persist
