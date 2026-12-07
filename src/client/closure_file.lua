-- The player's own closure file (D088, user decision): the one thing a play
-- window persists (D040 otherwise: guests persist nothing). H2T's own file,
-- never the stock save:
--   <USERPROFILE>\Hades2Together\closures\<identity>.h2tclosure   brought on the next join
--   <USERPROFILE>\Hades2Together\closures\<identity>.adopted      the authority adopted it
-- A path under a Saved Games folder is refused (hack/h2t_save.lua
-- pathAllowed, the authority's own guard). Written whole: .tmp then rename.
-- The file is the multiplayer/closure.lua document; a file that does not decode
-- (wrong kind, digest mismatch) is never sent.
local Closure = import("multiplayer/closure.lua")
local Save = import("hack/h2t_save.lua")

local File = {}

function File.dir()
  local root = (config and type(config.closureDir) == "string" and config.closureDir ~= "" and config.closureDir)
    or ((os.getenv("USERPROFILE") or ".") .. "\\Hades2Together\\closures")
  return root
end

-- A file name for an identity: letters, digits, '_' and '-' kept, others %XX.
function File.name(id)
  return (tostring(id):gsub("[^%w_%-]", function(c) return ("%%%02X"):format(c:byte()) end))
end

function File.paths(id)
  local base = File.dir() .. "\\" .. File.name(id)
  return { pending = base .. ".h2tclosure", adopted = base .. ".adopted", tmp = base .. ".tmp" }
end

local function read(path)
  local f = io.open(path, "rb")
  if not f then return nil end
  local text = f:read("*a")
  f:close()
  return text
end

-- The closures folder: Hell2Modding's rom.path (lua::path::exists /
-- create_directory, bound in the loader). Returns exists | created |
-- failed:<why>. Without rom.path (offline harnesses) nothing is created: an
-- existing folder is "exists", a missing one shows as the write failing.
local function ensureDir(dir)
  local path = type(rom) == "table" and type(rom.path) == "table" and rom.path or nil
  if not path or type(path.exists) ~= "function" or type(path.create_directory) ~= "function" then return "exists" end
  local ok, there = pcall(path.exists, dir)
  if ok and there then return "exists" end
  local made, result = pcall(path.create_directory, dir)
  if made and result then return "created" end
  return "failed:" .. tostring(made and "false" or result):gsub("%s", "_")
end

-- The closure this identity brings: text, doc (a readable pending file), or nil and why.
function File.pending(id)
  local p = File.paths(id)
  local text = read(p.pending)
  if not text then return nil, "none" end
  local doc, why = Closure.decode(text)
  if not doc then return nil, why end
  return text, doc
end

-- Writes the closure the authority sent (refused unless it decodes and the
-- path is allowed). Returns { path, bytes, digest, keys, dir } or nil and why.
function File.write(id, text)
  local doc, why = Closure.decode(text)
  if not doc then return nil, why end
  local p = File.paths(id)
  local ok, reason = Save.pathAllowed(p.pending)
  if not ok then return nil, "refused " .. p.pending .. ": " .. reason end
  local dir = ensureDir(File.dir())
  local out = io.open(p.tmp, "wb")
  if not out then return nil, "cannot write " .. p.tmp .. " (dir " .. dir .. ")" end
  out:write(text)
  out:close()
  os.remove(p.pending)
  local renamed, err = os.rename(p.tmp, p.pending)
  if not renamed then return nil, "rename " .. tostring(err) end
  local keys = 0
  for _ in pairs(doc.GameState) do keys = keys + 1 end
  return { path = p.pending, bytes = #text, digest = doc.digest, keys = keys, dir = dir }
end

-- The authority adopted the brought closure: pending -> adopted (so a crash
-- and rejoin never bring it again over the world's newer record).
function File.adopted(id)
  local p = File.paths(id)
  os.remove(p.adopted)
  return os.rename(p.pending, p.adopted)
end

return File
