"""Pure-player perspective CLI and client library for H2T D094.

Strict player-perspective contract:
  1. ZERO cheat primitives: never touches authority commands (god, kill-all,
     teleport, state set, reward take) or authority-only status files.
  2. 100% pure-player observation: reads ONLY this guest seat's own synced view
     (`<guestN>/profile/Hades2Together/player-observe.json`, exported read-only
     by tools/dual/guest-probe.lua) + optional screenshot of ONLY this guest's
     own game window (tools/player/window_capture.py).
  3. 100% pure-player actions: drives ONLY stock player input/UI channels:
     - own-input.txt (moveX, moveY, semantic intent tokens, duration, aimDegrees)
     - guestui-cmd.txt (boon click/choose, runclear close, cutscene skip)
     - exit-vote.txt (door vote start/confirm/cancel)
     - talk.txt (dialogue advance/vote/choose)
     - player-thought.txt (pure local overhead thought display, D040-safe)
"""

from __future__ import annotations

import argparse
import json
import math
import os
import sys
import threading
import time
import uuid
from pathlib import Path
from typing import Any

HERE = Path(__file__).resolve().parent
if str(HERE) not in sys.path:
    sys.path.insert(0, str(HERE))

if __name__ == "__main__":
    from ipc_wire import try_forward_cli_argv  # noqa: E402

    _fast_rc = try_forward_cli_argv(sys.argv[1:])
    if _fast_rc is not None:
        raise SystemExit(_fast_rc)

from agent_config import AgentRuntimeConfig, PerceptionConfig  # noqa: E402
from agent_tools import (  # noqa: E402
    extract_unified_interactables,
    format_ally_state_text,
    format_interactables_text,
    inspect_ally_state as tool_inspect_ally_state,
    inspect_interactables as tool_inspect_interactables,
)
from blackboard import (  # noqa: E402
    Blackboard,
    default_state_dir,
    normalize_stance,
    write_thought_file,
)
from navigator import LocalNavigator  # noqa: E402
from window_capture import (  # noqa: E402
    capture_window_png,
    capture_window_rgb,
    find_guest_window,
    write_comparison_png,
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


def default_trio_root() -> Path:
    env = os.environ.get("H2T_TRIO_ROOT")
    if env:
        return Path(env)
    return Path(os.environ.get("USERPROFILE", ".")) / "Hades2Together" / "trio-shared"


def resolve_guest_profile(seat: int, trio_root: str | Path | None = None,
                          profile_dir: str | Path | None = None) -> tuple[Path, Path | None]:
    """Return (guest_h2t_dir, package_root) for the target guest seat ONLY."""
    if profile_dir is not None and str(profile_dir).strip() != "":
        return Path(profile_dir), None
    if seat not in (1, 2):
        raise ValueError(f"Guest seat must be 1 or 2, got {seat}")
    store = Path(trio_root) if trio_root is not None else default_trio_root()
    pkg = store / "package"
    guest_dir = pkg / f"guest{seat}" / "profile" / "Hades2Together"
    return guest_dir, pkg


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
    """Normalize per-seat input control gate + SlowBrain situation description.

    Supports both structured `raw["inputControl"]` from guest-probe.lua and legacy
    or partial payloads (`hero.blocked` list/str, `hero.blockMoveOnly`,
    `hero.inputAllowed`, `modals.cutsceneLock`, `modals.roomIntroActive`, etc.).
    """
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
        for opt_k in ("name", "weaponDisplayName", "moving", "speed", "moveDir", "action", "costume"):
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
                lines.append(f"  [{o.get('index')}] {o.get('displayName') or o.get('name')} ({o.get('rarity')})")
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


def _atomic_write_text(path: Path, text: str, encoding: str = "utf-8") -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(f"{path.name}.{os.getpid()}.{uuid.uuid4().hex[:8]}.tmp")
    tmp.write_bytes(text.encode(encoding))
    for attempt in range(30):
        try:
            os.replace(tmp, path)
            return
        except PermissionError:
            if attempt == 29:
                tmp.unlink(missing_ok=True)
                raise
            time.sleep(0.008)


def _read_json_retry(path: Path, attempts: int = 20) -> dict[str, Any] | None:
    for idx in range(attempts):
        try:
            if path.is_file():
                raw = path.read_text(encoding="utf-8")
                if raw.strip():
                    data = json.loads(raw)
                    if isinstance(data, dict):
                        return data
        except (PermissionError, FileNotFoundError, OSError, json.JSONDecodeError):
            pass
        if idx < attempts - 1:
            time.sleep(0.015)
    return None


class PlayerSeatClient:
    """Pure-player controller bound to ONE guest seat (never touches authority)."""

    def __init__(
        self,
        seat: int = 0,
        trio_root: str | Path | None = None,
        profile_dir: str | Path | None = None,
        state_dir: str | Path | None = None,
        duo_chat_path: str | Path | None = None,
        window_pid: int | None = None,
        runtime_config: AgentRuntimeConfig | None = None,
    ):
        has_profile_dir = profile_dir is not None and str(profile_dir).strip() != ""
        raw_seat = int(seat)
        if not has_profile_dir and raw_seat == 0:
            raw_seat = 1
        if raw_seat < 0 or raw_seat > 16:
            raise ValueError(f"Seat must be in 0..16, got {raw_seat}")
        self.seat = raw_seat
        self.window_pid: int | None = int(window_pid) if window_pid is not None and int(window_pid) > 0 else None
        self.runtime_config: AgentRuntimeConfig | None = runtime_config
        self.profile_dir, self.package_root = resolve_guest_profile(self.seat, trio_root, profile_dir)
        self.blackboard = Blackboard(state_dir or default_state_dir(), duo_chat_path=duo_chat_path)
        self._cmd_id = int(time.time() * 1000)
        self._nav_fallback: LocalNavigator | None = None

    def _next_id(self) -> int:
        self._cmd_id = max(self._cmd_id + 1, int(time.time() * 1000))
        return self._cmd_id

    # ----------------------------------------------------------- observation --

    def _sync_seat_from_raw(self, data: dict[str, Any]) -> None:
        raw_seat = data.get("seat")
        if (
            isinstance(raw_seat, (int, float))
            and not isinstance(raw_seat, bool)
            and int(raw_seat) == raw_seat
        ):
            seat_i = int(raw_seat)
            if 1 <= seat_i <= 16 and (self.seat <= 0 or self.seat != seat_i):
                self.seat = seat_i

    def read_raw_observe(self) -> dict[str, Any]:
        obs_path = self.profile_dir / "player-observe.json"
        data = _read_json_retry(obs_path)
        if data is None:
            raise FileNotFoundError(
                f"Pure-player observation file not found or unreadable: {obs_path}. "
                "Ensure game is running and AgentBridge / guest-probe.lua is active."
            )
        self._sync_seat_from_raw(data)
        return data

    def wait_for_observe(
        self,
        timeout_sec: float = 60.0,
        poll_sec: float = 0.5,
        stop_event: threading.Event | None = None,
        require_seat: bool = False,
    ) -> dict[str, Any] | None:
        """Wait patiently during game startup until player-observe.json is readable (and optionally has seat 1..16)."""
        obs_path = self.profile_dir / "player-observe.json"
        poll = max(0.02, float(poll_sec))
        timeout = max(0.0, float(timeout_sec))
        deadline = time.monotonic() + timeout
        while True:
            if stop_event is not None and stop_event.is_set():
                return None
            data = _read_json_retry(obs_path, attempts=3)
            if data is not None:
                self._sync_seat_from_raw(data)
                if not require_seat or self.seat >= 1:
                    return data
            remaining = deadline - time.monotonic()
            if remaining <= 0.0:
                return None
            sleep_s = min(poll, remaining)
            if stop_event is not None:
                if stop_event.wait(timeout=sleep_s):
                    return None
            else:
                time.sleep(sleep_s)

    def observe(self, capture: bool = False, screenshot_path: Path | None = None,
                max_width: int = 640) -> dict[str, Any]:
        raw = self.read_raw_observe()
        shot = None
        if capture:
            shot = self.capture_screenshot(out_path=screenshot_path, max_width=max_width)
        return build_player_view(raw, screenshot_info=shot, cfg=self.runtime_config)

    def _resolve_own_window(self) -> tuple[int | None, str | None, str | None]:
        has_pid_hint = bool(
            self.window_pid is not None
            or str(os.environ.get("H2T_OWN_GAME_PID") or "").strip()
            or (self.profile_dir / "ai-guest.pid").is_file()
        )
        if self.package_root is None and not has_pid_hint:
            return None, None, "window_capture_unavailable_in_profile_dir_mode"
        hwnd, title = find_guest_window(
            self.package_root,
            self.seat,
            own_pid=self.window_pid,
            bridge_dir=self.profile_dir,
        )
        if hwnd is None:
            return None, None, f"guest{self.seat}_window_not_found"
        return hwnd, title, None

    def capture_screenshot(self, out_path: Path | None = None, max_width: int = 640) -> dict[str, Any]:
        hwnd, title, err = self._resolve_own_window()
        if hwnd is None:
            return {"ok": False, "error": err or f"guest{self.seat}_window_not_found"}
        target = out_path or (self.blackboard.root / "screenshots" / f"guest{self.seat}_{int(time.time() * 1000)}.png")
        res = capture_window_png(hwnd, target, max_width=max_width)
        res["windowTitle"] = title
        return res

    def capture_frame_rgb(self, max_width: int = 440) -> dict[str, Any]:
        hwnd, title, err = self._resolve_own_window()
        if hwnd is None:
            return {"ok": False, "error": err or f"guest{self.seat}_window_not_found"}
        res = capture_window_rgb(hwnd, max_width=max_width)
        res["windowTitle"] = title
        return res

    def write_comparison_screenshot(
        self,
        prev_frame: dict[str, Any],
        curr_frame: dict[str, Any],
        out_path: Path | None = None,
    ) -> dict[str, Any]:
        if not (prev_frame.get("ok") and curr_frame.get("ok")):
            return {"ok": False, "error": "invalid_frames"}
        if prev_frame.get("width") != curr_frame.get("width") or prev_frame.get("height") != curr_frame.get("height"):
            return {"ok": False, "error": "frame_size_mismatch"}
        target = out_path or (self.blackboard.root / "screenshots" / f"guest{self.seat}_cmp_{int(time.time() * 1000)}.png")
        return write_comparison_png(
            prev_frame["rgb"],
            curr_frame["rgb"],
            int(curr_frame["width"]),
            int(curr_frame["height"]),
            target,
        )

    # --------------------------------------------------- pure-player intent --

    def send_intent(
        self,
        move_x: float,
        move_y: float,
        tokens: str | list[str] | tuple[str, ...] | set[str] | None = None,
        seconds: float = 0.35,
        aim_deg: float | None = None,
    ) -> dict[str, Any]:
        mx = max(-1.0, min(1.0, float(move_x)))
        my = max(-1.0, min(1.0, float(move_y)))
        norm_tokens = normalize_intent_tokens(tokens)
        tok_field = ",".join(norm_tokens) if norm_tokens else "none"
        sec = max(0.02, min(10.0, float(seconds)))
        cid = self._next_id()
        tail = f" {float(aim_deg) % 360.0:.1f}" if aim_deg is not None else ""
        text = f"{cid}\n{mx:.3f} {my:.3f} {tok_field} {sec:.3f}{tail}\n"
        _atomic_write_text(self.profile_dir / "own-input.txt", text, encoding="ascii")
        return {
            "ok": True,
            "id": cid,
            "moveX": round(mx, 3),
            "moveY": round(my, 3),
            "tokens": list(norm_tokens),
            "seconds": round(sec, 3),
            "aimDeg": round(float(aim_deg) % 360.0, 1) if aim_deg is not None else None,
        }

    def send_intent_segments(
        self,
        segments: list[tuple[float, float, str | list[str] | tuple[str, ...] | None, float, float | None]],
    ) -> dict[str, Any]:
        """Write a multi-segment pure-player semantic intent script to own-input.txt."""
        cid = self._next_id()
        lines = [str(cid)]
        for mx, my, toks, sec, aim in segments:
            mx_c = max(-1.0, min(1.0, float(mx)))
            my_c = max(-1.0, min(1.0, float(my)))
            tok_field = format_intent_tokens(toks)
            sec_c = max(0.02, min(10.0, float(sec)))
            tail = f" {float(aim) % 360.0:.1f}" if aim is not None else ""
            lines.append(f"{mx_c:.3f} {my_c:.3f} {tok_field} {sec_c:.3f}{tail}")
        _atomic_write_text(self.profile_dir / "own-input.txt", "\n".join(lines) + "\n", encoding="ascii")
        return {"ok": True, "id": cid, "segments": len(segments)}

    def stop(self) -> dict[str, Any]:
        cid = self._next_id()
        # Explicit short neutral release frame so Predictor & authority always receive neutral intent
        _atomic_write_text(self.profile_dir / "own-input.txt", f"{cid}\n0.000 0.000 none 0.050\n", encoding="ascii")
        return {"ok": True, "id": cid, "stopped": True}

    def move(self, dx: float, dy: float, seconds: float = 0.35, aim_deg: float | None = None,
             dash: bool = False) -> dict[str, Any]:
        nx, ny = normalize_vec(dx, dy)
        toks = ("dash",) if dash else ()
        return self.send_intent(nx, ny, tokens=toks, seconds=seconds, aim_deg=aim_deg)

    def attack(self, kind: str = "primary", dx: float = 0.0, dy: float = 0.0,
               aim_deg: float | None = None, seconds: float = 0.22) -> dict[str, Any]:
        k = kind.strip().lower()
        if k not in INTENT_TOKENS:
            raise ValueError(f"Unknown attack/intent kind: {kind}")
        nx, ny = normalize_vec(dx, dy)
        if aim_deg is None and (abs(nx) > 1e-3 or abs(ny) > 1e-3):
            aim_deg = screen_angle_deg(nx, ny)
        # Keep slight facing deflection along aim while swinging/casting
        return self.send_intent(nx * 0.25, ny * 0.25, tokens=(INTENT_TOKENS[k],), seconds=seconds, aim_deg=aim_deg)

    def use(self, seconds: float = 0.25) -> dict[str, Any]:
        return self.send_intent(0.0, 0.0, tokens=("interact",), seconds=seconds)

    # ---------------------------------------------------- pure-player modals --

    def _send_file_rpc(self, cmd_file: str, reply_file: str, body: str,
                       timeout: float = 3.0) -> dict[str, Any]:
        cid = self._next_id()
        line = f"{cid} {body}\n"
        _atomic_write_text(self.profile_dir / cmd_file, line, encoding="ascii")
        reply_path = self.profile_dir / reply_file
        deadline = time.monotonic() + timeout
        prefix = f"{cid} "
        while time.monotonic() < deadline:
            if reply_path.exists():
                try:
                    txt = reply_path.read_text(encoding="utf-8", errors="replace").strip()
                    if txt.startswith(prefix):
                        rest = txt[len(prefix):]
                        return {"ok": rest.startswith("ok"), "id": cid, "reply": txt}
                except OSError:
                    pass
            time.sleep(0.015)
        return {"ok": False, "id": cid, "reply": "timeout"}

    def boon_choose(self, choice: str | int, opportunity: str | None = None,
                    timeout: float = 3.0) -> dict[str, Any]:
        """Choose a boon option purely through this guest's BoonMenu/Client:chooseBoon."""
        s = str(choice).strip()
        if s.isdigit():
            return self._send_file_rpc("guestui-cmd.txt", "guestui-reply.txt", f"click boon {s}", timeout=timeout)
        body = f"boon {s}" + (f" {opportunity}" if opportunity else "")
        return self._send_file_rpc("guestui-cmd.txt", "guestui-reply.txt", body, timeout=timeout)

    def door_vote(self, op: str, door_id: int | None = None, timeout: float = 3.0) -> dict[str, Any]:
        op_clean = op.strip().lower()
        if op_clean not in ("start", "confirm", "cancel"):
            raise ValueError(f"door_vote op must be start|confirm|cancel, got {op}")
        body = op_clean if door_id is None else f"{op_clean} {int(door_id)}"
        return self._send_file_rpc("exit-vote.txt", "exit-vote-reply.txt", body, timeout=timeout)

    def talk(self, op: str = "advance", k: int | None = None, timeout: float = 3.0) -> dict[str, Any]:
        op_clean = op.strip().lower()
        if op_clean not in ("advance", "vote", "choose"):
            raise ValueError(f"talk op must be advance|vote|choose, got {op}")
        body = op_clean if k is None else f"{op_clean} {int(k)}"
        return self._send_file_rpc("talk.txt", "talk-reply.txt", body, timeout=timeout)

    def cutscene_skip(self, timeout: float = 3.0) -> dict[str, Any]:
        return self._send_file_rpc("guestui-cmd.txt", "guestui-reply.txt", "cutscene skip", timeout=timeout)

    def runclear_close(self, timeout: float = 3.0) -> dict[str, Any]:
        return self._send_file_rpc("guestui-cmd.txt", "guestui-reply.txt", "runclear close", timeout=timeout)

    def close_screen(self, screen_name: str | None = None, timeout: float = 2.0) -> dict[str, Any]:
        """Press native Cancel/Esc on the topmost open local screen (e.g. QuestLog, Arcana Altar, Cauldron)."""
        cmd = f"screen close {screen_name}" if screen_name else "screen close"
        return self._send_file_rpc("guestui-cmd.txt", "guestui-reply.txt", cmd, timeout=timeout)

    def screen_click(self, target: int | str, screen_name: str | None = None, timeout: float = 2.0) -> dict[str, Any]:
        """Click a button ID, key, item name, choice index, or hotkey on the topmost open native screen."""
        cmd = f"screen click {target} {screen_name}" if screen_name else f"screen click {target}"
        return self._send_file_rpc("guestui-cmd.txt", "guestui-reply.txt", cmd, timeout=timeout)

    def screen_select(self, target: int | str, screen_name: str | None = None, timeout: float = 2.0) -> dict[str, Any]:
        """Focus/hover a list or grid item (by index, ID, key, or item name) on the open native screen."""
        cmd = f"screen select {target} {screen_name}" if screen_name else f"screen select {target}"
        return self._send_file_rpc("guestui-cmd.txt", "guestui-reply.txt", cmd, timeout=timeout)

    def screen_scroll(self, direction: str, screen_name: str | None = None, timeout: float = 2.0) -> dict[str, Any]:
        """Scroll the active screen page (up|down|left|right)."""
        d = direction.strip().lower()
        if d not in ("up", "down", "left", "right"):
            raise ValueError(f"scroll direction must be up|down|left|right, got {direction}")
        cmd = f"screen scroll {d} {screen_name}" if screen_name else f"screen scroll {d}"
        return self._send_file_rpc("guestui-cmd.txt", "guestui-reply.txt", cmd, timeout=timeout)

    def inspect_ui(self) -> dict[str, Any]:
        """Read-only inspection of active UI screens, QuestLog entries/details, and NPC Dialogue."""
        return inspect_ui(self.observe(capture=False))

    def nav_target(self, target_id: int, reach: float = 130.0, timeout: float = 1.5) -> dict[str, Any]:
        """Delegate character pathfinding directly to Hades II's native C++ Unit::Move(DestinationId)."""
        cmd = f"nav target {int(target_id)} {max(16, int(round(float(reach))))}"
        return self._send_file_rpc("guestui-cmd.txt", "guestui-reply.txt", cmd, timeout=timeout)

    def nav_point(self, x: float, y: float, reach: float = 130.0, timeout: float = 1.5) -> dict[str, Any]:
        """Delegate character pathfinding to (x, y) directly to Hades II's native C++ Unit::Move."""
        cmd = f"nav point {float(x):.1f} {float(y):.1f} {max(16, int(round(float(reach))))}"
        return self._send_file_rpc("guestui-cmd.txt", "guestui-reply.txt", cmd, timeout=timeout)

    def nav_stop(self, timeout: float = 1.0) -> dict[str, Any]:
        """Cancel active engine navigation goal and halt scripted locomotion."""
        return self._send_file_rpc("guestui-cmd.txt", "guestui-reply.txt", "nav stop", timeout=timeout)

    def navigate_to(
        self,
        *,
        target_id: int | None = None,
        name: str | None = None,
        kind: str | None = None,
        alert_only: bool = False,
        x: float | None = None,
        y: float | None = None,
        reach: float = 145.0,
        timeout: float = 16.0,
        step_sec: float = 0.14,
    ) -> dict[str, Any]:
        """Pure-player navigation delegated to Hades II's native C++ Unit::Move pathfinder via guestui-cmd.txt."""
        base_timeout = max(0.5, float(timeout))
        deadline = time.monotonic() + base_timeout
        max_deadline = deadline + 12.0
        steps = 0
        resolved_item: dict[str, Any] | None = None

        def _match_target(view: dict[str, Any]) -> tuple[float | None, float | None, dict[str, Any] | None]:
            if x is not None and y is not None and target_id is None and not name and not kind and not alert_only:
                return float(x), float(y), None
            candidates = extract_unified_interactables(view)
            for it in candidates:
                if not isinstance(it, dict):
                    continue
                if target_id is not None and it.get("id") != target_id:
                    continue
                if kind and str(it.get("kind") or "").lower() != kind.strip().lower():
                    continue
                if alert_only and not it.get("hasAlert"):
                    continue
                if name:
                    needle = name.strip().lower()
                    hay = " ".join(
                        str(it.get(k) or "") for k in ("type", "displayName", "useText", "func", "key")
                    ).lower()
                    if needle not in hay:
                        continue
                tx_i = it.get("useX") if isinstance(it.get("useX"), (int, float)) else it.get("x")
                ty_i = it.get("useY") if isinstance(it.get("useY"), (int, float)) else it.get("y")
                if isinstance(tx_i, (int, float)) and isinstance(ty_i, (int, float)):
                    return float(tx_i), float(ty_i), it
            if x is not None and y is not None:
                return float(x), float(y), None
            return None, None, None

        def _compute_reach(item: dict[str, Any] | None) -> tuple[float, float | None]:
            eff = float(reach)
            idist = (
                float(item["interactDistance"])
                if (item is not None and isinstance(item.get("interactDistance"), (int, float)))
                else None
            )
            if idist is not None:
                if str(item.get("kind") or "") in ("facility", "shop", "reward"):
                    eff = max(eff, idist * 0.90)
                else:
                    eff = min(max(eff, 110.0), idist * 0.88)
            return eff, idist

        def _target_summary() -> dict[str, Any] | None:
            if not isinstance(resolved_item, dict):
                return None
            return {
                "id": resolved_item.get("id"),
                "kind": resolved_item.get("kind"),
                "type": resolved_item.get("type"),
                "displayName": resolved_item.get("displayName"),
            }

        last_dist: float | None = None
        prev_dist: float | None = None
        near_target_stalls = 0
        engine_nav_issued = False
        engine_nav_supported = True
        nav_fallback: LocalNavigator | None = self._nav_fallback

        while time.monotonic() < deadline:
            try:
                view = self.observe(capture=False)
            except FileNotFoundError:
                if steps == 0:
                    raise
                time.sleep(0.03)
                continue
            hero = view.get("hero") if isinstance(view.get("hero"), dict) else {}
            hx, hy = hero.get("x"), hero.get("y")
            if not isinstance(hx, (int, float)) or not isinstance(hy, (int, float)):
                time.sleep(0.10)
                continue
            ic = view.get("inputControl") if isinstance(view.get("inputControl"), dict) else {}
            if ic.get("moveAllowed") is False or hero.get("inputAllowed") is False or hero.get("blocked"):
                if nav_fallback is not None:
                    nav_fallback.win_start_t = None
                    nav_fallback.cmd_samples = 0
                time.sleep(0.12)
                deadline = min(max_deadline, deadline + 0.12)
                continue
            tx, ty, item = _match_target(view)
            if item is not None:
                resolved_item = item
            if tx is None or ty is None:
                if engine_nav_issued:
                    try:
                        self.nav_stop(timeout=0.6)
                    except TimeoutError:
                        pass
                self.stop()
                return {"ok": False, "reason": "target_not_found", "steps": steps}
            eff_reach, idist = _compute_reach(item)
            dist = math.hypot(tx - float(hx), ty - float(hy))
            last_dist = round(dist, 1)
            max_contact = (idist if idist is not None else eff_reach) + 32.0
            if dist <= max_contact:
                if prev_dist is not None and abs(prev_dist - dist) < 4.5:
                    near_target_stalls += 1
                else:
                    near_target_stalls = 0
            else:
                near_target_stalls = 0
            prev_dist = dist
            engine_settled = (
                engine_nav_issued
                and steps >= 2
                and hero.get("navMoving") is False
                and dist <= (max_contact + 10.0)
            )
            if dist <= eff_reach or engine_settled or near_target_stalls >= 3:
                if engine_nav_issued:
                    try:
                        self.nav_stop(timeout=0.6)
                    except TimeoutError:
                        pass
                self.stop()
                return {
                    "ok": True,
                    "arrived": True,
                    "mode": "engine_nav" if engine_nav_issued else "already_there",
                    "dist": last_dist,
                    "steps": steps,
                    "heroX": hero.get("x"),
                    "heroY": hero.get("y"),
                    "targetX": round(tx, 1),
                    "targetY": round(ty, 1),
                    "target": _target_summary(),
                }

            if engine_nav_supported:
                if not engine_nav_issued or (steps >= 3 and hero.get("navMoving") is False):
                    use_direct_id = (
                        isinstance(item, dict)
                        and isinstance(item.get("id"), int)
                        and int(item["id"]) > 0
                        and abs(float(item.get("useX") if isinstance(item.get("useX"), (int, float)) else tx) - float(item.get("x") if isinstance(item.get("x"), (int, float)) else tx)) < 1.0
                        and abs(float(item.get("useY") if isinstance(item.get("useY"), (int, float)) else ty) - float(item.get("y") if isinstance(item.get("y"), (int, float)) else ty)) < 1.0
                    )
                    try:
                        rpc = (
                            self.nav_target(int(item["id"]), eff_reach, timeout=0.8)
                            if use_direct_id and item is not None
                            else self.nav_point(tx, ty, eff_reach, timeout=0.8)
                        )
                        if rpc.get("ok"):
                            engine_nav_issued = True
                        else:
                            engine_nav_supported = False
                    except TimeoutError:
                        engine_nav_supported = False

                if engine_nav_supported and engine_nav_issued:
                    steps += 1
                    time.sleep(min(0.12, max(0.06, step_sec)))
                    continue

            # Offline mock fallback only when guestui-reply.txt responder is absent
            if nav_fallback is None:
                nav_fallback = LocalNavigator()
                self._nav_fallback = nav_fallback
            now = time.monotonic()
            room = view.get("room") if isinstance(view.get("room"), dict) else {}
            rname = str(room.get("name") or "")
            if rname:
                nav_fallback.sync_room(rname)
                nav_fallback.load_static_grid(room.get("navGridPath"), rname, cache_dir=self.profile_dir)
            zones: list[tuple[float, float, float, str]] = []
            for d in view.get("doors") or []:
                if not isinstance(d, dict):
                    continue
                if resolved_item is not None and d.get("id") == resolved_item.get("id"):
                    continue
                dx_d = d.get("useX") if isinstance(d.get("useX"), (int, float)) else d.get("x")
                dy_d = d.get("useY") if isinstance(d.get("useY"), (int, float)) else d.get("y")
                if isinstance(dx_d, (int, float)) and isinstance(dy_d, (int, float)):
                    zones.append((float(dx_d), float(dy_d), 195.0, str(d.get("type") or "door")))
            nav_fallback.set_forbidden_zones(zones)
            nav_fallback.ingest_radar(float(hx), float(hy), view.get("nearbyClearance"), now)
            mx, my, _, _ = nav_fallback.steer(
                float(hx),
                float(hy),
                tx - float(hx),
                ty - float(hy),
                now,
                target_x=tx,
                target_y=ty,
            )
            dur = min(step_sec, max(0.08, dist / 620.0))
            approach_mag = max(0.30, min(1.0, (dist - 65.0) / 180.0))
            nx_m, ny_m = normalize_vec(mx, my)
            self.send_intent(nx_m * approach_mag, ny_m * approach_mag, seconds=dur + 0.25)
            steps += 1
            time.sleep(dur)

        if engine_nav_issued:
            try:
                self.nav_stop(timeout=0.6)
            except TimeoutError:
                pass
        self.stop()
        return {
            "ok": False,
            "arrived": False,
            "reason": "timeout",
            "dist": last_dist,
            "steps": steps,
            "target": _target_summary(),
        }

    # ---------------------------------------------- local overhead thought --

    def set_thought(
        self,
        text: str,
        stance: str = "balanced",
        ttl: float = 20.0,
        persona_tag: str | None = None,
    ) -> dict[str, Any]:
        cid = self._next_id()
        return write_thought_file(
            self.profile_dir,
            text=text,
            stance=stance,
            ttl=ttl,
            thought_id=cid,
            persona_tag=persona_tag,
        )

    def clear_thought(self) -> dict[str, Any]:
        cid = self._next_id()
        return write_thought_file(self.profile_dir, text="", stance="clear", ttl=0.0, thought_id=cid)

    def inspect_self(self) -> dict[str, Any]:
        """D107 read-only self-inspection tool returning own HP/Mana/LastStands/Weapon/Traits/Wallet/Clearance."""
        return inspect_self(self.observe(capture=False))

    def inspect_ally_state(
        self,
        seat: int | None = None,
        name: str | None = None,
        cfg: AgentRuntimeConfig | PerceptionConfig | None = None,
    ) -> dict[str, Any]:
        """Read-only inspection of teammate visible states."""
        return tool_inspect_ally_state(self.observe(capture=False), seat=seat, name=name, cfg=cfg)

    def inspect_interactables(
        self,
        kind: str | None = None,
        alert_only: bool = False,
        near_seat: int | None = None,
        limit: int | None = None,
        cfg: AgentRuntimeConfig | PerceptionConfig | None = None,
    ) -> dict[str, Any]:
        """Read-only unified query of all room interactables."""
        return tool_inspect_interactables(
            self.observe(capture=False),
            kind=kind,
            alert_only=alert_only,
            near_seat=near_seat,
            limit=limit,
            cfg=cfg,
        )


def _reject_cheat_if_any(argv: list[str]) -> None:
    for token in argv:
        low = token.strip().lower()
        if low in FORBIDDEN_CHEAT_VERBS:
            raise SystemExit(
                f"REFUSED: '{token}' is a cheat/authority primitive forbidden in pure-player CLI (D094)."
            )


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="player",
        description="H2T D094 Pure-Player Perspective CLI (strictly zero cheat primitives).",
    )
    parser.add_argument("--seat", type=int, default=1, choices=range(0, 17), metavar="SEAT",
                        help="Guest seat number (0=auto with --profile-dir, or 1..16)")
    parser.add_argument("--trio-root", default=None, help="Override trio root directory")
    parser.add_argument("--profile-dir", default=None, help="Override guest Hades2Together directory")
    parser.add_argument("--state-dir", default=None, help="Override blackboard state directory")

    sub = parser.add_subparsers(dest="cmd", required=True)

    p_obs = sub.add_parser("observe", help="Read pure-player view from this guest seat")
    p_obs.add_argument("--capture", action="store_true", help="Also capture this guest's own window PNG")
    p_obs.add_argument("--out", default=None, help="Optional screenshot PNG path")
    p_obs.add_argument("--format", choices=("json", "text"), default="json")

    p_brief = sub.add_parser("briefing", help="Read compact 4-line situational briefing (time, teammate proximity/activity, unread chat, alerts)")
    p_brief.add_argument("--format", choices=("text", "json"), default="text")
    p_brief.add_argument("--peek", action="store_true", help="Do not advance unread chat cursor")

    sub.add_parser("inspect-self", help="Read-only self-inspection (HP/Mana/LastStands/Weapon/Traits/Wallet/Clearance)")

    p_ally = sub.add_parser("ally-state", help="Inspect full player-visible state of teammates")
    p_ally.add_argument("--ally-seat", "--target-seat", dest="ally_seat", type=int, default=None, help="Filter by teammate seat")
    p_ally.add_argument("--name", default=None, help="Filter by teammate name substring")
    p_ally.add_argument("--format", choices=("json", "text"), default="json")

    p_int = sub.add_parser("interactables", help="Query unified room interactables (doors/npcs/weapons/rewards/facilities)")
    p_int.add_argument("--kind", default=None, help="Filter by kind (door|npc|weapon|reward|facility|shop)")
    p_int.add_argument("--alert-only", action="store_true", help="Only return interactables with exclamation alert")
    p_int.add_argument("--near-seat", type=int, default=None, help="Only return interactables near a specific seat")
    p_int.add_argument("--limit", type=int, default=None, help="Max items to return")
    p_int.add_argument("--format", choices=("json", "text"), default="json")

    p_shot = sub.add_parser("screenshot", help="Capture ONLY this guest seat's own game window PNG")
    p_shot.add_argument("--out", default=None)
    p_shot.add_argument("--max-width", type=int, default=640)

    p_move = sub.add_parser("move", help="Send pure-player stick movement (optionally with Rush dash)")
    p_move.add_argument("--dx", type=float, required=True)
    p_move.add_argument("--dy", type=float, required=True)
    p_move.add_argument("--seconds", type=float, default=0.35)
    p_move.add_argument("--aim", type=float, default=None)
    p_move.add_argument("--dash", action="store_true")

    p_atk = sub.add_parser("attack", help="Send pure-player semantic combat intent")
    p_atk.add_argument("--kind", default="primary", choices=sorted(set(INTENT_TOKENS.keys())))
    p_atk.add_argument("--dx", type=float, default=0.0)
    p_atk.add_argument("--dy", type=float, default=0.0)
    p_atk.add_argument("--aim", type=float, default=None)
    p_atk.add_argument("--seconds", type=float, default=0.22)

    p_use = sub.add_parser("use", help="Press stock Use/Interact button")
    p_use.add_argument("--seconds", type=float, default=0.25)

    sub.add_parser("stop", help="Release all movement and combat inputs")

    p_boon = sub.add_parser("boon", help="Choose a boon option via guest UI")
    p_boon.add_argument("action", choices=("choose",))
    p_boon.add_argument("choice", help="1-based option index or boon trait name")
    p_boon.add_argument("--opportunity", default=None)

    p_door = sub.add_parser("door", help="Vote on exit door via guest exit-vote channel")
    p_door.add_argument("op", choices=("start", "confirm", "cancel"))
    p_door.add_argument("door_id", nargs="?", type=int, default=None)

    p_talk = sub.add_parser("talk", help="Advance, choose, vote, or complete full NPC dialogue in-process")
    p_talk.add_argument("op", nargs="?", default="advance", choices=("advance", "vote", "choose", "complete"))
    p_talk.add_argument("choice", nargs="?", type=int, default=None)
    p_talk.add_argument("--complete", action="store_true", help="Advance entire NPC dialogue to completion in one resident call")
    p_talk.add_argument("--id", dest="target_id", type=int, default=None, help="Optional NPC ObjectId to walk to first")
    p_talk.add_argument("--name", default=None, help="Optional NPC name/type to walk to first")
    p_talk.add_argument("--reach", type=float, default=145.0)
    p_talk.add_argument("--dwell", type=float, default=0.75, help="Subtitle dwell seconds per line")
    p_talk.add_argument("--default-choice", type=int, default=1)

    p_cut = sub.add_parser("cutscene", help="Skip active cutscene via guest UI")
    p_cut.add_argument("action", choices=("skip",))

    p_ui = sub.add_parser("ui", help="Inspect open UI pages (QuestLog, Dialog, etc.) or interact with page elements")
    p_ui.add_argument("action", choices=("inspect", "select", "click", "scroll", "close", "batch"))
    p_ui.add_argument("target", nargs="?", default=None, help="Target item index/id/key/name, scroll dir, or batch spec")
    p_ui.add_argument("--screen", default=None, help="Optional screen name (e.g. QuestLog, Dialog)")
    p_ui.add_argument("--dwell", type=float, default=0.55, help="Dwell seconds between batch UI actions")
    p_ui.add_argument("--format", choices=("json", "text"), default="json")

    p_inter = sub.add_parser("interact", help="Walk to target (optional), press Use, event-wait for UI open, and inspect")
    p_inter.add_argument("--id", dest="target_id", type=int, default=None)
    p_inter.add_argument("--name", default=None)
    p_inter.add_argument("--kind", default=None)
    p_inter.add_argument("--reach", type=float, default=155.0)
    p_inter.add_argument("--timeout", type=float, default=20.0)
    p_inter.add_argument("--wait-ui", type=float, default=2.0)
    p_inter.add_argument("--format", choices=("json", "text"), default="text")

    p_party = sub.add_parser("party", help="In-game partyVoice subtitle send or inbox read via resident daemon")
    p_party.add_argument("action", choices=("say", "inbox"))
    p_party.add_argument("text", nargs="?", default=None)
    p_party.add_argument("--sender-name", default=None)
    p_party.add_argument("--voice-id", default=None)
    p_party.add_argument("--limit", type=int, default=20)
    p_party.add_argument("--only-new", action="store_true")
    p_party.add_argument("--format", choices=("json", "text"), default="text")

    p_daemon = sub.add_parser("daemon", help="Manage resident pure-player IPC daemon for this seat")
    p_daemon.add_argument("action", choices=("start", "status", "stop"))
    p_daemon.add_argument("--sender-name", default=None)
    p_daemon.add_argument("--voice-id", default=None)
    p_daemon.add_argument("--idle-timeout", type=float, default=1800.0)

    p_nav = sub.add_parser("navigate", help="Pure-player local A* walk to an interactable (NPC/facility/door) or (x,y)")
    p_nav.add_argument("--id", dest="target_id", type=int, default=None, help="Target interactable ObjectId")
    p_nav.add_argument("--name", default=None, help="Substring match on type/displayName/func (e.g. HouseQuestLog, NPC_Dora)")
    p_nav.add_argument("--kind", default=None, help="Filter by kind (npc|facility|door|reward|weapon|shop)")
    p_nav.add_argument("--alert-only", action="store_true", help="Only match interactables with exclamation alert")
    p_nav.add_argument("--x", type=float, default=None, help="Explicit target X")
    p_nav.add_argument("--y", type=float, default=None, help="Explicit target Y")
    p_nav.add_argument("--reach", type=float, default=145.0, help="Stop distance in px (default 145)")
    p_nav.add_argument("--timeout", type=float, default=16.0, help="Max navigation duration in seconds")

    p_th = sub.add_parser("thought", help="Update pure-local overhead thought & stance display on ownHero")
    p_th.add_argument("action", choices=("set", "clear"))
    p_th.add_argument("--text", default="")
    p_th.add_argument("--stance", default="balanced")
    p_th.add_argument("--ttl", type=float, default=20.0)

    p_plan = sub.add_parser("plan", help="Read or patch shared blackboard strategic plan")
    p_plan.add_argument("action", choices=("read", "write"))
    p_plan.add_argument("--json", dest="patch_json", default=None)
    p_plan.add_argument("--stance", default=None)
    p_plan.add_argument("--thought", default=None)
    p_plan.add_argument("--sync-overhead", action="store_true")

    p_ev = sub.add_parser("event", help="Push or read shared blackboard events")
    p_ev.add_argument("action", choices=("push", "read"))
    p_ev.add_argument("--kind", default="note")
    p_ev.add_argument("--summary", default="")
    p_ev.add_argument("--priority", default="normal")
    p_ev.add_argument("--consumer", default=None)
    p_ev.add_argument("--advance", action="store_true")

    p_voice = sub.add_parser("voice", help="Read high-dBFS voice segments from blackboard")
    p_voice.add_argument("--consumer", default="fast")
    p_voice.add_argument("--advance", action="store_true")

    return parser


def _parse_ui_batch_spec(spec: str) -> list[dict[str, Any]]:
    raw = (spec or "").strip()
    if not raw:
        return []
    if raw.startswith("["):
        parsed = json.loads(raw)
        if not isinstance(parsed, list):
            raise ValueError("ui batch JSON must be a list of operation objects")
        return [x for x in parsed if isinstance(x, dict)]
    ops: list[dict[str, Any]] = []
    for part in raw.split(";"):
        part = part.strip()
        if not part:
            continue
        if ":" in part:
            act, tgt = part.split(":", 1)
            ops.append({"action": act.strip(), "target": tgt.strip()})
        else:
            ops.append({"action": part.strip()})
    return ops


def _get_or_wrap_daemon(client: PlayerSeatClient, daemon: Any = None) -> Any:
    if daemon is not None and getattr(daemon, "profile_dir", None) == client.profile_dir.resolve():
        return daemon
    import player_daemon as pd

    inst = pd.PlayerSeatDaemon(profile_dir=client.profile_dir, seat=client.seat)
    inst.client = client
    return inst


def dispatch_parsed_args(client: PlayerSeatClient, args: argparse.Namespace, *, daemon: Any = None) -> int:
    if args.cmd == "daemon":
        import player_daemon as pd

        if args.action == "start":
            res = pd.spawn_background_daemon(
                client.profile_dir,
                seat=client.seat,
                sender_name=args.sender_name,
                voice_id=args.voice_id,
                idle_timeout=args.idle_timeout,
            )
            print(json.dumps(res, ensure_ascii=False))
            return 0 if res.get("ok") else 1
        if args.action == "status":
            res = pd.daemon_status(client.profile_dir)
            print(json.dumps(res, ensure_ascii=False))
            return 0
        if args.action == "stop":
            res = pd.stop_daemon(client.profile_dir)
            print(json.dumps(res, ensure_ascii=False))
            return 0
        return 1
    if args.cmd == "briefing":
        dm = _get_or_wrap_daemon(client, daemon)
        print(dm.tool_briefing(fmt=args.format, advance_unread=not bool(args.peek)))
        return 0
    if args.cmd == "observe":
        view = client.observe(
            capture=args.capture,
            screenshot_path=Path(args.out) if args.out else None,
        )
        if args.format == "text":
            print(format_observe_text(view))
        else:
            print(json.dumps(view, ensure_ascii=False, indent=2))
        return 0
    if args.cmd == "inspect-self":
        print(json.dumps(client.inspect_self(), ensure_ascii=False, indent=2))
        return 0
    if args.cmd == "ally-state":
        res = client.inspect_ally_state(seat=args.ally_seat, name=args.name)
        if args.format == "text":
            print(format_ally_state_text(res))
        else:
            print(json.dumps(res, ensure_ascii=False, indent=2))
        return 0
    if args.cmd == "interactables":
        res = client.inspect_interactables(
            kind=args.kind,
            alert_only=bool(args.alert_only),
            near_seat=args.near_seat,
            limit=args.limit,
        )
        if args.format == "text":
            print(format_interactables_text(res))
        else:
            print(json.dumps(res, ensure_ascii=False, indent=2))
        return 0
    if args.cmd == "screenshot":
        res = client.capture_screenshot(
            out_path=Path(args.out) if args.out else None,
            max_width=args.max_width,
        )
        print(json.dumps(res, ensure_ascii=False))
        return 0 if res.get("ok") else 1
    if args.cmd == "move":
        res = client.move(args.dx, args.dy, seconds=args.seconds, aim_deg=args.aim, dash=args.dash)
        print(json.dumps(res, ensure_ascii=False))
        return 0
    if args.cmd == "attack":
        res = client.attack(args.kind, dx=args.dx, dy=args.dy, aim_deg=args.aim, seconds=args.seconds)
        print(json.dumps(res, ensure_ascii=False))
        return 0
    if args.cmd == "use":
        res = client.use(seconds=args.seconds)
        print(json.dumps(res, ensure_ascii=False))
        return 0
    if args.cmd == "stop":
        print(json.dumps(client.stop(), ensure_ascii=False))
        return 0
    if args.cmd == "boon":
        res = client.boon_choose(args.choice, opportunity=args.opportunity)
        print(json.dumps(res, ensure_ascii=False))
        return 0 if res.get("ok") else 1
    if args.cmd == "door":
        res = client.door_vote(args.op, door_id=args.door_id)
        print(json.dumps(res, ensure_ascii=False))
        return 0 if res.get("ok") else 1
    if args.cmd == "talk":
        if args.complete or args.op == "complete":
            dm = _get_or_wrap_daemon(client, daemon)
            res = dm.tool_talk_npc(
                target_id=args.target_id,
                name=args.name,
                reach=args.reach,
                line_dwell_sec=args.dwell,
                default_choice=args.default_choice,
            )
            print(json.dumps(res, ensure_ascii=False, indent=2))
            return 0 if res.get("ok") else 1
        res = client.talk(args.op, k=args.choice)
        print(json.dumps(res, ensure_ascii=False))
        return 0 if res.get("ok") else 1
    if args.cmd == "cutscene":
        res = client.cutscene_skip()
        print(json.dumps(res, ensure_ascii=False))
        return 0 if res.get("ok") else 1
    if args.cmd == "interact":
        dm = _get_or_wrap_daemon(client, daemon)
        res = dm.tool_interact(
            target_id=args.target_id,
            name=args.name,
            kind=args.kind,
            reach=args.reach,
            timeout=args.timeout,
            wait_ui_sec=args.wait_ui,
            fmt=args.format,
        )
        print(json.dumps(res, ensure_ascii=False, indent=2))
        return 0 if res.get("ok") else 1
    if args.cmd == "party":
        dm = _get_or_wrap_daemon(client, daemon)
        if args.action == "say":
            if not args.text:
                raise SystemExit("party say requires text")
            res = dm.tool_party_say(
                text=args.text,
                sender_name=args.sender_name,
                voice_id=args.voice_id,
            )
            print(json.dumps(res, ensure_ascii=False))
            return 0 if res.get("ok") else 1
        res = dm.tool_party_inbox(limit=args.limit, only_new=bool(args.only_new))
        if args.format == "text":
            print(res.get("formatted") or "")
        else:
            print(json.dumps(res, ensure_ascii=False, indent=2))
        return 0
    if args.cmd == "ui":
        if args.action == "inspect":
            ui_state = client.inspect_ui()
            if args.format == "text":
                print(format_ui_text(ui_state))
            else:
                print(json.dumps(ui_state, ensure_ascii=False, indent=2))
            return 0
        if args.action == "batch":
            if not args.target:
                raise SystemExit("ui batch requires a batch spec (JSON array or 'select:#1;click:Name;close')")
            dm = _get_or_wrap_daemon(client, daemon)
            ops = _parse_ui_batch_spec(args.target)
            res = dm.tool_ui_batch(
                ops=ops,
                screen=args.screen,
                dwell_sec=args.dwell,
                inspect_after=True,
                fmt=args.format,
            )
            print(json.dumps(res, ensure_ascii=False, indent=2))
            return 0 if res.get("ok") else 1
        if args.action == "close":
            res = client.close_screen(screen_name=args.screen or args.target)
            print(json.dumps(res, ensure_ascii=False))
            return 0 if res.get("ok") else 1
        if not args.target:
            raise SystemExit(f"ui {args.action} requires a target argument")
        if args.action == "select":
            res = client.screen_select(args.target, screen_name=args.screen)
        elif args.action == "click":
            res = client.screen_click(args.target, screen_name=args.screen)
        elif args.action == "scroll":
            res = client.screen_scroll(args.target, screen_name=args.screen)
        else:
            return 1
        print(json.dumps(res, ensure_ascii=False))
        return 0 if res.get("ok") else 1
    if args.cmd == "navigate":
        res = client.navigate_to(
            target_id=args.target_id,
            name=args.name,
            kind=args.kind,
            alert_only=bool(args.alert_only),
            x=args.x,
            y=args.y,
            reach=args.reach,
            timeout=args.timeout,
        )
        print(json.dumps(res, ensure_ascii=False, indent=2))
        return 0 if res.get("ok") else 1
    if args.cmd == "thought":
        if args.action == "clear":
            res = client.clear_thought()
        else:
            res = client.set_thought(args.text, stance=args.stance, ttl=args.ttl)
        print(json.dumps(res, ensure_ascii=False))
        return 0
    if args.cmd == "plan":
        if args.action == "read":
            print(json.dumps(client.blackboard.read_plan(), ensure_ascii=False, indent=2))
            return 0
        patch: dict[str, Any] = json.loads(args.patch_json) if args.patch_json else {}
        if args.stance:
            patch.setdefault("combatTactic", {})["stance"] = normalize_stance(args.stance)
            patch["thoughtStance"] = normalize_stance(args.stance)
        if args.thought:
            patch["thought"] = args.thought
        updated = client.blackboard.write_plan(patch, source="cli")
        if args.sync_overhead and updated.get("thought"):
            st = updated.get("thoughtStance") or (updated.get("combatTactic") or {}).get("stance", "balanced")
            client.set_thought(updated["thought"], stance=st, ttl=float(updated.get("thoughtTtl") or 20.0))
        print(json.dumps(updated, ensure_ascii=False, indent=2))
        return 0
    if args.cmd == "event":
        if args.action == "push":
            ev = client.blackboard.push_event(args.kind, args.summary, priority=args.priority)
            print(json.dumps(ev, ensure_ascii=False))
            return 0
        rows = client.blackboard.read_events(consumer=args.consumer, advance=args.advance)
        print(json.dumps(rows, ensure_ascii=False, indent=2))
        return 0
    if args.cmd == "voice":
        rows = client.blackboard.read_voice_segments(consumer=args.consumer, advance=args.advance)
        print(json.dumps(rows, ensure_ascii=False, indent=2))
        return 0
    return 1


def main(argv: list[str] | None = None) -> int:
    raw_argv = list(sys.argv[1:] if argv is None else argv)
    _reject_cheat_if_any(raw_argv)
    from ipc_wire import try_forward_cli_argv

    forwarded = try_forward_cli_argv(raw_argv)
    if forwarded is not None:
        return forwarded
    parser = build_parser()
    args = parser.parse_args(raw_argv)

    client = PlayerSeatClient(
        seat=args.seat,
        trio_root=args.trio_root,
        profile_dir=args.profile_dir,
        state_dir=args.state_dir,
    )
    return dispatch_parsed_args(client, args)


if __name__ == "__main__":
    raise SystemExit(main())
