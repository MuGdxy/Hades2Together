"""Antigravity CLI (`agy`) persistent interruptible ACP client for D094 dual-brain agents.

Features:
  1. Account routing (0 403): whenever `AGENT_ANTIGRAVITY_GEMINI_DIR` is set,
     passes `--gemini-dir <dir> --app-data-dir antigravity-cli` and sets
     `AGY_CLI_FORCE_FILE_TOKEN_STORAGE=1`.
  2. True concurrent Steer / Preemption:
     - Uses a dedicated stdout reader thread + non-blocking stdin lock so
       high-priority events can interrupt an in-flight `session/prompt`
       immediately (~5 ms ack) without killing the warm ACP process.
     - Probes `initialize` capabilities for `_meta.steering.supported`:
         * If true: injects `_session/steering` into the active turn.
         * Otherwise (current `agy acp`): sends ACP `session/cancel`, lets the
           stale turn finish with `stopReason="cancelled"`, and preserves the
           warm session + Prompt Cache for the immediate `[STEER INTERRUPT]` turn.
  3. Dynamic model / thinking-tier switching per turn (`session/set_model`, ~1 ms)
     on the same warm ACP session (e.g. `gemini-4-neon-low` during combat vs
     `gemini-4-neon-medium` / `gemini-4-neon-low` for resource decisions).
  4. Session-level `system_preamble` injection (for `<injected_skills>`):
     injected ONCE on turn 1 of each warm session to maximize Prompt Cache reuse.
"""

from __future__ import annotations

import base64
import json
import os
import re
import shutil
import subprocess
import threading
import time
from collections.abc import Callable
from pathlib import Path
from typing import Any

FAST_MODEL_DEFAULT = "gemini-4-hydrogen-low"
SLOW_MODEL_LOW = "gemini-4-neon-low"
SLOW_MODEL_MEDIUM = "gemini-4-neon-medium"
SLOW_MODEL_HIGH = "gemini-4-neon-high"
SLOW_MODEL_DEFAULT = SLOW_MODEL_HIGH


def resolve_agy_binary(env_in: dict[str, str] | None = None) -> str:
    env = os.environ if env_in is None else env_in
    override = (env.get("AGENT_ANTIGRAVITY_BIN") or env.get("H2T_AGY_BIN") or "").strip()
    path_env = env.get("PATH")
    if override:
        if Path(override).is_file():
            return override
        found_override = shutil.which(override, path=path_env)
        if found_override:
            return found_override

    if os.name == "nt":
        for exe_name in ("agy.exe", "agy.cmd", "agy.bat", "agy"):
            found = shutil.which(exe_name, path=path_env)
            if found:
                p = Path(found)
                if p.suffix.lower() in (".exe", ".cmd", ".bat"):
                    return found
                for ext in (".exe", ".cmd", ".bat"):
                    sib = p.with_suffix(ext)
                    if sib.is_file():
                        return str(sib)
                return found
        local_app = env.get("LOCALAPPDATA") or str(Path.home() / "AppData" / "Local")
        app_data = env.get("APPDATA") or str(Path.home() / "AppData" / "Roaming")
        for candidate in (
            Path(local_app) / "agy" / "bin" / "agy.exe",
            Path(local_app) / "agy" / "bin" / "agy.cmd",
            Path(local_app) / "Programs" / "Antigravity" / "bin" / "agy.cmd",
            Path(local_app) / "Programs" / "Antigravity" / "bin" / "agy.exe",
            Path(app_data) / "npm" / "agy.cmd",
        ):
            if candidate.is_file():
                return str(candidate)
    else:
        found = shutil.which("agy", path=path_env)
        if found:
            return found
    return "agy"


def build_acp_launch(
    env_in: dict[str, str] | None = None,
    agy_bin: str | None = None,
) -> tuple[list[str], dict[str, str]]:
    """Build argv + env for `agy acp`, forwarding AGENT_ANTIGRAVITY_GEMINI_DIR when present."""
    env = dict(os.environ if env_in is None else env_in)
    gemini_dir = (env.get("AGENT_ANTIGRAVITY_GEMINI_DIR") or "").strip()
    cmd = [agy_bin or resolve_agy_binary(env), "acp"]
    if gemini_dir:
        cmd.extend(["--gemini-dir", gemini_dir, "--app-data-dir", "antigravity-cli"])
        env["AGY_CLI_FORCE_FILE_TOKEN_STORAGE"] = "1"
    cmd.append("--dangerously-skip-permissions")
    return cmd, env


def build_print_env(env_in: dict[str, str] | None = None) -> dict[str, str]:
    """Build env for non-ACP `agy -p`, routing `.gemini` to personal account when set."""
    env = dict(os.environ if env_in is None else env_in)
    gemini_dir = (env.get("AGENT_ANTIGRAVITY_GEMINI_DIR") or "").strip()
    if gemini_dir:
        home = str(Path(gemini_dir).resolve().parent)
        env["HOME"] = home
        env["USERPROFILE"] = home
        env["AGY_CLI_FORCE_FILE_TOKEN_STORAGE"] = "1"
        drive, tail = os.path.splitdrive(home)
        if drive:
            env["HOMEDRIVE"] = drive
            env["HOMEPATH"] = tail or "\\"
    return env


def detect_steering_support(init_response: dict[str, Any] | None) -> bool:
    """Return True if ACP initialize response advertises `_meta.steering.supported == true`."""
    if not isinstance(init_response, dict):
        return False
    res = init_response.get("result")
    if not isinstance(res, dict):
        return False
    for container in (res, res.get("agentCapabilities")):
        if isinstance(container, dict):
            meta = container.get("_meta")
            if isinstance(meta, dict):
                steering = meta.get("steering")
                if isinstance(steering, dict) and steering.get("supported") is True:
                    return True
    return False


def extract_json_object(text: str) -> dict[str, Any] | None:
    """Extract the first valid JSON object from raw LLM text (handles fenced blocks)."""
    if not text:
        return None
    stripped = text.strip()
    try:
        obj = json.loads(stripped)
        if isinstance(obj, dict):
            return obj
    except json.JSONDecodeError:
        pass
    for m in re.finditer(r"```(?:json)?\s*(\{.*?\})\s*```", stripped, flags=re.DOTALL | re.IGNORECASE):
        try:
            obj = json.loads(m.group(1))
            if isinstance(obj, dict):
                return obj
        except json.JSONDecodeError:
            continue
    start = stripped.find("{")
    while start != -1:
        depth = 0
        in_str = False
        esc = False
        for i in range(start, len(stripped)):
            ch = stripped[i]
            if in_str:
                if esc:
                    esc = False
                elif ch == "\\":
                    esc = True
                elif ch == '"':
                    in_str = False
            else:
                if ch == '"':
                    in_str = True
                elif ch == "{":
                    depth += 1
                elif ch == "}":
                    depth -= 1
                    if depth == 0:
                        candidate = stripped[start : i + 1]
                        try:
                            obj = json.loads(candidate)
                            if isinstance(obj, dict):
                                return obj
                        except json.JSONDecodeError:
                            break
        start = stripped.find("{", start + 1)
    return None


def extract_usage_metrics(
    usage: dict[str, Any] | None,
    raw_text: str,
    latency_ms: float,
) -> dict[str, Any]:
    """Extract outputTokens and measured TPS (tokens/s) from ACP usage payload."""
    u = usage if isinstance(usage, dict) else {}
    out_tok: int | None = None
    for k in ("outputTokens", "output_tokens", "completionTokens", "completion_tokens", "candidatesTokenCount"):
        val = u.get(k)
        if isinstance(val, (int, float)) and val >= 0:
            out_tok = int(val)
            break
    thought_tok = 0
    for k in ("thoughtTokens", "thought_tokens", "reasoningTokens", "reasoning_tokens"):
        val = u.get(k)
        if isinstance(val, (int, float)) and val > 0:
            thought_tok = int(val)
            break
    in_tok: int | None = None
    for k in ("inputTokens", "input_tokens", "promptTokens", "prompt_tokens", "promptTokenCount"):
        val = u.get(k)
        if isinstance(val, (int, float)) and val >= 0:
            in_tok = int(val)
            break

    if out_tok is not None:
        source = "acp"
        effective_out = out_tok + thought_tok
    else:
        source = "estimated"
        # Conservative UTF-8 CJK/ASCII mixed token approximation (~2.5 chars/token)
        effective_out = max(1, int(round(len(raw_text or "") / 2.5))) if (raw_text or "").strip() else 0
        out_tok = effective_out

    sec = max(0.001, float(latency_ms) / 1000.0)
    tps = round(effective_out / sec, 2) if effective_out > 0 else 0.0
    return {
        "outputTokens": effective_out,
        "rawOutputTokens": out_tok,
        "thoughtTokens": thought_tok,
        "inputTokens": in_tok,
        "tps": tps,
        "usageSource": source,
    }


class AgyBrainSession:
    """Persistent interruptible Antigravity ACP session with dynamic model/tier switching."""

    def __init__(
        self,
        model_id: str,
        name: str = "brain",
        cwd: str | Path | None = None,
        max_turns_per_session: int = 24,
        timeout_sec: float = 35.0,
        system_preamble: str = "",
        mcp_servers: list[dict[str, Any]] | None = None,
        allow_tool_permissions: bool = False,
        on_tool_call: Callable[[str, dict[str, Any]], None] | None = None,
    ):
        self.model_id = model_id
        self.name = name
        self.cwd = Path(cwd) if cwd is not None else Path.cwd()
        self.cwd.mkdir(parents=True, exist_ok=True)
        self.max_turns_per_session = max(1, int(max_turns_per_session))
        self.timeout_sec = float(timeout_sec)
        self.system_preamble = system_preamble.strip()
        self.mcp_servers: list[dict[str, Any]] = list(mcp_servers or [])
        self.allow_tool_permissions: bool = bool(allow_tool_permissions)
        self.on_tool_call: Callable[[str, dict[str, Any]], None] | None = on_tool_call
        self.tool_calls_count: int = 0

        self._turn_lock = threading.Lock()
        self._io_lock = threading.Lock()
        self._state_lock = threading.Lock()

        self._proc: subprocess.Popen[str] | None = None
        self._reader_thread: threading.Thread | None = None
        self._pending: dict[int, dict[str, Any]] = {}
        self._req_id: int = 0
        self._session_id: str | None = None
        self._current_model_id: str | None = None
        self._turns_in_session: int = 0
        self._preamble_injected: bool = False

        # Active prompt tracking (readable/interruptible concurrently!)
        self._active_prompt_id: int | None = None
        self._active_priority: int = -1
        self._active_chunks: list[str] = []
        self._cancel_requested_for: int | None = None
        self._active_on_text_chunk: Callable[[str], None] | None = None

        # Probed capabilities
        self.steering_supported: bool = False
        self.steer_mode: str = "session/cancel+preempt"
        self.available_models: list[str] = []
        self.config_options: list[dict[str, Any]] = []

        self.calls: int = 0
        self.errors: int = 0
        self.cancelled_count: int = 0
        self.steers_sent: int = 0
        self.model_switches: int = 0
        self.last_latency_ms: float = 0.0
        self.total_output_tokens: int = 0
        self.total_latency_ms: float = 0.0
        self.last_tps: float = 0.0
        self.last_error: str | None = None

    def _write_json_line(self, payload: dict[str, Any]) -> None:
        with self._io_lock:
            proc = self._proc
            if not proc or proc.poll() is not None or not proc.stdin:
                raise RuntimeError(f"[{self.name}] ACP process not running")
            proc.stdin.write(json.dumps(payload, ensure_ascii=False) + "\n")
            proc.stdin.flush()

    def _stdout_reader_loop(self, proc: subprocess.Popen[str]) -> None:
        assert proc.stdout is not None
        try:
            for raw in proc.stdout:
                line = raw.strip()
                if not line:
                    continue
                try:
                    ev = json.loads(line)
                except json.JSONDecodeError:
                    continue
                if "id" in ev and "method" not in ev:
                    rid = ev["id"]
                    with self._state_lock:
                        slot = self._pending.pop(rid, None)
                    if slot is not None:
                        slot["res"] = ev
                        slot["ev"].set()
                elif ev.get("method") == "session/request_permission" and "id" in ev:
                    try:
                        if self.allow_tool_permissions:
                            opts = (ev.get("params") or {}).get("options") or []
                            oid = next(
                                (
                                    o.get("optionId")
                                    for o in opts
                                    if isinstance(o, dict)
                                    and "allow" in str(o.get("kind") or o.get("optionId") or "").lower()
                                ),
                                opts[0].get("optionId") if (opts and isinstance(opts[0], dict)) else "allow_always",
                            )
                            outcome: dict[str, Any] = {"outcome": "selected", "optionId": oid}
                        else:
                            # Auto-decline any unexpected tool permission so pure-JSON turns stay fast/safe
                            outcome = {"outcome": "cancelled"}
                        self._write_json_line(
                            {
                                "jsonrpc": "2.0",
                                "id": ev["id"],
                                "result": {"outcome": outcome},
                            }
                        )
                    except Exception:
                        pass
                elif ev.get("method") == "session/update":
                    upd = (ev.get("params") or {}).get("update") or {}
                    su = upd.get("sessionUpdate")
                    if su == "agent_message_chunk":
                        content = upd.get("content") or {}
                        if content.get("type") == "text":
                            chunk = str(content.get("text") or "")
                            cb: Callable[[str], None] | None = None
                            with self._state_lock:
                                self._active_chunks.append(chunk)
                                if (
                                    self._active_prompt_id is not None
                                    and self._cancel_requested_for != self._active_prompt_id
                                ):
                                    cb = self._active_on_text_chunk
                            if cb is not None and chunk:
                                try:
                                    cb(chunk)
                                except Exception:
                                    pass
                    elif su == "tool_call":
                        self.tool_calls_count += 1
                        title = str(upd.get("title") or upd.get("toolCallId") or "tool")
                        if self.on_tool_call is not None:
                            try:
                                self.on_tool_call(title, upd)
                            except Exception:
                                pass
        finally:
            # Unblock any waiting RPCs if stdout closes unexpectedly
            with self._state_lock:
                for slot in self._pending.values():
                    slot["eof"] = True
                    slot["ev"].set()
                self._pending.clear()

    def _rpc(
        self,
        method: str,
        params: dict[str, Any],
        timeout: float,
        is_prompt: bool = False,
        priority: int = 0,
        on_text_chunk: Callable[[str], None] | None = None,
    ) -> tuple[dict[str, Any] | None, str, bool]:
        with self._state_lock:
            self._req_id += 1
            my_id = self._req_id
            ev = threading.Event()
            slot: dict[str, Any] = {"ev": ev, "res": None, "eof": False}
            self._pending[my_id] = slot
            if is_prompt:
                self._active_prompt_id = my_id
                self._active_priority = priority
                self._active_chunks = []
                self._cancel_requested_for = None
                self._active_on_text_chunk = on_text_chunk

        try:
            self._write_json_line({"jsonrpc": "2.0", "id": my_id, "method": method, "params": params})
            finished = ev.wait(timeout=timeout)
            with self._state_lock:
                self._pending.pop(my_id, None)
                text = "".join(self._active_chunks) if is_prompt else ""
                was_cancelled = is_prompt and (self._cancel_requested_for == my_id)
                if is_prompt and self._active_prompt_id == my_id:
                    self._active_prompt_id = None
                    self._active_priority = -1
                    self._cancel_requested_for = None
                    self._active_on_text_chunk = None
            if not finished:
                # Try graceful cancel first on timeout before resetting process
                if is_prompt and self._session_id:
                    try:
                        self._write_json_line({"jsonrpc": "2.0", "method": "session/cancel", "params": {"sessionId": self._session_id}})
                    except Exception:
                        pass
                raise TimeoutError(f"[{self.name}] ACP {method} timed out after {timeout:.1f}s")
            res = slot["res"]
            if is_prompt and isinstance(res, dict):
                stop_reason = (res.get("result") or {}).get("stopReason")
                if stop_reason == "cancelled":
                    was_cancelled = True
            return res, text, was_cancelled
        except Exception:
            with self._state_lock:
                self._pending.pop(my_id, None)
                if is_prompt and self._active_prompt_id == my_id:
                    self._active_prompt_id = None
                    self._active_priority = -1
                    self._cancel_requested_for = None
                    self._active_on_text_chunk = None
            raise

    def _start_process(self, initial_model: str | None = None) -> None:
        self._close_process()
        cmd, env = build_acp_launch()
        popen_kwargs: dict[str, Any] = {
            "stdin": subprocess.PIPE,
            "stdout": subprocess.PIPE,
            "stderr": subprocess.PIPE,
            "text": True,
            "encoding": "utf-8",
            "errors": "replace",
            "bufsize": 1,
            "cwd": str(self.cwd),
            "env": env,
        }
        if os.name == "nt":
            popen_kwargs["creationflags"] = getattr(subprocess, "CREATE_NO_WINDOW", 0x08000000)
        proc = subprocess.Popen(cmd, **popen_kwargs)
        self._proc = proc
        self._req_id = 0
        self._reader_thread = threading.Thread(
            target=self._stdout_reader_loop, args=(proc,), name=f"acp-reader-{self.name}", daemon=True
        )
        self._reader_thread.start()

        init_res, _, _ = self._rpc("initialize", {"protocolVersion": 1, "clientCapabilities": {}}, timeout=20.0)
        if not init_res or "error" in init_res:
            raise RuntimeError(f"[{self.name}] ACP initialize failed: {init_res}")
        self.steering_supported = detect_steering_support(init_res)
        self.steer_mode = "_session/steering" if self.steering_supported else "session/cancel+preempt"
        self._new_session(initial_model or self.model_id)

    def _new_session(self, target_model: str) -> None:
        sess_res, _, _ = self._rpc("session/new", {"cwd": str(self.cwd), "mcpServers": self.mcp_servers}, timeout=20.0)
        result = (sess_res or {}).get("result") or {}
        sid = result.get("sessionId")
        if not sid:
            raise RuntimeError(f"[{self.name}] ACP session/new failed: {sess_res}")
        self._session_id = sid
        self._turns_in_session = 0
        self._preamble_injected = False
        self._current_model_id = None

        models_info = result.get("models") or {}
        avail = models_info.get("availableModels") or []
        self.available_models = [str(m.get("modelId")) for m in avail if isinstance(m, dict) and m.get("modelId")]
        cfg_opts = result.get("configOptions")
        if isinstance(cfg_opts, list):
            self.config_options = cfg_opts

        self._ensure_model(target_model)

    def _ensure_model(self, target_model: str) -> None:
        if not target_model or target_model == self._current_model_id or not self._session_id:
            return
        prev_model = self._current_model_id
        set_res, _, _ = self._rpc(
            "session/set_model",
            {"sessionId": self._session_id, "modelId": target_model},
            timeout=10.0,
        )
        if not set_res or "error" in set_res:
            raise RuntimeError(f"[{self.name}] ACP set_model({target_model}) failed: {set_res}")
        if prev_model is not None and prev_model != target_model:
            self.model_switches += 1
        self._current_model_id = target_model

    def steer_or_cancel(self, new_priority: int, steer_text: str | None = None) -> dict[str, Any]:
        """Concurrently interrupt an in-flight lower-priority prompt without blocking or killing ACP."""
        with self._state_lock:
            active_id = self._active_prompt_id
            active_prio = self._active_priority
            sid = self._session_id
            if active_id is None or sid is None or new_priority <= active_prio:
                return {"preempted": False, "mode": self.steer_mode}
            if self._cancel_requested_for == active_id:
                return {"preempted": False, "alreadyRequested": True, "mode": self.steer_mode}
            if not self.steering_supported:
                self._cancel_requested_for = active_id
                self._active_on_text_chunk = None

        try:
            if self.steering_supported and steer_text:
                self._write_json_line(
                    {
                        "jsonrpc": "2.0",
                        "method": "_session/steering",
                        "params": {
                            "sessionId": sid,
                            "prompt": [{"type": "text", "text": steer_text}],
                        },
                    }
                )
            else:
                self._write_json_line(
                    {
                        "jsonrpc": "2.0",
                        "method": "session/cancel",
                        "params": {"sessionId": sid},
                    }
                )
            self.steers_sent += 1
            return {
                "preempted": True,
                "mode": self.steer_mode,
                "prevPriority": active_prio,
                "newPriority": new_priority,
            }
        except Exception as exc:
            return {"preempted": False, "mode": self.steer_mode, "error": str(exc)}

    def ask_json(
        self,
        prompt_text: str,
        image_path: str | Path | None = None,
        priority: int = 0,
        timeout_sec: float | None = None,
        model_id: str | None = None,
        on_text_chunk: Callable[[str], None] | None = None,
    ) -> dict[str, Any]:
        """Send a prompt (+ optional PNG) on the warm ACP session; supports ~1ms dynamic set_model & preemption."""
        target_model = (model_id or self.model_id).strip()
        effective_timeout = float(timeout_sec) if timeout_sec is not None else self.timeout_sec
        t0 = time.monotonic()
        with self._turn_lock:
            try:
                if self._proc is None or self._proc.poll() is not None or self._session_id is None:
                    self._start_process(initial_model=target_model)
                elif self._turns_in_session >= self.max_turns_per_session:
                    self._new_session(target_model)
                else:
                    self._ensure_model(target_model)

                full_prompt = prompt_text
                if self.system_preamble and not self._preamble_injected:
                    full_prompt = f"{self.system_preamble}\n\n{prompt_text}"

                blocks: list[dict[str, Any]] = [{"type": "text", "text": full_prompt}]
                attached_image = False
                if image_path is not None:
                    p = Path(image_path)
                    if p.is_file() and p.stat().st_size > 0:
                        b64 = base64.b64encode(p.read_bytes()).decode("ascii")
                        blocks.append({"type": "image", "mimeType": "image/png", "data": b64})
                        attached_image = True

                res, raw_text, was_cancelled = self._rpc(
                    "session/prompt",
                    {"sessionId": self._session_id, "prompt": blocks},
                    timeout=effective_timeout,
                    is_prompt=True,
                    priority=priority,
                    on_text_chunk=on_text_chunk,
                )
                dt_ms = round((time.monotonic() - t0) * 1000.0, 1)
                self.last_latency_ms = dt_ms
                self.calls += 1

                if was_cancelled:
                    self.cancelled_count += 1
                    # Keep warm ACP process & session alive!
                    return {
                        "ok": False,
                        "cancelled": True,
                        "latencyMs": dt_ms,
                        "model": target_model,
                        "steerMode": self.steer_mode,
                        "imageAttached": attached_image,
                    }

                self._preamble_injected = True
                self._turns_in_session += 1

                if not res or "error" in res:
                    self.errors += 1
                    self.last_error = f"acp_error: {res}"
                    self._close_process()
                    return {
                        "ok": False,
                        "cancelled": False,
                        "error": self.last_error,
                        "latencyMs": dt_ms,
                        "raw": raw_text[:600],
                        "model": target_model,
                    }

                parsed = extract_json_object(raw_text)
                usage = (res.get("result") or {}).get("usage") or {}
                metrics = extract_usage_metrics(usage, raw_text, dt_ms)
                self.total_output_tokens += int(metrics["outputTokens"])
                self.total_latency_ms += dt_ms
                self.last_tps = float(metrics["tps"])
                if parsed is None:
                    self.errors += 1
                    self.last_error = "json_parse_failed"
                    return {
                        "ok": False,
                        "cancelled": False,
                        "error": "json_parse_failed",
                        "latencyMs": dt_ms,
                        "raw": raw_text[:600],
                        "model": target_model,
                        "usage": usage,
                        "outputTokens": metrics["outputTokens"],
                        "tps": metrics["tps"],
                        "usageSource": metrics["usageSource"],
                        "imageAttached": attached_image,
                    }
                self.last_error = None
                return {
                    "ok": True,
                    "cancelled": False,
                    "data": parsed,
                    "latencyMs": dt_ms,
                    "raw": raw_text[:600],
                    "model": target_model,
                    "steerMode": self.steer_mode,
                    "usage": usage,
                    "outputTokens": metrics["outputTokens"],
                    "tps": metrics["tps"],
                    "usageSource": metrics["usageSource"],
                    "imageAttached": attached_image,
                }
            except Exception as exc:
                dt_ms = round((time.monotonic() - t0) * 1000.0, 1)
                self.errors += 1
                self.last_error = str(exc)
                self._close_process()
                return {
                    "ok": False,
                    "cancelled": False,
                    "error": str(exc),
                    "latencyMs": dt_ms,
                    "model": target_model,
                }

    def _close_process(self) -> None:
        with self._state_lock:
            self._session_id = None
            self._current_model_id = None
            self._turns_in_session = 0
            self._preamble_injected = False
            self._active_prompt_id = None
            self._active_priority = -1
            self._cancel_requested_for = None
            self._active_on_text_chunk = None
        proc = self._proc
        reader = self._reader_thread
        self._proc = None
        self._reader_thread = None
        if proc is not None:
            stdin_s = getattr(proc, "stdin", None)
            if stdin_s is not None:
                try:
                    stdin_s.close()
                except OSError:
                    pass
            try:
                proc.wait(timeout=0.3)
            except Exception:
                try:
                    proc.terminate()
                    proc.wait(timeout=2.0)
                except Exception:
                    try:
                        proc.kill()
                        proc.wait(timeout=1.0)
                    except Exception:
                        pass
            for stream in (getattr(proc, "stdout", None), getattr(proc, "stderr", None)):
                close_fn = getattr(stream, "close", None)
                if callable(close_fn):
                    try:
                        close_fn()
                    except OSError:
                        pass
        if reader is not None and reader.is_alive() and reader is not threading.current_thread():
            reader.join(timeout=0.5)

    def close(self) -> None:
        with self._turn_lock:
            self._close_process()


class CliAgentSession(AgyBrainSession):
    """Tool-enabled Antigravity ACP agent session (e.g. driving resident `h2t_player` MCP tools)."""

    def __init__(
        self,
        model_id: str,
        name: str = "cli-agent",
        cwd: str | Path | None = None,
        max_turns_per_session: int = 24,
        timeout_sec: float = 185.0,
        system_preamble: str = "",
        mcp_servers: list[dict[str, Any]] | None = None,
        on_tool_call: Callable[[str, dict[str, Any]], None] | None = None,
        log_tool_calls: bool = True,
    ):
        self.t0_mono: float = time.monotonic()

        def _default_on_tool(title: str, _upd: dict[str, Any]) -> None:
            if log_tool_calls:
                rel = f"+{time.monotonic() - self.t0_mono:5.2f}s"
                print(f"  [{rel}] [{self.name} TOOL] {title}", flush=True)

        super().__init__(
            model_id=model_id,
            name=name,
            cwd=cwd,
            max_turns_per_session=max_turns_per_session,
            timeout_sec=timeout_sec,
            system_preamble=system_preamble,
            mcp_servers=mcp_servers,
            allow_tool_permissions=True,
            on_tool_call=on_tool_call if on_tool_call is not None else _default_on_tool,
        )

    def warm_start(self, model_id: str | None = None) -> None:
        """Eagerly start `agy acp`, mount `mcpServers`, and select the target model."""
        target = (model_id or self.model_id).strip()
        with self._turn_lock:
            if self._proc is None or self._proc.poll() is not None or self._session_id is None:
                self._start_process(initial_model=target)
            else:
                self._ensure_model(target)

    def run_prompt(self, text: str, timeout: float | None = None, model_id: str | None = None) -> str:
        """Execute a full multi-tool agent turn and return the final natural-language response."""
        target_model = (model_id or self.model_id).strip()
        eff_timeout = float(timeout) if timeout is not None else self.timeout_sec
        with self._turn_lock:
            if self._proc is None or self._proc.poll() is not None or not self._session_id:
                self._start_process(target_model)
            elif self._turns_in_session >= self.max_turns_per_session:
                self._new_session(target_model)
            else:
                self._ensure_model(target_model)
            assert self._session_id is not None
            full_text = text
            if self.system_preamble and not self._preamble_injected:
                full_text = f"{self.system_preamble}\n\n{text}"
            res, out_txt, _ = self._rpc(
                "session/prompt",
                {"sessionId": self._session_id, "prompt": [{"type": "text", "text": full_text}]},
                timeout=eff_timeout,
                is_prompt=True,
            )
            self._preamble_injected = True
            self._turns_in_session += 1
            self.calls += 1
            if not res or "error" in res:
                self.errors += 1
                self.last_error = f"acp_error: {res}"
                raise RuntimeError(f"[{self.name}] ACP prompt failed: {res}")
            return out_txt
