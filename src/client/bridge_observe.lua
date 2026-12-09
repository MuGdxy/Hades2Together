-- Pure-player observation builder, Crossroads interactable scanner, and local
-- terrain nav-grid baker for AgentBridge (D107 / D135).

local okCfg, Config = pcall(import, "config.lua")
Config = (okCfg and type(Config) == "table") and Config or nil
local BridgeIo = import("client/bridge_io.lua")
local BridgeUi = import("client/bridge_ui.lua")

local isFinite = BridgeIo.isFinite
local arr = BridgeIo.arr
local readFile = BridgeIo.readFile
local atomicWrite = BridgeIo.atomicWrite
local listActiveScreens = BridgeUi.listActiveScreens
local inspectDialogueUi = BridgeUi.inspectDialogueUi
local inspectActiveScreen = BridgeUi.inspectActiveScreen

local function schemaDefault(key, fallback)
  local spec = Config and type(Config.SCHEMA) == "table" and Config.SCHEMA[key]
  if type(spec) == "table" and type(spec.default) == "number" then return spec.default end
  return fallback
end

local function resolveCfg(cfgTable, key, override, fallback)
  if Config and type(Config.resolve) == "function" then
    local val = Config.resolve(cfgTable, key, override)
    if type(val) == "number" then return val end
  end
  if type(override) == "number" then return override end
  if type(cfgTable) == "table" and type(cfgTable[key]) == "number" then return cfgTable[key] end
  return schemaDefault(key, fallback)
end

local BridgeObserve = {}

local function displayNameOf(g, key)
  if type(key) ~= "string" or key == "" then return nil end
  if type(g) == "table" and type(g.GetDisplayName) == "function" then
    local ok, txt = pcall(g.GetDisplayName, { Text = key })
    if ok and type(txt) == "string" and txt ~= "" and txt ~= key then return txt end
  end
  return nil
end

local function readActiveObjectives(g)
  local list = {}
  if type(g) ~= "table" or type(g.ScreenState) ~= "table" or type(g.ScreenState.ActiveObjectives) ~= "table" then
    return list
  end
  local active = g.ScreenState.ActiveObjectives
  local setName = type(g.GameState) == "table" and type(g.GameState.ActiveObjectiveSet) == "string"
    and g.GameState.ActiveObjectiveSet or nil
  local swaps = type(g.SessionState) == "table" and type(g.SessionState.ObjectiveSwaps) == "table"
    and g.SessionState.ObjectiveSwaps or nil

  local ordered, seen = {}, {}
  if setName and type(g.ObjectiveSetData) == "table" and type(g.ObjectiveSetData[setName]) == "table" then
    local setData = g.ObjectiveSetData[setName]
    local stepIdx = type(setData.ObjectiveIndex) == "number" and setData.ObjectiveIndex or 1
    local stepList = type(setData.Objectives) == "table" and setData.Objectives[stepIdx] or nil
    if type(stepList) == "table" then
      for _, name in ipairs(stepList) do
        if type(name) == "string" and type(active[name]) == "table" and not seen[name] then
          seen[name] = true
          ordered[#ordered + 1] = name
        end
      end
    end
  end
  local extra = {}
  for name, obj in pairs(active) do
    if type(name) == "string" and type(obj) == "table" and not seen[name] then
      extra[#extra + 1] = name
    end
  end
  table.sort(extra)
  for _, name in ipairs(extra) do ordered[#ordered + 1] = name end

  for _, name in ipairs(ordered) do
    local obj = active[name]
    if type(obj) == "table" then
      local descKey = (swaps and type(swaps[name]) == "string" and swaps[name])
        or (type(obj.Description) == "string" and obj.Description ~= "" and obj.Description)
        or (type(obj.Name) == "string" and obj.Name ~= "" and obj.Name)
        or name
      local status = type(obj.Status) == "string" and obj.Status ~= "" and obj.Status or "Active"
      list[#list + 1] = {
        name = name,
        set = setName,
        text = displayNameOf(g, descKey) or descKey,
        status = status,
        goal = isFinite(obj.GoalValue) and obj.GoalValue or nil,
      }
      if #list >= 16 then break end
    end
  end
  return list
end

local function normalizeBlockReasons(blk)
  local out, seen = {}, {}
  local function add(r)
    if type(r) == "string" and r ~= "" and not seen[r] then
      seen[r] = true
      out[#out + 1] = r
    end
  end
  if type(blk) == "string" then
    add(blk)
  elseif type(blk) == "table" then
    for _, v in ipairs(blk) do add(v) end
    for k, v in pairs(blk) do
      if type(k) == "string" and v == true then add(k) end
    end
  end
  table.sort(out)
  return out
end

local function hasReason(list, target)
  for _, r in ipairs(list) do
    if r == target then return true end
  end
  return false
end

local atan2 = math.atan2 or math.atan

local function round1(v)
  if not isFinite(v) then return nil end
  local r = math.floor(v * 10 + 0.5) / 10
  return r == 0 and 0 or r
end

local function compassDir(vx, vy)
  local angle = math.deg(atan2(-vy, vx)) % 360
  if angle < 22.5 or angle >= 337.5 then return "E"
  elseif angle < 67.5 then return "NE"
  elseif angle < 112.5 then return "N"
  elseif angle < 157.5 then return "NW"
  elseif angle < 202.5 then return "W"
  elseif angle < 247.5 then return "SW"
  elseif angle < 292.5 then return "S"
  else return "SE" end
end

local function sortedTableIds(tbl)
  local keys = {}
  if type(tbl) ~= "table" then return keys end
  for k, v in pairs(tbl) do
    if type(v) == "table" and (type(k) == "number" or type(k) == "string") then
      keys[#keys + 1] = k
    end
  end
  table.sort(keys, function(a, b)
    local ta, tb = type(a), type(b)
    if ta ~= tb then return ta == "number" end
    return a < b
  end)
  return keys
end

local function isDoorFunc(func)
  return func == "DeathAreaSwitchRoom" or func == "UseEscapeDoor" or func == "UseDreamRunDoor"
end

local function hasAlertStatus(statusIcon, canTalk)
  if canTalk then return true end
  if type(statusIcon) ~= "string" then return false end
  return statusIcon:find("WantsToTalk", 1, true) ~= nil
    or statusIcon:find("NewItems", 1, true) ~= nil
    or statusIcon:find("WantsAffection", 1, true) ~= nil
end

local function objLocation(g, id, obj)
  if type(g) == "table" and type(g.GetLocation) == "function" then
    local okLoc, pt = pcall(g.GetLocation, { Id = id })
    if okLoc and type(pt) == "table" then
      local x, y = pt.X or pt.x, pt.Y or pt.y
      if isFinite(x) and isFinite(y) then return x, y end
    end
  end
  if type(obj) == "table" then
    local x, y = obj.LocationX or obj.X or obj.x, obj.LocationY or obj.Y or obj.y
    if isFinite(x) and isFinite(y) then return x, y end
  end
  return nil, nil
end

local function sortAndTruncateInteractables(list, hx, hy, maxCount)
  local refX = isFinite(hx) and hx or 0
  local refY = isFinite(hy) and hy or 0
  for _, item in ipairs(list) do
    if isFinite(item.x) and isFinite(item.y) then
      local dx, dy = item.x - refX, item.y - refY
      item.dist = round1(math.sqrt(dx * dx + dy * dy))
    end
  end
  table.sort(list, function(a, b)
    local da = isFinite(a.dist) and a.dist or math.huge
    local db = isFinite(b.dist) and b.dist or math.huge
    if da ~= db then return da < db end
    return tostring(a.id or a.key or "") < tostring(b.id or b.key or "")
  end)
  while #list > maxCount do list[#list] = nil end
  return list
end

local function scanHubInteractables(g, hx, hy, maxInteractables)
  local interactables, doors, npcs, rewards, shopItems = {}, {}, {}, {}, {}
  if type(g) ~= "table" then
    return interactables, doors, npcs, rewards, shopItems
  end
  local mapState = type(g.MapState) == "table" and g.MapState or {}
  local hasExists = type(g.IdExists) == "function"
  local hasUseable = type(g.IsUseable) == "function"
  local seen = {}

  local function scanTable(tbl, sourceKind)
    for _, oid in ipairs(sortedTableIds(tbl)) do
      local obj = tbl[oid]
      local id = obj.ObjectId or oid
      if not seen[id] and type(obj) == "table" then
        local func = type(obj.OnUsedFunctionName) == "string" and obj.OnUsedFunctionName ~= "" and obj.OnUsedFunctionName or nil
        local eligible = true
        if sourceKind == "enemy" then
          eligible = (obj.IsDead ~= true) and (obj.TrainingTarget == true or func == "UseNPC" or type(obj.NextInteractLines) == "table" or obj.CanReceiveGift == true)
        elseif sourceKind == "obstacle" then
          local hasUseHook = (func ~= nil) or (type(obj.OnUseEvents) == "table") or (type(obj.UseText) == "string" and obj.UseText ~= "")
          eligible = isDoorFunc(func) or hasUseHook
        end
        if eligible then
          local existsOk = true
          if hasExists then
            local okEx, ex = pcall(g.IdExists, { Id = id })
            existsOk = (okEx and ex == true)
          end
          if existsOk then
            local isDoor = (sourceKind == "door") or isDoorFunc(func)
            local isTraining = (sourceKind == "enemy") and (obj.TrainingTarget == true)
            local usable = true
            if hasUseable then
              local okUs, us = pcall(g.IsUseable, { Id = id })
              if okUs and type(us) == "boolean" then usable = us end
            end
            if isDoor or isTraining or usable then
              local dx, dy = objLocation(g, id, obj)
              if isFinite(dx) and isFinite(dy) then
                seen[id] = true
                local kind
                if isDoor then
                  kind = "door"
                elseif sourceKind == "weapon" then
                  kind = "weapon"
                elseif sourceKind == "enemy" then
                  kind = "npc"
                elseif sourceKind == "loot" or func == "UseLoot" or func == "UseConsumableItem" then
                  kind = "reward"
                else
                  kind = "facility"
                end
                local ox = isFinite(obj.InteractOffsetX) and obj.InteractOffsetX or 0
                local oy = isFinite(obj.InteractOffsetY) and obj.InteractOffsetY or 0
                local interactDist = isFinite(obj.InteractDistance) and obj.InteractDistance or 200
                local doorBlocked = (obj.BlockedByNarrative == true) or (obj.ReadyToUse == false)
                local interactable = isDoor and ((not doorBlocked) and usable) or usable
                local statusIcon = type(obj.StatusAnimation) == "string" and obj.StatusAnimation ~= "" and obj.StatusAnimation or nil
                local canTalk = (type(obj.NextInteractLines) == "table")
                local canGift = (obj.CanReceiveGift == true)
                local isTrainingTarget = (sourceKind == "enemy") and (obj.TrainingTarget == true)
                local hasAlert = hasAlertStatus(statusIcon, canTalk)
                local displayName = displayNameOf(g, obj.Name)
                local useText = displayNameOf(g, obj.UseText)
                local typeName = (type(obj.Name) == "string" and obj.Name ~= "" and obj.Name) or func or kind
                local args = type(obj.OnUsedFunctionArgs) == "table" and obj.OnUsedFunctionArgs or {}
                local targetMap = type(args.Name) == "string" and args.Name or nil
                local startingBiome = type(args.StartingBiome) == "string" and args.StartingBiome or nil
                local keyPrefix = kind == "door" and "hubdoor:" or (kind .. ":")
                local stateStr = kind == "door" and (interactable and "unlocked" or "locked") or "available"

                local item = {
                  key = keyPrefix .. tostring(id),
                  id = id,
                  kind = kind,
                  type = typeName,
                  displayName = displayName,
                  useText = useText,
                  func = func,
                  statusIcon = statusIcon,
                  hasAlert = hasAlert,
                  canTalk = canTalk,
                  canGift = canGift,
                  trainingTarget = isTrainingTarget or nil,
                  attackable = isTrainingTarget or nil,
                  hp = isTrainingTarget and isFinite(obj.Health) and obj.Health or nil,
                  maxHp = isTrainingTarget and isFinite(obj.MaxHealth) and obj.MaxHealth or nil,
                  alive = isTrainingTarget and (obj.IsDead ~= true) or nil,
                  targetMap = targetMap,
                  startingBiome = startingBiome,
                  state = stateStr,
                  x = dx,
                  y = dy,
                  useX = dx + ox,
                  useY = dy + oy,
                  interactDistance = interactDist,
                  interactable = interactable,
                }
                interactables[#interactables + 1] = item
                if kind == "door" then
                  doors[#doors + 1] = {
                    key = item.key, id = id, type = typeName,
                    sub = "hub_door", func = func,
                    targetMap = targetMap, startingBiome = startingBiome,
                    state = stateStr,
                    displayName = displayName, useText = useText,
                    statusIcon = statusIcon, hasAlert = hasAlert,
                    x = dx, y = dy, useX = item.useX, useY = item.useY,
                    interactDistance = isFinite(obj.InteractDistance) and obj.InteractDistance or 250,
                    interactable = interactable,
                  }
                elseif kind == "npc" then
                  npcs[#npcs + 1] = {
                    key = item.key, id = id, type = typeName,
                    displayName = displayName, useText = useText,
                    statusIcon = statusIcon, hasAlert = hasAlert,
                    canTalk = canTalk, canGift = canGift,
                    trainingTarget = isTrainingTarget or nil,
                    attackable = isTrainingTarget or nil,
                    hp = item.hp, maxHp = item.maxHp, alive = item.alive,
                    x = dx, y = dy, interactable = interactable,
                  }
                elseif kind == "reward" then
                  rewards[#rewards + 1] = {
                    key = item.key, id = id, type = typeName, sub = kind,
                    displayName = displayName, useText = useText,
                    state = stateStr, x = dx, y = dy,
                    interactDistance = interactDist,
                    interactable = interactable,
                  }
                end
              end
            end
          end
        end
      end
    end
  end

  scanTable(mapState.OfferedExitDoors, "door")
  scanTable(mapState.WeaponKits, "weapon")
  scanTable(g.LootObjects, "loot")
  scanTable(g.ActiveEnemies, "enemy")
  scanTable(mapState.ActiveObstacles, "obstacle")

  sortAndTruncateInteractables(interactables, hx, hy, maxInteractables)
  return interactables, doors, npcs, rewards, shopItems
end

local function resolveDataInteractSpec(g, typeName, objId, defaultDist)
  local dist, ox, oy = nil, nil, nil
  if type(g) == "table" then
    local mapState = type(g.MapState) == "table" and g.MapState or nil
    if mapState and type(objId) == "number" and objId > 0 then
      local liveObj = (type(mapState.OfferedExitDoors) == "table" and mapState.OfferedExitDoors[objId])
        or (type(mapState.ActiveObstacles) == "table" and mapState.ActiveObstacles[objId])
        or nil
      if type(liveObj) == "table" then
        if isFinite(liveObj.InteractDistance) and liveObj.InteractDistance > 0 then dist = liveObj.InteractDistance end
        if isFinite(liveObj.InteractOffsetX) then ox = liveObj.InteractOffsetX end
        if isFinite(liveObj.InteractOffsetY) then oy = liveObj.InteractOffsetY end
      end
    end
    if type(typeName) == "string" and typeName ~= "" then
      for _, tblName in ipairs({ "LootData", "ConsumableData", "ObstacleData", "EnemyData" }) do
        local tbl = g[tblName]
        local entry = type(tbl) == "table" and tbl[typeName] or nil
        if type(entry) == "table" then
          if not dist and isFinite(entry.InteractDistance) and entry.InteractDistance > 0 then
            dist = entry.InteractDistance
          end
          if ox == nil and isFinite(entry.InteractOffsetX) then ox = entry.InteractOffsetX end
          if oy == nil and isFinite(entry.InteractOffsetY) then oy = entry.InteractOffsetY end
          if dist and ox ~= nil and oy ~= nil then break end
        end
      end
    end
  end
  return dist or defaultDist, ox or 0, oy or 0
end

local function buildViewInteractables(g, hx, hy, doors, rewards, shopItems, npcs, maxInteractables)
  local interactables = {}
  local function appendGroup(list, kind)
    for _, item in ipairs(list) do
      if not item.displayName then item.displayName = displayNameOf(g, item.type) end
      local defaultDist = (kind == "door") and 220 or 200
      local specDist, ox, oy = resolveDataInteractSpec(g, item.type, item.id, defaultDist)
      local idist = isFinite(item.interactDistance) and item.interactDistance or specDist
      local ux = isFinite(item.useX) and item.useX or (isFinite(item.x) and (item.x + ox) or item.x)
      local uy = isFinite(item.useY) and item.useY or (isFinite(item.y) and (item.y + oy) or item.y)
      item.interactDistance = idist
      item.useX = ux
      item.useY = uy
      interactables[#interactables + 1] = {
        key = item.key,
        id = item.id,
        kind = kind,
        type = item.type,
        sub = item.sub,
        displayName = item.displayName,
        state = item.state,
        x = item.x,
        y = item.y,
        useX = ux,
        useY = uy,
        interactDistance = idist,
        interactable = item.interactable == true,
      }
    end
  end
  appendGroup(doors, "door")
  appendGroup(rewards, "reward")
  appendGroup(shopItems, "facility")
  appendGroup(npcs, "npc")
  return sortAndTruncateInteractables(interactables, hx, hy, maxInteractables)
end

local function updateAllyMotion(self, seatKey, x, y, mapKey, now, speedEps, fallbackVx, fallbackVy)
  local vx, vy = 0, 0
  if seatKey ~= nil and isFinite(x) and isFinite(y) and type(now) == "number" then
    self.allyMotion = self.allyMotion or {}
    local prev = self.allyMotion[seatKey]
    if prev and prev.map == mapKey and isFinite(prev.x) and isFinite(prev.y) and type(prev.t) == "number" then
      local dt = now - prev.t
      if dt > 0 and dt <= 2.0 then
        vx = (x - prev.x) / dt
        vy = (y - prev.y) / dt
      elseif dt == 0 and isFinite(prev.vx) and isFinite(prev.vy) then
        vx, vy = prev.vx, prev.vy
      end
    elseif isFinite(fallbackVx) and isFinite(fallbackVy) then
      vx, vy = fallbackVx, fallbackVy
    end
    self.allyMotion[seatKey] = { x = x, y = y, t = now, map = mapKey, vx = vx, vy = vy }
  end
  local speed = math.sqrt(vx * vx + vy * vy)
  local moving = speed >= speedEps
  local moveDir = moving and compassDir(vx, vy) or "idle"
  return round1(vx) or 0, round1(vy) or 0, round1(speed) or 0, moving, moveDir
end

local function buildAllyTraits(g, trList, maxTraits)
  local out = {}
  if type(trList) ~= "table" then return out end
  for _, name in ipairs(trList) do
    if #out >= maxTraits then break end
    if type(name) == "string" and name ~= "" then
      out[#out + 1] = { name = name, displayName = displayNameOf(g, name) }
    end
  end
  return out
end

local function nearestInteractableFor(ax, ay, interactables, maxDist)
  if not (isFinite(ax) and isFinite(ay)) or type(interactables) ~= "table" then return nil end
  local best, bestDist = nil, nil
  for _, item in ipairs(interactables) do
    if isFinite(item.x) and isFinite(item.y) then
      local dx, dy = ax - item.x, ay - item.y
      local dist = math.sqrt(dx * dx + dy * dy)
      if dist <= maxDist and (bestDist == nil or dist < bestDist) then
        best, bestDist = item, dist
      end
    end
  end
  if not best then return nil end
  return {
    id = best.id,
    kind = best.kind,
    type = best.type,
    displayName = best.displayName,
    useText = best.useText,
    statusIcon = best.statusIcon,
    hasAlert = best.hasAlert == true,
    dist = round1(bestDist),
  }
end

function BridgeObserve.destroyRadarProbe(self, g)
  local rp = self.radarProbe
  g = type(g) == "table" and g or self.lastGame
  if type(rp) == "table" and type(rp.id) == "number" and rp.id > 0 and type(g) == "table" then
    if type(g.Destroy) == "function" and (type(g.IdExists) ~= "function" or g.IdExists({ Id = rp.id }) == true) then
      pcall(g.Destroy, { Id = rp.id })
    end
  end
  self.radarProbe = nil
end

function BridgeObserve.sampleClearanceAndBakeNavGrid(self, play, g, opts)
  local curRoomName = opts.curRoomName
  local curInst = opts.curInst
  local localMap = opts.localMap
  local heroObj = opts.heroObj
  local localHeroId = opts.localHeroId
  local camX, camY = opts.camX, opts.camY
  local halfW, halfH = opts.halfW, opts.halfH
  local roomIntroActive = opts.roomIntroActive == true
  local cutsceneLock = opts.cutsceneLock == true
  local enemies = opts.enemies or {}
  local allies = opts.allies or {}
  local doors = opts.doors or {}
  local interactables = opts.interactables or {}
  local step = opts.step
  local maxVisited = opts.maxVisited
  local maxRadPx = opts.maxRadPx
  local radarProbeDistPx = opts.radarProbeDistPx

  if not play or play.connection ~= "joined" or not heroObj or not isFinite(heroObj.x) or not isFinite(heroObj.y) then
    self:destroyRadarProbe(g)
    return nil
  end
  if type(g) ~= "table" or type(g.SpawnObstacle) ~= "function" or type(g.Teleport) ~= "function" then
    return nil
  end

  local curMapLoad = type(g.SessionMapState) == "table" and g.SessionMapState.MapLoads or nil
  local probeKey = tostring(curRoomName or "") .. ":" .. tostring(curInst or 0) .. ":" .. tostring(curMapLoad or 0)
  local rp = self.radarProbe
  if type(rp) == "table" and rp.key ~= probeKey then
    self:destroyRadarProbe(g)
    rp = nil
  end

  local probeId = type(rp) == "table" and rp.id or nil
  local exists = type(probeId) == "number" and probeId > 0 and (type(g.IdExists) ~= "function" or g.IdExists({ Id = probeId }) == true)
  if not exists then
    local okSp, newId = pcall(g.SpawnObstacle, {
      Name = "InvisibleTarget",
      Group = "Scripting",
      LocationX = heroObj.x,
      LocationY = heroObj.y,
      H2TView = true,
    })
    if okSp and type(newId) == "number" and newId > 0 then
      probeId = newId
      self.radarProbe = { id = probeId, key = probeKey }
    else
      probeId = nil
    end
  end
  if type(probeId) ~= "number" or probeId <= 0 then
    return nil
  end

  local diag = 0.70710678
  local dirs = {
    { "N",  0,    -1    },
    { "NE", diag, -diag },
    { "E",  1,     0    },
    { "SE", diag,  diag },
    { "S",  0,     1    },
    { "SW", -diag, diag },
    { "W",  -1,    0    },
    { "NW", -diag, -diag },
  }
  local blockedDirs, openDirs, freeDistPx = {}, {}, {}
  local hxR, hyR = heroObj.x, heroObj.y
  local hasLosFn = type(g.HasLineOfSight) == "function"
  local isBlkFn = type(g.IsLocationBlocked) == "function"
  local function isPointBlocked(px, py)
    local okTp = pcall(g.Teleport, { Id = probeId, OffsetX = px, OffsetY = py })
    if not okTp then return false end
    if isBlkFn then
      local okB, blk = pcall(g.IsLocationBlocked, { Id = probeId, CheckUnits = false })
      if okB and blk == true then return true end
    end
    if hasLosFn and localHeroId then
      local okL, los = pcall(g.HasLineOfSight, { Id = localHeroId, DestinationId = probeId, StopsUnits = true })
      if okL and los == false then return true end
    end
    return false
  end

  -- Scale the 3 clearance rings from agentRadarProbeDistPx (default 160 -> 100/220/340 px)
  local r1 = math.floor(radarProbeDistPx * 0.625 + 0.5)
  local r2 = math.floor(radarProbeDistPx * 1.375 + 0.5)
  local r3 = math.floor(radarProbeDistPx * 2.125 + 0.5)
  for _, spec in ipairs(dirs) do
    local dname, ux, uy = spec[1], spec[2], spec[3]
    if isPointBlocked(hxR + ux * r1, hyR + uy * r1) then
      freeDistPx[dname] = 0
      blockedDirs[#blockedDirs + 1] = dname
    elseif isPointBlocked(hxR + ux * r2, hyR + uy * r2) then
      freeDistPx[dname] = r1
      blockedDirs[#blockedDirs + 1] = dname
    elseif isPointBlocked(hxR + ux * r3, hyR + uy * r3) then
      freeDistPx[dname] = r2
      openDirs[#openDirs + 1] = dname
    else
      freeDistPx[dname] = r3
      openDirs[#openDirs + 1] = dname
    end
  end

  local targetProjLos, targetWalkLos, targetKey = nil, nil, nil
  if hasLosFn and localHeroId and #enemies > 0 then
    local bestE, bestD2 = nil, 1e18
    for _, en in ipairs(enemies) do
      if en.alive and isFinite(en.x) and isFinite(en.y) then
        local inVp = (not isFinite(camX)) or (math.abs(en.x - camX) <= halfW and math.abs(en.y - camY) <= halfH)
        if inVp then
          local d2 = (en.x - hxR) ^ 2 + (en.y - hyR) ^ 2
          if d2 < bestD2 then bestD2, bestE = d2, en end
        end
      end
    end
    if bestE then
      targetKey = bestE.key
      local okTp = pcall(g.Teleport, { Id = probeId, OffsetX = bestE.x, OffsetY = bestE.y })
      if okTp then
        local okP, pLos = pcall(g.HasLineOfSight, { Id = localHeroId, DestinationId = probeId, StopsProjectiles = true })
        if okP and type(pLos) == "boolean" then
          targetProjLos = pLos
        end
        local okW, wLos = pcall(g.HasLineOfSight, { Id = localHeroId, DestinationId = probeId, StopsUnits = true })
        if okW and type(wLos) == "boolean" then
          targetWalkLos = wLos
        end
      end
    end
  end

  -- Whole-room static terrain 2D grid BFS bake (cached inside self.dir, never touching Saved Games).
  local navGridPath = nil
  local loadedMap = nil
  if type(g.GetMapName) == "function" then
    local okM, mn = pcall(g.GetMapName, {})
    if okM and type(mn) == "string" and mn ~= "" then loadedMap = mn end
  end
  if not loadedMap then
    if opts.isLocalHub == true then
      loadedMap = localMap or opts.loadedRoomName or nil
    else
      loadedMap = opts.loadedRoomName or nil
    end
  end
  local heroOnWalkable = true
  if isBlkFn and probeId and isFinite(hxR) and isFinite(hyR) then
    if pcall(g.Teleport, { Id = probeId, OffsetX = hxR, OffsetY = hyR }) then
      local okHb, hb = pcall(g.IsLocationBlocked, { Id = probeId, CheckUnits = false })
      if okHb and hb == true then heroOnWalkable = false end
    end
  end
  local ownSeat = type(play) == "table" and type(play.own) == "table" and play.own or nil
  local pauseCollisionOff = ownSeat ~= nil and (ownSeat.pauseCollisionFreeId ~= nil or ownSeat.blocked == true)
  local obstaclesReady = (type(g.SessionMapState) ~= "table") or (g.SessionMapState.DeferredObstacleInitializationFinished ~= false)
  local mapReady = (loadedMap == curRoomName) and obstaclesReady and (heroObj.inputAllowed ~= false) and (not roomIntroActive) and (not cutsceneLock) and (not pauseCollisionOff) and heroOnWalkable
  if isBlkFn and mapReady and type(curRoomName) == "string" and curRoomName ~= "" then
    self.navGridCache = self.navGridCache or {}
    local safeRoom = curRoomName:gsub("[^%w_%-]", "_")
    local gridFile = self:filePath("nav-grid-" .. safeRoom .. ".json")
    local hGxNow, hGyNow = math.floor(hxR / step), math.floor(hyR / step)

    local function cachedGridValid(path)
      local text = readFile(path)
      if not text or text == "" then return false end
      local doc = BridgeIo.jsonDecode(text)
      if type(doc) ~= "table" then return false end
      if tonumber(doc.schema) ~= 10 then return false end
      if tonumber(doc.cellSize) ~= step then return false end
      local blkN = tonumber(doc.blocked)
      local walkN = tonumber(doc.walkable)
      local minGxC = tonumber(doc.minGx)
      local minGyC = tonumber(doc.minGy)
      local colsC = tonumber(doc.cols)
      local rowsC = tonumber(doc.rows)
      if not blkN or blkN < 8 or not walkN or walkN < 16 then return false end
      if minGxC and minGyC and colsC and rowsC then
        if hGxNow < minGxC - 4 or hGxNow > minGxC + colsC + 4 or hGyNow < minGyC - 4 or hGyNow > minGyC + rowsC + 4 then
          return false
        end
      end
      return true
    end

    local memCached = self.navGridCache[safeRoom]
    if type(memCached) == "table" and memCached.step == step and type(memCached.path) == "string" then
      navGridPath = memCached.path
    else
      if cachedGridValid(gridFile) then
        self.navGridCache[safeRoom] = { path = gridFile, step = step }
        navGridPath = gridFile
      end
      if not navGridPath then
        local gettime = (type(play.socket) == "table" and type(play.socket.gettime) == "function") and play.socket.gettime or os.clock
        local scanT0 = gettime()
        local maxRadSq = maxRadPx * maxRadPx
        local cells, qx, qy, qox, qoy = {}, {}, {}, {}, {}
        local qHead, qTail = 1, 0
        local visitedCount, walkCount, blkCount = 0, 0, 0
        local minGx, maxGx, minGy, maxGy = 1e9, -1e9, 1e9, -1e9

        local probeId2 = nil
        if hasLosFn then
          local okSp2, newId2 = pcall(g.SpawnObstacle, {
            Name = "InvisibleTarget",
            Group = "Scripting",
            LocationX = hxR,
            LocationY = hyR,
            H2TView = true,
          })
          if okSp2 and type(newId2) == "number" and newId2 > 0 then
            probeId2 = newId2
          end
        end

        local heroIdAlive = (type(localHeroId) == "number" and localHeroId > 0)
          and (type(g.IdExists) ~= "function" or g.IdExists({ Id = localHeroId }) == true)
        local hasLocValid = (type(g.IsLocationValid) == "function") and heroIdAlive
        local hasHeroOffsetProbe = false
        if heroIdAlive then
          local okH0, resH0 = pcall(g.IsLocationBlocked, {
            Id = localHeroId,
            OffsetX = 0,
            OffsetY = 0,
            CheckUnits = false,
            PathfindersPreferAvoid = false,
          })
          hasHeroOffsetProbe = okH0 and (resH0 == false)
        end

        local mobilePts = { { x = hxR, y = hyR } }
        local function addMobileList(list)
          if type(list) ~= "table" then return end
          for _, u in ipairs(list) do
            if type(u) == "table" and isFinite(u.x) and isFinite(u.y) then
              mobilePts[#mobilePts + 1] = { x = u.x, y = u.y }
            end
          end
        end
        addMobileList(allies)
        addMobileList(enemies)

        local function nearMobileUnit(px, py)
          for i = 1, #mobilePts do
            local m = mobilePts[i]
            local dx, dy = px - m.x, py - m.y
            if (dx * dx + dy * dy) <= (100.0 * 100.0) then
              return true
            end
          end
          return false
        end

        local staticBlockDisks = {}
        if type(g.MapState) == "table" and type(g.GetThingDataValue) == "function" and type(g.GetLocation) == "function" then
          local seenObs = {}
          local function collectStoppingTable(tbl)
            if type(tbl) ~= "table" then return end
            for k, v in pairs(tbl) do
              local oid = (type(v) == "table" and tonumber(v.ObjectId)) or (type(k) == "number" and k) or nil
              if oid and oid > 0 and not seenObs[oid] then
                seenObs[oid] = true
                local okStop, stops = pcall(g.GetThingDataValue, { Id = oid, Property = "StopsUnits" })
                if okStop and stops == true then
                  local okLoc, loc = pcall(g.GetLocation, { Id = oid })
                  local ox = type(loc) == "table" and tonumber(loc.X or loc.x) or nil
                  local oy = type(loc) == "table" and tonumber(loc.Y or loc.y) or nil
                  if isFinite(ox) and isFinite(oy) and ((ox - hxR) ^ 2 + (oy - hyR) ^ 2) > (44.0 * 44.0) then
                    local okSz, sz = pcall(g.GetThingDataValue, { Id = oid, Property = "Size" })
                    local rad = (okSz and type(sz) == "number" and sz > 12.0 and sz < 320.0) and (sz * 0.5 + 16.0) or 42.0
                    staticBlockDisks[#staticBlockDisks + 1] = { x = ox, y = oy, r2 = rad * rad }
                  end
                end
              end
            end
          end
          collectStoppingTable(g.MapState.WeaponKits)
          collectStoppingTable(g.MapState.ActiveObstacles)
        end

        local function probePointBlocked(px, py)
          for i = 1, #staticBlockDisks do
            local d = staticBlockDisks[i]
            local dx, dy = px - d.x, py - d.y
            if (dx * dx + dy * dy) <= d.r2 then
              return true
            end
          end
          if not pcall(g.Teleport, { Id = probeId, OffsetX = px, OffsetY = py }) then
            return true
          end
          local okB, resB = pcall(g.IsLocationBlocked, { Id = probeId, CheckUnits = false, PathfindersPreferAvoid = false })
          if (not okB) or (resB == true) then
            return true
          end
          if hasHeroOffsetProbe and ((px - hxR) ^ 2 + (py - hyR) ^ 2) > (28.0 * 28.0) then
            local okH, resH = pcall(g.IsLocationBlocked, {
              Id = localHeroId,
              OffsetX = px - hxR,
              OffsetY = py - hyR,
              CheckUnits = not nearMobileUnit(px, py),
              PathfindersPreferAvoid = false,
            })
            if okH and resH == true then
              return true
            end
          end
          if hasLocValid then
            local okV, valid = pcall(g.IsLocationValid, {
              Id = localHeroId,
              DestinationId = probeId,
              CheckObstacles = true,
              CheckUnits = not nearMobileUnit(px, py),
              UnitCheckPolygon = true,
            })
            if okV and valid == false then
              return true
            end
          end
          return false
        end

        local function segLosClear(ax, ay, bx, by)
          if not probeId2 then return true end
          if not (pcall(g.Teleport, { Id = probeId, OffsetX = ax, OffsetY = ay })
            and pcall(g.Teleport, { Id = probeId2, OffsetX = bx, OffsetY = by })) then
            return false
          end
          local okL, los = pcall(g.HasLineOfSight, {
            Id = probeId,
            DestinationId = probeId2,
            StopsUnits = true,
            CheckUnits = false,
          })
          return okL and (los ~= false)
        end

        local function cellBlocked(gx, gy, cx, cy, ox, oy)
          if gx == hGxNow and gy == hGyNow then
            return false
          end
          if probePointBlocked(cx, cy) then
            return true
          end
          if probeId2 and isFinite(ox) and isFinite(oy) and ((cx - ox) ^ 2 + (cy - oy) ^ 2) > 4.0 then
            if not segLosClear(ox, oy, cx, cy) then return true end
          end
          return false
        end

        local function cellKey(gx, gy)
          return (gx + 50000) * 100000 + (gy + 50000)
        end
        local function enqueue(gx, gy, ox, oy)
          local key = cellKey(gx, gy)
          if cells[key] ~= nil or visitedCount >= maxVisited then return end
          local cx, cy = (gx + 0.5) * step, (gy + 0.5) * step
          local dx, dy = cx - hxR, cy - hyR
          if (dx * dx + dy * dy) > maxRadSq then return end
          cells[key] = "?"
          visitedCount = visitedCount + 1
          qTail = qTail + 1
          qx[qTail], qy[qTail] = gx, gy
          qox[qTail], qoy[qTail] = ox, oy
        end

        enqueue(hGxNow, hGyNow, hxR, hyR)
        for ox = -1, 1 do
          for oy = -1, 1 do
            if ox ~= 0 or oy ~= 0 then enqueue(hGxNow + ox, hGyNow + oy, hxR, hyR) end
          end
        end

        while qHead <= qTail do
          local gx, gy = qx[qHead], qy[qHead]
          local ox, oy = qox[qHead], qoy[qHead]
          qHead = qHead + 1
          local key = cellKey(gx, gy)
          local cx, cy = (gx + 0.5) * step, (gy + 0.5) * step
          local blk = cellBlocked(gx, gy, cx, cy, ox, oy)
          if gx < minGx then minGx = gx end
          if gx > maxGx then maxGx = gx end
          if gy < minGy then minGy = gy end
          if gy > maxGy then maxGy = gy end
          if blk then
            cells[key] = "#"
            blkCount = blkCount + 1
          else
            cells[key] = "."
            walkCount = walkCount + 1
            enqueue(gx + 1, gy, cx, cy)
            enqueue(gx - 1, gy, cx, cy)
            enqueue(gx, gy + 1, cx, cy)
            enqueue(gx, gy - 1, cx, cy)
          end
        end

        if probeId2 and type(g.Destroy) == "function" then
          pcall(g.Destroy, { Id = probeId2 })
        end

        local scanMs = math.floor((gettime() - scanT0) * 1000 + 0.5)
        if walkCount >= 16 and blkCount >= 8 and maxGx >= minGx and maxGy >= minGy then
          local cols = maxGx - minGx + 1
          local rows = maxGy - minGy + 1
          local rowBuf = {}
          for ry = minGy, maxGy do
            local line = {}
            for rx = minGx, maxGx do
              local v = cells[cellKey(rx, ry)]
              line[#line + 1] = (v == "." or v == "#") and v or " "
            end
            rowBuf[#rowBuf + 1] = table.concat(line)
          end
          local payload = BridgeIo.jsonEncode({
            schema = 10,
            room = curRoomName,
            cellSize = step,
            minGx = minGx,
            minGy = minGy,
            cols = cols,
            rows = rows,
            walkable = walkCount,
            blocked = blkCount,
            scanMs = scanMs,
            grid = table.concat(rowBuf, "\n"),
          })
          if type(payload) == "string" and atomicWrite(gridFile, payload) then
            self.navGridCache[safeRoom] = { path = gridFile, step = step }
            navGridPath = gridFile
          end
        end
      end
    end
  end

  pcall(g.Teleport, { Id = probeId, OffsetX = hxR, OffsetY = hyR })
  return {
    blocked = arr(blockedDirs),
    open = arr(openDirs),
    freeDistPx = freeDistPx,
    targetProjectileLos = targetProjLos,
    targetWalkLos = targetWalkLos,
    targetKey = targetKey,
    navGridPath = navGridPath,
  }
end

function BridgeObserve.buildObserve(self, play, snap, now, g, runtimeCtx)
  runtimeCtx = type(runtimeCtx) == "table" and runtimeCtx or self.lastRuntimeCtx
  local view = type(play) == "table" and type(play.view) == "table" and play.view or {}
  local own = type(play) == "table" and type(play.own) == "table" and play.own or {}
  if not snap then
    local snaps = type(view.snaps) == "table" and view.snaps or {}
    snap = snaps[#snaps]
  end
  local seat = play and play.seat or view.seat
  if type(seat) == "number" and seat >= 1 then
    self.lastValidSeat = seat
  end
  local mySeat = (type(seat) == "number" and seat >= 1) and seat or self.lastValidSeat
  local room = type(snap) == "table" and type(snap.room) == "table" and snap.room or nil
  local hud = type(snap) == "table" and type(snap.hud) == "table" and mySeat and snap.hud[mySeat] or nil
  if type(hud) ~= "table" then hud = nil end

  local bossById, bossBars = {}, {}
  if room and type(room.boss) == "table" then
    for _, b in ipairs(room.boss) do
      if type(b) == "table" then
        if type(b.id) == "number" then bossById[b.id] = b end
        bossBars[#bossBars + 1] = {
          id = b.id, name = b.name, hp = b.hp, maxHp = b.mhp,
          armor = b.arm or 0, maxArmor = b.marm or 0,
          shields = b.sh or 0, stage = b.st, stages = b.sts,
          phase = b.ph, phases = b.phs, group = b.grp == true,
          invulnerable = b.inv == true,
        }
      end
    end
  end

  local cfgSource = (type(play) == "table" and type(play.config) == "table") and play.config or Config
  local viewportHalfW = resolveCfg(cfgSource, "agentViewportHalfW", nil, self.viewportHalfW or self.VIEWPORT_HALF_W)
  local viewportHalfH = resolveCfg(cfgSource, "agentViewportHalfH", nil, self.viewportHalfH or self.VIEWPORT_HALF_H)
  local nearDistPx = resolveCfg(cfgSource, "agentNearInteractableDistPx", nil, self.nearInteractableDistPx or self.NEAR_INTERACTABLE_DIST_PX)
  local speedEpsPx = resolveCfg(cfgSource, "agentAllyMoveSpeedEpsPx", nil, self.allyMoveSpeedEpsPx or self.ALLY_MOVE_SPEED_EPS_PX)
  local maxInteractables = resolveCfg(cfgSource, "agentMaxInteractables", nil, self.maxInteractables or self.MAX_INTERACTABLES)
  local maxAllyTraits = resolveCfg(cfgSource, "agentMaxAllyTraits", nil, self.maxAllyTraits or self.MAX_ALLY_TRAITS)
  local navGridStepPx = resolveCfg(cfgSource, "agentNavGridStepPx", nil, self.navGridStepPx or self.NAV_GRID_STEP_PX)
  local navGridMaxCells = resolveCfg(cfgSource, "agentNavGridMaxCells", nil, self.navGridMaxCells or self.NAV_GRID_MAX_CELLS)
  local navGridMaxRadiusPx = resolveCfg(cfgSource, "agentNavGridMaxRadiusPx", nil, self.navGridMaxRadiusPx or self.NAV_GRID_MAX_RADIUS_PX)
  local radarProbeDistPx = resolveCfg(cfgSource, "agentRadarProbeDistPx", nil, self.radarProbeDistPx or self.RADAR_PROBE_DIST_PX)

  local hub = type(view.hub) == "table" and view.hub or nil
  g = type(g) == "table" and g or self.lastGame
  local isLocalHub = (hub and hub.mode == "local") or (room and room.mode == "local") or false
  local localMap = (type(g) == "table" and type(g.CurrentHubRoom) == "table" and type(g.CurrentHubRoom.Name) == "string" and g.CurrentHubRoom.Name)
    or (hub and type(hub.map) == "string" and hub.map) or nil
  local curRoomName = (isLocalHub and localMap) or (room and room.name) or nil
  local curInst = room and room.inst or nil

  local heroEnt, heroKey = nil, nil
  local allies, enemies, npcs, rewards, doors, shopItems, projectiles = {}, {}, {}, {}, {}, {}, {}
  local interactables = {}
  local ents = type(snap) == "table" and type(snap.ents) == "table" and snap.ents or {}
  local snapApp = type(snap) == "table" and type(snap.app) == "table" and snap.app or nil
  local snapHud = type(snap) == "table" and type(snap.hud) == "table" and snap.hud or nil

  local function allyCostume(s)
    local appEntry = snapApp and s and snapApp[s]
    return type(appEntry) == "table" and type(appEntry.costume) == "string" and appEntry.costume or nil
  end

  if not isLocalHub then
    for _, e in ipairs(ents) do
      if type(e) == "table" and e.c == "hero" and mySeat ~= nil and e.s == mySeat then
        heroEnt, heroKey = e, e.k
        break
      end
    end
    for _, e in ipairs(ents) do
      if type(e) == "table" then
        if e.c == "hero" and mySeat ~= nil and e.s ~= mySeat then
          local ahud = snapHud and e.s and snapHud[e.s] or nil
          if type(ahud) ~= "table" then ahud = nil end
          local vx, vy, speed, moving, moveDir = updateAllyMotion(self, e.s, e.x, e.y, curRoomName or "__view__", now, speedEpsPx, e.vx, e.vy)
          local wpn = ahud and type(ahud.wpn) == "string" and ahud.wpn ~= "" and ahud.wpn or nil
          local blk = ahud and ahud.blk or nil
          local allyTraits = buildAllyTraits(g, ahud and ahud.tr, maxAllyTraits)
          allies[#allies + 1] = {
            seat = e.s, key = e.k, id = e.id, x = e.x, y = e.y, facing = e.a,
            vx = vx, vy = vy, speed = speed, moving = moving, moveDir = moveDir,
            name = (type(snap.names) == "table" and type(snap.names[e.s]) == "string" and snap.names[e.s]) or nil,
            hp = ahud and ahud.hp or e.hp, maxHp = ahud and ahud.mhp or e.mhp,
            mana = ahud and ahud.mp or nil, maxMana = ahud and ahud.mmp or nil,
            lastStands = ahud and isFinite(ahud.ls) and ahud.ls or nil,
            alive = (e.al ~= false) and not (ahud and type(ahud.hp) == "number" and ahud.hp <= 0),
            busy = nil,
            blocked = blk,
            moveBlocked = (ahud ~= nil and blk ~= nil and ahud.bmv ~= true) and true or false,
            action = type(e.act) == "table" and { weapon = e.act.w, phase = e.act.ph } or nil,
            weapon = wpn,
            weaponDisplayName = displayNameOf(g, wpn),
            traits = arr(allyTraits),
            costume = allyCostume(e.s),
            hubMap = nil,
            sameMap = true,
          }
        elseif e.c == "unit" then
          local isEnemy = (type(e.hp) == "number" or type(e.mhp) == "number")
          if isEnemy then
            local bar = type(e.id) == "number" and bossById[e.id] or nil
            local alive = (e.al ~= false) and (type(e.hp) ~= "number" or e.hp > 0)
            -- D107: ONLY player-visible fields (never act/skills/attacks/aiState/cooldowns/abilities/behavior/nextAttack/weapon/moveSet).
            enemies[#enemies + 1] = {
              id = e.id, key = e.k, type = e.n or "Unknown",
              x = e.x, y = e.y, hp = e.hp, maxHp = e.mhp,
              armor = bar and bar.arm or 0,
              alive = alive,
            }
          else
            npcs[#npcs + 1] = {
              key = e.k, id = e.id, type = e.n or "NPC",
              displayName = displayNameOf(g, e.n),
              x = e.x, y = e.y, facing = e.a, interactable = true,
            }
          end
        elseif e.c == "obj" then
          if e.sub == "door" then
            doors[#doors + 1] = {
              key = e.k, id = e.id, type = e.n or "Door", sub = e.sub,
              displayName = displayNameOf(g, e.n),
              state = e.st, x = e.x, y = e.y, interactable = (e.st == "unlocked"),
            }
          elseif e.sub == "loot" or e.sub == "pickup" then
            rewards[#rewards + 1] = {
              key = e.k, id = e.id, type = e.n or e.sub, sub = e.sub,
              displayName = displayNameOf(g, e.n),
              state = e.st, x = e.x, y = e.y, interactable = (e.st == "present"),
            }
          elseif e.sub == "shop" or e.sub == "well" or e.sub == "fountain" or e.st == "available" then
            shopItems[#shopItems + 1] = {
              key = e.k, id = e.id, type = e.n or e.sub or "Interactable", sub = e.sub,
              displayName = displayNameOf(g, e.n),
              state = e.st, x = e.x, y = e.y, interactable = (e.st == "present" or e.st == "unlocked" or e.st == "available"),
            }
          end
        elseif e.c == "proj" then
          if heroKey == nil or e.o ~= heroKey then
            projectiles[#projectiles + 1] = {
              key = e.k, type = e.n or "Projectile", owner = e.o,
              hostile = true, x = e.x, y = e.y, angle = e.a, speed = e.spd, range = e.rng,
            }
          end
        end
      end
    end
  else
    local myHubMap = localMap or (room and room.name) or nil
    local alliesBySeat = {}
    for _, peer in ipairs(hub and type(hub.peers) == "table" and hub.peers or {}) do
      if type(peer) == "table" and mySeat ~= nil and peer.s ~= mySeat then
        local peerMap = (type(peer.map) == "string" and peer.map ~= "" and peer.map) or nil
        local sameMap = (peerMap ~= nil and myHubMap ~= nil and peerMap == myHubMap) or false
        local entry = peer.s ~= nil and alliesBySeat[peer.s] or nil
        local ahud = snapHud and peer.s and snapHud[peer.s] or nil
        if type(ahud) ~= "table" then ahud = nil end
        if not entry then
          local wpn = (type(peer.wpn) == "string" and peer.wpn ~= "" and peer.wpn)
            or (ahud and type(ahud.wpn) == "string" and ahud.wpn ~= "" and ahud.wpn) or nil
          local blk = ahud and ahud.blk or nil
          local allyTraits = buildAllyTraits(g, ahud and ahud.tr, maxAllyTraits)
          entry = {
            seat = peer.s, key = "peer:" .. tostring(peer.s), id = peer.s,
            name = (type(peer.name) == "string" and peer.name ~= "" and peer.name) or nil,
            x = peer.x, y = peer.y, facing = peer.a,
            vx = 0, vy = 0, speed = 0, moving = false, moveDir = "idle",
            hubMap = peerMap, sameMap = sameMap,
            hp = ahud and ahud.hp or nil, maxHp = ahud and ahud.mhp or nil,
            mana = ahud and ahud.mp or nil, maxMana = ahud and ahud.mmp or nil,
            lastStands = ahud and isFinite(ahud.ls) and ahud.ls or nil,
            alive = not (ahud and type(ahud.hp) == "number" and ahud.hp <= 0),
            busy = type(peer.busy) == "string" and peer.busy or nil,
            blocked = blk,
            moveBlocked = (ahud ~= nil and blk ~= nil and ahud.bmv ~= true) and true or false,
            action = type(peer.act) == "string" and { weapon = peer.act, seq = peer.aseq } or nil,
            weapon = wpn,
            weaponDisplayName = displayNameOf(g, wpn),
            traits = arr(allyTraits),
            costume = allyCostume(peer.s),
          }
          if peer.s ~= nil then alliesBySeat[peer.s] = entry end
          allies[#allies + 1] = entry
        else
          if entry.name == nil and type(peer.name) == "string" and peer.name ~= "" then entry.name = peer.name end
          if peer.x ~= nil then entry.x = peer.x end
          if peer.y ~= nil then entry.y = peer.y end
          if peer.a ~= nil then entry.facing = peer.a end
          if type(peer.busy) == "string" then entry.busy = peer.busy end
          if type(peer.act) == "string" then entry.action = { weapon = peer.act, seq = peer.aseq } end
          if type(peer.wpn) == "string" and peer.wpn ~= "" then
            entry.weapon = peer.wpn
            entry.weaponDisplayName = displayNameOf(g, peer.wpn)
          end
          if peerMap ~= nil then
            entry.hubMap = peerMap
            entry.sameMap = sameMap
          end
        end
      end
    end
    for _, entry in ipairs(allies) do
      local vx, vy, speed, moving, moveDir = updateAllyMotion(self, entry.seat, entry.x, entry.y, entry.hubMap or myHubMap or "__hub__", now, speedEpsPx)
      entry.vx, entry.vy, entry.speed, entry.moving, entry.moveDir = vx, vy, speed, moving, moveDir
    end
  end

  local traits, weapon = {}, nil
  local ownCfg = type(view.ownConfig) == "table" and type(view.ownConfig.cfg) == "table" and view.ownConfig.cfg or nil
  if ownCfg then
    weapon = ownCfg.w
    for _, tr in ipairs(type(ownCfg.tr) == "table" and ownCfg.tr or {}) do
      if type(tr) == "table" and type(tr.n) == "string" then
        traits[#traits + 1] = { name = tr.n, rarity = tr.r, level = tr.l }
      end
    end
  end

  local wallet = {}
  local wal = type(view.ownWallet) == "table" and view.ownWallet or nil
  local resMap = wal and (type(wal.resources) == "table" and wal.resources or (type(wal.r) == "table" and wal.r)) or nil
  if type(resMap) == "table" then
    for k, v in pairs(resMap) do
      if type(k) == "string" and isFinite(v) then wallet[k] = v end
    end
  end

  local boonModal = nil
  if type(view.ownBoon) == "table" and type(view.ownBoon.opts) == "table" and #view.ownBoon.opts > 0 then
    local opts = {}
    for i, o in ipairs(view.ownBoon.opts) do
      opts[#opts + 1] = {
        index = i, name = o.n, displayName = displayNameOf(g, o.n),
        rarity = o.r or "Common", level = o.l or 1, replaces = o.rep,
      }
    end
    boonModal = {
      opportunity = view.ownBoon.op,
      loot = view.ownBoon.loot,
      lootDisplayName = displayNameOf(g, view.ownBoon.loot),
      stack = view.ownBoon.stack == true,
      options = arr(opts),
    }
  end

  local dlgModal = inspectDialogueUi(g, room, view, runtimeCtx)

  local exitModal = room and type(room.exit) == "table" and room.exit or nil
  local gatherModal = (room and type(room.gat) == "table") and room.gat or nil
  local clearModal = room and type(room.clear) == "table" and room.clear or nil
  local roomIntro = type(view.roomIntro) == "table" and view.roomIntro or nil
  local roomIntroActive = (roomIntro and type(roomIntro.active) == "table" and not roomIntro.active.cancelled) or false
  local cutPlay = type(view.cutscenePlay) == "table" and view.cutscenePlay or nil
  local cutPlayActive = (cutPlay and type(cutPlay.active) == "table" and not cutPlay.active.cancelled) or false
  local hudBlkReasons = normalizeBlockReasons(hud and hud.blk or nil)
  local hudHasCutscene = hasReason(hudBlkReasons, "cutscene") or hasReason(hudBlkReasons, "cutsceneBarrier")
  local cutsceneLock = hudHasCutscene or cutPlayActive or (room and (room.fb ~= nil or room.cr ~= nil or room.cut ~= nil or room.cs ~= nil)) or false

  local heroObj = nil
  if isLocalHub then
    local hx, hy, ha = hub and hub.lastLocalX or own.localX, hub and hub.lastLocalY or own.localY, own.localA
    local game = type(play) == "table" and play.game or nil
    if type(game) == "table" and type(game.LocalHeroLocation) == "function" then
      local okLoc, gx, gy = pcall(game.LocalHeroLocation, game)
      if okLoc and isFinite(gx) and isFinite(gy) then hx, hy = gx, gy end
    end
    if type(game) == "table" and type(game.LocalHeroFacing) == "function" then
      local okAng, ga = pcall(game.LocalHeroFacing, game)
      if okAng and isFinite(ga) then ha = ga end
    end
    local localBlk = (type(g) == "table" and g.PlayingTextLines == true) and "dialogue" or nil
    local inputAllowed = true
    if type(g) == "table" and type(g.IsInputAllowed) == "function" then
      if own.scriptedMoveBlocked and type(g.RemoveInputBlock) == "function" and type(g.AddInputBlock) == "function" then
        pcall(g.RemoveInputBlock, { Name = "H2TScriptedMove" })
        local okIn, allowed = pcall(g.IsInputAllowed, {})
        pcall(g.AddInputBlock, { Name = "H2TScriptedMove" })
        if okIn and allowed == false then inputAllowed = false end
      else
        local okIn, allowed = pcall(g.IsInputAllowed, {})
        if okIn and allowed == false then inputAllowed = false end
      end
    end
    heroObj = {
      seat = mySeat,
      x = hx, y = hy, facing = ha,
      localX = hx, localY = hy, localFacing = ha,
      hp = (hud and isFinite(hud.hp) and hud.hp) or 100,
      maxHp = (hud and isFinite(hud.mhp) and hud.mhp) or 100,
      mana = (hud and isFinite(hud.mp) and hud.mp) or 0,
      maxMana = (hud and isFinite(hud.mmp) and hud.mmp) or 0,
      lastStands = (hud and isFinite(hud.ls) and hud.ls) or 0,
      weapon = weapon,
      traits = arr(traits),
      alive = true,
      blocked = localBlk,
      inputAllowed = inputAllowed,
      navMoving = (own.scriptedNavGoal ~= nil) or false,
    }
  elseif heroEnt or hud or own.localX then
    local hp = (hud and hud.hp) or (heroEnt and heroEnt.hp) or nil
    local mhp = (hud and hud.mhp) or (heroEnt and heroEnt.mhp) or nil
    local lastStands = (hud and isFinite(hud.ls) and hud.ls) or (hud and isFinite(hud.dd) and hud.dd) or nil
    local runTbl = type(g) == "table" and type(g.CurrentRun) == "table" and g.CurrentRun or nil
    local localHeroTbl = runTbl and type(runTbl.Hero) == "table" and runTbl.Hero or nil
    heroObj = {
      seat = mySeat,
      x = (heroEnt and heroEnt.x) or own.authX or own.localX,
      y = (heroEnt and heroEnt.y) or own.authY or own.localY,
      facing = (heroEnt and heroEnt.a) or own.authA or own.localA,
      localX = own.localX,
      localY = own.localY,
      localFacing = own.localA,
      hp = hp, maxHp = mhp,
      hudLocalHp = localHeroTbl and localHeroTbl.Health or nil,
      hudTooltipHp = runTbl and runTbl.TooltipHeroHealth or nil,
      hudWrites = own and own.hudWrites or 0,
      mana = hud and hud.mp or 0, maxMana = hud and hud.mmp or 0,
      lastStands = lastStands,
      weapon = weapon,
      traits = arr(traits),
      alive = not (type(hp) == "number" and hp <= 0) and (not heroEnt or heroEnt.al ~= false),
      blocked = hud and hud.blk or nil,
      inputAllowed = true,
      navMoving = (own.scriptedNavGoal ~= nil) or false,
    }
  end

  local controlReasons, controlSeen = {}, {}
  local function addReason(r)
    if type(r) == "string" and r ~= "" and not controlSeen[r] then
      controlSeen[r] = true
      controlReasons[#controlReasons + 1] = r
    end
  end
  if isLocalHub then
    if heroObj and type(heroObj.blocked) == "string" then addReason(heroObj.blocked) end
    if heroObj and heroObj.inputAllowed == false then addReason("input_disallowed") end
  else
    for _, r in ipairs(hudBlkReasons) do addReason(r) end
  end
  if cutPlayActive and not controlSeen["cutscene"] and not controlSeen["cutsceneBarrier"] then addReason("cutscenePlay") end
  if roomIntroActive then addReason("roomIntro") end
  if cutsceneLock and not controlSeen["cutscene"] and not controlSeen["cutsceneBarrier"] and not controlSeen["cutscenePlay"] then
    addReason("cutscene")
  end
  if dlgModal and not controlSeen["talk"] and not controlSeen["dialogue"] then addReason("talk") end
  if heroObj and heroObj.alive == false then addReason("down") end
  table.sort(controlReasons)

  local hasFullLock = cutsceneLock or roomIntroActive or (dlgModal ~= nil)
    or (heroObj ~= nil and (heroObj.alive == false or heroObj.inputAllowed == false))
  local moveAllowed = (#controlReasons == 0)
    or ((not isLocalHub) and (hud ~= nil and hud.bmv == true) and (not hasFullLock))
  local locked = (#controlReasons > 0) and (not moveAllowed)
  local operable = not locked
  local inputControlObj = {
    operable = operable,
    locked = locked,
    moveAllowed = moveAllowed,
    reasons = arr(controlReasons),
    primaryReason = controlReasons[1] or nil,
  }

  local cx = (heroObj and heroObj.x) or own.localX
  local cy = (heroObj and heroObj.y) or own.localY

  if isLocalHub then
    interactables, doors, npcs, rewards, shopItems = scanHubInteractables(g, cx, cy, maxInteractables)
  else
    interactables = buildViewInteractables(g, cx, cy, doors, rewards, shopItems, npcs, maxInteractables)
  end
  for _, ally in ipairs(allies) do
    if ally.sameMap == true then
      ally.nearInteractable = nearestInteractableFor(ally.x, ally.y, interactables, nearDistPx)
    else
      ally.nearInteractable = nil
    end
  end

  local encounterActive = (not isLocalHub) and (room and room.combat == true) or false
  local encounterDone = (not isLocalHub) and (room and room.combat == false) or false
  local exitsUnlocked = room and room.exits == true or false

  local evState = self.events
  local prev = evState.prev
  local function pushEvent(kind, summary)
    evState.seq = (evState.seq or 0) + 1
    evState.list[#evState.list + 1] = {
      seq = evState.seq, kind = kind, ts = now, room = curRoomName, summary = summary,
    }
    local maxEv = self.maxEvents or self.MAX_EVENTS
    while #evState.list > maxEv do table.remove(evState.list, 1) end
  end
  if curRoomName and (curRoomName ~= prev.roomName or curInst ~= prev.roomInst) then
    pushEvent("room_change", tostring(curRoomName))
    prev.roomName, prev.roomInst = curRoomName, curInst
    prev.combatSeen, prev.clearSeen, prev.exitsSeen = false, false, false
  end
  if gatherModal and gatherModal.id ~= nil then
    if gatherModal.id ~= prev.gatherId then
      prev.gatherId = gatherModal.id
      if mySeat and type(gatherModal.wait) == "table" and gatherModal.wait[mySeat] == "far" then
        pushEvent("gather_wait", tostring(gatherModal.npc) .. ":by=" .. tostring(gatherModal.by))
      end
    end
  else
    prev.gatherId = nil
  end
  if evState.init then
    if encounterActive and not prev.combatSeen then
      prev.combatSeen = true
      pushEvent("combat_start", "enemies=" .. tostring(#enemies))
    end
    if prev.combatSeen and not prev.clearSeen and not encounterActive and #enemies == 0 and (encounterDone or #rewards > 0 or exitsUnlocked) then
      prev.clearSeen = true
      pushEvent("room_clear", "rewards=" .. tostring(#rewards))
    end
    if exitsUnlocked and not prev.exitsSeen and not isLocalHub then
      prev.exitsSeen = true
      pushEvent("exits_unlocked", "doors=" .. tostring(#doors))
    end
  end
  evState.init = true

  local game = type(play) == "table" and play.game or nil
  local runtimeHeroId = (type(g) == "table" and type(g.CurrentRun) == "table"
    and type(g.CurrentRun.Hero) == "table" and type(g.CurrentRun.Hero.ObjectId) == "number")
    and g.CurrentRun.Hero.ObjectId or nil
  local localHeroId = (view and type(view.puppets) == "table" and view.puppets.ownHero)
    or runtimeHeroId
    or (type(game) == "table" and type(game.HeroId) == "function" and game:HeroId())
    or (heroEnt and heroEnt.id)
    or nil
  local nearbyClearance = self:sampleClearanceAndBakeNavGrid(play, g, {
    curRoomName = curRoomName,
    curInst = curInst,
    isLocalHub = isLocalHub,
    localMap = localMap,
    loadedRoomName = view and type(view.loadedRoomName) == "string" and view.loadedRoomName or nil,
    heroObj = heroObj,
    localHeroId = localHeroId,
    camX = cx,
    camY = cy,
    halfW = viewportHalfW,
    halfH = viewportHalfH,
    roomIntroActive = roomIntroActive,
    cutsceneLock = cutsceneLock,
    enemies = enemies,
    allies = allies,
    doors = doors,
    interactables = interactables,
    step = navGridStepPx,
    maxVisited = navGridMaxCells,
    maxRadPx = navGridMaxRadiusPx,
    radarProbeDistPx = radarProbeDistPx,
  })

  return {
    schema = 1,
    ts = now,
    connection = tostring(play and play.connection or "none"),
    seat = seat,
    tick = snap and snap.tick or 0,
    room = (room or isLocalHub) and {
      name = curRoomName,
      inst = curInst,
      hubLocal = isLocalHub,
      encounterActive = encounterActive,
      encounterDone = encounterDone,
      exitsUnlocked = exitsUnlocked,
      navGridPath = nearbyClearance and nearbyClearance.navGridPath or nil,
    } or nil,
    viewport = {
      centerX = cx,
      centerY = cy,
      halfW = viewportHalfW,
      halfH = viewportHalfH,
    },
    hero = heroObj,
    inputControl = inputControlObj,
    nearbyClearance = nearbyClearance,
    enemies = arr(enemies),
    allies = arr(allies),
    interactables = arr(interactables),
    npcs = arr(npcs),
    rewards = arr(rewards),
    doors = arr(doors),
    shopItems = arr(shopItems),
    projectiles = arr(projectiles),
    bossBars = arr(bossBars),
    objectives = arr(readActiveObjectives(g)),
    wallet = next(wallet) ~= nil and wallet or { _jsonEmptyObject = true },
    events = arr(evState.list),
    modals = (function()
      local activeScr = inspectActiveScreen(g, room, view, runtimeCtx)
      return {
        boon = boonModal,
        dialogue = dlgModal,
        questLog = activeScr and activeScr.questLog or nil,
        exitVote = exitModal,
        gather = gatherModal,
        cutsceneLock = cutsceneLock,
        cutscenePlayActive = cutPlayActive,
        roomIntroActive = roomIntroActive,
        runClear = clearModal,
        activeScreens = arr(listActiveScreens(g)),
        activeScreen = activeScr,
      }
    end)(),
    thought = self:activeThought(now),
  }
end

return BridgeObserve
