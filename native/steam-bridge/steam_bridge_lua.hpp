#pragma once

// Sol2 Lua binder exposing `h2t_steam_*` onto Hell2Modding's `rom.data` namespace.
// All 64-bit SteamIDs and LobbyIDs cross the Lua boundary as base-10 ASCII strings
// so Lua 5.2/5.3 double precision (53-bit mantissa) never truncates 64-bit IDs.

#include "steam_bridge.hpp"

#include <sol/sol.hpp>
#include <string>

namespace h2t_steam_lua {

inline void bind(sol::table& ns) {
    ns.set_function("h2t_steam_available", []() {
        return h2t_steam::Bridge::global().available();
    });

    ns.set_function("h2t_steam_local_user", [](sol::this_state script) {
        auto out = sol::state_view(script).create_table();
        const auto u = h2t_steam::Bridge::global().local_user();
        out["available"] = u.available;
        if (u.available) {
            out["steamId64"] = h2t_steam::to_u64_string(u.steam_id64);
            out["name"] = u.persona_name;
            out["appId"] = u.app_id;
        }
        return out;
    });

    ns.set_function("h2t_steam_create_lobby", [](int max_members, sol::optional<std::string> lobby_type) {
        const auto call = h2t_steam::Bridge::global().create_lobby(max_members, lobby_type.value_or("friends_only"));
        return call != h2t_steam::abi::k_uAPICallInvalid;
    });

    ns.set_function("h2t_steam_join_lobby", [](const std::string& lobby_id) {
        const auto id = h2t_steam::parse_u64(lobby_id);
        return h2t_steam::Bridge::global().join_lobby(id) != h2t_steam::abi::k_uAPICallInvalid;
    });

    ns.set_function("h2t_steam_leave_lobby", [](sol::optional<std::string> lobby_id) {
        const auto id = lobby_id ? h2t_steam::parse_u64(*lobby_id) : 0u;
        return h2t_steam::Bridge::global().leave_lobby(id);
    });

    ns.set_function("h2t_steam_set_lobby_data", [](const std::string& key, const std::string& val, sol::optional<std::string> lobby_id) {
        const auto id = lobby_id ? h2t_steam::parse_u64(*lobby_id) : 0u;
        return h2t_steam::Bridge::global().set_lobby_data(id, key.c_str(), val.c_str());
    });

    ns.set_function("h2t_steam_get_lobby_data", [](const std::string& lobby_id, const std::string& key) {
        const auto id = h2t_steam::parse_u64(lobby_id);
        return h2t_steam::Bridge::global().get_lobby_data(id, key.c_str());
    });

    ns.set_function("h2t_steam_lobby_members", [](sol::this_state script, sol::optional<std::string> lobby_id) {
        sol::state_view lua(script);
        auto out = lua.create_table();
        const auto id = lobby_id ? h2t_steam::parse_u64(*lobby_id) : 0u;
        const auto members = h2t_steam::Bridge::global().lobby_members(id);
        int idx = 0;
        for (const auto& m : members) {
            auto row = lua.create_table();
            row["steamId64"] = h2t_steam::to_u64_string(m.steam_id64);
            row["name"] = m.name;
            row["owner"] = m.is_owner;
            out[++idx] = row;
        }
        return out;
    });

    ns.set_function("h2t_steam_open_invite_dialog", [](sol::optional<std::string> lobby_id) {
        const auto id = lobby_id ? h2t_steam::parse_u64(*lobby_id) : 0u;
        return h2t_steam::Bridge::global().open_invite_dialog(id);
    });

    ns.set_function("h2t_steam_poll_events", [](sol::this_state script) {
        sol::state_view lua(script);
        auto out = lua.create_table();
        const auto events = h2t_steam::Bridge::global().poll_events();
        int idx = 0;
        for (const auto& ev : events) {
            auto row = lua.create_table();
            row["type"] = ev.type;
            if (ev.lobby_id != 0) row["lobbyId"] = h2t_steam::to_u64_string(ev.lobby_id);
            if (ev.user_id != 0) row["userId"] = h2t_steam::to_u64_string(ev.user_id);
            if (ev.actor_id != 0) row["actorId"] = h2t_steam::to_u64_string(ev.actor_id);
            row["result"] = ev.result;
            row["flags"] = ev.flags;
            row["ok"] = ev.ok;
            if (!ev.detail.empty()) row["detail"] = ev.detail;
            out[++idx] = row;
        }
        return out;
    });

    ns.set_function("h2t_steam_init_relay", []() {
        return h2t_steam::Bridge::global().init_relay();
    });

    ns.set_function("h2t_steam_relay_status", [](sol::this_state script) {
        auto out = sol::state_view(script).create_table();
        const auto st = h2t_steam::Bridge::global().relay_status();
        out["available"] = st.available;
        out["code"] = static_cast<int>(st.avail);
        out["status"] = st.status;
        out["pingInProgress"] = st.ping_in_progress;
        out["debug"] = st.debug_msg;
        return out;
    });

    ns.set_function("h2t_steam_listen_p2p", [](sol::optional<int> virtual_port) {
        return h2t_steam::Bridge::global().listen_p2p(virtual_port.value_or(0));
    });

    ns.set_function("h2t_steam_close_listen_socket", [](std::uint32_t handle) {
        return h2t_steam::Bridge::global().close_listen_socket(handle);
    });

    ns.set_function("h2t_steam_connect_p2p", [](const std::string& host_steam_id64, sol::optional<int> virtual_port) {
        return h2t_steam::Bridge::global().connect_p2p(h2t_steam::parse_u64(host_steam_id64), virtual_port.value_or(0));
    });

    ns.set_function("h2t_steam_accept_connection", [](std::uint32_t conn) {
        return h2t_steam::Bridge::global().accept_connection(conn) == h2t_steam::abi::k_EResultOK;
    });

    ns.set_function("h2t_steam_poll_connections", [](sol::this_state script) {
        sol::state_view lua(script);
        auto out = lua.create_table();
        const auto events = h2t_steam::Bridge::global().poll_connections();
        int idx = 0;
        for (const auto& ev : events) {
            auto row = lua.create_table();
            row["conn"] = ev.conn;
            row["listenSocket"] = ev.listen_socket;
            row["oldState"] = static_cast<int>(ev.old_state);
            row["state"] = static_cast<int>(ev.state);
            row["stateName"] = ev.state_name;
            if (ev.remote_steam_id64 != 0) row["remoteSteamId64"] = h2t_steam::to_u64_string(ev.remote_steam_id64);
            row["endReason"] = ev.end_reason;
            if (!ev.end_debug.empty()) row["endDebug"] = ev.end_debug;
            if (!ev.relay_pop.empty()) row["relayPop"] = ev.relay_pop;
            out[++idx] = row;
        }
        return out;
    });

    ns.set_function("h2t_steam_send_reliable", [](std::uint32_t conn, const std::string& bytes) {
        return h2t_steam::Bridge::global().send_reliable(
            conn, bytes.data(), static_cast<std::uint32_t>(bytes.size()));
    });

    ns.set_function("h2t_steam_configure_lanes", [](std::uint32_t conn) {
        return h2t_steam::Bridge::global().configure_default_lanes(conn);
    });

    ns.set_function("h2t_steam_send_lane", [](std::uint32_t conn, const std::string& bytes,
                                              sol::optional<int> lane_idx, sol::optional<bool> unreliable) {
        const int raw_lane = lane_idx.value_or(0);
        if (raw_lane < 0 || raw_lane >= h2t_steam::abi::kD137LaneCount) {
            return h2t_steam::abi::k_EResultInvalidParam;
        }
        return h2t_steam::Bridge::global().send_lane(
            conn, bytes.data(), static_cast<std::uint32_t>(bytes.size()),
            static_cast<std::uint16_t>(raw_lane), unreliable.value_or(false));
    });

    ns.set_function("h2t_steam_pending_reliable", [](std::uint32_t conn) {
        return h2t_steam::Bridge::global().pending_reliable(conn);
    });

    ns.set_function("h2t_steam_recv_messages", [](sol::this_state script, std::uint32_t conn, sol::optional<int> max_count) {
        sol::state_view lua(script);
        auto out = lua.create_table();
        const auto msgs = h2t_steam::Bridge::global().recv_messages(conn, max_count.value_or(32));
        int idx = 0;
        for (const auto& m : msgs) {
            out[++idx] = m.payload;
        }
        return out;
    });

    ns.set_function("h2t_steam_close_connection", [](std::uint32_t conn, sol::optional<int> reason, sol::optional<std::string> debug, sol::optional<bool> linger) {
        return h2t_steam::Bridge::global().close_connection(
            conn, reason.value_or(0), debug ? debug->c_str() : nullptr, linger.value_or(false));
    });

    ns.set_function("h2t_steam_connection_info", [](sol::this_state script, std::uint32_t conn) {
        auto out = sol::state_view(script).create_table();
        const auto info = h2t_steam::Bridge::global().connection_info(conn);
        out["ok"] = info.ok;
        out["conn"] = info.conn;
        out["state"] = static_cast<int>(info.state);
        out["stateName"] = info.state_name;
        if (info.remote_steam_id64 != 0) out["remoteSteamId64"] = h2t_steam::to_u64_string(info.remote_steam_id64);
        out["pingMs"] = info.ping_ms;
        out["relayPop"] = info.relay_pop;
        out["remotePop"] = info.remote_pop;
        out["usingRelay"] = info.using_relay;
        out["pendingUnreliable"] = info.pending_unreliable;
        out["pendingReliable"] = info.pending_reliable;
        out["cbPendingReliable"] = info.pending_reliable;
        out["sentUnackedReliable"] = info.sent_unacked_reliable;
        out["endReason"] = info.end_reason;
        out["endDebug"] = info.end_debug;
        out["description"] = info.description;
        return out;
    });
}

} // namespace h2t_steam_lua
