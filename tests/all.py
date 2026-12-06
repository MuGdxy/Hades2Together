#!/usr/bin/env python3
"""One entry point for every Hades2Together test.

    python tests/all.py [--tier offline|local|all] [--lua <exe>]
                        [--scripts <Hades II>/Content/Scripts] [-k <substring>] [--list]
                        [--stress N [--rounds R]]

Tiers
    offline  needs only files in this repository (plus a Lua interpreter and,
             for two tests, luasocket).
    local    needs the installed game's Content/Scripts directory.
    all      both (default).

Every test is one row in MANIFEST below: name, tier, command and optional
prerequisites.  A test whose prerequisite is missing prints ``SKIP <name>: <why>``
and never counts as a failure.  A test marked ``known_failure`` is counted on
its own and does not make the run fail.

Load rerun (--stress N): every selected test runs N copies at once, all
selected tests together, for R rounds (default 3); a test passes only if every
copy of every round passed. It shows waits that depend on timing or order
(docs/testing.md appendix, D079 for tests): a test that passes alone but fails
next to copies of itself or other tests is waiting on time, not on a signal.

Command tokens (resolved just before running):
    {lua}               the selected Lua interpreter
    {py}                this Python interpreter
    {scripts}           the game's Content/Scripts directory
    {tmp}               a fresh scratch directory, shared by the steps of one test
    {fixture:<path>}    a file under tests/fixtures/
"""

from __future__ import annotations

import argparse
import concurrent.futures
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
DEFAULT_TIMEOUT = 600

LUA = "{lua}"  # expands to the interpreter argv (possibly several words)
LUA1 = "{lua1}"  # one executable path, for programs that take --lua <exe>
SCRIPTS = "{scripts}"


@dataclass
class Test:
    name: str
    tier: str  # "offline" or "local"
    steps: list[list[str]]  # each step is one command; all must succeed
    skip: str = ""  # static, always-skipped, with the reason
    known_failure: str = ""  # runs, but a failure is counted separately
    needs: tuple[str, ...] = ()  # extra prerequisites: "luasocket", "windows"
    timeout: int = DEFAULT_TIMEOUT


# reward_cli runs in about 0.5 s; one run hung once under heavy load (flaky). Its own
# watchdog dumps a Lua loop at 90 s; this guard catches a process blocked outside Lua.
REWARD_CLI_TIMEOUT = 300


def lua(name: str, *args: str, tier: str | None = None, label: str | None = None, **kw) -> Test:
    cmd = [LUA, f"tests/{name}.lua", *args]
    if tier is None:
        tier = "local" if SCRIPTS in args else "offline"
    return Test(label or f"lua/{name}", tier, [cmd], **kw)


def skip(name: str, tier: str, why: str) -> Test:
    return Test(name, tier, [], skip=why)


MANIFEST: list[Test] = [
    # ---- offline: repository files only ------------------------------------
    Test("lua/run", "offline", [[LUA, "tests/run.lua"]]),
    Test(
        "python/unittest",
        "offline",
        [["{py}", "tests/run_py_tests.py"]],
    ),
    lua("hooks"),
    lua("bin_wire", label="lua/bin_wire (L2 binary TLV Codec, DPCM/bitmap/StringTable delta wire, negotiation & fuzz)"),
    lua("auth_sink", label="lua/auth_sink (B10/B12 authority headless visibility sink and per-seat combinators)"),
    lua("headless_authority", label="lua/headless_authority (D111/M5.2 silent PlaySpeech semantic stub & App::Update pump)"),
    lua("barrier_consensus", label="lua/barrier_consensus (B11 shared Barrier and Consensus primitives)"),
    lua("shot_guard", label="lua/shot_guard (D040: engine screenshots refused through the loader byte patch)"),
    lua("seat_guards"),
    lua("camera", label="lua/camera (D047 P5 frame-all: fit, authority and guest windows)"),
    lua("story_view", label="lua/story_view (M0 G12/G13 guest presentation: remembrance form/hidden/camera, credits scene and scroll resume)"),
    lua("boon_command"),
    lua("held_boons"),
    lua("hub_party", "room", label="lua/hub_party room"),
    lua("hub_party", "seats", label="lua/hub_party seats", needs=("luasocket",)),
    lua("hub_party", "reconnect", label="lua/hub_party reconnect", needs=("luasocket",)),
    lua("auth_web", label="lua/auth_web (D055 built-in non-blocking HTTP status & ops server)", needs=("luasocket",)),
    lua("party_voice", label="lua/party_voice (D114/D128 partyVoice protocol, authority relay, authWeb /api/voice & client JSONL bridge)", needs=("luasocket",)),
    lua("guest_view"),
    lua("puppet_native_fallback", label="lua/puppet_native_fallback (D135 bounded nativeHero fallback to BlankObstacle)"),
    lua("appearance", label="lua/appearance (D120 seat costumes, outline tint, foot ring, snap2 app, D040 gate, Arachne trait precedence)"),
    lua("guest_gate_fix"),
    lua("own_seat"),
    lua("own_config", label="lua/own_config (repo only)"),
    lua("guest_hud", label="lua/guest_hud (D096: CurrentHubRoom clear, HUD refresh, wallet money sync; repo only)"),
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
    lua("native_fx", label="lua/native_fx (D097 harmless native projectiles, reticles, world fx, CreateAnimationsBetween)"),
    lua("speech_sync", label="lua/speech_sync (D041/D065/D078 PlaySpeech ev2 sync, authority subtitle suppression & guest replay)"),
    lua("teleport"),
    lua("nav_scatter", label="lua/nav_scatter (D123 Flood-Fill connected domain, QP scatter, corner-safe A*, avoidance & 5 hack sites)"),
    lua("canonical_basis", label="lua/canonical_basis (D126 zero-magic-number Config.SCHEMA, parameters.md zero-drift & CanonicalInvariant.check)"),
    lua("d136_constitution", label="lua/d136_constitution (D136/D137 dual-interface constitution, mechanical purge guards, Bug 1A/2 & Layer-2 isolation)"),
    Test("lua/d137_net (D137 3-Lane transport, Bug 1A O(1) ring & Bug 1B BinWire non-destructive codec)", "offline", [[LUA, "tests/d137_net/net_3lane.lua"]]),
    Test("lua/d137_sim (D137 simulation & physics lens invariants)", "offline", [[LUA, "tests/d137_sim/run_sim_tests.lua"]]),
    Test("lua/d137_layer1 (D137 Layer-1 Phi & Predictor source-symmetry suite)", "offline", [[LUA, "tests/d137_layer1/run_layer1_tests.lua"]]),
    Test("lua/d137_layer2 (D137 Layer-2 Adjudicate XH-05, D137Closure, Bug 2 Flipped/Encounter & 3-Lane server)", "offline", [[LUA, "tests/d137_layer2/run_layer2_tests.lua"]]),
    Test("lua/d137_layer3 (D137 Layer-3 PresExtract, AudioDecouple, H-17/MP-05 unbind & jitter buffer)", "offline", [[LUA, "tests/d137_layer3/run_layer3_tests.lua"]]),
    Test("lua/d137_w4_authority (D137 W4-B1 live authority actuators, shared adjudicate damage, AudioDecouple & StoredGameState)", "offline", [[LUA, "tests/d137_w4/run_w4_authority_tests.lua"]]),
    Test("lua/d137_w4_client (D137 W4-B2 retail RoomLogic.StartRoom Bug 2, predictor room/reconnect/collision & E_HIT/E_HURT producers)", "offline", [[LUA, "tests/d137_w4/run_w4_client_tests.lua"]]),
    Test("lua/d137_w5_lane1_client (D137 W5-B Lane 1 seedBaseline/no-truncation, ownBoon/act/st preservation, strict room anchor/rebound & u32 projKey)", "offline", [[LUA, "tests/d137_w5/run_w5_lane1_client_tests.lua"]]),
    Test("native/steam_bridge_lanes (D137 Steam SDR 3-Lane transport & cbPendingReliable C++ test)", "offline", [["{py}", "-m", "unittest", "tests/test_native_steam.py"]]),
    lua("present", label="lua/present (repo only)"),
    lua("room_sync"),
    lua("cutscene_barrier", label="lua/cutscene_barrier (D093/D137 MP-05 optional cutscene consensus & D065 guest UI)"),
    lua("cutscene_play", label="lua/cutscene_play (D095/D137 guest local major-cutscene replay, cue protocol, MP-05 synergy & D040 gate)"),
    lua("teleport_motion", label="lua/teleport_motion (D100 teleport tp direct step, 3-stage TeleportAction, hub peer run anim & fallbackClip recovery)"),
    lua("netfix"),
    lua("steam_invite", label="lua/steam_invite (D108 Steam Lobby, Friends Invite, SDR transport, dual TCP+Steam & D040 gate)"),
    lua("presence"),
    lua("join_gate"),
    lua("exit_vote"),
    lua("hub_local"),
    lua("hub_stream_flow", label="lua/hub_stream_flow (D074/D076 netflow priority, preemption, shared encode cache, aggregate quota)"),
    lua("dialogue"),
    lua("guest_ui"),
    lua("lang"),
    Test("lua/trace_info", "offline", [[LUA, "tests/trace_info.lua", "{tmp}"]]),
    lua("dual_god"),
    lua("dual_hits"),
    lua("dual_aim"),
    lua("dual_reset"),
    lua("env_cage"),
    lua("milestone_state"),
    lua("boss"),
    lua("ai_companion", label="lua/ai_companion (D134 built-in pure-player AI companion combat, evasion, follow & cooperative modals)"),
    Test("lua/agent_bridge (D135 pure-player AgentBridge file IPC, D107 enemy strip & agy/aiCompanion fallback)", "offline",
         [[LUA, "tests/agent_bridge.lua", "{tmp}"]]),
    lua("milestone_presets_stock", SCRIPTS),
    lua("milestone_presets_a", SCRIPTS, label="lua/milestone_presets_a (M0 P0-P5 invariants and retail gating requirements)"),
    lua("milestone_presets_b", SCRIPTS, label="lua/milestone_presets_b (M0 S6-S11 area presets P6_base..P11 invariants & retail gates)"),
    lua("boss_stock", SCRIPTS, label="lua/boss_stock (guardian phases on retail Damage and guardian data)"),
    lua("night_stock", SCRIPTS, label="lua/night_stock (CLI-built nights exit through the stock door, doorfid)"),
    lua("hub_stock", SCRIPTS, label="lua/hub_stock (reset new Hub_Main|Hub_PreRun equals the stock death and hub door, M0 G4)"),
    # Each run is a new process with its own hash order (Lua 5.3): two more runs catch an
    # order-dependent comparison (lead: AllLinkedWeaponsCache failed about 1 in 3 runs).
    lua("hub_stock", SCRIPTS, label="lua/hub_stock (rerun 2: another hash order)"),
    lua("hub_stock", SCRIPTS, label="lua/hub_stock (rerun 3: another hash order)"),
    Test(
        "rust/launcher_room (D127-D131 launcher core, CLI e2e & multi-peer native room incl. no-game guest)",
        "offline",
        [["{cargo}", "test", "--manifest-path", "launcher/Cargo.toml", "--workspace"]],
        needs=("cargo",),
        timeout=300,
    ),
    lua("read_actors", label="lua/read_actors (repo only)"),
    # ---- local: installed game Content/Scripts -----------------------------
    lua("read_actors", SCRIPTS, label="lua/read_actors (installed scripts)"),
    Test("lua/d137_w5_combat (D137 W5-A retail CombatLogic Damage hurt, single enemy damage suppression, u32 projKey, room re-seed/collision & E_SHOP_OP)", "local", [[LUA, "tests/d137_w5/run_w5_combat_tests.lua", SCRIPTS]], needs=("scripts",)),
    Test("lua/d137_w5_pres_audio_save (D137 W5-C retail Chronos/Typhon/Heracles/Athena/Credits extraction, RequirementsLogic audio & BountyLogic StoredGameState)", "local", [[LUA, "tests/d137_w5/run_w5_pres_audio_save_tests.lua", SCRIPTS, "{tmp}"]], needs=("scripts",)),
    Test("lua/d137_w6_authority_ops (D137 W6-A room-transition ordering, cross-room tombstones, real enemy damage, scoped proc preservation, headless shop & confirm ops)", "local", [[LUA, "tests/d137_w6/run_w6_authority_ops_tests.lua", SCRIPTS]], needs=("scripts",)),
    Test("lua/d137_w6_audio_save (D137 W6-B silenced audio ChanceToPlay gate & pre-join retail StoredGameState ownership)", "local", [[LUA, "tests/d137_w6/run_w6_audio_save_tests.lua", SCRIPTS, "{tmp}"]], needs=("scripts",)),
    Test("lua/d137_w7_combat_room (D137 W7-A delayed OnMap ID/pause, explicit 0-dmg projectiles, weapon/proc partition & enemy weapon priority)", "local", [[LUA, "tests/d137_w7/run_w7_combat_room_tests.lua", SCRIPTS]], needs=("scripts",)),
    Test("lua/d137_w7_shop_progression (D137 W7-B boon reroll, strict spell offers, 1-point talent session, live-only market & 0-cost surface delivery)", "local", [[LUA, "tests/d137_w7/run_w7_shop_progression_tests.lua", SCRIPTS]], needs=("scripts",)),
    Test("lua/d137_w7_audio_rng (D137 W7-C retail AudioLogic RNG guard order parity)", "local", [[LUA, "tests/d137_w7/run_w7_audio_rng_tests.lua", SCRIPTS]], needs=("scripts",)),
    Test("lua/d137_w8_combat_sjson (D137 W8-A retail SJSON parity & ContentRoot, interleaved action/projectile hit binding & pre-OnMap freeze)", "local", [[LUA, "tests/d137_w8/run_w8_combat_sjson_tests.lua"]], needs=("scripts",)),
    Test("lua/d137_w8_progression_shop (D137 W8-B Selene spell session lifecycle, escalating boon reroll cost, ReadOnly talent guard & symmetric market FlipSides)", "local", [[LUA, "tests/d137_w8/run_w8_progression_shop_tests.lua", SCRIPTS]], needs=("scripts",)),
    lua("present", SCRIPTS, label="lua/present (installed data)"),
    lua("native_fx", SCRIPTS, label="lua/native_fx (D097 installed projectile SJSON parsing & metadata)"),
    lua("reward_cli", SCRIPTS, "ApolloUpgrade", label="lua/reward_cli ApolloUpgrade", timeout=REWARD_CLI_TIMEOUT),
    lua("reward_cli", SCRIPTS, "PoseidonUpgrade", label="lua/reward_cli PoseidonUpgrade", timeout=REWARD_CLI_TIMEOUT),
    lua("reward_cli", SCRIPTS, "TrialUpgrade", label="lua/reward_cli TrialUpgrade (Chaos TransformingTrait + mainline loot dialogue)", timeout=REWARD_CLI_TIMEOUT),
    lua("reward_cli", SCRIPTS, "MaxHealthDrop", label="lua/reward_cli MaxHealthDrop", timeout=REWARD_CLI_TIMEOUT),
    lua("reward_cli", SCRIPTS, "ApolloUpgrade", "first-run", label="lua/reward_cli ApolloUpgrade first-run", timeout=REWARD_CLI_TIMEOUT),
    lua("reward_cli", SCRIPTS, "ApolloUpgrade", "perfect-clear", label="lua/reward_cli ApolloUpgrade perfect-clear (1B per-seat kind)", timeout=REWARD_CLI_TIMEOUT),
    lua("reward_cli", SCRIPTS, "MaxHealthDrop", "perfect-clear", label="lua/reward_cli MaxHealthDrop perfect-clear (1B per-seat kind)", timeout=REWARD_CLI_TIMEOUT),
    lua("reward_cli", SCRIPTS, "ApolloUpgrade", "perfect-clear-all", label="lua/reward_cli ApolloUpgrade perfect-clear-all (1B retail)", timeout=REWARD_CLI_TIMEOUT),
    lua("reward_cli", SCRIPTS, "StackUpgrade", "challenge", label="lua/reward_cli StackUpgrade challenge (1B challenge switch shares)", timeout=REWARD_CLI_TIMEOUT),
    lua("reward_cli", SCRIPTS, "MaxHealthDrop", "challenge", label="lua/reward_cli MaxHealthDrop challenge (1B challenge switch shares)", timeout=REWARD_CLI_TIMEOUT),
    lua("reward_cli", SCRIPTS, "StackUpgrade", "challenge-all", label="lua/reward_cli StackUpgrade challenge-all (1B retail)", timeout=REWARD_CLI_TIMEOUT),
    lua("stock_seat_damage", SCRIPTS, label="lua/stock_seat_damage (H2T seat context)"),
    lua("stock_seat_damage", SCRIPTS, "stock", label="lua/stock_seat_damage stock (retail x10 reproduced)"),
    lua("dual_seatctx", SCRIPTS, label="lua/dual_seatctx (seat context probe, retail scheduler)"),
    lua("seat_context", SCRIPTS, label="lua/seat_context (D047 P1 product module, retail scheduler)"),
    lua("seat_use", SCRIPTS, label="lua/seat_use (D047 P5 per-seat use, D062 pickups, D061-1 wheel vote, retail use code)"),
    lua("aggro", SCRIPTS, label="lua/aggro (D047 P5 enemy targets: retail scheduler and enemy AI)"),
    lua("dialogue_stock", SCRIPTS, label="lua/dialogue_stock (D056/D057 on the retail narrative and scheduler)"),
    lua("guest_ui", SCRIPTS, label="lua/guest_ui (installed scripts, D040 gate)"),
    lua("seat_hero", SCRIPTS, label="lua/seat_hero (D047 P2 seat hero: retail setup, roll, grant, room change)"),
    lua("seat_fields", SCRIPTS, label="lua/seat_fields (D047 P4 per-seat world fields: retail iframe sum, surface curse, room reset)"),
    lua("seat_wallet", label="lua/seat_wallet (perseat: own wallet state for the seat's window, own.wal)"),
    lua("seat_personal", SCRIPTS, label="lua/seat_personal (perseat: wallets per seat, world inventory, drops per seat, identity, digest)"),
    lua("hub_claim_stock", SCRIPTS, label="lua/hub_claim_stock (hub H5: a harvest claim runs retail UseGardenPlot in the claimant's context, equal to retail's own)"),
    lua("seat_world_buy", SCRIPTS, label="lua/seat_world_buy (perseat phase 2: world purchase paid by every online seat, products, team views, retail equivalence)"),
    lua("seat_gift", SCRIPTS, label="lua/seat_gift (perseat phase 2: gifts per seat, main story gifts as team events, records for absent seats)"),
    lua("story_stock", SCRIPTS, label="lua/story_stock (M0 G11-G13: Fated List world writes and per-seat rewards, remembrance actor/hidden seats, credits schedule = retail SpawnCredit)"),
    Test("lua/h2t_save (D083: the authority's own save at retail autosaves, path guard, restore on start)", "local",
         [[LUA, "tests/h2t_save.lua", SCRIPTS, "{tmp}"]]),
    lua("state_partition", SCRIPTS, label="lua/state_partition (perseat phase 2: trio state set/get/dump --seat through the partition)"),
    Test("lua/seat_state_scan", "local", [[LUA, "tools/research/seat_state.lua", SCRIPTS, "--check"]]),
    Test("lua/seat_trace (R/W tracer: wallet actions, classes, fence)", "local",
         [[LUA, "tools/research/seat_trace.lua", SCRIPTS, "--check"]]),
    Test("lua/combat_trace (D070/D071 combat R/W graph & mem_fence)", "local",
         [[LUA, "tools/research/combat_trace.lua", SCRIPTS, "--check"]]),
    Test("py/seat_fields_check (D047 P4: every candidate field, local and thread tag classified)", "local",
         [["{py}", "tests/seat_fields_check.py", SCRIPTS]]),
    lua("seat_block_stock", SCRIPTS, label="lua/seat_block_stock (P7 per-seat retail input blocks: grab, hypnosis, last stand, boss kill)"),
    Test("lua/serialtrace_stock (D076 runtime trace on the retail scheduler: seat-scope actions, versions across waits, effects; checker on the dumps)",
         "local",
         [[LUA, "tests/serialtrace_stock.lua", SCRIPTS, "{tmp}"],
          ["{py}", "tools/research/serialcheck.py", "serialtrace-stock.json", "--dir", "{tmp}", "--run", "stock", "--expect", "cycle"],
          ["{py}", "tools/research/serialcheck.py", "serialtrace-fault.json", "--dir", "{tmp}", "--run", "fault", "--expect", "out_of_bounds_write"],
          ["{py}", "tools/research/serialcheck.py", "serialtrace-retask.json", "--dir", "{tmp}", "--run", "retask"]]),
    lua("bossmp_stock", SCRIPTS, label="lua/bossmp_stock (D081 world events on every seat: kill presentation, Chronos phase, fog, capture point, boulders)"),
    Test("py/input_block_entries_check (P7: class C all-seats entries generated from the retail scripts)", "local",
         [["{py}", "tests/input_block_entries_check.py", SCRIPTS]]),
    Test("py/authlean_audit_check (D078/D079: presentation_effects.lua and inventory match installed scripts)", "local",
         [["{py}", "tools/research/authlean_audit.py", "--check"]]),
    lua("stock_hub_source", SCRIPTS),
    lua("stock_seat_down", SCRIPTS),
    lua("challenge_guest_gate", SCRIPTS),
    lua("challenge_guest_gate_recheck", SCRIPTS),
    lua("guest_gate_retail", SCRIPTS),
    lua("own_config", SCRIPTS, label="lua/own_config (pred2 local rebuild, retail scripts, guest gate)"),
    lua("guest_hud", SCRIPTS, label="lua/guest_hud (D096: retail HUDLogic sidebar, Mana/Keepsake/Spell/timers, room transition, D040)"),
    Test("lua/closure (D088: players carry their own closure in and out: strip, adopt, leave, clone, window file guard)", "local",
         [[LUA, "tests/closure.lua", SCRIPTS, "{tmp}"]]),
    lua("enemy_scale", SCRIPTS, label="lua/enemy_scale (D058-7/D086: enemy health/damage by the online count on retail SetupUnit, locked per battle)"),
]

# Lua files in tests/ that are not tests of their own: loaded by another test.
LUA_HELPERS = {
    "tcp": "loaded by run.lua",
    "nameplates": "loaded by run.lua",
    "reload": "loaded by run.lua",
}


# --------------------------------------------------------------------------


@dataclass
class Context:
    lua: list[str] | None  # interpreter argv prefix, e.g. ["lua5.4"] or ["luatex", "--luaonly"]
    scripts: Path | None
    luasocket: bool
    scratch: Path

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
        return "needs Windows"
    if "luasocket" in test.needs and not ctx.luasocket:
        return "the Lua interpreter cannot require('socket') (install luasocket)"
    if "cargo" in test.needs and find_cargo() is None:
        return "cargo toolchain not found on PATH or ~/.cargo/bin"
    for token in sorted(tokens):
        match = re.fullmatch(r"\{fixture:(.+)\}", token)
        if match and not (FIXTURES / match.group(1)).is_file():
            return f"fixture tests/fixtures/{match.group(1)} is missing"
    return ""


def find_cargo() -> str | None:
    found = shutil.which("cargo")
    if found:
        return found
    home_cargo = Path.home() / ".cargo" / "bin" / ("cargo.exe" if os.name == "nt" else "cargo")
    return str(home_cargo) if home_cargo.is_file() else None


def resolve(token: str, ctx: Context, tmp: Path) -> str:
    if token == "{lua1}":
        return single_lua(ctx)
    if token == "{py}":
        return sys.executable
    if token == "{cargo}":
        return find_cargo() or "cargo"
    if token == "{scripts}":
        return str(ctx.scripts)
    if token == "{tmp}":
        return str(tmp)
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


def process_cpu(pid: int) -> str:
    """CPU seconds and threads of a running process (Windows), to tell a busy loop from a blocked wait."""
    if os.name != "nt":
        return "cpu unknown (not Windows)"
    try:
        probe = subprocess.run(["powershell", "-NoProfile", "-Command",
                                f"$p = Get-Process -Id {pid} -ErrorAction Stop; '{{0:N1}} s cpu, {{1}} threads' -f $p.CPU, $p.Threads.Count"],
                               capture_output=True, text=True, timeout=30)
        return probe.stdout.strip() or probe.stderr.strip()
    except (OSError, subprocess.SubprocessError) as error:
        return f"cpu unknown ({error})"


def run_test(test: Test, ctx: Context) -> tuple[bool, str]:
    tmp = Path(tempfile.mkdtemp(prefix="h2t-", dir=ctx.scratch))
    output = []
    for step in test.steps:
        argv = expand(step, ctx, tmp)
        process = subprocess.Popen(argv, cwd=ROOT, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                   text=True, encoding="utf-8", errors="replace")
        try:
            stdout, stderr = process.communicate(timeout=test.timeout)
        except subprocess.TimeoutExpired:
            # The timeout is a guard (D079): say what the process was doing and keep what it printed.
            first = process_cpu(process.pid)
            time.sleep(3)
            second = process_cpu(process.pid)
            process.kill()
            stdout, stderr = process.communicate()
            return False, "".join(output) + (f"$ {' '.join(argv)}\n{stdout}{stderr}\ntimeout after {test.timeout}s "
                                             f"(then {first}; 3 s later {second}: growing cpu = a busy loop, "
                                             f"flat = blocked outside Lua): {' '.join(argv)}\n")
        output.append(f"$ {' '.join(argv)}\n{stdout}{stderr}")
        if process.returncode != 0:
            return False, "".join(output) + f"\nexit code {process.returncode}\n"
    return True, "".join(output)


def select(tier: str, patterns: list[str] | None) -> list[Test]:
    chosen = [t for t in MANIFEST if tier == "all" or t.tier == tier]
    if patterns:
        chosen = [t for t in chosen if any(p in t.name for p in patterns)]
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


def stress(tests: list[Test], ctx: Context, copies: int, rounds: int) -> int:
    """Every runnable test, `copies` at once, all tests together, `rounds` times."""
    runnable = []
    for test in tests:
        why = missing(test, ctx)
        if why:
            print(f"SKIP {test.name}: {why}", flush=True)
        else:
            runnable.append(test)
    if not runnable:
        print("no runnable test selected")
        return 2
    passed = {t.name: 0 for t in runnable}
    failures: list[tuple[int, int, str, str]] = []
    started = time.monotonic()
    workers = copies * len(runnable)
    for round_no in range(1, rounds + 1):
        begin = time.monotonic()
        with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as pool:
            jobs = {pool.submit(run_test, t, ctx): (t, copy) for t in runnable for copy in range(1, copies + 1)}
            for job in concurrent.futures.as_completed(jobs):
                test, copy = jobs[job]
                ok, output = job.result()
                if ok:
                    passed[test.name] += 1
                else:
                    failures.append((round_no, copy, test.name, output))
                    print(f"FAIL round {round_no} copy {copy}: {test.name}", flush=True)
        print(f"round {round_no}/{rounds}: {workers} runs at once, {time.monotonic() - begin:.1f}s", flush=True)
    print()
    total = copies * rounds
    for test in runnable:
        state = "PASS" if passed[test.name] == total else "FAIL"
        print(f"{state} {test.name}: {passed[test.name]}/{total}")
    for round_no, copy, name, output in failures:
        print(f"\n---- {name} (round {round_no}, copy {copy}) ----")
        print(output.rstrip())
    print(f"\nstress: {len(runnable)} test(s) x {copies} copies x {rounds} rounds, "
          f"{len(failures)} failed run(s) in {time.monotonic() - started:.1f}s")
    return 1 if failures else 0


def main() -> int:
    parser = argparse.ArgumentParser(description="Run every Hades2Together test.")
    parser.add_argument("--tier", choices=("offline", "local", "all"), default="all")
    parser.add_argument("--lua", help="Lua interpreter, may include options, e.g. \"luatex --luaonly\" (else $H2T_LUA, else lua5.4 ... texlua on PATH)")
    parser.add_argument("--scripts", help="installed <Hades II>/Content/Scripts (else $H2T_GAME_SCRIPTS, else the Steam default)")
    parser.add_argument("-k", dest="pattern", action="append", help="run only tests whose name contains this substring (repeat: any of them)")
    parser.add_argument("--list", action="store_true", help="print the manifest and whether each test can run here")
    parser.add_argument("--stress", type=int, metavar="N", help="load rerun: N copies of every selected test at once (all tests together)")
    parser.add_argument("--rounds", type=int, default=3, metavar="R", help="rounds of --stress (default 3)")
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

        if options.stress:
            if options.stress < 1 or options.rounds < 1:
                parser.error("--stress and --rounds take a positive count")
            return stress(tests, ctx, options.stress, options.rounds)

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
