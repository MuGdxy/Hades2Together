-- The authority's own save (D083; perseat phase 4; docs/perseat.md §8c).
-- Part of the Game class. Authority only.
--
-- Saving does not go through the engine's save path (the trio's instances
-- run with /AllowSaveLoad=false and the engine's save profile resolves to the
-- player's real Saved Games, docs/perseat.md §8.6). At retail's own autosave
-- moments - every retail RequestSave call: LeaveRoom, KillHero, the hub doors,
-- the departure - the authority writes the world, every player's personal
-- partition by identity and the night into H2T's own store:
--   the save's own GameState (the template personal values, the world's
--   entries in it) with GameState.H2TPersonal = every player's partition
--   (hack/seat_personal.lua Personal.saveWith), CurrentRun (the night), the
--   map the save continues in (RequestSave's StartNextMap), and digests
--   (world, one per player) - one document in the H2T value graph
--   (gameplay/value_graph.lua, the format of the test checkpoints too).
-- Write: <dir>\h2tsave.tmp, then .cur -> .prev and .tmp -> .cur (a crash
-- between the renames leaves .prev; the reader falls back to it). A path
-- under a "Saved Games" folder is refused (the player's real saves).
-- On only where the config says so (src/config.lua turns both on for the
-- product): a harness that builds an authority from its own config table
-- (the offline tests) never writes or reads the player's profile.
-- Restore: once per authority process, at the first seat context refresh:
-- the newest readable file whose digests verify gives the world and the
-- players back (attach -> Personal.importSave). The night is kept in the file
-- but not restored yet (that needs a map load into the saved room: the
-- checkpoint restore of tools/dual/reset.lua is the candidate to move here).
local SeatContext = import("hack/seat_context.lua")
local Personal = import("hack/seat_personal.lua")
local Hooks = import("hack/hooks.lua")
local Session = import("protocol/session.lua")
local SeatState = import("multiplayer/seat_state.lua")
local Graph = import("gameplay/value_graph.lua")
local ExitVote = import("multiplayer/exit_vote.lua")

local Part = { methods = {} }
local Game = Part.methods
Part.VERSION, Part.KIND = 1, "h2tsave"

local function cfg(key, default)
  if config and config[key] ~= nil then return config[key] end
  return default
end

-- The save directory: config.h2tSaveDir, else the authority's H2T folder in
-- its profile (in a trio package: <package>\<instance>\profile\Hades2Together).
function Game:H2TSaveDir()
  local dir = cfg("h2tSaveDir", nil)
  if type(dir) == "string" and dir ~= "" then return dir end
  return (os.getenv("USERPROFILE") or ".") .. "\\Hades2Together"
end

-- True when `path` may be written: never under a Saved Games folder.
function Part.pathAllowed(path)
  local p = tostring(path):gsub("/", "\\"):lower()
  if p:find("\\saved games\\", 1, true) or p:match("\\saved games$") then return false, "under Saved Games" end
  local home = ((os.getenv("HOMEDRIVE") or "") .. (os.getenv("HOMEPATH") or "")):gsub("/", "\\"):lower()
  if home ~= "" and p:sub(1, #home + 13) == home .. "\\saved games" then return false, "under the user's Saved Games" end
  return true
end

local function files(dir)
  return { cur = dir .. "\\h2tsave.cur", prev = dir .. "\\h2tsave.prev", tmp = dir .. "\\h2tsave.tmp" }
end

local function readFile(path)
  local f = io.open(path, "rb")
  if not f then return nil end
  local text = f:read("*a")
  f:close()
  return text
end

local function deepCopy(value, seen)
  if type(value) ~= "table" then return value end
  seen = seen or {}
  if seen[value] then return seen[value] end
  local copy = {}
  seen[value] = copy
  for k, v in next, value do copy[deepCopy(k, seen)] = deepCopy(v, seen) end
  return setmetatable(copy, getmetatable(value))
end

local function activeMap(g)
  if type(g.CurrentHubRoom) == "table" and type(g.CurrentHubRoom.Name) == "string" and g.CurrentHubRoom.Name ~= "" then
    return g.CurrentHubRoom.Name
  end
  local run = g.CurrentRun
  if type(run) == "table" and type(run.CurrentRoom) == "table"
    and type(run.CurrentRoom.Name) == "string" and run.CurrentRoom.Name ~= "" then
    return run.CurrentRoom.Name
  end
  return nil
end

local function hubSession(g)
  local current = rawget(g, "CurrentHubRoom")
  local previous = rawget(g, "PreviousDeathAreaRoom")
  local curName = type(current) == "table" and type(current.Name) == "string" and current.Name ~= "" and current.Name or nil
  local prevName = type(previous) == "table" and type(previous.Name) == "string" and previous.Name ~= "" and previous.Name or nil
  if not curName then return nil end
  return {
    current = curName,
    previous = prevName,
  }
end

local function isDataTable(v)
  if type(v) ~= "table" then return false end
  local mt = getmetatable(v)
  return not (mt and type(mt.__call) == "function")
end

local function nextSeed(g)
  local seeds = rawget(g, "NextSeeds")
  return isDataTable(seeds) and seeds[1] or nil
end

local function allNextSeeds(g)
  local seeds = rawget(g, "NextSeeds")
  if not isDataTable(seeds) then return nil end
  local out = {}
  for k, v in pairs(seeds) do
    if type(k) == "number" and type(v) == "number" then out[k] = v end
  end
  return next(out) ~= nil and out or nil
end

local function captureCodexStatus(g)
  local cs = rawget(g, "CodexStatus")
  if not isDataTable(cs) then return nil end
  return {
    Enabled = cs.Enabled == true,
    UnlockedEntries = deepCopy(cs.UnlockedEntries or {}),
  }
end

local function toCanonicalWorldShard(src)
  if type(src) ~= "table" then return { shrineUpgrades = {}, activeShrineBounty = nil } end
  return {
    shrineUpgrades = deepCopy(src.ShrineUpgrades or src.shrineUpgrades or {}),
    activeShrineBounty = src.ActiveShrineBounty ~= nil and src.ActiveShrineBounty or src.activeShrineBounty,
  }
end

local function toCanonicalPersonalShard(src)
  if type(src) ~= "table" then return nil end
  return {
    primaryWeapon = src.PrimaryWeaponName ~= nil and src.PrimaryWeaponName or src.primaryWeapon,
    aspectByWeapon = deepCopy(src.LastWeaponUpgradeName or src.aspectByWeapon or {}),
    equippedKeepsake = src.LastAwardTrait ~= nil and src.LastAwardTrait or src.equippedKeepsake,
    equippedFamiliar = src.EquippedFamiliar ~= nil and src.EquippedFamiliar or src.equippedFamiliar,
    metaUpgradeState = deepCopy(src.MetaUpgradeState or src.metaUpgradeState or {}),
  }
end

local function toRetailStoredGameState(w14, p09)
  local out = {}
  if type(w14) == "table" then
    out.ShrineUpgrades = deepCopy(w14.shrineUpgrades or {})
    out.ActiveShrineBounty = w14.activeShrineBounty
  end
  if type(p09) == "table" then
    out.PrimaryWeaponName = p09.primaryWeapon
    out.LastWeaponUpgradeName = deepCopy(p09.aspectByWeapon or {})
    out.LastAwardTrait = p09.equippedKeepsake
    out.EquippedFamiliar = p09.equippedFamiliar
    out.MetaUpgradeState = deepCopy(p09.metaUpgradeState or {})
  end
  return out
end

local function captureStoredGameState(g, personal)
  local raw = rawget(g, "StoredGameState")
  local hasRaw = isDataTable(raw)
  local personalIn = {}
  local hasAnyPersonal = false
  local worldSource = hasRaw and raw or nil

  if type(personal) == "table" and type(personal.players) == "table" then
    local ids = {}
    for id in pairs(personal.players) do ids[#ids + 1] = id end
    table.sort(ids, function(a, b) return tostring(a) < tostring(b) end)
    for _, id in ipairs(ids) do
      if not Personal.isPlaceholder(personal, id) then
        local sg = Personal.storedGameState(personal, g, id)
        if isDataTable(sg) then
          personalIn[id] = toCanonicalPersonalShard(sg)
          hasAnyPersonal = true
          if worldSource == nil and (sg.ShrineUpgrades ~= nil or sg.ActiveShrineBounty ~= nil) then
            worldSource = sg
          end
        end
      end
    end
  end
  if type(personal) == "table" and isDataTable(personal.preJoinStoredGameState) and not personal.preJoinStoredClaimed then
    local pre = personal.preJoinStoredGameState
    local primaryId = personal.seatId and personal.seatId[1]
    if type(primaryId) == "string" and not Personal.isPlaceholder(personal, primaryId) then
      if personalIn[primaryId] == nil then
        personalIn[primaryId] = toCanonicalPersonalShard(pre)
        hasAnyPersonal = true
      end
    elseif personalIn._default == nil then
      personalIn._default = toCanonicalPersonalShard(pre)
      hasAnyPersonal = true
    end
    if worldSource == nil and (pre.ShrineUpgrades ~= nil or pre.ActiveShrineBounty ~= nil) then
      worldSource = pre
    end
  end
  if not hasRaw and not hasAnyPersonal then return nil end
  if hasRaw then
    -- Only record _default when raw is template/global (not already captured for an active owner)
    local activeOwnerId = (type(personal) == "table" and personal.attached and personal.owner ~= nil)
      and Personal.identity(personal, personal.owner) or nil
    if activeOwnerId == nil or personalIn[activeOwnerId] == nil or personal.players[activeOwnerId].StoredGameState ~= raw then
      personalIn._default = toCanonicalPersonalShard(raw)
    end
  end
  local w14 = {
    shrineUpgrades = deepCopy((worldSource and toCanonicalWorldShard(worldSource).shrineUpgrades) or {}),
    activeShrineBounty = worldSource and toCanonicalWorldShard(worldSource).activeShrineBounty or nil,
  }
  local p09ById = {}
  for pid, p in pairs(personalIn) do
    p09ById[pid] = {
      primaryWeapon = p.primaryWeapon,
      aspectByWeapon = deepCopy(p.aspectByWeapon or {}),
      equippedKeepsake = p.equippedKeepsake,
      equippedFamiliar = p.equippedFamiliar,
      metaUpgradeState = deepCopy(p.metaUpgradeState or {}),
    }
  end
  return { world = w14, personal = p09ById, format = "d137_w14_p09" }
end

local function normalizeStoredGameStateDoc(sg)
  if type(sg) ~= "table" then return nil, nil end
  local w14 = toCanonicalWorldShard(sg.world)
  local p09ById = {}
  if type(sg.personal) == "table" then
    for id, shard in pairs(sg.personal) do
      if type(shard) == "table" then
        p09ById[id] = toCanonicalPersonalShard(shard)
      end
    end
  end
  return w14, p09ById
end

local function applyStoredGameState(self, g, sg)
  if type(sg) ~= "table" then return nil end
  local w14, p09ById = normalizeStoredGameStateDoc(sg)
  if not w14 then return nil end
  local restoredWorld = {
    shrineUpgrades = deepCopy(w14.shrineUpgrades or {}),
    activeShrineBounty = w14.activeShrineBounty,
  }
  local restoredPersonal = {}
  for pid, shard in pairs(p09ById or {}) do
    restoredPersonal[pid] = {
      primaryWeapon = shard.primaryWeapon,
      aspectByWeapon = deepCopy(shard.aspectByWeapon or {}),
      equippedKeepsake = shard.equippedKeepsake,
      equippedFamiliar = shard.equippedFamiliar,
      metaUpgradeState = deepCopy(shard.metaUpgradeState or {}),
    }
  end
  self.h2tRestoredStoredGameState = {
    w14 = restoredWorld,
    p09ById = restoredPersonal,
  }
  local s = self:SeatContext()
  local P = s and s.personal or nil
  local defaultRetail = restoredPersonal._default and toRetailStoredGameState(restoredWorld, restoredPersonal._default) or nil
  local hasNamedShards = false
  for id in pairs(restoredPersonal) do
    if id ~= "_default" then hasNamedShards = true; break end
  end
  if P then
    P.preJoinStoredGameState = nil
    P.preJoinStoredPlaceholder = nil
    P.preJoinStoredOwnerId = nil
    if defaultRetail ~= nil and not hasNamedShards then
      -- Unowned pre-join backup: assign strictly to primary seat on bind/switch, never to template or secondary seats.
      P.templateStoredGameState = nil
      P.preJoinStoredGameState = deepCopy(defaultRetail)
      P.preJoinStoredClaimed = false
    else
      P.templateStoredGameState = defaultRetail and deepCopy(defaultRetail) or nil
      P.preJoinStoredClaimed = true
    end
  end
  if P and type(P.players) == "table" then
    for id, shard in pairs(restoredPersonal) do
      if id ~= "_default" then
        Personal.setStoredGameState(P, g, id, toRetailStoredGameState(restoredWorld, shard), true)
      end
    end
  end
  if P and P.attached and P.owner ~= nil then
    local ownerId = Personal.identity(P, P.owner)
    local ownerStored = ownerId and P.players[ownerId] and P.players[ownerId].StoredGameState or nil
    if ownerStored == nil and P.preJoinStoredGameState ~= nil and not P.preJoinStoredClaimed
      and Personal.isPrimaryPreJoinSeat(P, P.owner) then
      ownerStored = P.preJoinStoredGameState
      Personal.setStoredGameState(P, g, ownerId, ownerStored, true)
      P.preJoinStoredGameState = nil
      P.preJoinStoredClaimed = true
      if Personal.isPlaceholder(P, ownerId) then
        P.preJoinStoredPlaceholder = ownerId
      else
        P.preJoinStoredOwnerId = ownerId
      end
    end
    if ownerStored ~= nil then
      rawset(g, "StoredGameState", ownerStored)
      P.storedLiveRef = ownerStored
    else
      rawset(g, "StoredGameState", nil)
      P.storedLiveRef = nil
    end
  elseif defaultRetail ~= nil and not P then
    rawset(g, "StoredGameState", deepCopy(defaultRetail))
  else
    rawset(g, "StoredGameState", nil)
    if P then P.storedLiveRef = nil end
  end
  return self.h2tRestoredStoredGameState
end

-- Restore W-14 + per-seat P-09 StoredGameState by seat or identity during seat binding / restore.
function Game:RestoreSeatStoredGameState(seatOrIdentity, opts)
  local g = type(rom) == "table" and rom.game or nil
  local s = self:SeatContext()
  local P = s and s.personal or nil
  local id = seatOrIdentity
  local seatNum = type(seatOrIdentity) == "number" and seatOrIdentity or nil
  if seatNum ~= nil then
    if P then
      id = Personal.identity(P, seatNum)
    else
      local slot = self.session and self.session.slots and self.session.slots[seatNum]
      id = (slot and slot.name) or ("seat" .. tostring(seatNum))
    end
  elseif P and type(P.seatId) == "table" then
    for st, sid in pairs(P.seatId) do
      if sid == id then seatNum = st; break end
    end
  end
  if type(id) ~= "string" or id == "" then return nil end
  local saved = self.h2tRestoredStoredGameState
  local w14 = saved and saved.w14 or (g and isDataTable(rawget(g, "StoredGameState")) and toCanonicalWorldShard(rawget(g, "StoredGameState"))) or {}
  local shard = saved and saved.p09ById and saved.p09ById[id] or nil
  if not shard and P and type(P.players) == "table" and type(P.players[id]) == "table" and type(P.players[id].StoredGameState) == "table" then
    shard = toCanonicalPersonalShard(P.players[id].StoredGameState)
  end
  if not shard and saved and saved.p09ById and saved.p09ById._default ~= nil then
    local allowDefault = (type(opts) == "table" and opts.allowDefault == true)
    if not allowDefault then
      local hasOtherNamed = false
      for otherId in pairs(saved.p09ById) do
        if otherId ~= "_default" and otherId ~= id then hasOtherNamed = true; break end
      end
      if not hasOtherNamed and (seatNum == nil or not P or Personal.isPrimaryPreJoinSeat(P, seatNum))
        and not (P and P.preJoinStoredOwnerId ~= nil and P.preJoinStoredOwnerId ~= id) then
        allowDefault = true
      end
    end
    if allowDefault then
      shard = saved.p09ById._default
    end
  end
  if not shard then return nil end
  local worldOut = {
    shrineUpgrades = deepCopy((w14 and w14.shrineUpgrades) or {}),
    activeShrineBounty = w14 and w14.activeShrineBounty or nil,
  }
  local shardCopy = {
    primaryWeapon = shard.primaryWeapon,
    aspectByWeapon = deepCopy(shard.aspectByWeapon or {}),
    equippedKeepsake = shard.equippedKeepsake,
    equippedFamiliar = shard.equippedFamiliar,
    metaUpgradeState = deepCopy(shard.metaUpgradeState or {}),
  }
  local retail = toRetailStoredGameState(worldOut, shardCopy)
  local isActiveOwner = P ~= nil and P.attached and P.owner ~= nil and Personal.identity(P, P.owner) == id
  local applyGlobal = not (type(opts) == "table" and opts.applyGlobal == false)
  if P then
    Personal.setStoredGameState(P, g, id, deepCopy(retail), applyGlobal or isActiveOwner)
    if P.preJoinStoredGameState ~= nil and not P.preJoinStoredClaimed and (seatNum == nil or Personal.isPrimaryPreJoinSeat(P, seatNum)) then
      P.preJoinStoredGameState = nil
      P.preJoinStoredClaimed = true
      P.preJoinStoredOwnerId = id
    end
  end
  if type(g) == "table" and (applyGlobal or isActiveOwner) then
    local val = (P and P.players[id] and P.players[id].StoredGameState) or deepCopy(retail)
    rawset(g, "StoredGameState", val)
    if P and isActiveOwner then
      P.storedLiveRef = val
    end
  end
  return retail
end

local function hasRunProgress(doc)
  local run = doc.run
  if type(run) ~= "table" then return false end
  if type(run.RoomHistory) == "table" and #run.RoomHistory > 0 then return true end
  if type(run.RunDepthCache) == "number" and run.RunDepthCache > 1 then return true end
  if type(run.BiomeDepthCache) == "number" and run.BiomeDepthCache > 1 then return true end
  if run.Cleared == true then return true end
  if type(run.Hero) == "table" and type(run.Hero.Traits) == "table" and #run.Hero.Traits > 0 then return true end
  if type(doc.hub) == "table" and (doc.hub.current ~= nil or doc.hub.previous ~= nil) then return true end
  if run.H2TRunId ~= nil then return true end
  return false
end

local function canTriggerMapRestore(self, g, doc)
  if type(doc.map) ~= "string" or doc.map == "" or type(doc.run) ~= "table" then return false end
  local inRoom = type(g.RoomData) == "table" and g.RoomData[doc.map] ~= nil
  local inHub = type(g.HubRoomData) == "table" and g.HubRoomData[doc.map] ~= nil
  if not (inRoom or inHub) then return false end
  if type(g.LoadMap) ~= "function" or type(g.thread) ~= "function" then return false end
  local cur = activeMap(g) or self.map
  if doc.map ~= cur then return true end
  return hasRunProgress(doc)
end

-- The world digest of a GameState (its world partition, the namespace left out).
local function worldDigest(gs)
  local plain = {}
  for k, v in pairs(gs) do if k ~= Personal.SAVE_KEY then plain[k] = v end end
  return SeatState.digest(SeatState.worldOf(plain, nil).GameState)
end

local function playerDigests(ns)
  local out = {}
  for id, entry in pairs(type(ns) == "table" and type(ns.players) == "table" and ns.players or {}) do
    out[id] = SeatState.digest(entry.GameState or {})
  end
  return out
end

-- The digests H2T would save now: the world, and each player's personal
-- GameState partition (live values, world entries left out).
function Game:H2TSaveDigests()
  local g = rom.game
  local s = self:SeatContext()
  local P = s and s.personal
  if not (P and P.attached) then return nil end
  local out = { world = worldDigest(g.GameState), players = {} }
  for seat, id in pairs(P.seatId) do
    if P.players[id] then out.players[id] = SeatState.digest(Personal.partition(P, g, seat).GameState) end
  end
  for id, player in pairs(P.players) do
    -- a placeholder (a seat nobody has named) is not saved (Personal.isPlaceholder)
    if not out.players[id] and not Personal.isPlaceholder(P, id) then
      local gs = {}
      for _, key in ipairs(Personal.GAME_KEYS) do gs[key] = player.GameState[key] end
      out.players[id] = SeatState.digest(SeatState.extract(gs, nil).GameState)
    end
  end
  return out
end

-- Writes the save now. map: the map the save continues in. Returns the
-- record or nil and why.
function Game:H2TSave(map)
  local g = rom.game
  local s = self:SeatContext()
  if not (s and SeatContext.active(s) and s.personal and s.personal.attached and s.stock) then
    return nil, "seat context is off (no per-seat partitions)"
  end
  if type(map) ~= "string" or map == "" then
    map = activeMap(g)
  end
  local dir = self:H2TSaveDir()
  local f = files(dir)
  local allowed, why = Part.pathAllowed(f.cur)
  if not allowed then return nil, "refused " .. f.cur .. ": " .. why end
  local seq = ((self.h2tSave and self.h2tSave.seq) or 0) + 1
  -- the same moment's digests computed the other way (live seat values, not
  -- the export): the readback compares the two
  local live = self:H2TSaveDigests()
  local text, digests
  -- In the retail unit's context with the save's own values in GameState and
  -- the players under the namespace (the same step as the engine save).
  -- StartOver -> StartNewRun -> RequestSave runs before SeatContext.refresh,
  -- so s.stock still points at the stripped PrevRun.Hero; keep the fresh run's
  -- own Hero unless it is a bound non-stock guest hero.
  local run = g.CurrentRun
  local saveHero = s.stock
  if type(run) == "table" and run ~= s.run and type(run.Hero) == "table"
    and (not s.seatOf or s.seatOf[run.Hero] == nil or s.seatOf[run.Hero] == s.stockSeat) then
    saveHero = run.Hero
  end
  SeatContext.scoped(s, run, saveHero, Personal.saveWith, s.personal, g, function()
    local gs = g.GameState
    digests = { world = worldDigest(gs), players = playerDigests(gs[Personal.SAVE_KEY]) }
    local revFirst = rawget(g, "RevisionFirstSave")
    local revSave = rawget(g, "SaveRevision")
    local doc = { version = Part.VERSION, kind = Part.KIND, seq = seq, savedAt = os.time(), map = map,
      hub = hubSession(g), seed = nextSeed(g), nextSeeds = allNextSeeds(g),
      codexStatus = captureCodexStatus(g),
      storedGameState = captureStoredGameState(g, s.personal),
      revisionFirstSave = type(revFirst) == "number" and revFirst or nil,
      saveRevision = type(revSave) == "number" and revSave or nil,
      exitVote = self.exitVote and ExitVote.serialize(self.exitVote) or nil,
      gameState = gs, run = g.CurrentRun, digests = digests }
    text = Graph.encode(doc)
  end)
  local out = io.open(f.tmp, "wb")
  if not out then return nil, "cannot write " .. f.tmp end
  out:write(text)
  out:close()
  os.remove(f.prev)
  os.rename(f.cur, f.prev)
  local ok, err = os.rename(f.tmp, f.cur)
  if not ok then return nil, "rename " .. tostring(err) end
  local players = 0
  for _ in pairs(digests.players) do players = players + 1 end
  self.h2tSave = { seq = seq, path = f.cur, bytes = #text, map = map, world = digests.world, players = players,
    digests = digests, live = live, at = os.time() }
  return self.h2tSave
end

-- RequestSave (every retail autosave moment): H2T's save first, then retail
-- (whose engine save is the save guard's, hack/seat_context_game.lua).
function Game:H2TAutoSave(nextFn, args, ...)
  if cfg("h2tSaveEnabled", false) and self.session and Session.isAuthority(self.session) then
    local ok, result, why = pcall(self.H2TSave, self, type(args) == "table" and args.StartNextMap or nil)
    if not ok then self.h2tSaveError = tostring(result):gsub("%s+", " "):sub(1, 160)
    elseif not result then self.h2tSaveError = why else self.h2tSaveError = nil end
    self.h2tSaveCount = (self.h2tSaveCount or 0) + ((ok and result) and 1 or 0)
  end
  return nextFn(args, ...)
end

-- Reads the newest file whose digests verify: cur, else prev.
function Game:H2TSaveRead()
  local f = files(self:H2TSaveDir())
  local reasons = {}
  for _, which in ipairs({ "cur", "prev" }) do
    local text = readFile(f[which])
    if text then
      local doc, err, version = Graph.decode(text)
      if type(doc) == "table" and version ~= Graph.VERSION then
        reasons[#reasons + 1] = which .. ": old format (h2t-graph " .. tostring(version) .. ": its digests followed the writer's locale)"
      elseif type(doc) ~= "table" or doc.kind ~= Part.KIND or doc.version ~= Part.VERSION or type(doc.gameState) ~= "table" then
        reasons[#reasons + 1] = which .. ": " .. tostring(err or "not an h2tsave")
      else
        local digests = doc.digests or {}
        local bad = {}
        if worldDigest(doc.gameState) ~= digests.world then bad[#bad + 1] = "world" end
        local got = playerDigests(doc.gameState[Personal.SAVE_KEY])
        for id, d in pairs(digests.players or {}) do if got[id] ~= d then bad[#bad + 1] = "player " .. id end end
        if #bad == 0 then return doc, which end
        reasons[#reasons + 1] = which .. ": digest mismatch " .. table.concat(bad, ",")
      end
    end
  end
  return nil, #reasons > 0 and table.concat(reasons, "; ") or "no save"
end

-- Swaps the pending saved GameState/CurrentRun/seed/hub globals in at the
-- very start of the stock OnPreThingCreation (RandomInit hook), mirroring
-- tools/dual/reset.lua Reset.apply.
function Game:H2TSaveApplyPending()
  local pending = self.h2tPendingRestore
  if not pending then return false end
  self.h2tPendingRestore = nil
  local g = rom.game
  g.CurrentHubRoom, g.PreviousDeathAreaRoom = nil, nil
  if type(g.SessionState) == "table" then
    g.SessionState.InFlashback, g.SessionState.InDreamSequence = nil, nil
  end
  if type(g.SetConfigOption) == "function" then
    pcall(g.SetConfigOption, { Name = "BlockGameplayTimer", Value = false })
  end
  if type(g.RemoveInputBlock) == "function" then
    pcall(g.RemoveInputBlock, { All = true })
  end
  g.GameState = pending.gameState
  g.CurrentRun = pending.run
  local seeds = rawget(g, "NextSeeds")
  if isDataTable(seeds) then
    if type(pending.nextSeeds) == "table" then
      for k, v in pairs(pending.nextSeeds) do seeds[k] = v end
    elseif pending.seed ~= nil then
      seeds[1] = pending.seed
    end
  end
  if type(pending.codexStatus) == "table" then
    g.CodexStatus = deepCopy(pending.codexStatus)
  end
  if type(pending.revisionFirstSave) == "number" then g.RevisionFirstSave = pending.revisionFirstSave end
  if type(pending.saveRevision) == "number" then g.SaveRevision = pending.saveRevision end
  if type(pending.exitVote) == "table" then
    self.exitVote = ExitVote.restore(pending.exitVote)
  end
  local hubs = type(g.HubRoomData) == "table" and g.HubRoomData or {}
  if type(pending.hub) == "table" then
    g.CurrentHubRoom = pending.hub.current and hubs[pending.hub.current] or nil
    g.PreviousDeathAreaRoom = pending.hub.previous and hubs[pending.hub.previous] or nil
  end
  if type(pending.map) == "string" and hubs[pending.map] ~= nil and type(g.CurrentRun) == "table" then
    g.CurrentRun.Hero = type(g.CurrentRun.Hero) == "table" and g.CurrentRun.Hero or {}
    g.CurrentRun.Hero.IsDead = true
  end
  local s = self:SeatContext()
  if s and s.personal then Personal.attach(s.personal, g) end
  if type(pending.storedGameState) == "table" then
    applyStoredGameState(self, g, pending.storedGameState)
  end
  if self.h2tRestore then
    self.h2tRestore.mapApplied = true
  end
  return true
end

local function resolveBootMap(g)
  if type(g) == "table" and type(g.GetMapName) == "function" then
    local okM, mn = pcall(g.GetMapName, {})
    if okM and type(mn) == "string" and mn ~= "" then return mn end
  end
  local envMap = type(os) == "table" and type(os.getenv) == "function" and os.getenv("H2T_BOOT_MAP") or nil
  if type(envMap) == "string" and envMap ~= "" then return envMap end
  return nil
end

local function isHubOnlyMap(g, mapName)
  return type(mapName) == "string" and type(g) == "table" and type(g.HubRoomData) == "table"
    and g.HubRoomData[mapName] ~= nil and (type(g.RoomData) ~= "table" or g.RoomData[mapName] == nil)
end

local function buildPendingRestore(doc)
  return {
    map = doc.map,
    gameState = deepCopy(doc.gameState),
    run = deepCopy(doc.run),
    hub = doc.hub and deepCopy(doc.hub) or nil,
    seed = doc.seed,
    nextSeeds = doc.nextSeeds and deepCopy(doc.nextSeeds) or nil,
    codexStatus = doc.codexStatus and deepCopy(doc.codexStatus) or nil,
    storedGameState = doc.storedGameState and deepCopy(doc.storedGameState) or nil,
    revisionFirstSave = doc.revisionFirstSave,
    saveRevision = doc.saveRevision,
    exitVote = doc.exitVote and deepCopy(doc.exitVote) or nil,
  }
end

function Game:H2TSaveStartNewGame(nextFn, mapName, ...)
  local g = rom.game
  if isHubOnlyMap(g, mapName) then
    local results = table.pack(nextFn(nil))
    if type(g.CurrentRun) == "table" and type(g.CurrentRun.Hero) == "table" then
      g.CurrentRun.Hero.IsDead = true
    end
    return table.unpack(results, 1, results.n)
  end
  return nextFn(mapName, ...)
end

function Game:H2TSaveRandomInit(nextFn, ...)
  local g = rom.game
  if not self.h2tPendingRestore and not self.h2tRestoreChecked and select("#", ...) == 0
    and cfg("h2tSaveRestore", false) and self.session and Session.isAuthority(self.session)
    and type(g) == "table" and rawget(g, "GameState") == nil then
    local doc, from = self:H2TSaveRead()
    if not doc then
      self.h2tRestoreChecked = true
      self.h2tRestore = { result = "none", reason = from }
    else
      local bootMap = resolveBootMap(g)
      if type(doc.map) == "string" and doc.map ~= "" and type(doc.run) == "table" and bootMap == doc.map then
        self.h2tRestoreChecked = true
        self.h2tPendingRestore = buildPendingRestore(doc)
        local restoredWorld = worldDigest(self.h2tPendingRestore.gameState)
        self.h2tRestore = {
          result = "restored",
          from = from,
          seq = doc.seq,
          map = doc.map,
          targetMap = doc.map,
          mapLoadTriggered = false,
          mapApplied = false,
          digests = doc.digests,
          world = restoredWorld,
        }
      end
    end
  end
  if self.h2tPendingRestore and select("#", ...) == 0 then
    local ok, err = pcall(self.H2TSaveApplyPending, self)
    if not ok and self.h2tRestore then
      self.h2tRestore.mapApplyError = tostring(err):gsub("%s+", " "):sub(1, 160)
    end
  end
  return nextFn(...)
end

function Game:H2TSaveHooks()
  return {
    { "RandomInit", function(nextFn, ...) return self:H2TSaveRandomInit(nextFn, ...) end, 6 },
    { "StartNewGame", function(nextFn, ...) return self:H2TSaveStartNewGame(nextFn, ...) end, 6 },
  }
end

-- Once per authority process, at the first seat context refresh with a
-- GameState: the world and the players from the newest verified save, plus
-- optional one-shot LoadMap restoration of CurrentRun + target map + hub state.
function Game:H2TSaveRestoreOnce()
  if self.h2tRestoreChecked or not cfg("h2tSaveRestore", false) then return end
  if not self.session or not Session.isAuthority(self.session) then return end
  local g = rom.game
  if type(g.GameState) ~= "table" then return end
  self.h2tRestoreChecked = true
  local doc, from = self:H2TSaveRead()
  if not doc then
    self.h2tRestore = { result = "none", reason = from }
    return
  end
  local mapLoadTriggered = canTriggerMapRestore(self, g, doc)
  if mapLoadTriggered then
    self.h2tPendingRestore = buildPendingRestore(doc)
  end
  if type(doc.codexStatus) == "table" then g.CodexStatus = deepCopy(doc.codexStatus) end
  if type(doc.revisionFirstSave) == "number" then g.RevisionFirstSave = doc.revisionFirstSave end
  if type(doc.saveRevision) == "number" then g.SaveRevision = doc.saveRevision end
  if type(doc.exitVote) == "table" then self.exitVote = ExitVote.restore(doc.exitVote) end
  g.GameState = doc.gameState
  -- the restored world's digest at once (retail and the session write the
  -- world again right after: room records, joins)
  local restoredWorld = worldDigest(g.GameState)
  local s = self:SeatContext()
  if s and s.personal then Personal.attach(s.personal, g) end -- imports the players (Personal.importSave)
  if type(doc.storedGameState) == "table" then
    applyStoredGameState(self, g, doc.storedGameState)
  end
  self.h2tRestore = {
    result = "restored",
    from = from,
    seq = doc.seq,
    map = doc.map,
    targetMap = doc.map,
    mapLoadTriggered = mapLoadTriggered,
    digests = doc.digests,
    world = restoredWorld,
  }
  if mapLoadTriggered then
    local loadFn = (type(self.Hooks) == "function" and Hooks.original(self:Hooks(), g, "LoadMap")) or g.LoadMap
    if type(g.RandomInit) == "function" then
      if type(self.Hooks) == "function" then
        Hooks.set(self:Hooks(), g, "RandomInit", "h2tSave", function(nextFn, ...)
          return self:H2TSaveRandomInit(nextFn, ...)
        end, 6)
      elseif not self._h2tRandomWrapped then
        local orig = g.RandomInit
        self._h2tRandomWrapped = true
        g.RandomInit = function(...)
          if self.h2tPendingRestore and select("#", ...) == 0 then
            g.RandomInit = orig
            self._h2tRandomWrapped = nil
            pcall(self.H2TSaveApplyPending, self)
          end
          return orig(...)
        end
      end
    elseif type(g.OnPreThingCreation) == "function" then
      g.OnPreThingCreation({ function()
        if self.h2tPendingRestore then pcall(self.H2TSaveApplyPending, self) end
      end })
    end
    g.thread(loadFn, { Name = doc.map })
  end
end

function Game:H2TSaveLine()
  local last, r = self.h2tSave, self.h2tRestore
  local function list(t)
    local out = {}
    for id, d in pairs(t or {}) do out[#out + 1] = id .. ":" .. d end
    table.sort(out)
    return #out > 0 and table.concat(out, ",") or "-"
  end
  return ("h2tSave saves=%d seq=%s bytes=%s map=%s world=%s players=%s liveWorld=%s livePlayers=%s error=%s restore=%s restoreFrom=%s restoreSeq=%s restoreWorld=%s restoreSavedWorld=%s restoreReason=%s dir=%s"):format(
    self.h2tSaveCount or 0, tostring(last and last.seq or "-"), tostring(last and last.bytes or "-"),
    tostring(last and last.map or "-"), tostring(last and last.world or "-"), list(last and last.digests and last.digests.players),
    tostring(last and last.live and last.live.world or "-"), list(last and last.live and last.live.players),
    self.h2tSaveError and self.h2tSaveError:gsub("%s", "_") or "none", tostring(r and r.result or "-"),
    tostring(r and r.from or "-"), tostring(r and r.seq or "-"), tostring(r and r.world or "-"),
    tostring(r and r.digests and r.digests.world or "-"), r and r.reason and tostring(r.reason):gsub("%s", "_") or "-",
    self:H2TSaveDir():gsub("%s", "_"))
end

-- Console: h2tsave status | h2tsave now [map] (the same function as the
-- autosave) | h2tsave digests (what a save would hold now) [req=<token>].
function Game:H2TSaveCommand(words)
  local req = words[#words] and words[#words]:match("^req=([%w_%-]+)$")
  local n = req and #words - 1 or #words
  local tail = req and (" req=" .. req) or ""
  local op = words[2]
  if op == "status" and n == 2 then return "OK h2tsave status" .. tail .. "\n  " .. self:H2TSaveLine() end
  if op == "digests" and n == 2 then
    local d = self:H2TSaveDigests()
    if not d then return "ERR h2tsave digests: seat context is off" .. tail end
    local out = { "OK h2tsave digests" .. tail, "  world=" .. d.world }
    local ids = {}
    for id in pairs(d.players) do ids[#ids + 1] = id end
    table.sort(ids)
    for _, id in ipairs(ids) do out[#out + 1] = "  player " .. id .. "=" .. d.players[id] end
    return table.concat(out, "\n")
  end
  if op == "now" and (n == 2 or n == 3) then
    local r, why = self:H2TSave(n == 3 and words[3] or nil)
    if not r then return "ERR h2tsave now " .. tostring(why) .. tail end
    return "OK h2tsave now seq=" .. r.seq .. tail .. "\n  " .. self:H2TSaveLine()
  end
  return "ERR usage: h2tsave status | digests | now [map]" .. tail
end

return Part
