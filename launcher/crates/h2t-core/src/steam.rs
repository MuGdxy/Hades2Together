//! D132: Launcher-native Steamworks flat C API bridge (`steam_api64.dll`).
//!
//! Dynamically loads `<ship_dir>/steam_api64.dll` at runtime (never bundles or redistributes
//! Valve's DLL) so the launcher can create a real Steam Lobby, list online Steam friends, and
//! send direct `ISteamMatchmaking::InviteUserToLobby` invites *before* launching `Hades2.exe`.
//!
//! Design invariants:
//! - Strictly D040-compliant: NEVER calls `SetRichPresence`, achievements, timeline clips, or
//!   cloud saves.
//! - Zero-Steam / No-Hades degradation: if `steam_api64.dll` is absent, Steam is not running,
//!   or the platform is non-Windows, degrades cleanly without panicking or blocking the native
//!   `h2t://room?...` pre-game lobby.
//! - Deterministic offline testing: `SteamBackend` trait allows full unit testing of lobby
//!   creation, friend sorting, invite dispatch, and shutdown without touching live Steam.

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

/// `k_iCallback_LobbyCreated` (Steamworks SDK v1.62).
pub const CALLBACK_LOBBY_CREATED: i32 = 513;

/// `k_EResultOK`
pub const ERESULT_OK: i32 = 1;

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
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct SteamSessionSnapshot {
    pub available: bool,
    /// `"idle" | "creating" | "hosting" | "error" | "unavailable"`
    pub state: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub local_steam_id64: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub local_name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub lobby_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub steam_invite_uri: Option<String>,
    pub members: Vec<SteamLobbyMember>,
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

/// Abstract backend for Steamworks operations (real `steam_api64.dll` on Windows or mock in tests).
pub trait SteamBackend: Send {
    fn run_callbacks(&mut self);
    fn is_logged_on(&self) -> bool;
    fn local_steam_id64(&self) -> u64;
    fn local_persona_name(&self) -> String;
    fn create_lobby(&mut self, lobby_type: i32, max_members: i32) -> H2tResult<u64>;
    fn poll_create_lobby(&mut self, api_call: u64) -> LobbyCreatePoll;
    fn leave_lobby(&mut self, lobby_id: u64);
    fn set_lobby_data(&mut self, lobby_id: u64, key: &str, value: &str) -> bool;
    fn lobby_members(&self, lobby_id: u64) -> Vec<SteamLobbyMember>;
    fn list_friends(&self) -> Vec<SteamFriendInfo>;
    fn invite_user_to_lobby(&mut self, lobby_id: u64, friend_steam_id64: u64) -> bool;
    fn open_invite_dialog(&mut self, lobby_id: u64) -> bool;
    fn shutdown(&mut self);
}

/// High-level launcher Steam Lobby session owning a `SteamBackend`.
pub struct LauncherSteamSession {
    backend: Box<dyn SteamBackend>,
    state: String,
    local_steam_id64: u64,
    local_name: String,
    pending_create_call: Option<u64>,
    lobby_id: Option<u64>,
    pending_metadata: BTreeMap<String, String>,
    last_error: Option<String>,
    shut_down: bool,
}

impl std::fmt::Debug for LauncherSteamSession {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("LauncherSteamSession")
            .field("state", &self.state)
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
            local_steam_id64,
            local_name,
            pending_create_call: None,
            lobby_id: None,
            pending_metadata: BTreeMap::new(),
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

    pub fn set_metadata(&mut self, key: impl Into<String>, value: impl Into<String>) {
        let k = key.into();
        let v = value.into();
        if let Some(lid) = self.lobby_id {
            let _ = self.backend.set_lobby_data(lid, &k, &v);
        }
        self.pending_metadata.insert(k, v);
    }

    pub fn create_lobby(&mut self, max_members: u8, lobby_type_str: &str) -> H2tResult<()> {
        if self.lobby_id.is_some() || self.pending_create_call.is_some() {
            return Ok(());
        }
        let lt = parse_lobby_type(lobby_type_str);
        let cap = i32::from(max_members.clamp(1, 16));
        let call = self.backend.create_lobby(lt, cap)?;
        self.pending_create_call = Some(call);
        self.state = "creating".to_string();
        self.last_error = None;
        Ok(())
    }

    pub fn poll(&mut self) -> SteamSessionSnapshot {
        if self.shut_down {
            return SteamSessionSnapshot {
                available: false,
                state: "unavailable".to_string(),
                local_steam_id64: None,
                local_name: None,
                lobby_id: None,
                steam_invite_uri: None,
                members: Vec::new(),
                error: self.last_error.clone(),
            };
        }

        self.backend.run_callbacks();

        if let Some(call) = self.pending_create_call {
            match self.backend.poll_create_lobby(call) {
                LobbyCreatePoll::Pending => {}
                LobbyCreatePoll::Created(lid) => {
                    self.pending_create_call = None;
                    self.lobby_id = Some(lid);
                    self.state = "hosting".to_string();
                    self.last_error = None;
                    // Publish all queued metadata (h2t_room_uri, h2t_ver, h2t_host, etc.)
                    let host_str = self.local_steam_id64.to_string();
                    let _ = self.backend.set_lobby_data(lid, "h2t_host", &host_str);
                    let _ = self
                        .backend
                        .set_lobby_data(lid, "h2t_ver", crate::LAUNCHER_VERSION);
                    let meta_pairs: Vec<(String, String)> = self
                        .pending_metadata
                        .iter()
                        .map(|(k, v)| (k.clone(), v.clone()))
                        .collect();
                    for (k, v) in meta_pairs {
                        let _ = self.backend.set_lobby_data(lid, &k, &v);
                    }
                }
                LobbyCreatePoll::Failed(msg) => {
                    self.pending_create_call = None;
                    self.state = "error".to_string();
                    self.last_error = Some(msg);
                }
            }
        }

        let logged_on = self.backend.is_logged_on();
        let lobby_id_str = self.lobby_id.map(|id| id.to_string());
        let host_id_str = if self.local_steam_id64 != 0 {
            Some(self.local_steam_id64.to_string())
        } else {
            None
        };
        let steam_invite_uri = lobby_id_str.as_ref().map(|lid| match &host_id_str {
            Some(hid) => format!("steam://joinlobby/{HADES2_STEAM_APP_ID}/{lid}/{hid}"),
            None => format!("steam://joinlobby/{HADES2_STEAM_APP_ID}/{lid}"),
        });
        let members = match self.lobby_id {
            Some(lid) if logged_on => self.backend.lobby_members(lid),
            _ => Vec::new(),
        };

        SteamSessionSnapshot {
            available: logged_on,
            state: if logged_on {
                self.state.clone()
            } else {
                "unavailable".to_string()
            },
            local_steam_id64: host_id_str,
            local_name: if self.local_name.is_empty() {
                None
            } else {
                Some(self.local_name.clone())
            },
            lobby_id: lobby_id_str,
            steam_invite_uri,
            members,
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

    pub fn shutdown(&mut self) {
        if self.shut_down {
            return;
        }
        self.shut_down = true;
        if let Some(lid) = self.lobby_id.take() {
            self.backend.leave_lobby(lid);
        }
        self.pending_create_call = None;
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
    use std::ffi::{c_char, c_void, CStr, CString};
    use std::os::windows::ffi::OsStrExt;

    type HModule = *mut c_void;

    #[link(name = "kernel32")]
    extern "system" {
        fn LoadLibraryW(lp_lib_file_name: *const u16) -> HModule;
        fn FreeLibrary(h_lib_module: HModule) -> i32;
        fn GetProcAddress(h_module: HModule, lp_proc_name: *const c_char) -> *mut c_void;
    }

    #[repr(C)]
    struct LobbyCreatedRaw {
        m_e_result: i32,
        _pad: i32,
        m_ul_steam_id_lobby: u64,
    }

    // Verified against steam_api64.dll (SDK v1.62+): sizeof == 16, m_ulSteamIDLobby @ +8.
    const _: () = assert!(std::mem::size_of::<LobbyCreatedRaw>() == 16);

    type FnSteamInternalInit = unsafe extern "C" fn(*const c_char, *mut c_char) -> i32;
    type FnVoid = unsafe extern "C" fn();
    type FnGetHSteamUser = unsafe extern "C" fn() -> i32;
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
    type FnMmLeaveLobby = unsafe extern "C" fn(*mut c_void, u64);
    type FnMmSetLobbyData = unsafe extern "C" fn(*mut c_void, u64, *const c_char, *const c_char) -> bool;
    type FnMmGetLobbyOwner = unsafe extern "C" fn(*mut c_void, u64) -> u64;
    type FnMmGetNumMembers = unsafe extern "C" fn(*mut c_void, u64) -> i32;
    type FnMmGetMemberByIndex = unsafe extern "C" fn(*mut c_void, u64, i32) -> u64;
    type FnMmInviteUser = unsafe extern "C" fn(*mut c_void, u64, u64) -> bool;
    type FnUtilsIsCompleted = unsafe extern "C" fn(*mut c_void, u64, *mut bool) -> bool;
    type FnUtilsGetResult =
        unsafe extern "C" fn(*mut c_void, u64, *mut c_void, i32, i32, *mut bool) -> bool;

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
        run_callbacks_fn: FnVoid,
        get_hsteam_user_fn: FnGetHSteamUser,
        find_iface_fn: FnFindOrCreateUserIface,
        user_v023_fn: Option<FnGetIface>,
        friends_v018_fn: Option<FnGetIface>,
        mm_v009_fn: Option<FnGetIface>,
        utils_v011_fn: Option<FnGetIface>,
        user_logged_on_fn: FnUserLoggedOn,
        user_get_id_fn: FnUserGetSteamId,
        friends_persona_fn: FnFriendsGetPersonaName,
        friends_count_fn: FnFriendsGetCount,
        friends_by_index_fn: FnFriendsGetByIndex,
        friends_name_fn: FnFriendsGetFriendName,
        friends_state_fn: FnFriendsGetFriendState,
        friends_open_invite_fn: Option<FnFriendsOpenInvite>,
        mm_create_lobby_fn: FnMmCreateLobby,
        mm_leave_lobby_fn: FnMmLeaveLobby,
        mm_set_data_fn: FnMmSetLobbyData,
        mm_get_owner_fn: FnMmGetLobbyOwner,
        mm_num_members_fn: FnMmGetNumMembers,
        mm_member_by_index_fn: FnMmGetMemberByIndex,
        mm_invite_user_fn: FnMmInviteUser,
        utils_is_completed_fn: FnUtilsIsCompleted,
        utils_get_result_fn: FnUtilsGetResult,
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
            let run_callbacks_fn: FnVoid = load_sym(hmod, "SteamAPI_RunCallbacks")?;
            let get_hsteam_user_fn: FnGetHSteamUser = load_sym(hmod, "SteamAPI_GetHSteamUser")?;
            let find_iface_fn: FnFindOrCreateUserIface =
                load_sym(hmod, "SteamInternal_FindOrCreateUserInterface")?;
            let user_v023_fn = load_sym(hmod, "SteamAPI_SteamUser_v023").ok();
            let friends_v018_fn = load_sym(hmod, "SteamAPI_SteamFriends_v018").ok();
            let mm_v009_fn = load_sym(hmod, "SteamAPI_SteamMatchmaking_v009").ok();
            let utils_v011_fn = load_sym(hmod, "SteamAPI_SteamUtils_v011").ok();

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
            let mm_leave_lobby_fn: FnMmLeaveLobby =
                load_sym(hmod, "SteamAPI_ISteamMatchmaking_LeaveLobby")?;
            let mm_set_data_fn: FnMmSetLobbyData =
                load_sym(hmod, "SteamAPI_ISteamMatchmaking_SetLobbyData")?;
            let mm_get_owner_fn: FnMmGetLobbyOwner =
                load_sym(hmod, "SteamAPI_ISteamMatchmaking_GetLobbyOwner")?;
            let mm_num_members_fn: FnMmGetNumMembers =
                load_sym(hmod, "SteamAPI_ISteamMatchmaking_GetNumLobbyMembers")?;
            let mm_member_by_index_fn: FnMmGetMemberByIndex =
                load_sym(hmod, "SteamAPI_ISteamMatchmaking_GetLobbyMemberByIndex")?;
            let mm_invite_user_fn: FnMmInviteUser =
                load_sym(hmod, "SteamAPI_ISteamMatchmaking_InviteUserToLobby")?;

            let utils_is_completed_fn: FnUtilsIsCompleted =
                load_sym(hmod, "SteamAPI_ISteamUtils_IsAPICallCompleted")?;
            let utils_get_result_fn: FnUtilsGetResult =
                load_sym(hmod, "SteamAPI_ISteamUtils_GetAPICallResult")?;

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

            Ok(Self {
                hmod,
                shutdown_fn,
                run_callbacks_fn,
                get_hsteam_user_fn,
                find_iface_fn,
                user_v023_fn,
                friends_v018_fn,
                mm_v009_fn,
                utils_v011_fn,
                user_logged_on_fn,
                user_get_id_fn,
                friends_persona_fn,
                friends_count_fn,
                friends_by_index_fn,
                friends_name_fn,
                friends_state_fn,
                friends_open_invite_fn,
                mm_create_lobby_fn,
                mm_leave_lobby_fn,
                mm_set_data_fn,
                mm_get_owner_fn,
                mm_num_members_fn,
                mm_member_by_index_fn,
                mm_invite_user_fn,
                utils_is_completed_fn,
                utils_get_result_fn,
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

        fn utils_iface(&self) -> *mut c_void {
            self.iface(self.utils_v011_fn, b"SteamUtils011\0")
        }
    }

    impl SteamBackend for LiveSteamBackend {
        fn run_callbacks(&mut self) {
            if self.initialized {
                unsafe { (self.run_callbacks_fn)() };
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
            let utils = self.utils_iface();
            if utils.is_null() {
                return LobbyCreatePoll::Failed("ISteamUtils unavailable".to_string());
            }
            let mut failed = false;
            let done = unsafe { (self.utils_is_completed_fn)(utils, api_call, &mut failed) };
            if !done {
                return LobbyCreatePoll::Pending;
            }
            if failed {
                return LobbyCreatePoll::Failed("Steam CreateLobby IO failure".to_string());
            }
            let mut raw = LobbyCreatedRaw {
                m_e_result: 0,
                _pad: 0,
                m_ul_steam_id_lobby: 0,
            };
            let mut result_failed = false;
            let got = unsafe {
                (self.utils_get_result_fn)(
                    utils,
                    api_call,
                    (&mut raw as *mut LobbyCreatedRaw).cast::<c_void>(),
                    std::mem::size_of::<LobbyCreatedRaw>() as i32,
                    CALLBACK_LOBBY_CREATED,
                    &mut result_failed,
                )
            };
            if !got || result_failed {
                return LobbyCreatePoll::Failed("GetAPICallResult failed for CreateLobby".to_string());
            }
            if raw.m_e_result != ERESULT_OK || raw.m_ul_steam_id_lobby == 0 {
                return LobbyCreatePoll::Failed(format!(
                    "Steam CreateLobby rejected (EResult={})",
                    raw.m_e_result
                ));
            }
            LobbyCreatePoll::Created(raw.m_ul_steam_id_lobby)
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
                out.push(SteamLobbyMember {
                    steam_id64: sid.to_string(),
                    name: if name.is_empty() {
                        sid.to_string()
                    } else {
                        name
                    },
                    is_owner: sid == owner,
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
            let count = unsafe { (self.friends_count_fn)(friends, FRIEND_FLAG_IMMEDIATE) }.clamp(0, 512);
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
