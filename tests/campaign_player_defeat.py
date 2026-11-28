"""Offline Campaign orchestration of the existing native stage player defeat."""

from contextlib import redirect_stdout
from io import StringIO
import json
from pathlib import Path
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "tools" / "campaign"))
import runner


def stage_view(generation=4, *, phase="active", map_name="F_Combat03", actor="40002", receipt=""):
    seats = []
    players = []
    for seat in range(1, 5):
        name = "Player" + chr(64 + seat)
        target = actor if seat == 2 else str(40000 + seat)
        players.append(dict(requestedSeat=seat, requestedName=name, name=name, managed="joined",
                            assigned=str(seat), connection=f"{seat:032x}"))
        seats.extend((f"stageSeat={seat} reserved=true connected=true actor={target} inputBound=true eligible=true",
                      f"hero id={target} seat={seat} alive=true hp=30/30"))
    raw = "\n".join([
        "pid=420 endpoint=127.0.0.1:27780", "campaignBoot=fresh-campaign intact=true",
        f"campaignWorld=1 map={map_name} generation={generation} instance={generation} night=2 "
        f"phase={phase} hub={'true' if map_name == 'Hub_Main' else 'false'} screen=none",
        f"stage=Campaign map={map_name} mapGeneration={generation} instance={generation} "
        "partyReady=true roomReady=true saveDisabled=true",
        f"stagePlayerDefeatScope=1 ready=true map={map_name} generation={generation} night=2 livingSeats=1/2/3/4",
        *seats, receipt,
    ])
    return dict(snapshot=raw, authorityStart="639314587587024555", players=players,
                preset="Campaign", canAct=True, driverOwned=True)


class ManagedDefeat(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.store = Path(temporary.name)
        self.directory = self.store / ".campaign" / "proof"
        self.directory.mkdir(parents=True)
        self.owner = dict(id="proof", schema=1, runId="0" * 32)
        self.path = self.directory / "player-defeat.json"
        self.current = runner.Snapshot(stage_view())
        self.calls = []
        self.proof = SimpleNamespace(room_events={}, history=[])
        self.journal = SimpleNamespace(defeat_path=self.path, directory=self.directory, owner=self.owner,
                                       evidence=self.proof, publish=lambda *_: None)

    def write_request(self):
        runner.atomic_json(self.path, dict(request="a" * 32, runId=self.owner["runId"], identity=self.current.identity,
                           members=self.current.members, room=runner.defeat_room(self.current),
                           seat="2", actor="40002", state="requested"))

    def call(self, op, *words):
        self.calls.append((op, *words))
        if op == "env":
            self.assertEqual(runner.read_defeat(self.path)["state"], "submitting")
            return {"message": f"queued env kill-player {words[1]} 4 2 40002"}
        return stage_view()

    def tick(self, snapshot=None, idle=True):
        return runner.drive_player_defeat(SimpleNamespace(call=self.call), self.journal, "fixture",
                                          snapshot or self.current, idle)

    def receipt(self, *, worker="returned", result="down", revive="none", arrival="none", generation="none"):
        return (f"stagePlayerDefeat={'a' * 32} seat=2 actor=40002 map=F_Combat03 generation=4 night=2 "
                f"worker={worker} result={result} hpBefore=30 hpAfter=0 revival={revive} revivedActor=none "
                f"arrival={arrival} arrivalGeneration={generation}")

    def test_busy_then_one_dispatch_and_observed_down_and_return(self):
        self.assertFalse(self.tick())
        self.write_request()
        self.assertFalse(self.tick(idle=False))
        self.assertEqual(self.calls, [])
        self.assertTrue(self.tick())
        self.assertTrue(self.tick())  # A native receipt is still pending; never resend.
        self.assertEqual(self.calls, [("env", "kill-player", "a" * 32)])
        self.assertEqual(runner.read_defeat(self.path)["state"], "queued")
        self.assertFalse(self.tick(runner.Snapshot(stage_view(receipt=self.receipt()))))
        self.assertEqual(runner.read_defeat(self.path)["receipt"]["result"], "down")
        self.proof.room_events[5] = dict(key="Hub_Main", map="Hub_Main", night="2", instance="5")
        arrival = self.receipt(arrival="Hub_Main", generation="5")
        self.assertFalse(self.tick(runner.Snapshot(stage_view(5, map_name="Hub_Main", phase="retired", receipt=arrival))))
        self.assertEqual(runner.read_defeat(self.path)["receipt"]["arrival"], "Hub_Main")
        self.assertEqual(self.proof.history, [])

    def test_stale_generation_or_actor_never_sends(self):
        for snapshot in (stage_view(generation=5), stage_view(actor="99999")):
            self.write_request()
            self.assertFalse(self.tick(runner.Snapshot(snapshot)))
            self.assertEqual(runner.read_defeat(self.path)["state"], "expired")
        self.assertEqual(self.calls, [])

    def test_native_return_waits_for_four_rebound_actors(self):
        self.write_request()
        self.assertTrue(self.tick())
        self.proof.room_events[5] = dict(key="Hub_Main", map="Hub_Main", night="2", instance="5")
        early = stage_view(5, map_name="Hub_Main", phase="retired",
                           receipt=self.receipt(arrival="Hub_Main", generation="5"))
        incomplete = {**early, "snapshot": early["snapshot"].replace("partyReady=true", "partyReady=false")}
        self.assertTrue(self.tick(runner.Snapshot(incomplete)))
        self.assertEqual(runner.read_defeat(self.path)["state"], "queued")
        self.assertFalse(self.tick(runner.Snapshot(early)))
        self.assertEqual(runner.read_defeat(self.path)["receipt"]["arrival"], "Hub_Main")

    def test_ambiguous_send_not_replayed_even_after_restart(self):
        self.write_request()
        with patch.object(self, "call", side_effect=runner.Blocked("transport lost")):
            with self.assertRaises(runner.Blocked):
                self.tick()
        self.assertEqual(runner.read_defeat(self.path)["state"], "submitting")
        self.assertTrue(self.tick())
        self.assertFalse(self.tick(runner.Snapshot(stage_view(5))))
        self.assertEqual(runner.read_defeat(self.path)["state"], "unconfirmed")
        self.assertEqual(self.calls, [])

    def test_public_request_is_read_only_to_game_and_requires_a_living_seat(self):
        runner.atomic_json(self.directory / "owner.json", self.owner)
        runner.atomic_json(self.directory / "status.json",
                           dict(runId=self.owner["runId"], status="running", managedPlayerDefeat=True))
        args = SimpleNamespace(id="proof", store=self.store, seat="2", generation="4")
        with patch.object(runner, "Stage") as stage:
            stage.return_value.__enter__.return_value.call.side_effect = self.call
            with self.assertRaisesRegex(runner.Blocked, "no longer running"):
                runner.request_player_defeat(args)
            self.assertFalse(self.path.exists())
            with runner.writer_lock(self.directory), redirect_stdout(StringIO()) as output:
                args.seat = "5"
                with self.assertRaisesRegex(runner.Blocked, "no current living combat actor"):
                    runner.request_player_defeat(args)
                args.seat = "2"
                args.generation = "3"
                with self.assertRaisesRegex(runner.Blocked, "generation changed"):
                    runner.request_player_defeat(args)
                args.generation = "4"
                self.assertEqual(runner.request_player_defeat(args), 0)
                with self.assertRaisesRegex(runner.Blocked, "already pending"):
                    runner.request_player_defeat(args)
        self.assertTrue(all(call == ("status",) for call in self.calls))
        self.assertEqual(json.loads(output.getvalue())["state"], "requested")


if __name__ == "__main__":
    unittest.main()
