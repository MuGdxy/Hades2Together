#!/usr/bin/env python3
"""Test-only OBS recorder for the Hades II windows of the resident trio (docs/media.md).

    obs.py start  --state <file> --label <label> --layout trio --out <dir>
                  [--authority-pid N] [--guest-pid N] [--guest2-pid N]
    obs.py stop   --state <file>
    obs.py status --state <file>
    obs.py probe  <video>

Talks obs-websocket v5 (JSON, port 4455, no authentication) with a minimal
RFC 6455 client from the standard library.  Recording only ever uses the OBS
scene collection and profile named H2T: when OBS is not running it is started
with them (``--minimize-to-tray``); when it already runs with another
collection or profile the command refuses.  Files OBS rewrites on exit
(user.ini, global.ini, obs-websocket/config.json) are backed up before the launch and restored after.
Every command prints one JSON object on stdout.

Several trio sets (docs/trio.md, D082): ``--instance N`` (N > 1) records set N
with its own OBS process (``--multi --websocket_port 4455+N-1``) and its own
collection/profile/scene ``H2T-N``, so two sets record at the same time. The
global files are backed up by the first OBS this tool launches and restored
by whichever stop leaves no OBS running. Each instance's window carries
the unique title "Hades II [<set>-<name>]" (given by its own set at start);
a recording binds its own set's windows by that title only.
"""

from __future__ import annotations

import argparse
import base64
import ctypes
import hashlib
import json
import os
import re
import shutil
import socket
import struct
import subprocess
import sys
import time
import uuid
from ctypes import wintypes
from datetime import datetime, timezone
from pathlib import Path

NAME = "H2T"  # scene collection, profile and scene (instance N > 1: H2T-N)
INSTANCE = 1
OBS_EXE = Path(r"C:\Program Files\obs-studio\bin\64bit\obs64.exe")
OBS_HOST, OBS_PORT = "127.0.0.1", 4455
GAME_TITLE = "Hades II"
GAME_EXE = "Hades2.exe"
INPUTS = {"authority": "H2T authority", "guest": "H2T guest", "guest2": "H2T guest2"}
LAYOUTS = {
    # role -> cell (x, y, w, h) on the canvas; canvas size per layout
    # trio (tools/trio, D048): the two guests side by side, the server below (fit centres it).
    "trio": ((1920, 1080), {"guest": (0, 0, 960, 540), "guest2": (960, 0, 960, 540), "authority": (0, 540, 1920, 540)}),
    # guests (showcase): pure 2-guest side-by-side 1:1 (no authority window below, no black bars).
    "guests": ((1920, 540), {"guest": (0, 0, 960, 540), "guest2": (960, 0, 960, 540)}),
    # guests-stack (default 2-window vertical stack): guest 1 top, guest 2 bottom (960x1080, zero black bars).
    "guests-stack": ((960, 1080), {"guest": (0, 0, 960, 540), "guest2": (0, 540, 960, 540)}),
    # guest-single: full 1920x1080 16:9 single-window capture for high-detail UI/screen verification.
    "guest-single": ((1920, 1080), {"guest": (0, 0, 1920, 1080)}),
}
FPS = 30
WS_GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"


class ObsError(RuntimeError):
    pass


# ---------------------------------------------------------------- websocket

def encode_frame(opcode: int, payload: bytes, mask: bytes) -> bytes:
    """One final client frame (clients always mask)."""
    head = bytearray([0x80 | opcode])
    n = len(payload)
    if n < 126:
        head.append(0x80 | n)
    elif n < 65536:
        head.append(0x80 | 126)
        head += struct.pack(">H", n)
    else:
        head.append(0x80 | 127)
        head += struct.pack(">Q", n)
    head += mask
    return bytes(head) + bytes(b ^ mask[i % 4] for i, b in enumerate(payload))


def decode_frame(buf: bytes):
    """(fin, opcode, payload, consumed) for the first complete frame of buf, or None."""
    if len(buf) < 2:
        return None
    fin, opcode = buf[0] & 0x80, buf[0] & 0x0F
    masked, n = buf[1] & 0x80, buf[1] & 0x7F
    pos = 2
    if n == 126:
        if len(buf) < 4:
            return None
        n = struct.unpack(">H", buf[2:4])[0]
        pos = 4
    elif n == 127:
        if len(buf) < 10:
            return None
        n = struct.unpack(">Q", buf[2:10])[0]
        pos = 10
    mask = b""
    if masked:
        if len(buf) < pos + 4:
            return None
        mask = buf[pos:pos + 4]
        pos += 4
    if len(buf) < pos + n:
        return None
    payload = buf[pos:pos + n]
    if masked:
        payload = bytes(b ^ mask[i % 4] for i, b in enumerate(payload))
    return bool(fin), opcode, payload, pos + n


class WebSocket:
    def __init__(self, host: str, port: int, timeout: float = 10.0):
        self.sock = socket.create_connection((host, port), timeout)
        self.sock.settimeout(timeout)
        key = base64.b64encode(os.urandom(16)).decode()
        request = (f"GET / HTTP/1.1\r\nHost: {host}:{port}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
                   f"Sec-WebSocket-Key: {key}\r\nSec-WebSocket-Version: 13\r\n"
                   "Sec-WebSocket-Protocol: obswebsocket.json\r\n\r\n")
        self.sock.sendall(request.encode())
        data = b""
        while b"\r\n\r\n" not in data:
            chunk = self.sock.recv(4096)
            if not chunk:
                raise ObsError("websocket handshake: connection closed")
            data += chunk
        head, self.buf = data.split(b"\r\n\r\n", 1)
        lines = head.decode("latin-1").split("\r\n")
        if " 101 " not in lines[0] + " ":
            raise ObsError(f"websocket handshake: {lines[0]}")
        accept = base64.b64encode(hashlib.sha1((key + WS_GUID).encode()).digest()).decode()
        headers = {l.split(":", 1)[0].strip().lower(): l.split(":", 1)[1].strip() for l in lines[1:] if ":" in l}
        if headers.get("sec-websocket-accept") != accept:
            raise ObsError("websocket handshake: bad accept key")

    def send_text(self, text: str) -> None:
        self.sock.sendall(encode_frame(0x1, text.encode(), os.urandom(4)))

    def recv_text(self) -> str:
        parts = []
        while True:
            frame = decode_frame(self.buf)
            if frame is None:
                chunk = self.sock.recv(65536)
                if not chunk:
                    raise ObsError("websocket closed")
                self.buf += chunk
                continue
            fin, opcode, payload, used = frame
            self.buf = self.buf[used:]
            if opcode == 0x9:
                self.sock.sendall(encode_frame(0xA, payload, os.urandom(4)))
            elif opcode == 0x8:
                code = struct.unpack(">H", payload[:2])[0] if len(payload) >= 2 else 0
                raise ObsError(f"websocket closed by OBS: {code} {payload[2:].decode(errors='replace')}")
            elif opcode in (0x1, 0x0):
                parts.append(payload)
                if fin:
                    return b"".join(parts).decode()

    def close(self) -> None:
        try:
            self.sock.sendall(encode_frame(0x8, struct.pack(">H", 1000), os.urandom(4)))
        except OSError:
            pass
        self.sock.close()


class Obs:
    """obs-websocket v5 session (requests only, no events)."""

    def __init__(self, timeout: float = 10.0):
        self.ws = WebSocket(OBS_HOST, OBS_PORT, timeout)
        try:
            self.identify()
        except Exception:
            self.ws.sock.close()
            raise
        self.counter = 0

    def identify(self) -> None:
        hello = json.loads(self.ws.recv_text())
        if hello.get("op") != 0:
            raise ObsError(f"expected Hello, got {hello}")
        if hello["d"].get("authentication"):
            raise ObsError("obs-websocket requires a password; this tool expects auth_required=false")
        self.ws.send_text(json.dumps({"op": 1, "d": {"rpcVersion": 1, "eventSubscriptions": 0}}))
        identified = json.loads(self.ws.recv_text())
        if identified.get("op") != 2:
            raise ObsError(f"expected Identified, got {identified}")

    def call(self, kind: str, data: dict | None = None, allow_fail: bool = False) -> dict:
        self.counter += 1
        rid = f"h2t-{self.counter}"
        message = {"op": 6, "d": {"requestType": kind, "requestId": rid}}
        if data:
            message["d"]["requestData"] = data
        self.ws.send_text(json.dumps(message))
        while True:
            reply = json.loads(self.ws.recv_text())
            if reply.get("op") == 7 and reply["d"].get("requestId") == rid:
                break
        status = reply["d"]["requestStatus"]
        if not status.get("result"):
            if allow_fail:
                return {"_error": status}
            raise ObsError(f"{kind} failed: {status.get('code')} {status.get('comment', '')}")
        return reply["d"].get("responseData") or {}

    def close(self) -> None:
        self.ws.close()


def try_connect(timeout: float = 3.0) -> Obs | None:
    try:
        return Obs(timeout)
    except (OSError, ObsError):
        return None


# ---------------------------------------------------------------- windows

user32 = ctypes.WinDLL("user32", use_last_error=True) if sys.platform == "win32" else None
kernel32 = ctypes.WinDLL("kernel32", use_last_error=True) if sys.platform == "win32" else None


def physical_pixels() -> None:
    try:
        user32.SetThreadDpiAwarenessContext(ctypes.c_void_p(-4))  # PER_MONITOR_AWARE_V2
    except (AttributeError, OSError):
        pass


def process_image(pid: int) -> str:
    handle = kernel32.OpenProcess(0x1000, False, pid)  # PROCESS_QUERY_LIMITED_INFORMATION
    if not handle:
        return ""
    try:
        size = wintypes.DWORD(1024)
        buf = ctypes.create_unicode_buffer(1024)
        if kernel32.QueryFullProcessImageNameW(handle, 0, buf, ctypes.byref(size)):
            return buf.value
        return ""
    finally:
        kernel32.CloseHandle(handle)


def list_windows(pid: int) -> list[dict]:
    """Visible titled top-level windows of pid."""
    rows = []
    proto = ctypes.WINFUNCTYPE(wintypes.BOOL, wintypes.HWND, wintypes.LPARAM)

    def visit(hwnd, _):
        owner = wintypes.DWORD()
        user32.GetWindowThreadProcessId(hwnd, ctypes.byref(owner))
        if owner.value == pid and user32.IsWindowVisible(hwnd):
            title = ctypes.create_unicode_buffer(256)
            cls = ctypes.create_unicode_buffer(256)
            user32.GetWindowTextW(hwnd, title, 256)
            user32.GetClassNameW(hwnd, cls, 256)
            rect = wintypes.RECT()
            user32.GetClientRect(hwnd, ctypes.byref(rect))
            if title.value:
                rows.append({"hwnd": int(hwnd), "title": title.value, "class": cls.value,
                             "width": rect.right - rect.left, "height": rect.bottom - rect.top})
        return True

    user32.EnumWindows(proto(visit), 0)
    return rows


def set_title(hwnd: int, title: str) -> None:
    result = ctypes.c_size_t()
    user32.SendMessageTimeoutW.argtypes = [wintypes.HWND, wintypes.UINT, wintypes.WPARAM, wintypes.LPCWSTR,
                                           wintypes.UINT, wintypes.UINT, ctypes.POINTER(ctypes.c_size_t)]
    if not user32.SendMessageTimeoutW(hwnd, 0x000C, 0, title, 0x0002, 2000, ctypes.byref(result)):  # WM_SETTEXT
        raise ObsError(f"cannot set the title of window {hwnd}")


# Each trio instance gives its own window the unique title "Hades II [<set>-<name>]" when
# its set starts it (tools/dual/dual.ps1 Start-DualInstance, multitrio): OBS binds each
# role by that title and this tool never renames a window of another set.
ROLE_NAMES = {"authority": "server", "guest": "guest1", "guest2": "guest2"}


def unique_title(role: str) -> str:
    return f"{GAME_TITLE} [{INSTANCE}-{ROLE_NAMES[role]}]"


def is_game_title(title: str) -> bool:
    """The game window: stock 'Hades II' or a unique 'Hades II [<set>-<name>]'."""
    return title == GAME_TITLE or bool(re.fullmatch(r"Hades II \[[^\]]+\]", title))


def game_window(pid: int, role: str) -> dict:
    """The game window of this process (matched by pid). An instance of this set that still has
    another title (started before the unique titles) gets its unique title here: its own window only."""
    image = process_image(pid)
    if not image or Path(image).name.lower() != GAME_EXE.lower():
        raise ObsError(f"PID {pid} is not {GAME_EXE} ({image or 'not running'})")
    windows = [w for w in list_windows(pid) if is_game_title(w["title"])]
    if len(windows) != 1:
        raise ObsError(f"PID {pid}: expected one '{GAME_TITLE}' window, found {[w['title'] for w in list_windows(pid)]}")
    window = dict(windows[0])
    title = unique_title(role)
    if window["title"] != title:
        set_title(window["hwnd"], title)
        window["retitled"] = window["title"]
        window["title"] = title
    return {**window, "pid": pid, "exe": image}


def window_spec(title: str, cls: str, exe: str) -> str:
    """OBS window_capture 'window' setting: title:class:exe with ':' and '#' escaped."""
    def esc(s: str) -> str:
        return s.replace("#", "#22").replace(":", "#3A")
    return f"{esc(title)}:{esc(cls)}:{esc(exe)}"


def fit(cell: tuple[int, int, int, int], width: int, height: int) -> dict:
    """Scene item transform that fits a width x height source inside cell, centred."""
    x, y, w, h = cell
    scale = min(w / width, h / height) if width and height else 1.0
    out_w, out_h = width * scale, height * scale
    return {"positionX": x + (w - out_w) / 2, "positionY": y + (h - out_h) / 2, "scaleX": scale, "scaleY": scale,
            "alignment": 5, "boundsType": "OBS_BOUNDS_NONE", "rotation": 0.0}


# ---------------------------------------------------------------- OBS config files

def configure(instance: int) -> None:
    """Select OBS instance N (trio set N): its collection/profile/scene name and websocket port."""
    global NAME, OBS_PORT, INSTANCE
    if instance < 1 or instance > 8:
        raise ObsError("--instance is 1..8")
    INSTANCE = instance
    NAME = "H2T" if instance == 1 else f"H2T-{instance}"
    OBS_PORT = 4455 + instance - 1


def obs_config() -> Path:
    return Path(os.environ["APPDATA"]) / "obs-studio"


def sha256(path: Path) -> str | None:
    return hashlib.sha256(path.read_bytes()).hexdigest() if path.exists() else None


def collection_json(scene_uuid: str) -> dict:
    return {
        "name": NAME, "current_scene": NAME, "current_program_scene": NAME,
        "scene_order": [{"name": NAME}],
        "sources": [{"id": "scene", "versioned_id": "scene", "name": NAME, "uuid": scene_uuid,
                     "settings": {"items": [], "id_counter": 0, "custom_size": False},
                     "enabled": True, "flags": 0, "mixers": 0, "volume": 1.0, "muted": False}],
        "groups": [], "quick_transitions": [], "transitions": [], "saved_projectors": [],
        "current_transition": "Fade", "transition_duration": 300, "preview_locked": False,
        "scaling_enabled": False, "modules": {},
    }


def profile_ini(out_dir: str, canvas: tuple[int, int]) -> str:
    w, h = canvas
    return "\n".join([
        "[General]", f"Name={NAME}", "",
        "[Output]", "Mode=Simple", "FilenameFormatting=h2t-%CCYY-%MM-%DD_%hh-%mm-%ss", "",
        "[SimpleOutput]", f"FilePath={out_dir}", "RecFormat2=mp4", "RecQuality=Stream", "StreamEncoder=x264",
        "RecEncoder=x264", "Preset=veryfast", "VBitrate=8000", "ABitrate=160", "FileNameWithoutSpace=true", "",
        "[Video]", f"BaseCX={w}", f"BaseCY={h}", f"OutputCX={w}", f"OutputCY={h}", "FPSType=0", f"FPSCommon={FPS}",
        "ScaleType=bicubic", "ColorFormat=NV12", "ColorSpace=709", "ColorRange=Partial", "",
        "[Audio]", "SampleRate=48000", "ChannelSetup=Stereo", "",
    ])


def ensure_h2t_files(out_dir: str, canvas: tuple[int, int]) -> list[str]:
    """Create the H2T collection and profile if missing, and keep the H2T profile's canvas
    dimensions synchronized with the requested layout. Returns newly created paths."""
    created = []
    scenes = obs_config() / "basic" / "scenes" / f"{NAME}.json"
    if not scenes.exists():
        scenes.parent.mkdir(parents=True, exist_ok=True)
        scenes.write_text(json.dumps(collection_json(str(uuid.uuid4())), indent=4), encoding="utf-8")
        created.append(str(scenes))
    profile = obs_config() / "basic" / "profiles" / NAME / "basic.ini"
    if not profile.exists():
        profile.parent.mkdir(parents=True, exist_ok=True)
        profile.write_text(profile_ini(out_dir, canvas), encoding="utf-8")
        created.append(str(profile))
    else:
        w, h = canvas
        text = profile.read_text(encoding="utf-8")
        updated = text
        for key, val in (("BaseCX", w), ("BaseCY", h), ("OutputCX", w), ("OutputCY", h)):
            updated = re.sub(rf"(?m)^{key}=\d+$", f"{key}={val}", updated)
        if updated != text:
            profile.write_text(updated, encoding="utf-8")
    return created


# OBS rewrites these on start or exit even when their settings do not change.
BACKED_UP = ("user.ini", "global.ini", "plugin_config/obs-websocket/config.json")


def backup_global(state_dir: Path) -> dict:
    saved = {}
    for name in BACKED_UP:
        src = obs_config() / name
        if src.exists():
            dest = state_dir / f"obs-{name.replace('/', '-')}.bak"
            shutil.copyfile(src, dest)
            saved[name] = {"backup": str(dest), "sha256": sha256(src)}
    return saved


def restore_global(saved: dict) -> list[dict]:
    rows = []
    for name, info in saved.items():
        path = obs_config() / name
        now = sha256(path)
        changed = now != info["sha256"]
        if changed:
            shutil.copyfile(info["backup"], path)
        rows.append({"file": str(path), "changedByObs": changed, "restored": sha256(path) == info["sha256"]})
        Path(info["backup"]).unlink(missing_ok=True)
    return rows


def sibling_obs_pids(state_path: Path) -> set[int]:
    """OBS processes launched by this tool for the other instances (record-state*.json next to ours)."""
    pids = set()
    for other in state_path.parent.glob("record-state*.json"):
        if other.resolve() == state_path.resolve():
            continue
        try:
            st = json.loads(other.read_text(encoding="utf-8"))
        except (OSError, ValueError):
            continue
        if st.get("launchedObs") and st.get("obsPid"):
            pids.add(int(st["obsPid"]))
    return pids


def restore_global_shared(state_path: Path, saved: dict) -> list[dict] | dict:
    """Restore the user's global files once no OBS runs. A stop that leaves another
    instance's OBS running hands its backup over (obs-global-pending.json); the
    last stop restores it."""
    pending = state_path.parent / "obs-global-pending.json"
    if obs_processes():
        if saved:
            pending.write_text(json.dumps(saved), encoding="utf-8")
        return {"deferred": "another OBS instance still runs", "pending": bool(saved) or pending.exists()}
    if not saved and pending.exists():
        try:
            saved = json.loads(pending.read_text(encoding="utf-8"))
        except (OSError, ValueError):
            saved = {}
    pending.unlink(missing_ok=True)
    return restore_global(saved)


def protected_hashes() -> dict:
    """Files of the user's own OBS setup this tool must never change."""
    base = obs_config() / "basic"
    files = sorted((base / "scenes").glob("*.json")) + sorted((base / "profiles").glob("*/basic.ini"))
    # Every H2T / H2T-N collection and profile is this tool's (other instances write theirs meanwhile).
    return {str(p): sha256(p) for p in files if not any(n == "H2T" or n.startswith("H2T-") for n in (p.stem, p.parent.name))}


# ---------------------------------------------------------------- OBS process

def obs_processes() -> list[int]:
    out = subprocess.run(["tasklist", "/FI", "IMAGENAME eq obs64.exe", "/FO", "CSV", "/NH"],
                         capture_output=True, text=True).stdout
    return [int(line.split('","')[1]) for line in out.splitlines() if line.startswith('"obs64.exe"')]


def clear_stale_sentinels() -> list[str]:
    """OBS marks each run with a file in <config>/.sentinel and deletes it on a
    clean exit; a file left behind (an exit by kill, or one OBS did not finish)
    makes the next start stop at the "OBS Studio Crash Detected" dialog, which
    --disable-shutdown-check does not skip, and obs-websocket never answers
    (doorfid live runs 7 and 8). Only called with no OBS running, so every
    file there is stale."""
    folder = obs_config() / ".sentinel"
    removed = []
    for path in sorted(folder.glob("run_*")) if folder.is_dir() else []:
        try:
            path.unlink()
            removed.append(path.name)
        except OSError:
            pass
    return removed


def obs_window_titles(pids: list[int]) -> list[str]:
    """Top-level window titles of the given processes (why OBS does not answer)."""
    proto = ctypes.WINFUNCTYPE(wintypes.BOOL, wintypes.HWND, wintypes.LPARAM)
    titles = []

    def visit(hwnd, _):
        owner = wintypes.DWORD()
        user32.GetWindowThreadProcessId(hwnd, ctypes.byref(owner))
        if owner.value in pids:
            title = ctypes.create_unicode_buffer(256)
            user32.GetWindowTextW(hwnd, title, 256)
            if title.value:
                titles.append(f"{owner.value}:{title.value}")
        return True

    user32.EnumWindows(proto(visit), 0)
    return titles


def launch_obs() -> int:
    if not OBS_EXE.exists():
        raise ObsError(f"OBS not found at {OBS_EXE}")
    others = obs_processes()
    if not others:
        clear_stale_sentinels()
    args = [str(OBS_EXE), "--collection", NAME, "--profile", NAME, "--scene", NAME, "--minimize-to-tray",
            "--disable-shutdown-check", "--disable-updater", "--disable-missing-files-check"]
    # Another OBS runs (another trio set records): a second process on its own port.
    if others or INSTANCE > 1:
        args += ["--multi", "--websocket_port", str(OBS_PORT)]
    process = subprocess.Popen(args, cwd=str(OBS_EXE.parent), creationflags=0x00000008 | 0x00000200)  # DETACHED | NEW_GROUP
    return process.pid


def wait_obs(deadline_s: float = 60.0) -> Obs:
    end = time.time() + deadline_s
    while time.time() < end:
        obs = try_connect(2.0)
        if obs:
            return obs
        time.sleep(0.5)
    titles = obs_window_titles(obs_processes())
    raise ObsError(f"obs-websocket did not answer on port {OBS_PORT} within {deadline_s:.0f} s; "
                   f"OBS windows: {'; '.join(titles) or 'none'}")


def wait_ready(obs: "Obs", timeout_s: float = 30.0) -> None:
    """obs-websocket answers the handshake before OBS can take requests: until then every request
    returns 207 NotReady (down: record start right after a record stop that closed OBS). Poll a
    cheap request until it is accepted; 207 past the timeout is an error."""
    end = time.time() + timeout_s
    while True:
        reply = obs.call("GetRecordStatus", allow_fail=True)
        error = reply.get("_error") if isinstance(reply, dict) else None
        if not error:
            return
        if error.get("code") != 207 or time.time() >= end:
            raise ObsError(f"OBS on port {OBS_PORT} is not ready after {timeout_s:.0f} s: {error.get('code')} {error.get('comment', '')}")
        time.sleep(0.5)


def close_obs(pid: int, timeout_s: float = 30.0) -> str:
    """Ask OBS to exit (WM_CLOSE to its top-level windows); kill only as a last resort."""
    proto = ctypes.WINFUNCTYPE(wintypes.BOOL, wintypes.HWND, wintypes.LPARAM)
    targets = []

    def visit(hwnd, _):
        owner = wintypes.DWORD()
        user32.GetWindowThreadProcessId(hwnd, ctypes.byref(owner))
        cls = ctypes.create_unicode_buffer(256)
        user32.GetClassNameW(hwnd, cls, 256)
        title = ctypes.create_unicode_buffer(256)
        user32.GetWindowTextW(hwnd, title, 256)
        if owner.value == pid and cls.value.startswith("Qt") and title.value.startswith("OBS "):
            targets.append(hwnd)
        return True

    user32.EnumWindows(proto(visit), 0)
    for hwnd in targets:
        user32.PostMessageW(hwnd, 0x0010, 0, 0)  # WM_CLOSE
    end = time.time() + timeout_s
    while time.time() < end:
        if pid not in obs_processes():
            return f"closed (WM_CLOSE to {len(targets)} window(s))"
        time.sleep(0.5)
    subprocess.run(["taskkill", "/PID", str(pid), "/F"], capture_output=True)
    # A killed OBS leaves its run mark: clear it now, so the next start is clean.
    end = time.time() + 5
    while time.time() < end and pid in obs_processes():
        time.sleep(0.2)
    removed = clear_stale_sentinels() if not obs_processes() else []
    return f"killed after WM_CLOSE timeout; sentinel cleared {len(removed)}"


# ---------------------------------------------------------------- media probe

def ffprobe_duration(path: str) -> float | None:
    exe = shutil.which("ffprobe")
    if not exe:
        return None
    out = subprocess.run([exe, "-v", "error", "-show_entries", "format=duration", "-of", "json", path],
                         capture_output=True, text=True)
    try:
        return float(json.loads(out.stdout)["format"]["duration"])
    except (KeyError, ValueError, json.JSONDecodeError):
        return None


def frame_brightness(path: str, at: float) -> float | None:
    exe = shutil.which("ffmpeg")
    if not exe:
        return None
    out = subprocess.run([exe, "-v", "error", "-ss", f"{at:.3f}", "-i", path, "-frames:v", "1",
                          "-vf", "scale=160:-2,format=gray", "-f", "rawvideo", "-"], capture_output=True)
    return round(sum(out.stdout) / len(out.stdout), 2) if out.stdout else None


def luma_per_second(path: str) -> list[float]:
    """Mean gray level of one frame per second (one ffmpeg pass, 32x18 gray frames)."""
    exe = shutil.which("ffmpeg")
    if not exe:
        return []
    out = subprocess.run([exe, "-v", "error", "-i", path, "-vf", "fps=1,scale=32:18,format=gray",
                          "-f", "rawvideo", "-"], capture_output=True).stdout
    size = 32 * 18
    return [round(sum(out[i:i + size]) / size, 2) for i in range(0, len(out) - size + 1, size)]


def black_spans(lumas: list[float], threshold: float = 0.5) -> list[list[int]]:
    """[start, end) seconds where nothing is drawn (gray mean ~0: a restart gap, a lost capture).
    The game itself is dark (3-12 on average in its own frames), so only an empty canvas counts."""
    spans, start = [], None
    for t, v in enumerate(lumas):
        if v <= threshold and start is None:
            start = t
        elif v > threshold and start is not None:
            spans.append([start, t])
            start = None
    if start is not None:
        spans.append([start, len(lumas)])
    return spans


def probe(path: str) -> dict:
    p = Path(path)
    if not p.exists():
        return {"file": path, "exists": False}
    duration = ffprobe_duration(path)
    frames = []
    if duration:
        frames = [{"t": round(duration * f, 2), "meanLuma": frame_brightness(path, duration * f)} for f in (0.25, 0.5, 0.75)]
    # Per second: a restart of the set while recording (rebound, obs.py rebind) shows as one black
    # span followed by content; a capture that never came back is black to the end.
    lumas = luma_per_second(path)
    spans = black_spans(lumas)
    tail = len(lumas) - spans[-1][1] if spans else len(lumas)
    return {"file": str(p), "exists": True, "bytes": p.stat().st_size, "duration": duration, "frames": frames,
            "notBlack": bool(frames) and all((f["meanLuma"] or 0) > 8 for f in frames),
            "blackSpans": spans, "blackSeconds": sum(b - a for a, b in spans), "contentAtEndSeconds": tail}


# ---------------------------------------------------------------- commands

def read_state(path: Path) -> dict:
    return json.loads(path.read_text(encoding="utf-8")) if path.exists() else {}


def write_state(path: Path, state: dict) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_suffix(".tmp")
    tmp.write_text(json.dumps(state, indent=2), encoding="utf-8")
    os.replace(tmp, path)


def now_iso() -> str:
    return datetime.now(timezone.utc).astimezone().isoformat(timespec="seconds")


def check_h2t(obs: Obs) -> None:
    collection = obs.call("GetSceneCollectionList")["currentSceneCollectionName"]
    profile = obs.call("GetProfileList")["currentProfileName"]
    if collection != NAME or profile != NAME:
        raise ObsError(f"OBS is running with scene collection '{collection}' and profile '{profile}'. "
                       f"Close it (this tool starts OBS with the {NAME} collection and profile) or switch both to {NAME}.")


def setup_scene(obs: Obs, layout: str, windows: dict) -> list[dict]:
    canvas, cells = LAYOUTS[layout]
    obs.call("SetVideoSettings", {"baseWidth": canvas[0], "baseHeight": canvas[1], "outputWidth": canvas[0],
                                  "outputHeight": canvas[1], "fpsNumerator": FPS, "fpsDenominator": 1})
    scenes = [s["sceneName"] for s in obs.call("GetSceneList")["scenes"]]
    if NAME not in scenes:
        obs.call("CreateScene", {"sceneName": NAME})
    obs.call("SetCurrentProgramScene", {"sceneName": NAME})
    existing = {i["inputName"] for i in obs.call("GetInputList")["inputs"]}
    for name in INPUTS.values():
        if name in existing:
            obs.call("RemoveInput", {"inputName": name})
    time.sleep(0.3)
    return [bind_role(obs, role, cell, windows[role]) for role, cell in cells.items()]


def bind_role(obs: Obs, role: str, cell, window: dict) -> dict:
    """One window capture for this role's window, bound by its unique title (title:class:exe,
    priority = title), fitted into its cell."""
    settings = {"window": window_spec(window["title"], window["class"], Path(window["exe"]).name),
                "method": 2, "priority": 1, "client_area": True, "cursor": False, "capture_audio": False}
    created = obs.call("CreateInput", {"sceneName": NAME, "inputName": INPUTS[role],
                                       "inputKind": "window_capture", "inputSettings": settings,
                                       "sceneItemEnabled": True})
    item_id = created["sceneItemId"]
    end = time.time() + 15
    size = (0, 0)
    while time.time() < end:
        t = obs.call("GetSceneItemTransform", {"sceneName": NAME, "sceneItemId": item_id})["sceneItemTransform"]
        size = (int(t["sourceWidth"]), int(t["sourceHeight"]))
        if size[0] > 0 and size[1] > 0:
            break
        time.sleep(0.25)
    if not size[0]:
        raise ObsError(f"window capture of the {role} window '{window['title']}' (PID {window['pid']}) stayed empty for 15 s")
    obs.call("SetSceneItemTransform", {"sceneName": NAME, "sceneItemId": item_id,
                                       "sceneItemTransform": fit(cell, *size)})
    return {"role": role, "input": INPUTS[role], "sceneItemId": item_id, "pid": window["pid"], "title": window["title"],
            "hwnd": window["hwnd"], "source": list(size), "cell": list(cell)}


def cmd_start(args) -> dict:
    state_path = Path(args.state)
    old = read_state(state_path)
    if old.get("recording"):
        obs = try_connect()
        if obs:
            active = obs.call("GetRecordStatus")["outputActive"]
            obs.close()
            if active:
                raise ObsError(f"already recording '{old.get('label')}'; run record stop first")
    _, cells = LAYOUTS[args.layout]
    pids = {"authority": args.authority_pid, "guest": args.guest_pid, "guest2": args.guest2_pid}
    physical_pixels()
    windows = {}
    for role in cells:
        if not pids[role]:
            raise ObsError(f"layout {args.layout} needs the {role} instance; it is not running")
        windows[role] = game_window(pids[role], role)
    out_dir = str(Path(args.out).resolve())
    Path(out_dir).mkdir(parents=True, exist_ok=True)
    state = {"recording": False, "label": args.label, "layout": args.layout, "outDir": out_dir,
             "launchedObs": old.get("launchedObs", False), "obsPid": old.get("obsPid"),
             "globalBackup": old.get("globalBackup", {}), "protected": old.get("protected") or protected_hashes(),
             "createdFiles": old.get("createdFiles", [])}
    obs = try_connect()
    if obs is None:
        running = obs_processes()
        # OBS processes this tool launched for other trio sets (their state files) are expected.
        unknown = [pid for pid in running if pid not in sibling_obs_pids(state_path)]
        if unknown:
            titles = obs_window_titles(unknown)
            raise ObsError(f"OBS is running but obs-websocket does not answer on port {OBS_PORT}; OBS windows: "
                           + ("; ".join(titles) or "none"))
        state["createdFiles"] += ensure_h2t_files(out_dir, LAYOUTS[args.layout][0])
        # Only the first OBS sees the user's own global files: the others leave the backup to it.
        state["globalBackup"] = {} if running else backup_global(state_path.parent)
        state["obsPid"] = launch_obs()
        state["launchedObs"] = True
        write_state(state_path, state)
        obs = wait_obs()
    try:
        wait_ready(obs)
        check_h2t(obs)
        if obs.call("GetRecordStatus")["outputActive"]:
            raise ObsError("OBS is already recording")
        items = setup_scene(obs, args.layout, windows)
        obs.call("SetProfileParameter", {"parameterCategory": "Output", "parameterName": "FilenameFormatting",
                                         "parameterValue": f"{args.label}-%CCYY-%MM-%DD_%hh-%mm-%ss"})
        obs.call("SetRecordDirectory", {"recordDirectory": out_dir})
        obs.call("StartRecord")
        started = time.time()
        end = started + 10
        while time.time() < end and not obs.call("GetRecordStatus")["outputActive"]:
            time.sleep(0.1)
        state.update({"recording": True, "startedAt": now_iso(), "startedUnix": started, "items": items,
                      "rebinds": 0, "rebindLog": []})
        write_state(state_path, state)
        # The follower rebinds any role whose window is recreated while recording (restart by any path).
        state["followPid"] = start_follower(state_path)
        write_state(state_path, state)
        return {"state": "recording", "label": args.label, "layout": args.layout, "outDir": out_dir,
                "canvas": list(LAYOUTS[args.layout][0]), "items": items, "launchedObs": state["launchedObs"],
                "startedAt": state["startedAt"]}
    finally:
        obs.close()


def cmd_rebind(args) -> dict:
    """The set restarted instances while recording (trio stop/recover, a health-check restart):
    a window capture keeps the HWND it bound, so the new windows would stay black. Bind each
    restarted role's source to its new window; the recording goes on."""
    state_path = Path(args.state)
    state = read_state(state_path)
    if not state.get("recording"):
        return {"state": "not recording"}
    pids = {"authority": args.authority_pid, "guest": args.guest_pid, "guest2": args.guest2_pid}
    _, cells = LAYOUTS[state.get("layout", "trio")]
    old = {i["role"]: i for i in state.get("items", [])}
    obs = try_connect()
    if obs is None:
        raise ObsError(f"recording '{state.get('label')}' but obs-websocket does not answer on port {OBS_PORT}")
    rebound, kept = [], []
    try:
        physical_pixels()
        for role, cell in cells.items():
            item = old.get(role)
            if item and pids.get(role) == item.get("pid") and item.get("hwnd") in [w["hwnd"] for w in list_windows(pids[role])]:
                kept.append(role)
                continue
            if not pids.get(role):
                raise ObsError(f"the {role} instance is not running")
            window = game_window(pids[role], role)
            obs.call("RemoveInput", {"inputName": INPUTS[role]}, allow_fail=True)
            time.sleep(0.3)
            old[role] = bind_role(obs, role, cell, window)
            rebound.append(role)
    finally:
        obs.close()
    state["items"] = [old[r] for r in cells if r in old]
    state["rebinds"] = state.get("rebinds", 0) + (1 if rebound else 0)
    write_state(state_path, state)
    return {"state": "recording", "label": state.get("label"), "rebound": rebound, "kept": kept, "items": state["items"]}


def find_titled_window(title: str) -> dict | None:
    """The visible top-level window with exactly this (unique) title, of a Hades2.exe process."""
    found = []
    proto = ctypes.WINFUNCTYPE(wintypes.BOOL, wintypes.HWND, wintypes.LPARAM)

    def visit(hwnd, _):
        if user32.IsWindowVisible(hwnd):
            buf = ctypes.create_unicode_buffer(256)
            user32.GetWindowTextW(hwnd, buf, 256)
            if buf.value == title:
                owner = wintypes.DWORD()
                user32.GetWindowThreadProcessId(hwnd, ctypes.byref(owner))
                found.append(owner.value)
        return True

    user32.EnumWindows(proto(visit), 0)
    for pid in found:
        if Path(process_image(pid)).name.lower() == GAME_EXE.lower():
            return {"pid": pid}
    return None


def follow_step(obs: "Obs", state_path: Path) -> list[str]:
    """One check of a running recording: a role whose bound window is gone (its instance was
    restarted, by any path) is bound to the new window with its unique title as soon as that
    appears. Returns the roles rebound."""
    state = read_state(state_path)
    if not state.get("recording"):
        return []
    _, cells = LAYOUTS[state.get("layout", "trio")]
    items = {i["role"]: i for i in state.get("items", [])}
    rebound = []
    for role, cell in cells.items():
        item = items.get(role)
        if not item or user32.IsWindow(item.get("hwnd", 0)):
            continue
        new = find_titled_window(item["title"])
        if not new:
            continue  # still restarting: try again next time
        window = game_window(new["pid"], role)
        obs.call("RemoveInput", {"inputName": INPUTS[role]}, allow_fail=True)
        time.sleep(0.3)
        items[role] = bind_role(obs, role, cell, window)
        rebound.append(role)
    if rebound:
        state = read_state(state_path)  # record stop may have run meanwhile
        if state.get("recording"):
            state["items"] = [items[r] for r in cells if r in items]
            state["rebinds"] = state.get("rebinds", 0) + len(rebound)
            state.setdefault("rebindLog", []).append({"at": now_iso(), "roles": rebound})
            write_state(state_path, state)
    return rebound


def cmd_follow(args) -> dict:
    """Runs beside a recording (started by record start, stopped by record stop): every second,
    follow_step. Exits when the recording ends."""
    state_path = Path(args.state)
    physical_pixels()
    obs = None
    while True:
        state = read_state(state_path)
        if not state.get("recording") or state.get("followPid") not in (None, os.getpid()):
            return {"state": "done"}
        try:
            if obs is None:
                obs = try_connect()
            if obs is not None:
                follow_step(obs, state_path)
        except (OSError, ObsError):
            if obs is not None:
                try:
                    obs.close()
                except Exception:
                    pass
            obs = None
        time.sleep(1.0)


def start_follower(state_path: Path) -> int:
    args = [sys.executable, str(Path(__file__).resolve()), "follow", "--state", str(state_path), "--instance", str(INSTANCE)]
    process = subprocess.Popen(args, creationflags=0x00000008 | 0x00000200 | 0x08000000,  # DETACHED | NEW_GROUP | NO_WINDOW
                               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, stdin=subprocess.DEVNULL)
    return process.pid


def stop_follower(state: dict) -> str | None:
    pid = state.get("followPid")
    if not pid:
        return None
    subprocess.run(["taskkill", "/PID", str(pid), "/F"], capture_output=True)
    return str(pid)


def wait_stable(path: Path, timeout_s: float = 30.0) -> None:
    last, end = -1, time.time() + timeout_s
    while time.time() < end:
        size = path.stat().st_size if path.exists() else -1
        if size > 0 and size == last:
            try:
                with open(path, "ab"):
                    return
            except OSError:
                pass
        last = size
        time.sleep(0.5)


def cmd_stop(args) -> dict:
    state_path = Path(args.state)
    state = read_state(state_path)
    result = {"state": "stopped"}
    follower = stop_follower(state)
    if follower:
        result["follower"] = f"stopped {follower}"
        state = read_state(state_path)  # the follower may have written its last rebind
    result["rebinds"] = state.get("rebinds", 0)
    result["rebindLog"] = state.get("rebindLog", [])
    state["followPid"] = None
    obs = try_connect()
    if obs:
        try:
            status = obs.call("GetRecordStatus")
            if status["outputActive"]:
                stopped = obs.call("StopRecord")
                result["file"] = stopped.get("outputPath")
                result["wallSeconds"] = round(time.time() - state.get("startedUnix", time.time()), 2)
            for item in state.get("items", []):
                obs.call("RemoveInput", {"inputName": item["input"]}, allow_fail=True)
            result["removedInputs"] = [i["input"] for i in state.get("items", [])]
        finally:
            obs.close()
    elif state.get("recording"):
        result["warning"] = "OBS is not reachable; nothing to stop"
    if result.get("file"):
        wait_stable(Path(result["file"]))
        result.update({k: v for k, v in probe(result["file"]).items() if k in ("bytes", "duration", "frames", "notBlack", "blackSpans", "blackSeconds", "contentAtEndSeconds")})
    if state.get("launchedObs") and state.get("obsPid"):
        result["obs"] = close_obs(state["obsPid"]) if state["obsPid"] in obs_processes() else "already exited"
        result["globalConfig"] = restore_global_shared(state_path, state.get("globalBackup", {}))
        state["launchedObs"], state["obsPid"], state["globalBackup"] = False, None, {}
    protected = state.get("protected") or {}
    if protected:
        result["userObsFilesUnchanged"] = all(sha256(Path(p)) == h for p, h in protected.items())
        state["protected"] = None if not state.get("launchedObs") else protected
    result.update({"label": state.get("label"), "layout": state.get("layout"), "startedAt": state.get("startedAt")})
    state.update({"recording": False, "items": [], "last": result})
    write_state(state_path, state)
    return result


def cmd_status(args) -> dict:
    state = read_state(Path(args.state))
    result = {"obsRunning": bool(obs_processes()), "recording": False, "label": state.get("label"),
              "layout": state.get("layout"), "startedAt": state.get("startedAt"), "launchedObs": state.get("launchedObs", False),
              "last": state.get("last")}
    obs = try_connect()
    if obs:
        try:
            status = obs.call("GetRecordStatus")
            result.update({"recording": status["outputActive"], "timecode": status.get("outputTimecode"),
                           "seconds": round(status.get("outputDuration", 0) / 1000, 2), "bytes": status.get("outputBytes"),
                           "collection": obs.call("GetSceneCollectionList")["currentSceneCollectionName"],
                           "profile": obs.call("GetProfileList")["currentProfileName"]})
            inputs = {i["inputName"] for i in obs.call("GetInputList")["inputs"]}
            result["inputs"] = sorted(inputs & set(INPUTS.values()))
        finally:
            obs.close()
    return result


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="cmd", required=True)
    s = sub.add_parser("start")
    s.add_argument("--state", required=True)
    s.add_argument("--label", required=True)
    s.add_argument("--layout", choices=sorted(LAYOUTS), default="trio")
    s.add_argument("--out", required=True)
    s.add_argument("--authority-pid", type=int, default=0)
    s.add_argument("--guest-pid", type=int, default=0)
    s.add_argument("--guest2-pid", type=int, default=0)
    s.add_argument("--instance", type=int, default=1)
    for name in ("stop", "status"):
        q = sub.add_parser(name)
        q.add_argument("--state", required=True)
        q.add_argument("--instance", type=int, default=1)
    f = sub.add_parser("follow")
    f.add_argument("--state", required=True)
    f.add_argument("--instance", type=int, default=1)
    b = sub.add_parser("rebind")
    b.add_argument("--state", required=True)
    b.add_argument("--instance", type=int, default=1)
    for role in ("authority", "guest", "guest2"):
        b.add_argument(f"--{role}-pid", type=int, default=0)
    p = sub.add_parser("probe")
    p.add_argument("file")
    args = parser.parse_args(argv)
    try:
        if getattr(args, "instance", 1) != 1:
            configure(args.instance)
        if args.cmd == "start":
            if not all(c.isalnum() or c in "-_" for c in args.label) or not args.label:
                raise ObsError("label must be letters, digits, - or _")
            out = cmd_start(args)
        elif args.cmd == "stop":
            out = cmd_stop(args)
        elif args.cmd == "follow":
            out = cmd_follow(args)
        elif args.cmd == "rebind":
            out = cmd_rebind(args)
        elif args.cmd == "status":
            out = cmd_status(args)
        else:
            out = probe(args.file)
    except ObsError as error:
        print(json.dumps({"error": str(error)}, ensure_ascii=False))
        return 2
    print(json.dumps(out, ensure_ascii=False))
    return 0


if __name__ == "__main__":
    sys.exit(main())
