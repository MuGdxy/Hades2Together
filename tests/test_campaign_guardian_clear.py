"""Check the Campaign runner's native guardian and child receipt boundary."""

import unittest

from tools.campaign.route import next_action
from tools.campaign.runner import Blocked, Evidence, Snapshot


CHILD = dict(kind="clear", mode="clear", key="HecateSpawns01", method="damage", wave="1",
             targetId="1000005", targetName="LightRanged", guardianParent="BossHecate01", guardianActor="510167")
BATCH = {key: value for key, value in {**CHILD, "method": "encounter"}.items() if key not in {"targetId", "targetName"}}
BOSS = dict(kind="clear", mode="clear", key="BossHecate01", method="damage", wave="none",
            targetId="510167", targetName="Hecate")
LETHAL = {**BOSS, "method": "guardianKill"}
LETHAL_QUOTE = {key: LETHAL[key] for key in ("method", "wave", "targetId", "targetName")}
GUARDIANS = (
    ("G", "Scylla", ("G_Boss01", "G_Boss02")),
    ("H", "InfestedCerberus", ("H_Boss01", "H_Boss02")),
    ("I", "Chronos", ("I_Boss01", "I_Boss01")),
    ("N", "Polyphemus", ("N_Boss01", "N_Boss02")),
    ("O", "Eris", ("O_Boss01", "O_Boss02")),
    ("P", "Prometheus", ("P_Boss01", "P_Boss01")),
    ("Q", "TyphonHead", ("Q_Boss01", "Q_Boss02")),
)


def snapshot(offer, ack=None, *, night=5, generation=39, map_name="F_Boss01", survivor=False,
             fast=False, guardian=LETHAL):
    lines = [
        "pid=42 endpoint=127.0.0.1:27780",
        "campaignBoot=proof intact=true",
        f"campaignWorld=1 generation={generation} instance={generation} night={night} map={map_name} "
        f"biome={map_name[0]} phase=active encounter={guardian['key']} wave=none encounterState=active "
        "hub=false dream=false heroDead=false "
        "handlingDeath=false inputAllowed=true screen=none hostiles=1",
        f"stage=Campaign map={map_name} mapGeneration={generation} instance={generation} roomReady=true partyReady=true",
        "campaignFact=bossPhase key=Hecate id=510167 hp=3992 stage=2 value=2 transitioning=false",
    ]
    if fast:
        lines[-1] = (f"campaignFact=guardianTarget key={guardian['targetName']} value=alive "
                     f"id={guardian['targetId']} hp=6050 encounter={guardian['key']} transitioning=false")
    if survivor:
        lines[2] += " primarySeat=1 primaryActor=1 primaryDown=true downSeats=2/4"
        lines[3] = lines[3].replace("partyReady=true", "partyReady=false")
        if offer:
            offer = dict(offer, survivorSeat="3", survivorActor="3")
    if offer:
        lines.append("campaignOffer=c1 " + " ".join(f"{key}={value}" for key, value in offer.items()))
    if ack:
        lines.append("campaignAck=r1 " + " ".join(f"{key}={value}" for key, value in ack.items()))
    players = []
    for i in range(1, 5):
        seat, name = str(i), "Player" + chr(64 + i)
        if survivor and i != 3:
            actor = "1" if i == 1 else "none"
            lines.append(f"stageSeat={seat} reserved=true connected=true actor={actor} inputBound=false eligible=false")
            if i == 1:
                lines.append("hero id=1 seat=1 alive=false hp=0/30")
        else:
            lines.extend((f"stageSeat={seat} reserved=true connected=true actor={i} inputBound=true eligible=true",
                          f"hero id={i} seat={seat} alive=true hp=30/30"))
        players.append(dict(requestedSeat=seat, requestedName=name, name=name,
                            managed="joined", assigned=seat, connection=f"{i:032x}"))
    return Snapshot(dict(snapshot="\n".join(lines), players=players, authorityStart="1234"))


def hecate_aftermath(offer, ack=None, *, token="c2", survivor=False, child_complete=False):
    report = snapshot(offer, ack, survivor=survivor)
    lines = [line for line in report.raw.splitlines() if not line.startswith("campaignFact=bossPhase")]
    if not survivor:
        lines[2] += " primarySeat=1 primaryActor=1 primaryDown=false downSeats=none"
    lines[2] += " usedBlockDeath=false"
    suffix = "generation=39 instance=39 night=5 map=F_Boss01 dream=false detail=1 key=HecateSpawns01"
    lines.append("campaignEvent=10 kind=guardianChild value=active " + suffix)
    if child_complete:
        lines.append("campaignEvent=11 kind=guardianChild value=complete " + suffix)
    raw = "\n".join(lines).replace("campaignOffer=c1 ", f"campaignOffer={token} ")
    if ack:
        raw = raw.replace("campaignAck=r1 ", f"campaignAck={ack['request']} ")
    return Snapshot(dict(snapshot=raw, players=report.players, authorityStart=report.identity[1]))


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

    def begin_lethal(self):
        proof = Evidence("fixture")
        proof.last = snapshot(LETHAL, survivor=True, fast=True)
        self.assertEqual(proof.last.actors, [])
        self.assertEqual(next_action(proof.policy_view(proof.last), "main", [])["token"], "c1")
        intent = dict(request="r1", generation="39", kind="clear", key=LETHAL["key"], token="c1", at=1,
                      survivorSeat="3", survivorActor="3", **LETHAL_QUOTE)
        proof.begin_action(intent)
        return proof, intent

    def test_exact_lethal_worker_is_distinct_from_stock_encounter_completion(self):
        proof, intent = self.begin_lethal()
        for field, value in (("targetDead", "false"), ("targetId", "510168"), ("method", "damage"),
                             ("workerReturned", "0"), ("survivorActor", "4")):
            with self.subTest(field=field):
                receipt = {**self.complete(intent, targetDead="true"), field: value}
                with self.assertRaises(Blocked):
                    proof.check_action(snapshot(None, receipt, survivor=True), [], {"at": 2})
        self.assertFalse(proof.history)
        self.assertFalse(proof.nights)

        settled = snapshot(None, self.complete(intent, targetDead="true"), survivor=True)
        proof.check_action(settled, [], {"at": 3})
        proof.record_boss(settled, [], {"seq": 3})
        self.assertEqual(len(proof.history), 1)
        self.assertFalse(proof.nights)

        replay = snapshot(LETHAL, survivor=True, fast=True)
        stale = {**replay.offered["c1"], "token": "c2"}
        self.assertFalse(proof.action_source(replay, stale))

        complete = Snapshot(dict(snapshot=settled.raw.replace("encounterState=active", "encounterState=complete"),
                                 authorityStart=settled.identity[1], players=settled.players))
        proof.record_boss(complete, [], {"seq": 4})
        self.assertEqual(proof.nights["underworld", 5], [
            {"map": "F_Boss01", "generation": 39, "night": 5, "record": 4},
        ])

    def test_guardian_kill_prioritizes_live_hecate_and_rejects_other_scopes(self):
        original = snapshot(LETHAL, fast=True)
        view = original.view()
        view["offers"] = [{**BOSS, "token": "a-legacy"}, {**LETHAL, "token": "z-lethal"}]
        self.assertEqual(next_action(view, "main", [])["token"], "z-lethal")
        invalid = (
            snapshot(LETHAL),
            snapshot({**LETHAL, "targetId": "510168"}, fast=True),
            snapshot({**LETHAL, "targetName": "HecateCopy"}, fast=True),
            snapshot({**LETHAL, "wave": "1"}, fast=True),
            snapshot(LETHAL, fast=True, map_name="F_Boss02"),
            snapshot(LETHAL, fast=True, map_name="F_Combat13"),
        )
        for report in invalid:
            with self.subTest(offer=report.offered["c1"], room=report.map):
                self.assertFalse(Evidence("fixture").action_source(report, report.offered["c1"]))

    def test_no_work_expiry_does_not_deduplicate_a_fresh_lethal_quote(self):
        proof, intent = self.begin_lethal()
        expired = {key: intent[key] for key in ("request", "generation", "kind", "key", "token", "survivorSeat", "survivorActor")}
        expired.update(state="rejected", reason="offer_stale_or_unavailable", dispatched="false", pressed="false",
                       workerStarted="0", workerPending="0", workerInFlight="0", quotedGeneration="39",
                       quotedMethod="guardianKill", quotedWave="none", quotedId="510167")
        proof.check_action(snapshot(None, expired, survivor=True), [], {"at": 3}, 2)
        self.assertIn("r1", proof.dispatch_expiries)
        self.assertIsNone(proof.pending)
        self.assertFalse(proof.history)
        live = snapshot(LETHAL, survivor=True, fast=True)
        fresh = Snapshot(dict(snapshot=live.raw.replace("campaignOffer=c1 ", "campaignOffer=c2 "),
                              authorityStart=live.identity[1], players=live.players))
        self.assertEqual(next_action(proof.policy_view(fresh), "main", [])["token"], "c2")

    def test_hecate_legacy_survivor_adds_need_a_settled_same_room_boss_kill(self):
        proof, intent = self.begin_lethal()
        add = {key: value for key, value in CHILD.items() if key not in {"guardianParent", "guardianActor"}}
        live = hecate_aftermath(add, survivor=True)
        offer = live.offered["c2"]
        self.assertFalse(proof.action_source(live, offer))
        proof.check_action(snapshot(None, self.complete(intent, targetDead="true"), survivor=True), [], {"at": 2})
        self.assertTrue(proof.action_source(live, offer))
        self.assertFalse(proof.action_source(snapshot(add, survivor=True, generation=40), offer))
        for invalid in ({"key": "UnrelatedAdds"}, {"wave": "2"}, {"targetName": "HecateCopy"},
                        {"survivorActor": "4"}, {"guardianParent": "BossHecate01", "guardianActor": "510168"}):
            self.assertFalse(proof.action_source(live, {**offer, **invalid}))

        proof.last = live
        child = dict(request="r2", token="c2", kind="clear", key="HecateSpawns01", generation="39",
                     survivorSeat="3", survivorActor="3", at=3)
        proof.begin_action(child)
        receipt = snapshot(None, self.complete(child), survivor=True)
        proof.check_action(Snapshot(dict(snapshot=receipt.raw.replace("campaignAck=r1 ", "campaignAck=r2 "),
                                         authorityStart=receipt.identity[1], players=receipt.players)), [], {"at": 4})
        self.assertEqual(proof.history[-1]["key"], "HecateSpawns01")
        self.assertFalse(proof.nights)

    def begin_hecate_batch(self):
        proof, death = self.begin_lethal()
        proof.check_action(snapshot(None, self.complete(death, targetDead="true"), survivor=True), [], {"at": 2})
        proof.last = hecate_aftermath(BATCH)
        offer = proof.last.offered["c2"]
        self.assertEqual(next_action(proof.policy_view(proof.last), "main", proof.history)["token"], "c2")
        for invalid in ({"key": "HecateSpawns02"}, {"guardianParent": "BossHecate02"},
                        {"guardianActor": "510168"}, {"wave": "none"}, {"targetId": "1000005"}):
            self.assertFalse(proof.action_source(proof.last, {**offer, **invalid}))
        intent = dict(request="r2", generation="39", token="c2", at=3,
                      **{field: offer[field] for field in ("kind", "key", "method", "wave", "guardianActor", "guardianParent")})
        proof.begin_action(intent)
        return proof, intent

    def test_hecate_sustained_adds_need_native_child_completion_separate_from_the_parent(self):
        proof, intent = self.begin_hecate_batch()
        ack = {key: value for key, value in intent.items() if key != "at"}
        ack.update(state="completed", reason="stock_encounter_clear_completed", encounterCompleted="true", lastWave="1",
                   workerSettled="true", workerPending="0", workerInFlight="0", workerStarted="4", workerReturned="4",
                   batches="2", targets="4", resolved="4", deaths="4", armorSteps="0")
        for fields, observed in (({}, False), ({"guardianActor": "510168"}, True), ({"workerReturned": "3"}, True)):
            with self.subTest(ack=fields, child_complete=observed):
                current = hecate_aftermath(None, {**ack, **fields}, child_complete=observed)
                with self.assertRaises(Blocked):
                    proof.check_action(current, current.events, {"at": 4})
        self.assertEqual(len(proof.history), 1)
        completed = hecate_aftermath(None, ack, child_complete=True)
        self.assertEqual(completed.world["encounterState"], "active")
        proof.check_action(completed, completed.events, {"at": 5})
        proof.record_boss(completed, completed.events, {"seq": 20})
        self.assertEqual(len(proof.history), 2)
        self.assertIsNone(proof.pending)
        self.assertEqual(proof.clears, {(39, "BossHecate01")})
        self.assertFalse(proof.nights)

    def test_hecate_sustained_adds_handoff_requires_drained_worker_and_same_child(self):
        proof, intent = self.begin_hecate_batch()
        stopped = {key: value for key, value in intent.items() if key != "at"}
        stopped.update(state="failed", reason="stock_clear_attacker_changed", encounterCompleted="false", lastWave="1",
                       workerSettled="true", workerPending="0", workerInFlight="0", workerStarted="2", workerReturned="2")
        survivor = hecate_aftermath({**BATCH, "clearSettled": "r2"}, stopped, token="c3", survivor=True)
        self.assertIsNone(proof.failed_clear_scope(proof.last, {"ack": {**stopped, "lastWave": "2"},
                                                              "offer": proof.last.offered["c2"]}))
        proof.check_action(survivor, survivor.events, {"at": 4})
        proof.retire_failed_clear(survivor, proof.failed_clear())
        self.assertEqual(proof.failures[-1]["ack"], survivor.acks["r2"])
        self.assertIsNone(proof.pending)
        offer = survivor.offered["c3"]
        self.assertTrue(proof.valid_clear_restart(survivor, offer))
        self.assertFalse(proof.valid_clear_restart(survivor, {**offer, "key": "HecateSpawns02"}))
        self.assertEqual(next_action(proof.policy_view(survivor), "main", proof.history)["token"], "c3")

    def following_hecate_child(self, *, receipt=None, offer=BATCH, events=True):
        proof, intent = self.begin_hecate_batch()
        stopped = {key: value for key, value in intent.items() if key != "at"}
        stopped.update(state="failed", reason="stock_clear_attacker_changed", encounterCompleted="false", lastWave="1",
                       workerSettled="true", workerPending="0", workerInFlight="0", workerStarted="4", workerReturned="4")
        stopped.update(receipt or {})
        report = hecate_aftermath({**offer, "key": "HecateSpawns02"} if offer else None, stopped,
                                  token="c3", survivor=True, child_complete=True)
        raw = report.raw
        if events:
            raw += ("\ncampaignEvent=12 kind=guardianChild value=active generation=39 instance=39 night=5 "
                    "map=F_Boss01 dream=false detail=1 key=HecateSpawns02")
        current = Snapshot(dict(snapshot=raw, players=report.players, authorityStart=report.identity[1]))
        proof.check_action(current, current.events, {"at": 4})
        proof.retire_failed_clear(current, proof.failed_clear())
        proof.last = current
        return proof

    def test_hecate_following_child_replaces_failed_ownership_only_when_intent_is_recorded(self):
        proof = self.following_hecate_child()
        original, _ = proof.pending
        failure = proof.failures[-1]
        expected = {"request": "r2", "completedEvent": "11", "activeEvent": "12"}
        self.assertEqual(proof.following_guardian_child(proof.last), {"token": "c3", "proof": expected})
        offer = proof.last.offered["c3"]
        intent = dict(request="r3", generation="39", at=5, **{key: value for key, value in offer.items() if key != "mode"})
        with self.assertRaises(Blocked):
            proof.begin_action({**intent, "followingGuardianChild": {**expected, "activeEvent": "13"}})
        self.assertEqual(proof.pending[0], original)
        proof.begin_action({**intent, "followingGuardianChild": expected})
        self.assertEqual(proof.pending[0]["request"], "r3")
        self.assertIn("c2", proof.cancelled_tokens)
        self.assertIsNone(proof.following_guardian_child(proof.last))
        self.assertEqual(proof.failures, [failure])
        self.assertFalse(proof.nights)
        self.assertEqual([action["key"] for action in proof.history], ["BossHecate01"])

    def test_hecate_following_child_needs_drained_original_and_unexpired_exact_survivor_offer(self):
        for args in ({"receipt": {"workerReturned": "3"}}, {"receipt": {"workerInFlight": "1"}},
                     {"offer": None}, {"events": False}, {"offer": {**BATCH, "guardianActor": "510168"}}):
            with self.subTest(readback=args):
                proof = self.following_hecate_child(**args)
                self.assertIsNone(proof.following_guardian_child(proof.last))
                self.assertEqual(proof.pending[0]["request"], "r2")

        proof = self.following_hecate_child()
        for raw in (proof.last.raw.replace("campaignEvent=12 ", "campaignEvent=13 "),
                    proof.last.raw.replace("actor=3 inputBound=true eligible=true", "actor=3 inputBound=false eligible=false"),
                    proof.last.raw.replace("encounterState=active", "encounterState=complete")):
            current = Snapshot(dict(snapshot=raw, players=proof.last.players, authorityStart=proof.last.identity[1]))
            self.assertIsNone(proof.following_guardian_child(current))

    def test_remaining_guardians_use_the_exact_retail_room_and_live_death_source(self):
        for biome, name, rooms in GUARDIANS:
            for variant, room in enumerate(rooms, 1):
                stock = {**LETHAL, "key": f"Boss{name}0{variant}", "targetName": name}
                with self.subTest(room=room, encounter=stock["key"]):
                    proof = Evidence("fixture")
                    source = snapshot(stock, map_name=room, fast=True, guardian=stock, survivor=True)
                    proof.last = source
                    offer = source.offered["c1"]
                    self.assertEqual(next_action(proof.policy_view(source), "main", [])["token"], "c1")
                    intent = dict(request="r1", generation="39", at=1,
                                  **{key: value for key, value in offer.items() if key != "mode"})
                    proof.begin_action(intent)
                    proof.check_action(snapshot(None, self.complete(intent, targetDead="true"), map_name=room,
                                                survivor=True, guardian=stock), [], {"at": 2})
                    self.assertEqual(proof.history[-1]["targetName"], name)
                    self.assertIn((39, 5, room, stock["key"]), proof.active_bosses)
                    self.assertFalse(proof.nights)
                    wrong_room = f"{biome}_Boss0{2 if room.endswith('01') else 1}"
                    crossed = snapshot(stock, map_name=wrong_room, fast=True, guardian=stock)
                    self.assertFalse(crossed.clear_offer_ready(crossed.offered["c1"]))

        # Even with a positive-looking fact, the band members, the eagle and the
        # head's damage surrogate cannot stand in for the reviewed death source.
        for room, key, decoy in (("G_Boss01", "BossScylla01", "SirenDrummer"),
                                 ("G_Boss02", "BossScylla02", "SirenKeytarist"),
                                 ("P_Boss01", "BossPrometheus01", "Eagle"),
                                 ("Q_Boss01", "BossTyphonHead01", "TyphonHeadStaggeredDummy")):
            with self.subTest(room=room, decoy=decoy):
                quote = {**LETHAL, "key": key, "targetName": decoy}
                report = snapshot(quote, map_name=room, guardian=quote, fast=True)
                self.assertFalse(report.clear_offer_ready(report.offered["c1"]))

    def test_final_guardian_lethal_worker_awaits_the_exact_native_run_clear(self):
        for room, name, variant in (("I_Boss01", "Chronos", 2), ("Q_Boss02", "TyphonHead", 2)):
            with self.subTest(room=room):
                stock = {**LETHAL, "key": f"Boss{name}0{variant}", "targetName": name}
                proof = Evidence("fixture")
                proof.last = snapshot(stock, map_name=room, guardian=stock, fast=True)
                intent = dict(request="r1", generation="39", at=1,
                              **{key: value for key, value in proof.last.offered["c1"].items() if key != "mode"})
                proof.begin_action(intent)
                accepted = {key: intent[key] for key in ("request", "generation", "kind", "key", "token")}
                native_button = dict(kind="close", key="RunClear", mode="notify", handler="CloseRunClearScreen",
                                     event="ScreenInputRunClear", id="500101", parentRequest="r1", screenInstance="7")
                screen = snapshot(native_button, {**accepted, "state": "accepted", "workerInFlight": "1"},
                                  map_name=room, guardian=stock)
                raw = screen.raw.replace("phase=active ", "phase=presentation ").replace(
                    "screen=none", "screen=RunClear screenInstance=7 waiter=ScreenInputRunClear")
                proof.last = Snapshot(dict(snapshot=raw, players=screen.players, authorityStart=screen.identity[1]))
                child = proof.last.offered["c1"]
                self.assertTrue(proof.continuation_offer(proof.last, child))
                self.assertFalse(proof.continuation_offer(proof.last, {**child, "screenInstance": "8"}))
                child_intent = dict(request="r2", generation="39", at=2,
                                    **{key: value for key, value in child.items() if key != "mode"})
                proof.begin_continuation(child_intent)

                closed = {key: value for key, value in child_intent.items() if key != "at"}
                closed.update(state="completed", reason="stock_run_clear_closed", dispatched="true", pressed="false",
                              screenClosed="true", handlerObserved="CloseRunClearScreen", observedGeneration="39",
                              observedMap=room, observedNight="5", observedInstance="39")
                closed_screen = snapshot(None, closed, map_name=room, guardian=stock)
                # The fixture's primary receipt key is r1, so publish the close under its own request.
                proof.check_continuation(Snapshot(dict(snapshot=closed_screen.raw.replace("campaignAck=r1 ", "campaignAck=r2 "),
                                                       players=closed_screen.players, authorityStart=closed_screen.identity[1])),
                                         {"at": 3})
                self.assertEqual(len(proof.continuations), 1)
                self.assertEqual(proof.pending[0], intent)
                self.assertFalse(proof.history)
                settled = snapshot(None, self.complete(intent, targetDead="true"), map_name=room, guardian=stock)
                proof.check_action(settled, [], {"at": 4})
                self.assertIsNone(proof.pending)
                self.assertEqual(len(proof.history), 1)

    def test_scylla_pearl_requires_original_pickup_and_balance_for_the_survivor(self):
        pearl = dict(kind="interact", key="MixerGBossDrop", object="MixerGBossDrop", handler="UseScyllaPearl",
                     id="2000801", mode="survivorUse", required="true", grantAmount="1",
                     resource="MixerGBoss", zeroCosts="Money/0")
        scylla = {**LETHAL, "key": "BossScylla01", "targetName": "Scylla"}

        def report(offer, receipt=None, balance=0, *, survivor=True):
            state = snapshot(offer, receipt, map_name="G_Boss01", guardian=scylla, survivor=survivor)
            raw = state.raw.replace("encounterState=active", "encounterState=complete")
            raw += f"\ncampaignFact=resource key=MixerGBoss value={balance}"
            return Snapshot(dict(snapshot=raw, players=state.players, authorityStart=state.identity[1]))

        proof = Evidence("fixture")
        proof.last = report(pearl)
        self.assertFalse(proof.last.actors)
        self.assertEqual(next_action(proof.policy_view(proof.last), "main", [])["token"], "c1")
        for bad in ({"cost": "Money/1"}, {"zeroCosts": "Money/1"}, {"grantAmount": "2"}, {"survivorActor": "4"}):
            offer = {**proof.last.offered["c1"], **bad}
            self.assertFalse(proof.action_source(proof.last, offer))
        intent = dict(request="r1", generation="39", at=1, kind="interact", key=pearl["key"], token="c1",
                      id=pearl["id"], handler=pearl["handler"], grantAmount="1", survivorSeat="3", survivorActor="3")
        proof.begin_action(intent)
        ack = {key: intent[key] for key in ("request", "generation", "kind", "key", "token", "survivorSeat", "survivorActor")}
        ack.update(state="completed", reason="stock_scylla_pearl_observed", pressed="false", dispatched="true",
                   sourceId=pearl["id"], sourceName=pearl["object"], handlerObserved=pearl["handler"], zeroCosts="Money/0",
                   itemRemoved="true", resource="MixerGBoss", resourceBefore="0", resourceAfter="1")
        for bad in ({"pressed": "true"}, {"dispatched": "false"}, {"zeroCosts": "Health/0"},
                    {"sourceId": "2000802"}, {"handlerObserved": "UseConsumableItem"},
                    {"resourceAfter": "2"}, {"itemRemoved": "false"}):
            with self.subTest(receipt=bad):
                with self.assertRaises(Blocked):
                    proof.check_action(report(None, {**ack, **bad}, 1), [], {"at": 2})
        for still_waiting in (report(pearl, ack, 1), report(None, ack, 0)):
            proof.check_action(still_waiting, [], {"at": 3})
            self.assertFalse(proof.history)
        proof.check_action(report(None, ack, 1), [], {"at": 4})
        self.assertEqual(proof.history[-1]["key"], "MixerGBossDrop")
        self.assertFalse(proof.nights)
        self.assertIsNone(proof.pending)

        primary = report({**pearl, "mode": "use"}, survivor=False)
        primary_ack = {key: value for key, value in ack.items() if key not in {"survivorSeat", "survivorActor", "dispatched"}}
        self.assertTrue(proof.check_scylla_pearl(primary, report(None, balance=1, survivor=False), primary.offered["c1"],
                                                {**primary_ack, "pressed": "true"}))
