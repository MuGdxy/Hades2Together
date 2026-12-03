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
import json
import os
import re
import shutil
import sys
import threading
import time
import uuid
from datetime import datetime
from pathlib import Path
from typing import Any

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

    return 2


if __name__ == "__main__":
    raise SystemExit(main())
