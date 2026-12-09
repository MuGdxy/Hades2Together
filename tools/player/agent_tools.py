"""First-class pure-player Agent Tools for H2T AgentPlayer.

Provides structured read-only inspection and bounded control tools usable both
from `tools/player/cli.py` subcommands and from `DualBrainRunner` SlowBrain
`toolCalls` / `hubIntent` / `visionControl` execution:
  - inspect_ally_state
  - inspect_interactables
  - set_vision_cadence
  - capture_now
  - set_hub_intent
"""

from __future__ import annotations

import math
import time
from typing import Any

from agent_config import AgentRuntimeConfig, PerceptionConfig

VALID_HUB_INTENT_MODES: tuple[str, ...] = (
    "stay",
    "follow_ally",
    "goto_target",
    "interact",
    "explore",
    "attack_target",
)

_HUB_INTENT_MODE_ALIASES: dict[str, str] = {
    "attack": "attack_target",
    "practice": "attack_target",
    "hit": "attack_target",
    "stop": "stay",
    "wait": "stay",
    "hold": "stay",
}

_ALERT_STATUS_TOKENS: frozenset[str] = frozenset({
    "!",
    "alert",
    "exclamation",
    "important",
    "quest",
    "new",
})


def _resolve_perception_cfg(cfg: AgentRuntimeConfig | PerceptionConfig | None) -> PerceptionConfig:
    if isinstance(cfg, AgentRuntimeConfig):
        return cfg.perception
    if isinstance(cfg, PerceptionConfig):
        return cfg
    return PerceptionConfig()


def _is_item_alert(item: dict[str, Any]) -> bool:
    if "hasAlert" in item and item["hasAlert"] is not None:
        return bool(item["hasAlert"])
    status_icon = str(item.get("statusIcon") or "").strip().lower()
    if not status_icon or status_icon in ("none", "false", "0"):
        return False
    return status_icon in _ALERT_STATUS_TOKENS or "!" in status_icon or "exclam" in status_icon


def _item_coords(item: dict[str, Any]) -> tuple[float | None, float | None]:
    ux = item.get("useX") if isinstance(item.get("useX"), (int, float)) else item.get("x")
    uy = item.get("useY") if isinstance(item.get("useY"), (int, float)) else item.get("y")
    if isinstance(ux, (int, float)) and isinstance(uy, (int, float)):
        return float(ux), float(uy)
    return None, None


def extract_unified_interactables(view: dict[str, Any]) -> list[dict[str, Any]]:
    """Return a deduplicated unified list of room interactables from modern or legacy views."""
    out: list[dict[str, Any]] = []
    seen: set[tuple[str, str, str]] = set()

    def _add(item: dict[str, Any], default_kind: str | None = None) -> None:
        if not isinstance(item, dict):
            return
        row = dict(item)
        kind = str(row.get("kind") or default_kind or "").strip().lower()
        if kind:
            row["kind"] = kind
        iid = "" if row.get("id") is None else str(row.get("id"))
        ikey = "" if row.get("key") is None else str(row.get("key"))
        itype = str(row.get("type") or "")
        dedup_key = (kind, iid or ikey or itype, ikey or iid or itype)
        if dedup_key in seen:
            return
        seen.add(dedup_key)
        out.append(row)

    all_inter = view.get("allInteractables")
    if isinstance(all_inter, list):
        for item in all_inter:
            _add(item)

    raw_inter = view.get("interactables")
    if isinstance(raw_inter, list):
        for item in raw_inter:
            _add(item)

    for default_kind, field_name in (
        ("door", "doors"),
        ("npc", "npcs"),
        ("reward", "rewards"),
        ("shop", "shopItems"),
    ):
        for item in view.get(field_name) or []:
            _add(item, default_kind=default_kind)

    if isinstance(raw_inter, dict):
        for tier_name in ("inReach", "near", "visible"):
            for item in raw_inter.get(tier_name) or []:
                _add(item)

    return out


def _derive_near_interactable(
    ax: float,
    ay: float,
    items: list[dict[str, Any]],
    max_dist_px: float,
) -> dict[str, Any] | None:
    best_item: dict[str, Any] | None = None
    best_dist = float(max_dist_px) + 1e-6
    for item in items:
        if item.get("interactable") is False:
            continue
        ix, iy = _item_coords(item)
        if ix is None or iy is None:
            continue
        dist = math.hypot(ix - ax, iy - ay)
        if dist <= best_dist:
            best_dist = dist
            best_item = item
    if best_item is None:
        return None
    return {
        "id": best_item.get("id"),
        "kind": best_item.get("kind"),
        "type": best_item.get("type"),
        "displayName": best_item.get("displayName"),
        "useText": best_item.get("useText"),
        "statusIcon": best_item.get("statusIcon"),
        "hasAlert": _is_item_alert(best_item),
        "dist": round(best_dist, 1),
    }


def inspect_ally_state(
    view: dict[str, Any],
    seat: int | None = None,
    name: str | None = None,
    cfg: AgentRuntimeConfig | PerceptionConfig | None = None,
) -> dict[str, Any]:
    """Return full player-visible state for all allies (or filtered by seat/name)."""
    pcfg = _resolve_perception_cfg(cfg)
    raw_view = view if isinstance(view, dict) else {}
    own_seat = raw_view.get("seat")
    hero = raw_view.get("hero") if isinstance(raw_view.get("hero"), dict) else {}
    if own_seat is None:
        own_seat = hero.get("seat")

    candidates: list[dict[str, Any]] = []
    raw_allies = raw_view.get("allies")
    if isinstance(raw_allies, list) and raw_allies:
        candidates = [a for a in raw_allies if isinstance(a, dict)]
    elif isinstance(raw_view.get("ally"), dict):
        candidates = [raw_view["ally"]]

    unified_items = extract_unified_interactables(raw_view)
    hx = float(hero["x"]) if isinstance(hero.get("x"), (int, float)) else None
    hy = float(hero["y"]) if isinstance(hero.get("y"), (int, float)) else None

    seat_filter = int(seat) if seat is not None else None
    name_filter = str(name or "").strip().lower()

    out_allies: list[dict[str, Any]] = []
    for entry in candidates:
        eseat = entry.get("seat")
        if own_seat is not None and eseat is not None and str(eseat) == str(own_seat):
            continue
        if seat_filter is not None and (eseat is None or int(eseat) != seat_filter):
            continue
        ename = str(
            entry.get("name")
            or entry.get("senderName")
            or entry.get("persona")
            or (f"Seat{eseat}" if eseat is not None else "")
        ).strip()
        if name_filter:
            haystack = " ".join(
                str(x or "").lower()
                for x in (
                    entry.get("name"),
                    entry.get("senderName"),
                    entry.get("persona"),
                    f"seat{eseat}" if eseat is not None else "",
                )
            )
            if name_filter not in haystack:
                continue

        ax = float(entry["x"]) if isinstance(entry.get("x"), (int, float)) else None
        ay = float(entry["y"]) if isinstance(entry.get("y"), (int, float)) else None
        dx = entry.get("dx")
        dy = entry.get("dy")
        dist = entry.get("dist")
        if (dx is None or dy is None or dist is None) and hx is not None and hy is not None and ax is not None and ay is not None:
            dx = round(ax - hx, 1)
            dy = round(ay - hy, 1)
            dist = round(math.hypot(ax - hx, ay - hy), 1)

        speed = entry.get("speed")
        vx = entry.get("vx")
        vy = entry.get("vy")
        if speed is None and isinstance(vx, (int, float)) and isinstance(vy, (int, float)):
            speed = round(math.hypot(float(vx), float(vy)), 1)
        if "moving" in entry and entry["moving"] is not None:
            moving = bool(entry["moving"])
        elif isinstance(speed, (int, float)):
            moving = float(speed) > pcfg.ally_move_speed_eps_px
        else:
            moving = False

        hp = entry.get("hp")
        mhp = entry.get("maxHp")
        hp_pct = entry.get("hpPct")
        if hp_pct is None and isinstance(hp, (int, float)) and isinstance(mhp, (int, float)) and mhp > 0:
            hp_pct = round(float(hp) / float(mhp), 3)

        raw_traits = entry.get("traits") if isinstance(entry.get("traits"), list) else []
        traits_out = [t for t in raw_traits[: pcfg.max_prompt_ally_traits] if isinstance(t, dict)]

        same_map = entry.get("sameMap")
        if same_map is None:
            own_room = str((raw_view.get("room") or {}).get("name") or "")
            ally_map = str(entry.get("hubMap") or entry.get("map") or "")
            same_map = (ally_map == own_room) if (ally_map and own_room) else True

        near_inter = entry.get("nearInteractable")
        if not isinstance(near_inter, dict) and same_map is not False and ax is not None and ay is not None and unified_items:
            near_inter = _derive_near_interactable(ax, ay, unified_items, pcfg.near_interactable_dist_px)

        out_allies.append({
            "seat": eseat,
            "key": entry.get("key"),
            "id": entry.get("id"),
            "name": ename or None,
            "x": entry.get("x"),
            "y": entry.get("y"),
            "dx": dx,
            "dy": dy,
            "dist": dist,
            "facing": entry.get("facing"),
            "moving": moving,
            "speed": speed,
            "moveDir": entry.get("moveDir"),
            "vx": vx,
            "vy": vy,
            "hp": hp,
            "maxHp": mhp,
            "hpPct": hp_pct,
            "mana": entry.get("mana"),
            "maxMana": entry.get("maxMana"),
            "lastStands": entry.get("lastStands"),
            "alive": entry.get("alive", True),
            "busy": bool(entry.get("busy", False)),
            "blocked": entry.get("blocked"),
            "moveBlocked": bool(entry.get("moveBlocked", False)),
            "action": entry.get("action"),
            "weapon": entry.get("weapon"),
            "weaponDisplayName": entry.get("weaponDisplayName"),
            "traits": traits_out,
            "traitCount": len(raw_traits),
            "costume": entry.get("costume"),
            "hubMap": entry.get("hubMap"),
            "sameMap": bool(same_map),
            "nearInteractable": near_inter,
        })

    return {
        "ok": True,
        "room": (raw_view.get("room") or {}).get("name"),
        "count": len(out_allies),
        "allies": out_allies,
    }


def inspect_interactables(
    view: dict[str, Any],
    kind: str | None = None,
    alert_only: bool = False,
    near_seat: int | None = None,
    limit: int | None = None,
    cfg: AgentRuntimeConfig | PerceptionConfig | None = None,
) -> dict[str, Any]:
    """Query unified room interactables with kind, alert_only, near_seat & limit filters."""
    pcfg = _resolve_perception_cfg(cfg)
    raw_view = view if isinstance(view, dict) else {}
    hero = raw_view.get("hero") if isinstance(raw_view.get("hero"), dict) else {}
    own_seat = raw_view.get("seat") if raw_view.get("seat") is not None else hero.get("seat")
    hx = float(hero["x"]) if isinstance(hero.get("x"), (int, float)) else None
    hy = float(hero["y"]) if isinstance(hero.get("y"), (int, float)) else None

    # Build seat -> (x, y) map for distance annotations and near_seat filtering
    seat_coords: dict[int, tuple[float, float]] = {}
    if own_seat is not None and hx is not None and hy is not None:
        try:
            seat_coords[int(own_seat)] = (hx, hy)
        except (TypeError, ValueError):
            pass
    for ally in raw_view.get("allies") or []:
        if not isinstance(ally, dict):
            continue
        if ally.get("sameMap") is False:
            continue
        aseat = ally.get("seat")
        ax, ay = ally.get("x"), ally.get("y")
        if aseat is not None and isinstance(ax, (int, float)) and isinstance(ay, (int, float)):
            try:
                seat_coords[int(aseat)] = (float(ax), float(ay))
            except (TypeError, ValueError):
                pass

    near_anchor: tuple[float, float] | None = None
    if near_seat is not None:
        near_anchor = seat_coords.get(int(near_seat))
        if near_anchor is None:
            return {
                "ok": True,
                "room": (raw_view.get("room") or {}).get("name"),
                "nearSeat": int(near_seat),
                "total": 0,
                "items": [],
            }

    kind_filter = str(kind or "").strip().lower()
    items = extract_unified_interactables(raw_view)
    rows: list[dict[str, Any]] = []
    for item in items:
        ikind = str(item.get("kind") or "").strip().lower()
        if kind_filter and ikind != kind_filter:
            continue
        has_alert = _is_item_alert(item)
        if alert_only and not has_alert:
            continue

        ix, iy = _item_coords(item)
        dist = item.get("dist")
        use_dist = item.get("useDist")
        if dist is None and hx is not None and hy is not None and ix is not None and iy is not None:
            dist = round(math.hypot(ix - hx, iy - hy), 1)
        if use_dist is None:
            use_dist = dist

        ally_dists: dict[str, float] = {}
        if ix is not None and iy is not None:
            for s_num, (sx, sy) in seat_coords.items():
                if own_seat is not None and s_num == int(own_seat):
                    continue
                ally_dists[str(s_num)] = round(math.hypot(ix - sx, iy - sy), 1)

        near_dist: float | None = None
        if near_anchor is not None:
            if ix is None or iy is None:
                continue
            near_dist = round(math.hypot(ix - near_anchor[0], iy - near_anchor[1]), 1)
            if near_dist > pcfg.near_interactable_dist_px:
                continue

        row = {
            "id": item.get("id"),
            "key": item.get("key"),
            "kind": ikind or item.get("kind"),
            "type": item.get("type"),
            "displayName": item.get("displayName"),
            "useText": item.get("useText"),
            "func": item.get("func"),
            "x": item.get("x"),
            "y": item.get("y"),
            "useX": item.get("useX"),
            "useY": item.get("useY"),
            "dx": item.get("useDx", item.get("dx")),
            "dy": item.get("useDy", item.get("dy")),
            "dist": dist,
            "useDist": use_dist,
            "angleDeg": item.get("useAngleDeg", item.get("angleDeg")),
            "interactDistance": item.get("interactDistance"),
            "interactable": item.get("interactable", True),
            "state": item.get("state"),
            "statusIcon": item.get("statusIcon"),
            "hasAlert": has_alert,
            "canTalk": item.get("canTalk"),
            "canGift": item.get("canGift"),
            "trainingTarget": bool(item.get("trainingTarget")),
            "attackable": bool(item.get("attackable") or item.get("trainingTarget")),
            "hp": item.get("hp"),
            "maxHp": item.get("maxHp"),
            "targetMap": item.get("targetMap"),
            "startingBiome": item.get("startingBiome"),
            "rewardType": item.get("rewardType"),
            "cost": item.get("cost"),
            "allyDists": ally_dists,
        }
        if near_dist is not None:
            row["nearSeatDist"] = near_dist
        rows.append(row)

    def _sort_key(r: dict[str, Any]) -> tuple[float, str, str]:
        if near_anchor is not None and isinstance(r.get("nearSeatDist"), (int, float)):
            d_val = float(r["nearSeatDist"])
        elif isinstance(r.get("useDist"), (int, float)):
            d_val = float(r["useDist"])
        elif isinstance(r.get("dist"), (int, float)):
            d_val = float(r["dist"])
        else:
            d_val = 999999.0
        return (d_val, str(r.get("kind") or ""), str(r.get("id") or r.get("key") or ""))

    rows.sort(key=_sort_key)
    total = len(rows)
    if limit is not None and int(limit) > 0:
        rows = rows[: int(limit)]

    out: dict[str, Any] = {
        "ok": True,
        "room": (raw_view.get("room") or {}).get("name"),
        "total": total,
        "items": rows,
    }
    if near_seat is not None:
        out["nearSeat"] = int(near_seat)
    return out


def set_vision_cadence(
    controller: Any,
    capture_interval_sec: float | None = None,
    push_interval_sec: float | None = None,
    capture_now: bool = False,
    reason: str | None = None,
) -> dict[str, Any]:
    """Clamp & update VisionController capture/push intervals or force an immediate capture."""
    if controller is None:
        return {"ok": False, "error": "vision_controller_unavailable"}

    ctrl_payload: dict[str, Any] = {"captureNow": bool(capture_now)}
    if capture_interval_sec is not None:
        ctrl_payload["captureIntervalSec"] = float(capture_interval_sec)
    if push_interval_sec is not None:
        ctrl_payload["pushIntervalSec"] = float(push_interval_sec)
    if reason:
        ctrl_payload["reason"] = str(reason)

    res = controller.apply_vision_control(ctrl_payload)
    captured = None
    if capture_now:
        captured = controller.get_fresh_frame(
            force_capture=True,
            reason=str(reason or "set_vision_cadence"),
        )
    return {
        "ok": bool(res.get("ok", True)),
        "changed": bool(res.get("changed", False)),
        "vision": controller.status_dict(),
        "captured": captured,
    }


def capture_now(controller: Any, reason: str | None = None) -> dict[str, Any]:
    """Immediately capture a fresh frame through VisionController."""
    if controller is None:
        return {"ok": False, "error": "vision_controller_unavailable"}
    frame = controller.get_fresh_frame(force_capture=True, reason=str(reason or "capture_now"))
    return {
        "ok": bool(frame.get("ok")),
        "frame": frame,
        "vision": controller.status_dict(),
    }


def set_hub_intent(
    plan: dict[str, Any] | None,
    mode: str,
    target_id: Any = None,
    target_name: str | None = None,
    direction: str | None = None,
    reason: str | None = None,
    target_seat: int | None = None,
    room: str | None = None,
    attack_kind: str | None = None,
) -> dict[str, Any]:
    """Validate and update `plan['hubIntent']` for Crossroads / non-combat autonomous movement & training attacks."""
    raw_mode = str(mode or "").strip().lower()
    mode_clean = _HUB_INTENT_MODE_ALIASES.get(raw_mode, raw_mode)
    if mode_clean not in VALID_HUB_INTENT_MODES:
        return {
            "ok": False,
            "error": f"invalid_hub_intent_mode:{mode_clean}",
            "validModes": list(VALID_HUB_INTENT_MODES),
        }

    intent: dict[str, Any] = {
        "mode": mode_clean,
        "updatedAt": round(time.time(), 3),
    }
    if target_id is not None and str(target_id).strip() != "":
        intent["targetId"] = target_id
    if target_name is not None and str(target_name).strip():
        intent["targetName"] = str(target_name).strip()
    if direction is not None and str(direction).strip():
        intent["direction"] = str(direction).strip().lower()
    if reason is not None and str(reason).strip():
        intent["reason"] = str(reason).strip()
    if target_seat is not None:
        intent["targetSeat"] = int(target_seat)
    if room is not None and str(room).strip():
        intent["room"] = str(room).strip()
    if attack_kind is not None and str(attack_kind).strip():
        ak = str(attack_kind).strip().lower()
        if ak in ("attack", "primary", "special", "cast", "combo"):
            intent["attackKind"] = ak

    if isinstance(plan, dict):
        plan["hubIntent"] = intent

    return {"ok": True, "hubIntent": intent}


def format_ally_state_text(res: dict[str, Any]) -> str:
    allies = res.get("allies") or []
    if not allies:
        return f"Allies (Room={res.get('room')}): none"
    lines = [f"Allies (Room={res.get('room')}, count={len(allies)}):"]
    for a in allies:
        wname = a.get("weaponDisplayName") or a.get("weapon") or "-"
        move_tag = f"moving({a.get('moveDir') or ''},spd={a.get('speed')})" if a.get("moving") else "idle"
        flags: list[str] = []
        if a.get("busy"):
            flags.append("busy")
        if a.get("blocked"):
            flags.append(f"blocked={a.get('blocked')}")
        if a.get("moveBlocked"):
            flags.append("moveBlocked")
        flag_s = (" [" + ",".join(flags) + "]") if flags else ""
        near = a.get("nearInteractable")
        near_s = ""
        if isinstance(near, dict):
            alert = "[!]" if near.get("hasAlert") else ""
            nlabel = near.get("displayName") or near.get("type") or near.get("kind")
            near_s = f" | near={nlabel}{alert}(dist={near.get('dist')})"
        traits_s = ", ".join(
            str(t.get("displayName") or t.get("name"))
            for t in (a.get("traits") or [])
            if isinstance(t, dict)
        )
        pos_s = (
            f"pos=({round(float(a['x']))},{round(float(a['y']))}) "
            if isinstance(a.get("x"), (int, float)) and isinstance(a.get("y"), (int, float))
            else ""
        )
        lines.append(
            f"  - Seat{a.get('seat')}({a.get('name') or '-'}) map={a.get('hubMap') or '-'} sameMap={a.get('sameMap')} "
            f"dist={a.get('dist')} {pos_s}{move_tag} HP={a.get('hp')}/{a.get('maxHp')} MP={a.get('mana')}/{a.get('maxMana')} "
            f"LS={a.get('lastStands')} weapon={wname}{flag_s}{near_s}"
            + (f" | traits=[{traits_s}]" if traits_s else "")
        )
    return "\n".join(lines)


def format_interactables_text(res: dict[str, Any]) -> str:
    items = res.get("items") or []
    if not items:
        return f"Interactables (Room={res.get('room')}): none"
    lines = [f"Interactables (Room={res.get('room')}, total={res.get('total')}):"]
    for it in items:
        alert = "[!]" if it.get("hasAlert") else ""
        label = it.get("displayName") or it.get("type") or "-"
        use_txt = f" use='{it['useText']}'" if it.get("useText") else ""
        extra = ""
        if it.get("targetMap"):
            extra += f" to={it['targetMap']}"
        if it.get("cost") is not None:
            extra += f" cost={it['cost']}"
        lines.append(
            f"  - {it.get('kind')}:{label}{alert}#{it.get('id')} dist={it.get('useDist', it.get('dist'))}"
            f" state={it.get('state')}{use_txt}{extra}"
        )
    return "\n".join(lines)


TOOL_REGISTRY: dict[str, str] = {
    "inspect_ally_state": "查询队友完整可见状态（坐标/移动/血蓝/死里逃生/武器/祝福/所在营地图/身边最近交互物）",
    "inspect_interactables": "统一查询全房可交互物（支持按 kind/alert_only/near_seat 过滤，含中文名与叹号提示）",
    "set_vision_cadence": "动态调整截帧频率与定时推送频率，或立即抓拍一帧",
    "capture_now": "立即抓拍当前游戏窗口一帧画面",
    "set_hub_intent": "设定营地与地下城非战阶段自主寻路意图（stay/follow_ally/goto_target/interact/explore）",
    "set_nav_intent": "set_hub_intent 的别名：设定营地与地下城非战阶段自主寻路意图",
}


def execute_agent_tool(
    name: str,
    args: dict[str, Any] | None = None,
    *,
    view: dict[str, Any] | None = None,
    plan: dict[str, Any] | None = None,
    vision_controller: Any = None,
    cfg: AgentRuntimeConfig | None = None,
) -> dict[str, Any]:
    """Dispatch a structured SlowBrain / CLI agent tool call safely."""
    tool_name = str(name or "").strip().lower()
    a = args if isinstance(args, dict) else {}
    if tool_name == "inspect_ally_state":
        return inspect_ally_state(
            view or {},
            seat=a.get("seat"),
            name=a.get("name"),
            cfg=cfg,
        )
    if tool_name == "inspect_interactables":
        return inspect_interactables(
            view or {},
            kind=a.get("kind"),
            alert_only=bool(a.get("alert_only", a.get("alertOnly", False))),
            near_seat=a.get("near_seat", a.get("nearSeat")),
            limit=a.get("limit"),
            cfg=cfg,
        )
    if tool_name == "set_vision_cadence":
        return set_vision_cadence(
            vision_controller,
            capture_interval_sec=a.get("capture_interval_sec", a.get("captureIntervalSec")),
            push_interval_sec=a.get("push_interval_sec", a.get("pushIntervalSec")),
            capture_now=bool(a.get("capture_now", a.get("captureNow", False))),
            reason=a.get("reason"),
        )
    if tool_name == "capture_now":
        return capture_now(vision_controller, reason=a.get("reason"))
    if tool_name in ("set_hub_intent", "set_nav_intent"):
        return set_hub_intent(
            plan,
            mode=str(a.get("mode") or "stay"),
            target_id=a.get("target_id", a.get("targetId")),
            target_name=a.get("target_name", a.get("targetName")),
            direction=a.get("direction"),
            reason=a.get("reason"),
            target_seat=a.get("target_seat", a.get("targetSeat")),
            room=a.get("room"),
        )
    return {"ok": False, "error": f"unknown_tool:{tool_name}"}
