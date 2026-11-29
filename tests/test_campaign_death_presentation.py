"""Exercise the runner's death dialogue proof without starting a Campaign stage."""

from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import Mock

from tools.campaign.runner import Blocked, Evidence, Journal, Snapshot, recover_pending, submit_intent


INTENT = dict(request="clear", token="c1", generation="24", kind="clear", key="GeneratedF",
              method="encounter", wave="1", at=1)
FAILURE = dict(request="clear", token="c1", generation="24", kind="clear", key="GeneratedF",
               method="encounter", wave="1", lastWave="2", state="failed", workerSettled="true",
               reason="stock_encounter_clear_protected_enemy", encounterCompleted="false", workerStarted="7",
               workerReturned="7", workerPending="0", workerInFlight="0", targets="7", resolved="7",
               batches="2", deaths="7", armorSteps="0")
CHILD_INTENT = dict(INTENT, request="child", token="child1", key="HecateSpawns01",
                    guardianParent="BossHecate01", guardianActor="510167")
CHILD_FAILURE = dict(FAILURE, request="child", token="child1", key="HecateSpawns01", lastWave="1",
                     guardianParent="BossHecate01", guardianActor="510167", reason="stock_clear_attacker_changed",
                     workerStarted="4", workerReturned="4", targets="4", resolved="4", batches="1", deaths="4")


def snapshot(*, dead=True, story="StockDeathStory", line=59, token="c2", ack=None, extra_offers=(),
             slots=None, world=None, moved=False):
    generation, map_name = (25, "Hub_Main") if moved else (24, "F_Combat10")
    scope = dict(generation=generation, instance=generation, map=map_name, night=4)
    values = dict(**scope, phase="retired" if moved else "presentation" if dead else "active",
                  dream="false", usedBlockDeath="false", hub="true" if moved else "false",
                  inputAllowed="false" if dead else "true",
                  heroDead=str(dead or moved).lower(), handlingDeath=str(dead and not moved).lower(),
                  encounter="none" if moved else "GeneratedF", encounterState="none" if moved else "active",
                  wave=2 if dead else 1, screen="Dialog" if dead and not moved else "none",
                  primarySeat=1, primaryActor=100 if not moved else 200)
    if dead and not moved:
        values.update(line=line, dialogue=story, waiter="NarrativeLineNextInput")
    values.update(world or {})

    def row(prefix, fields):
        return prefix + " " + " ".join(f"{key}={value}" for key, value in fields.items())

    lines = [row("campaignWorld=1", values), row("stage=Campaign", dict(
        map=values["map"], mapGeneration=generation, instance=values["instance"], roomReady="true",
        partyReady="true" if moved or not dead else "false"))]
    if moved:
        lines.append(row("campaignEvent=2", dict(**scope, kind="room", key=map_name, value="loaded")))
    elif dead:
        lines.append(row(f"campaignOffer={token}", dict(kind="advance", mode="notify", key=story,
                                                       event="NarrativeLineNextInput")))
    else:
        lines.append("campaignOffer=c1 kind=clear key=GeneratedF mode=clear method=encounter wave=1")
    if ack:
        lines.append(row(f"campaignAck={ack['request']}", ack))
    players = []
    for i in range(4):
        seat, name = str(i + 1), "Player" + chr(65 + i)
        actor = str(200 + i if moved else 100 + i)
        bound = moved or not dead
        slot = dict(connected="true", reserved="true", inputBound=str(bound).lower(), eligible=str(bound).lower(),
                    actor=actor if bound or i == 0 else "none")
        slot.update((slots or {}).get(seat, {}))
        if slot["actor"] != "none":
            alive = slot["inputBound"] == "true"
            lines.append(row(f"hero id={slot['actor']}", dict(seat=seat, alive=str(alive).lower(),
                                                            hp="30/30" if alive else "0/30")))
        elif dead:
            # Historical snapshots encode the typed down state in the slot reason.
            slot.update(reason="guest down in this room")
        lines.append(row(f"stageSeat={seat}", slot))
        players.append(dict(requestedSeat=seat, requestedName=name, name=name,
                            managed="joined", assigned=seat, connection=f"{i + 1:032x}"))
    return Snapshot(dict(snapshot="\n".join(lines + list(extra_offers)), players=players))


class CampaignPollingRefusalTest(unittest.TestCase):
    owner = {"id": "fixture", "runId": "owned"}
    refusal = dict(outcome="not-enqueued", origin="stage-env-validation", cause="stale-polling-authority",
                   id="fixture", request=INTENT["request"], generation=INTENT["generation"], token=INTENT["token"])

    @staticmethod
    def report(original, old="", new=""):
        raw = original.raw.replace("stage=Campaign ", "stage=Campaign saveDisabled=true ")
        raw = "pid=42 endpoint=127.0.0.1:27780\ncampaignBoot=owned intact=true\n" + raw.replace(old, new)
        return {"snapshot": raw, "players": original.players, "authorityStart": "1234"}

    def begin(self):
        folder = TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        journal = Journal(Path(folder.name), self.owner)
        journal.evidence.last = Snapshot(self.report(snapshot(dead=False)))
        journal.add("intent", intent=INTENT)
        return journal

    def test_typed_refusal_retires_id_but_keeps_an_unchanged_live_quote(self):
        journal = self.begin()
        stage = Mock()
        stage.call.return_value = self.refusal
        self.assertFalse(submit_intent(stage, journal, INTENT))
        stage.call.reset_mock()
        same = self.report(snapshot(dead=False))
        changed = self.report(snapshot(dead=False), "method=encounter wave=1", "method=encounter wave=2")
        for payload, idle in ((same, False), (changed, True), (same, True)):
            journal.add("observation", payload=payload, pollingQueueIdle=idle)
            if (payload, idle) != (same, True):
                recover_pending(stage, journal, {"queued": False}, journal.evidence.last, INTENT)
                self.assertEqual(journal.evidence.pending[0], INTENT)
        stage.call.assert_not_called()
        self.assertIsNone(journal.evidence.pending)
        self.assertIn(INTENT["request"], journal.expired_requests)
        self.assertFalse(journal.queued or journal.evidence.history)
        with self.assertRaisesRegex(Blocked, "Expired request id"):
            journal.add("intent", intent=INTENT)
        journal.add("intent", intent={**INTENT, "request": "new"})

    def test_adjacent_hub_needs_stock_load_and_four_rebound_actors(self):
        journal = self.begin()
        journal.add("not_enqueued", refusal=self.refusal)
        hub = snapshot(moved=True, slots={"4": {"inputBound": "false", "eligible": "false"}})
        unbound = self.report(hub, "partyReady=true", "partyReady=false")
        unbound["snapshot"] = unbound["snapshot"].replace("kind=room", "dream=false kind=room")
        journal.add("observation", payload=unbound, pollingQueueIdle=True)
        self.assertEqual(journal.evidence.pending[0], INTENT)
        hub = self.report(snapshot(moved=True), "kind=room", "dream=false kind=room")
        journal.add("observation", payload=hub, pollingQueueIdle=True)
        self.assertIsNone(journal.evidence.pending)
        expiry = journal.prequeue_expiries[-1]
        self.assertEqual(expiry["loaded"]["key"], "Hub_Main")
        self.assertFalse(journal.evidence.history or journal.evidence.clear_retirements)
        with self.assertRaisesRegex(Blocked, "unexpectedly has a native authority receipt"):
            with_ack = {**hub, "snapshot": hub["snapshot"] + "\ncampaignAck=clear state=accepted"}
            journal.add("observation", payload=with_ack)

    def test_a_different_room_instance_or_authority_cannot_release_the_intent(self):
        journal = self.begin()
        journal.add("not_enqueued", refusal=self.refusal)
        other = self.report(snapshot(dead=False, world={"instance": 26}))
        journal.add("observation", payload=other, pollingQueueIdle=True)
        self.assertEqual(journal.evidence.pending[0], INTENT)
        hub = self.report(snapshot(moved=True), "kind=room", "dream=false kind=room")
        with self.assertRaisesRegex(Blocked, "Authority process or stock world changed"):
            journal.add("observation", payload={**hub, "authorityStart": "5678"}, pollingQueueIdle=True)
        self.assertFalse(journal.expired_requests)

    def test_ambiguous_error_and_conflicting_receipts_cannot_prove_no_write(self):
        for changes in ({"id": "other"}, {"generation": "25"}, {"origin": "unknown"}, {"token": "other"}):
            with self.subTest(changes=changes):
                journal = self.begin()
                with self.assertRaises(Blocked):
                    journal.add("not_enqueued", refusal={**self.refusal, **changes})
        journal = self.begin()
        journal.add("result", status="failed", message="The selected package has no fresh polling-authority receipt.")
        self.assertIsNone(journal.prequeue_rejection)
        stage = Mock()
        recover_pending(stage, journal, {"queued": False}, journal.evidence.last, INTENT)
        stage.call.assert_not_called()
        self.assertEqual(journal.evidence.pending[0], INTENT)
        self.assertFalse(journal.expired_requests)
        journal.add("queue", request=INTENT["request"], message="queued env campaign clear 24 c1")
        with self.assertRaisesRegex(Blocked, "existing queue"):
            journal.add("not_enqueued", refusal=self.refusal)
        journal = self.begin()
        journal.add("not_enqueued", refusal=self.refusal)
        ack = self.report(snapshot(dead=False, ack={**FAILURE, "state": "accepted"}))
        with self.assertRaisesRegex(Blocked, "conflicts with an authority receipt"):
            journal.add("observation", payload=ack, pollingQueueIdle=True)

    def test_interrupted_driver_requeues_only_the_unresolved_id_without_a_submission_result(self):
        for queued in (False, True):
            with self.subTest(queued=queued):
                journal = self.begin()
                args = ("env", "campaign", INTENT["request"], INTENT["generation"], INTENT["token"])
                receipt = "queued " + " ".join(args)
                if queued:
                    journal.add("queue", request=INTENT["request"], message=receipt)
                journal.add("driver")
                stage = Mock()
                stage.call.return_value = {"message": receipt}
                current = journal.evidence.last
                recover_pending(stage, journal, {"queued": False}, current, INTENT)
                if queued:
                    stage.call.assert_not_called()
                else:
                    stage.call.assert_called_once_with(*args)
                recover_pending(stage, journal, {"queued": False}, current, INTENT)
                self.assertEqual(stage.call.call_count, int(not queued))
                self.assertEqual(journal.evidence.pending[0], INTENT)
                self.assertFalse(journal.evidence.history or journal.expired_requests)


class CampaignRequiredDialogueTest(unittest.TestCase):
    text = "ChronosFirstMeeting"
    npc = "NPC_Chronos_01"
    offer = (f"kind=dialogue key={text} object={npc} npc={npc} "
             "mode=use id=561902 required=true handler=UseNPC")
    intent = dict(kind="dialogue", key=text, request="old", token="old-offer", generation="24", at=1,
                  handler="UseNPC", id="561902")
    failure = dict(request="old", token="old-offer", generation="24", kind="dialogue", key=text,
                   state="failed", reason="stock_target_unreachable", pressed="false", retryable="false")

    def report(self, *offers, ack=None, **world):
        scope = dict(map="F_PostBoss01", encounter="Story_Chronos_01", encounterState="complete",
                     hostiles="0", required="1", wave="none", primaryDown="false")
        return snapshot(dead=False, world={**scope, **world}, extra_offers=offers, ack=ack)

    def begin(self, **receipt):
        proof = Evidence("fixture")
        proof.last = self.report("campaignOffer=old-offer " + self.offer)
        proof.begin_action(self.intent)
        current = self.report(ack={**self.failure, **receipt})
        proof.check_action(current, current.events, {"at": 2}, queue=1)
        return proof

    def unstarted_fact(self):
        return (f"campaignFact=requiredDialogueRetry key=old value=stock_unstarted id=561902 sourceName={self.npc} "
                f"handler=UseNPC dialogue={self.text} required=true useable=true "
                "generation=24 instance=24 map=F_PostBoss01 night=4")

    def test_recovery_requires_the_queued_unpressed_attempt_and_exact_unstarted_npc(self):
        proof = self.begin()
        recovery = proof.failed_required_dialogue(1)
        self.assertIsNotNone(recovery)
        self.assertIsNone(proof.failed_required_dialogue(None))
        for receipt in ({"pressed": "true"}, {"dispatched": "true"}, {"handlerObserved": "UseNPC"},
                        {"scheduled": "true"}):
            self.assertIsNone(self.begin(**receipt).failed_required_dialogue(1))
        linked = "campaignOffer=new " + self.offer + " requiredUseRetryFor=old npcNavigationRevision=1"
        fact = self.unstarted_fact()
        self.assertEqual(proof.required_use_token(self.report(linked, fact), recovery), "new")
        for altered in (self.report(linked), self.report(linked + " cost=Money/1", fact),
                        self.report(linked.replace("561902", "561903"), fact),
                        self.report(linked, fact.replace("night=4", "night=5")),
                        self.report(linked, fact, f"campaignFact=text key={self.text} value=true")):
            self.assertIsNone(proof.required_use_token(altered, recovery))

    def test_direct_use_needs_both_failed_approaches_and_confirms_without_a_press(self):
        proof = self.begin()
        root = proof.failed_required_dialogue(1)
        proof.required_use_recoveries.append(root)
        proof.required_use_ready = root
        proof.pending = proof.blocked_action = None
        offset = f"campaignOffer=offset {self.offer} npcNavigationRevision=1 requiredUseRetryFor=old"
        proof.last = self.report(offset, self.unstarted_fact(), ack=self.failure)
        offset_intent = {**self.intent, "request": "walk", "token": "offset", "requiredUseRetryFor": "old"}
        proof.begin_action(offset_intent)
        failure = dict(self.failure, request="walk", token="offset", navigation="stock_npc_offset_walk",
                       requiredUseRetryFor="old", dispatched="false", neutralized="true")
        terminal = self.report(ack=failure)
        proof.check_action(terminal, terminal.events, {"at": 2}, queue=2)
        recovery = proof.failed_required_dialogue(2)
        self.assertEqual(recovery["requiredUseRoot"], root["request"])
        self.assertIsNone(proof.failed_required_dialogue(None))

        def row(values):
            return " ".join(f"{key}={value}" for key, value in values.items())

        approach = dict(requiredUseRoot="old", npcNavigation="stock_use", stockRange="300",
                        directRange="390", distance="376")
        fact = self.unstarted_fact().replace("key=old ", "key=walk ") + " " + row(approach)
        quote = f"campaignOffer=direct {self.offer} npcNavigationRevision=1 requiredUseRetryFor=walk "
        original_ack = "campaignAck=old " + row(self.failure)
        ready = self.report(quote + row(approach), fact, original_ack, ack=failure)
        self.assertEqual(proof.required_use_token(ready, recovery), "direct")
        for invalid in (
            self.report(quote + row(approach), fact, ack=failure),
            self.report(quote + row(approach), fact, original_ack, ack={**failure, "neutralized": "false"}),
            self.report(quote + row({**approach, "requiredUseRoot": "other"}), fact, original_ack, ack=failure),
            self.report(quote + row({**approach, "distance": "391"}),
                        fact.replace("distance=376", "distance=391"), original_ack, ack=failure),
        ):
            self.assertIsNone(proof.required_use_token(invalid, recovery))

        proof.required_use_recoveries.append(recovery)
        proof.required_use_ready = recovery
        proof.pending = proof.blocked_action = None
        proof.last = ready
        intent = {**self.intent, "request": "final", "token": "direct", "requiredUseRetryFor": "walk",
                  "requiredUseRoot": "old", "npcNavigation": "stock_use"}
        proof.begin_action(intent)
        receipt = dict({key: intent[key] for key in ("request", "token", "generation", "kind", "key")},
                       **approach, state="completed", reason="stock_npc_dialogue_observed", pressed="false",
                       dispatched="true", requiredUseRetryFor="walk", sourceId="561902", sourceName=self.npc,
                       handlerObserved="UseNPC", screen="Dialog", waiter="NarrativeLineNextInput", dialogue=self.text)
        line = dict(phase="presentation", screen="Dialog", waiter=receipt["waiter"], dialogue=self.text,
                    dialogueSourceId="561902", dialogueSourceName=self.npc, line="47")
        for invalid in ({"pressed": "true"}, {"dispatched": "false"}, {"requiredUseRoot": "other"}):
            current = self.report(ack={**receipt, **invalid}, **line)
            with self.assertRaisesRegex(Blocked, "native NPC callback"):
                proof.check_action(current, current.events, {"at": 3})
        current = self.report(ack=receipt)
        proof.check_action(current, current.events, {"at": 4})
        self.assertFalse(proof.history)
        current = self.report(ack=receipt, **line)
        proof.check_action(current, current.events, {"at": 5})
        self.assertEqual(proof.history[-1]["ack"]["pressed"], "false")
        self.assertEqual([action["request"] for action in proof.failures], ["old", "walk"])

    def test_first_direct_use_approaches_from_far_with_no_historical_requests(self):
        proof = Evidence("fixture")
        quote = (f"campaignOffer=approach {self.offer} npcNavigationRevision=1 npcNavigation=stock_use "
                 "stockRange=300 directRange=390 distance=1028")
        proof.last = self.report(quote)
        intent = {**self.intent, "request": "fresh", "token": "approach", "npcNavigation": "stock_use"}
        proof.begin_action(intent)
        receipt = {key: intent[key] for key in ("request", "token", "generation", "kind", "key", "npcNavigation")}
        for distance in ("1028", "590", "376"):
            reading = self.report(ack={**receipt, "state": "accepted", "distance": distance})
            proof.check_action(reading, reading.events, {"at": 2}, queue=1)
            self.assertFalse(proof.history or proof.failures or proof.pending_use_observed)
            self.assertEqual(proof.pending[0], intent)
        callback = dict(receipt, state="completed", reason="stock_npc_dialogue_observed", pressed="false",
                        dispatched="true", sourceId="561902", sourceName=self.npc, handlerObserved="UseNPC",
                        screen="Dialog", dialogue=self.text, waiter="NarrativeLineNextInput",
                        stockRange="300", directRange="390", distance="376")
        reading = dict(phase="presentation", screen="Dialog", dialogue=self.text, line="47",
                       dialogueSourceId="561902", dialogueSourceName=self.npc, waiter=callback["waiter"])
        far = self.report(ack={**callback, "distance": "391"}, **reading)
        with self.assertRaisesRegex(Blocked, "native NPC callback"):
            proof.check_action(far, far.events, {"at": 3}, queue=1)
        unlinked = self.report(ack=callback, **reading)
        proof.check_action(unlinked, unlinked.events, {"at": 4}, queue=1)
        self.assertIsNone(proof.pending)
        self.assertEqual(proof.history[-1]["ack"], unlinked.acks["fresh"])
        self.assertFalse(proof.required_use_recoveries)

    def test_modern_chronos_offset_failure_reoffers_without_a_legacy_root(self):
        text = "ChronosMeeting02"
        offer = self.offer.replace(self.text, text)
        proof = Evidence("fixture")
        proof.last = self.report(f"campaignOffer=old-offer {offer} npcNavigationRevision=1")
        proof.begin_action({**self.intent, "key": text})
        failure = dict(self.failure, key=text, navigation="stock_npc_offset_walk", neutralized="true", dispatched="false")
        stopped = self.report(ack=failure)
        proof.check_action(stopped, stopped.events, {"at": 2}, queue=1)
        recovery = proof.failed_required_dialogue(1)
        self.assertEqual(recovery["npcRecovery"], "offset_unpressed")
        self.assertNotIn("requiredUseRoot", recovery)

        approach = "npcNavigation=stock_use npcRecovery=offset_unpressed distance=1031 directRange=390 stockRange=300"
        fact = self.unstarted_fact().replace(self.text, text) + " " + approach
        quote = f"campaignOffer=retry {offer} npcNavigationRevision=1 requiredUseRetryFor=old {approach}"
        ready = self.report(quote, fact, ack=failure)
        self.assertEqual(proof.required_use_token(ready, recovery), "retry")
        for invalid in (self.report(quote, fact), self.report(quote, fact, ack={**failure, "neutralized": "false"}),
                        self.report(quote.replace(text, self.text), fact, ack=failure),
                        self.report(quote + " requiredUseRoot=invented", fact, ack=failure),
                        self.report(quote, fact, f"campaignFact=text key={text} value=true", ack=failure)):
            self.assertIsNone(proof.required_use_token(invalid, recovery))

        proof.required_use_ready = recovery
        proof.pending = proof.blocked_action = None
        proof.last = ready
        intent = {**self.intent, "key": text, "request": "native-use", "token": "retry", "requiredUseRetryFor": "old",
                  "npcNavigation": "stock_use", "npcRecovery": "offset_unpressed"}
        proof.begin_action(intent)
        accepted = dict(intent, state="accepted", pressed="false", dispatched="false",
                        distance="1031", directRange="390", stockRange="300")
        walking = self.report(ack=accepted)
        proof.check_action(walking, walking.events, {"at": 3})
        far = self.report(ack={**accepted, "dispatched": "true"})
        with self.assertRaisesRegex(Blocked, "original in-range stock Use"):
            proof.check_action(far, far.events, {"at": 4})
        receipt = dict(accepted, state="completed", pressed="false", dispatched="true", distance="376",
                       reason="stock_npc_dialogue_observed", handlerObserved="UseNPC", sourceId="561902",
                       sourceName=self.npc, dialogue=text, screen="Dialog", waiter="NarrativeLineNextInput")
        not_opened = self.report(ack=receipt)
        proof.check_action(not_opened, not_opened.events, {"at": 5})
        self.assertEqual(proof.pending[0], intent)
        opened = self.report(ack=receipt, phase="presentation", screen="Dialog", dialogue=text,
                             dialogueSourceId="561902", dialogueSourceName=self.npc, line="91", waiter=receipt["waiter"])
        proof.check_action(opened, opened.events, {"at": 6})
        self.assertIsNone(proof.pending)
        self.assertEqual(proof.history[-1]["key"], text)

    def test_both_opening_signatures_require_the_exact_native_callback_and_live_waiter(self):
        callback = dict(reason="stock_npc_dialogue_observed", pressed="true", dispatched="true",
                        sourceId="561902", sourceName=self.npc, handlerObserved="UseNPC",
                        screen="Dialog", dialogue=self.text, waiter="NarrativeLineNextInput")
        line = dict(phase="presentation", screen="Dialog", dialogue=self.text, waiter=callback["waiter"],
                    dialogueSourceId="561902", dialogueSourceName=self.npc)
        reading = self.report(**line, line="47")
        for replace_old in (False, True):
            with self.subTest(replace_old=replace_old):
                echo = {"requiredUseRetryFor": "old"} if replace_old else {}
                retry = " requiredUseRetryFor=old" if replace_old else ""
                intent = {**self.intent, "request": "new-command", "token": "new", **echo}
                quote = f"campaignOffer=new {self.offer} npcNavigationRevision=1{retry}"
                if replace_old:
                    proof = self.begin()
                    proof.required_use_ready = proof.failed_required_dialogue(1)
                    proof.pending = proof.blocked_action = None
                    proof.last = self.report(quote, self.unstarted_fact())
                else:
                    proof = Evidence("fixture")
                    proof.last = self.report(quote)
                proof.begin_action(intent)
                completed = {**{field: intent[field] for field in ("request", "token", "generation", "kind", "key")},
                             **callback, **echo, "state": "completed"}
                no_screen = self.report(ack=completed)
                proof.check_action(no_screen, no_screen.events, {"at": 2})
                self.assertFalse(proof.history)
                for broken in ({**completed, "sourceId": "561903"},
                               {**completed, "requiredUseRetryFor": "wrong"}, {**completed, "dispatched": "false"}):
                    broken_screen = self.report(ack=broken, **line, line="47")
                    with self.assertRaisesRegex(Blocked, "native NPC callback"):
                        proof.check_action(broken_screen, broken_screen.events, {"at": 3})
                wrong = self.report(ack=completed, **{**line, "dialogueSourceId": "561903"}, line="47")
                proof.check_action(wrong, wrong.events, {"at": 4})
                self.assertFalse(proof.history)
                good = self.report(ack=completed, **line, line="47")
                proof.check_action(good, good.events, {"at": 5})
                self.assertEqual(proof.history[-1]["ack"].get("requiredUseRetryFor"), echo.get("requiredUseRetryFor"))

        proof = Evidence("fixture")
        advance = dict(key=self.text, kind="advance", mode="notify", event=callback["waiter"])
        receipt = {"reason": "stock_dialogue_advanced"}
        self.assertFalse(proof.check_required_dialogue_line(reading, reading, advance, receipt, callback))
        self.assertTrue(proof.check_required_dialogue_line(reading, self.report(**line, line="48"), advance, receipt, callback))
        self.assertFalse(proof.check_required_dialogue_line(reading, self.report(required="0"), advance, receipt, callback))
        closed = self.report(f"campaignFact=text key={self.text} value=true", required="0")
        self.assertTrue(proof.check_required_dialogue_line(reading, closed, advance, receipt, callback))

    def test_chronos_reveal_hit_requires_armed_original_npc_and_independent_exit(self):
        reveal, followup = "ChronosReveal01", "ChronosRevealFollowUp"
        title = f"campaignFact=text key={reveal} value=true"
        source = ("id=561902 sourceId=561902 sourceName=NPC_Chronos_01 handler=DoChronosOnHitConversation "
                  "actorSeat=1 actorId=100 weapon=WeaponStaffSwing")
        scope = "generation=24 instance=24 night=4 map=F_PostBoss01"
        fact = f"campaignFact=chronosRevealFollowUp key={followup} {source} {scope}"
        ready = fact + " value=ready reveal=ChronosReveal01 required=true armed=true textEligible=true"
        quote = (f"campaignOffer=hit kind=objective key={followup} purpose=chronosRevealFollowUp "
                 f"mode=chronosHit required=true {source}")
        proof = Evidence("fixture")
        before = self.report(title, ready, quote)
        self.assertFalse(proof.chronos_followup_source(before, before.offered["hit"]))
        opening = dict(reason="stock_npc_dialogue_observed", sourceId="561902", sourceName=self.npc)
        proof.history.extend([
            dict(request="old-open", kind="dialogue", key=reveal, before=before.world, after=before.world, ack=opening),
            dict(request="old-line", kind="advance", key=reveal, before=before.world, after=before.world, ack={}),
        ])
        self.assertTrue(proof.chronos_followup_source(before, before.offered["hit"]))
        for change in ("armed=false", "weapon=WeaponAxe", "actorId=101"):
            key = change.split("=")[0]
            altered = " ".join(field if not field.startswith(f"{key}=") else change for field in ready.split())
            wrong = self.report(title, altered, quote)
            self.assertFalse(proof.chronos_followup_source(wrong, wrong.offered["hit"]))
        proof.last = before
        intent = dict(kind="objective", key=followup, request="rhit", token="hit", generation="24", at=3,
                      id="561902", handler="DoChronosOnHitConversation", actorSeat="1", actorId="100", weapon="WeaponStaffSwing")
        proof.begin_action(intent)
        ack = {**{key: intent[key] for key in ("kind", "key", "request", "token", "generation", "actorSeat", "actorId", "weapon")},
               "state": "completed", "reason": "stock_chronos_follow_up_observed", "purpose": "chronosRevealFollowUp",
               "attacked": "true", "pressed": "true", "attackSamples": "1",
               "hitObserved": "true", "sourceWeapon": "WeaponStaffSwing", "sourceId": "561902", "sourceName": self.npc,
               "handlerObserved": "DoChronosOnHitConversation", "dialogue": followup, "screen": "Dialog",
               "waiter": "NarrativeLineNextInput"}
        not_open = self.report(title, ack=ack)
        proof.check_action(not_open, not_open.events, {"at": 4})
        self.assertIsNotNone(proof.pending)
        screen = dict(phase="presentation", screen="Dialog", dialogue=followup, waiter="NarrativeLineNextInput",
                      line="48", dialogueSourceId="561902", dialogueSourceName=self.npc)
        wrong_hit = self.report(title, ack={**ack, "sourceWeapon": "OtherWeapon"}, **screen)
        with self.assertRaisesRegex(Blocked, "original native weapon"):
            proof.check_action(wrong_hit, wrong_hit.events, {"at": 5})
        linked = dict(ack, sourceWeapon="WeaponStaffSwing2", sourceWeaponBase="WeaponStaffSwing", linkedWeapon="true")
        opened = self.report(title, ack=linked, **screen)
        proof.check_action(opened, opened.events, {"at": 6})
        self.assertIsNone(proof.pending)
        self.assertEqual(proof.required_dialogue_opening(opened)["request"], "rhit")
        text = f"campaignFact=text key={followup} value=true"
        door = ("campaignOffer=door kind=exit key=G_Intro id=5 object=OceanusExitDoor handler=AttemptUseDoor "
                "destination=G_Intro destinationMode=assigned mode=use")
        exited = fact + " value=exited exitObserved=true requiredCleared=true exitHandler=ChronosExit request=rhit"
        closed = self.report(title, text, door, required="0")
        proof.history.append(dict(kind="advance", key=followup, before=opened.world, after=closed.world, ack={}))
        self.assertFalse(proof.action_source(closed, closed.offered["door"]))
        lingering = self.report(title, text, door, exited)
        self.assertFalse(proof.action_source(lingering, lingering.offered["door"]))
        clear = self.report(title, text, door, exited, required="0")
        self.assertTrue(proof.action_source(clear, clear.offered["door"]))

        recovery = Evidence("fixture")
        recovery.history.extend(proof.history[:2])
        recovery.last = before
        recovery.begin_action(intent)
        approach = {key: ack[key] for key in ("kind", "key", "request", "token", "generation", "purpose",
                                             "actorSeat", "actorId", "weapon", "sourceId", "sourceName")}
        approach.update(state="accepted", attacked="false", hitObserved="false", attackSamples="0")
        walking = self.report(title, ready, ack=approach)
        recovery.check_action(walking, walking.events, {"at": 4})
        refused = dict(approach, state="failed", reason="stock_chronos_hit_unconfirmed",
                       pressed="false", retryable="false", distance="369")
        terminal = self.report(title, ready, ack=refused)
        recovery.check_action(terminal, terminal.events, {"at": 5})
        self.assertIsNone(recovery.unstruck_chronos_followup(None))
        original = recovery.unstruck_chronos_followup(1)
        self.assertIsNotNone(original)
        linked = " chronosHitRetryFor=rhit chronosHitNavigation=stock_primary attackRange=400 stockWeaponRange=430"
        offered = self.report(title, ready + linked, quote.replace("campaignOffer=hit", "campaignOffer=fresh")
                              + linked + " distance=369", ack=refused)
        self.assertEqual(recovery.chronos_hit_reoffer(offered, original), "fresh")
        self.assertNotIn("fresh", [row["token"] for row in recovery.policy_view(offered)["offers"]])
        recovery.pending_use_observed = True
        self.assertIsNone(recovery.unstruck_chronos_followup(1))

    def test_chronos_dialogue_only_selects_one_live_line_without_hit_credit(self):
        followup = "ChronosRevealFollowUp"
        world = dict(phase="presentation", screen="Dialog", inputAllowed="false", dialogue=followup,
                     dialogueSourceId="561902", dialogueSourceName=self.npc, waiter="NarrativeLineNextInput", line="508")
        raw_fact = (f"campaignFact=chronosRevealFollowUp key={followup} value=dialogue dialogue={followup} "
                    f"openingMode=dialogue_only sourceId=561902 id=561902 sourceName={self.npc} "
                    "handler=DoChronosOnHitConversation request=second chronosHitRetryFor=first "
                    "weapon=WeaponStaffSwing actorSeat=1 actorId=100 attacked=true attackSamples=2 hitObserved=false "
                    "screen=Dialog waiter=NarrativeLineNextInput line=508 generation=24 instance=24 night=4 map=F_PostBoss01")
        quote = f"campaignOffer=line kind=advance key={followup} mode=notify event=NarrativeLineNextInput"
        frame = self.report(raw_fact, quote, **world)
        proof = Evidence("fixture")
        native = frame.stock_fact("chronosRevealFollowUp", followup)
        proof.chronos_dialogues.append(dict(request="second", key=followup, id="561902", before=frame.world,
                                           dialogueProof=native))
        self.assertTrue(proof.action_source(frame, frame.offered["line"]))
        wrong = self.report(raw_fact.replace("line=508", "line=509"), quote, **world)
        self.assertFalse(proof.action_source(wrong, wrong.offered["line"]))
        stray = self.report(raw_fact, quote.replace(f"key={followup}", "key=DifferentDialogue"), **world)
        self.assertFalse(proof.action_source(stray, stray.offered["line"]))
        self.assertFalse(proof.history)
        proof.history.append(dict(kind="advance", key=followup, before=frame.world, after=frame.world, ack={}))
        self.assertFalse(proof.action_source(frame, frame.offered["line"]))


class CampaignTradeDeclineTest(unittest.TestCase):
    offer = dict(kind="close", key="TradeScreen", handler="TradeScreenDecline", mode="notify",
                 event="ScreenInputTradeScreen", source="NPC_Nemesis_01", sourceId="200",
                 id="301", menuInstance="219", traitName="PoseidonWeaponBoon", traitCount="1")
    intent = dict(request="decline", token="stock-close", generation="24", at=1,
                  kind="close", key="TradeScreen", id="301", handler="TradeScreenDecline")
    ack = dict(request="decline", token="stock-close", generation="24", state="completed",
               kind="close", key="TradeScreen", reason="stock_trade_declined", screen="TradeScreen",
               menuInstance="219", waiter="ScreenInputTradeScreen", sourceName="NPC_Nemesis_01",
               sourceId="200", handlerObserved="TradeScreenDecline", buttonId="301", traitName="PoseidonWeaponBoon",
               traitCountBefore="1", traitCountAfter="1", handlerReturned="true", screenClosed="true",
               traitRetained="true", tradeAccepted="false", dispatched="true", pressed="false")

    @staticmethod
    def quote(token, offer):
        return " ".join([f"campaignOffer={token}", *(f"{field}={value}" for field, value in offer.items())])

    def frame(self, *offers, ack=None, closed=False, **observed):
        world = (dict(phase="active", screen="none") if closed else
                 dict(phase="presentation", screen="TradeScreen", menuReady="true", menuInstance="219",
                      tradeSourceId="200", tradeSourceName="NPC_Nemesis_01", tradeDeclineId="301",
                      tradeTrait="PoseidonWeaponBoon", tradeWaiter="ScreenInputTradeScreen"))
        world.update(encounterState="complete", required="1", **observed)
        return snapshot(dead=False, world=world, extra_offers=offers, ack=ack)

    def test_only_the_unique_native_decline_offer_can_be_selected(self):
        proof = Evidence("fixture")
        accept = self.quote("danger", {**self.offer, "handler": "TradeScreenAccept", "id": "302"})
        good = self.quote("stock-close", self.offer)
        original = self.frame(good, accept)
        self.assertEqual([row["token"] for row in proof.policy_view(original)["offers"]], ["stock-close"])
        for wrong in ({"menuInstance": "218"}, {"source": "NPC_Artemis_Field_01"},
                      {"event": "ScreenInputDialog"}, {"traitCount": "0"}):
            self.assertFalse(proof.policy_view(self.frame(self.quote("wrong", {**self.offer, **wrong})))["offers"])
        self.assertFalse(proof.policy_view(self.frame(good, self.quote("another", self.offer)))["offers"])
        self.assertFalse(proof.policy_view(self.frame(good, tradeDeclineId="302"))["offers"])

    def test_typed_receipt_needs_the_independently_closed_menu_and_same_boon_count(self):
        proof = Evidence("fixture")
        proof.last = self.frame(self.quote("stock-close", self.offer))
        proof.begin_action(self.intent)
        current = self.frame(ack=self.ack)
        proof.check_action(current, current.events, {"at": 2})
        self.assertEqual(proof.pending[0], self.intent)
        self.assertFalse(proof.history)
        stale = self.frame(ack=self.ack, closed=True, tradeDeclineId="301")
        proof.check_action(stale, stale.events, {"at": 2})
        self.assertFalse(proof.history)
        for wrong in ({"buttonId": "302"}, {"screenClosed": "false"}, {"traitCountAfter": "0"},
                      {"handlerReturned": "false"}, {"traitRetained": "false"}, {"tradeAccepted": "true"}):
            closed = self.frame(ack={**self.ack, **wrong}, closed=True)
            with self.assertRaisesRegex(Blocked, "closed screen and retained boon"):
                proof.check_action(closed, closed.events, {"at": 3})
        closed = self.frame(ack=self.ack, closed=True)
        proof.check_action(closed, closed.events, {"at": 4})
        self.assertIsNone(proof.pending)
        self.assertEqual(proof.history[-1]["ack"]["traitName"], "PoseidonWeaponBoon")
        original = self.frame(self.quote("stock-close", self.offer))
        self.assertFalse(proof.policy_view(original)["offers"])


class CampaignDeathPresentationTest(unittest.TestCase):
    def begin(self, current):
        proof = Evidence("fixture")
        proof.last = snapshot(dead=False)
        proof.begin_action(INTENT)
        proof.check_action(current, current.events, {"at": 2})
        proof.last = current
        return proof

    def test_retirement_preserves_failure_and_only_releases_the_live_death_waiter(self):
        current = snapshot(ack=FAILURE, extra_offers=("campaignOffer=other kind=close key=GhostAdmin mode=notify",))
        proof = self.begin(current)
        self.assertEqual(proof.pending[0], INTENT)
        retirement = proof.failed_clear_death_offer()
        proof.retire_failed_clear_to_death_dialogue(retirement)
        self.assertEqual([offer["token"] for offer in proof.policy_view(current)["offers"]], ["c2"])
        self.assertEqual(proof.failures[0]["ack"]["reason"], FAILURE["reason"])
        self.assertIsNone(proof.pending)
        self.assertFalse(proof.history or proof.clears or proof.clear_retirements or proof.death_returns)

    def test_inflight_actors_scope_and_offer_negatives_hold_the_old_request(self):
        for current in (
            snapshot(ack={**FAILURE, "workerInFlight": "1"}),
            snapshot(ack={**FAILURE, "workerReturned": "6"}),
            snapshot(ack=FAILURE, slots={"4": {"eligible": "true"}}),
            snapshot(ack=FAILURE, world={"handlingDeath": "false"}),
            snapshot(ack=FAILURE, world={"instance": 27}),
            snapshot(ack=FAILURE, world={"waiter": "NarrativeLineChoiceInput"}),
            snapshot(ack=FAILURE, extra_offers=(
                "campaignOffer=duplicate kind=advance key=StockDeathStory mode=notify event=NarrativeLineNextInput",)),
        ):
            with self.subTest(world=current.world, ack=current.acks):
                proof = self.begin(current)
                self.assertIsNone(proof.failed_clear_death_offer())
                self.assertEqual(proof.pending[0], INTENT)
                with self.assertRaises(Blocked):
                    proof.retire_failed_clear_to_death_dialogue({"request": "clear"})

    def test_moros_primary_death_keeps_live_guests_and_needs_native_source(self):
        story = "MorosPostRunAboutMorosKeepsake02"
        fact = (f"campaignFact=deathDialogue key={story} dialogue={story} "
                "value=active screen=Dialog waiter=NarrativeLineNextInput line=59 "
                "sourceId=600001 sourceName=NPC_Moros_01 handler=DeathPresentation presentation=DoomAppearancePresentation "
                "generation=24 instance=24 map=F_Combat10 night=4 primarySeat=1 primaryActor=100 "
                "heroDead=true handlingDeath=true")
        receipt = dict(FAILURE, reason="stock_clear_attacker_changed")
        guests = {seat: {"actor": str(100 + int(seat) - 1), "inputBound": "true"} for seat in ("2", "3", "4")}
        world = dict(dialogueSourceId="600001", dialogueSourceName="NPC_Moros_01")
        for changed in ("", fact.replace("sourceId=600001", "sourceId=600002"),
                        fact.replace("handler=DeathPresentation", "handler=UseNPC")):
            with self.subTest(fact=changed):
                current = snapshot(story=story, ack=receipt, slots=guests, world=world, extra_offers=(changed,))
                proof = self.begin(current)
                self.assertFalse(current.stock_wipe_roster())
                self.assertIsNone(proof.failed_clear_death_offer())
        current = snapshot(story=story, ack=receipt, slots=guests, world=world, extra_offers=(fact,))
        proof = self.begin(current)
        retirement = proof.failed_clear_death_offer()
        self.assertEqual([row["alive"] for row in retirement["roster"]], ["false", "true", "true", "true"])
        proof.retire_failed_clear_to_death_dialogue(retirement)
        self.assertTrue(proof.action_source(current, current.offered["c2"]))
        wrong_line = snapshot(story=story, line=60, ack=receipt, slots=guests, world=world, extra_offers=(fact,))
        self.assertFalse(proof.action_source(wrong_line, wrong_line.offered["c2"]))
        self.assertFalse(proof.clears or proof.history)
        self.assertEqual(proof.failures[0]["ack"], current.acks["clear"])

    @staticmethod
    def native_frame(*, alive=False, ack=None, world=None, slots=None, attested=True):
        story = "NativeDeathDialogue"
        fact = (f"campaignFact=deathDialogue key={story} dialogue={story} value=active "
                "screen=Dialog waiter=NarrativeLineNextInput line=59 sourceId=600001 sourceName=NPC_Moros_01 "
                "handler=DeathPresentation presentation=DoomAppearancePresentation generation=24 instance=24 "
                "map=F_Combat10 night=4 primarySeat=1 primaryActor=100 heroDead=true handlingDeath=true")
        item = "campaignOffer=item kind=interact key=MetaCurrencyDrop id=70 object=MetaCurrencyDrop mode=use"
        if alive:
            current = snapshot(dead=False, ack=ack, world=world, extra_offers=(item,))
        else:
            guests = {str(seat): {"actor": str(99 + seat), "inputBound": "true"} for seat in (2, 3, 4)}
            current = snapshot(story=story, ack=ack, slots={**guests, **(slots or {})},
                               world=dict(dialogueSourceId="600001", dialogueSourceName="NPC_Moros_01", **(world or {})),
                               extra_offers=(fact,) if attested else ())
        payload = CampaignPollingRefusalTest.report(current)
        payload["snapshot"] = payload["snapshot"].replace("F_Combat10", "F_Opening01").replace(
            "campaignBoot=owned intact=true",
            "campaignBoot=owned intact=true source=new-game fresh=true map=F_Opening01 generation=24 "
            "illegal=false runs=0 questFlags=0 nonDefaultWorldUpgrades=0")
        return payload

    def native_journal(self, with_intent):
        folder = TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        journal = Journal(Path(folder.name), CampaignPollingRefusalTest.owner)
        journal.add("observation", payload=self.native_frame(alive=True))
        intent = dict(request="pickup", generation="24", token="item", kind="interact",
                      key="MetaCurrencyDrop", at=1)
        if with_intent:
            journal.add("intent", intent=intent)
            journal.add("queue", request=intent["request"], message="queued env campaign pickup 24 item")
        return journal, {key: value for key, value in intent.items() if key != "at"}

    def test_native_death_has_one_entry_with_no_pending_or_an_unpressed_pickup(self):
        for with_intent in (False, True):
            with self.subTest(with_intent=with_intent):
                journal, receipt = self.native_journal(with_intent)
                ack = dict(receipt, state="rejected", reason="action_scope_changed", pressed="false") if with_intent else None
                journal.add("observation", payload=self.native_frame(ack=ack, attested=False))
                entry = journal.native_death_entry()
                journal.add("stock_death_presentation", presentation=entry)
                proof = journal.evidence
                self.assertEqual(len(entry["interrupted"]), int(with_intent))
                self.assertIsNone(proof.native_death_line(proof.last))
                self.assertFalse(proof.pending or proof.history or proof.death_returns)
                if with_intent:
                    self.assertEqual(entry["interrupted"][0]["disposition"], "not_dispatched")
                    self.assertEqual(proof.failures[-1]["ack"], proof.last.acks["pickup"])
                journal.add("observation", payload=self.native_frame(ack=ack))
                self.assertEqual(proof.native_death_line(proof.last)["token"], "c2")
                self.assertIsNone(journal.native_death_entry())
                restarted = Journal(journal.directory, journal.owner)
                self.assertEqual(restarted.evidence.native_death_entry, entry)
                self.assertEqual(restarted.evidence.native_death_line(restarted.evidence.last)["token"], "c2")

    def test_native_death_waits_for_live_workers_but_preserves_unverified_effects(self):
        for busy in (False, True):
            with self.subTest(busy=busy):
                journal, receipt = self.native_journal(True)
                ack = dict(receipt, state="accepted", pressed="true", dispatched="true")
                if busy:
                    ack.update(workerStarted="1", workerReturned="0", workerPending="0",
                               workerInFlight="1", workerSettled="false")
                else:
                    ack.update(state="failed", reason="effect_unconfirmed")
                journal.add("observation", payload=self.native_frame(ack=ack))
                journal.add("stock_death_presentation", presentation=journal.native_death_entry())
                proof = journal.evidence
                self.assertEqual(proof.death_interrupted_requests["pickup"]["awaitingWorkers"], busy)
                self.assertEqual(bool(proof.native_death_line(proof.last)), not busy)
                journal.add("observation", payload=self.native_frame())
                self.assertEqual(bool(proof.native_death_line(proof.last)), not busy)
                terminal = ack
                if busy:
                    journal.add("observation", payload=self.native_frame(
                        ack=dict(receipt, state="accepted", pressed="true", dispatched="true")))
                    self.assertIsNone(proof.native_death_line(proof.last))
                    terminal = dict(ack, state="completed", reason="callback_returned",
                                    workerReturned="1", workerInFlight="0", workerSettled="true")
                journal.add("observation", payload=self.native_frame(ack=terminal))
                self.assertEqual(proof.native_death_line(proof.last)["token"], "c2")
                self.assertEqual(proof.death_interrupted_requests["pickup"]["disposition"], "effect_unverified")
                self.assertEqual(proof.death_interrupted_requests["pickup"]["ack"], proof.last.acks["pickup"])
                self.assertFalse(proof.pending or proof.history or proof.death_returns)

    def test_native_death_preserves_prior_confirmations_without_crediting_the_death_frame(self):
        for confirmed in (False, True):
            with self.subTest(confirmed=confirmed):
                journal, receipt = self.native_journal(True)
                ack = dict(receipt, state="completed", pressed="true",
                           reason="stock_use_observed" if confirmed else "callback_returned")
                if confirmed:
                    journal.add("observation", payload=self.native_frame(alive=True, ack=ack))
                journal.add("observation", payload=self.native_frame(ack=ack))
                entry = journal.native_death_entry()
                journal.add("stock_death_presentation", presentation=entry)
                self.assertEqual(len(journal.evidence.history), int(confirmed))
                self.assertEqual(len(entry["interrupted"]), int(not confirmed))

    def test_native_death_cannot_be_inferred_from_a_down_seat_or_replaced_actor(self):
        for world, slots in (({"handlingDeath": "false"}, None), ({"primaryDown": "true"}, None),
                             ({"instance": 27}, None), ({}, {"4": {"actor": "404", "inputBound": "true"}})):
            with self.subTest(world=world, slots=slots):
                journal, _ = self.native_journal(False)
                journal.add("observation", payload=self.native_frame(world=world, slots=slots))
                self.assertIsNone(journal.native_death_entry())

    def test_native_wipe_can_use_its_original_waiter_without_a_moros_source_fact(self):
        journal, _ = self.native_journal(False)
        slots = {str(seat): {"actor": "none", "inputBound": "false"} for seat in (2, 3, 4)}
        journal.add("observation", payload=self.native_frame(slots=slots, attested=False))
        journal.add("stock_death_presentation", presentation=journal.native_death_entry())
        proof = journal.evidence
        self.assertIsNone(proof.primary_death_presentation)
        self.assertEqual(proof.native_death_line(proof.last)["token"], "c2")
        journal.add("observation", payload=self.native_frame(
            slots=slots, attested=False, world={"waiter": "NarrativeLineChoiceInput"}))
        self.assertIsNone(proof.native_death_line(proof.last))

    def test_terminal_worker_accounting_cannot_keep_the_verified_death_waiter_blocked(self):
        journal, receipt = self.native_journal(True)
        working = dict(receipt, state="accepted", dispatched="true", workerStarted="1", workerReturned="0",
                       workerInFlight="1", workerPending="0", workerSettled="false")
        journal.add("observation", payload=self.native_frame(ack=working))
        journal.add("stock_death_presentation", presentation=journal.native_death_entry())
        proof = journal.evidence
        self.assertIsNone(proof.native_death_line(proof.last))
        stale = dict(working, state="failed", reason="action_scope_changed")
        journal.add("observation", payload=self.native_frame(ack=stale))
        self.assertEqual(proof.native_death_line(proof.last)["token"], "c2")
        self.assertTrue(proof.death_interrupted_requests["pickup"]["awaitingWorkers"])
        self.assertFalse(proof.history)

    def test_native_death_can_return_without_any_dialogue_offer(self):
        journal, _ = self.native_journal(False)
        journal.add("observation", payload=self.native_frame(
            attested=False, world={"screen": "none", "waiter": "none", "dialogue": "none"}))
        journal.add("stock_death_presentation", presentation=journal.native_death_entry())
        proof = journal.evidence
        self.assertIsNone(proof.native_death_line(proof.last))

        def returned(slots=None):
            current = snapshot(moved=True, slots=slots)
            payload = self.native_frame(alive=True)
            boot = payload["snapshot"].splitlines()[:2]
            raw = current.raw.replace("stage=Campaign ", "stage=Campaign saveDisabled=true ")
            if slots:
                raw = raw.replace("partyReady=true", "partyReady=false")
            payload["snapshot"] = "\n".join([*boot, raw])
            return payload

        journal.add("observation", payload=returned({"4": {"inputBound": "false", "eligible": "false"}}))
        self.assertFalse(proof.death_returns)
        journal.add("observation", payload=returned())
        self.assertEqual(proof.death_returns[-1]["loaded"]["key"], "Hub_Main")
        self.assertEqual(len(proof.last.actors), 4)
        self.assertFalse(proof.native_death_entry or proof.history)

    def begin_hecate_child(self, receipt=CHILD_FAILURE, **current):
        world = dict(map="F_Boss01", biome="F", encounter="BossHecate01", wave="none", hostiles="4")
        source = snapshot(dead=False, world=world, extra_offers=(
            "campaignOffer=child1 kind=clear mode=clear key=HecateSpawns01 wave=1 method=encounter "
            "guardianParent=BossHecate01 guardianActor=510167",
            "campaignEvent=1 kind=guardianChild key=HecateSpawns01 value=active detail=1 "
            "generation=24 instance=24 map=F_Boss01 night=4 dream=false",
        ))
        proof = Evidence("fixture")
        proof.last = source
        proof.history.append(dict(kind="clear", method="guardianKill", targetName="Hecate", targetId="510167",
                                  key="BossHecate01", request="parent", before=source.world, ack={"targetDead": "true"}))
        proof.begin_action(CHILD_INTENT)
        wipe_world = {**world, "hostiles": "0", **current.pop("world", {})}
        proof.last = snapshot(story="MorosSecondAppearance", ack=receipt, world=wipe_world, **current)
        proof.check_action(proof.last, proof.last.events, {"at": 2})
        return proof

    def test_failed_hecate_child_retires_only_to_the_original_stock_death_waiter(self):
        proof = self.begin_hecate_child()
        original = list(proof.history)
        retirement = proof.failed_clear_death_offer()
        self.assertEqual(retirement["ack"]["key"], "HecateSpawns01")
        self.assertEqual(retirement["after"]["encounter"], "BossHecate01")
        proof.retire_failed_clear_to_death_dialogue(retirement)
        self.assertEqual([offer["key"] for offer in proof.policy_view(proof.last)["offers"]], ["MorosSecondAppearance"])
        self.assertEqual(proof.history, original)
        self.assertEqual(proof.failures[-1]["ack"], retirement["ack"])
        self.assertFalse(proof.clears or proof.death_returns)

    def test_hecate_child_needs_exact_owner_drained_workers_and_all_seats_down(self):
        for fields in ({"guardianActor": "510168"}, {"guardianParent": "BossHecate02"}, {"workerReturned": "3"},
                       {"workerInFlight": "1"}, {"encounterCompleted": "true"}, {"lastWave": "2"}):
            with self.subTest(fields=fields):
                proof = self.begin_hecate_child({**CHILD_FAILURE, **fields})
                self.assertIsNone(proof.failed_clear_death_offer())
                self.assertEqual(proof.pending[0], CHILD_INTENT)
        for current in ({"slots": {"4": {"actor": "103", "inputBound": "true", "eligible": "true"}}},
                        {"world": {"encounter": "HecateSpawns01"}}, {"world": {"encounterState": "complete"}}):
            with self.subTest(current=current):
                self.assertIsNone(self.begin_hecate_child(**current).failed_clear_death_offer())
        proof = self.begin_hecate_child()
        proof.history.clear()
        self.assertIsNone(proof.failed_clear_death_offer())

    def test_ack_alone_does_not_finish_the_line_and_return_is_separate(self):
        current = snapshot(ack=FAILURE)
        proof = self.begin(current)
        proof.retire_failed_clear_to_death_dialogue(proof.failed_clear_death_offer())
        intent = dict(request="line", token="c2", generation="24", kind="advance", key="StockDeathStory", at=3)
        proof.begin_action(intent)
        ack = {key: value for key, value in intent.items() if key != "at"}
        ack.update(state="completed", reason="stock_dialogue_advanced")
        same = snapshot(ack=ack)
        proof.check_action(same, same.events, {"at": 4})
        self.assertEqual(proof.pending[0], intent)
        next_line = snapshot(ack=ack, story="AnotherStockDeathStory", line=60, token="c3")
        proof.check_action(next_line, next_line.events, {"at": 5})
        self.assertIsNone(proof.pending)
        self.assertEqual(proof.history[-1]["after"]["line"], "60")
        self.assertIsNone(proof.death_arrival(next_line))
        arrived = snapshot(moved=True)
        with self.assertRaises(Blocked):
            proof.death_arrival(arrived)
        proof.new_events(arrived)
        self.assertEqual(proof.death_arrival(arrived)["night"], "4")


if __name__ == "__main__":
    unittest.main()
