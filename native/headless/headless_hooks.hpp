#pragma once

#include "headless_config.hpp"

#include <atomic>
#include <chrono>
#include <cstdint>
#include <cstring>
#include <functional>
#include <mutex>
#include <string>
#include <thread>

#ifdef _WIN32
#include <dxgi.h>
#include <windows.h>
#endif

namespace h2t_headless {

// Snapshot of runtime counters across all 6 headless hooks (H1-H6).
struct MetricsSnapshot {
    // H1: Software adapter allowlist
    std::uint64_t h1_software_flags_cleared{0};
    std::uint64_t h1_passthrough{0};

    // H2: Minimized / SW_HIDE unfreeze
    std::uint64_t h2_minimized_suppressed{0};
    std::uint64_t h2_passthrough{0};

    // H3: App::Update authority pump bridge
    std::uint64_t h3_app_updates{0};
    std::uint64_t h3_pump_invocations{0};
    std::uint64_t h3_passthrough{0};
    std::uint64_t h3_reentrant_skipped{0};
    std::uint64_t h3_callback_errors{0};

    // H4: Null Render (RenderCommands::Run + CmdRecord_EndFrame pacing)
    std::uint64_t h4_frames_skipped{0};
    std::uint64_t h4_commands_drained{0};
    std::uint64_t h4_deferred_releases{0};
    std::uint64_t h4_presents_skipped{0};
    std::uint64_t h4_passthrough{0};
    std::uint64_t h4_sleep_microseconds{0};

    // H5: Null Texture (LoadPackage manifest + ReadTexture2D 1x1 stub)
    std::uint64_t h5_manifests_preserved{0};
    std::uint64_t h5_textures_stubbed{0};
    std::uint64_t h5_bytes_saved{0};
    std::uint64_t h5_passthrough{0};

    // H6: Multi-instance CreateMutexA isolation
    std::uint64_t h6_mutex_rewritten{0};
    std::uint64_t h6_passthrough{0};
};

struct AtomicMetrics {
    std::atomic<std::uint64_t> h1_software_flags_cleared{0};
    std::atomic<std::uint64_t> h1_passthrough{0};

    std::atomic<std::uint64_t> h2_minimized_suppressed{0};
    std::atomic<std::uint64_t> h2_passthrough{0};

    std::atomic<std::uint64_t> h3_app_updates{0};
    std::atomic<std::uint64_t> h3_pump_invocations{0};
    std::atomic<std::uint64_t> h3_passthrough{0};
    std::atomic<std::uint64_t> h3_reentrant_skipped{0};
    std::atomic<std::uint64_t> h3_callback_errors{0};

    std::atomic<std::uint64_t> h4_frames_skipped{0};
    std::atomic<std::uint64_t> h4_commands_drained{0};
    std::atomic<std::uint64_t> h4_deferred_releases{0};
    std::atomic<std::uint64_t> h4_presents_skipped{0};
    std::atomic<std::uint64_t> h4_passthrough{0};
    std::atomic<std::uint64_t> h4_sleep_microseconds{0};

    std::atomic<std::uint64_t> h5_manifests_preserved{0};
    std::atomic<std::uint64_t> h5_textures_stubbed{0};
    std::atomic<std::uint64_t> h5_bytes_saved{0};
    std::atomic<std::uint64_t> h5_passthrough{0};

    std::atomic<std::uint64_t> h6_mutex_rewritten{0};
    std::atomic<std::uint64_t> h6_passthrough{0};

    void reset() noexcept {
        h1_software_flags_cleared.store(0, std::memory_order_relaxed);
        h1_passthrough.store(0, std::memory_order_relaxed);
        h2_minimized_suppressed.store(0, std::memory_order_relaxed);
        h2_passthrough.store(0, std::memory_order_relaxed);
        h3_app_updates.store(0, std::memory_order_relaxed);
        h3_pump_invocations.store(0, std::memory_order_relaxed);
        h3_passthrough.store(0, std::memory_order_relaxed);
        h3_reentrant_skipped.store(0, std::memory_order_relaxed);
        h3_callback_errors.store(0, std::memory_order_relaxed);
        h4_frames_skipped.store(0, std::memory_order_relaxed);
        h4_commands_drained.store(0, std::memory_order_relaxed);
        h4_deferred_releases.store(0, std::memory_order_relaxed);
        h4_presents_skipped.store(0, std::memory_order_relaxed);
        h4_passthrough.store(0, std::memory_order_relaxed);
        h4_sleep_microseconds.store(0, std::memory_order_relaxed);
        h5_manifests_preserved.store(0, std::memory_order_relaxed);
        h5_textures_stubbed.store(0, std::memory_order_relaxed);
        h5_bytes_saved.store(0, std::memory_order_relaxed);
        h5_passthrough.store(0, std::memory_order_relaxed);
        h6_mutex_rewritten.store(0, std::memory_order_relaxed);
        h6_passthrough.store(0, std::memory_order_relaxed);
    }

    [[nodiscard]] MetricsSnapshot snapshot() const noexcept {
        MetricsSnapshot out{};
        out.h1_software_flags_cleared = h1_software_flags_cleared.load(std::memory_order_relaxed);
        out.h1_passthrough            = h1_passthrough.load(std::memory_order_relaxed);
        out.h2_minimized_suppressed   = h2_minimized_suppressed.load(std::memory_order_relaxed);
        out.h2_passthrough            = h2_passthrough.load(std::memory_order_relaxed);
        out.h3_app_updates            = h3_app_updates.load(std::memory_order_relaxed);
        out.h3_pump_invocations       = h3_pump_invocations.load(std::memory_order_relaxed);
        out.h3_passthrough            = h3_passthrough.load(std::memory_order_relaxed);
        out.h3_reentrant_skipped      = h3_reentrant_skipped.load(std::memory_order_relaxed);
        out.h3_callback_errors        = h3_callback_errors.load(std::memory_order_relaxed);
        out.h4_frames_skipped         = h4_frames_skipped.load(std::memory_order_relaxed);
        out.h4_commands_drained       = h4_commands_drained.load(std::memory_order_relaxed);
        out.h4_deferred_releases      = h4_deferred_releases.load(std::memory_order_relaxed);
        out.h4_presents_skipped       = h4_presents_skipped.load(std::memory_order_relaxed);
        out.h4_passthrough            = h4_passthrough.load(std::memory_order_relaxed);
        out.h4_sleep_microseconds     = h4_sleep_microseconds.load(std::memory_order_relaxed);
        out.h5_manifests_preserved    = h5_manifests_preserved.load(std::memory_order_relaxed);
        out.h5_textures_stubbed       = h5_textures_stubbed.load(std::memory_order_relaxed);
        out.h5_bytes_saved            = h5_bytes_saved.load(std::memory_order_relaxed);
        out.h5_passthrough            = h5_passthrough.load(std::memory_order_relaxed);
        out.h6_mutex_rewritten        = h6_mutex_rewritten.load(std::memory_order_relaxed);
        out.h6_passthrough            = h6_passthrough.load(std::memory_order_relaxed);
        return out;
    }
};

// Drift-compensated frame pacer used by H4 CmdRecord_EndFrame when Present is
// skipped so headless simulation runs at steady target_fps without 100% busy-spin.
class FramePacer {
public:
    using ClockUsFn = std::function<std::uint64_t()>;
    using SleepUsFn = std::function<void(std::uint64_t)>;

    static std::uint64_t steady_now_us() noexcept {
        const auto now = std::chrono::steady_clock::now().time_since_epoch();
        return static_cast<std::uint64_t>(
            std::chrono::duration_cast<std::chrono::microseconds>(now).count());
    }

    static void steady_sleep_us(std::uint64_t us) {
        if (us == 0u) {
            return;
        }
        std::this_thread::sleep_for(std::chrono::microseconds(us));
    }

    void reset() noexcept {
        initialized_ = false;
        next_deadline_us_ = 0u;
    }

    // Advances one frame deadline and returns microseconds slept.
    std::uint64_t pace(
        std::uint32_t target_fps,
        const ClockUsFn& now_fn = steady_now_us,
        const SleepUsFn& sleep_fn = steady_sleep_us) {
        const std::uint32_t clamped_fps =
            std::clamp(target_fps == 0u ? kDefaultTargetFps : target_fps, kMinTargetFps, kMaxTargetFps);
        const std::uint64_t period_us = 1000000ull / static_cast<std::uint64_t>(clamped_fps);
        const std::uint64_t now = now_fn ? now_fn() : steady_now_us();

        if (!initialized_) {
            initialized_ = true;
            next_deadline_us_ = now + period_us;
            return 0u;
        }

        std::uint64_t slept = 0u;
        if (now < next_deadline_us_) {
            slept = next_deadline_us_ - now;
            if (sleep_fn) {
                sleep_fn(slept);
            }
            next_deadline_us_ += period_us;
        } else {
            // Prevent runaway catch-up bursts after a long room load or stall.
            const std::uint64_t lag = now - next_deadline_us_;
            if (lag > period_us * 2ull) {
                next_deadline_us_ = now + period_us;
            } else {
                next_deadline_us_ += period_us;
            }
        }
        return slept;
    }

private:
    bool initialized_{false};
    std::uint64_t next_deadline_us_{0u};
};

// Shared 1x1 RGBA8 placeholder texture handle returned by H5 ReadTexture2D.
struct PlaceholderTexture {
    std::uint64_t handle{0u};
    std::uint32_t width{1u};
    std::uint32_t height{1u};
    std::uint32_t rgba_pixel{0xFFFFFFFFu};
    std::uint64_t resident_bytes{4096u}; // Single 4 KB aligned GPU page shared across all textures
};

struct TextureRequest {
    const char* name{nullptr};
    std::uint32_t width{0u};
    std::uint32_t height{0u};
    std::uint64_t estimated_vram_bytes{0u};
};

struct RenderCommandRing {
    std::uint64_t* read_cursor{nullptr};
    const std::uint64_t* write_cursor{nullptr};
    std::function<void()> flush_deferred_destructions{};
};

using UpdateCallbackFn = std::function<void(double)>;

struct State {
    Config config{};
    AtomicMetrics metrics{};

    // H3 callback state (protected for safe Lua hot reload)
    std::mutex callback_mutex{};
    UpdateCallbackFn update_callback{};
    std::uint64_t callback_generation{0u};
    std::atomic<bool> in_update_pump{false};
    double last_dt{0.0};

    // H4 pacing state
    std::mutex pacer_mutex{};
    FramePacer pacer{};

    // H5 shared 1x1 placeholder texture (lazily initialized once)
    std::mutex texture_mutex{};
    PlaceholderTexture shared_placeholder{};

    void configure(const Config& cfg) {
        config = cfg;
        metrics.reset();
        {
            std::lock_guard<std::mutex> lock(pacer_mutex);
            pacer.reset();
        }
        {
            std::lock_guard<std::mutex> lock(texture_mutex);
            shared_placeholder = PlaceholderTexture{};
        }
        last_dt = 0.0;
        in_update_pump.store(false, std::memory_order_relaxed);
    }

    bool configure_from_env() {
        configure(load_config_from_env());
        return config.any_hook_enabled();
    }

    void reset_all() {
        {
            std::lock_guard<std::mutex> lock(callback_mutex);
            update_callback = {};
            callback_generation = 0u;
        }
        configure(Config{});
    }
};

inline State& global_state() noexcept {
    static State instance{};
    return instance;
}

// ============================================================================
// H1: Software Adapter Allowlist (IDXGIAdapter1::GetDesc1 Flags mask)
// Clears DXGI_ADAPTER_FLAG_SOFTWARE (0x2) when allow_warp=true so both
// Windows WARP and Linux vkd3d-proton + Mesa Lavapipe pass getAvailableAdapters,
// AddDeviceFast (0x1F707), and AddDevice (0x202D8).
// ============================================================================
inline std::uint32_t filter_adapter_flags(State& state, std::uint32_t flags) noexcept {
    if (!state.config.allow_warp) {
        state.metrics.h1_passthrough.fetch_add(1, std::memory_order_relaxed);
        return flags;
    }
    if ((flags & targets::kDxgiAdapterFlagSoftware) != 0u) {
        state.metrics.h1_software_flags_cleared.fetch_add(1, std::memory_order_relaxed);
        return flags & ~targets::kDxgiAdapterFlagSoftware;
    }
    state.metrics.h1_passthrough.fetch_add(1, std::memory_order_relaxed);
    return flags;
}

#ifdef _WIN32
using GetDesc1Fn = HRESULT(STDMETHODCALLTYPE*)(IDXGIAdapter1*, DXGI_ADAPTER_DESC1*);

inline HRESULT intercept_get_desc1(
    State& state,
    IDXGIAdapter1* adapter,
    DXGI_ADAPTER_DESC1* desc,
    GetDesc1Fn orig) noexcept {
    if (!orig) {
        return E_POINTER;
    }
    const HRESULT hr = orig(adapter, desc);
    if (SUCCEEDED(hr) && desc != nullptr) {
        desc->Flags = filter_adapter_flags(state, desc->Flags);
    }
    return hr;
}
#endif

// ============================================================================
// H2: Unfreeze Minimized / Hidden Window (WindowsMain 0x1B9A0, gWindowDesc+0x40)
// Protects Red Line 1: WindowsMain skips IApp::Update and IApp::Draw whenever
// gWindowDesc->minimized is non-zero. When no_minimize_pause=true, clears the
// minimized flag so SW_MINIMIZE / SW_HIDE runs full-speed simulation.
// ============================================================================
inline bool should_pause_for_minimized(
    State& state,
    std::uint8_t* window_desc_minimized_ptr,
    bool reported_minimized) noexcept {
    if (!state.config.no_minimize_pause) {
        state.metrics.h2_passthrough.fetch_add(1, std::memory_order_relaxed);
        if (window_desc_minimized_ptr != nullptr) {
            return (*window_desc_minimized_ptr != 0u) || reported_minimized;
        }
        return reported_minimized;
    }

    const bool was_minimized = reported_minimized ||
        (window_desc_minimized_ptr != nullptr && *window_desc_minimized_ptr != 0u);
    if (window_desc_minimized_ptr != nullptr) {
        *window_desc_minimized_ptr = 0u;
    }
    if (was_minimized) {
        state.metrics.h2_minimized_suppressed.fetch_add(1, std::memory_order_relaxed);
    }
    return false;
}

// ============================================================================
// H3: App::Update Authority Pump Bridge (sgg::IrisMainApp::Update / App::Update)
// Protects Red Line 3: Decouples H2T Lua frame() from IDXGISwapChain::Present
// so skipping Present under H4 never starves network/control/authWeb pumping.
// ============================================================================
inline std::uint64_t register_update_callback(State& state, UpdateCallbackFn cb) {
    std::lock_guard<std::mutex> lock(state.callback_mutex);
    state.update_callback = std::move(cb);
    return ++state.callback_generation;
}

inline void clear_update_callback(State& state) {
    std::lock_guard<std::mutex> lock(state.callback_mutex);
    state.update_callback = {};
    ++state.callback_generation;
}

inline bool on_app_update(State& state, double dt_seconds) noexcept {
    state.metrics.h3_app_updates.fetch_add(1, std::memory_order_relaxed);
    state.last_dt = dt_seconds;

    if (!state.config.app_update_pump) {
        state.metrics.h3_passthrough.fetch_add(1, std::memory_order_relaxed);
        return false;
    }

    bool expected = false;
    if (!state.in_update_pump.compare_exchange_strong(expected, true, std::memory_order_acq_rel)) {
        state.metrics.h3_reentrant_skipped.fetch_add(1, std::memory_order_relaxed);
        return false;
    }

    UpdateCallbackFn cb;
    {
        std::lock_guard<std::mutex> lock(state.callback_mutex);
        cb = state.update_callback;
    }

    bool invoked = false;
    if (cb) {
        try {
            cb(dt_seconds);
            state.metrics.h3_pump_invocations.fetch_add(1, std::memory_order_relaxed);
            invoked = true;
        } catch (...) {
            state.metrics.h3_callback_errors.fetch_add(1, std::memory_order_relaxed);
        }
    } else {
        state.metrics.h3_passthrough.fetch_add(1, std::memory_order_relaxed);
    }

    state.in_update_pump.store(false, std::memory_order_release);
    return invoked;
}

// ============================================================================
// H4: Null Render (RenderCommands::Run 0x1FE4C0 + CmdRecord_EndFrame 0x1F9EB0)
// Protects Red Line 2: App::Draw (0x63EE5) still executes EntityCommandBuffer::RunCommands
// untouched. H4 only drains the RenderCommands ring (READ = WRITE + deferred release)
// and skips D3D12 DrawCalls / Present with accurate target_fps throttling.
// ============================================================================
inline bool intercept_render_commands_run(
    State& state,
    RenderCommandRing& ring,
    const std::function<void()>& orig_run) {
    if (!state.config.null_render) {
        state.metrics.h4_passthrough.fetch_add(1, std::memory_order_relaxed);
        if (orig_run) {
            orig_run();
        }
        return false;
    }

    std::uint64_t drained = 0u;
    if (ring.read_cursor != nullptr && ring.write_cursor != nullptr) {
        const std::uint64_t r = *ring.read_cursor;
        const std::uint64_t w = *ring.write_cursor;
        drained = (w >= r) ? (w - r) : 0u;
        *ring.read_cursor = w;
    }
    if (ring.flush_deferred_destructions) {
        ring.flush_deferred_destructions();
        state.metrics.h4_deferred_releases.fetch_add(1, std::memory_order_relaxed);
    }
    state.metrics.h4_frames_skipped.fetch_add(1, std::memory_order_relaxed);
    state.metrics.h4_commands_drained.fetch_add(drained, std::memory_order_relaxed);
    return true;
}

inline bool intercept_cmd_record_end_frame(
    State& state,
    const std::function<void()>& orig_end_frame,
    const FramePacer::ClockUsFn& now_fn = FramePacer::steady_now_us,
    const FramePacer::SleepUsFn& sleep_fn = FramePacer::steady_sleep_us) {
    if (!state.config.null_render) {
        state.metrics.h4_passthrough.fetch_add(1, std::memory_order_relaxed);
        if (orig_end_frame) {
            orig_end_frame();
        }
        return false;
    }

    std::uint64_t slept = 0u;
    {
        std::lock_guard<std::mutex> lock(state.pacer_mutex);
        slept = state.pacer.pace(state.config.target_fps, now_fn, sleep_fn);
    }
    state.metrics.h4_presents_skipped.fetch_add(1, std::memory_order_relaxed);
    state.metrics.h4_sleep_microseconds.fetch_add(slept, std::memory_order_relaxed);
    return true;
}

// ============================================================================
// H5: Null Texture (GameAssetManager::LoadPackage 0x1A34E0 + ReadTexture2D 0x1A4F20)
// Always preserves LoadManifest (0x1A3842) even when .pkg pixel archives are
// absent (solving the 0x1A381A early-return trap), and binds a single shared
// 1x1 placeholder texture for every ReadTexture2D call.
// ============================================================================
inline PlaceholderTexture ensure_shared_placeholder(State& state) {
    std::lock_guard<std::mutex> lock(state.texture_mutex);
    if (state.shared_placeholder.handle == 0u) {
        state.shared_placeholder.handle = 0x48325431ull; // "H2T1" synthetic 1x1 texture token
        state.shared_placeholder.width = 1u;
        state.shared_placeholder.height = 1u;
        state.shared_placeholder.rgba_pixel = 0xFFFFFFFFu;
        state.shared_placeholder.resident_bytes = 4096u;
    }
    return state.shared_placeholder;
}

inline bool intercept_load_package(
    State& state,
    const char* package_name,
    bool pkg_file_exists,
    const std::function<bool(const char*)>& load_manifest,
    const std::function<bool(const char*)>& orig_load_package) {
    if (!state.config.null_texture) {
        state.metrics.h5_passthrough.fetch_add(1, std::memory_order_relaxed);
        return orig_load_package ? orig_load_package(package_name) : false;
    }

    // Even when .pkg is deleted in L2 slimmed Content/Packages (~0.68 GB image),
    // LoadManifest must still execute so atlas names and sprite dimensions work.
    bool manifest_ok = true;
    if (load_manifest) {
        manifest_ok = load_manifest(package_name);
    }
    if (manifest_ok) {
        state.metrics.h5_manifests_preserved.fetch_add(1, std::memory_order_relaxed);
    }
    if (pkg_file_exists && orig_load_package) {
        // When .pkg exists, ReadTexture2D hook below still stubs GPU uploads;
        // skipping raw pixel decompression when null_texture=true saves RAM/I/O.
        return manifest_ok;
    }
    return manifest_ok;
}

inline bool intercept_read_texture_2d(
    State& state,
    const TextureRequest& req,
    std::uint64_t* out_texture_handle,
    const std::function<bool(const TextureRequest&, std::uint64_t*)>& orig_read_texture) {
    if (!state.config.null_texture) {
        state.metrics.h5_passthrough.fetch_add(1, std::memory_order_relaxed);
        return orig_read_texture ? orig_read_texture(req, out_texture_handle) : false;
    }

    const PlaceholderTexture stub = ensure_shared_placeholder(state);
    if (out_texture_handle != nullptr) {
        *out_texture_handle = stub.handle;
    }
    state.metrics.h5_textures_stubbed.fetch_add(1, std::memory_order_relaxed);
    state.metrics.h5_bytes_saved.fetch_add(req.estimated_vram_bytes, std::memory_order_relaxed);
    return true;
}

// ============================================================================
// H6: Multi-Instance Mutex Isolation (kernel32.dll!CreateMutexA)
// Transparently rewrites "Local\sg_Hades II" -> "Local\sg_Hades II_<id>" when
// H2T_INSTANCE_ID is configured, enabling race-free concurrent multi-instance
// launches on Windows and Wine without external handle closing.
// ============================================================================
inline const char* rewrite_mutex_name(
    State& state,
    const char* lp_name,
    std::string& rewritten_storage) {
    if (!state.config.mutex_isolation || state.config.instance_id.empty() || lp_name == nullptr) {
        state.metrics.h6_passthrough.fetch_add(1, std::memory_order_relaxed);
        return lp_name;
    }
    if (std::strcmp(lp_name, targets::kRetailMutexName) == 0) {
        rewritten_storage.assign(targets::kRetailMutexPrefix);
        rewritten_storage.append(state.config.instance_id);
        state.metrics.h6_mutex_rewritten.fetch_add(1, std::memory_order_relaxed);
        return rewritten_storage.c_str();
    }
    state.metrics.h6_passthrough.fetch_add(1, std::memory_order_relaxed);
    return lp_name;
}

#ifdef _WIN32
using CreateMutexAFn = HANDLE(WINAPI*)(LPSECURITY_ATTRIBUTES, BOOL, LPCSTR);

inline HANDLE intercept_create_mutex_a(
    State& state,
    LPSECURITY_ATTRIBUTES attrs,
    BOOL initial_owner,
    LPCSTR lp_name,
    CreateMutexAFn orig) {
    if (!orig) {
        return nullptr;
    }
    std::string rewritten;
    const char* effective = rewrite_mutex_name(state, lp_name, rewritten);
    return orig(attrs, initial_owner, effective);
}
#endif

} // namespace h2t_headless
