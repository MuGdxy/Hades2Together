#pragma once

// Hell2Modding integration layer for H2T live pause menu hooks.
// Included from Hell2Modding's src/lua_extensions/bindings/hades/data.cpp
// (see native/live-pause/loader.patch).
//
// Strictly gated by rom.data.h2t_set_live_pause(bool). Defaults to false so
// singleplayer and unjoined sessions see 100% passthrough retail behavior.

#include "live_pause_hooks.hpp"

#include <cstdint>

#ifdef H2T_LIVE_PAUSE_IN_HELL2MODDING
#include <Windows.h>
#include <hades2/pdb_symbol_map.hpp>
#include <hooks/hooking.hpp>
#include <memory/gm_address.hpp>
#include <sol/sol.hpp>
#include <string>

namespace h2t_live_pause_loader {

struct ResolvedAddresses {
    std::uint8_t** world_pp{nullptr};
    void* (*app_instance)(){nullptr};
    void* (*get_screen)(void*, std::uint32_t){nullptr};
    std::uint8_t* use_mouse{nullptr};
    bool resolved{false};
};

inline ResolvedAddresses& resolved_addresses() noexcept {
    static ResolvedAddresses addrs{};
    return addrs;
}

inline gmAddress find_sym_by_rva_or_unique(const char* base_name, std::uintptr_t expected_rva) noexcept {
    const auto exe_base = reinterpret_cast<std::uintptr_t>(GetModuleHandleW(nullptr));
    gmAddress first_hit{};
    int count = 0;
    for (int idx = 1; idx <= 8; ++idx) {
        std::string key = (idx == 1)
            ? std::string(base_name)
            : (std::string(base_name) + "_" + std::to_string(idx));
        const auto it = big::hades2_symbol_to_address.find(key);
        if (it == big::hades2_symbol_to_address.end()) {
            break;
        }
        ++count;
        if (idx == 1) {
            first_hit = it->second;
        }
        if (exe_base != 0 && expected_rva != 0) {
            const auto addr = it->second.as<std::uintptr_t>();
            if (addr > exe_base && (addr - exe_base) == expected_rva) {
                return it->second;
            }
        }
    }
    // Only fall back to the first match if the symbol is NOT overloaded;
    // never bind an ambiguous overload (e.g. GetScreen(eastl::string&) vs GetScreen(ScreenType::Enum)).
    return (count == 1) ? first_hit : gmAddress{};
}

inline void resolve_symbols() noexcept {
    auto& addrs = resolved_addresses();
    const auto find_sym = [](const char* name) -> gmAddress {
        const auto it = big::hades2_symbol_to_address.find(name);
        return (it != big::hades2_symbol_to_address.end()) ? it->second : gmAddress{};
    };

    if (const auto sym = find_sym("sgg::world")) {
        addrs.world_pp = sym.as<std::uint8_t**>();
    }
    if (const auto sym = find_sym("sgg::App::Instance")) {
        addrs.app_instance = sym.as_func<void*()>();
    }
    if (const auto sym = find_sym_by_rva_or_unique(
            "sgg::ScreenManager::GetScreen",
            h2t_live_pause::targets::kRvaScreenManagerGetScreen)) {
        addrs.get_screen = sym.as_func<void*(void*, std::uint32_t)>();
    }
    // Local Layer-3 UI only: used solely by Hook 3's RAII ByteMaskGuard while
    // PauseScreen (0x100003) is open to prevent duplicate pause popups; never
    // exposed to Lua and never enters Layer-2 gameplay simulation.
    if (const auto sym = find_sym("sgg::ConfigOptions::UseMouse")) {
        addrs.use_mouse = sym.as<std::uint8_t*>();
    }
    addrs.resolved = true;
}

inline std::uint8_t* resolve_world_active_ptr() noexcept {
    const auto& addrs = resolved_addresses();
    if (!addrs.world_pp) {
        return nullptr;
    }
    std::uint8_t* world = *addrs.world_pp;
    return (world != nullptr) ? (world + h2t_live_pause::targets::kOffsetWorldActive) : nullptr;
}

inline bool is_pause_menu_open_native() noexcept {
    const auto& addrs = resolved_addresses();
    if (!addrs.app_instance || !addrs.get_screen) {
        return false;
    }
    void* app = addrs.app_instance();
    if (!app) {
        return false;
    }
    auto* screen_mgr = *reinterpret_cast<void* const*>(
        reinterpret_cast<const std::uint8_t*>(app) + h2t_live_pause::targets::kOffsetAppScreenManager);
    if (!screen_mgr) {
        return false;
    }
    return addrs.get_screen(screen_mgr, h2t_live_pause::targets::kPauseScreenType) != nullptr;
}

// ---------------------------------------------------------------------------
// Hook 1: sgg::PauseScreen::PauseScreen (RVA 0x17E730)
// ---------------------------------------------------------------------------
inline void* hook_sgg_PauseScreen_PauseScreen(
    void* this_ptr,
    void* screen_manager,
    const void* screen_name) {
    return h2t_live_pause::intercept_pause_screen_ctor(
        h2t_live_pause::global_state(),
        resolve_world_active_ptr(),
        [&]() {
            return big::g_hooking->get_original<hook_sgg_PauseScreen_PauseScreen>()(
                this_ptr, screen_manager, screen_name);
        });
}

// ---------------------------------------------------------------------------
// Hook 2: sgg::PlayerManager::HandleInput (RVA 0x1CCE70)
// ---------------------------------------------------------------------------
inline void hook_sgg_PlayerManager_HandleInput(void* this_ptr, float dt) {
    auto& st = h2t_live_pause::global_state();
    const bool pause_open = st.is_enabled() && is_pause_menu_open_native();
    h2t_live_pause::intercept_player_manager_handle_input(
        st,
        resolve_world_active_ptr(),
        pause_open,
        [&]() {
            big::g_hooking->get_original<hook_sgg_PlayerManager_HandleInput>()(this_ptr, dt);
        });
}

// ---------------------------------------------------------------------------
// Hook 3: sgg::World::Update local PauseScreen UI re-entrancy guard (RVA 0x2CA4D0)
// Strictly local Layer-3 UI cursor/popup guard; UseMouse is RAII-restored on exit.
// ---------------------------------------------------------------------------
inline void hook_sgg_World_Update(void* this_ptr, float dt) {
    auto& st = h2t_live_pause::global_state();
    const bool pause_open = st.is_enabled() && is_pause_menu_open_native();
    h2t_live_pause::intercept_world_update(
        st,
        resolved_addresses().use_mouse,
        pause_open,
        [&]() {
            big::g_hooking->get_original<hook_sgg_World_Update>()(this_ptr, dt);
        });
}

// Called in my_main() after PDB symbol table big::hades2_symbol_to_address is loaded.
inline void install_symbol_hooks() {
    resolve_symbols();

    if (const auto sym = find_sym_by_rva_or_unique(
            "sgg::PauseScreen::PauseScreen",
            h2t_live_pause::targets::kRvaPauseScreenCtor)) {
        big::hooking::detour_hook_helper::add_queue<hook_sgg_PauseScreen_PauseScreen>(
            "H2T_PauseScreen_Ctor", sym.as<void*>());
    }
    if (const auto sym = find_sym_by_rva_or_unique(
            "sgg::PlayerManager::HandleInput",
            h2t_live_pause::targets::kRvaPlayerManagerHandleInput)) {
        big::hooking::detour_hook_helper::add_queue<hook_sgg_PlayerManager_HandleInput>(
            "H2T_PlayerManager_HandleInput", sym.as<void*>());
    }
    if (const auto sym = find_sym_by_rva_or_unique(
            "sgg::World::Update",
            h2t_live_pause::targets::kRvaWorldUpdate)) {
        big::hooking::detour_hook_helper::add_queue<hook_sgg_World_Update>(
            "H2T_World_Update_PauseGuard", sym.as<void*>());
    }
}

// Exposes rom.data.h2t_set_live_pause(bool) and rom.data.h2t_is_pause_menu_open().
inline void bind_lua(sol::table& ns) {
    ns.set_function("h2t_set_live_pause", [](bool enabled) {
        h2t_live_pause::global_state().set_enabled(enabled);
    });
    ns.set_function("h2t_is_pause_menu_open", []() -> bool {
        return is_pause_menu_open_native();
    });
    ns.set_function("h2t_live_pause_status", [](sol::this_state ts) {
        sol::state_view lua(ts);
        const auto& st = h2t_live_pause::global_state();
        const auto m = st.metrics.snapshot();
        sol::table out = lua.create_table();
        out["abi"]                   = 1;
        out["enabled"]               = st.is_enabled();
        out["pauseMenuOpen"]         = is_pause_menu_open_native();
        out["hook1Calls"]            = m.hook1_calls;
        out["hook1Passthrough"]      = m.hook1_passthrough;
        out["hook1WorldRestored"]    = m.hook1_world_restored;
        out["hook2Calls"]            = m.hook2_calls;
        out["hook2Passthrough"]      = m.hook2_passthrough;
        out["hook2ScriptsMasked"]    = m.hook2_scripts_masked;
        out["hook3Calls"]            = m.hook3_calls;
        out["hook3Passthrough"]      = m.hook3_passthrough;
        out["hook3ReentrantGuarded"] = m.hook3_reentrant_guarded;
        return out;
    });
}

} // namespace h2t_live_pause_loader
#endif // H2T_LIVE_PAUSE_IN_HELL2MODDING
