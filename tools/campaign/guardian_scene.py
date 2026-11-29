"""Drive a disposable surface Guardian through the public stage CLI, or replay a recording."""

import argparse
from datetime import datetime, timezone
import hashlib
import json
import os
from pathlib import Path
import sys
import time

if not __package__:
    sys.path.insert(0, str(Path(__file__).resolve().parents[2]))
from tools.campaign.milestones import GUARDIANS
from tools.campaign.runner import Blocked, ID, PID, TOOLS, atomic_json, code_version, require, writer_lock
from tools.campaign.stage_transport import StageTransport

BIOMES = {name: biome for biome, name in GUARDIANS["surface"]}
MATERIAL = "MixerMythic"
STORM_FLAG = "TyphonDefeatedWithStormStop"


def json_file(path):
    return json.loads(path.read_text(encoding="utf-8-sig"))


def records(path):
    with path.open(encoding="utf-8-sig") as stream:
        return [json.loads(line) for line in stream]


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def log(path, value):
    with path.open("a", encoding="utf-8") as stream:
        stream.write(json.dumps(value, ensure_ascii=False, separators=(",", ":")) + "\n")
        stream.flush()
        os.fsync(stream.fileno())


def native_rows(frame, prefix):
    return [dict(part.split("=", 1) for part in line.split() if "=" in part)
            for line in frame["raw"].splitlines() if line.startswith(prefix + "=")]


def subject(variant):
    return "TyphonHead" if variant == "Typhon" else variant


def resource(variant):
    return f"Mixer{BIOMES[variant]}Boss"


def material(frame, name):
    return next((row for row in native_rows(frame, "stagePrerequisite")
                 if row["stagePrerequisite"] == "resource" and row["key"] == name), {})


def storm(frame):
    return next((row for row in frame["facts"] if row.get("kind") == "flag" and row.get("key") == STORM_FLAG), {})


def connections(frame, *, playable=False):
    players = sorted(frame["players"], key=lambda p: p["requestedSeat"])
    if len(players) != 4:
        return None
    seats = {r["stageSeat"]: r for r in native_rows(frame, "stageSeat")}
    signed, actors = [], set()
    for n, player in enumerate(players, 1):
        seat = str(n)
        if (player["requestedSeat"] != n or player.get("assigned") != seat or player.get("managed") != "joined"
                or player.get("connected") != "true" or not player.get("connection")):
            return None
        if playable:
            hero, actor, slot = player.get("hero") or {}, player.get("actor"), seats.get(seat, {})
            if (player.get("inputBound") != "true" or player.get("eligible") != "true" or not actor
                    or hero.get("seat") != seat or hero.get("id") != actor or hero.get("alive") != "true"
                    or hero.get("connected") != "true" or not int(hero["hp"].split("/")[0]) > 0
                    or slot.get("actor") != actor or slot.get("inputBound") != "true" or slot.get("eligible") != "true"):
                return None
            actors.add(actor)
        signed.append((seat, player["name"], player["connection"]))
    if len({s[2] for s in signed}) != 4 or (playable and len(actors) != 4):
        return None
    return signed


def first(values, why):
    match = next(iter(values), None)
    require(match is not None, why)
    return match


def confirmed(frames, actions):
    offers, success = {}, {}
    intents, sent = {}, set()
    for action in actions:
        token = action.get("token")
        if action["status"] == "intent":
            require(token not in intents, f"Multiple recorded attempts to submit {token}")
            intents[token] = action
        elif action["status"] == "submit" and action["rc"] == 0:
            sent.add((token, action["request"]))
    for frame in frames:
        for quote in frame["offers"]:
            offers.setdefault(quote["guardianOffer"], (frame, quote))
        for ack in frame["acks"]:
            token, request = ack["token"], ack["request"]
            if ack["state"] != "completed" or token in success or token not in intents:
                continue
            action = intents[token]
            require(token in offers and (token, request) in sent and action["request"] == request,
                    f"Receipt {request} has no matching offer and recorded submission")
            quote_frame, quote = offers[token]
            require(quote == action["offer"] and quote["kind"] == ack["kind"] and quote["key"] == ack["key"]
                    and quote_frame["world"]["generation"] == action["generation"] == ack["generation"]
                    and quote_frame["seq"] <= action["seq"] <= frame["seq"], f"Receipt {request} changed scope")
            success[token] = (quote, ack, frame, action)
    return list(success.values())


def settled_pickup(frames, success, original, name):
    drop = name + "Drop"
    matches = [value for value in success if value[1]["kind"] == "interact" and value[1]["key"] == drop]
    require(len(matches) == 1, f"Expected one successful original {drop} interaction")
    quote, ack, frame, action = matches[0]
    require(quote.get("handler") == ack.get("handlerObserved") == "UseConsumableItem"
            and quote.get("id") == ack.get("sourceId") and ack.get("sourceName") == drop
            and ack.get("reason") == "stock_use_observed" and quote.get("required") == "true",
            f"Receipt for {drop} does not identify its original required item")
    start = material(original, name)
    require(all(start.get(field) == "0" for field in ("requested", "seeded", "current", "runGained", "runSpent")),
            f"Missing original {name} zero balance")
    paid = first((f for f in frames if f["seq"] >= action["seq"] and material(f, name).get("current") == "1"),
                 f"Missing {name} wallet increment")
    end = material(paid, name)
    require(end["runGained"] == "1" and end["runSpent"] == "0"
            and int(end["lifetimeCurrent"]) == int(start["lifetimeCurrent"]) + 1, f"Inconsistent {name} settlement")
    note = f"Frame {frame['seq']} stock UseConsumableItem on {drop}/{ack['sourceId']}; frame {paid['seq']} {name} 0 -> 1, runGained=1, lifetime +1."
    return ack, paid, note


def replay(directory):
    """Check source frames, receipts, wallet changes, load and rebinding without a game process."""
    frames, actions = records(directory / "views.jsonl"), records(directory / "commands.jsonl")
    authority = json_file(directory / "authority.json")
    require(frames and [f["seq"] for f in frames] == list(range(1, len(frames) + 1)), "Non-contiguous native recording")
    variant = frames[0]["world"].get("variant")
    require(variant in BIOMES and int(authority["pid"]) > 0, "Missing native surface Guardian authority")
    for f in frames:
        require(f["id"] == authority["stage"] and f["world"].get("variant") == variant, "Recording changes stage or Guardian")
        require(any(line.startswith("OK role=serve ") for line in f["raw"].splitlines()), "Expected the native dedicated server view")
        require(native_rows(f, "guardianWorld") == [f["world"]]
                and native_rows(f, "guardianAck") == f["acks"] and native_rows(f, "guardianOffer") == f["offers"]
                and native_rows(f, "guardianFact") == f["facts"], f"Frame {f['seq']} differs from its raw native measurements")
        process = PID.search(f["raw"])
        require(process and int(process[1]) == int(authority["pid"]), f"Different native process at frame {f['seq']}")
    boss, arena = subject(variant), f"{BIOMES[variant]}_Boss01"
    success = confirmed(frames, actions)
    ko, kill, terminal, attempt = first((v for v in success if v[1].get("targetName") == boss
        and v[1].get("method") == "guardianKill" and v[1]["kind"] == "clear"), f"Missing settled {boss} guardianKill")
    original = frames[attempt["seq"] - 1]
    world = original["world"]
    party = connections(original, playable=True)
    expected_encounter = f"Boss{boss}01"
    require(party and world["map"] == arena and world["dream"] == "false" and world["scoped"] == "true"
            and world["encounterState"] == "active" and world["encounter"] == world["expectedEncounter"] == expected_encounter == ko["key"],
            "Boss action lacks four playable seats in its original active encounter")
    require(ko.get("targetId") == kill.get("targetId") and kill.get("reason") == "stock_clear_returned"
            and kill.get("targetDead") == "true" and int(kill["workerStarted"]) == int(kill["workerReturned"]) > 0
            and kill["workerPending"] == kill["workerInFlight"] == "0", "Unsettled original boss death")
    require(any(r.get("kind") == "actor" and r.get("key") == boss and r.get("id") == ko["targetId"]
                for r in original["facts"]), "The original actor was absent at dispatch")
    require(all(connections(f) in (None, party) for f in frames), "Four-seat TCP identities changed in the recording")
    scope = ("map", "generation", "instance", "night", "encounter")
    completed = first((f for f in frames if f["seq"] >= original["seq"] and f["world"]["encounterState"] == "complete"
                       and all(f["world"].get(k) == world.get(k) for k in scope)), "Missing stock encounter completion")
    children = [v for v in success if v[0].get("parentRequest") == kill["request"]]
    clear_screens = []
    def continuation(q):
        return tuple(q.get(k) for k in ("kind","key","event","line","screenInstance","sourceId"))
    observed = {continuation(q) for f in frames for q in f["offers"] if q.get("parentRequest") == kill["request"]}
    require(observed == {continuation(q) for q, _, _, _ in children}, "An observed boss continuation lacks its own receipt")
    for quote, ack, frame, _ in children:
        require(ack.get("parentRequest") == kill["request"] and all(ack.get(field) == world[key] for field, key in
                (("observedMap", "map"), ("observedNight", "night"), ("observedGeneration", "generation"),
                 ("observedInstance", "instance"))), f"Post-boss continuation crossed the original encounter at {frame['seq']}")
        if quote["kind"] == "close":
            require(ack.get("handlerObserved") == "CloseRunClearScreen" and ack.get("reason") == "stock_run_clear_closed"
                    and ack.get("screenClosed") == "true", "Missing original RunClear closed receipt")
            clear_screens.append(frame["seq"])
        else:
            require(quote["kind"] == "advance" and ack.get("reason") == "stock_dialogue_advanced", "Invalid boss dialogue receipt")
    reward, paid, reward_note = settled_pickup(frames, success, original, resource(variant))
    door, arrival_ack, door_frame, door_intent = first((v for v in success if v[1]["kind"] == "exit"
        and v[1].get("reason") == "stock_exit_arrival_observed"), "Missing actual assigned exit receipt")
    destination = arrival_ack["destination"]
    require(door.get("purpose") == "guardianExit" and door.get("destinationMode") == "assigned"
            and door.get("key") == door.get("destination") == destination and door.get("id") == arrival_ack.get("sourceId")
            and door.get("handler") == arrival_ack.get("handlerObserved") == "AttemptUseDoor"
            and arrival_ack.get("pressed") == arrival_ack.get("departureObserved") == "true"
            and completed["seq"] <= door_intent["seq"] and paid["seq"] <= door_intent["seq"]
            and frames[door_intent["seq"] - 1]["world"].get("required") == "0", "The exit did not follow the original settlement")
    arrival = first((f for f in frames if f["seq"] >= door_intent["seq"] and f["world"]["map"] == destination),
                    "No native destination load")
    require(int(arrival["world"]["generation"]) == int(world["generation"]) + 1 == int(arrival_ack["arrivedGeneration"])
            and arrival["world"]["night"] == arrival_ack["arrivedNight"] == world["night"]
            and arrival["world"]["instance"] == arrival_ack["arrivedInstance"], "Destination scope differs from its receipt")
    rebound = first((f for f in frames if f["seq"] >= arrival["seq"] and f["world"]["map"] == destination
                     and f["world"]["instance"] == arrival_ack["arrivedInstance"] and connections(f, playable=True) == party),
                    "Four original connections did not regain play at the destination")
    require(material(rebound, resource(variant)).get("current") == "1", "Base reward not retained at destination")
    notes = [
        f"Frame {original['seq']} four playable TCP seats in {arena} with {world['encounter']} active.",
        f"Frame {terminal['seq']} original {boss}/{kill['targetId']} guardianKill returned {kill['workerReturned']}/{kill['workerStarted']}.",
        f"Frame {completed['seq']} same non-dream encounter completed.",
        f"Linked post-boss dialogue confirmations {sum(v[0]['kind'] == 'advance' for v in children)}; original RunClear closure frames {clear_screens}.",
        reward_note,
        f"Frame {door_frame['seq']} stock AttemptUseDoor/{door['id']} departure confirmed for {destination}.",
        f"Frame {arrival['seq']} native adjacent load and frame {rebound['seq']} original four bound and playable.",
    ]
    results = {f"guardian_{variant.lower()}": (variant, notes)}
    if variant == "Typhon":
        require(len(clear_screens) == 1, "Typhon's original RunClear was not closed")
        initial = storm(original)
        if initial.get("upgrade") == "true":
            start = [r for r in native_rows(original, "stagePrerequisite") if r.get("key") == "WorldUpgradeStormStop"]
            require(len(start) == 1 and all(start[0].get(k) == "true" for k in ("requested","seeded","current","owned"))
                    and start[0].get("run") == "false" and initial.get("value") == "false"
                    and not initial.get("handlerObserved"), "Storm-stop ownership or original uncompleted flag differs")
            bonus, bonus_paid, bonus_note = settled_pickup(frames, success, original, MATERIAL)
            spawned = first((f for f in frames if f["world"]["map"] == arena and storm(f).get("value") == "true"
                             and storm(f).get("handlerObserved") == "CheckTyphonReward"
                             and storm(f).get("sourceId") == bonus["sourceId"]
                             and storm(f).get("sourceName") == bonus["sourceName"]), "Missing original CheckTyphonReward item")
            require(spawned["seq"] <= bonus_paid["seq"] <= door_intent["seq"] and bonus["sourceId"] != reward["sourceId"]
                    and material(rebound, MATERIAL).get("current") == "1", "Bonus reward or its timing differs")
            results["typhon_after_storm_stop"] = (STORM_FLAG, [
                f"Frame {original['seq']} WorldUpgradeStormStop originally owned; {STORM_FLAG}=false; both material balances zero.",
                f"Frame {spawned['seq']} original CheckTyphonReward set {STORM_FLAG}=true and produced required MixerMythicDrop/{bonus['sourceId']}.",
                bonus_note, reward_note, notes[-1],
            ])
    return results


def choose(frame, party, intents):
    world = frame["world"]
    variant = world.get("variant")
    if variant not in BIOMES or world.get("scoped") != "true" or not connections(frame):
        return None
    offers = [o for o in frame["offers"] if o["guardianOffer"] not in intents]
    owned = {entry["request"] for entry in intents.values()}
    child = next((o for o in offers if o["kind"] in ("advance", "close") and o.get("parentRequest") in owned), None)
    if child:
        return child
    if world.get("screen") == "Dialog":
        return next((o for o in offers if o["kind"] == "advance" and not o.get("parentRequest")
                     and o["key"] == world.get("dialogue") and o.get("event") == "NarrativeLineNextInput"), None)
    if not party or any(a["state"] == "accepted" for a in frame["acks"]):
        return None
    if world.get("encounterState") != "complete":
        return next((o for o in offers if o["kind"] == "clear" and o.get("method") == "guardianKill"
                     and o.get("targetName") == subject(variant)), next((o for o in offers if o["kind"] == "clear"), None))
    names = [resource(variant)]
    flag = storm(frame)
    if flag.get("upgrade") == "true":
        if flag.get("value") != "true" or flag.get("handlerObserved") != "CheckTyphonReward":
            return None
        names.append(MATERIAL)
    for name in names:
        drop = name + "Drop"
        earned = any(a["state"] == "completed" and a["request"] in owned and a.get("sourceName") == drop
                     and a.get("handlerObserved") == "UseConsumableItem" for a in frame["acks"])
        if earned and material(frame, name).get("current") == "1":
            continue
        return next((o for o in offers if o["kind"] == "interact" and o["key"] == drop
                     and o.get("handler") == "UseConsumableItem" and o.get("required") == "true"
                     and (name != MATERIAL or o.get("id") == flag.get("sourceId"))), None)
    if world["required"] == "0":
        return next((o for o in offers if o["kind"] == "exit" and o.get("purpose") == "guardianExit"
                     and o.get("destinationMode") == "assigned" and o.get("destination") == o["key"]
                     and o.get("handler") == "AttemptUseDoor"), None)
    return None


def signature(frame, offer, adapter):
    world = frame["world"]
    operator = offer.get("useActor") or offer.get("actorId") or world.get("primaryActor")
    hero = next((p["hero"] for p in frame["players"] if p.get("actor") == operator and p.get("hero")), {})
    target = offer.get("id") or offer.get("targetId")
    enemy = next((f for f in frame["facts"] if f.get("kind") == "actor" and f.get("id") == target), {})
    position = [round(float(hero[axis])) if hero.get(axis) not in (None, "none", "unknown") else None for axis in ("x","y")]
    return [adapter, [world.get(k) for k in ("map","instance","generation","night","phase","screen","encounterState","required")],
            [offer.get(k) for k in ("kind","key","id","targetId","handler","method","mode","destination","targetX","targetY",
                                     "distance","range","focused","approachMethod")], operator, position, enemy.get("hp")]


def audit_decisions(directory):
    """Feed the recorded offers to the live selection logic without submitting any commands."""
    intents, party = {}, None
    actions = [a for a in records(directory / "commands.jsonl") if a["status"] == "intent"]
    by_frame = {a["seq"]: a for a in actions}
    require(len(by_frame) == len(actions), "More than one intent from a single poll")
    for f in records(directory / "views.jsonl"):
        if f["world"].get("scoped") == "true":
            party = party or connections(f, playable=True)
        action = by_frame.get(f["seq"])
        if action:
            require(choose(f, party, intents) == action["offer"], f"Live selection differs from recorded intent at frame {f['seq']}")
            intents[action["token"]] = action
    require(len(intents) == len(actions), "Command references a missing frame")


def output_results(directory, output):
    results = replay(directory)
    hashes = {name: digest(directory / name) for name in ("views.jsonl","commands.jsonl","authority.json")}
    authority = json_file(directory / "authority.json")
    for key, (scope, checks) in results.items():
        print(key, "verified")
        if output is None:
            continue
        artifact = output / (key + ".log")
        output.mkdir(parents=True, exist_ok=True)
        report = [f"isolated-scene={authority['stage']} pid={authority['pid']} role=serve",
                  *(f"{name} sha256={value}" for name, value in hashes.items()), *checks,
                  f"milestoneEvidence={key} source=scene scope={scope} outcome=verified"]
        artifact.write_text("\n".join(report)+"\n", encoding="utf-8")
        atomic_json(output / (key+".json"), {"schema":1, "milestone":key, "scope":scope,
                    "source":"scene", "status":"verified", "evidence":{"artifact":artifact.name,
                    "artifactSha256":digest(artifact), "checks":checks}})


def drive(stage_id, directory, seconds):
    require(ID.fullmatch(stage_id), "Invalid stage id")
    store = Path(os.environ.get("H2T_STAGE_ROOT", Path(os.environ["USERPROFILE"]) / "Hades2Together/stages"))
    package = store / stage_id
    require((package / "stage-name.txt").read_text(encoding="utf-8-sig").strip() == "Guardian",
            "Prepare the requested Guardian through the public CLI first")
    adapter = package / "Ship/ReturnOfModding/plugins/MuGdxy-Hades2Together/hack/campaign_actions.lua"
    directory.mkdir(parents=True, exist_ok=True)
    with writer_lock(package, "guardian-drive.lock"):
        transport = StageTransport(TOOLS, os.environ.copy())
        try:
            record_live(transport, stage_id, package, adapter, directory, seconds)
        finally:
            transport.close()


def record_live(transport, stage_id, package, adapter_path, directory, seconds):
    view_log, command_log, identity_file = (directory / name for name in ("views.jsonl", "commands.jsonl", "authority.json"))
    saved = json_file(identity_file) if identity_file.exists() else {}
    require(saved or (not view_log.exists() and not command_log.exists()), "Recording is missing its authority identity")
    require(not saved or saved["stage"] == stage_id, "Recording belongs to a different stage")
    frames = records(view_log) if view_log.exists() else []
    history = records(command_log) if command_log.exists() else []
    intents = {a["token"]:a for a in history if a["status"] == "intent"}
    failures = {a["token"] for a in history if a["status"] == "terminal"}
    ambiguous = set(intents).difference(a["token"] for a in history if a["status"] == "submit")
    party = next((p for f in frames if f["world"].get("scoped") == "true" and (p := connections(f, playable=True))), None)
    seq = len(frames)
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        code, raw_view, error = transport.call(["stage","status",stage_id])
        require(code == 0, error or "Cannot read the selected stage")
        view = json.loads(raw_view)
        require(view.get("id") == stage_id and view.get("preset") == "Guardian" and view.get("variant") in BIOMES,
                "Expected a prepared surface Guardian")
        native = view.get("guardian") or {}
        raw, world = view.get("snapshot") or "", native.get("world") or {}
        process = PID.search(raw)
        require(process and world.get("variant") == view["variant"], "Start the native Guardian before driving it")
        pid = int(process[1])
        ticks = (package / "authority-start.txt").read_text(encoding="utf-8-sig").strip()
        if not saved:
            saved = {"stage":stage_id, "pid":pid, "startTicks":ticks, "path":str(package / "Ship/Hades2.exe"),
                     "revision":code_version(), "adapterSha256":digest(adapter_path)}
            atomic_json(identity_file, saved)
        require(pid == saved["pid"] and (not saved.get("startTicks") or saved["startTicks"] == ticks),
                "Original process changed; use a new recording for a fresh instance")
        seq += 1
        frame = {"seq":seq, "id":stage_id, "utc":datetime.now(timezone.utc).isoformat(), "raw":raw,
                 "world":world, "offers":native["offers"], "acks":native["acks"], "facts":native["facts"], "players":view["players"]}
        log(view_log, frame)
        if world.get("scoped") == "true":
            party = party or connections(frame, playable=True)
        require(not party or connections(frame) in (None, party), "Original four-seat connections changed")
        for ack in frame["acks"]:
            token = ack["token"]
            if token in ambiguous:
                saved_action = intents[token]
                require(ack["request"] == saved_action["request"] and ack["generation"] == saved_action["generation"]
                        and ack["key"] == saved_action["offer"]["key"] and ack["kind"] == saved_action["offer"]["kind"],
                        "Original native receipt differs from the interrupted submission")
                log(command_log, {"status":"submit", "seq":seq, "request":ack["request"], "token":token, "rc":0,
                                  "reply":"Recovered the original native receipt after interrupted submission"})
                ambiguous.remove(token)
            if token in intents and token not in failures and ack["state"] in ("rejected", "failed"):
                log(command_log, {"status":"terminal", "seq":seq, "request":ack["request"], "token":token, "ack":ack})
                failures.add(token)
            if (token in intents and ack["state"] == "completed" and ack["reason"] == "stock_exit_arrival_observed"
                    and ack["destination"] == world["map"] and party and connections(frame, playable=True) == party):
                output_results(directory, directory / "verified")
                return
        if ambiguous:
            time.sleep(0.12)
            continue
        offer = choose(frame, party, intents)
        if offer:
            token = offer["guardianOffer"]
            request = f"{view['variant'].lower()}-{token}"
            fingerprint = signature(frame, offer, digest(adapter_path))
            if offer["kind"] not in ("advance", "close"):
                require(not any(intents[t].get("signature") == fingerprint for t in failures),
                        f"Unchanged failed {offer['kind']} {offer['key']} in {world['map']}; inspect saved receipts before resuming")
            action = {"status":"intent", "seq":seq, "request":request, "token":token, "generation":world["generation"],
                      "offer":offer, "signature":fingerprint}
            log(command_log, action)
            intents[token] = action
            code, reply, error = transport.call(["stage","env",stage_id,"guardian",request,world["generation"],token])
            log(command_log, {"status":"submit", "seq":seq, "request":request, "token":token, "rc":code, "reply":error or reply})
            print(f"{seq}: {offer['kind']} {offer['key']} {token}", flush=True)
            require(code == 0 or "offer changed" in error or "Refresh and retry" in error, error or reply)
        time.sleep(0.12)
    raise Blocked(f"No completed Guardian exit in {seconds:g}s. Frozen status and receipts are in {directory}.")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)
    run = sub.add_parser("drive", help="Use the selected running Guardian's published actions and capture original evidence")
    run.add_argument("id")
    run.add_argument("directory", type=Path)
    run.add_argument("--timeout", type=int, default=220)
    verify = sub.add_parser("replay", help="Read the original recording without contacting the game")
    verify.add_argument("directory", type=Path)
    verify.add_argument("--out", type=Path, help="Write derived logs and campaign milestone indices here")
    verify.add_argument("--check-decisions", action="store_true", help="Also compare the current selector to each original intent")
    args = parser.parse_args()
    try:
        if args.command == "drive":
            require(args.timeout > 0, "Timeout must be positive")
            drive(args.id, args.directory.resolve(), args.timeout)
        else:
            require(args.out is None or args.out.resolve() != args.directory.resolve(), "Choose a separate directory for derived results")
            if args.check_decisions:
                audit_decisions(args.directory)
            output_results(args.directory, args.out)
    except (OSError, KeyError, TypeError, ValueError, Blocked) as error:
        parser.exit(1, f"Guardian: {error}\n")


if __name__ == "__main__":
    main()
