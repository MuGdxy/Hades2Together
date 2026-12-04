//! Thin Tauri 2 desktop MVP presenter for Hades2Together (D116).
//!
//! Zero duplicated business logic: every `#[tauri::command]` delegates directly to `h2t_core`.

use std::path::{Path, PathBuf};
use std::sync::Mutex;

use serde::{Deserialize, Serialize};
use tauri::Manager;

use h2t_core::agent::{self, AgentPreset};
use h2t_core::appearance::{self, AppearanceCatalog, AppearanceConfig, SeatAppearanceOverride};
use h2t_core::bridge::{self, BridgeCommandPlan, DebugReportOptions};
use h2t_core::config::{load_config, resolve_config_dir, save_config, set_config_key, LauncherConfig};
use h2t_core::env::{detect_game_installation, GameDetection};
use h2t_core::error::H2tError;
use h2t_core::room::{
    assemble_launch_plan, build_agent_launch_plan, build_invite_bundle, check_launch_readiness,
    default_mod_search_dirs, parse_join_uri, plan_host, plan_join, spawn_launch_plan,
    AgentLaunchPlan, ConnectionMode, HostOptions, InviteBundle, JoinOptions, LaunchPlan,
    LaunchReadinessReport, ParsedJoinUri, RunningSession, SessionStatusReport, MOD_CACHE_SUBDIR,
};
use h2t_core::runtime::{
    check_runtimes, install_runtime_live, RuntimeCheckReport, RuntimeInstallOptions,
    RuntimeInstallResult,
};
use h2t_core::update::{
    apply_update_live, check_for_update_live, install_mod_from_release_live, list_releases_live,
    resolve_rollback_target_live, ModInstallOptions, ModInstallResult, ReleaseCatalogReport,
    ReleaseListOptions, UpdateApplyOptions, UpdateApplyResult, UpdateCheckOptions,
    UpdateCheckReport, DEFAULT_VERSIONS_SUBDIR,
};
use h2t_core::voice::{self, PlaybackMode, VoicePack};

struct SessionState(Mutex<Option<RunningSession>>);

fn map_err(err: H2tError) -> String {
    serde_json::to_string(&err.to_payload()).unwrap_or_else(|_| err.to_string())
}

fn load_ctx() -> Result<(PathBuf, LauncherConfig, PathBuf), String> {
    let config_dir = resolve_config_dir(None).map_err(map_err)?;
    let cfg = load_config(&config_dir).map_err(map_err)?;
    let repo_root = bridge::resolve_repo_root(None, cfg.repo_dir.as_deref());
    Ok((config_dir, cfg, repo_root))
}

fn resolve_ship_dir(cfg: &LauncherConfig, override_dir: Option<String>) -> PathBuf {
    if let Some(d) = override_dir.filter(|s| !s.trim().is_empty()) {
        let p = PathBuf::from(d);
        if p.join("Ship").is_dir() && !p.join("Hades2.exe").is_file() {
            return p.join("Ship");
        }
        return p;
    }
    if let Some(g) = &cfg.game_dir {
        if g.join("Ship").is_dir() {
            return g.join("Ship");
        }
        return g.clone();
    }
    if let Ok(det) = detect_game_installation(None, None) {
        if let Some(s) = det.ship_dir {
            return s;
        }
    }
    PathBuf::from(r"C:\Program Files (x86)\Steam\steamapps\common\Hades II\Ship")
}

fn build_mod_search_dirs(config_dir: &Path, repo_root: &Path, ship_dir: &Path) -> Vec<PathBuf> {
    let exe_dir = std::env::current_exe()
        .ok()
        .and_then(|p| p.parent().map(Path::to_path_buf));
    default_mod_search_dirs(exe_dir.as_deref(), config_dir, Some(repo_root), ship_dir)
}

#[tauri::command]
fn cmd_detect_env(game_dir: Option<String>) -> Result<GameDetection, String> {
    let (_dir, cfg, _repo) = load_ctx()?;
    let ov = game_dir.filter(|s| !s.trim().is_empty()).map(PathBuf::from);
    detect_game_installation(ov.as_deref(), cfg.game_dir.as_deref()).map_err(map_err)
}

#[tauri::command]
fn cmd_get_config() -> Result<LauncherConfig, String> {
    let (_dir, cfg, _repo) = load_ctx()?;
    Ok(cfg)
}

#[tauri::command]
fn cmd_set_config_key(key: String, value: String) -> Result<LauncherConfig, String> {
    let (config_dir, mut cfg, _repo) = load_ctx()?;
    set_config_key(&mut cfg, &key, &value).map_err(map_err)?;
    save_config(&config_dir, &cfg).map_err(map_err)?;
    Ok(cfg)
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct HostRequest {
    pub mode: String,
    pub with_client: bool,
    pub with_ai: bool,
    pub ai_preset: Option<String>,
    pub ai_high_graphics: bool,
    pub ai_audio: bool,
    pub port: Option<u16>,
    pub web_port: Option<u16>,
    pub lobby_id: Option<String>,
    pub host_steam_id: Option<String>,
    pub join_code: Option<String>,
    pub ship_dir: Option<String>,
    pub dry_run: bool,
}

#[tauri::command]
fn cmd_plan_host(req: HostRequest) -> Result<LaunchPlan, String> {
    let (config_dir, cfg, _repo) = load_ctx()?;
    let mode = ConnectionMode::parse_str(&req.mode).map_err(map_err)?;
    let opts = HostOptions {
        mode,
        ship_dir: resolve_ship_dir(&cfg, req.ship_dir),
        work_dir: config_dir.join("runtime"),
        player_port: req.port.unwrap_or(cfg.room.player_port),
        web_bind: cfg.room.web_bind.clone(),
        web_port: req.web_port.unwrap_or(cfg.room.web_port),
        max_players: cfg.room.max_players,
        with_client: req.with_client,
        with_ai_client: req.with_ai,
        ai_preset_id: req.ai_preset.unwrap_or_else(|| cfg.agent.default_preset.clone()),
        ai_high_graphics: req.ai_high_graphics,
        ai_audio: req.ai_audio,
        lobby_id: req.lobby_id.filter(|s| !s.trim().is_empty()),
        host_steam_id: req.host_steam_id.filter(|s| !s.trim().is_empty()),
        join_code: req.join_code.filter(|s| !s.trim().is_empty()),
        cloud_gateway_url: cfg.room.cloud_gateway_url.clone(),
        lan_host: cfg.room.lan_host.clone(),
        dry_run: req.dry_run,
    };
    plan_host(&opts).map_err(map_err)
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct JoinRequest {
    pub uri: Option<String>,
    pub mode: Option<String>,
    pub lobby_id: Option<String>,
    pub host_steam_id: Option<String>,
    pub join_code: Option<String>,
    pub host: Option<String>,
    pub port: Option<u16>,
    pub dry_run: bool,
}

#[tauri::command]
fn cmd_plan_join(req: JoinRequest) -> Result<LaunchPlan, String> {
    let (config_dir, cfg, _repo) = load_ctx()?;
    let parsed = match req.uri.as_deref().filter(|s| !s.trim().is_empty()) {
        Some(u) => Some(parse_join_uri(u).map_err(map_err)?),
        None => None,
    };
    let mode = if let Some(m) = req.mode.as_deref().filter(|s| !s.trim().is_empty()) {
        ConnectionMode::parse_str(m).map_err(map_err)?
    } else if let Some(p) = &parsed {
        p.mode
    } else {
        cfg.room.default_mode
    };
    let opts = JoinOptions {
        mode,
        ship_dir: resolve_ship_dir(&cfg, None),
        work_dir: config_dir.join("runtime"),
        lobby_id: req
            .lobby_id
            .filter(|s| !s.trim().is_empty())
            .or_else(|| parsed.as_ref().and_then(|p| p.lobby_id.clone())),
        host_steam_id: req
            .host_steam_id
            .filter(|s| !s.trim().is_empty())
            .or_else(|| parsed.as_ref().and_then(|p| p.host_steam_id.clone())),
        join_code: req
            .join_code
            .filter(|s| !s.trim().is_empty())
            .or_else(|| parsed.as_ref().and_then(|p| p.join_code.clone())),
        gateway_url: parsed
            .as_ref()
            .and_then(|p| p.gateway_url.clone())
            .or_else(|| Some(cfg.room.cloud_gateway_url.clone())),
        host: req
            .host
            .filter(|s| !s.trim().is_empty())
            .or_else(|| parsed.as_ref().and_then(|p| p.host.clone())),
        port: req
            .port
            .or_else(|| parsed.as_ref().and_then(|p| p.port))
            .unwrap_or(cfg.room.player_port),
        dry_run: req.dry_run,
    };
    plan_join(&opts).map_err(map_err)
}

#[tauri::command]
fn cmd_check_launch_readiness(ship_dir: Option<String>) -> Result<LaunchReadinessReport, String> {
    let (config_dir, cfg, repo_root) = load_ctx()?;
    let resolved_ship = resolve_ship_dir(&cfg, ship_dir);
    let work_dir = config_dir.join("runtime");
    let search_dirs = build_mod_search_dirs(&config_dir, &repo_root, &resolved_ship);
    check_launch_readiness(&resolved_ship, &work_dir, &search_dirs).map_err(map_err)
}

#[tauri::command]
fn cmd_launch_host(
    state: tauri::State<'_, SessionState>,
    req: HostRequest,
) -> Result<SessionStatusReport, String> {
    let mut guard = state.0.lock().map_err(|_| "session lock poisoned".to_string())?;
    if let Some(existing) = guard.as_mut() {
        let prev = existing.poll_status();
        if prev.active {
            return Err(map_err(H2tError::validation(
                "session_already_running",
                format!(
                    "a game session is already running ({} active process(es)); stop it before starting a new room",
                    prev.running_count
                ),
            )));
        }
    }

    let (config_dir, cfg, repo_root) = load_ctx()?;
    let mode = ConnectionMode::parse_str(&req.mode).map_err(map_err)?;
    let ship_dir = resolve_ship_dir(&cfg, req.ship_dir);
    let work_dir = config_dir.join("runtime");
    let player_port = req.port.unwrap_or(cfg.room.player_port);
    let web_port = req.web_port.unwrap_or(cfg.room.web_port);

    let search_dirs = build_mod_search_dirs(&config_dir, &repo_root, &ship_dir);
    let readiness = check_launch_readiness(&ship_dir, &work_dir, &search_dirs).map_err(map_err)?;

    let host_steam_id = req.host_steam_id.filter(|s| !s.trim().is_empty());
    let opts = HostOptions {
        mode,
        ship_dir: ship_dir.clone(),
        work_dir: work_dir.clone(),
        player_port,
        web_bind: cfg.room.web_bind.clone(),
        web_port,
        max_players: cfg.room.max_players,
        with_client: req.with_client,
        with_ai_client: req.with_ai,
        ai_preset_id: req
            .ai_preset
            .unwrap_or_else(|| cfg.agent.default_preset.clone()),
        ai_high_graphics: req.ai_high_graphics,
        ai_audio: req.ai_audio,
        lobby_id: req.lobby_id.filter(|s| !s.trim().is_empty()),
        host_steam_id: host_steam_id.clone(),
        join_code: req.join_code.filter(|s| !s.trim().is_empty()),
        cloud_gateway_url: cfg.room.cloud_gateway_url.clone(),
        lan_host: cfg.room.lan_host.clone(),
        dry_run: false,
    };
    let plan = plan_host(&opts).map_err(map_err)?;
    let bind_addr = if mode == ConnectionMode::Lan {
        "0.0.0.0"
    } else {
        "127.0.0.1"
    };
    let (assembled, _prepared) = assemble_launch_plan(
        &plan,
        &readiness,
        &cfg.player_name,
        player_port,
        bind_addr,
        "127.0.0.1",
        &cfg.room.web_bind,
        web_port,
        cfg.room.max_players,
        host_steam_id.as_deref(),
    )
    .map_err(map_err)?;

    let mut session = spawn_launch_plan(&assembled, &work_dir.join("logs")).map_err(map_err)?;
    let report = session.poll_status();
    *guard = Some(session);
    Ok(report)
}

#[tauri::command]
fn cmd_launch_join(
    state: tauri::State<'_, SessionState>,
    req: JoinRequest,
) -> Result<SessionStatusReport, String> {
    let mut guard = state.0.lock().map_err(|_| "session lock poisoned".to_string())?;
    if let Some(existing) = guard.as_mut() {
        let prev = existing.poll_status();
        if prev.active {
            return Err(map_err(H2tError::validation(
                "session_already_running",
                format!(
                    "a game session is already running ({} active process(es)); stop it before joining a room",
                    prev.running_count
                ),
            )));
        }
    }

    let (config_dir, cfg, repo_root) = load_ctx()?;
    let parsed = match req.uri.as_deref().filter(|s| !s.trim().is_empty()) {
        Some(u) => Some(parse_join_uri(u).map_err(map_err)?),
        None => None,
    };
    let mode = if let Some(m) = req.mode.as_deref().filter(|s| !s.trim().is_empty()) {
        ConnectionMode::parse_str(m).map_err(map_err)?
    } else if let Some(p) = &parsed {
        p.mode
    } else {
        cfg.room.default_mode
    };
    let ship_dir = resolve_ship_dir(&cfg, None);
    let work_dir = config_dir.join("runtime");
    let search_dirs = build_mod_search_dirs(&config_dir, &repo_root, &ship_dir);
    let readiness = check_launch_readiness(&ship_dir, &work_dir, &search_dirs).map_err(map_err)?;

    let host_steam_id = req
        .host_steam_id
        .filter(|s| !s.trim().is_empty())
        .or_else(|| parsed.as_ref().and_then(|p| p.host_steam_id.clone()));
    let host = req
        .host
        .filter(|s| !s.trim().is_empty())
        .or_else(|| parsed.as_ref().and_then(|p| p.host.clone()));
    let port = req
        .port
        .or_else(|| parsed.as_ref().and_then(|p| p.port))
        .unwrap_or(cfg.room.player_port);

    let opts = JoinOptions {
        mode,
        ship_dir: ship_dir.clone(),
        work_dir: work_dir.clone(),
        lobby_id: req
            .lobby_id
            .filter(|s| !s.trim().is_empty())
            .or_else(|| parsed.as_ref().and_then(|p| p.lobby_id.clone())),
        host_steam_id: host_steam_id.clone(),
        join_code: req
            .join_code
            .filter(|s| !s.trim().is_empty())
            .or_else(|| parsed.as_ref().and_then(|p| p.join_code.clone())),
        gateway_url: parsed
            .as_ref()
            .and_then(|p| p.gateway_url.clone())
            .or_else(|| Some(cfg.room.cloud_gateway_url.clone())),
        host: host.clone(),
        port,
        dry_run: false,
    };
    let plan = plan_join(&opts).map_err(map_err)?;
    let server_addr = host.as_deref().unwrap_or("127.0.0.1");
    let (assembled, _prepared) = assemble_launch_plan(
        &plan,
        &readiness,
        &cfg.player_name,
        port,
        "127.0.0.1",
        server_addr,
        &cfg.room.web_bind,
        cfg.room.web_port,
        cfg.room.max_players,
        host_steam_id.as_deref(),
    )
    .map_err(map_err)?;

    let mut session = spawn_launch_plan(&assembled, &work_dir.join("logs")).map_err(map_err)?;
    let report = session.poll_status();
    *guard = Some(session);
    Ok(report)
}

#[tauri::command]
fn cmd_session_status(
    state: tauri::State<'_, SessionState>,
) -> Result<SessionStatusReport, String> {
    let mut guard = state.0.lock().map_err(|_| "session lock poisoned".to_string())?;
    match guard.as_mut() {
        Some(session) => Ok(session.poll_status()),
        None => Ok(SessionStatusReport::idle()),
    }
}

#[tauri::command]
fn cmd_stop_session(
    state: tauri::State<'_, SessionState>,
) -> Result<SessionStatusReport, String> {
    let mut guard = state.0.lock().map_err(|_| "session lock poisoned".to_string())?;
    match guard.as_mut() {
        Some(session) => {
            let report = session.stop_all();
            Ok(report)
        }
        None => Ok(SessionStatusReport::idle()),
    }
}

#[tauri::command]
fn cmd_install_mod_from_release(
    target_version: Option<String>,
    yes: bool,
) -> Result<ModInstallResult, String> {
    let (config_dir, cfg, _repo) = load_ctx()?;
    let opts = ModInstallOptions {
        target_version: target_version.filter(|s| !s.trim().is_empty()),
        include_prerelease: cfg.update.include_prerelease,
        yes,
        mod_cache_dir: config_dir.join(MOD_CACHE_SUBDIR),
        expected_sha256: None,
        api_url_override: None,
    };
    install_mod_from_release_live(&opts).map_err(map_err)
}

#[tauri::command]
fn cmd_build_invite(
    mode: String,
    lobby_id: Option<String>,
    host_steam_id: Option<String>,
    join_code: Option<String>,
    host: Option<String>,
    port: Option<u16>,
) -> Result<InviteBundle, String> {
    let (_dir, cfg, _repo) = load_ctx()?;
    let m = ConnectionMode::parse_str(&mode).map_err(map_err)?;
    build_invite_bundle(
        m,
        lobby_id.as_deref().filter(|s| !s.trim().is_empty()),
        host_steam_id.as_deref().filter(|s| !s.trim().is_empty()),
        join_code.as_deref().filter(|s| !s.trim().is_empty()),
        Some(&cfg.room.cloud_gateway_url),
        host.as_deref().unwrap_or(&cfg.room.lan_host),
        port.unwrap_or(cfg.room.player_port),
        &cfg.room.web_bind,
        cfg.room.web_port,
    )
    .map_err(map_err)
}

#[tauri::command]
fn cmd_parse_uri(uri: String) -> Result<ParsedJoinUri, String> {
    parse_join_uri(&uri).map_err(map_err)
}

#[tauri::command]
fn cmd_list_presets() -> Result<Vec<AgentPreset>, String> {
    let (_dir, cfg, _repo) = load_ctx()?;
    Ok(agent::list_presets(&cfg.custom_presets))
}

#[tauri::command]
fn cmd_show_preset(id: String) -> Result<AgentPreset, String> {
    let (_dir, cfg, _repo) = load_ctx()?;
    agent::find_preset(&id, &cfg.custom_presets).map_err(map_err)
}

#[tauri::command]
fn cmd_agent_launch_plan(
    preset_id: String,
    voice_pack_id: Option<String>,
    costume: Option<String>,
    tint: Option<String>,
    ai_high_graphics: bool,
    ai_audio: bool,
) -> Result<AgentLaunchPlan, String> {
    let (config_dir, cfg, repo_root) = load_ctx()?;
    let preset = agent::find_preset(&preset_id, &cfg.custom_presets).map_err(map_err)?;
    let voice_id = voice_pack_id
        .filter(|s| !s.trim().is_empty())
        .unwrap_or_else(|| preset.default_voice_pack.clone());
    let costume_id = costume
        .filter(|s| !s.trim().is_empty())
        .unwrap_or_else(|| preset.default_costume.clone());
    let tint_val = tint
        .filter(|s| !s.trim().is_empty())
        .unwrap_or_else(|| preset.default_tint.clone());
    build_agent_launch_plan(
        &preset,
        &resolve_ship_dir(&cfg, None),
        &repo_root,
        &config_dir.join("runtime"),
        &voice_id,
        &costume_id,
        &tint_val,
        cfg.memory.workspace_dir.as_ref(),
        "127.0.0.1",
        cfg.room.player_port,
        ai_high_graphics,
        ai_audio,
    )
    .map_err(map_err)
}

#[tauri::command]
fn cmd_list_appearance() -> Result<AppearanceCatalog, String> {
    Ok(appearance::full_catalog())
}

#[tauri::command]
fn cmd_set_appearance(
    costume: Option<String>,
    tint: Option<String>,
    seat_ring: Option<bool>,
    seat: Option<u8>,
) -> Result<AppearanceConfig, String> {
    let (config_dir, mut cfg, _repo) = load_ctx()?;
    if let Some(c) = costume.as_deref() {
        appearance::validate_costume_id(c).map_err(map_err)?;
    }
    if let Some(t) = tint.as_deref() {
        appearance::parse_color(t).map_err(map_err)?;
    }
    if let Some(sr) = seat_ring {
        cfg.appearance.seat_ring = sr;
    }
    if let Some(s) = seat {
        if s == 0 {
            return Err(map_err(H2tError::validation_field(
                "invalid_seat",
                "seat",
                "seat must be >= 1",
            )));
        }
        let ov = cfg
            .appearance
            .seat_overrides
            .entry(s)
            .or_insert(SeatAppearanceOverride {
                costume: None,
                tint: None,
            });
        if let Some(c) = costume {
            ov.costume = Some(c);
        }
        if let Some(t) = tint {
            ov.tint = Some(t);
        }
    } else {
        if let Some(c) = costume {
            cfg.appearance.costume = c;
        }
        if let Some(t) = tint {
            cfg.appearance.tint = t;
        }
    }
    save_config(&config_dir, &cfg).map_err(map_err)?;
    Ok(cfg.appearance)
}

#[tauri::command]
fn cmd_list_voices() -> Result<Vec<VoicePack>, String> {
    let (config_dir, cfg, _repo) = load_ctx()?;
    let mut dirs = vec![config_dir.join("voice_packs")];
    dirs.extend(cfg.voice.extra_pack_dirs.clone());
    Ok(voice::list_voice_packs(&dirs))
}

#[tauri::command]
fn cmd_validate_voice_json(json_text: String) -> Result<VoicePack, String> {
    voice::parse_and_validate_pack_bytes(json_text.as_bytes(), "launcher-ui").map_err(map_err)
}

#[tauri::command]
fn cmd_equip_voice(
    pack_id: String,
    playback_mode: Option<String>,
) -> Result<LauncherConfig, String> {
    let (config_dir, mut cfg, _repo) = load_ctx()?;
    voice::validate_pack_id(&pack_id).map_err(map_err)?;
    cfg.voice.equipped_pack_id = pack_id;
    if let Some(pm) = playback_mode {
        cfg.voice.playback_mode = PlaybackMode::parse_str(&pm).map_err(map_err)?;
    }
    save_config(&config_dir, &cfg).map_err(map_err)?;
    Ok(cfg)
}

#[tauri::command]
fn cmd_memory_status_plan(
    workspace_dir: Option<String>,
    dry_run: bool,
) -> Result<BridgeCommandPlan, String> {
    let (config_dir, cfg, repo_root) = load_ctx()?;
    let ws = workspace_dir
        .filter(|s| !s.trim().is_empty())
        .map(PathBuf::from)
        .or(cfg.memory.workspace_dir)
        .unwrap_or_else(|| config_dir.join("memory"));
    bridge::memory_status(&repo_root, &ws, dry_run).map_err(map_err)
}

#[tauri::command]
fn cmd_memory_push_pr_plan(
    workspace_dir: Option<String>,
    branch: Option<String>,
    dry_run: bool,
) -> Result<BridgeCommandPlan, String> {
    let (config_dir, cfg, repo_root) = load_ctx()?;
    let ws = workspace_dir
        .filter(|s| !s.trim().is_empty())
        .map(PathBuf::from)
        .or(cfg.memory.workspace_dir)
        .unwrap_or_else(|| config_dir.join("memory"));
    bridge::memory_push_pr(
        &repo_root,
        &ws,
        branch.as_deref().filter(|s| !s.trim().is_empty()),
        &cfg.memory.base_branch,
        None,
        false,
        dry_run,
    )
    .map_err(map_err)
}

#[tauri::command]
fn cmd_debug_report_plan(
    profile: String,
    report_text: Option<String>,
    dry_run: bool,
) -> Result<BridgeCommandPlan, String> {
    let (_dir, cfg, repo_root) = load_ctx()?;
    let opts = DebugReportOptions {
        profile,
        report_text,
        mode: None,
        upload: None,
        upstream_repo: cfg.debug.upstream_repo,
        fork_owner: cfg.debug.fork_owner,
        dry_run,
    };
    bridge::debug_report(&repo_root, &opts).map_err(map_err)
}

#[tauri::command]
fn cmd_check_agent_runtime() -> Result<RuntimeCheckReport, String> {
    Ok(check_runtimes(None))
}

#[tauri::command]
fn cmd_install_agent_runtime(
    runtime: String,
    yes: bool,
    dry_run: bool,
) -> Result<RuntimeInstallResult, String> {
    let (config_dir, _cfg, _repo) = load_ctx()?;
    let opts = RuntimeInstallOptions {
        runtime,
        yes,
        dry_run,
        dest_dir: config_dir.join("downloads"),
        expected_sha256: None,
        download_url_override: None,
    };
    install_runtime_live(&opts).map_err(map_err)
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct LauncherInfo {
    pub version: String,
    pub platform: String,
}

#[tauri::command]
fn cmd_get_launcher_info() -> Result<LauncherInfo, String> {
    Ok(LauncherInfo {
        version: h2t_core::LAUNCHER_VERSION.to_string(),
        platform: h2t_core::env::current_platform().to_string(),
    })
}

#[tauri::command]
fn cmd_list_releases(include_prerelease: Option<bool>) -> Result<ReleaseCatalogReport, String> {
    let (config_dir, cfg, _repo) = load_ctx()?;
    let opts = ReleaseListOptions {
        current_version: h2t_core::LAUNCHER_VERSION.to_string(),
        platform: h2t_core::env::current_platform().to_string(),
        include_prerelease: include_prerelease.unwrap_or(cfg.update.include_prerelease),
        pinned_version: cfg.update.pinned_version.clone(),
        versions_dir: Some(config_dir.join(DEFAULT_VERSIONS_SUBDIR)),
        api_url_override: None,
    };
    list_releases_live(&opts).map_err(map_err)
}

#[tauri::command]
fn cmd_check_update(include_prerelease: Option<bool>) -> Result<UpdateCheckReport, String> {
    let (config_dir, cfg, _repo) = load_ctx()?;
    let opts = UpdateCheckOptions {
        current_version: h2t_core::LAUNCHER_VERSION.to_string(),
        platform: h2t_core::env::current_platform().to_string(),
        include_prerelease: include_prerelease.unwrap_or(cfg.update.include_prerelease),
        pinned_version: cfg.update.pinned_version.clone(),
        versions_dir: Some(config_dir.join(DEFAULT_VERSIONS_SUBDIR)),
        api_url_override: None,
    };
    check_for_update_live(&opts).map_err(map_err)
}

fn persist_pin_after_apply(
    config_dir: &PathBuf,
    cfg: &mut LauncherConfig,
    res: &UpdateApplyResult,
    yes: bool,
    dry_run: bool,
    pin_on_downgrade: Option<bool>,
) -> Result<(), String> {
    if !yes || dry_run || (res.status != "staged" && res.status != "handoff_spawned") {
        return Ok(());
    }
    if res.direction == "downgrade" && pin_on_downgrade != Some(false) {
        cfg.update.pinned_version = res.target_version.clone();
        save_config(config_dir, cfg).map_err(map_err)?;
    } else if res.direction == "upgrade" && cfg.update.pinned_version.is_some() {
        cfg.update.pinned_version = None;
        save_config(config_dir, cfg).map_err(map_err)?;
    }
    Ok(())
}

fn maybe_schedule_exit(app: &tauri::AppHandle, res: &UpdateApplyResult) {
    if res.status == "handoff_spawned" {
        let handle = app.clone();
        std::thread::spawn(move || {
            std::thread::sleep(std::time::Duration::from_millis(350));
            handle.exit(0);
        });
    }
}

#[tauri::command]
#[allow(clippy::too_many_arguments)]
fn cmd_apply_update(
    app: tauri::AppHandle,
    yes: bool,
    dry_run: bool,
    include_prerelease: Option<bool>,
    launch_handoff: Option<bool>,
    target_version: Option<String>,
    pin_on_downgrade: Option<bool>,
    force: Option<bool>,
) -> Result<UpdateApplyResult, String> {
    let (config_dir, mut cfg, _repo) = load_ctx()?;
    let install_dir = std::env::current_exe()
        .ok()
        .and_then(|p| p.parent().map(|parent| parent.to_path_buf()))
        .unwrap_or_else(|| config_dir.join("bin"));
    let do_handoff = launch_handoff.unwrap_or(true) && yes && !dry_run;
    let opts = UpdateApplyOptions {
        current_version: h2t_core::LAUNCHER_VERSION.to_string(),
        platform: h2t_core::env::current_platform().to_string(),
        include_prerelease: include_prerelease.unwrap_or(cfg.update.include_prerelease),
        yes,
        dry_run,
        force: force.unwrap_or(false),
        staging_dir: config_dir.join("updates"),
        install_dir,
        launch_handoff: do_handoff,
        relaunch: true,
        wait_pid: if do_handoff {
            Some(std::process::id())
        } else {
            None
        },
        expected_sha256: None,
        api_url_override: None,
        target_version: target_version.filter(|s| !s.trim().is_empty()),
        versions_dir: Some(config_dir.join(DEFAULT_VERSIONS_SUBDIR)),
        max_cached_versions: cfg.update.max_cached_versions,
        prefer_local_cache: true,
        pinned_version: cfg.update.pinned_version.clone(),
    };
    let res = apply_update_live(&opts).map_err(map_err)?;
    persist_pin_after_apply(&config_dir, &mut cfg, &res, yes, dry_run, pin_on_downgrade)?;
    maybe_schedule_exit(&app, &res);
    Ok(res)
}

#[tauri::command]
fn cmd_rollback_update(
    app: tauri::AppHandle,
    yes: bool,
    dry_run: bool,
    launch_handoff: Option<bool>,
    pin_on_downgrade: Option<bool>,
) -> Result<UpdateApplyResult, String> {
    let (config_dir, mut cfg, _repo) = load_ctx()?;
    let versions_dir = config_dir.join(DEFAULT_VERSIONS_SUBDIR);
    let list_opts = ReleaseListOptions {
        current_version: h2t_core::LAUNCHER_VERSION.to_string(),
        platform: h2t_core::env::current_platform().to_string(),
        include_prerelease: cfg.update.include_prerelease,
        pinned_version: cfg.update.pinned_version.clone(),
        versions_dir: Some(versions_dir.clone()),
        api_url_override: None,
    };
    let target = resolve_rollback_target_live(&list_opts).map_err(map_err)?;
    let install_dir = std::env::current_exe()
        .ok()
        .and_then(|p| p.parent().map(|parent| parent.to_path_buf()))
        .unwrap_or_else(|| config_dir.join("bin"));
    let do_handoff = launch_handoff.unwrap_or(true) && yes && !dry_run;
    let opts = UpdateApplyOptions {
        current_version: h2t_core::LAUNCHER_VERSION.to_string(),
        platform: h2t_core::env::current_platform().to_string(),
        include_prerelease: cfg.update.include_prerelease,
        yes,
        dry_run,
        force: false,
        staging_dir: config_dir.join("updates"),
        install_dir,
        launch_handoff: do_handoff,
        relaunch: true,
        wait_pid: if do_handoff {
            Some(std::process::id())
        } else {
            None
        },
        expected_sha256: None,
        api_url_override: None,
        target_version: Some(target.version),
        versions_dir: Some(versions_dir),
        max_cached_versions: cfg.update.max_cached_versions,
        prefer_local_cache: true,
        pinned_version: cfg.update.pinned_version.clone(),
    };
    let res = apply_update_live(&opts).map_err(map_err)?;
    persist_pin_after_apply(&config_dir, &mut cfg, &res, yes, dry_run, pin_on_downgrade)?;
    maybe_schedule_exit(&app, &res);
    Ok(res)
}

#[tauri::command]
fn cmd_set_pinned_version(version: Option<String>) -> Result<LauncherConfig, String> {
    let (config_dir, mut cfg, _repo) = load_ctx()?;
    match version.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
        Some(v) => set_config_key(&mut cfg, "update.pinned_version", v).map_err(map_err)?,
        None => cfg.update.pinned_version = None,
    }
    save_config(&config_dir, &cfg).map_err(map_err)?;
    Ok(cfg)
}

#[cfg_attr(mobile, tauri::mobile_entry_point)]
pub fn run() {
    let app = tauri::Builder::default()
        .manage(SessionState(Mutex::new(None)))
        .invoke_handler(tauri::generate_handler![
            cmd_detect_env,
            cmd_get_config,
            cmd_set_config_key,
            cmd_check_launch_readiness,
            cmd_plan_host,
            cmd_launch_host,
            cmd_plan_join,
            cmd_launch_join,
            cmd_session_status,
            cmd_stop_session,
            cmd_install_mod_from_release,
            cmd_build_invite,
            cmd_parse_uri,
            cmd_list_presets,
            cmd_show_preset,
            cmd_agent_launch_plan,
            cmd_list_appearance,
            cmd_set_appearance,
            cmd_list_voices,
            cmd_validate_voice_json,
            cmd_equip_voice,
            cmd_memory_status_plan,
            cmd_memory_push_pr_plan,
            cmd_debug_report_plan,
            cmd_check_agent_runtime,
            cmd_install_agent_runtime,
            cmd_get_launcher_info,
            cmd_list_releases,
            cmd_check_update,
            cmd_apply_update,
            cmd_rollback_update,
            cmd_set_pinned_version,
        ])
        .build(tauri::generate_context!())
        .expect("error while building Hades2Together Tauri 2 launcher");

    app.run(|app_handle, event| {
        if let tauri::RunEvent::Exit = event {
            if let Some(state) = app_handle.try_state::<SessionState>() {
                if let Ok(mut guard) = state.0.lock() {
                    if let Some(session) = guard.as_mut() {
                        let _ = session.stop_all();
                    }
                }
            }
        }
    });
}
