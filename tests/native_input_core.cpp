#define H2T_PLAYERS_OFFLINE_TEST 1
#include "../native/host-input/secondary-owner.hpp"
#include "../native/host-input/known-folder-redirect.hpp"

#include <array>
#include <cassert>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <string>

namespace {
void check(bool ok, const char* msg) {
    if (!ok) {
        std::fprintf(stderr, "FAIL: %s\n", msg);
        std::exit(1);
    }
}

using h2t_players::Addr;

// Minimal memory layouts matching pinned Steam v1.143476 offsets read by player-slots.hpp.
struct alignas(8) MockPlayer {
    std::uint8_t bytes[0xb8]{};

    void set_controller(std::uint8_t idx) noexcept { bytes[3] = idx; }
    void set_unit(Addr unit) noexcept { std::memcpy(bytes + 0x18, &unit, sizeof(unit)); }
    Addr unit() const noexcept {
        Addr out{};
        std::memcpy(&out, bytes + 0x18, sizeof(out));
        return out;
    }
};

struct alignas(8) MockPlayerUnit {
    std::uint8_t bytes[0x680]{};

    void init(Addr vtable, int id, Addr owner_player) noexcept {
        std::memcpy(bytes + 0x00, &vtable, sizeof(vtable));
        std::memcpy(bytes + 0x48, &id, sizeof(id));
        std::memcpy(bytes + 0x658, &owner_player, sizeof(owner_player));
    }
};

struct alignas(8) MockPlayerManager {
    // +0x00: handlers begin (NULL in pad-less / headless environment!)
    Addr handlers_begin{0};
    // +0x08: handlers end (NULL)
    Addr handlers_end{0};
    // +0x10: handlers capacity (NULL)
    Addr handlers_cap{0};
    // +0x18: players begin
    Addr players_begin{0};
    // +0x20: players end
    Addr players_end{0};
    // +0x28: players capacity
    Addr players_cap{0};
};

struct PadlessWorldFixture {
    std::uint8_t world_storage[64]{};
    MockPlayerManager manager{};
    std::array<Addr, h2t_players::playable_lanes> player_vec{};
    Addr world_ptr{};
    Addr manager_ptr{};
    Addr vtable_token{0x1404ef178ull};

    MockPlayer host_player{};
    MockPlayerUnit host_unit{};

    static void mock_resize(Addr vec_addr, size_t new_size) noexcept {
        auto* vec = reinterpret_cast<Addr*>(vec_addr);
        const Addr begin = vec[0];
        const Addr cap = vec[2];
        const Addr next_end = begin + new_size * sizeof(Addr);
        if (begin && next_end <= cap) {
            const Addr old_end = vec[1];
            if (next_end > old_end) {
                std::memset(reinterpret_cast<void*>(old_end), 0, next_end - old_end);
            }
            vec[1] = next_end;
        }
    }

    PadlessWorldFixture(unsigned initial_size = 2, bool reserve_four = true) {
        world_ptr = reinterpret_cast<Addr>(world_storage);
        manager_ptr = reinterpret_cast<Addr>(&manager);

        const Addr vec_begin = reinterpret_cast<Addr>(player_vec.data());
        manager.handlers_begin = 0; // Zero physical/virtual gamepads!
        manager.handlers_end = 0;
        manager.handlers_cap = 0;
        manager.players_begin = vec_begin;
        manager.players_end = vec_begin + initial_size * sizeof(Addr);
        manager.players_cap = vec_begin + (reserve_four ? h2t_players::playable_lanes : initial_size) * sizeof(Addr);

        host_player.set_controller(0);
        host_unit.init(vtable_token, 100, reinterpret_cast<Addr>(&host_player));
        host_player.set_unit(reinterpret_cast<Addr>(&host_unit));
        player_vec[0] = reinterpret_cast<Addr>(&host_player);

        h2t_players::reserved_players = reserve_four ? vec_begin : Addr{0};
        auto& ov = h2t_players::runtime_overrides();
        ov.world_ptr_addr = reinterpret_cast<Addr>(&world_ptr);
        ov.manager_ptr_addr = reinterpret_cast<Addr>(&manager_ptr);
        ov.player_unit_vtable = vtable_token;
        ov.resize_fn = &mock_resize;
    }

    ~PadlessWorldFixture() {
        h2t_players::runtime_overrides() = {};
        h2t_players::reserved_players = 0;
    }
};

void test_padless_slots_2_to_4_and_dynamic_ensure() {
    using namespace h2t_players;
    PadlessWorldFixture fx(/*initial_size=*/2, /*reserve_four=*/true);

    const auto slots = Slots::current();
    check(slots.has_value(), "Slots::current succeeds with 0 handlers (pad-less)");
    check(slots->handlers == Addr{0}, "handlers vector is null in pad-less mode");
    check(slots->size() == 2u, "initial stock logical size is 2");
    check(slots->capacity() == 4u, "reserved capacity is 4 seats");

    const auto host = slots->primary(100);
    check(host.has_value(), "primary(100) succeeds without InputHandler");
    check(host->world == fx.world_ptr && host->player == reinterpret_cast<Addr>(&fx.host_player) &&
          host->unit == reinterpret_cast<Addr>(&fx.host_unit) && host->handler == Addr{0},
          "primary Owner matches pad-less host");
    check(!slots->primary(999).has_value(), "primary rejects mismatched hero ID");
    check(!slots->primary(0).has_value(), "primary rejects non-positive hero ID");

    // Grow dynamically from 2 -> 3 -> 4 seats, refuse lane 4 (5th seat).
    check(slots->ensure(1), "ensure(1) already within size 2");
    check(slots->ensure(2) && slots->size() == 3u, "ensure(2) expands mPlayers to 3 seats");
    check(slots->ensure(3) && slots->size() == 4u, "ensure(3) expands mPlayers to 4 seats");
    check(!slots->ensure(4) && slots->size() == 4u, "ensure(4) refused beyond 4 playable lanes");
}

void test_padless_secondary_slots_publish_isolation_and_reconnect() {
    using namespace h2t_players;
    PadlessWorldFixture fx(/*initial_size=*/2, /*reserve_four=*/true);

    const auto slots = Slots::current();
    check(slots.has_value() && slots->ensure(3), "expand slots to 4 playable seats");
    const auto host = slots->primary(100);
    check(host.has_value(), "host primary valid");

    // Prepare 3 independent pad-less secondary seats (lanes 1, 2, 3 -> total 4 PlayerUnits).
    std::array<MockPlayer, 3> guest_players{};
    std::array<MockPlayerUnit, 3> guest_units{};
    std::array<Owner, 3> guest_owners{};
    const std::array<int, 3> guest_ids{201, 202, 203};

    for (unsigned i = 0; i < 3; ++i) {
        guest_players[i].set_controller(parked_controller); // parked on retail sentinel lane 4
        guest_units[i].init(fx.vtable_token, guest_ids[i], reinterpret_cast<Addr>(&guest_players[i]));
        guest_owners[i] = Owner{
            fx.world_ptr,
            reinterpret_cast<Addr>(&guest_players[i]),
            reinterpret_cast<Addr>(&guest_units[i]),
            Addr{0}, // pad-less: zero InputHandler
        };
    }

    SecondarySlot slot1(1), slot2(2), slot3(3);
    check(slot1.accepts(*slots, *host) && slot2.accepts(*slots, *host) && slot3.accepts(*slots, *host),
          "vacant lanes 1..3 accept before publish");

    // Negative guards: reject non-zero handler, wrong controller index, host lane, duplicate ID.
    {
        Owner bad_handler = guest_owners[0];
        bad_handler.handler = 0xdeadbeefull;
        check(slot1.publish(1, 100, *host, guest_ids[0], bad_handler) == SecondarySlot::Publication::refused,
              "refuse secondary seat with non-zero gamepad InputHandler");

        guest_players[0].set_controller(1); // attempting to bind physical lane 1 instead of parked 4
        check(slot1.publish(1, 100, *host, guest_ids[0], guest_owners[0]) == SecondarySlot::Publication::refused,
              "refuse secondary seat not parked on controller sentinel 4");
        guest_players[0].set_controller(parked_controller);

        SecondarySlot host_lane(0);
        check(host_lane.publish(1, 100, *host, guest_ids[0], guest_owners[0]) == SecondarySlot::Publication::refused,
              "refuse overwriting host lane 0");

        SecondarySlot oob_lane(4);
        check(oob_lane.publish(1, 100, *host, guest_ids[0], guest_owners[0]) == SecondarySlot::Publication::refused,
              "refuse out-of-bounds lane 4");

        check(slot1.publish(1, 100, *host, 100, guest_owners[0]) == SecondarySlot::Publication::refused,
              "refuse guest unit ID colliding with host");
    }

    // Publish all 3 secondary seats simultaneously (total 4 active seats, 0 gamepads).
    check(slot1.publish(10, 100, *host, guest_ids[0], guest_owners[0]) == SecondarySlot::Publication::published,
          "publish seat 2 (lane 1) pad-less");
    check(slot2.publish(20, 100, *host, guest_ids[1], guest_owners[1]) == SecondarySlot::Publication::published,
          "publish seat 3 (lane 2) pad-less");
    check(slot3.publish(30, 100, *host, guest_ids[2], guest_owners[2]) == SecondarySlot::Publication::published,
          "publish seat 4 (lane 3) pad-less");

    check(fx.player_vec[1] == reinterpret_cast<Addr>(&guest_players[0]) &&
          fx.player_vec[2] == reinterpret_cast<Addr>(&guest_players[1]) &&
          fx.player_vec[3] == reinterpret_cast<Addr>(&guest_players[2]),
          "mPlayers[1..3] populated atomically");
    check(guest_players[0].unit() == reinterpret_cast<Addr>(&guest_units[0]) &&
          guest_players[1].unit() == reinterpret_cast<Addr>(&guest_units[1]) &&
          guest_players[2].unit() == reinterpret_cast<Addr>(&guest_units[2]),
          "Player->Unit links established for all 3 secondary seats");
    check(slot1.accepts(*slots, *host) && slot2.accepts(*slots, *host) && slot3.accepts(*slots, *host),
          "all 3 published pad-less slots pass invariant audit");

    // Reconnect / recycle lane 2 while lanes 1 and 3 stay online.
    check(!slot2.unpublish(19), "unpublish rejects stale generation");
    check(slot2.unpublish(20), "unpublish lane 2 with matching generation");
    check(fx.player_vec[2] == Addr{0} && guest_players[1].unit() == Addr{0},
          "lane 2 cleared cleanly on unpublish");
    check(!slot2.is_published() && slot1.is_published() && slot3.is_published(),
          "lanes 1 and 3 unaffected by lane 2 disconnect");

    MockPlayer reconnected_player{};
    MockPlayerUnit reconnected_unit{};
    reconnected_player.set_controller(parked_controller);
    reconnected_unit.init(fx.vtable_token, 204, reinterpret_cast<Addr>(&reconnected_player));
    const Owner reconnected_owner{
        fx.world_ptr,
        reinterpret_cast<Addr>(&reconnected_player),
        reinterpret_cast<Addr>(&reconnected_unit),
        Addr{0},
    };
    check(slot2.publish(20, 100, *host, 204, reconnected_owner) == SecondarySlot::Publication::refused,
          "reconnect rejects non-increasing generation");
    check(slot2.publish(21, 100, *host, 204, reconnected_owner) == SecondarySlot::Publication::published,
          "reconnect publishes cleanly with incremented generation");
    check(slot2.unit_id() == 204 && fx.player_vec[2] == reinterpret_cast<Addr>(&reconnected_player),
          "reconnected seat bound to lane 2");

    // Teardown all secondary lanes cleanly; host on lane 0 remains intact.
    check(slot1.unpublish(10) && slot2.unpublish(21) && slot3.unpublish(30),
          "all secondary lanes unpublish cleanly");
    check(fx.player_vec[0] == reinterpret_cast<Addr>(&fx.host_player) &&
          fx.player_vec[1] == Addr{0} && fx.player_vec[2] == Addr{0} && fx.player_vec[3] == Addr{0},
          "host untouched, all secondary lanes vacated");
}

void test_room_guest_lane_claim_and_recycle_for_4_seats() {
    using namespace h2t_players;
    for (auto& slot : RoomGuest::rooms()) slot.reset();

    // Host seat 1 and invalid seat 0 cannot claim secondary lanes.
    check(claim_guest(0, 4) == nullptr, "seat 0 rejected");
    check(claim_guest(1, 4) == nullptr, "host seat 1 rejected");

    // Claim 3 secondary seats for 4-player session (lanes 1, 2, 3).
    auto* g2 = claim_guest(2, 4);
    auto* g3 = claim_guest(3, 4);
    auto* g4 = claim_guest(4, 4);
    check(g2 && g2->lane() == 1u && g2->seat() == 2u && g2->reusable(), "seat 2 claims lane 1");
    check(g3 && g3->lane() == 2u && g3->seat() == 3u && g3->reusable(), "seat 3 claims lane 2");
    check(g4 && g4->lane() == 3u && g4->seat() == 4u && g4->reusable(), "seat 4 claims lane 3");
    check(claim_guest(2, 4) == g2, "idempotent claim returns existing seat");
    check(claim_guest(5, 4) == nullptr, "5th player refused when all 3 secondary lanes occupied");

    // Disconnect seat 3 and recycle its lane for a new/reconnecting seat 5.
    check(release_guest_lane(3), "release reusable seat 3 frees lane 2");
    check(guest_for(3) == nullptr, "seat 3 removed from registry");
    auto* g5 = claim_guest(5, 4);
    check(g5 && g5->lane() == 2u && g5->seat() == 5u, "seat 5 reuses vacated lane 2");

    // Cleanup and verify reduced capacity (stock 2-seat table without reserve).
    check(release_guest_lane(2) && release_guest_lane(5) && release_guest_lane(4), "cleanup all lanes");
    auto* cap2_a = claim_guest(2, 2);
    check(cap2_a && cap2_a->lane() == 1u, "capacity=2 allows lane 1");
    check(claim_guest(3, 2) == nullptr, "capacity=2 blocks lane 2");
    check(release_guest_lane(2), "cleanup cap2 lane");
}

void test_private_player_rumble_validation() {
    using namespace h2t_players;
    check(valid_rumble({0, 0, 0}), "empty rumble vector valid");
    check(valid_rumble({0x1000, 0x1000, 0x1020}), "aligned reserved rumble vector valid");
    check(valid_rumble({0x1000, 0x1010, 0x1020}), "16-byte entry stride valid");
    check(!valid_rumble({0, 0, 0x10}), "null begin with non-zero capacity rejected");
    check(!valid_rumble({0x1004, 0x1004, 0x1014}), "misaligned begin rejected");
    check(!valid_rumble({0x1000, 0x1008, 0x1020}), "non-2*Addr entry stride rejected");
    check(!valid_rumble({0x1020, 0x1010, 0x1030}), "begin > end rejected");
}

HRESULT WINAPI dummy_fallback(const GUID&, DWORD, HANDLE, PWSTR* out) {
    if (!out) return E_INVALIDARG;
    const wchar_t kDoc[] = L"C:\\DummyDocuments";
    auto* buf = static_cast<wchar_t*>(CoTaskMemAlloc(sizeof(kDoc)));
    if (!buf) return E_OUTOFMEMORY;
    std::memcpy(buf, kDoc, sizeof(kDoc));
    *out = buf;
    return S_OK;
}

void test_known_folder_redirect() {
    using namespace h2t_saved_games;
    State st{};
    check(!configure_from_path(st, L""), "empty path refused");
    check(!configure_from_path(st, L"relative\\saved"), "relative path refused");

    wchar_t temp_buf[MAX_PATH]{};
    const DWORD n = GetTempPathW(MAX_PATH, temp_buf);
    check(n > 0 && n < MAX_PATH, "GetTempPathW");
    const std::filesystem::path target = std::filesystem::path(temp_buf) / L"h2t_native_core_test_saved_games";
    std::error_code ec;
    std::filesystem::remove_all(target, ec);

    check(configure_from_path(st, target.wstring()), "valid absolute path accepted");
    check(st.active && std::filesystem::is_directory(target) && std::filesystem::is_directory(target / L"Hades II"),
          "target and Hades II subdirectory created");

    PWSTR out = nullptr;
    const HRESULT hr = intercept_known_folder(st, kFolderIdSavedGames, kKnownFolderFlagCreate, nullptr, &out, dummy_fallback);
    check(hr == S_OK && out != nullptr, "FOLDERID_SavedGames intercepted");
    check(std::wstring(out) == st.wide_path, "returned wide path matches configured path");
    CoTaskMemFree(out);
    check(st.hits.load() == 1 && st.passthrough.load() == 0, "hits incremented, passthrough untouched");

    // Non-SavedGames GUID (e.g. Documents) passes through to fallback.
    constexpr GUID kOther{0xFDD39AD0u, 0x238Fu, 0x46AFu, {0xADu, 0xB4u, 0x6Cu, 0x85u, 0x48u, 0x03u, 0x69u, 0xC7u}};
    PWSTR doc_out = nullptr;
    const HRESULT hr2 = intercept_known_folder(st, kOther, 0, nullptr, &doc_out, dummy_fallback);
    check(hr2 == S_OK && doc_out != nullptr && std::wstring(doc_out) == L"C:\\DummyDocuments", "other GUID passed through");
    CoTaskMemFree(doc_out);
    check(st.hits.load() == 1 && st.passthrough.load() == 1, "passthrough incremented");

    std::filesystem::remove_all(target, ec);
}
} // namespace

int main() {
    test_padless_slots_2_to_4_and_dynamic_ensure();
    test_padless_secondary_slots_publish_isolation_and_reconnect();
    test_room_guest_lane_claim_and_recycle_for_4_seats();
    test_private_player_rumble_validation();
    test_known_folder_redirect();
    std::printf("OK native_input_core (5 suites: pad-less 2-4 slots, publish/reconnect, lane recycle, rumble, known-folder)\n");
    return 0;
}
