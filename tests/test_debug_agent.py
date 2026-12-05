"""Offline tests for the H2T D121 Debug Agent (tools/debug_agent/).

Covers trigger detection, Flight Recorder collection + PII/credential scrubbing, the
DebugTriagePipeline state machine against a real local bare Git remote with a mocked ``gh``
(Draft PR, de-duplication, Issue degradation, dry-run, confirmation, role guard) and the
Unix CLI contract (--help, --json, exit codes).  No network, no game, no Saved Games.
"""

from __future__ import annotations

import contextlib
import datetime as dt
import importlib
import io
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
import unittest
import zipfile
from pathlib import Path
from typing import Any
from unittest import mock

ROOT = Path(__file__).resolve().parent.parent
TOOLS = ROOT / "tools"
if str(TOOLS) not in sys.path:
    sys.path.insert(0, str(TOOLS))

from debug_agent import cli as da_cli  # noqa: E402
from debug_agent import flight_recorder as fr  # noqa: E402
from debug_agent import pipeline as pl  # noqa: E402

HAS_GIT = shutil.which("git") is not None
FIXED_NOW = dt.datetime(2026, 12, 4, 12, 0, 0, tzinfo=dt.timezone.utc)

# Secrets / identities that must never survive scrubbing.
SECRET_GH = "ghp_" + "A1b2C3d4E5f6G7h8I9j0K1l2M3n4O5p6Q7r8"
SECRET_PAT = "github_pat_" + "11ABCDEFG0123456789_abcdefghijklmnopqrstuv"
SECRET_BEARER = "eyQ9.zzTopSecretBearer-123456"
SECRET_JWT = "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.dozjgNryP4J3jVmNHl0w5N_XgL0n3I9PlFUP0THsR8U"
STEAM_ID = "76561198012345678"
STEAM_KEY = "0123456789ABCDEF0123456789ABCDEF"
PRIVATE_IPS = ("192.168.1.23", "10.0.0.5", "8.8.8.8")
IPV6S = ("fe80::1c2b:3a4d:5e6f:7081%eth0", "2001:db8::42")
USER_NAMES = ("alice", "bob_h2t", "carol.q")
ENV_SECRET = "Zx9EnvSecretValue77"


def dirty_text() -> str:
    return "\n".join([
        r"log C:\Users\alice\AppData\Local\Hades2Together\h2t.log",
        r'json "C:\\Users\\bob_h2t\\Documents\\x.json"',
        "posix c:/users/carol.q/Desktop/run and /home/dave/h2t and /Users/erin/mac",
        f"peer {PRIVATE_IPS[0]}:20202 lan {PRIVATE_IPS[1]} dns {PRIVATE_IPS[2]}:443 loop 127.0.0.1:7777",
        f"v6 {IPV6S[0]} and [{IPV6S[1]}]:8080 loop ::1",
        f"token {SECRET_GH} pat {SECRET_PAT}",
        f"Authorization: Bearer {SECRET_BEARER}",
        f"jwt {SECRET_JWT}",
        f"steam {STEAM_ID} webkey {STEAM_KEY}",
        "GITHUB_TOKEN=plainSecret123 password: hunter2xyz api_key='k-998877'",
        "mail player.one@example.com url https://user:pw123@example.com/x",
        f"envsecret {ENV_SECRET}",
        "keep 03:11:36 v1.0.125 Main.lua:169 guest.lua:120 sha 9f86d081884c7d65 viewGuard errors=0",
    ])


def hermetic_env(tmp: Path) -> dict[str, str]:
    cfg = tmp / "gitconfig-empty"
    cfg.write_text("", encoding="utf-8")
    return {
        "GIT_CONFIG_GLOBAL": str(cfg), "GIT_CONFIG_NOSYSTEM": "1", "GIT_AUTHOR_NAME": "Test Author",
        "GIT_AUTHOR_EMAIL": "author@test.invalid", "GIT_COMMITTER_NAME": "Test Author",
        "GIT_COMMITTER_EMAIL": "author@test.invalid", "GIT_TERMINAL_PROMPT": "0", "PYTHONDONTWRITEBYTECODE": "1",
        "H2T_AGENT_ROLE": "",
    }


def run_git(*args: str, cwd: Path) -> str:
    p = subprocess.run(["git", *args], cwd=str(cwd), capture_output=True, text=True, encoding="utf-8")
    if p.returncode != 0:
        raise AssertionError(f"git {args} failed: {p.stderr}")
    return p.stdout


def write(path: Path, text: str) -> Path:
    path.parent.mkdir(parents=True, exist_ok=True)
    with open(path, "w", encoding="utf-8", newline="\n") as fh:
        fh.write(text)
    return path


BUGGY_CALC = "def add(a, b):\n    return a - b\n\n\ndef mul(a, b):\n    return a * b\n"
FIXED_CALC = "def add(a, b):\n    return a + b\n\n\ndef mul(a, b):\n    return a * b\n"
WRONG_FIX_CALC = "def add(a, b):\n    return a * b\n\n\ndef mul(a, b):\n    return a * b\n"
REGRESSION_TEST = ("import unittest\n\nimport calc\n\n\nclass RegressAdd(unittest.TestCase):\n"
                   "    def test_add(self):\n        self.assertEqual(calc.add(2, 3), 5)\n")
WEAK_TEST = ("import unittest\n\nimport calc\n\n\nclass Weak(unittest.TestCase):\n"
             "    def test_zero(self):\n        self.assertEqual(calc.add(0, 0), 0)\n")
GATE = (("{py}", "-m", "unittest", "discover", "-s", "tests"),)


def fix_plan(calc: str = FIXED_CALC, test: str | None = REGRESSION_TEST, test_name: str = "tests/test_regress_add.py",
             extra: dict[str, str | None] | None = None) -> dict[str, Any]:
    files: dict[str, str | None] = {"calc.py": calc}
    if test is not None:
        files[test_name] = test
    files.update(extra or {})
    return {"status": "patched", "summary": "add() subtracted instead of adding", "files": files,
            "repro_steps": ["call calc.add(2, 3)", "observe -1 instead of 5"]}


class FakeGh:
    """In-process stand-in for ``gh``: records calls, serves canned list results."""

    def __init__(self) -> None:
        self.calls: list[list[str]] = []
        self.bodies: list[str] = []
        self.existing_pr = False
        self.existing_issue = False
        self.logged_in = True
        self.counter = 100

    def __call__(self, cmd: list[str]) -> subprocess.CompletedProcess:
        args = cmd[1:]
        self.calls.append(args)
        if args[:2] == ["auth", "status"]:
            return subprocess.CompletedProcess(cmd, 0 if self.logged_in else 1, "", "" if self.logged_in else
                                               "You are not logged into any GitHub hosts.")
        if args[:2] in (["pr", "list"], ["issue", "list"]):
            fp = re.search(r"h2tfp-[0-9a-f]+", args[args.index("--search") + 1]).group(0)
            hit = self.existing_pr if args[0] == "pr" else self.existing_issue
            items = [{"number": 7, "title": "x", "url": f"https://github.com/MuGdxy/Hades2Together/{args[0]}/7",
                      "state": "OPEN", "body": f"old report\n{fp}\n"}] if hit else []
            return subprocess.CompletedProcess(cmd, 0, json.dumps(items), "")
        if args[:2] in (["pr", "create"], ["issue", "create"]):
            body_file = args[args.index("--body-file") + 1]
            self.bodies.append(Path(body_file).read_text(encoding="utf-8"))
            self.counter += 1
            kind = "pull" if args[0] == "pr" else "issues"
            return subprocess.CompletedProcess(cmd, 0, f"https://github.com/MuGdxy/Hades2Together/{kind}/{self.counter}\n", "")
        return subprocess.CompletedProcess(cmd, 1, "", "unexpected gh call")

    def creates(self, kind: str) -> list[list[str]]:
        return [c for c in self.calls if c[:2] == [kind, "create"]]

    def api_calls(self) -> list[list[str]]:
        """Everything except the cheap ``gh auth status`` probe."""
        return [c for c in self.calls if c[:2] != ["auth", "status"]]


# --------------------------------------------------------------------------
# Triggers
# --------------------------------------------------------------------------

class TestTriggers(unittest.TestCase):
    def test_trigger_phrases(self) -> None:
        cases = {
            "调试助手，我的伤害数字不显示了": "debug_zh",
            "报个bug：十字路口的门打不开": "report_zh",
            "这是个bug吧，Boss 血条没了": "this_is_bug_zh",
            "又出bug了 队友卡在墙里": "this_is_bug_zh",
            "有bug 队友卡在墙里": "bug_zh",
            "hey debug agent the boss bar is missing": "debug_agent",
            "I want to report a bug, the door is stuck": "report_bug",
            "that's a bug, my dash did nothing": "this_is_bug",
        }
        for text, label in cases.items():
            with self.subTest(text=text):
                m = pl.detect_trigger(text)
                self.assertIsNotNone(m)
                self.assertEqual(m.label, label)
                self.assertTrue(m.description)
        m = pl.detect_trigger("调试助手，我的伤害数字不显示了")
        self.assertIn("伤害数字", m.description)
        self.assertNotIn("调试助手", m.description)

    def test_no_trigger_for_chat_and_negations(self) -> None:
        for text in ("冲啊，打那个Boss", "nice dodge!", "这不是bug，是特性", "not a bug lol, it's a feature",
                     "没有bug，放心", "别报bug了，是我手滑", "debugging my build order", ""):
            with self.subTest(text=text):
                self.assertIsNone(pl.detect_trigger(text))

    def test_button_always_triggers(self) -> None:
        m = pl.detect_trigger("", source="button", seat=3)
        self.assertEqual((m.label, m.source, m.seat), ("button", "button", 3))
        self.assertEqual(pl.detect_trigger("门坏了", source="button").description, "门坏了")

    def test_voice_stream_final_segments_and_cooldown(self) -> None:
        now = [0.0]
        gate = pl.TriggerGate(cooldown_s=60, clock=lambda: now[0])
        lines = [
            json.dumps({"seat": 2, "text": "调试助手 门", "final": False}, ensure_ascii=False),
            json.dumps({"seat": 2, "text": "调试助手，门打不开", "final": True}, ensure_ascii=False),
            json.dumps({"seat": 2, "text": "报个bug 又是门", "final": True}, ensure_ascii=False),
            json.dumps({"seat": 3, "text": "nice", "is_final": True}),
            "report a bug: guest window froze",
            "",
        ]
        got = pl.parse_voice_stream(lines, gate)
        self.assertEqual([(m.seat, m.label) for m in got], [(2, "debug_zh"), (None, "report_bug")])
        now[0] = 61.0
        self.assertTrue(gate.allow(2))


# --------------------------------------------------------------------------
# Scrubber
# --------------------------------------------------------------------------

class TestScrubber(unittest.TestCase):
    def scrubber(self) -> fr.Scrubber:
        return fr.Scrubber(environ={"USERNAME": "alice", "MY_API_TOKEN": ENV_SECRET, "SESSIONNAME": "Console",
                                    "USERPROFILE": r"C:\Users\alice"}, include_host_identity=False)

    def test_everything_sensitive_is_removed(self) -> None:
        s = self.scrubber()
        clean, counts = s.scrub(dirty_text())
        for secret in (SECRET_GH, SECRET_PAT, SECRET_BEARER, SECRET_JWT, STEAM_ID, STEAM_KEY, ENV_SECRET,
                       "plainSecret123", "hunter2xyz", "k-998877", "player.one@example.com", "pw123", "dave",
                       "erin", *PRIVATE_IPS, *USER_NAMES, "fe80::1c2b", "2001:db8::42"):
            with self.subTest(secret=secret):
                self.assertNotIn(secret, clean)
        for kept in ("127.0.0.1:7777", "::1", "03:11:36", "v1.0.125", "Main.lua:169", "guest.lua:120",
                     "viewGuard errors=0", r"C:\Users\<user>\AppData", r"C:\\Users\\<user>\\Documents", "<ipv4>:20202",
                     "<ipv6>", "<github-token>", "Bearer <token>", "<jwt>", "<steamid>", "<steam-key>", "<email>",
                     "GITHUB_TOKEN=<redacted>"):
            with self.subTest(kept=kept):
                self.assertIn(kept, clean)
        for rule in ("windows_user_dir", "posix_user_dir", "ipv4", "ipv6", "github_token", "bearer", "jwt",
                     "steam_id", "steam_web_key", "secret_assignment", "email", "url_credentials", "env_literal"):
            self.assertGreater(counts.get(rule, 0), 0, rule)

    def test_idempotent_residual_check(self) -> None:
        s = self.scrubber()
        clean = s.scrub_text(dirty_text())
        self.assertEqual(s.findings(clean), {})
        self.assertEqual(s.scrub_text(clean), clean)
        self.assertTrue(s.findings(dirty_text()))

    def test_ordinary_words_survive_identity_literals(self) -> None:
        s = fr.Scrubber(environ={"USERNAME": "guest", "SESSIONNAME": "Console", "COMPUTERNAME": "DESKTOP-H2T9"},
                        include_host_identity=False)
        clean = s.scrub_text("guest window on Console, host DESKTOP-H2T9 ok; C:\\Users\\guest\\x")
        self.assertIn("guest window on Console", clean)
        self.assertNotIn("DESKTOP-H2T9", clean)
        self.assertIn("C:\\Users\\<user>\\x", clean)
        self.assertEqual(s.findings(clean), {})

    def test_private_key_block(self) -> None:
        text = "a\n-----BEGIN OPENSSH PRIVATE KEY-----\nb3BlbnNzaC1rZXktdjEAAAA\n-----END OPENSSH PRIVATE KEY-----\nz"
        clean = fr.Scrubber(environ={}, include_host_identity=False).scrub_text(text)
        self.assertEqual(clean, "a\n<private-key>\nz")

    def test_json_redaction_tallies_survive_scrubbing(self) -> None:
        s = fr.Scrubber(environ={}, include_host_identity=False)
        raw = json.dumps({"redactions": {"github_token": 1, "secret_assignment": 2}, "has_token": True, "pw": None})
        clean, counts = s.scrub(raw)
        self.assertEqual(counts, {})
        self.assertEqual(json.loads(clean), json.loads(raw))
        self.assertEqual(s.findings(clean), {})


# --------------------------------------------------------------------------
# Flight Recorder
# --------------------------------------------------------------------------

LUA_LOG = "\n".join([
    "[INFO] Hades2Together loaded generation=3",
    "[ERROR] plugins/client/guest.lua:120: attempt to index a nil value (field 'Hero')",
    "stack traceback:",
    "\tplugins/client/guest.lua:120: in function 'update'",
    "\tplugins/reload.lua:40: in function <plugins/reload.lua:30>",
    "[ERROR] plugins/client/guest.lua:120: attempt to index a nil value (field 'Hero')",
    f"[INFO] reconnect peer {PRIVATE_IPS[0]}",
    f"[INFO] auth Bearer {SECRET_BEARER} user C:\\Users\\alice\\Saved Games is not read",
    f"[INFO] steam {STEAM_ID} token={SECRET_GH}",
])


class FlightRecorderFixture(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory(prefix="h2t-d121-fr-")
        self.tmp = Path(self._tmp.name)
        self.repo = self.tmp / "repo"
        write(self.repo / "src" / "client" / "guest.lua", "-- guest\n")
        write(self.repo / "src" / "reload.lua", "-- reload\n")
        write(self.repo / "thunderstore.toml", '[package]\nversionNumber = "9.9.9"\n')
        self.root = self.tmp / "trio"
        write(self.root / "server" / "profile" / "Hades2Together" / "status.txt",
              f"seat 1 name=Melinoe ip={PRIVATE_IPS[1]} room=F_Combat01\nhooks names=33\n")
        write(self.root / "guest2" / "profile" / "Hades2Together" / "view-status.txt",
              "ownSeat seat=2 err=0.3\nviewGuard errors=0\nprofile C:\\Users\\alice\\AppData\\Roaming\n")
        logdir = self.root / "package" / "guest2" / "Ship" / "ReturnOfModding"
        write(logdir / "LogOutput.log", LUA_LOG + "\n")
        write(logdir / "LogOutput.log.1", "[INFO] older run\n")
        write(self.root / "Saved Games" / "Hades II" / "status.txt", "SAVEDGAMES_MARKER\n")
        write(self.root / "package" / "Content" / "Game" / "Text" / "status.txt", "CONTENT_MARKER\n")
        write(self.root / "package" / "Content" / "Game" / "Text" / "HelpText.en.sjson", "CONTENT_MARKER\n")
        snaps = self.root / "snaps"
        for i in range(1, 8):
            p = write(snaps / f"snap-{i:03d}.json", json.dumps({"tick": i, "peer": PRIVATE_IPS[0]}))
            os.utime(p, (1_700_000_000 + i, 1_700_000_000 + i))
        write(snaps / "texture.png", "PNG_MARKER")
        self.scrubber = fr.Scrubber(environ={"USERNAME": "alice"}, include_host_identity=False)

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def recorder(self, **kw: Any) -> fr.FlightRecorder:
        return fr.FlightRecorder(repo_root=self.repo, scrubber=self.scrubber, max_snapshots=3,
                                 clock=lambda: FIXED_NOW, **kw)


class TestFlightRecorder(FlightRecorderFixture):
    def test_discover_capture_scrub_and_suspects(self) -> None:
        rec = self.recorder()
        rec.discover(self.root)
        rec.add_text("player-report.txt", f"door stuck, my ip {PRIVATE_IPS[2]}", role="report")
        b = rec.capture()
        roles = sorted(f.role for f in b.files)
        self.assertEqual(roles.count("authority-status"), 1)
        self.assertEqual(roles.count("view-status"), 1)
        self.assertEqual(roles.count("lua-log"), 2)
        self.assertEqual(roles.count("snapshot"), 3)
        snap_names = sorted(f.arcname for f in b.files if f.role == "snapshot")
        self.assertEqual(snap_names, ["snapshot/snap-005.json", "snapshot/snap-006.json", "snapshot/snap-007.json"])
        self.assertTrue(b.clean)
        self.assertEqual(b.residual_findings, {})
        blob = json.dumps(b.summary(), ensure_ascii=False) + "".join(f.text for f in b.files)
        for bad in ("SAVEDGAMES_MARKER", "CONTENT_MARKER", "PNG_MARKER", SECRET_BEARER, SECRET_GH, STEAM_ID,
                    *PRIVATE_IPS, "alice"):
            self.assertNotIn(bad, blob, bad)
        reasons = " ".join(s["reason"] for s in b.skipped)
        self.assertIn("pruned folder: Saved Games", reasons)
        self.assertIn("pruned folder: Content", reasons)
        sigs = [e["signature"] for e in b.lua_errors]
        self.assertTrue(any("attempt to index a nil value" in s for s in sigs))
        top = next(e for e in b.lua_errors if "attempt to index" in e["signature"])
        self.assertEqual(top["count"], 2)
        self.assertFalse(any("viewGuard errors=0" in e["message"] for e in b.lua_errors))
        self.assertEqual(b.suspects[0]["path"], "src/client/guest.lua")
        self.assertEqual(b.suspects[0]["line"], 120)
        self.assertIn("src/reload.lua", {s["path"] for s in b.suspects})
        self.assertEqual(b.version.get("mod_version"), "9.9.9")
        self.assertTrue(b.bundle_id.startswith("fr-20261204T120000Z-"))

    def test_write_is_atomic_and_zip_is_scrubbed(self) -> None:
        rec = self.recorder()
        rec.discover(self.root)
        b = rec.capture()
        out = self.tmp / "out"
        paths = fr.FlightRecorder.write(b, out, make_zip=True)
        self.assertTrue(Path(paths["summary"]).is_file())
        self.assertEqual([p.name for p in out.iterdir() if ".tmp" in p.name], [])
        summary = fr.load_summary(paths["dir"])
        self.assertEqual(summary["bundle_id"], b.bundle_id)
        with zipfile.ZipFile(paths["zip"]) as zf:
            names = zf.namelist()
            self.assertIn(f"{b.bundle_id}/summary.json", names)
            self.assertTrue(all(n.endswith((".txt", ".log", ".1", ".json", ".md")) for n in names), names)
            for n in names:
                data = zf.read(n).decode("utf-8")
                self.assertFalse(data.startswith("\ufeff"))
                for bad in (SECRET_BEARER, SECRET_GH, STEAM_ID, PRIVATE_IPS[0], "alice"):
                    self.assertNotIn(bad, data, f"{bad} in {n}")
        for p in Path(paths["dir"]).rglob("*"):
            if p.is_file():
                self.assertFalse(p.read_bytes().startswith(b"\xef\xbb\xbf"), p.name)

    def test_forbidden_sources_are_refused(self) -> None:
        rec = self.recorder()
        self.assertFalse(rec.add_file(self.root / "Saved Games" / "Hades II" / "status.txt"))
        self.assertFalse(rec.add_file(self.root / "snaps" / "texture.png"))
        self.assertIn("refusing to pack game asset", rec.skipped[-1]["reason"])
        self.assertFalse(rec.add_file(self.root / "package" / "Content" / "Game" / "Text" / "status.txt"))
        self.assertEqual(rec.capture().files, [])
        with self.assertRaises(fr.ForbiddenSourceError):
            rec.add_snapshot_dir(self.root / "Saved Games" / "Hades II")
        with self.assertRaises(fr.ForbiddenSourceError):
            rec.discover(self.root / "Saved Games")
        with self.assertRaises(fr.ForbiddenSourceError):
            fr.check_source(Path("D:/Steam/steamapps/common/Hades II/Content/Packages/1080p/GUI.pkg"))

    def test_tail_truncation(self) -> None:
        big = write(self.tmp / "big" / "LogOutput.log", "".join(f"line {i}\n" for i in range(5000)))
        rec = self.recorder(max_bytes=1024)
        rec.add_file(big)
        f = rec.capture().files[0]
        self.assertTrue(f.truncated)
        self.assertIn("line 4999", f.text)
        self.assertNotIn("line 0\n", f.text)

    def test_unclean_bundle_is_not_written(self) -> None:
        b = self.recorder().capture()
        b.residual_findings = {"ipv4": 1}
        with self.assertRaises(fr.UnsafeContentError):
            fr.FlightRecorder.write(b, self.tmp / "never")
        self.assertFalse((self.tmp / "never" / b.bundle_id).exists())


# --------------------------------------------------------------------------
# Pipeline (real local bare remote, mocked gh)
# --------------------------------------------------------------------------

def _inproc_run_cmd(self_pl: pl.DebugTriagePipeline, cmd: tuple[str, ...] | list[str], cwd: Path) -> tuple[int, str]:
    """Fast in-process unittest runner for PipelineFixture gate commands; preserves exact pass/fail semantics."""
    argv = list(cmd)
    if len(argv) >= 3 and argv[0] == "{py}" and argv[1:3] == ["-m", "unittest"]:
        cwd_str = str(cwd)
        tests_str = str(cwd / "tests")
        stale_names = {"calc", "test_regress_add", "test_calc_smoke", "test_smoke"}
        for name in list(sys.modules):
            if name in stale_names or (name.startswith("test_") and name not in _ORIG_TEST_MODULES):
                sys.modules.pop(name, None)
        old_path = list(sys.path)
        old_dont_write_bytecode = sys.dont_write_bytecode
        sys.dont_write_bytecode = True
        sys.path[:0] = [cwd_str, tests_str]
        importlib.invalidate_caches()
        buf = io.StringIO()
        try:
            loader = unittest.TestLoader()
            if len(argv) >= 5 and argv[3] == "discover" and argv[4] == "-s":
                target_dir = cwd / argv[5]
                suite = loader.discover(start_dir=str(target_dir))
            else:
                suite = unittest.TestSuite()
                for rel in argv[3:]:
                    tp = (cwd / rel).resolve()
                    if tp.is_file():
                        suite.addTests(loader.discover(start_dir=str(tp.parent), pattern=tp.name))
                    else:
                        buf.write(f"ERROR: test file not found: {rel}\n")
                        return 1, buf.getvalue()
            res = unittest.TextTestRunner(stream=buf, verbosity=1).run(suite)
            return (0 if res.wasSuccessful() else 1), buf.getvalue()
        finally:
            sys.dont_write_bytecode = old_dont_write_bytecode
            sys.path[:] = old_path
            for name in list(sys.modules):
                if name in stale_names or (name.startswith("test_") and name not in _ORIG_TEST_MODULES):
                    sys.modules.pop(name, None)
    return _ORIG_RUN_CMD(self_pl, cmd, cwd)


_ORIG_RUN_CMD = pl.DebugTriagePipeline._run_cmd
_ORIG_TEST_MODULES = frozenset(m for m in sys.modules if m.startswith("test_"))


@unittest.skipUnless(HAS_GIT, "git not available")
class PipelineFixture(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls._class_tmp = tempfile.TemporaryDirectory(prefix="h2t-d121-tmpl-")
        tmp = Path(cls._class_tmp.name)
        cls._tmpl_env = hermetic_env(tmp)
        with mock.patch.dict(os.environ, cls._tmpl_env):
            cls._tmpl_remote = tmp / "fork.git"
            run_git("init", "-q", "--bare", "-b", "main", cls._tmpl_remote.as_posix(), cwd=tmp)
            cls._tmpl_work = tmp / "work"
            cls._tmpl_work.mkdir()
            run_git("init", "-q", "-b", "main", cwd=cls._tmpl_work)
            write(cls._tmpl_work / "calc.py", BUGGY_CALC)
            write(cls._tmpl_work / "tests" / "test_calc_smoke.py",
                  "import unittest\n\nimport calc\n\n\nclass Smoke(unittest.TestCase):\n"
                  "    def test_mul(self):\n        self.assertEqual(calc.mul(2, 3), 6)\n")
            write(cls._tmpl_work / ".gitignore", "__pycache__/\n")
            run_git("add", "-A", cwd=cls._tmpl_work)
            run_git("commit", "-q", "-m", "init", cwd=cls._tmpl_work)
            run_git("remote", "add", "origin", cls._tmpl_remote.as_posix(), cwd=cls._tmpl_work)
            run_git("push", "-q", "origin", "main", cwd=cls._tmpl_work)
            cls._tmpl_head = run_git("rev-parse", "HEAD", cwd=cls._tmpl_work).strip()

    @classmethod
    def tearDownClass(cls) -> None:
        cls._class_tmp.cleanup()

    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory(prefix="h2t-d121-pl-")
        self.tmp = Path(self._tmp.name)
        self._env = mock.patch.dict(os.environ, hermetic_env(self.tmp))
        self._env.start()
        self._gate_patch = mock.patch.object(pl.DebugTriagePipeline, "_run_cmd", _inproc_run_cmd)
        self._gate_patch.start()
        self.remote = self.tmp / "fork.git"
        self.work = self.tmp / "work"
        shutil.copytree(self._tmpl_remote, self.remote)
        shutil.copytree(self._tmpl_work, self.work)
        git_cfg = self.work / ".git" / "config"
        git_cfg.write_text(
            git_cfg.read_text(encoding="utf-8").replace(self._tmpl_remote.as_posix(), self.remote.as_posix()),
            encoding="utf-8",
        )
        self.head = self._tmpl_head
        self.state = self.tmp / "state"
        self.gh = FakeGh()
        self.summary = {**pl.empty_summary(), "bundle_id": "fr-test", "lua_errors": [], "suspects": [
            {"path": "calc.py", "line": 2, "hits": 3, "raw": "calc.py", "signature": "x"}]}

    def tearDown(self) -> None:
        self._gate_patch.stop()
        self._env.stop()
        self._tmp.cleanup()

    def cfg(self, profile: str | None = None, **kw: Any) -> pl.PipelineConfig:
        base = dict(repo_root=self.work, fork_owner="forkuser", push_remote="origin", gate_commands=GATE,
                    gate_timeout=120, state_dir=self.state, work_root=self.tmp / "wt",
                    git_name="H2T Debug Agent", git_email="debug@test.invalid", max_submissions_per_hour=100)
        if profile:
            base.update(kw)
            return pl.PipelineConfig.for_profile(profile, **base)
        base.update(mode="autofix_pr", upload="yes")
        base.update(kw)
        return pl.PipelineConfig(**base)

    def pipeline(self, solver: pl.Solver | None = None, prompter: Any = None, environ: Any = None,
                 gh: pl.GhClient | None = None, profile: str | None = None, **kw: Any) -> pl.DebugTriagePipeline:
        scrubber = fr.Scrubber()
        gh = gh or pl.GhClient(["gh"], runner=self.gh, scrubber=scrubber)
        return pl.DebugTriagePipeline(self.cfg(profile, **kw), solver=solver, gh=gh, scrubber=scrubber,
                                      clock=lambda: FIXED_NOW, prompter=prompter, environ=environ or {})

    def remote_heads(self) -> str:
        return run_git("ls-remote", "--heads", str(self.remote), cwd=self.tmp)

    def assert_main_untouched(self) -> None:
        self.assertEqual(run_git("rev-parse", "HEAD", cwd=self.work).strip(), self.head)
        self.assertEqual(run_git("status", "--porcelain", "--untracked-files=all", cwd=self.work), "")
        self.assertEqual(len(run_git("worktree", "list", "--porcelain", cwd=self.work).split("worktree ")) - 1, 1)

    def local_autofix_branches(self) -> list[str]:
        return run_git("branch", "--list", "autofix/*", "--format=%(refname:short)", cwd=self.work).split()


class TestPipelinePR(PipelineFixture):
    def test_fix_gate_and_draft_pr_to_upstream_from_fork(self) -> None:
        solver = pl.MockSolver(fix_plan())
        report = f"门打不开 add 算错了 C:\\Users\\alice\\h2t token={SECRET_GH} peer {PRIVATE_IPS[0]}"
        r = self.pipeline(solver).run(report, self.summary, source="voice", seat=2)
        self.assertEqual((r.outcome, r.exit_code), ("pr_submitted", 0), r.message)
        states = [h["state"] for h in r.history]
        self.assertEqual(states, ["received", "captured", "deduped", "solving", "patched", "gating", "gate_passed",
                                  "submitting_pr", "pr_submitted"])
        checks = {c["name"]: c["ok"] for c in r.gate["checks"]}
        for name in ("regression_test_added", "has_fix", "minimal_patch", "diff_secrets", "red_without_fix",
                     "green_with_fix"):
            self.assertTrue(checks[name], name)
        self.assertTrue(any(k.startswith("gate: ") and v for k, v in checks.items()))
        # context handed to the solver: privileged, scrubbed, isolated
        ctx = solver.calls[0]
        self.assertNotEqual(ctx.worktree.resolve(), self.work.resolve())
        self.assertNotIn(SECRET_GH, ctx.report)
        self.assertNotIn("alice", ctx.report)
        # gh: login probe + dedupe searches first, then exactly one Draft PR against upstream with fork head
        kinds = [c[:2] for c in self.gh.calls]
        self.assertEqual(kinds[:3], [["auth", "status"], ["pr", "list"], ["issue", "list"]])
        creates = self.gh.creates("pr")
        self.assertEqual(len(creates), 1)
        args = creates[0]
        self.assertIn("--draft", args)
        self.assertEqual(args[args.index("--repo") + 1], "MuGdxy/Hades2Together")
        self.assertEqual(args[args.index("--head") + 1], f"forkuser:{r.branch}")
        self.assertEqual(self.gh.creates("issue"), [])
        body = self.gh.bodies[0]
        self.assertIn(r.fingerprint, body)
        self.assertIn("red_without_fix", body)
        for bad in (SECRET_GH, PRIVATE_IPS[0], "alice"):
            self.assertNotIn(bad, body)
        self.assertTrue(r.pr_url.endswith("/pull/101"))
        # the branch was pushed to the (bare) fork remote and carries the new regression test
        self.assertIn(f"refs/heads/{r.branch}", self.remote_heads())
        files = run_git("show", "--name-status", "--format=%s", r.branch, cwd=self.work)
        self.assertIn("A\ttests/test_regress_add.py", files)
        self.assertIn("M\tcalc.py", files)
        self.assertEqual(run_git("show", f"{r.branch}:calc.py", cwd=self.work).replace("\r\n", "\n"), FIXED_CALC)
        self.assert_main_untouched()
        self.assertEqual(len(pl.Ledger(self.state).entries()), 1)

    def test_existing_upstream_pr_stops_before_solving(self) -> None:
        self.gh.existing_pr = True
        solver = pl.MockSolver(fix_plan())
        r = self.pipeline(solver).run("调试助手 add 算错了", self.summary)
        self.assertEqual((r.outcome, r.exit_code), ("duplicate", 4))
        self.assertIn("/pr/7", r.duplicate_of)
        self.assertEqual(solver.calls, [])
        self.assertEqual(self.gh.creates("pr"), [])
        self.assertNotIn("autofix/", self.remote_heads())
        self.assert_main_untouched()

    def test_local_ledger_prevents_resubmission(self) -> None:
        first = self.pipeline(pl.MockSolver(fix_plan())).run("add 算错了 again", self.summary)
        self.assertEqual(first.outcome, "pr_submitted", first.message)
        second = self.pipeline(pl.MockSolver(fix_plan())).run("add 算错了 again", self.summary)
        self.assertEqual((second.outcome, second.exit_code), ("duplicate", 4))
        self.assertEqual(second.duplicate_of, first.pr_url)
        self.assertEqual(len(self.gh.creates("pr")), 1)

    def test_existing_issue_is_referenced_by_the_pr(self) -> None:
        self.gh.existing_issue = True
        r = self.pipeline(pl.MockSolver(fix_plan())).run("add 算错了 issue ref", self.summary)
        self.assertEqual(r.outcome, "pr_submitted", r.message)
        self.assertIn("Refs #7", self.gh.bodies[0])

    def test_rate_limit(self) -> None:
        ledger = pl.Ledger(self.state)
        for i in range(3):
            ledger.record({"ts": FIXED_NOW.timestamp() - 60, "kind": "issue", "fingerprint": f"h2tfp-{i:012d}"})
        r = self.pipeline(pl.MockSolver(fix_plan()), max_submissions_per_hour=3).run("新问题", self.summary)
        self.assertEqual((r.outcome, r.exit_code), ("rate_limited", 9))
        self.assertEqual(self.gh.api_calls(), [])


class TestPipelineDegrade(PipelineFixture):
    def test_failing_fix_degrades_to_issue(self) -> None:
        r = self.pipeline(pl.MockSolver(fix_plan(calc=WRONG_FIX_CALC))).run(
            f"add 结果不对 peer {PRIVATE_IPS[1]}", self.summary)
        self.assertEqual((r.outcome, r.exit_code), ("issue_submitted", 3), r.message)
        self.assertIn("gate_failed", [h["state"] for h in r.history])
        checks = {c["name"]: c["ok"] for c in r.gate["checks"]}
        self.assertTrue(checks["red_without_fix"])
        self.assertFalse(checks["green_with_fix"])
        self.assertEqual(self.gh.creates("pr"), [])
        self.assertEqual(len(self.gh.creates("issue")), 1)
        body = self.gh.bodies[0]
        for part in ("## Player report", "green_with_fix", "## Suspect locations", "`calc.py:2`",
                     "## Reproduction steps", "call calc.add(2, 3)", "Attempted patch", r.fingerprint):
            self.assertIn(part, body)
        self.assertNotIn(PRIVATE_IPS[1], body)
        self.assertNotIn("autofix/", self.remote_heads())
        self.assertEqual(self.local_autofix_branches(), [])
        self.assert_main_untouched()

    def test_cannot_fix_opens_issue(self) -> None:
        r = self.pipeline(pl.NullSolver()).run("Boss 血条在访客窗口消失", self.summary)
        self.assertEqual((r.outcome, r.exit_code), ("issue_submitted", 3), r.message)
        self.assertIn("unfixable", [h["state"] for h in r.history])
        self.assertTrue(r.issue_url.endswith("/issues/101"))
        self.assertEqual(len(self.gh.creates("issue")), 1)
        self.assertEqual(self.local_autofix_branches(), [])
        self.assert_main_untouched()

    def test_existing_issue_prevents_issue_spam(self) -> None:
        self.gh.existing_issue = True
        r = self.pipeline(pl.NullSolver()).run("Boss 血条在访客窗口消失", self.summary)
        self.assertEqual((r.outcome, r.exit_code), ("duplicate", 4))
        self.assertEqual(self.gh.creates("issue"), [])

    def test_policy_gate_rejections(self) -> None:
        cases = [
            ("no regression test", fix_plan(test=None), {}, "regression_test_added"),
            ("over-modification", fix_plan(), {"max_changed_files": 1}, "minimal_patch"),
            ("test does not reproduce", fix_plan(test=WEAK_TEST), {}, "red_without_fix"),
            ("secret in diff", fix_plan(extra={"config.py": f"TOKEN = '{SECRET_GH}'\n"}), {}, "diff_secrets"),
            ("game asset", fix_plan(extra={"GUI.sjson": "{}\n"}), {}, "no_assets_or_binaries"),
            ("deletes a test", fix_plan(extra={"tests/test_calc_smoke.py": None}), {}, "no_test_deletion"),
        ]
        for i, (label, plan, kw, failing) in enumerate(cases):
            with self.subTest(label=label):
                r = self.pipeline(pl.MockSolver(plan), **kw).run(f"policy case {i} {label}", self.summary)
                self.assertEqual(r.outcome, "issue_submitted", r.message)
                failed = [c["name"] for c in r.gate["checks"] if not c["ok"]]
                self.assertIn(failing, failed)
        self.assertEqual(self.gh.creates("pr"), [])
        self.assertNotIn("autofix/", self.remote_heads())
        self.assertEqual(self.local_autofix_branches(), [])
        self.assert_main_untouched()

    def test_solver_path_escape_is_an_error(self) -> None:
        r = self.pipeline(pl.MockSolver(fix_plan(extra={"../evil.py": "x = 1\n"}))).run("escape", self.summary)
        self.assertEqual((r.outcome, r.exit_code), ("error", 1))
        self.assertEqual(list(self.tmp.rglob("evil.py")), [])
        self.assertEqual(self.gh.creates("pr") + self.gh.creates("issue"), [])
        self.assertEqual(self.local_autofix_branches(), [])

    def test_solver_touching_main_checkout_is_refused(self) -> None:
        work = self.work

        def bad(ctx: pl.SolverContext) -> pl.SolverResult:
            write(work / "calc.py", FIXED_CALC)
            return pl.SolverResult.from_dict(fix_plan())

        r = self.pipeline(pl.MockSolver(bad)).run("main checkout edit", self.summary)
        run_git("checkout", "--", "calc.py", cwd=self.work)
        self.assertEqual(r.outcome, "issue_submitted")
        self.assertEqual(r.solver["status"], "refused")


class TestPipelineSafety(PipelineFixture):
    def test_dry_run_has_zero_side_effects(self) -> None:
        heads_before = self.remote_heads()
        r = self.pipeline(pl.MockSolver(fix_plan()), dry_run=True).run("dry run add 算错了", self.summary)
        self.assertEqual((r.outcome, r.exit_code), ("pr_planned", 0), r.message)
        self.assertTrue(r.dry_run)
        self.assertEqual(self.gh.calls, [])
        self.assertEqual(self.remote_heads(), heads_before)
        self.assertEqual(self.local_autofix_branches(), [])
        self.assertFalse(self.state.exists())
        self.assert_main_untouched()
        flat = [" ".join(step) for step in r.plan]
        self.assertTrue(any("pr create --draft" in s for s in flat), flat)
        self.assertTrue(any(s.startswith("git push origin") for s in flat), flat)
        r2 = self.pipeline(pl.NullSolver(), dry_run=True).run("dry run issue", self.summary)
        self.assertEqual((r2.outcome, r2.exit_code), ("issue_planned", 3))
        self.assertEqual(self.gh.calls, [])
        self.assertFalse(self.state.exists())

    def test_upload_consent_gate_then_submit_pr(self) -> None:
        r = self.pipeline(pl.MockSolver(fix_plan()), upload="ask").run("confirm add", self.summary)
        self.assertEqual((r.outcome, r.exit_code), ("awaiting_confirmation", 5), r.message)
        self.assertEqual(self.gh.creates("pr"), [])
        self.assertNotIn("autofix/", self.remote_heads())
        self.assertEqual(self.local_autofix_branches(), [r.branch])
        gate_file = Path(r.saved["gate"])
        gate = pl.GateReport.from_dict(json.loads(gate_file.read_text(encoding="utf-8")))
        self.assertTrue(gate.passed)
        later = self.pipeline(upload="ask").submit_gated_pr(gate)
        self.assertEqual(later.outcome, "awaiting_confirmation")
        ok = self.pipeline(upload="ask", prompter=pl.StaticPrompter(upload=True)).submit_gated_pr(gate)
        self.assertEqual((ok.outcome, ok.exit_code), ("pr_submitted", 0), ok.message)
        self.assertIn(f"refs/heads/{r.branch}", self.remote_heads())
        self.assertIn("--draft", self.gh.creates("pr")[0])
        # a gate report that does not match the branch tip is refused
        gate.head_sha = "0" * 40
        bad = self.pipeline().submit_gated_pr(gate)
        self.assertEqual((bad.outcome, bad.exit_code), ("unsafe", 6))

    def test_player_role_is_refused(self) -> None:
        r = self.pipeline(pl.MockSolver(fix_plan()), environ={"H2T_AGENT_ROLE": "player"}).run("调试助手", self.summary)
        self.assertEqual((r.outcome, r.exit_code), ("forbidden_role", 8))
        self.assertEqual(self.gh.calls, [])

    def test_unclean_bundle_is_refused(self) -> None:
        dirty = {**self.summary, "clean": False, "residual_findings": {"ipv4": 1}}
        r = self.pipeline(pl.MockSolver(fix_plan())).run("x", dirty)
        self.assertEqual((r.outcome, r.exit_code), ("unsafe", 6))
        leaked = {**self.summary, "status_excerpts": {"a": [f"ip {PRIVATE_IPS[0]}"]}}
        r2 = self.pipeline(pl.MockSolver(fix_plan())).run("x", leaked)
        self.assertEqual(r2.outcome, "unsafe")
        self.assertEqual(self.gh.calls, [])

    def test_issue_body_is_scrubbed_inside_gh_client(self) -> None:
        r = self.pipeline().submit_issue(f"crash at {PRIVATE_IPS[2]}", f"see C:\\Users\\alice\\x {SECRET_JWT}")
        self.assertEqual(r.outcome, "issue_submitted", r.message)
        args = self.gh.creates("issue")[0]
        self.assertNotIn(PRIVATE_IPS[2], args[args.index("--title") + 1])
        for bad in ("alice", SECRET_JWT):
            self.assertNotIn(bad, self.gh.bodies[0])
        self.assertIn(r.fingerprint, self.gh.bodies[0])

    def test_illegal_transition_raises(self) -> None:
        m = pl._Machine(pl.TriageResult(), lambda: FIXED_NOW)
        with self.assertRaises(pl.TransitionError):
            m.go(pl.State.SUBMITTING_PR)


class TestTokenModeGate(PipelineFixture):
    """Lead 2026-12-04: the expensive solver never runs without the player's explicit consent."""

    def test_default_ask_never_calls_the_solver(self) -> None:
        solver = pl.MockSolver(fix_plan())
        r = self.pipeline(solver, profile="player").run("调试助手 add 算错了 ask", self.summary)
        self.assertEqual((r.outcome, r.exit_code, r.state), ("awaiting_mode", 5, "awaiting_mode"))
        self.assertEqual(solver.calls, [])
        self.assertNotIn("solving", [h["state"] for h in r.history])
        self.assertIn("issue-only", r.message)
        self.assertIn("autofix-pr", r.message)
        self.assertEqual(self.local_autofix_branches(), [])
        self.assertEqual(self.gh.creates("pr") + self.gh.creates("issue"), [])
        saved = fr.load_summary(r.saved["bundle"])
        self.assertEqual(saved["bundle_id"], "fr-test")
        self.assert_main_untouched()
        # an unanswered question is still "no consent"
        asked = pl.StaticPrompter(mode=None)
        r2 = self.pipeline(solver, profile="player", prompter=asked).run("调试助手 add 算错了 ask", self.summary)
        self.assertEqual(r2.outcome, "awaiting_mode")
        self.assertEqual(len(asked.mode_questions), 1)
        self.assertEqual(set(asked.mode_questions[0]["options"]), {"issue_only", "autofix_pr"})
        self.assertEqual(solver.calls, [])

    def test_issue_only_choice_has_zero_solver_calls(self) -> None:
        solver = pl.MockSolver(fix_plan())
        prompter = pl.StaticPrompter(mode="issue_only", upload=True)
        r = self.pipeline(solver, profile="player", prompter=prompter).run("issue only please", self.summary)
        self.assertEqual((r.outcome, r.exit_code, r.mode), ("issue_submitted", 3, "issue_only"), r.message)
        self.assertEqual(solver.calls, [])
        self.assertNotIn("solving", [h["state"] for h in r.history])
        self.assertEqual(len(self.gh.creates("issue")), 1)
        self.assertEqual(self.local_autofix_branches(), [])
        r2 = self.pipeline(solver, mode="issue_only").run("configured issue only", self.summary)
        self.assertEqual(r2.outcome, "issue_submitted")
        self.assertEqual(solver.calls, [])

    def test_autofix_choice_runs_the_solver(self) -> None:
        solver = pl.MockSolver(fix_plan())
        prompter = pl.StaticPrompter(mode="autofix_pr", upload=True)
        r = self.pipeline(solver, profile="player", prompter=prompter).run("autofix please", self.summary)
        self.assertEqual((r.outcome, r.mode), ("pr_submitted", "autofix_pr"), r.message)
        self.assertEqual(len(solver.calls), 1)
        self.assertEqual(len(prompter.upload_questions), 1)

    def test_dry_run_ask_saves_nothing(self) -> None:
        r = self.pipeline(pl.MockSolver(fix_plan()), profile="player", dry_run=True).run("dry ask", self.summary)
        self.assertEqual(r.outcome, "awaiting_mode")
        self.assertFalse(self.state.exists())
        self.assertEqual(self.gh.calls, [])

    def test_developer_profile_is_fully_automatic(self) -> None:
        solver = pl.MockSolver(fix_plan())
        r = self.pipeline(solver, profile="developer").run("dev hunting add", self.summary)
        self.assertEqual((r.outcome, r.exit_code, r.profile, r.mode, r.upload),
                         ("pr_submitted", 0, "developer", "autofix_pr", "yes"), r.message)
        self.assertEqual(len(solver.calls), 1)
        self.assertIn(f"refs/heads/{r.branch}", self.remote_heads())
        with self.assertRaises(ValueError):
            pl.PipelineConfig.for_profile("tester")


class TestUploadGateAndOfflineExport(PipelineFixture):
    def zip_texts(self, path: str) -> dict[str, str]:
        with zipfile.ZipFile(path) as zf:
            return {n.split("/", 1)[1]: zf.read(n).decode("utf-8") for n in zf.namelist()}

    def test_player_sees_scrubbed_preview_before_upload(self) -> None:
        prompter = pl.StaticPrompter(mode="issue_only", upload=None)
        report = f"crash C:\\Users\\alice\\x peer {PRIVATE_IPS[0]} steam {STEAM_ID} mail a.b@example.com"
        r = self.pipeline(profile="player", prompter=prompter).run(report, self.summary)
        self.assertEqual((r.outcome, r.exit_code), ("awaiting_confirmation", 5), r.message)
        shown = prompter.upload_questions[0]
        self.assertEqual(shown["kind"], "issue")
        for bad in ("alice", PRIVATE_IPS[0], STEAM_ID, "a.b@example.com"):
            self.assertNotIn(bad, shown["title"] + shown["body"])
        self.assertEqual(shown["body"], r.body)
        self.assertEqual(self.gh.creates("issue"), [])
        self.assertTrue(Path(r.saved["issue"]).is_file())

    def test_declined_upload_exports_anonymous_patch(self) -> None:
        prompter = pl.StaticPrompter(mode="autofix_pr", upload=False)
        r = self.pipeline(pl.MockSolver(fix_plan()), profile="player", prompter=prompter).run(
            f"add 算错了 from C:\\Users\\alice\\h2t", self.summary)
        self.assertEqual((r.outcome, r.exit_code, r.state), ("patch_exported", 10, "exported"), r.message)
        self.assertEqual(self.gh.creates("pr"), [])
        self.assertNotIn("autofix/", self.remote_heads())
        self.assertTrue(Path(r.export_path).name.startswith("patch-bundle-"))
        files = self.zip_texts(r.export_path)
        self.assertEqual(set(files), {f"{r.bug_id}.patch", "report.md", "README.txt", "summary.json"})
        patch = files[f"{r.bug_id}.patch"]
        self.assertIn("From: H2T Community Contributor <anonymous@hades2together.local>", patch)
        self.assertIn("Date: Fri, 04 Dec 2026 12:00:00 +0000", patch)
        blob = "".join(files.values())
        for bad in ("debug@test.invalid", "H2T Debug Agent <", "author@test.invalid", "Test Author", "alice",
                    str(self.tmp)):
            self.assertNotIn(bad, blob, bad)
        self.assertIn("QQ / Discord / KOOK", files["README.txt"])
        # the anonymous patch still applies cleanly to the base
        patch_file = write(self.tmp / "p.patch", patch)
        run_git("apply", "--check", str(patch_file), cwd=self.work)
        self.assert_main_untouched()

    def test_no_gh_account_exports_issue_bundle(self) -> None:
        self.gh.logged_in = False
        prompter = pl.StaticPrompter(mode="issue_only", upload=True)
        r = self.pipeline(profile="player", prompter=prompter).run(f"door broken {PRIVATE_IPS[1]}", self.summary)
        self.assertEqual((r.outcome, r.exit_code, r.offline), ("issue_exported", 11, True), r.message)
        self.assertEqual(self.gh.api_calls(), [])
        self.assertEqual(prompter.upload_questions, [])
        files = self.zip_texts(r.export_path)
        self.assertTrue(Path(r.export_path).name.startswith("issue-bundle-"))
        self.assertEqual(set(files), {"report.md", "summary.json", "summary.md", "README.txt"})
        self.assertIn(r.fingerprint, files["report.md"])
        self.assertNotIn(PRIVATE_IPS[1], "".join(files.values()))

    def test_gh_not_installed_exports_patch(self) -> None:
        gh = pl.GhClient([str(self.tmp / "no-such-gh.exe")], scrubber=fr.Scrubber())
        r = self.pipeline(pl.MockSolver(fix_plan()), gh=gh, upload="ask").run("no gh installed", self.summary)
        self.assertEqual((r.outcome, r.offline), ("patch_exported", True), r.message)
        self.assertTrue(Path(r.export_path).is_file())
        self.assertEqual(self.local_autofix_branches(), [])

    def test_export_from_saved_gate_report(self) -> None:
        r = self.pipeline(pl.MockSolver(fix_plan()), upload="ask").run("export later", self.summary)
        self.assertEqual(r.outcome, "awaiting_confirmation")
        gate = pl.GateReport.from_dict(json.loads(Path(r.saved["gate"]).read_text(encoding="utf-8")))
        exp = self.pipeline(upload="no").submit_gated_pr(gate)
        self.assertEqual((exp.outcome, exp.exit_code), ("patch_exported", 10), exp.message)
        self.assertEqual(self.gh.creates("pr"), [])
        rep = self.pipeline(upload="no").submit_issue("t", "body", summary=self.summary)
        self.assertEqual((rep.outcome, rep.exit_code), ("issue_exported", 11), rep.message)


# --------------------------------------------------------------------------
# CLI contract
# --------------------------------------------------------------------------

FAKE_GH_SCRIPT = r'''
import json, os, re, sys
args = sys.argv[1:]
with open(os.environ["FAKE_GH_LOG"], "a", encoding="utf-8") as fh:
    fh.write(json.dumps(args) + "\n")
if args[:2] == ["auth", "status"]:
    sys.exit(1 if os.environ.get("FAKE_GH_LOGGED_OUT") else 0)
if args[:2] in (["pr", "list"], ["issue", "list"]):
    print("[]")
elif args[:2] == ["issue", "create"]:
    print("https://github.com/MuGdxy/Hades2Together/issues/555")
elif args[:2] == ["pr", "create"]:
    print("https://github.com/MuGdxy/Hades2Together/pull/556")
else:
    sys.exit(3)
'''


def cli(*argv: str) -> tuple[int, str, str]:
    out, err = io.StringIO(), io.StringIO()
    with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
        code = da_cli.main(list(argv), out=out)
    return code, out.getvalue(), err.getvalue()


class TestCLI(FlightRecorderFixture):
    def test_help_and_usage_contract(self) -> None:
        for argv in ([], ["capture"], ["scrub"], ["triage"], ["submit-pr"], ["submit-issue"], ["export-patch"],
                     ["export-report"]):
            with self.subTest(argv=argv):
                code, out, _ = cli(*argv, "--help")
                self.assertEqual(code, 0)
                self.assertIn("usage:", out)
                self.assertIn("exit codes", out)
        self.assertEqual(cli("no-such-command")[0], 2)
        self.assertEqual(cli()[0], 2)
        self.assertEqual(cli("submit-pr")[0], 2)  # --gate-report is required

    def test_script_entrypoint(self) -> None:
        p = subprocess.run([sys.executable, str(TOOLS / "debug_agent" / "cli.py"), "--help"], capture_output=True,
                           text=True, encoding="utf-8", env=dict(os.environ, PYTHONDONTWRITEBYTECODE="1"))
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertIn("{capture,scrub,triage,submit-pr,submit-issue,export-patch,export-report}", p.stdout)
        # Verify real subprocess gate runner path once
        rc, out = _ORIG_RUN_CMD(
            pl.DebugTriagePipeline(pl.PipelineConfig(repo_root=self.repo, state_dir=self.tmp / "s")),
            ("{py}", "-c", "print('gate-subproc-ok')"),
            self.tmp,
        )
        self.assertEqual(rc, 0, out)
        self.assertIn("gate-subproc-ok", out)

    def test_scrub_json_and_check(self) -> None:
        dirty = write(self.tmp / "dirty.txt", dirty_text())
        code, out, _ = cli("scrub", str(dirty), "--json")
        self.assertEqual(code, 0)
        data = json.loads(out)
        self.assertTrue(data["clean"])
        for bad in (SECRET_GH, SECRET_JWT, PRIVATE_IPS[0], "alice"):
            self.assertNotIn(bad, data["text"])
        self.assertGreater(data["redactions"]["ipv4"], 0)
        self.assertEqual(cli("scrub", str(dirty), "--check")[0], 6)
        clean = write(self.tmp / "clean.txt", data["text"])
        code, out, _ = cli("scrub", str(clean), "--check", "--json")
        self.assertEqual((code, json.loads(out)["clean"]), (0, True))
        target = self.tmp / "scrubbed.txt"
        self.assertEqual(cli("scrub", str(dirty), "--out", str(target))[0], 0)
        self.assertNotIn(SECRET_GH, target.read_text(encoding="utf-8"))

    def test_capture_json(self) -> None:
        out_dir = self.tmp / "bundles"
        code, out, _ = cli("capture", "--root", str(self.root), "--repo", str(self.repo), "--out", str(out_dir),
                           "--zip", "--report", f"door stuck {PRIVATE_IPS[0]}", "--json")
        self.assertEqual(code, 0, out)
        data = json.loads(out)
        self.assertTrue(data["ok"])
        self.assertTrue(Path(data["paths"]["zip"]).is_file())
        self.assertTrue(data["summary"]["clean"])
        self.assertNotIn(PRIVATE_IPS[0], out)
        code, out, _ = cli("capture", "--snapshot-dir", str(self.root / "Saved Games"), "--json")
        self.assertEqual(code, 6)
        self.assertFalse(json.loads(out)["ok"])

    def test_triage_trigger_and_role_codes(self) -> None:
        code, out, _ = cli("triage", "--text", "nice dodge", "--json")
        self.assertEqual((code, json.loads(out)["outcome"]), (7, "no_trigger"))
        with mock.patch.dict(os.environ, {"H2T_AGENT_ROLE": "player"}):
            code, out, _ = cli("triage", "--button", "--json")
        self.assertEqual((code, json.loads(out)["outcome"]), (8, "forbidden_role"))

    @unittest.skipUnless(HAS_GIT, "git not available")
    def test_triage_profiles_and_offline_export_via_fake_gh(self) -> None:
        env = hermetic_env(self.tmp)
        log = self.tmp / "gh-log.jsonl"
        env["FAKE_GH_LOG"] = str(log)
        fake = write(self.tmp / "fake_gh.py", FAKE_GH_SCRIPT)
        work = self.tmp / "work"
        work.mkdir()
        remote = self.tmp / "fork.git"

        def gh_calls() -> list[list[str]]:
            if not log.exists():
                return []
            return [c for c in (json.loads(x) for x in log.read_text(encoding="utf-8").splitlines())
                    if c[:2] != ["auth", "status"]]

        with mock.patch.dict(os.environ, env), mock.patch.object(pl.DebugTriagePipeline, "_run_cmd", _inproc_run_cmd):
            run_git("init", "-q", "--bare", "-b", "main", str(remote), cwd=self.tmp)
            run_git("init", "-q", "-b", "main", cwd=work)
            write(work / "calc.py", BUGGY_CALC)
            write(work / "tests" / "test_smoke.py", "import unittest\n\n\nclass S(unittest.TestCase):\n"
                                                    "    def test_ok(self):\n        self.assertTrue(True)\n")
            run_git("add", "-A", cwd=work)
            run_git("commit", "-q", "-m", "init", cwd=work)
            run_git("remote", "add", "origin", str(remote), cwd=work)
            plan = write(self.tmp / "plan.json", json.dumps(fix_plan()))
            gate = json.dumps(list(GATE[0]))
            exports = self.tmp / "exports"
            common = ["--repo", str(work), "--gh", str(fake), "--state-dir", str(self.tmp / "state"),
                      "--export-dir", str(exports), "--json"]
            tri = [*common, "--work-root", str(self.tmp / "wt"), "--gate", gate]
            mock_solver = ["--solver", "mock", "--mock-plan", str(plan)]

            def raw_lines() -> int:
                return len(log.read_text(encoding="utf-8").splitlines()) if log.exists() else 0

            # player profile (default) without a decision: nothing expensive happens
            code, out, err = cli("triage", "--text", "调试助手 add 算错了", *mock_solver, *tri)
            data = json.loads(out)
            self.assertEqual((code, data["outcome"], data["profile"], data["mode"]), (5, "awaiting_mode", "player", "ask"))
            self.assertIsNone(data["solver"])
            self.assertTrue(Path(data["saved"]["bundle"]).is_file())

            # dry run of an authorised fix: no gh call at all
            before = raw_lines()
            code, out, err = cli("triage", "--text", "调试助手 add 算错了 dry", "--mode", "autofix-pr", *mock_solver,
                                 "--dry-run", *tri)
            self.assertEqual(code, 0, out + err)
            data = json.loads(out)
            self.assertEqual((data["outcome"], data["exit"], data["state"]), ("pr_planned", 0, "dry_run"))
            self.assertEqual(raw_lines(), before, "dry run must not call gh")

            # authorised fix, upload not yet confirmed (non-interactive) -> gate saved; export it for the community
            code, out, err = cli("triage", "--text", "调试助手 add 算错了 share", "--mode", "autofix-pr", *mock_solver,
                                 "--git-name", "Real Name", "--git-email", "real@example.com", *tri)
            data = json.loads(out)
            self.assertEqual((code, data["outcome"]), (5, "awaiting_confirmation"), out + err)
            self.assertEqual([c[:2] for c in gh_calls() if c[1] == "create"], [])
            code, out, err = cli("export-patch", "--gate-report", data["saved"]["gate"], *common)
            data = json.loads(out)
            self.assertEqual((code, data["outcome"]), (10, "patch_exported"), out + err)
            with zipfile.ZipFile(data["export_path"]) as zf:
                patch = next(zf.read(n).decode("utf-8") for n in zf.namelist() if n.endswith(".patch"))
            self.assertIn("anonymous@hades2together.local", patch)
            self.assertNotIn("real@example.com", patch)
            self.assertNotIn("Real Name", patch)

            # issue-only, explicit consent to upload -> real (fake) gh issue create
            code, out, err = cli("triage", "--button", "--text", "门打不开", "--root", str(self.root), "--mode",
                                 "issue-only", "--upload", "yes", *tri)
            self.assertEqual(code, 3, out + err)
            data = json.loads(out)
            self.assertEqual(data["outcome"], "issue_submitted")
            self.assertEqual(data["issue_url"], "https://github.com/MuGdxy/Hades2Together/issues/555")
            self.assertEqual([c[:2] for c in gh_calls()][-1], ["issue", "create"])
            code, out, err = cli("triage", "--button", "--text", "门打不开", "--root", str(self.root), "--mode",
                                 "issue-only", "--upload", "yes", *tri)
            self.assertEqual((code, json.loads(out)["outcome"]), (4, "duplicate"))

            # no GitHub login -> anonymous issue bundle instead of failing
            with mock.patch.dict(os.environ, {"FAKE_GH_LOGGED_OUT": "1"}):
                before = len(gh_calls())
                code, out, err = cli("triage", "--button", "--text", "光环不显示", "--mode", "issue-only", "--yes",
                                     *tri)
                data = json.loads(out)
                self.assertEqual((code, data["outcome"], data["offline"]), (11, "issue_exported", True), out + err)
                self.assertEqual(len(gh_calls()), before)
            code, out, err = cli("export-report", "--text", "离线求助", *common)
            self.assertEqual((code, json.loads(out)["outcome"]), (11, "issue_exported"))
            code, out, err = cli("submit-issue", "--text", "dry issue", "--dry-run", *common)
            self.assertEqual((code, json.loads(out)["outcome"]), (3, "issue_planned"))

            # developer profile: zero questions, isolated fix + Draft PR straight away
            code, out, err = cli("triage", "--text", "调试助手 add 算错了 dev", "--profile", "developer", *mock_solver,
                                 "--fork-owner", "devfork", "--git-name", "Dev", "--git-email", "dev@test.invalid",
                                 *tri)
            data = json.loads(out)
            self.assertEqual((code, data["outcome"], data["upload"]), (0, "pr_submitted", "yes"), out + err)
            pr = [c for c in gh_calls() if c[:2] == ["pr", "create"]][-1]
            self.assertIn("--draft", pr)
            self.assertEqual(pr[pr.index("--head") + 1], f"devfork:{data['branch']}")
            self.assertIn(data["branch"], run_git("ls-remote", "--heads", str(remote), cwd=self.tmp))


class TestHygiene(unittest.TestCase):
    def test_files_are_utf8_without_bom(self) -> None:
        files = list((TOOLS / "debug_agent").glob("*.py")) + [TOOLS / "debug_agent" / "SKILL.md", Path(__file__)]
        doc = ROOT / "docs" / "research" / "d121-debug-pr-agent.md"
        if doc.exists():
            files.append(doc)
        for p in files:
            with self.subTest(file=p.name):
                data = p.read_bytes()
                self.assertFalse(data.startswith(b"\xef\xbb\xbf"))
                data.decode("utf-8")


if __name__ == "__main__":
    unittest.main()
