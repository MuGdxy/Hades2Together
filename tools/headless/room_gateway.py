#!/usr/bin/env python3
"""M5.3 Headless Authority Idle-Sleep / Wake-on-Connect Room Gateway.

Pure Python standard library HTTP JSON gateway & room lifecycle orchestrator
for Hades2Together BYO headless authorities (D112 / M5.3).

Features:
- Dual mode: prepaid accountless token billing (``--require-token``) or
  self-hosted / friends free mode (``--no-billing``).
- Pluggable ``ProcessBackend``:
  - ``LaunchAuthorityBackend``: wraps ``tools/headless/launch_authority.ps1`` on
    Windows (or Wine/Proton headless command on Linux) with full per-room
    ``H2T_SAVED_GAMES_DIR``, ``H2T_INSTANCE_ID``, and port isolation.
  - ``MockProcessBackend``: offline in-process authority simulator with real
    loopback HTTP ``/api/status`` and ``/api/cmd`` (``h2tsave now``) endpoints
    for deterministic testing and local dry-run demos.
- Wake-on-Connect with in-flight coalescing: concurrent wake requests for the
  same room or token coalesce onto a single process launch and never double-spawn.
- Idle Sleep & Hard Stop-Loss: background monitor polls authority ``/api/status``
  for online seats; after ``idle_sleep_seconds`` at 0 players, or upon token
  ``quota_exhausted``, or on ``POST /api/rooms/<id>/sleep``, the gateway sends
  ``h2tsave now``, atomically archives ``h2tsave.cur`` / ``.prev`` with SHA-256
  checksums, gracefully stops the process, frees ports & lease, and settles
  exact minute usage.
- Teammate ``join_code`` isolation: ``GET /api/join/<code>`` exposes only room
  connection metadata and never leaks host tokens or billing info.
"""

from __future__ import annotations

from abc import ABC, abstractmethod
import argparse
from collections import deque
from dataclasses import dataclass, field
import hashlib
from http import HTTPStatus
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import re
import shutil
import socket
import subprocess
import sys
import threading
import time
from typing import Any, Callable
import urllib.error
import urllib.parse
import urllib.request

# Allow direct script execution (`python tools/headless/room_gateway.py`) as well
# as module import (`python -m tools.headless.room_gateway`).
_REPO_ROOT = Path(__file__).resolve().parent.parent.parent
if str(_REPO_ROOT) not in sys.path:
    sys.path.insert(0, str(_REPO_ROOT))

from tools.headless.token_store import (  # noqa: E402
    DEFAULT_JOIN_CODE_TTL_SECONDS,
    DEFAULT_LOW_BALANCE_MINUTES,
    InvalidTokenError,
    OrderConflictError,
    OrderNotFoundError,
    QuotaExhaustedError,
    TokenRevokedError,
    TokenStore,
)

ROOM_ID_RE = re.compile(r"^[A-Za-z0-9._-]{1,48}$")
INSTANCE_ID_RE = re.compile(r"^[A-Za-z0-9._-]{1,64}$")
DEFAULT_IDLE_SLEEP_SECONDS = 300.0
DEFAULT_MONITOR_INTERVAL_SECONDS = 5.0
DEFAULT_READY_TIMEOUT_SECONDS = 90.0
DEFAULT_MAX_ACTIVE_ROOMS = 6


class GatewayError(Exception):
    """Base error mapped to structured HTTP status codes."""

    status_code: int = 500
    code: str = "gateway_error"

    def __init__(self, message: str, *, status_code: int | None = None, code: str | None = None) -> None:
        super().__init__(message)
        if status_code is not None:
            self.status_code = status_code
        if code is not None:
            self.code = code


class BadRequestError(GatewayError):
    status_code = 400
    code = "bad_request"


class UnauthorizedError(GatewayError):
    status_code = 401
    code = "unauthorized"


class PaymentRequiredError(GatewayError):
    status_code = 402
    code = "quota_exhausted"


class ForbiddenError(GatewayError):
    status_code = 403
    code = "forbidden"


class NotFoundError(GatewayError):
    status_code = 404
    code = "not_found"


class CapacityExceededError(GatewayError):
    status_code = 503
    code = "capacity_exceeded"


class AuthorityStartupError(GatewayError):
    status_code = 502
    code = "authority_startup_failed"


def assert_safe_data_root(path: Path) -> Path:
    """Refuse any path inside a real Windows/user ``Saved Games`` directory."""
    resolved = path.resolve()
    parts_lower = [p.lower() for p in resolved.parts]
    if "saved games" in parts_lower:
        raise ValueError(
            f"Refused unsafe data_root under Saved Games: {resolved}"
        )
    try:
        real_saved = (Path.home() / "Saved Games").resolve()
        if resolved == real_saved or real_saved in resolved.parents:
            raise ValueError(
                f"Refused unsafe data_root inside user Saved Games: {resolved}"
            )
    except Exception:
        pass
    return resolved


def validate_room_id(room_id: str) -> str:
    if not isinstance(room_id, str) or not ROOM_ID_RE.match(room_id):
        raise BadRequestError(
            "invalid roomId: expected 1..48 ASCII chars matching [A-Za-z0-9._-]"
        )
    if room_id in (".", "..") or ".." in room_id:
        raise BadRequestError("invalid roomId: path traversal segments forbidden")
    return room_id


def make_instance_id(room_id: str) -> str:
    candidate = f"gw_{room_id}"[:64]
    if not INSTANCE_ID_RE.match(candidate):
        candidate = re.sub(r"[^A-Za-z0-9._-]", "_", candidate)[:64]
    return candidate


def extract_online_seats(status_payload: dict[str, Any] | None) -> int:
    """Extract online player seat count from authority ``/api/status`` JSON.

    Supports both the gateway contract key ``onlineSeats`` and the live
    ``src/authority/web.lua`` key ``onlineCount`` (or counting online ``seats``).
    """
    if not isinstance(status_payload, dict):
        return 0
    if "onlineSeats" in status_payload and isinstance(status_payload["onlineSeats"], (int, float)):
        return max(0, int(status_payload["onlineSeats"]))
    if "onlineCount" in status_payload and isinstance(status_payload["onlineCount"], (int, float)):
        return max(0, int(status_payload["onlineCount"]))
    seats = status_payload.get("seats")
    if isinstance(seats, list):
        return sum(1 for s in seats if isinstance(s, dict) and s.get("online") is True)
    return 0


def _sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as fh:
        for chunk in iter(lambda: fh.read(65536), b""):
            h.update(chunk)
    return h.hexdigest()


def _atomic_copy(src: Path, dst: Path) -> str:
    """Atomically copy ``src`` to ``dst`` via a sibling ``.tmp`` file and verify SHA-256."""
    dst.parent.mkdir(parents=True, exist_ok=True)
    digest = _sha256_file(src)
    tmp = dst.with_name(dst.name + ".tmp")
    shutil.copyfile(src, tmp)
    if _sha256_file(tmp) != digest:
        tmp.unlink(missing_ok=True)
        raise IOError(f"checksum mismatch after copying {src} -> {dst}")
    os.replace(tmp, dst)
    return digest


def _atomic_write_json(path: Path, data: dict[str, Any]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(path.name + ".tmp")
    payload = json.dumps(data, ensure_ascii=False, indent=2, sort_keys=True) + "\n"
    tmp.write_text(payload, encoding="utf-8")
    os.replace(tmp, path)


def archive_room_saves(
    save_dirs: list[Path],
    archive_dir: Path,
    *,
    reason: str,
    ts: float,
) -> dict[str, Any]:
    """Atomically archive ``h2tsave.cur`` and ``h2tsave.prev`` with SHA-256 verification."""
    archive_dir.mkdir(parents=True, exist_ok=True)
    files_meta: dict[str, dict[str, Any]] = {}
    source_dir: Path | None = None

    for candidate in save_dirs:
        if (candidate / "h2tsave.cur").is_file() or (candidate / "h2tsave.prev").is_file():
            source_dir = candidate
            break

    if source_dir is not None:
        for name in ("h2tsave.cur", "h2tsave.prev"):
            src = source_dir / name
            if src.is_file():
                dst = archive_dir / name
                digest = _atomic_copy(src, dst)
                files_meta[name] = {
                    "sha256": digest,
                    "bytes": dst.stat().st_size,
                    "source": str(src),
                }

    manifest = {
        "archivedAt": ts,
        "reason": reason,
        "hasSave": bool(files_meta),
        "files": files_meta,
    }
    _atomic_write_json(archive_dir / "manifest.json", manifest)
    return manifest


def restore_archived_saves_if_missing(archive_dir: Path, target_save_dir: Path) -> bool:
    """Restore archived ``h2tsave.cur`` / ``.prev`` into ``target_save_dir`` if absent."""
    target_save_dir.mkdir(parents=True, exist_ok=True)
    if (target_save_dir / "h2tsave.cur").is_file():
        return False
    restored = False
    for name in ("h2tsave.cur", "h2tsave.prev"):
        archived = archive_dir / name
        if archived.is_file():
            _atomic_copy(archived, target_save_dir / name)
            restored = True
    return restored


class PortAllocator:
    """Thread-safe non-conflicting allocator for authority player & web ports."""

    def __init__(
        self,
        player_range: tuple[int, int] = (27800, 27899),
        web_range: tuple[int, int] = (28800, 28899),
        *,
        bind_host: str = "127.0.0.1",
        check_os_free: bool = True,
    ) -> None:
        if player_range[0] > player_range[1] or web_range[0] > web_range[1]:
            raise ValueError("invalid port range")
        self._player_ports = list(range(player_range[0], player_range[1] + 1))
        self._web_ports = list(range(web_range[0], web_range[1] + 1))
        self._bind_host = bind_host
        self._check_os_free = check_os_free
        self._in_use_player: set[int] = set()
        self._in_use_web: set[int] = set()
        self._lock = threading.Lock()

    def _is_port_free_on_os(self, port: int) -> bool:
        if not self._check_os_free:
            return True
        with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
            try:
                s.bind((self._bind_host, port))
                return True
            except OSError:
                return False

    def allocate(self) -> tuple[int, int]:
        with self._lock:
            player_port: int | None = None
            for p in self._player_ports:
                if p not in self._in_use_player and p not in self._in_use_web and self._is_port_free_on_os(p):
                    player_port = p
                    break
            if player_port is None:
                raise CapacityExceededError("no free player ports available")

            web_port: int | None = None
            for w in self._web_ports:
                if (
                    w != player_port
                    and w not in self._in_use_web
                    and w not in self._in_use_player
                    and self._is_port_free_on_os(w)
                ):
                    web_port = w
                    break
            if web_port is None:
                raise CapacityExceededError("no free web ports available")

            self._in_use_player.add(player_port)
            self._in_use_web.add(web_port)
            return player_port, web_port

    def release(self, player_port: int | None, web_port: int | None) -> None:
        with self._lock:
            if player_port is not None:
                self._in_use_player.discard(player_port)
            if web_port is not None:
                self._in_use_web.discard(web_port)


@dataclass(frozen=True)
class AuthorityLaunchSpec:
    """Immutable launch specification passed to a ``ProcessBackend``."""

    room_id: str
    instance_id: str
    room_dir: Path
    saved_games_dir: Path
    profile_dir: Path
    h2t_save_dir: Path
    player_port: int
    web_bind: str
    web_port: int
    public_host: str
    region: str


@dataclass
class AuthorityProcess:
    """Handle for a spawned authority instance."""

    room_id: str
    instance_id: str
    player_port: int
    web_port: int
    pid: int | None
    status_url: str
    cmd_url: str
    saved_games_dir: Path
    h2t_save_dir: Path
    started_at: float
    native_handle: Any = None


def http_get_json(url: str, timeout_seconds: float = 2.0) -> tuple[int, dict[str, Any] | None]:
    req = urllib.request.Request(url, method="GET")
    try:
        with urllib.request.urlopen(req, timeout=timeout_seconds) as resp:
            raw = resp.read().decode("utf-8", errors="replace")
            return int(resp.status), json.loads(raw) if raw.strip() else {}
    except urllib.error.HTTPError as exc:
        try:
            return int(exc.code), None
        finally:
            exc.close()
    except Exception:
        return 0, None


def http_post_json(
    url: str,
    payload: dict[str, Any],
    timeout_seconds: float = 5.0,
) -> tuple[int, dict[str, Any] | None]:
    body = json.dumps(payload).encode("utf-8")
    req = urllib.request.Request(
        url,
        data=body,
        headers={"Content-Type": "application/json"},
        method="POST",
    )
    try:
        with urllib.request.urlopen(req, timeout=timeout_seconds) as resp:
            raw = resp.read().decode("utf-8", errors="replace")
            return int(resp.status), json.loads(raw) if raw.strip() else {}
    except urllib.error.HTTPError as exc:
        try:
            raw = exc.read().decode("utf-8", errors="replace")
            return int(exc.code), json.loads(raw) if raw.strip() else None
        except Exception:
            return int(exc.code), None
        finally:
            exc.close()
    except Exception:
        return 0, None


class ProcessBackend(ABC):
    """Pluggable authority process launcher & ops bridge."""

    @abstractmethod
    def spawn(self, spec: AuthorityLaunchSpec) -> AuthorityProcess:
        """Start an authority process for ``spec`` and return its handle."""

    @abstractmethod
    def is_alive(self, proc: AuthorityProcess) -> bool:
        """Return True while the authority process is still running."""

    @abstractmethod
    def probe_status(
        self, proc: AuthorityProcess, timeout_seconds: float = 2.0
    ) -> dict[str, Any] | None:
        """Query authority ``GET /api/status``; return parsed JSON or None if not ready."""

    @abstractmethod
    def trigger_save(
        self, proc: AuthorityProcess, timeout_seconds: float = 5.0
    ) -> tuple[bool, str]:
        """Trigger graceful ``H2TSave`` via authority ops endpoint ``POST /api/cmd``."""

    @abstractmethod
    def terminate(
        self, proc: AuthorityProcess, timeout_seconds: float = 10.0
    ) -> None:
        """Gracefully terminate the authority process (force-kill after timeout)."""


class LaunchAuthorityBackend(ProcessBackend):
    """Production backend wrapping ``tools/headless/launch_authority.ps1`` (BYO mode).

    Never bundles or modifies game files; requires the host operator to provide
    a legally owned ``ShipDir`` containing ``Hades2.exe``.
    """

    def __init__(
        self,
        *,
        ship_dir: str | Path,
        launcher_script: str | Path | None = None,
        profile_preset: str = "headless",
        target_fps: int = 60,
        max_worker_threads: int = 2,
        ready_timeout_seconds: int = 90,
        wine_bin: str = "wine64",
    ) -> None:
        self.ship_dir = Path(ship_dir)
        self.launcher_script = (
            Path(launcher_script)
            if launcher_script is not None
            else (_REPO_ROOT / "tools" / "headless" / "launch_authority.ps1")
        )
        self.profile_preset = profile_preset
        self.target_fps = target_fps
        self.max_worker_threads = max_worker_threads
        self.ready_timeout_seconds = ready_timeout_seconds
        self.wine_bin = wine_bin

    def build_launch_command(
        self, spec: AuthorityLaunchSpec
    ) -> tuple[list[str], dict[str, str]]:
        """Construct platform-appropriate command line & isolated environment."""
        env = os.environ.copy()
        env.update(
            {
                "SteamAppId": "1145350",
                "USERPROFILE": str(spec.profile_dir),
                "H2T_SAVED_GAMES_DIR": str(spec.saved_games_dir),
                "H2T_INSTANCE_ID": spec.instance_id,
                "H2T_HEADLESS": "1" if self.profile_preset == "headless" else "0",
                "H2T_HEADLESS_TARGET_FPS": str(self.target_fps),
                "H2T_PLAYER_PORT": str(spec.player_port),
                "H2T_WEB_BIND": spec.web_bind,
                "H2T_WEB_PORT": str(spec.web_port),
            }
        )
        if os.name == "nt":
            cmd = [
                "powershell",
                "-NoProfile",
                "-ExecutionPolicy",
                "Bypass",
                "-File",
                str(self.launcher_script),
                "-ShipDir",
                str(self.ship_dir),
                "-WorkDir",
                str(spec.room_dir),
                "-InstanceId",
                spec.instance_id,
                "-ProfilePreset",
                self.profile_preset,
                "-PlayerPort",
                str(spec.player_port),
                "-WebBind",
                spec.web_bind,
                "-WebPort",
                str(spec.web_port),
                "-TargetFps",
                str(self.target_fps),
                "-MaxWorkerThreads",
                str(self.max_worker_threads),
                "-ReadyTimeoutSeconds",
                str(self.ready_timeout_seconds),
                "-SampleCount",
                "0",
                "-SettleSeconds",
                "0",
            ]
            return cmd, env

        # Linux Wine/Proton + Xvfb BYO command
        env.setdefault("WINEDLLOVERRIDES", "d3d12=n,b")
        exe_path = self.ship_dir / "Hades2.exe"
        cmd = [
            self.wine_bin,
            str(exe_path),
            "/windowed",
            "/NoBorder=true",
            "/VSync=false",
            f"/FpsLimit={self.target_fps}",
            "/RequireFocusToUpdate=false",
            "/DisableAudio=true",
            "/DisableBinks=true",
            "/UseLowResAssets=true",
            "/AutoDetectLowResAssets=false",
            "/MSAA=false",
            "/AllowSaveLoad=false",
            "/EnableCloudSaves=false",
            "/UseAnalytics=false",
            "/CheckForCrashReports=false",
            "/AssetErrorAsserts=false",
            "/ShowSaveErrors=false",
            "/ShowLogFileError=false",
            f"/MaxWorkerThreads={self.max_worker_threads}",
            "/skipzpass",
            "/alternateloglocation=true",
        ]
        return cmd, env

    def spawn(self, spec: AuthorityLaunchSpec) -> AuthorityProcess:
        spec.saved_games_dir.mkdir(parents=True, exist_ok=True)
        spec.h2t_save_dir.mkdir(parents=True, exist_ok=True)
        cmd, env = self.build_launch_command(spec)
        popen = subprocess.Popen(
            cmd,
            cwd=str(self.ship_dir) if self.ship_dir.is_dir() else None,
            env=env,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        return AuthorityProcess(
            room_id=spec.room_id,
            instance_id=spec.instance_id,
            player_port=spec.player_port,
            web_port=spec.web_port,
            pid=popen.pid,
            status_url=f"http://{spec.web_bind}:{spec.web_port}/api/status",
            cmd_url=f"http://{spec.web_bind}:{spec.web_port}/api/cmd",
            saved_games_dir=spec.saved_games_dir,
            h2t_save_dir=spec.h2t_save_dir,
            started_at=time.time(),
            native_handle=popen,
        )

    def is_alive(self, proc: AuthorityProcess) -> bool:
        popen = proc.native_handle
        return popen is not None and popen.poll() is None

    def probe_status(
        self, proc: AuthorityProcess, timeout_seconds: float = 2.0
    ) -> dict[str, Any] | None:
        code, data = http_get_json(proc.status_url, timeout_seconds=timeout_seconds)
        return data if code == 200 and isinstance(data, dict) else None

    def trigger_save(
        self, proc: AuthorityProcess, timeout_seconds: float = 5.0
    ) -> tuple[bool, str]:
        code, data = http_post_json(
            proc.cmd_url,
            {"cmd": "h2tsave now"},
            timeout_seconds=timeout_seconds,
        )
        if code == 200 and isinstance(data, dict):
            ok = bool(data.get("ok", True))
            return ok, str(data.get("output") or data.get("detail") or "ok")
        return False, f"http_{code}"

    def terminate(
        self, proc: AuthorityProcess, timeout_seconds: float = 10.0
    ) -> None:
        popen = proc.native_handle
        if popen is None or popen.poll() is not None:
            return
        try:
            popen.terminate()
            popen.wait(timeout=timeout_seconds)
        except subprocess.TimeoutExpired:
            popen.kill()
            popen.wait(timeout=5.0)


@dataclass
class _MockInstanceState:
    spec: AuthorityLaunchSpec
    pid: int
    started_mono: float
    ready_at_mono: float
    alive: bool = True
    online_seats: int = 0
    save_seq: int = 0
    extra_status: dict[str, Any] = field(default_factory=dict)
    httpd: ThreadingHTTPServer | None = None
    thread: threading.Thread | None = None


class MockProcessBackend(ProcessBackend):
    """Offline mock backend with real loopback ``/api/status`` & ``/api/cmd`` HTTP servers.

    Exercises the exact HTTP probing, ``h2tsave now`` command dispatch, and
    atomic ``h2tsave.cur`` / ``.prev`` file rotation without launching any
    external game executable.
    """

    def __init__(
        self,
        *,
        ready_delay_seconds: float = 0.0,
        default_online_seats: int = 0,
        use_loopback_http: bool = True,
    ) -> None:
        self.ready_delay_seconds = float(ready_delay_seconds)
        self.default_online_seats = int(default_online_seats)
        self.use_loopback_http = bool(use_loopback_http)
        self._lock = threading.RLock()
        self._next_pid = 90000
        self._instances: dict[str, _MockInstanceState] = {}
        self.spawn_count = 0
        self.spawn_history: list[AuthorityLaunchSpec] = []
        self.save_commands: list[tuple[str, str]] = []
        self.terminated_rooms: list[str] = []
        self._fail_next_spawn: str | None = None

    def set_fail_next_spawn(self, error_message: str | None) -> None:
        with self._lock:
            self._fail_next_spawn = error_message

    def set_online_seats(self, room_id: str, count: int) -> None:
        with self._lock:
            inst = self._instances.get(room_id)
            if inst is not None:
                inst.online_seats = max(0, int(count))

    def set_status_overrides(self, room_id: str, overrides: dict[str, Any]) -> None:
        with self._lock:
            inst = self._instances.get(room_id)
            if inst is not None:
                inst.extra_status.update(overrides)

    def simulate_crash(self, room_id: str) -> None:
        with self._lock:
            inst = self._instances.get(room_id)
            if inst is None:
                return
            inst.alive = False
            httpd = inst.httpd
            inst.httpd = None
        if httpd is not None:
            httpd.shutdown()
            httpd.server_close()

    def _write_mock_save(self, inst: _MockInstanceState) -> dict[str, Any]:
        inst.spec.h2t_save_dir.mkdir(parents=True, exist_ok=True)
        inst.save_seq += 1
        cur = inst.spec.h2t_save_dir / "h2tsave.cur"
        prev = inst.spec.h2t_save_dir / "h2tsave.prev"
        tmp = inst.spec.h2t_save_dir / "h2tsave.tmp"
        doc = {
            "version": 1,
            "kind": "h2tsave",
            "roomId": inst.spec.room_id,
            "seq": inst.save_seq,
            "onlineSeats": inst.online_seats,
            "savedAt": time.time(),
        }
        tmp.write_text(json.dumps(doc, sort_keys=True) + "\n", encoding="utf-8")
        if cur.is_file():
            os.replace(cur, prev)
        os.replace(tmp, cur)
        return doc

    def _build_status_payload(self, inst: _MockInstanceState) -> dict[str, Any]:
        payload: dict[str, Any] = {
            "role": "serve",
            "roomId": inst.spec.room_id,
            "instanceId": inst.spec.instance_id,
            "onlineSeats": inst.online_seats,
            "onlineCount": inst.online_seats,
            "h2tSave": {
                "saves": inst.save_seq,
                "dir": str(inst.spec.h2t_save_dir),
                "last": {"seq": inst.save_seq} if inst.save_seq > 0 else None,
            },
            "server": {
                "playerPort": inst.spec.player_port,
            },
        }
        payload.update(inst.extra_status)
        return payload

    def _start_mock_http(self, inst: _MockInstanceState) -> None:
        backend = self

        class _MockAuthorityHandler(BaseHTTPRequestHandler):
            def log_message(self, format: str, *args: Any) -> None:
                return

            def _send_json(self, status: int, body: dict[str, Any]) -> None:
                raw = json.dumps(body, ensure_ascii=False).encode("utf-8")
                self.send_response(status)
                self.send_header("Content-Type", "application/json; charset=utf-8")
                self.send_header("Content-Length", str(len(raw)))
                self.end_headers()
                self.wfile.write(raw)

            def do_GET(self) -> None:
                parsed = urllib.parse.urlsplit(self.path)
                if parsed.path != "/api/status":
                    self._send_json(404, {"ok": False, "error": "not_found"})
                    return
                with backend._lock:
                    if not inst.alive:
                        self._send_json(503, {"ok": False, "error": "exited"})
                        return
                    if time.monotonic() < inst.ready_at_mono:
                        self._send_json(503, {"ok": False, "error": "starting"})
                        return
                    payload = backend._build_status_payload(inst)
                self._send_json(200, payload)

            def do_POST(self) -> None:
                parsed = urllib.parse.urlsplit(self.path)
                if parsed.path != "/api/cmd":
                    self._send_json(404, {"ok": False, "error": "not_found"})
                    return
                length = int(self.headers.get("Content-Length", "0"))
                raw = self.rfile.read(length) if length > 0 else b"{}"
                try:
                    req = json.loads(raw.decode("utf-8"))
                except Exception:
                    self._send_json(400, {"ok": False, "error": "invalid_json"})
                    return
                cmd = str(req.get("cmd", "")).strip()
                with backend._lock:
                    if not inst.alive:
                        self._send_json(503, {"ok": False, "error": "exited"})
                        return
                    backend.save_commands.append((inst.spec.room_id, cmd))
                    if cmd.startswith("h2tsave now"):
                        doc = backend._write_mock_save(inst)
                        self._send_json(
                            200,
                            {
                                "ok": True,
                                "output": f"OK h2tsave now seq={doc['seq']}",
                                "seq": doc["seq"],
                            },
                        )
                        return
                self._send_json(200, {"ok": True, "output": f"OK {cmd}"})

        httpd = ThreadingHTTPServer((inst.spec.web_bind, inst.spec.web_port), _MockAuthorityHandler)
        httpd.daemon_threads = True
        thread = threading.Thread(
            target=httpd.serve_forever,
            kwargs={"poll_interval": 0.05},
            daemon=True,
            name=f"mock-auth-{inst.spec.room_id}",
        )
        inst.httpd = httpd
        inst.thread = thread
        thread.start()

    def spawn(self, spec: AuthorityLaunchSpec) -> AuthorityProcess:
        with self._lock:
            if self._fail_next_spawn is not None:
                msg = self._fail_next_spawn
                self._fail_next_spawn = None
                raise RuntimeError(msg)

            spec.saved_games_dir.mkdir(parents=True, exist_ok=True)
            spec.h2t_save_dir.mkdir(parents=True, exist_ok=True)
            # Load prior save seq if resuming an existing room directory
            prior_seq = 0
            cur = spec.h2t_save_dir / "h2tsave.cur"
            if cur.is_file():
                try:
                    prior_doc = json.loads(cur.read_text(encoding="utf-8"))
                    prior_seq = int(prior_doc.get("seq", 0))
                except Exception:
                    prior_seq = 0

            self._next_pid += 1
            pid = self._next_pid
            now_mono = time.monotonic()
            inst = _MockInstanceState(
                spec=spec,
                pid=pid,
                started_mono=now_mono,
                ready_at_mono=now_mono + self.ready_delay_seconds,
                alive=True,
                online_seats=self.default_online_seats,
                save_seq=prior_seq,
            )
            self._instances[spec.room_id] = inst
            self.spawn_count += 1
            self.spawn_history.append(spec)

        if self.use_loopback_http:
            self._start_mock_http(inst)

        return AuthorityProcess(
            room_id=spec.room_id,
            instance_id=spec.instance_id,
            player_port=spec.player_port,
            web_port=spec.web_port,
            pid=pid,
            status_url=f"http://{spec.web_bind}:{spec.web_port}/api/status",
            cmd_url=f"http://{spec.web_bind}:{spec.web_port}/api/cmd",
            saved_games_dir=spec.saved_games_dir,
            h2t_save_dir=spec.h2t_save_dir,
            started_at=time.time(),
            native_handle=inst,
        )

    def is_alive(self, proc: AuthorityProcess) -> bool:
        with self._lock:
            inst = self._instances.get(proc.room_id)
            return bool(inst is not None and inst.alive and inst.pid == proc.pid)

    def probe_status(
        self, proc: AuthorityProcess, timeout_seconds: float = 2.0
    ) -> dict[str, Any] | None:
        if self.use_loopback_http:
            code, data = http_get_json(proc.status_url, timeout_seconds=timeout_seconds)
            return data if code == 200 and isinstance(data, dict) else None
        with self._lock:
            inst = self._instances.get(proc.room_id)
            if inst is None or not inst.alive or time.monotonic() < inst.ready_at_mono:
                return None
            return self._build_status_payload(inst)

    def trigger_save(
        self, proc: AuthorityProcess, timeout_seconds: float = 5.0
    ) -> tuple[bool, str]:
        if self.use_loopback_http:
            code, data = http_post_json(
                proc.cmd_url,
                {"cmd": "h2tsave now"},
                timeout_seconds=timeout_seconds,
            )
            if code == 200 and isinstance(data, dict):
                return bool(data.get("ok", True)), str(data.get("output", "ok"))
            return False, f"http_{code}"
        with self._lock:
            inst = self._instances.get(proc.room_id)
            if inst is None or not inst.alive:
                return False, "exited"
            self.save_commands.append((inst.spec.room_id, "h2tsave now"))
            doc = self._write_mock_save(inst)
            return True, f"OK h2tsave now seq={doc['seq']}"

    def terminate(
        self, proc: AuthorityProcess, timeout_seconds: float = 10.0
    ) -> None:
        httpd: ThreadingHTTPServer | None = None
        thread: threading.Thread | None = None
        with self._lock:
            inst = self._instances.get(proc.room_id)
            if inst is not None and inst.pid == proc.pid:
                inst.alive = False
                httpd = inst.httpd
                thread = inst.thread
                inst.httpd = None
                inst.thread = None
                self.terminated_rooms.append(proc.room_id)
        if httpd is not None:
            httpd.shutdown()
            httpd.server_close()
        if thread is not None and thread.is_alive():
            thread.join(timeout=min(2.0, timeout_seconds))

    def shutdown_all(self) -> None:
        with self._lock:
            handles = list(self._instances.values())
        for inst in handles:
            if inst.httpd is not None:
                inst.alive = False
                inst.httpd.shutdown()
                inst.httpd.server_close()
                inst.httpd = None


@dataclass
class _InflightWake:
    event: threading.Event = field(default_factory=threading.Event)
    result: dict[str, Any] | None = None
    error: Exception | None = None


@dataclass
class RoomRecord:
    room_id: str
    instance_id: str
    room_dir: Path
    saved_games_dir: Path
    profile_dir: Path
    h2t_save_dir: Path
    archive_dir: Path
    state: str = "sleeping"  # sleeping | waking | running
    token_id: str | None = None
    player_port: int | None = None
    web_port: int | None = None
    endpoint: str | None = None
    join_code: str | None = None
    steam_lobby_id: str | None = None
    process: AuthorityProcess | None = None
    online_seats: int = 0
    woke_at: float | None = None
    last_status_at: float | None = None
    idle_since: float | None = None
    last_sleep_at: float | None = None
    last_sleep_reason: str | None = None
    last_save_manifest: dict[str, Any] | None = None
    low_balance_warning: bool = False
    remaining_minutes: float | None = None


class RoomGateway:
    """Room lifecycle orchestrator with idle-sleep, wake-on-connect, and token billing."""

    def __init__(
        self,
        *,
        data_root: str | Path,
        backend: ProcessBackend,
        token_store: TokenStore | None = None,
        require_token: bool = True,
        max_active_rooms: int = DEFAULT_MAX_ACTIVE_ROOMS,
        idle_sleep_seconds: float = DEFAULT_IDLE_SLEEP_SECONDS,
        monitor_interval_seconds: float = DEFAULT_MONITOR_INTERVAL_SECONDS,
        ready_timeout_seconds: float = DEFAULT_READY_TIMEOUT_SECONDS,
        ready_poll_interval_seconds: float = 0.05,
        region: str = "cn-shenzhen",
        node_id: str | None = None,
        public_host: str = "127.0.0.1",
        web_bind: str = "127.0.0.1",
        player_port_range: tuple[int, int] = (27800, 27899),
        web_port_range: tuple[int, int] = (28800, 28899),
        join_code_ttl_seconds: float | None = DEFAULT_JOIN_CODE_TTL_SECONDS,
        admin_key: str | None = None,
        clock: Callable[[], float] | None = None,
    ) -> None:
        self.data_root = assert_safe_data_root(Path(data_root))
        self.data_root.mkdir(parents=True, exist_ok=True)
        self.rooms_root = self.data_root / "rooms"
        self.rooms_root.mkdir(parents=True, exist_ok=True)

        self.backend = backend
        self._clock = clock or time.time
        self._owns_store = token_store is None
        self.token_store = token_store or TokenStore(
            self.data_root / "tokens.sqlite3", clock=self._clock
        )
        self.require_token = bool(require_token)
        self.max_active_rooms = max(1, int(max_active_rooms))
        self.idle_sleep_seconds = max(0.0, float(idle_sleep_seconds))
        self.monitor_interval_seconds = max(0.05, float(monitor_interval_seconds))
        self.ready_timeout_seconds = max(0.5, float(ready_timeout_seconds))
        self.ready_poll_interval_seconds = max(0.01, float(ready_poll_interval_seconds))
        self.region = region
        self.node_id = node_id or f"gw-{region}-{socket.gethostname()}"
        self.public_host = public_host
        self.web_bind = web_bind
        self.join_code_ttl_seconds = join_code_ttl_seconds
        self.admin_key = admin_key

        self.ports = PortAllocator(
            player_port_range,
            web_port_range,
            bind_host=web_bind,
            check_os_free=True,
        )
        self._started_at = self._now()
        self._lock = threading.RLock()
        self._rooms: dict[str, RoomRecord] = {}
        self._inflight: dict[str, _InflightWake] = {}
        self._alerts: deque[dict[str, Any]] = deque(maxlen=200)
        self._monitor_stop = threading.Event()
        self._monitor_thread: threading.Thread | None = None

    def _now(self) -> float:
        return float(self._clock())

    def start_monitor(self) -> None:
        with self._lock:
            if self._monitor_thread is not None and self._monitor_thread.is_alive():
                return
            self._monitor_stop.clear()
            self._monitor_thread = threading.Thread(
                target=self._monitor_loop,
                daemon=True,
                name=f"room-gateway-monitor-{self.region}",
            )
            self._monitor_thread.start()

    def stop_monitor(self) -> None:
        self._monitor_stop.set()
        thread = self._monitor_thread
        if thread is not None and thread.is_alive():
            thread.join(timeout=3.0)
        self._monitor_thread = None

    def close(self, *, sleep_active_rooms: bool = True) -> None:
        self.stop_monitor()
        if sleep_active_rooms:
            with self._lock:
                running_ids = [
                    r.room_id for r in self._rooms.values() if r.state == "running"
                ]
            for rid in running_ids:
                try:
                    self.sleep_room(rid, reason="gateway_shutdown", authorized=True)
                except Exception:
                    pass
        if isinstance(self.backend, MockProcessBackend):
            self.backend.shutdown_all()
        if self._owns_store:
            self.token_store.close()

    def _monitor_loop(self) -> None:
        while not self._monitor_stop.wait(self.monitor_interval_seconds):
            try:
                self.reconcile_once()
            except Exception:
                pass

    def _get_or_create_room_locked(self, room_id: str) -> RoomRecord:
        room = self._rooms.get(room_id)
        if room is not None:
            return room
        room_dir = self.rooms_root / room_id
        saved_games_dir = room_dir / "saved_games"
        profile_dir = room_dir / "profile"
        h2t_save_dir = profile_dir / "Hades2Together"
        archive_dir = room_dir / "archive"
        room = RoomRecord(
            room_id=room_id,
            instance_id=make_instance_id(room_id),
            room_dir=room_dir,
            saved_games_dir=saved_games_dir,
            profile_dir=profile_dir,
            h2t_save_dir=h2t_save_dir,
            archive_dir=archive_dir,
        )
        self._rooms[room_id] = room
        return room

    def _active_slot_count_locked(self) -> int:
        return sum(
            1 for r in self._rooms.values() if r.state in ("running", "waking")
        )

    def _build_wake_response_locked(
        self, room: RoomRecord, *, reused: bool
    ) -> dict[str, Any]:
        remaining: float | None = None
        low_warning = False
        if room.token_id is not None:
            current_tid = self.token_store.resolve_current_token_id(room.token_id)
            room.token_id = current_tid
            rec = self.token_store.get_token_by_id(current_tid)
            if rec is not None:
                remaining = round(rec.balance_minutes, 4)
                low_warning = rec.low_balance_warning
                room.remaining_minutes = remaining
                room.low_balance_warning = low_warning
        return {
            "ok": True,
            "roomId": room.room_id,
            "state": room.state,
            "endpoint": room.endpoint,
            "playerPort": room.player_port,
            "webPort": room.web_port,
            "joinCode": room.join_code,
            "steamLobbyId": room.steam_lobby_id,
            "region": self.region,
            "nodeId": self.node_id,
            "remainingMinutes": remaining,
            "lowBalanceWarning": low_warning,
            "reused": reused,
            "instanceId": room.instance_id,
            "savedGamesDir": str(room.saved_games_dir),
            "h2tSaveDir": str(room.h2t_save_dir),
        }

    def _build_room_summary_locked(self, room: RoomRecord, now: float) -> dict[str, Any]:
        remaining: float | None = room.remaining_minutes
        low_warning = room.low_balance_warning
        if room.token_id is not None:
            current_tid = self.token_store.resolve_current_token_id(room.token_id)
            rec = self.token_store.get_token_by_id(current_tid)
            if rec is not None:
                remaining = round(rec.balance_minutes, 4)
                low_warning = rec.low_balance_warning
        idle_seconds = (
            max(0.0, now - room.idle_since)
            if room.state == "running" and room.idle_since is not None
            else 0.0
        )
        return {
            "roomId": room.room_id,
            "state": room.state,
            "region": self.region,
            "endpoint": room.endpoint if room.state == "running" else None,
            "playerPort": room.player_port if room.state == "running" else None,
            "webPort": room.web_port if room.state == "running" else None,
            "joinCode": room.join_code if room.state == "running" else None,
            "steamLobbyId": room.steam_lobby_id if room.state == "running" else None,
            "onlineSeats": room.online_seats if room.state == "running" else 0,
            "idleSeconds": round(idle_seconds, 2),
            "idleSleepSeconds": self.idle_sleep_seconds,
            "remainingMinutes": remaining,
            "lowBalanceWarning": low_warning,
            "lastSleepReason": room.last_sleep_reason,
            "lastSleepAt": room.last_sleep_at,
            "lastSaveManifest": room.last_save_manifest,
            "savedGamesDir": str(room.saved_games_dir),
            "h2tSaveDir": str(room.h2t_save_dir),
        }

    def health(self) -> dict[str, Any]:
        now = self._now()
        with self._lock:
            running = sum(1 for r in self._rooms.values() if r.state == "running")
            waking = sum(1 for r in self._rooms.values() if r.state == "waking")
            sleeping = sum(1 for r in self._rooms.values() if r.state == "sleeping")
            used = running + waking
            alerts = list(self._alerts)[-20:]
        return {
            "ok": True,
            "status": "ok",
            "region": self.region,
            "nodeId": self.node_id,
            "billingMode": "token" if self.require_token else "no-billing",
            "activeRooms": running,
            "wakingRooms": waking,
            "sleepingRooms": sleeping,
            "maxActiveRooms": self.max_active_rooms,
            "availableSlots": max(0, self.max_active_rooms - used),
            "capacityFull": used >= self.max_active_rooms,
            "idleSleepSeconds": self.idle_sleep_seconds,
            "uptimeSeconds": round(max(0.0, now - self._started_at), 2),
            "alerts": alerts,
        }

    def list_rooms(self) -> list[dict[str, Any]]:
        now = self._now()
        with self._lock:
            return [
                self._build_room_summary_locked(self._rooms[rid], now)
                for rid in sorted(self._rooms)
            ]

    def get_room(self, room_id: str) -> dict[str, Any]:
        validate_room_id(room_id)
        now = self._now()
        with self._lock:
            room = self._rooms.get(room_id)
            if room is None:
                raise NotFoundError(f"room not found: {room_id}")
            return {"ok": True, "room": self._build_room_summary_locked(room, now)}

    def resolve_join_code(self, code: str) -> dict[str, Any]:
        now = self._now()
        rec = self.token_store.resolve_join_code(code, now=now)
        if rec is None:
            raise NotFoundError("join code not found or expired")
        with self._lock:
            room = self._rooms.get(rec.room_id)
            if room is None or room.state != "running":
                raise NotFoundError("room is not currently running")
            steam_lobby_id = rec.steam_lobby_id or room.steam_lobby_id
            endpoint = room.endpoint or rec.endpoint
        # Strictly exclude host token, token_id, order_id, balance, and ops webPort.
        return {
            "ok": True,
            "joinCode": rec.code,
            "roomId": rec.room_id,
            "state": "running",
            "endpoint": endpoint,
            "steamLobbyId": steam_lobby_id,
            "region": rec.region or self.region,
            "expiresAt": rec.expires_at,
        }

    def wake_room(
        self,
        *,
        token: str | None = None,
        room_id: str | None = None,
        steam_lobby_id: str | None = None,
    ) -> dict[str, Any]:
        """Wake a room on demand with single-token mutex & in-flight coalescing."""
        if room_id is not None:
            room_id = validate_room_id(room_id)

        now = self._now()
        lease_token_id: str | None = None
        lease_acquired_here = False
        inflight_to_wait: _InflightWake | None = None
        spec: AuthorityLaunchSpec | None = None
        my_inflight: _InflightWake | None = None

        with self._lock:
            if self.require_token:
                if not token:
                    raise UnauthorizedError("token is required in billing mode")
                try:
                    lease = self.token_store.acquire_room_lease(
                        token,
                        requested_room_id=room_id,
                        lease_owner=self.node_id,
                        now=now,
                    )
                except TokenRevokedError as exc:
                    raise UnauthorizedError(str(exc), code="token_revoked") from exc
                except InvalidTokenError as exc:
                    raise UnauthorizedError(str(exc), code="invalid_token") from exc
                except QuotaExhaustedError as exc:
                    raise PaymentRequiredError(str(exc), code="quota_exhausted") from exc

                target_room_id = validate_room_id(lease.room_id)
                lease_token_id = lease.token_id
                lease_acquired_here = not lease.reused
            else:
                if room_id is None:
                    raise BadRequestError("roomId is required in --no-billing mode")
                target_room_id = room_id

            room = self._get_or_create_room_locked(target_room_id)
            if lease_token_id is not None:
                room.token_id = lease_token_id
            if steam_lobby_id is not None:
                room.steam_lobby_id = steam_lobby_id

            # Case 1: already running & healthy -> reconnect directly
            if room.state == "running" and room.process is not None:
                if self.backend.is_alive(room.process):
                    return self._build_wake_response_locked(room, reused=True)
                # Dead process detected before monitor sweep: reclaim stale ports first
                self.ports.release(room.player_port, room.web_port)
                room.state = "sleeping"
                room.process = None
                room.player_port = None
                room.web_port = None
                room.endpoint = None
                room.join_code = None

            if room.state == "stopping":
                raise GatewayError(
                    f"room {target_room_id} is currently sleeping/stopping; retry shortly",
                    status_code=409,
                    code="room_stopping",
                )

            # Case 2: another thread is already waking this room -> coalesce
            existing_inflight = self._inflight.get(target_room_id)
            if existing_inflight is not None:
                inflight_to_wait = existing_inflight
            else:
                # Case 3: we are the single leader waking this room
                if self._active_slot_count_locked() >= self.max_active_rooms:
                    if lease_acquired_here and lease_token_id is not None:
                        self.token_store.release_room_lease(
                            lease_token_id,
                            room_id=target_room_id,
                            settle=False,
                            now=now,
                            reason="capacity_rejected",
                        )
                    raise CapacityExceededError(
                        f"gateway at max_active_rooms capacity ({self.max_active_rooms})"
                    )

                try:
                    player_port, web_port = self.ports.allocate()
                except Exception:
                    if lease_acquired_here and lease_token_id is not None:
                        self.token_store.release_room_lease(
                            lease_token_id,
                            room_id=target_room_id,
                            settle=False,
                            now=now,
                            reason="port_exhausted",
                        )
                    raise

                room.state = "waking"
                room.player_port = player_port
                room.web_port = web_port
                room.endpoint = f"{self.public_host}:{player_port}"
                my_inflight = _InflightWake()
                self._inflight[target_room_id] = my_inflight

                spec = AuthorityLaunchSpec(
                    room_id=room.room_id,
                    instance_id=room.instance_id,
                    room_dir=room.room_dir,
                    saved_games_dir=room.saved_games_dir,
                    profile_dir=room.profile_dir,
                    h2t_save_dir=room.h2t_save_dir,
                    player_port=player_port,
                    web_bind=self.web_bind,
                    web_port=web_port,
                    public_host=self.public_host,
                    region=self.region,
                )

        # Follower path: wait for the in-flight leader
        if inflight_to_wait is not None:
            inflight_to_wait.event.wait(timeout=self.ready_timeout_seconds + 5.0)
            if inflight_to_wait.error is not None:
                raise inflight_to_wait.error
            if inflight_to_wait.result is None:
                raise AuthorityStartupError("timed out waiting for in-flight room wake")
            follower_resp = dict(inflight_to_wait.result)
            follower_resp["reused"] = True
            return follower_resp

        assert spec is not None and my_inflight is not None
        proc: AuthorityProcess | None = None
        try:
            spec.saved_games_dir.mkdir(parents=True, exist_ok=True)
            spec.h2t_save_dir.mkdir(parents=True, exist_ok=True)
            restore_archived_saves_if_missing(room.archive_dir, spec.h2t_save_dir)

            proc = self.backend.spawn(spec)
            status_payload = self._wait_for_ready(proc)
            ready_now = self._now()

            with self._lock:
                room.process = proc
                room.state = "running"
                room.woke_at = ready_now
                room.last_status_at = ready_now
                room.online_seats = extract_online_seats(status_payload)
                room.idle_since = ready_now if room.online_seats == 0 else None

                join_rec = self.token_store.create_join_code(
                    room.room_id,
                    room.endpoint or f"{self.public_host}:{spec.player_port}",
                    token_id=room.token_id,
                    steam_lobby_id=room.steam_lobby_id,
                    region=self.region,
                    ttl_seconds=self.join_code_ttl_seconds,
                    now=ready_now,
                )
                room.join_code = join_rec.code

                result = self._build_wake_response_locked(room, reused=False)
                my_inflight.result = result
                self._inflight.pop(room.room_id, None)
                my_inflight.event.set()
                return result
        except Exception as exc:
            if proc is not None:
                try:
                    self.backend.terminate(proc)
                except Exception:
                    pass
            wrapped = (
                exc
                if isinstance(exc, GatewayError)
                else AuthorityStartupError(f"failed to start authority for {spec.room_id}: {exc}")
            )
            with self._lock:
                room.state = "sleeping"
                room.process = None
                room.join_code = None
                old_p, old_w = room.player_port, room.web_port
                room.player_port = None
                room.web_port = None
                room.endpoint = None
                self.ports.release(old_p, old_w)
                if room.token_id is not None:
                    current_tid = self.token_store.resolve_current_token_id(room.token_id)
                    self.token_store.release_room_lease(
                        current_tid,
                        room_id=room.room_id,
                        settle=False,
                        now=self._now(),
                        reason="wake_failed",
                    )
                my_inflight.error = wrapped
                self._inflight.pop(room.room_id, None)
                my_inflight.event.set()
            raise wrapped

    def _wait_for_ready(self, proc: AuthorityProcess) -> dict[str, Any]:
        deadline = time.monotonic() + self.ready_timeout_seconds
        while time.monotonic() < deadline:
            if not self.backend.is_alive(proc):
                raise AuthorityStartupError(
                    f"authority process exited early for room {proc.room_id}"
                )
            status = self.backend.probe_status(proc, timeout_seconds=1.0)
            if status is not None:
                return status
            time.sleep(self.ready_poll_interval_seconds)
        raise AuthorityStartupError(
            f"authority /api/status timed out after {self.ready_timeout_seconds}s for {proc.room_id}",
            status_code=504,
            code="authority_ready_timeout",
        )

    def sleep_room(
        self,
        room_id: str,
        *,
        token: str | None = None,
        admin_key: str | None = None,
        reason: str = "manual",
        authorized: bool = False,
        now: float | None = None,
    ) -> dict[str, Any]:
        """Gracefully save, archive, stop process, release ports & settle token billing."""
        validate_room_id(room_id)
        ts = self._now() if now is None else float(now)

        with self._lock:
            room = self._rooms.get(room_id)
            if room is None:
                raise NotFoundError(f"room not found: {room_id}")

            if not authorized and self.require_token:
                is_admin = bool(self.admin_key and admin_key and admin_key == self.admin_key)
                if not is_admin:
                    if not token:
                        raise UnauthorizedError("token required to sleep room")
                    rec = self.token_store.verify_token(token)
                    if rec is None or rec.status == "revoked":
                        raise UnauthorizedError("invalid or revoked token")
                    owner_tid = (
                        self.token_store.resolve_current_token_id(room.token_id)
                        if room.token_id is not None
                        else None
                    )
                    if owner_tid is not None and rec.token_id != owner_tid:
                        raise ForbiddenError("token does not own this room")

            if room.state != "running" or room.process is None:
                return {
                    "ok": True,
                    "roomId": room.room_id,
                    "state": "sleeping" if room.state != "stopping" else "stopping",
                    "alreadySleeping": True,
                    "reason": room.last_sleep_reason or reason,
                }

            room.state = "stopping"
            proc = room.process
            save_dirs = [
                room.h2t_save_dir,
                room.room_dir / "authority" / "profile" / "Hades2Together",
            ]
            archive_dir = room.archive_dir

        # Outside global lock: trigger graceful save & terminate process
        save_ok = False
        save_detail = "process_not_alive"
        if self.backend.is_alive(proc):
            save_ok, save_detail = self.backend.trigger_save(proc, timeout_seconds=5.0)
        manifest = archive_room_saves(save_dirs, archive_dir, reason=reason, ts=ts)
        self.backend.terminate(proc, timeout_seconds=10.0)

        billed_minutes = 0.0
        remaining_minutes: float | None = None
        with self._lock:
            old_p, old_w = room.player_port, room.web_port
            room.state = "sleeping"
            room.process = None
            room.player_port = None
            room.web_port = None
            room.endpoint = None
            room.join_code = None
            room.online_seats = 0
            room.idle_since = None
            room.last_sleep_at = ts
            room.last_sleep_reason = reason
            room.last_save_manifest = manifest
            self.ports.release(old_p, old_w)

            if room.token_id is not None:
                current_tid = self.token_store.resolve_current_token_id(room.token_id)
                room.token_id = current_tid
                deduction = self.token_store.release_room_lease(
                    current_tid,
                    room_id=room.room_id,
                    settle=True,
                    now=ts,
                    reason=reason,
                )
                if deduction is not None:
                    billed_minutes = round(deduction.deducted_minutes, 6)
                    remaining_minutes = round(deduction.balance_minutes, 4)
                    room.remaining_minutes = remaining_minutes
                    room.low_balance_warning = deduction.low_balance_warning
                else:
                    rec = self.token_store.get_token_by_id(current_tid)
                    if rec is not None:
                        remaining_minutes = round(rec.balance_minutes, 4)
                        room.remaining_minutes = remaining_minutes
                        room.low_balance_warning = rec.low_balance_warning
            else:
                self.token_store.revoke_join_codes_for_room(room.room_id)

        return {
            "ok": True,
            "roomId": room.room_id,
            "state": "sleeping",
            "reason": reason,
            "saveTriggered": save_ok,
            "saveDetail": save_detail,
            "saveArchived": bool(manifest.get("hasSave")),
            "saveManifest": manifest,
            "billedMinutes": billed_minutes,
            "remainingMinutes": remaining_minutes,
        }

    def reconcile_once(self, *, now: float | None = None) -> list[dict[str, Any]]:
        """Run one deterministic monitor cycle across all running rooms.

        Polls ``/api/status`` for online seats, settles incremental token usage,
        emits low-balance alerts, and triggers graceful sleep when idle timeout
        or ``quota_exhausted`` occurs.
        """
        ts = self._now() if now is None else float(now)
        actions: list[dict[str, Any]] = []

        with self._lock:
            running_rooms = [
                (r.room_id, r.process, r.token_id)
                for r in self._rooms.values()
                if r.state == "running" and r.process is not None
            ]

        for room_id, proc, token_id in running_rooms:
            assert proc is not None
            # 1. Process liveness check
            if not self.backend.is_alive(proc):
                res = self.sleep_room(
                    room_id, reason="process_exited", authorized=True, now=ts
                )
                actions.append({"roomId": room_id, "action": "sleep_exited", "result": res})
                continue

            # 2. Poll authority /api/status
            status = self.backend.probe_status(proc, timeout_seconds=1.5)
            sleep_reason: str | None = None

            with self._lock:
                room = self._rooms.get(room_id)
                if room is None or room.state != "running":
                    continue
                if status is not None:
                    online = extract_online_seats(status)
                    room.online_seats = online
                    room.last_status_at = ts
                    if online > 0:
                        room.idle_since = None
                    elif room.idle_since is None:
                        room.idle_since = ts

                # 3. Billing tick & hard stop-loss check
                if token_id is not None:
                    current_tid = self.token_store.resolve_current_token_id(token_id)
                    room.token_id = current_tid
                    deduction = self.token_store.settle_active_lease(
                        current_tid, now=ts, reason="monitor_tick"
                    )
                    room.remaining_minutes = round(deduction.balance_minutes, 4)
                    room.low_balance_warning = deduction.low_balance_warning
                    if deduction.low_balance_alert_triggered:
                        alert = {
                            "type": "low_balance_alert",
                            "roomId": room_id,
                            "tokenId": current_tid,
                            "remainingMinutes": round(deduction.balance_minutes, 4),
                            "ts": ts,
                        }
                        self._alerts.append(alert)
                        actions.append(alert)
                    if deduction.quota_exhausted:
                        sleep_reason = "quota_exhausted"

                # 4. Idle timeout check
                if (
                    sleep_reason is None
                    and room.idle_since is not None
                    and (ts - room.idle_since) >= self.idle_sleep_seconds
                ):
                    sleep_reason = "idle_timeout"

            if sleep_reason is not None:
                res = self.sleep_room(
                    room_id, reason=sleep_reason, authorized=True, now=ts
                )
                actions.append(
                    {"roomId": room_id, "action": "sleep", "reason": sleep_reason, "result": res}
                )

        return actions


def _extract_bearer_token(headers: Any) -> str | None:
    auth = headers.get("Authorization") if headers else None
    if isinstance(auth, str) and auth.lower().startswith("bearer "):
        return auth[7:].strip() or None
    return None


def create_gateway_http_server(
    gateway: RoomGateway,
    host: str = "127.0.0.1",
    port: int = 8780,
) -> ThreadingHTTPServer:
    """Create a stdlib ``ThreadingHTTPServer`` exposing the M5.3 JSON HTTP API."""

    class GatewayHTTPHandler(BaseHTTPRequestHandler):
        def log_message(self, format: str, *args: Any) -> None:
            return

        def _send_json(self, status: int, body: dict[str, Any]) -> None:
            raw = json.dumps(body, ensure_ascii=False).encode("utf-8")
            self.send_response(status)
            self.send_header("Content-Type", "application/json; charset=utf-8")
            self.send_header("Content-Length", str(len(raw)))
            self.send_header("Cache-Control", "no-store")
            self.send_header("X-Content-Type-Options", "nosniff")
            self.end_headers()
            self.wfile.write(raw)

        def _read_json_body(self) -> dict[str, Any]:
            length_str = self.headers.get("Content-Length", "0")
            try:
                length = int(length_str)
            except ValueError as exc:
                raise BadRequestError("invalid Content-Length") from exc
            if length < 0 or length > 64 * 1024:
                raise BadRequestError("request payload out of range")
            if length == 0:
                return {}
            raw = self.rfile.read(length)
            try:
                parsed = json.loads(raw.decode("utf-8"))
            except Exception as exc:
                raise BadRequestError("invalid JSON body") from exc
            if not isinstance(parsed, dict):
                raise BadRequestError("JSON body must be an object")
            return parsed

        def _require_admin(self) -> None:
            if not gateway.admin_key:
                raise ForbiddenError("admin endpoints disabled (no --admin-key configured)")
            got = self.headers.get("X-Admin-Key")
            if not got or got != gateway.admin_key:
                raise UnauthorizedError("invalid admin key")

        def _handle_exception(self, exc: Exception) -> None:
            if isinstance(exc, GatewayError):
                self._send_json(
                    exc.status_code,
                    {"ok": False, "error": exc.code, "message": str(exc)},
                )
            elif isinstance(exc, OrderConflictError):
                self._send_json(
                    HTTPStatus.CONFLICT,
                    {"ok": False, "error": "order_conflict", "message": str(exc)},
                )
            elif isinstance(exc, OrderNotFoundError):
                self._send_json(
                    HTTPStatus.NOT_FOUND,
                    {"ok": False, "error": "order_not_found", "message": str(exc)},
                )
            elif isinstance(exc, ValueError):
                self._send_json(
                    HTTPStatus.BAD_REQUEST,
                    {"ok": False, "error": "bad_request", "message": str(exc)},
                )
            else:
                self._send_json(
                    HTTPStatus.INTERNAL_SERVER_ERROR,
                    {"ok": False, "error": "internal_error", "message": str(exc)},
                )

        def do_GET(self) -> None:
            parsed = urllib.parse.urlsplit(self.path)
            path = parsed.path.rstrip("/") or "/"
            try:
                if path == "/api/health":
                    self._send_json(200, gateway.health())
                    return
                if path == "/api/rooms":
                    self._send_json(200, {"ok": True, "rooms": gateway.list_rooms()})
                    return
                if path.startswith("/api/rooms/"):
                    room_id = urllib.parse.unquote(path[len("/api/rooms/") :])
                    if "/" in room_id:
                        raise NotFoundError("route not found")
                    self._send_json(200, gateway.get_room(room_id))
                    return
                if path.startswith("/api/join/"):
                    code = urllib.parse.unquote(path[len("/api/join/") :])
                    self._send_json(200, gateway.resolve_join_code(code))
                    return
                if path == "/api/admin/tokens/audit":
                    self._require_admin()
                    qs = urllib.parse.parse_qs(parsed.query)
                    token_id = qs.get("tokenId", [None])[0]
                    room_id = qs.get("roomId", [None])[0]
                    limit = int(qs.get("limit", ["100"])[0])
                    events = gateway.token_store.get_audit_events(
                        token_id=token_id, room_id=room_id, limit=limit
                    )
                    self._send_json(200, {"ok": True, "events": events})
                    return
                raise NotFoundError(f"unknown route: {path}")
            except Exception as exc:
                self._handle_exception(exc)

        def do_POST(self) -> None:
            parsed = urllib.parse.urlsplit(self.path)
            path = parsed.path.rstrip("/") or "/"
            try:
                if path == "/api/rooms/wake":
                    body = self._read_json_body()
                    token = body.get("token") or _extract_bearer_token(self.headers)
                    room_id = body.get("roomId") or body.get("room_id")
                    steam_lobby_id = body.get("steamLobbyId") or body.get("steam_lobby_id")
                    res = gateway.wake_room(
                        token=token,
                        room_id=room_id,
                        steam_lobby_id=steam_lobby_id,
                    )
                    self._send_json(200, res)
                    return

                if path.startswith("/api/rooms/") and path.endswith("/sleep"):
                    middle = path[len("/api/rooms/") : -len("/sleep")]
                    room_id = urllib.parse.unquote(middle)
                    if not room_id or "/" in room_id:
                        raise NotFoundError("route not found")
                    body = self._read_json_body()
                    token = body.get("token") or _extract_bearer_token(self.headers)
                    reason = str(body.get("reason") or "manual")
                    admin_key = self.headers.get("X-Admin-Key")
                    res = gateway.sleep_room(
                        room_id,
                        token=token,
                        admin_key=admin_key,
                        reason=reason,
                    )
                    self._send_json(200, res)
                    return

                if path == "/api/admin/tokens/issue":
                    self._require_admin()
                    body = self._read_json_body()
                    minutes = float(body["minutes"])
                    order_id = body.get("orderId") or body.get("order_id")
                    threshold = float(
                        body.get("lowBalanceThresholdMinutes", DEFAULT_LOW_BALANCE_MINUTES)
                    )
                    issued = gateway.token_store.issue_token(
                        minutes,
                        order_id=order_id,
                        low_balance_threshold_minutes=threshold,
                    )
                    self._send_json(200, {"ok": True, **issued.to_dict()})
                    return

                if path == "/api/admin/tokens/reissue":
                    self._require_admin()
                    body = self._read_json_body()
                    order_id = str(body.get("orderId") or body.get("order_id") or "")
                    reissued = gateway.token_store.reissue_by_order(order_id)
                    self._send_json(200, {"ok": True, **reissued.to_dict()})
                    return

                raise NotFoundError(f"unknown route: {path}")
            except Exception as exc:
                self._handle_exception(exc)

    httpd = ThreadingHTTPServer((host, port), GatewayHTTPHandler)
    httpd.daemon_threads = True
    return httpd


def _build_cli() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description="H2T M5.3 headless authority idle-sleep & wake-on-connect gateway"
    )
    parser.add_argument("--host", default="127.0.0.1", help="HTTP listen address")
    parser.add_argument("--port", type=int, default=8780, help="HTTP listen port")
    parser.add_argument(
        "--public-host",
        default="127.0.0.1",
        help="Public host/IP returned in room endpoints",
    )
    parser.add_argument(
        "--web-bind",
        default="127.0.0.1",
        help="Bind host for authority internal ops HTTP servers",
    )
    parser.add_argument(
        "--data-root",
        required=True,
        help="Isolated root directory for gateway state & per-room saves (never Saved Games)",
    )
    parser.add_argument(
        "--db-path",
        default=None,
        help="Optional SQLite ledger path (defaults to <data-root>/tokens.sqlite3)",
    )
    parser.add_argument(
        "--region",
        default="cn-shenzhen",
        help="Region tag reported by /api/health (e.g. cn-shenzhen, cn-hangzhou, cn-hongkong, us-central1, eu-west1)",
    )
    parser.add_argument("--node-id", default=None, help="Optional unique node identifier")

    mode_group = parser.add_mutually_exclusive_group()
    mode_group.add_argument(
        "--require-token",
        action="store_true",
        help="Require prepaid accountless token for waking rooms (default)",
    )
    mode_group.add_argument(
        "--no-billing",
        action="store_true",
        help="Self-hosted / friends free mode (no token required, wake by roomId)",
    )

    parser.add_argument(
        "--max-active-rooms",
        type=int,
        default=DEFAULT_MAX_ACTIVE_ROOMS,
        help="Max concurrent waking/running rooms on this host (e.g. 6 for 4C8G)",
    )
    parser.add_argument(
        "--idle-sleep-seconds",
        type=float,
        default=DEFAULT_IDLE_SLEEP_SECONDS,
        help="Seconds at 0 online seats before auto-saving and sleeping (default 300)",
    )
    parser.add_argument(
        "--monitor-interval-seconds",
        type=float,
        default=DEFAULT_MONITOR_INTERVAL_SECONDS,
        help="Background idle/billing reconciliation interval in seconds",
    )
    parser.add_argument(
        "--ready-timeout-seconds",
        type=float,
        default=DEFAULT_READY_TIMEOUT_SECONDS,
        help="Seconds to wait for authority /api/status readiness",
    )
    parser.add_argument("--player-port-start", type=int, default=27800)
    parser.add_argument("--player-port-end", type=int, default=27899)
    parser.add_argument("--web-port-start", type=int, default=28800)
    parser.add_argument("--web-port-end", type=int, default=28899)
    parser.add_argument(
        "--ship-dir",
        default=r"C:\Program Files (x86)\Steam\steamapps\common\Hades II\Ship",
        help="BYO retail Hades II Ship directory (unused with --mock-backend)",
    )
    parser.add_argument(
        "--mock-backend",
        action="store_true",
        help="Run with offline MockProcessBackend (no Hades2.exe spawned)",
    )
    parser.add_argument(
        "--admin-key",
        default=None,
        help="Optional X-Admin-Key enabling /api/admin/tokens/* HTTP endpoints",
    )
    return parser


def main(argv: list[str] | None = None) -> int:
    args = _build_cli().parse_args(argv)
    require_token = not args.no_billing

    backend: ProcessBackend
    if args.mock_backend:
        backend = MockProcessBackend()
    else:
        backend = LaunchAuthorityBackend(
            ship_dir=args.ship_dir,
            ready_timeout_seconds=int(args.ready_timeout_seconds),
        )

    store = TokenStore(args.db_path) if args.db_path else None
    gateway = RoomGateway(
        data_root=args.data_root,
        backend=backend,
        token_store=store,
        require_token=require_token,
        max_active_rooms=args.max_active_rooms,
        idle_sleep_seconds=args.idle_sleep_seconds,
        monitor_interval_seconds=args.monitor_interval_seconds,
        ready_timeout_seconds=args.ready_timeout_seconds,
        region=args.region,
        node_id=args.node_id,
        public_host=args.public_host,
        web_bind=args.web_bind,
        player_port_range=(args.player_port_start, args.player_port_end),
        web_port_range=(args.web_port_start, args.web_port_end),
        admin_key=args.admin_key,
    )
    gateway.start_monitor()
    httpd = create_gateway_http_server(gateway, host=args.host, port=args.port)
    print(
        json.dumps(
            {
                "event": "gateway_started",
                "listen": f"http://{args.host}:{args.port}",
                "region": args.region,
                "billingMode": "token" if require_token else "no-billing",
                "maxActiveRooms": args.max_active_rooms,
                "idleSleepSeconds": args.idle_sleep_seconds,
                "backend": "mock" if args.mock_backend else "launch_authority",
            },
            ensure_ascii=False,
        ),
        flush=True,
    )
    try:
        httpd.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        httpd.server_close()
        gateway.close(sleep_active_rooms=True)
        if store is not None:
            store.close()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
