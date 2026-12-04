#!/usr/bin/env python3
"""H2T D121 DebugTriagePipeline: report -> diagnose -> isolated fix + gate -> Draft PR or Issue.

State machine (see ``docs/research/d121-debug-pr-agent.md``)::

    received -> captured -> deduped -+-> [mode gate] awaiting_mode            (player has not authorised tokens)
                  |            |     +-> issue_only ------------------------------------+
                  |            |     '-> autofix_pr: solving -+-> patched -> gating -+-> gate_passed -> submitting_pr
                  |            |                              |                      '-> gate_failed -+
                  |            |                              '-> unfixable --------------------------+-> submitting_issue
                  |            '-> duplicate / rate_limited
                  '-> refused (unsafe bundle, forbidden role)
    submitting_* -> [upload gate] pr_submitted | issue_submitted | exported (anonymous offline package)
                    | duplicate | awaiting_confirmation | dry_run | error

Guarantees implemented here, not left to callers:

* token gate: in ``mode=ask`` (player profile default) the solver never runs until the player chose
  ``autofix_pr``; ``issue_only`` never calls the solver at all;
* upload gate: in ``upload=ask`` the player sees the exact scrubbed title/body before anything is sent;
  ``no`` (or no gh account) writes an anonymous ``patch-bundle-*.zip`` / ``issue-bundle-*.zip`` instead;
* the Debug Agent role is separate from AgentPlayer: ``H2T_AGENT_ROLE=player`` is refused;
* every fix runs in a fresh ``git worktree`` on ``autofix/<bug_id>``; the main checkout must stay
  byte-identical while the solver runs;
* a patch is only proposed when the policy gate (new regression test, size limits, no assets,
  no secrets in the diff), the red check (the new test fails without the fix), the green check and
  every offline gate command pass;
* everything sent to GitHub is scrubbed and residual-checked inside :class:`GhClient`;
* duplicates are searched (local ledger + ``gh pr list`` / ``gh issue list``) before any submit,
  PRs are always ``--draft``, ``dry_run`` performs no push, no ``gh`` call and leaves no branch.

Pure standard library.  CLI: ``python tools/debug_agent/cli.py triage --help``.
"""

from __future__ import annotations

import datetime as _dt
import hashlib
import json
import os
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import zipfile
from dataclasses import asdict, dataclass, field
from email.utils import format_datetime
from pathlib import Path
from typing import Any, Callable, Iterable, Mapping, Protocol, Sequence

if __package__ in (None, ""):
    sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
    from debug_agent.flight_recorder import REPO_ROOT, SCHEMA, Scrubber, summary_markdown  # type: ignore
else:
    from .flight_recorder import REPO_ROOT, SCHEMA, Scrubber, summary_markdown

SKILL_PATH = Path(__file__).resolve().parent / "SKILL.md"
DEFAULT_UPSTREAM = "MuGdxy/Hades2Together"
DEFAULT_GATES: tuple[tuple[str, ...], ...] = (("{py}", "tests/all.py", "--tier", "offline"),)
FINGERPRINT_PREFIX = "h2tfp-"

# Deterministic exit codes (shared by the CLI).
EXIT_OK = 0
EXIT_ERROR = 1
EXIT_USAGE = 2
EXIT_ISSUE = 3
EXIT_DUPLICATE = 4
EXIT_CONFIRM = 5
EXIT_UNSAFE = 6
EXIT_NO_TRIGGER = 7
EXIT_FORBIDDEN_ROLE = 8
EXIT_RATE_LIMITED = 9
EXIT_PATCH_EXPORTED = 10
EXIT_ISSUE_EXPORTED = 11

# Token / upload gates (lead 2026-12-04): what the Debug Agent may do without asking.
MODES = ("ask", "issue_only", "autofix_pr")
UPLOADS = ("ask", "yes", "no")
PROFILES: dict[str, dict[str, str]] = {
    # default for players: ask before spending tokens, ask before uploading, export offline without gh
    "player": {"mode": "ask", "upload": "ask", "commit_identity": "anonymous"},
    # developers hunting bugs: no questions, isolated fix + Draft PR / Issue straight away
    "developer": {"mode": "autofix_pr", "upload": "yes", "commit_identity": "repo"},
}
ANON_NAME = "H2T Community Contributor"
ANON_EMAIL = "anonymous@hades2together.local"
MODE_OPTIONS = {
    "issue_only": "collect the scrubbed diagnostics and file a GitHub Issue (or an offline issue bundle); "
                  "no code search, no fix attempt, almost no tokens",
    "autofix_pr": "spend tokens: let the Debug Agent locate and fix the bug on an isolated autofix/<id> branch, "
                  "run the regression + offline test gate, open a Draft PR when green, otherwise fall back to an Issue",
}

OUTCOME_EXIT = {
    "pr_submitted": EXIT_OK, "pr_planned": EXIT_OK, "issue_submitted": EXIT_ISSUE, "issue_planned": EXIT_ISSUE,
    "duplicate": EXIT_DUPLICATE, "awaiting_confirmation": EXIT_CONFIRM, "unsafe": EXIT_UNSAFE,
    "no_trigger": EXIT_NO_TRIGGER, "forbidden_role": EXIT_FORBIDDEN_ROLE, "rate_limited": EXIT_RATE_LIMITED,
    "error": EXIT_ERROR, "awaiting_mode": EXIT_CONFIRM, "patch_exported": EXIT_PATCH_EXPORTED,
    "issue_exported": EXIT_ISSUE_EXPORTED,
}


def normalize_choice(value: str | None, allowed: Sequence[str]) -> str | None:
    if value is None:
        return None
    v = str(value).strip().lower().replace("-", "_")
    return v if v in allowed else None


# --------------------------------------------------------------------------
# Trigger detection (D114 voice text stream / launcher button)
# --------------------------------------------------------------------------

TRIGGER_PATTERNS: tuple[tuple[str, re.Pattern[str]], ...] = tuple((n, re.compile(p)) for n, p in (
    ("debug_agent", r"(?i)\b(?:hey\s+)?debug(?:ging)?[\s\-]*agent\b"),
    ("bug_report", r"(?i)\bbug[\s\-]*report\b"),
    ("report_bug", r"(?i)\b(?:report|file|submit|log)\s+(?:a\s+|this\s+|the\s+|that\s+)?(?:bug|issue|glitch|problem)\b"),
    ("this_is_bug", r"(?i)\b(?:this|that|it)(?:'s|\s+is|\s+was)\s+(?:a\s+|so\s+)?(?:bug|glitch|bugged)\b"),
    ("debug_zh", r"(?i)(调试助手|调试代理|排障助手|debug\s*助手)"),
    ("report_zh", r"(?i)(报障|报个?\s*(?:bug|错|问题|故障)|提交?\s*(?:bug|问题|issue|故障)|上报\s*(?:bug|问题|错误|故障)"
                  r"|反馈\s*(?:bug|问题|故障))"),
    ("this_is_bug_zh", r"(?i)(?:这|那|又)(?:是|有|出)(?:个|了)?\s*(?:bug|错误|故障)"),
    ("bug_zh", r"(?i)(出\s*bug\s*了?|有\s*bug|bug\s*了)"),
))
NEGATION_RE = re.compile(
    r"(?i)(不是\s*(?:个\s*)?(?:bug|错误|故障)|没有?\s*(?:bug|问题|故障)|不用\s*(?:报|提交|上报)|别\s*(?:报|提交|上报)"
    r"|\bnot\s+a\s+(?:bug|glitch)\b|\bno\s+bugs?\b|\bisn'?t\s+a\s+bug\b|\bdon'?t\s+(?:report|file)\b)"
)


@dataclass
class TriggerMatch:
    label: str
    phrase: str
    text: str
    description: str
    source: str = "voice"
    seat: Any = None


def detect_trigger(text: str, source: str = "voice", seat: Any = None) -> TriggerMatch | None:
    """Return a match when *text* asks for the Debug Agent; ``source='button'`` always triggers."""
    text = (text or "").strip()
    if source == "button":
        return TriggerMatch("button", "", text, text or "(launcher bug button)", source, seat)
    if not text or NEGATION_RE.search(text):
        return None
    for label, pattern in TRIGGER_PATTERNS:
        m = pattern.search(text)
        if m:
            rest = (text[:m.start()] + " " + text[m.end():]).strip(" \t,.;:!?，。；：！？、")
            return TriggerMatch(label, m.group(0), text, rest or text, source, seat)
    return None


class TriggerGate:
    """Per-seat cooldown so one excited player cannot launch ten Debug Agents."""

    def __init__(self, cooldown_s: float = 120.0, clock: Callable[[], float] | None = None) -> None:
        import time

        self.cooldown_s = cooldown_s
        self.clock = clock or time.monotonic
        self._last: dict[Any, float] = {}

    def allow(self, key: Any = None) -> bool:
        now = self.clock()
        last = self._last.get(key)
        if last is not None and now - last < self.cooldown_s:
            return False
        self._last[key] = now
        return True


def parse_voice_stream(lines: Iterable[str], gate: TriggerGate | None = None) -> list[TriggerMatch]:
    """Scan a D114 text stream (JSONL ``{"seat","text","final"}`` or plain lines) for triggers.

    Only final segments count; partial ASR hypotheses are ignored.
    """
    out: list[TriggerMatch] = []
    for raw in lines:
        raw = raw.strip()
        if not raw:
            continue
        seat: Any = None
        text = raw
        if raw.startswith("{"):
            try:
                obj = json.loads(raw)
            except ValueError:
                obj = None
            if isinstance(obj, dict):
                if not obj.get("final", obj.get("is_final", True)):
                    continue
                text = str(obj.get("text") or obj.get("transcript") or "")
                seat = obj.get("seat")
        m = detect_trigger(text, "voice", seat)
        if m and (gate is None or gate.allow(seat)):
            out.append(m)
    return out


# --------------------------------------------------------------------------
# Fingerprints and role guard
# --------------------------------------------------------------------------

def empty_summary() -> dict[str, Any]:
    return {"schema": SCHEMA, "bundle_id": "none", "files": [], "lua_errors": [], "suspects": [], "skipped": [],
            "redactions": {}, "residual_findings": {}, "clean": True, "version": {}}


def compute_fingerprint(report_text: str, summary: Mapping[str, Any]) -> str:
    errs = list(summary.get("lua_errors") or [])
    if errs:
        top = max(errs, key=lambda e: (bool(e.get("locations")), e.get("count", 1)))
        files = sorted({s["path"] for s in (summary.get("suspects") or [])[:3]})
        basis = "err|" + str(top.get("signature", "")) + "|" + ",".join(files)
    else:
        basis = "text|" + re.sub(r"[\W_]+", " ", (report_text or "").lower()).strip()
    return FINGERPRINT_PREFIX + hashlib.sha1(basis.encode("utf-8")).hexdigest()[:12]


def assert_privileged_role(environ: Mapping[str, str] | None = None) -> str | None:
    """Return an error message when the caller is the pure-player AgentPlayer."""
    role = (environ if environ is not None else os.environ).get("H2T_AGENT_ROLE", "").strip().lower()
    if role in ("player", "agentplayer", "agent-player"):
        return "the pure-player AgentPlayer may only emit a debug request; the Debug Agent runs as a separate process"
    return None


# --------------------------------------------------------------------------
# Privileged tool table (injected into the solver context)
# --------------------------------------------------------------------------

PRIVILEGED_TOOLS: tuple[dict[str, str], ...] = (
    {"id": "bundle", "mode": "read", "command": "<context.bundle_summary> + bundle files",
     "purpose": "scrubbed flight-recorder bundle: view-status, authority status, Lua errors, suspects"},
    {"id": "capture", "mode": "read", "command": "python tools/debug_agent/cli.py capture --root <trio root> --json",
     "purpose": "re-capture a scrubbed bundle (never reads Saved Games)"},
    {"id": "h2t-status", "mode": "read", "command": ".\\tools\\h2t.ps1 status",
     "purpose": "authority status readback (seats, rooms, claims, hooks)"},
    {"id": "trio-status", "mode": "read", "command": ".\\tools\\trio\\trio.ps1 status",
     "purpose": "trio instance readback; never acquire or steal the Trio 1 lock"},
    {"id": "view-check", "mode": "diagnose", "command": ".\\tools\\h2t.ps1 view check <trace> <view-status.txt>",
     "purpose": "guest presentation vs trace consistency"},
    {"id": "serialcheck", "mode": "diagnose", "command": "python tools/research/serialcheck.py <trace> --dir <dir>",
     "purpose": "serialisability violations in runtime traces"},
    {"id": "trace", "mode": "diagnose", "command": "python tools/trace/trace.py ...",
     "purpose": "offline trace synthesis / inspection"},
    {"id": "source", "mode": "read", "command": "git grep / git log / git blame (inside the worktree)",
     "purpose": "read any repository source, history and docs"},
    {"id": "edit", "mode": "write", "command": "edit files inside <worktree> only",
     "purpose": "minimal fix + new regression test on autofix/<bug_id>"},
    {"id": "offline-tests", "mode": "test", "command": "python tests/all.py --tier offline",
     "purpose": "the gate the pipeline re-runs itself; run it early"},
)
FORBIDDEN_ACTIONS = (
    "read or write Saved Games", "acquire / steal the Trio 1 lock", "git push or gh calls (the pipeline does that)",
    "edit outside the worktree", "add game assets or binaries", "delete or weaken existing tests",
)


# --------------------------------------------------------------------------
# Solver interface
# --------------------------------------------------------------------------

@dataclass
class SolverContext:
    bug_id: str
    fingerprint: str
    report: str
    bundle_summary: dict[str, Any]
    worktree: Path
    repo_root: Path
    base_sha: str
    branch: str
    context_file: Path
    result_file: Path
    skill_path: Path = SKILL_PATH
    constraints: dict[str, Any] = field(default_factory=dict)


@dataclass
class SolverResult:
    status: str  # "patched" | "cannot_fix"
    summary: str = ""
    files: dict[str, str | None] = field(default_factory=dict)  # repo-relative path -> new text (None deletes)
    regression_command: list[str] | None = None
    repro_steps: list[str] = field(default_factory=list)
    notes: str = ""

    @classmethod
    def from_dict(cls, data: Mapping[str, Any]) -> "SolverResult":
        return cls(status=str(data.get("status", "cannot_fix")), summary=str(data.get("summary", "")),
                   files=dict(data.get("files") or {}), regression_command=data.get("regression_command"),
                   repro_steps=[str(s) for s in data.get("repro_steps") or []], notes=str(data.get("notes", "")))


class Solver(Protocol):
    name: str

    def solve(self, ctx: SolverContext) -> SolverResult: ...


class NullSolver:
    """Never fixes: every report becomes a structured Issue."""

    name = "none"

    def solve(self, ctx: SolverContext) -> SolverResult:
        return SolverResult("cannot_fix", notes="no solver configured (--solver none)")


class MockSolver:
    """Deterministic solver for tests: a fixed result, a dict, or a callable."""

    name = "mock"

    def __init__(self, result: SolverResult | Mapping[str, Any] | Callable[[SolverContext], SolverResult]) -> None:
        self._result = result
        self.calls: list[SolverContext] = []

    def solve(self, ctx: SolverContext) -> SolverResult:
        self.calls.append(ctx)
        r = self._result
        if callable(r) and not isinstance(r, SolverResult):
            return r(ctx)
        if isinstance(r, Mapping):
            return SolverResult.from_dict(r)
        return r


class CommandSolver:
    """Real CLI / agent adapter: run an external agent inside the worktree.

    Placeholders ``{context}``, ``{result}``, ``{worktree}``, ``{skill}`` in the command are replaced;
    the same paths are exported as ``H2T_DEBUG_CONTEXT`` / ``H2T_DEBUG_RESULT`` / ``H2T_DEBUG_WORKTREE`` /
    ``H2T_DEBUG_SKILL`` with ``H2T_AGENT_ROLE=debug``.  The agent edits files in its cwd (the worktree)
    and may write ``{"status","summary","regression_command","repro_steps"}`` JSON to ``{result}``.
    """

    name = "command"

    def __init__(self, command: Sequence[str], timeout: float = 1800.0) -> None:
        if not command:
            raise ValueError("CommandSolver needs a command")
        self.command = list(command)
        self.timeout = timeout

    def solve(self, ctx: SolverContext) -> SolverResult:
        subs = {"{context}": str(ctx.context_file), "{result}": str(ctx.result_file),
                "{worktree}": str(ctx.worktree), "{skill}": str(ctx.skill_path)}
        cmd = []
        for arg in self.command:
            for k, v in subs.items():
                arg = arg.replace(k, v)
            cmd.append(arg)
        env = dict(os.environ, H2T_DEBUG_CONTEXT=subs["{context}"], H2T_DEBUG_RESULT=subs["{result}"],
                   H2T_DEBUG_WORKTREE=subs["{worktree}"], H2T_DEBUG_SKILL=subs["{skill}"], H2T_AGENT_ROLE="debug")
        try:
            p = subprocess.run(cmd, cwd=str(ctx.worktree), capture_output=True, text=True, encoding="utf-8",
                               errors="replace", timeout=self.timeout, env=env)
        except (OSError, subprocess.TimeoutExpired) as exc:
            return SolverResult("cannot_fix", notes=f"solver command failed: {type(exc).__name__}")
        data: dict[str, Any] = {}
        if ctx.result_file.is_file():
            try:
                data = json.loads(ctx.result_file.read_text(encoding="utf-8"))
            except ValueError:
                data = {}
        status = str(data.get("status") or ("patched" if p.returncode == 0 else "cannot_fix"))
        return SolverResult(status, summary=str(data.get("summary") or (p.stdout or "").strip()[-800:]),
                            regression_command=data.get("regression_command"),
                            repro_steps=[str(s) for s in data.get("repro_steps") or []],
                            notes=f"solver exit {p.returncode}")


# --------------------------------------------------------------------------
# git / gh helpers
# --------------------------------------------------------------------------

class GitError(RuntimeError):
    pass


class GhError(RuntimeError):
    pass


def git(args: Sequence[str], cwd: Path | str, check: bool = True, timeout: float = 300,
        env_extra: Mapping[str, str] | None = None) -> subprocess.CompletedProcess:
    env = dict(os.environ, GIT_TERMINAL_PROMPT="0", **(env_extra or {}))
    p = subprocess.run(["git", *args], cwd=str(cwd), capture_output=True, text=True, encoding="utf-8",
                       errors="replace", timeout=timeout, env=env)
    if check and p.returncode != 0:
        raise GitError(f"git {' '.join(args[:3])} failed: {(p.stderr or p.stdout).strip()[-400:]}")
    return p


def _rmtree(path: Path | str) -> None:
    def _onexc(func: Callable[..., Any], p: str, *_: Any) -> None:
        try:
            os.chmod(p, stat.S_IWRITE)
            func(p)
        except OSError:
            pass

    if not os.path.exists(path):
        return
    if sys.version_info >= (3, 12):
        shutil.rmtree(path, onexc=_onexc)
    else:  # pragma: no cover
        shutil.rmtree(path, onerror=_onexc)


def resolve_gh(path: str | None = None) -> list[str]:
    """``--gh`` value or ``H2T_DEBUG_GH`` -> argv prefix (``*.py`` runs with this Python)."""
    path = path or os.environ.get("H2T_DEBUG_GH") or "gh"
    return [sys.executable, path] if path.lower().endswith(".py") else [path]


Runner = Callable[[list[str]], subprocess.CompletedProcess]


def _default_runner(cmd: list[str]) -> subprocess.CompletedProcess:
    return subprocess.run(cmd, capture_output=True, text=True, encoding="utf-8", errors="replace", timeout=180)


class GhClient:
    """Thin ``gh`` wrapper.  Every title / body is scrubbed and residual-checked before it leaves."""

    def __init__(self, gh_cmd: Sequence[str] | None = None, runner: Runner | None = None,
                 scrubber: Scrubber | None = None) -> None:
        self.gh_cmd = list(gh_cmd) if gh_cmd else resolve_gh()
        self.runner = runner or _default_runner
        self.scrubber = scrubber or Scrubber()
        self.calls: list[list[str]] = []

    def _run(self, args: list[str]) -> subprocess.CompletedProcess:
        cmd = self.gh_cmd + args
        self.calls.append(args)
        try:
            p = self.runner(cmd)
        except (OSError, subprocess.SubprocessError) as exc:
            raise GhError(f"gh {' '.join(args[:2])} could not run: {type(exc).__name__}") from exc
        if p.returncode != 0:
            raise GhError(f"gh {' '.join(args[:2])} exit {p.returncode}: {(p.stderr or '').strip()[-300:]}")
        return p

    def safe(self, text: str) -> str:
        clean = self.scrubber.scrub_text(text)
        left = self.scrubber.findings(clean)
        if left:
            raise GhError(f"refusing to publish: residual findings {left}")
        return clean

    def available(self) -> bool:
        """``gh`` installed and logged in (``gh auth status`` exit 0).  No account -> offline export."""
        try:
            self._run(["auth", "status"])
            return True
        except GhError:
            return False

    @staticmethod
    def search_args(kind: str, repo: str, fingerprint: str, state: str) -> list[str]:
        return [kind, "list", "--repo", repo, "--state", state, "--search", f"\"{fingerprint}\" in:body",
                "--json", "number,title,url,state,body", "--limit", "30"]

    def search(self, kind: str, repo: str, fingerprint: str, state: str) -> list[dict[str, Any]]:
        p = self._run(self.search_args(kind, repo, fingerprint, state))
        try:
            items = json.loads(p.stdout or "[]")
        except ValueError as exc:
            raise GhError(f"gh {kind} list returned non-JSON") from exc
        return [i for i in items if fingerprint in f"{i.get('title', '')}\n{i.get('body', '')}"]

    @staticmethod
    def pr_args(repo: str, head: str, base: str | None, title: str, body_file: str) -> list[str]:
        args = ["pr", "create", "--draft", "--repo", repo, "--head", head, "--title", title, "--body-file", body_file]
        return args + (["--base", base] if base else [])

    @staticmethod
    def issue_args(repo: str, title: str, body_file: str, labels: Sequence[str] = ()) -> list[str]:
        args = ["issue", "create", "--repo", repo, "--title", title, "--body-file", body_file]
        for label in labels:
            args += ["--label", label]
        return args

    def _with_body(self, body: str, build: Callable[[str], list[str]]) -> str:
        tmp = tempfile.mkdtemp(prefix="h2t-gh-body-")
        try:
            path = os.path.join(tmp, "body.md")
            with open(path, "w", encoding="utf-8", newline="\n") as fh:
                fh.write(body)
            p = self._run(build(path))
        finally:
            _rmtree(tmp)
        out = (p.stdout or "").strip().splitlines()
        return out[-1].strip() if out else ""

    def create_pr(self, repo: str, head: str, base: str | None, title: str, body: str) -> str:
        title, body = self.safe(title), self.safe(body)
        return self._with_body(body, lambda f: self.pr_args(repo, head, base, title, f))

    def create_issue(self, repo: str, title: str, body: str, labels: Sequence[str] = ()) -> str:
        title, body = self.safe(title), self.safe(body)
        return self._with_body(body, lambda f: self.issue_args(repo, title, f, labels))


# --------------------------------------------------------------------------
# Ledger (local anti-spam memory)
# --------------------------------------------------------------------------

def default_state_dir() -> Path:
    env = os.environ.get("H2T_DEBUG_STATE")
    if env:
        return Path(env)
    base = os.environ.get("LOCALAPPDATA")
    return Path(base, "Hades2Together", "debug-agent") if base else Path.home() / ".h2t-debug-agent"


class Ledger:
    def __init__(self, state_dir: Path | str) -> None:
        self.path = Path(state_dir) / "submissions.jsonl"

    def entries(self) -> list[dict[str, Any]]:
        if not self.path.is_file():
            return []
        out = []
        for line in self.path.read_text(encoding="utf-8").splitlines():
            try:
                out.append(json.loads(line))
            except ValueError:
                continue
        return out

    def find(self, fingerprint: str, since: float) -> dict[str, Any] | None:
        for e in reversed(self.entries()):
            if e.get("fingerprint") == fingerprint and e.get("ts", 0) >= since:
                return e
        return None

    def count_since(self, since: float) -> int:
        return sum(1 for e in self.entries() if e.get("ts", 0) >= since)

    def record(self, entry: Mapping[str, Any]) -> None:
        self.path.parent.mkdir(parents=True, exist_ok=True)
        with open(self.path, "a", encoding="utf-8", newline="\n") as fh:
            fh.write(json.dumps(dict(entry), ensure_ascii=False, sort_keys=True) + "\n")
            fh.flush()
            os.fsync(fh.fileno())


# --------------------------------------------------------------------------
# Config, results, state machine
# --------------------------------------------------------------------------

@dataclass
class PipelineConfig:
    repo_root: Path = REPO_ROOT
    base_ref: str = "HEAD"
    upstream_repo: str = DEFAULT_UPSTREAM
    fork_owner: str | None = None
    push_remote: str = "origin"
    pr_base: str | None = None
    issue_labels: tuple[str, ...] = ()
    gate_commands: tuple[tuple[str, ...], ...] = DEFAULT_GATES
    gate_timeout: float = 1800.0
    max_changed_files: int = 8
    max_changed_lines: int = 400
    require_red: bool = True
    dry_run: bool = False
    profile: str = "player"
    mode: str = "ask"  # ask | issue_only | autofix_pr : may the expensive solver run?
    upload: str = "ask"  # ask | yes | no : may anything be sent to GitHub?
    commit_identity: str = "anonymous"  # anonymous | repo : author of autofix commits / patches
    export_dir: Path | None = None
    state_dir: Path | None = None
    work_root: Path | None = None
    dedupe_window_s: float = 24 * 3600.0
    max_submissions_per_hour: int = 3
    git_name: str | None = None
    git_email: str | None = None
    test_prefixes: tuple[str, ...] = ("tests/",)

    @classmethod
    def for_profile(cls, profile: str = "player", **overrides: Any) -> "PipelineConfig":
        if profile not in PROFILES:
            raise ValueError(f"unknown profile {profile!r} (player | developer)")
        values: dict[str, Any] = dict(PROFILES[profile], profile=profile)
        values.update({k: v for k, v in overrides.items() if v is not None})
        return cls(**values)

    def __post_init__(self) -> None:
        mode = normalize_choice(self.mode, MODES)
        upload = normalize_choice(self.upload, UPLOADS)
        if mode is None or upload is None or self.commit_identity not in ("anonymous", "repo"):
            raise ValueError(f"bad mode/upload/commit_identity: {self.mode!r} {self.upload!r} {self.commit_identity!r}")
        self.mode, self.upload = mode, upload

    @property
    def state(self) -> Path:
        return Path(self.state_dir) if self.state_dir else default_state_dir()

    @property
    def exports(self) -> Path:
        return Path(self.export_dir) if self.export_dir else self.state / "exports"


class Prompter(Protocol):
    """The two questions a player is asked.  ``None`` = no answer (non-interactive) -> pending state."""

    def choose_mode(self, info: Mapping[str, Any]) -> str | None: ...

    def confirm_upload(self, kind: str, title: str, body: str, plan: list[list[str]]) -> bool | None: ...


class StaticPrompter:
    """Pre-answered prompter (launcher dialogs, scripts, tests); records what it was shown."""

    def __init__(self, mode: str | None = None, upload: bool | None = None) -> None:
        self.mode = mode
        self.upload = upload
        self.mode_questions: list[dict[str, Any]] = []
        self.upload_questions: list[dict[str, Any]] = []

    def choose_mode(self, info: Mapping[str, Any]) -> str | None:
        self.mode_questions.append(dict(info))
        return self.mode

    def confirm_upload(self, kind: str, title: str, body: str, plan: list[list[str]]) -> bool | None:
        self.upload_questions.append({"kind": kind, "title": title, "body": body, "plan": plan})
        return self.upload


class State:
    RECEIVED = "received"
    CAPTURED = "captured"
    DEDUPED = "deduped"
    SOLVING = "solving"
    PATCHED = "patched"
    UNFIXABLE = "unfixable"
    GATING = "gating"
    GATE_PASSED = "gate_passed"
    GATE_FAILED = "gate_failed"
    SUBMITTING_PR = "submitting_pr"
    SUBMITTING_ISSUE = "submitting_issue"
    PR_SUBMITTED = "pr_submitted"
    ISSUE_SUBMITTED = "issue_submitted"
    DUPLICATE = "duplicate"
    AWAITING_CONFIRMATION = "awaiting_confirmation"
    AWAITING_MODE = "awaiting_mode"
    EXPORTED = "exported"
    DRY_RUN = "dry_run"
    REFUSED = "refused"
    RATE_LIMITED = "rate_limited"
    ERROR = "error"


_S = State
TRANSITIONS: dict[str, frozenset[str]] = {
    _S.RECEIVED: frozenset({_S.CAPTURED, _S.REFUSED, _S.ERROR}),
    _S.CAPTURED: frozenset({_S.DEDUPED, _S.DUPLICATE, _S.RATE_LIMITED, _S.ERROR}),
    _S.DEDUPED: frozenset({_S.SOLVING, _S.SUBMITTING_ISSUE, _S.AWAITING_MODE, _S.ERROR}),
    _S.SOLVING: frozenset({_S.PATCHED, _S.UNFIXABLE, _S.ERROR}),
    _S.PATCHED: frozenset({_S.GATING, _S.ERROR}),
    _S.GATING: frozenset({_S.GATE_PASSED, _S.GATE_FAILED, _S.ERROR}),
    _S.GATE_PASSED: frozenset({_S.SUBMITTING_PR, _S.REFUSED, _S.ERROR}),
    _S.GATE_FAILED: frozenset({_S.SUBMITTING_ISSUE, _S.ERROR}),
    _S.UNFIXABLE: frozenset({_S.SUBMITTING_ISSUE, _S.ERROR}),
    _S.SUBMITTING_PR: frozenset({_S.PR_SUBMITTED, _S.DUPLICATE, _S.AWAITING_CONFIRMATION, _S.DRY_RUN,
                                 _S.RATE_LIMITED, _S.EXPORTED, _S.ERROR}),
    _S.SUBMITTING_ISSUE: frozenset({_S.ISSUE_SUBMITTED, _S.DUPLICATE, _S.AWAITING_CONFIRMATION, _S.DRY_RUN,
                                    _S.RATE_LIMITED, _S.EXPORTED, _S.ERROR}),
}
TERMINAL = frozenset({_S.PR_SUBMITTED, _S.ISSUE_SUBMITTED, _S.DUPLICATE, _S.AWAITING_CONFIRMATION, _S.DRY_RUN,
                      _S.REFUSED, _S.RATE_LIMITED, _S.ERROR, _S.AWAITING_MODE, _S.EXPORTED})


class TransitionError(RuntimeError):
    pass


@dataclass
class TriageResult:
    state: str = _S.RECEIVED
    outcome: str = ""
    exit_code: int = EXIT_ERROR
    message: str = ""
    bug_id: str = ""
    fingerprint: str = ""
    branch: str = ""
    pr_url: str = ""
    issue_url: str = ""
    duplicate_of: str = ""
    related_issue: str = ""
    title: str = ""
    body: str = ""
    dry_run: bool = False
    profile: str = ""
    mode: str = ""
    upload: str = ""
    offline: bool = False
    export_path: str = ""
    plan: list[list[str]] = field(default_factory=list)
    history: list[dict[str, str]] = field(default_factory=list)
    gate: dict[str, Any] | None = None
    solver: dict[str, Any] | None = None
    saved: dict[str, str] = field(default_factory=dict)

    def to_dict(self) -> dict[str, Any]:
        return asdict(self)


@dataclass
class GateCheck:
    name: str
    ok: bool
    detail: str = ""
    returncode: int | None = None
    output: str = ""


@dataclass
class GateReport:
    bug_id: str
    fingerprint: str
    branch: str
    base_sha: str
    head_sha: str = ""
    passed: bool = False
    checks: list[GateCheck] = field(default_factory=list)
    changes: list[dict[str, Any]] = field(default_factory=list)
    diff_excerpt: str = ""
    regression_command: list[str] | None = None
    title: str = ""
    body: str = ""
    related_issue: str = ""
    bundle_summary: dict[str, Any] = field(default_factory=dict)

    def to_dict(self) -> dict[str, Any]:
        d = asdict(self)
        d["schema"] = "h2t-debug-gate-v1"
        return d

    @classmethod
    def from_dict(cls, d: Mapping[str, Any]) -> "GateReport":
        checks = [GateCheck(**c) for c in d.get("checks", [])]
        keys = {k: d[k] for k in ("bug_id", "fingerprint", "branch", "base_sha", "head_sha", "passed", "changes",
                                  "diff_excerpt", "regression_command", "title", "body", "related_issue",
                                  "bundle_summary") if k in d}
        return cls(checks=checks, **keys)

    def failed(self) -> list[GateCheck]:
        return [c for c in self.checks if not c.ok]


class _Machine:
    def __init__(self, result: TriageResult, clock: Callable[[], _dt.datetime], start: str = _S.RECEIVED) -> None:
        self.r = result
        self.clock = clock
        self.r.state = start
        self._log(start, "start")

    def _log(self, state: str, detail: str) -> None:
        self.r.history.append({"state": state, "detail": detail[:300],
                               "at": self.clock().strftime("%Y-%m-%dT%H:%M:%SZ")})

    def go(self, state: str, detail: str = "") -> None:
        if state not in TRANSITIONS.get(self.r.state, frozenset()):
            raise TransitionError(f"illegal transition {self.r.state} -> {state}")
        self.r.state = state
        self._log(state, detail)

    def finish(self, state: str, outcome: str, message: str = "") -> TriageResult:
        if self.r.state != state:
            if state == _S.ERROR or state in TRANSITIONS.get(self.r.state, frozenset()):
                self.r.state = state
                self._log(state, message or outcome)
            else:
                raise TransitionError(f"illegal transition {self.r.state} -> {state}")
        self.r.outcome = outcome
        self.r.exit_code = OUTCOME_EXIT[outcome]
        self.r.message = message
        return self.r


# --------------------------------------------------------------------------
# Change set / policy
# --------------------------------------------------------------------------

ASSET_EXTS = frozenset({".pkg", ".sjson", ".map_text", ".bik", ".bk2", ".fsb", ".bank", ".wav", ".ogg", ".mp3",
                        ".png", ".dds", ".jpg", ".jpeg", ".tga", ".gr2", ".exe", ".dll", ".pdb", ".zip", ".7z"})
DENY_PREFIXES = (".git/", ".github/")


@dataclass
class Change:
    status: str
    path: str
    added: int = 0
    deleted: int = 0
    binary: bool = False


def staged_changes(worktree: Path) -> list[Change]:
    git(["add", "-A"], worktree)
    ns = git(["diff", "--cached", "--no-renames", "--name-status", "-z"], worktree).stdout.split("\0")
    changes: dict[str, Change] = {}
    i = 0
    while i + 1 < len(ns):
        st, path = ns[i], ns[i + 1]
        if not st:
            break
        changes[path] = Change(st[0], path)
        i += 2
    for rec in git(["diff", "--cached", "--no-renames", "--numstat", "-z"], worktree).stdout.split("\0"):
        parts = rec.split("\t", 2)
        if len(parts) == 3 and parts[2] in changes:
            c = changes[parts[2]]
            if parts[0] == "-":
                c.binary = True
            else:
                c.added, c.deleted = int(parts[0]), int(parts[1])
    return list(changes.values())


def is_test_path(path: str, prefixes: Sequence[str]) -> bool:
    return any(path.startswith(p) for p in prefixes)


def is_regression_test(path: str, prefixes: Sequence[str]) -> bool:
    name = path.rsplit("/", 1)[-1]
    return is_test_path(path, prefixes) and bool(re.fullmatch(r"(test_[\w\-]+\.py|[\w\-]+_test\.py|[\w\-]+\.lua)", name))


def check_policy(changes: Sequence[Change], cfg: PipelineConfig) -> list[GateCheck]:
    checks = [GateCheck("non_empty", bool(changes), f"{len(changes)} file(s) changed")]
    bad = [c.path for c in changes if c.path.startswith(DENY_PREFIXES) or c.path.startswith("/") or ".." in c.path.split("/")]
    checks.append(GateCheck("allowed_paths", not bad, "denied: " + ", ".join(bad) if bad else "ok"))
    assets = [c.path for c in changes if c.binary or Path(c.path).suffix.lower() in ASSET_EXTS]
    checks.append(GateCheck("no_assets_or_binaries", not assets, "refused: " + ", ".join(assets) if assets else "ok"))
    new_tests = [c.path for c in changes if c.status == "A" and is_regression_test(c.path, cfg.test_prefixes)]
    checks.append(GateCheck("regression_test_added", bool(new_tests),
                            ", ".join(new_tests) if new_tests else "a new regression test file under tests/ is required"))
    fixes = [c.path for c in changes if not is_test_path(c.path, cfg.test_prefixes)]
    checks.append(GateCheck("has_fix", bool(fixes), ", ".join(fixes) if fixes else "no non-test change"))
    removed = [c.path for c in changes if c.status == "D" and is_test_path(c.path, cfg.test_prefixes)]
    checks.append(GateCheck("no_test_deletion", not removed, "deleted: " + ", ".join(removed) if removed else "ok"))
    lines = sum(c.added + c.deleted for c in changes)
    ok = len(changes) <= cfg.max_changed_files and lines <= cfg.max_changed_lines
    checks.append(GateCheck("minimal_patch", ok, f"{len(changes)}/{cfg.max_changed_files} files, "
                                                 f"{lines}/{cfg.max_changed_lines} lines"))
    return checks


# --------------------------------------------------------------------------
# Pipeline
# --------------------------------------------------------------------------

def _utcnow() -> _dt.datetime:
    return _dt.datetime.now(_dt.timezone.utc)


def _short(text: str, n: int = 72) -> str:
    text = re.sub(r"\s+", " ", text or "").strip()
    return text if len(text) <= n else text[: n - 1] + "…"


class DebugTriagePipeline:
    """Report -> scrubbed bundle -> [mode gate] -> solver in an isolated worktree -> gate -> [upload gate]
    -> Draft PR / Issue, or an anonymous offline package when there is no gh account or the player says no."""

    def __init__(self, config: PipelineConfig, solver: Solver | None = None, gh: GhClient | None = None,
                 scrubber: Scrubber | None = None, clock: Callable[[], _dt.datetime] | None = None,
                 prompter: Prompter | None = None, environ: Mapping[str, str] | None = None) -> None:
        self.cfg = config
        self.solver = solver or NullSolver()
        self.scrubber = scrubber or Scrubber()
        self.gh = gh or GhClient(scrubber=self.scrubber)
        self.clock = clock or _utcnow
        self.prompter = prompter
        self.environ = environ
        self.ledger = Ledger(config.state)

    def _new_result(self, **kw: Any) -> TriageResult:
        return TriageResult(dry_run=self.cfg.dry_run, profile=self.cfg.profile, mode=self.cfg.mode,
                            upload=self.cfg.upload, **kw)

    # -- public entry points ---------------------------------------------
    def run(self, report_text: str, bundle_summary: Mapping[str, Any] | None = None, source: str = "voice",
            seat: Any = None) -> TriageResult:
        r = self._new_result()
        m = _Machine(r, self.clock)
        why = assert_privileged_role(self.environ)
        if why:
            return m.finish(_S.REFUSED, "forbidden_role", why)
        summary = dict(bundle_summary or empty_summary())
        report = self.scrubber.scrub_text(report_text or "")
        left = self.scrubber.findings(json.dumps(summary, ensure_ascii=False))
        if not summary.get("clean", True) or summary.get("residual_findings") or left:
            return m.finish(_S.REFUSED, "unsafe", f"bundle is not clean: {left or summary.get('residual_findings')}")
        r.fingerprint = compute_fingerprint(report, summary)
        r.bug_id = f"{self.clock().strftime('%Y%m%d')}-{r.fingerprint[len(FINGERPRINT_PREFIX):][:8]}"
        r.branch = f"autofix/{r.bug_id}"
        m.go(_S.CAPTURED, f"source={source} seat={seat} bundle={summary.get('bundle_id')} fp={r.fingerprint}")

        existing_issue = ""
        try:
            if self.cfg.dry_run:
                r.plan.append(self.gh.gh_cmd + GhClient.search_args("pr", self.cfg.upstream_repo, r.fingerprint, "all"))
                r.plan.append(self.gh.gh_cmd + GhClient.search_args("issue", self.cfg.upstream_repo, r.fingerprint, "open"))
            elif self._online(r):
                stop = self._local_spam_check(m, r)
                if stop:
                    return stop
                prs = self.gh.search("pr", self.cfg.upstream_repo, r.fingerprint, "all")
                if prs:
                    r.duplicate_of = str(prs[0].get("url", ""))
                    return m.finish(_S.DUPLICATE, "duplicate", f"PR already exists: {r.duplicate_of}")
                issues = self.gh.search("issue", self.cfg.upstream_repo, r.fingerprint, "open")
                if issues:
                    existing_issue = str(issues[0].get("number") or issues[0].get("url", ""))
                    r.related_issue = existing_issue
        except GhError as exc:
            return m.finish(_S.ERROR, "error", f"duplicate search failed, refusing to continue: {exc}")
        m.go(_S.DEDUPED, f"related_issue={existing_issue or '-'} offline={r.offline}")

        try:
            mode = self._decide_mode(r, report, summary)
            if mode is None:
                return self._await_mode(m, r, report, summary)
            r.mode = mode
            if mode == "issue_only":
                note = SolverResult("cannot_fix", notes="issue-only mode: the player chose not to spend tokens on an "
                                                        "automatic fix")
                r.solver = {"name": "skipped", "status": "issue_only", "summary": "", "notes": note.notes}
                title, body = self._issue_text(r, report, summary, None, note)
                return self._submit_issue(m, r, title, body, existing_issue, summary=summary)
            return self._solve_and_submit(m, r, report, summary, source, seat, existing_issue)
        except (GitError, GhError, OSError, subprocess.SubprocessError, TransitionError) as exc:
            return m.finish(_S.ERROR, "error", f"{type(exc).__name__}: {self.scrubber.scrub_text(str(exc))}")

    def submit_gated_pr(self, gate: GateReport) -> TriageResult:
        """Submit (or, with ``upload=no`` / no gh account, export) a branch that passed :meth:`run`'s gate."""
        r = self._new_result(bug_id=gate.bug_id, fingerprint=gate.fingerprint, branch=gate.branch,
                             gate=gate.to_dict(), title=gate.title, body=gate.body, related_issue=gate.related_issue)
        r.mode = "autofix_pr"
        m = _Machine(r, self.clock, start=_S.GATE_PASSED)
        why = assert_privileged_role(self.environ)
        if why:
            return m.finish(_S.REFUSED, "forbidden_role", why)
        if not gate.passed or gate.failed():
            return m.finish(_S.REFUSED, "unsafe", "gate report did not pass; refusing to publish or export it")
        tip = git(["rev-parse", "--verify", f"refs/heads/{gate.branch}"], self.cfg.repo_root, check=False).stdout.strip()
        if not tip or tip != gate.head_sha:
            return m.finish(_S.REFUSED, "unsafe", "branch tip differs from the gated commit; re-run triage")
        try:
            if not self.cfg.dry_run:
                self._online(r)
            return self._submit_pr(m, r, gate, keep_branch_box=[True], spam_check=True)
        except (GitError, GhError, OSError, subprocess.SubprocessError, TransitionError) as exc:
            return m.finish(_S.ERROR, "error", f"{type(exc).__name__}: {self.scrubber.scrub_text(str(exc))}")

    def submit_issue(self, title: str, body: str, fingerprint: str | None = None,
                     summary: Mapping[str, Any] | None = None) -> TriageResult:
        """Submit a structured Issue directly (``cli submit-issue``; ``export-report`` with ``upload=no``)."""
        fp = fingerprint or compute_fingerprint(title + "\n" + body, summary or empty_summary())
        r = self._new_result(fingerprint=fp,
                             bug_id=f"{self.clock().strftime('%Y%m%d')}-{fp[len(FINGERPRINT_PREFIX):][:8]}")
        r.mode = "issue_only"
        m = _Machine(r, self.clock, start=_S.UNFIXABLE)
        why = assert_privileged_role(self.environ)
        if why:
            return m.finish(_S.REFUSED, "forbidden_role", why)
        if fp not in body:
            body = body.rstrip() + "\n\n" + _marker(fp, r.bug_id)
        try:
            if not self.cfg.dry_run:
                self._online(r)
            return self._submit_issue(m, r, title, body, existing_issue="", spam_check=True,
                                      summary=dict(summary or empty_summary()))
        except (GhError, OSError, subprocess.SubprocessError, TransitionError, ValueError) as exc:
            return m.finish(_S.ERROR, "error", f"{type(exc).__name__}: {self.scrubber.scrub_text(str(exc))}")

    # -- gates ---------------------------------------------------------------
    def _online(self, r: TriageResult) -> bool:
        """Remote work allowed and possible?  ``upload=no`` never touches gh; no gh account -> offline."""
        if self.cfg.upload == "no":
            return False
        if not self.gh.available():
            r.offline = True
            return False
        return True

    def _decide_mode(self, r: TriageResult, report: str, summary: Mapping[str, Any]) -> str | None:
        """``issue_only`` / ``autofix_pr``; ``None`` while the player has not authorised token spending."""
        if self.cfg.mode != "ask":
            return self.cfg.mode
        if self.prompter is None:
            return None
        info = {"bug_id": r.bug_id, "fingerprint": r.fingerprint, "report": report,
                "summary_markdown": summary_markdown(summary), "options": dict(MODE_OPTIONS),
                "limits": {"max_changed_files": self.cfg.max_changed_files,
                           "max_changed_lines": self.cfg.max_changed_lines}}
        return normalize_choice(self.prompter.choose_mode(info), ("issue_only", "autofix_pr"))

    def _await_mode(self, m: _Machine, r: TriageResult, report: str, summary: Mapping[str, Any]) -> TriageResult:
        options = "; ".join(f"{k.replace('_', '-')}: {v}" for k, v in MODE_OPTIONS.items())
        if not self.cfg.dry_run:
            self._save(r, "bundle", summary)
            self._save(r, "request", {"report": report, "fingerprint": r.fingerprint, "bug_id": r.bug_id,
                                      "options": MODE_OPTIONS, "bundle": r.saved["bundle"]})
        hint = (f" Re-run with --mode issue-only or --mode autofix-pr --bundle {r.saved['bundle']}"
                if r.saved.get("bundle") else " Re-run with --mode issue-only or --mode autofix-pr")
        return m.finish(_S.AWAITING_MODE, "awaiting_mode",
                        f"no fix attempted: choose how much to spend. {options}.{hint}")

    def _upload_answer(self, kind: str, r: TriageResult, plan: list[list[str]]) -> bool | None:
        if self.cfg.upload == "yes":
            return True
        if self.cfg.upload == "no":
            return False
        if self.prompter is None:
            return None
        return self.prompter.confirm_upload(kind, r.title, r.body, plan)

    # -- internals ---------------------------------------------------------
    def _local_spam_check(self, m: _Machine, r: TriageResult) -> TriageResult | None:
        now = self.clock().timestamp()
        hit = self.ledger.find(r.fingerprint, now - self.cfg.dedupe_window_s)
        if hit:
            r.duplicate_of = str(hit.get("url", ""))
            return m.finish(_S.DUPLICATE, "duplicate", f"already submitted from this machine: {r.duplicate_of}")
        if self.ledger.count_since(now - 3600) >= self.cfg.max_submissions_per_hour:
            return m.finish(_S.RATE_LIMITED, "rate_limited",
                            f"more than {self.cfg.max_submissions_per_hour} submissions in the last hour")
        return None

    def _solve_and_submit(self, m: _Machine, r: TriageResult, report: str, summary: dict[str, Any], source: str,
                          seat: Any, existing_issue: str) -> TriageResult:
        cfg = self.cfg
        repo = Path(cfg.repo_root)
        base_sha = git(["rev-parse", "--verify", f"{cfg.base_ref}^{{commit}}"], repo).stdout.strip()
        if git(["rev-parse", "--verify", f"refs/heads/{r.branch}"], repo, check=False).returncode == 0:
            return m.finish(_S.ERROR, "error", f"local branch {r.branch} already exists (previous attempt?)")
        work_root = Path(cfg.work_root) if cfg.work_root else None
        if work_root:
            work_root.mkdir(parents=True, exist_ok=True)
        scratch = Path(tempfile.mkdtemp(prefix="h2t-debug-", dir=str(work_root) if work_root else None))
        wt = scratch / "wt"
        keep_branch = [False]
        before = git(["status", "--porcelain", "--untracked-files=all"], repo).stdout
        m.go(_S.SOLVING, f"worktree on {r.branch} from {base_sha[:12]} solver={getattr(self.solver, 'name', '?')}")
        try:
            git(["worktree", "add", "-b", r.branch, str(wt), base_sha], repo)
            ctx = SolverContext(r.bug_id, r.fingerprint, report, summary, wt, repo, base_sha, r.branch,
                                scratch / "context.json", scratch / "result.json",
                                constraints={"max_changed_files": cfg.max_changed_files,
                                             "max_changed_lines": cfg.max_changed_lines,
                                             "must_add_regression_test": True, "forbidden": list(FORBIDDEN_ACTIONS)})
            ctx.context_file.write_text(json.dumps({
                "schema": "h2t-debug-context-v1", "role": "debug-agent", "bug_id": r.bug_id,
                "fingerprint": r.fingerprint, "source": source, "seat": seat, "report": report,
                "bundle_summary": summary, "worktree": str(wt), "base_sha": base_sha, "branch": r.branch,
                "skill": str(SKILL_PATH), "privileged_tools": list(PRIVILEGED_TOOLS), "constraints": ctx.constraints,
            }, ensure_ascii=False, indent=2), encoding="utf-8")
            try:
                result = self.solver.solve(ctx)
            except Exception as exc:  # noqa: BLE001 - a broken solver degrades to an Issue
                result = SolverResult("cannot_fix", notes=f"solver raised {type(exc).__name__}: {exc}")
            r.solver = {"name": getattr(self.solver, "name", "?"), "status": result.status,
                        "summary": self.scrubber.scrub_text(result.summary),
                        "notes": self.scrubber.scrub_text(result.notes)}
            after = git(["status", "--porcelain", "--untracked-files=all"], repo).stdout
            if after != before:
                result = SolverResult("cannot_fix", notes="solver modified the main checkout; refused")
                r.solver["status"] = "refused"
            if result.status != "patched":
                m.go(_S.UNFIXABLE, result.notes or "solver could not fix")
                title, body = self._issue_text(r, report, summary, None, result)
                return self._submit_issue(m, r, title, body, existing_issue, summary=summary)
            self._apply(wt, result.files)
            m.go(_S.PATCHED, f"{len(result.files)} file(s) from solver")
            m.go(_S.GATING)
            gate = self._gate(wt, r, base_sha, result)
            gate.related_issue = existing_issue
            gate.bundle_summary = summary
            r.gate = gate.to_dict()
            if not gate.passed:
                m.go(_S.GATE_FAILED, "; ".join(f"{c.name}: {c.detail}" for c in gate.failed())[:300])
                title, body = self._issue_text(r, report, summary, gate, result)
                return self._submit_issue(m, r, title, body, existing_issue, summary=summary)
            m.go(_S.GATE_PASSED, f"head {gate.head_sha[:12]}")
            gate.title, gate.body = self._pr_text(r, report, summary, gate, result, existing_issue)
            r.gate = gate.to_dict()
            return self._submit_pr(m, r, gate, keep_branch)
        finally:
            git(["worktree", "remove", "--force", str(wt)], repo, check=False)
            _rmtree(scratch)
            git(["worktree", "prune"], repo, check=False)
            if not keep_branch[0]:
                git(["branch", "-D", r.branch], repo, check=False)

    @staticmethod
    def _apply(wt: Path, files: Mapping[str, str | None]) -> None:
        root = wt.resolve()
        for rel, text in files.items():
            rel_posix = rel.replace("\\", "/")
            target = (wt / rel_posix).resolve()
            if os.path.isabs(rel) or ".." in rel_posix.split("/") or root not in target.parents:
                raise GitError(f"solver path escapes the worktree: {rel}")
            if text is None:
                if target.exists():
                    target.unlink()
                continue
            target.parent.mkdir(parents=True, exist_ok=True)
            with open(target, "w", encoding="utf-8", newline="\n") as fh:
                fh.write(text)

    def _run_cmd(self, cmd: Sequence[str], cwd: Path) -> tuple[int, str]:
        argv = [a.replace("{py}", sys.executable).replace("{worktree}", str(cwd)) for a in cmd]
        env = dict(os.environ, H2T_AGENT_ROLE="debug", PYTHONDONTWRITEBYTECODE="1", PYTHONIOENCODING="utf-8")
        try:
            p = subprocess.run(argv, cwd=str(cwd), capture_output=True, text=True, encoding="utf-8",
                               errors="replace", timeout=self.cfg.gate_timeout, env=env)
        except subprocess.TimeoutExpired:
            return 124, f"timeout after {self.cfg.gate_timeout:.0f}s"
        except OSError as exc:
            return 127, f"cannot run: {exc}"
        return p.returncode, self.scrubber.scrub_text(((p.stdout or "") + (p.stderr or ""))[-2000:])

    def _gate(self, wt: Path, r: TriageResult, base_sha: str, result: SolverResult) -> GateReport:
        cfg = self.cfg
        gate = GateReport(r.bug_id, r.fingerprint, r.branch, base_sha)
        changes = staged_changes(wt)
        gate.changes = [asdict(c) for c in changes]
        gate.checks += check_policy(changes, cfg)
        diff = git(["diff", "--cached", "--no-renames"], wt).stdout
        added = "\n".join(ln[1:] for ln in diff.splitlines() if ln.startswith("+") and not ln.startswith("+++"))
        found = self.scrubber.findings(added)
        gate.checks.append(GateCheck("diff_secrets", not found, f"findings {found}" if found else "ok"))
        gate.diff_excerpt = self.scrubber.scrub_text(diff[:6000])
        if gate.failed():
            return gate
        tests = [c.path for c in changes if c.status == "A" and is_regression_test(c.path, cfg.test_prefixes)]
        reg = [str(a) for a in result.regression_command] if result.regression_command else None
        if reg is None:
            py_tests = [t for t in tests if t.endswith(".py")]
            reg = ["{py}", "-m", "unittest", *py_tests] if py_tests else None
        gate.regression_command = reg
        if reg is None:
            gate.checks.append(GateCheck("regression_command", False, "no runnable regression command"))
            return gate
        name, email, env = self._identity()
        git(["-c", f"user.name={name}", "-c", f"user.email={email}", "commit", "-q", "--no-verify", "-m",
             f"fix(autofix): {_short(result.summary or r.bug_id, 60)}\n\nBug-Id: {r.bug_id}\n"
             f"Fingerprint: {r.fingerprint}\nGenerated-By: H2T Debug Agent (D121)"], wt, env_extra=env)
        gate.head_sha = git(["rev-parse", "HEAD"], wt).stdout.strip()
        if cfg.require_red:
            for c in changes:
                if is_test_path(c.path, cfg.test_prefixes):
                    continue
                if c.status == "A":
                    (wt / c.path).unlink(missing_ok=True)
                else:
                    git(["checkout", base_sha, "--", c.path], wt)
            rc, out = self._run_cmd(reg, wt)
            gate.checks.append(GateCheck("red_without_fix", rc != 0,
                                         "regression test fails on the unfixed code" if rc != 0 else
                                         "regression test passes without the fix: it does not reproduce the bug",
                                         rc, out[-800:]))
            git(["reset", "-q", "--hard", "HEAD"], wt)
            git(["clean", "-q", "-fd"], wt)
            if rc == 0:
                return gate
        rc, out = self._run_cmd(reg, wt)
        gate.checks.append(GateCheck("green_with_fix", rc == 0, "regression test passes with the fix" if rc == 0
                                     else "regression test fails with the fix", rc, out[-800:]))
        if rc != 0:
            return gate
        for cmd in cfg.gate_commands:
            rc, out = self._run_cmd(cmd, wt)
            gate.checks.append(GateCheck("gate: " + " ".join(cmd)[:80], rc == 0, "exit 0" if rc == 0 else f"exit {rc}",
                                         rc, out[-800:]))
            if rc != 0:
                return gate
        git(["clean", "-q", "-fd"], wt)
        gate.passed = not gate.failed()
        return gate

    def _identity(self) -> tuple[str, str, dict[str, str]]:
        """Commit author.  Anonymous (player default) also pins a UTC date so no time zone leaks."""
        if self.cfg.git_name and self.cfg.git_email:
            return self.cfg.git_name, self.cfg.git_email, {}
        if self.cfg.commit_identity == "anonymous":
            date = self.clock().strftime("%Y-%m-%dT%H:%M:%S+0000")
            return ANON_NAME, ANON_EMAIL, {"GIT_AUTHOR_DATE": date, "GIT_COMMITTER_DATE": date}
        repo = self.cfg.repo_root
        name = git(["config", "user.name"], repo, check=False).stdout.strip()
        email = git(["config", "user.email"], repo, check=False).stdout.strip()
        return (self.cfg.git_name or name or "H2T Debug Agent",
                self.cfg.git_email or email or "h2t-debug-agent@users.noreply.github.com", {})

    def _save(self, r: TriageResult, name: str, data: Mapping[str, Any]) -> str:
        path = self.cfg.state / "reports" / f"{r.bug_id}.{name}.json"
        path.parent.mkdir(parents=True, exist_ok=True)
        tmp = path.with_name(path.name + ".tmp")
        tmp.write_text(json.dumps(dict(data), ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
        os.replace(tmp, path)
        r.saved[name] = str(path)
        return str(path)

    def _submit_pr(self, m: _Machine, r: TriageResult, gate: GateReport, keep_branch_box: list[bool],
                   spam_check: bool = False) -> TriageResult:
        cfg = self.cfg
        m.go(_S.SUBMITTING_PR)
        r.title, r.body = gate.title, gate.body
        head = f"{cfg.fork_owner}:{gate.branch}" if cfg.fork_owner else gate.branch
        push = ["git", "push", cfg.push_remote, f"refs/heads/{gate.branch}:refs/heads/{gate.branch}"]
        create = self.gh.gh_cmd + GhClient.pr_args(cfg.upstream_repo, head, cfg.pr_base, r.title, "<body-file>")
        if cfg.dry_run:
            if cfg.upload == "no":
                r.plan.append(["export", str(cfg.exports / f"patch-bundle-{r.bug_id}.zip")])
                return m.finish(_S.DRY_RUN, "pr_planned", "dry run: gate passed; would export an anonymous patch bundle")
            r.plan += [push, create]
            return m.finish(_S.DRY_RUN, "pr_planned", "dry run: gate passed; would push and open a Draft PR")
        r.title, r.body = self.gh.safe(r.title), self.gh.safe(r.body)
        if cfg.upload == "no" or r.offline:
            return self._export_patch(m, r, gate, "upload disabled (--upload no)" if cfg.upload == "no"
                                      else "gh is not installed or not logged in")
        if spam_check:
            stop = self._local_spam_check(m, r)
            if stop:
                return stop
        prs = self.gh.search("pr", cfg.upstream_repo, r.fingerprint, "all")
        if prs:
            r.duplicate_of = str(prs[0].get("url", ""))
            return m.finish(_S.DUPLICATE, "duplicate", f"PR already exists: {r.duplicate_of}")
        answer = self._upload_answer("pr", r, [push, create])
        if answer is None:
            keep_branch_box[0] = True
            self._save(r, "gate", gate.to_dict())
            return m.finish(_S.AWAITING_CONFIRMATION, "awaiting_confirmation",
                            f"upload needs the player's consent; branch {gate.branch} kept. Run submit-pr "
                            f"--gate-report {r.saved['gate']} --upload yes (or export-patch to share offline)")
        if answer is False:
            return self._export_patch(m, r, gate, "the player declined the upload")
        git(push[1:], cfg.repo_root)
        keep_branch_box[0] = True
        r.pr_url = self.gh.create_pr(cfg.upstream_repo, head, cfg.pr_base, r.title, r.body)
        self.ledger.record({"ts": self.clock().timestamp(), "kind": "pr", "fingerprint": r.fingerprint,
                            "bug_id": r.bug_id, "branch": gate.branch, "url": r.pr_url})
        self._save(r, "gate", gate.to_dict())
        return m.finish(_S.PR_SUBMITTED, "pr_submitted", f"Draft PR opened: {r.pr_url}")

    def _submit_issue(self, m: _Machine, r: TriageResult, title: str, body: str, existing_issue: str,
                      spam_check: bool = False, summary: Mapping[str, Any] | None = None) -> TriageResult:
        cfg = self.cfg
        m.go(_S.SUBMITTING_ISSUE)
        r.title, r.body = self.gh.safe(title), self.gh.safe(body)
        create = self.gh.gh_cmd + GhClient.issue_args(cfg.upstream_repo, r.title, "<body-file>", cfg.issue_labels)
        if existing_issue:
            r.duplicate_of = existing_issue
            return m.finish(_S.DUPLICATE, "duplicate", f"open issue already tracks this: #{existing_issue}")
        if cfg.dry_run:
            r.plan.append(["export", str(cfg.exports / f"issue-bundle-{r.bug_id}.zip")] if cfg.upload == "no"
                          else create)
            return m.finish(_S.DRY_RUN, "issue_planned", "dry run: would open a structured Issue"
                            if cfg.upload != "no" else "dry run: would export an issue bundle")
        if cfg.upload == "no" or r.offline:
            return self._export_issue(m, r, summary, "upload disabled (--upload no)" if cfg.upload == "no"
                                      else "gh is not installed or not logged in")
        if spam_check:
            stop = self._local_spam_check(m, r)
            if stop:
                return stop
        issues = self.gh.search("issue", cfg.upstream_repo, r.fingerprint, "open")
        if issues:
            r.duplicate_of = str(issues[0].get("url", ""))
            return m.finish(_S.DUPLICATE, "duplicate", f"open issue already tracks this: {r.duplicate_of}")
        answer = self._upload_answer("issue", r, [create])
        if answer is None:
            self._save(r, "issue", {"title": r.title, "body": r.body, "fingerprint": r.fingerprint})
            return m.finish(_S.AWAITING_CONFIRMATION, "awaiting_confirmation",
                            f"upload needs the player's consent; draft saved to {r.saved['issue']}")
        if answer is False:
            return self._export_issue(m, r, summary, "the player declined the upload")
        r.issue_url = self.gh.create_issue(cfg.upstream_repo, r.title, r.body, cfg.issue_labels)
        self.ledger.record({"ts": self.clock().timestamp(), "kind": "issue", "fingerprint": r.fingerprint,
                            "bug_id": r.bug_id, "url": r.issue_url})
        return m.finish(_S.ISSUE_SUBMITTED, "issue_submitted", f"Issue opened: {r.issue_url}")

    # -- offline community packages ---------------------------------------
    def anonymous_patch(self, gate: GateReport) -> str:
        """``git format-patch`` of the gated commit(s) with an anonymous author and UTC date, scrubbed."""
        raw = git(["format-patch", "--stdout", "--no-signature", f"{gate.base_sha}..{gate.head_sha}"],
                  self.cfg.repo_root).stdout
        date = format_datetime(self.clock().astimezone(_dt.timezone.utc))
        out_lines: list[str] = []
        in_header = False
        for line in raw.split("\n"):
            if re.match(r"^From [0-9a-f]{40} ", line):
                in_header = True
            elif in_header and line == "":
                in_header = False
            elif in_header and line.startswith("From: "):
                line = f"From: {ANON_NAME} <{ANON_EMAIL}>"
            elif in_header and line.startswith("Date: "):
                line = f"Date: {date}"
            out_lines.append(line)
        patch = self.scrubber.scrub_text("\n".join(out_lines))
        left = self.scrubber.findings(patch)
        if left:
            raise GhError(f"refusing to export patch: residual findings {left}")
        return patch

    def _write_package(self, name: str, entries: Mapping[str, str]) -> str:
        """Atomic, scrubbed, residual-checked zip in the export folder."""
        clean: dict[str, str] = {}
        for arc, text in entries.items():
            text = self.scrubber.scrub_text(text)
            left = self.scrubber.findings(text)
            if left:
                raise GhError(f"refusing to export {arc}: residual findings {left}")
            clean[arc] = text
        out = self.cfg.exports
        out.mkdir(parents=True, exist_ok=True)
        path = out / name
        tmp = out / f".{name}.tmp-{os.getpid()}"
        root = name[:-4] if name.endswith(".zip") else name
        with zipfile.ZipFile(tmp, "w", zipfile.ZIP_DEFLATED) as zf:
            for arc, text in clean.items():
                info = zipfile.ZipInfo(f"{root}/{arc}", date_time=(2020, 1, 1, 0, 0, 0))
                info.compress_type = zipfile.ZIP_DEFLATED
                zf.writestr(info, text.encode("utf-8"))
        os.replace(tmp, path)
        return str(path)

    def _export_patch(self, m: _Machine, r: TriageResult, gate: GateReport, reason: str) -> TriageResult:
        patch = self.anonymous_patch(gate)
        entries = {f"{r.bug_id}.patch": patch, "report.md": f"# {r.title}\n\n{r.body}\n",
                   "README.txt": _community_readme(r.bug_id, patch=True)}
        if gate.bundle_summary:
            entries["summary.json"] = json.dumps(gate.bundle_summary, ensure_ascii=False, indent=2) + "\n"
        r.export_path = self._write_package(f"patch-bundle-{r.bug_id}.zip", entries)
        return m.finish(_S.EXPORTED, "patch_exported",
                        f"{reason}: anonymous patch bundle written to {r.export_path}; share it in the community")

    def _export_issue(self, m: _Machine, r: TriageResult, summary: Mapping[str, Any] | None,
                      reason: str) -> TriageResult:
        summary = summary or empty_summary()
        entries = {"report.md": f"# {r.title}\n\n{r.body}\n",
                   "summary.json": json.dumps(dict(summary), ensure_ascii=False, indent=2) + "\n",
                   "summary.md": summary_markdown(summary) + "\n",
                   "README.txt": _community_readme(r.bug_id, patch=False)}
        r.export_path = self._write_package(f"issue-bundle-{r.bug_id}.zip", entries)
        return m.finish(_S.EXPORTED, "issue_exported",
                        f"{reason}: issue bundle written to {r.export_path}; share it in the community")

    # -- text --------------------------------------------------------------
    def _issue_text(self, r: TriageResult, report: str, summary: Mapping[str, Any], gate: GateReport | None,
                    result: SolverResult | None) -> tuple[str, str]:
        title = f"[auto-debug] {_short(report or 'player bug report', 70)} ({r.bug_id})"
        lines = ["## Player report", "", f"> {report or '(no description)'}", "",
                 "## Why this is an Issue and not a PR", ""]
        if gate is None:
            lines.append(f"- automatic fix not attempted or not possible: {(result.notes if result else '') or 'n/a'}")
        else:
            lines += [f"- gate check `{c.name}` failed: {c.detail}" for c in gate.failed()]
        lines += ["", "## Suspect locations", ""]
        sus = summary.get("suspects") or []
        lines += [f"- `{s['path']}:{s['line']}` ({s.get('hits', 1)} hit(s))" for s in sus[:10]] or ["- none found"]
        steps = (result.repro_steps if result and result.repro_steps else
                 ["Start a Hades2Together session with the same mod version (see Environment).",
                  f"Reproduce what the player described: {report or 'n/a'}",
                  "Watch the Lua log (ReturnOfModding/LogOutput.log) and view-status.txt for the errors below."])
        lines += ["", "## Reproduction steps", ""] + [f"{i}. {s}" for i, s in enumerate(steps, 1)]
        lines += ["", "## Diagnostic summary (scrubbed)", "", summary_markdown(summary).replace("# H2T", "### H2T", 1)]
        if gate and gate.diff_excerpt:
            lines += ["", "<details><summary>Attempted patch (rejected by the gate)</summary>", "", "```diff",
                      gate.diff_excerpt[:4000], "```", "", "</details>"]
        lines += ["", "---", "Generated by the H2T Debug Agent (D121). Logs were scrubbed of paths, IPs, tokens and "
                  "identities; no game assets are attached.", "", _marker(r.fingerprint, r.bug_id)]
        return title, "\n".join(lines)

    def _pr_text(self, r: TriageResult, report: str, summary: Mapping[str, Any], gate: GateReport,
                 result: SolverResult, existing_issue: str) -> tuple[str, str]:
        title = f"[autofix] {_short(result.summary or report or r.bug_id, 70)} ({r.bug_id})"
        lines = ["> Draft opened automatically by the H2T Debug Agent (D121). Needs maintainer review.", "",
                 "## Player report", "", f"> {report or '(no description)'}", "",
                 "## Fix", "", result.summary or "(no summary)", ""]
        if existing_issue:
            lines += [f"Refs #{existing_issue}", ""]
        lines += ["## Changes", ""] + [f"- `{c['status']}` `{c['path']}` (+{c['added']}/-{c['deleted']})"
                                       for c in gate.changes]
        lines += ["", "## Test gate", "", "| check | result | detail |", "| --- | --- | --- |"]
        lines += [f"| {c.name} | {'pass' if c.ok else 'FAIL'} | {c.detail} |" for c in gate.checks]
        lines += ["", f"Regression command: `{' '.join(gate.regression_command or [])}`", "",
                  "## Diagnostic summary (scrubbed)", "", summary_markdown(summary).replace("# H2T", "### H2T", 1),
                  "", _marker(r.fingerprint, r.bug_id)]
        return title, "\n".join(lines)


def _community_readme(bug_id: str, patch: bool) -> str:
    lines = [
        f"H2T Debug Agent community help package ({bug_id})",
        "",
        "中文：这个压缩包已经去掉了用户名、本机路径、主机名、IP、SteamID、邮箱和各类 Token，不含任何原版游戏资产。",
        "可以直接发到 QQ / Discord / KOOK 社群或私信给开发者求助。",
        "",
        "English: usernames, local paths, host names, IPs, SteamIDs, e-mail addresses and tokens were removed;",
        "no game assets are included. Share it in the community (QQ / Discord / KOOK) or send it to a maintainer.",
        "",
        "Contents: report.md (what happened, suspects, repro steps), summary.json (scrubbed diagnostics)",
    ]
    if patch:
        lines += [f"  + {bug_id}.patch: a fix that passed the regression and offline test gate,",
                  f"    author '{ANON_NAME} <{ANON_EMAIL}>'. Maintainers: git am {bug_id}.patch"]
    return "\n".join(lines) + "\n"


def _marker(fingerprint: str, bug_id: str) -> str:
    return f"Fingerprint: `{fingerprint}` · Bug-Id: `{bug_id}`\n<!-- h2t-debug-agent fingerprint={fingerprint} -->"


if __name__ == "__main__":  # pragma: no cover - thin forwarder
    sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
    from debug_agent.cli import main

    sys.exit(main())
