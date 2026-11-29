"""Drive one prepared I_PostBoss01 stage or replay its four-player spear pickup."""

import argparse
from pathlib import Path

from campaign_milestone_credits import digest, drive, party, projection, read, write_index

ROOM = "I_PostBoss01"
BED = ("DreamBed01", "310036", "DreamBedPresentation")
SPEAR = ("HadesSpear01", "800279", "UseHadesSpearPresentation")
COUNTERS = ("uses", "runUses", "points", "lifetime", "runGained")


def select(offer, view, world, fact):
    if world.get("map") != ROOM or not party(view, playable=True) or fact.get("prior") != "true":
        return False
    target = SPEAR if fact.get("bedUses") == "1" else BED
    return (offer.get("kind") == "interact" and (offer.get("key"), offer.get("id"), offer.get("handler")) == target
            and all(fact.get(key) == "0" for key in COUNTERS))


def complete(view, fact):
    return (bool(party(view, playable=True)) and fact.get("useable") == "false"
            and all(fact.get(key) == "1" for key in COUNTERS)
            and any(a.get("key") == SPEAR[0] and a.get("state") == "completed"
                    and a.get("handlerObserved") == SPEAR[2] for a in view["campaign"]["acks"]))


def verify(case, out):
    path = out / "native.jsonl"
    intents = [r for r in read(out / "requests.jsonl") if r["status"] == "intent"]
    offers = {r["request"]: r["offer"] for r in intents}
    if len(offers) != len(intents):
        raise ValueError("Duplicate original request.")
    start = lit = finish = clock = roster = None
    receipts = {}
    for frame, entry in enumerate(read(path), 1):
        view = entry["view"]
        if view.get("id") != case or view.get("preset") != "HadesSpear" or not view.get("authorityStart"):
            raise ValueError("Different original stage.")
        clock = clock or view["authorityStart"]
        if view["authorityStart"] != clock:
            raise ValueError("Original authority changed.")
        campaign, world, fact = projection(view, "spear", SPEAR[0])
        if world.get("map") != ROOM or fact.get("id") != SPEAR[1]:
            continue
        present = party(view, playable=True)
        if start is None and present and fact.get("bedUses") == "0" and fact.get("useable") == "false":
            if fact.get("prior") == "true" and fact.get("later") == "false" and all(fact.get(k) == "0" for k in COUNTERS):
                start, roster = frame, present
        if not start:
            continue
        if party(view) and party(view) != roster:
            raise ValueError("Original four connections changed.")
        for ack in campaign["acks"]:
            offer = offers.get(ack.get("request"))
            if not offer or ack.get("token") != offer.get("campaignOffer") or ack.get("state") != "completed":
                continue
            for name, object_id, handler in (BED, SPEAR):
                if (ack.get("key") == offer.get("key") == name and ack.get("sourceId") == offer.get("id") == object_id
                        and ack.get("handlerObserved") == offer.get("handler") == handler
                        and ack.get("reason") == "stock_use_observed"):
                    receipts[name] = ack["request"]
        if (lit is None and BED[0] in receipts and fact.get("bedUses") == "1" and fact.get("dream") == "true"
                and fact.get("useable") == "true" and all(fact.get(k) == "0" for k in COUNTERS)):
            lit = frame
        if lit and SPEAR[0] in receipts and present == roster and complete(view, fact):
            finish = frame
    if not finish:
        raise RuntimeError(f"Original pickup incomplete: zero-state frame {start}, active spear frame {lit}, receipts {receipts}.")
    checks = [f"Frame {start}: four original connections bound in {ROOM}; prior Zagreus dialogue true, later dialogue false; five spear counts all zero.",
              f"Frame {lit}: original bed {BED[1]} via {BED[2]} ({receipts[BED[0]]}); room entered dream state and original spear became useable.",
              f"Frame {finish}: {SPEAR[2]} on original {SPEAR[1]} ({receipts[SPEAR[0]]}); profile and run use 0 to 1, points/lifetime/run gained 0 to 1, spear disabled, original four still playable."]
    write_index(out, case, digest(path), "spear_used", SPEAR[0], checks)
    print("\n".join(checks))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("id")
    parser.add_argument("output", type=Path)
    parser.add_argument("--replay", action="store_true")
    args = parser.parse_args()
    args.output.mkdir(parents=True, exist_ok=True)
    if not args.replay:
        drive(args.id, args.output, "HadesSpear", select, complete)
    verify(args.id, args.output)
