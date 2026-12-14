"""Offline unit tests for H2T D094 Pure-Player Agent System (tools/player/)."""

from __future__ import annotations

import json
import math
import os
import struct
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
import blackboard  # noqa: E402
import cli  # noqa: E402
import navigator  # noqa: E402
import run_dual_brain as dual  # noqa: E402
import skills as player_skills  # noqa: E402
import voice_stream  # noqa: E402
import window_capture  # noqa: E402


def _make_tone_pcm(freq_hz: float, duration_sec: float, amp: int, sample_rate: int = 16000) -> bytes:
    n = int(sample_rate * duration_sec)
    samples = [int(amp * math.sin(2.0 * math.pi * freq_hz * i / sample_rate)) for i in range(n)]
    return struct.pack(f"<{n}h", *samples)


class TestBlackboard(unittest.TestCase):
    def test_plan_stance_and_overhead_thought_file(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            bb = blackboard.Blackboard(Path(td) / "state")
            p0 = bb.read_plan()
            self.assertEqual(p0["combatTactic"]["stance"], "balanced")
            self.assertEqual(p0["persona"], "gemini_community")

            p1 = bb.write_plan(
                {
                    "combatTactic": {"stance": "dodge", "keepDistance": 240},
                    "thought": "先拉开身位躲弹幕，稳住再反打~",
                    "thoughtStance": "dodge_first",
                },
                source="slow-brain",
            )
            self.assertEqual(p1["combatTactic"]["stance"], "dodge_first")
            self.assertEqual(p1["combatTactic"]["keepDistance"], 240)
            self.assertEqual(p1["version"], 2)

            guest_dir = Path(td) / "guest1"
            res = blackboard.write_thought_file(guest_dir, "冲呀！这波直接火力全开~", stance="high_dps", ttl=15.0, thought_id=1001)
            self.assertTrue(res["ok"])
            self.assertTrue(res["text"].startswith("(高输出)"))
            raw = (guest_dir / "player-thought.txt").read_text(encoding="utf-8")
            lines = raw.splitlines()
            self.assertEqual(lines[0], "1001 high_dps 15.0")
            self.assertIn("火力全开", lines[1])

            res_clear = blackboard.write_thought_file(guest_dir, "", stance="clear", ttl=0.0, thought_id=1002)
            self.assertEqual(res_clear["stance"], "clear")
            self.assertEqual((guest_dir / "player-thought.txt").read_text(encoding="utf-8").splitlines()[0], "1002 clear 0.0")

    def test_independent_cursors_and_concurrency(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            bb = blackboard.Blackboard(Path(td))
            bb.push_event("combat_start", "开战")
            bb.push_event("boon_modal", "祝福弹出", priority="critical")
            e_slow = bb.read_events(consumer="slow", advance=True)
            self.assertEqual(len(e_slow), 2)
            self.assertEqual(len(bb.read_events(consumer="slow", advance=True)), 0)
            # Fast consumer still sees both events independently
            self.assertEqual(len(bb.read_events(consumer="fast", advance=True)), 2)

            bb.append_voice_segment(Path(td) / "a.wav", -10.0, -18.0, 0.8)
            self.assertEqual(len(bb.read_voice_segments(consumer="fast", advance=True)), 1)
            self.assertEqual(len(bb.read_voice_segments(consumer="fast", advance=True)), 0)
            self.assertEqual(len(bb.read_voice_segments(consumer="slow", advance=True)), 1)

            errors: list[Exception] = []

            def writer(idx: int) -> None:
                try:
                    for i in range(15):
                        bb.write_plan({"combatTactic": {"stance": "high_dps" if i % 2 else "dodge_first"}}, source=f"w{idx}")
                        bb.push_event("tick", f"{idx}-{i}")
                except Exception as exc:
                    errors.append(exc)

            def reader() -> None:
                try:
                    for _ in range(25):
                        p = bb.read_plan()
                        self.assertIn(p["combatTactic"]["stance"], blackboard.VALID_STANCES)
                        bb.read_events(limit=5)
                except Exception as exc:
                    errors.append(exc)

            threads = [threading.Thread(target=writer, args=(0,)), threading.Thread(target=writer, args=(1,)), threading.Thread(target=reader)]
            for t in threads:
                t.start()
            for t in threads:
                t.join()
            self.assertEqual(errors, [])


class TestVoiceStream(unittest.TestCase):
    def test_dbfs_filtering_and_wav_roundtrip(self) -> None:
        silence = _make_tone_pcm(440.0, 0.1, amp=4)     # ~ -78 dBFS
        speech = _make_tone_pcm(440.0, 0.1, amp=12000)  # ~ -11.7 dBFS
        s_rms, _ = voice_stream.pcm16_levels_db(silence)
        v_rms, v_peak = voice_stream.pcm16_levels_db(speech)
        self.assertLess(s_rms, -55.0)
        self.assertGreater(v_rms, -20.0)
        self.assertGreater(v_peak, -12.0)

        with tempfile.TemporaryDirectory() as td:
            bb = blackboard.Blackboard(Path(td) / "bb")
            cfg = voice_stream.VoiceFilterConfig(
                sample_rate=16000,
                chunk_ms=100,
                threshold_db=-35.0,
                pre_roll_chunks=1,
                hangover_chunks=2,
                min_duration_sec=0.25,
            )
            seg = voice_stream.VoiceSegmenter(bb, config=cfg)

            # 5 silent chunks -> all dropped, 0 segments saved
            for _ in range(5):
                self.assertIsNone(seg.feed(silence))
            self.assertEqual(seg.segments_saved, 0)
            self.assertEqual(seg.frames_dropped_silent, 5)

            # 4 speech chunks + 2 silent hangover chunks -> flushes 1 WAV segment
            for _ in range(4):
                self.assertIsNone(seg.feed(speech))
            self.assertIsNone(seg.feed(silence))
            entry = seg.feed(silence)
            self.assertIsNotNone(entry)
            assert entry is not None
            self.assertTrue(Path(entry["wavPath"]).is_file())
            self.assertGreater(entry["rmsDb"], -35.0)
            self.assertGreaterEqual(entry["durationSec"], 0.25)

            # Verify WAV file round-trips via read_wav_chunks
            sr, chunks = voice_stream.read_wav_chunks(Path(entry["wavPath"]), chunk_ms=100)
            self.assertEqual(sr, 16000)
            self.assertGreaterEqual(len(chunks), 3)


class TestPurePlayerCliAndCapture(unittest.TestCase):
    def test_relative_observation_and_anti_cheat_guard(self) -> None:
        raw = {
            "schema": 1,
            "connection": "joined",
            "seat": 1,
            "tick": 120,
            "room": {"name": "F_Combat01", "inst": 2, "encounterActive": True, "encounterDone": False, "exitsUnlocked": False},
            "hero": {"seat": 1, "x": 100.0, "y": 200.0, "hp": 35, "maxHp": 50, "weapon": "WeaponStaffSwing", "alive": True},
            "enemies": [
                {"key": "e_far", "type": "Wretch", "x": 400.0, "y": 200.0, "hp": 60, "maxHp": 60, "alive": True},
                {"key": "e_near", "type": "Brawler", "x": 100.0, "y": 100.0, "hp": 80, "maxHp": 80, "alive": True},
                {"key": "e_dead", "type": "Wretch", "x": 110.0, "y": 200.0, "hp": 0, "maxHp": 60, "alive": False},
            ],
            "npcs": [{"key": "n1", "type": "NPC_Hecate_01", "x": 160.0, "y": 200.0, "interactable": True}],
            "rewards": [{"key": "r1", "type": "ApolloUpgrade", "state": "present", "x": 100.0, "y": 320.0, "interactable": True}],
            "doors": [{"key": "d1", "id": 555001, "type": "ErebusDoor", "state": "locked", "x": 600.0, "y": 200.0, "interactable": False}],
            "modals": {},
        }
        view = cli.build_player_view(raw)
        self.assertEqual(view["enemyCount"], 2)
        self.assertEqual(view["enemies"][0]["key"], "e_near")
        self.assertEqual(view["enemies"][0]["dist"], 100.0)
        self.assertEqual(view["enemies"][0]["angleDeg"], 90.0)  # straight up (dy = -100)
        self.assertEqual(view["enemies"][1]["key"], "e_far")
        self.assertEqual(view["enemies"][1]["angleDeg"], 0.0)   # straight right (dx = +300)
        self.assertAlmostEqual(view["hero"]["hpPct"], 0.7)
        txt = cli.format_observe_text(view)
        self.assertIn("F_Combat01", txt)
        self.assertIn("Brawler", txt)
        self.assertIn("ApolloUpgrade", txt)

        for forbidden in ("god", "kill-all", "teleport", "reward-take", "state-set"):
            with self.assertRaises(SystemExit):
                cli._reject_cheat_if_any(["--seat", "1", forbidden])

    def test_png_encoder_produces_valid_png(self) -> None:
        rgb = bytes([255, 0, 0, 0, 255, 0, 0, 0, 255, 255, 255, 255])  # 2x2
        png = window_capture.encode_png_rgb(2, 2, rgb)
        self.assertTrue(png.startswith(b"\x89PNG\r\n\x1a\n"))
        self.assertIn(b"IHDR", png)
        self.assertIn(b"IDAT", png)
        self.assertTrue(png.endswith(b"IEND\xaeB`\x82"))


class TestAgyClientAccountRouting(unittest.TestCase):
    def test_gemini_dir_forwarding_and_json_extraction(self) -> None:
        fake_dir = r"C:\accounts\personal\.gemini"
        cmd, env = agy_client.build_acp_launch(
            env_in={"AGENT_ANTIGRAVITY_GEMINI_DIR": fake_dir},
            agy_bin="agy.exe",
        )
        self.assertEqual(cmd[:2], ["agy.exe", "acp"])
        self.assertIn("--gemini-dir", cmd)
        self.assertEqual(cmd[cmd.index("--gemini-dir") + 1], fake_dir)
        self.assertIn("--app-data-dir", cmd)
        self.assertEqual(cmd[cmd.index("--app-data-dir") + 1], "antigravity-cli")
        self.assertEqual(env.get("AGY_CLI_FORCE_FILE_TOKEN_STORAGE"), "1")

        cmd_default, _ = agy_client.build_acp_launch(env_in={}, agy_bin="agy.exe")
        self.assertNotIn("--gemini-dir", cmd_default)

        p_env = agy_client.build_print_env({"AGENT_ANTIGRAVITY_GEMINI_DIR": fake_dir})
        self.assertEqual(p_env["AGY_CLI_FORCE_FILE_TOKEN_STORAGE"], "1")
        self.assertTrue(p_env["USERPROFILE"].endswith("personal"))

        self.assertEqual(agy_client.extract_json_object('```json\n{"a": 1, "b": "ok"}\n```'), {"a": 1, "b": "ok"})
        self.assertEqual(agy_client.extract_json_object('Sure! {"stance":"dodge_first"} thanks'), {"stance": "dodge_first"})


class TestSlowBrainDecisionsAndPersona(unittest.TestCase):
    def test_gemini_persona_and_boon_shop_door_decisions(self) -> None:
        slow_preamble, slow_names = dual.build_role_preamble("slow")
        self.assertIn("Briefing", slow_preamble)
        self.assertNotIn("猫娘", slow_preamble)
        self.assertIn("dodge_first", slow_preamble)
        self.assertIn("high_dps", slow_preamble)
        self.assertIn("boonDecision", slow_preamble)
        self.assertIn("shopDecision", slow_preamble)
        self.assertIn("doorDecision", slow_preamble)
        self.assertIn("coop-briefing", slow_names)
        self.assertIn("boon-economy", slow_names)

        with tempfile.TemporaryDirectory() as td:
            bb = blackboard.Blackboard(Path(td))
            # 1. Boon 3-choose-1 decision
            boon_view = {
                "room": {"name": "F_Combat01", "encounterActive": False, "encounterDone": True},
                "hero": {"hp": 42, "maxHp": 50, "hpPct": 0.84, "weapon": "WeaponStaffSwing"},
                "modals": {
                    "boon": {
                        "opportunity": "1/2/3",
                        "loot": "ApolloUpgrade",
                        "options": [
                            {"index": 1, "name": "ApolloSprintBoon", "rarity": "Common"},
                            {"index": 2, "name": "ApolloWeaponBoon", "rarity": "Epic"},
                            {"index": 3, "name": "ApolloCastBoon", "rarity": "Rare"},
                        ],
                    }
                },
            }
            updated = dual.apply_slow_decision(
                bb,
                {
                    "thought": "史诗阿波罗主攻太香啦，星光钦点第2个！",
                    "thoughtStance": "decision",
                    "combatTactic": {"stance": "high_dps", "advice": "拿到史诗主攻后放心打满连招"},
                    "boonDecision": {"opportunity": "1/2/3", "index": 2, "name": "ApolloWeaponBoon", "reason": "史诗主攻契合法杖"},
                },
                boon_view,
                trigger="boon_modal",
            )
            self.assertEqual(updated["boonDecision"]["index"], 2)
            self.assertEqual(updated["boonDecision"]["name"], "ApolloWeaponBoon")
            self.assertTrue(updated["thought"].startswith("(决策)"))

            # 2. Shop / Cauldron purchase decision (explicit D094 unit-test requirement)
            shop_view = {
                "room": {"name": "F_Shop01", "encounterActive": False, "encounterDone": True},
                "hero": {"hp": 22, "maxHp": 50, "hpPct": 0.44, "weapon": "WeaponStaffSwing"},
                "wallet": {"Money": 180},
                "shopItems": [
                    {"key": "s1", "id": 7001, "type": "RoomRewardHealDrop", "cost": 50, "dx": 80.0, "dy": 0.0, "dist": 80.0, "interactable": True},
                    {"key": "s2", "id": 7002, "type": "ZeusUpgrade", "cost": 150, "dx": 180.0, "dy": 0.0, "dist": 180.0, "interactable": True},
                ],
                "modals": {},
            }
            prompt = dual.build_slow_prompt(shop_view, updated, trigger="shop_modal", events=[], voice_segments=[], shop_context={"items": shop_view["shopItems"], "gold": 180})
            self.assertIn("shopDecision", prompt)
            self.assertIn("RoomRewardHealDrop", prompt)
            shop_plan = dual.apply_slow_decision(
                bb,
                {
                    "thought": "血量有点告急，先买回血再囤宙斯祝福，稳稳哒~",
                    "thoughtStance": "decision",
                    "combatTactic": {"stance": "dodge_first"},
                    "shopDecision": {"action": "buy", "index": 1, "item": "RoomRewardHealDrop", "cost": 50, "reason": "半血优先回血保续航"},
                },
                shop_view,
                trigger="shop_modal",
            )
            self.assertEqual(shop_plan["shopDecision"]["action"], "buy")
            self.assertEqual(shop_plan["shopDecision"]["item"], "RoomRewardHealDrop")
            # Motor actuator executes shop purchase via pure-player Use when standing next to chosen item
            ms = dual.MotorState()
            step = dual.compute_motor_step(shop_view, shop_plan, {"intent": "buy_shop"}, ms, now=10.0)
            self.assertEqual(step["type"], "pad")
            self.assertEqual(step["tokens"], ("interact",))
            self.assertEqual(step["reason"], "buy_shop_item")

            # 3. Door decision
            door_view = {
                "room": {"name": "F_Combat01", "encounterActive": False, "encounterDone": True, "exitsUnlocked": True},
                "hero": {"hp": 45, "maxHp": 50, "hpPct": 0.9, "alive": True},
                "doors": [{"key": "d1", "id": 557401, "type": "ErebusDoor", "state": "unlocked", "interactable": True, "dx": 200, "dy": 0, "dist": 200}],
                "modals": {},
            }
            door_plan = dual.apply_slow_decision(
                bb,
                {
                    "thought": "左边这扇门通往祝福房，走起！",
                    "thoughtStance": "decision",
                    "combatTactic": {"stance": "balanced"},
                    "doorDecision": {"doorId": 557401, "reason": "优先拿祝福强化构筑"},
                },
                door_view,
                trigger="room_clear",
            )
            step_door = dual.compute_motor_step(door_view, door_plan, {"intent": "vote_door"}, dual.MotorState(), now=12.0)
            self.assertEqual(step_door["type"], "door_vote")
            self.assertEqual(step_door["doorId"], 557401)


class TestFastBrainStanceAndEndToEndLoop(unittest.TestCase):
    def test_stance_changes_combat_behavior(self) -> None:
        base_view = {
            "hero": {"hp": 40, "maxHp": 50, "hpPct": 0.8, "alive": True, "facing": 0.0},
            "enemies": [{"key": "e1", "type": "Wretch", "dx": 175.0, "dy": 0.0, "dist": 175.0, "angleDeg": 0.0, "alive": True}],
            "hostileProjectiles": [],
            "modals": {},
        }
        plan_dodge = {"combatTactic": {"stance": "dodge_first", "keepDistance": 290, "useDash": True, "useCast": False, "useSpecial": True}}
        plan_dps = {"combatTactic": {"stance": "high_dps", "keepDistance": 185, "useDash": True, "useCast": False, "useSpecial": False}}

        step_dodge = dual.compute_motor_step(base_view, plan_dodge, {"intent": "kite_dodge"}, dual.MotorState(), now=5.0)
        self.assertEqual(step_dodge["tokens"], ("dash",))
        self.assertEqual(step_dodge["reason"], "dash_dodge_first")
        self.assertLess(step_dodge["moveX"], 0.0)  # dashes AWAY from close enemy

        step_dps = dual.compute_motor_step(base_view, plan_dps, {"intent": "burst_combo"}, dual.MotorState(), now=5.0)
        self.assertEqual(step_dps["tokens"], ("attack",))
        self.assertEqual(step_dps["reason"], "attack_high_dps")
        self.assertGreater(step_dps["moveX"], 0.0)  # leans IN toward enemy

    def test_dual_brain_runner_full_combat_reward_boon_flow(self) -> None:
        class MockFastBrain:
            model_id = "mock-hydrogen-low"

            def ask_json(self, prompt_text: str, image_path: Any = None,
                         priority: int = 0, timeout_sec: Any = None) -> dict[str, Any]:
                return {
                    "ok": True,
                    "cancelled": False,
                    "latencyMs": 12.0,
                    "data": {"intent": "engage", "attackKind": "combo", "strafeSign": 1, "reason": "ok"},
                }

            def steer_or_cancel(self, new_priority: int, steer_text: Any = None) -> dict[str, Any]:
                return {"preempted": False, "mode": "session/cancel+preempt"}

            def close(self) -> None:
                pass

        class MockSlowBrain:
            model_id = "gemini-4-neon-high"
            steer_mode = "session/cancel+preempt"

            def __init__(self) -> None:
                self.n = 0

            def ask_json(self, prompt_text: str, image_path: Any = None,
                         priority: int = 0, timeout_sec: Any = None) -> dict[str, Any]:
                self.n += 1
                if "boon_modal" in prompt_text:
                    return {
                        "ok": True,
                        "cancelled": False,
                        "latencyMs": 20.0,
                        "outputTokens": 42,
                        "data": {
                            "thought": "史诗阿波罗主攻太帅啦，马上选第2个!",
                            "thoughtStance": "decision",
                            "combatTactic": {"stance": "high_dps"},
                            "boonDecision": {"opportunity": "1/10/20", "index": 2, "name": "ApolloWeaponBoon", "reason": "史诗主攻"},
                        },
                    }
                if "arrived_interact" in prompt_text:
                    return {
                        "ok": True,
                        "cancelled": False,
                        "latencyMs": 16.0,
                        "outputTokens": 28,
                        "data": {
                            "thought": "到位啦，马上领取阿波罗祝福!",
                            "thoughtStance": "decision",
                            "combatTactic": {"stance": "balanced"},
                            "interact": {"targetKind": "reward", "reason": "领取掉落祝福"},
                        },
                    }
                return {
                    "ok": True,
                    "cancelled": False,
                    "latencyMs": 18.0,
                    "outputTokens": 30,
                    "data": {
                        "thought": "先拉开距离稳一手，看准破绽再冲~",
                        "thoughtStance": "dodge_first",
                        "combatTactic": {"stance": "dodge_first", "keepDistance": 285},
                    },
                }

            def steer_or_cancel(self, new_priority: int, steer_text: Any = None) -> dict[str, Any]:
                return {"preempted": False, "mode": self.steer_mode}

            def close(self) -> None:
                pass

        with tempfile.TemporaryDirectory() as td:
            prof = Path(td) / "guest1"
            prof.mkdir(parents=True, exist_ok=True)
            state_dir = Path(td) / "state"
            client = cli.PlayerSeatClient(seat=1, profile_dir=prof, state_dir=state_dir)

            phase = {"stage": "combat", "attacks": 0}

            def write_obs() -> None:
                if phase["stage"] == "combat":
                    obs = {
                        "schema": 1, "connection": "joined", "seat": 1, "tick": 10,
                        "room": {"name": "F_Combat01", "inst": 1, "encounterActive": True, "encounterDone": False},
                        "hero": {"seat": 1, "x": 100, "y": 100, "hp": 45, "maxHp": 50, "alive": True},
                        "enemies": [{"key": "e1", "type": "Wretch", "x": 220, "y": 100, "hp": 40, "maxHp": 40, "alive": True}],
                        "rewards": [], "doors": [], "modals": {},
                    }
                elif phase["stage"] == "reward":
                    obs = {
                        "schema": 1, "connection": "joined", "seat": 1, "tick": 20,
                        "room": {"name": "F_Combat01", "inst": 1, "encounterActive": False, "encounterDone": True},
                        "hero": {"seat": 1, "x": 100, "y": 100, "hp": 45, "maxHp": 50, "alive": True},
                        "enemies": [],
                        "rewards": [{"key": "r1", "type": "ApolloUpgrade", "state": "present", "x": 150, "y": 100, "interactable": True}],
                        "doors": [], "modals": {},
                    }
                elif phase["stage"] == "boon":
                    obs = {
                        "schema": 1, "connection": "joined", "seat": 1, "tick": 30,
                        "room": {"name": "F_Combat01", "inst": 1, "encounterActive": False, "encounterDone": True},
                        "hero": {"seat": 1, "x": 150, "y": 100, "hp": 45, "maxHp": 50, "alive": True},
                        "enemies": [], "rewards": [], "doors": [],
                        "modals": {
                            "boon": {
                                "opportunity": "1/10/20",
                                "loot": "ApolloUpgrade",
                                "options": [
                                    {"index": 1, "name": "ApolloCastBoon", "rarity": "Common"},
                                    {"index": 2, "name": "ApolloWeaponBoon", "rarity": "Epic"},
                                ],
                            }
                        },
                    }
                else:
                    obs = {
                        "schema": 1, "connection": "joined", "seat": 1, "tick": 40,
                        "room": {"name": "F_Combat01", "inst": 1, "encounterActive": False, "encounterDone": True},
                        "hero": {"seat": 1, "x": 150, "y": 100, "hp": 45, "maxHp": 50, "alive": True},
                        "enemies": [], "rewards": [], "doors": [],
                        "modals": {"lastGrant": {"seq": 1, "loot": "ApolloUpgrade", "name": "ApolloWeaponBoon"}},
                    }
                (prof / "player-observe.json").write_text(json.dumps(obs), encoding="utf-8")

            # Intercept send_intent & boon_choose to advance simulated game state
            orig_intent = client.send_intent

            def sim_intent(mx: float, my: float, tokens: Any = None, seconds: float = 0.35, aim_deg: Any = None) -> dict[str, Any]:
                res = orig_intent(mx, my, tokens=tokens, seconds=seconds, aim_deg=aim_deg)
                toks = cli.normalize_intent_tokens(tokens)
                if phase["stage"] == "combat":
                    phase["attacks"] += 1
                    if phase["attacks"] >= 3:
                        phase["stage"] = "reward"
                        write_obs()
                elif phase["stage"] == "reward" and ("interact" in toks):
                    phase["stage"] = "boon"
                    write_obs()
                return res

            def sim_boon(choice: Any, opportunity: Any = None, timeout: float = 3.0) -> dict[str, Any]:
                self.assertEqual(int(choice), 2)
                phase["stage"] = "granted"
                write_obs()
                return {"ok": True, "reply": "1 ok"}

            client.send_intent = sim_intent  # type: ignore[method-assign]
            client.boon_choose = sim_boon  # type: ignore[method-assign]
            write_obs()

            runner = dual.DualBrainRunner(
                client=client,
                fast_brain=MockFastBrain(),
                slow_brain=MockSlowBrain(),
                goal="clear_and_boon",
                max_seconds=12.0,
                slow_interval=0.15,
                fast_interval=0.08,
                boon_preview_sec=0.01,
                enable_voice=False,
            )
            summary = runner.run()
            self.assertTrue(summary["goalAchieved"], summary)
            self.assertTrue(summary["roomCleared"])
            self.assertTrue(summary["rewardInteracted"])
            self.assertTrue(summary["boonModalSeen"])
            self.assertTrue(summary["boonChosen"])
            self.assertEqual(summary["boonGranted"]["name"], "ApolloWeaponBoon")
            self.assertIsNotNone(summary["boonDecisionE2ESec"])
            self.assertIn("dodge_first", summary["stancesObserved"])
            self.assertGreaterEqual(len(summary["thoughtsShown"]), 3)
            self.assertTrue((prof / "player-thought.txt").is_file())


class TestInjectedSkillsAndSteerPreemption(unittest.TestCase):
    def test_skills_discovery_role_filtering_and_xml_injection(self) -> None:
        all_docs = player_skills.load_skills()
        self.assertEqual(
            player_skills.skill_names(all_docs),
            [
                "ally-awareness-curiosity",
                "boon-economy",
                "combat-tempo",
                "coop-briefing",
                "hades2-world-lore",
                "long-term-memory",
                "player-cli-contract",
                "squad-tactics",
                "time-awareness",
                "web-wiki-guide",
            ],
        )
        fast_docs = player_skills.load_skills(role="fast")
        self.assertEqual(player_skills.skill_names(fast_docs), ["combat-tempo", "player-cli-contract"])
        slow_docs = player_skills.load_skills(role="slow")
        self.assertEqual(
            player_skills.skill_names(slow_docs),
            [
                "ally-awareness-curiosity",
                "boon-economy",
                "combat-tempo",
                "coop-briefing",
                "hades2-world-lore",
                "long-term-memory",
                "player-cli-contract",
                "squad-tactics",
                "time-awareness",
                "web-wiki-guide",
            ],
        )

        xml = player_skills.render_injected_skills(slow_docs, role="slow")
        self.assertIn('<injected_skills role="slow" count="10">', xml)
        self.assertIn('<skill name="coop-briefing"', xml)
        self.assertIn('<skill name="time-awareness"', xml)
        self.assertIn('<skill name="ally-awareness-curiosity"', xml)
        self.assertIn('<skill name="hades2-world-lore"', xml)
        self.assertIn("墨利诺厄", xml)
        self.assertNotIn("猫娘", xml)
        self.assertNotIn("gemini-persona", xml)
        self.assertNotIn("duo-coop-persona", xml)
        self.assertIn("自主判断思考深度", xml)
        self.assertIn("[STEER INTERRUPT]", xml)
        self.assertIn("</injected_skills>", xml)

        # Custom --skills-dir override
        with tempfile.TemporaryDirectory() as td:
            custom = Path(td) / "demo-skill"
            custom.mkdir()
            (custom / "SKILL.md").write_text(
                "---\nname: custom-tempo\ndescription: Custom test skill\napplies_to: [slow]\n---\nBe snappy.\n",
                encoding="utf-8",
            )
            preamble, names = dual.build_role_preamble("slow", skills_dir=td)
            self.assertEqual(names, ["custom-tempo"])
            self.assertIn("Be snappy.", preamble)
            _, fast_names = dual.build_role_preamble("fast", skills_dir=td)
            self.assertEqual(fast_names, [])

    def test_time_awareness_and_ally_curiosity_skills_and_telemetry(self) -> None:
        preamble, slow_names = dual.build_role_preamble("slow", preset="guide-newcomer")
        self.assertIn("time-awareness", slow_names)
        self.assertIn("ally-awareness-curiosity", slow_names)
        self.assertNotIn("gemini-persona", slow_names)
        self.assertNotIn("duo-coop-persona", slow_names)
        self.assertIn("时间上下文", preamble)
        self.assertIn("好奇心", preamble)

        with tempfile.TemporaryDirectory() as td:
            prof = Path(td) / "guest2"
            prof.mkdir(parents=True, exist_ok=True)
            client = cli.PlayerSeatClient(seat=2, profile_dir=prof, state_dir=Path(td) / "state")
            runner = dual.DualBrainRunner(
                client=client,
                fast_brain=None,
                slow_brain=None,
                enable_voice=False,
            )
            view1 = {
                "room": {"name": "Hub_Main", "inst": 1, "hubLocal": True},
                "hero": {"x": 100.0, "y": 100.0, "hp": 50, "maxHp": 50},
                "allies": [
                    {
                        "seat": 1,
                        "name": "队友1",
                        "x": 400.0,
                        "y": 100.0,
                        "dist": 300.0,
                        "moving": False,
                        "speed": 0.0,
                        "sameMap": True,
                        "nearInteractable": {"displayName": "赫卡忒"},
                    }
                ],
            }
            runner._update_temporal_state(view1, now=100.0)
            runner._update_temporal_state(view1, now=145.0)
            tc = runner._build_time_context(view1, now=145.0)
            self.assertEqual(tc["roomDwellSec"], 45.0)
            self.assertEqual(tc["allyIdle"][0]["idleSec"], 45.0)
            self.assertEqual(tc["allyIdle"][0]["nearInteractable"], "赫卡忒")

            prompt = dual.build_slow_prompt(
                view1,
                blackboard.DEFAULT_PLAN,
                trigger="vision_push",
                events=[],
                voice_segments=[],
                time_context=tc,
            )
            self.assertIn("时间上下文:", prompt)
            self.assertIn("本房停留=45s", prompt)
            self.assertIn("队友1静止45s(旁有赫卡忒，距300px)", prompt)

            # Moving > threshold resets ally idle timer
            view2 = dict(view1)
            view2["allies"] = [dict(view1["allies"][0], x=460.0, moving=True, speed=180.0)]
            runner._update_temporal_state(view2, now=150.0)
            tc2 = runner._build_time_context(view2, now=152.0)
            self.assertEqual(tc2["allyIdle"][0]["idleSec"], 2.0)

    def test_speech_full_text_untruncated_and_silent_vision_push(self) -> None:
        """TTS must receive full natural text (not 34-char truncated bubble), and vision_push supports silent thought=''."""
        with tempfile.TemporaryDirectory() as td:
            prof = Path(td) / "guest2"
            prof.mkdir(parents=True, exist_ok=True)
            bb = blackboard.Blackboard(Path(td) / "state")
            view = {
                "room": {"name": "Hub_PreRun", "inst": 1, "hubLocal": True},
                "hero": {"x": 100.0, "y": 100.0, "hp": 50, "maxHp": 50},
            }

            # 1. Silent vision_push stays empty (no fabricated fallback chatter)
            silent_plan = dual.apply_slow_decision(
                bb,
                {"thought": "", "hubIntent": {"mode": "stay"}},
                view,
                trigger="vision_push",
                persona_tag="墨渊",
            )
            self.assertEqual(silent_plan.get("thought"), "")
            self.assertEqual(silent_plan.get("rawThought"), "")

            # 2. Long natural sentence with rare glyph ('瞅') is truncated for overhead bubble ONLY,
            #    while TTS receives the full intact natural sentence without '...' or missing glyphs.
            long_sentence = "你慢慢整备不着急，我先去右边跟斯克勒打个招呼瞅一眼，顺便看看武器架。"
            client = cli.PlayerSeatClient(seat=1, profile_dir=prof, state_dir=Path(td) / "state")
            runner = dual.DualBrainRunner(
                client=client,
                fast_brain=None,
                slow_brain=None,
                persona_tag="墨渊",
                enable_voice=False,
            )
            spoken: list[str] = []

            def capture_speak(text: str, trigger: str = "slow") -> bool:
                spoken.append(runner._clean_speech_text(text))
                return True

            runner._speak_agent_reply = capture_speak  # type: ignore[method-assign]
            formatted = runner._show_thought(
                long_sentence,
                stance="balanced",
                trigger="vision_push",
                speak=True,
            )
            self.assertTrue(formatted.endswith("..."))
            self.assertEqual(spoken, [long_sentence])
            self.assertIn("瞅", spoken[0])
            self.assertNotIn("...", spoken[0])

            # 3. vision_push prompt includes sinceLastSpokenSec and silent instruction
            prompt = dual.build_slow_prompt(
                view,
                blackboard.DEFAULT_PLAN,
                trigger="vision_push",
                events=[],
                voice_segments=[],
                time_context={"localTime": "05:10", "sinceLastSpokenSec": 9.0},
            )
            self.assertIn("距上次开口=9s", prompt)
            self.assertIn("保持静默", prompt)

    def test_skelly_training_target_attack_and_sticky_stay(self) -> None:
        """Hub_PreRun TrainingTarget (Skelly) can be attacked via hubIntent.mode='attack_target', and stop alias normalizes to stay."""
        plan: dict[str, Any] = {}
        r_atk = dual.set_hub_intent(plan, mode="attack", target_id=420928, target_name="瑟勒米乌斯", attack_kind="attack")
        self.assertTrue(r_atk["ok"])
        self.assertEqual(plan["hubIntent"]["mode"], "attack_target")
        self.assertEqual(plan["hubIntent"]["attackKind"], "attack")

        # Far from Skelly -> approaches with hub_intent_goto_attack
        view_far = {
            "room": {"name": "Hub_PreRun", "inst": 1, "hubLocal": True},
            "hero": {"x": 100.0, "y": 100.0, "hp": 50, "maxHp": 50, "alive": True},
            "enemies": [],
            "interactables": {
                "all": [
                    {
                        "id": 420928,
                        "kind": "npc",
                        "type": "NPC_Skelly_01",
                        "displayName": "瑟勒米乌斯",
                        "trainingTarget": True,
                        "attackable": True,
                        "x": 500.0,
                        "y": 100.0,
                        "dist": 400.0,
                        "dx": 400.0,
                        "dy": 0.0,
                    }
                ],
                "inReach": [],
                "near": [
                    {
                        "id": 420928,
                        "kind": "npc",
                        "type": "NPC_Skelly_01",
                        "displayName": "瑟勒米乌斯",
                        "trainingTarget": True,
                        "attackable": True,
                        "x": 500.0,
                        "y": 100.0,
                        "dist": 400.0,
                        "dx": 400.0,
                        "dy": 0.0,
                    }
                ],
                "visible": [],
            },
        }
        obs_txt = cli.format_observe_text(view_far)
        self.assertIn("[可攻击练手]", obs_txt)

        ms = dual.MotorState()
        step_far = dual.compute_motor_step(view_far, plan, {}, ms, now=10.0)
        self.assertEqual(step_far["type"], "pad")
        self.assertEqual(step_far["reason"], "hub_intent_goto_attack")
        self.assertGreater(step_far["moveX"], 0.3)

        # Within range of Skelly -> fires primary attack aimed at Skelly
        view_near = dict(view_far)
        view_near["hero"] = {"x": 380.0, "y": 100.0, "hp": 50, "maxHp": 50, "alive": True}
        step_near = dual.compute_motor_step(view_near, plan, {}, ms, now=11.0)
        self.assertEqual(step_near["type"], "pad")
        self.assertEqual(step_near["reason"], "hub_intent_attack_target")
        self.assertEqual(step_near["tokens"], ("attack",))

        # Stop alias normalizes to stay and halts immediately
        r_stop = dual.set_hub_intent(plan, mode="stop")
        self.assertTrue(r_stop["ok"])
        self.assertEqual(plan["hubIntent"]["mode"], "stay")
        step_stop = dual.compute_motor_step(view_near, plan, {}, ms, now=11.2)
        self.assertEqual(step_stop["type"], "stop")
        self.assertEqual(step_stop["reason"], "hub_intent_stay")

    def test_steering_capability_detection_and_ondemand_screenshot(self) -> None:
        self.assertEqual(agy_client.SLOW_MODEL_DEFAULT, "gemini-4-neon-high")
        self.assertTrue(
            agy_client.detect_steering_support(
                {"result": {"agentCapabilities": {"_meta": {"steering": {"supported": True}}}}}
            )
        )
        self.assertFalse(
            agy_client.detect_steering_support(
                {"result": {"agentCapabilities": {"_meta": {"antigravity": {"tier": True}}}}}
            )
        )

        # On-demand boon screenshot: False when localized displayNames already exist, True if missing or forced
        complete_view = {
            "modals": {
                "boon": {
                    "options": [
                        {"index": 1, "name": "ApolloWeaponBoon", "displayName": "光耀打击"},
                        {"index": 2, "name": "ApolloSprintBoon", "displayName": "炫目奔行"},
                    ]
                }
            }
        }
        missing_name_view = {
            "modals": {"boon": {"options": [{"index": 1, "name": "ApolloWeaponBoon"}]}}
        }
        self.assertFalse(dual.needs_boon_screenshot(complete_view, force_image=False))
        self.assertTrue(dual.needs_boon_screenshot(complete_view, force_image=True))
        self.assertTrue(dual.needs_boon_screenshot(missing_name_view, force_image=False))

    def test_steer_preempts_inflight_stance_review_for_boon_modal(self) -> None:
        """Verify boon_modal interrupts an active low-priority stance_review on neon-high and discards stale output."""
        started_stale = threading.Event()
        cancel_ev = threading.Event()
        steer_prompts: list[str] = []

        class PreemptableMockSlowBrain:
            model_id = "gemini-4-neon-high"
            steer_mode = "session/cancel+preempt"

            def ask_json(self, prompt_text: str, image_path: Any = None,
                         priority: int = 0, timeout_sec: Any = None) -> dict[str, Any]:
                if "stance_review" in prompt_text or "combat_start" in prompt_text:
                    started_stale.set()
                    cancelled = cancel_ev.wait(timeout=4.0)
                    if cancelled:
                        return {"ok": False, "cancelled": True, "latencyMs": 15.0, "model": self.model_id, "steerMode": self.steer_mode}
                    return {
                        "ok": True,
                        "cancelled": False,
                        "latencyMs": 4000.0,
                        "data": {"thought": "不应该被写入的过时战局", "combatTactic": {"stance": "dodge_first"}},
                    }
                steer_prompts.append(prompt_text)
                return {
                    "ok": True,
                    "cancelled": False,
                    "latencyMs": 22.0,
                    "model": self.model_id,
                    "steerMode": self.steer_mode,
                    "data": {
                        "thought": "抢占成功!拿下光耀打击!",
                        "thoughtStance": "decision",
                        "combatTactic": {"stance": "high_dps"},
                        "boonDecision": {"opportunity": "9/1/1", "index": 2, "name": "ApolloWeaponBoon", "reason": "极速抢占决策"},
                    },
                }

            def steer_or_cancel(self, new_priority: int, steer_text: Any = None) -> dict[str, Any]:
                cancel_ev.set()
                return {"preempted": True, "mode": self.steer_mode, "newPriority": new_priority}

            def close(self) -> None:
                cancel_ev.set()

        class QuietMockFastBrain:
            model_id = "gemini-4-hydrogen-low"

            def ask_json(self, prompt_text: str, image_path: Any = None,
                         priority: int = 0, timeout_sec: Any = None) -> dict[str, Any]:
                return {"ok": True, "cancelled": False, "latencyMs": 5.0, "data": {"intent": "choose_boon", "boonChoiceIndex": 2}}

            def steer_or_cancel(self, new_priority: int, steer_text: Any = None) -> dict[str, Any]:
                return {"preempted": False, "mode": "session/cancel+preempt"}

            def close(self) -> None:
                pass

        with tempfile.TemporaryDirectory() as td:
            prof = Path(td) / "guest1"
            prof.mkdir(parents=True, exist_ok=True)
            client = cli.PlayerSeatClient(seat=1, profile_dir=prof, state_dir=Path(td) / "state")

            combat_obs = {
                "schema": 1, "connection": "joined", "seat": 1, "tick": 10,
                "room": {"name": "F_Combat01", "inst": 1, "encounterActive": True, "encounterDone": False},
                "hero": {"seat": 1, "x": 100, "y": 100, "hp": 30, "maxHp": 30, "alive": True},
                "enemies": [{"key": "e1", "type": "Wretch", "x": 220, "y": 100, "hp": 20, "maxHp": 40, "alive": True}],
                "rewards": [], "doors": [], "modals": {},
            }
            boon_obs = {
                "schema": 1, "connection": "joined", "seat": 1, "tick": 20,
                "room": {"name": "F_Combat01", "inst": 1, "encounterActive": False, "encounterDone": True},
                "hero": {"seat": 1, "x": 100, "y": 100, "hp": 30, "maxHp": 30, "alive": True},
                "enemies": [], "rewards": [], "doors": [],
                "modals": {
                    "boon": {
                        "opportunity": "9/1/1",
                        "loot": "ApolloUpgrade",
                        "options": [
                            {"index": 1, "name": "ApolloSprintBoon", "displayName": "炫目奔行", "rarity": "Common"},
                            {"index": 2, "name": "ApolloWeaponBoon", "displayName": "光耀打击", "rarity": "Epic"},
                        ],
                    }
                },
            }
            (prof / "player-observe.json").write_text(json.dumps(combat_obs), encoding="utf-8")

            chosen_indices: list[int] = []

            def sim_boon(choice: Any, opportunity: Any = None, timeout: float = 3.0) -> dict[str, Any]:
                chosen_indices.append(int(choice))
                granted_obs = dict(boon_obs)
                granted_obs["modals"] = {"lastGrant": {"seq": 1, "loot": "ApolloUpgrade", "name": "ApolloWeaponBoon"}}
                (prof / "player-observe.json").write_text(json.dumps(granted_obs), encoding="utf-8")
                return {"ok": True, "reply": "1 ok"}

            client.boon_choose = sim_boon  # type: ignore[method-assign]

            def trigger_boon_midflight() -> None:
                if started_stale.wait(timeout=3.0):
                    time.sleep(0.01)
                    (prof / "player-observe.json").write_text(json.dumps(boon_obs), encoding="utf-8")

            inj = threading.Thread(target=trigger_boon_midflight, daemon=True)
            inj.start()

            runner = dual.DualBrainRunner(
                client=client,
                fast_brain=QuietMockFastBrain(),
                slow_brain=PreemptableMockSlowBrain(),
                goal="clear_and_boon",
                max_seconds=8.0,
                slow_interval=0.15,
                fast_interval=0.15,
                boon_preview_sec=0.01,
                injected_skills={"fast": ["combat-tempo", "player-cli-contract"], "slow": ["boon-economy", "combat-tempo", "coop-briefing", "player-cli-contract"]},
                enable_voice=False,
            )
            summary = runner.run()
            inj.join(timeout=2.0)

            self.assertTrue(summary["goalAchieved"], summary)
            self.assertEqual(summary["slowModel"], "gemini-4-neon-high")
            self.assertGreaterEqual(summary["steersSent"], 1)
            self.assertGreaterEqual(summary["staleCancelled"], 1)
            self.assertEqual(summary["steerMode"], "session/cancel+preempt")
            self.assertEqual(chosen_indices, [2])
            self.assertTrue(any("[STEER INTERRUPT]" in p for p in steer_prompts))
            self.assertFalse(any("不应该被写入" in t["text"] for t in summary["thoughtsShown"]))
            self.assertLess(summary["boonDecisionE2ESec"], 3.0)


class TestDualShowcaseAndHubNavigation(unittest.TestCase):
    def test_hub_local_doors_use_offset_anti_stuck_and_room_intro(self) -> None:
        raw_main = {
            "schema": 1,
            "connection": "joined",
            "seat": 1,
            "room": {"name": "Hub_Main", "localHub": "Hub_Main", "hubLocal": True},
            "hero": {"seat": 1, "x": 100.0, "y": 100.0, "hp": 100, "maxHp": 100, "alive": True},
            "allies": [{"seat": 2, "key": "peer:2", "x": 140.0, "y": 100.0, "alive": True}],
            "doors": [
                {
                    "key": "hubdoor:391697",
                    "id": 391697,
                    "type": "PreRunExit",
                    "func": "DeathAreaSwitchRoom",
                    "targetMap": "Hub_PreRun",
                    "state": "unlocked",
                    "x": 900.0,
                    "y": 100.0,
                    "useX": 820.0,
                    "useY": 100.0,
                    "interactDistance": 250.0,
                    "interactable": True,
                }
            ],
            "modals": {},
        }
        view = cli.build_player_view(raw_main)
        self.assertEqual(view["doors"][0]["useDist"], 720.0)
        self.assertEqual(view["doors"][0]["useDx"], 720.0)
        txt = cli.format_observe_text(view)
        self.assertIn("hubLocal=True", txt)
        self.assertIn("to=Hub_PreRun", txt)

        ms = dual.MotorState()
        # 1. Pool greet hold on initial Hub_Main arrival
        s_greet = dual.compute_motor_step(view, {}, {}, ms, now=10.0, hub_greet_sec=2.0, navigate_hub=True)
        self.assertEqual(s_greet["type"], "stop")
        self.assertEqual(s_greet["reason"], "hub_pool_greet")

        # 2. Smooth MelinoeRun (tokens == ()) after greet window
        s_run = dual.compute_motor_step(view, {}, {}, ms, now=12.5, hub_greet_sec=2.0, navigate_hub=True)
        self.assertEqual(s_run["type"], "pad")
        self.assertEqual(s_run["tokens"], ())
        self.assertGreater(s_run["moveX"], 0.9)
        self.assertEqual(s_run["reason"], "hub_run_to_prerun")

        # 2b. D108: Deprecated hub_lane_bias never applies blind vector rotation in Crossroads
        ms_left = dual.MotorState()
        ms_right = dual.MotorState()
        s_l = dual.compute_motor_step(view, {}, {}, ms_left, now=10.0, hub_greet_sec=0.0, navigate_hub=True, hub_lane_bias=0.30)
        s_r = dual.compute_motor_step(view, {}, {}, ms_right, now=10.0, hub_greet_sec=0.0, navigate_hub=True, hub_lane_bias=-0.30)
        self.assertLess(abs(s_l["moveY"]), 0.05)
        self.assertLess(abs(s_r["moveY"]), 0.05)
        self.assertGreater(s_l["moveX"], 0.95)
        self.assertGreater(s_r["moveX"], 0.95)

        # 3. Anti-stuck detour (D108: strictly tokens == (), zero blind Dash in non-combat hub!)
        #    if hero doesn't make progress for >= 0.65s, and resumes normal running once the detour window ends.
        s_stuck = dual.compute_motor_step(view, {}, {}, ms, now=13.3, hub_greet_sec=2.0, navigate_hub=True)
        self.assertEqual(s_stuck["type"], "pad")
        self.assertEqual(s_stuck["reason"], "hub_unstuck_detour")
        self.assertEqual(s_stuck["tokens"], ())
        self.assertGreater(abs(s_stuck["moveY"]), 0.5)
        s_resume = dual.compute_motor_step(view, {}, {}, ms, now=14.1, hub_greet_sec=2.0, navigate_hub=True)
        self.assertEqual(s_resume["reason"], "hub_run_to_prerun")

        # 4. In Hub_PreRun, strictly prefer Underworld door (StartingBiome == 'F') over Surface ('N')
        raw_prerun = {
            "schema": 1,
            "connection": "joined",
            "seat": 1,
            "room": {"name": "Hub_PreRun", "localHub": "Hub_PreRun", "hubLocal": True},
            "hero": {"seat": 1, "x": 500.0, "y": 500.0, "hp": 100, "maxHp": 100, "alive": True},
            "doors": [
                {
                    "key": "hubdoor:555784", "id": 555784, "type": "SurfaceDoor",
                    "func": "UseEscapeDoor", "startingBiome": "N", "state": "unlocked",
                    "x": 510.0, "y": 500.0, "useX": 510.0, "useY": 500.0, "interactDistance": 250.0, "interactable": True,
                },
                {
                    "key": "hubdoor:420947", "id": 420947, "type": "UnderworldDoor",
                    "func": "UseEscapeDoor", "startingBiome": "F", "state": "unlocked",
                    "x": 650.0, "y": 400.0, "useX": 550.0, "useY": 570.0, "interactDistance": 350.0, "interactable": True,
                },
            ],
            "modals": {},
        }
        prerun_view = cli.build_player_view(raw_prerun)
        chosen = dual.select_hub_target_door("Hub_PreRun", prerun_view["doors"])
        self.assertIsNotNone(chosen)
        self.assertEqual(chosen["id"], 420947)
        s_depart = dual.compute_motor_step(prerun_view, {}, {}, ms, now=20.0, navigate_hub=True)
        self.assertEqual(s_depart["type"], "pad")
        self.assertEqual(s_depart["tokens"], ("interact",))
        self.assertEqual(s_depart["reason"], "hub_use_escape_door")

        # 5. Respect D098 roomIntroActive (no input jitter during Erebus magic circle / banner)
        intro_view = {
            "room": {"name": "F_Opening01", "hubLocal": False},
            "hero": {"seat": 1, "x": 100.0, "y": 100.0, "alive": True},
            "modals": {"roomIntroActive": True, "roomIntroFn": "RoomEntranceMaterialize", "roomIntroBanner": "Location_BiomeF"},
        }
        s_intro = dual.compute_motor_step(intro_view, {}, {}, ms, now=25.0, navigate_hub=True)
        self.assertEqual(s_intro["type"], "wait")
        self.assertEqual(s_intro["reason"], "room_intro_materialize")


class TestObstacleAvoidanceAndCornerEscape(unittest.TestCase):
    """Verify general real-time obstacle avoidance (blocked heading taboo, sustained corner escape, local taboo spots)."""

    @staticmethod
    def _step_with_obstacles(
        hx: float,
        hy: float,
        mx: float,
        my: float,
        speed: float,
        dt: float,
        obstacles: list[tuple[float, float, float, float]],
        radius: float = 20.0,
    ) -> tuple[float, float]:
        """Advance hero with axis-separated AABB collision (realistic wall sliding + dead-end trapping)."""
        def collides(px: float, py: float) -> bool:
            for x0, y0, x1, y1 in obstacles:
                if (x0 - radius) <= px <= (x1 + radius) and (y0 - radius) <= py <= (y1 + radius):
                    return True
            return False

        nx = hx + mx * speed * dt
        if not collides(nx, hy):
            hx = nx
        ny = hy + my * speed * dt
        if not collides(hx, ny):
            hy = ny
        return hx, hy

    def test_crossroads_concave_u_pocket_escape_and_goal_reach(self) -> None:
        """Hero trapped inside a U-shaped concave dead-end must back out, record taboo memory, arc around, and reach the door."""
        # Concave U-shaped pocket open ONLY toward -X (left), directly between hero (400, 500) and door (1150, 500):
        # Back wall at x in [500, 560], y in [340, 660]; top wing x in [240, 560], y in [340, 390]; bottom wing x in [240, 560], y in [610, 660]
        u_pocket = [
            (500.0, 340.0, 560.0, 660.0),  # East wall blocking straight +X path
            (240.0, 340.0, 560.0, 390.0),  # North wing trapping +60 deg attempts
            (240.0, 610.0, 560.0, 660.0),  # South wing trapping -60 deg attempts
        ]
        hx, hy = 400.0, 500.0
        door_x, door_y = 1150.0, 500.0
        ms = dual.MotorState()
        dt = 0.1
        now = 0.0
        reached_use = False
        saw_escape = False
        max_taboo_spots = 0
        max_blocked_headings = 0
        min_x_reached = hx

        for _ in range(260):  # up to 26.0s simulated at 10Hz (walk-only, zero blind dash)
            raw = {
                "schema": 1, "connection": "joined", "seat": 1,
                "room": {"name": "Hub_Main", "localHub": "Hub_Main", "hubLocal": True},
                "hero": {"seat": 1, "x": hx, "y": hy, "hp": 100, "maxHp": 100, "alive": True},
                "doors": [{
                    "key": "hubdoor:391697", "id": 391697, "type": "PreRunExit",
                    "func": "DeathAreaSwitchRoom", "targetMap": "Hub_PreRun", "state": "unlocked",
                    "x": door_x, "y": door_y, "useX": door_x, "useY": door_y,
                    "interactDistance": 220.0, "interactable": True,
                }],
                "modals": {},
            }
            view = cli.build_player_view(raw)
            act = dual.compute_motor_step(view, {}, {}, ms, now=now, hub_greet_sec=0.0, navigate_hub=True)
            max_taboo_spots = max(max_taboo_spots, len(ms.avoider.taboo_spots))
            max_blocked_headings = max(max_blocked_headings, len(ms.avoider.blocked_headings))
            if act.get("reason") == "hub_unstuck_detour":
                saw_escape = True
            if act.get("reason") == "hub_use_prerun_door":
                reached_use = True
                break
            if act["type"] == "pad":
                spd = 420.0 if ("dash" in tuple(act.get("tokens") or ())) else 300.0
                hx, hy = self._step_with_obstacles(hx, hy, act["moveX"], act["moveY"], spd, dt, u_pocket)
                min_x_reached = min(min_x_reached, hx)
            now += dt

        self.assertTrue(saw_escape, "Expected corner escape to engage inside U-pocket")
        self.assertGreaterEqual(max_blocked_headings, 2, "Expected multiple blocked heading sectors to be memorized")
        self.assertGreaterEqual(max_taboo_spots, 1, "Expected stuck coordinates to be recorded in local taboo obstacle memory")
        self.assertLess(min_x_reached, 240.0, "Expected sustained escape to pull completely out of the concave U-pocket mouth")
        self.assertTrue(reached_use, f"Hero failed to escape U-pocket and reach door; ended at ({hx:.1f}, {hy:.1f})")

    def test_dungeon_reward_and_combat_corner_escape(self) -> None:
        """Verify ObstacleAvoider also escapes dead-end barriers during dungeon reward pickup and combat kiting."""
        # L-shaped barrier blocking direct approach to a Boon reward
        barrier = [
            (480.0, 360.0, 530.0, 640.0),
            (320.0, 360.0, 530.0, 410.0),
        ]
        hx, hy = 410.0, 480.0
        rew_x, rew_y = 760.0, 480.0
        ms = dual.MotorState()
        dt = 0.1
        now = 0.0
        used_reward = False
        saw_detour = False

        for _ in range(140):
            raw = {
                "schema": 1, "connection": "joined", "seat": 1,
                "room": {"name": "F_Combat01", "inst": 2, "hubLocal": False, "encounterDone": True},
                "hero": {"seat": 1, "x": hx, "y": hy, "hp": 50, "maxHp": 50, "alive": True},
                "enemies": [],
                "rewards": [{"key": "r1", "type": "DemeterUpgrade", "state": "present", "x": rew_x, "y": rew_y, "interactable": True}],
                "doors": [], "modals": {},
            }
            view = cli.build_player_view(raw)
            act = dual.compute_motor_step(view, {}, {}, ms, now=now, navigate_hub=False)
            if act.get("reason") == "approach_reward_detour":
                saw_detour = True
            if act.get("reason") == "use_reward":
                used_reward = True
                break
            if act["type"] == "pad":
                spd = 420.0 if ("dash" in tuple(act.get("tokens") or ())) else 300.0
                hx, hy = self._step_with_obstacles(hx, hy, act["moveX"], act["moveY"], spd, dt, barrier)
            now += dt

        self.assertTrue(saw_detour, "Expected approach_reward_detour when blocked by dungeon barrier")
        self.assertTrue(used_reward, f"Expected hero to navigate around barrier to reward; ended at ({hx:.1f}, {hy:.1f})")

        # Combat kiting stuck against room wall should trigger kite_escape_*
        ms_combat = dual.MotorState()
        plan = {"combatTactic": {"stance": "balanced", "useDash": False, "useCast": False, "useSpecial": False}}
        combat_raw = {
            "schema": 1, "connection": "joined", "seat": 1,
            "room": {"name": "F_Combat02", "inst": 3, "hubLocal": False, "encounterActive": True},
            "hero": {"seat": 1, "x": 100.0, "y": 500.0, "hp": 50, "maxHp": 50, "alive": True},
            "enemies": [{"key": "e1", "type": "Wretch", "x": 210.0, "y": 500.0, "hp": 40, "maxHp": 40, "alive": True}],
            "rewards": [], "doors": [], "modals": {},
        }
        cview = cli.build_player_view(combat_raw)
        c1 = dual.compute_motor_step(cview, plan, {}, ms_combat, now=0.0)
        self.assertEqual(c1["reason"], "kite_balanced")
        # Hero stays pinned at (100, 500) for > 0.60s -> must trigger kite_escape_balanced
        c2 = dual.compute_motor_step(cview, plan, {}, ms_combat, now=0.70)
        self.assertEqual(c2["reason"], "kite_escape_balanced")
        self.assertGreaterEqual(len(ms_combat.avoider.blocked_headings), 1)
        self.assertGreaterEqual(len(ms_combat.avoider.taboo_spots), 1)

    def test_navigator_online_occupancy_grid_and_astar_reroute(self) -> None:
        """Verify standalone tools/player/navigator.py builds free/blocked cells, runs A*, and honors navOverride."""
        import navigator as nav_mod

        nav = nav_mod.LocalNavigator()
        nav.sync_room("Hub_Main:1")
        # Mark hero's current cell as free and paint a vertical wall of blocked cells directly between hero and goal
        nav.observe_pose(100.0, 300.0, now=0.0, target_key="door:1", target_dist=600.0, actively_navigating=True)
        self.assertGreaterEqual(len(nav.free_cells), 1)
        for wy in (150.0, 225.0, 300.0, 375.0, 450.0):
            nav.blocked_cells[nav._to_cell(250.0, wy)] = 30.0
        # Steer from (100, 300) toward (650, 300) -> A* must route vertically around the blocked wall
        mx, my, escaping, _ = nav.steer(100.0, 300.0, 1.0, 0.0, now=0.1, target_x=650.0, target_y=300.0)
        self.assertFalse(escaping)
        self.assertGreater(nav.last_astar_path_len, 2, "Expected online A* to compute multi-cell detour around blocked wall")
        self.assertGreater(abs(my), 0.25, f"Expected A* lookahead to deflect around wall, got ({mx:.2f}, {my:.2f})")

        # Fast-brain steer_dir override (detourDirection=south) steers +Y until expiry
        ov = {"detourDirection": "south", "expiresAt": 5.0, "reason": "绕开药架"}
        mx2, my2, _, _ = nav.steer(100.0, 300.0, 1.0, 0.0, now=0.2, nav_override=ov)
        self.assertGreater(my2, 0.85, f"Expected navOverride south to steer +Y, got ({mx2:.2f}, {my2:.2f})")

    def test_forbid_dash_into_blocked_stump_or_wall(self) -> None:
        """D105: Navigator must refuse dashing (Rush) into known blocked wall/stump sectors."""
        import navigator as nav_mod

        nav = nav_mod.LocalNavigator()
        nav.sync_room("F_Combat01:5")
        # Simulate stalling into a stump at east (+X) from (500, 500)
        nav.steer(500.0, 500.0, 1.0, 0.0, now=0.0, allow_escape=False)
        nav.steer(500.0, 500.0, 1.0, 0.0, now=0.65, allow_escape=False)
        self.assertTrue(nav.is_heading_blocked(1.0, 0.0, 500.0, 500.0, now=0.70))
        self.assertFalse(nav.is_heading_blocked(0.0, 1.0, 500.0, 500.0, now=0.70))

        # Attempting to dash east into the stump must strip "dash"
        filtered = nav.filter_dash(500.0, 500.0, 1.0, 0.0, ("dash",), now=0.70)
        self.assertNotIn("dash", filtered)
        self.assertEqual(nav.dash_blocked_count, 1)

        # Dashing south (clear sector) remains allowed
        ok_dash = nav.filter_dash(500.0, 500.0, 0.0, 1.0, ("dash",), now=0.70)
        self.assertIn("dash", ok_dash)

    def test_side_by_side_comparison_png_stitcher_and_tps_metrics(self) -> None:
        """D105: Verify pure-Python [t-3s | now] comparison PNG stitcher and ACP usage TPS extraction."""
        w, h = 16, 10
        left_rgb = bytes([20, 40, 200] * (w * h))
        right_rgb = bytes([200, 50, 30] * (w * h))
        with tempfile.TemporaryDirectory() as td:
            out = Path(td) / "cmp.png"
            res = window_capture.write_comparison_png(left_rgb, right_rgb, w, h, out, divider_px=4)
            self.assertTrue(res["ok"])
            self.assertEqual(res["width"], w * 2 + 4)
            self.assertEqual(res["height"], h)
            raw = out.read_bytes()
            self.assertTrue(raw.startswith(b"\x89PNG\r\n\x1a\n"))

        m_acp = agy_client.extract_usage_metrics({"outputTokens": 120, "thoughtTokens": 30, "inputTokens": 500}, '{"ok":true}', 2000.0)
        self.assertEqual(m_acp["usageSource"], "acp")
        self.assertEqual(m_acp["outputTokens"], 150)
        self.assertEqual(m_acp["tps"], 75.0)
        m_est = agy_client.extract_usage_metrics({}, '{"tool":"steer_dir","steerDirection":"south"}', 1000.0)
        self.assertEqual(m_est["usageSource"], "estimated")
        self.assertGreater(m_est["outputTokens"], 0)
        self.assertGreater(m_est["tps"], 0.0)

    def test_d105_fast_brain_hub_always_on_efficiency_and_strict_interact_boundary(self) -> None:
        """D105: FastBrain runs in Hub_Main with eta_move + dual-frame PNG, NEVER presses Use; SlowBrain executes interact."""
        fast_calls: list[dict[str, Any]] = []
        slow_calls: list[dict[str, Any]] = []
        cmp_seen = threading.Event()
        arrived_seen = threading.Event()
        use_buttons_before_slow: list[int] = []
        slow_authorized = threading.Event()

        class D105MockFastBrain:
            model_id = "gemini-4-hydrogen-low"

            def ask_json(self, prompt_text: str, image_path: Any = None,
                         priority: int = 0, timeout_sec: Any = None) -> dict[str, Any]:
                fast_calls.append({"prompt": prompt_text, "image_path": image_path})
                if image_path:
                    cmp_seen.set()
                # Deliberately attempt forbidden `interact` on first turn to verify runner strips it!
                tool = "interact" if len(fast_calls) == 1 else "steer_dir"
                return {
                    "ok": True,
                    "cancelled": False,
                    "latencyMs": 15.0,
                    "outputTokens": 25,
                    "tps": 1666.7,
                    "data": {"tool": tool, "steerDirection": "south", "durationSec": 2.0, "reason": "避开障碍"},
                }

            def steer_or_cancel(self, new_priority: int, steer_text: Any = None) -> dict[str, Any]:
                return {"preempted": False, "mode": "session/cancel+preempt"}

            def close(self) -> None:
                pass

        class D105MockSlowBrain:
            model_id = "gemini-4-neon-high"
            steer_mode = "session/cancel+preempt"

            def ask_json(self, prompt_text: str, image_path: Any = None,
                         priority: int = 0, timeout_sec: Any = None) -> dict[str, Any]:
                slow_calls.append({"prompt": prompt_text, "image_path": image_path, "priority": priority})
                if "arrived_interact" in prompt_text:
                    arrived_seen.set()
                    slow_authorized.set()
                    return {
                        "ok": True,
                        "cancelled": False,
                        "latencyMs": 20.0,
                        "outputTokens": 36,
                        "data": {
                            "thought": "到位啦，由慢脑亲自推门进备战区!",
                            "thoughtStance": "decision",
                            "combatTactic": {"stance": "balanced"},
                            "interact": {"targetId": 391697, "targetKind": "door", "reason": "进入备战区"},
                        },
                    }
                return {
                    "ok": True,
                    "cancelled": False,
                    "latencyMs": 15.0,
                    "outputTokens": 24,
                    "data": {
                        "thought": "出发前往备战区!",
                        "combatTactic": {"stance": "balanced"},
                        "directFast": {"objective": "go_to_door", "targetId": 391697, "targetKind": "door"},
                    },
                }

            def steer_or_cancel(self, new_priority: int, steer_text: Any = None) -> dict[str, Any]:
                return {"preempted": False, "mode": self.steer_mode}

            def close(self) -> None:
                pass

        with tempfile.TemporaryDirectory() as td:
            prof = Path(td) / "guest1"
            prof.mkdir(parents=True, exist_ok=True)
            client = cli.PlayerSeatClient(seat=1, profile_dir=prof, state_dir=Path(td) / "state")

            # Stage 1: hero far from door & stuck (eta_move -> 0) so FastBrain runs in Hub_Main with comparison PNG
            far_obs = {
                "schema": 1, "connection": "joined", "seat": 1, "tick": 1,
                "room": {"name": "Hub_Main", "localHub": "Hub_Main", "hubLocal": True},
                "hero": {"seat": 1, "x": 3420.0, "y": 7107.0, "hp": 100, "maxHp": 100, "alive": True, "inputAllowed": True},
                "doors": [{
                    "key": "hubdoor:391697", "id": 391697, "type": "PreRunExit",
                    "func": "DeathAreaSwitchRoom", "targetMap": "Hub_PreRun", "state": "unlocked",
                    "x": 7823.0, "y": 10891.0, "useX": 7823.0, "useY": 10891.0,
                    "interactDistance": 250.0, "interactable": True,
                }],
                "modals": {},
            }
            near_obs = json.loads(json.dumps(far_obs))
            near_obs["hero"]["x"], near_obs["hero"]["y"] = 7760.0, 10840.0
            (prof / "player-observe.json").write_text(json.dumps(far_obs), encoding="utf-8")

            rgb_frame = {"ok": True, "rgb": bytes([40, 80, 120] * (16 * 10)), "width": 16, "height": 10}
            client.capture_frame_rgb = lambda max_width=400: dict(rgb_frame)  # type: ignore[method-assign]
            orig_send = client.send_intent

            def spy_intent(mx: float, my: float, tokens: Any = None, seconds: float = 0.35, aim_deg: Any = None) -> dict[str, Any]:
                toks = cli.normalize_intent_tokens(tokens)
                if not slow_authorized.is_set() and ("interact" in toks):
                    use_buttons_before_slow.append(1)
                return orig_send(mx, my, tokens=tokens, seconds=seconds, aim_deg=aim_deg)

            client.send_intent = spy_intent  # type: ignore[method-assign]
            client.nav_point = lambda x, y, r=115.0, timeout=0.65, continue_to_goal=False: {"ok": True}  # type: ignore[method-assign]
            client.nav_stop = lambda timeout=0.5: {"ok": True}  # type: ignore[method-assign]
            stop_ev = threading.Event()
            runner = dual.DualBrainRunner(
                client=client,
                fast_brain=D105MockFastBrain(),
                slow_brain=D105MockSlowBrain(),
                goal="hub_to_first_combat_and_boon",
                max_seconds=8.0,
                fast_interval=0.1,
                hub_greet_sec=0.0,
                require_slow_interact=True,
                interact_fallback_sec=6.0,
                enable_voice=False,
                external_stop=stop_ev,
            )

            def driver() -> None:
                # Wait until FastBrain ran in Hub_Main with low etaMove + comparison PNG, then move hero to door
                cmp_seen.wait(timeout=3.8)
                (prof / "player-observe.json").write_text(json.dumps(near_obs), encoding="utf-8")
                if arrived_seen.wait(timeout=2.5):
                    time.sleep(0.15)
                stop_ev.set()

            t_drv = threading.Thread(target=driver, daemon=True)
            t_drv.start()
            summary = runner.run()
            t_drv.join(timeout=1.0)

            self.assertGreaterEqual(summary["fastCalls"], 2, "FastBrain must run continuously in Hub_Main")
            self.assertGreaterEqual(summary["comparisonScreenshotsCaptured"], 1, "Expected [t-3s|now] dual-frame PNG on low etaMove")
            self.assertIn("arrived", summary["fastToolsExecuted"], "Forbidden FastBrain `interact` must be stripped to `arrived`")
            self.assertEqual(use_buttons_before_slow, [], "FastBrain must NEVER press Use before SlowBrain authorizes interact")
            self.assertGreaterEqual(summary["slowInteractsExecuted"], 1, "SlowBrain must execute interact on arrived_interact")
            self.assertGreater(summary["fastOutputTokens"], 0)
            self.assertGreater(summary["slowOutputTokens"], 0)
            self.assertGreater(summary.get("fastTps", 0), 0.0)
            self.assertGreater(summary.get("slowTps", 0), 0.0)
            self.assertTrue(any("etaMove" in c["prompt"] for c in fast_calls))
            self.assertTrue(any("触发: arrived_interact" in c["prompt"] for c in slow_calls))


    def test_game_event_stream_steers_slow_brain_with_coalescing(self) -> None:
        """D105: Routine events[] coalesce (~0.35s) while critical events (dialogue_open/boon_open) steer immediately."""
        slow_prompts: list[str] = []
        steer_calls: list[dict[str, Any]] = []
        first_turn_started = threading.Event()
        critical_done = threading.Event()

        class EventMockFastBrain:
            model_id = "gemini-4-hydrogen-low"

            def ask_json(self, prompt_text: str, image_path: Any = None,
                         priority: int = 0, timeout_sec: Any = None) -> dict[str, Any]:
                return {"ok": True, "cancelled": False, "latencyMs": 10.0, "outputTokens": 12, "data": {"tool": "combat_engage"}}

            def steer_or_cancel(self, new_priority: int, steer_text: Any = None) -> dict[str, Any]:
                return {"preempted": False, "mode": "session/cancel+preempt"}

            def close(self) -> None:
                pass

        class EventMockSlowBrain:
            model_id = "gemini-4-neon-high"
            steer_mode = "session/cancel+preempt"

            def __init__(self) -> None:
                self._cancel = threading.Event()
                self._active_prio = -1

            def ask_json(self, prompt_text: str, image_path: Any = None,
                         priority: int = 0, timeout_sec: Any = None) -> dict[str, Any]:
                self._cancel.clear()
                self._active_prio = priority
                slow_prompts.append(prompt_text)
                if "触发: dialogue_open" in prompt_text or "触发: boon_modal" in prompt_text:
                    critical_done.set()
                    return {
                        "ok": True, "cancelled": False, "latencyMs": 12.0, "outputTokens": 28,
                        "data": {
                            "thought": "阿波罗来送祝福啦喵!",
                            "thoughtStance": "decision",
                            "combatTactic": {"stance": "balanced"},
                            "dialogueDecision": {"op": "advance", "reason": "继续剧情"},
                        },
                    }
                first_turn_started.set()
                if self._cancel.wait(timeout=1.2):
                    return {"ok": False, "cancelled": True, "latencyMs": 20.0, "steerMode": self.steer_mode}
                return {
                    "ok": True, "cancelled": False, "latencyMs": 15.0, "outputTokens": 20,
                    "data": {"thought": "听见赫卡忒叮嘱啦喵~", "combatTactic": {"stance": "balanced"}},
                }

            def steer_or_cancel(self, new_priority: int, steer_text: Any = None) -> dict[str, Any]:
                steer_calls.append({"priority": new_priority, "text": steer_text})
                if new_priority > self._active_prio:
                    self._cancel.set()
                    return {"preempted": True, "mode": self.steer_mode}
                return {"preempted": False, "mode": self.steer_mode}

            def close(self) -> None:
                pass

        with tempfile.TemporaryDirectory() as td:
            prof = Path(td) / "guest1"
            prof.mkdir(parents=True, exist_ok=True)
            client = cli.PlayerSeatClient(seat=1, profile_dir=prof, state_dir=Path(td) / "state")
            base_obs = {
                "schema": 1, "connection": "joined", "seat": 1, "tick": 1,
                "room": {"name": "F_Opening01", "inst": 2, "hubLocal": False, "encounterActive": False},
                "hero": {"seat": 1, "x": 500.0, "y": 500.0, "hp": 50, "maxHp": 50, "alive": True, "inputAllowed": True},
                "enemies": [], "rewards": [], "doors": [], "modals": {},
                "events": [
                    {"seq": 1, "kind": "room_change", "ts": 1.0, "room": "F_Opening01", "summary": "进入房间 F_Opening01"},
                    {"seq": 2, "kind": "banner", "ts": 1.05, "room": "F_Opening01", "summary": "区域横幅 厄瑞波斯"},
                    {"seq": 3, "kind": "speech", "ts": 1.10, "room": "F_Opening01", "summary": "语音播报 /VO/Melinoe_001"},
                ],
            }
            (prof / "player-observe.json").write_text(json.dumps(base_obs), encoding="utf-8")

            stop_ev = threading.Event()
            runner = dual.DualBrainRunner(
                client=client,
                fast_brain=EventMockFastBrain(),
                slow_brain=EventMockSlowBrain(),
                goal="duration",
                max_seconds=6.0,
                fast_interval=1.5,
                enable_voice=False,
                external_stop=stop_ev,
            )
            runner._event_coalesce_sec = 0.05

            def driver() -> None:
                # Wait for coalesced routine event turn to begin, then push critical dialogue_open -> must steer!
                if first_turn_started.wait(timeout=2.0):
                    crit_obs = json.loads(json.dumps(base_obs))
                    crit_obs["modals"]["dialogue"] = {"shared": True, "data": {"sp": "Hecate", "n": 1}}
                    crit_obs["events"].append(
                        {"seq": 4, "kind": "dialogue_open", "ts": 1.5, "room": "F_Opening01", "summary": "对话 Hecate"}
                    )
                    (prof / "player-observe.json").write_text(json.dumps(crit_obs), encoding="utf-8")
                    critical_done.wait(timeout=2.0)
                    time.sleep(0.03)
                stop_ev.set()

            t = threading.Thread(target=driver, daemon=True)
            t.start()
            summary = runner.run()
            t.join(timeout=1.0)

            self.assertEqual(summary["gameEventsProcessed"], 4)
            self.assertEqual(summary["eventSteersTriggered"], 2, "Routine batch (seq 1..3) should coalesce into 1 turn, critical seq 4 into 2nd turn")
            self.assertGreaterEqual(summary["steersSent"], 1, "Critical dialogue_open must steer/preempt active routine turn")
            self.assertTrue(any("=== 游戏推送事件流 ===" in p and "#2 banner" in p and "#3 speech" in p for p in slow_prompts))
            self.assertTrue(any("触发: dialogue_open" in p and "#4 dialogue_open" in p for p in slow_prompts))

    def test_dynamic_slow_model_tier_routing_and_room_scoped_interact_parity(self) -> None:
        """Run 8 optimization: routine/boon/interact triggers route to gemini-4-neon-low via ~1ms set_model; heavy decisions escalate."""
        # 1. Verify trigger -> thinking-tier routing table
        for trig in ("arrived_interact", "boon_modal", "reward_ready", "erebus_enter", "hub_prerun", "hub_greet", "game_event", "combat_start", "room_clear"):
            self.assertEqual(
                dual.resolve_slow_model_for_trigger(trig, {}, base_model=agy_client.SLOW_MODEL_HIGH),
                agy_client.SLOW_MODEL_LOW,
                f"Expected {trig} to route to gemini-4-neon-low",
            )
        # Multi-item shop escalates to high; single-item shop uses medium
        self.assertEqual(
            dual.resolve_slow_model_for_trigger(
                "shop_modal",
                {"shopItems": [{"id": 1, "interactable": True}, {"id": 2, "interactable": True}]},
                base_model=agy_client.SLOW_MODEL_HIGH,
            ),
            agy_client.SLOW_MODEL_HIGH,
        )
        self.assertEqual(
            dual.resolve_slow_model_for_trigger(
                "shop_modal",
                {"shopItems": [{"id": 1, "interactable": True}]},
                base_model=agy_client.SLOW_MODEL_HIGH,
            ),
            agy_client.SLOW_MODEL_MEDIUM,
        )
        # Branching dialogue escalates to high; linear dialogue stays low
        self.assertEqual(
            dual.resolve_slow_model_for_trigger(
                "dialogue_open",
                {"modals": {"dialogue": {"shared": True, "data": {"choices": ["A", "B"]}}}},
                base_model=agy_client.SLOW_MODEL_HIGH,
            ),
            agy_client.SLOW_MODEL_HIGH,
        )
        self.assertEqual(
            dual.resolve_slow_model_for_trigger(
                "dialogue_open",
                {"modals": {"dialogue": {"shared": True, "data": {"sp": "Hecate", "n": 1}}}},
                base_model=agy_client.SLOW_MODEL_HIGH,
            ),
            agy_client.SLOW_MODEL_LOW,
        )
        # Multi-door choice escalates to medium; single door stays low
        self.assertEqual(
            dual.resolve_slow_model_for_trigger(
                "door_choice",
                {"doors": [{"id": 1, "interactable": True}, {"id": 2, "interactable": True}]},
                base_model=agy_client.SLOW_MODEL_HIGH,
            ),
            agy_client.SLOW_MODEL_MEDIUM,
        )
        # Custom non-neon base model is preserved verbatim
        self.assertEqual(
            dual.resolve_slow_model_for_trigger("boon_modal", {}, base_model="custom-model-v1"),
            "custom-model-v1",
        )

        # 2. Verify AgyBrainSession._ensure_model sends session/set_model and counts switches without restart
        sess = agy_client.AgyBrainSession(model_id=agy_client.SLOW_MODEL_HIGH, name="test-tier")
        sess._session_id = "sid-1"
        sess._current_model_id = agy_client.SLOW_MODEL_HIGH
        rpc_log: list[tuple[str, dict[str, Any]]] = []

        def fake_rpc(method: str, params: dict[str, Any], timeout: float, **kwargs: Any) -> tuple[dict[str, Any], str, bool]:
            rpc_log.append((method, params))
            return {"result": {}}, "", False

        sess._rpc = fake_rpc  # type: ignore[method-assign]
        sess._ensure_model(agy_client.SLOW_MODEL_LOW)
        sess._ensure_model(agy_client.SLOW_MODEL_LOW)  # no-op when unchanged
        sess._ensure_model(agy_client.SLOW_MODEL_HIGH)
        self.assertEqual(len(rpc_log), 2)
        self.assertEqual(rpc_log[0], ("session/set_model", {"sessionId": "sid-1", "modelId": agy_client.SLOW_MODEL_LOW}))
        self.assertEqual(rpc_log[1], ("session/set_model", {"sessionId": "sid-1", "modelId": agy_client.SLOW_MODEL_HIGH}))
        self.assertEqual(sess.model_switches, 2)

        # 3. Verify DualBrainRunner passes model_id=gemini-4-neon-low for arrived_interact & boon_modal
        #    and resets arrived_since on room change so fallback never leaks across rooms.
        seen_models: list[tuple[str, str | None]] = []
        boon_done = threading.Event()

        class TierMockFastBrain:
            model_id = agy_client.FAST_MODEL_DEFAULT

            def ask_json(self, prompt_text: str, image_path: Any = None, priority: int = 0, timeout_sec: Any = None, model_id: Any = None) -> dict[str, Any]:
                return {"ok": True, "cancelled": False, "latencyMs": 10.0, "outputTokens": 12, "data": {"tool": "arrived"}}

            def steer_or_cancel(self, new_priority: int, steer_text: Any = None) -> dict[str, Any]:
                return {"preempted": False, "mode": "session/cancel+preempt"}

            def close(self) -> None:
                pass

        class TierMockSlowBrain:
            model_id = agy_client.SLOW_MODEL_HIGH
            steer_mode = "session/cancel+preempt"
            model_switches = 1

            def ask_json(self, prompt_text: str, image_path: Any = None, priority: int = 0, timeout_sec: Any = None, model_id: Any = None) -> dict[str, Any]:
                trig = "boon_modal" if "触发: boon_modal" in prompt_text else ("arrived_interact" if "触发: arrived_interact" in prompt_text else "other")
                seen_models.append((trig, model_id))
                if trig == "boon_modal":
                    return {
                        "ok": True, "cancelled": False, "latencyMs": 15.0, "outputTokens": 24, "model": model_id,
                        "data": {
                            "thought": "秒选冰霜打击喵!", "thoughtStance": "decision",
                            "combatTactic": {"stance": "high_dps"},
                            "boonDecision": {"opportunity": "23/1/1", "index": 1, "name": "DemeterWeaponBoon", "reason": "核心普攻"},
                        },
                    }
                return {
                    "ok": True, "cancelled": False, "latencyMs": 12.0, "outputTokens": 20, "model": model_id,
                    "data": {
                        "thought": "慢脑亲自开祝福啦喵!", "thoughtStance": "decision",
                        "combatTactic": {"stance": "high_dps"},
                        "interact": {"targetId": "r1", "targetKind": "reward", "reason": "打开祝福"},
                    },
                }

            def steer_or_cancel(self, new_priority: int, steer_text: Any = None) -> dict[str, Any]:
                return {"preempted": False, "mode": self.steer_mode}

            def close(self) -> None:
                pass

        with tempfile.TemporaryDirectory() as td:
            prof = Path(td) / "guest1"
            prof.mkdir(parents=True, exist_ok=True)
            client = cli.PlayerSeatClient(seat=1, profile_dir=prof, state_dir=Path(td) / "state")
            stage = {"s": "reward"}

            def write_obs() -> None:
                modals: dict[str, Any] = {}
                rewards: list[dict[str, Any]] = []
                if stage["s"] == "reward":
                    rewards = [{"key": "r1", "id": 101, "type": "DemeterUpgrade", "state": "present", "x": 520.0, "y": 500.0, "interactable": True}]
                elif stage["s"] == "boon":
                    modals["boon"] = {
                        "opportunity": "23/1/1", "loot": "DemeterUpgrade",
                        "options": [{"index": 1, "name": "DemeterWeaponBoon", "displayName": "冰霜打击", "rarity": "Common"}],
                    }
                obs = {
                    "schema": 1, "connection": "joined", "seat": 1, "tick": 10,
                    "room": {"name": "F_Opening02", "inst": 23, "hubLocal": False, "encounterActive": False},
                    "hero": {"seat": 1, "x": 500.0, "y": 500.0, "hp": 30, "maxHp": 30, "alive": True, "inputAllowed": True},
                    "enemies": [], "rewards": rewards, "doors": [], "modals": modals,
                }
                (prof / "player-observe.json").write_text(json.dumps(obs), encoding="utf-8")

            def sim_intent(mx: float, my: float, tokens: Any = None, seconds: float = 0.25, aim_deg: Any = None) -> dict[str, Any]:
                toks = cli.normalize_intent_tokens(tokens)
                if ("interact" in toks) and stage["s"] == "reward":
                    stage["s"] = "boon"
                    write_obs()
                return {"ok": True}

            def sim_boon(idx: int) -> dict[str, Any]:
                stage["s"] = "done"
                write_obs()
                boon_done.set()
                return {"ok": True}

            client.send_intent = sim_intent  # type: ignore[method-assign]
            client.boon_choose = sim_boon  # type: ignore[method-assign]
            write_obs()
            stop_ev = threading.Event()
            runner = dual.DualBrainRunner(
                client=client, fast_brain=TierMockFastBrain(), slow_brain=TierMockSlowBrain(),
                goal="duration", max_seconds=5.0, fast_interval=0.2, boon_preview_sec=0.01,
                require_slow_interact=True, interact_fallback_sec=8.0, enable_voice=False, external_stop=stop_ev,
            )

            def stopper() -> None:
                if boon_done.wait(timeout=3.5):
                    time.sleep(0.05)
                stop_ev.set()

            t = threading.Thread(target=stopper, daemon=True)
            t.start()
            summary = runner.run()
            t.join(timeout=1.0)

            self.assertEqual(summary["slowInteractsExecuted"], 1, "SlowBrain must execute reward interact without fallback")
            self.assertEqual(summary["fallbackInteractsExecuted"], 0)
            self.assertTrue(summary["boonChosen"])
            self.assertIn(("arrived_interact", agy_client.SLOW_MODEL_LOW), seen_models)
            self.assertIn(("boon_modal", agy_client.SLOW_MODEL_LOW), seen_models)
            self.assertGreaterEqual(summary["slowModelCounts"].get(agy_client.SLOW_MODEL_LOW, 0), 2)

    def test_d107_radar_grid_ingestion_open_deflection_and_forbid_blocked_dash(self) -> None:
        """D107: 8-dir nearbyClearance populates occupancy grid, deflects smoothly to open sectors, forbids dash into blocked dirs, and sidesteps on blocked projectile LOS."""
        import navigator as nav_mod

        nav = nav_mod.LocalNavigator()
        nav.sync_room("Hub_Main:1")
        radar = {
            "blocked": ["E", "NE", "SE"],
            "open": ["S", "SW", "W", "NW", "N"],
            "freeDistPx": {"N": 220, "NE": 0, "E": 0, "SE": 100, "S": 220, "SW": 220, "W": 220, "NW": 220},
            "targetProjectileLos": False,
        }
        nav.ingest_radar(500.0, 500.0, radar, now=1.0)
        # Blocked directions must be written into live occupancy grid
        self.assertGreaterEqual(len(nav.blocked_cells), 2)
        self.assertIn(nav._to_cell(595.0, 500.0), nav.blocked_cells)

        # Strictly forbid Dash into radar-blocked directions (E, NE, SE)
        for dx, dy in ((1.0, 0.0), (0.707, -0.707), (0.707, 0.707)):
            filtered = nav.filter_dash(500.0, 500.0, dx, dy, ("dash",), now=1.1)
            self.assertNotIn("dash", filtered, f"Dash must be blocked for radar-blocked vec ({dx},{dy})")
        self.assertEqual(nav.dash_blocked_count, 3)

        # Open direction (S) remains allowed for Dash
        ok_dash = nav.filter_dash(500.0, 500.0, 0.0, 1.0, ("dash",), now=1.1)
        self.assertIn("dash", ok_dash)

        # Steering east into blocked sector immediately deflects into open S/N direction without waiting for stall
        sx, sy, escaping, _ = nav.steer(500.0, 500.0, 1.0, 0.0, now=1.1, allow_escape=True)
        self.assertFalse(escaping)
        self.assertGreater(abs(sy), 0.55, f"Expected immediate radar deflection away from blocked E, got ({sx:.2f},{sy:.2f})")

        # Combat targetProjectileLos=False triggers smooth open-sector sidestep (`clear_los_*`)
        ms = dual.MotorState()
        combat_raw = {
            "schema": 1, "connection": "joined", "seat": 1,
            "room": {"name": "F_Combat01", "inst": 2, "hubLocal": False, "encounterActive": True},
            "hero": {"seat": 1, "x": 500.0, "y": 500.0, "hp": 30, "maxHp": 30, "alive": True},
            "nearbyClearance": radar,
            "enemies": [{"key": "e1", "id": 10, "type": "Wretch", "x": 760.0, "y": 500.0, "hp": 40, "maxHp": 40, "alive": True}],
            "rewards": [], "doors": [], "modals": {},
        }
        cview = cli.build_player_view(combat_raw)
        step = dual.compute_motor_step(cview, {"combatTactic": {"stance": "balanced", "useDash": False, "useCast": False}}, {}, ms, now=1.2)
        self.assertEqual(step["reason"], "clear_los_balanced")
        self.assertGreater(abs(step["moveY"]), 0.5)

    def test_d107_viewport_tiering_inreach_interact_guard_and_zero_enemy_attack_leak(self) -> None:
        """D107: Viewport filtering, inReach/near/visible tiering, inReach-only SlowBrain interact, offscreen lore explore, and zero enemy attack/AI leak."""
        raw = {
            "schema": 1, "connection": "joined", "seat": 1,
            "room": {"name": "Hub_Main", "localHub": "Hub_Main", "hubLocal": True},
            "viewport": {"centerX": 1000.0, "centerY": 1000.0, "halfW": 1050.0, "halfH": 650.0},
            "hero": {"seat": 1, "x": 1000.0, "y": 1000.0, "hp": 30, "maxHp": 30, "alive": True, "inputAllowed": True},
            "nearbyClearance": {"blocked": ["N"], "open": ["SE", "S", "E"], "freeDistPx": {"N": 0, "SE": 220, "S": 220, "E": 220}},
            "enemies": [
                {
                    "key": "e_vis", "id": 1, "type": "Wretch", "x": 1300.0, "y": 1000.0, "hp": 40, "maxHp": 40, "armor": 5, "alive": True,
                    "act": {"weapon": "SecretSlam", "phase": "windup"}, "skills": ["Slam"], "aiState": "Charging", "cooldowns": {"slam": 1.2},
                },
                {"key": "e_far", "id": 2, "type": "OffscreenMob", "x": 3500.0, "y": 1000.0, "hp": 40, "maxHp": 40, "alive": True},
            ],
            "npcs": [{"key": "npc1", "id": 11, "type": "Hecate", "x": 1120.0, "y": 1000.0, "interactable": True}],  # 120px -> inReach
            "shopItems": [{"key": "s1", "id": 22, "type": "Cauldron", "x": 1350.0, "y": 1000.0, "interactable": True}],  # 350px -> near
            "rewards": [{"key": "r1", "id": 33, "type": "DemeterUpgrade", "state": "present", "x": 1800.0, "y": 1000.0, "interactable": True}],  # 800px -> visible
            "doors": [{"key": "door:999001", "id": 999001, "type": "LockedExit", "func": "UseExitDoor", "state": "locked", "x": 4500.0, "y": 4200.0, "useX": 4500.0, "useY": 4200.0, "interactable": False}],  # locked non-hub offscreen door
            "modals": {},
        }
        view = cli.build_player_view(raw)
        # 1. Viewport filters offscreen enemy & strictly strips internal attack/AI/cooldown keys
        self.assertEqual(len(view["enemies"]), 1)
        en = view["enemies"][0]
        self.assertEqual(en["key"], "e_vis")
        for forbidden in ("act", "skills", "attacks", "aiState", "cooldowns", "abilities", "behavior"):
            self.assertNotIn(forbidden, en)
        obs_txt = cli.format_observe_text(view)
        fast_txt = cli.format_fast_observe_text(view)
        self.assertNotIn("SecretSlam", obs_txt)
        self.assertNotIn("SecretSlam", fast_txt)
        self.assertIn("NearbyClearance:", fast_txt)

        # 2. Interactables strictly tiered into inReach (<=180), near (180-550), visible (>550 inside viewport); locked non-hub offscreen door excluded, while unlocked/hub_door offscreen doors are kept room-wide
        inter = view["interactables"]
        self.assertEqual([x["id"] for x in inter["inReach"]], [11])
        self.assertEqual([x["id"] for x in inter["near"]], [22])
        self.assertEqual([x["id"] for x in inter["visible"]], [33])
        self.assertEqual(view["doors"], [], "Locked non-hub offscreen door outside viewport must not appear in visible doors")

        raw_unlocked_far = dict(raw)
        raw_unlocked_far["doors"] = [
            {"key": "hubdoor:391697", "id": 391697, "type": "PreRunExit", "sub": "hub_door", "func": "DeathAreaSwitchRoom", "targetMap": "Hub_PreRun", "state": "unlocked", "x": 4500.0, "y": 4200.0, "useX": 4500.0, "useY": 4200.0, "interactable": True}
        ]
        view_unlocked_far = cli.build_player_view(raw_unlocked_far)
        self.assertEqual([d["id"] for d in view_unlocked_far["doors"]], [391697])

        # 3. SlowBrain interact strictly allowed ONLY for inReach (<=180px)
        plan_npc = {"interact": {"targetId": 11, "targetKind": "npc", "room": "Hub_Main"}}
        plan_shop = {"interact": {"targetId": 22, "targetKind": "shop", "room": "Hub_Main"}}
        plan_rew = {"interact": {"targetId": 33, "targetKind": "reward", "room": "Hub_Main"}}
        self.assertTrue(dual._slow_interact_authorized(plan_npc, "Hub_Main", "npc", 11, view=view, target_dist=120.0))
        self.assertFalse(dual._slow_interact_authorized(plan_shop, "Hub_Main", "shop", 22, view=view, target_dist=350.0))
        self.assertFalse(dual._slow_interact_authorized(plan_rew, "Hub_Main", "reward", 33, view=view, target_dist=800.0))

        # 4. When Hub_Main door is offscreen, Motor smoothly explores along SlowBrain's lore exploreDirection ("se")
        raw_hub = dict(raw)
        raw_hub["enemies"] = []
        hub_view = cli.build_player_view(raw_hub)
        ms = dual.MotorState()
        act = dual.compute_motor_step(
            hub_view,
            {"directFast": {"objective": "explore", "exploreDirection": "se"}},
            {},
            ms,
            now=1.0,
            hub_greet_sec=0.0,
            navigate_hub=True,
        )
        self.assertEqual(act["type"], "pad")
        self.assertEqual(act["reason"], "hub_run_to_prerun")
        self.assertGreater(act["moveX"], 0.25)
        self.assertGreater(act["moveY"], 0.4)

    def test_d107_combat_plan_inspect_self_and_hp_drop_event_stream(self) -> None:
        """D107: SlowBrain combatPlan drives FastBrain range/skill, inspect_self returns read-only own state, and hp_drop/low_hp/last_stand_used/ally_down steer SlowBrain."""
        with tempfile.TemporaryDirectory() as td:
            prof = Path(td) / "guest1"
            prof.mkdir(parents=True, exist_ok=True)
            obs = {
                "schema": 1, "connection": "joined", "seat": 1, "tick": 20,
                "room": {"name": "F_Combat01", "inst": 2, "hubLocal": False, "encounterActive": True},
                "hero": {
                    "seat": 1, "x": 500.0, "y": 500.0, "hp": 22, "maxHp": 30, "mana": 45, "maxMana": 50,
                    "lastStands": 1, "weapon": "WeaponStaffSwing",
                    "traits": [{"name": "DemeterSpecialBoon", "rarity": "Rare", "level": 1}],
                    "alive": True, "inputAllowed": True,
                },
                "nearbyClearance": {"blocked": ["W"], "open": ["N", "E", "S"], "freeDistPx": {"W": 0, "N": 220, "E": 220, "S": 220}, "targetProjectileLos": True},
                "wallet": {"Money": 35},
                "enemies": [{"key": "e1", "id": 10, "type": "Wretch", "x": 760.0, "y": 500.0, "hp": 40, "maxHp": 40, "alive": True}],
                "rewards": [], "doors": [], "modals": {},
            }
            (prof / "player-observe.json").write_text(json.dumps(obs), encoding="utf-8")
            client = cli.PlayerSeatClient(seat=1, profile_dir=prof, state_dir=Path(td) / "state")

            # 1. Read-only inspect_self returns own HP/Mana/LastStands/Weapon/Traits/Wallet/Clearance
            self_info = client.inspect_self()
            self.assertEqual(self_info["seat"], 1)
            self.assertEqual(self_info["hp"], 22)
            self.assertEqual(self_info["lastStands"], 1)
            self.assertEqual(self_info["weapon"], "WeaponStaffSwing")
            self.assertEqual(self_info["traits"][0]["name"], "DemeterSpecialBoon")
            self.assertEqual(self_info["wallet"]["Money"], 35)
            self.assertEqual(self_info["nearbyClearance"]["blocked"], ["W"])

            # 2. SlowBrain combatPlan switches FastBrain preferred range & primarySkill (special vs attack)
            bb = client.blackboard
            view = client.observe(capture=False)
            updated = dual.apply_slow_decision(
                bb,
                {
                    "thought": "拿到冰霜绝技啦，拉开340px用特技风筝喵!",
                    "combatPlan": {
                        "stance": "balanced",
                        "preferredRangePx": 340,
                        "primarySkill": "special",
                        "targetPriority": "先清远程",
                        "tacticalNote": "冰霜绝技拉中远距离冻结输出",
                    },
                },
                view,
                trigger="combat_start",
            )
            self.assertEqual(updated["combatPlan"]["preferredRangePx"], 340.0)
            self.assertEqual(updated["combatPlan"]["primarySkill"], "special")
            sp_spec = dual.stance_parameters(updated)
            self.assertEqual(sp_spec["keep_dist"], 340.0)
            self.assertEqual(sp_spec["primary_skill"], "special")
            # At dist=260 (< 340 - 45 = 295), hero kites AND fires Special!
            ms = dual.MotorState()
            step_kite = dual.compute_motor_step(view, updated, {}, ms, now=2.0)
            self.assertEqual(step_kite["reason"], "kite_balanced")
            self.assertEqual(step_kite["tokens"], ("special",))
            # Now switch combatPlan to close-range attack (160px, primarySkill=attack) -> hero attacks with primary!
            updated_atk = dual.apply_slow_decision(
                bb,
                {
                    "thought": "切换普攻近身压制喵!",
                    "combatPlan": {"stance": "high_dps", "preferredRangePx": 160, "primarySkill": "attack"},
                },
                view,
                trigger="combat_start",
            )
            obs_close = json.loads(json.dumps(obs))
            obs_close["enemies"][0]["x"] = 725.0  # dist = 225 (inside melee_range=245, outside auto-cast snare 215)
            view_close = cli.build_player_view(obs_close)
            ms2 = dual.MotorState()
            step_atk = dual.compute_motor_step(view_close, updated_atk, {}, ms2, now=2.0)
            self.assertEqual(step_atk["reason"], "attack_high_dps")
            self.assertEqual(step_atk["tokens"], ("attack",))

            # 3. Unified events[] maps hp_drop / low_hp / last_stand_used / ally_down / ally_revived
            runner = dual.DualBrainRunner(
                client=client, fast_brain=None, slow_brain=None,  # type: ignore[arg-type]
                goal="duration", enable_voice=False,
            )
            self.assertEqual(runner._event_to_trigger({"kind": "hp_drop"}, False), "hp_drop")
            self.assertEqual(runner._event_to_trigger({"kind": "low_hp"}, False), "low_hp")
            self.assertEqual(runner._event_to_trigger({"kind": "last_stand_used"}, False), "last_stand_used")
            self.assertEqual(runner._event_to_trigger({"kind": "ally_down"}, False), "ally_down")
            self.assertEqual(runner._event_to_trigger({"kind": "ally_revived"}, False), "ally_revived")
            for crit in ("low_hp", "last_stand_used", "ally_down"):
                self.assertIn(crit, dual.CRITICAL_GAME_EVENTS)

            # 4. Non-hub dungeon explore_room executes FastBrain steer_dir when rewards/enemies are outside viewport
            obs_empty_room = {
                "room": {"name": "F_Opening02", "hubLocal": False, "inCombat": False},
                "hero": {"id": 40000, "x": 1000.0, "y": 1000.0, "hp": 100, "maxHp": 100, "blocked": False},
                "viewport": {"centerX": 1000.0, "centerY": 1000.0, "halfW": 1220.0, "halfH": 720.0},
                "nearbyClearance": {"blocked": ["W", "NW"], "open": ["SW", "S", "SE", "E"], "freeDistPx": {"SW": 220, "W": 0}},
                "enemies": [],
                "rewards": [{"id": 9001, "name": "DemeterUpgrade", "x": -1000.0, "y": 2500.0, "dist": 2500.0, "interactable": True}],
                "modals": {},
            }
            view_empty = cli.build_player_view(obs_empty_room)
            self.assertEqual(view_empty["rewards"], [])  # filtered out by viewport
            # D107b hard tool gate: when attackableEnemies == 0, FastBrain steer_dir is strictly no-op;
            # SlowBrain directFast.exploreDirection drives explore_room cleanly via continuous local A*.
            ms_exp = dual.MotorState()
            step_exp = dual.compute_motor_step(
                view_empty,
                {},
                {"tool": "steer_dir", "steerDirection": "SW", "_expiresAt": 10.0},
                ms_exp,
                now=2.0,
            )
            self.assertEqual(step_exp["type"], "stop")
            self.assertEqual(step_exp["reason"], "idle")
            ms_exp2 = dual.MotorState()
            step_exp2 = dual.compute_motor_step(
                view_empty,
                {"directFast": {"exploreDirection": "SE"}},
                {},
                ms_exp2,
                now=2.0,
            )
            self.assertEqual(step_exp2["type"], "pad")
            self.assertEqual(step_exp2["reason"], "explore_room")
            self.assertGreater(step_exp2["moveX"], 0.0)

    def test_d107b_prerun_zero_return_door_bounce_and_continuous_astar_navigation(self) -> None:
        """D107b: Hub_PreRun forbids stepping onto 421119 return door (220px A* disk), exits SE, and runs smooth A* without FastBrain interruptions."""
        # 1. Spawning in Hub_PreRun right next to AutoActivate return door 421119 (NW of hero):
        #    even if SlowBrain hints SW, hero MUST step away SE and NEVER step/dash onto 421119!
        obs_prerun_spawn = {
            "room": {"name": "Hub_PreRun", "localHub": "Hub_PreRun", "hubLocal": True},
            "hero": {"id": 40000, "x": 1000.0, "y": 1000.0, "hp": 100, "maxHp": 100, "alive": True, "inputAllowed": True},
            "viewport": {"centerX": 1000.0, "centerY": 1000.0, "halfW": 1129.0, "halfH": 635.0},
            "nearbyClearance": {"blocked": ["NW"], "open": ["N", "NE", "E", "SE", "S", "SW", "W"], "freeDistPx": {"SE": 340, "E": 340, "S": 340, "NW": 0}},
            "doors": [
                {
                    "key": "hubdoor:421119", "id": 421119, "type": "PreRunReturn",
                    "func": "DeathAreaSwitchRoom", "targetMap": "Hub_Main",
                    "autoActivate": True, "state": "unlocked",
                    "x": 910.0, "y": 940.0, "useX": 910.0, "useY": 940.0,
                    "interactDistance": 200.0, "interactable": True,
                }
            ],
            "modals": {},
        }
        view_spawn = cli.build_player_view(obs_prerun_spawn)
        ms = dual.MotorState()
        step = dual.compute_motor_step(
            view_spawn,
            {"directFast": {"exploreDirection": "sw", "room": "Hub_PreRun"}},
            {"tool": "steer_dir", "steerDirection": "NW", "_expiresAt": 20.0},
            ms,
            now=2.0,
            navigate_hub=True,
        )
        self.assertEqual(step["type"], "pad")
        self.assertGreater(len(ms.avoider.forbidden_zones), 0, "Return door 421119 must be registered as a 220px forbidden zone")
        # Must move SE (away from 421119 at 910,940): positive moveX and positive moveY
        self.assertGreater(step["moveX"], 0.25, f"Expected SE departure away from 421119, got {step}")
        self.assertGreater(step["moveY"], 0.25, f"Expected SE departure away from 421119, got {step}")
        # Dash directly toward 421119 must be strictly stripped by filter_dash
        dash_toward_421119 = ms.avoider.filter_dash(1000.0, 1000.0, -0.8, -0.6, ("dash",), now=2.0)
        self.assertNotIn("dash", dash_toward_421119)

        # 2. Simulate hero approaching UseEscapeDoor (420947) with 421119 sitting directly between hero and 420947:
        #    continuous local A* MUST curve around the 220px forbidden disk and never enter < 190px of 421119,
        #    AND must ignore a conflicting routine FastBrain `steer_dir: N` while making healthy progress!
        hx, hy = 1350.0, 1000.0
        ms_nav = dual.MotorState()
        min_dist_to_return = 9999.0
        for i in range(45):
            t_now = 1.0 + i * 0.2
            obs_step = {
                "room": {"name": "Hub_PreRun", "localHub": "Hub_PreRun", "hubLocal": True},
                "hero": {"id": 40000, "x": hx, "y": hy, "hp": 100, "maxHp": 100, "alive": True, "inputAllowed": True},
                "viewport": {"centerX": hx, "centerY": hy, "halfW": 1129.0, "halfH": 635.0},
                "nearbyClearance": {"blocked": [], "open": ["N", "NE", "E", "SE", "S", "SW", "W", "NW"], "freeDistPx": {d: 340 for d in ("N", "NE", "E", "SE", "S", "SW", "W", "NW")}},
                "doors": [
                    {
                        "key": "hubdoor:421119", "id": 421119, "type": "PreRunReturn",
                        "func": "DeathAreaSwitchRoom", "targetMap": "Hub_Main",
                        "autoActivate": True, "state": "unlocked",
                        "x": 1000.0, "y": 1000.0, "useX": 1000.0, "useY": 1000.0,
                        "interactDistance": 200.0, "interactable": True,
                    },
                    {
                        "key": "hubdoor:420947", "id": 420947, "type": "UnderworldDoor",
                        "func": "UseEscapeDoor", "startingBiome": "F",
                        "autoActivate": False, "state": "unlocked",
                        "x": 650.0, "y": 1000.0, "useX": 650.0, "useY": 1000.0,
                        "interactDistance": 250.0, "interactable": True,
                    },
                ],
                "modals": {},
            }
            v_step = cli.build_player_view(obs_step)
            # Routine conflicting FastBrain steer_dir=N must be ignored while healthy A* is moving!
            act = dual.compute_motor_step(
                v_step,
                {},
                {"tool": "steer_dir", "steerDirection": "N", "_expiresAt": 50.0},
                ms_nav,
                now=t_now,
                navigate_hub=True,
                require_slow_interact=True,
            )
            if act["type"] == "stop" and act["reason"] == "fast_arrived_wait_slow_interact":
                break
            self.assertEqual(act["type"], "pad")
            hx += float(act["moveX"]) * 60.0
            hy += float(act["moveY"]) * 60.0
            min_dist_to_return = min(min_dist_to_return, math.hypot(hx - 1000.0, hy - 1000.0))

        self.assertLess(math.hypot(hx - 650.0, hy - 1000.0), 175.0, "Continuous local A* must reach UseEscapeDoor 420947")
        self.assertGreater(min_dist_to_return, 190.0, f"A* path must stay clear of 421119 forbidden disk, got min_dist={min_dist_to_return:.1f}")

        # 3. Verify FastBrain worker skips LLM calls during healthy non-combat A* progress (zero jitter + token savings),
        #    while staying active in combat!
        with tempfile.TemporaryDirectory() as td:
            prof = Path(td) / "guest1"
            prof.mkdir(parents=True, exist_ok=True)
            client = cli.PlayerSeatClient(seat=1, profile_dir=prof, state_dir=Path(td) / "state")
            fast_calls_nc: list[str] = []

            class CountingFastBrain:
                model_id = agy_client.FAST_MODEL_DEFAULT

                def ask_json(self, prompt_text: str, image_path: Any = None, priority: int = 0, timeout_sec: Any = None, model_id: Any = None) -> dict[str, Any]:
                    fast_calls_nc.append(prompt_text)
                    return {"ok": True, "cancelled": False, "latencyMs": 10.0, "outputTokens": 12, "data": {"tool": "steer_dir", "steerDirection": "N"}}

                def steer_or_cancel(self, new_priority: int, steer_text: Any = None) -> dict[str, Any]:
                    return {"preempted": False}

                def close(self) -> None:
                    pass

            class QuietSlowBrain:
                model_id = agy_client.SLOW_MODEL_HIGH
                steer_mode = "session/cancel+preempt"

                def ask_json(self, prompt_text: str, image_path: Any = None, priority: int = 0, timeout_sec: Any = None, model_id: Any = None) -> dict[str, Any]:
                    return {"ok": True, "cancelled": False, "latencyMs": 10.0, "outputTokens": 12, "data": {"thought": "稳步跑图喵~", "combatTactic": {"stance": "balanced"}}}

                def steer_or_cancel(self, new_priority: int, steer_text: Any = None) -> dict[str, Any]:
                    return {"preempted": False, "mode": self.steer_mode}

                def close(self) -> None:
                    pass

            pos = {"x": 3420.0, "y": 7107.0}

            def write_moving_obs() -> None:
                obs_m = {
                    "schema": 1, "connection": "joined", "seat": 1, "tick": 1,
                    "room": {"name": "Hub_Main", "localHub": "Hub_Main", "hubLocal": True},
                    "hero": {"seat": 1, "x": pos["x"], "y": pos["y"], "hp": 100, "maxHp": 100, "alive": True, "inputAllowed": True},
                    "doors": [{
                        "key": "hubdoor:391697", "id": 391697, "type": "PreRunExit",
                        "func": "DeathAreaSwitchRoom", "targetMap": "Hub_PreRun", "state": "unlocked",
                        "x": 4500.0, "y": 8200.0, "useX": 4500.0, "useY": 8200.0,
                        "interactDistance": 250.0, "interactable": True,
                    }],
                    "modals": {},
                }
                (prof / "player-observe.json").write_text(json.dumps(obs_m), encoding="utf-8")

            write_moving_obs()
            nav_calls_prerun: list[tuple[float, float]] = []

            def move_nav_point(x: float, y: float, r: float = 115.0, timeout: float = 0.65, continue_to_goal: bool = False) -> dict[str, Any]:
                nav_calls_prerun.append((x, y))
                dx_n = x - pos["x"]
                dy_n = y - pos["y"]
                d_n = math.hypot(dx_n, dy_n)
                if d_n > 1.0:
                    pos["x"] += (dx_n / d_n) * 180.0
                    pos["y"] += (dy_n / d_n) * 180.0
                write_moving_obs()
                if pos["x"] > 3560.0:
                    stop_ev.set()
                return {"ok": True}

            client.nav_point = move_nav_point  # type: ignore[method-assign]
            client.nav_stop = lambda timeout=0.5: {"ok": True}  # type: ignore[method-assign]
            stop_ev = threading.Event()
            runner = dual.DualBrainRunner(
                client=client,
                fast_brain=CountingFastBrain(),
                slow_brain=QuietSlowBrain(),
                goal="hub_to_first_combat_and_boon",
                max_seconds=1.6,
                fast_interval=0.1,
                hub_greet_sec=0.0,
                enable_voice=False,
                external_stop=stop_ev,
            )
            summary = runner.run()
            self.assertEqual(summary["fastCalls"], 0, "Healthy non-combat continuous A* must NOT be interrupted by FastBrain LLM calls")
            self.assertEqual(summary["hubPreRunBounces"], 0)
            self.assertGreaterEqual(len(nav_calls_prerun), 1, "DualBrainRunner must dispatch Hub_Main navigation via nav_point")
            self.assertGreater(pos["x"], 3550.0, "Hero must have advanced smoothly via native nav_point")

    def test_d107b_reward_arrival_hysteresis_braking_standoff_and_zh_glyph_sanitizer(self) -> None:
        """D107b: Reward arrival hysteresis (<=145px stop, hold <=180px), arrival braking (<240px), seat standoff (+-55px), and zh-CN glyph sanitizer."""
        def make_reward_view(seat: int, hx: float, hy: float, rx: float = 1000.0, ry: float = 1000.0) -> dict[str, Any]:
            return cli.build_player_view({
                "room": {"name": "F_Opening02", "hubLocal": False, "encounterActive": False},
                "hero": {"seat": seat, "id": 40000, "x": hx, "y": hy, "hp": 30, "maxHp": 30, "alive": True},
                "viewport": {"centerX": rx, "centerY": ry, "halfW": 1200.0, "halfH": 675.0},
                "enemies": [],
                "rewards": [{"key": "rew:1", "id": 2000038, "type": "DemeterUpgrade", "state": "present", "x": rx, "y": ry, "interactable": True}],
                "modals": {},
            })

        # 1. Arrival Braking (<240px): attenuated stick magnitude (0.35..0.65) + short 0.14s pulse, ignoring FastBrain override
        ms1 = dual.MotorState()
        step_brake = dual.compute_motor_step(
            make_reward_view(1, 1000.0, 1200.0),  # dist = 200px (< 240px)
            {},
            {"tool": "steer_dir", "steerDirection": "E", "_expiresAt": 20.0},
            ms1,
            now=1.0,
            require_slow_interact=True,
        )
        self.assertEqual(step_brake["type"], "pad")
        self.assertEqual(step_brake["reason"], "approach_reward")
        self.assertLessEqual(step_brake["seconds"], 0.15)
        mag_brake = math.hypot(step_brake["moveX"], step_brake["moveY"])
        self.assertGreaterEqual(mag_brake, 0.34)
        self.assertLessEqual(mag_brake, 0.66)
        self.assertEqual(step_brake["_navTarget"]["x"], 1000.0)

        # 2. Arrival Hysteresis: arrive at 140px (<= 145px) -> stop; if bumped out to 155px or 175px (<= 180px),
        #    MUST remain strictly stopped without re-entering approach_reward (zero orb spinning)!
        step_arr = dual.compute_motor_step(make_reward_view(1, 1000.0, 1140.0), {}, {}, ms1, now=2.0, require_slow_interact=True)
        self.assertEqual(step_arr["type"], "stop")
        self.assertEqual(step_arr["reason"], "fast_arrived_wait_slow_interact")
        for bumped_d in (150.0, 165.0, 178.0):
            step_hold = dual.compute_motor_step(
                make_reward_view(1, 1000.0, 1000.0 + bumped_d), {}, {}, ms1, now=2.5, require_slow_interact=True
            )
            self.assertEqual(step_hold["type"], "stop", f"Must hold stop at bumped dist={bumped_d}px, got {step_hold}")
            self.assertEqual(step_hold["reason"], "fast_arrived_wait_slow_interact")
        # Only beyond IN_REACH_DIST (> 180px) does it release hold and gently re-approach
        step_far = dual.compute_motor_step(make_reward_view(1, 1000.0, 1195.0), {}, {}, ms1, now=3.0, require_slow_interact=True)
        self.assertEqual(step_far["type"], "pad")
        self.assertEqual(step_far["reason"], "approach_reward")

        # 3. Hades II zh-CN glyph sanitizer: '叼'/'岚'/'茸' & any out-of-atlas CJK char eliminated -> 0 '*' glyphs!
        glyphs = blackboard.load_hades2_zh_glyphs()
        self.assertGreater(len(glyphs), 3000)
        self.assertNotIn("叼", glyphs)
        self.assertIn("喵", glyphs)
        cleaned = blackboard.format_overhead_thought("厄瑞波斯开局德墨忒尔祝福，快叼过来看看喵!", "decision", persona_tag="星光")
        self.assertNotIn("叼", cleaned)
        self.assertIn("拿", cleaned)
        self.assertIn("喵", cleaned)
        cleaned_rare = blackboard.sanitize_hades2_zh_text("岚茸饕餮喵!")
        self.assertNotIn("岚", cleaned_rare)
        self.assertNotIn("茸", cleaned_rare)
        for ch in cleaned_rare:
            if "\u4e00" <= ch <= "\u9fff":
                self.assertIn(ch, glyphs, f"Out-of-atlas CJK char leaked: {ch!r}")

        # 4. D107b hard tool gate + rejection feedback stream to FastBrain when attackableEnemies == 0
        with tempfile.TemporaryDirectory() as td:
            prof = Path(td) / "guest1"
            prof.mkdir(parents=True, exist_ok=True)
            client = cli.PlayerSeatClient(seat=1, profile_dir=prof, state_dir=Path(td) / "state")
            obs_no_enemy = {
                "schema": 1, "connection": "joined", "seat": 1, "tick": 1,
                "room": {"name": "Hub_Main", "localHub": "Hub_Main", "hubLocal": True},
                "hero": {"seat": 1, "x": 3420.0, "y": 7107.0, "hp": 100, "maxHp": 100, "alive": True, "inputAllowed": True},
                "enemies": [],
                "doors": [{
                    "key": "hubdoor:391697", "id": 391697, "type": "PreRunExit",
                    "func": "DeathAreaSwitchRoom", "targetMap": "Hub_PreRun", "state": "unlocked",
                    "x": 7823.0, "y": 10891.0, "useX": 7823.0, "useY": 10891.0,
                    "interactDistance": 250.0, "interactable": True,
                }],
                "modals": {},
            }
            (prof / "player-observe.json").write_text(json.dumps(obs_no_enemy), encoding="utf-8")
            client.nav_point = lambda x, y, r=115.0, timeout=0.65, continue_to_goal=False: {"ok": True}  # type: ignore[method-assign]
            client.nav_stop = lambda timeout=0.5: {"ok": True}  # type: ignore[method-assign]
            fast_prompts_seen: list[str] = []
            stop_ev = threading.Event()

            class RejectTestFastBrain:
                model_id = agy_client.FAST_MODEL_DEFAULT

                def ask_json(self, prompt_text: str, image_path: Any = None, priority: int = 0, timeout_sec: Any = None, model_id: Any = None) -> dict[str, Any]:
                    fast_prompts_seen.append(prompt_text)
                    if len(fast_prompts_seen) >= 2:
                        stop_ev.set()
                        return {"ok": True, "cancelled": False, "latencyMs": 10.0, "outputTokens": 12, "data": {"tool": "arrived"}}
                    return {"ok": True, "cancelled": False, "latencyMs": 10.0, "outputTokens": 12, "data": {"tool": "steer_dir", "steerDirection": "NW"}}

                def steer_or_cancel(self, new_priority: int, steer_text: Any = None) -> dict[str, Any]:
                    return {"preempted": False}

                def close(self) -> None:
                    pass

            class DummySlowBrain:
                model_id = agy_client.SLOW_MODEL_HIGH
                steer_mode = "session/cancel+preempt"

                def ask_json(self, prompt_text: str, image_path: Any = None, priority: int = 0, timeout_sec: Any = None, model_id: Any = None) -> dict[str, Any]:
                    return {"ok": True, "cancelled": False, "latencyMs": 10.0, "outputTokens": 12, "data": {"thought": "稳步跑图喵~", "combatTactic": {"stance": "balanced"}}}

                def steer_or_cancel(self, new_priority: int, steer_text: Any = None) -> dict[str, Any]:
                    return {"preempted": False, "mode": self.steer_mode}

                def close(self) -> None:
                    pass

            runner = dual.DualBrainRunner(
                client=client,
                fast_brain=RejectTestFastBrain(),
                slow_brain=DummySlowBrain(),
                goal="hub_to_first_combat_and_boon",
                max_seconds=4.5,
                fast_interval=0.1,
                hub_greet_sec=0.0,
                enable_voice=False,
                external_stop=stop_ev,
            )
            summary = runner.run()
            self.assertGreaterEqual(summary["fastToolsRejected"], 1, "steer_dir must be hard-rejected when attackableEnemies == 0")
            self.assertNotIn("steer_dir", summary["fastToolsExecuted"])
            self.assertGreaterEqual(len(fast_prompts_seen), 2)
            self.assertIn("attackableEnemies=0", fast_prompts_seen[1])
            self.assertIn("nonCombatPathfinding=true", fast_prompts_seen[1])
            self.assertIn("tool_rejected", fast_prompts_seen[1])
            self.assertIn("no_attackable_units", fast_prompts_seen[1])

    def test_d107b_escape_door_interact_distance_hold_no_slide_back(self) -> None:
        """D107b: UseEscapeDoor (420947, interactDistance=280) holds stop after arriving at 155px even if inertia slides to 195px-240px."""
        def make_door_view(dist_px: float) -> dict[str, Any]:
            return cli.build_player_view({
                "room": {"name": "Hub_PreRun", "localHub": "Hub_PreRun", "hubLocal": True},
                "hero": {"seat": 2, "id": 40000, "x": 1000.0 + dist_px, "y": 1000.0, "hp": 30, "maxHp": 30, "alive": True, "inputAllowed": True},
                "viewport": {"centerX": 1000.0, "centerY": 1000.0, "halfW": 1129.0, "halfH": 635.0},
                "doors": [{
                    "key": "hubdoor:420947", "id": 420947, "type": "UnderworldDoor",
                    "sub": "hub_door", "func": "UseEscapeDoor", "startingBiome": "F",
                    "state": "unlocked", "x": 1000.0, "y": 1000.0, "useX": 1000.0, "useY": 1000.0,
                    "interactDistance": 280.0, "interactable": True,
                }],
                "modals": {},
            })

        ms = dual.MotorState()
        # Arrive at 155px -> enters stop waiting for SlowBrain
        step_arr = dual.compute_motor_step(make_door_view(155.0), {}, {}, ms, now=1.0, navigate_hub=True, require_slow_interact=True)
        self.assertEqual(step_arr["type"], "stop")
        self.assertEqual(step_arr["reason"], "fast_arrived_wait_slow_interact")

        # Inertia slides hero out to 195px and 240px (still <= hold_dist = 280*0.92 = 257.6px):
        # MUST remain strictly stopped, NEVER re-entering avoider.steer / backing away!
        for slid_d in (185.0, 195.0, 240.0):
            v_slid = make_door_view(slid_d)
            in_reach_ids = [it["id"] for it in v_slid["interactables"]["inReach"]]
            self.assertIn(420947, in_reach_ids, f"Door 420947 must stay inReach at {slid_d}px (interactDistance=280)")
            step_hold = dual.compute_motor_step(v_slid, {}, {}, ms, now=1.5, navigate_hub=True, require_slow_interact=True)
            self.assertEqual(step_hold["type"], "stop", f"Must stay stopped on inertia slide to {slid_d}px, got {step_hold}")
            self.assertEqual(step_hold["reason"], "fast_arrived_wait_slow_interact")

        # When SlowBrain authorizes interact at 195px, Motor presses Use directly without stepping back
        plan_auth = {"interact": {"targetId": 420947, "targetKind": "door", "room": "Hub_PreRun"}}
        step_use = dual.compute_motor_step(make_door_view(195.0), plan_auth, {}, ms, now=2.0, navigate_hub=True, require_slow_interact=True)
        self.assertEqual(step_use["type"], "pad")
        self.assertEqual(step_use["reason"], "hub_use_escape_door")
        self.assertEqual(step_use["tokens"], ("interact",))
        # Immediately after Use cooldown in Hub_PreRun, waits cleanly without stepping into stairs
        step_wait = dual.compute_motor_step(make_door_view(195.0), plan_auth, {}, ms, now=2.2, navigate_hub=True, require_slow_interact=True)
        self.assertEqual(step_wait["type"], "stop")
        self.assertEqual(step_wait["reason"], "hub_wait_door_transition")

    def test_d108_stop_neutral_frame_and_single_edge_release(self) -> None:
        """D108/D137: cli.stop() writes explicit neutral frame 0.000 0.000 none 0.050 and DualBrainRunner emits stop ONCE on pad->stop edge."""
        with tempfile.TemporaryDirectory() as td:
            prof = Path(td) / "guest1"
            prof.mkdir(parents=True, exist_ok=True)
            client = cli.PlayerSeatClient(seat=1, profile_dir=prof, state_dir=Path(td) / "state")
            res = client.stop()
            self.assertTrue(res["ok"])
            own_txt = (prof / "own-input.txt").read_text(encoding="utf-8")
            lines = [ln.strip() for ln in own_txt.splitlines() if ln.strip()]
            self.assertEqual(len(lines), 2, f"stop() must write commandId + 1 neutral release segment, got: {lines}")
            self.assertEqual(lines[1], "0.000 0.000 none 0.050")

            # Verify DualBrainRunner calls nav_point ONCE -> nav_stop() ONCE on nav_point->stop edge (NOT 10 Hz spam while waiting at reward!)
            stop_calls: list[float] = []
            nav_stop_calls: list[float] = []
            nav_calls: list[tuple[float, float, float, bool]] = []
            obs_state = {"hero_x": 200.0}

            def write_obs() -> None:
                obs = {
                    "schema": 1, "connection": "joined", "seat": 1, "tick": 10,
                    "room": {"name": "F_Opening02", "inst": 23, "hubLocal": False, "encounterActive": False},
                    "hero": {"seat": 1, "x": obs_state["hero_x"], "y": 500.0, "hp": 30, "maxHp": 30, "alive": True, "inputAllowed": True, "navMoving": obs_state["hero_x"] < 400.0},
                    "enemies": [],
                    "rewards": [{"key": "r1", "id": 101, "type": "DemeterUpgrade", "state": "present", "x": 500.0, "y": 500.0, "interactable": True}],
                    "doors": [], "modals": {},
                }
                (prof / "player-observe.json").write_text(json.dumps(obs), encoding="utf-8")

            def sim_nav_point(x: float, y: float, r: float = 115.0, timeout: float = 0.65, continue_to_goal: bool = False) -> dict[str, Any]:
                nav_calls.append((x, y, r, continue_to_goal))
                # Step hero directly into reward arrival radius so next ticks stay in stop:fast_arrived_wait_slow_interact
                obs_state["hero_x"] = 460.0
                write_obs()
                return {"ok": True}

            def sim_nav_stop(timeout: float = 0.5) -> dict[str, Any]:
                nav_stop_calls.append(time.monotonic())
                return {"ok": True}

            def sim_stop() -> dict[str, Any]:
                stop_calls.append(time.monotonic())
                return {"ok": True}

            class QuietBrain:
                model_id = agy_client.FAST_MODEL_DEFAULT
                steer_mode = "session/cancel+preempt"
                model_switches = 0

                def ask_json(self, *args: Any, **kwargs: Any) -> dict[str, Any]:
                    time.sleep(0.05)
                    return {"ok": True, "cancelled": False, "latencyMs": 10.0, "outputTokens": 5, "data": {"thought": "稳住等队友喵!"}}

                def steer_or_cancel(self, *args: Any, **kwargs: Any) -> dict[str, Any]:
                    return {"preempted": False, "mode": "session/cancel+preempt"}

                def close(self) -> None:
                    pass

            client.nav_point = sim_nav_point  # type: ignore[method-assign]
            client.nav_stop = sim_nav_stop  # type: ignore[method-assign]
            client.stop = sim_stop  # type: ignore[method-assign]
            write_obs()
            stop_ev = threading.Event()
            runner = dual.DualBrainRunner(
                client=client, fast_brain=QuietBrain(), slow_brain=QuietBrain(),
                goal="duration", max_seconds=1.2, fast_interval=2.0,
                require_slow_interact=True, interact_fallback_sec=10.0,
                enable_voice=False, external_stop=stop_ev,
            )

            def stopper() -> None:
                time.sleep(0.75)
                stop_ev.set()

            t = threading.Thread(target=stopper, daemon=True)
            t.start()
            runner.run()
            t.join(timeout=1.0)

            self.assertEqual(len(nav_calls), 1, "Hero approaches reward in 1 nav_point step")
            self.assertEqual(len(nav_stop_calls), 1, f"Must emit nav_stop() ONCE when leaving nav_point for stop, got {len(nav_stop_calls)}")
            # Only 1 final cleanup stop in finally (zero 10 Hz stop spam while holding at reward!)
            self.assertLessEqual(len(stop_calls), 1, f"Must not spam stop() while stopped at reward, got {len(stop_calls)} calls")

    def test_d108_static_terrain_grid_astar_string_pull_and_disk_cache(self) -> None:
        """D108: Whole-room static terrain 2D grid A* + RTS string-pulling + disk cache + non-target door forbidden zones."""
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            grid_src = root / "nav-grid-Hub_Main.json"
            cache_dir = root / "nav_cache"
            # 16x11 grid (cellSize=80, minGx=0, minGy=0):
            # Central wall pillar at x=6..8, y=3..7; open corridors above (y=1..2) and below (y=8..9).
            rows: list[str] = []
            for gy in range(11):
                line = []
                for gx in range(16):
                    if gx in (0, 15) or gy in (0, 10):
                        line.append("#")
                    elif 6 <= gx <= 8 and 3 <= gy <= 7:
                        line.append("#")
                    else:
                        line.append(".")
                rows.append("".join(line))
            grid_src.write_text(json.dumps({
                "schema": 1, "room": "Hub_Main", "cellSize": 80,
                "minGx": 0, "minGy": 0, "cols": 16, "rows": 11,
                "walkable": sum(r.count(".") for r in rows),
                "blocked": sum(r.count("#") for r in rows),
                "grid": "\n".join(rows),
            }), encoding="utf-8")

            nav = navigator.LocalNavigator()
            nav.sync_room("Hub_Main:1")
            self.assertTrue(nav.load_static_grid(grid_src, "Hub_Main", cache_dir=cache_dir))
            self.assertTrue(nav.static_loaded)
            self.assertTrue((cache_dir / "nav-grid-Hub_Main.json").is_file(), "Must mirror grid into temp cache_dir")

            # Second navigator loads cleanly from cache_dir even when grid_path is None (0ms disk cache reuse)
            nav2 = navigator.LocalNavigator()
            nav2.sync_room("Hub_Main:2")
            self.assertTrue(nav2.load_static_grid(None, "Hub_Main", cache_dir=cache_dir))
            self.assertEqual(len(nav2.static_walkable), len(nav.static_walkable))

            # Place a 220px non-target AutoActivate door forbidden zone blocking the upper corridor (x=600, y=160)
            # Hero at (160, 440) heading to target door at (1080, 440): MUST route cleanly through the LOWER corridor (sy > 0)!
            nav.set_forbidden_zones([(600.0, 160.0, 220.0, "non_target_door:421119")])
            sx, sy, escaping, _ = nav.steer(160.0, 440.0, 1.0, 0.0, now=1.0, target_x=1080.0, target_y=440.0)
            self.assertFalse(escaping)
            self.assertGreater(sy, 0.25, f"A* + string-pull must route south around central pillar & north forbidden zone, got ({sx:.2f}, {sy:.2f})")
            self.assertGreater(nav.last_astar_path_len, 4)
            self.assertGreater(nav.last_string_pulled_dist, 120.0, "RTS string-pulling must pull waypoint beyond 1 cell")

            # Exploration (target_x=None) along SE on static grid picks a smooth open walkable target without false escape
            ex, ey, esc_e, _ = nav.steer(160.0, 440.0, 0.707, 0.707, now=1.2)
            self.assertFalse(esc_e)
            self.assertGreater(ex, 0.2)
            self.assertGreater(ey, 0.2)

            # Corrupt/mid-transition grid with blocked=0 must be rejected (never poisons A*)
            bad_grid = root / "nav-grid-BadRoom.json"
            bad_grid.write_text(json.dumps({
                "schema": 1, "room": "BadRoom", "cellSize": 80,
                "minGx": 0, "minGy": 0, "cols": 6, "rows": 6,
                "walkable": 36, "blocked": 0,
                "grid": "\n".join(["......"] * 6),
            }), encoding="utf-8")
            nav3 = navigator.LocalNavigator()
            nav3.sync_room("BadRoom:1")
            self.assertFalse(nav3.load_static_grid(bad_grid, "BadRoom"))
            self.assertFalse(nav3.static_loaded)

    def test_d108_hub_main_spawn_pool_zero_dash_zero_detour_both_seats(self) -> None:
        """D108: Both Seat 1 & Seat 2 exit circular Hub_Main spawn pool past eastern dead-end tent with 0 dash, 0 hub_unstuck_detour, 0 circling."""
        with tempfile.TemporaryDirectory() as td:
            grid_file = Path(td) / "nav-grid-Hub_Main.json"
            # 18x16 static 2D terrain grid (cellSize=80):
            # - Circular spawn pool at cols 2..6, rows 2..6 (hero spawns at cell (4,4) -> (360,360))
            # - Eastern dead-end tent alcove at cols 7..10, rows 3..4 (walled on N/E/S!)
            # - Narrow SE exit throat at cols 5..7, rows 6..8 opening into wide SE stone plaza cols 7..15, rows 8..14
            # - Disconnected unreachable pocket at cols 14..15, rows 2..3 (must be ignored by BFS component filter)
            W, H = 18, 16
            cells = [["#" for _ in range(W)] for _ in range(H)]
            for gy in range(2, 7):
                for gx in range(2, 7):
                    if math.hypot(gx - 4.0, gy - 4.0) <= 2.4:
                        cells[gy][gx] = "."
            # Eastern dead-end tent alcove
            for gy in (3, 4):
                for gx in range(6, 10):
                    cells[gy][gx] = "."
            # Narrow SE exit corridor + wide open SE plaza
            for gy in range(6, 9):
                for gx in range(5, 8):
                    cells[gy][gx] = "."
            for gy in range(8, 15):
                for gx in range(7, 16):
                    cells[gy][gx] = "."
            # Disconnected island
            for gy in (2, 3):
                for gx in (14, 15):
                    cells[gy][gx] = "."

            grid_text = "\n".join("".join(row) for row in cells)
            grid_file.write_text(json.dumps({
                "schema": 1, "room": "Hub_Main", "cellSize": 80,
                "minGx": 0, "minGy": 0, "cols": W, "rows": H,
                "walkable": grid_text.count("."),
                "blocked": grid_text.count("#"),
                "grid": grid_text,
            }), encoding="utf-8")

            def is_walkable_px(px: float, py: float) -> bool:
                gx, gy = int(px // 80), int(py // 80)
                return 0 <= gx < W and 0 <= gy < H and cells[gy][gx] == "."

            for seat in (1, 2):
                ms = dual.MotorState()
                hx, hy = 360.0, 360.0
                now = 0.0
                dashes = 0
                detours = 0
                prev_x, prev_y = hx, hy
                reversals = 0
                for _ in range(90):
                    raw = {
                        "schema": 1, "connection": "joined", "seat": seat,
                        "room": {"name": "Hub_Main", "localHub": "Hub_Main", "hubLocal": True, "navGridPath": str(grid_file)},
                        "hero": {"seat": seat, "x": hx, "y": hy, "hp": 30, "maxHp": 30, "alive": True, "inputAllowed": True},
                        "doors": [],
                        "modals": {},
                    }
                    view = cli.build_player_view(raw)
                    act = dual.compute_motor_step(
                        view, {}, {}, ms, now=now,
                        hub_greet_sec=0.0, navigate_hub=True,
                        hub_lane_bias=0.0,
                    )
                    if "dash" in tuple(act.get("tokens") or ()):
                        dashes += 1
                    if act.get("reason") == "hub_unstuck_detour":
                        detours += 1
                    if act["type"] == "pad":
                        nx_p = hx + act["moveX"] * 300.0 * 0.1
                        ny_p = hy + act["moveY"] * 300.0 * 0.1
                        if is_walkable_px(nx_p, hy):
                            hx = nx_p
                        if is_walkable_px(hx, ny_p):
                            hy = ny_p
                        if (hx - prev_x) < -15.0 and (hy - prev_y) < -15.0:
                            reversals += 1
                        prev_x, prev_y = hx, hy
                    now += 0.1
                    if hx >= 920.0 and hy >= 920.0:
                        break

                self.assertEqual(dashes, 0, f"Seat {seat} must NEVER dash in Hub_Main spawn pool")
                self.assertEqual(detours, 0, f"Seat {seat} must exit Hub_Main spawn pool with 0 hub_unstuck_detour")
                self.assertEqual(reversals, 0, f"Seat {seat} must not reverse/circle inside spawn pool")
                self.assertGreaterEqual(hx, 920.0, f"Seat {seat} failed to exit SE plaza, ended at ({hx:.1f}, {hy:.1f})")
                self.assertGreaterEqual(hy, 920.0, f"Seat {seat} failed to exit SE plaza, ended at ({hx:.1f}, {hy:.1f})")


class TestGuestProbeIntegrity(unittest.TestCase):
    def test_guest_probe_lua_exports_observe_and_overhead_thought_no_bom(self) -> None:
        probe_path = ROOT / "tools" / "dual" / "guest-probe.lua"
        raw = probe_path.read_bytes()
        self.assertFalse(raw.startswith(b"\xef\xbb\xbf"), "guest-probe.lua must not have UTF-8 BOM")
        text = raw.decode("utf-8")
        self.assertIn("player-observe.json", text)
        self.assertIn("player-thought.txt", text)
        self.assertIn('local GROUP = "Overlay"', text)
        self.assertIn("CreateScreenObstacle", text)
        self.assertIn("CreateTextBox", text)
        self.assertIn('VerticalJustification = "Top"', text)
        self.assertIn("local FONT_SIZE = 19", text)
        self.assertIn("local TOP_Y = 20", text)
        self.assertIn("OutlineThickness", text)
        self.assertIn("DeathAreaSwitchRoom", text)
        self.assertIn("UseEscapeDoor", text)
        self.assertIn("roomIntroActive", text)
        self.assertIn("playerEvents", text)
        self.assertIn("events = arr(evState.list)", text)
        self.assertIn("dialogue_open", text)
        self.assertIn("boon_open", text)
        # D107 nearby obstacle radar, targetProjectileLos, D040 H2TView probe, self/ally HP events & zero enemy act leak
        self.assertIn("nearbyClearance", text)
        self.assertIn("HasLineOfSight", text)
        self.assertIn("IsLocationBlocked", text)
        self.assertIn("StopsUnits = true", text)
        self.assertIn("StopsProjectiles = true", text)
        self.assertIn("targetProjectileLos", text)
        self.assertIn("H2TView = true", text)
        self.assertIn("destroyRadarProbe", text)
        self.assertIn('"hp_drop"', text)
        self.assertIn('"low_hp"', text)
        self.assertIn('"last_stand_used"', text)
        self.assertIn('"ally_down"', text)
        self.assertIn('"ally_revived"', text)
        self.assertIn("speakerName", text)
        self.assertIn("resolveCueText", text)
        self.assertIn("dlgChoices", text)
        self.assertIn("view.camera", text)
        self.assertIn("autoActivate", text)
        self.assertIn("hxR + ux * 340", text)
        self.assertNotIn("act = type(e.act)", text)
        # D108 whole-room static terrain 2D grid scan + disk cache
        self.assertIn("nav-grid-", text)
        self.assertIn("navGridPath", text)
        self.assertIn("navGridCache", text)

        # D108/D137 own_input.lua neutral release frame via Phi.empty() on 0-segment stop & no BOM
        own_in_path = ROOT / "kit" / "own_input.lua"
        raw_own = own_in_path.read_bytes()
        self.assertFalse(raw_own.startswith(b"\xef\xbb\xbf"), "own_input.lua must not have UTF-8 BOM")
        own_text = raw_own.decode("utf-8")
        self.assertIn("releasePending", own_text)
        self.assertIn("Phi.empty()", own_text)

        # Run 11e: guest-probe banner/door_hud + readable placeName + firstVisit + ally name
        self.assertIn("resolvePlaceName", text)
        self.assertIn('"door_hud"', text)
        self.assertIn("firstVisit", text)
        self.assertIn("placeName", text)
        self.assertIn("Location_BiomeF", text)
        self.assertIn("三岔路口", text)
        self.assertIn("厄瑞玻斯", text)

    def test_run11e_banner_hud_wakeup_first_visit_and_lore_skills(self) -> None:
        """Run 11e: readable placeName mapping, banner_hud priority ~74 wakeup, firstVisit tracking, and immersion meta-knowledge skills."""
        # 1. Place name mapping (zh-CN glyph-safe)
        self.assertEqual(blackboard.resolve_place_name("Location_BiomeF"), "厄瑞玻斯")
        self.assertEqual(blackboard.resolve_place_name("Hub_Main"), "三岔路口")
        self.assertEqual(blackboard.resolve_place_name("Hub_PreRun"), "备战区")
        self.assertEqual(blackboard.resolve_place_name("F_Opening02"), "厄瑞玻斯")
        self.assertEqual(blackboard.resolve_place_name("Location_BiomeG"), "俄刻阿诺斯")
        self.assertEqual(blackboard.resolve_place_name("Location_BiomeI"), "塔耳塔洛斯")

        # 2. Priority ordering & critical event immediate flush
        self.assertEqual(dual.TRIGGER_PRIORITY["banner_hud"], 74)
        self.assertGreater(dual.TRIGGER_PRIORITY["boon_modal"], dual.TRIGGER_PRIORITY["banner_hud"])
        self.assertGreater(dual.TRIGGER_PRIORITY["arrived_interact"], dual.TRIGGER_PRIORITY["banner_hud"])
        self.assertGreater(dual.TRIGGER_PRIORITY["banner_hud"], dual.TRIGGER_PRIORITY["hp_drop"])
        self.assertGreater(dual.TRIGGER_PRIORITY["banner_hud"], dual.TRIGGER_PRIORITY["room_clear"])
        self.assertGreater(dual.TRIGGER_PRIORITY["banner_hud"], dual.TRIGGER_PRIORITY["game_event"])
        self.assertIn("banner", dual.CRITICAL_GAME_EVENTS)
        self.assertIn("door_hud", dual.CRITICAL_GAME_EVENTS)
        self.assertIn("banner_hud", dual.LOW_TIER_SLOW_TRIGGERS)

        # 3. Runner event ingest: door_hud previews firstVisit without consuming it; banner consumes firstVisit
        with tempfile.TemporaryDirectory() as td:
            prof = Path(td) / "guest1"
            prof.mkdir(parents=True, exist_ok=True)
            client = cli.PlayerSeatClient(seat=1, profile_dir=prof, state_dir=Path(td) / "state")
            dispatched: list[tuple[str, list[dict[str, Any]]]] = []

            class DummyBrain:
                model_id = "dummy"
                def ask_json(self, *a, **kw): return {"ok": True, "data": {}}
                def steer_or_cancel(self, *a, **kw): return {"preempted": False}
                def close(self): pass

            runner = dual.DualBrainRunner(
                client=client, fast_brain=DummyBrain(), slow_brain=DummyBrain(),
                goal="duration", max_seconds=5.0, enable_voice=False,
            )
            runner._trigger_slow = lambda reason, screenshot_path=None, game_events=None: dispatched.append((reason, list(game_events or []))) or True

            # Door HUD preview for Erebus -> firstVisit=True, does NOT mark Erebus visited yet
            view1 = {
                "room": {"name": "Hub_PreRun", "inst": 1, "hubLocal": True},
                "hero": {"x": 100.0, "y": 100.0, "hp": 50, "maxHp": 50},
                "events": [{"seq": 1, "kind": "door_hud", "room": "Hub_PreRun", "summary": "过门提示", "data": {"targetMap": "Location_BiomeF"}}],
            }
            trigs1 = runner._ingest_game_events(view1, now=1.0, navigate_hub=True)
            self.assertEqual(trigs1, ["banner_hud"])
            self.assertEqual(dispatched[-1][1][0]["data"]["placeName"], "厄瑞玻斯")
            self.assertTrue(dispatched[-1][1][0]["data"]["firstVisit"])

            # Actual Erebus banner arrival -> STILL firstVisit=True, and marks Erebus visited
            view2 = {
                "room": {"name": "F_Opening02", "inst": 2, "hubLocal": False},
                "hero": {"x": 500.0, "y": 500.0, "hp": 50, "maxHp": 50},
                "events": [{"seq": 2, "kind": "banner", "room": "F_Opening02", "summary": "区域横幅", "data": {"banner": "Location_BiomeF"}}],
            }
            trigs2 = runner._ingest_game_events(view2, now=2.0, navigate_hub=True)
            self.assertEqual(trigs2, ["banner_hud"])
            self.assertEqual(dispatched[-1][1][0]["data"]["placeName"], "厄瑞玻斯")
            self.assertTrue(dispatched[-1][1][0]["data"]["firstVisit"])

            # Second banner for Erebus -> firstVisit=False (returning familiarity)
            view3 = {
                "room": {"name": "F_Combat01", "inst": 3, "hubLocal": False},
                "hero": {"x": 500.0, "y": 500.0, "hp": 50, "maxHp": 50},
                "events": [{"seq": 3, "kind": "banner", "room": "F_Combat01", "summary": "区域横幅", "data": {"banner": "Location_BiomeF"}}],
            }
            runner._ingest_game_events(view3, now=3.0, navigate_hub=True)
            self.assertFalse(dispatched[-1][1][0]["data"]["firstVisit"])
            self.assertEqual(runner.stats["bannerHudTriggers"], 3)
            self.assertIn("厄瑞玻斯", runner.stats["bannerPlacesSeen"])

            # Prompt builder surfaces Chinese placeName + firstVisit + immersion instruction
            prompt = dual.build_slow_prompt(
                view2, blackboard.DEFAULT_PLAN, "banner_hud", [], [],
                game_events=dispatched[1][1],
            )
            self.assertIn("地名[厄瑞玻斯](首次抵达)", prompt)
            self.assertIn("好奇心与探索欲", prompt)

        # 4. Immersion meta-knowledge skills: all 3 pillars present, ZERO font-atlas/glyph restrictions in ANY SKILL.md,
        # and asymmetric rookie Seat 1 (no hades2-world-lore) vs veteran guide Seat 2 (full hades2-world-lore).
        lore_skill = (ROOT / "tools" / "player" / "skills" / "hades2-world-lore" / "SKILL.md").read_text(encoding="utf-8")
        coop_skill = (ROOT / "tools" / "player" / "skills" / "coop-briefing" / "SKILL.md").read_text(encoding="utf-8")
        for needle in ("过门 HUD / 大区横幅沉浸联想", "初见探索欲 vs 熟门熟路", "NPC 情感记忆与送礼熟稔度成长", "三岔路口", "厄瑞玻斯", "花蜜", "firstVisit=true"):
            self.assertIn(needle, lore_skill)
        for needle in ("banner_hud", "firstVisit=true", "花蜜", "赫卡忒", "就在身边", "[Briefing]"):
            self.assertIn(needle, coop_skill)
        self.assertNotIn("猫娘", coop_skill)
        for sk_path in sorted((ROOT / "tools" / "player" / "skills").glob("*/SKILL.md")):
            sk_txt = sk_path.read_text(encoding="utf-8")
            for forbidden in ("3523", "字库", "生僻字", "缺字", "白名单", "安全集"):
                self.assertNotIn(forbidden, sk_txt, f"{sk_path.name} must not burden LLM with font-atlas restriction '{forbidden}'")

        s1_pre, s1_sk = dual.build_role_preamble("slow", exclude_skills=("hades2-world-lore",))
        s2_pre, s2_sk = dual.build_role_preamble("slow", exclude_skills=())
        self.assertNotIn("hades2-world-lore", s1_sk)
        self.assertNotIn("hades2-world-lore", s1_pre)
        self.assertIn("hades2-world-lore", s2_sk)
        self.assertIn("hades2-world-lore", s2_pre)

    def test_run11e_nameplate_personas_and_guests_layout_wiring(self) -> None:
        """Run 11e: 星光/墨渊 glyphs are in official zh-CN whitelist; nameplate font, rename command, and --layout guests are wired cleanly."""
        glyphs = blackboard.load_hades2_zh_glyphs()
        for ch in "星光墨渊":
            self.assertIn(ch, glyphs, f"Nameplate glyph {ch} must be in official zh-CN font atlas")
        self.assertEqual(blackboard.sanitize_hades2_zh_text("星光"), "星光")
        self.assertEqual(blackboard.sanitize_hades2_zh_text("墨渊"), "墨渊")

        nameplates_lua = (ROOT / "src" / "hack" / "nameplates.lua").read_text(encoding="utf-8")
        self.assertIn('Font = "LatoBold"', nameplates_lua)

        auth_probe = (ROOT / "tools" / "dual" / "authority-probe.lua")
        self.assertFalse(auth_probe.read_bytes().startswith(b"\xef\xbb\xbf"), "authority-probe.lua must not have UTF-8 BOM")
        auth_text = auth_probe.read_text(encoding="utf-8")
        self.assertIn("^rename (%d+) (.+)$", auth_text)
        self.assertIn("dual-rename-status.txt", auth_text)
        self.assertIn("hubSt.peersSent = {}", auth_text)

    def test_run11f_asymmetric_combat_styles_melee_rookie_vs_ranged_cast_guide(self) -> None:
        """Run 11f: Seat 1 (星光) fights pure close-range basic attacks (no Cast/Special); Seat 2 (墨渊) kites mid/long range with Cast + Special."""
        t1 = {"keepDistance": 170, "useCast": False, "useSpecial": False, "useDash": True}
        t2 = {"keepDistance": 320, "useCast": True, "useSpecial": True, "useDash": True}
        c1 = {"stance": "high_dps", "primarySkill": "attack"}
        c2 = {"stance": "dodge_first", "primarySkill": "special"}

        # Profile config assertions
        self.assertFalse(t1["useCast"])
        self.assertFalse(t1["useSpecial"])
        self.assertLessEqual(t1["keepDistance"], 185)
        self.assertEqual(c1["primarySkill"], "attack")

        self.assertTrue(t2["useCast"])
        self.assertTrue(t2["useSpecial"])
        self.assertGreaterEqual(t2["keepDistance"], 300)
        self.assertEqual(c2["primarySkill"], "special")

        # Motor behavior: Seat 1 approaches from 280px (doesn't whiff air) and only uses primary melee at 180px (never Cast/Special)
        plan1 = {"combatTactic": t1, "combatPlan": c1}
        ms1 = dual.MotorState()
        view_far = {
            "room": {"name": "F_Opening02", "inst": 2, "hubLocal": False},
            "hero": {"x": 500.0, "y": 500.0, "hp": 30, "maxHp": 30, "hpPct": 1.0, "alive": True},
            "enemies": [{"key": "e1", "id": 1, "x": 780.0, "y": 500.0, "dx": 280.0, "dy": 0.0, "dist": 280.0, "hp": 100, "maxHp": 100}],
            "hostileProjectiles": [], "modals": {},
        }
        act1_far = dual.compute_motor_step(view_far, plan1, {}, ms1, now=10.0)
        self.assertIn("approach", act1_far["reason"], "Melee rookie must close distance instead of swinging air at 280px")
        self.assertNotIn("cast", tuple(act1_far.get("tokens") or ()))
        self.assertNotIn("special", tuple(act1_far.get("tokens") or ()))

        view_melee = json.loads(json.dumps(view_far))
        view_melee["enemies"][0].update({"x": 680.0, "dx": 180.0, "dist": 180.0})
        for step_i in range(6):
            act1 = dual.compute_motor_step(view_melee, plan1, {}, ms1, now=11.0 + step_i * 0.4)
            toks1 = tuple(act1.get("tokens") or ())
            self.assertNotIn("cast", toks1, "Melee rookie must not press Cast")
            self.assertNotIn("special", toks1, "Melee rookie must not press Special")
            if toks1:
                self.assertEqual(toks1, ("attack",))

        # Motor behavior: Seat 2 drops Cast snare when enemy enters <= 285px and uses ranged Special at 340px
        plan2 = {"combatTactic": t2, "combatPlan": c2}
        ms2 = dual.MotorState()
        view_cast = json.loads(json.dumps(view_far))
        view_cast["enemies"][0].update({"x": 760.0, "dx": 260.0, "dist": 260.0})
        act2_cast = dual.compute_motor_step(view_cast, plan2, {}, ms2, now=10.0)
        self.assertEqual(act2_cast["tokens"], ("cast",), "Ranged guide should drop Cast snare on approaching enemy")

        view_range = json.loads(json.dumps(view_far))
        view_range["enemies"][0].update({"x": 840.0, "dx": 340.0, "dist": 340.0})
        act2_spec = dual.compute_motor_step(view_range, plan2, {}, ms2, now=10.5)
        self.assertEqual(act2_spec["tokens"], ("special",), "Ranged guide should sling Special at 340px")


class TestInputControlNotifications(unittest.TestCase):
    """Verify binary FastBrain control gate vs SlowBrain situation descriptions."""

    def test_normalize_input_control_and_observe_text(self) -> None:
        raw_nav = {
            "seat": 2,
            "connection": "ready",
            "room": {"name": "F_Opening01", "inst": 2, "hubLocal": False},
            "hero": {"seat": 2, "x": 100.0, "y": 100.0, "hp": 50, "maxHp": 50, "alive": True, "blocked": ["seatNav"], "blockMoveOnly": False},
            "modals": {},
        }
        v_nav = cli.build_player_view(raw_nav)
        ic = v_nav["inputControl"]
        self.assertFalse(ic["operable"])
        self.assertTrue(ic["locked"])
        self.assertFalse(ic["moveAllowed"])
        self.assertEqual(ic["reasons"], ["seatNav"])
        self.assertEqual(ic["primaryReason"], "seatNav")
        self.assertIn("系统正在接管角色走位散开防重叠", ic["situation"])
        obs_txt = cli.format_observe_text(v_nav)
        self.assertIn("InputControl:", obs_txt)
        self.assertIn("seatNav", obs_txt)
        self.assertIn("系统正在接管角色走位散开防重叠", obs_txt)

        # Attack-only block (bmv=True) keeps movement operable while preserving reasons
        raw_bmv = {
            "seat": 2,
            "room": {"name": "F_Opening01", "inst": 2, "hubLocal": False},
            "hero": {"seat": 2, "x": 100.0, "y": 100.0, "hp": 50, "maxHp": 50, "alive": True, "blocked": ["stock:AttackOnly"], "blockMoveOnly": True},
            "modals": {},
        }
        v_bmv = cli.build_player_view(raw_bmv)
        self.assertTrue(v_bmv["inputControl"]["moveAllowed"])
        self.assertFalse(v_bmv["inputControl"]["locked"])
        self.assertTrue(v_bmv["inputControl"]["operable"])
        self.assertEqual(v_bmv["inputControl"]["reasons"], ["stock:AttackOnly"])

        # Explicit inputControl payload from guest-probe.lua passes through cleanly
        raw_explicit = {
            "seat": 1,
            "room": {"name": "F_Opening01", "inst": 2, "hubLocal": False},
            "hero": {"seat": 1, "x": 160.0, "y": 120.0, "hp": 50, "maxHp": 50, "alive": True},
            "inputControl": {
                "operable": False,
                "locked": True,
                "moveAllowed": False,
                "reasons": ["stock:StartOver", "seatNav"],
                "primaryReason": "seatNav",
                "situation": "操作已锁定：系统正在接管角色走位散开防重叠(seatNav)、原版引擎锁定(stock:StartOver)",
            },
            "modals": {},
        }
        v_exp = cli.build_player_view(raw_explicit)
        self.assertEqual(v_exp["inputControl"]["reasons"], ["seatNav", "stock:StartOver"])
        self.assertTrue(v_exp["inputControl"]["locked"])
        self.assertIn("系统正在接管角色走位散开防重叠", v_exp["inputControl"]["situation"])

    def test_fastbrain_binary_lock_gate_reason_agnostic_and_clean_first_action_after_unlock(self) -> None:
        # Verify FastBrain produces identical neutral stop output regardless of lock reason,
        # clears residual button intent, and NEVER pollutes LocalNavigator obstacle/stall state.
        lock_reasons_cases = [
            ["seatNav"],
            ["stock:StartOver"],
            ["flashback"],
            ["custom_unknown_lock"],
        ]
        for reasons in lock_reasons_cases:
            ms = dual.MotorState(active_tokens=("dash",), press_until=99.0)
            ms.avoider.sync_room("F_Opening01:2")
            locked_view = {
                "room": {"name": "F_Opening01", "inst": 2, "hubLocal": False},
                "hero": {"seat": 2, "x": 100.0, "y": 100.0, "hp": 50, "maxHp": 50, "alive": True},
                "inputControl": {
                    "operable": False,
                    "locked": True,
                    "moveAllowed": False,
                    "reasons": reasons,
                    "primaryReason": reasons[0],
                    "situation": f"lock:{reasons[0]}",
                },
                "nearbyClearance": {"blocked": ["E", "SE", "NE"], "open": ["W", "N", "S"], "freeDistPx": {"E": 0, "W": 220}},
                "enemies": [{"key": "e1", "id": 1, "x": 300.0, "y": 100.0, "dx": 200.0, "dy": 0.0, "dist": 200.0, "hp": 40, "maxHp": 40, "alive": True}],
                "modals": {},
            }
            for step_i in range(8):
                act = dual.compute_motor_step(locked_view, {}, {}, ms, now=10.0 + step_i * 0.5)
                self.assertEqual(act["type"], "stop")
                self.assertEqual(act["moveX"], 0.0)
                self.assertEqual(act["moveY"], 0.0)
                self.assertEqual(act["tokens"], ())
                self.assertEqual(act["reason"], "control_locked")
            self.assertEqual(ms.active_tokens, ())
            self.assertEqual(ms.avoider.stuck_seconds(13.5), 0.0)
            self.assertEqual(len(ms.avoider.blocked_cells), 0, f"locked period must not learn obstacle cells for {reasons}")

            # Unlock edge at brand-new scattered coordinate (220, 140) with control_unlocked event:
            # first action immediately plans cleanly from new coordinate with zero stall contamination!
            unlocked_view = {
                "room": {"name": "F_Opening01", "inst": 2, "hubLocal": False},
                "hero": {"seat": 2, "x": 220.0, "y": 140.0, "hp": 50, "maxHp": 50, "alive": True},
                "inputControl": {
                    "operable": True,
                    "locked": False,
                    "moveAllowed": True,
                    "reasons": [],
                    "primaryReason": None,
                    "situation": "已恢复可操作",
                },
                "events": [{"seq": 7, "kind": "control_unlocked", "room": "F_Opening01", "summary": "已恢复可操作", "data": {"prevReasons": reasons, "x": 220.0, "y": 140.0}}],
                "nearbyClearance": {"blocked": [], "open": ["N", "NE", "E", "SE", "S", "SW", "W", "NW"], "freeDistPx": {"E": 220}},
                "enemies": [{"key": "e1", "id": 1, "x": 520.0, "y": 140.0, "dx": 300.0, "dy": 0.0, "dist": 300.0, "hp": 40, "maxHp": 40, "alive": True}],
                "modals": {},
            }
            first_act = dual.compute_motor_step(unlocked_view, {}, {}, ms, now=14.2)
            self.assertEqual(first_act["type"], "pad", "first action after unlock must execute immediately")
            self.assertFalse(ms.was_control_locked)
            self.assertEqual(ms.avoider.stuck_seconds(14.2), 0.0)

    def test_slowbrain_receives_situation_without_transient_seatnav_llm_spam(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            guest_dir = Path(td) / "guest2"
            guest_dir.mkdir(parents=True, exist_ok=True)
            state_dir = Path(td) / "state"
            client = cli.PlayerSeatClient(seat=2, profile_dir=guest_dir, state_dir=state_dir)
            runner = dual.DualBrainRunner(client=client, slow_brain=None, fast_brain=None)
            triggered: list[tuple[str, list[dict[str, Any]]]] = []

            def fake_trigger(reason: str, screenshot_path: Any = None, arrived_context: Any = None, game_events: Any = None) -> bool:
                triggered.append((reason, list(game_events or [])))
                return False

            runner._trigger_slow = fake_trigger  # type: ignore[method-assign]

            # 1. Transient seatNav control_locked updates SlowBrain cognitive situation without burning an LLM call
            view_locked = cli.build_player_view({
                "seat": 2,
                "room": {"name": "F_Opening01", "inst": 2, "hubLocal": False},
                "hero": {"seat": 2, "x": 100.0, "y": 100.0, "hp": 50, "maxHp": 50, "alive": True, "blocked": ["seatNav"]},
                "events": [
                    {
                        "seq": 1,
                        "kind": "control_locked",
                        "room": "F_Opening01",
                        "summary": "操作已锁定：系统正在接管角色走位散开防重叠(seatNav)",
                        "data": {"reasons": ["seatNav"], "situation": "操作已锁定：系统正在接管角色走位散开防重叠(seatNav)"},
                    }
                ],
                "modals": {},
            })
            runner._ingest_game_events(view_locked, now=1.0)
            res_transient = runner._ingest_game_events(view_locked, now=2.0)
            self.assertEqual(res_transient, [], "transient seatNav lock should not spam expensive SlowBrain LLM")
            self.assertEqual(len(triggered), 0)
            self.assertEqual(runner.stats["controlLockEvents"], 1)
            self.assertIn("系统正在接管角色走位散开防重叠", runner.stats["controlSituation"])

            # 2. control_unlocked updates cognitive situation cleanly without burning an LLM call
            view_unlocked = cli.build_player_view({
                "seat": 2,
                "room": {"name": "F_Opening01", "inst": 2, "hubLocal": False},
                "hero": {"seat": 2, "x": 220.0, "y": 140.0, "hp": 50, "maxHp": 50, "alive": True},
                "events": [
                    {
                        "seq": 2,
                        "kind": "control_unlocked",
                        "room": "F_Opening01",
                        "summary": "已恢复可操作",
                        "data": {"prevReasons": ["seatNav"], "situation": "已恢复可操作", "x": 220.0, "y": 140.0},
                    }
                ],
                "modals": {},
            })
            runner._ingest_game_events(view_unlocked, now=2.1)
            res_unlock = runner._ingest_game_events(view_unlocked, now=3.0)
            self.assertEqual(res_unlock, [])
            self.assertEqual(runner.stats["controlUnlockEvents"], 1)
            self.assertEqual(runner.stats["controlSituation"], "已恢复可操作")

            # 3. Non-transient lock (e.g. stock:BossIntro) wakes SlowBrain and carries situation text into prompt
            view_long = cli.build_player_view({
                "seat": 2,
                "room": {"name": "F_Boss01", "inst": 3, "hubLocal": False},
                "hero": {"seat": 2, "x": 300.0, "y": 300.0, "hp": 50, "maxHp": 50, "alive": True, "blocked": ["stock:BossIntro"]},
                "events": [
                    {
                        "seq": 3,
                        "kind": "control_locked",
                        "room": "F_Boss01",
                        "summary": "操作已锁定：原版引擎锁定(stock:BossIntro)",
                        "data": {"reasons": ["stock:BossIntro"], "situation": "操作已锁定：原版引擎锁定(stock:BossIntro)"},
                    }
                ],
                "modals": {},
            })
            runner._ingest_game_events(view_long, now=4.0)
            res_long = runner._ingest_game_events(view_long, now=5.0)
            self.assertEqual(len(res_long), 1)
            self.assertEqual(len(triggered), 1)
            prompt = dual.build_slow_prompt(view_long, {}, triggered[0][0], [], [], game_events=triggered[0][1])
            self.assertIn("状况说明: 操作已锁定：原版引擎锁定(stock:BossIntro)", prompt)
            self.assertIn("InputControl: operable=False locked=True", prompt)

    def test_hud_objectives_pass_through_and_format(self) -> None:
        raw = {
            "seat": 2,
            "connection": "joined",
            "room": {"name": "Hub_PreRun", "inst": 1, "hubLocal": True},
            "hero": {"seat": 2, "x": 100.0, "y": 100.0, "hp": 100, "maxHp": 100, "alive": True},
            "objectives": [
                {"name": "HitSkelly", "set": "HitSkelly", "text": "击中瑟勒米乌斯", "status": "Active", "goal": 20},
                {"name": "WeaponStaffSwing", "set": "HitSkelly", "text": "使用攻击", "status": "Complete"},
            ],
            "modals": {},
        }
        view = cli.build_player_view(raw)
        self.assertEqual(len(view["objectives"]), 2)
        txt = cli.format_observe_text(view)
        self.assertIn("Objectives (HitSkelly): 击中瑟勒米乌斯[待完成,goal=20]; 使用攻击[已完成]", txt)

    def test_agent_runtime_voice_volume_control(self) -> None:
        import struct
        import voice_io

        pcm = struct.pack("<4h", 10000, -10000, 20000, -20000)
        half = struct.unpack("<4h", voice_io.scale_pcm16_volume(pcm, 0.5))
        self.assertEqual(half, (5000, -5000, 10000, -10000))
        muted = struct.unpack("<4h", voice_io.scale_pcm16_volume(pcm, 0.0))
        self.assertEqual(muted, (0, 0, 0, 0))
        boosted = struct.unpack("<4h", voice_io.scale_pcm16_volume(pcm, 2.0))
        self.assertEqual(boosted, (20000, -20000, 32767, -32768))

        player = voice_io.NullAudioPlayer()
        out = voice_io.VoiceOutput(
            backend=voice_io.MockTTSBackend(),
            player=player,
            auto_start=False,
            volume=1.0,
        )
        self.assertEqual(out.get_volume(), 1.0)
        self.assertEqual(out.adjust_volume("down"), 0.7)
        self.assertEqual(player.get_volume(), 0.7)
        self.assertEqual(out.adjust_volume("up"), 1.0)
        self.assertEqual(out.adjust_volume("50%"), 0.5)
        self.assertEqual(out.adjust_volume(150), 1.5)
        self.assertEqual(out.adjust_volume("mute"), 0.0)
        self.assertEqual(out.adjust_volume("normal"), 1.0)
        self.assertIsNone(out.adjust_volume("invalid_spec"))

    def test_sensevoice_defaults_auto_preserves_okay_and_filters_silent_hallucination(self) -> None:
        import struct
        import voice_io

        asr = voice_io.SenseVoiceOfflineASR(model="m.onnx", tokens="tokens.txt")
        self.assertEqual(asr.language, "auto")
        self.assertEqual(voice_io.clean_asr_transcript("okay"), "okay")
        self.assertEqual(voice_io.clean_asr_transcript("OK."), "OK.")
        self.assertEqual(voice_io.clean_asr_transcript("go"), "go")
        self.assertEqual(voice_io.clean_asr_transcript("uh"), "")

        class _FakeResult:
            text = "okay"

        class _FakeStream:
            result = _FakeResult()

            def accept_waveform(self, _sr: int, _samples: list[float]) -> None:
                pass

        class _FakeRec:
            def __init__(self) -> None:
                self.calls = 0

            def create_stream(self) -> _FakeStream:
                return _FakeStream()

            def decode_stream(self, _s: _FakeStream) -> None:
                self.calls += 1

        rec = _FakeRec()
        stream = voice_io._SenseVoiceStream(rec)
        # Silent / floor-noise PTT tap must NOT invoke SenseVoice or hallucinate
        stream.accept_pcm16(b"\x00\x00" * 1600, 16000)
        self.assertEqual(stream.finalize(), "")
        self.assertEqual(rec.calls, 0)

        # Soft spoken "okay" (~ -38 dBFS) passes relaxed energy floor and decodes normally
        soft_pcm = struct.pack("<1600h", *([400, -400] * 800))
        stream2 = voice_io._SenseVoiceStream(rec)
        stream2.accept_pcm16(soft_pcm, 16000)
        self.assertEqual(stream2.finalize(), "okay")
        self.assertEqual(rec.calls, 1)

    def test_hub_intent_stay_executes_fresh_interact_and_clears_stale_interact(self) -> None:
        view = {
            "room": {"name": "Hub_PreRun", "inst": 1, "hubLocal": True},
            "hero": {"seat": 1, "x": 100.0, "y": 100.0, "hp": 30, "maxHp": 30, "alive": True},
            "allInteractables": [
                {
                    "id": 589766,
                    "kind": "facility",
                    "type": "MetaUpgradeScreen",
                    "displayName": "阿卡那祭坛",
                    "x": 160.0,
                    "y": 100.0,
                    "useX": 160.0,
                    "useY": 100.0,
                    "dist": 60.0,
                    "interactDistance": 220.0,
                    "interactable": True,
                }
            ],
            "modals": {},
        }
        ms = dual.MotorState()
        fresh_plan = {
            "hubIntent": {"mode": "stay"},
            "interact": {"targetId": 589766, "targetKind": "facility", "room": "Hub_PreRun", "authorizedAt": time.time()},
        }
        step = dual._compute_hub_intent_step(view, fresh_plan, ms, now=10.0, hub_cfg=dual.HubAutonomyConfig())
        self.assertEqual(step["type"], "pad")
        self.assertEqual(step["tokens"], ("interact",))
        self.assertTrue(step.get("_hubIntentDone"))

        stale_plan = {
            "hubIntent": {"mode": "stay"},
            "interact": {"targetId": 589766, "targetKind": "facility", "room": "Hub_PreRun", "authorizedAt": time.time() - 30.0},
        }
        step_stale = dual._compute_hub_intent_step(view, stale_plan, ms, now=12.0, hub_cfg=dual.HubAutonomyConfig())
        self.assertEqual(step_stale["type"], "stop")
        self.assertTrue(step_stale.get("_clearStaleInteract"))

    def test_cli_ui_inspect_and_screen_page_commands(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            pdir = Path(tmp)
            obs_payload = {
                "schema": 1,
                "ts": 100.0,
                "connection": "joined",
                "seat": 1,
                "tick": 88,
                "room": {"name": "Hub_Main", "inst": 1, "hubLocal": True},
                "hero": {"seat": 1, "x": 400.0, "y": 500.0, "hp": 30, "maxHp": 30, "alive": True},
                "modals": {
                    "activeScreens": ["QuestLog"],
                    "activeScreen": {
                        "name": "QuestLog",
                        "selectedId": 7001,
                        "selectedName": "QuestUnlockMoros",
                        "buttons": [{"id": 7099, "key": "CloseButton", "label": "关闭", "hotkey": "Cancel"}],
                        "items": [
                            {"id": 7001, "index": 1, "key": "QuestButton1", "name": "QuestUnlockMoros", "label": "毁灭使者", "selected": True, "hoverFn": "MouseOverQuest"},
                            {"id": 7002, "index": 2, "key": "QuestButton2", "name": "QuestPetFrog", "label": "魔宠倾诉", "hoverFn": "MouseOverQuest"},
                        ],
                    },
                    "questLog": {
                        "totalQuests": 2,
                        "numToCashOut": 1,
                        "scrollOffset": 0,
                        "itemsPerPage": 10,
                        "selectedQuest": {
                            "index": 1,
                            "id": 7001,
                            "name": "QuestUnlockMoros",
                            "title": "毁灭使者",
                            "description": "召唤命运使者。",
                            "status": "ready",
                            "rewardResource": "MetaCurrency",
                            "rewardDisplayName": "骨灰",
                            "rewardAmount": 40,
                            "completedCount": 1,
                            "totalCount": 1,
                            "requirements": [{"key": "MorosFirstMeeting", "label": "召唤摩罗斯", "complete": True}],
                        },
                        "quests": [
                            {"index": 1, "id": 7001, "name": "QuestUnlockMoros", "title": "毁灭使者", "status": "ready", "selected": True, "completedCount": 1, "totalCount": 1},
                            {"index": 2, "id": 7002, "name": "QuestPetFrog", "title": "魔宠倾诉", "status": "incomplete", "selected": False, "completedCount": 0, "totalCount": 3},
                        ],
                    },
                },
            }
            (pdir / "player-observe.json").write_text(json.dumps(obs_payload, ensure_ascii=False), encoding="utf-8")

            buf = __import__("io").StringIO()
            with __import__("contextlib").redirect_stdout(buf):
                rc = cli.main(["--seat", "0", "--profile-dir", str(pdir), "ui", "inspect", "--format", "text"])
            self.assertEqual(rc, 0)
            out_txt = buf.getvalue()
            self.assertIn("QuestLog: total=2 readyToCashOut=1", out_txt)
            self.assertIn("毁灭使者", out_txt)
            self.assertIn("召唤命运使者。", out_txt)
            self.assertIn("✓召唤摩罗斯", out_txt)

            # Verify `ui select`, `ui scroll`, `ui click`, `ui close` emit pure-player guestui-cmd.txt RPCs
            def _reply_worker() -> None:
                cmd_file = pdir / "guestui-cmd.txt"
                rep_file = pdir / "guestui-reply.txt"
                seen = set()
                t0 = time.monotonic()
                while time.monotonic() - t0 < 2.5 and len(seen) < 4:
                    if cmd_file.exists():
                        try:
                            line = cmd_file.read_text(encoding="utf-8").strip()
                        except OSError:
                            time.sleep(0.005)
                            continue
                        if line and line not in seen:
                            seen.add(line)
                            cid = line.split()[0]
                            rep_file.write_text(f"{cid} ok test\n", encoding="utf-8")
                    time.sleep(0.01)

            t = threading.Thread(target=_reply_worker, daemon=True)
            t.start()
            client = cli.PlayerSeatClient(seat=0, profile_dir=pdir)
            self.assertTrue(client.screen_select("QuestPetFrog")["ok"])
            self.assertTrue(client.screen_scroll("down")["ok"])
            self.assertTrue(client.screen_click("QuestUnlockMoros")["ok"])
            self.assertTrue(client.close_screen("QuestLog")["ok"])
            t.join(timeout=1.0)

    def test_cli_navigate_to_delegates_to_engine_nav_target(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            pdir = Path(tmp)
            obs_file = pdir / "player-observe.json"

            def _write_obs(hx: float, hy: float, nav_moving: bool) -> None:
                payload = {
                    "schema": 1,
                    "ts": 100.0,
                    "connection": "joined",
                    "seat": 1,
                    "tick": 90,
                    "room": {"name": "Hub_Main", "inst": 1, "hubLocal": True},
                    "hero": {"seat": 1, "x": hx, "y": hy, "hp": 30, "maxHp": 30, "alive": True, "navMoving": nav_moving},
                    "inputControl": {"operable": True, "locked": False, "moveAllowed": True, "reasons": []},
                    "interactables": [
                        {
                            "id": 560662,
                            "kind": "facility",
                            "type": "QuestLog",
                            "displayName": "命运清单",
                            "x": 1000.0,
                            "y": 500.0,
                            "useX": 1000.0,
                            "useY": 500.0,
                            "interactDistance": 200.0,
                            "interactable": True,
                        }
                    ],
                    "modals": {},
                }
                obs_file.write_text(json.dumps(payload, ensure_ascii=False), encoding="utf-8")

            _write_obs(200.0, 500.0, False)
            seen_cmds: list[str] = []

            def _engine_nav_responder() -> None:
                cmd_file = pdir / "guestui-cmd.txt"
                rep_file = pdir / "guestui-reply.txt"
                seen = set()
                t0 = time.monotonic()
                while time.monotonic() - t0 < 2.5 and len(seen_cmds) < 2:
                    if cmd_file.exists():
                        try:
                            line = cmd_file.read_text(encoding="utf-8").strip()
                        except OSError:
                            time.sleep(0.005)
                            continue
                        if line and line not in seen:
                            seen.add(line)
                            seen_cmds.append(line)
                            parts = line.split()
                            cid = parts[0]
                            rep_file.write_text(f"{cid} ok nav\n", encoding="utf-8")
                            if len(parts) >= 3 and parts[1] == "nav" and parts[2] == "target":
                                _write_obs(840.0, 500.0, True)
                    time.sleep(0.01)

            t = threading.Thread(target=_engine_nav_responder, daemon=True)
            t.start()
            client = cli.PlayerSeatClient(seat=0, profile_dir=pdir)
            res = client.navigate_to(name="QuestLog", reach=165.0, timeout=3.0, step_sec=0.06)
            t.join(timeout=1.0)
            self.assertTrue(res["ok"])
            self.assertTrue(res["arrived"])
            self.assertEqual(res["mode"], "engine_nav")
            self.assertTrue(any("nav target 560662 180" in c for c in seen_cmds), f"seen_cmds={seen_cmds}")
            self.assertTrue(any("nav stop" in c for c in seen_cmds), f"seen_cmds={seen_cmds}")

    def test_resident_tcp_daemon_ipc_forwarding_and_composite_ops(self) -> None:
        import player_daemon as pd
        from ipc_wire import daemon_rpc

        with tempfile.TemporaryDirectory() as tmp:
            pdir = Path(tmp)
            obs_file = pdir / "player-observe.json"

            def _make_obs(*, active_screens: list[str] | None = None, dlg: dict[str, Any] | None = None) -> dict[str, Any]:
                modals: dict[str, Any] = {"activeScreens": active_screens or []}
                if active_screens and "QuestLog" in active_screens:
                    modals["questLog"] = {
                        "totalQuests": 2,
                        "numToCashOut": 1,
                        "scrollOffset": 0,
                        "itemsPerPage": 10,
                        "quests": [
                            {"index": 1, "id": 7001, "name": "QuestUnlockMoros", "title": "毁灭使者", "status": "ready", "selected": True, "completedCount": 1, "totalCount": 1, "rewardDisplayName": "蜜露", "rewardResource": "GiftPoints", "rewardAmount": 1},
                            {"index": 2, "id": 7002, "name": "QuestUnlockDagger", "title": "纯银之刃", "status": "ready", "selected": False, "completedCount": 1, "totalCount": 1, "rewardDisplayName": "摩吕草", "rewardResource": "PlantFMoly", "rewardAmount": 1},
                        ],
                    }
                if dlg is not None:
                    modals["dialogue"] = dlg
                return {
                    "schema": 1,
                    "ts": 100.0,
                    "connection": "joined",
                    "seat": 1,
                    "tick": 120,
                    "room": {"name": "Hub_Main", "inst": 1, "hubLocal": True},
                    "hero": {"seat": 1, "x": 4590.0, "y": 8740.0, "hp": 30, "maxHp": 30, "alive": True, "navMoving": False},
                    "inputControl": {"operable": True, "locked": False, "moveAllowed": True, "reasons": []},
                    "interactables": [
                        {
                            "id": 560662,
                            "kind": "facility",
                            "type": "QuestLog",
                            "displayName": "命运清单",
                            "x": 4505.0,
                            "y": 8738.0,
                            "useX": 4505.0,
                            "useY": 8738.0,
                            "interactDistance": 200.0,
                            "interactable": True,
                        },
                        {
                            "id": 566832,
                            "kind": "npc",
                            "type": "NPC_Dora_01",
                            "displayName": "朵拉",
                            "x": 4620.0,
                            "y": 8740.0,
                            "useX": 4620.0,
                            "useY": 8740.0,
                            "interactDistance": 200.0,
                            "interactable": True,
                        },
                    ],
                    "modals": modals,
                }

            obs_file.write_text(json.dumps(_make_obs(), ensure_ascii=False), encoding="utf-8")

            stop_responder = threading.Event()
            dialogue_pages = [
                {"active": True, "speakerDisplayName": "朵拉", "text": "第一页台词", "waitingFor": "next"},
                {"active": True, "speakerDisplayName": "墨利诺厄", "text": "第二页台词", "waitingFor": "playing"},
            ]
            page_idx = {"i": -1}
            ui_cmds: list[str] = []

            def _mock_game_responder() -> None:
                own_in = pdir / "own-input.txt"
                ui_cmd = pdir / "guestui-cmd.txt"
                ui_rep = pdir / "guestui-reply.txt"
                talk_cmd = pdir / "talk.txt"
                talk_rep = pdir / "talk-reply.txt"
                seen_in = set()
                seen_ui = set()
                seen_talk = set()
                mode = {"target": "quest"}
                while not stop_responder.is_set():
                    if own_in.exists():
                        try:
                            txt = own_in.read_text(encoding="utf-8").strip()
                        except OSError:
                            txt = ""
                        if txt and txt not in seen_in:
                            seen_in.add(txt)
                            if "interact" in txt:
                                if mode["target"] == "quest":
                                    cli._atomic_write_text(obs_file, json.dumps(_make_obs(active_screens=["QuestLog"]), ensure_ascii=False))
                                else:
                                    page_idx["i"] = 0
                                    cli._atomic_write_text(obs_file, json.dumps(_make_obs(dlg=dialogue_pages[0]), ensure_ascii=False))
                    if ui_cmd.exists():
                        try:
                            line = ui_cmd.read_text(encoding="utf-8").strip()
                        except OSError:
                            line = ""
                        if line and line not in seen_ui:
                            seen_ui.add(line)
                            ui_cmds.append(line)
                            cid = line.split()[0]
                            if "screen close" in line:
                                mode["target"] = "npc"
                                cli._atomic_write_text(obs_file, json.dumps(_make_obs(), ensure_ascii=False))
                            ui_rep.write_text(f"{cid} ok screen\n", encoding="utf-8")
                    if talk_cmd.exists():
                        try:
                            line = talk_cmd.read_text(encoding="utf-8").strip()
                        except OSError:
                            line = ""
                        if line and line not in seen_talk:
                            seen_talk.add(line)
                            cid = line.split()[0]
                            page_idx["i"] += 1
                            if page_idx["i"] < len(dialogue_pages):
                                cli._atomic_write_text(obs_file, json.dumps(_make_obs(dlg=dialogue_pages[page_idx["i"]]), ensure_ascii=False))
                            else:
                                cli._atomic_write_text(obs_file, json.dumps(_make_obs(), ensure_ascii=False))
                            talk_rep.write_text(f"{cid} ok talk\n", encoding="utf-8")
                    time.sleep(0.01)

            resp_thread = threading.Thread(target=_mock_game_responder, daemon=True)
            resp_thread.start()

            daemon = pd.PlayerSeatDaemon(profile_dir=pdir, seat=1, sender_name="星光", voice_id="starlight_catgirl")
            tcp_srv = pd.PlayerTcpDaemonServer(daemon)
            tcp_srv.start_in_thread()
            try:
                t0 = time.perf_counter()
                pong = daemon_rpc(pdir, "ping")
                ping_ms = (time.perf_counter() - t0) * 1000.0
                self.assertIsNotNone(pong)
                assert pong is not None
                self.assertTrue(pong["ok"])
                self.assertLess(ping_ms, 50.0)

                # 1. Standard cli.main forwards transparently over TCP IPC to the warm daemon
                out_buf = __import__("io").StringIO()
                with __import__("contextlib").redirect_stdout(out_buf):
                    rc = cli.main(["--seat", "0", "--profile-dir", str(pdir), "interact", "--id", "560662", "--reach", "165"])
                self.assertEqual(rc, 0)
                inter_res = json.loads(out_buf.getvalue())
                self.assertTrue(inter_res["ok"])
                self.assertTrue(inter_res["uiOpened"])
                self.assertIn("QuestUnlockMoros", inter_res["uiSummary"])
                self.assertGreaterEqual(daemon.requests_served, 2)

                # 2. Batch UI sequence executes inside resident daemon with zero subprocess cold-starts
                out_buf2 = __import__("io").StringIO()
                with __import__("contextlib").redirect_stdout(out_buf2):
                    rc2 = cli.main([
                        "--seat", "0", "--profile-dir", str(pdir),
                        "ui", "batch", "select:#1;select:#2;click:QuestUnlockMoros;close",
                        "--screen", "QuestLog", "--dwell", "0.01", "--format", "text",
                    ])
                self.assertEqual(rc2, 0)
                batch_res = json.loads(out_buf2.getvalue())
                self.assertTrue(batch_res["ok"])
                self.assertEqual(batch_res["count"], 4)

                # 3. Full multi-page NPC conversation executes in ONE resident call (`talk complete`) AND piggybacks `[Briefing]`
                out_buf3 = __import__("io").StringIO()
                with __import__("contextlib").redirect_stdout(out_buf3):
                    rc3 = cli.main([
                        "--seat", "0", "--profile-dir", str(pdir),
                        "talk", "complete", "--id", "566832", "--dwell", "0.01",
                    ])
                self.assertEqual(rc3, 0)
                talk_res = json.loads(out_buf3.getvalue())
                self.assertTrue(talk_res["ok"])
                self.assertTrue(talk_res["completed"])
                self.assertEqual(talk_res["pagesRead"], 2)
                self.assertEqual(talk_res["transcript"][0]["text"], "第一页台词")
                self.assertEqual(talk_res["transcript"][1]["text"], "第二页台词")
                self.assertIn("[Briefing]", talk_res.get("briefing", ""))

                # 4. Warm resident partyVoice say + inbox + on-demand `player_briefing` spatial/unread checks
                say_res = daemon.tool_party_say(text="墨渊你好，我已经领完毁灭使者拿到蜜露了！")
                self.assertTrue(say_res["ok"])
                tx_lines = (pdir / "party-voice-tx.jsonl").read_text(encoding="utf-8").splitlines()
                self.assertEqual(len(tx_lines), 1)
                # Simulate a reply from Seat 2 (墨渊) + ally standing right beside Seat 1 (dist=180px <= 260px -> 就在身边)
                ally_obs = _make_obs()
                ally_obs["allies"] = [
                    {
                        "seat": 2,
                        "key": "peer:2",
                        "name": "墨渊",
                        "x": 4750.0,
                        "y": 8740.0,
                        "moving": False,
                        "speed": 0.0,
                        "hp": 30,
                        "maxHp": 30,
                        "mana": 50,
                        "maxMana": 50,
                        "alive": True,
                        "hubMap": "Hub_Main",
                        "sameMap": True,
                    }
                ]
                cli._atomic_write_text(obs_file, json.dumps(ally_obs, ensure_ascii=False))
                rx_msg = json.dumps(
                    {
                        "v": 1,
                        "kind": "final",
                        "utteranceId": "s2-test1",
                        "seat": 2,
                        "senderName": "墨渊",
                        "text": "我已经走到你旁边了，朵拉说了什么？",
                        "ts": time.time() - 3.0,
                    },
                    ensure_ascii=False,
                )
                (pdir / "party-voice-rx.jsonl").write_text(tx_lines[0] + "\n" + rx_msg + "\n", encoding="utf-8")

                brief_txt1 = daemon.tool_briefing(fmt="text")
                self.assertIn("[Briefing]", brief_txt1)
                self.assertIn("就在身边(dist=160px, pos=4750,8740)", brief_txt1)
                self.assertIn("Unread(1):", brief_txt1)
                self.assertIn("我已经走到你旁边了", brief_txt1)

                # Subsequent briefing after unread cursor advances reports Unread(0)
                brief_txt2 = daemon.tool_briefing(fmt="text")
                self.assertIn("Unread(0)", brief_txt2)

                inbox1 = daemon.tool_party_inbox(only_new=True)
                self.assertEqual(inbox1["count"], 2)
                self.assertIn("星光", inbox1["formatted"])
                inbox2 = daemon.tool_party_inbox(only_new=True)
                self.assertEqual(inbox2["count"], 0)
            finally:
                stop_responder.set()
                tcp_srv.close()
                resp_thread.join(timeout=1.0)

    def test_resident_mcp_stdio_protocol_and_persistent_pipe(self) -> None:
        import subprocess
        import sys
        import player_daemon as pd

        with tempfile.TemporaryDirectory() as tmp:
            pdir = Path(tmp)
            obs_payload = {
                "schema": 1,
                "ts": 100.0,
                "connection": "joined",
                "seat": 2,
                "tick": 55,
                "room": {"name": "Hub_Main", "inst": 1, "hubLocal": True},
                "hero": {"seat": 2, "x": 6600.0, "y": 9100.0, "hp": 30, "maxHp": 30, "alive": True},
                "inputControl": {"operable": True, "locked": False, "moveAllowed": True, "reasons": []},
                "interactables": [
                    {
                        "id": 556921,
                        "kind": "npc",
                        "type": "NPC_Hecate_01",
                        "displayName": "赫卡忒",
                        "x": 6600.0,
                        "y": 9025.0,
                        "interactDistance": 200.0,
                        "interactable": True,
                        "hasAlert": True,
                    }
                ],
                "modals": {},
            }
            (pdir / "player-observe.json").write_text(json.dumps(obs_payload, ensure_ascii=False), encoding="utf-8")

            spec = pd.build_player_mcp_server_spec(
                profile_dir=pdir,
                seat=2,
                sender_name="墨渊",
                voice_id="moyuan_guide",
            )
            proc = subprocess.Popen(
                [spec["command"]] + spec["args"],
                stdin=subprocess.PIPE,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
                encoding="utf-8",
                bufsize=1,
            )
            try:
                assert proc.stdin is not None and proc.stdout is not None
                # 1. `server/discover` immediately returns -32601 (no timeout hang in `agy acp` 1.5+)
                proc.stdin.write(json.dumps({"jsonrpc": "2.0", "id": 1, "method": "server/discover", "params": {}}) + "\n")
                proc.stdin.flush()
                r1 = json.loads(proc.stdout.readline())
                self.assertEqual(r1["error"]["code"], -32601)

                # 2. `initialize` + `tools/list`
                proc.stdin.write(json.dumps({"jsonrpc": "2.0", "id": 2, "method": "initialize", "params": {}}) + "\n")
                proc.stdin.write(json.dumps({"jsonrpc": "2.0", "method": "notifications/initialized", "params": {}}) + "\n")
                proc.stdin.write(json.dumps({"jsonrpc": "2.0", "id": 3, "method": "tools/list", "params": {}}) + "\n")
                proc.stdin.flush()
                r2 = json.loads(proc.stdout.readline())
                r3 = json.loads(proc.stdout.readline())
                self.assertEqual(r2["result"]["serverInfo"]["name"], "h2t_player")
                tool_names = {t["name"] for t in r3["result"]["tools"]}
                self.assertIn("player_interact", tool_names)
                self.assertIn("player_talk_npc", tool_names)
                self.assertIn("player_ui_batch", tool_names)
                self.assertIn("player_party_say", tool_names)

                # 3. Sub-5ms persistent pipe `tools/call` execution
                t0 = time.perf_counter()
                proc.stdin.write(
                    json.dumps(
                        {
                            "jsonrpc": "2.0",
                            "id": 4,
                            "method": "tools/call",
                            "params": {"name": "player_interactables", "arguments": {"kind": "npc"}},
                        }
                    )
                    + "\n"
                )
                proc.stdin.flush()
                r4 = json.loads(proc.stdout.readline())
                dt_ms = (time.perf_counter() - t0) * 1000.0
                self.assertFalse(r4["result"]["isError"])
                self.assertIn("赫卡忒", r4["result"]["content"][0]["text"])
                self.assertLess(dt_ms, 80.0)
            finally:
                for stream in (proc.stdin, proc.stdout, proc.stderr):
                    if stream is not None:
                        try:
                            stream.close()
                        except Exception:
                            pass
                proc.terminate()
                proc.wait(timeout=3.0)

    def test_modular_submodules_and_dual_mcp_coop_runner(self) -> None:
        import subprocess
        import sys
        import agy_client as ac
        import brain_prompts
        import briefing
        import mcp_stdio
        import motor_control
        import player_view
        import run_dual_mcp_coop as coop
        import seat_client

        # 1. Verify modular submodule exports match re-exported hubs
        self.assertIs(cli.build_player_view, player_view.build_player_view)
        self.assertIs(cli.PlayerSeatClient, seat_client.PlayerSeatClient)
        self.assertIs(dual.build_slow_prompt, brain_prompts.build_slow_prompt)
        self.assertIs(dual.compute_motor_step, motor_control.compute_motor_step)
        self.assertIsNotNone(briefing.BriefingTracker)
        self.assertIn("player_briefing", {t["name"] for t in mcp_stdio.MCP_TOOLS_SCHEMA})

        # 2. Verify run_dual_mcp_coop CLI parser, prompt builder, skills preamble, and D040 Saved Games guard
        parsed = coop.build_arg_parser().parse_args(
            ["--seat1-name", "星光", "--seat2-name", "墨渊", "--port", "27790"]
        )
        self.assertEqual(parsed.seat1_name, "星光")
        self.assertEqual(parsed.seat2_name, "墨渊")
        self.assertEqual(parsed.port, 27790)

        pre = coop.build_coop_skills_preamble()
        self.assertIn("coop-briefing", pre)
        p1 = coop.build_coop_agent_prompt(1, "星光", "墨渊")
        p2 = coop.build_coop_agent_prompt(2, "墨渊", "星光")
        self.assertIn("QuestUnlockMoros", p1)
        self.assertIn("NPC_Hecate_01", p2)

        with self.assertRaises(ValueError):
            coop.ensure_not_saved_games_path(r"C:\Users\alice\Saved Games\Hades II\work", "--work-dir")

        # 3. Verify stage_hub_quests.lua refuses any Saved Games target path (D040)
        repo_root = Path(__file__).resolve().parents[1]
        stage_lua = repo_root / "tools" / "dual" / "stage_hub_quests.lua"
        bad_lua = subprocess.run(
            ["texlua", str(stage_lua), "dummy_scripts", r"C:\Users\alice\Saved Games\Hades II\save"],
            cwd=str(repo_root),
            capture_output=True,
            text=True,
            timeout=10,
        )
        self.assertNotEqual(bad_lua.returncode, 0)
        self.assertIn("REFUSED (D040)", (bad_lua.stdout or "") + (bad_lua.stderr or ""))

        # 4. Verify CliAgentSession auto-approves MCP tool permissions and returns natural text
        fake_acp_code = (
            "import json, sys\n"
            "for line in sys.stdin:\n"
            "    req = json.loads(line)\n"
            "    m = req.get('method')\n"
            "    rid = req.get('id')\n"
            "    if m == 'initialize':\n"
            "        sys.stdout.write(json.dumps({'jsonrpc':'2.0','id':rid,'result':{'agentCapabilities':{}}}) + '\\n')\n"
            "    elif m == 'session/new':\n"
            "        sys.stdout.write(json.dumps({'jsonrpc':'2.0','id':rid,'result':{'sessionId':'s1','models':{'availableModels':[]}}}) + '\\n')\n"
            "    elif m == 'session/set_model':\n"
            "        sys.stdout.write(json.dumps({'jsonrpc':'2.0','id':rid,'result':{}}) + '\\n')\n"
            "    elif m == 'session/prompt':\n"
            "        sys.stdout.write(json.dumps({'jsonrpc':'2.0','id':99,'method':'session/request_permission','params':{'options':[{'optionId':'allow_once','kind':'allow'}]}}) + '\\n')\n"
            "        sys.stdout.flush()\n"
            "        perm = json.loads(sys.stdin.readline())\n"
            "        opt = perm['result']['outcome'].get('optionId')\n"
            "        sys.stdout.write(json.dumps({'jsonrpc':'2.0','method':'session/update','params':{'update':{'sessionUpdate':'tool_call','title':'player_briefing'}}}) + '\\n')\n"
            "        sys.stdout.write(json.dumps({'jsonrpc':'2.0','method':'session/update','params':{'update':{'sessionUpdate':'agent_message_chunk','content':{'type':'text','text':f'done:{opt}'}}}}) + '\\n')\n"
            "        sys.stdout.write(json.dumps({'jsonrpc':'2.0','id':rid,'result':{'stopReason':'end_turn'}}) + '\\n')\n"
            "    sys.stdout.flush()\n"
        )
        seen_tools: list[str] = []
        with tempfile.TemporaryDirectory() as tmp:
            fake_script = Path(tmp) / "fake_agy.py"
            fake_script.write_text(fake_acp_code, encoding="utf-8")
            fake_bat = Path(tmp) / ("fake_agy.cmd" if os.name == "nt" else "fake_agy.sh")
            if os.name == "nt":
                fake_bat.write_text(f'@"{sys.executable}" -u "{fake_script}" %*\r\n', encoding="utf-8")
            else:
                fake_bat.write_text(f'#!/bin/sh\nexec "{sys.executable}" -u "{fake_script}" "$@"\n', encoding="utf-8")
                fake_bat.chmod(0o755)
            old_bin = os.environ.get("H2T_AGY_BIN")
            os.environ["H2T_AGY_BIN"] = str(fake_bat)
            try:
                sess = ac.CliAgentSession(
                    model_id="gemini-4-neon-medium",
                    name="TestCliAgent",
                    cwd=tmp,
                    system_preamble="<preamble/>",
                    on_tool_call=lambda title, _u: seen_tools.append(title),
                )
                try:
                    out = sess.run_prompt("hello coop", timeout=10.0)
                    self.assertEqual(out, "done:allow_once")
                    self.assertEqual(seen_tools, ["player_briefing"])
                finally:
                    sess.close()
            finally:
                if old_bin is None:
                    os.environ.pop("H2T_AGY_BIN", None)
                else:
                    os.environ["H2T_AGY_BIN"] = old_bin

    def test_dungeon_combat_door_and_reward_tools(self) -> None:
        import player_daemon as pd

        with tempfile.TemporaryDirectory() as tmp:
            pdir = Path(tmp)
            obs_file = pdir / "player-observe.json"
            in_file = pdir / "own-input.txt"
            ui_cmd = pdir / "guestui-cmd.txt"
            ui_rep = pdir / "guestui-reply.txt"
            talk_cmd = pdir / "talk.txt"
            talk_rep = pdir / "talk-reply.txt"
            vote_cmd = pdir / "exit-vote.txt"
            vote_rep = pdir / "exit-vote-reply.txt"

            state: dict[str, Any] = {
                "room": "Hub_PreRun",
                "inst": 1,
                "hubLocal": True,
                "hx": 1200.0,
                "hy": 1400.0,
                "cutsceneLock": False,
                "dlgIdx": -1,
                "boonOpen": False,
                "rewardPresent": False,
                "exitsUnlocked": True,
                "encActive": False,
                "encDone": False,
                "wave": 0,
                "swings": 0,
            }
            apollo_pages = [
                {"active": True, "speakerDisplayName": "阿波罗", "text": "堂妹，收下我的光芒吧！", "waitingFor": "advance"},
                {"active": True, "speakerDisplayName": "墨利诺厄", "text": "多谢阿波罗堂兄相助。", "waitingFor": "advance"},
            ]

            def _write_state() -> None:
                doors: list[dict[str, Any]] = []
                rewards: list[dict[str, Any]] = []
                enemies: list[dict[str, Any]] = []
                modals: dict[str, Any] = {}
                if state["room"] == "Hub_PreRun":
                    doors = [
                        {
                            "id": 421119,
                            "kind": "door",
                            "type": "PreRunReturn",
                            "targetMap": "Hub_Main",
                            "func": "DeathAreaSwitchRoom",
                            "x": 900.0,
                            "y": 1100.0,
                            "interactDistance": 220.0,
                            "interactable": True,
                        },
                        {
                            "id": 420947,
                            "kind": "door",
                            "type": "EscapeDoor",
                            "displayName": "冥界大门",
                            "func": "UseEscapeDoor",
                            "startingBiome": "F",
                            "x": 1360.0,
                            "y": 1520.0,
                            "interactDistance": 250.0,
                            "interactable": True,
                        },
                    ]
                elif state["room"] == "F_Opening01":
                    if state["rewardPresent"]:
                        rewards = [
                            {
                                "id": 510001,
                                "key": "rew:510001",
                                "kind": "reward",
                                "type": "ApolloUpgrade",
                                "displayName": "阿波罗祝福",
                                "state": "present",
                                "x": 1500.0,
                                "y": 1520.0,
                                "interactDistance": 180.0,
                                "interactable": True,
                            }
                        ]
                    if state["exitsUnlocked"]:
                        doors = [
                            {
                                "id": 510099,
                                "kind": "door",
                                "type": "ErebusExitDoor",
                                "displayName": "厄瑞玻斯出口",
                                "rewardType": "RoomMoneyDrop",
                                "x": 1720.0,
                                "y": 1520.0,
                                "interactable": True,
                            }
                        ]
                elif state["room"] == "F_Combat01":
                    if state["wave"] in (1, 3):
                        enemies = [
                            {
                                "key": f"w{state['wave']}_e1",
                                "type": "Guard",
                                "x": state["hx"] + 135.0,
                                "y": state["hy"],
                                "hp": 40,
                                "maxHp": 60,
                                "alive": True,
                            }
                        ]
                    elif state["encDone"]:
                        rewards = [
                            {
                                "id": 520001,
                                "key": "rew:520001",
                                "kind": "reward",
                                "type": "RoomMoneyDrop",
                                "state": "present",
                                "x": state["hx"] + 90.0,
                                "y": state["hy"],
                                "interactDistance": 170.0,
                                "interactable": True,
                            }
                        ]

                if state["cutsceneLock"]:
                    modals["cutsceneLock"] = True
                if 0 <= state["dlgIdx"] < len(apollo_pages):
                    modals["dialogue"] = apollo_pages[state["dlgIdx"]]
                if state["boonOpen"]:
                    modals["boon"] = {
                        "opportunity": "op_apollo_1",
                        "loot": "ApolloUpgrade",
                        "options": [
                            {"index": 1, "name": "ApolloSprintBoon", "displayName": "炫目奔行", "rarity": "Common"},
                            {"index": 2, "name": "ApolloWeaponBoon", "displayName": "新星打击", "rarity": "Epic"},
                            {"index": 3, "name": "ApolloCastBoon", "displayName": "骄阳法阵", "rarity": "Rare"},
                        ],
                    }

                locked = bool(state["cutsceneLock"] or (0 <= state["dlgIdx"] < len(apollo_pages)))
                doc = {
                    "schema": 1,
                    "ts": time.time(),
                    "connection": "joined",
                    "seat": 1,
                    "tick": 100,
                    "room": {
                        "name": state["room"],
                        "inst": state["inst"],
                        "hubLocal": state["hubLocal"],
                        "encounterActive": state["encActive"],
                        "encounterDone": state["encDone"],
                        "exitsUnlocked": state["exitsUnlocked"],
                    },
                    "hero": {
                        "seat": 1,
                        "x": state["hx"],
                        "y": state["hy"],
                        "hp": 46,
                        "maxHp": 50,
                        "mana": 50,
                        "maxMana": 50,
                        "alive": True,
                        "navMoving": False,
                    },
                    "inputControl": {
                        "operable": not locked,
                        "locked": locked,
                        "moveAllowed": not locked,
                        "reasons": ["cutscene"] if state["cutsceneLock"] else (["talk"] if locked else []),
                    },
                    "enemies": enemies,
                    "rewards": rewards,
                    "doors": doors,
                    "interactables": doors + rewards,
                    "modals": modals,
                }
                cli._atomic_write_text(obs_file, json.dumps(doc, ensure_ascii=False))

            _write_state()
            stop_ev = threading.Event()
            seen_in: set[str] = set()
            seen_ui: set[str] = set()
            seen_talk: set[str] = set()
            seen_vote: set[str] = set()

            def _safe_read(p: Path) -> str:
                try:
                    return p.read_text(encoding="utf-8", errors="replace").strip() if p.exists() else ""
                except OSError:
                    return ""

            def _sim_loop() -> None:
                while not stop_ev.is_set():
                    line = _safe_read(ui_cmd)
                    if line and line not in seen_ui:
                        seen_ui.add(line)
                        parts = line.split()
                        cid = parts[0]
                        if len(parts) >= 4 and parts[1] == "nav" and parts[2] == "target":
                            tid = int(parts[3])
                            if tid == 420947:
                                state["hx"], state["hy"] = 1340.0, 1500.0
                            elif tid == 510001:
                                state["hx"], state["hy"] = 1485.0, 1515.0
                            elif tid == 510099:
                                state["hx"], state["hy"] = 1700.0, 1515.0
                            elif tid == 520001:
                                state["hx"] += 60.0
                            _write_state()
                        elif len(parts) >= 5 and parts[1] == "nav" and parts[2] == "point":
                            state["hx"], state["hy"] = float(parts[3]), float(parts[4])
                            _write_state()
                        elif "cutscene skip" in line:
                            state["cutsceneLock"] = False
                            _write_state()
                        elif "click boon" in line:
                            state["boonOpen"] = False
                            state["rewardPresent"] = False
                            state["exitsUnlocked"] = True
                            _write_state()
                        ui_rep.write_text(f"{cid} ok\n", encoding="utf-8")

                    line = _safe_read(talk_cmd)
                    if line and line not in seen_talk:
                        seen_talk.add(line)
                        cid = line.split()[0]
                        if state["dlgIdx"] >= 0:
                            state["dlgIdx"] += 1
                            if state["dlgIdx"] >= len(apollo_pages):
                                state["dlgIdx"] = -1
                                state["boonOpen"] = True
                            _write_state()
                        talk_rep.write_text(f"{cid} ok\n", encoding="utf-8")

                    line = _safe_read(vote_cmd)
                    if line and line not in seen_vote:
                        seen_vote.add(line)
                        cid = line.split()[0]
                        vote_rep.write_text(f"{cid} ok\n", encoding="utf-8")

                    raw = _safe_read(in_file)
                    if raw:
                        first = raw.splitlines()[0].strip() if raw else ""
                        if first and first not in seen_in:
                            seen_in.add(first)
                            if "interact" in raw:
                                if state["room"] == "Hub_PreRun":
                                    state["room"] = "F_Opening01"
                                    state["inst"] = 2
                                    state["hubLocal"] = False
                                    state["cutsceneLock"] = True
                                    state["rewardPresent"] = True
                                    state["exitsUnlocked"] = False
                                    _write_state()
                                elif state["room"] == "F_Opening01" and state["rewardPresent"]:
                                    state["dlgIdx"] = 0
                                    _write_state()
                                elif state["room"] == "F_Opening01" and state["exitsUnlocked"]:
                                    state["room"] = "F_Combat01"
                                    state["inst"] = 3
                                    state["encActive"] = True
                                    state["encDone"] = False
                                    state["exitsUnlocked"] = False
                                    state["wave"] = 1
                                    _write_state()
                                elif state["room"] == "F_Combat01" and state["encDone"]:
                                    state["rewardPresent"] = False
                                    state["exitsUnlocked"] = True
                                    state["encDone"] = False
                                    _write_state()
                            elif ("attack" in raw or "special" in raw or "cast" in raw) and state["room"] == "F_Combat01":
                                state["swings"] += 1
                                if state["swings"] == 2:
                                    state["wave"] = 2
                                    _write_state()
                                elif state["swings"] >= 4:
                                    state["wave"] = 0
                                    state["encActive"] = False
                                    state["encDone"] = True
                                    _write_state()
                    # Advance wave 2 -> wave 3 spawn automatically
                    if state["room"] == "F_Combat01" and state["wave"] == 2:
                        time.sleep(0.08)
                        state["wave"] = 3
                        _write_state()
                    time.sleep(0.01)

            sim_t = threading.Thread(target=_sim_loop, daemon=True)
            sim_t.start()
            daemon = pd.PlayerSeatDaemon(profile_dir=pdir, seat=1, sender_name="星光")
            try:
                # 1. Briefing highlights UseEscapeDoor#420947 in Hub_PreRun while hiding 421119 return bridge
                b0 = daemon.tool_briefing(fmt="text")
                self.assertIn("Doors=冥界大门#420947", b0)
                self.assertNotIn("421119", b0)

                # 2. player_enter_door departs Hub_PreRun -> F_Opening01 and skips arrival cutscene
                d_res = daemon.call_named_tool("player_enter_door", {"wait_transition_sec": 5.0})
                self.assertTrue(d_res["ok"], d_res)
                self.assertEqual(d_res["fromRoom"], "Hub_PreRun")
                self.assertEqual(d_res["toRoom"], "F_Opening01")
                self.assertIn("Rewards=1(阿波罗祝福#510001", d_res["briefing"])

                # 3. player_claim_reward drains Apollo's 2-line greeting dialogue into BoonMenu, then player_boon_choose picks #2
                r_res = daemon.call_named_tool("player_claim_reward", {"line_dwell_sec": 0.01})
                self.assertTrue(r_res["ok"], r_res)
                self.assertEqual(r_res["outcome"], "boon_menu_open")
                self.assertEqual(len(r_res["transcript"]), 2)
                self.assertIn("ApolloWeaponBoon", r_res["uiSummary"])

                b_res = daemon.call_named_tool("player_boon_choose", {"choice": "2"})
                self.assertTrue(b_res["ok"], b_res)
                self.assertTrue(b_res["menuClosed"])
                self.assertTrue(b_res["exitsUnlocked"])
                self.assertIn("Doors=厄瑞玻斯出口#510099[RoomMoneyDrop]", b_res["briefing"])

                # 4. player_enter_door transitions F_Opening01 -> F_Combat01
                d2_res = daemon.call_named_tool("player_enter_door", {"target_id": 510099, "wait_transition_sec": 5.0})
                self.assertTrue(d2_res["ok"], d2_res)
                self.assertEqual(d2_res["toRoom"], "F_Combat01")
                self.assertIn("Combat: enemies=1", d2_res["briefing"])

                # 5. player_combat fights across Wave 1 -> inter-wave spawn gap -> Wave 2 -> room_cleared!
                c_res = daemon.call_named_tool(
                    "player_combat",
                    {
                        "stance": "high_dps",
                        "primary_skill": "attack",
                        "preferred_range": 165,
                        "use_special": False,
                        "use_cast": False,
                        "max_seconds": 6.0,
                        "until": "clear",
                    },
                )
                self.assertTrue(c_res["ok"], c_res)
                self.assertEqual(c_res["status"], "cleared")
                self.assertGreaterEqual(c_res["attacksSent"], 4)
                self.assertEqual(c_res["enemiesRemaining"], 0)
            finally:
                stop_ev.set()
                sim_t.join(timeout=1.0)

    def test_native_engine_nav_vs_threat_only_evasion_and_door_scatter(self) -> None:
        """Verify native nav_point pathfinding for arena search & approach, planted firing without threat, dash aim consistency, and door scatter."""
        import dungeon_actions as da
        import navigator as nav_mod

        # 1. Door scatter separates Seat 1 and Seat 2 cleanly in front of the door within interact_dist
        nav = nav_mod.LocalNavigator()
        s1_pt = nav.select_door_scatter_point(500.0, 750.0, 500.0, 500.0, seat=1, interact_dist=200.0)
        s2_pt = nav.select_door_scatter_point(500.0, 750.0, 500.0, 500.0, seat=2, interact_dist=200.0)
        sep = math.hypot(s1_pt[0] - s2_pt[0], s1_pt[1] - s2_pt[1])
        self.assertGreaterEqual(sep, 100.0, f"Seat 1 {s1_pt} and Seat 2 {s2_pt} must scatter >= 100px apart at door")
        self.assertLessEqual(math.hypot(s1_pt[0] - 500.0, s1_pt[1] - 500.0), 170.0)
        self.assertLessEqual(math.hypot(s2_pt[0] - 500.0, s2_pt[1] - 500.0), 170.0)

        # 2. Arena patrol when 0 enemies are in viewport while encounterActive == True uses native nav_point
        empty_combat_view = {
            "room": {"name": "F_Combat01", "inst": 4, "hubLocal": False, "encounterActive": True},
            "hero": {"seat": 1, "x": 1000.0, "y": 1000.0, "hp": 30, "maxHp": 30, "hpPct": 1.0, "alive": True},
            "enemies": [],
            "hostileProjectiles": [],
            "modals": {},
        }
        ms = dual.MotorState()
        step_patrol = dual.compute_motor_step(empty_combat_view, {}, {}, ms, now=5.0, allow_engine_nav=True)
        self.assertEqual(step_patrol["type"], "nav_point")
        self.assertEqual(step_patrol["reason"], "arena_patrol_nav")

        # 3. Far enemy (> attack_enter) with 0 imminent threats uses native nav_point (zero lateral strafe wobble)
        far_enemy_view = {
            "room": {"name": "F_Combat01", "inst": 4, "hubLocal": False, "encounterActive": True},
            "hero": {"seat": 2, "x": 1000.0, "y": 1000.0, "hp": 30, "maxHp": 30, "hpPct": 1.0, "alive": True},
            "enemies": [{"key": "e1", "id": 41, "x": 1480.0, "y": 1000.0, "dx": 480.0, "dy": 0.0, "dist": 480.0, "alive": True}],
            "hostileProjectiles": [],
            "modals": {},
        }
        plan_ranged = {
            "combatTactic": {"stance": "dodge_first", "keepDistance": 280.0, "useCast": False, "useSpecial": True, "useDash": True},
            "combatPlan": {"stance": "dodge_first", "preferredRangePx": 280.0, "primarySkill": "special"},
        }
        step_approach = dual.compute_motor_step(far_enemy_view, plan_ranged, {}, dual.MotorState(), now=6.0, allow_engine_nav=True)
        self.assertEqual(step_approach["type"], "nav_point")
        self.assertEqual(step_approach["reason"], "approach_nav_dodge_first")

        # 4. In-range firing with 0 threats stands planted (moveX=0, moveY=0) aimed directly at target
        in_range_view = {
            "room": {"name": "F_Combat01", "inst": 4, "hubLocal": False, "encounterActive": True},
            "hero": {"seat": 2, "x": 1000.0, "y": 1000.0, "hp": 30, "maxHp": 30, "hpPct": 1.0, "alive": True},
            "enemies": [{"key": "e1", "id": 41, "x": 1290.0, "y": 1000.0, "dx": 290.0, "dy": 0.0, "dist": 290.0, "alive": True}],
            "hostileProjectiles": [],
            "modals": {},
        }
        step_fire = dual.compute_motor_step(in_range_view, plan_ranged, {}, dual.MotorState(), now=7.0, allow_engine_nav=True)
        self.assertEqual(step_fire["type"], "pad")
        self.assertEqual(step_fire["tokens"], ("special",))
        self.assertEqual(step_fire["moveX"], 0.0)
        self.assertEqual(step_fire["moveY"], 0.0)
        self.assertAlmostEqual(step_fire["aimDeg"], 0.0, places=1)

        # 5. Incoming projectile threat triggers evasion dash whose aimDeg matches dash movement heading (zero 180-deg flip!)
        threat_view = {
            "room": {"name": "F_Combat01", "inst": 4, "hubLocal": False, "encounterActive": True},
            "hero": {"seat": 2, "x": 1000.0, "y": 1000.0, "hp": 30, "maxHp": 30, "hpPct": 1.0, "alive": True},
            "enemies": [{"key": "e1", "id": 41, "x": 1290.0, "y": 1000.0, "dx": 290.0, "dy": 0.0, "dist": 290.0, "alive": True}],
            "hostileProjectiles": [{"key": "p1", "dx": 90.0, "dy": 0.0, "dist": 90.0}],
            "modals": {},
        }
        step_dodge = dual.compute_motor_step(threat_view, plan_ranged, {}, dual.MotorState(), now=8.0, allow_engine_nav=True)
        self.assertEqual(step_dodge["type"], "pad")
        self.assertEqual(step_dodge["tokens"], ("dash",))
        expected_dash_aim = cli.screen_angle_deg(step_dodge["moveX"], step_dodge["moveY"])
        self.assertAlmostEqual(step_dodge["aimDeg"], expected_dash_aim, places=1)

        # 6. execute_enter_door refuses remote dungeon voting when navigate_to fails to reach the door
        class _FailNavClient:
            seat = 2
            profile_dir = None

            def observe(self, capture: bool = False) -> dict[str, Any]:
                return {
                    "room": {"name": "F_Opening01", "inst": 3, "hubLocal": False},
                    "hero": {"seat": 2, "x": 500.0, "y": 900.0, "alive": True},
                    "doors": [{"id": 560571, "kind": "door", "x": 500.0, "y": 200.0, "interactable": True}],
                    "interactables": [{"id": 560571, "kind": "door", "x": 500.0, "y": 200.0, "interactable": True}],
                    "modals": {"exitVote": {"door": 560571}},
                    "inputControl": {"operable": True},
                }

            def navigate_to(self, **kwargs: Any) -> dict[str, Any]:
                return {"ok": False, "reason": "blocked"}

            def door_vote(self, *args: Any, **kwargs: Any) -> dict[str, Any]:
                raise AssertionError("Must NEVER remote-vote when navigation failed to reach door!")

        fail_res = da.execute_enter_door(_FailNavClient(), target_id=560571)
        self.assertFalse(fail_res["ok"])
        self.assertEqual(fail_res["stage"], "navigate_door")

        # 7. Curved-path native engine_nav stays active while hero physically moves around an obstacle bend
        #    (even if Euclidean radial distance plateaus for > 1.35s before dropping to goal)
        with tempfile.TemporaryDirectory() as td:
            prof = Path(td) / "curve_seat"
            prof.mkdir(parents=True, exist_ok=True)
            c_nav = cli.PlayerSeatClient(seat=1, profile_dir=prof, state_dir=Path(td) / "state")
            arc_positions = [
                (1000.0, 1000.0),
                (1000.0, 1140.0),
                (1040.0, 1270.0),
                (1180.0, 1320.0),
                (1360.0, 1280.0),
                (1560.0, 1150.0),
                (1760.0, 1030.0),
                (1920.0, 1000.0),
            ]
            step_idx = {"i": 0}
            fake_clock = {"t": 100.0}
            nav_point_calls: list[tuple[float, float]] = []

            def fake_observe(capture: bool = False) -> dict[str, Any]:
                idx = min(step_idx["i"], len(arc_positions) - 1)
                hx, hy = arc_positions[idx]
                step_idx["i"] += 1
                fake_clock["t"] += 0.45  # first 4 steps = 1.80s (> 1.35s) of tangential curving!
                return {
                    "room": {"name": "F_Opening01", "inst": 2, "hubLocal": False},
                    "hero": {"seat": 1, "x": hx, "y": hy, "alive": True, "inputAllowed": True, "navMoving": idx < len(arc_positions) - 1},
                    "doors": [{"id": 560571, "kind": "door", "x": 1980.0, "y": 1000.0, "interactDistance": 200.0, "interactable": True}],
                    "interactables": [{"id": 560571, "kind": "door", "x": 1980.0, "y": 1000.0, "interactDistance": 200.0, "interactable": True}],
                    "inputControl": {"moveAllowed": True, "operable": True},
                }

            c_nav.observe = fake_observe  # type: ignore[method-assign]
            c_nav.nav_point = lambda x, y, r=95.0, timeout=0.8: (nav_point_calls.append((x, y)) or {"ok": True})  # type: ignore[method-assign]
            c_nav.nav_stop = lambda timeout=0.6: {"ok": True}  # type: ignore[method-assign]
            c_nav.stop = lambda: {"ok": True}  # type: ignore[method-assign]
            import seat_client as sc_mod
            orig_mono = sc_mod.time.monotonic
            orig_sleep = sc_mod.time.sleep
            try:
                sc_mod.time.monotonic = lambda: fake_clock["t"]
                sc_mod.time.sleep = lambda _s: None
                curve_res = c_nav.navigate_to(x=1980.0, y=1000.0, reach=110.0, timeout=12.0)
            finally:
                sc_mod.time.monotonic = orig_mono
                sc_mod.time.sleep = orig_sleep
            self.assertTrue(curve_res["ok"])
            self.assertEqual(curve_res["mode"], "engine_nav")
            self.assertEqual(len(nav_point_calls), 1)

        # 8. Long-room (2500px) terrain grid with central chasm chains <= 640px corridor subgoals
        #    through native engine_nav without falling back or sending a single 2500px raw chord into the chasm
        with tempfile.TemporaryDirectory() as td:
            prof = Path(td) / "long_corridor_seat"
            prof.mkdir(parents=True, exist_ok=True)
            rows: list[str] = []
            # 42 cols x 18 rows @ 75px (3150px x 1350px), origin (5000, 8000) -> minGx=66, minGy=106
            for ry in range(18):
                line_chars: list[str] = []
                for rx in range(42):
                    if ry in (0, 17) or rx in (0, 41):
                        line_chars.append("#")
                    elif 12 <= rx <= 26 and 6 <= ry <= 16:
                        # Central chasm blocking direct straight chord y ~ 8550..9200; open northern corridor ry=2..5
                        line_chars.append("#")
                    else:
                        line_chars.append(".")
                rows.append("".join(line_chars))
            grid_file = prof / "f_opening_mock_grid.json"
            grid_file.write_text(
                json.dumps(
                    {
                        "room": "F_Opening01",
                        "cellSize": 75.0,
                        "minGx": 66,
                        "minGy": 106,
                        "grid": "\n".join(rows),
                    }
                ),
                encoding="utf-8",
            )
            c_long = cli.PlayerSeatClient(seat=2, profile_dir=prof, state_dir=Path(td) / "state_long")
            hero_pos = {"x": 5250.0, "y": 8750.0}
            goal_x, goal_y = 7800.0, 8750.0
            active_goal: dict[str, float | None] = {"x": None, "y": None}
            issued_subgoals: list[tuple[float, float, float]] = []
            clock_long = {"t": 200.0}

            def fake_long_observe(capture: bool = False) -> dict[str, Any]:
                clock_long["t"] += 0.12
                gx_cur, gy_cur = active_goal["x"], active_goal["y"]
                moving = False
                if gx_cur is not None and gy_cur is not None:
                    dx_s = gx_cur - hero_pos["x"]
                    dy_s = gy_cur - hero_pos["y"]
                    d_s = math.hypot(dx_s, dy_s)
                    if d_s > 8.0:
                        step_px = min(d_s, 540.0 * 0.12)
                        hero_pos["x"] += (dx_s / d_s) * step_px
                        hero_pos["y"] += (dy_s / d_s) * step_px
                        moving = True
                return {
                    "room": {"name": "F_Opening01", "inst": 3, "hubLocal": False, "navGridPath": str(grid_file)},
                    "hero": {
                        "seat": 2,
                        "x": round(hero_pos["x"], 1),
                        "y": round(hero_pos["y"], 1),
                        "alive": True,
                        "inputAllowed": True,
                        "navMoving": moving,
                    },
                    "doors": [
                        {
                            "id": 560571,
                            "kind": "door",
                            "x": goal_x,
                            "y": goal_y,
                            "interactDistance": 200.0,
                            "interactable": True,
                        }
                    ],
                    "interactables": [
                        {
                            "id": 560571,
                            "kind": "door",
                            "x": goal_x,
                            "y": goal_y,
                            "interactDistance": 200.0,
                            "interactable": True,
                        }
                    ],
                    "inputControl": {"moveAllowed": True, "operable": True},
                }

            def fake_long_nav_point(x: float, y: float, r: float = 95.0, timeout: float = 0.8) -> dict[str, Any]:
                issued_subgoals.append((x, y, r))
                active_goal["x"] = x
                active_goal["y"] = y
                return {"ok": True}

            c_long.observe = fake_long_observe  # type: ignore[method-assign]
            c_long.nav_point = fake_long_nav_point  # type: ignore[method-assign]
            c_long.nav_stop = lambda timeout=0.6: {"ok": True}  # type: ignore[method-assign]
            c_long.stop = lambda: {"ok": True}  # type: ignore[method-assign]
            import seat_client as sc_mod2
            orig_m2 = sc_mod2.time.monotonic
            orig_s2 = sc_mod2.time.sleep
            try:
                sc_mod2.time.monotonic = lambda: clock_long["t"]
                sc_mod2.time.sleep = lambda _s: None
                long_res = c_long.navigate_to(x=goal_x, y=goal_y, reach=95.0, timeout=18.0)
            finally:
                sc_mod2.time.monotonic = orig_m2
                sc_mod2.time.sleep = orig_s2

            self.assertTrue(long_res["ok"])
            self.assertEqual(long_res["mode"], "engine_nav")
            self.assertGreaterEqual(len(issued_subgoals), 4)
            self.assertEqual((issued_subgoals[-1][0], issued_subgoals[-1][1]), (goal_x, goal_y))
            # Verify initial subgoals routed around the northern corridor (y < 8450) instead of straight into the chasm
            self.assertTrue(any(sy < 8450.0 for _, sy, _ in issued_subgoals[:-1]))

    def test_cross_room_navigate_abort_rising_edge_cadence_and_wall_clear_kiting(self) -> None:
        """Regression guard for cross-room navigate_to abort, 20Hz rising-edge attack cadence, wall-clear arena kiting, and anti-180-spin."""
        import dungeon_actions as da_mod
        import seat_client as sc_mod3

        with tempfile.TemporaryDirectory() as tmp:
            pdir = Path(tmp)
            client = cli.PlayerSeatClient(2, profile_dir=pdir)
            obs_seq = [
                {
                    "room": {"name": "Hub_PreRun", "inst": 1, "hubLocal": True},
                    "hero": {"seat": 2, "x": 4500.0, "y": 6700.0, "navMoving": True, "inputAllowed": True},
                    "doors": [{"id": 420947, "kind": "door", "x": 4723.0, "y": 6959.0, "interactDistance": 220.0, "interactable": True}],
                    "inputControl": {"moveAllowed": True, "operable": True},
                },
                # Teammate triggered Hub_PreRun -> F_Opening01 while moveAllowed is False during room intro!
                {
                    "room": {"name": "F_Opening01", "inst": 2, "hubLocal": False},
                    "hero": {"seat": 2, "x": 5181.0, "y": 8187.0, "navMoving": False, "inputAllowed": False, "blocked": "seatNav"},
                    "doors": [],
                    "modals": {"roomIntroActive": False},
                    "inputControl": {"moveAllowed": False, "operable": False},
                },
                {
                    "room": {"name": "F_Opening01", "inst": 2, "hubLocal": False},
                    "hero": {"seat": 2, "x": 5315.0, "y": 8350.0, "navMoving": False, "inputAllowed": True},
                    "doors": [],
                    "modals": {"roomIntroActive": False},
                    "inputControl": {"moveAllowed": True, "operable": True},
                },
            ]
            call_idx = {"i": 0}
            nav_stops: list[int] = []

            def fake_obs(capture: bool = False) -> dict[str, Any]:
                i = min(call_idx["i"], len(obs_seq) - 1)
                call_idx["i"] += 1
                return obs_seq[i]

            client.observe = fake_obs  # type: ignore[method-assign]
            client.nav_point = lambda x, y, r=62.0, timeout=0.8: {"ok": True}  # type: ignore[method-assign]
            client.nav_stop = lambda timeout=0.6: (nav_stops.append(1) or {"ok": True})  # type: ignore[method-assign]
            client.stop = lambda: {"ok": True}  # type: ignore[method-assign]

            orig_s3 = sc_mod3.time.sleep
            try:
                sc_mod3.time.sleep = lambda _s: None
                res_nav = client.navigate_to(x=4723.0, y=6959.0, reach=62.0, timeout=20.0)
            finally:
                sc_mod3.time.sleep = orig_s3
            self.assertFalse(res_nav["ok"])
            self.assertEqual(res_nav["reason"], "room_changed")
            self.assertEqual(res_nav["fromRoom"], "Hub_PreRun")
            self.assertEqual(res_nav["toRoom"], "F_Opening01")
            self.assertGreaterEqual(len(nav_stops), 1)

            # Also verify execute_enter_door immediately completes transition without chasing old scatter_goal
            call_idx["i"] = 0
            orig_da_sleep = da_mod.time.sleep
            try:
                da_mod.time.sleep = lambda _s: None
                sc_mod3.time.sleep = lambda _s: None
                door_out = da_mod.execute_enter_door(client, target_id=420947, timeout=20.0, wait_transition_sec=3.0)
            finally:
                da_mod.time.sleep = orig_da_sleep
                sc_mod3.time.sleep = orig_s3
            self.assertTrue(door_out["ok"])
            self.assertTrue(door_out["transitioned"])
            self.assertEqual(door_out["toRoom"], "F_Opening01")

            # (B) 20Hz motor_control step emits discrete attack/special tokens strictly once per shot (never 4 consecutive 50ms ticks)
            ms_spec = dual.MotorState()
            plan_spec = {
                "combatTactic": {"stance": "dodge_first", "keepDistance": 290.0, "useCast": False, "useSpecial": True, "useDash": False},
                "combatPlan": {"stance": "dodge_first", "preferredRangePx": 290.0, "primarySkill": "special"},
            }
            view_spec = {
                "room": {"name": "F_Combat01", "inst": 3, "hubLocal": False, "encounterActive": True},
                "hero": {"seat": 2, "x": 6500.0, "y": 9000.0, "hp": 30, "maxHp": 30, "hpPct": 1.0, "alive": True},
                "enemies": [{"key": "e1", "id": 10, "x": 6840.0, "y": 9000.0, "dx": 340.0, "dy": 0.0, "dist": 340.0, "hp": 80, "maxHp": 80}],
                "hostileProjectiles": [],
                "modals": {},
            }
            spec_fire_times: list[float] = []
            for tick in range(40):  # 2.0s at 20Hz
                t_now = 100.0 + tick * 0.05
                st = dual.compute_motor_step(view_spec, plan_spec, {}, ms_spec, now=t_now)
                if "special" in tuple(st.get("tokens") or ()):
                    spec_fire_times.append(t_now)
            self.assertEqual(len(spec_fire_times), 3)
            self.assertGreaterEqual(spec_fire_times[1] - spec_fire_times[0], 0.80)
            self.assertGreaterEqual(spec_fire_times[2] - spec_fire_times[1], 0.80)

            # (C) Arena wall-clear kiting, static-grid radar door approach, inter-wave hold & anti-180-spin
            ascii_rows = ["#" * 14] + ["#" + ("." * 12) + "#" for _ in range(12)] + ["#" * 14]
            grid_doc = {
                "schema": 1,
                "room": "F_Combat01",
                "cellSize": 80,
                "minGx": 79,
                "minGy": 107,
                "cols": 14,
                "rows": 14,
                "walkable": 144,
                "blocked": 52,
                "grid": "\n".join(ascii_rows),
            }
            grid_file = pdir / "arena_grid.json"
            grid_file.write_text(json.dumps(grid_doc), encoding="utf-8")
            ms_wall = dual.MotorState()
            # Hero near NE corner (cell 91, 108 -> ~(7320, 8680)), enemy to SW -> naive retreat pushes NE into blocked border!
            wall_view = {
                "room": {"name": "F_Combat01", "inst": 3, "hubLocal": False, "encounterActive": True, "navGridPath": str(grid_file)},
                "hero": {"seat": 1, "x": 7320.0, "y": 8680.0, "hp": 30, "maxHp": 30, "hpPct": 1.0, "alive": True},
                "nearbyClearance": {"blocked": ["N", "NE", "E"], "open": ["S", "SW", "W"], "freeDistPx": {"N": 0, "NE": 0, "E": 0, "S": 340, "SW": 340, "W": 340}},
                "enemies": [{"key": "e1", "id": 11, "x": 7220.0, "y": 8760.0, "dx": -100.0, "dy": 80.0, "dist": 128.1, "hp": 80, "maxHp": 80}],
                "hostileProjectiles": [],
                "modals": {},
            }
            st_kite = dual.compute_motor_step(wall_view, plan_spec, {}, ms_wall, now=200.0, nav_cache_dir=pdir)
            self.assertTrue(ms_wall.avoider.static_loaded)
            next_cell = ms_wall.avoider._to_cell(7320.0 + st_kite["moveX"] * 120.0, 8680.0 + st_kite["moveY"] * 120.0)
            self.assertNotIn(next_cell, ms_wall.avoider.static_blocked, "Arena kite vector must never push into static_blocked map edge")
            if st_kite.get("reason", "").startswith("reposition_no_wall_dash"):
                enemy_aim = dual.screen_angle_deg(-100.0, 80.0)
                self.assertAlmostEqual(st_kite["aimDeg"], enemy_aim, places=1)

            # Door scatter against static wall separates Seat 1 and Seat 2 onto distinct walkable cells,
            # and 100px radar wall behind door never throws A* backwards away from door.
            d_s1 = ms_wall.avoider.select_door_scatter_point(6600.0, 9100.0, 7380.0, 8620.0, seat=1, interact_dist=200.0)
            d_s2 = ms_wall.avoider.select_door_scatter_point(6650.0, 9150.0, 7380.0, 8620.0, seat=2, interact_dist=200.0)
            self.assertGreaterEqual(math.hypot(d_s1[0] - d_s2[0], d_s1[1] - d_s2[1]), 75.0)
            ms_wall.avoider.ingest_radar(
                7200.0, 8760.0,
                {"blocked": ["N", "NE", "E"], "open": ["S", "SW", "W"], "freeDistPx": {"N": 100, "NE": 100, "E": 100, "SW": 340}},
                now=201.0,
            )
            dx_d, dy_d, esc_d, _ = ms_wall.avoider.steer(7200.0, 8760.0, d_s2[0] - 7200.0, d_s2[1] - 8760.0, 201.1, target_x=d_s2[0], target_y=d_s2[1])
            self.assertFalse(esc_d)
            self.assertGreater(dx_d * (d_s2[0] - 7200.0) + dy_d * (d_s2[1] - 8760.0), 0.0)

            # Inter-wave staging holds cur_pt after arrival instead of U-turning 180 deg across the arena
            pt_a = ms_wall.avoider.select_arena_patrol_point(6600.0, 9000.0, waypoint_index=0, now=210.0)
            pt_b = ms_wall.avoider.select_arena_patrol_point(pt_a[0] + 15.0, pt_a[1] - 10.0, waypoint_index=0, now=212.0)
            self.assertEqual(pt_a, pt_b)

            # Step across taboo spot center for 16 ticks: zero >120-deg back-and-forth heading spin
            nav_spin = dual.LocalNavigator()
            nav_spin.sync_room("F_Opening01")
            nav_spin.load_static_grid(str(grid_file), "F_Opening01", cache_dir=pdir)
            nav_spin._add_taboo_spot(6800.0, 9000.0, 10.0)
            px_s, py_s = 6820.0, 9010.0
            headings: list[float] = []
            for k in range(16):
                t_s = 10.1 + k * 0.10
                vx_s, vy_s, _, _ = nav_spin.steer(px_s, py_s, -1.0, -0.3, t_s, target_x=6500.0, target_y=8900.0)
                headings.append(math.degrees(math.atan2(vy_s, vx_s)))
                px_s += vx_s * 28.0
                py_s += vy_s * 28.0
            reversals_120 = sum(
                1 for k in range(1, len(headings))
                if abs(((headings[k] - headings[k - 1] + 180.0) % 360.0) - 180.0) > 120.0
            )
            self.assertEqual(reversals_120, 0, f"Taboo steering must have 0 >120-deg 100ms reversals (headings={headings})")

    def test_f_opening_dogleg_los_subgoals_and_pure_engine_stall_reroute(self) -> None:
        """F_Opening01 dog-leg peninsula: LOS-clear subgoals, pure C++ engine_nav stall reroute (0 stick fallback), and wall-door snap."""
        import seat_client as sc_mod

        with tempfile.TemporaryDirectory() as td:
            prof = Path(td) / "seat2_open01"
            prof.mkdir(parents=True, exist_ok=True)
            grid_lines = [
                "  ###                                    ",
                " #...#                 ##   ###          ",
                "#....##            ####..###...####      ",
                " ##....##       ###................#     ",
                "  #......####  #....................#    ",
                " #...........##......................#   ",
                "  #...................................## ",
                "   ###..................................#",
                "      ###...............................#",
                "        #..............................# ",
                "         #...........................##  ",
                "         #..........................#    ",
                "          ###.....................##     ",
                "             ##....#............##       ",
                "               #### ##..........#        ",
                "                      #........#         ",
                "                       #.....##          ",
                "                        #####            ",
            ]
            grid_file = prof / "nav-grid-F_Opening01.json"
            grid_file.write_text(
                json.dumps(
                    {
                        "room": "F_Opening01",
                        "cellSize": 80.0,
                        "minGx": 64,
                        "minGy": 103,
                        "grid": "\n".join(grid_lines),
                    }
                ),
                encoding="utf-8",
            )
            ln = dual.LocalNavigator()
            ln.sync_room("F_Opening01")
            self.assertTrue(ln.load_static_grid(str(grid_file), "F_Opening01", cache_dir=prof))
            hx, hy = 5574.0, 8513.0
            gx, gy = 7720.0, 8520.0
            for _ in range(10):
                sub_x, sub_y, is_fin = ln.select_engine_nav_subgoal(hx, hy, gx, gy, 100.0)
                self.assertTrue(
                    ln._line_clear(hx, hy, sub_x, sub_y, []),
                    f"Chord ({hx},{hy})->({sub_x},{sub_y}) must never cut across F_Opening01 brazier/tree wall",
                )
                hx, hy = sub_x, sub_y
                if is_fin:
                    break
            self.assertLessEqual(math.hypot(hx - gx, hy - gy), 65.0)

            # Simulate an unmapped runtime prop blocking cell (79, 110) at (6360, 8840) AND a door origin buried in wall (7920, 8420):
            # navigate_to must mark the blocked cell, reroute cleanly via C++ nav_point, NEVER call send_intent stick fallback,
            # and succeed once arriving at the snapped walkable floor cell in front of the door!
            c_seat = cli.PlayerSeatClient(seat=2, profile_dir=prof, state_dir=Path(td) / "state_open01")
            hero_pos = {"x": 5574.0, "y": 8513.0}
            active_goal: dict[str, float | None] = {"x": None, "y": None}
            fake_clock = {"t": 300.0}
            stick_intents: list[tuple[float, float]] = []
            nav_calls: list[tuple[float, float, float]] = []

            def fake_obs(capture: bool = False) -> dict[str, Any]:
                fake_clock["t"] += 0.12
                gx_c, gy_c = active_goal["x"], active_goal["y"]
                moving = False
                if gx_c is not None and gy_c is not None:
                    dx_s = gx_c - hero_pos["x"]
                    dy_s = gy_c - hero_pos["y"]
                    d_s = math.hypot(dx_s, dy_s)
                    if d_s > 8.0:
                        step_px = min(d_s, 540.0 * 0.12)
                        nx_p = hero_pos["x"] + (dx_s / d_s) * step_px
                        ny_p = hero_pos["y"] + (dy_s / d_s) * step_px
                        # Unmapped prop barrier at (6280, 8840) blocking direct pass through cell (79, 110)
                        if math.hypot(nx_p - 6340.0, ny_p - 8840.0) >= 55.0:
                            hero_pos["x"], hero_pos["y"] = nx_p, ny_p
                            moving = True
                return {
                    "room": {"name": "F_Opening01", "inst": 2, "hubLocal": False, "navGridPath": str(grid_file)},
                    "hero": {
                        "seat": 2,
                        "x": round(hero_pos["x"], 1),
                        "y": round(hero_pos["y"], 1),
                        "alive": True,
                        "inputAllowed": True,
                        "navMoving": moving,
                    },
                    "doors": [{"id": 560571, "kind": "door", "x": 7920.0, "y": 8420.0, "interactDistance": 200.0, "interactable": True}],
                    "interactables": [{"id": 560571, "kind": "door", "x": 7920.0, "y": 8420.0, "interactDistance": 200.0, "interactable": True}],
                    "inputControl": {"moveAllowed": True, "operable": True},
                }

            c_seat.observe = fake_obs  # type: ignore[method-assign]
            c_seat.nav_point = lambda x, y, r=75.0, timeout=0.8: (  # type: ignore[method-assign]
                nav_calls.append((x, y, r)) or active_goal.update({"x": x, "y": y}) or {"ok": True}
            )
            c_seat.nav_stop = lambda timeout=0.6: {"ok": True}  # type: ignore[method-assign]
            c_seat.stop = lambda: {"ok": True}  # type: ignore[method-assign]
            c_seat.send_intent = lambda mx, my, **kw: (stick_intents.append((mx, my)) or {"ok": True})  # type: ignore[method-assign]

            orig_m, orig_s = sc_mod.time.monotonic, sc_mod.time.sleep
            try:
                sc_mod.time.monotonic = lambda: fake_clock["t"]
                sc_mod.time.sleep = lambda _s: None
                res_door = c_seat.navigate_to(target_id=560571, kind="door", reach=130.0, timeout=20.0, step_sec=0.06)
            finally:
                sc_mod.time.monotonic, sc_mod.time.sleep = orig_m, orig_s

            self.assertTrue(res_door["ok"], f"res_door={res_door} nav_calls={nav_calls}")
            self.assertEqual(res_door["mode"], "engine_nav")
            self.assertEqual(stick_intents, [], "Live navigate_to must NEVER fall back to own-input.txt stick twitching")

    def test_homotopy_monotonic_visibility_horizon_and_straightaway_collapse(self) -> None:
        """Verify parameter-free monotonic fan homotopy: 2800px open corridor collapses to 1 leg, and obstacle gaps never violate homotopy."""
        with tempfile.TemporaryDirectory() as td:
            prof = Path(td)
            # 1) 80 cols x 12 rows @ 40px (3200px x 480px) straight open hallway -> 1 single leg straight to goal!
            open_rows = []
            for ry in range(12):
                open_rows.append("#" * 80 if ry in (0, 11) else ("#" + "." * 78 + "#"))
            open_file = prof / "open_hall.json"
            open_file.write_text(
                json.dumps({"room": "OpenHall", "cellSize": 40.0, "minGx": 0, "minGy": 0, "grid": "\n".join(open_rows)}),
                encoding="utf-8",
            )
            ln_open = dual.LocalNavigator()
            ln_open.sync_room("OpenHall")
            self.assertTrue(ln_open.load_static_grid(str(open_file), "OpenHall"))
            sx, sy, is_fin = ln_open.select_engine_nav_subgoal(120.0, 240.0, 2960.0, 240.0, 10.0)
            self.assertTrue(is_fin, "2840px obstacle-free corridor must collapse to a single final leg without arbitrary pixel chopping")
            self.assertEqual((sx, sy), (2960.0, 240.0))

            # 2) Two trees with a south cul-de-sac pocket: A* routes north (ry=2..4), while a naive long ray from
            #    (rx=6, ry=9) could glimpse (rx=20, ry=4) through the gap south of Tree 1 (rx=10..13, ry=5..7)
            #    right in front of Tree 2's wall (rx=16..18, ry=5..13). Monotonic fan homotopy must stay on the
            #    north side of Tree 1 and never shoot south of Tree 1 (y > 280) at x >= 440.
            hom_rows = []
            for ry in range(15):
                chars = []
                for rx in range(30):
                    if ry in (0, 14) or rx in (0, 29):
                        chars.append("#")
                    elif 10 <= rx <= 13 and 5 <= ry <= 7:
                        chars.append("#")  # Tree 1
                    elif 17 <= rx <= 19 and 5 <= ry <= 13:
                        chars.append("#")  # Tree 2 sealing southern cul-de-sac
                    else:
                        chars.append(".")
                hom_rows.append("".join(chars))
            hom_file = prof / "homotopy_trees.json"
            hom_file.write_text(
                json.dumps({"room": "HomTrees", "cellSize": 40.0, "minGx": 0, "minGy": 0, "grid": "\n".join(hom_rows)}),
                encoding="utf-8",
            )
            ln_hom = dual.LocalNavigator()
            ln_hom.sync_room("HomTrees")
            self.assertTrue(ln_hom.load_static_grid(str(hom_file), "HomTrees"))
            wx, wy, fin_h = ln_hom.select_engine_nav_subgoal(260.0, 380.0, 960.0, 240.0, 10.0)
            self.assertFalse(fin_h)
            self.assertTrue(ln_hom._line_clear(260.0, 380.0, wx, wy, []))
            # Must pivot to the north-west corner of Tree 1 (x < 440 or y < 200), NEVER jumping through south gap (x > 460)!
            self.assertLessEqual(wx, 440.0, f"Monotonic fan must stop at Tree 1's NW tangent ({wx},{wy}), never jumping across Tree 1")

            # 3) 0-enemy wave-spawn gap: holds poised right after kill (`combat_wave_settle`), uses continueToGoal=False
            #    on final staging point, and stops cleanly (`arena_patrol_staged`) upon arrival (0 ping-pong oscillation!).
            ms_gap = dual.MotorState()
            ms_gap.avoider.sync_room("OpenHall:9")
            ms_gap.avoider.load_static_grid(str(open_file), "OpenHall")
            live_enemy_view = {
                "room": {"name": "OpenHall", "inst": 9, "hubLocal": False, "encounterActive": True},
                "hero": {"seat": 2, "x": 400.0, "y": 240.0, "hp": 30, "maxHp": 30, "hpPct": 1.0, "alive": True},
                "enemies": [{"key": "e1", "id": 91, "x": 520.0, "y": 240.0, "dx": 120.0, "dy": 0.0, "dist": 120.0, "alive": True}],
                "hostileProjectiles": [],
                "modals": {},
            }
            dual.compute_motor_step(live_enemy_view, {}, {}, ms_gap, now=50.0, allow_engine_nav=True)
            gap_view = {
                "room": {"name": "OpenHall", "inst": 9, "hubLocal": False, "encounterActive": True},
                "hero": {"seat": 2, "x": 400.0, "y": 240.0, "hp": 30, "maxHp": 30, "hpPct": 1.0, "alive": True},
                "enemies": [],
                "hostileProjectiles": [],
                "modals": {},
            }
            step_settle = dual.compute_motor_step(gap_view, {}, {}, ms_gap, now=50.4, allow_engine_nav=True)
            self.assertEqual(step_settle["type"], "stop")
            self.assertEqual(step_settle["reason"], "combat_wave_settle")

            step_walk = dual.compute_motor_step(gap_view, {}, {}, ms_gap, now=52.0, allow_engine_nav=True)
            self.assertEqual(step_walk["type"], "nav_point")
            self.assertEqual(step_walk["reason"], "arena_patrol_nav")
            self.assertFalse(step_walk["continueToGoal"], "Final arena staging waypoint must never force continueToGoal=True overshoot")

            gap_view_arrived = {
                "room": {"name": "OpenHall", "inst": 9, "hubLocal": False, "encounterActive": True},
                "hero": {
                    "seat": 2,
                    "x": float(step_walk["x"]) + 20.0,
                    "y": float(step_walk["y"]) - 15.0,
                    "hp": 30,
                    "maxHp": 30,
                    "hpPct": 1.0,
                    "alive": True,
                },
                "enemies": [],
                "hostileProjectiles": [],
                "modals": {},
            }
            for k in range(20):
                st_k = dual.compute_motor_step(gap_view_arrived, {}, {}, ms_gap, now=52.2 + k * 0.1, allow_engine_nav=True)
                self.assertEqual(st_k["type"], "stop")
                self.assertEqual(st_k["reason"], "arena_patrol_staged")

    def test_melee_rock_obstruction_routes_navmesh_and_never_yoyo_kites(self) -> None:
        """Healthy melee vanguard routes around intervening StopsUnits rocks at any distance >64px and never yo-yo kites away from melee contact."""
        with tempfile.TemporaryDirectory() as td:
            grid_rows = []
            for gy in range(20):
                row = []
                for gx in range(24):
                    if gx in (0, 23) or gy in (0, 19):
                        row.append("#")
                    elif 10 <= gx <= 12 and 8 <= gy <= 12:
                        row.append("#")  # Central rock pillar (x=400..520, y=320..520)
                    else:
                        row.append(".")
                grid_rows.append("".join(row))
            rock_grid = Path(td) / "nav-grid-RockArena.json"
            rock_grid.write_text(
                json.dumps(
                    {
                        "schema": 10,
                        "room": "RockArena",
                        "cellSize": 40,
                        "minGx": 0,
                        "minGy": 0,
                        "cols": 24,
                        "rows": 20,
                        "walkable": 380,
                        "blocked": 60,
                        "grid": "\n".join(grid_rows),
                    }
                ),
                encoding="utf-8",
            )
            melee_plan = {
                "combatTactic": {"stance": "high_dps", "keepDistance": 170.0, "useCast": False, "useSpecial": False, "useDash": True},
                "combatPlan": {"stance": "high_dps", "preferredRangePx": 170.0, "primarySkill": "attack"},
            }
            ms = dual.MotorState(strafe_sign=1)
            # Low rock blocks walking (targetWalkLos=False / static grid blocked) even when projectile LOS is True and dist=120px (<130px)
            blocked_raw = {
                "schema": 1,
                "connection": "joined",
                "seat": 1,
                "room": {"name": "RockArena", "inst": 4, "hubLocal": False, "encounterActive": True, "navGridPath": str(rock_grid)},
                "hero": {
                    "seat": 1,
                    "x": 385.0,
                    "y": 420.0,
                    "localX": 385.0,
                    "localY": 420.0,
                    "localFacing": 0.0,
                    "navMoving": True,
                    "hp": 24,
                    "maxHp": 30,
                    "alive": True,
                },
                "nearbyClearance": {
                    "blocked": ["E"],
                    "open": ["N", "S", "W"],
                    "freeDistPx": {"E": 0, "N": 220, "S": 220, "W": 220},
                    "targetProjectileLos": True,
                    "targetWalkLos": False,
                    "navGridPath": str(rock_grid),
                },
                "enemies": [{"key": "e_rock", "id": 44, "type": "Brawler", "x": 505.0, "y": 420.0, "hp": 120, "maxHp": 120, "alive": True}],
                "modals": {},
            }
            bview = cli.build_player_view(blocked_raw)
            self.assertIs(bview["hero"].get("navMoving"), True)
            self.assertEqual(bview["hero"].get("localX"), 385.0)
            step_rock = dual.compute_motor_step(bview, melee_plan, {}, ms, now=10.0, allow_engine_nav=True)
            self.assertEqual(step_rock["type"], "nav_point")
            self.assertEqual(step_rock["reason"], "clear_los_nav_high_dps")

            # Once around the rock at unobstructed melee contact dist=105px, melee vanguard strikes instead of kiting/dashing away
            open_raw = dict(blocked_raw)
            open_raw["hero"] = dict(blocked_raw["hero"], x=540.0, y=300.0, localX=540.0, localY=300.0)
            open_raw["enemies"] = [{"key": "e_rock", "id": 44, "type": "Brawler", "x": 645.0, "y": 300.0, "hp": 120, "maxHp": 120, "alive": True}]
            open_raw["nearbyClearance"] = {
                "blocked": [],
                "open": ["E", "N", "S", "W"],
                "freeDistPx": {"E": 220, "N": 220, "S": 220, "W": 220},
                "targetProjectileLos": True,
                "targetWalkLos": True,
                "navGridPath": str(rock_grid),
            }
            oview = cli.build_player_view(open_raw)
            step_melee = dual.compute_motor_step(oview, melee_plan, {}, ms, now=12.0, allow_engine_nav=True)
            self.assertEqual(step_melee["type"], "pad")
            self.assertEqual(step_melee["reason"], "attack_high_dps")
            self.assertEqual(step_melee["tokens"], ("attack",))

            # Near top wall (y=240, where N flank hits y<=200 boundary), incoming projectile flips melee flank to open S side
            wall_flank_raw = dict(open_raw)
            wall_flank_raw["hero"] = dict(open_raw["hero"], x=540.0, y=240.0, localX=540.0, localY=240.0, hp=18)
            wall_flank_raw["enemies"] = [{"key": "e_rock", "id": 44, "type": "Brawler", "x": 645.0, "y": 240.0, "hp": 120, "maxHp": 120, "alive": True}]
            wall_flank_raw["projectiles"] = [{"id": 901, "name": "EnemyBolt", "x": 600.0, "y": 240.0, "hostile": True}]
            ms_wall = dual.MotorState(strafe_sign=-1)  # -1 initially points N into top wall (y=240 - 185 = 55 < 200)
            wf_view = cli.build_player_view(wall_flank_raw)
            step_wf = dual.compute_motor_step(wf_view, melee_plan, {}, ms_wall, now=14.0, allow_engine_nav=True)
            self.assertEqual(step_wf["type"], "pad")
            self.assertGreater(step_wf["moveY"], 0.2, "melee projectile dodge near top wall must flip to open south flank")
            self.assertGreaterEqual(step_wf["moveX"], 0.0, "healthy melee projectile dodge stays in forward hemisphere (dot >= 0)")

            # When continuous hero pose slides along the top rock border (460, 322) heading east to (645, 300),
            # select_engine_nav_subgoal projects onto the forward A* node ahead of (460, 322) rather than behind
            sub_x, sub_y, _ = ms.avoider.select_engine_nav_subgoal(460.0, 322.0, 645.0, 300.0, now=15.0)
            self.assertGreater(sub_x, 460.0, "subgoal must advance east past x=460, never snap backward west")

    def test_hub_point_to_point_nav_uses_nav_point_and_runner_dedup(self) -> None:
        """Hub goto_target, follow_ally, hub_goto_escape/prerun, and approach_reward/shop emit nav_point when allow_engine_nav=True, while combat stays on pad; DualBrainRunner enables & deduplicates nav_point."""
        # 1. Hub goto_target -> nav_point (not pad)
        hub_view = cli.build_player_view({
            "schema": 1,
            "connection": "joined",
            "seat": 2,
            "room": {"name": "Hub_PreRun", "localHub": "Hub_PreRun", "hubLocal": True},
            "hero": {"seat": 2, "x": 1200.0, "y": 1400.0, "hp": 50, "maxHp": 50, "alive": True, "inputAllowed": True},
            "allies": [{"seat": 1, "key": "peer:1", "hubMap": "Hub_PreRun", "sameMap": True, "x": 1850.0, "y": 1450.0, "alive": True}],
            "doors": [
                {
                    "key": "hubdoor:420947", "id": 420947, "type": "UnderworldDoor",
                    "func": "UseEscapeDoor", "startingBiome": "F", "state": "unlocked",
                    "x": 2400.0, "y": 1400.0, "useX": 2350.0, "useY": 1400.0,
                    "interactDistance": 250.0, "interactable": True,
                }
            ],
            "npcs": [
                {
                    "key": "npc:420928", "id": 420928, "kind": "npc", "type": "NPC_Skelly_01",
                    "displayName": "瑟勒米乌斯", "x": 1950.0, "y": 1500.0, "interactable": True,
                }
            ],
            "modals": {},
        })
        ms = dual.MotorState()
        step_goto = dual.compute_motor_step(
            hub_view,
            {"hubIntent": {"mode": "goto_target", "targetId": 420928, "room": "Hub_PreRun"}},
            {},
            ms,
            now=10.0,
            allow_engine_nav=True,
        )
        self.assertEqual(step_goto["type"], "nav_point")
        self.assertEqual(step_goto["reason"], "hub_intent_goto_target_nav")
        self.assertAlmostEqual(step_goto["x"], 1950.0, places=1)
        self.assertAlmostEqual(step_goto["y"], 1500.0, places=1)

        # 2. Hub follow_ally -> nav_point (not pad)
        step_follow = dual.compute_motor_step(
            hub_view,
            {"hubIntent": {"mode": "follow_ally", "targetSeat": 1}},
            {},
            dual.MotorState(),
            now=10.0,
            allow_engine_nav=True,
        )
        self.assertEqual(step_follow["type"], "nav_point")
        self.assertEqual(step_follow["reason"], "hub_intent_follow_ally_nav")
        self.assertAlmostEqual(step_follow["x"], 1850.0, places=1)

        # 3. Hub auto-nav (hub_goto_escape) -> nav_point (not pad)
        step_esc = dual.compute_motor_step(
            hub_view,
            {},
            {},
            dual.MotorState(),
            now=10.0,
            navigate_hub=True,
            allow_engine_nav=True,
        )
        self.assertEqual(step_esc["type"], "nav_point")
        self.assertEqual(step_esc["reason"], "hub_run_to_escape_nav")
        self.assertAlmostEqual(step_esc["x"], 2350.0, places=1)

        # 3b. Hub follow_ally across maps (hub_intent_follow_door_nav) and hub explore -> nav_point
        cross_map_view = cli.build_player_view({
            "schema": 1,
            "connection": "joined",
            "seat": 2,
            "room": {"name": "Hub_Main", "localHub": "Hub_Main", "hubLocal": True},
            "hero": {"seat": 2, "x": 1000.0, "y": 1000.0, "hp": 50, "maxHp": 50, "alive": True, "inputAllowed": True},
            "allies": [{"seat": 1, "key": "peer:1", "hubMap": "Hub_PreRun", "sameMap": False, "alive": True}],
            "doors": [
                {
                    "key": "hubdoor:391697", "id": 391697, "type": "PreRunExit",
                    "func": "DeathAreaSwitchRoom", "targetMap": "Hub_PreRun", "state": "unlocked",
                    "x": 2200.0, "y": 1400.0, "useX": 2150.0, "useY": 1400.0,
                    "interactDistance": 250.0, "interactable": True,
                }
            ],
            "modals": {},
        })
        step_fdoor = dual.compute_motor_step(
            cross_map_view,
            {"hubIntent": {"mode": "follow_ally", "targetSeat": 1}},
            {},
            dual.MotorState(),
            now=10.0,
            allow_engine_nav=True,
        )
        self.assertEqual(step_fdoor["type"], "nav_point")
        self.assertEqual(step_fdoor["reason"], "hub_intent_follow_door_nav")

        step_hexp = dual.compute_motor_step(
            hub_view,
            {"hubIntent": {"mode": "explore", "direction": "se"}},
            {},
            dual.MotorState(),
            now=10.0,
            allow_engine_nav=True,
        )
        self.assertEqual(step_hexp["type"], "nav_point")
        self.assertEqual(step_hexp["reason"], "hub_intent_explore_nav")

        # 3c. Dungeon reward and shop approach emit nav_point when allow_engine_nav=True
        rew_shop_view = cli.build_player_view({
            "schema": 1,
            "connection": "joined",
            "seat": 2,
            "room": {"name": "F_Shop01", "hubLocal": False, "encounterActive": False},
            "hero": {"seat": 2, "x": 1000.0, "y": 1000.0, "hp": 50, "maxHp": 50, "alive": True},
            "rewards": [{"key": "r1", "id": 101, "type": "DemeterUpgrade", "state": "present", "x": 1500.0, "y": 1000.0, "interactable": True}],
            "shopItems": [{"key": "s1", "id": 202, "type": "HealDrop", "x": 1450.0, "y": 1200.0, "interactable": True}],
            "modals": {},
        })
        step_rew = dual.compute_motor_step(rew_shop_view, {}, {}, dual.MotorState(), now=10.0, allow_engine_nav=True)
        self.assertEqual(step_rew["type"], "nav_point")
        self.assertEqual(step_rew["reason"], "approach_reward_nav")
        step_shop = dual.compute_motor_step(
            rew_shop_view,
            {"shopDecision": {"action": "buy", "item": "HealDrop"}},
            {},
            dual.MotorState(),
            now=10.0,
            skip_rewards=True,
            allow_engine_nav=True,
        )
        self.assertEqual(step_shop["type"], "nav_point")
        self.assertEqual(step_shop["reason"], "approach_shop_nav")

        # 4. Combat kiting / dodging still emits pad even when allow_engine_nav=True
        combat_kite_view = cli.build_player_view({
            "schema": 1,
            "connection": "joined",
            "seat": 2,
            "room": {"name": "F_Combat01", "hubLocal": False, "encounterActive": True},
            "hero": {"seat": 2, "x": 1000.0, "y": 1000.0, "hp": 40, "maxHp": 50, "alive": True},
            "enemies": [{"key": "e1", "id": 11, "x": 1140.0, "y": 1000.0, "hp": 80, "maxHp": 80, "alive": True}],
            "modals": {},
        })
        step_kite = dual.compute_motor_step(
            combat_kite_view,
            {"combatTactic": {"stance": "dodge_first", "keepDistance": 290.0, "useDash": False, "useCast": False}},
            {},
            dual.MotorState(),
            now=12.0,
            allow_engine_nav=True,
        )
        self.assertEqual(step_kite["type"], "pad")
        self.assertEqual(step_kite["reason"], "kite_dodge_first")

        # 5. DualBrainRunner enables allow_engine_nav, deduplicates nav_point while navMoving=True,
        #    and clears active_nav_goal cleanly when transitioning into combat pad
        with tempfile.TemporaryDirectory() as td:
            prof = Path(td) / "guest2"
            prof.mkdir(parents=True, exist_ok=True)
            client = cli.PlayerSeatClient(seat=2, profile_dir=prof, state_dir=Path(td) / "state")
            phase = {"mode": "hub"}
            nav_points: list[tuple[float, float, bool]] = []
            nav_stops: list[float] = []
            pad_sent: list[tuple[float, float]] = []

            def write_obs() -> None:
                if phase["mode"] == "hub":
                    obs = {
                        "schema": 1, "connection": "joined", "seat": 2, "tick": 1,
                        "room": {"name": "Hub_PreRun", "localHub": "Hub_PreRun", "hubLocal": True},
                        "hero": {"seat": 2, "x": 1200.0, "y": 1400.0, "hp": 50, "maxHp": 50, "alive": True, "inputAllowed": True, "navMoving": True},
                        "doors": [
                            {
                                "key": "hubdoor:420947", "id": 420947, "type": "UnderworldDoor",
                                "func": "UseEscapeDoor", "startingBiome": "F", "state": "unlocked",
                                "x": 2100.0, "y": 1400.0, "useX": 2050.0, "useY": 1400.0,
                                "interactDistance": 250.0, "interactable": True,
                            }
                        ],
                        "modals": {},
                    }
                else:
                    obs = {
                        "schema": 1, "connection": "joined", "seat": 2, "tick": 2,
                        "room": {"name": "F_Combat01", "inst": 2, "hubLocal": False, "encounterActive": True},
                        "hero": {"seat": 2, "x": 1000.0, "y": 1000.0, "hp": 40, "maxHp": 50, "alive": True, "inputAllowed": True, "navMoving": False},
                        "enemies": [{"key": "e1", "id": 11, "x": 1120.0, "y": 1000.0, "hp": 80, "maxHp": 80, "alive": True}],
                        "modals": {},
                    }
                (prof / "player-observe.json").write_text(json.dumps(obs), encoding="utf-8")

            client.nav_point = lambda x, y, r=115.0, timeout=0.65, continue_to_goal=False: (nav_points.append((x, y, continue_to_goal)) or {"ok": True})  # type: ignore[method-assign]
            client.nav_stop = lambda timeout=0.5: (nav_stops.append(time.monotonic()) or {"ok": True})  # type: ignore[method-assign]
            client.send_intent = lambda mx, my, tokens=None, seconds=0.25, aim_deg=None: (pad_sent.append((mx, my)) or {"ok": True})  # type: ignore[method-assign]
            client.stop = lambda: {"ok": True}  # type: ignore[method-assign]

            class _StubBrain:
                model_id = "stub"
                steer_mode = "mock"

                def ask_json(self, *a: Any, **kw: Any) -> dict[str, Any]:
                    return {"ok": True, "data": {"thought": "", "combatTactic": {"stance": "balanced"}}}

                def steer_or_cancel(self, *a: Any, **kw: Any) -> dict[str, Any]:
                    return {"preempted": False, "mode": "mock"}

                def close(self) -> None:
                    pass

            write_obs()
            stop_ev = threading.Event()
            runner = dual.DualBrainRunner(
                client=client, fast_brain=_StubBrain(), slow_brain=_StubBrain(),
                goal="hub_to_first_combat_and_boon", max_seconds=2.5,
                hub_greet_sec=0.0, hub_prerun_delay_sec=0.0,
                enable_voice=False, external_stop=stop_ev,
            )

            def driver() -> None:
                time.sleep(0.45)  # ~9 motor ticks in Hub_PreRun with navMoving=True -> must only emit 1 nav_point!
                phase["mode"] = "combat"
                write_obs()
                time.sleep(0.25)
                stop_ev.set()

            t = threading.Thread(target=driver, daemon=True)
            t.start()
            runner.run()
            t.join(timeout=1.0)

            self.assertEqual(len(nav_points), 1, f"Must deduplicate identical nav_point while navMoving=True, got {nav_points}")
            self.assertGreaterEqual(len(pad_sent), 1, "Combat kiting/attacking must hand off to pad cleanly")


if __name__ == "__main__":
    unittest.main()
