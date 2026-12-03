"""D106 Catgirl Voice Audition & Benchmark Generator.

Generates Chinese Gemini catgirl voice audition samples across up to 3 TTS tiers
into `$AGENT_SERVER_TMP/catgirl-audition/` (never inside the git repository) and
records latency, audio duration, RTF, peak VRAM, and subjective style notes:

  1. edge-tts (0 VRAM cloud fallback):
     - edge_xiaoyi_catgirl.mp3      (zh-CN-XiaoyiNeural, +15Hz, +8%)
     - edge_xiaoshuang_catgirl.mp3  (zh-CN-XiaoshuangNeural, +10Hz, +5%)
     - edge_xiaoxiao_catgirl.mp3    (zh-CN-XiaoxiaoNeural, +12Hz, +5%)
  2. sherpa-onnx + Kokoro-82M-v1.1-zh (0 VRAM offline CPU ONNX):
     - kokoro_zf_<speaker>.wav      (2 bright/sweet Chinese female speakers)
     (falls back cleanly to vits-melo-tts-zh_en if Kokoro archive is unreachable)
  3. Qwen3-TTS (RTX 5060 8GB friendly local GPU):
     - qwen3_xingguang.wav          (VoiceDesign / CustomVoice for 星光)
     - qwen3_moyuan.wav             (VoiceDesign / CustomVoice for 墨渊)
"""

from __future__ import annotations

import argparse
import json
import os
import re
import sys
import tarfile
import time
import urllib.request
from pathlib import Path
from typing import Any

HERE = Path(__file__).resolve().parent
if str(HERE) not in sys.path:
    sys.path.insert(0, str(HERE))

from voice_io import (  # noqa: E402
    DEFAULT_CATGIRL_PROFILES,
    EdgeTTSBackend,
    Qwen3TTSBackend,
    SherpaKokoroTTSBackend,
    VoiceProfile,
    pcm16_to_wav_bytes,
    wav_bytes_to_pcm16,
)

SENTENCE_A = "哼，这点小怪本喵一爪就拍飞啦！星光，快看看得墨忒尔给了什么好祝福喵~"
SENTENCE_B = "哇，卡戎爷爷这里有好东西呀，墨渊你先别急着冲，等我买完再一起下冥界嘛！"
COMBINED_TEXT = f"{SENTENCE_A}\n{SENTENCE_B}"

KOKORO_V11_INT8_URL = (
    "https://github.com/k2-fsa/sherpa-onnx/releases/download/tts-models/kokoro-int8-multi-lang-v1_1.tar.bz2"
)
KOKORO_V11_FP32_URL = (
    "https://github.com/k2-fsa/sherpa-onnx/releases/download/tts-models/kokoro-multi-lang-v1_1.tar.bz2"
)
KOKORO_V11_ZH_ONLY_URL = (
    "https://github.com/k2-fsa/sherpa-onnx/releases/download/tts-models/kokoro-v1.1-zh.tar.bz2"
)
VITS_MELO_URL = (
    "https://github.com/k2-fsa/sherpa-onnx/releases/download/tts-models/vits-melo-tts-zh_en.tar.bz2"
)

# Official speaker index mapping for kokoro-multi-lang-v1_1 (103 speakers: 0..102):
#   0..2 af_maple/af_sol/bf_vale, 3..57 zf_001..zf_099 (Chinese female), 58..102 zm_*
KOKORO_MULTI_V11_CANDIDATES: list[tuple[str, int, str]] = [
    ("zf_001", 3, "清亮甜美少女音（Kokoro v1.1 zf_001, sid=3，本地纯CPU零显存，适合元气星光）"),
    ("zf_002", 4, "柔亮灵动少女音（Kokoro v1.1 zf_002, sid=4，本地纯CPU零显存，适合傲娇墨渊）"),
]


def default_tmp_root() -> Path:
    env_tmp = os.environ.get("AGENT_SERVER_TMP")
    if env_tmp:
        return Path(env_tmp)
    return Path(os.environ.get("TEMP", ".")) / "h2t-voice-audition"


def default_out_dir() -> Path:
    return default_tmp_root() / "catgirl-audition"


def default_models_dir() -> Path:
    return default_tmp_root() / "models"


def _concat_wav_with_pause(wav_a: bytes, wav_b: bytes, pause_sec: float = 0.35) -> tuple[bytes, int, float]:
    pcm_a, sr_a, ch_a = wav_bytes_to_pcm16(wav_a)
    pcm_b, _sr_b, _ch_b = wav_bytes_to_pcm16(wav_b)
    pause = b"\x00" * (int(sr_a * pause_sec) * ch_a * 2)
    combined = pcm_a + pause + pcm_b
    dur = round(len(combined) / max(1, sr_a * ch_a * 2), 4)
    return pcm16_to_wav_bytes(combined, sample_rate=sr_a, channels=ch_a), sr_a, dur


def _download_with_progress(url: str, dest: Path, timeout_sec: float = 60.0) -> Path:
    dest.parent.mkdir(parents=True, exist_ok=True)
    tmp = dest.with_suffix(dest.suffix + ".part")
    req = urllib.request.Request(url, headers={"User-Agent": "Hades2Together-D106-Audition/1.0"})
    t0 = time.perf_counter()
    with urllib.request.urlopen(req, timeout=timeout_sec) as resp, open(tmp, "wb") as fh:
        total = int(resp.headers.get("Content-Length") or 0)
        got = 0
        last_log = 0.0
        while True:
            chunk = resp.read(256 * 1024)
            if not chunk:
                break
            fh.write(chunk)
            got += len(chunk)
            now = time.perf_counter()
            if now - last_log >= 2.0:
                mb = got / (1024 * 1024)
                pct = f" ({100.0 * got / total:.1f}%)" if total > 0 else ""
                print(f"[download] {dest.name}: {mb:.1f} MB{pct} ({now - t0:.1f}s)", flush=True)
                last_log = now
    os.replace(tmp, dest)
    print(f"[download] done {dest.name}: {dest.stat().st_size / (1024 * 1024):.1f} MB in {time.perf_counter() - t0:.1f}s", flush=True)
    return dest


def ensure_kokoro_model(models_dir: Path, prefer_int8: bool = True) -> tuple[Path, str, str]:
    """Ensure a sherpa-onnx Chinese Kokoro (or VITS fallback) model directory exists in models_dir."""
    candidates = [
        ("kokoro-int8-multi-lang-v1_1", KOKORO_V11_INT8_URL, "kokoro", "model.int8.onnx"),
        ("kokoro-multi-lang-v1_1", KOKORO_V11_FP32_URL, "kokoro", "model.onnx"),
        ("kokoro-v1.1-zh", KOKORO_V11_ZH_ONLY_URL, "kokoro", "model.onnx"),
        ("vits-melo-tts-zh_en", VITS_MELO_URL, "vits", "model.onnx"),
    ]
    if not prefer_int8:
        candidates[0], candidates[1] = candidates[1], candidates[0]

    for folder, _url, mtype, mfile in candidates:
        d = models_dir / folder
        if (d / mfile).is_file() and (d / "tokens.txt").is_file():
            return d, mtype, mfile

    errors: list[str] = []
    for folder, url, mtype, mfile in candidates:
        archive = models_dir / f"{folder}.tar.bz2"
        target_dir = models_dir / folder
        try:
            if not archive.is_file():
                print(f"[kokoro] downloading {url} -> {archive}", flush=True)
                _download_with_progress(url, archive, timeout_sec=60.0)
            print(f"[kokoro] extracting {archive.name} -> {models_dir}", flush=True)
            with tarfile.open(archive, "r:bz2") as tf:
                tf.extractall(path=models_dir)
            if (target_dir / mfile).is_file():
                return target_dir, mtype, mfile
            for alt in ("model.int8.onnx", "model.onnx"):
                if (target_dir / alt).is_file():
                    return target_dir, mtype, alt
        except Exception as exc:
            errors.append(f"{folder}: {exc}")
            print(f"[kokoro] failed {folder}: {exc}", flush=True)
            if archive.is_file() and archive.stat().st_size < 1024 * 1024:
                archive.unlink(missing_ok=True)
    raise RuntimeError("Unable to download/extract any sherpa-onnx TTS model: " + "; ".join(errors))


def _parse_onnx_speaker2id(model_path: Path) -> dict[str, int]:
    """Extract speaker2id metadata embedded inside sherpa-onnx Kokoro ONNX model."""
    try:
        raw = model_path.read_bytes()
        m = re.search(rb"speaker2id.{0,8}?([a-z0-9_]+->\d+(?:,[a-z0-9_]+->\d+)+)", raw)
        if not m:
            return {}
        pairs = m.group(1).decode("utf-8", errors="ignore").split(",")
        out: dict[str, int] = {}
        for p in pairs:
            if "->" in p:
                name, idx = p.split("->", 1)
                if idx.isdigit():
                    out[name.strip()] = int(idx)
        return out
    except Exception:
        return {}


def _resolve_kokoro_speakers(model_dir: Path, model_type: str, model_file: str = "model.onnx") -> list[tuple[str, int, str]]:
    """Inspect ONNX metadata in model_dir to pick 2 bright/sweet Chinese female speakers."""
    if model_type == "vits":
        return [
            ("vits_melo_zh_fast", 0, "清晰轻快中文女声（vits-melo-tts-zh_en speed=1.10，本地纯CPU零显存）"),
            ("vits_melo_zh_soft", 0, "柔和自然中文女声（vits-melo-tts-zh_en speed=1.00，本地纯CPU零显存）"),
        ]
    sp2id = _parse_onnx_speaker2id(model_dir / model_file)
    if sp2id:
        picked: list[tuple[str, int, str]] = []
        for preferred, desc in (
            ("zf_001", "清亮甜美少女音（Kokoro v1.1 zf_001，本地纯CPU零显存，适合元气星光）"),
            ("zf_002", "柔亮灵动少女音（Kokoro v1.1 zf_002，本地纯CPU零显存，适合傲娇墨渊）"),
        ):
            if preferred in sp2id:
                picked.append((preferred, sp2id[preferred], desc))
        if len(picked) == 2:
            return picked
    return list(KOKORO_MULTI_V11_CANDIDATES)


def run_edge_audition(out_dir: Path) -> list[dict[str, Any]]:
    backend = EdgeTTSBackend()
    if not backend.is_available():
        return [{"backend": "edge_tts", "status": "unavailable", "error": "edge-tts not installed"}]

    specs = [
        (
            "edge_xiaoyi_catgirl.mp3",
            VoiceProfile(
                seat=1,
                name="星光-晓伊猫娘",
                edge_voice="zh-CN-XiaoyiNeural",
                edge_pitch="+15Hz",
                edge_rate="+8%",
            ),
            "元气俏皮甜美少女音（晓伊 +15Hz +8%，活泼感最强、尾音清脆，推荐星光默认声线）",
        ),
        (
            "edge_xiaoshuang_catgirl.mp3",
            VoiceProfile(
                seat=1,
                name="星光-晓双萝莉猫娘",
                edge_voice="zh-CN-XiaoshuangNeural",
                edge_pitch="+10Hz",
                edge_rate="+5%",
            ),
            "软萌幼态童声少女音（晓双 +10Hz +5%，撒娇软糯感最强、最偏萝莉猫娘）",
        ),
        (
            "edge_xiaoyi_loli_catgirl.mp3",
            VoiceProfile(
                seat=1,
                name="星光-晓伊高音软萌猫娘",
                edge_voice="zh-CN-XiaoyiNeural",
                edge_pitch="+22Hz",
                edge_rate="+10%",
            ),
            "软萌萝莉高音猫娘（晓伊 +22Hz +10%，替代已下线 Edge 公共接口的 XiaoshuangNeural）",
        ),
        (
            "edge_hsiaoyu_catgirl.mp3",
            VoiceProfile(
                seat=2,
                name="墨渊-晓臻软糯猫娘",
                edge_voice="zh-TW-HsiaoYuNeural",
                edge_pitch="+12Hz",
                edge_rate="+6%",
            ),
            "软糯甜系湾妹猫娘（zh-TW-HsiaoYuNeural +12Hz +6%，语气软绵撒娇感强）",
        ),
        (
            "edge_xiaoxiao_catgirl.mp3",
            VoiceProfile(
                seat=2,
                name="墨渊-晓晓猫娘",
                edge_voice="zh-CN-XiaoxiaoNeural",
                edge_pitch="+12Hz",
                edge_rate="+5%",
            ),
            "清甜自然轻御少女音（晓晓 +12Hz +5%，吐字最自然清晰、带温柔傲娇感，推荐墨渊默认声线）",
        ),
    ]

    results: list[dict[str, Any]] = []
    for filename, profile, style in specs:
        target = out_dir / filename
        try:
            audio = backend.synthesize(COMBINED_TEXT, profile)
            target.write_bytes(audio.audio_bytes)
            rec = {
                "backend": "edge_tts",
                "status": "ok",
                "file": str(target.resolve()),
                "filename": filename,
                "voice": profile.edge_voice,
                "params": f"pitch={profile.edge_pitch}, rate={profile.edge_rate}",
                "gen_sec": audio.gen_sec,
                "duration_sec": audio.duration_sec,
                "rtf": audio.rtf,
                "vram_peak_mb": 0.0,
                "size_bytes": len(audio.audio_bytes),
                "style": style,
            }
            print(
                f"[edge_tts] {filename}: gen={audio.gen_sec:.2f}s dur={audio.duration_sec:.2f}s "
                f"rtf={audio.rtf:.3f} vram=0MB -> {target}",
                flush=True,
            )
            results.append(rec)
        except Exception as exc:
            print(f"[edge_tts] FAILED {filename}: {exc}", flush=True)
            results.append(
                {
                    "backend": "edge_tts",
                    "status": "error",
                    "filename": filename,
                    "voice": profile.edge_voice,
                    "error": str(exc),
                }
            )
    return results


def run_kokoro_audition(out_dir: Path, models_dir: Path, num_threads: int = 4) -> list[dict[str, Any]]:
    try:
        import sherpa_onnx  # noqa: F401
    except ImportError:
        return [{"backend": "sherpa_kokoro", "status": "unavailable", "error": "sherpa-onnx not installed"}]

    try:
        model_dir, model_type, model_file = ensure_kokoro_model(models_dir)
    except Exception as exc:
        return [{"backend": "sherpa_kokoro", "status": "error", "error": str(exc)}]

    backend = SherpaKokoroTTSBackend(
        model_dir=model_dir,
        model_type=model_type,  # type: ignore[arg-type]
        model_file=model_file,
        num_threads=num_threads,
        provider="cpu",
    )
    speakers = _resolve_kokoro_speakers(model_dir, model_type, model_file=model_file)
    results: list[dict[str, Any]] = []

    for idx, (sp_label, sid, style) in enumerate(speakers):
        speed = 1.08 if idx == 0 else 1.02
        filename = f"kokoro_{sp_label}.wav"
        target = out_dir / filename
        profile = VoiceProfile(
            seat=idx + 1,
            name=f"Kokoro-{sp_label}",
            kokoro_sid=sid,
            kokoro_speed=speed,
        )
        try:
            a = backend.synthesize(SENTENCE_A, profile)
            b = backend.synthesize(SENTENCE_B, profile)
            wav_bytes, sr, dur = _concat_wav_with_pause(a.audio_bytes, b.audio_bytes, pause_sec=0.35)
            gen_sec = round(a.gen_sec + b.gen_sec, 4)
            rtf = round(gen_sec / max(0.01, dur), 4)
            target.write_bytes(wav_bytes)
            rec = {
                "backend": "sherpa_kokoro",
                "status": "ok",
                "file": str(target.resolve()),
                "filename": filename,
                "voice": f"{model_dir.name} ({sp_label}, sid={sid})",
                "params": f"speed={speed}, threads={num_threads}, cpu",
                "gen_sec": gen_sec,
                "duration_sec": dur,
                "rtf": rtf,
                "vram_peak_mb": 0.0,
                "sample_rate": sr,
                "size_bytes": len(wav_bytes),
                "style": style,
            }
            print(
                f"[sherpa_kokoro] {filename}: gen={gen_sec:.2f}s dur={dur:.2f}s "
                f"rtf={rtf:.3f} vram=0MB -> {target}",
                flush=True,
            )
            results.append(rec)
        except Exception as exc:
            print(f"[sherpa_kokoro] FAILED {filename}: {exc}", flush=True)
            results.append(
                {
                    "backend": "sherpa_kokoro",
                    "status": "error",
                    "filename": filename,
                    "voice": f"{model_dir.name} (sid={sid})",
                    "error": str(exc),
                }
            )
    return results


def run_qwen3_audition(
    out_dir: Path,
    model_id: str = "Qwen/Qwen3-TTS-12Hz-1.7B-VoiceDesign",
    mode: str = "voice_design",
    device: str = "cuda:0",
    dtype: str = "bfloat16",
) -> list[dict[str, Any]]:
    backend = Qwen3TTSBackend(
        model_id=model_id,
        mode=mode,  # type: ignore[arg-type]
        device=device,
        dtype=dtype,
    )
    if not backend.is_available():
        return [
            {
                "backend": "qwen3_tts",
                "status": "unavailable",
                "model_id": model_id,
                "error": "qwen-tts or torch not installed in current Python environment",
            }
        ]

    specs = [
        (
            "qwen3_xingguang.wav",
            DEFAULT_CATGIRL_PROFILES[1],
            "高表现力定制元气猫娘声线（星光：清亮甜美、情绪饱满、俏皮尾音）",
        ),
        (
            "qwen3_moyuan.wav",
            DEFAULT_CATGIRL_PROFILES[2],
            "高表现力定制慵懒傲娇猫娘声线（墨渊：清甜柔亮、慵懒小傲娇、自然细腻）",
        ),
    ]

    results: list[dict[str, Any]] = []
    for filename, profile, style in specs:
        target = out_dir / filename
        try:
            a = backend.synthesize(SENTENCE_A, profile)
            b = backend.synthesize(SENTENCE_B, profile)
            wav_bytes, sr, dur = _concat_wav_with_pause(a.audio_bytes, b.audio_bytes, pause_sec=0.35)
            gen_sec = round(a.gen_sec + b.gen_sec, 4)
            rtf = round(gen_sec / max(0.01, dur), 4)
            vram_peak = max(a.vram_peak_mb, b.vram_peak_mb)
            target.write_bytes(wav_bytes)
            rec = {
                "backend": "qwen3_tts",
                "status": "ok",
                "file": str(target.resolve()),
                "filename": filename,
                "voice": f"{model_id} ({profile.name})",
                "params": f"mode={mode}, device={device}, dtype={dtype}",
                "gen_sec": gen_sec,
                "duration_sec": dur,
                "rtf": rtf,
                "vram_peak_mb": vram_peak,
                "sample_rate": sr,
                "size_bytes": len(wav_bytes),
                "style": style,
            }
            print(
                f"[qwen3_tts] {filename}: gen={gen_sec:.2f}s dur={dur:.2f}s "
                f"rtf={rtf:.3f} vram={vram_peak:.1f}MB -> {target}",
                flush=True,
            )
            results.append(rec)
        except Exception as exc:
            print(f"[qwen3_tts] FAILED {filename}: {exc}", flush=True)
            results.append(
                {
                    "backend": "qwen3_tts",
                    "status": "error",
                    "filename": filename,
                    "voice": f"{model_id} ({profile.name})",
                    "error": str(exc),
                }
            )
    return results


def merge_and_save_summary(out_dir: Path, new_results: list[dict[str, Any]]) -> tuple[Path, Path]:
    json_path = out_dir / "audition_benchmark.json"
    md_path = out_dir / "audition_summary.md"

    existing: list[dict[str, Any]] = []
    if json_path.is_file():
        try:
            payload = json.loads(json_path.read_text(encoding="utf-8"))
            if isinstance(payload, dict) and isinstance(payload.get("samples"), list):
                existing = payload["samples"]
        except Exception:
            existing = []

    ran_backends = {r.get("backend") for r in new_results if r.get("backend")}
    merged = [r for r in existing if r.get("backend") not in ran_backends] + new_results

    doc = {
        "updated_at": time.strftime("%Y-%m-%d %H:%M:%S"),
        "sentences": {"A": SENTENCE_A, "B": SENTENCE_B},
        "out_dir": str(out_dir.resolve()),
        "samples": merged,
    }
    json_path.write_text(json.dumps(doc, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")

    lines = [
        "# D106 中文 Gemini 猫娘声线试听基准表",
        "",
        f"- 试听句 A（元气战斗/祝福）：`{SENTENCE_A}`",
        f"- 试听句 B（慵懒/商店互动）：`{SENTENCE_B}`",
        f"- 输出目录：`{out_dir.resolve()}`",
        "",
        "| 后端 | 文件 | 音色/配置 | 生成耗时 (s) | 音频时长 (s) | RTF | 峰值显存 (MB) | 主观风格特征 / 状态 |",
        "|---|---|---|---:|---:|---:|---:|---|",
    ]
    for r in merged:
        if r.get("status") == "ok":
            lines.append(
                f"| `{r['backend']}` | `{r['filename']}` | {r.get('voice', '')} ({r.get('params', '')}) "
                f"| {r['gen_sec']:.2f} | {r['duration_sec']:.2f} | {r['rtf']:.3f} "
                f"| {r['vram_peak_mb']:.1f} | {r.get('style', '')} |"
            )
        else:
            lines.append(
                f"| `{r.get('backend', '')}` | `{r.get('filename', '-')}` | {r.get('voice', r.get('model_id', '-'))} "
                f"| - | - | - | - | **{r.get('status')}**: {r.get('error', '')} |"
            )
    md_path.write_text("\n".join(lines) + "\n", encoding="utf-8")
    return json_path, md_path


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="H2T D106 Catgirl Voice Audition & Benchmark Generator.")
    parser.add_argument(
        "--backends",
        default="edge,kokoro",
        help="Comma-separated backends to run: edge,kokoro,qwen3 (default: edge,kokoro)",
    )
    parser.add_argument("--out-dir", default=None, help="Output directory (default: $AGENT_SERVER_TMP/catgirl-audition)")
    parser.add_argument("--models-dir", default=None, help="Model cache dir (default: $AGENT_SERVER_TMP/models)")
    parser.add_argument("--threads", type=int, default=4, help="CPU threads for sherpa-onnx")
    parser.add_argument("--qwen3-model", default="Qwen/Qwen3-TTS-12Hz-1.7B-VoiceDesign")
    parser.add_argument("--qwen3-mode", choices=["voice_design", "custom_voice"], default="voice_design")
    parser.add_argument("--qwen3-device", default="cuda:0")
    parser.add_argument("--qwen3-dtype", default="bfloat16")
    args = parser.parse_args(argv)

    out_dir = Path(args.out_dir) if args.out_dir else default_out_dir()
    models_dir = Path(args.models_dir) if args.models_dir else default_models_dir()
    out_dir.mkdir(parents=True, exist_ok=True)
    models_dir.mkdir(parents=True, exist_ok=True)

    selected = [b.strip().lower() for b in args.backends.split(",") if b.strip()]
    results: list[dict[str, Any]] = []

    if "edge" in selected:
        results.extend(run_edge_audition(out_dir))
    if "kokoro" in selected:
        results.extend(run_kokoro_audition(out_dir, models_dir=models_dir, num_threads=args.threads))
    if "qwen3" in selected:
        results.extend(
            run_qwen3_audition(
                out_dir,
                model_id=args.qwen3_model,
                mode=args.qwen3_mode,
                device=args.qwen3_device,
                dtype=args.qwen3_dtype,
            )
        )

    json_path, md_path = merge_and_save_summary(out_dir, results)
    print(f"[audition] wrote summary: {json_path} and {md_path}", flush=True)
    ok_count = sum(1 for r in results if r.get("status") == "ok")
    return 0 if ok_count > 0 else 1


if __name__ == "__main__":
    raise SystemExit(main())
