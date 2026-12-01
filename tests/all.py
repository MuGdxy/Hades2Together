#!/usr/bin/env python3
"""One entry point for every Hades2Together test.

    python tests/all.py [--tier offline|local|all] [--lua <exe>]
                        [--scripts <Hades II>/Content/Scripts] [-k <substring>] [--list]

Tiers
    offline  needs only files in this repository (plus a Lua interpreter and,
             for two tests, luasocket).
    local    needs the installed game's Content/Scripts directory.
    all      both (default).

Every test is one row in MANIFEST below: name, tier, command and optional
prerequisites.  A test whose prerequisite is missing prints ``SKIP <name>: <why>``
and never counts as a failure.  A test marked ``known_failure`` is counted on
its own and does not make the run fail.

Command tokens (resolved just before running):
    {lua}               the selected Lua interpreter
    {py}                this Python interpreter
    {scripts}           the game's Content/Scripts directory
    {tmp}               a fresh scratch directory, shared by the steps of one test
    {adapter:<commit>}  tools/stages/campaign-actions.lua as of <commit>,
                        extracted with ``git show`` into a scratch directory
    {fixture:<path>}    a file under tests/fixtures/
"""

from __future__ import annotations

import argparse
import os
import re
import shlex
import shutil
import subprocess
import sys
import tempfile
import time
from dataclasses import dataclass, field
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
FIXTURES = ROOT / "tests" / "fixtures"
STEAM_SCRIPTS = Path(r"C:\Program Files (x86)\Steam\steamapps\common\Hades II\Content\Scripts")
LUA_CANDIDATES = ("lua5.4", "lua5.3", "lua5.2", "lua52", "lua", "texlua")
ADAPTER_PATH = "tools/stages/campaign-actions.lua"
DEFAULT_TIMEOUT = 600

# Historical adapters.  Both tests compare an old adapter against the current
# one, so any commit from before the fix works; these are the parents of the
# fixing commits.
ADAPTER_BEFORE_POM_FIX = "b6af420^"  # before "Recover a still-unclaimed required Pom"
ADAPTER_BEFORE_ANOMALY_EXIT = "654ae53^"  # before "Continue native anomaly door dialogue"

LUA = "{lua}"  # expands to the interpreter argv (possibly several words)
LUA1 = "{lua1}"  # one executable path, for programs that take --lua <exe>
SCRIPTS = "{scripts}"
ADAPTER = ADAPTER_PATH


@dataclass
class Test:
    name: str
    tier: str  # "offline" or "local"
    steps: list[list[str]]  # each step is one command; all must succeed
    skip: str = ""  # static, always-skipped, with the reason
    known_failure: str = ""  # runs, but a failure is counted separately
    needs: tuple[str, ...] = ()  # extra prerequisites: "luasocket", "windows"
    timeout: int = DEFAULT_TIMEOUT


def lua(name: str, *args: str, tier: str | None = None, label: str | None = None, **kw) -> Test:
    cmd = [LUA, f"tests/{name}.lua", *args]
    if tier is None:
        tier = "local" if any(a == SCRIPTS or a.startswith("{adapter:") for a in args) else "offline"
    return Test(label or f"lua/{name}", tier, [cmd], **kw)


def skip(name: str, tier: str, why: str) -> Test:
    return Test(name, tier, [], skip=why)


FROZEN_LEDGER = (
    "frozen campaign evidence was deleted; the stage CLI must regenerate an equivalent scenario "
    "before this test can be rewritten around a standalone fixture"
)
PREPARED_PACKAGE = (
    "needs a stage package prepared by the public stage CLI from the installed game "
    "(tools/stage-control.ps1 prepare ...); not reproducible without a game launch"
)

MANIFEST: list[Test] = [
    # ---- offline: repository files only ------------------------------------
    Test("lua/run", "offline", [[LUA, "tests/run.lua"]]),
    Test(
        "python/unittest",
        "offline",
        [["{py}", "-m", "unittest", "discover", "-s", "tests", "-p", "test_*.py"]],
    ),
    Test("python/campaign_player_defeat", "offline", [["{py}", "tests/campaign_player_defeat.py"]], needs=("windows",)),
    lua("boon_command"),
    lua("campaign_actions"),
    lua("campaign_flashback"),
    lua("campaign_garden_approach"),
    lua("campaign_arachne", label="lua/campaign_arachne (repo only)"),
    lua("held_boons"),
    lua("hub_party", "room", label="lua/hub_party room"),
    lua("hub_party", "seats", label="lua/hub_party seats", needs=("luasocket",)),
    lua("hub_party", "reconnect", label="lua/hub_party reconnect", needs=("luasocket",)),
    lua("local_input"),
    lua("guest_view"),
    lua("guest_gate_fix"),
    lua("own_seat"),
    lua("aim"),
    Test(
        "lua/guest_trace",
        "offline",
        [
            ["{py}", "tools/trace/trace.py", "synth", "{tmp}", "--origin", "1000,800", "--door-id", "557401"],
            [LUA, "tests/guest_trace.lua", "{tmp}"],
        ],
    ),
    lua("world_night"),
    lua("world_view"),
    lua("present", label="lua/present (repo only)"),
    lua("room_sync"),
    lua("exit_vote"),
    Test("lua/trace_info", "offline", [[LUA, "tests/trace_info.lua", "{tmp}"]]),
    lua("dual_god"),
    lua("dual_hits"),
    lua("dual_aim"),
    lua("dual_reset"),
    lua("milestone_state"),
    lua("milestone_presets_stock", SCRIPTS),
    Test(
        "powershell/trio_milestone",
        "offline",
        [["powershell", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", "tests/trio_milestone.ps1"]],
        needs=("windows",),
    ),
    Test(
        "powershell/dual_fastloop",
        "offline",
        [["powershell", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", "tests/dual_fastloop.ps1"]],
        needs=("windows",),
    ),
    Test(
        "powershell/dual_mouse",
        "offline",
        [["powershell", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", "tests/dual_mouse.ps1"]],
        needs=("windows",),
    ),
    Test(
        "powershell/trio_lock",
        "offline",
        [["powershell", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", "tests/trio_lock.ps1"]],
        needs=("windows",),
    ),    lua("stage_player_defeat"),
    lua("read_actors", label="lua/read_actors (repo only)"),
    Test(
        "lua/crossroads_checkpoint",
        "offline",
        [
            [LUA, "tests/crossroads_checkpoint.lua", "write", "{tmp}"],
            [LUA, "tests/crossroads_checkpoint.lua", "read", "{tmp}"],
        ],
    ),
    lua("observer", needs=("luasocket",)),
    Test("python/net_smoke", "offline", [["{py}", "tests/net_smoke.py", "--lua", LUA1]], needs=("luasocket",)),
    Test(
        "python/net_smoke --stock-room",
        "offline",
        [["{py}", "tests/net_smoke.py", "--lua", LUA1, "--stock-room"]],
        needs=("luasocket",),
    ),
    # ---- local: installed game Content/Scripts -----------------------------
    lua("campaign_anomaly_capture", SCRIPTS),
    lua("campaign_anomaly_exit", SCRIPTS, "{adapter:" + ADAPTER_BEFORE_ANOMALY_EXIT + "}"),
    lua("campaign_arachne", SCRIPTS, label="lua/campaign_arachne (installed scripts)"),
    lua("campaign_chronos_reveal", SCRIPTS),
    lua("campaign_mixed_clear", SCRIPTS),
    lua("campaign_milestone_story", SCRIPTS, "all"),
    lua("campaign_moros_death", SCRIPTS),
    lua("campaign_teleport", SCRIPTS),
    lua("campaign_trade_decline", SCRIPTS),
    lua("campaign_free_pom", "{adapter:" + ADAPTER_BEFORE_POM_FIX + "}", tier="local"),
    lua("guardian_start", SCRIPTS),
    lua("guardian_scylla_settlement", SCRIPTS),
    lua("guardian_scylla_settlement", SCRIPTS, ADAPTER, "replacement", label="lua/guardian_scylla_settlement replacement"),
    lua("guardian_scylla_settlement", SCRIPTS, ADAPTER, "reconnect", label="lua/guardian_scylla_settlement reconnect"),
    lua("guardian_scylla_settlement", SCRIPTS, ADAPTER, "interact_point", label="lua/guardian_scylla_settlement interact_point"),
    lua("guardian_scylla_settlement", SCRIPTS, ADAPTER, "no_focus", label="lua/guardian_scylla_settlement no_focus"),
    lua("read_actors", SCRIPTS, label="lua/read_actors (installed scripts)"),
    lua("present", SCRIPTS, label="lua/present (installed data)"),
    lua("stock_guest_boon_source", SCRIPTS),
    lua("stock_guest_boon_source", SCRIPTS, "grant", label="lua/stock_guest_boon_source grant"),
    lua("stock_guest_boon_source", SCRIPTS, "unit-grant", label="lua/stock_guest_boon_source unit-grant"),
    lua("stock_guest_boon_source", SCRIPTS, "room-bind", label="lua/stock_guest_boon_source room-bind"),
    lua("stock_guest_boon_source", SCRIPTS, "host-first", label="lua/stock_guest_boon_source host-first"),
    lua("reward_cli", SCRIPTS, "ApolloUpgrade", label="lua/reward_cli ApolloUpgrade"),
    lua("reward_cli", SCRIPTS, "PoseidonUpgrade", label="lua/reward_cli PoseidonUpgrade"),
    lua("reward_cli", SCRIPTS, "MaxHealthDrop", label="lua/reward_cli MaxHealthDrop"),
    lua("reward_cli", SCRIPTS, "ApolloUpgrade", "first-run", label="lua/reward_cli ApolloUpgrade first-run"),
    lua("stock_guest_splash", SCRIPTS),
    lua("stock_seat_damage", SCRIPTS, label="lua/stock_seat_damage (H2T seat scope)"),
    lua("stock_seat_damage", SCRIPTS, "stock", label="lua/stock_seat_damage stock (retail x10 reproduced)"),
    lua("dual_seatctx", SCRIPTS, label="lua/dual_seatctx (seat context probe, retail scheduler)"),
    lua("seat_context", SCRIPTS, label="lua/seat_context (D047 P1 product module, retail scheduler)"),
    lua("stock_hub_source", SCRIPTS),
    lua("stock_primary_down", SCRIPTS),
    lua("stock_quest_cashout", SCRIPTS),
    lua("challenge_guest_gate", SCRIPTS),
    lua("challenge_guest_gate_recheck", SCRIPTS),
    lua("guest_gate_retail", SCRIPTS),
    # ---- tests that need evidence this repository cannot ship --------------
    skip("lua/campaign_chaos_secret_exit", "local", FROZEN_LEDGER),
    skip("lua/campaign_free_god_loot", "local", FROZEN_LEDGER),
    skip("lua/campaign_party_heart", "local", FROZEN_LEDGER),
    skip("lua/campaign_required_npc", "local", FROZEN_LEDGER),
    skip("lua/campaign_milestone_cauldron", "local", PREPARED_PACKAGE + " (Hub_Main package, per milestone)"),
    skip("lua/guardian_typhon_reward", "local", PREPARED_PACKAGE + " (Guardian stage)"),
    skip("lua/stage_prerequisites", "local", PREPARED_PACKAGE + " (Moros package)"),
    # Drivers of a live game, not tests that can run on their own.
    skip("python/campaign_cauldron_scene", "local", "driver for a live Hub stage run (prepare/drive/verify); needs the running game"),
    skip("python/campaign_milestone_credits", "local", "driver for a live credits run; needs the running game and recorded evidence"),
    skip("python/campaign_milestone_spear", "local", "driver for a live spear-room run; needs the running game and recorded evidence"),
]

# Lua files in tests/ that are not tests of their own: loaded by another test.
LUA_HELPERS = {
    "tcp": "loaded by run.lua",
    "nameplates": "loaded by run.lua",
    "reload": "loaded by run.lua",
    "campaign_boot": "loaded by run.lua",
    "net_smoke": "worker launched by net_smoke.py",
    "room_smoke": "worker launched by net_smoke.py --stock-room",
    "net_smoke_support": "helper of net_smoke.lua / room_smoke.lua",
    "fake": "offline engine double loaded by run.lua, observer.lua, net_smoke.lua and room_smoke.lua",
}


# --------------------------------------------------------------------------


@dataclass
class Context:
    lua: list[str] | None  # interpreter argv prefix, e.g. ["lua5.4"] or ["luatex", "--luaonly"]
    scripts: Path | None
    luasocket: bool
    scratch: Path
    adapters: dict[str, Path | None] = field(default_factory=dict)

    def adapter(self, commit: str) -> Path | None:
        if commit not in self.adapters:
            result = subprocess.run(
                ["git", "show", f"{commit}:{ADAPTER_PATH}"],
                cwd=ROOT,
                capture_output=True,
            )
            if result.returncode != 0:
                self.adapters[commit] = None
            else:
                folder = self.scratch / "adapters"
                folder.mkdir(exist_ok=True)
                target = folder / f"campaign-actions-{re.sub(r'[^0-9A-Za-z]', '_', commit)}.lua"
                target.write_bytes(result.stdout)
                self.adapters[commit] = target
        return self.adapters[commit]


def lua_argv(spec: str) -> list[str] | None:
    """Turn a --lua / H2T_LUA value into an argv prefix.

    The value is one executable (a path may contain spaces) or an executable
    followed by options, e.g. "luatex --luaonly".  luatex is texlua only with
    --luaonly, so that option is added when it is missing.
    """
    if Path(spec).exists() or shutil.which(spec):
        argv = [shutil.which(spec) or spec]
    else:
        argv = shlex.split(spec, posix=os.name != "nt")
        argv = [part.strip(chr(34)) for part in argv]
        if not argv or not (Path(argv[0]).exists() or shutil.which(argv[0])):
            return None
        argv[0] = shutil.which(argv[0]) or argv[0]
    if Path(argv[0]).stem.lower().startswith("luatex") and "--luaonly" not in argv:
        argv.insert(1, "--luaonly")
    return argv


def find_lua(explicit: str | None) -> list[str] | None:
    for candidate in (explicit, os.environ.get("H2T_LUA")):
        if candidate:
            return lua_argv(candidate)
    for name in LUA_CANDIDATES:
        found = shutil.which(name)
        if found:
            return lua_argv(found)
    return None


def find_scripts(explicit: str | None) -> Path | None:
    for candidate in (explicit, os.environ.get("H2T_GAME_SCRIPTS")):
        if candidate:
            path = Path(candidate)
            return path if path.is_dir() else None
    return STEAM_SCRIPTS if STEAM_SCRIPTS.is_dir() else None


def has_luasocket(argv: list[str] | None, scratch: Path) -> bool:
    if not argv:
        return False
    probe = scratch / "probe_socket.lua"
    probe.write_text("require('socket')\n")
    try:
        return subprocess.run([*argv, str(probe)], cwd=ROOT, capture_output=True, timeout=30).returncode == 0
    except (OSError, subprocess.SubprocessError):
        return False


def single_lua(ctx: Context) -> str:
    """One executable path for programs that take --lua <exe>: a wrapper when options are needed."""
    if len(ctx.lua) == 1:
        return ctx.lua[0]
    if os.name == "nt":
        wrapper = ctx.scratch / "lua-wrapper.cmd"
        wrapper.write_text("@echo off\r\n" + subprocess.list2cmdline(ctx.lua) + " %*\r\n")
    else:
        wrapper = ctx.scratch / "lua-wrapper.sh"
        wrapper.write_text("#!/bin/sh\nexec " + " ".join(shlex.quote(a) for a in ctx.lua) + " \"$@\"\n")
        wrapper.chmod(0o755)
    return str(wrapper)


def tokens_of(test: Test) -> set[str]:
    return {token for step in test.steps for token in step}


def missing(test: Test, ctx: Context) -> str:
    """Why this test cannot run here, or an empty string."""
    if test.skip:
        return test.skip
    tokens = tokens_of(test)
    if ctx.lua is None and tokens & {LUA, LUA1}:
        return "no Lua interpreter (use --lua, H2T_LUA, or put lua5.4/lua5.3/lua5.2/lua52/lua/texlua on PATH)"
    if SCRIPTS in tokens and ctx.scripts is None:
        return "installed game scripts not found (use --scripts or H2T_GAME_SCRIPTS)"
    if "windows" in test.needs and os.name != "nt":
        return "the campaign driver locks files with msvcrt, which exists only on Windows"
    if "luasocket" in test.needs and not ctx.luasocket:
        return "the Lua interpreter cannot require('socket') (install luasocket)"
    for token in sorted(tokens):
        match = re.fullmatch(r"\{adapter:(.+)\}", token)
        if match and ctx.adapter(match.group(1)) is None:
            return f"git cannot show {ADAPTER_PATH} at {match.group(1)} (history not available)"
        match = re.fullmatch(r"\{fixture:(.+)\}", token)
        if match and not (FIXTURES / match.group(1)).is_file():
            return f"fixture tests/fixtures/{match.group(1)} is missing"
    return ""


def resolve(token: str, ctx: Context, tmp: Path) -> str:
    if token == "{lua1}":
        return single_lua(ctx)
    if token == "{py}":
        return sys.executable
    if token == "{scripts}":
        return str(ctx.scripts)
    if token == "{tmp}":
        return str(tmp)
    match = re.fullmatch(r"\{adapter:(.+)\}", token)
    if match:
        return str(ctx.adapter(match.group(1)))
    match = re.fullmatch(r"\{fixture:(.+)\}", token)
    if match:
        return str(FIXTURES / match.group(1))
    return token


def expand(step: list[str], ctx: Context, tmp: Path) -> list[str]:
    argv: list[str] = []
    for token in step:
        if token == LUA:
            argv.extend(ctx.lua or ["lua"])
        else:
            argv.append(resolve(token, ctx, tmp))
    return argv


def command_text(step: list[str], ctx: Context, tmp: Path) -> str:
    return " ".join(f'"{a}"' if " " in a else a for a in expand(step, ctx, tmp))


def run_test(test: Test, ctx: Context) -> tuple[bool, str]:
    tmp = Path(tempfile.mkdtemp(prefix="h2t-", dir=ctx.scratch))
    output = []
    for step in test.steps:
        argv = expand(step, ctx, tmp)
        try:
            done = subprocess.run(
                argv,
                cwd=ROOT,
                capture_output=True,
                text=True,
                encoding="utf-8",
                errors="replace",
                timeout=test.timeout,
            )
        except subprocess.TimeoutExpired:
            return False, "".join(output) + f"\ntimeout after {test.timeout}s: {' '.join(argv)}\n"
        output.append(f"$ {' '.join(argv)}\n{done.stdout}{done.stderr}")
        if done.returncode != 0:
            return False, "".join(output) + f"\nexit code {done.returncode}\n"
    return True, "".join(output)


def select(tier: str, pattern: str | None) -> list[Test]:
    chosen = [t for t in MANIFEST if tier == "all" or t.tier == tier]
    if pattern:
        chosen = [t for t in chosen if pattern in t.name]
    return chosen


def check_manifest() -> list[str]:
    """Every Lua file under tests/ must be a test, a helper, or stated as one."""
    listed = {m.group(1) for t in MANIFEST for s in t.steps for a in s if (m := re.fullmatch(r"tests/(\w+)\.lua", a))}
    listed |= {m.group(1) for t in MANIFEST if (m := re.fullmatch(r"lua/(\w+)(?: .*)?", t.name))}
    problems = []
    for path in sorted((ROOT / "tests").glob("*.lua")):
        stem = path.stem
        if stem not in listed and stem not in LUA_HELPERS and stem != "run":
            problems.append(f"tests/{path.name} is not in the manifest")
    return problems


def main() -> int:
    parser = argparse.ArgumentParser(description="Run every Hades2Together test.")
    parser.add_argument("--tier", choices=("offline", "local", "all"), default="all")
    parser.add_argument("--lua", help="Lua interpreter, may include options, e.g. \"luatex --luaonly\" (else $H2T_LUA, else lua5.4 ... texlua on PATH)")
    parser.add_argument("--scripts", help="installed <Hades II>/Content/Scripts (else $H2T_GAME_SCRIPTS, else the Steam default)")
    parser.add_argument("-k", dest="pattern", help="run only tests whose name contains this substring")
    parser.add_argument("--list", action="store_true", help="print the manifest and whether each test can run here")
    options = parser.parse_args()

    for line in check_manifest():
        print(f"MANIFEST ERROR: {line}")
    if check_manifest():
        return 2

    lua_exe = find_lua(options.lua)
    scripts = find_scripts(options.scripts)
    scratch = Path(tempfile.mkdtemp(prefix="h2t-all-"))
    ctx = Context(lua_exe, scripts, has_luasocket(lua_exe, scratch), scratch)
    tests = select(options.tier, options.pattern)

    try:
        if options.list:
            print(f"lua:     {' '.join(lua_exe) if lua_exe else '(none)'}")
            print(f"scripts: {scripts or '(none)'}")
            print(f"luasocket: {'yes' if ctx.luasocket else 'no'}")
            for test in tests:
                why = missing(test, ctx)
                state = f"SKIP ({why})" if why else "ready"
                flag = " [known-failure]" if test.known_failure else ""
                print(f"{test.tier:7} {test.name}{flag}: {state}")
                for step in test.steps:
                    print(f"          {command_text(step, ctx, Path('<tmp>'))}")
            return 0

        counts = {"PASS": 0, "FAIL": 0, "SKIP": 0, "KNOWN-FAIL": 0}
        failed = []
        started = time.monotonic()
        for test in tests:
            why = missing(test, ctx)
            if why:
                print(f"SKIP {test.name}: {why}", flush=True)
                counts["SKIP"] += 1
                continue
            begin = time.monotonic()
            ok, output = run_test(test, ctx)
            seconds = time.monotonic() - begin
            if ok:
                note = f"  (known-failure now passes: {test.known_failure})" if test.known_failure else ""
                ran = re.search(r"Ran (\d+) tests?", output)
                note = (f" ({ran.group(1)} unittest cases)" if ran else "") + note
                print(f"PASS {test.name} [{seconds:.1f}s]{note}", flush=True)
                counts["PASS"] += 1
            elif test.known_failure:
                print(f"KNOWN-FAIL {test.name} [{seconds:.1f}s]: {test.known_failure}", flush=True)
                counts["KNOWN-FAIL"] += 1
            else:
                print(f"FAIL {test.name} [{seconds:.1f}s]", flush=True)
                print(output.rstrip(), flush=True)
                counts["FAIL"] += 1
                failed.append(test.name)

        print()
        print(
            f"{counts['PASS']} PASS, {counts['FAIL']} FAIL, {counts['SKIP']} SKIP, "
            f"{counts['KNOWN-FAIL']} KNOWN-FAIL in {time.monotonic() - started:.1f}s "
            f"(tier={options.tier})"
        )
        for name in failed:
            print(f"  failed: {name}")
        return 1 if counts["FAIL"] else 0
    finally:
        shutil.rmtree(scratch, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main())
