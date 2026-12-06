#pragma once

#include "steam_abi.hpp"

#include <algorithm>
#include <atomic>
#include <cctype>
#include <cstdint>
#include <cstring>
#include <deque>
#include <limits>
#include <mutex>
#include <string>
#include <string_view>
#include <unordered_map>
#include <utility>
#include <vector>

namespace h2t_steam {

inline constexpr std::size_t kMaxQueuedEvents = 256;
inline constexpr int kMaxRecvBatch = 64;

inline std::uint64_t parse_u64(std::string_view text) {
    while (!text.empty() && std::isspace(static_cast<unsigned char>(text.front()))) text.remove_prefix(1);
    while (!text.empty() && std::isspace(static_cast<unsigned char>(text.back()))) text.remove_suffix(1);
    if (text.empty()) return 0;
    std::uint64_t value = 0;
    for (char c : text) {
        if (c < '0' || c > '9') return 0;
        const std::uint64_t digit = static_cast<std::uint64_t>(c - '0');
        if (value > (std::numeric_limits<std::uint64_t>::max() - digit) / 10u) return 0;
        value = value * 10u + digit;
    }
    return value;
}

inline std::string to_u64_string(std::uint64_t value) {
    return value == 0 ? std::string() : std::to_string(value);
}

inline std::string pop_id_to_string(abi::SteamNetworkingPOPID pop) {
    if (pop == 0) return {};
    char buf[5]{};
    int len = 0;
    for (int shift = 24; shift >= 0; shift -= 8) {
        const char ch = static_cast<char>((pop >> shift) & 0xFFu);
        if (ch != '\0') buf[len++] = ch;
    }
    buf[len] = '\0';
    return std::string(buf, static_cast<std::size_t>(len));
}

inline const char* availability_name(abi::ESteamNetworkingAvailability avail) {
    switch (avail) {
    case abi::k_ESteamNetworkingAvailability_CannotTry: return "cannot_try";
    case abi::k_ESteamNetworkingAvailability_Failed: return "failed";
    case abi::k_ESteamNetworkingAvailability_Previously: return "previously";
    case abi::k_ESteamNetworkingAvailability_Retrying: return "retrying";
    case abi::k_ESteamNetworkingAvailability_NeverTried: return "never_tried";
    case abi::k_ESteamNetworkingAvailability_Waiting: return "waiting";
    case abi::k_ESteamNetworkingAvailability_Attempting: return "attempting";
    case abi::k_ESteamNetworkingAvailability_Current: return "current";
    default: return "unknown";
    }
}

inline const char* connection_state_name(abi::ESteamNetworkingConnectionState state) {
    switch (state) {
    case abi::k_ESteamNetworkingConnectionState_None: return "none";
    case abi::k_ESteamNetworkingConnectionState_Connecting: return "connecting";
    case abi::k_ESteamNetworkingConnectionState_FindingRoute: return "finding_route";
    case abi::k_ESteamNetworkingConnectionState_Connected: return "connected";
    case abi::k_ESteamNetworkingConnectionState_ClosedByPeer: return "closed_by_peer";
    case abi::k_ESteamNetworkingConnectionState_ProblemDetectedLocally: return "problem_detected_locally";
    case abi::k_ESteamNetworkingConnectionState_FinWait: return "fin_wait";
    case abi::k_ESteamNetworkingConnectionState_Linger: return "linger";
    case abi::k_ESteamNetworkingConnectionState_Dead: return "dead";
    default: return "unknown";
    }
}

inline abi::ELobbyType parse_lobby_type(std::string_view text) {
    if (text == "private") return abi::k_ELobbyTypePrivate;
    if (text == "public") return abi::k_ELobbyTypePublic;
    if (text == "invisible") return abi::k_ELobbyTypeInvisible;
    return abi::k_ELobbyTypeFriendsOnly;
}

// Parses `+connect_lobby <lobbyId>` from a Windows command line (UTF-8).
// Handles quoted or unquoted tokens; returns 0 if absent or invalid.
inline std::uint64_t parse_connect_lobby_arg(std::string_view cmdline) {
    std::vector<std::string> tokens;
    std::size_t i = 0;
    const std::size_t n = cmdline.size();
    while (i < n) {
        while (i < n && std::isspace(static_cast<unsigned char>(cmdline[i]))) ++i;
        if (i >= n) break;
        std::string tok;
        bool in_quotes = false;
        while (i < n) {
            const char c = cmdline[i];
            if (c == '"') {
                in_quotes = !in_quotes;
                ++i;
            } else if (!in_quotes && std::isspace(static_cast<unsigned char>(c))) {
                break;
            } else {
                tok.push_back(c);
                ++i;
            }
        }
        tokens.push_back(std::move(tok));
    }
    for (std::size_t k = 0; k + 1 < tokens.size(); ++k) {
        if (tokens[k] == "+connect_lobby") {
            return parse_u64(tokens[k + 1]);
        }
    }
    return 0;
}

inline std::string current_process_cmdline_utf8() {
    const wchar_t* wide = GetCommandLineW();
    if (!wide || !*wide) return {};
    const int needed = WideCharToMultiByte(CP_UTF8, 0, wide, -1, nullptr, 0, nullptr, nullptr);
    if (needed <= 1) return {};
    std::string out(static_cast<std::size_t>(needed - 1), '\0');
    WideCharToMultiByte(CP_UTF8, 0, wide, -1, out.data(), needed, nullptr, nullptr);
    return out;
}

struct LocalUser {
    bool available = false;
    std::uint64_t steam_id64 = 0;
    std::string persona_name;
    std::uint32_t app_id = 0;
};

struct LobbyMember {
    std::uint64_t steam_id64 = 0;
    std::string name;
    bool is_owner = false;
};

struct SteamEvent {
    std::string type; // lobby_created | lobby_enter | lobby_data_update | lobby_chat_update | game_lobby_join_requested | connect_lobby_arg | relay_status
    std::uint64_t lobby_id = 0;
    std::uint64_t user_id = 0;
    std::uint64_t actor_id = 0;
    std::int32_t result = 0;
    std::uint32_t flags = 0;
    bool ok = false;
    std::string detail;
};

struct RelayStatus {
    bool available = false;
    abi::ESteamNetworkingAvailability avail = abi::k_ESteamNetworkingAvailability_Unknown;
    std::string status = "unavailable";
    bool ping_in_progress = false;
    abi::ESteamNetworkingAvailability avail_network_config = abi::k_ESteamNetworkingAvailability_Unknown;
    abi::ESteamNetworkingAvailability avail_any_relay = abi::k_ESteamNetworkingAvailability_Unknown;
    std::string debug_msg;
};

struct ConnectionEvent {
    abi::HSteamNetConnection conn = abi::k_HSteamNetConnection_Invalid;
    abi::HSteamListenSocket listen_socket = abi::k_HSteamListenSocket_Invalid;
    abi::ESteamNetworkingConnectionState old_state = abi::k_ESteamNetworkingConnectionState_None;
    abi::ESteamNetworkingConnectionState state = abi::k_ESteamNetworkingConnectionState_None;
    std::string state_name;
    std::uint64_t remote_steam_id64 = 0;
    std::int32_t end_reason = 0;
    std::string end_debug;
    std::string relay_pop;
};

struct ConnectionInfo {
    bool ok = false;
    abi::HSteamNetConnection conn = abi::k_HSteamNetConnection_Invalid;
    abi::ESteamNetworkingConnectionState state = abi::k_ESteamNetworkingConnectionState_None;
    std::string state_name = "none";
    std::uint64_t remote_steam_id64 = 0;
    std::int32_t ping_ms = -1;
    std::string relay_pop;
    std::string remote_pop;
    bool using_relay = false;
    std::int32_t pending_unreliable = 0;
    std::int32_t pending_reliable = 0;
    std::int32_t sent_unacked_reliable = 0;
    std::int32_t end_reason = 0;
    std::string end_debug;
    std::string description;
    bool lanes_configured = false;
    std::int32_t lanes_error = 0;
};

struct ReceivedMessage {
    abi::HSteamNetConnection conn = abi::k_HSteamNetConnection_Invalid;
    std::uint64_t remote_steam_id64 = 0;
    std::int64_t message_number = 0;
    std::uint16_t lane = 0;
    std::int32_t flags = 0;
    std::string payload;
};

class Bridge {
public:
    Bridge() = default;
    ~Bridge() { shutdown(); }

    Bridge(const Bridge&) = delete;
    Bridge& operator=(const Bridge&) = delete;

    static Bridge& global() {
        static Bridge instance;
        return instance;
    }

    // Passively binds to already-loaded steam_api64.dll without forcing LoadLibrary.
    bool bind_live() {
        if (custom_bound_) return api_.has_minimum_core();
        if (live_bound_) {
            if (GetModuleHandleA("steam_api64.dll") == nullptr) {
                shutdown();
                return false;
            }
            return true;
        }
        abi::ApiTable table{};
        if (!abi::resolve_loaded_steam_api(table)) {
            return false;
        }
        api_ = table;
        live_bound_ = true;
        return true;
    }

    // Injects a mock/custom ApiTable (and optional command line) for deterministic unit testing.
    void bind_custom(const abi::ApiTable& table, std::string cmdline = {}) {
        shutdown();
        api_ = table;
        custom_bound_ = true;
        live_bound_ = false;
        cmdline_override_ = std::move(cmdline);
        has_cmdline_override_ = true;
        cmdline_checked_ = false;
    }

    void shutdown() {
        unregister_callbacks();
        {
            std::lock_guard<std::mutex> lock(mu_);
            events_.clear();
            conn_events_.clear();
            pending_calls_.clear();
            lane_states_.clear();
        }
        current_lobby_id_ = 0;
        live_bound_ = false;
        custom_bound_ = false;
        cmdline_checked_ = false;
        api_ = {};
    }

    bool available() {
        if (!bind_live()) return false;
        void* user = api_.user_iface();
        if (!user || !api_.user_logged_on) return false;
        if (!api_.user_logged_on(user)) return false;
        ensure_callbacks_registered();
        return true;
    }

    LocalUser local_user() {
        LocalUser out{};
        if (!available()) return out;
        void* user = api_.user_iface();
        out.available = true;
        out.steam_id64 = api_.user_get_steam_id ? api_.user_get_steam_id(user) : 0;
        if (void* friends = api_.friends_iface(); friends && api_.friends_get_persona_name) {
            const char* name = api_.friends_get_persona_name(friends);
            if (name) out.persona_name = name;
        }
        if (void* utils = api_.utils_iface(); utils && api_.utils_get_app_id) {
            out.app_id = api_.utils_get_app_id(utils);
        }
        return out;
    }

    std::uint64_t current_lobby() const { return current_lobby_id_; }

    abi::SteamAPICall_t create_lobby(int max_members, std::string_view lobby_type = "friends_only") {
        if (!available()) return abi::k_uAPICallInvalid;
        void* mm = api_.matchmaking_iface();
        if (!mm || !api_.mm_create_lobby) return abi::k_uAPICallInvalid;
        const int clamped = std::clamp(max_members, 1, 16);
        const abi::SteamAPICall_t call = api_.mm_create_lobby(mm, parse_lobby_type(lobby_type), clamped);
        if (call != abi::k_uAPICallInvalid) {
            std::lock_guard<std::mutex> lock(mu_);
            pending_calls_.push_back({call, PendingKind::CreateLobby});
        }
        return call;
    }

    abi::SteamAPICall_t join_lobby(std::uint64_t lobby_id) {
        if (lobby_id == 0 || !available()) return abi::k_uAPICallInvalid;
        void* mm = api_.matchmaking_iface();
        if (!mm || !api_.mm_join_lobby) return abi::k_uAPICallInvalid;
        const abi::SteamAPICall_t call = api_.mm_join_lobby(mm, lobby_id);
        if (call != abi::k_uAPICallInvalid) {
            std::lock_guard<std::mutex> lock(mu_);
            pending_calls_.push_back({call, PendingKind::JoinLobby});
        }
        return call;
    }

    bool leave_lobby(std::uint64_t lobby_id = 0) {
        const std::uint64_t target = lobby_id != 0 ? lobby_id : current_lobby_id_;
        if (target == 0 || !available()) return false;
        void* mm = api_.matchmaking_iface();
        if (!mm || !api_.mm_leave_lobby) return false;
        api_.mm_leave_lobby(mm, target);
        if (target == current_lobby_id_) current_lobby_id_ = 0;
        return true;
    }

    bool set_lobby_data(std::uint64_t lobby_id, const char* key, const char* val) {
        const std::uint64_t target = lobby_id != 0 ? lobby_id : current_lobby_id_;
        if (target == 0 || !key || !*key || !val || !available()) return false;
        void* mm = api_.matchmaking_iface();
        if (!mm || !api_.mm_set_lobby_data) return false;
        return api_.mm_set_lobby_data(mm, target, key, val);
    }

    std::string get_lobby_data(std::uint64_t lobby_id, const char* key) {
        const std::uint64_t target = lobby_id != 0 ? lobby_id : current_lobby_id_;
        if (target == 0 || !key || !*key || !available()) return {};
        void* mm = api_.matchmaking_iface();
        if (!mm || !api_.mm_get_lobby_data) return {};
        const char* val = api_.mm_get_lobby_data(mm, target, key);
        return val ? std::string(val) : std::string();
    }

    std::uint64_t lobby_owner(std::uint64_t lobby_id = 0) {
        const std::uint64_t target = lobby_id != 0 ? lobby_id : current_lobby_id_;
        if (target == 0 || !available()) return 0;
        void* mm = api_.matchmaking_iface();
        if (!mm || !api_.mm_get_lobby_owner) return 0;
        return api_.mm_get_lobby_owner(mm, target);
    }

    std::vector<LobbyMember> lobby_members(std::uint64_t lobby_id = 0) {
        std::vector<LobbyMember> out;
        const std::uint64_t target = lobby_id != 0 ? lobby_id : current_lobby_id_;
        if (target == 0 || !available()) return out;
        void* mm = api_.matchmaking_iface();
        if (!mm || !api_.mm_get_num_lobby_members || !api_.mm_get_lobby_member_by_index) return out;
        const std::uint64_t owner = api_.mm_get_lobby_owner ? api_.mm_get_lobby_owner(mm, target) : 0;
        const int count = std::clamp(api_.mm_get_num_lobby_members(mm, target), 0, 64);
        void* friends = api_.friends_iface();
        const std::uint64_t self_id = api_.user_get_steam_id ? api_.user_get_steam_id(api_.user_iface()) : 0;
        out.reserve(static_cast<std::size_t>(count));
        for (int i = 0; i < count; ++i) {
            const std::uint64_t sid = api_.mm_get_lobby_member_by_index(mm, target, i);
            if (sid == 0) continue;
            LobbyMember member{};
            member.steam_id64 = sid;
            member.is_owner = (sid == owner);
            if (friends) {
                const char* name = nullptr;
                if (sid == self_id && api_.friends_get_persona_name) {
                    name = api_.friends_get_persona_name(friends);
                } else if (api_.friends_get_friend_persona_name) {
                    name = api_.friends_get_friend_persona_name(friends, sid);
                }
                if (name) member.name = name;
            }
            out.push_back(std::move(member));
        }
        return out;
    }

    bool open_invite_dialog(std::uint64_t lobby_id = 0) {
        const std::uint64_t target = lobby_id != 0 ? lobby_id : current_lobby_id_;
        if (target == 0 || !available()) return false;
        void* friends = api_.friends_iface();
        if (!friends || !api_.friends_open_invite_dialog) return false;
        api_.friends_open_invite_dialog(friends, target);
        return true;
    }

    std::vector<SteamEvent> poll_events() {
        std::vector<SteamEvent> out;
        // Cold-start `+connect_lobby <lobbyId>` check runs once (even if Steam takes a moment).
        if (!cmdline_checked_) {
            cmdline_checked_ = true;
            const std::string cmd = has_cmdline_override_ ? cmdline_override_ : current_process_cmdline_utf8();
            const std::uint64_t arg_lobby = parse_connect_lobby_arg(cmd);
            if (arg_lobby != 0) {
                SteamEvent ev{};
                ev.type = "connect_lobby_arg";
                ev.lobby_id = arg_lobby;
                ev.ok = true;
                push_event(std::move(ev));
            }
        }

        if (available()) {
            poll_pending_api_calls();
        }

        std::lock_guard<std::mutex> lock(mu_);
        out.reserve(events_.size());
        while (!events_.empty()) {
            out.push_back(std::move(events_.front()));
            events_.pop_front();
        }
        return out;
    }

    // ---- SDR Relay & ISteamNetworkingSockets P2P transport ----

    bool init_relay() {
        if (!available()) return false;
        void* nu = api_.net_utils_iface();
        if (!nu || !api_.net_utils_init_relay) return false;
        api_.net_utils_init_relay(nu);
        return true;
    }

    RelayStatus relay_status() {
        RelayStatus out{};
        if (!available()) return out;
        void* nu = api_.net_utils_iface();
        if (!nu || !api_.net_utils_get_relay_status) return out;
        abi::SteamRelayNetworkStatus_t raw{};
        const auto avail = api_.net_utils_get_relay_status(nu, &raw);
        out.available = (avail == abi::k_ESteamNetworkingAvailability_Current);
        out.avail = avail;
        out.status = availability_name(avail);
        out.ping_in_progress = raw.m_bPingMeasurementInProgress != 0;
        out.avail_network_config = raw.m_eAvailNetworkConfig;
        out.avail_any_relay = raw.m_eAvailAnyRelay;
        raw.m_debugMsg[sizeof(raw.m_debugMsg) - 1] = '\0';
        out.debug_msg = raw.m_debugMsg;
        return out;
    }

    abi::HSteamListenSocket listen_p2p(int virtual_port = 0) {
        if (!available()) return abi::k_HSteamListenSocket_Invalid;
        void* sockets = api_.sockets_iface();
        if (!sockets || !api_.net_create_listen_socket_p2p) return abi::k_HSteamListenSocket_Invalid;
        return api_.net_create_listen_socket_p2p(sockets, virtual_port, 0, nullptr);
    }

    bool close_listen_socket(abi::HSteamListenSocket sock) {
        if (sock == abi::k_HSteamListenSocket_Invalid || !available()) return false;
        void* sockets = api_.sockets_iface();
        if (!sockets || !api_.net_close_listen_socket) return false;
        return api_.net_close_listen_socket(sockets, sock);
    }

    abi::HSteamNetConnection connect_p2p(std::uint64_t host_steam_id64, int virtual_port = 0) {
        if (host_steam_id64 == 0 || !available()) return abi::k_HSteamNetConnection_Invalid;
        void* sockets = api_.sockets_iface();
        if (!sockets || !api_.net_connect_p2p) return abi::k_HSteamNetConnection_Invalid;
        abi::SteamNetworkingIdentity id{};
        if (api_.identity_clear) {
            api_.identity_clear(&id);
        } else {
            std::memset(&id, 0, sizeof(id));
        }
        if (api_.identity_set_steam_id64) {
            api_.identity_set_steam_id64(&id, host_steam_id64);
        } else {
            id.m_eType = abi::k_ESteamNetworkingIdentityType_SteamID;
            id.m_cbSize = sizeof(std::uint64_t);
            id.m_steamID64 = host_steam_id64;
        }
        const auto conn = api_.net_connect_p2p(sockets, &id, virtual_port, 0, nullptr);
        if (conn != abi::k_HSteamNetConnection_Invalid) {
            const std::int32_t lane_res = configure_default_lanes(conn);
            if (lane_res != abi::k_EResultOK) {
                record_lane_state(conn, false, lane_res, 0);
            }
        }
        return conn;
    }

    std::int32_t accept_connection(abi::HSteamNetConnection conn) {
        if (conn == abi::k_HSteamNetConnection_Invalid || !available()) return abi::k_EResultInvalidParam;
        void* sockets = api_.sockets_iface();
        if (!sockets || !api_.net_accept_connection) return abi::k_EResultFail;
        const auto res = api_.net_accept_connection(sockets, conn);
        if (res == abi::k_EResultOK) {
            const std::int32_t lane_res = configure_default_lanes(conn);
            if (lane_res != abi::k_EResultOK) {
                record_lane_state(conn, false, lane_res, 0);
            }
        }
        return res;
    }

    // Configures explicit SteamNetworkingSockets lanes on `conn` and records
    // the exact outcome in per-connection lane state (lanes_configured + lanes_error).
    std::int32_t configure_connection_lanes(abi::HSteamNetConnection conn, int num_lanes,
                                            const int* priorities, const std::uint16_t* weights) {
        if (conn == abi::k_HSteamNetConnection_Invalid || num_lanes <= 0 || !priorities || !weights || !available()) {
            if (conn != abi::k_HSteamNetConnection_Invalid) {
                record_lane_state(conn, false, abi::k_EResultInvalidParam, 0);
            }
            return abi::k_EResultInvalidParam;
        }
        void* sockets = api_.sockets_iface();
        if (!sockets || !api_.net_configure_connection_lanes) {
            record_lane_state(conn, false, abi::k_EResultFail, 0);
            return abi::k_EResultFail;
        }
        const std::int32_t res = api_.net_configure_connection_lanes(sockets, conn, num_lanes, priorities, weights);
        record_lane_state(conn, res == abi::k_EResultOK, res, res == abi::k_EResultOK ? num_lanes : 0);
        return res;
    }

    // D137 §3.4 canonical 3-Lane schedule: prio = {0, 1, 1}, weight = {1, 4, 1}.
    std::int32_t configure_default_lanes(abi::HSteamNetConnection conn) {
        return configure_connection_lanes(conn, abi::kD137LaneCount, abi::kD137LanePriorities, abi::kD137LaneWeights);
    }

    bool lanes_configured(abi::HSteamNetConnection conn) {
        return get_lane_state(conn).lanes_configured;
    }

    std::int32_t lanes_error(abi::HSteamNetConnection conn) {
        return get_lane_state(conn).lanes_error;
    }

    std::vector<ConnectionEvent> poll_connections() {
        std::vector<ConnectionEvent> out;
        if (available()) {
            if (void* sockets = api_.sockets_iface(); sockets && api_.net_run_callbacks) {
                api_.net_run_callbacks(sockets);
            }
        }
        std::lock_guard<std::mutex> lock(mu_);
        out.reserve(conn_events_.size());
        while (!conn_events_.empty()) {
            out.push_back(std::move(conn_events_.front()));
            conn_events_.pop_front();
        }
        return out;
    }

    std::int32_t send_reliable(abi::HSteamNetConnection conn, const void* data, std::uint32_t size) {
        if (conn == abi::k_HSteamNetConnection_Invalid || (!data && size > 0) || !available()) {
            return abi::k_EResultInvalidParam;
        }
        void* sockets = api_.sockets_iface();
        if (!sockets || !api_.net_send_message) return abi::k_EResultFail;
        return api_.net_send_message(sockets, conn, data, size, abi::k_nSteamNetworkingSend_ReliableNoNagle, nullptr);
    }

    // D137 §3.4 3-Lane send:
    //   - lane_idx in {0, 1, 2}
    //   - unreliable == true  -> k_nSteamNetworkingSend_UnreliableNoDelay (Lane 1)
    //   - unreliable == false -> k_nSteamNetworkingSend_ReliableNoNagle   (Lane 0 / Lane 2)
    // Never silently degrades to single-lane `net_send_message`: if 3-Lane
    // configuration failed (or multi-lane SendMessages API is unavailable),
    // explicitly returns `k_EResultInvalidState` while preserving `lanes_error`.
    std::int32_t send_lane(abi::HSteamNetConnection conn, const void* data, std::uint32_t size,
                           std::uint16_t lane_idx, bool unreliable) {
        if (conn == abi::k_HSteamNetConnection_Invalid || (!data && size > 0) ||
            lane_idx >= static_cast<std::uint16_t>(abi::kD137LaneCount) || !available()) {
            return abi::k_EResultInvalidParam;
        }
        const LaneState ls = get_lane_state(conn);
        if (!ls.lanes_configured) {
            if (!ls.attempted) {
                record_lane_state(conn, false, abi::k_EResultInvalidState, 0);
            }
            return abi::k_EResultInvalidState;
        }
        if (ls.num_lanes > 0 && static_cast<int>(lane_idx) >= ls.num_lanes) {
            return abi::k_EResultInvalidParam;
        }
        void* sockets = api_.sockets_iface();
        if (!sockets) return abi::k_EResultFail;

        const int send_flags = unreliable
            ? abi::k_nSteamNetworkingSend_UnreliableNoDelay
            : abi::k_nSteamNetworkingSend_ReliableNoNagle;

        if (!api_.net_send_messages || !api_.net_utils_allocate_message) {
            record_lane_state(conn, false, abi::k_EResultInvalidState, 0);
            return abi::k_EResultInvalidState;
        }
        void* nu = api_.net_utils_iface();
        if (!nu) {
            record_lane_state(conn, false, abi::k_EResultInvalidState, 0);
            return abi::k_EResultInvalidState;
        }
        abi::SteamNetworkingMessage_t* msg = api_.net_utils_allocate_message(nu, static_cast<int>(size));
        if (!msg) return abi::k_EResultFail;
        if (size > 0 && msg->m_pData) {
            std::memcpy(msg->m_pData, data, size);
        }
        msg->m_conn = conn;
        msg->m_cbSize = static_cast<std::int32_t>(size);
        msg->m_nFlags = send_flags;
        msg->m_idxLane = lane_idx;
        std::int64_t out_res = 0;
        api_.net_send_messages(sockets, 1, &msg, &out_res);
        if (out_res < 0) {
            return static_cast<std::int32_t>(-out_res);
        }
        return abi::k_EResultOK;
    }

    // Fast O(1) query of ISteamNetworkingSockets cbPendingReliable for Lane 2 bulk backpressure.
    // Returns -1 when connection/status is unavailable.
    std::int32_t pending_reliable(abi::HSteamNetConnection conn) {
        if (conn == abi::k_HSteamNetConnection_Invalid || !available()) return -1;
        void* sockets = api_.sockets_iface();
        if (!sockets || !api_.net_get_connection_rt_status) return -1;
        abi::SteamNetConnectionRealTimeStatus_t rt{};
        if (api_.net_get_connection_rt_status(sockets, conn, &rt, 0, nullptr) != abi::k_EResultOK) {
            return -1;
        }
        return rt.m_cbPendingReliable;
    }

    bool flush_connection(abi::HSteamNetConnection conn) {
        if (conn == abi::k_HSteamNetConnection_Invalid || !available()) return false;
        void* sockets = api_.sockets_iface();
        if (!sockets || !api_.net_flush_messages) return false;
        return api_.net_flush_messages(sockets, conn) == abi::k_EResultOK;
    }

    std::vector<ReceivedMessage> recv_messages(abi::HSteamNetConnection conn, int max_count = 32) {
        std::vector<ReceivedMessage> out;
        if (conn == abi::k_HSteamNetConnection_Invalid || !available()) return out;
        void* sockets = api_.sockets_iface();
        if (!sockets || !api_.net_receive_messages) return out;
        const int cap = std::clamp(max_count, 1, kMaxRecvBatch);
        abi::SteamNetworkingMessage_t* raw_msgs[kMaxRecvBatch]{};
        const int count = api_.net_receive_messages(sockets, conn, raw_msgs, cap);
        if (count <= 0) return out;

        const auto release_one = [this](abi::SteamNetworkingMessage_t* msg) {
            if (!msg) return;
            if (api_.message_release) {
                api_.message_release(msg);
            } else if (msg->m_pfnRelease) {
                msg->m_pfnRelease(msg);
            }
        };

        out.reserve(static_cast<std::size_t>(count));
        for (int i = 0; i < count; ++i) {
            abi::SteamNetworkingMessage_t* m = raw_msgs[i];
            if (!m) continue;
            ReceivedMessage item{};
            item.conn = m->m_conn;
            item.message_number = m->m_nMessageNumber;
            item.lane = m->m_idxLane;
            item.flags = m->m_nFlags;
            item.remote_steam_id64 = extract_steam_id64(m->m_identityPeer);
            if (m->m_pData && m->m_cbSize > 0) {
                item.payload.assign(static_cast<const char*>(m->m_pData), static_cast<std::size_t>(m->m_cbSize));
            }
            release_one(m);
            out.push_back(std::move(item));
        }
        return out;
    }

    bool close_connection(abi::HSteamNetConnection conn, int reason = 0, const char* debug = nullptr, bool linger = false) {
        if (conn == abi::k_HSteamNetConnection_Invalid || !available()) return false;
        {
            std::lock_guard<std::mutex> lock(mu_);
            lane_states_.erase(conn);
        }
        void* sockets = api_.sockets_iface();
        if (!sockets || !api_.net_close_connection) return false;
        return api_.net_close_connection(sockets, conn, reason, debug, linger);
    }

    ConnectionInfo connection_info(abi::HSteamNetConnection conn) {
        ConnectionInfo out{};
        out.conn = conn;
        const LaneState ls = get_lane_state(conn);
        out.lanes_configured = ls.lanes_configured;
        out.lanes_error = ls.lanes_error;
        if (conn == abi::k_HSteamNetConnection_Invalid || !available()) return out;
        void* sockets = api_.sockets_iface();
        if (!sockets || !api_.net_get_connection_info) return out;
        abi::SteamNetConnectionInfo_t info{};
        if (!api_.net_get_connection_info(sockets, conn, &info)) return out;
        out.ok = true;
        out.state = info.m_eState;
        out.state_name = connection_state_name(info.m_eState);
        out.remote_steam_id64 = extract_steam_id64(info.m_identityRemote);
        out.relay_pop = pop_id_to_string(info.m_idPOPRelay);
        out.remote_pop = pop_id_to_string(info.m_idPOPRemote);
        out.using_relay = (info.m_idPOPRelay != 0);
        out.end_reason = info.m_eEndReason;
        info.m_szEndDebug[sizeof(info.m_szEndDebug) - 1] = '\0';
        info.m_szConnectionDescription[sizeof(info.m_szConnectionDescription) - 1] = '\0';
        out.end_debug = info.m_szEndDebug;
        out.description = info.m_szConnectionDescription;

        if (api_.net_get_connection_rt_status) {
            abi::SteamNetConnectionRealTimeStatus_t rt{};
            if (api_.net_get_connection_rt_status(sockets, conn, &rt, 0, nullptr) == abi::k_EResultOK) {
                out.ping_ms = rt.m_nPing;
                out.pending_unreliable = rt.m_cbPendingUnreliable;
                out.pending_reliable = rt.m_cbPendingReliable;
                out.sent_unacked_reliable = rt.m_cbSentUnackedReliable;
            }
        }
        return out;
    }

private:
    struct LaneState {
        bool attempted = false;
        bool lanes_configured = false;
        std::int32_t lanes_error = 0;
        int num_lanes = 0;
    };

    void record_lane_state(abi::HSteamNetConnection conn, bool configured, std::int32_t err, int num_lanes) {
        std::lock_guard<std::mutex> lock(mu_);
        LaneState st{};
        st.attempted = true;
        st.lanes_configured = configured;
        st.lanes_error = configured ? abi::k_EResultOK : err;
        st.num_lanes = configured ? num_lanes : 0;
        lane_states_[conn] = st;
    }

    LaneState get_lane_state(abi::HSteamNetConnection conn) {
        std::lock_guard<std::mutex> lock(mu_);
        auto it = lane_states_.find(conn);
        if (it == lane_states_.end()) return {};
        return it->second;
    }

    enum class PendingKind { CreateLobby, JoinLobby };
    struct PendingCall {
        abi::SteamAPICall_t handle;
        PendingKind kind;
    };

    template <typename T, std::int32_t CallbackId, void (Bridge::*Handler)(const T&)>
    class MemberCallback final : public abi::CCallbackBase {
    public:
        explicit MemberCallback(Bridge* owner) : owner_(owner) { m_iCallback = CallbackId; }
        void Run(void* pvParam) override {
            if (owner_ && pvParam) (owner_->*Handler)(*static_cast<const T*>(pvParam));
        }
        void Run(void* pvParam, bool bIOFailure, abi::SteamAPICall_t) override {
            if (!bIOFailure) Run(pvParam);
        }
        int GetCallbackSizeBytes() override { return static_cast<int>(sizeof(T)); }

    private:
        Bridge* owner_;
    };

    std::uint64_t extract_steam_id64(const abi::SteamNetworkingIdentity& id) const {
        if (api_.identity_get_steam_id64) return api_.identity_get_steam_id64(&id);
        return id.m_eType == abi::k_ESteamNetworkingIdentityType_SteamID ? id.m_steamID64 : 0;
    }

    void push_event(SteamEvent ev) {
        std::lock_guard<std::mutex> lock(mu_);
        if (events_.size() >= kMaxQueuedEvents) events_.pop_front();
        events_.push_back(std::move(ev));
    }

    void push_conn_event(ConnectionEvent ev) {
        std::lock_guard<std::mutex> lock(mu_);
        if (conn_events_.size() >= kMaxQueuedEvents) conn_events_.pop_front();
        conn_events_.push_back(std::move(ev));
    }

    void on_join_requested(const abi::GameLobbyJoinRequested_t& msg) {
        SteamEvent ev{};
        ev.type = "game_lobby_join_requested";
        ev.lobby_id = msg.m_steamIDLobby;
        ev.user_id = msg.m_steamIDFriend;
        ev.ok = (msg.m_steamIDLobby != 0);
        push_event(std::move(ev));
    }

    void on_lobby_data_update(const abi::LobbyDataUpdate_t& msg) {
        SteamEvent ev{};
        ev.type = "lobby_data_update";
        ev.lobby_id = msg.m_ulSteamIDLobby;
        ev.user_id = msg.m_ulSteamIDMember;
        ev.ok = (msg.m_bSuccess != 0);
        push_event(std::move(ev));
    }

    void on_lobby_chat_update(const abi::LobbyChatUpdate_t& msg) {
        SteamEvent ev{};
        ev.type = "lobby_chat_update";
        ev.lobby_id = msg.m_ulSteamIDLobby;
        ev.user_id = msg.m_ulSteamIDUserChanged;
        ev.actor_id = msg.m_ulSteamIDMakingChange;
        ev.flags = msg.m_rgfChatMemberStateChange;
        ev.ok = true;
        push_event(std::move(ev));
    }

    void on_conn_status_changed(const abi::SteamNetConnectionStatusChangedCallback_t& msg) {
        ConnectionEvent ev{};
        ev.conn = msg.m_hConn;
        ev.listen_socket = msg.m_info.m_hListenSocket;
        ev.old_state = msg.m_eOldState;
        ev.state = msg.m_info.m_eState;
        ev.state_name = connection_state_name(msg.m_info.m_eState);
        ev.remote_steam_id64 = extract_steam_id64(msg.m_info.m_identityRemote);
        ev.end_reason = msg.m_info.m_eEndReason;
        char dbg[sizeof(msg.m_info.m_szEndDebug)]{};
        std::memcpy(dbg, msg.m_info.m_szEndDebug, sizeof(dbg));
        dbg[sizeof(dbg) - 1] = '\0';
        ev.end_debug = dbg;
        ev.relay_pop = pop_id_to_string(msg.m_info.m_idPOPRelay);
        push_conn_event(std::move(ev));
    }

    void on_relay_status_changed(const abi::SteamRelayNetworkStatus_t& msg) {
        SteamEvent ev{};
        ev.type = "relay_status";
        ev.result = static_cast<std::int32_t>(msg.m_eAvail);
        ev.ok = (msg.m_eAvail == abi::k_ESteamNetworkingAvailability_Current);
        ev.detail = availability_name(msg.m_eAvail);
        push_event(std::move(ev));
    }

    static void trampoline_conn_status(abi::SteamNetConnectionStatusChangedCallback_t* msg) {
        Bridge* self = active_net_owner_.load(std::memory_order_acquire);
        if (self && msg) self->on_conn_status_changed(*msg);
    }

    static void trampoline_relay_status(abi::SteamRelayNetworkStatus_t* msg) {
        Bridge* self = active_net_owner_.load(std::memory_order_acquire);
        if (self && msg) self->on_relay_status_changed(*msg);
    }

    void ensure_callbacks_registered() {
        if (!steam_cbs_registered_ && api_.register_callback) {
            api_.register_callback(&cb_join_requested_, abi::k_iCallback_GameLobbyJoinRequested);
            api_.register_callback(&cb_lobby_data_, abi::k_iCallback_LobbyDataUpdate);
            api_.register_callback(&cb_lobby_chat_, abi::k_iCallback_LobbyChatUpdate);
            steam_cbs_registered_ = true;
        }
        if (!net_cbs_registered_) {
            void* nu = api_.net_utils_iface();
            if (nu) {
                active_net_owner_.store(this, std::memory_order_release);
                if (api_.net_utils_set_cb_conn_status) {
                    api_.net_utils_set_cb_conn_status(nu, &Bridge::trampoline_conn_status);
                }
                if (api_.net_utils_set_cb_relay_status) {
                    api_.net_utils_set_cb_relay_status(nu, &Bridge::trampoline_relay_status);
                }
                net_cbs_registered_ = true;
            }
        }
    }

    void unregister_callbacks() {
        if (steam_cbs_registered_ && api_.unregister_callback) {
            api_.unregister_callback(&cb_join_requested_);
            api_.unregister_callback(&cb_lobby_data_);
            api_.unregister_callback(&cb_lobby_chat_);
        }
        steam_cbs_registered_ = false;
        if (net_cbs_registered_) {
            Bridge* expected = this;
            active_net_owner_.compare_exchange_strong(expected, nullptr, std::memory_order_acq_rel);
            void* nu = api_.net_utils_iface();
            if (nu) {
                if (api_.net_utils_set_cb_conn_status) api_.net_utils_set_cb_conn_status(nu, nullptr);
                if (api_.net_utils_set_cb_relay_status) api_.net_utils_set_cb_relay_status(nu, nullptr);
            }
        }
        net_cbs_registered_ = false;
    }

    void poll_pending_api_calls() {
        void* utils = api_.utils_iface();
        if (!utils || !api_.utils_is_api_call_completed || !api_.utils_get_api_call_result) return;

        std::vector<PendingCall> still_pending;
        std::vector<PendingCall> snapshot;
        {
            std::lock_guard<std::mutex> lock(mu_);
            snapshot.swap(pending_calls_);
        }

        for (const PendingCall& pc : snapshot) {
            bool io_failed = false;
            if (!api_.utils_is_api_call_completed(utils, pc.handle, &io_failed)) {
                still_pending.push_back(pc);
                continue;
            }
            if (pc.kind == PendingKind::CreateLobby) {
                abi::LobbyCreated_t res{};
                bool call_failed = io_failed;
                const bool got = !io_failed && api_.utils_get_api_call_result(
                    utils, pc.handle, &res, static_cast<int>(sizeof(res)),
                    abi::k_iCallback_LobbyCreated, &call_failed);
                SteamEvent ev{};
                ev.type = "lobby_created";
                ev.ok = got && !call_failed && res.m_eResult == abi::k_EResultOK && res.m_ulSteamIDLobby != 0;
                ev.result = got ? res.m_eResult : abi::k_EResultFail;
                ev.lobby_id = ev.ok ? res.m_ulSteamIDLobby : 0;
                if (ev.ok) current_lobby_id_ = ev.lobby_id;
                push_event(std::move(ev));
            } else if (pc.kind == PendingKind::JoinLobby) {
                abi::LobbyEnter_t res{};
                bool call_failed = io_failed;
                const bool got = !io_failed && api_.utils_get_api_call_result(
                    utils, pc.handle, &res, static_cast<int>(sizeof(res)),
                    abi::k_iCallback_LobbyEnter, &call_failed);
                SteamEvent ev{};
                ev.type = "lobby_enter";
                ev.ok = got && !call_failed &&
                        res.m_EChatRoomEnterResponse == abi::k_EChatRoomEnterResponseSuccess &&
                        res.m_ulSteamIDLobby != 0;
                ev.result = got ? static_cast<std::int32_t>(res.m_EChatRoomEnterResponse) : 0;
                ev.lobby_id = got ? res.m_ulSteamIDLobby : 0;
                if (ev.ok) current_lobby_id_ = ev.lobby_id;
                push_event(std::move(ev));
            }
        }

        if (!still_pending.empty()) {
            std::lock_guard<std::mutex> lock(mu_);
            pending_calls_.insert(pending_calls_.begin(), still_pending.begin(), still_pending.end());
        }
    }

    static inline std::atomic<Bridge*> active_net_owner_{nullptr};

    abi::ApiTable api_{};
    bool live_bound_ = false;
    bool custom_bound_ = false;
    bool steam_cbs_registered_ = false;
    bool net_cbs_registered_ = false;
    bool cmdline_checked_ = false;
    bool has_cmdline_override_ = false;
    std::string cmdline_override_;
    std::uint64_t current_lobby_id_ = 0;

    std::mutex mu_;
    std::deque<SteamEvent> events_;
    std::deque<ConnectionEvent> conn_events_;
    std::vector<PendingCall> pending_calls_;
    std::unordered_map<abi::HSteamNetConnection, LaneState> lane_states_;

    MemberCallback<abi::GameLobbyJoinRequested_t, abi::k_iCallback_GameLobbyJoinRequested, &Bridge::on_join_requested>
        cb_join_requested_{this};
    MemberCallback<abi::LobbyDataUpdate_t, abi::k_iCallback_LobbyDataUpdate, &Bridge::on_lobby_data_update>
        cb_lobby_data_{this};
    MemberCallback<abi::LobbyChatUpdate_t, abi::k_iCallback_LobbyChatUpdate, &Bridge::on_lobby_chat_update>
        cb_lobby_chat_{this};
};

} // namespace h2t_steam
