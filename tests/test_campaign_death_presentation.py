"""Exercise the runner's death dialogue proof without starting a Campaign stage."""

import unittest

from tools.campaign.runner import Blocked, Evidence, Snapshot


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
