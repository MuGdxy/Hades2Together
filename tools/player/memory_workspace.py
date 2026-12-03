"""Long-Term Memory Workspace for H2T AgentPlayer Slow Brain (D113).

Pure-stdlib, human-friendly Markdown workspace that lets players pass any local
folder (e.g. `--memory-dir D:\\H2T_Memory\\xingguang`) as an AI teammate's
persistent memory across runs. Players can freely open, edit, or drop custom
`.md` / `.txt` / `.json` notes into the folder with any text editor.

Workspace layout (auto-initialized on demand, never overwriting existing files):
- `MEMORY.md` (+ any user top-level `.md`/`.txt`/`.json`): highest-priority
  pinned memories and direct player instructions.
- `preferences.md`: player/teammate preferences, favorite weapons & build habits.
- `boss_lessons.md`: cross-run Boss mechanics & wipe lessons.
- `banter_memories.md`: memorable duo highlights & inside jokes.
- `runs/`: compact per-run Markdown summaries (`YYYYMMDD_HHMMSS_<run_id>.md`)
  plus a lightweight `runs/index.json` index and `runs/archive/` for pruned runs.
- `.memory_state.json`: hidden internal deduplication & plan-version state.

Quick 5-line integration example for Slow Brain (`run_dual_brain.py`):
    ws = MemoryWorkspace(args.memory_dir)
    mem = ws.scan_for_startup(persona=persona_label, seat_name=seat_name, partner_name=partner_name)
    preamble = f"{preamble}\\n\\n{mem['promptBlock']}"
    # ... after SlowBrain returns JSON reply:
    handle_slow_plan_memory(reply, ws)
"""

from __future__ import annotations

import argparse
import hashlib
import io
import json
import os
import re
import shutil
import stat
import subprocess
import sys
import threading
import time
import uuid
import zipfile
from datetime import datetime
from pathlib import Path
from typing import Any, Callable

# Optional reuse of Hades II zh-CN font-atlas sanitizer from tools/player/blackboard.py
try:
    from tools.player.blackboard import sanitize_hades2_zh_text as _bb_sanitize_zh
except Exception:
    try:
        from blackboard import sanitize_hades2_zh_text as _bb_sanitize_zh
    except Exception:
        _bb_sanitize_zh = None


# ----------------------------------------------------------------- Constants --

ALLOWED_TEXT_EXTENSIONS: frozenset[str] = frozenset({".md", ".markdown", ".txt", ".json"})
DEFAULT_MAX_STARTUP_CHARS: int = 2400
DEFAULT_MAX_RECENT_RUNS: int = 5
DEFAULT_MAX_FILE_BYTES: int = 256 * 1024
STATE_FILENAME: str = ".memory_state.json"
RUNS_DIRNAME: str = "runs"
ARCHIVE_DIRNAME: str = "archive"
RUNS_INDEX_FILENAME: str = "index.json"
PACK_MANIFEST_FILENAME: str = "h2t_memory_manifest.json"
BACKUPS_DIRNAME: str = ".backups"
MAX_IMPORT_TOTAL_BYTES: int = 50 * 1024 * 1024

DEFAULT_GITIGNORE: str = (
    "# H2T AgentPlayer Memory Workspace internal/temp files\n"
    ".memory_state.json\n"
    ".backups/\n"
    "*.tmp\n"
    ".*.tmp\n"
    "__pycache__/\n"
    ".DS_Store\n"
    "Thumbs.db\n"
)

CATEGORY_FILE_MAP: dict[str, str] = {
    "note": "MEMORY.md",
    "pinned": "MEMORY.md",
    "memory": "MEMORY.md",
    "preference": "preferences.md",
    "preferences": "preferences.md",
    "pref": "preferences.md",
    "build": "preferences.md",
    "boss": "boss_lessons.md",
    "boss_lesson": "boss_lessons.md",
    "boss_lessons": "boss_lessons.md",
    "lesson": "boss_lessons.md",
    "banter": "banter_memories.md",
    "banter_memory": "banter_memories.md",
    "highlight": "banter_memories.md",
}

CANONICAL_CATEGORY_MAP: dict[str, str] = {
    "note": "note",
    "pinned": "note",
    "memory": "note",
    "preference": "preference",
    "preferences": "preference",
    "pref": "preference",
    "build": "build",
    "boss": "boss",
    "boss_lesson": "boss",
    "boss_lessons": "boss",
    "lesson": "boss",
    "banter": "banter",
    "banter_memory": "banter",
    "highlight": "banter",
}

STANDARD_TEMPLATES: dict[str, str] = {
    "MEMORY.md": (
        "# 置顶长期记忆 (MEMORY)\n"
        "<!-- 在这里写下给 AI 队友的最高优先级长期叮嘱（例如喜欢的流派、商店习惯、称呼等），每次开局前都会最先读入。 -->\n"
    ),
    "preferences.md": (
        "# 偏好与构筑习惯 (Preferences)\n"
        "<!-- 记录玩家与队友的常用武器、神明祝福流派偏好、双人默契与称呼。 -->\n"
    ),
    "boss_lessons.md": (
        "# Boss 机制与翻车教训 (Boss Lessons)\n"
        "<!-- 记录历局 Boss 招式应对、优先击杀顺序与翻车复盘教训。 -->\n"
    ),
    "banter_memories.md": (
        "# 双人高光与趣味回忆 (Banter Memories)\n"
        "<!-- 记录好玩的名场面与双人梗，供搭档在合适时机自然提起。 -->\n"
    ),
}

STANDARD_FILE_TIERS: dict[str, int] = {
    "memory.md": 0,
    "preferences.md": 2,
    "boss_lessons.md": 3,
    "banter_memories.md": 4,
}

OUTCOME_ZH_LABELS: dict[str, str] = {
    "victory": "通关胜利",
    "clear": "通关胜利",
    "defeat": "战败回营",
    "wipe": "全员倒地",
    "abandoned": "中途撤退",
    "in_progress": "中途记录",
}

_HTML_COMMENT_RE = re.compile(r"<!--.*?-->", re.DOTALL)
_DEDUPE_MARKER_RE = re.compile(r"<!--\s*dedupe:\s*([^\s>]+)\s*-->")
_SAFE_RUN_ID_RE = re.compile(r"[^A-Za-z0-9_-]+")
_WORKSPACE_LOCK = threading.RLock()


class MemorySecurityError(ValueError):
    """Raised when a requested path attempts to escape the memory workspace."""


# ----------------------------------------------------------- Text & IO Utils --


def sanitize_for_game_display(text: str) -> str:
    """Filter text to Hades II zh-CN font-safe characters (optional display helper).

    Raw Markdown memory files always retain full UTF-8 Chinese; call this helper
    (or pass `zh_safe=True`) only when rendering text directly into game UI.
    """
    raw = str(text or "")
    if not raw:
        return ""
    if _bb_sanitize_zh is not None:
        return _bb_sanitize_zh(raw)
    # Fallback: strip non-BMP emojis if blackboard is unavailable.
    return "".join(ch for ch in raw if ord(ch) <= 0xFFFF)


def _strip_bom(text: str) -> str:
    return text.lstrip("\ufeff")


def _atomic_write_bytes(path: Path, data: bytes) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(f".{path.name}.{os.getpid()}.{uuid.uuid4().hex[:8]}.tmp")
    tmp.write_bytes(data)
    last_err: Exception | None = None
    for _ in range(30):
        try:
            os.replace(tmp, path)
            return
        except PermissionError as exc:
            last_err = exc
            time.sleep(0.01)
    try:
        tmp.unlink(missing_ok=True)
    except OSError:
        pass
    if last_err is not None:
        raise last_err


def _atomic_write_text(path: Path, text: str) -> None:
    clean = _strip_bom(str(text))
    _atomic_write_bytes(path, clean.encode("utf-8"))


def _atomic_write_json(path: Path, payload: Any) -> None:
    raw = json.dumps(payload, ensure_ascii=False, indent=2) + "\n"
    _atomic_write_text(path, raw)


def _read_json_safe(path: Path, default: Any) -> Any:
    if not path.is_file():
        return default
    for attempt in range(10):
        try:
            raw = _strip_bom(path.read_text(encoding="utf-8"))
            if not raw.strip():
                return default
            return json.loads(raw)
        except (PermissionError, OSError, json.JSONDecodeError):
            if attempt == 9:
                return default
            time.sleep(0.01)
    return default


def _is_binary_bytes(sample: bytes) -> bool:
    return b"\x00" in sample[:4096]


def _normalize_category(category: str | None) -> str:
    key = str(category or "note").strip().lower().replace("-", "_").replace(" ", "_")
    return CANONICAL_CATEGORY_MAP.get(key, "note")


def _category_target_file(category: str | None) -> str:
    key = str(category or "note").strip().lower().replace("-", "_").replace(" ", "_")
    return CATEGORY_FILE_MAP.get(key, "MEMORY.md")


def _compute_dedupe_key(
    category: str,
    title: str,
    content: str,
    dedupe_key: str | None = None,
) -> str:
    if isinstance(dedupe_key, str) and dedupe_key.strip():
        cleaned = re.sub(r"\s+", "_", dedupe_key.strip().lower())
        return f"key:{cleaned}"
    digest = hashlib.sha256(
        f"{category}|{title.strip().lower()}|{' '.join(content.strip().split()).lower()}".encode("utf-8")
    ).hexdigest()[:16]
    return f"auto:{digest}"


def _clean_markdown_for_prompt(
    raw: str,
    is_standard_template: bool = False,
    strip_frontmatter: bool = False,
) -> str:
    """Strip HTML comments (and optional frontmatter) and normalize blank lines."""
    text = _strip_bom(raw)
    if strip_frontmatter and text.startswith("---"):
        raw_lines = text.splitlines()
        for idx in range(1, len(raw_lines)):
            if raw_lines[idx].strip() == "---":
                text = "\n".join(raw_lines[idx + 1 :])
                break
    without_comments = _HTML_COMMENT_RE.sub("", text)
    lines = [line.rstrip() for line in without_comments.splitlines()]
    # Collapse repeated blank lines
    compact: list[str] = []
    prev_blank = True
    for line in lines:
        is_blank = not line.strip()
        if is_blank and prev_blank:
            continue
        compact.append(line)
        prev_blank = is_blank
    while compact and not compact[-1].strip():
        compact.pop()
    if not compact:
        return ""
    if is_standard_template:
        # If only the starter H1 heading remains with no actual entries, treat as empty.
        non_heading = [ln for ln in compact if not ln.lstrip().startswith("#")]
        if not non_heading:
            return ""
    return "\n".join(compact).strip()


def _escape_xml_attr(val: str) -> str:
    return (
        str(val or "")
        .replace("&", "&amp;")
        .replace('"', "&quot;")
        .replace("<", "&lt;")
        .replace(">", "&gt;")
    )


def _parse_timestamp(ts: Any) -> datetime:
    if isinstance(ts, (int, float)) and ts > 0:
        return datetime.fromtimestamp(float(ts))
    if isinstance(ts, str) and ts.strip():
        s = ts.strip().replace("Z", "+00:00")
        try:
            return datetime.fromisoformat(s)
        except ValueError:
            pass
    return datetime.now()


# ----------------------------------------------------------- MemoryWorkspace --


class MemoryWorkspace:
    """Sandboxed, human-editable Markdown long-term memory workspace for Slow Brain."""

    def __init__(
        self,
        root_dir: str | Path,
        max_startup_chars: int = DEFAULT_MAX_STARTUP_CHARS,
        max_recent_runs: int = DEFAULT_MAX_RECENT_RUNS,
        max_file_bytes: int = DEFAULT_MAX_FILE_BYTES,
        auto_init: bool = True,
    ) -> None:
        self.root = Path(root_dir).resolve(strict=False)
        self.max_startup_chars = max(64, int(max_startup_chars))
        self.max_recent_runs = max(0, int(max_recent_runs))
        self.max_file_bytes = max(1024, int(max_file_bytes))
        self.runs_dir = self.root / RUNS_DIRNAME
        self.archive_dir = self.runs_dir / ARCHIVE_DIRNAME
        self.runs_index_path = self.runs_dir / RUNS_INDEX_FILENAME
        self.state_path = self.root / STATE_FILENAME
        if auto_init:
            try:
                self.ensure_initialized()
            except OSError:
                # Zero-error degradation if root_dir is read-only or unavailable at init.
                pass

    # ------------------------------------------------------- Initialization --

    def ensure_initialized(self) -> dict[str, Any]:
        """Create standard workspace folders and starter Markdown files if missing."""
        created: list[str] = []
        with _WORKSPACE_LOCK:
            self.root.mkdir(parents=True, exist_ok=True)
            self.runs_dir.mkdir(parents=True, exist_ok=True)
            for filename, template in STANDARD_TEMPLATES.items():
                target = self.root / filename
                if not target.exists():
                    _atomic_write_text(target, template)
                    created.append(filename)
            if not self.runs_index_path.exists():
                _atomic_write_json(self.runs_index_path, {"schemaVersion": 1, "runs": [], "archivedCount": 0})
                created.append(f"{RUNS_DIRNAME}/{RUNS_INDEX_FILENAME}")
        return {"ok": True, "workspace": str(self.root), "created": created}

    # ------------------------------------------------------------- Security --

    def _is_within_root(self, resolved: Path) -> bool:
        try:
            resolved.relative_to(self.root)
            return True
        except ValueError:
            return False

    def _is_safe_existing_path(self, path: Path) -> bool:
        """Verify that `path` and every symlink ancestor stay strictly inside `self.root`."""
        try:
            rel_parts = path.relative_to(self.root).parts
        except ValueError:
            return False
        cur = self.root
        for part in rel_parts:
            cur = cur / part
            try:
                is_reparse = cur.is_symlink() or (hasattr(cur, "is_junction") and cur.is_junction())
                if is_reparse:
                    target = cur.resolve(strict=False)
                    if not self._is_within_root(target):
                        return False
            except OSError:
                return False
        try:
            final_resolved = path.resolve(strict=False)
        except OSError:
            return False
        return self._is_within_root(final_resolved)

    def _resolve_safe_path(self, rel_path: str | Path, *, allow_root: bool = False) -> Path:
        """Resolve a relative path strictly inside `self.root`; reject all escapes."""
        raw = str(rel_path if rel_path is not None else "").strip()
        if not raw:
            raise MemorySecurityError("Empty relative path is not allowed")
        if "\x00" in raw:
            raise MemorySecurityError("Null byte in path is not allowed")
        if raw.startswith(("/", "\\")):
            raise MemorySecurityError(f"Absolute or rooted path rejected: {raw!r}")
        if ":" in raw:
            raise MemorySecurityError(f"Drive letter or ADS colon rejected: {raw!r}")
        if Path(raw).is_absolute():
            raise MemorySecurityError(f"Absolute path rejected: {raw!r}")

        parts = [p for p in re.split(r"[\\/]+", raw) if p != ""]
        if not parts:
            raise MemorySecurityError(f"Invalid empty path: {raw!r}")
        for part in parts:
            if part in (".", ".."):
                raise MemorySecurityError(f"Path traversal segment rejected: {raw!r}")

        candidate = self.root.joinpath(*parts)

        # Check every existing segment along the path for escaping symlinks/junctions
        cur = self.root
        for part in parts:
            cur = cur / part
            try:
                is_reparse = cur.is_symlink() or (hasattr(cur, "is_junction") and cur.is_junction())
                if is_reparse:
                    link_target = cur.resolve(strict=False)
                    if not self._is_within_root(link_target):
                        raise MemorySecurityError(f"Symlink escapes workspace: {raw!r}")
            except MemorySecurityError:
                raise
            except OSError:
                raise MemorySecurityError(f"Unresolvable path component: {raw!r}")

        try:
            resolved = candidate.resolve(strict=False)
        except OSError as exc:
            raise MemorySecurityError(f"Cannot resolve path {raw!r}: {exc}") from exc

        if not self._is_within_root(resolved):
            raise MemorySecurityError(f"Resolved path escapes workspace: {raw!r}")
        if not allow_root and resolved == self.root:
            raise MemorySecurityError("Workspace root itself is not a readable note file")
        return resolved

    # ------------------------------------------------------------ Discovery --

    def _classify_tier(self, rel_posix: str) -> int:
        lower = rel_posix.lower()
        if "/" not in lower:
            if lower in STANDARD_FILE_TIERS:
                return STANDARD_FILE_TIERS[lower]
            return 1  # User custom top-level .md / .txt / .json note
        if lower.startswith(f"{RUNS_DIRNAME}/"):
            return 6
        return 5  # Non-hidden user subdirectory notes

    def _discover_files(self) -> tuple[list[dict[str, Any]], dict[str, int]]:
        """Safely walk `self.root` without following escaping or directory symlinks."""
        stats = {
            "skippedUnsafe": 0,
            "skippedTooLarge": 0,
            "skippedBinary": 0,
            "skippedNonText": 0,
            "totalBytes": 0,
            "totalRuns": 0,
        }
        discovered: list[dict[str, Any]] = []
        if not self.root.is_dir():
            return discovered, stats

        stack: list[Path] = [self.root]
        visited_dirs: set[Path] = set()
        try:
            visited_dirs.add(self.root.resolve(strict=False))
        except OSError:
            pass

        while stack:
            current_dir = stack.pop()
            try:
                entries = sorted(current_dir.iterdir(), key=lambda p: p.name.lower())
            except OSError:
                continue

            for entry in entries:
                name = entry.name
                # Ignore hidden files and directories (e.g., .memory_state.json, .git, .tmp)
                if name.startswith("."):
                    continue

                try:
                    rel_posix = entry.relative_to(self.root).as_posix()
                except ValueError:
                    stats["skippedUnsafe"] += 1
                    continue

                # Never traverse archive dir or internal runs index
                if rel_posix.lower() == f"{RUNS_DIRNAME}/{ARCHIVE_DIRNAME}":
                    continue
                if rel_posix.lower() == f"{RUNS_DIRNAME}/{RUNS_INDEX_FILENAME}":
                    continue

                try:
                    is_link = entry.is_symlink() or (hasattr(entry, "is_junction") and entry.is_junction())
                except OSError:
                    stats["skippedUnsafe"] += 1
                    continue

                if is_link:
                    if not self._is_safe_existing_path(entry):
                        stats["skippedUnsafe"] += 1
                        continue
                    # Never follow directory symlinks (prevents cycles & outside mounts)
                    try:
                        if entry.is_dir():
                            stats["skippedUnsafe"] += 1
                            continue
                    except OSError:
                        stats["skippedUnsafe"] += 1
                        continue

                try:
                    if entry.is_dir():
                        # Also detect Windows directory junctions via resolve outside root
                        resolved_dir = entry.resolve(strict=False)
                        if not self._is_within_root(resolved_dir):
                            stats["skippedUnsafe"] += 1
                            continue
                        if resolved_dir not in visited_dirs:
                            visited_dirs.add(resolved_dir)
                            stack.append(entry)
                        continue
                    if not entry.is_file():
                        continue
                except OSError:
                    stats["skippedUnsafe"] += 1
                    continue

                if not self._is_safe_existing_path(entry):
                    stats["skippedUnsafe"] += 1
                    continue

                ext = entry.suffix.lower()
                if ext not in ALLOWED_TEXT_EXTENSIONS:
                    stats["skippedNonText"] += 1
                    continue

                try:
                    st = entry.stat()
                except OSError:
                    continue

                if st.st_size > self.max_file_bytes:
                    stats["skippedTooLarge"] += 1
                    continue

                try:
                    raw_bytes = entry.read_bytes()
                except OSError:
                    continue

                if _is_binary_bytes(raw_bytes):
                    stats["skippedBinary"] += 1
                    continue

                text = _strip_bom(raw_bytes.decode("utf-8", errors="replace"))
                tier = self._classify_tier(rel_posix)
                is_std_tpl = "/" not in rel_posix and rel_posix.lower() in STANDARD_FILE_TIERS
                cleaned = _clean_markdown_for_prompt(
                    text,
                    is_standard_template=is_std_tpl,
                    strip_frontmatter=(tier == 6),
                )
                stats["totalBytes"] += st.st_size
                if tier == 6:
                    stats["totalRuns"] += 1

                discovered.append(
                    {
                        "relPath": rel_posix,
                        "path": entry,
                        "tier": tier,
                        "bytes": st.st_size,
                        "mtime": float(st.st_mtime),
                        "text": text,
                        "cleaned": cleaned,
                        "hasContent": bool(cleaned),
                    }
                )

        return discovered, stats

    def _sort_discovered(self, items: list[dict[str, Any]]) -> tuple[list[dict[str, Any]], list[dict[str, Any]]]:
        """Sort non-run notes by (tier asc, mtime desc, relPath asc) and runs newest-first."""
        non_runs = [x for x in items if x["tier"] != 6]
        runs = [x for x in items if x["tier"] == 6]

        non_runs.sort(key=lambda x: (x["tier"], -x["mtime"], x["relPath"].lower()))
        # Runs filenames begin with YYYYMMDD_HHMMSS_, so sorting by filename desc + mtime desc puts newest first.
        runs.sort(key=lambda x: (x["relPath"].lower(), x["mtime"]), reverse=True)
        return non_runs, runs

    # --------------------------------------------------------- Startup Scan --

    def scan_for_startup(
        self,
        persona: str | None = None,
        seat_name: str | None = None,
        partner_name: str | None = None,
        max_chars: int | None = None,
        zh_safe: bool = False,
    ) -> dict[str, Any]:
        """Scan workspace before Slow Brain starts and return a budget-capped `<long_term_memory>` block."""
        budget = max(64, int(max_chars)) if max_chars is not None else self.max_startup_chars
        with _WORKSPACE_LOCK:
            discovered, stats = self._discover_files()
        non_runs, runs = self._sort_discovered(discovered)

        # Split runs into active recent window vs older runs omitted by max_recent_runs
        recent_runs = runs[: self.max_recent_runs] if self.max_recent_runs > 0 else []
        older_runs = runs[self.max_recent_runs :] if self.max_recent_runs > 0 else runs
        ordered = non_runs + recent_runs

        attrs = [f'workspace="{_escape_xml_attr(self.root.name or str(self.root))}"']
        if seat_name:
            attrs.append(f'seat="{_escape_xml_attr(seat_name)}"')
        if partner_name:
            attrs.append(f'partner="{_escape_xml_attr(partner_name)}"')
        if persona:
            attrs.append(f'persona="{_escape_xml_attr(persona)}"')

        open_tag = f"<long_term_memory {' '.join(attrs)}>"
        close_tag = "</long_term_memory>"
        overhead = len(open_tag) + len(close_tag) + 2  # surrounding newlines

        # Reserve modest footer space for truncation notice if needed
        footer_reserve = 96 if budget >= 360 else 0
        body_budget = max(40, budget - overhead - footer_reserve)

        sections: list[str] = []
        used_chars = 0
        files_included: list[str] = []
        truncated_files: list[str] = []
        budget_omitted_files: list[str] = []
        older_run_omitted_files: list[str] = [r["relPath"] for r in older_runs if r["hasContent"]]
        file_records: list[dict[str, Any]] = []
        included_runs = 0
        files_with_content = sum(1 for item in discovered if item["hasContent"])

        for item in ordered:
            rel = item["relPath"]
            content = item["cleaned"]
            if zh_safe and content:
                content = sanitize_for_game_display(content)

            if not content:
                file_records.append(
                    {
                        "relPath": rel,
                        "tier": item["tier"],
                        "bytes": item["bytes"],
                        "mtime": round(item["mtime"], 3),
                        "status": "empty_template",
                    }
                )
                continue

            header = f"## [{rel}]\n"
            full_section = f"{header}{content}"
            sep_len = 2 if sections else 0
            remaining = body_budget - used_chars - sep_len

            if remaining >= len(full_section):
                sections.append(full_section)
                used_chars += sep_len + len(full_section)
                files_included.append(rel)
                if item["tier"] == 6:
                    included_runs += 1
                file_records.append(
                    {
                        "relPath": rel,
                        "tier": item["tier"],
                        "bytes": item["bytes"],
                        "mtime": round(item["mtime"], 3),
                        "status": "included",
                    }
                )
            elif remaining >= len(header) + 24:
                suffix = f"\n...(已截断，可用 read_note('{rel}') 查看全文)"
                avail = remaining - len(header) - len(suffix)
                if avail >= 12:
                    snippet = content[:avail].rstrip() + suffix
                else:
                    short_suffix = "...(已截断)"
                    avail2 = max(4, remaining - len(header) - len(short_suffix))
                    snippet = content[:avail2].rstrip() + short_suffix
                partial_section = f"{header}{snippet}"
                sections.append(partial_section)
                used_chars += sep_len + len(partial_section)
                files_included.append(rel)
                truncated_files.append(rel)
                if item["tier"] == 6:
                    included_runs += 1
                file_records.append(
                    {
                        "relPath": rel,
                        "tier": item["tier"],
                        "bytes": item["bytes"],
                        "mtime": round(item["mtime"], 3),
                        "status": "truncated",
                    }
                )
            else:
                budget_omitted_files.append(rel)
                file_records.append(
                    {
                        "relPath": rel,
                        "tier": item["tier"],
                        "bytes": item["bytes"],
                        "mtime": round(item["mtime"], 3),
                        "status": "omitted",
                    }
                )

        for r in older_runs:
            file_records.append(
                {
                    "relPath": r["relPath"],
                    "tier": r["tier"],
                    "bytes": r["bytes"],
                    "mtime": round(r["mtime"], 3),
                    "status": "omitted_older_run" if r["hasContent"] else "empty_template",
                }
            )

        if not sections:
            empty_msg = "(长期记忆工作区已就绪，暂无历史记忆条目；后续可按需通过 memoryWrite 记录高价值偏好或教训。)"
            if zh_safe:
                empty_msg = sanitize_for_game_display(empty_msg)
            summary_body = empty_msg
        else:
            summary_body = "\n\n".join(sections)

        omitted_files = budget_omitted_files + older_run_omitted_files

        # Append compact truncation/omission hint if room permits
        hint_parts: list[str] = []
        hint_targets = list(dict.fromkeys(truncated_files + budget_omitted_files))
        if hint_targets:
            shown = ", ".join(hint_targets[:4])
            extra = f" 等{len(hint_targets)}个文件" if len(hint_targets) > 4 else ""
            hint_parts.append(f"{shown}{extra} 未完整展开，需要细节可定向回查")
        if older_run_omitted_files:
            hint_parts.append(f"另有 {len(older_run_omitted_files)} 局更早战报未展开")
        if hint_parts:
            hint_line = "[提示: " + "；".join(hint_parts) + "]"
            if zh_safe:
                hint_line = sanitize_for_game_display(hint_line)
            candidate_body = f"{summary_body}\n\n{hint_line}"
            if len(open_tag) + len(close_tag) + 2 + len(candidate_body) <= budget:
                summary_body = candidate_body

        # Hard guarantee: promptBlock never exceeds `budget`
        max_body_len = max(0, budget - len(open_tag) - len(close_tag) - 2)
        if len(summary_body) > max_body_len:
            if max_body_len > 3:
                summary_body = summary_body[: max_body_len - 3].rstrip() + "..."
            else:
                summary_body = summary_body[:max_body_len]

        prompt_block = f"{open_tag}\n{summary_body}\n{close_tag}"
        if len(prompt_block) > budget:
            prompt_block = prompt_block[:budget]

        manifest = {
            "filesScanned": len(discovered),
            "filesWithContent": files_with_content,
            "filesIncluded": files_included,
            "truncatedFiles": truncated_files,
            "omittedFiles": omitted_files,
            "totalBytes": stats["totalBytes"],
            "totalRuns": stats["totalRuns"],
            "includedRuns": included_runs,
            "skippedUnsafe": stats["skippedUnsafe"],
            "skippedTooLarge": stats["skippedTooLarge"],
            "skippedBinary": stats["skippedBinary"],
            "skippedNonText": stats["skippedNonText"],
            "files": file_records,
        }

        return {
            "ok": True,
            "workspace": str(self.root),
            "promptBlock": prompt_block,
            "summary": summary_body,
            "chars": len(prompt_block),
            "maxChars": budget,
            "context": {
                "persona": str(persona or ""),
                "seatName": str(seat_name or ""),
                "partnerName": str(partner_name or ""),
            },
            "manifest": manifest,
        }

    # ------------------------------------------------------ Targeted Lookup --

    def read_note(
        self,
        rel_path: str | Path,
        max_chars: int = 4000,
        zh_safe: bool = False,
    ) -> dict[str, Any]:
        """Read a single note strictly inside `self.root` (read-only targeted lookup)."""
        resolved = self._resolve_safe_path(rel_path)
        if not resolved.exists() or not resolved.is_file():
            raise FileNotFoundError(f"Memory note not found: {rel_path}")

        st = resolved.stat()
        if st.st_size > self.max_file_bytes:
            raise ValueError(f"Memory note exceeds max_file_bytes ({st.st_size} > {self.max_file_bytes})")

        raw_bytes = resolved.read_bytes()
        if _is_binary_bytes(raw_bytes):
            raise ValueError(f"Binary file cannot be read as a text memory note: {rel_path}")

        content = _strip_bom(raw_bytes.decode("utf-8", errors="replace"))
        if zh_safe:
            content = sanitize_for_game_display(content)

        total_chars = len(content)
        limit = max(1, int(max_chars))
        truncated = total_chars > limit
        if truncated:
            content = content[: max(1, limit - 3)].rstrip() + "..."

        rel_posix = resolved.relative_to(self.root).as_posix()
        return {
            "ok": True,
            "relPath": rel_posix,
            "content": content,
            "totalChars": total_chars,
            "truncated": truncated,
            "bytes": st.st_size,
        }

    def list_notes(self) -> dict[str, Any]:
        """List all valid notes currently discovered in the workspace."""
        with _WORKSPACE_LOCK:
            discovered, stats = self._discover_files()
        non_runs, runs = self._sort_discovered(discovered)
        ordered = non_runs + runs
        return {
            "ok": True,
            "workspace": str(self.root),
            "count": len(ordered),
            "totalBytes": stats["totalBytes"],
            "totalRuns": stats["totalRuns"],
            "skippedUnsafe": stats["skippedUnsafe"],
            "files": [
                {
                    "relPath": item["relPath"],
                    "tier": item["tier"],
                    "bytes": item["bytes"],
                    "mtime": round(item["mtime"], 3),
                    "hasContent": item["hasContent"],
                }
                for item in ordered
            ],
        }

    # ---------------------------------------------- Dedupe State & Writings --

    def _load_state(self) -> dict[str, Any]:
        raw = _read_json_safe(self.state_path, None)
        if not isinstance(raw, dict):
            return {"schemaVersion": 1, "processedPlanTokens": [], "dedupeKeys": {}}
        tokens = raw.get("processedPlanTokens")
        keys = raw.get("dedupeKeys")
        return {
            "schemaVersion": 1,
            "processedPlanTokens": list(tokens) if isinstance(tokens, list) else [],
            "dedupeKeys": dict(keys) if isinstance(keys, dict) else {},
        }

    def _save_state(self, state: dict[str, Any]) -> None:
        # Keep bounded plan token history to avoid unbounded growth
        tokens = state.get("processedPlanTokens")
        if isinstance(tokens, list) and len(tokens) > 500:
            state["processedPlanTokens"] = tokens[-500:]
        _atomic_write_json(self.state_path, state)

    def _file_has_dedupe_marker(self, path: Path, dedupe_key: str) -> bool:
        if not path.is_file():
            return False
        try:
            text = _strip_bom(path.read_text(encoding="utf-8", errors="replace"))
        except OSError:
            return False
        for match in _DEDUPE_MARKER_RE.finditer(text):
            if match.group(1).strip().lower() == dedupe_key.lower():
                return True
        return False

    def add_memory(
        self,
        category: str,
        title: str,
        content: str,
        dedupe_key: str | None = None,
        source: str | None = None,
    ) -> dict[str, Any]:
        """Atomically append a deduplicated Markdown memory entry (UTF-8 without BOM)."""
        norm_cat = _normalize_category(category)
        rel_target = _category_target_file(norm_cat)
        clean_title = " ".join(str(title or "").strip().split())
        clean_content = str(content or "").strip()
        if not clean_title and not clean_content:
            return {
                "ok": False,
                "written": False,
                "duplicate": False,
                "error": "Both title and content are empty",
            }
        if not clean_title:
            clean_title = clean_content[:24]
        if not clean_content:
            clean_content = clean_title

        key = _compute_dedupe_key(norm_cat, clean_title, clean_content, dedupe_key)

        with _WORKSPACE_LOCK:
            self.ensure_initialized()
            target_path = self._resolve_safe_path(rel_target)
            state = self._load_state()
            if key in state["dedupeKeys"] or self._file_has_dedupe_marker(target_path, key):
                # Ensure state records the key if it was detected only in the Markdown file
                if key not in state["dedupeKeys"]:
                    state["dedupeKeys"][key] = {
                        "category": norm_cat,
                        "relPath": rel_target,
                        "title": clean_title,
                        "detectedAt": datetime.now().isoformat(timespec="seconds"),
                    }
                    self._save_state(state)
                return {
                    "ok": True,
                    "written": False,
                    "duplicate": True,
                    "category": norm_cat,
                    "relPath": rel_target,
                    "dedupeKey": key,
                    "title": clean_title,
                }

            existing = ""
            if target_path.is_file():
                existing = _strip_bom(target_path.read_text(encoding="utf-8", errors="replace"))
            if not existing.strip():
                existing = STANDARD_TEMPLATES.get(rel_target, f"# {rel_target}\n")

            stamp = datetime.now().strftime("%Y-%m-%d %H:%M")
            badge = "[构筑] " if norm_cat == "build" else ""
            meta_suffix = f" _(via {source})_" if source else ""
            entry = (
                f"\n### {stamp} · {badge}{clean_title}{meta_suffix}\n"
                f"<!-- dedupe: {key} -->\n"
                f"{clean_content}\n"
            )
            new_text = existing.rstrip("\r\n") + "\n" + entry
            _atomic_write_text(target_path, new_text)

            state["dedupeKeys"][key] = {
                "category": norm_cat,
                "relPath": rel_target,
                "title": clean_title,
                "createdAt": datetime.now().isoformat(timespec="seconds"),
            }
            self._save_state(state)

        return {
            "ok": True,
            "written": True,
            "duplicate": False,
            "category": norm_cat,
            "relPath": rel_target,
            "dedupeKey": key,
            "title": clean_title,
        }

    # ---------------------------------------------- Run Summaries & Pruning --

    def record_run_summary(self, summary: dict[str, Any]) -> dict[str, Any]:
        """Persist a compact, human-readable Chinese/bilingual run report into `runs/`."""
        if not isinstance(summary, dict):
            raise TypeError("summary must be a dict")

        dt = _parse_timestamp(summary.get("timestamp") or summary.get("endedAt"))
        raw_run_id = str(summary.get("runId") or summary.get("run_id") or uuid.uuid4().hex[:8]).strip()
        safe_run_id = _SAFE_RUN_ID_RE.sub("_", raw_run_id).strip("_") or uuid.uuid4().hex[:8]
        outcome = str(summary.get("outcome") or summary.get("result") or "completed").strip()
        outcome_zh = OUTCOME_ZH_LABELS.get(outcome.lower(), outcome)
        biome = str(summary.get("biome") or summary.get("lastRoom") or summary.get("room") or "未知区域").strip()
        rooms_cleared = summary.get("roomsCleared")
        if rooms_cleared is None:
            rooms_cleared = summary.get("rooms_cleared")
        duration_sec = summary.get("durationSec")
        if duration_sec is None:
            duration_sec = summary.get("duration_sec")
        seat_name = str(summary.get("seatName") or summary.get("persona") or "").strip()
        partner_name = str(summary.get("partnerName") or summary.get("partner") or "").strip()
        weapon = str(summary.get("weapon") or "").strip()

        def _as_str_list(val: Any) -> list[str]:
            if isinstance(val, list):
                return [str(x).strip() for x in val if str(x).strip()]
            if isinstance(val, str) and val.strip():
                return [val.strip()]
            return []

        boons = _as_str_list(summary.get("boons") or summary.get("traits"))
        bosses = _as_str_list(summary.get("bossesDefeated") or summary.get("bosses"))
        highlights = _as_str_list(summary.get("highlights") or summary.get("notes"))
        lessons = _as_str_list(summary.get("lessons"))

        frontmatter = {
            "runId": safe_run_id,
            "timestamp": dt.isoformat(timespec="seconds"),
            "outcome": outcome,
            "biome": biome,
            "roomsCleared": int(rooms_cleared) if isinstance(rooms_cleared, (int, float)) else None,
            "durationSec": round(float(duration_sec), 1) if isinstance(duration_sec, (int, float)) else None,
            "seatName": seat_name or None,
            "partnerName": partner_name or None,
            "weapon": weapon or None,
            "boons": boons,
            "bossesDefeated": bosses,
        }
        # Strip None values for compact frontmatter
        frontmatter = {k: v for k, v in frontmatter.items() if v is not None}

        lines = [
            "---",
            json.dumps(frontmatter, ensure_ascii=False),
            "---",
            "",
            f"# 战报 {safe_run_id}（{outcome_zh} / {outcome}）",
            f"- 时间: {dt.strftime('%Y-%m-%d %H:%M:%S')}",
        ]
        team_parts: list[str] = []
        if seat_name and partner_name:
            team_parts.append(f"搭档: {seat_name} & {partner_name}")
        elif seat_name:
            team_parts.append(f"角色: {seat_name}")
        if weapon:
            team_parts.append(f"武器: {weapon}")
        if team_parts:
            lines.append("- " + " | ".join(team_parts))

        prog_parts = [f"区域: {biome}"]
        if isinstance(rooms_cleared, (int, float)):
            prog_parts.append(f"清房: {int(rooms_cleared)}")
        if isinstance(duration_sec, (int, float)):
            prog_parts.append(f"耗时: {float(duration_sec):.1f}s")
        lines.append("- " + " | ".join(prog_parts))

        if boons:
            lines.append(f"- 祝福/构筑: {', '.join(boons)}")
        if bosses:
            lines.append(f"- 击败 Boss: {', '.join(bosses)}")
        if highlights:
            lines.append("- 高光/摘要:")
            for h in highlights:
                lines.append(f"  - {h}")
        if lessons:
            lines.append("- 复盘教训:")
            for ls in lessons:
                lines.append(f"  - {ls}")

        md_text = "\n".join(lines) + "\n"
        stamp_prefix = dt.strftime("%Y%m%d_%H%M%S")

        with _WORKSPACE_LOCK:
            self.ensure_initialized()
            filename = f"{stamp_prefix}_{safe_run_id}.md"
            target = self.runs_dir / filename
            suffix_idx = 1
            while target.exists():
                filename = f"{stamp_prefix}_{safe_run_id}_{suffix_idx}.md"
                target = self.runs_dir / filename
                suffix_idx += 1

            _atomic_write_text(target, md_text)
            rel_posix = f"{RUNS_DIRNAME}/{filename}"

            index = _read_json_safe(
                self.runs_index_path,
                {"schemaVersion": 1, "runs": [], "archivedCount": 0},
            )
            if not isinstance(index, dict):
                index = {"schemaVersion": 1, "runs": [], "archivedCount": 0}
            runs_list = list(index.get("runs") or [])
            runs_list = [r for r in runs_list if isinstance(r, dict) and r.get("relPath") != rel_posix]
            entry_meta = dict(frontmatter)
            entry_meta["relPath"] = rel_posix
            runs_list.append(entry_meta)
            runs_list.sort(key=lambda r: str(r.get("relPath") or ""), reverse=True)
            index["runs"] = runs_list
            _atomic_write_json(self.runs_index_path, index)

        return {
            "ok": True,
            "runId": safe_run_id,
            "relPath": rel_posix,
            "path": str(target),
            "outcome": outcome,
        }

    def prune_old_runs(self, keep_last: int = 50, archive: bool = True) -> dict[str, Any]:
        """Keep only the newest `keep_last` run summaries in `runs/`; archive (or delete) older ones."""
        keep = max(0, int(keep_last))
        pruned_files: list[str] = []
        kept_files: list[str] = []

        with _WORKSPACE_LOCK:
            self.ensure_initialized()
            run_files: list[Path] = []
            if self.runs_dir.is_dir():
                for entry in self.runs_dir.iterdir():
                    if entry.is_file() and entry.suffix.lower() == ".md" and not entry.name.startswith("."):
                        if self._is_safe_existing_path(entry):
                            run_files.append(entry)

            # Sort newest first by filename (YYYYMMDD_HHMMSS_...) then mtime
            run_files.sort(key=lambda p: (p.name.lower(), p.stat().st_mtime), reverse=True)
            to_keep = run_files[:keep]
            to_prune = run_files[keep:]

            if archive and to_prune:
                self.archive_dir.mkdir(parents=True, exist_ok=True)

            for p in to_prune:
                rel = f"{RUNS_DIRNAME}/{p.name}"
                if archive:
                    dest = self.archive_dir / p.name
                    if dest.exists():
                        dest = self.archive_dir / f"{p.stem}_{uuid.uuid4().hex[:6]}{p.suffix}"
                    shutil.move(str(p), str(dest))
                else:
                    p.unlink(missing_ok=True)
                pruned_files.append(rel)

            kept_files = [f"{RUNS_DIRNAME}/{p.name}" for p in to_keep]
            kept_set = set(kept_files)

            index = _read_json_safe(
                self.runs_index_path,
                {"schemaVersion": 1, "runs": [], "archivedCount": 0},
            )
            if not isinstance(index, dict):
                index = {"schemaVersion": 1, "runs": [], "archivedCount": 0}
            existing_runs = [
                r for r in (index.get("runs") or [])
                if isinstance(r, dict) and str(r.get("relPath") or "") in kept_set
            ]
            # Ensure kept files without index metadata still appear cleanly
            indexed_paths = {str(r.get("relPath")) for r in existing_runs}
            for rel in kept_files:
                if rel not in indexed_paths:
                    existing_runs.append({"relPath": rel})
            existing_runs.sort(key=lambda r: str(r.get("relPath") or ""), reverse=True)
            index["runs"] = existing_runs
            if archive:
                index["archivedCount"] = int(index.get("archivedCount") or 0) + len(pruned_files)
            _atomic_write_json(self.runs_index_path, index)

        return {
            "ok": True,
            "kept": len(kept_files),
            "pruned": len(pruned_files),
            "archived": bool(archive),
            "keptFiles": kept_files,
            "prunedFiles": pruned_files,
        }

    # ---------------------------------------------- Direct Note Save/Delete --

    def _validate_mutable_note_rel(self, rel_path: str | Path) -> tuple[Path, str]:
        resolved = self._resolve_safe_path(rel_path)
        rel_posix = resolved.relative_to(self.root).as_posix()
        parts = rel_posix.split("/")
        if any(p.startswith(".") for p in parts):
            raise MemorySecurityError(f"Hidden or internal path cannot be modified directly: {rel_posix!r}")
        if rel_posix.lower().startswith(f"{RUNS_DIRNAME}/{ARCHIVE_DIRNAME}/") or rel_posix.lower() == f"{RUNS_DIRNAME}/{ARCHIVE_DIRNAME}":
            raise MemorySecurityError(f"Archive path cannot be modified directly: {rel_posix!r}")
        if rel_posix.lower() == f"{RUNS_DIRNAME}/{RUNS_INDEX_FILENAME}":
            raise MemorySecurityError("runs/index.json is managed automatically")
        if resolved.suffix.lower() not in ALLOWED_TEXT_EXTENSIONS:
            raise MemorySecurityError(f"Unsupported file extension: {resolved.suffix!r}")
        return resolved, rel_posix

    def save_note(self, rel_path: str | Path, content: str) -> dict[str, Any]:
        """Atomically create or update a text/Markdown/JSON note strictly inside `self.root`."""
        resolved, rel_posix = self._validate_mutable_note_rel(rel_path)
        clean = _strip_bom(str(content if content is not None else ""))
        raw = clean.encode("utf-8")
        if len(raw) > self.max_file_bytes:
            raise ValueError(f"Note exceeds max_file_bytes ({len(raw)} > {self.max_file_bytes})")
        if _is_binary_bytes(raw):
            raise ValueError("Binary NUL bytes are not allowed in text memory notes")
        with _WORKSPACE_LOCK:
            self.root.mkdir(parents=True, exist_ok=True)
            _atomic_write_bytes(resolved, raw)
            if rel_posix.lower().startswith(f"{RUNS_DIRNAME}/") and resolved.suffix.lower() == ".md":
                self._sync_runs_index()
        return {
            "ok": True,
            "relPath": rel_posix,
            "bytes": len(raw),
            "chars": len(clean),
        }

    def delete_note(self, rel_path: str | Path) -> dict[str, Any]:
        """Delete an existing note strictly inside `self.root`."""
        resolved, rel_posix = self._validate_mutable_note_rel(rel_path)
        with _WORKSPACE_LOCK:
            if not resolved.exists() or not resolved.is_file():
                raise FileNotFoundError(f"Memory note not found: {rel_posix}")
            resolved.unlink()
            if rel_posix.lower().startswith(f"{RUNS_DIRNAME}/") and resolved.suffix.lower() == ".md":
                self._sync_runs_index()
        return {
            "ok": True,
            "deleted": True,
            "relPath": rel_posix,
        }

    def _sync_runs_index(self) -> None:
        """Keep `runs/index.json` aligned with active `runs/*.md` files."""
        self.runs_dir.mkdir(parents=True, exist_ok=True)
        existing = _read_json_safe(
            self.runs_index_path,
            {"schemaVersion": 1, "runs": [], "archivedCount": 0},
        )
        if not isinstance(existing, dict):
            existing = {"schemaVersion": 1, "runs": [], "archivedCount": 0}
        by_rel: dict[str, dict[str, Any]] = {}
        for item in existing.get("runs") or []:
            if isinstance(item, dict) and item.get("relPath"):
                by_rel[str(item["relPath"])] = dict(item)

        active: list[dict[str, Any]] = []
        if self.runs_dir.is_dir():
            for entry in sorted(self.runs_dir.iterdir(), key=lambda p: p.name.lower(), reverse=True):
                if entry.is_file() and entry.suffix.lower() == ".md" and not entry.name.startswith("."):
                    if not self._is_safe_existing_path(entry):
                        continue
                    rel = f"{RUNS_DIRNAME}/{entry.name}"
                    if rel in by_rel:
                        active.append(by_rel[rel])
                    else:
                        meta: dict[str, Any] = {"relPath": rel}
                        try:
                            text = _strip_bom(entry.read_text(encoding="utf-8", errors="replace"))
                            if text.startswith("---"):
                                parts = text.split("---", 2)
                                if len(parts) >= 3:
                                    parsed = json.loads(parts[1].strip())
                                    if isinstance(parsed, dict):
                                        meta = dict(parsed)
                                        meta["relPath"] = rel
                        except Exception:
                            pass
                        active.append(meta)
        active.sort(key=lambda r: str(r.get("relPath") or ""), reverse=True)
        existing["runs"] = active
        _atomic_write_json(self.runs_index_path, existing)

    # ----------------------------------------------- Zip Pack Export/Import --

    def _collect_exportable_files(self, *, include_archive: bool = False) -> list[tuple[str, Path, bytes]]:
        """Collect all safe Markdown/text/JSON files in workspace (excluding .git & temp state)."""
        items: list[tuple[str, Path, bytes]] = []
        if not self.root.is_dir():
            return items

        stack: list[Path] = [self.root]
        visited_dirs: set[Path] = set()
        try:
            visited_dirs.add(self.root.resolve(strict=False))
        except OSError:
            pass

        while stack:
            current_dir = stack.pop()
            try:
                entries = sorted(current_dir.iterdir(), key=lambda p: p.name.lower())
            except OSError:
                continue

            for entry in entries:
                name = entry.name
                if name.startswith(".") or name.endswith(".tmp"):
                    continue
                try:
                    rel_posix = entry.relative_to(self.root).as_posix()
                except ValueError:
                    continue
                if not include_archive and rel_posix.lower() == f"{RUNS_DIRNAME}/{ARCHIVE_DIRNAME}":
                    continue
                if rel_posix.lower() == PACK_MANIFEST_FILENAME.lower():
                    continue
                try:
                    is_link = entry.is_symlink() or (hasattr(entry, "is_junction") and entry.is_junction())
                except OSError:
                    continue
                if is_link:
                    continue
                try:
                    if entry.is_dir():
                        resolved_dir = entry.resolve(strict=False)
                        if not self._is_within_root(resolved_dir):
                            continue
                        if resolved_dir not in visited_dirs:
                            visited_dirs.add(resolved_dir)
                            stack.append(entry)
                        continue
                    if not entry.is_file():
                        continue
                except OSError:
                    continue

                if not self._is_safe_existing_path(entry):
                    continue
                if entry.suffix.lower() not in ALLOWED_TEXT_EXTENSIONS:
                    continue
                try:
                    st = entry.stat()
                    if st.st_size > self.max_file_bytes:
                        continue
                    raw = entry.read_bytes()
                except OSError:
                    continue
                if _is_binary_bytes(raw):
                    continue
                items.append((rel_posix, entry, raw))

        items.sort(key=lambda t: t[0].lower())
        return items

    def export_zip(
        self,
        zip_path: str | Path,
        *,
        include_archive: bool = False,
    ) -> dict[str, Any]:
        """Safely export all Markdown/text/JSON notes & `runs/` into a verified zip pack."""
        out_path = Path(zip_path).resolve(strict=False)
        out_path.parent.mkdir(parents=True, exist_ok=True)

        with _WORKSPACE_LOCK:
            export_items = self._collect_exportable_files(include_archive=include_archive)
            manifest_files: list[dict[str, Any]] = []
            total_bytes = 0
            for rel_posix, _, raw in export_items:
                sha = hashlib.sha256(raw).hexdigest()
                manifest_files.append(
                    {
                        "relPath": rel_posix,
                        "bytes": len(raw),
                        "sha256": sha,
                    }
                )
                total_bytes += len(raw)

            manifest = {
                "schemaVersion": 1,
                "format": "h2t-memory-pack",
                "exportedAt": datetime.now().isoformat(timespec="seconds"),
                "workspaceName": self.root.name or str(self.root),
                "fileCount": len(manifest_files),
                "totalBytes": total_bytes,
                "files": manifest_files,
            }
            manifest_bytes = (json.dumps(manifest, ensure_ascii=False, indent=2) + "\n").encode("utf-8")

            buf = io.BytesIO()
            with zipfile.ZipFile(buf, mode="w", compression=zipfile.ZIP_DEFLATED) as zf:
                zf.writestr(PACK_MANIFEST_FILENAME, manifest_bytes)
                for rel_posix, _, raw in export_items:
                    zf.writestr(rel_posix, raw)
            _atomic_write_bytes(out_path, buf.getvalue())

        return {
            "ok": True,
            "zipPath": str(out_path),
            "fileCount": len(manifest_files),
            "totalBytes": total_bytes,
            "manifest": manifest,
        }

    def _validate_zip_entry_path(self, raw_name: str) -> str:
        """Validate a zip archive member path against Zip-Slip, hidden files, and bad extensions."""
        if not raw_name or "\x00" in raw_name:
            raise MemorySecurityError(f"Unsafe empty or NUL zip entry: {raw_name!r}")
        if raw_name.startswith(("/", "\\")) or ":" in raw_name:
            raise MemorySecurityError(f"Absolute or drive-letter zip entry rejected: {raw_name!r}")
        parts = [p for p in re.split(r"[\\/]+", raw_name) if p != ""]
        if not parts:
            raise MemorySecurityError(f"Invalid zip entry path: {raw_name!r}")
        for part in parts:
            if part in (".", ".."):
                raise MemorySecurityError(f"Zip-Slip path traversal rejected: {raw_name!r}")
            if part.startswith("."):
                raise MemorySecurityError(f"Hidden or internal zip entry rejected: {raw_name!r}")
        rel_posix = "/".join(parts)
        resolved = self._resolve_safe_path(rel_posix)
        if resolved.suffix.lower() not in ALLOWED_TEXT_EXTENSIONS:
            raise MemorySecurityError(f"Disallowed file extension in zip pack: {rel_posix!r}")
        return rel_posix

    def import_zip(
        self,
        zip_path: str | Path,
        mode: str = "merge",
        backup_dir: str | Path | None = None,
    ) -> dict[str, Any]:
        """Safely import a memory pack zip with Zip-Slip/symlink/extension defense.

        - `mode="merge"`: merges same-named Markdown/text/JSON notes without overwriting existing user content.
        - `mode="replace"`: exports a pre-replace backup zip first, then replaces workspace notes cleanly.
        """
        norm_mode = str(mode or "merge").strip().lower()
        if norm_mode not in ("merge", "replace"):
            raise ValueError(f"Invalid import mode {mode!r}; expected 'merge' or 'replace'")

        src_zip = Path(zip_path)
        if not src_zip.is_file():
            raise FileNotFoundError(f"Memory pack zip not found: {zip_path}")

        validated_entries: dict[str, bytes] = {}
        manifest_raw: bytes | None = None
        total_uncompressed = 0

        with zipfile.ZipFile(src_zip, mode="r") as zf:
            for info in zf.infolist():
                # Reject symlinks stored in zip external attributes (POSIX S_IFLNK = 0o120000)
                unix_mode = (info.external_attr >> 16) & 0o170000
                if stat.S_ISLNK(unix_mode):
                    raise MemorySecurityError(f"Symlink entry in zip rejected: {info.filename!r}")
                if info.is_dir():
                    # Still check directory names for traversal/hidden attacks
                    stripped = info.filename.rstrip("/\\")
                    if stripped:
                        parts = [p for p in re.split(r"[\\/]+", stripped) if p != ""]
                        for part in parts:
                            if part in (".", "..") or part.startswith(".") or ":" in part:
                                raise MemorySecurityError(f"Unsafe directory entry in zip rejected: {info.filename!r}")
                    continue

                rel_posix = self._validate_zip_entry_path(info.filename)
                if info.file_size > self.max_file_bytes:
                    raise ValueError(f"Zip entry exceeds max_file_bytes: {rel_posix} ({info.file_size} B)")

                data = zf.read(info)
                if len(data) > self.max_file_bytes:
                    raise ValueError(f"Decompressed zip entry exceeds max_file_bytes: {rel_posix}")
                total_uncompressed += len(data)
                if total_uncompressed > MAX_IMPORT_TOTAL_BYTES:
                    raise ValueError("Total uncompressed zip pack size exceeds safety limit")
                if _is_binary_bytes(data):
                    raise MemorySecurityError(f"Binary content rejected in zip entry: {rel_posix!r}")

                if rel_posix.lower() == PACK_MANIFEST_FILENAME.lower():
                    manifest_raw = data
                else:
                    validated_entries[rel_posix] = data

        # Verify manifest checksums if present
        manifest_verified = False
        if manifest_raw is not None:
            try:
                manifest = json.loads(_strip_bom(manifest_raw.decode("utf-8")))
            except (UnicodeDecodeError, json.JSONDecodeError) as exc:
                raise ValueError(f"Invalid {PACK_MANIFEST_FILENAME}: {exc}") from exc
            if not isinstance(manifest, dict) or not isinstance(manifest.get("files"), list):
                raise ValueError(f"Malformed {PACK_MANIFEST_FILENAME}")
            for entry in manifest["files"]:
                if not isinstance(entry, dict) or "relPath" not in entry:
                    raise ValueError(f"Malformed manifest file entry: {entry!r}")
                m_rel = self._validate_zip_entry_path(str(entry["relPath"]))
                if m_rel not in validated_entries:
                    raise ValueError(f"Manifest entry missing from zip: {m_rel}")
                actual_bytes = validated_entries[m_rel]
                expected_sha = str(entry.get("sha256") or "").strip().lower()
                if expected_sha:
                    actual_sha = hashlib.sha256(actual_bytes).hexdigest().lower()
                    if actual_sha != expected_sha:
                        raise ValueError(f"Checksum mismatch for {m_rel}: expected {expected_sha}, got {actual_sha}")
            manifest_verified = True

        backup_path_str: str | None = None
        written_files: list[str] = []
        merged_files: list[str] = []
        unchanged_files: list[str] = []

        with _WORKSPACE_LOCK:
            self.ensure_initialized()

            if norm_mode == "replace":
                b_dir = Path(backup_dir) if backup_dir is not None else (self.root / BACKUPS_DIRNAME)
                b_dir.mkdir(parents=True, exist_ok=True)
                stamp = datetime.now().strftime("%Y%m%d_%H%M%S_%f")[:21]
                backup_zip = b_dir / f"pre_replace_{stamp}.zip"
                self.export_zip(backup_zip, include_archive=False)
                backup_path_str = str(backup_zip)

                # Clear existing non-hidden workspace files (preserve .git and .backups)
                for rel_posix, existing_path, _ in self._collect_exportable_files(include_archive=False):
                    try:
                        existing_path.unlink(missing_ok=True)
                    except OSError:
                        pass

                for rel_posix, data in sorted(validated_entries.items(), key=lambda kv: kv[0].lower()):
                    target = self._resolve_safe_path(rel_posix)
                    clean_text = _strip_bom(data.decode("utf-8", errors="replace"))
                    _atomic_write_text(target, clean_text)
                    written_files.append(rel_posix)

                self.ensure_initialized()
                self._sync_runs_index()
                if self.state_path.exists():
                    self.state_path.unlink(missing_ok=True)
            else:
                # Merge mode: never overwrite existing user content
                for rel_posix, data in sorted(validated_entries.items(), key=lambda kv: kv[0].lower()):
                    if rel_posix.lower() == f"{RUNS_DIRNAME}/{RUNS_INDEX_FILENAME}":
                        # Rebuilt cleanly from actual runs/*.md below
                        continue
                    target = self._resolve_safe_path(rel_posix)
                    incoming_text = _strip_bom(data.decode("utf-8", errors="replace"))
                    is_std = "/" not in rel_posix and rel_posix.lower() in STANDARD_FILE_TIERS

                    if not target.exists():
                        _atomic_write_text(target, incoming_text)
                        written_files.append(rel_posix)
                        continue

                    existing_text = _strip_bom(target.read_text(encoding="utf-8", errors="replace"))
                    existing_cleaned = _clean_markdown_for_prompt(existing_text, is_standard_template=is_std)
                    if not existing_cleaned:
                        # Existing file was an empty starter template -> adopt incoming content cleanly
                        if _clean_markdown_for_prompt(incoming_text, is_standard_template=is_std):
                            _atomic_write_text(target, incoming_text)
                            written_files.append(rel_posix)
                        else:
                            unchanged_files.append(rel_posix)
                        continue

                    if target.suffix.lower() == ".json":
                        merged_json, changed = _merge_json_text(existing_text, incoming_text)
                        if not changed:
                            unchanged_files.append(rel_posix)
                        elif merged_json is not None:
                            _atomic_write_text(target, merged_json)
                            merged_files.append(rel_posix)
                        else:
                            # Incompatible JSON shapes -> write conflict-free sidecar
                            stamp = datetime.now().strftime("%Y%m%d_%H%M%S")
                            sidecar = target.with_name(f"{target.stem}.imported_{stamp}{target.suffix}")
                            _atomic_write_text(sidecar, incoming_text)
                            merged_files.append(sidecar.relative_to(self.root).as_posix())
                    else:
                        merged_md, changed = _merge_markdown_text(
                            existing_text,
                            incoming_text,
                            label="imported-merge",
                            is_standard_template=is_std,
                        )
                        if not changed:
                            unchanged_files.append(rel_posix)
                        else:
                            _atomic_write_text(target, merged_md)
                            merged_files.append(rel_posix)

                self._sync_runs_index()

        return {
            "ok": True,
            "mode": norm_mode,
            "zipPath": str(src_zip.resolve(strict=False)),
            "manifestVerified": manifest_verified,
            "backupPath": backup_path_str,
            "writtenFiles": written_files,
            "mergedFiles": merged_files,
            "unchangedFiles": unchanged_files,
            "totalImported": len(written_files) + len(merged_files),
        }

    # ----------------------------------------------- Git Self-Hosted Sync --

    def _run_git(
        self,
        args: list[str],
        *,
        check: bool = False,
        timeout: float = 30.0,
    ) -> subprocess.CompletedProcess[str]:
        cmd = ["git", "-c", "core.quotepath=false", *args]
        return subprocess.run(
            cmd,
            cwd=str(self.root),
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            timeout=timeout,
            check=check,
        )

    def _git_identity_args(self) -> list[str]:
        """Provide a safe fallback commit identity only if local/global git user config is unset."""
        name_p = self._run_git(["config", "--get", "user.name"])
        email_p = self._run_git(["config", "--get", "user.email"])
        extra: list[str] = []
        if name_p.returncode != 0 or not name_p.stdout.strip():
            extra.extend(["-c", "user.name=H2T AgentPlayer"])
        if email_p.returncode != 0 or not email_p.stdout.strip():
            extra.extend(["-c", "user.email=agentplayer@local"])
        return extra

    def _is_own_git_repo(self) -> bool:
        git_entry = self.root / ".git"
        if not git_entry.exists():
            return False
        proc = self._run_git(["rev-parse", "--show-toplevel"])
        if proc.returncode != 0:
            return False
        try:
            top = Path(proc.stdout.strip()).resolve(strict=False)
            return top == self.root.resolve(strict=False)
        except OSError:
            return False

    def _ensure_gitignore(self) -> Path:
        gi_path = self.root / ".gitignore"
        required_lines = [
            ".memory_state.json",
            ".backups/",
            "*.tmp",
            ".*.tmp",
        ]
        if not gi_path.exists():
            _atomic_write_text(gi_path, DEFAULT_GITIGNORE)
            return gi_path
        existing = _strip_bom(gi_path.read_text(encoding="utf-8", errors="replace"))
        existing_set = {ln.strip() for ln in existing.splitlines()}
        missing = [ln for ln in required_lines if ln not in existing_set]
        if missing:
            updated = existing.rstrip("\r\n") + "\n" + "\n".join(missing) + "\n"
            _atomic_write_text(gi_path, updated)
        return gi_path

    def git_init(
        self,
        remote_url: str | None = None,
        branch: str = "main",
        remote_name: str = "origin",
    ) -> dict[str, Any]:
        """Initialize the workspace as a standalone Git repo with clean `.gitignore` and optional remote."""
        clean_branch = _validate_git_ref(branch or "main", field="branch")
        clean_remote_name = _validate_git_ref(remote_name or "origin", field="remote_name")
        clean_remote_url = _validate_git_remote_url(remote_url) if remote_url else None

        with _WORKSPACE_LOCK:
            self.ensure_initialized()
            gi_path = self._ensure_gitignore()
            created_repo = False
            if not self._is_own_git_repo():
                init_p = self._run_git(["init", "-b", clean_branch])
                if init_p.returncode != 0:
                    # Fallback for older git versions without `init -b`
                    fallback = self._run_git(["init"])
                    if fallback.returncode != 0:
                        return {
                            "ok": False,
                            "initialized": False,
                            "error": (fallback.stderr or fallback.stdout).strip() or "git init failed",
                        }
                    self._run_git(["symbolic-ref", "HEAD", f"refs/heads/{clean_branch}"])
                created_repo = True

            if clean_remote_url is not None:
                check_remote = self._run_git(["remote", "get-url", clean_remote_name])
                if check_remote.returncode == 0:
                    rem_p = self._run_git(["remote", "set-url", clean_remote_name, clean_remote_url])
                else:
                    rem_p = self._run_git(["remote", "add", clean_remote_name, clean_remote_url])
                if rem_p.returncode != 0:
                    return {
                        "ok": False,
                        "initialized": True,
                        "error": (rem_p.stderr or rem_p.stdout).strip() or "Failed to configure git remote",
                    }

            st = self.git_status(remote_name=clean_remote_name)

        return {
            "ok": True,
            "initialized": True,
            "createdRepo": created_repo,
            "branch": st.get("branch") or clean_branch,
            "remoteName": clean_remote_name,
            "remoteUrl": st.get("remoteUrl"),
            "hasRemote": bool(st.get("hasRemote")),
            "gitignorePath": str(gi_path),
        }

    def git_status(self, remote_name: str = "origin") -> dict[str, Any]:
        """Inspect Git initialization, branch, remote URL, and uncommitted change counts."""
        clean_remote_name = _validate_git_ref(remote_name or "origin", field="remote_name")
        if not self.root.is_dir() or not self._is_own_git_repo():
            return {
                "ok": True,
                "initialized": False,
                "branch": None,
                "remoteName": clean_remote_name,
                "remoteUrl": None,
                "hasRemote": False,
                "dirtyCount": 0,
                "untrackedCount": 0,
                "stagedCount": 0,
                "unstagedCount": 0,
                "hasCommits": False,
                "changedFiles": [],
            }

        br_p = self._run_git(["symbolic-ref", "--short", "HEAD"])
        if br_p.returncode == 0 and br_p.stdout.strip():
            branch_name = br_p.stdout.strip()
        else:
            rev_p = self._run_git(["rev-parse", "--abbrev-ref", "HEAD"])
            branch_name = rev_p.stdout.strip() if rev_p.returncode == 0 else None

        rem_p = self._run_git(["remote", "get-url", clean_remote_name])
        remote_url = rem_p.stdout.strip() if rem_p.returncode == 0 and rem_p.stdout.strip() else None

        has_commits = self._run_git(["rev-parse", "--verify", "HEAD"]).returncode == 0

        porcelain = self._run_git(["status", "--porcelain=v1"])
        changed_files: list[str] = []
        untracked = 0
        staged = 0
        unstaged = 0
        if porcelain.returncode == 0:
            for line in porcelain.stdout.splitlines():
                if len(line) < 4:
                    continue
                xy = line[:2]
                fpath = line[3:].strip().strip('"')
                changed_files.append(fpath)
                if xy == "??":
                    untracked += 1
                else:
                    if xy[0] not in (" ", "?"):
                        staged += 1
                    if xy[1] not in (" ", "?"):
                        unstaged += 1

        return {
            "ok": True,
            "initialized": True,
            "branch": branch_name,
            "remoteName": clean_remote_name,
            "remoteUrl": remote_url,
            "hasRemote": bool(remote_url),
            "dirtyCount": len(changed_files),
            "untrackedCount": untracked,
            "stagedCount": staged,
            "unstagedCount": unstaged,
            "hasCommits": has_commits,
            "changedFiles": changed_files,
        }

    def _resolve_merge_conflicts_preserve_both(self) -> list[str]:
        """Losslessly resolve unmerged files by preserving both local and remote memories."""
        diff_p = self._run_git(["diff", "--name-only", "--diff-filter=U"])
        if diff_p.returncode != 0:
            return []
        conflicted = [ln.strip().strip('"') for ln in diff_p.stdout.splitlines() if ln.strip()]
        resolved_files: list[str] = []

        for rel in conflicted:
            ours_p = self._run_git(["show", f":2:{rel}"])
            theirs_p = self._run_git(["show", f":3:{rel}"])
            has_ours = ours_p.returncode == 0
            has_theirs = theirs_p.returncode == 0

            target = self._resolve_safe_path(rel)
            if has_ours and has_theirs:
                ours_text = _strip_bom(ours_p.stdout)
                theirs_text = _strip_bom(theirs_p.stdout)
                if target.suffix.lower() == ".json":
                    if rel.lower() == f"{RUNS_DIRNAME}/{RUNS_INDEX_FILENAME}":
                        merged_json = _merge_runs_index_json(ours_text, theirs_text)
                        _atomic_write_text(target, merged_json)
                    else:
                        merged_json, _ = _merge_json_text(ours_text, theirs_text)
                        if merged_json is not None:
                            _atomic_write_text(target, merged_json)
                        else:
                            _atomic_write_text(target, ours_text)
                            stamp = datetime.now().strftime("%Y%m%d_%H%M%S")
                            sidecar = target.with_name(f"{target.stem}.remote_conflict_{stamp}{target.suffix}")
                            _atomic_write_text(sidecar, theirs_text)
                            self._run_git(["add", "--", sidecar.relative_to(self.root).as_posix()])
                else:
                    is_std = "/" not in rel and rel.lower() in STANDARD_FILE_TIERS
                    merged_md, _ = _merge_markdown_text(
                        ours_text,
                        theirs_text,
                        label="git-sync-preserved",
                        is_standard_template=is_std,
                    )
                    _atomic_write_text(target, merged_md)
            elif has_ours:
                _atomic_write_text(target, _strip_bom(ours_p.stdout))
            elif has_theirs:
                _atomic_write_text(target, _strip_bom(theirs_p.stdout))

            self._run_git(["add", "--", rel])
            resolved_files.append(rel)

        return resolved_files

    def git_sync(
        self,
        auto_commit: bool = True,
        push: bool = False,
        pull: bool = True,
        commit_message: str | None = None,
        remote_name: str = "origin",
        branch: str | None = None,
        on_event: Callable[[dict[str, Any]], Any] | None = None,
    ) -> dict[str, Any]:
        """Commit local memory edits and optionally pull/push with lossless conflict preservation."""
        clean_remote = _validate_git_ref(remote_name or "origin", field="remote_name")

        def _fail(status: str, err: str, br: str | None, extra: dict[str, Any] | None = None) -> dict[str, Any]:
            payload: dict[str, Any] = {
                "ok": False,
                "status": status,
                "branch": br,
                "remoteName": clean_remote,
                "localSaved": True,
                "error": err,
            }
            if extra:
                payload.update(extra)
            _emit_memory_event(
                on_event,
                {
                    "kind": "memory_sync_failed",
                    "action": "git_sync",
                    "branch": br or "",
                    "error": err,
                    "localSaved": True,
                },
            )
            return payload

        target_branch: str | None = branch
        try:
            with _WORKSPACE_LOCK:
                st = self.git_status(remote_name=clean_remote)
                if not st["initialized"]:
                    return _fail(
                        "not_initialized",
                        "Git repository not initialized in workspace; call git_init() first",
                        branch,
                    )

                self._ensure_gitignore()
                target_branch = _validate_git_ref(branch or st["branch"] or "main", field="branch")
                remote_url = st["remoteUrl"]
                committed = False
                commit_hash: str | None = None
                pulled = False
                pushed = False
                remote_branch_empty = False
                conflict_preserved = False
                conflicted_files: list[str] = []

                # Step 1: auto-commit local changes
                if auto_commit:
                    add_p = self._run_git(["add", "-A"])
                    if add_p.returncode != 0:
                        return _fail(
                            "stage_failed",
                            (add_p.stderr or add_p.stdout).strip() or "git add failed",
                            target_branch,
                        )
                    has_staged = self._run_git(["diff", "--cached", "--quiet"]).returncode != 0
                    if has_staged:
                        msg = (commit_message or "").strip() or (
                            f"memory: sync {datetime.now().strftime('%Y-%m-%d %H:%M:%S')}"
                        )
                        c_p = self._run_git([*self._git_identity_args(), "commit", "-m", msg])
                        if c_p.returncode != 0:
                            return _fail(
                                "commit_failed",
                                (c_p.stderr or c_p.stdout).strip() or "git commit failed",
                                target_branch,
                            )
                        committed = True
                        rev_p = self._run_git(["rev-parse", "--short", "HEAD"])
                        commit_hash = rev_p.stdout.strip() if rev_p.returncode == 0 else None

                st = self.git_status(remote_name=clean_remote)

                # Step 2: pull from remote with lossless conflict protection
                if pull and remote_url:
                    ls_p = self._run_git(["ls-remote", "--heads", clean_remote, target_branch])
                    if ls_p.returncode != 0:
                        return _fail(
                            "remote_unreachable",
                            (ls_p.stderr or ls_p.stdout).strip() or "git ls-remote failed",
                            target_branch,
                            {"remoteUrl": remote_url, "committed": committed, "commitHash": commit_hash},
                        )
                    if not ls_p.stdout.strip():
                        remote_branch_empty = True
                    else:
                        fetch_p = self._run_git(["fetch", clean_remote, target_branch])
                        if fetch_p.returncode != 0:
                            return _fail(
                                "fetch_failed",
                                (fetch_p.stderr or fetch_p.stdout).strip() or "git fetch failed",
                                target_branch,
                                {"remoteUrl": remote_url, "committed": committed, "commitHash": commit_hash},
                            )

                        if not st["hasCommits"]:
                            # Preserve any non-empty local notes before checking out FETCH_HEAD over starter templates
                            pre_pull_notes: dict[str, bytes] = {}
                            for rel_posix, _, raw in self._collect_exportable_files(include_archive=True):
                                if rel_posix.lower() == f"{RUNS_DIRNAME}/{RUNS_INDEX_FILENAME}":
                                    continue
                                is_std = "/" not in rel_posix and rel_posix.lower() in STANDARD_FILE_TIERS
                                txt = _strip_bom(raw.decode("utf-8", errors="replace"))
                                if _clean_markdown_for_prompt(txt, is_standard_template=is_std):
                                    pre_pull_notes[rel_posix] = raw

                            co_p = self._run_git(["checkout", "-f", "-B", target_branch, "FETCH_HEAD"])
                            if co_p.returncode != 0:
                                return _fail(
                                    "checkout_failed",
                                    (co_p.stderr or co_p.stdout).strip() or "git checkout FETCH_HEAD failed",
                                    target_branch,
                                )
                            self._ensure_gitignore()

                            for rel_posix, local_raw in sorted(pre_pull_notes.items(), key=lambda kv: kv[0].lower()):
                                target_path = self._resolve_safe_path(rel_posix)
                                if not target_path.exists():
                                    _atomic_write_bytes(target_path, local_raw)
                                else:
                                    rem_text = _strip_bom(target_path.read_text(encoding="utf-8", errors="replace"))
                                    loc_text = _strip_bom(local_raw.decode("utf-8", errors="replace"))
                                    if target_path.suffix.lower() == ".json":
                                        merged_j, changed = _merge_json_text(rem_text, loc_text)
                                        if changed and merged_j is not None:
                                            _atomic_write_text(target_path, merged_j)
                                    else:
                                        is_std = "/" not in rel_posix and rel_posix.lower() in STANDARD_FILE_TIERS
                                        merged_md, changed = _merge_markdown_text(
                                            rem_text,
                                            loc_text,
                                            label="local-preserved-on-first-pull",
                                            is_standard_template=is_std,
                                        )
                                        if changed:
                                            _atomic_write_text(target_path, merged_md)
                            pulled = True
                        else:
                            merge_p = self._run_git(
                                [
                                    *self._git_identity_args(),
                                    "merge",
                                    "--no-edit",
                                    "--allow-unrelated-histories",
                                    "FETCH_HEAD",
                                ]
                            )
                            if merge_p.returncode == 0:
                                pulled = True
                            else:
                                # Check for merge conflicts and preserve both sides losslessly
                                conflicted_files = self._resolve_merge_conflicts_preserve_both()
                                if conflicted_files:
                                    res_commit = self._run_git(
                                        [
                                            *self._git_identity_args(),
                                            "commit",
                                            "-m",
                                            "memory: preserve both sides on sync conflict",
                                        ]
                                    )
                                    if res_commit.returncode != 0:
                                        self._run_git(["merge", "--abort"])
                                        return _fail(
                                            "conflict_commit_failed",
                                            (res_commit.stderr or res_commit.stdout).strip() or "conflict commit failed",
                                            target_branch,
                                            {"conflictedFiles": conflicted_files},
                                        )
                                    pulled = True
                                    conflict_preserved = True
                                    rev_p = self._run_git(["rev-parse", "--short", "HEAD"])
                                    commit_hash = rev_p.stdout.strip() if rev_p.returncode == 0 else commit_hash
                                else:
                                    self._run_git(["merge", "--abort"])
                                    return _fail(
                                        "merge_failed",
                                        (merge_p.stderr or merge_p.stdout).strip() or "git merge failed",
                                        target_branch,
                                    )

                st = self.git_status(remote_name=clean_remote)

                # Step 3: push to user's self-hosted remote (explicit opt-in)
                if push and remote_url and st["hasCommits"]:
                    push_p = self._run_git(["push", "-u", clean_remote, f"HEAD:refs/heads/{target_branch}"])
                    if push_p.returncode != 0:
                        return _fail(
                            "push_failed",
                            (push_p.stderr or push_p.stdout).strip() or "git push failed",
                            target_branch,
                            {
                                "remoteUrl": remote_url,
                                "committed": committed,
                                "commitHash": commit_hash,
                                "pulled": pulled,
                                "conflictPreserved": conflict_preserved,
                                "conflictedFiles": conflicted_files,
                            },
                        )
                    pushed = True

                if conflict_preserved:
                    final_status = "merged_with_conflict_preservation"
                elif not remote_url:
                    final_status = "local_only"
                elif committed or pulled or pushed:
                    final_status = "synced"
                else:
                    final_status = "up_to_date"

                _emit_memory_event(
                    on_event,
                    {
                        "kind": "memory_sync_ok",
                        "action": "git_sync",
                        "branch": target_branch,
                        "prUrl": None,
                        "status": final_status,
                        "pushed": pushed,
                        "localSaved": True,
                    },
                )
                return {
                    "ok": True,
                    "status": final_status,
                    "branch": target_branch,
                    "remoteName": clean_remote,
                    "remoteUrl": remote_url,
                    "localSaved": True,
                    "committed": committed,
                    "commitHash": commit_hash,
                    "pulled": pulled,
                    "pushed": pushed,
                    "remoteBranchEmpty": remote_branch_empty,
                    "conflictPreserved": conflict_preserved,
                    "conflictedFiles": conflicted_files,
                }
        except (subprocess.TimeoutExpired, OSError) as exc:
            return _fail("sync_exception", str(exc), target_branch)

    def _run_gh(
        self,
        gh_exe: str,
        args: list[str],
        *,
        timeout: float = 30.0,
    ) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            [gh_exe, *args],
            cwd=str(self.root),
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            timeout=timeout,
            check=False,
        )

    def git_push_pr(
        self,
        branch: str | None = None,
        base_branch: str = "main",
        title: str | None = None,
        body: str | None = None,
        create_pr: bool = True,
        remote_name: str = "origin",
        return_to_base: bool = False,
        github_remote: bool | None = None,
        gh_bin: str | None = None,
        on_event: Callable[[dict[str, Any]], Any] | None = None,
    ) -> dict[str, Any]:
        """Commit memory edits onto a dedicated PR branch (never touching `base_branch`), push, and optionally open/update a GitHub PR.

        If `gh` CLI is unavailable or the remote is non-GitHub self-hosted Git,
        pushes the PR branch cleanly and returns branch + compare hint without error.
        Emits `memory_sync_failed` / `memory_sync_ok` via optional `on_event` callback.
        """
        clean_base = _validate_git_ref(base_branch or "main", field="base_branch")
        clean_remote = _validate_git_ref(remote_name or "origin", field="remote_name")
        if branch is not None and str(branch).strip():
            pr_branch = _validate_git_ref(branch, field="branch")
        else:
            pr_branch = f"memory/save-{datetime.now().strftime('%Y%m%d-%H%M%S')}"

        if pr_branch == clean_base:
            raise ValueError(
                f"PR branch {pr_branch!r} must not equal base_branch {clean_base!r} "
                "(direct push to base branch is forbidden in git_push_pr)"
            )

        def _fail(status: str, err: str, extra: dict[str, Any] | None = None) -> dict[str, Any]:
            payload: dict[str, Any] = {
                "ok": False,
                "status": status,
                "prBranch": pr_branch,
                "baseBranch": clean_base,
                "baseUntouched": True,
                "remoteName": clean_remote,
                "localSaved": True,
                "pushed": False,
                "prCreated": False,
                "prUpdated": False,
                "prUrl": None,
                "error": err,
            }
            if extra:
                payload.update(extra)
            _emit_memory_event(
                on_event,
                {
                    "kind": "memory_sync_failed",
                    "action": "git_push_pr",
                    "branch": pr_branch,
                    "error": err,
                    "localSaved": True,
                },
            )
            return payload

        try:
            with _WORKSPACE_LOCK:
                st = self.git_status(remote_name=clean_remote)
                if not st["initialized"]:
                    return _fail(
                        "not_initialized",
                        "Git repository not initialized in workspace; call git_init() first",
                    )

                self._ensure_gitignore()
                remote_url = st["remoteUrl"]
                original_branch = st["branch"]
                base_ref_before_p = self._run_git(["rev-parse", "--verify", f"refs/heads/{clean_base}"])
                base_sha_before = base_ref_before_p.stdout.strip() if base_ref_before_p.returncode == 0 else None

                # Refresh remote refs (`fetch --prune`) to detect squash-merge + deleted PR branch cleanly
                rebased_on_latest_base = False
                remote_base_sha: str | None = None
                remote_pr_exists = False
                if remote_url:
                    fetch_p = self._run_git(["fetch", "--prune", clean_remote])
                    if fetch_p.returncode == 0:
                        rb_p = self._run_git(["rev-parse", "--verify", f"refs/remotes/{clean_remote}/{clean_base}"])
                        if rb_p.returncode == 0 and rb_p.stdout.strip():
                            remote_base_sha = rb_p.stdout.strip()
                        remote_pr_exists = (
                            self._run_git(
                                ["show-ref", "--verify", "--quiet", f"refs/remotes/{clean_remote}/{pr_branch}"]
                            ).returncode
                            == 0
                        )

                # Switch to or create the dedicated PR branch without moving `base_branch` (except safe FF to remote)
                created_branch = False
                branch_exists = self._run_git(["show-ref", "--verify", "--quiet", f"refs/heads/{pr_branch}"]).returncode == 0

                need_reanchor = False
                if remote_base_sha is not None and not remote_pr_exists:
                    head_ok = self._run_git(["rev-parse", "--verify", "HEAD"]).returncode == 0
                    if not head_ok:
                        need_reanchor = True
                    elif self._run_git(["merge-base", "--is-ancestor", remote_base_sha, "HEAD"]).returncode != 0:
                        need_reanchor = True
                    elif branch_exists:
                        # Local PR branch exists while remote PR branch was deleted -> reset cleanly onto latest base
                        need_reanchor = True

                if need_reanchor and remote_base_sha is not None:
                    # Snapshot old HEAD blobs and current working tree files for lossless 3-way preservation
                    old_head_blobs: dict[str, bytes] = {}
                    ls_tree_p = self._run_git(["ls-tree", "-r", "--name-only", "HEAD"])
                    if ls_tree_p.returncode == 0:
                        for rel_tracked in (ln.strip() for ln in ls_tree_p.stdout.splitlines() if ln.strip()):
                            if rel_tracked.startswith("."):
                                continue
                            blob_p = subprocess.run(
                                ["git", "-c", "core.quotepath=false", "show", f"HEAD:{rel_tracked}"],
                                cwd=str(self.root),
                                capture_output=True,
                                timeout=30.0,
                                check=False,
                            )
                            if blob_p.returncode == 0:
                                old_head_blobs[rel_tracked] = blob_p.stdout

                    worktree_snapshot = {
                        rel: raw for rel, _, raw in self._collect_exportable_files(include_archive=True)
                    }

                    # Recreate/reset PR branch cleanly on top of latest remote `base_branch`
                    co_p = self._run_git(["checkout", "-f", "-B", pr_branch, remote_base_sha])
                    if co_p.returncode != 0:
                        return _fail(
                            "reanchor_pr_branch_failed",
                            (co_p.stderr or co_p.stdout).strip() or f"git checkout -f -B {pr_branch} failed",
                        )
                    created_branch = not branch_exists
                    rebased_on_latest_base = True
                    self._ensure_gitignore()

                    # Fast-forward local `base_branch` to remote `base_branch` only if strictly fast-forward
                    if base_sha_before is None:
                        self._run_git(["update-ref", f"refs/heads/{clean_base}", remote_base_sha])
                        base_sha_before = remote_base_sha
                    elif (
                        base_sha_before != remote_base_sha
                        and self._run_git(
                            ["merge-base", "--is-ancestor", base_sha_before, remote_base_sha]
                        ).returncode
                        == 0
                    ):
                        self._run_git(["update-ref", f"refs/heads/{clean_base}", remote_base_sha])
                        base_sha_before = remote_base_sha

                    # Apply only working-tree changes since old HEAD (losslessly merging if remote base also edited)
                    for rel_posix, wt_bytes in sorted(worktree_snapshot.items(), key=lambda kv: kv[0].lower()):
                        old_bytes = old_head_blobs.get(rel_posix)
                        if old_bytes is not None and wt_bytes == old_bytes:
                            # Untouched locally -> respect latest `origin/main` (including user edits/squash)
                            continue
                        target_path = self._resolve_safe_path(rel_posix)
                        base_bytes = target_path.read_bytes() if target_path.is_file() else None
                        if base_bytes is None or base_bytes == old_bytes or base_bytes == wt_bytes:
                            _atomic_write_bytes(target_path, wt_bytes)
                        else:
                            base_text = _strip_bom(base_bytes.decode("utf-8", errors="replace"))
                            wt_text = _strip_bom(wt_bytes.decode("utf-8", errors="replace"))
                            if target_path.suffix.lower() == ".json":
                                if rel_posix.lower() == f"{RUNS_DIRNAME}/{RUNS_INDEX_FILENAME}":
                                    _atomic_write_text(target_path, _merge_runs_index_json(base_text, wt_text))
                                else:
                                    merged_j, _ = _merge_json_text(base_text, wt_text)
                                    _atomic_write_text(target_path, merged_j if merged_j is not None else wt_text)
                            else:
                                is_std = "/" not in rel_posix and rel_posix.lower() in STANDARD_FILE_TIERS
                                merged_md, _ = _merge_markdown_text(
                                    base_text,
                                    wt_text,
                                    label="rebased-on-latest-base",
                                    is_standard_template=is_std,
                                )
                                _atomic_write_text(target_path, merged_md)
                elif original_branch != pr_branch:
                    if branch_exists:
                        co_p = self._run_git(["checkout", pr_branch])
                        if co_p.returncode != 0:
                            return _fail(
                                "checkout_pr_branch_failed",
                                (co_p.stderr or co_p.stdout).strip() or f"git checkout {pr_branch} failed",
                            )
                    else:
                        co_p = self._run_git(["checkout", "-b", pr_branch])
                        if co_p.returncode != 0:
                            return _fail(
                                "create_pr_branch_failed",
                                (co_p.stderr or co_p.stdout).strip() or f"git checkout -b {pr_branch} failed",
                            )
                        created_branch = True

                # Stage and commit changes on `pr_branch`
                add_p = self._run_git(["add", "-A"])
                if add_p.returncode != 0:
                    return _fail(
                        "stage_failed",
                        (add_p.stderr or add_p.stdout).strip() or "git add failed",
                    )

                committed = False
                commit_hash: str | None = None
                changed_files: list[str] = []
                has_staged = self._run_git(["diff", "--cached", "--quiet"]).returncode != 0
                pr_title = (title or "").strip() or f"Memory update ({pr_branch})"

                if has_staged:
                    c_p = self._run_git([*self._git_identity_args(), "commit", "-m", pr_title])
                    if c_p.returncode != 0:
                        return _fail(
                            "commit_failed",
                            (c_p.stderr or c_p.stdout).strip() or "git commit failed",
                        )
                    committed = True
                    rev_p = self._run_git(["rev-parse", "--short", "HEAD"])
                    commit_hash = rev_p.stdout.strip() if rev_p.returncode == 0 else None
                    files_p = self._run_git(["diff-tree", "--no-commit-id", "--name-only", "-r", "HEAD"])
                    if files_p.returncode == 0:
                        changed_files = [ln.strip() for ln in files_p.stdout.splitlines() if ln.strip()]

                # Check if `pr_branch` has any commits ahead of `base_branch`
                ahead_count = 0
                if base_sha_before is not None:
                    ahead_p = self._run_git(["rev-list", "--count", f"{clean_base}..HEAD"])
                    if ahead_p.returncode == 0 and ahead_p.stdout.strip().isdigit():
                        ahead_count = int(ahead_p.stdout.strip())
                elif committed or self._run_git(["rev-parse", "--verify", "HEAD"]).returncode == 0:
                    ahead_count = 1

                if not committed and ahead_count == 0:
                    if created_branch and original_branch and original_branch != pr_branch:
                        self._run_git(["checkout", original_branch])
                        self._run_git(["branch", "-D", pr_branch])
                    _emit_memory_event(
                        on_event,
                        {
                            "kind": "memory_sync_ok",
                            "action": "git_push_pr",
                            "branch": pr_branch,
                            "prUrl": None,
                            "status": "no_changes",
                            "pushed": False,
                            "localSaved": True,
                        },
                    )
                    return {
                        "ok": True,
                        "status": "no_changes",
                        "prBranch": pr_branch,
                        "baseBranch": clean_base,
                        "baseUntouched": True,
                        "remoteName": clean_remote,
                        "remoteUrl": remote_url,
                        "localSaved": True,
                        "committed": False,
                        "commitHash": None,
                        "pushed": False,
                        "prCreated": False,
                        "prUpdated": False,
                        "prUrl": None,
                        "compareUrl": None,
                        "compareHint": "工作区没有新的记忆变更，无需创建 PR 分支。",
                        "changedFiles": [],
                    }

                # Push ONLY `pr_branch` to remote (never touch `base_branch`)
                pushed = False
                if remote_url:
                    push_p = self._run_git(["push", "-u", clean_remote, f"HEAD:refs/heads/{pr_branch}"])
                    if push_p.returncode != 0:
                        return _fail(
                            "push_failed",
                            (push_p.stderr or push_p.stdout).strip() or "git push PR branch failed",
                            {
                                "remoteUrl": remote_url,
                                "committed": committed,
                                "commitHash": commit_hash,
                                "changedFiles": changed_files,
                            },
                        )
                    pushed = True

                # Build concise PR body & compare hint
                if body and str(body).strip():
                    pr_body = str(body).strip()
                else:
                    file_lines = "\n".join(f"- `{f}`" for f in changed_files[:20]) or "- (memory workspace updates)"
                    pr_body = (
                        f"Automated AgentPlayer long-term memory proposal from `{pr_branch}` into `{clean_base}`.\n\n"
                        f"### Updated files\n{file_lines}\n\n"
                        f"Review and merge into `{clean_base}` when ready."
                    )

                gh_repo = _parse_github_repo(remote_url) if remote_url else None
                is_gh_remote = bool(github_remote) if github_remote is not None else (gh_repo is not None)
                compare_url = (
                    f"https://github.com/{gh_repo[0]}/{gh_repo[1]}/compare/{clean_base}...{pr_branch}?expand=1"
                    if gh_repo is not None
                    else None
                )
                compare_hint = (
                    f"打开链接审核并决定是否合并到 {clean_base}: {compare_url}"
                    if compare_url
                    else f"已推送至远端分支 `{pr_branch}`（`{clean_base}` 未改动），请在您的 Git 平台对比 `{clean_base}...{pr_branch}` 后按需合并。"
                )

                pr_created = False
                pr_updated = False
                pr_url: str | None = None
                pr_number: int | None = None
                pr_skipped_reason: str | None = None
                pr_error: str | None = None

                if not remote_url:
                    pr_skipped_reason = "no_remote"
                    compare_hint = f"已在本地分支 `{pr_branch}` 提交变更（`{clean_base}` 未改动）；配置远端后即可推送创建 PR。"
                elif not create_pr:
                    pr_skipped_reason = "create_pr_disabled"
                elif not is_gh_remote:
                    pr_skipped_reason = "non_github_remote"
                else:
                    gh_exe = gh_bin or shutil.which("gh")
                    if not gh_exe:
                        pr_skipped_reason = "gh_not_installed"
                    else:
                        try:
                            list_p = self._run_gh(
                                gh_exe,
                                [
                                    "pr",
                                    "list",
                                    "--head",
                                    pr_branch,
                                    "--base",
                                    clean_base,
                                    "--state",
                                    "open",
                                    "--json",
                                    "number,url",
                                ],
                            )
                            existing_prs: list[dict[str, Any]] = []
                            if list_p.returncode == 0 and list_p.stdout.strip():
                                try:
                                    parsed_prs = json.loads(list_p.stdout)
                                    if isinstance(parsed_prs, list):
                                        existing_prs = [p for p in parsed_prs if isinstance(p, dict)]
                                except json.JSONDecodeError:
                                    existing_prs = []

                            if existing_prs:
                                first_pr = existing_prs[0]
                                pr_number = int(first_pr["number"]) if first_pr.get("number") is not None else None
                                pr_url = str(first_pr.get("url") or "").strip() or None
                                edit_target = str(pr_number) if pr_number is not None else pr_branch
                                edit_p = self._run_gh(
                                    gh_exe,
                                    [
                                        "pr",
                                        "edit",
                                        edit_target,
                                        "--title",
                                        pr_title,
                                        "--body",
                                        pr_body,
                                    ],
                                )
                                if edit_p.returncode == 0:
                                    pr_updated = True
                                    if not pr_url and edit_p.stdout.strip():
                                        pr_url = edit_p.stdout.strip().splitlines()[-1].strip()
                                else:
                                    pr_error = (edit_p.stderr or edit_p.stdout).strip() or "gh pr edit failed"
                            else:
                                create_p = self._run_gh(
                                    gh_exe,
                                    [
                                        "pr",
                                        "create",
                                        "--base",
                                        clean_base,
                                        "--head",
                                        pr_branch,
                                        "--title",
                                        pr_title,
                                        "--body",
                                        pr_body,
                                    ],
                                )
                                if create_p.returncode == 0:
                                    pr_created = True
                                    lines = [ln.strip() for ln in create_p.stdout.splitlines() if ln.strip()]
                                    if lines:
                                        pr_url = lines[-1]
                                else:
                                    pr_error = (create_p.stderr or create_p.stdout).strip() or "gh pr create failed"
                        except (subprocess.TimeoutExpired, OSError) as exc:
                            pr_error = str(exc)

                if return_to_base and base_sha_before is not None:
                    self._run_git(["checkout", clean_base])

                if pr_error:
                    final_status = "pr_create_failed"
                    _emit_memory_event(
                        on_event,
                        {
                            "kind": "memory_sync_failed",
                            "action": "git_push_pr",
                            "branch": pr_branch,
                            "error": pr_error,
                            "localSaved": True,
                            "pushed": pushed,
                        },
                    )
                else:
                    if pr_created:
                        final_status = "pr_created"
                    elif pr_updated:
                        final_status = "pr_updated"
                    elif pushed:
                        final_status = "pr_branch_pushed"
                    else:
                        final_status = "local_pr_branch_ready"
                    _emit_memory_event(
                        on_event,
                        {
                            "kind": "memory_sync_ok",
                            "action": "git_push_pr",
                            "branch": pr_branch,
                            "prUrl": pr_url,
                            "status": final_status,
                            "pushed": pushed,
                            "localSaved": True,
                        },
                    )

                return {
                    "ok": not bool(pr_error),
                    "status": final_status,
                    "prBranch": pr_branch,
                    "baseBranch": clean_base,
                    "baseUntouched": True,
                    "rebasedOnLatestBase": rebased_on_latest_base,
                    "remoteName": clean_remote,
                    "remoteUrl": remote_url,
                    "localSaved": True,
                    "committed": committed,
                    "commitHash": commit_hash,
                    "pushed": pushed,
                    "prCreated": pr_created,
                    "prUpdated": pr_updated,
                    "prNumber": pr_number,
                    "prUrl": pr_url,
                    "prSkippedReason": pr_skipped_reason,
                    "prError": pr_error,
                    "error": pr_error,
                    "compareUrl": compare_url,
                    "compareHint": compare_hint,
                    "changedFiles": changed_files,
                }
        except (subprocess.TimeoutExpired, OSError) as exc:
            return _fail("push_pr_exception", str(exc))


# ------------------------------------------------ Event Emitter Helpers --


def _emit_memory_event(
    on_event: Callable[[dict[str, Any]], Any] | None,
    event: dict[str, Any],
) -> None:
    if on_event is None:
        return
    try:
        on_event(dict(event))
    except Exception:
        # Never allow an event listener error to disrupt memory sync or gameplay.
        pass


def make_blackboard_emitter(blackboard: Any) -> Callable[[dict[str, Any]], None]:
    """Create an `on_event` callback that pushes `memory_sync_ok`/`memory_sync_failed` onto a Blackboard."""

    def _emit(event: dict[str, Any]) -> None:
        kind = str(event.get("kind") or "memory_sync_event")
        action = str(event.get("action") or "git_sync")
        branch = str(event.get("branch") or "")
        if kind == "memory_sync_failed":
            err = str(event.get("error") or "unknown error")
            summary = f"长期记忆同步失败({action}/{branch}): {err[:120]}（本地记忆已安全保存）"
            priority = "high"
        else:
            pr_url = str(event.get("prUrl") or "").strip()
            summary = f"长期记忆同步完成({action}/{branch})" + (f" PR: {pr_url}" if pr_url else "")
            priority = "normal"
        try:
            blackboard.push_event(kind=kind, summary=summary, data=dict(event), priority=priority)
        except Exception:
            pass

    return _emit


# -------------------------------------------- Lossless Merge & Git Validators --


_GIT_REF_RE = re.compile(r"^[A-Za-z0-9._/-]+$")
_GITHUB_HTTPS_RE = re.compile(r"^https?://(?:[^/@]+@)?github\.com/([^/\s]+)/([^/\s]+?)(?:\.git)?/?$", re.IGNORECASE)
_GITHUB_SSH_RE = re.compile(r"^(?:ssh://)?git@github\.com[:/]([^/\s]+)/([^/\s]+?)(?:\.git)?/?$", re.IGNORECASE)


def _parse_github_repo(url: str | None) -> tuple[str, str] | None:
    if not url:
        return None
    clean = str(url).strip()
    for pat in (_GITHUB_HTTPS_RE, _GITHUB_SSH_RE):
        m = pat.match(clean)
        if m:
            return m.group(1), m.group(2)
    return None


def _is_github_remote(url: str | None) -> bool:
    return _parse_github_repo(url) is not None


def _validate_git_ref(val: str, *, field: str = "ref") -> str:
    clean = str(val or "").strip()
    if not clean or clean.startswith("-") or ".." in clean or not _GIT_REF_RE.match(clean):
        raise ValueError(f"Unsafe git {field}: {val!r}")
    return clean


def _validate_git_remote_url(url: str) -> str:
    clean = str(url or "").strip()
    if not clean or clean.startswith("-") or "\x00" in clean or "\n" in clean or "\r" in clean:
        raise ValueError(f"Unsafe git remote URL: {url!r}")
    return clean


def _extract_leading_h1(text: str) -> str | None:
    for ln in text.splitlines():
        s = ln.strip()
        if not s:
            continue
        if s.startswith("# "):
            return s
        return None
    return None


def _merge_markdown_text(
    existing_text: str,
    incoming_text: str,
    *,
    label: str = "imported-merge",
    is_standard_template: bool = False,
) -> tuple[str, bool]:
    """Safely merge incoming Markdown/text into existing content without overwriting user lines."""
    ex = _strip_bom(existing_text).rstrip("\r\n")
    inc = _strip_bom(incoming_text).strip()
    if not inc:
        return existing_text, False

    inc_body = inc
    # Strip duplicate leading H1 heading if identical to existing file's H1
    ex_h1 = _extract_leading_h1(ex)
    inc_h1 = _extract_leading_h1(inc_body)
    if ex_h1 and inc_h1 and ex_h1 == inc_h1:
        inc_lines = inc_body.splitlines()
        for idx, ln in enumerate(inc_lines):
            if ln.strip() == inc_h1:
                inc_body = "\n".join(inc_lines[idx + 1 :]).strip()
                break

    # Strip HTML comment template lines from incoming when merging into an existing file
    inc_no_comments = _HTML_COMMENT_RE.sub("", inc_body).strip()
    if not inc_no_comments:
        return existing_text, False

    # If the incoming content (ignoring comments/whitespace) is already present, skip
    ex_norm = " ".join(_HTML_COMMENT_RE.sub("", ex).split())
    inc_norm = " ".join(inc_no_comments.split())
    if inc_norm and inc_norm in ex_norm:
        return existing_text, False

    # Filter out individual lines/blocks already identical to existing non-empty lines when merging
    existing_keys = {m.group(1).strip().lower() for m in _DEDUPE_MARKER_RE.finditer(ex)}
    if existing_keys:
        # Remove whole ### sections whose dedupe key already exists in `ex`
        blocks = re.split(r"(?m)(?=^###\s+)", inc_body)
        kept_blocks: list[str] = []
        for blk in blocks:
            blk_stripped = blk.strip()
            if not blk_stripped:
                continue
            m = _DEDUPE_MARKER_RE.search(blk_stripped)
            if m and m.group(1).strip().lower() in existing_keys:
                continue
            kept_blocks.append(blk_stripped)
        inc_body = "\n\n".join(kept_blocks).strip()
        if not inc_body or not _HTML_COMMENT_RE.sub("", inc_body).strip():
            return existing_text, False

    # Line-level deduplication for simple flat notes (e.g., MEMORY.md bullet lists edited on two machines)
    ex_lines_set = {ln.strip() for ln in ex.splitlines() if ln.strip() and not ln.strip().startswith("<!--")}
    if "### " not in inc_body:
        new_lines = [
            ln for ln in inc_body.splitlines()
            if not ln.strip() or ln.strip().startswith("<!--") or ln.strip() not in ex_lines_set
        ]
        # Clean leading/trailing blanks
        candidate = "\n".join(new_lines).strip()
        if not candidate or not _HTML_COMMENT_RE.sub("", candidate).strip():
            return existing_text, False
        inc_body = candidate

    stamp = datetime.now().strftime("%Y-%m-%d %H:%M")
    merged = f"{ex}\n\n<!-- {label}: {stamp} -->\n{inc_body}\n"
    return merged, True


def _merge_json_text(existing_text: str, incoming_text: str) -> tuple[str | None, bool]:
    """Merge two JSON objects without clobbering existing user keys; return (text_or_None, changed)."""
    try:
        ex_obj = json.loads(_strip_bom(existing_text))
        inc_obj = json.loads(_strip_bom(incoming_text))
    except json.JSONDecodeError:
        return None, True
    if ex_obj == inc_obj:
        return existing_text, False
    if isinstance(ex_obj, dict) and isinstance(inc_obj, dict):
        merged = dict(ex_obj)
        changed = False
        for k, v in inc_obj.items():
            if k not in merged:
                merged[k] = v
                changed = True
        if not changed:
            return existing_text, False
        return json.dumps(merged, ensure_ascii=False, indent=2) + "\n", True
    return None, True


def _merge_runs_index_json(ours_text: str, theirs_text: str) -> str:
    """Losslessly merge two `runs/index.json` documents by `relPath`."""
    try:
        a = json.loads(_strip_bom(ours_text))
    except json.JSONDecodeError:
        a = {"schemaVersion": 1, "runs": [], "archivedCount": 0}
    try:
        b = json.loads(_strip_bom(theirs_text))
    except json.JSONDecodeError:
        b = {"schemaVersion": 1, "runs": [], "archivedCount": 0}
    by_rel: dict[str, dict[str, Any]] = {}
    for src in (b, a):  # local (`a`) wins on duplicate relPath metadata
        if isinstance(src, dict) and isinstance(src.get("runs"), list):
            for item in src["runs"]:
                if isinstance(item, dict) and item.get("relPath"):
                    by_rel[str(item["relPath"])] = dict(item)
    runs = sorted(by_rel.values(), key=lambda r: str(r.get("relPath") or ""), reverse=True)
    archived = max(
        int(a.get("archivedCount") or 0) if isinstance(a, dict) else 0,
        int(b.get("archivedCount") or 0) if isinstance(b, dict) else 0,
    )
    return json.dumps({"schemaVersion": 1, "runs": runs, "archivedCount": archived}, ensure_ascii=False, indent=2) + "\n"


# ---------------------------------------------- Idempotent Slow-Plan Adapter --


def _plan_version_token(plan: dict[str, Any]) -> str | None:
    version = plan.get("version")
    if version is None:
        return None
    updated = plan.get("updatedAt")
    if updated is not None:
        return f"v{version}@{updated}"
    return f"v{version}"


def handle_slow_plan_memory(
    plan: dict[str, Any] | None,
    workspace: MemoryWorkspace | str | Path,
) -> dict[str, Any]:
    """Idempotently apply `memoryWrite` item(s) emitted by Slow Brain into `workspace`.

    Tracks both processed `plan` versions and item-level `dedupeKey` / content
    hashes so repeated plans or duplicate entries are never written twice.
    """
    if not isinstance(plan, dict):
        return {
            "ok": True,
            "planSkipped": False,
            "writtenCount": 0,
            "duplicateCount": 0,
            "invalidCount": 0,
            "results": [],
        }

    ws = workspace if isinstance(workspace, MemoryWorkspace) else MemoryWorkspace(workspace)
    raw_writes = plan.get("memoryWrite")
    if raw_writes is None and "memory_write" in plan:
        raw_writes = plan.get("memory_write")

    if raw_writes is None:
        return {
            "ok": True,
            "planSkipped": False,
            "writtenCount": 0,
            "duplicateCount": 0,
            "invalidCount": 0,
            "results": [],
        }

    items: list[Any] = raw_writes if isinstance(raw_writes, list) else [raw_writes]
    plan_token = _plan_version_token(plan)

    with _WORKSPACE_LOCK:
        ws.ensure_initialized()
        state = ws._load_state()
        if plan_token is not None and plan_token in state["processedPlanTokens"]:
            return {
                "ok": True,
                "planSkipped": True,
                "planToken": plan_token,
                "writtenCount": 0,
                "duplicateCount": len(items),
                "invalidCount": 0,
                "results": [],
            }

        results: list[dict[str, Any]] = []
        written = 0
        duplicates = 0
        invalid = 0
        source = str(plan.get("source") or "slow-brain").strip() or "slow-brain"

        for item in items:
            if not isinstance(item, dict):
                invalid += 1
                results.append({"ok": False, "written": False, "error": "memoryWrite item must be an object"})
                continue
            category = item.get("category") or "note"
            title = item.get("title") or ""
            content = item.get("content") or ""
            dedupe_key = item.get("dedupeKey") if "dedupeKey" in item else item.get("dedupe_key")
            res = ws.add_memory(
                category=str(category),
                title=str(title),
                content=str(content),
                dedupe_key=str(dedupe_key) if dedupe_key is not None else None,
                source=source,
            )
            results.append(res)
            if res.get("written"):
                written += 1
            elif res.get("duplicate"):
                duplicates += 1
            else:
                invalid += 1

        if plan_token is not None:
            # Reload latest state after add_memory writes so we don't clobber new dedupeKeys
            state = ws._load_state()
            if plan_token not in state["processedPlanTokens"]:
                state["processedPlanTokens"].append(plan_token)
                ws._save_state(state)

    return {
        "ok": True,
        "planSkipped": False,
        "planToken": plan_token,
        "writtenCount": written,
        "duplicateCount": duplicates,
        "invalidCount": invalid,
        "results": results,
    }


# ----------------------------------------------------------------------- CLI --


def _build_arg_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="python -m tools.player.memory_workspace",
        description="H2T AgentPlayer Long-Term Memory Workspace CLI (D113)",
    )
    sub = parser.add_subparsers(dest="command", required=True)

    p_scan = sub.add_parser("scan", help="Scan workspace and print Slow Brain startup summary + manifest")
    p_scan.add_argument("--dir", required=True, help="Path to the memory workspace directory")
    p_scan.add_argument("--max-chars", type=int, default=DEFAULT_MAX_STARTUP_CHARS, help="Startup character budget")
    p_scan.add_argument("--max-recent-runs", type=int, default=DEFAULT_MAX_RECENT_RUNS, help="Max recent run reports")
    p_scan.add_argument("--persona", default="", help="Optional persona label")
    p_scan.add_argument("--seat-name", default="", help="Optional seat name (e.g. 星光)")
    p_scan.add_argument("--partner-name", default="", help="Optional partner name (e.g. 墨渊)")
    p_scan.add_argument("--zh-safe", action="store_true", help="Apply Hades II zh-CN font-atlas safety filter")
    p_scan.add_argument("--json", action="store_true", dest="as_json", help="Print full result as JSON")

    p_add = sub.add_parser("add", help="Add a deduplicated memory entry into the workspace")
    p_add.add_argument("--dir", required=True, help="Path to the memory workspace directory")
    p_add.add_argument(
        "--category",
        default="note",
        choices=["preference", "build", "boss", "banter", "note"],
        help="Memory category",
    )
    p_add.add_argument("--title", required=True, help="Short entry title")
    p_add.add_argument("--content", required=True, help="Memory content")
    p_add.add_argument("--dedupe-key", default=None, help="Optional stable deduplication key")

    p_list = sub.add_parser("list", help="List notes discovered in the memory workspace")
    p_list.add_argument("--dir", required=True, help="Path to the memory workspace directory")
    p_list.add_argument("--json", action="store_true", dest="as_json", help="Print output as JSON")

    p_read = sub.add_parser("read", help="Read a single note inside the workspace safely")
    p_read.add_argument("--dir", required=True, help="Path to the memory workspace directory")
    p_read.add_argument("--file", required=True, dest="rel_path", help="Relative path inside workspace")
    p_read.add_argument("--max-chars", type=int, default=4000, help="Max characters to return")
    p_read.add_argument("--zh-safe", action="store_true", help="Apply Hades II zh-CN font-atlas safety filter")
    p_read.add_argument("--json", action="store_true", dest="as_json", help="Print output as JSON")

    p_export = sub.add_parser("export", help="Export workspace memories & runs into a verified zip pack")
    p_export.add_argument("--dir", required=True, help="Path to the memory workspace directory")
    p_export.add_argument("--out", required=True, dest="zip_out", help="Output .zip file path")
    p_export.add_argument("--include-archive", action="store_true", help="Also include runs/archive/")

    p_import = sub.add_parser("import", help="Safely import a memory pack zip into the workspace")
    p_import.add_argument("--dir", required=True, help="Path to the memory workspace directory")
    p_import.add_argument("--in", required=True, dest="zip_in", help="Input .zip file path")
    p_import.add_argument(
        "--mode",
        default="merge",
        choices=["merge", "replace"],
        help="merge (preserve existing user notes) or replace (backup then replace)",
    )

    p_git_init = sub.add_parser("git-init", help="Initialize workspace as a self-hosted Git repo")
    p_git_init.add_argument("--dir", required=True, help="Path to the memory workspace directory")
    p_git_init.add_argument("--remote", default=None, help="Optional private Git remote URL")
    p_git_init.add_argument("--branch", default="main", help="Initial branch name (default: main)")

    p_git_status = sub.add_parser("git-status", help="Inspect Git sync status of the memory workspace")
    p_git_status.add_argument("--dir", required=True, help="Path to the memory workspace directory")

    p_git_sync = sub.add_parser("git-sync", help="Commit local edits and optionally pull/push Git remote")
    p_git_sync.add_argument("--dir", required=True, help="Path to the memory workspace directory")
    p_git_sync.add_argument("--no-commit", action="store_true", help="Skip auto-committing local edits")
    p_git_sync.add_argument("--no-pull", action="store_true", help="Skip pulling from remote")
    p_git_sync.add_argument("--push", action="store_true", help="Push commits to configured remote")
    p_git_sync.add_argument("--message", default=None, help="Optional custom commit message")

    p_git_pr = sub.add_parser(
        "git-push-pr",
        help="Push memory updates to a dedicated PR branch (never overwriting main) and optionally open/update a GitHub PR",
    )
    p_git_pr.add_argument("--dir", required=True, help="Path to the memory workspace directory")
    p_git_pr.add_argument("--branch", default=None, help="PR branch name (default: memory/save-<timestamp>)")
    p_git_pr.add_argument("--base-branch", default="main", help="Base branch to keep clean (default: main)")
    p_git_pr.add_argument("--title", default=None, help="Optional commit & PR title")
    p_git_pr.add_argument("--body", default=None, help="Optional PR description body")
    p_git_pr.add_argument("--no-pr", action="store_true", help="Push PR branch only without calling gh pr create")
    p_git_pr.add_argument("--return-to-base", action="store_true", help="Checkout base branch after pushing PR branch")

    return parser


def main(argv: list[str] | None = None) -> int:
    if hasattr(sys.stdout, "reconfigure"):
        try:
            sys.stdout.reconfigure(encoding="utf-8", errors="replace")
        except Exception:
            pass

    parser = _build_arg_parser()
    args = parser.parse_args(argv)

    if args.command == "scan":
        ws = MemoryWorkspace(
            args.dir,
            max_startup_chars=args.max_chars,
            max_recent_runs=args.max_recent_runs,
        )
        res = ws.scan_for_startup(
            persona=args.persona or None,
            seat_name=args.seat_name or None,
            partner_name=args.partner_name or None,
            max_chars=args.max_chars,
            zh_safe=bool(args.zh_safe),
        )
        if args.as_json:
            print(json.dumps(res, ensure_ascii=False, indent=2))
        else:
            print(res["promptBlock"])
            print("\n--- MANIFEST ---")
            print(
                json.dumps(
                    {
                        "workspace": res["workspace"],
                        "chars": res["chars"],
                        "maxChars": res["maxChars"],
                        "manifest": res["manifest"],
                    },
                    ensure_ascii=False,
                    indent=2,
                )
            )
        return 0

    if args.command == "add":
        ws = MemoryWorkspace(args.dir)
        res = ws.add_memory(
            category=args.category,
            title=args.title,
            content=args.content,
            dedupe_key=args.dedupe_key,
            source="cli",
        )
        print(json.dumps(res, ensure_ascii=False, indent=2))
        return 0 if res.get("ok") else 1

    if args.command == "list":
        ws = MemoryWorkspace(args.dir)
        res = ws.list_notes()
        if args.as_json:
            print(json.dumps(res, ensure_ascii=False, indent=2))
        else:
            print(
                f"Workspace: {res['workspace']} "
                f"(files={res['count']}, runs={res['totalRuns']}, bytes={res['totalBytes']})"
            )
            for item in res["files"]:
                flag = "content" if item["hasContent"] else "empty"
                print(f"  [tier {item['tier']}] {item['relPath']} ({item['bytes']} B, {flag})")
        return 0

    if args.command == "read":
        ws = MemoryWorkspace(args.dir, auto_init=False)
        res = ws.read_note(args.rel_path, max_chars=args.max_chars, zh_safe=bool(args.zh_safe))
        if args.as_json:
            print(json.dumps(res, ensure_ascii=False, indent=2))
        else:
            print(res["content"])
        return 0

    if args.command == "export":
        ws = MemoryWorkspace(args.dir)
        res = ws.export_zip(args.zip_out, include_archive=bool(args.include_archive))
        print(json.dumps(res, ensure_ascii=False, indent=2))
        return 0 if res.get("ok") else 1

    if args.command == "import":
        ws = MemoryWorkspace(args.dir)
        res = ws.import_zip(args.zip_in, mode=args.mode)
        print(json.dumps(res, ensure_ascii=False, indent=2))
        return 0 if res.get("ok") else 1

    if args.command == "git-init":
        ws = MemoryWorkspace(args.dir)
        res = ws.git_init(remote_url=args.remote, branch=args.branch)
        print(json.dumps(res, ensure_ascii=False, indent=2))
        return 0 if res.get("ok") else 1

    if args.command == "git-status":
        ws = MemoryWorkspace(args.dir, auto_init=False)
        res = ws.git_status()
        print(json.dumps(res, ensure_ascii=False, indent=2))
        return 0 if res.get("ok") else 1

    if args.command == "git-sync":
        ws = MemoryWorkspace(args.dir)
        res = ws.git_sync(
            auto_commit=not bool(args.no_commit),
            push=bool(args.push),
            pull=not bool(args.no_pull),
            commit_message=args.message,
        )
        print(json.dumps(res, ensure_ascii=False, indent=2))
        return 0 if res.get("ok") else 1

    if args.command == "git-push-pr":
        ws = MemoryWorkspace(args.dir)
        res = ws.git_push_pr(
            branch=args.branch,
            base_branch=args.base_branch,
            title=args.title,
            body=args.body,
            create_pr=not bool(args.no_pr),
            return_to_base=bool(args.return_to_base),
        )
        print(json.dumps(res, ensure_ascii=False, indent=2))
        return 0 if res.get("ok") else 1

    return 2


if __name__ == "__main__":
    raise SystemExit(main())
