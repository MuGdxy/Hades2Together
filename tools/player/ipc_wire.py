"""Lightweight stdlib-only loopback IPC wire client for resident player_daemon.

Kept strictly free of heavy project imports so `cli.py` can forward commands to
a running per-seat `player_daemon.py` process in ~1-2 ms without importing
navigator, window_capture, blackboard, or voice modules.
"""

from __future__ import annotations

import json
import os
import socket
import sys
from pathlib import Path
from typing import Any

DAEMON_META_FILENAME = "player-daemon.json"


def resolve_profile_dir_fast(argv: list[str]) -> Path | None:
    """Extract target profile_dir from raw CLI argv without building full argparse."""
    profile_dir: str | None = None
    trio_root: str | None = os.environ.get("H2T_TRIO_ROOT")
    seat: int = 1

    i = 0
    n = len(argv)
    while i < n:
        tok = argv[i]
        if tok == "--profile-dir" and i + 1 < n:
            profile_dir = argv[i + 1]
            i += 2
            continue
        if tok.startswith("--profile-dir="):
            profile_dir = tok.split("=", 1)[1]
            i += 1
            continue
        if tok == "--trio-root" and i + 1 < n:
            trio_root = argv[i + 1]
            i += 2
            continue
        if tok.startswith("--trio-root="):
            trio_root = tok.split("=", 1)[1]
            i += 1
            continue
        if tok == "--seat" and i + 1 < n:
            try:
                seat = int(argv[i + 1])
            except ValueError:
                pass
            i += 2
            continue
        if tok.startswith("--seat="):
            try:
                seat = int(tok.split("=", 1)[1])
            except ValueError:
                pass
            i += 1
            continue
        i += 1

    if profile_dir:
        return Path(profile_dir)
    env_prof = os.environ.get("H2T_PLAYER_PROFILE_DIR")
    if env_prof:
        return Path(env_prof)
    if trio_root:
        eff_seat = seat if seat >= 1 else 1
        return Path(trio_root) / f"guest{eff_seat}" / "profile" / "Hades2Together"
    return None


def read_daemon_meta(profile_dir: Path) -> dict[str, Any] | None:
    meta_path = profile_dir / DAEMON_META_FILENAME
    if not meta_path.is_file():
        return None
    try:
        data = json.loads(meta_path.read_text(encoding="utf-8"))
        if (
            isinstance(data, dict)
            and isinstance(data.get("host"), str)
            and isinstance(data.get("port"), int)
            and isinstance(data.get("token"), str)
        ):
            return data
    except OSError:
        return None
    except ValueError:
        return None
    return None


def daemon_rpc(
    profile_dir: Path,
    method: str,
    params: dict[str, Any] | None = None,
    *,
    connect_timeout: float = 0.25,
    read_timeout: float = 65.0,
) -> dict[str, Any] | None:
    """Send one JSON-RPC request to the seat's resident loopback TCP daemon."""
    meta = read_daemon_meta(profile_dir)
    if meta is None:
        return None
    host = str(meta["host"])
    port = int(meta["port"])
    req = {
        "id": 1,
        "token": meta["token"],
        "method": method,
        "params": params or {},
    }
    payload = (json.dumps(req, ensure_ascii=False) + "\n").encode("utf-8")
    try:
        with socket.create_connection((host, port), timeout=connect_timeout) as sock:
            sock.settimeout(read_timeout)
            sock.sendall(payload)
            chunks: list[bytes] = []
            while True:
                buf = sock.recv(65536)
                if not buf:
                    break
                chunks.append(buf)
                if b"\n" in buf:
                    break
        raw_line = b"".join(chunks).split(b"\n", 1)[0].decode("utf-8", errors="replace").strip()
        if not raw_line:
            return None
        resp = json.loads(raw_line)
        return resp if isinstance(resp, dict) else None
    except (OSError, ValueError):
        return None


def try_forward_cli_argv(argv: list[str]) -> int | None:
    """Forward `cli.py` argv to resident daemon if running; return exit code or None to fallback."""
    if os.environ.get("H2T_NO_DAEMON") == "1":
        return None
    if not argv:
        return None
    for tok in argv:
        if tok in ("-h", "--help", "daemon"):
            return None

    profile_dir = resolve_profile_dir_fast(argv)
    if profile_dir is None:
        return None
    meta = read_daemon_meta(profile_dir)
    if meta is None:
        return None

    resp = daemon_rpc(profile_dir, "cli_argv", {"argv": list(argv)})
    if resp is None:
        # Clean up dead daemon metadata if connection failed
        meta_path = profile_dir / DAEMON_META_FILENAME
        if read_daemon_meta(profile_dir) == meta:
            try:
                meta_path.unlink()
            except OSError:
                pass
        return None

    out_txt = resp.get("stdout")
    err_txt = resp.get("stderr")
    if isinstance(out_txt, str) and out_txt:
        sys.stdout.write(out_txt)
        if not out_txt.endswith("\n"):
            sys.stdout.write("\n")
        sys.stdout.flush()
    if isinstance(err_txt, str) and err_txt:
        sys.stderr.write(err_txt)
        if not err_txt.endswith("\n"):
            sys.stderr.write("\n")
        sys.stderr.flush()
    if not resp.get("ok", False) and "exitCode" not in resp:
        err_msg = resp.get("error")
        if err_msg:
            sys.stderr.write(f"daemon error: {err_msg}\n")
            sys.stderr.flush()
        return 1
    return int(resp.get("exitCode", 0))
