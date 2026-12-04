"""Dual-Seat Parallel AgentPlayer Showcase Orchestrator (D094 + D095-D100).

Runs TWO independent real Antigravity Fast-Slow Dual-Brain AgentPlayers in parallel:
  - Seat 1 (星光 / Xingguang, vanguard): own `gemini-4-hydrogen-low` + `gemini-4-neon-high`
  - Seat 2 (墨渊 / Moyuan, wingman):   own `gemini-4-hydrogen-low` + `gemini-4-neon-high`

Zero cheats, zero hardcoded model downgrades, Steer preemption enabled on both seats,
shared duo banter log (`duo_chat.jsonl`) so both seats naturally react to each other
overhead from Crossroads (Hub_Main -> Hub_PreRun -> Underworld Escape Door) into Erebus
(F_Opening01), independent Boon 3-choose-1 decisions, and first combat room clear.
"""

from __future__ import annotations

import argparse
import json
import sys
import threading
import time
from pathlib import Path
from typing import Any

HERE = Path(__file__).resolve().parent
if str(HERE) not in sys.path:
    sys.path.insert(0, str(HERE))

from agy_client import (  # noqa: E402
    FAST_MODEL_DEFAULT,
    SLOW_MODEL_DEFAULT,
    AgyBrainSession,
)
from blackboard import default_state_dir  # noqa: E402
from cli import PlayerSeatClient  # noqa: E402
from run_dual_brain import (  # noqa: E402
    DualBrainRunner,
    build_role_preamble,
)
from skills import DEFAULT_SKILLS_DIR  # noqa: E402

DUO_PROFILES: dict[int, dict[str, Any]] = {
    1: {
        "persona_name": "星光",
        "persona_tag": "星光",
        "persona_role": (
            "第一次来到冥界的元气萌新小白猫娘（近战平A莽撞前锋），对《Hades II》世界观、大釜、赫卡忒、众神与厄瑞玻斯一无所知；"
            "见到陌生区域横幅、过门提示、发光祝福球或NPC都充满真实好奇心与探索欲，爱惊叹并向身边的资深向导墨渊发问；"
            "战斗风格是只会贴脸近战猛按普攻的可爱萌新：combatTactic 保持 keepDistance=165、useCast=false、useSpecial=false，"
            "combatPlan 保持 preferredRangePx=165、primarySkill=attack（几乎不放法阵和远程特技，就爱冲上去平A！）"
        ),
        "initial_thought": "哇墨渊喵，这冒绿光的池子是哪儿呀，前面有什么好玩哒?",
        "exclude_slow_skills": ("hades2-world-lore",),
        "initial_combat_tactic": {
            "stance": "high_dps",
            "mode": "rush_burst",
            "keepDistance": 165,
            "retreatHpPct": 0.22,
            "useCast": False,
            "useSpecial": False,
            "useDash": True,
            "advice": "萌新星光贴脸冲上去狂按普攻平A",
        },
        "initial_combat_plan": {
            "stance": "high_dps",
            "preferredRangePx": 165,
            "primarySkill": "attack",
            "targetPriority": "离得最近的怪",
            "tacticalNote": "贴脸近战猛按普攻平A",
        },
        "default_strafe_sign": 1,
        "hub_greet_offset_sec": -0.6,
        "hub_prerun_delay_sec": 0.0,
        "hub_lane_bias": 0.0,
    },
    2: {
        "persona_name": "墨渊",
        "persona_tag": "墨渊",
        "persona_role": (
            "熟知《Hades II》全部世界观、区域背景与神明典故的资深向导猫娘（中远程风筝控场策应，略带傲娇但很靠谱），专门带萌新星光逛冥界；"
            "收到区域横幅、过门提示或看到星光的萌新提问时，自然科普三岔路口、炼金大釜、赫卡忒、厄瑞玻斯与众神典故；"
            "战斗风格是老练的中远距离风筝控场大师：combatTactic 保持 keepDistance=325、useCast=true、useSpecial=true，"
            "combatPlan 保持 preferredRangePx=330、primarySkill=special，频繁铺法阵控场并丢远程特技掩护贴脸冲锋的萌新星光！"
        ),
        "initial_thought": "哼，这里是三岔路口喵，萌新星光跟紧我带你闯冥界~",
        "exclude_slow_skills": (),
        "initial_combat_tactic": {
            "stance": "dodge_first",
            "mode": "dodge_and_poke",
            "keepDistance": 325,
            "retreatHpPct": 0.45,
            "useCast": True,
            "useSpecial": True,
            "useDash": True,
            "advice": "中远距离风筝，频繁铺法阵与丢远程特技掩护星光",
        },
        "initial_combat_plan": {
            "stance": "dodge_first",
            "preferredRangePx": 330,
            "primarySkill": "special",
            "targetPriority": "围攻星光的怪与远程怪",
            "tacticalNote": "中远距离风筝+频繁铺法阵与远程特技掩护",
        },
        "default_strafe_sign": -1,
        "hub_greet_offset_sec": 0.4,
        "hub_prerun_delay_sec": 0.65,
        "hub_lane_bias": 0.0,
    },
}


def run_dual_showcase(
    trio_root: str | Path | None = None,
    state_dir: str | Path | None = None,
    skills_dir: str | Path | None = None,
    fast_model: str = FAST_MODEL_DEFAULT,
    slow_model: str = SLOW_MODEL_DEFAULT,
    max_seconds: float = 210.0,
    slow_interval: float = 7.5,
    fast_interval: float = 1.8,
    boon_preview_sec: float = 0.6,
    hub_greet_sec: float = 2.4,
    victory_hold_sec: float = 4.0,
    attach_boon_image: bool = False,
    enable_voice: bool = False,
    seat1_profile_dir: str | Path | None = None,
    seat2_profile_dir: str | Path | None = None,
    brain_factory: Any = None,
) -> dict[str, Any]:
    """Run Seat 1 and Seat 2 DualBrainRunners in parallel until both finish or timeout."""
    root = Path(state_dir) if state_dir is not None else (default_state_dir() / "dual_showcase")
    root.mkdir(parents=True, exist_ok=True)
    duo_chat_path = root / "duo_chat.jsonl"
    if duo_chat_path.exists():
        duo_chat_path.unlink()

    sk_dir = Path(skills_dir) if skills_dir is not None else DEFAULT_SKILLS_DIR
    fast_preamble, fast_skill_names = build_role_preamble("fast", skills_dir=sk_dir)

    external_stop = threading.Event()
    done_lock = threading.Lock()
    done_seats: set[int] = set()
    both_done_at: list[float] = []

    def _on_goal(seat_num: int) -> None:
        with done_lock:
            done_seats.add(int(seat_num))
            if len(done_seats) >= 2 and not both_done_at:
                both_done_at.append(time.monotonic())

    def _default_factory(seat_num: int, role: str, model_id: str, preamble: str, cwd: Path) -> Any:
        return AgyBrainSession(
            model_id=model_id,
            name=f"seat{seat_num}-{role}-brain",
            cwd=cwd,
            timeout_sec=20.0 if role == "fast" else 35.0,
            system_preamble=preamble,
        )

    mk_brain = brain_factory or _default_factory

    runners: dict[int, DualBrainRunner] = {}
    results: dict[int, dict[str, Any]] = {}
    errors: dict[int, str] = {}

    profile_overrides = {1: seat1_profile_dir, 2: seat2_profile_dir}
    for seat_num in (1, 2):
        prof = DUO_PROFILES[seat_num]
        slow_preamble, slow_skill_names = build_role_preamble(
            "slow",
            skills_dir=sk_dir,
            exclude_skills=prof.get("exclude_slow_skills"),
        )
        seat_state = root / f"seat{seat_num}"
        seat_cwd = seat_state / "brain_cwd"
        seat_cwd.mkdir(parents=True, exist_ok=True)
        client = PlayerSeatClient(
            seat=seat_num,
            trio_root=trio_root,
            profile_dir=profile_overrides[seat_num],
            state_dir=seat_state,
            duo_chat_path=duo_chat_path,
        )
        fast_brain = mk_brain(seat_num, "fast", fast_model, fast_preamble, seat_cwd)
        slow_brain = mk_brain(seat_num, "slow", slow_model, slow_preamble, seat_cwd)
        seat_greet_sec = (
            max(0.0, float(hub_greet_sec) + float(prof.get("hub_greet_offset_sec", 0.0)))
            if float(hub_greet_sec) > 0.0
            else 0.0
        )
        seat_prerun_delay = float(prof.get("hub_prerun_delay_sec", 0.0)) if float(hub_greet_sec) > 0.0 else 0.0
        runners[seat_num] = DualBrainRunner(
            client=client,
            fast_brain=fast_brain,
            slow_brain=slow_brain,
            goal="hub_to_first_combat_and_boon",
            max_seconds=max_seconds,
            slow_interval=slow_interval,
            fast_interval=fast_interval,
            boon_preview_sec=boon_preview_sec,
            attach_boon_image=attach_boon_image,
            injected_skills={"fast": fast_skill_names, "slow": slow_skill_names},
            enable_voice=enable_voice,
            screenshot_dir=seat_state / "screenshots",
            persona_name=prof["persona_name"],
            persona_tag=prof["persona_tag"],
            persona_role=prof["persona_role"],
            initial_thought=prof["initial_thought"],
            initial_combat_tactic=prof.get("initial_combat_tactic"),
            initial_combat_plan=prof.get("initial_combat_plan"),
            default_strafe_sign=prof["default_strafe_sign"],
            hub_greet_sec=seat_greet_sec,
            hub_prerun_delay_sec=seat_prerun_delay,
            hub_lane_bias=float(prof.get("hub_lane_bias", 0.0)),
            victory_hold_sec=victory_hold_sec,
            external_stop=external_stop,
            on_goal_achieved=_on_goal,
        )

    started = time.monotonic()

    def _run_seat(seat_num: int) -> None:
        try:
            results[seat_num] = runners[seat_num].run()
        except Exception as exc:
            errors[seat_num] = f"{type(exc).__name__}: {exc}"

    threads = [
        threading.Thread(target=_run_seat, args=(1,), name="showcase-seat1", daemon=True),
        threading.Thread(target=_run_seat, args=(2,), name="showcase-seat2", daemon=True),
    ]
    for t in threads:
        t.start()

    try:
        while any(t.is_alive() for t in threads):
            if both_done_at and (time.monotonic() - both_done_at[0]) >= victory_hold_sec:
                external_stop.set()
                break
            if (time.monotonic() - started) >= max_seconds + 5.0:
                external_stop.set()
                break
            time.sleep(0.15)
    finally:
        external_stop.set()
        for t in threads:
            t.join(timeout=10.0)

    s1 = results.get(1, {})
    s2 = results.get(2, {})
    both_ok = bool(s1.get("goalAchieved")) and bool(s2.get("goalAchieved")) and not errors
    fast_tok = int(s1.get("fastOutputTokens") or 0) + int(s2.get("fastOutputTokens") or 0)
    slow_tok = int(s1.get("slowOutputTokens") or 0) + int(s2.get("slowOutputTokens") or 0)
    fast_ms = sum(s1.get("fastLatenciesMs") or []) + sum(s2.get("fastLatenciesMs") or [])
    slow_ms = sum(s1.get("slowLatenciesMs") or []) + sum(s2.get("slowLatenciesMs") or [])
    return {
        "schema": 1,
        "durationSec": round(time.monotonic() - started, 2),
        "fastModel": fast_model,
        "slowModel": slow_model,
        "injectedSkills": {"fast": fast_skill_names, "slow": slow_skill_names},
        "tpsSummary": {
            "fastOutputTokens": fast_tok,
            "fastTps": round(fast_tok / max(0.001, fast_ms / 1000.0), 2) if fast_tok > 0 else 0.0,
            "slowOutputTokens": slow_tok,
            "slowTps": round(slow_tok / max(0.001, slow_ms / 1000.0), 2) if slow_tok > 0 else 0.0,
            "totalOutputTokens": fast_tok + slow_tok,
        },
        "bothGoalsAchieved": both_ok,
        "errors": errors,
        "seat1": s1,
        "seat2": s2,
        "duoChatPath": str(duo_chat_path),
    }


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="H2T Dual AgentPlayer One-Take Showcase Orchestrator.")
    parser.add_argument("--trio-root", default=None)
    parser.add_argument("--state-dir", default=None)
    parser.add_argument("--skills-dir", default=None)
    parser.add_argument("--fast-model", default=FAST_MODEL_DEFAULT)
    parser.add_argument("--slow-model", default=SLOW_MODEL_DEFAULT)
    parser.add_argument("--max-seconds", type=float, default=210.0)
    parser.add_argument("--slow-interval", type=float, default=7.5)
    parser.add_argument("--fast-interval", type=float, default=1.8)
    parser.add_argument("--boon-preview-sec", type=float, default=0.6)
    parser.add_argument("--hub-greet-sec", type=float, default=2.4)
    parser.add_argument("--victory-hold-sec", type=float, default=4.0)
    parser.add_argument("--attach-boon-image", action="store_true")
    parser.add_argument("--summary-out", default=None)
    args = parser.parse_args(argv)

    summary = run_dual_showcase(
        trio_root=args.trio_root,
        state_dir=args.state_dir,
        skills_dir=args.skills_dir,
        fast_model=args.fast_model,
        slow_model=args.slow_model,
        max_seconds=args.max_seconds,
        slow_interval=args.slow_interval,
        fast_interval=args.fast_interval,
        boon_preview_sec=args.boon_preview_sec,
        hub_greet_sec=args.hub_greet_sec,
        victory_hold_sec=args.victory_hold_sec,
        attach_boon_image=args.attach_boon_image,
    )
    if args.summary_out:
        out_p = Path(args.summary_out)
        out_p.parent.mkdir(parents=True, exist_ok=True)
        out_p.write_text(json.dumps(summary, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    print(json.dumps(summary, ensure_ascii=False, indent=2))
    return 0 if summary.get("bothGoalsAchieved") else 1


if __name__ == "__main__":
    raise SystemExit(main())
