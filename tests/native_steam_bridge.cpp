#include "../native/steam-bridge/steam_bridge.hpp"

#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <map>
#include <string>
#include <utility>
#include <vector>

namespace {

void check(bool ok, const char* msg) {
    if (!ok) {
        std::fprintf(stderr, "FAIL: %s\n", msg);
        std::exit(1);
    }
}

struct MockSteamState {
    bool logged_on = true;
    std::uint64_t self_id = 76561198012345678ULL;
    std::string self_name = "HostCat";
    std::uint32_t app_id = 1145350u; // Hades II

    std::uint64_t next_call = 100;
    std::uint64_t created_lobby_id = 109775241987654321ULL;
    std::uint64_t joined_lobby_id = 0;
    std::uint64_t left_lobby_id = 0;
    std::uint64_t invited_lobby_id = 0;
    int last_create_max = 0;
    h2t_steam::abi::ELobbyType last_create_type = h2t_steam::abi::k_ELobbyTypePrivate;

    std::map<std::pair<std::uint64_t, std::string>, std::string> lobby_data;
    std::vector<std::pair<std::uint64_t, std::string>> members;

    struct CallEntry {
        bool ready = false;
        int cb_id = 0;
        std::vector<std::uint8_t> payload;
    };
    std::map<h2t_steam::abi::SteamAPICall_t, CallEntry> calls;

    std::map<int, h2t_steam::abi::CCallbackBase*> registered_cbs;
    int unregister_count = 0;

    bool relay_inited = false;
    h2t_steam::abi::ESteamNetworkingAvailability relay_avail =
        h2t_steam::abi::k_ESteamNetworkingAvailability_Current;
    h2t_steam::abi::FnSteamNetConnectionStatusChanged fn_conn_cb = nullptr;
    h2t_steam::abi::FnSteamRelayNetworkStatusChanged fn_relay_cb = nullptr;

    h2t_steam::abi::HSteamListenSocket last_listen = 0;
    int last_listen_vport = -1;
    h2t_steam::abi::HSteamNetConnection next_conn = 500;
    std::uint64_t last_connect_steam_id = 0;
    int last_connect_vport = -1;
    h2t_steam::abi::HSteamNetConnection accepted_conn = 0;
    h2t_steam::abi::HSteamNetConnection closed_conn = 0;
    int run_callbacks_count = 0;

    std::vector<std::pair<h2t_steam::abi::HSteamNetConnection, std::string>> sent_frames;
    std::vector<std::string> incoming_frames;
    int released_messages = 0;
};

MockSteamState* g_mock = nullptr;
int g_dummy_iface = 1;

void* mock_iface() { return &g_dummy_iface; }

void mock_register_cb(h2t_steam::abi::CCallbackBase* cb, int id) {
    g_mock->registered_cbs[id] = cb;
}
void mock_unregister_cb(h2t_steam::abi::CCallbackBase* cb) {
    for (auto it = g_mock->registered_cbs.begin(); it != g_mock->registered_cbs.end();) {
        if (it->second == cb) {
            it = g_mock->registered_cbs.erase(it);
            g_mock->unregister_count++;
        } else {
            ++it;
        }
    }
}

bool mock_logged_on(void*) { return g_mock->logged_on; }
std::uint64_t mock_get_steam_id(void*) { return g_mock->self_id; }
const char* mock_persona_name(void*) { return g_mock->self_name.c_str(); }
const char* mock_friend_name(void*, std::uint64_t sid) {
    for (const auto& m : g_mock->members) {
        if (m.first == sid) return m.second.c_str();
    }
    return "Unknown";
}
void mock_open_invite(void*, std::uint64_t lobby) { g_mock->invited_lobby_id = lobby; }

h2t_steam::abi::SteamAPICall_t mock_create_lobby(void*, h2t_steam::abi::ELobbyType t, int max_m) {
    g_mock->last_create_type = t;
    g_mock->last_create_max = max_m;
    const auto call = ++g_mock->next_call;
    h2t_steam::abi::LobbyCreated_t res{};
    res.m_eResult = h2t_steam::abi::k_EResultOK;
    res.m_ulSteamIDLobby = g_mock->created_lobby_id;
    MockSteamState::CallEntry entry{};
    entry.ready = true;
    entry.cb_id = h2t_steam::abi::k_iCallback_LobbyCreated;
    entry.payload.resize(sizeof(res));
    std::memcpy(entry.payload.data(), &res, sizeof(res));
    g_mock->calls[call] = std::move(entry);
    return call;
}

h2t_steam::abi::SteamAPICall_t mock_join_lobby(void*, std::uint64_t lobby) {
    g_mock->joined_lobby_id = lobby;
    const auto call = ++g_mock->next_call;
    h2t_steam::abi::LobbyEnter_t res{};
    res.m_ulSteamIDLobby = lobby;
    res.m_EChatRoomEnterResponse = h2t_steam::abi::k_EChatRoomEnterResponseSuccess;
    MockSteamState::CallEntry entry{};
    entry.ready = true;
    entry.cb_id = h2t_steam::abi::k_iCallback_LobbyEnter;
    entry.payload.resize(sizeof(res));
    std::memcpy(entry.payload.data(), &res, sizeof(res));
    g_mock->calls[call] = std::move(entry);
    return call;
}

void mock_leave_lobby(void*, std::uint64_t lobby) { g_mock->left_lobby_id = lobby; }

bool mock_set_lobby_data(void*, std::uint64_t lobby, const char* k, const char* v) {
    g_mock->lobby_data[{lobby, k}] = v;
    return true;
}

const char* mock_get_lobby_data(void*, std::uint64_t lobby, const char* k) {
    auto it = g_mock->lobby_data.find({lobby, k});
    return it == g_mock->lobby_data.end() ? "" : it->second.c_str();
}

std::uint64_t mock_get_lobby_owner(void*, std::uint64_t) { return g_mock->self_id; }
int mock_get_num_members(void*, std::uint64_t) { return static_cast<int>(g_mock->members.size()); }
std::uint64_t mock_get_member(void*, std::uint64_t, int idx) {
    if (idx < 0 || static_cast<std::size_t>(idx) >= g_mock->members.size()) return 0;
    return g_mock->members[static_cast<std::size_t>(idx)].first;
}

bool mock_is_call_done(void*, h2t_steam::abi::SteamAPICall_t h, bool* failed) {
    if (failed) *failed = false;
    auto it = g_mock->calls.find(h);
    return it != g_mock->calls.end() && it->second.ready;
}

bool mock_get_call_result(void*, h2t_steam::abi::SteamAPICall_t h, void* dst, int cap, int cb_id, bool* failed) {
    if (failed) *failed = false;
    auto it = g_mock->calls.find(h);
    if (it == g_mock->calls.end() || it->second.cb_id != cb_id ||
        static_cast<std::size_t>(cap) < it->second.payload.size()) {
        if (failed) *failed = true;
        return false;
    }
    std::memcpy(dst, it->second.payload.data(), it->second.payload.size());
    g_mock->calls.erase(it);
    return true;
}

std::uint32_t mock_get_app_id(void*) { return g_mock->app_id; }

h2t_steam::abi::HSteamListenSocket mock_listen_p2p(void*, int vport, int, const void*) {
    g_mock->last_listen_vport = vport;
    g_mock->last_listen = 9001u;
    return g_mock->last_listen;
}
bool mock_close_listen(void*, h2t_steam::abi::HSteamListenSocket h) {
    return h == g_mock->last_listen;
}
h2t_steam::abi::HSteamNetConnection mock_connect_p2p(void*, const h2t_steam::abi::SteamNetworkingIdentity* id, int vport, int, const void*) {
    g_mock->last_connect_steam_id = id ? id->m_steamID64 : 0;
    g_mock->last_connect_vport = vport;
    return ++g_mock->next_conn;
}
std::int32_t mock_accept(void*, h2t_steam::abi::HSteamNetConnection c) {
    g_mock->accepted_conn = c;
    return h2t_steam::abi::k_EResultOK;
}
bool mock_close_conn(void*, h2t_steam::abi::HSteamNetConnection c, int, const char*, bool) {
    g_mock->closed_conn = c;
    return true;
}
std::int32_t mock_send(void*, h2t_steam::abi::HSteamNetConnection c, const void* data, std::uint32_t sz, int flags, std::int64_t*) {
    check((flags & h2t_steam::abi::k_nSteamNetworkingSend_Reliable) != 0, "send_reliable must set Reliable flag");
    g_mock->sent_frames.emplace_back(c, std::string(static_cast<const char*>(data), sz));
    return h2t_steam::abi::k_EResultOK;
}
std::int32_t mock_flush(void*, h2t_steam::abi::HSteamNetConnection) { return h2t_steam::abi::k_EResultOK; }

void mock_release_msg(h2t_steam::abi::SteamNetworkingMessage_t* msg) {
    g_mock->released_messages++;
    delete[] static_cast<char*>(msg->m_pData);
    delete msg;
}

int mock_recv(void*, h2t_steam::abi::HSteamNetConnection conn, h2t_steam::abi::SteamNetworkingMessage_t** out, int max_n) {
    int count = 0;
    while (count < max_n && !g_mock->incoming_frames.empty()) {
        std::string payload = std::move(g_mock->incoming_frames.front());
        g_mock->incoming_frames.erase(g_mock->incoming_frames.begin());
        auto* m = new h2t_steam::abi::SteamNetworkingMessage_t{};
        auto* buf = new char[payload.size() + 1];
        std::memcpy(buf, payload.data(), payload.size());
        m->m_pData = buf;
        m->m_cbSize = static_cast<std::int32_t>(payload.size());
        m->m_conn = conn;
        m->m_identityPeer.m_eType = h2t_steam::abi::k_ESteamNetworkingIdentityType_SteamID;
        m->m_identityPeer.m_cbSize = 8;
        m->m_identityPeer.m_steamID64 = 76561198099999999ULL;
        m->m_nMessageNumber = count + 1;
        m->m_pfnRelease = &mock_release_msg;
        out[count++] = m;
    }
    return count;
}

bool mock_get_conn_info(void*, h2t_steam::abi::HSteamNetConnection, h2t_steam::abi::SteamNetConnectionInfo_t* info) {
    std::memset(info, 0, sizeof(*info));
    info->m_identityRemote.m_eType = h2t_steam::abi::k_ESteamNetworkingIdentityType_SteamID;
    info->m_identityRemote.m_cbSize = 8;
    info->m_identityRemote.m_steamID64 = 76561198099999999ULL;
    info->m_idPOPRelay = (static_cast<std::uint32_t>('h') << 16) | (static_cast<std::uint32_t>('k') << 8) | 'g';
    info->m_idPOPRemote = (static_cast<std::uint32_t>('s') << 16) | (static_cast<std::uint32_t>('g') << 8) | 'p';
    info->m_eState = h2t_steam::abi::k_ESteamNetworkingConnectionState_Connected;
    constexpr char kDesc[] = "SDR hkg->sgp";
    std::memcpy(info->m_szConnectionDescription, kDesc, sizeof(kDesc));
    return true;
}

std::int32_t mock_get_rt_status(void*, h2t_steam::abi::HSteamNetConnection, h2t_steam::abi::SteamNetConnectionRealTimeStatus_t* rt, int, void*) {
    std::memset(rt, 0, sizeof(*rt));
    rt->m_eState = h2t_steam::abi::k_ESteamNetworkingConnectionState_Connected;
    rt->m_nPing = 34;
    rt->m_cbPendingReliable = 128;
    rt->m_cbSentUnackedReliable = 64;
    return h2t_steam::abi::k_EResultOK;
}

void mock_run_callbacks(void*) { g_mock->run_callbacks_count++; }
void mock_init_relay(void*) { g_mock->relay_inited = true; }
h2t_steam::abi::ESteamNetworkingAvailability mock_relay_status(void*, h2t_steam::abi::SteamRelayNetworkStatus_t* out) {
    if (out) {
        std::memset(out, 0, sizeof(*out));
        out->m_eAvail = g_mock->relay_avail;
        out->m_eAvailNetworkConfig = g_mock->relay_avail;
        out->m_eAvailAnyRelay = g_mock->relay_avail;
        constexpr char kDbg[] = "SDR OK";
        std::memcpy(out->m_debugMsg, kDbg, sizeof(kDbg));
    }
    return g_mock->relay_avail;
}
bool mock_set_cb_conn(void*, h2t_steam::abi::FnSteamNetConnectionStatusChanged fn) {
    g_mock->fn_conn_cb = fn;
    return true;
}
bool mock_set_cb_relay(void*, h2t_steam::abi::FnSteamRelayNetworkStatusChanged fn) {
    g_mock->fn_relay_cb = fn;
    return true;
}

h2t_steam::abi::ApiTable build_mock_table() {
    h2t_steam::abi::ApiTable t{};
    t.steam_user_v023 = &mock_iface;
    t.steam_friends_v018 = &mock_iface;
    t.steam_matchmaking_v009 = &mock_iface;
    t.steam_utils_v011 = &mock_iface;
    t.steam_networking_sockets_v013 = &mock_iface;
    t.steam_networking_utils_v004 = &mock_iface;
    t.register_callback = &mock_register_cb;
    t.unregister_callback = &mock_unregister_cb;
    t.user_logged_on = &mock_logged_on;
    t.user_get_steam_id = &mock_get_steam_id;
    t.friends_get_persona_name = &mock_persona_name;
    t.friends_get_friend_persona_name = &mock_friend_name;
    t.friends_open_invite_dialog = &mock_open_invite;
    t.mm_create_lobby = &mock_create_lobby;
    t.mm_join_lobby = &mock_join_lobby;
    t.mm_leave_lobby = &mock_leave_lobby;
    t.mm_set_lobby_data = &mock_set_lobby_data;
    t.mm_get_lobby_data = &mock_get_lobby_data;
    t.mm_get_lobby_owner = &mock_get_lobby_owner;
    t.mm_get_num_lobby_members = &mock_get_num_members;
    t.mm_get_lobby_member_by_index = &mock_get_member;
    t.utils_is_api_call_completed = &mock_is_call_done;
    t.utils_get_api_call_result = &mock_get_call_result;
    t.utils_get_app_id = &mock_get_app_id;
    t.net_create_listen_socket_p2p = &mock_listen_p2p;
    t.net_close_listen_socket = &mock_close_listen;
    t.net_connect_p2p = &mock_connect_p2p;
    t.net_accept_connection = &mock_accept;
    t.net_close_connection = &mock_close_conn;
    t.net_send_message = &mock_send;
    t.net_flush_messages = &mock_flush;
    t.net_receive_messages = &mock_recv;
    t.net_get_connection_info = &mock_get_conn_info;
    t.net_get_connection_rt_status = &mock_get_rt_status;
    t.net_run_callbacks = &mock_run_callbacks;
    t.net_utils_init_relay = &mock_init_relay;
    t.net_utils_get_relay_status = &mock_relay_status;
    t.net_utils_set_cb_conn_status = &mock_set_cb_conn;
    t.net_utils_set_cb_relay_status = &mock_set_cb_relay;
    t.message_release = &mock_release_msg;
    return t;
}

void test_offline_degradation() {
    h2t_steam::Bridge bridge;
    check(!bridge.available(), "no steam_api64.dll -> available() must be false");
    const auto user = bridge.local_user();
    check(!user.available && user.steam_id64 == 0, "local_user safe when Steam absent");
    check(bridge.create_lobby(4) == 0, "create_lobby returns 0 safely");
    check(!bridge.init_relay(), "init_relay returns false safely");
    check(bridge.listen_p2p(0) == 0, "listen_p2p returns 0 safely");
    check(bridge.connect_p2p(76561198012345678ULL, 0) == 0, "connect_p2p returns 0 safely");
    check(!bridge.connection_info(1).ok, "connection_info safe when Steam absent");
}

void test_cmdline_and_u64_parsing() {
    check(h2t_steam::parse_connect_lobby_arg("Hades2.exe +connect_lobby 109775241987654321") == 109775241987654321ULL,
          "unquoted +connect_lobby");
    check(h2t_steam::parse_connect_lobby_arg("\"C:\\Games\\Hades2.exe\" \"+connect_lobby\" \"109775241987654321\" /foo") == 109775241987654321ULL,
          "quoted +connect_lobby");
    check(h2t_steam::parse_connect_lobby_arg("Hades2.exe +connect_lobby not_a_number") == 0,
          "invalid non-numeric lobby id rejected");
    check(h2t_steam::parse_connect_lobby_arg("Hades2.exe /windowed") == 0,
          "absent +connect_lobby returns 0");
    check(h2t_steam::to_u64_string(76561198012345678ULL) == "76561198012345678",
          "lossless 64-bit string conversion");
}

void test_full_mock_lobby_and_sdr() {
    MockSteamState mock{};
    mock.members = {
        {76561198012345678ULL, "HostCat"},
        {76561198099999999ULL, "GuestCat"},
    };
    g_mock = &mock;

    h2t_steam::Bridge bridge;
    bridge.bind_custom(build_mock_table(), "Hades2.exe +connect_lobby 109775241000000777");

    check(bridge.available(), "mock steam available");
    check(mock.registered_cbs.size() == 3, "3 broadcast callbacks registered");
    check(mock.fn_conn_cb != nullptr && mock.fn_relay_cb != nullptr, "networking callbacks registered");

    const auto u = bridge.local_user();
    check(u.available && u.steam_id64 == 76561198012345678ULL && u.persona_name == "HostCat" && u.app_id == 1145350u,
          "local_user readback");

    // 1. Cold-start +connect_lobby appears once
    auto ev0 = bridge.poll_events();
    check(ev0.size() == 1 && ev0[0].type == "connect_lobby_arg" && ev0[0].lobby_id == 109775241000000777ULL,
          "connect_lobby_arg emitted once");
    check(bridge.poll_events().empty(), "connect_lobby_arg not duplicated");

    // 2. Create lobby -> poll LobbyCreated_t -> metadata -> invite dialog -> members
    check(bridge.create_lobby(4, "friends_only") != 0, "create_lobby call issued");
    check(mock.last_create_max == 4 && mock.last_create_type == h2t_steam::abi::k_ELobbyTypeFriendsOnly,
          "create_lobby args forwarded");
    auto ev1 = bridge.poll_events();
    check(ev1.size() == 1 && ev1[0].type == "lobby_created" && ev1[0].ok && ev1[0].lobby_id == mock.created_lobby_id,
          "lobby_created received");
    check(bridge.current_lobby() == mock.created_lobby_id, "current_lobby updated");

    check(bridge.set_lobby_data(0, "h2t_host", "76561198012345678"), "set_lobby_data on current lobby");
    check(bridge.get_lobby_data(0, "h2t_host") == "76561198012345678", "get_lobby_data matches");
    check(bridge.open_invite_dialog(0) && mock.invited_lobby_id == mock.created_lobby_id,
          "open_invite_dialog invokes ISteamFriends::ActivateGameOverlayInviteDialog");

    const auto members = bridge.lobby_members(0);
    check(members.size() == 2 && members[0].is_owner && members[0].name == "HostCat" &&
          !members[1].is_owner && members[1].name == "GuestCat", "lobby_members resolved");

    // 3. Simulated GameLobbyJoinRequested_t callback via CCallbackBase::Run
    h2t_steam::abi::GameLobbyJoinRequested_t req{};
    req.m_steamIDLobby = 109775241000000888ULL;
    req.m_steamIDFriend = 76561198099999999ULL;
    mock.registered_cbs[h2t_steam::abi::k_iCallback_GameLobbyJoinRequested]->Run(&req);
    auto ev2 = bridge.poll_events();
    check(ev2.size() == 1 && ev2[0].type == "game_lobby_join_requested" &&
          ev2[0].lobby_id == 109775241000000888ULL && ev2[0].user_id == 76561198099999999ULL,
          "game_lobby_join_requested delivered");

    // 4. Join lobby -> poll LobbyEnter_t -> leave
    check(bridge.join_lobby(109775241000000888ULL) != 0, "join_lobby issued");
    auto ev3 = bridge.poll_events();
    check(ev3.size() == 1 && ev3[0].type == "lobby_enter" && ev3[0].ok && ev3[0].lobby_id == 109775241000000888ULL,
          "lobby_enter delivered");
    check(bridge.leave_lobby(0) && mock.left_lobby_id == 109775241000000888ULL && bridge.current_lobby() == 0,
          "leave_lobby clears current_lobby");

    // 5. SDR relay + P2P listen/connect/accept/send/recv/info/close
    check(bridge.init_relay() && mock.relay_inited, "init_relay");
    const auto rst = bridge.relay_status();
    check(rst.available && rst.status == "current" && rst.debug_msg == "SDR OK", "relay_status");

    const auto listen = bridge.listen_p2p(7);
    check(listen == 9001u && mock.last_listen_vport == 7, "listen_p2p");

    const auto out_conn = bridge.connect_p2p(76561198099999999ULL, 7);
    check(out_conn == 501u && mock.last_connect_steam_id == 76561198099999999ULL && mock.last_connect_vport == 7,
          "connect_p2p");

    // Simulate incoming P2P connection status changed callback
    h2t_steam::abi::SteamNetConnectionStatusChangedCallback_t conn_cb{};
    conn_cb.m_hConn = 777u;
    conn_cb.m_eOldState = h2t_steam::abi::k_ESteamNetworkingConnectionState_None;
    conn_cb.m_info.m_hListenSocket = listen;
    conn_cb.m_info.m_eState = h2t_steam::abi::k_ESteamNetworkingConnectionState_Connecting;
    conn_cb.m_info.m_identityRemote.m_eType = h2t_steam::abi::k_ESteamNetworkingIdentityType_SteamID;
    conn_cb.m_info.m_identityRemote.m_cbSize = 8;
    conn_cb.m_info.m_identityRemote.m_steamID64 = 76561198099999999ULL;
    conn_cb.m_info.m_idPOPRelay = (static_cast<std::uint32_t>('h') << 16) | (static_cast<std::uint32_t>('k') << 8) | 'g';
    mock.fn_conn_cb(&conn_cb);

    const auto cevs = bridge.poll_connections();
    check(mock.run_callbacks_count == 1 && cevs.size() == 1 && cevs[0].conn == 777u &&
          cevs[0].state_name == "connecting" && cevs[0].relay_pop == "hkg",
          "poll_connections drained connection event");
    check(bridge.accept_connection(777u) == h2t_steam::abi::k_EResultOK && mock.accepted_conn == 777u,
          "accept_connection");

    const std::string sample_frame = "H2T-SDR-PAYLOAD-1234";
    check(bridge.send_reliable(777u, sample_frame.data(), static_cast<std::uint32_t>(sample_frame.size())) == h2t_steam::abi::k_EResultOK,
          "send_reliable");
    check(mock.sent_frames.size() == 1 && mock.sent_frames[0].second == sample_frame, "sent_frames recorded");

    mock.incoming_frames.push_back("frame-A");
    mock.incoming_frames.push_back("frame-B");
    const auto rcv = bridge.recv_messages(777u, 16);
    check(rcv.size() == 2 && rcv[0].payload == "frame-A" && rcv[1].payload == "frame-B" && mock.released_messages == 2,
          "recv_messages copied payloads and released every SteamNetworkingMessage_t");

    const auto info = bridge.connection_info(777u);
    check(info.ok && info.state_name == "connected" && info.ping_ms == 34 &&
          info.using_relay && info.relay_pop == "hkg" && info.remote_pop == "sgp" &&
          info.pending_reliable == 128, "connection_info combines info + realtime status");

    check(bridge.close_connection(777u, 0, "done", false) && mock.closed_conn == 777u, "close_connection");
    check(bridge.close_listen_socket(listen), "close_listen_socket");

    bridge.shutdown();
    check(mock.unregister_count == 3 && mock.registered_cbs.empty(), "shutdown unregistered all callbacks cleanly");
    check(mock.fn_conn_cb == nullptr && mock.fn_relay_cb == nullptr, "shutdown cleared networking global callbacks");
    g_mock = nullptr;
}

} // namespace

int main() {
    test_offline_degradation();
    test_cmdline_and_u64_parsing();
    test_full_mock_lobby_and_sdr();
    std::printf("OK native_steam_bridge\n");
    return 0;
}
