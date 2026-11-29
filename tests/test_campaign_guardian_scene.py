import unittest
from unittest.mock import patch

from tools.campaign.guardian_scene import choose, settled_pickup
from tools.campaign.runner import Blocked


class GuardianSceneTest(unittest.TestCase):
    def test_only_original_parent_drives_a_suspended_clear(self):
        pending = {"kind": "clear", "state": "accepted", "request": "original"}
        frame = {"world": {"variant": "Prometheus", "scoped":"true", "screen":"Dialog", "dialogue":"Outro"},
                 "offers": [], "acks": [pending]}
        children = [{"guardianOffer":token, "key":"Outro", "kind":"advance", "parentRequest":parent}
                    for token, parent in (("c3", "other"), ("c4", "original"))]
        owned = {"c2": {"request":"original"}}
        with patch("tools.campaign.guardian_scene.connections", return_value=[1, 2, 3, 4]):
            frame["offers"] = children
            self.assertEqual(choose(frame, [1, 2, 3, 4], owned), children[1])
            frame["offers"] = children[:1]
            self.assertIsNone(choose(frame, [1, 2, 3, 4], owned))

    def test_pickup_needs_its_actual_source_and_increment(self):
        def view(seq, amount):
            return {"seq":seq, "raw":f"stagePrerequisite=resource key=MixerNBoss requested=0 seeded=0 current={amount} "
                    f"lifetimeCurrent={amount} runGained={amount} runSpent=0"}
        start, end = view(1,0), view(5,1)
        quote = {"id":"7", "handler":"UseConsumableItem", "required":"true"}
        ack = {"kind":"interact", "key":"MixerNBossDrop", "handlerObserved":"UseConsumableItem",
               "sourceName":"MixerNBossDrop", "sourceId":"7", "reason":"stock_use_observed"}
        receipts = [(quote,ack,end,{"seq":4})]
        self.assertEqual(settled_pickup([start,end], receipts, start, "MixerNBoss")[1], end)
        with self.assertRaisesRegex(Blocked, "wallet increment"):
            settled_pickup([start,view(5,0)], receipts, start, "MixerNBoss")
        ack["sourceId"] = "8"
        with self.assertRaisesRegex(Blocked, "original required item"):
            settled_pickup([start,end], receipts, start, "MixerNBoss")
