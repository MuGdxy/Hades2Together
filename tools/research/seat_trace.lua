-- Read / write sets of the wallet actions (perseat; D070/D071/D073) traced on
-- the installed retail scripts with tests/lib/rw_trace.lua. Writes the
-- graphview trace JSON (docs/research/sync-graph.md on h2t-graphview).
--
--   luatex --luaonly tools/research/seat_trace.lua <Content/Scripts> [out.json] [--check]
-- (--check compares with the file instead of writing it)
--
-- Each action is one retail entry run once on a fresh stock world (retail
-- GameStateInit / RunStateInit, a night in F_Boss01). --check: exit 1 when an
-- action's class differs from the expectation below or the trace fails.
local scripts = assert(arg[1], "usage: seat_trace.lua <Content/Scripts> [out.json] [--check]")
local out, check = "tools/research/seat_trace.json", false
for i = 2, #arg do if arg[i] == "--check" then check = true else out = arg[i] end end
local SeatState = dofile("src/multiplayer/seat_state.lua")
local Trace = dofile("tests/lib/rw_trace.lua")

local function noop() end
local function world()
  local g = dofile("tests/lib/stock_world.lua")(scripts)
  -- Presentation is not state: fly-text, voice, sounds, screen-edge arrows.
  for _, name in ipairs({ "ResourceGainPresentation", "ResourceSpendPresentation", "PlayVoiceLines", "CheckQuestStatus",
      "ConsumableUsedPresentation", "RemoveScreenEdgeIndicator", "RemoveStoreItem", "CheckRoomExitsReady" }) do
    g[name] = noop
  end
  g.wait, g.waitUntil = noop, noop
  g.HUDScreen = { Components = { InventoryIcon = { Id = 1 } } }
  g.GameState = {}
  g.GameStateInit()
  g.CurrentRun = {}
  g.RunStateInit()
  g.MapStateInit()
  g.SessionMapStateInit()
  g.MapState.RoomRequiredObjects = {}
  g.CurrentRun.Hero = g.CreateNewHero(nil, { WeaponName = g.HeroData.DefaultWeapon })
  g.CurrentRun.CurrentRoom = { Name = "F_Boss01", Encounter = {} }
  g.GameState.Resources.MetaCurrency = 50
  return g
end

local g = world()
-- The retail presentation itself (world() stubs it for the other actions).
local stockResourceGainPresentation = assert(loadfile(scripts .. "/ResourcePresentation.lua", "t", setmetatable({}, { __index = g })))
local presentEnv = setmetatable({}, { __index = g })
assert(loadfile(scripts .. "/ResourcePresentation.lua", "t", presentEnv))()
stockResourceGainPresentation = presentEnv.ResourceGainPresentation
local T = Trace.new(g, SeatState)
local enemy = { ObjectId = 81, Name = "Brawler", ActiveEffects = {} }
local function item(name, id)
  local it = g.DeepCopyTable(g.ConsumableData[name])
  it.ObjectId, it.Name = id, name
  return it
end

Trace.install(T)
local hero = g.CurrentRun.Hero
local cases = {
  { expect = 1, info = { name = "Wallet.AddResource", label = "领取资源", area = "combat", map = "F_Boss01",
      where = "ResourceLogic.lua:AddResource", desc = "房间资源奖励进交互者钱包（每席一份，D058-3/D062）" },
    fn = function() g.AddResource("MetaCurrency", 10, "RoomReward") end },
  { expect = 1, info = { name = "Wallet.SpendResource", label = "个人花费", area = "hub", map = "Hub_Main",
      where = "ResourceLogic.lua:SpendResource", desc = "个人购买从本席钱包扣（银池、塔罗、经纪人等）" },
    fn = function() g.SpendResource("MetaCurrency", 5, "WeaponShop") end },
  { expect = 2, info = { name = "Wallet.StoryKey", label = "获得剧情钥匙", area = "run", map = "I_Boss01",
      where = "PresentationBiomeI.lua:1156", desc = "矛之精华进世界库存（D058-1），任一席读到同一份" },
    fn = function() g.AddResource("HadesSpearPoints", 1, "HadesSpear") end },
  { expect = nil, info = { name = "Drop.BossMaterial", label = "领 Boss 材料", area = "combat", map = "F_Boss01",
      where = "InteractLogic.lua:979 UseConsumableItem", desc = "守卫材料：每席在自己上下文里用原版 UseConsumableItem 领一份（D058-3）" },
    fn = function() g.UseConsumableItem(item("MixerFBossDrop", 501), {}, hero) end },
  -- Fence demonstration (D071 supplement): a write to an enemy's effect state
  -- read by a later action is a read-after-write dependency.
  { expect = 3, info = { name = "Demo.ApplyVulnerable", label = "示例：施加易伤", area = "combat", map = "F_Boss01",
      where = "（示例）", desc = "示例：在敌人效果状态上写入（叠层/易伤）" },
    fn = function() local e = Trace.unit(T, enemy, "Unit.Brawler"); e.ActiveEffects.Vulnerable = 1 end },
  { expect = 3, info = { name = "Demo.ReadVulnerable", label = "示例：读易伤结算伤害", area = "combat", map = "F_Boss01",
      where = "（示例）", desc = "示例：伤害结算读敌人效果状态并扣血" },
    fn = function()
      local e = Trace.unit(T, enemy, "Unit.Brawler")
      local mult = e.ActiveEffects.Vulnerable and 1.5 or 1
      e.Health = (e.Health or 100) - 10 * mult
    end },
  -- D078: a retail presentation function writes no state key (presentationOnly).
  { expect = 1, presentation = true, info = { name = "Present.ResourceGain", label = "资源获得演出", area = "combat", map = "F_Boss01",
      where = "ResourcePresentation.lua:459 ResourceGainPresentation", desc = "资源获得的飞字与图标演出：只演出，不写状态（D078）" },
    fn = function() stockResourceGainPresentation("MixerFBoss", 1, { SkipOverheadText = true, PresentationDelay = 0.5 }) end },
}
local failures = 0
for _, case in ipairs(cases) do
  local _, ok, err = Trace.run(T, case.info, case.fn)
  if not ok then failures = failures + 1; print("ERROR " .. case.info.name .. ": " .. tostring(err)) end
end
Trace.uninstall(T)

local doc = Trace.document(T, "perseat tools/research/seat_trace.lua (retail Content/Scripts, stock world)", {
  segments = {
    { name = "Hub_Main", label = "十字路口", desc = "非战斗区（D068 本地模式）" },
    { name = "F_Boss01", label = "赫卡忒守卫房", desc = "战斗房：结束即同步点" },
    { name = "I_Boss01", label = "克洛诺斯守卫房", desc = "战斗房" },
  },
  barriers = {
    { name = "RoomEnd.F_Boss01", label = "战斗房结束", desc = "全员归约到权威状态后出门（D067/D072）",
      where = "RoomLogic.lua:CheckRoomExitsReady", actions = { "Drop.BossMaterial", "Wallet.AddResource" }, segments = { "F_Boss01" } },
  },
})
for i, a in ipairs(doc.actions) do
  local expect = cases[i].expect
  local w = {}
  for _, x in ipairs(a.writes) do w[#w + 1] = x.table .. "." .. x.key .. "(" .. tostring(x.part) .. (x.merge and ("/" .. x.merge) or "") .. ")" end
  print(("%-22s class=%d presentationOnly=%s fixedWait=%s eventWait=%s writes=%s"):format(a.name, a.class,
    tostring(a.presentationOnly), tostring(a.fixedWait), #a.eventWait > 0 and table.concat(a.eventWait, ",") or "none", table.concat(w, " ")))
  if check and expect and a.class ~= expect then failures = failures + 1; print("  expected class " .. expect) end
  if check and (cases[i].presentation == true) ~= (a.presentationOnly == true) then
    failures = failures + 1; print("  expected presentationOnly=" .. tostring(cases[i].presentation == true))
  end
end
print(("fences=%d"):format(#doc.fences))
if check and #doc.fences < 1 then failures = failures + 1; print("expected the demo fence") end
local text = Trace.encodeJson(doc)
if check then
  -- --check does not write: it compares with the committed file.
  local f = io.open(out, "rb")
  local disk = f and f:read("*a") or ""
  if f then f:close() end
  if disk:gsub("\r", "") ~= text then failures = failures + 1; print("CHECK " .. out .. " differs; rerun without --check")
  else print("CHECK " .. out .. " up to date") end
else
  local f = assert(io.open(out, "wb"))
  f:write(text)
  f:close()
  print("wrote " .. out)
end
os.exit(failures == 0 and 0 or 1)
