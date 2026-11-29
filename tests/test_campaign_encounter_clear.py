"""Verify Campaign encounter progress and native survivor handoffs."""

from pathlib import Path
import sys
import time
import unittest
from unittest.mock import Mock, call, patch

from tools.campaign import route, runner
from tools.campaign.route import next_action
from tools.campaign.runner import Blocked, Evidence, Journal, Snapshot


def report(*, complete=False, receipt=None, event=True, pin=False, used_pin=False, pin_requirement=None, reconnect=False,
           map_name="F_Combat13", primary_down=False, required=0, generation=68, instance=70, unbound=False):
    state, wave = ("complete", 3) if complete else ("active", 2)
    actor_base = 100 if generation == 68 else 200
    scope = f"map={map_name} generation={generation} night=10 instance={instance}"
    lines = [
        f"campaignWorld=1 {scope} phase=active inputAllowed=true screen=none dream=false "
        f"encounter=GeneratedF encounterState={state} wave={wave} primarySeat=1 primaryActor={actor_base + 1} "
        f"usedBlockDeath={str(used_pin).lower()} primaryDown={str(primary_down).lower()} downSeats=none "
        f"hub=false heroDead=false handlingDeath=false required={required} hostiles={0 if complete else 2}",
        f"stage=Campaign saveDisabled=true roomReady=true partyReady={str(not (primary_down or unbound)).lower()} "
        f"map={map_name} mapGeneration={generation} instance={instance}",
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
    if pin_requirement is not None:
        lines.append(f"campaignFact=requirement key=TrueFatesQuestCanBeCompleted value={pin_requirement}")
    if receipt:
        lines.append("campaignAck=r " + " ".join(f"{key}={value}" for key, value in receipt.items()))
    players = []
    for i in range(1, 5):
        seat, name, actor = str(i), "Player" + chr(64 + i), actor_base + i
        down = primary_down and i == 1
        active = str(not down).lower()
        bound = "false" if unbound and i == 4 else active
        lines.append(f"stageSeat={seat} reserved=true connected=true actor={actor} inputBound={bound} eligible={active}")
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


class CampaignAnomalyCaptureTest(unittest.TestCase):
    def capture_frame(self, state, *, progress=None, quote=None, ack=None, capture_id="5", actor="101"):
        base = report(map_name="B_Combat06", required=1)
        raw = base.raw.replace("GeneratedF", "GeneratedAnomalyB")
        fact = ("campaignFact=anomalyCapture key=GeneratedAnomalyB "
                f"value={state} generation=68 instance=70 night=10 map=B_Combat06 actorSeat=1 actorId={actor}")
        if progress is not None:
            fact += f" captureProgress={progress} captureId={capture_id}"
        return Snapshot(dict(snapshot="\n".join((raw, fact, quote or "", ack or "")), players=base.players))

    def test_anomaly_switch_and_one_circle_follow_precede_combat_and_reward(self):
        start = ("campaignOffer=start kind=interact key=CapturePointSwitch mode=use object=CapturePointSwitch "
                 "purpose=anomalyStart required=true handler=StartCapturePointEncounter useApproachRange=120 "
                 "id=4 actorSeat=1 actorId=101")
        follow = ("campaignOffer=follow kind=move key=CapturePoint mode=anomalyCapture purpose=anomalyCapture "
                  "required=true id=5 captureId=5 actorSeat=1 actorId=101")
        opened = ("campaignAck=rs request=rs state=completed generation=68 token=start kind=interact "
                  "key=CapturePointSwitch reason=stock_anomaly_started purpose=anomalyStart "
                  "sourceName=CapturePointSwitch sourceId=4 handlerObserved=StartCapturePointEncounter "
                  "captureId=5 captureProgress=15 pressed=true actorSeat=1 actorId=101")
        proof = Evidence("fixture")
        proof.last = self.capture_frame("waiting", quote=start)
        self.assertEqual(next_action(proof.policy_view(proof.last), "main", ())["token"], "start")
        proof.begin_action(dict(request="rs", token="start", generation="68", kind="interact", key="CapturePointSwitch",
                                id="4", handler="StartCapturePointEncounter", at=1, actorSeat="1", actorId="101"))
        pending = self.capture_frame("waiting", ack=opened)
        proof.check_action(pending, [], {"at": 2})
        self.assertIsNotNone(proof.pending)
        active = self.capture_frame("active", quote=follow, progress="16.0", ack=opened)
        proof.check_action(active, [], {"at": 3})
        self.assertIsNone(proof.pending)
        proof.last = active
        self.assertEqual(next_action(proof.policy_view(active), "main", proof.history)["token"], "follow")
        wrong_circle = self.capture_frame("active", quote=follow, progress="16.0", capture_id="6")
        self.assertEqual(next_action(proof.policy_view(wrong_circle), "main", proof.history)["op"], "wait")
        proof.begin_action(dict(request="rm", token="follow", generation="68", kind="move", key="CapturePoint",
                                id="5", at=4, actorSeat="1", actorId="101"))
        completed = ("campaignAck=rm request=rm state=completed generation=68 token=follow kind=move key=CapturePoint "
                     "reason=stock_anomaly_capture_completed purpose=anomalyCapture "
                     "captureId=5 captureProgress=100.0 actorSeat=1 actorId=101")
        match = self.capture_frame("active", progress="99.0", ack=completed)
        proof.check_action(match, [], {"at": 5})
        self.assertIsNotNone(proof.pending)
        reward = ("campaignOffer=reward kind=interact key=StackUpgrade id=6 required=true mode=use "
                  "handler=UseLoot object=StackUpgrade")
        settled = self.capture_frame("complete", progress="100", quote=reward, ack=completed)
        proof.check_action(settled, [], {"at": 6})
        self.assertIsNone(proof.pending)
        self.assertEqual(proof.history[-1]["ack"]["reason"], "stock_anomaly_capture_completed")
        self.assertNotIn("reward", {row["token"] for row in proof.history})

    def test_anomaly_native_failure_is_retained_without_repeating_circle(self):
        follow = ("campaignOffer=follow kind=move key=CapturePoint mode=anomalyCapture purpose=anomalyCapture "
                  "required=true id=5 captureId=5 actorSeat=1 actorId=101")
        failed = ("campaignAck=rm request=rm state=failed generation=68 token=follow kind=move key=CapturePoint "
                  "reason=stock_anomaly_capture_failed purpose=anomalyCapture "
                  "captureId=5 captureProgress=0.0 actorSeat=1 actorId=101")
        proof = Evidence("fixture")
        proof.last = self.capture_frame("active", quote=follow, progress="2")
        proof.begin_action(dict(request="rm", token="follow", generation="68", kind="move", key="CapturePoint",
                                id="5", at=1, actorSeat="1", actorId="101"))
        proof.check_action(self.capture_frame("failed", progress="0", ack=failed, actor="102"), [], {"at": 2})
        self.assertIsNotNone(proof.pending)
        result = self.capture_frame("failed", quote=follow, progress="0", ack=failed)
        proof.check_action(result, [], {"at": 3})
        self.assertIsNone(proof.pending)
        self.assertEqual(proof.failures[-1]["request"], "rm")
        self.assertFalse(proof.history)
        self.assertFalse(proof.action_source(result, result.offered["follow"]))

    def test_refused_anomaly_switch_retires_only_after_same_night_stock_return(self):
        quote = ("campaignOffer=start kind=interact key=CapturePointSwitch mode=use object=CapturePointSwitch "
                 "purpose=anomalyStart required=true handler=StartCapturePointEncounter useApproachRange=120 "
                 "id=4 actorSeat=1 actorId=101")
        refused = ("campaignAck=rs request=rs state=rejected generation=68 token=start kind=interact "
                   "key=CapturePointSwitch purpose=anomalyStart actorSeat=1 actorId=101 "
                   "reason=stock_object_unavailable pressed=false retryable=false")
        proof = Evidence("fixture")
        proof.last = self.capture_frame("waiting", quote=quote)
        proof.begin_action(dict(request="rs", token="start", generation="68", kind="interact", key="CapturePointSwitch",
                                id="4", handler="StartCapturePointEncounter", at=1, actorSeat="1", actorId="101"))
        terminal = self.capture_frame("waiting", ack=refused)
        proof.check_action(terminal, [], {"at": 2})
        failure = proof.blocked_action
        self.assertIsNone(proof.unpressed_anomaly_switch(None))
        self.assertEqual(proof.unpressed_anomaly_switch(10), failure)
        proof.pending_use_observed = True
        self.assertIsNone(proof.unpressed_anomaly_switch(10))
        proof.pending_use_observed = False
        proof.retire_anomaly_switch_after_return(terminal, failure)
        self.assertIsNotNone(proof.pending)

        def hub(*, unbound=False, night="10"):
            base = report(complete=True, map_name="Hub_Main", generation=69, instance=71, unbound=unbound)
            raw = base.raw.replace("phase=active", "phase=retired").replace("hub=false heroDead=false", "hub=true heroDead=true")
            raw = raw.replace("night=10", f"night={night}")
            return Snapshot(dict(snapshot=f"{raw}\n{refused}", players=base.players))

        proof.room_events[69] = dict(campaignEvent="289", kind="room", value="loaded", key="Hub_Main",
                                     map="Hub_Main", generation="69", instance="71", night="10", dream="false")
        proof.retire_anomaly_switch_after_return(hub(unbound=True), failure)
        self.assertIsNotNone(proof.pending)
        with self.assertRaises(Blocked):
            proof.retire_anomaly_switch_after_return(hub(night="11"), failure)
        self.assertFalse(proof.anomaly_switch_returns)
        proof.retire_anomaly_switch_after_return(hub(), failure)
        self.assertIsNone(proof.pending)
        self.assertEqual(proof.failures, [failure])
        self.assertFalse(proof.history)
        self.assertEqual(proof.anomaly_switch_returns[0]["loaded"]["key"], "Hub_Main")


class CampaignEncounterClearTest(unittest.TestCase):
    def begin(self):
        proof = Evidence("fixture")
        proof.last = report()
        proof.begin_action(INTENT)
        return proof

    def test_route_prefers_sustained_only_for_unprotected_combat(self):
        self.assertEqual(next_action(report().view(), "main", ())["token"], "z-sustained")
        for state in (report(pin=True), report(used_pin=True), report(pin=True, pin_requirement="true"),
                      report(pin=True, used_pin=True, pin_requirement="true")):
            self.assertFalse(state.clear_offer_ready(state.offered["z-sustained"]))
            self.assertEqual(next_action(state.view(), "main", ())["token"], "a-legacy")
        boss = report(map_name="F_Boss01")
        self.assertFalse(boss.clear_offer_ready(boss.offered["z-sustained"]))

    def test_early_pin_stock_offer_survives_the_native_timer_start(self):
        proof = Evidence("fixture")
        inactive = report(pin=True, pin_requirement="false")
        offer = inactive.offered["z-sustained"]
        self.assertTrue(inactive.clear_offer_ready(offer))
        self.assertEqual(next_action(proof.policy_view(inactive), "epilogue", ())["token"], offer["token"])
        proof.last = inactive
        proof.begin_action(INTENT)
        ticking = report(pin=True, used_pin=True, pin_requirement="false")
        self.assertTrue(ticking.clear_offer_ready(ticking.offered["z-sustained"]))
        self.assertEqual(next_action(proof.policy_view(ticking), "epilogue", ())["token"], offer["token"])
        settled = report(complete=True, receipt=ACK, pin=True, used_pin=True, pin_requirement="false")
        proof.check_action(settled, settled.events, {"at": 2})
        self.assertEqual(proof.history[-1]["ack"]["reason"], "stock_encounter_clear_completed")

    def test_artemis_field_clear_uses_the_original_survivor_and_completion(self):
        def artemis(map_name="F_Combat05", name="ArtemisCombatF", complete=False, receipt=None):
            original = report(map_name=map_name, primary_down=True, required=1, complete=complete, receipt=receipt)
            raw = original.raw.replace("GeneratedF", name).replace("wave=2", "wave=4").replace("wave=3", "wave=4")
            raw = raw.replace("detail=2", "detail=4").replace("detail=3", "detail=4")
            raw = raw.replace("campaignOffer=z-sustained kind=clear",
                              "campaignOffer=z-sustained kind=clear survivorSeat=2 survivorActor=102")
            return Snapshot(dict(snapshot=raw, players=original.players))

        source = artemis()
        offer = source.offered["z-sustained"]
        proof = Evidence("fixture")
        self.assertTrue(source.survivor_clear(offer))
        self.assertEqual(next_action(proof.policy_view(source), "main", ())["token"], "z-sustained")
        for map_name, name in (
            ("G_Combat05", "ArtemisCombatG2"), ("N_Combat05", "ArtemisCombatN"),
        ):
            supported = artemis(map_name, name)
            self.assertTrue(supported.survivor_clear(supported.offered["z-sustained"]))
        for map_name, name in (
            ("G_Combat05", "ArtemisCombatF"), ("F_Boss01", "ArtemisCombatF"),
            ("F_Combat05", "ArtemisCombatIntro"), ("F_Combat05", "NemesisCombatF"),
        ):
            unsupported = artemis(map_name, name)
            self.assertFalse(unsupported.clear_offer_ready(unsupported.offered["z-sustained"]))
        intent = {**INTENT, "key": "ArtemisCombatF", "wave": "4", "survivorSeat": "2", "survivorActor": "102"}
        ack = {**ACK, "key": intent["key"], "wave": "4", "lastWave": "4",
               "survivorSeat": intent["survivorSeat"], "survivorActor": intent["survivorActor"]}
        proof.last = source
        proof.begin_action(intent)
        complete = artemis(complete=True, receipt=ack)
        proof.check_action(complete, complete.events, {"at": 2})
        self.assertEqual(proof.history[-1]["ack"]["lastWave"], "4")
        self.assertFalse(proof.clears)

    def test_fishman_intro_uses_native_three_wave_scope(self):
        def fishman(*, map_name="G_Combat08", complete=False, last_wave="3", **kwargs):
            original = report(map_name=map_name, complete=complete, primary_down=True, **kwargs)
            raw = original.raw.replace("GeneratedF", "FishmanIntro")
            raw = raw.replace("campaignOffer=z-sustained kind=clear",
                              "campaignOffer=z-sustained kind=clear survivorSeat=4 survivorActor=104")
            if complete:
                raw = raw.replace("wave=3", f"wave={last_wave}").replace("detail=3", f"detail={last_wave}")
            return Snapshot(dict(snapshot=raw, players=original.players))

        source = fishman()
        proof = Evidence("fixture")
        self.assertTrue(source.survivor_clear(source.offered["z-sustained"]))
        self.assertEqual(next_action(proof.policy_view(source), "main", ())['token'], "z-sustained")
        for denied in (fishman(map_name="F_Combat08"), fishman(map_name="G_Intro"), fishman(used_pin=True)):
            self.assertFalse(denied.clear_offer_ready(denied.offered["z-sustained"]))

        for map_name, name, expected in (
            ("G_Combat04", "FishSwarmerIntro", True), ("G_Combat04", "TurtleIntro", True),
            ("F_Combat13", "RadiatorIntro", True), ("F_Combat13", "ScreamerIntro", True),
            ("F_Combat13", "TurtleIntro", False), ("G_Combat04", "WaterUnitIntro", False),
        ):
            sample = fishman(map_name=map_name)
            sample = Snapshot(dict(snapshot=sample.raw.replace("FishmanIntro", name), players=sample.players))
            self.assertEqual(bool(sample.survivor_clear(sample.offered["z-sustained"])), expected)

        intent = {**INTENT, "key": "FishmanIntro", "survivorSeat": "4", "survivorActor": "104"}
        ack = {**ACK, "key": intent["key"], "survivorSeat": "4", "survivorActor": "104"}
        proof.last = source
        proof.begin_action(intent)
        wrong_wave = fishman(complete=True, last_wave="2", receipt={**ack, "lastWave": "2"})
        with self.assertRaisesRegex(Blocked, "final stock wave"):
            proof.check_action(wrong_wave, wrong_wave.events, {"at": 2})
        done = fishman(complete=True, receipt=ack)
        proof.check_action(done, done.events, {"at": 3})
        self.assertEqual(proof.history[-1]["ack"]["lastWave"], "3")
        self.assertFalse(proof.clears)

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

    @staticmethod
    def pin_clear_frame(*, revived=False, requirement="false", **receipt):
        ack = ({**ACK, "state": "failed", "reason": "stock_clear_attacker_changed", "lastWave": "2",
                "encounterCompleted": "false", **receipt} if revived else None)
        room = report(pin=True, used_pin=revived, pin_requirement=requirement, receipt=ack)
        raw = room.raw
        if revived:
            raw = (raw.replace("hp=30/30", "hp=1/30", 1).replace("partyReady=true", "partyReady=false")
                   .replace("downSeats=none", "downSeats=2")
                   .replace("stageSeat=2 reserved=true connected=true actor=102 inputBound=true eligible=true",
                            "stageSeat=2 reserved=true connected=true actor=none inputBound=false eligible=false"))
            raw = "\n".join(line for line in raw.splitlines() if not line.startswith("hero id=102 "))
            raw += "\ncampaignOffer=pin-clear kind=clear mode=clear key=GeneratedF method=encounter wave=2 clearSettled=r"
        return Snapshot(dict(snapshot="pid=42 endpoint=127.0.0.1:27780\ncampaignBoot=fixture intact=true\n" + raw,
                             players=room.players, authorityStart="1234"))

    def test_pin_allows_one_linked_restart_for_the_revived_original_primary(self):
        source = self.pin_clear_frame()
        current = self.pin_clear_frame(revived=True)
        proof = Evidence("fixture")
        proof.last = source
        proof.observe(source, {"at": 1})
        proof.begin_action(INTENT)
        proof.observe(current, {"at": 2})
        self.assertIsNone(proof.pending)
        self.assertEqual(proof.clear_restart["pinActor"], ["1", "101"])
        self.assertEqual(proof.failures[-1]["ack"], current.acks["r"])
        self.assertFalse(proof.history or proof.clears)
        self.assertEqual(next_action(proof.policy_view(current), "epilogue", ())["token"], "pin-clear")

        proof.begin_action({**INTENT, "request": "fresh", "token": "pin-clear", "clearSettled": "r", "at": 3})
        self.assertEqual(proof.pending[0]["clearSettled"], "r")
        current.acks["fresh"] = dict(request="fresh", token="pin-clear", generation="68", kind="clear", key="GeneratedF",
                                     state="accepted", reason="stock_clear_started")
        proof.observe(current, {"at": 4})
        self.assertFalse(proof.valid_clear_restart(current, current.offered["pin-clear"]))

    def test_pin_restart_requires_exact_link_scope_actor_and_non_finale_live_wave(self):
        for change in (
            {"requirement": "true"}, {"requirement": None}, {"workerInFlight": "1"}, {"workerReturned": "5"},
            {"world": {"instance": "71"}}, {"world": {"wave": "3"}}, {"world": {"hostiles": "0"}},
            {"world": {"primaryActor": "999"}}, {"world": {"usedBlockDeath": "false"}},
            {"offer": {"clearSettled": "other"}}, {"offer": {"clearSettled": None}}, {"offer": {"method": "kill"}},
        ):
            with self.subTest(change=change):
                source = self.pin_clear_frame()
                proof = Evidence("fixture")
                proof.last = source
                proof.observe(source, {"at": 1})
                proof.begin_action(INTENT)
                fields = {key: value for key, value in change.items() if key not in {"world", "offer"}}
                current = self.pin_clear_frame(revived=True, **fields)
                current.world.update(change.get("world", {}))
                current.offered["pin-clear"].update(change.get("offer", {}))
                proof.observe(current, {"at": 2})
                self.assertIsNotNone(proof.pending)
                self.assertFalse(proof.clear_settlements)


class CampaignMaxHealthTest(unittest.TestCase):
    def stock_heart(self, name, *, required=True, max_hp=30, money=300, offer=None):
        room = report(complete=True, required=int(required), map_name="F_PreBoss01")
        lines = room.raw.replace("hero id=101 seat=1 alive=true hp=30/30",
                                 f"hero id=101 seat=1 alive=true hp=30/{max_hp}").splitlines()
        lines.append(f"campaignFact=resource key=Money value={money}")
        if offer is not None:
            lines.append(f"campaignOffer=heart kind=interact key={name} object={name} mode=use id=2000031 "
                         f"handler=UseConsumableItem required={str(required).lower()} {offer}")
        return Snapshot(dict(snapshot="\n".join(lines), players=room.players))

    def begin(self, name, **fields):
        proof = Evidence("fixture")
        proof.last = self.stock_heart(name, **fields)
        intent = dict(request="rheart", token="heart", generation="68", kind="interact", key=name,
                      id="2000031", handler="UseConsumableItem", at=1)
        proof.begin_action(intent)
        return proof, intent

    def test_typed_stock_heart_variants_accept_exact_removal_and_zero_cost_forms(self):
        for name, cost, increased in (("MaxHealthDropSmall", "", 35),
                                      ("MaxHealthDropSmall", "cost=", 35),
                                      ("MaxHealthDropBig", "cost=MetaCurrency/0+Money/0", 80)):
            with self.subTest(name=name, cost=cost):
                proof, intent = self.begin(name, offer=f"purpose=maxHealthPickup {cost}")
                current = self.stock_heart(name, required=False, max_hp=increased)
                current.acks["rheart"] = dict(request="rheart", token="heart", generation="68", kind="interact",
                                               key=name, state="completed", reason="stock_max_health_pickup_observed",
                                               pressed="true", sourceId=intent["id"], sourceName=name,
                                               handlerObserved="UseConsumableItem", healthActor="101",
                                               maxHpBefore="30", maxHpAfter=str(increased), moneyBefore="300",
                                               moneyAfter="300", itemRemoved="true", requiredCleared="true")
                proof.check_action(current, current.events, {"at": 2})
                self.assertIsNone(proof.pending)
                self.assertEqual(proof.history[-1]["ack"]["maxHpAfter"], str(increased))

    def test_paid_big_heart_uses_the_existing_normal_receipt(self):
        name = "MaxHealthDropBig"
        proof, intent = self.begin(name, offer="cost=Money/250", required=False)
        self.assertFalse(proof.max_health_offer({**proof.last.offered["heart"], "required": "true"}))
        current = self.stock_heart(name, required=False, max_hp=80, money=50)
        current.acks["rheart"] = dict(request="rheart", token="heart", generation="68", kind="interact",
                                       key=name, state="completed", reason="stock_use_observed", pressed="true",
                                       sourceId=intent["id"], sourceName=name, handlerObserved="UseConsumableItem")
        proof.check_action(current, current.events, {"at": 2})
        self.assertIsNone(proof.pending)
        self.assertEqual(proof.history[-1]["ack"]["reason"], "stock_use_observed")

    def test_unpressed_heart_can_use_the_exact_bound_guest_and_awards_only_after_stock_readback(self):
        name = "MaxHealthDrop"
        proof, old = self.begin(name, offer="purpose=maxHealthPickup cost=Money/0")
        stopped = self.stock_heart(name)
        failure = {key: old[key] for key in ("request", "token", "generation", "kind", "key")}
        failure.update(state="failed", reason="stock_target_unreachable", pressed="false", retryable="false",
                       nativeFocus="-1", distance="862")
        stopped.acks[old["request"]] = failure
        proof.check_action(stopped, stopped.events, {"at": 2}, queue=1)
        nav = dict(lootNavigation="stock_use", healthRecovery="unpressed_approach")
        actors = dict(useSeat="4", useActor="104", healthSeat="1", healthActor="101")
        geometry = dict(stockRange="180", stockOffsetY="-40", distance="199")
        marker = dict(key="rheart", value="stock_unclaimed", id="2000031", sourceName=name,
                      handler="UseConsumableItem", required="true", free="true", purchased="false", useable="true",
                      money="300", maxHp="30", cost="Money/0", healthActor="101", healthSeat="1", generation="68", instance="70",
                      night="10", map="F_PreBoss01", **nav)
        fields = {**nav, **actors, **geometry}
        frame = self.stock_heart(name, offer=f"purpose=maxHealthPickup cost=Money/0 requiredLootRetry={old['request']} "
                                 + " ".join(f"{k}={v}" for k, v in fields.items()))
        raw = frame.raw.replace("campaignOffer=heart ", "campaignOffer=fresh ")
        raw += "\ncampaignFact=requiredLootRetry " + " ".join(f"{k}={v}" for k, v in marker.items())
        ready = Snapshot(dict(snapshot=raw, players=frame.players))
        ready.acks[old["request"]] = failure
        recovered = proof.unclaimed_required_reward(ready, 1)
        self.assertEqual(proof.required_use_token(ready, recovered), "fresh")
        ready.offered["fresh"]["useActor"] = "103"
        self.assertIsNone(proof.required_use_token(ready, recovered))
        ready.offered["fresh"]["useActor"] = "104"
        proof.required_use_ready = recovered
        proof.pending = proof.blocked_action = None
        proof.last = ready
        intent = {**old, **nav, **actors, "token": "fresh", "request": "native", "requiredUseRetryFor": old["request"]}
        proof.begin_action(intent)
        receipt = {**intent, **geometry, "state": "completed", "reason": "stock_max_health_pickup_observed",
                   "distance": "175", "pressed": "false", "dispatched": "true", "requiredLootRetry": old["request"],
                   "sourceId": "2000031", "sourceName": name, "handlerObserved": "UseConsumableItem",
                   "maxHpBefore": "30", "maxHpAfter": "55", "addMaxHealth": "25", "moneyBefore": "300", "moneyAfter": "300",
                   "itemRemoved": "true", "requiredCleared": "true"}
        bad = self.stock_heart(name, required=False, max_hp=55)
        bad.acks["native"] = {**receipt, "distance": "199"}
        with self.assertRaisesRegex(Blocked, "in-range interactor"):
            proof.check_action(bad, bad.events, {"at": 3})
        unchanged = self.stock_heart(name)
        unchanged.acks["native"] = receipt
        proof.check_action(unchanged, unchanged.events, {"at": 4})
        self.assertEqual(proof.pending[0], intent)
        actual = self.stock_heart(name, required=False, max_hp=55)
        actual.acks["native"] = receipt
        proof.check_action(actual, actual.events, {"at": 5})
        self.assertIsNone(proof.pending)
        self.assertEqual(proof.history[-1]["ack"]["healthActor"], "101")


class CampaignGodBoonTest(unittest.TestCase):
    reward = dict(kind="interact", key="HestiaUpgrade", object="HestiaUpgrade", mode="use", id="2000031",
                  handler="UseLoot", required="true")
    typed = dict(reward, purpose="godBoonPickup", godLoot="true", useApproachRange="120")
    door = dict(kind="exit", key="F_Boss01", destination="F_Boss01", destinationMode="assigned",
                object="ErebusExitDoor", mode="use", id="560574", handler="AttemptUseDoor")
    boon = dict(kind="boon", key="HestiaWeaponBoon", source="HestiaUpgrade", mode="notify",
                event="ScreenInputUpgradeChoice", handler="HandleUpgradeChoiceSelection", id="2000059")
    menu = dict(phase="presentation", screen="UpgradeChoice", pickupId="2000031", pickupName="HestiaUpgrade",
                pickupWaiter="ScreenInputUpgradeChoice")

    @staticmethod
    def frame(*offers, guest_down=False, primary_down=False, required=1, receipt=None, **updates):
        source = report(complete=True, map_name="F_PreBoss01", required=required, primary_down=primary_down)
        lines = source.raw.replace("encounter=GeneratedF", "encounter=Shop").splitlines()
        if guest_down:
            lines = [line.replace("partyReady=true", "partyReady=false") if line.startswith("stage=Campaign")
                     else line.replace("inputBound=true eligible=true", "inputBound=false eligible=false")
                     if line.startswith("stageSeat=2 ") else line.replace("alive=true hp=30/30", "alive=false hp=0/30")
                     if line.startswith("hero id=102 ") else line for line in lines]
        world = {**source.world, "encounter": "Shop", **updates}
        lines[0] = " ".join(f"{key}={value}" for key, value in world.items())
        for token, offer in offers:
            lines.append(" ".join([f"campaignOffer={token}", *(f"{k}={v}" for k, v in offer.items())]))
        lines.append("campaignFact=resource key=Money value=248")
        if receipt:
            lines.append(" ".join([f"campaignAck={receipt['request']}", *(f"{k}={v}" for k, v in receipt.items())]))
        return Snapshot({"snapshot": "\n".join(lines), "players": source.players})

    def test_first_typed_boon_allows_the_original_living_primary_with_one_guest_down(self):
        proof = Evidence("fixture")
        original = self.frame()
        proof.room_party = dict(identity=original.identity, members=original.members, actors=original.actors,
                                primary="1", scope=proof.stock_room_scope(original.world))
        before = self.frame(("loot", self.typed), guest_down=True)
        self.assertFalse(before.actors)
        self.assertTrue(proof.action_source(before, before.offered["loot"]))
        proof.last = before
        intent = dict(request="loot-request", token="loot", generation="68", kind="interact",
                      key="HestiaUpgrade", id="2000031", handler="UseLoot", at=1)
        proof.begin_action(intent)
        receipt = dict(request="loot-request", token="loot", generation="68", kind="interact", key="HestiaUpgrade",
                       state="completed", reason="stock_presentation_observed", pressed="true",
                       sourceId="2000031", sourceName="HestiaUpgrade", handlerObserved="UseLoot",
                       purpose="godBoonPickup", godLoot="true", boonOpened="true", screen="UpgradeChoice",
                       waiter="ScreenInputUpgradeChoice", moneyBefore="248", moneyAfter="248")
        bad = self.frame(("boon", self.boon), guest_down=True, receipt={**receipt, "moneyAfter": "247"}, **self.menu)
        with self.assertRaisesRegex(Blocked, "unchanged wallet"):
            proof.check_action(bad, bad.events, {"at": 2})
        opened = self.frame(("boon", self.boon), guest_down=True, receipt=receipt, **self.menu)
        proof.check_action(opened, opened.events, {"at": 3})
        self.assertIsNone(proof.pending)
        self.assertEqual(proof.presentations[-1]["actors"], ["101", "none", "103", "104"])
        self.assertTrue(proof.action_source(opened, opened.offered["boon"]))
        ready = self.frame(("door", self.door), guest_down=True, required=0)
        self.assertFalse(proof.action_source(ready, ready.offered["door"]))
        proof.last = opened
        selection = dict(request="select", token="boon", generation="68", kind="boon", key="HestiaWeaponBoon", at=4)
        proof.begin_action(selection)
        finished = self.frame(("door", self.door), guest_down=True, required=0,
                              receipt={**selection, "state": "completed", "reason": "stock_component_dispatched"})
        proof.check_action(finished, finished.events, {"at": 5})
        self.assertTrue(proof.action_source(finished, finished.offered["door"]))
        self.assertFalse(finished.stock_fact("trait", "HestiaWeaponBoon"))
        survivor = dict(mode="survivorUse", survivorSeat="2", survivorActor="102")
        guest_door = self.frame(("door", {**self.door, **survivor}), primary_down=True, required=0)
        self.assertTrue(proof.action_source(guest_door, guest_door.offered["door"]))

    def test_existing_survivor_loot_and_paid_primary_offers_keep_their_original_scope(self):
        proof = Evidence("fixture")
        survivor = {**self.reward, "mode": "survivorUse", "survivorSeat": "2", "survivorActor": "102"}
        before = self.frame(("loot", survivor), primary_down=True)
        self.assertTrue(proof.action_source(before, before.offered["loot"]))
        paid = self.frame(("loot", {**self.reward, "cost": "Money/125"}))
        self.assertTrue(proof.action_source(paid, paid.offered["loot"]))
        self.assertFalse(proof.god_boon_pickup(paid.offered["loot"]))

    def test_late_native_pickup_readback_closes_the_original_failure_without_a_retry(self):
        proof = Evidence("fixture")
        before = self.frame(("old", self.reward))
        proof.last = before
        intent = dict(request="old-press", token="old", generation="68", kind="interact",
                      key="HestiaUpgrade", id="2000031", handler="UseLoot", at=1)
        proof.begin_action(intent)
        ack = dict(request="old-press", token="old", generation="68", kind="interact", key="HestiaUpgrade",
                   state="failed", reason="stock_pickup_source_unconfirmed", pressed="true", retryable="false",
                   focus="2000031", nativeFocus="-1", distance="1105")
        failed = self.frame(receipt=ack)
        proof.check_action(failed, failed.events, {"at": 2}, queue=1)
        gift = self.frame(phase="presentation", screen="GiftRack", pickupId="2000031", pickupName="HestiaUpgrade")
        proof.reconcile_pickup(intent, before, gift, ack, proof.unconfirmed_pickup_subject())
        self.assertEqual(proof.pending[0], intent)
        opened = self.frame(("boon", self.boon), **self.menu)
        self.assertIsNone(proof.unclaimed_required_loot(opened, 1))
        proof.reconcile_pickup(intent, before, opened, ack, proof.unconfirmed_pickup_subject())
        self.assertIsNone(proof.pending)
        self.assertFalse(proof.history or proof.required_use_recoveries)
        self.assertEqual(proof.failures[-1]["ack"], failed.acks["old-press"])
        self.assertEqual(proof.presentations[-1]["request"], "old-press")


class CampaignChaosTrialTest(unittest.TestCase):
    pickup = dict(CampaignGodBoonTest.reward, key="TrialUpgrade", object="TrialUpgrade", id="2000041")
    typed = dict(pickup, purpose="chaosTrialPickup", trialLoot="true", useApproachRange="120")
    choice = dict(CampaignGodBoonTest.boon, key="ChaosWeaponBlessing", source="TrialUpgrade",
                  purpose="chaosTrialPick", trialLoot="true", sourceId=pickup["id"], menuInstance="21",
                  curseTrait="ChaosHealthCurse", blessingTrait="ChaosWeaponBlessing")
    chooser = dict(CampaignGodBoonTest.menu, pickupId=pickup["id"], pickupName=pickup["object"],
                   menuReady="true", menuInstance="21")

    @staticmethod
    def frame(*offers, **world):
        room = CampaignGodBoonTest.frame(*offers, **world)
        raw = room.raw.replace("F_PreBoss01", "Chaos_01").replace("encounter=Shop", "encounter=Empty_Chaos")
        return Snapshot(dict(snapshot=raw, players=room.players))

    def test_stock_trial_keeps_the_in_range_guest_and_original_owner_distinct(self):
        proof = Evidence("fixture")
        actors = dict(lootNavigation="stock_use", useSeat="3", useActor="103", lootOwnerSeat="1", lootOwnerActor="101")
        geometry = dict(stockRange="180", stockOffsetY="-40", distance="165", primaryDistance="727")
        direct = {**self.typed, **actors, **geometry}
        start = self.frame(("direct", {**direct, "distance": "727"}))
        offer = start.offered["direct"]
        self.assertTrue(proof.action_source(start, {**offer, "distance": "165"}))
        self.assertTrue(proof.action_source(start, offer))
        self.assertFalse(proof.action_source(start, {**offer, "distance": "727", "requiredLootRetry": "second",
                                                    "requiredUseRoot": "old"}))
        for change in ({"stockOffsetY": "0"}, {"useActor": "104"}, {"lootOwnerActor": "103"},
                       {"requiredLootRetry": "only-one-link"}):
            with self.subTest(change=change):
                self.assertFalse(proof.action_source(start, {**offer, **change}))
        proof.last = start
        intent = dict(request="new", token="direct", generation="68", kind="interact", key="TrialUpgrade", at=1, **actors)
        proof.begin_action(intent)
        receipt = {**intent, **actors, **geometry, "state": "completed", "reason": "stock_presentation_observed",
                   "pressed": "false", "dispatched": "true", "purpose": "chaosTrialPickup", "trialLoot": "true",
                   "sourceId": self.pickup["id"], "sourceName": "TrialUpgrade", "handlerObserved": "UseLoot",
                   "screen": "UpgradeChoice", "waiter": "ScreenInputUpgradeChoice", "boonOpened": "true",
                   "moneyBefore": "248", "moneyAfter": "248"}
        for change in ({"useActor": "101"}, {"lootOwnerSeat": "3"}, {"distance": "181"}):
            with self.subTest(change=change):
                wrong = self.frame(("pick", self.choice), receipt={**receipt, **change}, **self.chooser)
                with self.assertRaisesRegex(Blocked, "original in-range interactor"):
                    proof.check_action(wrong, wrong.events, {"at": 2})
        moving = self.frame(receipt={**receipt, "state": "accepted", "distance": "300", "dispatched": "false"})
        proof.check_action(moving, moving.events, {"at": 2})
        self.assertEqual(proof.pending[0], intent)
        ready = self.frame(("pick", self.choice), receipt=receipt, **self.chooser)
        proof.check_action(ready, ready.events, {"at": 3})
        self.assertIsNone(proof.pending)
        self.assertFalse(proof.history)
        self.assertEqual(proof.presentations[-1]["ack"]["useActor"], "103")
        self.assertTrue(proof.action_source(ready, ready.offered["pick"]))

    def test_late_original_trial_opening_can_use_the_exact_new_stock_choice(self):
        proof = Evidence("fixture")
        proof.last = self.frame(("old", self.pickup))
        intent = dict(request="old-press", token="old", generation="68", kind="interact",
                      key=self.pickup["key"], id=self.pickup["id"], handler="UseLoot", at=1)
        proof.begin_action(intent)
        old_ack = {**intent, "state": "failed", "reason": "stock_pickup_source_unconfirmed", "pressed": "true",
                   "retryable": "false", "focus": self.pickup["id"], "nativeFocus": "-1", "distance": "1308"}
        failed = self.frame(receipt=old_ack)
        proof.check_action(failed, failed.events, {"at": 2}, queue=1)
        chooser = self.frame(("pick", self.choice), **self.chooser)
        self.assertIsNone(proof.unclaimed_required_loot(chooser, 1))
        proof.reconcile_pickup(intent, proof.last, chooser, old_ack, proof.unconfirmed_pickup_subject())
        self.assertIsNone(proof.pending)
        self.assertEqual(proof.failures[-1]["ack"], failed.acks["old-press"])
        self.assertFalse(proof.history)
        self.assertTrue(proof.action_source(chooser, chooser.offered["pick"]))

    def test_free_first_trial_requires_native_removal_and_exact_curse_owner(self):
        proof = Evidence("fixture")
        start = self.frame(("first", self.typed), ("paid", {**self.pickup, "cost": "Money/100"}))
        self.assertTrue(proof.action_source(start, start.offered["first"]))
        self.assertTrue(proof.action_source(start, start.offered["paid"]))
        self.assertFalse(proof.chaos_trial_pickup(start.offered["paid"]))
        proof.last = start
        opening = dict(request="first-use", token="first", generation="68", kind="interact",
                       key=self.pickup["key"], id=self.pickup["id"], handler="UseLoot", at=1)
        proof.begin_action(opening)
        opener = {**opening, "state": "completed", "reason": "stock_presentation_observed", "pressed": "true",
                  "purpose": "chaosTrialPickup", "trialLoot": "true", "sourceId": self.pickup["id"],
                  "sourceName": "TrialUpgrade", "handlerObserved": "UseLoot", "screen": "UpgradeChoice",
                  "waiter": "ScreenInputUpgradeChoice", "boonOpened": "true", "moneyBefore": "248", "moneyAfter": "248"}
        before = self.frame(("pick", self.choice), receipt=opener, **self.chooser)
        proof.check_action(before, before.events, {"at": 2})
        self.assertIsNone(proof.pending)
        self.assertFalse(proof.history)
        self.assertFalse(proof.action_source(before, {**before.offered["pick"], "menuInstance": "22"}))
        self.assertFalse(proof.action_source(before, {**before.offered["pick"], "sourceId": "2000042"}))
        proof.last = before
        intent = dict(request="pick-curse", token="pick", generation="68", kind="boon", key=self.choice["key"], at=3)
        proof.begin_action(intent)
        receipt = {**intent, **{key: self.choice[key] for key in (
            "menuInstance", "sourceId", "curseTrait", "blessingTrait", "purpose", "trialLoot")},
            "state": "completed", "reason": "stock_chaos_trial_selected", "sourceName": "TrialUpgrade",
            "buttonId": self.choice["id"], "handlerObserved": self.choice["handler"], "screen": "UpgradeChoice",
            "waiter": self.choice["event"], "screenClosed": "true", "requiredCleared": "true",
            "handlerReturned": "true", "itemRemoved": "true", "pressed": "false", "dispatched": "true",
            "traitAcquired": "true", "traitOwnerActor": "101", "traitOwnerSeat": "1", "traitId": "481.250.12"}
        wrong = self.frame(required=0, receipt={**receipt, "traitOwnerActor": "102"})
        with self.assertRaisesRegex(Blocked, "curse instance and original owner"):
            proof.check_action(wrong, wrong.events, {"at": 4})
        not_removed = self.frame(receipt=receipt)
        proof.check_action(not_removed, not_removed.events, {"at": 5})
        self.assertEqual(proof.pending[0], intent)
        removed = self.frame(required=0, receipt=receipt)
        proof.check_action(removed, removed.events, {"at": 6})
        self.assertIsNone(proof.pending)
        self.assertEqual(proof.history[-1]["ack"]["curseTrait"], self.choice["curseTrait"])
        self.assertFalse(removed.stock_fact("trait", self.choice["blessingTrait"]))


class CampaignChaosExitTest(unittest.TestCase):
    door = dict(CampaignGodBoonTest.door, key="F_Combat12", destination="F_Combat12",
                id="571041", object="SecretExitDoor")
    native = dict(purpose="chaosSecretExit", doorNavigation="stock_exit", useSeat="4", useActor="104",
                  stockRange="180", stockOffsetY="0", distance="237", primaryDistance="1847")

    @staticmethod
    def frame(*offers, receipt=None, extra=()):
        current = CampaignChaosTrialTest.frame(*offers, required=0, biome="Chaos", receipt=receipt)
        return Snapshot(dict(snapshot="\n".join((current.raw, *extra)), players=current.players))

    def test_original_chaos_door_selects_only_the_exact_link_after_two_unpressed_attempts(self):
        proof = Evidence("fixture")
        receipt_rows = []
        for index, token in enumerate(("old", "reoffered"), 1):
            proof.last = self.frame((token, self.door))
            intent = dict(request=token, token=token, generation="68", kind="exit", key=self.door["key"],
                          id=self.door["id"], handler=self.door["handler"], at=index)
            proof.begin_action(intent)
            receipt = {**intent, "state": "failed", "reason": "stock_target_unreachable",
                       "pressed": "false", "retryable": "true"}
            failed = self.frame(receipt=receipt)
            proof.check_action(failed, failed.events, {"at": index + 1}, queue=index)
            receipt_rows.append(next(line for line in failed.raw.splitlines() if line.startswith("campaignAck=")))
        self.assertIsNone(proof.reoffered_exit(self.frame(("plain", self.door))))
        links = dict(exitRetryFor="reoffered", exitRetryRoot="old")
        marker = dict(key="reoffered", value="stock_unpressed", **links, id="571041", sourceName="SecretExitDoor",
                      handler="AttemptUseDoor", destination="F_Combat12", map="Chaos_01", night="10",
                      generation="68", instance="70", doorNavigation="stock_exit", pressed="false", dispatched="false")
        fact = "campaignFact=chaosExitRetry " + " ".join(f"{key}={value}" for key, value in marker.items())
        offer = {**self.door, **self.native, **links}
        current = self.frame(("linked", offer), extra=(*receipt_rows, fact))
        self.assertEqual(proof.reoffered_exit(current)["token"], "linked")
        wrong = {**offer, "id": "561966", "key": "F_Combat07", "destination": "F_Combat07"}
        self.assertIsNone(proof.reoffered_exit(self.frame(("linked", wrong), extra=(*receipt_rows, fact))))
        self.assertIsNone(proof.reoffered_exit(self.frame(("linked", offer), extra=(receipt_rows[1], fact))))

    def test_fresh_chaos_door_can_approach_but_cannot_dispatch_outside_native_range(self):
        proof = Evidence("fixture")
        proof.last = self.frame(("fresh", {**self.door, **self.native}))
        intent = dict(request="r", token="fresh", generation="68", kind="exit", key=self.door["key"], at=1,
                      id=self.door["id"], handler=self.door["handler"], doorNavigation="stock_exit",
                      useSeat="4", useActor="104")
        proof.begin_action(intent)
        receipt = {**intent, **self.native, "state": "accepted", "pressed": "false", "dispatched": "true"}
        far = self.frame(receipt=receipt)
        with self.assertRaisesRegex(Blocked, "in-range interactor"):
            proof.check_action(far, far.events, {"at": 2})
        near = self.frame(receipt={**receipt, "distance": "180"})
        proof.check_action(near, near.events, {"at": 3})
        self.assertEqual(proof.pending[0], intent)
        self.assertFalse(proof.history)


class CampaignGuardianEntryTest(unittest.TestCase):
    @staticmethod
    def frame(map_name, generation, *, phase="presentation", room_ready=True, receipt=None):
        room = report(complete=True, receipt=receipt, map_name=map_name, generation=generation, instance=generation + 2)
        dialogue = "HecateBossAboutHermes01" if map_name == "F_Boss01" else "StockNextRoomDialogue"
        for line in room.raw.splitlines():
            if line.startswith(("stageSeat=2 ", "hero id=202 ", "campaignEvent=")):
                continue
            yield (line.replace("phase=active inputAllowed=true screen=none",
                                f"phase={phase} inputAllowed=false screen=Dialog dialogue={dialogue} "
                                "line=433 waiter=NarrativeLineNextInput")
                   .replace("encounter=GeneratedF encounterState=complete",
                            "encounter=BossHecate01 encounterState=active" if map_name == "F_Boss01"
                            else "encounter=PostBoss encounterState=complete")
                   .replace("partyReady=true", "partyReady=false")
                   .replace("roomReady=true", f"roomReady={str(room_ready).lower()}"))
        yield ("stageSeat=2 reserved=true connected=true actor=none inputBound=false eligible=false "
               "reason=waiting for a clear room spawn point")
        yield (f"campaignEvent={generation + 219} kind=room key={map_name} value=loaded "
               f"generation={generation} map={map_name} instance={generation + 2} night=10 dream=false")
        yield f"campaignOffer=line kind=advance key={dialogue} mode=notify event=NarrativeLineNextInput"

    def snapshot(self, map_name, generation, **updates):
        roster = report().players
        lines = self.frame(map_name, generation, **updates)
        return Snapshot(dict(snapshot="\n".join(("pid=42 endpoint=127.0.0.1:27780", "campaignBoot=fixture intact=true",
                                                 *lines)), players=roster, authorityStart="1234"))

    def test_confirmed_new_stock_load_releases_only_the_old_entry_restriction(self):
        for line_pending in (False, True):
            with self.subTest(line_pending=line_pending):
                proof = Evidence("fixture")
                entry = self.snapshot("F_Boss01", 69)
                proof.last = proof.guardian_entry = entry
                proof.last_loaded_generation = entry.generation
                proof.new_events(entry)
                self.assertTrue(proof.action_source(entry, entry.offered["line"]))
                receipt = None
                if line_pending:
                    intent = dict(request="r", token="line", kind="advance", key=entry.world["dialogue"],
                                  generation="69", at=1)
                    proof.begin_action(intent)
                    receipt = {**intent, "state": "completed", "reason": "stock_dialogue_advanced"}
                provisional = self.snapshot("F_PostBoss01", 70, phase="transition", room_ready=False)
                proof.observe(provisional, {"at": 2})
                self.assertIs(proof.guardian_entry, entry)
                loaded = self.snapshot("F_PostBoss01", 70, receipt=receipt)
                proof.observe(loaded, {"at": 3})
                self.assertIsNone(proof.guardian_entry)
                self.assertFalse(loaded.actors or proof.rooms)
                self.assertTrue(proof.action_source(loaded, loaded.offered["line"]))
                self.assertFalse(proof.action_source(loaded, {"kind": "clear", "mode": "clear", "key": "BossHecate01"}))
                if line_pending:
                    proof.observe(loaded, {"at": 4})
                    self.assertEqual(proof.pending[0], intent)
                    self.assertFalse(proof.history)


class CampaignSurvivorExitTest(unittest.TestCase):
    old_intent = dict(request="old-exit", token="c1806", generation="68", kind="exit", key="F_Combat13",
                      id="560576", handler="AttemptUseDoor", survivorSeat="2", survivorActor="102")
    failed = dict(state="failed", reason="downed_primary_room_unavailable", pressed="false",
                  dispatched="false", retryable="false")
    unreachable = {**failed, "reason": "stock_target_unreachable"}
    survivor = dict(mode="survivorUse", survivorSeat="2", survivorActor="102")
    reward = dict(**survivor, kind="interact", key="MetaCurrencyDrop", object="MetaCurrencyDrop",
                  id="2000126", handler="UseConsumableItem", required="true", zeroCosts="Money/0")
    door = dict(**survivor, kind="exit", key="F_PreBoss01", object="ErebusExitDoor",
                handler="AttemptUseDoor", required="false", destinationMode="assigned", destination="F_PreBoss01")

    def payload(self, token, destination, door, receipt=None):
        room = report(complete=True, primary_down=True, map_name="F_Combat05")
        lines = [f"campaignOffer={token} kind=exit key={destination} id={door} object=ErebusExitDoor "
                 f"mode=survivorUse handler=AttemptUseDoor destinationMode=assigned destination={destination} "
                 "survivorSeat=2 survivorActor=102"]
        if receipt is not None:
            ack = {**{field: self.old_intent[field] for field in
                      ("request", "token", "generation", "kind", "key", "survivorSeat", "survivorActor")},
                   **receipt}
            lines.append("campaignAck=old-exit " + " ".join(f"{key}={value}" for key, value in ack.items()))
        return self.frame(room, lines)

    @staticmethod
    def frame(room, lines, *, event_lines=None):
        raw = room.raw
        if event_lines is not None:
            raw = "\n".join(line for line in raw.splitlines() if not line.startswith("campaignEvent="))
            lines = [*event_lines, *lines]
        return dict(snapshot="\n".join(("pid=42 endpoint=127.0.0.1:27780", "campaignBoot=fixture intact=true",
                                         raw, *lines)), players=room.players, authorityStart="1234")

    def memory_journal(self, source):
        with patch.object(Path, "exists", return_value=False):
            journal = Journal(Path("."), dict(runId="fixture", target="main", rooms=None))

        # Exercise real journal validation without a filesystem fixture.
        def add(kind, **fields):
            journal.apply(dict(seq=journal.seq + 1, at=time.time(), runId="fixture", kind=kind, **fields))

        journal.add = add
        journal.evidence.last = Snapshot(source)
        journal.evidence.generation_since = time.time()
        return journal

    def begin(self):
        journal = self.memory_journal(self.payload("c1806", "F_Combat13", "560576"))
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

    def reward_frame(self, *offers, acks=(), required=1, wallet=100, arrived=False, unbound=False):
        source = report(complete=True, primary_down=True, map_name="F_Combat17", required=required)
        room = source
        event_lines = None
        lines = [f"campaignFact=resource key=MetaCurrency value={wallet}",
                 "campaignFact=resource key=Money value=281"]
        if arrived:
            room = report(complete=True, map_name="F_PreBoss01", generation=69, instance=71, unbound=unbound)
            event_lines = [row for row in source.raw.splitlines() if row.startswith("campaignEvent=")]
            event_lines.append("campaignEvent=290 kind=room key=F_PreBoss01 value=loaded map=F_PreBoss01 "
                               "generation=69 night=10 instance=71")
        for offer in offers:
            lines.append(f"campaignOffer={offer['token']} " + " ".join(
                f"{key}={value}" for key, value in offer.items() if key != "token"))
        for ack in acks:
            lines.append(f"campaignAck={ack['request']} " + " ".join(f"{key}={value}" for key, value in ack.items()))
        return self.frame(room, lines, event_lines=event_lines)

    @staticmethod
    def receipt(intent, **fields):
        return dict(**{key: intent[key] for key in ("request", "generation", "token", "kind", "key",
                                                    "survivorSeat", "survivorActor")}, **fields)

    def poll(self, journal, payload, *tokens):
        stage = Mock()
        with self.assertRaises(StopIteration):
            self.drive_until_poll(journal, stage, payload)
        if not tokens:
            stage.call.assert_called_once_with("status")
            return None
        intent, _ = journal.evidence.pending
        self.assertIn(intent["token"], tokens)
        self.assertEqual(stage.call.call_args_list,
                         [call("env", "campaign", intent["request"], "68", intent["token"]), call("status")])
        return intent

    def begin_reward(self):
        initial = self.reward_frame(dict(self.reward, token="axis"))
        journal = self.memory_journal(initial)
        original = self.poll(journal, initial, "axis")
        axis_failed = self.receipt(original, **self.unreachable, zeroCosts="Money/0")
        offered_walk = dict(self.reward, token="walk", survivorNavigation="stock_walk",
                            requiredUseRetryFor=original["request"], resource="MetaCurrency", grantAmount="50")
        walk = self.poll(journal, self.reward_frame(offered_walk, acks=(axis_failed,)), "walk")
        return journal, axis_failed, walk

    def direct_reward(self, axis_failed, walk):
        walk_failed = self.receipt(walk, **self.unreachable, zeroCosts="Money/0", survivorNavigation="stock_walk",
                                   requiredUseRetryFor=axis_failed["request"])
        offer = dict(self.reward, token="use", survivorNavigation="stock_use", requiredUseRoot=axis_failed["request"],
                     requiredUseRetryFor=walk["request"], resource="MetaCurrency", grantAmount="50")
        return offer, (axis_failed, walk_failed)

    def test_blocked_reward_and_door_use_original_sources_and_wait_for_four_rebindings(self):
        journal, axis_failed, walk = self.begin_reward()
        offer, failures = self.direct_reward(axis_failed, walk)
        pickup = self.poll(journal, self.reward_frame(offer, acks=failures), "use")
        self.assertEqual(pickup["id"], "2000126")
        reward_ack = self.receipt(pickup, state="completed", reason="stock_required_use_observed",
                                  survivorNavigation="stock_use", requiredUseRoot=axis_failed["request"],
                                  requiredUseRetryFor=walk["request"], sourceId="2000126", sourceName="MetaCurrencyDrop",
                                  handlerObserved="UseConsumableItem", zeroCosts="Money/0", pressed="false", dispatched="true",
                                  resource="MetaCurrency", resourceBefore="100", resourceAfter="150", resourceDelta="50",
                                  requiredRemoved="true", workerStarted="1", workerReturned="1", workerSettled="true")
        self.poll(journal, self.reward_frame(acks=(*failures, reward_ack)))
        self.assertFalse(journal.evidence.history)
        stock_door = dict(self.door, token="axis-door", id="593700", reward="Shop")
        second_door = dict(self.door, token="other-door", id="593702", reward="StackUpgrade")
        old_door = self.poll(journal, self.reward_frame(stock_door, acks=(*failures, reward_ack),
                                                      required=0, wallet=150), "axis-door")
        door_failed = self.receipt(old_door, **self.unreachable)
        fresh_doors = [dict(door, token=token, survivorNavigation="stock_exit", survivorExitRetryFor=old_door["request"])
                       for door, token in ((stock_door, "c1982"), (second_door, "c1983"))]
        terminal = (*failures, reward_ack, door_failed)
        door = self.poll(journal, self.reward_frame(second_door, *fresh_doors, acks=terminal, required=0, wallet=150),
                         "c1982", "c1983")
        self.assertEqual({row["token"] for row in journal.evidence.policy_view(journal.evidence.last)["offers"]},
                         {"c1982", "c1983"})
        door_ack = self.receipt(door, state="completed", reason="stock_exit_arrival_observed", departureObserved="true",
                               dispatched="true", pressed="false", sourceId=door["id"], sourceName="ErebusExitDoor",
                               handlerObserved="AttemptUseDoor", survivorExitRetryFor=old_door["request"],
                               survivorNavigation="stock_exit", destination="F_PreBoss01", arrivedGeneration="69", arrivedNight="10")
        self.poll(journal, self.reward_frame(acks=(*terminal, door_ack), required=0, wallet=150))
        self.assertEqual(journal.evidence.pending[0], door)
        self.poll(journal, self.reward_frame(acks=(*terminal, door_ack), required=0, wallet=150, arrived=True, unbound=True))
        self.assertEqual(journal.evidence.pending[0], door)
        self.assertNotIn(69, journal.evidence.rooms)
        self.poll(journal, self.reward_frame(acks=(*terminal, door_ack), required=0, wallet=150, arrived=True))
        self.assertIsNone(journal.evidence.pending)
        self.assertEqual(journal.evidence.rooms[69], "F_PreBoss01")
        self.assertEqual([item["request"] for item in journal.evidence.history], [pickup["request"], door["request"]])
        self.assertEqual([item["request"] for item in journal.evidence.failures],
                         [axis_failed["request"], walk["request"], old_door["request"]])

    def test_already_dispatched_reward_approach_does_not_send_stock_use(self):
        journal, axis_failed, walk = self.begin_reward()
        dispatched = self.receipt(walk, state="accepted", dispatched="true")
        self.poll(journal, self.reward_frame(acks=(axis_failed, dispatched)))
        offer, failures = self.direct_reward(axis_failed, walk)
        stage = Mock()
        with self.assertRaisesRegex(Blocked, "stock_target_unreachable"):
            self.drive_until_poll(journal, stage, self.reward_frame(offer, acks=failures))
        stage.call.assert_not_called()
        self.assertEqual(journal.evidence.pending[0], walk)
        self.assertFalse(journal.evidence.history)
