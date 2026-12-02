-- H2T's own on-screen text (D065): a string table per language (ui/strings.lua),
-- looked up by this window's language. The language is an asset choice of each
-- game window (the stock Localization, `GetLanguage`), not world state: the
-- protocol carries keys only (text keys, ids, enums) and every window turns them
-- into text here or through the stock localization (Text.stock).
--
--   Text.get(key, ...)   the template of `key` in this window's language,
--                        string.format'ed with the arguments; a language without
--                        a table, or a key it lacks, falls back to en; a key en
--                        lacks shows as the key itself (counted, Text.missing).
--   Text.stock(key)      a stock text key (HelpText, loot, rooms ...) localized
--                        by the stock engine function GetDisplayName; the key
--                        itself where the engine has no text for it.
--   Text.lang()          this window's language id (stock Languages.sjson ids,
--                        e.g. "zh-CN", "en"); "en" without the stock function.

local Strings = import("ui/strings.lua")

local Text = { FALLBACK = "en", missing = 0, missingKeys = {} }

-- Overridable for tests; the game resolves the stock globals through the
-- plugin environment's fallback to the game's.
function Text.languageSource()
  local get = GetLanguage
  if type(get) ~= "function" then return nil end
  local ok, lang = pcall(get, {})
  return ok and type(lang) == "string" and lang or nil
end

function Text.displaySource(key)
  local get = GetDisplayName
  if type(get) ~= "function" then return nil end
  local ok, text = pcall(get, { Text = key })
  return ok and type(text) == "string" and text or nil
end

function Text.lang()
  return Text.languageSource() or Text.FALLBACK
end

function Text.template(key, lang)
  local own = Strings[lang or Text.lang()]
  local template = own and own[key] or Strings[Text.FALLBACK][key]
  if template == nil then
    if not Text.missingKeys[key] then
      Text.missingKeys[key] = true
      Text.missing = Text.missing + 1
    end
    return nil
  end
  return template
end

function Text.get(key, ...)
  local template = Text.template(key)
  if template == nil then return key end
  if select("#", ...) == 0 then return template end
  local ok, text = pcall(string.format, template, ...)
  return ok and text or template
end

function Text.stock(key)
  if type(key) ~= "string" or key == "" then return tostring(key) end
  local text = Text.displaySource(key)
  if text == nil or text == "" then return key end
  return text
end

-- Readback (status files): the window's language and the keys shown without text.
function Text.line()
  local keys = {}
  for key in pairs(Text.missingKeys) do keys[#keys + 1] = key end
  table.sort(keys)
  return ("uiText lang=%s missing=%d keys=%s"):format(Text.lang(), Text.missing,
    #keys > 0 and table.concat(keys, ",") or "none")
end

return Text
