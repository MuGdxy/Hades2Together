"""Offline unit tests for configurable perception, agent tools, hubIntent & dual-channel vision."""

from __future__ import annotations

import io
import json
import os
import sys
import tempfile
import threading
import time
import unittest
from contextlib import redirect_stdout
from pathlib import Path
from typing import Any
from unittest import mock

ROOT = Path(__file__).resolve().parent.parent
PLAYER_DIR = ROOT / "tools" / "player"
if str(PLAYER_DIR) not in sys.path:
    sys.path.insert(0, str(PLAYER_DIR))

import agent_config  # noqa: E402
import agent_tools  # noqa: E402
import cli  # noqa: E402
import navigator  # noqa: E402
import run_dual_brain as dual  # noqa: E402
import vision_controller as vc  # noqa: E402
import window_capture  # noqa: E402


def _make_fake_png(path: Path, max_width: int = 640) -> dict[str, Any]:
    path.parent.mkdir(parents=True, exist_ok=True)
    png = window_capture.encode_png_rgb(2, 2, bytes([255, 0, 0, 0, 255, 0, 0, 0, 255, 255, 255, 255]))
    path.write_bytes(png)
    return {
        "ok": True,
        "path": str(path.resolve()),
        "width": 2,
        "height": 2,
        "sourceWidth": 1280,
        "sourceHeight": 720,
        "bytes": len(png),
        "meanLuma": 128.0,
        "litShare": 1.0,
    }


class TestAgentConfig(unittest.TestCase):
    def test_layered_loading_env_json_cli_and_clamping(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            cfg_path = Path(td) / "agent.json"
            cfg_path.write_text(
                json.dumps({
                    "vision": {
                        "capture_interval_sec": 3.5,
                        "push_interval_sec": 6.0,
                        "voice_vision_mode": "always",
                        "screenshot_max_width": 800,
                    },
                    "hub": {
                        "follow_resume_dist_px": 300.0,
                        "goto_arrive_dist_px": 150.0,
                    },
                    "perception": {
                        "near_interactable_dist_px": 420.0,
                        "max_prompt_interactables": 12,
                    },
                }),
                encoding="utf-8",
            )
            env = {
                "H2T_AGENT_CONFIG": str(cfg_path),
                "H2T_VISION_CAPTURE_SEC": "0.001",  # clamped to min 0.05
                "H2T_VISION_MAX_SEC": "9.0",
                "H2T_VISION_PUSH_SEC": "25.0",      # clamped to max 9.0
                "H2T_VISION_VOICE_MODE": "auto",
                "H2T_HUB_EXPLORE_MAG": "1.5",       # clamped to 1.0
                "H2T_PERCEPTION_MAX_ALLY_TRAITS": "5",
            }
            cfg = agent_config.load_agent_runtime_config(
                env=env,
                cli_overrides={"goto_slow_mag": 0.44},
            )
            self.assertEqual(cfg.vision.capture_interval_sec, 0.05)
            self.assertEqual(cfg.vision.max_push_interval_sec, 9.0)
            self.assertEqual(cfg.vision.push_interval_sec, 9.0)
            self.assertEqual(cfg.vision.voice_vision_mode, "auto")
            self.assertEqual(cfg.vision.screenshot_max_width, 800)
            self.assertEqual(cfg.hub.follow_resume_dist_px, 300.0)
            self.assertEqual(cfg.hub.goto_arrive_dist_px, 150.0)
            self.assertEqual(cfg.hub.goto_slow_mag, 0.44)
            self.assertEqual(cfg.hub.explore_step_mag, 1.0)
            self.assertEqual(cfg.perception.near_interactable_dist_px, 420.0)
            self.assertEqual(cfg.perception.max_prompt_interactables, 12)
            self.assertEqual(cfg.perception.max_prompt_ally_traits, 5)


class TestWindowPidPriority(unittest.TestCase):
    def test_find_guest_window_prefers_env_pid_then_ai_guest_pid_then_guest_pid(self) -> None:
        if os.name != "nt":
            self.skipTest("Win32 PID lookup only active on Windows")
        with tempfile.TemporaryDirectory() as td:
            bridge_dir = Path(td) / "AgentBridge"
            bridge_dir.mkdir(parents=True, exist_ok=True)
            (bridge_dir / "ai-guest.pid").write_text("2002\n", encoding="utf-8")
            pkg_dir = Path(td) / "package"
            pkg_dir.mkdir(parents=True, exist_ok=True)
            (pkg_dir / "guest2.pid").write_text("3003\n", encoding="utf-8")

            def _fake_list(pid: int) -> list[tuple[int, str]]:
                return {
                    1001: [(101, "Hades II")],
                    2002: [(202, "Hades II")],
                    3003: [(303, "Hades II [run-guest2]")],
                }.get(pid, [])

            with mock.patch.object(window_capture, "_list_windows_for_pid", side_effect=_fake_list):
                hwnd1, title1 = window_capture.find_guest_window(
                    pkg_dir,
                    2,
                    bridge_dir=bridge_dir,
                    env={"H2T_OWN_GAME_PID": "1001"},
                )
                self.assertEqual((hwnd1, title1), (101, "Hades II"))

                hwnd2, title2 = window_capture.find_guest_window(
                    pkg_dir,
                    2,
                    bridge_dir=bridge_dir,
                    env={},
                )
                self.assertEqual((hwnd2, title2), (202, "Hades II"))

                (bridge_dir / "ai-guest.pid").unlink()
                hwnd3, title3 = window_capture.find_guest_window(
                    pkg_dir,
                    2,
                    bridge_dir=bridge_dir,
                    env={},
                )
                self.assertEqual((hwnd3, title3), (303, "Hades II [run-guest2]"))

                # PlayerSeatClient in profile_dir mode resolves ai-guest.pid cleanly
                (bridge_dir / "ai-guest.pid").write_text("2002\n", encoding="utf-8")
                client = cli.PlayerSeatClient(seat=0, profile_dir=bridge_dir, state_dir=Path(td) / "st")
                resolved_hwnd, resolved_title, err = client._resolve_own_window()
                self.assertIsNone(err)
                self.assertEqual((resolved_hwnd, resolved_title), (202, "Hades II"))


class TestAgentToolsAndCliFormatting(unittest.TestCase):
    def _sample_raw_observe(self) -> dict[str, Any]:
        return {
            "schema": 1,
            "connection": "joined",
            "seat": 2,
            "tick": 88,
            "room": {"name": "Hub_Main", "hubLocal": True, "inst": 1},
            "hero": {
                "seat": 2,
                "name": "墨渊",
                "x": 100.0,
                "y": 100.0,
                "facing": 0.0,
                "hp": 45,
                "maxHp": 50,
                "mana": 50,
                "maxMana": 50,
                "lastStands": 1,
                "weapon": "WeaponStaffSwing",
                "weaponDisplayName": "巫师法杖",
                "alive": True,
            },
            "allies": [
                {
                    "seat": 1,
                    "key": "peer:1",
                    "id": 9001,
                    "name": "阿岚",
                    "x": 380.0,
                    "y": 100.0,
                    "facing": 180.0,
                    "moving": True,
                    "speed": 310.0,
                    "moveDir": "E",
                    "vx": 310.0,
                    "vy": 0.0,
                    "hp": 40,
                    "maxHp": 50,
                    "mana": 30,
                    "maxMana": 50,
                    "lastStands": 2,
                    "alive": True,
                    "busy": False,
                    "blocked": None,
                    "moveBlocked": False,
                    "action": {"weapon": "WeaponAxe", "phase": "idle"},
                    "weapon": "WeaponAxe",
                    "weaponDisplayName": "月神巨斧",
                    "traits": [{"name": "ZeusWeaponBoon", "displayName": "天堂打击"}],
                    "costume": "Default",
                    "hubMap": "Hub_Main",
                    "sameMap": True,
                    "nearInteractable": {
                        "id": 501,
                        "kind": "npc",
                        "type": "NPC_Hecate_01",
                        "displayName": "赫卡忒",
                        "useText": "交谈",
                        "statusIcon": "!",
                        "hasAlert": True,
                        "dist": 45.0,
                    },
                }
            ],
            "interactables": [
                {
                    "id": 501,
                    "key": "npc:501",
                    "kind": "npc",
                    "type": "NPC_Hecate_01",
                    "displayName": "赫卡忒",
                    "useText": "交谈",
                    "x": 420.0,
                    "y": 100.0,
                    "interactDistance": 200.0,
                    "interactable": True,
                    "state": "ready",
                    "statusIcon": "!",
                    "hasAlert": True,
                    "canTalk": True,
                    "canGift": False,
                },
                {
                    "id": 601,
                    "key": "weapon:601",
                    "kind": "weapon",
                    "type": "WeaponDagger",
                    "displayName": "姐妹双刃",
                    "useText": "装备",
                    "x": 220.0,
                    "y": 100.0,
                    "interactDistance": 180.0,
                    "interactable": True,
                    "state": "unlocked",
                    "statusIcon": None,
                    "hasAlert": False,
                },
                {
                    "id": 391697,
                    "key": "door:391697",
                    "kind": "door",
                    "type": "PreRunExit",
                    "displayName": "备战区入口",
                    "useText": "前往备战区",
                    "func": "DeathAreaSwitchRoom",
                    "targetMap": "Hub_PreRun",
                    "x": 2400.0,
                    "y": 100.0,
                    "interactDistance": 250.0,
                    "interactable": True,
                    "state": "unlocked",
                    "hasAlert": False,
                },
            ],
            "modals": {
                "gather": {"id": 420947, "by": 1, "npc": "UseEscapeDoor", "name": "冥界之门", "wait": True}
            },
        }

    def test_inspect_tools_and_cli_subcommands(self) -> None:
        raw = self._sample_raw_observe()
        view = cli.build_player_view(raw)
        # Backward compatibility: view["interactables"] stays a tiered dict, while allInteractables holds full list
        self.assertIsInstance(view["interactables"], dict)
        self.assertIn("inReach", view["interactables"])
        self.assertEqual(len(view["allInteractables"]), 3)

        ally_res = agent_tools.inspect_ally_state(view, seat=1)
        self.assertTrue(ally_res["ok"])
        self.assertEqual(ally_res["count"], 1)
        ally = ally_res["allies"][0]
        self.assertEqual(ally["name"], "阿岚")
        self.assertTrue(ally["moving"])
        self.assertEqual(ally["weaponDisplayName"], "月神巨斧")
        self.assertEqual(ally["nearInteractable"]["displayName"], "赫卡忒")
        self.assertTrue(ally["nearInteractable"]["hasAlert"])

        inter_alert = agent_tools.inspect_interactables(view, kind="npc", alert_only=True, near_seat=1)
        self.assertEqual(inter_alert["total"], 1)
        self.assertEqual(inter_alert["items"][0]["displayName"], "赫卡忒")
        self.assertEqual(inter_alert["items"][0]["allyDists"]["1"], 40.0)

        # Fallback nearInteractable derivation on legacy observe
        legacy_view = cli.build_player_view({
            "seat": 2,
            "room": {"name": "Hub_Main", "hubLocal": True},
            "hero": {"seat": 2, "x": 0.0, "y": 0.0, "alive": True},
            "allies": [{"seat": 1, "x": 380.0, "y": 100.0, "speed": 20.0}],
            "npcs": [{"id": 501, "type": "NPC_Hecate_01", "displayName": "赫卡忒", "x": 410.0, "y": 100.0}],
        })
        legacy_ally = agent_tools.inspect_ally_state(legacy_view)["allies"][0]
        self.assertTrue(legacy_ally["moving"])
        self.assertEqual(legacy_ally["nearInteractable"]["id"], 501)

        txt = cli.format_observe_text(view)
        self.assertIn("月神巨斧", txt)
        self.assertIn("赫卡忒[!]", txt)
        self.assertIn("MODAL GATHER:", txt)
        self.assertIn("姐妹双刃", txt)

        # CLI subcommands `ally-state` and `interactables`
        with tempfile.TemporaryDirectory() as td:
            prof = Path(td) / "AgentBridge"
            prof.mkdir(parents=True, exist_ok=True)
            (prof / "player-observe.json").write_text(json.dumps(raw), encoding="utf-8")

            buf_a = io.StringIO()
            with redirect_stdout(buf_a):
                rc_a = cli.main(["--seat", "0", "--profile-dir", str(prof), "--state-dir", td, "ally-state", "--ally-seat", "1"])
            self.assertEqual(rc_a, 0)
            parsed_a = json.loads(buf_a.getvalue())
            self.assertEqual(parsed_a["allies"][0]["name"], "阿岚")

            buf_i = io.StringIO()
            with redirect_stdout(buf_i):
                rc_i = cli.main(["--seat", "0", "--profile-dir", str(prof), "--state-dir", td, "interactables", "--alert-only"])
            self.assertEqual(rc_i, 0)
            parsed_i = json.loads(buf_i.getvalue())
            self.assertEqual(parsed_i["total"], 1)
            self.assertEqual(parsed_i["items"][0]["id"], 501)

        # set_hub_intent validation
        plan: dict[str, Any] = {}
        ok_hi = agent_tools.set_hub_intent(plan, "goto_target", target_id=501, target_name="赫卡忒", reason="打招呼")
        self.assertTrue(ok_hi["ok"])
        self.assertEqual(plan["hubIntent"]["mode"], "goto_target")
        bad_hi = agent_tools.set_hub_intent(plan, "invalid_mode")
        self.assertFalse(bad_hi["ok"])


class TestVisionController(unittest.TestCase):
    def test_background_capture_rotation_fresh_reuse_push_and_self_tuning(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            shot_dir = Path(td) / "shots"
            fake_clock = [100.0]
            captures: list[str] = []

            def _cap(out_path: Path, max_w: int) -> dict[str, Any]:
                captures.append(out_path.name)
                return _make_fake_png(out_path, max_w)

            vcfg = agent_config.VisionConfig(
                enabled=True,
                capture_interval_sec=0.05,
                min_capture_interval_sec=0.05,
                max_capture_interval_sec=10.0,
                push_interval_sec=4.0,
                min_push_interval_sec=1.0,
                max_push_interval_sec=10.0,
                fresh_frame_max_age_sec=1.5,
                max_cached_frames=3,
            )
            ctrl = vc.VisionController(
                config=vcfg,
                screenshot_dir=shot_dir,
                capture_fn=_cap,
                clock_fn=lambda: fake_clock[0],
            )
            # 1. Capture 5 frames -> rotation keeps at most 3 PNGs on disk
            for i in range(5):
                fake_clock[0] += 0.2
                res = ctrl.capture_now(reason=f"step{i}")
                self.assertTrue(res["ok"])
            png_files = list(shot_dir.glob("*.png"))
            self.assertEqual(len(png_files), 3)

            # 2. Fresh frame reuse (0ms delay, no extra capture) when age <= fresh_frame_max_age_sec
            before_count = len(captures)
            fake_clock[0] += 0.5
            reused = ctrl.get_fresh_frame(force_capture=False)
            self.assertTrue(reused["ok"])
            self.assertTrue(reused["reused"])
            self.assertEqual(len(captures), before_count)

            # 3. Stale frame triggers new capture
            fake_clock[0] += 2.0
            refreshed = ctrl.get_fresh_frame(force_capture=False)
            self.assertTrue(refreshed["ok"])
            self.assertFalse(refreshed["reused"])
            self.assertEqual(len(captures), before_count + 1)

            # 4. Periodic push cadence
            self.assertFalse(ctrl.should_push_periodic(103.0))
            self.assertTrue(ctrl.should_push_periodic(106.0))
            ctrl.mark_pushed(106.0)
            self.assertFalse(ctrl.should_push_periodic(109.0))
            self.assertTrue(ctrl.should_push_periodic(110.5))

            # 5. Self-tuning clamps to bounds
            tune = agent_tools.set_vision_cadence(
                ctrl,
                capture_interval_sec=0.001,  # clamped to 0.05
                push_interval_sec=99.0,      # clamped to 10.0
                capture_now=True,
                reason="细看Npc对话",
            )
            self.assertTrue(tune["ok"])
            self.assertEqual(ctrl.config.capture_interval_sec, 0.05)
            self.assertEqual(ctrl.config.push_interval_sec, 10.0)
            self.assertTrue(tune["captured"]["ok"])
            self.assertEqual(ctrl.status_dict()["lastTuneReason"], "细看Npc对话")

            # 6. Background thread captures and stops cleanly
            real_ctrl = vc.VisionController(
                config=agent_config.VisionConfig(capture_interval_sec=0.05, max_cached_frames=3),
                screenshot_dir=shot_dir / "bg",
                capture_fn=_cap,
            )
            real_ctrl.start()
            deadline = time.monotonic() + 1.5
            while time.monotonic() < deadline and real_ctrl.status_dict()["captureCount"] < 2:
                time.sleep(0.02)
            real_ctrl.stop()
            self.assertGreaterEqual(real_ctrl.status_dict()["captureCount"], 2)
            self.assertLessEqual(len(list((shot_dir / "bg").glob("*.png"))), 3)


class TestDualBrainAutonomyAndVisionIntegration(unittest.TestCase):
    def test_gather_wait_voice_vision_toolcalls_and_interact_reset(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            prof = Path(td) / "AgentBridge"
            prof.mkdir(parents=True, exist_ok=True)
            state_dir = Path(td) / "state"
            shot_dir = state_dir / "screenshots"

            obs_payload: dict[str, Any] = {
                "schema": 1,
                "connection": "joined",
                "seat": 2,
                "tick": 1,
                "room": {"name": "Hub_PreRun", "hubLocal": True, "inst": 1},
                "hero": {"seat": 2, "x": 100.0, "y": 100.0, "hp": 50, "maxHp": 50, "alive": True, "inputAllowed": True},
                "allies": [{"seat": 1, "name": "人类", "hubMap": "Hub_PreRun", "sameMap": True, "x": 450.0, "y": 100.0}],
                "interactables": [
                    {
                        "id": 420947,
                        "key": "door:420947",
                        "kind": "door",
                        "type": "UseEscapeDoor",
                        "displayName": "冥界之门",
                        "func": "UseEscapeDoor",
                        "x": 460.0,
                        "y": 100.0,
                        "useX": 460.0,
                        "useY": 100.0,
                        "interactDistance": 250.0,
                        "interactable": True,
                    }
                ],
                "doors": [
                    {
                        "id": 420947,
                        "type": "UseEscapeDoor",
                        "func": "UseEscapeDoor",
                        "x": 460.0,
                        "y": 100.0,
                        "useX": 460.0,
                        "useY": 100.0,
                        "interactDistance": 250.0,
                        "interactable": True,
                    }
                ],
                "modals": {},
                "events": [],
            }
            (prof / "player-observe.json").write_text(json.dumps(obs_payload), encoding="utf-8")

            slow_calls: list[dict[str, Any]] = []

            class _SlowMock:
                model_id = "mock-slow"
                steer_mode = "mock"

                def ask_json(self, prompt_text: str, image_path: Any = None, priority: int = 0, **kw: Any) -> dict[str, Any]:
                    slow_calls.append({"prompt": prompt_text, "image": image_path, "priority": priority})
                    if "gather_wait" in prompt_text:
                        return {
                            "ok": True,
                            "data": {
                                "thought": "好嘞我这就去冥界门集合。",
                                "thoughtStance": "decision",
                                "hubIntent": {"mode": "goto_target", "targetId": 420947, "reason": "回应集合"},
                                "visionControl": {"captureIntervalSec": 0.2, "pushIntervalSec": 1.0, "reason": "集合观察"},
                                "toolCalls": [{"name": "inspect_ally_state", "args": {"seat": 1}}],
                            },
                        }
                    return {
                        "ok": True,
                        "data": {
                            "thought": "我看到了，前面就是冥界门。",
                            "thoughtStance": "balanced",
                        },
                    }

                def steer_or_cancel(self, new_priority: int, steer_text: Any = None) -> dict[str, Any]:
                    return {"preempted": False, "mode": "mock"}

                def close(self) -> None:
                    pass

            class _FastMock:
                model_id = "mock-fast"

                def ask_json(self, prompt_text: str, **kw: Any) -> dict[str, Any]:
                    return {"ok": True, "data": {"tool": "arrived", "reason": "ok"}}

                def steer_or_cancel(self, new_priority: int, steer_text: Any = None) -> dict[str, Any]:
                    return {"preempted": False, "mode": "mock"}

                def close(self) -> None:
                    pass

            cfg = agent_config.load_agent_runtime_config(
                cli_overrides={
                    "capture_interval_sec": 1.0,
                    "push_interval_sec": 2.0,
                    "voice_vision_mode": "auto",
                }
            )
            client = cli.PlayerSeatClient(seat=0, profile_dir=prof, state_dir=state_dir, runtime_config=cfg)
            client.nav_point = lambda x, y, r=115.0, timeout=0.65, continue_to_goal=False: {"ok": True}  # type: ignore[method-assign]
            client.nav_stop = lambda timeout=0.5: {"ok": True}  # type: ignore[method-assign]
            vis_ctrl = vc.VisionController(
                client=client,
                config=cfg.vision,
                screenshot_dir=shot_dir,
                capture_fn=_make_fake_png,
            )
            stop_ev = threading.Event()
            runner = dual.DualBrainRunner(
                client=client,
                fast_brain=_FastMock(),
                slow_brain=_SlowMock(),
                goal="duration",
                max_seconds=4.0,
                enable_voice=False,
                greet_delay_sec=0.0,
                external_stop=stop_ev,
                runtime_config=cfg,
                vision_controller=vis_ctrl,
            )

            # Verify visual voice query triggers screenshot, non-visual does not
            self.assertTrue(dual._is_visual_voice_query("你看看屏幕上这个门是啥"))
            self.assertFalse(dual._is_visual_voice_query("哈喽听得到吗"))
            img_vis = runner._capture_voice_frame_if_needed("你看看画面里右边是什么")
            self.assertIsNotNone(img_vis)
            img_nonvis = runner._capture_voice_frame_if_needed("好的明白了")
            self.assertIsNone(img_nonvis)

            def _scenario() -> None:
                # Wait briefly with empty hubIntent -> verify zero movement sent (stay mode)
                time.sleep(0.25)
                self.assertEqual(runner.stats["padCommandsSent"], 0)
                self.assertEqual(runner.stats["navCommandsSent"], 0)

                # Emit gather_wait event -> SlowBrain decides hubIntent=goto_target & tunes vision
                obs_gather = dict(obs_payload)
                obs_gather["modals"] = {"gather": {"id": 420947, "by": 1, "npc": "UseEscapeDoor", "name": "冥界之门", "wait": True}}
                obs_gather["events"] = [{"seq": 1, "kind": "gather_wait", "room": "Hub_PreRun", "summary": "队友请求集合"}]
                (prof / "player-observe.json").write_text(json.dumps(obs_gather), encoding="utf-8")

                deadline = time.monotonic() + 2.5
                while time.monotonic() < deadline and (runner.stats["navCommandsSent"] < 1 or runner.stats["visionPushTriggers"] < 1):
                    time.sleep(0.05)
                stop_ev.set()

            th = threading.Thread(target=_scenario, daemon=True)
            th.start()
            summary = runner.run()
            th.join(timeout=2.0)

            self.assertGreaterEqual(summary["gatherWaitTriggers"], 1)
            self.assertGreaterEqual(summary["navCommandsSent"], 1)
            self.assertGreaterEqual(summary["visionSelfTunes"], 1)
            self.assertGreaterEqual(summary["slowToolsExecuted"], 1)
            self.assertGreaterEqual(summary["visionPushTriggers"], 1)
            self.assertEqual(vis_ctrl.config.capture_interval_sec, 0.2)
            self.assertEqual(vis_ctrl.config.push_interval_sec, 1.0)
            self.assertTrue(any(c["image"] is not None for c in slow_calls))
            plan_after = client.blackboard.read_plan()
            self.assertEqual(plan_after["hubIntent"]["mode"], "goto_target")
            self.assertTrue(plan_after.get("lastToolResults"))

    def test_hub_intent_interact_dispatches_use_and_resets_to_stay(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            prof = Path(td) / "AgentBridge"
            prof.mkdir(parents=True, exist_ok=True)
            state_dir = Path(td) / "state"
            obs_payload = {
                "schema": 1,
                "connection": "joined",
                "seat": 2,
                "tick": 1,
                "room": {"name": "Hub_Main", "hubLocal": True, "inst": 1},
                "hero": {"seat": 2, "x": 100.0, "y": 100.0, "hp": 50, "maxHp": 50, "alive": True, "inputAllowed": True},
                "interactables": [
                    {
                        "id": 501,
                        "kind": "npc",
                        "type": "NPC_Hecate_01",
                        "displayName": "赫卡忒",
                        "x": 150.0,
                        "y": 100.0,
                        "interactDistance": 180.0,
                        "interactable": True,
                    }
                ],
                "modals": {},
                "events": [],
            }
            (prof / "player-observe.json").write_text(json.dumps(obs_payload), encoding="utf-8")
            client = cli.PlayerSeatClient(seat=0, profile_dir=prof, state_dir=state_dir)
            client.blackboard.write_plan({"hubIntent": {"mode": "interact", "targetId": 501}}, source="test")
            pad_calls: list[dict[str, Any]] = []
            orig_send_intent = client.send_intent

            def _spy_send_intent(*a: Any, **kw: Any) -> dict[str, Any]:
                res = orig_send_intent(*a, **kw)
                pad_calls.append(res)
                return res

            client.send_intent = _spy_send_intent  # type: ignore[method-assign]

            class _NoopBrain:
                model_id = "mock"
                steer_mode = "mock"

                def ask_json(self, *a: Any, **kw: Any) -> dict[str, Any]:
                    return {"ok": True, "data": {}}

                def steer_or_cancel(self, *a: Any, **kw: Any) -> dict[str, Any]:
                    return {"preempted": False, "mode": "mock"}

                def close(self) -> None:
                    pass

            stop_ev = threading.Event()
            runner = dual.DualBrainRunner(
                client=client,
                fast_brain=_NoopBrain(),
                slow_brain=_NoopBrain(),
                goal="duration",
                max_seconds=1.5,
                enable_voice=False,
                greet_delay_sec=0.0,
                external_stop=stop_ev,
            )

            def _wait_interact() -> None:
                deadline = time.monotonic() + 1.2
                while time.monotonic() < deadline:
                    if (prof / "own-input.txt").exists() and client.blackboard.read_plan().get("hubIntent", {}).get("mode") == "stay":
                        break
                    time.sleep(0.03)
                stop_ev.set()

            wt = threading.Thread(target=_wait_interact, daemon=True)
            wt.start()
            summary = runner.run()
            wt.join(timeout=1.0)

            self.assertGreaterEqual(summary["slowInteractsExecuted"], 1)
            self.assertTrue(any("interact" in tuple(c.get("tokens") or ()) for c in pad_calls), pad_calls)
            self.assertEqual(client.blackboard.read_plan()["hubIntent"]["mode"], "stay")

    def test_new_vision_cli_args_parse(self) -> None:
        parser = dual.build_arg_parser()
        args = parser.parse_args([
            "--agent-config", "cfg.json",
            "--vision-capture-sec", "0.5",
            "--vision-push-sec", "4.0",
            "--vision-voice-mode", "always",
            "--vision-disabled",
        ])
        self.assertEqual(args.agent_config, "cfg.json")
        self.assertEqual(args.vision_capture_sec, 0.5)
        self.assertEqual(args.vision_push_sec, 4.0)
        self.assertEqual(args.vision_voice_mode, "always")
        self.assertTrue(args.vision_disabled)


class TestRoomWideDoorsAndWalkableSnap(unittest.TestCase):
    def test_offscreen_unlocked_door_preserved_in_doors_and_all_interactables(self) -> None:
        raw = {
            "schema": 1,
            "connection": "joined",
            "seat": 1,
            "room": {"name": "F_Opening01", "hubLocal": False, "encounterActive": False, "exitsUnlocked": True},
            "viewport": {"centerX": 100.0, "centerY": 100.0, "halfW": 1050.0, "halfH": 650.0},
            "hero": {"seat": 1, "x": 100.0, "y": 100.0, "alive": True},
            "doors": [
                {
                    "id": 560571,
                    "key": "door:560571",
                    "type": "RoomExitDoor",
                    "sub": "door",
                    "state": "unlocked",
                    "x": 2000.0,  # 1900px away (> halfW=1050)
                    "y": 100.0,
                    "interactable": True,
                },
                {
                    "id": 560572,
                    "key": "door:560572",
                    "type": "LockedExitDoor",
                    "sub": "door",
                    "state": "locked",
                    "x": 2100.0,
                    "y": 300.0,
                    "interactable": False,
                },
            ],
            "interactables": [
                {
                    "id": 560571,
                    "key": "door:560571",
                    "kind": "door",
                    "type": "RoomExitDoor",
                    "state": "unlocked",
                    "x": 2000.0,
                    "y": 100.0,
                    "interactable": True,
                },
                {
                    "id": 560572,
                    "key": "door:560572",
                    "kind": "door",
                    "type": "LockedExitDoor",
                    "state": "locked",
                    "x": 2100.0,
                    "y": 300.0,
                    "interactable": False,
                },
            ],
        }
        view = cli.build_player_view(raw)
        self.assertEqual([d["id"] for d in view["doors"]], [560571])
        self.assertEqual(view["doors"][0]["dist"], 1900.0)
        all_door_ids = [it["id"] for it in view["allInteractables"] if it.get("kind") == "door"]
        self.assertIn(560571, all_door_ids)
        tier_vis_ids = [it["id"] for it in view["interactables"]["visible"]]
        self.assertIn(560571, tier_vis_ids)
        self.assertNotIn(560572, tier_vis_ids)

    def test_navigator_snaps_wall_edge_goal_to_nearest_reachable_walkable_cell(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            grid_file = Path(td) / "nav-grid-F_Opening01.json"
            # 12x9 grid (cellSize=80):
            # - Hero at cell (2,4) -> (200, 360)
            # - Central wall pillar at x=5, y=2..6 forcing detour around pillar
            # - Target door at cell (9,4) -> (760, 360) sits INSIDE wall '#'
            # - Cell (10,4) is an UNREACHABLE '.' pocket behind the eastern wall, while (8,4) is REACHABLE '.'
            rows = []
            for gy in range(9):
                line = []
                for gx in range(12):
                    if gx in (0, 9, 11) or gy in (0, 8):
                        line.append("#")
                    elif gx == 5 and 2 <= gy <= 6:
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
                "cols": 12,
                "rows": 9,
                "walkable": sum(r.count(".") for r in rows),
                "blocked": sum(r.count("#") for r in rows),
                "grid": "\n".join(rows),
            }), encoding="utf-8")

            nav = navigator.LocalNavigator()
            nav.sync_room("F_Opening01:1")
            self.assertTrue(nav.load_static_grid(grid_file, "F_Opening01"))
            self.assertTrue(nav.static_loaded)

            # Target at (775, 360) inside wall cell (9,4) is actually slightly closer to unreachable (10,4),
            # yet must snap to reachable (8,4) and plan an obstacle-avoiding A* path around pillar x=5!
            vec = nav._astar_lookahead(200.0, 360.0, 775.0, 360.0, now=1.0)
            self.assertIsNotNone(vec, "Wall-edge target must snap to nearest reachable walkable cell and produce A* path")
            self.assertGreater(nav.last_astar_path_len, 4)
            self.assertGreater(abs(vec[1]), 0.15, f"A* path must detour north/south around pillar, got {vec}")


if __name__ == "__main__":
    unittest.main()
