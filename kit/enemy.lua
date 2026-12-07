-- Centralized test kit (D029; installed as kit/enemy.lua, never part of the
-- release mod src/): monster lock / unlock / spawn / readback helpers for
-- deterministic multi-seat combat testing across normal enemies, shielded/elite
-- enemies, and multi-stage bosses:
--   enemy list
--   enemy lock [all|<id>|<Name>] [x=<x>,y=<y>] [hp=<n>] [armor=<n>] [shields=<n>] [lockstage]
--   enemy unlock [all|<id>|<Name>]
--   enemy spawn <EnemyName> [locked] [x=<x>,y=<y>] [hp=<n>] [armor=<n>] [shields=<n>] [lockstage]

local Session = import("protocol/session.lua")
local Messages = import("protocol/messages.lua")
local SeatConfig = import("multiplayer/seat_config.lua")

local Enemy = {}
local Game = {}
Enemy.methods = Game

local function stockId(value)
  return Messages.validTick(value) and value > 0
end

local function groupIds(name)
  local fn = rom and rom.game and rom.game.GetIds
  if type(fn) ~= "function" then return nil end
  local ok, ids = pcall(fn, { Name = name })
  if not ok or type(ids) ~= "table" then return nil end
  local members = {}
  for _, id in ipairs(ids) do
    if stockId(id) then members[id] = true end
  end
  return members
end

local function request(words)
  local req = words[#words] and words[#words]:match("^req=([%w_%-]+)$")
  local out = {}
  for i = 1, req and #words - 1 or #words do out[i] = words[i] end
  return out, req and (" req=" .. req) or ""
end

local function collectLiveRoomEnemies(self, selector)
  local g = rom.game
  local active = type(g.ActiveEnemies) == "table" and g.ActiveEnemies or {}
  local enemyTeam = groupIds("EnemyTeam")
  local wantId = tonumber(selector)
  local list = {}
  for id, unit in pairs(active) do
    if type(unit) == "table" and type(id) == "number" and unit.ObjectId == id and not unit.IsDead
      and self:SeatOfHero(unit) == nil and not tostring(unit.Name or ""):match("^NPC_") then
      local isAmbientOrProp = (unit.Name == "ShadeMerc" or unit.Charmed == true or unit.AlwaysTraitor == true
        or unit.TrainingTarget == true or (tonumber(unit.MaxHealth) or 0) <= 0
        or (enemyTeam ~= nil and not enemyTeam[id]))
      if ((selector == nil or selector == "" or selector == "all") and not isAmbientOrProp)
        or id == wantId or tostring(unit.Name) == selector then
        list[#list + 1] = unit
      end
    end
  end
  table.sort(list, function(a, b) return a.ObjectId < b.ObjectId end)
  return list
end

function Game:ListRoomEnemies()
  local list = collectLiveRoomEnemies(self, "all")
  local locked = self.lockedEnemies or {}
  local rows = {}
  for _, u in ipairs(list) do
    local x, y = self:location(u.ObjectId)
    local rec = locked[u.ObjectId]
    rows[#rows + 1] = ("enemy id=%d name=%s hp=%.0f/%.0f armor=%.0f shields=%d x=%s y=%s locked=%s aiDisabled=%s"):format(
      u.ObjectId, tostring(u.Name),
      tonumber(u.Health) or 0, tonumber(u.MaxHealth) or 0,
      tonumber(u.HealthBuffer) or 0, tonumber(u.HitShields) or 0,
      x and ("%.0f"):format(x) or "none", y and ("%.0f"):format(y) or "none",
      tostring(rec ~= nil), tostring(u.AIDisabled == true))
  end
  return list, rows
end

function Game:LockRoomEnemies(selector, opts)
  opts = type(opts) == "table" and opts or {}
  local g = rom.game
  local list = collectLiveRoomEnemies(self, selector or "all")
  if #list == 0 then return nil, "no_matching_live_enemies" end
  self.lockedEnemies = self.lockedEnemies or {}
  local out = {}
  for _, unit in ipairs(list) do
    local id = unit.ObjectId
    if opts.x ~= nil and opts.y ~= nil and type(g.Teleport) == "function" then
      pcall(g.Teleport, { Id = id, OffsetX = opts.x, OffsetY = opts.y })
    end
    local lx, ly = self:location(id)
    lx = opts.x or lx
    ly = opts.y or ly
    local rec = self.lockedEnemies[id]
    if not rec then
      rec = {
        id = id,
        unit = unit,
        room = self.roomLoad,
        origAIDisabled = unit.AIDisabled,
        origDisableReady = unit.DisableAIWhenReady,
        origOnDamagedFn = unit.OnDamagedFunctionName,
        origOnDamagedFns = unit.OnDamagedFunctions,
        origOnDamagedFnNames = unit.OnDamagedFunctionNames,
        origOnDamagedEvents = unit.OnDamagedEvents,
        origOnDamagedProj = unit.OnDamagedFireProjectiles,
        origBlockDumbFire = unit.ProjectileBlockDumbFireWeapons,
        origRetreat = unit.RetreatAfterHit,
        origStageEndThreshold = unit.AIEndHealthThreshold,
      }
      self.lockedEnemies[id] = rec
    end
    rec.room = self.roomLoad
    rec.x, rec.y = lx, ly
    rec.lockStage = rec.lockStage or (opts.lockStage == true)

    unit.AIDisabled = true
    unit.DisableAIWhenReady = true
    unit.OnDamagedFunctionName = nil
    unit.OnDamagedFunctions = nil
    unit.OnDamagedFunctionNames = nil
    unit.OnDamagedEvents = nil
    unit.OnDamagedFireProjectiles = nil
    unit.ProjectileBlockDumbFireWeapons = nil
    unit.RetreatAfterHit = nil
    if rec.lockStage then
      unit.AIEndHealthThreshold = nil
    end

    if unit.AIThreadName and type(g.killTaggedThreads) == "function" then
      pcall(g.killTaggedThreads, unit.AIThreadName)
    end
    if unit.AINotifyName and type(g.killWaitUntilThreads) == "function" then
      pcall(g.killWaitUntilThreads, unit.AINotifyName)
    end
    local dumbThread = unit.DumbFireThreadName or ("DumbFireThreadName" .. tostring(id))
    if type(g.killTaggedThreads) == "function" then
      pcall(g.killTaggedThreads, dumbThread)
    end
    if type(g.killWaitUntilThreads) == "function" then
      pcall(g.killWaitUntilThreads, dumbThread)
    end
    if type(g.ClearWeaponFireRequests) == "function" then
      pcall(g.ClearWeaponFireRequests, { Id = id })
    end
    if type(g.CancelWeaponFireRequests) == "function" then
      pcall(g.CancelWeaponFireRequests, { Id = id })
    end
    if type(g.Stop) == "function" then pcall(g.Stop, { Id = id }) end
    if type(g.Halt) == "function" then pcall(g.Halt, { Id = id }) end
    if type(g.SetThingProperty) == "function" then
      pcall(g.SetThingProperty, { DestinationId = id, Property = "ImmuneToForce", Value = true })
      pcall(g.SetThingProperty, { DestinationId = id, Property = "Grip", Value = 999999 })
    end
    if type(g.SetUnitProperty) == "function" then
      pcall(g.SetUnitProperty, { DestinationId = id, Property = "Speed", Value = 0 })
    end
    if type(opts.hp) == "number" and opts.hp > 0 then
      unit.Health = opts.hp
      unit.MaxHealth = math.max(tonumber(unit.MaxHealth) or opts.hp, opts.hp)
    end
    if type(opts.armor) == "number" and opts.armor >= 0 then
      unit.HealthBuffer = opts.armor
      unit.MaxHealthBuffer = math.max(tonumber(unit.MaxHealthBuffer) or opts.armor, opts.armor)
    end
    if type(opts.shields) == "number" and opts.shields >= 0 then
      unit.HitShields = math.floor(opts.shields)
    end
    out[#out + 1] = ("%d:%s@%s,%s(hp=%.0f/%.0f)"):format(
      id, tostring(unit.Name),
      lx and ("%.0f"):format(lx) or "?", ly and ("%.0f"):format(ly) or "?",
      tonumber(unit.Health) or 0, tonumber(unit.MaxHealth) or 0)
  end
  return out
end

function Game:UnlockRoomEnemies(selector)
  local g = rom.game
  local locked = self.lockedEnemies or {}
  local wantId = tonumber(selector)
  local unlocked = {}
  for id, rec in pairs(locked) do
    local u = rec.unit
    local match = (selector == nil or selector == "" or selector == "all"
      or id == wantId or (type(u) == "table" and tostring(u.Name) == selector))
    if match then
      if type(u) == "table" then
        u.AIDisabled = rec.origAIDisabled or false
        u.DisableAIWhenReady = rec.origDisableReady or false
        u.OnDamagedFunctionName = rec.origOnDamagedFn
        u.OnDamagedFunctions = rec.origOnDamagedFns
        u.OnDamagedFunctionNames = rec.origOnDamagedFnNames
        u.OnDamagedEvents = rec.origOnDamagedEvents
        u.OnDamagedFireProjectiles = rec.origOnDamagedProj
        u.ProjectileBlockDumbFireWeapons = rec.origBlockDumbFire
        u.RetreatAfterHit = rec.origRetreat
        if rec.lockStage then
          u.AIEndHealthThreshold = rec.origStageEndThreshold
        end
        if not u.IsDead then
          if type(g.SetThingProperty) == "function" then
            pcall(g.SetThingProperty, { DestinationId = id, Property = "ImmuneToForce", Value = false })
            pcall(g.SetThingProperty, { DestinationId = id, Property = "Grip", Value = "Default" })
          end
          if type(g.SetUnitProperty) == "function" then
            pcall(g.SetUnitProperty, { DestinationId = id, Property = "Speed", Value = "Default" })
          end
        end
      end
      locked[id] = nil
      unlocked[#unlocked + 1] = tostring(id)
    end
  end
  table.sort(unlocked)
  return unlocked
end

function Game:SpawnTestEnemy(enemyName, opts)
  opts = type(opts) == "table" and opts or {}
  local g = rom.game
  local run = g.CurrentRun
  local hero = self:Representative()
  if type(run) ~= "table" or type(hero) ~= "table" or not hero.ObjectId then
    return nil, "no_active_run_hero"
  end
  local enemyData = type(g.EnemyData) == "table" and g.EnemyData[enemyName] or nil
  if type(enemyData) ~= "table" then
    return nil, "unknown_enemy:" .. tostring(enemyName)
  end
  if type(g.LoadPackages) == "function" then
    pcall(g.LoadPackages, { Name = enemyName })
    if enemyData.LoadPackages then
      pcall(g.LoadPackages, { Names = enemyData.LoadPackages })
    end
  end
  local newEnemy = g.DeepCopyTable(enemyData)
  if opts.locked then
    newEnemy.DisableAIWhenReady = true
    newEnemy.AIDisabled = true
  end
  newEnemy.BlocksLootInteraction = false
  local hx, hy = self:location(hero.ObjectId)
  local ox = (opts.x and hx) and (opts.x - hx) or 180
  local oy = (opts.y and hy) and (opts.y - hy) or 0
  newEnemy.ObjectId = g.SpawnUnit({
    Name = enemyData.Name,
    Group = "Standing",
    DestinationId = hero.ObjectId,
    OffsetX = ox,
    OffsetY = oy,
  })
  if not newEnemy.ObjectId or newEnemy.ObjectId <= 0 then
    return nil, "spawn_unit_failed"
  end
  newEnemy.OccupyingSpawnPointId = hero.ObjectId
  g.SetupUnit(newEnemy, run, {
    Silent = true,
    SkipPresentation = true,
    SkipAISetup = opts.locked == true,
    IgnoreAI = opts.locked == true,
  })
  newEnemy.ActivationFinished = true
  newEnemy.InvulnerableFlags = {}
  newEnemy.IgnoreDamage = nil
  if type(g.SetVulnerable) == "function" then
    pcall(g.SetVulnerable, { Id = newEnemy.ObjectId })
  end
  if type(g.AddToGroup) == "function" then
    pcall(g.AddToGroup, { Id = newEnemy.ObjectId, Name = "EnemyTeam" })
  end
  if opts.x and opts.y and type(g.Teleport) == "function" then
    pcall(g.Teleport, { Id = newEnemy.ObjectId, OffsetX = opts.x, OffsetY = opts.y })
  end
  if type(opts.hp) == "number" and opts.hp > 0 then
    newEnemy.MaxHealth = opts.hp
    newEnemy.Health = opts.hp
  end
  if type(opts.armor) == "number" and opts.armor >= 0 then
    newEnemy.MaxHealthBuffer = opts.armor
    newEnemy.HealthBuffer = opts.armor
  end
  if type(opts.shields) == "number" and opts.shields >= 0 then
    newEnemy.HitShields = math.floor(opts.shields)
  end
  if opts.locked then
    self:LockRoomEnemies(tostring(newEnemy.ObjectId), opts)
  end
  local sx, sy = self:location(newEnemy.ObjectId)
  return ("id=%d name=%s hp=%.0f/%.0f armor=%.0f shields=%d x=%s y=%s locked=%s"):format(
    newEnemy.ObjectId, tostring(newEnemy.Name),
    tonumber(newEnemy.Health) or 0, tonumber(newEnemy.MaxHealth) or 0,
    tonumber(newEnemy.HealthBuffer) or 0, tonumber(newEnemy.HitShields) or 0,
    sx and ("%.0f"):format(sx) or "?", sy and ("%.0f"):format(sy) or "?",
    tostring(opts.locked == true))
end

function Game:UpdateLockedEnemies()
  local locked = self.lockedEnemies
  if type(locked) ~= "table" or next(locked) == nil then return end
  local g = rom.game
  local active = type(g.ActiveEnemies) == "table" and g.ActiveEnemies or nil
  for id, rec in pairs(locked) do
    local u = rec.unit
    if rec.room ~= self.roomLoad or not active or active[id] ~= u or type(u) ~= "table" or u.IsDead then
      locked[id] = nil
    else
      u.AIDisabled = true
      u.DisableAIWhenReady = true
      if rec.lockStage then
        u.AIEndHealthThreshold = nil
      end
      if rec.x ~= nil and rec.y ~= nil then
        local cx, cy = self:location(id)
        if cx and cy then
          local dx, dy = cx - rec.x, cy - rec.y
          if (dx * dx + dy * dy) > 1.0 then
            if type(g.Halt) == "function" then pcall(g.Halt, { Id = id }) end
            if type(g.Stop) == "function" then pcall(g.Stop, { Id = id }) end
            if type(g.Teleport) == "function" then pcall(g.Teleport, { Id = id, OffsetX = rec.x, OffsetY = rec.y }) end
          end
        end
      end
    end
  end
end

local function parseEnemyKvOpts(words, startIdx)
  local opts = {}
  for i = startIdx, #words do
    local tok = words[i]
    if tok == "locked" then
      opts.locked = true
    elseif tok == "lockstage" then
      opts.lockStage = true
    else
      local mx, my = tok:match("^x=(%-?%d+%.?%d*),y=(%-?%d+%.?%d*)$")
      if not mx then
        mx, my = tok:match("^x=(%-?%d+%.?%d*),(%-?%d+%.?%d*)$")
      end
      if mx and my then
        opts.x, opts.y = tonumber(mx), tonumber(my)
      else
        local mhp = tok:match("^hp=(%d+%.?%d*)$")
        local mar = tok:match("^armor=(%d+%.?%d*)$")
        local msh = tok:match("^shields=(%d+)$")
        if mhp then
          opts.hp = tonumber(mhp)
        elseif mar then
          opts.armor = tonumber(mar)
        elseif msh then
          opts.shields = tonumber(msh)
        else
          return nil, "bad_option:" .. tostring(tok)
        end
      end
    end
  end
  return opts
end

function Enemy.enemy(console, words, handlers)
  local tail
  words, tail = request(words)
  local game = handlers.game
  if not Session.isAuthority(console.session) or not game then
    return "ERR enemy requires local authority" .. tail
  end
  local sub = words[2] or "list"
  if sub == "list" and #words <= 2 then
    local list, rows = game:ListRoomEnemies()
    local headLine = ("OK enemy list count=%d%s"):format(#list, tail)
    if #rows == 0 then return headLine end
    return headLine .. "\n  " .. table.concat(rows, "\n  ")
  end
  if sub == "lock" then
    local sel = words[3]
    local optStart = 4
    if sel == nil or sel == "lockstage" or sel:find("=", 1, true) ~= nil then
      sel = "all"
      optStart = 3
    end
    local opts, err = parseEnemyKvOpts(words, optStart)
    if not opts then return "ERR enemy lock " .. tostring(err) .. tail end
    local res, why = game:LockRoomEnemies(sel, opts)
    if not res then return "ERR enemy lock " .. tostring(why) .. tail end
    return "OK enemy lock count=" .. tostring(#res) .. " " .. table.concat(res, " ") .. tail
  end
  if sub == "unlock" and #words <= 3 then
    local res = game:UnlockRoomEnemies(words[3] or "all")
    return "OK enemy unlock count=" .. tostring(#res) .. " ids=" .. (#res > 0 and table.concat(res, ",") or "none") .. tail
  end
  if sub == "spawn" and #words >= 3 and SeatConfig.validName(words[3]) then
    local opts, err = parseEnemyKvOpts(words, 4)
    if not opts then return "ERR enemy spawn " .. tostring(err) .. tail end
    local okCall, res, why = pcall(game.SpawnTestEnemy, game, words[3], opts)
    if not okCall or not res then
      return "ERR enemy spawn " .. tostring(why or res):gsub("%s+", "_") .. tail
    end
    return "OK enemy spawn " .. res .. tail
  end
  return "ERR usage: enemy list | enemy lock [all|<id>|<Name>] [x=<x>,y=<y>] [hp=<n>] [armor=<n>] [shields=<n>] [lockstage] | enemy unlock [all|<id>|<Name>] | enemy spawn <EnemyName> [locked] [x=<x>,y=<y>] [hp=<n>] [armor=<n>] [shields=<n>] [lockstage]" .. tail
end

return Enemy
