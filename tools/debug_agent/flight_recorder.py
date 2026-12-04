#!/usr/bin/env python3
"""H2T D121 Flight Recorder: collect diagnostics and scrub PII / credentials.

The recorder gathers the readback files a running Hades2Together session
already writes (guest ``view-status.txt``, authority ``status.txt``, the
Hell2Modding ``LogOutput.log*`` Lua logs, recent snapshot / event logs) plus
version information, passes every byte through :class:`Scrubber`, re-checks
the result for residual secrets, and writes an atomic, scrubbed bundle
(directory + optional ``.zip``) with a machine-readable ``summary.json``.

Hard rules (D121):

* only plain-text diagnostics are collected (suffix allow-list); original
  game assets (``.pkg``, ``.sjson``, textures, audio, maps, binaries, the
  game's ``Content`` folder) are never read or packed;
  ``Saved Games`` (the real profile root) is never read;
* nothing leaves the recorder unscrubbed: user directories, IPv4/IPv6,
  Steam / GitHub / Bearer / JWT tokens, e-mail, sensitive environment
  values and ``KEY=secret`` assignments are replaced by placeholders;
* the scrubber is idempotent, so "scrub again and count" is the residual
  check that gates every write.

Pure standard library.  Command line: ``python tools/debug_agent/cli.py
capture --help`` (this file forwards to the same CLI).
"""

from __future__ import annotations

import datetime as _dt
import getpass
import hashlib
import io
import ipaddress
import json
import os
import platform
import re
import shutil
import socket
import subprocess
import sys
import zipfile
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Callable, Iterable, Mapping

SCHEMA = "h2t-debug-bundle-v1"
REPO_ROOT = Path(__file__).resolve().parents[2]
DEFAULT_MAX_BYTES = 256 * 1024
DEFAULT_MAX_SNAPSHOTS = 5

# Plain-text diagnostics only.  Everything else is refused (and reported).
ALLOWED_SUFFIXES = frozenset({".txt", ".log", ".json", ".jsonl", ".tsv", ".csv", ".md"})
ROTATED_LOG_RE = re.compile(r"(?i)\.log(?:\.\d+|\.bak|\.old)?$")
# Explicit deny list, only used to give a precise refusal reason.
ASSET_SUFFIXES = frozenset({
    ".pkg", ".pkg_manifest", ".sjson", ".lua", ".map_text", ".thing_bin", ".bik", ".bk2",
    ".fsb", ".bank", ".wav", ".ogg", ".mp3", ".png", ".dds", ".jpg", ".jpeg", ".tga",
    ".gr2", ".xnb", ".exe", ".dll", ".pdb", ".so", ".dylib", ".sav", ".save", ".zip",
    ".7z", ".rar", ".fx", ".csv_bin",
})
KNOWN_NAMES = {
    "view-status.txt": "view-status",
    "status.txt": "authority-status",
    "authority-status.txt": "authority-status",
    "hades ii.log": "game-log",
    "snapshots.tsv": "snapshot",
    "stages.txt": "run-log",
    "run-output.txt": "run-log",
    "door.log": "run-log",
}
SNAPSHOT_NAME_RE = re.compile(r"(?i)(snap|snapshot|ev2|event|trace|serialtrace)[\w.-]*\.(json|jsonl|tsv|txt|log)$")
INSTANCE_RE = re.compile(r"(?i)^(server|authority|host|guest\d*|seat\d+|auth)$")


class ForbiddenSourceError(Exception):
    """A source path is on the never-read list (Saved Games, game assets)."""


class UnsafeContentError(Exception):
    """Scrubbed content still contains findings; refuse to write / publish it."""


# --------------------------------------------------------------------------
# Scrubber
# --------------------------------------------------------------------------

_SENSITIVE_ENV_NAME_RE = re.compile(
    r"(?i)(TOKEN|SECRET|PASSWORD|PASSWD|PWD_?KEY|API_?KEY|ACCESS_?KEY|PRIVATE|CREDENTIAL|AUTH|SESSION|COOKIE|WEBHOOK)"
)
_IDENTITY_ENV_NAMES = (
    "USERNAME", "USER", "LOGNAME", "USERDOMAIN", "USERDOMAIN_ROAMINGPROFILE", "COMPUTERNAME",
    "HOSTNAME", "LOGONSERVER", "USERPROFILE", "HOMEPATH", "HOME", "ONEDRIVE", "ONEDRIVECONSUMER",
    "ONEDRIVECOMMERCIAL",
)
# Identity values that are also ordinary words / placeholders are never literal-replaced.
_LITERAL_STOPWORDS = frozenset({
    "user", "users", "admin", "administrator", "root", "home", "default", "public", "guest", "console",
    "server", "host", "localhost", "redacted", "token", "workgroup", "desktop", "player", "steam",
})
_PATHY_IDENTITY_ENV = {"USERPROFILE", "HOMEPATH", "HOME", "ONEDRIVE", "ONEDRIVECONSUMER", "ONEDRIVECOMMERCIAL",
                       "LOGONSERVER"}

_IPV4_RE = re.compile(
    r"(?<![\w.])((?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)(?:\.(?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)){3})(?![\w]|\.\d)"
)
_IPV6_CAND_RE = re.compile(
    r"(?<![\w:.])((?:[0-9A-Fa-f]{0,4}:){2,7}(?:[0-9A-Fa-f]{1,4}|(?:\d{1,3}\.){3}\d{1,3})?(?:%[\w.\-]+)?)(?![\w:])"
)


def _ipv4_sub(m: re.Match[str]) -> str:
    try:
        addr = ipaddress.IPv4Address(m.group(1))
    except ValueError:
        return m.group(0)
    if addr.is_loopback or addr.is_unspecified:
        return m.group(0)  # 127.x / 0.0.0.0 identify nobody and matter for diagnosis
    return "<ipv4>"


def _ipv6_sub(m: re.Match[str]) -> str:
    raw = m.group(1)
    if not re.search(r"[0-9A-Fa-f]", raw) or raw.count(":") < 2:
        return m.group(0)
    try:
        addr = ipaddress.IPv6Address(raw.split("%", 1)[0])
    except ValueError:
        return m.group(0)
    if addr.is_loopback or addr.is_unspecified:
        return m.group(0)
    return "<ipv6>"


# Public, identity-free addresses the pipeline itself writes (anonymous patch author, agent fallback).
SAFE_EMAILS = frozenset({"anonymous@hades2together.local", "h2t-debug-agent@users.noreply.github.com"})


def _secret_assign_sub(m: re.Match[str]) -> str:
    sep, val = m.group(2), m.group(3)
    if val.lower() in ("true", "false", "null", "none"):
        return m.group(0)
    if not sep.endswith(("'", '"')) and re.fullmatch(r"\d{1,5}", val):
        return m.group(0)  # small unquoted counts (e.g. JSON redaction tallies) are not secrets
    return f"{m.group(1)}{sep}<redacted>"


@dataclass
class _Rule:
    name: str
    pattern: re.Pattern[str]
    repl: str | Callable[[re.Match[str]], str]


def _base_rules() -> list[_Rule]:
    r = re.compile
    return [
        _Rule("private_key", r(r"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----.*?-----END [A-Z0-9 ]*PRIVATE KEY-----", re.S),
              "<private-key>"),
        _Rule("url_credentials", r(r"(?i)\b([a-z][a-z0-9+.\-]*://)[^\s/:@<>]+:[^\s/@<>]+@"), r"\1<cred>@"),
        _Rule("jwt", r(r"\beyJ[A-Za-z0-9_\-]{8,}\.[A-Za-z0-9_\-]{8,}\.[A-Za-z0-9_\-]{8,}"), "<jwt>"),
        _Rule("github_token", r(r"\b(?:gh[pousr]_[A-Za-z0-9]{20,255}|github_pat_[A-Za-z0-9_]{20,255})\b"),
              "<github-token>"),
        _Rule("api_key", r(r"\b(?:sk-[A-Za-z0-9_\-]{20,}|AKIA[0-9A-Z]{16}|AIza[0-9A-Za-z_\-]{35}|xox[abprs]-[A-Za-z0-9\-]{10,})\b"),
              "<api-key>"),
        _Rule("bearer", r(r"(?i)\b(bearer)\s+(?!<)[A-Za-z0-9\-._~+/]{8,}=*"), r"\1 <token>"),
        _Rule("basic_auth", r(r"(?i)\b(basic)\s+(?!<)[A-Za-z0-9+/]{12,}={0,2}"), r"\1 <token>"),
        _Rule("secret_assignment", r(
            r"(?i)\b([A-Za-z0-9_.\-]*(?:token|secret|password|passwd|api[_\-]?key|access[_\-]?key|private[_\-]?key"
            r"|credential|cookie|session[_\-]?id|ticket|authorization)[A-Za-z0-9_.\-]*)([\"']?\s*[:=]\s*[\"']?)(?!<|bearer\b|basic\b)"
            r"([^\s\"',;&}\]{[]+)"),
              _secret_assign_sub),
        _Rule("steam_id", r(r"(?<!\d)7656119\d{10}(?!\d)|\bSTEAM_[0-5]:[01]:\d+\b|\[U:1:\d+\]"), "<steamid>"),
        _Rule("steam_web_key", r(r"\b[0-9A-F]{32}\b"), "<steam-key>"),
        _Rule("hex_blob", r(r"\b[0-9A-Fa-f]{100,}\b"), "<hex-blob>"),
        _Rule("email", r(r"(?<![\w.+\-])[A-Za-z0-9._%+\-]+@[A-Za-z0-9\-]+(?:\.[A-Za-z0-9\-]+)*\.[A-Za-z]{2,}\b"),
              lambda m: m.group(0) if m.group(0).lower() in SAFE_EMAILS else "<email>"),
        _Rule("windows_user_dir", r(
            r"(?i)(\b[a-z]:(?:\\{1,2}|/)(?:users|documents and settings)(?:\\{1,2}|/))(?!<)([^\\/\r\n\"'<>|:*?]+)"),
              r"\1<user>"),
        _Rule("posix_user_dir", r(r"(?<![\w.])(/(?:home|Users)/)(?!<)([^/\s\"'<>:]+)"), r"\1<user>"),
        _Rule("mac_address", r(r"(?<![\w:\-])(?:[0-9A-Fa-f]{2}([:\-]))(?:[0-9A-Fa-f]{2}\1){4}[0-9A-Fa-f]{2}(?![\w:\-])"),
              "<mac>"),
        _Rule("ipv6", _IPV6_CAND_RE, _ipv6_sub),
        _Rule("ipv4", _IPV4_RE, _ipv4_sub),
    ]


class Scrubber:
    """Idempotent PII / credential scrubber.

    ``scrub(text)`` returns ``(clean_text, counts)``.  ``findings(text)`` is
    the residual check: it scrubs again and returns the non-zero counts, which
    is empty for any text this scrubber produced.
    """

    def __init__(self, extra_literals: Iterable[str] = (), environ: Mapping[str, str] | None = None,
                 include_host_identity: bool = True) -> None:
        env = dict(os.environ if environ is None else environ)
        literals: dict[str, str] = {}
        for name in _IDENTITY_ENV_NAMES:
            value = (env.get(name) or "").strip()
            if not value:
                continue
            if name in _PATHY_IDENTITY_ENV:
                # Paths are handled by the directory rules; keep the last segment as an identity literal.
                value = re.split(r"[\\/]+", value.rstrip("\\/"))[-1]
            literals.setdefault(value, f"<env:{name}>")
        for name, value in env.items():
            value = (value or "").strip()
            # Secret-looking values only (SESSIONNAME=Console must not shred the word "Console").
            if (len(value) >= 8 and _SENSITIVE_ENV_NAME_RE.search(name) and re.search(r"\d", value)
                    and not re.search(r"\s", value) and not re.match(r"^[A-Za-z]:[\\/]", value)):
                literals[value] = f"<env:{name}>"
        if include_host_identity:
            for value, label in ((_safe(getpass.getuser), "<user>"), (_safe(socket.gethostname), "<host>"),
                                 (_safe(platform.node), "<host>")):
                if value:
                    literals.setdefault(value, label)
        for value in extra_literals:
            if value and value.strip():
                literals[value.strip()] = "<redacted>"
        # Never treat placeholder-ish or tiny values as literals (would shred ordinary text).
        self._literals = sorted(((k, v) for k, v in literals.items()
                                 if len(k) >= 3 and "<" not in k and k.lower() not in _LITERAL_STOPWORDS),
                                key=lambda kv: -len(kv[0]))
        self._rules = _base_rules()
        if self._literals:
            self._literal_re = re.compile(
                "|".join(f"(?<![<:A-Za-z0-9]){re.escape(k)}(?![>A-Za-z0-9])" for k, _ in self._literals), re.I)
            self._literal_map = {k.lower(): v for k, v in self._literals}
        else:
            self._literal_re = None
            self._literal_map = {}

    def scrub(self, text: str) -> tuple[str, dict[str, int]]:
        counts: dict[str, int] = {}
        for rule in self._rules:
            text = self._apply(rule.name, rule.pattern, rule.repl, text, counts)
            if rule.name == "windows_user_dir" and self._literal_re is not None:
                # Literal identity values (user name, host, secret env values) right after paths.
                text = self._apply("env_literal", self._literal_re,
                                   lambda m: self._literal_map.get(m.group(0).lower(), "<redacted>"), text, counts)
        return text, counts

    def scrub_text(self, text: str) -> str:
        return self.scrub(text)[0]

    def findings(self, text: str) -> dict[str, int]:
        return {k: v for k, v in self.scrub(text)[1].items() if v}

    @staticmethod
    def _apply(name: str, pattern: re.Pattern[str], repl: str | Callable[[re.Match[str]], str], text: str,
               counts: dict[str, int]) -> str:
        n = 0

        def _sub(m: re.Match[str]) -> str:
            nonlocal n
            out = repl(m) if callable(repl) else m.expand(repl)
            if out != m.group(0):
                n += 1
            return out

        text = pattern.sub(_sub, text)
        if n:
            counts[name] = counts.get(name, 0) + n
        return text


def _safe(fn: Callable[[], str]) -> str:
    try:
        return (fn() or "").strip()
    except Exception:  # noqa: BLE001 - identity lookups must never break scrubbing
        return ""


# --------------------------------------------------------------------------
# Source guards
# --------------------------------------------------------------------------

def _saved_games_roots() -> list[str]:
    roots = []
    for base in (os.environ.get("USERPROFILE"), os.path.expanduser("~")):
        if base:
            roots.append(os.path.normcase(os.path.abspath(os.path.join(base, "Saved Games"))))
    return roots


def check_source(path: Path) -> None:
    """Raise :class:`ForbiddenSourceError` when *path* must never be read."""
    parts = [p.lower() for p in Path(os.path.abspath(path)).parts]
    if "saved games" in parts:
        raise ForbiddenSourceError(f"refusing to read under Saved Games: {path.name}")
    norm = os.path.normcase(os.path.abspath(path))
    for root in _saved_games_roots():
        if norm == root or norm.startswith(root + os.sep):
            raise ForbiddenSourceError(f"refusing to read under Saved Games: {path.name}")
    if "content" in parts:
        raise ForbiddenSourceError(f"refusing to read game Content folder: {path.name}")
    suffix = path.suffix.lower()
    if suffix in ASSET_SUFFIXES:
        raise ForbiddenSourceError(f"refusing to pack game asset / binary ({suffix}): {path.name}")
    if suffix not in ALLOWED_SUFFIXES and not ROTATED_LOG_RE.search(path.name):
        raise ForbiddenSourceError(f"not a plain-text diagnostic ({suffix or 'no suffix'}): {path.name}")


def classify(path: Path) -> str:
    name = path.name.lower()
    if name in KNOWN_NAMES:
        return KNOWN_NAMES[name]
    if name.startswith("logoutput.log") or ROTATED_LOG_RE.search(name):
        return "lua-log"
    if SNAPSHOT_NAME_RE.search(name):
        return "snapshot"
    return "file"


def _instance_label(path: Path) -> str:
    for part in reversed(path.parent.parts):
        if INSTANCE_RE.match(part):
            return part.lower()
    return ""


def read_tail(path: Path, max_bytes: int) -> tuple[str, int, bool]:
    size = path.stat().st_size
    with open(path, "rb") as fh:
        truncated = size > max_bytes
        if truncated:
            fh.seek(size - max_bytes)
        data = fh.read(max_bytes)
    if data.startswith(b"\xff\xfe") or data.startswith(b"\xfe\xff"):
        text = data.decode("utf-16", errors="replace")
    else:
        if data.startswith(b"\xef\xbb\xbf"):
            data = data[3:]
        text = data.decode("utf-8", errors="replace")
    if truncated:
        nl = text.find("\n")
        if 0 <= nl < 4096:
            text = text[nl + 1:]  # drop the partial first line
    return text.replace("\r\n", "\n"), size, truncated


# --------------------------------------------------------------------------
# Lua error extraction and suspect resolution (run on scrubbed text only)
# --------------------------------------------------------------------------

LUA_ERR_RE = re.compile(
    r"(?i)(stack traceback|attempt to (?:index|call|perform|compare|concatenate)|lua load failed|\[error\]|\berror\b"
    r"|assertion failed|\bassert\b|\bpanic\b|exception)"
)
LUA_LOC_RE = re.compile(r"([A-Za-z0-9_./\\\-]+\.lua):(\d+)")


def _normalize_message(msg: str) -> str:
    msg = re.sub(r"^\s*\[[^\]]*\]\s*", "", msg)
    msg = re.sub(r"0x[0-9A-Fa-f]+", "0x?", msg)
    msg = re.sub(r"\b\d+(\.\d+)?\b", "N", msg)
    return re.sub(r"\s+", " ", msg).strip()[:240]


def extract_lua_errors(text: str, source: str, limit: int = 40) -> list[dict[str, Any]]:
    out: list[dict[str, Any]] = []
    seen: set[str] = set()
    lines = text.split("\n")
    for i, line in enumerate(lines):
        if not LUA_ERR_RE.search(line):
            continue
        if re.search(r"(?i)\berrors?=0\b", line) and not LUA_LOC_RE.search(line):
            continue  # counters such as "viewGuard errors=0" are not errors
        locations = [(m.group(1), int(m.group(2))) for m in LUA_LOC_RE.finditer(line)]
        j = i + 1
        while j < len(lines) and j <= i + 8 and re.match(r"^\s+(\S+\.lua:\d+|\[C\]|in )", lines[j]):
            locations += [(m.group(1), int(m.group(2))) for m in LUA_LOC_RE.finditer(lines[j])]
            j += 1
        key = _normalize_message(line)
        if key in seen:
            for e in out:
                if e["signature"] == key:
                    e["count"] += 1
            continue
        seen.add(key)
        out.append({"source": source, "line_no": i + 1, "message": line.strip()[:400], "signature": key,
                    "locations": [{"file": f, "line": n} for f, n in locations[:12]], "count": 1})
        if len(out) >= limit:
            break
    return out


class SuspectResolver:
    """Map ``plugins/client/guest.lua:120`` style locations to repository files."""

    def __init__(self, repo_root: Path) -> None:
        self.repo_root = Path(repo_root)
        self._index: dict[str, list[str]] | None = None

    def _build(self) -> dict[str, list[str]]:
        index: dict[str, list[str]] = {}
        for sub in ("src", "tools", "tests"):
            base = self.repo_root / sub
            if not base.is_dir():
                continue
            for dirpath, dirnames, filenames in os.walk(base):
                dirnames[:] = [d for d in dirnames if not d.startswith(".") and d != "__pycache__"]
                for fn in filenames:
                    if fn.endswith((".lua", ".py")):
                        rel = Path(dirpath, fn).relative_to(self.repo_root).as_posix()
                        index.setdefault(fn.lower(), []).append(rel)
        return index

    def resolve(self, raw: str) -> str | None:
        if self._index is None:
            self._index = self._build()
        parts = [p for p in re.split(r"[\\/]+", raw) if p and p not in (".", "..")]
        if not parts:
            return None
        candidates = self._index.get(parts[-1].lower(), [])
        if not candidates:
            return None
        norm = ["src" if p.lower() == "plugins" else p.lower() for p in parts]

        def score(rel: str) -> tuple[int, int]:
            rp = [p.lower() for p in rel.split("/")]
            k = 0
            while k < min(len(rp), len(norm)) and rp[-1 - k] == norm[-1 - k]:
                k += 1
            return (k, 1 if rp[0] == "src" else 0)

        return max(candidates, key=score)

    def suspects(self, errors: list[dict[str, Any]], limit: int = 15) -> list[dict[str, Any]]:
        tally: dict[tuple[str, int], dict[str, Any]] = {}
        for err in errors:
            for loc in err.get("locations", []):
                rel = self.resolve(loc["file"])
                if not rel:
                    continue
                key = (rel, int(loc["line"]))
                item = tally.setdefault(key, {"path": rel, "line": key[1], "hits": 0, "raw": loc["file"],
                                              "signature": err["signature"]})
                item["hits"] += err.get("count", 1)
        return sorted(tally.values(), key=lambda s: (-s["hits"], s["path"], s["line"]))[:limit]


# --------------------------------------------------------------------------
# Version info
# --------------------------------------------------------------------------

def version_info(repo_root: Path) -> dict[str, Any]:
    info: dict[str, Any] = {"python": platform.python_version(), "os": f"{platform.system()} {platform.release()}"}
    toml = Path(repo_root) / "thunderstore.toml"
    if toml.is_file():
        m = re.search(r'(?m)^versionNumber\s*=\s*"([^"]+)"', toml.read_text(encoding="utf-8", errors="replace"))
        if m:
            info["mod_version"] = m.group(1)
    git = shutil.which("git")
    if git and (Path(repo_root) / ".git").exists():
        def run(*args: str) -> str:
            try:
                return subprocess.run([git, *args], cwd=repo_root, capture_output=True, text=True,
                                      timeout=15).stdout.strip()
            except (OSError, subprocess.SubprocessError):
                return ""
        info["git_head"] = run("rev-parse", "--short=12", "HEAD")
        info["git_branch"] = run("rev-parse", "--abbrev-ref", "HEAD")
        info["git_dirty"] = bool(run("status", "--porcelain", "--untracked-files=no"))
    return info


# --------------------------------------------------------------------------
# Bundle
# --------------------------------------------------------------------------

@dataclass
class CollectedFile:
    role: str
    arcname: str
    source: str
    bytes_in: int
    truncated: bool
    text: str
    redactions: dict[str, int]
    sha256: str = ""

    def meta(self) -> dict[str, Any]:
        return {"role": self.role, "arcname": self.arcname, "source": self.source, "bytes_in": self.bytes_in,
                "bytes_out": len(self.text.encode("utf-8")), "truncated": self.truncated, "sha256": self.sha256,
                "redactions": self.redactions}


@dataclass
class DiagnosticBundle:
    bundle_id: str
    created: str
    version: dict[str, Any]
    files: list[CollectedFile]
    lua_errors: list[dict[str, Any]]
    suspects: list[dict[str, Any]]
    skipped: list[dict[str, str]]
    residual_findings: dict[str, int] = field(default_factory=dict)
    status_excerpts: dict[str, list[str]] = field(default_factory=dict)

    @property
    def redactions_total(self) -> dict[str, int]:
        total: dict[str, int] = {}
        for f in self.files:
            for k, v in f.redactions.items():
                total[k] = total.get(k, 0) + v
        return total

    @property
    def clean(self) -> bool:
        return not self.residual_findings

    def summary(self) -> dict[str, Any]:
        return {
            "schema": SCHEMA, "bundle_id": self.bundle_id, "created": self.created, "version": self.version,
            "files": [f.meta() for f in self.files], "lua_errors": self.lua_errors, "suspects": self.suspects,
            "skipped": self.skipped, "redactions": self.redactions_total,
            "residual_findings": self.residual_findings, "clean": self.clean,
            "status_excerpts": self.status_excerpts,
        }

    def to_markdown(self) -> str:
        return summary_markdown(self.summary())


def summary_markdown(s: Mapping[str, Any], max_errors: int = 8) -> str:
    v = s.get("version", {})
    lines = [f"# H2T diagnostic bundle `{s.get('bundle_id', '?')}`", "",
             f"- created: {s.get('created', '?')}",
             f"- mod: {v.get('mod_version', '?')} @ {v.get('git_head', '?')} ({v.get('git_branch', '?')}"
             f"{', dirty' if v.get('git_dirty') else ''})",
             f"- python {v.get('python', '?')} on {v.get('os', '?')}",
             f"- files: {len(s.get('files', []))}, skipped: {len(s.get('skipped', []))}, "
             f"redactions: {sum(s.get('redactions', {}).values())}, residual findings: "
             f"{sum(s.get('residual_findings', {}).values())}", ""]
    errs = s.get("lua_errors", [])
    if errs:
        lines += ["## Lua errors", ""]
        for e in errs[:max_errors]:
            lines.append(f"- `{e['source']}` x{e.get('count', 1)}: `{e['message'][:200]}`")
        lines.append("")
    sus = s.get("suspects", [])
    if sus:
        lines += ["## Suspect locations", "", "| file | line | hits |", "| --- | --- | --- |"]
        lines += [f"| `{x['path']}` | {x['line']} | {x['hits']} |" for x in sus]
        lines.append("")
    return "\n".join(lines)


def atomic_write_text(path: Path, text: str) -> None:
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(f".{path.name}.tmp-{os.getpid()}")
    with open(tmp, "w", encoding="utf-8", newline="\n") as fh:
        fh.write(text)
    os.replace(tmp, path)


def _safe_component(text: str) -> str:
    return re.sub(r"[^A-Za-z0-9._\-]+", "_", text).strip("._") or "file"


class FlightRecorder:
    """Collect, scrub and package diagnostics.  See module docstring."""

    def __init__(self, repo_root: Path | str = REPO_ROOT, scrubber: Scrubber | None = None,
                 max_bytes: int = DEFAULT_MAX_BYTES, max_snapshots: int = DEFAULT_MAX_SNAPSHOTS,
                 clock: Callable[[], _dt.datetime] | None = None) -> None:
        self.repo_root = Path(repo_root)
        self.scrubber = scrubber or Scrubber()
        self.max_bytes = max_bytes
        self.max_snapshots = max_snapshots
        self.clock = clock or (lambda: _dt.datetime.now(_dt.timezone.utc))
        self._paths: list[tuple[Path, str | None]] = []
        self._texts: list[tuple[str, str, str]] = []
        self.skipped: list[dict[str, str]] = []

    # -- sources ----------------------------------------------------------
    def add_file(self, path: Path | str, role: str | None = None) -> bool:
        path = Path(path)
        try:
            check_source(path)
        except ForbiddenSourceError as exc:
            self.skipped.append({"source": self.scrubber.scrub_text(str(path)), "reason": str(exc)})
            return False
        if not path.is_file():
            self.skipped.append({"source": self.scrubber.scrub_text(str(path)), "reason": "missing"})
            return False
        if all(p.resolve() != path.resolve() for p, _ in self._paths):
            self._paths.append((path, role))
        return True

    def add_text(self, name: str, text: str, role: str = "note") -> None:
        self._texts.append((name, text, role))

    def add_snapshot_dir(self, directory: Path | str) -> int:
        directory = Path(directory)
        check_source(directory / "probe.txt")  # refuses Saved Games / Content directories outright
        files = [p for p in directory.iterdir() if p.is_file()] if directory.is_dir() else []
        ok = []
        for p in files:
            try:
                check_source(p)
                ok.append(p)
            except ForbiddenSourceError as exc:
                self.skipped.append({"source": self.scrubber.scrub_text(str(p)), "reason": str(exc)})
        ok.sort(key=lambda p: (p.stat().st_mtime, p.name), reverse=True)
        for p in ok[: self.max_snapshots]:
            self.add_file(p, role="snapshot")
        return min(len(ok), self.max_snapshots)

    def discover(self, root: Path | str, max_depth: int = 7) -> int:
        """Walk *root* for known diagnostics, pruning Saved Games and Content folders."""
        root = Path(root)
        check_source(root / "probe.txt")
        found = 0
        snapshots: list[Path] = []
        base_depth = len(root.resolve().parts)
        for dirpath, dirnames, filenames in os.walk(root):
            depth = len(Path(dirpath).resolve().parts) - base_depth
            kept = []
            for d in dirnames:
                low = d.lower()
                if low in ("saved games", "content", ".git", "node_modules", "__pycache__"):
                    self.skipped.append({"source": self.scrubber.scrub_text(str(Path(dirpath, d))),
                                         "reason": f"pruned folder: {d}"})
                    continue
                kept.append(d)
            dirnames[:] = kept if depth < max_depth else []
            for fn in filenames:
                p = Path(dirpath, fn)
                role = classify(p)
                if role == "file":
                    continue
                if role == "snapshot":
                    snapshots.append(p)
                    continue
                if self.add_file(p, role):
                    found += 1
        snapshots = [p for p in snapshots if self._allowed(p)]
        snapshots.sort(key=lambda p: (p.stat().st_mtime, p.name), reverse=True)
        for p in snapshots[: self.max_snapshots]:
            if self.add_file(p, "snapshot"):
                found += 1
        return found

    def _allowed(self, p: Path) -> bool:
        try:
            check_source(p)
            return True
        except ForbiddenSourceError as exc:
            self.skipped.append({"source": self.scrubber.scrub_text(str(p)), "reason": str(exc)})
            return False

    # -- capture ----------------------------------------------------------
    def capture(self) -> DiagnosticBundle:
        files: list[CollectedFile] = []
        used: set[str] = set()
        for path, role in self._paths:
            role = role or classify(path)
            try:
                raw, size, truncated = read_tail(path, self.max_bytes)
            except OSError as exc:
                self.skipped.append({"source": self.scrubber.scrub_text(str(path)), "reason": f"unreadable: {exc}"})
                continue
            text, counts = self.scrubber.scrub(raw)
            inst = _instance_label(path)
            stem = self.scrubber.scrub_text(f"{inst}-{path.name}" if inst else path.name)
            arc = f"{role}/{_safe_component(stem)}"
            k = 2
            while arc in used:
                arc = f"{role}/{k}-{_safe_component(stem)}"
                k += 1
            used.add(arc)
            files.append(CollectedFile(role, arc, self.scrubber.scrub_text(str(path)), size, truncated, text, counts))
        for name, raw, role in self._texts:
            text, counts = self.scrubber.scrub(raw)
            arc = f"{role}/{_safe_component(name)}"
            used.add(arc)
            files.append(CollectedFile(role, arc, f"<{role}>", len(raw.encode("utf-8")), False, text, counts))

        residual: dict[str, int] = {}
        errors: list[dict[str, Any]] = []
        excerpts: dict[str, list[str]] = {}
        digest = hashlib.sha256()
        for f in files:
            f.sha256 = hashlib.sha256(f.text.encode("utf-8")).hexdigest()
            digest.update(f.arcname.encode("utf-8") + b"\0" + f.sha256.encode("ascii"))
            for k, v in self.scrubber.findings(f.text).items():
                residual[k] = residual.get(k, 0) + v
            if f.role in ("lua-log", "game-log", "view-status", "authority-status", "run-log"):
                errors += extract_lua_errors(f.text, f.arcname)
            if f.role in ("view-status", "authority-status"):
                excerpts[f.arcname] = [ln[:300] for ln in f.text.split("\n")[:20] if ln.strip()]
        suspects = SuspectResolver(self.repo_root).suspects(errors)
        now = self.clock()
        bundle_id = f"fr-{now.strftime('%Y%m%dT%H%M%SZ')}-{digest.hexdigest()[:8]}"
        version = json.loads(self.scrubber.scrub_text(json.dumps(version_info(self.repo_root))))
        return DiagnosticBundle(bundle_id, now.strftime("%Y-%m-%dT%H:%M:%SZ"), version, files, errors[:60],
                                suspects, list(self.skipped), residual, excerpts)

    # -- write ------------------------------------------------------------
    @staticmethod
    def write(bundle: DiagnosticBundle, out_dir: Path | str, make_zip: bool = False) -> dict[str, str]:
        """Write *bundle* atomically to ``out_dir/<bundle_id>/`` (and ``.zip``)."""
        if not bundle.clean:
            raise UnsafeContentError(f"residual findings after scrubbing: {bundle.residual_findings}")
        out_dir = Path(out_dir)
        out_dir.mkdir(parents=True, exist_ok=True)
        final = out_dir / bundle.bundle_id
        tmp = out_dir / f".{bundle.bundle_id}.tmp-{os.getpid()}"
        if tmp.exists():
            shutil.rmtree(tmp)
        tmp.mkdir()
        entries: list[tuple[str, str]] = [(f.arcname, f.text) for f in bundle.files]
        entries.append(("summary.json", json.dumps(bundle.summary(), ensure_ascii=False, indent=2) + "\n"))
        entries.append(("summary.md", bundle.to_markdown() + "\n"))
        try:
            for arc, text in entries:
                target = tmp / arc
                target.parent.mkdir(parents=True, exist_ok=True)
                with open(target, "w", encoding="utf-8", newline="\n") as fh:
                    fh.write(text)
            if final.exists():
                shutil.rmtree(final)
            os.replace(tmp, final)
        except BaseException:
            shutil.rmtree(tmp, ignore_errors=True)
            raise
        result = {"dir": str(final), "summary": str(final / "summary.json")}
        if make_zip:
            zpath = out_dir / f"{bundle.bundle_id}.zip"
            ztmp = out_dir / f".{bundle.bundle_id}.zip.tmp-{os.getpid()}"
            buf = io.BytesIO()
            with zipfile.ZipFile(buf, "w", zipfile.ZIP_DEFLATED) as zf:
                for arc, text in entries:
                    info = zipfile.ZipInfo(f"{bundle.bundle_id}/{arc}", date_time=(2020, 1, 1, 0, 0, 0))
                    info.compress_type = zipfile.ZIP_DEFLATED
                    zf.writestr(info, text.encode("utf-8"))
            with open(ztmp, "wb") as fh:
                fh.write(buf.getvalue())
            os.replace(ztmp, zpath)
            result["zip"] = str(zpath)
        return result


def load_summary(bundle_dir: Path | str) -> dict[str, Any]:
    """Read ``summary.json`` of a written bundle (a directory or the file itself)."""
    p = Path(bundle_dir)
    if p.is_dir():
        p = p / "summary.json"
    data = json.loads(p.read_text(encoding="utf-8"))
    if data.get("schema") != SCHEMA:
        raise ValueError(f"not a {SCHEMA} summary: {p.name}")
    return data


if __name__ == "__main__":  # pragma: no cover - thin forwarder
    sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
    from debug_agent.cli import main

    sys.exit(main())
