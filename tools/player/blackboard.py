"""Shared blackboard for H2T D094 dual-brain player agents.

Provides concurrency-safe read/write primitives for:
- plan.json: slow-brain strategic card (buildGoal, combatTactic, boonDecision,
  shopDecision, doorDecision, choicePolicy, overrideAction) read by fast brain.
- events.jsonl: asynchronous combat/modal/resource event stream written by fast
  brain and consumed by slow brain via independent cursor.
- voice_index.jsonl: high-dBFS voice segment index written by voice_stream.py
  and consumed independently by fast and slow brains via per-consumer cursors.
"""

from __future__ import annotations

import json
import os
import threading
import time
import uuid
from pathlib import Path
from typing import Any

VALID_STANCES: tuple[str, ...] = ("dodge_first", "high_dps", "balanced")
STANCE_LABELS: dict[str, str] = {
    "dodge_first": "闪避优先",
    "high_dps": "高输出",
    "balanced": "均衡",
    "decision": "星光决策",
}

DEFAULT_PLAN: dict[str, Any] = {
    "version": 1,
    "updatedAt": 0.0,
    "source": "default",
    "persona": "gemini_community",
    "thought": "(均衡) 星光就位! 先稳步走位，看准破绽一起拿下~",
    "thoughtStance": "balanced",
    "thoughtTtl": 20.0,
    "buildGoal": "无作弊稳健打通房间，优先强化核心输出与生存能力",
    "combatTactic": {
        "stance": "balanced",
        "mode": "engage_and_kite",
        "priorityTargets": [],
        "keepDistance": 180,
        "retreatHpPct": 0.35,
        "dashAggression": 0.5,
        "attackCadence": 1.0,
        "useCast": True,
        "useSpecial": True,
        "useDash": True,
        "advice": "贴近至约160-200距离攻击，观察敌人前摇或弹幕及时冲刺闪避",
    },
    "boonDecision": None,
    "shopDecision": None,
    "doorDecision": None,
    "choicePolicy": "优先选择高稀有度且直接提升主攻/特技/法阵或生存的祝福，次选血量与资源",
    "overrideAction": None,
}


def normalize_stance(stance: str | None) -> str:
    raw = str(stance or "").strip().lower()
    if raw in VALID_STANCES:
        return raw
    if raw in ("dodge", "defensive", "kite", "safe", "evade"):
        return "dodge_first"
    if raw in ("dps", "aggressive", "burst", "rush", "offense"):
        return "high_dps"
    return "balanced"


_HADES2_ZH_GLYPHS: frozenset[str] | None = None
HADES2_PLACE_NAMES: dict[str, str] = {
    "Hub_Main": "三岔路口",
    "Location_Hub_Main": "三岔路口",
    "Hub_PreRun": "备战区",
    "Location_Hub_PreRun": "备战区",
    "Location_BiomeF": "厄瑞玻斯",
    "BiomeF": "厄瑞玻斯",
    "Location_BiomeG": "俄刻阿诺斯",
    "BiomeG": "俄刻阿诺斯",
    "Location_BiomeH": "哀悼原野",
    "BiomeH": "哀悼原野",
    "Location_BiomeI": "塔耳塔洛斯",
    "BiomeI": "塔耳塔洛斯",
    "Location_BiomeN": "艾菲拉城",
    "BiomeN": "艾菲拉城",
    "Location_BiomeO": "色萨利裂谷",
    "BiomeO": "色萨利裂谷",
    "Location_BiomeP": "奥林匹斯山",
    "BiomeP": "奥林匹斯山",
    "Location_BiomeQ": "奥林匹斯之巅",
    "BiomeQ": "奥林匹斯之巅",
}
HADES2_ZH_SYNONYMS: dict[str, str] = {
    "叼": "拿",
    "岚": "星",
    "茸": "毛",
    "哒": "啦",
    "呐": "呀",
    "叭": "吧",
    "嗷": "呜",
    "噗": "哈",
    "乖": "好",
    "萌": "俏",
    "炫": "亮",
    "喵": "喵",
}


def load_hades2_zh_glyphs() -> frozenset[str]:
    """Load the exact CJK character set verified in Hades II's Content/Game/Text/zh-CN/*.sjson corpus."""
    global _HADES2_ZH_GLYPHS
    if _HADES2_ZH_GLYPHS is not None:
        return _HADES2_ZH_GLYPHS
    glyphs: set[str] = set()
    atlas_path = Path(__file__).resolve().parent / "zh_cn_glyphs.txt"
    if atlas_path.is_file():
        try:
            glyphs.update(atlas_path.read_text(encoding="utf-8"))
        except Exception:
            pass
    _HADES2_ZH_GLYPHS = frozenset(c for c in glyphs if "\u4e00" <= c <= "\u9fff")
    return _HADES2_ZH_GLYPHS


def sanitize_hades2_zh_text(text: str) -> str:
    """Ensure every CJK character exists in Hades II's zh-CN font atlas (zero '*' missing glyphs)."""
    raw = str(text or "")
    if not raw:
        return ""
    glyphs = load_hades2_zh_glyphs()
    out: list[str] = []
    for ch in raw:
        cp = ord(ch)
        if cp > 0xFFFF:
            continue  # strip non-BMP emojis
        if "\u4e00" <= ch <= "\u9fff":
            if not glyphs or ch in glyphs:
                out.append(ch)
            else:
                repl = HADES2_ZH_SYNONYMS.get(ch, "")
                if repl and (not glyphs or all(c in glyphs for c in repl)):
                    out.append(repl)
        else:
            out.append(ch)
    return "".join(out)


def resolve_place_name(raw: str | None) -> str:
    """Map internal Hades II biome/room/banner keys to readable zh-CN place names (whitelist-safe)."""
    key = str(raw or "").strip()
    if not key:
        return ""
    if key in HADES2_PLACE_NAMES:
        return sanitize_hades2_zh_text(HADES2_PLACE_NAMES[key])
    if len(key) >= 2 and key[1] == "_" and f"Biome{key[0].upper()}" in HADES2_PLACE_NAMES:
        return sanitize_hades2_zh_text(HADES2_PLACE_NAMES[f"Biome{key[0].upper()}"])
    for known_key, label in HADES2_PLACE_NAMES.items():
        if known_key in key:
            return sanitize_hades2_zh_text(label)
    return sanitize_hades2_zh_text(key)


def format_overhead_thought(
    thought: str,
    stance: str = "balanced",
    max_chars: int = 34,
    persona_tag: str | None = None,
) -> str:
    """Format a concise Chinese overhead thought line using () brackets (Hades II parses [] as markup tags)."""
    clean = " ".join(str(thought or "").strip().split())
    if not clean:
        return ""
    # Replace full-width brackets and [] (which Hades II CreateTextBox strips as style markup)
    clean = (
        clean.replace("【", "(")
        .replace("】", ")")
        .replace("[", "(")
        .replace("]", ")")
        .replace("✨", "")
        .replace("！", "!")
        .replace("·", "-")
        .strip()
    )
    clean = sanitize_hades2_zh_text(clean)
    badge_key = stance if stance in STANCE_LABELS else normalize_stance(stance)
    label = STANCE_LABELS.get(badge_key, "均衡")
    if persona_tag:
        tag = sanitize_hades2_zh_text(str(persona_tag).strip())
        badge = f"({tag}-{label})" if tag else f"({label})"
    else:
        badge = f"({label})"
    if not clean.startswith("("):
        clean = f"{badge} {clean}"
    elif persona_tag and not clean.startswith(f"({sanitize_hades2_zh_text(str(persona_tag).strip())}"):
        # Prepend persona name inside existing leading () badge if missing
        clean = f"({sanitize_hades2_zh_text(str(persona_tag).strip())}-" + clean[1:]
    if len(clean) > max_chars:
        clean = clean[: max_chars - 1].rstrip() + "..."
    return clean


def write_thought_file(guest_profile_dir: str | Path, text: str, stance: str = "balanced",
                       ttl: float = 20.0, thought_id: int | None = None,
                       persona_tag: str | None = None) -> dict[str, Any]:
    """Atomically write <guest>/Hades2Together/player-thought.txt for guest-probe.lua."""
    profile = Path(guest_profile_dir)
    profile.mkdir(parents=True, exist_ok=True)
    path = profile / "player-thought.txt"
    tid = int(thought_id) if thought_id is not None else int(time.time() * 1000)
    st = str(stance or "balanced").strip().lower()
    if st not in ("dodge_first", "high_dps", "balanced", "decision", "clear"):
        st = normalize_stance(st)
    body = "" if st == "clear" else format_overhead_thought(text, st, persona_tag=persona_tag)
    ttl_val = 0.0 if st == "clear" else max(1.0, float(ttl))
    content = f"{tid} {st} {ttl_val:.1f}\n{body}\n"
    tmp = path.with_name(f"player-thought.{os.getpid()}.{uuid.uuid4().hex[:8]}.tmp")
    tmp.write_bytes(content.encode("utf-8"))
    for attempt in range(30):
        try:
            os.replace(tmp, path)
            break
        except PermissionError:
            if attempt == 29:
                tmp.unlink(missing_ok=True)
                raise
            time.sleep(0.01)
    return {"ok": True, "id": tid, "stance": st, "ttl": ttl_val, "text": body, "path": str(path)}

_THREAD_LOCK = threading.RLock()


def default_state_dir() -> Path:
    env_dir = os.environ.get("H2T_PLAYER_STATE_DIR")
    if env_dir:
        return Path(env_dir)
    agent_tmp = os.environ.get("AGENT_SERVER_TMP")
    if agent_tmp:
        return Path(agent_tmp) / "agentplayer"
    return Path(os.environ.get("TEMP", ".")) / "h2t-agentplayer"


def _atomic_write_json(path: Path, payload: Any) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    raw = (json.dumps(payload, ensure_ascii=False, indent=2) + "\n").encode("utf-8")
    tmp = path.with_name(f"{path.name}.{os.getpid()}.{uuid.uuid4().hex[:8]}.tmp")
    tmp.write_bytes(raw)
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


def _read_json_retry(path: Path, default: Any) -> Any:
    if not path.exists():
        return default
    for attempt in range(15):
        try:
            text = path.read_text(encoding="utf-8")
            if not text.strip():
                time.sleep(0.01)
                continue
            return json.loads(text)
        except (PermissionError, OSError, json.JSONDecodeError):
            if attempt == 14:
                return default
            time.sleep(0.01)
    return default


def _append_jsonl(path: Path, record: dict[str, Any]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    line = (json.dumps(record, ensure_ascii=False, separators=(",", ":")) + "\n").encode("utf-8")
    for attempt in range(30):
        try:
            fd = os.open(str(path), os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o666)
            try:
                os.write(fd, line)
            finally:
                os.close(fd)
            return
        except PermissionError:
            if attempt == 29:
                raise
            time.sleep(0.01)


def _read_jsonl(path: Path) -> list[dict[str, Any]]:
    if not path.exists():
        return []
    for attempt in range(15):
        try:
            raw = path.read_text(encoding="utf-8")
            rows: list[dict[str, Any]] = []
            for line in raw.splitlines():
                line = line.strip()
                if not line:
                    continue
                try:
                    item = json.loads(line)
                    if isinstance(item, dict):
                        rows.append(item)
                except json.JSONDecodeError:
                    continue
            return rows
        except (PermissionError, OSError):
            if attempt == 14:
                return []
            time.sleep(0.01)
    return []


class Blackboard:
    """Shared coordination state between fast brain, slow brain, and voice stream."""

    def __init__(self, state_dir: str | Path | None = None, duo_chat_path: str | Path | None = None):
        self.root = Path(state_dir) if state_dir is not None else default_state_dir()
        self.root.mkdir(parents=True, exist_ok=True)
        self.plan_path = self.root / "plan.json"
        self.events_path = self.root / "events.jsonl"
        self.voice_index_path = self.root / "voice_index.jsonl"
        self.cursors_path = self.root / "cursors.json"
        self.duo_chat_path = Path(duo_chat_path) if duo_chat_path is not None else (self.root / "duo_chat.jsonl")

    # ------------------------------------------------------------ duo banter --

    def post_duo_thought(
        self,
        seat: int,
        persona: str,
        trigger: str,
        text: str,
        stance: str = "balanced",
    ) -> dict[str, Any]:
        """Append a teammate-visible overhead thought into the shared duo banter log."""
        rec = {
            "ts": round(time.time(), 3),
            "seat": int(seat),
            "persona": str(persona or f"Seat{seat}"),
            "trigger": str(trigger),
            "stance": str(stance),
            "text": str(text),
        }
        with _THREAD_LOCK:
            _append_jsonl(self.duo_chat_path, rec)
        return rec

    def read_duo_thoughts(self, exclude_seat: int | None = None, limit: int = 3) -> list[dict[str, Any]]:
        """Read recent duo banter entries (optionally excluding own seat)."""
        with _THREAD_LOCK:
            rows = _read_jsonl(self.duo_chat_path)
        if exclude_seat is not None:
            rows = [r for r in rows if r.get("seat") != int(exclude_seat)]
        return rows[-max(1, int(limit)) :]

    # ----------------------------------------------------------------- plan --

    def read_plan(self) -> dict[str, Any]:
        with _THREAD_LOCK:
            data = _read_json_retry(self.plan_path, None)
            if not isinstance(data, dict):
                return json.loads(json.dumps(DEFAULT_PLAN))
            merged = json.loads(json.dumps(DEFAULT_PLAN))
            merged.update(data)
            if isinstance(data.get("combatTactic"), dict):
                tactic = dict(DEFAULT_PLAN["combatTactic"])
                tactic.update(data["combatTactic"])
                tactic["stance"] = normalize_stance(tactic.get("stance"))
                merged["combatTactic"] = tactic
            return merged

    def write_plan(self, patch: dict[str, Any], source: str = "slow-brain") -> dict[str, Any]:
        with _THREAD_LOCK:
            current = self.read_plan()
            for key, value in patch.items():
                if key == "combatTactic" and isinstance(value, dict):
                    tactic = dict(current.get("combatTactic") or {})
                    tactic.update(value)
                    tactic["stance"] = normalize_stance(tactic.get("stance"))
                    current["combatTactic"] = tactic
                else:
                    current[key] = value
            current["version"] = int(current.get("version") or 0) + 1
            current["updatedAt"] = round(time.time(), 3)
            current["source"] = source
            _atomic_write_json(self.plan_path, current)
            return current

    # -------------------------------------------------------------- cursors --

    def _read_cursors(self) -> dict[str, int]:
        raw = _read_json_retry(self.cursors_path, {})
        if not isinstance(raw, dict):
            return {}
        return {str(k): int(v) for k, v in raw.items() if isinstance(v, (int, float))}

    def _write_cursor(self, key: str, value: int) -> None:
        cursors = self._read_cursors()
        cursors[key] = int(value)
        _atomic_write_json(self.cursors_path, cursors)

    # --------------------------------------------------------------- events --

    def push_event(self, kind: str, summary: str, data: dict[str, Any] | None = None,
                   screenshot: str | None = None, priority: str = "normal") -> dict[str, Any]:
        with _THREAD_LOCK:
            existing = _read_jsonl(self.events_path)
            next_id = (existing[-1].get("id", 0) + 1) if existing else 1
            entry: dict[str, Any] = {
                "id": next_id,
                "ts": round(time.time(), 3),
                "kind": str(kind),
                "priority": str(priority),
                "summary": str(summary),
                "data": data if isinstance(data, dict) else {},
            }
            if screenshot:
                entry["screenshot"] = str(screenshot)
            _append_jsonl(self.events_path, entry)
            return entry

    def read_events(self, consumer: str | None = None, advance: bool = False,
                    limit: int = 50) -> list[dict[str, Any]]:
        with _THREAD_LOCK:
            rows = _read_jsonl(self.events_path)
            if consumer:
                cursor_key = f"events:{consumer}"
                last_id = self._read_cursors().get(cursor_key, 0)
                rows = [r for r in rows if int(r.get("id", 0)) > last_id]
                if advance and rows:
                    self._write_cursor(cursor_key, int(rows[-1]["id"]))
            if limit > 0 and len(rows) > limit:
                rows = rows[-limit:]
            return rows

    # ---------------------------------------------------------------- voice --

    def append_voice_segment(self, wav_path: str | Path, peak_db: float, rms_db: float,
                             duration_sec: float, sample_rate: int = 16000,
                             ts: float | None = None, note: str | None = None) -> dict[str, Any]:
        with _THREAD_LOCK:
            existing = _read_jsonl(self.voice_index_path)
            next_id = (existing[-1].get("id", 0) + 1) if existing else 1
            entry: dict[str, Any] = {
                "id": next_id,
                "ts": round(ts if ts is not None else time.time(), 3),
                "peakDb": round(float(peak_db), 2),
                "rmsDb": round(float(rms_db), 2),
                "durationSec": round(float(duration_sec), 3),
                "sampleRate": int(sample_rate),
                "wavPath": str(Path(wav_path).resolve()),
            }
            if note:
                entry["note"] = str(note)
            _append_jsonl(self.voice_index_path, entry)
            return entry

    def read_voice_segments(self, consumer: str = "fast", advance: bool = False,
                            limit: int = 20) -> list[dict[str, Any]]:
        with _THREAD_LOCK:
            rows = _read_jsonl(self.voice_index_path)
            cursor_key = f"voice:{consumer}"
            last_id = self._read_cursors().get(cursor_key, 0)
            unread = [r for r in rows if int(r.get("id", 0)) > last_id]
            if advance and unread:
                self._write_cursor(cursor_key, int(unread[-1]["id"]))
            if limit > 0 and len(unread) > limit:
                unread = unread[-limit:]
            return unread

    def peek_all_voice(self) -> list[dict[str, Any]]:
        with _THREAD_LOCK:
            return _read_jsonl(self.voice_index_path)
