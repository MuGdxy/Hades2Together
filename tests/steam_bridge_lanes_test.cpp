#include "../native/steam-bridge/steam_bridge.hpp"

#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <vector>

namespace {

void check(bool ok, const char* msg) {
    if (!ok) {
        std::fprintf(stderr, "FAIL: %s\n", msg);
        std::exit(1);
    }
}

struct LaneConfigCall {
    h2t_steam::abi::HSteamNetConnection conn = 0;
    int num_lanes = 0;
    std::vector<int> prios;
    std::vector<std::uint16_t> weights;
};

struct SentLaneMsg {
    h2t_steam::abi::HSteamNetConnection conn = 0;
    std::uint16_t lane = 0;
    int flags = 0;
    std::string payload;
};

struct MockLaneState {
    bool logged_on = true;
    int dummy_iface = 1;
    h2t_steam::abi::HSteamNetConnection next_conn = 700;
    std::int32_t rt_pending_reliable = 0;
    std::int32_t rt_pending_unreliable = 0;
    bool simulate_limit_exceeded = false;
    bool simulate_ignored = false;
    std::int32_t configure_lanes_result = h2t_steam::abi::k_EResultOK;
    int legacy_send_calls = 0;
    std::int64_t next_msg_num = 1;
    int allocated = 0;
    int freed = 0;

    std::vector<LaneConfigCall> lane_configs;
    std::vector<SentLaneMsg> sent_msgs;
    std::vector<SentLaneMsg> recv_queue;
};

MockLaneState* g_state = nullptr;

void* mock_iface() { return &g_state->dummy_iface; }
bool mock_logged_on(void*) { return g_state->logged_on; }
std::uint64_t mock_get_steam_id(void*) { return 76561198011223344ULL; }

h2t_steam::abi::HSteamNetConnection mock_connect_p2p(
    void*, const h2t_steam::abi::SteamNetworkingIdentity*, int, int, const void*) {
    return ++g_state->next_conn;
}

std::int32_t mock_accept(void*, h2t_steam::abi::HSteamNetConnection) {
    return h2t_steam::abi::k_EResultOK;
}

std::int32_t mock_configure_lanes(void*, h2t_steam::abi::HSteamNetConnection conn,
                                  int num_lanes, const int* prios, const std::uint16_t* weights) {
    LaneConfigCall call{};
    call.conn = conn;
    call.num_lanes = num_lanes;
    if (prios && num_lanes > 0) call.prios.assign(prios, prios + num_lanes);
    if (weights && num_lanes > 0) call.weights.assign(weights, weights + num_lanes);
    g_state->lane_configs.push_back(std::move(call));
    return g_state->configure_lanes_result;
}

std::int32_t mock_legacy_send(void*, h2t_steam::abi::HSteamNetConnection, const void*, std::uint32_t, int, std::int64_t*) {
    g_state->legacy_send_calls++;
    return h2t_steam::abi::k_EResultOK;
}

void mock_free_msg(h2t_steam::abi::SteamNetworkingMessage_t* msg) {
    if (!msg) return;
    g_state->freed++;
    delete[] static_cast<char*>(msg->m_pData);
    delete msg;
}

h2t_steam::abi::SteamNetworkingMessage_t* mock_alloc_msg(void*, int cb) {
    auto* m = new h2t_steam::abi::SteamNetworkingMessage_t{};
    if (cb > 0) {
        m->m_pData = new char[static_cast<std::size_t>(cb)];
        m->m_cbSize = cb;
    }
    m->m_pfnRelease = &mock_free_msg;
    g_state->allocated++;
    return m;
}

void mock_send_messages(void*, int n_messages,
                        h2t_steam::abi::SteamNetworkingMessage_t* const* msgs,
                        std::int64_t* out_results) {
    for (int i = 0; i < n_messages; ++i) {
        auto* m = msgs[i];
        if (g_state->simulate_limit_exceeded) {
            if (out_results) out_results[i] = -static_cast<std::int64_t>(h2t_steam::abi::k_EResultLimitExceeded);
        } else if (g_state->simulate_ignored) {
            if (out_results) out_results[i] = -static_cast<std::int64_t>(h2t_steam::abi::k_EResultIgnored);
        } else {
            SentLaneMsg rec{};
            rec.conn = m->m_conn;
            rec.lane = m->m_idxLane;
            rec.flags = m->m_nFlags;
            if (m->m_pData && m->m_cbSize > 0) {
                rec.payload.assign(static_cast<const char*>(m->m_pData), static_cast<std::size_t>(m->m_cbSize));
            }
            g_state->sent_msgs.push_back(std::move(rec));
            if (out_results) out_results[i] = g_state->next_msg_num++;
        }
        mock_free_msg(m);
    }
}

int mock_recv_messages(void*, h2t_steam::abi::HSteamNetConnection conn,
                       h2t_steam::abi::SteamNetworkingMessage_t** out, int max_n) {
    int count = 0;
    while (count < max_n && !g_state->recv_queue.empty()) {
        SentLaneMsg item = std::move(g_state->recv_queue.front());
        g_state->recv_queue.erase(g_state->recv_queue.begin());
        auto* m = mock_alloc_msg(nullptr, static_cast<int>(item.payload.size()));
        if (!item.payload.empty()) {
            std::memcpy(m->m_pData, item.payload.data(), item.payload.size());
        }
        m->m_conn = conn;
        m->m_idxLane = item.lane;
        m->m_nFlags = item.flags;
        m->m_nMessageNumber = count + 1;
        out[count++] = m;
    }
    return count;
}

std::int32_t mock_get_rt_status(void*, h2t_steam::abi::HSteamNetConnection,
                                h2t_steam::abi::SteamNetConnectionRealTimeStatus_t* rt, int, void*) {
    std::memset(rt, 0, sizeof(*rt));
    rt->m_eState = h2t_steam::abi::k_ESteamNetworkingConnectionState_Connected;
    rt->m_nPing = 18;
    rt->m_cbPendingReliable = g_state->rt_pending_reliable;
    rt->m_cbPendingUnreliable = g_state->rt_pending_unreliable;
    return h2t_steam::abi::k_EResultOK;
}

bool mock_get_conn_info(void*, h2t_steam::abi::HSteamNetConnection,
                        h2t_steam::abi::SteamNetConnectionInfo_t* info) {
    std::memset(info, 0, sizeof(*info));
    info->m_eState = h2t_steam::abi::k_ESteamNetworkingConnectionState_Connected;
    return true;
}

void assert_d137_lane_schedule(const LaneConfigCall& call, h2t_steam::abi::HSteamNetConnection expected_conn) {
    check(call.conn == expected_conn, "lane config conn mismatch");
    check(call.num_lanes == 3, "lane count must be 3");
    check(call.prios.size() == 3 && call.prios[0] == 0 && call.prios[1] == 1 && call.prios[2] == 1,
          "lane priorities must strictly be {0, 1, 1}");
    check(call.weights.size() == 3 && call.weights[0] == 1 && call.weights[1] == 4 && call.weights[2] == 1,
          "lane weights must strictly be {1, 4, 1}");
}

void test_d137_three_lane_binding() {
    MockLaneState st{};
    g_state = &st;

    h2t_steam::abi::ApiTable api{};
    api.steam_user_v023 = &mock_iface;
    api.steam_networking_sockets_v013 = &mock_iface;
    api.steam_networking_utils_v004 = &mock_iface;
    api.user_logged_on = &mock_logged_on;
    api.user_get_steam_id = &mock_get_steam_id;
    api.net_connect_p2p = &mock_connect_p2p;
    api.net_accept_connection = &mock_accept;
    api.net_configure_connection_lanes = &mock_configure_lanes;
    api.net_utils_allocate_message = &mock_alloc_msg;
    api.net_send_messages = &mock_send_messages;
    api.net_receive_messages = &mock_recv_messages;
    api.net_get_connection_rt_status = &mock_get_rt_status;
    api.net_get_connection_info = &mock_get_conn_info;
    api.message_release = &mock_free_msg;

    h2t_steam::Bridge bridge;
    bridge.bind_custom(api);

    // 1. connect_p2p auto-configures {0,1,1} / {1,4,1}
    const auto c1 = bridge.connect_p2p(76561198099887766ULL, 0);
    check(c1 == 701u, "connect_p2p returned conn 701");
    check(st.lane_configs.size() == 1, "connect_p2p triggered ConfigureConnectionLanes");
    assert_d137_lane_schedule(st.lane_configs[0], c1);

    // 2. accept_connection auto-configures {0,1,1} / {1,4,1}
    check(bridge.accept_connection(888u) == h2t_steam::abi::k_EResultOK, "accept_connection ok");
    check(st.lane_configs.size() == 2, "accept_connection triggered ConfigureConnectionLanes");
    assert_d137_lane_schedule(st.lane_configs[1], 888u);

    // 3. Explicit configure_default_lanes
    check(bridge.configure_default_lanes(999u) == h2t_steam::abi::k_EResultOK, "configure_default_lanes ok");
    check(st.lane_configs.size() == 3, "explicit configure_default_lanes recorded");
    assert_d137_lane_schedule(st.lane_configs[2], 999u);

    // 4. send_lane across Lane 0 (ReliableNoNagle), Lane 1 (UnreliableNoDelay), Lane 2 (ReliableNoNagle)
    const std::string p0 = "LANE0_EVENT";
    const std::string p1 = "LANE1_SNAPSHOT";
    const std::string p2 = "LANE2_BULK";
    check(bridge.send_lane(c1, p0.data(), static_cast<std::uint32_t>(p0.size()), 0, false) == h2t_steam::abi::k_EResultOK,
          "send lane 0 ok");
    check(bridge.send_lane(c1, p1.data(), static_cast<std::uint32_t>(p1.size()), 1, true) == h2t_steam::abi::k_EResultOK,
          "send lane 1 ok");
    check(bridge.send_lane(c1, p2.data(), static_cast<std::uint32_t>(p2.size()), 2, false) == h2t_steam::abi::k_EResultOK,
          "send lane 2 ok");
    check(bridge.send_lane(c1, p0.data(), static_cast<std::uint32_t>(p0.size()), 3, false) == h2t_steam::abi::k_EResultInvalidParam,
          "lane >= 3 rejected");

    check(st.sent_msgs.size() == 3, "3 lane messages sent");
    check(st.sent_msgs[0].lane == 0 && st.sent_msgs[0].flags == h2t_steam::abi::k_nSteamNetworkingSend_ReliableNoNagle && st.sent_msgs[0].payload == p0,
          "lane 0 uses ReliableNoNagle");
    check(st.sent_msgs[1].lane == 1 && st.sent_msgs[1].flags == h2t_steam::abi::k_nSteamNetworkingSend_UnreliableNoDelay && st.sent_msgs[1].payload == p1,
          "lane 1 uses UnreliableNoDelay");
    check(st.sent_msgs[2].lane == 2 && st.sent_msgs[2].flags == h2t_steam::abi::k_nSteamNetworkingSend_ReliableNoNagle && st.sent_msgs[2].payload == p2,
          "lane 2 uses ReliableNoNagle");

    // 5. EResultLimitExceeded & EResultIgnored propagation via negative SendMessages result
    st.simulate_limit_exceeded = true;
    check(bridge.send_lane(c1, p2.data(), static_cast<std::uint32_t>(p2.size()), 2, false) == h2t_steam::abi::k_EResultLimitExceeded,
          "negative SendMessages result maps back to EResultLimitExceeded");
    st.simulate_limit_exceeded = false;

    st.simulate_ignored = true;
    check(bridge.send_lane(c1, p1.data(), static_cast<std::uint32_t>(p1.size()), 1, true) == h2t_steam::abi::k_EResultIgnored,
          "negative SendMessages -k_EResultIgnored maps back to positive k_EResultIgnored (29)");
    st.simulate_ignored = false;
    check(bridge.lanes_configured(c1) && bridge.lanes_error(c1) == h2t_steam::abi::k_EResultOK,
          "healthy connection records lanes_configured=true, lanes_error=OK");

    // 6. cbPendingReliable query for Lane 2 backpressure threshold (16384)
    st.rt_pending_reliable = 4096;
    st.rt_pending_unreliable = 512;
    check(bridge.pending_reliable(c1) == 4096, "pending_reliable reads 4096");
    st.rt_pending_reliable = 20000;
    check(bridge.pending_reliable(c1) == 20000, "pending_reliable reads 20000 (>16KiB)");
    const auto info = bridge.connection_info(c1);
    check(info.ok && info.pending_reliable == 20000 && info.pending_unreliable == 512 &&
          info.lanes_configured && info.lanes_error == h2t_steam::abi::k_EResultOK,
          "connection_info exposes pending_reliable, pending_unreliable, lanes_configured and lanes_error");

    // 7. recv_messages preserves lane & flags
    st.recv_queue.push_back({c1, 1, h2t_steam::abi::k_nSteamNetworkingSend_UnreliableNoDelay, "RX_SNAP"});
    st.recv_queue.push_back({c1, 2, h2t_steam::abi::k_nSteamNetworkingSend_ReliableNoNagle, "RX_BULK"});
    const auto rcv = bridge.recv_messages(c1, 8);
    check(rcv.size() == 2, "recv 2 messages");
    check(rcv[0].lane == 1 && rcv[0].payload == "RX_SNAP", "recv lane 1 preserved");
    check(rcv[1].lane == 2 && rcv[1].payload == "RX_BULK", "recv lane 2 preserved");
    check(st.allocated == st.freed, "all allocated SteamNetworkingMessage_t freed without leak");

    bridge.shutdown();
    check(bridge.pending_reliable(c1) == -1, "pending_reliable returns -1 when offline");
    g_state = nullptr;
}

void test_configure_lanes_failure_and_no_silent_fallback() {
    MockLaneState st{};
    st.configure_lanes_result = h2t_steam::abi::k_EResultFail;
    g_state = &st;

    h2t_steam::abi::ApiTable api{};
    api.steam_user_v023 = &mock_iface;
    api.steam_networking_sockets_v013 = &mock_iface;
    api.steam_networking_utils_v004 = &mock_iface;
    api.user_logged_on = &mock_logged_on;
    api.user_get_steam_id = &mock_get_steam_id;
    api.net_connect_p2p = &mock_connect_p2p;
    api.net_accept_connection = &mock_accept;
    api.net_configure_connection_lanes = &mock_configure_lanes;
    api.net_send_message = &mock_legacy_send;
    api.net_utils_allocate_message = &mock_alloc_msg;
    api.net_send_messages = &mock_send_messages;
    api.net_get_connection_info = &mock_get_conn_info;
    api.net_get_connection_rt_status = &mock_get_rt_status;
    api.message_release = &mock_free_msg;

    h2t_steam::Bridge bridge;
    bridge.bind_custom(api);

    // 1. connect_p2p when ConfigureConnectionLanes fails -> records lanes_configured=false & lanes_error=k_EResultFail
    const auto c_fail = bridge.connect_p2p(76561198099887766ULL, 0);
    check(c_fail == 701u, "connect_p2p returns handle");
    check(!bridge.lanes_configured(c_fail), "connect_p2p records lanes_configured=false on failure");
    check(bridge.lanes_error(c_fail) == h2t_steam::abi::k_EResultFail, "connect_p2p preserves lanes_error");
    const auto info_fail = bridge.connection_info(c_fail);
    check(info_fail.ok && !info_fail.lanes_configured && info_fail.lanes_error == h2t_steam::abi::k_EResultFail,
          "connection_info reflects failed ConfigureConnectionLanes state");

    // 2. accept_connection when ConfigureConnectionLanes fails -> also records explicit failure state
    check(bridge.accept_connection(889u) == h2t_steam::abi::k_EResultOK, "accept_connection ok");
    check(!bridge.lanes_configured(889u) && bridge.lanes_error(889u) == h2t_steam::abi::k_EResultFail,
          "accept_connection records failed lane config state");

    // 3. send_lane MUST refuse with k_EResultInvalidState rather than silently degrading to single-lane net_send_message
    const std::string p1 = "SNAP_SHOULD_NOT_FALLBACK";
    check(bridge.send_lane(c_fail, p1.data(), static_cast<std::uint32_t>(p1.size()), 1, true) == h2t_steam::abi::k_EResultInvalidState,
          "send_lane returns k_EResultInvalidState when 3-Lane config failed");
    check(st.legacy_send_calls == 0 && st.sent_msgs.empty(),
          "send_lane must NEVER silently fall back to single-lane net_send_message");

    // 4. Missing multi-lane SendMessages API also refuses instead of silent fallback
    st.configure_lanes_result = h2t_steam::abi::k_EResultOK;
    api.net_send_messages = nullptr;
    bridge.bind_custom(api);
    const auto c_no_multi = bridge.connect_p2p(76561198099887766ULL, 0);
    check(bridge.lanes_configured(c_no_multi), "lanes configured before send_lane check");
    check(bridge.send_lane(c_no_multi, p1.data(), static_cast<std::uint32_t>(p1.size()), 0, false) == h2t_steam::abi::k_EResultInvalidState,
          "send_lane returns k_EResultInvalidState when net_send_messages missing");
    check(!bridge.lanes_configured(c_no_multi) && bridge.lanes_error(c_no_multi) == h2t_steam::abi::k_EResultInvalidState,
          "missing SendMessages marks lanes_configured=false with explicit error");
    check(st.legacy_send_calls == 0, "no silent fallback to net_send_message when SendMessages absent");
    check(st.allocated == st.freed, "zero leaked messages");

    bridge.shutdown();
    g_state = nullptr;
}

} // namespace

int main() {
    test_d137_three_lane_binding();
    test_configure_lanes_failure_and_no_silent_fallback();
    std::printf("OK steam_bridge_lanes_test\n");
    return 0;
}
