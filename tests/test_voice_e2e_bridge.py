"""Offline E2E tests for D128: cross-machine partyVoice transports, companion CLI, and DualBrainRunner voice loop."""

from __future__ import annotations

import http.server
import io
import json
import math
import os
import struct
import sys
import tempfile
import threading
import time
import unittest
import urllib.parse
from pathlib import Path
from typing import Any

ROOT = Path(__file__).resolve().parent.parent
PLAYER_DIR = ROOT / "tools" / "player"
if str(PLAYER_DIR) not in sys.path:
    sys.path.insert(0, str(PLAYER_DIR))

import cli  # noqa: E402
import party_voice_bus as pvb  # noqa: E402
import run_dual_brain as dual  # noqa: E402
import voice_io  # noqa: E402
import voice_pack as vp  # noqa: E402


def _make_pcm(freq_hz: float, duration_ms: int, amp: int, sample_rate: int = 16000) -> bytes:
    n = int(sample_rate * duration_ms / 1000)
    samples = [int(amp * math.sin(2.0 * math.pi * freq_hz * i / sample_rate)) for i in range(n)]
    return struct.pack(f"<{n}h", *samples)


class _MockAuthorityVoiceServer:
    """Real local HTTP server implementing src/authority/web.lua's GET/POST /api/voice contract."""

    def __init__(self) -> None:
        self._lock = threading.Lock()
        self.seq = 0
        self.events: list[dict[str, Any]] = []
        self.descriptors: dict[int, dict[str, Any]] = {}
        self.received_raw: list[dict[str, Any]] = []
        outer = self

        class Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self, format: str, *args: Any) -> None:  # noqa: A002
                return

            def _send_json(self, status: int, obj: dict[str, Any]) -> None:
                body = json.dumps(obj, ensure_ascii=False).encode("utf-8")
                self.send_response(status)
                self.send_header("Content-Type", "application/json; charset=utf-8")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def do_GET(self) -> None:  # noqa: N802
                parsed = urllib.parse.urlsplit(self.path)
                if parsed.path != "/api/voice":
                    self._send_json(404, {"ok": False, "error": "Not Found"})
                    return
                qs = urllib.parse.parse_qs(parsed.query)
                since = int(qs.get("since", ["0"])[0] or 0)
                with outer._lock:
                    descs = [outer.descriptors[s] for s in sorted(outer.descriptors)]
                    evs = [e for e in outer.events if e["seq"] > since]
                    cur_seq = outer.seq
                self._send_json(200, {"ok": True, "seq": cur_seq, "descriptors": descs, "events": evs})

            def do_POST(self) -> None:  # noqa: N802
                parsed = urllib.parse.urlsplit(self.path)
                if parsed.path != "/api/voice":
                    self._send_json(404, {"ok": False, "error": "Not Found"})
                    return
                length = int(self.headers.get("Content-Length") or 0)
                raw = self.rfile.read(length)
                try:
                    payload = json.loads(raw.decode("utf-8"))
                except Exception as exc:
                    self._send_json(400, {"ok": False, "error": str(exc)})
                    return
                if not isinstance(payload, dict) or payload.get("t") != "partyVoice" or payload.get("v") != 1:
                    self._send_json(400, {"ok": False, "error": "invalid partyVoice"})
                    return
                if pvb.FORBIDDEN_PAYLOAD_KEYS & set(payload):
                    self._send_json(400, {"ok": False, "error": "audio payload forbidden"})
                    return
                seat = payload.get("seat")
                if not isinstance(seat, int) or isinstance(seat, bool) or not (1 <= seat <= 4):
                    self._send_json(400, {"ok": False, "error": "invalid seat"})
                    return
                with outer._lock:
                    outer.received_raw.append(dict(payload))
                    outer.seq += 1
                    ev = dict(payload)
                    ev["seq"] = outer.seq
                    outer.events.append(ev)
                    if ev.get("kind") == "voice_descriptor":
                        outer.descriptors[seat] = dict(ev)
                    seq = outer.seq
                self._send_json(200, {"ok": True, "seq": seq, "event": ev})

        self._httpd = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.port = self._httpd.server_address[1]
        self.url = f"http://127.0.0.1:{self.port}"
        self._thread = threading.Thread(target=self._httpd.serve_forever, daemon=True)
        self._thread.start()

    def close(self) -> None:
        self._httpd.shutdown()
        self._httpd.server_close()
        self._thread.join(timeout=2.0)


class TestCrossMachineVoiceTransports(unittest.TestCase):
    def test_authority_web_transport_roundtrip(self) -> None:
        srv = _MockAuthorityVoiceServer()
        t1 = pvb.AuthorityWebTransport(srv.url, poll_interval=0.04, timeout=2.0, endpoint_id="host-1", start_background=True)
        t2 = pvb.AuthorityWebTransport(srv.url, poll_interval=0.04, timeout=2.0, endpoint_id="guest-2", start_background=True)
        try:
            reg = vp.VoicePackRegistry.default()
            bus1 = pvb.PartyVoiceBus(t1, playback=pvb.PlaybackPolicy(mode="off"))
            bus2 = pvb.PartyVoiceBus(t2, playback=pvb.PlaybackPolicy(mode="off"))
            bus1.add_participant(1, "HostHuman", reg.require("starlight_catgirl"), kind="human")
            bus2.add_participant(2, "墨渊", reg.require("moyuan_guide"), kind="agent")
            bus1.join()
            bus2.join()
            bus1.publish_final(1, "s1-http-1", "墨渊注意右边弓箭手", source="voice")
            bus2.agent_say(2, "收到，我来绕后切掉弓箭手！")

            deadline = time.monotonic() + 3.0
            while time.monotonic() < deadline:
                if (
                    2 in bus1.roster
                    and 1 in bus2.roster
                    and len(bus1.history) >= 2
                    and len(bus2.history) >= 2
                ):
                    break
                time.sleep(0.03)

            self.assertIn(2, bus1.roster)
            self.assertEqual(bus1.roster[2].kind, "agent")
            self.assertIn(1, bus2.roster)
            self.assertEqual(bus2.roster[1].kind, "human")
            self.assertTrue(any("注意右边弓箭手" in m.text for m in bus2.history))
            self.assertTrue(any("绕后切掉弓箭手" in m.text for m in bus1.history))
            # Verify Lua wire format was sent over HTTP
            self.assertTrue(any(f.get("t") == "partyVoice" and f.get("kind") == "voice_descriptor" and f.get("speakerKind") == "agent" for f in srv.received_raw))
            self.assertEqual(t1.send_errors, 0)
            self.assertEqual(t2.send_errors, 0)
        finally:
            t1.close()
            t2.close()
            srv.close()

    def test_client_relay_file_transport_and_saved_games_guard(self) -> None:
        with self.assertRaises(pvb.PartyEventError) as cm:
            pvb.ClientRelayFileTransport(
                r"C:\Users\alice\Saved Games\Hades II\rx.jsonl",
                r"C:\H2T\tmp\tx.jsonl",
            )
        self.assertEqual(cm.exception.code, "unsafe_path")

        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            rx_a, tx_a = root / "a_rx.jsonl", root / "a_tx.jsonl"
            rx_b, tx_b = root / "b_rx.jsonl", root / "b_tx.jsonl"

            ta = pvb.ClientRelayFileTransport(rx_a, tx_a, endpoint_id="guest-a")
            tb = pvb.ClientRelayFileTransport(rx_b, tx_b, endpoint_id="guest-b")
            try:
                reg = vp.VoicePackRegistry.default()
                ba = pvb.PartyVoiceBus(ta, playback=pvb.PlaybackPolicy(mode="off"))
                bb = pvb.PartyVoiceBus(tb, playback=pvb.PlaybackPolicy(mode="off"))
                ba.add_participant(1, "PlayerA", reg.require("bright_companion"), kind="human")
                bb.add_participant(2, "AgentB", reg.require("calm_tactician"), kind="agent")
                ba.join()
                ba.publish_final(1, "s1-rel-1", "跨机文件中继打通啦", source="voice")

                # Simulate authority bridging tx_a -> rx_b (and inject a bad audio line that must be rejected!)
                tx_lines = tx_a.read_text(encoding="utf-8").splitlines()
                self.assertEqual(len(tx_lines), 2)
                for ln in tx_lines:
                    parsed = json.loads(ln)
                    self.assertEqual(parsed["t"], "partyVoice")
                evil = json.dumps({"t": "partyVoice", "v": 1, "kind": "final", "seat": 1, "senderName": "Evil", "utteranceId": "s1-e", "text": "x", "source": "voice", "voiceHash": "a299f6227df7", "pcm": "0000"})
                rx_b.write_text("\n".join(tx_lines + [evil]) + "\n", encoding="utf-8")

                delivered = bb.poll()
                self.assertEqual(delivered, 2)
                self.assertEqual(tb.rejected, 1)
                self.assertIn(1, bb.roster)
                self.assertEqual(bb.history[-1].text, "跨机文件中继打通啦")

                # Reverse direction: B -> A (tx_b carries B's hello-reply descriptor + B's final)
                bb.agent_say(2, "收到A的跨机语音！")
                rx_a.write_text(tx_b.read_text(encoding="utf-8"), encoding="utf-8")
                self.assertEqual(ba.poll(), 2)
                self.assertIn(2, ba.roster)
                self.assertEqual(ba.history[-1].text, "收到A的跨机语音！")
            finally:
                ta.close()
                tb.close()

    def test_companion_cli_run_dry_run_json(self) -> None:
        buf = io.StringIO()
        rc = pvb.main(
            [
                "run",
                "--seat", "2",
                "--name", "墨渊",
                "--voice-pack", "moyuan_guide",
                "--kind", "agent",
                "--playback", "agents_only",
                "--transport", "authweb",
                "--auth-url", "http://127.0.0.1:27781",
                "--mic", "none",
                "--asr", "off",
                "--tts", "mock",
                "--dry-run",
                "--json",
            ],
            stdout=buf,
        )
        self.assertEqual(rc, 0, buf.getvalue())
        doc = json.loads(buf.getvalue())
        self.assertTrue(doc["ok"])
        self.assertTrue(doc["dryRun"])
        self.assertEqual(doc["seat"], 2)
        self.assertEqual(doc["voicePack"], "moyuan_guide")
        self.assertEqual(doc["trigger"], "ptt")
        self.assertEqual(doc["pttKey"], "V")
        self.assertEqual(doc["pttKeys"], ["V"])
        self.assertEqual(doc["pttGamepad"], ["DPAD_DOWN"])
        self.assertEqual(doc["ttsResolved"], "mock")
        self.assertEqual(doc["asrResolved"], "off")
        self.assertEqual(doc["descriptor"]["type"], "voice_descriptor")
        self.assertEqual(doc["descriptor"]["kind"], "agent")

        # --seat 0 resolves gracefully to seat 1 when host without AI
        buf_seat0 = io.StringIO()
        rc_seat0 = pvb.main(
            [
                "run",
                "--seat", "0",
                "--name", "HostPlayer",
                "--mic", "none",
                "--asr", "off",
                "--tts", "off",
                "--dry-run",
                "--json",
            ],
            stdout=buf_seat0,
        )
        self.assertEqual(rc_seat0, 0, buf_seat0.getvalue())
        doc0 = json.loads(buf_seat0.getvalue())
        self.assertEqual(doc0["seat"], 1)
        self.assertEqual(doc0["trigger"], "ptt")
        self.assertEqual(doc0["pttKeys"], ["V"])
        self.assertEqual(doc0["pttGamepad"], ["DPAD_DOWN"])

        # Saved Games path must fail cleanly with exit 1
        err_buf = io.StringIO()
        rc_bad = pvb.main(
            [
                "run",
                "--transport", "relay",
                "--rx-log", r"C:\Users\x\Saved Games\Hades II\rx.jsonl",
                "--tx-log", r"C:\H2T\tx.jsonl",
                "--dry-run",
                "--json",
            ],
            stdout=err_buf,
        )
        self.assertEqual(rc_bad, 1)
        self.assertFalse(json.loads(err_buf.getvalue())["ok"])


    def test_companion_ptt_callback_cues_and_interim_subtitles(self) -> None:
        hub = pvb.InMemoryPartyHub()
        tx = hub.connect("human-s1")
        rx = hub.connect("peer-s2")
        reg = vp.VoicePackRegistry.default()
        bus = pvb.PartyVoiceBus(tx, playback=pvb.PlaybackPolicy(mode="off"))
        peer = pvb.PartyVoiceBus(rx, playback=pvb.PlaybackPolicy(mode="off"))
        bus.add_participant(1, "HostPlayer", reg.require("moyuan_guide"), kind="human")
        bus.join()

        cue_player = voice_io.NullAudioPlayer()
        held_vks: set[int] = set()
        pad_buttons: dict[int, int] = {0: 0}
        mon = voice_io.PTTKeyMonitor(
            key_state_fn=lambda vk: vk in held_vks,
            xinput_state_fn=lambda idx: pad_buttons.get(idx),
        )
        asr = voice_io.MockASRBackend(
            scripts=[
                ([(0.05, "走左门")], "走左门"),
                ([(0.05, "开大招")], "开大招"),
            ]
        )
        vin = voice_io.StreamingVoiceInput(
            config=voice_io.VoiceInputConfig(
                chunk_ms=50,
                trigger_mode="ptt",
                min_ptt_sec=0.0,
                ptt_keys=("V",),
                ptt_gamepad_buttons=("DPAD_DOWN",),
            ),
            asr_backend=asr,
            ptt_monitor=mon,
            on_ptt_change=pvb.make_companion_ptt_callback(bus, 1, "HostPlayer", cue_player=cue_player),
        )
        bus.attach_voice_input(vin, seat=1)

        pcm = _make_pcm(440.0, 50, 12000)

        # 1) Keyboard V press -> start cue + "正在收音..." interim; release -> stop cue + cleared interim + final
        held_vks.add(voice_io.VK_CODES["V"])
        vin.process_chunk(pcm, ts=1.0)
        deadline = time.monotonic() + 1.5
        while len(cue_player.played) < 1 and time.monotonic() < deadline:
            time.sleep(0.01)
        self.assertEqual(cue_player.played[0].meta.get("cue"), "start")
        self.assertIn(1, peer.captions)
        self.assertEqual(peer.captions[1].text, "正在收音...")

        held_vks.clear()
        vin.process_chunk(pcm, ts=1.15)
        deadline = time.monotonic() + 1.5
        while len(cue_player.played) < 2 and time.monotonic() < deadline:
            time.sleep(0.01)
        self.assertEqual(cue_player.played[1].meta.get("cue"), "stop")
        self.assertNotIn(1, peer.captions)
        self.assertEqual(peer.history[-1].text, "走左门")

        # 2) Gamepad DPAD_DOWN press -> start cue + "正在收音..." interim; release -> stop cue + cleared interim + final
        pad_buttons[0] = voice_io.XINPUT_BUTTONS["DPAD_DOWN"]
        vin.process_chunk(pcm, ts=2.0)
        deadline = time.monotonic() + 1.5
        while len(cue_player.played) < 3 and time.monotonic() < deadline:
            time.sleep(0.01)
        self.assertEqual(cue_player.played[2].meta.get("cue"), "start")
        self.assertIn(1, peer.captions)
        self.assertEqual(peer.captions[1].text, "正在收音...")

        pad_buttons[0] = 0
        vin.process_chunk(pcm, ts=2.15)
        deadline = time.monotonic() + 1.5
        while len(cue_player.played) < 4 and time.monotonic() < deadline:
            time.sleep(0.01)
        self.assertEqual(cue_player.played[3].meta.get("cue"), "stop")
        self.assertNotIn(1, peer.captions)
        self.assertEqual(peer.history[-1].text, "开大招")


class TestDualBrainVoiceEndToEnd(unittest.TestCase):
    def test_cli_arg_parser_and_env_defaults(self) -> None:
        old_env = {k: os.environ.get(k) for k in ("H2T_VOICE_PACK", "H2T_VOICE_PLAYBACK", "H2T_VOICE_TTS", "H2T_VOICE_ASR")}
        try:
            os.environ["H2T_VOICE_PACK"] = "starlight_catgirl"
            os.environ["H2T_VOICE_PLAYBACK"] = "everyone"
            os.environ["H2T_VOICE_TTS"] = "mock"
            os.environ["H2T_VOICE_ASR"] = "off"
            parser = dual.build_arg_parser()
            args_env = parser.parse_args([])
            self.assertEqual(args_env.voice_pack, "starlight_catgirl")
            self.assertEqual(args_env.voice_playback, "everyone")
            self.assertEqual(args_env.voice_tts, "mock")
            self.assertEqual(args_env.voice_asr, "off")

            args_cli = parser.parse_args([
                "--voice-pack", "calm_tactician",
                "--voice-playback", "agents_only",
                "--voice-tts", "mock",
                "--voice-asr", "mock",
                "--party-voice-url", "http://127.0.0.1:27781",
            ])
            self.assertEqual(args_cli.voice_pack, "calm_tactician")
            self.assertEqual(args_cli.voice_playback, "agents_only")
            self.assertEqual(args_cli.party_voice_url, "http://127.0.0.1:27781")
        finally:
            for k, v in old_env.items():
                if v is None:
                    os.environ.pop(k, None)
                else:
                    os.environ[k] = v

    def test_dual_brain_party_voice_reply_tts_broadcast_and_graceful_fallback(self) -> None:
        class MockFastBrain:
            model_id = "mock-fast"

            def ask_json(self, prompt_text: str, image_path: Any = None, priority: int = 0, timeout_sec: Any = None) -> dict[str, Any]:
                return {"ok": True, "cancelled": False, "latencyMs": 5.0, "data": {"tool": "combat_engage", "reason": "ok"}}

            def steer_or_cancel(self, new_priority: int, steer_text: Any = None) -> dict[str, Any]:
                return {"preempted": False, "mode": "mock"}

            def close(self) -> None:
                pass

        class MockSlowBrain:
            model_id = "mock-slow"
            steer_mode = "mock"

            def __init__(self) -> None:
                self.prompts: list[str] = []

            def ask_json(self, prompt_text: str, image_path: Any = None, priority: int = 0, timeout_sec: Any = None, model_id: Any = None) -> dict[str, Any]:
                self.prompts.append(prompt_text)
                if "urgent_voice" in prompt_text or "注意左边精英怪" in prompt_text:
                    return {
                        "ok": True,
                        "cancelled": False,
                        "latencyMs": 8.0,
                        "outputTokens": 24,
                        "data": {
                            "thought": "收到啦，这就拉开身位先控住左边精英怪！",
                            "thoughtStance": "dodge_first",
                            "combatTactic": {"stance": "dodge_first", "keepDistance": 290},
                        },
                    }
                return {
                    "ok": True,
                    "cancelled": False,
                    "latencyMs": 6.0,
                    "outputTokens": 18,
                    "data": {
                        "thought": "开战先观察敌群走位。",
                        "thoughtStance": "balanced",
                        "combatTactic": {"stance": "balanced", "keepDistance": 240},
                    },
                }

            def steer_or_cancel(self, new_priority: int, steer_text: Any = None) -> dict[str, Any]:
                return {"preempted": False, "mode": "mock"}

            def close(self) -> None:
                pass

        with tempfile.TemporaryDirectory() as td:
            prof = Path(td) / "guest2"
            prof.mkdir(parents=True, exist_ok=True)
            state_dir = Path(td) / "state"
            obs = {
                "schema": 1, "connection": "joined", "seat": 2, "tick": 10,
                "room": {"name": "F_Combat01", "inst": 1, "encounterActive": True, "encounterDone": False},
                "hero": {"seat": 2, "x": 100, "y": 100, "hp": 45, "maxHp": 50, "alive": True},
                "enemies": [{"key": "e1", "type": "Wretch", "x": 300, "y": 100, "hp": 50, "maxHp": 50, "alive": True}],
                "rewards": [], "doors": [], "modals": {},
            }
            (prof / "player-observe.json").write_text(json.dumps(obs), encoding="utf-8")

            client = cli.PlayerSeatClient(seat=2, profile_dir=prof, state_dir=state_dir)
            hub = pvb.InMemoryPartyHub()
            human_transport = hub.connect("human-seat1")
            agent_transport = hub.connect("agent-seat2")

            reg = vp.VoicePackRegistry.default()
            human_bus = pvb.PartyVoiceBus(human_transport, playback=pvb.PlaybackPolicy(mode="off"))
            human_bus.add_participant(1, "Player1", reg.require("bright_companion"), kind="human")

            slow = MockSlowBrain()
            null_player = voice_io.NullAudioPlayer()
            stop_ev = threading.Event()

            runner = dual.DualBrainRunner(
                client=client,
                fast_brain=MockFastBrain(),
                slow_brain=slow,
                goal="duration",
                max_seconds=4.0,
                slow_interval=30.0,
                fast_interval=2.0,
                enable_voice=False,
                persona_name="墨渊",
                persona_tag="墨渊",
                voice_pack="moyuan_guide",
                voice_playback="agents_only",
                voice_tts="mock",
                voice_asr="off",
                party_transport=agent_transport,
                audio_player=null_player,
                external_stop=stop_ev,
            )

            def inject_teammate_voice() -> None:
                deadline = time.monotonic() + 2.0
                while runner.party_voice_bus is None and time.monotonic() < deadline:
                    time.sleep(0.02)
                human_bus.join()
                human_bus.publish_final(1, "s1-call-1", "墨渊注意左边精英怪，帮我控场！", source="voice")
                # Stop once Agent replied specifically to s1-call-1 and broadcast back to human_bus
                deadline2 = time.monotonic() + 2.5
                while time.monotonic() < deadline2:
                    if any(m.seat == 2 and m.source == "agent" and m.reply_to == "s1-call-1" for m in human_bus.history):
                        time.sleep(0.08)
                        stop_ev.set()
                        return
                    time.sleep(0.03)
                stop_ev.set()

            injector = threading.Thread(target=inject_teammate_voice, daemon=True)
            injector.start()
            summary = runner.run()
            injector.join(timeout=2.0)

            self.assertEqual(summary["voicePack"], "moyuan_guide")
            self.assertEqual(summary["voicePlayback"], "agents_only")
            self.assertEqual(summary["voiceTtsBackend"], "mock")
            self.assertGreaterEqual(summary["partyVoiceReceived"], 1, summary)
            self.assertGreaterEqual(summary["partyVoiceSent"], 1, summary)
            self.assertGreaterEqual(summary["voiceSpokenCount"], 1, summary)
            self.assertGreaterEqual(len(null_player.played), 1)
            # SlowBrain saw the party_chat line
            self.assertTrue(any("注意左边精英怪" in p for p in slow.prompts))
            # Human seat 1 received Agent's voice_descriptor + final reply over the bus
            self.assertIn(2, human_bus.roster)
            self.assertEqual(human_bus.roster[2].voice_preset, "moyuan_guide")
            agent_replies = [m for m in human_bus.history if m.seat == 2 and m.source == "agent" and m.reply_to == "s1-call-1"]
            self.assertGreaterEqual(len(agent_replies), 1)
            self.assertIn("控住左边精英怪", agent_replies[0].text)

    def test_unknown_voice_pack_and_barge_in_graceful_behavior(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            prof = Path(td) / "guest1"
            prof.mkdir(parents=True, exist_ok=True)
            state_dir = Path(td) / "state"
            client = cli.PlayerSeatClient(seat=1, profile_dir=prof, state_dir=state_dir)

            class DummyBrain:
                model_id = "dummy"
                steer_mode = "mock"

                def ask_json(self, *a: Any, **kw: Any) -> dict[str, Any]:
                    return {"ok": True, "data": {}}

                def steer_or_cancel(self, *a: Any, **kw: Any) -> dict[str, Any]:
                    return {"preempted": False, "mode": "mock"}

                def close(self) -> None:
                    pass

            # Unknown voice pack falls back safely to builtin moyuan_guide without crashing
            slow_player = voice_io.NullAudioPlayer(fixed_play_sec=0.5)
            mock_asr = voice_io.MockASRBackend(scripts=[([(0.05, "往右")], "往右躲开大招")])
            runner = dual.DualBrainRunner(
                client=client,
                fast_brain=DummyBrain(),
                slow_brain=DummyBrain(),
                enable_voice=True,
                voice_pack="nonexistent_pack_xyz",
                voice_tts="mock",
                voice_asr="mock",
                asr_backend=mock_asr,
                audio_player=slow_player,
            )
            self.assertEqual(runner.voice_pack_obj.id, "moyuan_guide")
            self.assertTrue(runner._voice_pack_fallback)

            runner._start_voice_pipeline()
            try:
                assert runner.voice_output is not None
                assert runner.voice_bridge is not None
                runner.voice_output.speak("这是一段正在播报的长台词用于验证实时打断", seat=1)
                # Wait until playback starts
                deadline = time.monotonic() + 1.5
                while not runner.voice_output.is_speaking() and time.monotonic() < deadline:
                    time.sleep(0.01)
                self.assertTrue(runner.voice_output.is_speaking())

                # Feed active speech chunk with PTT pressed -> triggers instant barge-in interrupt
                loud = _make_pcm(440.0, 50, 14000)
                runner.voice_bridge.feed_chunk(loud, ts=1.0, ptt_pressed=True)
                runner.voice_bridge.feed_chunk(loud, ts=1.05, ptt_pressed=True)
                self.assertGreaterEqual(runner.voice_output.interrupt_count, 1)
            finally:
                runner._stop_voice_pipeline()


if __name__ == "__main__":
    unittest.main()
