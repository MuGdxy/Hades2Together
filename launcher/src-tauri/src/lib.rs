//! Thin Tauri 2 desktop MVP presenter for Hades2Together (D116).
//!
//! Zero duplicated business logic: every `#[tauri::command]` delegates directly to `h2t_core`.

use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use serde::{Deserialize, Serialize};
use tauri::Manager;

use h2t_core::agent::{self, AgentPreset};
use h2t_core::appearance::{self, AppearanceCatalog, AppearanceConfig, SeatAppearanceOverride};
use h2t_core::bridge::{self, BridgeCommandPlan, DebugReportOptions};
use h2t_core::config::{
    load_config, normalize_game_language, resolve_config_dir, save_config, set_config_key,
    validate_game_language, LauncherConfig,
};
use h2t_core::env::{detect_game_installation, GameDetection};
use h2t_core::error::H2tError;
use h2t_core::lobby::{
    GameJoinTarget, LobbyRoomClient, LobbyRoomServer, RoomCreateOptions, RoomSnapshot,
    DEFAULT_ROOM_PORT, DEFAULT_STALE_MEMBER_MS,
};
use h2t_core::obs::{
    detect_obs, install_obs_sync, ObsRecorder, ObsStatusReport, OBS_DOWNLOAD_PAGE_URL,
};
use h2t_core::ring_log::{
    append_launcher_log, read_launcher_logs, LauncherLogEntry, LauncherLogInput,
};
use h2t_core::room::{
    assemble_launch_plan, build_agent_launch_plan, build_invite_bundle, check_launch_readiness,
    default_mod_search_dirs, fetch_authority_save_progress, maybe_build_room_agent_runner_spec,
    maybe_build_room_voice_companion_spec, parse_join_uri, plan_host, plan_join,
    plan_lobby_client_processes,
    poll_authority_lobby_status, send_authority_steam_action, spawn_launch_plan, AgentLaunchPlan,
    ConnectionMode, HostOptions, InviteBundle, JoinOptions, LaunchPlan, LaunchReadinessReport,
    LobbyLiveStatus, LobbyMemberInfo, ParsedJoinUri, PreparedInstance, RunningSession,
    SessionStatusReport, MOD_CACHE_SUBDIR,
};
use h2t_core::runtime::{
    check_runtimes, install_runtime_live, RuntimeCheckReport, RuntimeInstallOptions,
    RuntimeInstallResult,
};
use h2t_core::save::{
    create_room_save, delete_room_save, inspect_save_boot_map, list_room_saves, resolve_room_save,
    room_save_dir, touch_room_save_metadata, RoomSaveInfo,
};
use h2t_core::steam::{
    find_steam_api_dll, LauncherSteamSession, SteamFriendInfo, SteamSessionSnapshot,
    LOBBY_KEY_AI_NAME, LOBBY_KEY_MAX_PLAYERS, LOBBY_KEY_PHASE, LOBBY_KEY_ROOM_ID,
    LOBBY_KEY_ROOM_URI, LOBBY_KEY_SAVE_ID, LOBBY_KEY_SAVE_NAME, LOBBY_KEY_STATE, LOBBY_KEY_VPORT,
};
use h2t_core::update::{
    apply_update_live, check_for_update_live, install_mod_from_release_live, list_releases_live,
    resolve_rollback_target_live, ModInstallOptions, ModInstallResult, ReleaseCatalogReport,
    ReleaseListOptions, UpdateApplyOptions, UpdateApplyResult, UpdateCheckOptions,
    UpdateCheckReport, DEFAULT_VERSIONS_SUBDIR,
};
use h2t_core::voice::{self, PlaybackMode, VoicePack};
use h2t_core::voice_models::{
    download_voice_model_sync, probe_voice_models, VoiceModelKind, VoiceModelStatus,
    VoiceModelsReport,
};

#[derive(Debug, Clone)]
struct ActiveLobbyMeta {
    mode: ConnectionMode,
    player_port: u16,
    web_bind: String,
    web_port: u16,
    max_players: u8,
    lan_host: String,
    cloud_gateway_url: String,
    join_code: Option<String>,
    ship_dir: PathBuf,
    work_dir: PathBuf,
    with_ai: bool,
    ai_preset: String,
    ai_name: Option<String>,
    ai_high_graphics: bool,
    ai_audio: bool,
    save_id: Option<String>,
    save_name: Option<String>,
    h2t_save_dir: Option<PathBuf>,
    boot_map: Option<String>,
    language: Option<String>,
}

fn resolve_player_display_name(cfg: &LauncherConfig, steam_name: Option<&str>) -> String {
    if let Some(s) = steam_name.map(str::trim).filter(|s| !s.is_empty()) {
        return s.to_string();
    }
    cfg.player_name.clone()
}

fn stamp_ai_name_on_plan(
    plan: &mut LaunchPlan,
    ai_display_name: &str,
    preset_id: &str,
    cfg: &LauncherConfig,
) {
    let trimmed = ai_display_name.trim();
    let preset_style = agent::find_preset(preset_id, &cfg.custom_presets)
        .ok()
        .map(|p| p.combat_style);
    for proc_spec in &mut plan.processes {
        if proc_spec.role == "ai_client" {
            if !trimmed.is_empty() {
                proc_spec
                    .env
                    .insert("H2T_AI_NAME".to_string(), trimmed.to_string());
            }
            if let Some(style) = &preset_style {
                proc_spec.env.insert(
                    "H2T_AI_PREFERRED_RANGE".to_string(),
                    style.preferred_range_px.to_string(),
                );
                proc_spec.env.insert(
                    "H2T_AI_PRIMARY_SKILL".to_string(),
                    style.primary_skill.clone(),
                );
            }
        }
    }
}

#[derive(Debug, Default, Clone)]
struct VoiceModelDownloadEntry {
    downloading: bool,
    downloaded_bytes: u64,
    total_bytes: Option<u64>,
    error: Option<String>,
}

#[derive(Debug, Default)]
struct VoiceModelsProgressMap {
    tts: VoiceModelDownloadEntry,
    asr: VoiceModelDownloadEntry,
}

#[derive(Debug, Default, Clone)]
struct ObsInstallState {
    installing: bool,
    progress_pct: Option<u8>,
    status_message: Option<String>,
    error: Option<String>,
}

#[derive(Default)]
struct SessionInner {
    session: Option<RunningSession>,
    lobby_meta: Option<ActiveLobbyMeta>,
    host_room: Option<LobbyRoomServer>,
    guest_room: Option<LobbyRoomClient>,
    guest_last_snapshot: Option<RoomSnapshot>,
    steam_session: Option<LauncherSteamSession>,
    steam_init_error: Option<String>,
    last_save_sync_at: Option<Instant>,
    last_save_sync_sig: Option<(String, Option<String>, Vec<String>)>,
    voice_models_progress: Arc<Mutex<VoiceModelsProgressMap>>,
    obs_recorder: Option<ObsRecorder>,
    obs_install_state: Arc<Mutex<ObsInstallState>>,
}

#[allow(clippy::too_many_arguments)]
fn snapshot_to_lobby_status(
    snap: &RoomSnapshot,
    is_host: bool,
    my_member_id: Option<&str>,
    my_has_game: bool,
    game_client_running: bool,
    steam_snap: Option<&SteamSessionSnapshot>,
    steam_fallback_error: Option<String>,
) -> LobbyLiveStatus {
    let local_steam_id = steam_snap.and_then(|s| s.local_steam_id64.clone());
    let local_steam_name = steam_snap
        .and_then(|s| s.local_name.as_deref())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(ToString::to_string);
    let mut members: Vec<LobbyMemberInfo> = snap
        .members
        .iter()
        .map(|m| LobbyMemberInfo {
            member_id: Some(m.member_id.clone()),
            name: if m.is_owner {
                local_steam_name.clone().unwrap_or_else(|| m.name.clone())
            } else {
                m.name.clone()
            },
            steam_id64: if m.is_owner {
                local_steam_id.clone()
            } else {
                None
            },
            seat: None,
            is_owner: m.is_owner,
            online: m.online,
            kind: m.kind.clone(),
            has_game: Some(m.has_game),
            ready: Some(m.ready),
        })
        .collect();

    if let Some(ss) = steam_snap {
        for sm in &ss.members {
            if sm.is_owner {
                continue;
            }
            if let Some(existing) = members.iter_mut().find(|existing| {
                existing.steam_id64.as_deref() == Some(sm.steam_id64.as_str())
                    || existing.name.eq_ignore_ascii_case(&sm.name)
            }) {
                if existing.steam_id64.is_none() {
                    existing.steam_id64 = Some(sm.steam_id64.clone());
                }
                if let Some(r) = sm.ready {
                    existing.ready = Some(r);
                }
                continue;
            }
            members.push(LobbyMemberInfo {
                member_id: Some(format!("steam-{}", sm.steam_id64)),
                name: sm.name.clone(),
                steam_id64: Some(sm.steam_id64.clone()),
                seat: None,
                is_owner: false,
                online: true,
                kind: "steam".to_string(),
                has_game: sm.has_game.or(Some(true)),
                ready: sm.ready,
            });
        }
    }

    let my_ready = my_member_id.and_then(|id| {
        snap.members
            .iter()
            .find(|m| m.member_id == id)
            .map(|m| m.ready)
    });
    let host_name = snap
        .members
        .iter()
        .find(|m| m.is_owner)
        .map(|m| m.name.clone());
    let game_join_uri = snap.game_join.as_ref().map(|g| g.connect_uri.clone());

    let (steam_available, steam_state, lobby_id, host_steam_id64, steam_uri, steam_err) =
        if let Some(ss) = steam_snap {
            (
                ss.available,
                ss.state.clone(),
                ss.lobby_id.clone(),
                ss.local_steam_id64.clone(),
                ss.steam_invite_uri.clone(),
                ss.error.clone().or(steam_fallback_error),
            )
        } else if snap.mode == ConnectionMode::Steam && is_host {
            (
                false,
                if steam_fallback_error.is_some() {
                    "unavailable".to_string()
                } else {
                    "native_room".to_string()
                },
                None,
                None,
                None,
                steam_fallback_error,
            )
        } else {
            (false, "native_room".to_string(), None, None, None, None)
        };

    let member_count = members.len().max(snap.member_count);
    let invite_uri = steam_uri.or_else(|| Some(snap.invite_uri.clone()));

    LobbyLiveStatus {
        reachable: snap.phase != "closed",
        authority_running: snap.phase != "closed",
        game_client_running,
        mode: snap.mode,
        steam_available,
        steam_state,
        room_id: Some(snap.room_id.clone()),
        room_phase: Some(snap.phase.clone()),
        save_id: snap.save_id.clone(),
        save_name: snap.save_name.clone(),
        is_host,
        my_ready,
        my_has_game: Some(my_has_game),
        game_join_uri,
        lobby_id,
        host_steam_id64,
        host_name,
        invite_uri,
        h2t_uri: Some(snap.invite_uri.clone()),
        member_count,
        max_players: snap.max_players,
        members,
        error: steam_err,
    }
}

fn steam_guest_snapshot_to_lobby_status(
    ss: &SteamSessionSnapshot,
    game_client_running: bool,
) -> LobbyLiveStatus {
    let mut members: Vec<LobbyMemberInfo> = ss
        .members
        .iter()
        .map(|sm| LobbyMemberInfo {
            member_id: Some(format!("steam-{}", sm.steam_id64)),
            name: sm.name.clone(),
            steam_id64: Some(sm.steam_id64.clone()),
            seat: None,
            is_owner: sm.is_owner,
            online: true,
            kind: if sm.is_owner {
                "host".to_string()
            } else {
                "steam".to_string()
            },
            has_game: sm.has_game.or(Some(true)),
            ready: sm.ready,
        })
        .collect();
    if let Some(ai_name) = ss
        .ai_member_name
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        members.push(LobbyMemberInfo {
            member_id: Some("ai-1".to_string()),
            name: ai_name.to_string(),
            steam_id64: None,
            seat: None,
            is_owner: false,
            online: true,
            kind: "ai".to_string(),
            has_game: Some(true),
            ready: Some(true),
        });
    }
    let host_name = ss
        .members
        .iter()
        .find(|m| m.is_owner)
        .map(|m| m.name.clone());
    let room_phase = ss
        .room_phase
        .clone()
        .unwrap_or_else(|| "waiting".to_string());
    let in_lobby = ss.available && (ss.state == "joined" || ss.state == "joining");
    let game_join_uri = if room_phase == "in_game" {
        ss.game_join_uri
            .clone()
            .or_else(|| ss.steam_invite_uri.clone())
    } else {
        None
    };

    LobbyLiveStatus {
        reachable: ss.available && ss.state == "joined",
        authority_running: in_lobby,
        game_client_running,
        mode: ConnectionMode::Steam,
        steam_available: ss.available,
        steam_state: ss.state.clone(),
        room_id: ss.room_id.clone().or_else(|| ss.lobby_id.clone()),
        room_phase: Some(room_phase),
        save_id: ss.save_id.clone(),
        save_name: ss.save_name.clone(),
        is_host: false,
        my_ready: ss.my_ready,
        my_has_game: ss.my_has_game,
        game_join_uri,
        lobby_id: ss.lobby_id.clone(),
        host_steam_id64: ss.host_steam_id64.clone(),
        host_name,
        invite_uri: ss.steam_invite_uri.clone(),
        h2t_uri: ss.h2t_room_uri.clone(),
        member_count: members.len(),
        max_players: ss.max_players.unwrap_or(4),
        members,
        error: ss.error.clone(),
    }
}

fn configure_host_steam_lobby(
    ss: &mut LauncherSteamSession,
    room_uri: &str,
    room_id: &str,
    max_players: u8,
    player_port: u16,
    host_has_game: bool,
    ai_member_name: Option<&str>,
    save_id: Option<&str>,
    save_name: Option<&str>,
) -> Option<String> {
    ss.leave_current_lobby();
    ss.clear_pending_metadata();
    ss.set_metadata(LOBBY_KEY_ROOM_URI, room_uri);
    ss.set_metadata(LOBBY_KEY_ROOM_ID, room_id);
    ss.set_metadata(LOBBY_KEY_MAX_PLAYERS, max_players.to_string());
    ss.set_metadata(LOBBY_KEY_VPORT, player_port.to_string());
    ss.set_metadata(LOBBY_KEY_PHASE, "waiting");
    ss.set_metadata(LOBBY_KEY_STATE, "open");
    if let Some(ai_name) = ai_member_name.map(str::trim).filter(|s| !s.is_empty()) {
        ss.set_metadata(LOBBY_KEY_AI_NAME, ai_name);
    }
    if let Some(sid) = save_id.map(str::trim).filter(|s| !s.is_empty()) {
        ss.set_metadata(LOBBY_KEY_SAVE_ID, sid);
    }
    if let Some(sname) = save_name.map(str::trim).filter(|s| !s.is_empty()) {
        ss.set_metadata(LOBBY_KEY_SAVE_NAME, sname);
    }
    ss.set_member_ready(true);
    ss.set_member_has_game(host_has_game);
    let create_err = ss
        .create_lobby(max_players, "friends_only")
        .err()
        .map(|e| e.to_string());
    let _ = ss.poll();
    create_err
}

fn current_session_report_locked(guard: &mut SessionInner) -> SessionStatusReport {
    let mut report = match guard.session.as_mut() {
        Some(session) => session.poll_status(),
        None => SessionStatusReport::idle(),
    };
    if let Some(room) = guard.host_room.as_ref() {
        let snap = room.snapshot();
        report.active = true;
        report.action = "host".to_string();
        report.mode = Some(snap.mode);
    } else if let Some(guest) = guard.guest_room.as_ref() {
        let mode = guard
            .guest_last_snapshot
            .as_ref()
            .map(|s| s.mode)
            .unwrap_or(ConnectionMode::Lan);
        let _ = guest.room_id();
        report.active = true;
        report.action = "room_guest".to_string();
        report.mode = Some(mode);
    } else if guard
        .steam_session
        .as_ref()
        .map(|ss| ss.is_in_lobby() && !ss.is_host())
        .unwrap_or(false)
    {
        report.active = true;
        report.action = "room_guest".to_string();
        report.mode = Some(ConnectionMode::Steam);
    }
    report
}

struct SessionState(Arc<Mutex<SessionInner>>);

async fn run_blocking<T, F>(f: F) -> Result<T, String>
where
    T: Send + 'static,
    F: FnOnce() -> Result<T, String> + Send + 'static,
{
    tauri::async_runtime::spawn_blocking(f)
        .await
        .map_err(|e| format!("background worker failed: {e}"))?
}

fn lobby_base_url(meta: &ActiveLobbyMeta) -> String {
    let bind = if meta.web_bind.trim().is_empty() || meta.web_bind.trim() == "0.0.0.0" {
        "127.0.0.1"
    } else {
        meta.web_bind.trim()
    };
    format!("http://{bind}:{}", meta.web_port)
}

fn enrich_cloud_lobby_invite(status: &mut LobbyLiveStatus, meta: &ActiveLobbyMeta) {
    if meta.mode == ConnectionMode::Cloud && status.reachable {
        if let Some(code) = meta.join_code.as_deref() {
            if let Ok(bundle) = build_invite_bundle(
                ConnectionMode::Cloud,
                None,
                None,
                Some(code),
                Some(&meta.cloud_gateway_url),
                &meta.lan_host,
                meta.player_port,
                &meta.web_bind,
                meta.web_port,
            ) {
                status.invite_uri = Some(bundle.h2t_uri.clone());
                status.h2t_uri = Some(bundle.h2t_uri);
            }
        }
    }
}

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

#[tauri::command]
fn cmd_set_language(language: String) -> Result<LauncherConfig, String> {
    let (config_dir, mut cfg, _repo) = load_ctx()?;
    let normalized = validate_game_language(&language).map_err(map_err)?;
    if cfg.language.as_deref() != Some(normalized.as_str()) {
        cfg.language = Some(normalized);
        save_config(&config_dir, &cfg).map_err(map_err)?;
    }
    Ok(cfg)
}

fn resolve_plan_language(cfg: &LauncherConfig, explicit: Option<&str>) -> Result<String, String> {
    if let Some(raw) = explicit.map(str::trim).filter(|s| !s.is_empty()) {
        return validate_game_language(raw).map_err(map_err);
    }
    if let Some(raw) = cfg.language.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
        return validate_game_language(raw).map_err(map_err);
    }
    Ok(normalize_game_language(None))
}

fn resolve_and_persist_launch_language(
    config_dir: &Path,
    cfg: &mut LauncherConfig,
    explicit: Option<&str>,
) -> Result<String, String> {
    let resolved = resolve_plan_language(cfg, explicit)?;
    if explicit.map(str::trim).is_some_and(|s| !s.is_empty())
        && cfg.language.as_deref() != Some(resolved.as_str())
    {
        cfg.language = Some(resolved.clone());
        save_config(config_dir, cfg).map_err(map_err)?;
    }
    Ok(resolved)
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct HostRequest {
    pub mode: String,
    #[serde(default)]
    pub with_client: bool,
    #[serde(default)]
    pub with_ai: bool,
    pub ai_preset: Option<String>,
    #[serde(default)]
    pub ai_name: Option<String>,
    #[serde(default)]
    pub ai_high_graphics: bool,
    #[serde(default)]
    pub ai_audio: bool,
    pub port: Option<u16>,
    pub web_port: Option<u16>,
    #[serde(default)]
    pub max_players: Option<u8>,
    pub lobby_id: Option<String>,
    pub host_steam_id: Option<String>,
    pub join_code: Option<String>,
    pub ship_dir: Option<String>,
    #[serde(default)]
    pub save_id: Option<String>,
    #[serde(default)]
    pub save_name: Option<String>,
    #[serde(default)]
    pub language: Option<String>,
    #[serde(default)]
    pub dry_run: bool,
}

fn record_gui_log(
    config_dir: Option<&Path>,
    action: &str,
    cli_equiv: String,
    ok: bool,
    summary: String,
    error: Option<&str>,
) {
    let owned_dir;
    let dir = match config_dir {
        Some(d) => d,
        None => match resolve_config_dir(None) {
            Ok(d) => {
                owned_dir = d;
                &owned_dir
            }
            Err(_) => return,
        },
    };
    let _ = append_launcher_log(
        dir,
        LauncherLogInput {
            source: "gui".to_string(),
            action: action.to_string(),
            cli_equiv,
            ok,
            summary,
            error: error.map(ToString::to_string),
        },
    );
}

fn build_obs_status_report(inner: &mut SessionInner, cfg: &LauncherConfig) -> ObsStatusReport {
    let det = detect_obs(&cfg.recording);
    let recording = if inner
        .obs_recorder
        .as_mut()
        .is_some_and(|rec| rec.is_running())
    {
        true
    } else {
        inner.obs_recorder = None;
        false
    };
    let (installing, progress_pct, status_message, error) = inner
        .obs_install_state
        .lock()
        .map(|s| {
            (
                s.installing,
                s.progress_pct,
                s.status_message.clone(),
                s.error.clone(),
            )
        })
        .unwrap_or((false, None, None, None));

    ObsStatusReport {
        installed: det.installed,
        obs_exe: det.obs_exe,
        install_dir: det.install_dir,
        output_dir: h2t_core::obs::detect_obs_output_dir(),
        download_url: OBS_DOWNLOAD_PAGE_URL.to_string(),
        winget_available: det.winget_available,
        auto_record: cfg.recording.auto_record,
        minimize_to_tray: cfg.recording.minimize_to_tray,
        auto_stop_on_exit: cfg.recording.auto_stop_on_exit,
        recording,
        installing,
        progress_pct,
        status_message,
        error,
    }
}

fn maybe_start_obs_recording(inner: &mut SessionInner, cfg: &LauncherConfig, config_dir: &Path) {
    if !cfg.recording.auto_record {
        return;
    }
    if inner
        .obs_recorder
        .as_mut()
        .is_some_and(|rec| rec.is_running())
    {
        return;
    }
    inner.obs_recorder = None;

    let det = detect_obs(&cfg.recording);
    let Some(obs_exe) = det.obs_exe else {
        record_gui_log(
            Some(config_dir),
            "obs_auto_record",
            "obs64.exe --startrecording".to_string(),
            false,
            "OBS auto-record enabled, but OBS Studio was not detected (game launch unaffected)"
                .to_string(),
            Some("obs_not_installed"),
        );
        return;
    };

    match ObsRecorder::start(&obs_exe, &cfg.recording) {
        Ok(rec) => {
            let pid = rec.pid();
            inner.obs_recorder = Some(rec);
            record_gui_log(
                Some(config_dir),
                "obs_auto_record",
                format!("{} --startrecording", obs_exe.display()),
                true,
                format!("Started OBS auto-recording (pid={pid})"),
                None,
            );
        }
        Err(err) => {
            let msg = err.to_string();
            record_gui_log(
                Some(config_dir),
                "obs_auto_record",
                format!("{} --startrecording", obs_exe.display()),
                false,
                "Failed starting OBS auto-recording (game launch unaffected)".to_string(),
                Some(&msg),
            );
        }
    }
}

fn stop_obs_recorder_bg(recorder: Option<ObsRecorder>, config_dir: Option<PathBuf>) {
    let Some(mut rec) = recorder else {
        return;
    };
    std::thread::spawn(move || {
        let pid = rec.pid();
        let stopped = rec.stop_gracefully(Duration::from_secs(10));
        record_gui_log(
            config_dir.as_deref(),
            "obs_stop_recording",
            format!("WM_CLOSE pid={pid}"),
            stopped,
            if stopped {
                format!("Gracefully stopped OBS recording (pid={pid})")
            } else {
                format!("Timed out waiting for OBS (pid={pid}) to exit gracefully; left running to avoid file corruption")
            },
            if stopped {
                None
            } else {
                Some("obs_stop_timeout")
            },
        );
    });
}

fn maybe_stop_obs_recording(inner: &mut SessionInner, cfg: &LauncherConfig, config_dir: &Path) {
    if !cfg.recording.auto_stop_on_exit {
        return;
    }
    if inner.obs_recorder.is_none() {
        return;
    }
    stop_obs_recorder_bg(inner.obs_recorder.take(), Some(config_dir.to_path_buf()));
}

#[allow(clippy::too_many_arguments)]
fn maybe_append_room_agent_runner(
    assembled: &mut LaunchPlan,
    prepared: &[PreparedInstance],
    with_ai: bool,
    ai_preset_id: &str,
    ai_name: Option<&str>,
    cfg: &LauncherConfig,
    repo_root: &Path,
    work_dir: &Path,
    web_bind: &str,
    web_port: u16,
) -> String {
    if !with_ai {
        return "ai_disabled".to_string();
    }
    let Ok(preset) = agent::find_preset(ai_preset_id, &cfg.custom_presets) else {
        return format!("fallback_builtin_lua: preset {ai_preset_id:?} not found");
    };
    let bridge_dir = prepared
        .iter()
        .find(|p| p.role_dir_name == "ai-guest")
        .and_then(|p| p.agent_bridge_dir.clone())
        .unwrap_or_else(|| work_dir.join("instances").join("ai-guest").join("AgentBridge"));
    let exe_dir = std::env::current_exe()
        .ok()
        .and_then(|p| p.parent().map(Path::to_path_buf));
    let ai_display = ai_name
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| preset.default_character_name(cfg.language.as_deref()));
    match maybe_build_room_agent_runner_spec(
        true,
        &preset,
        ai_display,
        &cfg.voice.equipped_pack_id,
        &bridge_dir,
        Some(repo_root),
        exe_dir.as_deref(),
        Some(web_bind),
        Some(web_port),
        cfg.memory.workspace_dir.as_deref(),
    ) {
        Ok((Some(spec), status)) => {
            if let Some(ai_idx) = assembled.processes.iter().position(|p| p.role == "ai_client") {
                assembled.processes.insert(ai_idx + 1, spec);
            } else {
                assembled.processes.push(spec);
            }
            status
        }
        Ok((None, reason)) => reason,
        Err(err) => format!("fallback_builtin_lua: {err}"),
    }
}

#[allow(clippy::too_many_arguments)]
fn maybe_append_room_voice_companion(
    assembled: &mut LaunchPlan,
    with_client: bool,
    with_ai: bool,
    player_name: &str,
    cfg: &LauncherConfig,
    repo_root: &Path,
    web_bind: &str,
    web_port: u16,
) -> String {
    if !with_client || with_ai {
        return if with_ai {
            "handled_by_agent_runner".to_string()
        } else {
            "no_local_client".to_string()
        };
    }
    let exe_dir = std::env::current_exe()
        .ok()
        .and_then(|p| p.parent().map(Path::to_path_buf));
    match maybe_build_room_voice_companion_spec(
        with_client,
        with_ai,
        player_name,
        &cfg.voice.equipped_pack_id,
        cfg.voice.playback_mode,
        Some(repo_root),
        exe_dir.as_deref(),
        Some(web_bind),
        Some(web_port),
    ) {
        Ok((Some(spec), status)) => {
            assembled.processes.push(spec);
            status
        }
        Ok((None, reason)) => reason,
        Err(err) => format!("skipped: {err}"),
    }
}

fn format_host_cli_equiv(
    mode: &str,
    save_id: Option<&str>,
    with_client: bool,
    with_ai: bool,
    language: Option<&str>,
    launch: bool,
) -> String {
    let mut parts = vec!["h2t room host".to_string(), "--mode".to_string(), mode.to_string()];
    if let Some(sid) = save_id.filter(|s| !s.trim().is_empty()) {
        parts.push("--save-id".to_string());
        parts.push(sid.to_string());
    }
    if with_client {
        parts.push("--with-client".to_string());
    }
    if with_ai {
        parts.push("--with-ai".to_string());
    }
    if let Some(lang) = language.map(str::trim).filter(|s| !s.is_empty()) {
        parts.push("--lang".to_string());
        parts.push(lang.to_string());
    }
    if launch {
        parts.push("--launch".to_string());
    }
    parts.join(" ")
}

#[tauri::command]
fn cmd_list_room_saves() -> Result<Vec<RoomSaveInfo>, String> {
    let (config_dir, _cfg, _repo) = load_ctx()?;
    list_room_saves(&config_dir).map_err(map_err)
}

#[tauri::command]
fn cmd_create_room_save(name: String) -> Result<RoomSaveInfo, String> {
    let (config_dir, _cfg, _repo) = load_ctx()?;
    let cli_equiv = format!("h2t save create {:?}", name.trim());
    match create_room_save(&config_dir, &name) {
        Ok(info) => {
            record_gui_log(
                Some(&config_dir),
                "create_room_save",
                cli_equiv,
                true,
                format!("Created room save {} ({})", info.id, info.name),
                None,
            );
            Ok(info)
        }
        Err(err) => {
            let msg = map_err(err);
            record_gui_log(
                Some(&config_dir),
                "create_room_save",
                cli_equiv,
                false,
                "Failed creating room save".to_string(),
                Some(&msg),
            );
            Err(msg)
        }
    }
}

#[tauri::command]
fn cmd_delete_room_save(save_id: String) -> Result<(), String> {
    let (config_dir, _cfg, _repo) = load_ctx()?;
    let cli_equiv = format!("h2t save delete {}", save_id.trim());
    match delete_room_save(&config_dir, &save_id) {
        Ok(()) => {
            record_gui_log(
                Some(&config_dir),
                "delete_room_save",
                cli_equiv,
                true,
                format!("Deleted room save {}", save_id.trim()),
                None,
            );
            Ok(())
        }
        Err(err) => {
            let msg = map_err(err);
            record_gui_log(
                Some(&config_dir),
                "delete_room_save",
                cli_equiv,
                false,
                format!("Failed deleting room save {}", save_id.trim()),
                Some(&msg),
            );
            Err(msg)
        }
    }
}

#[tauri::command]
fn cmd_get_launcher_logs(tail: Option<usize>) -> Result<Vec<LauncherLogEntry>, String> {
    let (config_dir, _cfg, _repo) = load_ctx()?;
    read_launcher_logs(&config_dir, tail).map_err(map_err)
}

#[tauri::command]
fn cmd_plan_host(req: HostRequest) -> Result<LaunchPlan, String> {
    let (config_dir, cfg, _repo) = load_ctx()?;
    let mode = ConnectionMode::parse_str(&req.mode).map_err(map_err)?;
    let save_id = req.save_id.filter(|s| !s.trim().is_empty());
    let save_name = req.save_name.filter(|s| !s.trim().is_empty());
    let h2t_save_dir = match save_id.as_deref() {
        Some(sid) => Some(room_save_dir(&config_dir, sid).map_err(map_err)?),
        None => None,
    };
    let boot_map = h2t_save_dir.as_deref().and_then(inspect_save_boot_map);
    let language = Some(resolve_plan_language(&cfg, req.language.as_deref())?);
    let opts = HostOptions {
        mode,
        ship_dir: resolve_ship_dir(&cfg, req.ship_dir),
        work_dir: config_dir.join("runtime"),
        player_port: req.port.unwrap_or(cfg.room.player_port),
        web_bind: cfg.room.web_bind.clone(),
        web_port: req.web_port.unwrap_or(cfg.room.web_port),
        max_players: req.max_players.unwrap_or(cfg.room.max_players).clamp(1, 16),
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
        save_id,
        save_name,
        h2t_save_dir,
        boot_map,
        language,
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
    #[serde(default)]
    pub language: Option<String>,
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
    let language = Some(resolve_plan_language(&cfg, req.language.as_deref())?);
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
        language,
        dry_run: req.dry_run,
    };
    plan_join(&opts).map_err(map_err)
}

#[tauri::command]
async fn cmd_check_launch_readiness(
    ship_dir: Option<String>,
) -> Result<LaunchReadinessReport, String> {
    run_blocking(move || {
        let (config_dir, cfg, repo_root) = load_ctx()?;
        let resolved_ship = resolve_ship_dir(&cfg, ship_dir);
        let work_dir = config_dir.join("runtime");
        let search_dirs = build_mod_search_dirs(&config_dir, &repo_root, &resolved_ship);
        check_launch_readiness(&resolved_ship, &work_dir, &search_dirs).map_err(map_err)
    })
    .await
}

#[tauri::command]
async fn cmd_launch_host(
    state: tauri::State<'_, SessionState>,
    req: HostRequest,
) -> Result<SessionStatusReport, String> {
    let shared = state.0.clone();
    run_blocking(move || {
        {
            let mut guard = shared.lock().map_err(|_| "session lock poisoned".to_string())?;
            if let Some(existing) = guard.session.as_mut() {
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
        }

        let (config_dir, mut cfg, repo_root) = load_ctx()?;
        let launch_language =
            resolve_and_persist_launch_language(&config_dir, &mut cfg, req.language.as_deref())?;
        let mode = ConnectionMode::parse_str(&req.mode).map_err(map_err)?;
        let ship_dir = resolve_ship_dir(&cfg, req.ship_dir);
        let work_dir = config_dir.join("runtime");
        let player_port = req.port.unwrap_or(cfg.room.player_port);
        let web_port = req.web_port.unwrap_or(cfg.room.web_port);
        let max_players = req.max_players.unwrap_or(cfg.room.max_players).clamp(1, 16);

        let search_dirs = build_mod_search_dirs(&config_dir, &repo_root, &ship_dir);
        let readiness = check_launch_readiness(&ship_dir, &work_dir, &search_dirs).map_err(map_err)?;

        let host_steam_id = req.host_steam_id.filter(|s| !s.trim().is_empty());
        let join_code = req.join_code.filter(|s| !s.trim().is_empty());
        let ai_preset = req
            .ai_preset
            .filter(|s| !s.trim().is_empty())
            .unwrap_or_else(|| cfg.agent.default_preset.clone());
        let ai_display_name = if req.with_ai {
            Some(agent::resolve_preset_character_name(
                &ai_preset,
                &cfg.custom_presets,
                req.ai_name.as_deref(),
                Some(&launch_language),
            ))
        } else {
            None
        };
        let steam_name = shared
            .lock()
            .ok()
            .and_then(|g| {
                g.steam_session
                    .as_ref()
                    .and_then(|ss| ss.local_persona_name())
                    .map(ToString::to_string)
            });
        let player_display_name = resolve_player_display_name(&cfg, steam_name.as_deref());
        let resolved_save = resolve_room_save(
            &config_dir,
            req.save_id.as_deref(),
            req.save_name.as_deref(),
        )
        .map_err(map_err)?;
        let opts = HostOptions {
            mode,
            ship_dir: ship_dir.clone(),
            work_dir: work_dir.clone(),
            player_port,
            web_bind: cfg.room.web_bind.clone(),
            web_port,
            max_players,
            with_client: req.with_client,
            with_ai_client: req.with_ai,
            ai_preset_id: ai_preset.clone(),
            ai_high_graphics: req.ai_high_graphics,
            ai_audio: req.ai_audio,
            lobby_id: req.lobby_id.filter(|s| !s.trim().is_empty()),
            host_steam_id: host_steam_id.clone(),
            join_code: join_code.clone(),
            cloud_gateway_url: cfg.room.cloud_gateway_url.clone(),
            lan_host: cfg.room.lan_host.clone(),
            save_id: Some(resolved_save.id.clone()),
            save_name: Some(resolved_save.name.clone()),
            h2t_save_dir: Some(resolved_save.dir.clone()),
            boot_map: resolved_save.last_map.clone(),
            language: Some(launch_language.clone()),
            dry_run: false,
        };
        let mut plan = plan_host(&opts).map_err(map_err)?;
        if let Some(ai_name) = ai_display_name.as_deref() {
            stamp_ai_name_on_plan(&mut plan, ai_name, &ai_preset, &cfg);
        }
        let bind_addr = if mode == ConnectionMode::Lan {
            "0.0.0.0"
        } else {
            "127.0.0.1"
        };
        let (mut assembled, prepared) = assemble_launch_plan(
            &plan,
            &readiness,
            &player_display_name,
            player_port,
            bind_addr,
            "127.0.0.1",
            &cfg.room.web_bind,
            web_port,
            max_players,
            host_steam_id.as_deref(),
        )
        .map_err(map_err)?;

        let agent_runner_status = maybe_append_room_agent_runner(
            &mut assembled,
            &prepared,
            req.with_ai,
            &ai_preset,
            ai_display_name.as_deref(),
            &cfg,
            &repo_root,
            &work_dir,
            &cfg.room.web_bind,
            web_port,
        );
        let voice_companion_status = maybe_append_room_voice_companion(
            &mut assembled,
            req.with_client,
            req.with_ai,
            &player_display_name,
            &cfg,
            &repo_root,
            &cfg.room.web_bind,
            web_port,
        );

        let cli_equiv = format_host_cli_equiv(
            mode.as_str(),
            Some(&resolved_save.id),
            req.with_client,
            req.with_ai,
            Some(&launch_language),
            true,
        );
        let mut session = match spawn_launch_plan(&assembled, &work_dir.join("logs")) {
            Ok(s) => s,
            Err(err) => {
                let msg = map_err(err);
                record_gui_log(
                    Some(&config_dir),
                    "launch_host",
                    cli_equiv,
                    false,
                    format!("Failed launching host (agent_runner={agent_runner_status}, voice_companion={voice_companion_status})"),
                    Some(&msg),
                );
                return Err(msg);
            }
        };
        let report = session.poll_status();
        record_gui_log(
            Some(&config_dir),
            "launch_host",
            cli_equiv,
            true,
            format!(
                "Launched host (save={}, running={}, agent_runner={agent_runner_status}, voice_companion={voice_companion_status})",
                resolved_save.id, report.running_count
            ),
            None,
        );
        let mut guard = shared.lock().map_err(|_| "session lock poisoned".to_string())?;
        guard.session = Some(session);
        maybe_start_obs_recording(&mut guard, &cfg, &config_dir);
        guard.lobby_meta = Some(ActiveLobbyMeta {
            mode,
            player_port,
            web_bind: cfg.room.web_bind.clone(),
            web_port,
            max_players,
            lan_host: cfg.room.lan_host.clone(),
            cloud_gateway_url: cfg.room.cloud_gateway_url.clone(),
            join_code,
            ship_dir,
            work_dir,
            with_ai: req.with_ai,
            ai_preset,
            ai_name: ai_display_name,
            ai_high_graphics: req.ai_high_graphics,
            ai_audio: req.ai_audio,
            save_id: Some(resolved_save.id),
            save_name: Some(resolved_save.name),
            h2t_save_dir: Some(resolved_save.dir),
            boot_map: resolved_save.last_map,
            language: Some(launch_language),
        });
        guard.last_save_sync_at = None;
        guard.last_save_sync_sig = None;
        Ok(report)
    })
    .await
}

#[tauri::command]
async fn cmd_create_lobby(
    state: tauri::State<'_, SessionState>,
    req: HostRequest,
) -> Result<SessionStatusReport, String> {
    let shared = state.0.clone();
    run_blocking(move || {
        {
            let mut guard = shared.lock().map_err(|_| "session lock poisoned".to_string())?;
            if guard.host_room.is_some() || guard.guest_room.is_some() {
                return Err(map_err(H2tError::validation(
                    "session_already_running",
                    "a room is already active; close or leave it before creating a new room",
                )));
            }
            if let Some(existing) = guard.session.as_mut() {
                let prev = existing.poll_status();
                if prev.active {
                    return Err(map_err(H2tError::validation(
                        "session_already_running",
                        format!(
                            "a game session is already running ({} active process(es)); stop it before creating a new room",
                            prev.running_count
                        ),
                    )));
                }
            }
        }

        let (config_dir, mut cfg, repo_root) = load_ctx()?;
        let launch_language =
            resolve_and_persist_launch_language(&config_dir, &mut cfg, req.language.as_deref())?;
        let mode = ConnectionMode::parse_str(&req.mode).map_err(map_err)?;
        let ship_dir = resolve_ship_dir(&cfg, req.ship_dir);
        let work_dir = config_dir.join("runtime");
        let player_port = req.port.unwrap_or(cfg.room.player_port);
        let web_port = req.web_port.unwrap_or(cfg.room.web_port);
        let max_players = req.max_players.unwrap_or(cfg.room.max_players).clamp(1, 16);

        // D131: Launcher-native pre-game room starts INSTANTLY (< 10ms) with ZERO Hades2.exe
        // and works even if Hades II is not installed locally yet.
        let search_dirs = build_mod_search_dirs(&config_dir, &repo_root, &ship_dir);
        let host_has_game = check_launch_readiness(&ship_dir, &work_dir, &search_dirs)
            .map(|r| r.game_exe_found)
            .unwrap_or(false);

        let join_code = req.join_code.filter(|s| !s.trim().is_empty());
        let ai_preset = req
            .ai_preset
            .filter(|s| !s.trim().is_empty())
            .unwrap_or_else(|| cfg.agent.default_preset.clone());
        let ai_member_name = if req.with_ai {
            Some(agent::resolve_preset_character_name(
                &ai_preset,
                &cfg.custom_presets,
                req.ai_name.as_deref(),
                Some(&launch_language),
            ))
        } else {
            None
        };
        let advertised_host = if cfg.room.lan_host.trim().is_empty()
            || cfg.room.lan_host.trim() == "127.0.0.1"
        {
            None
        } else {
            Some(cfg.room.lan_host.trim().to_string())
        };

        // Connect or reuse Steam session first so the host's real Steam persona name is used
        // immediately (never falling back to "Melinoe" when Steam is connected).
        let mut guard = shared.lock().map_err(|_| "session lock poisoned".to_string())?;
        let steam_connect_error = if mode == ConnectionMode::Steam {
            if guard.steam_session.is_none() {
                match LauncherSteamSession::connect_live(&ship_dir) {
                    Ok(ss) => {
                        guard.steam_session = Some(ss);
                        None
                    }
                    Err(e) => Some(e.to_string()),
                }
            } else {
                None
            }
        } else {
            if let Some(ss) = guard.steam_session.as_mut() {
                ss.leave_current_lobby();
            }
            None
        };
        let host_display_name = resolve_player_display_name(
            &cfg,
            guard
                .steam_session
                .as_ref()
                .and_then(|ss| ss.local_persona_name()),
        );

        let resolved_save = resolve_room_save(
            &config_dir,
            req.save_id.as_deref(),
            req.save_name.as_deref(),
        )
        .map_err(map_err)?;

        let server = LobbyRoomServer::start(RoomCreateOptions {
            host_name: host_display_name,
            room_name: None,
            mode,
            max_players,
            bind_ip: "0.0.0.0".to_string(),
            advertised_host,
            port: DEFAULT_ROOM_PORT,
            host_has_game,
            ai_member_name: ai_member_name.clone(),
            save_id: Some(resolved_save.id.clone()),
            save_name: Some(resolved_save.name.clone()),
            stale_member_ms: DEFAULT_STALE_MEMBER_MS,
        })
        .map_err(map_err)?;

        let steam_init_error = if mode == ConnectionMode::Steam {
            if let Some(ss) = guard.steam_session.as_mut() {
                configure_host_steam_lobby(
                    ss,
                    server.invite_uri(),
                    server.room_id(),
                    max_players,
                    player_port,
                    host_has_game,
                    ai_member_name.as_deref(),
                    Some(&resolved_save.id),
                    Some(&resolved_save.name),
                )
            } else {
                steam_connect_error
            }
        } else {
            None
        };
        guard.steam_init_error = steam_init_error;
        guard.host_room = Some(server);
        guard.guest_room = None;
        guard.guest_last_snapshot = None;
        guard.last_save_sync_at = None;
        guard.last_save_sync_sig = None;
        let save_id_str = resolved_save.id.clone();
        let save_name_str = resolved_save.name.clone();
        guard.lobby_meta = Some(ActiveLobbyMeta {
            mode,
            player_port,
            web_bind: cfg.room.web_bind.clone(),
            web_port,
            max_players,
            lan_host: cfg.room.lan_host.clone(),
            cloud_gateway_url: cfg.room.cloud_gateway_url.clone(),
            join_code,
            ship_dir,
            work_dir,
            with_ai: req.with_ai,
            ai_preset,
            ai_name: ai_member_name,
            ai_high_graphics: req.ai_high_graphics,
            ai_audio: req.ai_audio,
            save_id: Some(resolved_save.id),
            save_name: Some(resolved_save.name),
            h2t_save_dir: Some(resolved_save.dir),
            boot_map: resolved_save.last_map,
            language: Some(launch_language.clone()),
        });
        let report = current_session_report_locked(&mut guard);
        drop(guard);
        record_gui_log(
            Some(&config_dir),
            "create_lobby",
            format_host_cli_equiv(
                mode.as_str(),
                Some(&save_id_str),
                false,
                req.with_ai,
                Some(&launch_language),
                false,
            ),
            true,
            format!(
                "Created lobby (mode={}, save={} / {}, withAi={})",
                mode.as_str(),
                save_id_str,
                save_name_str,
                req.with_ai
            ),
            None,
        );
        Ok(report)
    })
    .await
}

#[tauri::command]
async fn cmd_join_room(
    state: tauri::State<'_, SessionState>,
    uri: String,
) -> Result<SessionStatusReport, String> {
    let shared = state.0.clone();
    run_blocking(move || {
        {
            let mut guard = shared.lock().map_err(|_| "session lock poisoned".to_string())?;
            let in_steam_lobby = guard
                .steam_session
                .as_ref()
                .map(|ss| ss.is_in_lobby())
                .unwrap_or(false);
            if guard.host_room.is_some() || guard.guest_room.is_some() || in_steam_lobby {
                return Err(map_err(H2tError::validation(
                    "session_already_running",
                    "already in an active room; leave or close it first",
                )));
            }
            if let Some(existing) = guard.session.as_mut() {
                let prev = existing.poll_status();
                if prev.active {
                    return Err(map_err(H2tError::validation(
                        "session_already_running",
                        "a game session is already running; stop it before joining a room",
                    )));
                }
            }
        }

        let (config_dir, cfg, repo_root) = load_ctx()?;
        let ship_dir = resolve_ship_dir(&cfg, None);
        let work_dir = config_dir.join("runtime");
        let search_dirs = build_mod_search_dirs(&config_dir, &repo_root, &ship_dir);
        let has_game = check_launch_readiness(&ship_dir, &work_dir, &search_dirs)
            .map(|r| r.game_exe_found)
            .unwrap_or(false);

        let trimmed = uri.trim();
        // D133: Steam invite links (`steam://joinlobby/1145350/...` or `h2t://join?mode=steam&lobby=...`)
        // join the host's Steam Lobby directly inside the launcher across the Internet without
        // spawning Hades2.exe until the host starts the game.
        if trimmed.starts_with("steam://joinlobby/")
            || (trimmed.starts_with("h2t://join?") && trimmed.contains("mode=steam"))
        {
            let parsed = parse_join_uri(trimmed).map_err(map_err)?;
            let Some(lobby_id) = parsed.lobby_id.filter(|s| !s.trim().is_empty()) else {
                return Err(map_err(H2tError::validation(
                    "missing_lobby_id",
                    "Steam invite link is missing a lobby ID",
                )));
            };
            let mut guard = shared.lock().map_err(|_| "session lock poisoned".to_string())?;
            if guard.steam_session.is_none() {
                let ss = LauncherSteamSession::connect_live(&ship_dir).map_err(map_err)?;
                guard.steam_session = Some(ss);
            }
            guard.steam_init_error = None;
            guard.host_room = None;
            guard.guest_room = None;
            guard.guest_last_snapshot = None;
            guard.lobby_meta = None;
            if let Some(ss) = guard.steam_session.as_mut() {
                ss.set_member_has_game(has_game);
                ss.set_member_ready(false);
                if let Err(err) = ss.join_lobby(&lobby_id) {
                    let msg = map_err(err);
                    record_gui_log(
                        Some(&config_dir),
                        "join_room",
                        format!("h2t room join --uri {:?}", trimmed),
                        false,
                        format!("Failed joining Steam lobby {lobby_id}"),
                        Some(&msg),
                    );
                    return Err(msg);
                }
                let _ = ss.poll();
            }
            let report = current_session_report_locked(&mut guard);
            drop(guard);
            record_gui_log(
                Some(&config_dir),
                "join_room",
                format!("h2t room join --uri {:?}", trimmed),
                true,
                format!("Joined Steam pre-game lobby {lobby_id}"),
                None,
            );
            return Ok(report);
        }

        let steam_name = shared.lock().ok().and_then(|g| {
            g.steam_session
                .as_ref()
                .and_then(|ss| ss.local_persona_name())
                .map(ToString::to_string)
        });
        let join_display_name = resolve_player_display_name(&cfg, steam_name.as_deref());
        let (client, snapshot) = match LobbyRoomClient::join(trimmed, &join_display_name, has_game) {
            Ok(pair) => pair,
            Err(err) => {
                let msg = map_err(err);
                record_gui_log(
                    Some(&config_dir),
                    "join_room",
                    format!("h2t room join --uri {:?}", trimmed),
                    false,
                    "Failed joining native room".to_string(),
                    Some(&msg),
                );
                return Err(msg);
            }
        };

        let mut guard = shared.lock().map_err(|_| "session lock poisoned".to_string())?;
        let room_id = snapshot.room_id.clone();
        guard.guest_room = Some(client);
        guard.guest_last_snapshot = Some(snapshot);
        guard.host_room = None;
        guard.lobby_meta = None;
        let report = current_session_report_locked(&mut guard);
        drop(guard);
        record_gui_log(
            Some(&config_dir),
            "join_room",
            format!("h2t room join --uri {:?}", trimmed),
            true,
            format!("Joined launcher room {room_id}"),
            None,
        );
        Ok(report)
    })
    .await
}

#[tauri::command]
async fn cmd_toggle_room_ready(
    state: tauri::State<'_, SessionState>,
    ready: Option<bool>,
) -> Result<LobbyLiveStatus, String> {
    let shared = state.0.clone();
    run_blocking(move || {
        let mut guard = shared.lock().map_err(|_| "session lock poisoned".to_string())?;
        let game_client_running = guard
            .session
            .as_mut()
            .map(|s| s.has_alive_role("client"))
            .unwrap_or(false);
        if let Some(host_room) = guard.host_room.as_ref() {
            let cur = host_room
                .snapshot()
                .members
                .iter()
                .find(|m| m.is_owner)
                .map(|m| m.ready)
                .unwrap_or(true);
            let next = ready.unwrap_or(!cur);
            let snap = host_room.set_host_ready(next);
            let host_has_game = snap
                .members
                .iter()
                .find(|m| m.is_owner)
                .map(|m| m.has_game)
                .unwrap_or(false);
            let steam_snap = guard.steam_session.as_mut().map(|ss| {
                ss.set_member_ready(next);
                ss.poll()
            });
            let fallback_err = guard.steam_init_error.clone();
            drop(guard);
            record_gui_log(
                None,
                "toggle_room_ready",
                format!("h2t room ready --state {next}"),
                true,
                format!("Host ready={next}"),
                None,
            );
            return Ok(snapshot_to_lobby_status(
                &snap,
                true,
                Some("host"),
                host_has_game,
                game_client_running,
                steam_snap.as_ref(),
                fallback_err,
            ));
        }
        if let Some(guest_room) = guard.guest_room.as_mut() {
            let next = ready.unwrap_or(!guest_room.is_ready());
            let has_game = guest_room.has_game();
            let member_id = guest_room.member_id().to_string();
            let snap = guest_room
                .poll_heartbeat(Some(next), None)
                .map_err(map_err)?;
            guard.guest_last_snapshot = Some(snap.clone());
            drop(guard);
            record_gui_log(
                None,
                "toggle_room_ready",
                format!("h2t room ready --state {next}"),
                true,
                format!("Guest ready={next}"),
                None,
            );
            return Ok(snapshot_to_lobby_status(
                &snap,
                false,
                Some(&member_id),
                has_game,
                game_client_running,
                None,
                None,
            ));
        }
        if let Some(ss) = guard.steam_session.as_mut() {
            if ss.is_in_lobby() && !ss.is_host() {
                let next = ready.unwrap_or(!ss.my_ready());
                ss.set_member_ready(next);
                let snap = ss.poll();
                drop(guard);
                record_gui_log(
                    None,
                    "toggle_room_ready",
                    format!("h2t room ready --state {next}"),
                    true,
                    format!("Steam guest ready={next}"),
                    None,
                );
                return Ok(steam_guest_snapshot_to_lobby_status(&snap, game_client_running));
            }
        }
        Err(map_err(H2tError::validation(
            "lobby_not_running",
            "no active launcher room found",
        )))
    })
    .await
}

fn maybe_spawn_save_meta_sync(shared: &Arc<Mutex<SessionInner>>, meta: &ActiveLobbyMeta) {
    let Some(save_id) = meta.save_id.clone() else {
        return;
    };
    let should_sync = {
        let Ok(mut guard) = shared.lock() else {
            return;
        };
        if let Some(last) = guard.last_save_sync_at {
            if last.elapsed() < Duration::from_secs(3) {
                return;
            }
        }
        guard.last_save_sync_at = Some(Instant::now());
        true
    };
    if !should_sync {
        return;
    }
    let base_url = lobby_base_url(meta);
    let shared_clone = Arc::clone(shared);
    std::thread::spawn(move || {
        let Some(progress) = fetch_authority_save_progress(&base_url, 600) else {
            return;
        };
        if progress.saves_count == 0 && progress.last_map.is_none() {
            return;
        }
        let sig = (save_id.clone(), progress.last_map.clone(), progress.players.clone());
        let already_synced = shared_clone
            .lock()
            .ok()
            .and_then(|g| g.last_save_sync_sig.clone())
            .as_ref()
            == Some(&sig);
        if already_synced {
            return;
        }
        if let Ok(config_dir) = resolve_config_dir(None) {
            let players_opt = if progress.players.is_empty() {
                None
            } else {
                Some(progress.players.as_slice())
            };
            if touch_room_save_metadata(
                &config_dir,
                &save_id,
                progress.last_map.as_deref(),
                players_opt,
            )
            .is_ok()
            {
                if let Ok(mut guard) = shared_clone.lock() {
                    guard.last_save_sync_sig = Some(sig);
                }
            }
        }
    });
}

#[tauri::command]
async fn cmd_poll_lobby_status(
    state: tauri::State<'_, SessionState>,
) -> Result<LobbyLiveStatus, String> {
    let shared = state.0.clone();
    run_blocking(move || {
        // 1. Host-owned launcher-native room (instant, zero blocking HTTP; polls D132 Steam bridge)
        let host_snap_and_meta = {
            let mut guard = shared.lock().map_err(|_| "session lock poisoned".to_string())?;
            let (auth_alive, client_alive) = match guard.session.as_mut() {
                Some(session) => (
                    session.has_alive_role("authority"),
                    session.has_alive_role("client"),
                ),
                None => (false, false),
            };
            if let Some(host_room) = guard.host_room.as_ref() {
                let snap = host_room.snapshot();
                let steam_snap = guard.steam_session.as_mut().map(|ss| ss.poll());
                let steam_err = guard.steam_init_error.clone();
                Some((
                    snap,
                    auth_alive,
                    client_alive,
                    guard.lobby_meta.clone(),
                    steam_snap,
                    steam_err,
                ))
            } else {
                None
            }
        };

        if let Some((snap, auth_alive, client_alive, meta_opt, mut steam_snap, steam_fallback_err)) =
            host_snap_and_meta
        {
            let host_has_game = snap
                .members
                .iter()
                .find(|m| m.is_owner)
                .map(|m| m.has_game)
                .unwrap_or(false);

            // If authority is alive and launcher-native Steam had no lobby yet, merge authority lobby info.
            if auth_alive && steam_snap.as_ref().and_then(|s| s.lobby_id.as_ref()).is_none() {
                if let Some(meta) = meta_opt.as_ref() {
                    if meta.mode == ConnectionMode::Steam {
                        let base_url = lobby_base_url(meta);
                        let live = poll_authority_lobby_status(
                            &base_url,
                            meta.mode,
                            &meta.lan_host,
                            meta.player_port,
                            meta.max_players,
                            true,
                            client_alive,
                        );
                        if live.reachable && live.lobby_id.is_some() {
                            steam_snap = Some(SteamSessionSnapshot {
                                available: live.steam_available,
                                state: live.steam_state,
                                is_host: true,
                                local_steam_id64: live.host_steam_id64.clone(),
                                local_name: live.host_name.clone(),
                                lobby_id: live.lobby_id.clone(),
                                host_steam_id64: live.host_steam_id64.clone(),
                                steam_invite_uri: live.invite_uri.clone(),
                                room_id: Some(snap.room_id.clone()),
                                room_phase: Some(snap.phase.clone()),
                                max_players: Some(meta.max_players),
                                h2t_room_uri: Some(snap.invite_uri.clone()),
                                game_join_uri: live.invite_uri.clone(),
                                ai_member_name: None,
                                save_id: snap.save_id.clone(),
                                save_name: snap.save_name.clone(),
                                my_ready: Some(true),
                                my_has_game: Some(host_has_game),
                                members: Vec::new(),
                                pending_invite: None,
                                error: live.error,
                            });
                            if let (Some(lid), Some(steam_uri)) =
                                (live.lobby_id.clone(), live.invite_uri.clone())
                            {
                                if let Ok(guard) = shared.lock() {
                                    if let Some(hr) = guard.host_room.as_ref() {
                                        hr.publish_game_launch(GameJoinTarget {
                                            mode: ConnectionMode::Steam,
                                            connect_uri: steam_uri,
                                            host: Some(hr.advertised_host().to_string()),
                                            player_port: meta.player_port,
                                            lobby_id: Some(lid),
                                            host_steam_id64: live.host_steam_id64.clone(),
                                            join_code: meta.join_code.clone(),
                                            launched_at_ms: snap.updated_at_ms,
                                        });
                                    }
                                }
                            }
                        }
                    }
                }
            }

            if auth_alive {
                if let Some(meta) = meta_opt.as_ref() {
                    maybe_spawn_save_meta_sync(&shared, meta);
                }
            }

            return Ok(snapshot_to_lobby_status(
                &snap,
                true,
                Some("host"),
                host_has_game,
                client_alive,
                steam_snap.as_ref(),
                steam_fallback_err,
            ));
        }

        // 2. Guest connected to a host launcher-native room (works without Hades II installed!)
        let is_guest = {
            let guard = shared.lock().map_err(|_| "session lock poisoned".to_string())?;
            guard.guest_room.is_some()
        };
        if is_guest {
            let mut guard = shared.lock().map_err(|_| "session lock poisoned".to_string())?;
            let client_alive = guard
                .session
                .as_mut()
                .map(|s| s.has_alive_role("client"))
                .unwrap_or(false);
            if let Some(guest_room) = guard.guest_room.as_mut() {
                let member_id = guest_room.member_id().to_string();
                let has_game = guest_room.has_game();
                match guest_room.poll_heartbeat(None, None) {
                    Ok(snap) => {
                        let closed = snap.phase == "closed";
                        guard.guest_last_snapshot = Some(snap.clone());
                        if closed {
                            guard.guest_room = None;
                        }
                        return Ok(snapshot_to_lobby_status(
                            &snap,
                            false,
                            Some(&member_id),
                            has_game,
                            client_alive,
                            None,
                            None,
                        ));
                    }
                    Err(err) => {
                        guard.guest_room = None;
                        let mode = guard
                            .guest_last_snapshot
                            .as_ref()
                            .map(|s| s.mode)
                            .unwrap_or(ConnectionMode::Lan);
                        let max_p = guard
                            .guest_last_snapshot
                            .as_ref()
                            .map(|s| s.max_players)
                            .unwrap_or(4);
                        return Ok(LobbyLiveStatus {
                            reachable: false,
                            authority_running: false,
                            game_client_running: client_alive,
                            mode,
                            steam_available: false,
                            steam_state: "disconnected".to_string(),
                            room_id: None,
                            room_phase: Some("closed".to_string()),
                            save_id: None,
                            save_name: None,
                            is_host: false,
                            my_ready: None,
                            my_has_game: Some(has_game),
                            game_join_uri: None,
                            lobby_id: None,
                            host_steam_id64: None,
                            host_name: None,
                            invite_uri: None,
                            h2t_uri: None,
                            member_count: 0,
                            max_players: max_p,
                            members: Vec::new(),
                            error: Some(err.to_string()),
                        });
                    }
                }
            }
        }

        // 2.5. D133 Steam Guest inside a host's Steam Lobby (works across the Internet!)
        {
            let mut guard = shared.lock().map_err(|_| "session lock poisoned".to_string())?;
            let client_alive = guard
                .session
                .as_mut()
                .map(|s| s.has_alive_role("client"))
                .unwrap_or(false);
            if let Some(ss) = guard.steam_session.as_mut() {
                if ss.is_in_lobby() && !ss.is_host() {
                    let snap = ss.poll();
                    return Ok(steam_guest_snapshot_to_lobby_status(&snap, client_alive));
                }
            }
        }

        // 3. Legacy game-only authority session (launched via Advanced tab `cmd_launch_host`)
        let (authority_running, game_client_running, meta_opt) = {
            let mut guard = shared.lock().map_err(|_| "session lock poisoned".to_string())?;
            let (auth, client) = match guard.session.as_mut() {
                Some(session) => (
                    session.has_alive_role("authority"),
                    session.has_alive_role("client"),
                ),
                None => (false, false),
            };
            (auth, client, guard.lobby_meta.clone())
        };

        let Some(meta) = meta_opt else {
            return Ok(LobbyLiveStatus {
                reachable: false,
                authority_running,
                game_client_running,
                mode: ConnectionMode::Steam,
                steam_available: false,
                steam_state: "idle".to_string(),
                room_id: None,
                room_phase: None,
                save_id: None,
                save_name: None,
                is_host: true,
                my_ready: None,
                my_has_game: None,
                game_join_uri: None,
                lobby_id: None,
                host_steam_id64: None,
                host_name: None,
                invite_uri: None,
                h2t_uri: None,
                member_count: 0,
                max_players: 4,
                members: Vec::new(),
                error: None,
            });
        };

        if !authority_running {
            return Ok(LobbyLiveStatus {
                reachable: false,
                authority_running: false,
                game_client_running,
                mode: meta.mode,
                steam_available: false,
                steam_state: "stopped".to_string(),
                room_id: None,
                room_phase: None,
                save_id: meta.save_id.clone(),
                save_name: meta.save_name.clone(),
                is_host: true,
                my_ready: None,
                my_has_game: None,
                game_join_uri: None,
                lobby_id: None,
                host_steam_id64: None,
                host_name: None,
                invite_uri: None,
                h2t_uri: None,
                member_count: 0,
                max_players: meta.max_players,
                members: Vec::new(),
                error: None,
            });
        }

        let base_url = lobby_base_url(&meta);
        let mut status = poll_authority_lobby_status(
            &base_url,
            meta.mode,
            &meta.lan_host,
            meta.player_port,
            meta.max_players,
            true,
            game_client_running,
        );
        status.save_id = meta.save_id.clone();
        status.save_name = meta.save_name.clone();
        if status.reachable {
            maybe_spawn_save_meta_sync(&shared, &meta);
        }
        enrich_cloud_lobby_invite(&mut status, &meta);
        Ok(status)
    })
    .await
}

#[tauri::command]
async fn cmd_lobby_steam_action(
    state: tauri::State<'_, SessionState>,
    action: String,
) -> Result<LobbyLiveStatus, String> {
    let shared = state.0.clone();
    run_blocking(move || {
        // D132: Handle launcher-native Steamworks session first when host_room is active.
        let host_ctx = {
            let mut guard = shared.lock().map_err(|_| "session lock poisoned".to_string())?;
            let client_alive = guard
                .session
                .as_mut()
                .map(|s| s.has_alive_role("client"))
                .unwrap_or(false);
            if let Some(host_room) = guard.host_room.as_ref() {
                Some((
                    host_room.snapshot(),
                    host_room.invite_uri().to_string(),
                    host_room.room_id().to_string(),
                    guard.lobby_meta.clone(),
                    client_alive,
                ))
            } else {
                None
            }
        };

        if let Some((snap, room_uri, room_id, meta_opt, client_alive)) = host_ctx {
            let host_has_game = snap
                .members
                .iter()
                .find(|m| m.is_owner)
                .map(|m| m.has_game)
                .unwrap_or(false);
            let act = action.trim().to_ascii_lowercase();
            let mut guard = shared.lock().map_err(|_| "session lock poisoned".to_string())?;
            let inner = &mut *guard;
            match act.as_str() {
                "create_lobby" => {
                    if let Some(meta) = meta_opt.as_ref() {
                        if inner.steam_session.is_none() {
                            match LauncherSteamSession::connect_live(&meta.ship_dir) {
                                Ok(ss) => {
                                    inner.steam_session = Some(ss);
                                    inner.steam_init_error = None;
                                }
                                Err(e) => {
                                    inner.steam_init_error = Some(e.to_string());
                                }
                            }
                        }
                        if let Some(ss) = inner.steam_session.as_mut() {
                            if let Some(sn) = ss.local_persona_name().map(ToString::to_string) {
                                if let Some(hr) = inner.host_room.as_ref() {
                                    hr.set_host_name(&sn);
                                }
                            }
                            let ai_name_opt = if meta.with_ai {
                                meta.ai_name.as_deref()
                            } else {
                                None
                            };
                            inner.steam_init_error = configure_host_steam_lobby(
                                ss,
                                &room_uri,
                                &room_id,
                                meta.max_players,
                                meta.player_port,
                                host_has_game,
                                ai_name_opt,
                                meta.save_id.as_deref(),
                                meta.save_name.as_deref(),
                            );
                        }
                    }
                }
                "invite" => {
                    if let Some(ss) = inner.steam_session.as_mut() {
                        let _ = ss.open_invite_dialog();
                    }
                }
                "leave_lobby" => {
                    if let Some(ss) = inner.steam_session.as_mut() {
                        ss.leave_current_lobby();
                    }
                    inner.steam_init_error = None;
                }
                _ => {
                    return Err(map_err(H2tError::validation_field(
                        "invalid_steam_action",
                        "action",
                        format!("unsupported Steam action {action:?}"),
                    )));
                }
            }
            let steam_snap = inner.steam_session.as_mut().map(|ss| ss.poll());
            let fallback_err = inner.steam_init_error.clone();
            let updated_snap = inner
                .host_room
                .as_ref()
                .map(|hr| hr.snapshot())
                .unwrap_or(snap);
            drop(guard);
            record_gui_log(
                None,
                "lobby_steam_action",
                format!("h2t room steam-action {act}"),
                fallback_err.is_none(),
                format!("Steam lobby action {act}"),
                fallback_err.as_deref(),
            );
            return Ok(snapshot_to_lobby_status(
                &updated_snap,
                true,
                Some("host"),
                host_has_game,
                client_alive,
                steam_snap.as_ref(),
                fallback_err,
            ));
        }

        // Legacy authority-only fallback
        let (authority_running, game_client_running, meta_opt) = {
            let mut guard = shared.lock().map_err(|_| "session lock poisoned".to_string())?;
            let (auth, client) = match guard.session.as_mut() {
                Some(session) => (
                    session.has_alive_role("authority"),
                    session.has_alive_role("client"),
                ),
                None => (false, false),
            };
            (auth, client, guard.lobby_meta.clone())
        };

        let Some(meta) = meta_opt.filter(|_| authority_running) else {
            return Err(map_err(H2tError::validation(
                "lobby_not_running",
                "background authority is not running; create a lobby first",
            )));
        };

        let base_url = lobby_base_url(&meta);
        let resp = send_authority_steam_action(
            &base_url,
            &action,
            Some(meta.max_players),
            Some("friends_only"),
        )
        .map_err(map_err)?;

        let action_error = if resp.get("ok").and_then(|v| v.as_bool()) == Some(false) {
            resp.get("error")
                .and_then(|v| v.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(ToString::to_string)
        } else {
            None
        };

        let mut status = poll_authority_lobby_status(
            &base_url,
            meta.mode,
            &meta.lan_host,
            meta.player_port,
            meta.max_players,
            true,
            game_client_running,
        );
        enrich_cloud_lobby_invite(&mut status, &meta);
        if status.error.is_none() {
            status.error = action_error;
        }
        record_gui_log(
            None,
            "lobby_steam_action",
            format!("h2t room steam-action {}", action.trim()),
            status.error.is_none(),
            format!("Authority Steam action {}", action.trim()),
            status.error.as_deref(),
        );
        Ok(status)
    })
    .await
}

#[tauri::command]
async fn cmd_list_steam_friends(
    state: tauri::State<'_, SessionState>,
    query: Option<String>,
) -> Result<Vec<SteamFriendInfo>, String> {
    let shared = state.0.clone();
    run_blocking(move || {
        let mut guard = shared.lock().map_err(|_| "session lock poisoned".to_string())?;
        let Some(ss) = guard.steam_session.as_mut() else {
            return Err(map_err(H2tError::validation(
                "steam_not_connected",
                guard
                    .steam_init_error
                    .clone()
                    .unwrap_or_else(|| "Steam is not connected in this room".to_string()),
            )));
        };
        Ok(ss.list_friends(query.as_deref()))
    })
    .await
}

#[tauri::command]
async fn cmd_invite_steam_friend(
    state: tauri::State<'_, SessionState>,
    steam_id64: String,
) -> Result<bool, String> {
    let shared = state.0.clone();
    run_blocking(move || {
        let mut guard = shared.lock().map_err(|_| "session lock poisoned".to_string())?;
        let Some(ss) = guard.steam_session.as_mut() else {
            let msg = map_err(H2tError::validation(
                "steam_not_connected",
                "Steam is not connected in this room",
            ));
            record_gui_log(
                None,
                "invite_steam_friend",
                format!("h2t room steam-invite {}", steam_id64.trim()),
                false,
                "Steam invite failed: not connected".to_string(),
                Some(&msg),
            );
            return Err(msg);
        };
        let res = ss.invite_friend(&steam_id64).map_err(map_err);
        drop(guard);
        match &res {
            Ok(sent) => record_gui_log(
                None,
                "invite_steam_friend",
                format!("h2t room steam-invite {}", steam_id64.trim()),
                true,
                format!("Invited Steam friend {} (sent={sent})", steam_id64.trim()),
                None,
            ),
            Err(err) => record_gui_log(
                None,
                "invite_steam_friend",
                format!("h2t room steam-invite {}", steam_id64.trim()),
                false,
                format!("Failed inviting Steam friend {}", steam_id64.trim()),
                Some(err),
            ),
        }
        res
    })
    .await
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SteamListenerStatus {
    pub connected: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub local_name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub local_steam_id64: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub auto_joined_lobby_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub invited_by_steam_id64: Option<String>,
}

#[tauri::command]
async fn cmd_steam_listener_poll(
    state: tauri::State<'_, SessionState>,
    connect: Option<bool>,
) -> Result<SteamListenerStatus, String> {
    let shared = state.0.clone();
    run_blocking(move || {
        if std::env::var("H2T_DISABLE_STEAM_AUTO_CONNECT")
            .ok()
            .as_deref()
            == Some("1")
        {
            return Ok(SteamListenerStatus {
                connected: false,
                local_name: None,
                local_steam_id64: None,
                auto_joined_lobby_id: None,
                invited_by_steam_id64: None,
            });
        }

        let need_connect = connect.unwrap_or(false) && {
            let guard = shared.lock().map_err(|_| "session lock poisoned".to_string())?;
            guard.steam_session.is_none()
        };

        let mut ship_and_has_game: Option<(PathBuf, bool)> = None;
        if need_connect {
            if let Ok((config_dir, cfg, repo_root)) = load_ctx() {
                let ship_dir = resolve_ship_dir(&cfg, None);
                if find_steam_api_dll(&ship_dir).is_some() {
                    let work_dir = config_dir.join("runtime");
                    let search_dirs = build_mod_search_dirs(&config_dir, &repo_root, &ship_dir);
                    let has_game = check_launch_readiness(&ship_dir, &work_dir, &search_dirs)
                        .map(|r| r.game_exe_found)
                        .unwrap_or(false);
                    ship_and_has_game = Some((ship_dir.clone(), has_game));
                    if let Ok(mut ss) = LauncherSteamSession::connect_live(&ship_dir) {
                        ss.set_member_has_game(has_game);
                        let mut guard =
                            shared.lock().map_err(|_| "session lock poisoned".to_string())?;
                        if guard.steam_session.is_none() {
                            guard.steam_session = Some(ss);
                        }
                    }
                }
            }
        }

        let mut guard = shared.lock().map_err(|_| "session lock poisoned".to_string())?;
        let inner = &mut *guard;
        let game_running = inner
            .session
            .as_mut()
            .map(|s| s.poll_status().active)
            .unwrap_or(false);
        let Some(ss) = inner.steam_session.as_mut() else {
            return Ok(SteamListenerStatus {
                connected: false,
                local_name: None,
                local_steam_id64: None,
                auto_joined_lobby_id: None,
                invited_by_steam_id64: None,
            });
        };

        let snap = ss.poll();
        let mut auto_joined = None;
        let mut invited_by = None;

        // D133: If a Steam chat invite (`GameLobbyJoinRequested_t`) arrived while idle or in a
        // waiting room (no game process active), automatically join the invited Steam lobby right
        // inside the launcher so friends never accidentally launch unmodded retail Hades2.exe!
        if !game_running {
            if let Some(req) = ss.take_pending_join_request() {
                let has_game = ship_and_has_game
                    .map(|(_, hg)| hg)
                    .unwrap_or_else(|| ss.my_has_game());
                ss.set_member_has_game(has_game);
                ss.set_member_ready(false);
                if ss.join_lobby(&req.lobby_id).is_ok() {
                    let _ = ss.poll();
                    if let Some(mut host_room) = inner.host_room.take() {
                        host_room.stop();
                    }
                    if let Some(mut guest_room) = inner.guest_room.take() {
                        let _ = guest_room.leave();
                    }
                    inner.guest_last_snapshot = None;
                    inner.lobby_meta = None;
                    inner.steam_init_error = None;
                    auto_joined = Some(req.lobby_id);
                    invited_by = if req.friend_steam_id64 != "0" {
                        Some(req.friend_steam_id64)
                    } else {
                        None
                    };
                }
            }
        }

        Ok(SteamListenerStatus {
            connected: snap.available,
            local_name: snap.local_name,
            local_steam_id64: snap.local_steam_id64,
            auto_joined_lobby_id: auto_joined,
            invited_by_steam_id64: invited_by,
        })
    })
    .await
}

#[tauri::command]
async fn cmd_start_lobby_game(
    state: tauri::State<'_, SessionState>,
    with_ai: Option<bool>,
    ai_preset: Option<String>,
    ai_name: Option<String>,
    language: Option<String>,
) -> Result<SessionStatusReport, String> {
    let shared = state.0.clone();
    run_blocking(move || {
        // Check if this launcher is a Guest inside a host-owned native room OR a Steam Lobby (D133)
        let guest_join_target = {
            let mut guard = shared.lock().map_err(|_| "session lock poisoned".to_string())?;
            if guard.guest_room.is_some() {
                if guard
                    .session
                    .as_mut()
                    .map(|s| s.has_alive_role("client"))
                    .unwrap_or(false)
                {
                    return Ok(current_session_report_locked(&mut guard));
                }
                let target = guard
                    .guest_last_snapshot
                    .as_ref()
                    .and_then(|s| s.game_join.clone());
                Some(target)
            } else if guard
                .steam_session
                .as_ref()
                .map(|ss| ss.is_in_lobby() && !ss.is_host())
                .unwrap_or(false)
            {
                if guard
                    .session
                    .as_mut()
                    .map(|s| s.has_alive_role("client"))
                    .unwrap_or(false)
                {
                    return Ok(current_session_report_locked(&mut guard));
                }
                let target = guard.steam_session.as_mut().and_then(|ss| {
                    let snap = ss.poll();
                    if snap.room_phase.as_deref() != Some("in_game") {
                        return None;
                    }
                    let connect_uri = snap.game_join_uri.or(snap.steam_invite_uri)?;
                    Some(GameJoinTarget {
                        mode: ConnectionMode::Steam,
                        connect_uri,
                        host: None,
                        player_port: 27780,
                        lobby_id: snap.lobby_id,
                        host_steam_id64: snap.host_steam_id64,
                        join_code: None,
                        launched_at_ms: 0,
                    })
                });
                Some(target)
            } else {
                None
            }
        };

        if let Some(target_opt) = guest_join_target {
            let Some(target) = target_opt else {
                return Err(map_err(H2tError::validation(
                    "game_not_started_yet",
                    "waiting for the room host to start the game",
                )));
            };
            let (config_dir, mut cfg, repo_root) = load_ctx()?;
            let launch_language = resolve_and_persist_launch_language(
                &config_dir,
                &mut cfg,
                language.as_deref(),
            )?;
            let ship_dir = resolve_ship_dir(&cfg, None);
            let work_dir = config_dir.join("runtime");
            let search_dirs = build_mod_search_dirs(&config_dir, &repo_root, &ship_dir);
            let readiness =
                check_launch_readiness(&ship_dir, &work_dir, &search_dirs).map_err(map_err)?;
            let parsed = parse_join_uri(&target.connect_uri).map_err(map_err)?;
            let opts = JoinOptions {
                mode: target.mode,
                ship_dir: ship_dir.clone(),
                work_dir: work_dir.clone(),
                lobby_id: target.lobby_id.or(parsed.lobby_id),
                host_steam_id: target.host_steam_id64.or(parsed.host_steam_id),
                join_code: target.join_code.or(parsed.join_code),
                gateway_url: parsed
                    .gateway_url
                    .or_else(|| Some(cfg.room.cloud_gateway_url.clone())),
                host: target.host.clone().or(parsed.host),
                port: target.player_port,
                language: Some(launch_language),
                dry_run: false,
            };
            let plan = plan_join(&opts).map_err(map_err)?;
            let server_addr = opts.host.as_deref().unwrap_or("127.0.0.1");
            let steam_name = shared.lock().ok().and_then(|g| {
                g.steam_session
                    .as_ref()
                    .and_then(|ss| ss.local_persona_name())
                    .map(ToString::to_string)
            });
            let guest_display_name = resolve_player_display_name(&cfg, steam_name.as_deref());
            let (assembled, _prepared) = assemble_launch_plan(
                &plan,
                &readiness,
                &guest_display_name,
                opts.port,
                "127.0.0.1",
                server_addr,
                &cfg.room.web_bind,
                cfg.room.web_port,
                cfg.room.max_players,
                opts.host_steam_id.as_deref(),
            )
            .map_err(map_err)?;
            let session =
                spawn_launch_plan(&assembled, &work_dir.join("logs")).map_err(map_err)?;
            let mut guard = shared.lock().map_err(|_| "session lock poisoned".to_string())?;
            guard.session = Some(session);
            maybe_start_obs_recording(&mut guard, &cfg, &config_dir);
            let report = current_session_report_locked(&mut guard);
            drop(guard);
            record_gui_log(
                Some(&config_dir),
                "start_lobby_game",
                format!("h2t room join --uri {:?} --launch", target.connect_uri),
                true,
                format!("Guest launched game into {}", target.connect_uri),
                None,
            );
            return Ok(report);
        }

        // Host path: start game processes on demand (and broadcast GameJoinTarget to room members)
        let (
            meta,
            has_host_room,
            authority_alive,
            client_alive,
            advertised_host,
            steam_lobby_id,
            steam_host_id,
        ) = {
            let mut guard = shared.lock().map_err(|_| "session lock poisoned".to_string())?;
            let has_room = guard.host_room.is_some();
            let adv_host = guard
                .host_room
                .as_ref()
                .map(|r| r.advertised_host().to_string());
            let (s_lid, s_hid) = match guard.steam_session.as_mut() {
                Some(ss) => {
                    let snap = ss.poll();
                    (snap.lobby_id, snap.local_steam_id64)
                }
                None => (None, None),
            };
            let (auth_alive, cli_alive) = match guard.session.as_mut() {
                Some(session) => (
                    session.has_alive_role("authority"),
                    session.has_alive_role("client"),
                ),
                None => (false, false),
            };
            if cli_alive {
                return Ok(current_session_report_locked(&mut guard));
            }
            if !has_room && !auth_alive {
                return Err(map_err(H2tError::validation(
                    "lobby_not_running",
                    "no active room found; create a room first",
                )));
            }
            let meta = guard.lobby_meta.clone().ok_or_else(|| {
                map_err(H2tError::validation(
                    "lobby_meta_missing",
                    "active lobby metadata is missing; recreate the room",
                ))
            })?;
            (meta, has_room, auth_alive, cli_alive, adv_host, s_lid, s_hid)
        };
        let _ = client_alive;

        let (config_dir, mut cfg, repo_root) = load_ctx()?;
        let launch_language = if language.as_deref().map(str::trim).is_some_and(|s| !s.is_empty()) {
            resolve_and_persist_launch_language(&config_dir, &mut cfg, language.as_deref())?
        } else {
            resolve_plan_language(&cfg, meta.language.as_deref())?
        };
        let search_dirs = build_mod_search_dirs(&config_dir, &repo_root, &meta.ship_dir);
        let readiness =
            check_launch_readiness(&meta.ship_dir, &meta.work_dir, &search_dirs).map_err(map_err)?;

        let effective_with_ai = with_ai.unwrap_or(meta.with_ai);
        let effective_ai_preset = ai_preset
            .filter(|s| !s.trim().is_empty())
            .unwrap_or_else(|| meta.ai_preset.clone());
        let effective_ai_name = if effective_with_ai {
            Some(agent::resolve_preset_character_name(
                &effective_ai_preset,
                &cfg.custom_presets,
                ai_name
                    .as_deref()
                    .or(meta.ai_name.as_deref()),
                Some(&launch_language),
            ))
        } else {
            None
        };
        let host_steam_name = shared.lock().ok().and_then(|g| {
            g.steam_session
                .as_ref()
                .and_then(|ss| ss.local_persona_name())
                .map(ToString::to_string)
        });
        let host_display_name = resolve_player_display_name(&cfg, host_steam_name.as_deref());
        let effective_lan_host = advertised_host.unwrap_or_else(|| meta.lan_host.clone());

        let bind_addr = "0.0.0.0";

        if !authority_alive {
            if let Some(sid) = meta.save_id.as_deref() {
                let _ = touch_room_save_metadata(&config_dir, sid, None, None);
            }
            // Host room was lightweight (zero Hades2.exe): launch authority + host client (+ AI) now!
            let opts = HostOptions {
                mode: meta.mode,
                ship_dir: meta.ship_dir.clone(),
                work_dir: meta.work_dir.clone(),
                player_port: meta.player_port,
                web_bind: meta.web_bind.clone(),
                web_port: meta.web_port,
                max_players: meta.max_players,
                with_client: true,
                with_ai_client: effective_with_ai,
                ai_preset_id: effective_ai_preset,
                ai_high_graphics: meta.ai_high_graphics,
                ai_audio: meta.ai_audio,
                lobby_id: steam_lobby_id.clone(),
                host_steam_id: steam_host_id.clone(),
                join_code: meta.join_code.clone(),
                cloud_gateway_url: meta.cloud_gateway_url.clone(),
                lan_host: effective_lan_host.clone(),
                save_id: meta.save_id.clone(),
                save_name: meta.save_name.clone(),
                h2t_save_dir: meta.h2t_save_dir.clone(),
                boot_map: meta
                    .h2t_save_dir
                    .as_deref()
                    .and_then(inspect_save_boot_map)
                    .or_else(|| meta.boot_map.clone()),
                language: Some(launch_language.clone()),
                dry_run: false,
            };
            let mut plan = plan_host(&opts).map_err(map_err)?;
            if let Some(an) = effective_ai_name.as_deref() {
                stamp_ai_name_on_plan(&mut plan, an, &opts.ai_preset_id, &cfg);
            }
            let (mut assembled, prepared) = assemble_launch_plan(
                &plan,
                &readiness,
                &host_display_name,
                meta.player_port,
                bind_addr,
                "127.0.0.1",
                &meta.web_bind,
                meta.web_port,
                meta.max_players,
                steam_host_id.as_deref(),
            )
            .map_err(map_err)?;
            let agent_runner_status = maybe_append_room_agent_runner(
                &mut assembled,
                &prepared,
                effective_with_ai,
                &opts.ai_preset_id,
                effective_ai_name.as_deref(),
                &cfg,
                &repo_root,
                &meta.work_dir,
                &meta.web_bind,
                meta.web_port,
            );
            let voice_companion_status = maybe_append_room_voice_companion(
                &mut assembled,
                true,
                effective_with_ai,
                &host_display_name,
                &cfg,
                &repo_root,
                &meta.web_bind,
                meta.web_port,
            );
            let cli_equiv = format_host_cli_equiv(
                meta.mode.as_str(),
                meta.save_id.as_deref(),
                true,
                effective_with_ai,
                Some(&launch_language),
                true,
            );
            let session = match spawn_launch_plan(&assembled, &meta.work_dir.join("logs")) {
                Ok(s) => s,
                Err(err) => {
                    let msg = map_err(err);
                    record_gui_log(
                        Some(&config_dir),
                        "start_lobby_game",
                        cli_equiv,
                        false,
                        format!("Failed starting game from lobby (agent_runner={agent_runner_status}, voice_companion={voice_companion_status})"),
                        Some(&msg),
                    );
                    return Err(msg);
                }
            };

            let (target_mode, connect_uri) = if let (Some(lid), Some(hid)) =
                (steam_lobby_id.as_deref(), steam_host_id.as_deref())
            {
                (
                    ConnectionMode::Steam,
                    format!(
                        "steam://joinlobby/{}/{lid}/{hid}",
                        h2t_core::HADES2_STEAM_APP_ID
                    ),
                )
            } else {
                (
                    ConnectionMode::Lan,
                    format!(
                        "h2t://join?mode=lan&host={}&port={}",
                        effective_lan_host, meta.player_port
                    ),
                )
            };
            let mut guard = shared.lock().map_err(|_| "session lock poisoned".to_string())?;
            guard.session = Some(session);
            maybe_start_obs_recording(&mut guard, &cfg, &config_dir);
            if let Some(ss) = guard.steam_session.as_mut() {
                if ss.is_in_lobby() && ss.is_host() {
                    ss.publish_game_join(&connect_uri);
                }
            }
            if has_host_room {
                if let Some(hr) = guard.host_room.as_ref() {
                    hr.set_host_has_game(true);
                    hr.publish_game_launch(GameJoinTarget {
                        mode: target_mode,
                        connect_uri,
                        host: Some(effective_lan_host),
                        player_port: meta.player_port,
                        lobby_id: steam_lobby_id,
                        host_steam_id64: steam_host_id,
                        join_code: meta.join_code.clone(),
                        launched_at_ms: std::time::SystemTime::now()
                            .duration_since(std::time::UNIX_EPOCH)
                            .map(|d| d.as_millis() as u64)
                            .unwrap_or(0),
                    });
                }
            }
            let report = current_session_report_locked(&mut guard);
            drop(guard);
            record_gui_log(
                Some(&config_dir),
                "start_lobby_game",
                cli_equiv,
                true,
                format!(
                    "Started lobby game (save={}, running={}, agent_runner={agent_runner_status}, voice_companion={voice_companion_status})",
                    meta.save_id.as_deref().unwrap_or("default"),
                    report.running_count
                ),
                None,
            );
            return Ok(report);
        }

        // Authority is already running: append foreground client (+ optional AI) without restarting authority.
        let (live_lobby_id, live_host_steam_id) = if meta.mode == ConnectionMode::Steam {
            let base_url = lobby_base_url(&meta);
            let live = poll_authority_lobby_status(
                &base_url,
                meta.mode,
                &meta.lan_host,
                meta.player_port,
                meta.max_players,
                true,
                false,
            );
            (live.lobby_id, live.host_steam_id64)
        } else {
            (None, None)
        };

        let opts = HostOptions {
            mode: meta.mode,
            ship_dir: meta.ship_dir.clone(),
            work_dir: meta.work_dir.clone(),
            player_port: meta.player_port,
            web_bind: meta.web_bind.clone(),
            web_port: meta.web_port,
            max_players: meta.max_players,
            with_client: true,
            with_ai_client: effective_with_ai,
            ai_preset_id: effective_ai_preset,
            ai_high_graphics: meta.ai_high_graphics,
            ai_audio: meta.ai_audio,
            lobby_id: live_lobby_id.clone(),
            host_steam_id: live_host_steam_id.clone(),
            join_code: meta.join_code.clone(),
            cloud_gateway_url: meta.cloud_gateway_url.clone(),
            lan_host: effective_lan_host.clone(),
            save_id: meta.save_id.clone(),
            save_name: meta.save_name.clone(),
            h2t_save_dir: meta.h2t_save_dir.clone(),
            boot_map: meta
                .h2t_save_dir
                .as_deref()
                .and_then(inspect_save_boot_map)
                .or_else(|| meta.boot_map.clone()),
            language: Some(launch_language.clone()),
            dry_run: false,
        };
        let client_specs =
            plan_lobby_client_processes(&opts, live_lobby_id.as_deref()).map_err(map_err)?;
        let mut client_only_plan = LaunchPlan {
            action: "host".to_string(),
            mode: meta.mode,
            dry_run: false,
            with_client: true,
            with_ai_client: effective_with_ai,
            ai_high_graphics: meta.ai_high_graphics,
            ai_audio: meta.ai_audio,
            invite: None,
            processes: client_specs,
        };
        if let Some(an) = effective_ai_name.as_deref() {
            stamp_ai_name_on_plan(&mut client_only_plan, an, &opts.ai_preset_id, &cfg);
        }
        let (mut assembled, prepared) = assemble_launch_plan(
            &client_only_plan,
            &readiness,
            &host_display_name,
            meta.player_port,
            bind_addr,
            "127.0.0.1",
            &meta.web_bind,
            meta.web_port,
            meta.max_players,
            live_host_steam_id.as_deref(),
        )
        .map_err(map_err)?;
        let agent_runner_status = maybe_append_room_agent_runner(
            &mut assembled,
            &prepared,
            effective_with_ai,
            &opts.ai_preset_id,
            effective_ai_name.as_deref(),
            &cfg,
            &repo_root,
            &meta.work_dir,
            &meta.web_bind,
            meta.web_port,
        );
        let voice_companion_status = maybe_append_room_voice_companion(
            &mut assembled,
            true,
            effective_with_ai,
            &host_display_name,
            &cfg,
            &repo_root,
            &meta.web_bind,
            meta.web_port,
        );
        let cli_equiv = format_host_cli_equiv(
            meta.mode.as_str(),
            meta.save_id.as_deref(),
            true,
            effective_with_ai,
            Some(&launch_language),
            true,
        );

        let mut guard = shared.lock().map_err(|_| "session lock poisoned".to_string())?;
        let Some(session) = guard.session.as_mut() else {
            return Err(map_err(H2tError::validation(
                "lobby_not_running",
                "lobby was stopped before the game client could start",
            )));
        };
        if !session.has_alive_role("client") {
            if let Err(err) = session.append_specs(&assembled.processes) {
                let msg = map_err(err);
                drop(guard);
                record_gui_log(
                    Some(&config_dir),
                    "start_lobby_game",
                    cli_equiv,
                    false,
                    format!("Failed appending client/AI (agent_runner={agent_runner_status}, voice_companion={voice_companion_status})"),
                    Some(&msg),
                );
                return Err(msg);
            }
            maybe_start_obs_recording(&mut guard, &cfg, &config_dir);
        }
        let report = current_session_report_locked(&mut guard);
        drop(guard);
        record_gui_log(
            Some(&config_dir),
            "start_lobby_game",
            cli_equiv,
            true,
            format!(
                "Attached host client/AI to running authority (running={}, agent_runner={agent_runner_status}, voice_companion={voice_companion_status})",
                report.running_count
            ),
            None,
        );
        Ok(report)
    })
    .await
}

#[tauri::command]
async fn cmd_launch_join(
    state: tauri::State<'_, SessionState>,
    req: JoinRequest,
) -> Result<SessionStatusReport, String> {
    let shared = state.0.clone();
    run_blocking(move || {
        {
            let mut guard = shared.lock().map_err(|_| "session lock poisoned".to_string())?;
            if let Some(existing) = guard.session.as_mut() {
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
        }

        let (config_dir, mut cfg, repo_root) = load_ctx()?;
        let launch_language =
            resolve_and_persist_launch_language(&config_dir, &mut cfg, req.language.as_deref())?;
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
            language: Some(launch_language.clone()),
            dry_run: false,
        };
        let plan = plan_join(&opts).map_err(map_err)?;
        let server_addr = host.as_deref().unwrap_or("127.0.0.1");
        let steam_name = shared.lock().ok().and_then(|g| {
            g.steam_session
                .as_ref()
                .and_then(|ss| ss.local_persona_name())
                .map(ToString::to_string)
        });
        let join_display_name = resolve_player_display_name(&cfg, steam_name.as_deref());
        let (assembled, _prepared) = assemble_launch_plan(
            &plan,
            &readiness,
            &join_display_name,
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
        let mut guard = shared.lock().map_err(|_| "session lock poisoned".to_string())?;
        guard.session = Some(session);
        maybe_start_obs_recording(&mut guard, &cfg, &config_dir);
        guard.lobby_meta = None;
        drop(guard);
        let cli_equiv = if let Some(u) = req.uri.as_deref().filter(|s| !s.trim().is_empty()) {
            format!("h2t room join --uri {:?} --lang {} --launch", u.trim(), launch_language)
        } else {
            format!("h2t room join --mode {} --lang {} --launch", mode.as_str(), launch_language)
        };
        record_gui_log(
            Some(&config_dir),
            "launch_join",
            cli_equiv,
            true,
            format!("Launched join client (mode={}, running={})", mode.as_str(), report.running_count),
            None,
        );
        Ok(report)
    })
    .await
}

#[tauri::command]
async fn cmd_session_status(
    state: tauri::State<'_, SessionState>,
) -> Result<SessionStatusReport, String> {
    let shared = state.0.clone();
    run_blocking(move || {
        let mut guard = shared.lock().map_err(|_| "session lock poisoned".to_string())?;
        let report = current_session_report_locked(&mut guard);
        let game_exited = guard.session.is_some() && report.running_count == 0;
        let has_recorder = guard.obs_recorder.is_some();
        if game_exited && has_recorder {
            if let Ok((config_dir, cfg, _repo)) = load_ctx() {
                maybe_stop_obs_recording(&mut guard, &cfg, &config_dir);
            }
        }
        Ok(report)
    })
    .await
}

#[tauri::command]
async fn cmd_stop_session(
    state: tauri::State<'_, SessionState>,
) -> Result<SessionStatusReport, String> {
    let shared = state.0.clone();
    run_blocking(move || {
        let mut guard = shared.lock().map_err(|_| "session lock poisoned".to_string())?;
        guard.lobby_meta = None;
        if let Some(ss) = guard.steam_session.as_mut() {
            ss.leave_current_lobby();
        }
        guard.steam_init_error = None;
        if let Some(mut host_room) = guard.host_room.take() {
            host_room.stop();
        }
        if let Some(mut guest_room) = guard.guest_room.take() {
            let _ = guest_room.leave();
        }
        guard.guest_last_snapshot = None;
        guard.last_save_sync_at = None;
        guard.last_save_sync_sig = None;
        let report = match guard.session.as_mut() {
            Some(session) => session.stop_all(),
            None => SessionStatusReport::idle(),
        };
        if let Ok((config_dir, cfg, _repo)) = load_ctx() {
            maybe_stop_obs_recording(&mut guard, &cfg, &config_dir);
        }
        drop(guard);
        record_gui_log(
            None,
            "stop_session",
            "h2t room stop".to_string(),
            true,
            "Stopped active room and game processes".to_string(),
            None,
        );
        Ok(report)
    })
    .await
}

#[tauri::command]
async fn cmd_install_mod_from_release(
    target_version: Option<String>,
    yes: bool,
) -> Result<ModInstallResult, String> {
    run_blocking(move || {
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
    })
    .await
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

fn merge_voice_model_progress(disk: &mut VoiceModelStatus, mem: &VoiceModelDownloadEntry) {
    if mem.downloading {
        disk.downloading = true;
        let dl_mb = ((mem.downloaded_bytes as f64 / (1024.0 * 1024.0)) * 10.0).round() / 10.0;
        if dl_mb > disk.downloaded_mb {
            disk.downloaded_mb = dl_mb;
        }
        if let Some(total) = mem.total_bytes.filter(|&t| t > 0) {
            let tot_mb = ((total as f64 / (1024.0 * 1024.0)) * 10.0).round() / 10.0;
            disk.total_mb = Some(tot_mb);
            let pct = ((mem.downloaded_bytes as f64 / total as f64) * 100.0).clamp(0.0, 99.0) as u8;
            disk.progress_pct = Some(pct);
        } else if let Some(tot_mb) = disk.total_mb.filter(|&m| m > 0.0) {
            let pct = ((disk.downloaded_mb / tot_mb) * 100.0).clamp(0.0, 99.0) as u8;
            disk.progress_pct = Some(pct);
        } else {
            disk.progress_pct = Some(0);
        }
        disk.error = None;
    } else if !disk.ready && mem.error.is_some() {
        disk.error = mem.error.clone();
    }
}

fn build_voice_models_report(
    config_dir: &Path,
    progress_arc: &Arc<Mutex<VoiceModelsProgressMap>>,
) -> Result<VoiceModelsReport, String> {
    let mut report = probe_voice_models(config_dir).map_err(map_err)?;
    if let Ok(guard) = progress_arc.lock() {
        merge_voice_model_progress(&mut report.tts, &guard.tts);
        merge_voice_model_progress(&mut report.asr, &guard.asr);
    }
    Ok(report)
}

#[tauri::command]
async fn cmd_voice_models_status(
    state: tauri::State<'_, SessionState>,
) -> Result<VoiceModelsReport, String> {
    let shared = state.0.clone();
    run_blocking(move || {
        let (config_dir, _cfg, _repo) = load_ctx()?;
        let progress_arc = shared
            .lock()
            .map_err(|_| "session lock poisoned".to_string())?
            .voice_models_progress
            .clone();
        build_voice_models_report(&config_dir, &progress_arc)
    })
    .await
}

#[tauri::command]
async fn cmd_download_voice_model(
    state: tauri::State<'_, SessionState>,
    kind: String,
) -> Result<VoiceModelsReport, String> {
    let model_kind = VoiceModelKind::parse_str(&kind).map_err(map_err)?;
    let shared = state.0.clone();
    run_blocking(move || {
        let (config_dir, _cfg, _repo) = load_ctx()?;
        let progress_arc = shared
            .lock()
            .map_err(|_| "session lock poisoned".to_string())?
            .voice_models_progress
            .clone();

        let should_spawn = {
            let mut pguard = progress_arc
                .lock()
                .map_err(|_| "voice model progress lock poisoned".to_string())?;
            let entry = match model_kind {
                VoiceModelKind::Tts => &mut pguard.tts,
                VoiceModelKind::Asr => &mut pguard.asr,
            };
            if entry.downloading {
                false
            } else {
                entry.downloading = true;
                entry.downloaded_bytes = 0;
                entry.total_bytes = None;
                entry.error = None;
                true
            }
        };

        if should_spawn {
            let cli_equiv = format!("h2t voice models download {}", model_kind.as_str());
            record_gui_log(
                Some(&config_dir),
                "download_voice_model",
                cli_equiv.clone(),
                true,
                format!("Started background download for voice model {}", model_kind.as_str()),
                None,
            );

            let progress_bg = progress_arc.clone();
            let cfg_bg = config_dir.clone();
            std::thread::spawn(move || {
                let res = download_voice_model_sync(model_kind, &cfg_bg, |done, total| {
                    if let Ok(mut g) = progress_bg.lock() {
                        let e = match model_kind {
                            VoiceModelKind::Tts => &mut g.tts,
                            VoiceModelKind::Asr => &mut g.asr,
                        };
                        e.downloaded_bytes = done;
                        if total.is_some() {
                            e.total_bytes = total;
                        }
                    }
                });

                match res {
                    Ok(status) => {
                        if let Ok(mut g) = progress_bg.lock() {
                            let e = match model_kind {
                                VoiceModelKind::Tts => &mut g.tts,
                                VoiceModelKind::Asr => &mut g.asr,
                            };
                            e.downloading = false;
                            e.error = None;
                        }
                        record_gui_log(
                            Some(&cfg_bg),
                            "download_voice_model",
                            cli_equiv,
                            true,
                            format!(
                                "Finished downloading voice model {} ({:.1} MB, ready={})",
                                model_kind.as_str(),
                                status.downloaded_mb,
                                status.ready
                            ),
                            None,
                        );
                    }
                    Err(err) => {
                        let msg = err.to_string();
                        if let Ok(mut g) = progress_bg.lock() {
                            let e = match model_kind {
                                VoiceModelKind::Tts => &mut g.tts,
                                VoiceModelKind::Asr => &mut g.asr,
                            };
                            e.downloading = false;
                            e.error = Some(msg.clone());
                        }
                        record_gui_log(
                            Some(&cfg_bg),
                            "download_voice_model",
                            cli_equiv,
                            false,
                            format!("Failed downloading voice model {}", model_kind.as_str()),
                            Some(&msg),
                        );
                    }
                }
            });
        }

        build_voice_models_report(&config_dir, &progress_arc)
    })
    .await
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
async fn cmd_check_agent_runtime() -> Result<RuntimeCheckReport, String> {
    run_blocking(|| Ok(check_runtimes(None))).await
}

#[tauri::command]
async fn cmd_install_agent_runtime(
    runtime: String,
    yes: bool,
    dry_run: bool,
) -> Result<RuntimeInstallResult, String> {
    run_blocking(move || {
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
    })
    .await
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
async fn cmd_list_releases(
    include_prerelease: Option<bool>,
) -> Result<ReleaseCatalogReport, String> {
    run_blocking(move || {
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
    })
    .await
}

#[tauri::command]
async fn cmd_check_update(include_prerelease: Option<bool>) -> Result<UpdateCheckReport, String> {
    run_blocking(move || {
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
    })
    .await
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
async fn cmd_apply_update(
    app: tauri::AppHandle,
    yes: bool,
    dry_run: bool,
    include_prerelease: Option<bool>,
    launch_handoff: Option<bool>,
    target_version: Option<String>,
    pin_on_downgrade: Option<bool>,
    force: Option<bool>,
) -> Result<UpdateApplyResult, String> {
    let res = run_blocking(move || {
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
        Ok(res)
    })
    .await?;
    maybe_schedule_exit(&app, &res);
    Ok(res)
}

#[tauri::command]
async fn cmd_rollback_update(
    app: tauri::AppHandle,
    yes: bool,
    dry_run: bool,
    launch_handoff: Option<bool>,
    pin_on_downgrade: Option<bool>,
) -> Result<UpdateApplyResult, String> {
    let res = run_blocking(move || {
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
        Ok(res)
    })
    .await?;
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

#[tauri::command]
async fn obs_status(state: tauri::State<'_, SessionState>) -> Result<ObsStatusReport, String> {
    let shared = state.0.clone();
    run_blocking(move || {
        let (_config_dir, cfg, _repo) = load_ctx()?;
        let mut guard = shared.lock().map_err(|_| "session lock poisoned".to_string())?;
        Ok(build_obs_status_report(&mut guard, &cfg))
    })
    .await
}

#[tauri::command]
async fn set_auto_record(
    state: tauri::State<'_, SessionState>,
    enabled: bool,
) -> Result<ObsStatusReport, String> {
    let shared = state.0.clone();
    run_blocking(move || {
        let (config_dir, mut cfg, _repo) = load_ctx()?;
        set_config_key(
            &mut cfg,
            "recording.autoRecord",
            if enabled { "true" } else { "false" },
        )
        .map_err(map_err)?;
        save_config(&config_dir, &cfg).map_err(map_err)?;
        record_gui_log(
            Some(&config_dir),
            "set_auto_record",
            format!("h2t config set recording.autoRecord {enabled}"),
            true,
            format!("Set OBS auto_record={enabled}"),
            None,
        );
        let mut guard = shared.lock().map_err(|_| "session lock poisoned".to_string())?;
        Ok(build_obs_status_report(&mut guard, &cfg))
    })
    .await
}

#[tauri::command]
async fn install_obs(state: tauri::State<'_, SessionState>) -> Result<ObsStatusReport, String> {
    let shared = state.0.clone();
    run_blocking(move || {
        let (config_dir, cfg, _repo) = load_ctx()?;
        let install_arc = {
            let guard = shared.lock().map_err(|_| "session lock poisoned".to_string())?;
            guard.obs_install_state.clone()
        };

        let should_spawn = {
            let mut st = install_arc
                .lock()
                .map_err(|_| "obs install state lock poisoned".to_string())?;
            if st.installing {
                false
            } else {
                st.installing = true;
                st.progress_pct = Some(5);
                st.status_message = Some("Starting OBS Studio installation...".to_string());
                st.error = None;
                true
            }
        };

        if should_spawn {
            record_gui_log(
                Some(&config_dir),
                "install_obs",
                "winget install --id OBSProject.OBSStudio --exact".to_string(),
                true,
                "Started background OBS Studio installation".to_string(),
                None,
            );
            let state_bg = install_arc.clone();
            let cfg_dir_bg = config_dir.clone();
            std::thread::spawn(move || {
                let res = install_obs_sync(|pct, msg| {
                    if let Ok(mut s) = state_bg.lock() {
                        if pct.is_some() {
                            s.progress_pct = pct;
                        }
                        s.status_message = Some(msg.to_string());
                    }
                });
                match res {
                    Ok(det) => {
                        if let Ok(mut s) = state_bg.lock() {
                            s.installing = false;
                            s.progress_pct = Some(100);
                            s.error = None;
                            s.status_message = Some(if det.installed {
                                "OBS Studio installed and detected.".to_string()
                            } else {
                                "OBS installer launched. Complete setup and click Re-detect."
                                    .to_string()
                            });
                        }
                        record_gui_log(
                            Some(&cfg_dir_bg),
                            "install_obs",
                            "winget install --id OBSProject.OBSStudio --exact".to_string(),
                            true,
                            format!("Finished OBS install step (installed={})", det.installed),
                            None,
                        );
                    }
                    Err(err) => {
                        let msg = err.to_string();
                        if let Ok(mut s) = state_bg.lock() {
                            s.installing = false;
                            s.error = Some(msg.clone());
                            s.status_message = None;
                        }
                        record_gui_log(
                            Some(&cfg_dir_bg),
                            "install_obs",
                            "winget install --id OBSProject.OBSStudio --exact".to_string(),
                            false,
                            "OBS Studio installation failed".to_string(),
                            Some(&msg),
                        );
                    }
                }
            });
        }

        let mut guard = shared.lock().map_err(|_| "session lock poisoned".to_string())?;
        Ok(build_obs_status_report(&mut guard, &cfg))
    })
    .await
}

#[tauri::command]
async fn open_obs_download_page() -> Result<(), String> {
    run_blocking(move || h2t_core::obs::open_obs_download_page().map_err(map_err)).await
}

#[tauri::command]
async fn open_obs_output_dir() -> Result<String, String> {
    run_blocking(move || {
        h2t_core::obs::open_obs_output_dir()
            .map(|p| p.to_string_lossy().to_string())
            .map_err(map_err)
    })
    .await
}

#[tauri::command]
async fn obs_stop_recording(
    state: tauri::State<'_, SessionState>,
) -> Result<ObsStatusReport, String> {
    let shared = state.0.clone();
    run_blocking(move || {
        let (config_dir, cfg, _repo) = load_ctx()?;
        let mut guard = shared.lock().map_err(|_| "session lock poisoned".to_string())?;
        stop_obs_recorder_bg(guard.obs_recorder.take(), Some(config_dir));
        Ok(build_obs_status_report(&mut guard, &cfg))
    })
    .await
}

#[cfg_attr(mobile, tauri::mobile_entry_point)]
pub fn run() {
    let app = tauri::Builder::default()
        .manage(SessionState(Arc::new(Mutex::new(SessionInner::default()))))
        .invoke_handler(tauri::generate_handler![
            cmd_detect_env,
            cmd_get_config,
            cmd_set_config_key,
            cmd_set_language,
            cmd_check_launch_readiness,
            cmd_list_room_saves,
            cmd_create_room_save,
            cmd_delete_room_save,
            cmd_get_launcher_logs,
            cmd_plan_host,
            cmd_launch_host,
            cmd_create_lobby,
            cmd_join_room,
            cmd_toggle_room_ready,
            cmd_poll_lobby_status,
            cmd_lobby_steam_action,
            cmd_list_steam_friends,
            cmd_invite_steam_friend,
            cmd_steam_listener_poll,
            cmd_start_lobby_game,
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
            cmd_voice_models_status,
            cmd_download_voice_model,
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
            obs_status,
            set_auto_record,
            install_obs,
            open_obs_download_page,
            open_obs_output_dir,
            obs_stop_recording,
        ])
        .build(tauri::generate_context!())
        .expect("error while building Hades2Together Tauri 2 launcher");

    app.run(|app_handle, event| {
        if let tauri::RunEvent::Exit = event {
            if let Some(state) = app_handle.try_state::<SessionState>() {
                if let Ok(mut guard) = state.0.lock() {
                    if let Some(mut ss) = guard.steam_session.take() {
                        ss.shutdown();
                    }
                    guard.steam_init_error = None;
                    if let Some(mut host_room) = guard.host_room.take() {
                        host_room.stop();
                    }
                    if let Some(mut guest_room) = guard.guest_room.take() {
                        let _ = guest_room.leave();
                    }
                    if let Some(session) = guard.session.as_mut() {
                        let _ = session.stop_all();
                    }
                    if let Some(mut obs_rec) = guard.obs_recorder.take() {
                        if obs_rec.is_running() {
                            let _ = obs_rec.stop_gracefully(Duration::from_secs(10));
                        }
                    }
                    guard.lobby_meta = None;
                    guard.guest_last_snapshot = None;
                }
            }
        }
    });
}
