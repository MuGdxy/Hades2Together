#pragma once
#include "active-sample-runtime.hpp"

namespace h2t_local_device {
using h2t_observe::Addr;
using h2t_observe::read;
using h2t_observe_runtime::Controller;
using h2t_observe_runtime::sdl;

struct CachedPhysicalPad {
    Controller* pad{};
    int instance{-1};
    bool owned{};
    void close() noexcept {
        if (owned && pad && sdl.close) sdl.close(pad);
        pad = nullptr;
        instance = -1;
        owned = false;
    }
};

inline CachedPhysicalPad& cached_pad() noexcept {
    static CachedPhysicalPad state;
    return state;
}

inline Controller* find_physical_controller() noexcept {
    if (!sdl.count && !sdl.bind()) return nullptr;
    const int n = sdl.count ? sdl.count() : 0;
    auto& cache = cached_pad();
    if (n <= 0) {
        cache.close();
        return nullptr;
    }
    int phys_idx = -1;
    int phys_id = -1;
    for (int i = 0; i < n; ++i) {
        if (sdl.virtual_device(i)) continue;
        const int id = sdl.device_id(i);
        if (id >= 0) {
            phys_idx = i;
            phys_id = id;
            break;
        }
    }
    if (phys_idx < 0) {
        cache.close();
        return nullptr;
    }
    if (const auto pads = h2t_observe_runtime::stock_vector()) {
        for (unsigned i = 0; i < pads->count && i < 8u; ++i) {
            const Addr obj = read<Addr>(pads->begin + i * sizeof(Addr)).value_or(0);
            if (!obj || read<int>(obj + 0x50).value_or(-1) != phys_id) continue;
            auto* existing = reinterpret_cast<Controller*>(read<Addr>(obj + 0x48).value_or(0));
            if (existing && sdl.attached(existing)) {
                if (cache.owned) cache.close();
                cache.pad = existing;
                cache.instance = phys_id;
                cache.owned = false;
                return existing;
            }
        }
    }
    if (cache.pad && cache.instance == phys_id && sdl.attached(cache.pad))
        return cache.pad;
    cache.close();
    Controller* opened = sdl.open(phys_idx);
    if (!opened || !sdl.attached(opened)) {
        if (opened) sdl.close(opened);
        return nullptr;
    }
    cache.pad = opened;
    cache.instance = phys_id;
    cache.owned = true;
    return opened;
}

struct Vec2f { float x{}, y{}; };

inline bool read_foreground_mouse_world(Vec2f& world_out) noexcept {
    const HWND fg = GetForegroundWindow();
    if (!fg) return false;
    DWORD fg_pid = 0;
    GetWindowThreadProcessId(fg, &fg_pid);
    if (fg_pid != GetCurrentProcessId()) return false;
    // Ignore click-through test windows (WS_EX_TRANSPARENT = 0x20).
    if ((GetWindowLongPtrW(fg, GWL_EXSTYLE) & WS_EX_TRANSPARENT) != 0) return false;
    RECT client{};
    if (!GetClientRect(fg, &client)) return false;
    const int client_w = client.right - client.left;
    const int client_h = client.bottom - client.top;
    if (client_w <= 0 || client_h <= 0) return false;

    const Addr base = h2t_observe::game_base;
    if (!base) return false;
    const Addr input_sys = read<Addr>(base + 0x65cc160).value_or(0);
    const Addr mouse = input_sys ? read<Addr>(input_sys + 0x08).value_or(0) : 0;
    const Addr camera = read<Addr>(base + 0x837558).value_or(0);
    if (!mouse || !camera) return false;

    const auto raw_x = read<float>(mouse + 0xbc);
    const auto raw_y = read<float>(mouse + 0xc4);
    const auto screen_w = read<int>(base + 0x831d60);
    const auto screen_h = read<int>(base + 0x831b5c);
    const auto vp_x = read<int>(base + 0x831d70);
    const auto vp_y = read<int>(base + 0x831d74);
    const auto scale_x = read<float>(base + 0xa48638);
    const auto scale_y = read<float>(base + 0xa4863c);
    if (!raw_x || !raw_y || !screen_w || !screen_h || !vp_x || !vp_y || !scale_x || !scale_y)
        return false;
    if (*screen_w <= 0 || *screen_h <= 0 || *scale_x <= 0.0f || *scale_y <= 0.0f)
        return false;
    if (*raw_x < 0.0f || *raw_y < 0.0f || *raw_x > static_cast<float>(client_w) || *raw_y > static_cast<float>(client_h))
        return false;
    if (*raw_x == 0.0f && *raw_y == 0.0f) return false;

    // InputHandler::HandleCursor + Cursor::HandleInput screen mapping.
    const int px = static_cast<int>(*raw_x / static_cast<float>(client_w) * static_cast<float>(*screen_w));
    const int py = static_cast<int>(*raw_y / static_cast<float>(client_h) * static_cast<float>(*screen_h));
    const Vec2f screen_pt{
        static_cast<float>(px - *vp_x) / *scale_x,
        static_cast<float>(py - *vp_y) / *scale_y
    };
    // Camera::ScreenToWorldParallax(Camera* this, Vector2* out, Vector2 screen, float parallax)
    using ScreenToWorldFn = Vec2f* (*)(Addr, Vec2f*, Vec2f, float);
    Vec2f result{};
    reinterpret_cast<ScreenToWorldFn>(base + 0x2b86c0)(camera, &result, screen_pt, 1.0f);
    if (!std::isfinite(result.x) || !std::isfinite(result.y)) return false;
    world_out = result;
    return true;
}

inline sol::table read_local(sol::this_state script) {
    auto out = sol::state_view(script).create_table();
    const Addr base = h2t_observe::game_base
        ? h2t_observe::game_base
        : reinterpret_cast<Addr>(GetModuleHandleW(nullptr));
    const bool apply_dz = base && read<std::uint8_t>(base + 0x837e0a).value_or(1u) != 0;
    double dz = apply_dz ? static_cast<double>(read<float>(base + 0x837e0c).value_or(0.2f)) : 0.0;
    if (!std::isfinite(dz) || dz < 0.0) dz = 0.2;
    if (dz > 0.9) dz = 0.9;

    out["padConnected"] = false;
    out["moveX"] = 0.0;
    out["moveY"] = 0.0;
    out["aimX"] = 0.0;
    out["aimY"] = 0.0;
    out["padButtons"] = 0u;
    out["mouseActive"] = false;

    if (Controller* pad = find_physical_controller()) {
        out["padConnected"] = true;
        const double lx = static_cast<double>(sdl.axis(pad, 0)) / 32767.0;
        const double ly = static_cast<double>(sdl.axis(pad, 1)) / 32767.0;
        const double rx = static_cast<double>(sdl.axis(pad, 2)) / 32767.0;
        const double ry = static_cast<double>(sdl.axis(pad, 3)) / 32767.0;
        const auto move = h2t_active::filter_stick(lx, ly, dz, false);
        const auto aim = h2t_active::filter_stick(rx, ry, dz > 0.0 ? dz : 0.2, true);
        out["moveX"] = move.x;
        out["moveY"] = move.y;
        out["aimX"] = aim.x;
        out["aimY"] = aim.y;

        unsigned mask = 0u;
        if (sdl.button(pad, 1) != 0) mask |= 1u;   // Attack1 (B)
        if (sdl.button(pad, 2) != 0) mask |= 2u;   // Attack2 (X)
        if (sdl.button(pad, 3) != 0) mask |= 4u;   // Attack3 (Y)
        if (sdl.button(pad, 0) != 0) mask |= 8u;   // Rush (A)
        if (sdl.button(pad, 10) != 0) mask |= 16u; // Use (RB)
        const double rt = static_cast<double>(sdl.axis(pad, 5)) / 32767.0;
        if (rt > (dz > 0.0 ? dz : 0.2)) mask |= 32u; // Shout (RT)
        out["padButtons"] = mask;
    }

    Vec2f mouse_world{};
    if (read_foreground_mouse_world(mouse_world)) {
        out["mouseActive"] = true;
        out["cursorWorldX"] = static_cast<double>(mouse_world.x);
        out["cursorWorldY"] = static_cast<double>(mouse_world.y);
    }
    return out;
}
}
