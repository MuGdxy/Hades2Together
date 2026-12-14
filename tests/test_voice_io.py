"""Unit and integration tests for H2T D106 Streaming Voice I/O (tools/player/voice_io.py)."""

from __future__ import annotations

import math
import os
import shutil
import struct
import subprocess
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

import blackboard  # noqa: E402
import voice_io  # noqa: E402


def _make_pcm(freq_hz: float, duration_ms: int, amp: int, sample_rate: int = 16000) -> bytes:
    n = int(sample_rate * duration_ms / 1000)
    samples = [int(amp * math.sin(2.0 * math.pi * freq_hz * i / sample_rate)) for i in range(n)]
    return struct.pack(f"<{n}h", *samples)


class _MockLiveTransport(voice_io.LiveAudioTransport):
    def __init__(self) -> None:
        super().__init__()
        self.connected = False
        self.sent_chunks: list[bytes] = []
        self.interrupts = 0

    def connect(self) -> None:
        self.connected = True

    def close(self) -> None:
        self.connected = False

    def send_pcm_chunk(self, pcm_bytes: bytes, sample_rate: int = 16000) -> None:
        self.sent_chunks.append(pcm_bytes)

    def interrupt(self) -> None:
        self.interrupts += 1


class TestPTTKeyMonitor(unittest.TestCase):
    def test_vk_and_xinput_code_resolution(self) -> None:
        self.assertEqual(voice_io.resolve_vk_code("V"), 0x56)
        self.assertEqual(voice_io.resolve_vk_code("F13"), 0x7C)
        self.assertEqual(voice_io.resolve_vk_code("F20"), 0x83)
        self.assertEqual(voice_io.resolve_vk_code("RALT"), 0xA5)
        self.assertEqual(voice_io.resolve_vk_code("XBUTTON1"), 0x05)
        self.assertEqual(voice_io.resolve_vk_code("XBUTTON2"), 0x06)

        self.assertEqual(voice_io.resolve_xinput_button("R3"), 0x0080)
        self.assertEqual(voice_io.resolve_xinput_button("RIGHT_THUMB"), 0x0080)
        self.assertEqual(voice_io.resolve_xinput_button("L3"), 0x0040)
        self.assertEqual(voice_io.resolve_xinput_button("LEFT_THUMB"), 0x0040)
        self.assertEqual(voice_io.resolve_xinput_button("BACK"), 0x0020)
        self.assertEqual(voice_io.resolve_xinput_button("DPAD_RIGHT"), 0x0008)

        with self.assertRaises(ValueError):
            voice_io.resolve_vk_code("NO_SUCH_KEY")
        with self.assertRaises(ValueError):
            voice_io.resolve_xinput_button("NO_SUCH_PAD_BTN")

    def test_default_v_and_dpad_down_and_custom_overrides(self) -> None:
        held_vks: set[int] = set()
        pad_state: dict[int, int] = {0: 0, 1: 0, 2: 0, 3: 0}

        mon = voice_io.PTTKeyMonitor(
            key_state_fn=lambda vk: vk in held_vks,
            xinput_state_fn=lambda idx: pad_state.get(idx),
        )
        # Defaults strictly locked to V on keyboard and DPAD_DOWN on gamepad
        self.assertEqual(voice_io.DEFAULT_PTT_KEYS, ("V",))
        self.assertEqual(voice_io.DEFAULT_PTT_GAMEPAD_BUTTONS, ("DPAD_DOWN",))
        self.assertEqual(mon.key_names, ("V",))
        self.assertEqual(mon.gamepad_button_names, ("DPAD_DOWN",))
        self.assertFalse(mon.is_pressed())

        # F13 and R3 are NOT active by default
        held_vks.add(voice_io.VK_CODES["F13"])
        pad_state[2] = voice_io.XINPUT_BUTTONS["R3"]
        self.assertFalse(mon.is_pressed())
        held_vks.clear()
        pad_state[2] = 0

        # Standard V key
        held_vks.add(voice_io.VK_CODES["V"])
        self.assertTrue(mon.is_pressed())
        self.assertEqual(mon.poll_channel(), "keyboard:V")
        held_vks.clear()

        # Native XInput DPAD_DOWN (0x0002) on controller index 2
        pad_state[2] = 0x0002
        self.assertTrue(mon.is_pressed())
        self.assertEqual(mon.poll_channel(), "xinput:pad2")
        self.assertEqual(mon.poll_channel_detail(), ("xinput:pad2", "DPAD_DOWN"))
        pad_state[2] = 0
        self.assertFalse(mon.is_pressed())

        # Explicit override still supports custom keys/buttons (e.g. F13 + R3)
        mon_custom = voice_io.PTTKeyMonitor(
            keys=("V", "F13"),
            gamepad_buttons=("R3",),
            key_state_fn=lambda vk: vk in held_vks,
            xinput_state_fn=lambda idx: pad_state.get(idx),
        )
        held_vks.add(voice_io.VK_CODES["F13"])
        self.assertEqual(mon_custom.poll_channel(), "keyboard:F13")
        held_vks.clear()
        pad_state[1] = 0x0080
        self.assertEqual(mon_custom.poll_channel(), "xinput:pad1")

    def test_xinput_custom_buttons_and_user_index(self) -> None:
        pad_state: dict[int, int | None] = {0: 0, 1: 0x0008, 2: 0x0020, 3: None}

        mon_all = voice_io.PTTKeyMonitor(
            keys=("F15", "XBUTTON2"),
            gamepad_buttons=("L3", "BACK", "DPAD_RIGHT"),
            key_state_fn=lambda _vk: False,
            xinput_state_fn=lambda idx: pad_state.get(idx),
        )
        self.assertEqual(mon_all.poll_channel(), "xinput:pad1")

        # Restrict to user index 0 only -> pad 1 DPAD_RIGHT ignored
        mon_pad0 = voice_io.PTTKeyMonitor(
            keys=("F15",),
            gamepad_buttons=("L3", "BACK", "DPAD_RIGHT"),
            xinput_user_index=0,
            key_state_fn=lambda _vk: False,
            xinput_state_fn=lambda idx: pad_state.get(idx),
        )
        self.assertFalse(mon_pad0.is_pressed())
        pad_state[0] = voice_io.XINPUT_BUTTONS["L3"]
        self.assertEqual(mon_pad0.poll_channel(), "xinput:pad0")


class TestStreamingVoiceInput(unittest.TestCase):
    def test_ptt_mode_v_and_xinput_dpad_down_press_release(self) -> None:
        held_vks: set[int] = set()
        pad_buttons: dict[int, int] = {0: 0}
        mon = voice_io.PTTKeyMonitor(
            key_state_fn=lambda vk: vk in held_vks,
            xinput_state_fn=lambda idx: pad_buttons.get(idx),
        )
        asr = voice_io.MockASRBackend(
            scripts=[
                ([(0.1, "买这个祝福")], "买这个祝福"),
                ([(0.1, "走右边门")], "走右边门"),
            ]
        )
        cfg = voice_io.VoiceInputConfig(
            chunk_ms=50,
            pre_roll_ms=200,
            partial_interval_ms=250,
            trigger_mode="ptt",
            min_ptt_sec=0.0,
        )
        self.assertEqual(cfg.ptt_keys, ("V",))
        self.assertEqual(cfg.ptt_gamepad_buttons, ("DPAD_DOWN",))
        starts: list[dict[str, Any]] = []
        finals: list[tuple[str, dict[str, Any]]] = []
        ptt_changes: list[bool] = []
        vin = voice_io.StreamingVoiceInput(
            config=cfg,
            asr_backend=asr,
            ptt_monitor=mon,
            on_speech_start=starts.append,
            on_final=lambda t, m: finals.append((t, m)),
            on_ptt_change=ptt_changes.append,
        )

        loud = _make_pcm(440.0, 50, amp=12000)
        # Loud audio without PTT -> ignored in ptt mode
        for i in range(6):
            self.assertEqual(vin.process_chunk(loud, ts=1.0 + i * 0.05), [])
        self.assertEqual(len(starts), 0)

        # 1) Hold keyboard V
        held_vks.add(voice_io.VK_CODES["V"])
        ev0 = vin.process_chunk(loud, ts=2.0)
        self.assertEqual([e.kind for e in ev0], ["speech_start"])
        self.assertEqual(ev0[0].trigger_source, "ptt")
        for i in range(3):
            vin.process_chunk(loud, ts=2.05 + i * 0.05)
        # Release V -> immediate final
        held_vks.clear()
        ev_end = vin.process_chunk(loud, ts=2.25)
        self.assertEqual([e.kind for e in ev_end], ["user_voice"])
        self.assertEqual(finals[-1][0], "买这个祝福")

        # 2) Hold XInput DPAD_DOWN (0x0002)
        pad_buttons[0] = voice_io.XINPUT_BUTTONS["DPAD_DOWN"]
        ev_dpad_start = vin.process_chunk(loud, ts=3.0)
        self.assertEqual([e.kind for e in ev_dpad_start], ["speech_start"])
        vin.process_chunk(loud, ts=3.05)
        pad_buttons[0] = 0
        ev_dpad_end = vin.process_chunk(loud, ts=3.10)
        self.assertEqual([e.kind for e in ev_dpad_end], ["user_voice"])
        self.assertEqual(finals[-1][0], "走右边门")
        self.assertEqual(ptt_changes, [True, False, True, False])

    def test_vad_mode_dbfs_and_silero_click_rejection_and_hangover(self) -> None:
        # Simulate Silero VAD rejecting keyboard click (2000 Hz) while accepting voice (300 Hz)
        click_chunk = _make_pcm(2000.0, 50, amp=11000)
        voice_chunk = _make_pcm(300.0, 50, amp=11000)
        silent_chunk = _make_pcm(300.0, 50, amp=5)

        vad = voice_io.EnergySileroVAD(
            voice_io.VADConfig(threshold_db=-35.0),
            vad_fn=lambda pcm, _sr: pcm == voice_chunk,
        )
        asr = voice_io.MockASRBackend(scripts=[([(0.1, "小心弹幕")], "小心弹幕")])
        cfg = voice_io.VoiceInputConfig(
            chunk_ms=50,
            pre_roll_ms=200,
            speech_start_ms=150,
            hangover_ms=350,
            trigger_mode="vad",
        )
        vin = voice_io.StreamingVoiceInput(config=cfg, asr_backend=asr, vad=vad)

        # Loud keyboard clicks rejected by Silero VAD
        for i in range(8):
            self.assertEqual(vin.process_chunk(click_chunk, ts=1.0 + i * 0.05, ptt_pressed=False), [])
        self.assertEqual(vin.utterances_completed, 0)

        # 3 voice chunks (150ms) -> triggers speech_start
        e1 = vin.process_chunk(voice_chunk, ts=2.00, ptt_pressed=False)
        e2 = vin.process_chunk(voice_chunk, ts=2.05, ptt_pressed=False)
        e3 = vin.process_chunk(voice_chunk, ts=2.10, ptt_pressed=False)
        self.assertEqual(e1, [])
        self.assertEqual(e2, [])
        self.assertTrue(any(e.kind == "speech_start" for e in e3))

        # 6 silent chunks (300ms < 350ms hangover) -> still active
        for i in range(6):
            ev = vin.process_chunk(silent_chunk, ts=2.15 + i * 0.05, ptt_pressed=False)
            self.assertFalse(any(e.kind == "user_voice" for e in ev))

        # 7th silent chunk (350ms == hangover_ms) -> finalizes
        ev_final = vin.process_chunk(silent_chunk, ts=2.45, ptt_pressed=False)
        self.assertTrue(any(e.kind == "user_voice" and e.text == "小心弹幕" for e in ev_final))

    def test_200ms_preroll_preserves_leading_syllable(self) -> None:
        # 4 distinct 50ms pre-roll chunks = 200ms
        pre_chunks = [_make_pcm(120.0 + i * 40.0, 50, amp=10) for i in range(4)]
        onset_chunk = _make_pcm(440.0, 50, amp=14000)

        asr = voice_io.MockASRBackend(scripts=[([], "测试首字不吞")])
        cfg = voice_io.VoiceInputConfig(
            chunk_ms=50,
            pre_roll_ms=200,
            speech_start_ms=50,
            hangover_ms=100,
            trigger_mode="ptt",
        )
        vin = voice_io.StreamingVoiceInput(config=cfg, asr_backend=asr)

        for i, ch in enumerate(pre_chunks):
            vin.process_chunk(ch, ts=1.0 + i * 0.05, ptt_pressed=False)

        # Press PTT on onset_chunk -> all 4 pre-roll chunks must be prepended to ASR stream!
        evs = vin.process_chunk(onset_chunk, ts=1.20, ptt_pressed=True)
        self.assertEqual(evs[0].kind, "speech_start")
        expected_pre = b"".join(pre_chunks)
        self.assertEqual(evs[0].pre_roll_bytes, len(expected_pre))
        self.assertEqual(len(expected_pre), int(16000 * 0.200) * 2)  # exact 200ms @ 16kHz PCM16
        stream = asr.created_streams[0]
        self.assertTrue(bytes(stream.received_pcm).startswith(expected_pre + onset_chunk))

    def test_streaming_partials_early_steer_and_final_dedup(self) -> None:
        # Utterance 1: final matches last partial (except punctuation) -> duplicate_of_partial=True
        # Utterance 2: final adds new words after last partial -> duplicate_of_partial=False
        asr = voice_io.MockASRBackend(
            scripts=[
                (
                    [(0.15, "星光先别冲"), (0.45, "星光先别冲等我买祝福")],
                    "星光先别冲，等我买祝福！",
                ),
                (
                    [(0.15, "帮我拿得墨忒尔")],
                    "帮我拿得墨忒尔冰冻祝福",
                ),
            ]
        )
        partials: list[tuple[str, dict[str, Any]]] = []
        finals: list[tuple[str, dict[str, Any]]] = []
        cfg = voice_io.VoiceInputConfig(
            chunk_ms=50,
            pre_roll_ms=100,
            partial_interval_ms=250,
            trigger_mode="ptt",
        )
        vin = voice_io.StreamingVoiceInput(
            config=cfg,
            asr_backend=asr,
            on_partial=lambda t, m: partials.append((t, m)),
            on_final=lambda t, m: finals.append((t, m)),
        )
        speech = _make_pcm(440.0, 50, amp=12000)

        # Utterance 1: 12 chunks = 600ms while holding PTT
        for i in range(12):
            vin.process_chunk(speech, ts=10.0 + i * 0.05, ptt_pressed=True)
        # Partials already emitted BEFORE release!
        self.assertGreaterEqual(len(partials), 2)
        self.assertEqual(partials[0][0], "星光先别冲")
        self.assertEqual(partials[-1][0], "星光先别冲等我买祝福")
        self.assertEqual(len(finals), 0)

        # Release PTT -> final matches normalized last partial -> duplicate_of_partial=True
        vin.process_chunk(speech, ts=10.65, ptt_pressed=False)
        self.assertEqual(len(finals), 1)
        self.assertTrue(finals[0][1]["duplicate_of_partial"])

        # Utterance 2: 6 chunks = 300ms while holding PTT, then release with extended final
        for i in range(6):
            vin.process_chunk(speech, ts=20.0 + i * 0.05, ptt_pressed=True)
        vin.process_chunk(speech, ts=20.35, ptt_pressed=False)
        self.assertEqual(len(finals), 2)
        self.assertEqual(finals[1][0], "帮我拿得墨忒尔冰冻祝福")
        self.assertFalse(finals[1][1]["duplicate_of_partial"])

    def test_both_mode_half_duplex_echo_suppression_and_ptt_barge_in(self) -> None:
        player = voice_io.NullAudioPlayer(fixed_play_sec=1.5)
        tts = voice_io.MockTTSBackend(duration_sec=1.5)
        out = voice_io.VoiceOutput(backend=tts, player=player, auto_start=True)
        try:
            asr = voice_io.MockASRBackend(scripts=[([(0.05, "停一下听我说")], "停一下听我说")])
            cfg = voice_io.VoiceInputConfig(
                chunk_ms=50,
                pre_roll_ms=100,
                speech_start_ms=100,
                hangover_ms=150,
                trigger_mode="both",
                echo_suppression="block",
                min_ptt_sec=0.0,
            )
            vin = voice_io.StreamingVoiceInput(config=cfg, asr_backend=asr, voice_output=out)

            # Start long AI speech
            out.speak("哼，这点小怪本喵一爪就拍飞啦！", seat=1)
            deadline = time.perf_counter() + 2.0
            while not out.is_speaking() and time.perf_counter() < deadline:
                time.sleep(0.01)
            self.assertTrue(out.is_speaking())

            # Loud audio WITHOUT PTT while AI speaks -> echo suppressed!
            loud = _make_pcm(440.0, 50, amp=14000)
            for i in range(6):
                evs = vin.process_chunk(loud, ts=1.0 + i * 0.05, ptt_pressed=False)
                self.assertEqual(evs, [])
            self.assertGreaterEqual(vin.frames_echo_suppressed, 6)
            self.assertTrue(out.is_speaking())

            # Press PTT while AI is speaking -> forces barge-in immediately!
            t_barge = time.perf_counter()
            evs = vin.process_chunk(loud, ts=1.40, ptt_pressed=True)
            self.assertTrue(any(e.kind == "speech_start" for e in evs))
            self.assertEqual(vin.barge_in_count, 1)

            # Playback stops within milliseconds
            self.assertTrue(out.wait_idle(timeout_sec=1.0))
            self.assertLess(time.perf_counter() - t_barge, 0.5)
            self.assertGreaterEqual(player.interrupted_count, 1)

            # Release PTT -> finalizes user command
            evs_end = vin.process_chunk(loud, ts=1.50, ptt_pressed=False)
            self.assertTrue(any(e.kind == "user_voice" and e.text == "停一下听我说" for e in evs_end))
        finally:
            out.close()

    def test_echo_suppression_raise_threshold_mode(self) -> None:
        player = voice_io.NullAudioPlayer(fixed_play_sec=1.5)
        out = voice_io.VoiceOutput(backend=voice_io.MockTTSBackend(duration_sec=1.5), player=player)
        try:
            cfg = voice_io.VoiceInputConfig(
                chunk_ms=50,
                speech_start_ms=100,
                threshold_db=-35.0,
                trigger_mode="vad",
                echo_suppression="raise_threshold",
                echo_threshold_boost_db=20.0,  # effective -15 dBFS while AI speaks
            )
            vin = voice_io.StreamingVoiceInput(config=cfg, voice_output=out)
            out.speak("测试半双工抬高门限", seat=2)
            deadline = time.perf_counter() + 2.0
            while not out.is_speaking() and time.perf_counter() < deadline:
                time.sleep(0.01)
            self.assertTrue(out.is_speaking())

            # Moderate speaker bleed (~ -23 dBFS, above -35 dBFS but below -15 dBFS) -> ignored
            moderate = _make_pcm(440.0, 50, amp=3200)
            for i in range(4):
                self.assertEqual(vin.process_chunk(moderate, ts=1.0 + i * 0.05, ptt_pressed=False), [])
            self.assertTrue(out.is_speaking())

            # Very loud direct user shout (~ -3 dBFS > -15 dBFS) -> penetrates & barge-ins!
            shout = _make_pcm(440.0, 50, amp=30000)
            vin.process_chunk(shout, ts=1.30, ptt_pressed=False)
            evs = vin.process_chunk(shout, ts=1.35, ptt_pressed=False)
            self.assertTrue(any(e.kind == "speech_start" for e in evs))
            self.assertEqual(vin.barge_in_count, 1)
            self.assertTrue(out.wait_idle(timeout_sec=1.0))
        finally:
            out.close()


class TestVoiceOutputAndLiveAndBlackboard(unittest.TestCase):
    def test_dual_seat_profiles_backlog_eviction_and_interrupt(self) -> None:
        player = voice_io.NullAudioPlayer(fixed_play_sec=0.12)
        tts = voice_io.MockTTSBackend(duration_sec=0.12)
        out = voice_io.VoiceOutput(backend=tts, player=player, max_pending=2)
        try:
            self.assertEqual(out.get_profile(1).name, "星光")
            self.assertEqual(out.get_profile(2).name, "墨渊")
            self.assertNotEqual(out.get_profile(1).edge_voice, out.get_profile(2).edge_voice)

            # Enqueue 5 utterances quickly -> max_pending=2 drops oldest stale low-priority ones
            out.speak("第1句正在播", seat=1, priority=0)
            time.sleep(0.03)  # let worker pick up #1
            out.speak("第2句低优先旧废话", seat=2, priority=0)
            out.speak("第3句低优先旧废话", seat=1, priority=0)
            out.speak("第4句重要祝福", seat=2, priority=5)
            out.speak("第5句最新指令", seat=1, priority=1)
            self.assertTrue(out.wait_idle(timeout_sec=3.0))
            self.assertGreaterEqual(out.dropped_backlog_count, 2)
            spoken_texts = [c[0] for c in tts.calls]
            self.assertIn("第4句重要祝福", spoken_texts)
            self.assertIn("第5句最新指令", spoken_texts)
            # Both seats invoked with distinct profiles
            seats_seen = {c[1] for c in tts.calls}
            self.assertEqual(seats_seen, {1, 2})

            # Test explicit interrupt clears queue & stops playback
            out.player = voice_io.NullAudioPlayer(fixed_play_sec=1.5)
            out.speak("很长的台词被打断", seat=1)
            time.sleep(0.04)
            out.speak("排队中的台词", seat=2)
            cancelled = out.interrupt(reason="test")
            self.assertGreaterEqual(cancelled, 1)
            self.assertEqual(out.pending_count(), 0)
            self.assertTrue(out.wait_idle(timeout_sec=1.0))
        finally:
            out.close()

    def test_live_audio_transport_plugin_and_blackboard_attach(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            bb = blackboard.Blackboard(Path(td) / "bb")
            steers: list[dict[str, Any]] = []
            live = _MockLiveTransport()
            live.connect()
            live_texts: list[str] = []
            live_audio: list[bytes] = []
            live_tools: list[tuple[str, dict[str, Any]]] = []
            live.on_text(lambda t, _m: live_texts.append(t))
            live.on_audio(lambda b, _sr, _m: live_audio.append(b))
            live.on_tool_call(lambda n, a: live_tools.append((n, a)))

            asr = voice_io.MockASRBackend(
                scripts=[([(0.15, "选左边的门")], "选左边的门去商店")]
            )
            bridge = voice_io.attach_to_blackboard(
                bb,
                on_steer=steers.append,
                tts_backend=voice_io.MockTTSBackend(duration_sec=0.05),
                audio_player=voice_io.NullAudioPlayer(fixed_play_sec=0.0),
                input_config=voice_io.VoiceInputConfig(
                    chunk_ms=50,
                    pre_roll_ms=100,
                    partial_interval_ms=200,
                    trigger_mode="ptt",
                    save_wav=True,
                ),
                asr_backend=asr,
                live_transport=live,
            )
            try:
                speech = _make_pcm(440.0, 50, amp=12000)
                for i in range(6):
                    bridge.feed_chunk(speech, ts=5.0 + i * 0.05, ptt_pressed=True)
                bridge.feed_chunk(speech, ts=5.35, ptt_pressed=False)

                # LiveAudioTransport received barge-in interrupt & PCM chunks
                self.assertEqual(live.interrupts, 1)
                self.assertGreaterEqual(len(live.sent_chunks), 6)

                # Test LiveAudioTransport downstream callbacks
                live._emit_text("收到喵！")
                live._emit_audio(b"\x00\x01", 24000)
                live._emit_tool_call("vote_door", {"doorId": 42})
                self.assertEqual(live_texts, ["收到喵！"])
                self.assertEqual(live_audio, [b"\x00\x01"])
                self.assertEqual(live_tools, [("vote_door", {"doorId": 42})])

                # Blackboard received partial + final events and saved WAV to voice_index.jsonl
                events = bb.read_events(consumer="slow", advance=True)
                kinds = [e["kind"] for e in events]
                self.assertIn("user_voice_partial", kinds)
                self.assertIn("user_voice", kinds)
                self.assertTrue(any(s["kind"] == "user_voice_partial" for s in steers))
                self.assertTrue(any(s["kind"] == "user_voice" and not s["duplicate_of_partial"] for s in steers))

                segs = bb.read_voice_segments(consumer="slow", advance=True)
                self.assertEqual(len(segs), 1)
                self.assertTrue(Path(segs[0]["wavPath"]).is_file())
            finally:
                bridge.stop()
                live.close()


class TestAudioDeviceRouting(unittest.TestCase):
    def test_virtual_device_detection_and_resolution(self) -> None:
        self.assertEqual(voice_io.detect_virtual_audio_vendor("CABLE Input (VB-Audio Virtual C"), "VB-CABLE")
        self.assertEqual(voice_io.detect_virtual_audio_vendor("VoiceMeeter Input (VB-Audio Voi"), "VoiceMeeter")
        self.assertIsNone(voice_io.detect_virtual_audio_vendor("HyperX QuadCast S"))

        fake_outputs = [
            voice_io.AudioDeviceInfo(index=0, name="Speakers (Realtek High Def)", direction="output", channels=2),
            voice_io.AudioDeviceInfo(
                index=1,
                name="CABLE Input (VB-Audio Virtual C",
                direction="output",
                channels=2,
                is_virtual=True,
                virtual_vendor="VB-CABLE",
            ),
            voice_io.AudioDeviceInfo(
                index=2,
                name="VoiceMeeter Input (VB-Audio Voi",
                direction="output",
                channels=2,
                is_virtual=True,
                virtual_vendor="VoiceMeeter",
            ),
        ]
        self.assertEqual(voice_io.resolve_audio_device_id("default", "output", devices=fake_outputs), 0xFFFFFFFF)
        self.assertEqual(voice_io.resolve_audio_device_id("CABLE Input", "output", devices=fake_outputs), 1)
        self.assertEqual(voice_io.resolve_audio_device_id("voicemeeter", "output", devices=fake_outputs), 2)
        self.assertEqual(voice_io.resolve_audio_device_id(0, "output", devices=fake_outputs), 0)
        with self.assertRaises(ValueError):
            voice_io.resolve_audio_device_id("NonExistentCable", "output", devices=fake_outputs)

        # Real Windows enumeration returns clean dict structure without error
        listed = voice_io.list_audio_devices()
        self.assertIn("inputs", listed)
        self.assertIn("outputs", listed)
        for dev in listed["inputs"] + listed["outputs"]:
            self.assertIsInstance(dev, voice_io.AudioDeviceInfo)
            self.assertIn("is_virtual", dev.to_dict())

    def test_multi_device_mirrored_output_and_synchronized_interrupt(self) -> None:
        route_players: dict[str | int, voice_io.NullAudioPlayer] = {}

        def _factory(dev: str | int) -> voice_io.AudioPlayer:
            p = voice_io.NullAudioPlayer(fixed_play_sec=0.04)
            route_players[dev] = p
            return p

        tts = voice_io.MockTTSBackend(duration_sec=0.04)
        out = voice_io.VoiceOutput(
            backend=tts,
            output_devices=["default", "CABLE Input"],
            player_factory=_factory,
        )
        try:
            self.assertIsInstance(out.player, voice_io.MultiDeviceAudioPlayer)
            self.assertEqual(set(route_players.keys()), {"default", "CABLE Input"})

            # Single TTS synthesis mirrored to BOTH headphones + virtual cable
            out.speak("一起进冥界喵！", seat=1)
            self.assertTrue(out.wait_idle(timeout_sec=2.0))
            self.assertEqual(len(tts.calls), 1)
            self.assertEqual(len(route_players["default"].played), 1)
            self.assertEqual(len(route_players["CABLE Input"].played), 1)

            # Long playback interrupted -> BOTH routes stop simultaneously
            route_players["default"].fixed_play_sec = 1.5
            route_players["CABLE Input"].fixed_play_sec = 1.5
            out.speak("长台词同时推给耳机和虚拟声卡", seat=2)
            deadline = time.perf_counter() + 2.0
            while not out.is_speaking() and time.perf_counter() < deadline:
                time.sleep(0.01)
            self.assertTrue(out.is_speaking())
            out.interrupt(reason="barge_in")
            self.assertTrue(out.wait_idle(timeout_sec=1.0))
            self.assertEqual(route_players["default"].interrupted_count, 1)
            self.assertEqual(route_players["CABLE Input"].interrupted_count, 1)
        finally:
            out.close()

    def test_streaming_voice_input_physical_mic_isolation_config(self) -> None:
        fake_inputs = [
            voice_io.AudioDeviceInfo(index=0, name="HyperX QuadCast S", direction="input", channels=1),
            voice_io.AudioDeviceInfo(
                index=1,
                name="CABLE Output (VB-Audio Virtual",
                direction="input",
                channels=2,
                is_virtual=True,
                virtual_vendor="VB-CABLE",
            ),
        ]
        cfg = voice_io.VoiceInputConfig(input_device="HyperX")
        self.assertEqual(cfg.input_device, "HyperX")
        self.assertEqual(voice_io.resolve_audio_device_id(cfg.input_device, "input", devices=fake_inputs), 0)


class TestInstalledEnginesSmoke(unittest.TestCase):
    def test_edge_tts_and_sherpa_onnx_availability(self) -> None:
        edge = voice_io.EdgeTTSBackend()
        self.assertTrue(edge.is_available(), "edge-tts should be installed")
        import sherpa_onnx

        # Verify sherpa-onnx exposes required streaming ASR, Silero VAD, and Kokoro TTS symbols
        self.assertTrue(hasattr(sherpa_onnx, "OnlineRecognizer"))
        self.assertTrue(hasattr(sherpa_onnx, "OfflineRecognizer"))
        self.assertTrue(hasattr(sherpa_onnx, "VoiceActivityDetector"))
        self.assertTrue(hasattr(sherpa_onnx, "OfflineTts"))
        self.assertTrue(hasattr(sherpa_onnx, "OfflineTtsKokoroModelConfig"))

    def test_edge_tts_live_synthesis_smoke(self) -> None:
        edge = voice_io.EdgeTTSBackend(timeout_sec=15.0)
        if not edge.is_available():
            self.skipTest("edge-tts not installed")
        try:
            audio = edge.synthesize("喵，测试成功啦！", voice_io.DEFAULT_CATGIRL_PROFILES[1])
        except Exception as exc:
            self.skipTest(f"edge-tts network unavailable in test environment: {exc}")
        self.assertEqual(audio.format, "mp3")
        self.assertGreater(len(audio.audio_bytes), 1000)
        self.assertGreater(audio.duration_sec, 0.3)
        self.assertEqual(audio.vram_peak_mb, 0.0)

    def test_sherpa_kokoro_cached_model_smoke(self) -> None:
        env_tmp = os.environ.get("AGENT_SERVER_TMP")
        if not env_tmp:
            self.skipTest("AGENT_SERVER_TMP not set")
        models_dir = Path(env_tmp) / "models"
        found = None
        for folder, mtype, mfile in (
            ("kokoro-int8-multi-lang-v1_1", "kokoro", "model.int8.onnx"),
            ("kokoro-multi-lang-v1_1", "kokoro", "model.onnx"),
            ("kokoro-v1.1-zh", "kokoro", "model.onnx"),
            ("vits-melo-tts-zh_en", "vits", "model.onnx"),
        ):
            d = models_dir / folder
            if (d / mfile).is_file() and (d / "tokens.txt").is_file():
                found = (d, mtype, mfile)
                break
        if found is None:
            self.skipTest("No cached sherpa-onnx TTS model in $AGENT_SERVER_TMP/models yet")
        model_dir, mtype, mfile = found
        backend = voice_io.SherpaKokoroTTSBackend(
            model_dir=model_dir,
            model_type=mtype,  # type: ignore[arg-type]
            model_file=mfile,
            num_threads=2,
        )
        self.assertTrue(backend.is_available())
        prof = voice_io.VoiceProfile(seat=1, name="Smoke", kokoro_sid=45 if mtype == "kokoro" else 0, kokoro_speed=1.05)
        audio = backend.synthesize("你好喵！", prof)
        self.assertEqual(audio.format, "wav")
        self.assertGreater(len(audio.audio_bytes), 4000)
        self.assertGreater(audio.duration_sec, 0.2)
        self.assertEqual(audio.vram_peak_mb, 0.0)


class TestStreamingTTSAndPlayback(unittest.TestCase):
    def test_mp3_frame_scanner_boundary_detection(self) -> None:
        # MPEG-2 Layer III, 24kHz (sr_idx=1), 48kbps (br_idx=6), pad=0 -> 144 bytes per frame
        hdr = bytes([0xFF, 0xF3, 0x64, 0x00])
        frame = hdr + (b"\x00" * 140)
        self.assertEqual(voice_io._mp3_frame_length(frame, 0), 144)

        id3 = b"ID3\x04\x00\x00\x00\x00\x00\x05hello"  # 10 + 5 = 15 bytes
        stream_with_partial = id3 + (frame * 3) + frame[:60]
        self.assertEqual(voice_io._scan_mp3_complete_end(stream_with_partial), 15 + 144 * 3)

    def test_edge_tts_synthesize_stream_incremental_and_voice_output_interrupt(self) -> None:
        # Part A: EdgeTTSBackend true incremental streaming decode when MP3 chunks trickle in
        ff = shutil.which("ffmpeg")
        if ff:
            pcm_src = _make_pcm(440.0, 1200, 9000, sample_rate=24000)
            proc = subprocess.run(
                [
                    ff,
                    "-hide_banner",
                    "-loglevel",
                    "error",
                    "-f",
                    "s16le",
                    "-ar",
                    "24000",
                    "-ac",
                    "1",
                    "-i",
                    "pipe:0",
                    "-ar",
                    "24000",
                    "-ac",
                    "1",
                    "-b:a",
                    "48k",
                    "-f",
                    "mp3",
                    "pipe:1",
                ],
                input=pcm_src,
                capture_output=True,
                check=True,
            )
            mp3_full = proc.stdout
            edge = voice_io.EdgeTTSBackend(timeout_sec=5.0, stream_chunk_bytes=1800)
            self.assertTrue(edge.supports_streaming())

            gate_rest = threading.Event()

            async def _fake_stream(text: str, profile: voice_io.VoiceProfile):
                # Emit first ~2200 bytes immediately, then pause until caller verifies first PCM yielded
                yield mp3_full[:2200]
                while not gate_rest.is_set():
                    await __import__("asyncio").sleep(0.01)
                for off in range(2200, len(mp3_full), 1100):
                    yield mp3_full[off : off + 1100]

            edge._iter_mp3_chunks_async = _fake_stream  # type: ignore[method-assign]
            prof = voice_io.VoiceProfile(seat=2, name="墨渊")
            gen = edge.synthesize_stream("测试流式解码", prof)
            first_pcm, first_sr, first_ch = next(gen)
            self.assertGreater(len(first_pcm), 2000)
            self.assertEqual(first_sr, 24000)
            self.assertEqual(first_ch, 1)

            gate_rest.set()
            rest_pcm = b"".join(p for p, _, _ in gen)
            self.assertGreater(len(rest_pcm), 10000)
            total_samples = (len(first_pcm) + len(rest_pcm)) // 2
            expected_arr, _, _ = voice_io._decode_mp3_sf_array(mp3_full)
            self.assertEqual(total_samples, int(expected_arr.shape[0]))

        # Part B: VoiceOutput streaming playback path records ttfa_sec & honors instant interrupt()
        class _ChunkedStreamBackend(voice_io.TTSBackend):
            name = "chunk_stream_mock"

            def supports_streaming(self) -> bool:
                return True

            def synthesize(self, text: str, profile: voice_io.VoiceProfile) -> voice_io.SynthesizedAudio:
                return voice_io.SynthesizedAudio(
                    audio_bytes=_make_pcm(440.0, 200, 4000, sample_rate=24000),
                    format="pcm16",
                    sample_rate=24000,
                    channels=1,
                    duration_sec=0.2,
                    backend=self.name,
                )

            def synthesize_stream(self, text: str, profile: voice_io.VoiceProfile, cancel_event=None):
                for idx in range(10):
                    if cancel_event is not None and cancel_event.is_set():
                        return
                    yield (_make_pcm(440.0 + idx * 10, 120, 4000, sample_rate=24000), 24000, 1)
                    time.sleep(0.03)

        player = voice_io.NullAudioPlayer(simulate_realtime=False)
        out = voice_io.VoiceOutput(backend=_ChunkedStreamBackend(), player=player, auto_start=True)
        try:
            out.speak("你好喵", seat=1, priority=1)
            self.assertTrue(out.wait_idle(timeout_sec=3.0))
            self.assertEqual(out.spoken_count, 1)
            self.assertTrue(out.history[-1]["streaming"])
            self.assertLess(out.history[-1]["ttfa_sec"], 0.15)
            self.assertAlmostEqual(out.history[-1]["duration_sec"], 1.2, delta=0.05)

            # Slow simulate_realtime stream gets cancelled mid-flight by interrupt()
            slow_player = voice_io.NullAudioPlayer(simulate_realtime=True)
            out_int = voice_io.VoiceOutput(backend=_ChunkedStreamBackend(), player=slow_player, auto_start=True)
            try:
                out_int.speak("一二三四五六七八九十", seat=1, priority=1)
                deadline = time.monotonic() + 1.5
                while not out_int.is_speaking() and time.monotonic() < deadline:
                    time.sleep(0.01)
                time.sleep(0.05)
                out_int.interrupt(reason="user_barge_in")
                self.assertTrue(out_int.wait_idle(timeout_sec=2.0))
                self.assertTrue(out_int.history[-1]["interrupted"])
                self.assertGreaterEqual(slow_player.interrupted_count, 1)
            finally:
                out_int.close()
        finally:
            out.close()


if __name__ == "__main__":
    unittest.main()
