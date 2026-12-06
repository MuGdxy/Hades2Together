#include "steam_bridge.hpp"

#include <algorithm>
#include <cstdint>
#include <cstring>

#if defined(_WIN32)
#define H2T_STEAM_API extern "C" __declspec(dllexport)
#else
#define H2T_STEAM_API extern "C"
#endif

namespace {

int copy_cstr(const std::string& src, char* dst, int dst_cap) {
    if (!dst || dst_cap <= 0) return static_cast<int>(src.size());
    const std::size_t n = std::min(src.size(), static_cast<std::size_t>(dst_cap - 1));
    if (n > 0) std::memcpy(dst, src.data(), n);
    dst[n] = '\0';
    return static_cast<int>(n);
}

} // namespace

struct H2TSteamEventC {
    char type[40];
    std::uint64_t lobby_id;
    std::uint64_t user_id;
    std::uint64_t actor_id;
    std::int32_t result;
    std::uint32_t flags;
    std::int32_t ok;
    char detail[64];
};

struct H2TSteamConnEventC {
    std::uint32_t conn;
    std::uint32_t listen_socket;
    std::int32_t old_state;
    std::int32_t state;
    char state_name[32];
    std::uint64_t remote_steam_id64;
    std::int32_t end_reason;
    char end_debug[128];
    char relay_pop[8];
};

struct H2TSteamConnInfoC {
    std::int32_t ok;
    std::uint32_t conn;
    std::int32_t state;
    char state_name[32];
    std::uint64_t remote_steam_id64;
    std::int32_t ping_ms;
    char relay_pop[8];
    char remote_pop[8];
    std::int32_t using_relay;
    std::int32_t pending_reliable;
    std::int32_t sent_unacked_reliable;
    std::int32_t end_reason;
    char end_debug[128];
    char description[128];
};

struct H2TSteamRelayStatusC {
    std::int32_t available;
    std::int32_t avail_code;
    char status[32];
    std::int32_t ping_in_progress;
    char debug_msg[256];
};

H2T_STEAM_API int h2t_steam_available() {
    return h2t_steam::Bridge::global().available() ? 1 : 0;
}

H2T_STEAM_API int h2t_steam_local_user(std::uint64_t* out_steam_id64, char* out_name, int name_cap, std::uint32_t* out_app_id) {
    const auto u = h2t_steam::Bridge::global().local_user();
    if (out_steam_id64) *out_steam_id64 = u.steam_id64;
    if (out_app_id) *out_app_id = u.app_id;
    copy_cstr(u.persona_name, out_name, name_cap);
    return u.available ? 1 : 0;
}

H2T_STEAM_API std::uint64_t h2t_steam_create_lobby(int max_members, const char* lobby_type) {
    return h2t_steam::Bridge::global().create_lobby(max_members, lobby_type ? lobby_type : "friends_only");
}

H2T_STEAM_API std::uint64_t h2t_steam_join_lobby(std::uint64_t lobby_id) {
    return h2t_steam::Bridge::global().join_lobby(lobby_id);
}

H2T_STEAM_API int h2t_steam_leave_lobby(std::uint64_t lobby_id) {
    return h2t_steam::Bridge::global().leave_lobby(lobby_id) ? 1 : 0;
}

H2T_STEAM_API int h2t_steam_set_lobby_data(std::uint64_t lobby_id, const char* key, const char* val) {
    return h2t_steam::Bridge::global().set_lobby_data(lobby_id, key, val) ? 1 : 0;
}

H2T_STEAM_API int h2t_steam_get_lobby_data(std::uint64_t lobby_id, const char* key, char* out_buf, int buf_cap) {
    const auto val = h2t_steam::Bridge::global().get_lobby_data(lobby_id, key);
    return copy_cstr(val, out_buf, buf_cap);
}

H2T_STEAM_API int h2t_steam_lobby_members(std::uint64_t lobby_id, std::uint64_t* out_ids, int max_ids) {
    const auto members = h2t_steam::Bridge::global().lobby_members(lobby_id);
    if (!out_ids || max_ids <= 0) return static_cast<int>(members.size());
    const int n = std::min(static_cast<int>(members.size()), max_ids);
    for (int i = 0; i < n; ++i) out_ids[i] = members[static_cast<std::size_t>(i)].steam_id64;
    return n;
}

H2T_STEAM_API int h2t_steam_open_invite_dialog(std::uint64_t lobby_id) {
    return h2t_steam::Bridge::global().open_invite_dialog(lobby_id) ? 1 : 0;
}

H2T_STEAM_API int h2t_steam_poll_events(H2TSteamEventC* out_events, int max_events) {
    const auto events = h2t_steam::Bridge::global().poll_events();
    if (!out_events || max_events <= 0) return static_cast<int>(events.size());
    const int n = std::min(static_cast<int>(events.size()), max_events);
    for (int i = 0; i < n; ++i) {
        const auto& src = events[static_cast<std::size_t>(i)];
        auto& dst = out_events[i];
        std::memset(&dst, 0, sizeof(dst));
        copy_cstr(src.type, dst.type, static_cast<int>(sizeof(dst.type)));
        dst.lobby_id = src.lobby_id;
        dst.user_id = src.user_id;
        dst.actor_id = src.actor_id;
        dst.result = src.result;
        dst.flags = src.flags;
        dst.ok = src.ok ? 1 : 0;
        copy_cstr(src.detail, dst.detail, static_cast<int>(sizeof(dst.detail)));
    }
    return n;
}

H2T_STEAM_API int h2t_steam_init_relay() {
    return h2t_steam::Bridge::global().init_relay() ? 1 : 0;
}

H2T_STEAM_API int h2t_steam_relay_status(H2TSteamRelayStatusC* out_status) {
    const auto st = h2t_steam::Bridge::global().relay_status();
    if (out_status) {
        std::memset(out_status, 0, sizeof(*out_status));
        out_status->available = st.available ? 1 : 0;
        out_status->avail_code = static_cast<std::int32_t>(st.avail);
        copy_cstr(st.status, out_status->status, static_cast<int>(sizeof(out_status->status)));
        out_status->ping_in_progress = st.ping_in_progress ? 1 : 0;
        copy_cstr(st.debug_msg, out_status->debug_msg, static_cast<int>(sizeof(out_status->debug_msg)));
    }
    return st.available ? 1 : 0;
}

H2T_STEAM_API std::uint32_t h2t_steam_listen_p2p(int virtual_port) {
    return h2t_steam::Bridge::global().listen_p2p(virtual_port);
}

H2T_STEAM_API int h2t_steam_close_listen_socket(std::uint32_t listen_socket) {
    return h2t_steam::Bridge::global().close_listen_socket(listen_socket) ? 1 : 0;
}

H2T_STEAM_API std::uint32_t h2t_steam_connect_p2p(std::uint64_t host_steam_id64, int virtual_port) {
    return h2t_steam::Bridge::global().connect_p2p(host_steam_id64, virtual_port);
}

H2T_STEAM_API std::int32_t h2t_steam_accept_connection(std::uint32_t conn) {
    return h2t_steam::Bridge::global().accept_connection(conn);
}

H2T_STEAM_API int h2t_steam_poll_connections(H2TSteamConnEventC* out_events, int max_events) {
    const auto events = h2t_steam::Bridge::global().poll_connections();
    if (!out_events || max_events <= 0) return static_cast<int>(events.size());
    const int n = std::min(static_cast<int>(events.size()), max_events);
    for (int i = 0; i < n; ++i) {
        const auto& src = events[static_cast<std::size_t>(i)];
        auto& dst = out_events[i];
        std::memset(&dst, 0, sizeof(dst));
        dst.conn = src.conn;
        dst.listen_socket = src.listen_socket;
        dst.old_state = static_cast<std::int32_t>(src.old_state);
        dst.state = static_cast<std::int32_t>(src.state);
        copy_cstr(src.state_name, dst.state_name, static_cast<int>(sizeof(dst.state_name)));
        dst.remote_steam_id64 = src.remote_steam_id64;
        dst.end_reason = src.end_reason;
        copy_cstr(src.end_debug, dst.end_debug, static_cast<int>(sizeof(dst.end_debug)));
        copy_cstr(src.relay_pop, dst.relay_pop, static_cast<int>(sizeof(dst.relay_pop)));
    }
    return n;
}

H2T_STEAM_API std::int32_t h2t_steam_send_reliable(std::uint32_t conn, const void* bytes, std::uint32_t len) {
    return h2t_steam::Bridge::global().send_reliable(conn, bytes, len);
}

H2T_STEAM_API std::int32_t h2t_steam_configure_lanes(std::uint32_t conn) {
    return h2t_steam::Bridge::global().configure_default_lanes(conn);
}

H2T_STEAM_API std::int32_t h2t_steam_send_lane(std::uint32_t conn, const void* bytes, std::uint32_t len,
                                               std::uint16_t lane_idx, int unreliable) {
    return h2t_steam::Bridge::global().send_lane(conn, bytes, len, lane_idx, unreliable != 0);
}

H2T_STEAM_API std::int32_t h2t_steam_pending_reliable(std::uint32_t conn) {
    return h2t_steam::Bridge::global().pending_reliable(conn);
}

H2T_STEAM_API int h2t_steam_recv_message(std::uint32_t conn, void* out_buf, std::uint32_t buf_cap, std::uint32_t* out_len) {
    if (out_len) *out_len = 0;
    const auto msgs = h2t_steam::Bridge::global().recv_messages(conn, 1);
    if (msgs.empty()) return 0;
    const auto& payload = msgs[0].payload;
    if (out_len) *out_len = static_cast<std::uint32_t>(payload.size());
    if (out_buf && buf_cap > 0 && !payload.empty()) {
        const std::size_t n = std::min(payload.size(), static_cast<std::size_t>(buf_cap));
        std::memcpy(out_buf, payload.data(), n);
    }
    return 1;
}

H2T_STEAM_API int h2t_steam_close_connection(std::uint32_t conn, int reason, const char* debug, int linger) {
    return h2t_steam::Bridge::global().close_connection(conn, reason, debug, linger != 0) ? 1 : 0;
}

H2T_STEAM_API int h2t_steam_connection_info(std::uint32_t conn, H2TSteamConnInfoC* out_info) {
    const auto info = h2t_steam::Bridge::global().connection_info(conn);
    if (out_info) {
        std::memset(out_info, 0, sizeof(*out_info));
        out_info->ok = info.ok ? 1 : 0;
        out_info->conn = info.conn;
        out_info->state = static_cast<std::int32_t>(info.state);
        copy_cstr(info.state_name, out_info->state_name, static_cast<int>(sizeof(out_info->state_name)));
        out_info->remote_steam_id64 = info.remote_steam_id64;
        out_info->ping_ms = info.ping_ms;
        copy_cstr(info.relay_pop, out_info->relay_pop, static_cast<int>(sizeof(out_info->relay_pop)));
        copy_cstr(info.remote_pop, out_info->remote_pop, static_cast<int>(sizeof(out_info->remote_pop)));
        out_info->using_relay = info.using_relay ? 1 : 0;
        out_info->pending_reliable = info.pending_reliable;
        out_info->sent_unacked_reliable = info.sent_unacked_reliable;
        out_info->end_reason = info.end_reason;
        copy_cstr(info.end_debug, out_info->end_debug, static_cast<int>(sizeof(out_info->end_debug)));
        copy_cstr(info.description, out_info->description, static_cast<int>(sizeof(out_info->description)));
    }
    return info.ok ? 1 : 0;
}

H2T_STEAM_API void h2t_steam_shutdown() {
    h2t_steam::Bridge::global().shutdown();
}
