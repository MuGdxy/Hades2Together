#pragma once

// Runtime-bound Steamworks SDK v1.62+ Flat C ABI definitions for Hades II
// (Steam v1.143476, steam_api64.dll SHA-256 E6D9BAFB9A41E42F...).
//
// Design invariants:
// 1. Pure dynamic lookup via GetModuleHandleA("steam_api64.dll") + GetProcAddress.
//    Never calls LoadLibrary, SteamAPI_Init*, SteamAPI_Shutdown, or ManualDispatch.
// 2. Never binds or invokes D040-forbidden platform APIs (SetRichPresence,
//    ISteamUserStats / achievements, ISteamTimeline / ClipEvent, cloud saves).
// 3. All struct sizes and critical field offsets are verified by static_assert
//    against the actual x64 thunks in Hades II's Ship/steam_api64.dll.

#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>

#include <cstddef>
#include <cstdint>
#include <cstring>

namespace h2t_steam::abi {

using SteamAPICall_t = std::uint64_t;
using HSteamPipe = std::int32_t;
using HSteamUser = std::int32_t;
using HSteamNetConnection = std::uint32_t;
using HSteamListenSocket = std::uint32_t;
using SteamNetworkingPOPID = std::uint32_t;
using SteamNetworkingMicroseconds = std::int64_t;

inline constexpr SteamAPICall_t k_uAPICallInvalid = 0;
inline constexpr HSteamNetConnection k_HSteamNetConnection_Invalid = 0;
inline constexpr HSteamListenSocket k_HSteamListenSocket_Invalid = 0;

// Exact interface versions verified from Hades2.exe and steam_api64.dll strings.
inline constexpr const char* kInterfaceUser = "SteamUser023";
inline constexpr const char* kInterfaceFriends = "SteamFriends018";
inline constexpr const char* kInterfaceMatchmaking = "SteamMatchMaking009";
inline constexpr const char* kInterfaceUtils = "SteamUtils011";
inline constexpr const char* kInterfaceNetworkingSockets = "SteamNetworkingSockets013";
inline constexpr const char* kInterfaceNetworkingUtils = "SteamNetworkingUtils004";

// EResult values used by Lobby and NetworkingSockets.
inline constexpr std::int32_t k_EResultOK = 1;
inline constexpr std::int32_t k_EResultFail = 2;
inline constexpr std::int32_t k_EResultInvalidParam = 8;
inline constexpr std::int32_t k_EResultInvalidState = 11;
inline constexpr std::int32_t k_EResultLimitExceeded = 25;
inline constexpr std::int32_t k_EResultIgnored = 29;

// ELobbyType (ISteamMatchmaking::CreateLobby).
enum ELobbyType : std::int32_t {
    k_ELobbyTypePrivate = 0,
    k_ELobbyTypeFriendsOnly = 1,
    k_ELobbyTypePublic = 2,
    k_ELobbyTypeInvisible = 3,
    k_ELobbyTypePrivateUnique = 4,
};

// EChatRoomEnterResponse (LobbyEnter_t::m_EChatRoomEnterResponse).
inline constexpr std::uint32_t k_EChatRoomEnterResponseSuccess = 1;

// Send flags (ISteamNetworkingSockets::SendMessageToConnection / SendMessages).
inline constexpr std::int32_t k_nSteamNetworkingSend_Unreliable = 0;
inline constexpr std::int32_t k_nSteamNetworkingSend_NoNagle = 1;
inline constexpr std::int32_t k_nSteamNetworkingSend_NoDelay = 4;
inline constexpr std::int32_t k_nSteamNetworkingSend_UnreliableNoDelay =
    k_nSteamNetworkingSend_Unreliable | k_nSteamNetworkingSend_NoDelay | k_nSteamNetworkingSend_NoNagle;
inline constexpr std::int32_t k_nSteamNetworkingSend_Reliable = 8;
inline constexpr std::int32_t k_nSteamNetworkingSend_ReliableNoNagle =
    k_nSteamNetworkingSend_Reliable | k_nSteamNetworkingSend_NoNagle;

// D137 §3.4 canonical 3-Lane schedule:
//   Lane 0: Reliable-Ordered control/combat events (prio = 0, weight = 1)
//   Lane 1: Unreliable-NoDelay-Latest snapshots    (prio = 1, weight = 4)
//   Lane 2: Reliable Bulk Paced hubStream/chunks   (prio = 1, weight = 1)
inline constexpr int kD137LaneCount = 3;
inline constexpr std::uint16_t kD137LaneEvent = 0;
inline constexpr std::uint16_t kD137LaneSnapshot = 1;
inline constexpr std::uint16_t kD137LaneBulk = 2;
inline constexpr int kD137LanePriorities[kD137LaneCount] = { 0, 1, 1 };
inline constexpr std::uint16_t kD137LaneWeights[kD137LaneCount] = { 1, 4, 1 };
inline constexpr std::int32_t kD137SteamBulkPendingLimit = 16384;

// ESteamNetworkingConnectionState.
enum ESteamNetworkingConnectionState : std::int32_t {
    k_ESteamNetworkingConnectionState_None = 0,
    k_ESteamNetworkingConnectionState_Connecting = 1,
    k_ESteamNetworkingConnectionState_FindingRoute = 2,
    k_ESteamNetworkingConnectionState_Connected = 3,
    k_ESteamNetworkingConnectionState_ClosedByPeer = 4,
    k_ESteamNetworkingConnectionState_ProblemDetectedLocally = 5,
    k_ESteamNetworkingConnectionState_FinWait = -1,
    k_ESteamNetworkingConnectionState_Linger = -2,
    k_ESteamNetworkingConnectionState_Dead = -3,
};

// ESteamNetworkingAvailability (Relay status).
enum ESteamNetworkingAvailability : std::int32_t {
    k_ESteamNetworkingAvailability_CannotTry = -102,
    k_ESteamNetworkingAvailability_Failed = -101,
    k_ESteamNetworkingAvailability_Previously = -100,
    k_ESteamNetworkingAvailability_Retrying = -10,
    k_ESteamNetworkingAvailability_NeverTried = 1,
    k_ESteamNetworkingAvailability_Waiting = 2,
    k_ESteamNetworkingAvailability_Attempting = 3,
    k_ESteamNetworkingAvailability_Current = 100,
    k_ESteamNetworkingAvailability_Unknown = 0,
};

// Callback IDs (Steamworks SDK v1.62).
inline constexpr std::int32_t k_iSteamFriendsCallbacks = 300;
inline constexpr std::int32_t k_iSteamMatchmakingCallbacks = 500;
inline constexpr std::int32_t k_iSteamNetworkingSocketsCallbacks = 1220;
inline constexpr std::int32_t k_iSteamNetworkingUtilsCallbacks = 1280;

inline constexpr std::int32_t k_iCallback_GameLobbyJoinRequested = k_iSteamFriendsCallbacks + 33; // 333
inline constexpr std::int32_t k_iCallback_LobbyEnter = k_iSteamMatchmakingCallbacks + 4;          // 504
inline constexpr std::int32_t k_iCallback_LobbyDataUpdate = k_iSteamMatchmakingCallbacks + 5;     // 505
inline constexpr std::int32_t k_iCallback_LobbyChatUpdate = k_iSteamMatchmakingCallbacks + 6;     // 506
inline constexpr std::int32_t k_iCallback_LobbyCreated = k_iSteamMatchmakingCallbacks + 13;       // 513
inline constexpr std::int32_t k_iCallback_SteamNetConnectionStatusChanged =
    k_iSteamNetworkingSocketsCallbacks + 1; // 1221
inline constexpr std::int32_t k_iCallback_SteamRelayNetworkStatus =
    k_iSteamNetworkingUtilsCallbacks + 1;   // 1281

// ESteamNetworkingIdentityType.
inline constexpr std::int32_t k_ESteamNetworkingIdentityType_Invalid = 0;
inline constexpr std::int32_t k_ESteamNetworkingIdentityType_SteamID = 16;

// Packed networking identity & address (1-byte packed per steamnetworkingtypes.h).
#pragma pack(push, 1)
struct SteamNetworkingIdentity {
    std::int32_t m_eType;
    std::int32_t m_cbSize;
    union {
        std::uint64_t m_steamID64;
        std::uint8_t m_raw[128];
    };
};

struct SteamNetworkingIPAddr {
    std::uint8_t m_ipv6[16];
    std::uint16_t m_port;
};
#pragma pack(pop)

static_assert(sizeof(SteamNetworkingIdentity) == 136, "SteamNetworkingIdentity must be 136 bytes");
static_assert(offsetof(SteamNetworkingIdentity, m_eType) == 0);
static_assert(offsetof(SteamNetworkingIdentity, m_cbSize) == 4);
static_assert(offsetof(SteamNetworkingIdentity, m_steamID64) == 8);
static_assert(sizeof(SteamNetworkingIPAddr) == 18, "SteamNetworkingIPAddr must be 18 bytes");

// Windows x64 callback/API structs use 8-byte packing (VALVE_CALLBACK_PACK_LARGE).
#pragma pack(push, 8)

struct SteamNetworkingMessage_t {
    void* m_pData;
    std::int32_t m_cbSize;
    HSteamNetConnection m_conn;
    SteamNetworkingIdentity m_identityPeer;
    std::int64_t m_nConnUserData;
    SteamNetworkingMicroseconds m_usecTimeReceived;
    std::int64_t m_nMessageNumber;
    void (*m_pfnFreeData)(SteamNetworkingMessage_t* pMsg);
    void (*m_pfnRelease)(SteamNetworkingMessage_t* pMsg);
    std::int32_t m_nChannel;
    std::int32_t m_nFlags;
    std::int64_t m_nUserData;
    std::uint16_t m_idxLane;
    std::uint16_t m_pad1;
    std::uint32_t m_pad2;
};

struct SteamNetConnectionInfo_t {
    SteamNetworkingIdentity m_identityRemote;
    std::int64_t m_nUserData;
    HSteamListenSocket m_hListenSocket;
    SteamNetworkingIPAddr m_addrRemote;
    std::uint16_t m__pad1;
    SteamNetworkingPOPID m_idPOPRemote;
    SteamNetworkingPOPID m_idPOPRelay;
    ESteamNetworkingConnectionState m_eState;
    std::int32_t m_eEndReason;
    char m_szEndDebug[128];
    char m_szConnectionDescription[128];
    std::int32_t m_nFlags;
    std::uint32_t reserved[63];
};

struct SteamNetConnectionStatusChangedCallback_t {
    HSteamNetConnection m_hConn;
    SteamNetConnectionInfo_t m_info;
    ESteamNetworkingConnectionState m_eOldState;
};

struct SteamNetConnectionRealTimeStatus_t {
    ESteamNetworkingConnectionState m_eState;
    std::int32_t m_nPing;
    float m_flConnectionQualityLocal;
    float m_flConnectionQualityRemote;
    float m_flOutPacketsPerSec;
    float m_flOutBytesPerSec;
    float m_flInPacketsPerSec;
    float m_flInBytesPerSec;
    std::int32_t m_nSendRateBytesPerSecond;
    std::int32_t m_cbPendingUnreliable;
    std::int32_t m_cbPendingReliable;
    std::int32_t m_cbSentUnackedReliable;
    SteamNetworkingMicroseconds m_usecQueueTime;
    std::uint32_t reserved[16];
};

struct SteamRelayNetworkStatus_t {
    ESteamNetworkingAvailability m_eAvail;
    std::int32_t m_bPingMeasurementInProgress;
    ESteamNetworkingAvailability m_eAvailNetworkConfig;
    ESteamNetworkingAvailability m_eAvailAnyRelay;
    char m_debugMsg[256];
};

struct GameLobbyJoinRequested_t {
    std::uint64_t m_steamIDLobby;
    std::uint64_t m_steamIDFriend;
};

struct LobbyCreated_t {
    std::int32_t m_eResult;
    std::uint64_t m_ulSteamIDLobby;
};

struct LobbyEnter_t {
    std::uint64_t m_ulSteamIDLobby;
    std::uint32_t m_rgfChatPermissions;
    bool m_bLocked;
    std::uint32_t m_EChatRoomEnterResponse;
};

struct LobbyDataUpdate_t {
    std::uint64_t m_ulSteamIDLobby;
    std::uint64_t m_ulSteamIDMember;
    std::uint8_t m_bSuccess;
};

struct LobbyChatUpdate_t {
    std::uint64_t m_ulSteamIDLobby;
    std::uint64_t m_ulSteamIDUserChanged;
    std::uint64_t m_ulSteamIDMakingChange;
    std::uint32_t m_rgfChatMemberStateChange;
};

// Standard MSVC Steamworks CCallbackBase layout.
// Keeping the exact two overloaded virtual Run() declarations causes MSVC x64
// to emit the identical vtable layout expected by steam_api64.dll.
class CCallbackBase {
public:
    CCallbackBase() : m_nCallbackFlags(0), m_iCallback(0) {}
    virtual void Run(void* pvParam) = 0;
    virtual void Run(void* pvParam, bool bIOFailure, SteamAPICall_t hSteamAPICall) = 0;
    int GetICallback() const { return m_iCallback; }
    virtual int GetCallbackSizeBytes() = 0;

protected:
    enum : std::uint8_t {
        k_ECallbackFlagsRegistered = 0x01,
        k_ECallbackFlagsGameServer = 0x02,
    };
    std::uint8_t m_nCallbackFlags;
    std::int32_t m_iCallback;
};

#pragma pack(pop)

// Layout proofs matching steam_api64.dll machine code (docs/research/steam-invite.md §1.3).
static_assert(offsetof(SteamNetworkingMessage_t, m_pData) == 0x00);
static_assert(offsetof(SteamNetworkingMessage_t, m_cbSize) == 0x08);
static_assert(offsetof(SteamNetworkingMessage_t, m_conn) == 0x0C);
static_assert(offsetof(SteamNetworkingMessage_t, m_identityPeer) == 0x10);
static_assert(offsetof(SteamNetworkingMessage_t, m_pfnRelease) == 0xB8,
              "SteamAPI_SteamNetworkingMessage_t_Release jumps to [rcx+0xB8]");
static_assert(offsetof(SteamNetworkingMessage_t, m_nFlags) == 0xC4);
static_assert(offsetof(SteamNetworkingMessage_t, m_idxLane) == 0xD0);
static_assert(sizeof(SteamNetworkingMessage_t) == 216);
static_assert(sizeof(SteamNetConnectionInfo_t) == 696);
static_assert(offsetof(SteamNetConnectionInfo_t, m_hListenSocket) == 0x90);
static_assert(offsetof(SteamNetConnectionInfo_t, m_idPOPRelay) == 0xAC);
static_assert(offsetof(SteamNetConnectionInfo_t, m_eState) == 0xB0);
static_assert(sizeof(SteamNetConnectionStatusChangedCallback_t) == 712);
static_assert(offsetof(SteamNetConnectionStatusChangedCallback_t, m_info) == 0x08);
static_assert(offsetof(SteamNetConnectionStatusChangedCallback_t, m_eOldState) == 0x2C0);
static_assert(sizeof(SteamNetConnectionRealTimeStatus_t) == 120);
static_assert(offsetof(SteamNetConnectionRealTimeStatus_t, m_nPing) == 0x04);
static_assert(sizeof(SteamRelayNetworkStatus_t) == 272);
static_assert(sizeof(GameLobbyJoinRequested_t) == 16);
static_assert(sizeof(LobbyCreated_t) == 16);
static_assert(sizeof(LobbyEnter_t) == 24);
static_assert(sizeof(LobbyDataUpdate_t) == 24);
static_assert(sizeof(LobbyChatUpdate_t) == 32);
static_assert(sizeof(CCallbackBase) == 16);

using FnSteamNetConnectionStatusChanged = void (*)(SteamNetConnectionStatusChangedCallback_t*);
using FnSteamRelayNetworkStatusChanged = void (*)(SteamRelayNetworkStatus_t*);

// Dynamic flat C API dispatch table (loaded via GetModuleHandleA + GetProcAddress,
// or injected by C++ unit tests).
struct ApiTable {
    // Core / interface accessors
    HSteamUser (*get_hsteam_user)() = nullptr;
    void* (*find_or_create_user_interface)(HSteamUser, const char*) = nullptr;
    void* (*steam_user_v023)() = nullptr;
    void* (*steam_friends_v018)() = nullptr;
    void* (*steam_matchmaking_v009)() = nullptr;
    void* (*steam_utils_v011)() = nullptr;
    void* (*steam_networking_sockets_v013)() = nullptr;
    void* (*steam_networking_utils_v004)() = nullptr;

    // Callbacks (standard dispatch only; never ManualDispatch)
    void (*register_callback)(CCallbackBase* pCallback, int iCallback) = nullptr;
    void (*unregister_callback)(CCallbackBase* pCallback) = nullptr;

    // ISteamUser (read-only login state & SteamID64)
    bool (*user_logged_on)(void* self) = nullptr;
    std::uint64_t (*user_get_steam_id)(void* self) = nullptr;

    // ISteamFriends (read-only persona names & native invite overlay dialog ONLY)
    const char* (*friends_get_persona_name)(void* self) = nullptr;
    const char* (*friends_get_friend_persona_name)(void* self, std::uint64_t steamIDFriend) = nullptr;
    void (*friends_open_invite_dialog)(void* self, std::uint64_t steamIDLobby) = nullptr;

    // ISteamMatchmaking (Lobby)
    SteamAPICall_t (*mm_create_lobby)(void* self, ELobbyType eLobbyType, int cMaxMembers) = nullptr;
    SteamAPICall_t (*mm_join_lobby)(void* self, std::uint64_t steamIDLobby) = nullptr;
    void (*mm_leave_lobby)(void* self, std::uint64_t steamIDLobby) = nullptr;
    bool (*mm_set_lobby_data)(void* self, std::uint64_t steamIDLobby, const char* pchKey, const char* pchValue) = nullptr;
    const char* (*mm_get_lobby_data)(void* self, std::uint64_t steamIDLobby, const char* pchKey) = nullptr;
    std::uint64_t (*mm_get_lobby_owner)(void* self, std::uint64_t steamIDLobby) = nullptr;
    int (*mm_get_num_lobby_members)(void* self, std::uint64_t steamIDLobby) = nullptr;
    std::uint64_t (*mm_get_lobby_member_by_index)(void* self, std::uint64_t steamIDLobby, int iMember) = nullptr;

    // ISteamUtils (APICall completion polling & AppID)
    bool (*utils_is_api_call_completed)(void* self, SteamAPICall_t hSteamAPICall, bool* pbFailed) = nullptr;
    bool (*utils_get_api_call_result)(void* self, SteamAPICall_t hSteamAPICall, void* pCallback, int cubCallback,
                                      int iCallbackExpected, bool* pbFailed) = nullptr;
    std::uint32_t (*utils_get_app_id)(void* self) = nullptr;

    // ISteamNetworkingSockets (SDR P2P reliable transport)
    HSteamListenSocket (*net_create_listen_socket_p2p)(void* self, int nLocalVirtualPort, int nOptions, const void* pOptions) = nullptr;
    bool (*net_close_listen_socket)(void* self, HSteamListenSocket hSocket) = nullptr;
    HSteamNetConnection (*net_connect_p2p)(void* self, const SteamNetworkingIdentity* identityRemote, int nRemoteVirtualPort,
                                           int nOptions, const void* pOptions) = nullptr;
    std::int32_t (*net_accept_connection)(void* self, HSteamNetConnection hConn) = nullptr;
    bool (*net_close_connection)(void* self, HSteamNetConnection hPeer, int nReason, const char* pszDebug, bool bEnableLinger) = nullptr;
    std::int32_t (*net_send_message)(void* self, HSteamNetConnection hConn, const void* pData, std::uint32_t cbData,
                                     int nSendFlags, std::int64_t* pOutMessageNumber) = nullptr;
    void (*net_send_messages)(void* self, int nMessages, SteamNetworkingMessage_t* const* pMessages,
                              std::int64_t* pOutMessageNumberOrResult) = nullptr;
    std::int32_t (*net_configure_connection_lanes)(void* self, HSteamNetConnection hConn, int nNumLanes,
                                                   const int* pLanePriorities, const std::uint16_t* pLaneWeights) = nullptr;
    std::int32_t (*net_flush_messages)(void* self, HSteamNetConnection hConn) = nullptr;
    int (*net_receive_messages)(void* self, HSteamNetConnection hConn, SteamNetworkingMessage_t** ppOutMessages, int nMaxMessages) = nullptr;
    bool (*net_get_connection_info)(void* self, HSteamNetConnection hConn, SteamNetConnectionInfo_t* pInfo) = nullptr;
    std::int32_t (*net_get_connection_rt_status)(void* self, HSteamNetConnection hConn, SteamNetConnectionRealTimeStatus_t* pStatus,
                                                 int nLanes, void* pLanes) = nullptr;
    void (*net_run_callbacks)(void* self) = nullptr;

    // ISteamNetworkingUtils (SDR relay, message allocation & callbacks)
    void (*net_utils_init_relay)(void* self) = nullptr;
    ESteamNetworkingAvailability (*net_utils_get_relay_status)(void* self, SteamRelayNetworkStatus_t* pDetails) = nullptr;
    SteamNetworkingMessage_t* (*net_utils_allocate_message)(void* self, int cbAllocateBuffer) = nullptr;
    bool (*net_utils_set_cb_conn_status)(void* self, FnSteamNetConnectionStatusChanged fn) = nullptr;
    bool (*net_utils_set_cb_relay_status)(void* self, FnSteamRelayNetworkStatusChanged fn) = nullptr;

    // Helpers
    void (*identity_clear)(SteamNetworkingIdentity* self) = nullptr;
    void (*identity_set_steam_id64)(SteamNetworkingIdentity* self, std::uint64_t steamID) = nullptr;
    std::uint64_t (*identity_get_steam_id64)(const SteamNetworkingIdentity* self) = nullptr;
    void (*message_release)(SteamNetworkingMessage_t* self) = nullptr;

    bool has_minimum_core() const {
        return user_logged_on && user_get_steam_id && (steam_user_v023 || (get_hsteam_user && find_or_create_user_interface));
    }

    void* user_iface() const {
        if (steam_user_v023) {
            if (void* p = steam_user_v023()) return p;
        }
        if (get_hsteam_user && find_or_create_user_interface) {
            return find_or_create_user_interface(get_hsteam_user(), kInterfaceUser);
        }
        return nullptr;
    }

    void* friends_iface() const {
        if (steam_friends_v018) {
            if (void* p = steam_friends_v018()) return p;
        }
        if (get_hsteam_user && find_or_create_user_interface) {
            return find_or_create_user_interface(get_hsteam_user(), kInterfaceFriends);
        }
        return nullptr;
    }

    void* matchmaking_iface() const {
        if (steam_matchmaking_v009) {
            if (void* p = steam_matchmaking_v009()) return p;
        }
        if (get_hsteam_user && find_or_create_user_interface) {
            return find_or_create_user_interface(get_hsteam_user(), kInterfaceMatchmaking);
        }
        return nullptr;
    }

    void* utils_iface() const {
        if (steam_utils_v011) {
            if (void* p = steam_utils_v011()) return p;
        }
        if (get_hsteam_user && find_or_create_user_interface) {
            return find_or_create_user_interface(get_hsteam_user(), kInterfaceUtils);
        }
        return nullptr;
    }

    void* sockets_iface() const {
        if (steam_networking_sockets_v013) {
            if (void* p = steam_networking_sockets_v013()) return p;
        }
        if (get_hsteam_user && find_or_create_user_interface) {
            return find_or_create_user_interface(get_hsteam_user(), kInterfaceNetworkingSockets);
        }
        return nullptr;
    }

    void* net_utils_iface() const {
        if (steam_networking_utils_v004) {
            if (void* p = steam_networking_utils_v004()) return p;
        }
        if (get_hsteam_user && find_or_create_user_interface) {
            return find_or_create_user_interface(get_hsteam_user(), kInterfaceNetworkingUtils);
        }
        return nullptr;
    }
};

template <typename Fn>
inline void load_proc(HMODULE mod, const char* name, Fn& out) {
    out = reinterpret_cast<Fn>(GetProcAddress(mod, name));
}

// Passively resolves exports from an ALREADY-LOADED steam_api64.dll.
// Returns false if steam_api64.dll is not loaded in the current process.
inline bool resolve_loaded_steam_api(ApiTable& out) {
    out = {};
    HMODULE mod = GetModuleHandleA("steam_api64.dll");
    if (!mod) return false;

    load_proc(mod, "SteamAPI_GetHSteamUser", out.get_hsteam_user);
    load_proc(mod, "SteamInternal_FindOrCreateUserInterface", out.find_or_create_user_interface);
    load_proc(mod, "SteamAPI_SteamUser_v023", out.steam_user_v023);
    load_proc(mod, "SteamAPI_SteamFriends_v018", out.steam_friends_v018);
    load_proc(mod, "SteamAPI_SteamMatchmaking_v009", out.steam_matchmaking_v009);
    load_proc(mod, "SteamAPI_SteamUtils_v011", out.steam_utils_v011);
    load_proc(mod, "SteamAPI_SteamNetworkingSockets_SteamAPI_v013", out.steam_networking_sockets_v013);
    load_proc(mod, "SteamAPI_SteamNetworkingUtils_SteamAPI_v004", out.steam_networking_utils_v004);

    load_proc(mod, "SteamAPI_RegisterCallback", out.register_callback);
    load_proc(mod, "SteamAPI_UnregisterCallback", out.unregister_callback);

    load_proc(mod, "SteamAPI_ISteamUser_BLoggedOn", out.user_logged_on);
    load_proc(mod, "SteamAPI_ISteamUser_GetSteamID", out.user_get_steam_id);

    load_proc(mod, "SteamAPI_ISteamFriends_GetPersonaName", out.friends_get_persona_name);
    load_proc(mod, "SteamAPI_ISteamFriends_GetFriendPersonaName", out.friends_get_friend_persona_name);
    load_proc(mod, "SteamAPI_ISteamFriends_ActivateGameOverlayInviteDialog", out.friends_open_invite_dialog);

    load_proc(mod, "SteamAPI_ISteamMatchmaking_CreateLobby", out.mm_create_lobby);
    load_proc(mod, "SteamAPI_ISteamMatchmaking_JoinLobby", out.mm_join_lobby);
    load_proc(mod, "SteamAPI_ISteamMatchmaking_LeaveLobby", out.mm_leave_lobby);
    load_proc(mod, "SteamAPI_ISteamMatchmaking_SetLobbyData", out.mm_set_lobby_data);
    load_proc(mod, "SteamAPI_ISteamMatchmaking_GetLobbyData", out.mm_get_lobby_data);
    load_proc(mod, "SteamAPI_ISteamMatchmaking_GetLobbyOwner", out.mm_get_lobby_owner);
    load_proc(mod, "SteamAPI_ISteamMatchmaking_GetNumLobbyMembers", out.mm_get_num_lobby_members);
    load_proc(mod, "SteamAPI_ISteamMatchmaking_GetLobbyMemberByIndex", out.mm_get_lobby_member_by_index);

    load_proc(mod, "SteamAPI_ISteamUtils_IsAPICallCompleted", out.utils_is_api_call_completed);
    load_proc(mod, "SteamAPI_ISteamUtils_GetAPICallResult", out.utils_get_api_call_result);
    load_proc(mod, "SteamAPI_ISteamUtils_GetAppID", out.utils_get_app_id);

    load_proc(mod, "SteamAPI_ISteamNetworkingSockets_CreateListenSocketP2P", out.net_create_listen_socket_p2p);
    load_proc(mod, "SteamAPI_ISteamNetworkingSockets_CloseListenSocket", out.net_close_listen_socket);
    load_proc(mod, "SteamAPI_ISteamNetworkingSockets_ConnectP2P", out.net_connect_p2p);
    load_proc(mod, "SteamAPI_ISteamNetworkingSockets_AcceptConnection", out.net_accept_connection);
    load_proc(mod, "SteamAPI_ISteamNetworkingSockets_CloseConnection", out.net_close_connection);
    load_proc(mod, "SteamAPI_ISteamNetworkingSockets_SendMessageToConnection", out.net_send_message);
    load_proc(mod, "SteamAPI_ISteamNetworkingSockets_SendMessages", out.net_send_messages);
    load_proc(mod, "SteamAPI_ISteamNetworkingSockets_ConfigureConnectionLanes", out.net_configure_connection_lanes);
    load_proc(mod, "SteamAPI_ISteamNetworkingSockets_FlushMessagesOnConnection", out.net_flush_messages);
    load_proc(mod, "SteamAPI_ISteamNetworkingSockets_ReceiveMessagesOnConnection", out.net_receive_messages);
    load_proc(mod, "SteamAPI_ISteamNetworkingSockets_GetConnectionInfo", out.net_get_connection_info);
    load_proc(mod, "SteamAPI_ISteamNetworkingSockets_GetConnectionRealTimeStatus", out.net_get_connection_rt_status);
    load_proc(mod, "SteamAPI_ISteamNetworkingSockets_RunCallbacks", out.net_run_callbacks);

    load_proc(mod, "SteamAPI_ISteamNetworkingUtils_InitRelayNetworkAccess", out.net_utils_init_relay);
    load_proc(mod, "SteamAPI_ISteamNetworkingUtils_GetRelayNetworkStatus", out.net_utils_get_relay_status);
    load_proc(mod, "SteamAPI_ISteamNetworkingUtils_AllocateMessage", out.net_utils_allocate_message);
    load_proc(mod, "SteamAPI_ISteamNetworkingUtils_SetGlobalCallback_SteamNetConnectionStatusChanged",
              out.net_utils_set_cb_conn_status);
    load_proc(mod, "SteamAPI_ISteamNetworkingUtils_SetGlobalCallback_SteamRelayNetworkStatusChanged",
              out.net_utils_set_cb_relay_status);

    load_proc(mod, "SteamAPI_SteamNetworkingIdentity_Clear", out.identity_clear);
    load_proc(mod, "SteamAPI_SteamNetworkingIdentity_SetSteamID64", out.identity_set_steam_id64);
    load_proc(mod, "SteamAPI_SteamNetworkingIdentity_GetSteamID64", out.identity_get_steam_id64);
    load_proc(mod, "SteamAPI_SteamNetworkingMessage_t_Release", out.message_release);

    return out.has_minimum_core();
}

} // namespace h2t_steam::abi
