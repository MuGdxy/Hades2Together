#pragma once

// Hell2Modding integration layer for H2T headless authority hooks (H1-H6).
// Included from Hell2Modding's src/lua_extensions/bindings/hades/data.cpp
// (see native/headless/loader.patch).
//
// Strictly gated by environment variables (H2T_HEADLESS=1 / H2T_INSTANCE_ID).
// When unset, zero detours alter retail behavior. Never patches Hades2.exe on
// disk and never touches SteamStub .bind or any DRM.

#include "headless_hooks.hpp"

#include <cstdint>
#include <mutex>

#ifdef H2T_HEADLESS_IN_HELL2MODDING
#include <dxgi1_4.h>
#include <hooks/hooking.hpp>
#include <memory/gm_address.hpp>
#include <sol/sol.hpp>

namespace h2t_headless_loader {

// ---------------------------------------------------------------------------
// H6: kernel32.dll!CreateMutexA (InitWindow 0x3028F5 "Local\sg_Hades II")
// ---------------------------------------------------------------------------
inline HANDLE WINAPI hook_CreateMutexA(
    LPSECURITY_ATTRIBUTES attrs,
    BOOL initial_owner,
    LPCSTR lp_name) {
    return h2t_headless::intercept_create_mutex_a(
        h2t_headless::global_state(),
        attrs,
        initial_owner,
        lp_name,
        big::g_hooking->get_original<hook_CreateMutexA>());
}

// ---------------------------------------------------------------------------
// H1: IDXGIAdapter1::GetDesc1 (via IDXGIFactory1::EnumAdapters1 / CreateDXGIFactory2)
// Clears DXGI_ADAPTER_FLAG_SOFTWARE (0x2) when H2T_HEADLESS_ALLOW_WARP=1 so
// Windows WARP and Linux vkd3d-proton + Mesa Lavapipe pass getAvailableAdapters
// (0x1F3D6), AddDeviceFast (0x1F707), and AddDevice (0x202D8).
// ---------------------------------------------------------------------------
inline HRESULT STDMETHODCALLTYPE hook_IDXGIAdapter1_GetDesc1(
    IDXGIAdapter1* self,
    DXGI_ADAPTER_DESC1* desc) {
    return h2t_headless::intercept_get_desc1(
        h2t_headless::global_state(),
        self,
        desc,
        big::g_hooking->get_original<hook_IDXGIAdapter1_GetDesc1>());
}

inline void install_h1_adapter_vtable_hook() {
    if (!h2t_headless::global_state().config.allow_warp) {
        return;
    }
    IDXGIFactory4* factory = nullptr;
    if (FAILED(CreateDXGIFactory1(__uuidof(IDXGIFactory4), reinterpret_cast<void**>(&factory))) || !factory) {
        return;
    }
    IDXGIAdapter1* adapter = nullptr;
    if (FAILED(factory->EnumWarpAdapter(__uuidof(IDXGIAdapter1), reinterpret_cast<void**>(&adapter))) || !adapter) {
        factory->EnumAdapters1(0, &adapter);
    }
    if (adapter) {
        // IDXGIAdapter1::GetDesc1 is vtable slot 10 (IUnknown:0-2, IDXGIObject:3-6, IDXGIAdapter:7-9, GetDesc1:10).
        void** vtbl = *reinterpret_cast<void***>(adapter);
        if (vtbl && vtbl[10]) {
            big::hooking::detour_hook_helper::add_queue<hook_IDXGIAdapter1_GetDesc1>(
                "H2T_IDXGIAdapter1_GetDesc1", vtbl[10]);
        }
        adapter->Release();
    }
    factory->Release();
}

// ---------------------------------------------------------------------------
// H2 + H3: sgg::IrisMainApp::Update (RVA 0x304EB0) / sgg::App::Update (0x63110)
// Keeps gWindowDesc->minimized (+0x40) cleared when H2T_HEADLESS_NO_MINIMIZE_PAUSE=1
// and pumps the registered Lua frame() callback when H2T_HEADLESS_APP_UPDATE_PUMP=1.
// ---------------------------------------------------------------------------
inline void hook_sgg_IrisMainApp_Update(void* this_ptr, float dt) {
    auto& st = h2t_headless::global_state();
    if (st.config.no_minimize_pause) {
        const auto win_desc_sym = big::hades2_symbol_to_address["gWindowDesc"];
        if (win_desc_sym) {
            auto** desc_pp = win_desc_sym.as<std::uint8_t**>();
            if (desc_pp && *desc_pp) {
                std::uint8_t* min_flag = *desc_pp + h2t_headless::targets::kOffsetWindowDescMinimized;
                h2t_headless::should_pause_for_minimized(st, min_flag, *min_flag != 0u);
            }
        }
    }
    big::g_hooking->get_original<hook_sgg_IrisMainApp_Update>()(this_ptr, dt);
    h2t_headless::on_app_update(st, static_cast<double>(dt));
}

// ---------------------------------------------------------------------------
// H4: sgg::RenderCommands::Run (0x1FE4C0) + sgg::ForgeRenderer::CmdRecord_EndFrame (0x1F9EB0)
// Red Line 2 preserved: sgg::App::Draw (0x63EE5) is NEVER skipped so
// EntityCommandBuffer::RunCommands always executes normally.
// ---------------------------------------------------------------------------
inline void hook_sgg_RenderCommands_Run(void* this_ptr) {
    auto& st = h2t_headless::global_state();
    if (!st.config.null_render) {
        st.metrics.h4_passthrough.fetch_add(1, std::memory_order_relaxed);
        big::g_hooking->get_original<hook_sgg_RenderCommands_Run>()(this_ptr);
        return;
    }
    const auto read_sym  = big::hades2_symbol_to_address["sgg::RenderCommands::READ"];
    const auto write_sym = big::hades2_symbol_to_address["sgg::RenderCommands::WRITE"];
    h2t_headless::RenderCommandRing ring{
        read_sym  ? read_sym.as<std::uint64_t*>()        : nullptr,
        write_sym ? write_sym.as<const std::uint64_t*>() : nullptr,
        {}
    };
    h2t_headless::intercept_render_commands_run(st, ring, [&]() {
        big::g_hooking->get_original<hook_sgg_RenderCommands_Run>()(this_ptr);
    });
}

inline void hook_sgg_ForgeRenderer_CmdRecord_EndFrame(void* this_ptr) {
    auto& st = h2t_headless::global_state();
    h2t_headless::intercept_cmd_record_end_frame(st, [&]() {
        big::g_hooking->get_original<hook_sgg_ForgeRenderer_CmdRecord_EndFrame>()(this_ptr);
    });
}

// ---------------------------------------------------------------------------
// H5: sgg::GameAssetManager::ReadTexture2D (0x1A4F20)
// Preserves LoadManifest (0x1A3842) for atlas names/dimensions while stubbing
// pixel decompression & GPU uploads onto a single 1x1 placeholder texture.
// ---------------------------------------------------------------------------
inline void* hook_sgg_GameAssetManager_ReadTexture2D(
    void* this_ptr, void* stream, void* desc, void* out_tex) {
    auto& st = h2t_headless::global_state();
    if (!st.config.null_texture) {
        st.metrics.h5_passthrough.fetch_add(1, std::memory_order_relaxed);
        return big::g_hooking->get_original<hook_sgg_GameAssetManager_ReadTexture2D>()(
            this_ptr, stream, desc, out_tex);
    }
    std::uint64_t stub_handle = 0u;
    const h2t_headless::TextureRequest req{"pkg_tex", 0u, 0u, 0u};
    h2t_headless::intercept_read_texture_2d(st, req, &stub_handle, {});
    return out_tex;
}

// Called early in Hell2Modding my_main() before StartApp / initRenderer.
inline void install_early_hooks() {
    auto& st = h2t_headless::global_state();
    if (!st.configure_from_env()) {
        return;
    }
    if (st.config.mutex_isolation) {
        const HMODULE k32 = GetModuleHandleW(L"kernel32.dll");
        void* target = k32 ? reinterpret_cast<void*>(GetProcAddress(k32, "CreateMutexA")) : nullptr;
        if (target) {
            big::hooking::detour_hook_helper::add_queue<hook_CreateMutexA>("H2T_CreateMutexA", target);
        }
    }
    install_h1_adapter_vtable_hook();
}

// Called in my_main() after PDB symbol table big::hades2_symbol_to_address is loaded.
inline void install_symbol_hooks() {
    const auto& cfg = h2t_headless::global_state().config;
    if (!cfg.any_hook_enabled()) {
        return;
    }
    if (cfg.no_minimize_pause || cfg.app_update_pump) {
        if (const auto sym = big::hades2_symbol_to_address["sgg::IrisMainApp::Update"]) {
            big::hooking::detour_hook_helper::add_queue<hook_sgg_IrisMainApp_Update>(
                "H2T_IrisMainApp_Update", sym.as<void*>());
        }
    }
    if (cfg.null_render) {
        if (const auto sym = big::hades2_symbol_to_address["sgg::RenderCommands::Run"]) {
            big::hooking::detour_hook_helper::add_queue<hook_sgg_RenderCommands_Run>(
                "H2T_RenderCommands_Run", sym.as<void*>());
        }
        if (const auto sym = big::hades2_symbol_to_address["sgg::ForgeRenderer::CmdRecord_EndFrame"]) {
            big::hooking::detour_hook_helper::add_queue<hook_sgg_ForgeRenderer_CmdRecord_EndFrame>(
                "H2T_CmdRecord_EndFrame", sym.as<void*>());
        }
    }
    if (cfg.null_texture) {
        if (const auto sym = big::hades2_symbol_to_address["sgg::GameAssetManager::ReadTexture2D"]) {
            big::hooking::detour_hook_helper::add_queue<hook_sgg_GameAssetManager_ReadTexture2D>(
                "H2T_ReadTexture2D", sym.as<void*>());
        }
    }
}

// Exposes rom.data.h2t_headless_status() and rom.data.h2t_headless_on_update(fn).
inline void bind_lua(sol::table& ns) {
    ns.set_function("h2t_headless_status", [](sol::this_state ts) {
        sol::state_view lua(ts);
        const auto& st = h2t_headless::global_state();
        const auto& c = st.config;
        const auto m = st.metrics.snapshot();
        sol::table out = lua.create_table();
        out["abi"]               = 1;
        out["enabled"]           = c.any_hook_enabled();
        out["flags"]             = c.hook_flags();
        out["allowWarp"]         = c.allow_warp;
        out["noMinimizePause"]   = c.no_minimize_pause;
        out["appUpdatePump"]     = c.app_update_pump;
        out["nullRender"]        = c.null_render;
        out["nullTexture"]       = c.null_texture;
        out["mutexIsolation"]    = c.mutex_isolation;
        out["instanceId"]        = c.instance_id;
        out["targetFps"]         = c.target_fps;
        out["h1Cleared"]         = m.h1_software_flags_cleared;
        out["h2Suppressed"]      = m.h2_minimized_suppressed;
        out["h3AppUpdates"]      = m.h3_app_updates;
        out["h3PumpInvocations"] = m.h3_pump_invocations;
        out["h4FramesSkipped"]   = m.h4_frames_skipped;
        out["h4PresentsSkipped"] = m.h4_presents_skipped;
        out["h5TexturesStubbed"] = m.h5_textures_stubbed;
        out["h5BytesSaved"]      = m.h5_bytes_saved;
        out["h6MutexRewritten"]  = m.h6_mutex_rewritten;
        return out;
    });

    ns.set_function("h2t_headless_on_update", [](sol::object fn_obj) -> std::uint64_t {
        auto& st = h2t_headless::global_state();
        if (!fn_obj.valid() || fn_obj.get_type() == sol::type::nil) {
            h2t_headless::clear_update_callback(st);
            return 0u;
        }
        sol::protected_function pf = fn_obj.as<sol::protected_function>();
        return h2t_headless::register_update_callback(st, [pf](double dt) {
            auto res = pf(dt);
            if (!res.valid()) {
                sol::error err = res;
                throw std::runtime_error(err.what());
            }
        });
    });
}

} // namespace h2t_headless_loader
#endif // H2T_HEADLESS_IN_HELL2MODDING
