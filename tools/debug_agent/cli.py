#!/usr/bin/env python3
"""H2T D121 Debug Agent command line (Unix style: --help, --json, deterministic exit codes).

Subcommands::

    capture       collect + scrub diagnostics into an atomic bundle (optional .zip)
    scrub         scrub text (files or stdin) / --check for residual secrets
    triage        player report -> bundle -> [mode gate] -> isolated fix + gate -> [upload gate]
                  -> Draft PR / Issue, or an anonymous offline package
    submit-pr     open a Draft PR for a branch that already passed the gate
    submit-issue  open a structured, scrubbed, de-duplicated Issue
    export-patch  anonymous format-patch + report.md community zip for a gated branch (no GitHub needed)
    export-report scrubbed issue-bundle zip (report.md + diagnostics) for community help

Profiles::

    --profile player     (default) ask before spending tokens (--mode ask), show the scrubbed preview and
                         ask before uploading (--upload ask), export offline when gh is missing / logged out
    --profile developer  no questions: --mode autofix-pr --upload yes

Exit codes::

    0 ok / Draft PR opened or planned      6 safety refusal (unscrubbable content, forbidden source)
    1 runtime error                        7 no trigger phrase in the report
    2 usage error                          8 caller is the pure-player AgentPlayer
    3 degraded to Issue (opened/planned)   9 rate limited
    4 duplicate found, nothing submitted   10 anonymous patch bundle exported
    5 player decision needed (mode/upload) 11 issue bundle exported
"""

from __future__ import annotations

import argparse
import json
import shlex
import sys
from pathlib import Path
from typing import Any, Sequence, TextIO

if __package__ in (None, ""):
    sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
    from debug_agent import flight_recorder as fr  # type: ignore
    from debug_agent import pipeline as pl  # type: ignore
else:
    from . import flight_recorder as fr
    from . import pipeline as pl

VERSION = "d121-1"
EPILOG = """profiles: player (default: ask before fixing, ask before uploading, offline export without gh),
          developer (no questions: --mode autofix-pr --upload yes)
exit codes: 0 ok/PR, 1 error, 2 usage, 3 issue, 4 duplicate, 5 player decision needed,
            6 safety refusal, 7 no trigger, 8 player role refused, 9 rate limited,
            10 patch bundle exported, 11 issue bundle exported"""


def _emit(args: argparse.Namespace, payload: dict[str, Any], human: str, out: TextIO) -> None:
    if getattr(args, "json", False):
        out.write(json.dumps(payload, ensure_ascii=False, indent=2, sort_keys=True) + "\n")
    elif human:
        out.write(human if human.endswith("\n") else human + "\n")


def _split_cmd(text: str) -> list[str]:
    text = text.strip()
    if text.startswith("["):
        value = json.loads(text)
        if not (isinstance(value, list) and all(isinstance(v, str) for v in value)):
            raise argparse.ArgumentTypeError("command JSON must be a list of strings")
        return value
    return shlex.split(text, posix=True)


# --------------------------------------------------------------------------
# capture / scrub
# --------------------------------------------------------------------------

def _recorder(args: argparse.Namespace) -> fr.FlightRecorder:
    rec = fr.FlightRecorder(repo_root=Path(args.repo), scrubber=fr.Scrubber(extra_literals=args.redact or ()),
                            max_bytes=args.max_bytes, max_snapshots=args.max_snapshots)
    for root in args.root or ():
        rec.discover(root)
    for d in args.snapshot_dir or ():
        rec.add_snapshot_dir(d)
    for f in args.file or ():
        rec.add_file(f)
    if getattr(args, "report", None):
        rec.add_text("player-report.txt", args.report, role="report")
    return rec


def cmd_capture(args: argparse.Namespace, out: TextIO) -> int:
    if args.zip and not args.out:
        raise SystemExit("capture: --zip needs --out")
    try:
        bundle = _recorder(args).capture()
    except fr.ForbiddenSourceError as exc:
        _emit(args, {"ok": False, "error": str(exc), "exit": pl.EXIT_UNSAFE}, f"refused: {exc}", out)
        return pl.EXIT_UNSAFE
    summary = bundle.summary()
    paths: dict[str, str] = {}
    if not bundle.clean:
        _emit(args, {"ok": False, "summary": summary, "exit": pl.EXIT_UNSAFE},
              f"refused: residual findings {bundle.residual_findings}", out)
        return pl.EXIT_UNSAFE
    if args.out:
        paths = fr.FlightRecorder.write(bundle, args.out, make_zip=args.zip)
    human = bundle.to_markdown() + ("\n\nwritten: " + ", ".join(f"{k}={v}" for k, v in paths.items()) if paths else "")
    _emit(args, {"ok": True, "summary": summary, "paths": paths, "exit": pl.EXIT_OK}, human, out)
    return pl.EXIT_OK


def cmd_scrub(args: argparse.Namespace, out: TextIO) -> int:
    scrubber = fr.Scrubber(extra_literals=args.redact or ())
    inputs = args.inputs or ["-"]
    texts = []
    for name in inputs:
        if name == "-":
            texts.append(sys.stdin.read())
        else:
            texts.append(fr.read_tail(Path(name), args.max_bytes)[0])
    text = "\n".join(texts)
    clean, counts = scrubber.scrub(text)
    residual = scrubber.findings(clean)
    if residual:
        _emit(args, {"ok": False, "residual_findings": residual, "exit": pl.EXIT_UNSAFE}, "refused: residual", out)
        return pl.EXIT_UNSAFE
    if args.check:
        found = {k: v for k, v in counts.items() if v}
        _emit(args, {"clean": not found, "findings": found, "exit": pl.EXIT_UNSAFE if found else pl.EXIT_OK},
              ("findings: " + ", ".join(f"{k}={v}" for k, v in sorted(found.items()))) if found else "clean", out)
        return pl.EXIT_UNSAFE if found else pl.EXIT_OK
    if args.out:
        fr.atomic_write_text(Path(args.out), clean)
    _emit(args, {"clean": True, "redactions": counts, "text": None if args.out else clean,
                 "out": args.out, "exit": pl.EXIT_OK}, "" if args.out else clean, out)
    return pl.EXIT_OK


# --------------------------------------------------------------------------
# triage / submit
# --------------------------------------------------------------------------

def _config(args: argparse.Namespace, upload: str | None = None, mode: str | None = None) -> pl.PipelineConfig:
    gates = tuple(tuple(_split_cmd(g)) for g in args.gate) if getattr(args, "gate", None) else pl.DEFAULT_GATES
    if getattr(args, "no_gate", False):
        gates = ()
    upload = upload or ("yes" if args.yes else args.upload)
    return pl.PipelineConfig.for_profile(
        args.profile, mode=mode or getattr(args, "mode", None), upload=upload,
        repo_root=Path(args.repo), base_ref=getattr(args, "base", "HEAD"), upstream_repo=args.upstream,
        fork_owner=args.fork_owner, push_remote=getattr(args, "remote", "origin"), pr_base=getattr(args, "pr_base", None),
        issue_labels=tuple(getattr(args, "label", None) or ()), gate_commands=gates,
        gate_timeout=getattr(args, "gate_timeout", 1800.0), max_changed_files=getattr(args, "max_files", 8),
        max_changed_lines=getattr(args, "max_lines", 400), require_red=not getattr(args, "no_red_check", False),
        dry_run=args.dry_run, state_dir=Path(args.state_dir) if args.state_dir else None,
        export_dir=Path(args.export_dir) if args.export_dir else None,
        work_root=Path(args.work_root) if getattr(args, "work_root", None) else None,
        max_submissions_per_hour=args.max_per_hour, git_name=getattr(args, "git_name", None),
        git_email=getattr(args, "git_email", None))


class CliPrompter:
    """Interactive questions on stderr/stdin (only used on a TTY without --json)."""

    def __init__(self, stream_in: TextIO = sys.stdin, stream_err: TextIO = sys.stderr) -> None:
        self.inp, self.err = stream_in, stream_err

    def _ask(self, prompt: str) -> str:
        self.err.write(prompt)
        self.err.flush()
        return self.inp.readline().strip().lower()

    def choose_mode(self, info: Any) -> str | None:
        self.err.write(f"\nH2T Debug Agent: bug {info['bug_id']} - diagnostics collected and scrubbed.\n")
        self.err.write(f"  report: {info['report']}\n\n")
        self.err.write(f"  1) issue-only : {info['options']['issue_only']}\n")
        self.err.write(f"  2) autofix-pr : {info['options']['autofix_pr']}\n")
        answer = self._ask("Choose 1 or 2 (anything else = decide later): ")
        return {"1": "issue_only", "2": "autofix_pr", "issue-only": "issue_only",
                "autofix-pr": "autofix_pr"}.get(answer)

    def confirm_upload(self, kind: str, title: str, body: str, plan: list[list[str]]) -> bool | None:
        what = "Draft PR" if kind == "pr" else "GitHub Issue"
        self.err.write(f"\nAbout to upload a {what}. Scrubbed preview (exactly what will be sent):\n")
        self.err.write(f"  title: {title}\n")
        for line in body.splitlines()[:60]:
            self.err.write(f"  | {line}\n")
        for step in plan:
            self.err.write("  $ " + " ".join(step) + "\n")
        answer = self._ask("Upload it? [y = upload / n = export an offline package instead / Enter = later]: ")
        return True if answer in ("y", "yes") else False if answer in ("n", "no") else None


def _prompter(args: argparse.Namespace) -> pl.Prompter | None:
    if args.dry_run or args.json or not sys.stdin.isatty():
        return None
    return CliPrompter()


def _solver(args: argparse.Namespace) -> pl.Solver:
    if args.solver == "mock":
        if not args.mock_plan:
            raise SystemExit("triage: --solver mock needs --mock-plan FILE")
        return pl.MockSolver(json.loads(Path(args.mock_plan).read_text(encoding="utf-8")))
    if args.solver == "command":
        if not args.solver_cmd:
            raise SystemExit("triage: --solver command needs --solver-cmd")
        return pl.CommandSolver(_split_cmd(args.solver_cmd), timeout=args.solver_timeout)
    return pl.NullSolver()


def _result_out(args: argparse.Namespace, r: pl.TriageResult, out: TextIO) -> int:
    lines = [f"{r.outcome}: {r.message}"]
    if r.bug_id:
        lines.append(f"bug {r.bug_id}  fingerprint {r.fingerprint}  branch {r.branch or '-'}  "
                     f"profile {r.profile} mode {r.mode} upload {r.upload}{'  (offline)' if r.offline else ''}")
    if r.export_path:
        lines.append(f"package: {r.export_path}")
    if r.gate:
        lines += [f"  [{'ok' if c['ok'] else 'FAIL'}] {c['name']}: {c['detail']}" for c in r.gate.get("checks", [])]
    if r.plan:
        lines.append("plan:")
        lines += ["  $ " + " ".join(step) for step in r.plan]
    lines.append("states: " + " -> ".join(h["state"] for h in r.history))
    payload = r.to_dict()
    payload["exit"] = r.exit_code
    _emit(args, payload, "\n".join(lines), out)
    return r.exit_code


def cmd_triage(args: argparse.Namespace, out: TextIO) -> int:
    why = pl.assert_privileged_role()
    if why:
        _emit(args, {"outcome": "forbidden_role", "message": why, "exit": pl.EXIT_FORBIDDEN_ROLE}, why, out)
        return pl.EXIT_FORBIDDEN_ROLE
    source, seat = "voice", args.seat
    if args.button:
        match = pl.detect_trigger(args.text or "", "button", seat)
    elif args.voice_stream:
        stream = sys.stdin if args.voice_stream == "-" else open(args.voice_stream, encoding="utf-8")
        try:
            matches = pl.parse_voice_stream(stream)
        finally:
            if stream is not sys.stdin:
                stream.close()
        match = matches[0] if matches else None
    else:
        match = pl.detect_trigger(args.text or "", "voice", seat)
        if match is None and args.no_require_trigger and args.text:
            match = pl.TriggerMatch("forced", "", args.text, args.text, "cli", seat)
    if match is None:
        msg = "no Debug Agent trigger phrase found (use --button, or --no-require-trigger)"
        _emit(args, {"outcome": "no_trigger", "message": msg, "exit": pl.EXIT_NO_TRIGGER}, msg, out)
        return pl.EXIT_NO_TRIGGER
    source, seat = match.source, match.seat if match.seat is not None else seat

    if args.bundle:
        summary = fr.load_summary(args.bundle)
    elif args.root or args.file or args.snapshot_dir:
        try:
            bundle = _recorder(args).capture()
        except fr.ForbiddenSourceError as exc:
            _emit(args, {"outcome": "unsafe", "message": str(exc), "exit": pl.EXIT_UNSAFE}, f"refused: {exc}", out)
            return pl.EXIT_UNSAFE
        summary = bundle.summary()
    else:
        summary = pl.empty_summary()
    cfg = _config(args)
    gh = pl.GhClient(pl.resolve_gh(args.gh), scrubber=fr.Scrubber(extra_literals=args.redact or ()))
    pipe = pl.DebugTriagePipeline(cfg, solver=_solver(args), gh=gh, scrubber=gh.scrubber, prompter=_prompter(args))
    return _result_out(args, pipe.run(match.description, summary, source=source, seat=seat), out)


def cmd_submit_pr(args: argparse.Namespace, out: TextIO, upload: str | None = None) -> int:
    gate = pl.GateReport.from_dict(json.loads(Path(args.gate_report).read_text(encoding="utf-8")))
    cfg = _config(args, upload=upload, mode="autofix_pr")
    gh = pl.GhClient(pl.resolve_gh(args.gh))
    pipe = pl.DebugTriagePipeline(cfg, gh=gh, scrubber=gh.scrubber, prompter=_prompter(args))
    return _result_out(args, pipe.submit_gated_pr(gate), out)


def cmd_submit_issue(args: argparse.Namespace, out: TextIO, upload: str | None = None) -> int:
    scrubber = fr.Scrubber(extra_literals=args.redact or ())
    summary = fr.load_summary(args.bundle) if args.bundle else pl.empty_summary()
    if args.body_file:
        body = Path(args.body_file).read_text(encoding="utf-8")
    else:
        body = "## Player report\n\n> " + (args.text or "(no description)") + "\n\n## Diagnostic summary (scrubbed)\n\n"
        body += fr.summary_markdown(summary)
    title = args.title or "[auto-debug] " + (args.text or "player bug report")[:70]
    cfg = _config(args, upload=upload, mode="issue_only")
    gh = pl.GhClient(pl.resolve_gh(args.gh), scrubber=scrubber)
    pipe = pl.DebugTriagePipeline(cfg, gh=gh, scrubber=scrubber, prompter=_prompter(args))
    return _result_out(args, pipe.submit_issue(title, body, args.fingerprint, summary=summary), out)


def cmd_export_patch(args: argparse.Namespace, out: TextIO) -> int:
    return cmd_submit_pr(args, out, upload="no")


def cmd_export_report(args: argparse.Namespace, out: TextIO) -> int:
    return cmd_submit_issue(args, out, upload="no")


# --------------------------------------------------------------------------
# parser
# --------------------------------------------------------------------------

def build_parser() -> argparse.ArgumentParser:
    common = argparse.ArgumentParser(add_help=False)
    common.add_argument("--json", action="store_true", help="print one JSON object on stdout")
    common.add_argument("--repo", default=str(fr.REPO_ROOT), help="repository root (default: this checkout)")
    common.add_argument("--redact", action="append", metavar="LITERAL", help="extra literal to redact (repeatable)")

    sources = argparse.ArgumentParser(add_help=False)
    sources.add_argument("--root", action="append", metavar="DIR",
                         help="discover view-status/status/LogOutput/snapshots under DIR (Saved Games/Content pruned)")
    sources.add_argument("--file", action="append", metavar="PATH", help="add one plain-text diagnostic file")
    sources.add_argument("--snapshot-dir", action="append", metavar="DIR", help="add the newest snapshot/event logs")
    sources.add_argument("--max-bytes", type=int, default=fr.DEFAULT_MAX_BYTES, help="tail size per file (bytes)")
    sources.add_argument("--max-snapshots", type=int, default=fr.DEFAULT_MAX_SNAPSHOTS, help="newest N snapshots")

    publish = argparse.ArgumentParser(add_help=False)
    publish.add_argument("--upstream", default=pl.DEFAULT_UPSTREAM, help="upstream OWNER/REPO (default %(default)s)")
    publish.add_argument("--fork-owner", help="push to a fork: PR head becomes FORK_OWNER:autofix/<id>")
    publish.add_argument("--remote", default="origin", help="git remote to push autofix branches to")
    publish.add_argument("--pr-base", help="upstream base branch (default: repository default)")
    publish.add_argument("--label", action="append", help="issue label (repeatable)")
    publish.add_argument("--profile", choices=tuple(pl.PROFILES), default="player",
                         help="player (default): ask before fixing and before uploading; developer: no questions")
    publish.add_argument("--upload", choices=("ask", "yes", "no"),
                         help="send to GitHub? ask = show the scrubbed preview first (profile default)")
    publish.add_argument("--dry-run", action="store_true", help="no push, no gh call, no branch left behind")
    publish.add_argument("--yes", action="store_true", help="same as --upload yes")
    publish.add_argument("--export-dir", help="where offline community packages go (default STATE/exports)")
    publish.add_argument("--gh", help="gh executable (a *.py path runs with this Python; env H2T_DEBUG_GH)")
    publish.add_argument("--state-dir", help="ledger / saved reports (env H2T_DEBUG_STATE)")
    publish.add_argument("--max-per-hour", type=int, default=3, help="submission rate limit")

    p = argparse.ArgumentParser(prog="debug_agent", description="H2T D121 privileged Debug Agent pipeline.",
                                epilog=EPILOG, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--version", action="version", version=f"%(prog)s {VERSION}")
    sub = p.add_subparsers(dest="command",
                           metavar="{capture,scrub,triage,submit-pr,submit-issue,export-patch,export-report}")
    sub.required = True

    c = sub.add_parser("capture", parents=[common, sources], help="collect + scrub diagnostics into a bundle",
                       description="Collect and scrub diagnostics into an atomic bundle.", epilog=EPILOG)
    c.add_argument("--report", help="player report text to include (scrubbed)")
    c.add_argument("--out", help="write the bundle to OUT/<bundle_id>/ (default: print summary only)")
    c.add_argument("--zip", action="store_true", help="also write OUT/<bundle_id>.zip")
    c.set_defaults(func=cmd_capture)

    s = sub.add_parser("scrub", parents=[common], help="scrub text from files or stdin",
                       description="Scrub PII / credentials from text (files or stdin).", epilog=EPILOG)
    s.add_argument("inputs", nargs="*", help="files ('-' or nothing = stdin)")
    s.add_argument("--out", help="write scrubbed text to this file")
    s.add_argument("--check", action="store_true", help="only report findings; exit 6 if any")
    s.add_argument("--max-bytes", type=int, default=fr.DEFAULT_MAX_BYTES, help="tail size per file (bytes)")
    s.set_defaults(func=cmd_scrub)

    t = sub.add_parser("triage", parents=[common, sources, publish], help="report -> fix + gate -> Draft PR / Issue",
                       description="Run the DebugTriagePipeline state machine.", epilog=EPILOG)
    g = t.add_mutually_exclusive_group()
    g.add_argument("--voice-stream", metavar="FILE", help="D114 text stream (JSONL or lines, '-' = stdin)")
    g.add_argument("--button", action="store_true", help="launcher button: always triggers")
    t.add_argument("--text", help="player report text (trigger phrase required unless --button)")
    t.add_argument("--no-require-trigger", action="store_true", help="accept --text without a trigger phrase")
    t.add_argument("--seat", help="reporting seat")
    t.add_argument("--mode", choices=("ask", "issue-only", "autofix-pr"),
                   help="ask (player default): never run the solver without consent; issue-only: no solver; "
                        "autofix-pr: spend tokens on an isolated fix")
    t.add_argument("--bundle", help="use an existing capture (directory or summary.json)")
    t.add_argument("--base", default="HEAD", help="base ref for autofix/<id> (default HEAD)")
    t.add_argument("--solver", choices=("none", "mock", "command"), default="none", help="fix backend")
    t.add_argument("--mock-plan", help="JSON SolverResult for --solver mock")
    t.add_argument("--solver-cmd", help="agent command for --solver command (JSON list or shell words)")
    t.add_argument("--solver-timeout", type=float, default=1800.0)
    t.add_argument("--gate", action="append", metavar="CMD", help="gate command (repeatable; {py} = this Python)")
    t.add_argument("--no-gate", action="store_true", help="only the regression red/green gate (testing)")
    t.add_argument("--gate-timeout", type=float, default=1800.0)
    t.add_argument("--max-files", type=int, default=8)
    t.add_argument("--max-lines", type=int, default=400)
    t.add_argument("--no-red-check", action="store_true", help="skip 'test must fail without the fix'")
    t.add_argument("--work-root", help="where isolated worktrees are created (default: system temp)")
    t.add_argument("--git-name")
    t.add_argument("--git-email")
    t.set_defaults(func=cmd_triage)

    sp = sub.add_parser("submit-pr", parents=[common, publish], help="open a Draft PR for a gated branch",
                        description="Push autofix/<id> and open a Draft PR (gate report required).", epilog=EPILOG)
    sp.add_argument("--gate-report", required=True, help="gate JSON saved by triage")
    sp.set_defaults(func=cmd_submit_pr)

    si = sub.add_parser("submit-issue", parents=[common, publish], help="open a structured Issue",
                        description="Open a scrubbed, de-duplicated GitHub Issue.", epilog=EPILOG)
    si.add_argument("--title")
    si.add_argument("--body-file")
    si.add_argument("--bundle")
    si.add_argument("--text")
    si.add_argument("--fingerprint")
    si.set_defaults(func=cmd_submit_issue)

    ep = sub.add_parser("export-patch", parents=[common, publish], help="anonymous patch bundle for community help",
                        description="Write patch-bundle-<id>.zip: anonymous git format-patch of a gated branch "
                                    "+ report.md, for QQ / Discord / KOOK (no GitHub account needed).",
                        epilog=EPILOG)
    ep.add_argument("--gate-report", required=True, help="gate JSON saved by triage")
    ep.set_defaults(func=cmd_export_patch)

    er = sub.add_parser("export-report", parents=[common, publish], help="scrubbed issue bundle for community help",
                        description="Write issue-bundle-<id>.zip: report.md + scrubbed diagnostic summary.",
                        epilog=EPILOG)
    er.add_argument("--title")
    er.add_argument("--body-file")
    er.add_argument("--bundle")
    er.add_argument("--text")
    er.add_argument("--fingerprint")
    er.set_defaults(func=cmd_export_report)
    return p


def main(argv: Sequence[str] | None = None, out: TextIO | None = None) -> int:
    out = out or sys.stdout
    parser = build_parser()
    try:
        args = parser.parse_args(argv)
    except SystemExit as exc:
        return int(exc.code or 0) if isinstance(exc.code, int) else pl.EXIT_USAGE
    try:
        return int(args.func(args, out))
    except SystemExit as exc:  # usage problems detected after parsing
        sys.stderr.write(f"{exc}\n")
        return pl.EXIT_USAGE
    except (OSError, ValueError, pl.GitError, pl.GhError, fr.UnsafeContentError) as exc:
        code = pl.EXIT_UNSAFE if isinstance(exc, fr.UnsafeContentError) else pl.EXIT_ERROR
        msg = fr.Scrubber().scrub_text(f"{type(exc).__name__}: {exc}")
        if getattr(args, "json", False):
            out.write(json.dumps({"ok": False, "error": msg, "exit": code}, ensure_ascii=False) + "\n")
        else:
            sys.stderr.write(msg + "\n")
        return code


if __name__ == "__main__":
    sys.exit(main())
