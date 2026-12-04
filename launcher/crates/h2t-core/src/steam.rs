//! D132 / D133: Launcher-native Steamworks flat C API bridge (`steam_api64.dll`).
//!
//! Dynamically loads `<ship_dir>/steam_api64.dll` at runtime (never bundles or redistributes
//! Valve's DLL) so the launcher can:
//! - Host: create a real Steam Lobby, list online Steam friends, send direct
//!   `ISteamMatchmaking::InviteUserToLobby` invites, sync ready/phase metadata, and broadcast
//!   game-start across the Internet *before* launching `Hades2.exe`.
//! - Guest: join a host's Steam Lobby directly inside the launcher (`JoinLobby` + `LobbyEnter_t`),
//!   receive live `GameLobbyJoinRequested_t` Steam chat invite clicks while the launcher is open,
//!   sync member ready state (`SetLobbyMemberData` / `GetLobbyMemberData`), and launch isolated
//!   modded `Hades2.exe` on demand when the host starts the game.
//!
//! Design invariants:
//! - Strictly D040-compliant: NEVER calls `SetRichPresence`, achievements, timeline clips, or
//!   cloud saves.
//! - Zero-Steam / No-Hades degradation: if `steam_api64.dll` is absent, Steam is not running,
//!   or the platform is non-Windows, degrades cleanly without panicking or blocking the native
//!   `h2t://room?...` pre-game lobby.
//! - Deterministic offline testing: `SteamBackend` trait allows full unit testing of host/guest
//!   lobby lifecycle, friend sorting, invite dispatch, `GameLobbyJoinRequested_t` handling, and
//!   shutdown without touching live Steam.

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};

use crate::error::{H2tError, H2tResult};
use crate::HADES2_STEAM_APP_ID;

/// `k_EFriendFlagImmediate` (regular accepted Steam friends).
pub const FRIEND_FLAG_IMMEDIATE: i32 = 0x04;

/// `ELobbyType::k_ELobbyTypeFriendsOnly`
pub const LOBBY_TYPE_FRIENDS_ONLY: i32 = 1;
/// `ELobbyType::k_ELobbyTypePrivate`
pub const LOBBY_TYPE_PRIVATE: i32 = 0;
/// `ELobbyType::k_ELobbyTypePublic`
pub const LOBBY_TYPE_PUBLIC: i32 = 2;

/// `k_iCallback_GameLobbyJoinRequested` (Steamworks SDK v1.62).
pub const CALLBACK_GAME_LOBBY_JOIN_REQUESTED: i32 = 333;
/// `k_iCallback_LobbyEnter` (Steamworks SDK v1.62).
pub const CALLBACK_LOBBY_ENTER: i32 = 504;
/// `k_iCallback_LobbyCreated` (Steamworks SDK v1.62).
pub const CALLBACK_LOBBY_CREATED: i32 = 513;
/// `k_iCallback_SteamAPICallCompleted` (Steamworks SDK v1.62).
pub const CALLBACK_STEAM_API_CALL_COMPLETED: i32 = 703;

/// `k_EResultOK`
pub const ERESULT_OK: i32 = 1;
/// `k_EChatRoomEnterResponseSuccess`
pub const CHAT_ROOM_ENTER_RESPONSE_SUCCESS: u32 = 1;

pub const LOBBY_KEY_HOST: &str = "h2t_host";
pub const LOBBY_KEY_VER: &str = "h2t_ver";
pub const LOBBY_KEY_VPORT: &str = "h2t_vport";
pub const LOBBY_KEY_STATE: &str = "h2t_state";
pub const LOBBY_KEY_PHASE: &str = "h2t_phase";
pub const LOBBY_KEY_ROOM_ID: &str = "h2t_room_id";
pub const LOBBY_KEY_ROOM_URI: &str = "h2t_room_uri";
pub const LOBBY_KEY_MAX_PLAYERS: &str = "h2t_max_players";
pub const LOBBY_KEY_GAME_JOIN: &str = "h2t_game_join";
pub const LOBBY_KEY_AI_NAME: &str = "h2t_ai_name";
pub const LOBBY_KEY_SAVE_ID: &str = "h2t_save_id";
pub const LOBBY_KEY_SAVE_NAME: &str = "h2t_save_name";

pub const MEMBER_KEY_READY: &str = "h2t_ready";
pub const MEMBER_KEY_HAS_GAME: &str = "h2t_has_game";

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct SteamFriendInfo {
    pub steam_id64: String,
    pub name: String,
    /// Raw `EPersonaState` (`0=offline, 1=online, 2=busy, 3=away, 4=snooze, 5=looking_to_trade, 6=looking_to_play, 7=invisible`).
    pub persona_state: i32,
    /// Human-readable status token: `"online" | "busy" | "away" | "offline"`
    pub state_label: String,
    pub online: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct SteamLobbyMember {
    pub steam_id64: String,
    pub name: String,
    pub is_owner: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ready: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub has_game: Option<bool>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct SteamJoinRequest {
    pub lobby_id: String,
    pub friend_steam_id64: String,
    pub steam_invite_uri: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct SteamSessionSnapshot {
    pub available: bool,
    /// `"idle" | "creating" | "hosting" | "joining" | "joined" | "error" | "unavailable"`
    pub state: String,
    pub is_host: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub local_steam_id64: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub local_name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub lobby_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub host_steam_id64: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub steam_invite_uri: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub room_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub room_phase: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub max_players: Option<u8>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub h2t_room_uri: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub game_join_uri: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ai_member_name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub save_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub save_name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub my_ready: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub my_has_game: Option<bool>,
    pub members: Vec<SteamLobbyMember>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pending_invite: Option<SteamJoinRequest>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
}

pub fn persona_state_label(state: i32) -> (&'static str, bool) {
    match state {
        1 | 5 | 6 => ("online", true),
        2 => ("busy", true),
        3 | 4 => ("away", true),
        _ => ("offline", false),
    }
}

pub fn parse_lobby_type(kind: &str) -> i32 {
    match kind.trim().to_ascii_lowercase().as_str() {
        "private" => LOBBY_TYPE_PRIVATE,
        "public" => LOBBY_TYPE_PUBLIC,
        _ => LOBBY_TYPE_FRIENDS_ONLY,
    }
}

pub fn parse_bool_meta(raw: Option<String>) -> Option<bool> {
    match raw.as_deref().map(str::trim) {
        Some("1") | Some("true") | Some("yes") => Some(true),
        Some("0") | Some("false") | Some("no") => Some(false),
        _ => None,
    }
}

pub fn parse_u64_id(raw: &str) -> H2tResult<u64> {
    let trimmed = raw.trim();
    if trimmed.is_empty() || !trimmed.bytes().all(|b| b.is_ascii_digit()) {
        return Err(H2tError::validation_field(
            "invalid_steam_id",
            "steamId64",
            format!("expected numeric SteamID64, got {raw:?}"),
        ));
    }
    let val = trimmed.parse::<u64>().map_err(|_| {
        H2tError::validation_field(
            "invalid_steam_id",
            "steamId64",
            format!("SteamID64 out of range: {raw:?}"),
        )
    })?;
    if val == 0 {
        return Err(H2tError::validation_field(
            "invalid_steam_id",
            "steamId64",
            "SteamID64 cannot be 0",
        ));
    }
    Ok(val)
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum LobbyCreatePoll {
    Pending,
    Created(u64),
    Failed(String),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum LobbyJoinPoll {
    Pending,
    Joined(u64),
    Failed(String),
}

/// Abstract backend for Steamworks operations (real `steam_api64.dll` on Windows or mock in tests).
pub trait SteamBackend: Send {
    fn run_callbacks(&mut self);
    fn is_logged_on(&self) -> bool;
    fn local_steam_id64(&self) -> u64;
    fn local_persona_name(&self) -> String;
    fn create_lobby(&mut self, lobby_type: i32, max_members: i32) -> H2tResult<u64>;
    fn poll_create_lobby(&mut self, api_call: u64) -> LobbyCreatePoll;
    fn join_lobby(&mut self, lobby_id: u64) -> H2tResult<u64>;
    fn poll_join_lobby(&mut self, api_call: u64) -> LobbyJoinPoll;
    fn leave_lobby(&mut self, lobby_id: u64);
    fn set_lobby_data(&mut self, lobby_id: u64, key: &str, value: &str) -> bool;
    fn get_lobby_data(&self, lobby_id: u64, key: &str) -> Option<String>;
    fn set_lobby_member_data(&mut self, lobby_id: u64, key: &str, value: &str);
    fn get_lobby_member_data(&self, lobby_id: u64, member_id: u64, key: &str) -> Option<String>;
    fn get_lobby_member_limit(&self, lobby_id: u64) -> Option<u8>;
    fn get_lobby_owner(&self, lobby_id: u64) -> u64;
    fn lobby_members(&self, lobby_id: u64) -> Vec<SteamLobbyMember>;
    fn list_friends(&self) -> Vec<SteamFriendInfo>;
    fn invite_user_to_lobby(&mut self, lobby_id: u64, friend_steam_id64: u64) -> bool;
    fn open_invite_dialog(&mut self, lobby_id: u64) -> bool;
    fn drain_join_requests(&mut self) -> Vec<(u64, u64)>;
    fn shutdown(&mut self);
}

/// High-level launcher Steam Lobby session owning a `SteamBackend`.
pub struct LauncherSteamSession {
    backend: Box<dyn SteamBackend>,
    state: String,
    is_host: bool,
    local_steam_id64: u64,
    local_name: String,
    pending_create_call: Option<u64>,
    pending_join_call: Option<u64>,
    lobby_id: Option<u64>,
    pending_metadata: BTreeMap<String, String>,
    member_metadata: BTreeMap<String, String>,
    my_ready: bool,
    my_has_game: bool,
    pending_invite: Option<SteamJoinRequest>,
    last_error: Option<String>,
    shut_down: bool,
}

impl std::fmt::Debug for LauncherSteamSession {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("LauncherSteamSession")
            .field("state", &self.state)
            .field("is_host", &self.is_host)
            .field("local_steam_id64", &self.local_steam_id64)
            .field("lobby_id", &self.lobby_id)
            .field("last_error", &self.last_error)
            .finish()
    }
}

impl LauncherSteamSession {
    pub fn from_backend(mut backend: Box<dyn SteamBackend>) -> H2tResult<Self> {
        backend.run_callbacks();
        if !backend.is_logged_on() {
            backend.shutdown();
            return Err(H2tError::Bridge(
                "Steam client is not logged in".to_string(),
            ));
        }
        let local_steam_id64 = backend.local_steam_id64();
        let local_name = backend.local_persona_name();
        Ok(Self {
            backend,
            state: "idle".to_string(),
            is_host: false,
            local_steam_id64,
            local_name,
            pending_create_call: None,
            pending_join_call: None,
            lobby_id: None,
            pending_metadata: BTreeMap::new(),
            member_metadata: BTreeMap::new(),
            my_ready: false,
            my_has_game: true,
            pending_invite: None,
            last_error: None,
            shut_down: false,
        })
    }

    /// Attempts to connect to the live local Steam client via `<ship_dir>/steam_api64.dll`.
    pub fn connect_live(ship_dir: &Path) -> H2tResult<Self> {
        #[cfg(windows)]
        {
            let backend = windows_live::LiveSteamBackend::init_from_ship_dir(ship_dir)?;
            Self::from_backend(Box::new(backend))
        }
        #[cfg(not(windows))]
        {
            let _ = ship_dir;
            Err(H2tError::Bridge(
                "Steam launcher bridge is currently supported on Windows only".to_string(),
            ))
        }
    }

    pub fn is_in_lobby(&self) -> bool {
        !self.shut_down
            && (self.lobby_id.is_some()
                || self.pending_create_call.is_some()
                || self.pending_join_call.is_some())
    }

    pub fn is_host(&self) -> bool {
        self.is_host
    }

    pub fn my_ready(&self) -> bool {
        self.my_ready
    }

    pub fn my_has_game(&self) -> bool {
        self.my_has_game
    }

    pub fn set_metadata(&mut self, key: impl Into<String>, value: impl Into<String>) {
        let k = key.into();
        let v = value.into();
        if let Some(lid) = self.lobby_id {
            if self.is_host {
                let _ = self.backend.set_lobby_data(lid, &k, &v);
            }
        }
        self.pending_metadata.insert(k, v);
    }

    pub fn set_member_ready(&mut self, ready: bool) {
        self.my_ready = ready;
        let val = if ready { "1" } else { "0" };
        self.member_metadata
            .insert(MEMBER_KEY_READY.to_string(), val.to_string());
        if let Some(lid) = self.lobby_id {
            self.backend
                .set_lobby_member_data(lid, MEMBER_KEY_READY, val);
        }
    }

    pub fn set_member_has_game(&mut self, has_game: bool) {
        self.my_has_game = has_game;
        let val = if has_game { "1" } else { "0" };
        self.member_metadata
            .insert(MEMBER_KEY_HAS_GAME.to_string(), val.to_string());
        if let Some(lid) = self.lobby_id {
            self.backend
                .set_lobby_member_data(lid, MEMBER_KEY_HAS_GAME, val);
        }
    }

    pub fn set_room_phase(&mut self, phase: &str) {
        self.set_metadata(LOBBY_KEY_PHASE, phase);
        if phase == "in_game" {
            self.set_metadata(LOBBY_KEY_STATE, "in_game");
        } else {
            self.set_metadata(LOBBY_KEY_STATE, "open");
        }
    }

    pub fn publish_game_join(&mut self, connect_uri: &str) {
        self.set_metadata(LOBBY_KEY_GAME_JOIN, connect_uri);
        self.set_room_phase("in_game");
    }

    pub fn clear_pending_metadata(&mut self) {
        self.pending_metadata.clear();
    }

    /// Leaves the currently joined/hosted Steam lobby while keeping the Steamworks session
    /// connected so the launcher can continue listening for incoming Steam invites.
    pub fn leave_current_lobby(&mut self) {
        if let Some(lid) = self.lobby_id.take() {
            self.backend.leave_lobby(lid);
        }
        self.pending_create_call = None;
        self.pending_join_call = None;
        self.is_host = false;
        self.pending_metadata.clear();
        self.last_error = None;
        if !self.shut_down {
            self.state = "idle".to_string();
        }
    }

    pub fn create_lobby(&mut self, max_members: u8, lobby_type_str: &str) -> H2tResult<()> {
        if self.lobby_id.is_some() && self.is_host {
            return Ok(());
        }
        if self.pending_create_call.is_some() {
            return Ok(());
        }
        if self.lobby_id.is_some() || self.pending_join_call.is_some() {
            self.leave_current_lobby();
        }
        let lt = parse_lobby_type(lobby_type_str);
        let cap = i32::from(max_members.clamp(1, 16));
        let call = self.backend.create_lobby(lt, cap)?;
        self.pending_create_call = Some(call);
        self.is_host = true;
        self.state = "creating".to_string();
        self.last_error = None;
        Ok(())
    }

    pub fn join_lobby(&mut self, lobby_id_str: &str) -> H2tResult<()> {
        let lid = parse_u64_id(lobby_id_str)?;
        if self.lobby_id == Some(lid) && !self.is_host {
            return Ok(());
        }
        if self.lobby_id.is_some()
            || self.pending_create_call.is_some()
            || self.pending_join_call.is_some()
        {
            self.leave_current_lobby();
        }
        let call = self.backend.join_lobby(lid)?;
        self.pending_join_call = Some(call);
        self.is_host = false;
        self.state = "joining".to_string();
        self.last_error = None;
        Ok(())
    }

    pub fn take_pending_join_request(&mut self) -> Option<SteamJoinRequest> {
        self.pending_invite.take()
    }

    fn flush_member_metadata(&mut self, lid: u64) {
        let pairs: Vec<(String, String)> = self
            .member_metadata
            .iter()
            .map(|(k, v)| (k.clone(), v.clone()))
            .collect();
        for (k, v) in pairs {
            self.backend.set_lobby_member_data(lid, &k, &v);
        }
    }

    pub fn poll(&mut self) -> SteamSessionSnapshot {
        if self.shut_down {
            return SteamSessionSnapshot {
                available: false,
                state: "unavailable".to_string(),
                is_host: false,
                local_steam_id64: None,
                local_name: None,
                lobby_id: None,
                host_steam_id64: None,
                steam_invite_uri: None,
                room_id: None,
                room_phase: None,
                max_players: None,
                h2t_room_uri: None,
                game_join_uri: None,
                ai_member_name: None,
                save_id: None,
                save_name: None,
                my_ready: None,
                my_has_game: None,
                members: Vec::new(),
                pending_invite: None,
                error: self.last_error.clone(),
            };
        }

        self.backend.run_callbacks();

        for (req_lobby, req_friend) in self.backend.drain_join_requests() {
            if req_lobby != 0 {
                let lid_s = req_lobby.to_string();
                let fid_s = req_friend.to_string();
                let uri = if req_friend != 0 {
                    format!("steam://joinlobby/{HADES2_STEAM_APP_ID}/{lid_s}/{fid_s}")
                } else {
                    format!("steam://joinlobby/{HADES2_STEAM_APP_ID}/{lid_s}")
                };
                self.pending_invite = Some(SteamJoinRequest {
                    lobby_id: lid_s,
                    friend_steam_id64: fid_s,
                    steam_invite_uri: uri,
                });
            }
        }

        if let Some(call) = self.pending_create_call {
            match self.backend.poll_create_lobby(call) {
                LobbyCreatePoll::Pending => {}
                LobbyCreatePoll::Created(lid) => {
                    self.pending_create_call = None;
                    self.lobby_id = Some(lid);
                    self.is_host = true;
                    self.state = "hosting".to_string();
                    self.last_error = None;
                    let host_str = self.local_steam_id64.to_string();
                    let _ = self.backend.set_lobby_data(lid, LOBBY_KEY_HOST, &host_str);
                    let _ = self
                        .backend
                        .set_lobby_data(lid, LOBBY_KEY_VER, crate::LAUNCHER_VERSION);
                    let _ = self.backend.set_lobby_data(lid, LOBBY_KEY_STATE, "open");
                    let meta_pairs: Vec<(String, String)> = self
                        .pending_metadata
                        .iter()
                        .map(|(k, v)| (k.clone(), v.clone()))
                        .collect();
                    for (k, v) in meta_pairs {
                        let _ = self.backend.set_lobby_data(lid, &k, &v);
                    }
                    self.flush_member_metadata(lid);
                }
                LobbyCreatePoll::Failed(msg) => {
                    self.pending_create_call = None;
                    self.state = "error".to_string();
                    self.last_error = Some(msg);
                }
            }
        }

        if let Some(call) = self.pending_join_call {
            match self.backend.poll_join_lobby(call) {
                LobbyJoinPoll::Pending => {}
                LobbyJoinPoll::Joined(lid) => {
                    self.pending_join_call = None;
                    self.lobby_id = Some(lid);
                    self.is_host = false;
                    self.state = "joined".to_string();
                    self.last_error = None;
                    self.flush_member_metadata(lid);
                }
                LobbyJoinPoll::Failed(msg) => {
                    self.pending_join_call = None;
                    self.is_host = false;
                    self.state = "error".to_string();
                    self.last_error = Some(msg);
                }
            }
        }

        let logged_on = self.backend.is_logged_on();
        let lobby_id_str = self.lobby_id.map(|id| id.to_string());
        let local_id_str = if self.local_steam_id64 != 0 {
            Some(self.local_steam_id64.to_string())
        } else {
            None
        };

        let (
            host_id_str,
            room_id,
            room_phase,
            max_players,
            h2t_room_uri,
            game_join_uri,
            ai_member_name,
            save_id,
            save_name,
            members,
        ) = if let Some(lid) = self.lobby_id.filter(|_| logged_on) {
            let data_host = self
                .backend
                .get_lobby_data(lid, LOBBY_KEY_HOST)
                .filter(|s| !s.trim().is_empty());
            let owner_id = self.backend.get_lobby_owner(lid);
            let resolved_host = data_host.or_else(|| {
                if owner_id != 0 {
                    Some(owner_id.to_string())
                } else if self.is_host {
                    local_id_str.clone()
                } else {
                    None
                }
            });
            let r_id = self
                .backend
                .get_lobby_data(lid, LOBBY_KEY_ROOM_ID)
                .filter(|s| !s.trim().is_empty());
            let r_phase = self
                .backend
                .get_lobby_data(lid, LOBBY_KEY_PHASE)
                .filter(|s| !s.trim().is_empty())
                .or_else(|| {
                    let st = self.backend.get_lobby_data(lid, LOBBY_KEY_STATE)?;
                    if st == "in_game" {
                        Some("in_game".to_string())
                    } else {
                        Some("waiting".to_string())
                    }
                });
            let max_p = self
                .backend
                .get_lobby_data(lid, LOBBY_KEY_MAX_PLAYERS)
                .and_then(|s| s.trim().parse::<u8>().ok())
                .or_else(|| self.backend.get_lobby_member_limit(lid));
            let room_uri = self
                .backend
                .get_lobby_data(lid, LOBBY_KEY_ROOM_URI)
                .filter(|s| !s.trim().is_empty());
            let game_uri = self
                .backend
                .get_lobby_data(lid, LOBBY_KEY_GAME_JOIN)
                .filter(|s| !s.trim().is_empty());
            let ai_name = self
                .backend
                .get_lobby_data(lid, LOBBY_KEY_AI_NAME)
                .filter(|s| !s.trim().is_empty());
            let s_id = self
                .backend
                .get_lobby_data(lid, LOBBY_KEY_SAVE_ID)
                .filter(|s| !s.trim().is_empty());
            let s_name = self
                .backend
                .get_lobby_data(lid, LOBBY_KEY_SAVE_NAME)
                .filter(|s| !s.trim().is_empty());
            let mems = self.backend.lobby_members(lid);
            (
                resolved_host,
                r_id,
                r_phase,
                max_p,
                room_uri,
                game_uri,
                ai_name,
                s_id,
                s_name,
                mems,
            )
        } else {
            (
                if self.is_host {
                    local_id_str.clone()
                } else {
                    None
                },
                None,
                None,
                None,
                None,
                None,
                None,
                None,
                None,
                Vec::new(),
            )
        };

        let steam_invite_uri = lobby_id_str.as_ref().map(|lid| match &host_id_str {
            Some(hid) => format!("steam://joinlobby/{HADES2_STEAM_APP_ID}/{lid}/{hid}"),
            None => format!("steam://joinlobby/{HADES2_STEAM_APP_ID}/{lid}"),
        });

        SteamSessionSnapshot {
            available: logged_on,
            state: if logged_on {
                self.state.clone()
            } else {
                "unavailable".to_string()
            },
            is_host: self.is_host,
            local_steam_id64: local_id_str,
            local_name: if self.local_name.is_empty() {
                None
            } else {
                Some(self.local_name.clone())
            },
            lobby_id: lobby_id_str,
            host_steam_id64: host_id_str,
            steam_invite_uri,
            room_id,
            room_phase,
            max_players,
            h2t_room_uri,
            game_join_uri,
            ai_member_name,
            save_id,
            save_name,
            my_ready: if self.is_in_lobby() {
                Some(self.my_ready)
            } else {
                None
            },
            my_has_game: Some(self.my_has_game),
            members,
            pending_invite: self.pending_invite.clone(),
            error: self.last_error.clone(),
        }
    }

    /// Lists Steam friends sorted with Online first, then Busy/Away, then Offline,
    /// and alphabetically by persona name within each tier.
    pub fn list_friends(&mut self, query: Option<&str>) -> Vec<SteamFriendInfo> {
        if self.shut_down {
            return Vec::new();
        }
        self.backend.run_callbacks();
        let mut friends = self.backend.list_friends();
        if let Some(q) = query.map(str::trim).filter(|s| !s.is_empty()) {
            let needle = q.to_ascii_lowercase();
            friends.retain(|f| {
                f.name.to_ascii_lowercase().contains(&needle)
                    || f.steam_id64.contains(&needle)
            });
        }
        friends.sort_by(|a, b| {
            let tier = |f: &SteamFriendInfo| -> u8 {
                match f.state_label.as_str() {
                    "online" => 0,
                    "busy" => 1,
                    "away" => 2,
                    _ => 3,
                }
            };
            tier(a)
                .cmp(&tier(b))
                .then_with(|| a.name.to_ascii_lowercase().cmp(&b.name.to_ascii_lowercase()))
        });
        friends
    }

    /// Sends a direct Steam chat lobby invite card (`ISteamMatchmaking::InviteUserToLobby`)
    /// to a specific friend without requiring any game window or overlay.
    pub fn invite_friend(&mut self, friend_steam_id64: &str) -> H2tResult<bool> {
        let friend_id = parse_u64_id(friend_steam_id64)?;
        let Some(lid) = self.lobby_id else {
            return Err(H2tError::validation(
                "steam_lobby_not_ready",
                "Steam lobby is still being created; wait a moment and try again",
            ));
        };
        let ok = self.backend.invite_user_to_lobby(lid, friend_id);
        if !ok {
            return Err(H2tError::Bridge(
                "Steam InviteUserToLobby returned false".to_string(),
            ));
        }
        Ok(true)
    }

    pub fn open_invite_dialog(&mut self) -> H2tResult<bool> {
        let Some(lid) = self.lobby_id else {
            return Err(H2tError::validation(
                "steam_lobby_not_ready",
                "Steam lobby is not ready yet",
            ));
        };
        Ok(self.backend.open_invite_dialog(lid))
    }

    pub fn lobby_id(&self) -> Option<String> {
        self.lobby_id.map(|id| id.to_string())
    }

    pub fn local_steam_id64(&self) -> Option<String> {
        if self.local_steam_id64 != 0 {
            Some(self.local_steam_id64.to_string())
        } else {
            None
        }
    }

    pub fn local_persona_name(&self) -> Option<&str> {
        let trimmed = self.local_name.trim();
        if trimmed.is_empty() {
            None
        } else {
            Some(trimmed)
        }
    }

    pub fn shutdown(&mut self) {
        if self.shut_down {
            return;
        }
        self.shut_down = true;
        if let Some(lid) = self.lobby_id.take() {
            self.backend.leave_lobby(lid);
        }
        self.pending_create_call = None;
        self.pending_join_call = None;
        self.is_host = false;
        self.backend.shutdown();
    }
}

impl Drop for LauncherSteamSession {
    fn drop(&mut self) {
        self.shutdown();
    }
}

/// Locates `steam_api64.dll` from a configured `ship_dir` (never downloads or bundles Valve DLLs).
pub fn find_steam_api_dll(ship_dir: &Path) -> Option<PathBuf> {
    let direct = ship_dir.join("steam_api64.dll");
    if direct.is_file() {
        return Some(direct);
    }
    let nested = ship_dir.join("Ship").join("steam_api64.dll");
    if nested.is_file() {
        return Some(nested);
    }
    None
}

#[cfg(windows)]
mod windows_live {
    use super::*;
    use std::collections::HashMap;
    use std::ffi::{c_char, c_void, CStr, CString};
    use std::os::windows::ffi::OsStrExt;

    type HModule = *mut c_void;

    #[link(name = "kernel32")]
    extern "system" {
        fn LoadLibraryW(lp_lib_file_name: *const u16) -> HModule;
        fn FreeLibrary(h_lib_module: HModule) -> i32;
        fn GetProcAddress(h_module: HModule, lp_proc_name: *const c_char) -> *mut c_void;
    }

    // All Steamworks x64 callback structs verified against native/steam-bridge/steam_abi.hpp.
    #[repr(C)]
    struct CallbackMsgRaw {
        m_h_steam_user: i32,
        m_i_callback: i32,
        m_pub_param: *mut u8,
        m_cub_param: i32,
        _pad: i32,
    }

    #[repr(C)]
    struct SteamAPICallCompletedRaw {
        m_h_async_call: u64,
        m_i_callback: i32,
        m_cub_param: u32,
    }

    #[repr(C)]
    struct GameLobbyJoinRequestedRaw {
        m_steam_id_lobby: u64,
        m_steam_id_friend: u64,
    }

    #[repr(C)]
    struct LobbyCreatedRaw {
        m_e_result: i32,
        _pad: i32,
        m_ul_steam_id_lobby: u64,
    }

    #[repr(C)]
    struct LobbyEnterRaw {
        m_ul_steam_id_lobby: u64,
        m_rgf_chat_permissions: u32,
        m_b_locked: u8,
        _pad1: [u8; 3],
        m_e_chat_room_enter_response: u32,
        _pad2: u32,
    }

    const _: () = assert!(std::mem::size_of::<CallbackMsgRaw>() == 24);
    const _: () = assert!(std::mem::size_of::<SteamAPICallCompletedRaw>() == 16);
    const _: () = assert!(std::mem::size_of::<GameLobbyJoinRequestedRaw>() == 16);
    const _: () = assert!(std::mem::size_of::<LobbyCreatedRaw>() == 16);
    const _: () = assert!(std::mem::size_of::<LobbyEnterRaw>() == 24);

    type FnSteamInternalInit = unsafe extern "C" fn(*const c_char, *mut c_char) -> i32;
    type FnVoid = unsafe extern "C" fn();
    type FnGetHSteamUser = unsafe extern "C" fn() -> i32;
    type FnGetHSteamPipe = unsafe extern "C" fn() -> i32;
    type FnMdRunFrame = unsafe extern "C" fn(i32);
    type FnMdGetNextCb = unsafe extern "C" fn(i32, *mut CallbackMsgRaw) -> bool;
    type FnMdFreeLastCb = unsafe extern "C" fn(i32);
    type FnMdGetApiResult =
        unsafe extern "C" fn(i32, u64, *mut c_void, i32, i32, *mut bool) -> bool;
    type FnFindOrCreateUserIface = unsafe extern "C" fn(i32, *const c_char) -> *mut c_void;
    type FnGetIface = unsafe extern "C" fn() -> *mut c_void;
    type FnUserLoggedOn = unsafe extern "C" fn(*mut c_void) -> bool;
    type FnUserGetSteamId = unsafe extern "C" fn(*mut c_void) -> u64;
    type FnFriendsGetPersonaName = unsafe extern "C" fn(*mut c_void) -> *const c_char;
    type FnFriendsGetCount = unsafe extern "C" fn(*mut c_void, i32) -> i32;
    type FnFriendsGetByIndex = unsafe extern "C" fn(*mut c_void, i32, i32) -> u64;
    type FnFriendsGetFriendName = unsafe extern "C" fn(*mut c_void, u64) -> *const c_char;
    type FnFriendsGetFriendState = unsafe extern "C" fn(*mut c_void, u64) -> i32;
    type FnFriendsOpenInvite = unsafe extern "C" fn(*mut c_void, u64);
    type FnMmCreateLobby = unsafe extern "C" fn(*mut c_void, i32, i32) -> u64;
    type FnMmJoinLobby = unsafe extern "C" fn(*mut c_void, u64) -> u64;
    type FnMmLeaveLobby = unsafe extern "C" fn(*mut c_void, u64);
    type FnMmSetLobbyData =
        unsafe extern "C" fn(*mut c_void, u64, *const c_char, *const c_char) -> bool;
    type FnMmGetLobbyData = unsafe extern "C" fn(*mut c_void, u64, *const c_char) -> *const c_char;
    type FnMmSetMemberData = unsafe extern "C" fn(*mut c_void, u64, *const c_char, *const c_char);
    type FnMmGetMemberData =
        unsafe extern "C" fn(*mut c_void, u64, u64, *const c_char) -> *const c_char;
    type FnMmGetMemberLimit = unsafe extern "C" fn(*mut c_void, u64) -> i32;
    type FnMmGetLobbyOwner = unsafe extern "C" fn(*mut c_void, u64) -> u64;
    type FnMmGetNumMembers = unsafe extern "C" fn(*mut c_void, u64) -> i32;
    type FnMmGetMemberByIndex = unsafe extern "C" fn(*mut c_void, u64, i32) -> u64;
    type FnMmInviteUser = unsafe extern "C" fn(*mut c_void, u64, u64) -> bool;

    unsafe fn load_sym<T: Copy>(hmod: HModule, name: &str) -> H2tResult<T> {
        let cname = CString::new(name)
            .map_err(|_| H2tError::Bridge(format!("invalid symbol name {name:?}")))?;
        let ptr = GetProcAddress(hmod, cname.as_ptr());
        if ptr.is_null() {
            return Err(H2tError::Bridge(format!(
                "steam_api64.dll missing export {name}"
            )));
        }
        Ok(std::mem::transmute_copy(&ptr))
    }

    unsafe fn cstr_to_string(ptr: *const c_char) -> String {
        if ptr.is_null() {
            return String::new();
        }
        CStr::from_ptr(ptr).to_string_lossy().into_owned()
    }

    pub struct LiveSteamBackend {
        hmod: HModule,
        shutdown_fn: FnVoid,
        get_hsteam_user_fn: FnGetHSteamUser,
        get_hsteam_pipe_fn: FnGetHSteamPipe,
        md_run_frame_fn: FnMdRunFrame,
        md_get_next_cb_fn: FnMdGetNextCb,
        md_free_last_cb_fn: FnMdFreeLastCb,
        md_get_api_result_fn: FnMdGetApiResult,
        find_iface_fn: FnFindOrCreateUserIface,
        user_v023_fn: Option<FnGetIface>,
        friends_v018_fn: Option<FnGetIface>,
        mm_v009_fn: Option<FnGetIface>,
        user_logged_on_fn: FnUserLoggedOn,
        user_get_id_fn: FnUserGetSteamId,
        friends_persona_fn: FnFriendsGetPersonaName,
        friends_count_fn: FnFriendsGetCount,
        friends_by_index_fn: FnFriendsGetByIndex,
        friends_name_fn: FnFriendsGetFriendName,
        friends_state_fn: FnFriendsGetFriendState,
        friends_open_invite_fn: Option<FnFriendsOpenInvite>,
        mm_create_lobby_fn: FnMmCreateLobby,
        mm_join_lobby_fn: FnMmJoinLobby,
        mm_leave_lobby_fn: FnMmLeaveLobby,
        mm_set_data_fn: FnMmSetLobbyData,
        mm_get_data_fn: FnMmGetLobbyData,
        mm_set_member_data_fn: FnMmSetMemberData,
        mm_get_member_data_fn: FnMmGetMemberData,
        mm_get_member_limit_fn: Option<FnMmGetMemberLimit>,
        mm_get_owner_fn: FnMmGetLobbyOwner,
        mm_num_members_fn: FnMmGetNumMembers,
        mm_member_by_index_fn: FnMmGetMemberByIndex,
        mm_invite_user_fn: FnMmInviteUser,
        create_results: HashMap<u64, LobbyCreatePoll>,
        join_results: HashMap<u64, LobbyJoinPoll>,
        pending_join_requests: Vec<(u64, u64)>,
        initialized: bool,
    }

    // Raw pointers inside LiveSteamBackend are function pointers & a module handle guarded by a Mutex.
    unsafe impl Send for LiveSteamBackend {}

    impl LiveSteamBackend {
        pub fn init_from_ship_dir(ship_dir: &Path) -> H2tResult<Self> {
            let dll_path = find_steam_api_dll(ship_dir).ok_or_else(|| {
                H2tError::not_found(
                    "steam_api_dll_missing",
                    format!("steam_api64.dll not found in {}", ship_dir.display()),
                )
            })?;

            // Set SteamAppId so SteamInternal_SteamAPI_Init attaches to Hades II (1145350).
            std::env::set_var("SteamAppId", HADES2_STEAM_APP_ID.to_string());
            std::env::set_var("SteamGameId", HADES2_STEAM_APP_ID.to_string());

            let wide: Vec<u16> = dll_path
                .as_os_str()
                .encode_wide()
                .chain(std::iter::once(0))
                .collect();
            let hmod = unsafe { LoadLibraryW(wide.as_ptr()) };
            if hmod.is_null() {
                return Err(H2tError::Bridge(format!(
                    "failed loading {}",
                    dll_path.display()
                )));
            }

            let res = unsafe { Self::bind_and_init(hmod) };
            match res {
                Ok(b) => Ok(b),
                Err(e) => {
                    unsafe {
                        FreeLibrary(hmod);
                    }
                    Err(e)
                }
            }
        }

        unsafe fn bind_and_init(hmod: HModule) -> H2tResult<Self> {
            let init_fn: FnSteamInternalInit = load_sym(hmod, "SteamInternal_SteamAPI_Init")?;
            let shutdown_fn: FnVoid = load_sym(hmod, "SteamAPI_Shutdown")?;
            let get_hsteam_user_fn: FnGetHSteamUser = load_sym(hmod, "SteamAPI_GetHSteamUser")?;
            let get_hsteam_pipe_fn: FnGetHSteamPipe = load_sym(hmod, "SteamAPI_GetHSteamPipe")?;
            let md_init_fn: FnVoid = load_sym(hmod, "SteamAPI_ManualDispatch_Init")?;
            let md_run_frame_fn: FnMdRunFrame =
                load_sym(hmod, "SteamAPI_ManualDispatch_RunFrame")?;
            let md_get_next_cb_fn: FnMdGetNextCb =
                load_sym(hmod, "SteamAPI_ManualDispatch_GetNextCallback")?;
            let md_free_last_cb_fn: FnMdFreeLastCb =
                load_sym(hmod, "SteamAPI_ManualDispatch_FreeLastCallback")?;
            let md_get_api_result_fn: FnMdGetApiResult =
                load_sym(hmod, "SteamAPI_ManualDispatch_GetAPICallResult")?;

            let find_iface_fn: FnFindOrCreateUserIface =
                load_sym(hmod, "SteamInternal_FindOrCreateUserInterface")?;
            let user_v023_fn = load_sym(hmod, "SteamAPI_SteamUser_v023").ok();
            let friends_v018_fn = load_sym(hmod, "SteamAPI_SteamFriends_v018").ok();
            let mm_v009_fn = load_sym(hmod, "SteamAPI_SteamMatchmaking_v009").ok();

            let user_logged_on_fn: FnUserLoggedOn =
                load_sym(hmod, "SteamAPI_ISteamUser_BLoggedOn")?;
            let user_get_id_fn: FnUserGetSteamId =
                load_sym(hmod, "SteamAPI_ISteamUser_GetSteamID")?;
            let friends_persona_fn: FnFriendsGetPersonaName =
                load_sym(hmod, "SteamAPI_ISteamFriends_GetPersonaName")?;
            let friends_count_fn: FnFriendsGetCount =
                load_sym(hmod, "SteamAPI_ISteamFriends_GetFriendCount")?;
            let friends_by_index_fn: FnFriendsGetByIndex =
                load_sym(hmod, "SteamAPI_ISteamFriends_GetFriendByIndex")?;
            let friends_name_fn: FnFriendsGetFriendName =
                load_sym(hmod, "SteamAPI_ISteamFriends_GetFriendPersonaName")?;
            let friends_state_fn: FnFriendsGetFriendState =
                load_sym(hmod, "SteamAPI_ISteamFriends_GetFriendPersonaState")?;
            let friends_open_invite_fn =
                load_sym(hmod, "SteamAPI_ISteamFriends_ActivateGameOverlayInviteDialog").ok();

            let mm_create_lobby_fn: FnMmCreateLobby =
                load_sym(hmod, "SteamAPI_ISteamMatchmaking_CreateLobby")?;
            let mm_join_lobby_fn: FnMmJoinLobby =
                load_sym(hmod, "SteamAPI_ISteamMatchmaking_JoinLobby")?;
            let mm_leave_lobby_fn: FnMmLeaveLobby =
                load_sym(hmod, "SteamAPI_ISteamMatchmaking_LeaveLobby")?;
            let mm_set_data_fn: FnMmSetLobbyData =
                load_sym(hmod, "SteamAPI_ISteamMatchmaking_SetLobbyData")?;
            let mm_get_data_fn: FnMmGetLobbyData =
                load_sym(hmod, "SteamAPI_ISteamMatchmaking_GetLobbyData")?;
            let mm_set_member_data_fn: FnMmSetMemberData =
                load_sym(hmod, "SteamAPI_ISteamMatchmaking_SetLobbyMemberData")?;
            let mm_get_member_data_fn: FnMmGetMemberData =
                load_sym(hmod, "SteamAPI_ISteamMatchmaking_GetLobbyMemberData")?;
            let mm_get_member_limit_fn =
                load_sym(hmod, "SteamAPI_ISteamMatchmaking_GetLobbyMemberLimit").ok();
            let mm_get_owner_fn: FnMmGetLobbyOwner =
                load_sym(hmod, "SteamAPI_ISteamMatchmaking_GetLobbyOwner")?;
            let mm_num_members_fn: FnMmGetNumMembers =
                load_sym(hmod, "SteamAPI_ISteamMatchmaking_GetNumLobbyMembers")?;
            let mm_member_by_index_fn: FnMmGetMemberByIndex =
                load_sym(hmod, "SteamAPI_ISteamMatchmaking_GetLobbyMemberByIndex")?;
            let mm_invite_user_fn: FnMmInviteUser =
                load_sym(hmod, "SteamAPI_ISteamMatchmaking_InviteUserToLobby")?;

            let mut err_buf = [0i8; 1024];
            let rc = init_fn(std::ptr::null(), err_buf.as_mut_ptr());
            if rc != 0 {
                let detail = cstr_to_string(err_buf.as_ptr());
                return Err(H2tError::Bridge(format!(
                    "SteamAPI init failed (rc={rc}): {}",
                    if detail.is_empty() {
                        "Steam client not running or unavailable"
                    } else {
                        detail.as_str()
                    }
                )));
            }

            // Enable official Valve ManualDispatch so we capture GameLobbyJoinRequested_t (333)
            // alongside async CreateLobby (513) & JoinLobby (504) completions cleanly.
            md_init_fn();

            Ok(Self {
                hmod,
                shutdown_fn,
                get_hsteam_user_fn,
                get_hsteam_pipe_fn,
                md_run_frame_fn,
                md_get_next_cb_fn,
                md_free_last_cb_fn,
                md_get_api_result_fn,
                find_iface_fn,
                user_v023_fn,
                friends_v018_fn,
                mm_v009_fn,
                user_logged_on_fn,
                user_get_id_fn,
                friends_persona_fn,
                friends_count_fn,
                friends_by_index_fn,
                friends_name_fn,
                friends_state_fn,
                friends_open_invite_fn,
                mm_create_lobby_fn,
                mm_join_lobby_fn,
                mm_leave_lobby_fn,
                mm_set_data_fn,
                mm_get_data_fn,
                mm_set_member_data_fn,
                mm_get_member_data_fn,
                mm_get_member_limit_fn,
                mm_get_owner_fn,
                mm_num_members_fn,
                mm_member_by_index_fn,
                mm_invite_user_fn,
                create_results: HashMap::new(),
                join_results: HashMap::new(),
                pending_join_requests: Vec::new(),
                initialized: true,
            })
        }

        fn iface(&self, direct: Option<FnGetIface>, name: &[u8]) -> *mut c_void {
            unsafe {
                if let Some(f) = direct {
                    let p = f();
                    if !p.is_null() {
                        return p;
                    }
                }
                let hu = (self.get_hsteam_user_fn)();
                if hu == 0 {
                    return std::ptr::null_mut();
                }
                (self.find_iface_fn)(hu, name.as_ptr() as *const c_char)
            }
        }

        fn user_iface(&self) -> *mut c_void {
            self.iface(self.user_v023_fn, b"SteamUser023\0")
        }

        fn friends_iface(&self) -> *mut c_void {
            self.iface(self.friends_v018_fn, b"SteamFriends018\0")
        }

        fn mm_iface(&self) -> *mut c_void {
            self.iface(self.mm_v009_fn, b"SteamMatchMaking009\0")
        }
    }

    impl SteamBackend for LiveSteamBackend {
        fn run_callbacks(&mut self) {
            if !self.initialized {
                return;
            }
            unsafe {
                let pipe = (self.get_hsteam_pipe_fn)();
                if pipe == 0 {
                    return;
                }
                (self.md_run_frame_fn)(pipe);
                let mut cb = CallbackMsgRaw {
                    m_h_steam_user: 0,
                    m_i_callback: 0,
                    m_pub_param: std::ptr::null_mut(),
                    m_cub_param: 0,
                    _pad: 0,
                };
                // Drain bounded batch per poll so the queue never backs up or loops forever.
                for _ in 0..128 {
                    if !(self.md_get_next_cb_fn)(pipe, &mut cb) {
                        break;
                    }
                    if cb.m_i_callback == CALLBACK_GAME_LOBBY_JOIN_REQUESTED
                        && cb.m_cub_param >= std::mem::size_of::<GameLobbyJoinRequestedRaw>() as i32
                        && !cb.m_pub_param.is_null()
                    {
                        let req = std::ptr::read_unaligned(
                            cb.m_pub_param.cast::<GameLobbyJoinRequestedRaw>(),
                        );
                        if req.m_steam_id_lobby != 0 {
                            self.pending_join_requests
                                .push((req.m_steam_id_lobby, req.m_steam_id_friend));
                        }
                    } else if cb.m_i_callback == CALLBACK_STEAM_API_CALL_COMPLETED
                        && cb.m_cub_param >= std::mem::size_of::<SteamAPICallCompletedRaw>() as i32
                        && !cb.m_pub_param.is_null()
                    {
                        let done = std::ptr::read_unaligned(
                            cb.m_pub_param.cast::<SteamAPICallCompletedRaw>(),
                        );
                        if done.m_i_callback == CALLBACK_LOBBY_CREATED {
                            let mut raw = LobbyCreatedRaw {
                                m_e_result: 0,
                                _pad: 0,
                                m_ul_steam_id_lobby: 0,
                            };
                            let mut failed = false;
                            let ok = (self.md_get_api_result_fn)(
                                pipe,
                                done.m_h_async_call,
                                (&mut raw as *mut LobbyCreatedRaw).cast::<c_void>(),
                                std::mem::size_of::<LobbyCreatedRaw>() as i32,
                                CALLBACK_LOBBY_CREATED,
                                &mut failed,
                            );
                            let outcome = if !ok || failed {
                                LobbyCreatePoll::Failed(
                                    "Steam CreateLobby IO failure".to_string(),
                                )
                            } else if raw.m_e_result != ERESULT_OK || raw.m_ul_steam_id_lobby == 0 {
                                LobbyCreatePoll::Failed(format!(
                                    "Steam CreateLobby rejected (EResult={})",
                                    raw.m_e_result
                                ))
                            } else {
                                LobbyCreatePoll::Created(raw.m_ul_steam_id_lobby)
                            };
                            self.create_results.insert(done.m_h_async_call, outcome);
                        } else if done.m_i_callback == CALLBACK_LOBBY_ENTER {
                            let mut raw = LobbyEnterRaw {
                                m_ul_steam_id_lobby: 0,
                                m_rgf_chat_permissions: 0,
                                m_b_locked: 0,
                                _pad1: [0; 3],
                                m_e_chat_room_enter_response: 0,
                                _pad2: 0,
                            };
                            let mut failed = false;
                            let ok = (self.md_get_api_result_fn)(
                                pipe,
                                done.m_h_async_call,
                                (&mut raw as *mut LobbyEnterRaw).cast::<c_void>(),
                                std::mem::size_of::<LobbyEnterRaw>() as i32,
                                CALLBACK_LOBBY_ENTER,
                                &mut failed,
                            );
                            let outcome = if !ok || failed {
                                LobbyJoinPoll::Failed("Steam JoinLobby IO failure".to_string())
                            } else if raw.m_e_chat_room_enter_response
                                != CHAT_ROOM_ENTER_RESPONSE_SUCCESS
                                || raw.m_ul_steam_id_lobby == 0
                            {
                                LobbyJoinPoll::Failed(format!(
                                    "Steam JoinLobby rejected (response={})",
                                    raw.m_e_chat_room_enter_response
                                ))
                            } else {
                                LobbyJoinPoll::Joined(raw.m_ul_steam_id_lobby)
                            };
                            self.join_results.insert(done.m_h_async_call, outcome);
                        }
                    }
                    (self.md_free_last_cb_fn)(pipe);
                }
            }
        }

        fn is_logged_on(&self) -> bool {
            if !self.initialized {
                return false;
            }
            let u = self.user_iface();
            if u.is_null() {
                return false;
            }
            unsafe { (self.user_logged_on_fn)(u) }
        }

        fn local_steam_id64(&self) -> u64 {
            let u = self.user_iface();
            if u.is_null() {
                return 0;
            }
            unsafe { (self.user_get_id_fn)(u) }
        }

        fn local_persona_name(&self) -> String {
            let f = self.friends_iface();
            if f.is_null() {
                return String::new();
            }
            unsafe { cstr_to_string((self.friends_persona_fn)(f)) }
        }

        fn create_lobby(&mut self, lobby_type: i32, max_members: i32) -> H2tResult<u64> {
            let mm = self.mm_iface();
            if mm.is_null() {
                return Err(H2tError::Bridge(
                    "ISteamMatchmaking interface unavailable".to_string(),
                ));
            }
            let call = unsafe { (self.mm_create_lobby_fn)(mm, lobby_type, max_members) };
            if call == 0 {
                return Err(H2tError::Bridge(
                    "ISteamMatchmaking::CreateLobby returned invalid call handle".to_string(),
                ));
            }
            Ok(call)
        }

        fn poll_create_lobby(&mut self, api_call: u64) -> LobbyCreatePoll {
            self.create_results
                .remove(&api_call)
                .unwrap_or(LobbyCreatePoll::Pending)
        }

        fn join_lobby(&mut self, lobby_id: u64) -> H2tResult<u64> {
            let mm = self.mm_iface();
            if mm.is_null() {
                return Err(H2tError::Bridge(
                    "ISteamMatchmaking interface unavailable".to_string(),
                ));
            }
            let call = unsafe { (self.mm_join_lobby_fn)(mm, lobby_id) };
            if call == 0 {
                return Err(H2tError::Bridge(
                    "ISteamMatchmaking::JoinLobby returned invalid call handle".to_string(),
                ));
            }
            Ok(call)
        }

        fn poll_join_lobby(&mut self, api_call: u64) -> LobbyJoinPoll {
            self.join_results
                .remove(&api_call)
                .unwrap_or(LobbyJoinPoll::Pending)
        }

        fn leave_lobby(&mut self, lobby_id: u64) {
            if lobby_id == 0 || !self.initialized {
                return;
            }
            let mm = self.mm_iface();
            if !mm.is_null() {
                unsafe { (self.mm_leave_lobby_fn)(mm, lobby_id) };
            }
        }

        fn set_lobby_data(&mut self, lobby_id: u64, key: &str, value: &str) -> bool {
            if lobby_id == 0 || !self.initialized {
                return false;
            }
            let mm = self.mm_iface();
            if mm.is_null() {
                return false;
            }
            let (Ok(ck), Ok(cv)) = (CString::new(key), CString::new(value)) else {
                return false;
            };
            unsafe { (self.mm_set_data_fn)(mm, lobby_id, ck.as_ptr(), cv.as_ptr()) }
        }

        fn get_lobby_data(&self, lobby_id: u64, key: &str) -> Option<String> {
            if lobby_id == 0 || !self.initialized {
                return None;
            }
            let mm = self.mm_iface();
            if mm.is_null() {
                return None;
            }
            let Ok(ck) = CString::new(key) else {
                return None;
            };
            let s = unsafe { cstr_to_string((self.mm_get_data_fn)(mm, lobby_id, ck.as_ptr())) };
            if s.is_empty() {
                None
            } else {
                Some(s)
            }
        }

        fn set_lobby_member_data(&mut self, lobby_id: u64, key: &str, value: &str) {
            if lobby_id == 0 || !self.initialized {
                return;
            }
            let mm = self.mm_iface();
            if mm.is_null() {
                return;
            }
            let (Ok(ck), Ok(cv)) = (CString::new(key), CString::new(value)) else {
                return;
            };
            unsafe { (self.mm_set_member_data_fn)(mm, lobby_id, ck.as_ptr(), cv.as_ptr()) };
        }

        fn get_lobby_member_data(
            &self,
            lobby_id: u64,
            member_id: u64,
            key: &str,
        ) -> Option<String> {
            if lobby_id == 0 || member_id == 0 || !self.initialized {
                return None;
            }
            let mm = self.mm_iface();
            if mm.is_null() {
                return None;
            }
            let Ok(ck) = CString::new(key) else {
                return None;
            };
            let s = unsafe {
                cstr_to_string((self.mm_get_member_data_fn)(
                    mm,
                    lobby_id,
                    member_id,
                    ck.as_ptr(),
                ))
            };
            if s.is_empty() {
                None
            } else {
                Some(s)
            }
        }

        fn get_lobby_member_limit(&self, lobby_id: u64) -> Option<u8> {
            if lobby_id == 0 || !self.initialized {
                return None;
            }
            let limit_fn = self.mm_get_member_limit_fn?;
            let mm = self.mm_iface();
            if mm.is_null() {
                return None;
            }
            let lim = unsafe { limit_fn(mm, lobby_id) };
            if (1..=16).contains(&lim) {
                Some(lim as u8)
            } else {
                None
            }
        }

        fn get_lobby_owner(&self, lobby_id: u64) -> u64 {
            if lobby_id == 0 || !self.initialized {
                return 0;
            }
            let mm = self.mm_iface();
            if mm.is_null() {
                return 0;
            }
            unsafe { (self.mm_get_owner_fn)(mm, lobby_id) }
        }

        fn lobby_members(&self, lobby_id: u64) -> Vec<SteamLobbyMember> {
            let mut out = Vec::new();
            if lobby_id == 0 || !self.initialized {
                return out;
            }
            let mm = self.mm_iface();
            if mm.is_null() {
                return out;
            }
            let friends = self.friends_iface();
            let self_id = self.local_steam_id64();
            let owner = unsafe { (self.mm_get_owner_fn)(mm, lobby_id) };
            let count = unsafe { (self.mm_num_members_fn)(mm, lobby_id) }.clamp(0, 64);
            for i in 0..count {
                let sid = unsafe { (self.mm_member_by_index_fn)(mm, lobby_id, i) };
                if sid == 0 {
                    continue;
                }
                let name = if !friends.is_null() {
                    if sid == self_id {
                        unsafe { cstr_to_string((self.friends_persona_fn)(friends)) }
                    } else {
                        unsafe { cstr_to_string((self.friends_name_fn)(friends, sid)) }
                    }
                } else {
                    String::new()
                };
                let ready =
                    parse_bool_meta(self.get_lobby_member_data(lobby_id, sid, MEMBER_KEY_READY));
                let has_game =
                    parse_bool_meta(self.get_lobby_member_data(lobby_id, sid, MEMBER_KEY_HAS_GAME));
                out.push(SteamLobbyMember {
                    steam_id64: sid.to_string(),
                    name: if name.is_empty() {
                        sid.to_string()
                    } else {
                        name
                    },
                    is_owner: sid == owner,
                    ready,
                    has_game,
                });
            }
            out
        }

        fn list_friends(&self) -> Vec<SteamFriendInfo> {
            let mut out = Vec::new();
            if !self.initialized {
                return out;
            }
            let friends = self.friends_iface();
            if friends.is_null() {
                return out;
            }
            let count =
                unsafe { (self.friends_count_fn)(friends, FRIEND_FLAG_IMMEDIATE) }.clamp(0, 512);
            for i in 0..count {
                let sid = unsafe { (self.friends_by_index_fn)(friends, i, FRIEND_FLAG_IMMEDIATE) };
                if sid == 0 {
                    continue;
                }
                let name = unsafe { cstr_to_string((self.friends_name_fn)(friends, sid)) };
                let pstate = unsafe { (self.friends_state_fn)(friends, sid) };
                let (label, online) = persona_state_label(pstate);
                out.push(SteamFriendInfo {
                    steam_id64: sid.to_string(),
                    name: if name.is_empty() {
                        sid.to_string()
                    } else {
                        name
                    },
                    persona_state: pstate,
                    state_label: label.to_string(),
                    online,
                });
            }
            out
        }

        fn invite_user_to_lobby(&mut self, lobby_id: u64, friend_steam_id64: u64) -> bool {
            if lobby_id == 0 || friend_steam_id64 == 0 || !self.initialized {
                return false;
            }
            let mm = self.mm_iface();
            if mm.is_null() {
                return false;
            }
            unsafe { (self.mm_invite_user_fn)(mm, lobby_id, friend_steam_id64) }
        }

        fn open_invite_dialog(&mut self, lobby_id: u64) -> bool {
            if lobby_id == 0 || !self.initialized {
                return false;
            }
            let Some(open_fn) = self.friends_open_invite_fn else {
                return false;
            };
            let friends = self.friends_iface();
            if friends.is_null() {
                return false;
            }
            unsafe { open_fn(friends, lobby_id) };
            true
        }

        fn drain_join_requests(&mut self) -> Vec<(u64, u64)> {
            std::mem::take(&mut self.pending_join_requests)
        }

        fn shutdown(&mut self) {
            if self.initialized {
                self.initialized = false;
                unsafe {
                    (self.shutdown_fn)();
                }
            }
        }
    }

    impl Drop for LiveSteamBackend {
        fn drop(&mut self) {
            self.shutdown();
            if !self.hmod.is_null() {
                unsafe {
                    FreeLibrary(self.hmod);
                }
                self.hmod = std::ptr::null_mut();
            }
        }
    }
}
