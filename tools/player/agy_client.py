"""Antigravity CLI (`agy`) persistent ACP & print-mode client for D094 dual-brain agents.

Critical account routing (avoids company-default keyring 403):
  - Whenever `AGENT_ANTIGRAVITY_GEMINI_DIR` is non-empty:
      * ACP mode passes `--gemini-dir <AGENT_ANTIGRAVITY_GEMINI_DIR> --app-data-dir antigravity-cli`
        and sets `AGY_CLI_FORCE_FILE_TOKEN_STORAGE=1`.
      * Print-mode fallback sets `HOME` / `USERPROFILE` (/ `HOMEDRIVE` + `HOMEPATH` on Windows)
        to the parent directory of `AGENT_ANTIGRAVITY_GEMINI_DIR` and sets
        `AGY_CLI_FORCE_FILE_TOKEN_STORAGE=1`.

Persistent ACP (`agy acp`) keeps one warm process per brain, supports native
multimodal PNG image blocks (`promptCapabilities.image == true`), supports
`gemini-4-hydrogen-low` (fast brain) and `gemini-4-neon-high` (slow brain),
and benefits from prompt caching across turns.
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
from pathlib import Path
from typing import Any

FAST_MODEL_DEFAULT = "gemini-4-hydrogen-low"
SLOW_MODEL_DEFAULT = "gemini-4-neon-high"


def resolve_agy_binary() -> str:
    override = os.environ.get("AGENT_ANTIGRAVITY_BIN") or os.environ.get("H2T_AGY_BIN")
    if override and Path(override).is_file():
        return override
    found = shutil.which("agy")
    if found:
        return found
    if os.name == "nt":
        local_app = os.environ.get("LOCALAPPDATA") or str(Path.home() / "AppData" / "Local")
        candidate = Path(local_app) / "agy" / "bin" / "agy.exe"
        if candidate.is_file():
            return str(candidate)
    return "agy"


def build_acp_launch(
    env_in: dict[str, str] | None = None,
    agy_bin: str | None = None,
) -> tuple[list[str], dict[str, str]]:
    """Build argv + env for `agy acp`, forwarding AGENT_ANTIGRAVITY_GEMINI_DIR when present."""
    env = dict(os.environ if env_in is None else env_in)
    gemini_dir = (env.get("AGENT_ANTIGRAVITY_GEMINI_DIR") or "").strip()
    cmd = [agy_bin or resolve_agy_binary(), "acp"]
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
    # Try fenced ```json ... ``` blocks
    for m in re.finditer(r"```(?:json)?\s*(\{.*?\})\s*```", stripped, flags=re.DOTALL | re.IGNORECASE):
        try:
            obj = json.loads(m.group(1))
            if isinstance(obj, dict):
                return obj
        except json.JSONDecodeError:
            continue
    # Balanced-brace scan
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


class AgyBrainSession:
    """Persistent Antigravity ACP session pinned to a specific model (hydrogen-low / neon-high)."""

    def __init__(
        self,
        model_id: str,
        name: str = "brain",
        cwd: str | Path | None = None,
        max_turns_per_session: int = 18,
        timeout_sec: float = 45.0,
    ):
        self.model_id = model_id
        self.name = name
        self.cwd = Path(cwd) if cwd is not None else Path.cwd()
        self.cwd.mkdir(parents=True, exist_ok=True)
        self.max_turns_per_session = max(1, int(max_turns_per_session))
        self.timeout_sec = float(timeout_sec)

        self._lock = threading.Lock()
        self._proc: subprocess.Popen[str] | None = None
        self._req_id: int = 0
        self._session_id: str | None = None
        self._turns_in_session: int = 0
        self.calls: int = 0
        self.errors: int = 0
        self.last_latency_ms: float = 0.0
        self.last_error: str | None = None

    def _start_locked(self) -> None:
        self._close_locked()
        cmd, env = build_acp_launch()
        self._proc = subprocess.Popen(
            cmd,
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            encoding="utf-8",
            errors="replace",
            bufsize=1,
            cwd=str(self.cwd),
            env=env,
        )
        self._req_id = 0
        init_res, _ = self._rpc_locked(
            "initialize",
            {"protocolVersion": 1, "clientCapabilities": {}},
            timeout=20.0,
        )
        if not init_res or "error" in init_res:
            raise RuntimeError(f"[{self.name}] ACP initialize failed: {init_res}")
        self._new_session_locked()

    def _new_session_locked(self) -> None:
        sess_res, _ = self._rpc_locked(
            "session/new",
            {"cwd": str(self.cwd), "mcpServers": []},
            timeout=20.0,
        )
        sid = (sess_res or {}).get("result", {}).get("sessionId")
        if not sid:
            raise RuntimeError(f"[{self.name}] ACP session/new failed: {sess_res}")
        self._session_id = sid
        self._turns_in_session = 0
        set_res, _ = self._rpc_locked(
            "session/set_model",
            {"sessionId": sid, "modelId": self.model_id},
            timeout=15.0,
        )
        if not set_res or "error" in set_res:
            raise RuntimeError(f"[{self.name}] ACP set_model({self.model_id}) failed: {set_res}")

    def _rpc_locked(self, method: str, params: dict[str, Any], timeout: float) -> tuple[dict[str, Any] | None, str]:
        if not self._proc or self._proc.poll() is not None or not self._proc.stdin or not self._proc.stdout:
            raise RuntimeError(f"[{self.name}] ACP process not running")
        self._req_id += 1
        my_id = self._req_id
        payload = {"jsonrpc": "2.0", "id": my_id, "method": method, "params": params}
        self._proc.stdin.write(json.dumps(payload, ensure_ascii=False) + "\n")
        self._proc.stdin.flush()

        chunks: list[str] = []
        result_box: dict[str, Any] = {"res": None, "eof": False}

        def reader() -> None:
            assert self._proc and self._proc.stdout
            while True:
                line = self._proc.stdout.readline()
                if not line:
                    result_box["eof"] = True
                    return
                line = line.strip()
                if not line:
                    continue
                try:
                    ev = json.loads(line)
                except json.JSONDecodeError:
                    continue
                if ev.get("id") == my_id:
                    result_box["res"] = ev
                    return
                # Auto-decline any unexpected tool permission request so pure-JSON turns stay fast/safe
                if "method" in ev and "id" in ev and ev.get("method") == "session/request_permission":
                    reply = {
                        "jsonrpc": "2.0",
                        "id": ev["id"],
                        "result": {"outcome": {"outcome": "cancelled"}},
                    }
                    try:
                        assert self._proc and self._proc.stdin
                        self._proc.stdin.write(json.dumps(reply) + "\n")
                        self._proc.stdin.flush()
                    except OSError:
                        pass
                elif ev.get("method") == "session/update":
                    upd = (ev.get("params") or {}).get("update") or {}
                    if upd.get("sessionUpdate") == "agent_message_chunk":
                        content = upd.get("content") or {}
                        if content.get("type") == "text":
                            chunks.append(str(content.get("text") or ""))

        t = threading.Thread(target=reader, daemon=True)
        t.start()
        t.join(timeout=timeout)
        if t.is_alive():
            self._close_locked()
            raise TimeoutError(f"[{self.name}] ACP {method} timed out after {timeout:.1f}s")
        return result_box["res"], "".join(chunks)

    def ask_json(self, prompt_text: str, image_path: str | Path | None = None) -> dict[str, Any]:
        """Send a prompt (+ optional PNG screenshot) and return parsed JSON + metadata."""
        t0 = time.monotonic()
        with self._lock:
            try:
                if self._proc is None or self._proc.poll() is not None or self._session_id is None:
                    self._start_locked()
                elif self._turns_in_session >= self.max_turns_per_session:
                    self._new_session_locked()

                blocks: list[dict[str, Any]] = [{"type": "text", "text": prompt_text}]
                attached_image = False
                if image_path is not None:
                    p = Path(image_path)
                    if p.is_file() and p.stat().st_size > 0:
                        b64 = base64.b64encode(p.read_bytes()).decode("ascii")
                        blocks.append({"type": "image", "mimeType": "image/png", "data": b64})
                        attached_image = True

                res, raw_text = self._rpc_locked(
                    "session/prompt",
                    {"sessionId": self._session_id, "prompt": blocks},
                    timeout=self.timeout_sec,
                )
                dt_ms = round((time.monotonic() - t0) * 1000.0, 1)
                self.last_latency_ms = dt_ms
                self.calls += 1
                self._turns_in_session += 1

                if not res or "error" in res:
                    self.errors += 1
                    self.last_error = f"acp_error: {res}"
                    self._close_locked()
                    return {
                        "ok": False,
                        "error": self.last_error,
                        "latencyMs": dt_ms,
                        "raw": raw_text,
                        "model": self.model_id,
                    }

                parsed = extract_json_object(raw_text)
                usage = (res.get("result") or {}).get("usage") or {}
                if parsed is None:
                    self.errors += 1
                    self.last_error = "json_parse_failed"
                    return {
                        "ok": False,
                        "error": "json_parse_failed",
                        "latencyMs": dt_ms,
                        "raw": raw_text[:600],
                        "model": self.model_id,
                        "usage": usage,
                        "imageAttached": attached_image,
                    }
                self.last_error = None
                return {
                    "ok": True,
                    "data": parsed,
                    "latencyMs": dt_ms,
                    "raw": raw_text[:600],
                    "model": self.model_id,
                    "usage": usage,
                    "imageAttached": attached_image,
                }
            except Exception as exc:
                dt_ms = round((time.monotonic() - t0) * 1000.0, 1)
                self.errors += 1
                self.last_error = str(exc)
                self._close_locked()
                return {
                    "ok": False,
                    "error": str(exc),
                    "latencyMs": dt_ms,
                    "model": self.model_id,
                }

    def _close_locked(self) -> None:
        proc = self._proc
        self._proc = None
        self._session_id = None
        self._turns_in_session = 0
        if proc is not None:
            try:
                if proc.stdin:
                    proc.stdin.close()
            except OSError:
                pass
            try:
                proc.terminate()
                proc.wait(timeout=2.0)
            except Exception:
                try:
                    proc.kill()
                except Exception:
                    pass

    def close(self) -> None:
        with self._lock:
            self._close_locked()
