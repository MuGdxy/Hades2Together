"""Strongly-typed runtime configuration for H2T AgentPlayer perception, hub autonomy & vision.

Eliminates hardcoded magic numbers across vision capture/push cadences, Crossroads
autonomous navigation thresholds, and ally/interactable perception formatting.
Supports layered overrides: dataclass defaults < JSON config file < env vars < CLI.
"""

from __future__ import annotations

import json
import os
from dataclasses import asdict, dataclass, field, is_dataclass
from pathlib import Path
from typing import Any, Literal, Mapping

VoiceVisionMode = Literal["auto", "always", "off"]
VALID_VOICE_VISION_MODES: tuple[str, ...] = ("auto", "always", "off")


def _clamp_float(val: float, lo: float, hi: float) -> float:
    return max(lo, min(hi, float(val)))


def _clamp_int(val: int, lo: int, hi: int) -> int:
    return max(lo, min(hi, int(val)))


def _parse_bool(raw: Any, default: bool) -> bool:
    if isinstance(raw, bool):
        return raw
    if isinstance(raw, (int, float)):
        return bool(raw)
    if isinstance(raw, str):
        low = raw.strip().lower()
        if low in ("1", "true", "yes", "on", "y"):
            return True
        if low in ("0", "false", "no", "off", "n"):
            return False
    return default


def _parse_float(raw: Any, default: float) -> float:
    if raw is None or isinstance(raw, bool):
        return default
    try:
        val = float(raw)
        if val != val:  # NaN
            return default
        return val
    except (TypeError, ValueError):
        return default


def _parse_int(raw: Any, default: int) -> int:
    if raw is None or isinstance(raw, bool):
        return default
    try:
        return int(float(raw))
    except (TypeError, ValueError):
        return default


def _normalize_voice_vision_mode(raw: Any, default: VoiceVisionMode = "auto") -> VoiceVisionMode:
    s = str(raw or "").strip().lower()
    if s in VALID_VOICE_VISION_MODES:
        return s  # type: ignore[return-value]
    return default


@dataclass
class VisionConfig:
    enabled: bool = True
    capture_interval_sec: float = 2.0
    min_capture_interval_sec: float = 0.05
    max_capture_interval_sec: float = 10.0
    push_interval_sec: float = 8.0
    min_push_interval_sec: float = 1.0
    max_push_interval_sec: float = 10.0
    fresh_frame_max_age_sec: float = 1.5
    screenshot_max_width: int = 640
    voice_vision_mode: VoiceVisionMode = "auto"
    max_cached_frames: int = 3
    comparison_max_width: int = 400
    comparison_interval_sec: float = 1.4

    def clamp(self) -> "VisionConfig":
        self.min_capture_interval_sec = round(max(0.01, float(self.min_capture_interval_sec)), 4)
        self.max_capture_interval_sec = round(
            max(self.min_capture_interval_sec, float(self.max_capture_interval_sec)), 4
        )
        self.capture_interval_sec = round(
            _clamp_float(
                self.capture_interval_sec,
                self.min_capture_interval_sec,
                self.max_capture_interval_sec,
            ),
            4,
        )
        self.min_push_interval_sec = round(max(0.05, float(self.min_push_interval_sec)), 4)
        self.max_push_interval_sec = round(
            max(self.min_push_interval_sec, float(self.max_push_interval_sec)), 4
        )
        self.push_interval_sec = round(
            _clamp_float(
                self.push_interval_sec,
                self.min_push_interval_sec,
                self.max_push_interval_sec,
            ),
            4,
        )
        self.fresh_frame_max_age_sec = round(max(0.05, float(self.fresh_frame_max_age_sec)), 4)
        self.screenshot_max_width = _clamp_int(self.screenshot_max_width, 160, 1920)
        self.voice_vision_mode = _normalize_voice_vision_mode(self.voice_vision_mode)
        self.max_cached_frames = _clamp_int(self.max_cached_frames, 1, 16)
        self.comparison_max_width = _clamp_int(self.comparison_max_width, 160, 1280)
        self.comparison_interval_sec = round(max(0.1, float(self.comparison_interval_sec)), 4)
        return self


@dataclass
class HubAutonomyConfig:
    follow_resume_dist_px: float = 260.0
    follow_stop_dist_px: float = 165.0
    follow_slow_dist_px: float = 320.0
    follow_slow_mag: float = 0.52
    follow_fast_mag: float = 0.78
    goto_arrive_dist_px: float = 140.0
    goto_hold_dist_px: float = 100.0
    goto_slow_dist_px: float = 220.0
    goto_slow_mag: float = 0.50
    goto_fast_mag: float = 0.80
    interact_reach_margin_px: float = 25.0
    explore_step_mag: float = 0.65

    def clamp(self) -> "HubAutonomyConfig":
        self.follow_stop_dist_px = max(20.0, float(self.follow_stop_dist_px))
        self.follow_resume_dist_px = max(self.follow_stop_dist_px, float(self.follow_resume_dist_px))
        self.follow_slow_dist_px = max(self.follow_stop_dist_px, float(self.follow_slow_dist_px))
        self.follow_slow_mag = round(_clamp_float(self.follow_slow_mag, 0.1, 1.0), 3)
        self.follow_fast_mag = round(_clamp_float(self.follow_fast_mag, 0.1, 1.0), 3)

        self.goto_hold_dist_px = max(20.0, float(self.goto_hold_dist_px))
        self.goto_arrive_dist_px = max(self.goto_hold_dist_px, float(self.goto_arrive_dist_px))
        self.goto_slow_dist_px = max(self.goto_arrive_dist_px, float(self.goto_slow_dist_px))
        self.goto_slow_mag = round(_clamp_float(self.goto_slow_mag, 0.1, 1.0), 3)
        self.goto_fast_mag = round(_clamp_float(self.goto_fast_mag, 0.1, 1.0), 3)

        self.interact_reach_margin_px = _clamp_float(self.interact_reach_margin_px, 0.0, 120.0)
        self.explore_step_mag = round(_clamp_float(self.explore_step_mag, 0.1, 1.0), 3)
        return self


@dataclass
class PerceptionConfig:
    near_interactable_dist_px: float = 380.0
    ally_move_speed_eps_px: float = 15.0
    max_prompt_interactables: int = 16
    max_prompt_ally_traits: int = 8
    viewport_half_w: float = 1050.0
    viewport_half_h: float = 650.0
    in_reach_dist_px: float = 180.0
    near_dist_px: float = 550.0

    def clamp(self) -> "PerceptionConfig":
        self.near_interactable_dist_px = max(50.0, float(self.near_interactable_dist_px))
        self.ally_move_speed_eps_px = max(0.5, float(self.ally_move_speed_eps_px))
        self.max_prompt_interactables = _clamp_int(self.max_prompt_interactables, 1, 64)
        self.max_prompt_ally_traits = _clamp_int(self.max_prompt_ally_traits, 1, 32)
        self.viewport_half_w = max(200.0, float(self.viewport_half_w))
        self.viewport_half_h = max(150.0, float(self.viewport_half_h))
        self.in_reach_dist_px = max(50.0, float(self.in_reach_dist_px))
        self.near_dist_px = max(self.in_reach_dist_px, float(self.near_dist_px))
        return self


@dataclass
class AgentRuntimeConfig:
    vision: VisionConfig = field(default_factory=VisionConfig)
    hub: HubAutonomyConfig = field(default_factory=HubAutonomyConfig)
    perception: PerceptionConfig = field(default_factory=PerceptionConfig)
    motor_tick_sec: float = 0.05

    def clamp(self) -> "AgentRuntimeConfig":
        self.vision.clamp()
        self.hub.clamp()
        self.perception.clamp()
        self.motor_tick_sec = round(_clamp_float(self.motor_tick_sec, 0.02, 0.5), 4)
        return self

    def to_dict(self) -> dict[str, Any]:
        return asdict(self)


def _camel_to_snake(name: str) -> str:
    out: list[str] = []
    for ch in name:
        if ch.isupper() and out and out[-1] != "_":
            out.append("_")
        out.append(ch.lower())
    return "".join(out)


def _apply_mapping_to_dataclass(target: Any, mapping: Mapping[str, Any]) -> None:
    if not isinstance(mapping, Mapping):
        return
    valid_fields = set(target.__dataclass_fields__.keys())
    for raw_k, raw_v in mapping.items():
        if raw_v is None:
            continue
        k = str(raw_k).strip()
        if k not in valid_fields:
            k = _camel_to_snake(k)
        if k not in valid_fields:
            continue
        cur = getattr(target, k)
        if is_dataclass(cur):
            continue
        if isinstance(cur, bool):
            setattr(target, k, _parse_bool(raw_v, cur))
        elif isinstance(cur, int):
            setattr(target, k, _parse_int(raw_v, cur))
        elif isinstance(cur, float):
            setattr(target, k, _parse_float(raw_v, cur))
        elif k == "voice_vision_mode":
            setattr(target, k, _normalize_voice_vision_mode(raw_v, cur))
        else:
            setattr(target, k, raw_v)


def _apply_json_payload(cfg: AgentRuntimeConfig, payload: Mapping[str, Any]) -> None:
    if not isinstance(payload, Mapping):
        return
    if isinstance(payload.get("vision"), Mapping):
        _apply_mapping_to_dataclass(cfg.vision, payload["vision"])
    for hub_key in ("hub", "hubAutonomy", "hub_autonomy"):
        if isinstance(payload.get(hub_key), Mapping):
            _apply_mapping_to_dataclass(cfg.hub, payload[hub_key])
    if isinstance(payload.get("perception"), Mapping):
        _apply_mapping_to_dataclass(cfg.perception, payload["perception"])
    # Also allow top-level flat keys in overrides
    _apply_mapping_to_dataclass(cfg, payload)
    _apply_mapping_to_dataclass(cfg.vision, payload)
    _apply_mapping_to_dataclass(cfg.hub, payload)
    _apply_mapping_to_dataclass(cfg.perception, payload)


def _apply_env_overrides(cfg: AgentRuntimeConfig, env: Mapping[str, str]) -> None:
    if "H2T_VISION_ENABLED" in env:
        cfg.vision.enabled = _parse_bool(env["H2T_VISION_ENABLED"], cfg.vision.enabled)
    if "H2T_VISION_MIN_CAPTURE_SEC" in env:
        cfg.vision.min_capture_interval_sec = _parse_float(
            env["H2T_VISION_MIN_CAPTURE_SEC"], cfg.vision.min_capture_interval_sec
        )
    if "H2T_VISION_MAX_SEC" in env:
        max_sec = _parse_float(env["H2T_VISION_MAX_SEC"], cfg.vision.max_push_interval_sec)
        cfg.vision.max_capture_interval_sec = max_sec
        cfg.vision.max_push_interval_sec = max_sec
    if "H2T_VISION_MAX_CAPTURE_SEC" in env:
        cfg.vision.max_capture_interval_sec = _parse_float(
            env["H2T_VISION_MAX_CAPTURE_SEC"], cfg.vision.max_capture_interval_sec
        )
    if "H2T_VISION_CAPTURE_SEC" in env:
        cfg.vision.capture_interval_sec = _parse_float(
            env["H2T_VISION_CAPTURE_SEC"], cfg.vision.capture_interval_sec
        )
    if "H2T_VISION_MIN_PUSH_SEC" in env:
        cfg.vision.min_push_interval_sec = _parse_float(
            env["H2T_VISION_MIN_PUSH_SEC"], cfg.vision.min_push_interval_sec
        )
    if "H2T_VISION_MAX_PUSH_SEC" in env:
        cfg.vision.max_push_interval_sec = _parse_float(
            env["H2T_VISION_MAX_PUSH_SEC"], cfg.vision.max_push_interval_sec
        )
    if "H2T_VISION_PUSH_SEC" in env:
        cfg.vision.push_interval_sec = _parse_float(
            env["H2T_VISION_PUSH_SEC"], cfg.vision.push_interval_sec
        )
    if "H2T_VISION_FRESH_SEC" in env:
        cfg.vision.fresh_frame_max_age_sec = _parse_float(
            env["H2T_VISION_FRESH_SEC"], cfg.vision.fresh_frame_max_age_sec
        )
    if "H2T_VISION_WIDTH" in env:
        cfg.vision.screenshot_max_width = _parse_int(
            env["H2T_VISION_WIDTH"], cfg.vision.screenshot_max_width
        )
    if "H2T_VISION_VOICE_MODE" in env:
        cfg.vision.voice_vision_mode = _normalize_voice_vision_mode(
            env["H2T_VISION_VOICE_MODE"], cfg.vision.voice_vision_mode
        )
    if "H2T_VISION_MAX_CACHED_FRAMES" in env:
        cfg.vision.max_cached_frames = _parse_int(
            env["H2T_VISION_MAX_CACHED_FRAMES"], cfg.vision.max_cached_frames
        )

    hub_env_map = {
        "H2T_HUB_FOLLOW_RESUME_PX": "follow_resume_dist_px",
        "H2T_HUB_FOLLOW_STOP_PX": "follow_stop_dist_px",
        "H2T_HUB_FOLLOW_SLOW_PX": "follow_slow_dist_px",
        "H2T_HUB_FOLLOW_SLOW_MAG": "follow_slow_mag",
        "H2T_HUB_FOLLOW_FAST_MAG": "follow_fast_mag",
        "H2T_HUB_GOTO_ARRIVE_PX": "goto_arrive_dist_px",
        "H2T_HUB_GOTO_HOLD_PX": "goto_hold_dist_px",
        "H2T_HUB_GOTO_SLOW_PX": "goto_slow_dist_px",
        "H2T_HUB_GOTO_SLOW_MAG": "goto_slow_mag",
        "H2T_HUB_GOTO_FAST_MAG": "goto_fast_mag",
        "H2T_HUB_INTERACT_MARGIN_PX": "interact_reach_margin_px",
        "H2T_HUB_EXPLORE_MAG": "explore_step_mag",
    }
    for env_k, attr_k in hub_env_map.items():
        if env_k in env:
            setattr(cfg.hub, attr_k, _parse_float(env[env_k], getattr(cfg.hub, attr_k)))

    if "H2T_PERCEPTION_NEAR_INTERACTABLE_PX" in env:
        cfg.perception.near_interactable_dist_px = _parse_float(
            env["H2T_PERCEPTION_NEAR_INTERACTABLE_PX"], cfg.perception.near_interactable_dist_px
        )
    if "H2T_PERCEPTION_ALLY_SPEED_EPS" in env:
        cfg.perception.ally_move_speed_eps_px = _parse_float(
            env["H2T_PERCEPTION_ALLY_SPEED_EPS"], cfg.perception.ally_move_speed_eps_px
        )
    if "H2T_PERCEPTION_MAX_INTERACTABLES" in env:
        cfg.perception.max_prompt_interactables = _parse_int(
            env["H2T_PERCEPTION_MAX_INTERACTABLES"], cfg.perception.max_prompt_interactables
        )
    if "H2T_PERCEPTION_MAX_ALLY_TRAITS" in env:
        cfg.perception.max_prompt_ally_traits = _parse_int(
            env["H2T_PERCEPTION_MAX_ALLY_TRAITS"], cfg.perception.max_prompt_ally_traits
        )
    if "H2T_MOTOR_TICK_SEC" in env:
        cfg.motor_tick_sec = _parse_float(env["H2T_MOTOR_TICK_SEC"], cfg.motor_tick_sec)


def load_agent_runtime_config(
    config_path: str | Path | None = None,
    env: Mapping[str, str] | None = None,
    cli_overrides: Mapping[str, Any] | None = None,
) -> AgentRuntimeConfig:
    """Load AgentRuntimeConfig from defaults -> JSON file -> env vars -> CLI overrides, and clamp."""
    cfg = AgentRuntimeConfig()
    env_map = os.environ if env is None else env

    resolved_path: Path | None = None
    if config_path is not None and str(config_path).strip():
        resolved_path = Path(config_path)
    elif env_map.get("H2T_AGENT_CONFIG", "").strip():
        resolved_path = Path(env_map["H2T_AGENT_CONFIG"].strip())

    if resolved_path is not None and resolved_path.is_file():
        try:
            raw_text = resolved_path.read_text(encoding="utf-8")
            if raw_text.strip():
                loaded = json.loads(raw_text)
                if isinstance(loaded, Mapping):
                    _apply_json_payload(cfg, loaded)
        except (OSError, json.JSONDecodeError):
            pass

    _apply_env_overrides(cfg, env_map)

    if cli_overrides:
        _apply_json_payload(cfg, cli_overrides)

    return cfg.clamp()
