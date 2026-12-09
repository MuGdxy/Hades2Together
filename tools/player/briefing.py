"""Ultra-compact 4-line situational briefing synthesis for H2T pure-player co-op agents.

Tracks session/room stay time, teammate spatial proximity tier (`就在身边` / `同屏附近` /
`同图远处` / `异图`) + idle duration + nearby interaction activity, unread `partyVoice`
chat delta, and room combat/alert highlights in `<1ms` in-memory.
"""

from __future__ import annotations

from datetime import datetime
import json
import math
import time
from pathlib import Path
from typing import Any


def format_briefing_dict(b: dict[str, Any]) -> str:
    """Render a `build_briefing()` dictionary into the 4-line `[Briefing]` text block."""
    tm = b["time"]
    sf = b["self"]
    hl = b["highlights"]
    chat_tag = f"{tm['lastChatAgoSec']}s前" if tm["lastChatAgoSec"] is not None else "none"
    line1 = (
        f"[Briefing] t={tm['local']} | session={tm['sessionSec']}s | "
        f"room={tm['room']}(stay={tm['roomStaySec']}s) | lastChat={chat_tag}"
    )
    pos_s = f"({sf['x']},{sf['y']})" if sf["x"] is not None and sf["y"] is not None else "(-,-)"
    scr_s = ",".join(sf["activeScreens"]) if sf["activeScreens"] else "none"
    vote_s = " exitVote=active" if sf["exitVote"] else ""
    line2 = (
        f"Self: Seat{sf['seat']} pos={pos_s} HP={sf['hp']}/{sf['maxHp']} "
        f"MP={sf['mana']}/{sf['maxMana']} screen={scr_s}{vote_s}"
    )

    if b["allies"]:
        ally_parts: list[str] = []
        for a in b["allies"]:
            apos = f", pos={a['x']},{a['y']}" if a["x"] is not None and a["y"] is not None else ""
            adist = f"dist={a['dist']}px" if a["dist"] is not None else "dist=?"
            mot = (
                f"移动中({a['moveDir'] or 'run'})"
                if a["moving"]
                else f"静止{int(round(a['idleSec']))}s"
            )
            ally_parts.append(
                f"Seat{a['seat']}({a['name']}) {a['tier']}({adist}{apos}) {mot} {a['activity']}"
            )
        line3 = "Ally: " + " ; ".join(ally_parts)
    else:
        line3 = "Ally: none"

    unread = b["unreadChat"]
    if unread:
        preview = " ; ".join(
            f"[{m['agoSec']}s前 {m['senderName']}] \"{m['text']}\""
            if m.get("agoSec") is not None
            else f"[{m['senderName']}] \"{m['text']}\""
            for m in unread[-2:]
        )
        unread_s = f"Unread({len(unread)}): {preview}"
    else:
        unread_s = "Unread(0)"

    if hl["inCombat"]:
        near_e = f" nearest={hl['nearestEnemyPx']}px" if hl["nearestEnemyPx"] is not None else ""
        hl_s = f"Combat: enemies={hl['enemyCount']}{near_e}"
    else:
        parts_h: list[str] = []
        if hl["alerts"]:
            parts_h.append("Alerts=" + ", ".join(hl["alerts"]))
        if hl["rewards"]:
            rew_items = hl.get("rewardItems") or []
            if rew_items:
                parts_h.append(f"Rewards={hl['rewards']}({', '.join(rew_items)})")
            else:
                parts_h.append(f"Rewards={hl['rewards']}")
        if hl.get("doors"):
            parts_h.append("Doors=" + ", ".join(hl["doors"]))
        hl_s = " | ".join(parts_h) if parts_h else "Alerts=none"

    line4 = f"{unread_s} | {hl_s}"
    return "\n".join((line1, line2, line3, line4))


class BriefingTracker:
    """Stateful per-seat tracker computing 4-line situational briefings."""

    def __init__(self, profile_dir: str | Path) -> None:
        self.profile_dir = Path(profile_dir).resolve()
        self.session_started_wall: float = time.time()
        self.session_started_mono: float = time.monotonic()
        self.current_room_name: str | None = None
        self.room_entered_mono: float = self.session_started_mono
        self.ally_motion: dict[Any, dict[str, Any]] = {}
        self.chat_cursor: int = 0
        self.last_chat_wall_ts: float | None = None

    def note_chat_sent(self, ts: float | None = None) -> None:
        self.last_chat_wall_ts = float(ts) if ts is not None else time.time()

    def sync_chat_cursor(self, cursor: int) -> None:
        self.chat_cursor = max(self.chat_cursor, int(cursor))

    def build_briefing(
        self,
        client: Any,
        *,
        effective_seat: int | None = None,
        advance_unread: bool = True,
    ) -> dict[str, Any]:
        """Synthesize a compact 4-dimension situational briefing (<1ms in-memory)."""
        now_wall = time.time()
        now_mono = time.monotonic()
        view = client.observe(capture=False)
        eff_seat = (
            view.get("seat")
            if isinstance(view.get("seat"), int) and view.get("seat") >= 1
            else (effective_seat if isinstance(effective_seat, int) and effective_seat >= 1 else 1)
        )
        room = view.get("room") if isinstance(view.get("room"), dict) else {}
        room_name = str(room.get("name") or "-")
        if room_name != self.current_room_name:
            self.current_room_name = room_name
            self.room_entered_mono = now_mono

        session_sec = max(0, int(round(now_mono - self.session_started_mono)))
        room_stay_sec = max(0, int(round(now_mono - self.room_entered_mono)))
        local_hm = datetime.fromtimestamp(now_wall).strftime("%H:%M")

        # 1. Self snapshot
        hero = view.get("hero") if isinstance(view.get("hero"), dict) else {}
        modals = view.get("modals") if isinstance(view.get("modals"), dict) else {}
        hx = round(float(hero["x"])) if isinstance(hero.get("x"), (int, float)) else None
        hy = round(float(hero["y"])) if isinstance(hero.get("y"), (int, float)) else None
        active_screens = [str(s) for s in (modals.get("activeScreens") or [])]
        dlg = modals.get("dialogue") if isinstance(modals.get("dialogue"), dict) else {}
        if not active_screens and (dlg.get("active") or dlg.get("text")):
            active_screens = ["Dialog"]
        evote = modals.get("exitVote") if isinstance(modals.get("exitVote"), dict) else None

        # 2. Teammate spatial tier, coordinates, idle duration, and interaction status
        ally_info = client.inspect_ally_state()
        allies_brief: list[dict[str, Any]] = []
        for a in ally_info.get("allies") or []:
            if not isinstance(a, dict):
                continue
            aseat = a.get("seat")
            ax = a.get("x")
            ay = a.get("y")
            moving = bool(a.get("moving"))
            prev = self.ally_motion.get(aseat)
            if prev is None:
                self.ally_motion[aseat] = {"x": ax, "y": ay, "lastMoveMono": now_mono}
                idle_sec = 0.0
            else:
                moved_px = (
                    math.hypot(float(ax) - float(prev["x"]), float(ay) - float(prev["y"]))
                    if isinstance(ax, (int, float))
                    and isinstance(ay, (int, float))
                    and isinstance(prev.get("x"), (int, float))
                    and isinstance(prev.get("y"), (int, float))
                    else 0.0
                )
                if moving or moved_px >= 18.0:
                    self.ally_motion[aseat] = {"x": ax, "y": ay, "lastMoveMono": now_mono}
                    idle_sec = 0.0
                else:
                    idle_sec = max(0.0, now_mono - float(prev["lastMoveMono"]))

            same_map = bool(a.get("sameMap", True))
            dist_val = float(a["dist"]) if isinstance(a.get("dist"), (int, float)) else None
            if not same_map:
                tier = f"异图({a.get('hubMap') or '-'})"
            elif dist_val is not None:
                if dist_val <= 260.0:
                    tier = "就在身边"
                elif dist_val <= 750.0:
                    tier = "同屏附近"
                else:
                    tier = "同图远处"
            else:
                tier = "同图"

            near = a.get("nearInteractable") if isinstance(a.get("nearInteractable"), dict) else None
            if a.get("alive") is False:
                activity = "倒地待救"
            elif evote and (
                aseat in (evote.get("votedSeats") or []) or evote.get("initiatorSeat") == aseat
            ):
                activity = "门前投票等待中"
            elif a.get("action"):
                activity = f"动作:{a.get('action')}"
            elif a.get("busy"):
                activity = "交互忙碌中"
            elif near is not None:
                nlabel = near.get("displayName") or near.get("type") or near.get("kind") or "目标"
                nid = f"#{near['id']}" if near.get("id") is not None else ""
                ndist = near.get("dist")
                if not moving and isinstance(ndist, (int, float)) and float(ndist) <= 210.0 and idle_sec >= 2.0:
                    activity = f"贴近:{nlabel}{nid}(可能正在交互)"
                else:
                    activity = f"贴近:{nlabel}{nid}"
            else:
                activity = "自由行动"

            allies_brief.append(
                {
                    "seat": aseat,
                    "name": a.get("name") or f"Seat{aseat}",
                    "sameMap": same_map,
                    "tier": tier,
                    "dist": round(dist_val) if dist_val is not None else None,
                    "x": round(float(ax)) if isinstance(ax, (int, float)) else None,
                    "y": round(float(ay)) if isinstance(ay, (int, float)) else None,
                    "moving": moving,
                    "moveDir": a.get("moveDir"),
                    "idleSec": round(idle_sec, 1),
                    "hp": a.get("hp"),
                    "maxHp": a.get("maxHp"),
                    "activity": activity,
                }
            )

        # 3. Unread teammate chat delta & last chat elapsed seconds
        rx_path = self.profile_dir / "party-voice-rx.jsonl"
        unread_msgs: list[dict[str, Any]] = []
        latest_chat_ts: float | None = self.last_chat_wall_ts
        if rx_path.is_file():
            raw_lines = rx_path.read_text(encoding="utf-8", errors="replace").splitlines()
            for idx, raw in enumerate(raw_lines):
                raw_s = raw.strip()
                if not raw_s:
                    continue
                try:
                    d = json.loads(raw_s)
                except ValueError:
                    continue
                if not isinstance(d, dict) or d.get("kind") != "final":
                    continue
                ts_val = d.get("ts")
                if isinstance(ts_val, (int, float)):
                    latest_chat_ts = max(float(ts_val), latest_chat_ts or 0.0)
                if idx >= self.chat_cursor and str(d.get("seat")) != str(eff_seat):
                    ago = (
                        max(0, int(round(now_wall - float(ts_val))))
                        if isinstance(ts_val, (int, float))
                        else None
                    )
                    unread_msgs.append(
                        {
                            "seat": d.get("seat"),
                            "senderName": d.get("senderName"),
                            "text": d.get("text"),
                            "agoSec": ago,
                        }
                    )
            if advance_unread:
                self.chat_cursor = len(raw_lines)
        if latest_chat_ts is not None:
            self.last_chat_wall_ts = latest_chat_ts
        last_chat_ago = (
            max(0, int(round(now_wall - latest_chat_ts))) if latest_chat_ts is not None else None
        )

        # 4. Compact room highlights (combat summary OR top `[!]` alerts, rewards & unlocked doors)
        enemies = [e for e in (view.get("enemies") or []) if isinstance(e, dict)]
        in_combat = bool(room.get("encounterActive")) or len(enemies) > 0
        alerts_out: list[str] = []
        reward_items: list[str] = []
        doors_out: list[str] = []
        reward_count = 0
        if not in_combat:
            inter = client.inspect_interactables(limit=28)
            all_items = [it for it in (inter.get("items") or []) if isinstance(it, dict)]
            has_non_return_door = room_name == "Hub_PreRun" and any(
                it.get("kind") == "door"
                and it.get("interactable", True)
                and str(it.get("id") or "") != "421119"
                and str(it.get("targetMap") or "") != "Hub_Main"
                for it in all_items
            )
            for it in all_items:
                ikind = str(it.get("kind") or "").lower()
                lbl = it.get("displayName") or it.get("type") or ikind or "目标"
                iid = f"#{it['id']}" if it.get("id") is not None else ""
                d_it = it.get("useDist") if isinstance(it.get("useDist"), (int, float)) else it.get("dist")
                d_s = f"({round(float(d_it))}px)" if isinstance(d_it, (int, float)) else ""
                if ikind == "reward" and it.get("interactable", True):
                    reward_count += 1
                    if len(reward_items) < 4:
                        reward_items.append(f"{lbl}{iid}{d_s}")
                if it.get("hasAlert") and len(alerts_out) < 8:
                    alerts_out.append(f"{lbl}[!]{iid}{d_s}")
                if ikind == "door" and it.get("interactable", True) and len(doors_out) < 4:
                    if has_non_return_door and (
                        str(it.get("id") or "") == "421119" or str(it.get("targetMap") or "") == "Hub_Main"
                    ):
                        continue
                    extra = it.get("rewardType") or it.get("targetMap") or it.get("startingBiome")
                    extra_s = f"[{extra}]" if extra else ""
                    doors_out.append(f"{lbl}{iid}{extra_s}{d_s}")

        nearest_enemy_px: int | None = None
        if enemies:
            edists = [float(e["dist"]) for e in enemies if isinstance(e.get("dist"), (int, float))]
            if edists:
                nearest_enemy_px = round(min(edists))

        return {
            "ok": True,
            "time": {
                "local": local_hm,
                "sessionSec": session_sec,
                "room": room_name,
                "roomStaySec": room_stay_sec,
                "lastChatAgoSec": last_chat_ago,
            },
            "self": {
                "seat": eff_seat,
                "x": hx,
                "y": hy,
                "hp": hero.get("hp"),
                "maxHp": hero.get("maxHp"),
                "mana": hero.get("mana"),
                "maxMana": hero.get("maxMana"),
                "activeScreens": active_screens,
                "exitVote": bool(evote),
            },
            "allies": allies_brief,
            "unreadChat": unread_msgs,
            "highlights": {
                "inCombat": in_combat,
                "enemyCount": len(enemies),
                "nearestEnemyPx": nearest_enemy_px,
                "alerts": alerts_out,
                "rewards": reward_count,
                "rewardItems": reward_items,
                "doors": doors_out,
            },
        }

    def format_briefing_text(
        self,
        client: Any,
        *,
        effective_seat: int | None = None,
        advance_unread: bool = True,
    ) -> str:
        """Render the 4-line ultra-compact situational briefing (~80-110 tokens)."""
        return format_briefing_dict(
            self.build_briefing(
                client,
                effective_seat=effective_seat,
                advance_unread=advance_unread,
            )
        )
