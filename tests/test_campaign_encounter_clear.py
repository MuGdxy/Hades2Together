"""Verify Campaign encounter progress and native survivor handoffs."""

from pathlib import Path
import sys
import time
import unittest
from unittest.mock import Mock, call, patch

from tools.campaign import route, runner
from tools.campaign.route import next_action
from tools.campaign.runner import Blocked, Evidence, Journal, Snapshot


def report(*, complete=False, receipt=None, event=True, pin=False, used_pin=False, reconnect=False,
           map_name="F_Combat13", primary_down=False):
    state, wave = ("complete", 3) if complete else ("active", 2)
    scope = f"map={map_name} generation=68 night=10 instance=70"
    lines = [
        f"campaignWorld=1 {scope} phase=active inputAllowed=true screen=none dream=false "
        f"encounter=GeneratedF encounterState={state} wave={wave} primarySeat=1 primaryActor=101 "
        f"usedBlockDeath={str(used_pin).lower()} primaryDown={str(primary_down).lower()} downSeats=none "
        "hub=false heroDead=false handlingDeath=false required=0",
        f"stage=Campaign saveDisabled=true roomReady=true partyReady={str(not primary_down).lower()} "
        f"map={map_name} mapGeneration=68 instance=70",
        f"campaignEvent=288 {scope} kind=encounter key=GeneratedF value=active detail=2",
    ]
    if not complete:
        lines += [
            "campaignOffer=a-legacy kind=clear key=GeneratedF mode=clear method=kill wave=2",
            "campaignOffer=z-sustained kind=clear key=GeneratedF mode=clear method=encounter wave=2",
        ]
    elif event:
        lines.append(f"campaignEvent=289 {scope} kind=encounter key=GeneratedF value=complete detail=3")
    if pin:
        lines.append("campaignFact=trait key=BlockDeathKeepsake value=true")
    if receipt:
        lines.append("campaignAck=r " + " ".join(f"{key}={value}" for key, value in receipt.items()))
    players = []
    for i in range(1, 5):
        seat, name, actor = str(i), "Player" + chr(64 + i), 100 + i
        down = primary_down and i == 1
        active = str(not down).lower()
        lines.append(f"stageSeat={seat} reserved=true connected=true actor={actor} inputBound={active} eligible={active}")
        lines.append(f"hero id={actor} seat={seat} alive={active} hp={'0' if down else '30'}/30")
        connection = 5 if reconnect and i == 4 else i
        players.append(dict(requestedSeat=seat, requestedName=name, name=name,
                            managed="joined", assigned=seat, connection=f"{connection:032x}"))
    return Snapshot(dict(snapshot="\n".join(lines), players=players))


INTENT = dict(request="r", token="z-sustained", generation="68", kind="clear",
              key="GeneratedF", method="encounter", wave="2", at=1)
ACK = {**{key: value for key, value in INTENT.items() if key != "at"},
       "state": "completed", "reason": "stock_encounter_clear_completed",
       "lastWave": "3", "batches": "4", "encounterCompleted": "true", "workerSettled": "true",
       "workerStarted": "6", "workerReturned": "6", "workerPending": "0", "workerInFlight": "0",
       "targets": "6", "resolved": "6", "deaths": "4", "armorSteps": "2"}


def survivor_after_failure(current_wave, link, **receipt_fields):
    receipt = {**ACK, "state": "failed", "reason": "stock_clear_attacker_changed", "encounterCompleted": "false",
               **receipt_fields}
    original = report(receipt=receipt, primary_down=True)
    raw = original.raw.replace("encounterState=active wave=2", f"encounterState=active wave={current_wave}")
    raw += (f"\ncampaignOffer=fresh kind=clear key=GeneratedF mode=clear method=kill wave={current_wave} "
            f"survivorSeat=2 survivorActor=102 {link}=r")
    return Snapshot(dict(snapshot=raw, players=original.players))


class CampaignEncounterClearTest(unittest.TestCase):
    def begin(self):
        proof = Evidence("fixture")
        proof.last = report()
        proof.begin_action(INTENT)
        return proof

    def test_route_prefers_sustained_only_for_unprotected_combat(self):
        self.assertEqual(next_action(report().view(), "main", ())["token"], "z-sustained")
        for state in (report(pin=True), report(used_pin=True)):
            self.assertFalse(state.clear_offer_ready(state.offered["z-sustained"]))
            self.assertEqual(next_action(state.view(), "main", ())["token"], "a-legacy")
        boss = report(map_name="F_Boss01")
        self.assertFalse(boss.clear_offer_ready(boss.offered["z-sustained"]))

    def test_native_receipt_and_completion_confirm_one_action_with_no_boss_credit(self):
        proof = self.begin()
        temporary = report(receipt={**ACK, "state": "accepted", "workerSettled": "false"})
        proof.check_action(temporary, temporary.events, {"at": 2})
        self.assertFalse(proof.history)
        settled = report(complete=True, receipt=ACK)
        proof.check_action(settled, settled.events, {"at": 3})
        self.assertEqual(len(proof.history), 1)
        self.assertFalse(proof.clears)
        self.assertIsNone(proof.pending)

    def test_wrong_scope_missing_native_event_and_unreturned_workers_fail(self):
        for broken in (
            report(receipt=ACK),
            report(complete=True, event=False, receipt=ACK),
            report(complete=True, reconnect=True, receipt=ACK),
            report(complete=True, map_name="F_Combat14", receipt=ACK),
            report(complete=True, receipt={**ACK, "workerReturned": "5"}),
            report(complete=True, receipt={**ACK, "deaths": "0", "armorSteps": "6"}),
        ):
            with self.subTest(world=broken.world, receipt=broken.acks["r"]):
                proof = self.begin()
                with self.assertRaises(Blocked):
                    proof.check_action(broken, broken.events, {"at": 2})
                self.assertFalse(proof.history)

    def handoff(self, current):
        proof = self.begin()
        proof.check_action(current, current.events, {"at": 2})
        proof.retire_failed_clear(current, proof.failed_clear())
        self.assertFalse(proof.history)
        self.assertEqual(proof.failures[-1]["ack"], current.acks["r"])
        return proof

    def test_survivor_handoff_uses_the_terminal_wave_and_its_adjacent_successor(self):
        same = self.handoff(survivor_after_failure(3, "clearSettled"))
        self.assertIsNone(same.pending)
        self.assertEqual(same.clear_settlements[-1]["scope"][-1], "3")
        adjacent = self.handoff(survivor_after_failure(4, "clearPriorWave"))
        self.assertIsNone(adjacent.pending)
        self.assertEqual(adjacent.clear_wave_retirements[-1]["freshOffer"]["wave"], "4")

    def test_expired_protected_fallback_allows_new_live_survivor_but_keeps_healthy_link(self):
        proof = self.begin()
        failed = {**ACK, "state": "failed", "reason": "stock_encounter_clear_protected_enemy",
                  "lastWave": "2", "encounterCompleted": "false", "protectedId": "301",
                  "protectedName": "Mage_Elite", "protectedReason": "ActiveEffects.Stock"}
        source = report(receipt=failed)
        linked = {**source.offered["a-legacy"], "token": "linked", "clearFallback": "r"}
        source.offered["linked"] = linked
        source.offers.append(linked)
        proof.check_action(source, source.events, {"at": 2})
        proof.retire_failed_clear(source, proof.failed_clear())
        self.assertIsNone(proof.pending)
        self.assertEqual(proof.clear_restart["fallbackActor"], ["1", "101"])

        proof.last = source
        intent = dict(request="fallback", token="linked", generation="68", kind="clear", key="GeneratedF",
                      clearFallback="r", method="kill", wave="2", at=3)
        proof.begin_action(intent)
        fresh = survivor_after_failure(2, "clearSettled")
        fresh.world["hostiles"] = "1"
        survivor = fresh.offered["fresh"]
        survivor.pop("clearSettled")
        self.assertTrue(proof.action_source(fresh, survivor))
        self.assertFalse(proof.valid_clear_restart(fresh, survivor))

        healthy = report()
        healthy.acks["fallback"] = dict(request="fallback", token="linked", generation="68", kind="clear",
                                        key="GeneratedF", state="rejected", reason="offer_stale_or_unavailable",
                                        dispatched="false", pressed="false", workerStarted="0", workerPending="0",
                                        workerInFlight="0", quotedMethod="kill", quotedWave="2")
        proof.check_action(healthy, healthy.events, {"at": 4}, queue=8)
        self.assertIsNone(proof.pending)
        self.assertIn("fallback", proof.dispatch_expiries)
        self.assertTrue(proof.valid_clear_restart(healthy, {**linked, "token": "rotated"}))
        self.assertFalse(proof.valid_clear_restart(healthy, healthy.offered["a-legacy"]))
        self.assertTrue(proof.valid_clear_restart(fresh, survivor))
        self.assertFalse(proof.valid_clear_restart(fresh, {**survivor, "survivorActor": "103"}))
        self.assertFalse(proof.valid_clear_restart(fresh, {**survivor, "wave": "3"}))
        self.assertFalse(proof.valid_clear_restart(fresh, {**survivor, "token": "linked"}))
        self.assertEqual(next_action(proof.policy_view(fresh), "main", ())["token"], "fresh")
        self.assertEqual(proof.failures[-1]["ack"], source.acks["r"])
        self.assertFalse(proof.history)

    def test_initial_wave_wrong_link_unsettled_and_invalid_failure_refused(self):
        for current in (
            survivor_after_failure(2, "clearSettled"),
            survivor_after_failure(3, "clearPriorWave"),
            survivor_after_failure(4, "clearSettled"),
            survivor_after_failure(5, "clearPriorWave"),
            survivor_after_failure(3, "clearSettled", workerReturned="5"),
            survivor_after_failure(3, "clearSettled", wave="1"),
            survivor_after_failure(3, "clearSettled", lastWave="1"),
            survivor_after_failure(3, "clearSettled", encounterCompleted="true"),
        ):
            with self.subTest(ack=current.acks["r"], world=current.world):
                proof = self.handoff(current)
                self.assertIsNotNone(proof.pending)
                self.assertFalse(proof.clear_settlements)
                self.assertFalse(proof.clear_wave_retirements)


class CampaignSurvivorExitTest(unittest.TestCase):
    old_intent = dict(request="old-exit", token="c1806", generation="68", kind="exit", key="F_Combat13",
                      id="560576", handler="AttemptUseDoor", survivorSeat="2", survivorActor="102")
    failed = dict(state="failed", reason="downed_primary_room_unavailable", pressed="false",
                  dispatched="false", retryable="false")

    def payload(self, token, destination, door, receipt=None):
        room = report(complete=True, primary_down=True, map_name="F_Combat05")
        lines = ["pid=42 endpoint=127.0.0.1:27780", "campaignBoot=fixture intact=true", room.raw,
                 f"campaignOffer={token} kind=exit key={destination} id={door} object=ErebusExitDoor "
                 f"mode=survivorUse handler=AttemptUseDoor destinationMode=assigned destination={destination} "
                 "survivorSeat=2 survivorActor=102"]
        if receipt is not None:
            ack = {**{field: self.old_intent[field] for field in
                      ("request", "token", "generation", "kind", "key", "survivorSeat", "survivorActor")},
                   **receipt}
            lines.append("campaignAck=old-exit " + " ".join(f"{key}={value}" for key, value in ack.items()))
        return dict(snapshot="\n".join(lines), players=room.players, authorityStart="1234")

    def begin(self):
        with patch.object(Path, "exists", return_value=False):
            journal = Journal(Path("."), dict(runId="fixture", target="main", rooms=None))

        # Exercise real journal validation without a filesystem fixture.
        def add(kind, **fields):
            journal.apply(dict(seq=journal.seq + 1, at=time.time(), runId="fixture", kind=kind, **fields))

        journal.add = add
        journal.evidence.last = Snapshot(self.payload("c1806", "F_Combat13", "560576"))
        journal.evidence.generation_since = time.time()
        journal.add("intent", intent={**self.old_intent, "at": time.time()})
        journal.add("queue", request="old-exit", message="queued env campaign old-exit 68 c1806")
        return journal

    def drive_until_poll(self, journal, stage, current):
        stage.start.return_value = dict(**current, canAct=True, driverOwned=True, queued=False)

        def stage_call(*parts):
            if parts == ("status",):
                raise StopIteration
            return {"message": "queued " + " ".join(parts)}

        stage.call.side_effect = stage_call
        with (patch.dict(sys.modules, {"route": route}), patch.object(journal, "publish"),
              patch.object(runner, "read_defeat", return_value=None), patch.object(runner.time, "sleep")):
            runner.drive(stage, journal, "fixture")

    def test_undispatched_old_door_allows_one_new_request_for_the_same_survivor(self):
        journal, stage = self.begin(), Mock()
        current = self.payload("c1807", "F_Combat15", "560577", self.failed)
        with self.assertRaises(StopIteration):
            self.drive_until_poll(journal, stage, current)
        proof = journal.evidence
        fresh, _ = proof.pending
        self.assertNotEqual(fresh["request"], "old-exit")
        self.assertEqual((fresh["id"], fresh["key"], fresh["survivorSeat"], fresh["survivorActor"]),
                         ("560577", "F_Combat15", "2", "102"))
        self.assertEqual(stage.call.call_args_list,
                         [call("env", "campaign", fresh["request"], "68", "c1807"), call("status")])
        self.assertEqual(journal.failed_actions, 1)
        self.assertEqual(proof.dispatch_expiries["old-exit"]["ack"], proof.failures[0]["ack"])
        self.assertFalse(proof.history)
        stage.reset_mock()
        with self.assertRaises(StopIteration):
            self.drive_until_poll(journal, stage, current)
        stage.call.assert_called_once_with("status")
        self.assertEqual(proof.pending[0], fresh)

    def test_dispatched_or_scheduled_old_door_never_sends_the_new_offer(self):
        for field in ("dispatched", "scheduled"):
            with self.subTest(field=field):
                journal, stage = self.begin(), Mock()
                accepted = {**self.failed, "state": "accepted", field: "true"}
                journal.add("observation", payload=self.payload("c1806", "F_Combat13", "560576", accepted))
                current = self.payload("c1807", "F_Combat15", "560577", self.failed)
                with self.assertRaisesRegex(Blocked, "downed_primary_room_unavailable"):
                    self.drive_until_poll(journal, stage, current)
                stage.call.assert_not_called()
                self.assertEqual(journal.evidence.pending[0]["request"], "old-exit")
                self.assertEqual(journal.failed_actions, 1)
                self.assertFalse(journal.evidence.dispatch_expiries)
