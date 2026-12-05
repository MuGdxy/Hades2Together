#include "live_pause_hooks.hpp"

#include <cstdint>

#ifdef _WIN32
#define H2T_LIVE_PAUSE_EXPORT extern "C" __declspec(dllexport)
#else
#define H2T_LIVE_PAUSE_EXPORT extern "C" __attribute__((visibility("default")))
#endif

struct H2TLivePauseMetrics {
    std::uint64_t hook1_calls;
    std::uint64_t hook1_passthrough;
    std::uint64_t hook1_world_restored;
    std::uint64_t hook2_calls;
    std::uint64_t hook2_passthrough;
    std::uint64_t hook2_scripts_masked;
    std::uint64_t hook3_calls;
    std::uint64_t hook3_passthrough;
    std::uint64_t hook3_reentrant_guarded;
};

H2T_LIVE_PAUSE_EXPORT int h2t_live_pause_abi_version() {
    return 1;
}

H2T_LIVE_PAUSE_EXPORT void h2t_live_pause_reset() {
    h2t_live_pause::global_state().reset();
}

H2T_LIVE_PAUSE_EXPORT void h2t_live_pause_set_enabled(int enabled) {
    h2t_live_pause::global_state().set_enabled(enabled != 0);
}

H2T_LIVE_PAUSE_EXPORT int h2t_live_pause_is_enabled() {
    return h2t_live_pause::global_state().is_enabled() ? 1 : 0;
}

H2T_LIVE_PAUSE_EXPORT int h2t_live_pause_hook1_pause_ctor(
    std::uint8_t* world_active,
    int stop_inside_ctor) {
    void* constructed = h2t_live_pause::intercept_pause_screen_ctor(
        h2t_live_pause::global_state(),
        world_active,
        [&]() -> void* {
            if (stop_inside_ctor != 0 && world_active != nullptr) {
                *world_active = 0u;
            }
            return reinterpret_cast<void*>(0x100003ull);
        });
    return constructed != nullptr ? 1 : 0;
}

H2T_LIVE_PAUSE_EXPORT int h2t_live_pause_hook2_player_handle_input(
    std::uint8_t* world_active,
    int pause_screen_open,
    std::uint8_t* out_world_during_orig) {
    int scripts_dispatched = 0;
    h2t_live_pause::intercept_player_manager_handle_input(
        h2t_live_pause::global_state(),
        world_active,
        pause_screen_open != 0,
        [&]() {
            if (out_world_during_orig != nullptr && world_active != nullptr) {
                *out_world_during_orig = *world_active;
            }
            if (world_active != nullptr && *world_active != 0u) {
                scripts_dispatched = 1;
            }
        });
    return scripts_dispatched;
}

H2T_LIVE_PAUSE_EXPORT int h2t_live_pause_hook3_world_update(
    std::uint8_t* use_mouse,
    int pause_screen_open,
    int disconnected_player,
    std::uint8_t* out_use_mouse_during_orig) {
    int duplicate_pause_constructed = 0;
    h2t_live_pause::intercept_world_update(
        h2t_live_pause::global_state(),
        use_mouse,
        pause_screen_open != 0,
        [&]() {
            if (out_use_mouse_during_orig != nullptr && use_mouse != nullptr) {
                *out_use_mouse_during_orig = *use_mouse;
            }
            if (use_mouse != nullptr && *use_mouse == 0u && disconnected_player != 0) {
                duplicate_pause_constructed = 1;
            }
        });
    return duplicate_pause_constructed;
}

H2T_LIVE_PAUSE_EXPORT int h2t_live_pause_get_metrics(H2TLivePauseMetrics* out) {
    if (!out) {
        return 0;
    }
    const auto s = h2t_live_pause::global_state().metrics.snapshot();
    out->hook1_calls             = s.hook1_calls;
    out->hook1_passthrough       = s.hook1_passthrough;
    out->hook1_world_restored    = s.hook1_world_restored;
    out->hook2_calls             = s.hook2_calls;
    out->hook2_passthrough       = s.hook2_passthrough;
    out->hook2_scripts_masked    = s.hook2_scripts_masked;
    out->hook3_calls             = s.hook3_calls;
    out->hook3_passthrough       = s.hook3_passthrough;
    out->hook3_reentrant_guarded = s.hook3_reentrant_guarded;
    return 1;
}
