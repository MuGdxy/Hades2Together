"""Adaptive dual-channel vision controller for H2T AgentPlayer.

Channel 1 (Periodic Capture + Periodic Push):
  - Background thread refreshes a rolling ring of at most `max_cached_frames`
    (default 3) temporary PNG frames every `capture_interval_sec`.
  - `should_push_periodic()` signals SlowBrain at `push_interval_sec` when idle
    so the AI periodically glances at the screen without interrupting combat/voice/modals.

Channel 2 (Active Focus + Self-Tuning):
  - `get_fresh_frame(force_capture=...)` reuses a cached frame with 0ms delay when
    younger than `fresh_frame_max_age_sec`, or captures a fresh frame immediately.
  - `apply_vision_control()` parses & clamps SlowBrain's `visionControl` output
    (`captureIntervalSec`, `pushIntervalSec`, `captureNow`, `reason`).
"""

from __future__ import annotations

import threading
import time
from collections import deque
from pathlib import Path
from typing import Any, Callable

from agent_config import VisionConfig


def _clamp(val: float, lo: float, hi: float) -> float:
    return max(lo, min(hi, float(val)))


class VisionController:
    """Thread-safe adaptive screenshot cache, periodic push scheduler & self-tuner."""

    def __init__(
        self,
        *,
        client: Any = None,
        config: VisionConfig | None = None,
        screenshot_dir: str | Path | None = None,
        capture_fn: Callable[[Path, int], dict[str, Any]] | None = None,
        clock_fn: Callable[[], float] | None = None,
    ) -> None:
        self.client = client
        self.config: VisionConfig = (config or VisionConfig()).clamp()
        self.screenshot_dir: Path = Path(screenshot_dir) if screenshot_dir is not None else Path(".")
        self.screenshot_dir.mkdir(parents=True, exist_ok=True)
        self._capture_fn = capture_fn
        self._clock_fn: Callable[[], float] = clock_fn or time.monotonic

        self._lock = threading.RLock()
        self._capture_lock = threading.Lock()
        self._stop_event = threading.Event()
        self._wake_event = threading.Event()
        self._thread: threading.Thread | None = None

        self._frame_seq: int = 0
        self._recent_paths: deque[Path] = deque()
        self._latest_frame: dict[str, Any] | None = None
        self._last_capture_at: float = -1e9
        self._last_push_at: float = self._clock_fn()
        self._capture_count: int = 0
        self._push_count: int = 0
        self._tune_count: int = 0
        self._last_tune_reason: str | None = None
        self._last_tune_at: float | None = None
        self._last_error: str | None = None

    def start(self) -> None:
        with self._lock:
            if not self.config.enabled:
                return
            if self._thread is not None and self._thread.is_alive():
                return
            self._stop_event.clear()
            self._wake_event.clear()
            self._last_push_at = self._clock_fn()
            self._thread = threading.Thread(
                target=self._capture_loop,
                name="h2t-vision-cap",
                daemon=True,
            )
            self._thread.start()

    def stop(self, timeout_sec: float = 2.0) -> None:
        self._stop_event.set()
        self._wake_event.set()
        th = self._thread
        if th is not None and th.is_alive():
            th.join(timeout=timeout_sec)
        self._thread = None

    def _invoke_capture(self, out_path: Path, max_width: int) -> dict[str, Any]:
        if self._capture_fn is not None:
            return dict(self._capture_fn(out_path, max_width))
        if self.client is not None and hasattr(self.client, "capture_screenshot"):
            return dict(self.client.capture_screenshot(out_path=out_path, max_width=max_width))
        return {"ok": False, "error": "no_capture_backend"}

    def _rotate_files_locked(self, new_path: Path) -> None:
        self._recent_paths.append(new_path)
        max_keep = max(1, int(self.config.max_cached_frames))
        while len(self._recent_paths) > max_keep:
            old = self._recent_paths.popleft()
            if old != new_path:
                try:
                    old.unlink(missing_ok=True)
                except OSError:
                    pass

    def _do_capture(self, now: float, reason: str | None = None) -> dict[str, Any]:
        with self._capture_lock:
            with self._lock:
                if not self.config.enabled:
                    return {"ok": False, "error": "vision_disabled"}
                self._frame_seq += 1
                seq = self._frame_seq
                max_w = int(self.config.screenshot_max_width)
                out_path = self.screenshot_dir / f"vision_frame_{int(time.time() * 1000)}_{seq}.png"

            try:
                res = self._invoke_capture(out_path, max_w)
            except Exception as exc:
                res = {"ok": False, "error": str(exc)}

            cap_now = self._clock_fn()
            with self._lock:
                self._last_capture_at = cap_now
                if res.get("ok") and res.get("path"):
                    saved_path = Path(str(res["path"]))
                    self._rotate_files_locked(saved_path)
                    self._capture_count += 1
                    self._last_error = None
                    frame_record = dict(res)
                    frame_record["path"] = str(saved_path)
                    frame_record["capturedAt"] = cap_now
                    frame_record["seq"] = seq
                    frame_record["reason"] = reason or "periodic"
                    self._latest_frame = frame_record
                    out = dict(frame_record)
                    out["reused"] = False
                    out["frameAgeSec"] = 0.0
                    return out

                self._last_error = str(res.get("error") or "capture_failed")
                return dict(res)

    def _capture_loop(self) -> None:
        while not self._stop_event.is_set():
            with self._lock:
                enabled = self.config.enabled
                interval = float(self.config.capture_interval_sec)
                last_at = self._last_capture_at
            if not enabled:
                self._wake_event.wait(timeout=0.5)
                self._wake_event.clear()
                continue

            now = self._clock_fn()
            due_in = (last_at + interval) - now
            if due_in <= 0.0:
                self._do_capture(now, reason="background")
                with self._lock:
                    interval = float(self.config.capture_interval_sec)
                wait_s = max(0.02, interval)
            else:
                wait_s = max(0.02, min(due_in, interval))

            self._wake_event.wait(timeout=wait_s)
            self._wake_event.clear()

    def get_fresh_frame(
        self,
        force_capture: bool = False,
        reason: str | None = None,
    ) -> dict[str, Any]:
        """Return a fresh cached frame (0ms) if <= fresh_frame_max_age_sec, else capture now."""
        now = self._clock_fn()
        with self._lock:
            if not self.config.enabled:
                return {"ok": False, "error": "vision_disabled"}
            if not force_capture and self._latest_frame is not None:
                age = max(0.0, now - float(self._latest_frame.get("capturedAt", -1e9)))
                fpath = Path(str(self._latest_frame.get("path") or ""))
                if age <= float(self.config.fresh_frame_max_age_sec) and fpath.is_file():
                    reused = dict(self._latest_frame)
                    reused["reused"] = True
                    reused["frameAgeSec"] = round(age, 3)
                    return reused
        return self._do_capture(now, reason=reason or ("force" if force_capture else "stale_refresh"))

    def capture_now(self, reason: str | None = None) -> dict[str, Any]:
        return self.get_fresh_frame(force_capture=True, reason=reason or "capture_now")

    def should_push_periodic(self, now: float | None = None) -> bool:
        t = self._clock_fn() if now is None else float(now)
        with self._lock:
            if not self.config.enabled:
                return False
            return (t - self._last_push_at) >= float(self.config.push_interval_sec)

    def mark_pushed(self, now: float | None = None) -> None:
        t = self._clock_fn() if now is None else float(now)
        with self._lock:
            self._last_push_at = t
            self._push_count += 1

    def apply_vision_control(self, ctrl_dict: dict[str, Any] | None) -> dict[str, Any]:
        """Parse and clamp SlowBrain's visionControl directive."""
        if not isinstance(ctrl_dict, dict):
            return {"ok": False, "changed": False, "error": "invalid_vision_control"}

        changed = False
        wake_needed = False
        with self._lock:
            cap_val = ctrl_dict.get("captureIntervalSec")
            if cap_val is None:
                cap_val = ctrl_dict.get("capture_interval_sec")
            if isinstance(cap_val, (int, float)) and not isinstance(cap_val, bool):
                clamped_cap = round(
                    _clamp(
                        float(cap_val),
                        self.config.min_capture_interval_sec,
                        self.config.max_capture_interval_sec,
                    ),
                    4,
                )
                if clamped_cap != self.config.capture_interval_sec:
                    if clamped_cap < self.config.capture_interval_sec:
                        wake_needed = True
                    self.config.capture_interval_sec = clamped_cap
                    changed = True

            push_val = ctrl_dict.get("pushIntervalSec")
            if push_val is None:
                push_val = ctrl_dict.get("push_interval_sec")
            if isinstance(push_val, (int, float)) and not isinstance(push_val, bool):
                clamped_push = round(
                    _clamp(
                        float(push_val),
                        self.config.min_push_interval_sec,
                        self.config.max_push_interval_sec,
                    ),
                    4,
                )
                if clamped_push != self.config.push_interval_sec:
                    self.config.push_interval_sec = clamped_push
                    changed = True

            reason = ctrl_dict.get("reason")
            if isinstance(reason, str) and reason.strip():
                self._last_tune_reason = reason.strip()
            if changed:
                self._tune_count += 1
                self._last_tune_at = self._clock_fn()

            capture_now_flag = bool(
                ctrl_dict.get("captureNow")
                if "captureNow" in ctrl_dict
                else ctrl_dict.get("capture_now", False)
            )

        if wake_needed:
            self._wake_event.set()

        return {
            "ok": True,
            "changed": changed,
            "captureNow": capture_now_flag,
            "status": self.status_dict(),
        }

    def status_dict(self, now: float | None = None) -> dict[str, Any]:
        t = self._clock_fn() if now is None else float(now)
        with self._lock:
            latest = self._latest_frame
            has_frame = latest is not None and Path(str(latest.get("path") or "")).is_file()
            age_sec: float | None = None
            if latest is not None and isinstance(latest.get("capturedAt"), (int, float)):
                age_sec = round(max(0.0, t - float(latest["capturedAt"])), 2)
            return {
                "enabled": self.config.enabled,
                "captureIntervalSec": round(self.config.capture_interval_sec, 3),
                "minCaptureIntervalSec": round(self.config.min_capture_interval_sec, 3),
                "maxCaptureIntervalSec": round(self.config.max_capture_interval_sec, 3),
                "pushIntervalSec": round(self.config.push_interval_sec, 3),
                "minPushIntervalSec": round(self.config.min_push_interval_sec, 3),
                "maxPushIntervalSec": round(self.config.max_push_interval_sec, 3),
                "freshFrameMaxAgeSec": round(self.config.fresh_frame_max_age_sec, 3),
                "voiceVisionMode": self.config.voice_vision_mode,
                "hasFrame": has_frame,
                "latestFramePath": latest.get("path") if latest else None,
                "latestFrameAgeSec": age_sec,
                "captureCount": self._capture_count,
                "pushCount": self._push_count,
                "tuneCount": self._tune_count,
                "lastTuneReason": self._last_tune_reason,
                "lastError": self._last_error,
            }
