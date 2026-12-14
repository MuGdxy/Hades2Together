// Thin MVP View controller: calls Tauri 2 `invoke` commands backed directly by `h2t-core`.
// All UI strings come from external locale JSON assets via window.H2T_I18N.
(function () {
  const hasTauri = Boolean(window.__TAURI__ && window.__TAURI__.core && window.__TAURI__.core.invoke);
  const t = (key, vars, fallback) =>
    window.H2T_I18N ? window.H2T_I18N.t(key, vars, fallback) : (fallback ?? key);
  const getLang = () => (window.H2T_I18N ? window.H2T_I18N.getLang() : "en");

  async function invoke(cmd, args = {}) {
    if (!hasTauri) {
      throw new Error(`Tauri runtime not detected [cmd=${cmd}]`);
    }
    return window.__TAURI__.core.invoke(cmd, args);
  }

  async function syncLanguageConfig(lang) {
    if (!hasTauri || !lang) return;
    try {
      cachedConfig = await invoke("cmd_set_language", { language: lang });
    } catch (_err) {
      // Ignore transient errors so UI language switch stays responsive.
    }
  }

  let selectedPresetId = "guide-newcomer";
  let selectedVoiceId = "moyuan_guide";
  let runtimePromptDismissed = false;
  let lastEnv = null;
  let cachedPresets = null;
  let cachedRoomSaves = [];
  let cachedAppearance = null;
  let cachedConfig = null;
  let cachedVoices = null;
  let launcherInfo = null;
  let lastUpdateReport = null;
  let cachedCatalog = null;
  let pendingModalAction = null;
  let updateState = "idle"; // idle | checking | ready | failed
  let lastReadiness = null;
  let lastSession = null;
  let sessionPollTimer = null;
  let sessionPollInFlight = false;
  let currentView = "simple"; // simple | advanced
  let simpleMaxPlayers = 4;
  let lastLobbyStatus = null;
  let lobbyPollTimer = null;
  let lobbyPollInFlight = false;
  let lobbyModeHint = "steam";
  let simpleJoinParseSeq = 0;
  let simpleJoinDebounce = null;
  let lastParsedJoin = null;
  let lastParsedJoinError = false;
  let copyFeedbackTimer = null;
  let modDownloading = false;
  let steamFriendsOpen = false;
  let steamFriendsLoading = false;
  let steamFriendsList = [];
  let steamFriendsError = "";
  let steamFriendsSearchDebounce = null;
  const invitedSteamIds = new Set();
  let steamListenerStatus = null;
  let steamListenerInFlight = false;
  let steamListenerTimer = null;
  let lastVoiceModels = null;
  let voiceModelsPollTimer = null;
  let voiceModelsPollInFlight = false;
  let lastObsStatus = null;
  let obsPollTimer = null;
  let obsPollInFlight = false;

  const DEFAULT_AI_PRESETS = [
    { id: "guide-newcomer", characterNameEn: "Moyuan", nameEn: "Newcomer Underworld Guide" },
    { id: "guide-veteran", characterNameEn: "Qinglan", nameEn: "Co-op Mechanics Guide" },
    { id: "rookie", characterNameEn: "Starlight", nameEn: "Curious Rookie Partner" },
  ];

  function formatFriendlyError(err) {
    const raw = err instanceof Error ? err.message : String(err || "");
    const trimmed = raw.trim();
    if (trimmed.startsWith("{")) {
      try {
        const parsed = JSON.parse(trimmed);
        if (parsed && typeof parsed.message === "string" && parsed.message.trim()) {
          return parsed.message.trim();
        }
      } catch (_) {
        // fall through to raw string
      }
    }
    return trimmed;
  }

  function showSimpleError(msg) {
    const el = document.getElementById("simple-error-bar");
    if (!el) return;
    const text = (msg || "").trim();
    if (!text) {
      el.hidden = true;
      el.textContent = "";
    } else {
      el.hidden = false;
      el.textContent = text;
    }
  }

  function setView(viewName) {
    currentView = viewName === "advanced" ? "advanced" : "simple";
    const simpleEl = document.getElementById("view-simple");
    const advEl = document.getElementById("view-advanced");
    const toggleBtn = document.getElementById("btn-toggle-view");
    if (simpleEl) simpleEl.hidden = currentView !== "simple";
    if (advEl) advEl.hidden = currentView !== "advanced";
    if (toggleBtn) {
      toggleBtn.classList.toggle("in-advanced", currentView === "advanced");
      toggleBtn.textContent =
        currentView === "advanced" ? t("app.viewSimpleBtn") : t("app.viewAdvancedBtn");
    }
  }

  function openAdvancedTab(tabName) {
    setView("advanced");
    switchTab(tabName);
  }

  function openRoomDetails() {
    const details = document.getElementById("room-details");
    if (details) details.open = true;
  }

  function renderTopReadinessAndSimpleBanner() {
    const topPill = document.getElementById("top-readiness-pill");
    const quickBtn = document.getElementById("btn-top-quick-fix");
    const banner = document.getElementById("simple-readiness-banner");
    const bannerText = document.getElementById("simple-readiness-text");
    const simpleDlBtn = document.getElementById("btn-simple-download-mod");
    const simpleLocBtn = document.getElementById("btn-simple-locate-game");

    if (!lastReadiness) {
      if (topPill) {
        topPill.className = "ready-pill";
        topPill.textContent = hasTauri ? t("app.readyPillChecking") : t("app.readyPillPreview");
      }
      if (quickBtn) quickBtn.hidden = true;
      if (banner) banner.hidden = true;
      return;
    }

    const gameOk = Boolean(lastReadiness.gameExeFound && lastReadiness.gameContentFound);
    const modOk = Boolean(lastReadiness.modSource && lastReadiness.loaderDllFound);

    if (gameOk && modOk) {
      if (topPill) {
        topPill.className = "ready-pill ok";
        topPill.textContent = t("app.readyPillOk");
        topPill.title = lastReadiness.shipDir || "";
      }
      if (quickBtn) quickBtn.hidden = true;
      if (banner) banner.hidden = true;
      return;
    }

    if (topPill) {
      topPill.className = "ready-pill warn";
      topPill.textContent = !gameOk ? t("app.readyPillMissingGame") : t("app.readyPillMissingMod");
    }
    if (quickBtn) {
      quickBtn.hidden = false;
      quickBtn.disabled = modDownloading;
      if (!modOk) {
        quickBtn.dataset.action = "download-mod";
        quickBtn.textContent = modDownloading ? t("room.downloadingMod") : t("app.quickDownloadMod");
      } else {
        quickBtn.dataset.action = "locate-game";
        quickBtn.textContent = t("app.quickLocateGame");
      }
    }
    if (banner && bannerText) {
      banner.hidden = false;
      bannerText.textContent = !gameOk
        ? t("simple.readinessAlertGame")
        : t("simple.readinessAlertMod");
    }
    if (simpleDlBtn) {
      simpleDlBtn.hidden = modOk;
      simpleDlBtn.disabled = modDownloading;
      simpleDlBtn.textContent = modDownloading ? t("room.downloadingMod") : t("app.quickDownloadMod");
    }
    if (simpleLocBtn) {
      simpleLocBtn.hidden = gameOk;
    }
  }

  function renderReadinessBar() {
    const gameChip = document.getElementById("readiness-game-chip");
    const modChip = document.getElementById("readiness-mod-chip");
    const dlModBtn = document.getElementById("btn-download-mod");
    const issuesBar = document.getElementById("readiness-issues-bar");

    if (!lastReadiness) {
      if (gameChip) {
        gameChip.className = "status-chip";
        gameChip.textContent = hasTauri ? t("room.readinessChecking") : t("env.previewFallback");
      }
      if (modChip) {
        modChip.className = "status-chip";
        modChip.textContent = t("room.modPending");
      }
      if (dlModBtn) dlModBtn.hidden = true;
      if (issuesBar) issuesBar.hidden = true;
      renderTopReadinessAndSimpleBanner();
      return;
    }

    const gameOk = Boolean(lastReadiness.gameExeFound && lastReadiness.gameContentFound);
    const modOk = Boolean(lastReadiness.modSource && lastReadiness.loaderDllFound);

    if (gameChip) {
      gameChip.className = "status-chip " + (gameOk ? "ok" : "warn");
      gameChip.textContent = gameOk ? t("room.gameReady") : t("room.gameMissing");
      gameChip.title = lastReadiness.shipDir || "";
    }
    if (modChip) {
      modChip.className = "status-chip " + (modOk ? "ok" : "warn");
      modChip.textContent = modOk ? t("room.modReady") : t("room.modMissing");
      modChip.title = lastReadiness.modSource || "";
    }
    if (dlModBtn) {
      dlModBtn.hidden = modOk;
    }
    if (issuesBar) {
      const issues = Array.isArray(lastReadiness.issues) ? lastReadiness.issues : [];
      issuesBar.textContent = "";
      if (issues.length === 0) {
        issuesBar.hidden = true;
      } else {
        issuesBar.hidden = false;
        issues.forEach((issue) => {
          const line = document.createElement("div");
          line.textContent = `• ${issue.message} — ${issue.actionHint}`;
          issuesBar.appendChild(line);
        });
      }
    }
    renderTopReadinessAndSimpleBanner();
  }

  function formatProcessRole(role, fallbackLabel) {
    if (role === "authority") return t("room.roleAuthority");
    if (role === "client") return t("room.roleClient");
    if (role === "ai_client") return t("room.roleAiClient");
    if (role === "voice_companion") return t("room.roleVoiceCompanion");
    return fallbackLabel || role;
  }

  function renderSessionStatus() {
    const chip = document.getElementById("session-state-chip");
    const stopBtn = document.getElementById("btn-stop-game");
    const card = document.getElementById("session-processes-card");
    const badge = document.getElementById("session-running-badge");
    const list = document.getElementById("session-processes-list");

    const procs = lastSession && Array.isArray(lastSession.processes) ? lastSession.processes : [];
    const active = Boolean(lastSession && lastSession.active);
    const runningCount = lastSession ? Number(lastSession.runningCount || 0) : 0;

    if (chip) {
      if (active) {
        const pids = procs
          .filter((p) => p.alive)
          .map((p) => p.pid)
          .join(", ");
        chip.className = "status-chip running";
        chip.textContent = t("room.sessionRunning", { count: runningCount, pids });
      } else {
        chip.className = "status-chip";
        chip.textContent = t("room.sessionIdle");
      }
    }

    if (stopBtn) {
      stopBtn.hidden = !active;
    }

    if (card && list) {
      if (procs.length === 0) {
        card.hidden = true;
        list.textContent = "";
      } else {
        card.hidden = false;
        if (badge) {
          badge.textContent = active
            ? t("room.processesRunningBadge", { count: runningCount })
            : t("room.processesStoppedBadge");
        }
        list.textContent = "";
        procs.forEach((proc) => {
          const row = document.createElement("div");
          row.className = "process-row";

          const left = document.createElement("div");
          const title = document.createElement("div");
          title.className = "proc-title";
          title.textContent = `${formatProcessRole(proc.role, proc.label)} (PID ${proc.pid})`;
          const meta = document.createElement("div");
          meta.className = "proc-meta";
          meta.textContent = t("room.processLogPath", { path: proc.logPath || "" });
          left.appendChild(title);
          left.appendChild(meta);

          const statusBadge = document.createElement("span");
          statusBadge.className = "proc-badge " + (proc.alive ? "alive" : "exited");
          statusBadge.textContent = proc.alive
            ? t("room.procAlive")
            : t("room.procExited", {
                code: proc.exitCode === null || proc.exitCode === undefined ? "-" : proc.exitCode,
              });

          row.appendChild(left);
          row.appendChild(statusBadge);
          list.appendChild(row);
        });
      }
    }
    renderSimpleLobbyState();
  }

  function renderRoomSaveSelect() {
    const sel = document.getElementById("simple-room-save");
    const newWrap = document.getElementById("simple-new-save-wrap");
    if (!sel) return;
    const prevValue = sel.value;
    sel.textContent = "";

    const saves = Array.isArray(cachedRoomSaves) ? cachedRoomSaves : [];
    saves.forEach((save) => {
      const opt = document.createElement("option");
      opt.value = save.id;
      const statusText = save.lastMap ? save.lastMap : t("simple.roomSaveNewWorld");
      opt.textContent = t("simple.roomSaveOption", {
        name: save.name || save.id,
        status: statusText,
      });
      sel.appendChild(opt);
    });

    const createOpt = document.createElement("option");
    createOpt.value = "__new__";
    createOpt.textContent = t("simple.roomSaveCreateOption");
    sel.appendChild(createOpt);

    if (prevValue && (prevValue === "__new__" || saves.some((s) => s.id === prevValue))) {
      sel.value = prevValue;
    } else if (saves.length > 0) {
      sel.value = saves[0].id;
    } else {
      sel.value = "__new__";
    }

    if (newWrap) {
      newWrap.hidden = sel.value !== "__new__";
    }
  }

  async function refreshRoomSaves() {
    if (!hasTauri) {
      cachedRoomSaves = [];
      renderRoomSaveSelect();
      return;
    }
    try {
      const list = await invoke("cmd_list_room_saves");
      cachedRoomSaves = Array.isArray(list) ? list : [];
    } catch (_) {
      cachedRoomSaves = [];
    }
    renderRoomSaveSelect();
  }

  function renderSimpleMaxPlayersButtons() {
    document.querySelectorAll("#simple-max-players-group .seg-btn").forEach((btn) => {
      const n = Number(btn.dataset.maxPlayers || 4);
      btn.textContent = t("simple.playersOption", { n });
      btn.classList.toggle("active", n === simpleMaxPlayers);
      btn.setAttribute("aria-pressed", String(n === simpleMaxPlayers));
    });
  }

  function getPresetCharacterName(preset, isEn) {
    if (!preset) return "";
    const fallbackChar = isEn
      ? (preset.characterNameEn || preset.characterNameZh || preset.nameEn || preset.nameZh || preset.id)
      : (preset.characterNameZh || preset.characterNameEn || preset.nameZh || preset.nameEn || preset.id);
    if (preset.builtin === false) {
      return fallbackChar;
    }
    return t(`preset.${preset.id}.charName`, null, fallbackChar);
  }

  function getPresetRoleLabel(preset, isEn) {
    if (!preset) return "";
    const fallbackName = isEn
      ? (preset.nameEn || preset.nameZh || preset.id)
      : (preset.nameZh || preset.nameEn || preset.id);
    if (preset.builtin === false) {
      return fallbackName;
    }
    return t(`preset.${preset.id}.name`, null, fallbackName);
  }

  function getPresetCardLabel(preset, isEn) {
    const charName = getPresetCharacterName(preset, isEn);
    const roleLabel = getPresetRoleLabel(preset, isEn);
    if (charName && roleLabel && charName !== roleLabel) {
      return `${charName} \u00b7 ${roleLabel}`;
    }
    return charName || roleLabel || preset.id;
  }

  function getSelectedAiDisplayName() {
    const list = Array.isArray(cachedPresets) && cachedPresets.length > 0 ? cachedPresets : DEFAULT_AI_PRESETS;
    const preset = list.find((p) => p.id === selectedPresetId);
    if (!preset) return selectedPresetId || null;
    return getPresetCharacterName(preset, getLang() === "en");
  }

  function renderSimpleAiPresetPills() {
    const wrap = document.getElementById("simple-ai-presets");
    if (!wrap) return;
    const list = Array.isArray(cachedPresets) && cachedPresets.length > 0 ? cachedPresets : DEFAULT_AI_PRESETS;
    const isEn = getLang() === "en";
    wrap.textContent = "";
    list.forEach((p) => {
      const label = getPresetCardLabel(p, isEn);
      const pill = document.createElement("button");
      pill.type = "button";
      pill.className = "preset-pill" + (p.id === selectedPresetId ? " active" : "");
      pill.textContent = label;
      pill.addEventListener("click", () => {
        selectedPresetId = p.id;
        const advInput = document.getElementById("agent-selected");
        if (advInput) advInput.value = p.id;
        renderSimpleAiPresetPills();
        renderPresets();
      });
      wrap.appendChild(pill);
    });
  }

  function renderSimpleJoinPreview() {
    const input = document.getElementById("simple-join-uri");
    const box = document.getElementById("simple-join-preview");
    if (!box) return;
    const raw = input ? input.value.trim() : "";
    box.classList.remove("ok", "invalid");
    if (!raw) {
      box.textContent = t("simple.joinPreviewEmpty");
      return;
    }
    if (lastParsedJoinError) {
      box.classList.add("invalid");
      box.textContent = t("simple.joinPreviewInvalid");
      return;
    }
    if (!lastParsedJoin) {
      box.textContent = t("simple.joinPreviewEmpty");
      return;
    }
    box.classList.add("ok");
    if (lastParsedJoin.scheme === "h2t-room") {
      box.textContent = t("simple.joinPreviewRoom", {
        room: lastParsedJoin.joinCode || "",
        host: lastParsedJoin.host || "127.0.0.1",
        port: lastParsedJoin.port || 27782,
      });
    } else if (lastParsedJoin.mode === "steam") {
      box.textContent = t("simple.joinPreviewSteam", {
        lobby: lastParsedJoin.lobbyId || "",
      });
    } else if (lastParsedJoin.mode === "cloud") {
      box.textContent = t("simple.joinPreviewCloud", {
        code: lastParsedJoin.joinCode || "",
      });
    } else {
      box.textContent = t("simple.joinPreviewLan", {
        host: lastParsedJoin.host || "127.0.0.1",
        port: lastParsedJoin.port || 27780,
      });
    }
  }

  function parseJoinUriFallback(raw) {
    const mSteam = /^steam:\/\/joinlobby\/1145350\/([1-9]\d{4,19})(?:\/([1-9]\d{4,19}))?$/.exec(raw);
    if (mSteam) {
      return { mode: "steam", lobbyId: mSteam[1], hostSteamId: mSteam[2] || null };
    }
    if (raw.startsWith("h2t://room?")) {
      const qs = new URLSearchParams(raw.slice("h2t://room?".length));
      const host = (qs.get("host") || "").trim();
      const room = (qs.get("room") || qs.get("code") || "").trim();
      if (host && /^[A-Za-z0-9_-]{3,32}$/.test(room)) {
        return {
          scheme: "h2t-room",
          mode: "lan",
          host,
          port: Number(qs.get("port") || 27782),
          joinCode: room,
        };
      }
      return null;
    }
    if (raw.startsWith("h2t://join?")) {
      const qs = new URLSearchParams(raw.slice("h2t://join?".length));
      const mode = (qs.get("mode") || "steam").toLowerCase();
      if (mode === "steam" && /^[1-9]\d{4,19}$/.test(qs.get("lobby") || "")) {
        return { mode: "steam", lobbyId: qs.get("lobby") };
      }
      if (mode === "lan" && (qs.get("host") || "").trim()) {
        return { mode: "lan", host: qs.get("host").trim(), port: Number(qs.get("port") || 27780) };
      }
      if (mode === "cloud" && /^[A-Za-z0-9_-]{4,32}$/.test(qs.get("code") || "")) {
        return { mode: "cloud", joinCode: qs.get("code") };
      }
    }
    return null;
  }

  async function parseSimpleJoinUriLive() {
    const input = document.getElementById("simple-join-uri");
    const raw = input ? input.value.trim() : "";
    const seq = ++simpleJoinParseSeq;
    if (!raw) {
      lastParsedJoin = null;
      lastParsedJoinError = false;
      renderSimpleJoinPreview();
      return;
    }
    if (!hasTauri) {
      const fb = parseJoinUriFallback(raw);
      lastParsedJoin = fb;
      lastParsedJoinError = !fb;
      renderSimpleJoinPreview();
      return;
    }
    try {
      const parsed = await invoke("cmd_parse_uri", { uri: raw });
      if (seq !== simpleJoinParseSeq) return;
      lastParsedJoin = parsed;
      lastParsedJoinError = false;
      renderSimpleJoinPreview();
    } catch (_) {
      if (seq !== simpleJoinParseSeq) return;
      lastParsedJoin = null;
      lastParsedJoinError = true;
      renderSimpleJoinPreview();
    }
  }

  function memberKindLabel(kind) {
    if (kind === "host") return t("simple.memberKindHost");
    if (kind === "friend") return t("simple.memberKindFriend");
    if (kind === "steam") return t("simple.memberKindSteam");
    if (kind === "ai") return t("simple.memberKindAi");
    return t("simple.memberKindPlayer");
  }

  function steamFriendStateLabel(stateLabel) {
    if (stateLabel === "online") return t("simple.steamFriendOnline");
    if (stateLabel === "busy") return t("simple.steamFriendBusy");
    if (stateLabel === "away") return t("simple.steamFriendAway");
    return t("simple.steamFriendOffline");
  }

  function resetSteamFriendsUi() {
    steamFriendsOpen = false;
    steamFriendsLoading = false;
    steamFriendsList = [];
    steamFriendsError = "";
    invitedSteamIds.clear();
    const searchEl = document.getElementById("steam-friends-search");
    if (searchEl) searchEl.value = "";
    renderSteamFriendsPanel();
  }

  function renderSteamFriendsPanel() {
    const panel = document.getElementById("steam-friends-panel");
    const statusEl = document.getElementById("steam-friends-status");
    const listEl = document.getElementById("steam-friends-list");
    if (!panel || !statusEl || !listEl) return;

    const st = lastLobbyStatus;
    const canShow = Boolean(
      steamFriendsOpen &&
        st &&
        st.mode === "steam" &&
        st.isHost !== false &&
        st.steamAvailable &&
        st.lobbyId
    );
    panel.hidden = !canShow;
    if (!canShow) return;

    listEl.textContent = "";
    if (steamFriendsLoading && steamFriendsList.length === 0) {
      statusEl.hidden = false;
      statusEl.textContent = t("simple.steamFriendsLoading");
      return;
    }
    if (steamFriendsError) {
      statusEl.hidden = false;
      statusEl.textContent = steamFriendsError;
      return;
    }
    if (!Array.isArray(steamFriendsList) || steamFriendsList.length === 0) {
      statusEl.hidden = false;
      statusEl.textContent = t("simple.steamFriendsEmpty");
      return;
    }
    statusEl.hidden = true;
    statusEl.textContent = "";

    steamFriendsList.forEach((friend) => {
      const row = document.createElement("div");
      const stateCls = friend.stateLabel || "offline";
      row.className = `steam-friend-row ${stateCls}`;

      const meta = document.createElement("div");
      meta.className = "steam-friend-meta";

      const dot = document.createElement("span");
      dot.className = `steam-friend-dot ${stateCls}`;

      const nameEl = document.createElement("span");
      nameEl.className = "steam-friend-name";
      nameEl.textContent = friend.name || friend.steamId64;

      const stateEl = document.createElement("span");
      stateEl.className = "steam-friend-state";
      stateEl.textContent = steamFriendStateLabel(stateCls);

      meta.appendChild(dot);
      meta.appendChild(nameEl);
      meta.appendChild(stateEl);

      const inviteBtn = document.createElement("button");
      inviteBtn.type = "button";
      const alreadyInvited = invitedSteamIds.has(friend.steamId64);
      inviteBtn.className = `btn-sm steam-friend-invite-btn${alreadyInvited ? " invited" : ""}`;
      inviteBtn.textContent = alreadyInvited
        ? t("simple.steamFriendInvitedBtn")
        : t("simple.steamFriendInviteBtn");
      inviteBtn.addEventListener("click", async () => {
        showSimpleError("");
        inviteBtn.disabled = true;
        inviteBtn.textContent = t("simple.steamFriendSendingBtn");
        try {
          await invoke("cmd_invite_steam_friend", { steamId64: friend.steamId64 });
          invitedSteamIds.add(friend.steamId64);
          inviteBtn.classList.add("invited");
          inviteBtn.textContent = t("simple.steamFriendInvitedBtn");
          flashCopyFeedback(
            t("simple.steamFriendSentFeedback", {
              name: friend.name || friend.steamId64,
            })
          );
        } catch (err) {
          showSimpleError(formatFriendlyError(err));
          inviteBtn.textContent = t("simple.steamFriendInviteBtn");
        } finally {
          inviteBtn.disabled = false;
        }
      });

      row.appendChild(meta);
      row.appendChild(inviteBtn);
      listEl.appendChild(row);
    });
  }

  async function refreshSteamFriends() {
    if (!hasTauri) return;
    const searchEl = document.getElementById("steam-friends-search");
    const query = searchEl ? searchEl.value.trim() : "";
    steamFriendsLoading = true;
    steamFriendsError = "";
    renderSteamFriendsPanel();
    try {
      const list = await invoke("cmd_list_steam_friends", {
        query: query || null,
      });
      steamFriendsList = Array.isArray(list) ? list : [];
    } catch (err) {
      steamFriendsError = formatFriendlyError(err);
      steamFriendsList = [];
    } finally {
      steamFriendsLoading = false;
      renderSteamFriendsPanel();
    }
  }

  function renderSimpleLobbyState() {
    const idleEl = document.getElementById("simple-idle");
    const voiceCardEl = document.getElementById("simple-voice-models-card");
    const obsCardEl = document.getElementById("simple-obs-record-card");
    const lobbyEl = document.getElementById("simple-lobby");
    const joinedEl = document.getElementById("simple-joined");
    if (!idleEl || !lobbyEl || !joinedEl) return;

    const sessionActive = Boolean(lastSession && lastSession.active);
    const sessionAction = lastSession ? lastSession.action : "idle";
    const lobbyRunning = Boolean(
      (lastLobbyStatus && lastLobbyStatus.authorityRunning) ||
        (sessionActive && (sessionAction === "host" || sessionAction === "room_guest"))
    );
    const joinedRunning = Boolean(!lobbyRunning && sessionActive && sessionAction === "join");

    idleEl.hidden = lobbyRunning || joinedRunning;
    if (voiceCardEl) {
      voiceCardEl.hidden = lobbyRunning || joinedRunning;
    }
    if (obsCardEl) {
      obsCardEl.hidden = lobbyRunning || joinedRunning;
    }
    lobbyEl.hidden = !lobbyRunning;
    joinedEl.hidden = !joinedRunning;

    if (joinedRunning) {
      const badge = document.getElementById("simple-joined-procs-badge");
      if (badge) {
        badge.textContent = t("simple.joinedProcsBadge", {
          count: lastSession ? Number(lastSession.runningCount || 1) : 1,
        });
      }
      return;
    }

    if (!lobbyRunning) return;

    const st = lastLobbyStatus || {
      reachable: false,
      authorityRunning: true,
      gameClientRunning: Boolean(
        lastSession &&
          Array.isArray(lastSession.processes) &&
          lastSession.processes.some((p) => p.role === "client" && p.alive)
      ),
      mode: lobbyModeHint || "steam",
      steamAvailable: false,
      steamState: "starting",
      lobbyId: null,
      inviteUri: null,
      h2tUri: null,
      memberCount: 0,
      maxPlayers: simpleMaxPlayers,
      members: [],
      error: null,
    };

    const dot = document.getElementById("lobby-phase-dot");
    const phaseEl = document.getElementById("lobby-phase-badge");
    const saveBadgeEl = document.getElementById("lobby-save-badge");
    const countEl = document.getElementById("lobby-count-badge");
    const inviteInput = document.getElementById("lobby-invite-input");
    const copyBtn = document.getElementById("btn-copy-invite");
    const steamBtn = document.getElementById("btn-steam-invite");
    const steamNotice = document.getElementById("lobby-steam-notice");
    const steamHint = document.getElementById("lobby-steam-hint");
    const retrySteamBtn = document.getElementById("btn-retry-steam-lobby");
    const membersEl = document.getElementById("lobby-members-list");
    const startBtn = document.getElementById("btn-simple-start-game");

    const isNativeRoom = Boolean(st.roomId);
    const isHost = st.isHost !== false;
    const roomInGame = st.roomPhase === "in_game";

    if (dot && phaseEl) {
      dot.classList.remove("ready", "playing");
      if (st.gameClientRunning || roomInGame) {
        dot.classList.add("playing");
        phaseEl.textContent = st.roomId
          ? t("simple.lobbyPhasePlayingRoom", { room: st.roomId })
          : t("simple.lobbyPhasePlaying");
      } else if (st.reachable) {
        dot.classList.add("ready");
        phaseEl.textContent = st.roomId
          ? t("simple.lobbyPhaseReadyRoom", { room: st.roomId })
          : t("simple.lobbyPhaseReady");
      } else {
        phaseEl.textContent = t("simple.lobbyPhaseInit");
      }
    }

    if (saveBadgeEl) {
      const saveLabel = (st.saveName || "").trim();
      if (saveLabel) {
        saveBadgeEl.hidden = false;
        saveBadgeEl.textContent = t("simple.lobbySaveBadge", { name: saveLabel });
      } else {
        saveBadgeEl.hidden = true;
        saveBadgeEl.textContent = "";
      }
    }

    if (countEl) {
      countEl.textContent = t("simple.lobbyCountBadge", {
        count: Number(st.memberCount || 0),
        max: Number(st.maxPlayers || simpleMaxPlayers),
      });
    }

    const bestUri = st.inviteUri || st.h2tUri || "";
    if (inviteInput) {
      inviteInput.value = bestUri;
    }
    if (copyBtn) {
      copyBtn.disabled = !bestUri;
    }

    const altRow = document.getElementById("lobby-alt-invite-row");
    const altInput = document.getElementById("lobby-alt-invite-input");
    const showAltLink = Boolean(st.inviteUri && st.h2tUri && st.inviteUri !== st.h2tUri);
    if (altRow && altInput) {
      altRow.hidden = !showAltLink;
      altInput.value = showAltLink ? st.h2tUri : "";
    }

    const isSteamMode = st.mode === "steam";
    if (steamBtn) {
      steamBtn.hidden = !(isSteamMode && isHost);
      steamBtn.disabled = !(st.reachable && st.steamAvailable && st.lobbyId);
    }

    if (steamNotice && steamHint && retrySteamBtn) {
      if (isNativeRoom && st.steamState === "native_room" && !st.error) {
        steamNotice.hidden = true;
        retrySteamBtn.hidden = true;
      } else if (isSteamMode && isHost && st.reachable && (!st.steamAvailable || !st.lobbyId || st.error)) {
        steamNotice.hidden = false;
        if (st.error) {
          steamHint.textContent = t("simple.steamActionError", { error: st.error });
          retrySteamBtn.hidden = Boolean(st.lobbyId);
        } else if (!st.steamAvailable) {
          steamHint.textContent = t("simple.steamUnavailableHint", {
            state: st.steamState || "unavailable",
          });
          retrySteamBtn.hidden = false;
        } else {
          steamHint.textContent = t("simple.steamCreatingHint");
          retrySteamBtn.hidden = false;
        }
      } else {
        steamNotice.hidden = true;
        retrySteamBtn.hidden = true;
      }
    }

    renderSteamFriendsPanel();

    if (membersEl) {
      membersEl.textContent = "";
      const members = Array.isArray(st.members) ? st.members : [];
      if (members.length === 0) {
        const empty = document.createElement("div");
        empty.className = "members-empty";
        empty.textContent = st.reachable
          ? t("simple.membersReadyEmpty")
          : t("simple.membersWaiting");
        membersEl.appendChild(empty);
      } else {
        members.forEach((m) => {
          const card = document.createElement("div");
          card.className = "member-card";

          const avatar = document.createElement("div");
          avatar.className = "member-avatar";
          const displayName = (m.name || "?").trim();
          avatar.textContent = Array.from(displayName)[0] ? Array.from(displayName)[0].toUpperCase() : "?";

          const info = document.createElement("div");
          info.className = "member-info";

          const nameEl = document.createElement("div");
          nameEl.className = "member-name";
          nameEl.textContent = displayName;

          const tags = document.createElement("div");
          tags.className = "member-tags";

          const kindTag = document.createElement("span");
          const kindKey = m.isOwner ? "host" : (m.kind || "player");
          kindTag.className = `member-kind-tag ${kindKey}`;
          kindTag.textContent = memberKindLabel(kindKey);
          tags.appendChild(kindTag);

          if (m.ready === true) {
            const readyTag = document.createElement("span");
            readyTag.className = "member-kind-tag host";
            readyTag.textContent = t("simple.memberReadyTag");
            tags.appendChild(readyTag);
          } else if (m.ready === false) {
            const unreadyTag = document.createElement("span");
            unreadyTag.className = "member-kind-tag";
            unreadyTag.textContent = t("simple.memberNotReadyTag");
            tags.appendChild(unreadyTag);
          }

          if (m.hasGame === false) {
            const noGameTag = document.createElement("span");
            noGameTag.className = "member-kind-tag";
            noGameTag.textContent = t("simple.memberNoGameTag");
            tags.appendChild(noGameTag);
          }

          if (m.seat !== null && m.seat !== undefined) {
            const seatTag = document.createElement("span");
            seatTag.className = "member-kind-tag";
            seatTag.textContent = t("simple.memberSeatTag", { seat: m.seat });
            tags.appendChild(seatTag);
          }

          info.appendChild(nameEl);
          info.appendChild(tags);

          const onlineDot = document.createElement("span");
          onlineDot.className = "member-online-dot";
          onlineDot.title = t("simple.memberOnline");

          card.appendChild(avatar);
          card.appendChild(info);
          if (m.online !== false) {
            card.appendChild(onlineDot);
          }
          membersEl.appendChild(card);
        });
      }
    }

    const closeBtn = document.getElementById("btn-simple-close-lobby");
    if (closeBtn && !closeBtn.disabled) {
      closeBtn.textContent = isHost ? t("simple.closeLobbyBtn") : t("simple.leaveRoomBtn");
    }

    if (startBtn) {
      if (st.gameClientRunning) {
        startBtn.disabled = true;
        startBtn.textContent = t("simple.gameRunningBtn");
      } else if (!startBtn.dataset.launching) {
        if (isHost) {
          startBtn.disabled = false;
          startBtn.textContent = t("simple.startGameBtn");
        } else if (roomInGame && st.gameJoinUri) {
          if (st.myHasGame === false) {
            startBtn.disabled = true;
            startBtn.textContent = t("simple.guestNoGameInProgressBtn");
          } else {
            startBtn.disabled = false;
            startBtn.textContent = t("simple.guestJoinGameBtn");
          }
        } else {
          startBtn.disabled = false;
          startBtn.textContent = st.myReady
            ? t("simple.guestCancelReadyBtn")
            : t("simple.guestReadyBtn");
        }
      }
    }
  }

  function stopLobbyPolling() {
    if (lobbyPollTimer !== null) {
      clearInterval(lobbyPollTimer);
      lobbyPollTimer = null;
    }
  }

  async function pollLobbyOnce() {
    if (!hasTauri) {
      renderSimpleLobbyState();
      return null;
    }
    if (lobbyPollInFlight) {
      return lastLobbyStatus;
    }
    lobbyPollInFlight = true;
    try {
      const status = await invoke("cmd_poll_lobby_status");
      lastLobbyStatus = status;
      renderSimpleLobbyState();
      if (!status || !status.authorityRunning) {
        stopLobbyPolling();
      }
      return status;
    } catch (_) {
      stopLobbyPolling();
      return null;
    } finally {
      lobbyPollInFlight = false;
    }
  }

  function startLobbyPolling() {
    stopLobbyPolling();
    if (!hasTauri) return;
    pollLobbyOnce();
    lobbyPollTimer = setInterval(() => {
      pollLobbyOnce();
    }, 1500);
  }

  function stopSessionPolling() {
    if (sessionPollTimer !== null) {
      clearInterval(sessionPollTimer);
      sessionPollTimer = null;
    }
  }

  async function pollSessionOnce() {
    if (!hasTauri) {
      renderSessionStatus();
      return null;
    }
    if (sessionPollInFlight) {
      return lastSession;
    }
    sessionPollInFlight = true;
    try {
      const status = await invoke("cmd_session_status");
      lastSession = status;
      renderSessionStatus();
      if (status && status.active && (status.action === "host" || status.action === "room_guest") && lobbyPollTimer === null) {
        startLobbyPolling();
      }
      if (!status || !status.active) {
        stopSessionPolling();
        stopLobbyPolling();
        lastLobbyStatus = null;
        resetSteamFriendsUi();
        renderSimpleLobbyState();
        refreshObsStatus();
      } else if (lastObsStatus && lastObsStatus.recording) {
        refreshObsStatus();
      }
      return status;
    } catch (_) {
      stopSessionPolling();
      return null;
    } finally {
      sessionPollInFlight = false;
    }
  }

  function renderSteamListenerPill() {
    const el = document.getElementById("steam-listener-pill");
    if (!el) return;
    if (steamListenerStatus && steamListenerStatus.connected) {
      el.hidden = false;
      el.textContent = t("simple.steamListenerReady", {
        name: steamListenerStatus.localName || "Steam",
      });
    } else {
      el.hidden = true;
      el.textContent = "";
    }
  }

  async function pollSteamListenerOnce(connect = false) {
    if (!hasTauri || steamListenerInFlight) return null;
    steamListenerInFlight = true;
    try {
      const res = await invoke("cmd_steam_listener_poll", { connect });
      steamListenerStatus = res || null;
      renderSteamListenerPill();
      if (res && res.autoJoinedLobbyId) {
        await pollSessionOnce();
        startSessionPolling();
        startLobbyPolling();
        flashCopyFeedback(
          t("simple.steamAutoJoinedNotice", { lobby: res.autoJoinedLobbyId })
        );
      }
      return res;
    } catch (_) {
      return null;
    } finally {
      steamListenerInFlight = false;
    }
  }

  function startSteamListenerPolling() {
    if (!hasTauri) return;
    if (steamListenerTimer !== null) {
      clearInterval(steamListenerTimer);
      steamListenerTimer = null;
    }
    pollSteamListenerOnce(true);
    steamListenerTimer = setInterval(() => {
      pollSteamListenerOnce(false);
    }, 1500);
  }

  function startSessionPolling() {
    stopSessionPolling();
    if (!hasTauri) return;
    sessionPollTimer = setInterval(() => {
      pollSessionOnce();
    }, 2000);
  }

  async function refreshReadiness(overrideShipDir = null) {
    if (!hasTauri) {
      lastReadiness = null;
      renderReadinessBar();
      return null;
    }
    try {
      lastReadiness = await invoke("cmd_check_launch_readiness", {
        shipDir: overrideShipDir || null,
      });
      renderReadinessBar();
      return lastReadiness;
    } catch (err) {
      lastReadiness = null;
      renderReadinessBar();
      setJson("room-output", String(err));
      return null;
    }
  }

  function buildHostRequest(dryRun) {
    const mode = document.getElementById("host-mode").value;
    const code = document.getElementById("host-code").value.trim();
    return {
      mode,
      withClient: document.getElementById("host-with-client").checked,
      withAi: document.getElementById("host-with-ai").checked,
      aiPreset: selectedPresetId,
      aiName: document.getElementById("host-with-ai").checked ? getSelectedAiDisplayName() : null,
      aiHighGraphics: document.getElementById("host-ai-high-gfx").checked,
      aiAudio: document.getElementById("host-ai-audio").checked,
      port: Number(document.getElementById("host-port").value) || 27780,
      webPort: Number(document.getElementById("host-web-port").value) || 27781,
      lobbyId: mode === "steam" && code ? code : null,
      hostSteamId: null,
      joinCode: mode === "cloud" && code ? code : null,
      shipDir: null,
      language: getLang(),
      dryRun,
    };
  }

  function buildJoinRequest(dryRun) {
    return {
      uri: document.getElementById("join-uri").value.trim(),
      mode: null,
      lobbyId: null,
      hostSteamId: null,
      joinCode: null,
      host: null,
      port: null,
      language: getLang(),
      dryRun,
    };
  }

  function setJson(elId, data) {
    const el = document.getElementById(elId);
    if (el) {
      el.textContent = typeof data === "string" ? data : JSON.stringify(data, null, 2);
    }
  }

  function switchTab(tabName) {
    document.querySelectorAll(".nav-btn").forEach((b) => {
      b.classList.toggle("active", b.dataset.tab === tabName);
    });
    document.querySelectorAll(".panel").forEach((p) => {
      p.classList.toggle("active", p.id === "tab-" + tabName);
    });
  }

  function renderEnvPill() {
    const pill = document.getElementById("env-status");
    if (!pill) return;
    if (!lastEnv) {
      pill.textContent = t("env.previewFallback");
      return;
    }
    pill.textContent = lastEnv.found
      ? t("env.found", { platform: lastEnv.platform, source: lastEnv.source })
      : t("env.notFound", { platform: lastEnv.platform });
  }

  function getCurrentVersion() {
    if (launcherInfo && launcherInfo.version) return launcherInfo.version;
    if (cachedCatalog && cachedCatalog.currentVersion) return cachedCatalog.currentVersion;
    if (lastUpdateReport && lastUpdateReport.currentVersion) return lastUpdateReport.currentVersion;
    const badge = document.getElementById("app-version-badge");
    if (badge && badge.textContent) {
      const stripped = badge.textContent.trim().replace(/^v/i, "");
      if (stripped) return stripped;
    }
    return "0.0.0";
  }

  function getPinnedVersion() {
    if (cachedConfig && cachedConfig.update && cachedConfig.update.pinnedVersion) {
      return cachedConfig.update.pinnedVersion;
    }
    if (cachedCatalog && cachedCatalog.pinnedVersion) return cachedCatalog.pinnedVersion;
    if (lastUpdateReport && lastUpdateReport.pinnedVersion) return lastUpdateReport.pinnedVersion;
    return null;
  }

  function parseSemVer(raw) {
    const clean = String(raw || "").trim().replace(/^v/i, "").split("+")[0];
    const dash = clean.indexOf("-");
    const core = dash >= 0 ? clean.slice(0, dash) : clean;
    const pre = dash >= 0 ? clean.slice(dash + 1) : "";
    const parts = core.split(".").map((n) => Number.parseInt(n, 10));
    if (parts.length !== 3 || parts.some((n) => Number.isNaN(n))) return null;
    return { major: parts[0], minor: parts[1], patch: parts[2], pre: pre || null };
  }

  function compareSemVer(aRaw, bRaw) {
    const a = parseSemVer(aRaw);
    const b = parseSemVer(bRaw);
    if (!a || !b) return String(aRaw || "").localeCompare(String(bRaw || ""));
    if (a.major !== b.major) return a.major - b.major;
    if (a.minor !== b.minor) return a.minor - b.minor;
    if (a.patch !== b.patch) return a.patch - b.patch;
    if (!a.pre && !b.pre) return 0;
    if (!a.pre && b.pre) return 1;
    if (a.pre && !b.pre) return -1;
    const ap = a.pre.split(".");
    const bp = b.pre.split(".");
    const len = Math.min(ap.length, bp.length);
    for (let i = 0; i < len; i++) {
      const an = /^\d+$/.test(ap[i]) ? Number.parseInt(ap[i], 10) : null;
      const bn = /^\d+$/.test(bp[i]) ? Number.parseInt(bp[i], 10) : null;
      if (an !== null && bn !== null) {
        if (an !== bn) return an - bn;
      } else if (an !== null) {
        return -1;
      } else if (bn !== null) {
        return 1;
      } else if (ap[i] !== bp[i]) {
        return ap[i] < bp[i] ? -1 : 1;
      }
    }
    return ap.length - bp.length;
  }

  function getVersionDirection(currentVer, targetVer) {
    const cmp = compareSemVer(targetVer, currentVer);
    if (cmp > 0) return "upgrade";
    if (cmp < 0) return "downgrade";
    return "reinstall";
  }

  function isTrustedGithubUrl(url) {
    return typeof url === "string" && url.startsWith("https://github.com/MuGdxy/Hades2Together/");
  }

  function renderModAssetBox(el, modAsset) {
    if (!el) return;
    el.textContent = "";
    if (!modAsset || !modAsset.name) {
      el.hidden = true;
      return;
    }
    el.hidden = false;
    const title = document.createElement("div");
    title.textContent = t("update.modAlignLabel", { name: modAsset.name });
    el.appendChild(title);

    const links = document.createElement("div");
    if (isTrustedGithubUrl(modAsset.downloadUrl)) {
      const dlLink = document.createElement("a");
      dlLink.href = modAsset.downloadUrl;
      dlLink.target = "_blank";
      dlLink.rel = "noopener noreferrer";
      dlLink.textContent = t("update.modDownloadLink");
      links.appendChild(dlLink);
    }
    if (isTrustedGithubUrl(modAsset.sha256Url)) {
      const shaLink = document.createElement("a");
      shaLink.href = modAsset.sha256Url;
      shaLink.target = "_blank";
      shaLink.rel = "noopener noreferrer";
      shaLink.textContent = t("update.modShaLink");
      links.appendChild(shaLink);
    }
    el.appendChild(links);

    const hint = document.createElement("div");
    hint.className = "subtitle";
    hint.textContent = t("update.modAlignHint");
    el.appendChild(hint);
  }

  function syncVersionBadge() {
    if (!launcherInfo || !launcherInfo.version) return;
    const badge = document.getElementById("app-version-badge");
    if (badge) {
      badge.textContent = `v${launcherInfo.version}`;
    }
  }

  function findRollbackCandidate() {
    if (!cachedCatalog || !Array.isArray(cachedCatalog.entries)) return null;
    const cur = getCurrentVersion();
    for (const entry of cachedCatalog.entries) {
      if (compareSemVer(entry.version, cur) < 0 && (entry.cachedLocally || entry.asset)) {
        return entry;
      }
    }
    return null;
  }

  function getSelectedCatalogEntry() {
    const sel = document.getElementById("update-version-select");
    if (!sel || !cachedCatalog || !Array.isArray(cachedCatalog.entries)) return null;
    const ver = sel.value;
    return cachedCatalog.entries.find((e) => e.version === ver) || null;
  }

  function renderSelectedVersionPreview() {
    const entry = getSelectedCatalogEntry();
    const notesEl = document.getElementById("update-selected-notes");
    const modEl = document.getElementById("update-selected-mod");
    const switchBtn = document.getElementById("btn-switch-version");
    if (switchBtn) {
      switchBtn.disabled = !entry;
    }
    if (notesEl) {
      if (!entry) {
        notesEl.textContent = t("update.notesPlaceholder");
      } else {
        const body = (entry.releaseNotes || "").trim();
        notesEl.textContent = body ? body.slice(0, 1200) : t("update.modalNotesEmpty");
      }
    }
    renderModAssetBox(modEl, entry ? entry.modAsset : null);
  }

  function renderVersionSelect() {
    const sel = document.getElementById("update-version-select");
    if (!sel) return;
    const prevValue = sel.value;
    sel.textContent = "";
    const entries = cachedCatalog && Array.isArray(cachedCatalog.entries) ? cachedCatalog.entries : [];
    if (entries.length === 0) {
      const opt = document.createElement("option");
      opt.value = "";
      opt.textContent = t("update.versionEmpty");
      sel.appendChild(opt);
      sel.disabled = true;
      renderSelectedVersionPreview();
      return;
    }
    sel.disabled = false;
    entries.forEach((entry) => {
      const tags = [];
      if (entry.isCurrent) tags.push(`[${t("update.tagCurrent")}]`);
      if (entry.isLatest) tags.push(`[${t("update.tagLatest")}]`);
      if (entry.isPinned) tags.push(`[${t("update.tagPinned")}]`);
      if (entry.cachedLocally) tags.push(`[${t("update.tagCached")}]`);
      if (entry.prerelease) tags.push(`[${t("update.tagPrerelease")}]`);
      const dateStr = entry.publishedAt ? String(entry.publishedAt).slice(0, 10) : "";
      const parts = [`v${entry.version}`];
      if (tags.length > 0) parts.push(tags.join(" "));
      if (dateStr) parts.push(`(${dateStr})`);
      const opt = document.createElement("option");
      opt.value = entry.version;
      opt.textContent = parts.join(" ");
      sel.appendChild(opt);
    });
    if (prevValue && entries.some((e) => e.version === prevValue)) {
      sel.value = prevValue;
    } else {
      sel.value = entries[0].version;
    }
    renderSelectedVersionPreview();
  }

  function renderUpdateModalContent() {
    if (!pendingModalAction) return;
    const { entry, mode } = pendingModalAction;
    const cur = getCurrentVersion();
    const target = entry.version;
    const titleEl = document.getElementById("update-modal-title");
    const summaryEl = document.getElementById("update-modal-summary");
    const sourceEl = document.getElementById("update-modal-source");
    const pinNoteEl = document.getElementById("update-modal-pin-note");
    const modBoxEl = document.getElementById("update-modal-mod-box");
    const notesEl = document.getElementById("update-modal-notes");
    const confirmBtn = document.getElementById("btn-update-confirm");

    const titleKey =
      mode === "downgrade"
        ? "update.modalTitleDowngrade"
        : mode === "reinstall"
          ? "update.modalTitleReinstall"
          : "update.modalTitleUpgrade";
    const summaryKey =
      mode === "downgrade"
        ? "update.modalSummaryDowngrade"
        : mode === "reinstall"
          ? "update.modalSummaryReinstall"
          : "update.modalSummaryUpgrade";
    const confirmKey =
      mode === "downgrade"
        ? "update.modalConfirmDowngrade"
        : mode === "reinstall"
          ? "update.modalConfirmReinstall"
          : "update.modalConfirmUpgrade";

    if (titleEl) titleEl.textContent = t(titleKey);
    if (summaryEl) summaryEl.textContent = t(summaryKey, { current: cur, target });
    if (sourceEl) {
      sourceEl.textContent = entry.cachedLocally
        ? t("update.modalSourceLocal")
        : t("update.modalSourceRemote");
    }
    if (pinNoteEl) {
      if (mode === "downgrade") {
        pinNoteEl.hidden = false;
        pinNoteEl.textContent = t("update.modalPinNotice", { target });
      } else {
        pinNoteEl.hidden = true;
        pinNoteEl.textContent = "";
      }
    }
    renderModAssetBox(modBoxEl, entry.modAsset || null);
    if (notesEl) {
      const body = (entry.releaseNotes || "").trim();
      notesEl.textContent = body ? body.slice(0, 1200) : t("update.modalNotesEmpty");
    }
    if (confirmBtn) confirmBtn.textContent = t(confirmKey);
  }

  function renderUpdateUi() {
    syncVersionBadge();
    const cur = getCurrentVersion();
    const pinned = getPinnedVersion();
    const topBtn = document.getElementById("btn-top-update");
    const statusLine = document.getElementById("update-status-text");
    const pinBar = document.getElementById("update-pin-bar");
    const pinText = document.getElementById("update-pin-text");
    const offlineNotice = document.getElementById("update-offline-notice");
    const rollbackBtn = document.getElementById("btn-rollback-prev");

    if (topBtn) {
      topBtn.classList.remove("has-update", "up-to-date", "pinned");
      if (updateState === "checking") {
        topBtn.textContent = t("update.topChecking");
      } else if (pinned) {
        topBtn.textContent = t("update.topPinned", { version: pinned });
        topBtn.classList.add("pinned");
      } else if (lastUpdateReport && lastUpdateReport.updateAvailable) {
        topBtn.textContent = t("update.topAvailable", {
          version: lastUpdateReport.latestVersion || "",
        });
        topBtn.classList.add("has-update");
      } else if (lastUpdateReport && lastUpdateReport.status === "up_to_date") {
        topBtn.textContent = t("update.topUpToDate");
        topBtn.classList.add("up-to-date");
      } else {
        topBtn.textContent = t("update.topCheck");
      }
    }

    if (statusLine) {
      if (updateState === "checking") {
        statusLine.textContent = t("update.statusChecking");
      } else if (updateState === "failed") {
        statusLine.textContent = t("update.statusFailed");
      } else if (pinned && lastUpdateReport && lastUpdateReport.latestVersion) {
        statusLine.textContent = t("update.statusPinned", {
          current: cur,
          pinned,
          latest: lastUpdateReport.latestVersion,
        });
      } else if (lastUpdateReport && lastUpdateReport.updateAvailable) {
        statusLine.textContent = t("update.statusAvailable", {
          latest: lastUpdateReport.latestVersion || "",
          current: cur,
        });
      } else if (lastUpdateReport && lastUpdateReport.status === "up_to_date") {
        statusLine.textContent = t("update.statusUpToDate", { version: cur });
      } else if (lastUpdateReport && lastUpdateReport.status === "no_releases") {
        statusLine.textContent = t("update.statusNoReleases", { version: cur });
      } else {
        statusLine.textContent = t("update.statusIdle", { version: cur });
      }
    }

    if (pinBar && pinText) {
      if (pinned) {
        pinBar.hidden = false;
        pinText.textContent = t("update.pinBanner", { version: pinned });
      } else {
        pinBar.hidden = true;
        pinText.textContent = "";
      }
    }

    if (offlineNotice) {
      if (cachedCatalog && cachedCatalog.offlineFallback) {
        offlineNotice.hidden = false;
        offlineNotice.textContent = t("update.offlineFallback");
      } else {
        offlineNotice.hidden = true;
        offlineNotice.textContent = "";
      }
    }

    renderVersionSelect();

    if (rollbackBtn) {
      rollbackBtn.disabled = !findRollbackCandidate();
    }

    const modal = document.getElementById("update-modal");
    if (modal && !modal.hidden && pendingModalAction) {
      renderUpdateModalContent();
    }
  }

  function openVersionModal(entry, viaRollbackCmd = false) {
    if (!entry || !entry.version) return;
    const cur = getCurrentVersion();
    const mode = viaRollbackCmd ? "downgrade" : getVersionDirection(cur, entry.version);
    pendingModalAction = { entry, mode, viaRollbackCmd };
    renderUpdateModalContent();
    const log = document.getElementById("update-modal-log");
    if (log) {
      log.hidden = true;
      log.textContent = "";
    }
    const modal = document.getElementById("update-modal");
    if (modal) modal.hidden = false;
  }

  function openLatestUpdateModal() {
    if (!lastUpdateReport || !lastUpdateReport.updateAvailable || !lastUpdateReport.latestVersion) return;
    const fromCatalog =
      cachedCatalog && Array.isArray(cachedCatalog.entries)
        ? cachedCatalog.entries.find((e) => e.version === lastUpdateReport.latestVersion)
        : null;
    const entry = fromCatalog || {
      version: lastUpdateReport.latestVersion,
      releaseUrl: lastUpdateReport.releaseUrl,
      releaseNotes: lastUpdateReport.releaseNotes,
      cachedLocally: false,
      asset: lastUpdateReport.asset || null,
      modAsset: lastUpdateReport.modAsset || null,
    };
    openVersionModal(entry, false);
  }

  async function refreshReleaseCatalog(silent = false) {
    if (!hasTauri) {
      renderUpdateUi();
      return null;
    }
    try {
      const catalog = await invoke("cmd_list_releases", { includePrerelease: null });
      cachedCatalog = catalog;
      renderUpdateUi();
      return catalog;
    } catch (err) {
      if (!silent) {
        setJson("update-output", String(err));
      }
      return null;
    }
  }

  async function checkUpdates(silent = false) {
    if (!hasTauri) {
      if (!silent) {
        updateState = "idle";
        renderUpdateUi();
      }
      return;
    }
    updateState = "checking";
    renderUpdateUi();

    let checkErr = null;
    try {
      lastUpdateReport = await invoke("cmd_check_update", { includePrerelease: null });
    } catch (err) {
      checkErr = err;
    }

    const catalog = await refreshReleaseCatalog(silent);
    if (!checkErr || catalog) {
      updateState = "ready";
      renderUpdateUi();
      if (!silent) {
        setJson("update-output", catalog || lastUpdateReport);
        if (
          lastUpdateReport &&
          lastUpdateReport.updateAvailable &&
          !lastUpdateReport.suppressedByPin
        ) {
          openLatestUpdateModal();
        }
      }
    } else {
      updateState = silent ? "idle" : "failed";
      renderUpdateUi();
      if (!silent) {
        setJson("update-output", String(checkErr));
      }
    }
  }

  async function initUpdatePreference() {
    if (!hasTauri) {
      renderUpdateUi();
      return;
    }
    try {
      const [info, cfg] = await Promise.all([
        invoke("cmd_get_launcher_info"),
        cachedConfig ? Promise.resolve(cachedConfig) : invoke("cmd_get_config"),
      ]);
      launcherInfo = info;
      cachedConfig = cfg;
      const autoEl = document.getElementById("update-auto-check");
      const preEl = document.getElementById("update-include-prerelease");
      const autoOn = !(cfg && cfg.update && cfg.update.autoCheck === false);
      const preOn = Boolean(cfg && cfg.update && cfg.update.includePrerelease);
      if (autoEl) autoEl.checked = autoOn;
      if (preEl) preEl.checked = preOn;
      renderUpdateUi();
      if (autoOn) {
        checkUpdates(true);
      } else {
        refreshReleaseCatalog(true);
      }
    } catch {
      renderUpdateUi();
    }
  }

  async function maybePromptAntigravityRuntime() {
    if (!hasTauri || runtimePromptDismissed) return;
    try {
      const report = await invoke("cmd_check_agent_runtime");
      if (report && report.needsInstallPrompt) {
        const modal = document.getElementById("runtime-modal");
        const msg = document.getElementById("runtime-modal-message");
        const log = document.getElementById("runtime-modal-log");
        if (msg) {
          msg.textContent = t("modal.message");
        }
        if (log) {
          log.hidden = true;
          log.textContent = "";
        }
        if (modal) modal.hidden = false;
      }
    } catch (_) {
      // Never block UI if runtime probe fails
    }
  }

  function bindTabs() {
    document.querySelectorAll(".nav-btn").forEach((btn) => {
      btn.addEventListener("click", () => {
        const tab = btn.dataset.tab;
        switchTab(tab);
        if (tab === "agent") {
          maybePromptAntigravityRuntime();
        }
      });
    });
  }

  async function refreshEnv(overrideDir) {
    try {
      lastEnv = await invoke("cmd_detect_env", { gameDir: overrideDir || null });
      renderEnvPill();
      setJson("env-output", lastEnv);
      refreshReadiness(lastEnv && lastEnv.shipDir ? lastEnv.shipDir : null);
    } catch (err) {
      lastEnv = null;
      renderEnvPill();
      setJson("env-output", String(err));
      refreshReadiness(null);
    }
  }

  function renderPresets() {
    const container = document.getElementById("preset-cards");
    if (!container || !Array.isArray(cachedPresets)) return;
    const isEn = getLang() === "en";
    container.innerHTML = "";
    cachedPresets.forEach((p) => {
      const name = getPresetCardLabel(p, isEn);
      const audience = t(`preset.${p.id}.audience`, null, p.audience || "");
      const tagline = t(`preset.${p.id}.tagline`, null, p.tagline || "");
      const voiceLabel = t(`voicePack.${p.defaultVoicePack}.name`, null, p.defaultVoicePack);
      const costumeLabel = t(`costume.${p.defaultCostume}`, null, p.defaultCostume);
      const card = document.createElement("div");
      card.className = "card selectable" + (p.id === selectedPresetId ? " selected" : "");
      card.innerHTML = `
        <h3>${name} <span class="badge">${p.id}</span></h3>
        <p class="subtitle">${audience}</p>
        <p style="font-size:13px;margin:8px 0;">${tagline}</p>
        <div>
          <span class="tag">${t("agent.tagVoice", { voice: voiceLabel })}</span>
          <span class="tag">${t("agent.tagCostume", { costume: costumeLabel })}</span>
          <span class="tag">${p.injectWorldLore ? t("agent.tagLoreOn") : t("agent.tagLoreOff")}</span>
        </div>
      `;
      card.addEventListener("click", () => {
        selectedPresetId = p.id;
        document.getElementById("agent-selected").value = p.id;
        container.querySelectorAll(".card").forEach((c) => c.classList.remove("selected"));
        card.classList.add("selected");
        renderSimpleAiPresetPills();
      });
      container.appendChild(card);
    });
    renderSimpleAiPresetPills();
  }

  async function refreshPresets() {
    try {
      cachedPresets = await invoke("cmd_list_presets");
      renderPresets();
    } catch (err) {
      setJson("agent-output", String(err));
    }
  }

  function renderAppearance() {
    if (!cachedAppearance || !cachedConfig) return;
    const isEn = getLang() === "en";
    const costumeSel = document.getElementById("app-costume");
    const tintSel = document.getElementById("app-tint");
    const prevCostume = costumeSel.value || cachedConfig.appearance.costume;
    const prevTint = tintSel.value || cachedConfig.appearance.tint;

    costumeSel.innerHTML = cachedAppearance.costumes
      .map((c) => {
        const fb = isEn ? (c.nameEn || c.nameZh || c.id) : (c.nameZh || c.nameEn || c.id);
        const label = t(`costume.${c.id}`, null, fb);
        return `<option value="${c.id}">${label}</option>`;
      })
      .join("");
    tintSel.innerHTML = cachedAppearance.tints
      .map((item) => {
        const label = t(`tint.${item.id}`, null, item.nameZh || item.id);
        return `<option value="${item.id}">${label} (${item.hex})</option>`;
      })
      .join("");
    costumeSel.value = prevCostume;
    tintSel.value = prevTint;
    document.getElementById("app-seat-ring").checked = Boolean(cachedConfig.appearance.seatRing);

    const tintHex = Object.fromEntries(cachedAppearance.tints.map((item) => [item.id, item.hex]));
    const seatGrid = document.getElementById("seat-defaults-list");
    seatGrid.innerHTML = cachedAppearance.seatDefaults
      .map((s) => {
        const dress = t(`costume.${s.costume}`, null, s.costume);
        return `
        <div class="seat-chip">
          <span>${t("appearance.seatLabel", { seat: s.seat })}</span>
          <span><span class="swatch" style="background:${tintHex[s.tint] || "#e4bd84"}"></span>${dress}</span>
        </div>`;
      })
      .join("");
  }

  async function refreshAppearance() {
    try {
      const [catalog, cfg] = await Promise.all([
        invoke("cmd_list_appearance"),
        invoke("cmd_get_config"),
      ]);
      cachedAppearance = catalog;
      cachedConfig = cfg;
      renderAppearance();
    } catch (_) {
      // Static preview fallback
    }
  }

  function renderVoices() {
    const container = document.getElementById("voice-cards");
    if (!container || !Array.isArray(cachedVoices)) return;
    container.innerHTML = "";
    cachedVoices.forEach((v) => {
      const name = t(`voicePack.${v.id}.name`, null, v.name || v.id);
      const desc = t(`voicePack.${v.id}.desc`, null, v.description || "");
      const srcLabel = v.source === "builtin" ? t("voice.sourceBuiltin") : t("voice.sourceCommunity");
      const card = document.createElement("div");
      card.className = "card selectable" + (v.id === selectedVoiceId ? " selected" : "");
      card.innerHTML = `
        <h3>${name} <span class="badge">${v.voiceHash}</span></h3>
        <p class="subtitle">${v.language} · ${srcLabel}</p>
        <p style="font-size:13px;margin:8px 0;">${desc}</p>
        <div>
          ${v.fallback && v.fallback.kokoro ? `<span class="tag">Kokoro: ${v.fallback.kokoro}</span>` : ""}
          ${v.fallback && v.fallback.edge ? `<span class="tag">Edge: ${v.fallback.edge}</span>` : ""}
        </div>
      `;
      card.addEventListener("click", () => {
        selectedVoiceId = v.id;
        container.querySelectorAll(".card").forEach((c) => c.classList.remove("selected"));
        card.classList.add("selected");
      });
      container.appendChild(card);
    });
  }

  async function refreshVoices() {
    try {
      const [packs, cfg] = await Promise.all([
        invoke("cmd_list_voices"),
        invoke("cmd_get_config"),
      ]);
      cachedVoices = packs;
      cachedConfig = cfg;
      selectedVoiceId = cfg.voice.equippedPackId;
      document.getElementById("voice-playback-mode").value = cfg.voice.playbackMode;
      renderVoices();
    } catch (_) {
      // Static preview fallback
    }
  }

  function formatModelSizeMb(mb) {
    const val = Number(mb || 0);
    if (val >= 1024) {
      return `${(val / 1024).toFixed(1)} GB`;
    }
    return `${Math.max(1, Math.round(val))} MB`;
  }

  function renderSingleVoiceModel(kind, status, missingKey, downloadKey) {
    const statusEl = document.getElementById(`voice-model-${kind}-status`);
    const progressWrap = document.getElementById(`voice-model-${kind}-progress`);
    const progressFill = document.getElementById(`voice-model-${kind}-progress-fill`);
    const errorEl = document.getElementById(`voice-model-${kind}-error`);
    const btnEl = document.getElementById(`btn-download-${kind}`);
    if (!statusEl || !btnEl) return;

    statusEl.classList.remove("ready", "downloading", "error");
    if (!status) {
      statusEl.textContent = t("voiceModels.statusChecking");
      btnEl.disabled = false;
      btnEl.textContent = t(downloadKey);
      if (progressWrap) progressWrap.hidden = true;
      if (errorEl) errorEl.hidden = true;
      return;
    }

    if (status.downloading) {
      const pct = Number(status.progressPct ?? 0);
      const dl = formatModelSizeMb(status.downloadedMb);
      const total = formatModelSizeMb(status.totalMb || (kind === "tts" ? 4310 : 228));
      statusEl.classList.add("downloading");
      statusEl.textContent = t("voiceModels.statusDownloading", { pct, dl, total });
      btnEl.disabled = true;
      btnEl.textContent = t("voiceModels.downloadingBtn");
      if (progressWrap && progressFill) {
        progressWrap.hidden = false;
        progressFill.style.width = `${Math.max(2, Math.min(100, pct))}%`;
      }
      if (errorEl) errorEl.hidden = true;
      return;
    }

    if (progressWrap) progressWrap.hidden = true;

    if (status.ready) {
      statusEl.classList.add("ready");
      statusEl.textContent = t("voiceModels.statusReadySize", {
        size: formatModelSizeMb(status.downloadedMb || status.totalMb || 0),
      });
      btnEl.disabled = true;
      btnEl.textContent = t("voiceModels.readyBtn");
      if (errorEl) errorEl.hidden = true;
      return;
    }

    if (status.error) {
      statusEl.classList.add("error");
      statusEl.textContent = t(missingKey);
      btnEl.disabled = false;
      btnEl.textContent = t(downloadKey);
      if (errorEl) {
        errorEl.hidden = false;
        errorEl.textContent = t("voiceModels.statusError", { err: status.error });
      }
      return;
    }

    statusEl.textContent = t(missingKey);
    btnEl.disabled = false;
    btnEl.textContent = t(downloadKey);
    if (errorEl) errorEl.hidden = true;
  }

  function renderVoiceModels() {
    renderSingleVoiceModel(
      "tts",
      lastVoiceModels ? lastVoiceModels.tts : null,
      "voiceModels.statusTtsMissing",
      "voiceModels.downloadTtsBtn"
    );
    renderSingleVoiceModel(
      "asr",
      lastVoiceModels ? lastVoiceModels.asr : null,
      "voiceModels.statusAsrMissing",
      "voiceModels.downloadAsrBtn"
    );
  }

  function syncVoiceModelsPolling() {
    const active = Boolean(
      lastVoiceModels &&
        ((lastVoiceModels.tts && lastVoiceModels.tts.downloading) ||
          (lastVoiceModels.asr && lastVoiceModels.asr.downloading))
    );
    if (active && !voiceModelsPollTimer) {
      voiceModelsPollTimer = setInterval(() => {
        refreshVoiceModels();
      }, 1500);
    } else if (!active && voiceModelsPollTimer) {
      clearInterval(voiceModelsPollTimer);
      voiceModelsPollTimer = null;
    }
  }

  async function refreshVoiceModels() {
    if (!hasTauri || voiceModelsPollInFlight) return;
    voiceModelsPollInFlight = true;
    try {
      lastVoiceModels = await invoke("cmd_voice_models_status");
      renderVoiceModels();
      syncVoiceModelsPolling();
    } catch (_err) {
      // Ignore transient probe errors so UI stays responsive.
    } finally {
      voiceModelsPollInFlight = false;
    }
  }

  async function downloadVoiceModel(kind) {
    if (!hasTauri) return;
    const btnEl = document.getElementById(`btn-download-${kind}`);
    const errorEl = document.getElementById(`voice-model-${kind}-error`);
    if (btnEl) {
      btnEl.disabled = true;
      btnEl.textContent = t("voiceModels.downloadingBtn");
    }
    if (errorEl) errorEl.hidden = true;
    try {
      lastVoiceModels = await invoke("cmd_download_voice_model", { kind });
      renderVoiceModels();
      syncVoiceModelsPolling();
    } catch (err) {
      if (errorEl) {
        errorEl.hidden = false;
        errorEl.textContent = t("voiceModels.statusError", { err: formatFriendlyError(err) });
      }
      if (btnEl) {
        btnEl.disabled = false;
        btnEl.textContent = t(
          kind === "tts" ? "voiceModels.downloadTtsBtn" : "voiceModels.downloadAsrBtn"
        );
      }
    }
  }

  function applyObsBadgeStyle(el, st) {
    if (!el) return;
    el.classList.remove("installed", "missing", "installing", "recording");
    if (!st) {
      el.classList.add("missing");
      el.textContent = hasTauri ? t("obs.badgeChecking") : t("obs.badgeMissing");
      return;
    }
    if (st.recording) {
      el.classList.add("recording");
      el.textContent = t("obs.badgeRecording");
    } else if (st.installing) {
      el.classList.add("installing");
      el.textContent = t("obs.badgeInstalling");
    } else if (st.installed) {
      el.classList.add("installed");
      el.textContent = t("obs.badgeInstalled");
    } else {
      el.classList.add("missing");
      el.textContent = t("obs.badgeMissing");
    }
  }

  function renderObsStatus() {
    const st = lastObsStatus;
    const badgeEl = document.getElementById("obs-status-badge");
    const missingRow = document.getElementById("obs-missing-actions");
    const installedRow = document.getElementById("obs-installed-actions");
    const installBtn = document.getElementById("btn-obs-install");
    const toggleEl = document.getElementById("obs-auto-record-toggle");
    const stopBtn = document.getElementById("btn-obs-stop-recording");
    const progressWrap = document.getElementById("obs-install-progress");
    const progressFill = document.getElementById("obs-install-progress-fill");
    const statusDetailEl = document.getElementById("obs-install-status");
    const errorEl = document.getElementById("obs-error");

    const lobbyBadge = document.getElementById("lobby-obs-badge");
    const lobbyToggleWrap = document.getElementById("lobby-obs-toggle-wrap");
    const lobbyToggle = document.getElementById("lobby-obs-auto-record-toggle");
    const lobbyMissingText = document.getElementById("lobby-obs-missing-text");
    const lobbyInstallBtn = document.getElementById("btn-lobby-obs-install");
    const lobbyOpenDirBtn = document.getElementById("btn-lobby-obs-open-dir");
    const lobbyStopBtn = document.getElementById("btn-lobby-obs-stop");
    const openDirBtn = document.getElementById("btn-obs-open-dir");

    applyObsBadgeStyle(badgeEl, st);
    applyObsBadgeStyle(lobbyBadge, st);

    const installed = Boolean(st && st.installed);
    const installing = Boolean(st && st.installing);
    const recording = Boolean(st && st.recording);
    const autoRecord = Boolean(st && st.autoRecord);

    if (missingRow) missingRow.hidden = installed;
    if (installedRow) installedRow.hidden = !installed;

    if (installBtn) {
      installBtn.disabled = installing;
      installBtn.textContent = installing ? t("obs.installingBtn") : t("obs.installBtn");
    }
    if (toggleEl) {
      toggleEl.checked = autoRecord;
    }
    if (stopBtn) {
      stopBtn.hidden = !recording;
    }
    if (openDirBtn) {
      openDirBtn.title = (st && st.outputDir) || "";
    }

    if (progressWrap && progressFill) {
      if (installing) {
        const pct = Math.max(5, Math.min(100, Number(st.progressPct ?? 10)));
        progressWrap.hidden = false;
        progressFill.style.width = `${pct}%`;
      } else {
        progressWrap.hidden = true;
      }
    }

    if (statusDetailEl) {
      if (st && st.statusMessage && (installing || !installed)) {
        statusDetailEl.hidden = false;
        if (installing && st.progressPct !== null && st.progressPct !== undefined) {
          statusDetailEl.textContent = t("obs.installingProgress", {
            msg: st.statusMessage,
            pct: st.progressPct,
          });
        } else {
          statusDetailEl.textContent = st.statusMessage;
        }
      } else {
        statusDetailEl.hidden = true;
        statusDetailEl.textContent = "";
      }
    }

    if (errorEl) {
      if (st && st.error) {
        errorEl.hidden = false;
        errorEl.textContent = t("obs.errorPrefix", { err: st.error });
      } else {
        errorEl.hidden = true;
        errorEl.textContent = "";
      }
    }

    if (lobbyToggleWrap) lobbyToggleWrap.hidden = !installed;
    if (lobbyToggle) lobbyToggle.checked = autoRecord;
    if (lobbyMissingText) lobbyMissingText.hidden = installed;
    if (lobbyInstallBtn) {
      lobbyInstallBtn.hidden = installed;
      lobbyInstallBtn.disabled = installing;
      lobbyInstallBtn.textContent = installing ? t("obs.installingBtn") : t("obs.lobbyInstallLink");
    }
    if (lobbyOpenDirBtn) {
      lobbyOpenDirBtn.hidden = !installed;
      lobbyOpenDirBtn.title = (st && st.outputDir) || "";
    }
    if (lobbyStopBtn) {
      lobbyStopBtn.hidden = !recording;
    }
  }

  function syncObsPolling() {
    const active = Boolean(lastObsStatus && (lastObsStatus.installing || lastObsStatus.recording));
    if (active && !obsPollTimer) {
      obsPollTimer = setInterval(() => {
        refreshObsStatus();
      }, 1500);
    } else if (!active && obsPollTimer) {
      clearInterval(obsPollTimer);
      obsPollTimer = null;
    }
  }

  async function refreshObsStatus() {
    if (!hasTauri || obsPollInFlight) {
      if (!hasTauri) renderObsStatus();
      return;
    }
    obsPollInFlight = true;
    try {
      lastObsStatus = await invoke("obs_status");
      renderObsStatus();
      syncObsPolling();
    } catch (_err) {
      // Keep UI responsive on transient probe errors.
    } finally {
      obsPollInFlight = false;
    }
  }

  async function toggleAutoRecord(enabled) {
    if (!hasTauri) return;
    try {
      lastObsStatus = await invoke("set_auto_record", { enabled: Boolean(enabled) });
      renderObsStatus();
      syncObsPolling();
    } catch (err) {
      showSimpleError(formatFriendlyError(err));
      await refreshObsStatus();
    }
  }

  async function triggerInstallObs() {
    if (!hasTauri) return;
    const errorEl = document.getElementById("obs-error");
    if (errorEl) errorEl.hidden = true;
    try {
      lastObsStatus = await invoke("install_obs");
      renderObsStatus();
      syncObsPolling();
    } catch (err) {
      if (errorEl) {
        errorEl.hidden = false;
        errorEl.textContent = t("obs.errorPrefix", { err: formatFriendlyError(err) });
      }
    }
  }

  async function triggerOpenObsDownloadPage() {
    if (!hasTauri) {
      window.open("https://obsproject.com/download", "_blank", "noopener,noreferrer");
      return;
    }
    try {
      await invoke("open_obs_download_page");
    } catch (err) {
      showSimpleError(formatFriendlyError(err));
    }
  }

  async function triggerOpenObsOutputDir() {
    if (!hasTauri) return;
    try {
      await invoke("open_obs_output_dir");
    } catch (err) {
      showSimpleError(formatFriendlyError(err));
    }
  }

  async function triggerStopObsRecording() {
    if (!hasTauri) return;
    try {
      lastObsStatus = await invoke("obs_stop_recording");
      renderObsStatus();
      syncObsPolling();
    } catch (err) {
      showSimpleError(formatFriendlyError(err));
    }
  }

  async function triggerModDownload() {
    if (modDownloading) return;
    modDownloading = true;
    showSimpleError("");
    const advDlBtn = document.getElementById("btn-download-mod");
    if (advDlBtn) {
      advDlBtn.disabled = true;
      advDlBtn.textContent = t("room.downloadingMod");
    }
    renderTopReadinessAndSimpleBanner();
    try {
      const res = await invoke("cmd_install_mod_from_release", {
        targetVersion: null,
        yes: true,
      });
      setJson("room-output", res);
      if (!res || !res.ok) {
        openRoomDetails();
        if (res && res.message) showSimpleError(res.message);
      }
      await refreshReadiness(null);
    } catch (err) {
      const msg = formatFriendlyError(err);
      setJson("room-output", String(err));
      openRoomDetails();
      showSimpleError(msg);
    } finally {
      modDownloading = false;
      if (advDlBtn) {
        advDlBtn.disabled = false;
        advDlBtn.textContent = t("room.downloadModBtn");
      }
      renderTopReadinessAndSimpleBanner();
    }
  }

  async function stopCurrentSession() {
    showSimpleError("");
    const res = await invoke("cmd_stop_session");
    lastSession = res;
    lastLobbyStatus = null;
    resetSteamFriendsUi();
    stopSessionPolling();
    stopLobbyPolling();
    renderSessionStatus();
    setJson("room-output", res);
    refreshRoomSaves();
    refreshObsStatus();
    return res;
  }

  async function copyTextToClipboard(text) {
    if (navigator.clipboard && typeof navigator.clipboard.writeText === "function") {
      try {
        await navigator.clipboard.writeText(text);
        return true;
      } catch (_) {
        // fallback below
      }
    }
    try {
      const ta = document.createElement("textarea");
      ta.value = text;
      ta.setAttribute("readonly", "");
      ta.style.position = "fixed";
      ta.style.opacity = "0";
      document.body.appendChild(ta);
      ta.select();
      const ok = document.execCommand("copy");
      document.body.removeChild(ta);
      return Boolean(ok);
    } catch (_) {
      return false;
    }
  }

  function flashCopyFeedback(message) {
    const el = document.getElementById("lobby-copy-feedback");
    if (!el) return;
    el.hidden = false;
    el.textContent = message;
    if (copyFeedbackTimer !== null) {
      clearTimeout(copyFeedbackTimer);
    }
    copyFeedbackTimer = setTimeout(() => {
      el.hidden = true;
      copyFeedbackTimer = null;
    }, 3500);
  }

  function bindSimpleActions() {
    const toggleBtn = document.getElementById("btn-toggle-view");
    if (toggleBtn) {
      toggleBtn.addEventListener("click", () => {
        setView(currentView === "simple" ? "advanced" : "simple");
      });
    }

    const topPill = document.getElementById("top-readiness-pill");
    if (topPill) {
      topPill.addEventListener("click", () => {
        if (topPill.classList.contains("warn")) {
          openAdvancedTab("env");
        }
      });
    }

    const quickFixBtn = document.getElementById("btn-top-quick-fix");
    if (quickFixBtn) {
      quickFixBtn.addEventListener("click", () => {
        if (quickFixBtn.dataset.action === "download-mod") {
          triggerModDownload();
        } else {
          openAdvancedTab("env");
        }
      });
    }

    const simpleDlBtn = document.getElementById("btn-simple-download-mod");
    if (simpleDlBtn) {
      simpleDlBtn.addEventListener("click", () => {
        triggerModDownload();
      });
    }

    const simpleLocBtn = document.getElementById("btn-simple-locate-game");
    if (simpleLocBtn) {
      simpleLocBtn.addEventListener("click", () => {
        openAdvancedTab("env");
      });
    }

    const simpleModeSel = document.getElementById("simple-host-mode");
    const cloudWrap = document.getElementById("simple-cloud-code-wrap");
    if (simpleModeSel) {
      simpleModeSel.addEventListener("change", () => {
        lobbyModeHint = simpleModeSel.value;
        if (cloudWrap) {
          cloudWrap.hidden = simpleModeSel.value !== "cloud";
        }
      });
    }

    const roomSaveSel = document.getElementById("simple-room-save");
    const newSaveWrap = document.getElementById("simple-new-save-wrap");
    const newSaveInput = document.getElementById("simple-new-save-name");
    if (roomSaveSel) {
      roomSaveSel.addEventListener("change", () => {
        const isNew = roomSaveSel.value === "__new__";
        if (newSaveWrap) {
          newSaveWrap.hidden = !isNew;
        }
        if (isNew && newSaveInput) {
          newSaveInput.focus();
        }
      });
    }

    document.querySelectorAll("#simple-max-players-group .seg-btn").forEach((btn) => {
      btn.addEventListener("click", () => {
        simpleMaxPlayers = Number(btn.dataset.maxPlayers || 4);
        renderSimpleMaxPlayersButtons();
      });
    });

    const ttsDownloadBtn = document.getElementById("btn-download-tts");
    if (ttsDownloadBtn) {
      ttsDownloadBtn.addEventListener("click", () => {
        downloadVoiceModel("tts");
      });
    }

    const asrDownloadBtn = document.getElementById("btn-download-asr");
    if (asrDownloadBtn) {
      asrDownloadBtn.addEventListener("click", () => {
        downloadVoiceModel("asr");
      });
    }

    const obsInstallBtn = document.getElementById("btn-obs-install");
    if (obsInstallBtn) {
      obsInstallBtn.addEventListener("click", () => {
        triggerInstallObs();
      });
    }

    const lobbyObsInstallBtn = document.getElementById("btn-lobby-obs-install");
    if (lobbyObsInstallBtn) {
      lobbyObsInstallBtn.addEventListener("click", () => {
        triggerInstallObs();
      });
    }

    const obsOfficialBtn = document.getElementById("btn-obs-official");
    if (obsOfficialBtn) {
      obsOfficialBtn.addEventListener("click", () => {
        triggerOpenObsDownloadPage();
      });
    }
    for (const id of ["btn-obs-open-dir", "btn-lobby-obs-open-dir"]) {
      const btn = document.getElementById(id);
      if (btn) {
        btn.addEventListener("click", () => {
          triggerOpenObsOutputDir();
        });
      }
    }

    const obsRedetectMissingBtn = document.getElementById("btn-obs-redetect-missing");
    if (obsRedetectMissingBtn) {
      obsRedetectMissingBtn.addEventListener("click", () => {
        refreshObsStatus();
      });
    }

    const obsRedetectInstalledBtn = document.getElementById("btn-obs-redetect-installed");
    if (obsRedetectInstalledBtn) {
      obsRedetectInstalledBtn.addEventListener("click", () => {
        refreshObsStatus();
      });
    }

    const obsToggle = document.getElementById("obs-auto-record-toggle");
    if (obsToggle) {
      obsToggle.addEventListener("change", (ev) => {
        toggleAutoRecord(Boolean(ev.target.checked));
      });
    }

    const lobbyObsToggle = document.getElementById("lobby-obs-auto-record-toggle");
    if (lobbyObsToggle) {
      lobbyObsToggle.addEventListener("change", (ev) => {
        toggleAutoRecord(Boolean(ev.target.checked));
      });
    }

    const obsStopBtn = document.getElementById("btn-obs-stop-recording");
    if (obsStopBtn) {
      obsStopBtn.addEventListener("click", () => {
        triggerStopObsRecording();
      });
    }

    const lobbyObsStopBtn = document.getElementById("btn-lobby-obs-stop");
    if (lobbyObsStopBtn) {
      lobbyObsStopBtn.addEventListener("click", () => {
        triggerStopObsRecording();
      });
    }

    const simpleWithAi = document.getElementById("simple-with-ai");
    const simpleAiPresets = document.getElementById("simple-ai-presets");
    if (simpleWithAi) {
      simpleWithAi.addEventListener("change", () => {
        const checked = Boolean(simpleWithAi.checked);
        if (simpleAiPresets) simpleAiPresets.hidden = !checked;
        if (checked) {
          renderSimpleAiPresetPills();
          maybePromptAntigravityRuntime();
        }
      });
    }

    const createLobbyBtn = document.getElementById("btn-simple-create-lobby");
    if (createLobbyBtn) {
      createLobbyBtn.addEventListener("click", async () => {
        showSimpleError("");
        resetSteamFriendsUi();
        createLobbyBtn.disabled = true;
        createLobbyBtn.textContent = t("simple.creatingLobbyBtn");
        const mode = simpleModeSel ? simpleModeSel.value : "steam";
        lobbyModeHint = mode;
        const cloudCodeEl = document.getElementById("simple-cloud-code");
        const cloudCode = mode === "cloud" && cloudCodeEl ? cloudCodeEl.value.trim() : "";
        const withAi = Boolean(simpleWithAi && simpleWithAi.checked);
        const selectedSaveVal = roomSaveSel ? roomSaveSel.value : "__new__";
        const isCreatingNewSave = !selectedSaveVal || selectedSaveVal === "__new__";
        const saveId = isCreatingNewSave ? null : selectedSaveVal;
        const typedSaveName = newSaveInput ? newSaveInput.value.trim() : "";
        const saveName = isCreatingNewSave
          ? (typedSaveName || t("simple.defaultNewSaveName"))
          : null;
        const optimisticSaveName = saveId
          ? ((cachedRoomSaves.find((s) => s.id === saveId) || {}).name || null)
          : saveName;
        try {
          const status = await invoke("cmd_create_lobby", {
            req: {
              mode,
              withClient: false,
              withAi,
              aiPreset: selectedPresetId,
              aiName: withAi ? getSelectedAiDisplayName() : null,
              aiHighGraphics: false,
              aiAudio: false,
              port: null,
              webPort: null,
              maxPlayers: simpleMaxPlayers,
              lobbyId: null,
              hostSteamId: null,
              joinCode: cloudCode || null,
              shipDir: null,
              saveId,
              saveName,
              language: getLang(),
              dryRun: false,
            },
          });
          lastSession = status;
          lastLobbyStatus = {
            reachable: false,
            authorityRunning: true,
            gameClientRunning: false,
            mode,
            steamAvailable: false,
            steamState: "starting",
            saveId,
            saveName: optimisticSaveName,
            lobbyId: null,
            hostSteamId64: null,
            hostName: null,
            inviteUri: null,
            h2tUri: null,
            memberCount: 0,
            maxPlayers: simpleMaxPlayers,
            members: [],
            error: null,
          };
          if (isCreatingNewSave && newSaveInput) {
            newSaveInput.value = "";
          }
          renderSessionStatus();
          refreshRoomSaves();
          setJson("room-output", status);
          if (status && status.active) {
            startSessionPolling();
            startLobbyPolling();
          }
        } catch (err) {
          const msg = formatFriendlyError(err);
          showSimpleError(msg);
          setJson("room-output", String(err));
          refreshReadiness(null);
        } finally {
          createLobbyBtn.disabled = false;
          createLobbyBtn.textContent = t("simple.createLobbyBtn");
        }
      });
    }

    const simpleJoinInput = document.getElementById("simple-join-uri");
    if (simpleJoinInput) {
      simpleJoinInput.addEventListener("input", () => {
        showSimpleError("");
        if (simpleJoinDebounce !== null) clearTimeout(simpleJoinDebounce);
        simpleJoinDebounce = setTimeout(() => {
          simpleJoinDebounce = null;
          parseSimpleJoinUriLive();
        }, 120);
      });
    }

    const simpleJoinBtn = document.getElementById("btn-simple-join");
    if (simpleJoinBtn) {
      simpleJoinBtn.addEventListener("click", async () => {
        showSimpleError("");
        const uri = simpleJoinInput ? simpleJoinInput.value.trim() : "";
        if (!uri) {
          lastParsedJoin = null;
          lastParsedJoinError = true;
          renderSimpleJoinPreview();
          return;
        }
        simpleJoinBtn.disabled = true;
        const isPreGameRoomUri =
          uri.startsWith("h2t://room?") ||
          uri.startsWith("steam://joinlobby/") ||
          (uri.startsWith("h2t://join?") && uri.includes("mode=steam"));
        simpleJoinBtn.textContent = isPreGameRoomUri ? t("simple.joiningRoomBtn") : t("simple.joiningBtn");
        try {
          if (isPreGameRoomUri) {
            const status = await invoke("cmd_join_room", { uri });
            lastSession = status;
            renderSessionStatus();
            setJson("room-output", status);
            if (status && status.active) {
              startSessionPolling();
              startLobbyPolling();
            }
          } else {
            const status = await invoke("cmd_launch_join", {
              req: {
                uri,
                mode: null,
                lobbyId: null,
                hostSteamId: null,
                joinCode: null,
                host: null,
                port: null,
                language: getLang(),
                dryRun: false,
              },
            });
            lastSession = status;
            lastLobbyStatus = null;
            stopLobbyPolling();
            renderSessionStatus();
            refreshObsStatus();
            setJson("room-output", status);
            if (status && status.active) {
              startSessionPolling();
            }
          }
        } catch (err) {
          const msg = formatFriendlyError(err);
          showSimpleError(msg);
          setJson("room-output", String(err));
          refreshReadiness(null);
        } finally {
          simpleJoinBtn.disabled = false;
          simpleJoinBtn.textContent = t("simple.joinBtn");
        }
      });
    }

    const copyBtn = document.getElementById("btn-copy-invite");
    if (copyBtn) {
      copyBtn.addEventListener("click", async () => {
        const input = document.getElementById("lobby-invite-input");
        const value = input ? input.value.trim() : "";
        if (!value) return;
        const ok = await copyTextToClipboard(value);
        flashCopyFeedback(ok ? t("simple.copiedFeedback") : t("simple.copyFailed"));
      });
    }

        const copyAltBtn = document.getElementById("btn-copy-alt-invite");
    if (copyAltBtn) {
      copyAltBtn.addEventListener("click", async () => {
        const altInput = document.getElementById("lobby-alt-invite-input");
        const value = altInput ? altInput.value.trim() : "";
        if (!value) return;
        const ok = await copyTextToClipboard(value);
        flashCopyFeedback(ok ? t("simple.copiedFeedback") : t("simple.copyFailed"));
      });
    }

    const steamInviteBtn = document.getElementById("btn-steam-invite");
    if (steamInviteBtn) {
      steamInviteBtn.addEventListener("click", async () => {
        showSimpleError("");
        steamFriendsOpen = !steamFriendsOpen;
        renderSteamFriendsPanel();
        if (steamFriendsOpen) {
          await refreshSteamFriends();
        }
      });
    }

    const steamFriendsSearch = document.getElementById("steam-friends-search");
    if (steamFriendsSearch) {
      steamFriendsSearch.addEventListener("input", () => {
        if (steamFriendsSearchDebounce !== null) {
          clearTimeout(steamFriendsSearchDebounce);
        }
        steamFriendsSearchDebounce = setTimeout(() => {
          steamFriendsSearchDebounce = null;
          if (steamFriendsOpen) {
            refreshSteamFriends();
          }
        }, 120);
      });
    }

    const refreshSteamFriendsBtn = document.getElementById("btn-refresh-steam-friends");
    if (refreshSteamFriendsBtn) {
      refreshSteamFriendsBtn.addEventListener("click", () => {
        refreshSteamFriends();
      });
    }

    const retrySteamBtn = document.getElementById("btn-retry-steam-lobby");
    if (retrySteamBtn) {
      retrySteamBtn.addEventListener("click", async () => {
        showSimpleError("");
        retrySteamBtn.disabled = true;
        try {
          const status = await invoke("cmd_lobby_steam_action", { action: "create_lobby" });
          lastLobbyStatus = status;
          renderSimpleLobbyState();
        } catch (err) {
          showSimpleError(formatFriendlyError(err));
        } finally {
          retrySteamBtn.disabled = false;
        }
      });
    }

    const startGameBtn = document.getElementById("btn-simple-start-game");
    if (startGameBtn) {
      startGameBtn.addEventListener("click", async () => {
        showSimpleError("");
        const st = lastLobbyStatus;
        const isGuestWaiting =
          st && st.isHost === false && !(st.roomPhase === "in_game" && st.gameJoinUri);
        if (isGuestWaiting) {
          startGameBtn.disabled = true;
          try {
            const updated = await invoke("cmd_toggle_room_ready", { ready: null });
            lastLobbyStatus = updated;
          } catch (err) {
            showSimpleError(formatFriendlyError(err));
          } finally {
            startGameBtn.disabled = false;
            renderSimpleLobbyState();
          }
          return;
        }
        startGameBtn.dataset.launching = "1";
        startGameBtn.disabled = true;
        startGameBtn.textContent = t("simple.startingGameBtn");
        const withAi = Boolean(simpleWithAi && simpleWithAi.checked);
        try {
          const status = await invoke("cmd_start_lobby_game", {
            withAi,
            aiPreset: selectedPresetId,
            aiName: withAi ? getSelectedAiDisplayName() : null,
            language: getLang(),
          });
          lastSession = status;
          renderSessionStatus();
          setJson("room-output", status);
          refreshObsStatus();
          await pollLobbyOnce();
        } catch (err) {
          showSimpleError(formatFriendlyError(err));
          setJson("room-output", String(err));
        } finally {
          delete startGameBtn.dataset.launching;
          renderSimpleLobbyState();
        }
      });
    }

    const closeLobbyBtn = document.getElementById("btn-simple-close-lobby");
    if (closeLobbyBtn) {
      closeLobbyBtn.addEventListener("click", async () => {
        closeLobbyBtn.disabled = true;
        closeLobbyBtn.textContent = t("simple.closingLobbyBtn");
        try {
          await stopCurrentSession();
        } catch (err) {
          showSimpleError(formatFriendlyError(err));
        } finally {
          closeLobbyBtn.disabled = false;
          closeLobbyBtn.textContent = t("simple.closeLobbyBtn");
        }
      });
    }

    const stopJoinedBtn = document.getElementById("btn-simple-stop-joined");
    if (stopJoinedBtn) {
      stopJoinedBtn.addEventListener("click", async () => {
        stopJoinedBtn.disabled = true;
        try {
          await stopCurrentSession();
        } catch (err) {
          showSimpleError(formatFriendlyError(err));
        } finally {
          stopJoinedBtn.disabled = false;
        }
      });
    }
  }

  function bindActions() {
    bindSimpleActions();

    const gameChip = document.getElementById("readiness-game-chip");
    if (gameChip) {
      gameChip.addEventListener("click", () => {
        if (gameChip.classList.contains("warn")) {
          openAdvancedTab("env");
        }
      });
    }

    const refreshReadyBtn = document.getElementById("btn-refresh-readiness");
    if (refreshReadyBtn) {
      refreshReadyBtn.addEventListener("click", () => {
        refreshReadiness(null);
        pollSessionOnce();
      });
    }

    const downloadModBtn = document.getElementById("btn-download-mod");
    if (downloadModBtn) {
      downloadModBtn.addEventListener("click", () => {
        triggerModDownload();
      });
    }

    const stopGameBtn = document.getElementById("btn-stop-game");
    if (stopGameBtn) {
      stopGameBtn.addEventListener("click", async () => {
        stopGameBtn.disabled = true;
        try {
          await stopCurrentSession();
        } catch (err) {
          setJson("room-output", String(err));
          openRoomDetails();
        } finally {
          stopGameBtn.disabled = false;
        }
      });
    }

    const launchHostBtn = document.getElementById("btn-launch-host");
    if (launchHostBtn) {
      launchHostBtn.addEventListener("click", async () => {
        launchHostBtn.disabled = true;
        launchHostBtn.textContent = t("room.launchingBtn");
        try {
          const status = await invoke("cmd_launch_host", { req: buildHostRequest(false) });
          lastSession = status;
          renderSessionStatus();
          refreshObsStatus();
          setJson("room-output", status);
          if (status && status.active) {
            startSessionPolling();
            startLobbyPolling();
          }
        } catch (err) {
          setJson("room-output", String(err));
          openRoomDetails();
          refreshReadiness(null);
        } finally {
          launchHostBtn.disabled = false;
          launchHostBtn.textContent = t("room.launchHostBtn");
        }
      });
    }

    document.getElementById("btn-plan-host").addEventListener("click", async () => {
      try {
        const plan = await invoke("cmd_plan_host", { req: buildHostRequest(true) });
        setJson("room-output", plan);
        openRoomDetails();
      } catch (err) {
        setJson("room-output", String(err));
        openRoomDetails();
      }
    });

    const launchJoinBtn = document.getElementById("btn-launch-join");
    if (launchJoinBtn) {
      launchJoinBtn.addEventListener("click", async () => {
        launchJoinBtn.disabled = true;
        launchJoinBtn.textContent = t("room.launchingBtn");
        try {
          const status = await invoke("cmd_launch_join", { req: buildJoinRequest(false) });
          lastSession = status;
          renderSessionStatus();
          refreshObsStatus();
          setJson("room-output", status);
          if (status && status.active) {
            startSessionPolling();
          }
        } catch (err) {
          setJson("room-output", String(err));
          openRoomDetails();
          refreshReadiness(null);
        } finally {
          launchJoinBtn.disabled = false;
          launchJoinBtn.textContent = t("room.launchJoinBtn");
        }
      });
    }

    document.getElementById("btn-parse-uri").addEventListener("click", async () => {
      try {
        const res = await invoke("cmd_parse_uri", {
          uri: document.getElementById("join-uri").value.trim(),
        });
        setJson("room-output", res);
        openRoomDetails();
      } catch (err) {
        setJson("room-output", String(err));
        openRoomDetails();
      }
    });

    document.getElementById("btn-plan-join").addEventListener("click", async () => {
      try {
        const res = await invoke("cmd_plan_join", { req: buildJoinRequest(true) });
        setJson("room-output", res);
        openRoomDetails();
      } catch (err) {
        setJson("room-output", String(err));
        openRoomDetails();
      }
    });

    document.getElementById("btn-agent-plan").addEventListener("click", async () => {
      try {
        const res = await invoke("cmd_agent_launch_plan", {
          presetId: selectedPresetId,
          voicePackId: selectedVoiceId,
          costume: null,
          tint: null,
          aiHighGraphics: document.getElementById("agent-high-gfx").checked,
          aiAudio: document.getElementById("agent-audio").checked,
        });
        setJson("agent-output", res);
      } catch (err) {
        setJson("agent-output", String(err));
      }
    });

    document.getElementById("btn-save-appearance").addEventListener("click", async () => {
      try {
        const updated = await invoke("cmd_set_appearance", {
          costume: document.getElementById("app-costume").value,
          tint: document.getElementById("app-tint").value,
          seatRing: document.getElementById("app-seat-ring").checked,
          seat: null,
        });
        const costumeName = t(`costume.${updated.costume}`, null, updated.costume);
        const tintName = t(`tint.${updated.tint}`, null, updated.tint);
        alert(t("appearance.savedAlert", { costume: costumeName, tint: tintName }));
      } catch (err) {
        alert(String(err));
      }
    });

    document.getElementById("btn-equip-voice").addEventListener("click", async () => {
      try {
        const res = await invoke("cmd_equip_voice", {
          packId: selectedVoiceId,
          playbackMode: document.getElementById("voice-playback-mode").value,
        });
        setJson("voice-output", res.voice);
      } catch (err) {
        setJson("voice-output", String(err));
      }
    });

    document.getElementById("btn-validate-voice").addEventListener("click", async () => {
      try {
        const res = await invoke("cmd_validate_voice_json", {
          jsonText: document.getElementById("voice-json-input").value,
        });
        setJson("voice-output", { ok: true, pack: res });
      } catch (err) {
        setJson("voice-output", String(err));
      }
    });

    document.getElementById("btn-mem-status").addEventListener("click", async () => {
      try {
        const res = await invoke("cmd_memory_status_plan", {
          workspaceDir: document.getElementById("mem-dir").value.trim() || null,
          dryRun: true,
        });
        setJson("mem-output", res);
      } catch (err) {
        setJson("mem-output", String(err));
      }
    });

    document.getElementById("btn-mem-push-pr").addEventListener("click", async () => {
      try {
        const res = await invoke("cmd_memory_push_pr_plan", {
          workspaceDir: document.getElementById("mem-dir").value.trim() || null,
          branch: null,
          dryRun: true,
        });
        setJson("mem-output", res);
      } catch (err) {
        setJson("mem-output", String(err));
      }
    });

    document.getElementById("host-with-ai").addEventListener("change", (ev) => {
      if (ev.target.checked) {
        maybePromptAntigravityRuntime();
      }
    });

    document.getElementById("btn-debug-report").addEventListener("click", async () => {
      maybePromptAntigravityRuntime();
      try {
        const res = await invoke("cmd_debug_report_plan", {
          profile: document.getElementById("debug-profile").value,
          reportText: document.getElementById("debug-report-text").value.trim() || null,
          dryRun: true,
        });
        setJson("debug-output", res);
      } catch (err) {
        setJson("debug-output", String(err));
      }
    });

    document.getElementById("btn-runtime-auto-install").addEventListener("click", async () => {
      const log = document.getElementById("runtime-modal-log");
      if (log) {
        log.hidden = false;
        log.textContent = t("modal.downloading");
      }
      try {
        const res = await invoke("cmd_install_agent_runtime", {
          runtime: "antigravity",
          yes: true,
          dryRun: false,
        });
        if (log) log.textContent = JSON.stringify(res, null, 2);
        if (res && res.ok) {
          runtimePromptDismissed = true;
        }
      } catch (err) {
        if (log) log.textContent = String(err);
      }
    });

    document.getElementById("btn-runtime-manual-cli").addEventListener("click", () => {
      const modal = document.getElementById("runtime-modal");
      if (modal) modal.hidden = true;
      runtimePromptDismissed = true;
      openAdvancedTab("env");
    });

    document.getElementById("btn-runtime-dismiss").addEventListener("click", () => {
      const modal = document.getElementById("runtime-modal");
      if (modal) modal.hidden = true;
      runtimePromptDismissed = true;
    });

    document.getElementById("btn-detect-env").addEventListener("click", () => {
      refreshEnv(document.getElementById("env-game-dir").value.trim());
    });

    const topUpdateBtn = document.getElementById("btn-top-update");
    if (topUpdateBtn) {
      topUpdateBtn.addEventListener("click", () => {
        if (
          lastUpdateReport &&
          lastUpdateReport.updateAvailable &&
          !lastUpdateReport.suppressedByPin &&
          !getPinnedVersion()
        ) {
          openLatestUpdateModal();
        } else {
          openAdvancedTab("env");
          checkUpdates(false);
        }
      });
    }

    const checkUpdateBtn = document.getElementById("btn-check-update");
    if (checkUpdateBtn) {
      checkUpdateBtn.addEventListener("click", () => {
        checkUpdates(false);
      });
    }

    const versionSelect = document.getElementById("update-version-select");
    if (versionSelect) {
      versionSelect.addEventListener("change", () => {
        renderSelectedVersionPreview();
      });
    }

    const switchVersionBtn = document.getElementById("btn-switch-version");
    if (switchVersionBtn) {
      switchVersionBtn.addEventListener("click", () => {
        const entry = getSelectedCatalogEntry();
        if (entry) {
          openVersionModal(entry, false);
        }
      });
    }

    const rollbackPrevBtn = document.getElementById("btn-rollback-prev");
    if (rollbackPrevBtn) {
      rollbackPrevBtn.addEventListener("click", () => {
        const candidate = findRollbackCandidate();
        if (candidate) {
          openVersionModal(candidate, true);
        }
      });
    }

    const unpinBtn = document.getElementById("btn-unpin-version");
    if (unpinBtn) {
      unpinBtn.addEventListener("click", async () => {
        if (!hasTauri) return;
        try {
          cachedConfig = await invoke("cmd_set_pinned_version", { version: null });
          if (lastUpdateReport) {
            lastUpdateReport.pinnedVersion = null;
            lastUpdateReport.suppressedByPin = false;
          }
          if (cachedCatalog) {
            cachedCatalog.pinnedVersion = null;
            if (Array.isArray(cachedCatalog.entries)) {
              cachedCatalog.entries.forEach((e) => {
                e.isPinned = false;
              });
            }
          }
          renderUpdateUi();
          setJson("update-output", cachedConfig.update);
        } catch (err) {
          setJson("update-output", String(err));
        }
      });
    }

    const autoCheckEl = document.getElementById("update-auto-check");
    if (autoCheckEl) {
      autoCheckEl.addEventListener("change", async (ev) => {
        if (!hasTauri) return;
        try {
          cachedConfig = await invoke("cmd_set_config_key", {
            key: "update.auto_check",
            value: ev.target.checked ? "true" : "false",
          });
        } catch (err) {
          setJson("update-output", String(err));
        }
      });
    }

    const includePreEl = document.getElementById("update-include-prerelease");
    if (includePreEl) {
      includePreEl.addEventListener("change", async (ev) => {
        if (!hasTauri) return;
        try {
          cachedConfig = await invoke("cmd_set_config_key", {
            key: "update.include_prerelease",
            value: ev.target.checked ? "true" : "false",
          });
          await checkUpdates(false);
        } catch (err) {
          setJson("update-output", String(err));
        }
      });
    }

    const confirmUpdateBtn = document.getElementById("btn-update-confirm");
    if (confirmUpdateBtn) {
      confirmUpdateBtn.addEventListener("click", async () => {
        const log = document.getElementById("update-modal-log");
        if (log) {
          log.hidden = false;
          log.textContent = t("update.downloading");
        }
        confirmUpdateBtn.disabled = true;
        try {
          const action = pendingModalAction;
          let res;
          if (action && action.viaRollbackCmd) {
            res = await invoke("cmd_rollback_update", {
              yes: true,
              dryRun: false,
              launchHandoff: true,
              pinOnDowngrade: true,
            });
          } else {
            res = await invoke("cmd_apply_update", {
              yes: true,
              dryRun: false,
              includePrerelease: null,
              launchHandoff: true,
              targetVersion: action && action.entry ? action.entry.version : null,
              pinOnDowngrade: true,
              force: Boolean(action && action.mode === "reinstall"),
            });
          }
          setJson("update-output", res);
          if (res && res.status === "handoff_spawned") {
            if (log) log.textContent = t("update.restarting");
          } else if (res && res.status === "fallback_manual_url") {
            if (log) {
              log.textContent = t("update.fallbackManual", {
                url: res.releaseUrl || "https://github.com/MuGdxy/Hades2Together/releases",
              });
            }
          } else if (log) {
            log.textContent = JSON.stringify(res, null, 2);
          }
          if (res && (res.status === "staged" || res.status === "handoff_spawned")) {
            cachedConfig = await invoke("cmd_get_config").catch(() => cachedConfig);
            renderUpdateUi();
          }
        } catch (err) {
          if (log) log.textContent = String(err);
        } finally {
          confirmUpdateBtn.disabled = false;
        }
      });
    }

    const openPageBtn = document.getElementById("btn-update-open-page");
    if (openPageBtn) {
      openPageBtn.addEventListener("click", () => {
        const url =
          (pendingModalAction && pendingModalAction.entry && pendingModalAction.entry.releaseUrl) ||
          (lastUpdateReport && lastUpdateReport.releaseUrl) ||
          "https://github.com/MuGdxy/Hades2Together/releases";
        window.open(url, "_blank", "noopener,noreferrer");
      });
    }

    const dismissUpdateBtn = document.getElementById("btn-update-dismiss");
    if (dismissUpdateBtn) {
      dismissUpdateBtn.addEventListener("click", () => {
        const modal = document.getElementById("update-modal");
        if (modal) modal.hidden = true;
        pendingModalAction = null;
      });
    }
  }

  document.addEventListener("DOMContentLoaded", async () => {
    bindTabs();
    bindActions();
    if (window.H2T_I18N) {
      await window.H2T_I18N.init();
      await syncLanguageConfig(getLang());
      window.H2T_I18N.onChange((lang) => {
        syncLanguageConfig(lang);
        setView(currentView);
        renderEnvPill();
        renderReadinessBar();
        renderSessionStatus();
        renderSimpleMaxPlayersButtons();
        renderRoomSaveSelect();
        renderSimpleAiPresetPills();
        renderSimpleJoinPreview();
        renderSteamListenerPill();
        renderSimpleLobbyState();
        renderVoiceModels();
        renderObsStatus();
        renderUpdateUi();
        renderPresets();
        renderAppearance();
        renderVoices();
      });
    }
    setView("simple");
    renderSimpleMaxPlayersButtons();
    renderRoomSaveSelect();
    renderSimpleAiPresetPills();
    renderSimpleJoinPreview();
    renderSimpleLobbyState();
    renderVoiceModels();
    renderObsStatus();
    refreshEnv(null);
    refreshReadiness(null);
    refreshRoomSaves();
    refreshVoiceModels();
    refreshObsStatus();
    pollSessionOnce();
    startSteamListenerPolling();
    refreshPresets();
    refreshAppearance();
    refreshVoices();
    initUpdatePreference();
  });
})();
