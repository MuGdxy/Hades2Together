"""Pure-player dungeon & combat action executors for the H2T resident player daemon (D094).

Provides high-level event-driven pure-player primitives so MCP/CLI agents can
enter doors (with co-op gather/exit-vote synchronization), claim rewards
(automatically advancing shared Olympian greeting dialogue into BoonMenu),
choose boons, and fight multi-wave encounters at 20 Hz without LLM turn-gap freezes.
"""

from __future__ import annotations

import json
import math
from pathlib import Path
import time
from typing import Any, Callable

import blackboard as bb
import cli
import motor_control as mc


def is_dialogue_active(ui: dict[str, Any]) -> tuple[bool, dict[str, Any]]:
    dlg = ui.get("dialogue")
    if not isinstance(dlg, dict):
        return False, {}
    active = bool(dlg.get("active"))
    if not active and not dlg.get("text") and not dlg.get("waitingFor"):
        return False, dlg
    if dlg.get("active") is False:
        return False, dlg
    return True, dlg


def has_unread_teammate_chat(profile_dir: Path, chat_cursor: int, eff_seat: int) -> bool:
    rx_path = profile_dir / "party-voice-rx.jsonl"
    if not rx_path.is_file():
        return False
    try:
        raw_lines = rx_path.read_text(encoding="utf-8", errors="replace").splitlines()
    except OSError:
        return False
    cursor = int(chat_cursor)
    if len(raw_lines) <= cursor:
        return False
    for raw in raw_lines[cursor:]:
        s = raw.strip()
        if not s:
            continue
        try:
            d = json.loads(s)
        except ValueError:
            continue
        if isinstance(d, dict) and d.get("kind") == "final" and str(d.get("seat")) != str(eff_seat):
            return True
    return False


def drain_active_dialogue(
    client: Any,
    *,
    line_dwell_sec: float = 0.65,
    default_choice: int = 1,
    max_pages: int = 25,
) -> list[dict[str, Any]]:
    """Advance any currently open shared/local dialogue cleanly and return recorded pages."""
    pages: list[dict[str, Any]] = []
    dwell = max(0.0, min(3.0, float(line_dwell_sec)))
    last_recorded_sig: tuple[str, str] | None = None
    for step_idx in range(max(1, int(max_pages))):
        ui_now = client.inspect_ui()
        active, dlg = is_dialogue_active(ui_now)
        if not active:
            break
        spk = str(dlg.get("speakerDisplayName") or dlg.get("speaker") or "-")
        txt = str(dlg.get("text") or dlg.get("textKey") or "")
        wfor = str(dlg.get("waitingFor") or "active")
        choices = dlg.get("choices") if isinstance(dlg.get("choices"), list) else []
        sig = (spk, txt)
        if txt and sig != last_recorded_sig:
            pages.append(
                {
                    "page": len(pages) + 1,
                    "speaker": spk,
                    "text": txt,
                    "waitingFor": wfor,
                    "set": dlg.get("textLinesName"),
                }
            )
            last_recorded_sig = sig
            if dwell > 0:
                time.sleep(dwell)
        elif dwell > 0 and step_idx > 0:
            time.sleep(min(0.15, dwell))

        # Re-check in case co-op partner already advanced this line during dwell
        ui_chk = client.inspect_ui()
        act_chk, dlg_chk = is_dialogue_active(ui_chk)
        if not act_chk:
            break
        sig_chk = (
            str(dlg_chk.get("speakerDisplayName") or dlg_chk.get("speaker") or "-"),
            str(dlg_chk.get("text") or dlg_chk.get("textKey") or ""),
        )
        if sig_chk != sig and sig_chk[1]:
            continue

        try:
            if wfor == "choice" or choices:
                client.talk("choose", k=int(default_choice), timeout=1.2)
            else:
                client.talk("advance", timeout=1.2)
        except Exception:
            pass

        t_trans = time.monotonic() + 0.45
        while time.monotonic() < t_trans:
            time.sleep(0.03)
            ui_after = client.inspect_ui()
            act_after, dlg_after = is_dialogue_active(ui_after)
            if not act_after:
                break
            sig_after = (
                str(dlg_after.get("speakerDisplayName") or dlg_after.get("speaker") or "-"),
                str(dlg_after.get("text") or dlg_after.get("textKey") or ""),
            )
            if sig_after != sig and sig_after[1]:
                break
    return pages


def execute_boon_choose(
    client: Any,
    *,
    choice: str | int,
    opportunity: str | None = None,
    wait_close_sec: float = 1.6,
    briefing_fn: Callable[[], str | None] | None = None,
) -> dict[str, Any]:
    """Choose a boon option on an open BoonMenu (or fallback choice screen), wait for close, and return [Briefing]."""
    s_choice = str(choice).strip()
    res = client.boon_choose(s_choice, opportunity=opportunity)
    if not res.get("ok"):
        ui_cur = client.inspect_ui()
        open_scrs = [str(s) for s in (ui_cur.get("activeScreens") or [])]
        if open_scrs and "BoonMenu" not in open_scrs:
            tgt = f"#{s_choice}" if s_choice.isdigit() else s_choice
            res = client.screen_click(tgt, screen_name=open_scrs[-1])
    t0 = time.monotonic()
    deadline = t0 + max(0.1, float(wait_close_sec))
    closed = False
    while time.monotonic() < deadline:
        ui_after = client.inspect_ui()
        has_boon = isinstance(ui_after.get("boon"), dict) and bool(ui_after["boon"].get("options"))
        if not has_boon:
            closed = True
            break
        time.sleep(0.03)
    view_end = client.observe(capture=False)
    room_end = view_end.get("room") if isinstance(view_end.get("room"), dict) else {}
    out: dict[str, Any] = {
        **res,
        "chosen": s_choice,
        "menuClosed": closed,
        "waitCloseMs": round((time.monotonic() - t0) * 1000.0, 1),
        "room": room_end.get("name"),
        "exitsUnlocked": bool(room_end.get("exitsUnlocked")),
    }
    if briefing_fn is not None:
        brief = briefing_fn()
        if brief:
            out["briefing"] = brief
    return out


def execute_claim_reward(
    client: Any,
    *,
    target_id: int | None = None,
    name: str | None = None,
    reach: float = 125.0,
    timeout: float = 18.0,
    line_dwell_sec: float = 0.65,
    briefing_fn: Callable[[], str | None] | None = None,
) -> dict[str, Any]:
    """Walk to a dropped room reward, press Use, auto-advance Olympian greeting dialogue, and wait for BoonMenu or pickup."""
    def _attach_brief(payload: dict[str, Any]) -> dict[str, Any]:
        if briefing_fn is not None:
            brief = briefing_fn()
            if brief:
                payload["briefing"] = brief
        return payload

    pages: list[dict[str, Any]] = []
    ui0 = client.inspect_ui()
    if is_dialogue_active(ui0)[0]:
        pages.extend(drain_active_dialogue(client, line_dwell_sec=line_dwell_sec))
        ui0 = client.inspect_ui()
    if isinstance(ui0.get("boon"), dict) and ui0["boon"].get("options"):
        return _attach_brief(
            {
                "ok": True,
                "outcome": "boon_menu_open",
                "transcript": pages,
                "uiSummary": cli.format_ui_text(ui0),
            }
        )

    def _present_rewards(view_doc: dict[str, Any]) -> list[dict[str, Any]]:
        items = cli.extract_unified_interactables(view_doc)
        out_r: list[dict[str, Any]] = []
        for it in items:
            if not isinstance(it, dict) or str(it.get("kind") or "").lower() != "reward":
                continue
            if it.get("interactable") is False or it.get("state") not in (None, "present"):
                continue
            out_r.append(it)
        return out_r

    view0 = client.observe(capture=False)
    room0_rew = view0.get("room") if isinstance(view0.get("room"), dict) else {}
    start_rew_room = str(room0_rew.get("name") or "")
    start_rew_inst = room0_rew.get("inst")
    rews0 = _present_rewards(view0)
    if not rews0:
        return _attach_brief(
            {
                "ok": True,
                "outcome": "no_reward_present",
                "transcript": pages,
                "exitsUnlocked": bool(room0_rew.get("exitsUnlocked")),
            }
        )

    chosen_rew = rews0[0]
    if target_id is not None:
        for r in rews0:
            if r.get("id") == int(target_id):
                chosen_rew = r
                break
    elif name:
        needle = name.strip().lower()
        for r in rews0:
            hay = " ".join(str(r.get(k) or "") for k in ("type", "displayName", "useText", "key")).lower()
            if needle in hay:
                chosen_rew = r
                break

    eff_tid = int(target_id) if target_id is not None else None
    eff_name = name or (str(chosen_rew.get("type") or "").strip() or None)
    nav_res = client.navigate_to(
        target_id=eff_tid,
        name=eff_name if eff_tid is None else None,
        kind="reward",
        reach=float(reach),
        timeout=float(timeout),
        step_sec=0.06,
    )
    ui_mid = client.inspect_ui()
    if is_dialogue_active(ui_mid)[0]:
        pages.extend(drain_active_dialogue(client, line_dwell_sec=line_dwell_sec))
        if not nav_res.get("ok") and _present_rewards(client.observe(capture=False)):
            nav_res = client.navigate_to(
                target_id=eff_tid,
                name=eff_name if eff_tid is None else None,
                kind="reward",
                reach=float(reach),
                timeout=max(6.0, float(timeout) * 0.5),
                step_sec=0.06,
            )

    if not nav_res.get("ok"):
        ui_chk = client.inspect_ui()
        if isinstance(ui_chk.get("boon"), dict) and ui_chk["boon"].get("options"):
            return _attach_brief(
                {
                    "ok": True,
                    "outcome": "boon_menu_open",
                    "navigation": nav_res,
                    "transcript": pages,
                    "uiSummary": cli.format_ui_text(ui_chk),
                }
            )
        if not _present_rewards(client.observe(capture=False)):
            return _attach_brief(
                {
                    "ok": True,
                    "outcome": "picked_up",
                    "navigation": nav_res,
                    "transcript": pages,
                }
            )
        return {"ok": False, "stage": "navigate", "navigation": nav_res}

    initial_count = len(rews0)
    client.use(seconds=0.25)
    last_use_at = time.monotonic()
    deadline = last_use_at + 4.5
    re_used_after_dlg = False
    while time.monotonic() < deadline:
        ui_cur = client.inspect_ui()
        if is_dialogue_active(ui_cur)[0]:
            pages.extend(drain_active_dialogue(client, line_dwell_sec=line_dwell_sec))
            deadline = max(deadline, time.monotonic() + 2.4)
            continue
        if isinstance(ui_cur.get("boon"), dict) and ui_cur["boon"].get("options"):
            return _attach_brief(
                {
                    "ok": True,
                    "outcome": "boon_menu_open",
                    "navigation": nav_res,
                    "transcript": pages,
                    "uiSummary": cli.format_ui_text(ui_cur),
                }
            )
        open_scrs = [str(s) for s in (ui_cur.get("activeScreens") or [])]
        if open_scrs:
            return _attach_brief(
                {
                    "ok": True,
                    "outcome": "choice_screen_open",
                    "screen": open_scrs[-1],
                    "navigation": nav_res,
                    "transcript": pages,
                    "uiSummary": cli.format_ui_text(ui_cur),
                }
            )

        view_cur = client.observe(capture=False)
        rm_chk = view_cur.get("room") if isinstance(view_cur.get("room"), dict) else {}
        if (
            (start_rew_room and rm_chk.get("name") and str(rm_chk.get("name")) != start_rew_room)
            or (start_rew_inst is not None and rm_chk.get("inst") is not None and rm_chk.get("inst") != start_rew_inst)
        ):
            client.stop()
            return _attach_brief({"ok": False, "stage": "room_changed", "fromRoom": start_rew_room, "toRoom": rm_chk.get("name")})
        rews_cur = _present_rewards(view_cur)
        if eff_tid is not None:
            still_there = any(r.get("id") == eff_tid for r in rews_cur)
        elif eff_name:
            still_there = any(str(r.get("type") or "").lower() == eff_name.lower() for r in rews_cur) and len(rews_cur) >= initial_count
        else:
            still_there = len(rews_cur) >= initial_count and len(rews_cur) > 0
        if not still_there:
            room_cur = view_cur.get("room") if isinstance(view_cur.get("room"), dict) else {}
            return _attach_brief(
                {
                    "ok": True,
                    "outcome": "picked_up",
                    "rewardType": chosen_rew.get("type"),
                    "navigation": nav_res,
                    "transcript": pages,
                    "exitsUnlocked": bool(room_cur.get("exitsUnlocked")),
                }
            )

        now_m = time.monotonic()
        if ((pages and not re_used_after_dlg) or (now_m - last_use_at >= 1.1)) and (now_m - last_use_at >= 0.45):
            client.use(seconds=0.25)
            last_use_at = now_m
            if pages:
                re_used_after_dlg = True
        time.sleep(0.04)

    ui_fin = client.inspect_ui()
    view_fin = client.observe(capture=False)
    room_fin = view_fin.get("room") if isinstance(view_fin.get("room"), dict) else {}
    return _attach_brief(
        {
            "ok": False,
            "stage": "wait_reward_effect",
            "navigation": nav_res,
            "transcript": pages,
            "uiSummary": cli.format_ui_text(ui_fin),
            "exitsUnlocked": bool(room_fin.get("exitsUnlocked")),
        }
    )


def execute_enter_door(
    client: Any,
    *,
    target_id: int | None = None,
    name: str | None = None,
    reach: float = 130.0,
    timeout: float = 20.0,
    wait_transition_sec: float = 35.0,
    briefing_fn: Callable[[], str | None] | None = None,
) -> dict[str, Any]:
    """Walk inside a hub or dungeon exit door's reach, trigger/confirm co-op departure, hold at door, and wait for room load."""
    t0 = time.monotonic()
    view0 = client.observe(capture=False)
    room0 = view0.get("room") if isinstance(view0.get("room"), dict) else {}
    start_room = str(room0.get("name") or "")
    start_inst = room0.get("inst")
    is_hub = bool(room0.get("hubLocal"))
    modals0 = view0.get("modals") if isinstance(view0.get("modals"), dict) else {}

    def _with_brief(payload: dict[str, Any]) -> dict[str, Any]:
        if briefing_fn is not None:
            brief = briefing_fn()
            if brief:
                payload["briefing"] = brief
        return payload

    if (not is_hub) and (bool(room0.get("encounterActive")) or (len(view0.get("enemies") or []) > 0 and not room0.get("exitsUnlocked"))):
        return _with_brief(
            {
                "ok": False,
                "stage": "combat_active_exits_locked",
                "room": start_room,
            }
        )

    def _room_changed(v_doc: dict[str, Any]) -> tuple[bool, str]:
        rm = v_doc.get("room") if isinstance(v_doc.get("room"), dict) else {}
        rname = str(rm.get("name") or "")
        rinst = rm.get("inst")
        if not rname:
            return False, ""
        if rname != start_room:
            return True, rname
        if rinst is not None and start_inst is not None and rinst != start_inst:
            return True, rname
        return False, rname

    resolved_id: int | None = int(target_id) if target_id is not None else None
    if resolved_id is None and not name:
        ev0 = modals0.get("exitVote") if isinstance(modals0.get("exitVote"), dict) else None
        if ev0 and isinstance(ev0.get("door"), int):
            resolved_id = int(ev0["door"])
        elif is_hub:
            hub_d = mc.select_hub_target_door(start_room, view0.get("doors") or [])
            if isinstance(hub_d, dict) and isinstance(hub_d.get("id"), int):
                resolved_id = int(hub_d["id"])
        if resolved_id is None:
            for it in cli.extract_unified_interactables(view0):
                if not isinstance(it, dict) or str(it.get("kind") or "").lower() != "door":
                    continue
                if it.get("interactable") is False:
                    continue
                if start_room == "Hub_PreRun" and (
                    str(it.get("id") or "") == "421119" or str(it.get("targetMap") or "") == "Hub_Main"
                ):
                    continue
                if isinstance(it.get("id"), int):
                    resolved_id = int(it["id"])
                    break

    resolved_door_item: dict[str, Any] | None = None
    all_items0 = cli.extract_unified_interactables(view0)
    if resolved_id is not None:
        for it in all_items0:
            if isinstance(it, dict) and it.get("id") == resolved_id:
                resolved_door_item = it
                break
    elif name:
        needle0 = name.strip().lower()
        for it in all_items0:
            if not isinstance(it, dict) or str(it.get("kind") or "").lower() != "door":
                continue
            hay0 = " ".join(str(it.get(k) or "") for k in ("type", "displayName", "useText", "func", "key")).lower()
            if needle0 in hay0:
                resolved_door_item = it
                if isinstance(it.get("id"), int):
                    resolved_id = int(it["id"])
                break

    door_reach = min(max(90.0, float(reach)), 138.0)
    eff_nav_timeout = float(timeout)
    hero0 = view0.get("hero") if isinstance(view0.get("hero"), dict) else {}
    hx0, hy0 = hero0.get("x"), hero0.get("y")
    seat_num = int(view0.get("seat") or hero0.get("seat") or getattr(client, "seat", 1) or 1)
    scatter_goal: tuple[float, float] | None = None
    door_use_xy: tuple[float, float] | None = None
    door_idist: float = 220.0 if is_hub else 200.0
    if (
        (not is_hub)
        and isinstance(resolved_door_item, dict)
        and isinstance(hx0, (int, float))
        and isinstance(hy0, (int, float))
    ):
        dux = resolved_door_item.get("useX") if isinstance(resolved_door_item.get("useX"), (int, float)) else resolved_door_item.get("x")
        duy = resolved_door_item.get("useY") if isinstance(resolved_door_item.get("useY"), (int, float)) else resolved_door_item.get("y")
        idist0 = (
            float(resolved_door_item["interactDistance"])
            if isinstance(resolved_door_item.get("interactDistance"), (int, float))
            else (220.0 if is_hub else 200.0)
        )
        door_idist = idist0
        if isinstance(dux, (int, float)) and isinstance(duy, (int, float)):
            door_use_xy = (float(dux), float(duy))
            nav_helper = mc.LocalNavigator()
            if start_room:
                nav_helper.sync_room(start_room)
                nav_helper.load_static_grid(
                    room0.get("navGridPath"),
                    start_room,
                    cache_dir=getattr(client, "profile_dir", None),
                )
            forb_zones: list[tuple[float, float, float, str]] = []
            for d_other in view0.get("doors") or []:
                if not isinstance(d_other, dict) or d_other.get("id") == resolved_id:
                    continue
                ox_d = d_other.get("useX") if isinstance(d_other.get("useX"), (int, float)) else d_other.get("x")
                oy_d = d_other.get("useY") if isinstance(d_other.get("useY"), (int, float)) else d_other.get("y")
                if isinstance(ox_d, (int, float)) and isinstance(oy_d, (int, float)):
                    forb_zones.append((float(ox_d), float(oy_d), 195.0, str(d_other.get("type") or "door")))
            nav_helper.set_forbidden_zones(forb_zones)
            scatter_goal = nav_helper.select_door_scatter_point(
                float(hx0),
                float(hy0),
                float(dux),
                float(duy),
                seat=seat_num,
                interact_dist=idist0,
            )

    def _within_door_arrival(v_doc: dict[str, Any]) -> bool:
        h_doc = v_doc.get("hero") if isinstance(v_doc.get("hero"), dict) else {}
        hx_v, hy_v = h_doc.get("x"), h_doc.get("y")
        if not isinstance(hx_v, (int, float)) or not isinstance(hy_v, (int, float)):
            return False
        if scatter_goal is not None and math.hypot(float(hx_v) - scatter_goal[0], float(hy_v) - scatter_goal[1]) <= 118.0:
            return True
        if door_use_xy is not None and math.hypot(float(hx_v) - door_use_xy[0], float(hy_v) - door_use_xy[1]) <= door_idist + 22.0:
            return True
        return False

    if scatter_goal is not None:
        nav_res = client.navigate_to(
            x=scatter_goal[0],
            y=scatter_goal[1],
            reach=min(door_reach, 86.0),
            timeout=eff_nav_timeout,
            step_sec=0.06,
        )
        if not nav_res.get("ok") and nav_res.get("reason") != "room_changed":
            v_mid = client.observe(capture=False)
            if not _room_changed(v_mid)[0] and not _within_door_arrival(v_mid):
                nav_res = client.navigate_to(
                    target_id=resolved_id,
                    name=name if resolved_id is None else None,
                    kind="door",
                    reach=door_reach,
                    timeout=max(4.0, eff_nav_timeout * 0.5),
                    step_sec=0.06,
                )
    else:
        nav_res = client.navigate_to(
            target_id=resolved_id,
            name=name if resolved_id is None else None,
            kind="door",
            reach=door_reach,
            timeout=eff_nav_timeout,
            step_sec=0.06,
        )

    view_after_nav = client.observe(capture=False)
    already_changed, _ = _room_changed(view_after_nav)
    hero_after_nav = view_after_nav.get("hero") if isinstance(view_after_nav.get("hero"), dict) else {}
    ic_after_nav = view_after_nav.get("inputControl") if isinstance(view_after_nav.get("inputControl"), dict) else {}
    transition_in_flight = (
        nav_res.get("reason") in ("room_changed", "target_not_found")
        or ("hp" in hero_after_nav and hero_after_nav.get("hp") is None)
        or bool(hero_after_nav.get("blocked"))
        or ic_after_nav.get("operable") is False
    )
    if (
        not already_changed
        and not nav_res.get("ok")
        and not _within_door_arrival(view_after_nav)
        and not transition_in_flight
    ):
        return _with_brief(
            {
                "ok": False,
                "stage": "navigate_door",
                "fromRoom": start_room,
                "doorId": resolved_id,
                "navigation": nav_res,
            }
        )

    def _press_use_facing_door(v_doc: dict[str, Any]) -> None:
        door_aim: float | None = None
        h_cur = v_doc.get("hero") if isinstance(v_doc.get("hero"), dict) else {}
        hx_c, hy_c = h_cur.get("x"), h_cur.get("y")
        if isinstance(hx_c, (int, float)) and isinstance(hy_c, (int, float)):
            for it_c in cli.extract_unified_interactables(v_doc):
                if isinstance(it_c, dict) and str(it_c.get("kind") or "").lower() == "door":
                    if resolved_id is None or it_c.get("id") == resolved_id:
                        dx_c = it_c.get("x")
                        dy_c = it_c.get("y")
                        if isinstance(dx_c, (int, float)) and isinstance(dy_c, (int, float)):
                            ddx = float(dx_c) - float(hx_c)
                            ddy = float(dy_c) - float(hy_c)
                            if math.hypot(ddx, ddy) > 4.0:
                                door_aim = cli.screen_angle_deg(ddx, ddy)
                        break
        client.send_intent(0.0, 0.0, tokens=["interact"], seconds=0.25, aim_deg=door_aim)

    last_use_at = 0.0
    last_vote_at = 0.0
    last_cut_skip_at = 0.0
    if not already_changed:
        if hasattr(client, "stop"):
            client.stop()
        _press_use_facing_door(view_after_nav)
        last_use_at = time.monotonic()
        if not is_hub:
            time.sleep(0.12)
            v_vote = client.observe(capture=False)
            if not _room_changed(v_vote)[0]:
                m_vote = v_vote.get("modals") if isinstance(v_vote.get("modals"), dict) else {}
                ev_cur = m_vote.get("exitVote") if isinstance(m_vote.get("exitVote"), dict) else None
                try:
                    if ev_cur and ev_cur.get("door"):
                        client.door_vote("confirm")
                    elif resolved_id is not None:
                        client.door_vote("start", door_id=resolved_id)
                except Exception:
                    pass
                last_vote_at = time.monotonic()

    trans_deadline = time.monotonic() + max(0.3, float(wait_transition_sec))
    settled_room: str | None = None
    ready_streak = 0
    while time.monotonic() < trans_deadline:
        try:
            v_cur = client.observe(capture=False)
        except FileNotFoundError:
            time.sleep(0.05)
            continue
        now_m = time.monotonic()
        modals_cur = v_cur.get("modals") if isinstance(v_cur.get("modals"), dict) else {}
        ic_cur = v_cur.get("inputControl") if isinstance(v_cur.get("inputControl"), dict) else {}
        hero_cur = v_cur.get("hero") if isinstance(v_cur.get("hero"), dict) else {}
        if modals_cur.get("cutsceneLock") and (now_m - last_cut_skip_at) >= 1.1:
            last_cut_skip_at = now_m
            try:
                client.cutscene_skip(timeout=1.5)
            except Exception:
                pass

        changed, new_room_name = _room_changed(v_cur)
        if changed:
            settled_room = new_room_name
            intro_busy = (
                bool(modals_cur.get("roomIntroActive"))
                or bool(modals_cur.get("cutsceneLock"))
                or bool(hero_cur.get("blocked"))
                or ic_cur.get("moveAllowed") is False
            )
            ready_in_new = (not intro_busy) and (
                ic_cur.get("operable") is True
                or bool(modals_cur.get("dialogue"))
                or bool(modals_cur.get("boon"))
            )
            if ready_in_new:
                ready_streak += 1
            else:
                ready_streak = 0
            if ready_streak >= 3 or bool(modals_cur.get("dialogue")) or bool(modals_cur.get("boon")):
                client.stop()
                out_ok: dict[str, Any] = {
                    "ok": True,
                    "transitioned": True,
                    "fromRoom": start_room,
                    "toRoom": new_room_name,
                    "doorId": resolved_id,
                    "elapsedSec": round(time.monotonic() - t0, 2),
                }
                if briefing_fn is not None:
                    brief = briefing_fn()
                    if brief:
                        out_ok["briefing"] = brief
                return out_ok
        else:
            if is_hub and not modals_cur.get("gather") and (now_m - last_use_at) >= 2.2:
                if ic_cur.get("operable") is True:
                    _press_use_facing_door(v_cur)
                    last_use_at = now_m
            elif (not is_hub) and (now_m - last_vote_at) >= 2.0:
                ev_w = modals_cur.get("exitVote") if isinstance(modals_cur.get("exitVote"), dict) else None
                try:
                    if ev_w and ev_w.get("door"):
                        client.door_vote("confirm")
                    elif resolved_id is not None and ic_cur.get("operable") is True:
                        _press_use_facing_door(v_cur)
                        last_use_at = now_m
                except Exception:
                    pass
                last_vote_at = now_m
        time.sleep(0.08)

    client.stop()
    out_wait: dict[str, Any] = {
        "ok": settled_room is not None,
        "transitioned": settled_room is not None,
        "fromRoom": start_room,
        "toRoom": settled_room or start_room,
        "doorId": resolved_id,
        "elapsedSec": round(time.monotonic() - t0, 2),
        "reason": None if settled_room is not None else "transition_timeout",
    }
    if briefing_fn is not None:
        brief = briefing_fn()
        if brief:
            out_wait["briefing"] = brief
    return out_wait


def execute_combat_loop(
    client: Any,
    motor_state: mc.MotorState,
    *,
    profile_dir: Path,
    eff_seat: int,
    chat_cursor_fn: Callable[[], int],
    stance: str = "balanced",
    primary_skill: str = "primary",
    preferred_range: float | None = None,
    use_cast: bool = True,
    use_special: bool = True,
    use_dash: bool = True,
    priority_targets: list[str] | None = None,
    max_seconds: float = 14.0,
    until: str = "burst",
    yield_on_chat: bool = True,
    briefing_fn: Callable[[], str | None] | None = None,
) -> dict[str, Any]:
    """Run an in-process 20 Hz pure-player combat loop backed by `motor_control.compute_motor_step`."""
    norm_stance = bb.normalize_stance(stance)
    default_range = (
        165.0 if norm_stance == "high_dps" else (320.0 if norm_stance == "dodge_first" else 235.0)
    )
    eff_range = round(
        max(110.0, min(520.0, float(preferred_range) if preferred_range is not None else default_range)),
        1,
    )
    skill_s = str(primary_skill or "primary").strip().lower()
    if skill_s not in ("attack", "special", "cast", "primary"):
        skill_s = "primary"
    until_mode = "clear" if str(until or "burst").strip().lower() == "clear" else "burst"
    budget_sec = max(0.5, min(90.0, float(max_seconds)))

    base_plan: dict[str, Any] = {
        "combatTactic": {
            "stance": norm_stance,
            "keepDistance": eff_range,
            "useCast": bool(use_cast),
            "useSpecial": bool(use_special),
            "useDash": bool(use_dash),
            "priorityTargets": [str(x).strip() for x in (priority_targets or []) if str(x).strip()],
        },
        "combatPlan": {
            "stance": norm_stance,
            "preferredRangePx": eff_range,
            "primarySkill": skill_s,
        },
    }
    fast_intent: dict[str, Any] = {
        "tool": "combat_engage",
        "intent": "engage",
        "attackKind": "special" if skill_s == "special" else ("cast" if skill_s == "cast" else "combo"),
        "strafeSign": motor_state.strafe_sign,
    }

    t0 = time.monotonic()
    deadline = t0 + budget_sec
    pad_active = False
    active_nav_goal: tuple[float, float, float] | None = None
    last_nav_at = 0.0
    engine_nav_supported = hasattr(client, "nav_point") and hasattr(client, "nav_stop")
    saw_combat = False
    no_enemy_since: float | None = None
    hp_start: float | int | None = None
    hp_end: float | int | None = None
    max_hp: float | int | None = None
    attacks_sent = 0
    dashes_sent = 0
    casts_sent = 0
    specials_sent = 0
    room_name = "-"
    start_combat_room = ""
    start_combat_inst: Any = None
    last_pad_sent: tuple[float, float, float | None, float] | None = None
    status = "ongoing"
    yield_reason = "burst_elapsed"
    last_view: dict[str, Any] = {}

    try:
        while time.monotonic() < deadline:
            now_m = time.monotonic()
            try:
                view = client.observe(capture=False)
            except FileNotFoundError:
                time.sleep(0.05)
                continue
            last_view = view
            room = view.get("room") if isinstance(view.get("room"), dict) else {}
            hero = view.get("hero") if isinstance(view.get("hero"), dict) else {}
            modals = view.get("modals") if isinstance(view.get("modals"), dict) else {}
            cur_rname = str(room.get("name") or "")
            cur_rinst = room.get("inst")
            if cur_rname:
                room_name = cur_rname
                if not start_combat_room:
                    start_combat_room = cur_rname
                    start_combat_inst = cur_rinst
                elif cur_rname != start_combat_room or (
                    start_combat_inst is not None and cur_rinst is not None and cur_rinst != start_combat_inst
                ):
                    status = "room_changed"
                    yield_reason = "room_changed"
                    break
            if hp_start is None and hero.get("hp") is not None:
                hp_start = hero.get("hp")
            if hero.get("hp") is not None:
                hp_end = hero.get("hp")
            if hero.get("maxHp") is not None:
                max_hp = hero.get("maxHp")

            if hero.get("alive") is False:
                status = "hero_down"
                yield_reason = "hero_down"
                break

            enemies = [e for e in (view.get("enemies") or []) if isinstance(e, dict)]
            enc_active = bool(room.get("encounterActive"))
            enc_done = bool(room.get("encounterDone"))
            exits_unlocked = bool(room.get("exitsUnlocked"))
            rewards_now = [
                r for r in (view.get("rewards") or [])
                if isinstance(r, dict) and r.get("interactable", True)
            ]

            if enemies or enc_active:
                saw_combat = True
            if enemies:
                no_enemy_since = None
            elif no_enemy_since is None:
                no_enemy_since = now_m
            clear_hold_sec = (now_m - no_enemy_since) if no_enemy_since is not None else 0.0

            is_cleared = (
                (not enc_active)
                and len(enemies) == 0
                and (saw_combat or enc_done or exits_unlocked)
                and (enc_done or exits_unlocked or len(rewards_now) > 0 or clear_hold_sec >= 2.0)
            )
            if is_cleared:
                status = "cleared"
                yield_reason = "room_cleared"
                break

            intro_or_lock = (
                bool(modals.get("roomIntroActive"))
                or bool(modals.get("cutsceneLock"))
                or bool(modals.get("dialogue"))
            )
            if (
                (not saw_combat)
                and (not intro_or_lock)
                and (bool(room.get("hubLocal")) or (now_m - t0) >= 4.2)
            ):
                status = "no_encounter"
                yield_reason = "no_active_encounter"
                break

            if (
                until_mode == "burst"
                and yield_on_chat
                and (now_m - t0) >= 4.0
                and has_unread_teammate_chat(profile_dir, chat_cursor_fn(), eff_seat)
            ):
                status = "ongoing"
                yield_reason = "unread_chat"
                break

            step = mc.compute_motor_step(
                view,
                base_plan,
                fast_intent,
                motor_state,
                now=now_m,
                skip_rewards=True,
                nav_cache_dir=profile_dir,
                allow_engine_nav=engine_nav_supported,
            )
            stype = step.get("type")
            if stype == "nav_point" and engine_nav_supported:
                if pad_active:
                    client.stop()
                    pad_active = False
                gx = float(step["x"])
                gy = float(step["y"])
                greach = float(step.get("reach", 115.0))
                cont_goal = bool(step.get("continueToGoal"))
                nav_cell_sz = max(16.0, float(motor_state.avoider.CELL_SIZE))
                hx_n, hy_n = hero.get("x"), hero.get("y")
                settled_at_goal = (
                    (not cont_goal)
                    and active_nav_goal is not None
                    and math.hypot(gx - active_nav_goal[0], gy - active_nav_goal[1]) < nav_cell_sz * 0.9
                    and isinstance(hx_n, (int, float))
                    and isinstance(hy_n, (int, float))
                    and math.hypot(gx - float(hx_n), gy - float(hy_n)) <= greach + nav_cell_sz * 0.6
                )
                need_issue = (
                    active_nav_goal is None
                    or (len(active_nav_goal) >= 4 and bool(active_nav_goal[3]) != cont_goal)
                    or ((hero.get("navMoving") is False and (now_m - last_nav_at) >= 0.20) and not settled_at_goal)
                    or math.hypot(gx - active_nav_goal[0], gy - active_nav_goal[1]) >= nav_cell_sz * 0.9
                    or ((now_m - last_nav_at) >= 0.90 and not settled_at_goal)
                )
                if need_issue:
                    try:
                        if cont_goal:
                            try:
                                rpc_nav = client.nav_point(gx, gy, greach, timeout=0.65, continue_to_goal=True)
                            except TypeError:
                                rpc_nav = client.nav_point(gx, gy, greach, timeout=0.65)
                        else:
                            rpc_nav = client.nav_point(gx, gy, greach, timeout=0.65)
                        if isinstance(rpc_nav, dict) and rpc_nav.get("ok"):
                            active_nav_goal = (gx, gy, greach, cont_goal)
                            last_nav_at = now_m
                        else:
                            rep_txt = str((rpc_nav or {}).get("reply") or "")
                            if "unknown_guestui_verb" in rep_txt or "unknown_nav_action" in rep_txt:
                                engine_nav_supported = False
                            active_nav_goal = None
                    except AttributeError:
                        engine_nav_supported = False
                        active_nav_goal = None
                    except Exception:
                        active_nav_goal = None
                if not engine_nav_supported:
                    step = mc.compute_motor_step(
                        view,
                        base_plan,
                        fast_intent,
                        motor_state,
                        now=now_m,
                        skip_rewards=True,
                        nav_cache_dir=profile_dir,
                        allow_engine_nav=False,
                    )
                    stype = step.get("type")

            if stype == "pad":
                toks = cli.normalize_intent_tokens(step.get("tokens"))
                mx_cmd = float(step["moveX"])
                my_cmd = float(step["moveY"])
                aim_cmd = step.get("aimDeg")
                aim_f = float(aim_cmd) if isinstance(aim_cmd, (int, float)) else None
                if active_nav_goal is not None:
                    # Only send synchronous nav_stop for pure neutral-idle intents; when moving or
                    # aiming/firing, own_seat.lua hands off "nav_engine" -> "move"/attack in 1 frame
                    # without a blocking file-RPC pause or mid-run Stop+Halt brake.
                    pure_neutral_idle = (
                        abs(mx_cmd) <= 0.05
                        and abs(my_cmd) <= 0.05
                        and not toks
                        and aim_f is None
                    )
                    if pure_neutral_idle:
                        try:
                            client.nav_stop(timeout=0.5)
                        except Exception:
                            pass
                    active_nav_goal = None
                    need_send = True
                else:
                    need_send = bool(toks) or (not pad_active) or (last_pad_sent is None)
                if not need_send and last_pad_sent is not None:
                    pmx, pmy, paim, pat = last_pad_sent
                    ang_delta = (
                        abs(((aim_f - paim + 180.0) % 360.0) - 180.0)
                        if (aim_f is not None and paim is not None)
                        else (999.0 if (aim_f is None) != (paim is None) else 0.0)
                    )
                    if (
                        (now_m - pat) >= 0.11
                        or math.hypot(mx_cmd - pmx, my_cmd - pmy) >= 0.05
                        or ang_delta >= 3.0
                    ):
                        need_send = True
                if need_send:
                    client.send_intent(
                        mx_cmd,
                        my_cmd,
                        tokens=toks,
                        seconds=max(0.35, float(step.get("seconds", 0.18))),
                        aim_deg=aim_f,
                    )
                    last_pad_sent = (mx_cmd, my_cmd, aim_f, now_m)
                pad_active = True
                if "attack" in toks:
                    attacks_sent += 1
                if "dash" in toks:
                    dashes_sent += 1
                if "cast" in toks:
                    casts_sent += 1
                if "special" in toks:
                    specials_sent += 1
            elif stype != "nav_point":
                if active_nav_goal is not None:
                    try:
                        client.nav_stop(timeout=0.5)
                    except Exception:
                        pass
                    active_nav_goal = None
                if pad_active:
                    client.stop()
                    pad_active = False
                if stype == "cutscene_skip":
                    try:
                        client.cutscene_skip(timeout=1.5)
                    except Exception:
                        pass
                elif stype == "talk":
                    try:
                        client.talk(step.get("op", "advance"), timeout=1.2)
                    except Exception:
                        pass

            elapsed_tick = time.monotonic() - now_m
            sleep_s = max(0.015, 0.05 - elapsed_tick)
            time.sleep(sleep_s)
    finally:
        if active_nav_goal is not None:
            try:
                client.nav_stop(timeout=0.5)
            except Exception:
                pass
        try:
            client.stop()
        except Exception:
            pass

    room_fin = last_view.get("room") if isinstance(last_view.get("room"), dict) else {}
    enemies_fin = [e for e in (last_view.get("enemies") or []) if isinstance(e, dict)]
    rewards_fin = [
        r for r in (last_view.get("rewards") or [])
        if isinstance(r, dict) and r.get("interactable", True)
    ]
    out_combat: dict[str, Any] = {
        "ok": True,
        "status": status,
        "yieldReason": yield_reason,
        "room": room_name,
        "stance": norm_stance,
        "primarySkill": skill_s,
        "preferredRange": eff_range,
        "elapsedSec": round(time.monotonic() - t0, 2),
        "attacksSent": attacks_sent,
        "specialsSent": specials_sent,
        "castsSent": casts_sent,
        "dashesSent": dashes_sent,
        "hpStart": hp_start,
        "hpEnd": hp_end,
        "maxHp": max_hp,
        "enemiesRemaining": len(enemies_fin),
        "encounterActive": bool(room_fin.get("encounterActive")),
        "encounterDone": bool(room_fin.get("encounterDone")),
        "exitsUnlocked": bool(room_fin.get("exitsUnlocked")),
        "rewardsAvailable": len(rewards_fin),
    }
    if briefing_fn is not None:
        brief = briefing_fn()
        if brief:
            out_combat["briefing"] = brief
    return out_combat
