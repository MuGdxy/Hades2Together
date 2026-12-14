#!/usr/bin/env python3
"""CLI-driven Co-op Save E2E Showcase + OBS Recorder + FFmpeg Chapter Stitch.

Drives the full 3-chapter co-op save lifecycle strictly through `h2t.exe` CLI,
`PlayerSeatClient`, `tools/media/obs.py`, and `ffmpeg`, with strict D040
Saved Games isolation and PID-scoped process cleanup.
"""

from __future__ import annotations

import argparse
import ctypes
import hashlib
import json
import math
import os
import shutil
import subprocess
import sys
import tempfile
import time
import uuid
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Callable

REPO_ROOT_DEFAULT = Path(__file__).resolve().parents[2]
PLAYER_TOOLS_DIR = REPO_ROOT_DEFAULT / "tools" / "player"
MEDIA_TOOLS_DIR = REPO_ROOT_DEFAULT / "tools" / "media"
for _p in (PLAYER_TOOLS_DIR, MEDIA_TOOLS_DIR):
    if str(_p) not in sys.path:
        sys.path.insert(0, str(_p))

from agent_config import HubAutonomyConfig  # noqa: E402
from motor_control import MotorState, compute_motor_step  # noqa: E402
import obs as obs_mod  # noqa: E402
from seat_client import PlayerSeatClient  # noqa: E402


SUPPORTED_LAYOUTS = ("guests", "guests-stack", "guest-single", "trio")
DEFAULT_FONT_CANDIDATES = (
    Path("C:/Windows/Fonts/msyh.ttc"),
    Path("C:/Windows/Fonts/segoeui.ttf"),
    Path("C:/Windows/Fonts/arial.ttf"),
)
H2T_PLUGIN_DIR_NAME = "MuGdxy-Hades2Together"
INSTANCE_ROLES = ("authority", "client-host", "ai-guest")
ROM_ERROR_SUBSTRINGS = (
    "Optional has no value",
    "stack traceback",
    "attempt to ",
    "Dumping stacktrace",
)
CHAPTER_CARDS = (
    (
        "1/3 New Save -> Vanilla Night 1 (F_Opening01)",
        "h2t save create + h2t save now",
    ),
    (
        "2/3 Resume Saved Run -> State Restored",
        "h2t save show + export + clone + import",
    ),
    (
        "3/3 Hub Save -> Zero-Flash Direct Boot (Hub_PreRun)",
        "roomId=1 | F_Opening01=0 | Native AI Nav",
    ),
)


class ShowcaseError(RuntimeError):
    """Raised when a showcase precondition, CLI call, or verification fails."""


# ---------------------------------------------------------------------------
# CLI & Paths
# ---------------------------------------------------------------------------


def default_out_dir() -> Path:
    ts = datetime.now(timezone.utc).strftime("%Y%m%d-%H%M%S")
    agent_tmp = os.environ.get("AGENT_SERVER_TMP", "").strip()
    base = Path(agent_tmp) if agent_tmp else Path(tempfile.gettempdir())
    return base / f"save-showcase-{ts}"


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description="CLI-driven 3-chapter Co-op Save E2E showcase & OBS recorder."
    )
    parser.add_argument(
        "--out-dir",
        type=Path,
        default=None,
        help="Output directory for segments/, save-showcase.mp4, and report.json "
        "(defaults to $AGENT_SERVER_TMP/save-showcase-<timestamp>).",
    )
    parser.add_argument(
        "--h2t-bin",
        type=Path,
        default=None,
        help="Path to h2t.exe (default: <repo>/launcher/target/release/h2t.exe).",
    )
    parser.add_argument(
        "--repo-dir",
        type=Path,
        default=REPO_ROOT_DEFAULT,
        help="Hades2Together repository root (auto-detected from __file__).",
    )
    parser.add_argument(
        "--mod-stage-dir",
        type=Path,
        default=None,
        help="Optional directory containing Ship/d3d12.dll and ReturnOfModding deps.",
    )
    parser.add_argument(
        "--layout",
        choices=SUPPORTED_LAYOUTS,
        default="guests",
        help="OBS capture layout (default: guests = 1920x540 side-by-side).",
    )
    parser.add_argument("--port", type=int, default=27916, help="Player virtual port (default: 27916).")
    parser.add_argument("--web-port", type=int, default=27917, help="Authority authWeb port (default: 27917).")
    parser.add_argument("--no-record", action="store_true", help="Skip OBS recording; CLI + live checks only.")
    parser.add_argument("--no-stitch", action="store_true", help="Keep individual segments without ffmpeg stitching.")
    parser.add_argument("--keep-workdir", action="store_true", help="Keep isolated temp workdir/cfg after run.")
    parser.add_argument(
        "--segment-sec",
        type=float,
        default=10.0,
        help="Active gameplay capture duration per chapter in seconds (default: 10.0).",
    )
    parser.add_argument(
        "--ship-dir",
        type=Path,
        default=None,
        help="Optional Hades II Ship directory override passed to h2t room host.",
    )
    return parser


def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    args = build_parser().parse_args(argv)
    args.repo_dir = Path(args.repo_dir).resolve()
    if args.h2t_bin is None:
        args.h2t_bin = args.repo_dir / "launcher" / "target" / "release" / "h2t.exe"
    else:
        args.h2t_bin = Path(args.h2t_bin).resolve()
    if args.out_dir is None:
        args.out_dir = default_out_dir()
    else:
        args.out_dir = Path(args.out_dir).resolve()
    if args.mod_stage_dir is not None:
        args.mod_stage_dir = Path(args.mod_stage_dir).resolve()
    if args.ship_dir is not None:
        args.ship_dir = Path(args.ship_dir).resolve()
    if args.segment_sec <= 0:
        raise SystemExit("--segment-sec must be > 0")
    return args


# ---------------------------------------------------------------------------
# D040 Saved Games Guard & Mod Staging
# ---------------------------------------------------------------------------


def _windows_known_saved_games() -> Path:
    if sys.platform != "win32":
        return Path.home() / "Saved Games" / "Hades II"
    class GUID(ctypes.Structure):
        _fields_ = [("b", ctypes.c_byte * 16)]

    gid = GUID()
    ctypes.memmove(
        ctypes.byref(gid),
        uuid.UUID("4C5C32FF-BB9D-43B0-B5B4-2D72E54EAAA4").bytes_le,
        16,
    )
    ptr = ctypes.c_wchar_p()
    hr = ctypes.windll.shell32.SHGetKnownFolderPath(ctypes.byref(gid), 0, None, ctypes.byref(ptr))
    if hr != 0 or not ptr.value:
        return Path.home() / "Saved Games" / "Hades II"
    return Path(ptr.value) / "Hades II"


def real_saved_games_dir() -> Path:
    override = os.environ.get("H2T_SAVED_GAMES_DIR", "").strip()
    if override:
        return Path(override)
    return _windows_known_saved_games()


def assert_not_saved_games(path: Path, saved_dir: Path | None = None) -> None:
    target = path.resolve()
    sg = (saved_dir or real_saved_games_dir()).resolve()
    if target == sg or sg in target.parents:
        raise ShowcaseError(f"D040 refusal: path {target} lies inside retail Saved Games ({sg})")


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as fh:
        for chunk in iter(lambda: fh.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def compute_dir_manifest(root: Path) -> dict[str, Any]:
    root_path = Path(root)
    files: dict[str, dict[str, Any]] = {}
    dirs: list[str] = []
    if root_path.is_dir():
        for dirpath, subdirs, names in os.walk(root_path):
            subdirs.sort()
            names.sort()
            for sub in subdirs:
                rel = (Path(dirpath) / sub).relative_to(root_path).as_posix()
                dirs.append(rel)
            for name in names:
                full = Path(dirpath) / name
                rel = full.relative_to(root_path).as_posix()
                try:
                    st = full.stat()
                    files[rel] = {"sha256": sha256_file(full), "size": st.st_size}
                except OSError as exc:
                    files[rel] = {"error": str(exc)}
    return {
        "path": str(root_path),
        "exists": root_path.is_dir(),
        "files": files,
        "dirs": sorted(dirs),
    }


def compare_dir_manifests(before: dict[str, Any], after: dict[str, Any]) -> dict[str, Any]:
    fa = before.get("files", {})
    fb = after.get("files", {})
    da = set(before.get("dirs", []))
    db = set(after.get("dirs", []))
    added = sorted(set(fb) - set(fa))
    removed = sorted(set(fa) - set(fb))
    changed = sorted(
        k
        for k in (set(fa) & set(fb))
        if (fa[k].get("sha256"), fa[k].get("size"), fa[k].get("error"))
        != (fb[k].get("sha256"), fb[k].get("size"), fb[k].get("error"))
    )
    dirs_added = sorted(db - da)
    dirs_removed = sorted(da - db)
    equal = not (added or removed or changed or dirs_added or dirs_removed)
    return {
        "path": after.get("path") or before.get("path"),
        "equal": equal,
        "filesBefore": len(fa),
        "filesAfter": len(fb),
        "added": added,
        "removed": removed,
        "changed": changed,
        "dirsAdded": dirs_added,
        "dirsRemoved": dirs_removed,
    }


def resolve_mod_stage_dir(repo_dir: Path, h2t_bin: Path, explicit: Path | None) -> Path | None:
    if explicit is not None:
        if not explicit.is_dir():
            raise ShowcaseError(f"--mod-stage-dir does not exist: {explicit}")
        return explicit
    candidates = (
        repo_dir / "launcher" / "target" / "release" / "_mod_resource_stage",
        h2t_bin.parent / "_mod_resource_stage",
    )
    for cand in candidates:
        if cand.is_dir():
            return cand
    return None


def _copy_filtered_rom_deps(src_rom: Path, dst_rom: Path) -> None:
    skip_plugin = f"plugins/{H2T_PLUGIN_DIR_NAME}".lower()
    for dirpath, _, names in os.walk(src_rom):
        rel_dir = Path(dirpath).relative_to(src_rom)
        rel_norm = rel_dir.as_posix().lower()
        if rel_norm == skip_plugin or rel_norm.startswith(skip_plugin + "/"):
            continue
        target_dir = dst_rom / rel_dir
        target_dir.mkdir(parents=True, exist_ok=True)
        for name in names:
            if name.lower().startswith("logoutput.log"):
                continue
            shutil.copy2(Path(dirpath) / name, target_dir / name)


def stage_isolated_mod_cache(
    cfg_dir: Path,
    repo_dir: Path,
    mod_stage_dir: Path | None,
) -> Path:
    """Stage ReturnOfModding deps (if available) + live <repo>/src into <cfg>/mod-cache."""
    src_lua = repo_dir / "src"
    if not src_lua.is_dir():
        raise ShowcaseError(f"Live repo mod source missing: {src_lua}")

    mod_cache = cfg_dir / "mod-cache"
    ship_cache = mod_cache / "Ship"
    rom_dst = ship_cache / "ReturnOfModding"
    plugin_dst = rom_dst / "plugins" / H2T_PLUGIN_DIR_NAME

    if mod_stage_dir is not None:
        stage_ship = mod_stage_dir / "Ship" if (mod_stage_dir / "Ship").is_dir() else mod_stage_dir
        dll_src = stage_ship / "d3d12.dll"
        if dll_src.is_file():
            ship_cache.mkdir(parents=True, exist_ok=True)
            shutil.copy2(dll_src, ship_cache / "d3d12.dll")
        rom_src = stage_ship / "ReturnOfModding"
        if rom_src.is_dir():
            _copy_filtered_rom_deps(rom_src, rom_dst)

    if plugin_dst.exists():
        shutil.rmtree(plugin_dst)
    plugin_dst.parent.mkdir(parents=True, exist_ok=True)
    shutil.copytree(src_lua, plugin_dst)
    return plugin_dst


# ---------------------------------------------------------------------------
# CLI Execution & PID Management
# ---------------------------------------------------------------------------


def _parse_json_stdout(stdout_text: str, cmd_desc: str) -> Any:
    raw = stdout_text.strip()
    if not raw:
        raise ShowcaseError(f"Command produced empty stdout: {cmd_desc}")
    try:
        return json.loads(raw)
    except json.JSONDecodeError as exc:
        raise ShowcaseError(f"Invalid JSON from {cmd_desc}: {exc}; raw={raw[:400]!r}") from exc


def run_h2t_cli(
    h2t_bin: Path,
    cfg_dir: Path,
    repo_dir: Path,
    args: list[str],
    *,
    timeout: float = 60.0,
) -> Any:
    cmd = [
        str(h2t_bin),
        "--config-dir",
        str(cfg_dir),
        "--repo-dir",
        str(repo_dir),
        *args,
    ]
    if "--json" not in cmd:
        cmd.append("--json")
    proc = subprocess.run(
        cmd,
        cwd=str(repo_dir),
        capture_output=True,
        text=True,
        encoding="utf-8",
        errors="replace",
        timeout=timeout,
    )
    if proc.returncode != 0:
        raise ShowcaseError(
            f"h2t CLI failed (rc={proc.returncode}): {' '.join(cmd)}\n"
            f"stdout={proc.stdout.strip()[:400]}\nstderr={proc.stderr.strip()[:400]}"
        )
    return _parse_json_stdout(proc.stdout, " ".join(args))


def run_h2t_launch(
    h2t_bin: Path,
    cfg_dir: Path,
    repo_dir: Path,
    args: list[str],
    log_dir: Path,
    tag: str,
    *,
    timeout: float = 120.0,
) -> dict[str, Any]:
    """Run `h2t room host --launch --json` with file-redirected stdio (never PIPE).

    Spawned Hades2.exe processes on Windows inherit pipe handles, which would cause
    `subprocess.run(capture_output=True)` to hang waiting for EOF.
    """
    log_dir.mkdir(parents=True, exist_ok=True)
    stdout_path = log_dir / f"{tag}.stdout.log"
    stderr_path = log_dir / f"{tag}.stderr.log"
    cmd = [
        str(h2t_bin),
        "--config-dir",
        str(cfg_dir),
        "--repo-dir",
        str(repo_dir),
        *args,
    ]
    if "--json" not in cmd:
        cmd.append("--json")

    with open(stdout_path, "wb") as fout, open(stderr_path, "wb") as ferr:
        proc = subprocess.run(
            cmd,
            cwd=str(repo_dir),
            stdin=subprocess.DEVNULL,
            stdout=fout,
            stderr=ferr,
            timeout=timeout,
        )

    stdout_text = stdout_path.read_text(encoding="utf-8", errors="replace")
    stderr_text = stderr_path.read_text(encoding="utf-8", errors="replace")
    if proc.returncode != 0:
        raise ShowcaseError(
            f"h2t launch failed (rc={proc.returncode}): {' '.join(cmd)}\n"
            f"stdout={stdout_text.strip()[:400]}\nstderr={stderr_text.strip()[:400]}"
        )
    data = _parse_json_stdout(stdout_text, " ".join(args))
    if not isinstance(data, dict):
        raise ShowcaseError(f"Expected JSON object from launch command, got {type(data).__name__}")
    return data


def extract_session_pids(launch_json: dict[str, Any]) -> dict[str, Any]:
    by_role: dict[str, int] = {}
    all_pids: list[int] = []
    for proc in launch_json.get("processes") or []:
        if not isinstance(proc, dict):
            continue
        role = str(proc.get("role") or "").strip()
        raw_pid = proc.get("pid")
        if not isinstance(raw_pid, int) or raw_pid <= 0:
            continue
        all_pids.append(raw_pid)
        if role:
            by_role[role] = raw_pid
    return {
        "authority": by_role.get("authority", 0),
        "client": by_role.get("client", 0),
        "ai_client": by_role.get("ai_client", 0),
        "agent_runner": by_role.get("agent_runner", 0),
        "byRole": by_role,
        "allPids": all_pids,
    }


def is_pid_alive(pid: int) -> bool:
    if pid <= 0:
        return False
    if sys.platform == "win32":
        res = subprocess.run(
            ["tasklist", "/FI", f"PID eq {pid}", "/FO", "CSV", "/NH"],
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
        )
        return f'"{pid}"' in res.stdout
    try:
        os.kill(pid, 0)
        return True
    except OSError:
        return False


def kill_pid_tree(pid: int) -> None:
    if pid <= 0:
        return
    if sys.platform == "win32":
        subprocess.run(
            ["taskkill", "/PID", str(pid), "/T", "/F"],
            capture_output=True,
            text=True,
        )
    else:
        try:
            os.kill(pid, 15)
        except OSError:
            pass


def kill_isolated_agent_runner(launch_json: dict[str, Any], work_dir: Path) -> int | None:
    """Terminate ONLY the auto-spawned agent_runner PID belonging to our isolated workdir."""
    work_norm = str(work_dir.resolve()).lower()
    for proc in launch_json.get("processes") or []:
        if not isinstance(proc, dict) or proc.get("role") != "agent_runner":
            continue
        pid = proc.get("pid")
        if not isinstance(pid, int) or pid <= 0:
            continue
        log_path = str(proc.get("logPath") or proc.get("log_path") or "").lower()
        preview = str(proc.get("commandLinePreview") or proc.get("command_line_preview") or "").lower()
        if (log_path or preview) and (work_norm not in log_path and work_norm not in preview):
            continue
        kill_pid_tree(pid)
        return pid
    return None


def stop_tracked_pids(pids: list[int] | set[int]) -> None:
    for pid in sorted(set(pids), reverse=True):
        if pid > 0:
            kill_pid_tree(pid)


# ---------------------------------------------------------------------------
# ReturnOfModding Log Scanner
# ---------------------------------------------------------------------------


def scan_rom_logs(
    rom_dir: Path,
    map_names: tuple[str, ...] = ("F_Opening01", "Hub_PreRun"),
) -> dict[str, Any]:
    """Scan ReturnOfModding/LogOutput.log* for map loads and real Lua/engine errors.

    Ignores `Game loading lua script:` lines for map mentions & errors, and ignores
    benign `Can't save load` lines inside `[ERROR/` entries.
    """
    log_files = sorted(rom_dir.glob("LogOutput.log*")) if rom_dir.is_dir() else []
    map_mentions: dict[str, list[str]] = {m: [] for m in map_names}
    errors: list[str] = []

    for lf in log_files:
        text = lf.read_text(encoding="utf-8", errors="replace")
        for idx, raw_line in enumerate(text.splitlines(), start=1):
            line = raw_line.strip()
            if not line or "Game loading lua script:" in line:
                continue
            for m in map_names:
                if m in line:
                    map_mentions[m].append(f"{lf.name}:{idx}: {line}")
            is_err = any(pat in line for pat in ROM_ERROR_SUBSTRINGS) or (
                "[ERROR/" in line and "Can't save load" not in line
            )
            if is_err:
                errors.append(f"{lf.name}:{idx}: {line}")

    return {
        "romDir": str(rom_dir),
        "files": [p.name for p in log_files],
        "mapMentions": map_mentions,
        "errors": errors,
    }


def scan_all_instance_logs(
    work_dir: Path,
    roles: tuple[str, ...] = INSTANCE_ROLES,
    map_names: tuple[str, ...] = ("F_Opening01", "Hub_PreRun"),
) -> dict[str, dict[str, Any]]:
    results: dict[str, dict[str, Any]] = {}
    for role in roles:
        rom_dir = work_dir / "instances" / role / "Ship" / "ReturnOfModding"
        results[role] = scan_rom_logs(rom_dir, map_names=map_names)
    return results


def clear_rom_logs(work_dir: Path, roles: tuple[str, ...] = INSTANCE_ROLES) -> int:
    removed = 0
    for role in roles:
        rom_dir = work_dir / "instances" / role / "Ship" / "ReturnOfModding"
        if not rom_dir.is_dir():
            continue
        for p in rom_dir.glob("LogOutput.log*"):
            try:
                p.unlink()
                removed += 1
            except OSError:
                pass
    return removed


# ---------------------------------------------------------------------------
# OBS & FFmpeg Stitching
# ---------------------------------------------------------------------------


def build_obs_start_args(
    state_path: Path,
    label: str,
    layout: str,
    out_dir: Path,
    pids: dict[str, Any],
) -> list[str]:
    args = [
        "start",
        "--state",
        str(state_path),
        "--label",
        label,
        "--layout",
        layout,
        "--out",
        str(out_dir),
    ]
    if pids.get("client"):
        args.extend(["--guest-pid", str(pids["client"])])
    if layout in ("guests", "guests-stack", "trio") and pids.get("ai_client"):
        args.extend(["--guest2-pid", str(pids["ai_client"])])
    if layout == "trio" and pids.get("authority"):
        args.extend(["--authority-pid", str(pids["authority"])])
    return args


def run_obs_cmd(obs_py: Path, args: list[str], *, timeout: float = 90.0) -> dict[str, Any]:
    proc = subprocess.run(
        [sys.executable, str(obs_py), *args],
        capture_output=True,
        text=True,
        encoding="utf-8",
        errors="replace",
        timeout=timeout,
    )
    data = _parse_json_stdout(proc.stdout, f"obs.py {' '.join(args)}")
    if proc.returncode != 0 or (isinstance(data, dict) and data.get("error")):
        err = data.get("error") if isinstance(data, dict) else proc.stderr
        raise ShowcaseError(f"obs.py {' '.join(args)} failed: {err}")
    return data


def probe_video_dimensions(video_path: Path, layout: str) -> tuple[int, int]:
    ffprobe = shutil.which("ffprobe")
    if ffprobe and video_path.is_file():
        res = subprocess.run(
            [
                ffprobe,
                "-v",
                "error",
                "-select_streams",
                "v:0",
                "-show_entries",
                "stream=width,height",
                "-of",
                "json",
                str(video_path),
            ],
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
        )
        if res.returncode == 0:
            try:
                streams = json.loads(res.stdout).get("streams") or []
                if streams:
                    w = int(streams[0]["width"])
                    h = int(streams[0]["height"])
                    if w > 0 and h > 0:
                        return w, h
            except (KeyError, ValueError, TypeError, json.JSONDecodeError):
                pass
    return obs_mod.LAYOUTS[layout][0]


def pick_ffmpeg_font(candidates: tuple[Path, ...] = DEFAULT_FONT_CANDIDATES) -> Path | None:
    for cand in candidates:
        if cand.is_file():
            return cand
    return None


def escape_ffmpeg_drawtext_path(path: Path | str) -> str:
    s = str(path).replace("\\", "/")
    s = s.replace(":", r"\:").replace("'", r"\'")
    return s


def escape_ffmpeg_drawtext_text(text: str) -> str:
    return (
        text.replace("\\", r"\\")
        .replace(":", r"\:")
        .replace("'", r"\'")
        .replace("%", r"\%")
    )


def build_title_card_cmd(
    ffmpeg_exe: str,
    out_mp4: Path,
    width: int,
    height: int,
    title: str,
    subtitle: str,
    *,
    duration: float = 2.2,
    fps: int = 30,
    font_path: Path | None = None,
) -> list[str]:
    title_size = max(22, int(round(height * 0.068)))
    sub_size = max(16, int(round(height * 0.042)))
    font_opt = f"fontfile='{escape_ffmpeg_drawtext_path(font_path)}':" if font_path else ""
    vf = (
        f"drawtext={font_opt}text='{escape_ffmpeg_drawtext_text(title)}':"
        f"fontcolor=0xf8fafc:fontsize={title_size}:x=(w-text_w)/2:y=(h-text_h)/2-{int(height * 0.06)},"
        f"drawtext={font_opt}text='{escape_ffmpeg_drawtext_text(subtitle)}':"
        f"fontcolor=0x94a3b8:fontsize={sub_size}:x=(w-text_w)/2:y=(h+text_h)/2+{int(height * 0.03)}"
    )
    return [
        ffmpeg_exe,
        "-y",
        "-f",
        "lavfi",
        "-i",
        f"color=c=0x0f172a:s={width}x{height}:r={fps}:d={duration:.2f}",
        "-vf",
        vf,
        "-an",
        "-c:v",
        "libx264",
        "-preset",
        "fast",
        "-crf",
        "20",
        "-pix_fmt",
        "yuv420p",
        "-r",
        str(fps),
        "-video_track_timescale",
        "15360",
        str(out_mp4),
    ]


def build_normalize_segment_cmd(
    ffmpeg_exe: str,
    src_mp4: Path,
    out_mp4: Path,
    width: int,
    height: int,
    *,
    fps: int = 30,
) -> list[str]:
    vf = (
        f"scale={width}:{height}:force_original_aspect_ratio=decrease,"
        f"pad={width}:{height}:(ow-iw)/2:(oh-ih)/2:color=0x0f172a,"
        f"setsar=1,fps={fps},format=yuv420p"
    )
    return [
        ffmpeg_exe,
        "-y",
        "-i",
        str(src_mp4),
        "-vf",
        vf,
        "-an",
        "-c:v",
        "libx264",
        "-preset",
        "fast",
        "-crf",
        "20",
        "-pix_fmt",
        "yuv420p",
        "-r",
        str(fps),
        "-video_track_timescale",
        "15360",
        str(out_mp4),
    ]


def build_concat_cmd(ffmpeg_exe: str, list_file: Path, out_mp4: Path) -> list[str]:
    return [
        ffmpeg_exe,
        "-y",
        "-f",
        "concat",
        "-safe",
        "0",
        "-i",
        str(list_file),
        "-c",
        "copy",
        "-movflags",
        "+faststart",
        str(out_mp4),
    ]


def write_concat_manifest(list_file: Path, clip_paths: list[Path]) -> None:
    lines = []
    for clip in clip_paths:
        escaped = str(clip.resolve()).replace("'", r"'\''")
        lines.append(f"file '{escaped}'")
    list_file.write_text("\n".join(lines) + "\n", encoding="utf-8")


def stitch_showcase_video(
    segment_paths: list[Path],
    out_mp4: Path,
    work_tmp: Path,
    layout: str,
    obs_py: Path,
    *,
    cards: tuple[tuple[str, str], ...] = CHAPTER_CARDS,
    duration: float = 2.2,
) -> dict[str, Any]:
    if len(segment_paths) != len(cards):
        raise ShowcaseError(f"Expected {len(cards)} segments for stitching, got {len(segment_paths)}")
    ffmpeg_exe = shutil.which("ffmpeg")
    if not ffmpeg_exe:
        raise ShowcaseError("ffmpeg not found on PATH; cannot stitch save-showcase.mp4")

    width, height = probe_video_dimensions(segment_paths[0], layout)
    font_path = pick_ffmpeg_font()
    stitch_dir = work_tmp / "stitch"
    stitch_dir.mkdir(parents=True, exist_ok=True)
    clip_list: list[Path] = []

    for idx, (seg_path, (title, subtitle)) in enumerate(zip(segment_paths, cards), start=1):
        card_mp4 = stitch_dir / f"card_{idx}.mp4"
        norm_mp4 = stitch_dir / f"seg_{idx}_norm.mp4"
        card_cmd = build_title_card_cmd(
            ffmpeg_exe, card_mp4, width, height, title, subtitle, duration=duration, font_path=font_path
        )
        res_card = subprocess.run(card_cmd, capture_output=True, text=True, encoding="utf-8", errors="replace")
        if res_card.returncode != 0:
            raise ShowcaseError(f"ffmpeg title card {idx} failed: {res_card.stderr[-400:]}")

        norm_cmd = build_normalize_segment_cmd(ffmpeg_exe, seg_path, norm_mp4, width, height)
        res_norm = subprocess.run(norm_cmd, capture_output=True, text=True, encoding="utf-8", errors="replace")
        if res_norm.returncode != 0:
            raise ShowcaseError(f"ffmpeg normalize segment {idx} failed: {res_norm.stderr[-400:]}")

        clip_list.extend([card_mp4, norm_mp4])

    concat_list = stitch_dir / "concat.txt"
    write_concat_manifest(concat_list, clip_list)
    out_mp4.parent.mkdir(parents=True, exist_ok=True)
    concat_cmd = build_concat_cmd(ffmpeg_exe, concat_list, out_mp4)
    res_cat = subprocess.run(concat_cmd, capture_output=True, text=True, encoding="utf-8", errors="replace")
    if res_cat.returncode != 0:
        raise ShowcaseError(f"ffmpeg concat failed: {res_cat.stderr[-400:]}")

    probe = run_obs_cmd(obs_py, ["probe", str(out_mp4)])
    return {
        "file": str(out_mp4),
        "canvas": [width, height],
        "font": str(font_path) if font_path else None,
        "probe": probe,
    }


# ---------------------------------------------------------------------------
# Live Polling & Choreography
# ---------------------------------------------------------------------------


def wait_for_save_status(
    h2t_bin: Path,
    cfg_dir: Path,
    repo_dir: Path,
    web_port: int,
    tracked_pids: list[int],
    predicate: Callable[[dict[str, Any]], bool],
    *,
    timeout_sec: float = 120.0,
    poll_sec: float = 0.75,
    desc: str = "authority /api/status",
) -> dict[str, Any]:
    deadline = time.monotonic() + timeout_sec
    last_status: dict[str, Any] | None = None
    last_err: str | None = None
    while time.monotonic() < deadline:
        for pid in tracked_pids:
            if pid > 0 and not is_pid_alive(pid):
                raise ShowcaseError(f"Spawned process PID {pid} exited unexpectedly while waiting for {desc}")
        try:
            st = run_h2t_cli(
                h2t_bin,
                cfg_dir,
                repo_dir,
                ["save", "status", "--web-port", str(web_port), "--json"],
                timeout=10.0,
            )
            if isinstance(st, dict):
                last_status = st
                if predicate(st):
                    return st
        except Exception as exc:
            last_err = str(exc)
        time.sleep(poll_sec)
    raise ShowcaseError(f"Timed out waiting for {desc}; last_status={last_status}; last_err={last_err}")


def perform_night1_choreography(client: PlayerSeatClient, duration_sec: float) -> dict[str, Any]:
    """Drive lively movement & combat gestures in Night 1 (F_Opening01) for showcase video."""
    end = time.monotonic() + max(1.0, duration_sec)
    steps = 0
    gestures = (
        ("move", 1.0, 0.25, False),
        ("cast", 0.9, -0.3, False),
        ("move", 0.3, 1.0, True),
        ("primary", -0.8, 0.4, False),
        ("move", -1.0, -0.25, False),
        ("special", 0.4, -0.9, False),
        ("move", 0.2, -1.0, True),
        ("primary", 1.0, 0.1, False),
    )
    while time.monotonic() < end:
        try:
            view = client.observe(capture=False)
            modals = view.get("modals") or {}
            if modals.get("cutsceneLock"):
                client.cutscene_skip(timeout=1.0)
            elif modals.get("dialogue"):
                client.talk("advance", timeout=1.0)
        except Exception:
            pass

        kind, dx, dy, dash = gestures[steps % len(gestures)]
        if kind == "move":
            client.move(dx, dy, seconds=0.55, dash=dash)
        else:
            client.attack(kind=kind, dx=dx, dy=dy, seconds=0.28)
        steps += 1
        remaining = end - time.monotonic()
        if remaining > 0:
            time.sleep(min(0.45, remaining))
    client.stop()
    return {"steps": steps, "durationSec": round(duration_sec, 2)}


def perform_hub_escape_door_nav(
    client: PlayerSeatClient,
    nav_cache_dir: Path | None,
    *,
    start_xy: tuple[float, float] = (3365.0, 6416.0),
    target_id: int = 420947,
    timeout_sec: float = 45.0,
    post_arrive_sec: float = 2.0,
) -> dict[str, Any]:
    """Phase A + B Hub_PreRun native AI nav straight to UseEscapeDoor (420947) with 0 pad cmds."""
    sx, sy = start_xy
    client.nav_point(sx, sy, 80.0, timeout=1.0)
    phase_a_deadline = time.monotonic() + 20.0
    phase_a_dist = float("inf")
    while time.monotonic() < phase_a_deadline:
        view = client.observe(capture=False)
        hero = view.get("hero") or {}
        hx, hy = hero.get("x"), hero.get("y")
        if isinstance(hx, (int, float)) and isinstance(hy, (int, float)):
            phase_a_dist = math.hypot(float(hx) - sx, float(hy) - sy)
            if phase_a_dist <= 120.0:
                break
        time.sleep(0.08)
    client.nav_stop(timeout=0.5)
    if phase_a_dist > 120.0:
        raise ShowcaseError(f"Phase A failed to reach start ({sx}, {sy}); dist={phase_a_dist:.1f}")

    ms = MotorState()
    hub_cfg = HubAutonomyConfig()
    plan = {
        "hubIntent": {
            "mode": "goto_target",
            "updatedAt": time.time(),
            "targetId": target_id,
            "targetName": "前往冥界",
            "room": "Hub_PreRun",
        }
    }
    active_nav_goal: tuple[float, float, float, bool] | None = None
    last_nav_at = -10.0
    nav_cmds = 0
    pad_cmds = 0
    arrived = False
    t0 = time.monotonic()
    deadline = t0 + timeout_sec

    while time.monotonic() < deadline:
        now_m = time.monotonic()
        v = client.observe(capture=False)
        hero = v.get("hero") or {}
        step = compute_motor_step(
            v,
            plan,
            {},
            ms,
            now_m,
            navigate_hub=False,
            nav_cache_dir=nav_cache_dir,
            hub_config=hub_cfg,
        )
        stype = step.get("type")
        if stype == "pad":
            pad_cmds += 1
        elif stype == "nav_point":
            gx = float(step["x"])
            gy = float(step["y"])
            greach = float(step.get("reach", 115.0))
            cont_goal = bool(step.get("continueToGoal"))
            cell_sz = max(16.0, float(ms.avoider.CELL_SIZE))
            hx_n, hy_n = hero.get("x"), hero.get("y")
            settled_at_goal = (
                (not cont_goal)
                and active_nav_goal is not None
                and math.hypot(gx - active_nav_goal[0], gy - active_nav_goal[1]) < cell_sz * 0.9
                and isinstance(hx_n, (int, float))
                and isinstance(hy_n, (int, float))
                and math.hypot(gx - float(hx_n), gy - float(hy_n)) <= greach + cell_sz * 0.6
            )
            need_issue = (
                active_nav_goal is None
                or bool(active_nav_goal[3]) != cont_goal
                or math.hypot(gx - active_nav_goal[0], gy - active_nav_goal[1]) >= cell_sz * 0.9
                or ((hero.get("navMoving") is False) and (now_m - last_nav_at) >= 0.20 and not settled_at_goal)
            )
            if need_issue:
                rpc = client.nav_point(gx, gy, greach, timeout=0.65, continue_to_goal=cont_goal)
                if isinstance(rpc, dict) and rpc.get("ok"):
                    active_nav_goal = (gx, gy, greach, cont_goal)
                    last_nav_at = now_m
                    nav_cmds += 1
        elif stype == "stop" and step.get("reason") == "hub_intent_arrived":
            arrived = True
            break
        time.sleep(0.05)

    try:
        client.nav_stop(timeout=0.5)
    except Exception:
        pass
    if not arrived:
        raise ShowcaseError(f"Phase B failed to arrive at UseEscapeDoor ({target_id}) within {timeout_sec}s")
    if pad_cmds != 0:
        raise ShowcaseError(f"Expected pad_cmds == 0 during native AI nav, got {pad_cmds}")
    if post_arrive_sec > 0:
        time.sleep(post_arrive_sec)

    return {
        "arrived": arrived,
        "phaseADistPx": round(phase_a_dist, 1),
        "navCmds": nav_cmds,
        "padCmds": pad_cmds,
        "elapsedSec": round(time.monotonic() - t0, 2),
    }


# ---------------------------------------------------------------------------
# End-to-End Orchestrator
# ---------------------------------------------------------------------------


def _assert_valid_probe(probe: dict[str, Any], label: str) -> None:
    if not probe.get("exists"):
        raise ShowcaseError(f"{label} video does not exist: {probe}")
    if (probe.get("bytes") or 0) <= 0:
        raise ShowcaseError(f"{label} video is empty: {probe}")
    if (probe.get("duration") or 0) <= 0:
        raise ShowcaseError(f"{label} video has non-positive duration: {probe}")


def _assert_dry_run_boot_map(plan_json: dict[str, Any], expected_map: str, *, forbid_map: str | None = None) -> None:
    procs = plan_json.get("processes") or []
    roles_seen = {p.get("role"): p for p in procs if isinstance(p, dict)}
    for role in ("authority", "client", "ai_client"):
        spec = roles_seen.get(role)
        if not spec:
            raise ShowcaseError(f"Dry-run plan missing process role {role!r}")
        args = spec.get("args") or []
        expected_flag = f"/DirectLoad={expected_map}"
        if expected_flag not in args:
            raise ShowcaseError(f"Dry-run role {role} missing {expected_flag}: args={args}")
        if forbid_map:
            forbid_flag = f"/DirectLoad={forbid_map}"
            if any(forbid_flag in str(a) for a in args):
                raise ShowcaseError(f"Dry-run role {role} unexpectedly contains {forbid_flag}: args={args}")


def run_showcase(args: argparse.Namespace) -> dict[str, Any]:
    repo_dir = Path(args.repo_dir).resolve()
    h2t_bin = Path(args.h2t_bin).resolve()
    out_dir = Path(args.out_dir).resolve()
    segments_dir = out_dir / "segments"
    obs_py = repo_dir / "tools" / "media" / "obs.py"

    if not h2t_bin.is_file():
        raise ShowcaseError(f"h2t binary not found: {h2t_bin}")
    if not args.no_record and not obs_py.is_file():
        raise ShowcaseError(f"OBS tool not found: {obs_py}")

    saved_games = real_saved_games_dir()
    assert_not_saved_games(out_dir, saved_games)
    out_dir.mkdir(parents=True, exist_ok=True)
    segments_dir.mkdir(parents=True, exist_ok=True)

    agent_tmp = os.environ.get("AGENT_SERVER_TMP", "").strip()
    if agent_tmp:
        Path(agent_tmp).mkdir(parents=True, exist_ok=True)
    temp_root = Path(tempfile.mkdtemp(prefix="h2t-showcase-", dir=agent_tmp or None))
    cfg_dir = temp_root / "cfg"
    work_dir = temp_root / "work"
    obs_dir = temp_root / "obs"
    exports_dir = temp_root / "exports"
    launch_logs_dir = temp_root / "launch-logs"
    seat_state_dir = temp_root / "seat-state"
    for d in (cfg_dir, work_dir, obs_dir, exports_dir, launch_logs_dir, seat_state_dir):
        assert_not_saved_games(d, saved_games)
        d.mkdir(parents=True, exist_ok=True)

    mod_stage = resolve_mod_stage_dir(repo_dir, h2t_bin, args.mod_stage_dir)
    staged_plugin = stage_isolated_mod_cache(cfg_dir, repo_dir, mod_stage)

    d040_before = compute_dir_manifest(saved_games)
    tracked_pids: list[int] = []
    active_obs_state: Path | None = None
    segment_paths: list[Path] = []

    report: dict[str, Any] = {
        "ok": False,
        "startedAt": datetime.now(timezone.utc).isoformat(timespec="seconds"),
        "layout": args.layout,
        "port": args.port,
        "webPort": args.web_port,
        "noRecord": bool(args.no_record),
        "noStitch": bool(args.no_stitch),
        "stagedPluginDir": str(staged_plugin),
        "chapters": {},
    }

    def _base_host_args(save_id: str, *, dry_run: bool) -> list[str]:
        cmd = [
            "room",
            "host",
            "--mode",
            "lan",
            "--with-client",
            "--with-ai",
            "--save-id",
            save_id,
            "--work-dir",
            str(work_dir),
            "--port",
            str(args.port),
            "--web-port",
            str(args.web_port),
        ]
        if args.ship_dir is not None:
            cmd.extend(["--ship-dir", str(args.ship_dir)])
        cmd.append("--dry-run" if dry_run else "--launch")
        cmd.append("--json")
        return cmd

    def _launch_and_track(save_id: str, tag: str) -> tuple[dict[str, Any], dict[str, Any], list[int]]:
        launch_json = run_h2t_launch(
            h2t_bin, cfg_dir, repo_dir, _base_host_args(save_id, dry_run=False), launch_logs_dir, tag
        )
        pids = extract_session_pids(launch_json)
        killed_runner = kill_isolated_agent_runner(launch_json, work_dir)
        session_pids = [
            p for p in pids["allPids"] if p != (killed_runner or -1)
        ]
        tracked_pids.extend(session_pids)
        return launch_json, pids, session_pids

    def _stop_session(session_pids: list[int]) -> None:
        stop_tracked_pids(session_pids)
        for p in session_pids:
            while p in tracked_pids:
                tracked_pids.remove(p)

    try:
        clear_rom_logs(work_dir)

        # ---- Chapter 1: Brand-New Save -> Vanilla Night 1 (F_Opening01) ----
        created = run_h2t_cli(h2t_bin, cfg_dir, repo_dir, ["save", "create", "Co-op Save Showcase", "--json"])
        save_id = str(created["id"])
        report["saveId"] = save_id

        show_1 = run_h2t_cli(h2t_bin, cfg_dir, repo_dir, ["save", "show", save_id, "--json"])
        if show_1.get("hasH2tSave") is not False or show_1.get("bootMap") != "F_Opening01":
            raise ShowcaseError(f"Ch1 save show mismatch: {show_1}")

        plan_1 = run_h2t_cli(h2t_bin, cfg_dir, repo_dir, _base_host_args(save_id, dry_run=True))
        _assert_dry_run_boot_map(plan_1, "F_Opening01")

        _, pids_1, s1_pids = _launch_and_track(save_id, "ch1")
        try:
            st_1_ready = wait_for_save_status(
                h2t_bin,
                cfg_dir,
                repo_dir,
                args.web_port,
                s1_pids,
                lambda st: st.get("roomName") == "F_Opening01" and int(st.get("onlineCount") or 0) >= 2,
                desc="Ch1 F_Opening01 + 2 online",
            )
            ai_bridge = work_dir / "instances" / "ai-guest" / "AgentBridge"
            ai_client_1 = PlayerSeatClient(
                seat=1,
                profile_dir=ai_bridge,
                state_dir=seat_state_dir,
                window_pid=pids_1["ai_client"] or None,
            )
            if ai_client_1.wait_for_observe(timeout_sec=45.0, require_seat=True) is None:
                raise ShowcaseError("Ch1 ai-guest player-observe.json did not become ready")

            seg1_probe = None
            if not args.no_record:
                s1_state = obs_dir / "s1.json"
                active_obs_state = s1_state
                run_obs_cmd(obs_py, build_obs_start_args(s1_state, "save_ch1_night1", args.layout, segments_dir, pids_1))

            choreo_1 = perform_night1_choreography(ai_client_1, args.segment_sec)
            st_1 = run_h2t_cli(
                h2t_bin, cfg_dir, repo_dir, ["save", "status", "--web-port", str(args.web_port), "--json"]
            )
            digests_1 = run_h2t_cli(
                h2t_bin, cfg_dir, repo_dir, ["save", "digests", "--web-port", str(args.web_port), "--json"]
            )
            now_1 = run_h2t_cli(
                h2t_bin, cfg_dir, repo_dir, ["save", "now", "--web-port", str(args.web_port), "--json"]
            )
            ch1_world = now_1.get("world") or digests_1.get("world")
            if not now_1.get("ok") or not ch1_world:
                raise ShowcaseError(f"Ch1 save now failed: {now_1}")

            if not args.no_record:
                stop_1 = run_obs_cmd(obs_py, ["stop", "--state", str(obs_dir / "s1.json")])
                active_obs_state = None
                seg1_file = Path(stop_1["file"])
                seg1_probe = run_obs_cmd(obs_py, ["probe", str(seg1_file)])
                _assert_valid_probe(seg1_probe, "Segment 1")
                segment_paths.append(seg1_file)
        finally:
            _stop_session(s1_pids)

        auth_scan_1 = scan_rom_logs(work_dir / "instances" / "authority" / "Ship" / "ReturnOfModding")
        if auth_scan_1["mapMentions"]["Hub_PreRun"] or auth_scan_1["errors"]:
            raise ShowcaseError(f"Ch1 authority log check failed: {auth_scan_1}")
        clear_rom_logs(work_dir)

        report["chapters"]["chapter1"] = {
            "show": show_1,
            "readyStatus": st_1_ready,
            "status": st_1,
            "digests": digests_1,
            "saveNow": now_1,
            "worldDigest": ch1_world,
            "choreography": choreo_1,
            "authorityLogScan": auth_scan_1,
            "obsProbe": seg1_probe,
        }

        # ---- Chapter 2: Resume Saved Night 1 + CLI Archive Ops + Save Hub_PreRun ----
        show_2 = run_h2t_cli(h2t_bin, cfg_dir, repo_dir, ["save", "show", save_id, "--json"])
        if show_2.get("hasH2tSave") is not True or show_2.get("bootMap") != "F_Opening01":
            raise ShowcaseError(f"Ch2 save show mismatch: {show_2}")

        _, pids_2, s2_pids = _launch_and_track(save_id, "ch2")
        try:
            wait_for_save_status(
                h2t_bin,
                cfg_dir,
                repo_dir,
                args.web_port,
                s2_pids,
                lambda st: st.get("roomName") == "F_Opening01" and int(st.get("onlineCount") or 0) >= 2,
                desc="Ch2 resumed F_Opening01 + 2 online",
            )
            ai_client_2 = PlayerSeatClient(
                seat=1,
                profile_dir=work_dir / "instances" / "ai-guest" / "AgentBridge",
                state_dir=seat_state_dir,
                window_pid=pids_2["ai_client"] or None,
            )
            if ai_client_2.wait_for_observe(timeout_sec=45.0, require_seat=True) is None:
                raise ShowcaseError("Ch2 ai-guest player-observe.json did not become ready")

            seg2_probe = None
            if not args.no_record:
                s2_state = obs_dir / "s2.json"
                active_obs_state = s2_state
                run_obs_cmd(
                    obs_py, build_obs_start_args(s2_state, "save_ch2_resume_night1", args.layout, segments_dir, pids_2)
                )

            st_2 = run_h2t_cli(
                h2t_bin, cfg_dir, repo_dir, ["save", "status", "--web-port", str(args.web_port), "--json"]
            )
            restore_2 = st_2.get("restore") or {}
            if (
                restore_2.get("result") != "restored"
                or restore_2.get("map") != "F_Opening01"
                or restore_2.get("world") != ch1_world
            ):
                raise ShowcaseError(
                    f"Ch2 restore verification failed: expected world={ch1_world}, got restore={restore_2}"
                )

            choreo_2 = perform_night1_choreography(ai_client_2, args.segment_sec * 0.7)
            now_2_hub = run_h2t_cli(
                h2t_bin,
                cfg_dir,
                repo_dir,
                ["save", "now", "--map", "Hub_PreRun", "--web-port", str(args.web_port), "--json"],
            )
            if not now_2_hub.get("ok") or now_2_hub.get("map") != "Hub_PreRun":
                raise ShowcaseError(f"Ch2 save now --map Hub_PreRun failed: {now_2_hub}")

            export_zip = exports_dir / "showcase-backup.zip"
            exported = run_h2t_cli(
                h2t_bin, cfg_dir, repo_dir, ["save", "export", save_id, str(export_zip), "--json"]
            )
            cloned = run_h2t_cli(
                h2t_bin, cfg_dir, repo_dir, ["save", "clone", save_id, "Cloned Showcase", "--json"]
            )
            clone_id = str(cloned["id"])
            renamed = run_h2t_cli(
                h2t_bin, cfg_dir, repo_dir, ["save", "rename", clone_id, "Renamed Showcase", "--json"]
            )
            imported = run_h2t_cli(
                h2t_bin,
                cfg_dir,
                repo_dir,
                ["save", "import", str(export_zip), "--name", "Imported Backup", "--json"],
            )
            import_id = str(imported["id"])
            listed = run_h2t_cli(h2t_bin, cfg_dir, repo_dir, ["save", "list", "--json"])
            listed_ids = {s.get("id") for s in listed if isinstance(s, dict)}
            if not {save_id, clone_id, import_id}.issubset(listed_ids):
                raise ShowcaseError(f"Ch2 save list missing expected IDs: {listed_ids}")
            del_clone = run_h2t_cli(h2t_bin, cfg_dir, repo_dir, ["save", "delete", clone_id, "--json"])
            del_import = run_h2t_cli(h2t_bin, cfg_dir, repo_dir, ["save", "delete", import_id, "--json"])
            listed_after = run_h2t_cli(h2t_bin, cfg_dir, repo_dir, ["save", "list", "--json"])
            after_ids = {s.get("id") for s in listed_after if isinstance(s, dict)}
            if save_id not in after_ids or clone_id in after_ids or import_id in after_ids:
                raise ShowcaseError(f"Ch2 post-delete save list mismatch: {after_ids}")

            if not args.no_record:
                stop_2 = run_obs_cmd(obs_py, ["stop", "--state", str(obs_dir / "s2.json")])
                active_obs_state = None
                seg2_file = Path(stop_2["file"])
                seg2_probe = run_obs_cmd(obs_py, ["probe", str(seg2_file)])
                _assert_valid_probe(seg2_probe, "Segment 2")
                segment_paths.append(seg2_file)
        finally:
            _stop_session(s2_pids)

        clear_rom_logs(work_dir)
        report["chapters"]["chapter2"] = {
            "show": show_2,
            "status": st_2,
            "choreography": choreo_2,
            "saveNowHub": now_2_hub,
            "archiveOps": {
                "export": exported,
                "clone": cloned,
                "rename": renamed,
                "import": imported,
                "deleteClone": del_clone,
                "deleteImport": del_import,
            },
            "obsProbe": seg2_probe,
        }

        # ---- Chapter 3: Zero-Flash Direct Cold-Boot into Hub_PreRun + Native AI Nav ----
        show_3 = run_h2t_cli(h2t_bin, cfg_dir, repo_dir, ["save", "show", save_id, "--json"])
        if show_3.get("bootMap") != "Hub_PreRun":
            raise ShowcaseError(f"Ch3 save show bootMap mismatch: {show_3}")

        plan_3 = run_h2t_cli(h2t_bin, cfg_dir, repo_dir, _base_host_args(save_id, dry_run=True))
        _assert_dry_run_boot_map(plan_3, "Hub_PreRun", forbid_map="F_Opening01")

        _, pids_3, s3_pids = _launch_and_track(save_id, "ch3")
        try:
            st_3 = wait_for_save_status(
                h2t_bin,
                cfg_dir,
                repo_dir,
                args.web_port,
                s3_pids,
                lambda st: st.get("roomName") == "Hub_PreRun" and int(st.get("onlineCount") or 0) >= 2,
                desc="Ch3 Hub_PreRun + 2 online",
            )
            restore_3 = st_3.get("restore") or {}
            if (
                restore_3.get("result") != "restored"
                or restore_3.get("map") != "Hub_PreRun"
                or str(st_3.get("roomId") or "") != "1"
            ):
                raise ShowcaseError(f"Ch3 restore/roomId mismatch: {st_3}")

            ai_bridge_3 = work_dir / "instances" / "ai-guest" / "AgentBridge"
            ai_client_3 = PlayerSeatClient(
                seat=1,
                profile_dir=ai_bridge_3,
                state_dir=seat_state_dir,
                window_pid=pids_3["ai_client"] or None,
            )
            if ai_client_3.wait_for_observe(timeout_sec=45.0, require_seat=True) is None:
                raise ShowcaseError("Ch3 ai-guest player-observe.json did not become ready")

            seg3_probe = None
            if not args.no_record:
                s3_state = obs_dir / "s3.json"
                active_obs_state = s3_state
                run_obs_cmd(
                    obs_py, build_obs_start_args(s3_state, "save_ch3_hub_direct_boot", args.layout, segments_dir, pids_3)
                )

            nav_3 = perform_hub_escape_door_nav(ai_client_3, ai_bridge_3)

            if not args.no_record:
                stop_3 = run_obs_cmd(obs_py, ["stop", "--state", str(obs_dir / "s3.json")])
                active_obs_state = None
                seg3_file = Path(stop_3["file"])
                seg3_probe = run_obs_cmd(obs_py, ["probe", str(seg3_file)])
                _assert_valid_probe(seg3_probe, "Segment 3")
                segment_paths.append(seg3_file)
        finally:
            _stop_session(s3_pids)

        all_scans_3 = scan_all_instance_logs(work_dir)
        for role, scan in all_scans_3.items():
            if scan["mapMentions"]["F_Opening01"] or scan["errors"]:
                raise ShowcaseError(f"Ch3 log check failed for {role}: {scan}")

        report["chapters"]["chapter3"] = {
            "show": show_3,
            "status": st_3,
            "nativeAiNav": nav_3,
            "allInstanceLogScans": all_scans_3,
            "obsProbe": seg3_probe,
        }

        if not args.no_record and not args.no_stitch:
            final_mp4 = out_dir / "save-showcase.mp4"
            stitch_res = stitch_showcase_video(segment_paths, final_mp4, temp_root, args.layout, obs_py)
            _assert_valid_probe(stitch_res["probe"], "Stitched showcase")
            report["stitch"] = stitch_res

        d040_after = compute_dir_manifest(saved_games)
        d040_diff = compare_dir_manifests(d040_before, d040_after)
        report["d040Isolation"] = d040_diff
        if not d040_diff["equal"]:
            raise ShowcaseError(f"D040 Saved Games isolation violation: {d040_diff}")

        report["ok"] = True
        report["finishedAt"] = datetime.now(timezone.utc).isoformat(timespec="seconds")
        if args.keep_workdir:
            report["keptWorkdir"] = str(temp_root)
        (out_dir / "report.json").write_text(json.dumps(report, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
        return report

    except Exception as exc:
        report["error"] = f"{type(exc).__name__}: {exc}"
        report["finishedAt"] = datetime.now(timezone.utc).isoformat(timespec="seconds")
        if args.keep_workdir:
            report["keptWorkdir"] = str(temp_root)
        try:
            d040_after = compute_dir_manifest(saved_games)
            report["d040Isolation"] = compare_dir_manifests(d040_before, d040_after)
        except Exception:
            pass
        (out_dir / "report.json").write_text(json.dumps(report, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
        raise
    finally:
        if active_obs_state is not None:
            try:
                run_obs_cmd(obs_py, ["stop", "--state", str(active_obs_state)])
            except Exception:
                pass
        stop_tracked_pids(tracked_pids)
        if not args.keep_workdir:
            shutil.rmtree(temp_root, ignore_errors=True)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv)
    report = run_showcase(args)
    print(json.dumps({"ok": report["ok"], "outDir": str(args.out_dir), "saveId": report.get("saveId")}, ensure_ascii=False))
    return 0 if report.get("ok") else 1


if __name__ == "__main__":
    raise SystemExit(main())
