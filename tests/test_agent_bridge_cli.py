"""Offline unit tests for D135 AgentPlayer launcher bridge & agy runner adaptation."""

from __future__ import annotations

import json
import os
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path
from typing import Any

ROOT = Path(__file__).resolve().parent.parent
PLAYER_DIR = ROOT / "tools" / "player"
if str(PLAYER_DIR) not in sys.path:
    sys.path.insert(0, str(PLAYER_DIR))

import agy_client  # noqa: E402
import cli  # noqa: E402
import party_voice_bus as pvb  # noqa: E402
import run_dual_brain as dual  # noqa: E402


class _MockFastBrain:
    model_id = "mock-fast"

    def ask_json(
        self,
        prompt_text: str,
        image_path: Any = None,
        priority: int = 0,
        timeout_sec: Any = None,
        model_id: Any = None,
    ) -> dict[str, Any]:
        return {
            "ok": True,
            "cancelled": False,
            "latencyMs": 4.0,
            "outputTokens": 10,
            "data": {"tool": "combat_engage", "attackKind": "special", "reason": "ok"},
        }

    def steer_or_cancel(self, new_priority: int, steer_text: Any = None) -> dict[str, Any]:
        return {"preempted": False, "mode": "mock"}

    def close(self) -> None:
        pass


class _MockSlowBrain:
    model_id = "mock-slow"
    steer_mode = "mock"

    def ask_json(
        self,
        prompt_text: str,
        image_path: Any = None,
        priority: int = 0,
        timeout_sec: Any = None,
        model_id: Any = None,
    ) -> dict[str, Any]:
        return {
            "ok": True,
            "cancelled": False,
            "latencyMs": 6.0,
            "outputTokens": 14,
            "data": {
                "thought": "稳住站位，协同控场推进。",
                "thoughtStance": "balanced",
                "combatTactic": {"stance": "balanced", "keepDistance": 330},
            },
        }

    def steer_or_cancel(self, new_priority: int, steer_text: Any = None) -> dict[str, Any]:
        return {"preempted": False, "mode": "mock"}

    def close(self) -> None:
        pass


class TestAgentBridgeCli(unittest.TestCase):
    def test_run_dual_brain_arg_parser_accepts_full_launcher_args(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            prof = Path(td) / "AgentBridge"
            prompt_md = Path(td) / "custom_persona.md"
            prompt_md.write_text("# 搭档人设\n温柔冷静，优先掩护新手。", encoding="utf-8")
            mem_dir = Path(td) / "memory"

            parser = dual.build_arg_parser()
            args = parser.parse_args(
                [
                    "--profile-dir",
                    str(prof),
                    "--seat",
                    "0",
                    "--goal",
                    "duration",
                    "--max-seconds",
                    "0",
                    "--wait-observe-sec",
                    "25",
                    "--preset",
                    "guide-newcomer",
                    "--ai-name",
                    "墨渊",
                    "--preferred-range",
                    "330",
                    "--primary-skill",
                    "special",
                    "--no-world-lore",
                    "--prompt-file",
                    str(prompt_md),
                    "--memory-dir",
                    str(mem_dir),
                    "--voice-pack",
                    "moyuan_guide",
                    "--party-voice-url",
                    "http://127.0.0.1:27781",
                ]
            )
            self.assertEqual(args.profile_dir, str(prof))
            self.assertEqual(args.seat, 0)
            self.assertEqual(args.goal, "duration")
            self.assertEqual(args.max_seconds, 0.0)
            self.assertEqual(args.wait_observe_sec, 25.0)
            self.assertEqual(args.preset, "guide-newcomer")
            self.assertEqual(args.ai_name, "墨渊")
            self.assertEqual(args.preferred_range, 330.0)
            self.assertEqual(args.primary_skill, "special")
            self.assertTrue(args.no_world_lore)
            self.assertEqual(args.prompt_file, str(prompt_md))
            self.assertEqual(args.memory_dir, str(mem_dir))
            self.assertEqual(args.voice_pack, "moyuan_guide")
            self.assertEqual(args.party_voice_url, "http://127.0.0.1:27781")

            for valid_seat in ("1", "2", "3", "4", "16"):
                self.assertEqual(parser.parse_args(["--seat", valid_seat]).seat, int(valid_seat))

            for bad_seat in ("-1", "17"):
                with self.assertRaises(SystemExit):
                    parser.parse_args(["--seat", bad_seat])

            rc_bad_mem = dual.main(["--memory-dir", r"C:\Users\alice\Saved Games\Hades II\mem"])
            self.assertEqual(rc_bad_mem, 2)

    def test_player_seat_client_auto_seat_wait_actions_and_capture_fallback(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            prof = Path(td) / "AgentBridge"
            prof.mkdir(parents=True, exist_ok=True)
            state_dir = Path(td) / "state"

            for s in (0, 1, 2, 3, 4):
                p, pkg = cli.resolve_guest_profile(s, profile_dir=prof)
                self.assertEqual(p, prof)
                self.assertIsNone(pkg)
            with self.assertRaises(ValueError):
                cli.resolve_guest_profile(3)

            client = cli.PlayerSeatClient(seat=0, profile_dir=prof, state_dir=state_dir)
            self.assertEqual(client.seat, 0)
            self.assertIsNone(client.package_root)

            # Capture degrades cleanly in profile_dir mode (package_root=None)
            shot = client.capture_screenshot()
            self.assertEqual(shot, {"ok": False, "error": "window_capture_unavailable_in_profile_dir_mode"})
            frame = client.capture_frame_rgb()
            self.assertEqual(frame, {"ok": False, "error": "window_capture_unavailable_in_profile_dir_mode"})

            # Timeout returns None cleanly without FileNotFoundError
            self.assertIsNone(client.wait_for_observe(timeout_sec=0.06, poll_sec=0.02))

            # Delayed player-observe.json write -> wakes up and auto-syncs client.seat == 2
            def delayed_write() -> None:
                time.sleep(0.2)
                obs = {
                    "schema": 1,
                    "connection": "joined",
                    "seat": 2,
                    "tick": 12,
                    "room": {"name": "F_Combat01", "inst": 1, "encounterActive": True},
                    "hero": {"seat": 2, "x": 100.0, "y": 100.0, "hp": 50, "maxHp": 50, "alive": True},
                    "enemies": [],
                    "modals": {},
                }
                (prof / "player-observe.json").write_text(json.dumps(obs), encoding="utf-8")

            writer = threading.Thread(target=delayed_write, daemon=True)
            writer.start()
            raw = client.wait_for_observe(timeout_sec=3.0, poll_sec=0.04)
            writer.join(timeout=1.0)
            self.assertIsNotNone(raw)
            assert raw is not None
            self.assertEqual(raw["seat"], 2)
            self.assertEqual(client.seat, 2)

            # Seat update on subsequent observe()
            obs3 = dict(raw)
            obs3["seat"] = 3
            (prof / "player-observe.json").write_text(json.dumps(obs3), encoding="utf-8")
            view3 = client.observe(capture=False)
            self.assertEqual(view3["seat"], 3)
            self.assertEqual(client.seat, 3)

            # Action file formats: send_pad, boon_choose, door_vote, talk
            pad_res = client.send_pad(0.5, -0.25, buttons=cli.BUTTON_BITS["special"], seconds=0.3, aim_deg=90.0)
            self.assertTrue(pad_res["ok"])
            own_lines = (prof / "own-input.txt").read_text(encoding="ascii").splitlines()
            self.assertEqual(own_lines[1], "0.500 -0.250 4 0.300 90.0")

            seen_cmds: dict[str, str] = {}
            stop_responder = threading.Event()

            def responder() -> None:
                pairs = [
                    ("guestui-cmd.txt", "guestui-reply.txt"),
                    ("exit-vote.txt", "exit-vote-reply.txt"),
                    ("talk.txt", "talk-reply.txt"),
                ]
                while not stop_responder.is_set():
                    for cmd_name, rep_name in pairs:
                        cmd_p = prof / cmd_name
                        if cmd_p.exists():
                            try:
                                txt = cmd_p.read_text(encoding="ascii", errors="replace").strip()
                            except OSError:
                                continue
                            if txt and seen_cmds.get(cmd_name) != txt:
                                cid = txt.split()[0]
                                try:
                                    (prof / rep_name).write_text(f"{cid} ok\n", encoding="ascii")
                                except OSError:
                                    continue
                                seen_cmds[cmd_name] = txt
                    time.sleep(0.02)

            rt = threading.Thread(target=responder, daemon=True)
            rt.start()
            try:
                boon_res = client.boon_choose(2, timeout=1.5)
                door_res = client.door_vote("confirm", door_id=557401, timeout=1.5)
                talk_res = client.talk("choose", k=1, timeout=1.5)
            finally:
                stop_responder.set()
                rt.join(timeout=1.0)

            self.assertTrue(boon_res["ok"], boon_res)
            self.assertTrue(seen_cmds["guestui-cmd.txt"].endswith(" click boon 2"))
            self.assertTrue(door_res["ok"], door_res)
            self.assertTrue(seen_cmds["exit-vote.txt"].endswith(" confirm 557401"))
            self.assertTrue(talk_res["ok"], talk_res)
            self.assertTrue(seen_cmds["talk.txt"].endswith(" choose 1"))

    def test_build_role_preamble_launcher_persona_and_no_world_lore(self) -> None:
        default_slow, default_names = dual.build_role_preamble("slow")
        self.assertIn("hades2-world-lore", default_names)
        self.assertNotIn("<launcher_persona>", default_slow)

        with tempfile.TemporaryDirectory() as td:
            prompt_md = Path(td) / "persona.md"
            prompt_md.write_text("# 自定义风格\n尽量用特技远程控场并照顾新手。", encoding="utf-8")
            mem_dir = Path(td) / "mem"

            slow_pre, slow_names = dual.build_role_preamble(
                "slow",
                preset="guide-newcomer",
                ai_name="星光",
                preferred_range=330,
                primary_skill="special",
                no_world_lore=True,
                prompt_file=prompt_md,
                memory_dir=mem_dir,
            )
            fast_pre, _ = dual.build_role_preamble(
                "fast",
                preset="guide-newcomer",
                ai_name="星光",
                preferred_range=330,
                primary_skill="special",
                no_world_lore=True,
                prompt_file=prompt_md,
                memory_dir=mem_dir,
            )
            self.assertNotIn("hades2-world-lore", slow_names)
            self.assertNotIn('<skill name="hades2-world-lore"', slow_pre)
            for pre in (slow_pre, fast_pre):
                self.assertIn("<launcher_persona>", pre)
                self.assertIn("guide-newcomer", pre)
                self.assertIn("星光", pre)
                self.assertIn("330px", pre)
                self.assertIn("special", pre)
                self.assertIn("尽量用特技远程控场并照顾新手", pre)
                self.assertIn(str(mem_dir), pre)

            with self.assertRaises(ValueError):
                dual.build_role_preamble("slow", memory_dir=r"C:\Users\alice\Saved Games\Hades II\mem")

    def test_dual_brain_runner_max_seconds_zero_and_observe_timeout(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            prof = Path(td) / "AgentBridge"
            prof.mkdir(parents=True, exist_ok=True)
            state_dir = Path(td) / "state"

            # 1. Missing observe file times out gracefully without raising
            client_timeout = cli.PlayerSeatClient(seat=0, profile_dir=prof, state_dir=state_dir)
            runner_timeout = dual.DualBrainRunner(
                client=client_timeout,
                fast_brain=_MockFastBrain(),
                slow_brain=_MockSlowBrain(),
                goal="duration",
                max_seconds=0.0,
                wait_observe_sec=0.1,
                enable_voice=False,
            )
            summary_to = runner_timeout.run()
            self.assertEqual(summary_to["stopReason"], "observe_timeout")

            # 2. Delayed observe file + max_seconds=0 runs until external_stop
            client = cli.PlayerSeatClient(seat=0, profile_dir=prof, state_dir=state_dir)
            stop_ev = threading.Event()
            runner = dual.DualBrainRunner(
                client=client,
                fast_brain=_MockFastBrain(),
                slow_brain=_MockSlowBrain(),
                goal="duration",
                max_seconds=0.0,
                wait_observe_sec=3.0,
                slow_interval=0.4,
                fast_interval=0.3,
                persona_name="墨渊",
                enable_voice=False,
                external_stop=stop_ev,
            )

            def feed_and_stop() -> None:
                time.sleep(0.15)
                obs = {
                    "schema": 1,
                    "connection": "joined",
                    "seat": 2,
                    "tick": 10,
                    "room": {"name": "F_Combat01", "inst": 1, "encounterActive": True},
                    "hero": {"seat": 2, "x": 100.0, "y": 100.0, "hp": 50, "maxHp": 50, "alive": True},
                    "enemies": [{"key": "e1", "type": "Wretch", "x": 380.0, "y": 100.0, "hp": 60, "maxHp": 60, "alive": True}],
                    "rewards": [],
                    "doors": [],
                    "modals": {},
                }
                (prof / "player-observe.json").write_text(json.dumps(obs), encoding="utf-8")
                deadline = time.monotonic() + 2.5
                while time.monotonic() < deadline:
                    if runner.stats.get("padCommandsSent", 0) >= 1 and runner.stats.get("slowCalls", 0) >= 1:
                        break
                    time.sleep(0.03)
                stop_ev.set()

            driver = threading.Thread(target=feed_and_stop, daemon=True)
            driver.start()
            summary = runner.run()
            driver.join(timeout=1.0)

            self.assertEqual(summary["stopReason"], "external_stop")
            self.assertEqual(client.seat, 2)
            self.assertEqual(summary["seat"], 2)
            self.assertGreaterEqual(summary["padCommandsSent"], 1)
            self.assertGreaterEqual(summary["slowCalls"], 1)

    def test_wait_for_observe_requires_valid_seat_across_retrying_frames_and_voice_bus_guard(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            prof = Path(td) / "AgentBridge"
            prof.mkdir(parents=True, exist_ok=True)
            state_dir = Path(td) / "state"

            # 1. Start with connection=retrying (no seat field) -> wait_for_observe(require_seat=True) keeps waiting until seat=2
            obs_path = prof / "player-observe.json"
            obs_path.write_text(json.dumps({"schema": 1, "connection": "retrying"}), encoding="utf-8")

            client = cli.PlayerSeatClient(seat=0, profile_dir=prof, state_dir=state_dir)
            # Without seat=1..16, short wait with require_seat=True times out cleanly instead of returning seat=0 frame
            self.assertIsNone(client.wait_for_observe(timeout_sec=0.08, poll_sec=0.02, require_seat=True))
            self.assertEqual(client.seat, 0)

            def write_joined_later() -> None:
                time.sleep(0.15)
                joined = {
                    "schema": 1,
                    "connection": "joined",
                    "seat": 2,
                    "tick": 5,
                    "room": {"name": "Hub_Main", "localHub": "Hub_Main", "hubLocal": True},
                    "hero": {"seat": 2, "x": 100.0, "y": 100.0, "hp": 50, "maxHp": 50, "alive": True},
                    "enemies": [],
                    "modals": {},
                }
                obs_path.write_text(json.dumps(joined), encoding="utf-8")

            t_join = threading.Thread(target=write_joined_later, daemon=True)
            t_join.start()
            got = client.wait_for_observe(timeout_sec=3.0, poll_sec=0.03, require_seat=True)
            t_join.join(timeout=1.0)
            self.assertIsNotNone(got)
            assert got is not None
            self.assertEqual(got["seat"], 2)
            self.assertEqual(client.seat, 2)

            # 2. Defensive guard: _start_voice_pipeline() with seat==0 does NOT raise ValueError on PartyVoiceBus
            hub = pvb.InMemoryPartyHub()
            client_zero = cli.PlayerSeatClient(seat=0, profile_dir=prof, state_dir=state_dir)
            runner_guard = dual.DualBrainRunner(
                client=client_zero,
                fast_brain=_MockFastBrain(),
                slow_brain=_MockSlowBrain(),
                enable_voice=False,
                voice_tts="off",
                voice_asr="off",
                party_transport=hub.connect("agent-zero"),
            )
            runner_guard._start_voice_pipeline()
            try:
                self.assertIsNone(runner_guard.party_voice_bus)
            finally:
                runner_guard._stop_voice_pipeline()

            # 3. End-to-end DualBrainRunner.run() with retrying->joined transition + PartyVoiceBus attaches cleanly on seat 2
            obs_path.write_text(json.dumps({"schema": 1, "connection": "retrying"}), encoding="utf-8")
            client_e2e = cli.PlayerSeatClient(seat=0, profile_dir=prof, state_dir=state_dir)
            stop_ev = threading.Event()
            runner_e2e = dual.DualBrainRunner(
                client=client_e2e,
                fast_brain=_MockFastBrain(),
                slow_brain=_MockSlowBrain(),
                goal="duration",
                max_seconds=0.0,
                wait_observe_sec=3.0,
                persona_name="墨渊",
                enable_voice=False,
                voice_tts="off",
                voice_asr="off",
                party_transport=hub.connect("agent-s2"),
                external_stop=stop_ev,
            )

            def feed_joined_and_stop() -> None:
                time.sleep(0.15)
                joined = {
                    "schema": 1,
                    "connection": "joined",
                    "seat": 2,
                    "tick": 10,
                    "room": {"name": "F_Combat01", "inst": 1, "encounterActive": True},
                    "hero": {"seat": 2, "x": 100.0, "y": 100.0, "hp": 50, "maxHp": 50, "alive": True},
                    "enemies": [{"key": "e1", "type": "Wretch", "x": 380.0, "y": 100.0, "hp": 60, "maxHp": 60, "alive": True}],
                    "rewards": [],
                    "doors": [],
                    "modals": {},
                }
                obs_path.write_text(json.dumps(joined), encoding="utf-8")
                deadline = time.monotonic() + 2.5
                while time.monotonic() < deadline:
                    if runner_e2e.party_voice_bus is not None and runner_e2e.stats.get("padCommandsSent", 0) >= 1:
                        break
                    time.sleep(0.03)
                stop_ev.set()

            drv = threading.Thread(target=feed_joined_and_stop, daemon=True)
            drv.start()
            summary = runner_e2e.run()
            drv.join(timeout=1.0)

            self.assertEqual(summary["stopReason"], "external_stop")
            self.assertEqual(summary["seat"], 2)
            self.assertEqual(client_e2e.seat, 2)
            self.assertIsNotNone(runner_e2e.party_voice_bus)

    def test_agy_client_windows_binary_resolution_without_gemini_dir(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            bin_dir = Path(td) / "bin"
            bin_dir.mkdir(parents=True, exist_ok=True)
            if os.name == "nt":
                # Extensionless npm shim + agy.cmd side-by-side -> must prefer .cmd/.exe on Windows
                (bin_dir / "agy").write_text("#!/bin/sh\n", encoding="utf-8")
                cmd_file = bin_dir / "agy.cmd"
                cmd_file.write_text("@echo off\r\n", encoding="utf-8")
                resolved = agy_client.resolve_agy_binary(env_in={"PATH": str(bin_dir), "PATHEXT": ".CMD;.EXE"})
                self.assertTrue(resolved.lower().endswith("agy.cmd"), resolved)

                exe_override = bin_dir / "custom-agy.exe"
                exe_override.write_bytes(b"")
                resolved_ov = agy_client.resolve_agy_binary(
                    env_in={"AGENT_ANTIGRAVITY_BIN": str(exe_override), "PATH": str(bin_dir)}
                )
                self.assertEqual(resolved_ov, str(exe_override))

            cmd, env = agy_client.build_acp_launch(env_in={"PATH": str(bin_dir), "PATHEXT": ".CMD;.EXE"})
            self.assertEqual(cmd[1:], ["acp", "--dangerously-skip-permissions"])
            self.assertNotIn("--gemini-dir", cmd)
            self.assertNotIn("AGY_CLI_FORCE_FILE_TOKEN_STORAGE", env)


if __name__ == "__main__":
    unittest.main()
