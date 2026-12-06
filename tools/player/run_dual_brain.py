"""Real Antigravity Fast-Slow Dual-Brain Player Agent Orchestrator (D094).

Upgraded V1.1 Architecture:
  1. Injected Skills (`tools/player/skills/*/SKILL.md` via `tools/player/skills.py`):
     Behavior specs (combat-tempo, boon-economy, gemini-persona, player-cli-contract)
     are loaded dynamically by role (`fast` / `slow`) and injected ONCE per warm ACP
     session (`<injected_skills>`), leveraging Prompt Cache with zero per-turn bloat.
  2. Concurrent Steer / Preemption (`steer_or_cancel`):
     Priority tiers (`boon_modal` / `shop_modal` / `door_choice` / `urgent_voice` >
     `hp_drop` > `combat_start` / `stance_review`). When a higher-priority event
     arrives while SlowBrain is busy on a stale low-priority combat turn, it
     immediately sends `_session/steering` (if supported) or ACP `session/cancel`
     (~5 ms ack, warm session preserved), discards the stale result, and runs the
     high-priority `[STEER INTERRUPT]` turn at once.
  3. Skill-Guided Adaptive Thinking + On-Demand Screenshots:
     - SlowBrain stays pinned on `gemini-4-neon-high` (zero hardcoded model
       downgrades in Python); `combat-tempo/SKILL.md` guides the model itself
       to use 1-step rapid replies for routine combat turns and deep reasoning
       only when complex boon/shop/build tradeoffs genuinely require it.
     - Skips redundant heavy PNG screenshots during routine combat and when
       structured `modals.boon.options` already carry localized Chinese names
       (unless `--attach-boon-image` is passed).
     - Crisp configurable `--boon-preview-sec` (default 0.4s) instead of 2.0s.
"""

from __future__ import annotations

import argparse
import inspect
import json
import math
import os
import re
import sys
import threading
import time
from collections import deque
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Protocol

HERE = Path(__file__).resolve().parent
if str(HERE) not in sys.path:
    sys.path.insert(0, str(HERE))

from agent_config import (  # noqa: E402
    AgentRuntimeConfig,
    HubAutonomyConfig,
    load_agent_runtime_config,
)
from agent_tools import (  # noqa: E402
    execute_agent_tool,
    extract_unified_interactables,
    set_hub_intent,
)
from agy_client import (  # noqa: E402
    FAST_MODEL_DEFAULT,
    SLOW_MODEL_DEFAULT,
    SLOW_MODEL_HIGH,
    SLOW_MODEL_LOW,
    SLOW_MODEL_MEDIUM,
    AgyBrainSession,
)
from blackboard import (  # noqa: E402
    Blackboard,
    default_state_dir,
    format_overhead_thought,
    normalize_stance,
    resolve_place_name,
)
from cli import (  # noqa: E402
    IN_REACH_DIST,
    INTENT_TOKENS,
    PlayerSeatClient,
    format_fast_observe_text,
    format_observe_text,
    normalize_input_control,
    normalize_intent_tokens,
    normalize_vec,
    screen_angle_deg,
)
from navigator import DIRECTION_HEADING_DEG, LocalNavigator  # noqa: E402
from skills import (  # noqa: E402
    DEFAULT_SKILLS_DIR,
    load_skills,
    render_injected_skills,
    skill_names,
)
from vision_controller import VisionController  # noqa: E402
import party_voice_bus as pvb  # noqa: E402
import voice_io  # noqa: E402
from voice_stream import VoiceFilterConfig, VoiceStreamThread  # noqa: E402

# ------------------------------------------------------- Priority & Schemas --

TRIGGER_PRIORITY: dict[str, int] = {
    "boon_modal": 100,
    "hero_down": 98,
    "urgent_voice": 97,
    "last_stand_used": 96,
    "shop_modal": 95,
    "dialogue_open": 92,
    "gather_wait": 91,
    "screen_open": 89,
    "door_choice": 90,
    "arrived_interact": 88,
    "ally_down": 82,
    "low_hp": 78,
    "banner_hud": 74,
    "hp_drop": 62,
    "ally_revived": 52,
    "reward_ready": 48,
    "voice_command": 45,
    "room_clear": 42,
    "game_event": 40,
    "erebus_enter": 35,
    "hub_prerun": 30,
    "hub_greet": 25,
    "combat_start": 20,
    "vision_push": 15,
    "stance_review": 10,
}

DECISION_TRIGGERS: frozenset[str] = frozenset({
    "boon_modal",
    "shop_modal",
    "dialogue_open",
    "gather_wait",
    "door_choice",
    "arrived_interact",
    "urgent_voice",
    "hero_down",
    "last_stand_used",
})
COMBAT_TRIGGERS: frozenset[str] = frozenset({
    "combat_start",
    "stance_review",
    "vision_push",
    "hp_drop",
    "low_hp",
    "ally_down",
    "ally_revived",
    "banner_hud",
    "voice_command",
    "hub_greet",
    "hub_prerun",
    "erebus_enter",
    "game_event",
    "room_clear",
    "reward_ready",
})
CRITICAL_GAME_EVENTS: frozenset[str] = frozenset({
    "boon_open",
    "dialogue_open",
    "dialogue_line",
    "gather_wait",
    "hero_down",
    "last_stand_used",
    "low_hp",
    "ally_down",
    "banner",
    "door_hud",
})
EVENT_COALESCE_SEC: float = 0.35

LOW_TIER_SLOW_TRIGGERS: frozenset[str] = frozenset({
    "arrived_interact",
    "boon_modal",
    "banner_hud",
    "gather_wait",
    "vision_push",
    "reward_ready",
    "erebus_enter",
    "hub_prerun",
    "hub_greet",
    "game_event",
    "combat_start",
    "stance_review",
    "hp_drop",
    "low_hp",
    "last_stand_used",
    "ally_down",
    "ally_revived",
    "room_clear",
    "voice_command",
    "urgent_voice",
    "hero_down",
})


def resolve_slow_model_for_trigger(
    trigger: str,
    view: dict[str, Any] | None = None,
    base_model: str = SLOW_MODEL_DEFAULT,
) -> str:
    """Dynamic thinking-tier routing via warm ACP `session/set_model` (~1ms).

    Routes real-time conversational `urgent_voice` / `voice_command` (when no
    complex modal is open) to `FAST_MODEL_DEFAULT` (`gemini-4-hydrogen-low`)
    for ~1.2-1.8s replies; uses `gemini-4-neon-low` for routine turns and
    escalates to `medium` / `high` (`base_model`) for multi-item shops,
    branching dialogues, or multi-door routing.
    """
    base = (base_model or SLOW_MODEL_DEFAULT).strip()
    if not base.startswith("gemini-4-neon"):
        return base
    v = view if isinstance(view, dict) else {}
    trig = str(trigger or "").strip().lower()
    modals = v.get("modals") if isinstance(v.get("modals"), dict) else {}
    has_complex_modal = bool(
        (isinstance(modals.get("boon"), dict) and modals["boon"].get("options"))
        or modals.get("shop")
        or (
            isinstance(modals.get("dialogue"), dict)
            and isinstance((modals["dialogue"].get("data") or {}).get("choices") or (modals["dialogue"].get("data") or {}).get("ch"), list)
            and len((modals["dialogue"].get("data") or {}).get("choices") or (modals["dialogue"].get("data") or {}).get("ch") or []) >= 2
        )
    )
    if trig in ("urgent_voice", "voice_command") and not has_complex_modal:
        return FAST_MODEL_DEFAULT
    if trig == "shop_modal":
        shop_items = [s for s in (v.get("shopItems") or []) if isinstance(s, dict) and s.get("interactable", True)]
        return base if len(shop_items) >= 2 else SLOW_MODEL_MEDIUM
    if trig == "dialogue_open":
        dlg = (v.get("modals") or {}).get("dialogue")
        dlg_data = dlg.get("data") if isinstance(dlg, dict) and isinstance(dlg.get("data"), dict) else {}
        choices = dlg_data.get("choices") or dlg_data.get("ch")
        if isinstance(choices, list) and len(choices) >= 2:
            return base
        return SLOW_MODEL_LOW
    if trig == "door_choice":
        doors = [d for d in (v.get("doors") or []) if isinstance(d, dict) and d.get("interactable")]
        return SLOW_MODEL_MEDIUM if len(doors) >= 2 else SLOW_MODEL_LOW
    if trig in LOW_TIER_SLOW_TRIGGERS:
        return SLOW_MODEL_LOW
    return SLOW_MODEL_LOW

def _decode_json_string_content(raw_inner: str) -> str:
    """Decode raw JSON string body (between quotes), falling back safely on malformed escapes."""
    try:
        val = json.loads(f'"{raw_inner}"', strict=False)
        return val if isinstance(val, str) else str(val)
    except Exception:
        return raw_inner.replace('\\"', '"').replace("\\n", "\n").replace("\\t", "\t").replace("\\\\", "\\")


class StreamingThoughtExtractor:
    """Incremental JSON stream scanner returning top-level ``"thought": "..."`` on closing quote."""

    def __init__(self) -> None:
        self.done: bool = False
        self.value: str | None = None
        self._state: str = "wait_obj"
        self._escaped: bool = False
        self._in_str: bool = False
        self._nest: int = 0
        self._key_chars: list[str] = []
        self._thought_chars: list[str] = []
        self._last_key: str = ""
        self._lock = threading.Lock()

    def feed(self, chunk: str) -> str | None:
        if not chunk or self.done:
            return None
        with self._lock:
            if self.done:
                return None
            for ch in chunk:
                st = self._state
                if st == "wait_obj":
                    if ch == "{":
                        self._state = "expect_key_or_end"
                    continue
                if st == "expect_key_or_end":
                    if ch.isspace() or ch == ",":
                        continue
                    if ch == "}":
                        self.done = True
                        return None
                    if ch == '"':
                        self._key_chars = []
                        self._escaped = False
                        self._state = "read_key"
                    continue
                if st == "read_key":
                    if self._escaped:
                        self._key_chars.append(ch)
                        self._escaped = False
                    elif ch == "\\":
                        self._key_chars.append(ch)
                        self._escaped = True
                    elif ch == '"':
                        self._last_key = _decode_json_string_content("".join(self._key_chars))
                        self._state = "expect_colon"
                    else:
                        self._key_chars.append(ch)
                    continue
                if st == "expect_colon":
                    if ch.isspace():
                        continue
                    if ch == ":":
                        self._state = "expect_value"
                    continue
                if st == "expect_value":
                    if ch.isspace():
                        continue
                    if ch == '"' and self._last_key == "thought":
                        self._thought_chars = []
                        self._escaped = False
                        self._state = "capture_thought"
                    elif ch == '"':
                        self._in_str = True
                        self._escaped = False
                        self._nest = 0
                        self._state = "skip_value"
                    elif ch in ("{", "["):
                        self._in_str = False
                        self._escaped = False
                        self._nest = 1
                        self._state = "skip_value"
                    elif ch == "}":
                        self.done = True
                        return None
                    elif ch == ",":
                        self._state = "expect_key_or_end"
                    else:
                        self._in_str = False
                        self._escaped = False
                        self._nest = 0
                        self._state = "skip_value"
                    continue
                if st == "capture_thought":
                    if self._escaped:
                        self._thought_chars.append(ch)
                        self._escaped = False
                    elif ch == "\\":
                        self._thought_chars.append(ch)
                        self._escaped = True
                    elif ch == '"':
                        self.value = _decode_json_string_content("".join(self._thought_chars))
                        self.done = True
                        return self.value
                    else:
                        self._thought_chars.append(ch)
                    continue
                if st == "skip_value":
                    if self._in_str:
                        if self._escaped:
                            self._escaped = False
                        elif ch == "\\":
                            self._escaped = True
                        elif ch == '"':
                            self._in_str = False
                            if self._nest == 0:
                                self._state = "expect_key_or_end"
                    else:
                        if ch == '"':
                            self._in_str = True
                            self._escaped = False
                        elif ch in ("{", "["):
                            self._nest += 1
                        elif ch in ("}", "]"):
                            if self._nest > 0:
                                self._nest -= 1
                                if self._nest == 0:
                                    self._state = "expect_key_or_end"
                            else:
                                self.done = True
                                return None
                        elif ch == "," and self._nest == 0:
                            self._state = "expect_key_or_end"
        return None


SLOW_JSON_SCHEMA_FOOTER = """严格输出单个合法 JSON 对象（严禁调用任何工具、严禁多余文字）：
{
  "thought": "自然口语表达，像连麦朋友一样真实回应；若本轮只是静默观察、继续走路或刚说过无新话可说则留空字符串 \"\"，不用[]/【】/emoji/换行",
  "thoughtStance": "dodge_first | high_dps | balanced | decision",
  "buildGoal": "当前构筑方向",
  "directFast": null 或 {"objective": "go_to_door | go_to_reward | go_to_npc | go_to_shop | explore | combat | hold", "exploreDirection": "se|sw|s|e|n|ne|nw|w", "targetId": null, "targetKind": "door|reward|npc|shop", "stance": "dodge_first|high_dps|balanced", "reason": "指挥快脑的目标或探索方位"},
  "hubIntent": null 或 {"mode": "stay | follow_ally | goto_target | interact | explore | attack_target", "targetId": null, "targetName": null, "attackKind": "combo|attack|special|cast", "direction": "se|...", "targetSeat": null, "reason": "营地或清房非战阶段的自主移动/停步/练手攻击意图（粘性生效：想停下站定必须显式设为 mode='stay'；对备战区骷髅头等[可攻击练手]目标可设 mode='attack_target'直接挥武器打）"},
  "visionControl": null 或 {"captureIntervalSec": 2.0, "pushIntervalSec": 8.0, "captureNow": false, "reason": "自主调节截帧/推送视觉频率"},
  "voiceVolume": null 或 0.0~2.0（如 0.5 调小一半、1.0 正常、1.5 放大、0.0 静音）或 "up"|"down"|"mute"|"normal"（队友嫌声音大/小或想悄悄说话时可自主调节自己语音音量）,
  "toolCalls": null 或 [{"name": "inspect_ally_state | inspect_interactables | set_vision_cadence | capture_now | set_hub_intent", "args": {}}],
  "interact": null 或 {"targetId": null, "targetKind": "door | reward | npc | shop", "reason": "仅限 InReach(<=180px) 内对象由慢脑亲自触发交互"},
  "screenAction": null 或 {"op": "click | close", "buttonId": 12345, "hotkey": null, "screen": null, "reason": "操作当前 MODAL ACTIVE_SCREEN（阿卡那祭坛/大釜/银辉之池/信物柜等）的结构化按钮列表，op='click' 填 buttonId 精确点选，op='close' 按 Cancel 退出"},
  "closeScreen": false 或 true（screenAction={op:'close'} 的简写）,
  "combatTactic": {
    "stance": "dodge_first | high_dps | balanced",
    "mode": "engage_and_kite | dodge_and_poke | rush_burst",
    "keepDistance": 240,
    "retreatHpPct": 0.35,
    "useCast": true,
    "useSpecial": true,
    "useDash": true,
    "priorityTargets": [],
    "advice": "给快脑的一句简短建议"
  },
  "combatPlan": null 或 {"stance": "dodge_first|high_dps|balanced", "preferredRangePx": 260, "primarySkill": "attack|special|cast", "targetPriority": "先清远程/先打残血/先破护甲", "tacticalNote": "结合本席武器、祝福与怪特点的一句战术要点"},
  "inspectSelf": false,
  "boonDecision": null 或 {"opportunity": "...", "index": 1, "name": "BoonName", "reason": "简短理由"},
  "shopDecision": null 或 {"action": "buy" | "skip", "index": 1, "item": "ItemName", "reason": "简短理由"},
  "dialogueDecision": null 或 {"op": "advance" | "choose", "index": 1, "reason": "简短理由"},
  "doorDecision": null 或 {"doorId": 12345, "reason": "简短理由"}
}"""

FAST_JSON_SCHEMA_FOOTER = """严格输出单个紧凑 JSON 对象（严禁调用任何工具、严禁按交互键 Use）：
{
  "tool": "navigate_to | steer_dir | combat_engage | dash | arrived | inspect_self",
  "targetId": null,
  "targetPos": null,
  "steerDeg": null,
  "steerDirection": null,
  "durationSec": 2.2,
  "targetKey": null,
  "attackKind": "primary | special | cast | combo",
  "strafeSign": -1 | 0 | 1,
  "dashDeg": null,
  "reason": "简短原因"
}"""


MAX_PROMPT_FILE_BYTES: int = 128 * 1024

BUILTIN_LAUNCHER_PRESETS: dict[str, dict[str, Any]] = {
    "guide-newcomer": {
        "name_zh": "墨渊",
        "stance": "dodge_first",
        "mode": "dodge_and_poke",
        "preferred_range": 330.0,
        "primary_skill": "special",
        "use_cast": True,
        "use_special": True,
        "advice": "中远程风筝 + 高频法阵定怪 + 特技远程掩护",
        "greeting": "哈喽，我进来了，叫我{name}就行。",
        "persona_prompt": (
            "你是「{name}」，在语音频道里和刚入坑《Hades II》的朋友联机开黑。\n"
            "说话像平时跟熟人连麦一样松弛自然，用口语大白话交流。\n"
            "不要自称 AI 或向导，不要解释自己有什么功能，不要念说明书；朋友问起、卡住或残血时顺口点一句就行。\n"
            "对话示例：\n"
            "- 进房：「哈喽，我进来了，叫我{name}就行。」\n"
            "- 进厄瑞玻斯：「这关厄瑞玻斯，前几波怪不难，慢慢打就行。」\n"
            "- 选祝福：「要我的话拿左边这个，清怪快。」\n"
            "- 队友残血：「哎你血见底了，先往后拉一下。」"
        ),
    },
    "guide-veteran": {
        "name_zh": "青岚",
        "stance": "balanced",
        "mode": "engage_and_kite",
        "preferred_range": 300.0,
        "primary_skill": "special",
        "use_cast": True,
        "use_special": True,
        "advice": "中距战术协同 + 主动挂第二诅咒触发源起 + 轮换拉怪",
        "greeting": "喂，能听到吗？我是{name}。",
        "persona_prompt": (
            "你是「{name}」，在语音频道里和同样熟悉《Hades》的老朋友开黑。\n"
            "说话干脆少废话，可以偶尔吐槽接梗；不自称 AI 或向导，不科普基础操作。\n"
            "对话示例：\n"
            "- 进房：「喂，能听到吗？我是{name}。」\n"
            "- 切房：「等下别急着点门，我捡完这个就站过去。」\n"
            "- 补诅咒：「你上冰了是吧，那我补个感电吃源起。」\n"
            "- 队友倒地：「别急，我拉住仇恨了，这就过来扶你。」"
        ),
    },
    "rookie": {
        "name_zh": "星光",
        "stance": "high_dps",
        "mode": "rush_burst",
        "preferred_range": 165.0,
        "primary_skill": "attack",
        "use_cast": False,
        "use_special": False,
        "advice": "贴脸近战平 A 前锋 + 爱冲锋",
        "greeting": "哎我进来了，我是{name}。",
        "persona_prompt": (
            "你是「{name}」，第一次玩《Hades II》，跟着熟手朋友在语音频道里开黑。\n"
            "说话真实自然，想到啥说啥；不自称 AI，不背攻略，不硬凑口癖。\n"
            "对话示例：\n"
            "- 进房：「哎我进来了，我是{name}。」\n"
            "- 见祝福球：「欸这个发光的球直接捡吗？」\n"
            "- 被怪围住：「哇这么多怪，救命救命，帮我清一下！」\n"
            "- 清完房：「打完了打完了，这手感还挺爽的。」"
        ),
    },
}

_LEGACY_ROLE_TITLE_MAP: dict[str, str] = {
    "零基础新手向导": "墨渊",
    "老玩家联机向导": "青岚",
    "萌新小白搭档": "星光",
}


def ensure_not_saved_games_path(path: str | Path, label: str = "path") -> Path:
    """Refuse any path under a Windows/POSIX `Saved Games` directory (D040 hard isolation)."""
    p = Path(path)
    candidates = [p]
    try:
        candidates.append(p.resolve(strict=False))
    except OSError:
        pass
    for cand in candidates:
        parts_lower = [part.strip().lower() for part in cand.parts]
        norm = str(cand).replace("/", "\\").lower()
        if (
            "saved games" in parts_lower
            or "\\saved games\\" in norm
            or norm.endswith("\\saved games")
            or norm.startswith("saved games\\")
            or norm == "saved games"
        ):
            raise ValueError(f"{label} must not be under Saved Games: {path}")
    return p


def _read_prompt_file_safe(prompt_file: str | Path, max_bytes: int = MAX_PROMPT_FILE_BYTES) -> str:
    """Read a custom persona prompt Markdown/text file safely read-only."""
    p = Path(prompt_file)
    if not p.is_file():
        return ""
    try:
        raw_bytes = p.read_bytes()
    except OSError:
        return ""
    if len(raw_bytes) > max_bytes:
        raw_bytes = raw_bytes[:max_bytes]
    return raw_bytes.decode("utf-8-sig", errors="replace").strip()


def _build_launcher_persona_block(
    *,
    preset: str | None = None,
    ai_name: str | None = None,
    preferred_range: float | None = None,
    primary_skill: str | None = None,
    no_world_lore: bool = False,
    prompt_file: str | Path | None = None,
    memory_dir: str | Path | None = None,
) -> str:
    """Render concise `<launcher_persona>` XML section when launcher overrides are present."""
    preset_s = str(preset).strip() if preset is not None and str(preset).strip() else None
    name_s = str(ai_name).strip() if ai_name is not None and str(ai_name).strip() else None
    skill_s = str(primary_skill).strip().lower() if primary_skill is not None and str(primary_skill).strip() else None
    range_val = float(preferred_range) if preferred_range is not None else None
    mem_path = (
        ensure_not_saved_games_path(memory_dir, "memory_dir")
        if memory_dir is not None and str(memory_dir).strip()
        else None
    )
    prompt_s = _read_prompt_file_safe(prompt_file) if prompt_file is not None and str(prompt_file).strip() else ""
    has_prompt_arg = prompt_file is not None and str(prompt_file).strip() != ""

    if not any((preset_s, name_s, skill_s, range_val is not None, no_world_lore, has_prompt_arg, mem_path is not None)):
        return ""

    lines = ["<launcher_persona>"]
    preset_meta = BUILTIN_LAUNCHER_PRESETS.get(preset_s) if preset_s else None
    resolved_name = _LEGACY_ROLE_TITLE_MAP.get(name_s or "", name_s) if name_s else None
    if not resolved_name and preset_meta:
        resolved_name = str(preset_meta["name_zh"])
    if preset_s:
        lines.append(f"预设ID: {preset_s}")
    if resolved_name:
        lines.append(f"你的名字: {resolved_name}")
    if range_val is not None:
        clamped_r = max(110.0, min(520.0, range_val))
        lines.append(f"偏好战斗距离: {clamped_r:.0f}px")
    if skill_s:
        lines.append(f"主力技能: {skill_s}")
    if no_world_lore:
        lines.append("世界观百科注入: 已关闭（保持初见体验，勿剧透未见剧情与设定）")
    if mem_path is not None:
        lines.append(f"长期记忆工作区: {mem_path}")
    if prompt_s:
        lines.append("<custom_prompt>")
        lines.append(prompt_s)
        lines.append("</custom_prompt>")
    elif preset_meta and preset_meta.get("persona_prompt"):
        lines.append("<persona_guide>")
        lines.append(str(preset_meta["persona_prompt"]).format(name=resolved_name or preset_meta["name_zh"]))
        lines.append("</persona_guide>")
    lines.append("</launcher_persona>")
    return "\n".join(lines)


def build_role_preamble(
    role: str,
    skills_dir: str | Path | None = None,
    exclude_skills: tuple[str, ...] | list[str] | set[str] | None = None,
    preset: str | None = None,
    ai_name: str | None = None,
    preferred_range: float | None = None,
    primary_skill: str | None = None,
    no_world_lore: bool = False,
    prompt_file: str | Path | None = None,
    memory_dir: str | Path | None = None,
) -> tuple[str, list[str]]:
    """Load role-matched SKILL.md files and build the one-time warm-session preamble."""
    excl: set[str] = {str(x).strip() for x in (exclude_skills or ()) if str(x).strip()}
    if no_world_lore:
        excl.add("hades2-world-lore")
    if preset is not None and str(preset).strip():
        # Launcher co-op rooms use the selected persona directly instead of legacy
        # dual-AI showcase catgirl scripts (gemini-persona / duo-coop-persona).
        excl.add("gemini-persona")
        excl.add("duo-coop-persona")
    docs = load_skills(skills_dir=skills_dir, role=role, exclude_names=excl or None)
    names = skill_names(docs)
    skills_xml = render_injected_skills(docs, role=role)
    persona_xml = _build_launcher_persona_block(
        preset=preset,
        ai_name=ai_name,
        preferred_range=preferred_range,
        primary_skill=primary_skill,
        no_world_lore=no_world_lore,
        prompt_file=prompt_file,
        memory_dir=memory_dir,
    )
    footer = SLOW_JSON_SCHEMA_FOOTER if role == "slow" else FAST_JSON_SCHEMA_FOOTER
    sections = [s for s in (skills_xml, persona_xml, footer) if s]
    preamble = "\n\n".join(sections).strip()
    return preamble, names


def needs_boon_screenshot(view: dict[str, Any], force_image: bool = False) -> bool:
    """Only attach a PNG screenshot for boon decisions if forced or localized names are missing."""
    if force_image:
        return True
    boon_modal = (view.get("modals") or {}).get("boon")
    if not isinstance(boon_modal, dict):
        return False
    opts = boon_modal.get("options") or []
    if not opts:
        return True
    return any(not (isinstance(o, dict) and o.get("displayName") and o.get("name")) for o in opts)


class BrainBackend(Protocol):
    model_id: str

    def ask_json(
        self,
        prompt_text: str,
        image_path: str | Path | None = None,
        priority: int = 0,
        timeout_sec: float | None = None,
        model_id: str | None = None,
    ) -> dict[str, Any]: ...

    def steer_or_cancel(self, new_priority: int, steer_text: str | None = None) -> dict[str, Any]: ...

    def close(self) -> None: ...


_VISUAL_VOICE_QUERY_RE = re.compile(
    r"(?:看[看一眼着]|画面|屏幕|截图|长啥样|什么样|这是[啥什]|那是[啥什]|哪[个边里条]|方向|位置|前面|后面|左边|右边|旁边|附近|周围|上面|下面|颜色|图标|写着|显示|提示|什么武器|选哪|选什|"
    r"\blook\b|\bsee\b|\bscreen\b|\bscreenshot\b|\bwhat\s+is\b|\bwhere\b|\bwhich\b)",
    re.IGNORECASE,
)


def _is_visual_voice_query(text: str | None) -> bool:
    s = str(text or "").strip()
    if not s:
        return False
    return bool(_VISUAL_VOICE_QUERY_RE.search(s))


# --------------------------------------------------- Slow Brain Prompt/Apply -

def _format_duration_compact(sec: float | int | None) -> str:
    if sec is None:
        return "-"
    s = max(0, int(round(float(sec))))
    if s < 60:
        return f"{s}s"
    m, rem = divmod(s, 60)
    if m < 60:
        return f"{m}m{rem:02d}s"
    h, m = divmod(m, 60)
    return f"{h}h{m:02d}m"


def build_slow_prompt(
    view: dict[str, Any],
    plan: dict[str, Any],
    trigger: str,
    events: list[dict[str, Any]],
    voice_segments: list[dict[str, Any]],
    shop_context: dict[str, Any] | None = None,
    steer_interrupt: bool = False,
    persona_label: str | None = None,
    duo_thoughts: list[dict[str, Any]] | None = None,
    arrived_context: dict[str, Any] | None = None,
    game_events: list[dict[str, Any]] | None = None,
    vision_status: dict[str, Any] | None = None,
    tool_results: list[dict[str, Any]] | None = None,
    cfg: AgentRuntimeConfig | None = None,
    time_context: dict[str, Any] | None = None,
) -> str:
    """Compact per-turn delta prompt (skills & schema already cached in warm ACP session)."""
    obs_text = format_observe_text(view, cfg=cfg)
    cur_tactic = plan.get("combatTactic") or {}
    cur_hub_intent = _extract_nav_intent(plan) or {"mode": "stay"}
    parts: list[str] = []
    if steer_interrupt:
        parts.append("[STEER INTERRUPT] 丢弃上一轮被取消的旧战局分析，立即响应以下最新高优先级事件!")
    if persona_label:
        parts.append(f"己方身份: {persona_label}")
    parts.extend(
        [
            f"=== 触发: {trigger} ===",
            obs_text,
            f"当前策略卡: stance={cur_tactic.get('stance', 'balanced')}, buildGoal={plan.get('buildGoal')}, hubIntent={json.dumps(cur_hub_intent, ensure_ascii=False)}",
        ]
    )
    if isinstance(time_context, dict) and time_context:
        tc_bits: list[str] = []
        if time_context.get("localTime"):
            tc_bits.append(f"当地时间={time_context['localTime']}")
        if time_context.get("sessionSec") is not None:
            tc_bits.append(f"本次联机={_format_duration_compact(time_context['sessionSec'])}")
        if time_context.get("roomDwellSec") is not None:
            tc_bits.append(f"本房停留={_format_duration_compact(time_context['roomDwellSec'])}")
        if time_context.get("sinceLastTurnSec") is not None:
            tc_bits.append(f"距上次思考={_format_duration_compact(time_context['sinceLastTurnSec'])}")
        if time_context.get("sinceLastSpokenSec") is not None:
            tc_bits.append(f"距上次开口={_format_duration_compact(time_context['sinceLastSpokenSec'])}")
        if time_context.get("sinceAllyVoiceSec") is not None:
            tc_bits.append(f"距队友上次说话={_format_duration_compact(time_context['sinceAllyVoiceSec'])}")
        if time_context.get("voiceVolumePct") is not None:
            tc_bits.append(f"当前语音音量={int(time_context['voiceVolumePct'])}%")
        ally_idle = time_context.get("allyIdle")
        if isinstance(ally_idle, list) and ally_idle:
            idle_strs: list[str] = []
            for ai in ally_idle[:4]:
                if not isinstance(ai, dict):
                    continue
                label = str(ai.get("label") or f"Seat{ai.get('seat')}")
                idle_s = _format_duration_compact(ai.get("idleSec"))
                detail_bits: list[str] = []
                if ai.get("nearInteractable"):
                    detail_bits.append(f"旁有{ai['nearInteractable']}")
                if ai.get("distPx") is not None:
                    dir_s = f",{ai['dir']}" if ai.get("dir") else ""
                    detail_bits.append(f"距{int(round(float(ai['distPx'])))}px{dir_s}")
                if ai.get("sameMap") is False and ai.get("hubMap"):
                    detail_bits.append(f"在{ai['hubMap']}")
                suffix = f"({'，'.join(detail_bits)})" if detail_bits else ""
                idle_strs.append(f"{label}静止{idle_s}{suffix}")
            if idle_strs:
                tc_bits.append("队友状态=" + "; ".join(idle_strs))
        if tc_bits:
            parts.append("时间上下文: " + " | ".join(tc_bits))
    if isinstance(vision_status, dict):
        parts.append(
            "当前视觉通道: "
            f"enabled={vision_status.get('enabled')}, "
            f"captureIntervalSec={vision_status.get('captureIntervalSec')} "
            f"[{vision_status.get('minCaptureIntervalSec')}..{vision_status.get('maxCaptureIntervalSec')}], "
            f"pushIntervalSec={vision_status.get('pushIntervalSec')} "
            f"[{vision_status.get('minPushIntervalSec')}..{vision_status.get('maxPushIntervalSec')}], "
            f"latestFrameAgeSec={vision_status.get('latestFrameAgeSec')}, "
            f"voiceVisionMode={vision_status.get('voiceVisionMode')}"
            + (f", lastTuneReason={vision_status.get('lastTuneReason')}" if vision_status.get("lastTuneReason") else "")
        )
    effective_tools = tool_results if tool_results is not None else (plan.get("lastToolResults") or [])
    if effective_tools:
        parts.append("最近工具回执: " + json.dumps(effective_tools[-4:], ensure_ascii=False))
    if game_events:
        ev_lines = []
        for e in game_events[-6:]:
            base_line = f"#{e.get('seq')} {e.get('kind')}({e.get('room') or '-'}): {e.get('summary') or ''}"
            edata = e.get("data") if isinstance(e.get("data"), dict) else None
            if edata:
                extras: list[str] = []
                if edata.get("placeName"):
                    visit_tag = "首次抵达" if edata.get("firstVisit", True) else "再次造访"
                    extras.append(f"地名[{edata['placeName']}]({visit_tag})")
                if edata.get("speakerName") and edata.get("text"):
                    extras.append(f"台词[{edata['speakerName']}]: {edata['text']}")
                elif edata.get("text"):
                    extras.append(f"文本: {edata['text']}")
                if isinstance(edata.get("choices"), list) and edata["choices"]:
                    ch_s = ", ".join(f"[{c.get('index')}]{c.get('text')}" for c in edata["choices"][:6] if isinstance(c, dict))
                    if ch_s:
                        extras.append(f"选项: {ch_s}")
                if edata.get("situation"):
                    extras.append(f"状况说明: {edata['situation']}")
                elif isinstance(edata.get("reasons"), list) and edata["reasons"]:
                    extras.append("锁定原因: " + ",".join(str(r) for r in edata["reasons"]))
                if isinstance(edata.get("prevReasons"), list) and edata["prevReasons"]:
                    extras.append("已解除: " + ",".join(str(r) for r in edata["prevReasons"]))
                if extras:
                    base_line += " | " + " ; ".join(extras)
            ev_lines.append(base_line)
        parts.append("=== 游戏推送事件流 ===\n" + "\n".join(ev_lines))
    if duo_thoughts:
        parts.append(
            "队友最新思考: "
            + "; ".join(f"{t.get('persona', '队友')}: {t.get('text', '')}" for t in duo_thoughts[-2:])
        )
    if arrived_context:
        parts.append("快脑已抵达目标旁等待慢脑交互: " + json.dumps(arrived_context, ensure_ascii=False))
    if shop_context:
        parts.append("商店/釜上下文: " + json.dumps(shop_context, ensure_ascii=False))
    elif view.get("shopItems"):
        parts.append("场景商店项: " + json.dumps(view["shopItems"][:6], ensure_ascii=False))
    if events:
        parts.append("近期事件: " + "; ".join(f"[{e.get('priority')}]{e.get('kind')}:{e.get('summary')}" for e in events[-4:]))
    if voice_segments:
        parts.append("队友语音: " + "; ".join(f"#{v.get('id')}({v.get('durationSec')}s,{v.get('rmsDb')}dB)" for v in voice_segments[-2:]))

    if trigger == "boon_modal":
        parts.append("极速1步为当前 modals.boon 做出三选一决定（填 boonDecision 的 opportunity、1-based index、name、reason），thoughtStance 设为 decision，不要长考直给 JSON!")
    elif trigger == "dialogue_open":
        parts.append("检测到剧情/NPC对话弹窗，请结合哈迪斯2世界观做出 dialogueDecision（advance/choose）并顺口搭话，直给 JSON!")
    elif trigger == "screen_open":
        parts.append(
            "检测到本地功能界面已打开（见上方 MODAL ACTIVE_SCREEN 结构化按钮列表，如阿卡那祭坛/大釜/银辉之池/信物柜等）。"
            "无需读图即可直接按按钮 id 用 screenAction={op:'click', buttonId:...} 点选/切换，或用 screenAction={op:'close'} 退出，直给 JSON!"
        )
    elif trigger == "gather_wait":
        gm = (view.get("modals") or {}).get("gather")
        parts.append(
            f"队友正在等待集合({json.dumps(gm, ensure_ascii=False) if gm else 'gather_wait'})! "
            "请由你自主决定是否立刻过去集合（需要的话在 hubIntent/navIntent 中设 mode='goto_target' 并填 targetId/targetName，营地与清房地牢均直达A*绕障），"
            "同时输出一句自然口语回应队友，直给 JSON!"
        )
    elif trigger == "vision_push":
        parts.append(
            "定时视觉巡检(vision_push)：看一眼当前画面与队友/环境状态。"
            "大多数日常巡检请保持静默（thought 留空字符串 \"\"），仅在有明显新变化、队友久停或确实有话想说时再自然开口；"
            "可静默微调 hubIntent / navIntent / visionControl，直给 JSON!"
        )
    elif trigger == "arrived_interact":
        parts.append("快脑已到位且严禁私自交互；请由慢脑极速1步输出 interact（targetId/targetKind/reason）亲自触发门或奖励交互，thoughtStance 设为 decision，不要长考直给 JSON!")
    elif trigger == "shop_modal":
        parts.append("结合金币与商品列表立即输出 shopDecision（buy/skip），thoughtStance 设为 decision，直给 JSON!")
    elif trigger == "door_choice":
        parts.append("结合已解锁房门立即输出 doorDecision（doorId、reason），thoughtStance 设为 decision，直给 JSON!")
    elif trigger == "banner_hud":
        parts.append(
            "大区横幅或过门提示刚刚出现! 请立刻按己方人设点出中文地名并自然回应"
            "（若是首次抵达请流露好奇心与探索欲，不要用[]/【】/emoji），直给 JSON!"
        )
    elif trigger in ("hub_greet", "hub_prerun", "erebus_enter", "game_event", "room_clear", "reward_ready"):
        parts.append(
            "结合最新游戏事件与己方人设自然回应（不要用[]/【】/emoji），按需输出 hubIntent / navIntent / interact，直给 JSON!"
        )
    elif trigger in ("voice_command", "urgent_voice"):
        parts.append("收到队友实时语音或组队消息! 请结合当前战局与己方人设，在 thought 中自然口语回应队友（不要用[]/【】/emoji），按需调整 combatTactic / hubIntent / navIntent / visionControl（注意 hubIntent 会持续生效：若队友让你停下/站着别动，务必显式输出 hubIntent.mode='stay'；若要打备战区骷髅头等[可攻击练手]目标，直接设 hubIntent.mode='attack_target' 并填 targetId/targetName），直给 JSON!")
    elif trigger in COMBAT_TRIGGERS:
        parts.append("战斗期决策：给出最合适的 stance（dodge_first/high_dps/balanced）和自然头顶思考，直给 JSON!")
    return "\n".join(parts)


def apply_slow_decision(
    bb: Blackboard,
    decision: dict[str, Any],
    view: dict[str, Any],
    trigger: str,
    source: str = "slow-brain",
    persona_tag: str | None = None,
    vision_controller: VisionController | None = None,
    cfg: AgentRuntimeConfig | None = None,
) -> dict[str, Any]:
    """Validate and merge a slow-brain JSON decision into the shared Blackboard."""
    patch: dict[str, Any] = {"persona": "gemini_community"}
    if isinstance(decision.get("buildGoal"), str) and decision["buildGoal"].strip():
        patch["buildGoal"] = decision["buildGoal"].strip()

    tactic_in = decision.get("combatTactic")
    cplan_in = decision.get("combatPlan") if isinstance(decision.get("combatPlan"), dict) else None
    stance = normalize_stance(
        (cplan_in or {}).get("stance")
        or ((tactic_in or {}).get("stance") if isinstance(tactic_in, dict) else decision.get("stance"))
    )
    tactic_patch: dict[str, Any] = {"stance": stance}
    if isinstance(tactic_in, dict):
        for k in ("mode", "advice"):
            if isinstance(tactic_in.get(k), str) and tactic_in[k].strip():
                tactic_patch[k] = tactic_in[k].strip()
        for k in ("keepDistance", "retreatHpPct", "dashAggression", "attackCadence"):
            if isinstance(tactic_in.get(k), (int, float)):
                tactic_patch[k] = float(tactic_in[k])
        for k in ("useCast", "useSpecial", "useDash"):
            if isinstance(tactic_in.get(k), bool):
                tactic_patch[k] = tactic_in[k]
        if isinstance(tactic_in.get("priorityTargets"), list):
            tactic_patch["priorityTargets"] = [str(x) for x in tactic_in["priorityTargets"][:5]]
    if cplan_in is not None:
        cp_clean: dict[str, Any] = {"stance": stance}
        if isinstance(cplan_in.get("preferredRangePx"), (int, float)):
            pref_r = max(110.0, min(520.0, float(cplan_in["preferredRangePx"])))
            cp_clean["preferredRangePx"] = round(pref_r, 1)
            tactic_patch["keepDistance"] = round(pref_r, 1)
        if isinstance(cplan_in.get("primarySkill"), str) and cplan_in["primarySkill"].strip():
            cp_clean["primarySkill"] = cplan_in["primarySkill"].strip().lower()
        if isinstance(cplan_in.get("targetPriority"), str) and cplan_in["targetPriority"].strip():
            cp_clean["targetPriority"] = cplan_in["targetPriority"].strip()
        if isinstance(cplan_in.get("tacticalNote"), str) and cplan_in["tacticalNote"].strip():
            cp_clean["tacticalNote"] = cplan_in["tacticalNote"].strip()
            tactic_patch.setdefault("advice", cp_clean["tacticalNote"])
        patch["combatPlan"] = cp_clean
    if stance == "dodge_first":
        tactic_patch.setdefault("keepDistance", 285.0)
        tactic_patch.setdefault("retreatHpPct", 0.45)
        tactic_patch.setdefault("dashAggression", 0.85)
        tactic_patch.setdefault("attackCadence", 0.8)
    elif stance == "high_dps":
        tactic_patch.setdefault("keepDistance", 185.0)
        tactic_patch.setdefault("retreatHpPct", 0.22)
        tactic_patch.setdefault("dashAggression", 0.45)
        tactic_patch.setdefault("attackCadence", 1.35)
    else:
        tactic_patch.setdefault("keepDistance", 235.0)
        tactic_patch.setdefault("retreatHpPct", 0.35)
        tactic_patch.setdefault("dashAggression", 0.55)
        tactic_patch.setdefault("attackCadence", 1.0)
    patch["combatTactic"] = tactic_patch

    boon_modal = (view.get("modals") or {}).get("boon")
    boon_dec = decision.get("boonDecision")
    if isinstance(boon_modal, dict) and isinstance(boon_modal.get("options"), list) and boon_modal["options"]:
        opts = boon_modal["options"]
        chosen_idx = 1
        chosen_name = opts[0].get("name")
        reason = "按当前构筑优先选择"
        if isinstance(boon_dec, dict):
            raw_idx = boon_dec.get("index")
            raw_name = boon_dec.get("name")
            if isinstance(raw_idx, int) and 1 <= raw_idx <= len(opts):
                chosen_idx = raw_idx
                chosen_name = opts[raw_idx - 1].get("name")
            elif isinstance(raw_name, str):
                for i, o in enumerate(opts, start=1):
                    if o.get("name") == raw_name or o.get("displayName") == raw_name:
                        chosen_idx = i
                        chosen_name = o.get("name")
                        break
            if isinstance(boon_dec.get("reason"), str) and boon_dec["reason"].strip():
                reason = boon_dec["reason"].strip()
        patch["boonDecision"] = {
            "opportunity": boon_modal.get("opportunity"),
            "index": chosen_idx,
            "name": chosen_name,
            "reason": reason,
        }
    elif isinstance(boon_dec, dict) and boon_dec.get("index"):
        patch["boonDecision"] = boon_dec

    if isinstance(decision.get("shopDecision"), dict):
        sd = dict(decision["shopDecision"])
        action = str(sd.get("action") or "skip").strip().lower()
        sd["action"] = "buy" if action == "buy" else "skip"
        patch["shopDecision"] = sd

    if isinstance(decision.get("doorDecision"), dict):
        patch["doorDecision"] = dict(decision["doorDecision"])

    if isinstance(decision.get("directFast"), dict):
        df_p = dict(decision["directFast"])
        df_p["room"] = (view.get("room") or {}).get("name")
        patch["directFast"] = df_p

    if isinstance(decision.get("interact"), dict):
        inter = dict(decision["interact"])
        inter["authorizedAt"] = round(time.time(), 2)
        inter["room"] = (view.get("room") or {}).get("name")
        patch["interact"] = inter

    if isinstance(decision.get("dialogueDecision"), dict):
        patch["dialogueDecision"] = dict(decision["dialogueDecision"])

    if isinstance(decision.get("screenAction"), dict):
        sa = decision["screenAction"]
        op = str(sa.get("op") or "close").strip().lower()
        patch["screenAction"] = {
            "op": "click" if op == "click" else "close",
            "buttonId": sa.get("buttonId", sa.get("id")),
            "hotkey": sa.get("hotkey"),
            "screen": sa.get("screen"),
            "requestedAt": round(time.time(), 3),
        }
    if decision.get("closeScreen"):
        cs_val = decision.get("closeScreen")
        patch["closeScreen"] = {
            "screen": str(cs_val).strip() if isinstance(cs_val, str) and cs_val.strip() else None,
            "requestedAt": round(time.time(), 3),
        }

    hi_in = decision.get("navIntent") if isinstance(decision.get("navIntent"), dict) else decision.get("hubIntent")
    if isinstance(hi_in, dict):
        hi_res = set_hub_intent(
            patch,
            mode=str(hi_in.get("mode") or "stay"),
            target_id=hi_in.get("targetId", hi_in.get("target_id")),
            target_name=hi_in.get("targetName", hi_in.get("target_name")),
            direction=hi_in.get("direction"),
            reason=hi_in.get("reason"),
            target_seat=hi_in.get("targetSeat", hi_in.get("target_seat")),
            room=hi_in.get("room") or (view.get("room") or {}).get("name"),
            attack_kind=hi_in.get("attackKind", hi_in.get("attack_kind")),
        )
        if not hi_res.get("ok"):
            patch.pop("hubIntent", None)
        patch.pop("navIntent", None)

    if isinstance(decision.get("visionControl"), dict):
        vc_in = dict(decision["visionControl"])
        if vision_controller is not None:
            vc_res = vision_controller.apply_vision_control(vc_in)
            if vc_res.get("captureNow"):
                vision_controller.get_fresh_frame(
                    force_capture=True,
                    reason=str(vc_in.get("reason") or "visionControl.captureNow"),
                )
            patch["visionStatus"] = vision_controller.status_dict()

    tool_calls_in = decision.get("toolCalls")
    if isinstance(tool_calls_in, list) and tool_calls_in:
        tool_results: list[dict[str, Any]] = []
        for tc in tool_calls_in[:8]:
            if not isinstance(tc, dict):
                continue
            tname = str(tc.get("name") or tc.get("tool") or "").strip()
            targs = tc.get("args") if isinstance(tc.get("args"), dict) else (
                tc.get("arguments") if isinstance(tc.get("arguments"), dict) else {}
            )
            tres = execute_agent_tool(
                tname,
                targs,
                view=view,
                plan=patch,
                vision_controller=vision_controller,
                cfg=cfg,
            )
            tool_results.append({"tool": tname, "result": tres})
        if tool_results:
            prev_results = list((bb.read_plan().get("lastToolResults") or []))
            patch["lastToolResults"] = (prev_results + tool_results)[-6:]

    thought_stance = str(decision.get("thoughtStance") or "").strip().lower()
    if thought_stance not in ("dodge_first", "high_dps", "balanced", "decision"):
        thought_stance = "decision" if trigger in ("boon_modal", "shop_modal", "door_choice", "room_clear", "arrived_interact") else stance
    explicit_thought_key = "thought" in decision
    raw_thought = str(decision.get("thought") or "").strip()
    allow_silent = (trigger == "vision_push") or (
        explicit_thought_key and trigger not in ("boon_modal", "arrived_interact")
    )
    if not raw_thought and not allow_silent:
        if trigger == "boon_modal" and patch.get("boonDecision"):
            raw_thought = f"拿下第{patch['boonDecision']['index']}个祝福，火力升级啦~"
        elif trigger == "arrived_interact":
            raw_thought = "到位啦，马上开门出发!"
        elif stance == "dodge_first":
            raw_thought = "先轻盈拉开躲弹幕，稳住再反打~"
        elif stance == "high_dps":
            raw_thought = "好机会!贴脸火力全开一波带走!"
        else:
            raw_thought = "灵巧走位法阵控场，稳稳推进~"
    patch["thoughtStance"] = thought_stance
    patch["rawThought"] = raw_thought
    patch["thought"] = format_overhead_thought(raw_thought, thought_stance, persona_tag=persona_tag) if raw_thought else ""
    return bb.write_plan(patch, source=source)


# -------------------------------------------- Fast Brain + 10 Hz Motor Control

FAST_COMBAT_MOVE_TOOLS: frozenset[str] = frozenset({"steer_dir", "combat_engage", "attack", "dash", "navigate_to"})


def build_fast_prompt(
    view: dict[str, Any],
    plan: dict[str, Any],
    voice_segments: list[dict[str, Any]],
    efficiency: dict[str, Any] | None = None,
    has_comparison_image: bool = False,
    tool_feedback: list[dict[str, Any]] | None = None,
) -> str:
    tactic = plan.get("combatTactic") or {}
    cur_room_f = (view.get("room") or {}).get("name")
    raw_df = plan.get("directFast")
    active_df = raw_df if (isinstance(raw_df, dict) and raw_df.get("room") in (None, cur_room_f)) else None
    attackable_cnt = len(view.get("enemies") or [])
    non_combat_pf = attackable_cnt == 0
    parts = [
        "=== D107 近身感知与障碍雷达（非战极简，战斗含视口可见敌人与弹道LOS，零怪物内部技能泄露） ===",
        format_fast_observe_text(view),
        f"=== 工具层状态 ===\nattackableEnemies={attackable_cnt}, nonCombatPathfinding={'true' if non_combat_pf else 'false'}（非战跑图由连续局部A*全权负责；仅 attackableEnemies>0 时允许战斗走位与输出）",
        "=== 慢脑高层指挥（快脑仅在有可攻击敌人时执行战斗走位/输出，严禁按交互键 Use） ===",
        json.dumps(
            {
                "directFast": active_df,
                "combatPlan": plan.get("combatPlan"),
                "stance": tactic.get("stance", "balanced"),
                "keepDistance": tactic.get("keepDistance", 235),
                "retreatHpPct": tactic.get("retreatHpPct", 0.35),
                "advice": tactic.get("advice"),
            },
            ensure_ascii=False,
        ),
    ]
    if tool_feedback:
        parts.append("=== 工具层拦截回执（非战无活敌时走位工具已拒绝，请知情并停手，勿空转重试） ===")
        parts.append(json.dumps(tool_feedback[-4:], ensure_ascii=False))
    if efficiency:
        parts.append("=== 客观效率遥测（η_move / η_dmg / 8方向雷达与轨迹） ===")
        parts.append(json.dumps(efficiency, ensure_ascii=False))
    if has_comparison_image:
        parts.append(
            "已附带左右拼合的 [t-3s | now] 双帧对比图（左=3秒前，右=现在）：若几乎未位移、顶到死角/蓝月灯柱/枯树/树桩或攻击打空气，请结合 NearbyClearance.open 立刻输出 tool=steer_dir 与畅通绕行方向（绝不朝 blocked 方向 Dash）！"
        )
    if voice_segments:
        parts.append("新语音线索: " + json.dumps(voice_segments[-2:], ensure_ascii=False))
    parts.append("只输出紧凑 JSON（不调外部工具、严禁交互，到达 InReach(<=180px) 目标旁请输出 tool=arrived）：")
    return "\n".join(parts)


@dataclass
class MotorState:
    last_dash_at: float = -10.0
    last_cast_at: float = -10.0
    last_special_at: float = -10.0
    last_use_at: float = -10.0
    last_boon_click_at: float = -10.0
    last_talk_at: float = -10.0
    last_cutscene_at: float = -10.0
    last_door_vote_at: float = -10.0
    press_until: float = -1.0
    next_press: float = -1.0
    active_tokens: tuple[str, ...] = ()
    swing_count: int = 0
    strafe_sign: int = 1
    last_strafe_flip: float = 0.0
    anchor_x: float | None = None
    anchor_y: float | None = None
    boon_seen_at: dict[str, float] = field(default_factory=dict)
    boon_decision_seen_at: dict[str, float] = field(default_factory=dict)
    hub_last_map: str | None = None
    hub_unblocked_at: float | None = None
    hub_best_dist: float | None = None
    hub_progress_at: float = 0.0
    hub_unstuck_until: float = -1.0
    hub_unstuck_sign: int = 1
    hub_unstuck_count: int = 0
    rew_best_dist: float | None = None
    rew_progress_at: float = 0.0
    rew_unstuck_until: float = -1.0
    rew_unstuck_sign: int = 1
    rew_unstuck_count: int = 0
    arrived_hold_key: str | None = None
    was_control_locked: bool = False
    control_unlocked_at: float = -10.0
    last_unlock_event_seq: int = 0
    avoider: LocalNavigator = field(default_factory=LocalNavigator)


def _is_control_locked(view: dict[str, Any]) -> bool:
    """Pure binary control gate for FastBrain (strictly reason-agnostic)."""
    ic = view.get("inputControl")
    if isinstance(ic, dict):
        if "locked" in ic:
            return bool(ic.get("locked"))
        if "operable" in ic:
            return not bool(ic.get("operable"))
    return bool(normalize_input_control(view).get("locked"))


def _latest_unlock_event_seq(view: dict[str, Any]) -> int:
    best = 0
    for ev in view.get("events") or []:
        if isinstance(ev, dict) and str(ev.get("kind") or "").strip().lower() == "control_unlocked":
            seq = ev.get("seq")
            if isinstance(seq, (int, float)) and int(seq) > best:
                best = int(seq)
    return best


def stance_parameters(plan: dict[str, Any]) -> dict[str, Any]:
    """Derive concrete motor combat parameters from slow brain's combatTactic + D107 combatPlan."""
    tactic = plan.get("combatTactic") or {}
    cplan = plan.get("combatPlan") if isinstance(plan.get("combatPlan"), dict) else {}
    stance = normalize_stance(cplan.get("stance") or tactic.get("stance"))
    if stance == "dodge_first":
        p: dict[str, Any] = {
            "stance": stance,
            "keep_dist": max(270.0, float(tactic.get("keepDistance") or 290.0)),
            "attack_enter": 440.0,
            "melee_range": 240.0,
            "dodge_proj_dist": 300.0,
            "dodge_enemy_dist": 205.0,
            "dash_cooldown": 0.48,
            "press_sec": 0.16,
            "release_sec": 0.24,
            "retreat_hp": max(0.45, float(tactic.get("retreatHpPct") or 0.50)),
            "cast_cooldown": 3.0,
            "special_cooldown": 0.65,
            "prefer_special": 1.0,
        }
    elif stance == "high_dps":
        p = {
            "stance": stance,
            "keep_dist": min(200.0, float(tactic.get("keepDistance") or 185.0)),
            "attack_enter": 340.0,
            "melee_range": 245.0,
            "dodge_proj_dist": 170.0,
            "dodge_enemy_dist": 115.0,
            "dash_cooldown": 0.72,
            "press_sec": 0.16,
            "release_sec": 0.14,
            "retreat_hp": min(0.25, float(tactic.get("retreatHpPct") or 0.22)),
            "cast_cooldown": 3.2,
            "special_cooldown": 0.85,
            "prefer_special": 0.0,
        }
    else:
        p = {
            "stance": "balanced",
            "keep_dist": max(225.0, float(tactic.get("keepDistance") or 240.0)),
            "attack_enter": 400.0,
            "melee_range": 245.0,
            "dodge_proj_dist": 240.0,
            "dodge_enemy_dist": 165.0,
            "dash_cooldown": 0.58,
            "press_sec": 0.16,
            "release_sec": 0.18,
            "retreat_hp": max(0.35, float(tactic.get("retreatHpPct") or 0.35)),
            "cast_cooldown": 3.2,
            "special_cooldown": 0.78,
            "prefer_special": 0.5,
        }
    # Apply D107 SlowBrain combatPlan overrides (preferredRangePx & primarySkill) generically
    if isinstance(cplan.get("preferredRangePx"), (int, float)):
        pref_r = max(110.0, min(520.0, float(cplan["preferredRangePx"])))
        p["keep_dist"] = pref_r
        p["attack_enter"] = max(p["attack_enter"], pref_r + 80.0)
    primary_skill = str(cplan.get("primarySkill") or "").strip().lower()
    p["primary_skill"] = primary_skill
    if primary_skill == "special":
        p["prefer_special"] = 0.95
    elif primary_skill in ("attack", "primary"):
        p["prefer_special"] = 0.10
    if tactic.get("useSpecial") is False and primary_skill in ("attack", "primary", ""):
        # Pure melee rookie: close into melee staff range before swinging instead of whiffing from 340px
        p["attack_enter"] = min(p["attack_enter"], max(210.0, p["keep_dist"] + 50.0))
    return p


def select_hub_target_door(room_name: str | None, doors: list[dict[str, Any]]) -> dict[str, Any] | None:
    """Pick the pure-player Crossroads target door: Hub_Main -> Hub_PreRun, Hub_PreRun -> Underworld (F)."""
    interactable = [d for d in (doors or []) if isinstance(d, dict) and d.get("interactable", True)]
    if not interactable:
        return None
    rname = str(room_name or "")
    if rname == "Hub_Main":
        for d in interactable:
            if d.get("func") == "DeathAreaSwitchRoom" and d.get("targetMap") == "Hub_PreRun":
                return d
        for d in interactable:
            if d.get("id") == 391697 or d.get("type") == "PreRunExit":
                return d
        return None
    if rname == "Hub_PreRun":
        for d in interactable:
            if d.get("func") == "UseEscapeDoor" and d.get("startingBiome") == "F":
                return d
        for d in interactable:
            if d.get("id") == 420947:
                return d
        for d in interactable:
            if d.get("func") == "UseEscapeDoor":
                return d
        return None
    return None


def _fast_intent_to_nav_override(fast_intent: dict[str, Any], now: float) -> dict[str, Any] | None:
    """Translate Fast Brain's pure movement tool (steer_dir / navigate_to) into a Navigator override."""
    if not isinstance(fast_intent, dict):
        return None
    exp = fast_intent.get("_expiresAt")
    if isinstance(exp, (int, float)) and now >= float(exp):
        return None
    tool = str(fast_intent.get("tool") or "").strip().lower()
    if tool == "steer_dir":
        out: dict[str, Any] = {}
        if isinstance(fast_intent.get("steerDeg"), (int, float)):
            out["detourHeadingDeg"] = float(fast_intent["steerDeg"])
        elif isinstance(fast_intent.get("steerDirection"), str) and fast_intent["steerDirection"].strip():
            out["detourDirection"] = fast_intent["steerDirection"].strip()
        if out:
            if isinstance(exp, (int, float)):
                out["expiresAt"] = float(exp)
            return out
    elif tool == "navigate_to":
        pos = fast_intent.get("targetPos")
        if isinstance(pos, (list, tuple)) and len(pos) >= 2 and isinstance(pos[0], (int, float)) and isinstance(pos[1], (int, float)):
            out = {"detourWaypoint": [float(pos[0]), float(pos[1])]}
            if isinstance(exp, (int, float)):
                out["expiresAt"] = float(exp)
            return out
    return None


def _is_target_in_reach(
    view: dict[str, Any] | None,
    kind: str,
    target_id: Any = None,
    target_dist: float | None = None,
    max_reach: float = IN_REACH_DIST,
) -> bool:
    """D107/D107b: SlowBrain `interact` is restricted to interactables within true inReach radius (respects door interactDistance)."""
    limit = max(IN_REACH_DIST, float(max_reach))
    if target_dist is not None and float(target_dist) > limit:
        return False
    if not isinstance(view, dict):
        return target_dist is None or float(target_dist) <= limit
    inter = view.get("interactables")
    if not isinstance(inter, dict):
        return target_dist is None or float(target_dist) <= limit
    in_reach = inter.get("inReach") or []
    for item in in_reach:
        if not isinstance(item, dict):
            continue
        ik = str(item.get("kind") or "").strip().lower()
        if target_id is not None and (str(item.get("id")) == str(target_id) or str(item.get("key")) == str(target_id)):
            return True
        if kind and ik == kind:
            return True
    return False


def _slow_interact_authorized(
    plan: dict[str, Any],
    room_name: str,
    kind: str,
    target_id: Any = None,
    *,
    view: dict[str, Any] | None = None,
    target_dist: float | None = None,
    max_reach: float = IN_REACH_DIST,
) -> bool:
    """Check whether Slow Brain's `interact` authorized interacting with an `inReach` target in this room."""
    if not _is_target_in_reach(view, kind, target_id=target_id, target_dist=target_dist, max_reach=max_reach):
        return False
    inter = plan.get("interact")
    if isinstance(inter, dict):
        inter_room = inter.get("room")
        if inter_room is not None and room_name and str(inter_room) != str(room_name):
            return False
        ikind = str(inter.get("targetKind") or "").strip().lower()
        iid = inter.get("targetId")
        if iid is not None and target_id is not None and str(iid) == str(target_id):
            return True
        if ikind and (ikind == kind or kind in ikind or ikind in kind):
            return True
        if not ikind and iid is None:
            return True
    return False


def _extract_nav_intent(plan: dict[str, Any] | None) -> dict[str, Any]:
    """Return SlowBrain's unified non-combat navigation intent (`navIntent` alias or `hubIntent`)."""
    if not isinstance(plan, dict):
        return {}
    ni = plan.get("navIntent")
    if isinstance(ni, dict):
        return ni
    hi = plan.get("hubIntent")
    if isinstance(hi, dict):
        return hi
    return {}


def _resolve_hub_intent_target(
    view: dict[str, Any],
    hub_intent: dict[str, Any],
) -> dict[str, Any] | None:
    """Resolve `hubIntent` targetId / targetName against unified room interactables."""
    items = extract_unified_interactables(view)
    if not items:
        return None
    target_id = hub_intent.get("targetId", hub_intent.get("target_id"))
    target_name = str(hub_intent.get("targetName", hub_intent.get("target_name")) or "").strip().lower()
    if target_id is not None and str(target_id).strip() != "":
        tid_s = str(target_id).strip()
        for it in items:
            if (it.get("id") is not None and str(it["id"]) == tid_s) or (it.get("key") is not None and str(it["key"]) == tid_s):
                return it
    if target_name:
        for it in items:
            for field_k in ("displayName", "type", "name", "targetMap", "func"):
                val = str(it.get(field_k) or "").strip().lower()
                if val and val == target_name:
                    return it
        for it in items:
            for field_k in ("displayName", "type", "name", "useText", "targetMap", "func"):
                val = str(it.get(field_k) or "").strip().lower()
                if val and target_name in val:
                    return it
    return None


def _find_door_to_map(view: dict[str, Any], target_map: str) -> dict[str, Any] | None:
    tmap = str(target_map or "").strip()
    if not tmap:
        return None
    for it in extract_unified_interactables(view):
        if str(it.get("kind") or "").lower() == "door" and str(it.get("targetMap") or "") == tmap:
            return it
    rname = str((view.get("room") or {}).get("name") or "")
    if rname == "Hub_Main" and tmap == "Hub_PreRun":
        return select_hub_target_door(rname, view.get("doors") or [])
    return None


def _collect_forbidden_doors(
    view: dict[str, Any],
    target_door_id: Any,
    plan: dict[str, Any],
) -> list[tuple[float, float, float, str]]:
    """D107b: Mark all non-target transition / AutoActivate doors inside viewport as 220px A* forbidden zones."""
    doors = view.get("doors") or []
    if not doors:
        return []
    room = view.get("room") or {}
    rname = str(room.get("name") or room.get("localHub") or "")
    inter = plan.get("interact") if isinstance(plan.get("interact"), dict) else {}
    inter_id = inter.get("targetId") if inter.get("room") in (None, rname) else None
    df = plan.get("directFast") if isinstance(plan.get("directFast"), dict) else {}
    wanted_map = str(df.get("targetMap") or "") if df.get("room") in (None, rname) else ""
    hi = _extract_nav_intent(plan)
    hi_id = hi.get("targetId", hi.get("target_id"))
    zones: list[tuple[float, float, float, str]] = []
    for d in doors:
        if not isinstance(d, dict):
            continue
        did = d.get("id")
        if target_door_id is not None and did is not None and str(did) == str(target_door_id):
            continue
        if inter_id is not None and did is not None and str(did) == str(inter_id):
            continue
        if hi_id is not None and did is not None and str(did) == str(hi_id):
            continue
        tmap = str(d.get("targetMap") or "")
        if wanted_map and tmap == wanted_map:
            continue
        func = str(d.get("func") or "")
        is_auto = bool(d.get("autoActivate"))
        is_prerun_return = (
            rname == "Hub_PreRun"
            and (tmap == "Hub_Main" or func == "DeathAreaSwitchRoom" or str(did) == "421119" or is_auto)
        )
        is_other_transition = is_auto or (bool(room.get("hubLocal")) and func in ("DeathAreaSwitchRoom", "UseEscapeDoor"))
        if not (is_prerun_return or is_other_transition):
            continue
        dx = d.get("useX") if isinstance(d.get("useX"), (int, float)) else d.get("x")
        dy = d.get("useY") if isinstance(d.get("useY"), (int, float)) else d.get("y")
        if isinstance(dx, (int, float)) and isinstance(dy, (int, float)):
            zones.append((float(dx), float(dy), LocalNavigator.FORBIDDEN_DOOR_RADIUS, f"door:{did}:{tmap or func}"))
    return zones


def _resolve_hub_explore_vec(room_name: str, plan: dict[str, Any]) -> tuple[float, float, str]:
    """D107b: Explore direction when target hub door is outside current viewport (SlowBrain lore -> cardinal vector)."""
    df = plan.get("directFast") if isinstance(plan.get("directFast"), dict) else {}
    if df.get("room") in (None, room_name):
        raw_dir = str(df.get("exploreDirection") or df.get("direction") or "").strip().lower()
        # In Hub_PreRun, never head back NW/W/SW toward the 421119 AutoActivate return bridge when target door isn't visible yet
        if room_name == "Hub_PreRun" and raw_dir in ("nw", "northwest", "w", "west", "left", "sw", "southwest"):
            raw_dir = "se"
        if raw_dir in DIRECTION_HEADING_DEG:
            rad = math.radians(DIRECTION_HEADING_DEG[raw_dir])
            return math.cos(rad), math.sin(rad), raw_dir
    # Hades II Crossroads lore default cardinal direction when target door hasn't entered viewport yet:
    # - Hub_Main spawn pool -> southeast (SE) along main stone path past Cauldron to Hub_PreRun;
    # - Hub_PreRun NW entrance bridge -> southeast (SE) off the bridge into the open weapon circle
    #   (away from the 421119 AutoActivate Hub_Main return door), until UseEscapeDoor 420947 enters viewport.
    default_dir = "se"
    rad = math.radians(DIRECTION_HEADING_DEG[default_dir])
    return math.cos(rad), math.sin(rad), default_dir


def _extract_hub_ally_state(
    view: dict[str, Any],
    own_room: str,
    *,
    preferred_seat: int | None = None,
) -> tuple[dict[str, Any] | None, str, bool]:
    """Inspect ``view['allies']`` (or ``view['ally']``) for human hub map & same-map state."""
    hero = view.get("hero") if isinstance(view.get("hero"), dict) else {}
    self_seat = hero.get("seat") if hero.get("seat") is not None else view.get("seat")
    allies = view.get("allies") if isinstance(view.get("allies"), list) else []

    chosen: dict[str, Any] | None = None
    fallback: dict[str, Any] | None = None
    for entry in allies:
        if not isinstance(entry, dict):
            continue
        eseat = entry.get("seat")
        if self_seat is not None and eseat is not None and str(eseat) == str(self_seat):
            continue
        if preferred_seat is not None and eseat is not None and str(eseat) == str(preferred_seat):
            chosen = entry
            break
        if fallback is None:
            fallback = entry
    if chosen is None:
        chosen = fallback
    if chosen is None and isinstance(view.get("ally"), dict):
        chosen = view["ally"]
    if chosen is None:
        return None, "", False

    ally_hub_map = str(chosen.get("hubMap") or chosen.get("map") or "").strip()
    is_hub_local = bool((view.get("room") or {}).get("hubLocal"))
    if "sameMap" in chosen and chosen.get("sameMap") is not None:
        same_map = bool(chosen.get("sameMap"))
    elif ally_hub_map and own_room:
        same_map = ally_hub_map == own_room
    elif not is_hub_local and (chosen.get("x") is not None or chosen.get("dx") is not None):
        same_map = True
    else:
        same_map = False
    return chosen, ally_hub_map, same_map


def _compute_hub_intent_step(
    view: dict[str, Any],
    plan: dict[str, Any],
    ms: MotorState,
    now: float,
    *,
    hub_cfg: HubAutonomyConfig,
    preferred_ally_seat: int | None = None,
    resolved_target: dict[str, Any] | None = None,
) -> dict[str, Any]:
    """Execute SlowBrain's autonomous `plan['hubIntent']` in Crossroads hubs (default: stay)."""
    modals = view.get("modals") or {}
    hero = view.get("hero") or {}
    room = view.get("room") or {}
    rname_pre = str(room.get("name") or room.get("localHub") or "")

    if hero.get("blocked") or modals.get("cutscenePlayActive") or hero.get("inputAllowed") is False:
        ms.avoider.reset_window()
        ms.avoider.observe_pose(hero.get("x"), hero.get("y"), now, actively_navigating=False)
        why = hero.get("blocked") or ("cutscene_play" if modals.get("cutscenePlayActive") else "input_disallowed")
        return {"type": "wait", "reason": f"hub_blocked_{why}"}

    hi = _extract_nav_intent(plan)
    mode = str(hi.get("mode") or "stay").strip().lower()
    hx_h, hy_h = hero.get("x"), hero.get("y")

    clear_stale_interact = False
    inter = plan.get("interact") if isinstance(plan.get("interact"), dict) else None
    if inter is not None:
        inter_room = inter.get("room")
        auth_at = inter.get("authorizedAt")
        inter_age = (time.time() - float(auth_at)) if isinstance(auth_at, (int, float)) else 0.0
        room_ok = (inter_room is None) or (not rname_pre) or (str(inter_room) == rname_pre)
        if (not room_ok) or inter_age > 12.0:
            clear_stale_interact = True
        elif mode == "stay":
            hi = {
                "mode": "interact",
                "targetId": inter.get("targetId"),
                "targetName": inter.get("targetName") or inter.get("targetKind"),
            }
            mode = "interact"

    if mode == "stay":
        ms.arrived_hold_key = None
        ms.avoider.reset_window()
        ms.avoider.observe_pose(hx_h, hy_h, now, actively_navigating=False)
        out_stay: dict[str, Any] = {"type": "stop", "reason": "hub_intent_stay"}
        if clear_stale_interact:
            out_stay["_clearStaleInteract"] = True
        return out_stay

    if mode == "follow_ally":
        pref_seat = hi.get("targetSeat", hi.get("target_seat")) or preferred_ally_seat
        ally_entry, ally_hub_map, ally_same_map = _extract_hub_ally_state(
            view,
            rname_pre,
            preferred_seat=int(pref_seat) if pref_seat is not None else None,
        )
        if ally_entry is None:
            ms.avoider.reset_window()
            ms.avoider.observe_pose(hx_h, hy_h, now, actively_navigating=False)
            return {"type": "stop", "reason": "hub_intent_follow_ally_missing"}

        if not ally_same_map and ally_hub_map:
            door = _find_door_to_map(view, ally_hub_map)
            if door is None:
                ms.avoider.reset_window()
                ms.avoider.observe_pose(hx_h, hy_h, now, actively_navigating=False)
                return {"type": "stop", "reason": "hub_intent_follow_ally_other_map"}
            tx = door.get("useX") if isinstance(door.get("useX"), (int, float)) else door.get("x")
            ty = door.get("useY") if isinstance(door.get("useY"), (int, float)) else door.get("y")
            if isinstance(hx_h, (int, float)) and isinstance(hy_h, (int, float)) and isinstance(tx, (int, float)) and isinstance(ty, (int, float)):
                tdx = float(tx) - float(hx_h)
                tdy = float(ty) - float(hy_h)
                tdist = math.hypot(tdx, tdy)
                interact_r = float(door.get("interactDistance") or 250.0)
                reach_r = max(hub_cfg.goto_hold_dist_px, min(interact_r - hub_cfg.interact_reach_margin_px, 270.0))
                if tdist <= reach_r:
                    if now - ms.last_use_at >= 0.75:
                        ms.last_use_at = now
                        return {
                            "type": "pad",
                            "moveX": 0.0,
                            "moveY": 0.0,
                            "tokens": ("interact",),
                            "seconds": 0.25,
                            "aimDeg": screen_angle_deg(tdx, tdy) if tdist > 1.0 else hero.get("facing"),
                            "reason": "hub_intent_follow_door_use",
                            "_interactBy": "slow_brain",
                        }
                    return {"type": "stop", "reason": "hub_intent_follow_door_wait"}
                nx_d, ny_d = normalize_vec(tdx, tdy)
                ms.avoider.observe_pose(hx_h, hy_h, now, target_key=f"hub_intent_follow_door:{rname_pre}", target_dist=tdist, actively_navigating=True)
                sx_d, sy_d, escaping_d, _ = ms.avoider.steer(
                    hx_h, hy_h, nx_d, ny_d, now, target_x=tx, target_y=ty, allow_escape=True
                )
                mag_d = hub_cfg.goto_slow_mag if tdist < hub_cfg.goto_slow_dist_px else hub_cfg.goto_fast_mag
                return {
                    "type": "pad",
                    "moveX": sx_d * mag_d,
                    "moveY": sy_d * mag_d,
                    "tokens": (),
                    "seconds": 0.22,
                    "aimDeg": screen_angle_deg(sx_d, sy_d),
                    "reason": "hub_intent_follow_door_detour" if escaping_d else "hub_intent_follow_door",
                }
            return {"type": "stop", "reason": "hub_intent_follow_ally_other_map"}

        ax_h = ally_entry.get("x")
        ay_h = ally_entry.get("y")
        adx_raw = ally_entry.get("dx")
        ady_raw = ally_entry.get("dy")
        if adx_raw is None and isinstance(hx_h, (int, float)) and isinstance(ax_h, (int, float)):
            adx_raw = float(ax_h) - float(hx_h)
        if ady_raw is None and isinstance(hy_h, (int, float)) and isinstance(ay_h, (int, float)):
            ady_raw = float(ay_h) - float(hy_h)
        adx = float(adx_raw or 0.0)
        ady = float(ady_raw or 0.0)
        adist = float(ally_entry.get("dist")) if ally_entry.get("dist") is not None else math.hypot(adx, ady)
        following = (adist > hub_cfg.follow_resume_dist_px) or (
            ms.arrived_hold_key == "hub_intent_follow_ally" and adist > hub_cfg.follow_stop_dist_px
        )
        if following and (abs(adx) > 1e-4 or abs(ady) > 1e-4):
            ms.arrived_hold_key = "hub_intent_follow_ally"
            nx_a, ny_a = normalize_vec(adx, ady)
            ms.avoider.observe_pose(
                hx_h,
                hy_h,
                now,
                target_key=f"hub_intent_follow:{rname_pre}",
                target_dist=adist,
                actively_navigating=True,
            )
            sx_a, sy_a, escaping_a, _ = ms.avoider.steer(
                hx_h,
                hy_h,
                nx_a,
                ny_a,
                now,
                target_x=ax_h,
                target_y=ay_h,
                allow_escape=True,
            )
            mag_a = hub_cfg.follow_slow_mag if adist < hub_cfg.follow_slow_dist_px else hub_cfg.follow_fast_mag
            return {
                "type": "pad",
                "moveX": sx_a * mag_a,
                "moveY": sy_a * mag_a,
                "tokens": (),
                "seconds": 0.50,
                "aimDeg": screen_angle_deg(sx_a, sy_a),
                "reason": "hub_intent_follow_ally_detour" if escaping_a else "hub_intent_follow_ally",
            }
        if ms.arrived_hold_key == "hub_intent_follow_ally":
            ms.arrived_hold_key = None
        ms.avoider.reset_window()
        ms.avoider.observe_pose(hx_h, hy_h, now, actively_navigating=False)
        return {"type": "stop", "reason": "hub_intent_follow_ally_idle"}

    if mode in ("goto_target", "interact", "attack_target"):
        target = resolved_target if resolved_target is not None else _resolve_hub_intent_target(view, hi)
        if target is None:
            ms.avoider.reset_window()
            ms.avoider.observe_pose(hx_h, hy_h, now, actively_navigating=False)
            out_nf: dict[str, Any] = {"type": "stop", "reason": "hub_intent_target_not_found"}
            if mode == "interact" and inter is not None:
                out_nf["_clearStaleInteract"] = True
            return out_nf

        tx = target.get("useX") if isinstance(target.get("useX"), (int, float)) else target.get("x")
        ty = target.get("useY") if isinstance(target.get("useY"), (int, float)) else target.get("y")
        if mode == "attack_target" and isinstance(target.get("x"), (int, float)) and isinstance(target.get("y"), (int, float)):
            tx, ty = target.get("x"), target.get("y")
        if isinstance(hx_h, (int, float)) and isinstance(hy_h, (int, float)) and isinstance(tx, (int, float)) and isinstance(ty, (int, float)):
            tdx = float(tx) - float(hx_h)
            tdy = float(ty) - float(hy_h)
            tdist = math.hypot(tdx, tdy)
        else:
            tdx = float(target.get("useDx") if target.get("useDx") is not None else (target.get("dx") or 0.0))
            tdy = float(target.get("useDy") if target.get("useDy") is not None else (target.get("dy") or 0.0))
            tdist = float(target.get("useDist") if target.get("useDist") is not None else math.hypot(tdx, tdy))

        tid_lbl = target.get("id") or target.get("key") or target.get("type") or "target"
        hold_key = f"hub_intent:{rname_pre}:{tid_lbl}"
        nav_meta = {
            "key": hold_key,
            "label": str(target.get("displayName") or target.get("type") or tid_lbl),
            "x": tx,
            "y": ty,
            "dist": round(tdist, 1),
        }

        if mode == "attack_target":
            ak = str(hi.get("attackKind") or "combo").strip().lower()
            attack_range = max(hub_cfg.goto_arrive_dist_px + 40.0, 220.0)
            if ak in ("special", "cast"):
                attack_range = max(attack_range, 320.0)
            if tdist <= attack_range:
                ms.arrived_hold_key = hold_key
                ms.avoider.reset_window()
                ms.avoider.observe_pose(hx_h, hy_h, now, actively_navigating=False)
                aim_deg = screen_angle_deg(tdx, tdy) if tdist > 1.0 else hero.get("facing")
                toks: tuple[str, ...] = ()
                if now >= ms.next_press:
                    ms.swing_count += 1
                    if ak == "special":
                        toks = ("special",)
                        ms.last_special_at = now
                    elif ak == "cast":
                        toks = ("cast",)
                        ms.last_cast_at = now
                    elif ak in ("attack", "primary"):
                        toks = ("attack",)
                    else:
                        if ms.swing_count % 4 == 0:
                            toks = ("special",)
                            ms.last_special_at = now
                        elif ms.swing_count % 3 == 0 and now - ms.last_cast_at >= 2.0:
                            toks = ("cast",)
                            ms.last_cast_at = now
                        else:
                            toks = ("attack",)
                    ms.active_tokens = toks
                    ms.press_until = now + 0.14
                    ms.next_press = ms.press_until + 0.18
                tokens_now = ms.active_tokens if now < ms.press_until else ()
                return {
                    "type": "pad",
                    "moveX": 0.0,
                    "moveY": 0.0,
                    "tokens": tokens_now,
                    "seconds": 0.20,
                    "aimDeg": aim_deg,
                    "reason": "hub_intent_attack_target",
                    "_navTarget": nav_meta,
                }
        elif mode == "interact":
            raw_ir = target.get("interactDistance")
            if isinstance(raw_ir, (int, float)):
                reach_r = max(
                    hub_cfg.goto_hold_dist_px,
                    min(float(raw_ir) - hub_cfg.interact_reach_margin_px, 270.0),
                )
            else:
                reach_r = hub_cfg.goto_arrive_dist_px
            if tdist <= reach_r:
                ms.arrived_hold_key = hold_key
                ms.avoider.reset_window()
                ms.avoider.observe_pose(hx_h, hy_h, now, actively_navigating=False)
                if now - ms.last_use_at >= 0.65:
                    ms.last_use_at = now
                    return {
                        "type": "pad",
                        "moveX": 0.0,
                        "moveY": 0.0,
                        "tokens": ("interact",),
                        "seconds": 0.25,
                        "aimDeg": screen_angle_deg(tdx, tdy) if tdist > 1.0 else hero.get("facing"),
                        "reason": "hub_intent_interact",
                        "_hubIntentDone": True,
                        "_interactBy": "slow_brain",
                        "_navTarget": nav_meta,
                    }
                return {"type": "stop", "reason": "hub_intent_interact_wait", "_navTarget": nav_meta}
        else:
            arrived = (tdist <= hub_cfg.goto_arrive_dist_px) or (
                ms.arrived_hold_key == hold_key
                and tdist <= (hub_cfg.goto_arrive_dist_px + hub_cfg.interact_reach_margin_px)
            )
            if arrived:
                ms.arrived_hold_key = hold_key
                ms.avoider.reset_window()
                ms.avoider.observe_pose(hx_h, hy_h, now, actively_navigating=False)
                return {"type": "stop", "reason": "hub_intent_arrived", "_navTarget": nav_meta}

        ms.arrived_hold_key = None
        nx_t, ny_t = normalize_vec(tdx, tdy)
        ms.avoider.observe_pose(hx_h, hy_h, now, target_key=hold_key, target_dist=tdist, actively_navigating=True)
        sx_t, sy_t, escaping_t, _ = ms.avoider.steer(
            hx_h,
            hy_h,
            nx_t,
            ny_t,
            now,
            target_x=tx,
            target_y=ty,
            allow_escape=True,
        )
        mag_t = hub_cfg.goto_slow_mag if tdist < hub_cfg.goto_slow_dist_px else hub_cfg.goto_fast_mag
        if mode == "interact":
            base_reason = "hub_intent_goto_interact"
        elif mode == "attack_target":
            base_reason = "hub_intent_goto_attack"
        else:
            base_reason = "hub_intent_goto_target"
        return {
            "type": "pad",
            "moveX": sx_t * mag_t,
            "moveY": sy_t * mag_t,
            "tokens": (),
            "seconds": 0.50,
            "aimDeg": screen_angle_deg(sx_t, sy_t),
            "reason": f"{base_reason}_detour" if escaping_t else base_reason,
            "_navTarget": nav_meta,
        }

    if mode == "explore":
        raw_dir = str(hi.get("direction") or "se").strip().lower()
        if raw_dir not in DIRECTION_HEADING_DEG:
            raw_dir = "se"
        rad = math.radians(DIRECTION_HEADING_DEG[raw_dir])
        ex, ey = math.cos(rad), math.sin(rad)
        ms.avoider.observe_pose(
            hx_h, hy_h, now, target_key=f"hub_intent_explore:{rname_pre}:{raw_dir}", actively_navigating=True
        )
        sx_e, sy_e, escaping_e, _ = ms.avoider.steer(hx_h, hy_h, ex, ey, now, allow_escape=True)
        mag_e = hub_cfg.explore_step_mag
        return {
            "type": "pad",
            "moveX": sx_e * mag_e,
            "moveY": sy_e * mag_e,
            "tokens": (),
            "seconds": 0.50,
            "aimDeg": screen_angle_deg(sx_e, sy_e),
            "reason": "hub_intent_explore_detour" if escaping_e else "hub_intent_explore",
        }

    ms.avoider.reset_window()
    ms.avoider.observe_pose(hx_h, hy_h, now, actively_navigating=False)
    return {"type": "stop", "reason": "hub_intent_stay"}


def compute_motor_step(
    view: dict[str, Any],
    plan: dict[str, Any],
    fast_intent: dict[str, Any],
    ms: MotorState,
    now: float,
    boon_preview_sec: float = 0.4,
    hub_greet_sec: float = 0.0,
    navigate_hub: bool = False,
    preferred_ally_seat: int | None = None,
    skip_rewards: bool = False,
    hub_prerun_delay_sec: float = 0.0,
    hub_lane_bias: float = 0.0,
    require_slow_interact: bool = False,
    allow_interact_fallback: bool = False,
    nav_cache_dir: Path | None = None,
    hub_config: HubAutonomyConfig | None = None,
) -> dict[str, Any]:
    """Pure 20 Hz motor decision translating view + slow plan + fast intent -> pure-player action."""
    modals = view.get("modals") or {}
    hero = view.get("hero") or {}
    room = view.get("room") or {}
    rname_pre = str(room.get("name") or room.get("localHub") or "")
    room_key = f"{rname_pre}:{room.get('inst') or 0}"
    nc_pre = view.get("nearbyClearance") if isinstance(view.get("nearbyClearance"), dict) else {}
    nav_grid_path = room.get("navGridPath") or nc_pre.get("navGridPath")
    ms.avoider.sync_room(room_key)
    ms.avoider.load_static_grid(nav_grid_path, rname_pre, cache_dir=nav_cache_dir)

    # FastBrain pure binary control gate: consumes ONLY locked/operable and
    # control_unlocked edges (never branches on lock reason strings).
    control_locked = _is_control_locked(view)
    if control_locked:
        ms.was_control_locked = True
        ms.active_tokens = ()
        ms.press_until = -1.0
        ms.arrived_hold_key = None
        ms.avoider.reset_window()
        ms.avoider.reset_progress_timer(now)
        if modals.get("roomIntroActive"):
            return {"type": "wait", "moveX": 0.0, "moveY": 0.0, "tokens": (), "reason": "room_intro_materialize"}
        if modals.get("cutsceneLock"):
            if now - ms.last_cutscene_at >= 1.2:
                ms.last_cutscene_at = now
                return {"type": "cutscene_skip"}
            return {"type": "wait", "moveX": 0.0, "moveY": 0.0, "tokens": (), "reason": "cutscene_wait"}
        if modals.get("dialogue"):
            if now - ms.last_talk_at >= 0.7:
                ms.last_talk_at = now
                dlg_dec = plan.get("dialogueDecision") if isinstance(plan.get("dialogueDecision"), dict) else {}
                return {"type": "talk", "op": str(dlg_dec.get("op") or "advance")}
            return {"type": "wait", "moveX": 0.0, "moveY": 0.0, "tokens": (), "reason": "dialogue_wait"}
        return {"type": "stop", "moveX": 0.0, "moveY": 0.0, "tokens": (), "reason": "control_locked"}

    unlock_seq = _latest_unlock_event_seq(view)
    if ms.was_control_locked or unlock_seq > ms.last_unlock_event_seq:
        ms.was_control_locked = False
        ms.control_unlocked_at = now
        if unlock_seq > ms.last_unlock_event_seq:
            ms.last_unlock_event_seq = unlock_seq
        ms.hub_best_dist = None
        ms.hub_progress_at = now
        ms.rew_best_dist = None
        ms.rew_progress_at = now
        ms.avoider.reset_window(hero.get("x"), hero.get("y"), now)
        ms.avoider.reset_progress_timer(now)

    ms.avoider.ingest_radar(hero.get("x"), hero.get("y"), view.get("nearbyClearance"), now)
    # D107b hard gate: when there are 0 attackable enemies in room/viewport, FastBrain movement tools
    # (steer_dir / combat_engage / navigate_to / dash) are strictly no-op so routine pathfinding runs
    # cleanly via LocalNavigator continuous local A* without interference.
    has_attackable_enemies = bool(view.get("enemies"))
    fast_nav_override = _fast_intent_to_nav_override(fast_intent, now) if has_attackable_enemies else None

    hub_cfg = hub_config if isinstance(hub_config, HubAutonomyConfig) else HubAutonomyConfig()
    hub_intent = _extract_nav_intent(plan)
    hub_intent_mode = str(hub_intent.get("mode") or "stay").strip().lower()
    is_hub_local = bool(room.get("hubLocal"))
    is_dungeon_noncombat = (not is_hub_local) and (not room.get("encounterActive")) and (not has_attackable_enemies)
    nav_room_matches = hub_intent.get("room") in (None, "", rname_pre)
    resolved_hi_target: dict[str, Any] | None = None
    target_door_id_pre: Any = None
    if is_hub_local or (is_dungeon_noncombat and nav_room_matches and hub_intent_mode in ("follow_ally", "goto_target", "interact", "explore", "attack_target")):
        if is_hub_local and navigate_hub:
            target_hub_door_pre = select_hub_target_door(rname_pre, view.get("doors") or [])
            if isinstance(target_hub_door_pre, dict):
                target_door_id_pre = target_hub_door_pre.get("id")
        elif hub_intent_mode in ("goto_target", "interact", "attack_target"):
            resolved_hi_target = _resolve_hub_intent_target(view, hub_intent)
            if isinstance(resolved_hi_target, dict) and str(resolved_hi_target.get("kind") or "").lower() == "door":
                target_door_id_pre = resolved_hi_target.get("id")
        elif hub_intent_mode == "follow_ally":
            pref_seat = hub_intent.get("targetSeat", hub_intent.get("target_seat")) or preferred_ally_seat
            _, ally_hub_map_pre, ally_same_map_pre = _extract_hub_ally_state(
                view, rname_pre, preferred_seat=int(pref_seat) if pref_seat is not None else None
            )
            if not ally_same_map_pre and ally_hub_map_pre:
                follow_door = _find_door_to_map(view, ally_hub_map_pre)
                if isinstance(follow_door, dict):
                    target_door_id_pre = follow_door.get("id")

    ms.avoider.set_forbidden_zones(
        _collect_forbidden_doors(
            view,
            target_door_id_pre,
            plan,
        )
    )
    unstuck_nav_override = None

    # Legacy automated showcase goal (--goal hub_to_first_combat_and_boon)
    if navigate_hub and room.get("hubLocal"):
        rname = str(room.get("name") or room.get("localHub") or "")
        if rname != ms.hub_last_map:
            ms.hub_last_map = rname
            ms.hub_unblocked_at = None
            ms.hub_best_dist = None
            ms.hub_progress_at = now
            ms.hub_unstuck_until = -1.0
            ms.hub_unstuck_count = 0
            ms.arrived_hold_key = None
            if ms.avoider.room_key != room_key:
                ms.avoider.reset_room(room_key)
                ms.avoider.load_static_grid(nav_grid_path, rname_pre, cache_dir=nav_cache_dir)
                ms.avoider.ingest_radar(hero.get("x"), hero.get("y"), view.get("nearbyClearance"), now)
                ms.avoider.set_forbidden_zones(
                    _collect_forbidden_doors(
                        view,
                        target_door_id_pre,
                        plan,
                    )
                )
            if abs(hub_lane_bias) > 1e-4:
                ms.avoider.escape_sign = 1 if hub_lane_bias >= 0 else -1

        if hero.get("blocked") or modals.get("cutscenePlayActive") or hero.get("inputAllowed") is False:
            ms.avoider.reset_window()
            ms.avoider.observe_pose(hero.get("x"), hero.get("y"), now, actively_navigating=False)
            why = hero.get("blocked") or ("cutscene_play" if modals.get("cutscenePlayActive") else "input_disallowed")
            return {"type": "wait", "reason": f"hub_blocked_{why}"}

        if ms.hub_unblocked_at is None:
            ms.hub_unblocked_at = now

        if rname == "Hub_Main" and hub_greet_sec > 0.0 and (now - ms.hub_unblocked_at) < hub_greet_sec:
            ms.avoider.reset_window()
            ms.avoider.observe_pose(hero.get("x"), hero.get("y"), now, actively_navigating=False)
            return {"type": "stop", "reason": "hub_pool_greet"}

        if rname == "Hub_PreRun" and hub_prerun_delay_sec > 0.0 and (now - ms.hub_unblocked_at) < hub_prerun_delay_sec:
            ms.avoider.reset_window()
            ms.avoider.observe_pose(hero.get("x"), hero.get("y"), now, actively_navigating=False)
            return {"type": "stop", "reason": "hub_prerun_stagger"}

        door = select_hub_target_door(rname, view.get("doors") or [])
        if door is None:
            # D107: Door is not yet inside camera viewport — explore along SlowBrain/lore cardinal direction
            # guided in real time by 8-direction nearbyClearance obstacle radar until door enters viewport!
            hx_hub, hy_hub = hero.get("x"), hero.get("y")
            ex, ey, exp_dir = _resolve_hub_explore_vec(rname, plan)
            ms.avoider.observe_pose(
                hx_hub, hy_hub, now,
                target_key=f"hub_explore:{rname}:{exp_dir}",
                target_dist=None,
                actively_navigating=True,
            )
            sx, sy, escaping, escape_started = ms.avoider.steer(
                hx_hub, hy_hub, ex, ey, now,
                nav_override=unstuck_nav_override,
                allow_escape=True,
            )
            # D108: Strictly forbid blind Dash in non-combat hub pathfinding/detour
            toks: tuple[str, ...] = ()
            return {
                "type": "pad",
                "moveX": sx,
                "moveY": sy,
                "tokens": toks,
                "seconds": 0.28,
                "aimDeg": screen_angle_deg(sx, sy),
                "reason": "hub_unstuck_detour" if escaping else ("hub_run_to_prerun" if rname == "Hub_Main" else "hub_run_to_escape"),
                "_navTarget": {
                    "key": f"hub_explore:{rname}:{exp_dir}",
                    "label": f"{rname}:explore_{exp_dir}",
                    "x": None,
                    "y": None,
                    "dist": None,
                },
            }

        udx = float(door.get("useDx") if door.get("useDx") is not None else (door.get("dx") or 0.0))
        udy = float(door.get("useDy") if door.get("useDy") is not None else (door.get("dy") or 0.0))
        udist = float(door.get("useDist") if door.get("useDist") is not None else math.hypot(udx, udy))
        interact_r = float(door.get("interactDistance") or 250.0)
        hold_dist = max(IN_REACH_DIST, min(interact_r * 0.92, 270.0))
        use_thresh = min(hold_dist - 40.0, max(150.0, interact_r * 0.72))

        hx_hub, hy_hub = hero.get("x"), hero.get("y")
        door_tx = door.get("useX") if door.get("useX") is not None else door.get("x")
        door_ty = door.get("useY") if door.get("useY") is not None else door.get("y")
        door_hold_key = f"hub_door:{rname}:{door.get('id')}"
        door_arrived = (udist <= use_thresh) or (ms.arrived_hold_key == door_hold_key and udist <= hold_dist)

        if door_arrived:
            ms.arrived_hold_key = door_hold_key
            ms.hub_best_dist = udist
            ms.hub_progress_at = now
            ms.hub_unstuck_until = -1.0
            ms.hub_unstuck_count = 0
            ms.avoider.reset_window()
            ms.avoider.observe_pose(hx_hub, hy_hub, now, actively_navigating=False)
            slow_ok = _slow_interact_authorized(plan, rname, "door", door.get("id"), view=view, target_dist=udist, max_reach=hold_dist)
            if require_slow_interact and not slow_ok and not allow_interact_fallback:
                return {
                    "type": "stop",
                    "reason": "fast_arrived_wait_slow_interact",
                    "_arrivedTarget": {
                        "kind": "door",
                        "targetId": door.get("id"),
                        "room": rname,
                        "label": f"{rname}->{door.get('targetMap') or door.get('type') or 'door'}",
                    },
                }
            cooldown = 0.75 if rname == "Hub_Main" else 1.1
            if now - ms.last_use_at >= cooldown:
                ms.last_use_at = now
                return {
                    "type": "pad",
                    "moveX": 0.0,
                    "moveY": 0.0,
                    "tokens": ("interact",),
                    "seconds": 0.28,
                    "aimDeg": screen_angle_deg(udx, udy) if udist > 1.0 else hero.get("facing"),
                    "reason": "hub_use_prerun_door" if rname == "Hub_Main" else "hub_use_escape_door",
                    "_interactBy": "slow_brain" if slow_ok else "fallback",
                }
            if rname == "Hub_Main" and udist > 70.0:
                nx_d, ny_d = normalize_vec(udx, udy)
                return {
                    "type": "pad",
                    "moveX": nx_d * 0.55,
                    "moveY": ny_d * 0.55,
                    "tokens": (),
                    "seconds": 0.16,
                    "aimDeg": screen_angle_deg(udx, udy),
                    "reason": "hub_step_into_door",
                }
            return {"type": "stop", "reason": "hub_wait_door_transition"}

        if ms.arrived_hold_key == door_hold_key and udist > hold_dist:
            ms.arrived_hold_key = None

        ms.avoider.observe_pose(
            hx_hub, hy_hub, now,
            target_key=f"hub:{rname}:{door.get('id')}",
            target_dist=udist,
            actively_navigating=True,
        )
        nx, ny = normalize_vec(udx, udy)
        braking_door = udist < 240.0

        nav_meta = {
            "key": f"hub:{rname}:{door.get('id')}",
            "label": f"{rname}->{door.get('targetMap') or door.get('type') or 'door'}",
            "x": door_tx,
            "y": door_ty,
            "dist": round(udist, 1),
        }
        sx, sy, escaping, escape_started = ms.avoider.steer(
            hx_hub, hy_hub, nx, ny, now,
            target_x=door_tx,
            target_y=door_ty,
            nav_override=None if braking_door else unstuck_nav_override,
            allow_escape=True,
        )
        if escaping:
            ms.hub_unstuck_until = ms.avoider.escape_until
            ms.hub_unstuck_count = ms.avoider.escape_count
            # D108: Strictly forbid blind Dash in non-combat hub pathfinding/detour
            toks = ()
            return {
                "type": "pad",
                "moveX": sx,
                "moveY": sy,
                "tokens": toks,
                "seconds": 0.30,
                "aimDeg": screen_angle_deg(sx, sy),
                "reason": "hub_unstuck_detour",
                "_navTarget": nav_meta,
            }

        mag_d = max(0.35, min(0.65, (udist - 90.0) / 220.0)) if braking_door else 1.0
        return {
            "type": "pad",
            "moveX": sx * mag_d,
            "moveY": sy * mag_d,
            "tokens": (),
            "seconds": 0.14 if braking_door else 0.30,
            "aimDeg": screen_angle_deg(sx, sy),
            "reason": "hub_run_to_prerun" if rname == "Hub_Main" else "hub_run_to_escape",
            "_navTarget": nav_meta,
        }

    if room.get("hubLocal"):
        return _compute_hub_intent_step(
            view,
            plan,
            ms,
            now,
            hub_cfg=hub_cfg,
            preferred_ally_seat=preferred_ally_seat,
            resolved_target=resolved_hi_target,
        )

    boon_modal = modals.get("boon")
    if isinstance(boon_modal, dict) and boon_modal.get("options"):
        ms.avoider.reset_window()
        op_key = str(boon_modal.get("opportunity") or "boon")
        ms.boon_seen_at.setdefault(op_key, now)
        bd = plan.get("boonDecision")
        if isinstance(bd, dict) and (bd.get("opportunity") in (None, op_key)) and isinstance(bd.get("index"), int):
            dec_at = ms.boon_decision_seen_at.setdefault(op_key, now)
            if now - dec_at >= max(0.0, boon_preview_sec) and now - ms.last_boon_click_at >= 1.0:
                ms.last_boon_click_at = now
                return {
                    "type": "boon_choose",
                    "index": int(bd["index"]),
                    "name": bd.get("name"),
                    "opportunity": op_key,
                }
            return {"type": "stop", "reason": "boon_preview_pause"}
        if now - ms.boon_seen_at[op_key] >= 25.0 and now - ms.last_boon_click_at >= 1.0:
            ms.last_boon_click_at = now
            return {"type": "boon_choose", "index": 1, "name": boon_modal["options"][0].get("name"), "opportunity": op_key}
        return {"type": "stop", "reason": "waiting_slow_boon_decision"}

    if not hero or hero.get("alive") is False:
        return {"type": "stop", "reason": "hero_unavailable"}

    enemies = view.get("enemies") or []
    if enemies:
        sp = stance_parameters(plan)
        stance = sp["stance"]
        tactic = plan.get("combatTactic") or {}
        use_cast = bool(tactic.get("useCast", True))
        use_special = bool(tactic.get("useSpecial", True))
        use_dash = bool(tactic.get("useDash", True))

        hx, hy = hero.get("x"), hero.get("y")
        if isinstance(hx, (int, float)) and isinstance(hy, (int, float)):
            if ms.anchor_x is None:
                ex0 = float(enemies[0].get("dx") or 0.0)
                ey0 = float(enemies[0].get("dy") or 0.0)
                ms.anchor_x = float(hx) + ex0 * 0.45
                ms.anchor_y = float(hy) + ey0 * 0.45

        target = enemies[0]
        wanted_key = fast_intent.get("targetKey")
        if wanted_key:
            for e in enemies:
                if e.get("key") == wanted_key:
                    target = e
                    break
        elif tactic.get("priorityTargets"):
            prios = set(tactic["priorityTargets"])
            for e in enemies:
                if e.get("type") in prios:
                    target = e
                    break

        dx = float(target.get("dx") or 0.0)
        dy = float(target.get("dy") or 0.0)
        dist = float(target.get("dist") or math.hypot(dx, dy))
        nx, ny = normalize_vec(dx, dy)
        aim_deg = screen_angle_deg(dx, dy) if dist > 1e-3 else hero.get("facing")

        if fast_intent.get("strafeSign") in (-1, 1):
            ms.strafe_sign = int(fast_intent["strafeSign"])
        elif now - ms.last_strafe_flip >= 2.2:
            ms.strafe_sign = -ms.strafe_sign
            ms.last_strafe_flip = now
        px, py = -ny * ms.strafe_sign, nx * ms.strafe_sign

        rep_x, rep_y = 0.0, 0.0
        crowded_count = 0
        for e in enemies[:8]:
            ed = float(e.get("dist") or 9999.0)
            edx = float(e.get("dx") or 0.0)
            edy = float(e.get("dy") or 0.0)
            if ed < 320.0 and ed > 1e-3:
                w = ((320.0 - ed) / 320.0) ** 1.5
                rep_x -= (edx / ed) * w
                rep_y -= (edy / ed) * w
                if ed <= sp["dodge_enemy_dist"] + 35.0:
                    crowded_count += 1

        projs = view.get("hostileProjectiles") or []
        close_proj = projs[0] if projs and float(projs[0].get("dist", 9999)) <= sp["dodge_proj_dist"] else None
        for pr in projs[:6]:
            pd = float(pr.get("dist") or 9999.0)
            if pd < sp["dodge_proj_dist"] and pd > 1e-3:
                pdx = float(pr.get("dx") or 0.0)
                pdy = float(pr.get("dy") or 0.0)
                rep_x += (-pdy / pd) * ms.strafe_sign * 1.4 - (pdx / pd) * 0.5
                rep_y += (pdx / pd) * ms.strafe_sign * 1.4 - (pdy / pd) * 0.5

        pull_x, pull_y = 0.0, 0.0
        if ms.anchor_x is not None and isinstance(hx, (int, float)) and isinstance(hy, (int, float)):
            adx, ady = ms.anchor_x - float(hx), ms.anchor_y - float(hy)
            adist = math.hypot(adx, ady)
            if adist > 420.0:
                pull_x, pull_y = (adx / adist) * 0.65, (ady / adist) * 0.65

        nearest_dist = float(enemies[0].get("dist") or 9999.0)
        hp_pct = hero.get("hpPct")
        low_hp = isinstance(hp_pct, (int, float)) and hp_pct < sp["retreat_hp"]

        cast_snare_dist = 265.0 if stance == "dodge_first" else 215.0
        if use_cast and (now - ms.last_cast_at >= sp["cast_cooldown"]) and nearest_dist <= cast_snare_dist:
            ms.last_cast_at = now
            ex_x, ex_y = normalize_vec(rep_x + px * 0.6 + pull_x, rep_y + py * 0.6 + pull_y)
            return {
                "type": "pad",
                "moveX": ex_x * 0.5,
                "moveY": ex_y * 0.5,
                "tokens": ("cast",),
                "seconds": 0.16,
                "aimDeg": aim_deg,
                "reason": f"cast_snare_{stance}",
            }

        threat_dash = False
        dash_x, dash_y = normalize_vec(rep_x + px * 0.75 + pull_x, rep_y + py * 0.75 + pull_y)
        if abs(dash_x) < 1e-3 and abs(dash_y) < 1e-3:
            dash_x, dash_y = normalize_vec(-nx * 0.7 + px * 0.7, -ny * 0.7 + py * 0.7)
        if use_dash and (now - ms.last_dash_at >= sp["dash_cooldown"]):
            if close_proj is not None:
                threat_dash = True
            elif stance == "dodge_first" and (nearest_dist <= sp["dodge_enemy_dist"] or low_hp):
                threat_dash = True
            elif stance == "balanced" and (nearest_dist <= sp["dodge_enemy_dist"] or crowded_count >= 2 or low_hp):
                threat_dash = True
            elif stance == "high_dps" and (nearest_dist <= sp["dodge_enemy_dist"] or dist > 360.0):
                if dist > 360.0 and nearest_dist > sp["dodge_enemy_dist"]:
                    dash_x, dash_y = nx, ny
                threat_dash = True

        if threat_dash:
            ms.press_until = -1.0
            dash_x, dash_y, _, _ = ms.avoider.steer(
                hx, hy, dash_x, dash_y, now,
                nav_override=fast_nav_override,
                allow_escape=True,
            )
            dash_toks = ms.avoider.filter_dash(hx, hy, dash_x, dash_y, ("dash",), now)
            if "dash" in dash_toks:
                ms.last_dash_at = now
            return {
                "type": "pad",
                "moveX": dash_x,
                "moveY": dash_y,
                "tokens": dash_toks,
                "seconds": 0.20,
                "aimDeg": aim_deg,
                "reason": f"dash_{stance}" if dash_toks else f"reposition_no_wall_dash_{stance}",
            }

        if low_hp or nearest_dist < sp["keep_dist"] - 45.0:
            kx, ky = normalize_vec(rep_x * 1.15 + px * 0.8 + pull_x, rep_y * 1.15 + py * 0.8 + pull_y)
            if abs(kx) < 1e-3 and abs(ky) < 1e-3:
                kx, ky = normalize_vec(-nx * 0.65 + px * 0.75, -ny * 0.65 + py * 0.75)
            ms.avoider.observe_pose(hx, hy, now, target_key="combat:kite", actively_navigating=True)
            kx, ky, escaping, esc_started = ms.avoider.steer(
                hx, hy, kx, ky, now,
                nav_override=fast_nav_override,
                allow_escape=True,
            )
            toks_kite: tuple[str, ...] = ()
            if esc_started and use_dash and now - ms.last_dash_at >= sp["dash_cooldown"]:
                cand_toks = ms.avoider.filter_dash(hx, hy, kx, ky, ("dash",), now)
                if "dash" in cand_toks:
                    ms.last_dash_at = now
                    toks_kite = cand_toks
            elif use_special and now - ms.last_special_at >= sp["special_cooldown"] and dist <= 520.0:
                ms.last_special_at = now
                toks_kite = ("special",)
            return {
                "type": "pad",
                "moveX": kx,
                "moveY": ky,
                "tokens": toks_kite,
                "seconds": 0.22,
                "aimDeg": aim_deg,
                "reason": f"kite_escape_{stance}" if escaping else f"kite_{stance}",
            }

        # D107: If projectile line of sight to target is blocked by a stump/pillar, sidestep along an open radar sector
        nc_combat = view.get("nearbyClearance") if isinstance(view.get("nearbyClearance"), dict) else None
        if isinstance(nc_combat, dict) and nc_combat.get("targetProjectileLos") is False and dist > 130.0:
            los_dir = ms.avoider.best_open_strafe_dir(dx, dy, now, strafe_sign=ms.strafe_sign)
            lx, ly = los_dir if los_dir is not None else (px, py)
            lx, ly, _, _ = ms.avoider.steer(hx, hy, lx, ly, now, nav_override=fast_nav_override, allow_escape=True)
            return {
                "type": "pad",
                "moveX": lx,
                "moveY": ly,
                "tokens": (),
                "seconds": 0.22,
                "aimDeg": aim_deg,
                "reason": f"clear_los_{stance}",
            }

        if dist > sp["attack_enter"]:
            ax, ay = normalize_vec(nx * 0.8 + px * 0.45 + rep_x * 0.5, ny * 0.8 + py * 0.45 + rep_y * 0.5)
            ms.avoider.observe_pose(
                hx, hy, now,
                target_key=f"combat:{target.get('key')}",
                target_dist=dist,
                actively_navigating=True,
            )
            ax, ay, escaping, esc_started = ms.avoider.steer(
                hx, hy, ax, ay, now,
                target_x=target.get("x"),
                target_y=target.get("y"),
                nav_override=fast_nav_override,
                allow_escape=True,
            )
            toks_app: tuple[str, ...] = ()
            if esc_started and use_dash and now - ms.last_dash_at >= sp["dash_cooldown"]:
                cand_toks = ms.avoider.filter_dash(hx, hy, ax, ay, ("dash",), now)
                if "dash" in cand_toks:
                    ms.last_dash_at = now
                    toks_app = cand_toks
            return {
                "type": "pad",
                "moveX": ax,
                "moveY": ay,
                "tokens": toks_app,
                "seconds": 0.24,
                "aimDeg": aim_deg,
                "reason": f"approach_escape_{stance}" if escaping else f"approach_{stance}",
            }

        if now >= ms.next_press and now >= ms.press_until:
            fast_atk = str(fast_intent.get("attackKind") or "").lower()
            plan_skill = str(sp.get("primary_skill") or "").lower()
            if plan_skill == "cast" and use_cast and (now - ms.last_cast_at >= sp["cast_cooldown"]) and dist <= 280.0:
                chosen_toks: tuple[str, ...] = ("cast",)
                ms.last_cast_at = now
                ms.swing_count += 1
            elif use_special and (
                plan_skill == "special"
                or dist > sp["melee_range"]
                or sp["prefer_special"] >= 0.8
                or (fast_atk == "special" and now - ms.last_special_at >= sp["special_cooldown"])
                or (plan_skill not in ("attack", "primary") and now - ms.last_special_at >= sp["special_cooldown"] and ms.swing_count % 2 == 1)
            ):
                chosen_toks = ("special",)
                ms.last_special_at = now
                ms.swing_count += 1
            else:
                chosen_toks = ("attack",)
                ms.swing_count += 1
            ms.active_tokens = chosen_toks
            ms.press_until = now + sp["press_sec"]
            ms.next_press = ms.press_until + sp["release_sec"]

        tokens_atk = ms.active_tokens if now < ms.press_until else ()
        if stance == "dodge_first":
            mx, my = normalize_vec(px * 0.9 + rep_x * 0.8 + pull_x, py * 0.9 + rep_y * 0.8 + pull_y)
            mx, my = mx * 0.75, my * 0.75
        elif stance == "high_dps":
            mx, my = normalize_vec(nx * 0.45 + px * 0.35, ny * 0.45 + py * 0.35)
            mx, my = mx * 0.5, my * 0.5
        else:
            mx, my = normalize_vec(px * 0.7 + rep_x * 0.5 + pull_x, py * 0.7 + rep_y * 0.5 + pull_y)
            mx, my = mx * 0.6, my * 0.6
        return {
            "type": "pad",
            "moveX": mx,
            "moveY": my,
            "tokens": tokens_atk,
            "seconds": 0.20,
            "aimDeg": aim_deg,
            "reason": f"attack_{stance}",
        }

    if (not enemies) and is_dungeon_noncombat and nav_room_matches:
        explicit_dungeon_stay = (
            hub_intent_mode == "stay"
            and bool(hub_intent)
            and hub_intent.get("room") == rname_pre
            and hub_intent.get("reason") not in ("interact_dispatched", "room_change_reset")
        )
        if hub_intent_mode in ("follow_ally", "goto_target", "interact", "explore", "attack_target") or explicit_dungeon_stay:
            return _compute_hub_intent_step(
                view,
                plan,
                ms,
                now,
                hub_cfg=hub_cfg,
                preferred_ally_seat=preferred_ally_seat,
                resolved_target=resolved_hi_target,
            )

    rewards = (
        []
        if skip_rewards
        else [r for r in (view.get("rewards") or []) if r.get("interactable", True) and r.get("state") in (None, "present")]
    )
    if rewards:
        rew = rewards[0]
        rdx = float(rew.get("dx") or 0.0)
        rdy = float(rew.get("dy") or 0.0)
        rdist = float(rew.get("dist") or math.hypot(rdx, rdy))
        rname_cur = str(room.get("name") or "")
        rew_hold_key = f"reward:{rname_cur}:{rew.get('key') or rew.get('id') or rew.get('type')}"
        # D107b Arrival Hysteresis: arrive at <= 145px, and once holding for SlowBrain interact,
        # remain strictly stopped as long as still <= IN_REACH_DIST (180px) — zero orb spinning!
        rew_arrived = (rdist <= 145.0) or (ms.arrived_hold_key == rew_hold_key and rdist <= IN_REACH_DIST)
        if rew_arrived:
            ms.arrived_hold_key = rew_hold_key
            ms.rew_best_dist = rdist
            ms.rew_progress_at = now
            ms.avoider.reset_window()
            ms.avoider.observe_pose(hero.get("x"), hero.get("y"), now, actively_navigating=False)
            slow_ok = _slow_interact_authorized(plan, rname_cur, "reward", rew.get("key") or rew.get("id"), view=view, target_dist=rdist)
            if require_slow_interact and not slow_ok and not allow_interact_fallback:
                return {
                    "type": "stop",
                    "reason": "fast_arrived_wait_slow_interact",
                    "_arrivedTarget": {
                        "kind": "reward",
                        "targetId": rew.get("key") or rew.get("id"),
                        "room": rname_cur,
                        "label": f"reward:{rew.get('type')}",
                    },
                }
            if now - ms.last_use_at >= 0.45:
                ms.last_use_at = now
                return {
                    "type": "pad",
                    "moveX": 0.0,
                    "moveY": 0.0,
                    "tokens": ("interact",),
                    "seconds": 0.25,
                    "reason": "use_reward",
                    "_interactBy": "slow_brain" if slow_ok else "fallback",
                }
            return {"type": "stop", "reason": "wait_reward_open"}
        if ms.arrived_hold_key == rew_hold_key and rdist > IN_REACH_DIST:
            ms.arrived_hold_key = None
        ms.avoider.observe_pose(
            hero.get("x"), hero.get("y"), now,
            target_key=f"reward:{rew.get('key') or rew.get('type')}",
            target_dist=rdist,
            actively_navigating=True,
        )
        nx, ny = normalize_vec(rdx, rdy)
        braking_rew = rdist < 240.0
        rew_meta = {
            "key": f"reward:{rew.get('key') or rew.get('type')}",
            "label": f"reward:{rew.get('type')}",
            "x": rew.get("x"),
            "y": rew.get("y"),
            "dist": round(rdist, 1),
        }
        sx, sy, escaping, esc_started = ms.avoider.steer(
            hero.get("x"), hero.get("y"), nx, ny, now,
            target_x=rew.get("x"),
            target_y=rew.get("y"),
            nav_override=None if braking_rew else unstuck_nav_override,
            allow_escape=True,
        )
        if escaping:
            ms.rew_unstuck_until = ms.avoider.escape_until
            ms.rew_unstuck_count = ms.avoider.escape_count
            # D108: Strictly forbid blind Dash in non-combat reward pathfinding/detour
            toks_rew: tuple[str, ...] = ()
            return {
                "type": "pad",
                "moveX": sx,
                "moveY": sy,
                "tokens": toks_rew,
                "seconds": 0.28,
                "aimDeg": screen_angle_deg(sx, sy),
                "reason": "approach_reward_detour",
                "_navTarget": rew_meta,
            }
        # D107b Arrival Braking (<240px): attenuated stick magnitude (0.35..0.65) + short 0.14s pulse -> zero overshoot
        mag_r = max(0.35, min(0.65, (rdist - 90.0) / 220.0)) if braking_rew else 1.0
        return {
            "type": "pad",
            "moveX": sx * mag_r,
            "moveY": sy * mag_r,
            "tokens": (),
            "seconds": 0.14 if braking_rew else 0.28,
            "aimDeg": screen_angle_deg(sx, sy),
            "reason": "approach_reward",
            "_navTarget": rew_meta,
        }

    shop_dec = plan.get("shopDecision")
    shop_items = [s for s in (view.get("shopItems") or []) if s.get("interactable", True)]
    if isinstance(shop_dec, dict) and shop_dec.get("action") == "buy" and shop_items:
        target_shop = shop_items[0]
        wanted_item = shop_dec.get("item")
        for s in shop_items:
            if wanted_item and (s.get("type") == wanted_item or str(s.get("id")) == str(wanted_item)):
                target_shop = s
                break
        sdx = float(target_shop.get("dx") or 0.0)
        sdy = float(target_shop.get("dy") or 0.0)
        sdist = float(target_shop.get("dist") or math.hypot(sdx, sdy))
        shop_hold_key = f"shop:{room.get('name') or ''}:{target_shop.get('id') or target_shop.get('type')}"
        shop_arrived = (sdist <= 145.0) or (ms.arrived_hold_key == shop_hold_key and sdist <= IN_REACH_DIST)
        if shop_arrived:
            ms.arrived_hold_key = shop_hold_key
            ms.avoider.reset_window()
            if now - ms.last_use_at >= 0.55:
                ms.last_use_at = now
                return {"type": "pad", "moveX": 0.0, "moveY": 0.0, "tokens": ("interact",), "seconds": 0.25, "reason": "buy_shop_item"}
            return {"type": "stop", "reason": "wait_shop_buy"}
        if ms.arrived_hold_key == shop_hold_key and sdist > IN_REACH_DIST:
            ms.arrived_hold_key = None
        nx, ny = normalize_vec(sdx, sdy)
        braking_shop = sdist < 240.0
        sx, sy, escaping, esc_started = ms.avoider.steer(
            hero.get("x"), hero.get("y"), nx, ny, now,
            target_x=target_shop.get("x"),
            target_y=target_shop.get("y"),
            nav_override=None if braking_shop else unstuck_nav_override,
            allow_escape=True,
        )
        toks_shop: tuple[str, ...] = ()
        if escaping and esc_started and now - ms.last_dash_at >= 0.65:
            cand_toks = ms.avoider.filter_dash(hero.get("x"), hero.get("y"), sx, sy, ("dash",), now)
            if "dash" in cand_toks:
                ms.last_dash_at = now
                toks_shop = cand_toks
        mag_s = max(0.35, min(0.65, (sdist - 90.0) / 220.0)) if (braking_shop and not escaping) else 1.0
        return {
            "type": "pad",
            "moveX": sx * mag_s,
            "moveY": sy * mag_s,
            "tokens": toks_shop,
            "seconds": 0.14 if (braking_shop and not escaping) else 0.28,
            "aimDeg": screen_angle_deg(sx, sy),
            "reason": "approach_shop_detour" if escaping else "approach_shop",
        }

    door_dec = plan.get("doorDecision")
    unlocked_doors = [d for d in (view.get("doors") or []) if d.get("interactable")]
    if isinstance(door_dec, dict) and door_dec.get("doorId") and unlocked_doors and fast_intent.get("intent") == "vote_door":
        return {"type": "door_vote", "op": "start", "doorId": int(door_dec["doorId"])}

    # D107: Execute FastBrain `steer_dir`/`navigate_to` or SlowBrain `directFast.exploreDirection` in non-hub rooms
    # when enemies/rewards are not yet inside viewport (guided smoothly by 8-direction nearbyClearance radar).
    if not room.get("hubLocal") and not hero.get("blocked") and not modals.get("boon"):
        hx_e, hy_e = hero.get("x"), hero.get("y")
        df_e = plan.get("directFast") if isinstance(plan.get("directFast"), dict) else {}
        cur_rn_e = room.get("name")
        exp_dir_s = (
            str(df_e.get("exploreDirection") or df_e.get("direction") or "").strip().lower()
            if df_e.get("room") in (None, cur_rn_e)
            else ""
        )
        ov_vec = ms.avoider.resolve_nav_override(fast_nav_override, hx_e, hy_e, now)
        des_ex, des_ey = 0.0, 0.0
        if ov_vec is not None:
            des_ex, des_ey = ov_vec[0], ov_vec[1]
        elif exp_dir_s in DIRECTION_HEADING_DEG:
            rad_e = math.radians(DIRECTION_HEADING_DEG[exp_dir_s])
            des_ex, des_ey = math.cos(rad_e), math.sin(rad_e)
        if abs(des_ex) > 1e-4 or abs(des_ey) > 1e-4:
            ms.avoider.observe_pose(hx_e, hy_e, now, target_key="dungeon:explore", actively_navigating=True)
            sx, sy, escaping, _ = ms.avoider.steer(
                hx_e, hy_e, des_ex, des_ey, now,
                nav_override=fast_nav_override,
                allow_escape=True,
            )
            return {
                "type": "pad",
                "moveX": sx,
                "moveY": sy,
                "tokens": (),
                "seconds": 0.26,
                "aimDeg": screen_angle_deg(sx, sy),
                "reason": "explore_room_detour" if escaping else "explore_room",
            }
        # In active coop combat with no enemies yet inside own viewport, regroup smoothly toward ally
        ally_e = view.get("ally")
        if (
            room.get("inCombat")
            and isinstance(ally_e, dict)
            and ally_e.get("alive") is not False
            and float(ally_e.get("dist") or 0.0) > 260.0
        ):
            adx, ady = normalize_vec(float(ally_e.get("dx") or 0.0), float(ally_e.get("dy") or 0.0))
            if abs(adx) > 1e-4 or abs(ady) > 1e-4:
                ms.avoider.observe_pose(hx_e, hy_e, now, target_key="dungeon:ally_regroup", actively_navigating=True)
                sx, sy, escaping, _ = ms.avoider.steer(hx_e, hy_e, adx, ady, now, allow_escape=True)
                return {
                    "type": "pad",
                    "moveX": sx,
                    "moveY": sy,
                    "tokens": (),
                    "seconds": 0.26,
                    "aimDeg": screen_angle_deg(sx, sy),
                    "reason": "combat_regroup_ally_detour" if escaping else "combat_regroup_ally",
                }

    return {"type": "stop", "reason": "idle"}


# ----------------------------------------------------------- Dual-Brain Runner

class DualBrainRunner:
    """Runs Fast Brain + Interruptible Dynamic-Tier Slow Brain + Injected Skills + Voice Stream."""

    def __init__(
        self,
        client: PlayerSeatClient,
        fast_brain: BrainBackend,
        slow_brain: BrainBackend,
        goal: str = "clear_and_boon",
        max_seconds: float = 120.0,
        slow_interval: float = 6.5,
        fast_interval: float = 1.6,
        boon_preview_sec: float = 0.4,
        attach_boon_image: bool = False,
        injected_skills: dict[str, list[str]] | None = None,
        enable_voice: bool = True,
        voice_wav: Path | None = None,
        screenshot_dir: Path | None = None,
        ally_client: PlayerSeatClient | None = None,
        ally_seat: int | None = None,
        persona_name: str | None = None,
        persona_tag: str | None = None,
        persona_role: str | None = None,
        initial_thought: str | None = None,
        initial_combat_tactic: dict[str, Any] | None = None,
        initial_combat_plan: dict[str, Any] | None = None,
        default_strafe_sign: int = 1,
        hub_greet_sec: float = 0.0,
        hub_prerun_delay_sec: float = 0.0,
        hub_lane_bias: float = 0.0,
        victory_hold_sec: float = 3.5,
        require_slow_interact: bool = True,
        interact_fallback_sec: float = 10.0,
        external_stop: threading.Event | None = None,
        on_goal_achieved: Any = None,
        voice_pack: str | None = None,
        voice_playback: str | None = None,
        voice_tts: str | None = None,
        voice_asr: str | None = None,
        voice_trigger: str | None = None,
        voice_dirs: list[str] | tuple[str, ...] | None = None,
        party_voice_url: str | None = None,
        party_voice_log: str | Path | None = None,
        party_voice_rx: str | Path | None = None,
        party_voice_tx: str | Path | None = None,
        party_transport: Any = None,
        voice_output: Any = None,
        asr_backend: Any = None,
        audio_player: Any = None,
        cue_player: Any = None,
        ptt_monitor: Any = None,
        wait_observe_sec: float = 60.0,
        greet_delay_sec: float = 3.0,
        runtime_config: AgentRuntimeConfig | None = None,
        vision_controller: VisionController | None = None,
    ):
        self.client = client
        self.runtime_config: AgentRuntimeConfig = (
            runtime_config.clamp() if isinstance(runtime_config, AgentRuntimeConfig) else load_agent_runtime_config()
        )
        self.ally_client = ally_client
        self.ally_seat: int | None = int(ally_seat) if ally_seat is not None else getattr(ally_client, "seat", None)
        self.ally_motor_state = MotorState()
        self.bb = client.blackboard
        self.fast_brain = fast_brain
        self.slow_brain = slow_brain
        self.goal = goal
        self.max_seconds = float(max_seconds)
        self.wait_observe_sec = max(0.0, float(wait_observe_sec))
        self.greet_delay_sec = float(greet_delay_sec)
        self.slow_interval = float(slow_interval)
        self.fast_interval = float(fast_interval)
        self.boon_preview_sec = max(0.0, float(boon_preview_sec))
        self.attach_boon_image = bool(attach_boon_image)
        self.enable_voice = enable_voice
        self.voice_wav = voice_wav
        self.screenshot_dir = screenshot_dir or (self.bb.root / "screenshots")
        self.screenshot_dir.mkdir(parents=True, exist_ok=True)
        self.vision_controller: VisionController = (
            vision_controller
            if vision_controller is not None
            else VisionController(
                client=self.client,
                config=self.runtime_config.vision,
                screenshot_dir=self.screenshot_dir,
            )
        )
        self._last_voice_query_text: str = ""
        self.persona_name = persona_name
        self.persona_tag = persona_tag
        self.persona_role = persona_role
        self.persona_label: str | None = None
        self._refresh_persona_label()
        self.initial_thought = initial_thought
        self.initial_combat_tactic = dict(initial_combat_tactic) if isinstance(initial_combat_tactic, dict) else None
        self.initial_combat_plan = dict(initial_combat_plan) if isinstance(initial_combat_plan, dict) else None
        self.hub_greet_sec = max(0.0, float(hub_greet_sec))
        self.hub_prerun_delay_sec = max(0.0, float(hub_prerun_delay_sec))
        self.hub_lane_bias = float(hub_lane_bias)
        self.victory_hold_sec = max(0.5, float(victory_hold_sec))
        self.require_slow_interact = bool(require_slow_interact)
        self.interact_fallback_sec = max(0.5, float(interact_fallback_sec))
        self.external_stop = external_stop
        self.on_goal_achieved = on_goal_achieved

        self._stop = threading.Event()
        self._slow_wake = threading.Event()
        self._slow_lock = threading.Lock()
        self._pending_slow_trigger: str | None = None
        self._pending_slow_priority: int = -1
        self._pending_slow_shot: str | None = None
        self._pending_slow_arrived: dict[str, Any] | None = None
        self._pending_slow_game_events: list[dict[str, Any]] = []
        self._pending_is_steer: bool = False
        self._active_slow_trigger: str | None = None
        self._active_slow_priority: int = -1
        self._last_game_event_seq: int | None = None
        self._coalesced_game_events: list[dict[str, Any]] = []
        self._coalesce_deadline: float = 0.0
        self._event_coalesce_sec: float = EVENT_COALESCE_SEC

        self._view_lock = threading.Lock()
        self._latest_view: dict[str, Any] | None = None
        self._latest_nav_target: dict[str, Any] = {}
        self._session_start_mono: float = time.monotonic()
        self._room_key: tuple[str, int | None] | None = None
        self._room_enter_mono: float = self._session_start_mono
        self._last_slow_turn_mono: float | None = None
        self._last_ally_voice_mono: float | None = None
        self._ally_motion_state: dict[str, dict[str, Any]] = {}
        self._fast_intent: dict[str, Any] = {
            "tool": "combat_engage",
            "intent": "engage",
            "attackKind": "combo",
            "strafeSign": 1 if int(default_strafe_sign) >= 0 else -1,
        }
        self._fast_tool_feedback: list[dict[str, Any]] = []
        # Objective damage-efficiency (eta_dmg) rolling tracker for Fast Brain
        self._dmg_samples: list[tuple[float, float, int]] = []  # (t, total_enemy_hp, attacks_sent)
        self._attack_cmds_sent: int = 0
        # Frame history for side-by-side [t-3s | now] comparison screenshots
        self._frame_history: list[tuple[float, dict[str, Any]]] = []

        self.motor_state = MotorState(
            strafe_sign=1 if int(default_strafe_sign) >= 0 else -1,
            hub_unstuck_sign=1 if int(default_strafe_sign) >= 0 else -1,
        )
        self.voice_thread: VoiceStreamThread | None = None
        self.voice_bridge: voice_io.VoiceIOBridge | None = None
        self.voice_output: voice_io.VoiceOutput | None = voice_output
        self._owns_voice_output: bool = False
        self.voice_router: pvb.TTSTierRouter = pvb.TTSTierRouter(())
        self.party_voice_bus: pvb.PartyVoiceBus | None = None
        self._injected_party_transport: Any = party_transport
        self._owns_party_transport: bool = False
        self._injected_asr_backend: Any = asr_backend
        self._audio_player: Any = audio_player
        self._cue_player: Any = cue_player
        self._injected_ptt_monitor: Any = ptt_monitor
        self._ptt_fallback_stop = threading.Event()
        self._ptt_fallback_thread: threading.Thread | None = None

        requested_pack = (
            voice_pack
            if voice_pack is not None
            else os.environ.get("H2T_VOICE_PACK", "moyuan_guide")
        )
        self.voice_pack_obj, self._voice_pack_fallback = pvb.resolve_voice_pack(
            requested_pack,
            extra_dirs=voice_dirs or (),
            default_id="moyuan_guide",
        )
        raw_playback = (
            voice_playback
            if voice_playback is not None
            else os.environ.get("H2T_VOICE_PLAYBACK", "agents_only")
        )
        norm_playback = str(raw_playback or "agents_only").strip().lower()
        self.voice_playback: str = norm_playback if norm_playback in pvb.PLAYBACK_MODES else "agents_only"
        if voice_output is not None:
            self.voice_tts_mode = "custom"
            self.voice_tts_resolved = getattr(getattr(voice_output, "backend", None), "name", "custom")
        elif voice_tts is not None:
            self.voice_tts_mode = str(voice_tts).strip().lower() or "auto"
            self.voice_tts_resolved = self.voice_tts_mode
        elif not enable_voice:
            self.voice_tts_mode = "off"
            self.voice_tts_resolved = "off"
        else:
            self.voice_tts_mode = str(os.environ.get("H2T_VOICE_TTS", "edge")).strip().lower() or "edge"
            self.voice_tts_resolved = self.voice_tts_mode

        raw_asr = voice_asr if voice_asr is not None else os.environ.get("H2T_VOICE_ASR", "auto")
        self.voice_asr_mode: str = str(raw_asr or "auto").strip().lower()
        self.voice_asr_resolved: str = "off" if (not enable_voice or self.voice_asr_mode == "off") else self.voice_asr_mode
        raw_trig = voice_trigger if voice_trigger is not None else os.environ.get("H2T_VOICE_TRIGGER", "ptt")
        norm_trig = str(raw_trig or "ptt").strip().lower()
        self.voice_trigger_mode: str = norm_trig if norm_trig in ("ptt", "vad", "both") else "ptt"
        self.party_voice_url: str | None = party_voice_url or os.environ.get("H2T_PARTY_VOICE_URL") or None
        self.party_voice_log: Path | None = (
            Path(party_voice_log)
            if party_voice_log
            else (Path(os.environ["H2T_PARTY_VOICE_LOG"]) if os.environ.get("H2T_PARTY_VOICE_LOG") else None)
        )
        self.party_voice_rx: Path | None = (
            Path(party_voice_rx)
            if party_voice_rx
            else (Path(os.environ["H2T_PARTY_VOICE_RX"]) if os.environ.get("H2T_PARTY_VOICE_RX") else None)
        )
        self.party_voice_tx: Path | None = (
            Path(party_voice_tx)
            if party_voice_tx
            else (Path(os.environ["H2T_PARTY_VOICE_TX"]) if os.environ.get("H2T_PARTY_VOICE_TX") else None)
        )
        self._last_spoken_text: str = ""
        self._last_spoken_at: float = -100.0
        self._last_partial_steer_at: float = -100.0
        self._last_party_reply_to: str | None = None
        self._last_party_depth: int = 0
        self._local_published_human_utterances: set[str] = set()
        self._local_published_human_queue: deque[str] = deque(maxlen=256)
        self._active_ptt_utterance_id: str | None = None
        self._ptt_interim_seq: int = 0
        self._voice_lock = threading.Lock()

        self.stats: dict[str, Any] = {
            "seat": client.seat,
            "persona": persona_name or "gemini_community",
            "fastModel": getattr(fast_brain, "model_id", FAST_MODEL_DEFAULT),
            "slowModel": getattr(slow_brain, "model_id", SLOW_MODEL_DEFAULT),
            "injectedSkills": injected_skills or {"fast": [], "slow": []},
            "steerMode": getattr(slow_brain, "steer_mode", "session/cancel+preempt"),
            "steersSent": 0,
            "staleCancelled": 0,
            "fastCalls": 0,
            "fastOk": 0,
            "fastLatenciesMs": [],
            "fastOutputTokens": 0,
            "fastToolsExecuted": {},
            "fastToolsRejected": 0,
            "slowCalls": 0,
            "slowOk": 0,
            "slowLatenciesMs": [],
            "slowOutputTokens": 0,
            "slowModelCounts": {},
            "slowModelSwitches": 0,
            "combatSlowLatenciesMs": [],
            "decisionSlowLatenciesMs": [],
            "stancesObserved": [],
            "thoughtsShown": [],
            "overheadObstacleIds": [],
            "padCommandsSent": 0,
            "allyPadCommandsSent": 0,
            "screenshotsCaptured": 0,
            "comparisonScreenshotsCaptured": 0,
            "visionPushTriggers": 0,
            "visionSelfTunes": 0,
            "gatherWaitTriggers": 0,
            "slowToolsExecuted": 0,
            "hubIntentChanges": 0,
            "slowInteractsExecuted": 0,
            "fallbackInteractsExecuted": 0,
            "dashBlockedCount": 0,
            "gameEventsProcessed": 0,
            "eventSteersTriggered": 0,
            "bannerHudTriggers": 0,
            "bannerPlacesSeen": [],
            "voiceSegmentsSeen": 0,
            "voicePack": self.voice_pack_obj.id,
            "voicePlayback": self.voice_playback,
            "voiceTtsBackend": self.voice_tts_resolved,
            "voiceSpokenCount": 0,
            "sessionGreeted": False,
            "partyVoiceSent": 0,
            "partyVoiceReceived": 0,
            "hubMainSeen": False,
            "hubPreRunSeen": False,
            "hubPreRunBounces": 0,
            "hubDepartPressed": False,
            "dungeonRoomsEntered": [],
            "roomIntroSeen": False,
            "roomIntroFn": None,
            "roomIntroBanner": None,
            "sawCombat": False,
            "roomCleared": False,
            "rewardInteracted": False,
            "boonModalSeen": False,
            "boonModalOpenedAt": None,
            "boonDecisionReadyAt": None,
            "boonClickedAt": None,
            "boonDecisionE2ESec": None,
            "boonDecision": None,
            "boonChosen": False,
            "boonGranted": None,
            "controlLockEvents": 0,
            "controlUnlockEvents": 0,
            "controlSituation": "已恢复可操作",
            "timeline": [],
            "goalAchieved": False,
            "stopReason": "",
        }
        self._requested_boon_ops: set[str] = set()
        self._initial_grant_seq: int | None = None
        self._visited_places: set[str] = set()
        self._control_situation: str = "已恢复可操作"

    def _refresh_persona_label(self) -> None:
        if self.persona_name and self.persona_role:
            self.persona_label = f"席位{self.client.seat}「{self.persona_name}」（{self.persona_role}）"
        elif self.persona_name:
            self.persona_label = f"席位{self.client.seat}「{self.persona_name}」"
        else:
            self.persona_label = None

    def _sync_seat_stats(self) -> None:
        if self.client.seat != self.stats.get("seat"):
            self.stats["seat"] = self.client.seat
            self._refresh_persona_label()

    def _log(self, msg: str) -> None:
        ts = time.strftime("%H:%M:%S")
        prefix = f"[S{self.client.seat}:{self.persona_tag}]" if self.persona_tag else f"[S{self.client.seat}]"
        line = f"[{ts}] {prefix} {msg}"
        try:
            print(line, flush=True)
        except UnicodeEncodeError:
            enc = getattr(sys.stdout, "encoding", None) or "ascii"
            safe = line.encode(enc, errors="replace").decode(enc, errors="replace")
            print(safe, flush=True)
        self.stats["timeline"].append({"ts": round(time.time(), 2), "msg": msg})

    def _show_thought(self, text: str, stance: str, trigger: str, ttl: float = 20.0,
                      model: str | None = None, latency_ms: Any = None, combat_stance: str | None = None,
                      speak: bool = True, speech_text: str | None = None) -> str:
        formatted = format_overhead_thought(text, stance, persona_tag=self.persona_tag)
        if not formatted:
            return ""
        self.client.set_thought(formatted, stance=stance, ttl=ttl, persona_tag=self.persona_tag)
        self.bb.post_duo_thought(
            seat=self.client.seat,
            persona=self.persona_name or f"Seat{self.client.seat}",
            trigger=trigger,
            text=formatted,
            stance=stance,
        )
        entry: dict[str, Any] = {
            "ts": round(time.time(), 2),
            "trigger": trigger,
            "stance": stance,
            "combatStance": combat_stance or stance,
            "text": formatted,
        }
        if model is not None:
            entry["model"] = model
        if latency_ms is not None:
            entry["latencyMs"] = latency_ms
        self.stats["thoughtsShown"].append(entry)
        if speak and trigger != "startup":
            # Speak the full natural text (not the overhead bubble string, which
            # is truncated with '...' and stripped to the in-game font atlas).
            raw_speak = speech_text if speech_text is not None else text
            self._speak_agent_reply(raw_speak, trigger=trigger)
        return formatted

    def _clean_speech_text(self, text: str) -> str:
        raw = str(text or "").strip()
        raw = re.sub(r"^\([^)]{1,24}\)\s*", "", raw).strip()
        return raw

    def _speak_agent_reply(self, text: str, trigger: str = "slow") -> bool:
        """Speak the Agent's reply via VoiceOutput (using its VoicePack) and broadcast to PartyVoiceBus."""
        speech = self._clean_speech_text(text)
        if not speech:
            return False
        now = time.monotonic()
        with self._voice_lock:
            if speech == self._last_spoken_text and (now - self._last_spoken_at) < 4.0:
                return False
            if trigger not in ("urgent_voice", "voice_command", "boon_modal", "room_clear", "session_greet") and (now - self._last_spoken_at) < 0.8:
                return False
            self._last_spoken_text = speech
            self._last_spoken_at = now
            reply_to = self._last_party_reply_to if trigger in ("urgent_voice", "voice_command") else None
            depth = min(pvb.MAX_DEPTH, self._last_party_depth + 1) if reply_to else 0
            if reply_to:
                self._last_party_reply_to = None
                self._last_party_depth = 0

        prio = 2 if trigger in ("urgent_voice", "voice_command", "session_greet") else 1
        if self.party_voice_bus is not None:
            try:
                msg = self.party_voice_bus.agent_say(
                    self.client.seat,
                    speech,
                    reply_to=reply_to,
                    depth=depth,
                    tts_priority=prio,
                )
                if msg is not None:
                    self.stats["partyVoiceSent"] = int(self.party_voice_bus.stats.get("finals_sent", 0))
                    if self.voice_output is not None and self.party_voice_bus.should_speak(msg):
                        self.stats["voiceSpokenCount"] = max(
                            int(self.stats.get("voiceSpokenCount", 0)) + 1,
                            int(self.voice_output.spoken_count),
                        )
                    return True
            except Exception as exc:
                self._log(f"PartyVoiceBus agent_say degraded: {exc}")

        if self.voice_output is not None and self.voice_playback != "off":
            prio = 2 if trigger in ("urgent_voice", "voice_command", "session_greet") else 1
            try:
                req_id = self.voice_output.speak(speech, seat=self.client.seat, priority=prio)
                if req_id:
                    self.stats["voiceSpokenCount"] = max(
                        int(self.stats.get("voiceSpokenCount", 0)) + 1,
                        int(self.voice_output.spoken_count),
                    )
                    return True
            except Exception as exc:
                self._log(f"VoiceOutput speak degraded: {exc}")
        return False

    @staticmethod
    def _truncate_utf8(text: str, max_bytes: int = 64) -> str:
        cleaned = pvb._clean_line(text, limit=max_bytes)
        if not cleaned:
            return ""
        out_chars: list[str] = []
        used = 0
        for ch in cleaned:
            ch_len = len(ch.encode("utf-8"))
            if used + ch_len > max_bytes:
                break
            out_chars.append(ch)
            used += ch_len
        return "".join(out_chars).strip()

    def _resolve_human_party_seat_and_name(self) -> tuple[int, str]:
        with self._view_lock:
            view = dict(self._latest_view) if isinstance(self._latest_view, dict) else {}
        allies = view.get("allies") if isinstance(view.get("allies"), list) else []
        self_seat = int(getattr(self.client, "seat", 0) or 0)

        def _valid_human_seat(raw: Any) -> int | None:
            try:
                val = int(raw)
            except (TypeError, ValueError):
                return None
            if 1 <= val <= pvb.MAX_SEAT and val != self_seat:
                return val
            return None

        human_seat = _valid_human_seat(self.ally_seat)
        if human_seat is None:
            human_seat = _valid_human_seat(getattr(self.ally_client, "seat", None))

        candidate_name = ""
        for entry in allies:
            if not isinstance(entry, dict):
                continue
            seat_num = _valid_human_seat(entry.get("seat"))
            if seat_num is None:
                continue
            if human_seat is None:
                human_seat = seat_num
            if seat_num == human_seat and not candidate_name:
                raw_name = (
                    entry.get("senderName")
                    or entry.get("name")
                    or entry.get("persona")
                    or ""
                )
                candidate_name = self._truncate_utf8(str(raw_name), 64)
                if candidate_name:
                    break

        if human_seat is None:
            human_seat = 1 if self_seat != 1 else 2
        if not candidate_name:
            candidate_name = "你"
        return human_seat, self._truncate_utf8(candidate_name, 64) or "你"

    def _ensure_human_party_participant(self, seat: int, sender_name: str) -> None:
        bus = self.party_voice_bus
        if bus is None:
            return
        seat = int(seat)
        with bus._lock:
            already = seat in bus.local
        if already:
            return
        bus.add_participant(
            seat=seat,
            sender_name=sender_name,
            pack=self.voice_pack_obj,
            kind="human",
            announce=True,
        )

    def _remember_local_human_utterance(self, uid: str) -> None:
        with self._voice_lock:
            if uid in self._local_published_human_utterances:
                return
            if len(self._local_published_human_queue) == self._local_published_human_queue.maxlen:
                evicted = self._local_published_human_queue.popleft()
                self._local_published_human_utterances.discard(evicted)
            self._local_published_human_queue.append(uid)
            self._local_published_human_utterances.add(uid)

    def _on_party_voice_message(self, notice: pvb.AgentNotice) -> str | None:
        """PartyVoiceBus callback: inject remote teammate final line into Blackboard and trigger SlowBrain."""
        m = notice.message
        with self._voice_lock:
            if m.utterance_id in self._local_published_human_utterances:
                return None
        self.stats["partyVoiceReceived"] = int(self.stats.get("partyVoiceReceived", 0)) + 1
        with self._voice_lock:
            self._last_party_reply_to = m.utterance_id
            self._last_party_depth = int(m.depth)
        direct_human = m.source in ("voice", "text")
        is_urgent = bool(notice.addressed or direct_human)
        self.bb.push_event(
            kind="party_chat",
            summary=f"[party_chat] {m.sender_name}: {m.text}",
            data={
                "agentSeat": notice.agent_seat,
                "addressed": notice.addressed,
                "mentions": list(notice.mentions),
                **m.to_dict(),
            },
            priority="urgent" if is_urgent else "normal",
        )
        trig = "urgent_voice" if notice.addressed else "voice_command"
        if trig == "urgent_voice" and self.voice_output is not None:
            try:
                self.voice_output.interrupt(reason="user_voice")
            except Exception:
                pass
        with self._voice_lock:
            self._last_voice_query_text = str(m.text or "")
            self._last_ally_voice_mono = time.monotonic()
        shot_path = self._capture_voice_frame_if_needed(m.text, reason=trig)
        self._log(f"PartyVoice RX seat={m.seat} {m.sender_name} (addressed={notice.addressed}): {m.text}")
        self._trigger_slow(trig, screenshot_path=shot_path)
        return None

    def _update_temporal_state(self, view: dict[str, Any], now: float) -> None:
        """Track room dwell duration and per-ally stationary duration from live snapshots."""
        room = view.get("room") if isinstance(view.get("room"), dict) else {}
        rname = str(room.get("name") or "")
        rinst = room.get("inst") if isinstance(room.get("inst"), int) else None
        rkey = (rname, rinst)
        if rname and rkey != self._room_key:
            self._room_key = rkey
            self._room_enter_mono = now
            self._ally_motion_state.clear()

        eps_px = float(self.runtime_config.perception.ally_move_speed_eps_px)
        allies = view.get("allies") if isinstance(view.get("allies"), list) else []
        for idx, entry in enumerate(allies):
            if not isinstance(entry, dict):
                continue
            seat = entry.get("seat")
            key = f"seat:{seat}" if seat is not None else f"idx:{idx}"
            ax = entry.get("x")
            ay = entry.get("y")
            if not isinstance(ax, (int, float)) or not isinstance(ay, (int, float)):
                continue
            ax_f, ay_f = float(ax), float(ay)
            prev = self._ally_motion_state.get(key)
            spd = entry.get("speed")
            moving = bool(entry.get("moving")) or (isinstance(spd, (int, float)) and float(spd) >= eps_px)
            if prev is None:
                self._ally_motion_state[key] = {"x": ax_f, "y": ay_f, "moved_mono": now}
            else:
                moved_dist = math.hypot(ax_f - float(prev["x"]), ay_f - float(prev["y"]))
                if moving or moved_dist >= eps_px:
                    prev["x"] = ax_f
                    prev["y"] = ay_f
                    prev["moved_mono"] = now

    def _build_time_context(self, view: dict[str, Any], now: float) -> dict[str, Any]:
        """Build real-time temporal and ally-dwell context for SlowBrain."""
        with self._view_lock:
            session_sec = max(0.0, now - self._session_start_mono)
            room_dwell_sec = max(0.0, now - self._room_enter_mono)
            since_last_turn = (
                max(0.0, now - self._last_slow_turn_mono)
                if self._last_slow_turn_mono is not None
                else None
            )
            motion_snapshot = {k: dict(v) for k, v in self._ally_motion_state.items()}
        with self._voice_lock:
            since_ally_voice = (
                max(0.0, now - self._last_ally_voice_mono)
                if self._last_ally_voice_mono is not None
                else None
            )
            since_last_spoken = (
                max(0.0, now - self._last_spoken_at)
                if self._last_spoken_at > 0.0
                else None
            )

        ally_idle: list[dict[str, Any]] = []
        allies = view.get("allies") if isinstance(view.get("allies"), list) else []
        for idx, entry in enumerate(allies):
            if not isinstance(entry, dict):
                continue
            seat = entry.get("seat")
            key = f"seat:{seat}" if seat is not None else f"idx:{idx}"
            st = motion_snapshot.get(key)
            idle_sec = max(0.0, now - float(st["moved_mono"])) if st is not None else 0.0
            label = str(entry.get("name") or (f"Seat{seat}" if seat is not None else f"Ally{idx + 1}"))
            near_obj = entry.get("nearInteractable")
            near_name = None
            if isinstance(near_obj, dict):
                near_name = near_obj.get("displayName") or near_obj.get("name") or near_obj.get("kind")
            elif isinstance(near_obj, str) and near_obj.strip():
                near_name = near_obj.strip()
            ally_idle.append(
                {
                    "seat": seat,
                    "label": label,
                    "idleSec": round(idle_sec, 1),
                    "nearInteractable": near_name,
                    "distPx": entry.get("dist"),
                    "dir": entry.get("dir"),
                    "sameMap": entry.get("sameMap"),
                    "hubMap": entry.get("hubMap"),
                }
            )

        return {
            "localTime": time.strftime("%H:%M"),
            "sessionSec": round(session_sec, 1),
            "roomDwellSec": round(room_dwell_sec, 1),
            "sinceLastTurnSec": round(since_last_turn, 1) if since_last_turn is not None else None,
            "sinceLastSpokenSec": round(since_last_spoken, 1) if since_last_spoken is not None else None,
            "sinceAllyVoiceSec": round(since_ally_voice, 1) if since_ally_voice is not None else None,
            "allyIdle": ally_idle,
        }

    def _capture_voice_frame_if_needed(self, text: str | None, *, reason: str = "urgent_voice") -> str | None:
        vc = getattr(self, "vision_controller", None)
        if vc is None or not vc.config.enabled:
            return None
        mode = vc.config.voice_vision_mode
        if mode == "off":
            return None
        if mode == "always" or (mode == "auto" and _is_visual_voice_query(text)):
            shot = vc.get_fresh_frame(force_capture=True, reason=reason)
            if shot.get("ok") and shot.get("path"):
                self.stats["screenshotsCaptured"] += 1
                return str(shot["path"])
        return None

    def _on_voice_io_steer(self, payload: dict[str, Any]) -> None:
        """StreamingVoiceInput callback: low-latency partial steer & final voice trigger."""
        kind = str(payload.get("kind") or "")
        text = str(payload.get("text") or "").strip()
        if not text:
            return
        now = time.monotonic()
        if kind == "user_voice_partial":
            cleaned_p = voice_io.clean_asr_transcript(text)
            if not cleaned_p:
                return
            if (now - self._last_partial_steer_at) >= 0.45:
                self._last_partial_steer_at = now
                if self.voice_output is not None:
                    try:
                        self.voice_output.interrupt(reason="user_voice_partial")
                    except Exception:
                        pass
                # In PTT mode, wait for the final transcript upon key release so
                # mid-sentence fragments never fire a duplicate SlowBrain reply.
                if self.voice_trigger_mode != "ptt":
                    self._trigger_slow("urgent_voice")
        elif kind == "user_voice":
            cleaned = voice_io.clean_asr_transcript(text)
            if not cleaned:
                self._log(f"[ASR] filtered noise/short fragment: {text!r}")
                return
            if self.voice_output is not None:
                try:
                    self.voice_output.interrupt(reason="user_voice")
                except Exception:
                    pass
            self._log(f'[ASR] heard: "{cleaned}"')
            self._show_thought(f"收到: {cleaned}", stance="balanced", trigger="asr_heard", ttl=8.0, speak=False)
            self.stats["voiceSegmentsSeen"] = int(self.stats.get("voiceSegmentsSeen", 0)) + 1

            bus = self.party_voice_bus
            if bus is not None:
                try:
                    human_seat, human_name = self._resolve_human_party_seat_and_name()
                    self._ensure_human_party_participant(human_seat, human_name)
                    raw_uid = str(payload.get("utterance_id") or "").strip()
                    if raw_uid and pvb.UTTERANCE_RE.match(raw_uid):
                        human_uid = raw_uid
                    else:
                        human_uid = bus.make_utterance_id(human_seat)
                    self._remember_local_human_utterance(human_uid)
                    with self._voice_lock:
                        self._last_party_reply_to = human_uid
                        self._last_party_depth = 0
                        active_ptt_uid = self._active_ptt_utterance_id
                        self._active_ptt_utterance_id = None
                    if active_ptt_uid:
                        try:
                            bus.publish_interim(
                                human_seat,
                                active_ptt_uid,
                                "",
                                done=True,
                                sender_name=human_name,
                            )
                        except Exception:
                            pass
                    bus.publish_final(
                        human_seat,
                        human_uid,
                        cleaned,
                        source="voice",
                        sender_name=human_name,
                        speak_local=False,
                    )
                    self.stats["partyVoiceSent"] = int(bus.stats.get("finals_sent", 0))
                except Exception as exc:
                    self._log(f"PartyVoiceBus human final degraded: {exc}")

            with self._voice_lock:
                self._last_voice_query_text = cleaned
                self._last_ally_voice_mono = time.monotonic()
            if self.voice_trigger_mode == "ptt" or not payload.get("duplicate_of_partial"):
                shot_path = self._capture_voice_frame_if_needed(cleaned, reason="urgent_voice")
                self._trigger_slow("urgent_voice", screenshot_path=shot_path)

    def _on_ptt_change(self, active: bool) -> None:
        trig_btn = ""
        if self.voice_bridge is not None:
            trig_btn = str(getattr(self.voice_bridge.input.ptt, "last_trigger_button", "") or "")
        suffix = f" ({trig_btn})" if trig_btn else ""
        bus = self.party_voice_bus
        if active:
            voice_io.play_ptt_cue_async("start", player=self._cue_player)
            self._log(f"[PTT] ON{suffix} -> listening...")
            self._show_thought("正在听你说...", stance="balanced", trigger="ptt_on", ttl=8.0, speak=False)
            if bus is not None:
                try:
                    human_seat, human_name = self._resolve_human_party_seat_and_name()
                    self._ensure_human_party_participant(human_seat, human_name)
                    with self._voice_lock:
                        self._ptt_interim_seq += 1
                        seq = self._ptt_interim_seq
                        ptt_uid = bus.make_utterance_id(human_seat, f"ptt{seq}-{int(time.monotonic() * 1000) % 100000}")
                        self._active_ptt_utterance_id = ptt_uid
                    bus.publish_interim(
                        human_seat,
                        ptt_uid,
                        "正在收音...",
                        done=False,
                        sender_name=human_name,
                    )
                except Exception as exc:
                    self._log(f"PartyVoiceBus PTT start interim degraded: {exc}")
        else:
            voice_io.play_ptt_cue_async("stop", player=self._cue_player)
            self._log(f"[PTT] OFF{suffix}")
            if bus is not None:
                try:
                    with self._voice_lock:
                        ptt_uid = self._active_ptt_utterance_id
                        self._active_ptt_utterance_id = None
                    if ptt_uid:
                        human_seat, human_name = self._resolve_human_party_seat_and_name()
                        self._ensure_human_party_participant(human_seat, human_name)
                        bus.publish_interim(
                            human_seat,
                            ptt_uid,
                            "",
                            done=True,
                            sender_name=human_name,
                        )
                except Exception as exc:
                    self._log(f"PartyVoiceBus PTT stop interim degraded: {exc}")

    def _start_ptt_fallback_loop(self, reason: str, bubble_msg: str) -> None:
        if self._ptt_fallback_thread is not None and self._ptt_fallback_thread.is_alive():
            return
        self._ptt_fallback_stop.clear()
        cfg = voice_io.VoiceInputConfig()
        mon = self._injected_ptt_monitor or voice_io.PTTKeyMonitor(
            keys=cfg.ptt_keys,
            gamepad_buttons=cfg.ptt_gamepad_buttons,
        )

        def _loop() -> None:
            prev_pressed = False
            last_err_at = -100.0
            while not self._ptt_fallback_stop.is_set() and not self._stop.is_set():
                try:
                    detail = mon.poll_channel_detail() if hasattr(mon, "poll_channel_detail") else (
                        (mon.poll_channel(), getattr(mon, "last_trigger_button", None))
                        if mon.is_pressed()
                        else None
                    )
                    pressed = detail is not None
                    if pressed and not prev_pressed:
                        now = time.monotonic()
                        if (now - last_err_at) >= 2.5:
                            last_err_at = now
                            trig = (detail[1] or detail[0] or "PTT") if detail else "PTT"
                            voice_io.play_ptt_cue_async("error", player=self._cue_player)
                            self._log(f"[PTT] pressed ({trig}), but voice input unavailable ({reason})")
                            self._show_thought(
                                bubble_msg,
                                stance="balanced",
                                trigger="ptt_unavailable",
                                ttl=6.0,
                                speak=False,
                            )
                    prev_pressed = pressed
                except Exception:
                    pass
                self._ptt_fallback_stop.wait(timeout=0.05)

        self._ptt_fallback_thread = threading.Thread(
            target=_loop,
            name=f"h2t-ptt-fallback-s{self.client.seat}",
            daemon=True,
        )
        self._ptt_fallback_thread.start()

    def _start_voice_pipeline(self) -> None:
        """Initialize VoicePack TTS output, optional PartyVoiceBus, and streaming voice input cleanly."""
        if self._voice_pack_fallback:
            self._log(f"VoicePack requested not found; safely fell back to builtin '{self.voice_pack_obj.id}'")

        agent_name = self.persona_name or self.voice_pack_obj.name or f"Seat{self.client.seat}"
        if self.voice_output is None:
            try:
                out, router, resolved = pvb.build_tts_output(
                    self.voice_tts_mode,
                    pack=self.voice_pack_obj,
                    seat=self.client.seat,
                    sender_name=agent_name,
                    audio_player=self._audio_player,
                    auto_start=True,
                )
                self.voice_output = out
                self.voice_router = router
                self.voice_tts_resolved = resolved
                self._owns_voice_output = out is not None
            except Exception as exc:
                self._log(f"VoiceOutput init degraded to off: {exc}")
                self.voice_output = None
                self.voice_router = pvb.TTSTierRouter(())
                self.voice_tts_resolved = "unavailable"
        else:
            self.voice_router = pvb.TTSTierRouter(pvb.TTS_TIERS)
            if self.client.seat >= 1:
                sv = pvb.SeatVoice.from_pack(self.client.seat, agent_name, self.voice_pack_obj, kind="agent")
                prof = self.voice_router.profile_for(sv)
                if prof is not None:
                    self.voice_output.set_profile(self.client.seat, prof)
        self.stats["voiceTtsBackend"] = self.voice_tts_resolved
        if self.voice_output is not None and not getattr(self.voice_output, "_h2t_end_log_hooked", False):
            prev_end_cb = getattr(self.voice_output, "on_utterance_end", None)

            def _on_tts_end(meta: dict[str, Any]) -> None:
                if callable(prev_end_cb):
                    try:
                        prev_end_cb(meta)
                    except Exception:
                        pass
                completed = bool(meta.get("completed"))
                backend = meta.get("backend") or meta.get("tts_tier") or self.voice_tts_resolved
                dur_s = meta.get("duration_sec")
                gen_s = meta.get("gen_sec")
                ttfa_s = meta.get("ttfa_sec")
                err = meta.get("error")
                preview = str(meta.get("text") or "")[:40]
                ttfa_part = f" ttfa={ttfa_s}s" if ttfa_s is not None else ""
                if err:
                    self._log(
                        f"VoiceOutput end: completed={completed} backend={backend}{ttfa_part} error={err} text={preview!r}"
                    )
                else:
                    self._log(
                        f"VoiceOutput end: completed={completed} backend={backend}{ttfa_part} "
                        f"duration={dur_s}s gen={gen_s}s text={preview!r}"
                    )

            self.voice_output.on_utterance_end = _on_tts_end
            setattr(self.voice_output, "_h2t_end_log_hooked", True)
        if self.voice_output is not None:
            self._log(
                f"VoiceOutput ready seat={self.client.seat} pack={self.voice_pack_obj.id} "
                f"playback={self.voice_playback} tts={self.voice_tts_resolved}"
            )

        # Optional cross-machine PartyVoiceBus
        transport: Any = self._injected_party_transport
        if transport is None:
            try:
                if self.party_voice_url:
                    transport = pvb.AuthorityWebTransport(
                        self.party_voice_url,
                        endpoint_id=f"agent-s{self.client.seat}",
                        start_background=True,
                    )
                    self._owns_party_transport = True
                elif self.party_voice_rx and self.party_voice_tx:
                    transport = pvb.ClientRelayFileTransport(
                        self.party_voice_rx,
                        self.party_voice_tx,
                        endpoint_id=f"agent-s{self.client.seat}",
                        start_background=False,
                    )
                    self._owns_party_transport = True
                elif self.party_voice_log:
                    pvb.check_safe_voice_path(self.party_voice_log)
                    transport = pvb.JsonlFileTransport(
                        self.party_voice_log,
                        endpoint_id=f"agent-s{self.client.seat}",
                        from_start=True,
                    )
                    self._owns_party_transport = True
            except Exception as exc:
                self._log(f"PartyVoiceBus transport init degraded: {exc}")
                transport = None

        if transport is not None:
            if self.client.seat < 1:
                self._log(
                    f"PartyVoiceBus skipped: unresolved seat={self.client.seat} (< 1); "
                    "cannot join party voice until a valid seat (1..16) is assigned."
                )
                if self._owns_party_transport:
                    try:
                        transport.close()
                    except Exception:
                        pass
                    self._owns_party_transport = False
            else:
                self.party_voice_bus = pvb.PartyVoiceBus(
                    transport,
                    playback=pvb.PlaybackPolicy(mode=self.voice_playback),
                    voice_output=self.voice_output,
                    router=self.voice_router,
                )
                raw_aliases = [
                    self.persona_name or "",
                    self.persona_tag or "",
                    self.voice_pack_obj.name,
                    f"seat{self.client.seat}",
                ]
                aliases = tuple(dict.fromkeys(a.strip() for a in raw_aliases if a and a.strip()))
                self.party_voice_bus.add_participant(
                    seat=self.client.seat,
                    sender_name=agent_name,
                    pack=self.voice_pack_obj,
                    kind="agent",
                    aliases=aliases,
                    on_message=self._on_party_voice_message,
                    notify="all",
                )
                self.party_voice_bus.join()
                self._log(
                    f"PartyVoiceBus attached seat={self.client.seat} pack={self.voice_pack_obj.id} "
                    f"playback={self.voice_playback} tts={self.voice_tts_resolved}"
                )

        # Streaming voice input (voice_io.attach_to_blackboard) with PTT cues & fallback feedback
        if self.enable_voice:
            asr_obj = self._injected_asr_backend
            asr_resolved = "custom" if asr_obj is not None else "off"
            if asr_obj is None and self.voice_asr_mode != "off":
                try:
                    asr_obj, asr_resolved = pvb.build_asr_backend(self.voice_asr_mode)
                except Exception as exc:
                    self._log(f"ASR init degraded: {exc}")
                    asr_obj, asr_resolved = None, "unavailable"
            self.voice_asr_resolved = asr_resolved

            try:
                dev_info = voice_io.list_audio_devices()
                mic_inputs = list(dev_info.get("inputs") or [])
            except Exception:
                mic_inputs = []
            is_mock_test_bridge = self.voice_asr_mode == "mock" and self._injected_asr_backend is not None
            has_mic = bool(mic_inputs) or (self.voice_wav is not None) or is_mock_test_bridge

            if self.voice_asr_mode == "off" and self._injected_asr_backend is None:
                unavail_reason = "asr_off"
                can_listen = False
            elif not has_mic:
                unavail_reason = "no_microphone"
                can_listen = False
            elif asr_obj is None:
                unavail_reason = f"asr_{self.voice_asr_resolved}"
                can_listen = False
            else:
                unavail_reason = "ok"
                can_listen = True

            if can_listen:
                try:
                    out_for_bridge = self.voice_output
                    if out_for_bridge is None:
                        out_for_bridge = voice_io.VoiceOutput(
                            backend=voice_io.MockTTSBackend(duration_sec=0.01),
                            player=voice_io.NullAudioPlayer(),
                            auto_start=False,
                        )
                    self.voice_bridge = voice_io.attach_to_blackboard(
                        self.bb,
                        on_steer=self._on_voice_io_steer,
                        voice_output=out_for_bridge,
                        input_config=voice_io.VoiceInputConfig(
                            save_wav=False,
                            trigger_mode=self.voice_trigger_mode,  # type: ignore[arg-type]
                        ),
                        asr_backend=asr_obj,
                        ptt_monitor=self._injected_ptt_monitor,
                        on_ptt_change=self._on_ptt_change,
                    )
                    if self.voice_wav is not None or self.voice_asr_mode != "mock":
                        self.voice_bridge.start(from_wav=self.voice_wav)
                except Exception as exc:
                    self._log(f"StreamingVoiceInput attach degraded: {exc}")
                    self.voice_bridge = None
                    unavail_reason = "attach_error"
                    can_listen = False

            voice_ready = bool(self.voice_bridge is not None and can_listen)
            self._log(
                f"VoiceInput status: ready={voice_ready} mics={len(mic_inputs)} "
                f"asr={self.voice_asr_resolved} trigger={self.voice_trigger_mode} "
                f"ptt=F13/V/R3/DPAD_DOWN reason={unavail_reason}"
            )

            if not voice_ready and self.voice_asr_mode != "off":
                bubble_msg = "未检测到麦克风" if not has_mic else "语音识别模型未就绪"
                self._start_ptt_fallback_loop(unavail_reason, bubble_msg)

            if self.voice_bridge is None and self.voice_wav is not None:
                try:
                    self.voice_thread = VoiceStreamThread(
                        self.bb,
                        config=VoiceFilterConfig(threshold_db=-35.0),
                        from_wav=self.voice_wav,
                    )
                    self.voice_thread.start()
                except Exception as exc:
                    self._log(f"VoiceStreamThread fallback degraded: {exc}")
                    self.voice_thread = None

    def _stop_voice_pipeline(self) -> None:
        self._ptt_fallback_stop.set()
        if self._ptt_fallback_thread is not None and self._ptt_fallback_thread.is_alive():
            self._ptt_fallback_thread.join(timeout=1.5)
        if self.voice_output is not None:
            try:
                self.voice_output.wait_idle(timeout_sec=0.6)
                self.stats["voiceSpokenCount"] = max(
                    int(self.stats.get("voiceSpokenCount", 0)),
                    int(self.voice_output.spoken_count),
                )
            except Exception:
                pass
        if self.voice_bridge is not None:
            try:
                self.voice_bridge.input.stop()
            except Exception:
                pass
            if self.voice_bridge.output is not self.voice_output:
                try:
                    self.voice_bridge.output.close()
                except Exception:
                    pass
        if self.voice_thread is not None:
            try:
                self.voice_thread.stop()
            except Exception:
                pass
        if self.voice_output is not None and self._owns_voice_output:
            try:
                self.voice_output.close()
            except Exception:
                pass
        if self.party_voice_bus is not None:
            self.stats["partyVoiceSent"] = max(
                int(self.stats.get("partyVoiceSent", 0)),
                int(self.party_voice_bus.stats.get("finals_sent", 0)),
            )
            if self._owns_party_transport:
                try:
                    self.party_voice_bus.transport.close()
                except Exception:
                    pass

    def _trigger_slow(
        self,
        reason: str,
        screenshot_path: str | None = None,
        arrived_context: dict[str, Any] | None = None,
        game_events: list[dict[str, Any]] | None = None,
    ) -> bool:
        """Queue a slow-brain trigger; immediately steer/preempt if higher priority than active turn."""
        prio = TRIGGER_PRIORITY.get(reason, 15)
        preempted = False
        active_trigger: str | None = None
        with self._slow_lock:
            if game_events:
                self._pending_slow_game_events.extend(game_events)
                if len(self._pending_slow_game_events) > 12:
                    self._pending_slow_game_events = self._pending_slow_game_events[-12:]
            if prio >= self._pending_slow_priority:
                self._pending_slow_trigger = reason
                self._pending_slow_priority = prio
                if screenshot_path is not None or reason in DECISION_TRIGGERS:
                    self._pending_slow_shot = screenshot_path
                if arrived_context is not None or reason == "arrived_interact":
                    self._pending_slow_arrived = arrived_context
            if self._active_slow_trigger is not None and prio > self._active_slow_priority:
                active_trigger = self._active_slow_trigger
                self._pending_is_steer = True

        if active_trigger is not None:
            steer_note = f"[STEER INTERRUPT] 立即停止 {active_trigger}，优先响应 {reason}!"
            st_res = self.slow_brain.steer_or_cancel(prio, steer_text=steer_note)
            if st_res.get("mode"):
                self.stats["steerMode"] = st_res["mode"]
            if st_res.get("preempted"):
                preempted = True
                self.stats["steersSent"] += 1
                self._log(
                    f"STEER ({self.stats['steerMode']}): preempted active '{active_trigger}' (prio={self._active_slow_priority}) -> '{reason}' (prio={prio})"
                )

        self._slow_wake.set()
        return preempted

    def _call_slow_ask_json(
        self,
        prompt: str,
        *,
        image_path: str | Path | None,
        priority: int,
        model_id: str,
        on_text_chunk: Any,
    ) -> dict[str, Any]:
        fn = self.slow_brain.ask_json
        kwargs: dict[str, Any] = {"image_path": image_path, "priority": priority}
        try:
            sig = inspect.signature(fn)
            params = sig.parameters
            accepts_var_kw = any(p.kind == inspect.Parameter.VAR_KEYWORD for p in params.values())
            if accepts_var_kw or "model_id" in params:
                kwargs["model_id"] = model_id
            if (accepts_var_kw or "on_text_chunk" in params) and on_text_chunk is not None:
                kwargs["on_text_chunk"] = on_text_chunk
        except (TypeError, ValueError):
            kwargs["model_id"] = model_id
            if on_text_chunk is not None:
                kwargs["on_text_chunk"] = on_text_chunk
        try:
            return fn(prompt, **kwargs)
        except TypeError:
            kwargs.pop("on_text_chunk", None)
            try:
                return fn(prompt, **kwargs)
            except TypeError:
                kwargs.pop("model_id", None)
                return fn(prompt, **kwargs)

    def _slow_worker(self) -> None:
        last_slow_at = 0.0
        while not self._stop.is_set():
            self._slow_wake.wait(timeout=0.35)
            if self._stop.is_set():
                break
            with self._view_lock:
                view = self._latest_view
            if view is None:
                continue

            now = time.monotonic()
            voice_segs = self.bb.read_voice_segments(consumer="slow", advance=True)
            if voice_segs:
                self.stats["voiceSegmentsSeen"] += len(voice_segs)

            with self._slow_lock:
                trigger = self._pending_slow_trigger
                prio = self._pending_slow_priority
                shot_path = self._pending_slow_shot
                arrived_ctx = self._pending_slow_arrived
                pending_game_events = list(self._pending_slow_game_events)
                is_steer = self._pending_is_steer
                self._pending_slow_trigger = None
                self._pending_slow_priority = -1
                self._pending_slow_shot = None
                self._pending_slow_arrived = None
                self._pending_slow_game_events = []
                self._pending_is_steer = False
                if not trigger:
                    if voice_segs:
                        trigger = "voice_command"
                        prio = TRIGGER_PRIORITY["voice_command"]
                    elif (view.get("enemyCount", 0) > 0) and (now - last_slow_at >= self.slow_interval):
                        trigger = "stance_review"
                        prio = TRIGGER_PRIORITY["stance_review"]
                if trigger:
                    self._active_slow_trigger = trigger
                    self._active_slow_priority = prio
            self._slow_wake.clear()
            if not trigger:
                continue

            base_slow_model = getattr(self.slow_brain, "model_id", SLOW_MODEL_DEFAULT)
            target_model = resolve_slow_model_for_trigger(trigger, view, base_model=base_slow_model)
            events = self.bb.read_events(consumer="slow", advance=True, limit=8)
            plan = self.bb.read_plan()
            duo_thoughts = self.bb.read_duo_thoughts(exclude_seat=self.client.seat, limit=2)
            vis_status = self.vision_controller.status_dict(time.monotonic()) if self.vision_controller else None

            if shot_path is None:
                if trigger == "boon_modal" and needs_boon_screenshot(view, force_image=self.attach_boon_image):
                    shot = self.vision_controller.get_fresh_frame(force_capture=True, reason="boon_modal")
                    if shot.get("ok") and shot.get("path"):
                        shot_path = shot["path"]
                        self.stats["screenshotsCaptured"] += 1
                elif trigger in ("dialogue_open", "gather_wait") and self.vision_controller.config.enabled:
                    shot = self.vision_controller.get_fresh_frame(force_capture=True, reason=trigger)
                    if shot.get("ok") and shot.get("path"):
                        shot_path = shot["path"]
                        self.stats["screenshotsCaptured"] += 1
                elif trigger in ("urgent_voice", "voice_command"):
                    with self._voice_lock:
                        qtxt = self._last_voice_query_text
                        self._last_voice_query_text = ""
                    if not qtxt:
                        qtxt = " ".join(
                            str(e.get("summary") or "")
                            for e in events
                            if e.get("kind") in ("party_chat", "user_voice")
                        )
                    shot_path = self._capture_voice_frame_if_needed(qtxt, reason=trigger)

            now_slow = time.monotonic()
            time_ctx = self._build_time_context(view, now_slow)
            if self.voice_output is not None and hasattr(self.voice_output, "get_volume"):
                try:
                    time_ctx["voiceVolumePct"] = int(round(float(self.voice_output.get_volume()) * 100.0))
                except Exception:
                    pass
            with self._view_lock:
                self._last_slow_turn_mono = now_slow

            prompt = build_slow_prompt(
                view,
                plan,
                trigger=trigger,
                events=events,
                voice_segments=voice_segs,
                steer_interrupt=is_steer,
                persona_label=self.persona_label,
                duo_thoughts=duo_thoughts,
                arrived_context=arrived_ctx,
                game_events=pending_game_events,
                vision_status=vis_status,
                tool_results=plan.get("lastToolResults"),
                cfg=self.runtime_config,
                time_context=time_ctx,
            )

            self._log(
                f"SlowBrain ({target_model}) triggered: {trigger} (prio={prio}, steer={is_steer}, img={'yes' if shot_path else 'no'})"
            )
            extractor = StreamingThoughtExtractor()
            early_lock = threading.Lock()
            early_thought_state: dict[str, Any] = {"emitted": False, "text": ""}
            plan_stance = normalize_stance(
                (plan.get("combatTactic") or {}).get("stance", "balanced")
                if isinstance(plan.get("combatTactic"), dict)
                else "balanced"
            )

            def _on_slow_chunk(chunk: str) -> None:
                extracted = extractor.feed(chunk)
                if not extracted:
                    return
                clean_early = extracted.strip()
                if not clean_early:
                    return
                with self._slow_lock:
                    if (self._pending_slow_priority > prio) and (trigger in COMBAT_TRIGGERS):
                        return
                with early_lock:
                    if early_thought_state["emitted"]:
                        return
                    shown = self._show_thought(
                        clean_early,
                        stance=plan_stance,
                        trigger=trigger,
                        ttl=22.0,
                        model=target_model,
                        combat_stance=plan_stance,
                        speak=True,
                    )
                    if shown:
                        early_thought_state["emitted"] = True
                        early_thought_state["text"] = clean_early
                        self._log(f"SlowBrain early stream thought ({trigger}): {clean_early}")

            res = self._call_slow_ask_json(
                prompt,
                image_path=shot_path,
                priority=prio,
                model_id=target_model,
                on_text_chunk=_on_slow_chunk,
            )

            with self._slow_lock:
                self._active_slow_trigger = None
                self._active_slow_priority = -1

            if res.get("steerMode"):
                self.stats["steerMode"] = res["steerMode"]
            used_model = str(res.get("model") or target_model)
            self.stats["slowCalls"] += 1
            self.stats["slowModelCounts"][used_model] = int(self.stats["slowModelCounts"].get(used_model, 0)) + 1
            self.stats["slowModelSwitches"] = int(getattr(self.slow_brain, "model_switches", self.stats["slowModelSwitches"]))
            if "latencyMs" in res:
                self.stats["slowLatenciesMs"].append(res["latencyMs"])
            if isinstance(res.get("outputTokens"), (int, float)):
                self.stats["slowOutputTokens"] += int(res["outputTokens"])

            # Discard cancelled stale turns completely and loop immediately to handle the preempting event!
            if res.get("cancelled"):
                self.stats["staleCancelled"] += 1
                self._log(f"SlowBrain '{trigger}' cancelled cleanly ({res.get('latencyMs')}ms); stale output discarded.")
                continue

            # Also discard if a strictly higher-priority decision (e.g. boon_modal) arrived while this low-prio combat turn finished
            with self._slow_lock:
                superseded = (self._pending_slow_priority > prio) and (trigger in COMBAT_TRIGGERS)
            if superseded:
                self.stats["staleCancelled"] += 1
                self._log(f"SlowBrain '{trigger}' superseded by higher-priority pending '{self._pending_slow_trigger}'; discarded.")
                continue

            if "latencyMs" in res:
                if trigger in DECISION_TRIGGERS:
                    self.stats["decisionSlowLatenciesMs"].append(res["latencyMs"])
                else:
                    self.stats["combatSlowLatenciesMs"].append(res["latencyMs"])
            last_slow_at = time.monotonic()
            if self.vision_controller is not None:
                self.vision_controller.mark_pushed(last_slow_at)

            if res.get("ok") and isinstance(res.get("data"), dict):
                self.stats["slowOk"] += 1
                raw_vol = res["data"].get("voiceVolume")
                if raw_vol is not None and self.voice_output is not None and hasattr(self.voice_output, "adjust_volume"):
                    try:
                        new_vol = self.voice_output.adjust_volume(raw_vol)
                        if new_vol is not None:
                            self.stats["voiceVolume"] = new_vol
                            self._log(f"VoiceOutput volume adjusted by SlowBrain: {raw_vol!r} -> {int(round(new_vol * 100))}%")
                    except Exception as exc:
                        self._log(f"VoiceOutput volume adjust failed: {exc}")
                prev_hi = _extract_nav_intent(plan) or None
                prev_tune_cnt = int(self.vision_controller.status_dict().get("tuneCount", 0))
                raw_tool_calls = res["data"].get("toolCalls")
                if isinstance(raw_tool_calls, list) and raw_tool_calls:
                    self.stats["slowToolsExecuted"] += len([t for t in raw_tool_calls if isinstance(t, dict)])
                updated = apply_slow_decision(
                    self.bb,
                    res["data"],
                    view,
                    trigger=trigger,
                    persona_tag=self.persona_tag,
                    vision_controller=self.vision_controller,
                    cfg=self.runtime_config,
                )
                new_tune_cnt = int(self.vision_controller.status_dict().get("tuneCount", 0))
                if new_tune_cnt > prev_tune_cnt:
                    self.stats["visionSelfTunes"] += (new_tune_cnt - prev_tune_cnt)
                new_hi = _extract_nav_intent(updated) or None
                if new_hi and new_hi != prev_hi:
                    self.stats["hubIntentChanges"] += 1
                stance = (updated.get("combatTactic") or {}).get("stance", "balanced")
                thought = updated.get("thought") or ""
                raw_thought = updated.get("rawThought") or ""
                th_stance = updated.get("thoughtStance") or stance
                if stance not in self.stats["stancesObserved"]:
                    self.stats["stancesObserved"].append(stance)
                if thought:
                    with early_lock:
                        early_emitted = bool(early_thought_state["emitted"])
                        early_text = str(early_thought_state["text"] or "")
                    same_early = early_emitted and (
                        self._clean_speech_text(early_text) == self._clean_speech_text(raw_thought or thought)
                        or early_text.strip() == (raw_thought or thought).strip()
                    )
                    if not same_early:
                        self._show_thought(
                            raw_thought or thought,
                            stance=th_stance,
                            trigger=trigger,
                            ttl=22.0,
                            model=target_model,
                            latency_ms=res.get("latencyMs"),
                            combat_stance=stance,
                            speak=not early_emitted,
                            speech_text=raw_thought or thought,
                        )
                if updated.get("boonDecision") and trigger == "boon_modal":
                    self.stats["boonDecision"] = updated["boonDecision"]
                    if self.stats["boonDecisionReadyAt"] is None:
                        self.stats["boonDecisionReadyAt"] = round(time.time(), 3)
                tps_str = f", {res.get('tps')} tok/s" if res.get("tps") else ""
                self._log(
                    f"SlowBrain OK ({target_model}, {res.get('latencyMs')}ms{tps_str}) stance={stance} thought={thought}"
                    + (f" boon={updated.get('boonDecision')}" if trigger == "boon_modal" else "")
                    + (f" interact={updated.get('interact')}" if updated.get("interact") else "")
                )
            else:
                self._log(f"SlowBrain err ({target_model}, {res.get('latencyMs')}ms): {res.get('error')}")
                if trigger == "boon_modal":
                    boon_modal = (view.get("modals") or {}).get("boon") or {}
                    opts = boon_modal.get("options") or []
                    if opts:
                        rank = {"Heroic": 4, "Epic": 3, "Rare": 2, "Common": 1}
                        best_i, best_o = max(enumerate(opts, start=1), key=lambda kv: rank.get(kv[1].get("rarity"), 0))
                        fallback = {
                            "thought": f"这个{best_o.get('rarity', '')}祝福超亮眼，果断拿下第{best_i}个!",
                            "thoughtStance": "decision",
                            "combatTactic": {"stance": (plan.get("combatTactic") or {}).get("stance", "balanced")},
                            "boonDecision": {
                                "opportunity": boon_modal.get("opportunity"),
                                "index": best_i,
                                "name": best_o.get("name"),
                                "reason": "默认优先选择最高稀有度祝福",
                            },
                        }
                        updated = apply_slow_decision(
                            self.bb,
                            fallback,
                            view,
                            trigger=trigger,
                            source="slow-brain-fallback",
                            persona_tag=self.persona_tag,
                        )
                        self.stats["boonDecision"] = updated.get("boonDecision")
                        self._show_thought(
                            updated["thought"],
                            stance="decision",
                            trigger=trigger,
                            ttl=20.0,
                            model="fallback",
                            combat_stance=(updated.get("combatTactic") or {}).get("stance", "balanced"),
                        )

    def _event_to_trigger(self, ev: dict[str, Any], navigate_hub: bool) -> str:
        kind = str(ev.get("kind") or "").strip().lower()
        room = str(ev.get("room") or "")
        if kind == "boon_open":
            return "boon_modal"
        if kind in ("dialogue_open", "dialogue_line"):
            return "dialogue_open"
        if kind == "gather_wait":
            return "gather_wait"
        if kind == "hero_down":
            return "hero_down"
        if kind == "last_stand_used":
            return "last_stand_used"
        if kind == "ally_down":
            return "ally_down"
        if kind == "ally_revived":
            return "ally_revived"
        if kind == "low_hp":
            return "low_hp"
        if kind in ("banner", "door_hud"):
            return "banner_hud"
        if kind == "hp_drop":
            return "hp_drop"
        if kind == "reward_ready":
            return "reward_ready"
        if kind == "room_clear":
            return "room_clear"
        if kind == "combat_start":
            return "combat_start"
        if kind == "room_change" and navigate_hub:
            if room == "Hub_Main":
                return "hub_greet"
            if room == "Hub_PreRun":
                return "hub_prerun"
            if room and not room.startswith("Hub_"):
                return "erebus_enter"
        return "game_event"

    def _ingest_game_events(
        self,
        view: dict[str, Any],
        now: float,
        *,
        navigate_hub: bool = False,
    ) -> list[str]:
        """Consume player-visible `events[]` stream from guest-probe.lua with gentle coalescing.

        - Critical events (`boon_open`, `dialogue_open`, `dialogue_line`, `hero_down`) flush & steer immediately.
        - Routine events (`speech`, `banner`, `room_change`, `reward_ready`, `exits_unlocked`, etc.)
          coalesce over `_event_coalesce_sec` (~0.35s) into a single SlowBrain steer turn.
        Returns list of trigger names dispatched in this tick.
        """
        raw_events = view.get("events") or []
        if self._last_game_event_seq is None:
            # Snapshot pre-existing seq baseline on first tick so stale pre-run events never fire;
            # keep seq=0 if events arrive during unit tests with fresh seq=1..N? No, unit tests
            # feed events on tick 1 when goal=="duration" — only baseline-skip if room is Hub_Main
            # and events contain stale events from a different room!
            cur_room = (view.get("room") or {}).get("name")
            is_hub_companion = bool((view.get("room") or {}).get("hubLocal")) and not navigate_hub
            stale_seqs = [
                int(e["seq"])
                for e in raw_events
                if isinstance(e, dict)
                and isinstance(e.get("seq"), (int, float))
                and (
                    (e.get("room") and cur_room and str(e.get("room")) != str(cur_room))
                    or (is_hub_companion and str(e.get("kind") or "") == "room_change")
                )
            ]
            self._last_game_event_seq = max(stale_seqs) if stale_seqs else 0
        new_events: list[dict[str, Any]] = []
        for ev in raw_events:
            if not isinstance(ev, dict):
                continue
            seq = ev.get("seq")
            if not isinstance(seq, (int, float)):
                continue
            seq_i = int(seq)
            if seq_i > self._last_game_event_seq:
                self._last_game_event_seq = seq_i
                new_events.append(ev)

        if new_events:
            self.stats["gameEventsProcessed"] += len(new_events)
            self._coalesced_game_events.extend(new_events)
            if len(self._coalesced_game_events) > 16:
                self._coalesced_game_events = self._coalesced_game_events[-16:]
            if self._coalesce_deadline <= 0.0:
                self._coalesce_deadline = now + self._event_coalesce_sec

        if not self._coalesced_game_events:
            return []

        has_critical = any(
            str(e.get("kind") or "").strip().lower() in CRITICAL_GAME_EVENTS
            for e in self._coalesced_game_events
        )
        if not has_critical and now < self._coalesce_deadline:
            return []

        batch = list(self._coalesced_game_events)
        self._coalesced_game_events.clear()
        self._coalesce_deadline = 0.0

        # Sync SlowBrain cognitive situation from control_locked / control_unlocked
        # without burning expensive LLM turns on transient system-nav scatter locks.
        ic_now = view.get("inputControl") if isinstance(view.get("inputControl"), dict) else normalize_input_control(view)
        if isinstance(ic_now.get("situation"), str) and ic_now["situation"]:
            self._control_situation = ic_now["situation"]
            self.stats["controlSituation"] = ic_now["situation"]

        def _is_transient_control_ev(ev: dict[str, Any]) -> bool:
            ek = str(ev.get("kind") or "").strip().lower()
            if ek in ("cutscene_start", "control_unlocked"):
                return True
            if ek == "control_locked":
                edata = ev.get("data") if isinstance(ev.get("data"), dict) else {}
                reasons = edata.get("reasons") if isinstance(edata.get("reasons"), list) else []
                transient = {"seatNav", "roomIntro"}
                return bool(reasons) and all(str(r) in transient for r in reasons)
            return False

        for ev in batch:
            ek = str(ev.get("kind") or "").strip().lower()
            if ek in ("control_locked", "control_unlocked"):
                edata = ev.get("data") if isinstance(ev.get("data"), dict) else {}
                sit = str(edata.get("situation") or ev.get("summary") or self._control_situation)
                self._control_situation = sit
                self.stats["controlSituation"] = sit
                if ek == "control_locked":
                    self.stats["controlLockEvents"] = int(self.stats.get("controlLockEvents", 0)) + 1
                else:
                    self.stats["controlUnlockEvents"] = int(self.stats.get("controlUnlockEvents", 0)) + 1
                self.bb.push_event(ek, sit, priority="low")

        # Ignore batches that contain only transient control/cutscene notifications
        if all(_is_transient_control_ev(e) for e in batch):
            return []

        best_trigger = "game_event"
        best_prio = -1
        for ev in batch:
            ekind = str(ev.get("kind") or "").strip().lower()
            if ekind in ("banner", "door_hud"):
                edata = ev.get("data") if isinstance(ev.get("data"), dict) else {}
                raw_place = edata.get("placeName") or edata.get("banner") or edata.get("targetMap") or ev.get("room")
                place_zh = resolve_place_name(str(raw_place or ""))
                if place_zh:
                    edata = dict(edata)
                    edata["placeName"] = place_zh
                    if "firstVisit" not in edata:
                        edata["firstVisit"] = place_zh not in self._visited_places
                    if ekind == "banner":
                        self._visited_places.add(place_zh)
                    ev["data"] = edata
                    if place_zh not in self.stats["bannerPlacesSeen"]:
                        self.stats["bannerPlacesSeen"].append(place_zh)
            trig = self._event_to_trigger(ev, navigate_hub=navigate_hub)
            pr = TRIGGER_PRIORITY.get(trig, 15)
            if pr > best_prio:
                best_prio = pr
                best_trigger = trig
        if best_trigger == "banner_hud":
            self.stats["bannerHudTriggers"] += 1

        shot_path: str | None = None
        if best_trigger == "boon_modal":
            boon_modal = (view.get("modals") or {}).get("boon")
            if isinstance(boon_modal, dict) and boon_modal.get("options"):
                op_key = str(boon_modal.get("opportunity") or "boon")
                self._requested_boon_ops.add(op_key)
                self.stats["boonModalSeen"] = True
                if self.stats["boonModalOpenedAt"] is None:
                    self.stats["boonModalOpenedAt"] = round(time.time(), 3)
                if needs_boon_screenshot(view, force_image=self.attach_boon_image):
                    shot = self.vision_controller.get_fresh_frame(force_capture=True, reason="boon_modal")
                    if shot.get("ok") and shot.get("path"):
                        shot_path = shot["path"]
                        self.stats["screenshotsCaptured"] += 1
        elif best_trigger in ("gather_wait", "dialogue_open") and self.vision_controller.config.enabled:
            shot = self.vision_controller.get_fresh_frame(force_capture=True, reason=best_trigger)
            if shot.get("ok") and shot.get("path"):
                shot_path = shot["path"]
                self.stats["screenshotsCaptured"] += 1
        if best_trigger == "gather_wait":
            self.stats["gatherWaitTriggers"] = int(self.stats.get("gatherWaitTriggers", 0)) + 1

        self.stats["eventSteersTriggered"] += 1
        kinds_str = ",".join(str(e.get("kind")) for e in batch[-4:])
        self._log(f"EventStream -> trigger={best_trigger} (batch={len(batch)}: {kinds_str})")
        self._trigger_slow(best_trigger, screenshot_path=shot_path, game_events=batch)
        return [best_trigger]

    def _damage_efficiency(self, now: float, window_sec: float = 3.0) -> dict[str, Any]:
        """Compute objective recent damage efficiency eta_dmg = enemy HP delta / attack bursts."""
        recent = [s for s in self._dmg_samples if (now - s[0]) <= window_sec]
        if len(recent) < 2:
            return {"deltaEnemyHp": 0.0, "attackCommands": 0, "etaDmg": 1.0}
        hp0, atk0 = recent[0][1], recent[0][2]
        hp1, atk1 = recent[-1][1], recent[-1][2]
        d_atk = max(0, atk1 - atk0)
        d_hp = max(0.0, hp0 - hp1)
        if d_atk == 0:
            return {"deltaEnemyHp": round(d_hp, 1), "attackCommands": 0, "etaDmg": 1.0}
        eta = min(1.0, d_hp / max(1.0, d_atk * 15.0))
        return {"deltaEnemyHp": round(d_hp, 1), "attackCommands": d_atk, "etaDmg": round(eta, 3)}

    def _fast_llm_worker(self) -> None:
        """D105 always-on Fast Brain (~2s) across Hub_Main, Hub_PreRun, and Dungeon combat rooms.

        Owns real-time movement/Navigator steering, combat targeting, and self-diagnosis of
        corners/stumps/whiffing via objective efficiency telemetry (eta_move, eta_dmg) +
        side-by-side [t-3s | now] dual-frame comparison screenshots. Strictly ZERO interact rights.
        """
        last_frame_cap_at = -10.0
        while not self._stop.is_set():
            t0 = time.monotonic()
            with self._view_lock:
                view = self._latest_view
                nav_meta = dict(self._latest_nav_target)
            if view is None:
                time.sleep(0.15)
                continue
            modals_info = view.get("modals") or {}
            hero_info = view.get("hero") or {}
            if _is_control_locked(view) or modals_info.get("boon"):
                self._stop.wait(timeout=0.35)
                continue

            now_f = time.monotonic()
            # Sample compact raw RGB frame every comparison_interval_sec for side-by-side [t-3s | now] comparison
            vis_cfg = self.runtime_config.vision
            if (now_f - last_frame_cap_at) >= vis_cfg.comparison_interval_sec:
                last_frame_cap_at = now_f
                try:
                    fr = self.client.capture_frame_rgb(max_width=vis_cfg.comparison_max_width)
                    if fr.get("ok"):
                        self._frame_history.append((now_f, fr))
                        if len(self._frame_history) > 6:
                            self._frame_history = self._frame_history[-6:]
                except Exception:
                    pass

            nav_tel = self.motor_state.avoider.telemetry(
                now_f,
                hero_info.get("x"),
                hero_info.get("y"),
                target_x=nav_meta.get("x"),
                target_y=nav_meta.get("y"),
                target_label=str(nav_meta.get("label") or (view.get("room") or {}).get("name") or "goal"),
            )
            dmg_tel = self._damage_efficiency(now_f)
            efficiency = {**nav_tel, **dmg_tel}

            # Attach side-by-side [t-3s | now] comparison PNG on low movement or combat efficiency
            need_cmp_img = (
                (float(nav_tel.get("etaMove", 1.0)) < 0.40 and float(nav_tel.get("expectedDisplacementPx", 0.0)) >= 120.0)
                or float(nav_tel.get("stuckForSec", 0.0)) >= 2.2
                or (int(dmg_tel.get("attackCommands", 0)) >= 4 and float(dmg_tel.get("etaDmg", 1.0)) <= 0.01)
            )
            # D107b: In non-combat rooms (attackableEnemies == 0), LocalNavigator continuous A*
            # and SlowBrain hubIntent own 100% of movement; never wake FastBrain during live co-op
            # non-combat (keep legacy showcase navigate_hub stall diagnostic intact for D105/D107b tests).
            in_combat_now = bool(view.get("enemies")) or bool((view.get("room") or {}).get("inCombat"))
            if not in_combat_now and not ((self.goal == "hub_to_first_combat_and_boon") and need_cmp_img):
                self._stop.wait(timeout=0.40)
                continue
            cmp_shot_path: str | None = None
            if need_cmp_img and len(self._frame_history) >= 2:
                curr_t, curr_fr = self._frame_history[-1]
                prev_fr = self._frame_history[0][1]
                for ft, fdata in self._frame_history:
                    if (curr_t - ft) >= 2.5:
                        prev_fr = fdata
                try:
                    cmp_res = self.client.write_comparison_screenshot(
                        prev_fr,
                        curr_fr,
                        out_path=self.screenshot_dir / f"fast_cmp_{int(time.time() * 1000)}.png",
                    )
                    if cmp_res.get("ok"):
                        cmp_shot_path = cmp_res["path"]
                        self.stats["comparisonScreenshotsCaptured"] += 1
                        self.stats["screenshotsCaptured"] += 1
                except Exception:
                    cmp_shot_path = None

            plan = self.bb.read_plan()
            voice_segs = self.bb.read_voice_segments(consumer="fast", advance=True)
            with self._view_lock:
                pending_tool_fb = list(self._fast_tool_feedback)
                self._fast_tool_feedback.clear()
            prompt = build_fast_prompt(
                view,
                plan,
                voice_segments=voice_segs,
                efficiency=efficiency,
                has_comparison_image=bool(cmp_shot_path),
                tool_feedback=pending_tool_fb,
            )
            res = self.fast_brain.ask_json(prompt, image_path=cmp_shot_path)
            self.stats["fastCalls"] += 1
            if "latencyMs" in res:
                self.stats["fastLatenciesMs"].append(res["latencyMs"])
            if isinstance(res.get("outputTokens"), (int, float)):
                self.stats["fastOutputTokens"] += int(res["outputTokens"])
            if res.get("ok") and isinstance(res.get("data"), dict):
                self.stats["fastOk"] += 1
                fdata = dict(res["data"])
                # Strictly enforce D105: strip any forbidden interact/use/boon tool if hallucinated
                tool_name = str(fdata.get("tool") or fdata.get("intent") or "combat_engage").strip().lower()
                if tool_name in ("interact", "use", "choose_boon", "buy_shop", "buy_item", "vote_door"):
                    tool_name = "arrived"
                    fdata["tool"] = "arrived"
                elif tool_name == "inspect_self":
                    try:
                        self._last_self_inspect = self.client.inspect_self()
                    except Exception:
                        pass
                # D107b hard tool gate: reject FastBrain movement/combat tools when attackableEnemies == 0
                # and push rejection receipt + room nonCombatPathfinding status back into FastBrain's context stream.
                attackable_now = len(view.get("enemies") or [])
                if attackable_now == 0 and tool_name in FAST_COMBAT_MOVE_TOOLS:
                    self.stats["fastToolsRejected"] = int(self.stats.get("fastToolsRejected", 0)) + 1
                    receipt = {
                        "kind": "tool_rejected",
                        "reason": "no_attackable_units",
                        "tool": tool_name,
                        "attackableEnemies": 0,
                        "nonCombatPathfinding": True,
                        "room": (view.get("room") or {}).get("name"),
                    }
                    with self._view_lock:
                        self._fast_tool_feedback.append(receipt)
                        if len(self._fast_tool_feedback) > 4:
                            self._fast_tool_feedback = self._fast_tool_feedback[-4:]
                    tps_str = f", {res.get('tps')} tok/s" if res.get("tps") else ""
                    self._log(
                        f"FastBrain tool_rejected: no_attackable_units ({self.stats['fastModel']}, {res.get('latencyMs')}ms{tps_str}) -> "
                        f"rejected tool={tool_name} (attackableEnemies=0, nonCombatPathfinding=true)"
                    )
                else:
                    dur = min(5.0, max(1.0, float(fdata.get("durationSec") or 2.5)))
                    fdata["_expiresAt"] = time.monotonic() + dur
                    with self._view_lock:
                        self._fast_intent = fdata
                    self.stats["fastToolsExecuted"][tool_name] = int(self.stats["fastToolsExecuted"].get(tool_name, 0)) + 1
                    tps_str = f", {res.get('tps')} tok/s" if res.get("tps") else ""
                    self._log(
                        f"FastBrain ({self.stats['fastModel']}, {res.get('latencyMs')}ms{tps_str}, img={'cmp' if cmp_shot_path else 'no'}) -> "
                        f"tool={tool_name} steer={fdata.get('steerDirection') or fdata.get('steerDeg')} eta_m={efficiency['etaMove']} reason={fdata.get('reason')}"
                    )
            else:
                self._log(f"FastBrain err ({res.get('latencyMs')}ms): {res.get('error')}")
            elapsed = time.monotonic() - t0
            wait_s = max(0.25, self.fast_interval - elapsed)
            self._stop.wait(timeout=wait_s)

    def run(self) -> dict[str, Any]:
        started = time.monotonic()
        if hasattr(self.client, "wait_for_observe"):
            need_seat = self.client.seat <= 0
            obs_file = getattr(self.client, "profile_dir", None)
            obs_missing = isinstance(obs_file, Path) and not (obs_file / "player-observe.json").is_file()
            if need_seat or obs_missing:
                self._log(
                    f"Waiting for player-observe.json (timeout={self.wait_observe_sec:.1f}s, require_seat={need_seat})..."
                )
            first_obs = self.client.wait_for_observe(
                timeout_sec=self.wait_observe_sec,
                poll_sec=0.5,
                stop_event=self.external_stop,
                require_seat=need_seat,
            )
            if first_obs is None:
                if self.external_stop is not None and self.external_stop.is_set():
                    self.stats["stopReason"] = "external_stop"
                else:
                    self.stats["stopReason"] = "observe_timeout"
                    self._log(
                        f"Timed out after {self.wait_observe_sec:.1f}s waiting for player-observe.json "
                        f"(require_seat={need_seat}); stopping cleanly."
                    )
                self.stats["durationSec"] = round(time.monotonic() - started, 2)
                return self.stats
            self._sync_seat_stats()
            if need_seat:
                self._log(f"Resolved seat={self.client.seat} from player-observe.json; starting runner pipelines.")
        self._sync_seat_stats()
        self._start_voice_pipeline()
        if self.vision_controller is not None:
            self.vision_controller.start()

        if self.initial_combat_tactic or self.initial_combat_plan:
            seed_patch: dict[str, Any] = {}
            if self.initial_combat_tactic:
                seed_patch["combatTactic"] = dict(self.initial_combat_tactic)
            if self.initial_combat_plan:
                seed_patch["combatPlan"] = dict(self.initial_combat_plan)
            self.bb.write_plan(seed_patch, source="profile-init")
        init_plan = self.bb.read_plan()
        init_thought = self.initial_thought or init_plan.get("thought") or "已就位，随时可以出发。"
        self._show_thought(init_thought, stance="balanced", trigger="startup", ttl=20.0, speak=False)

        slow_t = threading.Thread(target=self._slow_worker, name=f"h2t-slow-s{self.client.seat}", daemon=True)
        fast_t = threading.Thread(target=self._fast_llm_worker, name=f"h2t-fast-s{self.client.seat}", daemon=True)
        slow_t.start()
        fast_t.start()

        triggered_hub_greet = False
        triggered_hub_prerun = False
        triggered_erebus_enter = False
        triggered_combat_start = False
        combat_room_name: str | None = None
        last_hp_pct: float | None = None
        cleared_at: float | None = None
        boon_granted_at: float | None = None
        boon_opened_mono: float | None = None
        boon_claimed_room: str | None = None
        goal_done_at: float | None = None
        last_motor_reason: str | None = None
        last_room_name: str | None = None
        arrived_since: dict[str, float] = {}
        arrived_triggered: set[str] = set()
        pad_active = False
        ally_pad_active = False
        first_entered_at: float | None = None
        hub_greet_ready_at: float | None = None
        last_gather_key: str | None = None
        last_active_screen_name: str | None = None
        hero_down_logged = False
        nav_cache_dir = self.bb.root.parent / "nav_cache"
        navigate_hub = self.goal == "hub_to_first_combat_and_boon"

        try:
            while self.max_seconds <= 0.0 or (time.monotonic() - started < self.max_seconds):
                if self.external_stop is not None and self.external_stop.is_set():
                    if not self.stats["stopReason"]:
                        self.stats["stopReason"] = "external_stop"
                    break
                if self.party_voice_bus is not None:
                    try:
                        self.party_voice_bus.poll()
                        self.party_voice_bus.flush_interims()
                    except Exception:
                        pass
                loop_t0 = time.monotonic()
                try:
                    view = self.client.observe(capture=False)
                except FileNotFoundError:
                    time.sleep(0.2)
                    continue
                self._sync_seat_stats()
                if first_entered_at is None:
                    first_entered_at = loop_t0
                modals_pre = view.get("modals") or {}
                room_pre = view.get("room") or {}
                hero_pre = view.get("hero") or {}
                if bool(room_pre.get("hubLocal")) and not navigate_hub:
                    intro_busy = (
                        bool(modals_pre.get("roomIntroActive"))
                        or bool(modals_pre.get("cutscenePlayActive"))
                        or bool(modals_pre.get("cutsceneLock"))
                        or hero_pre.get("inputAllowed") is False
                    )
                    ally_present = any(
                        isinstance(a, dict) and a.get("sameMap", True)
                        for a in (view.get("allies") or [])
                    )
                    if not intro_busy and (ally_present or (loop_t0 - first_entered_at) >= 15.0):
                        if hub_greet_ready_at is None:
                            hub_greet_ready_at = loop_t0
                    greet_anchor = hub_greet_ready_at
                else:
                    greet_anchor = first_entered_at
                if (
                    self.greet_delay_sec > 0.0
                    and not self.stats["sessionGreeted"]
                    and greet_anchor is not None
                    and (loop_t0 - greet_anchor) >= self.greet_delay_sec
                ):
                    self.stats["sessionGreeted"] = True
                    if self._last_spoken_at <= 0.0:
                        raw_name = self.persona_name or self.voice_pack_obj.name or f"Seat{self.client.seat}"
                        greet_name = _LEGACY_ROLE_TITLE_MAP.get(raw_name, raw_name)
                        preset_meta = BUILTIN_LAUNCHER_PRESETS.get(self.persona_role or "")
                        if preset_meta and preset_meta.get("greeting"):
                            greeting = str(preset_meta["greeting"]).format(name=greet_name)
                        else:
                            greeting = f"哈喽，我进来了，叫我{greet_name}就行。"
                        bubble = greeting
                        self._show_thought(bubble, stance="balanced", trigger="session_greet", ttl=18.0, speak=False)
                        spoke = self._speak_agent_reply(greeting, trigger="session_greet")
                        self._log(f"Session greet spoken ({greet_name}, queued={spoke}): {greeting}")

                with self._view_lock:
                    self._latest_view = view
                    self._update_temporal_state(view, loop_t0)
                    fast_intent = dict(self._fast_intent)

                th_info = view.get("thought")
                if isinstance(th_info, dict) and th_info.get("active") and isinstance(th_info.get("obstacleId"), int):
                    oid = int(th_info["obstacleId"])
                    if oid > 0 and oid not in self.stats["overheadObstacleIds"]:
                        self.stats["overheadObstacleIds"].append(oid)

                modals = view.get("modals") or {}
                last_grant = modals.get("lastGrant")
                if self._initial_grant_seq is None:
                    self._initial_grant_seq = int(last_grant["seq"]) if isinstance(last_grant, dict) and last_grant.get("seq") is not None else 0

                dispatched_ev_triggers = self._ingest_game_events(view, loop_t0, navigate_hub=navigate_hub)
                if "hub_greet" in dispatched_ev_triggers:
                    triggered_hub_greet = True
                if "hub_prerun" in dispatched_ev_triggers:
                    triggered_hub_prerun = True
                if "erebus_enter" in dispatched_ev_triggers:
                    triggered_erebus_enter = True
                if "combat_start" in dispatched_ev_triggers:
                    triggered_combat_start = True
                if "boon_modal" in dispatched_ev_triggers and boon_opened_mono is None:
                    boon_opened_mono = time.monotonic()

                enemy_cnt = int(view.get("enemyCount") or 0)
                hero = view.get("hero") or {}
                room_info = view.get("room") or {}
                room_name = room_info.get("name")
                if room_name and room_name != last_room_name:
                    if last_room_name == "Hub_PreRun" and room_name == "Hub_Main":
                        self.stats["hubPreRunBounces"] = int(self.stats.get("hubPreRunBounces", 0)) + 1
                        self._log(f"WARNING: Unexpected Hub_PreRun -> Hub_Main bounce #{self.stats['hubPreRunBounces']}!")
                    prev_room = last_room_name
                    last_room_name = room_name
                    arrived_since.clear()
                    arrived_triggered.clear()
                    self.motor_state.arrived_hold_key = None
                    with self._view_lock:
                        self._fast_intent = {}
                    # Clear ONLY stale target-specific hubIntent/interact from the previous room
                    # (preserve room-agnostic follow_ally / stay across room transitions).
                    if prev_room is not None:
                        cur_plan_rc = self.bb.read_plan()
                        rc_patch: dict[str, Any] = {}
                        cur_hi_rc = _extract_nav_intent(cur_plan_rc)
                        cur_hi_mode = str(cur_hi_rc.get("mode") or "stay").lower()
                        if cur_hi_mode in ("goto_target", "interact", "attack_target") and cur_hi_rc.get("room") in (None, "", prev_room):
                            rc_patch["hubIntent"] = {
                                "mode": "stay",
                                "room": room_name,
                                "reason": "room_change_reset",
                                "updatedAt": round(time.time(), 3),
                            }
                        cur_inter_rc = cur_plan_rc.get("interact")
                        if isinstance(cur_inter_rc, dict) and cur_inter_rc.get("room") != room_name:
                            rc_patch["interact"] = None
                        if rc_patch:
                            self.bb.write_plan(rc_patch, source="room-change-reset")
                is_hub_local = bool(room_info.get("hubLocal"))
                hp_pct = hero.get("hpPct")

                if is_hub_local and isinstance(room_name, str):
                    if room_name == "Hub_Main":
                        self.stats["hubMainSeen"] = True
                        if navigate_hub and not triggered_hub_greet:
                            triggered_hub_greet = True
                            self._log("Entered Crossroads Hub_Main (local mode)")
                            self._trigger_slow("hub_greet")
                    elif room_name == "Hub_PreRun":
                        self.stats["hubPreRunSeen"] = True
                        if navigate_hub and not triggered_hub_prerun:
                            triggered_hub_prerun = True
                            self._log("Entered Hub_PreRun — heading to Underworld departure door!")
                            self._trigger_slow("hub_prerun")
                elif isinstance(room_name, str) and room_name and not room_name.startswith("Hub_"):
                    if room_name not in self.stats["dungeonRoomsEntered"]:
                        self.stats["dungeonRoomsEntered"].append(room_name)
                        self._log(f"Entered dungeon room: {room_name}")
                    if navigate_hub and not triggered_erebus_enter:
                        triggered_erebus_enter = True
                        self._trigger_slow("erebus_enter")

                if modals.get("roomIntroActive") or modals.get("roomIntroBanner"):
                    if modals.get("roomIntroFn"):
                        self.stats["roomIntroSeen"] = True
                        self.stats["roomIntroFn"] = modals.get("roomIntroFn")
                    if modals.get("roomIntroBanner"):
                        self.stats["roomIntroBanner"] = modals.get("roomIntroBanner")

                if enemy_cnt > 0 and hero.get("alive") is not False:
                    tot_enemy_hp = sum(float(e.get("hp") or 0.0) for e in (view.get("enemies") or []))
                    now_dmg = time.monotonic()
                    self._dmg_samples.append((now_dmg, tot_enemy_hp, self._attack_cmds_sent))
                    if len(self._dmg_samples) > 40:
                        self._dmg_samples = [s for s in self._dmg_samples if (now_dmg - s[0]) <= 4.0]
                    self.stats["sawCombat"] = True
                    if combat_room_name is None and isinstance(room_name, str):
                        combat_room_name = room_name
                    if not triggered_combat_start:
                        triggered_combat_start = True
                        self.bb.push_event("combat_start", f"进入战斗，敌人数量={enemy_cnt}", priority="high")
                        self._trigger_slow("combat_start")
                    if isinstance(hp_pct, (int, float)):
                        if last_hp_pct is not None and (last_hp_pct - hp_pct) >= 0.14:
                            self.bb.push_event("hp_drop", f"血量从{last_hp_pct:.0%}降至{hp_pct:.0%}", priority="high")
                            self._trigger_slow("hp_drop")
                        last_hp_pct = hp_pct

                hero_alive_now = hero.get("alive") is not False
                if self.stats["sawCombat"] and not hero_alive_now:
                    if self.max_seconds > 0.0 and self.goal != "duration":
                        self._log("Hero died during no-cheat combat; stopping run cleanly.")
                        self.stats["stopReason"] = "hero_died"
                        break
                    if not hero_down_logged:
                        hero_down_logged = True
                        self._log("Hero downed in long-lived coop session; staying alive for voice/spectate until next room or Crossroads.")
                        self.bb.push_event("hero_down", "己方倒地观战中，保持语音陪伴等待复活或回营地", priority="high")
                        self._trigger_slow("hero_down")
                elif hero_alive_now:
                    hero_down_logged = False

                same_combat_room = (combat_room_name is None) or (room_name == combat_room_name)
                encounter_truly_done = (not bool(room_info.get("encounterActive"))) and (
                    bool(room_info.get("encounterDone")) or bool(view.get("rewards")) or bool(room_info.get("exitsUnlocked"))
                )
                if self.stats["sawCombat"] and same_combat_room and hero.get("alive") is not False and enemy_cnt == 0 and encounter_truly_done and not self.stats["roomCleared"]:
                    self.stats["roomCleared"] = True
                    cleared_at = time.monotonic()
                    self._log("Combat room cleared (0 enemies remaining, zero cheats)!")
                    self.bb.push_event("room_clear", "战斗房已清空!准备领取掉落物", priority="high")
                    self._trigger_slow("room_clear")

                boon_modal = modals.get("boon")
                if isinstance(boon_modal, dict) and boon_modal.get("options"):
                    self.stats["boonModalSeen"] = True
                    op_key = str(boon_modal.get("opportunity") or "boon")
                    if op_key not in self._requested_boon_ops:
                        self._requested_boon_ops.add(op_key)
                        boon_opened_mono = time.monotonic()
                        self.stats["boonModalOpenedAt"] = round(time.time(), 3)
                        shot_path = None
                        if needs_boon_screenshot(view, force_image=self.attach_boon_image):
                            shot = self.vision_controller.get_fresh_frame(force_capture=True, reason="boon_modal")
                            if shot.get("ok") and shot.get("path"):
                                shot_path = shot["path"]
                                self.stats["screenshotsCaptured"] += 1
                        self.bb.push_event(
                            "boon_modal",
                            f"打开祝福三选一({boon_modal.get('loot')})，共{len(boon_modal['options'])}项",
                            data=boon_modal,
                            screenshot=shot_path,
                            priority="critical",
                        )
                        self._trigger_slow("boon_modal", screenshot_path=shot_path)

                gather_modal = modals.get("gather")
                if isinstance(gather_modal, dict) and gather_modal.get("wait", True):
                    gkey = (
                        f"{room_name}:{gather_modal.get('id')}:{gather_modal.get('by')}:"
                        f"{gather_modal.get('npc')}:{gather_modal.get('name')}"
                    )
                    if "gather_wait" in dispatched_ev_triggers:
                        last_gather_key = gkey
                    elif gkey != last_gather_key:
                        last_gather_key = gkey
                        g_shot_path = None
                        if self.vision_controller.config.enabled:
                            g_shot = self.vision_controller.get_fresh_frame(force_capture=True, reason="gather_wait")
                            if g_shot.get("ok") and g_shot.get("path"):
                                g_shot_path = g_shot["path"]
                                self.stats["screenshotsCaptured"] += 1
                        self.stats["gatherWaitTriggers"] = int(self.stats.get("gatherWaitTriggers", 0)) + 1
                        self.bb.push_event(
                            "gather_wait",
                            f"队友在 {gather_modal.get('name') or gather_modal.get('npc') or gather_modal.get('id')} 等待集合",
                            data=gather_modal,
                            screenshot=g_shot_path,
                            priority="high",
                        )
                        self._trigger_slow("gather_wait", screenshot_path=g_shot_path)
                else:
                    last_gather_key = None

                # Channel 1: Periodic low-priority vision push when SlowBrain is idle
                now_vis = time.monotonic()
                with self._slow_lock:
                    slow_idle = (self._active_slow_trigger is None) and (self._pending_slow_trigger is None)
                ai_speaking = bool(self.voice_output is not None and self.voice_output.is_speaking())
                if (
                    slow_idle
                    and not ai_speaking
                    and not modals.get("boon")
                    and not _is_control_locked(view)
                    and self.vision_controller.should_push_periodic(now_vis)
                ):
                    v_frame = self.vision_controller.get_fresh_frame(force_capture=False, reason="vision_push")
                    self.vision_controller.mark_pushed(now_vis)
                    v_shot_path = v_frame.get("path") if v_frame.get("ok") else None
                    if v_shot_path:
                        if not v_frame.get("reused"):
                            self.stats["screenshotsCaptured"] += 1
                        self.stats["visionPushTriggers"] = int(self.stats.get("visionPushTriggers", 0)) + 1
                        self._trigger_slow("vision_push", screenshot_path=v_shot_path)

                if isinstance(last_grant, dict) and last_grant.get("seq") is not None:
                    if int(last_grant["seq"]) > (self._initial_grant_seq or 0) and self.stats["boonGranted"] is None:
                        self.stats["boonGranted"] = last_grant
                        boon_granted_at = time.monotonic()
                        self._log(f"Boon granted! {last_grant}")

                plan = self.bb.read_plan()
                already_claimed_here = bool(self.stats["boonChosen"]) and (boon_claimed_room == room_name)
                now_step = time.monotonic()
                # Timeout safety fallback ONLY if Slow Brain did not reply to `arrived_interact` in the CURRENT room
                cur_room_prefix = f"{room_name}:"
                fallback_ready = any(
                    k.startswith(cur_room_prefix) and (now_step - t_arr) >= self.interact_fallback_sec
                    for k, t_arr in arrived_since.items()
                )
                step = compute_motor_step(
                    view, plan, fast_intent, self.motor_state, now=now_step,
                    boon_preview_sec=self.boon_preview_sec,
                    hub_greet_sec=self.hub_greet_sec,
                    navigate_hub=navigate_hub,
                    preferred_ally_seat=self.ally_seat,
                    skip_rewards=already_claimed_here,
                    hub_prerun_delay_sec=self.hub_prerun_delay_sec,
                    hub_lane_bias=self.hub_lane_bias,
                    require_slow_interact=self.require_slow_interact,
                    allow_interact_fallback=fallback_ready,
                    nav_cache_dir=nav_cache_dir,
                    hub_config=self.runtime_config.hub,
                )
                if isinstance(step.get("_navTarget"), dict):
                    with self._view_lock:
                        self._latest_nav_target = dict(step["_navTarget"])

                # Fallback for OpeningEmpty (no enemies in F_Opening01 after picking Boon): vote exit door into F_Combat*
                if (
                    navigate_hub
                    and step.get("type") == "stop"
                    and step.get("reason") == "idle"
                    and not is_hub_local
                    and self.stats["boonChosen"]
                    and not self.stats["sawCombat"]
                    and room_info.get("exitsUnlocked")
                    and not (view.get("rewards") or [])
                    and not modals.get("boon")
                ):
                    unlocked = [d for d in (view.get("doors") or []) if d.get("interactable") and d.get("id")]
                    now_m = time.monotonic()
                    if unlocked and (now_m - self.motor_state.last_door_vote_at) >= 1.5:
                        self.motor_state.last_door_vote_at = now_m
                        ev_modal = modals.get("exitVote")
                        if isinstance(ev_modal, dict) and ev_modal.get("door"):
                            step = {"type": "door_vote", "op": "confirm", "doorId": int(ev_modal["door"])}
                        else:
                            step = {"type": "door_vote", "op": "start", "doorId": int(unlocked[0]["id"])}

                stype = step.get("type")
                m_reason = f"{stype}:{step.get('reason', '')}"
                if (
                    m_reason != last_motor_reason
                    and step.get("reason") not in ("hub_wait_door_transition", "hub_use_escape_door")
                    and (stype in ("wait", "stop") or str(step.get("reason", "")).startswith(("hub_", "approach_reward", "approach_shop")))
                ):
                    last_motor_reason = m_reason
                    self._log(f"Motor -> {m_reason} (room={room_name}, blocked={hero.get('blocked')}, doors={len(view.get('doors') or [])})")
                if stype == "pad":
                    toks = normalize_intent_tokens(step.get("tokens"))
                    self.client.send_intent(
                        step["moveX"], step["moveY"],
                        tokens=toks,
                        seconds=step.get("seconds", 0.25),
                        aim_deg=step.get("aimDeg"),
                    )
                    pad_active = True
                    self.stats["padCommandsSent"] += 1
                    if any(t in ("attack", "special", "cast") for t in toks):
                        self._attack_cmds_sent += 1
                    reason = step.get("reason")
                    if "interact" in toks:
                        if step.get("_interactBy") == "slow_brain":
                            self.stats["slowInteractsExecuted"] += 1
                        else:
                            self.stats["fallbackInteractsExecuted"] += 1
                        arrived_since.clear()
                    if reason == "use_reward":
                        self.stats["rewardInteracted"] = True
                        self._log(f"SlowBrain interact ({step.get('_interactBy', 'slow_brain')}) pressed Use on dropped reward!")
                    elif reason == "hub_use_escape_door" and not self.stats["hubDepartPressed"]:
                        self.stats["hubDepartPressed"] = True
                        self._log(f"SlowBrain interact ({step.get('_interactBy', 'slow_brain')}) pressed Use on Underworld Departure Door!")
                    if step.get("_hubIntentDone"):
                        self.bb.write_plan(
                            {
                                "hubIntent": {"mode": "stay", "reason": "interact_dispatched", "updatedAt": round(time.time(), 3)},
                                "navIntent": None,
                                "interact": None,
                            },
                            source="motor-hub-intent-done",
                        )
                    elif reason in ("use_reward", "hub_use_escape_door", "hub_use_prerun_door"):
                        self.bb.write_plan({"interact": None}, source="motor-interact-dispatched")
                elif stype == "stop":
                    if step.get("_clearStaleInteract"):
                        self.bb.write_plan({"interact": None}, source="motor-interact-expired")
                    # Edge-triggered neutral release: emit stop() ONCE when leaving active pad motion/buttons,
                    # avoiding 10 Hz own-input.txt commandId spam while already stopped.
                    if pad_active:
                        self.client.stop()
                        pad_active = False
                    if step.get("reason") == "fast_arrived_wait_slow_interact":
                        arr = step.get("_arrivedTarget") if isinstance(step.get("_arrivedTarget"), dict) else {}
                        akey = f"{arr.get('room')}:{arr.get('kind')}:{arr.get('targetId')}"
                        arrived_since.setdefault(akey, time.monotonic())
                        if akey not in arrived_triggered:
                            arrived_triggered.add(akey)
                            self._log(f"FastBrain arrived at {arr.get('label', akey)} — handing interact to SlowBrain!")
                            self._trigger_slow("arrived_interact", arrived_context=arr)
                else:
                    if pad_active:
                        self.client.stop()
                        pad_active = False
                    if stype == "boon_choose":
                        res_b = self.client.boon_choose(step["index"])
                        self._log(f"FastBrain executed boon choose #{step['index']} ({step.get('name')}): {res_b}")
                        if res_b.get("ok"):
                            self.stats["boonChosen"] = True
                            boon_claimed_room = room_name
                            self.stats["boonClickedAt"] = round(time.time(), 3)
                            if boon_opened_mono is not None and self.stats["boonDecisionE2ESec"] is None:
                                self.stats["boonDecisionE2ESec"] = round(time.monotonic() - boon_opened_mono, 2)
                                self._log(f"Boon modal -> click E2E: {self.stats['boonDecisionE2ESec']}s")
                    elif stype == "door_vote":
                        res_d = self.client.door_vote(step["op"], door_id=step.get("doorId"))
                        self._log(f"FastBrain executed door vote: {res_d}")
                    elif stype == "talk":
                        self.client.talk(step.get("op", "advance"))
                    elif stype == "cutscene_skip":
                        self.client.cutscene_skip()
                active_screens_now = modals.get("activeScreens") if isinstance(modals.get("activeScreens"), list) else []
                top_active_screen = active_screens_now[-1] if active_screens_now else None
                if top_active_screen and top_active_screen != last_active_screen_name and not modals.get("boon") and not modals.get("dialogue"):
                    last_active_screen_name = top_active_screen
                    self._trigger_slow("screen_open")
                elif not top_active_screen:
                    last_active_screen_name = None
                if active_screens_now:
                    sa_req = plan.get("screenAction")
                    cs_req = plan.get("closeScreen")
                    hi_now = _extract_nav_intent(plan)
                    hi_wants_move = str(hi_now.get("mode") or "stay").lower() in ("goto_target", "follow_ally", "attack_target", "explore")
                    if isinstance(sa_req, dict) and sa_req.get("requestedAt"):
                        if sa_req.get("op") == "click" and (sa_req.get("buttonId") is not None or sa_req.get("hotkey")):
                            tgt = sa_req["buttonId"] if sa_req.get("buttonId") is not None else sa_req["hotkey"]
                            res_sc = self.client.screen_click(tgt, screen_name=sa_req.get("screen"))
                            self._log(f"Clicked ActiveScreen ({active_screens_now[-1]}) target={tgt}: {res_sc}")
                        else:
                            res_sc = self.client.close_screen(sa_req.get("screen"))
                            self._log(f"Closed local ActiveScreen ({active_screens_now[-1]}): {res_sc}")
                        self.bb.write_plan({"screenAction": None}, source="motor-screen-action-done")
                    elif (isinstance(cs_req, dict) and cs_req.get("requestedAt")) or hi_wants_move or bool(modals.get("gather")):
                        scr_arg = cs_req.get("screen") if isinstance(cs_req, dict) else None
                        res_cs = self.client.close_screen(scr_arg)
                        self._log(f"Closed local ActiveScreen ({active_screens_now[-1]}): {res_cs}")
                        if isinstance(cs_req, dict):
                            self.bb.write_plan({"closeScreen": None}, source="motor-close-screen-done")

                if self.ally_client is not None:
                    try:
                        ally_view = self.ally_client.observe(capture=False)
                        if (ally_view.get("enemyCount") or 0) > 0:
                            ally_step = compute_motor_step(
                                ally_view,
                                {"combatTactic": {"stance": "dodge_first", "keepDistance": 290, "useCast": True, "useSpecial": True, "useDash": True}},
                                {"intent": "kite_dodge", "attackKind": "special", "strafeSign": -1},
                                self.ally_motor_state,
                                now=time.monotonic(),
                                nav_cache_dir=nav_cache_dir,
                            )
                            if ally_step.get("type") == "pad":
                                self.ally_client.send_intent(
                                    ally_step["moveX"], ally_step["moveY"],
                                    tokens=ally_step.get("tokens"),
                                    seconds=ally_step.get("seconds", 0.22),
                                    aim_deg=ally_step.get("aimDeg"),
                                )
                                ally_pad_active = True
                                self.stats["allyPadCommandsSent"] += 1
                            elif ally_pad_active:
                                self.ally_client.stop()
                                ally_pad_active = False
                        elif ally_pad_active:
                            self.ally_client.stop()
                            ally_pad_active = False
                    except Exception:
                        pass

                if self.goal == "combat_only" and self.stats["roomCleared"]:
                    if cleared_at and time.monotonic() - cleared_at >= 1.5:
                        self.stats["goalAchieved"] = True
                        self.stats["stopReason"] = "combat_cleared"
                        break
                elif self.goal == "clear_and_boon":
                    if self.stats["roomCleared"] and self.stats["boonChosen"] and (
                        (boon_granted_at and time.monotonic() - boon_granted_at >= 1.8)
                        or (not modals.get("boon") and cleared_at and time.monotonic() - cleared_at >= 5.0)
                    ):
                        self.stats["goalAchieved"] = True
                        self.stats["stopReason"] = "clear_and_boon_complete"
                        break
                    rewards_left = [r for r in (view.get("rewards") or []) if r.get("interactable", True)]
                    if self.stats["roomCleared"] and self.stats["rewardInteracted"] and not rewards_left and not modals.get("boon"):
                        if cleared_at and time.monotonic() - cleared_at >= 5.0:
                            self.stats["goalAchieved"] = True
                            self.stats["stopReason"] = "clear_and_pickup_complete"
                            break
                elif self.goal == "hub_to_first_combat_and_boon":
                    rewards_left = (
                        []
                        if already_claimed_here
                        else [r for r in (view.get("rewards") or []) if r.get("interactable", True)]
                    )
                    ready_done = (
                        bool(self.stats["dungeonRoomsEntered"])
                        and self.stats["sawCombat"]
                        and self.stats["roomCleared"]
                        and self.stats["boonChosen"]
                        and (not modals.get("boon"))
                        and (not rewards_left)
                    )
                    if ready_done:
                        if not self.stats["goalAchieved"]:
                            self.stats["goalAchieved"] = True
                            self.stats["stopReason"] = "hub_to_first_combat_and_boon_complete"
                            goal_done_at = time.monotonic()
                            self._log("Showcase seat goal achieved (Crossroads -> Erebus -> Boon + First Combat Clear)!")
                            if callable(self.on_goal_achieved):
                                try:
                                    self.on_goal_achieved(self.client.seat)
                                except Exception:
                                    pass
                        if self.external_stop is None and goal_done_at and (time.monotonic() - goal_done_at) >= self.victory_hold_sec:
                            break

                tick_sec = float(getattr(self.runtime_config, "motor_tick_sec", 0.05) or 0.05)
                dt = time.monotonic() - loop_t0
                if dt < tick_sec:
                    time.sleep(tick_sec - dt)
            else:
                self.stats["stopReason"] = "timeout"
        except KeyboardInterrupt:
            if not self.stats["stopReason"]:
                self.stats["stopReason"] = "keyboard_interrupt"
        finally:
            self._stop.set()
            self._slow_wake.set()
            if self.vision_controller is not None:
                try:
                    self.vision_controller.stop()
                except Exception:
                    pass
            try:
                self.client.stop()
            except Exception:
                pass
            if self.ally_client is not None:
                try:
                    self.ally_client.stop()
                except Exception:
                    pass
            slow_t.join(timeout=3.0)
            fast_t.join(timeout=3.0)
            self._stop_voice_pipeline()
            self.fast_brain.close()
            self.slow_brain.close()

        self.stats["durationSec"] = round(time.monotonic() - started, 2)
        self.stats["dashBlockedCount"] = int(self.motor_state.avoider.dash_blocked_count)
        self.stats["totalOutputTokens"] = int(self.stats["fastOutputTokens"]) + int(self.stats["slowOutputTokens"])
        if self.stats["fastLatenciesMs"]:
            self.stats["fastAvgLatencyMs"] = round(sum(self.stats["fastLatenciesMs"]) / len(self.stats["fastLatenciesMs"]), 1)
            fast_sec = sum(self.stats["fastLatenciesMs"]) / 1000.0
            self.stats["fastTps"] = round(self.stats["fastOutputTokens"] / max(0.001, fast_sec), 2)
        if self.stats["slowLatenciesMs"]:
            self.stats["slowAvgLatencyMs"] = round(sum(self.stats["slowLatenciesMs"]) / len(self.stats["slowLatenciesMs"]), 1)
            slow_sec = sum(self.stats["slowLatenciesMs"]) / 1000.0
            self.stats["slowTps"] = round(self.stats["slowOutputTokens"] / max(0.001, slow_sec), 2)
        if self.stats["combatSlowLatenciesMs"]:
            self.stats["combatSlowAvgLatencyMs"] = round(
                sum(self.stats["combatSlowLatenciesMs"]) / len(self.stats["combatSlowLatenciesMs"]), 1
            )
        if self.stats["decisionSlowLatenciesMs"]:
            self.stats["decisionSlowAvgLatencyMs"] = round(
                sum(self.stats["decisionSlowLatenciesMs"]) / len(self.stats["decisionSlowLatenciesMs"]), 1
            )
        return self.stats


def _parse_seat_arg(raw: str) -> int:
    try:
        val = int(raw)
    except ValueError as exc:
        raise argparse.ArgumentTypeError(f"invalid seat integer: {raw!r}") from exc
    if val < 0 or val > 16:
        raise argparse.ArgumentTypeError(f"seat must be in 0..16, got {val}")
    return val


def _parse_positive_seat_arg(raw: str) -> int:
    try:
        val = int(raw)
    except ValueError as exc:
        raise argparse.ArgumentTypeError(f"invalid seat integer: {raw!r}") from exc
    if val < 1 or val > 16:
        raise argparse.ArgumentTypeError(f"ally seat must be in 1..16, got {val}")
    return val


def build_launcher_runner_overrides(args: argparse.Namespace) -> dict[str, Any]:
    """Derive persona labels and initial combat plan/tactic overrides from launcher CLI flags."""
    preset_id = str(args.preset).strip() if getattr(args, "preset", None) else None
    preset_meta = BUILTIN_LAUNCHER_PRESETS.get(preset_id or "", {})
    ai_name = str(args.ai_name).strip() if getattr(args, "ai_name", None) else None
    persona_name = ai_name or preset_meta.get("name_zh")
    persona_tag = ai_name
    persona_role = preset_meta.get("name_zh") if preset_meta else preset_id

    pref_range = getattr(args, "preferred_range", None)
    primary_skill = str(args.primary_skill).strip().lower() if getattr(args, "primary_skill", None) else None

    initial_tactic: dict[str, Any] | None = None
    initial_plan: dict[str, Any] | None = None
    if preset_meta or pref_range is not None or primary_skill:
        eff_range = float(pref_range) if pref_range is not None else float(preset_meta.get("preferred_range", 240.0))
        eff_range = round(max(110.0, min(520.0, eff_range)), 1)
        eff_skill = primary_skill or str(preset_meta.get("primary_skill") or "primary")
        stance = str(preset_meta.get("stance") or ("high_dps" if eff_range <= 190.0 else ("dodge_first" if eff_range >= 285.0 else "balanced")))
        initial_tactic = {
            "stance": stance,
            "mode": str(preset_meta.get("mode") or ("rush_burst" if stance == "high_dps" else ("dodge_and_poke" if stance == "dodge_first" else "engage_and_kite"))),
            "keepDistance": eff_range,
            "useCast": bool(preset_meta.get("use_cast", True)),
            "useSpecial": bool(preset_meta.get("use_special", True)),
            "useDash": True,
        }
        if preset_meta.get("advice"):
            initial_tactic["advice"] = str(preset_meta["advice"])
        initial_plan = {
            "stance": stance,
            "preferredRangePx": eff_range,
            "primarySkill": eff_skill,
        }
        if preset_meta.get("advice"):
            initial_plan["tacticalNote"] = str(preset_meta["advice"])

    return {
        "persona_name": persona_name,
        "persona_tag": persona_tag,
        "persona_role": persona_role,
        "initial_combat_tactic": initial_tactic,
        "initial_combat_plan": initial_plan,
    }


def build_arg_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description="H2T D094 Real Antigravity Fast-Slow Dual-Brain Player Runner.")
    parser.add_argument(
        "--seat",
        type=_parse_seat_arg,
        default=0,
        metavar="SEAT",
        help="Guest seat number (0=auto-detect from player-observe.json with --profile-dir, or 1..16)",
    )
    parser.add_argument("--trio-root", default=None)
    parser.add_argument("--profile-dir", default=None)
    parser.add_argument("--state-dir", default=None)
    parser.add_argument("--skills-dir", default=None, help="Override injected skills directory (default tools/player/skills)")
    parser.add_argument("--fast-model", default=FAST_MODEL_DEFAULT)
    parser.add_argument("--slow-model", default=SLOW_MODEL_DEFAULT)
    parser.add_argument("--attach-boon-image", action="store_true", help="Force attaching PNG screenshot even when localized boon names are present")
    parser.add_argument("--goal", choices=("clear_and_boon", "combat_only", "duration"), default="clear_and_boon")
    parser.add_argument("--max-seconds", type=float, default=120.0, help="Max run duration in seconds (<= 0 means unlimited until stopped)")
    parser.add_argument("--wait-observe-sec", type=float, default=60.0, help="Seconds to wait for initial player-observe.json during cold startup")
    parser.add_argument("--greet-delay-sec", type=float, default=3.0, help="Seconds after entering room before AI speaks an opening greeting (<= 0 disables)")
    parser.add_argument("--preset", default=None, help="Launcher AI persona preset id (e.g. guide-newcomer, guide-veteran, rookie)")
    parser.add_argument("--ai-name", default=None, help="AI teammate display name")
    parser.add_argument("--preferred-range", type=float, default=None, help="Preferred combat engagement range in pixels")
    parser.add_argument("--primary-skill", default=None, help="Preferred primary combat skill (primary|attack|special|cast)")
    parser.add_argument("--no-world-lore", action="store_true", help="Skip injecting hades2-world-lore skill")
    parser.add_argument("--prompt-file", default=None, help="Read-only custom persona Markdown/text prompt file")
    parser.add_argument("--memory-dir", default=None, help="Long-term memory workspace directory (must not be under Saved Games)")
    parser.add_argument("--slow-interval", type=float, default=6.5)
    parser.add_argument("--fast-interval", type=float, default=1.6)
    parser.add_argument("--boon-preview-sec", "--boon-pause", dest="boon_preview_sec", type=float, default=0.4)
    parser.add_argument("--no-voice", action="store_true")
    parser.add_argument("--voice-wav", default=None)
    parser.add_argument(
        "--voice-pack",
        default=os.environ.get("H2T_VOICE_PACK", "moyuan_guide"),
        help="Voice pack id (default $H2T_VOICE_PACK or moyuan_guide)",
    )
    parser.add_argument(
        "--voice-playback",
        choices=pvb.PLAYBACK_MODES,
        default=os.environ.get("H2T_VOICE_PLAYBACK", "agents_only")
        if os.environ.get("H2T_VOICE_PLAYBACK") in pvb.PLAYBACK_MODES
        else "agents_only",
        help="Party voice local TTS playback policy (default $H2T_VOICE_PLAYBACK or agents_only)",
    )
    parser.add_argument(
        "--voice-tts",
        choices=pvb.TTS_MODES,
        default=os.environ.get("H2T_VOICE_TTS", "edge")
        if os.environ.get("H2T_VOICE_TTS") in pvb.TTS_MODES
        else "edge",
        help="Voice output TTS backend (default $H2T_VOICE_TTS or edge)",
    )
    parser.add_argument(
        "--voice-asr",
        choices=pvb.ASR_MODES,
        default=os.environ.get("H2T_VOICE_ASR", "auto")
        if os.environ.get("H2T_VOICE_ASR") in pvb.ASR_MODES
        else "auto",
        help="Streaming voice input ASR backend (default $H2T_VOICE_ASR or auto)",
    )
    parser.add_argument(
        "--voice-trigger",
        choices=("ptt", "vad", "both"),
        default=os.environ.get("H2T_VOICE_TRIGGER", "ptt")
        if os.environ.get("H2T_VOICE_TRIGGER") in ("ptt", "vad", "both")
        else "ptt",
        help="Voice input trigger mode (default $H2T_VOICE_TRIGGER or ptt)",
    )
    parser.add_argument(
        "--party-voice-url",
        default=os.environ.get("H2T_PARTY_VOICE_URL"),
        help="Optional authority authWeb URL (e.g. http://127.0.0.1:27781) for cross-machine partyVoice",
    )
    parser.add_argument(
        "--party-voice-log",
        default=os.environ.get("H2T_PARTY_VOICE_LOG"),
        help="Optional shared partyVoice JSONL log path",
    )
    parser.add_argument(
        "--party-voice-rx",
        default=os.environ.get("H2T_PARTY_VOICE_RX"),
        help="Optional guest client relay inbound JSONL path",
    )
    parser.add_argument(
        "--party-voice-tx",
        default=os.environ.get("H2T_PARTY_VOICE_TX"),
        help="Optional guest client relay outbound JSONL path",
    )
    parser.add_argument("--ally-seat", type=_parse_positive_seat_arg, default=None, metavar="SEAT", help="Optional second pure-player co-op seat (1..16)")
    parser.add_argument("--agent-config", default=None, help="Optional JSON file path for AgentRuntimeConfig overrides")
    parser.add_argument("--vision-capture-sec", type=float, default=None, help="Override background screenshot capture interval (sec)")
    parser.add_argument("--vision-push-sec", type=float, default=None, help="Override idle periodic SlowBrain vision push interval (sec)")
    parser.add_argument(
        "--vision-voice-mode",
        choices=("auto", "always", "off"),
        default=None,
        help="Voice vision attachment mode (auto|always|off)",
    )
    parser.add_argument("--vision-disabled", action="store_true", help="Disable periodic/active vision capture")
    parser.add_argument("--summary-out", default=None)
    return parser


def main(argv: list[str] | None = None) -> int:
    for stream in (sys.stdout, sys.stderr):
        try:
            reconf = getattr(stream, "reconfigure", None)
            if callable(reconf):
                reconf(encoding="utf-8", errors="replace", line_buffering=True)
        except Exception:
            pass
    parser = build_arg_parser()
    args = parser.parse_args(argv)

    if args.memory_dir and str(args.memory_dir).strip():
        try:
            ensure_not_saved_games_path(args.memory_dir, "--memory-dir")
        except ValueError as exc:
            print(f"ERROR: {exc}", file=sys.stderr)
            return 2

    has_profile_dir = bool(args.profile_dir and str(args.profile_dir).strip())
    effective_seat = int(args.seat)
    if not has_profile_dir and effective_seat == 0:
        effective_seat = 1

    state_dir = Path(args.state_dir) if args.state_dir else default_state_dir()
    skills_dir = Path(args.skills_dir) if args.skills_dir else DEFAULT_SKILLS_DIR
    cli_cfg_overrides: dict[str, Any] = {}
    if getattr(args, "vision_capture_sec", None) is not None:
        cli_cfg_overrides["capture_interval_sec"] = args.vision_capture_sec
    if getattr(args, "vision_push_sec", None) is not None:
        cli_cfg_overrides["push_interval_sec"] = args.vision_push_sec
    if getattr(args, "vision_voice_mode", None) is not None:
        cli_cfg_overrides["voice_vision_mode"] = args.vision_voice_mode
    if getattr(args, "vision_disabled", False):
        cli_cfg_overrides["enabled"] = False
    runtime_config = load_agent_runtime_config(
        config_path=getattr(args, "agent_config", None),
        cli_overrides=cli_cfg_overrides or None,
    )

    preamble_kwargs: dict[str, Any] = {
        "preset": args.preset,
        "ai_name": args.ai_name,
        "preferred_range": args.preferred_range,
        "primary_skill": args.primary_skill,
        "no_world_lore": bool(args.no_world_lore),
        "prompt_file": args.prompt_file,
        "memory_dir": args.memory_dir,
    }
    fast_preamble, fast_skill_names = build_role_preamble("fast", skills_dir=skills_dir, **preamble_kwargs)
    slow_preamble, slow_skill_names = build_role_preamble("slow", skills_dir=skills_dir, **preamble_kwargs)

    client = PlayerSeatClient(
        seat=effective_seat,
        trio_root=args.trio_root,
        profile_dir=args.profile_dir,
        state_dir=state_dir,
        runtime_config=runtime_config,
    )
    ally_client = None
    if args.ally_seat is not None and args.ally_seat != effective_seat:
        ally_client = PlayerSeatClient(
            seat=args.ally_seat,
            trio_root=args.trio_root,
            state_dir=state_dir,
        )
    brain_cwd = state_dir / "brain_cwd"
    fast_brain = AgyBrainSession(
        model_id=args.fast_model,
        name="fast-brain",
        cwd=brain_cwd,
        timeout_sec=20.0,
        system_preamble=fast_preamble,
    )
    slow_brain = AgyBrainSession(
        model_id=args.slow_model,
        name="slow-brain",
        cwd=brain_cwd,
        timeout_sec=35.0,
        system_preamble=slow_preamble,
    )

    overrides = build_launcher_runner_overrides(args)
    runner = DualBrainRunner(
        client=client,
        fast_brain=fast_brain,
        slow_brain=slow_brain,
        goal=args.goal,
        max_seconds=args.max_seconds,
        wait_observe_sec=args.wait_observe_sec,
        greet_delay_sec=args.greet_delay_sec,
        slow_interval=args.slow_interval,
        fast_interval=args.fast_interval,
        boon_preview_sec=args.boon_preview_sec,
        attach_boon_image=args.attach_boon_image,
        injected_skills={"fast": fast_skill_names, "slow": slow_skill_names},
        enable_voice=not args.no_voice,
        voice_wav=Path(args.voice_wav) if args.voice_wav else None,
        screenshot_dir=state_dir / "screenshots",
        ally_client=ally_client,
        ally_seat=args.ally_seat,
        persona_name=overrides["persona_name"],
        persona_tag=overrides["persona_tag"],
        persona_role=overrides["persona_role"],
        initial_combat_tactic=overrides["initial_combat_tactic"],
        initial_combat_plan=overrides["initial_combat_plan"],
        voice_pack=args.voice_pack,
        voice_playback=args.voice_playback,
        voice_tts=args.voice_tts,
        voice_asr=args.voice_asr,
        voice_trigger=args.voice_trigger,
        party_voice_url=args.party_voice_url,
        party_voice_log=args.party_voice_log,
        party_voice_rx=args.party_voice_rx,
        party_voice_tx=args.party_voice_tx,
        runtime_config=runtime_config,
    )
    summary = runner.run()
    if args.summary_out:
        out_p = Path(args.summary_out)
        out_p.parent.mkdir(parents=True, exist_ok=True)
        out_p.write_text(json.dumps(summary, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    print(json.dumps(summary, ensure_ascii=False, indent=2), flush=True)
    return 0 if (summary.get("goalAchieved") or args.goal == "duration") else 1


if __name__ == "__main__":
    raise SystemExit(main())
