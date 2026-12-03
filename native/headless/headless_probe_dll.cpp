#include "headless_hooks.hpp"

#include <cstdio>
#include <cstring>
#include <string>

#ifdef _WIN32
#define H2T_HEADLESS_EXPORT extern "C" __declspec(dllexport)
#else
#define H2T_HEADLESS_EXPORT extern "C" __attribute__((visibility("default")))
#endif

namespace {

int copy_cstr(const std::string& src, char* out_buf, int out_cap) noexcept {
    if (!out_buf || out_cap <= 0) {
        return static_cast<int>(src.size());
    }
    const std::size_t cap = static_cast<std::size_t>(out_cap);
    const std::size_t n = (src.size() < cap - 1u) ? src.size() : (cap - 1u);
    if (n > 0u) {
        std::memcpy(out_buf, src.data(), n);
    }
    out_buf[n] = '\0';
    return static_cast<int>(n);
}

std::string json_escape(std::string_view input) {
    std::string out;
    out.reserve(input.size() + 4u);
    for (char c : input) {
        if (c == '\\' || c == '"') {
            out.push_back('\\');
        }
        out.push_back(c);
    }
    return out;
}

} // namespace

struct H2THeadlessMetrics {
    std::uint64_t h1_software_flags_cleared;
    std::uint64_t h1_passthrough;
    std::uint64_t h2_minimized_suppressed;
    std::uint64_t h2_passthrough;
    std::uint64_t h3_app_updates;
    std::uint64_t h3_pump_invocations;
    std::uint64_t h3_passthrough;
    std::uint64_t h3_reentrant_skipped;
    std::uint64_t h3_callback_errors;
    std::uint64_t h4_frames_skipped;
    std::uint64_t h4_commands_drained;
    std::uint64_t h4_deferred_releases;
    std::uint64_t h4_presents_skipped;
    std::uint64_t h4_passthrough;
    std::uint64_t h4_sleep_microseconds;
    std::uint64_t h5_manifests_preserved;
    std::uint64_t h5_textures_stubbed;
    std::uint64_t h5_bytes_saved;
    std::uint64_t h5_passthrough;
    std::uint64_t h6_mutex_rewritten;
    std::uint64_t h6_passthrough;
};

H2T_HEADLESS_EXPORT int h2t_headless_abi_version() {
    return 1;
}

H2T_HEADLESS_EXPORT int h2t_headless_reload_env() {
    return h2t_headless::global_state().configure_from_env() ? 1 : 0;
}

H2T_HEADLESS_EXPORT void h2t_headless_reset() {
    h2t_headless::global_state().reset_all();
}

H2T_HEADLESS_EXPORT int h2t_headless_is_enabled() {
    return h2t_headless::global_state().config.any_hook_enabled() ? 1 : 0;
}

H2T_HEADLESS_EXPORT std::uint32_t h2t_headless_flags() {
    return h2t_headless::global_state().config.hook_flags();
}

H2T_HEADLESS_EXPORT std::uint32_t h2t_headless_target_fps() {
    return h2t_headless::global_state().config.target_fps;
}

H2T_HEADLESS_EXPORT int h2t_headless_instance_id(char* out_buf, int out_cap) {
    return copy_cstr(h2t_headless::global_state().config.instance_id, out_buf, out_cap);
}

H2T_HEADLESS_EXPORT std::uint32_t h2t_headless_h1_filter_adapter_flags(std::uint32_t in_flags) {
    return h2t_headless::filter_adapter_flags(h2t_headless::global_state(), in_flags);
}

H2T_HEADLESS_EXPORT int h2t_headless_h2_should_pause_minimized(int reported_minimized) {
    std::uint8_t fake_flag = reported_minimized ? 1u : 0u;
    const bool pause = h2t_headless::should_pause_for_minimized(
        h2t_headless::global_state(), &fake_flag, reported_minimized != 0);
    return pause ? 1 : 0;
}

H2T_HEADLESS_EXPORT int h2t_headless_h3_tick_update(double dt_seconds) {
    return h2t_headless::on_app_update(h2t_headless::global_state(), dt_seconds) ? 1 : 0;
}

H2T_HEADLESS_EXPORT int h2t_headless_h4_run_render_commands(std::uint64_t* read_cursor, std::uint64_t write_cursor) {
    std::uint64_t local_read = read_cursor ? *read_cursor : 0u;
    h2t_headless::RenderCommandRing ring{
        read_cursor ? read_cursor : &local_read,
        &write_cursor,
        []() {}
    };
    const bool skipped = h2t_headless::intercept_render_commands_run(
        h2t_headless::global_state(), ring, {});
    return skipped ? 1 : 0;
}

H2T_HEADLESS_EXPORT std::uint64_t h2t_headless_h5_read_texture_2d(
    std::uint32_t width, std::uint32_t height, std::uint64_t estimated_bytes) {
    std::uint64_t handle = 0u;
    const h2t_headless::TextureRequest req{"probe_texture", width, height, estimated_bytes};
    const bool stubbed = h2t_headless::intercept_read_texture_2d(
        h2t_headless::global_state(), req, &handle, {});
    return stubbed ? handle : 0u;
}

H2T_HEADLESS_EXPORT int h2t_headless_h6_rewrite_mutex_name(const char* in_name, char* out_buf, int out_cap) {
    std::string rewritten;
    const char* effective = h2t_headless::rewrite_mutex_name(
        h2t_headless::global_state(), in_name, rewritten);
    const bool changed = (effective != in_name);
    copy_cstr(effective ? std::string(effective) : std::string{}, out_buf, out_cap);
    return changed ? 1 : 0;
}

H2T_HEADLESS_EXPORT int h2t_headless_get_metrics(H2THeadlessMetrics* out) {
    if (!out) {
        return 0;
    }
    const auto s = h2t_headless::global_state().metrics.snapshot();
    out->h1_software_flags_cleared = s.h1_software_flags_cleared;
    out->h1_passthrough            = s.h1_passthrough;
    out->h2_minimized_suppressed   = s.h2_minimized_suppressed;
    out->h2_passthrough            = s.h2_passthrough;
    out->h3_app_updates            = s.h3_app_updates;
    out->h3_pump_invocations       = s.h3_pump_invocations;
    out->h3_passthrough            = s.h3_passthrough;
    out->h3_reentrant_skipped      = s.h3_reentrant_skipped;
    out->h3_callback_errors        = s.h3_callback_errors;
    out->h4_frames_skipped         = s.h4_frames_skipped;
    out->h4_commands_drained       = s.h4_commands_drained;
    out->h4_deferred_releases      = s.h4_deferred_releases;
    out->h4_presents_skipped       = s.h4_presents_skipped;
    out->h4_passthrough            = s.h4_passthrough;
    out->h4_sleep_microseconds     = s.h4_sleep_microseconds;
    out->h5_manifests_preserved    = s.h5_manifests_preserved;
    out->h5_textures_stubbed       = s.h5_textures_stubbed;
    out->h5_bytes_saved            = s.h5_bytes_saved;
    out->h5_passthrough            = s.h5_passthrough;
    out->h6_mutex_rewritten        = s.h6_mutex_rewritten;
    out->h6_passthrough            = s.h6_passthrough;
    return 1;
}

H2T_HEADLESS_EXPORT int h2t_headless_status_json(char* out_buf, int out_cap) {
    const auto& st = h2t_headless::global_state();
    const auto& c = st.config;
    const auto m = st.metrics.snapshot();
    const std::string esc_id = json_escape(c.instance_id);
    char buf[1024]{};
    const int written = std::snprintf(
        buf,
        sizeof(buf),
        "{\"abi\":1,\"enabled\":%s,\"flags\":%u,\"allowWarp\":%s,\"noMinimizePause\":%s,"
        "\"appUpdatePump\":%s,\"nullRender\":%s,\"nullTexture\":%s,\"mutexIsolation\":%s,"
        "\"instanceId\":\"%s\",\"targetFps\":%u,"
        "\"h1Cleared\":%llu,\"h2Suppressed\":%llu,\"h3Pumps\":%llu,"
        "\"h4FramesSkipped\":%llu,\"h4PresentsSkipped\":%llu,"
        "\"h5TexturesStubbed\":%llu,\"h5BytesSaved\":%llu,\"h6Rewritten\":%llu}",
        c.any_hook_enabled() ? "true" : "false",
        c.hook_flags(),
        c.allow_warp ? "true" : "false",
        c.no_minimize_pause ? "true" : "false",
        c.app_update_pump ? "true" : "false",
        c.null_render ? "true" : "false",
        c.null_texture ? "true" : "false",
        c.mutex_isolation ? "true" : "false",
        esc_id.c_str(),
        c.target_fps,
        static_cast<unsigned long long>(m.h1_software_flags_cleared),
        static_cast<unsigned long long>(m.h2_minimized_suppressed),
        static_cast<unsigned long long>(m.h3_pump_invocations),
        static_cast<unsigned long long>(m.h4_frames_skipped),
        static_cast<unsigned long long>(m.h4_presents_skipped),
        static_cast<unsigned long long>(m.h5_textures_stubbed),
        static_cast<unsigned long long>(m.h5_bytes_saved),
        static_cast<unsigned long long>(m.h6_mutex_rewritten));
    if (written <= 0) {
        return copy_cstr("{}", out_buf, out_cap);
    }
    return copy_cstr(std::string(buf, static_cast<std::size_t>(written)), out_buf, out_cap);
}
