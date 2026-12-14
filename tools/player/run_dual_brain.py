"""Real Antigravity Fast-Slow Dual-Brain Player Agent Orchestrator (D094).

Upgraded V1.1 Architecture:
  1. Injected Skills (`tools/player/skills/*/SKILL.md` via `tools/player/skills.py`):
     Behavior specs (combat-tempo, boon-economy, coop-briefing, player-cli-contract)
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


from brain_prompts import (  # noqa: E402
    BUILTIN_LAUNCHER_PRESETS,
    COMBAT_TRIGGERS,
    CRITICAL_GAME_EVENTS,
    DECISION_TRIGGERS,
    EVENT_COALESCE_SEC,
    FAST_COMBAT_MOVE_TOOLS,
    FAST_JSON_SCHEMA_FOOTER,
    LOW_TIER_SLOW_TRIGGERS,
    MAX_PROMPT_FILE_BYTES,
    SLOW_JSON_SCHEMA_FOOTER,
    TRIGGER_PRIORITY,
    BrainBackend,
    StreamingThoughtExtractor,
    _LEGACY_ROLE_TITLE_MAP,
    _VISUAL_VOICE_QUERY_RE,
    _build_launcher_persona_block,
    _decode_json_string_content,
    _extract_nav_intent,
    _format_duration_compact,
    _is_visual_voice_query,
    _read_prompt_file_safe,
    apply_slow_decision,
    build_fast_prompt,
    build_role_preamble,
    build_slow_prompt,
    ensure_not_saved_games_path,
    needs_boon_screenshot,
    resolve_slow_model_for_trigger,
)
from motor_control import (  # noqa: E402
    MotorState,
    _collect_forbidden_doors,
    _compute_hub_intent_step,
    _extract_hub_ally_state,
    _fast_intent_to_nav_override,
    _find_door_to_map,
    _is_control_locked,
    _is_target_in_reach,
    _latest_unlock_event_seq,
    _resolve_hub_explore_vec,
    _resolve_hub_intent_target,
    _slow_interact_authorized,
    compute_motor_step,
    select_hub_target_door,
    stance_parameters,
)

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
            "navCommandsSent": 0,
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
        cfg = voice_io.VoiceInputConfig(
            ptt_keys=("V",),
            ptt_gamepad_buttons=("DPAD_DOWN",),
        )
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
                            ptt_keys=("V",),
                            ptt_gamepad_buttons=("DPAD_DOWN",),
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
                f"ptt=V/DPAD_DOWN reason={unavail_reason}"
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
        engine_nav_supported = hasattr(self.client, "nav_point") and hasattr(self.client, "nav_stop")
        active_nav_goal: tuple[float, float, float, bool] | None = None
        last_nav_at = 0.0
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
                    active_nav_goal = None
                    last_nav_at = 0.0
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
                    allow_engine_nav=engine_nav_supported,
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
                    and (stype in ("wait", "stop", "nav_point") or str(step.get("reason", "")).startswith(("hub_", "approach_reward", "approach_shop")))
                ):
                    last_motor_reason = m_reason
                    self._log(f"Motor -> {m_reason} (room={room_name}, blocked={hero.get('blocked')}, doors={len(view.get('doors') or [])})")
                if stype == "nav_point" and engine_nav_supported:
                    if pad_active:
                        self.client.stop()
                        pad_active = False
                    gx = float(step["x"])
                    gy = float(step["y"])
                    greach = float(step.get("reach", 115.0))
                    cont_goal = bool(step.get("continueToGoal"))
                    nav_cell_sz = max(16.0, float(self.motor_state.avoider.CELL_SIZE))
                    hx_n, hy_n = hero.get("x"), hero.get("y")
                    settled_at_goal = (
                        (not cont_goal)
                        and active_nav_goal is not None
                        and math.hypot(gx - active_nav_goal[0], gy - active_nav_goal[1]) < nav_cell_sz * 0.9
                        and isinstance(hx_n, (int, float))
                        and isinstance(hy_n, (int, float))
                        and math.hypot(gx - float(hx_n), gy - float(hy_n)) <= greach + nav_cell_sz * 0.6
                    )
                    need_issue = (
                        active_nav_goal is None
                        or bool(active_nav_goal[3]) != cont_goal
                        or ((hero.get("navMoving") is False and (now_step - last_nav_at) >= 0.20) and not settled_at_goal)
                        or math.hypot(gx - active_nav_goal[0], gy - active_nav_goal[1]) >= nav_cell_sz * 0.9
                        or ((now_step - last_nav_at) >= 0.90 and hero.get("navMoving") is not True and not settled_at_goal)
                    )
                    if need_issue:
                        try:
                            if cont_goal:
                                try:
                                    rpc_nav = self.client.nav_point(gx, gy, greach, timeout=0.65, continue_to_goal=True)
                                except TypeError:
                                    rpc_nav = self.client.nav_point(gx, gy, greach, timeout=0.65)
                            else:
                                rpc_nav = self.client.nav_point(gx, gy, greach, timeout=0.65)
                            if isinstance(rpc_nav, dict) and rpc_nav.get("ok"):
                                active_nav_goal = (gx, gy, greach, cont_goal)
                                last_nav_at = now_step
                                self.stats["navCommandsSent"] += 1
                            else:
                                rep_txt = str((rpc_nav or {}).get("reply") or "")
                                if "unknown_guestui_verb" in rep_txt or "unknown_nav_action" in rep_txt:
                                    engine_nav_supported = False
                                active_nav_goal = None
                        except AttributeError:
                            engine_nav_supported = False
                            active_nav_goal = None
                        except Exception:
                            active_nav_goal = None
                    if not engine_nav_supported:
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
                            allow_engine_nav=False,
                        )
                        stype = step.get("type")

                if stype == "pad":
                    toks = normalize_intent_tokens(step.get("tokens"))
                    if active_nav_goal is not None:
                        mx_cmd = float(step["moveX"])
                        my_cmd = float(step["moveY"])
                        if abs(mx_cmd) <= 0.05 and abs(my_cmd) <= 0.05 and ((not toks) or ("interact" in toks)):
                            try:
                                self.client.nav_stop(timeout=0.5)
                            except Exception:
                                pass
                        active_nav_goal = None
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
                    if active_nav_goal is not None:
                        try:
                            self.client.nav_stop(timeout=0.5)
                        except Exception:
                            pass
                        active_nav_goal = None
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
                elif stype != "nav_point":
                    if active_nav_goal is not None:
                        try:
                            self.client.nav_stop(timeout=0.5)
                        except Exception:
                            pass
                        active_nav_goal = None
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
            if active_nav_goal is not None:
                try:
                    self.client.nav_stop(timeout=0.5)
                except Exception:
                    pass
                active_nav_goal = None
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
            if callable(getattr(self.fast_brain, "close", None)):
                self.fast_brain.close()
            if callable(getattr(self.slow_brain, "close", None)):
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
