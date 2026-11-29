"""Prepare, drive or independently replay the original cauldron in a disposable Hub_Main."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import time
import uuid

TOOLS = Path(__file__).resolve().parents[1] / "tools"
sys.path.insert(0, str(TOOLS / "campaign"))
from cauldron_scene import facts, party, present, verify
from milestones import CAULDRON


CASES = ("surface_cured", "storm_stop", "time_stop")
PS = ["powershell.exe", "-NoLogo", "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass"]


def write_line(path, record):
    with path.open("a", encoding="utf-8", newline="\n") as log:
        log.write(json.dumps(record, ensure_ascii=False, separators=(",", ":")) + "\n")


def public(*arguments):
    completed = subprocess.run([*PS, "-File", str(TOOLS / "h2t.ps1"), "stage", *arguments],
                               capture_output=True, check=False)
    if completed.returncode:
        raise RuntimeError((completed.stderr or completed.stdout).decode(errors="replace"))
    return completed.stdout.decode("utf-8-sig", errors="replace").strip()


def prepare(stage):
    costs, dialogues = {}, []
    for key in CASES:
        for item in CAULDRON[key][1:]:
            if item.startswith("dialogue:"):
                dialogues.append(item)
            else:
                name, amount = item.split("=")
                costs[name] = costs.get(name, 0) + int(amount)
    seeds = dialogues + [f"{name}={amount}" for name, amount in sorted(costs.items())]
    env = dict(os.environ, H2T_CAULDRON_CASE=stage, H2T_CAULDRON_ENTRY=str(TOOLS / "h2t.ps1"),
               H2T_CAULDRON_SEEDS=",".join(seeds))
    subprocess.run([*PS, "-Command", "[string[]]$items=$env:H2T_CAULDRON_SEEDS.Split(','); "
                    "& $env:H2T_CAULDRON_ENTRY stage prepare $env:H2T_CAULDRON_CASE Hub_Main Cauldron "
                    "-Prerequisite $items; exit $LASTEXITCODE"], env=env, check=True)
    deadline = time.monotonic() + 90
    while time.monotonic() < deadline:
        view = json.loads(public("status", stage))
        if view["state"] == "staged" and view["variant"] == "Cauldron":
            print(f"Prepared {stage} with {len(seeds)} input prerequisites.")
            return
        if view["state"] == "error":
            raise RuntimeError(str(view))
        time.sleep(0.5)
    raise RuntimeError("Preparation timed out")


def drive(stage, folder):
    trace = folder / "cauldron-original.jsonl"
    intents = folder / "cauldron-requests.jsonl"
    seq = 0
    if trace.exists():
        with trace.open(encoding="utf-8") as source:
            seq = sum(1 for line in source if line.strip())
    history = [json.loads(line) for line in intents.read_text(encoding="utf-8").splitlines()] if intents.exists() else []
    root = Path(os.environ["H2T_STAGE_ROOT"]) / stage
    identity = {file: (root / file).read_text(encoding="utf-8-sig").strip()
                for file in ("authority.pid", "authority-start.txt")}
    keys = [CAULDRON[k][0] for k in CASES]
    deadline = time.monotonic() + 95
    while time.monotonic() < deadline:
        view = json.loads(public("status", stage))
        if view.get("preset") != "Hub_Main" or view.get("variant") != "Cauldron" or not view.get("snapshot"):
            raise RuntimeError("Different or stopped cauldron stage")
        for file, wanted in identity.items():
            if (root / file).read_text(encoding="utf-8-sig").strip() != wanted:
                raise RuntimeError("Authority process changed")
        seq += 1
        write_line(trace, dict(seq=seq, at=time.time(), authority=identity, players=view["players"], snapshot=view["snapshot"]))
        state = view.get("cauldron", {})
        world, offers = state.get("world") or {}, state.get("offers", [])
        acks = {row["cauldronAck"]: row for row in state.get("acks", [])}
        if history:
            previous = acks.get(history[-1]["request"], {})
            if previous.get("state") in ("failed", "rejected"):
                raise RuntimeError("Original request stopped: " + str(previous))
            if previous.get("state") != "completed":
                time.sleep(0.35)
                continue
            if history[-1]["kind"] == "close" and world.get("screen") == "none" and party(view, True):
                return
        if not present(world, scoped="true", map="Hub_Main") or not party(view):
            time.sleep(0.35)
            continue
        upgrade = facts(view["snapshot"], "upgrade")
        owned = {key for key in keys if present(upgrade.get(key, {}), value="true", run="true", added="true")}
        already_sent = {row["key"] for row in history if row["kind"] == "recipe"}
        if already_sent - owned:
            time.sleep(0.35)
            continue
        chosen = None
        if world["screen"] == "none" and party(view, True):
            chosen = next((offer for offer in offers if present(offer, kind="interact", handler="UseGhostAdmin")), None)
        elif present(world, screen="GhostAdmin", menuReady="true"):
            for key in keys:
                if key not in owned:
                    chosen = next((offer for offer in offers if present(offer, kind="recipe", key=key,
                                  handler="HandleGhostAdminPurchase")), None)
                    if chosen:
                        break
            if len(owned) == len(keys):
                purchased = facts(view["snapshot"], "purchased")
                if all(present(purchased.get(key, {}), value="true", registered="false") for key in keys):
                    chosen = next((offer for offer in offers if present(offer, kind="close", key="GhostAdmin")), None)
        if not chosen or view.get("queued") or any(row["token"] == chosen["cauldronOffer"] for row in history):
            time.sleep(0.35)
            continue
        request = "cauldron-" + uuid.uuid4().hex
        intent = dict(seq=seq, request=request, token=chosen["cauldronOffer"], generation=world["generation"],
                      kind=chosen["kind"], key=chosen["key"])
        write_line(intents, intent)
        history.append(intent)
        print(f"{seq} {chosen['kind']} {chosen['key']} {chosen['cauldronOffer']}", flush=True)
        response = public("env", stage, "cauldron", request, world["generation"], chosen["cauldronOffer"])
        write_line(folder / "cauldron-submit.jsonl", dict(**intent, response=response))
        deadline = time.monotonic() + 95
    raise RuntimeError("No next stock cauldron action; original state and requests are preserved")


def package(folder):
    trace = folder / "cauldron-original.jsonl"
    for key in CASES:
        recipe, *prerequisites = CAULDRON[key]
        checks, trace_hash = verify(trace, key, recipe, prerequisites)
        log = folder / (key + ".log")
        log.write_text("\n".join([*checks, f"milestoneEvidence={key} source=scene scope={recipe} outcome=verified", ""]),
                       encoding="utf-8")
        proof = dict(artifact=log.name, artifactSha256=hashlib.sha256(log.read_bytes()).hexdigest(),
                     checks=checks, trace=trace.name, traceSha256=trace_hash)
        (folder / (key + ".json")).write_text(json.dumps(dict(schema=1, milestone=key, scope=recipe,
            source="scene", status="verified", evidence=proof), indent=2) + "\n", encoding="utf-8")
        print(f"{key} {len(checks)} native checks, {trace_hash}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=["prepare", "drive", "verify"])
    parser.add_argument("stage")
    parser.add_argument("folder", type=Path)
    args = parser.parse_args()
    if not re.fullmatch(r"[a-z0-9][a-z0-9_-]{0,47}", args.stage):
        parser.error("invalid disposable stage ID")
    args.folder.mkdir(parents=True, exist_ok=True)
    if args.action == "prepare":
        prepare(args.stage)
    else:
        if args.action == "drive":
            drive(args.stage, args.folder)
        package(args.folder)
