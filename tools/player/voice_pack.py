"""H2T open voice prompt pack standard ``h2t-voice-prompt-v1`` (D114).

A voice pack is a small, pure-data JSON file (``<id>.voice.json``) that describes a
voice in natural language, so every client can render the same speaker locally:

- GPU clients feed ``voicePrompt`` (<= 240 chars) to Qwen3-TTS VoiceDesign;
- CPU-only clients fall back to ``fallback.kokoro`` (sherpa-onnx Kokoro) or
  ``fallback.edge`` (Edge TTS neural voice name).

Nothing in a pack is executable. This module validates packs strictly (size,
UTF-8, control characters, unknown fields, path-safe ids), computes the stable
``voiceHash`` (first 12 hex chars of SHA-256 over the sound-defining fields),
scans local folders, imports ``.zip`` bundles safely (Zip-Slip, symlinks, zip
bombs and foreign file types are refused as a whole) and fetches packs, zips or
community indexes over HTTPS (GitHub ``blob`` links are rewritten to raw).

CLI (Unix style, every command accepts ``--json``)::

    python tools/player/voice_pack.py list [--dir DIR ...] [--json]
    python tools/player/voice_pack.py show ID [--dir DIR ...] [--json]
    python tools/player/voice_pack.py validate FILE [FILE ...] [--json]
    python tools/player/voice_pack.py hash FILE [--json]
    python tools/player/voice_pack.py schema
    python tools/player/voice_pack.py import ZIP (--dest DIR | --dry-run) [--overwrite] [--json]
    python tools/player/voice_pack.py fetch URL (--dest DIR | --dry-run) [--expect-hash H] [--overwrite] [--json]

Exit codes: 0 success, 1 validation/network failure, 2 usage error.
"""

from __future__ import annotations

import argparse
import hashlib
import io
import json
import os
import re
import stat
import sys
import tempfile
import unicodedata
import urllib.parse
import urllib.request
import zipfile
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Callable, Iterable, Mapping, Sequence

SCHEMA_VERSION = "h2t-voice-prompt-v1"
INDEX_SCHEMA_VERSION = "h2t-voice-index-v1"
VOICE_PACK_SUFFIX = ".voice.json"
VOICE_HASH_LEN = 12

MAX_PROMPT_CHARS = 240
MAX_NAME_CHARS = 64
MAX_AUTHOR_CHARS = 64
MAX_DESCRIPTION_CHARS = 500
MAX_TAGS = 12
MAX_TAG_CHARS = 32
MAX_URL_CHARS = 512

MAX_PACK_BYTES = 16 * 1024
MAX_ZIP_BYTES = 2 * 1024 * 1024
MAX_ZIP_ENTRIES = 64
MAX_ZIP_UNCOMPRESSED_BYTES = 2 * 1024 * 1024
MAX_INDEX_BYTES = 256 * 1024
MAX_INDEX_ENTRIES = 256

BUILTIN_DIR = Path(__file__).resolve().parent / "voice_packs"
SCHEMA_FILE = BUILTIN_DIR / "h2t-voice-prompt-v1.schema.json"

REQUIRED_FIELDS = (
    "schemaVersion",
    "id",
    "name",
    "author",
    "language",
    "description",
    "voicePrompt",
    "fallback",
)
OPTIONAL_FIELDS = ("tags", "sampleUrl", "voiceHash")
ALLOWED_FIELDS = frozenset(REQUIRED_FIELDS + OPTIONAL_FIELDS)
FALLBACK_KEYS = ("kokoro", "edge")

ID_RE = re.compile(r"^[a-z0-9](?:[a-z0-9_-]{0,62}[a-z0-9])?$")
LANGUAGE_RE = re.compile(r"^[A-Za-z]{2,3}(?:-[A-Za-z0-9]{2,8}){0,3}$")
KOKORO_RE = re.compile(r"^(?:[a-z]{2}_[a-z0-9]{1,16}|sid:\d{1,3})$")
EDGE_RE = re.compile(r"^[a-z]{2,3}-[A-Z]{2}(?:-[A-Za-z]+)?-[A-Za-z]+Neural$")
HASH_RE = re.compile(r"^[0-9a-f]{12}$")
WINDOWS_RESERVED = frozenset(
    ["con", "prn", "aux", "nul"] + [f"com{i}" for i in range(1, 10)] + [f"lpt{i}" for i in range(1, 10)]
)
# Bidi overrides/isolates, zero-width space, BOM, line/paragraph separators.
FORBIDDEN_FORMAT_CHARS = frozenset(
    [chr(c) for c in range(0x202A, 0x202F)]
    + [chr(c) for c in range(0x2066, 0x206A)]
    + ["\u200b", "\ufeff", "\u2028", "\u2029"]
)

# Kokoro multi-lang v1.1 speaker ids verified in D106 voice_audition.py
# (0..2 af_maple/af_sol/bf_vale, 3 zf_001, 4 zf_002). Other voices use "sid:N".
KOKORO_V11_SPEAKER_IDS: dict[str, int] = {
    "af_maple": 0,
    "af_sol": 1,
    "bf_vale": 2,
    "zf_001": 3,
    "zf_002": 4,
}

# Files that may ride along inside a voice pack zip; they are never extracted.
ZIP_IGNORED_SUFFIXES = (".md", ".txt", ".license")
ZIP_IGNORED_BASENAMES = frozenset({"license", "readme", "notice", "authors"})

QWEN3_LANGUAGE_BY_PREFIX = {
    "zh": "Chinese",
    "en": "English",
    "ja": "Japanese",
    "ko": "Korean",
    "de": "German",
    "fr": "French",
    "ru": "Russian",
    "pt": "Portuguese",
    "es": "Spanish",
    "it": "Italian",
}


class VoicePackError(ValueError):
    """A voice pack, archive, index or URL was rejected."""

    def __init__(self, code: str, message: str, *, field: str | None = None, source: str = ""):
        self.code = code
        self.field = field
        self.source = source
        prefix = f"{source}: " if source else ""
        super().__init__(f"{prefix}[{code}] {message}")
        self.message = message

    def to_dict(self) -> dict[str, Any]:
        out: dict[str, Any] = {"code": self.code, "message": self.message}
        if self.field:
            out["field"] = self.field
        if self.source:
            out["source"] = self.source
        return out


# ------------------------------------------------------------------ model ---


@dataclass(frozen=True)
class VoicePack:
    id: str
    name: str
    author: str
    language: str
    description: str
    voice_prompt: str
    fallback: tuple[tuple[str, str], ...]
    tags: tuple[str, ...] = ()
    sample_url: str | None = None
    voice_hash: str = ""
    schema_version: str = SCHEMA_VERSION
    source: str = field(default="", compare=False)

    @property
    def fallback_map(self) -> dict[str, str]:
        return dict(self.fallback)

    @property
    def kokoro_voice(self) -> str | None:
        return self.fallback_map.get("kokoro")

    @property
    def edge_voice(self) -> str | None:
        return self.fallback_map.get("edge")

    @property
    def kokoro_sid(self) -> int | None:
        return resolve_kokoro_sid(self.kokoro_voice)

    @property
    def qwen3_language(self) -> str:
        return qwen3_language_for(self.language)

    def to_dict(self, include_hash: bool = True) -> dict[str, Any]:
        out: dict[str, Any] = {
            "schemaVersion": self.schema_version,
            "id": self.id,
            "name": self.name,
            "author": self.author,
            "language": self.language,
            "description": self.description,
            "voicePrompt": self.voice_prompt,
            "fallback": self.fallback_map,
            "tags": list(self.tags),
        }
        if self.sample_url:
            out["sampleUrl"] = self.sample_url
        if include_hash:
            out["voiceHash"] = self.voice_hash
        return out

    def to_json(self, include_hash: bool = True) -> str:
        return json.dumps(self.to_dict(include_hash=include_hash), ensure_ascii=False, indent=2) + "\n"

    def summary(self) -> dict[str, Any]:
        out = self.to_dict(include_hash=True)
        out["source"] = self.source
        return out


def qwen3_language_for(language: str) -> str:
    prefix = str(language or "").split("-", 1)[0].lower()
    return QWEN3_LANGUAGE_BY_PREFIX.get(prefix, "Auto")


def resolve_kokoro_sid(value: str | None) -> int | None:
    """Map a ``fallback.kokoro`` value (``zf_001`` or ``sid:N``) to a speaker id, or None."""
    if not value:
        return None
    if value.startswith("sid:"):
        try:
            return int(value[4:])
        except ValueError:
            return None
    return KOKORO_V11_SPEAKER_IDS.get(value)


def canonical_json(obj: Any) -> str:
    return json.dumps(obj, ensure_ascii=False, sort_keys=True, separators=(",", ":"))


def compute_voice_hash(language: str, voice_prompt: str, fallback: Mapping[str, str]) -> str:
    """Stable 12-hex voice identity over the fields that define how the voice sounds.

    Name, author, description, tags and sampleUrl do not change the voice, so they are
    excluded: two packs that sound the same share one Qwen3 VoiceDesign cache entry.
    """
    material = {
        "schemaVersion": SCHEMA_VERSION,
        "language": language,
        "voicePrompt": voice_prompt,
        "fallback": {k: fallback[k] for k in FALLBACK_KEYS if fallback.get(k)},
    }
    return hashlib.sha256(canonical_json(material).encode("utf-8")).hexdigest()[:VOICE_HASH_LEN]


# ------------------------------------------------------------- validation ---


def _check_text(
    value: Any,
    field_name: str,
    max_chars: int,
    *,
    source: str,
    allow_newline: bool = False,
    allow_empty: bool = False,
) -> str:
    if not isinstance(value, str):
        raise VoicePackError("bad_type", f"{field_name} must be a string", field=field_name, source=source)
    text = unicodedata.normalize("NFC", value).strip()
    for ch in text:
        if ch == "\n" and allow_newline:
            continue
        cat = unicodedata.category(ch)
        if cat in ("Cc", "Cs") or ch in FORBIDDEN_FORMAT_CHARS:
            raise VoicePackError(
                "control_char",
                f"{field_name} contains forbidden character U+{ord(ch):04X}",
                field=field_name,
                source=source,
            )
    if not text and not allow_empty:
        raise VoicePackError("empty", f"{field_name} must not be empty", field=field_name, source=source)
    if len(text) > max_chars:
        raise VoicePackError(
            "too_long",
            f"{field_name} has {len(text)} chars, limit is {max_chars}",
            field=field_name,
            source=source,
        )
    return text


def validate_voice_prompt(value: Any, *, source: str = "") -> str:
    """Validate a free-text Qwen3 VoiceDesign prompt (also used for remote descriptors)."""
    return _check_text(value, "voicePrompt", MAX_PROMPT_CHARS, source=source)


def validate_pack_id(value: Any, *, source: str = "", field_name: str = "id") -> str:
    if not isinstance(value, str):
        raise VoicePackError("bad_type", f"{field_name} must be a string", field=field_name, source=source)
    if not ID_RE.match(value):
        raise VoicePackError(
            "bad_format",
            f"{field_name} {value!r} must match {ID_RE.pattern} (no paths, dots or uppercase)",
            field=field_name,
            source=source,
        )
    if value in WINDOWS_RESERVED:
        raise VoicePackError("reserved_name", f"{field_name} {value!r} is a reserved device name", field=field_name, source=source)
    return value


def validate_fallback(value: Any, *, source: str = "") -> dict[str, str]:
    if not isinstance(value, dict):
        raise VoicePackError("bad_type", "fallback must be an object", field="fallback", source=source)
    unknown = sorted(set(value) - set(FALLBACK_KEYS))
    if unknown:
        raise VoicePackError("unknown_field", f"fallback has unknown keys {unknown}", field="fallback", source=source)
    out: dict[str, str] = {}
    for key, pattern in (("kokoro", KOKORO_RE), ("edge", EDGE_RE)):
        raw = value.get(key)
        if raw is None or raw == "":
            continue
        if not isinstance(raw, str):
            raise VoicePackError("bad_type", f"fallback.{key} must be a string", field=f"fallback.{key}", source=source)
        if not pattern.match(raw):
            raise VoicePackError(
                "bad_format",
                f"fallback.{key} {raw!r} must match {pattern.pattern}",
                field=f"fallback.{key}",
                source=source,
            )
        out[key] = raw
    if not out:
        raise VoicePackError("missing_field", "fallback needs at least one of kokoro/edge", field="fallback", source=source)
    return out


def validate_https_url(value: Any, field_name: str, *, source: str = "") -> str:
    url = _check_text(value, field_name, MAX_URL_CHARS, source=source)
    if any(ch.isspace() for ch in url):
        raise VoicePackError("bad_url", f"{field_name} must not contain whitespace", field=field_name, source=source)
    parts = urllib.parse.urlsplit(url)
    if parts.scheme != "https" or not parts.hostname:
        raise VoicePackError("bad_url", f"{field_name} must be an https:// URL", field=field_name, source=source)
    if "@" in parts.netloc:
        raise VoicePackError("bad_url", f"{field_name} must not carry credentials", field=field_name, source=source)
    return url


def validate_pack_dict(obj: Any, *, source: str = "") -> VoicePack:
    """Strictly validate a decoded pack object and return a normalized VoicePack."""
    if not isinstance(obj, dict):
        raise VoicePackError("not_object", "voice pack must be a JSON object", source=source)
    unknown = sorted(set(obj) - ALLOWED_FIELDS)
    if unknown:
        raise VoicePackError("unknown_field", f"unknown fields {unknown}", field=unknown[0], source=source)
    for name in REQUIRED_FIELDS:
        if name not in obj:
            raise VoicePackError("missing_field", f"missing required field {name}", field=name, source=source)
    if obj["schemaVersion"] != SCHEMA_VERSION:
        raise VoicePackError(
            "bad_schema_version",
            f"schemaVersion must be {SCHEMA_VERSION!r}, got {obj['schemaVersion']!r}",
            field="schemaVersion",
            source=source,
        )
    pack_id = validate_pack_id(obj["id"], source=source)
    name = _check_text(obj["name"], "name", MAX_NAME_CHARS, source=source)
    author = _check_text(obj["author"], "author", MAX_AUTHOR_CHARS, source=source)
    language = _check_text(obj["language"], "language", 35, source=source)
    if not LANGUAGE_RE.match(language):
        raise VoicePackError("bad_format", f"language {language!r} must be a BCP-47 tag like zh-CN", field="language", source=source)
    description = _check_text(
        obj["description"], "description", MAX_DESCRIPTION_CHARS, source=source, allow_newline=True, allow_empty=True
    )
    voice_prompt = validate_voice_prompt(obj["voicePrompt"], source=source)
    fallback = validate_fallback(obj["fallback"], source=source)

    tags_raw = obj.get("tags", [])
    if not isinstance(tags_raw, list):
        raise VoicePackError("bad_type", "tags must be an array of strings", field="tags", source=source)
    if len(tags_raw) > MAX_TAGS:
        raise VoicePackError("too_long", f"at most {MAX_TAGS} tags", field="tags", source=source)
    tags: list[str] = []
    for tag in tags_raw:
        clean = _check_text(tag, "tags[]", MAX_TAG_CHARS, source=source)
        if clean not in tags:
            tags.append(clean)

    sample_url = None
    if obj.get("sampleUrl") not in (None, ""):
        sample_url = validate_https_url(obj["sampleUrl"], "sampleUrl", source=source)

    voice_hash = compute_voice_hash(language, voice_prompt, fallback)
    declared = obj.get("voiceHash")
    if declared is not None:
        if not isinstance(declared, str) or not HASH_RE.match(declared):
            raise VoicePackError("bad_format", "voiceHash must be 12 lowercase hex chars", field="voiceHash", source=source)
        if declared != voice_hash:
            raise VoicePackError(
                "hash_mismatch",
                f"declared voiceHash {declared} != computed {voice_hash}",
                field="voiceHash",
                source=source,
            )
    return VoicePack(
        id=pack_id,
        name=name,
        author=author,
        language=language,
        description=description,
        voice_prompt=voice_prompt,
        fallback=tuple((k, fallback[k]) for k in FALLBACK_KEYS if k in fallback),
        tags=tuple(tags),
        sample_url=sample_url,
        voice_hash=voice_hash,
        source=source,
    )


def _reject_constant(name: str) -> Any:
    raise ValueError(f"non-standard JSON constant {name}")


def _no_duplicate_keys(pairs: list[tuple[str, Any]]) -> dict[str, Any]:
    out: dict[str, Any] = {}
    for key, value in pairs:
        if key in out:
            raise ValueError(f"duplicate key {key!r}")
        out[key] = value
    return out


def decode_strict_json(data: bytes, *, source: str = "", max_bytes: int = MAX_PACK_BYTES) -> Any:
    if not isinstance(data, (bytes, bytearray)):
        raise VoicePackError("bad_type", "expected raw bytes", source=source)
    if len(data) > max_bytes:
        raise VoicePackError("too_large", f"{len(data)} bytes exceeds limit {max_bytes}", source=source)
    try:
        text = bytes(data).decode("utf-8")
    except UnicodeDecodeError as exc:
        raise VoicePackError("not_utf8", f"not valid UTF-8 ({exc.reason} at byte {exc.start})", source=source) from None
    if text.startswith("\ufeff"):
        text = text[1:]
    try:
        return json.loads(text, object_pairs_hook=_no_duplicate_keys, parse_constant=_reject_constant)
    except (ValueError, RecursionError) as exc:
        raise VoicePackError("bad_json", f"invalid JSON: {exc}", source=source) from None


def parse_pack_bytes(data: bytes, *, source: str = "") -> VoicePack:
    return validate_pack_dict(decode_strict_json(data, source=source), source=source)


def _check_pack_filename(name: str, *, source: str) -> None:
    if not name.lower().endswith(VOICE_PACK_SUFFIX):
        raise VoicePackError(
            "bad_extension", f"voice packs must be named *{VOICE_PACK_SUFFIX}, got {name!r}", source=source
        )


def load_pack_file(path: str | Path) -> VoicePack:
    p = Path(path)
    source = str(p)
    _check_pack_filename(p.name, source=source)
    try:
        st = p.lstat()
    except OSError as exc:
        raise VoicePackError("io_error", f"cannot stat: {exc}", source=source) from None
    if stat.S_ISLNK(st.st_mode) or not stat.S_ISREG(st.st_mode):
        raise VoicePackError("bad_type", "voice pack must be a regular file (no links)", source=source)
    if st.st_size > MAX_PACK_BYTES:
        raise VoicePackError("too_large", f"{st.st_size} bytes exceeds limit {MAX_PACK_BYTES}", source=source)
    with p.open("rb") as fh:
        data = fh.read(MAX_PACK_BYTES + 1)
    return parse_pack_bytes(data, source=source)


@dataclass
class ScanResult:
    packs: list[VoicePack] = field(default_factory=list)
    errors: list[VoicePackError] = field(default_factory=list)


def scan_dir(path: str | Path, *, recursive: bool = False) -> ScanResult:
    """Load every ``*.voice.json`` in a folder; invalid files are reported, not raised."""
    root = Path(path)
    result = ScanResult()
    if not root.is_dir():
        result.errors.append(VoicePackError("io_error", "not a directory", source=str(root)))
        return result
    pattern = "**/*" if recursive else "*"
    seen: dict[str, VoicePack] = {}
    for p in sorted(root.glob(pattern)):
        if not p.name.lower().endswith(VOICE_PACK_SUFFIX):
            continue
        try:
            pack = load_pack_file(p)
        except VoicePackError as exc:
            result.errors.append(exc)
            continue
        if pack.id in seen:
            result.errors.append(
                VoicePackError("duplicate_id", f"id {pack.id!r} already loaded from {seen[pack.id].source}", source=str(p))
            )
            continue
        seen[pack.id] = pack
        result.packs.append(pack)
    return result


def load_builtin_packs() -> list[VoicePack]:
    result = scan_dir(BUILTIN_DIR)
    if result.errors:
        raise result.errors[0]
    return result.packs


# ---------------------------------------------------------------- install ---


def install_pack(pack: VoicePack, dest_dir: str | Path, *, overwrite: bool = False) -> Path:
    """Write ``<id>.voice.json`` into dest_dir. The file name comes from the validated id only."""
    validate_pack_id(pack.id)
    dest = Path(dest_dir)
    dest.mkdir(parents=True, exist_ok=True)
    dest_resolved = dest.resolve()
    target = dest_resolved / f"{pack.id}{VOICE_PACK_SUFFIX}"
    if target.parent != dest_resolved:
        raise VoicePackError("zip_slip", f"refusing to write outside {dest_resolved}", source=str(target))
    if target.exists():
        try:
            existing = load_pack_file(target)
        except VoicePackError:
            existing = None
        if existing is not None and existing == pack:
            return target
        if not overwrite:
            raise VoicePackError("exists", f"{target.name} exists with different content (use overwrite)", source=str(target))
    fd, tmp = tempfile.mkstemp(prefix=".voicepack-", suffix=".tmp", dir=str(dest_resolved))
    try:
        with os.fdopen(fd, "wb") as fh:
            fh.write(pack.to_json(include_hash=True).encode("utf-8"))
        os.replace(tmp, target)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise
    return target


# -------------------------------------------------------------------- zip ---


def _zip_entry_is_unsafe(info: zipfile.ZipInfo) -> str | None:
    name = info.filename
    if "\x00" in name:
        return "NUL in entry name"
    if name.startswith(("/", "\\")):
        return "absolute path"
    if re.match(r"^[A-Za-z]:", name):
        return "drive-letter path"
    parts = re.split(r"[\\/]+", name)
    if any(part == ".." for part in parts):
        return "parent directory traversal"
    mode = (info.external_attr >> 16) & 0o170000
    if mode == stat.S_IFLNK:
        return "symlink entry"
    return None


def import_zip(
    archive: str | Path | bytes,
    dest_dir: str | Path | None = None,
    *,
    overwrite: bool = False,
    source: str = "",
) -> list[VoicePack]:
    """Validate every pack in a zip and install all of them, or none.

    Any traversal/absolute/symlink entry (Zip-Slip), any file type outside
    ``*.voice.json`` + README/LICENSE text, oversize or invalid pack rejects the
    whole archive before anything is written.
    """
    if isinstance(archive, (bytes, bytearray)):
        if len(archive) > MAX_ZIP_BYTES:
            raise VoicePackError("too_large", f"archive exceeds {MAX_ZIP_BYTES} bytes", source=source)
        src_label = source or "<zip bytes>"
        fh: Any = io.BytesIO(bytes(archive))
    else:
        p = Path(archive)
        src_label = source or str(p)
        if not p.name.lower().endswith(".zip"):
            raise VoicePackError("bad_extension", "archive must be a .zip", source=src_label)
        if p.stat().st_size > MAX_ZIP_BYTES:
            raise VoicePackError("too_large", f"archive exceeds {MAX_ZIP_BYTES} bytes", source=src_label)
        fh = p.open("rb")
    try:
        try:
            zf = zipfile.ZipFile(fh)
        except zipfile.BadZipFile as exc:
            raise VoicePackError("bad_zip", f"not a zip archive: {exc}", source=src_label) from None
        with zf:
            infos = zf.infolist()
            if len(infos) > MAX_ZIP_ENTRIES:
                raise VoicePackError("zip_bomb", f"{len(infos)} entries exceeds {MAX_ZIP_ENTRIES}", source=src_label)
            total = 0
            candidates: list[zipfile.ZipInfo] = []
            for info in infos:
                reason = _zip_entry_is_unsafe(info)
                if reason:
                    raise VoicePackError("zip_slip", f"unsafe entry {info.filename!r}: {reason}", source=src_label)
                total += info.file_size
                if total > MAX_ZIP_UNCOMPRESSED_BYTES:
                    raise VoicePackError("zip_bomb", "uncompressed size exceeds limit", source=src_label)
                if info.is_dir():
                    continue
                base = re.split(r"[\\/]+", info.filename)[-1]
                lower = base.lower()
                if lower.endswith(VOICE_PACK_SUFFIX):
                    if info.file_size > MAX_PACK_BYTES:
                        raise VoicePackError("too_large", f"{info.filename!r} exceeds {MAX_PACK_BYTES} bytes", source=src_label)
                    candidates.append(info)
                elif lower.endswith(ZIP_IGNORED_SUFFIXES) or lower in ZIP_IGNORED_BASENAMES:
                    continue
                else:
                    raise VoicePackError(
                        "bad_extension",
                        f"forbidden file type in voice pack archive: {info.filename!r}",
                        source=src_label,
                    )
            if not candidates:
                raise VoicePackError("empty", f"archive contains no *{VOICE_PACK_SUFFIX}", source=src_label)
            packs: list[VoicePack] = []
            ids: set[str] = set()
            for info in candidates:
                entry_src = f"{src_label}!{info.filename}"
                with zf.open(info) as member:
                    data = member.read(MAX_PACK_BYTES + 1)
                pack = parse_pack_bytes(data, source=entry_src)
                if pack.id in ids:
                    raise VoicePackError("duplicate_id", f"id {pack.id!r} appears twice", source=entry_src)
                ids.add(pack.id)
                packs.append(pack)
    finally:
        fh.close()
    if dest_dir is not None:
        dest = Path(dest_dir)
        if not overwrite:
            for pack in packs:
                target = dest / f"{pack.id}{VOICE_PACK_SUFFIX}"
                if target.exists():
                    try:
                        same = load_pack_file(target) == pack
                    except VoicePackError:
                        same = False
                    if not same:
                        raise VoicePackError("exists", f"{target.name} exists with different content", source=str(target))
        for pack in packs:
            install_pack(pack, dest, overwrite=overwrite)
    return packs


# ----------------------------------------------------------------- remote ---


HttpGet = Callable[[str, int], bytes]


def normalize_remote_url(url: str) -> str:
    """Validate an https URL; rewrite GitHub ``blob``/``raw`` page links to raw.githubusercontent.com."""
    clean = validate_https_url(url, "url")
    parts = urllib.parse.urlsplit(clean)
    host = (parts.hostname or "").lower()
    if host in ("github.com", "www.github.com"):
        segs = [s for s in parts.path.split("/") if s]
        if len(segs) >= 5 and segs[2] in ("blob", "raw"):
            owner, repo, _kind, ref = segs[0], segs[1], segs[2], segs[3]
            rest = "/".join(segs[4:])
            return f"https://raw.githubusercontent.com/{owner}/{repo}/{ref}/{rest}"
    return clean


class _HttpsOnlyRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):  # type: ignore[override]
        if urllib.parse.urlsplit(newurl).scheme != "https":
            raise VoicePackError("bad_url", f"redirect to non-https URL refused: {newurl}", source=req.full_url)
        return super().redirect_request(req, fp, code, msg, headers, newurl)


def default_http_get(url: str, max_bytes: int, timeout_sec: float = 15.0) -> bytes:
    opener = urllib.request.build_opener(_HttpsOnlyRedirect())
    req = urllib.request.Request(url, headers={"User-Agent": "H2T-VoicePack/1"})
    with opener.open(req, timeout=timeout_sec) as resp:
        data = resp.read(max_bytes + 1)
    if len(data) > max_bytes:
        raise VoicePackError("too_large", f"download exceeds {max_bytes} bytes", source=url)
    return data


def _download(url: str, max_bytes: int, http_get: HttpGet | None) -> bytes:
    getter = http_get or default_http_get
    try:
        data = getter(url, max_bytes)
    except VoicePackError:
        raise
    except Exception as exc:  # network errors, HTTP errors, timeouts
        raise VoicePackError("http_error", f"download failed: {exc}", source=url) from None
    if not isinstance(data, (bytes, bytearray)):
        raise VoicePackError("http_error", "transport returned non-bytes", source=url)
    if len(data) > max_bytes:
        raise VoicePackError("too_large", f"download exceeds {max_bytes} bytes", source=url)
    return bytes(data)


@dataclass(frozen=True)
class IndexEntry:
    id: str
    url: str
    voice_hash: str


def parse_index_bytes(data: bytes, *, base_url: str) -> list[IndexEntry]:
    obj = decode_strict_json(data, source=base_url, max_bytes=MAX_INDEX_BYTES)
    if not isinstance(obj, dict) or obj.get("schemaVersion") != INDEX_SCHEMA_VERSION:
        raise VoicePackError("bad_schema_version", f"index must declare schemaVersion {INDEX_SCHEMA_VERSION!r}", source=base_url)
    packs = obj.get("packs")
    if not isinstance(packs, list):
        raise VoicePackError("bad_type", "index.packs must be an array", field="packs", source=base_url)
    if len(packs) > MAX_INDEX_ENTRIES:
        raise VoicePackError("too_long", f"index lists more than {MAX_INDEX_ENTRIES} packs", field="packs", source=base_url)
    entries: list[IndexEntry] = []
    for i, item in enumerate(packs):
        src = f"{base_url}#packs[{i}]"
        if not isinstance(item, dict) or set(item) - {"id", "url", "voiceHash"}:
            raise VoicePackError("bad_type", "index entry must be {id,url,voiceHash}", source=src)
        pack_id = validate_pack_id(item.get("id"), source=src)
        raw_url = item.get("url")
        if not isinstance(raw_url, str):
            raise VoicePackError("bad_type", "index entry url must be a string", field="url", source=src)
        url = normalize_remote_url(urllib.parse.urljoin(base_url, raw_url))
        vh = item.get("voiceHash")
        if not isinstance(vh, str) or not HASH_RE.match(vh):
            raise VoicePackError("bad_format", "index entry voiceHash must be 12 hex chars", field="voiceHash", source=src)
        entries.append(IndexEntry(id=pack_id, url=url, voice_hash=vh))
    return entries


def fetch_index(url: str, *, http_get: HttpGet | None = None) -> list[IndexEntry]:
    norm = normalize_remote_url(url)
    return parse_index_bytes(_download(norm, MAX_INDEX_BYTES, http_get), base_url=norm)


def fetch_voice_pack(
    url: str,
    dest_dir: str | Path | None = None,
    *,
    http_get: HttpGet | None = None,
    expected_hash: str | None = None,
    overwrite: bool = False,
) -> list[VoicePack]:
    """Fetch a ``*.voice.json``, a ``.zip`` bundle or an ``h2t-voice-index-v1`` index over HTTPS.

    Every pack is fully validated before anything is written to dest_dir.
    """
    norm = normalize_remote_url(url)
    path = urllib.parse.urlsplit(norm).path.lower()
    if expected_hash is not None and not HASH_RE.match(expected_hash):
        raise VoicePackError("bad_format", "expected hash must be 12 hex chars", source=norm)
    if path.endswith(VOICE_PACK_SUFFIX):
        packs = [parse_pack_bytes(_download(norm, MAX_PACK_BYTES, http_get), source=norm)]
    elif path.endswith(".zip"):
        packs = import_zip(_download(norm, MAX_ZIP_BYTES, http_get), None, source=norm)
    elif path.endswith(".json"):
        entries = parse_index_bytes(_download(norm, MAX_INDEX_BYTES, http_get), base_url=norm)
        packs = []
        for entry in entries:
            got = fetch_voice_pack(entry.url, None, http_get=http_get, expected_hash=entry.voice_hash)
            for pack in got:
                if pack.id != entry.id:
                    raise VoicePackError("bad_format", f"index says id {entry.id!r}, pack says {pack.id!r}", source=entry.url)
            packs.extend(got)
        if expected_hash is not None:
            raise VoicePackError("bad_format", "--expect-hash does not apply to an index", source=norm)
    else:
        raise VoicePackError("bad_extension", "URL must end with .voice.json, .zip or .json (index)", source=norm)
    if expected_hash is not None:
        if len(packs) != 1 or packs[0].voice_hash != expected_hash:
            got_hashes = [p.voice_hash for p in packs]
            raise VoicePackError("hash_mismatch", f"expected voiceHash {expected_hash}, got {got_hashes}", source=norm)
    ids = [p.id for p in packs]
    if len(set(ids)) != len(ids):
        raise VoicePackError("duplicate_id", f"duplicate ids in download: {ids}", source=norm)
    if dest_dir is not None:
        if not overwrite:
            for pack in packs:
                target = Path(dest_dir) / f"{pack.id}{VOICE_PACK_SUFFIX}"
                if target.exists():
                    try:
                        same = load_pack_file(target) == pack
                    except VoicePackError:
                        same = False
                    if not same:
                        raise VoicePackError("exists", f"{target.name} exists with different content", source=str(target))
        for pack in packs:
            install_pack(pack, dest_dir, overwrite=overwrite)
    return packs


# --------------------------------------------------------------- registry ---


class VoicePackRegistry:
    """In-memory id/voiceHash lookup over built-in and user voice packs."""

    def __init__(self, packs: Iterable[VoicePack] = ()):
        self._by_id: dict[str, VoicePack] = {}
        self._by_hash: dict[str, VoicePack] = {}
        self.errors: list[VoicePackError] = []
        for pack in packs:
            self.add(pack)

    @classmethod
    def default(cls, user_dirs: Sequence[str | Path] = ()) -> "VoicePackRegistry":
        reg = cls(load_builtin_packs())
        for d in user_dirs:
            result = scan_dir(d)
            reg.errors.extend(result.errors)
            for pack in result.packs:
                try:
                    reg.add(pack)
                except VoicePackError as exc:
                    reg.errors.append(exc)
        return reg

    def add(self, pack: VoicePack, *, replace: bool = False) -> None:
        existing = self._by_id.get(pack.id)
        if existing is not None and existing != pack and not replace:
            raise VoicePackError(
                "duplicate_id",
                f"id {pack.id!r} already registered from {existing.source or '<memory>'}",
                source=pack.source,
            )
        if existing is not None and self._by_hash.get(existing.voice_hash) is existing:
            del self._by_hash[existing.voice_hash]
        self._by_id[pack.id] = pack
        self._by_hash.setdefault(pack.voice_hash, pack)

    def get(self, pack_id: str) -> VoicePack | None:
        return self._by_id.get(pack_id)

    def require(self, pack_id: str) -> VoicePack:
        pack = self.get(pack_id)
        if pack is None:
            raise KeyError(f"unknown voice pack {pack_id!r}")
        return pack

    def by_hash(self, voice_hash: str) -> VoicePack | None:
        return self._by_hash.get(voice_hash)

    def ids(self) -> list[str]:
        return sorted(self._by_id)

    def list(self) -> list[VoicePack]:
        return [self._by_id[i] for i in self.ids()]

    def __len__(self) -> int:
        return len(self._by_id)

    def __contains__(self, pack_id: object) -> bool:
        return pack_id in self._by_id


# ------------------------------------------------------------ JSON Schema ---

VOICE_PACK_JSON_SCHEMA: dict[str, Any] = {
    "$schema": "https://json-schema.org/draft/2020-12/schema",
    "$id": "https://hades2together.dev/schemas/h2t-voice-prompt-v1.schema.json",
    "title": "H2T voice prompt pack (h2t-voice-prompt-v1)",
    "description": (
        "Pure-data voice description. voicePrompt drives Qwen3-TTS VoiceDesign on GPU clients; "
        "fallback names a Kokoro speaker (zf_001 or sid:N) and/or an Edge TTS neural voice for CPU clients. "
        "voiceHash = first 12 hex of SHA-256 over canonical JSON of "
        "{schemaVersion, language, voicePrompt, fallback}. Control characters are rejected in every string."
    ),
    "type": "object",
    "additionalProperties": False,
    "required": list(REQUIRED_FIELDS),
    "properties": {
        "schemaVersion": {"const": SCHEMA_VERSION},
        "id": {"type": "string", "pattern": ID_RE.pattern, "maxLength": 64},
        "name": {"type": "string", "minLength": 1, "maxLength": MAX_NAME_CHARS},
        "author": {"type": "string", "minLength": 1, "maxLength": MAX_AUTHOR_CHARS},
        "language": {"type": "string", "pattern": LANGUAGE_RE.pattern},
        "description": {"type": "string", "maxLength": MAX_DESCRIPTION_CHARS},
        "voicePrompt": {"type": "string", "minLength": 1, "maxLength": MAX_PROMPT_CHARS},
        "fallback": {
            "type": "object",
            "additionalProperties": False,
            "minProperties": 1,
            "properties": {
                "kokoro": {"type": "string", "pattern": KOKORO_RE.pattern},
                "edge": {"type": "string", "pattern": EDGE_RE.pattern},
            },
        },
        "tags": {
            "type": "array",
            "maxItems": MAX_TAGS,
            "items": {"type": "string", "minLength": 1, "maxLength": MAX_TAG_CHARS},
        },
        "sampleUrl": {"type": "string", "pattern": "^https://", "maxLength": MAX_URL_CHARS},
        "voiceHash": {"type": "string", "pattern": HASH_RE.pattern},
    },
}


# -------------------------------------------------------------------- CLI ---


def _emit(payload: dict[str, Any], as_json: bool, human: Callable[[], None], out: Any) -> None:
    if as_json:
        out.write(json.dumps(payload, ensure_ascii=False, indent=2) + "\n")
    else:
        human()


def _build_parser() -> argparse.ArgumentParser:
    common = argparse.ArgumentParser(add_help=False)
    common.add_argument("--json", action="store_true", help="machine-readable JSON output on stdout")
    parser = argparse.ArgumentParser(
        prog="voice_pack",
        description=f"Validate, list, import and fetch {SCHEMA_VERSION} voice packs (*{VOICE_PACK_SUFFIX}).",
        epilog="Exit codes: 0 ok, 1 validation or download failure, 2 usage error.",
    )
    sub = parser.add_subparsers(dest="cmd", metavar="COMMAND")
    sub.required = True

    p = sub.add_parser("list", parents=[common], help="list built-in packs plus packs in --dir folders")
    p.add_argument("--dir", action="append", default=[], metavar="DIR", help="extra folder to scan (repeatable)")

    p = sub.add_parser("show", parents=[common], help="print one pack by id")
    p.add_argument("id")
    p.add_argument("--dir", action="append", default=[], metavar="DIR", help="extra folder to scan (repeatable)")

    p = sub.add_parser("validate", parents=[common], help="strictly validate pack files")
    p.add_argument("files", nargs="+", metavar="FILE")

    p = sub.add_parser("hash", parents=[common], help="print the voiceHash of a pack file")
    p.add_argument("file", metavar="FILE")

    sub.add_parser("schema", parents=[common], help="print the JSON Schema of h2t-voice-prompt-v1")

    for name, target_help in (("import", "local .zip bundle"), ("fetch", "https URL (.voice.json, .zip or index .json)")):
        p = sub.add_parser(name, parents=[common], help=f"validate and install packs from a {target_help}")
        p.add_argument("target", metavar="ZIP" if name == "import" else "URL")
        g = p.add_mutually_exclusive_group(required=True)
        g.add_argument("--dest", metavar="DIR", help="install folder (written atomically, all-or-nothing)")
        g.add_argument("--dry-run", action="store_true", help="validate only, write nothing")
        p.add_argument("--overwrite", action="store_true", help="replace packs whose id exists with other content")
        if name == "fetch":
            p.add_argument("--expect-hash", metavar="HASH", help="require the single fetched pack to have this voiceHash")
    return parser


def main(argv: Sequence[str] | None = None, *, http_get: HttpGet | None = None, stdout: Any = None) -> int:
    out = stdout or sys.stdout
    parser = _build_parser()
    try:
        args = parser.parse_args(argv)
    except SystemExit as exc:
        return int(exc.code or 0)
    as_json = bool(getattr(args, "json", False))

    def fail(err: VoicePackError) -> int:
        _emit({"ok": False, "error": err.to_dict()}, as_json, lambda: out.write(f"error: {err}\n"), out)
        return 1

    try:
        if args.cmd == "list":
            reg = VoicePackRegistry.default(args.dir)
            packs = reg.list()
            payload = {
                "ok": not reg.errors,
                "schemaVersion": SCHEMA_VERSION,
                "packs": [p.summary() for p in packs],
                "errors": [e.to_dict() for e in reg.errors],
            }

            def human() -> None:
                for pk in packs:
                    out.write(f"{pk.id:24} {pk.voice_hash}  {pk.language:6} {pk.name}\n")
                for e in reg.errors:
                    out.write(f"error: {e}\n")

            _emit(payload, as_json, human, out)
            return 0 if not reg.errors else 1
        if args.cmd == "show":
            reg = VoicePackRegistry.default(args.dir)
            pack = reg.get(args.id)
            if pack is None:
                return fail(VoicePackError("not_found", f"no voice pack with id {args.id!r}"))
            _emit({"ok": True, "pack": pack.summary()}, as_json, lambda: out.write(pack.to_json()), out)
            return 0
        if args.cmd == "validate":
            results: list[dict[str, Any]] = []
            for f in args.files:
                try:
                    pk = load_pack_file(f)
                    results.append({"path": f, "ok": True, "id": pk.id, "voiceHash": pk.voice_hash})
                except VoicePackError as exc:
                    results.append({"path": f, "ok": False, "error": exc.to_dict()})
            ok = all(r["ok"] for r in results)

            def human() -> None:
                for r in results:
                    if r["ok"]:
                        out.write(f"ok    {r['path']}  id={r['id']} voiceHash={r['voiceHash']}\n")
                    else:
                        out.write(f"FAIL  {r['path']}  [{r['error']['code']}] {r['error']['message']}\n")

            _emit({"ok": ok, "results": results}, as_json, human, out)
            return 0 if ok else 1
        if args.cmd == "hash":
            pk = load_pack_file(args.file)
            _emit({"ok": True, "id": pk.id, "voiceHash": pk.voice_hash}, as_json, lambda: out.write(pk.voice_hash + "\n"), out)
            return 0
        if args.cmd == "schema":
            out.write(json.dumps(VOICE_PACK_JSON_SCHEMA, ensure_ascii=False, indent=2) + "\n")
            return 0
        if args.cmd in ("import", "fetch"):
            dest = None if args.dry_run else args.dest
            if args.cmd == "import":
                packs = import_zip(args.target, dest, overwrite=args.overwrite)
            else:
                packs = fetch_voice_pack(
                    args.target, dest, http_get=http_get, expected_hash=args.expect_hash, overwrite=args.overwrite
                )
            payload = {"ok": True, "installed": dest is not None, "dest": dest, "packs": [p.summary() for p in packs]}

            def human() -> None:
                verb = "installed" if dest is not None else "valid"
                for pk in packs:
                    out.write(f"{verb} {pk.id} voiceHash={pk.voice_hash}\n")

            _emit(payload, as_json, human, out)
            return 0
    except VoicePackError as exc:
        return fail(exc)
    except OSError as exc:
        return fail(VoicePackError("io_error", str(exc)))
    parser.print_usage(sys.stderr)
    return 2


if __name__ == "__main__":
    if hasattr(sys.stdout, "reconfigure"):
        sys.stdout.reconfigure(encoding="utf-8")
    sys.exit(main())
