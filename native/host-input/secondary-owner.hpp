#pragma once
#include "guest-descriptor.hpp"
#include <climits>

namespace h2t_players {
// One pad-less allocation per reserved secondary seat (lanes 1..3 -> 2..4 total PlayerUnits)
// in this World. Requires zero physical gamepads, zero virtual gamepads, and zero
// AssignController bindings. Unit destruction belongs to the original World/UnitManager.
class RoomGuest {
    unsigned lane_;
    std::uint64_t seat_{};
    PrivatePlayer player_;
    GuestDescriptor descriptor_;
    Slots tables_{};
    Owner primary_{};
    Addr unit_{}, chosen_{}, generated_{}, remove_stack_{}, remove_return_{};
    int host_id_{}, id_{}, counter_{};
    std::atomic<DWORD> thread_{};
    std::uint64_t epoch_{}, publication_{};
    bool constructing_unit_{}, selected_{}, registered_{}, closing_{}, delete_requested_{}, removed_{};
    bool busy_{}, remove_returned_{};
    const char* reason_{"empty"};
    inline static std::array<SafetyHookMid, 7> taps_;
    inline static std::uint64_t next_publication_{};
    struct Attempt {
        Slots slots;
        Owner host;
        int id, point;
        std::uint64_t epoch;
        bool operator==(const Attempt&) const = default;
    };
    std::optional<Attempt> refused_;
    bool leave_requested_{};

    bool on_thread() const noexcept { return thread_.load(std::memory_order_acquire) == GetCurrentThreadId(); }
    bool host_matches() const noexcept {
        return Slots::current() == tables_ && tables_.primary(host_id_) == primary_ &&
            read<Addr>(primary_.unit + 0x658) == primary_.player;
    }
    const char* join_host_team() const noexcept {
        // Unit::Init copies UnitData into storage allocated by each Unit's constructor.
        const auto data = read<Addr>(unit_ + 0x668).value_or(0);
        const auto host_data = read<Addr>(primary_.unit + 0x668).value_or(0);
        if (!data || !host_data || data == host_data) return "guest has no private UnitData";

        // Use the same named property and absolute setter as ScriptAction::SetUnitProperty.
        struct Property { std::uint64_t type; Addr address; std::uint64_t flags; } property{};
        struct Value { std::uint64_t type; std::uint64_t payload[3]; };
        using Lookup = Property* (*)(Property*, Addr, const char*);
        using Set = bool (*)(const Property*, const Value*, std::uint8_t);
        using SameTeam = bool (*)(Addr, Addr);
        const auto lookup = reinterpret_cast<Lookup>(game_base + 0xe49b0);
        if (lookup(&property, data + 0x18, "FriendlyToPlayer") != &property ||
            static_cast<std::uint8_t>(property.type) != 1 || property.address != data + 0x7b)
            return "stock FriendlyToPlayer property unavailable";
        const Value enabled{1, {1, 0, 0}};
        if (!reinterpret_cast<Set>(game_base + 0x1beff0)(&property, &enabled, 0) ||
            read<std::uint8_t>(property.address) != 1) return "stock FriendlyToPlayer not applied";
        const auto same_team = reinterpret_cast<SameTeam>(game_base + 0x2ae260);
        if (!same_team(unit_, primary_.unit) || !same_team(primary_.unit, unit_))
            return "stock Unit::HasSameTeam rejected guest";
        return nullptr;
    }
    bool inactive_vacant(int id) const noexcept {
        struct Iterator { Addr node, info; } it{};
        using Find = Iterator* (*)(Addr, Iterator*, const int*);
        const auto sentinel = read<Addr>(tables_.world + 0x3b0);
        return sentinel && *sentinel &&
            reinterpret_cast<Find>(game_base + 0x8f9f0)(tables_.world + 0x398, &it, &id) == &it &&
            it.node == *sentinel && it.info;
    }
    bool detach() noexcept {
        if (!registered_) return true;
        if (!reservation(lane_).unpublish(publication_)) { reason_ = "slot detach pending"; return false; }
        registered_ = false;
        return true;
    }
    void reclaim() noexcept {
        if (busy_ || !on_thread() || !closing_ || registered_ || constructing_unit_) return;
        if (unit_ && !removed_) {
            if (!remove_returned_ || read<Addr>(game_base + 0x4dcc1b0) != tables_.world ||
                unit_object(id_) || world_object(tables_.world, id_) || !inactive_vacant(id_)) return;
            removed_ = true;
        }
        busy_ = true;
        const bool released = descriptor_.release() && player_.release_detached();
        busy_ = false;
        if (!released) { reason_ = "private release pending"; return; }
        leave_requested_ = false;
        unit_ = generated_ = chosen_ = remove_stack_ = remove_return_ = 0;
        thread_ = 0;
        epoch_ = 0;
        id_ = 0;
        closing_ = selected_ = delete_requested_ = removed_ = remove_returned_ = false;
        refused_.reset();
        reason_ = "empty";
    }
    void retire(bool stock_removing) noexcept {
        if (!on_thread()) return;
        closing_ = true;
        if (constructing_unit_) return;
        // ClearUseTarget may notify Lua. Keep the Player/Unit association alive
        // through that callback and refuse a reentrant leave/join.
        if (registered_ && player_.address() && !busy_ && !removed_ && !remove_returned_ &&
            read<Addr>(player_.address() + 0x20).value_or(0)) {
            busy_ = true;
            reinterpret_cast<void (*)(Addr)>(game_base + 0x1cb120)(player_.address());
            busy_ = false;
        }
        if (!detach()) return;
        if (unit_ && !removed_ && !remove_returned_ && !stock_removing && !delete_requested_ &&
            read<Addr>(game_base + 0x4dcc1b0) == tables_.world &&
            world_object(tables_.world, id_) == unit_ && unit_object(id_) == unit_) {
            delete_requested_ = true;
            reinterpret_cast<void (*)(Addr)>(game_base + 0x7bac0)(unit_);
        }
        reclaim();
    }

    void generated(SafetyHookContext& f) noexcept {
        if (!on_thread() || !constructing_unit_ || f.rdi != descriptor_.address()) return;
        const auto id = read<int>(f.rsi + 0x48).value_or(-1);
        if (generated_ || read<Addr>(f.rsi) != game_base + 0x4ef178 ||
            read<Addr>(f.rsi + 0x520) != f.rdi || id <= 0 || id != int64_t{counter_} + 1 ||
            read<int>(tables_.world + 0x14) != id || read<int>(f.rdi + 0x10) != -1 ||
            world_object(tables_.world, id) || unit_object(id) || !inactive_vacant(id)) {
            reason_ = "stock generated identity changed"; return;
        }
        *reinterpret_cast<int*>(f.rdi + 0x10) = id;
        id_ = id;
        generated_ = f.rsi;
    }
    void select_player(SafetyHookContext& f) noexcept {
        if (!on_thread() || !constructing_unit_ || read<Addr>(f.r14 + 0x520) != descriptor_.address()) return;
        // The original instruction loads [rax] into the new Unit's Player borrow.
        // The private descriptor alone identifies this factory call, including rollback.
        if (read<Addr>(f.r14) != game_base + 0x4ef178 || f.rax != tables_.players ||
            selected_ || chosen_ != player_.address()) { reason_ = "stock player selector changed"; return; }
        f.rax = reinterpret_cast<Addr>(&chosen_);
        selected_ = true;
    }
    void removing(SafetyHookContext& f) noexcept {
        if (!on_thread() || !unit_ || f.rcx != unit_ || removed_) return;
        const auto caller = read<Addr>(f.rsp).value_or(0);
        retire(true);
        if (registered_ || (caller != game_base + 0x2b1dc8 && caller != game_base + 0x2b2a5d) ||
            read<Addr>(unit_ + 0x520) != descriptor_.address() || read<int>(unit_ + 0x48) != id_) return;
        remove_stack_ = f.rsp;
        remove_return_ = caller;
    }
    void returned(SafetyHookContext& f, Addr rva) noexcept {
        if (!on_thread() || !remove_stack_ || remove_stack_ + sizeof(Addr) != f.rsp ||
            remove_return_ != game_base + rva) return;
        remove_stack_ = 0;
        remove_returned_ = true;
        reason_ = "awaiting vacant original lookups";
        reclaim();
    }
    void reset(SafetyHookContext& f) noexcept {
        if (on_thread() && f.rcx == tables_.world) retire(true);
    }
    void shutdown(SafetyHookContext& f) noexcept {
        if (on_thread() && f.rcx == tables_.manager) retire(true);
    }
    template<auto Method, Addr... Site>
    static void dispatch(SafetyHookContext& frame) noexcept {
        for (auto& room : rooms()) {
            if (room) ((*room).*Method)(frame, Site...);
        }
    }
    bool install() {
        if (taps_[0]) return true;
        const auto base = resolve_game_base();
        if (!base) return false;
        const auto matches = [base](Addr rva, std::string_view bytes) {
            std::array<char, 16> current{};
            SIZE_T count{};
            return bytes.size() <= current.size() &&
                ReadProcessMemory(GetCurrentProcess(), reinterpret_cast<void*>(base + rva),
                                  current.data(), bytes.size(), &count) && count == bytes.size() &&
                std::equal(bytes.begin(), bytes.end(), current.begin());
        };
        using namespace std::string_view_literals;
        if (!matches(0x2a84dc, "\x48\x8b\x08\x49\x89\x8e\x58\x06\x00\x00"sv) ||
            !matches(0x2ac75b, "\x48\x8b\x86\xb0\x00\x00\x00\x45\x33\xf6"sv) ||
            !matches(0x2b1dc8, "\x48\x8b\x47\x08\x48\x8b\xf8"sv) ||
            !matches(0x2b2a5d, "\x48\x8b\x47\x08\x48\x8b\xf8"sv)) return false;
        using Fn = safetyhook::MidHookFn;
        struct Site { Addr rva; Fn callback; };
        const std::array<Site, 7> sites{{
            {0x2ac75b, dispatch<&RoomGuest::generated>},
            {0x2a84dc, dispatch<&RoomGuest::select_player>},
            {0x2b25b0, dispatch<&RoomGuest::removing>},
            {0x2b1dc8, dispatch<&RoomGuest::returned, 0x2b1dc8>},
            {0x2b2a5d, dispatch<&RoomGuest::returned, 0x2b2a5d>},
            {0x2cb420, dispatch<&RoomGuest::reset>},
            {0x1cd020, dispatch<&RoomGuest::shutdown>},
        }};
        std::array<SafetyHookMid, 7> taps;
        for (size_t i = 0; i < sites.size(); ++i) {
            taps[i] = safetyhook::create_mid(base + sites[i].rva, sites[i].callback);
            if (!taps[i]) return false;
        }
        taps_ = std::move(taps);
        return true;
    }

public:
    static std::span<std::optional<RoomGuest>> rooms();
    explicit RoomGuest(unsigned lane, std::uint64_t seat) : lane_(lane), seat_(seat) {}
    std::uint64_t seat() const noexcept { return seat_; }
    unsigned lane() const noexcept { return lane_; }
    bool reusable() const noexcept { return !thread_ && !busy_; }
    bool published() const noexcept {
        return on_thread() && !closing_ && registered_ && host_matches() &&
            reservation(lane_).accepts(tables_, primary_) &&
            world_object(tables_.world, id_) == unit_ && unit_object(id_) == unit_;
    }
    std::optional<Owner> owner() const noexcept {
        if (!published()) return {};
        // Pad-less secondary seat: handler is always 0.
        return Owner{tables_.world, player_.address(), unit_, Addr{0}};
    }
    int id() const noexcept { return published() ? id_ : 0; }
    std::uint64_t epoch() const noexcept { return epoch_; }
    std::uint64_t publication() const noexcept { return publication_; }
    const char* status() const noexcept { return reason_; }

    void leave(std::uint64_t epoch) noexcept {
        if (epoch && epoch == epoch_ && on_thread()) {
            closing_ = true;
            leave_requested_ = true;
            reason_ = "retiring";
        }
    }

    // Drives deferred leave/retire/reclaim directly on the game thread without any
    // input-sampler callback hook.
    void maintain() noexcept {
        if (!on_thread() || busy_) return;
        if (leave_requested_ || closing_) {
            leave_requested_ = false;
            retire(false);
            return;
        }
        if (registered_ && !published()) {
            leave(epoch_);
            retire(false);
        }
    }

    // Pad-less synchronous creation on the game thread (0 physical pads, 0 virtual pads).
    // Decoupled from AllowControlHotSwap (0x837ebb), UseMouse (0x837e3e), and AssignController (0x1cc9e0).
    void join(int hero, std::uint64_t epoch, int point_id) {
        if (thread_ || busy_ || !epoch || hero <= 0 || point_id <= 0 || hero == point_id ||
            !resolve_game_base()) {
            reason_ = "invalid room or spawn parameters";
            return;
        }
        const auto slots = Slots::current();
        const auto host = slots ? slots->primary(hero) : std::nullopt;
        if (!host) { reason_ = "waiting for original room owner"; return; }
        const Attempt attempt{*slots, *host, hero, point_id, epoch};
        if (refused_ == attempt) return;
        if (!slots->ensure(lane_)) { reason_ = "stock Player capacity unavailable"; refused_ = attempt; return; }
        if (read<Addr>(host->unit + 0x658) != host->player ||
            read<Addr>(slots->players + lane_ * sizeof(Addr)) != Addr{0} || !install()) {
            reason_ = "stock host or vacant slot unavailable";
            refused_ = attempt;
            return;
        }
        const Addr point = world_object(slots->world, point_id);
        const auto loc = reinterpret_cast<Location* (*)(Addr, Location*)>(game_base + 0x29ed10);
        Location xy{};
        if (!point || read<int>(point + 0x48) != point_id || loc(point, &xy) != &xy ||
            !std::isfinite(xy.x) || !std::isfinite(xy.y)) {
            reason_ = "stock spawn point unavailable";
            refused_ = attempt;
            return;
        }
        // Same point and default obstacle/unit flags as ScriptAction::ExecuteBool
        // (IsLocationBlocked, CheckUnits=true), on the actual creation frame.
        using Blocked = bool (*)(Location, bool, bool, bool, bool, bool, bool);
        if (reinterpret_cast<Blocked>(game_base + 0x2bc220)(xy, false, true, true, true, true, false)) {
            reason_ = "stock spawn point blocked";
            return;
        }
        tables_ = *slots;
        primary_ = *host;
        host_id_ = hero;
        epoch_ = epoch;
        thread_ = GetCurrentThreadId();
        busy_ = true;
        const auto build = [&]() -> const char* {
            if (const char* failure = descriptor_.load(read<Addr>(host->unit + 0x520).value_or(0), xy)) return failure;
            if (!player_.create()) return "private Player constructor refused";
            const auto counter = read<int>(tables_.world + 0x14);
            if (!counter || *counter < 0 || *counter == INT_MAX || world_object(tables_.world, *counter + 1) ||
                unit_object(*counter + 1) || !inactive_vacant(*counter + 1)) return "next stock ID unavailable";
            counter_ = *counter;
            chosen_ = player_.address();
            constructing_unit_ = true;
            using Create = Addr (*)(Addr, Addr, std::uint64_t, bool);
            unit_ = reinterpret_cast<Create>(game_base + 0x2c8de0)(tables_.world, descriptor_.address(), 0, true);
            constructing_unit_ = false;
            if (!unit_ && generated_) unit_ = generated_;
            if (!unit_ || !selected_ || generated_ != unit_ || read<Addr>(unit_ + 0x658) != chosen_ ||
                world_object(tables_.world, id_) != unit_ || unit_object(id_) != unit_ || !host_matches() || closing_)
                return "original Unit creation incomplete";
            if (const char* failure = join_host_team()) return failure;
            // Pad-less publication: skip AssignController (0x1cc9e0) and InputHandler/cursor slots.
            // PrivatePlayer stays parked on controller sentinel lane 4, with Owner.handler == 0.
            const Owner guest{tables_.world, chosen_, unit_, Addr{0}};
            const auto result = reservation(lane_).publish(publication_ = ++next_publication_, hero, *host, id_, guest);
            registered_ = result != SecondarySlot::Publication::refused;
            return result == SecondarySlot::Publication::published ? nullptr : "secondary publication refused";
        };
        const char* failure = build();
        busy_ = false;
        if (failure) {
            retire(false);
            reason_ = failure;
            refused_ = attempt;
        } else {
            refused_.reset();
            reason_ = "ready";
        }
    }
};

inline std::span<std::optional<RoomGuest>> RoomGuest::rooms() {
    static std::array<std::optional<RoomGuest>, playable_lanes> entries;
    return entries;
}

inline RoomGuest* guest_for(std::uint64_t seat) {
    for (auto& room : RoomGuest::rooms()) {
        if (room && room->seat() == seat) return &*room;
    }
    return nullptr;
}

inline RoomGuest* claim_guest(std::uint64_t seat, unsigned capacity) {
    if (seat <= 1u) return nullptr;
    if (auto* guest = guest_for(seat)) return guest;
    auto rooms = RoomGuest::rooms();
    for (unsigned lane = 1; lane < capacity && lane < rooms.size(); ++lane) {
        if (!rooms[lane]) return &rooms[lane].emplace(lane, seat);
    }
    return nullptr;
}

inline bool release_guest_lane(std::uint64_t seat) noexcept {
    auto rooms = RoomGuest::rooms();
    for (unsigned lane = 1; lane < rooms.size(); ++lane) {
        if (rooms[lane] && rooms[lane]->seat() == seat) {
            if (!rooms[lane]->reusable()) return false;
            rooms[lane].reset();
            return true;
        }
    }
    return true;
}

#ifdef H2T_HOST_INPUT_IN_HELL2MODDING
// Frozen pad-less Lua multi-seat bindings exposed under `rom.data.*`.
// Zero virtual gamepad, zero physical device stealing, zero AllowControlHotSwap gating.
inline void bind_slots_lua(sol::table& ns) {
    const auto seat_id = [](sol::optional<std::uint64_t> seat) { return seat.value_or(2u); };

    ns.set_function("h2t_guest_capacity", []() -> unsigned {
        const auto slots = Slots::current();
        return slots ? slots->capacity() : 0u;
    });

    ns.set_function("h2t_guest_seats", [](sol::this_state lua) {
        auto ids = sol::state_view(lua).create_table();
        unsigned n = 0;
        for (const auto& room : RoomGuest::rooms()) {
            if (room && room->published()) ids[++n] = room->seat();
        }
        return ids;
    });

    ns.set_function("h2t_guest_owner",
        [seat_id](sol::this_state lua, int host, std::uint64_t epoch, int point, bool retain,
                  sol::optional<std::uint64_t> seat, sol::optional<bool> reserve) {
            auto out = sol::state_view(lua).create_table();
            out["padLess"] = true;
            const auto id = seat_id(seat);
            if (id <= 1u) {
                out["status"] = "host seat uses original owner";
                return out;
            }
            auto* owner = guest_for(id);
            if (!owner && retain && epoch && point > 0) {
                const auto slots = Slots::current();
                if (!slots || !slots->primary(host)) {
                    out["status"] = "waiting for original room owner";
                    return out;
                }
                owner = claim_guest(id, slots->capacity());
                if (!owner) {
                    out["status"] = slots->capacity() < playable_lanes
                        ? "stock Player table already initialized without reserve"
                        : "all native playable seat lanes reserved";
                    return out;
                }
            }
            if (!owner) {
                out["epoch"] = 0;
                out["status"] = "empty";
                return out;
            }
            auto& guest = *owner;
            const unsigned lane = guest.lane();
            out["lane"] = lane;
            if (guest.epoch() && guest.epoch() != epoch) {
                out["epoch"] = guest.epoch();
                out["status"] = "different room owner";
                return out;
            }
            if (!retain && (!guest.epoch() || guest.epoch() == epoch)) {
                guest.leave(epoch);
            }
            guest.maintain();
            if (retain && !guest.epoch() && epoch && point > 0) {
                guest.join(host, epoch, point);
            }
            if (guest.published() && guest.epoch() == epoch) {
                out["id"] = guest.id();
                out["publication"] = guest.publication();
            }
            out["epoch"] = guest.epoch();
            out["status"] = guest.status();
            if (!retain && !reserve.value_or(false) && guest.reusable()) {
                RoomGuest::rooms()[lane].reset();
            }
            return out;
        });

    ns.set_function("h2t_guest_actor", [seat_id](sol::this_state script, sol::optional<std::uint64_t> seat) {
        auto out = sol::state_view(script).create_table();
        const auto* room = guest_for(seat_id(seat));
        if (!room) return out;
        const auto& guest = *room;
        const auto owner = guest.owner();
        if (!owner) return out;
        const auto state = read<Addr>(owner->unit + 0x128);
        const auto ref = read<int>(owner->unit + 0x130);
        out["id"] = guest.id();
        out["load"] = guest.epoch();
        if (state == Addr{0} && ref == 0) {
            out["empty"] = true;
            return out;
        }
        lua_State* lua = script;
        const int top = lua_gettop(lua);
        lua_rawgeti(lua, LUA_REGISTRYINDEX, LUA_RIDX_MAINTHREAD);
        const Addr main = reinterpret_cast<Addr>(lua_tothread(lua, -1));
        lua_settop(lua, top);
        // Read the caller's registry only for an original binding on this state
        // or its known main thread. Never enter an unrelated or stale Lua state.
        if (!state || !*state || (*state != reinterpret_cast<Addr>(lua) && *state != main) || !ref || *ref <= 0)
            return out;
        lua_rawgeti(lua, LUA_REGISTRYINDEX, *ref);
        if (lua_istable(lua, -1)) out["actor"] = sol::stack::get<sol::object>(lua, -1);
        lua_settop(lua, top);
        return out;
    });
}
#endif // H2T_HOST_INPUT_IN_HELL2MODDING
} // namespace h2t_players
