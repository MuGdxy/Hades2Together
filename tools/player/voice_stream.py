"""Always-on voice capture stream with dBFS silence filtering (D094).

Continuously reads mono 16-bit PCM frames from either:
  - A real Windows microphone via Win32 winmm.dll (waveIn*, zero external deps)
    or sounddevice if installed;
  - A WAV file (`--from-wav`) for deterministic replay/testing;
  - A synthetic PCM frame generator (`VoiceFilter`) for unit tests.

Frames whose RMS energy is below `threshold_db` (default -35.0 dBFS) are
dropped as silence/ambient noise. Contiguous high-dBFS speech bursts (with
configurable pre-roll, hangover, min/max duration) are saved as 16-bit mono WAV
files and indexed in `blackboard.voice_index_path` (`voice_index.jsonl`) so
fast and slow brains can consume them independently via cursors.
"""

from __future__ import annotations

import argparse
import ctypes
import math
import os
import struct
import sys
import threading
import time
import wave
from collections import deque
from dataclasses import dataclass
from pathlib import Path
from typing import Any, Callable, Iterable

HERE = Path(__file__).resolve().parent
if str(HERE) not in sys.path:
    sys.path.insert(0, str(HERE))

from blackboard import Blackboard, default_state_dir  # noqa: E402

PCM16_MAX = 32768.0
MIN_DB = -120.0


def pcm16_levels_db(pcm_bytes: bytes) -> tuple[float, float]:
    """Compute (rms_db, peak_db) in dBFS for little-endian signed 16-bit PCM."""
    n_samples = len(pcm_bytes) // 2
    if n_samples <= 0:
        return MIN_DB, MIN_DB
    samples = struct.unpack(f"<{n_samples}h", pcm_bytes[: n_samples * 2])
    sum_sq = 0.0
    peak = 0
    for s in samples:
        a = -s if s < 0 else s
        if a > peak:
            peak = a
        sum_sq += float(s) * float(s)
    rms = math.sqrt(sum_sq / n_samples) / PCM16_MAX
    peak_norm = peak / PCM16_MAX
    rms_db = 20.0 * math.log10(rms) if rms > 1e-6 else MIN_DB
    peak_db = 20.0 * math.log10(peak_norm) if peak_norm > 1e-6 else MIN_DB
    return round(max(MIN_DB, rms_db), 2), round(max(MIN_DB, peak_db), 2)


def write_wav_pcm16(path: Path, pcm_bytes: bytes, sample_rate: int = 16000) -> Path:
    path.parent.mkdir(parents=True, exist_ok=True)
    with wave.open(str(path), "wb") as wf:
        wf.setnchannels(1)
        wf.setsampwidth(2)
        wf.setframerate(sample_rate)
        wf.writeframes(pcm_bytes)
    return path


def read_wav_chunks(path: Path, chunk_ms: int = 100) -> tuple[int, list[bytes]]:
    with wave.open(str(path), "rb") as wf:
        if wf.getsampwidth() != 2:
            raise ValueError(f"Expected 16-bit PCM WAV, got {wf.getsampwidth() * 8}-bit")
        channels = wf.getnchannels()
        sr = wf.getframerate()
        frames_per_chunk = max(1, int(sr * chunk_ms / 1000))
        chunks: list[bytes] = []
        while True:
            raw = wf.readframes(frames_per_chunk)
            if not raw:
                break
            if channels == 1:
                chunks.append(raw)
            else:
                n_total = len(raw) // 2
                vals = struct.unpack(f"<{n_total}h", raw)
                mono = [vals[i] for i in range(0, n_total, channels)]
                chunks.append(struct.pack(f"<{len(mono)}h", *mono))
        return sr, chunks


@dataclass
class VoiceFilterConfig:
    sample_rate: int = 16000
    chunk_ms: int = 100
    threshold_db: float = -35.0
    pre_roll_chunks: int = 2
    hangover_chunks: int = 4
    min_duration_sec: float = 0.25
    max_duration_sec: float = 12.0


class VoiceSegmenter:
    """Stateful dBFS speech segmenter that writes only above-threshold segments."""

    def __init__(
        self,
        blackboard: Blackboard,
        out_dir: Path | None = None,
        config: VoiceFilterConfig | None = None,
        on_segment: Callable[[dict[str, Any]], None] | None = None,
    ):
        self.bb = blackboard
        self.cfg = config or VoiceFilterConfig()
        self.out_dir = out_dir or (self.bb.root / "voice")
        self.out_dir.mkdir(parents=True, exist_ok=True)
        self.on_segment = on_segment

        self._pre_roll: deque[bytes] = deque(maxlen=max(0, self.cfg.pre_roll_chunks))
        self._active_chunks: list[bytes] = []
        self._active_rms_vals: list[float] = []
        self._active_peak_db: float = MIN_DB
        self._silent_tail: int = 0
        self._in_speech: bool = False
        self._seq: int = 0
        self.frames_seen: int = 0
        self.frames_dropped_silent: int = 0
        self.segments_saved: int = 0

    def _active_duration(self) -> float:
        total_bytes = sum(len(c) for c in self._active_chunks)
        return total_bytes / (2.0 * self.cfg.sample_rate)

    def _flush(self, ts: float | None = None) -> dict[str, Any] | None:
        if not self._active_chunks:
            self._reset_active()
            return None
        pcm = b"".join(self._active_chunks)
        duration = len(pcm) / (2.0 * self.cfg.sample_rate)
        rms_db, peak_db = pcm16_levels_db(pcm)
        peak_db = max(peak_db, self._active_peak_db)
        self._reset_active()
        if duration < self.cfg.min_duration_sec or rms_db < self.cfg.threshold_db - 6.0:
            return None
        self._seq += 1
        stamp = ts if ts is not None else time.time()
        wav_path = self.out_dir / f"seg_{int(stamp * 1000)}_{self._seq:04d}.wav"
        write_wav_pcm16(wav_path, pcm, sample_rate=self.cfg.sample_rate)
        entry = self.bb.append_voice_segment(
            wav_path=wav_path,
            peak_db=peak_db,
            rms_db=rms_db,
            duration_sec=duration,
            sample_rate=self.cfg.sample_rate,
            ts=stamp,
        )
        self.segments_saved += 1
        if self.on_segment:
            self.on_segment(entry)
        return entry

    def _reset_active(self) -> None:
        self._active_chunks = []
        self._active_rms_vals = []
        self._active_peak_db = MIN_DB
        self._silent_tail = 0
        self._in_speech = False

    def feed(self, pcm_bytes: bytes, ts: float | None = None) -> dict[str, Any] | None:
        """Feed one PCM16 mono chunk; returns indexed segment dict if one completed."""
        self.frames_seen += 1
        rms_db, peak_db = pcm16_levels_db(pcm_bytes)
        loud = rms_db >= self.cfg.threshold_db

        if not self._in_speech:
            if loud:
                self._in_speech = True
                self._active_chunks = list(self._pre_roll) + [pcm_bytes]
                self._active_rms_vals = [rms_db]
                self._active_peak_db = peak_db
                self._silent_tail = 0
                self._pre_roll.clear()
                if self._active_duration() >= self.cfg.max_duration_sec:
                    return self._flush(ts=ts)
            else:
                self.frames_dropped_silent += 1
                self._pre_roll.append(pcm_bytes)
            return None

        # Currently inside an active speech burst
        self._active_chunks.append(pcm_bytes)
        if loud:
            self._active_rms_vals.append(rms_db)
            self._active_peak_db = max(self._active_peak_db, peak_db)
            self._silent_tail = 0
        else:
            self._silent_tail += 1

        if self._active_duration() >= self.cfg.max_duration_sec:
            return self._flush(ts=ts)
        if self._silent_tail >= self.cfg.hangover_chunks:
            return self._flush(ts=ts)
        return None

    def close(self, ts: float | None = None) -> dict[str, Any] | None:
        if self._in_speech:
            return self._flush(ts=ts)
        return None


# ------------------------------------------------ Windows winmm mic capture --

class _WAVEFORMATEX(ctypes.Structure):
    _fields_ = [
        ("wFormatTag", ctypes.c_uint16),
        ("nChannels", ctypes.c_uint16),
        ("nSamplesPerSec", ctypes.c_uint32),
        ("nAvgBytesPerSec", ctypes.c_uint32),
        ("nBlockAlign", ctypes.c_uint16),
        ("wBitsPerSample", ctypes.c_uint16),
        ("cbSize", ctypes.c_uint16),
    ]


class _WAVEHDR(ctypes.Structure):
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


def iter_winmm_mic_chunks(
    sample_rate: int = 16000,
    chunk_ms: int = 100,
    stop_event: threading.Event | None = None,
) -> Iterable[bytes]:
    """Yield 16-bit mono PCM chunks from the default Windows microphone via winmm.dll."""
    if os.name != "nt":
        raise RuntimeError("winmm microphone capture is only supported on Windows")
    winmm = ctypes.windll.winmm
    num_devs = int(winmm.waveInGetNumDevs())
    if num_devs <= 0:
        raise RuntimeError("no Windows audio capture device found (waveInGetNumDevs=0)")

    wfx = _WAVEFORMATEX(
        wFormatTag=_WAVE_FORMAT_PCM,
        nChannels=1,
        nSamplesPerSec=sample_rate,
        nAvgBytesPerSec=sample_rate * 2,
        nBlockAlign=2,
        wBitsPerSample=16,
        cbSize=0,
    )
    hwi = ctypes.c_void_p()
    rc = winmm.waveInOpen(ctypes.byref(hwi), _WAVE_MAPPER, ctypes.byref(wfx), 0, 0, 0)
    if rc != 0:
        raise RuntimeError(f"waveInOpen failed with MMRESULT={rc}")

    buf_bytes = max(320, int(sample_rate * chunk_ms / 1000) * 2)
    n_bufs = 4
    raw_bufs = [ctypes.create_string_buffer(buf_bytes) for _ in range(n_bufs)]
    headers = []
    for buf in raw_bufs:
        hdr = _WAVEHDR(lpData=ctypes.cast(buf, ctypes.c_void_p), dwBufferLength=buf_bytes)
        winmm.waveInPrepareHeader(hwi, ctypes.byref(hdr), ctypes.sizeof(_WAVEHDR))
        winmm.waveInAddBuffer(hwi, ctypes.byref(hdr), ctypes.sizeof(_WAVEHDR))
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
                winmm.waveInAddBuffer(hwi, ctypes.byref(hdr), ctypes.sizeof(_WAVEHDR))
                idx = (idx + 1) % n_bufs
                if chunk:
                    yield chunk
            else:
                time.sleep(0.015)
    finally:
        winmm.waveInReset(hwi)
        for _buf, hdr in headers:
            winmm.waveInUnprepareHeader(hwi, ctypes.byref(hdr), ctypes.sizeof(_WAVEHDR))
        winmm.waveInClose(hwi)


class VoiceStreamThread:
    """Background daemon wrapper around VoiceSegmenter for run_dual_brain.py."""

    def __init__(
        self,
        blackboard: Blackboard,
        config: VoiceFilterConfig | None = None,
        from_wav: Path | None = None,
    ):
        self.bb = blackboard
        self.cfg = config or VoiceFilterConfig()
        self.from_wav = from_wav
        self.segmenter = VoiceSegmenter(blackboard, config=self.cfg)
        self.stop_event = threading.Event()
        self.thread: threading.Thread | None = None
        self.status: str = "init"
        self.error: str | None = None

    def start(self) -> None:
        self.thread = threading.Thread(target=self._run, name="h2t-voice-stream", daemon=True)
        self.thread.start()

    def stop(self) -> None:
        self.stop_event.set()
        if self.thread and self.thread.is_alive():
            self.thread.join(timeout=2.0)

    def _run(self) -> None:
        try:
            if self.from_wav is not None:
                self.status = "replay_wav"
                sr, chunks = read_wav_chunks(self.from_wav, chunk_ms=self.cfg.chunk_ms)
                self.cfg.sample_rate = sr
                for chunk in chunks:
                    if self.stop_event.is_set():
                        break
                    self.segmenter.feed(chunk)
                self.segmenter.close()
                self.status = "done"
                return
            self.status = "listening_mic"
            for chunk in iter_winmm_mic_chunks(
                sample_rate=self.cfg.sample_rate,
                chunk_ms=self.cfg.chunk_ms,
                stop_event=self.stop_event,
            ):
                self.segmenter.feed(chunk)
            self.segmenter.close()
            self.status = "stopped"
        except Exception as exc:
            self.error = str(exc)
            self.status = "unavailable"


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="H2T D094 always-on voice stream with dBFS filter.")
    parser.add_argument("--state-dir", default=None, help="Blackboard directory (default H2T_PLAYER_STATE_DIR / AGENT_SERVER_TMP)")
    parser.add_argument("--threshold-db", type=float, default=-35.0, help="RMS dBFS threshold to retain speech (default -35.0)")
    parser.add_argument("--sample-rate", type=int, default=16000)
    parser.add_argument("--chunk-ms", type=int, default=100)
    parser.add_argument("--from-wav", default=None, help="Process a WAV file instead of live microphone")
    parser.add_argument("--seconds", type=float, default=0.0, help="Stop automatically after N seconds (0 = until Ctrl+C)")
    args = parser.parse_args(argv)

    bb = Blackboard(args.state_dir or default_state_dir())
    cfg = VoiceFilterConfig(
        sample_rate=args.sample_rate,
        chunk_ms=args.chunk_ms,
        threshold_db=args.threshold_db,
    )
    seg = VoiceSegmenter(
        bb,
        config=cfg,
        on_segment=lambda e: print(f"[voice] saved #{e['id']} rms={e['rmsDb']}dB peak={e['peakDb']}dB dur={e['durationSec']}s -> {e['wavPath']}", flush=True),
    )

    if args.from_wav:
        sr, chunks = read_wav_chunks(Path(args.from_wav), chunk_ms=args.chunk_ms)
        cfg.sample_rate = sr
        for ch in chunks:
            seg.feed(ch)
        seg.close()
        print(f"[voice] replay complete: frames={seg.frames_seen} silent_dropped={seg.frames_dropped_silent} saved={seg.segments_saved}")
        return 0

    stop_ev = threading.Event()
    if args.seconds > 0:
        timer = threading.Timer(args.seconds, stop_ev.set)
        timer.daemon = True
        timer.start()
    try:
        for ch in iter_winmm_mic_chunks(sample_rate=args.sample_rate, chunk_ms=args.chunk_ms, stop_event=stop_ev):
            seg.feed(ch)
    except KeyboardInterrupt:
        pass
    except Exception as exc:
        print(f"[voice] mic unavailable ({exc}); exiting cleanly", file=sys.stderr)
        return 0
    finally:
        seg.close()
    print(f"[voice] stopped: frames={seg.frames_seen} silent_dropped={seg.frames_dropped_silent} saved={seg.segments_saved}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
