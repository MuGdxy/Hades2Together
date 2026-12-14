"""20 Hz pure-player motor controller, combat spacing, and Crossroads hub autonomy (D094/D107).

Translates `player_view` snapshots + SlowBrain blackboard `plan` + FastBrain combat
directives into pure-player movement/combat/UI step dictionaries without side effects.
"""

from __future__ import annotations

from dataclasses import dataclass, field
import math
from pathlib import Path
import sys
import time
from typing import Any

HERE = Path(__file__).resolve().parent
if str(HERE) not in sys.path:
    sys.path.insert(0, str(HERE))

from agent_config import HubAutonomyConfig  # noqa: E402
from agent_tools import extract_unified_interactables  # noqa: E402
from blackboard import normalize_stance  # noqa: E402
from brain_prompts import _extract_nav_intent  # noqa: E402
from navigator import DIRECTION_HEADING_DEG, LocalNavigator  # noqa: E402
from player_view import (  # noqa: E402
    IN_REACH_DIST,
    normalize_input_control,
    normalize_vec,
    screen_angle_deg,
)


@dataclass
class MotorState:
    last_dash_at: float = -10.0
    last_cast_at: float = -10.0
    last_special_at: float = -10.0
    last_use_at: float = -10.0
    last_boon_click_at: float = -10.0
    last_talk_at: float = -10.0
    last_cutscene_at: float = -10.0
    last_door_vote_at: float = -10.0
    press_until: float = -1.0
    next_press: float = -1.0
    active_tokens: tuple[str, ...] = ()
    swing_count: int = 0
    strafe_sign: int = 1
    last_strafe_flip: float = 0.0
    anchor_x: float | None = None
    anchor_y: float | None = None
    boon_seen_at: dict[str, float] = field(default_factory=dict)
    boon_decision_seen_at: dict[str, float] = field(default_factory=dict)
    hub_last_map: str | None = None
    hub_unblocked_at: float | None = None
    hub_best_dist: float | None = None
    hub_progress_at: float = 0.0
    hub_unstuck_until: float = -1.0
    hub_unstuck_sign: int = 1
    hub_unstuck_count: int = 0
    rew_best_dist: float | None = None
    rew_progress_at: float = 0.0
    rew_unstuck_until: float = -1.0
    rew_unstuck_sign: int = 1
    rew_unstuck_count: int = 0
    arrived_hold_key: str | None = None
    was_control_locked: bool = False
    control_unlocked_at: float = -10.0
    last_unlock_event_seq: int = 0
    combat_regrouping: bool = False
    in_approach_nav: bool = False
    in_combat_firing: bool = False
    last_combat_enemy_seen_at: float = -10.0
    patrol_staged_pt: tuple[float, float] | None = None
    patrol_fallback_pt: tuple[float, float] | None = None
    patrol_fallback_at: float = -10.0
    avoider: LocalNavigator = field(default_factory=LocalNavigator)


def _is_control_locked(view: dict[str, Any]) -> bool:
    """Pure binary control gate for FastBrain (strictly reason-agnostic)."""
    ic = view.get("inputControl")
    if isinstance(ic, dict):
        if "locked" in ic:
            return bool(ic.get("locked"))
        if "operable" in ic:
            return not bool(ic.get("operable"))
    return bool(normalize_input_control(view).get("locked"))


def _latest_unlock_event_seq(view: dict[str, Any]) -> int:
    best = 0
    for ev in view.get("events") or []:
        if isinstance(ev, dict) and str(ev.get("kind") or "").strip().lower() == "control_unlocked":
            seq = ev.get("seq")
            if isinstance(seq, (int, float)) and int(seq) > best:
                best = int(seq)
    return best


def stance_parameters(plan: dict[str, Any]) -> dict[str, Any]:
    """Derive concrete motor combat parameters from slow brain's combatTactic + D107 combatPlan."""
    tactic = plan.get("combatTactic") or {}
    cplan = plan.get("combatPlan") if isinstance(plan.get("combatPlan"), dict) else {}
    stance = normalize_stance(cplan.get("stance") or tactic.get("stance"))
    if stance == "dodge_first":
        p: dict[str, Any] = {
            "stance": stance,
            "keep_dist": max(270.0, float(tactic.get("keepDistance") or 290.0)),
            "attack_enter": 440.0,
            "melee_range": 240.0,
            "dodge_proj_dist": 300.0,
            "dodge_enemy_dist": 205.0,
            "dash_cooldown": 0.76,
            "press_sec": 0.12,
            "release_sec": 0.30,
            "retreat_hp": max(0.45, float(tactic.get("retreatHpPct") or 0.50)),
            "cast_cooldown": 3.2,
            "special_cooldown": 0.82,
            "prefer_special": 1.0,
        }
    elif stance == "high_dps":
        p = {
            "stance": stance,
            "keep_dist": min(200.0, float(tactic.get("keepDistance") or 185.0)),
            "attack_enter": 340.0,
            "melee_range": 245.0,
            "dodge_proj_dist": 170.0,
            "dodge_enemy_dist": 115.0,
            "dash_cooldown": 0.88,
            "press_sec": 0.12,
            "release_sec": 0.24,
            "retreat_hp": min(0.25, float(tactic.get("retreatHpPct") or 0.22)),
            "cast_cooldown": 3.2,
            "special_cooldown": 0.92,
            "prefer_special": 0.0,
        }
    else:
        p = {
            "stance": "balanced",
            "keep_dist": max(225.0, float(tactic.get("keepDistance") or 240.0)),
            "attack_enter": 400.0,
            "melee_range": 245.0,
            "dodge_proj_dist": 240.0,
            "dodge_enemy_dist": 165.0,
            "dash_cooldown": 0.80,
            "press_sec": 0.12,
            "release_sec": 0.26,
            "retreat_hp": max(0.35, float(tactic.get("retreatHpPct") or 0.35)),
            "cast_cooldown": 3.2,
            "special_cooldown": 0.86,
            "prefer_special": 0.5,
        }
    # Apply D107 SlowBrain combatPlan overrides (preferredRangePx & primarySkill) generically
    if isinstance(cplan.get("preferredRangePx"), (int, float)):
        pref_r = max(110.0, min(520.0, float(cplan["preferredRangePx"])))
        p["keep_dist"] = pref_r
        p["attack_enter"] = max(p["attack_enter"], pref_r + 80.0)
    primary_skill = str(cplan.get("primarySkill") or "").strip().lower()
    p["primary_skill"] = primary_skill
    if primary_skill == "special":
        p["prefer_special"] = 0.95
    elif primary_skill in ("attack", "primary"):
        p["prefer_special"] = 0.10
    if tactic.get("useSpecial") is False and primary_skill in ("attack", "primary", ""):
        # Pure melee rookie: close into melee staff range before swinging instead of whiffing from 340px
        p["attack_enter"] = min(p["attack_enter"], max(210.0, p["keep_dist"] + 50.0))
    return p


def select_hub_target_door(room_name: str | None, doors: list[dict[str, Any]]) -> dict[str, Any] | None:
    """Pick the pure-player Crossroads target door: Hub_Main -> Hub_PreRun, Hub_PreRun -> Underworld (F)."""
    interactable = [d for d in (doors or []) if isinstance(d, dict) and d.get("interactable", True)]
    if not interactable:
        return None
    rname = str(room_name or "")
    if rname == "Hub_Main":
        for d in interactable:
            if d.get("func") == "DeathAreaSwitchRoom" and d.get("targetMap") == "Hub_PreRun":
                return d
        for d in interactable:
            if d.get("id") == 391697 or d.get("type") == "PreRunExit":
                return d
        return None
    if rname == "Hub_PreRun":
        for d in interactable:
            if d.get("func") == "UseEscapeDoor" and d.get("startingBiome") == "F":
                return d
        for d in interactable:
            if d.get("id") == 420947:
                return d
        for d in interactable:
            if d.get("func") == "UseEscapeDoor":
                return d
        return None
    return None


def _fast_intent_to_nav_override(fast_intent: dict[str, Any], now: float) -> dict[str, Any] | None:
    """Translate Fast Brain's pure movement tool (steer_dir / navigate_to) into a Navigator override."""
    if not isinstance(fast_intent, dict):
        return None
    exp = fast_intent.get("_expiresAt")
    if isinstance(exp, (int, float)) and now >= float(exp):
        return None
    tool = str(fast_intent.get("tool") or "").strip().lower()
    if tool == "steer_dir":
        out: dict[str, Any] = {}
        if isinstance(fast_intent.get("steerDeg"), (int, float)):
            out["detourHeadingDeg"] = float(fast_intent["steerDeg"])
        elif isinstance(fast_intent.get("steerDirection"), str) and fast_intent["steerDirection"].strip():
            out["detourDirection"] = fast_intent["steerDirection"].strip()
        if out:
            if isinstance(exp, (int, float)):
                out["expiresAt"] = float(exp)
            return out
    elif tool == "navigate_to":
        pos = fast_intent.get("targetPos")
        if isinstance(pos, (list, tuple)) and len(pos) >= 2 and isinstance(pos[0], (int, float)) and isinstance(pos[1], (int, float)):
            out = {"detourWaypoint": [float(pos[0]), float(pos[1])]}
            if isinstance(exp, (int, float)):
                out["expiresAt"] = float(exp)
            return out
    return None


def _is_target_in_reach(
    view: dict[str, Any] | None,
    kind: str,
    target_id: Any = None,
    target_dist: float | None = None,
    max_reach: float = IN_REACH_DIST,
) -> bool:
    """D107/D107b: SlowBrain `interact` is restricted to interactables within true inReach radius (respects door interactDistance)."""
    limit = max(IN_REACH_DIST, float(max_reach))
    if target_dist is not None and float(target_dist) > limit:
        return False
    if not isinstance(view, dict):
        return target_dist is None or float(target_dist) <= limit
    inter = view.get("interactables")
    if not isinstance(inter, dict):
        return target_dist is None or float(target_dist) <= limit
    in_reach = inter.get("inReach") or []
    for item in in_reach:
        if not isinstance(item, dict):
            continue
        ik = str(item.get("kind") or "").strip().lower()
        if target_id is not None and (str(item.get("id")) == str(target_id) or str(item.get("key")) == str(target_id)):
            return True
        if kind and ik == kind:
            return True
    return False


def _slow_interact_authorized(
    plan: dict[str, Any],
    room_name: str,
    kind: str,
    target_id: Any = None,
    *,
    view: dict[str, Any] | None = None,
    target_dist: float | None = None,
    max_reach: float = IN_REACH_DIST,
) -> bool:
    """Check whether Slow Brain's `interact` authorized interacting with an `inReach` target in this room."""
    if not _is_target_in_reach(view, kind, target_id=target_id, target_dist=target_dist, max_reach=max_reach):
        return False
    inter = plan.get("interact")
    if isinstance(inter, dict):
        inter_room = inter.get("room")
        if inter_room is not None and room_name and str(inter_room) != str(room_name):
            return False
        ikind = str(inter.get("targetKind") or "").strip().lower()
        iid = inter.get("targetId")
        if iid is not None and target_id is not None and str(iid) == str(target_id):
            return True
        if ikind and (ikind == kind or kind in ikind or ikind in kind):
            return True
        if not ikind and iid is None:
            return True
    return False



def _resolve_hub_intent_target(
    view: dict[str, Any],
    hub_intent: dict[str, Any],
) -> dict[str, Any] | None:
    """Resolve `hubIntent` targetId / targetName against unified room interactables."""
    items = extract_unified_interactables(view)
    if not items:
        return None
    target_id = hub_intent.get("targetId", hub_intent.get("target_id"))
    target_name = str(hub_intent.get("targetName", hub_intent.get("target_name")) or "").strip().lower()
    if target_id is not None and str(target_id).strip() != "":
        tid_s = str(target_id).strip()
        for it in items:
            if (it.get("id") is not None and str(it["id"]) == tid_s) or (it.get("key") is not None and str(it["key"]) == tid_s):
                return it
    if target_name:
        for it in items:
            for field_k in ("displayName", "type", "name", "targetMap", "func"):
                val = str(it.get(field_k) or "").strip().lower()
                if val and val == target_name:
                    return it
        for it in items:
            for field_k in ("displayName", "type", "name", "useText", "targetMap", "func"):
                val = str(it.get(field_k) or "").strip().lower()
                if val and target_name in val:
                    return it
    return None


def _find_door_to_map(view: dict[str, Any], target_map: str) -> dict[str, Any] | None:
    tmap = str(target_map or "").strip()
    if not tmap:
        return None
    for it in extract_unified_interactables(view):
        if str(it.get("kind") or "").lower() == "door" and str(it.get("targetMap") or "") == tmap:
            return it
    rname = str((view.get("room") or {}).get("name") or "")
    if rname == "Hub_Main" and tmap == "Hub_PreRun":
        return select_hub_target_door(rname, view.get("doors") or [])
    return None


def _collect_forbidden_doors(
    view: dict[str, Any],
    target_door_id: Any,
    plan: dict[str, Any],
) -> list[tuple[float, float, float, str]]:
    """D107b: Mark all non-target transition / AutoActivate doors inside viewport as 220px A* forbidden zones."""
    doors = view.get("doors") or []
    if not doors:
        return []
    room = view.get("room") or {}
    rname = str(room.get("name") or room.get("localHub") or "")
    inter = plan.get("interact") if isinstance(plan.get("interact"), dict) else {}
    inter_id = inter.get("targetId") if inter.get("room") in (None, rname) else None
    df = plan.get("directFast") if isinstance(plan.get("directFast"), dict) else {}
    wanted_map = str(df.get("targetMap") or "") if df.get("room") in (None, rname) else ""
    hi = _extract_nav_intent(plan)
    hi_id = hi.get("targetId", hi.get("target_id"))
    zones: list[tuple[float, float, float, str]] = []
    for d in doors:
        if not isinstance(d, dict):
            continue
        did = d.get("id")
        if target_door_id is not None and did is not None and str(did) == str(target_door_id):
            continue
        if inter_id is not None and did is not None and str(did) == str(inter_id):
            continue
        if hi_id is not None and did is not None and str(did) == str(hi_id):
            continue
        tmap = str(d.get("targetMap") or "")
        if wanted_map and tmap == wanted_map:
            continue
        func = str(d.get("func") or "")
        is_auto = bool(d.get("autoActivate"))
        is_prerun_return = (
            rname == "Hub_PreRun"
            and (tmap == "Hub_Main" or func == "DeathAreaSwitchRoom" or str(did) == "421119" or is_auto)
        )
        is_other_transition = is_auto or (bool(room.get("hubLocal")) and func in ("DeathAreaSwitchRoom", "UseEscapeDoor"))
        if not (is_prerun_return or is_other_transition):
            continue
        dx = d.get("useX") if isinstance(d.get("useX"), (int, float)) else d.get("x")
        dy = d.get("useY") if isinstance(d.get("useY"), (int, float)) else d.get("y")
        if isinstance(dx, (int, float)) and isinstance(dy, (int, float)):
            zones.append((float(dx), float(dy), LocalNavigator.FORBIDDEN_DOOR_RADIUS, f"door:{did}:{tmap or func}"))
    return zones


def _resolve_hub_explore_vec(room_name: str, plan: dict[str, Any]) -> tuple[float, float, str]:
    """D107b: Explore direction when target hub door is outside current viewport (SlowBrain lore -> cardinal vector)."""
    df = plan.get("directFast") if isinstance(plan.get("directFast"), dict) else {}
    if df.get("room") in (None, room_name):
        raw_dir = str(df.get("exploreDirection") or df.get("direction") or "").strip().lower()
        # In Hub_PreRun, never head back NW/W/SW toward the 421119 AutoActivate return bridge when target door isn't visible yet
        if room_name == "Hub_PreRun" and raw_dir in ("nw", "northwest", "w", "west", "left", "sw", "southwest"):
            raw_dir = "se"
        if raw_dir in DIRECTION_HEADING_DEG:
            rad = math.radians(DIRECTION_HEADING_DEG[raw_dir])
            return math.cos(rad), math.sin(rad), raw_dir
    # Hades II Crossroads lore default cardinal direction when target door hasn't entered viewport yet:
    # - Hub_Main spawn pool -> southeast (SE) along main stone path past Cauldron to Hub_PreRun;
    # - Hub_PreRun NW entrance bridge -> southeast (SE) off the bridge into the open weapon circle
    #   (away from the 421119 AutoActivate Hub_Main return door), until UseEscapeDoor 420947 enters viewport.
    default_dir = "se"
    rad = math.radians(DIRECTION_HEADING_DEG[default_dir])
    return math.cos(rad), math.sin(rad), default_dir


def _extract_hub_ally_state(
    view: dict[str, Any],
    own_room: str,
    *,
    preferred_seat: int | None = None,
) -> tuple[dict[str, Any] | None, str, bool]:
    """Inspect ``view['allies']`` (or ``view['ally']``) for human hub map & same-map state."""
    hero = view.get("hero") if isinstance(view.get("hero"), dict) else {}
    self_seat = hero.get("seat") if hero.get("seat") is not None else view.get("seat")
    allies = view.get("allies") if isinstance(view.get("allies"), list) else []

    chosen: dict[str, Any] | None = None
    fallback: dict[str, Any] | None = None
    for entry in allies:
        if not isinstance(entry, dict):
            continue
        eseat = entry.get("seat")
        if self_seat is not None and eseat is not None and str(eseat) == str(self_seat):
            continue
        if preferred_seat is not None and eseat is not None and str(eseat) == str(preferred_seat):
            chosen = entry
            break
        if fallback is None:
            fallback = entry
    if chosen is None:
        chosen = fallback
    if chosen is None and isinstance(view.get("ally"), dict):
        chosen = view["ally"]
    if chosen is None:
        return None, "", False

    ally_hub_map = str(chosen.get("hubMap") or chosen.get("map") or "").strip()
    is_hub_local = bool((view.get("room") or {}).get("hubLocal"))
    if "sameMap" in chosen and chosen.get("sameMap") is not None:
        same_map = bool(chosen.get("sameMap"))
    elif ally_hub_map and own_room:
        same_map = ally_hub_map == own_room
    elif not is_hub_local and (chosen.get("x") is not None or chosen.get("dx") is not None):
        same_map = True
    else:
        same_map = False
    return chosen, ally_hub_map, same_map


def _build_nav_point_step(
    ms: MotorState,
    hx: float,
    hy: float,
    tx: float,
    ty: float,
    now: float,
    *,
    final_reach: float,
    reason: str,
    target_key: str | None = None,
    target_dist: float | None = None,
    nav_meta: dict[str, Any] | None = None,
) -> dict[str, Any]:
    """Compute a homotopy-preserving native engine `nav_point` subgoal step."""
    ms.avoider.observe_pose(
        hx,
        hy,
        now,
        target_key=target_key or reason,
        target_dist=target_dist,
        actively_navigating=True,
    )
    sub_x, sub_y, sub_fin = ms.avoider.select_engine_nav_subgoal(
        float(hx), float(hy), float(tx), float(ty), now
    )
    step: dict[str, Any] = {
        "type": "nav_point",
        "x": sub_x,
        "y": sub_y,
        "reach": round(float(final_reach) if sub_fin else 24.0, 1),
        "continueToGoal": not sub_fin,
        "reason": reason,
    }
    if nav_meta is not None:
        step["_navTarget"] = nav_meta
    return step


def _compute_hub_intent_step(
    view: dict[str, Any],
    plan: dict[str, Any],
    ms: MotorState,
    now: float,
    *,
    hub_cfg: HubAutonomyConfig,
    preferred_ally_seat: int | None = None,
    resolved_target: dict[str, Any] | None = None,
    allow_engine_nav: bool = False,
) -> dict[str, Any]:
    """Execute SlowBrain's autonomous `plan['hubIntent']` in Crossroads hubs (default: stay)."""
    modals = view.get("modals") or {}
    hero = view.get("hero") or {}
    room = view.get("room") or {}
    rname_pre = str(room.get("name") or room.get("localHub") or "")

    if hero.get("blocked") or modals.get("cutscenePlayActive") or hero.get("inputAllowed") is False:
        ms.avoider.reset_window()
        ms.avoider.observe_pose(hero.get("x"), hero.get("y"), now, actively_navigating=False)
        why = hero.get("blocked") or ("cutscene_play" if modals.get("cutscenePlayActive") else "input_disallowed")
        return {"type": "wait", "reason": f"hub_blocked_{why}"}

    hi = _extract_nav_intent(plan)
    mode = str(hi.get("mode") or "stay").strip().lower()
    hx_h, hy_h = hero.get("x"), hero.get("y")

    clear_stale_interact = False
    inter = plan.get("interact") if isinstance(plan.get("interact"), dict) else None
    if inter is not None:
        inter_room = inter.get("room")
        auth_at = inter.get("authorizedAt")
        inter_age = (time.time() - float(auth_at)) if isinstance(auth_at, (int, float)) else 0.0
        room_ok = (inter_room is None) or (not rname_pre) or (str(inter_room) == rname_pre)
        if (not room_ok) or inter_age > 12.0:
            clear_stale_interact = True
        elif mode == "stay":
            hi = {
                "mode": "interact",
                "targetId": inter.get("targetId"),
                "targetName": inter.get("targetName") or inter.get("targetKind"),
            }
            mode = "interact"

    if mode == "stay":
        ms.arrived_hold_key = None
        ms.avoider.reset_window()
        ms.avoider.observe_pose(hx_h, hy_h, now, actively_navigating=False)
        out_stay: dict[str, Any] = {"type": "stop", "reason": "hub_intent_stay"}
        if clear_stale_interact:
            out_stay["_clearStaleInteract"] = True
        return out_stay

    if mode == "follow_ally":
        pref_seat = hi.get("targetSeat", hi.get("target_seat")) or preferred_ally_seat
        ally_entry, ally_hub_map, ally_same_map = _extract_hub_ally_state(
            view,
            rname_pre,
            preferred_seat=int(pref_seat) if pref_seat is not None else None,
        )
        if ally_entry is None:
            ms.avoider.reset_window()
            ms.avoider.observe_pose(hx_h, hy_h, now, actively_navigating=False)
            return {"type": "stop", "reason": "hub_intent_follow_ally_missing"}

        if not ally_same_map and ally_hub_map:
            door = _find_door_to_map(view, ally_hub_map)
            if door is None:
                ms.avoider.reset_window()
                ms.avoider.observe_pose(hx_h, hy_h, now, actively_navigating=False)
                return {"type": "stop", "reason": "hub_intent_follow_ally_other_map"}
            tx = door.get("useX") if isinstance(door.get("useX"), (int, float)) else door.get("x")
            ty = door.get("useY") if isinstance(door.get("useY"), (int, float)) else door.get("y")
            if isinstance(hx_h, (int, float)) and isinstance(hy_h, (int, float)) and isinstance(tx, (int, float)) and isinstance(ty, (int, float)):
                tdx = float(tx) - float(hx_h)
                tdy = float(ty) - float(hy_h)
                tdist = math.hypot(tdx, tdy)
                interact_r = float(door.get("interactDistance") or 250.0)
                reach_r = max(hub_cfg.goto_hold_dist_px, min(interact_r - hub_cfg.interact_reach_margin_px, 270.0))
                if tdist <= reach_r:
                    if now - ms.last_use_at >= 0.75:
                        ms.last_use_at = now
                        return {
                            "type": "pad",
                            "moveX": 0.0,
                            "moveY": 0.0,
                            "tokens": ("interact",),
                            "seconds": 0.25,
                            "aimDeg": screen_angle_deg(tdx, tdy) if tdist > 1.0 else hero.get("facing"),
                            "reason": "hub_intent_follow_door_use",
                            "_interactBy": "slow_brain",
                        }
                    return {"type": "stop", "reason": "hub_intent_follow_door_wait"}
                if allow_engine_nav:
                    ms.arrived_hold_key = None
                    final_reach = max(24.0, min(reach_r - 10.0, tdist - 12.0))
                    return _build_nav_point_step(
                        ms,
                        float(hx_h),
                        float(hy_h),
                        float(tx),
                        float(ty),
                        now,
                        final_reach=final_reach,
                        reason="hub_intent_follow_door_nav",
                        target_key=f"hub_intent_follow_door:{rname_pre}",
                        target_dist=tdist,
                    )
                nx_d, ny_d = normalize_vec(tdx, tdy)
                ms.avoider.observe_pose(hx_h, hy_h, now, target_key=f"hub_intent_follow_door:{rname_pre}", target_dist=tdist, actively_navigating=True)
                sx_d, sy_d, escaping_d, _ = ms.avoider.steer(
                    hx_h, hy_h, nx_d, ny_d, now, target_x=tx, target_y=ty, allow_escape=True
                )
                mag_d = hub_cfg.goto_slow_mag if tdist < hub_cfg.goto_slow_dist_px else hub_cfg.goto_fast_mag
                return {
                    "type": "pad",
                    "moveX": sx_d * mag_d,
                    "moveY": sy_d * mag_d,
                    "tokens": (),
                    "seconds": 0.22,
                    "aimDeg": screen_angle_deg(sx_d, sy_d),
                    "reason": "hub_intent_follow_door_detour" if escaping_d else "hub_intent_follow_door",
                }
            return {"type": "stop", "reason": "hub_intent_follow_ally_other_map"}

        ax_h = ally_entry.get("x")
        ay_h = ally_entry.get("y")
        adx_raw = ally_entry.get("dx")
        ady_raw = ally_entry.get("dy")
        if adx_raw is None and isinstance(hx_h, (int, float)) and isinstance(ax_h, (int, float)):
            adx_raw = float(ax_h) - float(hx_h)
        if ady_raw is None and isinstance(hy_h, (int, float)) and isinstance(ay_h, (int, float)):
            ady_raw = float(ay_h) - float(hy_h)
        adx = float(adx_raw or 0.0)
        ady = float(ady_raw or 0.0)
        adist = float(ally_entry.get("dist")) if ally_entry.get("dist") is not None else math.hypot(adx, ady)
        following = (adist > hub_cfg.follow_resume_dist_px) or (
            ms.arrived_hold_key == "hub_intent_follow_ally" and adist > hub_cfg.follow_stop_dist_px
        )
        if following and (abs(adx) > 1e-4 or abs(ady) > 1e-4):
            ms.arrived_hold_key = "hub_intent_follow_ally"
            if allow_engine_nav and isinstance(hx_h, (int, float)) and isinstance(hy_h, (int, float)):
                target_ax = float(ax_h) if isinstance(ax_h, (int, float)) else (float(hx_h) + adx)
                target_ay = float(ay_h) if isinstance(ay_h, (int, float)) else (float(hy_h) + ady)
                follow_reach = max(48.0, min(float(hub_cfg.follow_stop_dist_px) - 10.0, adist - 12.0))
                return _build_nav_point_step(
                    ms,
                    float(hx_h),
                    float(hy_h),
                    target_ax,
                    target_ay,
                    now,
                    final_reach=follow_reach,
                    reason="hub_intent_follow_ally_nav",
                    target_key=f"hub_intent_follow:{rname_pre}",
                    target_dist=adist,
                )
            nx_a, ny_a = normalize_vec(adx, ady)
            ms.avoider.observe_pose(
                hx_h,
                hy_h,
                now,
                target_key=f"hub_intent_follow:{rname_pre}",
                target_dist=adist,
                actively_navigating=True,
            )
            sx_a, sy_a, escaping_a, _ = ms.avoider.steer(
                hx_h,
                hy_h,
                nx_a,
                ny_a,
                now,
                target_x=ax_h,
                target_y=ay_h,
                allow_escape=True,
            )
            mag_a = hub_cfg.follow_slow_mag if adist < hub_cfg.follow_slow_dist_px else hub_cfg.follow_fast_mag
            return {
                "type": "pad",
                "moveX": sx_a * mag_a,
                "moveY": sy_a * mag_a,
                "tokens": (),
                "seconds": 0.50,
                "aimDeg": screen_angle_deg(sx_a, sy_a),
                "reason": "hub_intent_follow_ally_detour" if escaping_a else "hub_intent_follow_ally",
            }
        if ms.arrived_hold_key == "hub_intent_follow_ally":
            ms.arrived_hold_key = None
        ms.avoider.reset_window()
        ms.avoider.observe_pose(hx_h, hy_h, now, actively_navigating=False)
        return {"type": "stop", "reason": "hub_intent_follow_ally_idle"}

    if mode in ("goto_target", "interact", "attack_target"):
        target = resolved_target if resolved_target is not None else _resolve_hub_intent_target(view, hi)
        if target is None:
            ms.avoider.reset_window()
            ms.avoider.observe_pose(hx_h, hy_h, now, actively_navigating=False)
            out_nf: dict[str, Any] = {"type": "stop", "reason": "hub_intent_target_not_found"}
            if mode == "interact" and inter is not None:
                out_nf["_clearStaleInteract"] = True
            return out_nf

        tx = target.get("useX") if isinstance(target.get("useX"), (int, float)) else target.get("x")
        ty = target.get("useY") if isinstance(target.get("useY"), (int, float)) else target.get("y")
        if mode == "attack_target" and isinstance(target.get("x"), (int, float)) and isinstance(target.get("y"), (int, float)):
            tx, ty = target.get("x"), target.get("y")
        if isinstance(hx_h, (int, float)) and isinstance(hy_h, (int, float)) and isinstance(tx, (int, float)) and isinstance(ty, (int, float)):
            tdx = float(tx) - float(hx_h)
            tdy = float(ty) - float(hy_h)
            tdist = math.hypot(tdx, tdy)
        else:
            tdx = float(target.get("useDx") if target.get("useDx") is not None else (target.get("dx") or 0.0))
            tdy = float(target.get("useDy") if target.get("useDy") is not None else (target.get("dy") or 0.0))
            tdist = float(target.get("useDist") if target.get("useDist") is not None else math.hypot(tdx, tdy))

        tid_lbl = target.get("id") or target.get("key") or target.get("type") or "target"
        hold_key = f"hub_intent:{rname_pre}:{tid_lbl}"
        nav_meta = {
            "key": hold_key,
            "label": str(target.get("displayName") or target.get("type") or tid_lbl),
            "x": tx,
            "y": ty,
            "dist": round(tdist, 1),
        }

        if mode == "attack_target":
            ak = str(hi.get("attackKind") or "combo").strip().lower()
            attack_range = max(hub_cfg.goto_arrive_dist_px + 40.0, 220.0)
            if ak in ("special", "cast"):
                attack_range = max(attack_range, 320.0)
            if tdist <= attack_range:
                ms.arrived_hold_key = hold_key
                ms.avoider.reset_window()
                ms.avoider.observe_pose(hx_h, hy_h, now, actively_navigating=False)
                aim_deg = screen_angle_deg(tdx, tdy) if tdist > 1.0 else hero.get("facing")
                toks: tuple[str, ...] = ()
                if now >= ms.next_press:
                    ms.swing_count += 1
                    if ak == "special":
                        toks = ("special",)
                        ms.last_special_at = now
                    elif ak == "cast":
                        toks = ("cast",)
                        ms.last_cast_at = now
                    elif ak in ("attack", "primary"):
                        toks = ("attack",)
                    else:
                        if ms.swing_count % 4 == 0:
                            toks = ("special",)
                            ms.last_special_at = now
                        elif ms.swing_count % 3 == 0 and now - ms.last_cast_at >= 2.0:
                            toks = ("cast",)
                            ms.last_cast_at = now
                        else:
                            toks = ("attack",)
                    ms.active_tokens = toks
                    ms.press_until = now + 0.14
                    ms.next_press = ms.press_until + 0.18
                tokens_now = ms.active_tokens if now < ms.press_until else ()
                return {
                    "type": "pad",
                    "moveX": 0.0,
                    "moveY": 0.0,
                    "tokens": tokens_now,
                    "seconds": 0.20,
                    "aimDeg": aim_deg,
                    "reason": "hub_intent_attack_target",
                    "_navTarget": nav_meta,
                }
        elif mode == "interact":
            raw_ir = target.get("interactDistance")
            if isinstance(raw_ir, (int, float)):
                reach_r = max(
                    hub_cfg.goto_hold_dist_px,
                    min(float(raw_ir) - hub_cfg.interact_reach_margin_px, 270.0),
                )
            else:
                reach_r = hub_cfg.goto_arrive_dist_px
            if tdist <= reach_r:
                ms.arrived_hold_key = hold_key
                ms.avoider.reset_window()
                ms.avoider.observe_pose(hx_h, hy_h, now, actively_navigating=False)
                if now - ms.last_use_at >= 0.65:
                    ms.last_use_at = now
                    return {
                        "type": "pad",
                        "moveX": 0.0,
                        "moveY": 0.0,
                        "tokens": ("interact",),
                        "seconds": 0.25,
                        "aimDeg": screen_angle_deg(tdx, tdy) if tdist > 1.0 else hero.get("facing"),
                        "reason": "hub_intent_interact",
                        "_hubIntentDone": True,
                        "_interactBy": "slow_brain",
                        "_navTarget": nav_meta,
                    }
                return {"type": "stop", "reason": "hub_intent_interact_wait", "_navTarget": nav_meta}
        else:
            arrived = (tdist <= hub_cfg.goto_arrive_dist_px) or (
                ms.arrived_hold_key == hold_key
                and tdist <= (hub_cfg.goto_arrive_dist_px + hub_cfg.interact_reach_margin_px)
            )
            if arrived:
                ms.arrived_hold_key = hold_key
                ms.avoider.reset_window()
                ms.avoider.observe_pose(hx_h, hy_h, now, actively_navigating=False)
                return {"type": "stop", "reason": "hub_intent_arrived", "_navTarget": nav_meta}

        ms.arrived_hold_key = None
        if mode == "interact":
            base_reason = "hub_intent_goto_interact"
            target_reach = reach_r
        elif mode == "attack_target":
            base_reason = "hub_intent_goto_attack"
            target_reach = attack_range
        else:
            base_reason = "hub_intent_goto_target"
            target_reach = hub_cfg.goto_arrive_dist_px
        if (
            allow_engine_nav
            and isinstance(hx_h, (int, float))
            and isinstance(hy_h, (int, float))
            and isinstance(tx, (int, float))
            and isinstance(ty, (int, float))
        ):
            final_reach = max(24.0, min(float(target_reach) - 10.0, tdist - 12.0))
            return _build_nav_point_step(
                ms,
                float(hx_h),
                float(hy_h),
                float(tx),
                float(ty),
                now,
                final_reach=final_reach,
                reason=f"{base_reason}_nav",
                target_key=hold_key,
                target_dist=tdist,
                nav_meta=nav_meta,
            )
        nx_t, ny_t = normalize_vec(tdx, tdy)
        ms.avoider.observe_pose(hx_h, hy_h, now, target_key=hold_key, target_dist=tdist, actively_navigating=True)
        sx_t, sy_t, escaping_t, _ = ms.avoider.steer(
            hx_h,
            hy_h,
            nx_t,
            ny_t,
            now,
            target_x=tx,
            target_y=ty,
            allow_escape=True,
        )
        mag_t = hub_cfg.goto_slow_mag if tdist < hub_cfg.goto_slow_dist_px else hub_cfg.goto_fast_mag
        return {
            "type": "pad",
            "moveX": sx_t * mag_t,
            "moveY": sy_t * mag_t,
            "tokens": (),
            "seconds": 0.50,
            "aimDeg": screen_angle_deg(sx_t, sy_t),
            "reason": f"{base_reason}_detour" if escaping_t else base_reason,
            "_navTarget": nav_meta,
        }

    if mode == "explore":
        raw_dir = str(hi.get("direction") or "se").strip().lower()
        if raw_dir not in DIRECTION_HEADING_DEG:
            raw_dir = "se"
        rad = math.radians(DIRECTION_HEADING_DEG[raw_dir])
        ex, ey = math.cos(rad), math.sin(rad)
        if allow_engine_nav and isinstance(hx_h, (int, float)) and isinstance(hy_h, (int, float)):
            exp_pt = ms.avoider._pick_static_explore_target(float(hx_h), float(hy_h), ex, ey)
            if exp_pt is None:
                sx_e, sy_e, _, _ = ms.avoider.steer(hx_h, hy_h, ex, ey, now, allow_escape=True)
                exp_pt = (round(float(hx_h) + sx_e * 420.0, 1), round(float(hy_h) + sy_e * 420.0, 1))
            return _build_nav_point_step(
                ms,
                float(hx_h),
                float(hy_h),
                exp_pt[0],
                exp_pt[1],
                now,
                final_reach=120.0,
                reason="hub_intent_explore_nav",
                target_key=f"hub_intent_explore:{rname_pre}:{raw_dir}",
            )
        ms.avoider.observe_pose(
            hx_h, hy_h, now, target_key=f"hub_intent_explore:{rname_pre}:{raw_dir}", actively_navigating=True
        )
        sx_e, sy_e, escaping_e, _ = ms.avoider.steer(hx_h, hy_h, ex, ey, now, allow_escape=True)
        mag_e = hub_cfg.explore_step_mag
        return {
            "type": "pad",
            "moveX": sx_e * mag_e,
            "moveY": sy_e * mag_e,
            "tokens": (),
            "seconds": 0.50,
            "aimDeg": screen_angle_deg(sx_e, sy_e),
            "reason": "hub_intent_explore_detour" if escaping_e else "hub_intent_explore",
        }

    ms.avoider.reset_window()
    ms.avoider.observe_pose(hx_h, hy_h, now, actively_navigating=False)
    return {"type": "stop", "reason": "hub_intent_stay"}


def compute_motor_step(
    view: dict[str, Any],
    plan: dict[str, Any],
    fast_intent: dict[str, Any],
    ms: MotorState,
    now: float,
    boon_preview_sec: float = 0.4,
    hub_greet_sec: float = 0.0,
    navigate_hub: bool = False,
    preferred_ally_seat: int | None = None,
    skip_rewards: bool = False,
    hub_prerun_delay_sec: float = 0.0,
    hub_lane_bias: float = 0.0,
    require_slow_interact: bool = False,
    allow_interact_fallback: bool = False,
    nav_cache_dir: Path | None = None,
    hub_config: HubAutonomyConfig | None = None,
    allow_engine_nav: bool = False,
) -> dict[str, Any]:
    """Pure 20 Hz motor decision translating view + slow plan + fast intent -> pure-player action."""
    modals = view.get("modals") or {}
    hero = view.get("hero") or {}
    room = view.get("room") or {}
    rname_pre = str(room.get("name") or room.get("localHub") or "")
    room_key = f"{rname_pre}:{room.get('inst') or 0}"
    nc_pre = view.get("nearbyClearance") if isinstance(view.get("nearbyClearance"), dict) else {}
    nav_grid_path = room.get("navGridPath") or nc_pre.get("navGridPath")
    ms.avoider.sync_room(room_key)
    ms.avoider.load_static_grid(nav_grid_path, rname_pre, cache_dir=nav_cache_dir)
    was_in_approach_nav = ms.in_approach_nav
    ms.in_approach_nav = False

    # FastBrain pure binary control gate: consumes ONLY locked/operable and
    # control_unlocked edges (never branches on lock reason strings).
    control_locked = _is_control_locked(view)
    if control_locked:
        ms.was_control_locked = True
        ms.active_tokens = ()
        ms.press_until = -1.0
        ms.arrived_hold_key = None
        ms.avoider.reset_window()
        ms.avoider.reset_progress_timer(now)
        if modals.get("roomIntroActive"):
            return {"type": "wait", "moveX": 0.0, "moveY": 0.0, "tokens": (), "reason": "room_intro_materialize"}
        if modals.get("cutsceneLock"):
            if now - ms.last_cutscene_at >= 1.2:
                ms.last_cutscene_at = now
                return {"type": "cutscene_skip"}
            return {"type": "wait", "moveX": 0.0, "moveY": 0.0, "tokens": (), "reason": "cutscene_wait"}
        if modals.get("dialogue"):
            if now - ms.last_talk_at >= 0.7:
                ms.last_talk_at = now
                dlg_dec = plan.get("dialogueDecision") if isinstance(plan.get("dialogueDecision"), dict) else {}
                return {"type": "talk", "op": str(dlg_dec.get("op") or "advance")}
            return {"type": "wait", "moveX": 0.0, "moveY": 0.0, "tokens": (), "reason": "dialogue_wait"}
        return {"type": "stop", "moveX": 0.0, "moveY": 0.0, "tokens": (), "reason": "control_locked"}

    unlock_seq = _latest_unlock_event_seq(view)
    if ms.was_control_locked or unlock_seq > ms.last_unlock_event_seq:
        ms.was_control_locked = False
        ms.control_unlocked_at = now
        if unlock_seq > ms.last_unlock_event_seq:
            ms.last_unlock_event_seq = unlock_seq
        ms.hub_best_dist = None
        ms.hub_progress_at = now
        ms.rew_best_dist = None
        ms.rew_progress_at = now
        ms.avoider.reset_window(hero.get("x"), hero.get("y"), now)
        ms.avoider.reset_progress_timer(now)

    ms.avoider.ingest_radar(hero.get("x"), hero.get("y"), view.get("nearbyClearance"), now)
    # D107b hard gate: when there are 0 attackable enemies in room/viewport, FastBrain movement tools
    # (steer_dir / combat_engage / navigate_to / dash) are strictly no-op so routine pathfinding runs
    # cleanly via LocalNavigator continuous local A* without interference.
    has_attackable_enemies = bool(view.get("enemies"))
    fast_nav_override = _fast_intent_to_nav_override(fast_intent, now) if has_attackable_enemies else None

    hub_cfg = hub_config if isinstance(hub_config, HubAutonomyConfig) else HubAutonomyConfig()
    hub_intent = _extract_nav_intent(plan)
    hub_intent_mode = str(hub_intent.get("mode") or "stay").strip().lower()
    is_hub_local = bool(room.get("hubLocal"))
    is_dungeon_noncombat = (not is_hub_local) and (not room.get("encounterActive")) and (not has_attackable_enemies)
    nav_room_matches = hub_intent.get("room") in (None, "", rname_pre)
    resolved_hi_target: dict[str, Any] | None = None
    target_door_id_pre: Any = None
    if is_hub_local or (is_dungeon_noncombat and nav_room_matches and hub_intent_mode in ("follow_ally", "goto_target", "interact", "explore", "attack_target")):
        if is_hub_local and navigate_hub:
            target_hub_door_pre = select_hub_target_door(rname_pre, view.get("doors") or [])
            if isinstance(target_hub_door_pre, dict):
                target_door_id_pre = target_hub_door_pre.get("id")
        elif hub_intent_mode in ("goto_target", "interact", "attack_target"):
            resolved_hi_target = _resolve_hub_intent_target(view, hub_intent)
            if isinstance(resolved_hi_target, dict) and str(resolved_hi_target.get("kind") or "").lower() == "door":
                target_door_id_pre = resolved_hi_target.get("id")
        elif hub_intent_mode == "follow_ally":
            pref_seat = hub_intent.get("targetSeat", hub_intent.get("target_seat")) or preferred_ally_seat
            _, ally_hub_map_pre, ally_same_map_pre = _extract_hub_ally_state(
                view, rname_pre, preferred_seat=int(pref_seat) if pref_seat is not None else None
            )
            if not ally_same_map_pre and ally_hub_map_pre:
                follow_door = _find_door_to_map(view, ally_hub_map_pre)
                if isinstance(follow_door, dict):
                    target_door_id_pre = follow_door.get("id")

    ms.avoider.set_forbidden_zones(
        _collect_forbidden_doors(
            view,
            target_door_id_pre,
            plan,
        )
    )
    unstuck_nav_override = None

    # Legacy automated showcase goal (--goal hub_to_first_combat_and_boon)
    if navigate_hub and room.get("hubLocal"):
        rname = str(room.get("name") or room.get("localHub") or "")
        if rname != ms.hub_last_map:
            ms.hub_last_map = rname
            ms.hub_unblocked_at = None
            ms.hub_best_dist = None
            ms.hub_progress_at = now
            ms.hub_unstuck_until = -1.0
            ms.hub_unstuck_count = 0
            ms.arrived_hold_key = None
            if ms.avoider.room_key != room_key:
                ms.avoider.reset_room(room_key)
                ms.avoider.load_static_grid(nav_grid_path, rname_pre, cache_dir=nav_cache_dir)
                ms.avoider.ingest_radar(hero.get("x"), hero.get("y"), view.get("nearbyClearance"), now)
                ms.avoider.set_forbidden_zones(
                    _collect_forbidden_doors(
                        view,
                        target_door_id_pre,
                        plan,
                    )
                )
            if abs(hub_lane_bias) > 1e-4:
                ms.avoider.escape_sign = 1 if hub_lane_bias >= 0 else -1

        if hero.get("blocked") or modals.get("cutscenePlayActive") or hero.get("inputAllowed") is False:
            ms.avoider.reset_window()
            ms.avoider.observe_pose(hero.get("x"), hero.get("y"), now, actively_navigating=False)
            why = hero.get("blocked") or ("cutscene_play" if modals.get("cutscenePlayActive") else "input_disallowed")
            return {"type": "wait", "reason": f"hub_blocked_{why}"}

        if ms.hub_unblocked_at is None:
            ms.hub_unblocked_at = now

        if rname == "Hub_Main" and hub_greet_sec > 0.0 and (now - ms.hub_unblocked_at) < hub_greet_sec:
            ms.avoider.reset_window()
            ms.avoider.observe_pose(hero.get("x"), hero.get("y"), now, actively_navigating=False)
            return {"type": "stop", "reason": "hub_pool_greet"}

        if rname == "Hub_PreRun" and hub_prerun_delay_sec > 0.0 and (now - ms.hub_unblocked_at) < hub_prerun_delay_sec:
            ms.avoider.reset_window()
            ms.avoider.observe_pose(hero.get("x"), hero.get("y"), now, actively_navigating=False)
            return {"type": "stop", "reason": "hub_prerun_stagger"}

        door = select_hub_target_door(rname, view.get("doors") or [])
        if door is None:
            # D107: Door is not yet inside camera viewport — explore along SlowBrain/lore cardinal direction
            # guided in real time by 8-direction nearbyClearance obstacle radar until door enters viewport!
            hx_hub, hy_hub = hero.get("x"), hero.get("y")
            ex, ey, exp_dir = _resolve_hub_explore_vec(rname, plan)
            if allow_engine_nav and isinstance(hx_hub, (int, float)) and isinstance(hy_hub, (int, float)):
                exp_pt = ms.avoider._pick_static_explore_target(float(hx_hub), float(hy_hub), ex, ey)
                if exp_pt is None:
                    sx_e, sy_e, _, _ = ms.avoider.steer(
                        hx_hub, hy_hub, ex, ey, now,
                        nav_override=unstuck_nav_override,
                        allow_escape=True,
                    )
                    exp_pt = (round(float(hx_hub) + sx_e * 420.0, 1), round(float(hy_hub) + sy_e * 420.0, 1))
                return _build_nav_point_step(
                    ms,
                    float(hx_hub),
                    float(hy_hub),
                    exp_pt[0],
                    exp_pt[1],
                    now,
                    final_reach=120.0,
                    reason="hub_run_to_prerun_nav" if rname == "Hub_Main" else "hub_run_to_escape_nav",
                    target_key=f"hub_explore:{rname}:{exp_dir}",
                    nav_meta={
                        "key": f"hub_explore:{rname}:{exp_dir}",
                        "label": f"{rname}:explore_{exp_dir}",
                        "x": exp_pt[0],
                        "y": exp_pt[1],
                        "dist": round(math.hypot(exp_pt[0] - float(hx_hub), exp_pt[1] - float(hy_hub)), 1),
                    },
                )
            ms.avoider.observe_pose(
                hx_hub, hy_hub, now,
                target_key=f"hub_explore:{rname}:{exp_dir}",
                target_dist=None,
                actively_navigating=True,
            )
            sx, sy, escaping, escape_started = ms.avoider.steer(
                hx_hub, hy_hub, ex, ey, now,
                nav_override=unstuck_nav_override,
                allow_escape=True,
            )
            # D108: Strictly forbid blind Dash in non-combat hub pathfinding/detour
            toks: tuple[str, ...] = ()
            return {
                "type": "pad",
                "moveX": sx,
                "moveY": sy,
                "tokens": toks,
                "seconds": 0.28,
                "aimDeg": screen_angle_deg(sx, sy),
                "reason": "hub_unstuck_detour" if escaping else ("hub_run_to_prerun" if rname == "Hub_Main" else "hub_run_to_escape"),
                "_navTarget": {
                    "key": f"hub_explore:{rname}:{exp_dir}",
                    "label": f"{rname}:explore_{exp_dir}",
                    "x": None,
                    "y": None,
                    "dist": None,
                },
            }

        udx = float(door.get("useDx") if door.get("useDx") is not None else (door.get("dx") or 0.0))
        udy = float(door.get("useDy") if door.get("useDy") is not None else (door.get("dy") or 0.0))
        udist = float(door.get("useDist") if door.get("useDist") is not None else math.hypot(udx, udy))
        interact_r = float(door.get("interactDistance") or 250.0)
        hold_dist = max(IN_REACH_DIST, min(interact_r * 0.92, 270.0))
        use_thresh = min(hold_dist - 40.0, max(150.0, interact_r * 0.72))

        hx_hub, hy_hub = hero.get("x"), hero.get("y")
        door_tx = door.get("useX") if door.get("useX") is not None else door.get("x")
        door_ty = door.get("useY") if door.get("useY") is not None else door.get("y")
        door_hold_key = f"hub_door:{rname}:{door.get('id')}"
        door_arrived = (udist <= use_thresh) or (ms.arrived_hold_key == door_hold_key and udist <= hold_dist)

        if door_arrived:
            ms.arrived_hold_key = door_hold_key
            ms.hub_best_dist = udist
            ms.hub_progress_at = now
            ms.hub_unstuck_until = -1.0
            ms.hub_unstuck_count = 0
            ms.avoider.reset_window()
            ms.avoider.observe_pose(hx_hub, hy_hub, now, actively_navigating=False)
            slow_ok = _slow_interact_authorized(plan, rname, "door", door.get("id"), view=view, target_dist=udist, max_reach=hold_dist)
            if require_slow_interact and not slow_ok and not allow_interact_fallback:
                return {
                    "type": "stop",
                    "reason": "fast_arrived_wait_slow_interact",
                    "_arrivedTarget": {
                        "kind": "door",
                        "targetId": door.get("id"),
                        "room": rname,
                        "label": f"{rname}->{door.get('targetMap') or door.get('type') or 'door'}",
                    },
                }
            cooldown = 0.75 if rname == "Hub_Main" else 1.1
            if now - ms.last_use_at >= cooldown:
                ms.last_use_at = now
                return {
                    "type": "pad",
                    "moveX": 0.0,
                    "moveY": 0.0,
                    "tokens": ("interact",),
                    "seconds": 0.28,
                    "aimDeg": screen_angle_deg(udx, udy) if udist > 1.0 else hero.get("facing"),
                    "reason": "hub_use_prerun_door" if rname == "Hub_Main" else "hub_use_escape_door",
                    "_interactBy": "slow_brain" if slow_ok else "fallback",
                }
            if rname == "Hub_Main" and udist > 70.0:
                nx_d, ny_d = normalize_vec(udx, udy)
                return {
                    "type": "pad",
                    "moveX": nx_d * 0.55,
                    "moveY": ny_d * 0.55,
                    "tokens": (),
                    "seconds": 0.16,
                    "aimDeg": screen_angle_deg(udx, udy),
                    "reason": "hub_step_into_door",
                }
            return {"type": "stop", "reason": "hub_wait_door_transition"}

        if ms.arrived_hold_key == door_hold_key and udist > hold_dist:
            ms.arrived_hold_key = None

        nav_meta = {
            "key": f"hub:{rname}:{door.get('id')}",
            "label": f"{rname}->{door.get('targetMap') or door.get('type') or 'door'}",
            "x": door_tx,
            "y": door_ty,
            "dist": round(udist, 1),
        }
        if (
            allow_engine_nav
            and isinstance(hx_hub, (int, float))
            and isinstance(hy_hub, (int, float))
            and isinstance(door_tx, (int, float))
            and isinstance(door_ty, (int, float))
        ):
            final_reach = max(24.0, min(use_thresh - 8.0, udist - 12.0))
            return _build_nav_point_step(
                ms,
                float(hx_hub),
                float(hy_hub),
                float(door_tx),
                float(door_ty),
                now,
                final_reach=final_reach,
                reason="hub_run_to_prerun_nav" if rname == "Hub_Main" else "hub_run_to_escape_nav",
                target_key=f"hub:{rname}:{door.get('id')}",
                target_dist=udist,
                nav_meta=nav_meta,
            )
        ms.avoider.observe_pose(
            hx_hub, hy_hub, now,
            target_key=f"hub:{rname}:{door.get('id')}",
            target_dist=udist,
            actively_navigating=True,
        )
        nx, ny = normalize_vec(udx, udy)
        braking_door = udist < 240.0
        sx, sy, escaping, escape_started = ms.avoider.steer(
            hx_hub, hy_hub, nx, ny, now,
            target_x=door_tx,
            target_y=door_ty,
            nav_override=None if braking_door else unstuck_nav_override,
            allow_escape=True,
        )
        if escaping:
            ms.hub_unstuck_until = ms.avoider.escape_until
            ms.hub_unstuck_count = ms.avoider.escape_count
            # D108: Strictly forbid blind Dash in non-combat hub pathfinding/detour
            toks = ()
            return {
                "type": "pad",
                "moveX": sx,
                "moveY": sy,
                "tokens": toks,
                "seconds": 0.30,
                "aimDeg": screen_angle_deg(sx, sy),
                "reason": "hub_unstuck_detour",
                "_navTarget": nav_meta,
            }

        mag_d = max(0.35, min(0.65, (udist - 90.0) / 220.0)) if braking_door else 1.0
        return {
            "type": "pad",
            "moveX": sx * mag_d,
            "moveY": sy * mag_d,
            "tokens": (),
            "seconds": 0.14 if braking_door else 0.30,
            "aimDeg": screen_angle_deg(sx, sy),
            "reason": "hub_run_to_prerun" if rname == "Hub_Main" else "hub_run_to_escape",
            "_navTarget": nav_meta,
        }

    if room.get("hubLocal"):
        return _compute_hub_intent_step(
            view,
            plan,
            ms,
            now,
            hub_cfg=hub_cfg,
            preferred_ally_seat=preferred_ally_seat,
            resolved_target=resolved_hi_target,
            allow_engine_nav=allow_engine_nav,
        )

    boon_modal = modals.get("boon")
    if isinstance(boon_modal, dict) and boon_modal.get("options"):
        ms.avoider.reset_window()
        op_key = str(boon_modal.get("opportunity") or "boon")
        ms.boon_seen_at.setdefault(op_key, now)
        bd = plan.get("boonDecision")
        if isinstance(bd, dict) and (bd.get("opportunity") in (None, op_key)) and isinstance(bd.get("index"), int):
            dec_at = ms.boon_decision_seen_at.setdefault(op_key, now)
            if now - dec_at >= max(0.0, boon_preview_sec) and now - ms.last_boon_click_at >= 1.0:
                ms.last_boon_click_at = now
                return {
                    "type": "boon_choose",
                    "index": int(bd["index"]),
                    "name": bd.get("name"),
                    "opportunity": op_key,
                }
            return {"type": "stop", "reason": "boon_preview_pause"}
        if now - ms.boon_seen_at[op_key] >= 25.0 and now - ms.last_boon_click_at >= 1.0:
            ms.last_boon_click_at = now
            return {"type": "boon_choose", "index": 1, "name": boon_modal["options"][0].get("name"), "opportunity": op_key}
        return {"type": "stop", "reason": "waiting_slow_boon_decision"}

    if not hero or hero.get("alive") is False:
        return {"type": "stop", "reason": "hero_unavailable"}

    enemies = view.get("enemies") or []
    if enemies:
        ms.combat_regrouping = False
        ms.last_combat_enemy_seen_at = now
        ms.patrol_staged_pt = None
        ms.patrol_fallback_pt = None
        ms.avoider.patrol_target = None
        sp = stance_parameters(plan)
        stance = sp["stance"]
        tactic = plan.get("combatTactic") or {}
        use_cast = bool(tactic.get("useCast", True))
        use_special = bool(tactic.get("useSpecial", True))
        use_dash = bool(tactic.get("useDash", True))

        hx, hy = hero.get("x"), hero.get("y")
        if isinstance(hx, (int, float)) and isinstance(hy, (int, float)):
            if ms.anchor_x is None:
                ex0 = float(enemies[0].get("dx") or 0.0)
                ey0 = float(enemies[0].get("dy") or 0.0)
                ms.anchor_x = float(hx) + ex0 * 0.45
                ms.anchor_y = float(hy) + ey0 * 0.45

        target = enemies[0]
        wanted_key = fast_intent.get("targetKey")
        if wanted_key:
            for e in enemies:
                if e.get("key") == wanted_key:
                    target = e
                    break
        elif tactic.get("priorityTargets"):
            prios = set(tactic["priorityTargets"])
            for e in enemies:
                if e.get("type") in prios:
                    target = e
                    break

        dx = float(target.get("dx") or 0.0)
        dy = float(target.get("dy") or 0.0)
        dist = float(target.get("dist") or math.hypot(dx, dy))
        nx, ny = normalize_vec(dx, dy)
        aim_deg = screen_angle_deg(dx, dy) if dist > 1e-3 else hero.get("facing")
        ms.avoider.patrol_target = None

        if fast_intent.get("strafeSign") in (-1, 1):
            ms.strafe_sign = int(fast_intent["strafeSign"])
        elif now - ms.last_strafe_flip >= 2.2:
            ms.strafe_sign = -ms.strafe_sign
            ms.last_strafe_flip = now
        px, py = -ny * ms.strafe_sign, nx * ms.strafe_sign

        rep_x, rep_y = 0.0, 0.0
        crowded_count = 0
        for e in enemies[:8]:
            ed = float(e.get("dist") or 9999.0)
            edx = float(e.get("dx") or 0.0)
            edy = float(e.get("dy") or 0.0)
            if ed < 320.0 and ed > 1e-3:
                w = ((320.0 - ed) / 320.0) ** 1.5
                rep_x -= (edx / ed) * w
                rep_y -= (edy / ed) * w
                if ed <= sp["dodge_enemy_dist"] + 35.0:
                    crowded_count += 1

        projs = view.get("hostileProjectiles") or []
        close_proj = projs[0] if projs and float(projs[0].get("dist", 9999)) <= sp["dodge_proj_dist"] else None
        for pr in projs[:6]:
            pd = float(pr.get("dist") or 9999.0)
            if pd < sp["dodge_proj_dist"] and pd > 1e-3:
                pdx = float(pr.get("dx") or 0.0)
                pdy = float(pr.get("dy") or 0.0)
                rep_x += (-pdy / pd) * ms.strafe_sign * 1.4 - (pdx / pd) * 0.5
                rep_y += (pdx / pd) * ms.strafe_sign * 1.4 - (pdy / pd) * 0.5

        pull_x, pull_y = 0.0, 0.0
        if ms.anchor_x is not None and isinstance(hx, (int, float)) and isinstance(hy, (int, float)):
            adx, ady = ms.anchor_x - float(hx), ms.anchor_y - float(hy)
            adist = math.hypot(adx, ady)
            if adist > 420.0:
                pull_x, pull_y = (adx / adist) * 0.65, (ady / adist) * 0.65

        nearest_dist = float(enemies[0].get("dist") or 9999.0)
        hp_pct = hero.get("hpPct")
        low_hp = isinstance(hp_pct, (int, float)) and hp_pct < sp["retreat_hp"]
        plan_skill_early = str(sp.get("primary_skill") or "").strip().lower()
        is_melee_role = (sp["prefer_special"] < 0.5) and (
            stance == "high_dps" or (not use_special and plan_skill_early in ("attack", "primary", ""))
        )
        nc_combat = view.get("nearbyClearance") if isinstance(view.get("nearbyClearance"), dict) else None
        tx_tgt, ty_tgt = target.get("x"), target.get("y")
        proj_los_blocked = isinstance(nc_combat, dict) and (nc_combat.get("targetProjectileLos") is False)
        walk_los_field = nc_combat.get("targetWalkLos") if isinstance(nc_combat, dict) else None
        walk_los_blocked = (
            (walk_los_field is False)
            or (walk_los_field is None and proj_los_blocked)
            or (
                isinstance(hx, (int, float))
                and isinstance(hy, (int, float))
                and isinstance(tx_tgt, (int, float))
                and isinstance(ty_tgt, (int, float))
                and not ms.avoider.is_walk_segment_clear(hx, hy, tx_tgt, ty_tgt, check_endpoint=False, now=now)
            )
        )
        # Hero collision diameter is 64px (Units.sjson Size=64): outside direct melee contact overlap (>64px),
        # an intervening StopsUnits obstacle blocks melee engagement just as StopsProjectiles blocks ranged fire.
        target_path_blocked = (walk_los_blocked if is_melee_role else proj_los_blocked) and (dist > 64.0)

        cast_snare_dist = 265.0 if stance == "dodge_first" else 215.0
        has_active_threat = (
            (close_proj is not None)
            or ((not is_melee_role) and nearest_dist <= sp["dodge_enemy_dist"])
            or (crowded_count >= (3 if is_melee_role else 2))
            or low_hp
        )
        if (
            use_cast
            and (not (was_in_approach_nav and target_path_blocked))
            and (now - ms.last_cast_at >= sp["cast_cooldown"])
            and nearest_dist <= cast_snare_dist
        ):
            ms.last_cast_at = now
            if has_active_threat:
                ex_x, ex_y = normalize_vec(rep_x + px * 0.5 + pull_x, rep_y + py * 0.5 + pull_y)
                cast_mx, cast_my = ex_x * 0.45, ex_y * 0.45
            else:
                cast_mx, cast_my = 0.0, 0.0
            return {
                "type": "pad",
                "moveX": cast_mx,
                "moveY": cast_my,
                "tokens": ("cast",),
                "seconds": 0.16,
                "aimDeg": aim_deg,
                "reason": f"cast_snare_{stance}",
            }

        threat_dash = False
        gap_close_dash = False
        melee_proj_flank = False
        ranged_orbit_flank = False
        dash_x, dash_y = normalize_vec(rep_x + px * 0.75 + pull_x, rep_y + py * 0.75 + pull_y)
        if abs(dash_x) < 1e-3 and abs(dash_y) < 1e-3:
            dash_x, dash_y = normalize_vec(-nx * 0.7 + px * 0.7, -ny * 0.7 + py * 0.7)

        def _pick_open_orbit_flank(ref_dx: float, ref_dy: float, mode: str) -> tuple[float, float]:
            orb_px, orb_py = normalize_vec(-ref_dy * ms.strafe_sign, ref_dx * ms.strafe_sign)
            if abs(orb_px) < 1e-3 and abs(orb_py) < 1e-3:
                orb_px, orb_py = px, py
            if mode == "forward":
                ca = normalize_vec(orb_px + nx, orb_py + ny)
                cb = normalize_vec(-orb_px + nx, -orb_py + ny)
            elif mode == "outward":
                ca = normalize_vec(orb_px - nx, orb_py - ny)
                cb = normalize_vec(-orb_px - nx, -orb_py - ny)
            else:
                ca = (orb_px, orb_py)
                cb = (-orb_px, -orb_py)
            if ms.avoider.is_heading_blocked(ca[0], ca[1], hx, hy, now) and not ms.avoider.is_heading_blocked(
                cb[0], cb[1], hx, hy, now
            ):
                ms.strafe_sign = -ms.strafe_sign
                return cb
            return ca

        if use_dash and (now - ms.last_dash_at >= sp["dash_cooldown"]):
            if close_proj is not None:
                cp_dx = float(close_proj.get("dx") or dx)
                cp_dy = float(close_proj.get("dy") or dy)
                if is_melee_role and not low_hp:
                    melee_proj_flank = True
                    dash_x, dash_y = _pick_open_orbit_flank(cp_dx, cp_dy, "forward")
                elif (not is_melee_role) and not low_hp:
                    ranged_orbit_flank = True
                    dash_x, dash_y = _pick_open_orbit_flank(cp_dx, cp_dy, "tangent")
                threat_dash = True
            elif stance == "dodge_first" and (nearest_dist <= sp["dodge_enemy_dist"] or low_hp):
                if (not is_melee_role) and not low_hp:
                    ranged_orbit_flank = True
                    e0_dx = float(enemies[0].get("dx") or dx)
                    e0_dy = float(enemies[0].get("dy") or dy)
                    dash_x, dash_y = _pick_open_orbit_flank(e0_dx, e0_dy, "outward")
                threat_dash = True
            elif stance == "balanced" and (
                ((not is_melee_role) and nearest_dist <= sp["dodge_enemy_dist"])
                or crowded_count >= (3 if is_melee_role else 2)
                or low_hp
            ):
                if (not is_melee_role) and not low_hp:
                    ranged_orbit_flank = True
                    e0_dx = float(enemies[0].get("dx") or dx)
                    e0_dy = float(enemies[0].get("dy") or dy)
                    dash_x, dash_y = _pick_open_orbit_flank(e0_dx, e0_dy, "outward")
                threat_dash = True
            elif stance == "high_dps":
                if low_hp and nearest_dist <= sp["dodge_enemy_dist"]:
                    threat_dash = True
                elif (not allow_engine_nav) and (not target_path_blocked) and dist > 360.0:
                    dash_x, dash_y = nx, ny
                    threat_dash = True
                    gap_close_dash = True

        if threat_dash:
            if not gap_close_dash:
                dash_x, dash_y = ms.avoider.steer_combat_arena_vector(
                    hx, hy, dash_x, dash_y,
                    enemy_x=tx_tgt,
                    enemy_y=ty_tgt,
                )
                dash_x, dash_y, _, _ = ms.avoider.steer(
                    hx, hy, dash_x, dash_y, now,
                    nav_override=fast_nav_override,
                    allow_escape=True,
                )
            dash_toks = ms.avoider.filter_dash(hx, hy, dash_x, dash_y, ("dash",), now)
            if melee_proj_flank and (dash_x * nx + dash_y * ny) < 0.0:
                # Forward-hemisphere invariant (dot >= 0): never blink into the backward half-plane away from
                # a cornered melee target; short-sidestep without WeaponBlink.
                dash_toks = ()
            elif ranged_orbit_flank and (dash_x * nx + dash_y * ny) < 0.0 and target_path_blocked:
                # When an obstacle already blocks projectile LOS, never blink into the backward half-plane
                # behind the obstacle (which forces an immediate 180-deg walk-back); step tangentially instead.
                dash_toks = ()
            if gap_close_dash and "dash" not in dash_toks:
                # Never emit an un-routed stick pulse when gap-close blink is blocked; let A* approach route cleanly.
                threat_dash = False
            if threat_dash:
                ms.press_until = -1.0
                if not is_melee_role:
                    ms.in_combat_firing = True
                if isinstance(hx, (int, float)) and isinstance(hy, (int, float)):
                    ms.avoider.reset_window(float(hx), float(hy), now)
                if "dash" in dash_toks:
                    ms.last_dash_at = now
                    dash_aim = screen_angle_deg(dash_x, dash_y) if (abs(dash_x) > 1e-4 or abs(dash_y) > 1e-4) else aim_deg
                else:
                    ms.last_dash_at = max(ms.last_dash_at, now - sp["dash_cooldown"] + 0.35)
                    dash_aim = aim_deg
                return {
                    "type": "pad",
                    "moveX": dash_x,
                    "moveY": dash_y,
                    "tokens": dash_toks,
                    "seconds": 0.18,
                    "aimDeg": dash_aim,
                    "reason": f"dash_{stance}" if dash_toks else f"reposition_no_wall_dash_{stance}",
                }

        # Ranged spacing kite: pure-melee fighters engage in melee contact and only kite when low_hp.
        if low_hp or ((not is_melee_role) and nearest_dist < sp["keep_dist"] - 45.0):
            kx, ky = normalize_vec(rep_x * 1.15 + px * 0.75 + pull_x, rep_y * 1.15 + py * 0.75 + pull_y)
            if abs(kx) < 1e-3 and abs(ky) < 1e-3:
                kx, ky = normalize_vec(-nx * 0.75 + px * 0.65, -ny * 0.75 + py * 0.65)
            kx, ky = ms.avoider.steer_combat_arena_vector(
                hx, hy, kx, ky,
                enemy_x=tx_tgt,
                enemy_y=ty_tgt,
            )
            ms.avoider.observe_pose(hx, hy, now, target_key="combat:kite", actively_navigating=True)
            kx, ky, escaping, esc_started = ms.avoider.steer(
                hx, hy, kx, ky, now,
                nav_override=fast_nav_override,
                allow_escape=True,
            )
            toks_kite: tuple[str, ...] = ()
            if esc_started and use_dash and now - ms.last_dash_at >= sp["dash_cooldown"]:
                cand_toks = ms.avoider.filter_dash(hx, hy, kx, ky, ("dash",), now)
                if "dash" in cand_toks:
                    ms.last_dash_at = now
                    toks_kite = cand_toks
            elif use_special and now - ms.last_special_at >= sp["special_cooldown"] and dist <= 520.0:
                ms.last_special_at = now
                toks_kite = ("special",)
            kite_aim = (
                screen_angle_deg(kx, ky)
                if ("dash" in toks_kite and (abs(kx) > 1e-4 or abs(ky) > 1e-4))
                else aim_deg
            )
            return {
                "type": "pad",
                "moveX": 0.0 if ("special" in toks_kite and not has_active_threat) else kx,
                "moveY": 0.0 if ("special" in toks_kite and not has_active_threat) else ky,
                "tokens": toks_kite,
                "seconds": 0.20,
                "aimDeg": kite_aim,
                "reason": f"kite_escape_{stance}" if escaping else f"kite_{stance}",
            }

        post_defensive_blink = (not is_melee_role) and ((now - ms.last_dash_at) < 1.6)

        # D107: If required action path (unit-walk LOS for melee, projectile LOS for ranged) is blocked
        # by a rock/stump/pillar/pit, route monotonically around the obstacle at any distance > 64px body contact.
        if target_path_blocked:
            ms.in_combat_firing = False
            ranged_close_flank = (not is_melee_role) and (
                (dist <= float(sp["keep_dist"]) + 35.0) or post_defensive_blink
            )
            if (
                allow_engine_nav
                and (not ranged_close_flank)
                and isinstance(hx, (int, float))
                and isinstance(hy, (int, float))
                and isinstance(tx_tgt, (int, float))
                and isinstance(ty_tgt, (int, float))
            ):
                ms.in_approach_nav = True
                min_safe_reach = 64.0 if is_melee_role else (float(sp["dodge_enemy_dist"]) + 45.0)
                los_reach = max(min_safe_reach, min(float(sp["keep_dist"]), dist - 32.0))
                sub_lx, sub_ly, sub_lfin = ms.avoider.select_engine_nav_subgoal(
                    float(hx), float(hy), float(tx_tgt), float(ty_tgt), now
                )
                return {
                    "type": "nav_point",
                    "x": sub_lx,
                    "y": sub_ly,
                    "reach": round(los_reach if sub_lfin else 24.0, 1),
                    "continueToGoal": not sub_lfin,
                    "reason": f"clear_los_nav_{stance}",
                }
            if (
                is_melee_role
                and ms.avoider.static_loaded
                and isinstance(hx, (int, float))
                and isinstance(hy, (int, float))
                and isinstance(tx_tgt, (int, float))
                and isinstance(ty_tgt, (int, float))
            ):
                lx, ly, _, _ = ms.avoider.steer(
                    hx, hy, nx, ny, now,
                    target_x=tx_tgt,
                    target_y=ty_tgt,
                    nav_override=fast_nav_override,
                    allow_escape=True,
                )
            else:
                los_dir = ms.avoider.best_open_strafe_dir(dx, dy, now, strafe_sign=ms.strafe_sign)
                lx, ly = los_dir if los_dir is not None else (px, py)
                lx, ly, _, _ = ms.avoider.steer(hx, hy, lx, ly, now, nav_override=fast_nav_override, allow_escape=True)
            return {
                "type": "pad",
                "moveX": lx,
                "moveY": ly,
                "tokens": (),
                "seconds": 0.22,
                "aimDeg": screen_angle_deg(lx, ly),
                "reason": f"clear_los_{stance}",
            }

        # Hysteresis prevents WeaponStaffBall / SelfVelocity firing recoil (~38px) from bouncing
        # pad <-> nav_point during weapon windup/recovery while still entering approach immediately
        # when not yet engaged in planted firing.
        if was_in_approach_nav:
            approach_thresh = max(115.0, float(sp["attack_enter"]) - 22.0)
        elif ms.in_combat_firing or post_defensive_blink:
            approach_thresh = max(
                float(sp["attack_enter"]) + 52.0,
                (float(sp["dodge_enemy_dist"]) + 345.0) if post_defensive_blink else 0.0,
            )
        else:
            approach_thresh = float(sp["attack_enter"])
        if dist > approach_thresh:
            ms.in_combat_firing = False
            tx_t, ty_t = target.get("x"), target.get("y")
            if (
                allow_engine_nav
                and isinstance(hx, (int, float))
                and isinstance(hy, (int, float))
                and isinstance(tx_t, (int, float))
                and isinstance(ty_t, (int, float))
            ):
                ms.in_approach_nav = True
                engage_reach = max(95.0, min(float(sp["attack_enter"]) * 0.86, dist - 28.0))
                sub_x, sub_y, sub_fin = ms.avoider.select_engine_nav_subgoal(
                    float(hx), float(hy), float(tx_t), float(ty_t), now
                )
                return {
                    "type": "nav_point",
                    "x": sub_x,
                    "y": sub_y,
                    "reach": round(engage_reach if sub_fin else 24.0, 1),
                    "continueToGoal": not sub_fin,
                    "reason": f"approach_nav_{stance}",
                }
            # Direct obstacle-aware A* approach without artificial sideways strafe sway
            ax, ay = normalize_vec(nx + (rep_x * 0.35 if close_proj is not None else 0.0), ny + (rep_y * 0.35 if close_proj is not None else 0.0))
            ms.avoider.observe_pose(
                hx, hy, now,
                target_key=f"combat:{target.get('key')}",
                target_dist=dist,
                actively_navigating=True,
            )
            ax, ay, escaping, esc_started = ms.avoider.steer(
                hx, hy, ax, ay, now,
                target_x=tx_t,
                target_y=ty_t,
                nav_override=fast_nav_override,
                allow_escape=True,
            )
            toks_app: tuple[str, ...] = ()
            if esc_started and use_dash and now - ms.last_dash_at >= sp["dash_cooldown"]:
                cand_toks = ms.avoider.filter_dash(hx, hy, ax, ay, ("dash",), now)
                if "dash" in cand_toks:
                    ms.last_dash_at = now
                    toks_app = cand_toks
            app_aim = screen_angle_deg(ax, ay) if (abs(ax) > 1e-4 or abs(ay) > 1e-4) else aim_deg
            return {
                "type": "pad",
                "moveX": ax,
                "moveY": ay,
                "tokens": toks_app,
                "seconds": 0.24,
                "aimDeg": app_aim,
                "reason": f"approach_escape_{stance}" if escaping else f"approach_{stance}",
            }

        ms.in_combat_firing = True
        tokens_atk: tuple[str, ...] = ()
        if now >= ms.next_press and now >= ms.press_until:
            fast_atk = str(fast_intent.get("attackKind") or "").lower()
            plan_skill = str(sp.get("primary_skill") or "").lower()
            if plan_skill == "cast" and use_cast and (now - ms.last_cast_at >= sp["cast_cooldown"]) and dist <= 280.0:
                chosen_toks: tuple[str, ...] = ("cast",)
                ms.last_cast_at = now
                ms.swing_count += 1
            elif use_special and (now - ms.last_special_at >= sp["special_cooldown"]) and (
                plan_skill == "special"
                or dist > sp["melee_range"]
                or sp["prefer_special"] >= 0.8
                or fast_atk == "special"
                or (plan_skill not in ("attack", "primary") and ms.swing_count % 2 == 1)
            ):
                chosen_toks = ("special",)
                ms.last_special_at = now
                ms.swing_count += 1
            elif plan_skill == "special" and use_special and dist > sp["melee_range"]:
                # Ranged special-caster outside melee_range waits cleanly for special_cooldown rather than
                # whiffing a 160px melee staff swing into empty air (which triggers a +38px SelfVelocity
                # forward lunge across keep_dist-45 followed by an immediate backward kite step).
                chosen_toks = ()
            else:
                chosen_toks = ("attack",)
                ms.swing_count += 1
            ms.active_tokens = chosen_toks
            if chosen_toks:
                ms.press_until = now + sp["press_sec"]
                if "special" in chosen_toks:
                    ms.next_press = max(ms.press_until + sp["release_sec"], now + sp["special_cooldown"])
                else:
                    ms.next_press = ms.press_until + sp["release_sec"]
            tokens_atk = chosen_toks
        elif now >= ms.press_until:
            ms.active_tokens = ()

        # Threat-gated combat footwork: only sidestep when an incoming projectile or close threat exists;
        # otherwise plant feet during firing and glide inward off arena borders between shots.
        if has_active_threat and close_proj is not None:
            mx, my = normalize_vec(px * 0.75 + rep_x * 0.8, py * 0.75 + rep_y * 0.8)
            mx, my = ms.avoider.steer_combat_arena_vector(
                hx, hy, mx, my,
                enemy_x=target.get("x"),
                enemy_y=target.get("y"),
            )
            mx, my = mx * 0.65, my * 0.65
        elif stance == "high_dps" and dist > 130.0:
            if (
                not isinstance(hx, (int, float))
                or not isinstance(hy, (int, float))
                or ms.avoider.is_walk_segment_clear(
                    float(hx),
                    float(hy),
                    float(hx) + nx * 64.0,
                    float(hy) + ny * 64.0,
                    check_endpoint=True,
                    now=now,
                )
            ):
                mx, my = nx * 0.42, ny * 0.42
            else:
                mx, my = 0.0, 0.0
        else:
            mx, my = 0.0, 0.0
            if not tokens_atk:
                ex_in, ey_in = ms.avoider.arena_edge_escape_vector(
                    hx, hy,
                    enemy_x=target.get("x"),
                    enemy_y=target.get("y"),
                )
                if abs(ex_in) > 1e-4 or abs(ey_in) > 1e-4:
                    mx, my = ex_in * 0.65, ey_in * 0.65
        return {
            "type": "pad",
            "moveX": mx,
            "moveY": my,
            "tokens": tokens_atk,
            "seconds": 0.18,
            "aimDeg": aim_deg,
            "reason": f"attack_{stance}",
        }

    if (not enemies) and is_dungeon_noncombat and nav_room_matches:
        explicit_dungeon_stay = (
            hub_intent_mode == "stay"
            and bool(hub_intent)
            and hub_intent.get("room") == rname_pre
            and hub_intent.get("reason") not in ("interact_dispatched", "room_change_reset")
        )
        if hub_intent_mode in ("follow_ally", "goto_target", "interact", "explore", "attack_target") or explicit_dungeon_stay:
            return _compute_hub_intent_step(
                view,
                plan,
                ms,
                now,
                hub_cfg=hub_cfg,
                preferred_ally_seat=preferred_ally_seat,
                resolved_target=resolved_hi_target,
                allow_engine_nav=allow_engine_nav,
            )

    rewards = (
        []
        if skip_rewards
        else [r for r in (view.get("rewards") or []) if r.get("interactable", True) and r.get("state") in (None, "present")]
    )
    if rewards:
        rew = rewards[0]
        rdx = float(rew.get("dx") or 0.0)
        rdy = float(rew.get("dy") or 0.0)
        rdist = float(rew.get("dist") or math.hypot(rdx, rdy))
        rname_cur = str(room.get("name") or "")
        rew_hold_key = f"reward:{rname_cur}:{rew.get('key') or rew.get('id') or rew.get('type')}"
        # D107b Arrival Hysteresis: arrive at <= 145px, and once holding for SlowBrain interact,
        # remain strictly stopped as long as still <= IN_REACH_DIST (180px) — zero orb spinning!
        rew_arrived = (rdist <= 145.0) or (ms.arrived_hold_key == rew_hold_key and rdist <= IN_REACH_DIST)
        if rew_arrived:
            ms.arrived_hold_key = rew_hold_key
            ms.rew_best_dist = rdist
            ms.rew_progress_at = now
            ms.avoider.reset_window()
            ms.avoider.observe_pose(hero.get("x"), hero.get("y"), now, actively_navigating=False)
            slow_ok = _slow_interact_authorized(plan, rname_cur, "reward", rew.get("key") or rew.get("id"), view=view, target_dist=rdist)
            if require_slow_interact and not slow_ok and not allow_interact_fallback:
                return {
                    "type": "stop",
                    "reason": "fast_arrived_wait_slow_interact",
                    "_arrivedTarget": {
                        "kind": "reward",
                        "targetId": rew.get("key") or rew.get("id"),
                        "room": rname_cur,
                        "label": f"reward:{rew.get('type')}",
                    },
                }
            if now - ms.last_use_at >= 0.45:
                ms.last_use_at = now
                return {
                    "type": "pad",
                    "moveX": 0.0,
                    "moveY": 0.0,
                    "tokens": ("interact",),
                    "seconds": 0.25,
                    "reason": "use_reward",
                    "_interactBy": "slow_brain" if slow_ok else "fallback",
                }
            return {"type": "stop", "reason": "wait_reward_open"}
        if ms.arrived_hold_key == rew_hold_key and rdist > IN_REACH_DIST:
            ms.arrived_hold_key = None
        rew_meta = {
            "key": f"reward:{rew.get('key') or rew.get('type')}",
            "label": f"reward:{rew.get('type')}",
            "x": rew.get("x"),
            "y": rew.get("y"),
            "dist": round(rdist, 1),
        }
        hx_r, hy_r = hero.get("x"), hero.get("y")
        rew_tx, rew_ty = rew.get("x"), rew.get("y")
        if (
            allow_engine_nav
            and isinstance(hx_r, (int, float))
            and isinstance(hy_r, (int, float))
            and isinstance(rew_tx, (int, float))
            and isinstance(rew_ty, (int, float))
        ):
            rew_reach = max(24.0, min(120.0, rdist - 12.0))
            return _build_nav_point_step(
                ms,
                float(hx_r),
                float(hy_r),
                float(rew_tx),
                float(rew_ty),
                now,
                final_reach=rew_reach,
                reason="approach_reward_nav",
                target_key=f"reward:{rew.get('key') or rew.get('type')}",
                target_dist=rdist,
                nav_meta=rew_meta,
            )
        ms.avoider.observe_pose(
            hero.get("x"), hero.get("y"), now,
            target_key=f"reward:{rew.get('key') or rew.get('type')}",
            target_dist=rdist,
            actively_navigating=True,
        )
        nx, ny = normalize_vec(rdx, rdy)
        braking_rew = rdist < 240.0
        sx, sy, escaping, esc_started = ms.avoider.steer(
            hero.get("x"), hero.get("y"), nx, ny, now,
            target_x=rew.get("x"),
            target_y=rew.get("y"),
            nav_override=None if braking_rew else unstuck_nav_override,
            allow_escape=True,
        )
        if escaping:
            ms.rew_unstuck_until = ms.avoider.escape_until
            ms.rew_unstuck_count = ms.avoider.escape_count
            # D108: Strictly forbid blind Dash in non-combat reward pathfinding/detour
            toks_rew: tuple[str, ...] = ()
            return {
                "type": "pad",
                "moveX": sx,
                "moveY": sy,
                "tokens": toks_rew,
                "seconds": 0.28,
                "aimDeg": screen_angle_deg(sx, sy),
                "reason": "approach_reward_detour",
                "_navTarget": rew_meta,
            }
        # D107b Arrival Braking (<240px): attenuated stick magnitude (0.35..0.65) + short 0.14s pulse -> zero overshoot
        mag_r = max(0.35, min(0.65, (rdist - 90.0) / 220.0)) if braking_rew else 1.0
        return {
            "type": "pad",
            "moveX": sx * mag_r,
            "moveY": sy * mag_r,
            "tokens": (),
            "seconds": 0.14 if braking_rew else 0.28,
            "aimDeg": screen_angle_deg(sx, sy),
            "reason": "approach_reward",
            "_navTarget": rew_meta,
        }

    shop_dec = plan.get("shopDecision")
    shop_items = [s for s in (view.get("shopItems") or []) if s.get("interactable", True)]
    if isinstance(shop_dec, dict) and shop_dec.get("action") == "buy" and shop_items:
        target_shop = shop_items[0]
        wanted_item = shop_dec.get("item")
        for s in shop_items:
            if wanted_item and (s.get("type") == wanted_item or str(s.get("id")) == str(wanted_item)):
                target_shop = s
                break
        sdx = float(target_shop.get("dx") or 0.0)
        sdy = float(target_shop.get("dy") or 0.0)
        sdist = float(target_shop.get("dist") or math.hypot(sdx, sdy))
        shop_hold_key = f"shop:{room.get('name') or ''}:{target_shop.get('id') or target_shop.get('type')}"
        shop_arrived = (sdist <= 145.0) or (ms.arrived_hold_key == shop_hold_key and sdist <= IN_REACH_DIST)
        if shop_arrived:
            ms.arrived_hold_key = shop_hold_key
            ms.avoider.reset_window()
            if now - ms.last_use_at >= 0.55:
                ms.last_use_at = now
                return {"type": "pad", "moveX": 0.0, "moveY": 0.0, "tokens": ("interact",), "seconds": 0.25, "reason": "buy_shop_item"}
            return {"type": "stop", "reason": "wait_shop_buy"}
        if ms.arrived_hold_key == shop_hold_key and sdist > IN_REACH_DIST:
            ms.arrived_hold_key = None
        hx_s, hy_s = hero.get("x"), hero.get("y")
        shop_tx = target_shop.get("useX") if isinstance(target_shop.get("useX"), (int, float)) else target_shop.get("x")
        shop_ty = target_shop.get("useY") if isinstance(target_shop.get("useY"), (int, float)) else target_shop.get("y")
        if (
            allow_engine_nav
            and isinstance(hx_s, (int, float))
            and isinstance(hy_s, (int, float))
            and isinstance(shop_tx, (int, float))
            and isinstance(shop_ty, (int, float))
        ):
            shop_reach = max(24.0, min(120.0, sdist - 12.0))
            return _build_nav_point_step(
                ms,
                float(hx_s),
                float(hy_s),
                float(shop_tx),
                float(shop_ty),
                now,
                final_reach=shop_reach,
                reason="approach_shop_nav",
                target_key=shop_hold_key,
                target_dist=sdist,
                nav_meta={
                    "key": shop_hold_key,
                    "label": str(target_shop.get("displayName") or target_shop.get("type") or "shop"),
                    "x": shop_tx,
                    "y": shop_ty,
                    "dist": round(sdist, 1),
                },
            )
        nx, ny = normalize_vec(sdx, sdy)
        braking_shop = sdist < 240.0
        sx, sy, escaping, esc_started = ms.avoider.steer(
            hero.get("x"), hero.get("y"), nx, ny, now,
            target_x=target_shop.get("x"),
            target_y=target_shop.get("y"),
            nav_override=None if braking_shop else unstuck_nav_override,
            allow_escape=True,
        )
        toks_shop: tuple[str, ...] = ()
        if escaping and esc_started and now - ms.last_dash_at >= 0.65:
            cand_toks = ms.avoider.filter_dash(hero.get("x"), hero.get("y"), sx, sy, ("dash",), now)
            if "dash" in cand_toks:
                ms.last_dash_at = now
                toks_shop = cand_toks
        mag_s = max(0.35, min(0.65, (sdist - 90.0) / 220.0)) if (braking_shop and not escaping) else 1.0
        return {
            "type": "pad",
            "moveX": sx * mag_s,
            "moveY": sy * mag_s,
            "tokens": toks_shop,
            "seconds": 0.14 if (braking_shop and not escaping) else 0.28,
            "aimDeg": screen_angle_deg(sx, sy),
            "reason": "approach_shop_detour" if escaping else "approach_shop",
        }

    door_dec = plan.get("doorDecision")
    unlocked_doors = [d for d in (view.get("doors") or []) if d.get("interactable")]
    if isinstance(door_dec, dict) and door_dec.get("doorId") and unlocked_doors and fast_intent.get("intent") == "vote_door":
        return {"type": "door_vote", "op": "start", "doorId": int(door_dec["doorId"])}

    # D107: Execute FastBrain `steer_dir`/`navigate_to` or SlowBrain `directFast.exploreDirection` in non-hub rooms
    # when enemies/rewards are not yet inside viewport (guided smoothly by 8-direction nearbyClearance radar).
    if not room.get("hubLocal") and not hero.get("blocked") and not modals.get("boon"):
        hx_e, hy_e = hero.get("x"), hero.get("y")
        df_e = plan.get("directFast") if isinstance(plan.get("directFast"), dict) else {}
        cur_rn_e = room.get("name")
        exp_dir_s = (
            str(df_e.get("exploreDirection") or df_e.get("direction") or "").strip().lower()
            if df_e.get("room") in (None, cur_rn_e)
            else ""
        )
        ov_vec = ms.avoider.resolve_nav_override(fast_nav_override, hx_e, hy_e, now)
        des_ex, des_ey = 0.0, 0.0
        if ov_vec is not None:
            des_ex, des_ey = ov_vec[0], ov_vec[1]
        elif exp_dir_s in DIRECTION_HEADING_DEG:
            rad_e = math.radians(DIRECTION_HEADING_DEG[exp_dir_s])
            des_ex, des_ey = math.cos(rad_e), math.sin(rad_e)
        ally_e = view.get("ally")
        in_active_combat_room = bool(room.get("encounterActive") or room.get("inCombat"))
        if (
            allow_engine_nav
            and in_active_combat_room
            and isinstance(hx_e, (int, float))
            and isinstance(hy_e, (int, float))
        ):
            ally_dist_e = float(ally_e.get("dist") or 0.0) if isinstance(ally_e, dict) else 0.0
            if isinstance(ally_e, dict) and ally_e.get("alive") is not False and ally_e.get("action"):
                if ally_dist_e > 380.0:
                    ms.combat_regrouping = True
                elif ally_dist_e <= 210.0:
                    ms.combat_regrouping = False
            else:
                ms.combat_regrouping = False
            if (
                ms.combat_regrouping
                and isinstance(ally_e, dict)
                and isinstance(ally_e.get("x"), (int, float))
                and isinstance(ally_e.get("y"), (int, float))
            ):
                ms.patrol_staged_pt = None
                sub_ax, sub_ay, sub_afin = ms.avoider.select_engine_nav_subgoal(
                    float(hx_e), float(hy_e), float(ally_e["x"]), float(ally_e["y"]), now
                )
                return {
                    "type": "nav_point",
                    "x": sub_ax,
                    "y": sub_ay,
                    "reach": 175.0 if sub_afin else 24.0,
                    "continueToGoal": not sub_afin,
                    "reason": "combat_regroup_ally_nav",
                }
            # Hold poised right after clearing a wave / killing the last enemy so heroes neither
            # whip 180 deg backward during 1-2s wave-spawn gaps nor jerk away right before room clear.
            if ms.last_combat_enemy_seen_at > 0.0 and (now - ms.last_combat_enemy_seen_at) < 1.35:
                ms.avoider.reset_window()
                ms.avoider.observe_pose(hx_e, hy_e, now, actively_navigating=False)
                return {"type": "stop", "reason": "combat_wave_settle"}
            seat_bias = int(hero.get("seat") or 1) - 1
            patrol_pt = ms.avoider.select_arena_patrol_point(
                float(hx_e),
                float(hy_e),
                waypoint_index=seat_bias + int(now / 6.0) * 2,
                now=now,
            )
            if patrol_pt is None and (abs(des_ex) > 1e-4 or abs(des_ey) > 1e-4):
                patrol_pt = ms.avoider._pick_static_explore_target(float(hx_e), float(hy_e), des_ex, des_ey)
            if patrol_pt is None:
                if ms.patrol_fallback_pt is not None and (now - ms.patrol_fallback_at) < 8.0:
                    patrol_pt = ms.patrol_fallback_pt
                else:
                    sweep_angles = (45.0, 135.0, 225.0, 315.0, 90.0, 270.0)
                    ang_rad = math.radians(sweep_angles[(int(now / 6.0) + seat_bias * 2) % len(sweep_angles)])
                    sx_p, sy_p, _, _ = ms.avoider.steer(
                        hx_e, hy_e, math.cos(ang_rad), -math.sin(ang_rad), now, allow_escape=True
                    )
                    patrol_pt = (round(float(hx_e) + sx_p * 340.0, 1), round(float(hy_e) + sy_p * 340.0, 1))
                    ms.patrol_fallback_pt = patrol_pt
                    ms.patrol_fallback_at = now
            pdist = math.hypot(float(hx_e) - patrol_pt[0], float(hy_e) - patrol_pt[1])
            already_staged = (
                ms.patrol_staged_pt is not None
                and math.hypot(ms.patrol_staged_pt[0] - patrol_pt[0], ms.patrol_staged_pt[1] - patrol_pt[1]) <= 45.0
                and pdist <= 185.0
            )
            if pdist <= 135.0 or already_staged:
                ms.patrol_staged_pt = patrol_pt
                ms.avoider.reset_window()
                ms.avoider.observe_pose(hx_e, hy_e, now, actively_navigating=False)
                return {"type": "stop", "reason": "arena_patrol_staged"}
            ms.patrol_staged_pt = None
            sub_px, sub_py, sub_pfin = ms.avoider.select_engine_nav_subgoal(
                float(hx_e), float(hy_e), patrol_pt[0], patrol_pt[1], now
            )
            return {
                "type": "nav_point",
                "x": sub_px,
                "y": sub_py,
                "reach": 115.0 if sub_pfin else 24.0,
                "continueToGoal": not sub_pfin,
                "reason": "arena_patrol_nav",
            }
        if abs(des_ex) > 1e-4 or abs(des_ey) > 1e-4:
            if allow_engine_nav and isinstance(hx_e, (int, float)) and isinstance(hy_e, (int, float)):
                exp_pt = ms.avoider._pick_static_explore_target(float(hx_e), float(hy_e), des_ex, des_ey)
                if exp_pt is None:
                    sx_e, sy_e, _, _ = ms.avoider.steer(
                        hx_e, hy_e, des_ex, des_ey, now,
                        nav_override=fast_nav_override,
                        allow_escape=True,
                    )
                    exp_pt = (round(float(hx_e) + sx_e * 380.0, 1), round(float(hy_e) + sy_e * 380.0, 1))
                return _build_nav_point_step(
                    ms,
                    float(hx_e),
                    float(hy_e),
                    exp_pt[0],
                    exp_pt[1],
                    now,
                    final_reach=120.0,
                    reason="explore_room_nav",
                    target_key="dungeon:explore",
                )
            ms.avoider.observe_pose(hx_e, hy_e, now, target_key="dungeon:explore", actively_navigating=True)
            sx, sy, escaping, _ = ms.avoider.steer(
                hx_e, hy_e, des_ex, des_ey, now,
                nav_override=fast_nav_override,
                allow_escape=True,
            )
            return {
                "type": "pad",
                "moveX": sx,
                "moveY": sy,
                "tokens": (),
                "seconds": 0.26,
                "aimDeg": screen_angle_deg(sx, sy),
                "reason": "explore_room_detour" if escaping else "explore_room",
            }
        # In active coop combat with no enemies yet inside own viewport, regroup smoothly toward ally
        if (
            in_active_combat_room
            and isinstance(ally_e, dict)
            and ally_e.get("alive") is not False
            and float(ally_e.get("dist") or 0.0) > 260.0
        ):
            adx, ady = normalize_vec(float(ally_e.get("dx") or 0.0), float(ally_e.get("dy") or 0.0))
            if abs(adx) > 1e-4 or abs(ady) > 1e-4:
                ms.avoider.observe_pose(hx_e, hy_e, now, target_key="dungeon:ally_regroup", actively_navigating=True)
                sx, sy, escaping, _ = ms.avoider.steer(hx_e, hy_e, adx, ady, now, allow_escape=True)
                return {
                    "type": "pad",
                    "moveX": sx,
                    "moveY": sy,
                    "tokens": (),
                    "seconds": 0.26,
                    "aimDeg": screen_angle_deg(sx, sy),
                    "reason": "combat_regroup_ally_detour" if escaping else "combat_regroup_ally",
                }

    return {"type": "stop", "reason": "idle"}
