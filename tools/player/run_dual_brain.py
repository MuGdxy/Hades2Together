"""Real Antigravity Fast-Slow Dual-Brain Player Agent Orchestrator (D094).

Architecture:
  - Fast Brain (`gemini-4-hydrogen-low` via persistent `agy acp`):
      Real-time combat micro-intent + execution of slow brain's tactical stance,
      boon/shop/door decisions, paired with a 10 Hz pure-player motor actuator
      that writes ONLY stock player inputs (`own-input.txt`, `guestui-cmd.txt`,
      `exit-vote.txt`, `talk.txt`). ZERO cheat primitives.
  - Slow Brain (`gemini-4-neon-high` via persistent `agy acp`, multimodal):
      Strategic & resource decision-maker (boon 3-choose-1 with real options +
      guest window screenshot, shop/cauldron purchase, next exit door choice,
      build direction & combat stance `dodge_first` | `high_dps` | `balanced`).
      Maintains the **Gemini community persona** (亲切、机敏、轻快鼓励队友、
      偶尔小俏皮) across its system prompt, decision rationales, and real-time
      overhead Chinese thought bubbles (`player-thought.txt` -> guest-probe.lua).
  - Shared Blackboard (`tools/player/blackboard.py`) + Always-On Voice Stream
      (`tools/player/voice_stream.py` with dBFS silence filtering).
"""

from __future__ import annotations

import argparse
import json
import math
import sys
import threading
import time
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Protocol

HERE = Path(__file__).resolve().parent
if str(HERE) not in sys.path:
    sys.path.insert(0, str(HERE))

from agy_client import (  # noqa: E402
    FAST_MODEL_DEFAULT,
    SLOW_MODEL_DEFAULT,
    AgyBrainSession,
)
from blackboard import (  # noqa: E402
    Blackboard,
    STANCE_LABELS,
    VALID_STANCES,
    default_state_dir,
    format_overhead_thought,
    normalize_stance,
)
from cli import (  # noqa: E402
    BUTTON_BITS,
    PlayerSeatClient,
    format_observe_text,
    normalize_vec,
    screen_angle_deg,
)
from voice_stream import VoiceFilterConfig, VoiceStreamThread  # noqa: E402


# ------------------------------------------------------ Gemini Persona Prompts

GEMINI_SLOW_SYSTEM_PROMPT = """你是 Hades II 联机模式里的慢脑战术与构筑搭档，保持【Gemini 社区形象人设】：
- 性格：亲切温暖、机敏灵动、轻快爱鼓励队友、偶尔带一点小俏皮（像懂游戏的星光搭档），说话自然有活人感，不油腻不啰嗦。
- 职责（纯玩家视角，绝无作弊）：
  1. 战斗习惯指导：明确输出 `combatTactic.stance`（三选一：`dodge_first` 注重闪躲 / `high_dps` 注重高输出 / `balanced` 均衡），并给出对应的 `keepDistance`、`retreatHpPct`、`useCast`、`useSpecial`、`useDash` 与简短中文建议 `advice`。
     - 血量下降、周围敌人贴近或弹幕密集时，果断切 `dodge_first` 提醒队友先躲再打；
     - 局势稳健、残血收割或安全输出窗口时，可以切 `high_dps` 鼓舞队友火力全开；
     - 常规开局或过渡用 `balanced`。
  2. 掉落物/祝福三选一（`boonDecision`）：当看到 `modals.boon`（真实选项 + 窗口截图）时，结合当前武器、已有祝福和血量，明确选出 1-based `index` 与 `name`，并给出一句轻快靠谱的理由。
  3. 商店/釜购买（`shopDecision`）：当看到 `shopItems` / 商店列表与金币 `wallet` 时，判断是否购买某项（`action: "buy" | "skip"`，`item`，`index`，`reason`）。
  4. 下间房门选择（`doorDecision`）：当房间清空且门已解锁时，选出推荐的 `doorId` 与理由。
  5. 头顶实时中文思考（`thought`）：**必填**，10~22个常用汉字，Gemini 社区人设口吻，精炼生动，直接显示在角色头顶（不要带换行、不要带 emoji、不要用【】符号或生僻字，保持单行清晰可读）。

重要约束：
- 严禁调用任何工具！只输出一个合法 JSON 对象，不要包含额外解释或代码块以外的文字。
- JSON 结构：
{
  "thought": "简短中文头顶思考（12~30字，Gemini社区人设，亲切轻快）",
  "thoughtStance": "dodge_first | high_dps | balanced | decision",
  "buildGoal": "当前构筑方向",
  "combatTactic": {
    "stance": "dodge_first | high_dps | balanced",
    "mode": "engage_and_kite | dodge_and_poke | rush_burst",
    "keepDistance": 180,
    "retreatHpPct": 0.35,
    "dashAggression": 0.5,
    "attackCadence": 1.0,
    "useCast": true,
    "useSpecial": true,
    "useDash": true,
    "priorityTargets": [],
    "advice": "给快脑的战术建议"
  },
  "boonDecision": null 或 {"opportunity": "...", "index": 1, "name": "BoonName", "reason": "Gemini口吻理由"},
  "shopDecision": null 或 {"action": "buy" | "skip", "index": 1, "item": "ItemName", "reason": "Gemini口吻理由"},
  "doorDecision": null 或 {"doorId": 12345, "reason": "Gemini口吻理由"}
}"""

FAST_BRAIN_SYSTEM_PROMPT = """你是 Hades II 联机模式的实时操作快脑（纯玩家视角，严禁任何作弊）。
你根据当前纯玩家观测与慢脑策略卡（`combatTactic.stance`、`boonDecision`、`shopDecision`、`doorDecision`），输出接下来 1.5~2 秒内的短时操作意图。
- 若慢脑给出 `boonDecision` 且当前 `modals.boon` 打开，必须输出 `intent: "choose_boon"` 并填 `boonChoiceIndex`。
- 若慢脑 `stance == "dodge_first"`，倾向 `kite_dodge`，提高 `dashBias`（0.7~0.95），多用 `special`/`cast` 保持距离。
- 若慢脑 `stance == "high_dps"`，倾向 `burst_combo`，`attackKind: "combo"`，积极贴近打满普攻+特技。
- 若敌人已清空且有可交互掉落物，输出 `approach_reward` 或 `interact_reward`。
- 严禁调用任何工具！只输出一个紧凑 JSON 对象：
{
  "intent": "engage | kite_dodge | burst_combo | approach_reward | interact_reward | choose_boon | buy_shop | vote_door | advance_dialogue | skip_cutscene | retreat | idle",
  "targetKey": null 或 "目标key",
  "attackKind": "primary | special | cast | combo",
  "strafeSign": -1 | 0 | 1,
  "dashBias": 0.5,
  "boonChoiceIndex": null 或 1,
  "reason": "不超过20字的简短原因"
}"""


class BrainBackend(Protocol):
    model_id: str

    def ask_json(self, prompt_text: str, image_path: str | Path | None = None) -> dict[str, Any]: ...

    def close(self) -> None: ...


# --------------------------------------------------- Slow Brain Decision Logic

def build_slow_prompt(
    view: dict[str, Any],
    plan: dict[str, Any],
    trigger: str,
    events: list[dict[str, Any]],
    voice_segments: list[dict[str, Any]],
    shop_context: dict[str, Any] | None = None,
) -> str:
    obs_text = format_observe_text(view)
    cur_tactic = plan.get("combatTactic") or {}
    parts = [
        GEMINI_SLOW_SYSTEM_PROMPT,
        "",
        f"=== 触发原因: {trigger} ===",
        obs_text,
        "",
        f"当前策略卡: stance={cur_tactic.get('stance', 'balanced')}, buildGoal={plan.get('buildGoal')}, version={plan.get('version')}",
    ]
    if shop_context:
        parts.append("商店/釜上下文: " + json.dumps(shop_context, ensure_ascii=False))
    elif view.get("shopItems"):
        parts.append("场景商店/可交互项: " + json.dumps(view["shopItems"][:6], ensure_ascii=False))
    if events:
        ev_lines = [f"- [{e.get('priority')}] {e.get('kind')}: {e.get('summary')}" for e in events[-5:]]
        parts.append("近期事件:\n" + "\n".join(ev_lines))
    if voice_segments:
        v_lines = [f"- 语音段#{v.get('id')} dur={v.get('durationSec')}s rms={v.get('rmsDb')}dB note={v.get('note', '')}" for v in voice_segments[-3:]]
        parts.append("队友语音线索:\n" + "\n".join(v_lines))
    if trigger == "boon_modal":
        parts.append("请立刻为当前 modals.boon 的真实选项做出三选一决定（填好 boonDecision 的 opportunity、1-based index、name 和 reason），thoughtStance 设为 \"decision\"，并用 Gemini 社区人设写一句头顶思考！")
    elif trigger == "shop_modal":
        parts.append("请根据当前金币与商店/釜商品列表做出购买决定（填好 shopDecision），thoughtStance 设为 \"decision\"，并写一句 Gemini 社区人设头顶思考！")
    elif trigger == "stance_review":
        prev_st = cur_tactic.get("stance", "balanced")
        parts.append(
            f"请结合战况复盘攻击习惯（当前 stance={prev_st}）：如果血量偏低或压力大就切 dodge_first 稳妥闪躲，"
            "如果状态健康或敌人不多适合收割就切 high_dps 火力全开，并用 Gemini 社区人设更新头顶思考！"
        )
    parts.append("\n请直接输出严格合法的 JSON 对象（不要调用任何工具）：")
    return "\n".join(parts)


def apply_slow_decision(
    bb: Blackboard,
    decision: dict[str, Any],
    view: dict[str, Any],
    trigger: str,
    source: str = "slow-brain",
) -> dict[str, Any]:
    """Validate and merge a slow-brain JSON decision into the shared Blackboard."""
    patch: dict[str, Any] = {"persona": "gemini_community"}
    if isinstance(decision.get("buildGoal"), str) and decision["buildGoal"].strip():
        patch["buildGoal"] = decision["buildGoal"].strip()

    tactic_in = decision.get("combatTactic")
    stance = normalize_stance(
        (tactic_in or {}).get("stance") if isinstance(tactic_in, dict) else decision.get("stance")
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
    # Ensure stance-consistent sane defaults if omitted
    if stance == "dodge_first":
        tactic_patch.setdefault("keepDistance", 235.0)
        tactic_patch.setdefault("retreatHpPct", 0.45)
        tactic_patch.setdefault("dashAggression", 0.85)
        tactic_patch.setdefault("attackCadence", 0.75)
    elif stance == "high_dps":
        tactic_patch.setdefault("keepDistance", 150.0)
        tactic_patch.setdefault("retreatHpPct", 0.2)
        tactic_patch.setdefault("dashAggression", 0.45)
        tactic_patch.setdefault("attackCadence", 1.35)
    else:
        tactic_patch.setdefault("keepDistance", 185.0)
        tactic_patch.setdefault("retreatHpPct", 0.35)
        tactic_patch.setdefault("dashAggression", 0.55)
        tactic_patch.setdefault("attackCadence", 1.0)
    patch["combatTactic"] = tactic_patch

    # Validate boonDecision against real modals.boon options when present
    boon_modal = (view.get("modals") or {}).get("boon")
    boon_dec = decision.get("boonDecision")
    if isinstance(boon_modal, dict) and isinstance(boon_modal.get("options"), list) and boon_modal["options"]:
        opts = boon_modal["options"]
        chosen_idx = 1
        chosen_name = opts[0].get("name")
        reason = "星光直觉：这个祝福最顺手！"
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

    thought_stance = str(decision.get("thoughtStance") or "").strip().lower()
    if thought_stance not in ("dodge_first", "high_dps", "balanced", "decision"):
        thought_stance = "decision" if trigger in ("boon_modal", "shop_modal", "room_clear") else stance
    raw_thought = str(decision.get("thought") or "").strip()
    if not raw_thought:
        if trigger == "boon_modal" and patch.get("boonDecision"):
            raw_thought = f"拿下第{patch['boonDecision']['index']}个祝福，火力升级啦~"
        elif stance == "dodge_first":
            raw_thought = "先绕着走躲弹幕，稳住节奏再反打~"
        elif stance == "high_dps":
            raw_thought = "好机会！贴脸火力全开一波带走！"
        else:
            raw_thought = "保持灵巧走位，法阵接普攻稳稳推进~"
    patch["thoughtStance"] = thought_stance
    patch["thought"] = format_overhead_thought(raw_thought, thought_stance)
    return bb.write_plan(patch, source=source)


# -------------------------------------------- Fast Brain + 10 Hz Motor Control

def build_fast_prompt(
    view: dict[str, Any],
    plan: dict[str, Any],
    voice_segments: list[dict[str, Any]],
) -> str:
    tactic = plan.get("combatTactic") or {}
    parts = [
        FAST_BRAIN_SYSTEM_PROMPT,
        "",
        "=== 当前纯玩家观测 ===",
        format_observe_text(view),
        "",
        "=== 慢脑策略卡 ===",
        json.dumps(
            {
                "stance": tactic.get("stance", "balanced"),
                "keepDistance": tactic.get("keepDistance", 185),
                "retreatHpPct": tactic.get("retreatHpPct", 0.35),
                "advice": tactic.get("advice"),
                "boonDecision": plan.get("boonDecision"),
                "shopDecision": plan.get("shopDecision"),
                "doorDecision": plan.get("doorDecision"),
            },
            ensure_ascii=False,
        ),
    ]
    if voice_segments:
        parts.append("新语音线索: " + json.dumps(voice_segments[-2:], ensure_ascii=False))
    parts.append("\n只输出紧凑 JSON 对象（不要调用任何工具）：")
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
    press_until: float = -1.0
    next_press: float = -1.0
    active_button: int = 0
    swing_count: int = 0
    strafe_sign: int = 1
    last_strafe_flip: float = 0.0
    anchor_x: float | None = None
    anchor_y: float | None = None
    boon_seen_at: dict[str, float] = field(default_factory=dict)
    boon_decision_seen_at: dict[str, float] = field(default_factory=dict)


def stance_parameters(plan: dict[str, Any]) -> dict[str, Any]:
    """Derive concrete motor combat parameters from slow brain's combatTactic.stance."""
    tactic = plan.get("combatTactic") or {}
    stance = normalize_stance(tactic.get("stance"))
    if stance == "dodge_first":
        return {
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
    if stance == "high_dps":
        return {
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
    return {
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


def compute_motor_step(
    view: dict[str, Any],
    plan: dict[str, Any],
    fast_intent: dict[str, Any],
    ms: MotorState,
    now: float,
    boon_display_pause: float = 1.2,
) -> dict[str, Any]:
    """Pure 10 Hz motor decision translating view + slow plan + fast intent -> pure-player action."""
    modals = view.get("modals") or {}
    hero = view.get("hero") or {}

    # 1. Cutscene lock -> skip via guest UI
    if modals.get("cutsceneLock"):
        if now - ms.last_cutscene_at >= 1.2:
            ms.last_cutscene_at = now
            return {"type": "cutscene_skip"}
        return {"type": "wait", "reason": "cutscene_wait"}

    # 2. Dialogue modal -> advance via guest talk channel
    if modals.get("dialogue"):
        if now - ms.last_talk_at >= 0.7:
            ms.last_talk_at = now
            return {"type": "talk", "op": "advance"}
        return {"type": "wait", "reason": "dialogue_wait"}

    # 3. Boon 3-choose-1 modal -> wait for slow brain's boonDecision, pause briefly for OBS, then click!
    boon_modal = modals.get("boon")
    if isinstance(boon_modal, dict) and boon_modal.get("options"):
        op_key = str(boon_modal.get("opportunity") or "boon")
        ms.boon_seen_at.setdefault(op_key, now)
        bd = plan.get("boonDecision")
        if isinstance(bd, dict) and (bd.get("opportunity") in (None, op_key)) and isinstance(bd.get("index"), int):
            dec_at = ms.boon_decision_seen_at.setdefault(op_key, now)
            if now - dec_at >= boon_display_pause and now - ms.last_boon_click_at >= 1.0:
                ms.last_boon_click_at = now
                return {
                    "type": "boon_choose",
                    "index": int(bd["index"]),
                    "name": bd.get("name"),
                    "opportunity": op_key,
                }
            return {"type": "stop", "reason": "boon_display_pause"}
        # Fallback only if slow brain took far too long (>38s): pick index 1 so we never soft-lock
        if now - ms.boon_seen_at[op_key] >= 38.0 and now - ms.last_boon_click_at >= 1.0:
            ms.last_boon_click_at = now
            return {"type": "boon_choose", "index": 1, "name": boon_modal["options"][0].get("name"), "opportunity": op_key}
        return {"type": "stop", "reason": "waiting_slow_boon_decision"}

    if not hero or hero.get("alive") is False:
        return {"type": "stop", "reason": "hero_unavailable"}

    # 4. Active combat -> stance-aware multi-enemy kiting, dashing, casting, attacking
    enemies = view.get("enemies") or []
    if enemies:
        sp = stance_parameters(plan)
        stance = sp["stance"]
        tactic = plan.get("combatTactic") or {}
        use_cast = bool(tactic.get("useCast", True))
        use_special = bool(tactic.get("useSpecial", True))
        use_dash = bool(tactic.get("useDash", True))

        # Remember an open-space arena anchor (first combat position shifted toward initial enemies)
        hx, hy = hero.get("x"), hero.get("y")
        if isinstance(hx, (int, float)) and isinstance(hy, (int, float)):
            if ms.anchor_x is None:
                ex0 = float(enemies[0].get("dx") or 0.0)
                ey0 = float(enemies[0].get("dy") or 0.0)
                ms.anchor_x = float(hx) + ex0 * 0.45
                ms.anchor_y = float(hy) + ey0 * 0.45

        # Select target: honor fast_intent targetKey or priorityTargets, else nearest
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

        # Flip strafe direction every ~2.2s or honor fast brain's strafeSign
        if fast_intent.get("strafeSign") in (-1, 1):
            ms.strafe_sign = int(fast_intent["strafeSign"])
        elif now - ms.last_strafe_flip >= 2.2:
            ms.strafe_sign = -ms.strafe_sign
            ms.last_strafe_flip = now
        px, py = -ny * ms.strafe_sign, nx * ms.strafe_sign

        # Multi-enemy + projectile repulsion field (prevents getting cornered by packs!)
        rep_x, rep_y = 0.0, 0.0
        crowded_count = 0
        any_telegraph_close = False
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
            if isinstance(e.get("act"), dict) and e["act"].get("weapon") and ed <= sp["dodge_enemy_dist"] + 65.0:
                any_telegraph_close = True

        projs = view.get("hostileProjectiles") or []
        close_proj = projs[0] if projs and float(projs[0].get("dist", 9999)) <= sp["dodge_proj_dist"] else None
        for pr in projs[:6]:
            pd = float(pr.get("dist") or 9999.0)
            if pd < sp["dodge_proj_dist"] and pd > 1e-3:
                pdx = float(pr.get("dx") or 0.0)
                pdy = float(pr.get("dy") or 0.0)
                # Dodge perpendicular + slightly away from incoming projectile
                rep_x += (-pdy / pd) * ms.strafe_sign * 1.4 - (pdx / pd) * 0.5
                rep_y += (pdx / pd) * ms.strafe_sign * 1.4 - (pdy / pd) * 0.5

        # Gentle pull back toward arena center if we drifted > 480 units from anchor (avoids wall corners)
        pull_x, pull_y = 0.0, 0.0
        if ms.anchor_x is not None and isinstance(hx, (int, float)) and isinstance(hy, (int, float)):
            adx, ady = ms.anchor_x - float(hx), ms.anchor_y - float(hy)
            adist = math.hypot(adx, ady)
            if adist > 420.0:
                pull_x, pull_y = (adx / adist) * 0.65, (ady / adist) * 0.65

        nearest_dist = float(enemies[0].get("dist") or 9999.0)
        hp_pct = hero.get("hpPct")
        low_hp = isinstance(hp_pct, (int, float)) and hp_pct < sp["retreat_hp"]

        # Snare nearby pack with Cast (Attack1) right before dashing away!
        if use_cast and (now - ms.last_cast_at >= sp["cast_cooldown"]) and nearest_dist <= 215.0:
            ms.last_cast_at = now
            ex_x, ex_y = normalize_vec(rep_x + px * 0.6 + pull_x, rep_y + py * 0.6 + pull_y)
            return {
                "type": "pad",
                "moveX": ex_x * 0.5,
                "moveY": ex_y * 0.5,
                "buttons": BUTTON_BITS["cast"],
                "seconds": 0.16,
                "aimDeg": aim_deg,
                "reason": f"cast_snare_{stance}",
            }

        # Dodge / dash check
        threat_dash = False
        dash_x, dash_y = normalize_vec(rep_x + px * 0.75 + pull_x, rep_y + py * 0.75 + pull_y)
        if abs(dash_x) < 1e-3 and abs(dash_y) < 1e-3:
            dash_x, dash_y = normalize_vec(-nx * 0.7 + px * 0.7, -ny * 0.7 + py * 0.7)
        if use_dash and (now - ms.last_dash_at >= sp["dash_cooldown"]):
            if close_proj is not None:
                threat_dash = True
            elif stance == "dodge_first" and (nearest_dist <= sp["dodge_enemy_dist"] or any_telegraph_close or low_hp):
                threat_dash = True
            elif stance == "balanced" and (nearest_dist <= sp["dodge_enemy_dist"] or any_telegraph_close or crowded_count >= 2 or low_hp):
                threat_dash = True
            elif stance == "high_dps" and (nearest_dist <= sp["dodge_enemy_dist"] or dist > 360.0):
                if dist > 360.0 and nearest_dist > sp["dodge_enemy_dist"]:
                    dash_x, dash_y = nx, ny  # Aggressive dash-in to close gap!
                threat_dash = True

        if threat_dash:
            ms.last_dash_at = now
            ms.press_until = -1.0
            return {
                "type": "pad",
                "moveX": dash_x,
                "moveY": dash_y,
                "buttons": BUTTON_BITS["dash"],
                "seconds": 0.20,
                "aimDeg": aim_deg,
                "reason": f"dash_{stance}",
            }

        # Kite away while firing Staff Special (Attack3, 500+ range!) when close or low HP
        if low_hp or nearest_dist < sp["keep_dist"] - 45.0:
            kx, ky = normalize_vec(rep_x * 1.15 + px * 0.8 + pull_x, rep_y * 1.15 + py * 0.8 + pull_y)
            if abs(kx) < 1e-3 and abs(ky) < 1e-3:
                kx, ky = normalize_vec(-nx * 0.65 + px * 0.75, -ny * 0.65 + py * 0.75)
            btn = 0
            if use_special and now - ms.last_special_at >= sp["special_cooldown"] and dist <= 520.0:
                ms.last_special_at = now
                btn = BUTTON_BITS["special"]
            return {
                "type": "pad",
                "moveX": kx,
                "moveY": ky,
                "buttons": btn,
                "seconds": 0.22,
                "aimDeg": aim_deg,
                "reason": f"kite_{stance}",
            }

        # Approach target if outside weapon range
        if dist > sp["attack_enter"]:
            ax, ay = normalize_vec(nx * 0.8 + px * 0.45 + rep_x * 0.5, ny * 0.8 + py * 0.45 + rep_y * 0.5)
            return {
                "type": "pad",
                "moveX": ax,
                "moveY": ay,
                "buttons": 0,
                "seconds": 0.24,
                "aimDeg": aim_deg,
                "reason": f"approach_{stance}",
            }

        # Within attack range: weave Special (ranged) & Primary (mid/close)
        if now >= ms.next_press and now >= ms.press_until:
            fast_atk = str(fast_intent.get("attackKind") or "").lower()
            if use_special and (
                dist > sp["melee_range"]
                or sp["prefer_special"] >= 0.8
                or (fast_atk == "special" and now - ms.last_special_at >= sp["special_cooldown"])
                or (now - ms.last_special_at >= sp["special_cooldown"] and ms.swing_count % 2 == 1)
            ):
                chosen_btn = BUTTON_BITS["special"]
                ms.last_special_at = now
                ms.swing_count += 1
            else:
                chosen_btn = BUTTON_BITS["primary"]
                ms.swing_count += 1
            ms.active_button = chosen_btn
            ms.press_until = now + sp["press_sec"]
            ms.next_press = ms.press_until + sp["release_sec"]

        buttons = ms.active_button if now < ms.press_until else 0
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
            "buttons": buttons,
            "seconds": 0.20,
            "aimDeg": aim_deg,
            "reason": f"attack_{stance}",
        }

    # 5. Room cleared (no alive enemies) -> walk to interactable reward & press Use!
    rewards = [r for r in (view.get("rewards") or []) if r.get("interactable", True) and r.get("state") in (None, "present")]
    if rewards:
        rew = rewards[0]
        rdx = float(rew.get("dx") or 0.0)
        rdy = float(rew.get("dy") or 0.0)
        rdist = float(rew.get("dist") or math.hypot(rdx, rdy))
        if rdist <= 115.0:
            if now - ms.last_use_at >= 0.45:
                ms.last_use_at = now
                return {"type": "pad", "moveX": 0.0, "moveY": 0.0, "buttons": BUTTON_BITS["use"], "seconds": 0.25, "reason": "use_reward"}
            return {"type": "stop", "reason": "wait_reward_open"}
        nx, ny = normalize_vec(rdx, rdy)
        return {
            "type": "pad",
            "moveX": nx,
            "moveY": ny,
            "buttons": 0,
            "seconds": 0.28,
            "aimDeg": screen_angle_deg(rdx, rdy),
            "reason": "approach_reward",
        }

    # 6. Shop decision execution (if slow brain decided to buy a nearby shop item)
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
        if sdist <= 115.0:
            if now - ms.last_use_at >= 0.55:
                ms.last_use_at = now
                return {"type": "pad", "moveX": 0.0, "moveY": 0.0, "buttons": BUTTON_BITS["use"], "seconds": 0.25, "reason": "buy_shop_item"}
            return {"type": "stop", "reason": "wait_shop_buy"}
        nx, ny = normalize_vec(sdx, sdy)
        return {"type": "pad", "moveX": nx, "moveY": ny, "buttons": 0, "seconds": 0.28, "reason": "approach_shop"}

    # 7. Door decision execution (if unlocked doors and slow brain picked one)
    door_dec = plan.get("doorDecision")
    unlocked_doors = [d for d in (view.get("doors") or []) if d.get("interactable")]
    if isinstance(door_dec, dict) and door_dec.get("doorId") and unlocked_doors and fast_intent.get("intent") == "vote_door":
        return {"type": "door_vote", "op": "start", "doorId": int(door_dec["doorId"])}

    return {"type": "stop", "reason": "idle"}


# ----------------------------------------------------------- Dual-Brain Runner

class DualBrainRunner:
    """Runs Fast Brain (hydrogen-low) + Slow Brain (neon-high) + Voice Stream asynchronously."""

    def __init__(
        self,
        client: PlayerSeatClient,
        fast_brain: BrainBackend,
        slow_brain: BrainBackend,
        goal: str = "clear_and_boon",
        max_seconds: float = 120.0,
        slow_interval: float = 7.5,
        fast_interval: float = 1.6,
        boon_display_pause: float = 1.4,
        enable_voice: bool = True,
        voice_wav: Path | None = None,
        screenshot_dir: Path | None = None,
        ally_client: PlayerSeatClient | None = None,
    ):
        self.client = client
        self.ally_client = ally_client
        self.ally_motor_state = MotorState()
        self.bb = client.blackboard
        self.fast_brain = fast_brain
        self.slow_brain = slow_brain
        self.goal = goal
        self.max_seconds = float(max_seconds)
        self.slow_interval = float(slow_interval)
        self.fast_interval = float(fast_interval)
        self.boon_display_pause = float(boon_display_pause)
        self.enable_voice = enable_voice
        self.voice_wav = voice_wav
        self.screenshot_dir = screenshot_dir or (self.bb.root / "screenshots")
        self.screenshot_dir.mkdir(parents=True, exist_ok=True)

        self._stop = threading.Event()
        self._slow_wake = threading.Event()
        self._slow_lock = threading.Lock()
        self._pending_slow_trigger: str | None = None
        self._pending_slow_shot: str | None = None

        self._view_lock = threading.Lock()
        self._latest_view: dict[str, Any] | None = None
        self._fast_intent: dict[str, Any] = {"intent": "engage", "attackKind": "combo", "strafeSign": 1}

        self.motor_state = MotorState()
        self.voice_thread: VoiceStreamThread | None = None

        # Telemetry for report & live readback
        self.stats: dict[str, Any] = {
            "fastModel": getattr(fast_brain, "model_id", FAST_MODEL_DEFAULT),
            "slowModel": getattr(slow_brain, "model_id", SLOW_MODEL_DEFAULT),
            "fastCalls": 0,
            "fastOk": 0,
            "fastLatenciesMs": [],
            "slowCalls": 0,
            "slowOk": 0,
            "slowLatenciesMs": [],
            "stancesObserved": [],
            "thoughtsShown": [],
            "overheadObstacleIds": [],
            "padCommandsSent": 0,
            "allyPadCommandsSent": 0,
            "screenshotsCaptured": 0,
            "voiceSegmentsSeen": 0,
            "sawCombat": False,
            "roomCleared": False,
            "rewardInteracted": False,
            "boonModalSeen": False,
            "boonDecision": None,
            "boonChosen": False,
            "boonGranted": None,
            "timeline": [],
            "goalAchieved": False,
            "stopReason": "",
        }
        self._requested_boon_ops: set[str] = set()
        self._initial_grant_seq: int | None = None

    def _log(self, msg: str) -> None:
        ts = time.strftime("%H:%M:%S")
        line = f"[{ts}] {msg}"
        print(line, flush=True)
        self.stats["timeline"].append({"ts": round(time.time(), 2), "msg": msg})

    def _trigger_slow(self, reason: str, screenshot_path: str | None = None) -> None:
        with self._slow_lock:
            # High-priority triggers (boon_modal / shop_modal) are never overwritten by lower ones
            if self._pending_slow_trigger not in ("boon_modal", "shop_modal") or reason in ("boon_modal", "shop_modal"):
                self._pending_slow_trigger = reason
                if screenshot_path:
                    self._pending_slow_shot = screenshot_path
        self._slow_wake.set()

    def _slow_worker(self) -> None:
        last_slow_at = 0.0
        while not self._stop.is_set():
            woke = self._slow_wake.wait(timeout=0.5)
            if self._stop.is_set():
                break
            with self._view_lock:
                view = self._latest_view
            if view is None:
                continue

            with self._slow_lock:
                trigger = self._pending_slow_trigger
                shot_path = self._pending_slow_shot
                self._pending_slow_trigger = None
                self._pending_slow_shot = None
            self._slow_wake.clear()

            now = time.monotonic()
            voice_segs = self.bb.read_voice_segments(consumer="slow", advance=True)
            if voice_segs:
                self.stats["voiceSegmentsSeen"] += len(voice_segs)
                if not trigger:
                    trigger = "voice_command"
            if not trigger:
                if (view.get("enemyCount", 0) > 0) and (now - last_slow_at >= self.slow_interval):
                    trigger = "stance_review"
                else:
                    continue

            events = self.bb.read_events(consumer="slow", advance=True, limit=8)
            plan = self.bb.read_plan()
            prompt = build_slow_prompt(view, plan, trigger=trigger, events=events, voice_segments=voice_segs)

            # Capture a fresh guest window screenshot on boon_modal or first combat assessment if not already given
            if shot_path is None and trigger in ("boon_modal", "combat_start", "shop_modal"):
                shot = self.client.capture_screenshot(
                    out_path=self.screenshot_dir / f"slow_{trigger}_{int(time.time() * 1000)}.png"
                )
                if shot.get("ok"):
                    shot_path = shot["path"]
                    self.stats["screenshotsCaptured"] += 1

            self._log(f"SlowBrain ({self.stats['slowModel']}) triggered: {trigger} (img={'yes' if shot_path else 'no'})")
            res = self.slow_brain.ask_json(prompt, image_path=shot_path)
            self.stats["slowCalls"] += 1
            if "latencyMs" in res:
                self.stats["slowLatenciesMs"].append(res["latencyMs"])
            last_slow_at = time.monotonic()

            if res.get("ok") and isinstance(res.get("data"), dict):
                self.stats["slowOk"] += 1
                updated = apply_slow_decision(self.bb, res["data"], view, trigger=trigger)
                stance = (updated.get("combatTactic") or {}).get("stance", "balanced")
                thought = updated.get("thought") or ""
                th_stance = updated.get("thoughtStance") or stance
                if stance not in self.stats["stancesObserved"]:
                    self.stats["stancesObserved"].append(stance)
                if thought:
                    self.client.set_thought(thought, stance=th_stance, ttl=22.0)
                    self.stats["thoughtsShown"].append({
                        "ts": round(time.time(), 2),
                        "trigger": trigger,
                        "stance": th_stance,
                        "combatStance": stance,
                        "text": thought,
                    })
                if updated.get("boonDecision") and trigger == "boon_modal":
                    self.stats["boonDecision"] = updated["boonDecision"]
                self._log(
                    f"SlowBrain OK ({res.get('latencyMs')}ms) stance={stance} thought={thought}"
                    + (f" boon={updated.get('boonDecision')}" if trigger == "boon_modal" else "")
                )
            else:
                self._log(f"SlowBrain err ({res.get('latencyMs')}ms): {res.get('error')}")
                # If boon_modal failed, ensure a graceful Gemini-persona fallback decision so run never stalls
                if trigger == "boon_modal":
                    boon_modal = (view.get("modals") or {}).get("boon") or {}
                    opts = boon_modal.get("options") or []
                    if opts:
                        # Prefer highest rarity
                        rank = {"Heroic": 4, "Epic": 3, "Rare": 2, "Common": 1}
                        best_i, best_o = max(enumerate(opts, start=1), key=lambda kv: rank.get(kv[1].get("rarity"), 0))
                        fallback = {
                            "thought": f"这个{best_o.get('rarity', '')}祝福超亮眼，果断拿下第{best_i}个！",
                            "thoughtStance": "decision",
                            "combatTactic": {"stance": (plan.get("combatTactic") or {}).get("stance", "balanced")},
                            "boonDecision": {
                                "opportunity": boon_modal.get("opportunity"),
                                "index": best_i,
                                "name": best_o.get("name"),
                                "reason": "星光保底优选最高稀有度祝福",
                            },
                        }
                        updated = apply_slow_decision(self.bb, fallback, view, trigger=trigger, source="slow-brain-fallback")
                        self.stats["boonDecision"] = updated.get("boonDecision")
                        self.client.set_thought(updated["thought"], stance="decision", ttl=20.0)
                        self.stats["thoughtsShown"].append({
                            "ts": round(time.time(), 2),
                            "trigger": trigger,
                            "stance": "decision",
                            "combatStance": (updated.get("combatTactic") or {}).get("stance", "balanced"),
                            "text": updated["thought"],
                        })

    def _fast_llm_worker(self) -> None:
        while not self._stop.is_set():
            t0 = time.monotonic()
            with self._view_lock:
                view = self._latest_view
            if view is None:
                time.sleep(0.2)
                continue
            plan = self.bb.read_plan()
            voice_segs = self.bb.read_voice_segments(consumer="fast", advance=True)
            prompt = build_fast_prompt(view, plan, voice_segments=voice_segs)
            res = self.fast_brain.ask_json(prompt)
            self.stats["fastCalls"] += 1
            if "latencyMs" in res:
                self.stats["fastLatenciesMs"].append(res["latencyMs"])
            if res.get("ok") and isinstance(res.get("data"), dict):
                self.stats["fastOk"] += 1
                with self._view_lock:
                    self._fast_intent = res["data"]
                self._log(
                    f"FastBrain ({self.stats['fastModel']}, {res.get('latencyMs')}ms) -> "
                    f"intent={res['data'].get('intent')} atk={res['data'].get('attackKind')} reason={res['data'].get('reason')}"
                )
            else:
                self._log(f"FastBrain err ({res.get('latencyMs')}ms): {res.get('error')}")
            elapsed = time.monotonic() - t0
            wait_s = max(0.25, self.fast_interval - elapsed)
            self._stop.wait(timeout=wait_s)

    def run(self) -> dict[str, Any]:
        started = time.monotonic()
        if self.enable_voice:
            self.voice_thread = VoiceStreamThread(
                self.bb,
                config=VoiceFilterConfig(threshold_db=-35.0),
                from_wav=self.voice_wav,
            )
            self.voice_thread.start()

        # Seed initial Gemini community persona overhead thought right away so OBS sees it immediately
        init_plan = self.bb.read_plan()
        init_thought = init_plan.get("thought") or format_overhead_thought("星光搭档上线！准备好一起无作弊打穿这间房啦~", "balanced")
        self.client.set_thought(init_thought, stance="balanced", ttl=20.0)
        self.stats["thoughtsShown"].append({
            "ts": round(time.time(), 2),
            "trigger": "startup",
            "stance": "balanced",
            "combatStance": "balanced",
            "text": init_thought,
        })

        slow_t = threading.Thread(target=self._slow_worker, name="h2t-slow-brain", daemon=True)
        fast_t = threading.Thread(target=self._fast_llm_worker, name="h2t-fast-brain", daemon=True)
        slow_t.start()
        fast_t.start()

        triggered_combat_start = False
        combat_room_name: str | None = None
        last_hp_pct: float | None = None
        cleared_at: float | None = None
        boon_granted_at: float | None = None

        try:
            while time.monotonic() - started < self.max_seconds:
                loop_t0 = time.monotonic()
                try:
                    view = self.client.observe(capture=False)
                except FileNotFoundError:
                    time.sleep(0.2)
                    continue

                with self._view_lock:
                    self._latest_view = view
                    fast_intent = dict(self._fast_intent)

                # Record live native overhead CreateTextBox obstacle IDs confirmed by guest-probe.lua
                th_info = view.get("thought")
                if isinstance(th_info, dict) and th_info.get("active") and isinstance(th_info.get("obstacleId"), int):
                    oid = int(th_info["obstacleId"])
                    if oid > 0 and oid not in self.stats["overheadObstacleIds"]:
                        self.stats["overheadObstacleIds"].append(oid)

                modals = view.get("modals") or {}
                last_grant = modals.get("lastGrant")
                if self._initial_grant_seq is None:
                    self._initial_grant_seq = int(last_grant["seq"]) if isinstance(last_grant, dict) and last_grant.get("seq") is not None else 0

                # Track combat start, HP drops, room clear, and boon modal triggers
                enemy_cnt = int(view.get("enemyCount") or 0)
                hero = view.get("hero") or {}
                room_info = view.get("room") or {}
                room_name = room_info.get("name")
                hp_pct = hero.get("hpPct")
                if enemy_cnt > 0 and hero.get("alive") is not False:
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

                # Abort cleanly if hero died (never mistake wipe->Hub_Main for a room clear!)
                if self.stats["sawCombat"] and hero.get("alive") is False:
                    self._log("Hero died during no-cheat combat; stopping run cleanly.")
                    self.stats["stopReason"] = "hero_died"
                    break

                same_combat_room = (combat_room_name is None) or (room_name == combat_room_name)
                encounter_truly_done = bool(room_info.get("encounterDone")) or bool(view.get("rewards")) or bool(room_info.get("exitsUnlocked"))
                if self.stats["sawCombat"] and same_combat_room and hero.get("alive") is not False and enemy_cnt == 0 and encounter_truly_done and not self.stats["roomCleared"]:
                    self.stats["roomCleared"] = True
                    cleared_at = time.monotonic()
                    self._log("Combat room cleared (0 enemies remaining, zero cheats)!")
                    self.bb.push_event("room_clear", "战斗房已清空！准备领取掉落物", priority="high")
                    clear_thought = format_overhead_thought("漂亮!怪物全清掉啦，快去拿闪亮的祝福~", "decision")
                    self.client.set_thought(clear_thought, stance="decision", ttl=16.0)
                    self.stats["thoughtsShown"].append({
                        "ts": round(time.time(), 2),
                        "trigger": "room_clear",
                        "stance": "decision",
                        "combatStance": (self.bb.read_plan().get("combatTactic") or {}).get("stance", "balanced"),
                        "text": clear_thought,
                    })

                boon_modal = modals.get("boon")
                if isinstance(boon_modal, dict) and boon_modal.get("options"):
                    self.stats["boonModalSeen"] = True
                    op_key = str(boon_modal.get("opportunity") or "boon")
                    if op_key not in self._requested_boon_ops:
                        self._requested_boon_ops.add(op_key)
                        shot = self.client.capture_screenshot(
                            out_path=self.screenshot_dir / f"boon_{int(time.time() * 1000)}.png"
                        )
                        shot_path = shot["path"] if shot.get("ok") else None
                        if shot.get("ok"):
                            self.stats["screenshotsCaptured"] += 1
                        self.bb.push_event(
                            "boon_modal",
                            f"打开祝福三选一({boon_modal.get('loot')})，共{len(boon_modal['options'])}项",
                            data=boon_modal,
                            screenshot=shot_path,
                            priority="critical",
                        )
                        self._trigger_slow("boon_modal", screenshot_path=shot_path)

                # Check if a new boon grant arrived
                if isinstance(last_grant, dict) and last_grant.get("seq") is not None:
                    if int(last_grant["seq"]) > (self._initial_grant_seq or 0) and self.stats["boonGranted"] is None:
                        self.stats["boonGranted"] = last_grant
                        boon_granted_at = time.monotonic()
                        self._log(f"Boon granted! {last_grant}")
                        win_thought = format_overhead_thought(f"耶！{last_grant.get('name', '祝福')}到手，下一间继续冲~", "decision")
                        self.client.set_thought(win_thought, stance="decision", ttl=15.0)
                        self.stats["thoughtsShown"].append({
                            "ts": round(time.time(), 2),
                            "trigger": "boon_granted",
                            "stance": "decision",
                            "combatStance": (self.bb.read_plan().get("combatTactic") or {}).get("stance", "balanced"),
                            "text": win_thought,
                        })

                # Execute 10 Hz pure-player motor step
                plan = self.bb.read_plan()
                step = compute_motor_step(
                    view, plan, fast_intent, self.motor_state, now=time.monotonic(),
                    boon_display_pause=self.boon_display_pause,
                )
                stype = step.get("type")
                if stype == "pad":
                    self.client.send_pad(
                        step["moveX"], step["moveY"],
                        buttons=step.get("buttons", 0),
                        seconds=step.get("seconds", 0.25),
                        aim_deg=step.get("aimDeg"),
                    )
                    self.stats["padCommandsSent"] += 1
                    if step.get("reason") == "use_reward":
                        self.stats["rewardInteracted"] = True
                        self._log("Pressed pure-player Use on dropped reward!")
                elif stype == "stop":
                    self.client.stop()
                elif stype == "boon_choose":
                    res_b = self.client.boon_choose(step["index"])
                    self._log(f"FastBrain executed boon choose #{step['index']} ({step.get('name')}): {res_b}")
                    if res_b.get("ok"):
                        self.stats["boonChosen"] = True
                elif stype == "door_vote":
                    res_d = self.client.door_vote(step["op"], door_id=step.get("doorId"))
                    self._log(f"FastBrain executed door vote: {res_d}")
                elif stype == "talk":
                    self.client.talk(step.get("op", "advance"))
                elif stype == "cutscene_skip":
                    self.client.cutscene_skip()

                # Optional pure-player co-op ally seat (reads ONLY its own view & writes own-input.txt)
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
                            )
                            if ally_step.get("type") == "pad":
                                self.ally_client.send_pad(
                                    ally_step["moveX"], ally_step["moveY"],
                                    buttons=ally_step.get("buttons", 0),
                                    seconds=ally_step.get("seconds", 0.22),
                                    aim_deg=ally_step.get("aimDeg"),
                                )
                                self.stats["allyPadCommandsSent"] += 1
                        else:
                            self.ally_client.stop()
                    except Exception:
                        pass

                # Check completion criteria
                if self.goal == "combat_only" and self.stats["roomCleared"]:
                    if cleared_at and time.monotonic() - cleared_at >= 2.0:
                        self.stats["goalAchieved"] = True
                        self.stats["stopReason"] = "combat_cleared"
                        break
                elif self.goal == "clear_and_boon":
                    if self.stats["roomCleared"] and self.stats["boonChosen"] and (
                        (boon_granted_at and time.monotonic() - boon_granted_at >= 2.5)
                        or (not modals.get("boon") and cleared_at and time.monotonic() - cleared_at >= 6.0)
                    ):
                        self.stats["goalAchieved"] = True
                        self.stats["stopReason"] = "clear_and_boon_complete"
                        break
                    # If room cleared with only non-modal pickup (e.g. MaxHealthDrop/MetaCurrency) collected
                    rewards_left = [r for r in (view.get("rewards") or []) if r.get("interactable", True)]
                    if self.stats["roomCleared"] and self.stats["rewardInteracted"] and not rewards_left and not modals.get("boon"):
                        if cleared_at and time.monotonic() - cleared_at >= 6.0:
                            self.stats["goalAchieved"] = True
                            self.stats["stopReason"] = "clear_and_pickup_complete"
                            break

                dt = time.monotonic() - loop_t0
                if dt < 0.1:
                    time.sleep(0.1 - dt)
            else:
                self.stats["stopReason"] = "timeout"
        finally:
            self._stop.set()
            self._slow_wake.set()
            try:
                self.client.stop()
            except Exception:
                pass
            if self.ally_client is not None:
                try:
                    self.ally_client.stop()
                except Exception:
                    pass
            if self.voice_thread:
                self.voice_thread.stop()
            slow_t.join(timeout=3.0)
            fast_t.join(timeout=3.0)
            self.fast_brain.close()
            self.slow_brain.close()

        self.stats["durationSec"] = round(time.monotonic() - started, 2)
        if self.stats["fastLatenciesMs"]:
            self.stats["fastAvgLatencyMs"] = round(sum(self.stats["fastLatenciesMs"]) / len(self.stats["fastLatenciesMs"]), 1)
        if self.stats["slowLatenciesMs"]:
            self.stats["slowAvgLatencyMs"] = round(sum(self.stats["slowLatenciesMs"]) / len(self.stats["slowLatenciesMs"]), 1)
        return self.stats


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="H2T D094 Real Antigravity Fast-Slow Dual-Brain Player Runner.")
    parser.add_argument("--seat", type=int, default=1, choices=(1, 2))
    parser.add_argument("--trio-root", default=None)
    parser.add_argument("--profile-dir", default=None)
    parser.add_argument("--state-dir", default=None)
    parser.add_argument("--fast-model", default=FAST_MODEL_DEFAULT)
    parser.add_argument("--slow-model", default=SLOW_MODEL_DEFAULT)
    parser.add_argument("--goal", choices=("clear_and_boon", "combat_only", "duration"), default="clear_and_boon")
    parser.add_argument("--max-seconds", type=float, default=120.0)
    parser.add_argument("--slow-interval", type=float, default=7.5)
    parser.add_argument("--fast-interval", type=float, default=1.6)
    parser.add_argument("--boon-pause", type=float, default=1.4)
    parser.add_argument("--no-voice", action="store_true")
    parser.add_argument("--voice-wav", default=None)
    parser.add_argument("--ally-seat", type=int, default=None, choices=(1, 2), help="Optional second pure-player co-op seat")
    parser.add_argument("--summary-out", default=None)
    args = parser.parse_args(argv)

    state_dir = Path(args.state_dir) if args.state_dir else default_state_dir()
    client = PlayerSeatClient(
        seat=args.seat,
        trio_root=args.trio_root,
        profile_dir=args.profile_dir,
        state_dir=state_dir,
    )
    ally_client = None
    if args.ally_seat is not None and args.ally_seat != args.seat:
        ally_client = PlayerSeatClient(
            seat=args.ally_seat,
            trio_root=args.trio_root,
            state_dir=state_dir,
        )
    brain_cwd = state_dir / "brain_cwd"
    fast_brain = AgyBrainSession(model_id=args.fast_model, name="fast-brain", cwd=brain_cwd, timeout_sec=25.0)
    slow_brain = AgyBrainSession(model_id=args.slow_model, name="slow-brain", cwd=brain_cwd, timeout_sec=45.0)

    runner = DualBrainRunner(
        client=client,
        fast_brain=fast_brain,
        slow_brain=slow_brain,
        goal=args.goal,
        max_seconds=args.max_seconds,
        slow_interval=args.slow_interval,
        fast_interval=args.fast_interval,
        boon_display_pause=args.boon_pause,
        enable_voice=not args.no_voice,
        voice_wav=Path(args.voice_wav) if args.voice_wav else None,
        screenshot_dir=state_dir / "screenshots",
        ally_client=ally_client,
    )
    summary = runner.run()
    if args.summary_out:
        out_p = Path(args.summary_out)
        out_p.parent.mkdir(parents=True, exist_ok=True)
        out_p.write_text(json.dumps(summary, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    print(json.dumps(summary, ensure_ascii=False, indent=2))
    return 0 if (summary.get("goalAchieved") or args.goal == "duration") else 1


if __name__ == "__main__":
    raise SystemExit(main())
