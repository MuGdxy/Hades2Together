"""Prompt builders, model routing, role preambles, and SlowBrain decision reducer (D094).

Extracted from `run_dual_brain.py` so prompt construction, skill injection preambles,
streaming thought extraction, and blackboard plan updates live in a focused module.
"""

from __future__ import annotations

import json
from pathlib import Path
import re
import sys
import threading
import time
from typing import Any, Protocol

HERE = Path(__file__).resolve().parent
if str(HERE) not in sys.path:
    sys.path.insert(0, str(HERE))

from agent_config import AgentRuntimeConfig  # noqa: E402
from agent_tools import execute_agent_tool, set_hub_intent  # noqa: E402
from agy_client import (  # noqa: E402
    FAST_MODEL_DEFAULT,
    SLOW_MODEL_DEFAULT,
    SLOW_MODEL_HIGH,
    SLOW_MODEL_LOW,
    SLOW_MODEL_MEDIUM,
)
from blackboard import (  # noqa: E402
    Blackboard,
    format_overhead_thought,
    normalize_stance,
)
from player_view import (  # noqa: E402
    format_fast_observe_text,
    format_observe_text,
)
from skills import (  # noqa: E402
    load_skills,
    render_injected_skills,
    skill_names,
)
from vision_controller import VisionController  # noqa: E402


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
