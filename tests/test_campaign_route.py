"""Offline campaign decision checks using synthetic authority rows."""

from copy import deepcopy
import unittest

from tools.campaign.route import evaluate, next_action


def offer(token, kind, key, **metadata):
    return {"token": token, "kind": kind, "key": key, **metadata}


def fact(kind, key, value="true", **metadata):
    return {"kind": kind, "key": key, "value": value, **metadata}


def view(*offers, room="F_Opening01", facts=(), **world):
    return {
        "world": {"map": room, "night": "1", "generation": "1", "phase": "active",
                  "encounterState": "none", "dream": "false", **world},
        "offers": list(offers), "facts": list(facts), "players": [],
    }


MAIN_END = (
    fact("upgrade", "WorldUpgradeAltRunDoor"),
    fact("upgrade", "WorldUpgradeSurfacePenaltyCure"),
    fact("upgrade", "WorldUpgradeStormStop"),
    fact("upgrade", "WorldUpgradeTimeStop"),
    fact("flag", "TyphonDefeatedWithStormStop"),
    fact("text", "TrueEndingFinale01"),
    fact("flag", "ReachedTrueEnding"),
)
PIN_READY = (*MAIN_END, fact("trait", "BlockDeathKeepsake"),
             fact("requirement", "TrueFatesQuestCanBeCompleted"))


class CampaignRouteTest(unittest.TestCase):
    def action(self, state, token, target="main", history=()):
        snapshot = deepcopy(state)
        self.assertEqual(next_action(state, target, history), {"op": "act", "token": token})
        self.assertEqual(state, snapshot)

    def test_opening_and_wave_tokens_are_live(self):
        state = view(offer("z-early", "clear", "IntroEncounter"),
                     offer("opening-boon", "boon", "HestiaWeaponBoon"))
        self.action(state, "opening-boon")
        history = [{"token": "opening-boon", "generation": "1"}]
        self.action(state, "z-early", history=history)
        history.append({"token": "z-early", "generation": "1"})
        state["offers"].append(offer("second-wave", "clear", "IntroEncounter"))
        self.action(state, "second-wave", history=history)

    def test_completed_combat_waits_for_doors_with_only_unneeded_optional_gathering(self):
        mine = offer("c1321", "interact", "PickaxePoint", mode="use", handler="UsePickaxePoint",
                     optional="true", gathering="true", required="false", resource="OreFSilver", id="560554")
        state = view(mine, room="F_Combat04", hub="false", screen="none", hostiles="0", required="0",
                     encounterState="complete", facts=(fact("upgrade", "WorldUpgradeQuestLog"),
                                                      fact("unlock", "ToolShovel")))
        self.assertEqual(next_action(state, "epilogue", ())["op"], "wait")

        required = deepcopy(state)
        required["world"]["required"] = "1"
        self.assertEqual(next_action(required, "epilogue", ())["op"], "blocked")
        unsupported = deepcopy(state)
        unsupported["offers"].append(offer("unknown", "interact", "MysteryObject", mode="use",
                                            handler="UnsupportedUse", optional="true", gathering="true", required="false"))
        decision = next_action(unsupported, "epilogue", ())
        self.assertEqual(decision["op"], "blocked")
        self.assertIn("interact/MysteryObject", decision["reason"])

        state["offers"].append(offer("c1322", "exit", "F_Combat14", mode="use", handler="AttemptUseDoor",
                                     destinationMode="assigned", destination="F_Combat14", id="560572"))
        self.action(state, "c1322", target="epilogue")

    def test_optional_postcombat_heal_waits_for_real_reward_and_exit(self):
        heal = offer("heal", "interact", "HealDropMinor", mode="use", handler="UseConsumableItem",
                     object="HealDropMinor", id="2000073", required="false", cost="Money/0")
        reward = offer("artemis", "interact", "NPC_Artemis_Field_01", mode="use",
                       handler="UseLoot", required="true")
        door = offer("door", "exit", "F_MiniBoss01", mode="use", handler="AttemptUseDoor",
                     destinationMode="assigned", id="593380")
        state = view(heal, room="F_Combat20", hub="false", screen="none", hostiles="0", required="1",
                     encounterState="complete", inputAllowed="true", heroDead="false",
                     handlingDeath="false", primaryDown="false")
        decision = next_action(state, "main", ())
        self.assertEqual(decision["op"], "wait")
        self.assertIn("required stock rewards", decision["reason"])
        state["offers"].extend((reward, door))
        self.action(state, "artemis")
        state["world"]["required"] = "0"
        state["offers"] = [heal]
        decision = next_action(state, "main", ())
        self.assertEqual(decision["op"], "wait")
        self.assertIn("stock exit", decision["reason"])
        state["offers"].append(door)
        self.action(state, "door")

    def test_arachne_waits_for_exit_with_optional_fabric_and_gathering(self):
        fabric = offer("fabric", "interact", "MetaFabricDrop", mode="use", handler="UseConsumableItem",
                       object="MetaFabricDrop", resource="MetaFabric", id="41", required="false", cost="Money/0")
        harvest = offer("harvest", "interact", "HarvestPoint", mode="use", handler="UseHarvestPoint",
                        optional="true", gathering="true", required="false", resource="PlantFMoly", id="42")
        door = offer("door", "exit", "F_MiniBoss01", mode="use", handler="AttemptUseDoor",
                     destinationMode="assigned", destination="F_MiniBoss01", id="43")
        state = view(fabric, harvest, room="F_Story01", encounter="Story_Arachne_01", encounterState="complete",
                     hub="false", screen="none", hostiles="0", required="0", inputAllowed="true",
                     heroDead="false", handlingDeath="false", primaryDown="false",
                     facts=(fact("resource", "MetaFabric", "6"), fact("resource", "PlantFMoly", "10")))
        self.assertEqual(next_action(state, "main", ())["op"], "wait")
        self.assertEqual(next_action({**state, "offers": [fabric]}, "main", ())["op"], "wait")
        self.action({**state, "offers": [fabric, harvest, door]}, "door")
        self.action({**state, "offers": [{**fabric, "required": "true"}, door]}, "fabric")
        self.action({**state, "facts": [fact("resource", "MetaFabric", "0"), state["facts"][1]]}, "fabric")
        self.action({**state, "facts": [state["facts"][0], fact("resource", "PlantFMoly", "0")]}, "harvest")
        for change in ({"required": "1"}, {"encounter": "GeneratedF"}, {"map": "F_Combat02"}, {"primaryDown": "true"}):
            with self.subTest(world=change):
                changed = {**state, "world": {**state["world"], **change}}
                self.assertEqual(next_action(changed, "main", ())["op"], "blocked")
        for change in ({"cost": "Money/30"}, {"resource": "Unknown"}, {"handler": "UnknownUse"}):
            with self.subTest(offer=change):
                changed = {**state, "offers": [{**fabric, **change}, harvest]}
                self.assertEqual(next_action(changed, "main", ())["op"], "blocked")
        unknown = offer("unknown", "interact", "MysteryObject")
        self.assertEqual(next_action({**state, "offers": [fabric, harvest, unknown]}, "main", ())["op"], "blocked")

    def test_postcombat_heal_wait_keeps_nonmatching_actions_and_states(self):
        heal = offer("heal", "interact", "HealDropMinor", mode="use", handler="UseConsumableItem",
                     object="HealDropMinor", id="2000073", required="false")
        state = view(heal, hub="false", screen="none", hostiles="0", required="0",
                     encounterState="complete", inputAllowed="true", heroDead="false",
                     handlingDeath="false", primaryDown="false")
        self.assertEqual(next_action(state, "main", ())["op"], "wait")
        for change in ({"cost": "Money/30"}, {"handler": "UnknownUse"}, {"id": "none"},
                       {"key": "MysteryHeal", "object": "MysteryHeal"}):
            with self.subTest(offer=change):
                self.assertEqual(next_action({**state, "offers": [{**heal, **change}]}, "main", ())["op"],
                                 "blocked")
        for change in ({"dream": "true"}, {"primaryDown": "true"}, {"handlingDeath": "true"},
                       {"hub": "true"}, {"required": "unknown"}, {"hostiles": "1"},
                       {"screen": "Dialog"}, {"inputAllowed": "false"}):
            with self.subTest(world=change):
                changed = {**state, "world": {**state["world"], **change}}
                self.assertEqual(next_action(changed, "main", ())["op"], "blocked")
        unknown = offer("unknown", "interact", "MysteryObject")
        self.assertEqual(next_action({**state, "offers": [heal, unknown]}, "main", ())["op"], "blocked")
        self.action({**state, "offers": [{**heal, "required": "true"}]}, "heal")

    def test_dialogue_is_advanced_during_presentation(self):
        state = view(offer("continue-live", "advance", "TrueEndingFinale01"),
                     offer("clear-old", "clear", "BossChronos01"),
                     phase="presentation")
        self.action(state, "continue-live")
        state["offers"].pop(0)
        self.assertEqual(next_action(state, "main", ())["op"], "wait")

    def test_menu_choices_remain_usable_in_a_presentation(self):
        state = view(offer("live-button", "recipe", "WorldUpgradeQuestLog"),
                     offer("premature-exit", "exit", "Hub_PreRun"),
                     phase="presentation", room="Hub_Main")
        self.action(state, "live-button")
        state["offers"].pop(0)
        self.assertEqual(next_action(state, "main", ())["op"], "wait")

    def test_selene_advances_stock_dialogue_then_selects_a_live_spell(self):
        state = view(offer("cast-b", "spell", "Polymorph"),
                     offer("cast-a", "spell", "Potion"),
                     offer("continue", "advance", "SeleneFirstPickUp"),
                     phase="presentation", room="F_Combat03")
        self.action(state, "continue")
        state["offers"].pop()
        self.action(state, "cast-b")
        state["offers"].reverse()
        self.action(state, "cast-b")
        history = [{"token": "cast-b", "generation": "1"}]
        self.action(state, "cast-a", history=history)

    def test_shared_dialogue_choice_is_deterministic(self):
        state = view(offer("accept", "choice", "Choice_MorosAccept"),
                     offer("decline", "choice", "Choice_MorosDecline"), phase="presentation")
        self.action(state, "decline", "epilogue")

    def test_surface_trial_is_scheduled_after_moros_second_appearance(self):
        lower = offer("ordinary-lower", "interact", "UseEscapeDoor", route="underworld")
        upper = offer("ordinary-upper", "interact", "UseEscapeDoor", route="surface")
        state = view(upper, lower, room="Hub_PreRun",
                     facts=[fact("upgrade", "WorldUpgradeAltRunDoor")])
        self.action(state, "ordinary-lower")
        state["facts"].append(fact("text", "MorosSecondAppearance"))
        self.action(state, "ordinary-upper")

    def test_uncured_surface_returns_to_underworld_to_collect_plants(self):
        state = view(
            offer("lower", "exit", "F_Opening03", route="underworld"),
            offer("upper", "exit", "N_Opening01", route="surface"),
            facts=(fact("upgrade", "WorldUpgradeAltRunDoor"),
                   fact("text", "MorosGrantsSurfacePenaltyCure01"),
                   fact("resource", "PlantNMoss", "2")),
            room="Hub_PreRun",
        )
        self.action(state, "lower")

    def test_dream_departure_is_never_a_campaign_fallback(self):
        state = view(offer("dream-plaque", "exit", "UseDreamRunDoor", route="dream"),
                     room="Hub_PreRun")
        self.assertNotEqual(next_action(state, "epilogue", ())["op"], "act")

    def test_quest_detail_is_selected_before_closing_log(self):
        state = view(offer("close", "close", "QuestLog"),
                     offer("read", "questView", "QuestUnlockMoros"))
        self.action(state, "read")
        state["facts"].append(fact("questViewed", "QuestUnlockMoros"))
        self.action(state, "close")

    def test_recipe_requires_a_live_affordable_choice(self):
        state = view(offer("too-expensive", "recipe", "WorldUpgradeStormStop", affordable="false"),
                     offer("leave-menu", "close", "GhostAdmin"),
                     facts=(fact("resource", "MixerIBoss", "9"),), room="Hub_Main")
        self.action(state, "leave-menu")
        state["offers"].append(offer("time-spell", "recipe", "WorldUpgradeTimeStop"))
        self.action(state, "time-spell")

    def test_menu_can_reopen_after_a_successful_purchase(self):
        state = view(offer("opener-again", "interact", "GhostAdmin"),
                     offer("go-east", "exit", "Hub_PreRun"), room="Hub_Main")
        history = [offer("last-open", "interact", "GhostAdmin", generation="1")]
        self.action(state, "go-east", history=history)
        history.append(offer("cast", "recipe", "WorldUpgradeGarden", generation="1"))
        self.action(state, "opener-again", history=history)

    def test_browse_quest_log_until_new_page_options_are_exhausted(self):
        state = view(offer("scroll-next", "browse", "QuestLogScrollDown", id="12",
                           offset="2", handler="QuestLogScrollDown"),
                     offer("done-browsing", "close", "QuestLog"),
                     phase="presentation", room="Hub_Main", screen="QuestLog")
        history = [offer("scroll-old", "browse", "QuestLogScrollDown", id="12", offset="1",
                         generation="1", before={"screen": "QuestLog"})]
        self.action(state, "scroll-next", history=history)
        history.append(offer("accepted", "browse", "QuestLogScrollDown", id="12", offset="2",
                             generation="1", before={"screen": "QuestLog"}))
        self.action(state, "done-browsing", history=history)

    def test_live_chaos_offer_can_be_prioritized_for_thalamus(self):
        state = view(offer("chaos-now", "exit", "Chaos_Intro"),
                     offer("ordinary", "exit", "F_Combat02"))
        self.action(state, "chaos-now")
        state["facts"].append(fact("upgrade", "WorldUpgradeSurfacePenaltyCure"))
        self.action(state, "ordinary")

    def test_collects_earned_mythic_after_storm_stop(self):
        state = view(offer("palace", "exit", "Q_PostBoss01"),
                     offer("actual-mythic-drop", "interact", "MixerMythicDrop"),
                     room="Q_Boss01", facts=[fact("upgrade", "WorldUpgradeStormStop")])
        self.action(state, "actual-mythic-drop")

    def test_palace_uses_reoffered_talk_before_the_live_return_object(self):
        repeat = "ZeusPalaceMeetingRepeatable01"
        state = view(offer("king", "dialogue", repeat, npc="NPC_Zeus_Story_01"),
                     room="Q_Story01", facts=(fact("text", repeat),),
                     encounterState="active", encounter="Story_Palace_01")
        history = [offer("prior-night", "dialogue", repeat, generation="0")]
        self.action(state, "king", history=history)
        history.append(offer("king", "dialogue", repeat, generation="1"))
        state["offers"] = [
            offer("apollo", "dialogue", "ApolloPalacePostZeusChat01", npc="NPC_Apollo_Story_01"),
            offer("wrong-object", "interact", "EndRunBoon", id="999",
                  handler="UseDummyLoot", purpose="palaceReturn"),
        ]
        self.action(state, "apollo", history=history)
        state["offers"].append(offer("native-return", "interact", "EndRunBoon", id="792347",
                                     handler="UseDummyLoot", purpose="palaceReturn"))
        self.action(state, "native-return", history=history)
        state["offers"] = [offer("continue", "advance", "PalaceBoonExitRepeatable01")]
        state["world"]["phase"] = "presentation"
        self.action(state, "continue", history=history)
        self.assertFalse(evaluate(state, "main", history)["milestones"]["Typhon"]["complete"])

    def test_underworld_restored_house_preserves_the_live_family_choices(self):
        state = view(offer("free-family", "interact", "UseFamilyRescue", required="true",
                           id="774464", handler="FamilyRescuePresentation"),
                     room="I_DeathAreaRestored", encounterState="active",
                     encounter="Story_DeathAreaRestored")
        self.action(state, "free-family")
        state["offers"] = [offer("house-talk", "dialogue", "AchillesTrueEnding01")]
        self.action(state, "house-talk")
        state["offers"] = [offer("last-talk", "dialogue", "SeleneTrueEnding01")]
        self.action(state, "last-talk")
        self.assertFalse(evaluate(state, "main", ())["milestones"]["credits_finished"]["complete"])

    def test_ephyra_clears_a_live_wave_before_its_stock_pylon_objective(self):
        state = view(offer("pylon-now", "objective", "SoulPylon", required="true", id="21"),
                     offer("combat-clear", "clear", "EphyraEncounter"),
                     offer("exit", "exit", "N_Hub01"),
                     room="N_Combat01", encounterState="active")
        self.action(state, "combat-clear")
        history = [{"token": "combat-clear", "generation": "1"}]
        self.action(state, "pylon-now", history=history)
        history.append({"token": "pylon-now", "generation": "1"})
        state["world"]["encounterState"] = "complete"
        self.action(state, "exit", history=history)

    def test_active_encounter_waits_through_zero_hostile_spawn_gap(self):
        state = view(offer("c76", "interact", "HarvestPoint", resource="PlantFMoly",
                           required="false", handler="UseHarvestPoint", id="557873"),
                     offer("c77", "interact", "ManaFountain", required="false"),
                     room="F_Opening01", night="2", generation="5", hostiles="0",
                     encounter="FCastTutorialFight", encounterState="active", wave="1")
        self.assertEqual(next_action(state, "epilogue", ())["op"], "wait")
        state["world"]["hostiles"] = "10"
        state["offers"].append(offer("clear-guards", "clear", "FCastTutorialFight"))
        self.action(state, "clear-guards", "epilogue")
        state["offers"].pop()
        state["world"].update(hostiles="0", encounterState="complete")
        self.action(state, "c76", "epilogue")

    def test_active_encounter_preserves_required_pickup_and_proximity(self):
        state = view(offer("moly", "interact", "HarvestPoint", resource="PlantFMoly"),
                     offer("pick-up", "interact", "DemeterUpgrade", required="true"),
                     encounterState="active", hostiles="0")
        self.action(state, "pick-up")
        state["offers"].pop()
        state["offers"].append(offer("approach", "move", "PortalWithinDistance",
                                     required="true", mode="proximity"))
        self.action(state, "approach")

    def test_guardian_evidence_ignores_dream_phase_and_wrong_encounter(self):
        state = view(room="I_Boss01", encounter="BossChronos01", encounterState="active")
        scope = {"map": "I_Boss01", "generation": "1", "night": "1"}
        state["events"] = [
            {**scope, "kind": "bossPhase", "key": "Chronos", "value": "2", "dream": "false"},
            {**scope, "kind": "encounter", "key": "BossChronos01",
             "value": "complete", "dream": "true"},
            {"kind": "encounter", "map": "F_Boss01", "key": "BossHecateMissing",
             "value": "complete", "dream": "false"},
        ]
        milestones = evaluate(state, "main", ())["milestones"]
        self.assertFalse(milestones["Chronos"]["complete"])
        self.assertFalse(milestones["Hecate"]["complete"])
        history = [{"before": dict(state["world"])}]
        state["world"]["encounterState"] = "complete"
        self.assertFalse(evaluate(state, "main", ())["milestones"]["Chronos"]["complete"])
        boss = evaluate(state, "main", history)["milestones"]["Chronos"]
        self.assertTrue(boss["complete"])
        self.assertEqual(boss["evidence"]["phases"], [{"unit": "Chronos", "value": "2"}])

    def test_fresh_opening_allows_stock_default_decoration_upgrades(self):
        state = view()
        state["boot"] = {"source": "new-game", "fresh": "true", "intact": "true",
                         "illegal": "false", "map": "F_Opening01",
                         "runs": "0", "questFlags": "0",
                         "stockWorldUpgrades": "29", "nonDefaultWorldUpgrades": "0"}
        self.assertTrue(evaluate(state, "main", ())["milestones"]["fresh_opening"]["complete"])
        state["boot"]["nonDefaultWorldUpgrades"] = "1"
        self.assertFalse(evaluate(state, "main", ())["milestones"]["fresh_opening"]["complete"])

    def test_credits_flag_is_required_and_epilogue_is_separate(self):
        state = view(facts=MAIN_END[:-1], room="EndCredits01", phase="credits")
        self.assertEqual(next_action(state, "main", ())["op"], "wait")
        state = view(facts=MAIN_END, room="Hub_Main")
        self.assertEqual(next_action(state, "main", ())["op"], "done")
        self.assertNotEqual(next_action(state, "epilogue", ())["op"], "done")

    def test_pin_rack_and_equip_wait_for_native_fates_eligibility(self):
        rack = offer("rack", "interact", "GiftRack")
        pin = offer("equip-pin", "equip", "BlockDeathKeepsake")
        exit_ = offer("leave", "exit", "F_Opening01", route="underworld")
        close = offer("close", "close", "GiftRack")
        ready = fact("requirement", "TrueFatesQuestCanBeCompleted")
        early = fact("requirement", "TrueFatesQuestCanBeCompleted", "false")
        for facts in ((), (early,)):
            self.action(view(rack, exit_, room="Hub_Main", facts=facts), "leave", target="epilogue")
            self.action(view(pin, close, room="Hub_Main", facts=facts, phase="presentation"), "close", target="epilogue")
        self.action(view(rack, exit_, room="Hub_Main", facts=(*MAIN_END, ready)), "rack", target="epilogue")
        self.action(view(pin, close, room="Hub_Main", facts=(*MAIN_END, ready), phase="presentation"),
                    "equip-pin", target="epilogue")
        self.action(view(pin, close, room="Hub_Main", facts=(ready,), phase="presentation"), "close")

    def test_pin_preserves_enemies_until_real_block_death(self):
        state = view(offer("kill", "clear", "WaveG"), room="G_Combat01",
                     facts=PIN_READY, usedBlockDeath="false", encounterState="active")
        self.assertEqual(next_action(state, "epilogue", ())["op"], "wait")
        state["offers"].append(offer("enemy-approach", "expose", "WaveG"))
        self.action(state, "enemy-approach", "epilogue")
        state["world"]["usedBlockDeath"] = "true"
        self.action(state, "kill", "epilogue")

    def test_pin_allows_required_initial_loot_before_hostiles_spawn(self):
        state = view(offer("initial-boon", "interact", "DemeterUpgrade", required="true"),
                     room="F_Opening01", facts=PIN_READY, usedBlockDeath="false",
                     encounterState="active", hostiles="0")
        self.action(state, "initial-boon", "epilogue")

    def test_opening_required_native_dialogue_unblocks_the_reward_before_combat(self):
        hermes = offer("talk", "dialogue", "HermesFirstPickUp", mode="use", handler="UseNPC", required="true",
                       npc="NPC_Hermes_01", object="NPC_Hermes_01", id="1000001")
        fountain = offer("fountain", "interact", "ManaFountain", required="false")
        state = view(fountain, hermes, room="F_Opening03", hub="false", screen="none", inputAllowed="true",
                     encounter="OpeningGeneratedF", encounterState="active", hostiles="0", wave="none", required="1",
                     usedBlockDeath="false")
        self.action(state, "talk", "epilogue")
        self.action({**state, "facts": list(PIN_READY)}, "talk", "epilogue")

        clear = offer("wave", "clear", "OpeningGeneratedF")
        combat = {**state, "offers": [hermes, clear], "world": {**state["world"], "hostiles": "2", "wave": "1"}}
        self.action(combat, "wave", "epilogue")
        self.assertEqual(next_action({**combat, "facts": list(PIN_READY)}, "epilogue", ())["op"], "wait")
        expose = offer("pin", "expose", "OpeningGeneratedF")
        self.action({**combat, "offers": [hermes, clear, expose], "facts": list(PIN_READY)}, "pin", "epilogue")

        for changed in ({"required": "false"}, {"handler": "OtherUse"}, {"id": "none"},
                        {"npc": "NPC_Other"}, {"cost": "Money/1"}):
            with self.subTest(offer=changed):
                unsafe = {**state, "offers": [fountain, {**hermes, **changed}]}
                self.assertEqual(next_action(unsafe, "epilogue", ())["op"], "wait")
        for changed in ({"wave": "1"}, {"hostiles": "1"}, {"required": "0"}, {"dream": "true"}):
            with self.subTest(world=changed):
                unsafe = {**state, "world": {**state["world"], **changed}}
                self.assertEqual(next_action(unsafe, "epilogue", ())["op"], "wait")

        loot = offer("loot", "interact", "HermesUpgrade", required="true", handler="UseLoot")
        self.action({**state, "offers": [fountain, loot]}, "loot", "epilogue")
        player_boon = offer("hasty", "boon", "SprintShieldBoon", mode="notify")
        self.action({**state, "offers": [player_boon]}, "hasty", "epilogue")

    def test_pin_timer_expires_only_for_the_third_consecutive_room_in_g(self):
        prior = [
            fact("roomHistory", "8", "F_Boss01", usedBlockDeath="true"),
            fact("roomHistory", "9", "G_Combat01", usedBlockDeath="true"),
        ]
        state = view(offer("kill", "clear", "WaveG"), room="G_Combat02",
                     facts=(*PIN_READY, *prior), usedBlockDeath="true", encounterState="active")
        result = next_action(state, "epilogue", ())
        self.assertEqual(result["op"], "wait")
        self.assertIn("third", result["reason"])
        state["facts"].append(fact("roomHistory", "10", "G_Shop01", usedBlockDeath="false"))
        self.action(state, "kill", "epilogue")

    def test_fates_turn_in_uses_real_quest_offer(self):
        state = view(offer("unrelated", "quest", "QuestOther"),
                     offer("ready-fates", "claim", "QuestRescueFatesTrue"),
                     room="Hub_Main", facts=(*MAIN_END, fact("text", "FatesEpilogue01")))
        self.action(state, "ready-fates", "epilogue")
        state["offers"].clear()
        report = evaluate(state, "epilogue", ())
        self.assertTrue(report["milestones"]["fates_epilogue"]["complete"])
        self.assertFalse(report["milestones"]["fates_turn_in"]["complete"])
        self.assertEqual(report["next_action"]["op"], "wait")
        state["facts"].append(fact("quest", "QuestRescueFatesTrue", "CashedOut"))
        self.assertEqual(next_action(state, "epilogue", ())["op"], "done")


if __name__ == "__main__":
    unittest.main()
