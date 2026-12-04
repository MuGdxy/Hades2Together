// Thin MVP View controller: calls Tauri 2 `invoke` commands backed directly by `h2t-core`.
(function () {
  const hasTauri = Boolean(window.__TAURI__ && window.__TAURI__.core && window.__TAURI__.core.invoke);

  async function invoke(cmd, args = {}) {
    if (!hasTauri) {
      throw new Error(`Tauri runtime not detected; use CLI equivalent (h2t --help) or launch desktop app. [cmd=${cmd}]`);
    }
    return window.__TAURI__.core.invoke(cmd, args);
  }

  let selectedPresetId = "guide-newcomer";
  let selectedVoiceId = "moyuan_guide";
  let runtimePromptDismissed = false;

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

  async function maybePromptAntigravityRuntime() {
    if (!hasTauri || runtimePromptDismissed) return;
    try {
      const report = await invoke("cmd_check_agent_runtime");
      if (report && report.needsInstallPrompt) {
        const modal = document.getElementById("runtime-modal");
        const msg = document.getElementById("runtime-modal-message");
        const log = document.getElementById("runtime-modal-log");
        if (msg && report.promptMessageZh) {
          msg.textContent = report.promptMessageZh;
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
      const det = await invoke("cmd_detect_env", { gameDir: overrideDir || null });
      const pill = document.getElementById("env-status");
      if (pill) {
        pill.textContent = det.found
          ? `已检测到 Hades II (${det.platform} · ${det.source})`
          : `未自动检测到 Hades II (${det.platform}) · 可手动指定路径`;
      }
      setJson("env-output", det);
    } catch (err) {
      const pill = document.getElementById("env-status");
      if (pill) pill.textContent = "静态预览模式 · 使用 h2t CLI 或 Tauri 桌面端运行";
      setJson("env-output", String(err));
    }
  }

  async function refreshPresets() {
    const container = document.getElementById("preset-cards");
    if (!container) return;
    try {
      const presets = await invoke("cmd_list_presets");
      container.innerHTML = "";
      presets.forEach((p) => {
        const card = document.createElement("div");
        card.className = "card selectable" + (p.id === selectedPresetId ? " selected" : "");
        card.innerHTML = `
          <h3>${p.nameZh} <span class="badge">${p.id}</span></h3>
          <p class="subtitle">${p.audience}</p>
          <p style="font-size:13px;margin:8px 0;">${p.tagline}</p>
          <div>
            <span class="tag">声线: ${p.defaultVoicePack}</span>
            <span class="tag">礼服: ${p.defaultCostume}</span>
            <span class="tag">${p.injectWorldLore ? "注入世界观" : "零百科萌新"}</span>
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
    } catch (err) {
      setJson("agent-output", String(err));
    }
  }

  async function refreshAppearance() {
    try {
      const [catalog, cfg] = await Promise.all([
        invoke("cmd_list_appearance"),
        invoke("cmd_get_config"),
      ]);
      const costumeSel = document.getElementById("app-costume");
      const tintSel = document.getElementById("app-tint");
      costumeSel.innerHTML = catalog.costumes
        .map((c) => `<option value="${c.id}">${c.nameZh} (${c.id})</option>`)
        .join("");
      tintSel.innerHTML = catalog.tints
        .map((t) => `<option value="${t.id}">${t.nameZh} (${t.hex})</option>`)
        .join("");
      costumeSel.value = cfg.appearance.costume;
      tintSel.value = cfg.appearance.tint;
      document.getElementById("app-seat-ring").checked = Boolean(cfg.appearance.seatRing);

      const tintHex = Object.fromEntries(catalog.tints.map((t) => [t.id, t.hex]));
      const seatGrid = document.getElementById("seat-defaults-list");
      seatGrid.innerHTML = catalog.seatDefaults
        .map(
          (s) => `
          <div class="seat-chip">
            <span>席位 ${s.seat}</span>
            <span><span class="swatch" style="background:${tintHex[s.tint] || "#e4bd84"}"></span>${s.costume}</span>
          </div>`
        )
        .join("");
    } catch (_) {
      // Static preview fallback
    }
  }

  async function refreshVoices() {
    const container = document.getElementById("voice-cards");
    if (!container) return;
    try {
      const [packs, cfg] = await Promise.all([
        invoke("cmd_list_voices"),
        invoke("cmd_get_config"),
      ]);
      selectedVoiceId = cfg.voice.equippedPackId;
      document.getElementById("voice-playback-mode").value = cfg.voice.playbackMode;
      container.innerHTML = "";
      packs.forEach((v) => {
        const card = document.createElement("div");
        card.className = "card selectable" + (v.id === selectedVoiceId ? " selected" : "");
        card.innerHTML = `
          <h3>${v.name} <span class="badge">${v.voiceHash}</span></h3>
          <p class="subtitle">${v.id} · ${v.language} · ${v.source}</p>
          <p style="font-size:13px;margin:8px 0;">${v.description}</p>
          <div>
            ${v.fallback.kokoro ? `<span class="tag">Kokoro: ${v.fallback.kokoro}</span>` : ""}
            ${v.fallback.edge ? `<span class="tag">Edge: ${v.fallback.edge}</span>` : ""}
          </div>
        `;
        card.addEventListener("click", () => {
          selectedVoiceId = v.id;
          container.querySelectorAll(".card").forEach((c) => c.classList.remove("selected"));
          card.classList.add("selected");
        });
        container.appendChild(card);
      });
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
        alert("已保存外观配置: " + updated.costume + " / " + updated.tint);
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

    // Runtime modal buttons (consent-gated: --yes only when player clicks install)
    document.getElementById("btn-runtime-auto-install").addEventListener("click", async () => {
      const log = document.getElementById("runtime-modal-log");
      if (log) {
        log.hidden = false;
        log.textContent = "已确认授权，正在通过官方渠道下载 Antigravity（不卡死，网络受限时自动降级为官方链接）…";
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
  }

  document.addEventListener("DOMContentLoaded", () => {
    bindTabs();
    bindActions();
    refreshEnv(null);
    refreshPresets();
    refreshAppearance();
    refreshVoices();
  });
})();
