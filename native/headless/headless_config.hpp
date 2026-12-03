#pragma once

#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#ifndef NOMINMAX
#define NOMINMAX
#endif

#include <algorithm>
#include <array>
#include <cctype>
#include <cstdint>
#include <cstdlib>
#include <functional>
#include <optional>
#include <string>
#include <string_view>

#ifdef _WIN32
#include <windows.h>
#endif

namespace h2t_headless {

// Pinned Steam v1.143476 binary targets from docs/research/headless-authority.md
// (Hades2.exe SHA-256: A6BE16E91683E6FE3E566C5D68C1DCF8992BAB9126B856606D57B7115E9C30DC).
// Never modifies Hades2.exe on disk and never touches SteamStub .bind.
namespace targets {
inline constexpr std::uint32_t kDxgiAdapterFlagSoftware = 0x2u;

// H1 software adapter rejection sites in Ship\Hades2.exe
inline constexpr std::uintptr_t kRvaGetAvailableAdaptersSoftCheck = 0x1F3D6u;
inline constexpr std::uintptr_t kRvaAddDeviceFastSoftCheck        = 0x1F707u;
inline constexpr std::uintptr_t kRvaAddDeviceSoftCheck            = 0x202D8u;

// H2 minimized pause gate in WindowsMain (gWindowDesc->minimized at +0x40)
inline constexpr std::uintptr_t kRvaWindowsMain                   = 0x1B600u;
inline constexpr std::uintptr_t kRvaWindowsMainMinimizedBranch    = 0x1B9A0u;
inline constexpr std::size_t    kOffsetWindowDescMinimized        = 0x40u;

// H3 App::Update authority pump bridge
inline constexpr std::uintptr_t kRvaAppUpdate                     = 0x63110u;
inline constexpr std::uintptr_t kRvaIrisMainAppUpdate             = 0x304EB0u;

// H4 Null Render (preserving App::Draw EntityCommandBuffer::RunCommands at 0x63EE5)
inline constexpr std::uintptr_t kRvaAppDrawEntityCmdRun           = 0x63EE5u;
inline constexpr std::uintptr_t kRvaRenderCommandsRun             = 0x1FE4C0u;
inline constexpr std::uintptr_t kRvaCmdRecordEndFrame             = 0x1F9EB0u;
inline constexpr std::uintptr_t kRvaGlobalPresentFlag             = 0x831F5Cu;

// H5 Null Texture (preserving LoadManifest at 0x1A3842)
inline constexpr std::uintptr_t kRvaLoadPackage                   = 0x1A34E0u;
inline constexpr std::uintptr_t kRvaLoadManifestCall              = 0x1A3842u;
inline constexpr std::uintptr_t kRvaReadTexture2D                 = 0x1A4F20u;

// H6 Multi-instance mutex isolation (InitWindow at 0x3028C0, call at 0x3028F5)
inline constexpr std::uintptr_t kRvaInitWindowCreateMutexCall     = 0x3028F5u;
inline constexpr const char*    kRetailMutexName                  = "Local\\sg_Hades II";
inline constexpr const char*    kRetailMutexPrefix                = "Local\\sg_Hades II_";
} // namespace targets

inline constexpr std::uint32_t kDefaultTargetFps = 60u;
inline constexpr std::uint32_t kMinTargetFps     = 1u;
inline constexpr std::uint32_t kMaxTargetFps     = 360u;
inline constexpr std::size_t   kMaxInstanceIdLen = 64u;

// Bitmask representing which H1-H6 hooks are active.
inline constexpr std::uint32_t kFlagAllowWarp       = 1u << 0; // H1
inline constexpr std::uint32_t kFlagNoMinimizePause = 1u << 1; // H2
inline constexpr std::uint32_t kFlagAppUpdatePump   = 1u << 2; // H3
inline constexpr std::uint32_t kFlagNullRender      = 1u << 3; // H4
inline constexpr std::uint32_t kFlagNullTexture     = 1u << 4; // H5
inline constexpr std::uint32_t kFlagMutexIsolation  = 1u << 5; // H6

struct Config {
    // Master toggle: H2T_HEADLESS=1. Default false so regular players see 0 change.
    bool master_enabled{false};
    // Explicit kill switch: H2T_HEADLESS=0 disables H1-H5 even if sub-vars exist.
    bool explicitly_disabled{false};

    // Individual hook gates (H1-H6). All default false.
    bool allow_warp{false};        // H1: H2T_HEADLESS_ALLOW_WARP
    bool no_minimize_pause{false}; // H2: H2T_HEADLESS_NO_MINIMIZE_PAUSE
    bool app_update_pump{false};   // H3: H2T_HEADLESS_APP_UPDATE_PUMP
    bool null_render{false};       // H4: H2T_HEADLESS_NULL_RENDER
    bool null_texture{false};      // H5: H2T_HEADLESS_NULL_TEXTURE
    bool mutex_isolation{false};   // H6: enabled when H2T_INSTANCE_ID is valid

    std::string   instance_id{};
    std::uint32_t target_fps{kDefaultTargetFps};

    // Diagnostics for config parsing/validation.
    bool invalid_instance_id{false};
    bool target_fps_clamped{false};

    [[nodiscard]] bool any_hook_enabled() const noexcept {
        return allow_warp || no_minimize_pause || app_update_pump ||
               null_render || null_texture || mutex_isolation;
    }

    [[nodiscard]] std::uint32_t hook_flags() const noexcept {
        std::uint32_t mask = 0u;
        if (allow_warp)        mask |= kFlagAllowWarp;
        if (no_minimize_pause) mask |= kFlagNoMinimizePause;
        if (app_update_pump)   mask |= kFlagAppUpdatePump;
        if (null_render)       mask |= kFlagNullRender;
        if (null_texture)      mask |= kFlagNullTexture;
        if (mutex_isolation)   mask |= kFlagMutexIsolation;
        return mask;
    }
};

using EnvLookupFn = std::function<std::optional<std::string>(std::string_view)>;

namespace detail {

inline std::string_view trim_ascii(std::string_view s) noexcept {
    while (!s.empty() && std::isspace(static_cast<unsigned char>(s.front()))) {
        s.remove_prefix(1);
    }
    while (!s.empty() && std::isspace(static_cast<unsigned char>(s.back()))) {
        s.remove_suffix(1);
    }
    return s;
}

inline std::optional<bool> parse_bool_value(std::string_view raw) noexcept {
    const std::string_view trimmed = trim_ascii(raw);
    if (trimmed.empty()) {
        return std::nullopt;
    }
    std::string lower;
    lower.reserve(trimmed.size());
    for (char c : trimmed) {
        lower.push_back(static_cast<char>(std::tolower(static_cast<unsigned char>(c))));
    }
    if (lower == "1" || lower == "true" || lower == "yes" || lower == "on") {
        return true;
    }
    if (lower == "0" || lower == "false" || lower == "no" || lower == "off") {
        return false;
    }
    return std::nullopt;
}

inline bool is_valid_instance_id(std::string_view id) noexcept {
    if (id.empty() || id.size() > kMaxInstanceIdLen) {
        return false;
    }
    for (char c : id) {
        const auto uc = static_cast<unsigned char>(c);
        const bool ok = std::isalnum(uc) || c == '_' || c == '-' || c == '.';
        if (!ok) {
            return false;
        }
    }
    return true;
}

inline std::optional<std::uint32_t> parse_uint_value(std::string_view raw) noexcept {
    const std::string_view trimmed = trim_ascii(raw);
    if (trimmed.empty()) {
        return std::nullopt;
    }
    std::uint64_t acc = 0;
    for (char c : trimmed) {
        if (c < '0' || c > '9') {
            return std::nullopt;
        }
        acc = acc * 10u + static_cast<std::uint64_t>(c - '0');
        if (acc > 1000000u) {
            return static_cast<std::uint32_t>(1000000u);
        }
    }
    return static_cast<std::uint32_t>(acc);
}

inline std::optional<bool> lookup_bool(const EnvLookupFn& lookup, std::string_view key) {
    if (!lookup) {
        return std::nullopt;
    }
    const auto raw = lookup(key);
    if (!raw.has_value()) {
        return std::nullopt;
    }
    return parse_bool_value(*raw);
}

} // namespace detail

// Pure deterministic environment parser (testable without mutating process env).
// Semantics:
// - By default (all env vars unset): 100% disabled, zero side effects.
// - H2T_HEADLESS=1 enables H1-H5 by default; each H2T_HEADLESS_* may override to 0/1.
// - H2T_HEADLESS=0 acts as an explicit kill-switch for H1-H5.
// - When H2T_HEADLESS is unset, individual H2T_HEADLESS_*=1 flags may be enabled for targeted probes.
// - H2T_INSTANCE_ID enables H6 mutex isolation whenever set to a valid ASCII token ([A-Za-z0-9._-], <= 64).
// - H2T_HEADLESS_TARGET_FPS configures H4 pacing (clamped to [1, 360], default 60).
inline Config parse_config(const EnvLookupFn& lookup) {
    Config cfg{};

    const auto master = detail::lookup_bool(lookup, "H2T_HEADLESS");
    if (master.has_value()) {
        cfg.master_enabled = *master;
        cfg.explicitly_disabled = !(*master);
    }

    auto resolve_sub = [&](std::string_view key) -> bool {
        if (cfg.explicitly_disabled) {
            return false;
        }
        const auto sub = detail::lookup_bool(lookup, key);
        if (sub.has_value()) {
            return *sub;
        }
        return cfg.master_enabled;
    };

    cfg.allow_warp        = resolve_sub("H2T_HEADLESS_ALLOW_WARP");
    cfg.no_minimize_pause = resolve_sub("H2T_HEADLESS_NO_MINIMIZE_PAUSE");
    cfg.app_update_pump   = resolve_sub("H2T_HEADLESS_APP_UPDATE_PUMP");
    cfg.null_render       = resolve_sub("H2T_HEADLESS_NULL_RENDER");
    cfg.null_texture      = resolve_sub("H2T_HEADLESS_NULL_TEXTURE");

    if (lookup) {
        if (const auto raw_id = lookup("H2T_INSTANCE_ID"); raw_id.has_value()) {
            const std::string_view trimmed = detail::trim_ascii(*raw_id);
            if (!trimmed.empty()) {
                if (detail::is_valid_instance_id(trimmed)) {
                    cfg.instance_id.assign(trimmed.data(), trimmed.size());
                    cfg.mutex_isolation = true;
                } else {
                    cfg.invalid_instance_id = true;
                }
            }
        }

        if (const auto raw_fps = lookup("H2T_HEADLESS_TARGET_FPS"); raw_fps.has_value()) {
            const auto parsed = detail::parse_uint_value(*raw_fps);
            if (parsed.has_value()) {
                const std::uint32_t clamped = std::clamp(*parsed, kMinTargetFps, kMaxTargetFps);
                cfg.target_fps_clamped = (clamped != *parsed);
                cfg.target_fps = clamped;
            } else if (!detail::trim_ascii(*raw_fps).empty()) {
                cfg.target_fps_clamped = true;
                cfg.target_fps = kDefaultTargetFps;
            }
        }
    }

    return cfg;
}

inline std::optional<std::string> process_env_lookup(std::string_view key) {
    if (key.empty()) {
        return std::nullopt;
    }
    const std::string key_str(key);
#ifdef _WIN32
    std::array<char, 4096> buf{};
    const DWORD len = GetEnvironmentVariableA(key_str.c_str(), buf.data(), static_cast<DWORD>(buf.size()));
    if (len == 0u) {
        return std::nullopt;
    }
    if (len < buf.size()) {
        return std::string(buf.data(), len);
    }
    std::string large(len + 1u, '\0');
    const DWORD len2 = GetEnvironmentVariableA(key_str.c_str(), large.data(), static_cast<DWORD>(large.size()));
    if (len2 == 0u || len2 >= large.size()) {
        return std::nullopt;
    }
    large.resize(len2);
    return large;
#else
    const char* val = std::getenv(key_str.c_str());
    if (!val) {
        return std::nullopt;
    }
    return std::string(val);
#endif
}

inline Config load_config_from_env() {
    return parse_config(process_env_lookup);
}

} // namespace h2t_headless
