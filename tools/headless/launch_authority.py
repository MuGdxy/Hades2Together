#!/usr/bin/env python3
"""D111 / M5.1 + M5.2: Isolated headless/minimal authority launcher (pure Python).

Features:
  1. Assembles all verified low-overhead engine CLI flags from docs/research/headless-authority.md.
  2. Injects isolated H2T_SAVED_GAMES_DIR, USERPROFILE, H2T_INSTANCE_ID, and H2T_HEADLESS=1
     so retail Saved Games\\Hades II is never touched.
  3. Probes built-in authority HTTP /api/status and collects startup latency, RAM, and log facts.
  4. Supports --with-client local host mode: starts hidden low-VRAM headless authority, waits
     for /api/status readiness, then launches a normal foreground client (H2T_HEADLESS=0).
"""

from __future__ import annotations

import argparse
import ctypes
import datetime as dt
import hashlib
import json
import os
import re
import subprocess
import tempfile
import time
import urllib.error
import urllib.request
from pathlib import Path
from typing import Any

_LEGACY_FLAGS = {
    "-shipdir": "--ship-dir",
    "-clientshipdir": "--client-ship-dir",
    "-workdir": "--work-dir",
    "-instanceid": "--instance-id",
    "-profilepreset": "--profile-preset",
    "-playerport": "--player-port",
    "-webbind": "--web-bind",
    "-webport": "--web-port",
    "-targetfps": "--target-fps",
    "-maxworkerthreads": "--max-worker-threads",
    "-directloadmap": "--direct-load-map",
    "-renderresolution": "--render-resolution",
    "-recordassets": "--record-assets",
    "-withclient": "--with-client",
    "-waitforclientexit": "--wait-for-client-exit",
    "-readytimeoutseconds": "--ready-timeout-seconds",
    "-settleseconds": "--settle-seconds",
    "-samplecount": "--sample-count",
    "-sampleintervalseconds": "--sample-interval-seconds",
    "-closeretailmutex": "--close-retail-mutex",
    "-stopaftersample": "--stop-after-sample",
    "-outjson": "--out-json",
    "-dryrun": "--dry-run",
}


def _normalize_argv(argv: list[str]) -> list[str]:
    out: list[str] = []
    for arg in argv:
        mapped = _LEGACY_FLAGS.get(arg.lower())
        out.append(mapped if mapped is not None else arg)
    return out


def get_real_saved_games_dir() -> Path:
    user_profile = os.environ.get("USERPROFILE") or str(Path.home())
    return Path(user_profile) / "Saved Games" / "Hades II"


def _sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as fh:
        for chunk in iter(lambda: fh.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest().upper()


def get_saved_games_snapshot(directory: Path) -> dict[str, Any]:
    rows: dict[str, str] = {}
    if directory.is_dir():
        for item in sorted(directory.rglob("*")):
            if item.is_file():
                rel = item.relative_to(directory).as_posix()
                rows[rel] = _sha256_file(item)
    return {
        "directory": str(directory),
        "fileCount": len(rows),
        "hashes": rows,
    }


def compare_saved_games_snapshots(before: dict[str, Any], after: dict[str, Any]) -> dict[str, Any]:
    if before["fileCount"] != after["fileCount"]:
        return {
            "equal": False,
            "beforeCount": before["fileCount"],
            "afterCount": after["fileCount"],
            "reason": "fileCount changed",
        }
    for key, val in before["hashes"].items():
        if key not in after["hashes"] or after["hashes"][key] != val:
            return {
                "equal": False,
                "beforeCount": before["fileCount"],
                "afterCount": after["fileCount"],
                "changedFile": key,
            }
    return {
        "equal": True,
        "beforeCount": before["fileCount"],
        "afterCount": after["fileCount"],
    }


def _bstr(val: bool) -> str:
    return "true" if val else "false"


def build_authority_cli_args(args: argparse.Namespace) -> list[str]:
    if args.profile_preset == "baseline":
        cli = [
            "/windowed",
            "/NoBorder=true",
            "/RequireFocusToUpdate=false",
            "/AllowSaveLoad=false",
            "/EnableCloudSaves=false",
            "/UseAnalytics=false",
            "/CheckForCrashReports=false",
            "/AssetErrorAsserts=false",
            "/ShowSaveErrors=false",
            "/ShowLogFileError=false",
            "/alternateloglocation=true",
        ]
    else:
        cli = [
            "/windowed",
            "/NoBorder=true",
            "/VSync=false",
            f"/FpsLimit={args.target_fps}",
            "/RequireFocusToUpdate=false",
            f"/DisableAudio={_bstr(args.disable_audio)}",
            f"/DisableBinks={_bstr(args.disable_binks)}",
            f"/UseLowResAssets={_bstr(args.use_low_res_assets)}",
            "/AutoDetectLowResAssets=false",
            "/MSAA=false",
            "/DrawBloom=false",
            "/DrawBlur=false",
            "/DrawLights=false",
            "/DrawGround=false",
            "/DrawColorGrading=false",
            "/DrawHealthFX=false",
            "/LightAndShadowEffect=false",
            "/EnableVfx=false",
            "/ShowUIAnimations=false",
            "/VfxFrameCap=0",
            "/PermanentVfxCap=0",
            "/SecondaryEffectsFrameCap=0",
            "/SfxFrameCap=0",
            "/Max3DShadows=0",
            "/AllowSaveLoad=false",
            "/EnableCloudSaves=false",
            "/UseAnalytics=false",
            "/CheckForCrashReports=false",
            "/AssetErrorAsserts=false",
            "/ShowSaveErrors=false",
            "/ShowLogFileError=false",
            f"/MaxWorkerThreads={args.max_worker_threads}",
            "/skipzpass",
            "/alternateloglocation=true",
        ]

    if args.direct_load_map:
        cli.append(f"/DirectLoad={args.direct_load_map}")
        cli.append("/DirectLoadShell=false")

    if args.render_resolution:
        match = re.fullmatch(r"(\d+)x(\d+)", args.render_resolution)
        if match:
            rw, rh = match.group(1), match.group(2)
            cli.extend([f"/X={rw}", f"/Y={rh}", f"/WindowX={rw}", f"/WindowY={rh}"])

    if args.record_assets:
        cli.append("/recordassets")

    return cli


def build_client_cli_args() -> list[str]:
    return [
        "/windowed",
        "/RequireFocusToUpdate=false",
        "/alternateloglocation=true",
    ]


def resolve_effective_work_dir(requested: str, instance_id: str) -> str:
    if requested:
        return os.path.abspath(requested)
    base = os.environ.get("AGENT_SERVER_TMP") or tempfile.gettempdir()
    return os.path.join(base, f"h2t-headless-{instance_id}")


def probe_auth_web_status(url: str) -> dict[str, Any]:
    req = urllib.request.Request(url, method="GET")
    try:
        with urllib.request.urlopen(req, timeout=2.0) as resp:
            status_code = int(getattr(resp, "status", 200))
            if status_code == 200:
                raw = resp.read().decode("utf-8", errors="replace")
                parsed = None
                try:
                    parsed = json.loads(raw)
                except ValueError:
                    pass
                return {"ok": True, "statusCode": 200, "data": parsed}
            return {"ok": False, "statusCode": status_code}
    except (urllib.error.URLError, OSError, TimeoutError) as exc:
        return {"ok": False, "error": str(exc)}


def get_process_footprint(pid: int) -> dict[str, Any]:
    ws_mb = 0.0
    commit_mb = 0.0
    if os.name == "nt":
        class _ProcessMemoryCountersEx(ctypes.Structure):
            _fields_ = [
                ("cb", ctypes.c_uint32),
                ("PageFaultCount", ctypes.c_uint32),
                ("PeakWorkingSetSize", ctypes.c_size_t),
                ("WorkingSetSize", ctypes.c_size_t),
                ("QuotaPeakPagedPoolUsage", ctypes.c_size_t),
                ("QuotaPagedPoolUsage", ctypes.c_size_t),
                ("QuotaPeakNonPagedPoolUsage", ctypes.c_size_t),
                ("QuotaNonPagedPoolUsage", ctypes.c_size_t),
                ("PagefileUsage", ctypes.c_size_t),
                ("PeakPagefileUsage", ctypes.c_size_t),
                ("PrivateUsage", ctypes.c_size_t),
            ]

        PROCESS_QUERY_LIMITED_INFORMATION = 0x1000
        PROCESS_VM_READ = 0x0010
        k32 = ctypes.windll.kernel32
        psapi = ctypes.windll.psapi
        handle = k32.OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION | PROCESS_VM_READ, False, pid)
        if handle:
            try:
                pmc = _ProcessMemoryCountersEx()
                pmc.cb = ctypes.sizeof(pmc)
                if psapi.GetProcessMemoryInfo(handle, ctypes.byref(pmc), pmc.cb):
                    ws_mb = pmc.WorkingSetSize / (1024.0 * 1024.0)
                    commit_mb = pmc.PrivateUsage / (1024.0 * 1024.0)
            finally:
                k32.CloseHandle(handle)
    return {
        "gpuDedicatedMB": 0.0,
        "workingSetMB": round(ws_mb, 1),
        "privateCommitMB": round(commit_mb, 1),
        "cpuPercent": 0.0,
    }


def _start_process(
    exe_path: str,
    working_dir: str,
    arg_list: list[str],
    env_map: dict[str, str],
    window_style: str,
) -> subprocess.Popen[bytes]:
    env = os.environ.copy()
    env.update({k: str(v) for k, v in env_map.items()})
    kwargs: dict[str, Any] = {
        "cwd": working_dir,
        "env": env,
    }
    if os.name == "nt" and window_style == "Hidden":
        si = subprocess.STARTUPINFO()
        si.dwFlags |= subprocess.STARTF_USESHOWWINDOW
        si.wShowWindow = 0  # SW_HIDE
        kwargs["startupinfo"] = si
    return subprocess.Popen([exe_path, *arg_list], **kwargs)


def _write_out_json(out_json: str, payload: dict[str, Any]) -> str:
    text = json.dumps(payload, indent=2, ensure_ascii=False)
    if out_json:
        out_path = Path(out_json)
        out_path.parent.mkdir(parents=True, exist_ok=True)
        out_path.write_text(text + "\n", encoding="utf-8")
    return text


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description="Isolated headless/minimal Hades2Together authority launcher."
    )
    parser.add_argument(
        "--ship-dir",
        default=r"C:\Program Files (x86)\Steam\steamapps\common\Hades II\Ship",
    )
    parser.add_argument("--client-ship-dir", default="")
    parser.add_argument("--work-dir", default="")
    parser.add_argument("--instance-id", default="")
    parser.add_argument("--profile-preset", choices=("headless", "baseline"), default="headless")
    parser.add_argument("--player-port", type=int, default=27780)
    parser.add_argument("--web-bind", default="127.0.0.1")
    parser.add_argument("--web-port", type=int, default=27781)
    parser.add_argument("--target-fps", type=int, default=60)
    parser.add_argument("--max-worker-threads", type=int, default=2)
    parser.add_argument("--disable-audio", action=argparse.BooleanOptionalAction, default=True)
    parser.add_argument("--disable-binks", action=argparse.BooleanOptionalAction, default=True)
    parser.add_argument("--use-low-res-assets", action=argparse.BooleanOptionalAction, default=True)
    parser.add_argument("--allow-warp", action=argparse.BooleanOptionalAction, default=True)
    parser.add_argument("--no-minimize-pause", dest="no_minimize_pause", action="store_true", default=True)
    parser.add_argument("--minimize-pause", dest="no_minimize_pause", action="store_false")
    parser.add_argument("--app-update-pump", action=argparse.BooleanOptionalAction, default=True)
    parser.add_argument("--null-render", action=argparse.BooleanOptionalAction, default=True)
    parser.add_argument("--null-texture", action=argparse.BooleanOptionalAction, default=True)
    parser.add_argument("--hide-authority-window", action=argparse.BooleanOptionalAction, default=True)
    parser.add_argument("--direct-load-map", default="")
    parser.add_argument("--render-resolution", default="")
    parser.add_argument("--record-assets", action="store_true")
    parser.add_argument("--with-client", action="store_true")
    parser.add_argument("--wait-for-client-exit", action="store_true")
    parser.add_argument("--ready-timeout-seconds", type=int, default=90)
    parser.add_argument("--settle-seconds", type=int, default=8)
    parser.add_argument("--sample-count", type=int, default=5)
    parser.add_argument("--sample-interval-seconds", type=int, default=2)
    parser.add_argument("--close-retail-mutex", action="store_true")
    parser.add_argument("--stop-after-sample", action="store_true")
    parser.add_argument("--out-json", default="")
    parser.add_argument("--dry-run", action="store_true")
    return parser


def main(argv: list[str] | None = None) -> int:
    import sys

    raw_argv = list(sys.argv[1:] if argv is None else argv)
    args = build_parser().parse_args(_normalize_argv(raw_argv))

    effective_id = args.instance_id or ("auth-" + dt.datetime.now(dt.timezone.utc).strftime("%Y%m%d-%H%M%S"))
    if not re.fullmatch(r"[A-Za-z0-9._-]{1,64}", effective_id):
        raise ValueError(f"Invalid --instance-id '{effective_id}': expected 1..64 ASCII [A-Za-z0-9._-].")

    work_root = resolve_effective_work_dir(args.work_dir, effective_id)
    auth_saved_games = os.path.join(work_root, "authority", "SavedGames")
    auth_profile = os.path.join(work_root, "authority", "profile")
    auth_exe = os.path.join(args.ship_dir, "Hades2.exe")
    status_url = f"http://{args.web_bind}:{args.web_port}/api/status"
    connect_target = f"127.0.0.1:{args.player_port}"
    auth_cli_args = build_authority_cli_args(args)
    is_headless = args.profile_preset == "headless"

    auth_env = {
        "SteamAppId": "1145350",
        "USERPROFILE": auth_profile,
        "H2T_SAVED_GAMES_DIR": auth_saved_games,
        "H2T_INSTANCE_ID": effective_id,
        "H2T_HEADLESS": "1" if is_headless else "0",
        "H2T_HEADLESS_ALLOW_WARP": "1" if (is_headless and args.allow_warp) else "0",
        "H2T_HEADLESS_NO_MINIMIZE_PAUSE": "1" if (is_headless and args.no_minimize_pause) else "0",
        "H2T_HEADLESS_APP_UPDATE_PUMP": "1" if (is_headless and args.app_update_pump) else "0",
        "H2T_HEADLESS_NULL_RENDER": "1" if (is_headless and args.null_render) else "0",
        "H2T_HEADLESS_NULL_TEXTURE": "1" if (is_headless and args.null_texture) else "0",
        "H2T_HEADLESS_TARGET_FPS": str(args.target_fps),
        "H2T_SAMPLER_SCRATCH_SHIP": args.ship_dir,
        "rom_enabled": "true",
        "rom_modding_root_folder": args.ship_dir,
    }

    client_plan: dict[str, Any] | None = None
    if args.with_client:
        eff_client_ship = args.client_ship_dir or args.ship_dir
        client_saved_games = os.path.join(work_root, "client", "SavedGames")
        client_profile = os.path.join(work_root, "client", "profile")
        client_plan = {
            "enabled": True,
            "exe": os.path.join(eff_client_ship, "Hades2.exe"),
            "workingDir": eff_client_ship,
            "args": build_client_cli_args(),
            "connectTarget": connect_target,
            "waitAuthorityStatusUrl": status_url,
            "autoStopAuthorityOnExit": bool(args.wait_for_client_exit),
            "windowStyle": "Normal",
            "savedGamesDir": client_saved_games,
            "env": {
                "SteamAppId": "1145350",
                "USERPROFILE": client_profile,
                "H2T_SAVED_GAMES_DIR": client_saved_games,
                "H2T_INSTANCE_ID": f"{effective_id}_client",
                "H2T_HEADLESS": "0",
                "H2T_SERVER_ADDRESS": "127.0.0.1",
                "H2T_PLAYER_PORT": str(args.player_port),
                "H2T_SAMPLER_SCRATCH_SHIP": eff_client_ship,
                "rom_enabled": "true",
                "rom_modding_root_folder": eff_client_ship,
            },
        }

    plan = {
        "mode": "dry-run" if args.dry_run else "live",
        "preset": args.profile_preset,
        "instanceId": effective_id,
        "workDir": work_root,
        "realSavedGames": str(get_real_saved_games_dir()),
        "authority": {
            "exe": auth_exe,
            "workingDir": args.ship_dir,
            "args": auth_cli_args,
            "env": auth_env,
            "statusUrl": status_url,
            "playerEndpoint": connect_target,
            "savedGamesDir": auth_saved_games,
            "windowStyle": "Hidden" if (args.hide_authority_window and is_headless) else "Normal",
        },
        "client": client_plan,
    }

    if args.dry_run:
        print(_write_out_json(args.out_json, plan))
        return 0

    if not Path(auth_exe).is_file():
        raise FileNotFoundError(f"Authority executable not found: {auth_exe}")
    if client_plan is not None and not Path(client_plan["exe"]).is_file():
        raise FileNotFoundError(f"Client executable not found: {client_plan['exe']}")

    real_saved_dir = get_real_saved_games_dir()
    saved_before = get_saved_games_snapshot(real_saved_dir)

    Path(auth_saved_games, "Hades II").mkdir(parents=True, exist_ok=True)
    Path(auth_profile, "Hades2Together").mkdir(parents=True, exist_ok=True)
    if client_plan is not None:
        Path(client_plan["savedGamesDir"], "Hades II").mkdir(parents=True, exist_ok=True)
        Path(client_plan["env"]["USERPROFILE"], "Hades2Together").mkdir(parents=True, exist_ok=True)

    started_at = time.monotonic()
    auth_proc: subprocess.Popen[bytes] | None = None
    client_proc: subprocess.Popen[bytes] | None = None
    result: dict[str, Any] = {
        "preset": args.profile_preset,
        "instanceId": effective_id,
        "statusUrl": status_url,
        "playerEndpoint": connect_target,
        "pid": None,
        "readySeconds": None,
        "authWebReady": False,
        "authWebSummary": None,
        "samples": [],
        "averages": None,
        "logFacts": None,
        "client": None,
        "savedGamesCheck": None,
        "error": None,
    }

    try:
        auth_window_style = (
            "Hidden" if (args.hide_authority_window and is_headless and args.no_minimize_pause) else "Normal"
        )
        auth_proc = _start_process(auth_exe, args.ship_dir, auth_cli_args, auth_env, auth_window_style)
        result["pid"] = auth_proc.pid

        deadline = time.monotonic() + args.ready_timeout_seconds
        while time.monotonic() < deadline and auth_proc.poll() is None:
            probe = probe_auth_web_status(status_url)
            if probe.get("ok"):
                result["authWebReady"] = True
                result["readySeconds"] = round(time.monotonic() - started_at, 2)
                result["authWebSummary"] = probe.get("data")
                break
            time.sleep(0.5)

        if auth_proc.poll() is not None:
            result["error"] = f"Authority exited early with code {auth_proc.returncode}"
        elif not result["authWebReady"]:
            result["error"] = f"Authority /api/status not ready within {args.ready_timeout_seconds}s"

        if client_plan is not None and result["authWebReady"] and auth_proc.poll() is None:
            client_proc = _start_process(
                client_plan["exe"],
                client_plan["workingDir"],
                client_plan["args"],
                client_plan["env"],
                "Normal",
            )
            result["client"] = {
                "launched": True,
                "pid": client_proc.pid,
                "connectTarget": connect_target,
            }

        if auth_proc.poll() is None:
            if args.settle_seconds > 0:
                time.sleep(args.settle_seconds)
            samples: list[dict[str, Any]] = []
            for idx in range(args.sample_count):
                if auth_proc.poll() is not None:
                    break
                fp = get_process_footprint(auth_proc.pid)
                fp["atUtc"] = dt.datetime.now(dt.timezone.utc).isoformat()
                samples.append(fp)
                if idx + 1 < args.sample_count:
                    time.sleep(args.sample_interval_seconds)
            result["samples"] = samples
            if samples:
                n = len(samples)
                result["averages"] = {
                    "gpuDedicatedMB": round(sum(s["gpuDedicatedMB"] for s in samples) / n, 1),
                    "workingSetMB": round(sum(s["workingSetMB"] for s in samples) / n, 1),
                    "privateCommitMB": round(sum(s["privateCommitMB"] for s in samples) / n, 1),
                    "cpuPercent": round(sum(s["cpuPercent"] for s in samples) / n, 2),
                }

        log_path = Path(args.ship_dir) / "Hades II.log"
        if not log_path.is_file():
            alt_log = Path(auth_saved_games) / "Hades II" / "Hades II.log"
            if alt_log.is_file():
                log_path = alt_log
        if log_path.is_file():
            try:
                log_text = log_path.read_text(encoding="utf-8", errors="replace")
                presets = re.findall(r"Set GraphicsQualityPreset: (\S+)", log_text)
                vps = re.findall(r"VIEWPORT: X: \d+\s+Y: \d+ W: (\d+) H: (\d+)", log_text)
                pkgs = re.findall(r"Using 720p packages because [^\r\n]*", log_text)
                loaded_mb = sum(int(x) for x in re.findall(r"Package Loaded: \S+ (\d+)Mb", log_text))
                result["logFacts"] = {
                    "preset": presets[-1] if presets else None,
                    "viewport": f"{vps[-1][0]}x{vps[-1][1]}" if vps else None,
                    "packagesNote": pkgs[-1] if pkgs else None,
                    "loadedPkgMB": loaded_mb,
                    "audioDisabled": bool(re.search(r"DisableAudio|disabling audio", log_text)),
                    "binksDisabled": bool(re.search(r"DisableBinks", log_text)),
                }
            except OSError:
                pass

        if args.with_client and args.wait_for_client_exit and client_proc is not None and client_proc.poll() is None:
            client_proc.wait()
    finally:
        if args.stop_after_sample or (args.with_client and args.wait_for_client_exit):
            if auth_proc is not None and auth_proc.poll() is None:
                try:
                    auth_proc.kill()
                    auth_proc.wait(timeout=10)
                except OSError:
                    pass
        saved_after = get_saved_games_snapshot(real_saved_dir)
        result["savedGamesCheck"] = compare_saved_games_snapshots(saved_before, saved_after)

    print(_write_out_json(args.out_json, result))
    if result["savedGamesCheck"] and not result["savedGamesCheck"]["equal"]:
        raise RuntimeError("CRITICAL: Real Saved Games\\Hades II was modified!")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
