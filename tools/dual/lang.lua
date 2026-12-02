-- Test-only window language switch and readback (D065, docs/trio.md "界面语言").
-- tools/dual/plugin.ps1 stages this file into every instance as dual_lang.lua;
-- the authority and guest probes call Lang.step every step. Never part of src/.
--
-- The language of a game window is the stock engine's (Localization, logged as
-- "SetLang = <id>"): set at launch by the stock option /lang=<id> (trio start
-- passes the instance's language.txt) and live by the stock SetLanguage (the
-- same call as the stock debug key "TestAllLanguages", Debug.lua).
--
-- Command file <USERPROFILE>\Hades2Together\lang-set.txt (one line):
--   <id> set <lang>          stock SetLanguage(<lang>)
--   <id> show <key> ...      resolve stock text keys in this window (GetDisplayName)
--   <id> lines <TextLines>   the same for every line of a stock textLines set
--                            (line key = its Cue without "/VO/", the stock text id)
-- lang-status.txt (every 0.25 s):
--   lang=<GetLanguage> id=<last id> op=<set|show|none> result=<ok|error...> at=<os.time>
--   uiText lang=... missing=...         (src/ui/text.lua, H2T's own table)
--   show key=<key> lang=<lang> text=<text>   (one per key of the last show)

local Lang = { PERIOD = 0.25 }

function Lang.new()
  return { nextState = 0, id = nil, op = "none", result = "none", shown = {} }
end

local function current(g)
  if type(g) ~= "table" or type(g.GetLanguage) ~= "function" then return "unknown" end
  local ok, lang = pcall(g.GetLanguage, {})
  return ok and tostring(lang) or "error"
end

-- The line keys of the stock textLines set `name` (LootData / UnitSetData / EnemyData
-- ... hold them as <owner>.<...>TextLineSets[name] = { { Cue = "/VO/Zeus_0097" }, ... }).
local ROOTS = { "LootData", "UnitSetData", "EnemyData", "NPCData", "HeroData", "RoomData", "GameData" }
function Lang.lineKeys(g, name)
  local seen = {}
  local function find(t, depth)
    if type(t) ~= "table" or seen[t] or depth > 5 then return nil end
    seen[t] = true
    local hit = rawget(t, name)
    if type(hit) == "table" and type(hit[1]) == "table" then return hit end
    for _, v in pairs(t) do
      local found = find(v, depth + 1)
      if found then return found end
    end
  end
  for _, root in ipairs(ROOTS) do
    local found = find(g[root], 1)
    if found then
      local keys = {}
      for _, line in ipairs(found) do
        local cue = type(line) == "table" and line.Cue
        if type(cue) == "string" then keys[#keys + 1] = (cue:gsub("^/VO/", "")) end
      end
      return keys
    end
  end
  return {}
end

local function readCommand(path)
  local file = io.open(path, "rb")
  if not file then return nil end
  local line = file:read("*l") or ""
  file:close()
  local id, op, rest = line:match("^%s*(%d+)%s+(%a+)%s*(.-)%s*$")
  if not id then return nil end
  return id, op, rest
end

function Lang.step(state, g, root, now, text)
  if now < state.nextState then return end
  state.nextState = now + Lang.PERIOD
  local id, op, rest = readCommand(root .. "lang-set.txt")
  if id and id ~= state.id then
    state.id, state.op = id, op
    if op == "set" and rest:match("^[%a%-]+$") and type(g.SetLanguage) == "function" then
      local ok, err = pcall(g.SetLanguage, rest)
      state.result = ok and "ok" or ("error:" .. tostring(err):gsub("%s", "_"):sub(1, 120))
    elseif op == "show" then
      state.shown = {}
      for key in rest:gmatch("[%w_]+") do state.shown[#state.shown + 1] = key end
      state.result = "ok"
    elseif op == "lines" and rest:match("^[%w_]+$") then
      local ok, keys = pcall(Lang.lineKeys, g, rest)
      state.shown = ok and keys or {}
      state.result = ok and ("ok:" .. #state.shown) or ("error:" .. tostring(keys):gsub("%s", "_"):sub(1, 120))
    else
      state.result = "error:bad_command"
    end
  end
  local lang = current(g)
  local lines = { ("lang=%s id=%s op=%s result=%s at=%d"):format(lang, tostring(state.id or "none"), state.op,
    state.result, os.time()) }
  if text and type(text.line) == "function" then
    local ok, line = pcall(text.line)
    lines[#lines + 1] = ok and line or ("uiText error=" .. tostring(line):gsub("%s", "_"))
  end
  for _, key in ipairs(state.shown) do
    local ok, shown = pcall(g.GetDisplayName, { Text = key })
    lines[#lines + 1] = ("show key=%s lang=%s text=%s"):format(key, lang,
      ok and tostring(shown):gsub("[\r\n]", " ") or "error")
  end
  local file = io.open(root .. "lang-status.txt", "wb")
  if file then file:write(table.concat(lines, "\n"), "\n"); file:close() end
end

return Lang
