"""Drive or replay one prepared EndingCredits scene using the public stage CLI."""

import argparse
from hashlib import sha256
import json
import os
from pathlib import Path
import sys
import time

TOOLS = Path(__file__).resolve().parents[1] / "tools"
sys.path.insert(0, str(TOOLS / "campaign"))
from stage_transport import StageTransport
from runner import rows

HOUSE, CREDITS, HUB = "I_DeathAreaRestored", "EndCredits01", "Hub_Main"
FAREWELL, FINALE = "SeleneTrueEnding01", "TrueEndingFinale01"


def party(view, playable=False):
    result = []
    players = sorted(view.get("players", []), key=lambda p: p["requestedSeat"])
    if len(players) != 4:
        return None
    for seat, player in enumerate(players, 1):
        if (player.get("name") != f"Player{chr(64 + seat)}" or player.get("assigned") != str(seat)
                or player["requestedSeat"] != seat or player.get("managed") != "joined"
                or player.get("connected") != "true" or not player.get("connection")):
            return None
        if playable:
            hero = player.get("hero") or {}
            if (player.get("inputBound") != "true" or player.get("eligible") != "true"
                    or not player.get("actor") or hero.get("id") != player["actor"]
                    or hero.get("alive") != "true" or hero.get("seat") != str(seat)):
                return None
        result.append(player["connection"])
    return tuple(result) if len(set(result)) == 4 else None


def projection(view, kind="credits", key=CREDITS):
    campaign = view.get("campaign") or {}
    world = campaign.get("world") or {}
    fact = next((f for f in campaign.get("facts", []) if f.get("kind") == kind and f.get("key") == key), {})
    return campaign, world, fact


def read(path):
    if path.exists():
        with path.open(encoding="utf-8") as file:
            for line in file:
                yield json.loads(line)


def append(file, row):
    file.write(json.dumps(row, ensure_ascii=False, separators=(",", ":")) + "\n")
    file.flush()


def digest(path):
    with path.open("rb") as file:
        return sha256(file.read()).hexdigest()


def drive(case, output, preset="EndingCredits", select=None, completed=None):
    path = output / "native.jsonl"
    requests = output / "requests.jsonl"
    used = {row["request"] for row in read(requests)}
    first = next(read(path), {})
    if first and first["view"]["id"] != case:
        raise ValueError("This trace already belongs to a different stage.")
    pid_start = first.get("view", {}).get("authorityStart")
    transport = StageTransport(TOOLS, os.environ.copy())
    signature = None
    heartbeat = last_progress = start = time.monotonic()
    try:
        with path.open("a", encoding="utf-8") as trace, requests.open("a", encoding="utf-8") as commands:
            while time.monotonic() - start < 660:
                rc, raw, err = transport.call(["stage", "status", case])
                if rc:
                    raise RuntimeError(err or raw)
                view = json.loads(raw)
                if view.get("preset") != preset or view.get("id") != case:
                    raise RuntimeError(f"Expected the prepared {preset} stage.")
                if not view.get("authorityStart") or pid_start and view["authorityStart"] != pid_start:
                    raise RuntimeError("The original stage process identity is missing or changed.")
                pid_start = view["authorityStart"]
                campaign, world, fact = projection(view, "spear", "HadesSpear01") if preset == "HadesSpear" else projection(view)
                now = time.monotonic()
                offers = campaign.get("offers", [])
                acks = campaign.get("acks", [])
                stamp = (world.get("generation"), world.get("map"), world.get("phase"), world.get("line"),
                         tuple((a["request"], a["state"]) for a in acks), tuple(o["campaignOffer"] for o in offers),
                         tuple(sorted(fact.items())), party(view), party(view, playable=True), view.get("queued"))
                if signature != stamp or now - heartbeat >= 10:
                    append(trace, {"at": time.time(), "view": view})
                    heartbeat = now
                if signature != stamp:
                    signature, last_progress = stamp, now
                    print(world.get("map"), world.get("phase"), world.get("dialogue"), world.get("line"), fact, flush=True)
                if completed and completed(view, fact):
                    return
                if not completed and world.get("map") == HUB and party(view, playable=True) and fact.get("reachedEnding") == "true":
                    return
                if now - last_progress > (400 if fact.get("scrolling") == "true" else 85):
                    raise RuntimeError(f"Native progress stopped in {world.get('map')}; see {path}.")
                if not view.get("queued") and party(view) and not any(a["state"] == "accepted" for a in acks):
                    for offer in offers:
                        token = offer["campaignOffer"]
                        request = f"credits-{world['generation']}-{token}"
                        if request in used:
                            continue
                        if select is not None:
                            if not select(offer, view, world, fact):
                                continue
                        elif offer["kind"] == "dialogue":
                            if offer["key"] != FAREWELL or world.get("map") != HOUSE or not party(view, playable=True):
                                continue
                        elif offer["kind"] == "advance":
                            returned = (world.get("map") == HUB and fact.get("reachedEnding") == "true"
                                        and fact.get("timerWaitingAtScrollEnd") == "true"
                                        and int(fact.get("scrollEndedGeneration", -2)) + 1 == int(world["generation"]))
                            if (world.get("dialogue") != offer["key"] or world.get("waiter") != "NarrativeLineNextInput"
                                    or not returned and (world.get("map"), offer["key"]) not in ((HOUSE, FAREWELL), (CREDITS, FINALE))):
                                continue
                        else:
                            continue
                        args = ["stage", "env", case, "campaign", request, world["generation"], token]
                        append(commands, {"status": "intent", "request": request, "args": args, "offer": offer})
                        used.add(request)
                        rc, raw, err = transport.call(args)
                        append(commands, {"status": "reply", "request": request, "code": rc, "result": err or raw})
                        if rc and "no longer" not in (err or raw) and "changed" not in (err or raw):
                            raise RuntimeError(err or raw)
                        break
                time.sleep(0.3 if fact.get("scrolling") != "true" else 0.7)
            raise RuntimeError(f"Bounded scene ended before four-seat return. Original trace: {path}")
    finally:
        transport.close()


def verify(case, output):
    path = output / "native.jsonl"
    frames = list(read(path))
    commands = list(read(output / "requests.jsonl"))
    submitted = {r["request"]: r["offer"] for r in commands if r["status"] == "intent"}
    assert sum(r["status"] == "intent" for r in commands) == len(submitted)
    origin = start = scroll = rebound = None
    original = None
    seen, acknowledged = {}, set()
    source = None
    clock = None
    finale_recorded = run_ended = scroll_ended = False
    for seq, entry in enumerate(frames, 1):
        view = entry["view"]
        assert view["id"] == case and view["preset"] == "EndingCredits"
        if clock is None:
            clock = view["authorityStart"]
        assert clock and view["authorityStart"] == clock
        campaign, world, fact = projection(view)
        room = world.get("map")
        if (room == HOUSE and not origin and party(view, playable=True) and fact.get("currentRoom") == HOUSE
                and fact.get("reachedEnding") == "false" and fact.get("playedEnding") == "false"):
            origin = (seq, int(world["generation"]), world["night"])
            original = party(view, playable=True)
        if origin and party(view):
            assert party(view) == original, "Connection identity changed"
        for ack in campaign.get("acks", []):
            offer = submitted.get(ack.get("request"))
            if not offer or ack["state"] != "completed" or ack["token"] != offer["campaignOffer"]:
                continue
            if (ack["kind"] == "dialogue" and ack.get("handlerObserved") == "UseNPC" and ack["key"] == FAREWELL
                    and ack.get("reason") == "stock_use_observed" and ack.get("sourceId") == offer.get("id")
                    and ack.get("sourceId")):
                source = (ack["sourceId"], ack["token"])
            if (start and offer["kind"] == "advance" and offer["key"] == FINALE
                    and ack.get("reason") == "stock_dialogue_advanced"):
                acknowledged.add(ack["token"])
        loaded = any(e.get("kind") == "room" and e.get("value") == "loaded" and e.get("map") == room
                     and e.get("generation") == world.get("generation") for e in rows(view.get("snapshot", ""), "campaignEvent="))
        if (origin and source and not start and loaded and room == fact.get("currentRoom") == fact.get("value") == CREDITS
                and world.get("phase") == "credits" and int(world["generation"]) == origin[1] + 1
                and world["night"] == origin[2] and party(view) == original):
            start = (seq, int(world["generation"]))
        if start and room == CREDITS and world.get("dialogue") == FINALE and world.get("waiter") == "NarrativeLineNextInput":
            for offer in campaign["offers"]:
                if offer["kind"] == "advance" and offer["key"] == FINALE:
                    seen[offer["campaignOffer"]] = world.get("line")
        finale_recorded = finale_recorded or any(f.get("kind") == "text" and f.get("key") == FINALE
                                               and f.get("value") == "true" for f in campaign.get("facts", []))
        if (start and not scroll and room == CREDITS and fact.get("scrolling") == "true"
                and fact.get("reachedEnding") == "false" and finale_recorded):
            scroll = seq
        if scroll and (fact.get("playedEnding") == "true" or fact.get("lastRunPlayedEnding") == "true"):
            run_ended = True
        if (scroll and fact.get("scrollEndedGeneration") == str(start[1])
                and fact.get("timerWaitingAtScrollEnd") == "true"):
            scroll_ended = True
        if (scroll and loaded and room == HUB and int(world["generation"]) == start[1] + 1 and world["night"] == origin[2]
                and fact.get("reachedEnding") == "true" and fact.get("sculpture") == "true"
                and scroll_ended and run_ended and party(view, playable=True) == original):
            rebound = (seq, int(world["generation"]))
    if not start:
        raise RuntimeError("Waiting for the four-player restored House, original Selene Use and original credits map.")
    checks = [f"Frame {origin[0]} four independent connections bound in {HOUSE} with ending flag false.",
              f"Original {FAREWELL} UseNPC on {source[0]} token {source[1]}; frame {start[0]} engine and CurrentRoom both {CREDITS}, phase=credits, generation {start[1]}."]
    trace_hash = digest(path)

    write_index(output, case, trace_hash, "credits_started", CREDITS, checks)
    lines = {seen[token] for token in acknowledged & seen.keys() if seen[token] not in (None, "none")}
    if not scroll or len(lines) != 11:
        raise RuntimeError(f"Confirmed original credits map. Finale acknowledgements {len(lines)}/11.")
    checks += [f"{FINALE}: eleven distinct native dialogue offers advanced and original record set; frame {scroll} original scroll and song running."]
    write_index(output, case, trace_hash, "finale", FINALE, checks)
    if not rebound:
        raise RuntimeError("Confirmed finale and original scrolling. Waiting for native flag, sculpture and four-seat Hub return.")
    checks += [f"Original CreditsScrollEnded woke its waiting timer in generation {start[1]}.",
               f"Frame {rebound[0]} original run played the ending; ReachedTrueEnding and sculpture true in {HUB} generation {rebound[1]}; original four connections rebound and playable."]
    write_index(output, case, trace_hash, "credits_finished", "ReachedTrueEnding", checks)
    print("\n".join(checks))


def write_index(output, case, trace_hash, key, scope, lines):
    artifact = output / (key + ".log")
    artifact.write_text("\n".join([f"scene={case} native.jsonl sha256={trace_hash}", *lines,
                        f"milestoneEvidence={key} source=scene scope={scope} outcome=verified", ""]), encoding="utf-8")
    payload = {"schema": 1, "milestone": key, "source": "scene", "status": "verified",
               "evidence": {"artifact": artifact.name, "artifactSha256": digest(artifact), "checks": lines}}
    (output / (key + ".json")).write_text(json.dumps(payload, indent=2), encoding="utf-8")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("id")
    parser.add_argument("output", type=Path)
    parser.add_argument("--replay", action="store_true")
    args = parser.parse_args()
    args.output.mkdir(parents=True, exist_ok=True)
    if not args.replay:
        drive(args.id, args.output)
    verify(args.id, args.output)
