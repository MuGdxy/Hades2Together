#include "../native/host-input/active-sample-core.hpp"
#include "../native/host-input/known-folder-redirect.hpp"

#include <cassert>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <filesystem>
#include <string>

namespace {
void check(bool ok, const char* msg) {
    if (!ok) {
        std::fprintf(stderr, "FAIL: %s\n", msg);
        std::exit(1);
    }
}

void test_encode_buttons_and_axes() {
    using namespace h2t_active;

    // Individual combat button mappings (Xbox model-2 ordinals).
    const auto a1 = encode({0.0, 0.0, 0.0, 0.0, 1u});
    check(a1.has_value() && a1->buttons[1] == 1 && a1->buttons[0] == 0 && a1->axes[5] == 0, "Attack1 -> buttons[1]");

    const auto a2 = encode({0.0, 0.0, 0.0, 0.0, 2u});
    check(a2.has_value() && a2->buttons[2] == 1 && a2->buttons[1] == 0, "Attack2 -> buttons[2]");

    const auto a3 = encode({0.0, 0.0, 0.0, 0.0, 4u});
    check(a3.has_value() && a3->buttons[3] == 1 && a3->buttons[2] == 0, "Attack3 -> buttons[3]");

    const auto rush = encode({0.0, 0.0, 0.0, 0.0, 8u});
    check(rush.has_value() && rush->buttons[0] == 1 && rush->buttons[3] == 0, "Rush -> buttons[0]");

    const auto use = encode({0.0, 0.0, 0.0, 0.0, 16u});
    check(use.has_value() && use->buttons[5] == 1, "Use -> buttons[5]");

    const auto shout = encode({0.0, 0.0, 0.0, 0.0, 32u});
    check(shout.has_value() && shout->axes[5] == 32767 && shout->buttons[5] == 0, "Shout -> axes[5]=32767");

    // Combined 6-button mask + analog movement.
    const auto all = encode({-0.5, 0.25, 0.0, 0.0, 63u});
    check(all.has_value(), "combined mask 63 accepted");
    check(all->axes[0] == static_cast<std::int16_t>(std::lround(-0.5 * 32767.0)), "axes[0] scaled");
    check(all->axes[1] == static_cast<std::int16_t>(std::lround(0.25 * 32767.0)), "axes[1] scaled");
    check(all->buttons[0] == 1 && all->buttons[1] == 1 && all->buttons[2] == 1 &&
          all->buttons[3] == 1 && all->buttons[5] == 1 && all->axes[5] == 32767,
          "all 6 buttons encoded simultaneously");

    // Menu bits (Select=64, Cancel=128) and nonzero aim_x/aim_y must be rejected.
    check(!encode({0.0, 0.0, 0.0, 0.0, 64u}).has_value(), "Select bit 64 rejected");
    check(!encode({0.0, 0.0, 0.0, 0.0, 128u}).has_value(), "Cancel bit 128 rejected");
    check(!encode({0.0, 0.0, 0.5, 0.0, 0u}).has_value(), "nonzero aim_x rejected");
    check(!encode({1.1, 0.0, 0.0, 0.0, 0u}).has_value(), "out-of-range x rejected");
}

void test_adapter_primary_and_guest_lanes() {
    using namespace h2t_active;
    const unsigned tid = 42u;

    // Guest lane 1: Rush + Attack3 + Shout allowed, Use rejected.
    Owner guest_owner{0x1000, 0x2000, 0x3000, 0x4000, 0x5000, 0x6000, 0x7000, 101, 1, 1, 1, 1, 2, 7};
    Proof guest_proof{guest_owner, 2, true, true, true, false};
    check(guest_proof.valid(), "guest proof valid");

    Adapter guest;
    check(guest.bind(tid, guest_proof), "guest bind");
    check(guest.connect(tid, 1), "guest connect");
    check(guest.app_begin(tid, app_return), "guest neutral begin");
    check(guest.post_drain(tid, app_return, 100, guest_proof), "guest neutral post_drain");
    check(guest.pad_begin(tid, sampler_return, guest_owner), "guest neutral pad_begin");
    for (unsigned ord = 0; ord < 20; ++ord) {
        const Addr ret = ord < 6 ? sampler_return : buttons_return;
        check(guest.after_read(tid, ret, ord, 0) == 0, "guest neutral read");
    }
    guest.app_end(tid);
    check(guest.observe_neutral(tid, 1, guest_proof, 1, true), "guest observe_neutral");
    check(guest.active_session(tid), "guest active_session");

    // Use (16) must be refused on guest lane 1; Attack1|Attack2|Attack3|Rush|Shout (47) must succeed.
    check(!guest.submit(tid, 1, 1, 110, {0.0, 0.0, 0.0, 0.0, 16u}, guest_proof), "guest refuses Use");
    check(guest.submit(tid, 1, 1, 110, {0.5, -0.5, 0.0, 0.0, 47u}, guest_proof), "guest accepts 47u");

    check(guest.app_begin(tid, app_return), "guest active begin");
    check(guest.post_drain(tid, app_return, 120, guest_proof), "guest active post_drain");
    check(guest.pad_begin(tid, sampler_return, guest_owner), "guest active pad_begin");
    std::uint64_t a5 = 0, b0 = 0, b3 = 0;
    for (unsigned ord = 0; ord < 20; ++ord) {
        const Addr ret = ord < 6 ? sampler_return : buttons_return;
        const auto val = guest.after_read(tid, ret, ord, 0);
        if (ord == 5) a5 = val;
        if (ord == 6) b0 = val;
        if (ord == 9) b3 = val;
    }
    guest.app_end(tid);
    check(a5 == 32767 && b0 == 1 && b3 == 1, "guest injected RT=32767, Rush=b0, Attack3=b3");
    check(guest.audit(tid).applied_sequence == 1, "guest applied_sequence == 1");
}

void test_filter_stick() {
    using namespace h2t_active;
    const auto dead = filter_stick(0.10, -0.10, 0.20, false);
    check(!dead.active && dead.x == 0.0 && dead.y == 0.0, "inside deadzone zeroed");

    const auto analog = filter_stick(0.35, -0.25, 0.20, false);
    check(analog.active && std::abs(analog.x - 0.35) < 1e-9 && std::abs(analog.y + 0.25) < 1e-9,
          "analog magnitude preserved outside deadzone");

    const auto clamped = filter_stick(1.0, 1.0, 0.20, false);
    check(clamped.active && std::abs(std::hypot(clamped.x, clamped.y) - 1.0) < 1e-9,
          "diagonal stick clamped to unit circle");

    const auto aim = filter_stick(0.30, 0.40, 0.20, true);
    check(aim.active && std::abs(aim.x - 0.6) < 1e-9 && std::abs(aim.y - 0.8) < 1e-9,
          "aim stick normalized to unit vector");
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
    test_encode_buttons_and_axes();
    test_adapter_primary_and_guest_lanes();
    test_filter_stick();
    test_known_folder_redirect();
    std::printf("OK native_input_core (4 suites)\n");
    return 0;
}
