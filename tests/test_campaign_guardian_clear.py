"""Check the Campaign runner's native guardian and child receipt boundary."""

import unittest

from tools.campaign.route import next_action
from tools.campaign.runner import Blocked, Evidence, Snapshot


CHILD = dict(kind="clear", mode="clear", key="HecateSpawns01", method="damage", wave="1",
             targetId="1000005", targetName="LightRanged", guardianParent="BossHecate01", guardianActor="510167")
BOSS = dict(kind="clear", mode="clear", key="BossHecate01", method="damage", wave="none",
            targetId="510167", targetName="Hecate")


def snapshot(offer, ack=None, *, night=5, generation=39, map_name="F_Boss01"):
    lines = [
        "pid=42 endpoint=127.0.0.1:27780",
        "campaignBoot=proof intact=true",
        f"campaignWorld=1 generation={generation} instance={generation} night={night} map={map_name} biome=F phase=active "
        "encounter=BossHecate01 wave=none encounterState=active hub=false dream=false heroDead=false "
        "handlingDeath=false inputAllowed=true screen=none hostiles=1",
        f"stage=Campaign map={map_name} mapGeneration={generation} instance={generation} roomReady=true partyReady=true",
        "campaignFact=bossPhase key=Hecate id=510167 hp=3992 stage=2 value=2 transitioning=false",
    ]
    if offer:
        lines.append("campaignOffer=c1 " + " ".join(f"{key}={value}" for key, value in offer.items()))
    if ack:
        lines.append("campaignAck=r1 " + " ".join(f"{key}={value}" for key, value in ack.items()))
    players = []
    for i in range(1, 5):
        seat, name = str(i), "Player" + chr(64 + i)
        lines.extend((f"stageSeat={seat} reserved=true connected=true actor={i} inputBound=true eligible=true",
                      f"hero id={i} seat={seat} alive=true hp=30/30"))
        players.append(dict(requestedSeat=seat, requestedName=name, name=name,
                            managed="joined", assigned=seat, connection=f"{i:032x}"))
    return Snapshot(dict(snapshot="\n".join(lines), players=players, authorityStart="1234"))


class CampaignGuardianClearTest(unittest.TestCase):
    def begin(self, offer):
        proof = Evidence("fixture")
        proof.last = snapshot(offer)
        self.assertEqual(next_action(proof.policy_view(proof.last), "main", [])["token"], "c1")
        intent = dict(request="r1", generation="39", kind="clear", key=offer["key"], token="c1", at=1)
        proof.begin_action(intent)
        return proof, intent

    def complete(self, intent, **metadata):
        return {**{key: value for key, value in intent.items() if key != "at"}, **metadata,
                "state": "completed", "reason": "stock_clear_returned", "targets": "1", "resolved": "1",
                "workerStarted": "1", "workerReturned": "1", "workerSettled": "true",
                "workerPending": "0", "workerInFlight": "0"}

    def test_main_guardian_still_accepts_its_unextended_native_receipt(self):
        proof, intent = self.begin(BOSS)
        current = snapshot(None, self.complete(intent))
        proof.check_action(current, [], {"at": 2})
        self.assertEqual(len(proof.history), 1)
        self.assertEqual(proof.clears, {(39, "BossHecate01")})
        self.assertFalse(proof.nights)

    def test_numbered_child_uses_its_own_wave_and_does_not_credit_the_boss(self):
        proof, intent = self.begin(CHILD)
        metadata = {field: CHILD[field] for field in
                    ("method", "wave", "targetId", "targetName", "guardianParent", "guardianActor")}
        current = snapshot(None, self.complete(intent, **metadata))
        proof.check_action(current, [], {"at": 2})
        self.assertEqual(len(proof.history), 1)
        self.assertEqual(proof.clears, {(39, "HecateSpawns01")})
        self.assertFalse(proof.nights)

    def test_wrong_owner_target_and_partial_worker_do_not_confirm(self):
        for field, value in (("guardianActor", "510168"), ("targetId", "1000006"),
                             ("wave", "none"), ("workerReturned", "0")):
            with self.subTest(field=field):
                proof, intent = self.begin(CHILD)
                metadata = {key: CHILD[key] for key in
                            ("method", "wave", "targetId", "targetName", "guardianParent", "guardianActor")}
                ack = self.complete(intent, **metadata)
                with self.assertRaises(Blocked):
                    proof.check_action(snapshot(None, {**ack, field: value}), [], {"at": 2})
                self.assertFalse(proof.history)
        for invalid in ({**BOSS, "targetId": "510168"}, {**CHILD, "guardianParent": "BossHecate02"},
                        {key: value for key, value in CHILD.items() if not key.startswith("guardian")}):
            view = snapshot(invalid)
            self.assertFalse(view.clear_offer_ready(view.offered["c1"]))

    def test_child_no_work_retains_exact_quote_and_has_no_effect(self):
        proof, intent = self.begin(CHILD)
        rejected = {key: value for key, value in intent.items() if key != "at"}
        rejected.update(state="rejected", reason="offer_stale_or_unavailable", dispatched="false", pressed="false",
                        workerStarted="0", workerPending="0", workerInFlight="0", quotedMethod="damage",
                        quotedWave="1", quotedId="1000005", guardianParent="BossHecate01", guardianActor="510167")
        current = snapshot(None, rejected)
        self.assertFalse(proof.dispatch_expiry_matches(current, intent, proof.last, {**rejected, "guardianActor": "510168"}, 2))
        proof.check_action(current, [], {"at": 3}, 2)
        self.assertIn("r1", proof.dispatch_expiries)
        self.assertIsNone(proof.pending)
        self.assertFalse(proof.history)

    def test_delayed_main_receipt_needs_original_presentation_and_adjacent_room(self):
        proof, intent = self.begin(BOSS)
        ack = self.complete(intent)
        arrived = snapshot(None, ack, generation=40, map_name="F_PostBoss01")
        proof.room_events[40] = dict(campaignEvent="1", key="F_PostBoss01", map="F_PostBoss01",
                                     generation="40", instance="40", night="5")
        proof.check_action(arrived, [], {"at": 2})
        self.assertFalse(proof.history)
        proof.continuation_progress["r1"] = 2
        proof.check_action(arrived, [], {"at": 3})
        self.assertEqual(len(proof.history), 1)
