"""Verify a four-seat native cauldron transaction against its original snapshots."""

import hashlib
import json
import re


def rows(snapshot, tag):
    return [dict(re.findall(r"(\w+)=([^\s]+)", line)) for line in snapshot.splitlines()
            if line.startswith(tag + "=")]


def present(row, **fields):
    return all(row.get(key) == value for key, value in fields.items())


def party(view, playable=False):
    slots = view["players"]
    if len(slots) != 4:
        return None
    result = []
    for seat, player in enumerate(slots, 1):
        if (player.get("requestedName") != "Player" + "ABCD"[seat - 1] or player.get("connected") != "true"
                or not re.fullmatch(r"[0-9a-f]{32}", player.get("connection") or "")
                or not (player.get("actor") or "").isdigit()
                or playable and (player.get("inputBound") != "true" or player.get("eligible") != "true")):
            return None
        result.append((player["connection"], player["actor"]))
    return tuple(result) if len({slot[0] for slot in result}) == len({slot[1] for slot in result}) == 4 else None


def facts(snapshot, kind):
    return {row["key"]: row for row in rows(snapshot, "cauldronFact") if row["cauldronFact"] == kind}


def verify(trace, key, recipe, prerequisites):
    def require(value, message):
        if not value:
            raise ValueError(f"{trace}: {key}: {message}")

    costs = dict(item[9:].split("=") for item in prerequisites if item.startswith("resource:"))
    costs = {name: int(amount) for name, amount in costs.items()}
    dialogue = next(item[9:] for item in prerequisites if item.startswith("dialogue:"))
    data = trace.read_bytes()
    frames = [json.loads(line) for line in data.splitlines() if line.strip()]
    origin = None
    quote = ack = settled = reopened = final = None
    requests, quotes = {}, {}
    opened_sources = set()
    for number, frame in enumerate(frames, 1):
        require(frame["seq"] == number, "non-contiguous native trace")
        snapshot = frame["snapshot"]
        worlds = rows(snapshot, "cauldronWorld")
        if len(worlds) != 1 or not present(worlds[0], map="Hub_Main", scoped="true"):
            continue
        world = worlds[0]
        pid = frame["authority"].get("authority.pid", "")
        require(pid.isdigit() and f"pid={pid} endpoint=127.0.0.1:27780" in snapshot.splitlines(),
                "snapshot belongs to a different authority")
        flags = facts(snapshot, "upgrade")
        wallets = facts(snapshot, "resource")
        upgrade = flags.get(recipe, {})
        actors = party(frame)
        if not origin:
            if not (actors and party(frame, True) and world.get("screen") == "none"):
                continue
            require(present(world, completedRuns="1", historyCount="1"), "prior-run prerequisite differs")
            require(present(upgrade, value="false", added="false", run="false"), "upgrade was already owned")
            require("OK role=serve players=4 roster=1:PlayerA:up 2:PlayerB:up 3:PlayerC:up 4:PlayerD:up"
                    in snapshot.splitlines(), "original four-seat dedicated-server roster absent")
            if key == "surface_cured":
                require(present(facts(snapshot, "eligibility").get("OpeningGeneratedN.SurfacePenalty", {}), value="true"),
                        "stock surface penalty was not eligible before purchase")
            seeds = rows(snapshot, "stagePrerequisite")
            require(any(present(row, stagePrerequisite="dialogue", key=dialogue, seeded="true", current="true")
                        for row in seeds), "stock dialogue prerequisite absent")
            for name, cost in costs.items():
                entry = next((row for row in seeds if present(row, stagePrerequisite="resource", key=name)), {})
                require(int(entry.get("seeded", -1)) >= cost and entry.get("seeded") == entry.get("current"),
                        f"missing starting stock balance for {name}")
            origin = (actors, frame["authority"], world["generation"], world["instance"], world["night"])
        require((frame["authority"], world["generation"], world["instance"], world["night"]) == origin[1:],
                "native authority or room changed")
        if actors:
            require(actors == origin[0], "players or original actors changed")
        offers = rows(snapshot, "cauldronOffer")
        for row in rows(snapshot, "cauldronAck"):
            if present(row, state="completed", kind="interact", key="GhostAdmin", handlerObserved="UseGhostAdmin",
                       reason="stock_use_observed") and (row.get("sourceId") or "").isdigit():
                opened_sources.add(row["sourceId"])
            if present(row, state="completed", kind="recipe", key=recipe, reason="stock_component_dispatched"):
                requests[row["cauldronAck"]] = row
                if row["token"] in quotes and not ack:
                    quote, ack = quotes[row["token"]], (number, row)
        for offer in offers:
            if not present(offer, kind="recipe", key=recipe, handler="HandleGhostAdminPurchase"):
                continue
            if not (actors and present(world, screen="GhostAdmin", menuReady="true") and
                    present(upgrade, value="false", added="false", run="false")):
                continue
            signed_cost = dict(part.split("/") for part in offer["cost"].split("+"))
            require({name: int(n) for name, n in signed_cost.items()} == costs, "original button price differs")
            require(all(name in wallets for name in costs), "missing native wallet before purchase")
            quotes.setdefault(offer["cauldronOffer"], (number, world, offer, wallets))
        if ack and not settled and present(upgrade, value="true", added="true", run="true"):
            before = quote[3]
            if all(name in wallets and int(before[name]["value"]) - int(wallets[name]["value"]) == cost
                   and all(int(wallets[name][f]) - int(before[name][f]) == cost for f in ("lifetimeSpent", "runSpent"))
                   for name, cost in costs.items()):
                settled = (number, wallets)
        if settled and not reopened and world.get("menuInstance") != quote[1].get("menuInstance") and present(
                world, screen="GhostAdmin", cauldronId=quote[1]["cauldronId"], menuReady="true"):
            purchase = facts(snapshot, "purchased").get(recipe, {})
            if present(purchase, value="true", registered="false", sourceId=world["cauldronId"]):
                require(not any(present(row, kind="recipe", key=recipe) for row in offers),
                        "purchased item still has a live purchase offer")
                reopened = number
        if reopened and world["screen"] == "none" and party(frame, True) == origin[0]:
            final = number
    require(origin and quote and quote[1].get("cauldronId") in opened_sources and ack and settled and reopened and final,
            "missing four seats, cauldron Use, purchase, spend, reopened stock menu or final four")
    require(len(requests) == 1, "more than one original purchase request")
    notes = [f"native cauldron id={quote[1]['cauldronId']} button={quote[2]['id']} request={ack[1]['cauldronAck']} "
             f"offered={quote[0]} dispatched={ack[0]} settled={settled[0]}",
             "check=upgrade-record before=false owned=true lifetimeAdded=true runAdded=true"]
    for name, cost in costs.items():
        before, after = quote[3][name], settled[1][name]
        notes.append(f"native settlement resource={name} before={before['value']} cost={cost} after={after['value']} "
                     f"lifetimeSpent={after['lifetimeSpent']} runSpent={after['runSpent']}")
    if key == "surface_cured":
        require(present(facts(frames[settled[0] - 1]["snapshot"], "eligibility").get("OpeningGeneratedN.SurfacePenalty", {}),
                        value="false"), "stock surface curse still eligible after purchase")
        notes.append("check=OpeningGeneratedN.SurfacePenalty eligibleBefore=true eligibleAfter=false")
    notes.append(f"native reopened={reopened} sameSource=true purchased=true repeatRegistered=false finalFour={final}")
    return notes, hashlib.sha256(data).hexdigest()
