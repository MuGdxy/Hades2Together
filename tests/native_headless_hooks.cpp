#include "../native/headless/headless_hooks.hpp"

#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <map>
#include <stdexcept>
#include <string>
#include <vector>

namespace {

void check(bool ok, const char* msg) {
    if (!ok) {
        std::fprintf(stderr, "FAIL: %s\n", msg);
        std::exit(1);
    }
}

h2t_headless::EnvLookupFn make_env(std::map<std::string, std::string> kv) {
    return [map = std::move(kv)](std::string_view key) -> std::optional<std::string> {
        const auto it = map.find(std::string(key));
        if (it == map.end()) {
            return std::nullopt;
        }
        return it->second;
    };
}

void test_config_default_and_overrides() {
    using namespace h2t_headless;

    // 1. Empty env: 100% disabled, zero side effects.
    const Config def = parse_config(make_env({}));
    check(!def.master_enabled && !def.explicitly_disabled, "default master disabled");
    check(!def.any_hook_enabled(), "default any_hook_enabled is false");
    check(def.hook_flags() == 0u, "default hook_flags is 0");
    check(def.target_fps == 60u, "default target_fps is 60");
    check(def.instance_id.empty(), "default instance_id is empty");

    // 2. Master H2T_HEADLESS=1 enables H1-H5, fine-grained switches can disable individually.
    const Config master = parse_config(make_env({
        {"H2T_HEADLESS", "1"},
        {"H2T_HEADLESS_NULL_TEXTURE", "0"},
        {"H2T_INSTANCE_ID", "room_07.alpha-1"},
        {"H2T_HEADLESS_TARGET_FPS", "90"},
    }));
    check(master.master_enabled, "master enabled");
    check(master.allow_warp && master.no_minimize_pause && master.app_update_pump && master.null_render,
          "H1-H4 enabled by master");
    check(!master.null_texture, "H5 individually overridden to 0");
    check(master.mutex_isolation && master.instance_id == "room_07.alpha-1", "H6 enabled with valid instance_id");
    check(master.target_fps == 90u && !master.target_fps_clamped, "target_fps parsed to 90");
    check(master.hook_flags() == (kFlagAllowWarp | kFlagNoMinimizePause | kFlagAppUpdatePump |
                                  kFlagNullRender | kFlagMutexIsolation),
          "hook_flags bitmask matches H1-H4 + H6");

    // 3. Explicit kill-switch H2T_HEADLESS=0 disables H1-H5 even if sub-vars are set.
    const Config killed = parse_config(make_env({
        {"H2T_HEADLESS", "0"},
        {"H2T_HEADLESS_ALLOW_WARP", "1"},
        {"H2T_HEADLESS_NULL_RENDER", "true"},
    }));
    check(killed.explicitly_disabled, "kill-switch flag set");
    check(!killed.allow_warp && !killed.null_render && !killed.any_hook_enabled(),
          "kill-switch disables all H1-H5");

    // 4. Targeted single-hook probe without master switch.
    const Config warp_only = parse_config(make_env({
        {"H2T_HEADLESS_ALLOW_WARP", "true"},
    }));
    check(!warp_only.master_enabled && warp_only.allow_warp, "H1 enabled standalone");
    check(!warp_only.null_render && !warp_only.null_texture && !warp_only.mutex_isolation, "other hooks off");

    // 5. Validation: invalid instance id and out-of-range FPS.
    const Config bad = parse_config(make_env({
        {"H2T_INSTANCE_ID", "bad\\slash space"},
        {"H2T_HEADLESS_TARGET_FPS", "9999"},
    }));
    check(!bad.mutex_isolation && bad.invalid_instance_id && bad.instance_id.empty(),
          "invalid instance id rejected");
    check(bad.target_fps == kMaxTargetFps && bad.target_fps_clamped, "target_fps clamped to 360");

    const Config low_fps = parse_config(make_env({{"H2T_HEADLESS_TARGET_FPS", "0"}}));
    check(low_fps.target_fps == kMinTargetFps && low_fps.target_fps_clamped, "target_fps=0 clamped to 1");
}

void test_h1_software_adapter_filter() {
    using namespace h2t_headless;

    // Passthrough when disabled.
    State st_off{};
    st_off.configure(parse_config(make_env({})));
    const std::uint32_t raw_flags = targets::kDxgiAdapterFlagSoftware | 0x1u; // SOFTWARE | REMOTE
    check(filter_adapter_flags(st_off, raw_flags) == raw_flags, "H1 disabled preserves SOFTWARE flag");
    check(st_off.metrics.snapshot().h1_passthrough == 1u, "H1 passthrough counted");

    // Enabled: strips SOFTWARE (0x2), preserves REMOTE (0x1).
    State st_on{};
    st_on.configure(parse_config(make_env({{"H2T_HEADLESS_ALLOW_WARP", "1"}})));
    check(filter_adapter_flags(st_on, raw_flags) == 0x1u, "H1 strips SOFTWARE while preserving other bits");
    check(filter_adapter_flags(st_on, 0u) == 0u, "H1 hardware adapter (0) stays 0");
    const auto m = st_on.metrics.snapshot();
    check(m.h1_software_flags_cleared == 1u && m.h1_passthrough == 1u, "H1 metrics accurate");

#ifdef _WIN32
    // Verify DXGI_ADAPTER_DESC1 interceptor wrapper end-to-end.
    DXGI_ADAPTER_DESC1 desc{};
    auto fake_get_desc1 = [](IDXGIAdapter1*, DXGI_ADAPTER_DESC1* out) -> HRESULT {
        out->VendorId = 0x1414u; // Microsoft WARP
        out->DeviceId = 0x008Cu;
        out->Flags = DXGI_ADAPTER_FLAG_SOFTWARE | DXGI_ADAPTER_FLAG_REMOTE;
        return S_OK;
    };
    const HRESULT hr = intercept_get_desc1(st_on, nullptr, &desc, +fake_get_desc1);
    check(hr == S_OK, "H1 intercept_get_desc1 returns S_OK");
    check((desc.Flags & DXGI_ADAPTER_FLAG_SOFTWARE) == 0u, "H1 clears DXGI_ADAPTER_FLAG_SOFTWARE on WARP");
    check((desc.Flags & DXGI_ADAPTER_FLAG_REMOTE) != 0u, "H1 preserves unrelated DXGI flags");
#endif
}

void test_h2_minimized_unfreeze() {
    using namespace h2t_headless;

    // Disabled: respects gWindowDesc->minimized (Red Line 1 retail behavior).
    State st_off{};
    st_off.configure(parse_config(make_env({})));
    std::uint8_t min_flag = 1u;
    check(should_pause_for_minimized(st_off, &min_flag, true), "H2 disabled pauses when minimized");
    check(min_flag == 1u, "H2 disabled does not mutate gWindowDesc->minimized");

    // Enabled: clears gWindowDesc->minimized (+0x40) and never pauses.
    State st_on{};
    st_on.configure(parse_config(make_env({{"H2T_HEADLESS_NO_MINIMIZE_PAUSE", "1"}})));
    min_flag = 1u;
    check(!should_pause_for_minimized(st_on, &min_flag, true), "H2 enabled never pauses on minimized/SW_HIDE");
    check(min_flag == 0u, "H2 enabled clears gWindowDesc->minimized");
    check(st_on.metrics.snapshot().h2_minimized_suppressed == 1u, "H2 suppression counted");
}

void test_h3_app_update_pump() {
    using namespace h2t_headless;

    State st{};
    int calls = 0;
    double last_dt = 0.0;

    // Disabled: callback registered but never invoked (preserves add_always_draw_imgui compatibility).
    st.configure(parse_config(make_env({})));
    register_update_callback(st, [&](double dt) {
        ++calls;
        last_dt = dt;
    });
    check(!on_app_update(st, 0.016), "H3 disabled does not invoke pump");
    check(calls == 0 && st.metrics.snapshot().h3_passthrough == 1u, "H3 disabled passthrough counted");

    // Enabled: invokes callback, guards against re-entrancy, isolates exceptions.
    st.configure(parse_config(make_env({{"H2T_HEADLESS_APP_UPDATE_PUMP", "1"}})));
    const auto gen1 = register_update_callback(st, [&](double dt) {
        ++calls;
        last_dt = dt;
        // Nested re-entrant tick must be rejected cleanly.
        const bool nested = on_app_update(st, dt);
        check(!nested, "H3 blocks re-entrant pump invocation");
    });
    check(gen1 >= 1u, "H3 generation incremented");
    check(on_app_update(st, 0.0166), "H3 invokes registered callback");
    check(calls == 1 && last_dt == 0.0166, "H3 delivered dt");
    check(st.metrics.snapshot().h3_reentrant_skipped == 1u, "H3 counted re-entrant skip");

    // Exception safety & hot-reload replacement.
    register_update_callback(st, [](double) { throw std::runtime_error("lua error"); });
    check(!on_app_update(st, 0.016), "H3 catches callback exception safely");
    check(st.metrics.snapshot().h3_callback_errors == 1u, "H3 counted callback error");

    clear_update_callback(st);
    check(!on_app_update(st, 0.016), "H3 cleared callback does not fire");
}

void test_h4_null_render_preserves_entity_cmd_buffer() {
    using namespace h2t_headless;

    // Simulate Red Line 2: App::Draw executes EntityCommandBuffer::RunCommands BEFORE
    // RenderCommands::Run consumes the render command ring.
    int entity_commands_executed = 0;
    int d3d12_draws = 0;
    int deferred_releases = 0;
    std::uint64_t read_cursor = 10u;
    std::uint64_t write_cursor = 25u;

    auto simulate_app_draw = [&](State& st) {
        // Red Line 2: EntityCommandBuffer::RunCommands ALWAYS runs inside App::Draw (0x63EE5).
        ++entity_commands_executed;
        RenderCommandRing ring{
            &read_cursor,
            &write_cursor,
            [&]() { ++deferred_releases; }
        };
        intercept_render_commands_run(st, ring, [&]() {
            ++d3d12_draws;
            read_cursor = write_cursor;
        });
    };

    // Disabled: runs D3D12 draw path.
    State st_off{};
    st_off.configure(parse_config(make_env({})));
    simulate_app_draw(st_off);
    check(entity_commands_executed == 1 && d3d12_draws == 1 && read_cursor == 25u,
          "H4 disabled runs original RenderCommands::Run");

    // Enabled: EntityCommandBuffer STILL runs, D3D12 draws skipped, ring drained, deferred release invoked.
    State st_on{};
    st_on.configure(parse_config(make_env({
        {"H2T_HEADLESS_NULL_RENDER", "1"},
        {"H2T_HEADLESS_TARGET_FPS", "60"},
    })));
    write_cursor = 40u;
    simulate_app_draw(st_on);
    check(entity_commands_executed == 2, "Red Line 2: EntityCommandBuffer::RunCommands still ran");
    check(d3d12_draws == 1, "H4 skipped D3D12 draw calls");
    check(read_cursor == 40u, "H4 advanced READ cursor to WRITE");
    check(deferred_releases == 1, "H4 flushed deferred destructions");
    const auto m4 = st_on.metrics.snapshot();
    check(m4.h4_frames_skipped == 1u && m4.h4_commands_drained == 15u && m4.h4_deferred_releases == 1u,
          "H4 ring drain metrics accurate");

    // Deterministic pacing test for CmdRecord_EndFrame (fake monotonic clock, zero real sleep).
    std::uint64_t fake_clock_us = 1000000ull;
    std::vector<std::uint64_t> sleeps;
    int orig_presents = 0;
    auto fake_now = [&]() { return fake_clock_us; };
    auto fake_sleep = [&](std::uint64_t us) {
        sleeps.push_back(us);
        fake_clock_us += us;
    };

    // Frame 1 initializes deadline (+16666 us), sleeps 0.
    check(intercept_cmd_record_end_frame(st_on, [&]() { ++orig_presents; }, fake_now, fake_sleep),
          "H4 skips Present frame 1");
    check(orig_presents == 0 && sleeps.empty(), "H4 frame 1 no Present, initializes pacer");

    // Frame 2 arrives 2000 us later -> sleeps remaining 14666 us for exact 60 Hz pacing.
    fake_clock_us += 2000ull;
    check(intercept_cmd_record_end_frame(st_on, [&]() { ++orig_presents; }, fake_now, fake_sleep),
          "H4 skips Present frame 2");
    check(orig_presents == 0 && sleeps.size() == 1u && sleeps[0] == 14666ull,
          "H4 sleeps exact remainder to maintain 60 Hz");
    check(st_on.metrics.snapshot().h4_presents_skipped == 2u &&
          st_on.metrics.snapshot().h4_sleep_microseconds == 14666ull,
          "H4 pacing metrics recorded");
}

void test_h5_null_texture_preserves_manifest() {
    using namespace h2t_headless;

    State st_off{};
    st_off.configure(parse_config(make_env({})));
    int orig_pkg_calls = 0;
    int orig_tex_calls = 0;
    std::uint64_t h_off = 0u;
    check(intercept_load_package(
              st_off, "BiomeF", true,
              [](const char*) { return true; },
              [&](const char*) { ++orig_pkg_calls; return true; }),
          "H5 disabled calls orig LoadPackage");
    check(intercept_read_texture_2d(
              st_off, TextureRequest{"Atlas01", 2048, 2048, 16ull * 1024 * 1024}, &h_off,
              [&](const TextureRequest&, std::uint64_t* out) { ++orig_tex_calls; *out = 0x1234u; return true; }),
          "H5 disabled calls orig ReadTexture2D");
    check(orig_pkg_calls == 1 && orig_tex_calls == 1 && h_off == 0x1234u, "H5 disabled 100% passthrough");

    // Enabled: LoadManifest runs EVEN when .pkg is deleted (L2 slimmed Content/Packages).
    State st_on{};
    st_on.configure(parse_config(make_env({{"H2T_HEADLESS_NULL_TEXTURE", "1"}})));
    int manifest_calls = 0;
    check(intercept_load_package(
              st_on, "BiomeF", /*pkg_file_exists=*/false,
              [&](const char* name) {
                  check(std::strcmp(name, "BiomeF") == 0, "manifest package name preserved");
                  ++manifest_calls;
                  return true;
              },
              [&](const char*) { ++orig_pkg_calls; return false; }),
          "H5 enabled preserves LoadManifest when .pkg absent");
    check(manifest_calls == 1 && orig_pkg_calls == 1, "LoadManifest called without failing on missing .pkg");

    // Repeated ReadTexture2D calls all bind the exact same shared 1x1 placeholder texture.
    std::uint64_t h1 = 0u, h2 = 0u;
    const std::uint64_t tex_bytes = 512ull * 1024 * 1024; // 512 MB each
    check(intercept_read_texture_2d(st_on, TextureRequest{"TexA", 4096, 4096, tex_bytes}, &h1, nullptr),
          "H5 stubs texture A");
    check(intercept_read_texture_2d(st_on, TextureRequest{"TexB", 4096, 4096, tex_bytes}, &h2, nullptr),
          "H5 stubs texture B");
    check(h1 != 0u && h1 == h2, "H5 shares single 1x1 placeholder handle across all textures");
    const auto m5 = st_on.metrics.snapshot();
    check(m5.h5_manifests_preserved == 1u && m5.h5_textures_stubbed == 2u && m5.h5_bytes_saved == tex_bytes * 2u,
          "H5 metrics track manifests, stubbed textures, and VRAM bytes saved");
}

void test_h6_mutex_isolation() {
    using namespace h2t_headless;

    // Disabled: 100% passthrough.
    State st_off{};
    st_off.configure(parse_config(make_env({})));
    std::string buf;
    const char* p_off = rewrite_mutex_name(st_off, targets::kRetailMutexName, buf);
    check(p_off == targets::kRetailMutexName && std::strcmp(p_off, "Local\\sg_Hades II") == 0,
          "H6 disabled leaves retail mutex untouched");

    // Enabled: rewrites exact "Local\sg_Hades II", leaves all other names and nullptr untouched.
    State st_on{};
    st_on.configure(parse_config(make_env({{"H2T_INSTANCE_ID", "auth_room_9"}})));
    const char* p_rewritten = rewrite_mutex_name(st_on, targets::kRetailMutexName, buf);
    check(p_rewritten != targets::kRetailMutexName &&
          std::strcmp(p_rewritten, "Local\\sg_Hades II_auth_room_9") == 0,
          "H6 rewrites Local\\sg_Hades II with H2T_INSTANCE_ID suffix");

    const char* other = "Local\\SomeOtherMutex";
    check(rewrite_mutex_name(st_on, other, buf) == other, "H6 passes through unrelated mutex names");
    check(rewrite_mutex_name(st_on, nullptr, buf) == nullptr, "H6 passes through unnamed nullptr mutex");

    const auto m6 = st_on.metrics.snapshot();
    check(m6.h6_mutex_rewritten == 1u && m6.h6_passthrough == 2u, "H6 rewrite/passthrough counts accurate");
}

} // namespace

int main() {
    test_config_default_and_overrides();
    test_h1_software_adapter_filter();
    test_h2_minimized_unfreeze();
    test_h3_app_update_pump();
    test_h4_null_render_preserves_entity_cmd_buffer();
    test_h5_null_texture_preserves_manifest();
    test_h6_mutex_isolation();
    std::printf("OK native_headless_hooks (7 suites, H1-H6 + config)\n");
    return 0;
}
