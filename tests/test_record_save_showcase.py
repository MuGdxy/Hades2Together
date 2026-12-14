"""Offline unit tests and synthetic ffmpeg smoke tests for tools/media/record_save_showcase.py."""

from __future__ import annotations

import json
import os
import shutil
import subprocess
import sys
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

import pytest

REPO_ROOT = Path(__file__).resolve().parents[1]
MEDIA_DIR = REPO_ROOT / "tools" / "media"
if str(MEDIA_DIR) not in sys.path:
    sys.path.insert(0, str(MEDIA_DIR))

import record_save_showcase as rss  # noqa: E402


# ---------------------------------------------------------------------------
# 1. Argument Parsing & Defaults
# ---------------------------------------------------------------------------


def test_parse_args_defaults(monkeypatch, tmp_path):
    monkeypatch.setenv("AGENT_SERVER_TMP", str(tmp_path))
    args = rss.parse_args([])
    assert args.layout == "guests"
    assert args.port == 27916
    assert args.web_port == 27917
    assert args.no_record is False
    assert args.no_stitch is False
    assert args.keep_workdir is False
    assert args.segment_sec == pytest.approx(10.0)
    assert args.repo_dir == REPO_ROOT.resolve()
    assert args.h2t_bin == (REPO_ROOT / "launcher" / "target" / "release" / "h2t.exe").resolve()
    assert args.out_dir.parent == tmp_path
    assert args.out_dir.name.startswith("save-showcase-")


@pytest.mark.parametrize("layout", ["guests", "guests-stack", "guest-single", "trio"])
def test_parse_args_supported_layouts_and_flags(tmp_path, layout):
    out_dir = tmp_path / "custom-out"
    h2t_bin = tmp_path / "bin" / "h2t.exe"
    stage_dir = tmp_path / "stage"
    args = rss.parse_args([
        "--out-dir", str(out_dir),
        "--h2t-bin", str(h2t_bin),
        "--mod-stage-dir", str(stage_dir),
        "--layout", layout,
        "--port", "28000",
        "--web-port", "28001",
        "--segment-sec", "4.5",
        "--no-record",
        "--no-stitch",
        "--keep-workdir",
    ])
    assert args.out_dir == out_dir.resolve()
    assert args.h2t_bin == h2t_bin.resolve()
    assert args.mod_stage_dir == stage_dir.resolve()
    assert args.layout == layout
    assert args.port == 28000
    assert args.web_port == 28001
    assert args.segment_sec == pytest.approx(4.5)
    assert args.no_record is True
    assert args.no_stitch is True
    assert args.keep_workdir is True


def test_parse_args_rejects_invalid_layout_and_nonpositive_segment():
    with pytest.raises(SystemExit):
        rss.parse_args(["--layout", "invalid-layout"])
    with pytest.raises(SystemExit):
        rss.parse_args(["--segment-sec", "0"])


# ---------------------------------------------------------------------------
# 2. PID Extraction, Isolated agent_runner Kill & File-Redirected Launch
# ---------------------------------------------------------------------------


def test_extract_session_pids_and_isolated_agent_runner_kill(tmp_path):
    work_dir = tmp_path / "work"
    other_dir = tmp_path / "other_user_work"
    launch_json = {
        "processes": [
            {"role": "authority", "pid": 1001, "logPath": str(work_dir / "logs" / "s1" / "authority.log")},
            {"role": "client", "pid": 1002, "logPath": str(work_dir / "logs" / "s1" / "client.log")},
            {"role": "ai_client", "pid": 1003, "logPath": str(work_dir / "logs" / "s1" / "ai_client.log")},
            {"role": "agent_runner", "pid": 1004, "logPath": str(work_dir / "logs" / "s1" / "agent_runner.log")},
        ]
    }
    pids = rss.extract_session_pids(launch_json)
    assert pids["authority"] == 1001
    assert pids["client"] == 1002
    assert pids["ai_client"] == 1003
    assert pids["agent_runner"] == 1004
    assert pids["allPids"] == [1001, 1002, 1003, 1004]

    killed: list[int] = []
    with patch.object(rss, "kill_pid_tree", side_effect=killed.append):
        assert rss.kill_isolated_agent_runner(launch_json, other_dir) is None
        assert killed == []
        assert rss.kill_isolated_agent_runner(launch_json, work_dir) == 1004
        assert killed == [1004]


def test_run_h2t_launch_redirects_stdio_to_files_not_pipe(tmp_path):
    h2t_bin = tmp_path / "h2t.exe"
    cfg_dir = tmp_path / "cfg"
    repo_dir = tmp_path / "repo"
    log_dir = tmp_path / "logs"
    repo_dir.mkdir()
    captured_kwargs = {}

    def fake_run(cmd, **kwargs):
        captured_kwargs.update(kwargs)
        kwargs["stdout"].write(json.dumps({
            "active": True,
            "processes": [{"role": "authority", "pid": 42}],
        }).encode("utf-8"))
        kwargs["stderr"].write(b"diagnostic line\n")
        return SimpleNamespace(returncode=0)

    with patch.object(rss.subprocess, "run", side_effect=fake_run):
        res = rss.run_h2t_launch(
            h2t_bin, cfg_dir, repo_dir, ["room", "host", "--launch"], log_dir, "ch1"
        )
    assert res["processes"][0]["pid"] == 42
    assert "capture_output" not in captured_kwargs
    assert captured_kwargs["stdout"] is not subprocess.PIPE
    assert captured_kwargs["stderr"] is not subprocess.PIPE
    assert captured_kwargs["stdin"] is subprocess.DEVNULL
    assert (log_dir / "ch1.stdout.log").is_file()
    assert (log_dir / "ch1.stderr.log").is_file()


# ---------------------------------------------------------------------------
# 3. Mod Cache Staging
# ---------------------------------------------------------------------------


def test_stage_isolated_mod_cache_overlays_live_src(tmp_path):
    repo_dir = tmp_path / "repo"
    (repo_dir / "src" / "hack").mkdir(parents=True)
    (repo_dir / "src" / "main.lua").write_text("-- live main\n", encoding="utf-8")
    (repo_dir / "src" / "hack" / "h2t_save.lua").write_text("-- live save\n", encoding="utf-8")

    stage_dir = tmp_path / "stage"
    (stage_dir / "Ship" / "ReturnOfModding" / "plugins" / rss.H2T_PLUGIN_DIR_NAME).mkdir(parents=True)
    (stage_dir / "Ship" / "d3d12.dll").write_bytes(b"DLL")
    (stage_dir / "Ship" / "ReturnOfModding" / "config.cfg").write_text("rom=1\n", encoding="utf-8")
    (stage_dir / "Ship" / "ReturnOfModding" / "LogOutput.log").write_text("stale\n", encoding="utf-8")
    (stage_dir / "Ship" / "ReturnOfModding" / "plugins" / rss.H2T_PLUGIN_DIR_NAME / "stale.lua").write_text(
        "-- stale\n", encoding="utf-8"
    )

    cfg_dir = tmp_path / "cfg"
    plugin_dst = rss.stage_isolated_mod_cache(cfg_dir, repo_dir, stage_dir)

    assert (cfg_dir / "mod-cache" / "Ship" / "d3d12.dll").read_bytes() == b"DLL"
    assert (cfg_dir / "mod-cache" / "Ship" / "ReturnOfModding" / "config.cfg").is_file()
    assert not (cfg_dir / "mod-cache" / "Ship" / "ReturnOfModding" / "LogOutput.log").exists()
    assert (plugin_dst / "main.lua").read_text(encoding="utf-8") == "-- live main\n"
    assert (plugin_dst / "hack" / "h2t_save.lua").read_text(encoding="utf-8") == "-- live save\n"
    assert not (plugin_dst / "stale.lua").exists()


# ---------------------------------------------------------------------------
# 4. ReturnOfModding/LogOutput.log* Scanner
# ---------------------------------------------------------------------------


def test_scan_rom_logs_ignores_script_loads_and_cant_save_load(tmp_path):
    rom_dir = tmp_path / "ReturnOfModding"
    rom_dir.mkdir(parents=True)
    (rom_dir / "LogOutput.log").write_text(
        "\n".join([
            "[INFO] Game loading lua script: Content/Scripts/F_Opening01.lua",
            "[INFO] Game loading lua script: Content/Scripts/Hub_PreRun.lua",
            "[ERROR/Game] Can't save load when /AllowSaveLoad=false",
            "[INFO/H2T] DirectLoad entering Hub_PreRun",
        ]),
        encoding="utf-8",
    )
    (rom_dir / "LogOutput.log.1").write_text(
        "\n".join([
            "[INFO] Game loading lua script: Optional has no value in filename test",
            "[ERROR/Lua] attempt to index a nil value",
            "stack traceback:",
            "[INFO/Lua] Optional has no value",
        ]),
        encoding="utf-8",
    )

    scan = rss.scan_rom_logs(rom_dir)
    assert scan["files"] == ["LogOutput.log", "LogOutput.log.1"]
    assert scan["mapMentions"]["F_Opening01"] == []
    assert len(scan["mapMentions"]["Hub_PreRun"]) == 1
    assert "DirectLoad entering Hub_PreRun" in scan["mapMentions"]["Hub_PreRun"][0]
    assert len(scan["errors"]) == 3
    joined = "\n".join(scan["errors"])
    assert "Can't save load" not in joined
    assert "Game loading lua script:" not in joined
    assert "attempt to index a nil value" in joined
    assert "stack traceback:" in joined
    assert "Optional has no value" in joined


def test_clear_rom_logs_removes_only_logoutput_files(tmp_path):
    work_dir = tmp_path / "work"
    for role in rss.INSTANCE_ROLES:
        rd = work_dir / "instances" / role / "Ship" / "ReturnOfModding"
        rd.mkdir(parents=True)
        (rd / "LogOutput.log").write_text("x", encoding="utf-8")
        (rd / "LogOutput.log.1").write_text("y", encoding="utf-8")
        (rd / "keep.txt").write_text("z", encoding="utf-8")

    removed = rss.clear_rom_logs(work_dir)
    assert removed == 6
    for role in rss.INSTANCE_ROLES:
        rd = work_dir / "instances" / role / "Ship" / "ReturnOfModding"
        assert (rd / "keep.txt").is_file()
        assert list(rd.glob("LogOutput.log*")) == []


# ---------------------------------------------------------------------------
# 5. D040 SHA-256 Hashing & Mismatch Detection
# ---------------------------------------------------------------------------


def test_d040_manifest_equal_and_mismatch_detection(monkeypatch, tmp_path):
    sg = tmp_path / "SavedGames" / "Hades II"
    (sg / "Screenshots").mkdir(parents=True)
    (sg / "Profile1.sav").write_bytes(b"original-save")
    monkeypatch.setenv("H2T_SAVED_GAMES_DIR", str(sg))

    with pytest.raises(rss.ShowcaseError, match="D040 refusal"):
        rss.assert_not_saved_games(sg / "sub")

    before = rss.compute_dir_manifest(sg)
    after_same = rss.compute_dir_manifest(sg)
    diff_same = rss.compare_dir_manifests(before, after_same)
    assert diff_same["equal"] is True
    assert diff_same["filesBefore"] == 1

    (sg / "Profile1.sav").write_bytes(b"mutated-save")
    (sg / "extra.bin").write_bytes(b"new")
    (sg / "NewDir").mkdir()
    diff_bad = rss.compare_dir_manifests(before, rss.compute_dir_manifest(sg))
    assert diff_bad["equal"] is False
    assert diff_bad["changed"] == ["Profile1.sav"]
    assert diff_bad["added"] == ["extra.bin"]
    assert diff_bad["dirsAdded"] == ["NewDir"]


# ---------------------------------------------------------------------------
# 6. FFmpeg Escaping, Command Construction & Synthetic Concat Smoke Test
# ---------------------------------------------------------------------------


def test_ffmpeg_escaping_and_command_construction(tmp_path):
    assert rss.escape_ffmpeg_drawtext_path(r"C:\Windows\Fonts\msyh.ttc") == r"C\:/Windows/Fonts/msyh.ttc"
    assert rss.escape_ffmpeg_drawtext_text("1/3 A:B 'C' 100%") == r"1/3 A\:B \'C\' 100\%"

    card_cmd = rss.build_title_card_cmd(
        "ffmpeg",
        tmp_path / "card1.mp4",
        1920,
        540,
        "1/3 New Save -> Vanilla Night 1 (F_Opening01)",
        "h2t save create + h2t save now",
        duration=2.2,
        font_path=Path("C:/Windows/Fonts/msyh.ttc"),
    )
    assert "color=c=0x0f172a:s=1920x540:r=30:d=2.20" in card_cmd
    vf = card_cmd[card_cmd.index("-vf") + 1]
    assert r"fontfile='C\:/Windows/Fonts/msyh.ttc'" in vf
    assert "libx264" in card_cmd
    assert "yuv420p" in card_cmd

    norm_cmd = rss.build_normalize_segment_cmd("ffmpeg", tmp_path / "in.mp4", tmp_path / "out.mp4", 1920, 540)
    assert "scale=1920:540:force_original_aspect_ratio=decrease" in norm_cmd[norm_cmd.index("-vf") + 1]
    assert "-an" in norm_cmd

    concat_cmd = rss.build_concat_cmd("ffmpeg", tmp_path / "concat.txt", tmp_path / "final.mp4")
    assert "+faststart" in concat_cmd
    assert "concat" in concat_cmd


def test_ffmpeg_synthetic_title_card_and_concat_smoke(tmp_path):
    ffmpeg_exe = shutil.which("ffmpeg")
    if not ffmpeg_exe:
        pytest.skip("ffmpeg not available on PATH")

    segs: list[Path] = []
    for idx in range(1, 4):
        seg = tmp_path / f"seg{idx}.mp4"
        res = subprocess.run(
            [
                ffmpeg_exe,
                "-y",
                "-f",
                "lavfi",
                "-i",
                "color=c=0x1e293b:s=640x360:r=30:d=0.5",
                "-c:v",
                "libx264",
                "-pix_fmt",
                "yuv420p",
                str(seg),
            ],
            capture_output=True,
            text=True,
        )
        assert res.returncode == 0, res.stderr
        segs.append(seg)

    out_mp4 = tmp_path / "save-showcase.mp4"
    obs_py = REPO_ROOT / "tools" / "media" / "obs.py"
    stitch_res = rss.stitch_showcase_video(segs, out_mp4, tmp_path, "guests", obs_py, duration=0.5)
    assert out_mp4.is_file()
    assert out_mp4.stat().st_size > 0
    assert stitch_res["canvas"] == [640, 360]
    assert stitch_res["probe"]["exists"] is True
    assert stitch_res["probe"]["duration"] >= 2.5


# ---------------------------------------------------------------------------
# 7. Mocked End-to-End Orchestration & report.json Schema Validation
# ---------------------------------------------------------------------------


class _FakeSeatClient:
    instances: list["_FakeSeatClient"] = []

    def __init__(self, seat=0, profile_dir=None, state_dir=None, window_pid=None, **_kwargs):
        self.seat = seat
        self.profile_dir = Path(profile_dir)
        self.calls: list[tuple[str, tuple]] = []
        self.hero_x = 3000.0
        self.hero_y = 6000.0
        self.phase_b_ticks = 0
        self._nav_mode = "phase_a"
        _FakeSeatClient.instances.append(self)

    def wait_for_observe(self, timeout_sec=60.0, require_seat=False):
        return {"seat": 2, "hero": {"x": self.hero_x, "y": self.hero_y}}

    def observe(self, capture=False):
        if self._nav_mode == "phase_b":
            self.phase_b_ticks += 1
            if self.phase_b_ticks >= 2:
                self.hero_x = 4080.0
                self.hero_y = 5300.0
        return {
            "seat": 2,
            "room": {"name": "Hub_PreRun", "inst": 1, "hubLocal": True},
            "hero": {
                "x": self.hero_x,
                "y": self.hero_y,
                "facing": 0.0,
                "alive": True,
                "inputAllowed": True,
                "navMoving": False,
            },
            "modals": {},
            "inputControl": {"locked": False, "operable": True},
            "doors": [
                {
                    "id": 420947,
                    "kind": "door",
                    "type": "UnderworldDoor",
                    "func": "UseEscapeDoor",
                    "x": 4100.0,
                    "y": 5300.0,
                    "useX": 4100.0,
                    "useY": 5300.0,
                    "interactDistance": 220.0,
                    "interactable": True,
                }
            ],
            "enemies": [],
            "rewards": [],
            "allies": [],
        }

    def move(self, dx, dy, seconds=0.35, dash=False):
        self.calls.append(("move", (dx, dy, seconds, dash)))
        return {"ok": True}

    def attack(self, kind="primary", dx=0.0, dy=0.0, seconds=0.22):
        self.calls.append(("attack", (kind, dx, dy, seconds)))
        return {"ok": True}

    def stop(self):
        self.calls.append(("stop", ()))
        return {"ok": True}

    def cutscene_skip(self, timeout=3.0):
        return {"ok": True}

    def talk(self, op="advance", timeout=3.0):
        return {"ok": True}

    def nav_point(self, x, y, reach=130.0, timeout=1.5, *, continue_to_goal=False):
        self.calls.append(("nav_point", (x, y, reach, continue_to_goal)))
        if abs(x - 3365.0) < 1.0 and abs(y - 6416.0) < 1.0:
            self._nav_mode = "phase_a"
            self.hero_x, self.hero_y = 3365.0, 6416.0
        else:
            self._nav_mode = "phase_b"
        return {"ok": True}

    def nav_stop(self, timeout=1.0):
        self.calls.append(("nav_stop", ()))
        return {"ok": True}


def _make_mock_h2t_handlers(
    *,
    save_id: str = "save-1700000000-1",
    clone_id: str = "save-1700000001-2",
    import_id: str = "save-1700000002-3",
    world_digest: str = "deadbeef1234",
    ch3_room_id: str | int = "1",
):
    cli_calls: list[list[str]] = []
    launch_count = {"n": 0}
    active_ids = {save_id}

    def fake_cli(bin_p, cfg_d, repo_p, args, *, timeout=60.0):
        cli_calls.append(list(args))
        if args[:2] == ["save", "create"]:
            return {"id": save_id, "name": args[2], "hasH2tSave": False, "players": []}
        if args[:2] == ["save", "show"]:
            n = launch_count["n"]
            if n == 0:
                return {"id": save_id, "hasH2tSave": False, "bootMap": "F_Opening01"}
            if n == 1:
                return {"id": save_id, "hasH2tSave": True, "bootMap": "F_Opening01"}
            return {"id": save_id, "hasH2tSave": True, "bootMap": "Hub_PreRun"}
        if args[:2] == ["room", "host"] and "--dry-run" in args:
            boot_map = "F_Opening01" if launch_count["n"] == 0 else "Hub_PreRun"
            return {
                "processes": [
                    {"role": r, "args": [f"/DirectLoad={boot_map}"]}
                    for r in ("authority", "client", "ai_client")
                ]
            }
        if args[:2] == ["save", "status"]:
            n = launch_count["n"]
            if n == 1:
                return {
                    "ok": True,
                    "roomName": "F_Opening01",
                    "roomId": "1",
                    "onlineCount": 2,
                    "saves": 0,
                    "restore": {"result": "none"},
                }
            if n == 2:
                return {
                    "ok": True,
                    "roomName": "F_Opening01",
                    "roomId": "1",
                    "onlineCount": 2,
                    "saves": 1,
                    "restore": {"result": "restored", "map": "F_Opening01", "world": world_digest},
                }
            return {
                "ok": True,
                "roomName": "Hub_PreRun",
                "roomId": ch3_room_id,
                "onlineCount": 2,
                "saves": 2,
                "restore": {"result": "restored", "map": "Hub_PreRun", "world": world_digest},
            }
        if args[:2] == ["save", "digests"]:
            return {"ok": True, "world": world_digest, "players": {"Host": "abc", "AI": "def"}, "lines": []}
        if args[:2] == ["save", "now"]:
            map_name = args[args.index("--map") + 1] if "--map" in args else "F_Opening01"
            return {"ok": True, "seq": launch_count["n"], "map": map_name, "world": world_digest, "lines": []}
        if args[:2] == ["save", "export"]:
            zip_p = Path(args[3])
            zip_p.write_bytes(b"PK\x03\x04zip")
            return {"ok": True, "saveId": save_id, "archivePath": str(zip_p), "sizeBytes": 7, "files": 2}
        if args[:2] == ["save", "clone"]:
            active_ids.add(clone_id)
            return {"id": clone_id, "name": args[3], "hasH2tSave": True}
        if args[:2] == ["save", "rename"]:
            return {"id": args[2], "name": args[3], "hasH2tSave": True}
        if args[:2] == ["save", "import"]:
            active_ids.add(import_id)
            return {"id": import_id, "name": args[args.index("--name") + 1], "hasH2tSave": True}
        if args[:2] == ["save", "list"]:
            return [{"id": sid, "name": sid} for sid in sorted(active_ids)]
        if args[:2] == ["save", "delete"]:
            active_ids.discard(args[2])
            return {"ok": True, "deletedId": args[2]}
        raise AssertionError(f"Unexpected CLI args: {args}")

    def fake_launch(bin_p, cfg_d, repo_p, args, log_dir, tag, *, timeout=120.0):
        launch_count["n"] += 1
        work_dir = cfg_d.parent / "work"
        return {
            "active": True,
            "processes": [
                {"role": "authority", "pid": 2001, "logPath": str(work_dir / "logs" / "authority.log")},
                {"role": "client", "pid": 2002, "logPath": str(work_dir / "logs" / "client.log")},
                {"role": "ai_client", "pid": 2003, "logPath": str(work_dir / "logs" / "ai_client.log")},
                {"role": "agent_runner", "pid": 2004, "logPath": str(work_dir / "logs" / "agent_runner.log")},
            ],
        }

    return cli_calls, fake_cli, fake_launch


def test_mocked_e2e_orchestration_and_report_schema(monkeypatch, tmp_path):
    _FakeSeatClient.instances.clear()
    sg = tmp_path / "SavedGames" / "Hades II"
    sg.mkdir(parents=True)
    (sg / "Profile1.sav").write_bytes(b"untouched")
    monkeypatch.setenv("H2T_SAVED_GAMES_DIR", str(sg))
    monkeypatch.setenv("AGENT_SERVER_TMP", str(tmp_path / "agent_tmp"))

    repo_dir = tmp_path / "repo"
    (repo_dir / "src").mkdir(parents=True)
    (repo_dir / "src" / "main.lua").write_text("-- mod\n", encoding="utf-8")
    (repo_dir / "tools" / "media").mkdir(parents=True)
    (repo_dir / "tools" / "media" / "obs.py").write_text("# obs\n", encoding="utf-8")
    h2t_bin = tmp_path / "h2t.exe"
    h2t_bin.write_bytes(b"exe")
    out_dir = tmp_path / "out"

    save_id = "save-1700000000-1"
    clone_id = "save-1700000001-2"
    import_id = "save-1700000002-3"
    world_digest = "deadbeef1234"
    cli_calls, fake_cli, fake_launch = _make_mock_h2t_handlers(
        save_id=save_id, clone_id=clone_id, import_id=import_id, world_digest=world_digest
    )
    obs_calls: list[list[str]] = []

    def fake_obs(obs_py, args, *, timeout=90.0):
        obs_calls.append(list(args))
        cmd = args[0]
        if cmd == "start":
            return {"state": "recording", "label": args[args.index("--label") + 1]}
        if cmd == "stop":
            seg = out_dir / "segments" / f"seg_{len(obs_calls)}.mp4"
            seg.write_bytes(b"mp4")
            return {"state": "stopped", "file": str(seg), "duration": 2.0, "bytes": 3}
        if cmd == "probe":
            return {"file": args[1], "exists": True, "bytes": 100, "duration": 2.0, "notBlack": True}
        raise AssertionError(f"Unexpected obs cmd: {args}")

    def fake_stitch(segment_paths, final_mp4, work_tmp, layout, obs_py, **_kwargs):
        final_mp4.write_bytes(b"final-mp4")
        return {
            "file": str(final_mp4),
            "canvas": [1920, 540],
            "probe": {"file": str(final_mp4), "exists": True, "bytes": 9, "duration": 12.6},
        }

    args = rss.parse_args([
        "--out-dir", str(out_dir),
        "--h2t-bin", str(h2t_bin),
        "--repo-dir", str(repo_dir),
        "--segment-sec", "0.05",
    ])
    with (
        patch.object(rss, "run_h2t_cli", side_effect=fake_cli),
        patch.object(rss, "run_h2t_launch", side_effect=fake_launch),
        patch.object(rss, "is_pid_alive", return_value=True),
        patch.object(rss, "kill_pid_tree"),
        patch.object(rss, "run_obs_cmd", side_effect=fake_obs),
        patch.object(rss, "stitch_showcase_video", side_effect=fake_stitch),
        patch.object(rss, "PlayerSeatClient", _FakeSeatClient),
        patch.object(rss.time, "sleep", return_value=None),
    ):
        report = rss.run_showcase(args)

    assert report["ok"] is True
    assert report["saveId"] == save_id
    assert report["d040Isolation"]["equal"] is True
    assert report["chapters"]["chapter1"]["worldDigest"] == world_digest
    assert report["chapters"]["chapter2"]["archiveOps"]["clone"]["id"] == clone_id
    assert report["chapters"]["chapter2"]["archiveOps"]["import"]["id"] == import_id
    assert report["chapters"]["chapter3"]["nativeAiNav"]["arrived"] is True
    assert report["chapters"]["chapter3"]["nativeAiNav"]["padCmds"] == 0
    assert report["stitch"]["probe"]["exists"] is True

    # Verify all h2t save subcommands were invoked in order
    save_subcmds = [c[1] for c in cli_calls if c[0] == "save"]
    assert save_subcmds == [
        "create",
        "show",
        "status",   # Ch1 ready poll
        "status",   # Ch1 explicit status
        "digests",
        "now",
        "show",     # Ch2 show
        "status",   # Ch2 ready poll
        "status",   # Ch2 restore assert
        "now",      # Ch2 save --map Hub_PreRun
        "export",
        "clone",
        "rename",
        "import",
        "list",
        "delete",
        "delete",
        "list",     # Ch2 post-delete verification
        "show",     # Ch3 show
        "status",   # Ch3 ready poll + restore/roomId assert
    ]

    report_disk = json.loads((out_dir / "report.json").read_text(encoding="utf-8"))
    assert report_disk["ok"] is True
    assert report_disk["chapters"]["chapter3"]["nativeAiNav"]["padCmds"] == 0


def test_build_obs_start_args_per_layout(tmp_path):
    state = tmp_path / "s.json"
    out = tmp_path / "segs"
    pids = {"authority": 11, "client": 22, "ai_client": 33}

    guests = rss.build_obs_start_args(state, "lbl", "guests", out, pids)
    assert "--guest-pid" in guests and "22" in guests
    assert "--guest2-pid" in guests and "33" in guests
    assert "--authority-pid" not in guests

    single = rss.build_obs_start_args(state, "lbl", "guest-single", out, pids)
    assert "--guest-pid" in single
    assert "--guest2-pid" not in single
    assert "--authority-pid" not in single

    trio = rss.build_obs_start_args(state, "lbl", "trio", out, pids)
    assert "--authority-pid" in trio and "11" in trio
    assert "--guest-pid" in trio and "22" in trio
    assert "--guest2-pid" in trio and "33" in trio


def test_mocked_no_record_mode_skips_obs_and_stitch(monkeypatch, tmp_path):
    _FakeSeatClient.instances.clear()
    sg = tmp_path / "SavedGames" / "Hades II"
    sg.mkdir(parents=True)
    monkeypatch.setenv("H2T_SAVED_GAMES_DIR", str(sg))
    monkeypatch.setenv("AGENT_SERVER_TMP", str(tmp_path / "agent_tmp"))

    repo_dir = tmp_path / "repo"
    (repo_dir / "src").mkdir(parents=True)
    (repo_dir / "src" / "main.lua").write_text("-- mod\n", encoding="utf-8")
    h2t_bin = tmp_path / "h2t.exe"
    h2t_bin.write_bytes(b"exe")
    out_dir = tmp_path / "out_norecord"

    _, fake_cli, fake_launch = _make_mock_h2t_handlers(world_digest="w1", ch3_room_id=1)

    args = rss.parse_args([
        "--out-dir", str(out_dir),
        "--h2t-bin", str(h2t_bin),
        "--repo-dir", str(repo_dir),
        "--segment-sec", "0.05",
        "--no-record",
    ])
    with (
        patch.object(rss, "run_h2t_cli", side_effect=fake_cli),
        patch.object(rss, "run_h2t_launch", side_effect=fake_launch),
        patch.object(rss, "is_pid_alive", return_value=True),
        patch.object(rss, "kill_pid_tree"),
        patch.object(rss, "run_obs_cmd", side_effect=AssertionError("OBS must not be called with --no-record")),
        patch.object(rss, "stitch_showcase_video", side_effect=AssertionError("Stitch must not be called with --no-record")),
        patch.object(rss, "PlayerSeatClient", _FakeSeatClient),
        patch.object(rss.time, "sleep", return_value=None),
    ):
        report = rss.run_showcase(args)

    assert report["ok"] is True
    assert report["noRecord"] is True
    assert "stitch" not in report
    assert report["chapters"]["chapter1"]["obsProbe"] is None

