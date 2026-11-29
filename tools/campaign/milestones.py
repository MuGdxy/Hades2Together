"""Read campaign acceptance evidence without acting on the stage."""

import argparse
import hashlib
import json
from pathlib import Path
import re
import sys


GUARDIANS = {
    "underworld": (("F", "Hecate"), ("G", "Scylla"), ("H", "Cerberus"), ("I", "Chronos")),
    "surface": (("N", "Polyphemus"), ("O", "Eris"), ("P", "Prometheus"), ("Q", "Typhon")),
}
TESTS = Path(__file__).resolve().parents[2] / "tests"

CAULDRON = {
    "surface_open": ("WorldUpgradeAltRunDoor", "dialogue:HecateAboutHermes01", "resource:PlantFMoly=3",
                     "resource:MixerFBoss=1", "resource:MixerShadow=1"),
    "surface_cured": ("WorldUpgradeSurfacePenaltyCure", "dialogue:MorosGrantsSurfacePenaltyCure01",
                      "resource:PlantGLotus=2", "resource:PlantFNightshade=2", "resource:PlantNMoss=2",
                      "resource:PlantChaosThalamus=2"),
    "storm_stop": ("WorldUpgradeStormStop", "dialogue:HecateAboutStormStop01", "resource:MixerIBoss=1",
                   "resource:MixerQBoss=4", "resource:HadesSpearPoints=1"),
    "time_stop": ("WorldUpgradeTimeStop", "dialogue:ChronosBossWonAgainstHim01", "resource:MixerIBoss=7",
                  "resource:MixerMythic=1"),
}
STORY_TESTS = ("surface_curse_witnessed", "spear_used", "typhon_after_storm_stop", "finale",
               "credits_started", "credits_finished")

MAIN = (
    ("fresh_opening", "Four seats in the fresh stock opening", "F_Opening01"),
    ("underworld", "Four Underworld guardians in order on one night", "underworld"),
    ("surface_open", "Open the surface route at the cauldron", CAULDRON["surface_open"][0]),
    ("surface_curse_witnessed", "Witness the original surface curse dialogue", "MorosGrantsSurfacePenaltyCure01"),
    ("surface_cured", "Lift the surface curse at the cauldron", CAULDRON["surface_cured"][0]),
    ("surface", "Four surface guardians in order on one night", "surface"),
    ("spear_used", "Use the original Hades spear", "HadesSpear01"),
    ("storm_stop", "Purchase the storm incantation", CAULDRON["storm_stop"][0]),
    ("typhon_after_storm_stop", "Defeat Typhon with the storm incantation", "TyphonDefeatedWithStormStop"),
    ("time_stop", "Purchase the time incantation", CAULDRON["time_stop"][0]),
    ("finale", "Complete the original finale", "TrueEndingFinale01"),
    ("credits_started", "Enter the original credits", "EndCredits01"),
    ("credits_finished", "Finish credits with the original ending flag", "ReachedTrueEnding"),
)


def stage_prepare(preset, variant=None, prerequisites=()):
    command = f".\\tools\\h2t.ps1 stage prepare <new-id> {preset}"
    if variant:
        command += f" {variant}"
    if prerequisites:
        command += " -Prerequisite @(" + ", ".join(f"'{entry}'" for entry in prerequisites) + ")"
    return {"preset": preset, "variant": variant, "prerequisites": list(prerequisites), "command": command}


def catalog():
    entries = {key: {"id": key, "goal": goal, "scope": scope, "prepare": None, "verify": None}
               for key, goal, scope in MAIN}
    entries["fresh_opening"]["prepare"] = stage_prepare("Campaign")
    entries["fresh_opening"]["verify"] = ".\\tools\\h2t.ps1 campaign run <new-id> main --rooms 1"
    for key, (_, *prerequisites) in CAULDRON.items():
        entries[key]["prepare"] = stage_prepare("Hub_Main", prerequisites=prerequisites)
        if (TESTS / "campaign_milestone_cauldron.ps1").is_file():
            entries[key]["verify"] = f".\\tests\\campaign_milestone_cauldron.ps1 -Milestone {key} -Id <id> -Prepare (omit -Prepare to reuse)"
    story_test = TESTS / "campaign_milestone_story.lua"
    entries["spear_used"]["prepare"] = stage_prepare("HadesSpear", prerequisites=("dialogue:ZagreusPastMeeting04_3",))
    entries["spear_used"]["verifyScene"] = "python -B tests/campaign_milestone_spear.py <stage-id> <evidence-directory>"
    for key in ("finale", "credits_started", "credits_finished"):
        entries[key]["prepare"] = stage_prepare("EndingCredits")
        entries[key]["verifyScene"] = "python -B tests/campaign_milestone_credits.py <stage-id> <evidence-directory>"
    if story_test.is_file():
        source = story_test.read_text(encoding="utf-8-sig")
        for key in STORY_TESTS:
            if re.search(rf"\b{key}\s*=", source):
                entries[key]["verify"] = f'texlua tests/campaign_milestone_story.lua "<Hades II>/Content/Scripts" {key}'
    for route, guardians in GUARDIANS.items():
        entries[route]["guardians"] = [f"guardian_{guardian.lower()}" for _, guardian in guardians]
        if (TESTS / "test_campaign_milestones.py").is_file():
            entries[route]["verify"] = ("python -B -m unittest discover -s tests -p test_campaign_milestones.py "
                                        f"-k test_{route}_route")
            entries[route]["verifyScope"] = "Journal aggregation fixtures only."
        for biome, guardian in guardians:
            key = f"guardian_{guardian.lower()}"
            entries[key] = {"id": key, "goal": f"{guardian} stock encounter and settled clear",
                            "scope": guardian, "parent": route, "biome": biome,
                            "prepare": stage_prepare("Guardian", variant=guardian),
                            "verify": (".\\tools\\h2t.ps1 stage status <id> and stage env <id> "
                                       "guardian <request> <generation> <offered-token>")}
            if route == "surface":
                entries[key]["verify"] = "python -B tools/campaign/guardian_scene.py drive <id> <recording-directory>"
                entries[key]["verifyScope"] = f"Seed resource:Mixer{biome}Boss=0 for wallet readback. See docs/stage-setup.md."
    return entries


def read_json(path):
    with path.open(encoding="utf-8-sig") as file:
        result = json.load(file)
    if not isinstance(result, dict):
        raise ValueError(f"{path} must contain a JSON object")
    return result


def prepared_stage(path, entry):
    prepare = entry["prepare"]
    if (not prepare or not (path / "stage.ps1").is_file()
            or (path / "stage-name.txt").read_text(encoding="utf-8-sig").strip() != prepare["preset"]):
        raise ValueError(f"{path} is not a prepared stage for {entry['id']}")
    variant = prepare["variant"]
    if variant and (path / "guardian-state.txt").read_text(encoding="utf-8-sig").strip() != variant:
        raise ValueError(f"{path} is not the {variant} Guardian stage")
    if prepare["prerequisites"]:
        # Hub prerequisites are applied in RoomLogic; run stages apply them in StartNewGame.
        script = "RunLogic.lua" if prepare["preset"] == "HadesSpear" else "RoomLogic.lua"
        lua = (path / "Content" / "Scripts" / script).read_text(encoding="utf-8-sig")
        seeded = {(kind, key): value for kind, key, value in
                  re.findall(r'\{ kind = "(\w+)", key = "(\w+)", requested = (\w+) \}', lua)}
        for prerequisite in prepare["prerequisites"]:
            kind, _, subject = prerequisite.partition(":")
            key, _, minimum = subject.partition("=")
            value = seeded.get((kind, key), "")
            ready = (value.isdecimal() and int(value) >= int(minimum)) if minimum else value == "true"
            if not ready:
                raise ValueError(f"{path} is missing staged prerequisite {prerequisite}")
    return {"source": "scene", "status": "prepared", "artifact": str(path),
            "preset": prepare["preset"], "variant": variant, "prerequisites": prepare["prerequisites"]}


def read_segment(path, entries):
    result = read_json(path)
    key, source, status = (result.get(field) for field in ("milestone", "source", "status"))
    if (result.get("schema") != 1 or key not in entries or source not in {"scene", "installed-script"}
            or status not in {"verified", "prepared", "missing"}):
        raise ValueError(f"{path} has an invalid segment schema, milestone, source or status")
    entry = entries[key]
    if "scope" in result and result["scope"] != entry["scope"]:
        raise ValueError(f"{path} has the wrong scope for {key}")
    evidence = result.get("evidence")
    if not isinstance(evidence, dict) or not isinstance(evidence.get("artifact"), str) or not evidence["artifact"]:
        raise ValueError(f"{path} must identify its original evidence.artifact")
    artifact = (path.parent / evidence["artifact"]).absolute()
    if status == "prepared" and artifact.is_dir():
        if source != "scene":
            raise ValueError(f"{path} must identify a scene package for prepared status")
        return key, {**prepared_stage(artifact, entry), "index": str(path)}

    raw = artifact.read_bytes()
    digest = hashlib.sha256(raw).hexdigest()
    wanted = evidence.get("artifactSha256", evidence.get("sha256"))
    if (wanted is not None and (not isinstance(wanted, str) or wanted.lower() != digest)
            or status in {"verified", "prepared"} and wanted is None):
        raise ValueError(f"{path} must match the SHA-256 of {artifact}")
    checks = evidence.get("checks", result.get("checks", []))
    lines = raw.decode("utf-8-sig").splitlines()
    if status in {"verified", "prepared"}:
        marker = f"milestoneEvidence={key} source={source} scope={entry['scope']} outcome={status}"
        matches = [index for index, line in enumerate(lines) if line == marker]
        if len(matches) != 1 or (status == "verified" and key in GUARDIANS):
            raise ValueError(f"{artifact} lacks a single independent {status} {entry['scope']} result")
        end = matches[0]
        start = next((i + 1 for i in range(end - 1, -1, -1) if lines[i].startswith("milestoneEvidence=")), 0)
        lines = lines[start:end]
        if status == "verified" and key in CAULDRON:
            if source == "scene":
                if __package__:
                    from .cauldron_scene import verify
                else:
                    from cauldron_scene import verify
                name = evidence.get("trace")
                if not isinstance(name, str) or not name:
                    raise ValueError(f"{path} must identify its native stage snapshots")
                recipe, *prerequisites = CAULDRON[key]
                observed, trace_hash = verify(path.parent / name, key, recipe, prerequisites)
                if trace_hash != evidence.get("traceSha256") or any(check not in lines for check in observed):
                    raise ValueError(f"{path} does not match the original cauldron snapshots")
            else:
                check_cauldron_settlement(artifact, lines, key)
    lines = set(lines)
    if not isinstance(checks, list) or any(not isinstance(line, str) or not line.strip() or line not in lines for line in checks):
        raise ValueError(f"{path} names checks absent from {artifact}")
    if status in {"verified", "prepared"} and not checks:
        raise ValueError(f"{path} must identify the successful checks in {artifact}")
    command = result.get("command")
    if command is not None and (not isinstance(command, str) or not command.strip() or "\n" in command or "\r" in command):
        raise ValueError(f"{path} has an invalid single-segment command")
    return key, {"source": source, "status": status, "scope": entry["scope"], "artifact": str(artifact),
                 "sha256": digest, "checks": checks, "index": str(path), "command": command}


def check_cauldron_settlement(artifact, lines, key):
    def matching(pattern):
        return [match.groupdict() for line in lines if (match := re.fullmatch(pattern, line))]

    payments = matching(r"settlement resource=(?P<resource>\w+) before=(?P<before>\d+) cost=(?P<cost>\d+) "
                        r"after=(?P<after>\d+) lifetimeSpent=(?P<lifetime>\d+) runSpent=(?P<run>\d+) afterRepeat=(?P<repeat>\d+)")
    shortages = matching(r"check=shortage-rejected ingredient=(?P<resource>\w+) available=(?P<available>\d+) "
                         r"required=(?P<cost>\d+) spent=0 upgrade=false")
    reopen = matching(r"check=reopen-purchased repeatRegistered=false affordable=(?P<affordable>true|false) chargeCount=1")
    still_affordable = all(int(row["after"]) >= int(row["cost"]) for row in payments)
    costs = dict(re.fullmatch(r"resource:(\w+)=(\d+)", item).groups()
                 for item in CAULDRON[key][1:] if item.startswith("resource:"))
    if ({row["resource"]: row["cost"] for row in payments} != costs or len(payments) != len(costs)
            or {row["resource"]: row["cost"] for row in shortages} != costs or len(shortages) != len(costs)
            or any(row["after"] != row["repeat"] or row["cost"] != row["run"] or row["cost"] != row["lifetime"]
                   or int(row["before"]) - int(row["after"]) != int(row["cost"]) for row in payments)
            or any(int(row["available"]) >= int(row["cost"]) for row in shortages)
            or "check=upgrade-record before=false owned=true lifetimeAdded=true runAdded=true" not in lines
            or reopen != [{"affordable": str(still_affordable).lower()}]
            or key == "surface_cured"
            and "check=OpeningGeneratedN.SurfacePenalty eligibleBefore=true eligibleAfter=false" not in lines):
        raise ValueError(f"{artifact} does not demonstrate the stock cost, upgrade, shortage and duplicate-charge checks for {key}")


def collect(args, load_journal):
    entries = catalog()
    journal = None
    if args.journal or args.id:
        directory = args.journal or args.store / ".campaign" / args.id
        journal = load_journal(directory.absolute(), args.id)
    for key, entry in entries.items():
        witness = None
        if journal:
            proof = journal.evidence
            witness = (proof.guardian_milestones.get(entry["biome"]) if "biome" in entry
                       else proof.milestones.get(key))
        entry["campaign"] = {"status": "verified" if witness else "missing", "evidence": witness}
        entry["independent"] = {"status": "missing", "results": []}
    indices = []
    for path in args.segment:
        if path.is_dir():
            matches = [path / f"{key}.json" for key in entries if (path / f"{key}.json").is_file()]
            if not matches:
                raise ValueError(f"{path} contains no milestone result indices")
            indices.extend(matches)
        else:
            indices.append(path)
    for path in dict.fromkeys(indices):
        key, result = read_segment(path.absolute(), entries)
        entries[key]["independent"]["results"].append(result)
    for prepared in dict.fromkeys(args.prepared):
        key, separator, path = prepared.partition("=")
        if not separator or key not in entries or not path:
            raise ValueError("Use --prepared MILESTONE=STAGE_DIRECTORY")
        entries[key]["independent"]["results"].append(prepared_stage(Path(path).absolute(), entries[key]))
    for entry in entries.values():
        results = entry["independent"]["results"]
        entry["independent"]["status"] = next((status for status in ("verified", "prepared")
                                                if any(item["status"] == status for item in results)), "missing")
        sources = []
        if entry["campaign"]["status"] == "verified":
            sources.append("campaign")
        if any(result["source"] == "scene" and result["status"] == "verified" for result in results):
            sources.append("scene")
        entry["coverage"] = {"status": "covered" if sources else "missing", "sources": sources}
    for route in GUARDIANS:
        entry = entries[route]
        children = entry["guardians"]
        covered = [key for key in children if entries[key]["coverage"]["status"] == "covered"]
        entry["coverage"].update(coveredGuardians=covered, remainingGuardians=[key for key in children if key not in covered],
                                 sameNight=entry["campaign"]["status"])
        if len(covered) == len(children):
            entry["coverage"]["status"] = "covered"
            entry["coverage"]["sources"].append("guardian_segments")
    covered = [key for key, _, _ in MAIN if entries[key]["coverage"]["status"] == "covered"]
    journal_keys = [key for key, _, _ in MAIN if entries[key]["campaign"]["status"] == "verified"]
    return {"journal": ({"path": str(journal.path), "records": journal.seq, "partialTail": journal.partial_tail}
                        if journal else None),
            "coverage": {"covered": len(covered), "total": len(MAIN), "journalVerified": len(journal_keys),
                         "coveredMilestones": covered, "remainingMilestones": [key for key, _, _ in MAIN if key not in covered]},
            "milestones": [entries[key] for key, _, _ in MAIN],
            "guardians": {route: [entry for entry in entries.values() if entry.get("parent") == route]
                          for route in GUARDIANS}}


def print_checklist(report):
    journal = report["journal"]
    if journal:
        partial = " (incomplete final line excluded)" if journal["partialTail"] else ""
        print(f"Campaign journal {journal['path']} ({journal['records']} records){partial}")
    coverage = report["coverage"]
    print(f"Native campaign and four-player scene coverage {coverage['covered']}/{coverage['total']}; "
          f"campaign journal alone {coverage['journalVerified']}/{coverage['total']}")
    if coverage["remainingMilestones"]:
        print("Remaining native milestones  " + ", ".join(coverage["remainingMilestones"]))
    print("Milestone | Campaign journal | Independent evidence")
    print("Independent results cover the checks in their source artifacts.")
    for entry in report["milestones"] + [item for group in report["guardians"].values() for item in group]:
        campaign, independent = entry["campaign"], entry["independent"]
        suffix = f" [record {campaign['evidence']['record']}]" if isinstance(campaign["evidence"], dict) else ""
        print(f"{entry['id']} ({entry['goal']}) | {campaign['status']}{suffix} | {independent['status']}")
        if entry["prepare"]:
            print(f"  Prepare  {entry['prepare']['command']}")
        if "guardians" in entry:
            print(f"  Guardians in order  {', '.join(entry['guardians'])}")
            native = entry["coverage"]
            print(f"  Native guardians {len(native['coveredGuardians'])}/{len(entry['guardians'])}  "
                  f"{', '.join(native['coveredGuardians']) or 'none'}; same night in campaign {native['sameNight']}")
        if entry["verify"] or not any(item.get("command") for item in independent["results"]):
            print(f"  Verify   {entry['verify'] or 'no independent verification entry'}")
        if entry.get("verifyScope"):
            print(f"    {entry['verifyScope']}")
        for item in independent["results"]:
            print(f"  {item['source']} {item['status']}  {item['artifact']}")
            for check in item.get("checks", []):
                print(f"    {check}")
            if item.get("command"):
                print(f"  Verify   {item['command']}")


def main(arguments, load_journal):
    parser = argparse.ArgumentParser(
        prog="campaign milestones", description=__doc__,
        epilog=("A segment index uses schema 1, milestone, source (scene or installed-script), status, "
                "and evidence.artifact (relative to the index). Verified and prepared logs require a matching "
                "artifactSha256, checks copied from the scoped artifact, and its milestoneEvidence marker. "
                "Use --prepared for a stage package. Neither input advances the original campaign."))
    parser.add_argument("id", nargs="?", help="Campaign ID in the local stage store")
    parser.add_argument("--journal", type=Path, help="directory containing owner.json and events.jsonl")
    parser.add_argument("--segment", type=Path, action="append", default=[],
                        help="independent result index JSON, or directory of <milestone>.json indices, with scoped SHA-256 artifacts (repeatable)")
    parser.add_argument("--prepared", action="append", default=[], metavar="MILESTONE=STAGE_DIRECTORY",
                        help="prepared stage package (repeatable)")
    parser.add_argument("--json", action="store_true", help="machine-readable checklist")
    parser.add_argument("--store", type=Path, required=True, help=argparse.SUPPRESS)
    try:
        args = parser.parse_args(arguments)
        report = collect(args, load_journal)
    except (OSError, TypeError, ValueError) as error:
        print(f"Campaign milestones could not read evidence: {error}", file=sys.stderr)
        return 2
    if args.json:
        print(json.dumps(report, indent=2))
    else:
        print_checklist(report)
    return 0
