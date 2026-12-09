"""Resident pure-player IPC daemon & MCP stdio server for H2T D094.

Eliminates repeated PowerShell + Python process cold-starts (~0.5-3.0s per step
under 3x Hades2.exe + OBS load) via two first-class resident IPC transports:

  1. MCP stdio JSON-RPC 2.0 (`--mcp-stdio`, implemented in `mcp_stdio.py`):
     Mounted directly in `AgyBrainSession` / `CliAgentSession` (`agy acp`
     `session/new` `mcpServers`). Communicates over persistent stdin/stdout
     pipes (<2 ms dispatch, zero `powershell.exe` or child `python.exe` spawns).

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
import io
import json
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
from briefing import BriefingTracker, format_briefing_dict  # noqa: E402
import dungeon_actions as da  # noqa: E402
from ipc_wire import DAEMON_META_FILENAME, daemon_rpc, read_daemon_meta  # noqa: E402
from mcp_stdio import (  # noqa: E402
    MCP_PROTOCOL_VERSION,
    MCP_TOOLS_SCHEMA,
    SERVER_NAME,
    SERVER_VERSION,
    build_player_mcp_server_spec,
    handle_mcp_request,
    run_mcp_stdio,
)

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
        self.briefing = BriefingTracker(self.profile_dir)
        self._motor_state: Any = None
        self._voice_bus: Any = None
        self._voice_participants: set[tuple[int, str, str]] = set()
        self._inbox_cursor: int = 0
        self.requests_served: int = 0
        self.last_activity_mono: float = time.monotonic()
        self._tool_in_flight: int = 0
        self._combat_hold: dict[str, Any] | None = None
        self._combat_reflex_started: bool = False

    @property
    def session_started_wall(self) -> float:
        return self.briefing.session_started_wall

    @property
    def session_started_mono(self) -> float:
        return self.briefing.session_started_mono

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
        with self._lock:
            return self.briefing.build_briefing(
                self.client,
                effective_seat=self._effective_seat(),
                advance_unread=advance_unread,
            )

    def format_briefing_text(self, *, advance_unread: bool = True) -> str:
        with self._lock:
            return format_briefing_dict(self.build_briefing(advance_unread=advance_unread))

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
            self.briefing.note_chat_sent()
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
                self.briefing.sync_chat_cursor(len(raw_lines))
            if limit and limit > 0:
                messages = messages[-int(limit) :]
            formatted = "\n".join(
                f"[{m.get('seat')}] {m.get('senderName')}: {m.get('text')}" for m in messages
            )
            return {"ok": True, "count": len(messages), "messages": messages, "formatted": formatted}

    def tool_boon_choose(
        self,
        *,
        choice: str | int,
        opportunity: str | None = None,
        wait_close_sec: float = 1.6,
    ) -> dict[str, Any]:
        """Choose a boon option on an open BoonMenu (or fallback choice screen), wait for close, and return [Briefing]."""
        with self._lock:
            self._touch()
            return da.execute_boon_choose(
                self.client,
                choice=choice,
                opportunity=opportunity,
                wait_close_sec=wait_close_sec,
                briefing_fn=lambda: self._safe_briefing_text(advance_unread=True),
            )

    def tool_claim_reward(
        self,
        *,
        target_id: int | None = None,
        name: str | None = None,
        reach: float = 125.0,
        timeout: float = 18.0,
        line_dwell_sec: float = 0.65,
    ) -> dict[str, Any]:
        """Walk to a dropped room reward, press Use, auto-advance Olympian greeting dialogue, and wait for BoonMenu or pickup."""
        with self._lock:
            self._touch()
            return da.execute_claim_reward(
                self.client,
                target_id=target_id,
                name=name,
                reach=reach,
                timeout=timeout,
                line_dwell_sec=line_dwell_sec,
                briefing_fn=lambda: self._safe_briefing_text(advance_unread=True),
            )

    def tool_enter_door(
        self,
        *,
        target_id: int | None = None,
        name: str | None = None,
        reach: float = 130.0,
        timeout: float = 20.0,
        wait_transition_sec: float = 35.0,
    ) -> dict[str, Any]:
        """Walk inside a hub or dungeon exit door's reach, trigger/confirm co-op departure, hold at door, and wait for room load."""
        with self._lock:
            self._touch()
            return da.execute_enter_door(
                self.client,
                target_id=target_id,
                name=name,
                reach=reach,
                timeout=timeout,
                wait_transition_sec=wait_transition_sec,
                briefing_fn=lambda: self._safe_briefing_text(advance_unread=True),
            )

    def tool_combat(
        self,
        *,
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
    ) -> dict[str, Any]:
        """Run an in-process 20 Hz pure-player combat loop backed by `motor_control.compute_motor_step`."""
        import motor_control as mc

        with self._lock:
            self._touch()
            eff_seat = self._effective_seat()
            if self._motor_state is None:
                sign = 1 if (eff_seat % 2 == 1) else -1
                self._motor_state = mc.MotorState(strafe_sign=sign, hub_unstuck_sign=sign)
            self._combat_hold = None
            res = da.execute_combat_loop(
                self.client,
                self._motor_state,
                profile_dir=self.profile_dir,
                eff_seat=eff_seat,
                chat_cursor_fn=lambda: int(self.briefing.chat_cursor),
                stance=stance,
                primary_skill=primary_skill,
                preferred_range=preferred_range,
                use_cast=use_cast,
                use_special=use_special,
                use_dash=use_dash,
                priority_targets=priority_targets,
                max_seconds=max_seconds,
                until=until,
                yield_on_chat=yield_on_chat,
                briefing_fn=lambda: self._safe_briefing_text(advance_unread=True),
            )
            if isinstance(res, dict) and res.get("status") == "ongoing" and res.get("encounterActive"):
                norm_st = res.get("stance") or "balanced"
                pref_rng = float(res.get("preferredRange") or 235.0)
                sk_s = str(res.get("primarySkill") or "primary")
                self._combat_hold = {
                    "room": str(res.get("room") or ""),
                    "expires_at": time.monotonic() + 18.0,
                    "base_plan": {
                        "combatTactic": {
                            "stance": norm_st,
                            "keepDistance": pref_rng,
                            "useCast": bool(use_cast),
                            "useSpecial": bool(use_special),
                            "useDash": bool(use_dash),
                            "priorityTargets": [str(x).strip() for x in (priority_targets or []) if str(x).strip()],
                        },
                        "combatPlan": {
                            "stance": norm_st,
                            "preferredRangePx": pref_rng,
                            "primarySkill": sk_s,
                        },
                    },
                    "fast_intent": {
                        "tool": "combat_engage",
                        "intent": "engage",
                        "attackKind": "special" if sk_s == "special" else ("cast" if sk_s == "cast" else "combo"),
                        "strafeSign": self._motor_state.strafe_sign,
                    },
                }
                self._ensure_combat_gap_reflex()
            return res

    def _ensure_combat_gap_reflex(self) -> None:
        if self._combat_reflex_started:
            return
        self._combat_reflex_started = True
        threading.Thread(
            target=self._combat_gap_reflex_loop,
            name=f"player-combat-gap-reflex-{self.seat_arg}",
            daemon=True,
        ).start()

    def _combat_gap_reflex_loop(self) -> None:
        import motor_control as mc

        while True:
            hold = self._combat_hold
            if hold is None:
                time.sleep(0.08)
                continue
            now_m = time.monotonic()
            if now_m >= float(hold.get("expires_at", 0.0)):
                self._combat_hold = None
                continue
            if self._tool_in_flight > 0 or not self._lock.acquire(blocking=False):
                time.sleep(0.04)
                continue
            try:
                if self._tool_in_flight > 0 or self._combat_hold is None:
                    continue
                view = self.client.observe(capture=False)
                room = view.get("room") if isinstance(view.get("room"), dict) else {}
                hero = view.get("hero") if isinstance(view.get("hero"), dict) else {}
                cur_room = str(room.get("name") or "")
                enemies = [e for e in (view.get("enemies") or []) if isinstance(e, dict)]
                enc_act = bool(room.get("encounterActive"))
                if (
                    (cur_room and hold.get("room") and cur_room != hold.get("room"))
                    or hero.get("alive") is False
                    or ((not enc_act) and len(enemies) == 0)
                ):
                    self._combat_hold = None
                    try:
                        self.client.stop()
                    except Exception:
                        pass
                    continue
                if len(enemies) == 0:
                    try:
                        self.client.stop()
                    except Exception:
                        pass
                    continue
                if self._motor_state is not None:
                    can_nav = hasattr(self.client, "nav_point") and hasattr(self.client, "nav_stop")
                    step = mc.compute_motor_step(
                        view,
                        hold["base_plan"],
                        hold["fast_intent"],
                        self._motor_state,
                        now=now_m,
                        skip_rewards=True,
                        nav_cache_dir=self.profile_dir,
                        allow_engine_nav=can_nav,
                    )
                    if step.get("type") == "nav_point" and can_nav:
                        gx_r = float(step["x"])
                        gy_r = float(step["y"])
                        greach_r = float(step.get("reach", 115.0))
                        cont_r = bool(step.get("continueToGoal"))
                        prev_g = hold.get("active_nav_goal")
                        last_g_at = float(hold.get("last_nav_at") or 0.0)
                        cell_sz_r = max(16.0, float(self._motor_state.avoider.CELL_SIZE))
                        if (
                            prev_g is None
                            or bool(prev_g[3]) != cont_r
                            or math.hypot(gx_r - prev_g[0], gy_r - prev_g[1]) >= cell_sz_r * 0.9
                            or (now_m - last_g_at) >= 0.90
                        ):
                            rpc_r = self.client.nav_point(gx_r, gy_r, greach_r, timeout=0.55, continue_to_goal=cont_r)
                            if isinstance(rpc_r, dict) and rpc_r.get("ok"):
                                hold["active_nav_goal"] = (gx_r, gy_r, greach_r, cont_r)
                                hold["last_nav_at"] = now_m
                    elif step.get("type") == "pad":
                        hold["active_nav_goal"] = None
                        toks = cli.normalize_intent_tokens(step.get("tokens"))
                        aim_cmd = step.get("aimDeg")
                        aim_f = float(aim_cmd) if isinstance(aim_cmd, (int, float)) else None
                        self.client.send_intent(
                            float(step["moveX"]),
                            float(step["moveY"]),
                            tokens=toks,
                            seconds=0.22,
                            aim_deg=aim_f,
                        )
            except Exception:
                pass
            finally:
                self._lock.release()
            time.sleep(0.055)

    def call_named_tool(self, name: str, arguments: dict[str, Any] | None = None) -> Any:
        t0 = time.monotonic()
        args = dict(arguments or {})
        err_msg: str | None = None
        res: Any = None
        if name in ("player_navigate", "player_enter_door", "player_claim_reward", "player_interact", "player_talk_npc"):
            self._combat_hold = None
        self._tool_in_flight += 1
        try:
            res = self._dispatch_named_tool(name, args)
            return res
        except Exception as exc:
            err_msg = f"{type(exc).__name__}: {exc}"
            raise
        finally:
            self._tool_in_flight = max(0, self._tool_in_flight - 1)
            try:
                rec: dict[str, Any] = {
                    "ts": round(time.time(), 3),
                    "tool": name,
                    "args": args,
                    "elapsedSec": round(time.monotonic() - t0, 3),
                }
                if err_msg is not None:
                    rec["ok"] = False
                    rec["error"] = err_msg
                elif isinstance(res, dict):
                    for k in ("ok", "status", "stage", "reason", "mode", "fromRoom", "toRoom", "doorId", "dist", "transitioned"):
                        if k in res:
                            rec[k] = res[k]
                if self.profile_dir and self.profile_dir.is_dir():
                    with (self.profile_dir / "mcp-tool-audit.jsonl").open("a", encoding="utf-8") as fa:
                        fa.write(json.dumps(rec, ensure_ascii=False) + "\n")
            except Exception:
                pass

    def _dispatch_named_tool(self, name: str, args: dict[str, Any]) -> Any:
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
            return self.tool_boon_choose(
                choice=args["choice"],
                opportunity=args.get("opportunity"),
            )
        if name == "player_door_vote":
            with self._lock:
                self._touch()
                door_id = int(args["door_id"]) if args.get("door_id") is not None else None
                return self.client.door_vote(str(args["op"]), door_id=door_id)
        if name == "player_enter_door":
            return self.tool_enter_door(
                target_id=int(args["target_id"]) if args.get("target_id") is not None else None,
                name=args.get("name"),
                reach=float(args.get("reach", 130.0)),
                timeout=float(args.get("timeout", 20.0)),
                wait_transition_sec=float(args.get("wait_transition_sec", 35.0)),
            )
        if name == "player_claim_reward":
            return self.tool_claim_reward(
                target_id=int(args["target_id"]) if args.get("target_id") is not None else None,
                name=args.get("name"),
                reach=float(args.get("reach", 125.0)),
                timeout=float(args.get("timeout", 18.0)),
                line_dwell_sec=float(args.get("line_dwell_sec", 0.65)),
            )
        if name == "player_combat":
            return self.tool_combat(
                stance=str(args.get("stance") or "balanced"),
                primary_skill=str(args.get("primary_skill") or "primary"),
                preferred_range=float(args["preferred_range"]) if args.get("preferred_range") is not None else None,
                use_cast=bool(args.get("use_cast", True)),
                use_special=bool(args.get("use_special", True)),
                use_dash=bool(args.get("use_dash", True)),
                priority_targets=list(args["priority_targets"]) if isinstance(args.get("priority_targets"), list) else None,
                max_seconds=float(args.get("max_seconds", 14.0)),
                until=str(args.get("until") or "burst"),
                yield_on_chat=bool(args.get("yield_on_chat", True)),
            )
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
