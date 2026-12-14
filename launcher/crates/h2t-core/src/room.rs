use std::collections::BTreeMap;
use std::fs;
use std::io::Read;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::time::Duration;

use serde::{Deserialize, Serialize};

use crate::agent::AgentPreset;
use crate::config::{ensure_not_saved_games, load_config, DEFAULT_MAX_SESSION_LOGS};
use crate::error::{H2tError, H2tResult};
use crate::runtime::{check_agent_runtime, RuntimeCheckReport};
use crate::session_log::{
    create_session_dir, create_session_dir_in_logs_root, finalize_session_metadata,
    freeze_session_artifacts, record_session_process_exit, record_session_process_spawn,
    SessionConfigSnapshot, SessionCreateOptions, SessionOutcome, SessionProcessEntry,
};
use crate::update::SemVer;
use crate::voice::PlaybackMode;
use crate::HADES2_STEAM_APP_ID;

/// Default initial boot map passed to Hades II's `/DirectLoad=` switch (`F_Opening01`).
/// Brand-new saves (no `h2tsave.cur` / `h2tsave.prev` yet) boot directly into vanilla Night 1
/// (`F_Opening01`, where `RoomData.F_Opening01.GameStart == true`) with zero forced jump to
/// `Hub_PreRun`. Existing saves resolve their saved `map` via `save::inspect_save_boot_map`
/// and boot directly into `/DirectLoad=<saved_map>` (with `StartNewGame` and `H2TSaveRandomInit`
/// safely handling `HubRoomData` maps and zero-flash cold-boot restore).
pub const DEFAULT_BOOT_MAP: &str = "F_Opening01";
pub const DEFAULT_AUTHORITY_STAGGER_MS: u64 = 500;
pub const DEFAULT_CLIENT_BEFORE_AI_STAGGER_MS: u64 = 400;
pub const DEFAULT_LOBBY_POLL_TIMEOUT_MS: u64 = 1500;
pub const DEFAULT_STEAM_ACTION_TIMEOUT_MS: u64 = 2000;
pub const H2T_PLUGIN_DIR_NAME: &str = "MuGdxy-Hades2Together";
pub const LOADER_DLL_NAME: &str = "d3d12.dll";
pub const MOD_CACHE_SUBDIR: &str = "mod-cache";
const MAX_AUTH_WEB_BODY_BYTES: u64 = 1024 * 1024;

/// SDL2 environment variables that disable physical gamepad polling while keeping virtual
/// `SDL_JoystickAttachVirtualEx` gamepads working (D135: isolate authority & AI from host controllers).
pub const SDL_DISABLE_PHYSICAL_GAMEPADS_ENV: &[(&str, &str)] = &[
    ("SDL_XINPUT_ENABLED", "0"),
    ("SDL_DIRECTINPUT_ENABLED", "0"),
    ("SDL_JOYSTICK_HIDAPI", "0"),
    ("SDL_JOYSTICK_WGI", "0"),
    ("SDL_JOYSTICK_RAWINPUT", "0"),
];

fn inject_sdl_physical_gamepad_isolation(env: &mut BTreeMap<String, String>) {
    for (k, v) in SDL_DISABLE_PHYSICAL_GAMEPADS_ENV {
        env.insert((*k).to_string(), (*v).to_string());
    }
}

fn is_valid_boot_map(map: &str) -> bool {
    !map.is_empty() && !map.chars().any(|c| c.is_whitespace() || c.is_control())
}

fn effective_boot_map(boot_map: &str) -> &str {
    let trimmed = boot_map.trim();
    if is_valid_boot_map(trimmed) {
        trimmed
    } else {
        DEFAULT_BOOT_MAP
    }
}

/// Resolves the `/DirectLoad=` boot map for a host launch: explicit `opts.boot_map` first,
/// else `save::inspect_save_boot_map(h2t_save_dir)` if a valid `h2tsave` exists, else
/// `DEFAULT_BOOT_MAP` (`F_Opening01`).
pub fn resolve_host_boot_map(opts: &HostOptions) -> String {
    if let Some(explicit) = opts
        .boot_map
        .as_deref()
        .map(str::trim)
        .filter(|s| is_valid_boot_map(s))
    {
        return explicit.to_string();
    }
    if let Some(save_dir) = opts.h2t_save_dir.as_ref() {
        if let Some(saved_map) = crate::save::inspect_save_boot_map(save_dir)
            .map(|s| s.trim().to_string())
            .filter(|s| is_valid_boot_map(s))
        {
            return saved_map;
        }
    }
    DEFAULT_BOOT_MAP.to_string()
}

fn resolve_optional_lang_arg(language: Option<&str>) -> H2tResult<Option<String>> {
    let Some(raw) = language.map(str::trim).filter(|s| !s.is_empty()) else {
        return Ok(None);
    };
    let normalized = crate::config::validate_game_language(raw)?;
    Ok(Some(format!("/lang={normalized}")))
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "lowercase")]
pub enum ConnectionMode {
    Steam,
    Cloud,
    Lan,
}

impl ConnectionMode {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Steam => "steam",
            Self::Cloud => "cloud",
            Self::Lan => "lan",
        }
    }

    pub fn parse_str(raw: &str) -> H2tResult<Self> {
        match raw.trim().to_ascii_lowercase().as_str() {
            "steam" | "sdr" => Ok(Self::Steam),
            "cloud" | "headless" | "gateway" => Ok(Self::Cloud),
            "lan" | "tcp" | "direct" => Ok(Self::Lan),
            _ => Err(H2tError::validation_field(
                "invalid_mode",
                "mode",
                format!("invalid connection mode {raw:?}; expected steam | cloud | lan"),
            )),
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct ParsedJoinUri {
    pub raw_uri: String,
    pub scheme: String,
    pub mode: ConnectionMode,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub steam_app_id: Option<u32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub lobby_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub host_steam_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub join_code: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub gateway_url: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub host: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub port: Option<u16>,
    pub connect_args: Vec<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct AuthWebBridge {
    pub status_url: String,
    pub cmd_url: String,
    pub invite_cmd: String,
    pub invite_payload: serde_json::Value,
    pub lobby_create_cmd: String,
    pub lobby_create_payload: serde_json::Value,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct InviteBundle {
    pub mode: ConnectionMode,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub steam_uri: Option<String>,
    pub h2t_uri: String,
    pub connect_args: Vec<String>,
    pub auth_web: AuthWebBridge,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct ProcessLaunchSpec {
    pub role: String,
    pub label: String,
    pub executable: PathBuf,
    pub args: Vec<String>,
    pub env: BTreeMap<String, String>,
    pub command_line_preview: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct LaunchPlan {
    pub action: String,
    pub mode: ConnectionMode,
    pub dry_run: bool,
    pub with_client: bool,
    pub with_ai_client: bool,
    pub ai_high_graphics: bool,
    pub ai_audio: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub invite: Option<InviteBundle>,
    pub processes: Vec<ProcessLaunchSpec>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct HostOptions {
    pub mode: ConnectionMode,
    pub ship_dir: PathBuf,
    pub work_dir: PathBuf,
    pub player_port: u16,
    pub web_bind: String,
    pub web_port: u16,
    pub max_players: u8,
    pub with_client: bool,
    pub with_ai_client: bool,
    pub ai_preset_id: String,
    pub ai_high_graphics: bool,
    pub ai_audio: bool,
    pub lobby_id: Option<String>,
    pub host_steam_id: Option<String>,
    pub join_code: Option<String>,
    pub cloud_gateway_url: String,
    pub lan_host: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub save_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub save_name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub h2t_save_dir: Option<PathBuf>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub boot_map: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub language: Option<String>,
    pub dry_run: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct JoinOptions {
    pub mode: ConnectionMode,
    pub ship_dir: PathBuf,
    pub work_dir: PathBuf,
    pub lobby_id: Option<String>,
    pub host_steam_id: Option<String>,
    pub join_code: Option<String>,
    pub gateway_url: Option<String>,
    pub host: Option<String>,
    pub port: u16,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub language: Option<String>,
    pub dry_run: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct AgentLaunchPlan {
    pub preset_id: String,
    pub preset_name: String,
    pub voice_pack_id: String,
    pub costume: String,
    pub tint: String,
    pub ai_high_graphics: bool,
    pub ai_audio: bool,
    pub inject_world_lore: bool,
    pub game_client: ProcessLaunchSpec,
    pub agent_runner: ProcessLaunchSpec,
}

pub fn validate_numeric_id(value: &str, field: &str) -> H2tResult<String> {
    let trimmed = value.trim();
    if trimmed.len() < 5
        || trimmed.len() > 20
        || !trimmed.bytes().all(|b| b.is_ascii_digit())
        || trimmed.starts_with('0')
    {
        return Err(H2tError::validation_field(
            "invalid_numeric_id",
            field,
            format!("{field} {value:?} must be 5..=20 digits without leading zero"),
        ));
    }
    Ok(trimmed.to_string())
}

pub fn validate_join_code(code: &str) -> H2tResult<String> {
    let trimmed = code.trim();
    if trimmed.len() < 4
        || trimmed.len() > 32
        || !trimmed
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
    {
        return Err(H2tError::validation_field(
            "invalid_join_code",
            "joinCode",
            format!("joinCode {code:?} must be 4..=32 ASCII [A-Za-z0-9_-]"),
        ));
    }
    Ok(trimmed.to_string())
}

pub fn build_steam_join_uri(lobby_id: &str, host_steam_id: Option<&str>) -> H2tResult<String> {
    let lobby = validate_numeric_id(lobby_id, "lobbyId")?;
    if let Some(host) = host_steam_id.filter(|s| !s.trim().is_empty()) {
        let host_id = validate_numeric_id(host, "hostSteamId")?;
        Ok(format!(
            "steam://joinlobby/{HADES2_STEAM_APP_ID}/{lobby}/{host_id}"
        ))
    } else {
        Ok(format!("steam://joinlobby/{HADES2_STEAM_APP_ID}/{lobby}"))
    }
}

pub fn build_auth_web_bridge(web_bind: &str, web_port: u16, lobby_type: &str) -> AuthWebBridge {
    let status_url = format!("http://{web_bind}:{web_port}/api/status");
    let cmd_url = format!("http://{web_bind}:{web_port}/api/cmd");
    let invite_cmd = "steam invite".to_string();
    let lobby_create_cmd = format!("steam host {lobby_type}");
    AuthWebBridge {
        status_url,
        cmd_url,
        invite_payload: serde_json::json!({ "cmd": invite_cmd }),
        invite_cmd,
        lobby_create_payload: serde_json::json!({ "cmd": lobby_create_cmd }),
        lobby_create_cmd,
    }
}

pub fn build_invite_bundle(
    mode: ConnectionMode,
    lobby_id: Option<&str>,
    host_steam_id: Option<&str>,
    join_code: Option<&str>,
    gateway_url: Option<&str>,
    lan_host: &str,
    port: u16,
    web_bind: &str,
    web_port: u16,
) -> H2tResult<InviteBundle> {
    let auth_web = build_auth_web_bridge(web_bind, web_port, "friends_only");
    match mode {
        ConnectionMode::Steam => {
            let lobby = validate_numeric_id(
                lobby_id.ok_or_else(|| {
                    H2tError::validation_field(
                        "missing_lobby_id",
                        "lobbyId",
                        "Steam mode invite requires --lobby-id",
                    )
                })?,
                "lobbyId",
            )?;
            let host = match host_steam_id.filter(|s| !s.trim().is_empty()) {
                Some(h) => Some(validate_numeric_id(h, "hostSteamId")?),
                None => None,
            };
            let steam_uri = build_steam_join_uri(&lobby, host.as_deref())?;
            let h2t_uri = match &host {
                Some(h) => format!("h2t://join?mode=steam&lobby={lobby}&host={h}&vport={port}"),
                None => format!("h2t://join?mode=steam&lobby={lobby}&vport={port}"),
            };
            Ok(InviteBundle {
                mode,
                steam_uri: Some(steam_uri),
                h2t_uri,
                connect_args: vec!["+connect_lobby".to_string(), lobby],
                auth_web,
            })
        }
        ConnectionMode::Cloud => {
            let code = validate_join_code(join_code.ok_or_else(|| {
                H2tError::validation_field(
                    "missing_join_code",
                    "joinCode",
                    "Cloud mode invite requires --join-code",
                )
            })?)?;
            let gw = gateway_url.unwrap_or("https://cloud.hades2together.dev");
            let encoded_gw = percent_encode_query_value(gw);
            let h2t_uri = format!("h2t://join?mode=cloud&code={code}&gateway={encoded_gw}");
            Ok(InviteBundle {
                mode,
                steam_uri: None,
                h2t_uri,
                connect_args: vec![format!("+h2t_cloud_code={code}")],
                auth_web,
            })
        }
        ConnectionMode::Lan => {
            if lan_host.trim().is_empty()
                || lan_host.chars().any(|c| c.is_whitespace() || c.is_control())
            {
                return Err(H2tError::validation_field(
                    "invalid_host",
                    "host",
                    "LAN mode invite requires a valid --host",
                ));
            }
            let h2t_uri = format!("h2t://join?mode=lan&host={}&port={port}", lan_host.trim());
            Ok(InviteBundle {
                mode,
                steam_uri: None,
                h2t_uri,
                connect_args: vec![format!("+h2t_connect={}:{port}", lan_host.trim())],
                auth_web,
            })
        }
    }
}

/// Parses `steam://joinlobby/1145350/<lobbyId>[/<hostSteamId>]` and `h2t://join?...` URIs.
pub fn parse_join_uri(raw: &str) -> H2tResult<ParsedJoinUri> {
    let trimmed = raw.trim();
    if trimmed.is_empty() || trimmed.chars().any(|c| c.is_control() || c.is_whitespace()) {
        return Err(H2tError::validation(
            "invalid_uri",
            "URI must be non-empty without whitespace or control chars",
        ));
    }

    if let Some(rest) = trimmed.strip_prefix("steam://joinlobby/") {
        let parts: Vec<&str> = rest.split('/').filter(|s| !s.is_empty()).collect();
        if parts.len() < 2 || parts.len() > 3 {
            return Err(H2tError::validation(
                "invalid_steam_uri",
                "expected steam://joinlobby/1145350/<lobbyId>[/<hostSteamId>]",
            ));
        }
        let app_id: u32 = parts[0].parse().map_err(|_| {
            H2tError::validation("invalid_app_id", format!("invalid Steam AppID {:?}", parts[0]))
        })?;
        if app_id != HADES2_STEAM_APP_ID {
            return Err(H2tError::validation(
                "wrong_steam_app_id",
                format!(
                    "expected Hades II Steam AppID {HADES2_STEAM_APP_ID}, got {app_id}"
                ),
            ));
        }
        let lobby_id = validate_numeric_id(parts[1], "lobbyId")?;
        let host_steam_id = if parts.len() == 3 {
            Some(validate_numeric_id(parts[2], "hostSteamId")?)
        } else {
            None
        };
        return Ok(ParsedJoinUri {
            raw_uri: trimmed.to_string(),
            scheme: "steam".to_string(),
            mode: ConnectionMode::Steam,
            steam_app_id: Some(app_id),
            lobby_id: Some(lobby_id.clone()),
            host_steam_id,
            join_code: None,
            gateway_url: None,
            host: None,
            port: None,
            connect_args: vec!["+connect_lobby".to_string(), lobby_id],
        });
    }

    if trimmed.starts_with("h2t://room?") {
        let parsed = crate::lobby::parse_room_uri(trimmed)?;
        return Ok(ParsedJoinUri {
            raw_uri: parsed.raw_uri,
            scheme: "h2t-room".to_string(),
            mode: ConnectionMode::Lan,
            steam_app_id: None,
            lobby_id: None,
            host_steam_id: None,
            join_code: Some(parsed.room_id.clone()),
            gateway_url: Some(parsed.base_url),
            host: Some(parsed.host.clone()),
            port: Some(parsed.port),
            connect_args: vec![format!("+h2t_room={}:{}", parsed.host, parsed.port)],
        });
    }

    if let Some(rest) = trimmed.strip_prefix("h2t://join?") {
        let params = parse_query_params(rest);
        let mode_raw = params.get("mode").map(String::as_str).unwrap_or("steam");
        let mode = ConnectionMode::parse_str(mode_raw)?;
        return match mode {
            ConnectionMode::Steam => {
                let lobby = validate_numeric_id(
                    params.get("lobby").map(String::as_str).ok_or_else(|| {
                        H2tError::validation_field(
                            "missing_lobby_id",
                            "lobby",
                            "h2t://join?mode=steam requires lobby=<lobbyId>",
                        )
                    })?,
                    "lobby",
                )?;
                let host = match params.get("host") {
                    Some(h) if !h.is_empty() => Some(validate_numeric_id(h, "host")?),
                    _ => None,
                };
                let port = match params.get("vport").or_else(|| params.get("port")) {
                    Some(p) => Some(p.parse::<u16>().map_err(|_| {
                        H2tError::validation_field("invalid_port", "vport", format!("invalid port {p:?}"))
                    })?),
                    None => Some(27780),
                };
                Ok(ParsedJoinUri {
                    raw_uri: trimmed.to_string(),
                    scheme: "h2t".to_string(),
                    mode,
                    steam_app_id: Some(HADES2_STEAM_APP_ID),
                    lobby_id: Some(lobby.clone()),
                    host_steam_id: host,
                    join_code: None,
                    gateway_url: None,
                    host: None,
                    port,
                    connect_args: vec!["+connect_lobby".to_string(), lobby],
                })
            }
            ConnectionMode::Cloud => {
                let code = validate_join_code(
                    params.get("code").map(String::as_str).ok_or_else(|| {
                        H2tError::validation_field(
                            "missing_join_code",
                            "code",
                            "h2t://join?mode=cloud requires code=<joinCode>",
                        )
                    })?,
                )?;
                let gateway_url = params.get("gateway").cloned();
                Ok(ParsedJoinUri {
                    raw_uri: trimmed.to_string(),
                    scheme: "h2t".to_string(),
                    mode,
                    steam_app_id: None,
                    lobby_id: None,
                    host_steam_id: None,
                    join_code: Some(code.clone()),
                    gateway_url,
                    host: None,
                    port: None,
                    connect_args: vec![format!("+h2t_cloud_code={code}")],
                })
            }
            ConnectionMode::Lan => {
                let host = params
                    .get("host")
                    .filter(|h| !h.is_empty())
                    .cloned()
                    .ok_or_else(|| {
                        H2tError::validation_field(
                            "missing_host",
                            "host",
                            "h2t://join?mode=lan requires host=<ip>",
                        )
                    })?;
                let port = match params.get("port") {
                    Some(p) => p.parse::<u16>().map_err(|_| {
                        H2tError::validation_field("invalid_port", "port", format!("invalid port {p:?}"))
                    })?,
                    None => 27780,
                };
                Ok(ParsedJoinUri {
                    raw_uri: trimmed.to_string(),
                    scheme: "h2t".to_string(),
                    mode,
                    steam_app_id: None,
                    lobby_id: None,
                    host_steam_id: None,
                    join_code: None,
                    gateway_url: None,
                    host: Some(host.clone()),
                    port: Some(port),
                    connect_args: vec![format!("+h2t_connect={host}:{port}")],
                })
            }
        };
    }

    Err(H2tError::validation(
        "unsupported_uri_scheme",
        format!(
            "unsupported URI {trimmed:?}; expected h2t://room?..., steam://joinlobby/1145350/..., or h2t://join?..."
        ),
    ))
}

fn parse_query_params(qs: &str) -> BTreeMap<String, String> {
    let mut map = BTreeMap::new();
    for pair in qs.split('&') {
        if let Some((k, v)) = pair.split_once('=') {
            map.insert(percent_decode(k), percent_decode(v));
        }
    }
    map
}

fn percent_encode_query_value(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for b in s.bytes() {
        if b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.' | b'~') {
            out.push(b as char);
        } else {
            out.push_str(&format!("%{:02X}", b));
        }
    }
    out
}

fn percent_decode(s: &str) -> String {
    let bytes = s.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' && i + 2 < bytes.len() {
            if let (Ok(hi), Ok(lo)) = (
                u8::from_str_radix(std::str::from_utf8(&bytes[i + 1..i + 2]).unwrap_or(""), 16),
                u8::from_str_radix(std::str::from_utf8(&bytes[i + 2..i + 3]).unwrap_or(""), 16),
            ) {
                out.push((hi << 4) | lo);
                i += 3;
                continue;
            }
        }
        out.push(if bytes[i] == b'+' { b' ' } else { bytes[i] });
        i += 1;
    }
    String::from_utf8_lossy(&out).to_string()
}

/// D111/D135 headless authority CLI switches with configurable `/DirectLoad=<boot_map>`.
pub fn build_headless_authority_args_with_map(
    target_fps: u16,
    max_worker_threads: u8,
    boot_map: &str,
) -> Vec<String> {
    let map = effective_boot_map(boot_map);
    vec![
        "/windowed".into(),
        "/NoBorder=true".into(),
        "/X=320".into(),
        "/Y=180".into(),
        "/WindowX=320".into(),
        "/WindowY=180".into(),
        "/VSync=false".into(),
        format!("/FpsLimit={target_fps}"),
        "/RequireFocusToUpdate=false".into(),
        "/DisableAudio=true".into(),
        "/MSAA=false".into(),
        "/AllowSaveLoad=false".into(),
        format!("/DirectLoad={map}"),
        "/DirectLoadShell=false".into(),
        "/AutoAdvanceNarration=true".into(),
        "/EnableCloudSaves=false".into(),
        "/UseAnalytics=false".into(),
        "/CheckForCrashReports=false".into(),
        "/AssetErrorAsserts=false".into(),
        "/ShowSaveErrors=false".into(),
        "/ShowLogFileError=false".into(),
        format!("/MaxWorkerThreads={max_worker_threads}"),
        "/alternateloglocation=true".into(),
    ]
}

/// D111 headless authority CLI switches (defaults to `DEFAULT_BOOT_MAP`).
pub fn build_headless_authority_args(target_fps: u16, max_worker_threads: u8) -> Vec<String> {
    build_headless_authority_args_with_map(target_fps, max_worker_threads, DEFAULT_BOOT_MAP)
}

/// Human foreground player client CLI switches with configurable `/DirectLoad=<boot_map>`
/// (full graphics, full audio, and normal narrative presentation).
pub fn build_human_client_args_with_map(
    extra_connect_args: &[String],
    boot_map: &str,
) -> Vec<String> {
    let map = effective_boot_map(boot_map);
    let mut args = vec![
        "/windowed".into(),
        "/RequireFocusToUpdate=false".into(),
        "/AllowSaveLoad=false".into(),
        format!("/DirectLoad={map}"),
        "/DirectLoadShell=false".into(),
        "/EnableCloudSaves=false".into(),
        "/UseAnalytics=false".into(),
        "/CheckForCrashReports=false".into(),
        "/AssetErrorAsserts=false".into(),
        "/ShowSaveErrors=false".into(),
        "/ShowLogFileError=false".into(),
        "/alternateloglocation=true".into(),
    ];
    args.extend(extra_connect_args.iter().cloned());
    args
}

/// Human foreground player client CLI switches (defaults to `DEFAULT_BOOT_MAP`).
pub fn build_human_client_args(extra_connect_args: &[String]) -> Vec<String> {
    build_human_client_args_with_map(extra_connect_args, DEFAULT_BOOT_MAP)
}

/// AI teammate guest client CLI switches with configurable `/DirectLoad=<boot_map>`.
pub fn build_ai_client_args_with_map(
    ai_high_graphics: bool,
    ai_audio: bool,
    extra_connect_args: &[String],
    boot_map: &str,
) -> Vec<String> {
    let map = effective_boot_map(boot_map);
    let mut args = vec![
        "/windowed".to_string(),
        "/NoBorder=true".to_string(),
        "/RequireFocusToUpdate=false".to_string(),
        "/AllowSaveLoad=false".to_string(),
        format!("/DirectLoad={map}"),
        "/DirectLoadShell=false".to_string(),
        "/AutoAdvanceNarration=true".to_string(),
        "/EnableCloudSaves=false".to_string(),
        "/UseAnalytics=false".to_string(),
        "/CheckForCrashReports=false".to_string(),
        "/AssetErrorAsserts=false".to_string(),
        "/ShowSaveErrors=false".to_string(),
        "/ShowLogFileError=false".to_string(),
        "/alternateloglocation=true".to_string(),
    ];

    if ai_high_graphics {
        args.extend([
            "/UseLowResAssets=false".to_string(),
            "/AutoDetectLowResAssets=false".to_string(),
            "/MSAA=true".to_string(),
            "/DrawBloom=true".to_string(),
            "/DrawLights=true".to_string(),
            "/FpsLimit=60".to_string(),
        ]);
    } else {
        args.extend([
            "/UseLowResAssets=true".to_string(),
            "/AutoDetectLowResAssets=false".to_string(),
            "/MSAA=false".to_string(),
            "/DrawBloom=false".to_string(),
            "/DrawBlur=false".to_string(),
            "/DrawLights=false".to_string(),
            "/LightAndShadowEffect=false".to_string(),
            "/VSync=false".to_string(),
            "/FpsLimit=30".to_string(),
            "/DisableBinks=true".to_string(),
            "/X=960".to_string(),
            "/Y=540".to_string(),
            "/WindowX=960".to_string(),
            "/WindowY=540".to_string(),
        ]);
    }

    if ai_audio {
        args.push("/DisableAudio=false".to_string());
    } else {
        args.push("/DisableAudio=true".to_string());
    }

    args.extend(extra_connect_args.iter().cloned());
    args
}

/// AI teammate guest client CLI switches (defaults to `DEFAULT_BOOT_MAP`).
///
/// Default (`ai_high_graphics = false`, `ai_audio = false`): low-VRAM graphics +
/// `/DisableAudio=true` muted mode.
/// Streamer mode (`--ai-high-graphics` and/or `--ai-audio`): switches independently to
/// high-resolution rendering and/or `/DisableAudio=false`.
pub fn build_ai_client_args(
    ai_high_graphics: bool,
    ai_audio: bool,
    extra_connect_args: &[String],
) -> Vec<String> {
    build_ai_client_args_with_map(ai_high_graphics, ai_audio, extra_connect_args, DEFAULT_BOOT_MAP)
}

pub fn format_command_preview(exe: &PathBuf, args: &[String]) -> String {
    let mut parts = Vec::with_capacity(args.len() + 1);
    let exe_str = exe.to_string_lossy();
    if exe_str.contains(' ') {
        parts.push(format!("\"{exe_str}\""));
    } else {
        parts.push(exe_str.to_string());
    }
    for a in args {
        if a.contains(' ') {
            parts.push(format!("\"{a}\""));
        } else {
            parts.push(a.clone());
        }
    }
    parts.join(" ")
}

/// Builds a complete host launch plan: headless authority + optional `-WithClient` + optional AI guest.
pub fn plan_host(opts: &HostOptions) -> H2tResult<LaunchPlan> {
    ensure_not_saved_games(&opts.work_dir)?;
    let exe = opts.ship_dir.join("Hades2.exe");

    let mut processes = Vec::new();

    // 1. Headless authority process
    let effective_map = resolve_host_boot_map(opts);
    let lang_arg = resolve_optional_lang_arg(opts.language.as_deref())?;
    let mut auth_args = build_headless_authority_args_with_map(60, 2, &effective_map);
    if let Some(arg) = lang_arg {
        auth_args.push(arg);
    }
    let mut auth_env = BTreeMap::new();
    auth_env.insert("H2T_BOOT_MAP".into(), effective_map);
    auth_env.insert("SteamAppId".into(), HADES2_STEAM_APP_ID.to_string());
    auth_env.insert("H2T_ROLE".into(), "serve".into());
    // H6 mutex isolation: rewrites Local\sg_Hades II -> Local\sg_Hades II_authority in unified d3d12.dll
    // so running headless authority + foreground player client on the same PC never triggers single-instance refusal.
    auth_env.insert("H2T_INSTANCE_ID".into(), "authority".into());
    auth_env.insert("rom_enabled".into(), "true".into());
    auth_env.insert("H2T_HEADLESS".into(), "1".into());
    auth_env.insert("H2T_HEADLESS_ALLOW_WARP".into(), "1".into());
    auth_env.insert("H2T_HEADLESS_NO_MINIMIZE_PAUSE".into(), "1".into());
    // H3/H4/H5 must be explicitly disabled (H2T_HEADLESS=1 enables them by default unless set to 0);
    // H1+H2+320x180+SW_HIDE is the 15-chapter verified 60 FPS headless configuration.
    auth_env.insert("H2T_HEADLESS_APP_UPDATE_PUMP".into(), "0".into());
    auth_env.insert("H2T_HEADLESS_NULL_RENDER".into(), "0".into());
    auth_env.insert("H2T_HEADLESS_NULL_TEXTURE".into(), "0".into());
    auth_env.insert("H2T_HEADLESS_TARGET_FPS".into(), "60".into());
    auth_env.insert("H2T_PLAYER_PORT".into(), opts.player_port.to_string());
    auth_env.insert("H2T_WEB_BIND".into(), opts.web_bind.clone());
    auth_env.insert("H2T_WEB_PORT".into(), opts.web_port.to_string());
    auth_env.insert("H2T_MAX_PLAYERS".into(), opts.max_players.to_string());
    auth_env.insert("H2T_TRANSPORT".into(), opts.mode.as_str().into());
    auth_env.insert(
        "H2T_SAVED_GAMES_DIR".into(),
        opts.work_dir
            .join("authority")
            .join("SavedGames")
            .to_string_lossy()
            .to_string(),
    );
    if let Some(save_dir) = opts.h2t_save_dir.as_ref() {
        ensure_not_saved_games(save_dir)?;
        auth_env.insert("H2T_SAVE_DIR".into(), save_dir.to_string_lossy().to_string());
    }
    if let Some(save_id) = opts
        .save_id
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        auth_env.insert("H2T_SAVE_ID".into(), save_id.to_string());
    }
    inject_sdl_physical_gamepad_isolation(&mut auth_env);

    processes.push(ProcessLaunchSpec {
        role: "authority".into(),
        label: "Background Headless Authority (D111)".into(),
        executable: exe.clone(),
        command_line_preview: format_command_preview(&exe, &auth_args),
        args: auth_args,
        env: auth_env,
    });

    // Optional invite bundle if sufficient identifiers are available
    let invite = match opts.mode {
        ConnectionMode::Steam => {
            if let Some(lid) = opts.lobby_id.as_deref() {
                Some(build_invite_bundle(
                    ConnectionMode::Steam,
                    Some(lid),
                    opts.host_steam_id.as_deref(),
                    None,
                    None,
                    &opts.lan_host,
                    opts.player_port,
                    &opts.web_bind,
                    opts.web_port,
                )?)
            } else {
                None
            }
        }
        ConnectionMode::Cloud => {
            if let Some(code) = opts.join_code.as_deref() {
                Some(build_invite_bundle(
                    ConnectionMode::Cloud,
                    None,
                    None,
                    Some(code),
                    Some(&opts.cloud_gateway_url),
                    &opts.lan_host,
                    opts.player_port,
                    &opts.web_bind,
                    opts.web_port,
                )?)
            } else {
                None
            }
        }
        ConnectionMode::Lan => Some(build_invite_bundle(
            ConnectionMode::Lan,
            None,
            None,
            None,
            None,
            &opts.lan_host,
            opts.player_port,
            &opts.web_bind,
            opts.web_port,
        )?),
    };

    // 2. Local human player client (-WithClient) + optional AI teammate guest client
    let client_procs = plan_lobby_client_processes(opts, None)?;
    processes.extend(client_procs);

    Ok(LaunchPlan {
        action: "host".into(),
        mode: opts.mode,
        dry_run: opts.dry_run,
        with_client: opts.with_client,
        with_ai_client: opts.with_ai_client,
        ai_high_graphics: opts.ai_high_graphics,
        ai_audio: opts.ai_audio,
        invite,
        processes,
    })
}

/// Plans only the foreground local human player client (and optional AI teammate) processes
/// for an already-created lobby, without creating an `authority` process.
///
/// Reused by both `plan_host` (one-shot launch) and Stage 2 of two-stage lobby launch
/// (`RunningSession::append_specs`).
pub fn plan_lobby_client_processes(
    opts: &HostOptions,
    live_lobby_id: Option<&str>,
) -> H2tResult<Vec<ProcessLaunchSpec>> {
    ensure_not_saved_games(&opts.work_dir)?;
    let exe = opts.ship_dir.join("Hades2.exe");
    let effective_lobby_id = live_lobby_id
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .or_else(|| opts.lobby_id.as_deref().map(str::trim).filter(|s| !s.is_empty()));

    let mut processes = Vec::new();

    let effective_map = resolve_host_boot_map(opts);
    let lang_arg = resolve_optional_lang_arg(opts.language.as_deref())?;

    if opts.with_client {
        let connect_args = match (&opts.mode, effective_lobby_id) {
            (ConnectionMode::Steam, Some(lid)) => vec!["+connect_lobby".into(), lid.to_string()],
            _ => vec![format!("+h2t_connect=127.0.0.1:{}", opts.player_port)],
        };
        let mut client_args = build_human_client_args_with_map(&connect_args, &effective_map);
        if let Some(arg) = &lang_arg {
            client_args.push(arg.clone());
        }
        let mut client_env = BTreeMap::new();
        client_env.insert("SteamAppId".into(), HADES2_STEAM_APP_ID.to_string());
        client_env.insert("H2T_ROLE".into(), "play".into());
        client_env.insert("H2T_INSTANCE_ID".into(), "client-host".into());
        client_env.insert("rom_enabled".into(), "true".into());
        client_env.insert("H2T_HEADLESS".into(), "0".into());
        client_env.insert("H2T_HEADLESS_ALLOW_WARP".into(), "0".into());
        client_env.insert("H2T_HEADLESS_NO_MINIMIZE_PAUSE".into(), "0".into());
        client_env.insert("H2T_HEADLESS_APP_UPDATE_PUMP".into(), "0".into());
        client_env.insert("H2T_HEADLESS_NULL_RENDER".into(), "0".into());
        client_env.insert("H2T_HEADLESS_NULL_TEXTURE".into(), "0".into());
        client_env.insert(
            "H2T_CONNECT_TARGET".into(),
            format!("127.0.0.1:{}", opts.player_port),
        );
        if opts.mode == ConnectionMode::Steam {
            if let Some(lid) = effective_lobby_id {
                client_env.insert("H2T_STEAM_LOBBY_ID".into(), lid.to_string());
            }
        }
        client_env.insert(
            "H2T_SAVED_GAMES_DIR".into(),
            opts.work_dir
                .join("client-host")
                .join("SavedGames")
                .to_string_lossy()
                .to_string(),
        );
        processes.push(ProcessLaunchSpec {
            role: "client".into(),
            label: "Local Foreground Player Client (-WithClient)".into(),
            executable: exe.clone(),
            command_line_preview: format_command_preview(&exe, &client_args),
            args: client_args,
            env: client_env,
        });
    }

    if opts.with_ai_client {
        let ai_connect = vec![format!("+h2t_connect=127.0.0.1:{}", opts.player_port)];
        let mut ai_args = build_ai_client_args_with_map(
            opts.ai_high_graphics,
            opts.ai_audio,
            &ai_connect,
            &effective_map,
        );
        if let Some(arg) = &lang_arg {
            ai_args.push(arg.clone());
        }
        let mut ai_env = BTreeMap::new();
        ai_env.insert("SteamAppId".into(), HADES2_STEAM_APP_ID.to_string());
        ai_env.insert("H2T_ROLE".into(), "play".into());
        ai_env.insert("H2T_INSTANCE_ID".into(), "ai-guest".into());
        ai_env.insert("rom_enabled".into(), "true".into());
        ai_env.insert("H2T_HEADLESS".into(), "0".into());
        ai_env.insert("H2T_HEADLESS_ALLOW_WARP".into(), "0".into());
        ai_env.insert("H2T_HEADLESS_NO_MINIMIZE_PAUSE".into(), "1".into());
        ai_env.insert("H2T_HEADLESS_APP_UPDATE_PUMP".into(), "0".into());
        ai_env.insert("H2T_HEADLESS_NULL_RENDER".into(), "0".into());
        ai_env.insert("H2T_HEADLESS_NULL_TEXTURE".into(), "0".into());
        ai_env.insert("H2T_AI_CLIENT".into(), "1".into());
        ai_env.insert("H2T_AI_PRESET".into(), opts.ai_preset_id.clone());
        ai_env.insert(
            "H2T_AI_GRAPHICS".into(),
            if opts.ai_high_graphics { "high" } else { "low" }.into(),
        );
        ai_env.insert(
            "H2T_AI_AUDIO".into(),
            if opts.ai_audio { "on" } else { "muted" }.into(),
        );
        ai_env.insert(
            "H2T_SAVED_GAMES_DIR".into(),
            opts.work_dir
                .join("client-ai")
                .join("SavedGames")
                .to_string_lossy()
                .to_string(),
        );
        inject_sdl_physical_gamepad_isolation(&mut ai_env);

        let mode_label = match (opts.ai_high_graphics, opts.ai_audio) {
            (false, false) => "AI Teammate Guest (Low-VRAM + Muted Default)",
            (true, true) => "AI Teammate Guest (Streamer High-Graphics + Audio)",
            (true, false) => "AI Teammate Guest (High-Graphics + Muted)",
            (false, true) => "AI Teammate Guest (Low-VRAM + Audio)",
        };

        processes.push(ProcessLaunchSpec {
            role: "ai_client".into(),
            label: mode_label.into(),
            executable: exe.clone(),
            command_line_preview: format_command_preview(&exe, &ai_args),
            args: ai_args,
            env: ai_env,
        });
    }

    Ok(processes)
}

/// Builds a guest join launch plan for Steam, Cloud, or LAN modes.
pub fn plan_join(opts: &JoinOptions) -> H2tResult<LaunchPlan> {
    ensure_not_saved_games(&opts.work_dir)?;
    let exe = opts.ship_dir.join("Hades2.exe");
    let mut env = BTreeMap::new();
    env.insert("SteamAppId".into(), HADES2_STEAM_APP_ID.to_string());
    env.insert("H2T_ROLE".into(), "play".into());
    env.insert("H2T_INSTANCE_ID".into(), "client-guest".into());
    env.insert("rom_enabled".into(), "true".into());
    env.insert("H2T_HEADLESS".into(), "0".into());
    env.insert("H2T_HEADLESS_ALLOW_WARP".into(), "0".into());
    env.insert("H2T_HEADLESS_NO_MINIMIZE_PAUSE".into(), "0".into());
    env.insert("H2T_HEADLESS_APP_UPDATE_PUMP".into(), "0".into());
    env.insert("H2T_HEADLESS_NULL_RENDER".into(), "0".into());
    env.insert("H2T_HEADLESS_NULL_TEXTURE".into(), "0".into());
    env.insert("H2T_TRANSPORT".into(), opts.mode.as_str().into());
    env.insert(
        "H2T_SAVED_GAMES_DIR".into(),
        opts.work_dir
            .join("client-guest")
            .join("SavedGames")
            .to_string_lossy()
            .to_string(),
    );

    let extra_args = match opts.mode {
        ConnectionMode::Steam => {
            let lobby = validate_numeric_id(
                opts.lobby_id.as_deref().ok_or_else(|| {
                    H2tError::validation_field(
                        "missing_lobby_id",
                        "lobbyId",
                        "Steam join requires --lobby-id or --uri steam://joinlobby/...",
                    )
                })?,
                "lobbyId",
            )?;
            env.insert("H2T_STEAM_LOBBY_ID".into(), lobby.clone());
            if let Some(h) = opts.host_steam_id.as_deref() {
                let valid = validate_numeric_id(h, "hostSteamId")?;
                env.insert("H2T_HOST_STEAM_ID".into(), valid);
            }
            vec!["+connect_lobby".into(), lobby]
        }
        ConnectionMode::Cloud => {
            let code = validate_join_code(opts.join_code.as_deref().ok_or_else(|| {
                H2tError::validation_field(
                    "missing_join_code",
                    "joinCode",
                    "Cloud join requires --join-code or --uri h2t://join?mode=cloud&code=...",
                )
            })?)?;
            env.insert("H2T_CLOUD_JOIN_CODE".into(), code.clone());
            if let Some(gw) = opts.gateway_url.as_deref() {
                env.insert("H2T_CLOUD_GATEWAY".into(), gw.to_string());
            }
            vec![format!("+h2t_cloud_code={code}")]
        }
        ConnectionMode::Lan => {
            let host = opts
                .host
                .as_deref()
                .filter(|s| !s.trim().is_empty())
                .ok_or_else(|| {
                    H2tError::validation_field(
                        "missing_host",
                        "host",
                        "LAN join requires --host <ip> (or --uri h2t://join?mode=lan&host=...)",
                    )
                })?;
            env.insert("H2T_CONNECT_TARGET".into(), format!("{host}:{}", opts.port));
            vec![format!("+h2t_connect={host}:{}", opts.port)]
        }
    };

    let lang_arg = resolve_optional_lang_arg(opts.language.as_deref())?;
    let mut args = build_human_client_args(&extra_args);
    if let Some(arg) = lang_arg {
        args.push(arg);
    }
    let proc_spec = ProcessLaunchSpec {
        role: "client".into(),
        label: format!("Hades II Guest Client ({})", opts.mode.as_str()),
        executable: exe.clone(),
        command_line_preview: format_command_preview(&exe, &args),
        args,
        env,
    };

    Ok(LaunchPlan {
        action: "join".into(),
        mode: opts.mode,
        dry_run: opts.dry_run,
        with_client: true,
        with_ai_client: false,
        ai_high_graphics: false,
        ai_audio: false,
        invite: None,
        processes: vec![proc_spec],
    })
}

/// Builds the full launch plan for an AI teammate (game client + dual-brain runner).
#[allow(clippy::too_many_arguments)]
pub fn build_agent_launch_plan(
    preset: &AgentPreset,
    ship_dir: &PathBuf,
    repo_dir: &PathBuf,
    work_dir: &PathBuf,
    voice_pack_id: &str,
    costume: &str,
    tint: &str,
    memory_dir: Option<&PathBuf>,
    host: &str,
    port: u16,
    ai_high_graphics: bool,
    ai_audio: bool,
) -> H2tResult<AgentLaunchPlan> {
    ensure_not_saved_games(work_dir)?;
    if let Some(m) = memory_dir {
        ensure_not_saved_games(m)?;
    }

    let game_exe = ship_dir.join("Hades2.exe");
    let connect = vec![format!("+h2t_connect={host}:{port}")];
    let game_args = build_ai_client_args(ai_high_graphics, ai_audio, &connect);
    let mut game_env = BTreeMap::new();
    game_env.insert("SteamAppId".into(), HADES2_STEAM_APP_ID.to_string());
    game_env.insert("H2T_ROLE".into(), "play".into());
    game_env.insert("H2T_HEADLESS".into(), "0".into());
    game_env.insert("H2T_AI_CLIENT".into(), "1".into());
    game_env.insert("H2T_AI_PRESET".into(), preset.id.clone());
    game_env.insert("H2T_COSTUME".into(), costume.to_string());
    game_env.insert("H2T_TINT".into(), tint.to_string());
    game_env.insert(
        "H2T_SAVED_GAMES_DIR".into(),
        work_dir
            .join("client-ai")
            .join("SavedGames")
            .to_string_lossy()
            .to_string(),
    );
    inject_sdl_physical_gamepad_isolation(&mut game_env);

    let game_client = ProcessLaunchSpec {
        role: "ai_client".into(),
        label: if ai_high_graphics || ai_audio {
            "AI Guest Game Window (Streamer Override)".into()
        } else {
            "AI Guest Game Window (Low-VRAM + Muted Default)".into()
        },
        executable: game_exe.clone(),
        command_line_preview: format_command_preview(&game_exe, &game_args),
        args: game_args,
        env: game_env,
    };

    let agent_bridge_dir = work_dir
        .join("instances")
        .join("ai-guest")
        .join("AgentBridge");
    ensure_not_saved_games(&agent_bridge_dir)?;

    let runtime_report = check_agent_runtime();
    let py_exe = find_python_executable().unwrap_or_else(|| PathBuf::from("python"));
    let runner_script = repo_dir.join("tools").join("player").join("run_dual_brain.py");
    let party_voice_url = format!("http://127.0.0.1:{}", 27781);
    let ai_character_name = preset.default_character_name(None);
    let agent_runner = build_agent_runner_spec(
        &py_exe,
        &runner_script,
        preset,
        ai_character_name,
        voice_pack_id,
        &agent_bridge_dir,
        Some(&party_voice_url),
        memory_dir.map(PathBuf::as_path),
        &runtime_report,
    );

    Ok(AgentLaunchPlan {
        preset_id: preset.id.clone(),
        preset_name: preset.name_zh.clone(),
        voice_pack_id: voice_pack_id.to_string(),
        costume: costume.to_string(),
        tint: tint.to_string(),
        ai_high_graphics,
        ai_audio,
        inject_world_lore: preset.inject_world_lore,
        game_client,
        agent_runner,
    })
}

/// Probes for a usable Python interpreter on `PATH` (skipping empty Windows Store aliases).
pub fn find_python_executable() -> Option<PathBuf> {
    let mut search_dirs: Vec<PathBuf> = Vec::new();
    if let Some(path_var) = std::env::var_os("PATH") {
        for p in std::env::split_paths(&path_var) {
            if !p.as_os_str().is_empty() && !search_dirs.contains(&p) {
                search_dirs.push(p);
            }
        }
    }
    #[cfg(target_os = "windows")]
    let names: &[&str] = &["python.exe", "python3.exe"];
    #[cfg(not(target_os = "windows"))]
    let names: &[&str] = &["python3", "python"];

    for dir in &search_dirs {
        let norm = dir.to_string_lossy().to_ascii_lowercase();
        if norm.contains("windowsapps") {
            continue;
        }
        for name in names {
            let candidate = dir.join(name);
            if candidate.is_file() {
                return Some(candidate);
            }
        }
    }
    None
}

fn resolve_player_tool_script(
    script_name: &str,
    repo_dir: Option<&Path>,
    exe_dir: Option<&Path>,
) -> Option<PathBuf> {
    if let Some(rd) = repo_dir {
        let candidate = rd.join("tools").join("player").join(script_name);
        if candidate.is_file() {
            return Some(candidate);
        }
    }
    if let Some(ed) = exe_dir {
        let candidate = ed.join("agent-tools").join("player").join(script_name);
        if candidate.is_file() {
            return Some(candidate);
        }
    }
    None
}

fn resolve_dual_brain_script(
    repo_dir: Option<&Path>,
    exe_dir: Option<&Path>,
) -> Option<PathBuf> {
    resolve_player_tool_script("run_dual_brain.py", repo_dir, exe_dir)
}

fn resolve_party_voice_bus_script(
    repo_dir: Option<&Path>,
    exe_dir: Option<&Path>,
) -> Option<PathBuf> {
    resolve_player_tool_script("party_voice_bus.py", repo_dir, exe_dir)
}

#[allow(clippy::too_many_arguments)]
fn build_agent_runner_spec(
    py_exe: &Path,
    runner_script: &Path,
    preset: &AgentPreset,
    ai_display_name: &str,
    voice_pack_id: &str,
    agent_bridge_dir: &Path,
    party_voice_url: Option<&str>,
    memory_dir: Option<&Path>,
    runtime_report: &RuntimeCheckReport,
) -> ProcessLaunchSpec {
    let effective_ai_name = if ai_display_name.trim().is_empty() {
        preset.default_character_name(None).to_string()
    } else {
        ai_display_name.trim().to_string()
    };

    let mut runner_args = vec![
        runner_script.to_string_lossy().to_string(),
        "--profile-dir".into(),
        agent_bridge_dir.to_string_lossy().to_string(),
        "--seat".into(),
        "0".into(),
        "--goal".into(),
        "duration".into(),
        "--max-seconds".into(),
        "0".into(),
        "--wait-observe-sec".into(),
        "90".into(),
        "--preset".into(),
        preset.id.clone(),
        "--ai-name".into(),
        effective_ai_name.clone(),
        "--preferred-range".into(),
        preset.combat_style.preferred_range_px.to_string(),
        "--primary-skill".into(),
        preset.combat_style.primary_skill.clone(),
        "--voice-pack".into(),
        voice_pack_id.to_string(),
    ];
    if let Some(url) = party_voice_url.map(str::trim).filter(|s| !s.is_empty()) {
        runner_args.push("--party-voice-url".into());
        runner_args.push(url.to_string());
    }
    if !preset.inject_world_lore {
        runner_args.push("--no-world-lore".into());
    }
    if let Some(src) = &preset.source_path {
        runner_args.push("--prompt-file".into());
        runner_args.push(src.to_string_lossy().to_string());
    }
    if let Some(mem) = memory_dir {
        runner_args.push("--memory-dir".into());
        runner_args.push(mem.to_string_lossy().to_string());
    }

    let mut runner_env = BTreeMap::new();
    runner_env.insert("PYTHONUNBUFFERED".into(), "1".into());
    runner_env.insert("PYTHONIOENCODING".into(), "utf-8".into());
    runner_env.insert("PYTHONUTF8".into(), "1".into());
    runner_env.insert("H2T_AGENT_PRESET".into(), preset.id.clone());
    runner_env.insert("H2T_VOICE_PACK".into(), voice_pack_id.to_string());
    runner_env.insert(
        "H2T_AGENT_BRIDGE_DIR".into(),
        agent_bridge_dir.to_string_lossy().to_string(),
    );
    if let Some(agy_bin) = runtime_report
        .runtimes
        .iter()
        .find(|r| r.id == "antigravity" && r.installed)
        .and_then(|r| r.executable_path.as_ref())
    {
        runner_env.insert(
            "H2T_AGY_BIN".into(),
            agy_bin.to_string_lossy().to_string(),
        );
    }

    let py_buf = py_exe.to_path_buf();
    ProcessLaunchSpec {
        role: "agent_runner".into(),
        label: format!("AgentPlayer Dual-Brain Runner ({effective_ai_name})"),
        command_line_preview: format_command_preview(&py_buf, &runner_args),
        executable: py_buf,
        args: runner_args,
        env: runner_env,
    }
}

/// Builds an optional `agent_runner` (`run_dual_brain.py` + `agy`) spec for a room with AI,
/// gracefully returning `(None, "fallback_builtin_lua: <reason>")` if `agy`, `python`, or
/// `run_dual_brain.py` is unavailable.
#[allow(clippy::too_many_arguments)]
pub fn maybe_build_room_agent_runner_spec(
    with_ai: bool,
    preset: &AgentPreset,
    ai_display_name: &str,
    voice_pack_id: &str,
    agent_bridge_dir: &Path,
    repo_dir: Option<&Path>,
    exe_dir: Option<&Path>,
    web_bind: Option<&str>,
    web_port: Option<u16>,
    memory_dir: Option<&Path>,
) -> H2tResult<(Option<ProcessLaunchSpec>, String)> {
    let runtime_report = check_agent_runtime();
    let python_exe = find_python_executable();
    maybe_build_room_agent_runner_spec_with_probe(
        with_ai,
        preset,
        ai_display_name,
        voice_pack_id,
        agent_bridge_dir,
        repo_dir,
        exe_dir,
        web_bind,
        web_port,
        memory_dir,
        &runtime_report,
        python_exe.as_deref(),
    )
}

/// Deterministic probe-injected variant of `maybe_build_room_agent_runner_spec` for unit tests.
#[allow(clippy::too_many_arguments)]
pub fn maybe_build_room_agent_runner_spec_with_probe(
    with_ai: bool,
    preset: &AgentPreset,
    ai_display_name: &str,
    voice_pack_id: &str,
    agent_bridge_dir: &Path,
    repo_dir: Option<&Path>,
    exe_dir: Option<&Path>,
    web_bind: Option<&str>,
    web_port: Option<u16>,
    memory_dir: Option<&Path>,
    runtime_report: &RuntimeCheckReport,
    python_exe: Option<&Path>,
) -> H2tResult<(Option<ProcessLaunchSpec>, String)> {
    if !with_ai {
        return Ok((None, "ai_disabled".to_string()));
    }
    ensure_not_saved_games(agent_bridge_dir)?;
    if let Some(mem) = memory_dir {
        ensure_not_saved_games(mem)?;
    }

    let Some(runner_script) = resolve_dual_brain_script(repo_dir, exe_dir) else {
        return Ok((
            None,
            "fallback_builtin_lua: run_dual_brain.py not found".to_string(),
        ));
    };

    if !runtime_report.antigravity_ready {
        return Ok((
            None,
            "fallback_builtin_lua: antigravity (agy) runtime not installed".to_string(),
        ));
    }

    let Some(py_exe) = python_exe else {
        return Ok((
            None,
            "fallback_builtin_lua: python executable not found on PATH".to_string(),
        ));
    };

    let party_voice_url = web_port.map(|port| {
        let host = web_bind
            .map(str::trim)
            .filter(|s| !s.is_empty() && *s != "0.0.0.0")
            .unwrap_or("127.0.0.1");
        format!("http://{host}:{port}")
    });

    let spec = build_agent_runner_spec(
        py_exe,
        &runner_script,
        preset,
        ai_display_name,
        voice_pack_id,
        agent_bridge_dir,
        party_voice_url.as_deref(),
        memory_dir,
        runtime_report,
    );
    Ok((Some(spec), "agy_connected".to_string()))
}

/// Builds an optional standalone `voice_companion` (`party_voice_bus.py run`) spec for a
/// human-only multiplayer room (`with_client == true && with_ai == false`), gracefully returning
/// `(None, <reason>)` when `python` or `party_voice_bus.py` is unavailable.
#[allow(clippy::too_many_arguments)]
pub fn maybe_build_room_voice_companion_spec(
    with_client: bool,
    with_ai: bool,
    player_name: &str,
    voice_pack_id: &str,
    playback_mode: PlaybackMode,
    repo_dir: Option<&Path>,
    exe_dir: Option<&Path>,
    web_bind: Option<&str>,
    web_port: Option<u16>,
) -> H2tResult<(Option<ProcessLaunchSpec>, String)> {
    let python_exe = find_python_executable();
    maybe_build_room_voice_companion_spec_with_probe(
        with_client,
        with_ai,
        player_name,
        voice_pack_id,
        playback_mode,
        repo_dir,
        exe_dir,
        web_bind,
        web_port,
        python_exe.as_deref(),
    )
}

/// Deterministic probe-injected variant of `maybe_build_room_voice_companion_spec` for unit tests.
#[allow(clippy::too_many_arguments)]
pub fn maybe_build_room_voice_companion_spec_with_probe(
    with_client: bool,
    with_ai: bool,
    player_name: &str,
    voice_pack_id: &str,
    playback_mode: PlaybackMode,
    repo_dir: Option<&Path>,
    exe_dir: Option<&Path>,
    web_bind: Option<&str>,
    web_port: Option<u16>,
    python_exe: Option<&Path>,
) -> H2tResult<(Option<ProcessLaunchSpec>, String)> {
    if !with_client {
        return Ok((None, "no_local_client".to_string()));
    }
    if with_ai {
        return Ok((None, "handled_by_agent_runner".to_string()));
    }

    let Some(bus_script) = resolve_party_voice_bus_script(repo_dir, exe_dir) else {
        return Ok((
            None,
            "skipped: party_voice_bus.py not found".to_string(),
        ));
    };

    let Some(py_exe) = python_exe else {
        return Ok((
            None,
            "skipped: python executable not found on PATH".to_string(),
        ));
    };

    let auth_host = web_bind
        .map(str::trim)
        .filter(|s| !s.is_empty() && *s != "0.0.0.0")
        .unwrap_or("127.0.0.1");
    let auth_port = web_port.unwrap_or(27781);
    let auth_url = format!("http://{auth_host}:{auth_port}");

    let effective_name = if player_name.trim().is_empty() {
        "Player"
    } else {
        player_name.trim()
    };
    let effective_pack = if voice_pack_id.trim().is_empty() {
        "moyuan_guide"
    } else {
        voice_pack_id.trim()
    };

    let args = vec![
        bus_script.to_string_lossy().to_string(),
        "run".into(),
        "--transport".into(),
        "authweb".into(),
        "--auth-url".into(),
        auth_url,
        "--seat".into(),
        "1".into(),
        "--name".into(),
        effective_name.to_string(),
        "--kind".into(),
        "human".into(),
        "--voice-pack".into(),
        effective_pack.to_string(),
        "--playback".into(),
        playback_mode.as_str().into(),
        "--trigger".into(),
        "ptt".into(),
        "--ptt-key".into(),
        "V".into(),
        "--ptt-gamepad".into(),
        "DPAD_DOWN".into(),
    ];

    let mut env = BTreeMap::new();
    env.insert("PYTHONUNBUFFERED".into(), "1".into());
    env.insert("PYTHONIOENCODING".into(), "utf-8".into());
    env.insert("PYTHONUTF8".into(), "1".into());
    env.insert("H2T_VOICE_PACK".into(), effective_pack.to_string());

    let py_buf = py_exe.to_path_buf();
    let spec = ProcessLaunchSpec {
        role: "voice_companion".into(),
        label: format!("Party Voice PTT Companion ({effective_name})"),
        command_line_preview: format_command_preview(&py_buf, &args),
        executable: py_buf,
        args,
        env,
    };
    Ok((Some(spec), "voice_companion_ready".to_string()))
}

// ============================================================================
// D129: Launch readiness check, isolated runtime assembly, and process session
// ============================================================================

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct ReadinessIssue {
    pub code: String,
    /// `"error"` | `"warning"`
    pub severity: String,
    pub message: String,
    pub action_hint: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct LaunchReadinessReport {
    pub ready: bool,
    pub ship_dir: PathBuf,
    pub work_dir: PathBuf,
    pub game_exe_found: bool,
    pub game_content_found: bool,
    pub loader_dll_found: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub loader_dll_source: Option<PathBuf>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub mod_source: Option<PathBuf>,
    pub searched_mod_dirs: Vec<PathBuf>,
    pub issues: Vec<ReadinessIssue>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct InstanceConfigOverrides {
    /// `"serve"` | `"play"`
    pub role: String,
    pub player_name: String,
    pub player_port: u16,
    pub bind_address: String,
    pub server_address: String,
    /// `"tcp"` | `"steam"`
    pub transport: String,
    pub steam_enabled: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub steam_host_id: Option<String>,
    pub steam_auto_lobby: bool,
    pub web_enabled: bool,
    pub web_bind: String,
    pub web_port: u16,
    pub max_players: u8,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub h2t_save_dir: Option<PathBuf>,
    pub headless_audio_stub: bool,
    #[serde(default)]
    pub ai_companion: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ai_preset: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ai_preferred_range: Option<u32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ai_primary_skill: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub agent_bridge_dir: Option<PathBuf>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct PreparedInstance {
    pub role_dir_name: String,
    pub instance_dir: PathBuf,
    pub ship_dir: PathBuf,
    pub content_dir: PathBuf,
    pub executable: PathBuf,
    pub plugin_dir: PathBuf,
    pub config_lua_path: PathBuf,
    pub saved_games_dir: PathBuf,
    pub h2t_save_dir: PathBuf,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub agent_bridge_dir: Option<PathBuf>,
    pub content_linked: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct SpawnedProcessRecord {
    pub role: String,
    pub label: String,
    pub pid: u32,
    pub executable: PathBuf,
    pub log_path: PathBuf,
    pub alive: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub exit_code: Option<i32>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct SessionStatusReport {
    pub active: bool,
    pub action: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub mode: Option<ConnectionMode>,
    pub running_count: usize,
    pub processes: Vec<SpawnedProcessRecord>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub invite: Option<InviteBundle>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub logs_dir: Option<PathBuf>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub session_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub session_log_dir: Option<PathBuf>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub git_commit: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub message: Option<String>,
}

impl SessionStatusReport {
    pub fn idle() -> Self {
        Self {
            active: false,
            action: "idle".to_string(),
            mode: None,
            running_count: 0,
            processes: Vec::new(),
            invite: None,
            logs_dir: None,
            session_id: None,
            session_log_dir: None,
            git_commit: None,
            message: None,
        }
    }
}

/// Builds the default prioritized Mod search directories:
/// 1. `<exe_dir>/mod`
/// 2. `<config_dir>/mod-cache`
/// 3. `<repo_dir>/src`
/// 4. `<ship_dir>/ReturnOfModding/plugins/MuGdxy-Hades2Together`
pub fn default_mod_search_dirs(
    exe_dir: Option<&Path>,
    config_dir: &Path,
    repo_dir: Option<&Path>,
    ship_dir: &Path,
) -> Vec<PathBuf> {
    let mut dirs = Vec::new();
    let mut push_unique = |p: PathBuf| {
        if !p.as_os_str().is_empty() && !dirs.contains(&p) {
            dirs.push(p);
        }
    };
    if let Some(ed) = exe_dir {
        push_unique(ed.join("mod"));
    }
    push_unique(config_dir.join(MOD_CACHE_SUBDIR));
    if let Some(rd) = repo_dir {
        push_unique(rd.join("src"));
    }
    push_unique(
        ship_dir
            .join("ReturnOfModding")
            .join("plugins")
            .join(H2T_PLUGIN_DIR_NAME),
    );
    dirs
}

fn resolve_game_root_from_ship(ship_dir: &Path) -> PathBuf {
    let is_ship = ship_dir
        .file_name()
        .and_then(|n| n.to_str())
        .map(|n| n.eq_ignore_ascii_case("Ship"))
        .unwrap_or(false);
    if is_ship {
        ship_dir
            .parent()
            .map(Path::to_path_buf)
            .unwrap_or_else(|| ship_dir.to_path_buf())
    } else {
        ship_dir.to_path_buf()
    }
}

fn is_valid_mod_plugin_dir(dir: &Path) -> bool {
    dir.is_dir() && dir.join("main.lua").is_file() && dir.join("config.lua").is_file()
}

fn find_mod_dir_direct(candidate: &Path) -> Option<PathBuf> {
    let probe_paths = [
        candidate.to_path_buf(),
        candidate
            .join("Ship")
            .join("ReturnOfModding")
            .join("plugins")
            .join(H2T_PLUGIN_DIR_NAME),
        candidate
            .join("ReturnOfModding")
            .join("plugins")
            .join(H2T_PLUGIN_DIR_NAME),
        candidate.join("plugins").join(H2T_PLUGIN_DIR_NAME),
        candidate.join(H2T_PLUGIN_DIR_NAME),
        candidate.join("src"),
    ];
    for p in probe_paths {
        if is_valid_mod_plugin_dir(&p) {
            return Some(p);
        }
    }
    None
}

fn resolve_mod_source_in_dir(candidate: &Path) -> Option<PathBuf> {
    if !candidate.exists() {
        return None;
    }
    if let Some(found) = find_mod_dir_direct(candidate) {
        return Some(found);
    }
    if !candidate.is_dir() {
        return None;
    }
    // Support versioned cache directories like `<config_dir>/mod-cache/v0.1.2/...`
    let mut versioned: Vec<(SemVer, PathBuf)> = Vec::new();
    let mut fallback_dirs: Vec<PathBuf> = Vec::new();
    if let Ok(entries) = fs::read_dir(candidate) {
        for entry in entries.flatten() {
            let path = entry.path();
            if !path.is_dir() {
                continue;
            }
            let name = entry.file_name();
            let name_str = name.to_string_lossy();
            if name_str.starts_with('.') {
                continue;
            }
            if let Ok(ver) = SemVer::parse(&name_str) {
                versioned.push((ver, path));
            } else {
                fallback_dirs.push(path);
            }
        }
    }
    versioned.sort_by(|(a, _), (b, _)| b.cmp(a));
    for (_, dir) in versioned {
        if let Some(found) = find_mod_dir_direct(&dir) {
            return Some(found);
        }
    }
    fallback_dirs.sort();
    for dir in fallback_dirs {
        if let Some(found) = find_mod_dir_direct(&dir) {
            return Some(found);
        }
    }
    None
}

fn find_loader_dll_source(
    ship_dir: &Path,
    mod_source: Option<&Path>,
    mod_search_dirs: &[PathBuf],
) -> Option<PathBuf> {
    let direct_ship = ship_dir.join(LOADER_DLL_NAME);
    if direct_ship.is_file() {
        return Some(direct_ship);
    }
    if let Some(ms) = mod_source {
        for ancestor in ms.ancestors().take(5) {
            let ship_dll = ancestor.join("Ship").join(LOADER_DLL_NAME);
            if ship_dll.is_file() {
                return Some(ship_dll);
            }
            let flat_dll = ancestor.join(LOADER_DLL_NAME);
            if flat_dll.is_file() {
                return Some(flat_dll);
            }
        }
    }
    for dir in mod_search_dirs {
        let ship_dll = dir.join("Ship").join(LOADER_DLL_NAME);
        if ship_dll.is_file() {
            return Some(ship_dll);
        }
        let flat_dll = dir.join(LOADER_DLL_NAME);
        if flat_dll.is_file() {
            return Some(flat_dll);
        }
    }
    None
}

fn find_return_of_modding_source(ship_dir: &Path, mod_source: Option<&Path>) -> Option<PathBuf> {
    let ship_rom = ship_dir.join("ReturnOfModding");
    if ship_rom.is_dir() {
        return Some(ship_rom);
    }
    if let Some(ms) = mod_source {
        for ancestor in ms.ancestors().take(5) {
            let candidate = ancestor.join("ReturnOfModding");
            if candidate.is_dir() {
                return Some(candidate);
            }
            let ship_candidate = ancestor.join("Ship").join("ReturnOfModding");
            if ship_candidate.is_dir() {
                return Some(ship_candidate);
            }
        }
    }
    None
}

/// Checks whether the game installation, Content folder, loader DLL (`d3d12.dll`),
/// and Hades2Together Mod Lua package are ready to launch.
pub fn check_launch_readiness(
    ship_dir: &Path,
    work_dir: &Path,
    mod_search_dirs: &[PathBuf],
) -> H2tResult<LaunchReadinessReport> {
    ensure_not_saved_games(work_dir)?;

    let game_root = resolve_game_root_from_ship(ship_dir);
    let game_exe_found = ship_dir.join("Hades2.exe").is_file()
        || game_root
            .join("Hades2.app")
            .join("Contents")
            .join("MacOS")
            .join("Hades2")
            .is_file();
    let game_content_found = game_root.join("Content").is_dir();

    let mut mod_source: Option<PathBuf> = None;
    for candidate in mod_search_dirs {
        if let Some(found) = resolve_mod_source_in_dir(candidate) {
            mod_source = Some(found);
            break;
        }
    }

    let loader_dll_source =
        find_loader_dll_source(ship_dir, mod_source.as_deref(), mod_search_dirs);
    let loader_dll_found = loader_dll_source.is_some();

    let mut issues = Vec::new();
    if !game_exe_found {
        issues.push(ReadinessIssue {
            code: "game_exe_missing".to_string(),
            severity: "error".to_string(),
            message: format!(
                "Hades2.exe was not found in {}",
                ship_dir.display()
            ),
            action_hint: "Set your Hades II installation folder in Game Path & Settings (or via `h2t config set game.dir <DIR>`).".to_string(),
        });
    }
    if !game_content_found {
        issues.push(ReadinessIssue {
            code: "game_content_missing".to_string(),
            severity: "error".to_string(),
            message: format!(
                "Hades II Content directory was not found at {}",
                game_root.join("Content").display()
            ),
            action_hint: "Verify your Hades II Steam installation files and check that game.dir points to the Hades II folder.".to_string(),
        });
    }
    if !loader_dll_found {
        issues.push(ReadinessIssue {
            code: "loader_dll_missing".to_string(),
            severity: "error".to_string(),
            message: format!(
                "Mod loader `{LOADER_DLL_NAME}` was not found in {} or the Mod package",
                ship_dir.display()
            ),
            action_hint: "Install the official Hades2Together Mod release (which includes d3d12.dll and ReturnOfModding) or click Download Mod.".to_string(),
        });
    }
    if mod_source.is_none() {
        issues.push(ReadinessIssue {
            code: "mod_source_missing".to_string(),
            severity: "error".to_string(),
            message: "Hades2Together Mod Lua package (main.lua & config.lua) was not found in any search directory.".to_string(),
            action_hint: "Click 'Download Mod' to fetch the matching official release into your launcher mod cache.".to_string(),
        });
    }

    let ready = game_exe_found && game_content_found && loader_dll_found && mod_source.is_some();

    Ok(LaunchReadinessReport {
        ready,
        ship_dir: ship_dir.to_path_buf(),
        work_dir: work_dir.to_path_buf(),
        game_exe_found,
        game_content_found,
        loader_dll_found,
        loader_dll_source,
        mod_source,
        searched_mod_dirs: mod_search_dirs.to_vec(),
        issues,
    })
}

/// Safely escapes an arbitrary UTF-8 string for embedding inside a double-quoted Lua literal.
pub fn escape_lua_string(raw: &str) -> String {
    let mut out = String::with_capacity(raw.len() + 8);
    for ch in raw.chars() {
        match ch {
            '\\' => out.push_str("\\\\"),
            '"' => out.push_str("\\\""),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            '\0' => out.push_str("\\000"),
            c if (c as u32) < 0x20 => {
                out.push_str(&format!("\\{:03}", c as u32));
            }
            c => out.push(c),
        }
    }
    out
}

/// Wraps the base `config.lua` (preserving its `SCHEMA`/`KEYS` metatable from `src/config.lua`)
/// and applies role-specific launcher overrides before returning `config`.
pub fn render_instance_config_lua(
    base_config_lua: &str,
    ov: &InstanceConfigOverrides,
) -> String {
    let base_config_lua = base_config_lua.trim_start_matches('\u{feff}');
    let mut out = String::with_capacity(base_config_lua.len() + 512);
    out.push_str("local config = (function()\n");
    out.push_str(base_config_lua);
    if !base_config_lua.ends_with('\n') {
        out.push('\n');
    }
    out.push_str("end)()\n");
    out.push_str("-- Auto-generated by Hades2Together Launcher (D129 isolated runtime)\n");
    out.push_str(&format!("config.role = \"{}\"\n", escape_lua_string(&ov.role)));
    out.push_str(&format!(
        "config.playerName = \"{}\"\n",
        escape_lua_string(&ov.player_name)
    ));
    out.push_str(&format!("config.playerPort = {}\n", ov.player_port));
    out.push_str(&format!(
        "config.bindAddress = \"{}\"\n",
        escape_lua_string(&ov.bind_address)
    ));
    out.push_str(&format!(
        "config.serverAddress = \"{}\"\n",
        escape_lua_string(&ov.server_address)
    ));
    out.push_str(&format!(
        "config.transport = \"{}\"\n",
        escape_lua_string(&ov.transport)
    ));
    out.push_str(&format!(
        "config.steamEnabled = {}\n",
        if ov.steam_enabled { "true" } else { "false" }
    ));
    if let Some(host_id) = &ov.steam_host_id {
        if !host_id.trim().is_empty() {
            out.push_str(&format!(
                "config.steamHostId = \"{}\"\n",
                escape_lua_string(host_id.trim())
            ));
        }
    }
    out.push_str(&format!(
        "config.steamAutoLobby = {}\n",
        if ov.steam_auto_lobby { "true" } else { "false" }
    ));
    out.push_str(&format!(
        "config.webEnabled = {}\n",
        if ov.web_enabled { "true" } else { "false" }
    ));
    out.push_str(&format!(
        "config.webBind = \"{}\"\n",
        escape_lua_string(&ov.web_bind)
    ));
    out.push_str(&format!("config.webPort = {}\n", ov.web_port));
    out.push_str(&format!("config.maxPlayers = {}\n", ov.max_players));
    if let Some(save_dir) = &ov.h2t_save_dir {
        out.push_str(&format!(
            "config.h2tSaveDir = \"{}\"\n",
            escape_lua_string(&save_dir.to_string_lossy())
        ));
    }
    out.push_str(&format!(
        "config.headlessAudioStub = {}\n",
        if ov.headless_audio_stub { "true" } else { "false" }
    ));
    if let Some(bridge_dir) = &ov.agent_bridge_dir {
        out.push_str(&format!(
            "config.agentBridgeDir = \"{}\"\n",
            escape_lua_string(&bridge_dir.to_string_lossy())
        ));
    }
    out.push_str("return config\n");
    out
}

fn validate_role_dir_name(role_dir_name: &str) -> H2tResult<&str> {
    let trimmed = role_dir_name.trim();
    if trimmed.is_empty()
        || trimmed.len() > 48
        || !trimmed
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
    {
        return Err(H2tError::validation_field(
            "invalid_instance_role",
            "role",
            format!("invalid isolated instance role name {role_dir_name:?}"),
        ));
    }
    Ok(trimmed)
}

fn hardlink_or_copy(src: &Path, dst: &Path) -> H2tResult<()> {
    if let Some(parent) = dst.parent() {
        fs::create_dir_all(parent)?;
    }
    if dst.exists() {
        let _ = fs::remove_file(dst);
    }
    if fs::hard_link(src, dst).is_err() {
        fs::copy(src, dst)?;
    }
    Ok(())
}

fn copy_dir_recursive_filtered(
    src_root: &Path,
    dst_root: &Path,
    skip_relative_dirs: &[&str],
) -> H2tResult<()> {
    fs::create_dir_all(dst_root)?;
    copy_dir_inner(src_root, src_root, dst_root, skip_relative_dirs)
}

fn copy_dir_inner(
    root: &Path,
    current: &Path,
    dst_root: &Path,
    skip_relative_dirs: &[&str],
) -> H2tResult<()> {
    for entry in fs::read_dir(current)? {
        let entry = entry?;
        let name = entry.file_name();
        let name_str = name.to_string_lossy();
        if name_str == ".git" || name_str == "sync.hold" || name_str == ".DS_Store" {
            continue;
        }
        let path = entry.path();
        let meta = fs::symlink_metadata(&path)?;
        if meta.file_type().is_symlink() {
            continue;
        }
        let rel = path
            .strip_prefix(root)
            .map_err(|e| H2tError::Config(format!("failed computing relative path: {e}")))?;
        let rel_norm = rel.to_string_lossy().replace('\\', "/");
        if skip_relative_dirs
            .iter()
            .any(|skip| rel_norm.eq_ignore_ascii_case(skip))
        {
            continue;
        }
        let dst = dst_root.join(rel);
        if meta.is_dir() {
            fs::create_dir_all(&dst)?;
            copy_dir_inner(root, &path, dst_root, skip_relative_dirs)?;
        } else if meta.is_file() {
            if let Some(parent) = dst.parent() {
                fs::create_dir_all(parent)?;
            }
            fs::copy(&path, &dst)?;
        }
    }
    Ok(())
}

fn link_content_dir(content_src: &Path, instance_content: &Path) -> H2tResult<()> {
    let target_canon = fs::canonicalize(content_src).unwrap_or_else(|_| content_src.to_path_buf());

    if fs::symlink_metadata(instance_content).is_ok() {
        if let Ok(existing_canon) = fs::canonicalize(instance_content) {
            if existing_canon == target_canon {
                return Ok(());
            }
        }
        // Safe removal of existing junction/symlink (never recurses into target contents).
        let meta = fs::symlink_metadata(instance_content)?;
        if meta.file_type().is_symlink() || meta.is_dir() {
            fs::remove_dir(instance_content).map_err(|e| {
                H2tError::Config(format!(
                    "failed replacing stale Content link {}: {e}",
                    instance_content.display()
                ))
            })?;
        } else {
            fs::remove_file(instance_content)?;
        }
    }

    #[cfg(target_os = "windows")]
    {
        use std::os::windows::process::CommandExt;
        const CREATE_NO_WINDOW: u32 = 0x0800_0000;
        let output = Command::new("cmd")
            .creation_flags(CREATE_NO_WINDOW)
            .args(["/C", "mklink", "/J"])
            .arg(instance_content)
            .arg(content_src)
            .output()
            .map_err(|e| {
                H2tError::Bridge(format!(
                    "failed invoking mklink /J for {}: {e}",
                    instance_content.display()
                ))
            })?;
        if !output.status.success() {
            let stderr = String::from_utf8_lossy(&output.stderr);
            let stdout = String::from_utf8_lossy(&output.stdout);
            return Err(H2tError::Bridge(format!(
                "mklink /J failed ({}): {} {}",
                output.status,
                stdout.trim(),
                stderr.trim()
            )));
        }
        Ok(())
    }

    #[cfg(unix)]
    {
        std::os::unix::fs::symlink(content_src, instance_content)?;
        Ok(())
    }
}

/// Assembles a lightweight isolated Hades II instance under `<work_dir>/instances/<role_dir_name>/`
/// without mutating retail Steam `Hades II` files or touching retail `Saved Games\Hades II`.
pub fn prepare_isolated_instance(
    ship_dir: &Path,
    work_dir: &Path,
    role_dir_name: &str,
    mod_source: &Path,
    loader_dll_source: Option<&Path>,
    overrides: &InstanceConfigOverrides,
) -> H2tResult<PreparedInstance> {
    ensure_not_saved_games(work_dir)?;
    let safe_role = validate_role_dir_name(role_dir_name)?;
    if overrides.role != "serve" && overrides.role != "play" {
        return Err(H2tError::validation_field(
            "invalid_lua_role",
            "role",
            format!("Lua config role must be \"serve\" or \"play\", got {:?}", overrides.role),
        ));
    }
    if !ship_dir.is_dir() {
        return Err(H2tError::not_found(
            "ship_dir_missing",
            format!("game Ship directory not found: {}", ship_dir.display()),
        ));
    }
    if !mod_source.is_dir() {
        return Err(H2tError::not_found(
            "mod_source_missing",
            format!("mod source directory not found: {}", mod_source.display()),
        ));
    }

    let instance_dir = work_dir.join("instances").join(safe_role);
    let instance_ship = instance_dir.join("Ship");
    let instance_content = instance_dir.join("Content");
    // D135: H2T_SAVED_GAMES_DIR must point to `<instance>/SavedGames` (without trailing `\Hades II`)
    // because native `known-folder-redirect.hpp` appends `\Hades II` internally.
    let saved_games_root = instance_dir.join("SavedGames");
    let saved_games_app_dir = saved_games_root.join("Hades II");
    let h2t_save_dir = overrides
        .h2t_save_dir
        .clone()
        .unwrap_or_else(|| instance_dir.join("H2TSave"));

    ensure_not_saved_games(&instance_dir)?;
    ensure_not_saved_games(&saved_games_root)?;
    ensure_not_saved_games(&saved_games_app_dir)?;
    ensure_not_saved_games(&h2t_save_dir)?;
    if let Some(bridge_dir) = overrides.agent_bridge_dir.as_ref() {
        ensure_not_saved_games(bridge_dir)?;
    }

    fs::create_dir_all(&instance_ship)?;
    fs::create_dir_all(&saved_games_app_dir)?;
    fs::create_dir_all(&h2t_save_dir)?;
    if let Some(bridge_dir) = overrides.agent_bridge_dir.as_ref() {
        fs::create_dir_all(bridge_dir)?;
    }

    // 1. Populate Ship/ via hard link (falling back to copy) for top-level retail Ship files.
    // Never hardlink d3d12.dll or steam_appid.txt so Step 2 always writes an independent copy
    // without mutating retail Ship/ or hitting Windows self-hardlink sharing violations.
    for entry in fs::read_dir(ship_dir)? {
        let entry = entry?;
        let fname = entry.file_name();
        let fname_str = fname.to_string_lossy();
        if fname_str.eq_ignore_ascii_case("steam_appid.txt")
            || (loader_dll_source.is_some() && fname_str.eq_ignore_ascii_case(LOADER_DLL_NAME))
        {
            continue;
        }
        let path = entry.path();
        let meta = fs::symlink_metadata(&path)?;
        if meta.is_file() {
            let dst = instance_ship.join(fname);
            hardlink_or_copy(&path, &dst)?;
        }
    }

    // 2. Ensure d3d12.dll loader and steam_appid.txt are present in isolated Ship/.
    if let Some(dll_src) = loader_dll_source {
        if dll_src.is_file() {
            let dst_dll = instance_ship.join(LOADER_DLL_NAME);
            if dst_dll.exists() {
                let _ = fs::remove_file(&dst_dll);
            }
            fs::copy(dll_src, &dst_dll)?;
        }
    }
    let steam_appid_path = instance_ship.join("steam_appid.txt");
    fs::write(&steam_appid_path, format!("{HADES2_STEAM_APP_ID}\n"))?;

    // 3. Copy ReturnOfModding dependencies (excluding MuGdxy-Hades2Together which we stage cleanly).
    if let Some(rom_src) = find_return_of_modding_source(ship_dir, Some(mod_source)) {
        let dst_rom = instance_ship.join("ReturnOfModding");
        let skip_plugin = format!("plugins/{H2T_PLUGIN_DIR_NAME}");
        copy_dir_recursive_filtered(&rom_src, &dst_rom, &[skip_plugin.as_str(), "LogOutput.log"])?;
    }

    // 4. Mount retail Content/ via junction (Windows) or symlink (Unix) with zero disk bloat.
    let game_root = resolve_game_root_from_ship(ship_dir);
    let content_src = game_root.join("Content");
    let content_linked = if content_src.is_dir() {
        link_content_dir(&content_src, &instance_content)?;
        true
    } else {
        false
    };

    // 5. Copy Mod Lua files and generate role-specific config.lua.
    let plugin_dir = instance_ship
        .join("ReturnOfModding")
        .join("plugins")
        .join(H2T_PLUGIN_DIR_NAME);
    copy_dir_recursive_filtered(mod_source, &plugin_dir, &[])?;

    let base_config_path = mod_source.join("config.lua");
    let base_config_lua = if base_config_path.is_file() {
        fs::read_to_string(&base_config_path)?
    } else {
        "return {}\n".to_string()
    };

    let mut effective_overrides = overrides.clone();
    if effective_overrides.h2t_save_dir.is_none() {
        effective_overrides.h2t_save_dir = Some(h2t_save_dir.clone());
    }
    let config_lua_path = plugin_dir.join("config.lua");
    let rendered = render_instance_config_lua(&base_config_lua, &effective_overrides);
    fs::write(&config_lua_path, rendered)?;

    let executable = instance_ship.join("Hades2.exe");

    Ok(PreparedInstance {
        role_dir_name: safe_role.to_string(),
        instance_dir,
        ship_dir: instance_ship,
        content_dir: instance_content,
        executable,
        plugin_dir,
        config_lua_path,
        saved_games_dir: saved_games_root,
        h2t_save_dir,
        agent_bridge_dir: overrides.agent_bridge_dir.clone(),
        content_linked,
    })
}

/// Prepares isolated instances for every process in `plan` and returns an executable `LaunchPlan`
/// whose paths point strictly to the isolated `Ship/Hades2.exe` and isolated `SavedGames` dirs.
#[allow(clippy::too_many_arguments)]
pub fn assemble_launch_plan(
    plan: &LaunchPlan,
    readiness: &LaunchReadinessReport,
    player_name: &str,
    player_port: u16,
    bind_address: &str,
    server_address: &str,
    web_bind: &str,
    web_port: u16,
    max_players: u8,
    host_steam_id: Option<&str>,
) -> H2tResult<(LaunchPlan, Vec<PreparedInstance>)> {
    if !readiness.ready {
        let summary = readiness
            .issues
            .iter()
            .map(|i| format!("[{}] {}", i.code, i.message))
            .collect::<Vec<_>>()
            .join("; ");
        return Err(H2tError::validation(
            "launch_not_ready",
            format!("launcher environment is not ready to start game: {summary}"),
        ));
    }
    let mod_source = readiness.mod_source.as_deref().ok_or_else(|| {
        H2tError::not_found(
            "mod_source_missing",
            "mod source directory missing from readiness report",
        )
    })?;

    let transport = match plan.mode {
        ConnectionMode::Steam => "steam",
        ConnectionMode::Cloud | ConnectionMode::Lan => "tcp",
    };

    let mut assembled = plan.clone();
    assembled.dry_run = false;
    let mut prepared_list = Vec::with_capacity(assembled.processes.len());

    for proc_spec in &mut assembled.processes {
        let (role_dir_name, lua_role, inst_name, web_enabled, headless_audio_stub, steam_auto_lobby) =
            match proc_spec.role.as_str() {
                "authority" => (
                    "authority",
                    "serve",
                    "Server".to_string(),
                    true,
                    true,
                    plan.mode == ConnectionMode::Steam,
                ),
                "client" => {
                    let dir = if plan.action == "host" {
                        "client-host"
                    } else {
                        "client-guest"
                    };
                    (dir, "play", player_name.to_string(), false, false, false)
                }
                "ai_client" => {
                    let ai_name = proc_spec
                        .env
                        .get("H2T_AI_NAME")
                        .map(|s| s.trim())
                        .filter(|s| !s.is_empty())
                        .map(ToString::to_string)
                        .unwrap_or_else(|| format!("{player_name}-AI"));
                    ("ai-guest", "play", ai_name, false, false, false)
                }
                other => (
                    other,
                    "play",
                    player_name.to_string(),
                    false,
                    false,
                    false,
                ),
            };

        // D134: On the host machine, the local authority listens on BOTH local TCP (127.0.0.1)
        // and Steam SDR simultaneously. Host's own local `client` and `ai_client` MUST use
        // loopback TCP (`transport = "tcp"`, `steamEnabled = false`) so they never attempt to
        // Steam-SDR-connect to their own Steam account on the same machine; only remote join
        // clients (`plan.action == "join"`) use Steam SDR.
        let is_local_host_peer =
            proc_spec.role == "ai_client" || (proc_spec.role == "client" && plan.action == "host");
        let proc_transport = if is_local_host_peer { "tcp" } else { transport };
        let proc_steam_enabled = !is_local_host_peer && plan.mode == ConnectionMode::Steam;
        let proc_server_addr = if is_local_host_peer {
            "127.0.0.1"
        } else {
            server_address
        };
        let proc_steam_host_id = if proc_steam_enabled {
            host_steam_id.map(ToString::to_string)
        } else {
            None
        };
        let is_ai_role = proc_spec.role == "ai_client";
        let ai_preset_val = if is_ai_role {
            proc_spec
                .env
                .get("H2T_AI_PRESET")
                .map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty())
        } else {
            None
        };
        let ai_preferred_range = if is_ai_role {
            proc_spec
                .env
                .get("H2T_AI_PREFERRED_RANGE")
                .and_then(|s| s.trim().parse::<u32>().ok())
        } else {
            None
        };
        let ai_primary_skill = if is_ai_role {
            proc_spec
                .env
                .get("H2T_AI_PRIMARY_SKILL")
                .map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty())
        } else {
            None
        };

        let h2t_save_dir = if proc_spec.role == "authority" {
            if let Some(raw_dir) = proc_spec
                .env
                .get("H2T_SAVE_DIR")
                .map(|s| s.trim())
                .filter(|s| !s.is_empty())
            {
                let path = PathBuf::from(raw_dir);
                ensure_not_saved_games(&path)?;
                Some(path)
            } else {
                None
            }
        } else {
            None
        };

        let agent_bridge_dir = if is_ai_role {
            let bridge_path = readiness
                .work_dir
                .join("instances")
                .join(role_dir_name)
                .join("AgentBridge");
            ensure_not_saved_games(&bridge_path)?;
            Some(bridge_path)
        } else {
            None
        };

        let overrides = InstanceConfigOverrides {
            role: lua_role.to_string(),
            player_name: inst_name,
            player_port,
            bind_address: bind_address.to_string(),
            server_address: proc_server_addr.to_string(),
            transport: proc_transport.to_string(),
            steam_enabled: proc_steam_enabled,
            steam_host_id: proc_steam_host_id,
            steam_auto_lobby,
            web_enabled,
            web_bind: web_bind.to_string(),
            web_port,
            max_players,
            h2t_save_dir,
            headless_audio_stub,
            ai_companion: is_ai_role,
            ai_preset: ai_preset_val,
            ai_preferred_range,
            ai_primary_skill,
            agent_bridge_dir,
        };

        let prepared = prepare_isolated_instance(
            &readiness.ship_dir,
            &readiness.work_dir,
            role_dir_name,
            mod_source,
            readiness.loader_dll_source.as_deref(),
            &overrides,
        )?;

        proc_spec.executable = prepared.executable.clone();
        proc_spec.command_line_preview =
            format_command_preview(&proc_spec.executable, &proc_spec.args);
        proc_spec.env.insert(
            "H2T_SAVED_GAMES_DIR".to_string(),
            prepared.saved_games_dir.to_string_lossy().to_string(),
        );
        proc_spec.env.insert(
            "H2T_INSTANCE_DIR".to_string(),
            prepared.instance_dir.to_string_lossy().to_string(),
        );
        proc_spec.env.insert(
            "H2T_INSTANCE_ID".to_string(),
            prepared.role_dir_name.clone(),
        );
        if let Some(bridge_dir) = prepared.agent_bridge_dir.as_ref() {
            proc_spec.env.insert(
                "H2T_AGENT_BRIDGE_DIR".to_string(),
                bridge_dir.to_string_lossy().to_string(),
            );
        }
        proc_spec.env.insert("rom_enabled".to_string(), "true".to_string());
        let isolated_ship_str = prepared.ship_dir.to_string_lossy().to_string();
        proc_spec.env.insert("rom_modding_root_folder".to_string(), isolated_ship_str.clone());
        proc_spec.env.insert("H2T_SAMPLER_SCRATCH_SHIP".to_string(), isolated_ship_str);
        prepared_list.push(prepared);
    }

    Ok((assembled, prepared_list))
}

#[derive(Debug)]
struct ManagedProcess {
    record: SpawnedProcessRecord,
    child: Child,
    started_at_ms: u64,
    recorded_exit: bool,
}

fn push_artifact_dir_unique(
    list: &mut Vec<(String, PathBuf)>,
    tag: impl Into<String>,
    dir: PathBuf,
) {
    if ensure_not_saved_games(&dir).is_err() {
        return;
    }
    let tag_str = tag.into();
    if !list.iter().any(|(_, existing)| existing == &dir) {
        list.push((tag_str, dir));
    }
}

fn collect_artifact_dirs_from_specs(
    list: &mut Vec<(String, PathBuf)>,
    specs: &[ProcessLaunchSpec],
) {
    for spec in specs {
        if let Some(inst_dir) = spec
            .env
            .get("H2T_INSTANCE_DIR")
            .map(|s| s.trim())
            .filter(|s| !s.is_empty())
        {
            push_artifact_dir_unique(list, spec.role.clone(), PathBuf::from(inst_dir));
        }
        if let Some(bridge_dir) = spec
            .env
            .get("H2T_AGENT_BRIDGE_DIR")
            .map(|s| s.trim())
            .filter(|s| !s.is_empty())
        {
            push_artifact_dir_unique(list, "agent_bridge", PathBuf::from(bridge_dir));
        }
        if let Some(ship_dir) = spec
            .env
            .get("H2T_SAMPLER_SCRATCH_SHIP")
            .map(|s| s.trim())
            .filter(|s| !s.is_empty())
        {
            push_artifact_dir_unique(
                list,
                format!("{}_rom", spec.role),
                PathBuf::from(ship_dir).join("ReturnOfModding"),
            );
        }
    }
}

fn extract_sanitized_config_snapshot(plan: &LaunchPlan) -> SessionConfigSnapshot {
    let transport = match plan.mode {
        ConnectionMode::Steam => "steam",
        ConnectionMode::Cloud | ConnectionMode::Lan => "tcp",
    };
    let auth_env = plan
        .processes
        .iter()
        .find(|p| p.role == "authority")
        .or_else(|| plan.processes.first())
        .map(|p| &p.env);
    let ai_env = plan
        .processes
        .iter()
        .find(|p| p.role == "ai_client")
        .map(|p| &p.env);
    let language = plan.processes.iter().find_map(|p| {
        p.args
            .iter()
            .find_map(|arg| arg.strip_prefix("/lang=").map(ToString::to_string))
    });
    SessionConfigSnapshot {
        action: Some(plan.action.clone()),
        mode: Some(plan.mode.as_str().to_string()),
        transport: Some(transport.to_string()),
        with_client: Some(plan.with_client),
        with_ai_client: Some(plan.with_ai_client),
        ai_high_graphics: Some(plan.ai_high_graphics),
        ai_audio: Some(plan.ai_audio),
        player_port: auth_env
            .and_then(|e| e.get("H2T_PLAYER_PORT"))
            .and_then(|v| v.parse::<u16>().ok()),
        web_bind: auth_env.and_then(|e| e.get("H2T_WEB_BIND")).cloned(),
        web_port: auth_env
            .and_then(|e| e.get("H2T_WEB_PORT"))
            .and_then(|v| v.parse::<u16>().ok()),
        max_players: auth_env
            .and_then(|e| e.get("H2T_MAX_PLAYERS"))
            .and_then(|v| v.parse::<u8>().ok()),
        save_id: auth_env.and_then(|e| e.get("H2T_SAVE_ID")).cloned(),
        ai_preset: ai_env.and_then(|e| e.get("H2T_AI_PRESET")).cloned(),
        language,
    }
}

fn make_session_process_entry(mp: &ManagedProcess) -> SessionProcessEntry {
    let log_file = mp
        .record
        .log_path
        .file_name()
        .map(|n| n.to_string_lossy().into_owned())
        .unwrap_or_else(|| format!("{}.log", mp.record.role));
    SessionProcessEntry {
        role: mp.record.role.clone(),
        label: Some(mp.record.label.clone()),
        pid: mp.record.pid,
        log_file,
        started_at_ms: Some(mp.started_at_ms),
        exited_at_ms: None,
        exit_code: mp.record.exit_code,
    }
}

/// Manages the lifecycle of real game processes spawned by a launch plan.
#[derive(Debug)]
pub struct RunningSession {
    action: String,
    mode: ConnectionMode,
    invite: Option<InviteBundle>,
    session_id: String,
    git_commit: String,
    logs_dir: PathBuf,
    children: Vec<ManagedProcess>,
    artifact_search_dirs: Vec<(String, PathBuf)>,
    any_unexpected_crash: bool,
    finalized: bool,
}

impl RunningSession {
    pub fn session_id(&self) -> &str {
        &self.session_id
    }

    pub fn git_commit(&self) -> &str {
        &self.git_commit
    }

    pub fn session_log_dir(&self) -> &Path {
        &self.logs_dir
    }

    /// Registers an additional runtime/control directory whose read-only status snapshots
    /// (`status.txt`, `player-observe.json`, etc.) will be frozen into `artifacts/` on crash or stop.
    pub fn add_artifact_search_dir(&mut self, tag: impl Into<String>, dir: PathBuf) {
        push_artifact_dir_unique(&mut self.artifact_search_dirs, tag, dir);
    }

    fn handle_observed_exit(
        logs_dir: &Path,
        artifact_search_dirs: &[(String, PathBuf)],
        any_unexpected_crash: &mut bool,
        mp: &mut ManagedProcess,
        exit_code: Option<i32>,
    ) {
        mp.record.alive = false;
        mp.record.exit_code = exit_code;
        if !mp.recorded_exit {
            mp.recorded_exit = true;
            let is_crash = exit_code != Some(0);
            if is_crash {
                *any_unexpected_crash = true;
            }
            let _ = record_session_process_exit(
                logs_dir,
                &mp.record.role,
                mp.record.pid,
                exit_code,
                is_crash,
            );
            if is_crash {
                let _ = freeze_session_artifacts(logs_dir, artifact_search_dirs);
            }
        }
    }

    /// Polls every spawned child process (`try_wait`) and returns an up-to-date status report.
    pub fn poll_status(&mut self) -> SessionStatusReport {
        let mut running_count = 0usize;
        let mut records = Vec::with_capacity(self.children.len());
        for mp in &mut self.children {
            if mp.record.alive {
                match mp.child.try_wait() {
                    Ok(Some(status)) => {
                        Self::handle_observed_exit(
                            &self.logs_dir,
                            &self.artifact_search_dirs,
                            &mut self.any_unexpected_crash,
                            mp,
                            status.code(),
                        );
                    }
                    Ok(None) => {
                        running_count += 1;
                    }
                    Err(_) => {
                        mp.record.alive = false;
                    }
                }
            }
            records.push(mp.record.clone());
        }

        SessionStatusReport {
            active: running_count > 0,
            action: self.action.clone(),
            mode: Some(self.mode),
            running_count,
            processes: records,
            invite: self.invite.clone(),
            logs_dir: Some(self.logs_dir.clone()),
            session_id: Some(self.session_id.clone()),
            session_log_dir: Some(self.logs_dir.clone()),
            git_commit: Some(self.git_commit.clone()),
            message: None,
        }
    }

    /// Gracefully terminates every still-running process spawned by this session, freezes
    /// runtime status snapshots into `artifacts/`, and finalizes `session.json` / `events.jsonl`.
    pub fn stop_all(&mut self) -> SessionStatusReport {
        for mp in &mut self.children {
            if !mp.record.alive {
                continue;
            }
            // If a process already exited before stop_all(), record its real outcome (including crash).
            if let Ok(Some(status)) = mp.child.try_wait() {
                Self::handle_observed_exit(
                    &self.logs_dir,
                    &self.artifact_search_dirs,
                    &mut self.any_unexpected_crash,
                    mp,
                    status.code(),
                );
                continue;
            }

            #[cfg(target_os = "windows")]
            {
                use std::os::windows::process::CommandExt;
                const CREATE_NO_WINDOW: u32 = 0x0800_0000;
                let _ = Command::new("taskkill")
                    .creation_flags(CREATE_NO_WINDOW)
                    .args(["/PID", &mp.record.pid.to_string(), "/T", "/F"])
                    .stdin(Stdio::null())
                    .stdout(Stdio::null())
                    .stderr(Stdio::null())
                    .status();
            }

            let _ = mp.child.kill();
            if let Ok(status) = mp.child.wait() {
                mp.record.exit_code = status.code();
            }
            mp.record.alive = false;
            if !mp.recorded_exit {
                mp.recorded_exit = true;
                let _ = record_session_process_exit(
                    &self.logs_dir,
                    &mp.record.role,
                    mp.record.pid,
                    mp.record.exit_code,
                    false,
                );
            }
        }

        let frozen = freeze_session_artifacts(&self.logs_dir, &self.artifact_search_dirs)
            .unwrap_or_default();
        if !self.finalized {
            let outcome = if self.any_unexpected_crash {
                SessionOutcome::ProcessCrashed
            } else {
                SessionOutcome::CleanStop
            };
            let _ = finalize_session_metadata(&self.logs_dir, outcome, &frozen, None);
            self.finalized = true;
        }

        let mut report = self.poll_status();
        report.message = Some("All launcher-managed game processes have been stopped.".to_string());
        report
    }

    /// Returns whether at least one managed child process with the given `role` is still alive.
    pub fn has_alive_role(&mut self, role: &str) -> bool {
        let mut found_alive = false;
        for mp in &mut self.children {
            if mp.record.role != role {
                continue;
            }
            if mp.record.alive {
                match mp.child.try_wait() {
                    Ok(Some(status)) => {
                        Self::handle_observed_exit(
                            &self.logs_dir,
                            &self.artifact_search_dirs,
                            &mut self.any_unexpected_crash,
                            mp,
                            status.code(),
                        );
                    }
                    Ok(None) => {
                        found_alive = true;
                    }
                    Err(_) => {
                        mp.record.alive = false;
                    }
                }
            }
        }
        found_alive
    }

    /// Spawns additional processes (e.g. Stage 2 foreground `client` and optional `ai_client`)
    /// without restarting or disturbing existing processes such as the background `authority`,
    /// and registers them into this session's PID tracking and `stop_all()` lifecycle.
    pub fn append_specs(
        &mut self,
        specs: &[ProcessLaunchSpec],
    ) -> H2tResult<Vec<SpawnedProcessRecord>> {
        if specs.is_empty() {
            return Err(H2tError::validation(
                "empty_launch_plan",
                "no processes provided to append to running session",
            ));
        }
        ensure_not_saved_games(&self.logs_dir)?;
        for spec in specs {
            if !spec.executable.is_file() {
                return Err(H2tError::not_found(
                    "executable_missing",
                    format!(
                        "executable for role {:?} does not exist: {}",
                        spec.role,
                        spec.executable.display()
                    ),
                ));
            }
        }
        fs::create_dir_all(&self.logs_dir)?;

        let mut ai_client_pid: Option<u32> = None;
        for mp in &mut self.children {
            if mp.record.role == "ai_client" && mp.record.alive {
                match mp.child.try_wait() {
                    Ok(Some(status)) => {
                        mp.record.alive = false;
                        mp.record.exit_code = status.code();
                    }
                    Ok(None) => {
                        ai_client_pid = Some(mp.record.pid);
                    }
                    Err(_) => {
                        mp.record.alive = false;
                    }
                }
            }
        }

        let mut spawned: Vec<ManagedProcess> = Vec::with_capacity(specs.len());
        for (idx, spec) in specs.iter().enumerate() {
            match spawn_spec_with_ai_pid(spec, &self.logs_dir, &mut ai_client_pid) {
                Ok(mp) => spawned.push(mp),
                Err(err) => {
                    // Roll back only processes started in this append call; leave existing authority intact.
                    for mut prev in spawned {
                        let _ = prev.child.kill();
                        let _ = prev.child.wait();
                    }
                    return Err(err);
                }
            }
            if spec.role == "client" && specs[idx + 1..].iter().any(|s| s.role == "ai_client") {
                std::thread::sleep(Duration::from_millis(DEFAULT_CLIENT_BEFORE_AI_STAGGER_MS));
            }
        }

        collect_artifact_dirs_from_specs(&mut self.artifact_search_dirs, specs);
        for mp in &spawned {
            let _ = record_session_process_spawn(&self.logs_dir, make_session_process_entry(mp));
        }
        let new_records: Vec<SpawnedProcessRecord> =
            spawned.iter().map(|mp| mp.record.clone()).collect();
        self.children.extend(spawned);
        Ok(new_records)
    }

    pub fn records(&self) -> Vec<SpawnedProcessRecord> {
        self.children.iter().map(|c| c.record.clone()).collect()
    }
}

fn write_ai_guest_pid_file(spec: &ProcessLaunchSpec, pid: u32) -> H2tResult<()> {
    if let Some(raw_dir) = spec
        .env
        .get("H2T_AGENT_BRIDGE_DIR")
        .map(|s| s.trim())
        .filter(|s| !s.is_empty())
    {
        let bridge_dir = PathBuf::from(raw_dir);
        ensure_not_saved_games(&bridge_dir)?;
        fs::create_dir_all(&bridge_dir)?;
        fs::write(bridge_dir.join("ai-guest.pid"), pid.to_string())?;
    }
    Ok(())
}

fn spawn_spec_with_ai_pid(
    spec: &ProcessLaunchSpec,
    logs_dir: &Path,
    ai_client_pid: &mut Option<u32>,
) -> H2tResult<ManagedProcess> {
    let mut effective_spec;
    let spec_ref = if spec.role == "agent_runner" && !spec.env.contains_key("H2T_OWN_GAME_PID") {
        if let Some(pid) = *ai_client_pid {
            effective_spec = spec.clone();
            effective_spec
                .env
                .insert("H2T_OWN_GAME_PID".to_string(), pid.to_string());
            &effective_spec
        } else {
            spec
        }
    } else {
        spec
    };

    let mp = spawn_single_process(spec_ref, logs_dir)?;
    if spec_ref.role == "ai_client" {
        let pid = mp.record.pid;
        *ai_client_pid = Some(pid);
        if let Err(err) = write_ai_guest_pid_file(spec_ref, pid) {
            let mut child = mp.child;
            let _ = child.kill();
            let _ = child.wait();
            return Err(err);
        }
    }
    Ok(mp)
}

fn spawn_single_process(spec: &ProcessLaunchSpec, logs_dir: &Path) -> H2tResult<ManagedProcess> {
    let safe_log_stem: String = spec
        .role
        .chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || c == '-' || c == '_' {
                c
            } else {
                '_'
            }
        })
        .collect();
    let log_path = logs_dir.join(format!("{safe_log_stem}.log"));
    let stdout_file = fs::File::create(&log_path)?;
    let stderr_file = stdout_file.try_clone()?;

    let mut cmd = Command::new(&spec.executable);
    cmd.args(&spec.args)
        .envs(&spec.env)
        .stdin(Stdio::null())
        .stdout(Stdio::from(stdout_file))
        .stderr(Stdio::from(stderr_file));

    #[cfg(target_os = "windows")]
    if spec.role == "agent_runner" {
        use std::os::windows::process::CommandExt;
        const CREATE_NO_WINDOW: u32 = 0x0800_0000;
        cmd.creation_flags(CREATE_NO_WINDOW);
    }

    if spec.role == "agent_runner" {
        if let Some(bridge_dir) = spec.env.get("H2T_AGENT_BRIDGE_DIR").map(PathBuf::from) {
            if bridge_dir.is_dir() {
                cmd.current_dir(&bridge_dir);
            }
        }
    } else if let Some(work_parent) = spec.executable.parent() {
        if work_parent.is_dir() {
            cmd.current_dir(work_parent);
        }
    }

    match cmd.spawn() {
        Ok(child) => {
            let pid = child.id();
            if spec.role == "authority"
                && spec.env.get("H2T_HEADLESS").map(String::as_str) == Some("1")
            {
                let web_bind = spec
                    .env
                    .get("H2T_WEB_BIND")
                    .cloned()
                    .unwrap_or_else(|| "127.0.0.1".to_string());
                let web_port = spec
                    .env
                    .get("H2T_WEB_PORT")
                    .and_then(|s| s.parse::<u16>().ok())
                    .unwrap_or(27781);
                schedule_hide_headless_windows(pid, web_bind, web_port);
            } else if spec.role == "ai_client" {
                schedule_lock_ai_client_window(pid);
            }
            Ok(ManagedProcess {
                record: SpawnedProcessRecord {
                    role: spec.role.clone(),
                    label: spec.label.clone(),
                    pid,
                    executable: spec.executable.clone(),
                    log_path,
                    alive: true,
                    exit_code: None,
                },
                child,
                started_at_ms: crate::session_log::now_ms(),
                recorded_exit: false,
            })
        }
        Err(err) => Err(H2tError::Bridge(format!(
            "failed spawning {} ({}): {err}",
            spec.role,
            spec.executable.display()
        ))),
    }
}

#[cfg(windows)]
fn schedule_hide_headless_windows(pid: u32, web_bind: String, web_port: u16) {
    type Hwnd = *mut std::ffi::c_void;
    type Bool = i32;
    type Lparam = isize;
    const SW_HIDE: i32 = 0;
    const SWP_NOSIZE: u32 = 0x0001;
    const SWP_NOZORDER: u32 = 0x0004;
    const SWP_NOACTIVATE: u32 = 0x0010;
    const SWP_SHOWWINDOW: u32 = 0x0040;
    // Wait until authWeb (/api/status) responds 200 OK before hiding the authority window.
    // Calling SW_HIDE before D3D12 + Launch.pkg + ImGui finish initializing stalls Present
    // and prevents Lua's authWeb frame pump from running (see tools/dual/dual.ps1:170-185).
    const MAX_READY_POLLS: usize = 180; // up to 90s at 500ms cadence
    const READY_POLL_INTERVAL_MS: u64 = 500;
    const MAX_HIDE_POLLS: usize = 30;
    const HIDE_POLL_INTERVAL_MS: u64 = 200;

    #[link(name = "user32")]
    extern "system" {
        fn EnumWindows(
            cb: unsafe extern "system" fn(Hwnd, Lparam) -> Bool,
            lparam: Lparam,
        ) -> Bool;
        fn GetWindowThreadProcessId(hwnd: Hwnd, lpdw_process_id: *mut u32) -> u32;
        fn IsWindowVisible(hwnd: Hwnd) -> Bool;
        fn ShowWindow(hwnd: Hwnd, n_cmd_show: i32) -> Bool;
        fn SetWindowPos(
            hwnd: Hwnd,
            hwnd_insert_after: Hwnd,
            x: i32,
            y: i32,
            cx: i32,
            cy: i32,
            flags: u32,
        ) -> Bool;
    }

    struct HideCtx {
        target_pid: u32,
        hidden_hwnds: Vec<usize>,
    }

    unsafe extern "system" fn enum_cb(hwnd: Hwnd, lparam: Lparam) -> Bool {
        let ctx = &mut *(lparam as *mut HideCtx);
        let mut win_pid: u32 = 0;
        GetWindowThreadProcessId(hwnd, &mut win_pid);
        if win_pid == ctx.target_pid && IsWindowVisible(hwnd) != 0 {
            ShowWindow(hwnd, SW_HIDE);
            ctx.hidden_hwnds.push(hwnd as usize);
        }
        1
    }

    let status_url = format!("http://{web_bind}:{web_port}/api/status");
    let probe_status_ok = move |timeout_ms: u64| -> bool {
        ureq::get(&status_url)
            .timeout(Duration::from_millis(timeout_ms))
            .call()
            .map(|resp| resp.status() == 200)
            .unwrap_or(false)
    };

    std::thread::spawn(move || {
        let mut ready = false;
        for _ in 0..MAX_READY_POLLS {
            std::thread::sleep(Duration::from_millis(READY_POLL_INTERVAL_MS));
            if probe_status_ok(800) {
                ready = true;
                break;
            }
        }
        if !ready {
            return;
        }
        let mut hidden_hwnds: Vec<usize> = Vec::new();
        for _ in 0..MAX_HIDE_POLLS {
            let mut ctx = HideCtx {
                target_pid: pid,
                hidden_hwnds: Vec::new(),
            };
            unsafe {
                EnumWindows(enum_cb, (&mut ctx as *mut HideCtx) as Lparam);
            }
            if !ctx.hidden_hwnds.is_empty() {
                hidden_hwnds.extend(ctx.hidden_hwnds);
                std::thread::sleep(Duration::from_millis(600));
                let mut follow = HideCtx {
                    target_pid: pid,
                    hidden_hwnds: Vec::new(),
                };
                unsafe {
                    EnumWindows(enum_cb, (&mut follow as *mut HideCtx) as Lparam);
                }
                hidden_hwnds.extend(follow.hidden_hwnds);
                break;
            }
            std::thread::sleep(Duration::from_millis(HIDE_POLL_INTERVAL_MS));
        }

        // Verify authWeb still ticks after SW_HIDE. Some hybrid/Optimus GPU drivers throttle
        // D3D12 Present() on SW_HIDE windows; if so, recover automatically by placing the tiny
        // borderless window off-screen without stealing focus.
        if !hidden_hwnds.is_empty() {
            std::thread::sleep(Duration::from_millis(1200));
            if !probe_status_ok(1500) && !probe_status_ok(1500) {
                for raw in hidden_hwnds {
                    unsafe {
                        SetWindowPos(
                            raw as Hwnd,
                            std::ptr::null_mut(),
                            -32000,
                            -32000,
                            0,
                            0,
                            SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE | SWP_SHOWWINDOW,
                        );
                    }
                }
            }
        }
    });
}

#[cfg(not(windows))]
fn schedule_hide_headless_windows(_pid: u32, _web_bind: String, _web_port: u16) {}

/// D135: Hard-locks Win32 input on the AI client window (`EnableWindow(hwnd, 0)` +
/// `WS_EX_NOACTIVATE` + `HWND_BOTTOM`) so keyboard/mouse clicks never control the AI
/// or steal focus from the foreground human player window, while keeping rendering intact.
#[cfg(windows)]
fn schedule_lock_ai_client_window(pid: u32) {
    type Hwnd = *mut std::ffi::c_void;
    type Bool = i32;
    type Lparam = isize;
    const GWL_EXSTYLE: i32 = -20;
    const WS_EX_NOACTIVATE: i32 = 0x0800_0000;
    const HWND_BOTTOM: Hwnd = 1usize as Hwnd;
    const SWP_NOSIZE: u32 = 0x0001;
    const SWP_NOMOVE: u32 = 0x0002;
    const SWP_NOACTIVATE: u32 = 0x0010;
    const MAX_LOCK_POLLS: usize = 300; // up to 90s at 300ms cadence
    const LOCK_POLL_INTERVAL_MS: u64 = 300;

    #[link(name = "user32")]
    extern "system" {
        fn EnumWindows(
            cb: unsafe extern "system" fn(Hwnd, Lparam) -> Bool,
            lparam: Lparam,
        ) -> Bool;
        fn GetWindowThreadProcessId(hwnd: Hwnd, lpdw_process_id: *mut u32) -> u32;
        fn IsWindowVisible(hwnd: Hwnd) -> Bool;
        fn EnableWindow(hwnd: Hwnd, b_enable: Bool) -> Bool;
        fn GetWindowLongW(hwnd: Hwnd, n_index: i32) -> i32;
        fn SetWindowLongW(hwnd: Hwnd, n_index: i32, dw_new_long: i32) -> i32;
        fn SetWindowPos(
            hwnd: Hwnd,
            hwnd_insert_after: Hwnd,
            x: i32,
            y: i32,
            cx: i32,
            cy: i32,
            flags: u32,
        ) -> Bool;
    }

    struct LockCtx {
        target_pid: u32,
        locked_count: usize,
    }

    unsafe extern "system" fn enum_lock_cb(hwnd: Hwnd, lparam: Lparam) -> Bool {
        let ctx = &mut *(lparam as *mut LockCtx);
        let mut win_pid: u32 = 0;
        GetWindowThreadProcessId(hwnd, &mut win_pid);
        if win_pid == ctx.target_pid && IsWindowVisible(hwnd) != 0 {
            EnableWindow(hwnd, 0);
            let ex_style = GetWindowLongW(hwnd, GWL_EXSTYLE);
            if (ex_style & WS_EX_NOACTIVATE) == 0 {
                SetWindowLongW(hwnd, GWL_EXSTYLE, ex_style | WS_EX_NOACTIVATE);
            }
            SetWindowPos(
                hwnd,
                HWND_BOTTOM,
                0,
                0,
                0,
                0,
                SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE,
            );
            ctx.locked_count += 1;
        }
        1
    }

    std::thread::spawn(move || {
        let mut found = false;
        for _ in 0..MAX_LOCK_POLLS {
            let mut ctx = LockCtx {
                target_pid: pid,
                locked_count: 0,
            };
            unsafe {
                EnumWindows(enum_lock_cb, (&mut ctx as *mut LockCtx) as Lparam);
            }
            if ctx.locked_count > 0 {
                found = true;
                break;
            }
            std::thread::sleep(Duration::from_millis(LOCK_POLL_INTERVAL_MS));
        }
        if found {
            // Re-check 1s later in case a splash or recreated window replaced the initial HWND.
            std::thread::sleep(Duration::from_millis(1000));
            let mut follow = LockCtx {
                target_pid: pid,
                locked_count: 0,
            };
            unsafe {
                EnumWindows(enum_lock_cb, (&mut follow as *mut LockCtx) as Lparam);
            }
        }
    });
}

#[cfg(not(windows))]
fn schedule_lock_ai_client_window(_pid: u32) {}

/// Options controlling per-session commit-tagged log directory creation and process stagger.
#[derive(Debug, Clone, Default)]
pub struct SpawnSessionOptions<'a> {
    pub authority_stagger: Duration,
    pub max_session_logs: Option<usize>,
    pub repo_dir: Option<&'a Path>,
    pub git_commit_override: Option<&'a str>,
}

fn infer_config_dir_from_logs_root(logs_root: &Path) -> Option<PathBuf> {
    let logs_name = logs_root.file_name()?.to_str()?;
    if !logs_name.eq_ignore_ascii_case("logs") {
        return None;
    }
    let runtime_dir = logs_root.parent()?;
    let runtime_name = runtime_dir.file_name()?.to_str()?;
    if !runtime_name.eq_ignore_ascii_case("runtime") {
        return None;
    }
    runtime_dir.parent().map(Path::to_path_buf)
}

/// Spawns all processes in a non-dry-run `LaunchPlan` with a 500ms stagger after the authority,
/// writing all child logs into a dedicated commit-tagged per-session directory under `logs_dir`.
pub fn spawn_launch_plan(plan: &LaunchPlan, logs_dir: &Path) -> H2tResult<RunningSession> {
    spawn_launch_plan_with_delay(
        plan,
        logs_dir,
        Duration::from_millis(DEFAULT_AUTHORITY_STAGGER_MS),
    )
}

/// Spawns all processes in a non-dry-run `LaunchPlan` with a configurable post-authority delay,
/// writing all child logs into a dedicated commit-tagged per-session directory under `logs_dir`.
pub fn spawn_launch_plan_with_delay(
    plan: &LaunchPlan,
    logs_dir: &Path,
    authority_stagger: Duration,
) -> H2tResult<RunningSession> {
    spawn_launch_plan_with_options(
        plan,
        logs_dir,
        &SpawnSessionOptions {
            authority_stagger,
            max_session_logs: None,
            repo_dir: None,
            git_commit_override: None,
        },
    )
}

/// Spawns all processes in a non-dry-run `LaunchPlan` into a freshly created commit-tagged
/// per-session directory (`<logs_root>/sessions/<YYYYMMDD-HHMMSS>_<shortCommit>[_<seq>]/`),
/// pruning older sessions beyond `max_session_logs`.
pub fn spawn_launch_plan_with_options(
    plan: &LaunchPlan,
    logs_root: &Path,
    opts: &SpawnSessionOptions<'_>,
) -> H2tResult<RunningSession> {
    if plan.dry_run {
        return Err(H2tError::validation(
            "dry_run_cannot_spawn",
            "cannot spawn a LaunchPlan with dry_run=true",
        ));
    }
    ensure_not_saved_games(logs_root)?;
    if plan.processes.is_empty() {
        return Err(H2tError::validation(
            "empty_launch_plan",
            "launch plan contains no processes to spawn",
        ));
    }

    // Validate every executable exists BEFORE creating a session dir or spawning any child process.
    for spec in &plan.processes {
        if !spec.executable.is_file() {
            return Err(H2tError::not_found(
                "executable_missing",
                format!(
                    "executable for role {:?} does not exist: {}",
                    spec.role,
                    spec.executable.display()
                ),
            ));
        }
    }

    let roles: Vec<String> = plan.processes.iter().map(|p| p.role.clone()).collect();
    let transport = match plan.mode {
        ConnectionMode::Steam => "steam",
        ConnectionMode::Cloud | ConnectionMode::Lan => "tcp",
    };
    let config_snapshot = extract_sanitized_config_snapshot(plan);
    let create_opts = SessionCreateOptions {
        mode: plan.mode.as_str(),
        transport: Some(transport),
        roles: &roles,
        config_snapshot: Some(config_snapshot),
        repo_dir: opts.repo_dir,
        git_commit_override: opts.git_commit_override,
        git_branch_override: None,
        git_dirty_override: None,
        started_at_ms_override: None,
    };
    let session_meta = if let Some(cfg_dir) = infer_config_dir_from_logs_root(logs_root) {
        let max_logs = opts.max_session_logs.unwrap_or_else(|| {
            load_config(&cfg_dir)
                .map(|c| c.max_session_logs)
                .unwrap_or(DEFAULT_MAX_SESSION_LOGS)
        });
        create_session_dir(&cfg_dir, max_logs, &create_opts)?
    } else {
        let max_logs = opts.max_session_logs.unwrap_or(DEFAULT_MAX_SESSION_LOGS);
        create_session_dir_in_logs_root(logs_root, max_logs, &create_opts)?
    };
    let session_logs_dir = session_meta.log_dir.clone();

    let mut artifact_search_dirs: Vec<(String, PathBuf)> = Vec::new();
    if let Some(work_dir) = logs_root.parent() {
        push_artifact_dir_unique(&mut artifact_search_dirs, "runtime", work_dir.to_path_buf());
    }
    collect_artifact_dirs_from_specs(&mut artifact_search_dirs, &plan.processes);

    let mut spawned: Vec<ManagedProcess> = Vec::with_capacity(plan.processes.len());
    let total = plan.processes.len();
    let mut ai_client_pid: Option<u32> = None;

    for (idx, spec) in plan.processes.iter().enumerate() {
        match spawn_spec_with_ai_pid(spec, &session_logs_dir, &mut ai_client_pid) {
            Ok(mp) => {
                let _ = record_session_process_spawn(
                    &session_logs_dir,
                    make_session_process_entry(&mp),
                );
                spawned.push(mp);
            }
            Err(err) => {
                // Roll back any already-spawned processes so we never leak orphans on partial failure.
                for mut prev in spawned {
                    let _ = prev.child.kill();
                    let _ = prev.child.wait();
                }
                let frozen = freeze_session_artifacts(&session_logs_dir, &artifact_search_dirs)
                    .unwrap_or_default();
                let _ = finalize_session_metadata(
                    &session_logs_dir,
                    SessionOutcome::StartupFailed,
                    &frozen,
                    Some(&err.to_string()),
                );
                return Err(err);
            }
        }

        if spec.role == "authority" && idx + 1 < total && !opts.authority_stagger.is_zero() {
            std::thread::sleep(opts.authority_stagger);
        } else if spec.role == "client"
            && !opts.authority_stagger.is_zero()
            && plan.processes[idx + 1..].iter().any(|s| s.role == "ai_client")
        {
            std::thread::sleep(Duration::from_millis(DEFAULT_CLIENT_BEFORE_AI_STAGGER_MS));
        }
    }

    Ok(RunningSession {
        action: plan.action.clone(),
        mode: plan.mode,
        invite: plan.invite.clone(),
        session_id: session_meta.session_id,
        git_commit: session_meta.git_commit,
        logs_dir: session_logs_dir,
        children: spawned,
        artifact_search_dirs,
        any_unexpected_crash: false,
        finalized: false,
    })
}

// ============================================================================
// D130: Live lobby polling & Steam action client against authority authWeb
// ============================================================================

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct LobbyMemberInfo {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub member_id: Option<String>,
    pub name: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub steam_id64: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub seat: Option<u8>,
    pub is_owner: bool,
    pub online: bool,
    /// `"host" | "friend" | "player" | "ai"`
    pub kind: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub has_game: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ready: Option<bool>,
}

fn default_true() -> bool {
    true
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct LobbyLiveStatus {
    pub reachable: bool,
    pub authority_running: bool,
    pub game_client_running: bool,
    pub mode: ConnectionMode,
    pub steam_available: bool,
    pub steam_state: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub room_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub room_phase: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub save_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub save_name: Option<String>,
    #[serde(default = "default_true")]
    pub is_host: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub my_ready: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub my_has_game: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub game_join_uri: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub lobby_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub host_steam_id64: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub host_name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub invite_uri: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub h2t_uri: Option<String>,
    pub member_count: usize,
    pub max_players: u8,
    pub members: Vec<LobbyMemberInfo>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
}

fn parse_base_url_host_port(base_url: &str) -> (String, u16) {
    let stripped = base_url
        .trim()
        .strip_prefix("http://")
        .or_else(|| base_url.trim().strip_prefix("https://"))
        .unwrap_or(base_url.trim());
    let host_port = stripped.split('/').next().unwrap_or("");
    if let Some((host, port_str)) = host_port.rsplit_once(':') {
        if let Ok(port) = port_str.parse::<u16>() {
            let h = if host.is_empty() { "127.0.0.1" } else { host };
            return (h.to_string(), port);
        }
    }
    if !host_port.is_empty() {
        return (host_port.to_string(), 27781);
    }
    ("127.0.0.1".to_string(), 27781)
}

fn non_empty_json_str(val: Option<&serde_json::Value>) -> Option<String> {
    val.and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(ToString::to_string)
}

fn unreachable_lobby_status(
    mode: ConnectionMode,
    max_players: u8,
    authority_running: bool,
    game_client_running: bool,
    err: String,
) -> LobbyLiveStatus {
    LobbyLiveStatus {
        reachable: false,
        authority_running,
        game_client_running,
        mode,
        steam_available: false,
        steam_state: if authority_running {
            "starting".to_string()
        } else {
            "stopped".to_string()
        },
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
        max_players,
        members: Vec::new(),
        error: Some(err),
    }
}

/// Polls the running authority's `authWeb` (`GET {base_url}/api/status`) with a 1.5s timeout
/// and parses Steam Lobby + online seat membership aligned with `src/authority/web.lua`.
///
/// Never blocks or panics if the authority is still starting up: returns `reachable: false`
/// with a diagnostic `error` message.
#[allow(clippy::too_many_arguments)]
pub fn poll_authority_lobby_status(
    base_url: &str,
    mode: ConnectionMode,
    lan_host: &str,
    player_port: u16,
    max_players: u8,
    authority_running: bool,
    game_client_running: bool,
) -> LobbyLiveStatus {
    let trimmed_base = base_url.trim().trim_end_matches('/');
    if trimmed_base.is_empty() {
        return unreachable_lobby_status(
            mode,
            max_players,
            authority_running,
            game_client_running,
            "authority web base_url is empty".to_string(),
        );
    }

    let url = format!("{trimmed_base}/api/status");
    let resp = match ureq::get(&url)
        .timeout(Duration::from_millis(DEFAULT_LOBBY_POLL_TIMEOUT_MS))
        .call()
    {
        Ok(r) => r,
        Err(err) => {
            return unreachable_lobby_status(
                mode,
                max_players,
                authority_running,
                game_client_running,
                format!("authority status unreachable: {err}"),
            );
        }
    };

    let mut body = String::new();
    if let Err(err) = resp
        .into_reader()
        .take(MAX_AUTH_WEB_BODY_BYTES)
        .read_to_string(&mut body)
    {
        return unreachable_lobby_status(
            mode,
            max_players,
            authority_running,
            game_client_running,
            format!("failed reading authority status body: {err}"),
        );
    }

    let json: serde_json::Value = match serde_json::from_str(&body) {
        Ok(v) => v,
        Err(err) => {
            return unreachable_lobby_status(
                mode,
                max_players,
                authority_running,
                game_client_running,
                format!("invalid JSON from authority status: {err}"),
            );
        }
    };

    let reported_max = json
        .get("maxPlayers")
        .and_then(|v| v.as_u64())
        .map(|n| n.clamp(1, 16) as u8)
        .unwrap_or(max_players);

    let steam = json.get("steam");
    let steam_available = steam
        .and_then(|s| s.get("available"))
        .and_then(|v| v.as_bool())
        .unwrap_or(false);
    let steam_state = steam
        .and_then(|s| s.get("state"))
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or(if steam_available { "idle" } else { "unavailable" })
        .to_string();
    let lobby_id = steam.and_then(|s| non_empty_json_str(s.get("lobbyId")));
    let steam_user = steam.and_then(|s| s.get("user"));
    let host_steam_id64 = steam
        .and_then(|s| non_empty_json_str(s.get("hostSteamId64")))
        .or_else(|| steam_user.and_then(|u| non_empty_json_str(u.get("steamId64"))));
    let mut host_name = steam_user.and_then(|u| non_empty_json_str(u.get("name")));

    let steam_error = steam.and_then(|s| {
        non_empty_json_str(s.get("lastError"))
            .or_else(|| non_empty_json_str(s.get("listenerError")))
    });

    // Merge Steam Lobby members + online seats (deduped by steamId64 or case-insensitive name).
    let mut members: Vec<LobbyMemberInfo> = Vec::new();

    if let Some(steam_members) = steam
        .and_then(|s| s.get("members"))
        .and_then(|v| v.as_array())
    {
        for m in steam_members {
            let sid = non_empty_json_str(m.get("steamId64"));
            let name = non_empty_json_str(m.get("name"))
                .or_else(|| sid.clone())
                .unwrap_or_else(|| "Steam Player".to_string());
            let is_owner = m
                .get("owner")
                .or_else(|| m.get("isOwner"))
                .and_then(|v| v.as_bool())
                .unwrap_or(false)
                || (sid.is_some() && sid == host_steam_id64);

            let dup = members.iter().any(|existing| {
                if let (Some(a), Some(b)) = (&existing.steam_id64, &sid) {
                    if a == b {
                        return true;
                    }
                }
                existing.name.eq_ignore_ascii_case(&name)
            });
            if dup {
                continue;
            }
            members.push(LobbyMemberInfo {
                member_id: None,
                name,
                steam_id64: sid,
                seat: None,
                is_owner,
                online: true,
                kind: if is_owner {
                    "host".to_string()
                } else {
                    "friend".to_string()
                },
                has_game: Some(true),
                ready: Some(true),
            });
        }
    }

    if let Some(seats) = json.get("seats").and_then(|v| v.as_array()) {
        for s in seats {
            let online = s.get("online").and_then(|v| v.as_bool()).unwrap_or(false);
            if !online {
                continue;
            }
            let seat_num = s
                .get("seat")
                .and_then(|v| v.as_u64())
                .and_then(|n| u8::try_from(n).ok());
            let sid = non_empty_json_str(s.get("steamId64"));
            let name = non_empty_json_str(s.get("name")).unwrap_or_else(|| match seat_num {
                Some(n) => format!("Seat {n}"),
                None => "Player".to_string(),
            });

            let matched = members.iter_mut().find(|existing| {
                if let (Some(a), Some(b)) = (&existing.steam_id64, &sid) {
                    if a == b {
                        return true;
                    }
                }
                existing.name.eq_ignore_ascii_case(&name)
            });

            if let Some(existing) = matched {
                if existing.seat.is_none() {
                    existing.seat = seat_num;
                }
                if existing.steam_id64.is_none() {
                    existing.steam_id64 = sid;
                }
                existing.online = true;
            } else {
                let lower = name.to_ascii_lowercase();
                let kind = if name.ends_with("-AI") || lower.contains("[ai]") {
                    "ai".to_string()
                } else {
                    "player".to_string()
                };
                members.push(LobbyMemberInfo {
                    member_id: None,
                    name,
                    steam_id64: sid,
                    seat: seat_num,
                    is_owner: false,
                    online: true,
                    kind,
                    has_game: Some(true),
                    ready: Some(true),
                });
            }
        }
    }

    // Keep lobby owner at the top while preserving order for other members.
    members.sort_by(|a, b| b.is_owner.cmp(&a.is_owner));

    if host_name.is_none() {
        host_name = members
            .iter()
            .find(|m| m.is_owner)
            .map(|m| m.name.clone());
    }

    let member_count = members.len();
    let (web_bind, web_port) = parse_base_url_host_port(trimmed_base);
    let effective_lan_host = if lan_host.trim().is_empty() {
        "127.0.0.1"
    } else {
        lan_host.trim()
    };

    let mut invite_uri: Option<String> = None;
    let mut h2t_uri: Option<String> = None;

    if let Some(lid) = lobby_id.as_deref() {
        if let Ok(bundle) = build_invite_bundle(
            ConnectionMode::Steam,
            Some(lid),
            host_steam_id64.as_deref(),
            None,
            None,
            effective_lan_host,
            player_port,
            &web_bind,
            web_port,
        ) {
            invite_uri = bundle.steam_uri;
            h2t_uri = Some(bundle.h2t_uri);
        }
    }

    if invite_uri.is_none()
        && (!steam_available || mode == ConnectionMode::Lan || mode == ConnectionMode::Cloud)
    {
        if let Ok(bundle) = build_invite_bundle(
            ConnectionMode::Lan,
            None,
            None,
            None,
            None,
            effective_lan_host,
            player_port,
            &web_bind,
            web_port,
        ) {
            invite_uri = Some(bundle.h2t_uri.clone());
            h2t_uri = Some(bundle.h2t_uri);
        }
    }

    LobbyLiveStatus {
        reachable: true,
        authority_running,
        game_client_running,
        mode,
        steam_available,
        steam_state,
        room_id: None,
        room_phase: None,
        save_id: None,
        save_name: None,
        is_host: true,
        my_ready: None,
        my_has_game: None,
        game_join_uri: None,
        lobby_id,
        host_steam_id64,
        host_name,
        invite_uri,
        h2t_uri,
        member_count,
        max_players: reported_max,
        members,
        error: steam_error,
    }
}

/// Sends a whitelisted Steam Lobby action (`POST {base_url}/api/steam`) with same-origin
/// `Origin` header required by `src/authority/web.lua`'s `originAllowed` guard.
pub fn send_authority_steam_action(
    base_url: &str,
    action: &str,
    max_players: Option<u8>,
    lobby_type: Option<&str>,
) -> H2tResult<serde_json::Value> {
    let trimmed_action = action.trim();
    if !matches!(
        trimmed_action,
        "create_lobby" | "invite" | "leave_lobby" | "status" | "init_relay"
    ) {
        return Err(H2tError::validation_field(
            "invalid_steam_action",
            "action",
            format!(
                "steam action {action:?} is not allowed; expected one of create_lobby | invite | leave_lobby | status | init_relay"
            ),
        ));
    }

    let trimmed_base = base_url.trim().trim_end_matches('/');
    if (!trimmed_base.starts_with("http://") && !trimmed_base.starts_with("https://"))
        || trimmed_base
            .chars()
            .any(|c| c.is_whitespace() || c.is_control())
    {
        return Err(H2tError::validation_field(
            "invalid_base_url",
            "baseUrl",
            format!("invalid authority base URL {base_url:?}"),
        ));
    }

    let mut payload = serde_json::json!({ "action": trimmed_action });
    if let Some(mp) = max_players {
        payload["maxPlayers"] = serde_json::json!(mp.clamp(1, 16));
    }
    if let Some(lt) = lobby_type.map(str::trim).filter(|s| !s.is_empty()) {
        payload["lobbyType"] = serde_json::json!(lt);
    }
    let body_str = serde_json::to_string(&payload)
        .map_err(|e| H2tError::Bridge(format!("failed serializing steam action payload: {e}")))?;
    let url = format!("{trimmed_base}/api/steam");

    let resp = ureq::post(&url)
        .set("Content-Type", "application/json")
        .set("Origin", trimmed_base)
        .timeout(Duration::from_millis(DEFAULT_STEAM_ACTION_TIMEOUT_MS))
        .send_string(&body_str)
        .map_err(|err| match err {
            ureq::Error::Status(code, r) => {
                let mut err_body = String::new();
                let _ = r.into_reader().take(4096).read_to_string(&mut err_body);
                H2tError::Bridge(format!(
                    "authority /api/steam returned HTTP {code}: {}",
                    err_body.trim()
                ))
            }
            ureq::Error::Transport(t) => {
                H2tError::Bridge(format!("authority /api/steam request failed: {t}"))
            }
        })?;

    let mut resp_body = String::new();
    resp.into_reader()
        .take(MAX_AUTH_WEB_BODY_BYTES)
        .read_to_string(&mut resp_body)?;
    let parsed: serde_json::Value = serde_json::from_str(&resp_body).map_err(|e| {
        H2tError::Bridge(format!("invalid JSON response from authority /api/steam: {e}"))
    })?;
    Ok(parsed)
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AuthoritySaveProgress {
    pub saves_count: u64,
    pub last_map: Option<String>,
    pub players: Vec<String>,
}

/// Lightweight probe of `GET {base_url}/api/status` extracting `h2tSave` (`last.map`/`restore.map`)
/// and online seat player names so the launcher can update `<save_dir>/save.json`.
pub fn fetch_authority_save_progress(
    base_url: &str,
    timeout_ms: u64,
) -> Option<AuthoritySaveProgress> {
    let trimmed_base = base_url.trim().trim_end_matches('/');
    if trimmed_base.is_empty() {
        return None;
    }
    let url = format!("{trimmed_base}/api/status");
    let resp = ureq::get(&url)
        .timeout(Duration::from_millis(timeout_ms.max(100)))
        .call()
        .ok()?;
    let mut body = String::new();
    resp.into_reader()
        .take(MAX_AUTH_WEB_BODY_BYTES)
        .read_to_string(&mut body)
        .ok()?;
    let json: serde_json::Value = serde_json::from_str(&body).ok()?;
    let h2t_save = json.get("h2tSave")?;
    let saves_count = h2t_save
        .get("saves")
        .and_then(|v| v.as_u64())
        .unwrap_or(0);
    let last_map = non_empty_json_str(h2t_save.pointer("/last/map"))
        .or_else(|| non_empty_json_str(h2t_save.pointer("/restore/map")));
    let mut players = Vec::new();
    if let Some(seats) = json.get("seats").and_then(|v| v.as_array()) {
        for seat in seats {
            if seat.get("online").and_then(|v| v.as_bool()) != Some(true) {
                continue;
            }
            if let Some(name) = non_empty_json_str(seat.get("name")) {
                if !players.iter().any(|existing: &String| existing.eq_ignore_ascii_case(&name)) {
                    players.push(name);
                }
            }
        }
    }
    Some(AuthoritySaveProgress {
        saves_count,
        last_map,
        players,
    })
}
