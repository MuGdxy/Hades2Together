"""Offline unit tests for D135 AgentPlayer launcher bridge & agy runner adaptation."""

from __future__ import annotations

import io
import json
import os
import queue
import struct
import sys
import tempfile
import threading
import time
import types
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
import voice_io  # noqa: E402
import voice_pack  # noqa: E402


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
            self.assertEqual(args.voice_trigger, "ptt")
            self.assertEqual(parser.parse_args(["--voice-trigger", "both"]).voice_trigger, "both")
            self.assertEqual(args.greet_delay_sec, 3.0)
            self.assertEqual(parser.parse_args(["--greet-delay-sec", "0"]).greet_delay_sec, 0.0)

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

            # Action file formats: send_intent, boon_choose, door_vote, talk
            pad_res = client.send_intent(0.5, -0.25, tokens=("special",), seconds=0.3, aim_deg=90.0)
            self.assertTrue(pad_res["ok"])
            own_lines = (prof / "own-input.txt").read_text(encoding="ascii").splitlines()
            self.assertEqual(own_lines[1], "0.500 -0.250 special 0.300 90.0")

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
            client.nav_point = lambda x, y, r=115.0, timeout=0.65, continue_to_goal=False: {"ok": True}  # type: ignore[method-assign]
            client.nav_stop = lambda timeout=0.5: {"ok": True}  # type: ignore[method-assign]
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

    def test_qwen3_weights_cached_and_build_tts_output_auto_fallback(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            hub_dir = Path(td) / "hf_hub"
            hub_dir.mkdir(parents=True, exist_ok=True)
            model_id = "Qwen/Qwen3-TTS-12Hz-1.7B-VoiceDesign"
            repo_dir = hub_dir / "models--Qwen--Qwen3-TTS-12Hz-1.7B-VoiceDesign"
            blobs_dir = repo_dir / "blobs"
            snap_dir = repo_dir / "snapshots" / "rev1"
            blobs_dir.mkdir(parents=True, exist_ok=True)
            snap_dir.mkdir(parents=True, exist_ok=True)

            old_hf_hub = os.environ.get("HF_HUB_CACHE")
            old_hf_home = os.environ.get("HF_HOME")
            os.environ["HF_HUB_CACHE"] = str(hub_dir)
            os.environ.pop("HF_HOME", None)
            try:
                qb = voice_io.Qwen3TTSBackend(model_id=model_id)
                # Empty / .incomplete / 0-byte weights must return False
                (blobs_dir / "abc.incomplete").write_bytes(b"")
                (snap_dir / "model.safetensors.incomplete").write_bytes(b"123")
                (snap_dir / "empty.safetensors").write_bytes(b"")
                self.assertFalse(qb.is_weights_cached())

                # Mock qwen_tts + torch(cuda=True) + edge_tts -> auto mode must skip uncached qwen3 and pick edge
                fake_qwen_tts = types.ModuleType("qwen_tts")
                fake_torch = types.ModuleType("torch")
                fake_torch.cuda = types.SimpleNamespace(is_available=lambda: True)  # type: ignore[attr-defined]
                fake_edge_tts = types.ModuleType("edge_tts")
                saved_mods = {k: sys.modules.get(k) for k in ("qwen_tts", "torch", "edge_tts")}
                sys.modules["qwen_tts"] = fake_qwen_tts
                sys.modules["torch"] = fake_torch
                sys.modules["edge_tts"] = fake_edge_tts
                try:
                    out_auto, router_auto, resolved_auto = pvb.build_tts_output(
                        "auto",
                        pack=voice_pack.VoicePackRegistry.default().require("moyuan_guide"),
                        seat=2,
                        audio_player=voice_io.NullAudioPlayer(),
                        auto_start=False,
                    )
                    self.assertIsNotNone(out_auto)
                    self.assertEqual(resolved_auto, "edge")
                    self.assertEqual(router_auto.available_tiers, ("edge",))
                    assert out_auto is not None
                    self.assertEqual(out_auto.backend.name, "edge_tts")

                    # Explicit tts_mode="qwen3" still registers qwen3 (allowing on-demand download)
                    out_explicit, router_explicit, resolved_explicit = pvb.build_tts_output(
                        "qwen3",
                        pack=voice_pack.VoicePackRegistry.default().require("moyuan_guide"),
                        seat=2,
                        audio_player=voice_io.NullAudioPlayer(),
                        auto_start=False,
                    )
                    self.assertIsNotNone(out_explicit)
                    self.assertEqual(resolved_explicit, "qwen3")
                    self.assertIn("qwen3", router_explicit.available_tiers)
                finally:
                    for k, v in saved_mods.items():
                        if v is None:
                            sys.modules.pop(k, None)
                        else:
                            sys.modules[k] = v

                # Non-empty completed safetensors -> is_weights_cached() returns True
                (snap_dir / "model.safetensors").write_bytes(b"weights_ok")
                self.assertTrue(qb.is_weights_cached())

                # Local directory model_id check
                local_model = Path(td) / "local_qwen3"
                local_model.mkdir(parents=True, exist_ok=True)
                qb_local = voice_io.Qwen3TTSBackend(model_id=str(local_model))
                self.assertFalse(qb_local.is_weights_cached())
                (local_model / "pytorch_model.bin").write_bytes(b"bin_ok")
                self.assertTrue(qb_local.is_weights_cached())
            finally:
                if old_hf_hub is None:
                    os.environ.pop("HF_HUB_CACHE", None)
                else:
                    os.environ["HF_HUB_CACHE"] = old_hf_hub
                if old_hf_home is not None:
                    os.environ["HF_HOME"] = old_hf_home

        # TieredTTSBackend.synthesize falls back to edge when qwen3 fails
        class _FailQwenBackend(voice_io.TTSBackend):
            name = "qwen3_tts"

            def synthesize(self, text: str, profile: voice_io.VoiceProfile) -> voice_io.SynthesizedAudio:
                raise RuntimeError("qwen3 download failed")

        mock_edge = voice_io.MockTTSBackend(duration_sec=0.02)
        tiered = pvb.TieredTTSBackend({"qwen3": _FailQwenBackend(), "edge": mock_edge}, default_tier="qwen3")
        prof_q = voice_io.VoiceProfile(seat=2, name="墨渊")
        prof_q.tts_tier = "qwen3"  # type: ignore[attr-defined]
        audio = tiered.synthesize("测试语音回退", prof_q)
        self.assertEqual(audio.meta.get("tts_tier"), "edge")
        self.assertEqual(audio.meta.get("fallback_from"), "qwen3")
        self.assertEqual(len(mock_edge.calls), 1)

    def test_dual_brain_runner_session_greet_plays_voice_through_party_bus(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            prof = Path(td) / "AgentBridge"
            prof.mkdir(parents=True, exist_ok=True)
            state_dir = Path(td) / "state"
            obs = {
                "schema": 1,
                "connection": "joined",
                "seat": 2,
                "tick": 10,
                "room": {"name": "F_Opening01", "inst": 1, "encounterActive": False},
                "hero": {"seat": 2, "x": 100.0, "y": 100.0, "hp": 50, "maxHp": 50, "alive": True},
                "enemies": [],
                "rewards": [],
                "doors": [],
                "modals": {},
            }
            (prof / "player-observe.json").write_text(json.dumps(obs), encoding="utf-8")

            client = cli.PlayerSeatClient(seat=2, profile_dir=prof, state_dir=state_dir)
            hub = pvb.InMemoryPartyHub()
            human_transport = hub.connect("human-seat1")
            agent_transport = hub.connect("agent-seat2")
            reg = voice_pack.VoicePackRegistry.default()
            human_bus = pvb.PartyVoiceBus(human_transport, playback=pvb.PlaybackPolicy(mode="off"))
            human_bus.add_participant(1, "Player1", reg.require("bright_companion"), kind="human")
            human_bus.join()

            null_player = voice_io.NullAudioPlayer()
            mock_tts = voice_io.MockTTSBackend(duration_sec=0.01)
            vout = voice_io.VoiceOutput(backend=mock_tts, player=null_player, auto_start=True)
            stop_ev = threading.Event()
            runner = dual.DualBrainRunner(
                client=client,
                fast_brain=_MockFastBrain(),
                slow_brain=_MockSlowBrain(),
                goal="duration",
                max_seconds=0.0,
                wait_observe_sec=3.0,
                greet_delay_sec=0.05,
                persona_name="墨渊",
                enable_voice=False,
                voice_pack="moyuan_guide",
                voice_playback="agents_only",
                party_transport=agent_transport,
                voice_output=vout,
                external_stop=stop_ev,
            )

            def wait_for_greet_and_stop() -> None:
                deadline = time.monotonic() + 3.0
                while time.monotonic() < deadline:
                    if runner.stats.get("sessionGreeted") and len(null_player.played) >= 1 and vout.spoken_count >= 1:
                        time.sleep(0.05)
                        break
                    time.sleep(0.02)
                stop_ev.set()

            drv = threading.Thread(target=wait_for_greet_and_stop, daemon=True)
            drv.start()
            try:
                summary = runner.run()
            finally:
                drv.join(timeout=1.0)
                vout.close()

            self.assertTrue(summary["sessionGreeted"], summary)
            self.assertGreaterEqual(summary["voiceSpokenCount"], 1, summary)
            self.assertGreaterEqual(len(null_player.played), 1, "skip_self must NOT suppress AI teammate's own voice")
            self.assertTrue(any("墨渊" in call[0] for call in mock_tts.calls), mock_tts.calls)
            self.assertFalse(any("AI队友" in call[0] or "零基础" in call[0] for call in mock_tts.calls), mock_tts.calls)
            self.assertTrue(any("墨渊" in m.text for m in human_bus.history))
            self.assertTrue(
                any("VoiceOutput end: completed=True" in str(ev.get("msg") or "") for ev in summary["timeline"]),
                summary["timeline"],
            )

    def test_synthesize_ptt_cue_and_default_voice_input_config(self) -> None:
        cfg = voice_io.VoiceInputConfig()
        self.assertEqual(cfg.ptt_keys, ("V",))
        self.assertEqual(cfg.ptt_gamepad_buttons, ("DPAD_DOWN",))
        self.assertNotIn("F13", cfg.ptt_keys)
        self.assertNotIn("R3", cfg.ptt_gamepad_buttons)

        for kind in ("start", "stop", "error"):
            audio = voice_io.synthesize_ptt_cue(kind)  # type: ignore[arg-type]
            self.assertEqual(audio.format, "wav")
            self.assertEqual(audio.meta.get("cue"), kind)
            self.assertGreater(audio.duration_sec, 0.04)
            self.assertTrue(audio.audio_bytes.startswith(b"RIFF"))
            self.assertEqual(audio.audio_bytes[8:12], b"WAVE")

        with self.assertRaises(ValueError):
            voice_io.synthesize_ptt_cue("unknown")  # type: ignore[arg-type]

        held_vks: set[int] = set()
        pad_buttons: dict[int, int] = {0: 0}
        mon = voice_io.PTTKeyMonitor(
            keys=cfg.ptt_keys,
            gamepad_buttons=cfg.ptt_gamepad_buttons,
            key_state_fn=lambda vk: vk in held_vks,
            xinput_state_fn=lambda idx: pad_buttons.get(idx),
        )
        pad_buttons[0] = voice_io.XINPUT_BUTTONS["DPAD_DOWN"]
        self.assertEqual(mon.poll_channel_detail(), ("xinput:pad0", "DPAD_DOWN"))
        pad_buttons[0] = voice_io.XINPUT_BUTTONS["R3"]
        self.assertIsNone(mon.poll_channel_detail())
        pad_buttons[0] = 0
        held_vks.add(voice_io.VK_CODES["F13"])
        self.assertIsNone(mon.poll_channel_detail())
        held_vks.clear()
        held_vks.add(voice_io.VK_CODES["V"])
        self.assertEqual(mon.poll_channel_detail(), ("keyboard:V", "V"))

    def test_build_asr_backend_auto_discovers_appdata_sensevoice_and_sherpa(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            appdata = root / "appdata"
            local_app = root / "localappdata"
            sense_dir = appdata / "Hades2Together" / "models" / "sensevoice"
            sense_dir.mkdir(parents=True, exist_ok=True)
            (sense_dir / "model.int8.onnx").write_bytes(b"fake_sense_onnx")
            (sense_dir / "tokens.txt").write_text("<s>\n", encoding="utf-8")

            sherpa_dir = local_app / "Hades2Together" / "models" / "sherpa-asr"
            sherpa_dir.mkdir(parents=True, exist_ok=True)
            (sherpa_dir / "tokens.txt").write_text("<s>\n", encoding="utf-8")
            (sherpa_dir / "encoder.int8.onnx").write_bytes(b"enc")
            (sherpa_dir / "decoder.int8.onnx").write_bytes(b"dec")
            (sherpa_dir / "joiner.int8.onnx").write_bytes(b"join")

            env_keys = (
                "APPDATA",
                "LOCALAPPDATA",
                "H2T_SENSEVOICE_DIR",
                "H2T_SHERPA_ASR_DIR",
                "H2T_ASR_MODEL_DIR",
            )
            saved_env = {k: os.environ.get(k) for k in env_keys}
            saved_sherpa = sys.modules.get("sherpa_onnx")
            sys.modules["sherpa_onnx"] = types.ModuleType("sherpa_onnx")
            os.environ["APPDATA"] = str(appdata)
            os.environ["LOCALAPPDATA"] = str(local_app)
            for k in ("H2T_SENSEVOICE_DIR", "H2T_SHERPA_ASR_DIR", "H2T_ASR_MODEL_DIR"):
                os.environ.pop(k, None)
            try:
                asr_obj, resolved = pvb.build_asr_backend("auto")
                self.assertEqual(resolved, "sensevoice")
                self.assertIsInstance(asr_obj, voice_io.SenseVoiceOfflineASR)
                assert isinstance(asr_obj, voice_io.SenseVoiceOfflineASR)
                self.assertEqual(Path(asr_obj.model), sense_dir / "model.int8.onnx")
                self.assertEqual(Path(asr_obj.tokens), sense_dir / "tokens.txt")

                sherpa_obj, resolved_s = pvb.build_asr_backend("sherpa")
                self.assertEqual(resolved_s, "sherpa")
                self.assertIsInstance(sherpa_obj, voice_io.SherpaOnnxStreamingASR)
                assert isinstance(sherpa_obj, voice_io.SherpaOnnxStreamingASR)
                self.assertEqual(Path(sherpa_obj.encoder), sherpa_dir / "encoder.int8.onnx")
                self.assertEqual(Path(sherpa_obj.joiner or ""), sherpa_dir / "joiner.int8.onnx")

                # Saved Games path in env must be safely ignored
                os.environ["H2T_SENSEVOICE_DIR"] = r"C:\Users\alice\Saved Games\Hades II\sensevoice"
                cands = pvb.discover_asr_model_dirs("sensevoice")
                self.assertFalse(any("saved games" in str(c).lower() for c in cands))
            finally:
                if saved_sherpa is None:
                    sys.modules.pop("sherpa_onnx", None)
                else:
                    sys.modules["sherpa_onnx"] = saved_sherpa
                for k, v in saved_env.items():
                    if v is None:
                        os.environ.pop(k, None)
                    else:
                        os.environ[k] = v

    def test_dual_brain_runner_ptt_cues_ready_and_unavailable_feedback(self) -> None:
        def _wait_cues(player: voice_io.NullAudioPlayer, count: int, timeout: float = 1.5) -> None:
            deadline = time.monotonic() + timeout
            while len(player.played) < count and time.monotonic() < deadline:
                time.sleep(0.01)

        with tempfile.TemporaryDirectory() as td:
            prof = Path(td) / "AgentBridge"
            prof.mkdir(parents=True, exist_ok=True)
            state_dir = Path(td) / "state"
            client = cli.PlayerSeatClient(seat=2, profile_dir=prof, state_dir=state_dir)

            orig_list_devs = voice_io.list_audio_devices
            orig_build_asr = pvb.build_asr_backend
            try:
                # 1. Ready mode: V press -> start cue + listening bubble; release -> stop cue + ASR heard bubble
                voice_io.list_audio_devices = lambda: {"inputs": [{"id": 0, "name": "MockMic"}], "outputs": []}  # type: ignore[assignment]
                held_vks: set[int] = set()
                pad_buttons: dict[int, int] = {0: 0}
                mon = voice_io.PTTKeyMonitor(
                    keys=("V",),
                    gamepad_buttons=("DPAD_DOWN",),
                    key_state_fn=lambda vk: vk in held_vks,
                    xinput_state_fn=lambda idx: pad_buttons.get(idx),
                )
                cue_player = voice_io.NullAudioPlayer()
                mock_asr = voice_io.MockASRBackend(scripts=[([(0.05, "注意躲避")], "注意躲避")])
                runner_ok = dual.DualBrainRunner(
                    client=client,
                    fast_brain=_MockFastBrain(),
                    slow_brain=_MockSlowBrain(),
                    enable_voice=True,
                    voice_tts="off",
                    voice_asr="mock",
                    asr_backend=mock_asr,
                    cue_player=cue_player,
                    ptt_monitor=mon,
                )
                runner_ok._start_voice_pipeline()
                try:
                    self.assertIsNotNone(runner_ok.voice_bridge)
                    assert runner_ok.voice_bridge is not None
                    pcm = struct.pack("<800h", *([8000] * 800))

                    held_vks.add(voice_io.VK_CODES["V"])
                    runner_ok.voice_bridge.feed_chunk(pcm, ts=1.0)
                    _wait_cues(cue_player, 1)
                    self.assertEqual(cue_player.played[0].meta.get("cue"), "start")
                    self.assertTrue(any("[PTT] ON (V) -> listening..." in e["msg"] for e in runner_ok.stats["timeline"]))
                    self.assertIn("正在听你说", (prof / "player-thought.txt").read_text(encoding="utf-8"))

                    held_vks.clear()
                    runner_ok.voice_bridge.feed_chunk(pcm, ts=1.35)
                    _wait_cues(cue_player, 2)
                    self.assertEqual(cue_player.played[1].meta.get("cue"), "stop")
                    self.assertTrue(any("[PTT] OFF (V)" in e["msg"] for e in runner_ok.stats["timeline"]))
                    self.assertTrue(any('[ASR] heard: "注意躲避"' in e["msg"] for e in runner_ok.stats["timeline"]))
                    self.assertIn("收到: 注意躲避", (prof / "player-thought.txt").read_text(encoding="utf-8"))
                    self.assertTrue(
                        any(
                            "VoiceInput status: ready=True mics=1 asr=custom trigger=ptt ptt=V/DPAD_DOWN reason=ok"
                            in e["msg"]
                            for e in runner_ok.stats["timeline"]
                        )
                    )
                finally:
                    runner_ok._stop_voice_pipeline()

                # 2. No microphone: pressing DPAD_DOWN triggers error cue + "未检测到麦克风"
                voice_io.list_audio_devices = lambda: {"inputs": [], "outputs": []}  # type: ignore[assignment]
                pvb.build_asr_backend = lambda mode="auto", **kw: (mock_asr, "sensevoice")  # type: ignore[assignment]
                cue_nomic = voice_io.NullAudioPlayer()
                pad_buttons[0] = 0
                runner_nomic = dual.DualBrainRunner(
                    client=client,
                    fast_brain=_MockFastBrain(),
                    slow_brain=_MockSlowBrain(),
                    enable_voice=True,
                    voice_tts="off",
                    voice_asr="auto",
                    cue_player=cue_nomic,
                    ptt_monitor=mon,
                )
                runner_nomic._start_voice_pipeline()
                try:
                    self.assertIsNone(runner_nomic.voice_bridge)
                    pad_buttons[0] = voice_io.XINPUT_BUTTONS["DPAD_DOWN"]
                    _wait_cues(cue_nomic, 1)
                    self.assertEqual(cue_nomic.played[0].meta.get("cue"), "error")
                    deadline_thought = time.monotonic() + 1.5
                    thought_text = ""
                    while time.monotonic() < deadline_thought:
                        try:
                            thought_text = (prof / "player-thought.txt").read_text(encoding="utf-8")
                        except (PermissionError, FileNotFoundError):
                            time.sleep(0.01)
                            continue
                        if "未检测到麦克风" in thought_text:
                            break
                        time.sleep(0.01)
                    self.assertIn("未检测到麦克风", thought_text)
                    self.assertTrue(
                        any("but voice input unavailable (no_microphone)" in e["msg"] for e in runner_nomic.stats["timeline"])
                    )
                finally:
                    pad_buttons[0] = 0
                    runner_nomic._stop_voice_pipeline()

                # 3. Mic present, ASR unavailable: pressing V triggers error cue + "语音识别模型未就绪"
                voice_io.list_audio_devices = lambda: {"inputs": [{"id": 0, "name": "MockMic"}], "outputs": []}  # type: ignore[assignment]
                pvb.build_asr_backend = lambda mode="auto", **kw: (None, "unavailable")  # type: ignore[assignment]
                cue_noasr = voice_io.NullAudioPlayer()
                runner_noasr = dual.DualBrainRunner(
                    client=client,
                    fast_brain=_MockFastBrain(),
                    slow_brain=_MockSlowBrain(),
                    enable_voice=True,
                    voice_tts="off",
                    voice_asr="auto",
                    cue_player=cue_noasr,
                    ptt_monitor=mon,
                )
                runner_noasr._start_voice_pipeline()
                try:
                    self.assertIsNone(runner_noasr.voice_bridge)
                    held_vks.add(voice_io.VK_CODES["V"])
                    _wait_cues(cue_noasr, 1)
                    self.assertEqual(cue_noasr.played[0].meta.get("cue"), "error")
                    deadline_noasr = time.monotonic() + 1.5
                    thought_noasr = ""
                    while time.monotonic() < deadline_noasr:
                        thought_noasr = (prof / "player-thought.txt").read_text(encoding="utf-8")
                        if "语音识别模型未就绪" in thought_noasr:
                            break
                        time.sleep(0.01)
                    self.assertIn("语音识别模型未就绪", thought_noasr)
                    self.assertTrue(
                        any("but voice input unavailable (asr_unavailable)" in e["msg"] for e in runner_noasr.stats["timeline"])
                    )
                finally:
                    held_vks.clear()
                    runner_noasr._stop_voice_pipeline()
            finally:
                voice_io.list_audio_devices = orig_list_devs  # type: ignore[assignment]
                pvb.build_asr_backend = orig_build_asr  # type: ignore[assignment]

    def test_voice_low_latency_routing_preemption_and_qwen3_max_new_tokens(self) -> None:
        # 1. Default trigger_mode == "ptt" and min_ptt_sec == 0.25
        cfg_default = voice_io.VoiceInputConfig()
        self.assertEqual(cfg_default.trigger_mode, "ptt")
        self.assertEqual(cfg_default.min_ptt_sec, 0.25)

        # 2. Short <0.25s PTT tap is dropped without calling ASR finalize; >=0.25s passes
        class _SpyASR(voice_io.MockASRBackend):
            def __init__(self, scripts: list[tuple[list[tuple[float, str]], str]]):
                super().__init__(scripts=scripts)
                self.finalize_calls = 0

            def create_stream(self) -> voice_io.StreamingASRStream:
                base = super().create_stream()
                outer = self

                class _Wrap(voice_io.StreamingASRStream):
                    def accept_pcm16(self, pcm_bytes: bytes, sample_rate: int = 16000) -> None:
                        base.accept_pcm16(pcm_bytes, sample_rate=sample_rate)

                    def decode_partial(self) -> str:
                        return base.decode_partial()

                    def finalize(self) -> str:
                        outer.finalize_calls += 1
                        return base.finalize()

                return _Wrap()

        asr_spy = _SpyASR(scripts=[([(0.1, "救我")], "救我")])
        finals: list[str] = []
        vin = voice_io.StreamingVoiceInput(
            config=voice_io.VoiceInputConfig(chunk_ms=50, trigger_mode="ptt", min_ptt_sec=0.25),
            asr_backend=asr_spy,
            on_final=lambda t, _m: finals.append(t),
        )
        pcm = struct.pack("<800h", *([8000] * 800))
        # Tap for 0.10s (< 0.25s) -> dropped, finalize_calls remains 0
        vin.process_chunk(pcm, ts=1.0, ptt_pressed=True)
        vin.process_chunk(pcm, ts=1.05, ptt_pressed=True)
        evs_short = vin.process_chunk(pcm, ts=1.10, ptt_pressed=False)
        self.assertEqual(evs_short, [])
        self.assertEqual(asr_spy.finalize_calls, 0)
        self.assertEqual(finals, [])

        # Hold for 0.30s (>= 0.25s) -> passes through
        vin.process_chunk(pcm, ts=2.0, ptt_pressed=True)
        vin.process_chunk(pcm, ts=2.15, ptt_pressed=True)
        evs_ok = vin.process_chunk(pcm, ts=2.30, ptt_pressed=False)
        self.assertEqual([e.text for e in evs_ok], ["救我"])
        self.assertEqual(asr_spy.finalize_calls, 1)

        # 3. Transcript noise filter preserves Chinese commands & drops noise fragments
        for noisy in ("", "   ", "...", "。", "？！", "a", "I", ".", "?", "お？", "The."):
            self.assertEqual(voice_io.clean_asr_transcript(noisy), "", noisy)
        for valid_zh in ("撤", "冲", "停", "等", "好", "救我", "走吧", "你好", "选左"):
            self.assertEqual(voice_io.clean_asr_transcript(valid_zh), valid_zh, valid_zh)

        # 4. resolve_slow_model_for_trigger routes urgent_voice/voice_command to FAST_MODEL_DEFAULT
        self.assertEqual(
            dual.resolve_slow_model_for_trigger("urgent_voice", {}, base_model=agy_client.SLOW_MODEL_HIGH),
            agy_client.FAST_MODEL_DEFAULT,
        )
        self.assertEqual(
            dual.resolve_slow_model_for_trigger("voice_command", {}, base_model=agy_client.SLOW_MODEL_HIGH),
            agy_client.FAST_MODEL_DEFAULT,
        )
        # With boon modal active, urgent_voice keeps slow-tier handling; shop_modal keeps heavy model
        self.assertEqual(
            dual.resolve_slow_model_for_trigger(
                "urgent_voice",
                {"modals": {"boon": {"options": [{"index": 1}]}}},
                base_model=agy_client.SLOW_MODEL_HIGH,
            ),
            agy_client.SLOW_MODEL_LOW,
        )
        self.assertEqual(
            dual.resolve_slow_model_for_trigger(
                "shop_modal",
                {"shopItems": [{"id": 1, "interactable": True}, {"id": 2, "interactable": True}]},
                base_model=agy_client.SLOW_MODEL_HIGH,
            ),
            agy_client.SLOW_MODEL_HIGH,
        )

        # 5. urgent_voice priority preempts combat/event turns & VoiceOutput priority>=2 evicts low-prio queue
        self.assertGreaterEqual(dual.TRIGGER_PRIORITY["urgent_voice"], 97)
        self.assertGreater(dual.TRIGGER_PRIORITY["urgent_voice"], dual.TRIGGER_PRIORITY["shop_modal"])
        self.assertGreater(dual.TRIGGER_PRIORITY["boon_modal"], dual.TRIGGER_PRIORITY["urgent_voice"])

        out_q = voice_io.VoiceOutput(
            backend=voice_io.MockTTSBackend(duration_sec=0.01),
            player=voice_io.NullAudioPlayer(),
            max_pending=4,
            auto_start=False,
        )
        out_q.speak("旧低优闲聊1", seat=2, priority=1)
        out_q.speak("旧低优闲聊2", seat=2, priority=1)
        self.assertEqual(out_q.pending_count(), 2)
        out_q.speak("最新语音回复", seat=2, priority=2)
        self.assertEqual(out_q.pending_count(), 1)
        self.assertEqual(out_q.dropped_backlog_count, 2)

        # DualBrainRunner._on_voice_io_steer interrupts active VoiceOutput on urgent user voice
        with tempfile.TemporaryDirectory() as td:
            prof = Path(td) / "AgentBridge"
            prof.mkdir(parents=True, exist_ok=True)
            client = cli.PlayerSeatClient(seat=2, profile_dir=prof, state_dir=Path(td) / "state")
            runner = dual.DualBrainRunner(
                client=client,
                fast_brain=_MockFastBrain(),
                slow_brain=_MockSlowBrain(),
                enable_voice=False,
                voice_output=out_q,
            )
            before_int = out_q.interrupt_count
            runner._on_voice_io_steer({"kind": "user_voice", "text": "救我", "duplicate_of_partial": False})
            self.assertEqual(out_q.interrupt_count, before_int + 1)
            self.assertIn("收到: 救我", (prof / "player-thought.txt").read_text(encoding="utf-8"))

        # 6. Qwen3TTSBackend dynamic max_new_tokens & inspect.signature safety
        self.assertEqual(voice_io.Qwen3TTSBackend.compute_max_new_tokens("你好"), 96)
        self.assertEqual(voice_io.Qwen3TTSBackend.compute_max_new_tokens("a" * 50), 256)
        mid_toks = voice_io.Qwen3TTSBackend.compute_max_new_tokens("注意左边精英怪快躲开")
        self.assertGreaterEqual(mid_toks, 96)
        self.assertLessEqual(mid_toks, 256)

        calls_kw: list[dict[str, Any]] = []
        calls_strict: list[dict[str, Any]] = []

        class _FlexModel:
            def generate_voice_design(self, text: str, language: str, instruct: str, non_streaming_mode: bool = False, **kwargs: Any) -> Any:
                calls_kw.append({"text": text, "non_streaming_mode": non_streaming_mode, **kwargs})
                return ([[0.0, 0.1, -0.1]], 24000)

        class _StrictModel:
            def generate_voice_design(self, text: str, language: str, instruct: str) -> Any:
                calls_strict.append({"text": text})
                return ([[0.0, 0.1, -0.1]], 24000)

        fake_torch = types.ModuleType("torch")
        fake_torch.cuda = types.SimpleNamespace(is_available=lambda: False)  # type: ignore[attr-defined]
        saved_torch = sys.modules.get("torch")
        sys.modules["torch"] = fake_torch
        try:
            qb_flex = voice_io.Qwen3TTSBackend()
            qb_flex._model = _FlexModel()
            qb_flex.synthesize("注意左边精英怪快躲开", voice_io.VoiceProfile(seat=2, name="墨渊"))
            self.assertEqual(calls_kw[0]["max_new_tokens"], mid_toks)
            self.assertTrue(calls_kw[0]["non_streaming_mode"])

            qb_strict = voice_io.Qwen3TTSBackend()
            qb_strict._model = _StrictModel()
            qb_strict.synthesize("你好", voice_io.VoiceProfile(seat=2, name="墨渊"))
            self.assertEqual(len(calls_strict), 1)
        finally:
            if saved_torch is None:
                sys.modules.pop("torch", None)
            else:
                sys.modules["torch"] = saved_torch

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

    def test_dual_brain_runner_syncs_human_asr_and_ptt_subtitles_to_party_voice_bus(self) -> None:
        class _RecordingTransport:
            def __init__(self, inner: pvb.PartyTransport) -> None:
                self.inner = inner
                self.endpoint_id = inner.endpoint_id
                self.sent: list[dict[str, Any]] = []
                self.fail_send = False

            def set_receiver(self, fn: Any) -> None:
                self.inner.set_receiver(fn)

            def send(self, event: dict[str, Any]) -> None:
                self.sent.append(dict(event))
                if self.fail_send:
                    raise RuntimeError("http down")
                self.inner.send(event)

            def poll(self) -> int:
                return self.inner.poll()

            def close(self) -> None:
                self.inner.close()

        class _GatedTTS(voice_io.TTSBackend):
            def __init__(self, gate: threading.Event) -> None:
                self.name = "gated_mock"
                self.gate = gate
                self.calls: list[str] = []

            def is_available(self) -> bool:
                return True

            def synthesize(self, text: str, profile: voice_io.VoiceProfile) -> voice_io.SynthesizedAudio:
                self.calls.append(text)
                self.gate.wait(timeout=2.0)
                return voice_io.SynthesizedAudio(
                    audio_bytes=b"\x00\x00" * 160,
                    sample_rate=16000,
                    channels=1,
                    duration_sec=0.01,
                    format="pcm",
                )

        with tempfile.TemporaryDirectory() as td:
            prof = Path(td) / "AgentBridge"
            prof.mkdir(parents=True, exist_ok=True)
            client = cli.PlayerSeatClient(seat=2, profile_dir=prof, state_dir=Path(td) / "state")

            hub = pvb.InMemoryPartyHub()
            tx_raw = hub.connect("agent-s2")
            tx_rec = _RecordingTransport(tx_raw)
            human_rx = hub.connect("human-s1")
            human_bus = pvb.PartyVoiceBus(
                human_rx,
                playback=pvb.PlaybackPolicy(mode="off"),
            )

            tts_gate = threading.Event()
            gated_tts = _GatedTTS(tts_gate)
            null_player = voice_io.NullAudioPlayer()
            voice_out = voice_io.VoiceOutput(backend=gated_tts, player=null_player, auto_start=True)

            runner = dual.DualBrainRunner(
                client=client,
                fast_brain=_MockFastBrain(),
                slow_brain=_MockSlowBrain(),
                enable_voice=False,
                ally_seat=1,
                party_transport=tx_rec,
                voice_output=voice_out,
                voice_pack="bright_companion",
                voice_playback="everyone",
                voice_asr="off",
                cue_player=voice_io.NullAudioPlayer(),
            )
            runner._latest_view = {"allies": [{"seat": 1, "name": "Melinoe"}]}
            runner._start_voice_pipeline()
            try:
                # 1. PTT ON -> interim ("正在收音...", done not set)
                runner._on_ptt_change(True)
                interims_on = [e for e in tx_rec.sent if e.get("type") == pvb.EVENT_INTERIM and not e.get("done")]
                self.assertEqual(len(interims_on), 1, tx_rec.sent)
                self.assertEqual(interims_on[0]["seat"], 1)
                self.assertEqual(interims_on[0]["senderName"], "Melinoe")
                self.assertEqual(interims_on[0]["text"], "正在收音...")
                self.assertIn(1, human_bus.captions)
                self.assertEqual(human_bus.captions[1].text, "正在收音...")

                # PTT OFF -> terminating interim ("", done=True) clears caption
                runner._on_ptt_change(False)
                interims_done = [e for e in tx_rec.sent if e.get("type") == pvb.EVENT_INTERIM and e.get("done")]
                self.assertEqual(len(interims_done), 1, tx_rec.sent)
                self.assertEqual(interims_done[0]["utteranceId"], interims_on[0]["utteranceId"])
                self.assertEqual(interims_done[0]["text"], "")
                self.assertTrue(interims_done[0]["done"])
                lua_done = pvb.to_lua_party_voice(interims_done[0])
                self.assertEqual(lua_done["kind"], "interim")
                self.assertTrue(lua_done.get("done"))
                self.assertNotIn(1, human_bus.captions)

                # 2. PTT ON + user_voice -> done interim + human final (source="voice"), never spoken locally, no loopback SlowBrain trigger
                slow_triggers: list[str] = []
                orig_trigger_slow = runner._trigger_slow

                def _spy_trigger(reason: str, **kw: Any) -> bool:
                    slow_triggers.append(reason)
                    return orig_trigger_slow(reason, **kw)

                runner._trigger_slow = _spy_trigger  # type: ignore[method-assign]
                runner._on_ptt_change(True)
                runner._on_voice_io_steer(
                    {
                        "kind": "user_voice",
                        "text": "右边有个祝福",
                        "utterance_id": "s1-utt001",
                        "duplicate_of_partial": False,
                    }
                )
                self.assertEqual(slow_triggers, ["urgent_voice"])
                self.assertEqual(gated_tts.calls, [], "human ASR line must NEVER be spoken by AI VoiceOutput")
                human_finals = [m for m in human_bus.history if m.seat == 1]
                self.assertEqual(len(human_finals), 1)
                hf = human_finals[0]
                self.assertEqual(hf.source, "voice")
                self.assertEqual(hf.sender_name, "Melinoe")
                self.assertEqual(hf.text, "右边有个祝福")
                self.assertEqual(hf.utterance_id, "s1-utt001")
                self.assertRegex(hf.voice_hash, pvb.HASH_RE)

                # Simulate Authority echo of the exact same human utteranceId returning to agent bus
                self.assertIsNotNone(runner.party_voice_bus)
                assert runner.party_voice_bus is not None
                echo_notice = pvb.AgentNotice(
                    message=hf,
                    agent_seat=2,
                    agent_name="Ink",
                    addressed=False,
                    mentions=(),
                    can_reply=True,
                    history_tail=(hf,),
                )
                runner._on_party_voice_message(echo_notice)
                self.assertEqual(slow_triggers, ["urgent_voice"], "echo must NOT re-trigger SlowBrain")
                self.assertEqual(runner.stats["partyVoiceReceived"], 0)

                # 3. Agent reply posts final (source="agent") to PartyVoiceBus BEFORE async TTS finishes synthesizing
                posted = runner._speak_agent_reply("收到，我先看右边", trigger="urgent_voice")
                self.assertTrue(posted)
                agent_finals = [m for m in human_bus.history if m.seat == 2 and m.source == "agent"]
                self.assertEqual(len(agent_finals), 1, "agent final must hit PartyVoiceBus before TTS gate opens")
                af = agent_finals[0]
                self.assertEqual(af.text, "收到，我先看右边")
                self.assertEqual(af.reply_to, "s1-utt001")
                self.assertEqual(af.depth, 1)

                tts_gate.set()
                deadline = time.monotonic() + 2.0
                while len(null_player.played) < 1 and time.monotonic() < deadline:
                    time.sleep(0.01)
                self.assertGreaterEqual(len(null_player.played), 1)

                # 4. Silent degradation when transport.send fails
                tx_rec.fail_send = True
                runner._on_ptt_change(True)
                runner._on_ptt_change(False)
                runner._on_voice_io_steer({"kind": "user_voice", "text": "继续打", "duplicate_of_partial": False})
                self.assertEqual(slow_triggers[-1], "urgent_voice")
            finally:
                tts_gate.set()
                runner._stop_voice_pipeline()
                human_rx.close()
                tx_rec.close()
                voice_out.close()

    def test_streaming_thought_extractor_and_early_tts_dispatch(self) -> None:
        # 1. Default --voice-tts is "edge" unless overridden by env/CLI
        saved_tts_env = os.environ.pop("H2T_VOICE_TTS", None)
        try:
            args_def = dual.build_arg_parser().parse_args([])
            self.assertEqual(args_def.voice_tts, "edge")
        finally:
            if saved_tts_env is not None:
                os.environ["H2T_VOICE_TTS"] = saved_tts_env

        # 2. StreamingThoughtExtractor handles fences, nested decoys, split escapes, and unicode escapes
        ext = dual.StreamingThoughtExtractor()
        chunks = [
            '```json\n{"meta": {"thought": "decoy"}, ',
            '"thought": "左边\\"快',
            '闪\\"\\n\\u4f6',
            '0好", "combatTactic": ',
            '{"stance": "dodge_first"}}```',
        ]
        results = [ext.feed(c) for c in chunks]
        self.assertEqual(results[0], None)
        self.assertEqual(results[1], None)
        self.assertEqual(results[2], None)
        self.assertEqual(results[3], '左边"快闪"\n你好')
        self.assertEqual(results[4], None)

        # 3. End-to-end SlowBrain chunk streaming triggers TTS & PartyVoiceBus BEFORE ask_json returns, without duplication
        after_thought_gate = threading.Event()

        class _StreamingSlowBrain:
            model_id = "gemini-4-neon-low"
            steer_mode = "session/cancel+preempt"

            def steer_or_cancel(self, new_priority: int, steer_text: str | None = None) -> dict[str, Any]:
                return {"preempted": False, "mode": self.steer_mode}

            def ask_json(
                self,
                prompt: str,
                image_path: Any = None,
                priority: int = 0,
                model_id: str | None = None,
                on_text_chunk: Any = None,
            ) -> dict[str, Any]:
                if on_text_chunk is not None:
                    on_text_chunk('{"thought": "小心左边')
                    on_text_chunk('法阵", ')
                after_thought_gate.wait(timeout=2.0)
                if on_text_chunk is not None:
                    on_text_chunk('"combatTactic": {"stance": "dodge_first"}}')
                return {
                    "ok": True,
                    "data": {
                        "thought": "小心左边法阵",
                        "thoughtStance": "dodge_first",
                        "combatTactic": {"stance": "dodge_first"},
                    },
                    "latencyMs": 120.0,
                    "model": model_id or self.model_id,
                }

        with tempfile.TemporaryDirectory() as td:
            prof = Path(td) / "AgentBridge"
            prof.mkdir(parents=True, exist_ok=True)
            obs = {
                "schema": 1,
                "connection": "joined",
                "seat": 2,
                "tick": 1,
                "room": {"name": "F_Combat01", "inst": 1, "encounterActive": True},
                "hero": {"seat": 2, "x": 100.0, "y": 100.0, "hp": 50, "maxHp": 50, "alive": True},
                "enemies": [{"id": 1, "x": 300.0, "y": 100.0, "hp": 50, "alive": True}],
                "rewards": [],
                "doors": [],
                "modals": {},
            }
            (prof / "player-observe.json").write_text(json.dumps(obs), encoding="utf-8")

            client = cli.PlayerSeatClient(seat=2, profile_dir=prof, state_dir=Path(td) / "state")
            hub = pvb.InMemoryPartyHub()
            tx_agent = hub.connect("agent-s2")
            rx_peer = hub.connect("peer-s1")
            peer_bus = pvb.PartyVoiceBus(rx_peer, playback=pvb.PlaybackPolicy(mode="off"))

            mock_tts = voice_io.MockTTSBackend(duration_sec=0.01)
            null_player = voice_io.NullAudioPlayer()
            vout = voice_io.VoiceOutput(backend=mock_tts, player=null_player, auto_start=True)
            stop_ev = threading.Event()

            runner = dual.DualBrainRunner(
                client=client,
                fast_brain=_MockFastBrain(),
                slow_brain=_StreamingSlowBrain(),
                goal="duration",
                max_seconds=0.0,
                wait_observe_sec=2.0,
                greet_delay_sec=0.0,
                enable_voice=False,
                party_transport=tx_agent,
                voice_output=vout,
                voice_playback="agents_only",
                external_stop=stop_ev,
            )

            t_run = threading.Thread(target=runner.run, daemon=True)
            t_run.start()
            try:
                deadline = time.monotonic() + 3.0
                while len(mock_tts.calls) < 1 and time.monotonic() < deadline:
                    time.sleep(0.01)
                self.assertEqual(len(mock_tts.calls), 1, "TTS must trigger from early stream BEFORE ask_json finishes")
                self.assertEqual(mock_tts.calls[0][0], "小心左边法阵")
                self.assertTrue(any(m.text == "小心左边法阵" for m in peer_bus.history))

                after_thought_gate.set()
                deadline_ok = time.monotonic() + 2.0
                while runner.stats["slowOk"] < 1 and time.monotonic() < deadline_ok:
                    time.sleep(0.01)
                self.assertEqual(runner.stats["slowOk"], 1)
                self.assertEqual(len(mock_tts.calls), 1, "completed turn with identical thought must NOT replay TTS")
                self.assertEqual(sum(1 for m in peer_bus.history if m.text == "小心左边法阵"), 1)
                self.assertEqual(runner.bb.read_plan().get("combatTactic", {}).get("stance"), "dodge_first")
            finally:
                after_thought_gate.set()
                stop_ev.set()
                t_run.join(timeout=3.0)
                rx_peer.close()
                tx_agent.close()
                vout.close()

    def test_agy_brain_session_on_text_chunk_and_exception_isolation(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            sess = agy_client.AgyBrainSession(model_id="gemini-4-neon-low", cwd=Path(td), timeout_sec=5.0)
            out_q: queue.Queue[str | None] = queue.Queue()

            class _FakeStdout:
                def __iter__(self) -> "_FakeStdout":
                    return self

                def __next__(self) -> str:
                    item = out_q.get(timeout=5.0)
                    if item is None:
                        raise StopIteration
                    return item

            class _FakeStdin:
                def write(self, data: str) -> int:
                    req = json.loads(data)
                    if req.get("method") == "session/prompt":
                        rid = req["id"]
                        out_q.put(
                            json.dumps(
                                {
                                    "jsonrpc": "2.0",
                                    "method": "session/update",
                                    "params": {
                                        "update": {
                                            "sessionUpdate": "agent_message_chunk",
                                            "content": {"type": "text", "text": '{"thought": "'},
                                        }
                                    },
                                }
                            )
                            + "\n"
                        )
                        out_q.put(
                            json.dumps(
                                {
                                    "jsonrpc": "2.0",
                                    "method": "session/update",
                                    "params": {
                                        "update": {
                                            "sessionUpdate": "agent_message_chunk",
                                            "content": {"type": "text", "text": '测试中"}'},
                                        }
                                    },
                                }
                            )
                            + "\n"
                        )
                        out_q.put(json.dumps({"jsonrpc": "2.0", "id": rid, "result": {"stopReason": "end_turn"}}) + "\n")
                    return len(data)

                def flush(self) -> None:
                    pass

                def close(self) -> None:
                    out_q.put(None)

            fake_proc = types.SimpleNamespace(
                stdout=_FakeStdout(),
                stdin=_FakeStdin(),
                poll=lambda: None,
                terminate=lambda: out_q.put(None),
                wait=lambda timeout=None: 0,
                kill=lambda: out_q.put(None),
            )
            sess._proc = fake_proc  # type: ignore[assignment]
            sess._session_id = "sess-1"
            sess._current_model_id = sess.model_id
            sess._reader_thread = threading.Thread(
                target=sess._stdout_reader_loop, args=(fake_proc,), daemon=True
            )
            sess._reader_thread.start()

            seen_chunks: list[str] = []

            def _cb(c: str) -> None:
                # Re-entering _state_lock proves callback executes outside lock (no deadlock)
                with sess._state_lock:
                    seen_chunks.append(c)
                if len(seen_chunks) == 1:
                    raise RuntimeError("callback failure must be isolated")

            try:
                res = sess.ask_json("ping", on_text_chunk=_cb)
                self.assertTrue(res["ok"], res)
                self.assertEqual(res["data"]["thought"], "测试中")
                self.assertEqual("".join(seen_chunks), '{"thought": "测试中"}')
            finally:
                out_q.put(None)
                sess._close_process()

    def test_duration_goal_hub_local_uses_autonomous_hub_intent_and_keeps_navigate_hub(self) -> None:
        ms = dual.MotorState()
        prerun_door = {
            "id": 391697,
            "kind": "door",
            "type": "PreRunExit",
            "func": "DeathAreaSwitchRoom",
            "targetMap": "Hub_PreRun",
            "x": 500.0,
            "y": 0.0,
            "dx": 500.0,
            "dy": 0.0,
            "dist": 500.0,
            "useX": 500.0,
            "useY": 0.0,
            "useDx": 500.0,
            "useDy": 0.0,
            "useDist": 500.0,
            "interactable": True,
        }
        # 1. Default empty plan (hubIntent defaults to stay) -> stays idle, ZERO hardcoded following!
        view_main_default = {
            "seat": 2,
            "room": {"name": "Hub_Main", "hubLocal": True},
            "hero": {"seat": 2, "x": 0.0, "y": 0.0, "alive": True},
            "allies": [{"seat": 1, "hubMap": "Hub_PreRun", "sameMap": False}],
            "doors": [prerun_door],
            "modals": {},
        }
        s_default = dual.compute_motor_step(
            view_main_default, {}, {}, ms, now=1.0, navigate_hub=False
        )
        self.assertEqual(s_default["type"], "stop")
        self.assertEqual(s_default["reason"], "hub_intent_stay")

        # 2. SlowBrain sets hubIntent=follow_ally while human is in Hub_PreRun -> nav_point to Hub_PreRun door
        plan_follow = {"hubIntent": {"mode": "follow_ally", "targetSeat": 1}}
        s_follow_door = dual.compute_motor_step(
            view_main_default, plan_follow, {}, ms, now=1.5, navigate_hub=False
        )
        self.assertEqual(s_follow_door["type"], "nav_point")
        self.assertEqual(s_follow_door["reason"], "hub_intent_follow_door_nav")
        self.assertAlmostEqual(s_follow_door["x"], 500.0, places=1)

        # 3. Same map in Hub_PreRun (>260px) with hubIntent=follow_ally -> nav_point toward ally
        escape_door = {
            "id": 420947,
            "kind": "door",
            "func": "UseEscapeDoor",
            "startingBiome": "F",
            "x": 900.0,
            "y": 0.0,
            "dx": 900.0,
            "dy": 0.0,
            "dist": 900.0,
            "interactable": True,
        }
        view_same_far = {
            "seat": 2,
            "room": {"name": "Hub_PreRun", "hubLocal": True},
            "hero": {"seat": 2, "x": 0.0, "y": 0.0, "alive": True},
            "allies": [{"seat": 1, "hubMap": "Hub_PreRun", "sameMap": True, "x": 0.0, "y": 400.0, "dx": 0.0, "dy": 400.0, "dist": 400.0}],
            "doors": [escape_door],
            "modals": {},
        }
        s_comp = dual.compute_motor_step(
            view_same_far, plan_follow, {}, ms, now=2.0, navigate_hub=False
        )
        self.assertEqual(s_comp["type"], "nav_point")
        self.assertEqual(s_comp["reason"], "hub_intent_follow_ally_nav")
        self.assertGreater(s_comp["y"], 300.0)

        # 4. Same map close (<=165px) with hubIntent=follow_ally -> stops beside teammate
        view_same_near = {
            "seat": 2,
            "room": {"name": "Hub_PreRun", "hubLocal": True},
            "hero": {"seat": 2, "x": 0.0, "y": 280.0, "alive": True},
            "allies": [{"seat": 1, "hubMap": "Hub_PreRun", "sameMap": True, "x": 0.0, "y": 400.0, "dx": 0.0, "dy": 120.0, "dist": 120.0}],
            "doors": [escape_door],
            "modals": {},
        }
        s_idle = dual.compute_motor_step(
            view_same_near, plan_follow, {}, ms, now=3.0, navigate_hub=False
        )
        self.assertEqual(s_idle["type"], "stop")
        self.assertEqual(s_idle["reason"], "hub_intent_follow_ally_idle")

        # 5. navigate_hub=True (--goal hub_to_first_combat_and_boon) preserves EscapeDoor run via nav_point
        view_wait_main = {
            "seat": 2,
            "room": {"name": "Hub_PreRun", "hubLocal": True},
            "hero": {"seat": 2, "x": 0.0, "y": 0.0, "alive": True},
            "allies": [{"seat": 1, "hubMap": "Hub_Main", "sameMap": False}],
            "doors": [escape_door],
            "modals": {},
        }
        s_auto = dual.compute_motor_step(
            view_wait_main, {}, {}, dual.MotorState(), now=5.0, navigate_hub=True
        )
        self.assertEqual(s_auto["type"], "nav_point")
        self.assertEqual(s_auto["reason"], "hub_run_to_escape_nav")
        self.assertAlmostEqual(s_auto["x"], 900.0, places=1)

        # 6. SlowBrain autonomously chooses hubIntent=goto_target (e.g. responding to gather_wait)
        escape_door_live = {
            "id": 420947,
            "kind": "door",
            "func": "UseEscapeDoor",
            "startingBiome": "F",
            "x": 4822.9,
            "y": 6888.8,
            "useX": 4722.9,
            "useY": 7058.8,
            "interactable": True,
        }
        view_gather_door = {
            "seat": 1,
            "room": {"name": "Hub_PreRun", "hubLocal": True},
            "hero": {"seat": 1, "x": 4520.0, "y": 6920.0, "alive": True},
            "allies": [{"seat": 2, "hubMap": "Hub_PreRun", "sameMap": True, "x": 4700.0, "y": 7060.0, "dx": 180.0, "dy": 140.0, "dist": 228.0}],
            "doors": [escape_door_live],
            "modals": {},
        }
        plan_goto = {"hubIntent": {"mode": "goto_target", "targetId": 420947}}
        s_gather = dual.compute_motor_step(
            view_gather_door, plan_goto, {}, dual.MotorState(), now=6.0, navigate_hub=False
        )
        self.assertEqual(s_gather["type"], "nav_point")
        self.assertEqual(s_gather["reason"], "hub_intent_goto_target_nav")
        self.assertAlmostEqual(s_gather["x"], 4722.9, places=1)
        self.assertAlmostEqual(s_gather["y"], 7058.8, places=1)

        view_gathered = {
            "seat": 1,
            "room": {"name": "Hub_PreRun", "hubLocal": True},
            "hero": {"seat": 1, "x": 4700.0, "y": 7060.0, "alive": True},
            "allies": [{"seat": 2, "hubMap": "Hub_PreRun", "sameMap": True, "x": 4720.0, "y": 7050.0, "dx": 20.0, "dy": -10.0, "dist": 22.0}],
            "doors": [escape_door_live],
            "modals": {},
        }
        s_gathered = dual.compute_motor_step(
            view_gathered, plan_goto, {}, dual.MotorState(), now=7.0, navigate_hub=False
        )
        self.assertEqual(s_gathered["type"], "stop")
        self.assertEqual(s_gathered["reason"], "hub_intent_arrived")

    def test_ptt_mode_partial_voice_does_not_double_trigger_slow_brain(self) -> None:
        from types import SimpleNamespace

        triggered: list[str] = []
        interrupted: list[str] = []
        fake_runner = SimpleNamespace(
            voice_trigger_mode="ptt",
            _last_partial_steer_at=0.0,
            _voice_lock=threading.Lock(),
            _last_voice_query_text="",
            stats={"voiceSegmentsSeen": 0},
            party_voice_bus=None,
            voice_output=SimpleNamespace(interrupt=lambda reason="": interrupted.append(reason)),
            _log=lambda msg: None,
            _show_thought=lambda *a, **kw: "",
            _capture_voice_frame_if_needed=lambda text, reason="urgent_voice": None,
            _trigger_slow=lambda trig, **kw: triggered.append(trig),
        )
        dual.DualBrainRunner._on_voice_io_steer(
            fake_runner, {"kind": "user_voice_partial", "text": "你现在在什么"}
        )
        self.assertEqual(interrupted, ["user_voice_partial"])
        self.assertEqual(triggered, [], "PTT mode must not fire SlowBrain on partial transcript")

        # PTT final transcript MUST still trigger SlowBrain even when duplicate_of_partial=True
        dual.DualBrainRunner._on_voice_io_steer(
            fake_runner, {"kind": "user_voice", "text": "你现在在什么", "duplicate_of_partial": True}
        )
        self.assertEqual(triggered, ["urgent_voice"], "PTT final must trigger SlowBrain even on duplicate_of_partial")

        triggered.clear()
        fake_runner.voice_trigger_mode = "vad"
        fake_runner._last_partial_steer_at = 0.0
        dual.DualBrainRunner._on_voice_io_steer(
            fake_runner, {"kind": "user_voice_partial", "text": "快过来集合"}
        )
        self.assertEqual(triggered, ["urgent_voice"], "VAD mode keeps low-latency partial steer")
        dual.DualBrainRunner._on_voice_io_steer(
            fake_runner, {"kind": "user_voice", "text": "快过来集合", "duplicate_of_partial": True}
        )
        self.assertEqual(triggered, ["urgent_voice"], "VAD duplicate final should not double-trigger SlowBrain")

    def test_dungeon_cleared_room_nav_intent_and_hub_intent_use_static_astar_to_offscreen_door(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            grid_file = Path(td) / "nav-grid-F_Opening01.json"
            # 28x11 grid (cellSize=80, x=0..2240, y=0..880):
            # Hero at (200, 440); wall pillar at x=8..9, y=2..8; unlocked exit door 560571 at (2100, 440) -> 1900px away!
            rows = []
            for gy in range(11):
                line = []
                for gx in range(28):
                    if gx in (0, 27) or gy in (0, 10):
                        line.append("#")
                    elif 8 <= gx <= 9 and 2 <= gy <= 8:
                        line.append("#")
                    else:
                        line.append(".")
                rows.append("".join(line))
            grid_file.write_text(json.dumps({
                "schema": 1,
                "room": "F_Opening01",
                "cellSize": 80,
                "minGx": 0,
                "minGy": 0,
                "cols": 28,
                "rows": 11,
                "walkable": sum(r.count(".") for r in rows),
                "blocked": sum(r.count("#") for r in rows),
                "grid": "\n".join(rows),
            }), encoding="utf-8")

            raw_obs = {
                "schema": 1,
                "connection": "joined",
                "seat": 1,
                "room": {
                    "name": "F_Opening01",
                    "inst": 1,
                    "hubLocal": False,
                    "encounterActive": False,
                    "encounterDone": True,
                    "exitsUnlocked": True,
                    "navGridPath": str(grid_file),
                },
                "viewport": {"centerX": 200.0, "centerY": 440.0, "halfW": 1050.0, "halfH": 650.0},
                "hero": {"seat": 1, "x": 200.0, "y": 440.0, "alive": True, "inputAllowed": True},
                "allies": [{"seat": 2, "x": 2020.0, "y": 440.0, "alive": True}],
                "enemies": [],
                "doors": [
                    {
                        "id": 560571,
                        "key": "door:560571",
                        "type": "RoomExitDoor",
                        "sub": "door",
                        "state": "unlocked",
                        "x": 2100.0,
                        "y": 440.0,
                        "interactable": True,
                    }
                ],
                "interactables": [
                    {
                        "id": 560571,
                        "key": "door:560571",
                        "kind": "door",
                        "type": "RoomExitDoor",
                        "sub": "door",
                        "state": "unlocked",
                        "x": 2100.0,
                        "y": 440.0,
                        "interactable": True,
                    }
                ],
                "modals": {},
            }
            view = cli.build_player_view(raw_obs)
            self.assertEqual([d["id"] for d in view["doors"]], [560571])

            # 1. hubIntent goto_target -> door 560571 loads static A* grid & emits nav_point subgoal around pillar
            ms1 = dual.MotorState()
            step_goto = dual.compute_motor_step(
                view,
                {"hubIntent": {"mode": "goto_target", "targetId": 560571}},
                {},
                ms1,
                now=10.0,
            )
            self.assertTrue(ms1.avoider.static_loaded)
            self.assertEqual(step_goto["type"], "nav_point")
            self.assertEqual(step_goto["reason"], "hub_intent_goto_target_nav")
            self.assertTrue(step_goto["continueToGoal"])
            self.assertGreater(ms1.avoider.last_astar_path_len, 4)
            self.assertGreater(abs(step_goto["y"] - 440.0), 40.0, f"Expected A* subgoal detour around pillar, got {step_goto}")

            # 2. navIntent alias follow_ally in cleared dungeon room also routes via static A* nav_point
            ms2 = dual.MotorState()
            step_follow = dual.compute_motor_step(
                view,
                {"navIntent": {"mode": "follow_ally", "targetSeat": 2}},
                {},
                ms2,
                now=11.0,
            )
            self.assertTrue(ms2.avoider.static_loaded)
            self.assertEqual(step_follow["type"], "nav_point")
            self.assertEqual(step_follow["reason"], "hub_intent_follow_ally_nav")
            self.assertTrue(step_follow["continueToGoal"])
            self.assertGreater(abs(step_follow["y"] - 440.0), 40.0, f"Expected A* subgoal detour following ally, got {step_follow}")

            # 3. Default empty plan in cleared dungeon room still stays idle without blocking rewards/explore
            ms3 = dual.MotorState()
            step_idle = dual.compute_motor_step(view, {}, {}, ms3, now=12.0)
            self.assertEqual(step_idle["type"], "stop")
            self.assertEqual(step_idle["reason"], "idle")

            # 4. apply_slow_decision normalizes navIntent alias into plan['hubIntent']
            bb = cli.Blackboard(Path(td) / "plan.json")
            updated = dual.apply_slow_decision(
                bb,
                {"navIntent": {"mode": "goto_target", "targetId": 560571, "reason": "去出口门"}},
                view,
                trigger="voice_command",
            )
            self.assertEqual(updated["hubIntent"]["mode"], "goto_target")
            self.assertEqual(updated["hubIntent"]["targetId"], 560571)
            self.assertEqual(updated["hubIntent"]["room"], "F_Opening01")

    def test_duration_goal_hero_down_stays_alive_triggers_hero_down_and_resumes_on_revive(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            prof = Path(td) / "AgentBridge"
            prof.mkdir(parents=True, exist_ok=True)
            state_dir = Path(td) / "state"

            def _write_obs(*, room: str, hub_local: bool, alive: bool, enemies: list[dict[str, Any]], allies: list[dict[str, Any]]) -> None:
                payload = {
                    "schema": 1,
                    "connection": "joined",
                    "seat": 2,
                    "tick": 10,
                    "room": {"name": room, "hubLocal": hub_local, "encounterActive": bool(enemies), "inst": 1},
                    "hero": {"seat": 2, "x": 100.0, "y": 100.0, "hp": 50 if alive else 0, "maxHp": 50, "alive": alive, "inputAllowed": alive},
                    "enemies": enemies,
                    "allies": allies,
                    "modals": {},
                    "events": [],
                }
                (prof / "player-observe.json").write_text(json.dumps(payload), encoding="utf-8")

            _write_obs(
                room="F_Combat01",
                hub_local=False,
                alive=True,
                enemies=[{"key": "e1", "id": 1, "type": "Wretch", "x": 300.0, "y": 100.0, "hp": 40, "maxHp": 40, "alive": True}],
                allies=[{"seat": 1, "x": 150.0, "y": 100.0, "alive": True}],
            )

            slow_triggers: list[str] = []

            class _SlowMock:
                model_id = "mock-slow"
                steer_mode = "mock"

                def ask_json(self, prompt_text: str, **kw: Any) -> dict[str, Any]:
                    for line in prompt_text.splitlines():
                        if line.startswith("=== 触发:"):
                            slow_triggers.append(line)
                    return {"ok": True, "data": {"thought": "我倒下了，你小心点！", "thoughtStance": "dodge_first"}}

                def steer_or_cancel(self, *a: Any, **kw: Any) -> dict[str, Any]:
                    return {"preempted": False, "mode": "mock"}

                def close(self) -> None:
                    pass

            class _FastMock:
                model_id = "mock-fast"

                def ask_json(self, *a: Any, **kw: Any) -> dict[str, Any]:
                    return {"ok": True, "data": {"tool": "arrived", "reason": "ok"}}

                def steer_or_cancel(self, *a: Any, **kw: Any) -> dict[str, Any]:
                    return {"preempted": False, "mode": "mock"}

                def close(self) -> None:
                    pass

            client = cli.PlayerSeatClient(seat=0, profile_dir=prof, state_dir=state_dir)
            client.nav_point = lambda x, y, r=115.0, timeout=0.65, continue_to_goal=False: {"ok": True}  # type: ignore[method-assign]
            client.nav_stop = lambda timeout=0.5: {"ok": True}  # type: ignore[method-assign]
            stop_ev = threading.Event()
            runner = dual.DualBrainRunner(
                client=client,
                fast_brain=_FastMock(),
                slow_brain=_SlowMock(),
                goal="duration",
                max_seconds=0.0,
                enable_voice=False,
                greet_delay_sec=0.0,
                external_stop=stop_ev,
            )

            def _scenario() -> None:
                deadline = time.monotonic() + 2.0
                while time.monotonic() < deadline and not runner.stats.get("sawCombat"):
                    time.sleep(0.03)
                # Hero goes down during combat: runner MUST NOT exit!
                _write_obs(
                    room="F_Combat01",
                    hub_local=False,
                    alive=False,
                    enemies=[{"key": "e1", "id": 1, "type": "Wretch", "x": 300.0, "y": 100.0, "hp": 40, "maxHp": 40, "alive": True}],
                    allies=[{"seat": 1, "x": 150.0, "y": 100.0, "alive": True}],
                )
                deadline2 = time.monotonic() + 2.0
                while time.monotonic() < deadline2 and not any("hero_down" in t for t in slow_triggers):
                    time.sleep(0.03)
                time.sleep(0.25)
                self.assertFalse(stop_ev.is_set(), "Runner must remain alive while hero is down in duration/infinite mode")

                # Revived in Hub_Main -> control resumes cleanly
                _write_obs(
                    room="Hub_Main",
                    hub_local=True,
                    alive=True,
                    enemies=[],
                    allies=[{"seat": 1, "hubMap": "Hub_Main", "sameMap": True, "x": 450.0, "y": 100.0, "alive": True}],
                )
                runner.bb.write_plan({"hubIntent": {"mode": "follow_ally", "targetSeat": 1}}, source="test")
                navs_before = runner.stats["navCommandsSent"]
                deadline3 = time.monotonic() + 2.0
                while time.monotonic() < deadline3 and runner.stats["navCommandsSent"] <= navs_before:
                    time.sleep(0.03)
                stop_ev.set()

            th = threading.Thread(target=_scenario, daemon=True)
            th.start()
            summary = runner.run()
            th.join(timeout=2.0)

            self.assertNotEqual(summary["stopReason"], "hero_died")
            self.assertEqual(summary["stopReason"], "external_stop")
            self.assertEqual(sum(1 for t in slow_triggers if "hero_down" in t), 1)
            self.assertGreaterEqual(summary["padCommandsSent"], 1)
            self.assertGreaterEqual(summary["navCommandsSent"], 1)

    def test_hub_prerun_direct_engine_nav_bypasses_intermediate_subgoal_when_back_door_behind(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            prof = Path(td) / "AgentBridge"
            prof.mkdir(parents=True, exist_ok=True)
            state_dir = Path(td) / "state"
            obs: dict[str, Any] = {
                "schema": 1,
                "connection": "joined",
                "seat": 1,
                "tick": 10,
                "room": {"name": "Hub_PreRun", "inst": 1, "hubLocal": True, "encounterActive": False},
                "hero": {
                    "seat": 1,
                    "x": 2313.0,
                    "y": 4926.0,
                    "hp": 30,
                    "maxHp": 30,
                    "alive": True,
                    "inputAllowed": True,
                    "navMoving": True,
                },
                "inputControl": {"operable": True, "moveAllowed": True},
                "enemies": [],
                "rewards": [],
                "doors": [
                    {
                        "id": 421119,
                        "name": "CrossroadsBackDoor",
                        "autoActivate": True,
                        "interactable": True,
                        "x": 2424.0,
                        "y": 4660.0,
                        "useX": 2424.0,
                        "useY": 4660.0,
                    },
                    {
                        "id": 420947,
                        "name": "UnderworldExitDoor",
                        "autoActivate": True,
                        "interactable": True,
                        "x": 4778.0,
                        "y": 6814.0,
                        "useX": 4760.0,
                        "useY": 6920.0,
                    },
                ],
                "modals": {},
            }
            (prof / "player-observe.json").write_text(json.dumps(obs), encoding="utf-8")

            client = cli.PlayerSeatClient(seat=1, profile_dir=prof, state_dir=state_dir)
            nav_calls: list[tuple[float, float, float, bool]] = []

            def _mock_nav_point(
                gx: float, gy: float, reach: float = 95.0, *, timeout: float = 0.8, continue_to_goal: bool = False
            ) -> dict[str, Any]:
                nav_calls.append((round(gx, 1), round(gy, 1), round(reach, 1), bool(continue_to_goal)))
                obs["hero"]["x"] = 4755.0
                obs["hero"]["y"] = 6915.0
                obs["hero"]["navMoving"] = False
                (prof / "player-observe.json").write_text(json.dumps(obs), encoding="utf-8")
                return {"ok": True}

            client.nav_point = _mock_nav_point  # type: ignore[method-assign]
            client.nav_stop = lambda timeout=0.6: {"ok": True}  # type: ignore[method-assign]
            client.stop = lambda: {"ok": True}  # type: ignore[method-assign]

            res = client.navigate_to(target_id=420947, reach=130.0, timeout=2.0)
            self.assertTrue(res.get("ok"), res)
            self.assertEqual(len(nav_calls), 1, nav_calls)
            self.assertEqual(nav_calls[0][0], 4760.0)
            self.assertEqual(nav_calls[0][1], 6920.0)
            self.assertFalse(nav_calls[0][3], "Hub_PreRun must issue final full-map C++ nav goal without intermediate waypoints")


if __name__ == "__main__":
    unittest.main()
