#pragma once
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>
#include <algorithm>
#include <array>
#include <atomic>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <cstdio>
#include <new>
#include <optional>
#include <span>
#include <string_view>
#if !defined(H2T_PLAYERS_OFFLINE_TEST)
#include <safetyhook.hpp>
#else
struct SafetyHookContext {
    std::uintptr_t rax{}, rbx{}, rcx{}, rdx{}, rsi{}, rdi{}, rbp{}, rsp{}, rip{};
    std::uintptr_t r8{}, r9{}, r10{}, r11{}, r12{}, r13{}, r14{}, r15{};
};
struct SafetyHookMid {
    bool active_{};
    explicit operator bool() const noexcept { return active_; }
    bool enabled() const noexcept { return active_; }
};
namespace safetyhook {
using MidHookFn = void (*)(SafetyHookContext&);
inline SafetyHookMid create_mid(std::uintptr_t, MidHookFn) noexcept { return {}; }
} // namespace safetyhook
#endif

namespace h2t_players {
using Addr = std::uintptr_t;

// Steam v1.143476: PlayerManager reserves 4 playable lanes (0 = host, 1..3 = secondary seats).
// Controller index 4 is the retail parked sentinel; pad-less secondary Player objects stay
// parked on lane 4 so no physical or virtual gamepad ever binds to or hijacks them.
inline constexpr unsigned playable_lanes = 4;
inline constexpr std::uint8_t parked_controller = 4;

inline Addr game_base{};

inline Addr resolve_game_base() noexcept {
    if (!game_base) {
        game_base = reinterpret_cast<Addr>(GetModuleHandleW(nullptr));
    }
    return game_base;
}

template<class T>
inline std::optional<T> read(Addr address) noexcept {
    T result{};
    SIZE_T actual = 0;
    if (!address || !ReadProcessMemory(GetCurrentProcess(), reinterpret_cast<const void*>(address),
        &result, sizeof result, &actual) || actual != sizeof result) {
        return std::nullopt;
    }
    return result;
}

struct Owner {
    Addr world{}, player{}, unit{}, handler{};
    bool operator==(const Owner&) const = default;
};

using Resize = void (*)(Addr, size_t);

// Optional address overrides for offline C++ unit tests. All fields remain 0 in production,
// resolving to the pinned Steam v1.143476 RVAs relative to resolve_game_base().
struct RuntimeOverrides {
    Addr world_ptr_addr{};
    Addr manager_ptr_addr{};
    Addr player_unit_vtable{};
    Resize resize_fn{};
};

inline RuntimeOverrides& runtime_overrides() noexcept {
    static RuntimeOverrides overrides{};
    return overrides;
}

inline Addr reserved_players{};

inline void reserve_at_first_allocation(SafetyHookContext& f) noexcept {
    const auto base = reinterpret_cast<Addr>(GetModuleHandleW(nullptr));
    if (!base) return;
    game_base = base;
    if (f.rcx != base + 0x65cc1e0 || f.rdx != 2 || read<Addr>(base + 0x831dc0) != Addr{0} ||
        read<std::array<Addr, 3>>(f.rcx) != std::array<Addr, 3>{}) return;
    // The original resize(2) immediately following this callback restores the stock
    // logical size while retaining this 4-seat allocation. No Player vector has escaped yet.
    // Pad-less mode: independent of UseMouse (0x837e3e) and AllowControlHotSwap (0x837ebb).
    reinterpret_cast<Resize>(base + 0xb9af0)(f.rcx, playable_lanes);
    reserved_players = read<Addr>(f.rcx).value_or(0);
}

inline void prepare_player_capacity() noexcept {
    static SafetyHookMid initializer;
    const auto base = resolve_game_base();
    if (initializer || !base || read<Addr>(base + 0x831dc0) != Addr{0}) return;
    constexpr std::array<unsigned char, 5> expected{0xe8, 0x90, 0x11, 0x06, 0x00};
    if (read<std::array<unsigned char, 5>>(base + 0x5895b) != expected) return;
    initializer = safetyhook::create_mid(base + 0x5895b, reserve_at_first_allocation);
}

struct Slots {
    Addr world{}, manager{}, players{}, handlers{};
    bool operator==(const Slots&) const = default;

    static std::optional<Slots> current() noexcept {
        const auto& ov = runtime_overrides();
        const auto base = resolve_game_base();
        const auto world_addr = ov.world_ptr_addr ? ov.world_ptr_addr : (base ? base + 0x4dcc1b0 : Addr{0});
        const auto manager_addr = ov.manager_ptr_addr ? ov.manager_ptr_addr : (base ? base + 0x831dc0 : Addr{0});
        if (!world_addr || !manager_addr) return {};
        const auto world = read<Addr>(world_addr).value_or(0);
        const auto manager = read<Addr>(manager_addr).value_or(0);
        if (!world || !manager) return {};
        const auto players = read<Addr>(manager + 0x18).value_or(0);
        const auto handlers = read<Addr>(manager).value_or(0);
        const auto end = read<Addr>(manager + 0x20).value_or(0);
        // Pad-less multi-seat: validate Player vector (2..4 lanes) without requiring
        // physical or virtual InputHandler slots on manager+0x00/0x08.
        if (!players || end < players + 2 * sizeof(Addr) || (end - players) % sizeof(Addr) ||
            end > players + playable_lanes * sizeof(Addr)) return {};
        return Slots{world, manager, players, handlers};
    }

    unsigned size() const noexcept {
        return unsigned((read<Addr>(manager + 0x20).value_or(players) - players) / sizeof(Addr));
    }

    unsigned capacity() const noexcept {
        return players == reserved_players && read<Addr>(manager + 0x28) == players + playable_lanes * sizeof(Addr)
            ? playable_lanes : size();
    }

    bool ensure(unsigned lane) const noexcept {
        if (lane < size()) return true;
        if (lane >= capacity()) return false;
        const auto& ov = runtime_overrides();
        const auto resize = ov.resize_fn
            ? ov.resize_fn
            : (resolve_game_base() ? reinterpret_cast<Resize>(game_base + 0xb9af0) : nullptr);
        if (!resize) return false;
        resize(manager + 0x18, lane + 1);
        return current() == *this && lane < size();
    }

    std::optional<Owner> primary(int hero_id) const noexcept {
        const auto player = read<Addr>(players).value_or(0);
        const auto handler = handlers ? read<Addr>(handlers).value_or(0) : Addr{0};
        if (hero_id <= 0 || !player || read<std::uint8_t>(player + 3) != 0) return {};
        const auto unit = read<Addr>(player + 0x18).value_or(0);
        if (!unit || read<int>(unit + 0x48) != hero_id) return {};
        return Owner{world, player, unit, handler};
    }
};

// The factory owns the allocations. Use this registration on the original game
// thread between stock dispatches, after both original World/UnitManager lookups
// identify the factory result. Pad-less secondary seats require zero InputHandler
// or AssignController bindings. Unpublish before UnitManager::Remove.
class SecondarySlot {
    Slots slots_{};
    Owner primary_{}, secondary_{};
    int unit_id_{};
    std::uint64_t generation_{};
    DWORD thread_{};
    bool published_{};
    unsigned lane_{};

    static bool replace(Addr cell, Addr expected, Addr next) noexcept {
        return reinterpret_cast<Addr>(InterlockedCompareExchangePointer(
            reinterpret_cast<void* volatile*>(cell), reinterpret_cast<void*>(next),
            reinterpret_cast<void*>(expected))) == expected;
    }

    bool same_tables() const noexcept {
        return thread_ == GetCurrentThreadId() && Slots::current() == slots_;
    }

    bool assigned(const Slots& slots, const Owner& owner, int id) const noexcept {
        const auto& ov = runtime_overrides();
        const auto vtable = ov.player_unit_vtable
            ? ov.player_unit_vtable
            : (resolve_game_base() ? game_base + 0x4ef178 : Addr{0});
        if (!vtable) return false;
        // Pad-less invariant: owner.handler == 0 and Player::mControllerIndex stays at
        // parked_controller (4), decoupling secondary PlayerUnits from gamepad hardware.
        return owner.world == slots.world && id > 0 && owner.player && owner.unit &&
            owner.handler == Addr{0} &&
            read<Addr>(owner.unit) == vtable && read<int>(owner.unit + 0x48) == id &&
            read<Addr>(owner.unit + 0x658) == owner.player &&
            read<std::uint8_t>(owner.player + 3) == parked_controller;
    }

public:
    explicit SecondarySlot(unsigned lane) : lane_(lane) {}
    SecondarySlot(const SecondarySlot&) = delete;
    SecondarySlot& operator=(const SecondarySlot&) = delete;

    unsigned lane() const noexcept { return lane_; }
    bool is_published() const noexcept { return published_ && thread_ != 0; }
    std::uint64_t generation() const noexcept { return generation_; }
    int unit_id() const noexcept { return thread_ ? unit_id_ : 0; }

    bool accepts(const Slots& current, const Owner& primary) const noexcept {
        if (lane_ == 0 || lane_ >= playable_lanes) return false;
        if (lane_ >= current.size()) return !thread_;
        const auto entry = read<Addr>(current.players + lane_ * sizeof(Addr));
        if (!thread_) return entry == Addr{0};
        return published_ && thread_ == GetCurrentThreadId() && current == slots_ &&
            primary == primary_ && read<Addr>(primary.unit + 0x658) == primary.player &&
            entry == secondary_.player && assigned(current, secondary_, unit_id_) &&
            read<Addr>(secondary_.player + 0x18) == secondary_.unit;
    }

    enum class Publication { refused, published, detach_pending };
    Publication publish(std::uint64_t generation, int host_id, const Owner& host,
                        int id, const Owner& guest) noexcept {
        if (lane_ == 0 || lane_ >= playable_lanes || thread_ || generation <= generation_ ||
            id == host_id || guest.player == host.player || guest.unit == host.unit ||
            guest.handler != Addr{0}) {
            return Publication::refused;
        }
        const auto slots = Slots::current();
        if (!slots || lane_ >= slots->size() || slots->primary(host_id) != host ||
            read<Addr>(host.unit + 0x658) != host.player ||
            !assigned(*slots, guest, id) ||
            read<Addr>(slots->players + lane_ * sizeof(Addr)) != Addr{0} ||
            read<Addr>(guest.player + 0x18) != Addr{0}) {
            return Publication::refused;
        }
        if (!replace(guest.player + 0x18, 0, guest.unit)) return Publication::refused;
        slots_ = *slots;
        primary_ = host;
        generation_ = generation;
        secondary_ = guest;
        unit_id_ = id;
        thread_ = GetCurrentThreadId();
        published_ = replace(slots_.players + lane_ * sizeof(Addr), 0, guest.player);
        if (published_) return Publication::published;
        return unpublish(generation) ? Publication::refused : Publication::detach_pending;
    }

    // A failed detach retains the identity for retry and the caller must keep
    // the Player and Unit alive until this returns true.
    bool unpublish(std::uint64_t generation) noexcept {
        if (!generation || generation != generation_) return false;
        if (!thread_) return true;
        if (!same_tables()) return false;
        const auto primary = read<Addr>(slots_.players);
        if (!primary || *primary == secondary_.player) return false;
        if (published_ && !replace(slots_.players + lane_ * sizeof(Addr), secondary_.player, 0)) return false;
        published_ = false;
        const auto entry = read<Addr>(slots_.players + lane_ * sizeof(Addr));
        if (!entry || *entry == secondary_.player ||
            !replace(secondary_.player + 0x18, secondary_.unit, 0)) return false;
        thread_ = 0;
        return true;
    }
};

inline auto reservations() {
    static std::array<std::optional<SecondarySlot>, playable_lanes> slots;
    return std::span(slots);
}

inline SecondarySlot& reservation(unsigned lane) {
    auto& slot = reservations()[lane];
    if (!slot) slot.emplace(lane);
    return *slot;
}
} // namespace h2t_players
