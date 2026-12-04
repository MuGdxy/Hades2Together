use std::collections::BTreeMap;
use std::path::PathBuf;

use serde::{Deserialize, Serialize};

use crate::agent::AgentPreset;
use crate::config::ensure_not_saved_games;
use crate::error::{H2tError, H2tResult};
use crate::HADES2_STEAM_APP_ID;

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
            "unsupported URI {trimmed:?}; expected steam://joinlobby/1145350/... or h2t://join?..."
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

/// D111 headless authority CLI switches (validated in `tools/headless/launch_authority.ps1` & real-hardware H1+H2 diagnosis).
pub fn build_headless_authority_args(target_fps: u16, max_worker_threads: u8) -> Vec<String> {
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
        "/DisableBinks=true".into(),
        "/UseLowResAssets=true".into(),
        "/AutoDetectLowResAssets=false".into(),
        "/MSAA=false".into(),
        "/DrawBloom=false".into(),
        "/DrawBlur=false".into(),
        "/DrawLights=false".into(),
        "/DrawGround=false".into(),
        "/DrawColorGrading=false".into(),
        "/DrawHealthFX=false".into(),
        "/LightAndShadowEffect=false".into(),
        "/EnableVfx=false".into(),
        "/ShowUIAnimations=false".into(),
        "/VfxFrameCap=0".into(),
        "/PermanentVfxCap=0".into(),
        "/SecondaryEffectsFrameCap=0".into(),
        "/SfxFrameCap=0".into(),
        "/Max3DShadows=0".into(),
        "/AllowSaveLoad=false".into(),
        "/EnableCloudSaves=false".into(),
        "/UseAnalytics=false".into(),
        "/CheckForCrashReports=false".into(),
        "/AssetErrorAsserts=false".into(),
        "/ShowSaveErrors=false".into(),
        "/ShowLogFileError=false".into(),
        format!("/MaxWorkerThreads={max_worker_threads}"),
        "/skipzpass".into(),
        "/alternateloglocation=true".into(),
    ]
}

/// Human foreground player client CLI switches (full graphics & full audio).
pub fn build_human_client_args(extra_connect_args: &[String]) -> Vec<String> {
    let mut args = vec![
        "/windowed".into(),
        "/RequireFocusToUpdate=false".into(),
        "/alternateloglocation=true".into(),
    ];
    args.extend(extra_connect_args.iter().cloned());
    args
}

/// AI teammate guest client CLI switches.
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
    let mut args = vec![
        "/windowed".to_string(),
        "/NoBorder=true".to_string(),
        "/RequireFocusToUpdate=false".to_string(),
        "/AllowSaveLoad=false".to_string(),
        "/EnableCloudSaves=false".to_string(),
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
    let auth_args = build_headless_authority_args(60, 2);
    let mut auth_env = BTreeMap::new();
    auth_env.insert("SteamAppId".into(), HADES2_STEAM_APP_ID.to_string());
    auth_env.insert("H2T_ROLE".into(), "serve".into());
    auth_env.insert("H2T_HEADLESS".into(), "1".into());
    auth_env.insert("H2T_HEADLESS_ALLOW_WARP".into(), "1".into());
    auth_env.insert("H2T_HEADLESS_NO_MINIMIZE_PAUSE".into(), "1".into());
    // H3/H4/H5 stay off by default in v0.1.0 pending V6 native headless patch (H1+H2+320x180 runs stable 60 FPS).
    auth_env.insert("H2T_HEADLESS_APP_UPDATE_PUMP".into(), "0".into());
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

    // 2. Local human player client (-WithClient)
    if opts.with_client {
        let connect_args = match (&opts.mode, &opts.lobby_id) {
            (ConnectionMode::Steam, Some(lid)) => vec!["+connect_lobby".into(), lid.clone()],
            _ => vec![format!("+h2t_connect=127.0.0.1:{}", opts.player_port)],
        };
        let client_args = build_human_client_args(&connect_args);
        let mut client_env = BTreeMap::new();
        client_env.insert("SteamAppId".into(), HADES2_STEAM_APP_ID.to_string());
        client_env.insert("H2T_ROLE".into(), "play".into());
        client_env.insert("H2T_HEADLESS".into(), "0".into());
        client_env.insert(
            "H2T_CONNECT_TARGET".into(),
            format!("127.0.0.1:{}", opts.player_port),
        );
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

    // 3. Optional AI teammate guest client
    if opts.with_ai_client {
        let ai_connect = vec![format!("+h2t_connect=127.0.0.1:{}", opts.player_port)];
        let ai_args = build_ai_client_args(opts.ai_high_graphics, opts.ai_audio, &ai_connect);
        let mut ai_env = BTreeMap::new();
        ai_env.insert("SteamAppId".into(), HADES2_STEAM_APP_ID.to_string());
        ai_env.insert("H2T_ROLE".into(), "play".into());
        ai_env.insert("H2T_HEADLESS".into(), "0".into());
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

/// Builds a guest join launch plan for Steam, Cloud, or LAN modes.
pub fn plan_join(opts: &JoinOptions) -> H2tResult<LaunchPlan> {
    ensure_not_saved_games(&opts.work_dir)?;
    let exe = opts.ship_dir.join("Hades2.exe");
    let mut env = BTreeMap::new();
    env.insert("SteamAppId".into(), HADES2_STEAM_APP_ID.to_string());
    env.insert("H2T_ROLE".into(), "play".into());
    env.insert("H2T_HEADLESS".into(), "0".into());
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

    let args = build_human_client_args(&extra_args);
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

    let py_exe = PathBuf::from("python");
    let runner_script = repo_dir.join("tools").join("player").join("run_dual_brain.py");
    let mut runner_args = vec![
        runner_script.to_string_lossy().to_string(),
        "--preset".into(),
        preset.id.clone(),
        "--voice-pack".into(),
        voice_pack_id.to_string(),
        "--preferred-range".into(),
        preset.combat_style.preferred_range_px.to_string(),
        "--primary-skill".into(),
        preset.combat_style.primary_skill.clone(),
    ];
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
    runner_env.insert("H2T_AGENT_PRESET".into(), preset.id.clone());
    runner_env.insert("H2T_VOICE_PACK".into(), voice_pack_id.to_string());

    let agent_runner = ProcessLaunchSpec {
        role: "agent_runner".into(),
        label: format!("AgentPlayer Dual-Brain Runner ({})", preset.name_zh),
        executable: py_exe.clone(),
        command_line_preview: format_command_preview(&py_exe, &runner_args),
        args: runner_args,
        env: runner_env,
    };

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
