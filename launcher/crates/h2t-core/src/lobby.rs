//! D131: Launcher-native pre-game room server & client (`h2t://room?...`).
//!
//! Forms a real multi-player pre-game lobby directly inside `h2t-core` with:
//! - Instant room creation (< 10ms, zero `Hades2.exe` spawned, zero Steam required).
//! - Full support for friends who do NOT have retail *Hades II* installed (`has_game: false`):
//!   they can join the room, see live members, toggle ready, chat, and remain safely in the
//!   room when the host clicks **Start Game**.
//! - Live broadcast of `GameJoinTarget` once the host launches the actual game so members with
//!   *Hades II* installed receive the live join endpoint automatically.

use std::collections::BTreeMap;
use std::io::{Read, Write};
use std::net::{IpAddr, TcpListener, TcpStream, UdpSocket};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::thread::JoinHandle;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use serde::{Deserialize, Serialize};

use crate::error::{H2tError, H2tResult};
use crate::room::ConnectionMode;

/// Default port for the launcher-native room HTTP/JSON server.
pub const DEFAULT_ROOM_PORT: u16 = 27782;

/// Default heartbeat expiry window for remote room members (15 seconds).
pub const DEFAULT_STALE_MEMBER_MS: u64 = 15_000;

/// Maximum buffered room activity/chat events kept in memory.
pub const MAX_ROOM_EVENTS: usize = 50;

/// Maximum incoming HTTP request size (headers + body).
const MAX_HTTP_REQ_BYTES: usize = 32 * 1024;

/// Maximum room chat message length in Unicode scalar values.
const MAX_CHAT_CHARS: usize = 240;

/// Network timeout for guest client room requests.
const CLIENT_HTTP_TIMEOUT_MS: u64 = 2500;

static ID_COUNTER: AtomicU64 = AtomicU64::new(1);

fn now_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0)
}

fn generate_short_code(prefix: &str) -> String {
    let seq = ID_COUNTER.fetch_add(1, Ordering::Relaxed);
    let ts = now_ms();
    let pid = u64::from(std::process::id());
    let mix = ts
        .wrapping_mul(6_364_136_223_846_793_005)
        .xor_fold(seq.wrapping_mul(1_442_695_040_888_963_407) ^ (pid << 17));
    const ALPHABET: &[u8] = b"23456789ABCDEFGHJKLMNPQRSTUVWXYZ";
    let mut code = String::with_capacity(prefix.len() + 6);
    code.push_str(prefix);
    let mut v = mix;
    for _ in 0..6 {
        code.push(ALPHABET[(v as usize) % ALPHABET.len()] as char);
        v /= ALPHABET.len() as u64;
    }
    code
}

trait XorFold {
    fn xor_fold(self, other: Self) -> Self;
}

impl XorFold for u64 {
    fn xor_fold(self, other: Self) -> Self {
        let mut x = self ^ other;
        x ^= x >> 33;
        x = x.wrapping_mul(0xff51_afd7_ed55_8ccd);
        x ^= x >> 33;
        x = x.wrapping_mul(0xc4ce_b9fe_1a85_ec53);
        x ^ (x >> 33)
    }
}

fn sanitize_display_name(raw: &str, fallback: &str) -> String {
    let cleaned: String = raw
        .chars()
        .filter(|c| !c.is_control())
        .collect::<String>()
        .trim()
        .chars()
        .take(40)
        .collect();
    if cleaned.is_empty() {
        fallback.to_string()
    } else {
        cleaned
    }
}

fn sanitize_chat_text(raw: &str) -> Option<String> {
    let cleaned: String = raw
        .chars()
        .map(|c| if c == '\n' || c == '\r' || c == '\t' { ' ' } else { c })
        .filter(|c| !c.is_control())
        .collect::<String>()
        .trim()
        .chars()
        .take(MAX_CHAT_CHARS)
        .collect();
    if cleaned.is_empty() {
        None
    } else {
        Some(cleaned)
    }
}

fn percent_encode(s: &str) -> String {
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

/// Detects the machine's preferred non-loopback local IPv4 address via the OS routing table
/// (UDP connect sends zero network packets). Returns `None` if offline.
pub fn detect_local_ipv4() -> Option<String> {
    let sock = UdpSocket::bind("0.0.0.0:0").ok()?;
    sock.connect("1.1.1.1:80").ok()?;
    match sock.local_addr().ok()?.ip() {
        IpAddr::V4(v4) if !v4.is_loopback() && !v4.is_unspecified() => Some(v4.to_string()),
        _ => None,
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct RoomMember {
    pub member_id: String,
    pub name: String,
    /// `"host" | "player" | "ai"`
    pub kind: String,
    pub is_owner: bool,
    /// Whether this member has a local retail *Hades II* installation ready to launch.
    pub has_game: bool,
    pub ready: bool,
    pub online: bool,
    pub joined_at_ms: u64,
    pub last_seen_ms: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct RoomEvent {
    pub seq: u64,
    pub at_ms: u64,
    /// `"join" | "leave" | "ready" | "chat" | "launch" | "kick" | "system"`
    pub kind: String,
    pub actor: String,
    pub text: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct GameJoinTarget {
    pub mode: ConnectionMode,
    pub connect_uri: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub host: Option<String>,
    pub player_port: u16,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub lobby_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub host_steam_id64: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub join_code: Option<String>,
    pub launched_at_ms: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct RoomSnapshot {
    pub room_id: String,
    pub room_name: String,
    /// `"waiting" | "starting" | "in_game" | "closed"`
    pub phase: String,
    pub mode: ConnectionMode,
    pub max_players: u8,
    pub invite_uri: String,
    pub advertised_host: String,
    pub port: u16,
    pub member_count: usize,
    pub members: Vec<RoomMember>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub game_join: Option<GameJoinTarget>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub save_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub save_name: Option<String>,
    pub events: Vec<RoomEvent>,
    pub updated_at_ms: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct ParsedRoomUri {
    pub raw_uri: String,
    pub host: String,
    pub port: u16,
    pub room_id: String,
    pub base_url: String,
}

#[derive(Debug, Clone)]
pub struct RoomCreateOptions {
    pub host_name: String,
    pub room_name: Option<String>,
    pub mode: ConnectionMode,
    pub max_players: u8,
    pub bind_ip: String,
    pub advertised_host: Option<String>,
    /// Preferred listen port (`0` selects an ephemeral OS port).
    pub port: u16,
    pub host_has_game: bool,
    pub ai_member_name: Option<String>,
    pub save_id: Option<String>,
    pub save_name: Option<String>,
    pub stale_member_ms: u64,
}

impl Default for RoomCreateOptions {
    fn default() -> Self {
        Self {
            host_name: "Host".to_string(),
            room_name: None,
            mode: ConnectionMode::Lan,
            max_players: 4,
            bind_ip: "0.0.0.0".to_string(),
            advertised_host: None,
            port: DEFAULT_ROOM_PORT,
            host_has_game: true,
            ai_member_name: None,
            save_id: None,
            save_name: None,
            stale_member_ms: DEFAULT_STALE_MEMBER_MS,
        }
    }
}

/// Formats a canonical `h2t://room?...` invite URI.
pub fn build_room_uri(host: &str, port: u16, room_id: &str) -> String {
    format!(
        "h2t://room?host={}&port={port}&room={}",
        percent_encode(host.trim()),
        percent_encode(room_id.trim())
    )
}

/// Validates and parses a launcher-native room URI (`h2t://room?host=...&port=...&room=...`).
pub fn parse_room_uri(raw: &str) -> H2tResult<ParsedRoomUri> {
    let trimmed = raw.trim();
    let Some(qs) = trimmed.strip_prefix("h2t://room?") else {
        return Err(H2tError::validation_field(
            "invalid_room_uri",
            "uri",
            format!("expected h2t://room?host=...&port=...&room=..., got {trimmed:?}"),
        ));
    };

    let mut params = BTreeMap::new();
    for pair in qs.split('&') {
        if let Some((k, v)) = pair.split_once('=') {
            params.insert(percent_decode(k), percent_decode(v));
        }
    }

    let host = params
        .get("host")
        .map(|s| s.trim())
        .filter(|s| {
            !s.is_empty()
                && !s.chars().any(|c| c.is_whitespace() || c.is_control() || c == '/' || c == '@')
        })
        .ok_or_else(|| {
            H2tError::validation_field(
                "missing_room_host",
                "host",
                "h2t://room requires a valid host=<ip-or-hostname>",
            )
        })?
        .to_string();

    let port = match params.get("port") {
        Some(p) if !p.trim().is_empty() => p.trim().parse::<u16>().map_err(|_| {
            H2tError::validation_field("invalid_room_port", "port", format!("invalid port {p:?}"))
        })?,
        _ => DEFAULT_ROOM_PORT,
    };
    if port == 0 {
        return Err(H2tError::validation_field(
            "invalid_room_port",
            "port",
            "room port must be in 1..=65535",
        ));
    }

    let room_id = params
        .get("room")
        .or_else(|| params.get("code"))
        .map(|s| s.trim())
        .filter(|s| {
            s.len() >= 3
                && s.len() <= 32
                && s.bytes()
                    .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
        })
        .ok_or_else(|| {
            H2tError::validation_field(
                "missing_room_id",
                "room",
                "h2t://room requires room=<roomId> (3-32 ASCII alphanumeric/-/_ chars)",
            )
        })?
        .to_string();

    let base_url = format!("http://{host}:{port}");
    Ok(ParsedRoomUri {
        raw_uri: trimmed.to_string(),
        host,
        port,
        room_id,
        base_url,
    })
}

#[derive(Debug)]
struct MemberEntry {
    info: RoomMember,
    token: String,
    is_local: bool,
}

#[derive(Debug)]
struct RoomState {
    room_id: String,
    room_name: String,
    phase: String,
    mode: ConnectionMode,
    max_players: u8,
    advertised_host: String,
    port: u16,
    invite_uri: String,
    stale_member_ms: u64,
    members: Vec<MemberEntry>,
    game_join: Option<GameJoinTarget>,
    save_id: Option<String>,
    save_name: Option<String>,
    events: Vec<RoomEvent>,
    next_event_seq: u64,
}

impl RoomState {
    fn push_event(&mut self, kind: &str, actor: &str, text: String) {
        self.next_event_seq += 1;
        self.events.push(RoomEvent {
            seq: self.next_event_seq,
            at_ms: now_ms(),
            kind: kind.to_string(),
            actor: actor.to_string(),
            text,
        });
        if self.events.len() > MAX_ROOM_EVENTS {
            let overflow = self.events.len() - MAX_ROOM_EVENTS;
            self.events.drain(0..overflow);
        }
    }

    fn reap_stale(&mut self) {
        if self.stale_member_ms == 0 {
            return;
        }
        let now = now_ms();
        let stale_ms = self.stale_member_ms;
        let mut removed_names = Vec::new();
        self.members.retain(|m| {
            if m.is_local {
                return true;
            }
            let age = now.saturating_sub(m.info.last_seen_ms);
            if age > stale_ms {
                removed_names.push(m.info.name.clone());
                false
            } else {
                true
            }
        });
        for name in removed_names {
            self.push_event("leave", &name, format!("{name} timed out"));
        }
    }

    fn snapshot(&mut self) -> RoomSnapshot {
        self.reap_stale();
        let now = now_ms();
        let mut members: Vec<RoomMember> = self.members.iter().map(|m| m.info.clone()).collect();
        // Keep host first, then human players, then AI slots.
        members.sort_by_key(|m| {
            if m.is_owner {
                0u8
            } else if m.kind == "ai" {
                2u8
            } else {
                1u8
            }
        });
        let member_count = members.len();
        RoomSnapshot {
            room_id: self.room_id.clone(),
            room_name: self.room_name.clone(),
            phase: self.phase.clone(),
            mode: self.mode,
            max_players: self.max_players,
            invite_uri: self.invite_uri.clone(),
            advertised_host: self.advertised_host.clone(),
            port: self.port,
            member_count,
            members,
            game_join: self.game_join.clone(),
            save_id: self.save_id.clone(),
            save_name: self.save_name.clone(),
            events: self.events.clone(),
            updated_at_ms: now,
        }
    }
}

/// Host-side embedded room server owned by the launcher process.
#[derive(Debug)]
pub struct LobbyRoomServer {
    state: Arc<Mutex<RoomState>>,
    stop_flag: Arc<AtomicBool>,
    handle: Option<JoinHandle<()>>,
    room_id: String,
    advertised_host: String,
    port: u16,
    invite_uri: String,
}

impl LobbyRoomServer {
    /// Starts a new launcher-native room immediately (zero game process, zero Steam dependency).
    pub fn start(opts: RoomCreateOptions) -> H2tResult<Self> {
        let bind_ip = if opts.bind_ip.trim().is_empty() {
            "0.0.0.0".to_string()
        } else {
            opts.bind_ip.trim().to_string()
        };
        let listener = bind_with_fallback(&bind_ip, opts.port)?;
        let actual_port = listener
            .local_addr()
            .map_err(|e| H2tError::Bridge(format!("failed reading room socket addr: {e}")))?
            .port();
        listener
            .set_nonblocking(true)
            .map_err(|e| H2tError::Bridge(format!("failed setting room socket nonblocking: {e}")))?;

        let advertised_host = opts
            .advertised_host
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty() && *s != "0.0.0.0")
            .map(ToString::to_string)
            .or_else(|| {
                if bind_ip == "127.0.0.1" {
                    Some("127.0.0.1".to_string())
                } else {
                    detect_local_ipv4()
                }
            })
            .unwrap_or_else(|| "127.0.0.1".to_string());

        let room_id = generate_short_code("H2T-");
        let host_name = sanitize_display_name(&opts.host_name, "Host");
        let room_name = opts
            .room_name
            .as_deref()
            .map(|s| sanitize_display_name(s, ""))
            .filter(|s| !s.is_empty())
            .unwrap_or_else(|| format!("{host_name}'s Room"));
        let max_players = opts.max_players.clamp(1, 16);
        let invite_uri = build_room_uri(&advertised_host, actual_port, &room_id);
        let ts = now_ms();

        let mut members = vec![MemberEntry {
            info: RoomMember {
                member_id: "host".to_string(),
                name: host_name.clone(),
                kind: "host".to_string(),
                is_owner: true,
                has_game: opts.host_has_game,
                ready: true,
                online: true,
                joined_at_ms: ts,
                last_seen_ms: ts,
            },
            token: String::new(),
            is_local: true,
        }];

        if let Some(ai_raw) = opts.ai_member_name.as_deref() {
            let ai_name = sanitize_display_name(ai_raw, "AI Teammate");
            if members.len() < usize::from(max_players) {
                members.push(MemberEntry {
                    info: RoomMember {
                        member_id: "ai-1".to_string(),
                        name: ai_name,
                        kind: "ai".to_string(),
                        is_owner: false,
                        has_game: opts.host_has_game,
                        ready: true,
                        online: true,
                        joined_at_ms: ts,
                        last_seen_ms: ts,
                    },
                    token: String::new(),
                    is_local: true,
                });
            }
        }

        let save_id = opts
            .save_id
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(ToString::to_string);
        let save_name = opts
            .save_name
            .as_deref()
            .map(|s| sanitize_display_name(s, ""))
            .filter(|s| !s.is_empty());

        let mut initial_state = RoomState {
            room_id: room_id.clone(),
            room_name,
            phase: "waiting".to_string(),
            mode: opts.mode,
            max_players,
            advertised_host: advertised_host.clone(),
            port: actual_port,
            invite_uri: invite_uri.clone(),
            stale_member_ms: opts.stale_member_ms,
            members,
            game_join: None,
            save_id,
            save_name,
            events: Vec::new(),
            next_event_seq: 0,
        };
        initial_state.push_event("system", &host_name, format!("Room {room_id} created"));

        let shared_state = Arc::new(Mutex::new(initial_state));
        let stop_flag = Arc::new(AtomicBool::new(false));
        let thread_state = Arc::clone(&shared_state);
        let thread_stop = Arc::clone(&stop_flag);

        let handle = std::thread::Builder::new()
            .name(format!("h2t-room-{actual_port}"))
            .spawn(move || run_room_server_loop(listener, thread_state, thread_stop))
            .map_err(|e| H2tError::Bridge(format!("failed spawning room server thread: {e}")))?;

        Ok(Self {
            state: shared_state,
            stop_flag,
            handle: Some(handle),
            room_id,
            advertised_host,
            port: actual_port,
            invite_uri,
        })
    }

    pub fn room_id(&self) -> &str {
        &self.room_id
    }

    pub fn advertised_host(&self) -> &str {
        &self.advertised_host
    }

    pub fn port(&self) -> u16 {
        self.port
    }

    pub fn invite_uri(&self) -> &str {
        &self.invite_uri
    }

    pub fn base_url(&self) -> String {
        format!("http://{}:{}", self.advertised_host, self.port)
    }

    pub fn snapshot(&self) -> RoomSnapshot {
        let mut guard = self.state.lock().unwrap_or_else(|e| e.into_inner());
        guard.snapshot()
    }

    pub fn set_host_has_game(&self, has_game: bool) -> RoomSnapshot {
        let mut guard = self.state.lock().unwrap_or_else(|e| e.into_inner());
        for m in &mut guard.members {
            if m.info.member_id == "host" || m.info.kind == "ai" {
                m.info.has_game = has_game;
            }
        }
        guard.snapshot()
    }

    pub fn set_host_name(&self, name: &str) -> RoomSnapshot {
        let cleaned = sanitize_display_name(name, "");
        let mut guard = self.state.lock().unwrap_or_else(|e| e.into_inner());
        if !cleaned.is_empty() {
            for m in &mut guard.members {
                if m.info.member_id == "host" {
                    m.info.name = cleaned.clone();
                }
            }
            guard.room_name = format!("{cleaned}'s Room");
        }
        guard.snapshot()
    }

    pub fn set_host_ready(&self, ready: bool) -> RoomSnapshot {
        let mut guard = self.state.lock().unwrap_or_else(|e| e.into_inner());
        let mut host_name = "Host".to_string();
        for m in &mut guard.members {
            if m.info.member_id == "host" {
                m.info.ready = ready;
                host_name = m.info.name.clone();
            }
        }
        guard.push_event(
            "ready",
            &host_name,
            if ready {
                format!("{host_name} is ready")
            } else {
                format!("{host_name} is not ready")
            },
        );
        guard.snapshot()
    }

    pub fn set_ai_member(&self, enabled: bool, display_name: &str) -> RoomSnapshot {
        let mut guard = self.state.lock().unwrap_or_else(|e| e.into_inner());
        guard.members.retain(|m| m.info.member_id != "ai-1");
        if enabled && guard.members.len() < usize::from(guard.max_players) {
            let host_has_game = guard
                .members
                .iter()
                .find(|m| m.info.is_owner)
                .map(|m| m.info.has_game)
                .unwrap_or(false);
            let ts = now_ms();
            guard.members.push(MemberEntry {
                info: RoomMember {
                    member_id: "ai-1".to_string(),
                    name: sanitize_display_name(display_name, "AI Teammate"),
                    kind: "ai".to_string(),
                    is_owner: false,
                    has_game: host_has_game,
                    ready: true,
                    online: true,
                    joined_at_ms: ts,
                    last_seen_ms: ts,
                },
                token: String::new(),
                is_local: true,
            });
        }
        guard.snapshot()
    }

    pub fn kick_member(&self, member_id: &str) -> H2tResult<RoomSnapshot> {
        let target = member_id.trim();
        if target.is_empty() || target == "host" {
            return Err(H2tError::validation_field(
                "cannot_kick_host",
                "memberId",
                "cannot kick the room host",
            ));
        }
        let mut guard = self.state.lock().unwrap_or_else(|e| e.into_inner());
        let Some(pos) = guard.members.iter().position(|m| m.info.member_id == target) else {
            return Err(H2tError::not_found(
                "member_not_found",
                format!("room member {target:?} not found"),
            ));
        };
        let removed = guard.members.remove(pos);
        guard.push_event(
            "kick",
            "host",
            format!("Removed {} from room", removed.info.name),
        );
        Ok(guard.snapshot())
    }

    pub fn post_host_chat(&self, text: &str) -> H2tResult<RoomSnapshot> {
        let Some(clean) = sanitize_chat_text(text) else {
            return Err(H2tError::validation_field(
                "empty_chat_message",
                "text",
                "chat message cannot be empty",
            ));
        };
        let mut guard = self.state.lock().unwrap_or_else(|e| e.into_inner());
        let host_name = guard
            .members
            .iter()
            .find(|m| m.info.is_owner)
            .map(|m| m.info.name.clone())
            .unwrap_or_else(|| "Host".to_string());
        guard.push_event("chat", &host_name, clean);
        Ok(guard.snapshot())
    }

    pub fn set_phase(&self, phase: &str) -> RoomSnapshot {
        let mut guard = self.state.lock().unwrap_or_else(|e| e.into_inner());
        guard.phase = phase.to_string();
        guard.snapshot()
    }

    /// Publishes the live game join endpoint so all connected guest launchers receive it.
    pub fn publish_game_launch(&self, target: GameJoinTarget) -> RoomSnapshot {
        let mut guard = self.state.lock().unwrap_or_else(|e| e.into_inner());
        guard.phase = "in_game".to_string();
        guard.game_join = Some(target.clone());
        guard.push_event(
            "launch",
            "host",
            format!("Game launched ({})", target.mode.as_str()),
        );
        guard.snapshot()
    }

    pub fn clear_game_launch(&self) -> RoomSnapshot {
        let mut guard = self.state.lock().unwrap_or_else(|e| e.into_inner());
        guard.phase = "waiting".to_string();
        guard.game_join = None;
        guard.snapshot()
    }

    /// Closes the room and stops the background listener thread cleanly.
    pub fn stop(&mut self) {
        {
            let mut guard = self.state.lock().unwrap_or_else(|e| e.into_inner());
            guard.phase = "closed".to_string();
        }
        self.stop_flag.store(true, Ordering::SeqCst);
        if let Some(handle) = self.handle.take() {
            let _ = handle.join();
        }
    }
}

impl Drop for LobbyRoomServer {
    fn drop(&mut self) {
        self.stop();
    }
}

fn bind_with_fallback(bind_ip: &str, preferred_port: u16) -> H2tResult<TcpListener> {
    if preferred_port == 0 {
        return TcpListener::bind((bind_ip, 0))
            .map_err(|e| H2tError::Bridge(format!("failed binding room server on {bind_ip}:0: {e}")));
    }
    let mut last_err = None;
    for offset in 0..=10u16 {
        let Some(candidate) = preferred_port.checked_add(offset) else {
            break;
        };
        match TcpListener::bind((bind_ip, candidate)) {
            Ok(listener) => return Ok(listener),
            Err(err) => last_err = Some(err),
        }
    }
    Err(H2tError::Bridge(format!(
        "failed binding launcher room server on {bind_ip}:{preferred_port}..={}: {}",
        preferred_port.saturating_add(10),
        last_err
            .map(|e| e.to_string())
            .unwrap_or_else(|| "unknown bind error".to_string())
    )))
}

fn run_room_server_loop(
    listener: TcpListener,
    state: Arc<Mutex<RoomState>>,
    stop_flag: Arc<AtomicBool>,
) {
    while !stop_flag.load(Ordering::Relaxed) {
        match listener.accept() {
            Ok((stream, _peer)) => {
                let _ = handle_http_connection(stream, &state);
            }
            Err(ref e) if e.kind() == std::io::ErrorKind::WouldBlock => {
                std::thread::sleep(Duration::from_millis(25));
            }
            Err(_) => {
                if stop_flag.load(Ordering::Relaxed) {
                    break;
                }
                std::thread::sleep(Duration::from_millis(50));
            }
        }
    }
}

fn handle_http_connection(mut stream: TcpStream, state: &Arc<Mutex<RoomState>>) -> std::io::Result<()> {
    let _ = stream.set_nonblocking(false);
    let _ = stream.set_read_timeout(Some(Duration::from_millis(1500)));
    let _ = stream.set_write_timeout(Some(Duration::from_millis(1500)));

    let mut buf = Vec::with_capacity(2048);
    let mut chunk = [0u8; 2048];
    let mut header_end = None;
    let mut content_length = 0usize;

    loop {
        if buf.len() >= MAX_HTTP_REQ_BYTES {
            write_json_response(
                &mut stream,
                413,
                &serde_json::json!({ "ok": false, "error": "request too large" }),
            )?;
            return Ok(());
        }
        match stream.read(&mut chunk) {
            Ok(0) => break,
            Ok(n) => {
                buf.extend_from_slice(&chunk[..n]);
                if header_end.is_none() {
                    if let Some(pos) = find_subslice(&buf, b"\r\n\r\n") {
                        header_end = Some(pos + 4);
                        let header_str = String::from_utf8_lossy(&buf[..pos]);
                        for line in header_str.lines().skip(1) {
                            if let Some((k, v)) = line.split_once(':') {
                                if k.trim().eq_ignore_ascii_case("content-length") {
                                    content_length = v.trim().parse::<usize>().unwrap_or(0);
                                }
                            }
                        }
                    }
                }
                if let Some(end) = header_end {
                    if buf.len() >= end + content_length {
                        break;
                    }
                }
            }
            Err(ref e)
                if e.kind() == std::io::ErrorKind::WouldBlock
                    || e.kind() == std::io::ErrorKind::TimedOut =>
            {
                break;
            }
            Err(_) => return Ok(()),
        }
    }

    let Some(body_start) = header_end else {
        write_json_response(
            &mut stream,
            400,
            &serde_json::json!({ "ok": false, "error": "malformed HTTP request" }),
        )?;
        return Ok(());
    };

    let header_str = String::from_utf8_lossy(&buf[..body_start - 4]);
    let mut lines = header_str.lines();
    let request_line = lines.next().unwrap_or("");
    let mut parts = request_line.split_whitespace();
    let method = parts.next().unwrap_or("");
    let raw_target = parts.next().unwrap_or("/");
    let path = raw_target.split('?').next().unwrap_or("/");
    let body_end = (body_start + content_length).min(buf.len());
    let body_bytes = &buf[body_start..body_end];

    let (status, payload) = dispatch_room_http(method, path, body_bytes, state);
    write_json_response(&mut stream, status, &payload)
}

fn find_subslice(haystack: &[u8], needle: &[u8]) -> Option<usize> {
    haystack.windows(needle.len()).position(|w| w == needle)
}

fn write_json_response(
    stream: &mut TcpStream,
    status: u16,
    payload: &serde_json::Value,
) -> std::io::Result<()> {
    let reason = match status {
        200 => "OK",
        400 => "Bad Request",
        403 => "Forbidden",
        404 => "Not Found",
        405 => "Method Not Allowed",
        409 => "Conflict",
        413 => "Payload Too Large",
        _ => "Error",
    };
    let body = serde_json::to_string(payload).unwrap_or_else(|_| "{}".to_string());
    let resp = format!(
        "HTTP/1.1 {status} {reason}\r\nContent-Type: application/json; charset=utf-8\r\nContent-Length: {}\r\nConnection: close\r\nCache-Control: no-store\r\n\r\n{body}",
        body.len()
    );
    stream.write_all(resp.as_bytes())?;
    stream.flush()
}

fn dispatch_room_http(
    method: &str,
    path: &str,
    body_bytes: &[u8],
    state: &Arc<Mutex<RoomState>>,
) -> (u16, serde_json::Value) {
    if path == "/api/room/status" {
        if method != "GET" {
            return (405, serde_json::json!({ "ok": false, "error": "expected GET" }));
        }
        let mut guard = state.lock().unwrap_or_else(|e| e.into_inner());
        let snap = guard.snapshot();
        return (200, serde_json::json!({ "ok": true, "room": snap }));
    }

    if method != "POST" {
        return (405, serde_json::json!({ "ok": false, "error": "expected POST" }));
    }

    let req: serde_json::Value = match serde_json::from_slice(body_bytes) {
        Ok(v) => v,
        Err(e) => {
            return (
                400,
                serde_json::json!({ "ok": false, "error": format!("invalid JSON: {e}") }),
            );
        }
    };

    let mut guard = state.lock().unwrap_or_else(|e| e.into_inner());
    guard.reap_stale();

    match path {
        "/api/room/join" => {
            if guard.phase == "closed" {
                return (
                    409,
                    serde_json::json!({ "ok": false, "error": "room is closed" }),
                );
            }
            let req_room_id = req
                .get("roomId")
                .and_then(|v| v.as_str())
                .map(str::trim)
                .unwrap_or("");
            if !req_room_id.eq_ignore_ascii_case(&guard.room_id) {
                return (
                    403,
                    serde_json::json!({ "ok": false, "error": "invalid room ID" }),
                );
            }
            if guard.members.len() >= usize::from(guard.max_players) {
                return (
                    409,
                    serde_json::json!({
                        "ok": false,
                        "error": format!("room is full ({}/{})", guard.members.len(), guard.max_players)
                    }),
                );
            }

            let raw_name = req.get("name").and_then(|v| v.as_str()).unwrap_or("Player");
            let base_name = sanitize_display_name(raw_name, "Player");
            // Deduplicate display name gently if another player already uses the same name.
            let mut final_name = base_name.clone();
            let mut suffix = 2u32;
            while guard
                .members
                .iter()
                .any(|m| m.info.name.eq_ignore_ascii_case(&final_name))
            {
                final_name = format!("{base_name} #{suffix}");
                suffix += 1;
            }

            let has_game = req
                .get("hasGame")
                .and_then(|v| v.as_bool())
                .unwrap_or(false);
            let member_id = generate_short_code("M-");
            let member_token = generate_short_code("T-");
            let ts = now_ms();

            guard.members.push(MemberEntry {
                info: RoomMember {
                    member_id: member_id.clone(),
                    name: final_name.clone(),
                    kind: "player".to_string(),
                    is_owner: false,
                    has_game,
                    ready: false,
                    online: true,
                    joined_at_ms: ts,
                    last_seen_ms: ts,
                },
                token: member_token.clone(),
                is_local: false,
            });
            guard.push_event(
                "join",
                &final_name,
                if has_game {
                    format!("{final_name} joined the room")
                } else {
                    format!("{final_name} joined (without Hades II installed)")
                },
            );
            let snap = guard.snapshot();
            (
                200,
                serde_json::json!({
                    "ok": true,
                    "memberId": member_id,
                    "memberToken": member_token,
                    "room": snap,
                }),
            )
        }
        "/api/room/heartbeat" => {
            let member_id = req.get("memberId").and_then(|v| v.as_str()).unwrap_or("");
            let token = req.get("memberToken").and_then(|v| v.as_str()).unwrap_or("");
            let Some(entry) = guard
                .members
                .iter_mut()
                .find(|m| m.info.member_id == member_id && m.token == token && !m.is_local)
            else {
                return (
                    404,
                    serde_json::json!({ "ok": false, "error": "member session not found" }),
                );
            };
            entry.info.last_seen_ms = now_ms();
            entry.info.online = true;
            let mut ready_changed = None;
            if let Some(ready) = req.get("ready").and_then(|v| v.as_bool()) {
                if entry.info.ready != ready {
                    entry.info.ready = ready;
                    ready_changed = Some((entry.info.name.clone(), ready));
                }
            }
            if let Some(has_game) = req.get("hasGame").and_then(|v| v.as_bool()) {
                entry.info.has_game = has_game;
            }
            if let Some((actor, is_ready)) = ready_changed {
                guard.push_event(
                    "ready",
                    &actor,
                    if is_ready {
                        format!("{actor} is ready")
                    } else {
                        format!("{actor} is not ready")
                    },
                );
            }
            let snap = guard.snapshot();
            (200, serde_json::json!({ "ok": true, "room": snap }))
        }
        "/api/room/leave" => {
            let member_id = req.get("memberId").and_then(|v| v.as_str()).unwrap_or("");
            let token = req.get("memberToken").and_then(|v| v.as_str()).unwrap_or("");
            if let Some(pos) = guard
                .members
                .iter()
                .position(|m| m.info.member_id == member_id && m.token == token && !m.is_local)
            {
                let removed = guard.members.remove(pos);
                guard.push_event("leave", &removed.info.name, format!("{} left", removed.info.name));
            }
            let snap = guard.snapshot();
            (200, serde_json::json!({ "ok": true, "room": snap }))
        }
        "/api/room/chat" => {
            let member_id = req.get("memberId").and_then(|v| v.as_str()).unwrap_or("");
            let token = req.get("memberToken").and_then(|v| v.as_str()).unwrap_or("");
            let Some(actor_name) = guard
                .members
                .iter_mut()
                .find(|m| m.info.member_id == member_id && m.token == token && !m.is_local)
                .map(|m| {
                    m.info.last_seen_ms = now_ms();
                    m.info.name.clone()
                })
            else {
                return (
                    403,
                    serde_json::json!({ "ok": false, "error": "invalid member session" }),
                );
            };
            let raw_text = req.get("text").and_then(|v| v.as_str()).unwrap_or("");
            let Some(clean) = sanitize_chat_text(raw_text) else {
                return (
                    400,
                    serde_json::json!({ "ok": false, "error": "chat message cannot be empty" }),
                );
            };
            guard.push_event("chat", &actor_name, clean);
            let snap = guard.snapshot();
            (200, serde_json::json!({ "ok": true, "room": snap }))
        }
        _ => (404, serde_json::json!({ "ok": false, "error": "not found" })),
    }
}

/// Guest-side client connected to a host launcher's `LobbyRoomServer`.
#[derive(Debug)]
pub struct LobbyRoomClient {
    base_url: String,
    invite_uri: String,
    room_id: String,
    member_id: String,
    member_token: String,
    ready: bool,
    has_game: bool,
    left: bool,
}

impl LobbyRoomClient {
    /// Connects to a host room (`h2t://room?...`) — works even when `has_game == false`.
    pub fn join(raw_uri: &str, player_name: &str, has_game: bool) -> H2tResult<(Self, RoomSnapshot)> {
        let parsed = parse_room_uri(raw_uri)?;
        let url = format!("{}/api/room/join", parsed.base_url);
        let payload = serde_json::json!({
            "roomId": parsed.room_id,
            "name": sanitize_display_name(player_name, "Player"),
            "hasGame": has_game,
        });
        let val = post_room_json(&url, &payload)?;
        let member_id = val
            .get("memberId")
            .and_then(|v| v.as_str())
            .ok_or_else(|| H2tError::Bridge("room server response missing memberId".to_string()))?
            .to_string();
        let member_token = val
            .get("memberToken")
            .and_then(|v| v.as_str())
            .ok_or_else(|| H2tError::Bridge("room server response missing memberToken".to_string()))?
            .to_string();
        let room_val = val
            .get("room")
            .cloned()
            .ok_or_else(|| H2tError::Bridge("room server response missing room snapshot".to_string()))?;
        let snapshot: RoomSnapshot = serde_json::from_value(room_val)
            .map_err(|e| H2tError::Bridge(format!("invalid room snapshot from server: {e}")))?;

        Ok((
            Self {
                base_url: parsed.base_url,
                invite_uri: parsed.raw_uri,
                room_id: parsed.room_id,
                member_id,
                member_token,
                ready: false,
                has_game,
                left: false,
            },
            snapshot,
        ))
    }

    pub fn member_id(&self) -> &str {
        &self.member_id
    }

    pub fn room_id(&self) -> &str {
        &self.room_id
    }

    pub fn invite_uri(&self) -> &str {
        &self.invite_uri
    }

    pub fn is_ready(&self) -> bool {
        self.ready
    }

    pub fn has_game(&self) -> bool {
        self.has_game
    }

    pub fn poll_heartbeat(
        &mut self,
        ready: Option<bool>,
        has_game: Option<bool>,
    ) -> H2tResult<RoomSnapshot> {
        if let Some(r) = ready {
            self.ready = r;
        }
        if let Some(hg) = has_game {
            self.has_game = hg;
        }
        let url = format!("{}/api/room/heartbeat", self.base_url);
        let payload = serde_json::json!({
            "memberId": self.member_id,
            "memberToken": self.member_token,
            "ready": self.ready,
            "hasGame": self.has_game,
        });
        let val = post_room_json(&url, &payload)?;
        let room_val = val
            .get("room")
            .cloned()
            .ok_or_else(|| H2tError::Bridge("room heartbeat response missing room".to_string()))?;
        serde_json::from_value(room_val)
            .map_err(|e| H2tError::Bridge(format!("invalid room snapshot on heartbeat: {e}")))
    }

    pub fn send_chat(&self, text: &str) -> H2tResult<RoomSnapshot> {
        let Some(clean) = sanitize_chat_text(text) else {
            return Err(H2tError::validation_field(
                "empty_chat_message",
                "text",
                "chat message cannot be empty",
            ));
        };
        let url = format!("{}/api/room/chat", self.base_url);
        let payload = serde_json::json!({
            "memberId": self.member_id,
            "memberToken": self.member_token,
            "text": clean,
        });
        let val = post_room_json(&url, &payload)?;
        let room_val = val
            .get("room")
            .cloned()
            .ok_or_else(|| H2tError::Bridge("room chat response missing room".to_string()))?;
        serde_json::from_value(room_val)
            .map_err(|e| H2tError::Bridge(format!("invalid room snapshot on chat: {e}")))
    }

    pub fn leave(&mut self) -> H2tResult<()> {
        if self.left {
            return Ok(());
        }
        self.left = true;
        let url = format!("{}/api/room/leave", self.base_url);
        let payload = serde_json::json!({
            "memberId": self.member_id,
            "memberToken": self.member_token,
        });
        let _ = post_room_json(&url, &payload);
        Ok(())
    }
}

impl Drop for LobbyRoomClient {
    fn drop(&mut self) {
        let _ = self.leave();
    }
}

fn post_room_json(url: &str, payload: &serde_json::Value) -> H2tResult<serde_json::Value> {
    let body = serde_json::to_string(payload)
        .map_err(|e| H2tError::Bridge(format!("failed serializing room payload: {e}")))?;
    let resp = ureq::post(url)
        .set("Content-Type", "application/json")
        .timeout(Duration::from_millis(CLIENT_HTTP_TIMEOUT_MS))
        .send_string(&body)
        .map_err(|err| match err {
            ureq::Error::Status(code, r) => {
                let text = r.into_string().unwrap_or_default();
                let msg = serde_json::from_str::<serde_json::Value>(&text)
                    .ok()
                    .and_then(|v| v.get("error").and_then(|e| e.as_str()).map(ToString::to_string))
                    .unwrap_or_else(|| format!("room server returned HTTP {code}"));
                match code {
                    403 => H2tError::validation("room_forbidden", msg),
                    404 => H2tError::not_found("room_not_found", msg),
                    409 => H2tError::validation("room_conflict", msg),
                    _ => H2tError::Bridge(msg),
                }
            }
            ureq::Error::Transport(t) => {
                H2tError::Bridge(format!("unable to reach room server ({url}): {t}"))
            }
        })?;

    let text = resp
        .into_string()
        .map_err(|e| H2tError::Bridge(format!("failed reading room response: {e}")))?;
    serde_json::from_str(&text)
        .map_err(|e| H2tError::Bridge(format!("invalid JSON from room server: {e}")))
}
