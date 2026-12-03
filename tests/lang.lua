-- Window language (D065): H2T's own text table (src/ui/strings.lua) and its
-- lookup (src/ui/text.lua), the exit prompt in each window's language, and the
-- protocol rule "keys only, never localized text" (src/protocol/messages.lua).
--   texlua tests/lang.lua
-- Runs without a game: GetLanguage / GetDisplayName are modeled.

local env = setmetatable({ config = {} }, { __index = _G })
env._G = env
local modules = {}
function env.import(path)
  if not modules[path] then modules[path] = assert(loadfile("src/" .. path, "t", env))() end
  return modules[path]
end

local Strings = env.import("ui/strings.lua")
local Text = env.import("ui/text.lua")
local ExitPrompt = env.import("client/exit_prompt.lua")
local Messages = env.import("protocol/messages.lua")

local failures, passed = 0, 0
local function test(name, fn)
  local ok, err = pcall(fn)
  if ok then
    passed = passed + 1
    print("ok   " .. name)
  else
    failures = failures + 1
    print("FAIL " .. name .. "\n" .. tostring(err))
  end
end

local function eq(actual, expected, label)
  if actual ~= expected then
    error((label or "assert") .. ": expected " .. tostring(expected) .. ", got " .. tostring(actual), 2)
  end
end

local function sortedKeys(t)
  local keys = {}
  for key in pairs(t) do keys[#keys + 1] = key end
  table.sort(keys)
  return keys
end

local function placeholders(template)
  local out = {}
  for spec in template:gsub("%%%%", ""):gmatch("%%[%-%d%.]*(%a)") do out[#out + 1] = spec end
  return table.concat(out, ",")
end

-- The window's language, as the stock GetLanguage would answer it.
local function inLanguage(lang, fn)
  local before = env.GetLanguage
  env.GetLanguage = lang and function() return lang end or nil
  local ok, err = pcall(fn)
  env.GetLanguage = before
  if not ok then error(err, 0) end
end

local STOCK = { ["zh-CN"] = { ZeusUpgrade = "宙斯" }, en = { ZeusUpgrade = "Zeus" } }

test("the text table has zh-CN and en with the same keys and placeholders", function()
  eq(type(Strings.en), "table", "en")
  eq(type(Strings["zh-CN"]), "table", "zh-CN")
  local langs = sortedKeys(Strings)
  for _, lang in ipairs(langs) do
    local mine, base = Strings[lang], Strings.en
    for _, key in ipairs(sortedKeys(base)) do
      if mine[key] == nil then error(lang .. " lacks " .. key) end
      eq(placeholders(mine[key]), placeholders(base[key]), lang .. " " .. key .. " placeholders")
    end
    for _, key in ipairs(sortedKeys(mine)) do
      if base[key] == nil then error(lang .. " has " .. key .. " that en lacks") end
      if type(key) ~= "string" or not key:match("^[a-z]+[%.a-z0-9]*$") then error("bad key " .. tostring(key)) end
      if type(mine[key]) ~= "string" then error(lang .. " " .. key .. " is not a string") end
    end
  end
end)

test("every key the exit prompt can ask for is in the table", function()
  local needed = { "seat.label", "seat.you", "exit.window", "exit.title", "exit.where.door", "exit.where.to",
    "exit.where.reward", "exit.timer", "exit.result", "exit.vote.entry", "exit.vote.separator",
    "exit.button.confirm", "exit.button.cancel", "exit.sent.confirm", "exit.sent.cancel", "exit.sent.failed",
    "exit.mine", "exit.error.offline" }
  for _, res in ipairs({ "go", "void", "timeout" }) do needed[#needed + 1] = "exit.result." .. res end
  for _, vote in ipairs({ "confirm", "cancel", "pending", "offline" }) do needed[#needed + 1] = "exit.vote." .. vote end
  for _, key in ipairs(needed) do
    for _, lang in ipairs({ "en", "zh-CN" }) do
      if Strings[lang][key] == nil then error(lang .. " lacks " .. key) end
    end
  end
  -- The source asks for exactly these literal keys (plus the enum-built ones above).
  local file = assert(io.open("src/client/exit_prompt.lua", "rb"))
  local source = file:read("*a")
  file:close()
  for key in source:gmatch('Text%.get%("([%w%.]+)"') do
    if Strings.en[key] == nil and not key:match("%.$") then error("exit_prompt asks for unknown key " .. key) end
  end
end)

test("Text.get follows the window's language, falls back to en, counts unknown keys", function()
  inLanguage("zh-CN", function()
    eq(Text.lang(), "zh-CN")
    eq(Text.get("exit.timer", 25), "剩余 25 秒")
  end)
  inLanguage("en", function() eq(Text.get("exit.timer", 25), "Time left 25 s") end)
  inLanguage(nil, function() eq(Text.lang(), "en", "no stock function: en") end)
  inLanguage("fr", function()
    eq(Text.lang(), "fr")
    eq(Text.get("exit.timer", 3), "Time left 3 s", "a language without a table shows en")
  end)
  local before = Text.missing
  eq(Text.get("no.such.key"), "no.such.key")
  eq(Text.missing, before + 1)
  eq(Text.line():match("missing=(%d+)"), tostring(before + 1))
end)

test("stock keys are localized by the window's stock text, keys stay keys without it", function()
  eq(Text.stock("ZeusUpgrade"), "ZeusUpgrade", "no GetDisplayName")
  env.GetDisplayName = function(args) return STOCK["zh-CN"][args.Text] or args.Text end
  eq(Text.stock("ZeusUpgrade"), "宙斯")
  eq(Text.stock("NoSuchKey"), "NoSuchKey")
  env.GetDisplayName = nil
end)

test("the same exit vote reads in each window's own language", function()
  local exit = { id = 1, door = 300, to = "F_Combat02", reward = "ZeusUpgrade", initiator = 2, t0 = 0, deadline = 30,
    left = 25, votes = { "pending", "confirm", "offline" } }
  local names = { "Guest1", "Guest2", false }
  local shown = {}
  for _, lang in ipairs({ "zh-CN", "en" }) do
    env.GetDisplayName = function(args) return STOCK[lang][args.Text] or args.Text end
    inLanguage(lang, function() shown[lang] = ExitPrompt.texts(exit, 25, 1, names) end)
  end
  env.GetDisplayName = nil
  eq(shown["zh-CN"].title, "Guest2 发起出门投票：门 300 -> F_Combat02（宙斯）")
  eq(shown["zh-CN"].timer, "剩余 25 秒")
  eq(shown["zh-CN"].votes, "Guest1（你） 未表态 | Guest2 已确认 | 3 号席 离线")
  eq(shown.en.title, "Exit vote by Guest2: door 300 -> F_Combat02 (Zeus)")
  eq(shown.en.votes, "Guest1 (you) undecided | Guest2 confirmed | Seat 3 offline")
  inLanguage("zh-CN", function()
    eq(ExitPrompt.texts({ id = 1, door = 3, initiator = 1, t0 = 0, deadline = 1, left = 0, votes = { "confirm" },
      res = "timeout" }, 0, 1, names).timer, "结果：时间到，全员出发")
  end)
end)

test("the prompt's buttons are labeled in the window's language with fixed ImGui ids", function()
  local state = ExitPrompt.new()
  state.exit = { id = 1, door = 3, initiator = 1, t0 = 0, deadline = 1, left = 1, votes = { "pending" } }
  state.seat, state.texts = 1, {}
  local labels = {}
  local ui = { Begin = function(title) labels[#labels + 1] = title; return true end, End = function() end,
    TextUnformatted = function(t) labels[#labels + 1] = t end,
    Button = function(label) labels[#labels + 1] = label; return label:find("##H2TExitCancel", 1, true) ~= nil end }
  inLanguage("zh-CN", function()
    ExitPrompt.draw(state, ui, function() return nil, "seat not connected" end)
  end)
  eq(labels[1], "Hades2Together | 出门投票###H2TExitVote")
  eq(labels[2], "确认##H2TExit")
  eq(labels[3], "取消##H2TExitCancel")
  eq(labels[4], "你的投票：未表态")
  eq(labels[5], "未发送：本席未连接")
end)

-- Protocol: every string a guest receives is a key (stock identifier, entity
-- key, enum) or a player name (user data). A localized string anywhere else
-- must fail validation, so it cannot be sent.
local function sampleSnap2()
  return { t = "snap2", v = Messages.VIEW, tick = 10, time = 1.5,
    room = { name = "F_Combat01", inst = 4, exits = true, combat = false, sync = "running", wait = { 1 },
      exit = { id = 1, door = 300, to = "F_Combat02", reward = "ZeusUpgrade", initiator = 1, t0 = 1, deadline = 2,
        left = 1, votes = { "confirm", "pending" }, res = "go" },
      boss = { { id = 501, name = "Hecate_Full", hp = 500, mhp = 1000, st = 1, sts = 3, ph = 2, phs = 2 } },
      clear = { id = 1, kind = "underworld", msg = "ClearMessage_Default", time = 123.5, shrine = 4,
        closed = { "open", "closed" }, left = 25 },
      cut = { id = 2, kind = "BossIntro", states = { [1] = "skipped", [2] = "watching" }, left = 45 } },
    ack = { 1, 2 }, hud = { false, { hp = 1, mhp = 2, mp = 0, mmp = 0 } }, names = { "Guest1", "Guest2" },
    ents = {
      { k = "4:1", id = 7, c = "hero", n = "PlayerUnit", s = 1, x = 0, y = 0, act = { w = "WeaponStaffSwing", ph = "fire", t0 = 9 } },
      { k = "4:2", id = 8, c = "obj", n = "ZeusUpgrade", x = 0, y = 0, st = "present", sub = "loot" },
      { k = "4:p3", c = "proj", n = "StaffProjectile", o = "4:1", t0 = 9, x = 0, y = 0 },
    },
    own = { s = 1, v = 1, cfg = { w = "WeaponStaffSwing", tr = { { n = "ZeusWeaponBoon", r = "Rare", l = 2 } } },
      boon = { op = "4/1/1", loot = "ApolloUpgrade",
        opts = { { n = "ApolloWeaponBoon", r = "Rare", l = 1, rep = "ZeusWeaponBoon" } } },
      gr = { seq = 1, loot = "ApolloUpgrade", n = "ApolloWeaponBoon" } } }
end

local function sampleEv2()
  return { t = "ev2", v = Messages.VIEW, tick = 10, list = {
    { k = "anim", e = "4:1", clip = "MelinoeIdle" },
    { k = "fx", e = "4:1", op = "create", name = "HitSparkA", g = "FX_Standing_Top" },
    { k = "proj", p = "4:p3", n = "StaffProjectile", o = "4:1" },
    { k = "dmg", e = "4:1", amt = 3 },
    { k = "ui", s = 1, kind = "boon", op = "4/1/1", opts = { "ZeusWeaponBoon" } },
  } }
end

-- Every string leaf with its path, except player names (snap2 names[*]).
local function stringLeaves(value, path, out)
  for key, v in pairs(value) do
    local here = path .. "." .. tostring(key)
    if type(v) == "table" then stringLeaves(v, here, out)
    elseif type(v) == "string" and key ~= "t" and not here:match("^%.names%.%d+$") then
      out[#out + 1] = { parent = value, key = key, path = here }
    end
  end
  return out
end

test("snap2 and ev2 carry keys only: a localized string in any text field is rejected", function()
  for _, build in ipairs({ { sampleSnap2, Messages.validSnap2, "snap2" }, { sampleEv2, Messages.validEv2, "ev2" } }) do
    local msg = build[1]()
    eq(build[2](msg), true, build[3] .. " sample valid")
    local leaves = stringLeaves(msg, "", {})
    if #leaves < 5 then error(build[3] .. ": too few string fields sampled") end
    for _, leaf in ipairs(leaves) do
      for _, text in ipairs({ "宙斯的祝福", "Zeus Upgrade" }) do
        local fresh = build[1]()
        local target = fresh
        for part in leaf.path:gmatch("[^%.]+") do
          if target[part] == nil and tonumber(part) then part = tonumber(part) end
          if type(target[part]) == "table" then target = target[part] else leaf.last = part end
        end
        target[leaf.last] = text
        eq(build[2](fresh), false, build[3] .. leaf.path .. " = " .. text)
      end
    end
  end
end)

test("player names are user data and may be any script", function()
  local msg = sampleSnap2()
  msg.names = { "梅利诺厄", "Guest2" }
  eq(Messages.validSnap2(msg), true)
end)

test("on-screen text in src comes from the text table or player names", function()
  -- Every stock text box with raw text and every ImGui label in src/ is listed
  -- here; a new one must take its text from ui/text.lua (or be a player name).
  local expected = {
    -- Exit prompt: header/timer/votes lines and stock Confirm/Cancel button labels (Text.get).
    ["client/exit_prompt.lua"] = { RawText = 2 },
    -- The dialogue view: the line text box (a stock key, or the line's stock raw text
    -- when it has no key) and the gathering/button prompt lines (Text.get).
    ["client/dialogue_view.lua"] = { RawText = 2 },
    -- Stock guest UI modules (boss bar subtitle, boon menu title/cards/footer, run clear
    -- summary/button, downed notice), all populated from ui/text.lua or stock Text keys.
    ["client/boss_bar.lua"] = { RawText = 1 },
    ["client/boon_menu.lua"] = { RawText = 3 },
    ["client/run_clear_view.lua"] = { RawText = 1 },
    ["client/cutscene_view.lua"] = { RawText = 1 },
    ["client/down_notice.lua"] = { RawText = 1 },
    ["hack/nameplates.lua"] = { RawText = 1 },
    ["client/wallet_hud.lua"] = { RawText = 1 }, -- Text.get("wallet.title", ...)
  }
  local command = package.config:sub(1, 1) == "\\" and 'dir /s /b "src\\*.lua"' or 'find src -name "*.lua"'
  local pipe = assert(io.popen(command))
  local listed = pipe:read("*a")
  pipe:close()
  for path in listed:gmatch("[^\r\n]+") do
    local relative = path:gsub("\\", "/"):match("src/(.+)$")
    local file = assert(io.open(path, "rb"))
    local source = file:read("*a")
    file:close()
    local raw = select(2, source:gsub("RawText%s*=", ""))
    local want = expected[relative] and expected[relative].RawText or 0
    eq(raw, want, relative .. " RawText sites")
    for line in source:gmatch("[^\n]+") do
      if line:match("ui%.Button%(") or line:match("ui%.Begin%(") then
        if not line:find("Text.get(", 1, true) then error(relative .. ": ImGui label not from the text table: " .. line) end
      end
      if line:match("ui%.TextUnformatted%(%s*\"") then error(relative .. ": literal ImGui text: " .. line) end
    end
  end
  -- The nameplate's raw text is the seat's player name.
  local file = assert(io.open("src/hack/nameplates.lua", "rb"))
  local source = file:read("*a")
  file:close()
  eq(source:find("RawText = name,", 1, true) ~= nil, true, "nameplate shows the player name")
end)

print(("%d passed, %d failed"):format(passed, failures))
if failures > 0 then os.exit(1) end
