"""D106 5060-friendly Streaming Voice I/O Module for Hades2Together Dual-Brain Agents.

Architecture:
  1. StreamingVoiceInput:
     - Win32 winmm.dll (waveIn*, zero external deps) or optional sounddevice 16kHz PCM16 capture.
     - 200ms pre-roll ring buffer to avoid clipping the leading syllable.
     - Dual trigger modes: "ptt" (Win32 GetAsyncKeyState, non-blocking, zero admin),
       "vad" (dBFS energy gate + optional Silero VAD via sherpa-onnx), or "both" (default).
     - True streaming ASR (StreamingASRBackend: SherpaOnnxStreamingASR Zipformer/Paraformer,
       SenseVoiceOfflineASR, MockASRBackend) with three-stage callbacks:
         1) on_speech_start() (~150ms or instant PTT press) -> triggers VoiceOutput barge-in;
         2) on_partial(text, meta) (~250ms cadence / stable prefix growth) -> [user_voice_partial] steer;
         3) on_final(text, meta) (PTT release / hangover silence) -> [user_voice] with duplicate_of_partial.
     - Half-duplex echo suppression when VoiceOutput.is_speaking() is True (PTT always overrides).
     - LiveAudioTransport abstract interface for future Gemini Live WebSocket audio streaming.

  2. VoiceOutput:
     - Multi-backend TTSBackend abstraction:
         - EdgeTTSBackend (edge-tts, 0 VRAM default)
         - SherpaKokoroTTSBackend (sherpa-onnx Kokoro/VITS, 0 VRAM offline CPU)
         - Qwen3TTSBackend (Qwen3-TTS-1.7B-VoiceDesign / 0.6B, RTX 5060 8GB friendly)
         - MockTTSBackend (deterministic offline tests)
     - Per-seat catgirl voice profiles (seat 1 星光 / seat 2 墨渊).
     - Async playback queue with latest-priority anti-backlog + millisecond interrupt()
       via Win32 winmm.dll waveOutReset (zero popup windows) or optional sounddevice.

  3. One-line Blackboard integration:
     - attach_to_blackboard(blackboard, on_steer=...) -> VoiceIOBridge.
"""

from __future__ import annotations

import abc
import array
import asyncio
import ctypes
import inspect
import io
import math
import os
import queue
import re
import struct
import subprocess
import sys
import threading
import time
import unicodedata
import uuid
import wave
from collections import deque
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Callable, Iterable, Iterator, Literal

HERE = Path(__file__).resolve().parent
if str(HERE) not in sys.path:
    sys.path.insert(0, str(HERE))

from blackboard import Blackboard  # noqa: E402
from voice_stream import (  # noqa: E402
    MIN_DB,
    PCM16_MAX,
    iter_winmm_mic_chunks,
    pcm16_levels_db,
    read_wav_chunks,
    write_wav_pcm16,
)

__all__ = [
    # Re-exported primitives & audio device routing
    "MIN_DB",
    "PCM16_MAX",
    "pcm16_levels_db",
    "write_wav_pcm16",
    "read_wav_chunks",
    "iter_winmm_mic_chunks",
    "iter_sounddevice_mic_chunks",
    "iter_mic_chunks",
    "AudioDeviceInfo",
    "detect_virtual_audio_vendor",
    "list_audio_devices",
    "resolve_audio_device_id",
    # PTT & VAD
    "DEFAULT_PTT_KEYS",
    "DEFAULT_PTT_GAMEPAD_BUTTONS",
    "VK_CODES",
    "XINPUT_BUTTONS",
    "resolve_vk_code",
    "resolve_xinput_button",
    "PTTKeyMonitor",
    "VADConfig",
    "EnergySileroVAD",
    # Streaming ASR
    "StreamingASRStream",
    "StreamingASRBackend",
    "SherpaOnnxStreamingASR",
    "SenseVoiceOfflineASR",
    "MockASRBackend",
    # Gemini Live transport interface
    "LiveTransportConfig",
    "LiveAudioEvent",
    "LiveAudioTransport",
    # Streaming voice input
    "VoiceInputConfig",
    "VoiceUtteranceEvent",
    "StreamingVoiceInput",
    # TTS & output
    "VoiceProfile",
    "DEFAULT_CATGIRL_PROFILES",
    "SynthesizedAudio",
    "TTSBackend",
    "EdgeTTSBackend",
    "SherpaKokoroTTSBackend",
    "Qwen3TTSBackend",
    "MockTTSBackend",
    "AudioPlayer",
    "WinMMWaveOutPlayer",
    "MultiDeviceAudioPlayer",
    "SoundDevicePlayer",
    "NullAudioPlayer",
    "VoiceOutput",
    # Blackboard integration
    "VoiceIOBridge",
    "attach_to_blackboard",
]

# ------------------------------------------------------------------ Helpers --

_PUNCT_RE = re.compile(r"[\s,，.。!！?？~～、;；:：'\"‘’“”()（）\[\]【】]+")


def normalize_transcript_for_dedup(text: str) -> str:
    """Normalize transcript text for partial-vs-final deduplication."""
    cleaned = _PUNCT_RE.sub("", str(text or "").strip().lower())
    return cleaned


def pcm16_bytes_to_float32_list(pcm_bytes: bytes) -> list[float]:
    n = len(pcm_bytes) // 2
    if n <= 0:
        return []
    samples = struct.unpack(f"<{n}h", pcm_bytes[: n * 2])
    inv = 1.0 / PCM16_MAX
    return [s * inv for s in samples]


def float32_to_pcm16_bytes(samples: Iterable[float]) -> bytes:
    ints: list[int] = []
    for x in samples:
        v = int(max(-1.0, min(1.0, float(x))) * 32767.0)
        ints.append(v)
    return struct.pack(f"<{len(ints)}h", *ints)


def clamp_voice_volume(volume: float) -> float:
    """Clamp TTS output volume multiplier to [0.0, 2.0] (0=mute, 1.0=100%, 2.0=200%)."""
    try:
        v = float(volume)
    except (TypeError, ValueError):
        return 1.0
    if not math.isfinite(v):
        return 1.0
    return round(max(0.0, min(2.0, v)), 3)


def parse_voice_volume_spec(spec: Any, current: float = 1.0) -> float | None:
    """Resolve an absolute/percentage/relative volume request into a [0.0, 2.0] multiplier."""
    if spec is None or isinstance(spec, bool):
        return None
    cur = clamp_voice_volume(current)
    if isinstance(spec, (int, float)):
        val = float(spec)
        if not math.isfinite(val):
            return None
        if 2.0 < val <= 200.0:
            val = val / 100.0
        return clamp_voice_volume(val)
    if isinstance(spec, str):
        s = spec.strip().lower()
        if not s:
            return None
        if s.endswith("%"):
            try:
                return clamp_voice_volume(float(s[:-1].strip()) / 100.0)
            except ValueError:
                return None
        if s in ("mute", "silent", "off", "静音", "闭嘴"):
            return 0.0
        if s in ("normal", "default", "reset", "正常", "默认", "恢复"):
            return 1.0
        if s in ("up", "louder", "higher", "increase", "大声", "调大", "大点"):
            return clamp_voice_volume(cur + 0.3)
        if s in ("down", "quieter", "lower", "softer", "decrease", "小声", "调小", "小点", "轻声"):
            return clamp_voice_volume(max(0.15, cur - 0.3))
        try:
            val = float(s)
            if 2.0 < val <= 200.0:
                val = val / 100.0
            return clamp_voice_volume(val)
        except ValueError:
            return None
    return None


def scale_pcm16_volume(pcm: bytes, volume: float) -> bytes:
    """Scale signed 16-bit little-endian PCM bytes by volume in [0.0, 2.0] with hard clipping."""
    vol = clamp_voice_volume(volume)
    if not pcm or abs(vol - 1.0) < 1e-4:
        return pcm
    usable = len(pcm) - (len(pcm) % 2)
    if usable <= 0:
        return pcm
    if vol <= 0.0:
        return b"\x00" * usable + pcm[usable:]
    samples = array.array("h")
    samples.frombytes(pcm[:usable])
    if sys.byteorder != "little":
        samples.byteswap()
    for i, s in enumerate(samples):
        scaled = int(round(s * vol))
        if scaled > 32767:
            scaled = 32767
        elif scaled < -32768:
            scaled = -32768
        samples[i] = scaled
    if sys.byteorder != "little":
        samples.byteswap()
    out = samples.tobytes()
    return out if usable == len(pcm) else (out + pcm[usable:])


def pcm16_to_wav_bytes(pcm_bytes: bytes, sample_rate: int = 24000, channels: int = 1) -> bytes:
    buf = io.BytesIO()
    with wave.open(buf, "wb") as wf:
        wf.setnchannels(channels)
        wf.setsampwidth(2)
        wf.setframerate(sample_rate)
        wf.writeframes(pcm_bytes)
    return buf.getvalue()


def wav_bytes_to_pcm16(wav_bytes: bytes) -> tuple[bytes, int, int]:
    """Extract (pcm16_bytes, sample_rate, channels) from WAV bytes."""
    with wave.open(io.BytesIO(wav_bytes), "rb") as wf:
        if wf.getsampwidth() != 2:
            raise ValueError(f"Expected 16-bit WAV, got {wf.getsampwidth() * 8}-bit")
        sr = wf.getframerate()
        ch = wf.getnchannels()
        pcm = wf.readframes(wf.getnframes())
        return pcm, sr, ch


def decode_audio_to_pcm16(
    audio_bytes: bytes,
    audio_format: str,
    target_sample_rate: int = 24000,
    target_channels: int = 1,
) -> tuple[bytes, int, int]:
    """Decode wav/pcm16/mp3 audio bytes to 16-bit signed PCM."""
    fmt = audio_format.lower().strip(".")
    if fmt == "pcm16":
        return audio_bytes, target_sample_rate, target_channels
    if fmt == "wav":
        return wav_bytes_to_pcm16(audio_bytes)
    if fmt in ("mp3", "ogg", "flac", "m4a", "opus"):
        creationflags = 0x08000000 if os.name == "nt" else 0  # CREATE_NO_WINDOW
        proc = subprocess.run(
            [
                "ffmpeg",
                "-hide_banner",
                "-loglevel",
                "error",
                "-i",
                "pipe:0",
                "-f",
                "s16le",
                "-acodec",
                "pcm_s16le",
                "-ar",
                str(int(target_sample_rate)),
                "-ac",
                str(int(target_channels)),
                "pipe:1",
            ],
            input=audio_bytes,
            capture_output=True,
            creationflags=creationflags,
            check=False,
        )
        if proc.returncode != 0 or not proc.stdout:
            err = proc.stderr.decode("utf-8", errors="replace").strip()
            raise RuntimeError(f"ffmpeg decode failed for format={fmt}: {err or proc.returncode}")
        return proc.stdout, int(target_sample_rate), int(target_channels)
    raise ValueError(f"Unsupported audio format: {audio_format}")


def probe_audio_duration_sec(audio_bytes: bytes, audio_format: str, sample_rate: int = 24000, channels: int = 1) -> float:
    """Compute exact duration in seconds for wav/pcm16 or decoded mp3."""
    fmt = audio_format.lower().strip(".")
    if fmt == "pcm16":
        denom = max(1, sample_rate * channels * 2)
        return round(len(audio_bytes) / denom, 4)
    if fmt == "wav":
        with wave.open(io.BytesIO(audio_bytes), "rb") as wf:
            return round(wf.getnframes() / max(1, wf.getframerate()), 4)
    try:
        pcm, sr, ch = decode_audio_to_pcm16(audio_bytes, fmt, target_sample_rate=sample_rate, target_channels=channels)
        return round(len(pcm) / max(1, sr * ch * 2), 4)
    except Exception:
        # Fallback estimate for 48 kbps edge-tts mp3 (~6000 B/s)
        return round(len(audio_bytes) / 6000.0, 4)


# ------------------------------------------- Win32 Audio Device Routing -----


@dataclass
class AudioDeviceInfo:
    index: int
    name: str
    direction: Literal["input", "output"]
    channels: int = 1
    is_virtual: bool = False
    virtual_vendor: str | None = None

    def to_dict(self) -> dict[str, Any]:
        return {
            "index": self.index,
            "name": self.name,
            "direction": self.direction,
            "channels": self.channels,
            "is_virtual": self.is_virtual,
            "virtual_vendor": self.virtual_vendor,
        }


class _WAVEINCAPSW(ctypes.Structure):
    _fields_ = [
        ("wMid", ctypes.c_uint16),
        ("wPid", ctypes.c_uint16),
        ("vDriverVersion", ctypes.c_uint32),
        ("szPname", ctypes.c_wchar * 32),
        ("dwFormats", ctypes.c_uint32),
        ("wChannels", ctypes.c_uint16),
        ("wReserved1", ctypes.c_uint16),
    ]


class _WAVEOUTCAPSW(ctypes.Structure):
    _fields_ = [
        ("wMid", ctypes.c_uint16),
        ("wPid", ctypes.c_uint16),
        ("vDriverVersion", ctypes.c_uint32),
        ("szPname", ctypes.c_wchar * 32),
        ("dwFormats", ctypes.c_uint32),
        ("wChannels", ctypes.c_uint16),
        ("wReserved1", ctypes.c_uint16),
        ("dwSupport", ctypes.c_uint32),
    ]


class _WAVEFORMATEX_IN(ctypes.Structure):
    _fields_ = [
        ("wFormatTag", ctypes.c_uint16),
        ("nChannels", ctypes.c_uint16),
        ("nSamplesPerSec", ctypes.c_uint32),
        ("nAvgBytesPerSec", ctypes.c_uint32),
        ("nBlockAlign", ctypes.c_uint16),
        ("wBitsPerSample", ctypes.c_uint16),
        ("cbSize", ctypes.c_uint16),
    ]


class _WAVEHDR_IN(ctypes.Structure):
    _fields_ = [
        ("lpData", ctypes.c_void_p),
        ("dwBufferLength", ctypes.c_uint32),
        ("dwBytesRecorded", ctypes.c_uint32),
        ("dwUser", ctypes.c_size_t),
        ("dwFlags", ctypes.c_uint32),
        ("dwLoops", ctypes.c_uint32),
        ("lpNext", ctypes.c_void_p),
        ("reserved", ctypes.c_size_t),
    ]


def detect_virtual_audio_vendor(name: str) -> str | None:
    """Identify common virtual audio cables (VB-CABLE, VoiceMeeter, VAC, etc.) by device name."""
    low = str(name or "").lower()
    if "voicemeeter" in low:
        return "VoiceMeeter"
    if "vb-audio" in low or "vb-cable" in low or "cable input" in low or "cable output" in low or "cable-a" in low or "cable-b" in low:
        return "VB-CABLE"
    if "virtual audio cable" in low or "line 1 (virtual" in low:
        return "VAC"
    if "virtual" in low or "blackhole" in low or "steam streaming" in low:
        return "VirtualAudio"
    return None


def list_audio_devices(
    direction: Literal["all", "input", "output"] = "all",
) -> dict[str, list[AudioDeviceInfo]]:
    """Enumerate Windows audio input/output devices via Win32 winmm.dll (zero external deps).

    Automatically flags VB-CABLE / VoiceMeeter / virtual audio cables so users can route
    TTS to headphones + virtual cable while keeping StreamingVoiceInput pinned to a physical mic.
    """
    inputs: list[AudioDeviceInfo] = []
    outputs: list[AudioDeviceInfo] = []
    if os.name != "nt":
        return {"inputs": inputs, "outputs": outputs}

    winmm = ctypes.windll.winmm
    if direction in ("all", "input"):
        n_in = int(winmm.waveInGetNumDevs())
        for idx in range(n_in):
            caps = _WAVEINCAPSW()
            if int(winmm.waveInGetDevCapsW(ctypes.c_uint32(idx), ctypes.byref(caps), ctypes.sizeof(_WAVEINCAPSW))) == 0:
                name = str(caps.szPname).rstrip("\x00").strip()
                vendor = detect_virtual_audio_vendor(name)
                inputs.append(
                    AudioDeviceInfo(
                        index=idx,
                        name=name,
                        direction="input",
                        channels=int(caps.wChannels or 1),
                        is_virtual=vendor is not None,
                        virtual_vendor=vendor,
                    )
                )

    if direction in ("all", "output"):
        n_out = int(winmm.waveOutGetNumDevs())
        for idx in range(n_out):
            caps = _WAVEOUTCAPSW()
            if int(winmm.waveOutGetDevCapsW(ctypes.c_uint32(idx), ctypes.byref(caps), ctypes.sizeof(_WAVEOUTCAPSW))) == 0:
                name = str(caps.szPname).rstrip("\x00").strip()
                vendor = detect_virtual_audio_vendor(name)
                outputs.append(
                    AudioDeviceInfo(
                        index=idx,
                        name=name,
                        direction="output",
                        channels=int(caps.wChannels or 2),
                        is_virtual=vendor is not None,
                        virtual_vendor=vendor,
                    )
                )

    return {"inputs": inputs, "outputs": outputs}


def resolve_audio_device_id(
    spec: str | int | None,
    direction: Literal["input", "output"],
    devices: list[AudioDeviceInfo] | None = None,
) -> int:
    """Resolve a device spec (None/'default'/-1, integer index, or case-insensitive name substring) to winmm device ID."""
    if spec is None:
        return _WAVE_MAPPER
    if isinstance(spec, int):
        return _WAVE_MAPPER if spec < 0 else int(spec)
    raw = str(spec).strip()
    if not raw or raw.lower() == "default":
        return _WAVE_MAPPER
    if raw.isdigit():
        return int(raw)

    pool = devices
    if pool is None:
        listed = list_audio_devices(direction)
        pool = listed["inputs"] if direction == "input" else listed["outputs"]

    needle = raw.lower()
    for dev in pool:
        if dev.name.lower() == needle:
            return dev.index
    for dev in pool:
        if needle in dev.name.lower():
            return dev.index
    raise ValueError(f"Audio {direction} device not found matching {spec!r}")


def _iter_winmm_device_mic_chunks(
    device_id: int,
    sample_rate: int = 16000,
    chunk_ms: int = 50,
    stop_event: threading.Event | None = None,
) -> Iterable[bytes]:
    """Yield 16-bit mono PCM chunks from a specific Win32 winmm waveIn device ID."""
    if os.name != "nt":
        raise RuntimeError("winmm microphone capture is only supported on Windows")
    winmm = ctypes.windll.winmm
    wfx = _WAVEFORMATEX_IN(
        wFormatTag=_WAVE_FORMAT_PCM,
        nChannels=1,
        nSamplesPerSec=sample_rate,
        nAvgBytesPerSec=sample_rate * 2,
        nBlockAlign=2,
        wBitsPerSample=16,
        cbSize=0,
    )
    hwi = ctypes.c_void_p()
    rc = winmm.waveInOpen(ctypes.byref(hwi), ctypes.c_uint32(device_id), ctypes.byref(wfx), 0, 0, 0)
    if rc != 0:
        raise RuntimeError(f"waveInOpen(device_id={device_id}) failed with MMRESULT={rc}")

    buf_bytes = max(320, int(sample_rate * chunk_ms / 1000) * 2)
    n_bufs = 4
    raw_bufs = [ctypes.create_string_buffer(buf_bytes) for _ in range(n_bufs)]
    headers: list[tuple[Any, _WAVEHDR_IN]] = []
    for buf in raw_bufs:
        hdr = _WAVEHDR_IN(lpData=ctypes.cast(buf, ctypes.c_void_p), dwBufferLength=buf_bytes)
        winmm.waveInPrepareHeader(hwi, ctypes.byref(hdr), ctypes.sizeof(_WAVEHDR_IN))
        winmm.waveInAddBuffer(hwi, ctypes.byref(hdr), ctypes.sizeof(_WAVEHDR_IN))
        headers.append((buf, hdr))

    try:
        winmm.waveInStart(hwi)
        idx = 0
        while not (stop_event and stop_event.is_set()):
            buf, hdr = headers[idx]
            if hdr.dwFlags & _WHDR_DONE:
                recorded = int(hdr.dwBytesRecorded)
                chunk = buf.raw[:recorded] if recorded > 0 else b""
                hdr.dwFlags &= ~_WHDR_DONE
                hdr.dwBytesRecorded = 0
                winmm.waveInAddBuffer(hwi, ctypes.byref(hdr), ctypes.sizeof(_WAVEHDR_IN))
                idx = (idx + 1) % n_bufs
                if chunk:
                    yield chunk
            else:
                time.sleep(0.01)
    finally:
        winmm.waveInReset(hwi)
        for _buf, hdr in headers:
            winmm.waveInUnprepareHeader(hwi, ctypes.byref(hdr), ctypes.sizeof(_WAVEHDR_IN))
        winmm.waveInClose(hwi)


# ----------------------------------------------------------- Mic Capture ----


def iter_sounddevice_mic_chunks(
    sample_rate: int = 16000,
    chunk_ms: int = 50,
    stop_event: threading.Event | None = None,
    device: int | str | None = None,
) -> Iterable[bytes]:
    """Optional microphone capture using sounddevice if installed."""
    import sounddevice as sd  # type: ignore[import-not-found]

    frames_per_chunk = max(160, int(sample_rate * chunk_ms / 1000))
    q: queue.Queue[bytes] = queue.Queue(maxsize=64)

    def _callback(indata: Any, frames: int, time_info: Any, status: Any) -> None:
        raw = bytes(indata)
        try:
            q.put_nowait(raw)
        except queue.Full:
            try:
                q.get_nowait()
                q.put_nowait(raw)
            except queue.Empty:
                pass

    with sd.RawInputStream(
        samplerate=sample_rate,
        blocksize=frames_per_chunk,
        device=device,
        channels=1,
        dtype="int16",
        callback=_callback,
    ):
        while not (stop_event and stop_event.is_set()):
            try:
                yield q.get(timeout=0.05)
            except queue.Empty:
                continue


def iter_mic_chunks(
    sample_rate: int = 16000,
    chunk_ms: int = 50,
    stop_event: threading.Event | None = None,
    prefer_sounddevice: bool = False,
    input_device: str | int | None = None,
) -> Iterable[bytes]:
    """Yield 16kHz mono PCM16 chunks from sounddevice (if preferred & available) or Win32 winmm."""
    if prefer_sounddevice:
        try:
            dev_arg = None if (input_device is None or str(input_device).lower() == "default") else input_device
            yield from iter_sounddevice_mic_chunks(
                sample_rate=sample_rate, chunk_ms=chunk_ms, stop_event=stop_event, device=dev_arg
            )
            return
        except ImportError:
            pass
    device_id = resolve_audio_device_id(input_device, "input")
    if device_id == _WAVE_MAPPER:
        yield from iter_winmm_mic_chunks(
            sample_rate=sample_rate, chunk_ms=chunk_ms, stop_event=stop_event
        )
    else:
        yield from _iter_winmm_device_mic_chunks(
            device_id=device_id, sample_rate=sample_rate, chunk_ms=chunk_ms, stop_event=stop_event
        )


# -------------------------------------------------------- PTT Key Monitor ---

VK_CODES: dict[str, int] = {
    "MBUTTON": 0x04,
    "XBUTTON1": 0x05,
    "XBUTTON2": 0x06,
    "MOUSE4": 0x05,
    "MOUSE5": 0x06,
    "TAB": 0x09,
    "CAPSLOCK": 0x14,
    "CAPS": 0x14,
    "SPACE": 0x20,
    "LSHIFT": 0xA0,
    "RSHIFT": 0xA1,
    "LCTRL": 0xA2,
    "RCTRL": 0xA3,
    "LALT": 0xA4,
    "ALT": 0xA4,
    "RALT": 0xA5,
    "LMENU": 0xA4,
    "RMENU": 0xA5,
    "TILDE": 0xC0,
    "OEM_3": 0xC0,
}
for _c in range(ord("A"), ord("Z") + 1):
    VK_CODES[chr(_c)] = _c
for _d in range(ord("0"), ord("9") + 1):
    VK_CODES[chr(_d)] = _d
for _f in range(1, 25):
    VK_CODES[f"F{_f}"] = 0x6F + _f

# Win32 XInput gamepad button bitmasks (XINPUT_GAMEPAD wButtons)
XINPUT_BUTTONS: dict[str, int] = {
    "DPAD_UP": 0x0001,
    "DPAD_DOWN": 0x0002,
    "DPAD_LEFT": 0x0004,
    "DPAD_RIGHT": 0x0008,
    "START": 0x0010,
    "BACK": 0x0020,
    "SELECT": 0x0020,
    "VIEW": 0x0020,
    "LEFT_THUMB": 0x0040,
    "L3": 0x0040,
    "LS": 0x0040,
    "RIGHT_THUMB": 0x0080,
    "R3": 0x0080,
    "RS": 0x0080,
    "LEFT_SHOULDER": 0x0100,
    "LB": 0x0100,
    "RIGHT_SHOULDER": 0x0200,
    "RB": 0x0200,
    "A": 0x1000,
    "B": 0x2000,
    "X": 0x4000,
    "Y": 0x8000,
}


class _XINPUT_GAMEPAD(ctypes.Structure):
    _fields_ = [
        ("wButtons", ctypes.c_uint16),
        ("bLeftTrigger", ctypes.c_uint8),
        ("bRightTrigger", ctypes.c_uint8),
        ("sThumbLX", ctypes.c_int16),
        ("sThumbLY", ctypes.c_int16),
        ("sThumbRX", ctypes.c_int16),
        ("sThumbRY", ctypes.c_int16),
    ]


class _XINPUT_STATE(ctypes.Structure):
    _fields_ = [
        ("dwPacketNumber", ctypes.c_uint32),
        ("Gamepad", _XINPUT_GAMEPAD),
    ]


def _load_xinput_dll() -> Any | None:
    if os.name != "nt":
        return None
    for dll_name in ("xinput1_4.dll", "xinput1_3.dll", "xinput9_1_0.dll"):
        try:
            return ctypes.windll.LoadLibrary(dll_name)
        except OSError:
            continue
    return None


def resolve_vk_code(key: str | int) -> int:
    """Resolve a key name (e.g. 'V', 'F13', 'F20', 'RALT', 'XBUTTON1') or integer VK code."""
    if isinstance(key, int):
        return key
    norm = str(key or "V").strip().upper().replace("-", "").replace("_", "")
    if norm in VK_CODES:
        return VK_CODES[norm]
    raw_upper = str(key or "V").strip().upper()
    if raw_upper in VK_CODES:
        return VK_CODES[raw_upper]
    raise ValueError(f"Unknown PTT key name: {key!r}")


def resolve_xinput_button(button: str | int) -> int:
    """Resolve a gamepad XInput button name ('R3'/'RIGHT_THUMB', 'L3', 'BACK', 'DPAD_RIGHT') or bitmask."""
    if isinstance(button, int):
        return button
    raw_upper = str(button or "").strip().upper().replace("-", "_")
    if raw_upper in XINPUT_BUTTONS:
        return XINPUT_BUTTONS[raw_upper]
    compact = raw_upper.replace("_", "")
    for name, mask in XINPUT_BUTTONS.items():
        if name.replace("_", "") == compact:
            return mask
    raise ValueError(f"Unknown XInput button name: {button!r}")


DEFAULT_PTT_KEYS: tuple[str, ...] = ("V",)
DEFAULT_PTT_GAMEPAD_BUTTONS: tuple[str, ...] = ("DPAD_DOWN",)


class PTTKeyMonitor:
    """Non-blocking dual-channel PTT monitor (zero admin, zero external deps, no input hook):

    1. Keyboard / back-paddle channel via Win32 user32.GetAsyncKeyState:
       Defaults to listening on 'V' (also supports F13-F24, XBUTTON1/XBUTTON2, RALT, etc.
       when explicitly configured).
    2. Native gamepad channel via Win32 xinput1_4.dll / xinput1_3.dll XInputGetState:
       Defaults to DPAD_DOWN (0x0002) enabled across controllers 0..3; also supports
       R3 (0x0080), L3 (0x0040), BACK (0x0020), DPAD_RIGHT (0x0008), etc.
    """

    def __init__(
        self,
        key: str | int | None = None,
        *,
        keys: Iterable[str | int] | None = None,
        gamepad_buttons: Iterable[str | int] | None = DEFAULT_PTT_GAMEPAD_BUTTONS,
        xinput_user_index: int | None = None,
        key_state_fn: Callable[[int], bool] | None = None,
        xinput_state_fn: Callable[[int], int | None] | None = None,
    ):
        if keys is not None:
            raw_keys = list(keys)
        elif key is not None:
            raw_keys = [key]
        else:
            raw_keys = list(DEFAULT_PTT_KEYS)

        self.vk_codes: tuple[int, ...] = tuple(resolve_vk_code(k) for k in raw_keys)
        self.key_names: tuple[str, ...] = tuple(
            str(k).upper() if isinstance(k, str) else f"VK_{k}" for k in raw_keys
        )
        # Backward-compatible single-key attributes
        self.vk_code: int = self.vk_codes[0] if self.vk_codes else 0
        self.key_name: str = self.key_names[0] if self.key_names else ""

        raw_btns = list(gamepad_buttons) if gamepad_buttons is not None else []
        self.gamepad_masks: tuple[int, ...] = tuple(resolve_xinput_button(b) for b in raw_btns)
        self.gamepad_button_names: tuple[str, ...] = tuple(
            str(b).upper() if isinstance(b, str) else f"0x{b:04X}" for b in raw_btns
        )
        self.gamepad_combined_mask: int = 0
        for m in self.gamepad_masks:
            self.gamepad_combined_mask |= m
        self.xinput_user_index = xinput_user_index

        self._key_state_fn = key_state_fn
        self._xinput_state_fn = xinput_state_fn
        self._user32 = ctypes.windll.user32 if (key_state_fn is None and os.name == "nt") else None
        if self._user32 is not None:
            try:
                self._user32.GetAsyncKeyState.argtypes = [ctypes.c_int]
                self._user32.GetAsyncKeyState.restype = ctypes.c_short
            except Exception:
                pass
        self._xinput = (
            _load_xinput_dll()
            if (xinput_state_fn is None and self.gamepad_combined_mask != 0 and os.name == "nt")
            else None
        )
        self.last_trigger_channel: str | None = None
        self.last_trigger_button: str | None = None

    def _is_vk_pressed(self, vk: int) -> bool:
        if self._key_state_fn is not None:
            return bool(self._key_state_fn(vk))
        if self._user32 is None:
            return False
        return bool(int(self._user32.GetAsyncKeyState(vk)) & 0x8000)

    def _read_xinput_buttons(self, user_idx: int) -> int | None:
        if self._xinput_state_fn is not None:
            return self._xinput_state_fn(user_idx)
        if self._xinput is None:
            return None
        state = _XINPUT_STATE()
        rc = int(self._xinput.XInputGetState(ctypes.c_uint32(user_idx), ctypes.byref(state)))
        if rc != 0:
            return None
        return int(state.Gamepad.wButtons)

    def poll_channel(self) -> str | None:
        """Return which channel is currently held ('keyboard:<name>' or 'xinput:pad<idx>'), or None."""
        for name, vk in zip(self.key_names, self.vk_codes):
            if self._is_vk_pressed(vk):
                self.last_trigger_channel = f"keyboard:{name}"
                self.last_trigger_button = name
                return self.last_trigger_channel

        if self.gamepad_combined_mask != 0:
            indices = (self.xinput_user_index,) if self.xinput_user_index is not None else (0, 1, 2, 3)
            for idx in indices:
                buttons = self._read_xinput_buttons(idx)
                if buttons is not None and (buttons & self.gamepad_combined_mask):
                    matched_btn: str | None = None
                    for bname, bmask in zip(self.gamepad_button_names, self.gamepad_masks):
                        if buttons & bmask:
                            matched_btn = bname
                            break
                    self.last_trigger_channel = f"xinput:pad{idx}"
                    self.last_trigger_button = matched_btn or f"0x{buttons:04X}"
                    return self.last_trigger_channel
        return None

    def poll_channel_detail(self) -> tuple[str, str] | None:
        """Return (channel, button_name) if a PTT channel is currently held, or None."""
        ch = self.poll_channel()
        if ch is None:
            return None
        return ch, (self.last_trigger_button or ch)

    def is_pressed(self) -> bool:
        return self.poll_channel() is not None


# --------------------------------------------------- dBFS + Silero VAD ------


@dataclass
class VADConfig:
    sample_rate: int = 16000
    threshold_db: float = -35.0
    silero_model_path: str | Path | None = None
    silero_threshold: float = 0.5
    silero_min_silence_duration: float = 0.25
    silero_min_speech_duration: float = 0.1
    silero_window_size: int = 512
    num_threads: int = 1


class EnergySileroVAD:
    """Two-stage voice activity detector: dBFS energy threshold + optional Silero VAD."""

    def __init__(
        self,
        config: VADConfig | None = None,
        vad_fn: Callable[[bytes, int], bool] | None = None,
    ):
        self.cfg = config or VADConfig()
        self._vad_fn = vad_fn
        self._silero: Any = None
        self._silero_enabled: bool = False
        self._init_silero()

    def _init_silero(self) -> None:
        if self._vad_fn is not None or not self.cfg.silero_model_path:
            return
        model_path = Path(self.cfg.silero_model_path)
        if not model_path.is_file():
            return
        try:
            import sherpa_onnx  # type: ignore[import-not-found]

            vad_cfg = sherpa_onnx.VadModelConfig()
            vad_cfg.silero_vad.model = str(model_path)
            vad_cfg.silero_vad.threshold = float(self.cfg.silero_threshold)
            vad_cfg.silero_vad.min_silence_duration = float(self.cfg.silero_min_silence_duration)
            vad_cfg.silero_vad.min_speech_duration = float(self.cfg.silero_min_speech_duration)
            vad_cfg.silero_vad.window_size = int(self.cfg.silero_window_size)
            vad_cfg.sample_rate = int(self.cfg.sample_rate)
            vad_cfg.num_threads = int(self.cfg.num_threads)
            self._silero = sherpa_onnx.VoiceActivityDetector(vad_cfg, buffer_size_in_seconds=30.0)
            self._silero_enabled = True
        except Exception:
            self._silero = None
            self._silero_enabled = False

    @property
    def uses_silero(self) -> bool:
        return self._silero_enabled or (self._vad_fn is not None)

    def reset(self) -> None:
        if self._silero is not None:
            try:
                self._silero.reset()
            except Exception:
                pass

    def evaluate(
        self,
        pcm_bytes: bytes,
        threshold_db_override: float | None = None,
    ) -> tuple[bool, float, float, bool]:
        """Return (is_speech, rms_db, peak_db, vad_passed)."""
        rms_db, peak_db = pcm16_levels_db(pcm_bytes)
        thresh = self.cfg.threshold_db if threshold_db_override is None else float(threshold_db_override)
        energy_ok = rms_db >= thresh
        if not energy_ok:
            # Feed silent chunk to Silero if enabled so internal window stays synced
            if self._silero is not None:
                self._feed_silero(pcm_bytes)
            return False, rms_db, peak_db, False

        if self._vad_fn is not None:
            vad_ok = bool(self._vad_fn(pcm_bytes, self.cfg.sample_rate))
            return vad_ok, rms_db, peak_db, vad_ok

        if self._silero is not None:
            vad_ok = self._feed_silero(pcm_bytes)
            return vad_ok, rms_db, peak_db, vad_ok

        return True, rms_db, peak_db, True

    def _feed_silero(self, pcm_bytes: bytes) -> bool:
        samples = pcm16_bytes_to_float32_list(pcm_bytes)
        if not samples:
            return False
        self._silero.accept_waveform(samples)
        is_speech = bool(self._silero.is_speech_detected())
        # Drain completed segments to avoid unbounded buffer growth
        while not self._silero.empty():
            self._silero.pop()
        return is_speech


# ------------------------------------------------------ Streaming ASR -------


class StreamingASRStream(abc.ABC):
    """Per-utterance streaming ASR state."""

    @abc.abstractmethod
    def accept_pcm16(self, pcm_bytes: bytes, sample_rate: int = 16000) -> None:
        """Feed incremental 16-bit mono PCM bytes."""

    @abc.abstractmethod
    def decode_partial(self) -> str:
        """Return current incremental hypothesis without ending the stream."""

    @abc.abstractmethod
    def finalize(self) -> str:
        """Flush trailing audio and return the final transcript."""

    def reset(self) -> None:
        """Optional reset hook."""


class StreamingASRBackend(abc.ABC):
    """Abstract streaming/chunked ASR engine."""

    name: str = "asr"

    @abc.abstractmethod
    def create_stream(self) -> StreamingASRStream:
        """Create a fresh per-utterance stream."""

    def is_available(self) -> bool:
        return True

    def close(self) -> None:
        pass


class _SherpaOnlineStream(StreamingASRStream):
    def __init__(self, recognizer: Any):
        self._rec = recognizer
        self._stream = recognizer.create_stream()

    def accept_pcm16(self, pcm_bytes: bytes, sample_rate: int = 16000) -> None:
        samples = pcm16_bytes_to_float32_list(pcm_bytes)
        if samples:
            self._stream.accept_waveform(sample_rate, samples)

    def _decode(self) -> str:
        while self._rec.is_ready(self._stream):
            self._rec.decode_stream(self._stream)
        res = self._rec.get_result(self._stream)
        if isinstance(res, str):
            return res.strip()
        return str(getattr(res, "text", "") or "").strip()

    def decode_partial(self) -> str:
        return self._decode()

    def finalize(self) -> str:
        # Append 300ms tail silence so Zipformer/Paraformer emits final tokens cleanly
        self._stream.accept_waveform(16000, [0.0] * 4800)
        self._stream.input_finished()
        return self._decode()


class SherpaOnnxStreamingASR(StreamingASRBackend):
    """True streaming bilingual ASR using sherpa-onnx OnlineRecognizer (Zipformer / Paraformer, 0 VRAM)."""

    name = "sherpa_onnx_streaming"

    def __init__(
        self,
        tokens: str | Path,
        encoder: str | Path,
        decoder: str | Path,
        joiner: str | Path | None = None,
        model_type: Literal["transducer", "paraformer"] = "transducer",
        num_threads: int = 2,
        provider: str = "cpu",
        decoding_method: str = "greedy_search",
        sample_rate: int = 16000,
    ):
        self.tokens = str(tokens)
        self.encoder = str(encoder)
        self.decoder = str(decoder)
        self.joiner = str(joiner) if joiner else None
        self.model_type = model_type
        self.num_threads = num_threads
        self.provider = provider
        self.decoding_method = decoding_method
        self.sample_rate = sample_rate
        self._recognizer: Any = None

    def _ensure_recognizer(self) -> Any:
        if self._recognizer is not None:
            return self._recognizer
        import sherpa_onnx  # type: ignore[import-not-found]

        if self.model_type == "paraformer":
            self._recognizer = sherpa_onnx.OnlineRecognizer.from_paraformer(
                tokens=self.tokens,
                encoder=self.encoder,
                decoder=self.decoder,
                num_threads=self.num_threads,
                sample_rate=self.sample_rate,
                provider=self.provider,
                decoding_method=self.decoding_method,
            )
        else:
            if not self.joiner:
                raise ValueError("joiner path is required for transducer/Zipformer streaming ASR")
            self._recognizer = sherpa_onnx.OnlineRecognizer.from_transducer(
                tokens=self.tokens,
                encoder=self.encoder,
                decoder=self.decoder,
                joiner=self.joiner,
                num_threads=self.num_threads,
                sample_rate=self.sample_rate,
                provider=self.provider,
                decoding_method=self.decoding_method,
            )
        return self._recognizer

    def is_available(self) -> bool:
        try:
            import sherpa_onnx  # noqa: F401
        except ImportError:
            return False
        paths = [Path(self.tokens), Path(self.encoder), Path(self.decoder)]
        if self.model_type == "transducer":
            if not self.joiner:
                return False
            paths.append(Path(self.joiner))
        return all(p.is_file() for p in paths)

    def create_stream(self) -> StreamingASRStream:
        return _SherpaOnlineStream(self._ensure_recognizer())


class _SenseVoiceStream(StreamingASRStream):
    def __init__(
        self,
        recognizer: Any,
        enable_window_partial: bool = True,
        min_speech_rms_db: float = -55.0,
        min_speech_peak_db: float = -42.0,
    ):
        self._rec = recognizer
        self._enable_window_partial = enable_window_partial
        self._min_speech_rms_db = float(min_speech_rms_db)
        self._min_speech_peak_db = float(min_speech_peak_db)
        self._chunks: list[bytes] = []
        self._sr: int = 16000
        self._last_decoded_bytes: int = 0
        self._last_text: str = ""

    def accept_pcm16(self, pcm_bytes: bytes, sample_rate: int = 16000) -> None:
        self._sr = sample_rate
        if pcm_bytes:
            self._chunks.append(pcm_bytes)

    def _run_offline(self) -> str:
        pcm = b"".join(self._chunks)
        if len(pcm) < 320:
            return ""
        # Guard against SenseVoice hallucinating "Yeah." on silent/floor-noise PTT taps.
        rms_db, peak_db = pcm16_levels_db(pcm)
        if rms_db < self._min_speech_rms_db and peak_db < self._min_speech_peak_db:
            self._last_decoded_bytes = len(pcm)
            self._last_text = ""
            return ""
        samples = pcm16_bytes_to_float32_list(pcm)
        stream = self._rec.create_stream()
        stream.accept_waveform(self._sr, samples)
        self._rec.decode_stream(stream)
        text = str(getattr(stream.result, "text", "") or "").strip()
        self._last_decoded_bytes = len(pcm)
        self._last_text = text
        return text

    def decode_partial(self) -> str:
        if not self._enable_window_partial:
            return ""
        total_bytes = sum(len(c) for c in self._chunks)
        if total_bytes <= self._last_decoded_bytes:
            return self._last_text
        return self._run_offline()

    def finalize(self) -> str:
        return self._run_offline()


class SenseVoiceOfflineASR(StreamingASRBackend):
    """Offline/chunked multilingual ASR using sherpa-onnx SenseVoice-Small (0 VRAM CPU)."""

    name = "sensevoice_small"

    def __init__(
        self,
        model: str | Path,
        tokens: str | Path,
        language: str | None = None,
        use_itn: bool = True,
        num_threads: int = 2,
        provider: str = "cpu",
        enable_window_partial: bool = True,
        min_speech_rms_db: float = -55.0,
        min_speech_peak_db: float = -42.0,
    ):
        self.model = str(model)
        self.tokens = str(tokens)
        raw_lang = language if language is not None else os.environ.get("H2T_ASR_LANGUAGE", "auto")
        self.language = str(raw_lang or "auto").strip() or "auto"
        self.use_itn = use_itn
        self.num_threads = num_threads
        self.provider = provider
        self.enable_window_partial = enable_window_partial
        self.min_speech_rms_db = float(min_speech_rms_db)
        self.min_speech_peak_db = float(min_speech_peak_db)
        self._recognizer: Any = None

    def _ensure_recognizer(self) -> Any:
        if self._recognizer is not None:
            return self._recognizer
        import sherpa_onnx  # type: ignore[import-not-found]

        self._recognizer = sherpa_onnx.OfflineRecognizer.from_sense_voice(
            model=self.model,
            tokens=self.tokens,
            language=self.language,
            use_itn=self.use_itn,
            num_threads=self.num_threads,
            provider=self.provider,
        )
        return self._recognizer

    def is_available(self) -> bool:
        try:
            import sherpa_onnx  # noqa: F401
        except ImportError:
            return False
        return Path(self.model).is_file() and Path(self.tokens).is_file()

    def create_stream(self) -> StreamingASRStream:
        return _SenseVoiceStream(
            self._ensure_recognizer(),
            enable_window_partial=self.enable_window_partial,
            min_speech_rms_db=self.min_speech_rms_db,
            min_speech_peak_db=self.min_speech_peak_db,
        )


def _candidate_model_subdirs(root_dir: str | Path) -> list[Path]:
    root = Path(root_dir)
    if not root.is_dir():
        return []
    dirs = [root]
    try:
        for child in sorted(root.iterdir(), key=lambda p: p.name.lower()):
            if child.is_dir():
                dirs.append(child)
    except OSError:
        pass
    return dirs


def _is_nonempty_file(path: Path) -> bool:
    try:
        return path.is_file() and path.stat().st_size > 0
    except OSError:
        return False


def resolve_sensevoice_model_dir(root_dir: str | Path) -> dict[str, Path] | None:
    """Resolve SenseVoice `model(.int8).onnx` + `tokens.txt` under root_dir or 1-level subdirs."""
    for d in _candidate_model_subdirs(root_dir):
        tokens = d / "tokens.txt"
        if not _is_nonempty_file(tokens):
            continue
        for model_name in ("model.int8.onnx", "model.onnx"):
            model_path = d / model_name
            if _is_nonempty_file(model_path):
                return {"model": model_path, "tokens": tokens}
    return None


def resolve_sherpa_streaming_model_dir(root_dir: str | Path) -> dict[str, Any] | None:
    """Resolve Sherpa streaming `tokens.txt`, `*encoder*.onnx`, `*decoder*.onnx`, optional `*joiner*.onnx`."""
    def _pick_onnx(d: Path, keyword: str) -> Path | None:
        matches: list[Path] = []
        try:
            for p in sorted(d.glob("*.onnx"), key=lambda x: (0 if "int8" in x.name.lower() else 1, x.name.lower())):
                if keyword in p.name.lower() and _is_nonempty_file(p):
                    matches.append(p)
        except OSError:
            return None
        return matches[0] if matches else None

    for d in _candidate_model_subdirs(root_dir):
        tokens = d / "tokens.txt"
        if not _is_nonempty_file(tokens):
            continue
        encoder = _pick_onnx(d, "encoder")
        decoder = _pick_onnx(d, "decoder")
        if not encoder or not decoder:
            continue
        joiner = _pick_onnx(d, "joiner")
        if joiner is not None:
            model_type = "transducer"
        elif "paraformer" in d.name.lower() or "paraformer" in encoder.name.lower():
            model_type = "paraformer"
        else:
            continue
        return {
            "tokens": tokens,
            "encoder": encoder,
            "decoder": decoder,
            "joiner": joiner,
            "model_type": model_type,
        }
    return None


class _MockASRStream(StreamingASRStream):
    def __init__(
        self,
        partials: list[tuple[float, str]],
        final_text: str | None,
        sample_rate: int = 16000,
    ):
        self._partials = sorted(partials, key=lambda x: x[0])
        self._final_text = final_text
        self._sample_rate = sample_rate
        self.received_pcm: bytearray = bytearray()

    def accept_pcm16(self, pcm_bytes: bytes, sample_rate: int = 16000) -> None:
        self._sample_rate = sample_rate
        self.received_pcm.extend(pcm_bytes)

    def _elapsed_sec(self) -> float:
        return len(self.received_pcm) / max(1.0, 2.0 * self._sample_rate)

    def decode_partial(self) -> str:
        elapsed = self._elapsed_sec()
        current = ""
        for min_sec, txt in self._partials:
            if elapsed >= min_sec:
                current = txt
        return current

    def finalize(self) -> str:
        if self._final_text is not None:
            return self._final_text
        return self.decode_partial()


class MockASRBackend(StreamingASRBackend):
    """Deterministic streaming ASR backend for unit tests.

    Each utterance pops the next scripted entry (partials=[(min_sec, text), ...], final_text=...)
    or repeats the last script if more utterances arrive. Also records all received PCM streams
    so tests can verify 200ms pre-roll preservation.
    """

    name = "mock_asr"

    def __init__(
        self,
        scripts: list[tuple[list[tuple[float, str]], str | None]] | None = None,
    ):
        self._scripts = list(scripts or [([(0.2, "先别急着冲"), (0.45, "先别急着冲等我买祝福")], "先别急着冲等我买祝福")])
        self._idx = 0
        self.created_streams: list[_MockASRStream] = []

    def create_stream(self) -> StreamingASRStream:
        script = self._scripts[min(self._idx, len(self._scripts) - 1)]
        self._idx += 1
        stream = _MockASRStream(partials=script[0], final_text=script[1])
        self.created_streams.append(stream)
        return stream


# ---------------------------------------------- Gemini Live API Transport ---


@dataclass
class LiveTransportConfig:
    model: str = "gemini-2.5-flash-native-audio-preview"
    sample_rate_in: int = 16000
    sample_rate_out: int = 24000
    voice_name: str = "Aoede"
    system_instruction: str = ""
    endpoint_url: str | None = None


@dataclass
class LiveAudioEvent:
    kind: Literal["text", "audio", "tool_call"]
    text: str | None = None
    pcm_bytes: bytes | None = None
    sample_rate: int = 24000
    tool_name: str | None = None
    tool_args: dict[str, Any] = field(default_factory=dict)
    ts: float = field(default_factory=time.time)


class LiveAudioTransport(abc.ABC):
    """Pluggable native-audio transport interface for future Gemini Live API WebSocket integration."""

    def __init__(self, config: LiveTransportConfig | None = None):
        self.config = config or LiveTransportConfig()
        self._text_callbacks: list[Callable[[str, dict[str, Any]], None]] = []
        self._audio_callbacks: list[Callable[[bytes, int, dict[str, Any]], None]] = []
        self._tool_callbacks: list[Callable[[str, dict[str, Any]], Any]] = []

    @abc.abstractmethod
    def connect(self) -> None:
        """Open the live audio transport session."""

    @abc.abstractmethod
    def close(self) -> None:
        """Close the live audio transport session."""

    @abc.abstractmethod
    def send_pcm_chunk(self, pcm_bytes: bytes, sample_rate: int = 16000) -> None:
        """Stream a raw 16-bit mono PCM chunk upstream."""

    @abc.abstractmethod
    def interrupt(self) -> None:
        """Signal user barge-in so the remote model stops generating/speaking."""

    def on_text(self, callback: Callable[[str, dict[str, Any]], None]) -> None:
        self._text_callbacks.append(callback)

    def on_audio(self, callback: Callable[[bytes, int, dict[str, Any]], None]) -> None:
        self._audio_callbacks.append(callback)

    def on_tool_call(self, callback: Callable[[str, dict[str, Any]], Any]) -> None:
        self._tool_callbacks.append(callback)

    def _emit_text(self, text: str, meta: dict[str, Any] | None = None) -> None:
        payload = meta or {}
        for cb in list(self._text_callbacks):
            cb(text, payload)

    def _emit_audio(self, pcm_bytes: bytes, sample_rate: int = 24000, meta: dict[str, Any] | None = None) -> None:
        payload = meta or {}
        for cb in list(self._audio_callbacks):
            cb(pcm_bytes, sample_rate, payload)

    def _emit_tool_call(self, tool_name: str, args: dict[str, Any]) -> list[Any]:
        results: list[Any] = []
        for cb in list(self._tool_callbacks):
            results.append(cb(tool_name, args))
        return results


# --------------------------------------------------- Streaming Voice Input --


_NOISE_EN_WORDS: frozenset[str] = frozenset({"the", "and", "but", "for", "you", "hmm", "umm", "huh"})
_VALID_SHORT_EN_WORDS: frozenset[str] = frozenset({"ok", "no", "go", "hi", "gg"})


def clean_asr_transcript(text: str) -> str:
    """Filter empty/punctuation-only/short non-CJK noise while preserving all CJK commands."""
    raw = str(text or "").strip()
    if not raw:
        return ""
    core = "".join(ch for ch in raw if unicodedata.category(ch)[0] not in ("P", "Z", "S", "C"))
    if not core:
        return ""
    has_cjk = any("\u4e00" <= ch <= "\u9fff" for ch in core)
    if has_cjk:
        return raw
    low = core.lower()
    if low in _VALID_SHORT_EN_WORDS:
        return raw
    if len(core) <= 2:
        return ""
    if low in _NOISE_EN_WORDS:
        return ""
    return raw


@dataclass
class VoiceInputConfig:
    sample_rate: int = 16000
    chunk_ms: int = 50
    pre_roll_ms: int = 200
    speech_start_ms: int = 150
    hangover_ms: int = 350
    partial_interval_ms: int = 250
    min_partial_chars: int = 2
    min_utterance_ms: int = 150
    min_ptt_sec: float = 0.25
    max_utterance_sec: float = 15.0
    trigger_mode: Literal["ptt", "vad", "both"] = "ptt"
    ptt_key: str | None = None
    ptt_keys: tuple[str, ...] = DEFAULT_PTT_KEYS
    ptt_gamepad_buttons: tuple[str, ...] = DEFAULT_PTT_GAMEPAD_BUTTONS
    ptt_xinput_index: int | None = None
    threshold_db: float = -35.0
    echo_suppression: Literal["block", "raise_threshold", "off"] = "block"
    echo_threshold_boost_db: float = 20.0
    silero_model_path: str | Path | None = None
    silero_threshold: float = 0.5
    save_wav: bool = False
    save_dir: Path | None = None
    prefer_sounddevice: bool = False
    input_device: str | int | None = None


@dataclass
class VoiceUtteranceEvent:
    kind: Literal["speech_start", "user_voice_partial", "user_voice"]
    utterance_id: str
    text: str = ""
    trigger_source: str = "vad"
    duplicate_of_partial: bool = False
    ts: float = 0.0
    duration_sec: float = 0.0
    rms_db: float = MIN_DB
    peak_db: float = MIN_DB
    wav_path: str | None = None
    pre_roll_bytes: int = 0
    partial_seq: int = 0

    def to_meta(self) -> dict[str, Any]:
        return {
            "kind": self.kind,
            "utterance_id": self.utterance_id,
            "text": self.text,
            "trigger_source": self.trigger_source,
            "duplicate_of_partial": self.duplicate_of_partial,
            "ts": self.ts,
            "duration_sec": self.duration_sec,
            "rms_db": self.rms_db,
            "peak_db": self.peak_db,
            "wav_path": self.wav_path,
            "pre_roll_bytes": self.pre_roll_bytes,
            "partial_seq": self.partial_seq,
        }


class StreamingVoiceInput:
    """Streaming microphone processor with PTT/VAD dual trigger, 200ms pre-roll,
    half-duplex echo suppression, barge-in, and 3-stage partial/final steer delivery.
    """

    def __init__(
        self,
        config: VoiceInputConfig | None = None,
        asr_backend: StreamingASRBackend | None = None,
        voice_output: "VoiceOutput | None" = None,
        ptt_monitor: PTTKeyMonitor | None = None,
        vad: EnergySileroVAD | None = None,
        live_transport: LiveAudioTransport | None = None,
        on_speech_start: Callable[[dict[str, Any]], None] | None = None,
        on_partial: Callable[[str, dict[str, Any]], None] | None = None,
        on_final: Callable[[str, dict[str, Any]], None] | None = None,
        on_ptt_change: Callable[[bool], None] | None = None,
    ):
        self.cfg = config or VoiceInputConfig()
        if self.cfg.trigger_mode not in ("ptt", "vad", "both"):
            raise ValueError(f"Invalid trigger_mode: {self.cfg.trigger_mode!r}")

        self.asr = asr_backend
        self.voice_output = voice_output
        self.ptt = ptt_monitor or PTTKeyMonitor(
            key=self.cfg.ptt_key,
            keys=None if self.cfg.ptt_key is not None else self.cfg.ptt_keys,
            gamepad_buttons=self.cfg.ptt_gamepad_buttons,
            xinput_user_index=self.cfg.ptt_xinput_index,
        )
        self.vad = vad or EnergySileroVAD(
            VADConfig(
                sample_rate=self.cfg.sample_rate,
                threshold_db=self.cfg.threshold_db,
                silero_model_path=self.cfg.silero_model_path,
                silero_threshold=self.cfg.silero_threshold,
            )
        )
        self.live_transport = live_transport

        self.on_speech_start = on_speech_start
        self.on_partial = on_partial
        self.on_final = on_final
        self.on_ptt_change = on_ptt_change
        self._prev_ptt_down: bool = False

        pre_roll_chunks = max(1, int(math.ceil(self.cfg.pre_roll_ms / max(1, self.cfg.chunk_ms))))
        self._pre_roll: deque[bytes] = deque(maxlen=pre_roll_chunks)

        # Active utterance state
        self._active: bool = False
        self._started_by_ptt: bool = False
        self._ptt_started_at: float = 0.0
        self._utterance_id: str = ""
        self._speech_start_emitted: bool = False
        self._pending_vad_chunks: list[bytes] = []
        self._pending_vad_ms: float = 0.0
        self._active_chunks: list[bytes] = []
        self._active_pre_roll_bytes: int = 0
        self._active_peak_db: float = MIN_DB
        self._silent_tail_ms: float = 0.0
        self._elapsed_since_partial_ms: float = 0.0
        self._last_partial_text: str = ""
        self._last_partial_norm: str = ""
        self._partial_seq: int = 0
        self._stream: StreamingASRStream | None = None

        # Telemetry
        self.frames_seen: int = 0
        self.frames_echo_suppressed: int = 0
        self.barge_in_count: int = 0
        self.utterances_completed: int = 0

        # Background thread state
        self._stop_event = threading.Event()
        self._thread: threading.Thread | None = None
        self.status: str = "init"
        self.error: str | None = None

    def _chunk_duration_ms(self, pcm_bytes: bytes) -> float:
        return (len(pcm_bytes) / max(1.0, 2.0 * self.cfg.sample_rate)) * 1000.0

    def _trigger_barge_in(self, trigger_source: str, ts: float) -> VoiceUtteranceEvent:
        self._speech_start_emitted = True
        if self.voice_output is not None and self.voice_output.is_speaking():
            self.voice_output.interrupt(reason=f"barge_in:{trigger_source}")
            self.barge_in_count += 1
        if self.live_transport is not None:
            try:
                self.live_transport.interrupt()
            except Exception:
                pass
        ev = VoiceUtteranceEvent(
            kind="speech_start",
            utterance_id=self._utterance_id,
            trigger_source=trigger_source,
            ts=round(ts, 3),
            pre_roll_bytes=self._active_pre_roll_bytes,
        )
        if self.on_speech_start is not None:
            self.on_speech_start(ev.to_meta())
        return ev

    def _begin_utterance(
        self,
        initial_chunks: list[bytes],
        trigger_source: str,
        ts: float,
        emit_start_now: bool,
    ) -> list[VoiceUtteranceEvent]:
        events: list[VoiceUtteranceEvent] = []
        self._active = True
        self._started_by_ptt = trigger_source == "ptt"
        self._ptt_started_at = ts if self._started_by_ptt else 0.0
        self._utterance_id = f"utt_{int(ts * 1000)}_{uuid.uuid4().hex[:6]}"
        self._speech_start_emitted = False
        self._silent_tail_ms = 0.0
        self._elapsed_since_partial_ms = 0.0
        self._last_partial_text = ""
        self._last_partial_norm = ""
        self._partial_seq = 0

        pre_chunks = list(self._pre_roll)
        self._pre_roll.clear()
        self._active_pre_roll_bytes = sum(len(c) for c in pre_chunks)
        self._active_chunks = pre_chunks + list(initial_chunks)
        self._active_peak_db = MIN_DB
        for c in self._active_chunks:
            _, pk = pcm16_levels_db(c)
            if pk > self._active_peak_db:
                self._active_peak_db = pk

        self._stream = self.asr.create_stream() if self.asr is not None else None
        for c in self._active_chunks:
            if self._stream is not None:
                self._stream.accept_pcm16(c, sample_rate=self.cfg.sample_rate)
            if self.live_transport is not None:
                self.live_transport.send_pcm_chunk(c, sample_rate=self.cfg.sample_rate)

        if emit_start_now:
            events.append(self._trigger_barge_in(trigger_source, ts))
        return events

    def _maybe_emit_partial(self, ts: float, force: bool = False) -> VoiceUtteranceEvent | None:
        if self._stream is None:
            return None
        if not force and self._elapsed_since_partial_ms < self.cfg.partial_interval_ms:
            return None
        self._elapsed_since_partial_ms = 0.0
        text = clean_asr_transcript(self._stream.decode_partial())
        if len(text) < self.cfg.min_partial_chars:
            return None
        norm = normalize_transcript_for_dedup(text)
        if not norm or norm == self._last_partial_norm:
            return None
        self._last_partial_text = text
        self._last_partial_norm = norm
        self._partial_seq += 1
        pcm_dur = sum(len(c) for c in self._active_chunks) / max(1.0, 2.0 * self.cfg.sample_rate)
        ev = VoiceUtteranceEvent(
            kind="user_voice_partial",
            utterance_id=self._utterance_id,
            text=text,
            trigger_source="ptt" if self._started_by_ptt else "vad",
            duplicate_of_partial=False,
            ts=round(ts, 3),
            duration_sec=round(pcm_dur, 3),
            peak_db=self._active_peak_db,
            pre_roll_bytes=self._active_pre_roll_bytes,
            partial_seq=self._partial_seq,
        )
        if self.on_partial is not None:
            self.on_partial(text, ev.to_meta())
        return ev

    def _finalize_utterance(self, ts: float) -> VoiceUtteranceEvent | None:
        if not self._active:
            return None
        pcm = b"".join(self._active_chunks)
        duration_sec = len(pcm) / max(1.0, 2.0 * self.cfg.sample_rate)
        rms_db, peak_db = pcm16_levels_db(pcm)
        peak_db = max(peak_db, self._active_peak_db)
        trigger_source = "ptt" if self._started_by_ptt else "vad"
        ptt_hold_sec = max(0.0, ts - self._ptt_started_at) if self._started_by_ptt else duration_sec
        utterance_id = self._utterance_id
        pre_roll_bytes = self._active_pre_roll_bytes
        last_partial_norm = self._last_partial_norm
        stream = self._stream

        # Reset active state before invoking user callback
        self._active = False
        self._started_by_ptt = False
        self._ptt_started_at = 0.0
        self._utterance_id = ""
        self._speech_start_emitted = False
        self._active_chunks = []
        self._active_pre_roll_bytes = 0
        self._active_peak_db = MIN_DB
        self._silent_tail_ms = 0.0
        self._elapsed_since_partial_ms = 0.0
        self._last_partial_text = ""
        self._last_partial_norm = ""
        self._partial_seq = 0
        self._stream = None

        if trigger_source == "ptt" and self.cfg.min_ptt_sec > 0.0 and ptt_hold_sec < self.cfg.min_ptt_sec:
            return None
        if duration_sec * 1000.0 < self.cfg.min_utterance_ms and trigger_source != "ptt":
            return None

        final_text = clean_asr_transcript(stream.finalize()) if stream is not None else ""
        if not final_text:
            return None
        final_norm = normalize_transcript_for_dedup(final_text)
        duplicate_of_partial = bool(last_partial_norm and final_norm and final_norm == last_partial_norm)

        wav_path: str | None = None
        if self.cfg.save_wav and self.cfg.save_dir is not None and pcm:
            out_path = Path(self.cfg.save_dir) / f"{utterance_id}.wav"
            write_wav_pcm16(out_path, pcm, sample_rate=self.cfg.sample_rate)
            wav_path = str(out_path.resolve())

        self.utterances_completed += 1
        ev = VoiceUtteranceEvent(
            kind="user_voice",
            utterance_id=utterance_id,
            text=final_text,
            trigger_source=trigger_source,
            duplicate_of_partial=duplicate_of_partial,
            ts=round(ts, 3),
            duration_sec=round(duration_sec, 3),
            rms_db=rms_db,
            peak_db=peak_db,
            wav_path=wav_path,
            pre_roll_bytes=pre_roll_bytes,
        )
        if self.on_final is not None:
            self.on_final(final_text, ev.to_meta())
        return ev

    def process_chunk(
        self,
        pcm_bytes: bytes,
        ts: float | None = None,
        ptt_pressed: bool | None = None,
    ) -> list[VoiceUtteranceEvent]:
        """Process one PCM16 mono chunk synchronously and return any emitted events."""
        self.frames_seen += 1
        now = time.time() if ts is None else float(ts)
        chunk_ms = self._chunk_duration_ms(pcm_bytes)
        ptt_down = self.ptt.is_pressed() if ptt_pressed is None else bool(ptt_pressed)
        ai_speaking = bool(self.voice_output is not None and self.voice_output.is_speaking())

        allow_ptt = self.cfg.trigger_mode in ("ptt", "both")
        allow_vad = self.cfg.trigger_mode in ("vad", "both")
        if allow_ptt and ptt_down != self._prev_ptt_down:
            self._prev_ptt_down = ptt_down
            if self.on_ptt_change is not None:
                try:
                    self.on_ptt_change(ptt_down)
                except Exception:
                    pass

        # Half-duplex echo suppression: suppress VAD when AI is speaking unless PTT is held.
        echo_blocked = False
        threshold_override: float | None = None
        if ai_speaking and not (allow_ptt and ptt_down):
            if self.cfg.echo_suppression == "block":
                echo_blocked = True
            elif self.cfg.echo_suppression == "raise_threshold":
                threshold_override = self.cfg.threshold_db + self.cfg.echo_threshold_boost_db

        if allow_vad and not echo_blocked:
            vad_speech, _rms_db, peak_db, _ = self.vad.evaluate(
                pcm_bytes, threshold_db_override=threshold_override
            )
        else:
            _, peak_db = pcm16_levels_db(pcm_bytes)
            vad_speech = False
            if allow_vad and echo_blocked:
                # Track how many otherwise-loud chunks were suppressed as echo
                rms_only, _ = pcm16_levels_db(pcm_bytes)
                if rms_only >= self.cfg.threshold_db:
                    self.frames_echo_suppressed += 1

        events: list[VoiceUtteranceEvent] = []

        if not self._active:
            # 1) PTT press starts immediately (including barge-in during AI speech)
            if allow_ptt and ptt_down:
                self._pending_vad_chunks.clear()
                self._pending_vad_ms = 0.0
                events.extend(
                    self._begin_utterance(
                        initial_chunks=[pcm_bytes],
                        trigger_source="ptt",
                        ts=now,
                        emit_start_now=True,
                    )
                )
                partial_ev = self._maybe_emit_partial(now)
                if partial_ev is not None:
                    events.append(partial_ev)
                return events

            # 2) VAD onset with speech_start_ms (~150ms) confirmation
            if allow_vad and vad_speech:
                self._pending_vad_chunks.append(pcm_bytes)
                self._pending_vad_ms += chunk_ms
                if self._pending_vad_ms >= self.cfg.speech_start_ms:
                    onset_chunks = list(self._pending_vad_chunks)
                    self._pending_vad_chunks.clear()
                    self._pending_vad_ms = 0.0
                    events.extend(
                        self._begin_utterance(
                            initial_chunks=onset_chunks,
                            trigger_source="vad",
                            ts=now,
                            emit_start_now=True,
                        )
                    )
                    self._elapsed_since_partial_ms += sum(
                        self._chunk_duration_ms(c) for c in onset_chunks
                    )
                    partial_ev = self._maybe_emit_partial(now)
                    if partial_ev is not None:
                        events.append(partial_ev)
                return events

            # Still idle: if there were aborted sub-threshold onset chunks, roll them into pre_roll
            if self._pending_vad_chunks:
                for pc in self._pending_vad_chunks:
                    self._pre_roll.append(pc)
                self._pending_vad_chunks.clear()
                self._pending_vad_ms = 0.0
            self._pre_roll.append(pcm_bytes)
            return events

        # Currently inside an active utterance
        if allow_ptt and ptt_down and not self._started_by_ptt:
            # User grabbed PTT mid-VAD utterance -> promote to PTT control
            self._started_by_ptt = True
            self._ptt_started_at = now

        # Check PTT release -> immediate finalize
        if self._started_by_ptt and not ptt_down:
            self._active_chunks.append(pcm_bytes)
            if self._stream is not None:
                self._stream.accept_pcm16(pcm_bytes, sample_rate=self.cfg.sample_rate)
            final_ev = self._finalize_utterance(now)
            if final_ev is not None:
                events.append(final_ev)
            return events

        # Append active audio
        self._active_chunks.append(pcm_bytes)
        if peak_db > self._active_peak_db:
            self._active_peak_db = peak_db
        if self._stream is not None:
            self._stream.accept_pcm16(pcm_bytes, sample_rate=self.cfg.sample_rate)
        if self.live_transport is not None:
            self.live_transport.send_pcm_chunk(pcm_bytes, sample_rate=self.cfg.sample_rate)

        self._elapsed_since_partial_ms += chunk_ms
        if not self._started_by_ptt:
            if vad_speech:
                self._silent_tail_ms = 0.0
            else:
                self._silent_tail_ms += chunk_ms

        # Emit partial on cadence (~250ms)
        partial_ev = self._maybe_emit_partial(now)
        if partial_ev is not None:
            events.append(partial_ev)

        active_dur_sec = sum(len(c) for c in self._active_chunks) / max(1.0, 2.0 * self.cfg.sample_rate)
        should_finish = active_dur_sec >= self.cfg.max_utterance_sec or (
            not self._started_by_ptt and self._silent_tail_ms >= self.cfg.hangover_ms
        )
        if should_finish:
            final_ev = self._finalize_utterance(now)
            if final_ev is not None:
                events.append(final_ev)
        return events

    def close(self, ts: float | None = None) -> VoiceUtteranceEvent | None:
        """Flush any in-progress utterance cleanly."""
        if self._active:
            return self._finalize_utterance(time.time() if ts is None else float(ts))
        return None

    def start(self, from_wav: str | Path | None = None) -> None:
        """Start background audio capture thread (live mic or WAV replay)."""
        if self._thread is not None and self._thread.is_alive():
            return
        self._stop_event.clear()
        self._thread = threading.Thread(
            target=self._run_loop,
            args=(Path(from_wav) if from_wav is not None else None,),
            name="h2t-streaming-voice-input",
            daemon=True,
        )
        self._thread.start()

    def stop(self) -> None:
        self._stop_event.set()
        if self._thread is not None and self._thread.is_alive():
            self._thread.join(timeout=2.5)
        self.close()

    def _run_loop(self, from_wav: Path | None) -> None:
        try:
            if from_wav is not None:
                self.status = "replay_wav"
                sr, chunks = read_wav_chunks(from_wav, chunk_ms=self.cfg.chunk_ms)
                self.cfg.sample_rate = sr
                for ch in chunks:
                    if self._stop_event.is_set():
                        break
                    self.process_chunk(ch)
                self.close()
                self.status = "done"
                return
            self.status = "listening_mic"
            for ch in iter_mic_chunks(
                sample_rate=self.cfg.sample_rate,
                chunk_ms=self.cfg.chunk_ms,
                stop_event=self._stop_event,
                prefer_sounddevice=self.cfg.prefer_sounddevice,
                input_device=self.cfg.input_device,
            ):
                self.process_chunk(ch)
            self.close()
            self.status = "stopped"
        except Exception as exc:
            self.error = str(exc)
            self.status = "unavailable"


# --------------------------------------------------- TTS Profiles & Backends -


@dataclass
class VoiceProfile:
    seat: int
    name: str
    persona_style: str = ""
    # Edge TTS settings
    edge_voice: str = "zh-CN-XiaoyiNeural"
    edge_pitch: str = "+15Hz"
    edge_rate: str = "+8%"
    edge_volume: str = "+0%"
    # Sherpa-ONNX Kokoro / VITS settings
    kokoro_sid: int = 0
    kokoro_speed: float = 1.05
    # Qwen3-TTS settings
    qwen3_voice_instruct: str = ""
    qwen3_speaker: str | None = None
    qwen3_language: str = "Chinese"


DEFAULT_CATGIRL_PROFILES: dict[int, VoiceProfile] = {
    1: VoiceProfile(
        seat=1,
        name="星光",
        persona_style="元气俏皮甜美猫娘（活泼、语速稍快、尾音上扬）",
        edge_voice="zh-CN-XiaoyiNeural",
        edge_pitch="+15Hz",
        edge_rate="+8%",
        kokoro_sid=3,  # zf_001 in kokoro-multi-lang-v1_1
        kokoro_speed=1.08,
        qwen3_voice_instruct=(
            "清亮甜美、元气满满的中文二次元猫娘少女声线，语速略快，语气俏皮活泼，"
            "尾音带一点撒娇上扬感，适合动作游戏直播搭档。"
        ),
        qwen3_speaker="Vivian",
        qwen3_language="Chinese",
    ),
    2: VoiceProfile(
        seat=2,
        name="墨渊",
        persona_style="慵懒傲娇轻御猫娘（清甜略慵懒、灵动带点小嫌弃）",
        edge_voice="zh-CN-XiaoxiaoNeural",
        edge_pitch="+12Hz",
        edge_rate="+5%",
        kokoro_sid=4,  # zf_002 in kokoro-multi-lang-v1_1
        kokoro_speed=1.02,
        qwen3_voice_instruct=(
            "音色清甜柔亮、略带慵懒和傲娇感的中文二次元猫娘少女声线，语气灵动温柔又带点小吐槽，"
            "说话从容自然、尾音软糯。"
        ),
        qwen3_speaker="Serena",
        qwen3_language="Chinese",
    ),
}


@dataclass
class SynthesizedAudio:
    audio_bytes: bytes
    format: Literal["wav", "mp3", "pcm16"]
    sample_rate: int
    channels: int = 1
    duration_sec: float = 0.0
    gen_sec: float = 0.0
    rtf: float = 0.0
    backend: str = ""
    vram_peak_mb: float = 0.0
    meta: dict[str, Any] = field(default_factory=dict)


class TTSBackend(abc.ABC):
    name: str = "tts"

    @abc.abstractmethod
    def synthesize(self, text: str, profile: VoiceProfile) -> SynthesizedAudio:
        """Synthesize text using the given seat VoiceProfile."""

    def supports_streaming(self) -> bool:
        """Whether this backend can yield incremental PCM16 chunks via ``synthesize_stream``."""
        return False

    def synthesize_stream(
        self,
        text: str,
        profile: VoiceProfile,
        cancel_event: threading.Event | None = None,
    ) -> Iterator[tuple[bytes, int, int]]:
        """Yield ``(pcm16_bytes, sample_rate, channels)`` chunks incrementally.

        Default implementation wraps ``synthesize()`` + ``decode_audio_to_pcm16()``.
        """
        if cancel_event is not None and cancel_event.is_set():
            return
        audio = self.synthesize(text, profile)
        if cancel_event is not None and cancel_event.is_set():
            return
        pcm, sr, ch = decode_audio_to_pcm16(
            audio.audio_bytes,
            audio.format,
            target_sample_rate=audio.sample_rate or 24000,
            target_channels=audio.channels or 1,
        )
        if pcm:
            yield pcm, sr, ch

    def is_available(self) -> bool:
        return True

    def close(self) -> None:
        pass


_MPEG_BITRATES_V1_L3 = (0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 0)
_MPEG_BITRATES_V2_L3 = (0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160, 0)
_MPEG_SAMPLERATES = {
    3: (44100, 48000, 32000),  # MPEG 1
    2: (22050, 24000, 16000),  # MPEG 2
    0: (11025, 12000, 8000),   # MPEG 2.5
}


def _mp3_frame_length(buf: bytes | bytearray, pos: int) -> int:
    """Return byte length of the MPEG audio frame starting at ``pos``, or 0 if invalid."""
    if pos + 4 > len(buf):
        return 0
    b0 = buf[pos]
    b1 = buf[pos + 1]
    b2 = buf[pos + 2]
    if b0 != 0xFF or (b1 & 0xE0) != 0xE0:
        return 0
    ver = (b1 >> 3) & 0x03
    layer = (b1 >> 1) & 0x03
    br_idx = (b2 >> 4) & 0x0F
    sr_idx = (b2 >> 2) & 0x03
    pad = (b2 >> 1) & 0x01
    if ver == 1 or layer == 0 or br_idx in (0, 15) or sr_idx == 3:
        return 0
    sr = _MPEG_SAMPLERATES[ver][sr_idx]
    if ver == 3:
        kbps = _MPEG_BITRATES_V1_L3[br_idx]
        coeff = 144 if layer in (1, 2) else 12
    else:
        kbps = _MPEG_BITRATES_V2_L3[br_idx]
        coeff = 72 if layer == 1 else (144 if layer == 2 else 12)
    if kbps <= 0 or sr <= 0:
        return 0
    flen = (coeff * (kbps * 1000)) // sr + pad
    return flen * 4 if layer == 3 else flen


def _scan_mp3_complete_end(buf: bytes | bytearray) -> int:
    """Return the byte offset right after the last complete MPEG audio frame in ``buf``."""
    n = len(buf)
    if n < 4:
        return 0
    pos = 0
    if n >= 10 and buf[:3] == b"ID3":
        id3_size = ((buf[6] & 0x7F) << 21) | ((buf[7] & 0x7F) << 14) | ((buf[8] & 0x7F) << 7) | (buf[9] & 0x7F)
        pos = 10 + id3_size
        if pos + 4 > n:
            return 0
    last_end = 0
    while pos + 4 <= n:
        flen = _mp3_frame_length(buf, pos)
        if flen > 0:
            if pos + flen <= n:
                pos += flen
                last_end = pos
                continue
            break
        pos += 1
    return last_end


def _decode_mp3_sf_array(mp3_bytes: bytes) -> tuple[Any, int, int]:
    """Decode cumulative MP3 bytes via soundfile into ``(int16_ndarray, sample_rate, channels)``."""
    import soundfile as sf  # type: ignore[import-not-found]

    arr, sr = sf.read(io.BytesIO(mp3_bytes), dtype="int16", always_2d=False)
    ch = 1 if getattr(arr, "ndim", 1) == 1 else int(arr.shape[1])
    return arr, int(sr), ch


def _pcm_slice_to_bytes(arr_slice: Any) -> bytes:
    n_samples = int(arr_slice.shape[0]) if hasattr(arr_slice, "shape") else len(arr_slice)
    if n_samples <= 0:
        return b""
    try:
        import numpy as np  # type: ignore[import-not-found]

        return np.ascontiguousarray(arr_slice, dtype="<i2").tobytes()
    except Exception:
        return bytes(arr_slice.tobytes())


class EdgeTTSBackend(TTSBackend):
    """Zero-VRAM cloud TTS using Microsoft Edge neural voices (supports true incremental streaming)."""

    name = "edge_tts"

    def __init__(self, timeout_sec: float = 20.0, stream_chunk_bytes: int = 2400):
        self.timeout_sec = float(timeout_sec)
        self.stream_chunk_bytes = max(1024, int(stream_chunk_bytes))

    def supports_streaming(self) -> bool:
        return True

    def is_available(self) -> bool:
        try:
            import edge_tts  # noqa: F401

            return True
        except ImportError:
            return False

    async def _iter_mp3_chunks_async(self, text: str, profile: VoiceProfile):
        import edge_tts  # type: ignore[import-not-found]

        comm = edge_tts.Communicate(
            text=text,
            voice=profile.edge_voice,
            rate=profile.edge_rate,
            pitch=profile.edge_pitch,
            volume=profile.edge_volume,
        )
        async for msg in comm.stream():
            if msg.get("type") == "audio":
                data = msg.get("data")
                if data:
                    yield bytes(data)

    async def _synth_async(self, text: str, profile: VoiceProfile) -> bytes:
        chunks: list[bytes] = []
        async for data in self._iter_mp3_chunks_async(text, profile):
            chunks.append(data)
        return b"".join(chunks)

    def _run_coro(self, coro: Any) -> bytes:
        try:
            asyncio.get_running_loop()
            in_running_loop = True
        except RuntimeError:
            in_running_loop = False

        if not in_running_loop:
            return asyncio.run(asyncio.wait_for(coro, timeout=self.timeout_sec))

        result: list[bytes] = []
        err: list[BaseException] = []

        def _runner() -> None:
            try:
                result.append(asyncio.run(asyncio.wait_for(coro, timeout=self.timeout_sec)))
            except BaseException as exc:
                err.append(exc)

        t = threading.Thread(target=_runner, daemon=True)
        t.start()
        t.join(timeout=self.timeout_sec + 2.0)
        if err:
            raise err[0]
        if not result:
            raise TimeoutError("edge-tts synthesis timed out")
        return result[0]

    def synthesize(self, text: str, profile: VoiceProfile) -> SynthesizedAudio:
        t0 = time.perf_counter()
        mp3_bytes = self._run_coro(self._synth_async(text, profile))
        gen_sec = time.perf_counter() - t0
        dur = probe_audio_duration_sec(mp3_bytes, "mp3", sample_rate=24000, channels=1)
        rtf = round(gen_sec / max(0.01, dur), 4)
        return SynthesizedAudio(
            audio_bytes=mp3_bytes,
            format="mp3",
            sample_rate=24000,
            channels=1,
            duration_sec=dur,
            gen_sec=round(gen_sec, 4),
            rtf=rtf,
            backend=self.name,
            vram_peak_mb=0.0,
            meta={
                "voice": profile.edge_voice,
                "pitch": profile.edge_pitch,
                "rate": profile.edge_rate,
            },
        )

    def synthesize_stream(
        self,
        text: str,
        profile: VoiceProfile,
        cancel_event: threading.Event | None = None,
    ) -> Iterator[tuple[bytes, int, int]]:
        """Stream MP3 audio from EdgeTTS and yield decoded PCM16 chunks on MPEG frame boundaries."""
        if cancel_event is not None and cancel_event.is_set():
            return

        chunk_q: queue.Queue[tuple[str, Any]] = queue.Queue()

        async def _produce() -> None:
            try:
                async for raw in self._iter_mp3_chunks_async(text, profile):
                    if cancel_event is not None and cancel_event.is_set():
                        return
                    chunk_q.put(("chunk", raw))
            finally:
                pass

        def _thread_main() -> None:
            try:
                asyncio.run(asyncio.wait_for(_produce(), timeout=self.timeout_sec))
                chunk_q.put(("eof", None))
            except BaseException as exc:
                chunk_q.put(("err", exc))

        prod_t = threading.Thread(target=_thread_main, name="h2t-edge-stream", daemon=True)
        prod_t.start()

        buf = bytearray()
        emitted_byte_pos = 0
        emitted_samples = 0
        last_sr = 24000
        last_ch = 1
        sf_disabled = False
        deadline = time.monotonic() + self.timeout_sec + 2.0

        try:
            while True:
                if cancel_event is not None and cancel_event.is_set():
                    return
                if time.monotonic() > deadline:
                    raise TimeoutError("edge-tts streaming timed out")
                try:
                    kind, payload = chunk_q.get(timeout=0.04)
                except queue.Empty:
                    continue
                if kind == "err":
                    raise payload
                if kind == "eof":
                    break
                buf.extend(payload)
                if sf_disabled:
                    continue
                frame_end = _scan_mp3_complete_end(buf)
                if (frame_end - emitted_byte_pos) >= self.stream_chunk_bytes:
                    try:
                        # Cumulative decode keeps MP3 bit-reservoir & MDCT state continuous (0 sample boundary clicks).
                        arr, sr, ch = _decode_mp3_sf_array(bytes(buf[:frame_end]))
                        n_samples = int(arr.shape[0])
                        last_sr, last_ch = sr, ch
                        emitted_byte_pos = frame_end
                        if n_samples > emitted_samples:
                            pcm = _pcm_slice_to_bytes(arr[emitted_samples:])
                            emitted_samples = n_samples
                            if pcm:
                                yield pcm, sr, ch
                    except Exception:
                        sf_disabled = True
        finally:
            if cancel_event is not None and cancel_event.is_set():
                prod_t.join(timeout=0.2)

        prod_t.join(timeout=0.5)
        if not buf or (cancel_event is not None and cancel_event.is_set()):
            return

        if not sf_disabled:
            try:
                arr, sr, ch = _decode_mp3_sf_array(bytes(buf))
                n_samples = int(arr.shape[0])
                if n_samples > emitted_samples:
                    pcm = _pcm_slice_to_bytes(arr[emitted_samples:])
                    if pcm:
                        yield pcm, sr, ch
                return
            except Exception:
                pass

        pcm_all, sr_all, ch_all = decode_audio_to_pcm16(
            bytes(buf),
            "mp3",
            target_sample_rate=last_sr,
            target_channels=last_ch,
        )
        byte_off = emitted_samples * max(1, ch_all) * 2
        rem = pcm_all[byte_off:] if byte_off < len(pcm_all) else b""
        if rem:
            yield rem, sr_all, ch_all


class SherpaKokoroTTSBackend(TTSBackend):
    """Zero-VRAM offline CPU TTS via sherpa-onnx (Kokoro-82M-v1.1-zh / multi-lang or VITS)."""

    name = "sherpa_kokoro"

    def __init__(
        self,
        model_dir: str | Path,
        model_type: Literal["kokoro", "vits"] = "kokoro",
        model_file: str = "model.onnx",
        voices_file: str = "voices.bin",
        tokens_file: str = "tokens.txt",
        lexicon_files: list[str] | None = None,
        data_dir: str | None = "espeak-ng-data",
        dict_dir: str | None = "dict",
        num_threads: int = 4,
        provider: str = "cpu",
    ):
        self.model_dir = Path(model_dir)
        self.model_type = model_type
        self.model_file = model_file
        self.voices_file = voices_file
        self.tokens_file = tokens_file
        self.lexicon_files = lexicon_files
        self.data_dir = data_dir
        self.dict_dir = dict_dir
        self.num_threads = int(num_threads)
        self.provider = provider
        self._tts: Any = None

    def is_available(self) -> bool:
        try:
            import sherpa_onnx  # noqa: F401
        except ImportError:
            return False
        return (self.model_dir / self.model_file).is_file() and (self.model_dir / self.tokens_file).is_file()

    def _discover_lexicons(self) -> str:
        if self.lexicon_files:
            return ",".join(str(self.model_dir / f) for f in self.lexicon_files if (self.model_dir / f).is_file())
        candidates = ["lexicon-zh.txt", "lexicon-us-en.txt", "lexicon.txt"]
        found = [str(self.model_dir / c) for c in candidates if (self.model_dir / c).is_file()]
        return ",".join(found)

    def _ensure_tts(self) -> Any:
        if self._tts is not None:
            return self._tts
        import sherpa_onnx  # type: ignore[import-not-found]

        lexicon_str = self._discover_lexicons()
        data_path = str(self.model_dir / self.data_dir) if (self.data_dir and (self.model_dir / self.data_dir).is_dir()) else ""
        dict_path = str(self.model_dir / self.dict_dir) if (self.dict_dir and (self.model_dir / self.dict_dir).is_dir()) else ""

        if self.model_type == "kokoro":
            ver_major = int(str(getattr(sherpa_onnx, "__version__", "1")).split(".")[0])
            kokoro_kwargs: dict[str, Any] = {
                "model": str(self.model_dir / self.model_file),
                "voices": str(self.model_dir / self.voices_file),
                "tokens": str(self.model_dir / self.tokens_file),
                "lexicon": lexicon_str,
            }
            # sherpa-onnx >= 2.0.0 deprecated data_dir and dict_dir for Kokoro
            if ver_major < 2:
                kokoro_kwargs["data_dir"] = data_path
                if dict_path:
                    kokoro_kwargs["dict_dir"] = dict_path
            model_cfg = sherpa_onnx.OfflineTtsModelConfig(
                kokoro=sherpa_onnx.OfflineTtsKokoroModelConfig(**kokoro_kwargs),
                num_threads=self.num_threads,
                provider=self.provider,
            )
            max_sentences = 1
        else:
            vits_kwargs: dict[str, Any] = {
                "model": str(self.model_dir / self.model_file),
                "tokens": str(self.model_dir / self.tokens_file),
                "lexicon": lexicon_str,
                "data_dir": data_path,
            }
            if dict_path:
                vits_kwargs["dict_dir"] = dict_path
            model_cfg = sherpa_onnx.OfflineTtsModelConfig(
                vits=sherpa_onnx.OfflineTtsVitsModelConfig(**vits_kwargs),
                num_threads=self.num_threads,
                provider=self.provider,
            )
            max_sentences = 2

        tts_cfg = sherpa_onnx.OfflineTtsConfig(model=model_cfg, max_num_sentences=max_sentences)
        if not tts_cfg.validate():
            raise RuntimeError(f"Invalid sherpa-onnx OfflineTtsConfig for {self.model_dir}")
        self._tts = sherpa_onnx.OfflineTts(tts_cfg)
        return self._tts

    def synthesize(self, text: str, profile: VoiceProfile) -> SynthesizedAudio:
        tts = self._ensure_tts()
        t0 = time.perf_counter()
        audio = tts.generate(text, sid=int(profile.kokoro_sid), speed=float(profile.kokoro_speed))
        gen_sec = time.perf_counter() - t0
        sr = int(audio.sample_rate)
        pcm = float32_to_pcm16_bytes(audio.samples)
        wav_bytes = pcm16_to_wav_bytes(pcm, sample_rate=sr, channels=1)
        dur = round(len(audio.samples) / max(1, sr), 4)
        rtf = round(gen_sec / max(0.01, dur), 4)
        return SynthesizedAudio(
            audio_bytes=wav_bytes,
            format="wav",
            sample_rate=sr,
            channels=1,
            duration_sec=dur,
            gen_sec=round(gen_sec, 4),
            rtf=rtf,
            backend=self.name,
            vram_peak_mb=0.0,
            meta={
                "model_type": self.model_type,
                "sid": profile.kokoro_sid,
                "speed": profile.kokoro_speed,
                "model_dir": str(self.model_dir),
            },
        )


class Qwen3TTSBackend(TTSBackend):
    """RTX 5060 (8GB VRAM) friendly local high-expressiveness GPU TTS via Qwen3-TTS.

    Supports:
      - Qwen/Qwen3-TTS-12Hz-1.7B-VoiceDesign (instruct-based custom catgirl voice design, ~4.5-5.5GB bf16)
      - Qwen/Qwen3-TTS-12Hz-0.6B-CustomVoice (ultra-lightweight ~2.0-2.8GB bf16, ideal for 8GB GPU + game)
    """

    name = "qwen3_tts"

    def __init__(
        self,
        model_id: str = "Qwen/Qwen3-TTS-12Hz-1.7B-VoiceDesign",
        mode: Literal["voice_design", "custom_voice"] = "voice_design",
        device: str = "cuda:0",
        dtype: str = "bfloat16",
        attn_implementation: str | None = "sdpa",
    ):
        self.model_id = model_id
        self.mode = mode
        self.device = device
        self.dtype = dtype
        self.attn_implementation = attn_implementation
        self._model: Any = None

    def is_available(self) -> bool:
        try:
            import qwen_tts  # noqa: F401
            import torch  # noqa: F401

            return True
        except ImportError:
            return False

    @staticmethod
    def _has_nonempty_weight_files(root: Path) -> bool:
        if not root.is_dir():
            return False
        for pattern in ("*.safetensors", "*.bin"):
            for f in root.rglob(pattern):
                if ".incomplete" in f.name:
                    continue
                try:
                    if f.is_file() and f.stat().st_size > 0:
                        return True
                except OSError:
                    continue
        return False

    def is_weights_cached(self) -> bool:
        """Return True iff local model directory or HF cache snapshots contain non-empty weights."""
        raw_id = str(self.model_id or "").strip()
        if not raw_id:
            return False
        local_dir = Path(raw_id)
        if local_dir.is_dir():
            return self._has_nonempty_weight_files(local_dir)

        hf_hub_cache = (os.environ.get("HF_HUB_CACHE") or os.environ.get("HUGGINGFACE_HUB_CACHE") or "").strip()
        if hf_hub_cache:
            hub_root = Path(hf_hub_cache)
        else:
            hf_home = (os.environ.get("HF_HOME") or "").strip()
            hub_root = (Path(hf_home) / "hub") if hf_home else (Path.home() / ".cache" / "huggingface" / "hub")

        repo_dir = hub_root / ("models--" + raw_id.replace("/", "--"))
        snapshots_dir = repo_dir / "snapshots"
        if not snapshots_dir.is_dir():
            return False
        try:
            for snap in snapshots_dir.iterdir():
                if snap.is_dir() and self._has_nonempty_weight_files(snap):
                    return True
        except OSError:
            return False
        return False

    def _ensure_model(self) -> Any:
        if self._model is not None:
            return self._model
        import torch  # type: ignore[import-not-found]
        from qwen_tts import Qwen3TTSModel  # type: ignore[import-not-found]

        dtype_map = {
            "bfloat16": torch.bfloat16,
            "float16": torch.float16,
            "float32": torch.float32,
        }
        torch_dtype = dtype_map.get(self.dtype, torch.bfloat16)
        kwargs: dict[str, Any] = {
            "device_map": self.device,
            "dtype": torch_dtype,
        }
        attn_impl = self.attn_implementation or "sdpa"
        if attn_impl:
            kwargs["attn_implementation"] = attn_impl
        try:
            self._model = Qwen3TTSModel.from_pretrained(self.model_id, **kwargs)
        except (TypeError, ValueError):
            kwargs.pop("attn_implementation", None)
            self._model = Qwen3TTSModel.from_pretrained(self.model_id, **kwargs)
        return self._model

    @staticmethod
    def compute_max_new_tokens(text: str) -> int:
        """Compute bounded Qwen3-TTS token cap from text length (~14 tok/char, [96, 256])."""
        compact_len = len("".join(str(text or "").split()))
        return max(96, min(256, compact_len * 14))

    @staticmethod
    def _call_generate_compat(gen_fn: Any, base_kwargs: dict[str, Any], text: str) -> Any:
        extra_kwargs: dict[str, Any] = {}
        try:
            sig = inspect.signature(gen_fn)
            params = sig.parameters
            has_var_kw = any(p.kind == inspect.Parameter.VAR_KEYWORD for p in params.values())
            if "max_new_tokens" in params or has_var_kw:
                extra_kwargs["max_new_tokens"] = Qwen3TTSBackend.compute_max_new_tokens(text)
            if "non_streaming_mode" in params:
                extra_kwargs["non_streaming_mode"] = True
        except (TypeError, ValueError):
            pass
        if extra_kwargs:
            try:
                return gen_fn(**base_kwargs, **extra_kwargs)
            except TypeError:
                pass
        return gen_fn(**base_kwargs)

    def synthesize(self, text: str, profile: VoiceProfile) -> SynthesizedAudio:
        import torch  # type: ignore[import-not-found]

        model = self._ensure_model()
        use_cuda = torch.cuda.is_available() and "cuda" in self.device
        if use_cuda:
            torch.cuda.reset_peak_memory_stats()
            torch.cuda.synchronize()

        t0 = time.perf_counter()
        if self.mode == "voice_design":
            instruct = profile.qwen3_voice_instruct or "甜美元气的中文二次元猫娘少女声线"
            wavs, sr = self._call_generate_compat(
                model.generate_voice_design,
                {
                    "text": text,
                    "language": profile.qwen3_language or "Chinese",
                    "instruct": instruct,
                },
                text,
            )
        else:
            speaker = profile.qwen3_speaker or "Vivian"
            wavs, sr = self._call_generate_compat(
                model.generate_custom_voice,
                {
                    "text": text,
                    "language": profile.qwen3_language or "Chinese",
                    "speaker": speaker,
                    "instruct": profile.qwen3_voice_instruct or "",
                },
                text,
            )
        if use_cuda:
            torch.cuda.synchronize()
        gen_sec = time.perf_counter() - t0
        vram_peak_mb = round(torch.cuda.max_memory_allocated() / (1024 * 1024), 1) if use_cuda else 0.0

        samples = wavs[0] if isinstance(wavs, (list, tuple)) else wavs
        if hasattr(samples, "detach"):
            samples = samples.detach().cpu().float().numpy()
        sr_int = int(sr)
        pcm = float32_to_pcm16_bytes(samples)
        wav_bytes = pcm16_to_wav_bytes(pcm, sample_rate=sr_int, channels=1)
        dur = round(len(pcm) / max(1, 2 * sr_int), 4)
        rtf = round(gen_sec / max(0.01, dur), 4)
        return SynthesizedAudio(
            audio_bytes=wav_bytes,
            format="wav",
            sample_rate=sr_int,
            channels=1,
            duration_sec=dur,
            gen_sec=round(gen_sec, 4),
            rtf=rtf,
            backend=self.name,
            vram_peak_mb=vram_peak_mb,
            meta={
                "model_id": self.model_id,
                "mode": self.mode,
                "device": self.device,
                "dtype": self.dtype,
            },
        )


class MockTTSBackend(TTSBackend):
    """Deterministic synthetic TTS backend for offline unit tests."""

    name = "mock_tts"

    def __init__(self, synth_delay_sec: float = 0.0, duration_sec: float = 0.25, sample_rate: int = 16000):
        self.synth_delay_sec = float(synth_delay_sec)
        self.duration_sec = float(duration_sec)
        self.sample_rate = int(sample_rate)
        self.calls: list[tuple[str, int, str]] = []

    def synthesize(self, text: str, profile: VoiceProfile) -> SynthesizedAudio:
        t0 = time.perf_counter()
        self.calls.append((text, profile.seat, profile.name))
        if self.synth_delay_sec > 0:
            time.sleep(self.synth_delay_sec)
        n = max(160, int(self.sample_rate * self.duration_sec))
        freq = 520.0 if profile.seat == 1 else 420.0
        samples = [int(8000 * math.sin(2.0 * math.pi * freq * i / self.sample_rate)) for i in range(n)]
        pcm = struct.pack(f"<{n}h", *samples)
        wav_bytes = pcm16_to_wav_bytes(pcm, sample_rate=self.sample_rate, channels=1)
        gen_sec = time.perf_counter() - t0
        dur = round(n / self.sample_rate, 4)
        return SynthesizedAudio(
            audio_bytes=wav_bytes,
            format="wav",
            sample_rate=self.sample_rate,
            channels=1,
            duration_sec=dur,
            gen_sec=round(gen_sec, 4),
            rtf=round(gen_sec / max(0.01, dur), 4),
            backend=self.name,
            vram_peak_mb=0.0,
            meta={"seat": profile.seat, "voice_name": profile.name},
        )


# ---------------------------------------------- Interruptible Audio Player --


class _WAVEFORMATEX_OUT(ctypes.Structure):
    _fields_ = [
        ("wFormatTag", ctypes.c_uint16),
        ("nChannels", ctypes.c_uint16),
        ("nSamplesPerSec", ctypes.c_uint32),
        ("nAvgBytesPerSec", ctypes.c_uint32),
        ("nBlockAlign", ctypes.c_uint16),
        ("wBitsPerSample", ctypes.c_uint16),
        ("cbSize", ctypes.c_uint16),
    ]


class _WAVEHDR_OUT(ctypes.Structure):
    _fields_ = [
        ("lpData", ctypes.c_void_p),
        ("dwBufferLength", ctypes.c_uint32),
        ("dwBytesRecorded", ctypes.c_uint32),
        ("dwUser", ctypes.c_size_t),
        ("dwFlags", ctypes.c_uint32),
        ("dwLoops", ctypes.c_uint32),
        ("lpNext", ctypes.c_void_p),
        ("reserved", ctypes.c_size_t),
    ]


_WHDR_DONE = 0x00000001
_WAVE_MAPPER = 0xFFFFFFFF
_WAVE_FORMAT_PCM = 1


class AudioPlayer(abc.ABC):
    """Interruptible audio playback device abstraction."""

    @abc.abstractmethod
    def play(self, audio: SynthesizedAudio, cancel_event: threading.Event) -> bool:
        """Play audio until finished or cancel_event is set. Return True if completed, False if interrupted."""

    @abc.abstractmethod
    def stop(self) -> None:
        """Immediately halt active audio output (millisecond barge-in)."""

    def set_volume(self, volume: float) -> float:
        """Set playback volume multiplier in [0.0, 2.0]."""
        return clamp_voice_volume(volume)

    def get_volume(self) -> float:
        """Return current playback volume multiplier."""
        return 1.0


class WinMMWaveOutPlayer(AudioPlayer):
    """Zero-dependency Windows winmm.dll waveOut player with <15ms waveOutReset interruption."""

    def __init__(self, chunk_ms: int = 40, device: str | int | None = None, volume: float = 1.0):
        self.chunk_ms = max(20, int(chunk_ms))
        self.device = device
        self._lock = threading.Lock()
        self._active_hwo: ctypes.c_void_p | None = None
        self._volume: float = clamp_voice_volume(volume)

    def set_volume(self, volume: float) -> float:
        v = clamp_voice_volume(volume)
        with self._lock:
            self._volume = v
        return v

    def get_volume(self) -> float:
        with self._lock:
            return self._volume

    def stop(self) -> None:
        if os.name != "nt":
            return
        with self._lock:
            hwo = self._active_hwo
        if hwo is not None:
            try:
                ctypes.windll.winmm.waveOutReset(hwo)
            except Exception:
                pass

    def _open_wave_out(self, sr: int, ch: int) -> tuple[Any, ctypes.c_void_p, int]:
        if os.name != "nt":
            raise RuntimeError("WinMMWaveOutPlayer is only supported on Windows")
        device_id = resolve_audio_device_id(self.device, "output")
        winmm = ctypes.windll.winmm
        block_align = ch * 2
        wfx = _WAVEFORMATEX_OUT(
            wFormatTag=_WAVE_FORMAT_PCM,
            nChannels=ch,
            nSamplesPerSec=sr,
            nAvgBytesPerSec=sr * block_align,
            nBlockAlign=block_align,
            wBitsPerSample=16,
            cbSize=0,
        )
        hwo = ctypes.c_void_p()
        rc = winmm.waveOutOpen(ctypes.byref(hwo), ctypes.c_uint32(device_id), ctypes.byref(wfx), 0, 0, 0)
        if rc != 0:
            raise RuntimeError(f"waveOutOpen(device={self.device!r}, id={device_id}) failed with MMRESULT={rc}")
        with self._lock:
            self._active_hwo = hwo
        chunk_bytes = max(block_align, int(sr * self.chunk_ms / 1000) * block_align)
        return winmm, hwo, chunk_bytes

    @staticmethod
    def _drain_prepared(
        winmm: Any,
        hwo: ctypes.c_void_p,
        prepared: list[tuple[Any, _WAVEHDR_OUT]],
        cancel_event: threading.Event,
        *,
        max_queued: int,
    ) -> bool:
        while len(prepared) >= max_queued:
            if cancel_event.is_set():
                return True
            if prepared[0][1].dwFlags & _WHDR_DONE:
                _, done_hdr = prepared.pop(0)
                winmm.waveOutUnprepareHeader(hwo, ctypes.byref(done_hdr), ctypes.sizeof(_WAVEHDR_OUT))
            else:
                time.sleep(0.004)
        return False

    def _close_wave_out(
        self,
        winmm: Any,
        hwo: ctypes.c_void_p,
        prepared: list[tuple[Any, _WAVEHDR_OUT]],
        interrupted: bool,
    ) -> None:
        if interrupted:
            try:
                winmm.waveOutReset(hwo)
            except Exception:
                pass
        with self._lock:
            if self._active_hwo is hwo:
                self._active_hwo = None
        for _, rem_hdr in prepared:
            winmm.waveOutUnprepareHeader(hwo, ctypes.byref(rem_hdr), ctypes.sizeof(_WAVEHDR_OUT))
        winmm.waveOutClose(hwo)

    def _submit_pcm_slices(
        self,
        winmm: Any,
        hwo: ctypes.c_void_p,
        pcm: bytes,
        chunk_bytes: int,
        prepared: list[tuple[Any, _WAVEHDR_OUT]],
        cancel_event: threading.Event,
        *,
        max_queued: int = 3,
    ) -> bool:
        for offset in range(0, len(pcm), chunk_bytes):
            if cancel_event.is_set():
                return True
            piece = scale_pcm16_volume(pcm[offset : offset + chunk_bytes], self.get_volume())
            buf = ctypes.create_string_buffer(piece, len(piece))
            hdr = _WAVEHDR_OUT(lpData=ctypes.cast(buf, ctypes.c_void_p), dwBufferLength=len(piece))
            winmm.waveOutPrepareHeader(hwo, ctypes.byref(hdr), ctypes.sizeof(_WAVEHDR_OUT))
            winmm.waveOutWrite(hwo, ctypes.byref(hdr), ctypes.sizeof(_WAVEHDR_OUT))
            prepared.append((buf, hdr))
            if self._drain_prepared(winmm, hwo, prepared, cancel_event, max_queued=max_queued):
                return True
        return False

    def play(self, audio: SynthesizedAudio, cancel_event: threading.Event) -> bool:
        if cancel_event.is_set():
            return False
        if os.name != "nt":
            raise RuntimeError("WinMMWaveOutPlayer is only supported on Windows")

        pcm, sr, ch = decode_audio_to_pcm16(
            audio.audio_bytes,
            audio.format,
            target_sample_rate=audio.sample_rate or 24000,
            target_channels=audio.channels or 1,
        )
        if not pcm or cancel_event.is_set():
            return not cancel_event.is_set()

        winmm, hwo, chunk_bytes = self._open_wave_out(sr, ch)
        prepared: list[tuple[Any, _WAVEHDR_OUT]] = []
        interrupted = False
        try:
            interrupted = self._submit_pcm_slices(winmm, hwo, pcm, chunk_bytes, prepared, cancel_event, max_queued=3)
            if not interrupted:
                interrupted = self._drain_prepared(winmm, hwo, prepared, cancel_event, max_queued=1)
        finally:
            self._close_wave_out(winmm, hwo, prepared, interrupted)

        return not interrupted

    def play_stream(
        self,
        chunks: Iterator[tuple[bytes, int, int]],
        cancel_event: threading.Event,
    ) -> tuple[bool, float, float]:
        """Stream PCM16 chunks into waveOut ring buffers; returns ``(completed, duration_sec, ttfa_sec)``."""
        if cancel_event.is_set():
            return False, 0.0, 0.0
        if os.name != "nt":
            raise RuntimeError("WinMMWaveOutPlayer is only supported on Windows")

        stream_t0 = time.perf_counter()
        ttfa_sec = 0.0
        total_frames = 0
        opened_sr = 0
        winmm: Any = None
        hwo: ctypes.c_void_p | None = None
        chunk_bytes = 1920
        prepared: list[tuple[Any, _WAVEHDR_OUT]] = []
        interrupted = False

        try:
            for pcm, sr, ch in chunks:
                if cancel_event.is_set():
                    interrupted = True
                    break
                if not pcm:
                    continue
                if hwo is None:
                    winmm, hwo, chunk_bytes = self._open_wave_out(int(sr), int(ch))
                    opened_sr = int(sr)
                    ttfa_sec = round(time.perf_counter() - stream_t0, 4)
                total_frames += len(pcm) // max(1, int(ch) * 2)
                interrupted = self._submit_pcm_slices(
                    winmm, hwo, pcm, chunk_bytes, prepared, cancel_event, max_queued=6
                )
                if interrupted:
                    break
            if hwo is not None and not interrupted:
                interrupted = self._drain_prepared(winmm, hwo, prepared, cancel_event, max_queued=1)
        finally:
            if hwo is not None and winmm is not None:
                self._close_wave_out(winmm, hwo, prepared, interrupted)

        dur_sec = round(total_frames / opened_sr, 4) if opened_sr > 0 else 0.0
        return (not interrupted), dur_sec, ttfa_sec


class MultiDeviceAudioPlayer(AudioPlayer):
    """Mirror a single synthesized audio stream synchronously across multiple output devices
    (e.g. ['default', 'CABLE Input'] for local headphones + VoiceMeeter/KOOK single-account mixing).

    Calling stop() immediately interrupts every active output device in parallel.
    """

    def __init__(self, players: Iterable[AudioPlayer]):
        self.players: list[AudioPlayer] = list(players)
        if not self.players:
            raise ValueError("MultiDeviceAudioPlayer requires at least one output player")

    def set_volume(self, volume: float) -> float:
        v = clamp_voice_volume(volume)
        for p in self.players:
            p.set_volume(v)
        return v

    def get_volume(self) -> float:
        return self.players[0].get_volume()

    def stop(self) -> None:
        for p in self.players:
            try:
                p.stop()
            except Exception:
                pass

    def play(self, audio: SynthesizedAudio, cancel_event: threading.Event) -> bool:
        if cancel_event.is_set():
            return False
        if len(self.players) == 1:
            return self.players[0].play(audio, cancel_event)

        results: list[bool] = [False] * len(self.players)
        errors: list[BaseException | None] = [None] * len(self.players)

        def _worker(idx: int, player: AudioPlayer) -> None:
            try:
                results[idx] = player.play(audio, cancel_event)
            except BaseException as exc:
                errors[idx] = exc

        threads = [
            threading.Thread(target=_worker, args=(i, p), name=f"h2t-out-route-{i}", daemon=True)
            for i, p in enumerate(self.players)
        ]
        for t in threads:
            t.start()
        for t in threads:
            t.join()

        # Raise only if every route failed (so an unplugged virtual cable does not mute headphones)
        if all(e is not None for e in errors):
            raise errors[0]  # type: ignore[misc]
        return any(results) and not cancel_event.is_set()


class SoundDevicePlayer(AudioPlayer):
    """Optional interruptible audio player using sounddevice."""

    def __init__(self, volume: float = 1.0) -> None:
        self._stop_req = threading.Event()
        self._volume: float = clamp_voice_volume(volume)

    def set_volume(self, volume: float) -> float:
        self._volume = clamp_voice_volume(volume)
        return self._volume

    def get_volume(self) -> float:
        return self._volume

    def stop(self) -> None:
        self._stop_req.set()
        try:
            import sounddevice as sd  # type: ignore[import-not-found]

            sd.stop()
        except Exception:
            pass

    def play(self, audio: SynthesizedAudio, cancel_event: threading.Event) -> bool:
        import sounddevice as sd  # type: ignore[import-not-found]

        self._stop_req.clear()
        pcm, sr, ch = decode_audio_to_pcm16(
            audio.audio_bytes,
            audio.format,
            target_sample_rate=audio.sample_rate or 24000,
            target_channels=audio.channels or 1,
        )
        block_bytes = max(ch * 2, int(sr * 0.04) * ch * 2)
        with sd.RawOutputStream(samplerate=sr, channels=ch, dtype="int16") as stream:
            for offset in range(0, len(pcm), block_bytes):
                if cancel_event.is_set() or self._stop_req.is_set():
                    stream.abort()
                    return False
                stream.write(scale_pcm16_volume(pcm[offset : offset + block_bytes], self.get_volume()))
        return True


class NullAudioPlayer(AudioPlayer):
    """Simulated interruptible player for headless runs and unit tests."""

    def __init__(self, simulate_realtime: bool = False, fixed_play_sec: float | None = None, volume: float = 1.0):
        self.simulate_realtime = bool(simulate_realtime)
        self.fixed_play_sec = fixed_play_sec
        self.played: list[SynthesizedAudio] = []
        self.interrupted_count: int = 0
        self._stop_event = threading.Event()
        self._volume: float = clamp_voice_volume(volume)

    def set_volume(self, volume: float) -> float:
        self._volume = clamp_voice_volume(volume)
        return self._volume

    def get_volume(self) -> float:
        return self._volume

    def stop(self) -> None:
        self._stop_event.set()

    def play(self, audio: SynthesizedAudio, cancel_event: threading.Event) -> bool:
        self._stop_event.clear()
        self.played.append(audio)
        wait_sec = self.fixed_play_sec if self.fixed_play_sec is not None else (
            audio.duration_sec if self.simulate_realtime else 0.0
        )
        if wait_sec <= 0.0:
            if cancel_event.is_set() or self._stop_event.is_set():
                self.interrupted_count += 1
                return False
            return True

        deadline = time.perf_counter() + wait_sec
        while time.perf_counter() < deadline:
            if cancel_event.is_set() or self._stop_event.is_set():
                self.interrupted_count += 1
                return False
            time.sleep(0.005)
        return True

    def play_stream(
        self,
        chunks: Iterator[tuple[bytes, int, int]],
        cancel_event: threading.Event,
    ) -> tuple[bool, float, float]:
        self._stop_event.clear()
        stream_t0 = time.perf_counter()
        ttfa_sec = 0.0
        total_frames = 0
        sr_last = 24000
        ch_last = 1
        pcm_buf: list[bytes] = []
        interrupted = False

        for pcm, sr, ch in chunks:
            if cancel_event.is_set() or self._stop_event.is_set():
                interrupted = True
                break
            if not pcm:
                continue
            sr_last = max(1, int(sr))
            ch_last = max(1, int(ch))
            frames = len(pcm) // (ch_last * 2)
            total_frames += frames
            pcm_buf.append(pcm)
            if ttfa_sec == 0.0:
                ttfa_sec = round(time.perf_counter() - stream_t0, 4)
            if self.simulate_realtime and frames > 0:
                wait_s = self.fixed_play_sec if self.fixed_play_sec is not None else (frames / sr_last)
                deadline = time.perf_counter() + wait_s
                while time.perf_counter() < deadline:
                    if cancel_event.is_set() or self._stop_event.is_set():
                        interrupted = True
                        break
                    time.sleep(0.005)
                if interrupted:
                    break

        dur_sec = round(total_frames / sr_last, 4) if total_frames > 0 else 0.0
        if pcm_buf:
            self.played.append(
                SynthesizedAudio(
                    audio_bytes=b"".join(pcm_buf),
                    format="pcm16",
                    sample_rate=sr_last,
                    channels=ch_last,
                    duration_sec=dur_sec,
                    backend="stream",
                )
            )
        if interrupted or cancel_event.is_set() or self._stop_event.is_set():
            self.interrupted_count += 1
            return False, dur_sec, ttfa_sec
        return True, dur_sec, ttfa_sec


# ------------------------------------------------------------ VoiceOutput ---


@dataclass
class _SpeakRequest:
    request_id: str
    text: str
    seat: int
    priority: int
    generation: int
    enqueued_at: float


class VoiceOutput:
    """Async multi-seat interruptible voice output queue with latest-priority anti-backlog."""

    def __init__(
        self,
        backend: TTSBackend | None = None,
        player: AudioPlayer | None = None,
        output_devices: Iterable[str | int] | None = None,
        player_factory: Callable[[str | int], AudioPlayer] | None = None,
        profiles: dict[int, VoiceProfile] | None = None,
        max_pending: int = 2,
        auto_start: bool = True,
        on_utterance_start: Callable[[dict[str, Any]], None] | None = None,
        on_utterance_end: Callable[[dict[str, Any]], None] | None = None,
        volume: float | None = None,
    ):
        self.backend: TTSBackend = backend or EdgeTTSBackend()
        self.output_devices: tuple[str | int, ...] = (
            tuple(output_devices) if output_devices is not None else ("default",)
        )
        init_vol = volume
        if init_vol is None:
            env_vol = str(os.environ.get("H2T_VOICE_VOLUME") or "").strip()
            init_vol = parse_voice_volume_spec(env_vol, 1.0) if env_vol else 1.0
        self._volume: float = clamp_voice_volume(1.0 if init_vol is None else init_vol)
        if player is not None:
            self.player: AudioPlayer = player
        else:
            factory = player_factory or (
                (lambda dev: WinMMWaveOutPlayer(device=dev, volume=self._volume))
                if os.name == "nt"
                else (lambda _dev: NullAudioPlayer(volume=self._volume))
            )
            routes = [factory(dev) for dev in self.output_devices]
            self.player = routes[0] if len(routes) == 1 else MultiDeviceAudioPlayer(routes)
        self.player.set_volume(self._volume)
        self.profiles: dict[int, VoiceProfile] = dict(DEFAULT_CATGIRL_PROFILES)
        if profiles:
            self.profiles.update(profiles)
        self.max_pending = max(1, int(max_pending))
        self.on_utterance_start = on_utterance_start
        self.on_utterance_end = on_utterance_end

        self._lock = threading.Lock()
        self._cv = threading.Condition(self._lock)
        self._pending: deque[_SpeakRequest] = deque()
        self._generation: int = 0
        self._speaking: bool = False
        self._current_cancel = threading.Event()
        self._closed: bool = False

        # Telemetry
        self.spoken_count: int = 0
        self.dropped_backlog_count: int = 0
        self.interrupt_count: int = 0
        self.last_error: str | None = None
        self.history: list[dict[str, Any]] = []

        self._thread: threading.Thread | None = None
        if auto_start:
            self.start()

    def start(self) -> None:
        if self._thread is not None and self._thread.is_alive():
            return
        self._closed = False
        self._thread = threading.Thread(target=self._worker_loop, name="h2t-voice-output", daemon=True)
        self._thread.start()

    def close(self) -> None:
        self.interrupt(reason="close")
        with self._cv:
            self._closed = True
            self._cv.notify_all()
        if self._thread is not None and self._thread.is_alive():
            self._thread.join(timeout=2.5)
        self.backend.close()

    def get_profile(self, seat: int) -> VoiceProfile:
        return self.profiles.get(int(seat), self.profiles.get(1, DEFAULT_CATGIRL_PROFILES[1]))

    def set_profile(self, seat: int, profile: VoiceProfile) -> None:
        self.profiles[int(seat)] = profile

    def get_volume(self) -> float:
        with self._lock:
            return self._volume

    def set_volume(self, volume: float) -> float:
        v = clamp_voice_volume(volume)
        with self._lock:
            self._volume = v
        self.player.set_volume(v)
        return v

    def adjust_volume(self, spec: Any) -> float | None:
        """Adjust TTS playback volume from a float (0.0~2.0 / 0~200%), or 'up'/'down'/'mute'/'normal'."""
        resolved = parse_voice_volume_spec(spec, current=self.get_volume())
        if resolved is None:
            return None
        return self.set_volume(resolved)

    def is_speaking(self) -> bool:
        with self._lock:
            return self._speaking

    def pending_count(self) -> int:
        with self._lock:
            return len(self._pending)

    def speak(
        self,
        text: str,
        seat: int = 1,
        priority: int = 0,
        interrupt_current: bool = False,
    ) -> str:
        """Enqueue an utterance for a seat. Enforces latest-priority anti-backlog."""
        clean = str(text or "").strip()
        if not clean:
            return ""
        req_id = f"tts_{int(time.time() * 1000)}_{uuid.uuid4().hex[:6]}"
        with self._cv:
            if interrupt_current:
                self._generation += 1
                self._pending.clear()
                self._current_cancel.set()
                self.player.stop()
                self.interrupt_count += 1
            elif int(priority) >= 2 and self._pending:
                # High-priority user voice replies evict stale queued lower-priority lines
                kept = deque(item for item in self._pending if item.priority >= int(priority))
                dropped = len(self._pending) - len(kept)
                if dropped > 0:
                    self._pending = kept
                    self.dropped_backlog_count += dropped

            # Latest-priority anti-backlog: keep queue bounded to max_pending
            while len(self._pending) >= self.max_pending:
                # Drop oldest lowest-priority item so newest speech is never stale
                drop_idx = 0
                min_prio = self._pending[0].priority
                for idx, item in enumerate(self._pending):
                    if item.priority < min_prio:
                        min_prio = item.priority
                        drop_idx = idx
                del self._pending[drop_idx]
                self.dropped_backlog_count += 1

            self._pending.append(
                _SpeakRequest(
                    request_id=req_id,
                    text=clean,
                    seat=int(seat),
                    priority=int(priority),
                    generation=self._generation,
                    enqueued_at=time.time(),
                )
            )
            self._cv.notify()
        return req_id

    def interrupt(self, reason: str = "barge_in") -> int:
        """Immediately stop active audio playback and clear pending utterances."""
        with self._cv:
            cleared = len(self._pending)
            self._pending.clear()
            self._generation += 1
            was_speaking = self._speaking
            self._current_cancel.set()
            self.interrupt_count += 1
        self.player.stop()
        return cleared + (1 if was_speaking else 0)

    def wait_idle(self, timeout_sec: float = 5.0) -> bool:
        deadline = time.perf_counter() + timeout_sec
        while time.perf_counter() < deadline:
            with self._lock:
                if not self._speaking and not self._pending:
                    return True
            time.sleep(0.01)
        return False

    def _worker_loop(self) -> None:
        while True:
            with self._cv:
                while not self._pending and not self._closed:
                    self._cv.wait(timeout=0.2)
                if self._closed:
                    return
                req = self._pending.popleft()
                # Check if cancelled before synthesis
                if req.generation != self._generation:
                    continue
                cancel_ev = threading.Event()
                self._current_cancel = cancel_ev
                self._speaking = True

            profile = self.get_profile(req.seat)
            meta = {
                "request_id": req.request_id,
                "seat": req.seat,
                "persona": profile.name,
                "text": req.text,
                "priority": req.priority,
                "backend": self.backend.name,
            }
            if self.on_utterance_start is not None:
                try:
                    self.on_utterance_start(meta)
                except Exception:
                    pass

            completed = False
            try:
                use_stream = (
                    hasattr(self.backend, "supports_streaming")
                    and self.backend.supports_streaming()
                    and hasattr(self.player, "play_stream")
                    and not isinstance(self.player, MultiDeviceAudioPlayer)
                )
                if use_stream:
                    t0 = time.perf_counter()
                    chunks = self.backend.synthesize_stream(req.text, profile, cancel_event=cancel_ev)
                    completed, dur_s, ttfa_s = self.player.play_stream(chunks, cancel_ev)  # type: ignore[attr-defined]
                    with self._lock:
                        stale = cancel_ev.is_set() or (req.generation != self._generation)
                    if stale:
                        completed = False
                    if completed:
                        self.spoken_count += 1
                    gen_s = round(time.perf_counter() - t0, 4)
                    rtf = round(gen_s / max(0.01, dur_s), 4) if dur_s > 0 else 0.0
                    meta.update(
                        {
                            "completed": completed,
                            "interrupted": not completed,
                            "duration_sec": dur_s,
                            "gen_sec": gen_s,
                            "ttfa_sec": ttfa_s,
                            "rtf": rtf,
                            "vram_peak_mb": 0.0,
                            "streaming": True,
                        }
                    )
                else:
                    audio = self.backend.synthesize(req.text, profile)
                    with self._lock:
                        stale = cancel_ev.is_set() or (req.generation != self._generation)
                    if not stale:
                        completed = self.player.play(audio, cancel_ev)
                        if completed:
                            self.spoken_count += 1
                    meta.update(
                        {
                            "completed": completed,
                            "interrupted": not completed,
                            "duration_sec": audio.duration_sec,
                            "gen_sec": audio.gen_sec,
                            "rtf": audio.rtf,
                            "vram_peak_mb": audio.vram_peak_mb,
                        }
                    )
            except Exception as exc:
                self.last_error = str(exc)
                meta["completed"] = False
                meta["error"] = str(exc)
            finally:
                with self._lock:
                    self._speaking = False
                    self.history.append(meta)
                if self.on_utterance_end is not None:
                    try:
                        self.on_utterance_end(meta)
                    except Exception:
                        pass


# ------------------------------------------------- One-line Blackboard API --


def _synthesize_tone_pcm(
    freq_start_hz: float,
    freq_end_hz: float,
    duration_ms: float,
    sample_rate: int = 24000,
    amp: float = 0.22,
    fade_ms: float = 8.0,
) -> list[int]:
    n = max(1, int(round(sample_rate * (duration_ms / 1000.0))))
    fade_n = max(1, min(n // 2, int(round(sample_rate * (fade_ms / 1000.0)))))
    peak = max(1.0, min(30000.0, 32767.0 * amp))
    phase = 0.0
    out: list[int] = []
    for i in range(n):
        frac = i / max(1, n - 1)
        freq = freq_start_hz + (freq_end_hz - freq_start_hz) * frac
        phase += 2.0 * math.pi * freq / sample_rate
        env = 1.0
        if i < fade_n:
            env = (i + 1) / fade_n
        elif i >= n - fade_n:
            env = max(0.0, (n - i) / fade_n)
        out.append(int(round(peak * env * math.sin(phase))))
    return out


def synthesize_ptt_cue(
    kind: Literal["start", "stop", "error"],
    sample_rate: int = 24000,
) -> SynthesizedAudio:
    """Synthesize a crisp, zero-dependency PTT feedback cue WAV ('start' | 'stop' | 'error')."""
    sr = max(8000, int(sample_rate))
    k = str(kind or "").strip().lower()
    samples: list[int] = []
    if k == "start":
        samples.extend(_synthesize_tone_pcm(660.0, 660.0, 55.0, sample_rate=sr, amp=0.22, fade_ms=8.0))
        samples.extend(_synthesize_tone_pcm(880.0, 880.0, 65.0, sample_rate=sr, amp=0.24, fade_ms=8.0))
    elif k == "stop":
        samples.extend(_synthesize_tone_pcm(520.0, 400.0, 65.0, sample_rate=sr, amp=0.20, fade_ms=8.0))
    elif k == "error":
        samples.extend(_synthesize_tone_pcm(300.0, 300.0, 55.0, sample_rate=sr, amp=0.25, fade_ms=8.0))
        samples.extend([0] * max(1, int(round(sr * 0.045))))
        samples.extend(_synthesize_tone_pcm(260.0, 260.0, 75.0, sample_rate=sr, amp=0.25, fade_ms=8.0))
    else:
        raise ValueError(f"Unknown PTT cue kind: {kind!r} (expected 'start'|'stop'|'error')")

    pcm = struct.pack(f"<{len(samples)}h", *samples)
    wav_bytes = pcm16_to_wav_bytes(pcm, sample_rate=sr, channels=1)
    dur = round(len(samples) / sr, 4)
    return SynthesizedAudio(
        audio_bytes=wav_bytes,
        format="wav",
        sample_rate=sr,
        channels=1,
        duration_sec=dur,
        gen_sec=0.0,
        rtf=0.0,
        backend="ptt_cue",
        vram_peak_mb=0.0,
        meta={"cue": k},
    )


def play_ptt_cue_async(
    kind: Literal["start", "stop", "error"],
    player: AudioPlayer | None = None,
    sample_rate: int = 24000,
) -> threading.Thread | None:
    """Play a PTT cue asynchronously in a daemon thread; silently degrades if no audio output exists."""
    try:
        audio = synthesize_ptt_cue(kind, sample_rate=sample_rate)
    except Exception:
        return None

    def _worker() -> None:
        try:
            target = player
            if target is None:
                target = WinMMWaveOutPlayer() if os.name == "nt" else NullAudioPlayer()
            target.play(audio, threading.Event())
        except Exception:
            pass

    t = threading.Thread(target=_worker, name=f"h2t-ptt-cue-{kind}", daemon=True)
    t.start()
    return t


class VoiceIOBridge:
    """Unified bridge connecting StreamingVoiceInput + VoiceOutput + Blackboard + SlowBrain steer."""

    def __init__(
        self,
        blackboard: Blackboard,
        voice_input: StreamingVoiceInput,
        voice_output: VoiceOutput,
        on_steer: Callable[[dict[str, Any]], None] | None = None,
    ):
        self.bb = blackboard
        self.input = voice_input
        self.output = voice_output
        self.on_steer = on_steer

    def start(self, from_wav: str | Path | None = None) -> None:
        self.output.start()
        self.input.start(from_wav=from_wav)

    def stop(self) -> None:
        self.input.stop()
        self.output.close()

    def speak(self, text: str, seat: int = 1, priority: int = 0, interrupt_current: bool = False) -> str:
        return self.output.speak(text, seat=seat, priority=priority, interrupt_current=interrupt_current)

    def interrupt_output(self, reason: str = "manual") -> int:
        return self.output.interrupt(reason=reason)

    def feed_chunk(
        self,
        pcm_bytes: bytes,
        ts: float | None = None,
        ptt_pressed: bool | None = None,
    ) -> list[VoiceUtteranceEvent]:
        return self.input.process_chunk(pcm_bytes, ts=ts, ptt_pressed=ptt_pressed)


def attach_to_blackboard(
    blackboard: Blackboard,
    *,
    on_steer: Callable[[dict[str, Any]], None] | None = None,
    voice_output: VoiceOutput | None = None,
    tts_backend: TTSBackend | None = None,
    audio_player: AudioPlayer | None = None,
    output_devices: Iterable[str | int] | None = None,
    input_config: VoiceInputConfig | None = None,
    asr_backend: StreamingASRBackend | None = None,
    ptt_monitor: PTTKeyMonitor | None = None,
    vad: EnergySileroVAD | None = None,
    live_transport: LiveAudioTransport | None = None,
    on_ptt_change: Callable[[bool], None] | None = None,
) -> VoiceIOBridge:
    """One-line integration helper for run_dual_brain.py.

    Wires:
      - Speech start -> instant barge-in interrupt on VoiceOutput
      - Streaming partials -> Blackboard event [user_voice_partial] + on_steer callback
      - Final transcript -> Blackboard event [user_voice] (with duplicate_of_partial flag)
        + optional voice_index.jsonl entry + on_steer callback
      - Half-duplex echo suppression when VoiceOutput.is_speaking() is True
    """
    out = voice_output or VoiceOutput(
        backend=tts_backend, player=audio_player, output_devices=output_devices
    )
    cfg = input_config or VoiceInputConfig(save_wav=True, save_dir=blackboard.root / "voice")
    if cfg.save_wav and cfg.save_dir is None:
        cfg.save_dir = blackboard.root / "voice"

    def _handle_partial(text: str, meta: dict[str, Any]) -> None:
        payload = dict(meta)
        payload["kind"] = "user_voice_partial"
        blackboard.push_event(
            kind="user_voice_partial",
            summary=f"[user_voice_partial] {text}",
            data=payload,
            priority="high",
        )
        if on_steer is not None:
            on_steer(payload)

    def _handle_final(text: str, meta: dict[str, Any]) -> None:
        payload = dict(meta)
        payload["kind"] = "user_voice"
        if payload.get("wav_path"):
            blackboard.append_voice_segment(
                wav_path=payload["wav_path"],
                peak_db=float(payload.get("peak_db", MIN_DB)),
                rms_db=float(payload.get("rms_db", MIN_DB)),
                duration_sec=float(payload.get("duration_sec", 0.0)),
                sample_rate=cfg.sample_rate,
                ts=float(payload.get("ts", time.time())),
                note=text or None,
            )
        prio = "normal" if payload.get("duplicate_of_partial") else "urgent"
        blackboard.push_event(
            kind="user_voice",
            summary=f"[user_voice] {text}",
            data=payload,
            priority=prio,
        )
        if on_steer is not None:
            on_steer(payload)

    inp = StreamingVoiceInput(
        config=cfg,
        asr_backend=asr_backend,
        voice_output=out,
        ptt_monitor=ptt_monitor,
        vad=vad,
        live_transport=live_transport,
        on_partial=_handle_partial,
        on_final=_handle_final,
        on_ptt_change=on_ptt_change,
    )
    return VoiceIOBridge(blackboard=blackboard, voice_input=inp, voice_output=out, on_steer=on_steer)
