#pragma once

#include <atomic>
#include <cstddef>
#include <cstdint>
#include <utility>

namespace h2t_live_pause {

// Pinned Steam v1.143476 targets (Hades2.exe SHA-256:
// A6BE16E91683E6FE3E566C5D68C1DCF8992BAB9126B856606D57B7115E9C30DC).
// Never patches Hades2.exe on disk and never touches SteamStub .bind.
namespace targets {
inline constexpr std::uint32_t kPauseScreenType       = 0x100003u;
inline constexpr std::size_t   kOffsetAppScreenManager = 0x698u;
inline constexpr std::size_t   kOffsetWorldActive      = 0x0u;

inline constexpr std::uintptr_t kRvaPauseScreenCtor          = 0x17E730u;
inline constexpr std::uintptr_t kRvaWorldStop                = 0x2CDEA0u;
inline constexpr std::uintptr_t kRvaWorldResume              = 0x2CDF30u;
inline constexpr std::uintptr_t kRvaWorldUpdate              = 0x2CA4D0u;
inline constexpr std::uintptr_t kRvaPlayerManagerHandleInput = 0x1CCE70u;
inline constexpr std::uintptr_t kRvaScreenManagerGetScreen   = 0x1489D5u;
} // namespace targets

struct MetricsSnapshot {
    // Hook 1: sgg::PauseScreen::PauseScreen
    std::uint64_t hook1_calls{0};
    std::uint64_t hook1_passthrough{0};
    std::uint64_t hook1_world_restored{0};

    // Hook 2: sgg::PlayerManager::HandleInput
    std::uint64_t hook2_calls{0};
    std::uint64_t hook2_passthrough{0};
    std::uint64_t hook2_scripts_masked{0};

    // Hook 3: sgg::World::Update local PauseScreen UI re-entrancy guard (UseMouse == false;
    // strictly local Layer-3 UI scope while PauseScreen is open, RAII-restored, zero Layer-2 impact)
    std::uint64_t hook3_calls{0};
    std::uint64_t hook3_passthrough{0};
    std::uint64_t hook3_reentrant_guarded{0};
};

struct AtomicMetrics {
    std::atomic<std::uint64_t> hook1_calls{0};
    std::atomic<std::uint64_t> hook1_passthrough{0};
    std::atomic<std::uint64_t> hook1_world_restored{0};

    std::atomic<std::uint64_t> hook2_calls{0};
    std::atomic<std::uint64_t> hook2_passthrough{0};
    std::atomic<std::uint64_t> hook2_scripts_masked{0};

    std::atomic<std::uint64_t> hook3_calls{0};
    std::atomic<std::uint64_t> hook3_passthrough{0};
    std::atomic<std::uint64_t> hook3_reentrant_guarded{0};

    void reset() noexcept {
        hook1_calls.store(0, std::memory_order_relaxed);
        hook1_passthrough.store(0, std::memory_order_relaxed);
        hook1_world_restored.store(0, std::memory_order_relaxed);
        hook2_calls.store(0, std::memory_order_relaxed);
        hook2_passthrough.store(0, std::memory_order_relaxed);
        hook2_scripts_masked.store(0, std::memory_order_relaxed);
        hook3_calls.store(0, std::memory_order_relaxed);
        hook3_passthrough.store(0, std::memory_order_relaxed);
        hook3_reentrant_guarded.store(0, std::memory_order_relaxed);
    }

    [[nodiscard]] MetricsSnapshot snapshot() const noexcept {
        MetricsSnapshot out{};
        out.hook1_calls             = hook1_calls.load(std::memory_order_relaxed);
        out.hook1_passthrough       = hook1_passthrough.load(std::memory_order_relaxed);
        out.hook1_world_restored    = hook1_world_restored.load(std::memory_order_relaxed);
        out.hook2_calls             = hook2_calls.load(std::memory_order_relaxed);
        out.hook2_passthrough       = hook2_passthrough.load(std::memory_order_relaxed);
        out.hook2_scripts_masked    = hook2_scripts_masked.load(std::memory_order_relaxed);
        out.hook3_calls             = hook3_calls.load(std::memory_order_relaxed);
        out.hook3_passthrough       = hook3_passthrough.load(std::memory_order_relaxed);
        out.hook3_reentrant_guarded = hook3_reentrant_guarded.load(std::memory_order_relaxed);
        return out;
    }
};

// RAII guard that temporarily sets a single byte to a masked value and restores
// its original value on scope exit (including exception unwind).
class ByteMaskGuard {
public:
    ByteMaskGuard(std::uint8_t* target, std::uint8_t masked_value) noexcept
        : target_(target)
        , saved_(target != nullptr ? *target : 0u) {
        if (target_ != nullptr) {
            *target_ = masked_value;
        }
    }

    ~ByteMaskGuard() noexcept {
        if (target_ != nullptr) {
            *target_ = saved_;
        }
    }

    ByteMaskGuard(const ByteMaskGuard&) = delete;
    ByteMaskGuard& operator=(const ByteMaskGuard&) = delete;
    ByteMaskGuard(ByteMaskGuard&&) = delete;
    ByteMaskGuard& operator=(ByteMaskGuard&&) = delete;

private:
    std::uint8_t* target_{nullptr};
    std::uint8_t  saved_{0u};
};

// Runtime state for live pause hooks.
// `g_live_pause_enabled` defaults to false so singleplayer/non-coop runs are
// 100% passthrough with zero behavioral changes.
struct State {
    std::atomic<bool> g_live_pause_enabled{false};
    AtomicMetrics     metrics{};

    void set_enabled(bool enabled) noexcept {
        g_live_pause_enabled.store(enabled, std::memory_order_release);
    }

    [[nodiscard]] bool is_enabled() const noexcept {
        return g_live_pause_enabled.load(std::memory_order_acquire);
    }

    void reset() noexcept {
        g_live_pause_enabled.store(false, std::memory_order_release);
        metrics.reset();
    }
};

inline State& global_state() noexcept {
    static State instance{};
    return instance;
}

// ============================================================================
// Hook 1: sgg::PauseScreen::PauseScreen (RVA 0x17E730)
// When g_live_pause_enabled is true and world[0] != 0 before construction,
// calls the original constructor (which triggers World::Stop() and sets
// world[0] = 0 alongside pause audio cues) and restores world[0] = 1 so
// World::Update, animations, puppets, and pad-less multi-seat actors stay live.
// If world[0] was already 0 (e.g. an error/save dialog), leaves it untouched.
// ============================================================================
template <typename OrigFn>
inline void* intercept_pause_screen_ctor(
    State& state,
    std::uint8_t* world_active_ptr,
    OrigFn&& orig_ctor) {
    state.metrics.hook1_calls.fetch_add(1, std::memory_order_relaxed);
    if (!state.is_enabled()) {
        state.metrics.hook1_passthrough.fetch_add(1, std::memory_order_relaxed);
        return std::forward<OrigFn>(orig_ctor)();
    }

    const bool was_running = (world_active_ptr != nullptr && *world_active_ptr != 0u);
    void* constructed = std::forward<OrigFn>(orig_ctor)();
    if (was_running && world_active_ptr != nullptr) {
        *world_active_ptr = 1u;
        state.metrics.hook1_world_restored.fetch_add(1, std::memory_order_relaxed);
    }
    return constructed;
}

// ============================================================================
// Hook 2: sgg::PlayerManager::HandleInput (RVA 0x1CCE70)
// When g_live_pause_enabled is true and PauseScreen (0x100003) is on the
// ScreenManager stack (including when a submenu like MiscSettingsScreen,
// KeyMappingScreen, ResolutionScreen, or ExitConfirmDialog is on top),
// temporarily masks world[0] = 0 across PlayerManager::HandleInput:
// - Loop 1 (InputHandler::HandleInput) does not read world[0], so keyboard/
//   mouse/gamepad menu navigation stays responsive;
// - Player::HandleInput already skips unit movement/attack because top screen
//   has AllowUnitInput (+0x261) == 0;
// - Tail Script::CheckControlPressed / CheckControlReleased (0x1CCF73..0x1CCFE5)
//   sees world[0] == 0 and is skipped, preventing input leak to gameplay Lua.
// ============================================================================
template <typename OrigFn>
inline void intercept_player_manager_handle_input(
    State& state,
    std::uint8_t* world_active_ptr,
    bool pause_screen_open,
    OrigFn&& orig_handle_input) {
    state.metrics.hook2_calls.fetch_add(1, std::memory_order_relaxed);
    if (!state.is_enabled() || !pause_screen_open ||
        world_active_ptr == nullptr || *world_active_ptr == 0u) {
        state.metrics.hook2_passthrough.fetch_add(1, std::memory_order_relaxed);
        std::forward<OrigFn>(orig_handle_input)();
        return;
    }

    ByteMaskGuard world_mask(world_active_ptr, 0u);
    state.metrics.hook2_scripts_masked.fetch_add(1, std::memory_order_relaxed);
    std::forward<OrigFn>(orig_handle_input)();
}

// ============================================================================
// Hook 3: sgg::World::Update local PauseScreen UI re-entrancy guard (RVA 0x2CA4D0, check 0x2CA50B)
// Strictly local Layer-3 UI scope (never touches Layer-2 simulation or Lua state):
// When UseMouse == false and a local controller disconnects (player[1] == 0),
// World::Update constructs a PauseScreen and calls AddScreen without checking
// GetScreen(0x100003). Vanilla relies on world[0] == 0 to avoid re-entering.
// Under live pause, temporarily masking UseMouse = 1 via RAII ByteMaskGuard
// strictly across World::Update while PauseScreen is already open skips
// 0x2CA50B..0x2CA663 cleanly and immediately restores UseMouse on scope exit,
// without mutating Player state or leaking/stacking duplicate PauseScreen instances.
// ============================================================================
template <typename OrigFn>
inline void intercept_world_update(
    State& state,
    std::uint8_t* use_mouse_ptr,
    bool pause_screen_open,
    OrigFn&& orig_world_update) {
    state.metrics.hook3_calls.fetch_add(1, std::memory_order_relaxed);
    if (!state.is_enabled() || !pause_screen_open ||
        use_mouse_ptr == nullptr || *use_mouse_ptr != 0u) {
        state.metrics.hook3_passthrough.fetch_add(1, std::memory_order_relaxed);
        std::forward<OrigFn>(orig_world_update)();
        return;
    }

    ByteMaskGuard use_mouse_mask(use_mouse_ptr, 1u);
    state.metrics.hook3_reentrant_guarded.fetch_add(1, std::memory_order_relaxed);
    std::forward<OrigFn>(orig_world_update)();
}

} // namespace h2t_live_pause
