"""H2T party voice bus (D114): text-bandwidth voice chat for every client.

Raw party audio is never transmitted. Each client runs local ASR and sends only tiny
text events; each client renders the speech it wants to hear with a local TTS model
in the speaker's own voice, described once per seat by a ``h2t-voice-prompt-v1``
descriptor. The same bus serves clients with no Agent and clients hosting 1..N
Agent players.

Wire events (UTF-8 JSON, ``v`` = 1, ``origin`` = sending endpoint id)::

    voice_descriptor  {seat, senderName, voicePreset, voicePrompt, fallbackVoice,
                       voiceHash, language, kind, hello}   -- on join / voice change
    interim           {utteranceId, seat, senderName, text, [done]}
                                                          -- throttled live caption
    final             {utteranceId, seat, senderName, voiceHash, text, source,
                       [replyTo], [depth]}                -- chat history + Agent push

``interim`` only refreshes the caption bar; ``final`` lands in history, wakes
subscribed Agents (``addressed`` when their name is mentioned) and may be spoken
according to the local ``PlaybackPolicy`` (``agents_only`` / ``everyone`` / ``off``,
muted seats, ``skip_self``). GPU clients voice remote seats with Qwen3-TTS
VoiceDesign from ``voicePrompt`` (profiles cached per ``voiceHash``); CPU clients
fall back to ``fallbackVoice.kokoro`` then ``fallbackVoice.edge``.

Transports: ``InMemoryPartyHub`` (tests, one process), ``LoopbackTransport.pair()``
(two endpoints, no hub), ``JsonlFileTransport`` (append-only shared log that a
launcher, TCP/SDR chat frame relay or Rust CLI can tail and append to).

CLI::

    python tools/player/party_voice_bus.py say --log FILE --seat N --name NAME --voice ID TEXT [--source text|agent] [--json]
    python tools/player/party_voice_bus.py tail --log FILE [--json]
"""

from __future__ import annotations

import abc
import argparse
import json
import os
import re
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Callable, Iterable, Literal, Mapping, Sequence

_HERE = Path(__file__).resolve().parent
if str(_HERE) not in sys.path:
    sys.path.insert(0, str(_HERE))

import voice_pack  # noqa: E402
from voice_pack import (  # noqa: E402
    HASH_RE,
    LANGUAGE_RE,
    VoicePack,
    VoicePackError,
    compute_voice_hash,
    qwen3_language_for,
    resolve_kokoro_sid,
)
from voice_io import (  # noqa: E402
    SynthesizedAudio,
    TTSBackend,
    VoiceOutput,
    VoiceProfile,
)

WIRE_VERSION = 1
EVENT_DESCRIPTOR = "voice_descriptor"
EVENT_INTERIM = "interim"
EVENT_FINAL = "final"
EVENT_TYPES = (EVENT_DESCRIPTOR, EVENT_INTERIM, EVENT_FINAL)
SOURCES = ("voice", "text", "agent")
KINDS = ("human", "agent")
PLAYBACK_MODES = ("agents_only", "everyone", "off")
TTS_TIERS = ("qwen3", "kokoro", "edge")

MAX_TEXT_CHARS = 500
MAX_SENDER_CHARS = 32
MAX_SEAT = 16
MAX_DEPTH = 8
MAX_EVENT_BYTES = 4096
DEFAULT_INTERIM_INTERVAL_SEC = 0.25
DEFAULT_EDGE_VOICE = "zh-CN-XiaoyiNeural"
DEFAULT_KOKORO_SID = 3

UTTERANCE_RE = re.compile(r"^[A-Za-z0-9_.:-]{1,64}$")
ORIGIN_RE = re.compile(r"^[A-Za-z0-9_.:-]{1,64}$")
# Audio never rides the party bus: any event carrying one of these keys is refused.
FORBIDDEN_PAYLOAD_KEYS = frozenset({"audio", "pcm", "wav", "opus", "mp3", "samples", "audioB64", "audio_b64"})
ALL_MENTIONS = ("@all", "@everyone", "@全体")

PlaybackMode = Literal["agents_only", "everyone", "off"]


class PartyEventError(ValueError):
    """A wire event was malformed, oversized, spoofed or carried audio."""

    def __init__(self, code: str, message: str):
        self.code = code
        super().__init__(f"[{code}] {message}")


# ------------------------------------------------------------ data model ---


@dataclass(frozen=True)
class SeatVoice:
    """One seat's voice descriptor, synced once on join or voice change."""

    seat: int
    sender_name: str
    voice_preset: str
    voice_prompt: str
    fallback: tuple[tuple[str, str], ...]
    voice_hash: str
    language: str = "zh-CN"
    kind: str = "human"

    @property
    def fallback_map(self) -> dict[str, str]:
        return dict(self.fallback)

    @classmethod
    def from_pack(cls, seat: int, sender_name: str, pack: VoicePack, kind: str = "human") -> "SeatVoice":
        return cls(
            seat=int(seat),
            sender_name=sender_name,
            voice_preset=pack.id,
            voice_prompt=pack.voice_prompt,
            fallback=pack.fallback,
            voice_hash=pack.voice_hash,
            language=pack.language,
            kind=kind,
        )

    def to_event(self, hello: bool = False) -> dict[str, Any]:
        return {
            "type": EVENT_DESCRIPTOR,
            "seat": self.seat,
            "senderName": self.sender_name,
            "voicePreset": self.voice_preset,
            "voicePrompt": self.voice_prompt,
            "fallbackVoice": self.fallback_map,
            "voiceHash": self.voice_hash,
            "language": self.language,
            "kind": self.kind,
            "hello": bool(hello),
        }


@dataclass(frozen=True)
class PartyMessage:
    """A finalized chat line (voice transcript, typed text or Agent speech)."""

    utterance_id: str
    seat: int
    sender_name: str
    voice_hash: str
    text: str
    source: str
    ts: float = 0.0
    origin: str = ""
    reply_to: str | None = None
    depth: int = 0

    def to_event(self) -> dict[str, Any]:
        ev: dict[str, Any] = {
            "type": EVENT_FINAL,
            "utteranceId": self.utterance_id,
            "seat": self.seat,
            "senderName": self.sender_name,
            "voiceHash": self.voice_hash,
            "text": self.text,
            "source": self.source,
            "ts": round(self.ts, 3),
        }
        if self.reply_to:
            ev["replyTo"] = self.reply_to
        if self.depth:
            ev["depth"] = self.depth
        return ev

    def to_dict(self) -> dict[str, Any]:
        d = self.to_event()
        d.pop("type")
        d["origin"] = self.origin
        return d


@dataclass(frozen=True)
class Caption:
    """Live subtitle bar entry; replaced by every interim, removed by the final."""

    utterance_id: str
    seat: int
    sender_name: str
    text: str
    ts: float


@dataclass(frozen=True)
class AgentNotice:
    """Pushed to a subscribed Agent slow brain for every final chat line."""

    message: PartyMessage
    agent_seat: int
    agent_name: str
    addressed: bool
    mentions: tuple[int, ...]
    can_reply: bool
    history_tail: tuple[PartyMessage, ...]


@dataclass
class PlaybackPolicy:
    mode: PlaybackMode = "agents_only"
    muted_seats: set[int] = field(default_factory=set)
    skip_self: bool = True

    def __post_init__(self) -> None:
        if self.mode not in PLAYBACK_MODES:
            raise ValueError(f"playback mode must be one of {PLAYBACK_MODES}, got {self.mode!r}")
        self.muted_seats = {int(s) for s in self.muted_seats}


# ------------------------------------------------------------- wire codec ---


def _clean_line(text: Any, limit: int = MAX_TEXT_CHARS) -> str:
    """Normalize local text before sending: single line, no control chars, bounded."""
    s = str(text or "").replace("\r", " ").replace("\n", " ").replace("\t", " ")
    s = "".join(ch for ch in s if ch.isprintable() and ch not in voice_pack.FORBIDDEN_FORMAT_CHARS)
    s = re.sub(r" {2,}", " ", s).strip()
    return s[:limit]


def _req_int(ev: Mapping[str, Any], key: str, lo: int, hi: int) -> int:
    v = ev.get(key)
    if isinstance(v, bool) or not isinstance(v, int) or not (lo <= v <= hi):
        raise PartyEventError("bad_field", f"{key} must be an integer in [{lo}, {hi}]")
    return v


def _req_id(ev: Mapping[str, Any], key: str, pattern: re.Pattern[str] = UTTERANCE_RE) -> str:
    v = ev.get(key)
    if not isinstance(v, str) or not pattern.match(v):
        raise PartyEventError("bad_field", f"{key} must match {pattern.pattern}")
    return v


def _req_text(ev: Mapping[str, Any], key: str, limit: int, allow_empty: bool = False) -> str:
    try:
        return voice_pack._check_text(ev.get(key), key, limit, source="wire", allow_empty=allow_empty)
    except VoicePackError as exc:
        raise PartyEventError("bad_field", exc.message) from None


def validate_event(event: Any) -> dict[str, Any]:
    """Validate an inbound/outbound wire event and return its normalized form.

    Unknown keys are dropped (forward compatible); audio payload keys are refused;
    a descriptor whose voiceHash does not match its content is refused (no cache
    poisoning or voice spoofing).
    """
    if not isinstance(event, dict):
        raise PartyEventError("not_object", "event must be a JSON object")
    audio = sorted(FORBIDDEN_PAYLOAD_KEYS & set(event))
    if audio:
        raise PartyEventError("audio_forbidden", f"raw audio is never sent on the party bus: {audio}")
    etype = event.get("type")
    if etype not in EVENT_TYPES:
        raise PartyEventError("bad_type", f"unknown event type {etype!r}")
    if event.get("v", WIRE_VERSION) != WIRE_VERSION:
        raise PartyEventError("bad_version", f"unsupported wire version {event.get('v')!r}")
    out: dict[str, Any] = {"v": WIRE_VERSION, "type": etype}
    if "origin" in event:
        out["origin"] = _req_id(event, "origin", ORIGIN_RE)
    out["seat"] = _req_int(event, "seat", 1, MAX_SEAT)
    out["senderName"] = _req_text(event, "senderName", MAX_SENDER_CHARS)
    ts = event.get("ts")
    if isinstance(ts, (int, float)) and not isinstance(ts, bool):
        out["ts"] = float(ts)

    if etype == EVENT_DESCRIPTOR:
        try:
            out["voicePreset"] = voice_pack.validate_pack_id(event.get("voicePreset"), field_name="voicePreset")
            out["voicePrompt"] = voice_pack.validate_voice_prompt(event.get("voicePrompt"))
            out["fallbackVoice"] = voice_pack.validate_fallback(event.get("fallbackVoice"))
        except VoicePackError as exc:
            raise PartyEventError("bad_descriptor", exc.message) from None
        lang = event.get("language", "zh-CN")
        if not isinstance(lang, str) or not LANGUAGE_RE.match(lang):
            raise PartyEventError("bad_descriptor", "language must be a BCP-47 tag")
        out["language"] = lang
        vh = _req_id(event, "voiceHash", HASH_RE)
        expect = compute_voice_hash(lang, out["voicePrompt"], out["fallbackVoice"])
        if vh != expect:
            raise PartyEventError("hash_mismatch", f"descriptor voiceHash {vh} != computed {expect}")
        out["voiceHash"] = vh
        kind = event.get("kind", "human")
        if kind not in KINDS:
            raise PartyEventError("bad_field", f"kind must be one of {KINDS}")
        out["kind"] = kind
        out["hello"] = bool(event.get("hello", False))
        return out

    out["utteranceId"] = _req_id(event, "utteranceId")
    if etype == EVENT_INTERIM:
        done = bool(event.get("done", False))
        out["text"] = _req_text(event, "text", MAX_TEXT_CHARS, allow_empty=done)
        if done:
            out["done"] = True
        return out

    out["text"] = _req_text(event, "text", MAX_TEXT_CHARS)
    out["voiceHash"] = _req_id(event, "voiceHash", HASH_RE)
    source = event.get("source")
    if source not in SOURCES:
        raise PartyEventError("bad_field", f"source must be one of {SOURCES}")
    out["source"] = source
    if event.get("replyTo") is not None:
        out["replyTo"] = _req_id(event, "replyTo")
    if event.get("depth") is not None:
        out["depth"] = _req_int(event, "depth", 0, MAX_DEPTH)
    return out


def encode_event(event: Mapping[str, Any]) -> bytes:
    norm = validate_event(dict(event))
    data = json.dumps(norm, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
    if len(data) > MAX_EVENT_BYTES:
        raise PartyEventError("too_large", f"event is {len(data)} bytes, limit {MAX_EVENT_BYTES}")
    return data


def decode_event(data: bytes | str) -> dict[str, Any]:
    raw = data.encode("utf-8") if isinstance(data, str) else bytes(data)
    if len(raw) > MAX_EVENT_BYTES:
        raise PartyEventError("too_large", f"event is {len(raw)} bytes, limit {MAX_EVENT_BYTES}")
    try:
        obj = json.loads(raw.decode("utf-8"))
    except (UnicodeDecodeError, ValueError) as exc:
        raise PartyEventError("bad_json", str(exc)) from None
    return validate_event(obj)


def check_safe_voice_path(path: str | Path) -> Path:
    """Refuse any path located under a Saved Games folder (hard isolation guard)."""
    p = Path(path)
    norm = str(p).replace("/", "\\").lower()
    if "\\saved games\\" in norm or norm.endswith("\\saved games") or norm.startswith("saved games\\") or norm == "saved games":
        raise PartyEventError("unsafe_path", f"refusing party voice path under Saved Games: {p}")
    try:
        resolved = str(p.resolve(strict=False)).replace("/", "\\").lower()
    except OSError:
        resolved = norm
    if "\\saved games\\" in resolved or resolved.endswith("\\saved games"):
        raise PartyEventError("unsafe_path", f"refusing party voice path under Saved Games: {p}")
    return p


def to_lua_party_voice(event: Mapping[str, Any]) -> dict[str, Any]:
    """Convert a validated Python D114 event into a Lua protocol `t="partyVoice"` frame."""
    norm = validate_event(dict(event))
    frame: dict[str, Any] = {
        "t": "partyVoice",
        "v": WIRE_VERSION,
        "kind": norm["type"],
        "seat": norm["seat"],
        "senderName": norm["senderName"],
    }
    if "origin" in norm:
        frame["origin"] = norm["origin"]
    if "ts" in norm:
        frame["ts"] = norm["ts"]
    etype = norm["type"]
    if etype == EVENT_DESCRIPTOR:
        frame["speakerKind"] = norm["kind"]
        frame["voicePreset"] = norm["voicePreset"]
        frame["voicePrompt"] = norm["voicePrompt"]
        frame["fallbackVoice"] = dict(norm["fallbackVoice"])
        frame["voiceHash"] = norm["voiceHash"]
        frame["language"] = norm["language"]
        frame["hello"] = bool(norm.get("hello", False))
    elif etype == EVENT_INTERIM:
        frame["utteranceId"] = norm["utteranceId"]
        frame["text"] = norm["text"]
        if norm.get("done"):
            frame["done"] = True
    else:
        frame["utteranceId"] = norm["utteranceId"]
        frame["text"] = norm["text"]
        frame["source"] = norm["source"]
        frame["voiceHash"] = norm["voiceHash"]
        if "replyTo" in norm:
            frame["replyTo"] = norm["replyTo"]
        if "depth" in norm:
            frame["depth"] = norm["depth"]
    return frame


def from_lua_party_voice(frame: Any) -> tuple[dict[str, Any], int | None]:
    """Convert a Lua `partyVoice` frame (or native Python event dict) to a validated D114 event + optional seq."""
    if not isinstance(frame, dict):
        raise PartyEventError("not_object", "partyVoice frame must be a JSON object")
    audio = sorted(FORBIDDEN_PAYLOAD_KEYS & set(frame))
    if audio:
        raise PartyEventError("audio_forbidden", f"raw audio is never sent on the party bus: {audio}")
    fb = frame.get("fallbackVoice")
    if isinstance(fb, dict):
        fb_audio = sorted(FORBIDDEN_PAYLOAD_KEYS & set(fb))
        if fb_audio:
            raise PartyEventError("audio_forbidden", f"raw audio is never sent on the party bus: {fb_audio}")
    raw_seq = frame.get("seq")
    seq = int(raw_seq) if (isinstance(raw_seq, int) and not isinstance(raw_seq, bool) and raw_seq >= 0) else None
    if frame.get("type") in EVENT_TYPES:
        return validate_event(frame), seq
    if frame.get("t") == "partyVoice" or frame.get("kind") in EVENT_TYPES:
        ev = dict(frame)
        ev.pop("t", None)
        ev.pop("seq", None)
        ev_type = ev.pop("kind", None)
        ev["type"] = ev_type
        if ev_type == EVENT_DESCRIPTOR:
            ev["kind"] = ev.pop("speakerKind", "human")
        else:
            ev.pop("speakerKind", None)
        return validate_event(ev), seq
    raise PartyEventError("bad_type", f"unrecognized partyVoice frame type: {frame.get('t')!r}/{frame.get('kind')!r}")


# ------------------------------------------------------------- mentions ---


def _is_word_char(ch: str) -> bool:
    return ch.isascii() and (ch.isalnum() or ch == "_")


def find_mentions(text: str, names: Mapping[int, Sequence[str]], *, all_seats: Iterable[int] = ()) -> tuple[int, ...]:
    """Seats whose name/alias appears in text. Longest names claim their span first, so
    ``星光二号`` does not also mention ``星光``; ASCII names need word boundaries."""
    lowered = text.lower()
    candidates: list[tuple[str, int]] = []
    for seat, seat_names in names.items():
        for n in seat_names:
            n = (n or "").strip()
            if n:
                candidates.append((n.lower(), seat))
    candidates.sort(key=lambda c: len(c[0]), reverse=True)
    claimed = [False] * len(lowered)
    found: set[int] = set()
    for name, seat in candidates:
        start = 0
        while True:
            i = lowered.find(name, start)
            if i < 0:
                break
            j = i + len(name)
            start = i + 1
            if any(claimed[i:j]):
                continue
            if _is_word_char(name[0]) and i > 0 and _is_word_char(lowered[i - 1]):
                continue
            if _is_word_char(name[-1]) and j < len(lowered) and _is_word_char(lowered[j]):
                continue
            for k in range(i, j):
                claimed[k] = True
            found.add(seat)
    if any(tag in lowered for tag in ALL_MENTIONS):
        found.update(all_seats)
    return tuple(sorted(found))


# ---------------------------------------------------- TTS tier selection ---


@dataclass
class PartyVoiceProfile(VoiceProfile):
    """VoiceProfile built from a seat descriptor, tagged with the chosen local TTS tier."""

    tts_tier: str = "edge"
    voice_hash: str = ""
    voice_preset: str = ""
    reference_wav: str | None = None


@dataclass(frozen=True)
class DesignedVoice:
    voice_hash: str
    reference_wav: str | None


class VoiceDesignCache:
    """Per-voiceHash cache of Qwen3 VoiceDesign results.

    ``designer(seat_voice) -> wav bytes`` (optional) renders a reference clip once per
    voiceHash; it is stored as ``<root>/<voiceHash>.wav`` so later sessions reuse it.
    Without a designer the cache only memoizes the voiceHash (prompt-driven design).
    """

    def __init__(self, root: str | Path | None = None, designer: Callable[[SeatVoice], bytes] | None = None):
        self.root = Path(root) if root is not None else None
        self.designer = designer
        self._mem: dict[str, DesignedVoice] = {}
        self.design_calls = 0
        self._lock = threading.Lock()

    def get_or_design(self, voice: SeatVoice) -> DesignedVoice:
        vh = voice.voice_hash
        if not HASH_RE.match(vh):
            raise ValueError(f"bad voiceHash {vh!r}")
        with self._lock:
            hit = self._mem.get(vh)
            if hit is not None:
                return hit
            ref: str | None = None
            if self.root is not None:
                path = self.root / f"{vh}.wav"
                if path.is_file():
                    ref = str(path)
            if ref is None and self.designer is not None:
                self.design_calls += 1
                wav = self.designer(voice)
                if self.root is not None and wav:
                    self.root.mkdir(parents=True, exist_ok=True)
                    path = self.root / f"{vh}.wav"
                    tmp = path.with_suffix(".wav.tmp")
                    tmp.write_bytes(wav)
                    os.replace(tmp, path)
                    ref = str(path)
            designed = DesignedVoice(voice_hash=vh, reference_wav=ref)
            self._mem[vh] = designed
            return designed


class TTSTierRouter:
    """Picks the best local TTS tier per seat and builds (cached) profiles.

    Preference: qwen3 (voicePrompt, GPU) > kokoro (fallback.kokoro, CPU) > edge
    (fallback.edge, online). A tier is used only if this client has it and the
    descriptor supports it; otherwise the first available tier with a default voice.
    """

    def __init__(self, available_tiers: Iterable[str] = ("edge",), design_cache: VoiceDesignCache | None = None):
        tiers = [t for t in TTS_TIERS if t in set(available_tiers)]
        unknown = set(available_tiers) - set(TTS_TIERS)
        if unknown:
            raise ValueError(f"unknown TTS tiers {sorted(unknown)}")
        self.available_tiers: tuple[str, ...] = tuple(tiers)
        self.design_cache = design_cache or VoiceDesignCache()
        self._profiles: dict[tuple[str, str, int, str], PartyVoiceProfile] = {}

    @classmethod
    def from_backends(cls, backends: Mapping[str, TTSBackend], design_cache: VoiceDesignCache | None = None) -> "TTSTierRouter":
        avail = []
        for tier, backend in backends.items():
            try:
                if backend.is_available():
                    avail.append(tier)
            except Exception:
                continue
        return cls(avail, design_cache=design_cache)

    def choose_tier(self, voice: SeatVoice) -> str | None:
        fb = voice.fallback_map
        for tier in self.available_tiers:
            if tier == "qwen3" and voice.voice_prompt:
                return tier
            if tier == "kokoro" and resolve_kokoro_sid(fb.get("kokoro")) is not None:
                return tier
            if tier == "edge" and fb.get("edge"):
                return tier
        return self.available_tiers[0] if self.available_tiers else None

    def profile_for(self, voice: SeatVoice) -> PartyVoiceProfile | None:
        tier = self.choose_tier(voice)
        if tier is None:
            return None
        key = (voice.voice_hash, tier, voice.seat, voice.sender_name)
        cached = self._profiles.get(key)
        if cached is not None:
            return cached
        fb = voice.fallback_map
        ref = None
        if tier == "qwen3":
            ref = self.design_cache.get_or_design(voice).reference_wav
        sid = resolve_kokoro_sid(fb.get("kokoro"))
        profile = PartyVoiceProfile(
            seat=voice.seat,
            name=voice.sender_name,
            persona_style=voice.voice_preset,
            edge_voice=fb.get("edge") or DEFAULT_EDGE_VOICE,
            edge_pitch=os.environ.get("H2T_EDGE_PITCH", "+0Hz").strip() or "+0Hz",
            edge_rate=os.environ.get("H2T_EDGE_RATE", "+8%").strip() or "+8%",
            kokoro_sid=sid if sid is not None else DEFAULT_KOKORO_SID,
            kokoro_speed=1.0,
            qwen3_voice_instruct=voice.voice_prompt,
            qwen3_speaker=None,
            qwen3_language=qwen3_language_for(voice.language),
            tts_tier=tier,
            voice_hash=voice.voice_hash,
            voice_preset=voice.voice_preset,
            reference_wav=ref,
        )
        self._profiles[key] = profile
        return profile


class TieredTTSBackend(TTSBackend):
    """Dispatches each synthesis to the backend of the profile's ``tts_tier``."""

    name = "party_tiered"

    def __init__(self, backends: Mapping[str, TTSBackend], default_tier: str | None = None):
        unknown = set(backends) - set(TTS_TIERS)
        if unknown:
            raise ValueError(f"unknown TTS tiers {sorted(unknown)}")
        if not backends:
            raise ValueError("TieredTTSBackend needs at least one backend")
        self.backends = dict(backends)
        self.default_tier = default_tier or next(t for t in TTS_TIERS if t in self.backends)

    def is_available(self) -> bool:
        return any(b.is_available() for b in self.backends.values())

    def synthesize(self, text: str, profile: VoiceProfile) -> SynthesizedAudio:
        pref = getattr(profile, "tts_tier", None) or self.default_tier
        order: list[str] = []
        for candidate in (pref, self.default_tier, *TTS_TIERS, *self.backends.keys()):
            if candidate in self.backends and candidate not in order:
                order.append(candidate)
        last_exc: BaseException | None = None
        for tier in order:
            backend = self.backends[tier]
            try:
                audio = backend.synthesize(text, profile)
                audio.meta = dict(audio.meta or {})
                audio.meta["tts_tier"] = tier
                if pref and tier != pref:
                    audio.meta["fallback_from"] = pref
                return audio
            except Exception as exc:
                last_exc = exc
                continue
        if last_exc is not None:
            raise last_exc
        raise RuntimeError("no TTS backends registered in TieredTTSBackend")

    def close(self) -> None:
        for b in self.backends.values():
            b.close()


def detect_available_tiers(kokoro_model_dir: str | Path | None = None) -> tuple[str, ...]:
    """Probe this machine: qwen3 needs qwen_tts + torch CUDA + cached weights, kokoro needs sherpa-onnx and a
    model dir, edge needs the edge-tts package. Never downloads anything."""
    import voice_io

    tiers: list[str] = []
    try:
        qb = voice_io.Qwen3TTSBackend()
        if qb.is_available() and qb.is_weights_cached():
            import torch  # type: ignore[import-not-found]

            if torch.cuda.is_available():
                tiers.append("qwen3")
    except Exception:
        pass
    if kokoro_model_dir is not None:
        try:
            if voice_io.SherpaKokoroTTSBackend(kokoro_model_dir).is_available():
                tiers.append("kokoro")
        except Exception:
            pass
    try:
        if voice_io.EdgeTTSBackend().is_available():
            tiers.append("edge")
    except Exception:
        pass
    return tuple(tiers)


# ------------------------------------------------------------ transports ---


Receiver = Callable[[dict[str, Any]], None]


class PartyTransport(abc.ABC):
    """Moves encoded text events between endpoints. Never carries audio."""

    def __init__(self, endpoint_id: str):
        if not ORIGIN_RE.match(endpoint_id):
            raise ValueError(f"bad endpoint id {endpoint_id!r}")
        self.endpoint_id = endpoint_id
        self._receiver: Receiver | None = None
        self.bytes_sent = 0
        self.events_sent = 0
        self.rejected = 0

    def set_receiver(self, receiver: Receiver) -> None:
        self._receiver = receiver

    def _deliver_bytes(self, data: bytes) -> bool:
        """Decode and hand one event to the receiver; True if it was delivered."""
        try:
            ev = decode_event(data)
        except PartyEventError:
            self.rejected += 1
            return False
        if ev.get("origin") == self.endpoint_id or self._receiver is None:
            return False
        self._receiver(ev)
        return True

    def send(self, event: Mapping[str, Any]) -> bytes:
        ev = dict(event)
        ev["origin"] = self.endpoint_id
        data = encode_event(ev)
        self.bytes_sent += len(data)
        self.events_sent += 1
        self._send_bytes(data)
        return data

    @abc.abstractmethod
    def _send_bytes(self, data: bytes) -> None: ...

    def poll(self) -> int:
        """Pull transports read new events here; push transports return 0."""
        return 0

    def close(self) -> None:
        self._receiver = None


class InMemoryPartyHub:
    """Synchronous in-process broadcast hub (tests, local multi-seat demos)."""

    def __init__(self) -> None:
        self._endpoints: dict[str, "InMemoryTransport"] = {}
        self._lock = threading.Lock()
        self.wire_log: list[bytes] = []

    def connect(self, endpoint_id: str) -> "InMemoryTransport":
        with self._lock:
            if endpoint_id in self._endpoints:
                raise ValueError(f"endpoint {endpoint_id!r} already connected")
            t = InMemoryTransport(endpoint_id, self)
            self._endpoints[endpoint_id] = t
            return t

    def disconnect(self, endpoint_id: str) -> None:
        with self._lock:
            self._endpoints.pop(endpoint_id, None)

    def broadcast(self, sender: str, data: bytes) -> None:
        with self._lock:
            self.wire_log.append(data)
            targets = [t for eid, t in self._endpoints.items() if eid != sender]
        for t in targets:
            t._deliver_bytes(data)


class InMemoryTransport(PartyTransport):
    def __init__(self, endpoint_id: str, hub: InMemoryPartyHub):
        super().__init__(endpoint_id)
        self.hub = hub

    def _send_bytes(self, data: bytes) -> None:
        self.hub.broadcast(self.endpoint_id, data)

    def close(self) -> None:
        self.hub.disconnect(self.endpoint_id)
        super().close()


class LoopbackTransport(PartyTransport):
    """Direct two-endpoint link without a hub: ``a, b = LoopbackTransport.pair()``."""

    def __init__(self, endpoint_id: str):
        super().__init__(endpoint_id)
        self.peer: LoopbackTransport | None = None

    @classmethod
    def pair(cls, a_id: str = "loop-a", b_id: str = "loop-b") -> tuple["LoopbackTransport", "LoopbackTransport"]:
        a, b = cls(a_id), cls(b_id)
        a.peer, b.peer = b, a
        return a, b

    def _send_bytes(self, data: bytes) -> None:
        if self.peer is not None:
            self.peer._deliver_bytes(data)


class JsonlFileTransport(PartyTransport):
    """Append-only shared JSONL log. ``send`` appends one line; ``poll`` delivers lines
    appended by other endpoints since the last poll. Malformed lines are counted and
    skipped. A launcher or TCP/SDR relay bridges by tailing/appending the same file."""

    def __init__(self, path: str | Path, endpoint_id: str, *, from_start: bool = True):
        super().__init__(endpoint_id)
        self.path = Path(path)
        self.path.parent.mkdir(parents=True, exist_ok=True)
        self.path.touch(exist_ok=True)
        self._offset = 0 if from_start else self.path.stat().st_size
        self._lock = threading.Lock()

    def _send_bytes(self, data: bytes) -> None:
        with self._lock, self.path.open("ab") as fh:
            fh.write(data + b"\n")

    def poll(self) -> int:
        with self._lock:
            with self.path.open("rb") as fh:
                fh.seek(self._offset)
                chunk = fh.read()
            end = chunk.rfind(b"\n")
            if end < 0:
                return 0
            complete = chunk[: end + 1]
            self._offset += len(complete)
        delivered = 0
        for line in complete.splitlines():
            line = line.strip()
            if line and self._deliver_bytes(line):
                delivered += 1
        return delivered


class AuthorityWebTransport(PartyTransport):
    """Cross-machine transport bridged over the authority's built-in authWeb HTTP API.

    - ``send(event)`` posts a Lua ``partyVoice`` frame to ``POST <base_url>/api/voice``
      so the authority broadcasts it to every connected TCP/Steam SDR/Cloud client.
    - A background polling thread (and synchronous ``poll()``) fetches incremental
      events from ``GET <base_url>/api/voice?since=<seq>`` with automatic backoff on
      transient disconnects and clean shutdown on ``close()``.
    """

    def __init__(
        self,
        base_url: str,
        poll_interval: float = 0.12,
        timeout: float = 2.0,
        *,
        endpoint_id: str | None = None,
        start_background: bool = True,
        max_backoff: float = 2.0,
    ):
        eid = endpoint_id or f"authweb-{uuid.uuid4().hex[:8]}"
        super().__init__(eid)
        url = str(base_url or "").strip().rstrip("/")
        parts = urllib.parse.urlsplit(url)
        if parts.scheme not in ("http", "https") or not parts.netloc:
            raise ValueError(f"invalid authWeb base_url: {base_url!r}")
        self.base_url = url
        self._voice_url = f"{url}/api/voice"
        self.poll_interval = max(0.02, float(poll_interval))
        self.timeout = max(0.2, float(timeout))
        self.max_backoff = max(self.poll_interval, float(max_backoff))

        self._lock = threading.Lock()
        self._stop_event = threading.Event()
        self._seq: int = 0
        self._descriptors_synced: bool = False
        self.send_errors: int = 0
        self.poll_errors: int = 0
        self.last_error: str | None = None
        self.last_http_status: int | None = None
        self._thread: threading.Thread | None = None
        if start_background:
            self.start()

    def start(self) -> None:
        if self._thread is not None and self._thread.is_alive():
            return
        self._stop_event.clear()
        self._thread = threading.Thread(
            target=self._poll_loop,
            name=f"h2t-voice-authweb-{self.endpoint_id}",
            daemon=True,
        )
        self._thread.start()

    def _deliver_event(self, ev: dict[str, Any]) -> bool:
        if ev.get("origin") == self.endpoint_id or self._receiver is None:
            return False
        self._receiver(ev)
        return True

    def _send_bytes(self, data: bytes) -> None:
        raw_obj = json.loads(data.decode("utf-8"))
        frame = to_lua_party_voice(raw_obj)
        payload = json.dumps(frame, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
        req = urllib.request.Request(
            self._voice_url,
            data=payload,
            method="POST",
            headers={
                "Content-Type": "application/json; charset=utf-8",
                "Accept": "application/json",
            },
        )
        try:
            with urllib.request.urlopen(req, timeout=self.timeout) as resp:
                self.last_http_status = int(getattr(resp, "status", 200))
                body = resp.read(MAX_EVENT_BYTES * 2)
                if body:
                    try:
                        parsed = json.loads(body.decode("utf-8"))
                        if isinstance(parsed, dict) and isinstance(parsed.get("seq"), int):
                            with self._lock:
                                if parsed["seq"] > self._seq:
                                    # Keep cursor <= seq - 1 until polled so concurrent remote events aren't skipped.
                                    pass
                    except ValueError:
                        pass
        except urllib.error.HTTPError as exc:
            self.last_http_status = int(exc.code)
            if exc.code != 429:
                self.send_errors += 1
                self.last_error = f"HTTP {exc.code}: {exc.reason}"
        except Exception as exc:
            self.send_errors += 1
            self.last_error = str(exc)

    def _poll_once(self) -> int:
        with self._lock:
            since = self._seq
            need_descriptors = not self._descriptors_synced
        url = f"{self._voice_url}?since={since}"
        req = urllib.request.Request(url, method="GET", headers={"Accept": "application/json"})
        with urllib.request.urlopen(req, timeout=self.timeout) as resp:
            self.last_http_status = int(getattr(resp, "status", 200))
            raw = resp.read(256 * 1024)
        doc = json.loads(raw.decode("utf-8"))
        if not isinstance(doc, dict) or not doc.get("ok"):
            raise RuntimeError(f"unexpected /api/voice payload: {doc!r}")

        to_deliver: list[dict[str, Any]] = []
        if need_descriptors:
            for item in doc.get("descriptors") or []:
                try:
                    ev, _ = from_lua_party_voice(item)
                except PartyEventError:
                    self.rejected += 1
                    continue
                to_deliver.append(ev)

        max_seq = since
        for item in doc.get("events") or []:
            try:
                ev, ev_seq = from_lua_party_voice(item)
            except PartyEventError:
                self.rejected += 1
                continue
            if ev_seq is not None:
                if ev_seq <= since:
                    continue
                if ev_seq > max_seq:
                    max_seq = ev_seq
            to_deliver.append(ev)

        resp_seq = doc.get("seq")
        if isinstance(resp_seq, int) and not isinstance(resp_seq, bool) and resp_seq > max_seq:
            max_seq = resp_seq

        with self._lock:
            if max_seq > self._seq:
                self._seq = max_seq
            self._descriptors_synced = True

        delivered = 0
        for ev in to_deliver:
            if self._deliver_event(ev):
                delivered += 1
        return delivered

    def poll(self) -> int:
        try:
            return self._poll_once()
        except Exception as exc:
            self.poll_errors += 1
            self.last_error = str(exc)
            return 0

    def _poll_loop(self) -> None:
        delay = self.poll_interval
        while not self._stop_event.is_set():
            try:
                self._poll_once()
                delay = self.poll_interval
            except Exception as exc:
                self.poll_errors += 1
                self.last_error = str(exc)
                delay = min(self.max_backoff, delay * 2.0)
            self._stop_event.wait(timeout=delay)

    def close(self) -> None:
        self._stop_event.set()
        if self._thread is not None and self._thread.is_alive():
            self._thread.join(timeout=min(2.0, self.timeout + 0.5))
        self._thread = None
        super().close()


class ClientRelayFileTransport(PartyTransport):
    """Cross-machine guest relay transport via paired JSONL files (``rx_path`` / ``tx_path``).

    - ``send(event)`` converts to Lua ``partyVoice`` JSON and atomically appends one line
      to ``tx_path`` (read by the local game client and sent upstream over TCP / Steam SDR).
    - ``poll()`` (and optional background thread) incrementally tails ``rx_path`` written by
      the local game client on authority broadcast and deduplicates by ``origin``.
    - Strictly refuses any path under ``Saved Games``.
    """

    def __init__(
        self,
        rx_path: str | Path,
        tx_path: str | Path,
        poll_interval: float = 0.10,
        *,
        endpoint_id: str | None = None,
        from_start: bool = True,
        start_background: bool = False,
    ):
        eid = endpoint_id or f"relay-{uuid.uuid4().hex[:8]}"
        super().__init__(eid)
        self.rx_path = check_safe_voice_path(rx_path)
        self.tx_path = check_safe_voice_path(tx_path)
        self.poll_interval = max(0.02, float(poll_interval))
        self.rx_path.parent.mkdir(parents=True, exist_ok=True)
        self.tx_path.parent.mkdir(parents=True, exist_ok=True)
        self.rx_path.touch(exist_ok=True)
        self.tx_path.touch(exist_ok=True)
        self._rx_offset = 0 if from_start else self.rx_path.stat().st_size
        self._lock = threading.Lock()
        self._stop_event = threading.Event()
        self._thread: threading.Thread | None = None
        if start_background:
            self.start()

    def start(self) -> None:
        if self._thread is not None and self._thread.is_alive():
            return
        self._stop_event.clear()
        self._thread = threading.Thread(
            target=self._poll_loop,
            name=f"h2t-voice-relay-{self.endpoint_id}",
            daemon=True,
        )
        self._thread.start()

    def _send_bytes(self, data: bytes) -> None:
        raw_obj = json.loads(data.decode("utf-8"))
        frame = to_lua_party_voice(raw_obj)
        line = json.dumps(frame, ensure_ascii=False, separators=(",", ":")).encode("utf-8") + b"\n"
        with self._lock, self.tx_path.open("ab") as fh:
            fh.write(line)
            fh.flush()

    def poll(self) -> int:
        with self._lock:
            if not self.rx_path.exists():
                return 0
            size = self.rx_path.stat().st_size
            if size < self._rx_offset:
                self._rx_offset = 0
            if size == self._rx_offset:
                return 0
            with self.rx_path.open("rb") as fh:
                fh.seek(self._rx_offset)
                chunk = fh.read()
            end = chunk.rfind(b"\n")
            if end < 0:
                return 0
            complete = chunk[: end + 1]
            self._rx_offset += len(complete)
        delivered = 0
        for line in complete.splitlines():
            line = line.strip()
            if not line:
                continue
            if len(line) > MAX_EVENT_BYTES:
                self.rejected += 1
                continue
            try:
                obj = json.loads(line.decode("utf-8"))
                ev, _ = from_lua_party_voice(obj)
            except (UnicodeDecodeError, ValueError, PartyEventError):
                self.rejected += 1
                continue
            if ev.get("origin") == self.endpoint_id or self._receiver is None:
                continue
            self._receiver(ev)
            delivered += 1
        return delivered

    def _poll_loop(self) -> None:
        while not self._stop_event.is_set():
            try:
                self.poll()
            except Exception:
                pass
            self._stop_event.wait(timeout=self.poll_interval)

    def close(self) -> None:
        self._stop_event.set()
        if self._thread is not None and self._thread.is_alive():
            self._thread.join(timeout=2.0)
        self._thread = None
        super().close()


# ------------------------------------------------------------------- bus ---


AgentCallback = Callable[[AgentNotice], "str | None"]


@dataclass
class _LocalParticipant:
    seat: int
    kind: str
    voice: SeatVoice
    aliases: tuple[str, ...] = ()
    on_message: AgentCallback | None = None
    notify: str = "all"


@dataclass
class _InterimState:
    utterance_id: str
    last_sent_at: float
    last_sent_text: str
    pending_text: str | None = None


class PartyVoiceBus:
    """Party-wide text voice bus for one client endpoint.

    The client registers its local participants (at most one human plus any number
    of Agent players), publishes ASR interims/finals or typed text, and receives
    everybody else's events through the transport.
    """

    def __init__(
        self,
        transport: PartyTransport,
        *,
        playback: PlaybackPolicy | None = None,
        voice_output: VoiceOutput | None = None,
        router: TTSTierRouter | None = None,
        interim_interval_sec: float = DEFAULT_INTERIM_INTERVAL_SEC,
        clock: Callable[[], float] = time.monotonic,
        wall_clock: Callable[[], float] = time.time,
        max_history: int = 200,
        max_agent_chain: int = 2,
        on_caption: Callable[[Caption | None, int], None] | None = None,
        on_message: Callable[[PartyMessage], None] | None = None,
    ):
        self.transport = transport
        self.endpoint_id = transport.endpoint_id
        self.playback = playback or PlaybackPolicy()
        self.voice_output = voice_output
        self.router = router or TTSTierRouter(("edge",))
        self.interim_interval_sec = float(interim_interval_sec)
        self.clock = clock
        self.wall_clock = wall_clock
        self.max_history = max(1, int(max_history))
        self.max_agent_chain = max(0, int(max_agent_chain))
        self.on_caption = on_caption
        self.on_message = on_message

        self._lock = threading.RLock()
        self.local: dict[int, _LocalParticipant] = {}
        self.roster: dict[int, SeatVoice] = {}
        self.history: list[PartyMessage] = []
        self.captions: dict[int, Caption] = {}
        self._interims: dict[int, _InterimState] = {}
        self._finalized: dict[str, None] = {}
        self._applied_profiles: dict[int, tuple[str, str]] = {}

        self.raw_audio_enabled = False  # D114: party audio is never transmitted
        self.stats: dict[str, int] = {
            "interim_sent": 0,
            "interim_suppressed": 0,
            "interim_received": 0,
            "finals_sent": 0,
            "finals_received": 0,
            "descriptors_sent": 0,
            "descriptors_received": 0,
            "rejected": 0,
            "seat_conflicts": 0,
            "duplicates": 0,
            "agent_notices": 0,
            "agent_replies": 0,
        }
        self.spoken: list[dict[str, Any]] = []
        transport.set_receiver(self.handle_event)

    # ------------------------------------------------------- participants --

    def add_participant(
        self,
        seat: int,
        sender_name: str,
        pack: VoicePack,
        *,
        kind: str = "human",
        aliases: Sequence[str] = (),
        on_message: AgentCallback | None = None,
        notify: str = "all",
        announce: bool = False,
    ) -> SeatVoice:
        if kind not in KINDS:
            raise ValueError(f"kind must be one of {KINDS}")
        if notify not in ("all", "addressed"):
            raise ValueError("notify must be 'all' or 'addressed'")
        seat = int(seat)
        if not 1 <= seat <= MAX_SEAT:
            raise ValueError(f"seat must be in [1, {MAX_SEAT}]")
        name = _clean_line(sender_name, MAX_SENDER_CHARS)
        if not name:
            raise ValueError("sender_name must not be empty")
        voice = SeatVoice.from_pack(seat, name, pack, kind=kind)
        with self._lock:
            if kind == "human" and any(p.kind == "human" and p.seat != seat for p in self.local.values()):
                raise ValueError("a client hosts at most one local human seat")
            self.local[seat] = _LocalParticipant(
                seat=seat,
                kind=kind,
                voice=voice,
                aliases=tuple(a for a in (_clean_line(x, MAX_SENDER_CHARS) for x in aliases) if a),
                on_message=on_message,
                notify=notify,
            )
            self.roster[seat] = voice
        self._apply_voice(voice)
        if announce:
            self._send(voice.to_event(hello=False))
            self.stats["descriptors_sent"] += 1
        return voice

    def set_voice(self, seat: int, pack: VoicePack) -> SeatVoice:
        """Change a local seat's voice and broadcast the new descriptor once."""
        with self._lock:
            part = self.local.get(int(seat))
            if part is None:
                raise KeyError(f"seat {seat} is not hosted on this client")
            voice = SeatVoice.from_pack(part.seat, part.voice.sender_name, pack, kind=part.kind)
            part.voice = voice
            self.roster[part.seat] = voice
        self._apply_voice(voice)
        self._send(voice.to_event(hello=False))
        self.stats["descriptors_sent"] += 1
        return voice

    def join(self) -> None:
        """Announce every local seat; peers answer ``hello`` with their own descriptors."""
        with self._lock:
            voices = [p.voice for p in self.local.values()]
        for v in voices:
            self._send(v.to_event(hello=True))
            self.stats["descriptors_sent"] += 1

    @property
    def local_human_seats(self) -> set[int]:
        with self._lock:
            return {s for s, p in self.local.items() if p.kind == "human"}

    @property
    def agent_seats(self) -> set[int]:
        with self._lock:
            return {s for s, v in self.roster.items() if v.kind == "agent"}

    def set_playback_mode(self, mode: PlaybackMode) -> None:
        if mode not in PLAYBACK_MODES:
            raise ValueError(f"playback mode must be one of {PLAYBACK_MODES}")
        self.playback.mode = mode

    def mute(self, seat: int) -> None:
        self.playback.muted_seats.add(int(seat))

    def unmute(self, seat: int) -> None:
        self.playback.muted_seats.discard(int(seat))

    # ------------------------------------------------------ local publish --

    def _local_part(self, seat: int) -> _LocalParticipant:
        part = self.local.get(int(seat))
        if part is None:
            raise KeyError(f"seat {seat} is not hosted on this client")
        return part

    @staticmethod
    def make_utterance_id(seat: int, raw: str | None = None) -> str:
        raw = raw or uuid.uuid4().hex[:12]
        uid = f"s{int(seat)}-{raw}"
        if not UTTERANCE_RE.match(uid):
            uid = f"s{int(seat)}-{uuid.uuid5(uuid.NAMESPACE_OID, raw).hex[:16]}"
        return uid

    def publish_interim(
        self,
        seat: int,
        utterance_id: str,
        text: str,
        *,
        done: bool = False,
        sender_name: str | None = None,
    ) -> bool:
        """Update the live caption; send to peers at most every ``interim_interval_sec``.

        When ``done=True``, clears the active interim caption and dispatches a terminating
        interim event (empty ``text`` allowed) immediately.
        Returns True if an event went on the wire. Interims never enter history."""
        text = _clean_line(text)
        if not text and not done:
            return False
        custom_name = _clean_line(sender_name, MAX_SENDER_CHARS) if sender_name is not None else ""
        now = self.clock()
        if done:
            with self._lock:
                part = self._local_part(seat)
                name = custom_name or part.voice.sender_name
                st = self._interims.get(part.seat)
                if st is not None and st.utterance_id == utterance_id:
                    del self._interims[part.seat]
                had = self.captions.get(part.seat)
                if had is not None and had.utterance_id == utterance_id:
                    del self.captions[part.seat]
            self._emit_caption(None, part.seat)
            self._send(
                {
                    "type": EVENT_INTERIM,
                    "utteranceId": utterance_id,
                    "seat": int(part.seat),
                    "senderName": name,
                    "text": text,
                    "done": True,
                }
            )
            self.stats["interim_sent"] += 1
            return True
        with self._lock:
            part = self._local_part(seat)
            if utterance_id in self._finalized:
                return False
            name = custom_name or part.voice.sender_name
            caption = Caption(utterance_id, part.seat, name, text, self.wall_clock())
            self.captions[part.seat] = caption
            st = self._interims.get(part.seat)
            send = False
            if st is None or st.utterance_id != utterance_id:
                st = _InterimState(utterance_id, now, text)
                self._interims[part.seat] = st
                send = True
            elif text == st.last_sent_text:
                st.pending_text = None
            elif now - st.last_sent_at >= self.interim_interval_sec:
                st.last_sent_at, st.last_sent_text, st.pending_text = now, text, None
                send = True
            else:
                st.pending_text = text
            if not send:
                self.stats["interim_suppressed"] += 1
        self._emit_caption(caption, caption.seat)
        if send:
            self._send(
                {"type": EVENT_INTERIM, "utteranceId": utterance_id, "seat": int(seat), "senderName": name, "text": text}
            )
            self.stats["interim_sent"] += 1
        return send

    def flush_interims(self) -> int:
        """Send throttled-away trailing interims whose interval has elapsed (UI tick)."""
        now = self.clock()
        out: list[dict[str, Any]] = []
        with self._lock:
            for seat, st in self._interims.items():
                if st.pending_text and now - st.last_sent_at >= self.interim_interval_sec:
                    out.append(
                        {
                            "type": EVENT_INTERIM,
                            "utteranceId": st.utterance_id,
                            "seat": seat,
                            "senderName": self.local[seat].voice.sender_name,
                            "text": st.pending_text,
                        }
                    )
                    st.last_sent_at, st.last_sent_text, st.pending_text = now, st.pending_text, None
        for ev in out:
            self._send(ev)
            self.stats["interim_sent"] += 1
        return len(out)

    def cancel_interim(self, seat: int, utterance_id: str) -> None:
        """Drop a caption whose utterance produced no final text (noise, empty ASR)."""
        with self._lock:
            part = self._local_part(seat)
            self._finalize_id(utterance_id)
            self._interims.pop(part.seat, None)
            had = self.captions.get(part.seat)
            if had is not None and had.utterance_id == utterance_id:
                del self.captions[part.seat]
            name = part.voice.sender_name
        self._emit_caption(None, part.seat)
        self._send({"type": EVENT_INTERIM, "utteranceId": utterance_id, "seat": part.seat, "senderName": name, "text": "", "done": True})

    def publish_final(
        self,
        seat: int,
        utterance_id: str | None,
        text: str,
        *,
        source: str = "voice",
        reply_to: str | None = None,
        depth: int = 0,
        tts_priority: int | None = None,
        sender_name: str | None = None,
        speak_local: bool = True,
    ) -> PartyMessage | None:
        """Commit a chat line from a local seat: history, peers, Agents, local playback."""
        if source not in SOURCES:
            raise ValueError(f"source must be one of {SOURCES}")
        clean = _clean_line(text)
        uid = utterance_id or self.make_utterance_id(seat)
        if not clean:
            self.cancel_interim(seat, uid)
            return None
        custom_name = _clean_line(sender_name, MAX_SENDER_CHARS) if sender_name is not None else ""
        with self._lock:
            part = self._local_part(seat)
            if uid in self._finalized:
                self.stats["duplicates"] += 1
                return None
            msg = PartyMessage(
                utterance_id=uid,
                seat=part.seat,
                sender_name=custom_name or part.voice.sender_name,
                voice_hash=part.voice.voice_hash,
                text=clean,
                source=source,
                ts=self.wall_clock(),
                origin=self.endpoint_id,
                reply_to=reply_to,
                depth=max(0, min(MAX_DEPTH, int(depth))),
            )
        # Record locally before sending so synchronous transports that deliver a
        # remote reply inside send() still keep this line first in local history.
        if not self._record_final(msg):
            return None
        self._send(msg.to_event())
        self.stats["finals_sent"] += 1
        self._after_final(msg, tts_priority=tts_priority, speak_local=speak_local)
        return msg

    def send_text(self, seat: int, text: str) -> PartyMessage | None:
        return self.publish_final(seat, None, text, source="text")

    def agent_say(
        self,
        seat: int,
        text: str,
        *,
        reply_to: str | None = None,
        depth: int = 1,
        tts_priority: int | None = None,
    ) -> PartyMessage | None:
        with self._lock:
            part = self._local_part(seat)
            if part.kind != "agent":
                raise ValueError(f"seat {seat} is not an Agent seat")
        return self.publish_final(seat, None, text, source="agent", reply_to=reply_to, depth=depth, tts_priority=tts_priority)

    # ----------------------------------------------------------- inbound --

    def handle_event(self, event: dict[str, Any]) -> None:
        """Entry point for events from the transport (already decoded)."""
        try:
            ev = validate_event(event)
        except PartyEventError:
            self.stats["rejected"] += 1
            return
        if ev.get("origin") == self.endpoint_id:
            return
        seat = ev["seat"]
        with self._lock:
            hosted_here = seat in self.local
        if hosted_here:
            self.stats["seat_conflicts"] += 1
            return
        if ev["type"] == EVENT_DESCRIPTOR:
            self._on_descriptor(ev)
        elif ev["type"] == EVENT_INTERIM:
            self._on_interim(ev)
        else:
            self._on_final(ev)

    def _on_descriptor(self, ev: dict[str, Any]) -> None:
        fb = ev["fallbackVoice"]
        voice = SeatVoice(
            seat=ev["seat"],
            sender_name=ev["senderName"],
            voice_preset=ev["voicePreset"],
            voice_prompt=ev["voicePrompt"],
            fallback=tuple((k, fb[k]) for k in voice_pack.FALLBACK_KEYS if k in fb),
            voice_hash=ev["voiceHash"],
            language=ev["language"],
            kind=ev["kind"],
        )
        with self._lock:
            self.roster[voice.seat] = voice
            replies = [p.voice for p in self.local.values()] if ev.get("hello") else []
        self.stats["descriptors_received"] += 1
        self._apply_voice(voice)
        for v in replies:
            self._send(v.to_event(hello=False))
            self.stats["descriptors_sent"] += 1

    def _on_interim(self, ev: dict[str, Any]) -> None:
        seat, uid = ev["seat"], ev["utteranceId"]
        with self._lock:
            if uid in self._finalized:
                return
            self.stats["interim_received"] += 1
            if ev.get("done"):
                self._finalize_id(uid)
                cur = self.captions.get(seat)
                if cur is not None and cur.utterance_id == uid:
                    del self.captions[seat]
                caption = None
            else:
                caption = Caption(uid, seat, ev["senderName"], ev["text"], ev.get("ts", self.wall_clock()))
                self.captions[seat] = caption
        self._emit_caption(caption, seat)

    def _on_final(self, ev: dict[str, Any]) -> None:
        msg = PartyMessage(
            utterance_id=ev["utteranceId"],
            seat=ev["seat"],
            sender_name=ev["senderName"],
            voice_hash=ev["voiceHash"],
            text=ev["text"],
            source=ev["source"],
            ts=ev.get("ts", self.wall_clock()),
            origin=ev.get("origin", ""),
            reply_to=ev.get("replyTo"),
            depth=ev.get("depth", 0),
        )
        with self._lock:
            if msg.utterance_id in self._finalized:
                self.stats["duplicates"] += 1
                return
        if self._record_final(msg):
            self.stats["finals_received"] += 1
            self._after_final(msg)

    # ----------------------------------------------------------- commit ---

    def _finalize_id(self, uid: str) -> None:
        self._finalized[uid] = None
        while len(self._finalized) > 4096:
            self._finalized.pop(next(iter(self._finalized)))

    def _record_final(self, msg: PartyMessage) -> bool:
        """Append to history and clear the caption; False if already finalized."""
        with self._lock:
            if msg.utterance_id in self._finalized:
                return False
            self._finalize_id(msg.utterance_id)
            self.history.append(msg)
            if len(self.history) > self.max_history:
                del self.history[: len(self.history) - self.max_history]
            st = self._interims.get(msg.seat)
            if st is not None and st.utterance_id == msg.utterance_id:
                del self._interims[msg.seat]
            cur = self.captions.get(msg.seat)
            cleared = cur is not None and cur.utterance_id == msg.utterance_id
            if cleared:
                del self.captions[msg.seat]
        if cleared:
            self._emit_caption(None, msg.seat)
        return True

    def _after_final(self, msg: PartyMessage, *, tts_priority: int | None = None, speak_local: bool = True) -> None:
        """Side effects of a recorded final: message hook, local playback, Agent push."""
        if self.on_message is not None:
            try:
                self.on_message(msg)
            except Exception:
                pass
        if speak_local:
            self._maybe_speak(msg, tts_priority=tts_priority)
        self._notify_agents(msg)

    def should_speak(self, msg: PartyMessage) -> bool:
        pol = self.playback
        if pol.mode == "off" or not msg.text:
            return False
        if pol.skip_self and msg.seat in self.local_human_seats:
            return False
        if msg.seat in pol.muted_seats:
            return False
        if pol.mode == "agents_only":
            return msg.source == "agent"
        return True

    def _maybe_speak(self, msg: PartyMessage, *, tts_priority: int | None = None) -> None:
        if not self.should_speak(msg):
            return
        with self._lock:
            voice = self.roster.get(msg.seat)
        if voice is None:
            # Descriptor not seen yet: speak with a neutral profile built from defaults.
            voice = SeatVoice(
                seat=msg.seat,
                sender_name=msg.sender_name,
                voice_preset="unknown",
                voice_prompt="自然清晰的中文声线",
                fallback=(("edge", DEFAULT_EDGE_VOICE),),
                voice_hash=compute_voice_hash("zh-CN", "自然清晰的中文声线", {"edge": DEFAULT_EDGE_VOICE}),
            )
            self._apply_voice(voice)
        profile = self.router.profile_for(voice)
        if profile is None:
            return
        entry = {
            "utteranceId": msg.utterance_id,
            "seat": msg.seat,
            "text": msg.text,
            "source": msg.source,
            "tier": profile.tts_tier,
            "voiceHash": voice.voice_hash,
            "requestId": "",
        }
        if self.voice_output is not None:
            prio = int(tts_priority) if tts_priority is not None else (2 if (msg.reply_to or msg.depth > 0) else 1)
            entry["requestId"] = self.voice_output.speak(msg.text, seat=msg.seat, priority=prio)
        self.spoken.append(entry)

    def _apply_voice(self, voice: SeatVoice) -> None:
        profile = self.router.profile_for(voice)
        if profile is None or self.voice_output is None:
            return
        key = (voice.voice_hash, profile.tts_tier)
        if self._applied_profiles.get(voice.seat) == key and self.voice_output.profiles.get(voice.seat) is profile:
            return
        self.voice_output.set_profile(voice.seat, profile)
        self._applied_profiles[voice.seat] = key

    def _mention_names(self) -> dict[int, list[str]]:
        names: dict[int, list[str]] = {}
        with self._lock:
            for seat, v in self.roster.items():
                names.setdefault(seat, []).append(v.sender_name)
                names[seat].append(f"@seat{seat}")
            for seat, p in self.local.items():
                names.setdefault(seat, []).extend(p.aliases)
        return names

    def _notify_agents(self, msg: PartyMessage) -> None:
        with self._lock:
            agents = [p for p in self.local.values() if p.kind == "agent" and p.on_message is not None]
            tail = tuple(self.history[-8:])
        if not agents:
            return
        mentions = find_mentions(msg.text, self._mention_names(), all_seats=self.agent_seats)
        for agent in agents:
            if agent.seat == msg.seat:
                continue
            addressed = agent.seat in mentions
            if agent.notify == "addressed" and not addressed:
                continue
            notice = AgentNotice(
                message=msg,
                agent_seat=agent.seat,
                agent_name=agent.voice.sender_name,
                addressed=addressed,
                mentions=mentions,
                can_reply=msg.depth < self.max_agent_chain,
                history_tail=tail,
            )
            self.stats["agent_notices"] += 1
            try:
                reply = agent.on_message(notice) if agent.on_message else None
            except Exception:
                reply = None
            if reply and notice.can_reply:
                self.stats["agent_replies"] += 1
                self.agent_say(agent.seat, str(reply), reply_to=msg.utterance_id, depth=msg.depth + 1)

    # ------------------------------------------------------------- misc ---

    def _send(self, event: dict[str, Any]) -> None:
        event = dict(event)
        event.setdefault("ts", round(self.wall_clock(), 3))
        self.transport.send(event)

    def _emit_caption(self, caption: Caption | None, seat: int) -> None:
        if self.on_caption is not None:
            try:
                self.on_caption(caption, seat)
            except Exception:
                pass

    def poll(self) -> int:
        return self.transport.poll()

    def transcript(self) -> list[dict[str, Any]]:
        with self._lock:
            return [m.to_dict() for m in self.history]

    def attach_voice_input(self, voice_input: Any, seat: int) -> None:
        """Route a D106 ``StreamingVoiceInput``'s partial/final callbacks onto this bus.

        Existing callbacks keep running first (Blackboard steer etc.)."""
        self._local_part(seat)
        prev_partial = voice_input.on_partial
        prev_final = voice_input.on_final

        def _on_partial(text: str, meta: dict[str, Any]) -> None:
            if prev_partial is not None:
                prev_partial(text, meta)
            raw = str(meta.get("utterance_id") or "")
            self.publish_interim(seat, self.make_utterance_id(seat, raw or None), text)

        def _on_final(text: str, meta: dict[str, Any]) -> None:
            if prev_final is not None:
                prev_final(text, meta)
            raw = str(meta.get("utterance_id") or "")
            self.publish_final(seat, self.make_utterance_id(seat, raw or None), text, source="voice")

        voice_input.on_partial = _on_partial
        voice_input.on_final = _on_final


def blackboard_agent_sink(
    blackboard: Any,
    reply: Callable[[AgentNotice], "str | None"] | None = None,
) -> AgentCallback:
    """Agent callback that pushes every final line to the slow brain's Blackboard as a
    ``party_chat`` event (``urgent`` when the Agent is addressed by name)."""

    def _sink(notice: AgentNotice) -> str | None:
        m = notice.message
        blackboard.push_event(
            kind="party_chat",
            summary=f"[party_chat] {m.sender_name}: {m.text}",
            data={
                "agentSeat": notice.agent_seat,
                "addressed": notice.addressed,
                "mentions": list(notice.mentions),
                **m.to_dict(),
            },
            priority="urgent" if notice.addressed else "normal",
        )
        return reply(notice) if reply is not None else None

    return _sink


# ------------------------------------------- VoicePack / TTS / ASR helpers --

TTS_MODES = ("auto", "qwen3", "kokoro", "edge", "mock", "off")
ASR_MODES = ("auto", "sherpa", "sensevoice", "mock", "off")
MIC_MODES = ("auto", "winmm", "none")
TRANSPORT_MODES = ("authweb", "relay", "jsonl")


def resolve_voice_pack(
    pack_id: str | None,
    extra_dirs: Sequence[str | Path] = (),
    *,
    default_id: str = "moyuan_guide",
) -> tuple[VoicePack, bool]:
    """Load a VoicePack by id with safe fallback to a built-in pack (never crashes)."""
    reg = voice_pack.VoicePackRegistry.default(extra_dirs)
    wanted = str(pack_id or "").strip()
    if wanted:
        found = reg.get(wanted)
        if found is not None:
            return found, False
    for fallback_id in (default_id, "moyuan_guide", "starlight_catgirl"):
        fb = reg.get(fallback_id)
        if fb is not None:
            return fb, bool(wanted)
    all_packs = reg.list()
    if all_packs:
        return all_packs[0], bool(wanted)
    raise VoicePackError("empty", "no voice packs available")


def build_tts_output(
    tts_mode: str = "auto",
    *,
    pack: VoicePack | None = None,
    seat: int = 1,
    sender_name: str | None = None,
    audio_player: Any = None,
    kokoro_model_dir: str | Path | None = None,
    auto_start: bool = True,
) -> tuple[VoiceOutput | None, TTSTierRouter, str]:
    """Build VoiceOutput + TTSTierRouter with 3-tier graceful degradation (never crashes on missing deps)."""
    import voice_io

    mode = str(tts_mode or "auto").strip().lower()
    if mode not in TTS_MODES:
        raise ValueError(f"tts_mode must be one of {TTS_MODES}, got {tts_mode!r}")

    if mode == "off":
        return None, TTSTierRouter(()), "off"

    if mode == "mock":
        backend = voice_io.MockTTSBackend(duration_sec=0.01)
        player = audio_player if audio_player is not None else voice_io.NullAudioPlayer()
        out = VoiceOutput(backend=backend, player=player, auto_start=auto_start)
        router = TTSTierRouter(TTS_TIERS)
        if pack is not None:
            sv = SeatVoice.from_pack(seat, sender_name or pack.name, pack, kind="agent")
            prof = router.profile_for(sv)
            if prof is not None:
                out.set_profile(seat, prof)
        return out, router, "mock"

    kdir = kokoro_model_dir or os.environ.get("H2T_KOKORO_MODEL_DIR")
    order_map: dict[str, tuple[str, ...]] = {
        "auto": ("qwen3", "kokoro", "edge"),
        "qwen3": ("qwen3", "kokoro", "edge"),
        "kokoro": ("kokoro", "edge"),
        "edge": ("edge",),
    }
    candidates = order_map[mode]
    backends: dict[str, TTSBackend] = {}
    for tier in candidates:
        try:
            if tier == "qwen3":
                qb = voice_io.Qwen3TTSBackend()
                if qb.is_available():
                    import torch  # type: ignore[import-not-found]

                    if torch.cuda.is_available() and (mode != "auto" or qb.is_weights_cached()):
                        backends["qwen3"] = qb
            elif tier == "kokoro" and kdir:
                kb = voice_io.SherpaKokoroTTSBackend(kdir)
                if kb.is_available():
                    backends["kokoro"] = kb
            elif tier == "edge":
                eb = voice_io.EdgeTTSBackend()
                if eb.is_available():
                    backends["edge"] = eb
        except Exception:
            continue

    if not backends:
        return None, TTSTierRouter(()), "unavailable"

    chosen_tiers = tuple(t for t in TTS_TIERS if t in backends)
    router = TTSTierRouter(chosen_tiers)
    backend_obj: TTSBackend = (
        backends[chosen_tiers[0]] if len(backends) == 1 else TieredTTSBackend(backends, default_tier=chosen_tiers[0])
    )
    out = VoiceOutput(backend=backend_obj, player=audio_player, auto_start=auto_start)
    if pack is not None:
        sv = SeatVoice.from_pack(seat, sender_name or pack.name, pack, kind="agent")
        prof = router.profile_for(sv)
        if prof is not None:
            out.set_profile(seat, prof)
    return out, router, chosen_tiers[0]


def discover_asr_model_dirs(kind: str) -> list[Path]:
    """Return ordered candidate directories for local offline ASR models (excluding Saved Games)."""
    k = str(kind or "").strip().lower()
    raw_candidates: list[str | Path] = []
    if k == "sensevoice":
        for env_key in ("H2T_SENSEVOICE_DIR", "H2T_ASR_MODEL_DIR"):
            val = (os.environ.get(env_key) or "").strip()
            if val:
                raw_candidates.append(val)
        sub_name = "sensevoice"
    elif k == "sherpa":
        for env_key in ("H2T_SHERPA_ASR_DIR", "H2T_ASR_MODEL_DIR"):
            val = (os.environ.get(env_key) or "").strip()
            if val:
                raw_candidates.append(val)
        sub_name = "sherpa-asr"
    else:
        return []

    appdata = (os.environ.get("APPDATA") or "").strip()
    local_appdata = (os.environ.get("LOCALAPPDATA") or "").strip()
    if appdata:
        raw_candidates.append(Path(appdata) / "Hades2Together" / "models" / sub_name)
    if local_appdata:
        raw_candidates.append(Path(local_appdata) / "Hades2Together" / "models" / sub_name)
    raw_candidates.append(Path.home() / ".cache" / "hades2together" / "models" / sub_name)

    unique: list[Path] = []
    seen: set[str] = set()
    for item in raw_candidates:
        p = Path(item)
        try:
            check_safe_voice_path(p)
        except PartyEventError:
            continue
        key = str(p).lower()
        if key not in seen:
            seen.add(key)
            unique.append(p)
    return unique


def build_asr_backend(
    asr_mode: str = "auto",
    *,
    mock_script: Sequence[Any] | None = None,
) -> tuple[Any | None, str]:
    """Resolve a StreamingASRBackend with safe degradation when optional deps/models are absent."""
    import voice_io

    mode = str(asr_mode or "auto").strip().lower()
    if mode not in ASR_MODES:
        raise ValueError(f"asr_mode must be one of {ASR_MODES}, got {asr_mode!r}")

    if mode == "off":
        return None, "off"
    if mode == "mock":
        return voice_io.MockASRBackend(scripts=list(mock_script) if mock_script is not None else None), "mock"

    order = ("sensevoice", "sherpa") if mode == "auto" else (mode,)
    for kind in order:
        for cand_dir in discover_asr_model_dirs(kind):
            try:
                if kind == "sensevoice":
                    resolved = voice_io.resolve_sensevoice_model_dir(cand_dir)
                    if not resolved:
                        continue
                    b = voice_io.SenseVoiceOfflineASR(
                        model=resolved["model"],
                        tokens=resolved["tokens"],
                    )
                    if b.is_available():
                        return b, "sensevoice"
                elif kind == "sherpa":
                    resolved = voice_io.resolve_sherpa_streaming_model_dir(cand_dir)
                    if not resolved:
                        continue
                    b = voice_io.SherpaOnnxStreamingASR(
                        tokens=resolved["tokens"],
                        encoder=resolved["encoder"],
                        decoder=resolved["decoder"],
                        joiner=resolved["joiner"],
                        model_type=resolved["model_type"],
                    )
                    if b.is_available():
                        return b, "sherpa"
            except Exception:
                continue
    return None, "unavailable"


# -------------------------------------------------------------------- CLI ---


def _read_log(path: Path) -> tuple[list[dict[str, Any]], int]:
    events: list[dict[str, Any]] = []
    bad = 0
    if not path.exists():
        return events, bad
    for line in path.read_bytes().splitlines():
        if not line.strip():
            continue
        try:
            events.append(decode_event(line))
        except PartyEventError:
            bad += 1
    return events, bad


def _parse_ptt_tokens(raw: str | None) -> tuple[str, ...]:
    text = str(raw or "").strip()
    if not text or text.lower() in ("none", "off"):
        return ()
    tokens: list[str] = []
    for part in text.split(","):
        tok = part.strip().upper()
        if tok and tok not in ("NONE", "OFF"):
            tokens.append(tok)
    return tuple(dict.fromkeys(tokens))


def _resolve_local_human_seat(
    requested_seat: int,
    auth_url: str | None,
    player_name: str,
    *,
    dry_run: bool = False,
) -> int:
    if requested_seat == 0:
        if not dry_run and auth_url:
            try:
                status_url = f"{str(auth_url).rstrip('/')}/api/status"
                req = urllib.request.Request(status_url, method="GET", headers={"Accept": "application/json"})
                with urllib.request.urlopen(req, timeout=1.0) as resp:
                    doc = json.loads(resp.read(65536).decode("utf-8"))
                seats = doc.get("seats") if isinstance(doc, dict) else None
                if isinstance(seats, list):
                    wanted = str(player_name or "").strip().lower()
                    fallback_seat: int | None = None
                    for entry in seats:
                        if not isinstance(entry, dict) or entry.get("online") is False:
                            continue
                        if entry.get("isAi") is True or str(entry.get("kind") or "").lower() == "agent":
                            continue
                        s_num = entry.get("seat")
                        if not isinstance(s_num, int) or isinstance(s_num, bool) or not (1 <= s_num <= MAX_SEAT):
                            continue
                        s_name = str(entry.get("name") or "").strip().lower()
                        if wanted and s_name == wanted:
                            return s_num
                        if fallback_seat is None:
                            fallback_seat = s_num
                    if fallback_seat is not None:
                        return fallback_seat
            except Exception:
                pass
        return 1
    if not 1 <= requested_seat <= MAX_SEAT:
        raise PartyEventError("bad_field", f"seat must be in [1, {MAX_SEAT}]")
    return requested_seat


def make_companion_ptt_callback(
    bus: PartyVoiceBus,
    seat: int,
    sender_name: str,
    *,
    cue_player: Any = None,
) -> Callable[[bool], None]:
    """Create a PTT state-change callback that plays start/stop cues and publishes live interim captions."""
    import voice_io

    ptt_lock = threading.Lock()
    ptt_state: dict[str, Any] = {"seq": 0, "utterance_id": None}

    def _on_ptt_change(active: bool) -> None:
        if active:
            voice_io.play_ptt_cue_async("start", player=cue_player)
            with ptt_lock:
                ptt_state["seq"] += 1
                seq = ptt_state["seq"]
                ptt_uid = bus.make_utterance_id(seat, f"ptt{seq}-{int(time.monotonic() * 1000) % 100000}")
                ptt_state["utterance_id"] = ptt_uid
            try:
                bus.publish_interim(
                    seat,
                    ptt_uid,
                    "正在收音...",
                    done=False,
                    sender_name=sender_name,
                )
            except Exception:
                pass
        else:
            voice_io.play_ptt_cue_async("stop", player=cue_player)
            with ptt_lock:
                ptt_uid = ptt_state.get("utterance_id")
                ptt_state["utterance_id"] = None
            if ptt_uid:
                try:
                    bus.publish_interim(
                        seat,
                        ptt_uid,
                        "",
                        done=True,
                        sender_name=sender_name,
                    )
                except Exception:
                    pass

    return _on_ptt_change


def _run_companion(args: argparse.Namespace, out: Any) -> int:
    import voice_io

    pack, pack_fallback = resolve_voice_pack(args.voice_pack, args.voice_dir, default_id="starlight_catgirl")
    transport_kind = args.transport
    if transport_kind is None:
        if args.rx_log or args.tx_log:
            transport_kind = "relay"
        elif args.log:
            transport_kind = "jsonl"
        else:
            transport_kind = "authweb"

    if transport_kind == "relay":
        if not args.rx_log or not args.tx_log:
            raise PartyEventError("bad_args", "--transport relay requires both --rx-log and --tx-log")
        check_safe_voice_path(args.rx_log)
        check_safe_voice_path(args.tx_log)
    elif transport_kind == "jsonl":
        if not args.log:
            raise PartyEventError("bad_args", "--transport jsonl requires --log")
        check_safe_voice_path(args.log)
    elif transport_kind == "authweb":
        parts = urllib.parse.urlsplit(str(args.auth_url or "").strip())
        if parts.scheme not in ("http", "https") or not parts.netloc:
            raise PartyEventError("bad_args", f"invalid --auth-url {args.auth_url!r}")

    seat = _resolve_local_human_seat(
        int(args.seat),
        args.auth_url if transport_kind == "authweb" else None,
        str(args.name or ""),
        dry_run=bool(args.dry_run),
    )
    name = _clean_line(args.name, MAX_SENDER_CHARS) or f"Seat{seat}"
    endpoint = args.endpoint or f"companion-s{seat}-{uuid.uuid4().hex[:6]}"

    ptt_keys = _parse_ptt_tokens(getattr(args, "ptt_key", "V"))
    ptt_gamepad = _parse_ptt_tokens(getattr(args, "ptt_gamepad", "DPAD_DOWN"))
    trigger_mode = str(getattr(args, "trigger", "ptt") or "ptt")

    voice_out, router, tts_resolved = build_tts_output(
        args.tts,
        pack=pack,
        seat=seat,
        sender_name=name,
        auto_start=not args.dry_run,
    )
    asr_backend, asr_resolved = build_asr_backend(args.asr) if args.mic != "none" else (None, "off")
    descriptor = SeatVoice.from_pack(seat, name, pack, kind=args.kind).to_event(hello=True)

    summary = {
        "ok": True,
        "dryRun": bool(args.dry_run),
        "seat": seat,
        "name": name,
        "kind": args.kind,
        "endpoint": endpoint,
        "voicePack": pack.id,
        "voicePackFallback": pack_fallback,
        "voiceHash": pack.voice_hash,
        "playback": args.playback,
        "transport": transport_kind,
        "authUrl": args.auth_url if transport_kind == "authweb" else None,
        "rxLog": str(args.rx_log) if args.rx_log else None,
        "txLog": str(args.tx_log) if args.tx_log else None,
        "log": str(args.log) if args.log else None,
        "mic": args.mic,
        "trigger": trigger_mode,
        "pttKey": args.ptt_key,
        "pttKeys": list(ptt_keys),
        "pttGamepad": list(ptt_gamepad),
        "ttsRequested": args.tts,
        "ttsResolved": tts_resolved,
        "asrRequested": args.asr,
        "asrResolved": asr_resolved,
        "descriptor": descriptor,
    }
    ptt_label = "/".join(ptt_keys + ptt_gamepad) or "none"
    if args.dry_run:
        if voice_out is not None:
            voice_out.close()
        if args.json:
            out.write(json.dumps(summary, ensure_ascii=False, indent=2) + "\n")
        else:
            out.write(
                f"party_voice_bus run [dry-run] seat={seat} name={name} pack={pack.id}({pack.voice_hash}) "
                f"transport={transport_kind} trigger={trigger_mode} ptt={ptt_label} "
                f"tts={tts_resolved} asr={asr_resolved} playback={args.playback}\n"
            )
        return 0

    transport: PartyTransport
    if transport_kind == "authweb":
        transport = AuthorityWebTransport(args.auth_url, endpoint_id=endpoint, start_background=True)
    elif transport_kind == "relay":
        transport = ClientRelayFileTransport(args.rx_log, args.tx_log, endpoint_id=endpoint, start_background=True)
    else:
        transport = JsonlFileTransport(args.log, endpoint, from_start=False)

    bus = PartyVoiceBus(
        transport,
        playback=PlaybackPolicy(mode=args.playback),
        voice_output=voice_out,
        router=router,
    )
    bus.add_participant(seat, name, pack, kind=args.kind)
    bus.join()

    voice_input = None
    if args.mic != "none" and asr_backend is not None:
        cfg = voice_io.VoiceInputConfig(
            trigger_mode=trigger_mode,  # type: ignore[arg-type]
            ptt_keys=ptt_keys,
            ptt_gamepad_buttons=ptt_gamepad,
            save_wav=False,
        )
        voice_input = voice_io.StreamingVoiceInput(
            config=cfg,
            asr_backend=asr_backend,
            voice_output=voice_out,
            on_ptt_change=make_companion_ptt_callback(bus, seat, name),
        )
        bus.attach_voice_input(voice_input, seat=seat)
        voice_input.start()

    if args.json:
        out.write(json.dumps(summary, ensure_ascii=False) + "\n")
        out.flush()
    else:
        out.write(
            f"[H2T-voice] seat={seat} name={name} pack={pack.id} transport={transport_kind} "
            f"trigger={trigger_mode} ptt={ptt_label} tts={tts_resolved} asr={asr_resolved} playback={args.playback}\n"
        )
        out.flush()

    try:
        while True:
            if transport_kind == "jsonl":
                bus.poll()
            bus.flush_interims()
            time.sleep(0.08)
    except KeyboardInterrupt:
        pass
    finally:
        if voice_input is not None:
            voice_input.stop()
        if voice_out is not None:
            voice_out.close()
        transport.close()
    return 0


def main(argv: Sequence[str] | None = None, *, stdout: Any = None) -> int:
    out = stdout or sys.stdout
    common = argparse.ArgumentParser(add_help=False)
    common.add_argument("--log", required=True, metavar="FILE", help="shared party JSONL log")
    common.add_argument("--json", action="store_true", help="machine-readable JSON output")
    parser = argparse.ArgumentParser(
        prog="party_voice_bus",
        description="H2T party voice companion CLI & JSONL log tools (text events only, never audio).",
        epilog="Exit codes: 0 ok, 1 invalid input, 2 usage error.",
    )
    sub = parser.add_subparsers(dest="cmd", metavar="COMMAND")
    sub.required = True
    p = sub.add_parser("say", parents=[common], help="append a seat descriptor (once) and a final chat line")
    p.add_argument("--seat", type=int, required=True)
    p.add_argument("--name", required=True)
    p.add_argument("--voice", default="starlight_catgirl", help="voice pack id")
    p.add_argument("--voice-dir", action="append", default=[], metavar="DIR")
    p.add_argument("--source", choices=("text", "agent"), default="text")
    p.add_argument("--endpoint", default=None, help="endpoint id (default cli-<seat>)")
    p.add_argument("text")
    sub.add_parser("tail", parents=[common], help="print the chat history in the log")

    r = sub.add_parser("run", help="run the cross-machine party voice companion process (human or Agent)")
    r.add_argument("--seat", type=int, default=1)
    r.add_argument("--name", default="Player")
    r.add_argument("--voice-pack", "--voice", dest="voice_pack", default="starlight_catgirl", help="voice pack id")
    r.add_argument("--voice-dir", action="append", default=[], metavar="DIR")
    r.add_argument("--kind", choices=KINDS, default="human")
    r.add_argument("--playback", choices=PLAYBACK_MODES, default="agents_only")
    r.add_argument("--transport", choices=TRANSPORT_MODES, default=None)
    r.add_argument("--auth-url", default="http://127.0.0.1:27781", help="authority authWeb base URL")
    r.add_argument("--rx-log", default=None, help="client relay inbound JSONL path")
    r.add_argument("--tx-log", default=None, help="client relay outbound JSONL path")
    r.add_argument("--log", default=None, help="shared JSONL path (when --transport jsonl)")
    r.add_argument("--mic", choices=MIC_MODES, default="auto")
    r.add_argument("--asr", choices=ASR_MODES, default="auto")
    r.add_argument("--tts", choices=TTS_MODES, default="auto")
    r.add_argument("--trigger", choices=("ptt", "vad", "both"), default="ptt")
    r.add_argument("--ptt-key", default="V")
    r.add_argument("--ptt-gamepad", default="DPAD_DOWN")
    r.add_argument("--endpoint", default=None)
    r.add_argument("--dry-run", action="store_true")
    r.add_argument("--json", action="store_true")

    try:
        args = parser.parse_args(argv)
    except SystemExit as exc:
        return int(exc.code or 0)
    try:
        if args.cmd == "run":
            return _run_companion(args, out)
        path = Path(args.log)
        if args.cmd == "say":
            reg = voice_pack.VoicePackRegistry.default(args.voice_dir)
            pack = reg.get(args.voice)
            if pack is None:
                raise PartyEventError("unknown_voice", f"no voice pack {args.voice!r}")
            events, _bad = _read_log(path)
            transport = JsonlFileTransport(path, args.endpoint or f"cli-{args.seat}", from_start=False)
            bus = PartyVoiceBus(transport, playback=PlaybackPolicy(mode="off"))
            kind = "agent" if args.source == "agent" else "human"
            voice = bus.add_participant(args.seat, args.name, pack, kind=kind)
            known = [e for e in events if e["type"] == EVENT_DESCRIPTOR and e["seat"] == args.seat]
            if not known or known[-1]["voiceHash"] != voice.voice_hash or known[-1]["senderName"] != voice.sender_name:
                bus.join()
            msg = bus.publish_final(args.seat, None, args.text, source=args.source)
            if msg is None:
                raise PartyEventError("empty", "text is empty after cleaning")
            if args.json:
                out.write(json.dumps({"ok": True, "message": msg.to_dict()}, ensure_ascii=False) + "\n")
            else:
                out.write(f"[{msg.seat}] {msg.sender_name}: {msg.text}\n")
            return 0
        events, bad = _read_log(path)
        finals = [e for e in events if e["type"] == EVENT_FINAL]
        if args.json:
            out.write(json.dumps({"ok": True, "messages": finals, "rejectedLines": bad}, ensure_ascii=False, indent=2) + "\n")
        else:
            for e in finals:
                out.write(f"[{e['seat']}] {e['senderName']} ({e['source']}): {e['text']}\n")
        return 0
    except (PartyEventError, VoicePackError, ValueError) as exc:
        if getattr(args, "json", False):
            out.write(json.dumps({"ok": False, "error": str(exc)}, ensure_ascii=False) + "\n")
        else:
            out.write(f"error: {exc}\n")
        return 1


if __name__ == "__main__":
    if hasattr(sys.stdout, "reconfigure"):
        sys.stdout.reconfigure(encoding="utf-8")
    sys.exit(main())
