"""Resident pure-player IPC daemon & MCP stdio server for H2T D094.

Eliminates repeated PowerShell + Python process cold-starts (~0.5-3.0s per step
under 3x Hades2.exe + OBS load) via two first-class resident IPC transports:

  1. MCP stdio JSON-RPC 2.0 (`--mcp-stdio`):
     Mounted directly in `AgyBrainSession` (`agy acp` `session/new` `mcpServers`).
     Communicates over persistent stdin/stdout pipes (<2 ms dispatch, zero
     `powershell.exe` or child `python.exe` spawns).

  2. Local Loopback TCP JSON-RPC Daemon (`--tcp-daemon` / `cli.py daemon start`):
     Listens on `127.0.0.1:<ephemeral_port>` with a 128-bit token stored in
     `<profile_dir>/player-daemon.json`. `cli.py` forwards commands via
     `ipc_wire.try_forward_cli_argv` before importing heavy modules (~1-2 ms).

Strict D094 Pure-Player Contract:
  - ZERO cheat/authority primitives (rejects all `FORBIDDEN_CHEAT_VERBS`).
  - Reads ONLY `<profile_dir>/player-observe.json` and `party-voice-rx.jsonl`.
  - Writes ONLY stock player input/UI/voice files (`own-input.txt`,
    `guestui-cmd.txt`, `exit-vote.txt`, `talk.txt`, `player-thought.txt`,
    `party-voice-tx.jsonl`).
"""

from __future__ import annotations

import argparse
import contextlib
from datetime import datetime
import io
import json
import math
import os
import secrets
import socketserver
import subprocess
import sys
import threading
import time
from pathlib import Path
from typing import Any

HERE = Path(__file__).resolve().parent
if str(HERE) not in sys.path:
    sys.path.insert(0, str(HERE))

import blackboard as bb  # noqa: E402
import cli  # noqa: E402
from agent_tools import format_ally_state_text, format_interactables_text  # noqa: E402
from ipc_wire import DAEMON_META_FILENAME, daemon_rpc, read_daemon_meta  # noqa: E402

MCP_PROTOCOL_VERSION = "2024-11-05"
SERVER_NAME = "h2t_player"
SERVER_VERSION = "1.0.0"

DEFAULT_VOICE_BY_SEAT: dict[int, str] = {
    1: "starlight_catgirl",
    2: "moyuan_guide",
}


def _is_ui_open(ui: dict[str, Any]) -> bool:
    screens = [str(s) for s in (ui.get("activeScreens") or [])]
    scr = ui.get("activeScreen")
    scr_name = str(scr.get("name") or "") if isinstance(scr, dict) else ""
    if "QuestLog" in screens or scr_name == "QuestLog":
        ql = ui.get("questLog")
        # Wait for QuestLogUpdateVisibility (~150ms fade-in) so quests list is populated on first read
        return isinstance(ql, dict) and bool(ql.get("quests"))
    if "Dialog" in screens or scr_name == "Dialog":
        dlg = ui.get("dialogue")
        return isinstance(dlg, dict) and bool(dlg.get("text") or dlg.get("choices"))
    if screens or scr_name:
        return True
    dlg = ui.get("dialogue")
    if isinstance(dlg, dict) and bool(dlg.get("text") or dlg.get("choices") or dlg.get("waitingFor")):
        return True
    if isinstance(ui.get("questLog"), dict) and bool(ui["questLog"].get("quests")):
        return True
    if isinstance(ui.get("boon"), dict):
        return True
    return False


def _is_dialogue_active(ui: dict[str, Any]) -> tuple[bool, dict[str, Any]]:
    dlg = ui.get("dialogue")
    if not isinstance(dlg, dict):
        return False, {}
    active = bool(dlg.get("active"))
    if not active and not dlg.get("text") and not dlg.get("waitingFor"):
        return False, dlg
    if dlg.get("active") is False:
        return False, dlg
    return True, dlg


class PlayerSeatDaemon:
    """Warm per-seat pure-player controller backing both MCP stdio and TCP IPC."""

    def __init__(
        self,
        *,
        profile_dir: str | Path,
        seat: int = 0,
        trio_root: str | Path | None = None,
        state_dir: str | Path | None = None,
        sender_name: str | None = None,
        voice_id: str | None = None,
    ) -> None:
        self.profile_dir = Path(profile_dir).resolve()
        self.profile_dir.mkdir(parents=True, exist_ok=True)
        self.seat_arg = int(seat)
        self.trio_root = Path(trio_root).resolve() if trio_root else None
        self.state_dir = Path(state_dir).resolve() if state_dir else None
        self.default_sender_name = (sender_name or "").strip() or None
        self.default_voice_id = (voice_id or "").strip() or None

        self._lock = threading.RLock()
        self.client = cli.PlayerSeatClient(
            seat=self.seat_arg,
            trio_root=self.trio_root,
            profile_dir=self.profile_dir,
            state_dir=self.state_dir,
        )
        self._voice_bus: Any = None
        self._voice_participants: set[tuple[int, str, str]] = set()
        self._inbox_cursor: int = 0
        self._briefing_chat_cursor: int = 0
        self._last_chat_wall_ts: float | None = None
        self.session_started_wall: float = time.time()
        self.session_started_mono: float = time.monotonic()
        self._current_room_name: str | None = None
        self._room_entered_mono: float = self.session_started_mono
        self._ally_motion: dict[Any, dict[str, Any]] = {}
        self.requests_served: int = 0
        self.last_activity_mono: float = time.monotonic()

    def _touch(self) -> None:
        self.requests_served += 1
        self.last_activity_mono = time.monotonic()

    def _effective_seat(self) -> int:
        if self.client.seat >= 1:
            return int(self.client.seat)
        try:
            view = self.client.observe(capture=False)
            s = view.get("seat")
            if isinstance(s, int) and s >= 1:
                self.client.seat = s
                return s
        except Exception:
            pass
        return 1

    def wait_for_ui_open(self, timeout: float = 2.0, poll_sec: float = 0.03) -> tuple[bool, float, dict[str, Any]]:
        """Event-driven wait for QuestLog/Screen/Dialogue/Boon to open (replaces blind Start-Sleep)."""
        t0 = time.monotonic()
        deadline = t0 + max(0.05, float(timeout))
        poll = max(0.015, float(poll_sec))
        last_ui: dict[str, Any] = {}
        while True:
            try:
                last_ui = self.client.inspect_ui()
                if _is_ui_open(last_ui):
                    return True, round((time.monotonic() - t0) * 1000.0, 1), last_ui
            except FileNotFoundError:
                pass
            if time.monotonic() >= deadline:
                break
            time.sleep(poll)
        return False, round((time.monotonic() - t0) * 1000.0, 1), last_ui

    # ---------------------------------------------- compact status briefing --

    def build_briefing(self, *, advance_unread: bool = True) -> dict[str, Any]:
        """Synthesize a compact 4-dimension situational briefing (<1ms in-memory)."""
        with self._lock:
            now_wall = time.time()
            now_mono = time.monotonic()
            view = self.client.observe(capture=False)
            eff_seat = view.get("seat") if isinstance(view.get("seat"), int) and view.get("seat") >= 1 else self._effective_seat()
            room = view.get("room") if isinstance(view.get("room"), dict) else {}
            room_name = str(room.get("name") or "-")
            if room_name != self._current_room_name:
                self._current_room_name = room_name
                self._room_entered_mono = now_mono

            session_sec = max(0, int(round(now_mono - self.session_started_mono)))
            room_stay_sec = max(0, int(round(now_mono - self._room_entered_mono)))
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
            ally_info = self.client.inspect_ally_state()
            allies_brief: list[dict[str, Any]] = []
            for a in ally_info.get("allies") or []:
                if not isinstance(a, dict):
                    continue
                aseat = a.get("seat")
                ax = a.get("x")
                ay = a.get("y")
                moving = bool(a.get("moving"))
                prev = self._ally_motion.get(aseat)
                if prev is None:
                    self._ally_motion[aseat] = {"x": ax, "y": ay, "lastMoveMono": now_mono}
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
                        self._ally_motion[aseat] = {"x": ax, "y": ay, "lastMoveMono": now_mono}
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
            latest_chat_ts: float | None = self._last_chat_wall_ts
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
                    if idx >= self._briefing_chat_cursor and str(d.get("seat")) != str(eff_seat):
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
                    self._briefing_chat_cursor = len(raw_lines)
            if latest_chat_ts is not None:
                self._last_chat_wall_ts = latest_chat_ts
            last_chat_ago = (
                max(0, int(round(now_wall - latest_chat_ts))) if latest_chat_ts is not None else None
            )

            # 4. Compact room highlights (combat summary OR top `[!]` alerts & rewards)
            enemies = [e for e in (view.get("enemies") or []) if isinstance(e, dict)]
            in_combat = bool(room.get("encounterActive")) or len(enemies) > 0
            alerts_out: list[str] = []
            reward_count = 0
            if not in_combat:
                inter = self.client.inspect_interactables(limit=24)
                for it in inter.get("items") or []:
                    if not isinstance(it, dict):
                        continue
                    if it.get("kind") == "reward":
                        reward_count += 1
                    if it.get("hasAlert") and len(alerts_out) < 8:
                        lbl = it.get("displayName") or it.get("type") or it.get("kind") or "目标"
                        iid = f"#{it['id']}" if it.get("id") is not None else ""
                        d_it = it.get("useDist") if isinstance(it.get("useDist"), (int, float)) else it.get("dist")
                        d_s = f"({round(float(d_it))}px)" if isinstance(d_it, (int, float)) else ""
                        alerts_out.append(f"{lbl}[!]{iid}{d_s}")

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
                },
            }

    def format_briefing_text(self, *, advance_unread: bool = True) -> str:
        """Render the 4-line ultra-compact situational briefing (~80-110 tokens)."""
        b = self.build_briefing(advance_unread=advance_unread)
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
                parts_h.append(f"Rewards={hl['rewards']}")
            hl_s = " | ".join(parts_h) if parts_h else "Alerts=none"

        line4 = f"{unread_s} | {hl_s}"
        return "\n".join((line1, line2, line3, line4))

    def _safe_briefing_text(self, *, advance_unread: bool = True) -> str | None:
        try:
            return self.format_briefing_text(advance_unread=advance_unread)
        except Exception:
            return None

    def tool_briefing(self, *, fmt: str = "text", advance_unread: bool = True) -> str:
        with self._lock:
            self._touch()
            if fmt == "json":
                return json.dumps(self.build_briefing(advance_unread=advance_unread), ensure_ascii=False, indent=2)
            return self.format_briefing_text(advance_unread=advance_unread)

    # ------------------------------------------------- high-level operations --

    def tool_observe(self, *, fmt: str = "text", capture: bool = False) -> str:
        with self._lock:
            self._touch()
            view = self.client.observe(capture=bool(capture))
            if fmt == "json":
                return json.dumps(view, ensure_ascii=False, indent=2)
            return cli.format_observe_text(view)

    def tool_interactables(
        self,
        *,
        kind: str | None = None,
        alert_only: bool = False,
        near_seat: int | None = None,
        limit: int | None = 24,
        fmt: str = "text",
    ) -> str:
        with self._lock:
            self._touch()
            res = self.client.inspect_interactables(
                kind=kind,
                alert_only=bool(alert_only),
                near_seat=near_seat,
                limit=limit,
            )
            if fmt == "json":
                return json.dumps(res, ensure_ascii=False, indent=2)
            return format_interactables_text(res)

    def tool_ally_state(
        self,
        *,
        seat: int | None = None,
        name: str | None = None,
        fmt: str = "text",
    ) -> str:
        with self._lock:
            self._touch()
            res = self.client.inspect_ally_state(seat=seat, name=name)
            if fmt == "json":
                return json.dumps(res, ensure_ascii=False, indent=2)
            return format_ally_state_text(res)

    def tool_navigate(
        self,
        *,
        target_id: int | None = None,
        name: str | None = None,
        kind: str | None = None,
        alert_only: bool = False,
        x: float | None = None,
        y: float | None = None,
        reach: float = 145.0,
        timeout: float = 20.0,
    ) -> dict[str, Any]:
        with self._lock:
            self._touch()
            res = self.client.navigate_to(
                target_id=int(target_id) if target_id is not None else None,
                name=name,
                kind=kind,
                alert_only=bool(alert_only),
                x=float(x) if x is not None else None,
                y=float(y) if y is not None else None,
                reach=float(reach),
                timeout=float(timeout),
                step_sec=0.06,
            )
            brief = self._safe_briefing_text(advance_unread=True)
            if brief:
                res["briefing"] = brief
            return res

    def tool_interact(
        self,
        *,
        target_id: int | None = None,
        name: str | None = None,
        kind: str | None = None,
        reach: float = 155.0,
        timeout: float = 20.0,
        wait_ui_sec: float = 2.0,
        fmt: str = "text",
    ) -> dict[str, Any]:
        """Atomically walk to target (optional), press Use, event-wait for UI open, and inspect UI."""
        with self._lock:
            self._touch()
            nav_res: dict[str, Any] | None = None
            if target_id is not None or name or kind:
                nav_res = self.client.navigate_to(
                    target_id=int(target_id) if target_id is not None else None,
                    name=name,
                    kind=kind,
                    reach=float(reach),
                    timeout=float(timeout),
                    step_sec=0.06,
                )
                if not nav_res.get("ok"):
                    return {"ok": False, "stage": "navigate", "navigation": nav_res}
            use_res = self.client.use(seconds=0.22)
            opened, wait_ms, ui_state = self.wait_for_ui_open(timeout=wait_ui_sec, poll_sec=0.03)
            out: dict[str, Any] = {
                "ok": True,
                "navigation": nav_res,
                "use": use_res,
                "uiOpened": opened,
                "uiWaitMs": wait_ms,
            }
            if fmt == "json":
                out["ui"] = ui_state
            else:
                out["uiSummary"] = cli.format_ui_text(ui_state) if ui_state else ""
            brief = self._safe_briefing_text(advance_unread=True)
            if brief:
                out["briefing"] = brief
            return out

    def tool_talk_npc(
        self,
        *,
        target_id: int | None = None,
        name: str | None = None,
        reach: float = 145.0,
        timeout: float = 24.0,
        line_dwell_sec: float = 0.75,
        default_choice: int = 1,
        max_pages: int = 25,
    ) -> dict[str, Any]:
        """Walk to NPC (optional), open dialogue, and advance all pages in-process with zero LLM turn gap."""
        with self._lock:
            self._touch()
            nav_res: dict[str, Any] | None = None
            ui_now = self.client.inspect_ui()
            dlg_active, _ = _is_dialogue_active(ui_now)

            if not dlg_active and (target_id is not None or name):
                nav_res = self.client.navigate_to(
                    target_id=int(target_id) if target_id is not None else None,
                    name=name,
                    kind="npc",
                    reach=float(reach),
                    timeout=float(timeout),
                    step_sec=0.06,
                )
                if not nav_res.get("ok"):
                    return {"ok": False, "stage": "navigate", "navigation": nav_res}

            ui_now = self.client.inspect_ui()
            dlg_active, _ = _is_dialogue_active(ui_now)
            wait_open_ms = 0.0
            if not dlg_active:
                self.client.use(seconds=0.22)
                t_open0 = time.monotonic()
                deadline_open = t_open0 + 2.2
                while time.monotonic() < deadline_open:
                    ui_now = self.client.inspect_ui()
                    dlg_active, _ = _is_dialogue_active(ui_now)
                    if dlg_active:
                        break
                    time.sleep(0.03)
                wait_open_ms = round((time.monotonic() - t_open0) * 1000.0, 1)

            if not dlg_active:
                return {
                    "ok": False,
                    "stage": "open_dialogue",
                    "navigation": nav_res,
                    "waitOpenMs": wait_open_ms,
                    "reason": "dialogue_did_not_open",
                }

            pages: list[dict[str, Any]] = []
            dwell = max(0.0, min(3.0, float(line_dwell_sec)))
            last_recorded_sig: tuple[str, str] | None = None

            for step_idx in range(max(1, int(max_pages))):
                ui_now = self.client.inspect_ui()
                active, dlg = _is_dialogue_active(ui_now)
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

                if wfor == "choice" or choices:
                    self.client.talk("choose", k=int(default_choice), timeout=1.5)
                else:
                    self.client.talk("advance", timeout=1.5)

                # Event-poll for page transition or dialogue completion (replaces fixed post-sleep)
                t_trans = time.monotonic() + 0.45
                while time.monotonic() < t_trans:
                    time.sleep(0.03)
                    ui_after = self.client.inspect_ui()
                    act_after, dlg_after = _is_dialogue_active(ui_after)
                    if not act_after:
                        break
                    sig_after = (
                        str(dlg_after.get("speakerDisplayName") or dlg_after.get("speaker") or "-"),
                        str(dlg_after.get("text") or dlg_after.get("textKey") or ""),
                    )
                    if sig_after != sig and sig_after[1]:
                        break

            final_active, _ = _is_dialogue_active(self.client.inspect_ui())
            out_talk: dict[str, Any] = {
                "ok": True,
                "navigation": nav_res,
                "waitOpenMs": wait_open_ms,
                "completed": not final_active,
                "pagesRead": len(pages),
                "transcript": pages,
            }
            brief = self._safe_briefing_text(advance_unread=True)
            if brief:
                out_talk["briefing"] = brief
            return out_talk

    def tool_ui_inspect(self, *, fmt: str = "text") -> str:
        with self._lock:
            self._touch()
            ui_state = self.client.inspect_ui()
            if fmt == "json":
                return json.dumps(ui_state, ensure_ascii=False, indent=2)
            return cli.format_ui_text(ui_state)

    def tool_ui_batch(
        self,
        *,
        ops: list[dict[str, Any]],
        screen: str | None = None,
        dwell_sec: float = 0.55,
        inspect_after: bool = True,
        fmt: str = "text",
    ) -> dict[str, Any]:
        """Execute a sequence of UI select/click/scroll/close operations in one resident call."""
        with self._lock:
            self._touch()
            results: list[dict[str, Any]] = []
            base_dwell = max(0.0, min(3.0, float(dwell_sec)))
            for idx, op in enumerate(ops or []):
                if not isinstance(op, dict):
                    continue
                act = str(op.get("action") or op.get("op") or "").strip().lower()
                tgt = op.get("target")
                scr = str(op.get("screen") or screen or "").strip() or None
                step_dwell = float(op["dwellSec"]) if isinstance(op.get("dwellSec"), (int, float)) else base_dwell

                if act == "select":
                    if tgt is None:
                        return {"ok": False, "failedStep": idx, "error": "select requires target", "results": results}
                    res = self.client.screen_select(tgt, screen_name=scr)
                elif act == "click":
                    if tgt is None:
                        return {"ok": False, "failedStep": idx, "error": "click requires target", "results": results}
                    res = self.client.screen_click(tgt, screen_name=scr)
                elif act == "scroll":
                    if tgt is None:
                        return {"ok": False, "failedStep": idx, "error": "scroll requires direction", "results": results}
                    res = self.client.screen_scroll(str(tgt), screen_name=scr)
                elif act == "close":
                    res = self.client.close_screen(screen_name=scr or (str(tgt) if tgt else None))
                elif act == "inspect":
                    ui_s = self.client.inspect_ui()
                    res = {"ok": True, "ui": ui_s if fmt == "json" else cli.format_ui_text(ui_s)}
                else:
                    return {"ok": False, "failedStep": idx, "error": f"unknown ui action: {act}", "results": results}

                results.append({"step": idx, "action": act, "target": tgt, **res})
                if not res.get("ok", False):
                    return {"ok": False, "failedStep": idx, "results": results}
                if act == "close":
                    # Wait briefly (~60-200ms) for fade-out to clear ActiveScreens in player-observe.json
                    t_close = time.monotonic() + 0.40
                    while time.monotonic() < t_close:
                        ui_chk = self.client.inspect_ui()
                        open_scrs = [str(s) for s in (ui_chk.get("activeScreens") or [])]
                        if not open_scrs or (scr and scr not in open_scrs):
                            break
                        time.sleep(0.025)
                elif step_dwell > 0 and idx + 1 < len(ops):
                    time.sleep(step_dwell)

            out: dict[str, Any] = {"ok": True, "count": len(results), "results": results}
            if inspect_after:
                ui_after = self.client.inspect_ui()
                if fmt == "json":
                    out["ui"] = ui_after
                else:
                    out["uiSummary"] = cli.format_ui_text(ui_after)
            brief = self._safe_briefing_text(advance_unread=True)
            if brief:
                out["briefing"] = brief
            return out

    def _ensure_voice_bus(self, seat: int, sender_name: str, voice_id: str) -> Any:
        import party_voice_bus as pvb
        import voice_pack as vp

        if self._voice_bus is None:
            rx_path = self.profile_dir / "party-voice-rx.jsonl"
            tx_path = self.profile_dir / "party-voice-tx.jsonl"
            tr = pvb.ClientRelayFileTransport(rx_path, tx_path)
            self._voice_bus = pvb.PartyVoiceBus(tr, playback=pvb.PlaybackPolicy(mode="off"))
        key = (seat, sender_name, voice_id)
        if key not in self._voice_participants:
            pack = vp.VoicePackRegistry.default().get(voice_id)
            self._voice_bus.add_participant(seat, sender_name, pack, kind="agent")
            self._voice_participants.add(key)
        return self._voice_bus

    def tool_party_say(
        self,
        *,
        text: str,
        sender_name: str | None = None,
        voice_id: str | None = None,
        seat: int | None = None,
    ) -> dict[str, Any]:
        """Publish an in-game partyVoice subtitle line via the warm resident PartyVoiceBus."""
        with self._lock:
            self._touch()
            eff_seat = int(seat) if (seat is not None and int(seat) >= 1) else self._effective_seat()
            eff_name = (sender_name or self.default_sender_name or f"Seat{eff_seat}").strip()
            eff_voice = (
                voice_id
                or self.default_voice_id
                or DEFAULT_VOICE_BY_SEAT.get(eff_seat, "starlight_catgirl")
            ).strip()
            clean_text = bb.sanitize_hades2_zh_text(str(text or "").strip())
            if not clean_text:
                return {"ok": False, "error": "empty_text"}
            bus = self._ensure_voice_bus(eff_seat, eff_name, eff_voice)
            ev = bus.publish_final(eff_seat, None, clean_text, source="agent")
            self._last_chat_wall_ts = time.time()
            return {"ok": True, "event": ev.to_dict()}

    def tool_party_inbox(
        self,
        *,
        limit: int = 20,
        only_new: bool = False,
    ) -> dict[str, Any]:
        """Read received in-game partyVoice chat messages cleanly without inline Python scripts."""
        with self._lock:
            self._touch()
            rx_path = self.profile_dir / "party-voice-rx.jsonl"
            messages: list[dict[str, Any]] = []
            if rx_path.is_file():
                raw_lines = rx_path.read_text(encoding="utf-8", errors="replace").splitlines()
                start_idx = self._inbox_cursor if only_new else 0
                for raw in raw_lines[start_idx:]:
                    raw = raw.strip()
                    if not raw:
                        continue
                    try:
                        d = json.loads(raw)
                    except ValueError:
                        continue
                    if isinstance(d, dict) and d.get("kind") == "final":
                        messages.append(
                            {
                                "seat": d.get("seat"),
                                "senderName": d.get("senderName"),
                                "text": d.get("text"),
                                "ts": d.get("ts"),
                                "utteranceId": d.get("utteranceId"),
                            }
                        )
                self._inbox_cursor = len(raw_lines)
                self._briefing_chat_cursor = max(self._briefing_chat_cursor, len(raw_lines))
            if limit and limit > 0:
                messages = messages[-int(limit) :]
            formatted = "\n".join(
                f"[{m.get('seat')}] {m.get('senderName')}: {m.get('text')}" for m in messages
            )
            return {"ok": True, "count": len(messages), "messages": messages, "formatted": formatted}

    def call_named_tool(self, name: str, arguments: dict[str, Any] | None = None) -> Any:
        args = dict(arguments or {})
        if name == "player_briefing":
            return self.tool_briefing(
                fmt=str(args.get("format") or "text"),
                advance_unread=bool(args.get("advance_unread", True)),
            )
        if name == "player_observe":
            return self.tool_observe(
                fmt=str(args.get("format") or "text"),
                capture=bool(args.get("capture", False)),
            )
        if name == "player_interactables":
            return self.tool_interactables(
                kind=args.get("kind"),
                alert_only=bool(args.get("alert_only", False)),
                near_seat=int(args["near_seat"]) if args.get("near_seat") is not None else None,
                limit=int(args["limit"]) if args.get("limit") is not None else 24,
                fmt=str(args.get("format") or "text"),
            )
        if name == "player_ally_state":
            return self.tool_ally_state(
                seat=int(args["seat"]) if args.get("seat") is not None else None,
                name=args.get("name"),
                fmt=str(args.get("format") or "text"),
            )
        if name == "player_navigate":
            return self.tool_navigate(
                target_id=int(args["target_id"]) if args.get("target_id") is not None else None,
                name=args.get("name"),
                kind=args.get("kind"),
                alert_only=bool(args.get("alert_only", False)),
                x=float(args["x"]) if args.get("x") is not None else None,
                y=float(args["y"]) if args.get("y") is not None else None,
                reach=float(args.get("reach", 145.0)),
                timeout=float(args.get("timeout", 20.0)),
            )
        if name == "player_interact":
            return self.tool_interact(
                target_id=int(args["target_id"]) if args.get("target_id") is not None else None,
                name=args.get("name"),
                kind=args.get("kind"),
                reach=float(args.get("reach", 155.0)),
                timeout=float(args.get("timeout", 20.0)),
                wait_ui_sec=float(args.get("wait_ui_sec", 2.0)),
                fmt=str(args.get("format") or "text"),
            )
        if name == "player_talk_npc":
            return self.tool_talk_npc(
                target_id=int(args["target_id"]) if args.get("target_id") is not None else None,
                name=args.get("name"),
                reach=float(args.get("reach", 145.0)),
                timeout=float(args.get("timeout", 24.0)),
                line_dwell_sec=float(args.get("line_dwell_sec", 0.75)),
                default_choice=int(args.get("default_choice", 1)),
                max_pages=int(args.get("max_pages", 25)),
            )
        if name == "player_ui_inspect":
            return self.tool_ui_inspect(fmt=str(args.get("format") or "text"))
        if name == "player_ui_batch":
            return self.tool_ui_batch(
                ops=list(args.get("ops") or []),
                screen=args.get("screen"),
                dwell_sec=float(args.get("dwell_sec", 0.55)),
                inspect_after=bool(args.get("inspect_after", True)),
                fmt=str(args.get("format") or "text"),
            )
        if name == "player_party_say":
            return self.tool_party_say(
                text=str(args.get("text") or ""),
                sender_name=args.get("sender_name"),
                voice_id=args.get("voice_id"),
                seat=int(args["seat"]) if args.get("seat") is not None else None,
            )
        if name == "player_party_inbox":
            return self.tool_party_inbox(
                limit=int(args.get("limit", 20)),
                only_new=bool(args.get("only_new", False)),
            )
        if name == "player_boon_choose":
            with self._lock:
                self._touch()
                return self.client.boon_choose(args["choice"], opportunity=args.get("opportunity"))
        if name == "player_door_vote":
            with self._lock:
                self._touch()
                door_id = int(args["door_id"]) if args.get("door_id") is not None else None
                return self.client.door_vote(str(args["op"]), door_id=door_id)
        raise ValueError(f"Unknown player tool: {name}")

    def run_cli_argv(self, argv: list[str]) -> tuple[int, str, str]:
        """Execute standard `cli.py` argv inside the warm daemon reusing `self.client`."""
        with self._lock:
            self._touch()
            out_buf = io.StringIO()
            err_buf = io.StringIO()
            rc = 1
            try:
                with contextlib.redirect_stdout(out_buf), contextlib.redirect_stderr(err_buf):
                    cli._reject_cheat_if_any(argv)
                    parser = cli.build_parser()
                    parsed = parser.parse_args(argv)
                    target_client = self.client
                    if parsed.profile_dir and Path(parsed.profile_dir).resolve() != self.profile_dir:
                        target_client = cli.PlayerSeatClient(
                            seat=parsed.seat,
                            trio_root=parsed.trio_root,
                            profile_dir=parsed.profile_dir,
                            state_dir=parsed.state_dir,
                        )
                    rc = cli.dispatch_parsed_args(target_client, parsed, daemon=self)
            except SystemExit as exc:
                code = exc.code
                if code is None:
                    rc = 0
                elif isinstance(code, int):
                    rc = code
                else:
                    err_buf.write(f"{code}\n")
                    rc = 1
            except Exception as exc:
                err_buf.write(f"{type(exc).__name__}: {exc}\n")
                rc = 1
            return rc, out_buf.getvalue(), err_buf.getvalue()


# --------------------------------------------------------- MCP tool schemas --

MCP_TOOLS_SCHEMA: list[dict[str, Any]] = [
    {
        "name": "player_briefing",
        "description": "Fast 4-line situational briefing (<1ms): time/room stay, own coords/screen, teammate proximity tier (就在身边/同屏附近/同图远处/异图) + coords + idleSec + nearby activity, unread chat messages, and room `[!]` alerts. Query before speaking about meeting/location if you have not just received a trailing briefing.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "format": {"type": "string", "enum": ["text", "json"], "default": "text"},
                "advance_unread": {"type": "boolean", "default": True},
            },
        },
    },
    {
        "name": "player_observe",
        "description": "Read pure-player room, hero, nearby interactables, doors, and active modal UI state.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "format": {"type": "string", "enum": ["text", "json"], "default": "text"},
                "capture": {"type": "boolean", "default": False},
            },
        },
    },
    {
        "name": "player_interactables",
        "description": "Query unified room interactables (NPCs, facilities like QuestLog, doors, rewards, weapons). Defaults to compact text.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "kind": {"type": "string", "description": "Optional filter: npc|facility|door|reward|weapon|shop"},
                "alert_only": {"type": "boolean", "default": False},
                "limit": {"type": "integer", "default": 24},
                "format": {"type": "string", "enum": ["text", "json"], "default": "text"},
            },
        },
    },
    {
        "name": "player_ally_state",
        "description": "Inspect player-visible coordinates, distance, room, HP, and weapon of teammates.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "seat": {"type": "integer"},
                "name": {"type": "string"},
                "format": {"type": "string", "enum": ["text", "json"], "default": "text"},
            },
        },
    },
    {
        "name": "player_navigate",
        "description": "Walk smoothly to a target interactable (by ObjectId or name) or (x, y) using native Hades II pathfinding.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "target_id": {"type": "integer", "description": "Target interactable ObjectId"},
                "name": {"type": "string", "description": "Substring match on displayName/type (e.g. QuestLog, NPC_Dora)"},
                "kind": {"type": "string"},
                "x": {"type": "number"},
                "y": {"type": "number"},
                "reach": {"type": "number", "default": 145.0},
                "timeout": {"type": "number", "default": 20.0},
            },
        },
    },
    {
        "name": "player_interact",
        "description": "Walk to a facility/interactable (e.g. QuestLog), press Use, event-wait for the UI screen to open (no blind sleep), and return compact UI details.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "target_id": {"type": "integer"},
                "name": {"type": "string"},
                "kind": {"type": "string"},
                "reach": {"type": "number", "default": 155.0},
                "timeout": {"type": "number", "default": 20.0},
                "wait_ui_sec": {"type": "number", "default": 2.0},
                "format": {"type": "string", "enum": ["text", "json"], "default": "text"},
            },
        },
    },
    {
        "name": "player_talk_npc",
        "description": "Walk to an NPC, start conversation, and advance through all dialogue lines in-process with natural subtitle pacing, returning the full dialogue transcript.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "target_id": {"type": "integer", "description": "NPC ObjectId"},
                "name": {"type": "string", "description": "NPC name or type substring (e.g. 赫卡忒, 朵拉, NPC_Hecate_01)"},
                "reach": {"type": "number", "default": 145.0},
                "timeout": {"type": "number", "default": 24.0},
                "line_dwell_sec": {"type": "number", "default": 0.75},
                "default_choice": {"type": "integer", "default": 1},
            },
        },
    },
    {
        "name": "player_ui_inspect",
        "description": "Inspect currently open UI screens (QuestLog entries/rewards, NPC Dialogue, BoonMenu).",
        "inputSchema": {
            "type": "object",
            "properties": {
                "format": {"type": "string", "enum": ["text", "json"], "default": "text"},
            },
        },
    },
    {
        "name": "player_ui_batch",
        "description": "Execute multiple UI actions (select, click, scroll, close) sequentially in one resident call with zero process startup overhead.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "screen": {"type": "string", "description": "Optional screen name such as QuestLog"},
                "dwell_sec": {"type": "number", "default": 0.55},
                "inspect_after": {"type": "boolean", "default": True},
                "format": {"type": "string", "enum": ["text", "json"], "default": "text"},
                "ops": {
                    "type": "array",
                    "items": {
                        "type": "object",
                        "properties": {
                            "action": {"type": "string", "enum": ["select", "click", "scroll", "close", "inspect"]},
                            "target": {"type": "string", "description": "Item index like #1, quest name like QuestUnlockMoros, or scroll direction"},
                            "screen": {"type": "string"},
                            "dwellSec": {"type": "number"},
                        },
                        "required": ["action"],
                    },
                },
            },
            "required": ["ops"],
        },
    },
    {
        "name": "player_party_say",
        "description": "Send an in-game partyVoice subtitle line to teammates (relayed live across co-op clients).",
        "inputSchema": {
            "type": "object",
            "properties": {
                "text": {"type": "string", "description": "Single-line Chinese utterance (14-36 chars, no emoji)"},
                "sender_name": {"type": "string"},
                "voice_id": {"type": "string"},
            },
            "required": ["text"],
        },
    },
    {
        "name": "player_party_inbox",
        "description": "Read received in-game partyVoice chat messages from teammates.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "limit": {"type": "integer", "default": 20},
                "only_new": {"type": "boolean", "default": False},
            },
        },
    },
    {
        "name": "player_boon_choose",
        "description": "Choose a boon option (1-based index or trait name) on an open BoonMenu.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "choice": {"type": "string"},
                "opportunity": {"type": "string"},
            },
            "required": ["choice"],
        },
    },
    {
        "name": "player_door_vote",
        "description": "Start, confirm, or cancel an exit door vote.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "op": {"type": "string", "enum": ["start", "confirm", "cancel"]},
                "door_id": {"type": "integer"},
            },
            "required": ["op"],
        },
    },
]


def build_player_mcp_server_spec(
    *,
    profile_dir: str | Path,
    seat: int = 0,
    sender_name: str | None = None,
    voice_id: str | None = None,
    server_name: str = SERVER_NAME,
    python_exe: str | None = None,
) -> dict[str, Any]:
    """Build an ACP `session/new` `mcpServers` entry launching this resident stdio server."""
    args = [
        "-u",
        str(Path(__file__).resolve()),
        "--mcp-stdio",
        "--seat",
        str(int(seat)),
        "--profile-dir",
        str(Path(profile_dir).resolve()),
    ]
    if sender_name:
        args.extend(["--sender-name", str(sender_name)])
    if voice_id:
        args.extend(["--voice-id", str(voice_id)])
    return {
        "name": server_name,
        "command": python_exe or sys.executable,
        "args": args,
        "env": [],
    }


def handle_mcp_request(daemon: PlayerSeatDaemon, req: dict[str, Any]) -> dict[str, Any] | None:
    """Process a single MCP JSON-RPC 2.0 message and return response dict (or None for notifications)."""
    method = req.get("method")
    rid = req.get("id")
    params = req.get("params") if isinstance(req.get("params"), dict) else {}

    if rid is None:
        return None

    if method == "initialize":
        return {
            "jsonrpc": "2.0",
            "id": rid,
            "result": {
                "protocolVersion": MCP_PROTOCOL_VERSION,
                "capabilities": {"tools": {}},
                "serverInfo": {"name": SERVER_NAME, "version": SERVER_VERSION},
            },
        }
    if method == "ping":
        return {"jsonrpc": "2.0", "id": rid, "result": {}}
    if method == "tools/list":
        return {"jsonrpc": "2.0", "id": rid, "result": {"tools": MCP_TOOLS_SCHEMA}}
    if method == "tools/call":
        tool_name = str(params.get("name") or "")
        tool_args = params.get("arguments") if isinstance(params.get("arguments"), dict) else {}
        stray_out = io.StringIO()
        try:
            with contextlib.redirect_stdout(stray_out):
                res = daemon.call_named_tool(tool_name, tool_args)
            txt = res if isinstance(res, str) else json.dumps(res, ensure_ascii=False, indent=2)
            return {
                "jsonrpc": "2.0",
                "id": rid,
                "result": {
                    "content": [{"type": "text", "text": txt}],
                    "isError": bool(isinstance(res, dict) and res.get("ok") is False),
                },
            }
        except Exception as exc:
            return {
                "jsonrpc": "2.0",
                "id": rid,
                "result": {
                    "content": [{"type": "text", "text": f"{type(exc).__name__}: {exc}"}],
                    "isError": True,
                },
            }

    # Explicit -32601 triggers instant fallback from optional MCP extensions like `server/discover`
    return {
        "jsonrpc": "2.0",
        "id": rid,
        "error": {"code": -32601, "message": f"Method not found: {method}"},
    }


def run_mcp_stdio(daemon: PlayerSeatDaemon) -> int:
    """Run persistent MCP JSON-RPC 2.0 server over stdin/stdout."""
    real_stdout = sys.stdout
    for raw_line in sys.stdin:
        line = raw_line.strip()
        if not line:
            continue
        try:
            req = json.loads(line)
        except ValueError:
            continue
        if not isinstance(req, dict):
            continue
        resp = handle_mcp_request(daemon, req)
        if resp is not None:
            real_stdout.write(json.dumps(resp, ensure_ascii=False) + "\n")
            real_stdout.flush()
    return 0


# ------------------------------------------------ Loopback TCP IPC Server --


class _ThreadingTcpServer(socketserver.ThreadingMixIn, socketserver.TCPServer):
    allow_reuse_address = True
    daemon_threads = True


class PlayerTcpDaemonServer:
    """Per-seat loopback TCP JSON-RPC server (`127.0.0.1:<ephemeral_port>`)."""

    def __init__(self, daemon: PlayerSeatDaemon, *, host: str = "127.0.0.1", port: int = 0, idle_timeout: float = 1800.0):
        self.daemon = daemon
        self.token = secrets.token_hex(16)
        self.idle_timeout = max(5.0, float(idle_timeout))
        self.started_at = time.time()
        self._shutdown_requested = threading.Event()
        parent = self

        class Handler(socketserver.StreamRequestHandler):
            def handle(self) -> None:
                for raw in self.rfile:
                    line = raw.decode("utf-8", errors="replace").strip()
                    if not line:
                        continue
                    resp = parent._dispatch_line(line)
                    self.wfile.write((json.dumps(resp, ensure_ascii=False) + "\n").encode("utf-8"))
                    self.wfile.flush()
                    if parent._shutdown_requested.is_set():
                        break

        self._server = _ThreadingTcpServer((host, int(port)), Handler)
        addr = self._server.server_address
        self.host = str(addr[0])
        self.port = int(addr[1])
        self.meta_path = self.daemon.profile_dir / DAEMON_META_FILENAME

    def _write_meta(self) -> None:
        meta = {
            "pid": os.getpid(),
            "host": self.host,
            "port": self.port,
            "token": self.token,
            "profileDir": str(self.daemon.profile_dir),
            "seat": self.daemon.seat_arg,
            "startedAt": round(self.started_at, 3),
        }
        cli._atomic_write_text(self.meta_path, json.dumps(meta, ensure_ascii=False, indent=2) + "\n")

    def _cleanup_meta(self) -> None:
        cur = read_daemon_meta(self.daemon.profile_dir)
        if cur and cur.get("token") == self.token:
            try:
                self.meta_path.unlink()
            except OSError:
                pass

    def _dispatch_line(self, line: str) -> dict[str, Any]:
        try:
            req = json.loads(line)
        except ValueError:
            return {"ok": False, "error": "invalid_json"}
        if not isinstance(req, dict):
            return {"ok": False, "error": "invalid_request"}
        rid = req.get("id")
        if req.get("token") != self.token:
            return {"id": rid, "ok": False, "error": "unauthorized"}

        method = str(req.get("method") or "")
        params = req.get("params") if isinstance(req.get("params"), dict) else {}

        if method == "ping":
            self.daemon._touch()
            return {
                "id": rid,
                "ok": True,
                "pid": os.getpid(),
                "port": self.port,
                "profileDir": str(self.daemon.profile_dir),
                "requestsServed": self.daemon.requests_served,
                "uptimeSec": round(time.time() - self.started_at, 2),
            }
        if method == "shutdown":
            self._shutdown_requested.set()
            threading.Thread(target=self._server.shutdown, daemon=True).start()
            return {"id": rid, "ok": True, "shuttingDown": True}
        if method == "cli_argv":
            argv = params.get("argv")
            if not isinstance(argv, list):
                return {"id": rid, "ok": False, "error": "argv_must_be_list"}
            rc, out_s, err_s = self.daemon.run_cli_argv([str(x) for x in argv])
            return {"id": rid, "ok": rc == 0, "exitCode": rc, "stdout": out_s, "stderr": err_s}
        if method == "call_tool":
            tname = str(params.get("name") or "")
            targs = params.get("arguments") if isinstance(params.get("arguments"), dict) else {}
            try:
                res = self.daemon.call_named_tool(tname, targs)
                return {"id": rid, "ok": True, "result": res}
            except Exception as exc:
                return {"id": rid, "ok": False, "error": f"{type(exc).__name__}: {exc}"}
        return {"id": rid, "ok": False, "error": f"unknown_method:{method}"}

    def start_in_thread(self) -> None:
        self._write_meta()
        threading.Thread(target=self._server.serve_forever, name=f"player-tcp-{self.port}", daemon=True).start()

    def serve_forever(self) -> int:
        self._write_meta()

        def _idle_watchdog() -> None:
            while not self._shutdown_requested.is_set():
                if (time.monotonic() - self.daemon.last_activity_mono) > self.idle_timeout:
                    self._shutdown_requested.set()
                    self._server.shutdown()
                    return
                time.sleep(1.0)

        threading.Thread(target=_idle_watchdog, name="player-daemon-watchdog", daemon=True).start()
        try:
            self._server.serve_forever()
        finally:
            self._server.server_close()
            self._cleanup_meta()
        return 0

    def close(self) -> None:
        self._shutdown_requested.set()
        try:
            self._server.shutdown()
        except Exception:
            pass
        try:
            self._server.server_close()
        except Exception:
            pass
        self._cleanup_meta()


def daemon_status(profile_dir: str | Path) -> dict[str, Any]:
    pdir = Path(profile_dir).resolve()
    meta = read_daemon_meta(pdir)
    if meta is None:
        return {"ok": True, "running": False, "profileDir": str(pdir)}
    pong = daemon_rpc(pdir, "ping", connect_timeout=0.25, read_timeout=1.5)
    if pong and pong.get("ok"):
        return {"ok": True, "running": True, **pong}
    return {"ok": True, "running": False, "staleMeta": True, "profileDir": str(pdir)}


def stop_daemon(profile_dir: str | Path, timeout: float = 3.0) -> dict[str, Any]:
    pdir = Path(profile_dir).resolve()
    meta = read_daemon_meta(pdir)
    if meta is None:
        return {"ok": True, "stopped": False, "reason": "not_running"}
    resp = daemon_rpc(pdir, "shutdown", connect_timeout=0.25, read_timeout=1.5)
    deadline = time.monotonic() + max(0.2, float(timeout))
    meta_path = pdir / DAEMON_META_FILENAME
    while time.monotonic() < deadline and meta_path.exists():
        time.sleep(0.03)
    if meta_path.exists():
        try:
            meta_path.unlink()
        except OSError:
            pass
    return {"ok": True, "stopped": True, "reply": resp}


def spawn_background_daemon(
    profile_dir: str | Path,
    *,
    seat: int = 0,
    sender_name: str | None = None,
    voice_id: str | None = None,
    idle_timeout: float = 1800.0,
    wait_ready_sec: float = 5.0,
) -> dict[str, Any]:
    """Ensure a resident TCP player daemon is running for `profile_dir`, spawning one if needed."""
    pdir = Path(profile_dir).resolve()
    pdir.mkdir(parents=True, exist_ok=True)
    cur = daemon_status(pdir)
    if cur.get("running"):
        return {"ok": True, "alreadyRunning": True, **cur}

    cmd = [
        sys.executable,
        "-u",
        str(Path(__file__).resolve()),
        "--tcp-daemon",
        "--seat",
        str(int(seat)),
        "--profile-dir",
        str(pdir),
        "--idle-timeout",
        str(float(idle_timeout)),
    ]
    if sender_name:
        cmd.extend(["--sender-name", str(sender_name)])
    if voice_id:
        cmd.extend(["--voice-id", str(voice_id)])

    kwargs: dict[str, Any] = {
        "stdin": subprocess.DEVNULL,
        "stdout": subprocess.DEVNULL,
        "stderr": subprocess.DEVNULL,
        "cwd": str(pdir),
    }
    if os.name == "nt":
        flags = getattr(subprocess, "CREATE_NO_WINDOW", 0x08000000) | getattr(
            subprocess, "DETACHED_PROCESS", 0x00000008
        )
        kwargs["creationflags"] = flags
    else:
        kwargs["start_new_session"] = True

    proc = subprocess.Popen(cmd, **kwargs)
    deadline = time.monotonic() + max(0.5, float(wait_ready_sec))
    while time.monotonic() < deadline:
        st = daemon_status(pdir)
        if st.get("running"):
            return {"ok": True, "spawned": True, **st}
        if proc.poll() is not None:
            return {"ok": False, "error": f"daemon_exited_early:{proc.returncode}"}
        time.sleep(0.03)
    return {"ok": False, "error": "daemon_ready_timeout", "pid": proc.pid}


def build_arg_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(prog="player_daemon", description="H2T Resident Pure-Player IPC & MCP Server")
    mode = p.add_mutually_exclusive_group(required=True)
    mode.add_argument("--mcp-stdio", action="store_true", help="Run as resident MCP stdio JSON-RPC 2.0 server")
    mode.add_argument("--tcp-daemon", action="store_true", help="Run as resident loopback TCP JSON-RPC daemon")
    p.add_argument("--profile-dir", required=True, help="Guest Hades2Together bridge/profile directory")
    p.add_argument("--seat", type=int, default=0)
    p.add_argument("--trio-root", default=None)
    p.add_argument("--state-dir", default=None)
    p.add_argument("--sender-name", default=None)
    p.add_argument("--voice-id", default=None)
    p.add_argument("--idle-timeout", type=float, default=1800.0)
    return p


def main(argv: list[str] | None = None) -> int:
    args = build_arg_parser().parse_args(argv)
    daemon = PlayerSeatDaemon(
        profile_dir=args.profile_dir,
        seat=args.seat,
        trio_root=args.trio_root,
        state_dir=args.state_dir,
        sender_name=args.sender_name,
        voice_id=args.voice_id,
    )
    if args.mcp_stdio:
        return run_mcp_stdio(daemon)
    srv = PlayerTcpDaemonServer(daemon, idle_timeout=args.idle_timeout)
    return srv.serve_forever()


if __name__ == "__main__":
    raise SystemExit(main())
