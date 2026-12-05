#include "../native/live-pause/live_pause_hooks.hpp"

#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <stdexcept>

namespace {

void check(bool ok, const char* msg) {
    if (!ok) {
        std::fprintf(stderr, "FAIL: %s\n", msg);
        std::exit(1);
    }
}

void test_default_disabled_singleplayer_passthrough() {
    using namespace h2t_live_pause;

    State st{};
    check(!st.is_enabled(), "g_live_pause_enabled defaults to false");

    // Hook 1: PauseScreen::PauseScreen stops world[0] -> 0 and does NOT restore in singleplayer.
    std::uint8_t world_active = 1u;
    int orig_ctor_calls = 0;
    void* obj = intercept_pause_screen_ctor(st, &world_active, [&]() -> void* {
        ++orig_ctor_calls;
        world_active = 0u; // stock World::Stop()
        return reinterpret_cast<void*>(0x100003ull);
    });
    check(obj != nullptr && orig_ctor_calls == 1, "singleplayer Hook 1 calls orig ctor");
    check(world_active == 0u, "singleplayer PauseScreen freezes world[0] = 0");

    // Hook 2: PlayerManager::HandleInput passes world[0] unchanged when disabled.
    world_active = 1u;
    std::uint8_t seen_world = 99u;
    intercept_player_manager_handle_input(st, &world_active, /*pause_screen_open=*/true, [&]() {
        seen_world = world_active;
    });
    check(seen_world == 1u && world_active == 1u, "singleplayer Hook 2 100% passthrough");

    // Hook 3: World::Update passes UseMouse unchanged when disabled.
    std::uint8_t use_mouse = 0u;
    std::uint8_t seen_use_mouse = 99u;
    intercept_world_update(st, &use_mouse, /*pause_screen_open=*/true, [&]() {
        seen_use_mouse = use_mouse;
    });
    check(seen_use_mouse == 0u && use_mouse == 0u, "singleplayer Hook 3 100% passthrough");

    const auto m = st.metrics.snapshot();
    check(m.hook1_passthrough == 1u && m.hook1_world_restored == 0u, "Hook 1 passthrough metrics");
    check(m.hook2_passthrough == 1u && m.hook2_scripts_masked == 0u, "Hook 2 passthrough metrics");
    check(m.hook3_passthrough == 1u && m.hook3_reentrant_guarded == 0u, "Hook 3 passthrough metrics");
}

void test_hook1_restores_world_only_when_previously_running() {
    using namespace h2t_live_pause;

    State st{};
    st.set_enabled(true);
    check(st.is_enabled(), "live pause enabled");

    // Case A: world[0] == 1 before PauseScreen -> World::Stop sets 0 -> Hook 1 restores 1.
    std::uint8_t world_active = 1u;
    void* obj = intercept_pause_screen_ctor(st, &world_active, [&]() -> void* {
        world_active = 0u; // stock World::Stop()
        return reinterpret_cast<void*>(0x1234ull);
    });
    check(obj == reinterpret_cast<void*>(0x1234ull), "Hook 1 returns constructed ptr");
    check(world_active == 1u, "Hook 1 restores world[0] = 1 after PauseScreen::PauseScreen");

    // Case B: world[0] was ALREADY 0 (e.g., error/cloud-save dialog) -> stays 0!
    std::uint8_t already_stopped = 0u;
    intercept_pause_screen_ctor(st, &already_stopped, [&]() -> void* {
        already_stopped = 0u;
        return reinterpret_cast<void*>(0x5678ull);
    });
    check(already_stopped == 0u, "Hook 1 does not unfreeze already-stopped world");

    const auto m = st.metrics.snapshot();
    check(m.hook1_calls == 2u && m.hook1_world_restored == 1u && m.hook1_passthrough == 0u,
          "Hook 1 metrics match");
}

void test_hook2_masks_scripts_during_pause_and_preserves_menu_input() {
    using namespace h2t_live_pause;

    State st{};
    st.set_enabled(true);

    std::uint8_t world_active = 1u;
    bool input_handler_updated = false;
    bool script_controls_dispatched = false;

    auto simulate_player_mgr_handle_input = [&](bool pause_open) {
        input_handler_updated = false;
        script_controls_dispatched = false;
        intercept_player_manager_handle_input(st, &world_active, pause_open, [&]() {
            // Loop 1: InputHandler::HandleInput never reads world[0], always runs for menu nav.
            input_handler_updated = true;
            // Tail (0x1CCF73..0x1CCFE5): CheckControlPressed/Released only runs if world[0] != 0.
            if (world_active != 0u) {
                script_controls_dispatched = true;
            }
        });
    };

    // 1. PauseScreen (or submenu like MiscSettingsScreen / KeyMappingScreen) is on stack:
    //    InputHandler updates for menu navigation, but Lua script controls are suppressed!
    simulate_player_mgr_handle_input(/*pause_open=*/true);
    check(input_handler_updated, "menu InputHandler::HandleInput stays active");
    check(!script_controls_dispatched, "CheckControlPressed/Released suppressed while PauseScreen open");
    check(world_active == 1u, "world[0] restored immediately after PlayerManager::HandleInput");

    // 2. Closing PauseScreen returns GetScreen(0x100003) == nullptr -> normal script dispatch resumes.
    simulate_player_mgr_handle_input(/*pause_open=*/false);
    check(input_handler_updated, "InputHandler active after closing menu");
    check(script_controls_dispatched, "script controls resume cleanly when PauseScreen closes");
    check(world_active == 1u, "world[0] remains 1");

    // 3. Exception safety: ByteMaskGuard restores world[0] even if orig throws.
    bool caught = false;
    try {
        intercept_player_manager_handle_input(st, &world_active, /*pause_open=*/true, [&]() {
            check(world_active == 0u, "world[0] masked inside inner call");
            throw std::runtime_error("boom");
        });
    } catch (const std::runtime_error&) {
        caught = true;
    }
    check(caught && world_active == 1u, "ByteMaskGuard restores world[0] on unwind");

    const auto m = st.metrics.snapshot();
    check(m.hook2_calls == 3u && m.hook2_scripts_masked == 2u && m.hook2_passthrough == 1u,
          "Hook 2 metrics match");
}

void test_hook3_guards_world_update_duplicate_pause_popup() {
    using namespace h2t_live_pause;

    State st{};
    st.set_enabled(true);

    // Simulate UseMouse == false and disconnected controller (player[1] == 0).
    std::uint8_t use_mouse = 0u;
    bool player_active = false;
    int pause_screens_created = 0;

    auto simulate_world_update = [&](bool pause_open) {
        intercept_world_update(st, &use_mouse, pause_open, [&]() {
            // Exact condition at 0x2CA50B..0x2CA663: UseMouse == 0 && !player_active
            if (use_mouse == 0u && !player_active) {
                ++pause_screens_created;
            }
        });
    };

    // Frame 1: PauseScreen is NOT open yet, controller disconnected -> opens 1 PauseScreen.
    simulate_world_update(/*pause_open=*/false);
    check(pause_screens_created == 1, "first PauseScreen allowed when none is open");
    check(use_mouse == 0u, "UseMouse remains false");

    // Frame 2 & 3: PauseScreen IS open, controller still disconnected -> must NOT stack a 2nd PauseScreen!
    simulate_world_update(/*pause_open=*/true);
    simulate_world_update(/*pause_open=*/true);
    check(pause_screens_created == 1, "no duplicate PauseScreen constructed while already open");
    check(use_mouse == 0u, "UseMouse restored to false after World::Update");

    // When UseMouse == true (1), guard is a no-op passthrough.
    std::uint8_t mouse_on = 1u;
    intercept_world_update(st, &mouse_on, /*pause_open=*/true, [&]() {
        check(mouse_on == 1u, "UseMouse == 1 stays 1");
    });
    check(mouse_on == 1u, "UseMouse == 1 unchanged after call");

    const auto m = st.metrics.snapshot();
    check(m.hook3_calls == 4u && m.hook3_reentrant_guarded == 2u && m.hook3_passthrough == 2u,
          "Hook 3 metrics match");
}

void test_reset_returns_to_singleplayer_default() {
    using namespace h2t_live_pause;

    State st{};
    st.set_enabled(true);
    std::uint8_t world_active = 1u;
    intercept_pause_screen_ctor(st, &world_active, [&]() -> void* {
        world_active = 0u;
        return nullptr;
    });
    check(world_active == 1u, "enabled before reset");

    st.reset();
    check(!st.is_enabled(), "reset disables live pause");
    check(st.metrics.snapshot().hook1_calls == 0u, "reset clears metrics");
}

} // namespace

int main() {
    test_default_disabled_singleplayer_passthrough();
    test_hook1_restores_world_only_when_previously_running();
    test_hook2_masks_scripts_during_pause_and_preserves_menu_input();
    test_hook3_guards_world_update_duplicate_pause_popup();
    test_reset_returns_to_singleplayer_default();
    std::printf("OK native_live_pause_hooks (5 suites, Hook1-3 + RAII + default passthrough)\n");
    return 0;
}
