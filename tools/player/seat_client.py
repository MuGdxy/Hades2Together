"""Pure-player per-seat controller client (`PlayerSeatClient`) for H2T D094.

Drives ONLY stock pure-player channels inside `<profile_dir>/`:
  - `player-observe.json` (read-only synced player state)
  - `own-input.txt` (semantic movement + combat intent tokens)
  - `guestui-cmd.txt` / `guestui-reply.txt` (UI screen/boon/cutscene/native nav)
  - `exit-vote.txt` / `exit-vote-reply.txt` (door voting)
  - `talk.txt` / `talk-reply.txt` (NPC dialogue)
  - `player-thought.txt` (pure local overhead thought display)
"""

from __future__ import annotations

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

from agent_config import AgentRuntimeConfig, PerceptionConfig  # noqa: E402
from agent_tools import (  # noqa: E402
    extract_unified_interactables,
    inspect_ally_state as tool_inspect_ally_state,
    inspect_interactables as tool_inspect_interactables,
)
from blackboard import (  # noqa: E402
    Blackboard,
    default_state_dir,
    write_thought_file,
)
from navigator import LocalNavigator  # noqa: E402
from player_view import (  # noqa: E402
    INTENT_TOKENS,
    build_player_view,
    format_intent_tokens,
    inspect_self,
    inspect_ui,
    normalize_intent_tokens,
    normalize_vec,
    screen_angle_deg,
)
from window_capture import (  # noqa: E402
    capture_window_png,
    capture_window_rgb,
    find_guest_window,
    write_comparison_png,
)


def default_trio_root() -> Path:
    env = os.environ.get("H2T_TRIO_ROOT")
    if env:
        return Path(env)
    return Path(os.environ.get("USERPROFILE", ".")) / "Hades2Together" / "trio-shared"


def resolve_guest_profile(
    seat: int,
    trio_root: str | Path | None = None,
    profile_dir: str | Path | None = None,
) -> tuple[Path, Path | None]:
    """Return `(guest_h2t_dir, package_root)` for the target guest seat ONLY."""
    if profile_dir is not None and str(profile_dir).strip() != "":
        return Path(profile_dir), None
    if seat not in (1, 2):
        raise ValueError(f"Guest seat must be 1 or 2, got {seat}")
    store = Path(trio_root) if trio_root is not None else default_trio_root()
    pkg = store / "package"
    guest_dir = pkg / f"guest{seat}" / "profile" / "Hades2Together"
    return guest_dir, pkg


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

    def observe(
        self,
        capture: bool = False,
        screenshot_path: Path | None = None,
        max_width: int = 640,
    ) -> dict[str, Any]:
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
        _atomic_write_text(self.profile_dir / "own-input.txt", f"{cid}\n0.000 0.000 none 0.050\n", encoding="ascii")
        return {"ok": True, "id": cid, "stopped": True}

    def move(
        self,
        dx: float,
        dy: float,
        seconds: float = 0.35,
        aim_deg: float | None = None,
        dash: bool = False,
    ) -> dict[str, Any]:
        nx, ny = normalize_vec(dx, dy)
        toks = ("dash",) if dash else ()
        return self.send_intent(nx, ny, tokens=toks, seconds=seconds, aim_deg=aim_deg)

    def attack(
        self,
        kind: str = "primary",
        dx: float = 0.0,
        dy: float = 0.0,
        aim_deg: float | None = None,
        seconds: float = 0.22,
    ) -> dict[str, Any]:
        k = kind.strip().lower()
        if k not in INTENT_TOKENS:
            raise ValueError(f"Unknown attack/intent kind: {kind}")
        nx, ny = normalize_vec(dx, dy)
        if aim_deg is None and (abs(nx) > 1e-3 or abs(ny) > 1e-3):
            aim_deg = screen_angle_deg(nx, ny)
        return self.send_intent(nx * 0.25, ny * 0.25, tokens=(INTENT_TOKENS[k],), seconds=seconds, aim_deg=aim_deg)

    def use(self, seconds: float = 0.25) -> dict[str, Any]:
        return self.send_intent(0.0, 0.0, tokens=("interact",), seconds=seconds)

    # ---------------------------------------------------- pure-player modals --

    def _send_file_rpc(
        self,
        cmd_file: str,
        reply_file: str,
        body: str,
        timeout: float = 3.0,
    ) -> dict[str, Any]:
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
                        rest = txt[len(prefix) :]
                        return {"ok": rest.startswith("ok"), "id": cid, "reply": txt}
                except OSError:
                    pass
            time.sleep(0.015)
        return {"ok": False, "id": cid, "reply": "timeout"}

    def boon_choose(
        self,
        choice: str | int,
        opportunity: str | None = None,
        timeout: float = 3.0,
    ) -> dict[str, Any]:
        """Choose a boon option purely through this guest's BoonMenu/MpApi."""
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
        """Press native Cancel/Esc on the topmost open local screen."""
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

    def nav_point(
        self,
        x: float,
        y: float,
        reach: float = 130.0,
        timeout: float = 1.5,
        *,
        continue_to_goal: bool = False,
    ) -> dict[str, Any]:
        """Delegate character pathfinding to (x, y) directly to Hades II's native C++ Unit::Move."""
        cmd = f"nav point {float(x):.1f} {float(y):.1f} {max(12, int(round(float(reach))))}"
        if continue_to_goal:
            cmd += " through"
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
            kind_s = str((item or {}).get("kind") or "").lower()
            idist = (
                float(item["interactDistance"])
                if (item is not None and isinstance(item.get("interactDistance"), (int, float)))
                else None
            )
            if idist is not None:
                if kind_s in ("facility", "shop", "reward"):
                    eff = max(eff, idist * 0.90)
                elif kind_s == "door":
                    eff = min(max(eff, 95.0), max(110.0, idist - 35.0))
                else:
                    eff = min(max(eff, 110.0), idist * 0.88)
            elif kind_s == "door":
                eff = min(eff, 150.0)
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
        nav_issued_obs_seq = -1
        rpc_timeouts = 0
        engine_retries = 0
        engine_subgoal: tuple[float, float] | None = None
        engine_subgoal_final = True
        engine_subgoal_advances = 0
        engine_grid_was_loaded = False
        best_engine_dist: float | None = None
        best_subgoal_dist: float | None = None
        issued_rem_arc: float = float("inf")
        engine_no_progress_sec = 0.0
        engine_stalled_sec = 0.0
        prev_loop_at = time.monotonic()
        last_engine_hx: float | None = None
        last_engine_hy: float | None = None
        prev_obs_xy: tuple[float, float] | None = None
        step_vx = 0.0
        step_vy = 0.0
        start_room_name: str = ""
        start_room_inst: Any = None
        nav_fallback: LocalNavigator | None = self._nav_fallback

        def _sync_corridor_navigator(v_doc: dict[str, Any], goal_x: float, goal_y: float) -> tuple[LocalNavigator, str]:
            nonlocal nav_fallback
            if nav_fallback is None:
                nav_fallback = LocalNavigator()
                self._nav_fallback = nav_fallback
            rm_doc = v_doc.get("room") if isinstance(v_doc.get("room"), dict) else {}
            rm_name = str(rm_doc.get("name") or "")
            if rm_name:
                nav_fallback.sync_room(rm_name)
                nav_fallback.load_static_grid(rm_doc.get("navGridPath"), rm_name, cache_dir=self.profile_dir)
            is_hub_room = bool(rm_doc.get("hubLocal")) or rm_name.startswith("Hub_")
            door_zones: list[tuple[float, float, float, str]] = []
            for d_item in v_doc.get("doors") or []:
                if not isinstance(d_item, dict):
                    continue
                if resolved_item is not None and d_item.get("id") == resolved_item.get("id"):
                    continue
                if target_id is not None and d_item.get("id") == target_id:
                    continue
                d_func = str(d_item.get("func") or "")
                is_auto_door = bool(d_item.get("autoActivate")) or (
                    is_hub_room and d_func in ("DeathAreaSwitchRoom", "UseEscapeDoor")
                )
                if not is_auto_door:
                    # Non-AutoActivate dungeon doors require an explicit Use press; walking past them
                    # cannot trigger a room transition and must never warp A* paths on open floor.
                    continue
                dx_d = d_item.get("useX") if isinstance(d_item.get("useX"), (int, float)) else d_item.get("x")
                dy_d = d_item.get("useY") if isinstance(d_item.get("useY"), (int, float)) else d_item.get("y")
                if isinstance(dx_d, (int, float)) and isinstance(dy_d, (int, float)):
                    if math.hypot(float(dx_d) - goal_x, float(dy_d) - goal_y) <= 235.0:
                        continue
                    door_zones.append((float(dx_d), float(dy_d), 195.0, str(d_item.get("type") or "door")))
            nav_fallback.set_forbidden_zones(door_zones)
            return nav_fallback, rm_name

        while time.monotonic() < deadline:
            now_iter = time.monotonic()
            raw_dt = max(0.0, now_iter - prev_loop_at)
            prev_loop_at = now_iter
            if raw_dt > 0.75:
                deadline = min(max_deadline + 15.0, deadline + (raw_dt - 0.30))
            iter_dt = min(0.50, raw_dt)
            try:
                view = self.observe(capture=False)
            except FileNotFoundError:
                if steps == 0:
                    raise
                time.sleep(0.03)
                continue
            hero = view.get("hero") if isinstance(view.get("hero"), dict) else {}
            rm_cur = view.get("room") if isinstance(view.get("room"), dict) else {}
            cur_room_name = str(rm_cur.get("name") or "")
            cur_room_inst = rm_cur.get("inst")
            if not start_room_name and cur_room_name:
                start_room_name = cur_room_name
                start_room_inst = cur_room_inst
            elif (
                (start_room_name and cur_room_name and cur_room_name != start_room_name)
                or (start_room_inst is not None and cur_room_inst is not None and cur_room_inst != start_room_inst)
            ):
                try:
                    self.nav_stop(timeout=0.5)
                except Exception:
                    pass
                self.stop()
                return {
                    "ok": False,
                    "arrived": False,
                    "reason": "room_changed",
                    "fromRoom": start_room_name,
                    "toRoom": cur_room_name,
                    "steps": steps,
                }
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
            fx_now, fy_now = float(hx), float(hy)
            if prev_obs_xy is not None:
                dvx = fx_now - prev_obs_xy[0]
                dvy = fy_now - prev_obs_xy[1]
                if (dvx * dvx + dvy * dvy) >= 16.0:
                    step_vx, step_vy = dvx, dvy
                    prev_obs_xy = (fx_now, fy_now)
            else:
                prev_obs_xy = (fx_now, fy_now)
            nav_corridor, _ = _sync_corridor_navigator(view, tx, ty)
            eff_tx, eff_ty = tx, ty
            if nav_corridor._hero_in_static_bounds(fx_now, fy_now) and nav_corridor.static_walkable:
                comp = nav_corridor._get_static_component(nav_corridor._to_cell(fx_now, fy_now))
                gcell = nav_corridor._to_cell(tx, ty)
                if comp and gcell not in comp:
                    snapped_g = nav_corridor._snap_to_walkable(
                        gcell, max_ring=8, reachable=comp, prefer_unblocked=True, target_xy=(tx, ty)
                    )
                    if snapped_g in comp:
                        eff_tx, eff_ty = nav_corridor._cell_center(snapped_g)
            raw_dist = math.hypot(tx - fx_now, ty - fy_now)
            dist = min(raw_dist, math.hypot(eff_tx - fx_now, eff_ty - fy_now))
            last_dist = round(dist, 1)
            kind_now = str((item or resolved_item or {}).get("kind") or "").lower()
            if kind_now == "door":
                door_use_cap = (idist - 18.0) if idist is not None else 178.0
                max_contact = min(max(eff_reach, 105.0) + 18.0, max(115.0, door_use_cap))
                settle_limit = max_contact
            elif kind_now in ("reward", "npc", "facility"):
                obj_use_cap = (idist - 12.0) if idist is not None else 188.0
                max_contact = max(eff_reach + 32.0, min(192.0, max(135.0, obj_use_cap)))
                settle_limit = max_contact
            else:
                max_contact = (idist if idist is not None else eff_reach) + 32.0
                settle_limit = max_contact + 10.0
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
                and engine_subgoal_final
                and steps >= 2
                and hero.get("navMoving") is False
                and dist <= settle_limit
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
                    "targetX": round(eff_tx, 1),
                    "targetY": round(eff_ty, 1),
                    "target": _target_summary(),
                }

            now_eng = time.monotonic()
            progressed = False
            if best_engine_dist is None or dist < (best_engine_dist - 14.0):
                best_engine_dist = dist
                progressed = True
            sub_dist = (
                math.hypot(engine_subgoal[0] - fx_now, engine_subgoal[1] - fy_now)
                if engine_subgoal is not None
                else dist
            )
            if engine_subgoal is not None and (best_subgoal_dist is None or sub_dist < (best_subgoal_dist - 14.0)):
                best_subgoal_dist = sub_dist
                progressed = True
            if progressed:
                engine_no_progress_sec = 0.0
            elif engine_nav_issued:
                engine_no_progress_sec += iter_dt
            obs_seq = view.get("seq")
            has_causal_seq = isinstance(obs_seq, int) and nav_issued_obs_seq >= 0
            causal_after_issue = (int(obs_seq) > nav_issued_obs_seq) if has_causal_seq else (steps >= 2)
            if (
                last_engine_hx is None
                or last_engine_hy is None
                or math.hypot(fx_now - last_engine_hx, fy_now - last_engine_hy) >= 16.0
            ):
                last_engine_hx, last_engine_hy = fx_now, fy_now
                engine_stalled_sec = 0.0
            elif engine_nav_issued and causal_after_issue:
                engine_stalled_sec += iter_dt

            cell_sz = max(16.0, float(nav_corridor.CELL_SIZE))
            grid_just_loaded = (
                engine_nav_issued
                and nav_corridor.static_loaded
                and not engine_grid_was_loaded
            )
            nav_slot_idle = (
                engine_nav_issued
                and causal_after_issue
                and hero.get("navMoving") is False
                and sub_dist > cell_sz
            )
            # `navMoving` (`own.scriptedNavGoal ~= nil`) is a command-slot state, NOT an obstacle sensor:
            # an idle command slot simply re-issues the current forward subgoal without polluting blocked_cells.
            # Only actual physical non-displacement marks the single contact cell ahead (and never seals a corridor).
            stall_reroute = engine_nav_issued and causal_after_issue and (not grid_just_loaded) and (engine_stalled_sec >= 0.75)
            resume_stopped_nav = nav_slot_idle and (not stall_reroute) and (not grid_just_loaded)

            if stall_reroute and engine_subgoal is not None:
                ux_s, uy_s = normalize_vec(engine_subgoal[0] - fx_now, engine_subgoal[1] - fy_now)
                hero_c = nav_corridor._to_cell(fx_now, fy_now)
                goal_c = nav_corridor._to_cell(eff_tx, eff_ty)
                if abs(ux_s) > 1e-4 or abs(uy_s) > 1e-4:
                    for probe_mul in (1.0, 1.8):
                        blk_c = nav_corridor._to_cell(
                            fx_now + ux_s * (cell_sz * probe_mul),
                            fy_now + uy_s * (cell_sz * probe_mul),
                        )
                        if blk_c != hero_c and blk_c != goal_c:
                            nav_corridor.blocked_cells[blk_c] = now_eng + 45.0
                            # Topological safeguard: never allow a speculative contact mark to disconnect
                            # the hero's walkable component from goal_c and force a 180-deg backward detour.
                            if nav_corridor.static_loaded and nav_corridor.static_walkable:
                                path_chk = nav_corridor._astar_cells(fx_now, fy_now, eff_tx, eff_ty, now_eng)
                                if not path_chk:
                                    nav_corridor.blocked_cells.pop(blk_c, None)
                engine_stalled_sec = 0.0

            def _hub_forward_corridor_clear() -> bool:
                if not bool(rm_cur.get("hubLocal")) or stall_reroute or engine_retries > 0:
                    return False
                dx_g = eff_tx - fx_now
                dy_g = eff_ty - fy_now
                seg_l2 = dx_g * dx_g + dy_g * dy_g
                if seg_l2 <= 1e-6:
                    return True
                for zx, zy, rad, _ in nav_corridor.forbidden_zones:
                    rel_x = zx - fx_now
                    rel_y = zy - fy_now
                    dot = rel_x * dx_g + rel_y * dy_g
                    if dot <= 0.0:
                        # Forbidden zone lies in the backward half-space: forward travel monotonically moves away.
                        continue
                    t_seg = min(1.0, dot / seg_l2)
                    cx_s = fx_now + t_seg * dx_g
                    cy_s = fy_now + t_seg * dy_g
                    if math.hypot(zx - cx_s, zy - cy_s) < (rad + 18.0):
                        return False
                return True

            hub_direct_nav = _hub_forward_corridor_clear()
            if hub_direct_nav:
                sub_x, sub_y, sub_final = eff_tx, eff_ty, True
                cand_rem_arc = 0.0
            else:
                sub_x, sub_y, sub_final = nav_corridor.select_engine_nav_subgoal(
                    fx_now, fy_now, eff_tx, eff_ty, now_eng
                )
                cand_rem_arc = float(
                    getattr(nav_corridor, "last_subgoal_rem_arc", math.hypot(eff_tx - sub_x, eff_ty - sub_y))
                )

            horizon_unfolded = False
            if engine_nav_issued and (not stall_reroute) and (not hub_direct_nav) and engine_subgoal is not None:
                # Monotonicity invariant: C++ Unit::Move follows curved continuous NavMesh paths around
                # obstacles, so a straight chord from (fx_now, fy_now) to engine_subgoal naturally grazes
                # corner cells mid-curve. Only advance engine_subgoal when remaining geodesic arc length
                # strictly decreases (never demote a final goal or step backward along the geodesic).
                near_subgoal_handoff = (
                    (not engine_subgoal_final)
                    and sub_dist <= max(96.0, cell_sz * 2.5)
                    and math.hypot(sub_x - engine_subgoal[0], sub_y - engine_subgoal[1]) >= cell_sz * 0.8
                    and cand_rem_arc <= issued_rem_arc
                )
                geodesic_advanced = (
                    (sub_final and not engine_subgoal_final)
                    or ((not engine_subgoal_final) and (cand_rem_arc < issued_rem_arc - cell_sz * 0.85))
                    or near_subgoal_handoff
                )
                cpp_detouring = False
                if hero.get("navMoving") is True and (step_vx * step_vx + step_vy * step_vy) >= 16.0:
                    chord_x = sub_x - fx_now
                    chord_y = sub_y - fy_now
                    if (step_vx * chord_x + step_vy * chord_y) <= 0.0:
                        # C++ Unit::Move is actively rounding a local NavMesh obstacle vertex:
                        # do not re-call g.Move mid-curve (which resets GoalAngle for 1 tick).
                        cpp_detouring = True
                horizon_unfolded = geodesic_advanced and (not cpp_detouring) and engine_subgoal_advances < 64

            advance_corridor = ((not hub_direct_nav) and grid_just_loaded) or horizon_unfolded
            if (not engine_nav_issued) or advance_corridor or stall_reroute or resume_stopped_nav:
                same_subgoal = (
                    engine_subgoal is not None
                    and math.hypot(sub_x - engine_subgoal[0], sub_y - engine_subgoal[1]) < cell_sz * 0.4
                )
                if (
                    engine_nav_issued
                    and advance_corridor
                    and (not stall_reroute)
                    and same_subgoal
                    and (sub_final == engine_subgoal_final)
                ):
                    steps += 1
                    time.sleep(min(0.055, max(0.035, step_sec)))
                    continue
                use_direct_id = (
                    sub_final
                    and (not stall_reroute)
                    and engine_retries == 0
                    and isinstance(item, dict)
                    and isinstance(item.get("id"), int)
                    and 0 < int(item["id"]) < 2000000
                    and kind_now not in ("door", "reward")
                    and abs(
                        float(item.get("useX") if isinstance(item.get("useX"), (int, float)) else tx)
                        - float(item.get("x") if isinstance(item.get("x"), (int, float)) else tx)
                    )
                    < 1.0
                    and abs(
                        float(item.get("useY") if isinstance(item.get("useY"), (int, float)) else ty)
                        - float(item.get("y") if isinstance(item.get("y"), (int, float)) else ty)
                    )
                    < 1.0
                )
                leg_reach = eff_reach if sub_final else max(48.0, cell_sz * 1.35)
                try:
                    if use_direct_id and item is not None:
                        rpc = self.nav_target(int(item["id"]), eff_reach, timeout=0.8)
                    elif not sub_final:
                        try:
                            rpc = self.nav_point(sub_x, sub_y, leg_reach, timeout=0.8, continue_to_goal=True)
                        except TypeError:
                            rpc = self.nav_point(sub_x, sub_y, leg_reach, timeout=0.8)
                    else:
                        rpc = self.nav_point(sub_x, sub_y, leg_reach, timeout=0.8)
                    if rpc.get("ok"):
                        rpc_timeouts = 0
                        nav_issued_obs_seq = int(obs_seq) if isinstance(obs_seq, int) else -1
                        engine_grid_was_loaded = nav_corridor.static_loaded
                        engine_subgoal = (sub_x, sub_y)
                        engine_subgoal_final = sub_final
                        issued_rem_arc = cand_rem_arc
                        best_subgoal_dist = math.hypot(sub_x - fx_now, sub_y - fy_now)
                        if advance_corridor and not same_subgoal:
                            engine_subgoal_advances += 1
                            engine_no_progress_sec = 0.0
                        elif stall_reroute:
                            engine_retries += 1
                        elif not engine_nav_issued:
                            engine_no_progress_sec = 0.0
                            engine_stalled_sec = 0.0
                            last_engine_hx, last_engine_hy = fx_now, fy_now
                        engine_nav_issued = True
                    else:
                        rpc_timeouts += 1
                        if rpc_timeouts >= 3:
                            return {
                                "ok": False,
                                "arrived": False,
                                "reason": "engine_nav_rejected",
                                "dist": last_dist,
                                "steps": steps,
                                "target": _target_summary(),
                            }
                except TimeoutError:
                    rpc_timeouts += 1
                    if rpc_timeouts >= 3:
                        return {
                            "ok": False,
                            "arrived": False,
                            "reason": "engine_nav_rpc_timeout",
                            "dist": last_dist,
                            "steps": steps,
                            "target": _target_summary(),
                        }

            steps += 1
            time.sleep(min(0.055, max(0.035, step_sec)))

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
