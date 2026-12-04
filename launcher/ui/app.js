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

  let selectedPresetId = "guide-newcomer";
  let selectedVoiceId = "moyuan_guide";
  let runtimePromptDismissed = false;
  let lastEnv = null;
  let cachedPresets = null;
  let cachedAppearance = null;
  let cachedConfig = null;
  let cachedVoices = null;
  let lastUpdateReport = null;
  let updateState = "idle"; // idle | checking | ready | failed
  const CURRENT_VERSION = "0.1.0";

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

  function renderUpdateUi() {
    const topBtn = document.getElementById("btn-top-update");
    const statusLine = document.getElementById("update-status-text");
    const installBtn = document.getElementById("btn-install-update");
    if (topBtn) {
      topBtn.classList.remove("has-update", "up-to-date");
      if (updateState === "checking") {
        topBtn.textContent = t("update.topChecking");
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
      } else if (lastUpdateReport && lastUpdateReport.updateAvailable) {
        statusLine.textContent = t("update.statusAvailable", {
          latest: lastUpdateReport.latestVersion || "",
          current: lastUpdateReport.currentVersion || CURRENT_VERSION,
        });
      } else if (lastUpdateReport && lastUpdateReport.status === "up_to_date") {
        statusLine.textContent = t("update.statusUpToDate", {
          version: lastUpdateReport.currentVersion || CURRENT_VERSION,
        });
      } else if (lastUpdateReport && lastUpdateReport.status === "no_releases") {
        statusLine.textContent = t("update.statusNoReleases", {
          version: lastUpdateReport.currentVersion || CURRENT_VERSION,
        });
      } else {
        statusLine.textContent = t("update.statusIdle", { version: CURRENT_VERSION });
      }
    }
    if (installBtn) {
      installBtn.disabled = !(lastUpdateReport && lastUpdateReport.updateAvailable);
    }
  }

  function openUpdateModal() {
    if (!lastUpdateReport || !lastUpdateReport.updateAvailable) return;
    const modal = document.getElementById("update-modal");
    const summary = document.getElementById("update-modal-summary");
    const notes = document.getElementById("update-modal-notes");
    const log = document.getElementById("update-modal-log");
    if (summary) {
      summary.textContent = t("update.modalSummary", {
        latest: lastUpdateReport.latestVersion || "",
        current: lastUpdateReport.currentVersion || CURRENT_VERSION,
      });
    }
    if (notes) {
      const body = (lastUpdateReport.releaseNotes || "").trim();
      notes.textContent = body ? body.slice(0, 1200) : t("update.modalNotesEmpty");
    }
    if (log) {
      log.hidden = true;
      log.textContent = "";
    }
    if (modal) modal.hidden = false;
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
    try {
      const report = await invoke("cmd_check_update", { includePrerelease: null });
      lastUpdateReport = report;
      updateState = "ready";
      renderUpdateUi();
      if (!silent) {
        setJson("update-output", report);
        if (report && report.updateAvailable) {
          openUpdateModal();
        }
      }
    } catch (err) {
      updateState = silent ? "idle" : "failed";
      renderUpdateUi();
      if (!silent) {
        setJson("update-output", String(err));
      }
    }
  }

  async function initUpdatePreference() {
    if (!hasTauri) {
      renderUpdateUi();
      return;
    }
    try {
      const cfg = cachedConfig || (await invoke("cmd_get_config"));
      cachedConfig = cfg;
      const autoEl = document.getElementById("update-auto-check");
      const autoOn = !(cfg && cfg.update && cfg.update.autoCheck === false);
      if (autoEl) autoEl.checked = autoOn;
      renderUpdateUi();
      if (autoOn) {
        checkUpdates(true);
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
    } catch (err) {
      lastEnv = null;
      renderEnvPill();
      setJson("env-output", String(err));
    }
  }

  function renderPresets() {
    const container = document.getElementById("preset-cards");
    if (!container || !Array.isArray(cachedPresets)) return;
    const isEn = getLang() === "en";
    container.innerHTML = "";
    cachedPresets.forEach((p) => {
      const fallbackName = isEn ? (p.nameEn || p.nameZh || p.id) : (p.nameZh || p.nameEn || p.id);
      const name = t(`preset.${p.id}.name`, null, fallbackName);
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
      });
      container.appendChild(card);
    });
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

  function bindActions() {
    document.getElementById("btn-plan-host").addEventListener("click", async () => {
      try {
        const mode = document.getElementById("host-mode").value;
        const code = document.getElementById("host-code").value.trim();
        const plan = await invoke("cmd_plan_host", {
          req: {
            mode,
            withClient: document.getElementById("host-with-client").checked,
            withAi: document.getElementById("host-with-ai").checked,
            aiPreset: selectedPresetId,
            aiHighGraphics: document.getElementById("host-ai-high-gfx").checked,
            aiAudio: document.getElementById("host-ai-audio").checked,
            port: Number(document.getElementById("host-port").value) || 27780,
            webPort: Number(document.getElementById("host-web-port").value) || 27781,
            lobbyId: mode === "steam" && code ? code : null,
            hostSteamId: null,
            joinCode: mode === "cloud" && code ? code : null,
            shipDir: null,
            dryRun: true,
          },
        });
        setJson("room-output", plan);
      } catch (err) {
        setJson("room-output", String(err));
      }
    });

    document.getElementById("btn-parse-uri").addEventListener("click", async () => {
      try {
        const res = await invoke("cmd_parse_uri", {
          uri: document.getElementById("join-uri").value.trim(),
        });
        setJson("room-output", res);
      } catch (err) {
        setJson("room-output", String(err));
      }
    });

    document.getElementById("btn-plan-join").addEventListener("click", async () => {
      try {
        const res = await invoke("cmd_plan_join", {
          req: {
            uri: document.getElementById("join-uri").value.trim(),
            mode: null,
            lobbyId: null,
            hostSteamId: null,
            joinCode: null,
            host: null,
            port: null,
            dryRun: true,
          },
        });
        setJson("room-output", res);
      } catch (err) {
        setJson("room-output", String(err));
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
      switchTab("env");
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
        if (lastUpdateReport && lastUpdateReport.updateAvailable) {
          openUpdateModal();
        } else {
          switchTab("env");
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

    const installUpdateBtn = document.getElementById("btn-install-update");
    if (installUpdateBtn) {
      installUpdateBtn.addEventListener("click", () => {
        openUpdateModal();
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
          const res = await invoke("cmd_apply_update", {
            yes: true,
            dryRun: false,
            includePrerelease: null,
            launchHandoff: true,
          });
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
      });
    }
  }

  document.addEventListener("DOMContentLoaded", async () => {
    bindTabs();
    bindActions();
    if (window.H2T_I18N) {
      await window.H2T_I18N.init();
      window.H2T_I18N.onChange(() => {
        renderEnvPill();
        renderUpdateUi();
        renderPresets();
        renderAppearance();
        renderVoices();
      });
    }
    refreshEnv(null);
    refreshPresets();
    refreshAppearance();
    refreshVoices();
    initUpdatePreference();
  });
})();
