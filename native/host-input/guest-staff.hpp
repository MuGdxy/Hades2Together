#pragma once
#include "secondary-owner.hpp"
#include <vector>

namespace h2t_players {
// Steam v1.143476. Default staff set (backward-compatible ABI) plus generalized
// arbitrary hero weapon equipping across GunWeapon, BlinkWeapon, and RamWeapon pools.
inline constexpr std::array<std::string_view,6> staff_names{
    "WeaponStaffSwing", "WeaponStaffSwing2", "WeaponStaffSwing3", "WeaponStaffSwing5",
    "WeaponStaffBall", "WeaponStaffDash"
};
using StaffKeys = std::array<std::uint32_t,staff_names.size()>;

inline constexpr Addr kPoolBlink = 0x5509c0; // WeaponType == 1 ("BLINK")
inline constexpr Addr kPoolGun   = 0x550a80; // WeaponType == 0 ("GUN")
inline constexpr Addr kPoolRam   = 0x550b40; // WeaponType == 2 ("RAM")

inline bool stock_staff_keys(StaffKeys& keys) {
    using Lookup = std::uint32_t* (*)(std::uint32_t*,const char*,size_t);
    const auto lookup=reinterpret_cast<Lookup>(game_base+0x1b3b40);
    const auto definition=reinterpret_cast<Addr (*)(std::uint32_t)>(game_base+0xb5800);
    for (size_t i=0;i<keys.size();++i) {
        lookup(&keys[i],staff_names[i].data(),staff_names[i].size());
        if (!keys[i]) return false;
    }
    std::uint32_t null_key{};
    lookup(&null_key,"null",4);
    for (auto key: keys) {
        const Addr data=definition(key);
        if (!data || read<std::uint32_t>(data+8)!=key || read<std::uint8_t>(data+0x30)!=0) return false;
        // AddWeapon can allocate swap/add/release bundles recursively. The
        // capacity bound below is valid only for a closed set of stock guns.
        for (unsigned offset: {0x28cu,0x290u,0x288u}) {
            const auto edge=read<std::uint32_t>(data+offset);
            if (!edge) return false;
            if (*edge && !(*edge==null_key && !definition(*edge)) &&
                std::find(keys.begin(),keys.end(),*edge)==keys.end()) return false;
        }
    }
    return true;
}

inline std::optional<size_t> missing_staff(Addr unit,int id,const StaffKeys& keys) {
    const Addr arsenal=read<Addr>(unit+0x708).value_or(0);
    if (!arsenal || read<Addr>(arsenal)!=unit) return {};
    const auto vec=read<std::array<Addr,3>>(arsenal+8);
    if (!vec) return {};
    const auto [begin,end,capacity]=*vec;
    if (end<begin || capacity<end || (!begin && capacity) || capacity-begin>128*sizeof(Addr) ||
        (end-begin)%sizeof(Addr)) return {};
    std::array<bool,staff_names.size()> found{};
    for (Addr row=begin;row<end;row+=sizeof(Addr)) {
        const Addr weapon=read<Addr>(row).value_or(0);
        if (!weapon || read<int>(weapon+0x44)!=id) return {};
        const Addr data=read<Addr>(weapon+0x78).value_or(0);
        const auto key=data ? read<std::uint32_t>(data+8) : std::nullopt;
        if (!key || !*key) return {};
        const auto hit=std::find(keys.begin(),keys.end(),*key);
        if (hit!=keys.end()) {
            const size_t i=hit-keys.begin();
            if (found[i]) return {};
            found[i]=true;
        }
    }
    return std::count(found.begin(),found.end(),false);
}

inline bool gun_capacity(Addr pool,size_t needed) {
    if (needed==0) return true;
    std::array<bool,32> visited{};
    auto next=read<std::uint16_t>(pool+0x30);
    size_t count{};
    while (next && *next) {
        if (*next>=visited.size() || visited[*next]) return false;
        visited[*next]=true;
        const Addr node=pool+0x30+*next*4;
        if (read<std::uint8_t>(node+2)!=0) return false;
        next=read<std::uint16_t>(node);
        ++count;
    }
    return next.has_value() && count>=needed;
}

inline bool verify_stock_script_action(lua_State* L, const sol::object& action, size_t action_index) {
    if (action.get_type()!=sol::type::function) return false;
    const auto actions=read<Addr>(game_base+0x1741550).value_or(0);
    if (!actions) return false;
    const int top=lua_gettop(L);
    action.push(L);
    const auto entry=reinterpret_cast<Addr>(lua_tocfunction(L,-1));
    bool ok=false;
    if (entry==game_base+0x247310 && lua_getupvalue(L,-1,1) && lua_islightuserdata(L,-1)) {
        const auto desc=reinterpret_cast<Addr>(lua_touserdata(L,-1));
        ok = desc==actions+action_index*0x20 &&
             read<std::uint32_t>(desc)==static_cast<std::uint32_t>(action_index);
    }
    lua_settop(L,top);
    return ok;
}

inline bool read_arsenal_keys(Addr unit, int id, std::vector<std::uint32_t>& out) {
    out.clear();
    const Addr arsenal=read<Addr>(unit+0x708).value_or(0);
    if (!arsenal || read<Addr>(arsenal)!=unit) return false;
    const auto vec=read<std::array<Addr,3>>(arsenal+8);
    if (!vec) return false;
    const auto [begin,end,capacity]=*vec;
    if (end<begin || capacity<end || (!begin && capacity) || capacity-begin>128*sizeof(Addr) ||
        (end-begin)%sizeof(Addr)) return false;
    for (Addr row=begin;row<end;row+=sizeof(Addr)) {
        const Addr weapon=read<Addr>(row).value_or(0);
        if (!weapon || read<int>(weapon+0x44)!=id) return false;
        const Addr data=read<Addr>(weapon+0x78).value_or(0);
        const auto key=data ? read<std::uint32_t>(data+8) : std::nullopt;
        if (!key || !*key) return false;
        out.push_back(*key);
    }
    return true;
}

struct WeaponNode {
    std::uint32_t key{};
    std::uint8_t pool_type{};
};

inline bool collect_weapon_closure(
    std::uint32_t root_key,
    std::uint32_t null_key,
    Addr (*definition)(std::uint32_t),
    std::vector<WeaponNode>& nodes) {
    if (!root_key) return false;
    for (const auto& existing : nodes) {
        if (existing.key == root_key) return true;
    }
    if (nodes.size() >= 64) return false;
    const Addr data = definition(root_key);
    if (!data || read<std::uint32_t>(data+8) != root_key) return false;
    const auto wtype = read<std::uint8_t>(data+0x30);
    if (!wtype || *wtype > 2u) return false;
    nodes.push_back({root_key, *wtype});
    for (unsigned offset : {0x28cu, 0x290u, 0x288u}) {
        const auto edge = read<std::uint32_t>(data + offset);
        if (!edge) return false;
        if (!*edge || (*edge == null_key && !definition(*edge))) continue;
        if (!collect_weapon_closure(*edge, null_key, definition, nodes)) return false;
    }
    return true;
}

inline const char* equip_guest_staff(sol::this_state script,std::uint64_t seat,std::uint64_t load,
                                     std::uint64_t publication,int id,sol::table linked) {
    const auto* guest=guest_for(seat);
    const auto owner=guest ? guest->owner() : std::nullopt;
    if (!owner || guest->epoch()!=load || guest->publication()!=publication || guest->id()!=id ||
        !read<Addr>(owner->unit+0x668).value_or(0)) return "guest weapon owner changed";
    if (linked.size()+1!=staff_names.size()) return "unsupported stock staff set";
    for (size_t i=1;i<staff_names.size();++i) {
        if (linked.get<sol::optional<std::string>>(i).value_or("")!=staff_names[i]) return "unsupported stock staff set";
    }
    StaffKeys keys{};
    if (!stock_staff_keys(keys)) return "stock staff definitions unavailable";
    const auto missing=missing_staff(owner->unit,id,keys);
    if (!missing) return "guest arsenal unreadable";
    if (!*missing) return "equipped";
    const auto assets=read<Addr>(game_base+0x8319a8).value_or(0);
    const auto loaded=reinterpret_cast<bool (*)(Addr,std::uint32_t)>(game_base+0x2c59f0);
    if (!assets || !loaded(assets,keys.front())) return "staff package not loaded";

    sol::state_view lua(script);
    sol::object action=lua["EquipWeapon"];
    lua_State* L=script;
    if (!verify_stock_script_action(L, action, 5u)) return "stock EquipWeapon unavailable";
    auto names=lua.create_table();
    for (size_t i=0;i<keys.size();++i) names[i+1]=std::string(staff_names[i]);
    auto args=lua.create_table_with("DestinationId",id,"Names",names,"LoadPackages",false);
    const Addr pool=game_base+kPoolGun;
    auto* mutex=reinterpret_cast<CRITICAL_SECTION*>(pool);
    if (!read<Addr>(pool+0xb0).value_or(0) || !TryEnterCriticalSection(mutex)) return "staff pool unavailable";
    struct Unlock { CRITICAL_SECTION* value; ~Unlock(){ LeaveCriticalSection(value); } } unlock{mutex};
    if (!gun_capacity(pool,*missing)) return "insufficient stock gun capacity";
    if (!action.as<sol::protected_function>()(args).valid()) return "stock EquipWeapon failed";
    if (guest->owner()!=owner || missing_staff(owner->unit,id,keys)!=size_t{0}) return "guest staff set incomplete";
    return "equipped";
}

inline const char* equip_guest_weapon(
    sol::this_state script,
    std::uint64_t seat,
    std::uint64_t load,
    std::uint64_t publication,
    int id,
    sol::table equip_list,
    sol::optional<sol::table> unequip_list,
    sol::optional<std::string> package_name) {
    const auto* guest = guest_for(seat);
    const auto owner = guest ? guest->owner() : std::nullopt;
    if (!owner || guest->epoch() != load || guest->publication() != publication || guest->id() != id ||
        !read<Addr>(owner->unit + 0x668).value_or(0)) return "guest weapon owner changed";

    const size_t n_equip = equip_list.size();
    if (n_equip == 0 || n_equip > 32) return "invalid guest weapon list";

    using Lookup = std::uint32_t* (*)(std::uint32_t*, const char*, size_t);
    const auto lookup = reinterpret_cast<Lookup>(game_base + 0x1b3b40);
    const auto definition = reinterpret_cast<Addr (*)(std::uint32_t)>(game_base + 0xb5800);
    std::uint32_t null_key{};
    lookup(&null_key, "null", 4);

    struct TopEntry {
        std::string name;
        std::uint32_t key{};
        std::vector<WeaponNode> closure;
    };
    std::vector<TopEntry> requested;
    requested.reserve(n_equip);
    std::vector<WeaponNode> full_closure;

    for (size_t i = 1; i <= n_equip; ++i) {
        auto item = equip_list.get<sol::optional<std::string>>(i);
        if (!item || item->empty() || item->size() > 64) return "invalid guest weapon name";
        std::uint32_t key{};
        lookup(&key, item->data(), item->size());
        if (!key) return "stock weapon definition unavailable";
        std::vector<WeaponNode> sub;
        if (!collect_weapon_closure(key, null_key, definition, sub))
            return "stock weapon definition unavailable";
        for (const auto& node : sub) {
            if (std::find_if(full_closure.begin(), full_closure.end(),
                             [&](const WeaponNode& x) { return x.key == node.key; }) == full_closure.end()) {
                if (full_closure.size() >= 64) return "guest weapon closure too large";
                full_closure.push_back(node);
            }
        }
        requested.push_back({std::move(*item), key, std::move(sub)});
    }

    std::vector<std::uint32_t> arsenal_keys;
    if (!read_arsenal_keys(owner->unit, id, arsenal_keys)) return "guest arsenal unreadable";

    sol::state_view lua(script);
    lua_State* L = script;

    if (unequip_list) {
        const size_t n_unequip = unequip_list->size();
        if (n_unequip > 64) return "invalid guest unequip list";
        std::vector<std::string> to_remove;
        for (size_t i = 1; i <= n_unequip; ++i) {
            auto item = unequip_list->get<sol::optional<std::string>>(i);
            if (!item || item->empty() || item->size() > 64) continue;
            std::uint32_t ukey{};
            lookup(&ukey, item->data(), item->size());
            if (!ukey) continue;
            const bool in_arsenal = std::find(arsenal_keys.begin(), arsenal_keys.end(), ukey) != arsenal_keys.end();
            const bool wanted = std::find_if(full_closure.begin(), full_closure.end(),
                                             [&](const WeaponNode& x) { return x.key == ukey; }) != full_closure.end();
            if (in_arsenal && !wanted) to_remove.push_back(std::move(*item));
        }
        if (!to_remove.empty()) {
            sol::object unequip_action = lua["UnequipWeapon"];
            if (!verify_stock_script_action(L, unequip_action, 6u))
                return "stock UnequipWeapon unavailable";
            auto unequip_names = lua.create_table();
            for (size_t i = 0; i < to_remove.size(); ++i) unequip_names[i + 1] = to_remove[i];
            auto unequip_args = lua.create_table_with(
                "DestinationId", id, "Names", unequip_names, "UnloadPackages", false, "IncludeBundled", true);
            if (!unequip_action.as<sol::protected_function>()(unequip_args).valid())
                return "stock UnequipWeapon failed";
            if (guest->owner() != owner || !read_arsenal_keys(owner->unit, id, arsenal_keys))
                return "guest arsenal unreadable";
        }
    }

    // Gun=0, Blink=1, Ram=2
    std::array<size_t, 3> needed{0, 0, 0};
    for (const auto& node : full_closure) {
        if (std::find(arsenal_keys.begin(), arsenal_keys.end(), node.key) == arsenal_keys.end())
            ++needed[node.pool_type];
    }
    if (needed[0] == 0 && needed[1] == 0 && needed[2] == 0) return "equipped";

    if (package_name && !package_name->empty()) {
        std::uint32_t pkg_key{};
        lookup(&pkg_key, package_name->data(), package_name->size());
        const auto assets = read<Addr>(game_base + 0x8319a8).value_or(0);
        const auto loaded = reinterpret_cast<bool (*)(Addr, std::uint32_t)>(game_base + 0x2c59f0);
        if (!pkg_key || !assets || !loaded(assets, pkg_key)) return "weapon package not loaded";
    }

    sol::object equip_action = lua["EquipWeapon"];
    if (!verify_stock_script_action(L, equip_action, 5u))
        return "stock EquipWeapon unavailable";

    auto names = lua.create_table();
    size_t out_idx = 0;
    for (const auto& entry : requested) {
        bool any_missing = false;
        for (const auto& node : entry.closure) {
            if (std::find(arsenal_keys.begin(), arsenal_keys.end(), node.key) == arsenal_keys.end()) {
                any_missing = true;
                break;
            }
        }
        if (any_missing) names[++out_idx] = entry.name;
    }
    if (out_idx == 0) return "equipped";

    // Lock pools in ascending RVA order: Blink (0x5509c0), Gun (0x550a80), Ram (0x550b40).
    struct PoolSpec { Addr rva; size_t need; };
    const std::array<PoolSpec, 3> specs{{
        {kPoolBlink, needed[1]},
        {kPoolGun,   needed[0]},
        {kPoolRam,   needed[2]},
    }};
    struct MultiUnlock {
        std::array<CRITICAL_SECTION*, 3> held{};
        size_t count{};
        ~MultiUnlock() {
            while (count > 0) LeaveCriticalSection(held[--count]);
        }
    } guards;

    for (const auto& spec : specs) {
        if (spec.need == 0) continue;
        const Addr pool = game_base + spec.rva;
        auto* cs = reinterpret_cast<CRITICAL_SECTION*>(pool);
        if (!read<Addr>(pool + 0xb0).value_or(0) || !TryEnterCriticalSection(cs))
            return "weapon pool unavailable";
        guards.held[guards.count++] = cs;
        if (!gun_capacity(pool, spec.need))
            return "insufficient stock weapon capacity";
    }

    auto args = lua.create_table_with("DestinationId", id, "Names", names, "LoadPackages", false);
    if (!equip_action.as<sol::protected_function>()(args).valid())
        return "stock EquipWeapon failed";
    if (guest->owner() != owner || !read_arsenal_keys(owner->unit, id, arsenal_keys))
        return "guest weapon set incomplete";
    for (const auto& node : full_closure) {
        if (std::find(arsenal_keys.begin(), arsenal_keys.end(), node.key) == arsenal_keys.end())
            return "guest weapon set incomplete";
    }
    return "equipped";
}
}
