"""Select the next live stock action in an isolated Campaign world."""

BOSS_ROOMS = {
    "Hecate": ("F_Boss01", "F_Boss02"),
    "Scylla": ("G_Boss01", "G_Boss02"),
    "Cerberus": ("H_Boss01", "H_Boss02"),
    "Chronos": ("I_Boss01",),
    "Polyphemus": ("N_Boss01", "N_Boss02"),
    "Eris": ("O_Boss01", "O_Boss02"),
    "Prometheus": ("P_Boss01",),
    "Typhon": ("Q_Boss01", "Q_Boss02"),
}
BOSS_ENCOUNTERS = {
    "Hecate": ("BossHecate01", "BossHecate02"),
    "Scylla": ("BossScylla01", "BossScylla02"),
    "Cerberus": ("BossInfestedCerberus01", "BossInfestedCerberus02"),
    "Chronos": ("BossChronos01", "BossChronos02"),
    "Polyphemus": ("BossPolyphemus01", "BossPolyphemus02"),
    "Eris": ("BossEris01", "BossEris02"),
    "Prometheus": ("BossPrometheus01", "BossPrometheus02"),
    "Typhon": ("BossTyphonHead01", "BossTyphonHead02"),
}

SURFACE_DOOR = "WorldUpgradeAltRunDoor"
SURFACE_CURE = "WorldUpgradeSurfacePenaltyCure"
STORM_STOP = "WorldUpgradeStormStop"
TIME_STOP = "WorldUpgradeTimeStop"
FATES_QUEST = "QuestRescueFatesTrue"
PIN = "BlockDeathKeepsake"
FATES_PIN_REQUIREMENT = "TrueFatesQuestCanBeCompleted"

SURFACE_ROUTE_TEXT = (
    "HecateAboutHermes01", "HecateBossAboutHermes02",
    "MorosGrantsSurfacePenaltyCure01",
)
MAIN_TEXT = (
    *SURFACE_ROUTE_TEXT, "MorosGrantsQuestLog", "MorosSecondAppearance",
    "HecateAboutStormStop01", "HecateAboutTyphonFight03", "HecateAboutTyphonFight03_B",
    "TrueEndingFinale01", "ZeusPalaceAboutTyphonDeath01",
)
PALACE_NPCS = {
    "NPC_Zeus_Story_01", "NPC_Chronos_02", "NPC_Demeter_Story_01", "NPC_Apollo_Story_01",
}
RESTORED_HOUSE_TEXT = {
    "ZagreusTrueEnding01", "AchillesTrueEnding01", "CerberusTrueEnding01",
    "PersephoneTrueEnding01", "HadesTrueEnding01", "SeleneTrueEnding01",
}
FATES_UNDERWORLD_TEXT = (
    "MorosPostTrueEnding02", "NeoChronosAboutFates01",
    "ChaosAboutChronosNightmare01", "ChaosAboutChronosNightmare01_B",
)
FATES_SURFACE_TEXT = (
    "HeraclesFieldAboutFates01", "PrometheusAboutMortals01", "PrometheusAboutFates02",
)
FATES_HUB_TEXT = (
    "MorosAboutEpilogueProgress01", "MorosTaverna02", "HecateFishing02",
    "HecateBathHouseEpilogue01",
)
MAIN_RECIPES = (
    STORM_STOP, TIME_STOP, SURFACE_CURE, SURFACE_DOOR, "WorldUpgradeToolsShop",
    "WorldUpgradeQuestLog", "WorldUpgradeGarden", "WorldUpgradeMixerShadow",
    "WorldUpgradeMarket", "WorldUpgradeMorosUnlock",
)
FATES_RECIPES = (
    "WorldUpgradeGiftsShop", "WorldUpgradeBathHouse", "WorldUpgradeTaverna",
    "WorldUpgradeFishingPoint",
)
GROW = {
    "PlantFNightshadeSeed": "PlantFNightshade",
    "PlantChaosThalamusSeed": "PlantChaosThalamus",
    "PlantNGarlicSeed": "PlantNGarlic",
    "PlantGCattailSeed": "PlantGCattail",
}
MATERIAL_BIOMES = {
    "PlantFMoly": "F", "OreFSilver": "F", "PlantFNightshade": "F",
    "PlantGLotus": "G", "PlantGCattail": "G", "PlantChaosThalamus": "F",
    "PlantNMoss": "N", "PlantNGarlic": "N", "OreNBronze": "N",
    "PlantODriftwood": "O",
}
MAIN_OBJECTS = {
    "DreamBed01", "HadesSpear01", "NightMirror01",
    "FieldsRewardCage", "FieldsRewardFinder",
    "ShipsSteeringWheel", "ShipsSteeringWheelLeft", "ShipsSteeringWheelRight",
}
MENU_OBJECTS = {
    "GhostAdmin", "QuestLog", "HubGardenPlot", "Market", "WeaponShop", "GiftRack",
}
MENU_PROGRESS = {
    "GhostAdmin": {"recipe"},
    "QuestLog": {"quest", "questView"},
    "HubGardenPlot": {"plant"},
    "Market": {"buy"},
    "WeaponShop": {"craft"},
    "GiftRack": {"equip"},
}
REWARD_RESOURCES = {"GiftDrop": "GiftPoints"}
GIFT_PREFIXES = (
    "MorosGift", "MorosBathHouse", "MorosFishing", "MorosTaverna",
    "HecateGift", "HecateBathHouse", "HecateFishing", "HecateTaverna",
    "HeraclesGift",
)


def _number(value):
    try:
        return int(value)
    except (ValueError, TypeError):
        return None


def _fact_values(view):
    return {(row["kind"], row["key"]): row["value"] for row in view["facts"]}


def _reward_resource(key):
    return REWARD_RESOURCES.get(key, key.removesuffix("Drop").removesuffix("Big"))


def _encounters(view, history):
    """Yield observed encounter states with their native room and night scope."""
    observed = []
    for action in history:
        observed.extend((action.get("before", {}), action.get("after", {})))
    observed.append(view["world"])
    for world in observed:
        if world.get("dream") == "false" and world.get("encounterState") in {"active", "complete"}:
            yield world

    for event in view.get("events", ()):
        if (event.get("kind") == "encounter" and event.get("value") in {"active", "complete"}
                and event.get("dream") == "false"):
            yield {**event, "encounter": event.get("key"), "encounterState": event["value"]}


def _boss_clear(name, observations, events):
    fields = ("map", "night", "generation", "encounter")
    def scope(row):
        return tuple(row.get(field) for field in fields)

    active = {scope(row) for row in observations if row["encounterState"] == "active"}
    for row in observations:
        room, night, generation, encounter = scope(row)
        if (row["encounterState"] != "complete"
                or room not in BOSS_ROOMS[name] or encounter not in BOSS_ENCOUNTERS[name]
                or (night in {None, "none"} or generation in {None, "none"})
                or scope(row) not in active):
            continue
        phases = [
            {"unit": event["key"], "value": event["value"]}
            for event in events if event.get("kind") == "bossPhase"
            and event.get("map") == room and event.get("night") == night
            and event.get("generation") == generation
        ]
        return {"map": room, "night": night, "generation": generation,
                "encounter": encounter, "states": ["active", "complete"], "phases": phases}
    return None


def _milestones(view, history, facts):
    evidence = {}

    def fact(name, kind, key, expected="true"):
        actual = facts.get((kind, key))
        evidence[name] = {
            "complete": actual == expected,
            "evidence": {"kind": kind, "key": key, "value": actual},
        }

    events = view.get("events", ())
    observations = tuple(_encounters(view, history))
    boot = view.get("boot", {})
    fresh = (boot.get("source") == "new-game" and boot.get("fresh") == "true"
             and boot.get("illegal") == "false"
             and boot.get("intact") == "true" and boot.get("map") == "F_Opening01"
             and boot.get("runs") == boot.get("questFlags") == "0"
             and boot.get("nonDefaultWorldUpgrades") == "0")
    evidence["fresh_opening"] = {"complete": fresh, "evidence": boot or None}
    for name in BOSS_ROOMS:
        observation = _boss_clear(name, observations, events)
        evidence[name] = {"complete": observation is not None, "evidence": observation}
    fact("surface_open", "upgrade", SURFACE_DOOR)
    fact("surface_curse_witnessed", "text", "MorosGrantsSurfacePenaltyCure01")
    fact("surface_cured", "upgrade", SURFACE_CURE)
    fact("spear_used", "use", "HadesSpear01")
    fact("storm_stop", "upgrade", STORM_STOP)
    fact("typhon_after_storm_stop", "flag", "TyphonDefeatedWithStormStop")
    fact("time_stop", "upgrade", TIME_STOP)
    fact("finale", "text", "TrueEndingFinale01")
    fact("credits_finished", "flag", "ReachedTrueEnding")
    fact("fates_dialogue", "text", "FatesEpilogue01")
    fact("fates_turn_in", "quest", FATES_QUEST, "CashedOut")
    evidence["fates_epilogue"] = {
        "complete": evidence["credits_finished"]["complete"] and evidence["fates_dialogue"]["complete"],
        "evidence": {"credits": evidence["credits_finished"]["evidence"],
                     "dialogue": evidence["fates_dialogue"]["evidence"]},
    }
    return evidence


def _needs(facts, epilogue):
    """Planning thresholds. Authority alone decides whether a recipe is offered."""
    needs = {}

    def missing(key):
        return facts.get(("upgrade", key)) != "true"

    def need(**materials):
        for material, count in materials.items():
            needs[material] = needs.get(material, 0) + count

    def deficit(key):
        stock = _number(facts.get(("resource", key))) or 0
        return max(0, needs.get(key, 0) - stock)

    if missing(SURFACE_DOOR):
        need(PlantFMoly=3, MixerFBoss=1, MixerShadow=1)
        if facts.get(("resource", "MixerShadow")) in (None, "0"):
            need(MetaFabric=3, MetaCardPointsCommon=30, MemPointsCommon=30)
    if missing(SURFACE_CURE):
        need(PlantGLotus=2, PlantFNightshade=2, PlantNMoss=2, PlantChaosThalamus=2)
    if missing("WorldUpgradeToolsShop"):
        need(PlantFMoly=1)
    if missing("WorldUpgradeQuestLog"):
        need(PlantFMoly=2, MetaCardPointsCommon=2, OreFSilver=1)
    if facts.get(("unlock", "ToolShovel")) != "true":
        need(OreFSilver=8)
    if facts.get(("unlock", "ToolPickaxe")) != "true":
        need(MetaCardPointsCommon=1)
    if missing("WorldUpgradeGarden"):
        need(PlantFMoly=1)
    if missing("WorldUpgradeMarket"):
        need(MetaCurrency=10)
    if missing("WorldUpgradeMorosUnlock"):
        need(PlantFNightshade=1, MetaFabric=3)
    if missing(STORM_STOP):
        need(MixerIBoss=1, MixerQBoss=4, HadesSpearPoints=1)
    if missing(TIME_STOP):
        need(MixerIBoss=7, MixerMythic=1)
    if epilogue:
        if missing("WorldUpgradeGiftsShop"):
            need(MetaCurrency=60)
        if missing("WorldUpgradeBathHouse"):
            need(PlantFMoly=2, PlantGLotus=2, PlantFNightshade=2)
        if missing("WorldUpgradeTaverna"):
            need(GiftPoints=2, PlantNGarlic=2)
        if missing("WorldUpgradeFishingPoint"):
            need(PlantGCattail=2, PlantODriftwood=4)
        if facts.get(("unlock", "ToolFishingRod")) != "true":
            need(OreNBronze=1, MetaFabric=2)
        if facts.get(("text", "MorosAboutEpilogueProgress01")) != "true":
            need(GiftPoints=3, SuperGiftPoints=1, GiftPointsRare=1, GiftPointsEpic=1)
    # Broker alternatives to encounter rewards and native gifts.
    prices = {"MetaFabric": 60, "GiftPoints": 30, "GiftPointsRare": 50,
              "GiftPointsEpic": 100, "SuperGiftPoints": 450}
    need(MetaCurrency=sum(deficit(key) * price for key, price in prices.items()))
    return {material for material in needs if deficit(material)}


def _departure_routes(facts, needs, epilogue):
    def has(kind, key):
        return facts.get((kind, key)) == "true"

    if epilogue and has("requirement", FATES_PIN_REQUIREMENT):
        return ("underworld",)
    if (not has("upgrade", SURFACE_DOOR)
            or (has("flag", "TyphonDefeatedWithStormStop")
                and not has("flag", "ReachedTrueEnding"))):
        return ("underworld",)
    if not has("upgrade", SURFACE_CURE):
        knows_cure = has("text", "MorosGrantsSurfacePenaltyCure01")
        if (knows_cure and "PlantNMoss" in needs
                or not knows_cure and has("text", "MorosSecondAppearance")):
            return ("surface",)
        return ("underworld",)
    if not has("flag", "TyphonDefeatedWithStormStop"):
        underworld_stock = (
            has("text", "ZagreusPastMeeting05") and "MixerIBoss" not in needs
        )
        if has("upgrade", STORM_STOP) or underworld_stock:
            return ("surface",)
        q_boss = _number(facts.get(("resource", "MixerQBoss")))
        if q_boss is not None and q_boss < 4:
            # Build the surface story alongside the Zagreus/Chronos chain.
            return ("surface", "underworld") if (
                not has("text", "ZeusPalaceMeeting02") or has("text", "ZagreusPastMeeting05")
            ) else ("underworld", "surface")
        return ("underworld", "surface")
    if epilogue and has("flag", "ReachedTrueEnding"):
        surface_text = any(not has("text", key) for key in FATES_SURFACE_TEXT)
        surface_text |= not any(has("text", key) for key in (
            "NeoChronosAboutOlympus01", "NeoChronosAboutOlympus01_B",
        ))
        surface_material = any(MATERIAL_BIOMES.get(material) in {"N", "O"} for material in needs)
        if surface_text or surface_material:
            return ("surface", "underworld")
    return ("underworld",)


def _take(offer):
    return {"op": "act", "token": offer["token"]}


def _wait(reason):
    return {"op": "wait", "reason": reason}


def _optional_free_heal(offer):
    return (offer.get("kind") == "interact" and offer.get("mode") == "use"
            and offer.get("handler") == "UseConsumableItem" and offer.get("required") == "false"
            and offer.get("object") == offer["key"]
            and offer["key"] in {"HealDrop", "HealDropMinor", "HealDropSuperMinor", "HealDropMajor"}
            and (_number(offer.get("id")) or 0) > 0
            and offer.get("cost") in (None, "Money/0"))


def _optional_stock_gathering(offer):
    return (offer.get("kind") == "interact" and offer.get("mode") == "use"
            and offer.get("handler") in {"UseHarvestPoint", "UseShovelPoint", "UsePickaxePoint",
                                         "UseFishingPoint", "UseExorcismPoint"}
            and offer.get("optional") == offer.get("gathering") == "true"
            and offer.get("required") == "false" and "cost" not in offer)


def _optional_arachne_fabric(offer):
    return (offer.get("kind") == "interact" and offer.get("mode") == "use"
            and offer.get("key") == offer.get("object") == "MetaFabricDrop"
            and offer.get("handler") == "UseConsumableItem" and offer.get("resource") == "MetaFabric"
            and offer.get("required") == "false" and (_number(offer.get("id")) or 0) > 0
            and offer.get("cost") in (None, "Money/0")
            and not {"healthCost", "encounterCost", "zeroCosts"} & offer.keys())


def _choose(view, target, history, facts, milestones):
    world = view["world"]
    phase = world.get("phase")
    room = world.get("map", "")
    generation = world.get("generation")
    consumed = {entry.get("token") for entry in history
                if entry.get("generation") == generation}
    offers = [offer for offer in view["offers"]
              if offer.get("token") and offer["token"] not in consumed]

    def first(kind, predicate=lambda offer: True):
        candidates = (offer for offer in offers
                      if offer["kind"] == kind and predicate(offer))
        return min(candidates, key=lambda offer: (offer["key"], offer["token"]), default=None)

    def has(kind, key):
        return facts.get((kind, key)) == "true"

    def inspect_menu(offer):
        if offer.get("ready") == "true":
            return offer.get("purpose") in {"alchemy", "harvest"}
        key = offer["key"]
        if key not in MENU_OBJECTS or key == "GiftRack" and target != "epilogue":
            return False
        if key == "GiftRack" and (not pin_goal or has("trait", PIN)):
            return False
        # Close an explored menu and continue through this room if it offers
        # nothing useful. Keep independent plot IDs usable in the same hub.
        for action in reversed(history):
            if action.get("generation") != generation:
                continue
            if action.get("kind") in MENU_PROGRESS[key]:
                break
            if (action.get("kind") == "interact" and action.get("key") == key
                    and (action.get("id") is None or action.get("id") == offer.get("id"))):
                return False
        return True

    def unvisited_menu_action(offer):
        if (not offer.get("direction") and offer.get("category") is not None
                and offer.get("targetCategory") == offer["category"]):
            return False
        for action in reversed(history):
            if (action.get("generation") != generation
                    or action.get("before", {}).get("screen") != world.get("screen")):
                break
            if action.get("kind") != "browse" or action.get("key") != offer["key"]:
                continue
            fields = ("id", "offset", "category")
            if all(action.get(field) in (None, offer.get(field)) for field in fields):
                return False
        return True

    advance = first("advance")
    if advance:
        return _take(advance)
    if room == "Flashback_Hub_Main":
        if phase == "retired":
            stages = ("HypnosHideAndSeek01", "InspectHomerReveal01", "OdysseusHideAndSeek01",
                      "HecateHideAndSeek01", "HecateHideAndSeek02", "HecateHideAndSeek03")
            for key in stages:
                if has("text", key):
                    continue
                action = first("interact" if key == "InspectHomerReveal01" else "dialogue",
                               lambda offer: offer["key"] == key)
                if action:
                    return _take(action)
                if key != "OdysseusHideAndSeek01":
                    return _wait(f"waiting for the stock childhood scene to offer {key}")
        return _wait("waiting for the stock childhood dialogue or ordinary Crossroads return")
    choices = [offer for offer in offers if offer["kind"] == "choice"]
    if choices:
        # Optional relationship prompts can be declined while their ordinary
        # gift tracks continue. Other prompts use a stable live choice.
        return _take(min(choices, key=lambda offer: (
            not offer["key"].endswith("Decline"), offer["key"], offer["token"],
        )))
    if phase in {"loading", "credits", "transition", "death"}:
        return _wait(f"stock {phase} in {room}")
    if phase == "presentation":
        menu_kinds = {"boon", "spell", "claim", "quest", "questView", "recipe", "craft", "browse",
                      "gift", "equip", "plant", "buy", "close"}
        offers = [offer for offer in offers if offer["kind"] in menu_kinds]
        if not offers:
            return _wait(f"stock presentation in {room}")

    epilogue = target == "epilogue"
    credits = milestones["credits_finished"]["complete"]
    fates = milestones["fates_dialogue"]["complete"]
    pin_requirement = facts.get(("requirement", FATES_PIN_REQUIREMENT))
    pin_goal = epilogue and not fates and pin_requirement == "true"
    if credits and milestones["finale"]["complete"] and all(
        milestones[name]["complete"]
        for name in ("surface_open", "surface_cured", "storm_stop",
                     "typhon_after_storm_stop", "time_stop")
    ):
        if not epilogue or (fates and milestones["fates_turn_in"]["complete"]):
            return {"op": "done"}

    claim = first("claim", lambda offer: offer.get("seat") in {"2", "3", "4"})
    if phase == "active" and room.startswith("B_Combat") and world.get("encounter") == "GeneratedAnomalyB":
        capture = facts.get(("anomalyCapture", "GeneratedAnomalyB"))
        if capture not in {"complete", "failed"}:
            action = (first("interact", lambda offer: offer.get("purpose") == "anomalyStart") if capture == "waiting"
                      else first("move", lambda offer: offer.get("purpose") == "anomalyCapture") if capture == "active" else None)
            return _take(action) if action else _wait("waiting for the native Anomaly switch or capture circle")
    if claim:
        return _take(claim)
    reward_choice = first("spell") or first("boon")
    if reward_choice:
        return _take(reward_choice)

    if phase == "active" and room == "F_PostBoss01" and world.get("encounter") == "Story_Chronos_01":
        followup = first("objective", lambda offer: offer.get("purpose") == "chronosRevealFollowUp")
        if followup:
            return _take(followup)

    encounter = world.get("encounterState")
    clear = (first("clear", lambda offer: offer.get("method") == "guardianKill")
             or first("clear", lambda offer: offer.get("method") != "encounter"))
    if pin_requirement == "false" or not has("trait", PIN) and world.get("usedBlockDeath") == "false":
        clear = first("clear", lambda offer: offer.get("method") == "encounter") or clear
    required_interaction = first("interact", lambda offer: offer.get("required") == "true"
                                 and not offer.get("route"))
    if (encounter == "active" and phase == "active" and world.get("hostiles") == "0"
            and world.get("wave") == "none" and (_number(world.get("required")) or 0) > 0
            and world.get("screen") == "none" and world.get("inputAllowed") == "true"
            and world.get("hub") == world.get("dream") == "false"):
        required_interaction = required_interaction or first("dialogue", lambda offer: (
            offer.get("required") == "true" and offer.get("mode") == "use" and offer.get("handler") == "UseNPC"
            and offer.get("npc") and offer.get("npc") == offer.get("object") and (_number(offer.get("id")) or 0) > 0
            and offer.get("autoActivate") in (None, "false") and not offer.get("cost") and not offer.get("route")
        ))
    proximity = first("move", lambda offer: offer.get("required") == "true")
    objective = first("objective", lambda offer: offer["key"] == "SoulPylon"
                      and offer.get("required") == "true")
    cocoon = None
    if encounter == "active" and world.get("arachneWaiting") == "true" and room.startswith(("F_", "G_")):
        biome = room[0]
        suffix = "_G" if biome == "G" else ""
        names = {f"ArachneCocoon{size}{suffix}" for size in ("", "Medium", "Large")}
        if world.get("encounter") == f"ArachneCombat{biome}":
            candidates = [offer for offer in offers if offer["kind"] == "objective" and offer["key"] in names
                          and offer.get("required") == "true" and offer.get("purpose") == "arachneCocoon"
                          and (_number(offer.get("id")) or 0) > 0]
            direct = [offer for offer in candidates if offer.get("mode") == "directCocoon"]
            strikes = [offer for offer in candidates if offer.get("mode") == "strike"
                       and _number(offer.get("distance")) is not None and int(offer["distance"]) >= 0]
            cocoon = (min(direct, key=lambda offer: int(offer["id"]), default=None)
                      or min(strikes, key=lambda offer: (offer.get("lineOfSight") != "true",
                             int(offer["distance"]), int(offer["id"])), default=None))
    pin_attempt = (pin_goal and room.startswith(("F_", "G_")) and world.get("dream") == "false"
                   and has("trait", PIN))
    if pin_attempt and encounter == "active":
        if world.get("usedBlockDeath") == "false":
            expose = first("expose")
            if expose:
                return _take(expose)
            prerequisite = required_interaction or proximity or cocoon
            if prerequisite and not clear:
                return _take(prerequisite)
            return _wait("retain the hostile encounter until it triggers the equipped Engraved Pin")
        if world.get("usedBlockDeath") != "true":
            return _wait("waiting for the native Engraved Pin room state")
        previous = sorted(
            (row for row in view["facts"] if row["kind"] == "roomHistory"
             and _number(row["key"]) is not None),
            key=lambda row: int(row["key"]),
        )[-2:]
        if room.startswith("G_") and len(previous) == 2 and all(
            row.get("usedBlockDeath") == "true" for row in previous
        ):
            return _wait("retain the third encounter for the Engraved Pin death presentation")

    if room in {"Q_Story01", "I_DeathAreaRestored"}:
        talked_here = {action.get("key") for action in history
                       if action.get("kind") == "dialogue" and action.get("generation") == generation}
    if room == "Q_Story01":
        palace_return = first("interact", lambda offer: (
            offer["key"] == "EndRunBoon" and offer.get("id") == "792347"
            and offer.get("handler") == "UseDummyLoot" and offer.get("purpose") == "palaceReturn"
        ))
        if palace_return:
            return _take(palace_return)
        # Stock can require the same repeatable conversation on later nights.
        # A lifetime text record does not substitute for talking in this palace.
        palace_talk = first("dialogue", lambda offer: offer.get("npc") in PALACE_NPCS
                            and offer["key"] not in talked_here)
        if palace_talk:
            return _take(palace_talk)
    elif room == "I_DeathAreaRestored":
        family_talk = first("dialogue", lambda offer: offer["key"] in RESTORED_HOUSE_TEXT
                            and offer["key"] not in talked_here)
        if family_talk:
            return _take(family_talk)

    if encounter == "active":
        required = clear or required_interaction or proximity or objective or cocoon or first("close")
        if required:
            return _take(required)
        # Retail can report zero hostiles between spawning a wave and making
        # its enemies actionable. Wait for a live stock action or completion.
        return _wait(f"waiting for a live combat action in {world.get('encounter', room)}")

    needs = _needs(facts, epilogue)
    actions = [
        first("quest", lambda offer: epilogue and (
            fates and offer["key"] == FATES_QUEST
            or offer["key"] == "QuestUnlockMoros"
        )),
        first("claim", lambda offer: not offer.get("seat") and epilogue and (
            fates and offer["key"] == FATES_QUEST or offer["key"] == "QuestUnlockMoros"
        )),
        first("questView", lambda offer: offer["key"] == "QuestUnlockMoros"
              and not has("questViewed", offer["key"])),
        first("dialogue", lambda offer: (
            offer["key"] in MAIN_TEXT
            or offer["key"].startswith(("ZagreusPast", "ZeusPalace"))
            or epilogue and offer["key"] in (*FATES_UNDERWORLD_TEXT, *FATES_SURFACE_TEXT, *FATES_HUB_TEXT)
        ) and not has("text", offer["key"])),
        first("gift", lambda offer: epilogue and not fates and offer["key"].startswith(GIFT_PREFIXES)
              and not has("text", offer["key"])),
        first("equip", lambda offer: pin_goal and offer["key"] == PIN and not has("trait", PIN)),
    ]

    recipes = MAIN_RECIPES + (FATES_RECIPES if epilogue else ())
    for key in recipes:
        actions.append(first("recipe", lambda offer: offer["key"] == key
                             and offer.get("affordable") != "false"
                             and (key != "WorldUpgradeMixerShadow" or "MixerShadow" in needs)))
    tools = {"ToolPickaxe", "ToolShovel"}
    if epilogue:
        tools.add("ToolFishingRod")
    actions.extend((
        first("craft", lambda offer: offer["key"] in tools
              and offer.get("affordable") != "false" and not has("unlock", offer["key"])),
        first("plant", lambda offer: GROW.get(offer["key"]) in needs),
        first("buy", lambda offer: offer.get("resource", offer["key"]) in needs
              and offer.get("affordable") != "false"),
        first("interact", lambda offer: offer["key"] in {"HadesSpear01", "DreamBed01", "NightMirror01"}),
        required_interaction,
        clear,
        objective,
        proximity,
        first("interact", lambda offer: offer.get("resource") in needs
              or _reward_resource(offer["key"]) in needs
              or offer.get("resource") in GROW and GROW[offer["resource"]] in needs
              or offer.get("handler") == "UseCauldronCookComplete" and "MixerShadow" in needs
              or offer.get("handler") == "UseGardenPlot" and offer.get("ready") == "true"
              or offer["key"] in MAIN_OBJECTS),
        first("dialogue", lambda offer: not has("text", offer["key"])),
        first("interact", inspect_menu),
        first("browse", lambda offer: (offer.get("direction") == "Down"
              or offer.get("handler", "").endswith("ScrollDown"))
              and unvisited_menu_action(offer)),
        first("browse", unvisited_menu_action),
        first("close"),
    ))
    for offer in actions:
        if offer:
            return _take(offer)

    if fates and epilogue and (world.get("hub") == "true" or room == "Hub_Main"):
        return _wait("the Fates epilogue is recorded; waiting for stock QuestRescueFatesTrue cashout")

    launches = [offer for offer in offers if offer.get("route") in {"surface", "underworld"}]
    if launches:
        for route in _departure_routes(facts, needs, epilogue):
            for offer in launches:
                if offer["route"] == route:
                    return _take(offer)
        return _wait("waiting for the required stock departure or its Crossroads prerequisites")

    exits = [offer for offer in offers if offer["kind"] == "exit" and not offer.get("route")]
    if exits:
        chaos_text = not any(has("text", key) for key in (
            "ChaosAboutChronosNightmare01", "ChaosAboutChronosNightmare01_B",
        ))

        def exit_rank(offer):
            key = offer["key"]
            reward = offer.get("reward", "")
            chaos = key == "SecretDoor" or key.startswith("Chaos")
            wants_chaos = ("PlantChaosThalamus" in needs
                           or epilogue and credits and chaos_text) and not pin_attempt
            return (
                not (chaos and wants_chaos),
                chaos,
                pin_attempt and not key.startswith(("G_Combat", "G_MiniBoss", "G_Boss")),
                _reward_resource(reward) not in needs,
                "_Boss" not in key,
                key,
                offer["token"],
            )

        return _take(min(exits, key=exit_rank))

    if offers:
        if (phase == "active" and encounter == "complete" and world.get("hub") == "false"
                and world.get("screen") == "none" and world.get("hostiles") == "0"):
            arachne = (room == "F_Story01" and world.get("encounter") == "Story_Arachne_01"
                       and world.get("inputAllowed") == "true"
                       and all(world.get(field) == "false" for field in (
                           "dream", "heroDead", "handlingDeath", "primaryDown")))
            if world.get("required") == "0" and all(
                _optional_stock_gathering(offer) or arachne and _optional_arachne_fabric(offer) for offer in offers
            ):
                return _wait(f"waiting for a stock exit after combat in {room}")
            required = _number(world.get("required"))
            if (required is not None and required >= 0 and world.get("inputAllowed") == "true"
                    and all(world.get(field) == "false" for field in (
                        "dream", "heroDead", "handlingDeath", "primaryDown"
                    ))
                    and all(_optional_free_heal(offer) for offer in offers)):
                if required > 0:
                    return _wait(f"waiting for required stock rewards after combat in {room}")
                return _wait(f"waiting for a stock exit after combat in {room}")
        keys = ", ".join(f"{offer['kind']}/{offer['key']}" for offer in offers)
        return {"op": "blocked", "reason": f"no campaign choice for {keys} in {room}"}
    return _wait(f"waiting for the next stock offer in {room or 'the campaign'}")


def evaluate(view, target, history):
    """Report stock milestone observations and choose one live token, if any.

    History is a chronological sequence of confirmed requests. Each includes
    its source generation and token, and before/after world observations.
    The runner independently validates ownership, provenance and milestone order.
    """
    if target not in {"main", "epilogue"}:
        raise ValueError(f"unknown campaign target: {target}")
    facts = _fact_values(view)
    milestones = _milestones(view, history, facts)
    return {"milestones": milestones,
            "next_action": _choose(view, target, history, facts, milestones)}


def next_action(view, target, history):
    return evaluate(view, target, history)["next_action"]
