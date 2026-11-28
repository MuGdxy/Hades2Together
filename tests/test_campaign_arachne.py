"""Read stock Campaign report shapes through route, evidence, and journal independently."""

from pathlib import Path
import os
from tempfile import TemporaryDirectory
import unittest

from tools.campaign.route import next_action
from tools.campaign.runner import Blocked, Evidence, Journal, Snapshot


def report(*, revision="3", guest=False, down_guest=False, cocoon="live", receipt=None,
           complete=False, target="11", map_name="F_Combat20", generation="62", enemies=False, direct=False):
    disconnected_actor = "4" if down_guest else None
    down = "1" if guest else disconnected_actor
    seat = "2" if guest else "1"
    actor = str(100 + int(seat))
    state = "complete" if complete else "active"
    lines = [
        f"campaignWorld=1 map={map_name} phase=active generation={generation} night=9 instance=12",
        f"encounter=ArachneCombatF encounterState={state} arachneRevision={revision}",
        f"arachneWaiting={'false' if complete else 'true'} primarySeat=1 primaryActor=101",
        f"primaryDown={'true' if guest else 'false'} inputAllowed=true handlingDeath=false heroDead=false screen=none dream=false",
    ]
    lines = [
        " ".join(lines),
        f"stage=Campaign roomReady=true partyReady={'false' if down else 'true'} map={map_name}"
        f" mapGeneration={generation} instance=12",
    ]
    players = []
    for i in range(1, 5):
        s = str(i)
        name, body = "Player" + chr(64 + i), str(100 + i)
        alive = "false" if s == down else "true"
        lines.append(f"stageSeat={s} reserved=true connected=true actor={body} inputBound=true eligible={alive}")
        lines.append(f"hero id={body} seat={s} alive={alive} hp={'0' if s == down else '30'}/30 connected=true")
        players.append(dict(requestedSeat=s, assigned=s, requestedName=name, name=name,
                            managed="joined", connection=f"{i:032x}"))
    if not complete and cocoon == "live":
        fields = f" actorSeat={seat}" if revision != "1" else ""
        if guest:
            fields += f" survivorSeat={seat} survivorActor={actor}"
        mode = "directCocoon" if direct else "strike distance=116 lineOfSight=true"
        lines.append(f"campaignOffer={'c2' if direct else 'c1'} kind=objective key=ArachneCocoonMedium id={target}"
                     f" actorId={actor}{fields} purpose=arachneCocoon required=true mode={mode}")
    if cocoon == "live":
        lines.append(f"campaignFact=cocoon key={target} value=live name=ArachneCocoonMedium ticks=2")
    elif cocoon == "destroyed":
        lines.append(f"campaignFact=cocoon key={target} value=destroyed")
    if enemies:
        lines.append("campaignOffer=wave kind=clear key=ArachneCombatF mode=clear method=kill")
    if receipt:
        lines.append("campaignAck=r " + " ".join(f"{key}={value}" for key, value in receipt.items()))
    return Snapshot(dict(snapshot="\n".join(lines), players=players))


def intent(snapshot):
    offer = snapshot.offered["c1"]
    return dict(request="r", token="c1", generation=snapshot.world["generation"], at=1,
                **{key: offer[key] for key in ("kind", "key", "id", "actorSeat", "actorId", "survivorSeat",
                                              "survivorActor") if key in offer})


def ack(snapshot, **extra):
    offer = snapshot.offered["c1"]
    fields = dict(token="c1", generation="62", key=offer["key"], kind="objective", pressed="true",
                  state="completed", reason="stock_cocoon_broken", request="r", targetId=offer["id"],
                  actorId=offer["actorId"], targetName=offer["key"], sourceWeapon="WeaponStaffSwing",
                  attackSamples="3", ticksBefore="2", ticksAfter="0")
    fields.update({field: offer[field] for field in ("actorSeat", "survivorSeat", "survivorActor") if field in offer})
    return {**fields, **extra}


class CampaignArachneTest(unittest.TestCase):
    def test_terminal_strike_can_be_replaced_by_an_independent_direct_cocoon(self):
        proof = Evidence("fixture")
        source = report(revision="4")
        proof.last = source
        proof.begin_action(intent(source))
        failed = dict(token="c1", generation="62", kind="objective", key="ArachneCocoonMedium",
                      request="r", state="failed", reason="stock_cocoon_break_unconfirmed",
                      pressed="true", retryable="false")
        expired = report(revision="4", receipt=failed)
        proof.check_action(expired, [], {"at": 2})
        for changed in (expired, report(revision="5", direct=True, target="12", receipt=failed),
                        report(revision="5", direct=True, generation="63", receipt=failed),
                        report(revision="5", direct=True, receipt={**failed, "pressed": "false"})):
            proof.last = changed
            self.assertIsNone(proof.cocoon_timeout_retirement())
        fresh = report(revision="5", direct=True, receipt=failed)
        proof.last = fresh
        original = proof.failures[0]
        proof.retire_cocoon_timeout(proof.cocoon_timeout_retirement())
        self.assertEqual(proof.failures, [original])
        self.assertFalse(proof.history or proof.cocoon_observations)
        self.assertFalse(proof.action_source(source, source.offered["c1"]))
        self.assertEqual(next_action(proof.policy_view(fresh), "main", ())["token"], "c2")

    def test_direct_receipt_requires_neutral_worker_and_native_destruction(self):
        proof = Evidence("fixture")
        source = report(revision="5", direct=True)
        offer = source.offered["c2"]
        proof.last = source
        proof.begin_action(dict(request="r", token="c2", generation="62", kind="objective",
                                key=offer["key"], id=offer["id"], actorSeat="1", actorId="101",
                                mode="directCocoon", at=1))
        receipt = dict(token="c2", generation="62", kind="objective", key=offer["key"], state="completed",
                       reason="stock_cocoon_direct_broken", pressed="false", dispatched="true", neutralized="true",
                       sourceId=offer["id"], sourceName=offer["key"], actorSeat="1", actorId="101",
                       workerStarted="1", workerReturned="1", workerPending="0", workerInFlight="0",
                       workerSettled="true")
        proof.check_action(report(revision="5", direct=True, receipt=receipt), [], {"at": 2})
        self.assertFalse(proof.history)
        for bad in ({"workerReturned": "0"}, {"actorId": "102"}, {"neutralized": "false"}):
            with self.assertRaises(Blocked):
                proof.check_action(report(revision="5", cocoon="destroyed", receipt={**receipt, **bad}), [], {"at": 2})
        destroyed = report(revision="5", cocoon="destroyed", receipt=receipt)
        proof.check_action(destroyed, [], {"at": 3})
        self.assertEqual(len(proof.history), 1)
        proof.record_arachne(destroyed, [], {"seq": 3})
        self.assertNotIn("reward", proof.arachne_rooms[proof.stock_room_scope(destroyed.world)])

    def test_route_prefers_reachable_nearest_and_keeps_swarm_clear_separate(self):
        source = report()
        view = source.view()
        view["offers"] += [
            {**source.offered["c1"], "token": "far", "id": "12", "distance": "180"},
            {**source.offered["c1"], "token": "blocked", "id": "13", "distance": "50", "lineOfSight": "false"},
            {**source.offered["c1"], "token": "decoy", "id": "14", "key": "TrainingDummy", "distance": "5"},
        ]
        self.assertEqual(next_action(view, "main", ()), {"op": "act", "token": "c1"})
        self.assertEqual(next_action(report(enemies=True).view(), "main", ()), {"op": "act", "token": "wave"})
        view["world"]["arachneWaiting"] = "false"
        self.assertEqual(next_action(view, "main", ())["op"], "wait")

    def test_runner_confirms_only_exact_guest_body_and_native_destroyed_attribution(self):
        proof = Evidence("fixture")
        source = report(guest=True)
        proof.last = source
        self.assertTrue(proof.action_source(source, source.offered["c1"]))
        proof.begin_action(intent(source))
        for changed in (report(guest=True, target="12", cocoon="destroyed", receipt=ack(source)),
                        report(guest=True, receipt=ack(source))):
            proof.check_action(changed, [], {"at": 2})
            self.assertFalse(proof.history)
        with self.assertRaises(Blocked):
            wrong_body = report(guest=True, cocoon="destroyed", receipt=ack(source, actorId="101"))
            proof.check_action(wrong_body, [], {"at": 2})
        with self.assertRaises(Blocked):
            later_room = report(guest=True, cocoon="destroyed", generation="63", receipt=ack(source))
            proof.check_action(later_room, [], {"at": 2})
        proved = report(guest=True, cocoon="destroyed", receipt=ack(source), complete=True)
        proof.check_action(proved, [], {"at": 2})
        self.assertEqual(len(proof.history), 1)
        self.assertFalse(proof.cocoon_observations)

    def test_primary_still_acts_with_a_previously_bound_guest_down(self):
        proof = Evidence("fixture")
        full, source = report(), report(down_guest=True)
        proof.room_party = dict(scope=proof.stock_room_scope(full.world), members=full.members,
                                identity=full.identity, primary="1", actors=full.actors)
        proof.last = source
        proof.begin_action(intent(source))
        current = report(down_guest=True, cocoon="destroyed", receipt=ack(source))
        proof.check_action(current, [], {"at": 2})
        self.assertEqual(len(proof.history), 1)

    def test_observations_and_historical_confirmation_records_are_counted_separately(self):
        with TemporaryDirectory(dir=os.environ.get("AGENT_SERVER_TMP")) as directory:
            journal = Journal(Path(directory), {"runId": "fixture"})
            proof = journal.evidence
            source = report(revision="1")
            proof.last = source
            proof.begin_action(intent(source))
            rejection = dict(token="c1", generation="62", key=source.offered["c1"]["key"], kind="objective",
                             pressed="true", state="rejected", reason="stock_cocoon_target_unavailable",
                             request="r", retryable="false")
            current = report(revision="1", cocoon="destroyed", receipt=rejection)
            proof.check_action(current, [], {"at": 2})
            proof.reconcile_legacy_cocoon()
            self.assertEqual(len(proof.failures), 1)
            self.assertEqual(len(proof.cocoon_observations), 1)
            self.assertFalse(proof.history)
            self.assertIsNone(proof.pending)
            journal.apply(dict(seq=1, runId="fixture", kind="confirmation", action=proof.cocoon_observations[0]))
            self.assertEqual(journal.confirmed, 0)
            self.assertEqual(journal.recorded_cocoon_observations, 1)

            source = report()
            fresh = {**intent(source), "request": "r2"}
            proof.cancelled_tokens.clear()
            proof.last = source
            proof.begin_action(fresh)
            receipt = ack(source, request="r2", reason="stock_cocoon_break_observed")
            receipt.pop("sourceWeapon")
            current = report(cocoon="destroyed", receipt=receipt)
            current.acks["r2"] = current.acks.pop("r")
            proof.check_action(current, [], {"at": 3})
            self.assertFalse(proof.history)
            self.assertEqual(len(proof.cocoon_observations), 2)
            journal.apply(dict(seq=2, runId="fixture", kind="observed_cocoon_break", action=proof.cocoon_observations[1]))
            self.assertEqual(journal.recorded_cocoon_observations, 2)

    def test_reward_completion_and_assigned_exit_proofs_are_independent(self):
        proof = Evidence("fixture")
        current = report(cocoon="destroyed")
        scope = proof.stock_room_scope(current.world)
        proof.record_arachne(current, [], {"seq": 1})
        self.assertNotIn("reward", proof.arachne_rooms[scope])
        self.assertNotIn("completedAt", proof.arachne_rooms[scope])
        event = dict(zip(("generation", "map", "night", "instance"), scope),
                     kind="arachneReward", key="MetaCurrencyDrop", value="spawned", detail="31", dream="false")
        proof.record_arachne(current, [event], {"seq": 2})
        self.assertEqual(proof.arachne_rooms[scope]["reward"]["id"], "31")
        closed = report(complete=True, cocoon="destroyed")
        proof.record_arachne(closed, [], {"seq": 3})
        self.assertEqual(proof.arachne_rooms[scope]["completedAt"], 3)
        self.assertNotIn("assignedExit", proof.arachne_rooms[scope])
        closed.offered["door"] = dict(kind="exit", handler="AttemptUseDoor", id="41", destinationMode="assigned",
                                      destination="F_Combat21")
        arrived = report(map_name="F_Combat21", generation="63")
        proof.confirm_action(dict(kind="exit", token="door", request="r3"), closed, arrived,
                             dict(reason="stock_exit_arrival_observed", departureObserved="true",
                                  destination="F_Combat21", arrivedGeneration="63", arrivedNight="9"))
        self.assertEqual(proof.arachne_rooms[scope]["assignedExit"]["generation"], 63)
