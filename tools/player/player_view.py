"""Pure-player observation normalization, viewport framing, and UI/text formatters (D094/D107/D137).

Transforms raw read-only `player-observe.json` snapshots into strictly pure-player
viewport-framed views and compact text representations for CLI, MCP tools, SlowBrain,
and FastBrain. Contains zero cheat/authority primitives and zero file-writing side effects.
"""

from __future__ import annotations

import json
import math
import sys
from pathlib import Path
from typing import Any

HERE = Path(__file__).resolve().parent
if str(HERE) not in sys.path:
    sys.path.insert(0, str(HERE))

from agent_config import AgentRuntimeConfig, PerceptionConfig  # noqa: E402
from agent_tools import (  # noqa: E402
    extract_unified_interactables,
    inspect_ally_state as tool_inspect_ally_state,
)

# D137 Layer-1 semantic intent tokens (zero numeric button bitmasks;
# parsed by src/input/phi.lua Phi.parseCliSegmentLine).
INTENT_TOKENS: dict[str, str] = {
    "cast": "cast",
    "primary": "attack",
    "attack": "attack",
    "special": "special",
    "dash": "dash",
    "rush": "dash",
    "use": "interact",
    "interact": "interact",
    "shout": "hex",
    "hex": "hex",
    "sprint": "sprint",
    "block": "block",
    "gift": "gift",
    "reroll": "reroll",
    "special_interact": "special_interact",
}


def normalize_intent_tokens(
    tokens: str | list[str] | tuple[str, ...] | set[str] | None,
) -> tuple[str, ...]:
    """Normalize semantic intent tokens to canonical D137 Layer-1 token names."""
    if tokens is None:
        return ()
    raw_items: list[str]
    if isinstance(tokens, str):
        raw_items = [part.strip().lower() for part in tokens.split(",") if part.strip()]
    else:
        raw_items = [str(part).strip().lower() for part in tokens if str(part).strip()]
    out: list[str] = []
    seen: set[str] = set()
    for item in raw_items:
        if item in ("none", "-"):
            continue
        mapped = INTENT_TOKENS.get(item)
        if mapped is None:
            raise ValueError(f"Unknown D137 semantic intent token: {item}")
        if mapped not in seen:
            seen.add(mapped)
            out.append(mapped)
    return tuple(out)


def format_intent_tokens(
    tokens: str | list[str] | tuple[str, ...] | set[str] | None,
) -> str:
    norm = normalize_intent_tokens(tokens)
    return ",".join(norm) if norm else "none"


FORBIDDEN_CHEAT_VERBS: frozenset[str] = frozenset({
    "god",
    "kill-all",
    "kill_all",
    "killall",
    "teleport",
    "tp",
    "reward-take",
    "reward_take",
    "state-set",
    "state_set",
    "noclip",
    "cheat",
})


def screen_angle_deg(dx: float, dy: float) -> float:
    """Stock Hades II angle frame: 0=right, 90=up (world y grows downward)."""
    return round(math.degrees(math.atan2(-dy, dx)) % 360.0, 1)


def normalize_vec(dx: float, dy: float) -> tuple[float, float]:
    mag = math.hypot(dx, dy)
    if mag < 1e-6:
        return 0.0, 0.0
    return max(-1.0, min(1.0, dx / mag)), max(-1.0, min(1.0, dy / mag))


def _annotate_relative(items: list[dict[str, Any]], hx: float | None, hy: float | None) -> list[dict[str, Any]]:
    out: list[dict[str, Any]] = []
    for item in items or []:
        if not isinstance(item, dict):
            continue
        row = dict(item)
        ix, iy = item.get("x"), item.get("y")
        if hx is not None and hy is not None and isinstance(ix, (int, float)) and isinstance(iy, (int, float)):
            dx = float(ix) - hx
            dy = float(iy) - hy
            row["dx"] = round(dx, 1)
            row["dy"] = round(dy, 1)
            row["dist"] = round(math.hypot(dx, dy), 1)
            row["angleDeg"] = screen_angle_deg(dx, dy)
        else:
            row["dist"] = 999999.0
        ux, uy = item.get("useX"), item.get("useY")
        if hx is not None and hy is not None and isinstance(ux, (int, float)) and isinstance(uy, (int, float)):
            udx = float(ux) - hx
            udy = float(uy) - hy
            row["useDx"] = round(udx, 1)
            row["useDy"] = round(udy, 1)
            row["useDist"] = round(math.hypot(udx, udy), 1)
            row["useAngleDeg"] = screen_angle_deg(udx, udy)
        elif "dx" in row and "dy" in row:
            row["useDx"] = row["dx"]
            row["useDy"] = row["dy"]
            row["useDist"] = row["dist"]
            row["useAngleDeg"] = row["angleDeg"]
        out.append(row)
    out.sort(key=lambda r: (r.get("dist", 999999.0), str(r.get("key") or r.get("id") or "")))
    return out


VIEWPORT_HALF_W = 1050.0
VIEWPORT_HALF_H = 650.0
IN_REACH_DIST = 180.0
NEAR_DIST = 550.0

# D107: Strictly strip internal enemy attack/skill/AI/cooldown fields (visible info only)
FORBIDDEN_ENEMY_KEYS: frozenset[str] = frozenset({
    "act",
    "skills",
    "attacks",
    "aiState",
    "ai_state",
    "cooldowns",
    "abilities",
    "behavior",
    "nextAttack",
    "weapon",
    "moveSet",
})


def _sanitize_enemy(e: dict[str, Any]) -> dict[str, Any]:
    return {k: v for k, v in e.items() if k not in FORBIDDEN_ENEMY_KEYS}


def _in_viewport(
    item: dict[str, Any],
    cx: float | None,
    cy: float | None,
    half_w: float,
    half_h: float,
) -> bool:
    if cx is None or cy is None:
        return True
    ix = item.get("useX") if isinstance(item.get("useX"), (int, float)) else item.get("x")
    iy = item.get("useY") if isinstance(item.get("useY"), (int, float)) else item.get("y")
    if not isinstance(ix, (int, float)) or not isinstance(iy, (int, float)):
        return True
    return abs(float(ix) - cx) <= half_w and abs(float(iy) - cy) <= half_h


def _is_room_wide_door(item: dict[str, Any]) -> bool:
    """Unlocked, interactable, or hub exit doors remain visible room-wide beyond camera viewport."""
    if not isinstance(item, dict):
        return False
    return bool(
        item.get("interactable") is True
        or item.get("state") == "unlocked"
        or item.get("sub") == "hub_door"
    )


def effective_in_reach_dist(item: dict[str, Any] | None = None, kind: str = "") -> float:
    """Return true interactable hold/inReach radius (respects door/object interactDistance up to 270px)."""
    if isinstance(item, dict) and isinstance(item.get("interactDistance"), (int, float)):
        interact_r = float(item["interactDistance"])
        if kind == "door" or item.get("sub") == "hub_door" or item.get("func") in ("UseEscapeDoor", "DeathAreaSwitchRoom"):
            return max(IN_REACH_DIST, min(interact_r * 0.92, 270.0))
    return IN_REACH_DIST


def _distance_tier(
    dist: float | None,
    reach_dist: float = IN_REACH_DIST,
    near_dist: float = NEAR_DIST,
) -> str:
    if dist is None:
        return "visible"
    if dist <= reach_dist:
        return "inReach"
    if dist <= near_dist:
        return "near"
    return "visible"


def _tier_interactables(
    npcs: list[dict[str, Any]],
    rewards: list[dict[str, Any]],
    doors: list[dict[str, Any]],
    shop_items: list[dict[str, Any]],
    extra_items: list[dict[str, Any]] | None = None,
    *,
    near_dist: float = NEAR_DIST,
) -> dict[str, list[dict[str, Any]]]:
    buckets: dict[str, list[dict[str, Any]]] = {"inReach": [], "near": [], "visible": []}
    seen_keys: set[tuple[str, str]] = set()
    groups: list[tuple[str, list[dict[str, Any]]]] = [
        ("reward", rewards),
        ("door", doors),
        ("shop", shop_items),
        ("npc", npcs),
    ]
    if extra_items:
        for it in extra_items:
            k = str(it.get("kind") or "facility").strip().lower()
            groups.append((k, [it]))
    for kind, items in groups:
        for it in items:
            dedup_id = str(it.get("id") if it.get("id") is not None else (it.get("key") or it.get("type") or ""))
            dedup = (kind, dedup_id)
            if dedup_id and dedup in seen_keys:
                continue
            if dedup_id:
                seen_keys.add(dedup)
            eff_dist = it.get("useDist") if isinstance(it.get("useDist"), (int, float)) else it.get("dist")
            reach_d = effective_in_reach_dist(it, kind)
            tier = _distance_tier(
                float(eff_dist) if isinstance(eff_dist, (int, float)) else None,
                reach_dist=reach_d,
                near_dist=near_dist,
            )
            it["tier"] = tier
            entry: dict[str, Any] = {
                "kind": kind,
                "id": it.get("id"),
                "key": it.get("key"),
                "type": it.get("type"),
                "state": it.get("state"),
                "interactable": it.get("interactable", True),
                "dist": eff_dist,
                "dx": it.get("useDx", it.get("dx")),
                "dy": it.get("useDy", it.get("dy")),
                "angleDeg": it.get("useAngleDeg", it.get("angleDeg")),
                "tier": tier,
            }
            for opt_key in (
                "displayName",
                "useText",
                "statusIcon",
                "hasAlert",
                "canTalk",
                "canGift",
                "trainingTarget",
                "attackable",
                "cost",
                "func",
            ):
                if it.get(opt_key) is not None:
                    entry[opt_key] = it.get(opt_key)
            if isinstance(it.get("interactDistance"), (int, float)):
                entry["interactDistance"] = float(it["interactDistance"])
            if it.get("targetMap"):
                entry["targetMap"] = it.get("targetMap")
            if it.get("startingBiome"):
                entry["startingBiome"] = it.get("startingBiome")
            if it.get("rewardType"):
                entry["rewardType"] = it.get("rewardType")
            buckets[tier].append(entry)
    for b in buckets.values():
        b.sort(key=lambda r: (float(r.get("dist") or 999999.0), str(r.get("kind") or ""), str(r.get("id") or "")))
    return buckets


def describe_lock_reason(reason: str) -> str:
    """Human-readable situation description for SlowBrain cognitive awareness."""
    r = str(reason or "").strip()
    if r == "seatNav":
        return "系统正在接管角色走位散开防重叠(seatNav)"
    if r in ("talk", "dialogue"):
        return f"对话锁定({r})"
    if r in ("cutscene", "cutsceneBarrier", "cutscenePlay"):
        return f"过场演出锁定({r})"
    if r == "flashback":
        return "闪回演出锁定(flashback)"
    if r == "roomIntro":
        return "进房演出锁定(roomIntro)"
    if r == "down":
        return "角色倒地(down)"
    if r == "input_disallowed":
        return "引擎输入暂不可用(input_disallowed)"
    if r.startswith("stock:"):
        return f"引擎状态锁定({r})"
    return r or "未知锁定"


def normalize_input_control(
    raw: dict[str, Any] | None,
    hero: dict[str, Any] | None = None,
    modals: dict[str, Any] | None = None,
) -> dict[str, Any]:
    """Normalize per-seat input control gate + SlowBrain situation description."""
    raw = raw if isinstance(raw, dict) else {}
    hero = hero if isinstance(hero, dict) else (raw.get("hero") if isinstance(raw.get("hero"), dict) else {})
    modals = modals if isinstance(modals, dict) else (raw.get("modals") if isinstance(raw.get("modals"), dict) else {})

    ic = raw.get("inputControl") if isinstance(raw.get("inputControl"), dict) else None
    reasons: list[str] = []
    seen: set[str] = set()

    def _add(r: Any) -> None:
        if isinstance(r, str) and r.strip():
            s = r.strip()
            if s not in seen:
                seen.add(s)
                reasons.append(s)

    if ic is not None:
        raw_reasons = ic.get("reasons")
        if isinstance(raw_reasons, list):
            for r in raw_reasons:
                _add(r)
        elif isinstance(raw_reasons, str):
            _add(raw_reasons)
        reasons.sort()
        move_allowed = bool(ic.get("moveAllowed", not bool(ic.get("locked", False))))
        if "locked" in ic:
            locked = bool(ic.get("locked"))
        elif "operable" in ic:
            locked = not bool(ic.get("operable"))
        else:
            locked = bool(reasons) and not move_allowed
        operable = bool(ic.get("operable", not locked))
        locked = not operable if ("operable" in ic and "locked" not in ic) else locked
        primary = ic.get("primaryReason") if isinstance(ic.get("primaryReason"), str) and ic.get("primaryReason") else (reasons[0] if reasons else None)
        situation = ic.get("situation") if isinstance(ic.get("situation"), str) and ic.get("situation").strip() else (
            ("操作已锁定：" + "、".join(describe_lock_reason(r) for r in reasons)) if locked else "已恢复可操作"
        )
        return {
            "operable": operable,
            "locked": locked,
            "moveAllowed": move_allowed,
            "reasons": reasons,
            "primaryReason": primary,
            "situation": situation,
        }

    blk = hero.get("blocked")
    if isinstance(blk, str):
        _add(blk)
    elif isinstance(blk, list):
        for r in blk:
            _add(r)
    elif isinstance(blk, dict):
        for k, v in blk.items():
            if v:
                _add(k)
    if hero.get("inputAllowed") is False:
        _add("input_disallowed")
    if modals.get("cutscenePlayActive") and "cutscene" not in seen and "cutsceneBarrier" not in seen:
        _add("cutscenePlay")
    if modals.get("roomIntroActive"):
        _add("roomIntro")
    if modals.get("cutsceneLock") and not ({"cutscene", "cutsceneBarrier", "cutscenePlay"} & seen):
        _add("cutscene")
    if modals.get("dialogue") and "talk" not in seen and "dialogue" not in seen:
        _add("talk")
    if hero.get("alive") is False:
        _add("down")
    reasons.sort()

    has_full_lock = bool(
        modals.get("cutsceneLock")
        or modals.get("cutscenePlayActive")
        or modals.get("roomIntroActive")
        or modals.get("dialogue")
        or hero.get("alive") is False
        or hero.get("inputAllowed") is False
    )
    move_allowed = (not reasons) or (bool(hero.get("blockMoveOnly")) and not has_full_lock)
    locked = bool(reasons) and not move_allowed
    operable = not locked
    primary = reasons[0] if reasons else None
    situation = (
        "操作已锁定：" + "、".join(describe_lock_reason(r) for r in reasons)
        if locked
        else "已恢复可操作"
    )
    return {
        "operable": operable,
        "locked": locked,
        "moveAllowed": move_allowed,
        "reasons": reasons,
        "primaryReason": primary,
        "situation": situation,
    }


def build_player_view(
    raw: dict[str, Any],
    screenshot_info: dict[str, Any] | None = None,
    cfg: AgentRuntimeConfig | PerceptionConfig | None = None,
) -> dict[str, Any]:
    """Transform raw guest-probe observation into D107 viewport-framed pure-player perspective."""
    pcfg = cfg.perception if isinstance(cfg, AgentRuntimeConfig) else (cfg if isinstance(cfg, PerceptionConfig) else PerceptionConfig())
    hero = raw.get("hero") if isinstance(raw.get("hero"), dict) else None
    hx = float(hero["x"]) if hero and isinstance(hero.get("x"), (int, float)) else None
    hy = float(hero["y"]) if hero and isinstance(hero.get("y"), (int, float)) else None

    vp_raw = raw.get("viewport") if isinstance(raw.get("viewport"), dict) else {}
    cx = float(vp_raw["centerX"]) if isinstance(vp_raw.get("centerX"), (int, float)) else hx
    cy = float(vp_raw["centerY"]) if isinstance(vp_raw.get("centerY"), (int, float)) else hy
    half_w = float(vp_raw["halfW"]) if isinstance(vp_raw.get("halfW"), (int, float)) else pcfg.viewport_half_w
    half_h = float(vp_raw["halfH"]) if isinstance(vp_raw.get("halfH"), (int, float)) else pcfg.viewport_half_h
    viewport = {"centerX": cx, "centerY": cy, "halfW": half_w, "halfH": half_h}

    enemies_all = [_sanitize_enemy(e) for e in _annotate_relative(raw.get("enemies") or [], hx, hy)]
    alive_enemies = [
        e for e in enemies_all
        if e.get("alive", True) and _in_viewport(e, cx, cy, half_w, half_h)
    ]
    allies = _annotate_relative(raw.get("allies") or [], hx, hy)
    npcs_all = _annotate_relative(raw.get("npcs") or [], hx, hy)
    rewards_all = _annotate_relative(raw.get("rewards") or [], hx, hy)
    doors_all = _annotate_relative(raw.get("doors") or [], hx, hy)
    shop_all = _annotate_relative(raw.get("shopItems") or [], hx, hy)

    npcs = [n for n in npcs_all if _in_viewport(n, cx, cy, half_w, half_h)]
    rewards = [r for r in rewards_all if _in_viewport(r, cx, cy, half_w, half_h)]
    doors = [d for d in doors_all if _in_viewport(d, cx, cy, half_w, half_h) or _is_room_wide_door(d)]
    shop_items = [s for s in shop_all if _in_viewport(s, cx, cy, half_w, half_h)]

    raw_unified = raw.get("interactables")
    if isinstance(raw_unified, list):
        all_interactables = _annotate_relative(raw_unified, hx, hy)
        extra_in_viewport = [
            it for it in all_interactables
            if _in_viewport(it, cx, cy, half_w, half_h)
            or (str(it.get("kind") or "").lower() == "door" and _is_room_wide_door(it))
        ]
    else:
        all_interactables = []
        for kind_lbl, arr in (("reward", rewards_all), ("door", doors_all), ("shop", shop_all), ("npc", npcs_all)):
            for it in arr:
                row = dict(it)
                row.setdefault("kind", kind_lbl)
                all_interactables.append(row)
        all_interactables.sort(key=lambda r: (r.get("dist", 999999.0), str(r.get("key") or r.get("id") or "")))
        extra_in_viewport = []

    interactables = _tier_interactables(
        npcs,
        rewards,
        doors,
        shop_items,
        extra_items=extra_in_viewport,
        near_dist=pcfg.near_dist_px,
    )
    projectiles = _annotate_relative(
        [
            p for p in (raw.get("projectiles") or [])
            if isinstance(p, dict) and p.get("hostile", True) and _in_viewport(p, cx, cy, half_w, half_h)
        ],
        hx,
        hy,
    )

    hero_summary = None
    if hero:
        hp = hero.get("hp")
        mhp = hero.get("maxHp")
        hp_pct = round(float(hp) / float(mhp), 3) if isinstance(hp, (int, float)) and isinstance(mhp, (int, float)) and mhp > 0 else None
        hero_summary = {
            "seat": hero.get("seat"),
            "x": hero.get("x"),
            "y": hero.get("y"),
            "facing": hero.get("facing"),
            "hp": hp,
            "maxHp": mhp,
            "hpPct": hp_pct,
            "mana": hero.get("mana"),
            "maxMana": hero.get("maxMana"),
            "lastStands": hero.get("lastStands"),
            "weapon": hero.get("weapon"),
            "traits": hero.get("traits") or [],
            "alive": hero.get("alive", True),
            "blocked": hero.get("blocked"),
            "inputAllowed": hero.get("inputAllowed", True),
        }
        for opt_k in ("name", "weaponDisplayName", "moving", "speed", "moveDir", "action", "costume", "navMoving", "localX", "localY", "localFacing"):
            if opt_k in hero and hero.get(opt_k) is not None:
                hero_summary[opt_k] = hero.get(opt_k)

    nc_raw = raw.get("nearbyClearance")
    nearby_clearance = nc_raw if isinstance(nc_raw, dict) else None

    modals = raw.get("modals") if isinstance(raw.get("modals"), dict) else {}
    input_control = normalize_input_control(raw, hero=hero, modals=modals)
    view: dict[str, Any] = {
        "schema": raw.get("schema", 1),
        "ts": raw.get("ts"),
        "connection": raw.get("connection"),
        "seat": raw.get("seat"),
        "tick": raw.get("tick"),
        "room": raw.get("room"),
        "viewport": viewport,
        "hero": hero_summary,
        "inputControl": input_control,
        "nearbyClearance": nearby_clearance,
        "wallet": raw.get("wallet") or {},
        "enemyCount": len(alive_enemies),
        "enemies": alive_enemies,
        "npcs": npcs,
        "rewards": rewards,
        "doors": doors,
        "shopItems": shop_items,
        "interactables": interactables,
        "allInteractables": all_interactables,
        "allies": allies,
        "hostileProjectiles": projectiles,
        "bossBars": raw.get("bossBars") or [],
        "objectives": [o for o in (raw.get("objectives") or []) if isinstance(o, dict) and (o.get("text") or o.get("name"))],
        "events": raw.get("events") or [],
        "modals": modals,
        "thought": raw.get("thought"),
    }
    if screenshot_info is not None:
        view["screenshot"] = screenshot_info
    return view


def inspect_self(view: dict[str, Any]) -> dict[str, Any]:
    """D107 read-only self-inspection snapshot for FastBrain / SlowBrain (own seat only)."""
    hero = view.get("hero") if isinstance(view.get("hero"), dict) else {}
    room = view.get("room") if isinstance(view.get("room"), dict) else {}
    return {
        "seat": view.get("seat"),
        "connection": view.get("connection"),
        "room": {
            "name": room.get("name"),
            "hubLocal": room.get("hubLocal"),
            "encounterActive": room.get("encounterActive"),
            "exitsUnlocked": room.get("exitsUnlocked"),
        },
        "hp": hero.get("hp"),
        "maxHp": hero.get("maxHp"),
        "hpPct": hero.get("hpPct"),
        "mana": hero.get("mana"),
        "maxMana": hero.get("maxMana"),
        "lastStands": hero.get("lastStands"),
        "weapon": hero.get("weapon"),
        "traits": hero.get("traits") or [],
        "wallet": view.get("wallet") or {},
        "alive": hero.get("alive", True),
        "blocked": hero.get("blocked"),
        "inputControl": view.get("inputControl") or normalize_input_control(view),
        "nearbyClearance": view.get("nearbyClearance"),
    }


def _format_clearance_line(nc: dict[str, Any] | None) -> str | None:
    if not isinstance(nc, dict):
        return None
    open_d = nc.get("open") or []
    blk_d = nc.get("blocked") or []
    los = nc.get("targetProjectileLos")
    los_s = f" targetProjectileLos={los}" if los is not None else ""
    return f"NearbyClearance: open={open_d} blocked={blk_d}{los_s}"


def format_observe_text(view: dict[str, Any], cfg: AgentRuntimeConfig | PerceptionConfig | None = None) -> str:
    """Compact pure-player text representation for terminal & SlowBrain LLM prompts."""
    pcfg = cfg.perception if isinstance(cfg, AgentRuntimeConfig) else (cfg if isinstance(cfg, PerceptionConfig) else PerceptionConfig())
    room = view.get("room") or {}
    hero = view.get("hero") or {}
    input_ctrl = view.get("inputControl") if isinstance(view.get("inputControl"), dict) else normalize_input_control(view)
    ic_reasons = input_ctrl.get("reasons") or []
    ic_str = (
        f"InputControl: operable={input_ctrl.get('operable')} locked={input_ctrl.get('locked')} "
        f"moveAllowed={input_ctrl.get('moveAllowed')} reasons={ic_reasons} ({input_ctrl.get('situation')})"
    )
    weapon_disp = hero.get("weaponDisplayName") or hero.get("weapon")
    lines = [
        f"Seat {view.get('seat')} | Conn={view.get('connection')} | Room={room.get('name')} (hubLocal={room.get('hubLocal')}, inst={room.get('inst')}, combat={room.get('encounterActive')}, done={room.get('encounterDone')}, exitsUnlocked={room.get('exitsUnlocked')})",
        f"Hero: HP={hero.get('hp')}/{hero.get('maxHp')} ({hero.get('hpPct')}) Mana={hero.get('mana')}/{hero.get('maxMana')} LastStands={hero.get('lastStands')} Weapon={weapon_disp} Facing={hero.get('facing')} Alive={hero.get('alive')} Blocked={hero.get('blocked')}",
        ic_str,
    ]
    traits = hero.get("traits") or []
    if traits:
        lines.append("Traits: " + ", ".join(
            f"{t.get('displayName') or t.get('name')}({t.get('rarity') or 'Common'},Lv{t.get('level') or 1})"
            for t in traits[:10] if isinstance(t, dict)
        ))
    nc_line = _format_clearance_line(view.get("nearbyClearance"))
    if nc_line:
        lines.append(nc_line)
    ally_report = tool_inspect_ally_state(view, cfg=pcfg)
    allies_rich = ally_report.get("allies") or []
    if allies_rich:
        ally_lines: list[str] = []
        for a in allies_rich[:4]:
            name_part = f"({a.get('name')})" if a.get("name") else ""
            move_part = f"moving({a.get('moveDir') or ''},spd={a.get('speed')})" if a.get("moving") else "idle"
            weapon_part = a.get("weaponDisplayName") or a.get("weapon") or "-"
            map_part = f"map={a.get('hubMap')}(same={a.get('sameMap')})" if a.get("hubMap") else ""
            flags: list[str] = []
            if a.get("busy"):
                flags.append("busy")
            if a.get("blocked"):
                flags.append(f"blocked={a.get('blocked')}")
            if a.get("moveBlocked"):
                flags.append("moveBlocked")
            flag_part = f", flags={','.join(flags)}" if flags else ""
            near_it = a.get("nearInteractable")
            near_part = ""
            if isinstance(near_it, dict):
                alert_tag = "[!]" if near_it.get("hasAlert") else ""
                n_lbl = near_it.get("displayName") or near_it.get("type") or near_it.get("kind")
                near_part = f", near={n_lbl}{alert_tag}(d={near_it.get('dist')})"
            a_traits = [
                str(t.get("displayName") or t.get("name"))
                for t in (a.get("traits") or [])[: pcfg.max_prompt_ally_traits]
                if isinstance(t, dict)
            ]
            tr_part = f", traits=[{','.join(a_traits)}]" if a_traits else ""
            ally_lines.append(
                f"Seat{a.get('seat')}{name_part}(dist={a.get('dist')}, rel=({a.get('dx')},{a.get('dy')}), "
                f"{move_part}, HP={a.get('hp')}/{a.get('maxHp')}, MP={a.get('mana')}/{a.get('maxMana')}, "
                f"LS={a.get('lastStands')}, alive={a.get('alive')}, w={weapon_part}"
                + (f", {map_part}" if map_part else "")
                + flag_part
                + near_part
                + tr_part
                + ")"
            )
        lines.append("Allies: " + "; ".join(ally_lines))
    if view.get("wallet"):
        wallet_str = ", ".join(f"{k}={v}" for k, v in sorted(view["wallet"].items()))
        lines.append(f"Wallet: {wallet_str}")
    objectives = view.get("objectives") or []
    if objectives:
        obj_set = next((o.get("set") for o in objectives if isinstance(o, dict) and o.get("set")), None)
        obj_parts: list[str] = []
        for o in objectives[:12]:
            if not isinstance(o, dict):
                continue
            txt = str(o.get("text") or o.get("name") or "").strip()
            if not txt:
                continue
            st = str(o.get("status") or "Active")
            st_tag = "已完成" if st == "Complete" else "待完成"
            goal_tag = f",goal={o['goal']}" if isinstance(o.get("goal"), (int, float)) else ""
            obj_parts.append(f"{txt}[{st_tag}{goal_tag}]")
        if obj_parts:
            set_hdr = f" ({obj_set})" if obj_set else ""
            lines.append(f"Objectives{set_hdr}: " + "; ".join(obj_parts))
    enemies = view.get("enemies") or []
    if enemies:
        lines.append(f"Enemies ({len(enemies)}, visible in viewport):")
        for e in enemies[:8]:
            lines.append(
                f"  - {e.get('type')} dist={e.get('dist')} rel=({e.get('dx')},{e.get('dy')}) ang={e.get('angleDeg')} hp={e.get('hp')}/{e.get('maxHp')} arm={e.get('armor', 0)}"
            )
    else:
        lines.append("Enemies: none")
    inter = view.get("interactables")
    if isinstance(inter, dict):
        def _fmt_it(it: dict[str, Any]) -> str:
            extra = ""
            if it.get("targetMap"):
                extra += f",to={it.get('targetMap')}"
            if it.get("startingBiome"):
                extra += f",biome={it.get('startingBiome')}"
            if it.get("useText"):
                extra += f",use={it.get('useText')}"
            alert = "[!]" if it.get("hasAlert") else ""
            atk_tag = "[可攻击练手]" if (it.get("attackable") or it.get("trainingTarget")) else ""
            lbl = it.get("displayName") or it.get("type")
            type_suffix = f"/{it.get('type')}" if it.get("displayName") and it.get("type") and it.get("displayName") != it.get("type") else ""
            return f"{it.get('kind')}:{lbl}{type_suffix}{alert}{atk_tag}#{it.get('id')}(dist={it.get('dist')}{extra},rel=({it.get('dx')},{it.get('dy')}))"
        for label, key in (("InReach(<=180px)", "inReach"), ("Near(180-550px)", "near"), ("Visible(>550px)", "visible")):
            arr_it = inter.get(key) or []
            if arr_it:
                lines.append(f"{label}: " + "; ".join(_fmt_it(x) for x in arr_it[:6]))
    unified_all = extract_unified_interactables(view)
    if unified_all:
        def _fmt_u(it: dict[str, Any]) -> str:
            alert = "[!]" if it.get("hasAlert") else ""
            atk_tag = "[可攻击练手]" if (it.get("attackable") or it.get("trainingTarget")) else ""
            lbl = it.get("displayName") or it.get("type") or "-"
            u_txt = f" '{it['useText']}'" if it.get("useText") else ""
            extra = ""
            if it.get("targetMap"):
                extra += f",to={it['targetMap']}"
            if it.get("cost") is not None:
                extra += f",cost={it['cost']}"
            return f"{it.get('kind')}:{lbl}{alert}{atk_tag}#{it.get('id')}(d={it.get('useDist', it.get('dist'))},st={it.get('state')}{extra}{u_txt})"
        lines.append(
            f"RoomInteractables ({len(unified_all)}): "
            + "; ".join(_fmt_u(x) for x in unified_all[: pcfg.max_prompt_interactables])
        )
    doors = view.get("doors") or []
    if doors:
        def _door_desc(d: dict[str, Any]) -> str:
            extra = ""
            if d.get("targetMap"):
                extra += f", to={d.get('targetMap')}"
            if d.get("startingBiome"):
                extra += f", biome={d.get('startingBiome')}"
            lbl = d.get("displayName") or d.get("type")
            return f"{lbl}#{d.get('id')}(st={d.get('state')}{extra}, tier={d.get('tier', 'visible')}, dist={d.get('useDist', d.get('dist'))}, rel=({d.get('useDx', d.get('dx'))},{d.get('useDy', d.get('dy'))}))"
        lines.append("Doors: " + "; ".join(_door_desc(d) for d in doors[:6]))
    modals = view.get("modals") or {}
    if modals.get("roomIntroActive"):
        lines.append(f"MODAL ROOM_INTRO: active (fn={modals.get('roomIntroFn')}, banner={modals.get('roomIntroBanner')})")
    active_screen = modals.get("activeScreen")
    active_screens = modals.get("activeScreens")
    if isinstance(active_screen, dict) and active_screen.get("name"):
        btns = active_screen.get("buttons") or []
        btn_lines = []
        for b in btns[:24]:
            if not isinstance(b, dict):
                continue
            tags = []
            if b.get("equipped") is True:
                tags.append("已装备")
            if b.get("unlocked") is False:
                tags.append("未解锁")
            if b.get("usable") is False:
                tags.append("不可点")
            if b.get("cost") is not None:
                tags.append(f"cost={b['cost']}")
            if b.get("hotkey"):
                tags.append(f"hotkey={b['hotkey']}")
            tag_s = f"({','.join(tags)})" if tags else ""
            btn_lines.append(f"[id={b.get('id')}]{b.get('label') or b.get('key')}{tag_s}")
        lines.append(
            f"MODAL ACTIVE_SCREEN ({active_screen.get('name')}): "
            + ("; ".join(btn_lines) if btn_lines else "无可用按钮")
            + " (可用 screenAction={op:'click',buttonId:...} 精确点选，或 op:'close' 退出)"
        )
    elif isinstance(active_screens, list) and active_screens:
        lines.append("MODAL ACTIVE_SCREENS: " + ", ".join(str(s) for s in active_screens) + " (可输出 screenAction={op:'close'} 按Cancel退出)")
    if modals.get("boon"):
        bm = modals["boon"]
        opts = ", ".join(
            f"[{o.get('index')}] {o.get('displayName') or o.get('name')} ({o.get('name')}, {o.get('rarity')})"
            for o in (bm.get("options") or [])
        )
        lines.append(f"MODAL BOON ({bm.get('lootDisplayName') or bm.get('loot')}): {opts}")
    ql = modals.get("questLog") or (active_screen.get("questLog") if isinstance(active_screen, dict) else None)
    if isinstance(ql, dict):
        sel_q = ql.get("selectedQuest") if isinstance(ql.get("selectedQuest"), dict) else None
        sel_hdr = ""
        if sel_q:
            rew = f"{sel_q.get('rewardDisplayName') or sel_q.get('rewardResource')}x{sel_q.get('rewardAmount')}" if sel_q.get("rewardResource") else "none"
            sel_hdr = (
                f" | Selected=#{sel_q.get('index')} {sel_q.get('title')}({sel_q.get('name')}) "
                f"[{sel_q.get('status')}, prog={sel_q.get('completedCount', 0)}/{sel_q.get('totalCount', 0)}, reward={rew}]"
            )
            if sel_q.get("description"):
                sel_hdr += f" — {sel_q.get('description')}"
        lines.append(
            f"MODAL QUEST_LOG: total={ql.get('totalQuests', 0)} ready={ql.get('numToCashOut', 0)} "
            f"scroll={ql.get('scrollOffset', 0)}/{ql.get('itemsPerPage', 10)}{sel_hdr}"
        )
    dlg = modals.get("dialogue")
    if isinstance(dlg, dict):
        spk = dlg.get("speakerDisplayName") or dlg.get("speaker") or "-"
        wfor = dlg.get("waitingFor") or "active"
        txt = dlg.get("text") or dlg.get("textKey") or ""
        ch_list = dlg.get("choices") or []
        ch_str = ""
        if ch_list:
            ch_str = " | Choices: " + ", ".join(
                f"[{c.get('index')}] {c.get('label') or c.get('key')}"
                for c in ch_list if isinstance(c, dict)
            )
        lines.append(f"MODAL DIALOGUE ({dlg.get('mode') or 'active'}, wait={wfor}) {spk}: {txt}{ch_str}")
    elif dlg:
        lines.append("MODAL DIALOGUE: active")
    if modals.get("exitVote"):
        lines.append(f"MODAL EXIT_VOTE: {modals['exitVote']}")
    if modals.get("gather"):
        gm = modals["gather"]
        lines.append(f"MODAL GATHER: {gm}")
    if modals.get("cutsceneLock"):
        lines.append("MODAL CUTSCENE_LOCK: active")
    game_events = view.get("events") or []
    if game_events:
        lines.append(
            "RecentEvents: "
            + "; ".join(f"#{e.get('seq')} {e.get('kind')}:{e.get('summary')}" for e in game_events[-3:])
        )
    return "\n".join(lines)


def inspect_ui(view: dict[str, Any]) -> dict[str, Any]:
    """Read-only extraction of all player-visible UI pages, screens, quests & dialogue modals."""
    modals = view.get("modals") if isinstance(view.get("modals"), dict) else {}
    active_screen = modals.get("activeScreen") if isinstance(modals.get("activeScreen"), dict) else None
    quest_log = modals.get("questLog")
    if not isinstance(quest_log, dict) and active_screen and isinstance(active_screen.get("questLog"), dict):
        quest_log = active_screen.get("questLog")
    dialogue = modals.get("dialogue")
    if not isinstance(dialogue, dict) and active_screen and isinstance(active_screen.get("dialogue"), dict):
        dialogue = active_screen.get("dialogue")
    return {
        "seat": view.get("seat"),
        "tick": view.get("tick"),
        "room": view.get("room"),
        "inputControl": view.get("inputControl") or normalize_input_control(view),
        "objectives": view.get("objectives") or [],
        "activeScreens": modals.get("activeScreens") or [],
        "activeScreen": active_screen,
        "questLog": quest_log if isinstance(quest_log, dict) else None,
        "dialogue": dialogue if isinstance(dialogue, dict) else None,
        "boon": modals.get("boon") if isinstance(modals.get("boon"), dict) else None,
        "exitVote": modals.get("exitVote") if isinstance(modals.get("exitVote"), dict) else None,
        "runClear": modals.get("runClear") if isinstance(modals.get("runClear"), dict) else None,
        "cutsceneLock": bool(modals.get("cutsceneLock")),
    }


def format_ui_text(ui: dict[str, Any]) -> str:
    """Human-readable summary of active UI pages, QuestLog entries, and NPC Dialogue."""
    room = ui.get("room") if isinstance(ui.get("room"), dict) else {}
    screens = ui.get("activeScreens") or []
    lines = [
        f"Seat {ui.get('seat')} | Room={room.get('name')} | ActiveScreens={screens if screens else 'none'}",
    ]
    objs = ui.get("objectives") or []
    if objs:
        lines.append(
            "HUD Objectives: "
            + "; ".join(
                f"{o.get('text') or o.get('name')}[{o.get('status') or 'Active'}]"
                for o in objs[:12] if isinstance(o, dict)
            )
        )
    scr = ui.get("activeScreen")
    if isinstance(scr, dict) and scr.get("name"):
        sel_info = f" selected={scr.get('selectedName') or scr.get('selectedKey') or scr.get('selectedId')}" if (scr.get("selectedName") or scr.get("selectedId")) else ""
        lines.append(f"ActiveScreen: {scr.get('name')}{sel_info}")
        btns = scr.get("buttons") or []
        if btns:
            lines.append(
                "  Buttons: "
                + "; ".join(
                    f"[id={b.get('id')},key={b.get('key')}]{b.get('label') or b.get('name') or b.get('key')}"
                    + (f"(hotkey={b.get('hotkey')})" if b.get("hotkey") else "")
                    for b in btns[:20] if isinstance(b, dict)
                )
            )
        items = scr.get("items") or []
        hover_only = [it for it in items if isinstance(it, dict) and not it.get("pressFn") and it.get("hoverFn")]
        if hover_only:
            lines.append(
                f"  FocusableItems ({len(hover_only)}): "
                + "; ".join(
                    f"[#{it.get('index') or '?'},id={it.get('id')}]{it.get('label') or it.get('name') or it.get('key')}"
                    + ("*" if it.get("selected") else "")
                    for it in hover_only[:16]
                )
            )
    ql = ui.get("questLog")
    if isinstance(ql, dict):
        lines.append(
            f"QuestLog: total={ql.get('totalQuests', 0)} readyToCashOut={ql.get('numToCashOut', 0)} "
            f"scrollOffset={ql.get('scrollOffset', 0)} itemsPerPage={ql.get('itemsPerPage', 10)}"
        )
        sel = ql.get("selectedQuest")
        if isinstance(sel, dict):
            rew = (
                f"{sel.get('rewardDisplayName') or sel.get('rewardResource')} x{sel.get('rewardAmount')}"
                if sel.get("rewardResource")
                else "none"
            )
            lines.append(
                f"  SelectedQuest: #{sel.get('index')} {sel.get('title')} ({sel.get('name')}) "
                f"status={sel.get('status')} progress={sel.get('completedCount', 0)}/{sel.get('totalCount', 0)} reward={rew}"
            )
            if sel.get("description"):
                lines.append(f"  Description: {sel.get('description')}")
            reqs = sel.get("requirements") or []
            if reqs:
                req_parts = []
                for r in reqs[:16]:
                    if not isinstance(r, dict):
                        continue
                    mark = "✓" if r.get("complete") else "○"
                    if isinstance(r.get("goal"), (int, float)):
                        req_parts.append(f"{mark}{r.get('label')}({r.get('current', 0)}/{r.get('goal')})")
                    else:
                        req_parts.append(f"{mark}{r.get('label')}")
                lines.append("  Requirements: " + ", ".join(req_parts))
        for q in (ql.get("quests") or [])[:20]:
            if not isinstance(q, dict):
                continue
            star = "*" if q.get("selected") else " "
            page_tag = "" if q.get("visibleOnPage", True) else " [off-page]"
            rew_q = (
                f" -> {q.get('rewardDisplayName') or q.get('rewardResource')}x{q.get('rewardAmount')}"
                if q.get("rewardResource")
                else ""
            )
            lines.append(
                f"  {star} #{q.get('index')} [{q.get('status')}] {q.get('title')} ({q.get('name')}) "
                f"({q.get('completedCount', 0)}/{q.get('totalCount', 0)}){rew_q}{page_tag}"
            )
    dlg = ui.get("dialogue")
    if isinstance(dlg, dict):
        spk = dlg.get("speakerDisplayName") or dlg.get("speaker") or "-"
        lines.append(
            f"Dialogue: mode={dlg.get('mode')} waitingFor={dlg.get('waitingFor')} "
            f"set={dlg.get('textLinesName')} speaker={spk}"
        )
        if dlg.get("text"):
            lines.append(f"  Text: {dlg.get('text')}")
        for c in dlg.get("choices") or []:
            if isinstance(c, dict):
                lines.append(f"  Choice [{c.get('index')}] (id={c.get('id')}): {c.get('label') or c.get('key')}")
    boon = ui.get("boon")
    if isinstance(boon, dict):
        lines.append(f"BoonMenu ({boon.get('lootDisplayName') or boon.get('loot')}):")
        for o in boon.get("options") or []:
            if isinstance(o, dict):
                dname = o.get("displayName")
                tname = o.get("name")
                lbl = f"{dname} [{tname}]" if (dname and tname and dname != tname) else (dname or tname)
                slot_s = f" slot={o.get('slot')}" if o.get("slot") else ""
                desc_s = f" - {o.get('description')}" if o.get("description") else ""
                lines.append(f"  [{o.get('index')}] {lbl} ({o.get('rarity')}){slot_s}{desc_s}")
    return "\n".join(lines)


def format_fast_observe_text(view: dict[str, Any]) -> str:
    """D107 FastBrain view: minimal close-range sensing out of combat; viewport enemies + LOS in combat."""
    room = view.get("room") or {}
    hero = view.get("hero") or {}
    lines = [
        f"Room={room.get('name')} (hubLocal={room.get('hubLocal')}, combat={room.get('encounterActive')}) | Hero: HP={hero.get('hp')}/{hero.get('maxHp')} Facing={hero.get('facing')} Blocked={hero.get('blocked')}",
    ]
    nc = view.get("nearbyClearance")
    nc_line = _format_clearance_line(nc)
    if nc_line:
        lines.append(nc_line)
        if isinstance(nc, dict) and isinstance(nc.get("freeDistPx"), dict):
            lines.append("FreeDistPx: " + json.dumps(nc["freeDistPx"], ensure_ascii=False))
    inter = view.get("interactables") if isinstance(view.get("interactables"), dict) else {}
    in_reach = inter.get("inReach") or []
    near = inter.get("near") or []
    if in_reach:
        lines.append("InReach(<=180px): " + "; ".join(f"{x.get('kind')}:{x.get('type')}#{x.get('id')}(dist={x.get('dist')})" for x in in_reach[:4]))
    if near:
        lines.append("Near(180-550px): " + "; ".join(f"{x.get('kind')}:{x.get('type')}#{x.get('id')}(dist={x.get('dist')},rel=({x.get('dx')},{x.get('dy')}))" for x in near[:4]))
    enemies = view.get("enemies") or []
    if enemies:
        lines.append(f"VisibleEnemies ({len(enemies)}):")
        for e in enemies[:6]:
            lines.append(
                f"  - {e.get('type')} key={e.get('key')} dist={e.get('dist')} rel=({e.get('dx')},{e.get('dy')}) hp={e.get('hp')}/{e.get('maxHp')} arm={e.get('armor', 0)}"
            )
        projs = view.get("hostileProjectiles") or []
        if projs:
            lines.append(f"HostileProjectiles: {len(projs)} nearest dist={projs[0].get('dist')}")
    return "\n".join(lines)
