-- The guest's per-frame pipeline (every play client, docs/guest-view.md):
-- network step, follow watchdog, view update and follow, own seat (local pad,
-- reconciliation, HUD) and the diagnostics file. It lives in its own module
-- so a hot reload (dual/trio reload) changes it like any other module; only
-- src/reload.lua, the coordinator that calls it, needs a restart (audit B #8).
--
-- The live states (view, own seat, puppets, exit prompt, gate) outlive a
-- reload. On the first frame of a new load every one of them is migrated to
-- the new modules' fields (src/migrate.lua) before anything reads it.

local Migrate = import("migrate.lua")
local Phi = import("input/phi.lua")
local Predictor = import("client/predictor.lua")
local HubLocal = import("client/hub_local.lua")
local TalkLocal = import("client/talk_local.lua")
local CutscenePlay = import("client/cutscene_play.lua")
local CutsceneView = import("client/cutscene_view.lua")
local RoomIntro = import("client/room_intro.lua")
local BossBar = import("client/boss_bar.lua")
local VoiceSubtitles = import("client/voice_subtitles.lua")
local NetHud = import("client/net_hud.lua")

local Guest = {}
Guest.STATE_SCHEMA = 1 -- resident state schema (src/reload.lua): the guest pipeline state (Guest.migrate)

Guest.NET_PERIOD = 1 / 30 -- seconds between network steps (30.0 Hz: exact harmonic of 60 FPS authority & 30 FPS AI guest)
Guest.STATUS_PERIOD = 0.25 -- seconds between view-status.txt writes (config.diagnostics)

function Guest.new()
  return { nextNet = 0, nextStatus = 0, viewError = nil, ownError = nil, netError = nil, generation = nil,
    migrations = 0, configError = nil, inputError = nil }
end

-- The pipeline state itself and the client's live states, once per load.
function Guest.migrate(state, ctx)
  local added = Migrate.fill(state, Guest.new())
  local play, m = ctx.play, ctx.modules
  if play then
    if play.view and m.View and m.View.migrate then added = added + m.View.migrate(play.view) end
    if play.own and m.Own and m.Own.migrate then added = added + m.Own.migrate(play.own, ctx.config) end
  end
  if ctx.gateState and m.Gate and m.Gate.migrate then added = added + m.Gate.migrate(ctx.gateState) end
  state.generation = ctx.generation
  state.migrations = (state.migrations or 0) + added
  return added
end

local function warn(ctx, state, key, label, ok, err)
  if not ok and err ~= state[key] then ctx.log.warning("[Hades2Together] " .. label .. ": " .. tostring(err)) end
  state[key] = not ok and err or nil
end

local PRIMARY_TO_SPECIAL = {
  WeaponStaffSwing = "WeaponStaffBall",
  WeaponDagger = "WeaponDaggerThrow",
  WeaponTorch = "WeaponTorchSpecial",
  WeaponAxe = "WeaponAxeBlock2",
  WeaponLob = "WeaponLobSpecial",
  WeaponSuit = "WeaponSuitCharged",
}

local function finite(v)
  return type(v) == "number" and v == v and math.abs(v) < math.huge
end

-- Reads live retail hero weapons and H-10 movement/sprint/blink modifiers from g.CurrentRun.Hero
-- (kept in client/guest.lua so client/play.lua remains pure without touching CurrentRun/rom.game).
local function readLiveHeroLoadout(g)
  local hero = type(g) == "table" and type(g.CurrentRun) == "table" and type(g.CurrentRun.Hero) == "table"
    and g.CurrentRun.Hero or nil
  if not hero then return nil end
  local cfg = {}
  if type(hero.Weapons) == "table" then
    for wname, equipped in pairs(hero.Weapons) do
      if equipped and PRIMARY_TO_SPECIAL[wname] then
        cfg.weaponName = wname
        cfg.specialWeapon = PRIMARY_TO_SPECIAL[wname]
        break
      end
    end
  end
  local speedMul, sprintMul, blinkMul = 1.0, nil, 1.0
  local hasSpeed, hasBlink = false, false
  if finite(hero.MoveSpeedMultiplier) and hero.MoveSpeedMultiplier > 0 then
    speedMul = speedMul * hero.MoveSpeedMultiplier
    hasSpeed = true
  end
  if finite(hero.SprintSpeedMultiplier) and hero.SprintSpeedMultiplier > 0 then
    sprintMul = hero.SprintSpeedMultiplier
  end
  if finite(hero.BlinkRangeMultiplier) and hero.BlinkRangeMultiplier > 0 then
    blinkMul = blinkMul * hero.BlinkRangeMultiplier
    hasBlink = true
  end
  if type(hero.Traits) == "table" then
    for i = 1, #hero.Traits do
      local tr = hero.Traits[i]
      if type(tr) == "table" then
        if tr.IsWeaponEnchantment and type(tr.Name) == "string" then
          cfg.aspectName = tr.Name
        end
        local pcs = tr.PropertyChanges
        if type(pcs) == "table" then
          for j = 1, #pcs do
            local pc = pcs[j]
            if type(pc) == "table" and finite(pc.ChangeValue) and pc.ChangeValue > 0 then
              local ctype = pc.ChangeType or "Multiply"
              if pc.Property == "Speed" and (pc.WeaponName == nil or pc.WeaponName == "Move") and ctype == "Multiply" then
                speedMul = speedMul * pc.ChangeValue
                hasSpeed = true
              elseif pc.WeaponName == "WeaponBlink" and pc.Property == "Range" and ctype == "Multiply" then
                blinkMul = blinkMul * pc.ChangeValue
                hasBlink = true
              elseif (pc.WeaponName == "WeaponSprint" or pc.Property == "SprintSpeed") and ctype == "Multiply" then
                sprintMul = (sprintMul or 1.25) * pc.ChangeValue
              end
            end
          end
        end
      end
    end
  end
  if hasSpeed then cfg.speedMultiplier = speedMul end
  if sprintMul then cfg.sprintMultiplier = sprintMul end
  if hasBlink then cfg.blinkRangeMultiplier = blinkMul end
  return cfg
end

-- D137 v0.2.0: Unified source-symmetric Phi -> Predictor pipeline (zero source branching,
-- zero virtual gamepad / localPad / human-native / aiLocked branches).
local function ensurePredictor(play, game, g)
  if type(play) ~= "table" then return nil end
  local loadout = readLiveHeroLoadout(g)
  if loadout and type(play.setHeroLoadout) == "function" then
    play:setHeroLoadout(loadout)
  end
  if type(play.syncPredictorContext) == "function" then
    local pred = play:syncPredictorContext(game, nil, g)
    if play.own then
      play.own.predictor = pred
      play.own.padPhase = "d137-predictor"
    end
    return pred
  end
  if not play.phiAdapter then
    play.phiAdapter = Phi.newAdapter()
  end
  if not play.predictor then
    local hx, hy = 0, 0
    if type(game) == "table" and type(game.HeroId) == "function" and type(game.location) == "function" then
      local id = game:HeroId()
      if id then
        local lx, ly = game:location(id)
        if type(lx) == "number" and type(ly) == "number" then hx, hy = lx, ly end
      end
    end
    local isBlockedFn = nil
    if type(play.isBlocked) == "function" then
      isBlockedFn = play.isBlocked
    elseif type(g) == "table" and type(g.IsLocationBlocked) == "function" then
      local stockBlocked = g.IsLocationBlocked
      local stockValid = type(g.IsLocationValid) == "function" and g.IsLocationValid or nil
      local stockSpawn = type(g.SpawnObstacle) == "function" and g.SpawnObstacle or nil
      local stockTp = type(g.Teleport) == "function" and g.Teleport or nil
      local stockExists = type(g.IdExists) == "function" and g.IdExists or nil
      isBlockedFn = function(px, py)
        if stockSpawn and stockTp and stockExists then
          local probeId = play._collisionProbeId
          if type(probeId) ~= "number" or probeId <= 0 then
            probeId = nil
          else
            local okEx, ex = pcall(stockExists, { Id = probeId })
            if not (okEx and ex == true) then probeId = nil end
          end
          if not probeId then
            local okSp, spawned = pcall(stockSpawn, {
              Name = "InvisibleTarget",
              LocationX = px,
              LocationY = py,
              Group = "Scripting",
              H2TView = true,
            })
            if okSp and type(spawned) == "number" and spawned > 0 then
              probeId = spawned
              play._collisionProbeId = probeId
            end
          else
            pcall(stockTp, { Id = probeId, OffsetX = px, OffsetY = py })
          end
          if probeId then
            local okB, blk = pcall(stockBlocked, { Id = probeId, CheckUnits = false })
            if okB and blk == true then return true end
            if stockValid then
              local heroId = type(game) == "table" and type(game.HeroId) == "function" and game:HeroId() or nil
              if not heroId and type(g.CurrentRun) == "table" and type(g.CurrentRun.Hero) == "table" then
                heroId = g.CurrentRun.Hero.ObjectId
              end
              if type(heroId) == "number" and heroId > 0 then
                local okV, valid = pcall(stockValid, {
                  Id = heroId,
                  DestinationId = probeId,
                  CheckObstacles = true,
                  CheckUnits = false,
                })
                if okV and valid == false then return true end
              end
            end
            return false
          end
        end
        local ok, blk = pcall(stockBlocked, { Location = { X = px, Y = py }, CheckUnits = false })
        return ok and blk == true
      end
    end
    play.predictor = Predictor.new({
      seat = play.seat or 1,
      x = hx,
      y = hy,
      isBlocked = isBlockedFn,
    })
  end
  if play.seat and play.predictor.seat ~= play.seat then
    play.predictor.seat = play.seat
  end
  if play.own then
    play.own.predictor = play.predictor
    play.own.padPhase = "d137-predictor"
  end
  if play.client then
    play.client.predictor = play.predictor
  end
  return play.predictor
end

-- D137 §3.3: bind guest gate local hit/hurt callbacks to Play's E_HIT / E_HURT producers.
local function bindCombatCallbacks(gateState, play, localMode)
  if type(gateState) ~= "table" then return end
  if localMode == true or type(play) ~= "table" then
    gateState.onLocalHit = nil
    gateState.onLocalHurt = nil
    gateState._combatBoundPlay = nil
    return
  end
  if gateState._combatBoundPlay == play then return end
  gateState._combatBoundPlay = play
  gateState.onLocalHit = function(triggerArgs)
    if type(play.onLocalHit) == "function" then
      return play:onLocalHit(triggerArgs)
    end
  end
  gateState.onLocalHurt = function(victim, triggerArgs)
    if type(play.onLocalHurt) == "function" then
      local args = type(triggerArgs) == "table" and triggerArgs or (type(victim) == "table" and victim or nil)
      if type(args) ~= "table" then return nil end
      -- D137 W5-B (Astra Blocker #2): resolve projectile puppet -> authoritative snapshot
      -- canonical u32 ID (ent.pid -> ent.id -> tonumber(k:match(":p(%d+)$"))); never forge
      -- a projKey from a local client puppet ObjectId.
      local localProjId = args.projectileId or args.ProjectileId
      if type(localProjId) == "number" and args.projKey == nil then
        local puppets = play.view and play.view.puppets
        local p = type(puppets) == "table" and type(puppets.byId) == "table" and puppets.byId[localProjId] or nil
        if type(p) == "table" and p.k ~= nil then
          local newest = play.view and play.view.snaps and play.view.snaps[#play.view.snaps] or nil
          local ent = newest and type(newest.byKey) == "table" and newest.byKey[p.k] or nil
          local pid = nil
          if type(ent) == "table" then
            if type(ent.pid) == "number" and ent.pid >= 0 and ent.pid <= 4294967295 and ent.pid % 1 == 0 then
              pid = math.floor(ent.pid)
            elseif type(ent.id) == "number" and ent.id >= 0 and ent.id <= 4294967295 and ent.id % 1 == 0 then
              pid = math.floor(ent.id)
            elseif type(ent.k) == "string" then
              local kNum = tonumber(ent.k:match(":p(%d+)$"))
              if kNum and kNum >= 0 and kNum <= 4294967295 and kNum % 1 == 0 then
                pid = math.floor(kNum)
              end
            end
          end
          if pid == nil then
            if type(p.pid) == "number" and p.pid >= 0 and p.pid <= 4294967295 and p.pid % 1 == 0 then
              pid = math.floor(p.pid)
            elseif type(p.k) == "string" then
              local kNum = tonumber(p.k:match(":p(%d+)$"))
              if kNum and kNum >= 0 and kNum <= 4294967295 and kNum % 1 == 0 then
                pid = math.floor(kNum)
              end
            end
          end
          if pid == nil then
            return nil, "unresolved_proj_key"
          end
          local enriched = {}
          for k, v in pairs(args) do enriched[k] = v end
          enriched.projKey = pid
          enriched.projWireKey = p.k
          return play:onLocalHurt(enriched)
        end
      end
      return play:onLocalHurt(args)
    end
  end
end

local function stepAgentBridge(state, ctx, play, now)
  if not play then return end
  if type(play.ensureAgentBridge) == "function" then play:ensureAgentBridge() end
  local bridge = play.agentBridge
  if not bridge then return end
  local g = ctx and ctx.g or nil
  local loading = ctx and ctx.gateState and ctx.gateState.following
  if play.view and type(g) == "table" then
    local hubName = type(g.CurrentHubRoom) == "table" and g.CurrentHubRoom.Name or nil
    local runRoom = type(g.CurrentRun) == "table" and g.CurrentRun.CurrentRoom or nil
    play.view.loadedRoomName = (not loading and type(runRoom) == "table" and runRoom.Name) or hubName or nil
  end
  local snaps = play.view and play.view.snaps
  local newest = snaps and snaps[#snaps] or nil
  local ok, err = pcall(bridge.step, bridge, play, play.client, newest, now, g)
  warn(ctx, state, "bridgeError", "agent bridge", ok, err)
end

local function pauseMenuOpen(ctx)
  local data = (ctx and ctx.data) or (type(rom) == "table" and rom.data or nil)
  if type(data) ~= "table" or type(data.h2t_is_pause_menu_open) ~= "function" then
    return false
  end
  local ok, open = pcall(data.h2t_is_pause_menu_open)
  return ok and open == true
end

-- One draw frame. ctx: g (stock game), play (client/play.lua object), game
-- (the play side Game), gateState, modules (the active Gate, GateStatus,
-- View, Own), config, log (rom.log: warnings only), puppetReport (the
-- coordinator's info logger for puppets), gui, data, generation (reload count), now.
function Guest.frame(state, ctx)
  if state.generation ~= ctx.generation then Guest.migrate(state, ctx) end
  local g, play, game, gateState, m, now = ctx.g, ctx.play, ctx.game, ctx.gateState, ctx.modules, ctx.now
  ensurePredictor(play, game, g)
  local modalOpen = m.GuestUi and m.GuestUi.modalOpen(play.view) or false
  local pauseOpen = pauseMenuOpen(ctx)
  local menuOpen = ((ctx.gui and ctx.gui.is_open and ctx.gui.is_open()) or modalOpen or pauseOpen) == true
  if now >= state.nextNet then
    if state.nextNet == 0 or now - state.nextNet > 0.25 then
      state.nextNet = now + Guest.NET_PERIOD
    else
      state.nextNet = state.nextNet + Guest.NET_PERIOD
    end
    local ok, err = pcall(play.step, play, game, menuOpen)
    warn(ctx, state, "netError", "player network failed", ok, err)
  elseif type(play.pollIncoming) == "function" then
    local ok, err = pcall(play.pollIncoming, play)
    warn(ctx, state, "netError", "player network failed", ok, err)
  end
  -- The puppet log is the coordinator's (ctx.puppetReport, src/reload.lua).
  -- A closure here that only calls an upvalue has no _ENV, and Hell2Modding's
  -- rom.log.* then raises "Optional has no value" (purge-1 regression: every
  -- view frame failed, no puppet drawn). A report from an earlier copy is replaced.
  if play.view.puppets.report ~= ctx.puppetReport then play.view.puppets.report = ctx.puppetReport end
  if gateState and play.view.puppets.gate ~= gateState then play.view.puppets.gate = gateState end
  -- Audit B #9: a follow that loads too long fails, is reported and retried.
  if gateState then
    -- Hidden local spawns of an earlier frame are destroyed now (D079: by frame, not by a wait).
    local framed, frameFailure = pcall(m.Gate.frame, gateState, g)
    if not framed then ctx.log.warning("[Hades2Together] guest gate frame: " .. tostring(frameFailure)) end
    -- D136 S2: pure unidirectional room visual projection Visual = f(State) on the draw pass.
    if ctx.headless ~= true and type(m.Gate.projectRoomVisuals) == "function" then
      local projOk, projErr = pcall(m.Gate.projectRoomVisuals, gateState, g)
      if not projOk then ctx.log.warning("[Hades2Together] guest room visual projection: " .. tostring(projErr)) end
    end
    local watched, failure = pcall(m.Gate.watchFollow, gateState, g, now, ctx.config.followTimeout)
    if not watched then ctx.log.warning("[Hades2Together] guest view follow watch: " .. tostring(failure)) end
  end
  -- D095: attach coroutine-scoped cutscene replay hooks onto the guest gate registry.
  if gateState and gateState.installed and play.view then
    play.view.cutscenePlay = play.view.cutscenePlay or CutscenePlay.new()
    if play.view.cutscenePlay.attachedHooks ~= gateState.hooks or play.view.cutscenePlay.attachedGen ~= ctx.generation then
      local okAttach, errAttach = pcall(CutscenePlay.attach, gateState, g, play.view.cutscenePlay)
      if okAttach then
        play.view.cutscenePlay.attachedGen = ctx.generation
      else
        warn(ctx, state, "cutsceneAttachError", "cutscene play hooks", false, errAttach)
      end
    end
  end
  local loading = gateState and gateState.following
  -- The Crossroads local mode (D068, client/hub_local.lua): while local, the
  -- view neither follows nor draws the authority room and the own seat does
  -- not reconcile (the local Crossroads is this seat's own).
  play.view.hub = play.view.hub or HubLocal.new()
  local hubOk, localMode = pcall(HubLocal.frame, play.view.hub, play.view, g, m.Gate, gateState)
  warn(ctx, state, "hubError", "crossroads local mode", hubOk, localMode)
  if hubOk and localMode then
    bindCombatCallbacks(gateState, play, true)
    -- Release any residual H2TOwnSeat block/pause state when returning to Crossroads local mode (e.g. after death).
    local own = play.own
    if own and (own.blocked or own.blockMode) and m.Own and type(m.Own.release) == "function" then
      local heroId = game and type(game.HeroId) == "function" and game:HeroId() or nil
      pcall(m.Own.release, own, g, nil, heroId, now)
    end
    -- The authority room's events are not played while local.
    play.view.events = {}
    if play.view.roomIntro then RoomIntro.cancel(play.view.roomIntro, g, "hub_local") end
    if play.view.bossBar and (play.view.bossBar.shown or next(play.view.bossBar.bars or {}) ~= nil) then
      BossBar.clear(play.view.bossBar, g)
    end
    -- A shared dialogue (a main story sync point, hub H7, §4) and hub-entry
    -- cutscenes (D095: StartDeathLoopPresentation / HubPostCreditsStartPresentation):
    -- this window presents them in its own Crossroads from the newest snap2.
    local newest = play.view.snaps[#play.view.snaps]
    if newest and newest.room then
      local names = m.View.names and m.View.names(newest) or nil
      if m.DialogueView then
        play.view.talkView = play.view.talkView or m.DialogueView.new()
        local okTalk, talkErr = pcall(m.DialogueView.update, play.view.talkView, g, newest.room.dlg, play.seat, now, play.view.newestAt,
          names, play.view.talk)
        if okTalk then pcall(m.DialogueView.updateGather, play.view.talkView, g, newest.room.gat, play.seat, names) end
        warn(ctx, state, "talkLocalError", "shared dialogue in local mode", okTalk, talkErr)
      end
      play.view.cutscenePlay = play.view.cutscenePlay or CutscenePlay.new()
      local okCp, errCp = pcall(CutscenePlay.update, play.view.cutscenePlay, g, newest.room.cut, play.seat, play.view.cutscene,
        newest.room.inst, { localMode = true, hubMode = play.view.hub.mode, loading = loading })
      warn(ctx, state, "cutscenePlayError", "hub cutscene replay", okCp, errCp)
      play.view.cutsceneView = play.view.cutsceneView or CutsceneView.new()
      local okCv, errCv = pcall(CutsceneView.update, play.view.cutsceneView, g, newest.room.cut, play.seat, now, play.view.newestAt,
        names, play.view.cutscene, newest.room.inst, function() CutscenePlay.cancel(play.view.cutscenePlay, g, "skipped") end)
      warn(ctx, state, "cutsceneViewError", "hub cutscene view", okCv, errCv)
    end
    if not loading and play.view then
      play.view.voiceSubtitles = play.view.voiceSubtitles or VoiceSubtitles.new()
      local okSub, subErr = pcall(VoiceSubtitles.update, play.view.voiceSubtitles, g, play.view.partyVoice, now, "hub_local")
      warn(ctx, state, "voiceSubtitlesError", "voice subtitles", okSub, subErr)
      play.view.netHud = play.view.netHud or NetHud.new()
      local okHud, hudErr = pcall(NetHud.update, play.view.netHud, g, play, now, "hub_local", ctx.config.showNetHud ~= false)
      warn(ctx, state, "netHudError", "net hud", okHud, hudErr)
    end
    if not loading and play.view then
      play.view.netHud = play.view.netHud or NetHud.new()
      local hudInst = play.view.snaps[#play.view.snaps] and play.view.snaps[#play.view.snaps].room and play.view.snaps[#play.view.snaps].room.inst or "dungeon"
      local okHud, hudErr = pcall(NetHud.update, play.view.netHud, g, play, now, hudInst, ctx.config.showNetHud ~= false)
      warn(ctx, state, "netHudError", "net hud", okHud, hudErr)
    end
    stepAgentBridge(state, ctx, play, now)
    if ctx.config.diagnostics == true and now >= state.nextStatus then
      state.nextStatus = now + Guest.STATUS_PERIOD
      Guest.publish(state, ctx)
    end
    return
  end
  bindCombatCallbacks(gateState, play, false)
  local room = g.CurrentRun and g.CurrentRun.CurrentRoom
  local updated, reason = pcall(m.View.update, play.view, g, now, play.seat, game:HeroId(),
    not loading and room and room.Name or nil)
  if updated and reason and gateState and not loading then
    local followMeta = play.view.roomMeta
    local follow = play.view.follow
    if type(followMeta) ~= "table" and type(follow) == "table" then
      followMeta = follow
    elseif type(followMeta) == "table" and type(follow) == "table"
      and followMeta.inst == follow.inst and not followMeta.challengeEncounterName and follow.challengeEncounterName then
      followMeta = {
        name = followMeta.name,
        inst = followMeta.inst,
        flipped = followMeta.flipped,
        encounterName = followMeta.encounterName,
        encounterSpawns = followMeta.encounterSpawns,
        challengeEncounterName = follow.challengeEncounterName,
      }
    end
    if followMeta and type(m.Gate.setRoomMeta) == "function" then
      pcall(m.Gate.setRoomMeta, gateState, followMeta)
    end
    local followed, failure = pcall(m.Gate.follow, gateState, g, reason, now, follow)
    if not followed then ctx.log.warning("[Hades2Together] guest view follow: " .. tostring(failure)) end
  end
  if not updated and reason ~= state.viewError and play.view.errorTrace then
    ctx.log.warning("[Hades2Together] guest view trace: " .. tostring(play.view.errorTrace))
  end
  warn(ctx, state, "viewError", "guest view", updated, reason)
  -- D075: this seat's private dialogue, played here with the stock narrative.
  if play.view.talkLocal and play.client then
    local client = play.client
    -- One uplink per seat (a reload keeps the live objects: link them here).
    play.view.uplink = play.view.uplink or play.view.talkLocal.uplink
    play.view.talkLocal.uplink = play.view.uplink
    local mpApi = play.mpApi or (client and client.mpApi) or (play.view and play.view.mpApi)
    local talkOk, talkErr = pcall(TalkLocal.frame, play.view.talkLocal, g,
      function(msg)
        local t = type(msg) == "table" and msg.t or nil
        if type(mpApi) == "table" then
          if (t == "seatDelta" or t == "seatCommit") and type(mpApi.seatUplink) == "function" then
            return mpApi.seatUplink(msg)
          elseif type(mpApi.talkLocal) == "function" then
            return mpApi.talkLocal(msg)
          end
        end
        return nil, "mp_api_unavailable"
      end, m.Gate, gateState, play.view.puppets)
    warn(ctx, state, "talkError", "private dialogue", talkOk, talkErr)
  end
  local own = play.own
  if own then
    local view = play.view
    local ownPauseOpen = pauseMenuOpen(ctx)
    local started = not loading and room and room.H2TGuestStarted == true
    local cfgOk, cfgErr = pcall(game.UpdateOwnConfig, game, view.ownConfig, now, started)
    warn(ctx, state, "configError", "own seat configuration", cfgOk, cfgErr)
    if type(game.LocalWeaponFires) == "function" then
      pcall(m.Own.localActions, own, game:LocalWeaponFires())
    end
    local newest = view.snaps[#view.snaps]
    local aligned = newest and not loading and room and newest.room.name == room.Name
      and view.alignedInst == newest.room.inst and newest or nil
    local ownModalOpen = m.GuestUi and m.GuestUi.modalOpen(play.view) or false
    local aiLocked = type(play.isAiLocked) == "function" and play:isAiLocked() == true
    local ownMenuOpen = (not aiLocked) and (((ctx.gui and ctx.gui.is_open and ctx.gui.is_open()) or ownModalOpen or ownPauseOpen) == true) or false
    local ownOk, ownErr = pcall(m.Own.frame, own, g, now, aligned, play.seat, game:HeroId(),
      ownMenuOpen, view,
      function(values) return type(game.ApplyOwnHud) == "function" and game:ApplyOwnHud(values) or nil, 0 end, nil)
    warn(ctx, state, "ownError", "own seat", ownOk, ownErr)
  end
  if not loading and play.view then
    play.view.netHud = play.view.netHud or NetHud.new()
    local hudInst = play.view.snaps[#play.view.snaps] and play.view.snaps[#play.view.snaps].room and play.view.snaps[#play.view.snaps].room.inst or "dungeon"
    local okHud, hudErr = pcall(NetHud.update, play.view.netHud, g, play, now, hudInst, ctx.config.showNetHud ~= false)
    warn(ctx, state, "netHudError", "net hud", okHud, hudErr)
  end
  stepAgentBridge(state, ctx, play, now)
  if ctx.config.diagnostics == true and now >= state.nextStatus then
    state.nextStatus = now + Guest.STATUS_PERIOD
    Guest.publish(state, ctx)
  end
end

-- view-status.txt (config.diagnostics): the view, own seat and gate lines.
function Guest.publish(state, ctx)
  local play, m = ctx.play, ctx.modules
  local extra = { "connection=" .. tostring(play.connection) .. " seat=" .. tostring(play.seat),
    ("guestPipeline generation=%s migrations=%d"):format(tostring(state.generation), state.migrations or 0) }
  if ctx.game and ctx.game.SavedGamesRedirectLine then
    local okRedir, redirLine = pcall(ctx.game.SavedGamesRedirectLine, ctx.game)
    if okRedir and type(redirLine) == "string" then extra[#extra + 1] = redirLine end
  end
  -- D088: the player's own closure file (client/closure_file.lua, Play:closureStep).
  local c = play.closure
  if c then
    local w, a = c.written, c.ack
    extra[#extra + 1] = ("closureFile state=%s sentId=%s sentBytes=%s sentDigest=%s ack=%s path=%s bytes=%s digest=%s keys=%s dir=%s why=%s"):format(
      tostring(c.state), tostring(c.id or "none"), tostring(c.bytes or "none"), tostring(c.digest or "none"),
      a and ("%s:applied=%d:refused=%d:dropped=%d"):format(a.result, a.applied, a.refused, a.dropped) or "none",
      tostring(w and w.path or "none"):gsub("%s", "_"), tostring(w and w.bytes or "none"), tostring(w and w.digest or "none"),
      tostring(w and w.keys or "none"), tostring(w and w.dir or "none"), tostring(c.why or c.pending or "none"):gsub("%s", "_"))
  end
  if play.view.hub then pcall(HubLocal.lines, play.view.hub, ctx.g, extra) end
  if state.viewError then
    extra[#extra + 1] = "viewError=" .. tostring(state.viewError):gsub("[%z\1-\31\127]", " "):sub(1, 200)
    if play.view.errorTrace then extra[#extra + 1] = "viewErrorTrace=" .. tostring(play.view.errorTrace):gsub("[%z\1-\31\127]+", " | "):sub(1, 600) end
  end
  if play.seat and play.predictor.seat ~= play.seat then
    play.predictor.seat = play.seat
  end
  if play.own then
    pcall(m.Own.lines, play.own, ctx.now, extra)
    local game = ctx.game
    if game and game.OwnConfigLine then
      local ok, line = pcall(game.OwnConfigLine, game)
      extra[#extra + 1] = ok and line or ("ownConfig error=" .. tostring(line):gsub("%s", "_"):sub(1, 160))
    end
    if game and game.GuestHudLine then
      local ok, line = pcall(game.GuestHudLine, game)
      extra[#extra + 1] = ok and line or ("guestHud error=" .. tostring(line):gsub("%s", "_"):sub(1, 160))
    end
    if state.configError then extra[#extra + 1] = "configError=" .. tostring(state.configError):gsub("[%z\1-\31\127]", " "):sub(1, 200) end
    if state.inputError then extra[#extra + 1] = "inputError=" .. tostring(state.inputError):gsub("[%z\1-\31\127]", " "):sub(1, 200) end
    if state.ownError then extra[#extra + 1] = "ownError=" .. tostring(state.ownError):gsub("[%z\1-\31\127]", " "):sub(1, 200) end
  end
  return pcall(m.View.publish, (os.getenv("USERPROFILE") or ".") .. "\\Hades2Together\\view-status.txt",
    play.view, ctx.g, m.GateStatus, ctx.gateState, extra)
end

return Guest
