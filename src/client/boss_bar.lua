-- Guardian / boss health bar presentation in a guest window (D041, D065, D078, D102).
--
-- Driven per frame from snap2 room.boss. Constructs a read-only display proxy
-- (never inserted into g.ActiveEnemies, preserving D040) and invokes retail
-- CreateBossHealthBar / UpdateHealthBar (or UpdateBossHealthBar) /
-- RemoveEnemyHealthBar directly inside coroutine-scoped hooks so guests get
-- authentic slow yellow falloff, scorch bars, hit-shield pips, and armor icons.

local Text = import("ui/text.lua")
local UiHelper = import("client/ui_helper.lua")
local present = UiHelper.present

local BossBar = {}

function BossBar.new()
  return { inst = nil, bars = {}, order = {}, created = 0, destroyed = 0, errors = 0, shown = false, native = false }
end

-- Subtitle text helper for phase / stage / armor / hit shields / impervious (D065).
function BossBar.subtitle(bar)
  local parts = {}
  if bar.phs and bar.phs > 1 and bar.ph then
    parts[#parts + 1] = Text.get("boss.phase", bar.ph, bar.phs)
  elseif bar.sts and bar.sts > 1 and bar.st then
    parts[#parts + 1] = Text.get("boss.stage", bar.st, bar.sts)
  end
  if bar.arm and bar.arm > 0 then
    parts[#parts + 1] = Text.get("boss.armor", math.ceil(bar.arm))
  end
  if bar.sh and bar.sh > 0 then
    parts[#parts + 1] = Text.get("boss.shields", bar.sh)
  end
  if bar.inv then
    parts[#parts + 1] = Text.get("boss.invulnerable")
  end
  if #parts == 0 then return nil end
  return table.concat(parts, Text.get("boss.separator"))
end

local function ensureTables(g)
  g.ScreenAnchors = type(g.ScreenAnchors) == "table" and g.ScreenAnchors or {}
  g.ScreenAnchors.BossHealthTitles = type(g.ScreenAnchors.BossHealthTitles) == "table" and g.ScreenAnchors.BossHealthTitles or {}
  g.EnemyHealthDisplayAnchors = type(g.EnemyHealthDisplayAnchors) == "table" and g.EnemyHealthDisplayAnchors or {}
  g.CombatPresentationDeferredHealthBars = type(g.CombatPresentationDeferredHealthBars) == "table" and g.CombatPresentationDeferredHealthBars or {}
  g.CurrentRun = type(g.CurrentRun) == "table" and g.CurrentRun or {}
  g.CurrentRun.CurrentRoom = type(g.CurrentRun.CurrentRoom) == "table" and g.CurrentRun.CurrentRoom or {}
  g.CurrentRun.BossHealthBarRecord = type(g.CurrentRun.BossHealthBarRecord) == "table" and g.CurrentRun.BossHealthBarRecord or {}
end

local function destroyEntry(state, g, entry)
  if not entry then return end
  local proxy = entry.proxy
  local key = entry.id
  if type(g) == "table" then
    if type(g.killTaggedThreads) == "function" then
      pcall(g.killTaggedThreads, "EnemyHealthBarFalloff" .. tostring(key))
    end
    if type(g.CombatPresentationDeferredHealthBars) == "table" then
      g.CombatPresentationDeferredHealthBars[key] = nil
    end
    if proxy and type(g.RemoveEnemyHealthBar) == "function" then
      proxy.IsDead = true
      UiHelper.runScoped(g, {
        wait = false,
        waitUnmodified = false,
        Destroy = function(nextFn, args, ...)
          if type(args) == "table" then
            if type(args.Id) == "number" then state.destroyed = state.destroyed + 1 end
            if type(args.Ids) == "table" then state.destroyed = state.destroyed + #args.Ids end
          end
          return nextFn(args, ...)
        end,
      }, function()
        g.RemoveEnemyHealthBar(proxy)
      end)
    else
      local anchors = type(g.EnemyHealthDisplayAnchors) == "table" and g.EnemyHealthDisplayAnchors or {}
      for _, suffix in ipairs({ "", "back", "falloff", "health", "armorIcon", "vulnerabilityIndicator" }) do
        local id = anchors[suffix == "" and key or (key .. suffix)]
        if UiHelper.destroyId(g, id) then state.destroyed = state.destroyed + 1 end
        anchors[suffix == "" and key or (key .. suffix)] = nil
      end
      if proxy and proxy.ScorchHealthBarId then
        if UiHelper.destroyId(g, proxy.ScorchHealthBarId) then state.destroyed = state.destroyed + 1 end
        proxy.ScorchHealthBarId = nil
      end
      if type(anchors[key .. "shieldIcons"]) == "table" then
        for _, id in pairs(anchors[key .. "shieldIcons"]) do
          if UiHelper.destroyId(g, id) then state.destroyed = state.destroyed + 1 end
        end
        anchors[key .. "shieldIcons"] = nil
      end
    end
    if type(g.ScreenAnchors) == "table" and type(g.ScreenAnchors.BossHealthTitles) == "table" then
      g.ScreenAnchors.BossHealthTitles[key] = nil
    end
  end
end

function BossBar.clear(state, g)
  for _, entry in pairs(state.bars or {}) do destroyEntry(state, g, entry) end
  state.bars, state.order, state.shown, state.native = {}, {}, false, false
end

local function makeProxy(bar)
  return {
    ObjectId = bar.id,
    Name = bar.name,
    HealthBarTextId = bar.name,
    UseBossHealthBar = true,
    Health = bar.hp or 0,
    MaxHealth = math.max(1, bar.mhp or 1),
    HealthBuffer = bar.arm or 0,
    MaxHealthBuffer = bar.marm or 0,
    HitShields = bar.sh or 0,
    MaxHitShields = bar.sh or 0,
    IsDead = false,
  }
end

local function createNativeEntry(state, g, bar, total)
  ensureTables(g)
  local proxy = makeProxy(bar)
  local enc = g.CurrentRun.CurrentRoom.Encounter
  local savedGroup = type(enc) == "table" and enc.UseGroupHealthBar or nil
  if type(enc) == "table" then enc.UseGroupHealthBar = nil end

  local ok, err = UiHelper.runScoped(g, {
    GetNumBossHealthBars = function() return total end,
    CreateScreenObstacle = function(nextFn, args, ...)
      local id = nextFn(args, ...)
      if type(id) == "number" and id > 0 then state.created = state.created + 1 end
      return id
    end,
    SpawnObstacle = function(nextFn, args, ...)
      if type(args) == "table" and args.H2TView == nil then args.H2TView = true end
      local id = nextFn(args, ...)
      if type(id) == "number" and id > 0 then state.created = state.created + 1 end
      return id
    end,
  }, function()
    g.CreateBossHealthBar(proxy)
  end)

  if type(enc) == "table" then enc.UseGroupHealthBar = savedGroup end
  if not ok then error(err, 0) end

  local anchors = g.EnemyHealthDisplayAnchors or {}
  local back = anchors[bar.id .. "back"] or (g.ScreenAnchors.BossHealthTitles and g.ScreenAnchors.BossHealthTitles[bar.id])
  return {
    id = bar.id, name = bar.name, total = total, proxy = proxy, native = true,
    back = back, fill = anchors[bar.id], falloff = anchors[bar.id .. "falloff"],
    hp = bar.hp, mhp = bar.mhp, arm = bar.arm, marm = bar.marm, sh = bar.sh,
    st = bar.st, sts = bar.sts, ph = bar.ph, phs = bar.phs, inv = bar.inv,
  }
end

local function syncNativeEntry(state, g, entry, bar)
  local proxy = entry.proxy
  if not proxy then return end
  local prevHp = proxy.Health or 0
  local changed = entry.hp ~= bar.hp or entry.mhp ~= bar.mhp or entry.arm ~= bar.arm
    or entry.marm ~= bar.marm or entry.sh ~= bar.sh or entry.inv ~= bar.inv

  proxy.Health = bar.hp or 0
  proxy.MaxHealth = math.max(1, bar.mhp or 1)
  proxy.HealthBuffer = bar.arm or 0
  proxy.MaxHealthBuffer = bar.marm or 0
  proxy.HitShields = bar.sh or 0
  if (bar.sh or 0) > (proxy.MaxHitShields or 0) then proxy.MaxHitShields = bar.sh end

  entry.hp, entry.mhp, entry.arm, entry.marm, entry.sh = bar.hp, bar.mhp, bar.arm, bar.marm, bar.sh
  entry.st, entry.sts, entry.ph, entry.phs, entry.inv = bar.st, bar.sts, bar.ph, bar.phs, bar.inv

  if not changed then return end
  local updateFn = type(g.UpdateBossHealthBar) == "function" and g.UpdateBossHealthBar
    or (type(g.UpdateHealthBar) == "function" and g.UpdateHealthBar or nil)
  if not updateFn then return end

  local delta = prevHp - (bar.hp or 0)
  UiHelper.runScoped(g, {
    SpawnObstacle = function(nextFn, args, ...)
      if type(args) == "table" and args.H2TView == nil then args.H2TView = true end
      local id = nextFn(args, ...)
      if type(id) == "number" and id > 0 then state.created = state.created + 1 end
      return id
    end,
  }, function()
    updateFn(proxy, delta, { Force = true })
  end)
end

-- Once per frame from newest.room.boss and newest.room.inst.
function BossBar.update(state, g, bossList, inst)
  if state.inst ~= inst then
    BossBar.clear(state, g)
    state.inst = inst
  end
  if type(bossList) ~= "table" or #bossList == 0 then
    if state.shown or next(state.bars) ~= nil then BossBar.clear(state, g) end
    return
  end
  local hasNative = type(g.CreateBossHealthBar) == "function"
  local ok, err = pcall(function()
    local total = #bossList
    local want = {}
    for _, bar in ipairs(bossList) do want[bar.id] = bar end
    for id, entry in pairs(state.bars) do
      local bar = want[id]
      local staleNative = entry.native and entry.back ~= nil and type(g.IdExists) == "function" and not present(g, entry.back)
      if not bar or entry.total ~= total or entry.name ~= bar.name or staleNative then
        destroyEntry(state, g, entry)
        state.bars[id] = nil
      end
    end
    local order = {}
    for _, bar in ipairs(bossList) do
      local entry = state.bars[bar.id]
      if not entry then
        if hasNative then
          entry = createNativeEntry(state, g, bar, total)
        else
          entry = {
            id = bar.id, name = bar.name, total = total, native = false,
            hp = bar.hp, mhp = bar.mhp, arm = bar.arm, marm = bar.marm, sh = bar.sh,
            st = bar.st, sts = bar.sts, ph = bar.ph, phs = bar.phs, inv = bar.inv,
          }
        end
        state.bars[bar.id] = entry
      elseif entry.native then
        syncNativeEntry(state, g, entry, bar)
      else
        entry.hp, entry.mhp, entry.arm, entry.marm, entry.sh = bar.hp, bar.mhp, bar.arm, bar.marm, bar.sh
        entry.st, entry.sts, entry.ph, entry.phs, entry.inv = bar.st, bar.sts, bar.ph, bar.phs, bar.inv
      end
      if entry then order[#order + 1] = bar.id end
    end
    state.order = order
    state.native = hasNative
  end)
  if not ok then state.errors, state.error = state.errors + 1, tostring(err) end
  state.shown = ok and #(state.order or {}) > 0
end

function BossBar.summary(state)
  if not state or not state.shown or #(state.order or {}) == 0 then return "none" end
  local parts = {}
  for _, id in ipairs(state.order) do
    local e = state.bars[id]
    if e then
      local s = ("%s:%d/%d"):format(tostring(e.name), math.floor((e.hp or 0) + 0.5), math.floor((e.mhp or 0) + 0.5))
      if e.ph and e.phs then s = s .. (":p%d/%d"):format(e.ph, e.phs)
      elseif e.st and e.sts then s = s .. (":s%d/%d"):format(e.st, e.sts) end
      parts[#parts + 1] = s
    end
  end
  return #parts > 0 and table.concat(parts, ",") or "none"
end

function BossBar.lines(state, g, lines)
  local alive = 0
  for _, e in pairs(state and state.bars or {}) do
    if present(g, e.back) then alive = alive + 1 end
  end
  lines[#lines + 1] = ("bossBar shown=%s count=%d alive=%d bars=%s created=%d destroyed=%d errors=%d error=%s"):format(
    tostring(state and state.shown == true), state and #(state.order or {}) or 0, alive,
    BossBar.summary(state), state and state.created or 0, state and state.destroyed or 0,
    state and state.errors or 0, state and state.error and state.error:gsub("%s", "_"):sub(1, 120) or "none")
end

return BossBar
