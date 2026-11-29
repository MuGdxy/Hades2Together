"""Drive the local Campaign stage and retain native progression evidence."""

import argparse
from collections import defaultdict
from contextlib import contextmanager
from datetime import datetime, timezone
import errno
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import time
import uuid


TOOLS = Path(__file__).resolve().parents[1]
TOKEN = re.compile(r"[A-Za-z0-9_.-]{1,64}\Z")
TICKS = re.compile(r"[1-9][0-9]{0,18}\Z")
ID = re.compile(r"[a-z0-9][a-z0-9_-]{0,47}\Z")
PID = re.compile(r"^pid=([1-9][0-9]*) endpoint=127\.0\.0\.1:27780$", re.M)
SEATS = {"1", "2", "3", "4"}
CHILDHOOD_ROOM = "Flashback_Hub_Main"
CHILDHOOD_STORIES = {
    "HypnosHideAndSeek01": ("NPC_Hypnos_01", "583657"),
    "InspectHomerReveal01": ("InspectPoint", "583651"),
    "OdysseusHideAndSeek01": ("NPC_Odysseus_01", None),
    **{f"HecateHideAndSeek{part}": ("NPC_Hecate_Story_01", "583639") for part in ("Intro01", "01", "02", "03")},
}
QUEST = "QuestRescueFatesTrue"
RESOURCE = "WeaponPointsRare"
CREDITS = "EndCredits01"
# Retail CreditsData.SongDuration is 306 seconds, before the stock exit wait.
PHASE_LIMIT = {"credits": 420, "presentation": 150, "transition": 90}
PRESENTATION = {"credits", "presentation", "transition"}
OPTIONAL_GATHERING = {
    "UseHarvestPoint", "UseShovelPoint", "UsePickaxePoint", "UseFishingPoint", "UseExorcismPoint",
}
OPTIONAL_MENU_OPENERS = {
    "UseGhostAdmin", "UseQuestLog", "UseKeepsakeRack", "UseMarketObject",
    "UseWeaponShop", "OpenMetaUpgradeCardScreen",
}
SURVIVOR_USE_HANDLERS = {"UseLoot", "UseConsumableItem", "UseHealthFountain"}
MAX_HEALTH_DROPS = {"MaxHealthDrop", "MaxHealthDropSmall", "MaxHealthDropBig"}
ZERO_STOCK_COSTS = re.compile(r"[A-Za-z][A-Za-z0-9_]*/0(?:\+[A-Za-z][A-Za-z0-9_]*/0)*")
WEAPON_PREDEBIT_ERROR = "_string__Main___169___string__WeaponShopLogic___510__attempt_to_index_field______a_nil_value_"
BROWSE_SCREENS = {
    "GhostAdmin": {"GhostAdminScrollUp", "GhostAdminScrollDown", "GhostAdminSelectCategory",
                   "GhostAdminNextCategory", "GhostAdminPrevCategory"},
    "QuestLog": {"QuestLogScrollUp", "QuestLogScrollDown"},
    "MarketScreen": {"MarketScreenSelectCategory"},
    "WeaponShop": {"WeaponShopScreenSelectCategory"},
}
MAX_ROOM_SECONDS = 15 * 60
MAX_DISPATCH_EXPIRIES = 8
TRADE_DECLINE_FIELDS = ("id", "handler", "mode", "event", "source", "sourceId", "menuInstance", "traitName", "traitCount")
CHAOS_TRIAL_USE_FIELDS = ("lootNavigation", "useSeat", "useActor", "lootOwnerSeat", "lootOwnerActor")
CHAOS_EXIT_FIELDS = ("doorNavigation", "useSeat", "useActor", "exitRetryFor", "exitRetryRoot")
MAX_HEALTH_USE_FIELDS = ("lootNavigation", "useSeat", "useActor", "healthSeat", "healthActor", "healthRecovery")
LEGACY_STALE_OFFER = re.compile(
    r"Stage env failed: [A-Za-z]:[\\/][^\r\n]+[\\/]tools[\\/]h2t\.ps1 : "
    r"The selected token is no longer a unique live campaign offer\. Refresh the stage\. "
    r"\+ CategoryInfo : NotSpecified: \(:\) \[Write-Error\], WriteErrorException "
    r"\+ FullyQualifiedErrorId : Microsoft\.PowerShell\.Commands\.WriteErrorException,h2t\.ps1"
)
STALE_POLLING = "stale-polling-authority"
PREQUEUE_CAUSES = {"stale-offer", "stale-generation", STALE_POLLING}
LEGACY_STALE_POLLING = re.compile(
    r"Stage env failed: [A-Za-z]:[\\/][^\r\n]+[\\/]tools[\\/]h2t\.ps1 : "
    r"The selected package has no fresh polling-authority receipt\. "
    r"At [A-Za-z]:[\\/][^\r\n]+[\\/]tools[\\/]campaig ?n[\\/]stage-worker\.ps1:18 char:21 "
    r"\+ \$output = @\(& \$entry -Command \$words 2>&1\) \+ ~+ "
    r"\+ CategoryInfo : NotSpecified: \(:\) \[Write-Error\], WriteErrorException "
    r"\+ FullyQualifiedErrorId : Microsoft\.PowerShell\.Commands\.WriteErrorException,h2t\.ps1"
)
ROUTES = {
    "underworld": ("F", "G", "H", "I"),
    "surface": ("N", "O", "P", "Q"),
}
# DeathLoopData, RoomDataF and RoomDataN bind these retail departure doors
# to the stock eligible opening rooms chosen by ChooseStartingRoom.
DEPARTURES = {
    "underworld": ("420947", "F", {"F_Opening01", "F_Opening02", "F_Opening03"}),
    "surface": ("555784", "N", {"N_Opening01"}),
}
BOSS_ENCOUNTERS = {
    "F": {"BossHecate01", "BossHecate02"},
    "G": {"BossScylla01", "BossScylla02"},
    "H": {"BossInfestedCerberus01", "BossInfestedCerberus02"},
    "I": {"BossChronos01", "BossChronos02"},
    "N": {"BossPolyphemus01", "BossPolyphemus02"},
    "O": {"BossEris01", "BossEris02"},
    "P": {"BossPrometheus01", "BossPrometheus02"},
    "Q": {"BossTyphonHead01", "BossTyphonHead02"},
}
BOSS_ACTORS = {
    "F": "Hecate", "G": "Scylla", "H": "InfestedCerberus", "I": "Chronos",
    "N": "Polyphemus", "O": "Eris", "P": "Prometheus", "Q": "TyphonHead",
}
MILESTONES = (
    ("upgrade", "WorldUpgradeAltRunDoor", "true", "surface_open"),
    ("text", "MorosGrantsSurfacePenaltyCure01", "true", "surface_curse_witnessed"),
    ("upgrade", "WorldUpgradeSurfacePenaltyCure", "true", "surface_cured"),
    ("use", "HadesSpear01", "true", "spear_used"),
    ("upgrade", "WorldUpgradeStormStop", "true", "storm_stop"),
    ("flag", "TyphonDefeatedWithStormStop", "true", "typhon_after_storm_stop"),
    ("upgrade", "WorldUpgradeTimeStop", "true", "time_stop"),
    ("text", "TrueEndingFinale01", "true", "finale"),
    ("flag", "ReachedTrueEnding", "true", "credits_finished"),
    ("text", "FatesEpilogue01", "true", "fates_epilogue"),
    ("quest", QUEST, "CashedOut", "fates_turn_in"),
)


class Blocked(Exception):
    """A boundary where proceeding would lose evidence or dispatch twice."""


class EventLogOpenError(PermissionError):
    """The event log could not be opened before any I/O on its bytes."""


def require(condition, reason):
    if not condition:
        raise Blocked(reason)


def number(value):
    return int(value) if isinstance(value, str) and re.fullmatch(r"[0-9]{1,16}", value) else None


def free_stock_use(offer):
    cost, zero_costs = offer.get("cost"), offer.get("zeroCosts")
    return (not any(field in offer for field in ("healthCost", "encounterCost", "survivorSeat", "survivorActor"))
            and offer.get("autoActivate") in {None, "false"}
            and (cost in {None, ""} or ZERO_STOCK_COSTS.fullmatch(cost))
            and (zero_costs is None or ZERO_STOCK_COSTS.fullmatch(zero_costs)))


def mature_garden_harvest(offer):
    resource = offer.get("resource", "")
    return (offer.get("kind") == "interact" and offer.get("mode") == "use"
            and offer.get("key") == offer.get("object") == "HubGardenPlot"
            and offer.get("handler") == "UseGardenPlot" and offer.get("purpose") == "harvest"
            and offer.get("required") == "false" and offer.get("ready") == "true"
            and bool(number(offer.get("id"))) and resource not in {"none", "unknown"} and bool(TOKEN.fullmatch(resource))
            and "cost" not in offer and "zeroCosts" not in offer and free_stock_use(offer))


def clear_method_supported(offer):
    method = offer.get("method")
    if method == "encounter":
        return not any(field in offer for field in ("id", "targetId", "targetName", "damageUnit", "parentRequest"))
    if method != "ordinary":
        return method in {"kill", "damage", "guardianKill"}
    return (not any(field in offer for field in ("targetId", "targetName", "damageUnit"))
            and number(offer.get("killTargets")) is not None and bool(number(offer.get("damageTargets"))))


def fields(line):
    separator = ""
    if not line.startswith("campaign"):
        line, separator, reason = line.partition(" reason=")
    result = {}
    for field in line.split():
        key, equals, value = field.partition("=")
        if equals:
            require(key not in result, f"Duplicate {key} in authority row")
            result[key] = value
    if separator:
        result["reason"] = reason
    return result


def rows(snapshot, prefix):
    return [fields(line) for line in snapshot.splitlines() if line.startswith(prefix)]


def unique(records, key):
    result = {}
    for record in records:
        value = key(record)
        require(value not in result, f"Duplicate authority readback for {value}")
        result[value] = record
    return result


class Snapshot:
    def __init__(self, payload):
        raw = payload.get("snapshot", "")
        self.raw = raw
        self.boot = self.single(raw, "campaignBoot=")
        self.world = self.single(raw, "campaignWorld=")
        self.summary = self.single(raw, "stage=")
        self.offers = rows(raw, "campaignOffer=")
        for offer in self.offers:
            offer["token"] = offer.pop("campaignOffer")
        self.offered = unique(self.offers, lambda row: row["token"])
        self.facts = rows(raw, "campaignFact=")
        for fact in self.facts:
            fact["kind"] = fact.pop("campaignFact")
        milestones = {(kind, key) for kind, key, _, _ in MILESTONES}
        self.fact_index = unique([fact for fact in self.facts if (fact.get("kind"), fact.get("key")) in milestones],
                                 lambda row: (row["kind"], row["key"]))
        self.acks = unique(rows(raw, "campaignAck="), lambda row: row["campaignAck"])
        self.events = rows(raw, "campaignEvent=")
        self.players = payload.get("players", [])
        self.slots = unique(rows(raw, "stageSeat="), lambda row: row["stageSeat"])
        self.heroes = unique(rows(raw, "hero id="), lambda row: row["id"])
        self.hub = {prefix: rows(raw, f"{prefix}=") for prefix in ("hubQuest", "hubQuestCredit", "hubWallet")}
        match = PID.search(raw)
        owner = self.boot.get("campaignBoot")
        started = payload.get("authorityStart")
        self.identity = [match[1], started, owner] if (match and isinstance(started, str)
                         and TICKS.fullmatch(started) and int(started) <= 2**63 - 1
                         and owner and TOKEN.fullmatch(owner)) else []
        self.generation = number(self.world.get("generation"))
        self.night = number(self.world.get("night"))
        self.phase = self.world.get("phase")
        self.map = self.world.get("map")
        self.members = self.read_members()
        self.bindings = self.read_bindings()
        self.actors = self.bindings if self.summary.get("partyReady") == "true" and all(
            slot.get("eligible") == "true" for slot in self.slots.values()) else []

    @staticmethod
    def single(raw, key):
        result = rows(raw, key)
        require(len(result) <= 1, f"Multiple {key} rows in one snapshot")
        return result[0] if result else {}

    def read_members(self):
        if len(self.players) != 4 or self.slots.keys() != SEATS:
            return []
        tokens = {}
        for player in self.players:
            seat = str(player.get("requestedSeat"))
            if seat not in SEATS or seat in tokens:
                return []
            expected = "Player" + chr(64 + int(seat))
            slot = self.slots[seat]
            token = player.get("connection") or ""
            if (player.get("requestedName") != expected or player.get("name") != expected
                    or player.get("managed") != "joined" or player.get("assigned") != seat
                    or slot.get("reserved") != "true" or slot.get("connected") != "true"
                    or not re.fullmatch(r"[0-9a-f]{32}", token)):
                return []
            tokens[seat] = token
        return [tokens[str(seat)] for seat in range(1, 5)] if len(set(tokens.values())) == 4 else []

    def read_bindings(self):
        if self.slots.keys() != SEATS:
            return []
        actors = []
        for seat in sorted(SEATS):
            slot = self.slots[seat]
            actor = slot.get("actor")
            hero = self.heroes.get(actor, {})
            if (not number(actor) or slot.get("inputBound") != "true" or slot.get("connected") != "true"
                    or hero.get("seat") != seat or hero.get("alive") != "true"):
                return []
            actors.append(actor)
        return actors if len(set(actors)) == 4 else []

    def stock_room_ready(self):
        return (self.summary.get("roomReady") == "true" and self.summary.get("map") == self.map
                and self.summary.get("instance") == self.world.get("instance")
                and self.summary.get("mapGeneration") == self.world.get("generation"))

    def childhood_actor(self):
        world = self.world
        seat, actor = world.get("primarySeat"), world.get("primaryActor")
        if (self.map != CHILDHOOD_ROOM or not self.stock_room_ready() or not self.members or not self.night
                or not number(world.get("instance")) or seat not in SEATS or not number(actor)
                or world.get("hub") != "true" or world.get("dream") != "false"
                or world.get("handlingDeath") != "false" or world.get("flashback") == "false"
                or self.phase not in {"retired", "presentation"}):
            return None
        slot, hero = self.slots[seat], self.heroes.get(actor, {})
        if (slot.get("actor") == actor and (self.phase == "presentation" or slot.get("inputBound") == "true")
                and hero.get("seat") == seat
                and hero.get("kind") == "PlayerMelFlashback" and hero.get("alive") == "true"):
            return actor
        return None

    def stock_wipe_roster(self):
        world = self.world
        primary, primary_actor = world.get("primarySeat"), world.get("primaryActor")
        if (world.get("hub") != "false" or world.get("heroDead") != "true" or world.get("handlingDeath") != "true"
                or not self.stock_room_ready() or not self.members or not self.night or not self.generation
                or not number(world.get("instance")) or primary not in SEATS or not number(primary_actor)
                or self.slots[primary].get("actor") != primary_actor or self.actors):
            return []
        down_guests = (world.get("downSeats") or "").split("/")
        actors = []
        for seat, slot in sorted(self.slots.items()):
            actor = slot.get("actor")
            if slot.get("eligible") != "false" or slot.get("inputBound") != "false":
                return []
            if actor == "none" and seat != primary and (seat in down_guests or slot.get("reason") == "guest down in this room"):
                actors.append(actor)
                continue
            hero = self.heroes.get(actor, {})
            if (not number(actor) or actor in actors or hero.get("seat") != seat or hero.get("alive") != "false"
                    or not re.fullmatch(r"0(?:\.0+)?/\S+", hero.get("hp", ""))):
                return []
            actors.append(actor)
        return actors

    def stock_primary_death_roster(self, *, require_presentation=True):
        world = self.world
        seat, primary = world.get("primarySeat"), world.get("primaryActor")
        if (seat not in SEATS or not number(primary) or not self.members or not self.stock_room_ready()
                or require_presentation and self.phase != "presentation"
                or self.actors or world.get("inputAllowed") != "false"
                or any(world.get(field) != "true" for field in ("heroDead", "handlingDeath"))
                or world.get("hub") != "false" or world.get("dream") != "false"):
            return []
        roster = []
        for index, slot in sorted(self.slots.items()):
            actor = slot.get("actor")
            hero = self.heroes.get(actor, {})
            hp = hero.get("hp", "")
            if (not require_presentation and index != seat and actor == "none"
                    and slot.get("eligible") == slot.get("inputBound") == "false"
                    and (index in (world.get("downSeats") or "").split("/")
                         or slot.get("reason") == "guest down in this room")):
                roster.append(dict(seat=index, actor=actor, alive="false", inputBound="false"))
                continue
            if (not number(actor) or hero.get("seat") != index or slot.get("eligible") != "false"
                    or actor in {row["actor"] for row in roster}
                    or not re.fullmatch(r"[0-9]+(?:\.[0-9]+)?/[0-9]+(?:\.[0-9]+)?", hp)):
                return []
            alive = float(hp.partition("/")[0]) > 0
            if (hero.get("alive") != str(alive).lower() or slot.get("inputBound") not in {"false", "true"}
                    or index == seat and (actor != primary or alive or slot.get("inputBound") != "false")):
                return []
            roster.append(dict(seat=index, actor=actor, hp=hp, alive=hero["alive"], inputBound=slot["inputBound"]))
        return roster if any(row["alive"] == "true" for row in roster) else []

    def survivor_roster(self, offer, presentation=False):
        world = self.world
        primary, survivor = world.get("primarySeat"), offer.get("survivorSeat")
        if (self.phase != ("presentation" if presentation else "active")
                or (not presentation and world.get("screen") != "none") or world.get("primaryDown") != "true"
                or not self.members or primary not in SEATS or survivor not in SEATS or primary == survivor
                or not self.stock_room_ready()):
            return []
        reported = world.get("downSeats")
        declared = [] if reported in {None, "none"} else reported.split("/")
        if len(declared) != len(set(declared)) or not set(declared).issubset(SEATS - {primary, survivor}):
            return []
        actors = {seat: slot.get("actor") for seat, slot in self.slots.items()}
        bound = [actor for actor in actors.values() if number(actor)]
        if len(set(bound)) != len(bound):
            return []
        down_seats = set()
        for seat, actor in actors.items():
            slot = self.slots[seat]
            down_guest = (actor == "none" and seat not in {primary, survivor} and slot.get("inputBound") == "false"
                          and slot.get("eligible") == "false"
                          and (seat in declared or slot.get("reason") == "guest down in this room"))
            if down_guest:
                down_seats.add(seat)
            elif not number(actor) or self.heroes.get(actor, {}).get("seat") != seat:
                return []
        if reported is not None and set(declared) != down_seats:
            return []
        down = self.heroes[actors[primary]]
        living = self.heroes[actors[survivor]]
        source = self.slots[survivor]
        valid = (world.get("primaryActor") == actors[primary] and down.get("alive") == "false"
                and re.fullmatch(r"0(?:\.0+)?/[^\s]+", down.get("hp", ""))
                and self.slots[primary].get("eligible") == "false"
                and offer.get("survivorActor") == actors[survivor] and living.get("alive") == "true"
                and source.get("inputBound") == "true" and (presentation or source.get("eligible") == "true"))
        return [actors[seat] for seat in sorted(SEATS)] if valid else []

    def survivor_clear(self, offer):
        return self.clear_offer_ready(offer) and self.survivor_roster(offer)

    def clear_offer_ready(self, offer):
        world = self.world
        if offer.get("method") == "encounter" and "guardianParent" not in offer:
            scope = re.fullmatch(r"([FGINQ])_Combat[0-9]{2}", self.map or "")
            biome = scope[1] if scope else ""
            key = offer.get("key")
            stock_room_encounter = key == f"Generated{biome}" or (
                biome in {"F", "G", "N"} and key in {f"ArtemisCombat{biome}", f"ArtemisCombat{biome}2"}) or (
                biome == "G" and key == "FishmanIntro" and world.get("wave") in {"1", "2", "3"}) or (
                biome == "F" and key in {"RadiatorIntro", "ScreamerIntro"}
                or biome == "G" and key in {"FishSwarmerIntro", "TurtleIntro"})
            pin_in_use = (world.get("usedBlockDeath") != "false"
                          or self.stock_fact("trait", "BlockDeathKeepsake").get("value") == "true")
            if (not self.stock_room_ready() or not self.members or not number(world.get("wave"))
                    or not scope or not stock_room_encounter or world.get("dream") != "false"
                    or pin_in_use and self.stock_fact("requirement", "TrueFatesQuestCanBeCompleted").get("value") != "false"
                    or world.get("screen") != "none" or world.get("inputAllowed") != "true"):
                return False
        if not (self.phase == "active" and offer.get("kind") == "clear" and offer.get("mode") == "clear"
                and world.get("encounterState") == "active" and clear_method_supported(offer)):
            return False
        if self.guardian_room() or offer.get("method") == "guardianKill" or "guardianParent" in offer or "guardianActor" in offer:
            return self.guardian_clear_quote(offer)
        return offer.get("key") == world.get("encounter") and self.clear_wave_matches(offer)

    def guardian_room(self):
        return bool(re.fullmatch(r"[FGHINOPQ]_Boss0[12]", self.map or ""))

    def guardian_actor(self, name, actor):
        fact = self.stock_fact("bossPhase", name)
        hp = fact.get("hp", "")
        if (number(actor) and fact.get("id") == actor and re.fullmatch(r"[0-9]{1,16}(?:\.[0-9]+)?", hp)
                and float(hp) > 0):
            return fact
        return {}

    def hecate_aftermath_quote(self, offer):
        # Once stock Kill unregisters Hecate, the existing adapter can quote
        # her remaining stock child without a living guardianOwner.
        normal = self.map == "F_Boss01" and self.world.get("encounter") == "BossHecate01"
        enhanced = self.map == "F_Boss02" and self.world.get("encounter") == "BossHecate02"
        if not (normal or enhanced):
            return False
        child = "HecateSpawns" if normal else "HecateEMSpawns"
        if (offer.get("key") not in {child + "01", child + "02"} or offer.get("wave") != "1"
                or not number(self.world.get("hostiles"))
                or self.stock_fact("bossPhase", "Hecate") or self.stock_fact("guardianTarget", "Hecate")):
            return False
        if offer.get("method") == "encounter":
            event = next((row for row in reversed(self.events)
                          if row.get("kind") == "guardianChild" and row.get("key") == offer["key"]
                          and all(row.get(field) == self.world.get(field)
                                  for field in ("generation", "map", "night", "instance"))), {})
            return (normal and offer.get("guardianParent") == self.world.get("encounter")
                    and bool(number(offer.get("guardianActor"))) and event.get("value") == "active"
                    and event.get("dream") == "false" and event.get("detail") == offer["wave"])
        target, name = offer.get("targetId"), offer.get("targetName")
        return (not {"guardianParent", "guardianActor"} & offer.keys()
                and (offer.get("method") == "kill" and target is None and name is None
                     or offer.get("method") == "damage" and bool(number(target))
                     and name == ("LightRanged" if normal else "LightRanged_Elite")))

    def guardian_clear_quote(self, offer):
        world = self.world
        if (not self.guardian_room() or not self.stock_room_ready() or not self.members
                or self.phase != "active" or world.get("encounterState") != "active"
                or world.get("screen") != "none" or world.get("inputAllowed") != "true"
                or any(world.get(field) != "false" for field in ("dream", "hub", "heroDead", "handlingDeath"))
                or world.get("biome") != self.map[0] or offer.get("kind") != "clear" or offer.get("mode") != "clear"):
            return False
        biome, encounter = self.map[0], world.get("encounter")
        if encounter not in BOSS_ENCOUNTERS[biome]:
            return False
        if self.hecate_aftermath_quote(offer):
            return True
        boss = BOSS_ACTORS[biome]
        target, name, method, wave = (offer.get(field) for field in ("targetId", "targetName", "method", "wave"))
        if "guardianParent" in offer or "guardianActor" in offer:
            return (offer.get("guardianParent") == encounter and offer.get("key") not in {None, encounter}
                    and bool(self.guardian_actor(boss, offer.get("guardianActor")))
                    and (wave == "none" or bool(number(wave)))
                    and (method == "kill" and target is None and name is None
                         or method == "damage" and bool(number(target)) and bool(name)))
        if method == "guardianKill":
            actor = self.stock_fact("guardianTarget", name)
            hp = actor.get("hp", "")
            # Chronos and Prometheus both use their first room for either stock encounter.
            expected_room = biome + "_Boss" + ("01" if biome in {"I", "P"} else encounter[-2:])
            return (self.map == expected_room and offer.get("key") == encounter and name == boss
                    and wave == world.get("wave") and (wave == "none" or bool(number(wave)))
                    and bool(number(target)) and actor.get("id") == target and actor.get("encounter") == encounter
                    and actor.get("value") == "alive" and actor.get("transitioning") == "false"
                    and bool(re.fullmatch(r"[0-9]{1,16}(?:\.[0-9]+)?", hp)) and float(hp) > 0)
        boss_names = {boss, "SirenDrummer", "SirenKeytarist"} if biome == "G" else {boss}
        return (offer.get("key") == encounter and method == "damage" and name in boss_names
                and wave == world.get("wave") and (wave == "none" or bool(number(wave)))
                and self.guardian_actor(name, target).get("transitioning") == "false")

    def clear_wave_matches(self, offer):
        wave = self.world.get("wave")
        if wave != "none":
            return offer.get("wave") == wave
        # Stock ArachneCombatF/G spawn from scripts without CurrentWaveNum.
        # Older clear quotes omit nil; the current adapter explicitly writes none.
        encounter = self.world.get("encounter")
        biome = self.world.get("biome")
        return (self.stock_room_ready() and self.world.get("dream") == "false" and biome in {"F", "G"}
                and encounter == "ArachneCombat" + biome and offer.get("key") == encounter
                and bool(re.fullmatch(biome + r"_Combat[0-9]{2}", self.map or ""))
                and offer.get("wave") in {None, "none"})

    def scylla_pearl_offer(self, offer):
        world = self.world
        mode = offer.get("mode")
        return (self.map in {"G_Boss01", "G_Boss02"} and self.stock_room_ready()
                and world.get("dream") == "false" and self.phase == "active" and world.get("screen") == "none"
                and world.get("inputAllowed") == "true" and offer.get("kind") == "interact"
                and (mode == "use" or mode == "survivorUse" and offer.get("grantAmount") == "1")
                and offer.get("handler") == "UseScyllaPearl" and offer.get("key") == offer.get("object") == "MixerGBossDrop"
                and offer.get("required") == "true" and offer.get("resource") == "MixerGBoss"
                and number(offer.get("id")) and number(offer.get("grantAmount")))

    def survivor_use(self, offer):
        zero_costs = offer.get("zeroCosts", "")
        if (offer.get("mode") != "survivorUse" or not number(offer.get("id")) or not offer.get("object")
                or any(field in offer for field in ("cost", "healthCost", "encounterCost"))
                or ("zeroCosts" in offer and not ZERO_STOCK_COSTS.fullmatch(zero_costs))
                or offer.get("autoActivate") not in {None, "false"}):
            return []
        handler = offer.get("handler")
        pickup = (offer.get("kind") == "interact" and handler in SURVIVOR_USE_HANDLERS
                  and offer.get("required") == "true" and offer.get("key") == offer.get("object"))
        spell = (offer.get("kind") == "interact" and handler == "OpenSpellScreen"
                 and offer.get("purpose") == "seleneSpell" and offer.get("required") == "true"
                 and offer.get("key") == offer.get("object") == "SpellDrop")
        exit_ = (offer.get("kind") == "exit" and handler == "AttemptUseDoor"
                 and offer.get("destinationMode") == "assigned"
                 and offer.get("destination") not in {None, "none", "unknown"}
                 and offer["destination"] == offer.get("key"))
        return self.survivor_roster(offer) if pickup or spell or exit_ or self.scylla_pearl_offer(offer) else []

    def survivor_action(self, offer):
        if offer.get("kind") == "spell":
            return self.survivor_roster(offer, presentation=True)
        if (offer.get("kind") == "objective" and offer.get("purpose") == "arachneCocoon"
                and offer.get("mode") in {"strike", "directCocoon"} and offer.get("actorId") == offer.get("survivorActor")
                and offer.get("actorSeat") == offer.get("survivorSeat")):
            return self.survivor_roster(offer)
        return self.survivor_clear(offer) or self.survivor_use(offer)

    def value(self, kind, key):
        return self.fact_index.get((kind, key), {}).get("value")

    def has_recorded_text(self, key):
        return any(row.get("kind") == "text" and row.get("key") == key and row.get("value") == "true"
                   for row in self.facts)

    def stock_fact(self, kind, key):
        matches = [row for row in self.facts if row.get("kind") == kind and row.get("key") == key]
        require(len(matches) <= 1, f"Duplicate {kind} stock fact for {key}")
        return matches[0] if matches else {}

    def view(self):
        return dict(world=self.world, offers=self.offers, facts=self.facts,
                    players=self.players, boot=self.boot, events=self.events)

    def semantic(self):
        # Tokens, receipt counters, HP and frame counters are not progress.
        keys = ("generation", "map", "phase", "night", "encounter", "encounterState", "hostiles",
                "required", "screen", "dialogue", "line", "waiter", "wave", "usedBlockDeath", "heroDead", "handlingDeath")
        return ([self.world.get(k) for k in keys],
                sorted((r.get("kind", ""), r.get("key", ""), r.get("id", "")) for r in self.offers),
                sorted(tuple(sorted(row.items())) for row in self.facts))

    def wallet(self):
        rows_ = [row for row in self.hub["hubWallet"] if row.get("resource") == RESOURCE]
        seats = unique(rows_, lambda row: row["hubWallet"])
        if seats.keys() == SEATS and all(number(row.get("balance")) is not None for row in rows_):
            return {seat: (number(row["balance"]), row.get("owner")) for seat, row in seats.items()}
        return {}

    def credits(self):
        return [row for row in self.hub["hubQuestCredit"] if row["hubQuestCredit"] == QUEST]


class Evidence:
    def __init__(self, source):
        self.source = source
        self.last = None
        self.pending = None
        self.pending_ack = None
        self.pending_dispatch_expiry = None
        self.pending_use_observed = False
        self.continuation_pending = None
        self.guardian_entry = None
        self.pending_guardian_entry_line = False
        self.continuation_failed = None
        self.anomaly_departure = None
        self.anomaly_arrivals = []
        self.anomaly_switch_returns = []
        self.chronos_dialogues = []
        self.continuations = []
        self.continuation_progress = {}
        self.spell_sources = {}
        self.palace_opening = None
        self.palace_returns = []
        self.history = []
        self.cocoon_observations = []
        self.cocoon_retirements = []
        self.childhood_room = None
        self.childhood_returns = []
        self.arachne_rooms = {}
        self.failures = []
        self.unpressed_chaos_exits = {}
        self.chaos_exit_retries = {}
        self.dispatch_expiries = {}
        self.blocked_action = None
        self.blocked_snapshot = None
        self.purchase_recoveries = []
        self.purchase_ready = None
        self.required_use_recoveries = []
        self.required_use_ready = None
        self.clear_retirements = []
        self.clear_wave_retirements = []
        self.death_presentation = None
        self.primary_death_presentation = None
        self.native_death_entry = None
        self.death_interrupted_requests = {}
        self.death_returns = []
        self.clear_settlements = []
        self.clear_restart = None
        self.gather_records = []
        self.gather_fences = {}
        self.gather_outcomes = {}
        self.gather_health = {}
        self.gather_window = None
        self.auto_transfers = []
        self.departures = []
        self.presentations = []
        self.cancellations = []
        self.cancelled_tokens = set()
        self.browse_attempts = []
        self.browse_seen = None
        self.rooms = {}
        self.room_party = None
        self.milestones = {}
        self.nights = defaultdict(list)
        self.guardian_milestones = {}
        self.active_bosses = set()
        self.completed_bosses = {}
        self.clears = set()
        self.room_events = {}
        self.last_loaded_generation = None
        self.event_cursor = 0
        self.high_night = 0
        self.last_change = 0
        self.generation_since = None
        self.credits_since = None
        self.reward_before = {}
        self.reward_after = {}
        self.replay = None
        self.replay_verified = False

    def mark(self, label, snapshot, event):
        self.milestones[label] = {
            "map": snapshot.map, "generation": snapshot.generation, "night": snapshot.night,
            "record": event["seq"], "at": event["at"],
        }

    def primary_room_roster(self, snapshot, presentation=False):
        established = self.room_party
        world = snapshot.world
        primary = world.get("primarySeat")
        if (not established or established["identity"] != snapshot.identity or established["members"] != snapshot.members
                or established["scope"] != self.stock_room_scope(world) or not snapshot.stock_room_ready()
                or snapshot.phase != ("presentation" if presentation else "active")
                or primary not in SEATS or established["primary"] != primary
                or world.get("primaryDown") != "false" or world.get("heroDead") != "false"
                or world.get("handlingDeath") != "false"
                or (not presentation and (world.get("inputAllowed") != "true" or world.get("screen") != "none"
                                          or world.get("dialogue") not in {None, "none"}))):
            return []
        reported = world.get("downSeats")
        declared = [] if reported in {None, "none"} else reported.split("/")
        if len(declared) != len(set(declared)) or not set(declared).issubset(SEATS - {primary}):
            return []
        roster = []
        actorless = set()
        for seat, expected in zip(sorted(SEATS), established["actors"]):
            slot = snapshot.slots[seat]
            actor = slot.get("actor")
            if (seat != primary and actor == "none" and slot.get("inputBound") == slot.get("eligible") == "false"
                    and (seat in declared or slot.get("reason") == "guest down in this room")):
                actorless.add(seat)
                roster.append("none")
                continue
            hero = snapshot.heroes.get(actor, {})
            hp = hero.get("hp", "")
            if actor != expected or hero.get("seat") != seat or hero.get("connected") == "false":
                return []
            if (seat != primary and hero.get("alive") == "false" and slot.get("eligible") == "false"
                    and re.fullmatch(r"0(?:\.0+)?/\S+", hp)):
                roster.append("none")
                continue
            if (hero.get("alive") != "true" or slot.get("inputBound") != "true"
                    or (seat == primary and actor != world.get("primaryActor"))
                    or not re.fullmatch(r"(?:[1-9][0-9]*(?:\.[0-9]+)?|0\.[0-9]*[1-9][0-9]*)/\S+", hp)
                    or (not presentation and slot.get("eligible") != "true")):
                return []
            roster.append(actor)
        return roster if "none" in roster and (reported is None or set(declared) == actorless) else []

    def primary_room_action(self, snapshot, offer):
        kind, mode = offer.get("kind"), offer.get("mode")
        handler, subject = offer.get("handler"), offer.get("object")
        if not free_stock_use(offer):
            return []
        world = snapshot.world
        clear = snapshot.clear_offer_ready(offer)
        pickup = (kind == "interact" and handler in SURVIVOR_USE_HANDLERS
                  and offer.get("required") == "true" and offer.get("key") == subject) or snapshot.scylla_pearl_offer(offer)
        exit_ = (kind == "exit" and handler == "AttemptUseDoor" and offer.get("destinationMode") == "assigned"
                 and offer.get("destination") not in {None, "none", "unknown"} and offer["destination"] == offer.get("key"))
        if clear or (mode == "use" and number(offer.get("id")) and subject not in {None, "none", "unknown"} and (pickup or exit_)):
            return self.primary_room_roster(snapshot)
        return []

    def action_source(self, snapshot, offer):
        if self.native_death_entry:
            return self.native_death_line(snapshot) == offer
        if offer.get("purpose") == "chronosRevealFollowUp":
            return self.chronos_followup_source(snapshot, offer)
        if offer.get("purpose") in {"anomalyStart", "anomalyCapture"}:
            return self.anomaly_capture_source(snapshot, offer)
        if (snapshot.phase == "active" and snapshot.world.get("encounter") == "GeneratedAnomalyB"
                and self.anomaly_capture_fact(snapshot).get("value") not in {"complete", "failed"}):
            return False
        if self.guardian_entry and not snapshot.actors:
            return self.guardian_entry_line(snapshot, offer)
        if snapshot.world.get("screen") == "TradeScreen" or offer.get("handler") == "TradeScreenDecline":
            previous = self.trade_declined_here(snapshot)
            return (self.trade_decline_source(snapshot, offer)
                    and (not previous or previous["ack"]["menuInstance"] != offer["menuInstance"]))
        if offer.get("kind") == "exit" and self.trade_declined_here(snapshot):
            return (self.ordinary_assigned_exit(offer) and snapshot.stock_room_ready() and snapshot.actors
                    and snapshot.world.get("screen") == "none" and snapshot.world.get("required") == "0")
        if offer.get("kind") in {"boon", "exit"} and (pickup := self.god_boon_opened_here(snapshot)):
            selected = any(action["kind"] == "boon" and action["before"].get("pickupId") == pickup["sourceId"]
                           and action["before"].get("pickupName") == pickup["sourceName"]
                           and self.stock_room_scope(action["before"]) == self.stock_room_scope(snapshot.world)
                           for action in self.history)
            if offer["kind"] == "boon" and not selected:
                return self.god_boon_choice(snapshot, offer, pickup)
            if offer["kind"] == "exit" and (not selected or snapshot.world.get("required") != "0"
                                            or snapshot.world.get("screen") != "none"):
                return False
        if offer.get("purpose") == "chaosTrialPick":
            return self.chaos_trial_choice(snapshot, offer)
        if offer.get("kind") in {"boon", "exit"} and self.opened_loot_here(snapshot, "chaosTrialPickup"):
            if (offer["kind"] == "boon" or not self.chaos_trial_selected_here(snapshot)
                    or snapshot.world.get("required") != "0" or snapshot.world.get("screen") != "none"):
                return False
        if offer.get("purpose") == "chaosSecretExit":
            return self.chaos_exit_source(snapshot, offer)
        if offer.get("purpose") == "maxHealthPickup" and offer.get("lootNavigation") == "stock_use":
            return self.stock_max_health_source(snapshot, offer)
        if offer.get("kind") == "exit" and self.stock_health_received_here(snapshot):
            if snapshot.world.get("required") != "0" or snapshot.world.get("screen") != "none":
                return False
        if snapshot.map == CHILDHOOD_ROOM:
            return self.legacy_childhood_intro(snapshot, offer) or self.childhood_offer(snapshot, offer)
        if self.death_presentation:
            return (self.stock_room_scope(snapshot.world) == self.stock_room_scope(self.death_presentation.world)
                    and self.death_dialogue_offer(snapshot, self.primary_death_presentation) == offer
                    and (not self.primary_death_presentation or not any(
                        action["kind"] == "advance" and action["key"] == offer["key"]
                        and self.stock_room_scope(action["before"]) == self.stock_room_scope(snapshot.world)
                        and action["before"].get("line") == snapshot.world.get("line") for action in self.history)))
        if offer.get("kind") in {"dialogue", "advance", "exit"} and (opening := self.required_dialogue_opening(snapshot)):
            observed = opening.get("dialogueProof")
            if observed and snapshot.world.get("dialogue") == opening["key"] and (
                    offer.get("kind"), offer.get("key")) != ("advance", opening["key"]):
                return False
            if offer.get("kind") == "dialogue" and offer.get("id") == opening["id"] and offer.get("key") == opening["key"]:
                return False
            if offer.get("kind") == "advance" and offer.get("key") == opening["key"]:
                subject = self.required_dialogue_subject(opening)
                return (offer.get("mode") == "notify" and offer.get("event") == "NarrativeLineNextInput"
                        and self.required_dialogue_waiter(snapshot, subject)
                        and (not observed or self.chronos_dialogue_only_live(snapshot, subject)
                             and not any(action["kind"] == "advance" and action["key"] == opening["key"]
                                         and self.stock_room_scope(action["before"]) == self.stock_room_scope(snapshot.world)
                                         and action["before"].get("line") == snapshot.world.get("line") for action in self.history)))
            if offer.get("kind") == "exit":
                scope = self.stock_room_scope(snapshot.world)
                return (self.ordinary_assigned_exit(offer) and snapshot.actors and snapshot.stock_room_ready()
                        and snapshot.world.get("required") == "0" and snapshot.world.get("screen") == "none"
                        and snapshot.has_recorded_text(opening["key"])
                        and (opening["key"] != "ChronosRevealFollowUp" or self.chronos_followup_exited(snapshot, opening))
                        and any(action["kind"] == "advance" and action["key"] == opening["key"]
                                and self.stock_room_scope(action["before"]) == scope
                                and action["after"].get("screen") == "none" for action in self.history))
        if "npcNavigationRevision" in offer:
            return (offer.get("npcNavigationRevision") == "1" and self.required_dialogue_offer(offer)
                    and self.required_dialogue_navigation(offer)
                    and bool(snapshot.actors) and bool(number(snapshot.world.get("required")))
                    and self.required_dialogue_ready(snapshot, snapshot.world, snapshot.actors, offer["key"]))
        if offer.get("purpose") == "godBoonPickup":
            return (self.god_boon_pickup(offer) and bool(snapshot.actors or self.primary_room_action(snapshot, offer))
                    and snapshot.stock_room_ready()
                    and snapshot.world.get("screen") == "none" and snapshot.world.get("inputAllowed") == "true")
        if offer.get("purpose") == "chaosTrialPickup":
            return (self.chaos_trial_pickup(offer) and self.chaos_trial_navigation(snapshot, offer)
                    and bool(self.required_use_roster(snapshot, offer))
                    and snapshot.phase == "active" and snapshot.stock_room_ready()
                    and snapshot.world.get("screen") == "none" and snapshot.world.get("inputAllowed") == "true"
                    and bool(number(snapshot.world.get("required"))) and snapshot.world.get("hostiles") == "0")
        if retired := self.nemesis_exit_retirement(snapshot):
            return (self.nemesis_exit_room(snapshot) and snapshot.actors == retired["nemesisActors"]
                    and self.nemesis_replacement_offer(snapshot, offer, retired["intent"]["id"]))
        if mature_garden_harvest(offer) and "gardenNavigationRevision" in offer:
            return self.garden_harvest_source(snapshot, offer)
        if (offer.get("kind") == "clear" and (offer.get("method") in {"ordinary", "encounter", "guardianKill"}
                or (offer.get("mode") == "clear" and (snapshot.world.get("wave") == "none" or snapshot.guardian_room()))
                or "guardianParent" in offer or "guardianActor" in offer)):
            if not snapshot.clear_offer_ready(offer):
                return False
            if snapshot.hecate_aftermath_quote(offer):
                parent = self.settled_hecate_parent(snapshot)
                if not parent or ("guardianActor" in offer and offer["guardianActor"] != parent["targetId"]):
                    return False
                if {"survivorSeat", "survivorActor"} & offer.keys():
                    return snapshot.survivor_clear(offer)
            if self.guardian_kill_recorded(snapshot, offer):
                return False
            if offer.get("method") == "guardianKill" and ({"survivorSeat", "survivorActor"} & offer.keys()):
                return snapshot.survivor_clear(offer)
        if offer.get("purpose") == "arachneCocoon":
            return self.cocoon_reoffer_allowed(snapshot, offer) and self.cocoon_source(snapshot, offer)
        if (offer.get("kind") == "exit" and offer.get("mode") == "survivorUse"
                and not self.survivor_exit_source(snapshot, offer)):
            return False
        if (offer.get("mode") == "survivorUse" and "requiredUseRetryFor" not in offer
                and any(prior.get("survivorReward") and prior["offer"]["id"] == offer.get("id")
                        and self.stock_room_scope(prior["before"]) == self.stock_room_scope(snapshot.world)
                        for prior in self.required_use_recoveries)):
            return False
        if (offer.get("kind") == "interact" and "requiredLootRetry" not in offer
                and any(("maxHp" in prior or prior.get("seleneOpen")) and prior["offer"]["id"] == offer.get("id")
                        and self.stock_room_scope(prior["before"]) == self.stock_room_scope(snapshot.world)
                        for prior in self.required_use_recoveries)):
            return False
        if offer.get("purpose") == "palaceReturn":
            return self.palace_source(snapshot, offer)
        if offer.get("purpose") == "familyRescue":
            return self.family_rescue_source(snapshot, offer)
        if offer.get("handler") == "UseScyllaPearl":
            return snapshot.scylla_pearl_offer(offer) and self.scylla_pearl_roster(snapshot, offer)
        if offer.get("purpose") == "seleneSpell":
            return self.spell_opening_source(snapshot, offer)
        if offer.get("kind") == "spell":
            return self.spell_selection_source(snapshot, offer)
        return (snapshot.actors or (snapshot.phase == "presentation" and offer.get("kind") != "clear")
                or snapshot.survivor_action(offer) or self.primary_room_action(snapshot, offer))

    def begin_action(self, intent):
        before = self.last
        following = None
        if "followingGuardianChild" in intent:
            following = self.following_guardian_child(before)
            require(following and following["token"] == intent["token"]
                    and following["proof"] == intent["followingGuardianChild"],
                    "Next guardian child intent lacks the live successor and the drained original request")
        require(before and (not self.pending or following) and not self.replay,
                "Action journal overlaps an unresolved request")
        require(intent["request"] not in self.death_interrupted_requests,
                "An action interrupted by stock death cannot be submitted again")
        require(intent["token"] not in self.cancelled_tokens, "The cancelled stock offer cannot be submitted again")
        offer = before.offered.get(intent["token"])
        require(offer and offer["kind"] == intent["kind"] and offer["key"] == intent["key"]
                and before.world["generation"] == intent["generation"] and "parentRequest" not in offer,
                "Action has no matching live offer at its source generation")
        if offer.get("handler") == "TradeScreenDecline":
            require(all(intent.get(field) == offer.get(field) for field in ("id", "handler")),
                    "Nemesis decline intent disagrees with the original native button")
        if offer.get("purpose") == "chaosTrialPickup" and offer.get("lootNavigation") == "stock_use":
            require(all(intent.get(field) == offer.get(field) for field in CHAOS_TRIAL_USE_FIELDS),
                    "Chaos Trial intent disagrees with its native interactor or owner")
        if offer.get("purpose") == "chaosSecretExit":
            require(all(intent.get(field) == offer.get(field) for field in (*CHAOS_EXIT_FIELDS, "id", "handler")),
                    "Chaos exit intent disagrees with its original native door or interactor")
        if offer.get("purpose") == "maxHealthPickup" and offer.get("lootNavigation") == "stock_use":
            require(all(intent.get(field) == offer.get(field) for field in (*MAX_HEALTH_USE_FIELDS, "id", "handler")),
                    "Max health intent disagrees with its original native drop, interactor or owner")
        require(not self.deferred_approach(before, offer), "This optional stock approach is deferred for the current room visit")
        if offer.get("purpose") in {"anomalyStart", "anomalyCapture"}:
            require(all(intent.get(key) == offer.get(key) for key in ("id", "handler", "actorSeat", "actorId")),
                    "Anomaly intent disagrees with the original target or primary actor")
        if offer.get("purpose") == "chronosRevealFollowUp":
            require(all(intent.get(key) == offer.get(key) for key in
                        ("id", "handler", "actorSeat", "actorId", "weapon", "chronosHitRetryFor",
                         "chronosHitNavigation", "attackRange", "stockWeaponRange")),
                    "Chronos intent disagrees with the original NPC, primary actor or equipped weapon")
        require(self.fresh_gathering_offer(before, offer), "This stock gathering site needs a verified lower health")
        require(self.valid_clear_restart(before, offer), "Clear requires a fresh stock offer linked to the settled request")
        if offer.get("clearSettled"):
            require(intent.get("clearSettled") == offer["clearSettled"], "Clear intent omitted its settled stock request")
        if "clearFallback" in offer or "clearFallback" in intent:
            require(all(intent.get(field) == offer.get(field) for field in ("clearFallback", "method", "wave")),
                    "Clear intent disagrees with its linked stock batch")
        if offer.get("method") == "encounter":
            require(intent.get("method") == "encounter" and intent.get("wave") == offer["wave"],
                    "Encounter clear intent disagrees with its original stock offer")
            if "guardianParent" in offer:
                require(all(intent.get(field) == offer[field] for field in ("guardianParent", "guardianActor")),
                        "Guardian reinforcement intent disagrees with its native parent")
        if offer.get("method") == "guardianKill":
            require(all(intent.get(field) == offer[field] for field in ("method", "wave", "targetId", "targetName")),
                    "Guardian kill intent disagrees with its original stock target")
        require(not self.already_browsed(before, offer), "This stock menu navigation was already attempted at this position")
        survivor = before.survivor_action(offer)
        require(self.action_source(before, offer), "Action has no four-actor, stock presentation or eligible same-room party readback")
        if self.nemesis_exit_retirement(before):
            require(all(intent.get(field) == offer.get(field) for field in ("id", "handler")),
                    "Nemesis replacement intent did not name the live stock door")
        if offer.get("purpose") == "arachneCocoon" and "actorSeat" in offer:
            require(all(intent.get(key) == offer.get(key) for key in ("actorSeat", "actorId", "id")),
                    "Cocoon intent disagrees with the native seat, actor or obstacle")
        if offer.get("mode") == "directCocoon":
            require(intent.get("mode") == "directCocoon", "Direct cocoon intent omitted its native dispatch mode")
        if offer.get("survivorSeat") or offer.get("survivorActor") or offer.get("mode") == "survivorUse":
            require(survivor and all(intent.get(key) == offer.get(key) for key in ("survivorSeat", "survivorActor")),
                    "Stock action disagrees with its exact native survivor")
        if offer.get("kind") == "spell" and offer.get("survivorSeat"):
            require(all(intent.get(field) == offer.get(field) for field in self.survivor_spell_fields()),
                    "Survivor spell intent disagrees with the native button or spell owner")
        if offer.get("mode") == "survivorUse":
            require(all(intent.get(key) == offer.get(key) for key in ("id", "handler"))
                    and intent.get("survivorExitRetryFor") == offer.get("survivorExitRetryFor")
                    and not any(action["generation"] == intent["generation"] and action.get("id") == offer["id"]
                                and action.get("handler") == offer["handler"] for action in self.history),
                    "The native survivor target was already used or differs from its offer")
        require(intent["request"] not in self.dispatch_expiries
                and not any(row["request"] == intent["request"] for row in self.continuations)
                and not any(row["request"] == intent["request"]
                            for row in self.history + self.failures + self.cocoon_observations),
                "Repeated request id")
        if self.purchase_ready:
            recovery = self.purchase_ready
            require(intent.get("purchaseRetryFor") == recovery["request"] and offer["token"] == self.purchase_token(before),
                    "Only the freshly restored stock purchase may proceed")
            self.purchase_ready = None
        else:
            require(not intent.get("purchaseRetryFor"), "Stock purchase retry has no pre-debit proof")
        if self.required_use_ready:
            recovery = self.required_use_ready
            require(intent.get("requiredUseRetryFor") == recovery["request"]
                    and intent.get("requiredUseRoot") == recovery.get("requiredUseRoot")
                    and offer["token"] == self.required_use_token(before, recovery),
                    "Only the freshly reoffered free stock pickup may proceed")
            if recovery.get("requiredDialogue") and (recovery.get("requiredUseRoot") or recovery.get("npcRecovery")):
                require(intent.get("npcNavigation") == "stock_use", "Required dialogue intent omitted native direct Use")
                require(intent.get("npcRecovery") == recovery.get("npcRecovery"),
                        "Required dialogue intent omitted its modern offset-walk recovery")
            self.required_use_ready = None
        else:
            require(not {"requiredUseRetryFor", "requiredUseRoot", "chronosHitRetryFor"} & intent.keys()
                    and not {"requiredLootRetry", "requiredUseRetryFor", "requiredUseRoot", "chronosHitRetryFor"} & offer.keys(),
                    "Required pickup retry has no original stock proof")
        if self.pickup_subject(offer, before):
            require(not any(opened["before"]["generation"] == intent["generation"]
                            and opened["sourceId"] == offer["id"] and opened["sourceName"] == offer["object"]
                            for opened in self.presentations),
                    "The stock pickup already opened its presentation in this room")
        if following:
            self.cancelled_tokens.add(self.pending[0]["token"])
            self.blocked_action = self.blocked_snapshot = None
        elif self.blocked_action:
            replacement = self.reoffered_exit(before)
            require(replacement and replacement["token"] == intent["token"],
                    "The failed exit needs a fresh offer for the same stock door in the same room")
            if self.blocked_action["request"] in self.unpressed_chaos_exits and "doorNavigation" not in offer:
                self.chaos_exit_retries[intent["request"]] = self.blocked_action["request"]
            self.blocked_action = None
            self.generation_since = intent["at"]
        self.pending = (intent, before)
        self.pending_guardian_entry_line = bool(self.guardian_entry and not before.actors and intent["kind"] == "advance")
        self.pending_ack = None
        self.pending_dispatch_expiry = None
        self.pending_use_observed = False
        self.gather_window = None
        if offer.get("method") == "guardianKill":
            self.active_bosses.add((before.generation, before.night, before.map, offer["key"]))
        if intent["kind"] == "claim" and intent["key"] == QUEST:
            require("fates_epilogue" in self.milestones and not before.credits() and before.wallet(),
                    "Fates cash-out needs a prior narrative milestone and four baseline wallets")
            self.reward_before = before.wallet()

    def anomaly_exit_fact(self, current, parent, source):
        offer = source.offered[parent["token"]]
        fact = current.stock_fact("anomalyExit", parent["request"])
        expected = dict(parentRequest=parent["request"], doorId=offer.get("id"), doorName=offer.get("object"),
                        handler="AttemptUseDoor", presentation="ExitToAnomalyPresentation",
                        destination=offer.get("destination"), departureObserved="true",
                        originGeneration=source.world["generation"], originNight=source.world["night"],
                        originInstance=source.world["instance"], originMap=source.map)
        if (self.ordinary_assigned_exit(offer) and offer["object"] == "OceanusExitDoor"
                and source.world.get("biome") == "G" and offer["destination"].startswith("B_")
                and source.stock_room_ready() and source.world.get("required") == "0"
                and all(fact.get(key) == value for key, value in expected.items())):
            return fact
        return {}

    @staticmethod
    def anomaly_capture_progress(value):
        if re.fullmatch(r"[0-9]{1,3}(?:\.[0-9]{1,15})?", value or ""):
            return float(value)
        return None

    def anomaly_capture_fact(self, snapshot):
        world = snapshot.world
        encounter = world.get("encounter")
        if encounter != "GeneratedAnomalyB" or not snapshot.map.startswith("B_Combat"):
            return {}
        fact = snapshot.stock_fact("anomalyCapture", encounter)
        seat, actor = world.get("primarySeat"), world.get("primaryActor")
        if (self.stock_room_scope(fact) == self.stock_room_scope(world)
                and seat in SEATS and number(actor)
                and (fact.get("actorSeat"), fact.get("actorId")) == (seat, actor)):
            return fact
        return {}

    def anomaly_capture_source(self, snapshot, offer):
        world = snapshot.world
        fact = self.anomaly_capture_fact(snapshot)
        if (not fact or not snapshot.members or not snapshot.stock_room_ready() or snapshot.phase != "active"
                or world.get("inputAllowed") != "true" or world.get("screen") != "none"
                or any(world.get(key) != "false" for key in ("dream", "hub", "heroDead", "handlingDeath", "primaryDown"))
                or offer.get("required") != "true" or not free_stock_use(offer) or not number(offer.get("id"))
                or any(offer.get(key) != fact[key] for key in ("actorSeat", "actorId"))):
            return False
        slot = snapshot.slots[fact["actorSeat"]]
        hero = snapshot.heroes.get(fact["actorId"], {})
        if (slot.get("actor") != fact["actorId"] or slot.get("inputBound") != "true"
                or slot.get("eligible") != "true" or hero.get("alive") != "true" or hero.get("seat") != fact["actorSeat"]):
            return False
        if offer["purpose"] == "anomalyStart":
            return (offer.get("kind") == "interact" and offer.get("key") == offer.get("object") == "CapturePointSwitch"
                    and offer.get("mode") == "use" and offer.get("handler") == "StartCapturePointEncounter"
                    and offer.get("useApproachRange") == "120" and fact.get("value") == "waiting")
        progress = self.anomaly_capture_progress(fact.get("captureProgress"))
        return (offer.get("kind") == "move" and offer.get("key") == "CapturePoint" and offer.get("mode") == "anomalyCapture"
                and offer["id"] == offer.get("captureId") == fact.get("captureId") and fact.get("value") == "active"
                and progress is not None and 0 < progress < 100)

    def anomaly_capture_effect(self, before, current, offer, ack):
        opening = offer["purpose"] == "anomalyStart"
        purpose = offer["purpose"]
        require(ack.get("purpose") == purpose and number(ack.get("captureId"))
                and all(ack.get(key) == offer[key] for key in ("actorSeat", "actorId")),
                "Anomaly capture receipt lacks the original circle or primary actor")
        fact = self.anomaly_capture_fact(current)
        if (self.stock_room_scope(current.world) != self.stock_room_scope(before.world)
                or ack.get("captureId") != fact.get("captureId")
                or any(ack.get(key) != fact.get(key) for key in ("actorSeat", "actorId"))):
            return False
        progress = self.anomaly_capture_progress(fact.get("captureProgress"))
        if opening:
            require(ack.get("reason") == "stock_anomaly_started"
                    and ack.get("sourceId") == offer["id"] and ack.get("sourceName") == offer["object"]
                    and ack.get("handlerObserved") == offer["handler"] and ack.get("pressed") == "true",
                    "Anomaly start receipt lacks the original stock use")
            observed = self.anomaly_capture_progress(ack.get("captureProgress"))
            return (fact.get("value") == "active" and observed is not None and 0 < observed < 100
                    and progress is not None and 0 < progress < 100
                    and current.world.get("waiter") != "StartCapturePoint")
        failed = ack["state"] == "failed"
        outcome = "failed" if failed else "complete"
        reason = "stock_anomaly_capture_failed" if failed else "stock_anomaly_capture_completed"
        require(ack.get("reason") == reason and ack.get("captureId") == offer["id"],
                "Anomaly capture receipt lacks the original stock outcome")
        return (fact.get("value") == outcome and progress is not None
                and progress == self.anomaly_capture_progress(ack.get("captureProgress"))
                and (progress < 100 if failed else progress >= 100))

    def unpressed_anomaly_switch(self, queue):
        if not queue or not self.pending or not self.blocked_action or self.pending_use_observed:
            return None
        failure, terminal = self.blocked_action, self.blocked_snapshot
        _, source = self.pending
        offer, ack = failure["offer"], failure["ack"]
        if (offer.get("purpose") == "anomalyStart" and self.anomaly_capture_source(source, offer)
                and self.stock_room_scope(source.world) == self.stock_room_scope(terminal.world)
                and self.anomaly_capture_fact(terminal).get("value") == "waiting"
                and (ack.get("state"), ack.get("reason"), ack.get("pressed"), ack.get("retryable"))
                == ("rejected", "stock_object_unavailable", "false", "false")
                and ack.get("dispatched") in {None, "false"}
                and all(ack.get(key) == offer[key] for key in ("purpose", "actorSeat", "actorId"))
                and not {"sourceId", "sourceName", "handlerObserved", "captureId"} & ack.keys()):
            return failure
        return None

    def retire_anomaly_switch_after_return(self, current, failure):
        intent, source = self.pending
        ack = failure["ack"]
        if (current.acks.get(intent["request"]) != ack or current.members != source.members
                or current.identity != source.identity or current.boot != source.boot):
            return
        loaded = self.stock_death_arrival(source, current)
        if not loaded:
            return
        self.anomaly_switch_returns.append({"request": intent["request"], "token": intent["token"],
                                            "before": source.world, "after": current.world, "loaded": loaded,
                                            "ack": ack, "actors": current.actors})
        self.cancelled_tokens.add(intent["token"])
        self.pending = None
        self.blocked_action = None
        self.blocked_snapshot = None

    @staticmethod
    def anomaly_dialogue(current, fact):
        world = current.world
        return (fact.get("value") == "dialogue" and current.phase == "presentation"
                and world.get("screen") == "Dialog" and world.get("waiter") == "NarrativeLineNextInput"
                and world.get("dialogue") in {"ChronosAnomalyIntro01", "ChronosAnomalyIntro01_B"}
                and all(number(world.get(key)) for key in ("line", "sourceId", "screenInstance"))
                and world.get("inputAllowed") == "false")

    def observe_anomaly_departure(self, current, queue):
        if not self.pending or not queue or self.anomaly_departure:
            return
        parent, source = self.pending
        if parent["kind"] != "exit":
            return
        fact = self.anomaly_exit_fact(current, parent, source)
        ack = current.acks.get(parent["request"], {})
        dispatched = (ack.get("state") == "accepted" and ack.get("pressed") in {None, "true"}
                      or ack.get("state") == "failed" and ack.get("pressed") == "true"
                      and ack.get("retryable") == "false" and ack.get("reason") == "stock_exit_transition_unconfirmed")
        if (self.anomaly_dialogue(current, fact) and dispatched
                and ack.get("focus") == fact["doorId"] and ack.get("departureObserved") == "true"
                and all(ack.get(key) == parent[key] for key in ("request", "kind", "key", "token", "generation"))
                and self.anomaly_origin(current, source)):
            self.anomaly_departure = {"request": parent["request"], "door": fact,
                                      **{key: current.world[key] for key in ("dialogue", "sourceId", "screenInstance")}}

    def anomaly_origin(self, current, source):
        world = current.world
        seat, actor = world.get("primarySeat"), world.get("primaryActor")
        return (self.stock_room_scope(world) == self.stock_room_scope(source.world)
                and current.members == source.members and current.identity == source.identity and current.boot == source.boot
                and world.get("encounter") == source.world.get("encounter") and world.get("required") == "0"
                and (seat, actor) == (source.world.get("primarySeat"), source.world.get("primaryActor"))
                and current.slots.get(seat, {}).get("actor") == actor
                and current.heroes.get(actor, {}).get("alive") == "true"
                and all(world.get(field) == "false" for field in ("hub", "dream", "heroDead", "handlingDeath", "primaryDown")))

    def anomaly_line_offer(self, current, offer):
        parent, source = self.pending
        fact = self.anomaly_exit_fact(current, parent, source)
        world = current.world
        return (self.anomaly_dialogue(current, fact) and self.anomaly_origin(current, source)
                and offer.get("purpose") == "anomalyExit" and offer.get("parentRequest") == parent["request"]
                and offer.get("kind") == "advance" and offer.get("event") == world["waiter"]
                and offer.get("key") == world["dialogue"] == self.anomaly_departure["dialogue"]
                and offer.get("line") == world["line"]
                and all(offer.get(key) == fact[key] for key in ("doorId", "destination", "presentation"))
                and all(offer.get(key) == world[key] == self.anomaly_departure[key] for key in ("screenInstance", "sourceId"))
                and not any(row["parentRequest"] == parent["request"] and row.get("line") == offer["line"]
                            for row in self.continuations))

    def anomaly_line_effect(self, current, intent, ack, closed):
        parent, source = self.pending
        fact = self.anomaly_exit_fact(current, parent, source)
        world = current.world
        if not self.anomaly_origin(current, source):
            return False
        if closed:
            return (fact.get("value") == "departing" and world.get("screen") == "none"
                    and world.get("waiter") in {None, "none"})
        return (self.anomaly_dialogue(current, fact) and world.get("dialogue") == intent["key"]
                and number(world["line"]) >= number(ack["observedLine"])
                and all(world[key] == intent[key] for key in ("screenInstance", "sourceId")))

    def anomaly_loaded(self, current):
        parent, source = self.pending
        fact = self.anomaly_exit_fact(current, parent, source)
        if fact.get("value") != "arrived" or fact.get("loadObserved") != "true" or self.is_unconfirmed(current):
            return None
        if current.generation == source.generation or current.generation not in self.room_events:
            return None
        destination = fact["destination"]
        loaded = self.scoped_arrival(source, current, destination)
        expected = dict(arrivedGeneration=current.world["generation"], arrivedNight=current.world["night"],
                        arrivedInstance=current.world["instance"], arrivedMap=destination)
        require(all(fact.get(key) == value for key, value in expected.items())
                and loaded.get("dream") == "false" and self.newer_room_event(source, loaded),
                "Anomaly arrival disagrees with its native door and adjacent loaded-room event")
        return {"request": parent["request"], "departure": self.anomaly_departure["door"], "arrival": fact, "loaded": loaded}

    def finish_anomaly_departure(self, current):
        if not self.anomaly_departure or self.continuation_pending:
            return
        if self.anomaly_arrivals and self.anomaly_arrivals[-1]["request"] == self.anomaly_departure["request"]:
            arrival = self.anomaly_arrivals[-1]
        else:
            arrival = self.anomaly_loaded(current)
            if not arrival:
                return
            self.anomaly_arrivals.append(arrival)
        if (current.stock_room_ready() and current.actors
                and self.stock_room_scope(current.world) == self.stock_room_scope(arrival["loaded"])):
            self.pending = None
            self.blocked_action = None
            self.blocked_snapshot = None
            self.anomaly_departure = None

    def continuation_offer(self, snapshot, offer):
        if not self.pending or offer.get("mode") != "notify" or offer["token"] in self.cancelled_tokens:
            return False
        if self.anomaly_departure:
            return self.anomaly_line_offer(snapshot, offer)
        if self.blocked_action:
            return False
        parent, source = self.pending
        attack = source.offered[parent["token"]]
        target = self.clear_single_target(attack)
        receipt = snapshot.acks.get(parent["request"], {})
        world = snapshot.world
        biome = (source.map or "")[:1]
        if (not target or source.world.get("dream") != "false" or offer.get("parentRequest") != parent["request"]
                or not re.fullmatch(r"[FGHINOPQ]_Boss0[12]", source.map or "")
                or parent["key"] not in BOSS_ENCOUNTERS.get(biome, ()) or source.world.get("encounter") != parent["key"]
                or snapshot.members != source.members or snapshot.identity != source.identity or snapshot.boot != source.boot
                or self.stock_room_scope(world) != self.stock_room_scope(source.world)
                or not snapshot.stock_room_ready() or snapshot.phase != "presentation"
                or receipt.get("state") != "accepted" or receipt.get("workerInFlight") != "1"
                or any(receipt.get(field) != parent[field] for field in ("request", "generation", "kind", "key", "token"))
                or not number(offer.get("screenInstance")) or offer["screenInstance"] != world.get("screenInstance")
                or offer.get("event") != world.get("waiter")):
            return False
        if world.get("screen") == "RunClear":
            return (source.map in {"I_Boss01", "Q_Boss01", "Q_Boss02"}
                    and offer.get("kind") == "close" and offer.get("key") == "RunClear"
                    and offer.get("handler") == "CloseRunClearScreen" and offer.get("event") == "ScreenInputRunClear"
                    and bool(number(offer.get("id"))))
        return (world.get("screen") == "Dialog" and offer.get("kind") == "advance"
                and offer.get("event") == "NarrativeLineNextInput" and offer.get("sourceId") == world.get("sourceId") == target
                and bool(number(offer.get("line"))) and offer["line"] == world.get("line"))

    @staticmethod
    def continuation_fields(offer):
        if offer.get("purpose") == "anomalyExit":
            return ("parentRequest", "screenInstance", "event", "line", "sourceId",
                    "purpose", "doorId", "destination", "presentation")
        return ("parentRequest", "screenInstance", "event", "handler", "id") if offer["kind"] == "close" else (
            "parentRequest", "screenInstance", "event", "line", "sourceId")

    def begin_continuation(self, intent):
        before = self.last
        require(before and not self.continuation_pending and not self.replay, "A stock continuation is already outstanding")
        offer = before.offered.get(intent["token"])
        require(offer and self.continuation_offer(before, offer)
                and intent["generation"] == before.world["generation"]
                and all(intent.get(field) == offer.get(field) for field in ("kind", "key", *self.continuation_fields(offer))),
                "Continuation must match the live stock presentation of the original request")
        scope = self.continuation_fields(offer)
        require(intent["request"] != self.pending[0]["request"] and intent["request"] not in self.dispatch_expiries
                and intent["request"] not in self.death_interrupted_requests
                and not any(row["request"] == intent["request"] for row in self.history + self.failures)
                and not any(row["request"] == intent["request"] or all(row.get(key) == intent[key] for key in scope)
                            for row in self.continuations), "Continuation request or stock line was already used")
        self.continuation_pending = (intent, before)
        self.continuation_failed = None

    def check_continuation(self, current, event):
        if not self.continuation_pending:
            return
        intent, before = self.continuation_pending
        offer, world = before.offered[intent["token"]], before.world
        ack = current.acks.get(intent["request"])
        if not ack:
            return
        if self.continuation_failed:
            require(ack == self.continuation_failed, "Authority changed the terminal boss continuation receipt")
            return
        state = ack.get("state")
        anomaly = self.anomaly_departure
        require(all(ack.get(key) == intent[key] for key in ("request", "generation", "token")),
                "Boss continuation receipt disagrees with its native request")
        pre_dispatch = (state == "rejected" and ack.get("reason") in {"request_busy", "offer_stale_or_unavailable"}
                        and (ack.get("kind"), ack.get("key")) in {(intent["kind"], intent["key"]), ("unknown", "unknown")}
                        and ack.get("dispatched") == ack.get("pressed") == "false"
                        and all(ack.get(key) == "0" for key in ("workerStarted", "workerPending", "workerInFlight")))
        if pre_dispatch:
            self.continuation_failed = ack
            return
        require(all(ack.get(key) == intent[key] for key in ("kind", "key", *self.continuation_fields(offer))),
                "Boss continuation receipt disagrees with its native screen or line")
        if state in {"failed", "rejected"}:
            self.continuation_failed = ack
            return
        require(state in {"accepted", "completed"}, "Unknown boss continuation receipt state")
        if state == "accepted":
            return
        observed_scope = (ack.get("observedGeneration"), ack.get("observedMap"), ack.get("observedNight"), ack.get("observedInstance"))
        require(observed_scope == self.stock_room_scope(world) and ack.get("dispatched") == "true" and ack.get("pressed") == "false",
                "Boss continuation was not observed through its exact stock waiter in the original room")
        closed = ack.get("screenClosed") == "true"
        if intent["kind"] == "close":
            require(ack.get("reason") == "stock_run_clear_closed" and closed and ack.get("handlerObserved") == intent["handler"],
                    "RunClear receipt does not prove the original stock handler closed both screens")
        else:
            line = number(ack.get("observedLine"))
            require(ack.get("reason") == "stock_dialogue_advanced"
                    and (closed and "observedLine" not in ack or not closed and line is not None and line > int(intent["line"])),
                    "Boss dialogue receipt does not prove the original stock line advanced")
        if current.generation == before.generation:
            require(self.stock_room_scope(current.world) == observed_scope, "Boss continuation changed its original room instance")
            if (current.world.get("screenInstance") == intent["screenInstance"]
                    and current.world.get("screen") == world.get("screen")
                    and (intent["kind"] == "close" or current.world.get("line") == intent["line"])):
                return
            if anomaly and not self.anomaly_line_effect(current, intent, ack, closed):
                return
        else:
            require(current.generation == before.generation + 1, "Boss continuation arrived beyond the adjacent stock room")
            if current.generation not in self.room_events:
                return
            if anomaly and (not closed or not self.anomaly_loaded(current)):
                return
        self.continuations.append({**intent, "before": world, "after": current.world, "ack": ack})
        self.continuation_progress[intent["parentRequest"]] = event["at"]
        self.cancelled_tokens.add(intent["token"])
        self.continuation_pending = None

    def dispatch_expiry_matches(self, current, intent, before, ack, queue):
        if (not queue or self.pending_ack or self.blocked_action or ack.get("state") != "rejected"
                or ack.get("reason") not in {"offer_stale_or_unavailable", "request_busy"}
                or any(ack.get(field) != intent[field] for field in ("request", "generation", "token"))):
            return False
        metadata = (ack.get("kind"), ack.get("key"))
        unknown = metadata == ("unknown", "unknown")
        fields = {"campaignAck", "request", "generation", "token", "kind", "key", "state", "reason"}
        legacy = unknown and ack["reason"] == "offer_stale_or_unavailable" and ack.keys() == fields
        if not legacy:
            offer = before.offered[intent["token"]]
            zero = {"dispatched": "false", "pressed": "false", "workerStarted": "0", "workerPending": "0", "workerInFlight": "0"}
            quote = {"quotedGeneration": intent["generation"], "quotedId": offer.get("id") or self.clear_single_target(offer),
                     "quotedWave": offer.get("wave"), "quotedMethod": offer.get("method"),
                     **{key: offer.get(key) for key in ("survivorSeat", "survivorActor", "zeroCosts",
                                                        "guardianParent", "guardianActor")}}
            if (not (unknown or metadata == (intent["kind"], intent["key"]))
                    or not ack.keys() <= fields | zero.keys() | quote.keys()
                    or any(ack.get(key) != value for key, value in zero.items())
                    or ("guardianParent" in offer and not unknown and any(
                        ack.get(field) != offer.get(field) for field in ("guardianParent", "guardianActor")))
                    or any(key in ack and ack[key] != value for key, value in quote.items())):
                return False
        return ack["reason"] != "offer_stale_or_unavailable" or intent["token"] not in current.offered

    @staticmethod
    def clear_single_target(offer):
        if (offer.get("kind") == "clear" and offer.get("mode") == "clear" and offer.get("method") in {"damage", "guardianKill"}
                and number(offer.get("targetId"))):
            return offer["targetId"]
        return None

    def guardian_kill_recorded(self, snapshot, offer):
        target = self.clear_single_target(offer)
        return snapshot.guardian_room() and target is not None and any(
            action.get("method") == "guardianKill" and action.get("targetId") == target
            and action["key"] == offer["key"] and self.stock_room_scope(action["before"]) == self.stock_room_scope(snapshot.world)
            for action in self.history)

    def settled_hecate_parent(self, snapshot):
        scope, encounter = self.stock_room_scope(snapshot.world), snapshot.world.get("encounter")
        return next((action for action in reversed(self.history)
                     if action.get("method") == "guardianKill" and action.get("targetName") == "Hecate"
                     and action["key"] == encounter and action["ack"].get("targetDead") == "true"
                     and self.stock_room_scope(action["before"]) == scope), None)

    def record_dispatch_expiry(self, current, intent, before, ack, queue, fresh_offer=None, nemesis_actors=None):
        self.dispatch_expiries[intent["request"]] = {
            "intent": intent, "queueRecord": queue, "ack": ack, "before": before.world, "after": current.world,
        }
        if fresh_offer:
            self.dispatch_expiries[intent["request"]]["freshOffer"] = fresh_offer
        if nemesis_actors:
            self.dispatch_expiries[intent["request"]]["nemesisActors"] = nemesis_actors
        self.cancelled_tokens.add(intent["token"])
        self.pending = None
        self.blocked_action = None
        self.pending_dispatch_expiry = None

    def check_action(self, current, events, event, queue=None):
        if not self.pending:
            return
        intent, before = self.pending
        ack = current.acks.get(intent["request"])
        if not ack:
            return
        if (self.pending_dispatch_expiry and ack == self.blocked_action["ack"]
                and (ack["reason"] != "offer_stale_or_unavailable" or intent["token"] not in current.offered)):
            self.record_dispatch_expiry(current, intent, before, ack, self.pending_dispatch_expiry)
            return
        offer = before.offered[intent["token"]]
        expired = self.dispatch_expiry_matches(current, intent, before, ack, queue)
        target = self.clear_single_target(offer) if offer.get("method") == "damage" else None
        target_expiry = (expired and "clearFallback" not in offer and "guardianParent" not in offer and not offer.get("id")
                         and target is not None and ack.get("quotedId") == target)
        if expired and not target_expiry:
            self.record_dispatch_expiry(current, intent, before, ack, queue)
            return
        self.pending_ack = ack
        chronos_followup = offer.get("purpose") == "chronosRevealFollowUp"
        observed_fields = ("handlerObserved", "departureObserved")
        if not chronos_followup:
            observed_fields += ("sourceId", "sourceName")
        self.pending_use_observed |= (ack.get("pressed") not in {None, "false"}
                                      or ack.get("dispatched") not in {None, "false"}
                                      or any(key in ack for key in observed_fields)
                                      or any(ack.get(key) not in {None, "0"}
                                             for key in ("workerStarted", "workerPending", "workerInFlight", "workerReturned"))
                                      or ((offer.get("mode") == "survivorUse" or intent["kind"] in {"exit", "dialogue"}) and any(
                                          ack.get(key) not in {None, "false"}
                                          for key in ("scheduled", "useStarted", "workerScheduled"))))
        if chronos_followup:
            self.pending_use_observed |= (ack.get("attacked") not in {None, "false"}
                                          or ack.get("attackSamples") not in {None, "0"}
                                          or ack.get("hitObserved") not in {None, "false"} or "sourceWeapon" in ack)
        for key in ("generation", "kind", "key", "token"):
            require(ack.get(key) == intent[key], f"Authority receipt for {intent['request']} disagrees on {key}")
        state = ack.get("state")
        require(state in {"accepted", "completed", "rejected", "failed"}, "Unknown authority action receipt state")
        if chronos_followup and state in {"accepted", "completed"}:
            require(ack.get("chronosHitRetryFor") == offer.get("chronosHitRetryFor"),
                    "Chronos hit receipt disagrees with the original approach link")
            if ack.get("attacked") == "true":
                require(self.chronos_hit_range(ack, require_near=True)
                        and all(ack.get(field) == offer.get(field) for field in
                                ("chronosHitNavigation", "attackRange", "stockWeaponRange")),
                        "Chronos attack lacks its original navigation and stock weapon range")
        direct_trial = offer.get("purpose") == "chaosTrialPickup" and offer.get("lootNavigation") == "stock_use"
        if direct_trial and ack.get("dispatched") == "true":
            require(ack.get("pressed") == "false" and self.stock_loot_range(ack)
                    and all(ack.get(field) == offer.get(field) for field in (*CHAOS_TRIAL_USE_FIELDS, "requiredUseRoot")),
                    "Chaos Trial dispatch lacks the original in-range interactor and reward owner")
        if offer.get("purpose") == "maxHealthPickup" and offer.get("lootNavigation") == "stock_use" and ack.get("dispatched") == "true":
            require(ack.get("pressed") == "false" and self.stock_loot_range(ack)
                    and all(ack.get(field) == offer.get(field) for field in (*MAX_HEALTH_USE_FIELDS, "requiredLootRetry")),
                    "Max health dispatch lacks the original in-range interactor and reward owner")
        if offer.get("npcRecovery") == "offset_unpressed" and ack.get("dispatched") == "true":
            require(ack.get("pressed") == "false" and self.required_dialogue_direct_range(ack)
                    and all(ack.get(field) == offer.get(field) for field in
                            ("requiredUseRetryFor", "requiredUseRoot", "npcNavigation", "npcRecovery", "directRange", "stockRange")),
                    "Recovered NPC dispatch lacks the original in-range stock Use and unpressed offset link")
        chaos_exit = offer.get("purpose") == "chaosSecretExit"
        if chaos_exit and ack.get("dispatched") == "true":
            require(ack.get("pressed") == "false" and self.chaos_exit_range(ack, require_near=True)
                    and ack.get("purpose") == "chaosSecretExit"
                    and all(ack.get(field) == offer.get(field) for field in CHAOS_EXIT_FIELDS),
                    "Chaos door dispatch lacks its original in-range interactor or retry links")
        loot_retry = offer.get("requiredLootRetry")
        if loot_retry and state in {"accepted", "completed"}:
            require(ack.get("requiredLootRetry") == loot_retry,
                    "Required loot receipt does not name the original failed request")
            reason = "stock_max_health_pickup_observed" if self.max_health_offer(offer) else "stock_presentation_observed"
            if self.free_required_spell(offer):
                reason = "stock_spell_presentation_observed"
            require(state != "completed" or ack.get("reason") == reason,
                    "Required loot retry did not confirm its native effect")
        require(ack.get("reason") not in {"offer_stale_or_unavailable", "request_busy"} or state == "rejected",
                "Pre-dispatch refusal has an incompatible authority receipt state")
        if self.blocked_action:
            require(ack == self.blocked_action["ack"], "Authority changed a terminal action receipt")
            return
        if self.continuation_pending and state != "accepted" and not (self.anomaly_departure and state == "failed"):
            return
        if (intent["kind"] == "clear" and self.clear_restart
                and self.clear_restart["scope"] == self.clear_scope(before)
                and self.valid_clear_restart(before, offer)):
            self.clear_restart = None
        capture = offer.get("purpose") in {"anomalyStart", "anomalyCapture"}
        capture_failed = (offer.get("purpose") == "anomalyCapture" and state == "failed"
                          and ack.get("reason") == "stock_anomaly_capture_failed")
        if capture_failed and not self.anomaly_capture_effect(before, current, offer, ack):
            return
        if state in {"failed", "rejected"}:
            safe_marker = ("pressed" not in ack and "retryable" not in ack
                           or ack.get("pressed") == "false" and ack.get("retryable") == "true")
            retryable = (state == "failed" and ack.get("reason") == "stock_target_unreachable"
                         and intent["kind"] == "exit" and offer.get("mode") == "use" and number(offer.get("id"))
                         and before.actors and number(before.world.get("instance")) and safe_marker
                         and self.exit_scope(current) == self.exit_scope(before))
            chaos_door = (self.ordinary_assigned_exit(offer) and offer.get("object") == "SecretExitDoor"
                          and self.chaos_exit_room(before))
            if chaos_door:
                retryable = retryable and not chaos_exit and not self.pending_use_observed
            attempt = {**intent, "before": before.world, "after": current.world, "ack": ack,
                       "offer": offer, "scope": self.exit_scope(before), "retryable": bool(retryable)}
            self.failures.append(attempt)
            if capture_failed:
                self.cancelled_tokens.add(intent["token"])
                self.pending = None
                return
            self.blocked_action = attempt
            self.blocked_snapshot = current
            if retryable and chaos_door and queue and ack.get("pressed") == "false":
                self.unpressed_chaos_exits[intent["request"]] = attempt
            if target_expiry:
                # Existing transcripts recorded this terminal failure before supporting targetId.
                self.pending_dispatch_expiry = queue
            if retryable:
                self.pending = None
            return
        if offer.get("survivorSeat"):
            require(all(ack.get(key) == offer[key] for key in ("survivorSeat", "survivorActor")),
                    "Authority action receipt disagrees with the offered survivor")
        unnumbered = intent["kind"] == "clear" and before.world.get("wave") == "none"
        if offer.get("method") == "ordinary":
            require(ack.get("method") == "ordinary" and before.clear_wave_matches({**offer, "wave": ack.get("wave")})
                    and (offer.get("wave") != "none" or ack.get("wave") == "none")
                    and not any(field in ack for field in ("targetId", "targetName", "damageUnit")),
                    "Ordinary clear receipt disagrees with its exact stock wave")
        if state != "completed" or self.anomaly_departure:
            return
        if chronos_followup:
            if self.check_chronos_followup_hit(before, current, offer, ack):
                self.confirm_action(intent, before, current, ack)
            return
        if capture:
            if self.anomaly_capture_effect(before, current, offer, ack):
                self.confirm_action(intent, before, current, ack)
            return
        if self.pending_guardian_entry_line:
            require(ack.get("reason") == "stock_dialogue_advanced",
                    "Guardian entry advance lacks the original native line and receipt")
            world = current.world
            if (self.stock_room_scope(world) == self.stock_room_scope(before.world) and current.stock_room_ready()
                    and (world.get("screen") == "Dialog" and world.get("dialogue") == offer["key"]
                         and world.get("waiter") == "NarrativeLineNextInput"
                         and (number(world.get("line")) or 0) > int(before.world["line"])
                         or world.get("screen") == "none" and world.get("waiter") in {None, "none"})):
                self.confirm_action(intent, before, current, ack)
            return
        if offer.get("purpose") == "godBoonPickup":
            money = before.stock_fact("resource", "Money").get("value")
            require(self.god_boon_pickup(offer) and ack.get("reason") == "stock_presentation_observed"
                    and ack.get("purpose") == offer["purpose"] and ack.get("godLoot") == "true"
                    and ack.get("handlerObserved") == "UseLoot" and ack.get("boonOpened") == "true"
                    and number(money) is not None and ack.get("moneyBefore") == ack.get("moneyAfter") == money
                    and ack.get("requiredLootRetry") == offer.get("requiredLootRetry"),
                    "Required god boon opening lacks its native UseLoot callback and unchanged wallet")
        if offer.get("purpose") == "chaosTrialPickup":
            money = before.stock_fact("resource", "Money").get("value")
            require(self.chaos_trial_pickup(offer) and self.chaos_trial_navigation(before, offer)
                    and ack.get("reason") == "stock_presentation_observed"
                    and ack.get("purpose") == "chaosTrialPickup" and ack.get("trialLoot") == "true"
                    and ack.get("handlerObserved") == "UseLoot" and ack.get("boonOpened") == "true"
                    and number(money) is not None and ack.get("moneyBefore") == ack.get("moneyAfter") == money
                    and ack.get("requiredLootRetry") == offer.get("requiredLootRetry")
                    and ack.get("requiredUseRoot") == offer.get("requiredUseRoot"),
                    "Chaos Trial opening lacks its native UseLoot callback and unchanged wallet")
        if offer.get("purpose") == "chaosTrialPick" or ack.get("reason") == "stock_chaos_trial_selected":
            if self.check_chaos_trial_selection(before, current, offer, ack):
                self.confirm_action(intent, before, current, ack)
            return
        if before.world.get("screen") == "TradeScreen" or offer.get("handler") == "TradeScreenDecline":
            if self.check_trade_decline(before, current, offer, ack):
                self.confirm_action(intent, before, current, ack)
            return
        if before.map == CHILDHOOD_ROOM and not self.legacy_childhood_intro(before, offer):
            if self.check_childhood_action(before, current, offer, ack):
                self.confirm_action(intent, before, current, ack)
            return
        if self.death_presentation:
            if self.check_death_dialogue(before, current, offer, ack):
                self.confirm_action(intent, before, current, ack)
            return
        if "npcNavigationRevision" in offer or ack.get("reason") == "stock_npc_dialogue_observed":
            if self.check_required_dialogue_opening(before, current, offer, ack):
                self.confirm_action(intent, before, current, ack)
            return
        if (intent["kind"] == "advance" and (opening := self.required_dialogue_opening(before))
                and intent["key"] == opening["key"]):
            if self.check_required_dialogue_line(before, current, offer, ack, self.required_dialogue_subject(opening)):
                self.confirm_action(intent, before, current, ack)
            return
        if ack.get("reason") == "stock_garden_harvest_observed" or (mature_garden_harvest(offer)
                and "gardenNavigationRevision" in offer):
            if self.check_garden_harvest(before, current, offer, ack):
                self.confirm_action(intent, before, current, ack)
            return
        if offer.get("method") == "encounter":
            self.check_encounter_clear(before, current, offer, ack)
            self.confirm_action(intent, before, current, ack)
            return
        if offer.get("mode") == "directCocoon":
            if self.check_direct_cocoon(before, current, offer, ack):
                self.confirm_action(intent, before, current, ack)
            return
        if offer.get("purpose") == "arachneCocoon" or ack.get("reason") in {"stock_cocoon_broken", "stock_cocoon_break_observed"}:
            if self.check_cocoon_break(before, current, offer, ack):
                if ack["reason"] == "stock_cocoon_broken":
                    self.confirm_action(intent, before, current, ack)
                else:
                    self.observe_cocoon_break(intent, before, current, offer, ack)
            return
        if before.guardian_clear_quote(offer):
            if self.check_guardian_clear(before, current, offer, ack):
                self.confirm_action(intent, before, current, ack)
            return
        if unnumbered:
            require(before.clear_offer_ready(offer) and ack.get("wave", "none") == "none"
                    and ack.get("method", offer.get("method")) == offer.get("method"),
                    "Unnumbered clear receipt disagrees with its original stock encounter")
            if (self.stock_room_scope(current.world) != self.stock_room_scope(before.world)
                    or current.world.get("encounter") != intent["key"] or current.world.get("wave") != "none"
                    or not current.stock_room_ready()):
                return
            if offer.get("method") != "ordinary":
                started = number(ack.get("workerStarted"))
                require(ack.get("reason") == "stock_clear_returned" and ack.get("workerSettled") == "true"
                        and ack.get("workerPending") == ack.get("workerInFlight") == "0"
                        and started and started == number(ack.get("workerReturned")) and number(ack.get("resolved")),
                        "Unnumbered clear receipt does not prove the original worker returned")
                self.confirm_action(intent, before, current, ack)
                return
        if offer.get("method") == "ordinary":
            self.check_ordinary_clear(ack)
            self.confirm_action(intent, before, current, ack)
            return
        if offer.get("purpose") == "palaceReturn" or ack.get("reason") == "stock_palace_presentation_observed":
            if self.check_palace_opening(before, current, offer, ack):
                self.confirm_action(intent, before, current, ack)
                self.palace_opening = (self.history[-1], current)
            return
        if offer.get("purpose") == "familyRescue" or ack.get("reason") == "stock_family_rescue_presentation_observed":
            if self.check_family_rescue(before, current, offer, ack):
                self.confirm_action(intent, before, current, ack)
            return
        if offer.get("handler") == "UseScyllaPearl" or ack.get("reason") == "stock_scylla_pearl_observed":
            if self.check_scylla_pearl(before, current, offer, ack):
                self.confirm_action(intent, before, current, ack)
            return
        if offer.get("purpose") == "maxHealthPickup" or ack.get("reason") == "stock_max_health_pickup_observed":
            if self.check_max_health_pickup(before, current, offer, ack):
                self.confirm_action(intent, before, current, ack)
            return
        if offer.get("purpose") == "seleneSpell" or ack.get("reason") == "stock_spell_presentation_observed":
            if self.check_spell_opening(before, current, offer, ack):
                self.confirm_action(intent, before, current, ack)
            return
        if offer.get("kind") == "spell" or ack.get("reason") == "stock_spell_selected":
            if self.check_spell_selection(before, current, offer, ack):
                self.confirm_action(intent, before, current, ack)
            return
        if intent["request"] in self.continuation_progress:
            started = number(ack.get("workerStarted"))
            require(ack.get("reason") == "stock_clear_returned" and ack.get("workerSettled") == "true"
                    and ack.get("workerPending") == ack.get("workerInFlight") == "0"
                    and started and started == number(ack.get("workerReturned")) and number(ack.get("resolved")),
                    "The original boss clear has not reported its stock worker returned")
        gather_site = (self.stock_room_scope(before.world), offer.get("id"))
        if gather_site in self.gather_fences:
            if self.advance_gather_health(gather_site, before, current, offer, ack):
                self.confirm_action(intent, before, current, ack)
            return
        if intent.get("purchaseRetryFor"):
            if self.check_retried_purchase(intent, before, current, ack):
                self.confirm_action(intent, before, current, ack)
            return
        if offer.get("mode") == "survivorUse":
            if self.check_survivor_use(intent, before, current, ack, offer):
                self.confirm_action(intent, before, current, ack)
            return
        if ack.get("reason") == "stock_presentation_observed":
            subject = self.pickup_subject(offer, before)
            require(subject and (ack.get("pressed") == "false" and ack.get("dispatched") == "true" if direct_trial
                                 else ack.get("pressed") == "true")
                    and (ack.get("sourceId"), ack.get("sourceName")) == subject,
                    "Stock pickup presentation receipt disagrees with its native source")
            self.reconcile_pickup(intent, before, current, ack, subject)
            return
        if ack.get("handlerObserved"):
            require(ack["handlerObserved"] == offer.get("handler") and ack.get("sourceId") == offer.get("id")
                    and ack.get("sourceName") == offer.get("object"),
                    "Stock callback receipt disagrees with its original native subject")
        if intent["kind"] == "exit":
            if offer.get("autoActivate") == "true":
                automatic = self.automatic_destination(offer, before)
                require(automatic and ack.get("reason") == "stock_auto_transition_observed" and ack.get("pressed") == "false"
                        and ack.get("departureObserved") == "true",
                        "Stock automatic transfer lacks an explicit no-press departure receipt")
                self.reconcile_auto_exit(intent, before, current, ack, automatic)
                return
            if offer.get("handler") == "UseEscapeDoor":
                route = self.departure_route(offer, before)
                require(route and ack.get("pressed") == "true" and (
                    ack.get("reason") == "stock_use_observed"
                    or (ack.get("reason") == "stock_departure_observed" and ack.get("departureObserved") == "true")
                ), "Stock night departure lacks the scoped UseEscapeDoor receipt")
                self.reconcile_departure(intent, before, current, ack, route)
                return
            changed = self.exit_arrived(offer, before, current)
            if self.nemesis_exit_retirement(before):
                require(ack.get("reason") == "stock_exit_arrival_observed" and ack.get("pressed") == "true"
                        and ack.get("departureObserved") == "true"
                        and ack.get("sourceId", ack.get("focus")) == offer["id"]
                        and ack.get("destination") == offer["destination"]
                        and number(ack.get("arrivedGeneration")) == before.generation + 1
                        and ack.get("arrivedNight") == before.world.get("night"),
                        "Nemesis replacement exit lacks the exact stock door and arrival receipt")
                changed = changed and current.stock_room_ready() and current.actors and current.members == before.members
            if (chaos_exit or self.required_dialogue_opening(before) or self.trade_declined_here(before)
                    or (self.ordinary_assigned_exit(offer)
                        and (self.god_boon_opened_here(before) or self.chaos_trial_selected_here(before)
                             or self.stock_health_received_here(before)))):
                input_confirmed = (ack.get("dispatched") == "true" and ack.get("pressed") == "false"
                                   and ack.get("handlerObserved") == "AttemptUseDoor"
                                   and ack.get("sourceId") == offer["id"] and ack.get("sourceName") == "SecretExitDoor"
                                   if chaos_exit else ack.get("pressed") == "true")
                require(ack.get("reason") == "stock_exit_arrival_observed" and input_confirmed
                        and ack.get("departureObserved") == "true"
                        and ack.get("sourceId", ack.get("focus")) == offer.get("id")
                        and ack.get("destination") == self.assigned_destination(offer)
                        and number(ack.get("arrivedGeneration")) == before.generation + 1
                        and ack.get("arrivedNight") == before.world.get("night"),
                        "Exit after the stock presentation lacks the original native door and departure receipt")
                if changed and current.stock_room_ready():
                    loaded = self.scoped_arrival(before, current, ack["destination"])
                    changed = loaded.get("dream") == "false" and self.newer_room_event(before, loaded)
                    if changed and not current.actors:
                        changed = self.ordinary_assigned_exit(offer) and self.guardian_entry_pending(before, current)
                        if changed:
                            self.guardian_entry = current
                else:
                    changed = False
        elif intent["kind"] == "browse":
            changed = self.check_browse(intent, before, current, ack, offer, event["at"])
        elif intent["kind"] == "clear":
            old, new = number(before.world.get("hostiles")), number(current.world.get("hostiles"))
            same_room = current.generation == before.generation
            changed = (same_room and ((old is not None and new is not None and new < old)
                                      or current.world.get("encounterState") == "complete"
                                      or current.world.get("bossPhase") != before.world.get("bossPhase")))
            changed = changed or any(
                row.get("generation") == intent["generation"]
                and (row.get("kind") == "bossPhase" or (row.get("kind") == "encounter" and row.get("value") == "complete"))
                for row in events
            )
            changed = changed or (ack.get("reason") == "stock_clear_returned" and (number(ack.get("resolved")) or 0) > 0)
        elif intent["kind"] == "claim" and intent["key"] == QUEST:
            changed = current.value("quest", QUEST) == "CashedOut"
        else:
            changed = (before.semantic() != current.semantic() and not self.native_death_state(current)
                       or ack.get("reason") in {"stock_dialogue_advanced", "stock_use_observed",
                                                "stock_objective_destroyed", "stock_block_death", "stock_enemy_in_reach"})
        if changed:
            self.confirm_action(intent, before, current, ack)

    @staticmethod
    def guardian_entry_pending(before, current, *, require_unspawned=True):
        world = current.world
        seat, actor = world.get("primarySeat"), world.get("primaryActor")
        hero = current.heroes.get(actor, {})
        missing = [slot for key, slot in current.slots.items() if key != seat and slot.get("actor") == "none"]
        return (current.guardian_room() and current.phase == "presentation" and current.members == before.members
                and world.get("encounter") in BOSS_ENCOUNTERS.get(current.map[:1], ())
                and world.get("encounterState") in {"unknown", "active"} and world.get("inputAllowed") == "false"
                and all(world.get(field) == "false" for field in ("hub", "dream", "heroDead", "handlingDeath", "primaryDown"))
                and seat == before.world.get("primarySeat") and bool(number(actor))
                and current.slots.get(seat, {}).get("actor") == actor
                and hero.get("seat") == seat and hero.get("alive") == "true" and (not require_unspawned or bool(missing))
                and all(slot.get("reason") == "waiting for a clear room spawn point"
                        and slot.get("eligible") == slot.get("inputBound") == "false" for slot in missing))

    def guardian_entry_line(self, snapshot, offer, *, entry=None):
        entry = entry or self.guardian_entry
        world = snapshot.world
        waiter = "NarrativeLineNextInput"
        return (entry is not None and self.stock_room_scope(world) == self.stock_room_scope(entry.world)
                and world.get("encounter") == entry.world.get("encounter")
                and self.guardian_entry_pending(entry, snapshot, require_unspawned=False) and snapshot.stock_room_ready()
                and world.get("screen") == "Dialog" and world.get("waiter") == waiter and bool(number(world.get("line")))
                and offer.get("kind") == "advance" and offer.get("mode") == "notify" and offer.get("event") == waiter
                and offer.get("key") == world.get("dialogue") and TOKEN.fullmatch(offer.get("key") or "")
                and "id" not in offer and "parentRequest" not in offer
                and not any(action["kind"] == "advance" and action["key"] == offer["key"]
                            and action["before"].get("line") == world["line"]
                            and self.stock_room_scope(action["before"]) == self.stock_room_scope(world)
                            for action in self.history))

    def trade_decline_source(self, snapshot, offer):
        world = snapshot.world
        return (snapshot.phase == "presentation" and world.get("screen") == "TradeScreen"
                and world.get("menuReady") == "true" and world.get("inputAllowed") == "true"
                and snapshot.stock_room_ready() and bool(snapshot.bindings)
                and offer.get("kind") == "close" and offer.get("key") == "TradeScreen"
                and offer.get("mode") == "notify" and offer.get("handler") == "TradeScreenDecline"
                and offer.get("event") == "ScreenInputTradeScreen" and bool(number(offer.get("id")))
                and offer.get("source") == "NPC_Nemesis_01" and bool(number(offer.get("sourceId")))
                and bool(number(world.get("menuInstance"))) and offer.get("menuInstance") == world["menuInstance"]
                and bool(TOKEN.fullmatch(offer.get("traitName") or "")) and bool(number(offer.get("traitCount")))
                and all(offer[field] == world.get(live) for field, live in (
                    ("id", "tradeDeclineId"), ("sourceId", "tradeSourceId"), ("source", "tradeSourceName"),
                    ("traitName", "tradeTrait"), ("event", "tradeWaiter")
                ))
                and sum(row.get("handler") == "TradeScreenDecline" for row in snapshot.offers) == 1)

    def trade_declined_here(self, snapshot):
        return next((action for action in reversed(self.history)
                     if action["ack"].get("reason") == "stock_trade_declined"
                     and self.stock_room_scope(action["before"]) == self.stock_room_scope(snapshot.world)), None)

    def check_trade_decline(self, before, current, offer, ack):
        require(self.trade_decline_source(before, offer),
                "Nemesis decline lacks its original live TradeScreen button")
        expected = dict(reason="stock_trade_declined", screen="TradeScreen", menuInstance=offer["menuInstance"],
                        waiter=offer["event"], sourceName=offer["source"], sourceId=offer["sourceId"],
                        handlerObserved=offer["handler"], buttonId=offer["id"], traitName=offer["traitName"],
                        traitCountBefore=offer["traitCount"], traitCountAfter=offer["traitCount"], handlerReturned="true",
                        screenClosed="true", traitRetained="true", tradeAccepted="false", dispatched="true", pressed="false")
        require(all(ack.get(field) == value for field, value in expected.items()),
                "Nemesis decline receipt does not prove its original button, closed screen and retained boon")
        return (current.identity == before.identity and current.members == before.members
                and self.stock_room_scope(current.world) == self.stock_room_scope(before.world)
                and current.stock_room_ready() and current.bindings == before.bindings
                and current.world.get("screen") not in {None, "TradeScreen"}
                and current.world.get("menuInstance") != before.world.get("menuInstance")
                and current.world.get("tradeDeclineId") != offer["id"])

    def confirm_action(self, intent, before, current, ack):
        arachne = self.arachne_rooms.get(self.stock_room_scope(before.world))
        if arachne and intent["kind"] == "exit" and ack.get("reason") == "stock_exit_arrival_observed":
            offer = before.offered[intent["token"]]
            destination = self.assigned_destination(offer)
            if (destination and offer.get("destinationMode") == "assigned"
                    and ack.get("departureObserved") == "true" and ack.get("destination") == destination
                    and number(ack.get("arrivedGeneration")) == current.generation
                    and ack.get("arrivedNight") == before.world.get("night")):
                arachne["assignedExit"] = {"id": offer["id"], "destination": destination, "generation": current.generation,
                                           "request": intent["request"]}
        self.history.append({**intent, "before": before.world, "after": current.world, "ack": ack})
        self.pending = None
        if intent["kind"] == "clear" and before.offered[intent["token"]].get("method") not in {"ordinary", "encounter"}:
            self.clears.add((before.generation, intent["key"]))

    def cocoon_roster(self, snapshot, offer):
        if offer.get("survivorSeat"):
            return snapshot.survivor_action(offer)
        return snapshot.actors or self.primary_room_roster(snapshot)

    def cocoon_source(self, snapshot, offer):
        world = snapshot.world
        map_name = snapshot.map or ""
        biome = map_name[:1]
        suffix = "_G" if biome == "G" else ""
        cocoon = re.fullmatch(r"ArachneCocoon(?:Medium|Large)?" + suffix, offer.get("key", ""))
        seat = offer.get("actorSeat", world.get("primarySeat"))
        roster = self.cocoon_roster(snapshot, offer)
        target_id = offer.get("id")
        rows = [fact for fact in snapshot.facts if fact["kind"] == "cocoon" and fact.get("key") == target_id]
        mode = offer.get("mode")
        return (roster and snapshot.stock_room_ready() and map_name.startswith(("F_", "G_"))
                and world.get("encounter") == f"ArachneCombat{biome}" and world.get("encounterState") == "active"
                and snapshot.phase == "active" and world.get("inputAllowed") == "true" and world.get("screen") == "none"
                and world.get("dream") == "false" and world.get("arachneWaiting") == "true"
                and offer.get("kind") == "objective" and (mode == "strike" or mode == "directCocoon"
                     and (number(world.get("arachneRevision")) or 0) >= 5 and offer.get("actorSeat") in SEATS)
                and offer.get("purpose") == "arachneCocoon" and offer.get("required") == "true"
                and cocoon and number(target_id) and seat in SEATS and number(offer.get("actorId"))
                and offer.get("actorId") == roster[int(seat) - 1]
                and (offer.get("survivorSeat") or seat == world.get("primarySeat")
                     and offer.get("actorId") == world.get("primaryActor"))
                and len(rows) == 1 and rows[0].get("value") == "live"
                and rows[0].get("name") == offer["key"] and number(rows[0].get("ticks")))

    def check_direct_cocoon(self, before, current, offer, ack):
        require(self.cocoon_source(before, offer), "Direct cocoon break lacks its original living actor and obstacle")
        require(ack.get("reason") == "stock_cocoon_direct_broken" and ack.get("pressed") == "false"
                and ack.get("dispatched") == ack.get("neutralized") == "true"
                and (ack.get("sourceId"), ack.get("sourceName")) == (offer["id"], offer["key"])
                and all(ack.get(key) == offer.get(key) for key in ("actorSeat", "actorId", "survivorSeat", "survivorActor"))
                and ack.get("workerStarted") == "1" and self.clear_workers_drained(ack)
                and not any(key in ack for key in ("sourceWeapon", "attackSamples")),
                "Direct cocoon receipt lacks the original neutralized native worker and actor")
        require(self.same_cocoon_room(before, current), "Direct cocoon break left its original world, encounter or party")
        return self.cocoon_destroyed(before, current, offer)

    def check_cocoon_break(self, before, current, offer, ack):
        require(self.cocoon_source(before, offer), "Cocoon strike lacks its live stock obstacle and primary actor")
        ticks_after = ack.get("ticksAfter", "")
        weapon = ack.get("sourceWeapon", "")
        reason = ack.get("reason")
        require(ack.get("pressed") == "true"
                and (ack.get("targetId"), ack.get("targetName"), ack.get("actorId")) ==
                    (offer["id"], offer["key"], offer["actorId"])
                and ack.get("actorSeat") == offer.get("actorSeat")
                and number(ack.get("attackSamples")) and number(ack.get("ticksBefore"))
                and re.fullmatch(r"-?[0-9]{1,2}", ticks_after) and int(ticks_after) <= 0
                and (reason == "stock_cocoon_broken"
                     and re.fullmatch(r"Weapon(?:StaffSwing|Axe|Dagger|Torch|Lob|Suit)[A-Za-z0-9]*", weapon)
                     and not any(tag in weapon for tag in ("Dash", "Charged", "Special"))
                     or reason == "stock_cocoon_break_observed" and not weapon),
                "Cocoon receipt disagrees with the quoted Attack1 body, obstacle or tick change")
        require(self.same_cocoon_room(before, current),
                "Cocoon break left the quoted world, encounter or party")
        return self.cocoon_destroyed(before, current, offer)

    def same_cocoon_room(self, before, current):
        return (self.stock_room_scope(before.world) == self.stock_room_scope(current.world)
                and current.world.get("encounter") == before.world.get("encounter")
                and current.members == before.members
                and current.world.get("primaryActor") == before.world.get("primaryActor"))

    def cocoon_destroyed(self, before, current, offer):
        matching = [fact for fact in current.facts if fact["kind"] == "cocoon" and fact.get("key") == offer["id"]]
        seat = offer.get("actorSeat", before.world.get("primarySeat"))
        roster = (current.survivor_roster(offer, presentation=current.phase == "presentation")
                  if offer.get("survivorSeat") else current.bindings
                  or self.primary_room_roster(current, presentation=current.phase == "presentation"))
        return (current.stock_room_ready() and roster and roster[int(seat) - 1] == offer["actorId"]
                and len(matching) == 1 and matching[0].get("value") == "destroyed"
                and not any(row.get("purpose") == "arachneCocoon" and row.get("id") == offer["id"]
                            for row in current.offers))

    def observe_cocoon_break(self, intent, before, current, offer, ack):
        self.cocoon_observations.append({**intent, "observedCocoonBreak": offer["id"],
                                         "before": before.world, "after": current.world, "ack": ack})
        self.cancelled_tokens.add(intent["token"])
        self.pending = self.blocked_action = None

    def reconcile_legacy_cocoon(self):
        if not self.pending or not self.blocked_action:
            return
        intent, before = self.pending
        failure, current = self.blocked_action, self.blocked_snapshot
        offer, ack = failure["offer"], failure["ack"]
        if (before.world.get("arachneRevision") == "1" and ack.get("state") == "rejected"
                and ack.get("reason") == "stock_cocoon_target_unavailable" and ack.get("pressed") == "true"
                and self.cocoon_source(before, offer) and self.same_cocoon_room(before, current)
                and self.cocoon_destroyed(before, current, offer)):
            self.observe_cocoon_break(intent, before, current, offer, ack)

    def cocoon_reoffer_allowed(self, current, offer):
        scope = self.stock_room_scope(current.world)
        retirement = next((row for row in reversed(self.cocoon_retirements)
                           if self.stock_room_scope(row["before"]) == scope), None)
        if not retirement:
            return True
        if offer.get("mode") != "directCocoon":
            return False
        quoted = retirement.get("nextOffer")
        return (not quoted or offer.get("id") == quoted["id"]
                or not any(row.get("id") == quoted["id"] and row.get("mode") == "directCocoon"
                           and self.cocoon_source(current, row) for row in current.offers))

    def cocoon_timeout_retirement(self):
        if not self.pending or not self.blocked_action:
            return None
        intent, before = self.pending
        current, failure = self.last, self.blocked_action
        offer, ack = failure["offer"], failure["ack"]
        if (offer.get("mode") != "strike" or offer.get("purpose") != "arachneCocoon"
                or (number(before.world.get("arachneRevision")) or 0) < 4 or not self.cocoon_source(before, offer)
                or ack.get("state") != "failed" or ack.get("reason") != "stock_cocoon_break_unconfirmed"
                or ack.get("pressed") != "true" or ack.get("retryable") != "false"
                or current.acks.get(intent["request"]) != ack or not current.stock_room_ready()
                or current.identity != before.identity or current.boot != before.boot
                or current.members != before.members or not current.members):
            return None
        retirement = {"request": intent["request"], "token": intent["token"], "ack": ack, "offer": offer,
                      "before": before.world, "after": current.world}
        if self.same_cocoon_room(before, current):
            replacements = [row for row in current.offers if row.get("mode") == "directCocoon"
                            and row["token"] not in before.offered and row["token"] not in self.cancelled_tokens
                            and (row.get("id") == offer["id"] or self.cocoon_destroyed(before, current, offer))
                            and self.cocoon_source(current, row)]
            if replacements:
                next_offer = min(replacements, key=lambda row: (row["id"] != offer["id"], int(row["id"])))
                return dict(retirement, nextOffer=next_offer)
            room = self.arachne_rooms.get(self.stock_room_scope(current.world), {})
            if current.world.get("arachneWaiting") == "false" and room.get("reward"):
                return dict(retirement, stockReward=room["reward"])
            if current.world.get("encounterState") == "complete" and room.get("completedAt"):
                return dict(retirement, stockEncounterCompleted=room["completedAt"])
            if (number(current.world.get("hostiles")) or 0) > 0 and any(
                    current.clear_offer_ready(row) and self.action_source(current, row) for row in current.offers):
                return dict(retirement, stockHostiles=current.world["hostiles"])
        elif (current.generation == before.generation + 1 and current.map == "Hub_Main" and current.phase == "retired"
              and current.world.get("hub") == "true" and current.world.get("heroDead") == "true" and current.actors
              and current.world.get("night") == before.world.get("night")):
            loaded = self.scoped_arrival(before, current, "Hub_Main")
            if self.newer_room_event(before, loaded):
                return dict(retirement, stockReturn=loaded)
        return None

    def retire_cocoon_timeout(self, retirement):
        require(retirement and retirement == self.cocoon_timeout_retirement(),
                "Cocoon timeout retirement lacks the original finished strike and fresh stock opportunity or progress")
        self.cocoon_retirements.append(retirement)
        self.cancelled_tokens.add(retirement["token"])
        self.pending = self.blocked_action = None

    def check_guardian_clear(self, before, current, offer, ack):
        if "guardianParent" in offer:
            fields = ("guardianParent", "guardianActor", "method", "wave")
            if offer.get("method") == "damage":
                fields += ("targetId", "targetName")
            require(all(ack.get(field) == offer.get(field) for field in fields),
                    "Guardian child clear receipt disagrees with its original stock owner or target")
        elif offer.get("method") == "guardianKill":
            require(all(ack.get(field) == offer[field] for field in ("method", "wave", "targetId", "targetName"))
                    and ack.get("targetDead") == "true" and not {"guardianParent", "guardianActor"} & ack.keys(),
                    "Guardian kill receipt lacks the original stock target and confirmed death")
        else:
            require(all(field not in ack or ack[field] == offer.get(field)
                        for field in ("method", "wave", "targetId", "targetName"))
                    and not {"guardianParent", "guardianActor"} & ack.keys(),
                    "Guardian clear receipt disagrees with its original stock target")
        targets, resolved, started, returned = (number(ack.get(field)) for field in
                                               ("targets", "resolved", "workerStarted", "workerReturned"))
        require(None not in (targets, resolved, started, returned) and 0 < resolved <= returned == started <= targets
                and (offer.get("method") not in {"damage", "guardianKill"} or resolved == targets == 1)
                and ack.get("reason") == "stock_clear_returned" and ack.get("workerSettled") == "true"
                and ack.get("workerPending") == ack.get("workerInFlight") == "0",
                "Guardian clear receipt does not prove the original native workers returned")
        if (current.identity != before.identity or current.boot != before.boot
                or current.members != before.members or not current.stock_room_ready()):
            return False
        if self.stock_room_scope(current.world) == self.stock_room_scope(before.world):
            return current.world.get("encounter") == before.world.get("encounter")
        # The lethal worker can return just before the already witnessed
        # stock presentation takes the party to the adjacent room.
        loaded = self.room_events.get(current.generation, {})
        return ("guardianParent" not in offer and ack.get("request") in self.continuation_progress
                and current.generation == before.generation + 1 and current.night == before.night
                and loaded.get("key") == current.map and self.stock_room_scope(loaded) == self.stock_room_scope(current.world)
                and self.newer_room_event(before, loaded))

    @staticmethod
    def check_ordinary_clear(ack):
        keys = ("killTargets", "damageTargets", "killResolved", "damageResolved", "targets", "resolved", "workerStarted", "workerReturned")
        counts = [number(ack.get(key)) for key in keys]
        require(None not in counts, "Ordinary clear receipt lacks native worker counts")
        kill, damage, killed, damaged, targets, resolved, started, returned = counts
        require(ack.get("reason") == "stock_clear_returned" and ack.get("workerSettled") == "true"
                and ack.get("workerPending") == ack.get("workerInFlight") == "0" and damage > 0
                and targets == kill + damage and resolved == killed + damaged
                and killed <= kill and damaged <= damage and 0 < resolved <= returned == started <= targets,
                "Ordinary clear receipt does not prove a settled native result")

    @staticmethod
    def check_encounter_clear(before, current, offer, ack):
        keys = ("batches", "targets", "resolved", "deaths", "armorSteps", "workerStarted", "workerReturned", "lastWave")
        counts = [number(ack.get(key)) for key in keys]
        require(None not in counts, "Encounter clear receipt lacks native batch counts")
        batches, targets, resolved, deaths, armor, started, returned, wave = counts
        require(ack.get("method") == "encounter" and ack.get("wave") == offer.get("wave")
                and ack.get("reason") == "stock_encounter_clear_completed" and ack.get("encounterCompleted") == "true"
                and ack.get("workerSettled") == "true" and ack.get("workerPending") == ack.get("workerInFlight") == "0"
                and 0 < batches and 0 < deaths and resolved == deaths + armor
                and 0 < resolved <= returned == started == targets and number(offer["wave"]) <= wave,
                "Encounter clear receipt does not prove settled native kills and armor steps")
        scope = Evidence.stock_room_scope(before.world)
        if offer["key"] == "FishmanIntro":
            require(wave == 3, "Fishman introduction lacks its final stock wave")
        guardian = offer.get("guardianParent")
        if guardian:
            require(before.hecate_aftermath_quote(offer) and ack["lastWave"] == offer["wave"]
                    and ack.get("guardianParent") == guardian and ack.get("guardianActor") == offer["guardianActor"],
                    "Guardian reinforcement receipt disagrees with its native parent and child wave")
        require(current.identity == before.identity and current.members == before.members
                and current.stock_room_ready() and Evidence.stock_room_scope(current.world) == scope
                and current.world.get("encounter") == (guardian or offer["key"])
                and (current.world.get("encounterState") in {"active", "complete"} if guardian else
                     current.world.get("encounterState") == "complete" and current.world.get("wave") == ack["lastWave"]),
                "Encounter clear lacks the same stock room completion")
        prior = max((number(row.get("campaignEvent")) or 0 for row in before.events), default=0)
        event_kind = "guardianChild" if guardian else "encounter"
        require(any(row.get("kind") == event_kind and row.get("key") == offer["key"]
                    and row.get("value") == "complete" and row.get("detail") == ack["lastWave"]
                    and (not guardian or row.get("dream") == "false")
                    and Evidence.stock_room_scope(row) == scope and (number(row.get("campaignEvent")) or 0) > prior
                    for row in current.events), "Encounter clear lacks an independent stock completion event")

    @staticmethod
    def palace_source(snapshot, offer):
        texts = offer.get("palaceTexts", "").split("+")
        world = snapshot.world
        return (snapshot.map == "Q_Story01" and snapshot.actors and snapshot.stock_room_ready()
                and snapshot.phase == "active" and world.get("inputAllowed") == "true" and world.get("screen") == "none"
                and world.get("dream") == "false" and offer.get("kind") == "interact"
                and offer.get("mode") == "use" and offer.get("purpose") == "palaceReturn"
                and offer.get("id") == "792347" and offer.get("handler") == "UseDummyLoot"
                and offer.get("key") == offer.get("object") == "EndRunBoon" and "cost" not in offer and free_stock_use(offer)
                and len(texts) == len(set(texts)) and all(re.fullmatch(r"PalaceBoonExit\w+", text) for text in texts))

    @staticmethod
    def palace_dialogue(world, text):
        return (world.get("screen") == "Dialog" and world.get("dialogue") == text
                and world.get("waiter") == "NarrativeLineNextInput"
                and world.get("dialogueSourceId") == "792347" and world.get("dialogueSourceName") == "EndRunBoon")

    def check_palace_opening(self, before, current, offer, ack):
        require(self.palace_source(before, offer), "Palace opening has no exact stock EndRunBoon offer")
        dialogue = ack.get("dialogue")
        require(ack.get("reason") == "stock_palace_presentation_observed" and ack.get("pressed") == "true"
                and ack.get("handlerObserved") == "UseDummyLoot" and ack.get("sourceId") == "792347"
                and ack.get("sourceName") == "EndRunBoon" and ack.get("waiter") == "NarrativeLineNextInput"
                and ack.get("dialogueSourceId", "792347") == "792347" and ack.get("dialogueSourceName", "EndRunBoon") == "EndRunBoon"
                and dialogue in offer["palaceTexts"].split("+"),
                "Palace opening receipt does not prove an offered native dialogue from EndRunBoon")
        return (self.stock_room_scope(before.world) == self.stock_room_scope(current.world)
                and current.stock_room_ready() and current.phase == "presentation" and current.bindings == before.actors
                and current.world.get("primaryActor") == before.world.get("primaryActor")
                and self.palace_dialogue(current.world, dialogue))

    def record_palace_return(self, current):
        if not self.palace_opening:
            return
        opening, source = self.palace_opening
        if (current.generation != source.generation + 1 or current.map != "Hub_Main" or current.phase != "retired"
                or not current.actors or not current.stock_room_ready() or current.world.get("hub") != "true"
                or current.world.get("heroDead") != "true" or current.world.get("night") != source.world.get("night")):
            return
        advance = self.history[-1]
        if (advance["kind"] != "advance" or advance["ack"].get("reason") != "stock_dialogue_advanced"
                or self.stock_room_scope(advance["before"]) != self.stock_room_scope(source.world)
                or not self.palace_dialogue(advance["before"], opening["ack"]["dialogue"])):
            return
        loaded = self.scoped_arrival(source, current, "Hub_Main")
        require(self.newer_room_event(source, loaded), "Palace return lacks a newer stock Crossroads room instance")
        self.palace_returns.append({"opening": opening["request"], "advance": advance["request"], "dialogue": opening["ack"]["dialogue"],
                                    "before": source.world, "after": current.world, "loaded": loaded})
        self.palace_opening = None

    @staticmethod
    def legacy_childhood_intro(snapshot, offer):
        world = snapshot.world
        return (world.get("flashbackRevision") is None and snapshot.phase == "presentation"
                and world.get("screen") == "Dialog" and world.get("dialogue") == "HecateHideAndSeekIntro01"
                and world.get("waiter") == "NarrativeLineNextInput" and offer.get("event") == world["waiter"]
                and offer.get("kind") == "advance" and offer.get("key") == world["dialogue"]
                and offer.get("mode") == "notify")

    @staticmethod
    def childhood_dialogue(world):
        key = world.get("dialogue")
        name, target = CHILDHOOD_STORIES.get(key, (None, None))
        source = world.get("dialogueSourceId")
        if (world.get("screen") == "Dialog" and world.get("waiter") == "NarrativeLineNextInput"
                and name and world.get("dialogueSourceName") == name and number(source)
                and (target is None or source == target) and number(world.get("line"))):
            return key
        return None

    def childhood_offer(self, snapshot, offer):
        if not snapshot.childhood_actor():
            return False
        world = snapshot.world
        key, mode = offer.get("key"), offer.get("mode")
        if offer.get("kind") == "advance":
            return (snapshot.phase == "presentation" and self.childhood_dialogue(world) == key
                    and mode == "notify" and offer.get("event") == world["waiter"]
                    and not any(field in offer for field in ("id", "parentRequest")))
        if (snapshot.phase != "retired" or world.get("inputAllowed") != "true" or world.get("screen") != "none"
                or snapshot.slots[world["primarySeat"]].get("eligible") != "true"
                or mode != "use" or not free_stock_use(offer) or not number(offer.get("id"))):
            return False
        name, target = CHILDHOOD_STORIES.get(key, (None, None))
        if not name or offer.get("object") != name or (target and offer["id"] != target):
            return False
        if key == "InspectHomerReveal01":
            return (world.get("flashbackRevision") == "1" and world.get("flashback") == "true"
                    and offer.get("kind") == "interact" and offer.get("handler") == "UseInspectPoint"
                    and offer.get("purpose") == "flashbackInspect" and snapshot.has_recorded_text("HypnosHideAndSeek01"))
        return (key != "HecateHideAndSeekIntro01" and offer.get("kind") == "dialogue"
                and offer.get("handler") == "UseNPC" and offer.get("npc") == name)

    def childhood_arrival(self, before, current):
        if (current.map != "Hub_Main" or current.phase not in {"retired", "presentation"}
                or not current.stock_room_ready() or current.members != before.members
                or current.world.get("hub") != "true"):
            return None
        loaded = self.scoped_arrival(before, current, "Hub_Main")
        require(self.newer_room_event(before, loaded), "Childhood flashback lacks a new ordinary Crossroads room instance")
        return loaded

    def check_childhood_action(self, before, current, offer, ack):
        require(self.childhood_offer(before, offer), "Childhood action lacks the original stock offer and child actor")
        key = offer["key"]
        advance = offer["kind"] == "advance"
        if advance:
            require(ack.get("reason") == "stock_dialogue_advanced", "Childhood dialogue lacks its stock waiter receipt")
        else:
            inspect = key == "InspectHomerReveal01"
            reason = "stock_flashback_presentation_observed" if inspect else "stock_use_observed"
            require(ack.get("reason") == reason and ack.get("pressed") == "true"
                    and (ack.get("handlerObserved"), ack.get("sourceId"), ack.get("sourceName")) ==
                        (offer["handler"], offer["id"], offer["object"])
                    and (not inspect or ack.get("dialogue") == key and ack.get("waiter") == "NarrativeLineNextInput"),
                    "Childhood opening receipt disagrees with the original native object")
        if self.is_unconfirmed(current):
            return False
        if current.generation != before.generation:
            return advance and key == "HecateHideAndSeek03" and bool(self.childhood_arrival(before, current))
        require(self.stock_room_scope(current.world) == self.stock_room_scope(before.world)
                and current.members == before.members, "Childhood action changed its room or four connections")
        if current.childhood_actor() != before.childhood_actor():
            return False
        world = current.world
        if not advance:
            return self.childhood_dialogue(world) == key and world.get("dialogueSourceId") == offer["id"]
        return (self.childhood_dialogue(world) and int(world["line"]) > int(before.world["line"])
                or world.get("screen") == "none" and world.get("waiter") in {None, "none"})

    def record_childhood(self, current):
        if current.childhood_actor():
            self.childhood_room = self.childhood_room or current
            return
        source = self.childhood_room
        if (not source or current.generation == source.generation or current.phase != "retired"
                or not current.actors):
            return
        primary = current.heroes.get(current.world.get("primaryActor"), {})
        if primary.get("kind") != "_PlayerUnit" or primary.get("id") not in current.actors:
            return
        scope = self.stock_room_scope(source.world)
        final = next((action for action in reversed(self.history) if action["kind"] == "advance"
                      and action["key"] == "HecateHideAndSeek03" and self.stock_room_scope(action["before"]) == scope), None)
        if final and (loaded := self.childhood_arrival(source, current)):
            self.childhood_returns.append({"advance": final["request"], "before": source.world,
                                           "after": current.world, "loaded": loaded, "actors": current.actors})
            self.childhood_room = None

    def scylla_pearl_roster(self, snapshot, offer):
        if offer["mode"] == "survivorUse":
            return snapshot.survivor_use(offer)
        return self.required_use_roster(snapshot, offer)

    def check_scylla_pearl(self, before, current, offer, ack):
        require(before.scylla_pearl_offer(offer), "Scylla receipt has no exact stock pearl offer")
        roster = self.scylla_pearl_roster(before, offer)
        wallet = before.stock_fact("resource", "MixerGBoss").get("value")
        after = number(ack.get("resourceAfter"))
        survivor = offer["mode"] == "survivorUse"
        if survivor:
            require(ack.get("dispatched") == "true"
                    and all(ack.get(field) == offer.get(field) for field in ("survivorSeat", "survivorActor", "zeroCosts"))
                    and not {"cost", "healthCost", "encounterCost"} & ack.keys(),
                    "Survivor pearl receipt disagrees with its free stock use and actor")
        require(roster and ack.get("reason") == "stock_scylla_pearl_observed"
                and ack.get("pressed") == ("false" if survivor else "true")
                and ack.get("sourceId") == offer["id"] and ack.get("sourceName") == "MixerGBossDrop"
                and ack.get("handlerObserved") == "UseScyllaPearl" and ack.get("itemRemoved") == "true"
                and ack.get("resource") == "MixerGBoss" and ack.get("resourceBefore") == wallet
                and number(wallet) is not None and after == number(wallet) + int(offer["grantAmount"]),
                "Scylla receipt lacks the exact stock pearl removal and resource increase")
        return (self.stock_room_scope(current.world) == self.stock_room_scope(before.world)
                and current.stock_room_ready() and self.scylla_pearl_roster(current, offer) == roster
                and current.world.get("primaryActor") == before.world.get("primaryActor")
                and not any(row.get("id") == offer["id"] for row in current.offers)
                and current.stock_fact("resource", "MixerGBoss").get("value") == ack["resourceAfter"])

    @staticmethod
    def family_rescue_source(snapshot, offer):
        world = snapshot.world
        return (snapshot.map == "I_DeathAreaRestored" and snapshot.actors and snapshot.stock_room_ready()
                and snapshot.phase == "active" and world.get("screen") == "none" and world.get("inputAllowed") == "true"
                and world.get("dream") == "false" and offer.get("kind") == "interact" and offer.get("mode") == "use"
                and offer.get("purpose") == "familyRescue" and offer.get("required") == "true" and offer.get("id") == "774464"
                and offer.get("handler") == "FamilyRescuePresentation" and offer.get("key") == "UseFamilyRescue"
                and offer.get("object") not in {None, "none", "unknown"} and "cost" not in offer and free_stock_use(offer))

    def check_family_rescue(self, before, current, offer, ack):
        require(self.family_rescue_source(before, offer), "Family rescue has no exact stock stone offer")
        zagreus = ack.get("dialogueSourceName")
        require(ack.get("reason") == "stock_family_rescue_presentation_observed" and ack.get("pressed") == "true"
                and ack.get("sourceId") == "774464" and ack.get("sourceName") == offer["object"]
                and ack.get("handlerObserved") == "FamilyRescuePresentation" and ack.get("dialogue") == "TrueEnding02"
                and ack.get("waiter") == "NarrativeLineNextInput" and ack.get("dialogueSourceId") == "774442" and zagreus,
                "Family rescue receipt does not prove the original stone and Zagreus dialogue")
        world = current.world
        return (self.stock_room_scope(world) == self.stock_room_scope(before.world)
                and current.stock_room_ready() and current.phase == "presentation" and current.bindings == before.actors
                and world.get("primaryActor") == before.world.get("primaryActor") and world.get("screen") == "Dialog"
                and world.get("dialogue") == "TrueEnding02" and world.get("waiter") == ack["waiter"]
                and world.get("dialogueSourceId") == "774442" and world.get("dialogueSourceName") == zagreus)

    @staticmethod
    def spell_opening_source(snapshot, offer):
        world = snapshot.world
        return (snapshot.stock_room_ready() and snapshot.phase == "active"
                and world.get("inputAllowed") == "true" and world.get("screen") == "none"
                and offer.get("kind") == "interact" and offer.get("key") == offer.get("object") == "SpellDrop"
                and offer.get("purpose") == "seleneSpell" and offer.get("handler") == "OpenSpellScreen"
                and number(offer.get("id"))
                and (offer.get("mode") == "use" and snapshot.actors or snapshot.survivor_use(offer)))

    @staticmethod
    def survivor_spell_fields():
        return ("id", "handler", "sourceId", "spellName", "traitName", "spellOwnerSeat", "spellOwnerActor")

    @staticmethod
    def spell_party(snapshot, offer):
        survivor = (offer.get("survivorSeat"), offer.get("survivorActor"))
        roster = (snapshot.survivor_roster(offer, presentation=snapshot.phase == "presentation")
                  if any(survivor) else snapshot.bindings)
        return (snapshot.members, roster, survivor) if roster else None

    def spell_selection_source(self, snapshot, offer):
        world = snapshot.world
        source, name, trait = offer.get("sourceId"), offer.get("spellName"), offer.get("traitName")
        if (offer.get("kind") != "spell" or offer.get("mode") != "notify"
                or offer.get("handler") != "AcceptAndCloseSpellScreen" or offer.get("event") != "ScreenInputSpellScreen"
                or offer.get("source") != "SpellDrop" or not number(source) or not number(offer.get("id"))
                or not name or offer.get("key") != name or not trait
                or snapshot.phase != "presentation" or not snapshot.stock_room_ready()
                or world.get("screen") != "SpellScreen" or world.get("pickupWaiter") != offer["event"]
                or world.get("pickupId") != source or world.get("pickupName") != "SpellDrop"
                or snapshot.stock_fact("spell", name).get("acquired") == "true"):
            return False
        original = self.spell_sources.get((self.stock_room_scope(world), source))
        if offer.get("survivorSeat") and (offer.get("spellOwnerSeat") != world.get("primarySeat")
                                         or offer.get("spellOwnerActor") != world.get("primaryActor")):
            return False
        return bool(original and original == self.spell_party(snapshot, offer))

    def check_spell_opening(self, before, current, offer, ack):
        require(self.spell_opening_source(before, offer), "Selene opening has no original stock SpellDrop")
        screen, waiter = ack.get("screen"), ack.get("waiter")
        survivor = offer.get("mode") == "survivorUse"
        used = (ack.get("pressed") == "false" and ack.get("dispatched") == "true"
                and ack.get("zeroCosts") == offer.get("zeroCosts") if survivor else ack.get("pressed") == "true")
        require(ack.get("reason") == "stock_spell_presentation_observed" and used
                and ack.get("sourceId") == offer["id"] and ack.get("sourceName") == "SpellDrop"
                and ack.get("handlerObserved") == "OpenSpellScreen"
                and (screen, waiter) in {("Dialog", "NarrativeLineNextInput"), ("SpellScreen", "ScreenInputSpellScreen")},
                "Selene opening receipt does not prove the original drop and stock waiter")
        world = current.world
        party = self.spell_party(before, offer)
        if (self.stock_room_scope(world) != self.stock_room_scope(before.world) or not current.stock_room_ready()
                or not party or self.spell_party(current, offer) != party or current.phase != "presentation"
                or world.get("primaryActor") != before.world.get("primaryActor")
                or (world.get("screen"), world.get("pickupWaiter")) != (screen, waiter)
                or world.get("pickupId") != offer["id"] or world.get("pickupName") != "SpellDrop"):
            return False
        if screen == "Dialog" and (not ack.get("dialogue") or world.get("dialogue") != ack["dialogue"]):
            return False
        self.spell_sources[(self.stock_room_scope(world), offer["id"])] = party
        return True

    def check_spell_selection(self, before, current, offer, ack):
        require(self.spell_selection_source(before, offer), "Selene selection has no live stock button from the original drop")
        expected = {"reason": "stock_spell_selected", "handlerObserved": "AcceptAndCloseSpellScreen",
                    "screen": "SpellScreen", "waiter": "ScreenInputSpellScreen", "buttonId": offer["id"],
                    "sourceId": offer["sourceId"], "sourceName": "SpellDrop", "spellName": offer["spellName"],
                    "traitName": offer["traitName"], "traitAcquired": "true", "requiredCleared": "true", "itemRemoved": "true"}
        if offer.get("survivorSeat"):
            expected.update({field: offer[field] for field in ("spellOwnerSeat", "spellOwnerActor")})
        require(all(ack.get(key) == value for key, value in expected.items()),
                "Selene receipt lacks the selected native button, trait grant or exact drop removal")
        spell = current.stock_fact("spell", offer["spellName"])
        return (self.stock_room_scope(current.world) == self.stock_room_scope(before.world)
                and current.stock_room_ready() and self.spell_party(current, offer) == self.spell_party(before, offer)
                and current.world.get("primaryActor") == before.world.get("primaryActor")
                and current.world.get("screen") != "SpellScreen"
                and spell.get("value") == offer["traitName"] and spell.get("acquired") == "true")

    def check_survivor_use(self, intent, before, current, ack, offer):
        handler = offer["handler"]
        require(ack.get("dispatched") == "true" and ack.get("pressed") == "false"
                and ack.get("sourceId") == offer["id"] and ack.get("sourceName") == offer["object"]
                and ack.get("handlerObserved") == handler,
                "Survivor Use receipt does not prove the original stock worker and target")
        require(ack.get("zeroCosts") == offer.get("zeroCosts")
                and not any(field in ack for field in ("cost", "healthCost", "encounterCost")),
                "Survivor Use receipt disagrees with the original free stock offer")
        reason = ack.get("reason")
        if handler == "AttemptUseDoor":
            retry = offer.get("survivorExitRetryFor")
            require(reason == "stock_exit_arrival_observed" and ack.get("departureObserved") == "true"
                    and ack.get("destination") == offer["destination"]
                    and number(ack.get("arrivedGeneration")) == before.generation + 1
                    and ack.get("arrivedNight") == before.world.get("night")
                    and (not retry or (ack.get("survivorExitRetryFor") == retry
                                       and ack.get("survivorNavigation") == "stock_exit")),
                    "Survivor door receipt does not prove the assigned arrival")
            return (self.exit_arrived(offer, before, current)
                    and (not retry or current.stock_room_ready() and current.actors and current.members == before.members))
        if handler == "UseLoot":
            subject = self.pickup_subject(offer, before)
            require(reason == "stock_presentation_observed" and subject,
                    "Survivor loot receipt does not prove the required stock pickup")
            self.reconcile_pickup(intent, before, current, ack, subject)
            return False
        require(reason == "stock_required_use_observed"
                and all(current.world.get(field) == before.world.get(field)
                        for field in ("generation", "map", "instance", "night")),
                "Survivor required-item receipt does not prove consumption in the original room")
        if offer.get("requiredUseRetryFor"):
            return self.check_survivor_reward(before, current, offer, ack)
        return True

    def check_survivor_reward(self, before, current, offer, ack):
        balances = self.required_use_balances(before, offer)
        amount = number(offer["grantAmount"])
        wallet = number(balances["MetaCurrency"])
        require(ack.get("requiredUseRetryFor") == offer["requiredUseRetryFor"]
                and ack.get("requiredUseRoot") == offer.get("requiredUseRoot")
                and (not offer.get("requiredUseRoot") or ack.get("survivorNavigation") == "stock_use")
                and ack.get("requiredRemoved") == "true" and ack.get("resource") == "MetaCurrency"
                and ack.get("resourceBefore") == balances["MetaCurrency"] and wallet is not None and amount
                and number(ack.get("resourceDelta")) == amount and number(ack.get("resourceAfter")) == wallet + amount,
                "Survivor pickup lacks the exact stock removal and resource grant")
        return (self.survivor_reward_roster(current, offer, before.world) == before.survivor_use(offer)
                and number(current.world.get("required")) == int(before.world["required"]) - 1
                and not any(row.get("id") == offer["id"] for row in current.offers)
                and current.stock_fact("resource", "Money").get("value") == balances["Money"]
                and current.stock_fact("resource", "MetaCurrency").get("value") == ack["resourceAfter"])

    def failed_clear(self):
        if not self.pending or not self.blocked_action:
            return None
        failure = self.blocked_action
        offer, ack = failure["offer"], failure["ack"]
        source = self.pending[1]
        if not source.clear_offer_ready(offer) or ack.get("state") != "failed":
            return None
        if (ack.get("reason") in {"room_changed_before_stock_Kill_returned", "stock_clear_attacker_changed",
                                  "stock_clear_room_departed"}
                or self.protected_encounter_clear(offer, ack)):
            return failure
        return None

    @staticmethod
    def protected_encounter_clear(offer, ack):
        if (ack.get("reason") != "stock_encounter_clear_protected_enemy"
                or offer.get("method") != "encounter" or ack.get("method") != "encounter"
                or ack.get("wave") != offer.get("wave") or ack.get("encounterCompleted") != "false"
                or ack.get("workerSettled") != "true" or ack.get("workerPending") != "0"
                or ack.get("workerInFlight") != "0"
                or any(ack.get(field) != offer.get(field) for field in ("survivorSeat", "survivorActor"))):
            return False
        keys = ("batches", "targets", "resolved", "deaths", "armorSteps", "workerStarted", "workerReturned", "lastWave")
        counts = [number(ack.get(key)) for key in keys]
        if None in counts:
            return False
        batches, targets, resolved, deaths, armor, started, returned, last_wave = counts
        return (batches > 0 and resolved <= returned == started == targets
                and resolved == deaths + armor and 0 < (number(offer.get("wave")) or 0) <= last_wave)

    @staticmethod
    def clear_scope(snapshot):
        return [snapshot.world.get(field) for field in ("generation", "instance", "map", "night", "encounter", "wave")]

    def failed_clear_scope(self, source, failure):
        scope = self.clear_scope(source)
        offer, ack = failure["offer"], failure["ack"]
        if offer.get("method") != "encounter":
            return scope
        guardian = offer.get("guardianParent")
        start = number(offer.get("wave") if guardian else scope[-1])
        last = number(ack.get("lastWave"))
        if (not start or last is None or last < start or not self.clear_workers_returned(ack)
                or ack.get("method") != "encounter" or ack.get("wave") != offer.get("wave")
                or ack.get("encounterCompleted") != "false"
                or any(ack.get(field) != offer.get(field) for field in ("survivorSeat", "survivorActor"))):
            return None
        if guardian:
            return (scope if source.hecate_aftermath_quote(offer) and last == start
                    and all(ack.get(field) == offer[field] for field in ("guardianParent", "guardianActor")) else None)
        if offer.get("wave") != scope[-1]:
            return None
        scope[-1] = ack["lastWave"]
        return scope

    def valid_clear_restart(self, snapshot, offer):
        previous = self.clear_restart
        if (not previous or offer.get("kind") != "clear"
                or previous["scope"] != self.clear_scope(snapshot)):
            return "clearFallback" not in offer and ("clearSettled" not in offer or "survivorSeat" in offer)
        if any(offer.get(field) != value for field, value in previous.get("guardianChild", {}).items()):
            return False
        if "fallbackActor" in previous:
            if "clearFallback" not in offer:
                return self.clear_after_lost_fallback(snapshot, offer, previous)
            return (offer.get("clearFallback") == previous["request"] and offer["token"] != previous["token"]
                    and self.clear_fallback_actor(snapshot, offer) == previous["fallbackActor"])
        if offer.get("clearSettled") != previous["request"] or offer["token"] == previous["token"]:
            return False
        if "pinActor" in previous:
            return self.pin_clear_offer(snapshot, offer, previous["pinActor"])
        return snapshot.survivor_clear(offer)

    def pin_clear_offer(self, snapshot, offer, primary):
        seat, actor = primary
        world = snapshot.world
        hero = snapshot.heroes.get(actor, {})
        slot = snapshot.slots.get(seat, {})
        return (seat in SEATS and bool(number(actor)) and [world.get("primarySeat"), world.get("primaryActor")] == primary
                and offer.get("method") == "encounter" and offer.get("wave") == world.get("wave")
                and not {"survivorSeat", "survivorActor", "guardianParent", "guardianActor",
                         "clearPriorWave", "clearFallback", "parentRequest"} & offer.keys()
                and snapshot.clear_offer_ready(offer) and bool(number(world.get("hostiles")))
                and world.get("usedBlockDeath") == "true"
                and all(world.get(field) == "false" for field in ("hub", "heroDead", "handlingDeath", "primaryDown"))
                and snapshot.stock_fact("trait", "BlockDeathKeepsake").get("value") == "true"
                and snapshot.stock_fact("requirement", "TrueFatesQuestCanBeCompleted").get("value") == "false"
                and slot.get("actor") == actor and slot.get("inputBound") == slot.get("eligible") == "true"
                and hero.get("seat") == seat and hero.get("alive") == "true"
                and re.fullmatch(r"1(?:\.0+)?/\S+", hero.get("hp", "")) is not None
                and (snapshot.actors or self.primary_room_roster(snapshot)))

    def clear_after_lost_fallback(self, snapshot, offer, previous):
        old_seat, old_actor = previous["fallbackActor"]
        slot = snapshot.slots.get(old_seat, {})
        if (slot.get("eligible") != "false" or not number(snapshot.world.get("hostiles"))
                or offer["token"] in self.cancelled_tokens or offer["token"] == previous["token"]
                or any(field in offer for field in ("clearSettled", "clearPriorWave", "parentRequest"))
                or offer.get("survivorSeat") == old_seat or offer.get("survivorActor") == old_actor
                or not snapshot.survivor_clear(offer)):
            return False
        hero = snapshot.heroes.get(old_actor, {})
        down = (slot.get("actor") == old_actor and hero.get("seat") == old_seat and hero.get("alive") == "false"
                and re.fullmatch(r"0(?:\.0+)?/\S+", hero.get("hp", "")))
        actorless = (old_seat != snapshot.world.get("primarySeat") and slot.get("actor") == "none"
                     and slot.get("inputBound") == "false" and (old_seat in (snapshot.world.get("downSeats") or "").split("/")
                         or slot.get("reason") == "guest down in this room"))
        if not (down or actorless):
            return False
        generation, _, _, _, encounter, wave = previous["scope"]
        for expiry in self.dispatch_expiries.values():
            intent, ack = expiry["intent"], expiry["ack"]
            if (intent.get("clearFallback") == previous["request"]
                    and (intent.get("generation"), intent.get("key"), intent.get("wave")) == (generation, encounter, wave)
                    and ack.get("dispatched") == ack.get("pressed") == "false"
                    and ack.get("workerStarted") == ack.get("workerPending") == ack.get("workerInFlight") == "0"):
                return True
        return False

    def clear_fallback_actor(self, snapshot, offer):
        if (offer.get("method") not in {"kill", "ordinary", "damage"} or not snapshot.stock_room_ready()
                or not snapshot.clear_offer_ready(offer) or not snapshot.members
                or snapshot.world.get("screen") != "none" or snapshot.world.get("inputAllowed") != "true"
                or any(field in offer for field in ("clearSettled", "clearPriorWave", "parentRequest"))
                or (offer["method"] == "damage" and not self.clear_single_target(offer))):
            return None
        if "survivorSeat" in offer or "survivorActor" in offer:
            if snapshot.survivor_clear(offer):
                return [offer["survivorSeat"], offer["survivorActor"]]
            return None
        seat, actor = snapshot.world.get("primarySeat"), snapshot.world.get("primaryActor")
        if (seat in SEATS and number(actor) and snapshot.slots[seat].get("actor") == actor
                and (snapshot.actors or self.primary_room_action(snapshot, offer))):
            return [seat, actor]
        return None

    def settle_failed_encounter_clear_in_room(self, current, failure):
        intent, source = self.pending
        ack, original = failure["ack"], failure["offer"]
        if (not number(ack.get("workerStarted")) or not number(ack.get("protectedId"))
                or not TOKEN.fullmatch(ack.get("protectedName", ""))
                or not TOKEN.fullmatch(ack.get("protectedReason", ""))
                or self.stock_room_scope(current.world) != self.stock_room_scope(source.world)
                or current.identity != source.identity or current.boot != source.boot
                or current.members != source.members or current.world.get("encounter") != intent["key"]
                or current.world.get("wave") != ack["lastWave"] or current.world.get("dream") != "false"):
            return
        original_actor = [original.get("survivorSeat") or source.world.get("primarySeat"),
                          original.get("survivorActor") or source.world.get("primaryActor")]
        candidates = []
        for offer in current.offers:
            if (offer.get("clearFallback") != intent["request"] or offer["token"] in source.offered
                    or offer["token"] in self.cancelled_tokens):
                continue
            actor = self.clear_fallback_actor(current, offer)
            if actor == original_actor:
                candidates.append(offer)
        if len(candidates) != 1:
            return
        settlement = {"request": intent["request"], "token": intent["token"], "scope": self.clear_scope(current),
                      "before": source.world, "after": current.world, "ack": ack, "freshOffer": candidates[0],
                      "fallbackActor": original_actor}
        self.clear_settlements.append(settlement)
        self.clear_restart = settlement
        self.cancelled_tokens.add(intent["token"])
        self.pending = None
        self.blocked_action = None

    @staticmethod
    def clear_workers_drained(ack):
        started = number(ack.get("workerStarted"))
        return (ack.get("workerSettled") == "true"
                and ack.get("workerPending") == ack.get("workerInFlight") == "0"
                and started is not None and started == number(ack.get("workerReturned")))

    @staticmethod
    def clear_workers_returned(ack):
        return ack.get("reason") == "stock_clear_attacker_changed" and Evidence.clear_workers_drained(ack)

    def settle_failed_clear_in_room(self, current, failure):
        intent, source = self.pending
        ack = failure["ack"]
        if not self.clear_workers_returned(ack):
            return
        original = failure["offer"]
        old_seat = original.get("survivorSeat") or source.world.get("primarySeat")
        old_actor = original.get("survivorActor") or source.world.get("primaryActor")
        slot = current.slots.get(old_seat, {})
        child = ({field: original[field] for field in ("key", "wave", "guardianParent", "guardianActor")}
                 if original.get("method") == "encounter" and "guardianParent" in original else {})
        fresh = [offer for offer in current.offers if offer.get("clearSettled") == intent["request"]
                 and offer["token"] != intent["token"] and offer["token"] not in self.cancelled_tokens]
        pin_actor = None
        if (number(old_actor) and slot.get("eligible") == "false" and slot.get("actor") in {old_actor, "none"}):
            fresh = [offer for offer in fresh if offer.get("survivorSeat") != old_seat and current.survivor_clear(offer)
                     and all(offer.get(field) == value for field, value in child.items())]
        elif (not child and original.get("method") == "encounter" and "survivorSeat" not in original
              and "survivorActor" not in original and source.world.get("usedBlockDeath") == "false"
              and source.stock_fact("trait", "BlockDeathKeepsake").get("value") == "true"
              and source.stock_fact("requirement", "TrueFatesQuestCanBeCompleted").get("value") == "false"
              and number(ack.get("workerStarted")) and source.stock_room_ready()
              and source.identity and source.identity == current.identity and source.boot == current.boot
              and source.members and source.members == current.members):
            pin_actor = [old_seat, old_actor]
            fresh = [offer for offer in fresh if offer["token"] not in source.offered
                     and self.pin_clear_offer(current, offer, pin_actor)]
        else:
            return
        if len(fresh) != 1:
            return
        settlement = {"request": intent["request"], "token": intent["token"], "scope": self.clear_scope(current),
                      "before": source.world, "after": current.world, "ack": ack, "freshOffer": fresh[0]}
        if child:
            settlement["guardianChild"] = child
        if pin_actor:
            settlement["pinActor"] = pin_actor
        self.clear_settlements.append(settlement)
        self.clear_restart = settlement
        self.cancelled_tokens.add(intent["token"])
        self.pending = None
        self.blocked_action = None

    def following_guardian_child(self, current):
        if not self.pending or not self.blocked_action or self.continuation_pending or not current:
            return None
        intent, source = self.pending
        failure = self.blocked_action
        original, ack = failure["offer"], failure["ack"]
        if (original.get("key") != "HecateSpawns01" or original.get("method") != "encounter"
                or original.get("guardianParent") != "BossHecate01"
                or current.acks.get(intent["request"]) != ack or not number(ack.get("workerStarted"))
                or self.failed_clear_scope(source, failure) != self.clear_scope(current)
                or current.identity != source.identity or current.boot != source.boot or current.members != source.members):
            return None

        old_seat = original.get("survivorSeat") or source.world.get("primarySeat")
        old_actor = original.get("survivorActor") or source.world.get("primaryActor")
        if (old_seat not in SEATS or not number(old_actor)
                or current.slots[old_seat].get("eligible") != "false"
                or current.slots[old_seat].get("actor") not in {old_actor, "none"}):
            return None
        scope = self.stock_room_scope(source.world)
        children = [row for row in current.events if row.get("kind") == "guardianChild"
                    and self.stock_room_scope(row) == scope]
        if len(children) < 2:
            return None
        completed, active = children[-2:]
        prior = max((number(row.get("campaignEvent")) or 0 for row in source.events), default=0)
        completed_serial = number(completed.get("campaignEvent"))
        if (not completed_serial or completed_serial <= prior
                or number(active.get("campaignEvent")) != completed_serial + 1
                or (completed.get("key"), completed.get("value")) != ("HecateSpawns01", "complete")
                or (active.get("key"), active.get("value")) != ("HecateSpawns02", "active")
                or any(row.get("dream") != "false" or row.get("detail") != original["wave"] for row in (completed, active))):
            return None
        fresh = [offer for offer in current.offers if offer.get("key") == active["key"]
                 and all(offer.get(field) == original[field] for field in ("method", "wave", "guardianParent", "guardianActor"))
                 and not {"clearSettled", "clearPriorWave", "clearFallback", "parentRequest"} & offer.keys()
                 and offer["token"] not in source.offered and offer["token"] not in self.cancelled_tokens
                 and offer.get("survivorSeat") != old_seat and offer.get("survivorActor") != old_actor
                 and current.survivor_clear(offer) and self.action_source(current, offer)]
        if len(fresh) == 1:
            return {"token": fresh[0]["token"], "proof": {"request": intent["request"],
                    "completedEvent": completed["campaignEvent"], "activeEvent": active["campaignEvent"]}}
        return None

    def retire_failed_clear_for_next_wave(self, current, failure, settled_wave):
        intent, source = self.pending
        ack, original = failure["ack"], failure["offer"]
        old_wave = number(settled_wave)
        if (not old_wave or number(current.world.get("wave")) != old_wave + 1
                or not self.clear_workers_returned(ack) or not number(ack.get("workerStarted"))
                or self.stock_room_scope(current.world) != self.stock_room_scope(source.world)
                or current.world.get("encounter") != intent["key"] or not source.stock_room_ready() or not current.stock_room_ready()
                or not current.members or current.members != source.members or current.identity != source.identity
                or current.boot != source.boot or source.world.get("dream") != "false" or current.world.get("dream") != "false"
                or any(intent["key"] in encounters for encounters in BOSS_ENCOUNTERS.values())
                or any(ack.get(field) != original.get(field) for field in ("survivorSeat", "survivorActor"))):
            return
        old_seat = original.get("survivorSeat") or source.world.get("primarySeat")
        old_actor = original.get("survivorActor") or source.world.get("primaryActor")
        slot = current.slots.get(old_seat, {})
        if not number(old_actor) or slot.get("eligible") != "false":
            return
        actor, hero = slot.get("actor"), current.heroes.get(old_actor, {})
        down = (actor == old_actor and hero.get("seat") == old_seat and hero.get("alive") == "false"
                and re.fullmatch(r"0(?:\.0+)?/\S+", hero.get("hp", "")))
        down_seats = (current.world.get("downSeats") or "").split("/")
        actorless = (actor == "none" and original.get("survivorSeat") == old_seat and slot.get("inputBound") == "false"
                     and (old_seat in down_seats or slot.get("reason") == "guest down in this room"))
        if not (down or actorless):
            return
        fresh = [offer for offer in current.offers if offer.get("clearPriorWave") == intent["request"]
                 and "clearSettled" not in offer and offer["token"] != intent["token"] and offer["token"] not in self.cancelled_tokens
                 and offer.get("survivorSeat") != old_seat and offer.get("survivorActor") != old_actor and current.survivor_clear(offer)]
        if len(fresh) != 1:
            return
        self.clear_wave_retirements.append({"request": intent["request"], "token": intent["token"], "ack": ack,
                                            "before": source.world, "after": current.world, "freshOffer": fresh[0]})
        self.cancelled_tokens.add(intent["token"])
        self.pending = None
        self.blocked_action = None

    def retire_failed_clear(self, current, failure):
        intent, source = self.pending
        if self.is_unconfirmed(current):
            return
        protected = failure["ack"].get("reason") == "stock_encounter_clear_protected_enemy"
        if current.generation == source.generation:
            if protected:
                self.settle_failed_encounter_clear_in_room(current, failure)
                return
            settled_scope = self.failed_clear_scope(source, failure)
            if settled_scope is None:
                return
            if self.clear_scope(current) == settled_scope:
                self.settle_failed_clear_in_room(current, failure)
            else:
                self.retire_failed_clear_for_next_wave(current, failure, settled_scope[-1])
            return
        require((not protected or current.map == "Hub_Main") and current.world.get("hub") == "true"
                and current.world.get("heroDead") == "true"
                and current.phase in {"retired", "presentation"},
                "Failed stock clear did not reach an adjacent natural return")
        loaded = self.scoped_arrival(source, current, current.map)
        require(self.newer_room_event(source, loaded), "Failed stock clear lacks a new stock return instance")
        if current.phase != "retired" or not current.actors or (protected and not current.stock_room_ready()):
            return
        self.clear_retirements.append({"request": intent["request"], "token": intent["token"],
                                      "before": source.world, "after": current.world,
                                      "loaded": loaded, "ack": failure["ack"]})
        self.cancelled_tokens.add(intent["token"])
        self.pending = None
        self.blocked_action = None

    @staticmethod
    def death_dialogue_offer(snapshot, primary=None, *, native=False):
        world = snapshot.world
        if (snapshot.phase != "presentation" or world.get("screen") != "Dialog"
                or world.get("waiter") != "NarrativeLineNextInput" or not number(world.get("line"))
                or world.get("dialogue") in {None, "Dialog", "none", "unknown"}):
            return None
        if primary:
            if not Evidence.primary_death_dialogue(snapshot, primary, native=native):
                return None
        elif not snapshot.stock_wipe_roster():
            return None
        offers = [offer for offer in snapshot.offers if offer.get("kind") == "advance" and offer.get("mode") == "notify"
                  and offer.get("event") == world["waiter"] and offer.get("key") == world["dialogue"]
                  and not any(field in offer for field in ("parentRequest", "id"))]
        return offers[0] if len(offers) == 1 else None

    @staticmethod
    def primary_death_dialogue(snapshot, original=None, *, native=False):
        world = snapshot.world
        title = world.get("dialogue")
        if not title or not (Evidence.native_death_state(snapshot) if native else snapshot.stock_primary_death_roster()):
            return None
        fact = snapshot.stock_fact("deathDialogue", title)
        expected = dict(value="active", handler="DeathPresentation", presentation="DoomAppearancePresentation",
                        sourceName="NPC_Moros_01", dialogue=title, screen="Dialog", waiter="NarrativeLineNextInput")
        if (all(fact.get(field) == value for field, value in expected.items())
                and number(fact.get("sourceId")) and number(fact.get("line"))
                and all(fact.get(field) == world.get(field) for field in
                        ("generation", "instance", "night", "map", "line", "screen", "waiter",
                         "primarySeat", "primaryActor", "heroDead", "handlingDeath"))
                and world.get("dialogueSourceId") == fact["sourceId"] and world.get("dialogueSourceName") == fact["sourceName"]
                and (not original or all(fact.get(field) == original[field] for field in
                     ("generation", "instance", "night", "map", "dialogue", "sourceId", "primarySeat", "primaryActor")))):
            return fact
        return None

    def failed_clear_death_offer(self):
        failure, current = self.failed_clear(), self.last
        if (not failure or self.continuation_pending or not self.clear_workers_drained(failure["ack"])
                or current.acks.get(failure["request"]) != failure["ack"]):
            return None
        intent, source = self.pending
        original_offer = failure["offer"]
        guardian = original_offer.get("guardianParent")
        if guardian:
            # A drained Hecate reinforcement uses the child's key and wave,
            # while the loaded room and death dialogue still belong to the parent.
            parent = self.settled_hecate_parent(source)
            if (original_offer.get("method") != "encounter" or not parent
                    or parent.get("targetId") != original_offer.get("guardianActor")
                    or current.world.get("encounterState") != "active"
                    or self.failed_clear_scope(source, failure) != self.clear_scope(current)):
                return None
        if (self.stock_room_scope(current.world) != self.stock_room_scope(source.world)
                or current.identity != source.identity or current.boot != source.boot or current.members != source.members
                or current.world.get("encounter") != (guardian or intent["key"])
                or current.world.get("primarySeat") != source.world.get("primarySeat")
                or current.world.get("primaryActor") != source.world.get("primaryActor")):
            return None
        offer = self.death_dialogue_offer(current)
        if offer and offer["token"] not in self.cancelled_tokens:
            return {"request": intent["request"], "token": intent["token"], "ack": failure["ack"],
                    "after": current.world, "roster": current.stock_wipe_roster(), "offer": offer}
        if (not guardian and original_offer.get("method") == "encounter" and not original_offer.get("survivorSeat")
                and self.clear_workers_returned(failure["ack"]) and number(failure["ack"].get("workerStarted"))
                and failure["ack"].get("encounterCompleted") == "false"
                and self.failed_clear_scope(source, failure) == self.clear_scope(current)):
            primary = self.primary_death_dialogue(current)
            roster = current.stock_primary_death_roster()
            if primary and [row["actor"] for row in roster] == source.actors:
                offer = self.death_dialogue_offer(current, primary)
                if offer and offer["token"] not in self.cancelled_tokens:
                    return {"request": intent["request"], "token": intent["token"], "ack": failure["ack"],
                            "after": current.world, "roster": roster, "offer": offer, "primaryDeath": primary}
        return None

    def retire_failed_clear_to_death_dialogue(self, retirement):
        # Published transcripts used an action-specific record. Keep its original validator.
        require(retirement and retirement == self.failed_clear_death_offer(),
                "Failed clear retirement lacks settled workers and a live stock death line in its original room")
        self.death_presentation = self.last
        self.primary_death_presentation = retirement.get("primaryDeath")
        self.cancelled_tokens.add(retirement["token"])
        self.pending = None
        self.blocked_action = None

    @staticmethod
    def native_death_state(snapshot):
        world = snapshot.world
        seat, actor = world.get("primarySeat"), world.get("primaryActor")
        slot, hero = snapshot.slots.get(seat, {}), snapshot.heroes.get(actor, {})
        return (snapshot.stock_room_ready() and bool(snapshot.members) and bool(snapshot.night) and not snapshot.actors
                and slot.get("actor") == actor and hero.get("seat") == seat and hero.get("alive") == "false"
                and bool(re.fullmatch(r"0(?:\.0+)?/\S+", hero.get("hp", "")))
                and world.get("heroDead") == world.get("handlingDeath") == "true"
                and world.get("hub") == world.get("dream") == "false"
                and world.get("primaryDown") != "true" and world.get("inputAllowed") == "false")

    def native_death_roster(self, current):
        if not self.native_death_state(current):
            return []
        established = self.room_party
        scope = self.stock_room_scope(current.world)
        primary = current.world.get("primarySeat")
        if (not established or established["scope"] != scope or established["identity"] != current.identity
                or established["members"] != current.members or established["primary"] != primary):
            return []
        roster = current.stock_primary_death_roster(require_presentation=False)
        if not roster and (actors := current.stock_wipe_roster()):
            roster = [dict(seat=seat, actor=actor, alive="false", inputBound="false",
                           hp=current.heroes.get(actor, {}).get("hp"))
                      for seat, actor in zip(sorted(SEATS), actors)]
        if roster and all(row["actor"] in {expected, "none"}
                          for row, expected in zip(roster, established["actors"])):
            return roster
        return []

    def native_death_line(self, current):
        source = self.death_presentation
        if (self.stock_room_scope(source.world) != self.stock_room_scope(current.world)
                or not self.native_death_roster(current)):
            return None
        for entry in self.native_death_entry["interrupted"]:
            request = entry["intent"]["request"]
            latest = self.death_interrupted_requests[request]
            # Only a live receipt can keep input fenced. A terminal receipt may
            # still have incomplete worker accounting, which remains recorded.
            if (self.stock_room_scope(entry["before"]) == self.stock_room_scope(source.world)
                    and (latest["ack"] or {}).get("state") == "accepted"
                    and (request in current.acks or latest["awaitingWorkers"])):
                return None
        offer = self.native_death_dialogue_offer(current)
        if offer and offer["token"] not in self.cancelled_tokens and not any(
                action["kind"] == "advance" and action["key"] == offer["key"]
                and self.stock_room_scope(action["before"]) == self.stock_room_scope(current.world)
                and action["before"].get("line") == current.world.get("line") for action in self.history):
            return offer
        return None

    def native_death_dialogue_offer(self, snapshot, *, original_line=False):
        primary = self.primary_death_presentation
        if primary and (offer := self.death_dialogue_offer(snapshot, primary, native=True)):
            return offer
        if ((not primary or original_line)
                and not snapshot.stock_fact("deathDialogue", snapshot.world.get("dialogue"))
                and all(row["alive"] == "false" for row in self.native_death_entry["roster"])):
            return self.death_dialogue_offer(snapshot)
        return None

    def death_interruption(self, pending, submission, ack, *, observed=False):
        intent, source = pending
        record = dict(intent=intent, offer=source.offered[intent["token"]], before=source.world,
                      submission=submission, ack=None, workObserved=observed, awaitingWorkers=False,
                      workerCountersReported=False)
        return self.update_death_interruption(record, ack)

    def update_death_interruption(self, record, ack):
        if ack is not None:
            intent, previous = record["intent"], record["ack"]
            require(not record["submission"].get("refusal")
                    and all(ack.get(field) == intent[field] for field in ("request", "generation", "token"))
                    and ((ack.get("kind"), ack.get("key")) == (intent["kind"], intent["key"])
                         or ack.get("state") == "rejected" and ack.get("reason") in {"request_busy", "offer_stale_or_unavailable"}
                         and (ack.get("kind"), ack.get("key")) == ("unknown", "unknown")
                         and ack.get("pressed") == ack.get("dispatched") == "false"),
                    "Interrupted request receipt disagrees with its original action")
            require(ack.get("state") in {"accepted", "completed", "failed", "rejected"}
                    and (not previous or previous["state"] == "accepted" or previous == ack),
                    "Authority changed an interrupted action's terminal receipt")
        marker = ack or record["ack"] or {}
        counters = ("workerStarted", "workerReturned", "workerPending", "workerInFlight")
        worker_reported = record["workerCountersReported"] or any(field in marker for field in (*counters, "workerSettled"))
        worker_live = (marker.get("workerSettled") == "false"
                       or any((number(marker.get(field)) or 0) > 0 for field in counters[2:])
                       or (number(marker.get("workerStarted")) or 0) > (number(marker.get("workerReturned")) or 0))
        scheduled = (marker.get("state") == "accepted"
                     and any(marker.get(field) == "true" for field in ("scheduled", "useStarted", "workerScheduled")))
        terminal = marker.get("state") in {"completed", "failed", "rejected"}
        drained = self.clear_workers_drained(marker) or terminal and not worker_reported
        awaiting = worker_live or scheduled or (record["awaitingWorkers"] and not drained)
        observed = (record["workObserved"] or awaiting or marker.get("state") == "completed"
                    or any(marker.get(field) == "true" for field in ("pressed", "dispatched", "departureObserved",
                                                                   "attacked", "hitObserved", "scheduled", "useStarted", "workerScheduled"))
                    or bool(marker.get("handlerObserved") or marker.get("sourceWeapon"))
                    or any((number(marker.get(field)) or 0) > 0 for field in (*counters, "attackSamples")))
        unpressed = ((record["submission"].get("refusal") and not marker)
                     or marker.get("state") in {"failed", "rejected"} and marker.get("pressed") == "false"
                     and marker.get("dispatched") in {None, "false"}
                     and not any(marker.get(field) for field in ("sourceId", "sourceName")))
        disposition = ("awaiting_workers" if awaiting else "effect_unverified" if observed else
                       "not_dispatched" if unpressed else "delivery_unverified")
        return {**record, "ack": marker or None, "workObserved": observed,
                "awaitingWorkers": awaiting, "workerCountersReported": worker_reported, "disposition": disposition}

    def enter_native_death(self, entry):
        self.native_death_entry = entry
        self.death_presentation = self.last
        self.primary_death_presentation = entry["primaryDeath"]
        for interrupted in entry["interrupted"]:
            self.remember_death_interruption(interrupted)
        if self.blocked_action:
            self.cancelled_tokens.add(self.blocked_action["token"])
        self.pending = self.pending_ack = self.pending_dispatch_expiry = None
        self.pending_use_observed = self.pending_guardian_entry_line = False
        self.blocked_action = self.blocked_snapshot = self.gather_window = None
        self.continuation_pending = self.continuation_failed = self.anomaly_departure = None
        self.purchase_ready = self.required_use_ready = None

    def remember_death_interruption(self, interrupted):
        intent = interrupted["intent"]
        self.death_interrupted_requests[intent["request"]] = interrupted
        self.cancelled_tokens.add(intent["token"])

    def observe_native_death(self, current):
        for request, ack in current.acks.items():
            record = self.death_interrupted_requests.get(request)
            if record and ack != record["ack"]:
                self.death_interrupted_requests[request] = self.update_death_interruption(record, ack)
        if (self.native_death_entry and not self.primary_death_presentation
                and self.stock_room_scope(current.world) == self.stock_room_scope(self.death_presentation.world)
                and self.native_death_roster(current)):
            self.primary_death_presentation = self.primary_death_dialogue(current, native=True)

    def finish_native_death_line(self, queue, refusal):
        # A real load can outrun the last line's ACK. Preserve it for later
        # readback without crediting the advance or holding the return open.
        if self.pending:
            line = self.death_interruption(self.pending, {"queueRecord": queue, "refusal": refusal}, self.pending_ack,
                                           observed=self.pending_use_observed)
            self.remember_death_interruption(line)
            self.pending = self.pending_ack = self.blocked_action = self.blocked_snapshot = None

    def death_arrival(self, current):
        if (self.primary_death_presentation or self.native_death_entry) and current.members != self.death_presentation.members:
            return None
        return self.stock_death_arrival(self.death_presentation, current)

    def stock_death_arrival(self, source, current):
        if (not source or current.generation == source.generation or self.is_unconfirmed(current)
                or current.phase != "retired" or not current.actors or not current.stock_room_ready()
                or current.world.get("hub") != "true" or current.world.get("heroDead") != "true"):
            return None
        loaded = self.scoped_arrival(source, current, "Hub_Main")
        require(self.newer_room_event(source, loaded), "Stock death return lacks an adjacent Crossroads room instance")
        return loaded

    def check_death_dialogue(self, before, current, offer, ack):
        primary = self.primary_death_presentation
        native = bool(self.native_death_entry)
        original = (self.native_death_dialogue_offer(before, original_line=True) if native
                    else self.death_dialogue_offer(before, primary))
        require(original == offer and ack.get("reason") == "stock_dialogue_advanced",
                "Death presentation receipt lacks its original stock dialogue waiter")
        if self.is_unconfirmed(current):
            return False
        if current.generation != before.generation:
            return bool(self.death_arrival(current))
        require(self.stock_room_scope(current.world) == self.stock_room_scope(before.world),
                "Stock death dialogue changed its original room instance")
        world = current.world
        return (world.get("screen") == "Dialog" and (number(world.get("line")) or 0) > int(before.world["line"])
                and (not primary or self.primary_death_dialogue(current, primary, native=native))
                or world.get("screen") == "none" and world.get("waiter") in {None, "none"})

    def failed_gathering(self):
        if not self.pending or not self.blocked_action:
            return None
        failure = self.blocked_action
        offer, ack = failure["offer"], failure["ack"]
        source = self.pending[1]
        if (offer.get("kind") == "interact" and offer.get("mode") == "use"
                and offer.get("handler") == "UsePickaxePoint" and offer.get("object") == offer.get("key")
                and offer.get("required") == "false" and offer.get("optional") == offer.get("gathering") == "true"
                and offer.get("autoActivate") in {None, "false"} and "cost" not in offer
                and number(offer.get("id")) and number(offer.get("nodeHealth")) and offer.get("resource")
                and source.actors and number(source.world.get("instance")) and source.world.get("screen") == "none"
                and number(source.stock_fact("resource", offer["resource"]).get("value")) is not None
                and ack.get("state") == "failed" and ack.get("reason") == "stock_pickaxe_result_unconfirmed"
                and ack.get("pressed") == "true" and ack.get("retryable") == "false"):
            return failure
        return None

    @staticmethod
    def stock_room_scope(world):
        return tuple(world.get(field) for field in ("generation", "map", "night", "instance"))

    @staticmethod
    def settled_gathering_room(snapshot):
        world = snapshot.world
        return (snapshot.actors and snapshot.phase in {"active", "hub", "retired"}
                and world.get("screen") == "none" and world.get("inputAllowed") == "true"
                and world.get("encounterState") in {"complete", "none"} and world.get("hostiles") == "0"
                and world.get("heroDead") == world.get("handlingDeath") == "false"
                and world.get("dialogue") in {None, "none"} and world.get("waiter") in {None, "none"})

    @staticmethod
    def gather_node(snapshot, offer):
        node = snapshot.stock_fact("nodeHealth", offer["id"])
        if (node.get("id") == offer["id"] and node.get("resource") == offer["resource"]
                and Evidence.stock_room_scope(node) == Evidence.stock_room_scope(snapshot.world)):
            return node
        return {}

    @staticmethod
    def stock_ore_delta(health_before, health_after, wallet_before, wallet_after):
        start, old, new = map(number, (health_before, wallet_before, wallet_after))
        health = number(health_after)
        if health is None and isinstance(health_after, str) and health_after.startswith("-"):
            magnitude = number(health_after[1:])
            health = -magnitude if magnitude is not None else None
        if None in (start, health, old, new):
            return False
        # Retail grants ore per health consumed, with a possible doubled tool reward.
        loss = start - max(0, health)
        return loss > 0 and new - old in {loss, 2 * loss}

    def retire_failed_gathering(self, current, failure):
        intent, source = self.pending
        offer = failure["offer"]
        if (not self.settled_gathering_room(current) or current.actors != source.actors
                or self.stock_room_scope(current.world) != self.stock_room_scope(source.world)):
            return
        raw = current.stock_fact("nodeHealth", offer["id"])
        if raw and self.gather_node(current, offer).get("swingSettled") != "true":
            return
        key = (self.stock_room_scope(source.world), offer["id"])
        retirement = {"request": intent["request"], "token": intent["token"], "offer": offer,
                      "before": source.world, "after": current.world, "ack": failure["ack"], "actors": current.actors,
                      "resourceBefore": source.stock_fact("resource", offer["resource"]).get("value"),
                      "resourceAtRetirement": current.stock_fact("resource", offer["resource"]).get("value")}
        self.gather_records.append(("optional_gather_retirement", retirement))
        self.gather_fences[key] = retirement
        self.gather_health.pop(key, None)
        self.gather_window = retirement
        self.cancelled_tokens.add(intent["token"])
        self.pending = None
        self.blocked_action = None

    def observe_gathering(self, current):
        retirement = self.gather_window
        if not retirement:
            return
        offer = retirement["offer"]
        resource = current.stock_fact("resource", offer["resource"]).get("value")
        if (not self.settled_gathering_room(current) or current.actors != retirement["actors"]
                or self.stock_room_scope(current.world) != self.stock_room_scope(retirement["before"])
                or resource != retirement["resourceAtRetirement"]):
            self.gather_window = None
            return
        node = self.gather_node(current, offer)
        if (node.get("swingSettled") != "true" or node.get("recordedHealth", node["value"]) != node["value"]
                or not self.stock_ore_delta(offer["nodeHealth"], node["value"], retirement["resourceBefore"], resource)):
            return
        request = retirement["request"]
        self.gather_outcomes[request] = {"request": request, "node": node, "nodeHealthBefore": offer["nodeHealth"],
                                         "resourceBefore": retirement["resourceBefore"], "resourceAfter": resource}
        self.gather_records.append(("observed_gathering", self.gather_outcomes[request]))
        self.gather_health[(self.stock_room_scope(current.world), offer["id"])] = node["value"]
        self.gather_window = None

    def fresh_gathering_offer(self, snapshot, offer):
        site = (self.stock_room_scope(snapshot.world), offer.get("id"))
        retirement = self.gather_fences.get(site)
        if not retirement:
            return True
        stock, health = retirement["offer"], self.gather_health.get(site)
        if snapshot.actors != retirement["actors"] or not number(health) or offer["token"] == retirement["token"] or any(
                offer.get(field) != stock.get(field) for field in ("kind", "key", "handler", "mode", "object", "resource")):
            return False
        node = self.gather_node(snapshot, stock)
        return (node.get("swingSettled") == "true" and node.get("value") == health == offer.get("nodeHealth")
                and node.get("recordedHealth", node["value"]) == node["value"]
                and offer.get("required") == "false" and offer.get("optional") == offer.get("gathering") == "true"
                and offer.get("autoActivate") in {None, "false"} and "cost" not in offer)

    def advance_gather_health(self, site, source, current, offer, ack):
        resource = offer["resource"]
        baseline = source.stock_fact("resource", resource).get("value")
        health = self.gather_health[site]
        after, balance = ack.get("nodeHealthAfter"), ack.get("resourceAfter")
        require(ack.get("reason") == "stock_pickaxe_observed" and ack.get("pressed") == "true"
                and ack.get("sourceId") == offer["id"] and ack.get("sourceName") == offer["object"]
                and ack.get("handlerObserved") == offer["handler"] and ack.get("resource") == resource
                and ack.get("nodeHealthBefore") == health == offer["nodeHealth"]
                and ack.get("resourceBefore") == baseline
                and self.stock_ore_delta(health, after, baseline, balance),
                "Fresh stock swing receipt disagrees with its original node, health or wallet")
        if (self.stock_room_scope(current.world) != site[0] or current.actors != source.actors
                or not self.settled_gathering_room(current)):
            return False
        node = self.gather_node(current, offer)
        if (node.get("swingSettled") != "true" or node.get("value") != after
                or node.get("recordedHealth", after) != after
                or current.stock_fact("resource", resource).get("value") != balance):
            return False
        self.gather_health[site] = after
        return True

    def predebit_offer(self):
        if not self.pending or not self.blocked_action:
            return None
        failure, source = self.blocked_action, self.pending[1]
        offer, ack = failure["offer"], failure["ack"]
        cost = re.fullmatch(r"([A-Za-z0-9_]+)/([1-9][0-9]{0,15})", offer.get("cost", ""))
        if (offer.get("kind") == "craft" and offer.get("handler") == "HandleWeaponShopPurchase"
                and offer.get("mode") == "notify" and offer.get("event") == "ScreenInputWeaponShop"
                and source.world.get("screen") == "WeaponShop" and source.world.get("menuReady") == "true"
                and source.map == "Hub_PreRun" and source.actors and cost
                and ack.get("state") == "failed" and ack.get("reason") == WEAPON_PREDEBIT_ERROR
                and not failure.get("purchaseRetryFor")):
            return offer, cost[1], cost[2]
        return None

    def reconcile_predebit(self, current, purchase):
        intent, source = self.pending
        offer, currency, cost = purchase
        room = ("generation", "map", "instance", "night")
        require(all(current.world.get(field) == source.world.get(field) for field in room),
                "Failed stock purchase left its original room")
        evidence = current.stock_fact("stockPreDebit", intent["request"])
        if evidence.get("value") != "restored" or current.world.get("menuReady") != "true":
            return
        menu = ("screen", "menuInstance", "menuCategory")
        require(all(current.world.get(field) == source.world.get(field) == self.blocked_snapshot.world.get(field)
                    for field in menu) and current.bindings == source.actors,
                "Restored purchase UI is not the original native screen or actors")
        expected = {"id": offer["id"], "subject": offer["key"], "handler": offer["handler"],
                    "resource": currency, "cost": cost, "unlocked": "false", "runUnlocked": "false",
                    "failure": "missing_cost_backing"}
        expected.update({field: current.world[field] for field in ("menuInstance", "menuCategory", "generation", "night")})
        require(all(evidence.get(key) == value for key, value in expected.items()),
                "Stock pre-debit receipt disagrees with the exact original item or scope")
        wallet = evidence.get("wallet")
        require(number(wallet) is not None and number(wallet) >= number(cost)
                and all(snapshot.stock_fact("resource", currency).get("value") == wallet
                        and snapshot.stock_fact("unlock", offer["key"]).get("value") == "false"
                        for snapshot in (source, self.blocked_snapshot, current)),
                "Stock purchase left a debit or unlock before recovery")
        for kind, key, expected_value in (("runUnlock", offer["key"], "false"),
                                          ("lifetimeSpent", currency, evidence.get("lifetimeSpent")),
                                          ("runSpent", currency, evidence.get("runSpent"))):
            require((kind == "runUnlock" or number(expected_value) is not None)
                    and current.stock_fact(kind, key).get("value") == expected_value
                    and all(snapshot.stock_fact(kind, key).get("value", expected_value) == expected_value
                            for snapshot in (source, self.blocked_snapshot)),
                    "Stock pre-debit receipt conflicts with run unlock or spent counters")
        matches = [live for live in current.offers if live["token"] != intent["token"]
                   and live.get("mode") == "weaponCraft"
                   and all(live.get(field) == offer.get(field)
                           for field in ("id", "kind", "key", "cost", "handler", "event"))]
        if len(matches) != 1:
            return
        recovery = {"request": intent["request"], "token": matches[0]["token"], "receipt": evidence,
                    "actors": current.bindings,
                    "scope": {field: current.world[field] for field in (*room, *menu)}}
        self.purchase_recoveries.append(recovery)
        self.purchase_ready = recovery
        self.cancelled_tokens.add(intent["token"])
        self.pending = None
        self.blocked_action = None

    def purchase_token(self, snapshot):
        recovery = self.purchase_ready
        receipt = recovery["receipt"]
        offer = snapshot.offered.get(recovery["token"], {})
        require(snapshot.world.get("menuReady") == "true" and snapshot.bindings == recovery["actors"]
                and all(snapshot.world.get(field) == value for field, value in recovery["scope"].items())
                and snapshot.stock_fact("stockPreDebit", recovery["request"]) == receipt
                and all(offer.get(field) == value for field, value in (
                    ("kind", "craft"), ("mode", "weaponCraft"), ("event", "ScreenInputWeaponShop"),
                    ("handler", receipt["handler"]), ("id", receipt["id"]),
                    ("key", receipt["subject"]), ("cost", f"{receipt['resource']}/{receipt['cost']}")))
                and snapshot.stock_fact("resource", receipt["resource"]).get("value") == receipt["wallet"]
                and snapshot.stock_fact("lifetimeSpent", receipt["resource"]).get("value") == receipt["lifetimeSpent"]
                and snapshot.stock_fact("runSpent", receipt["resource"]).get("value") == receipt["runSpent"]
                and all(snapshot.stock_fact(kind, receipt["subject"]).get("value") == "false"
                        for kind in ("unlock", "runUnlock")),
                "Restored stock purchase no longer has its exact offer, unchanged balances or readiness")
        return recovery["token"]

    def check_retried_purchase(self, intent, before, current, ack):
        recovery = next(row for row in self.purchase_recoveries if row["request"] == intent["purchaseRetryFor"])
        receipt = recovery["receipt"]
        key, currency, amount = receipt["subject"], receipt["resource"], int(receipt["cost"])
        require(ack.get("reason") == "stock_component_dispatched"
                and all(current.world.get(field) == before.world.get(field)
                        for field in ("generation", "map", "instance", "night")),
                "Restored stock purchase receipt left its original dispatch scope")
        if any(current.stock_fact(kind, key).get("value") != "true" for kind in ("unlock", "runUnlock")):
            return False
        for kind, expected in (("resource", int(receipt["wallet"]) - amount),
                               ("lifetimeSpent", int(receipt["lifetimeSpent"]) + amount),
                               ("runSpent", int(receipt["runSpent"]) + amount)):
            require(number(current.stock_fact(kind, currency).get("value")) == expected,
                    "Restored stock purchase has an unexpected debit or spend tally")
        return True

    def required_use_roster(self, snapshot, offer):
        if snapshot.phase == "presentation":
            return snapshot.bindings or self.primary_room_roster(snapshot, presentation=True)
        return snapshot.actors or self.primary_room_action(snapshot, offer)

    @staticmethod
    def required_use_balances(snapshot, offer, additional=()):
        names = {part.split("/")[0] for field in ("cost", "zeroCosts") for part in offer.get(field, "").split("+") if part}
        names.update(additional)
        if offer.get("resource"):
            names.add(offer["resource"])
        return {name: snapshot.stock_fact("resource", name).get("value") for name in sorted(names)}

    @staticmethod
    def required_dialogue_offer(offer):
        return (offer.get("kind") == "dialogue" and offer.get("mode") == "use"
                and offer.get("handler") == "UseNPC" and offer.get("required") == "true"
                and offer.get("object") == offer.get("npc") and TOKEN.fullmatch(offer.get("object") or "")
                and number(offer.get("id")) and free_stock_use(offer)
                and offer.get("autoActivate") in {None, "false"})

    def required_dialogue_ready(self, snapshot, world, actors, key):
        return (snapshot.stock_room_ready() and snapshot.phase == "active" and snapshot.actors == actors
                and self.stock_room_scope(snapshot.world) == self.stock_room_scope(world)
                and snapshot.world.get("screen") == "none" and snapshot.world.get("inputAllowed") == "true"
                and snapshot.world.get("encounterState") == "complete" and snapshot.world.get("hostiles") == "0"
                and all(snapshot.world.get(field) == "false" for field in
                        ("dream", "hub", "heroDead", "handlingDeath", "primaryDown"))
                and all(snapshot.world.get(field) == world.get(field) for field in
                        ("encounter", "required", "primarySeat", "primaryActor"))
                and not snapshot.has_recorded_text(key))

    def failed_required_dialogue(self, queue):
        if not queue or not self.pending or not self.blocked_action or self.pending_use_observed:
            return None
        intent, source = self.pending
        terminal = self.blocked_snapshot
        offer, ack = self.blocked_action["offer"], self.blocked_action["ack"]
        if (offer.get("npcNavigation") == "stock_use" or intent.get("requiredUseRoot")
                or offer.get("npcRecovery") is not None
                or not self.required_dialogue_offer(offer)
                or not source.actors or not number(source.world.get("required"))
                or ack.get("state") != "failed" or ack.get("reason") != "stock_target_unreachable"
                or ack.get("pressed") != "false" or ack.get("retryable") != "false"
                or ack.get("dispatched") not in {None, "false"}
                or any(field in ack for field in ("handlerObserved", "sourceId", "sourceName"))
                or any(frame.members != source.members or frame.identity != source.identity
                       or not self.required_dialogue_ready(frame, source.world, source.actors, offer["key"])
                       for frame in (source, terminal))):
            return None
        previous = [prior for prior in self.required_use_recoveries
                    if self.stock_room_scope(prior["before"]) == self.stock_room_scope(source.world)
                    and prior["offer"]["id"] == offer["id"]]
        root = intent.get("requiredUseRetryFor")
        modern = not root and offer.get("npcNavigationRevision") == "1"
        if root:
            if (len(previous) != 1 or previous[0]["request"] != root or not previous[0].get("requiredDialogue")
                    or "requiredUseRoot" in previous[0] or self.required_dialogue_token(source, previous[0]) != intent["token"]
                    or ack.get("requiredUseRetryFor") != root or ack.get("navigation") != "stock_npc_offset_walk"
                    or ack.get("dispatched") != "false" or ack.get("neutralized") != "true"):
                return None
        elif previous:
            return None
        if modern and (source.map != "F_PostBoss01" or source.world.get("encounter") != "Story_Chronos_01"
                       or offer.get("object") != "NPC_Chronos_01"
                       or ack.get("navigation") != "stock_npc_offset_walk" or ack.get("dispatched") != "false"
                       or ack.get("neutralized") != "true" or ack.get("requiredUseRetryFor") is not None):
            return None
        recovery = {"request": intent["request"], "offer": offer, "ack": ack, "before": source.world,
                    "actors": source.actors, "members": source.members, "identity": source.identity, "requiredDialogue": True}
        if root:
            recovery["requiredUseRoot"] = root
        if modern:
            recovery["npcRecovery"] = "offset_unpressed"
        return recovery

    def required_dialogue_token(self, snapshot, recovery):
        original = recovery["offer"]
        if (snapshot.members != recovery["members"] or snapshot.identity != recovery["identity"]
                or not self.required_dialogue_ready(snapshot, recovery["before"], recovery["actors"], original["key"])):
            return None
        request = recovery["request"]
        marker = snapshot.stock_fact("requiredDialogueRetry", request)
        expected = dict(value="stock_unstarted", id=original["id"], sourceName=original["object"],
                        handler="UseNPC", dialogue=original["key"], required="true", useable="true")
        root = recovery.get("requiredUseRoot")
        modern = recovery.get("npcRecovery")
        navigation = "stock_use" if root or modern else None
        if root:
            first = next((prior for prior in self.required_use_recoveries
                          if prior["request"] == root and prior.get("requiredDialogue") and "requiredUseRoot" not in prior), None)
            if not first or snapshot.acks.get(root) != first["ack"] or snapshot.acks.get(request) != recovery["ack"]:
                return None
            expected.update(requiredUseRoot=root, npcNavigation=navigation)
        if modern:
            if snapshot.acks.get(request) != recovery["ack"]:
                return None
            expected.update(npcRecovery=modern, npcNavigation=navigation)
        if (self.stock_room_scope(marker) != self.stock_room_scope(snapshot.world)
                or any(marker.get(field) != value for field, value in expected.items())):
            return None
        matches = [offer["token"] for offer in snapshot.offers
                   if offer["token"] != original["token"] and offer["token"] not in self.cancelled_tokens
                   and offer.get("requiredUseRetryFor") == request and offer.get("npcNavigationRevision") == "1"
                   and offer.get("requiredUseRoot") == root and offer.get("npcNavigation") == navigation
                   and offer.get("npcRecovery") == modern
                   and self.required_dialogue_offer(offer)
                   and self.required_dialogue_navigation(offer)
                   and (not navigation or all(offer.get(field) == marker.get(field) for field in
                                               ("distance", "directRange", "stockRange")))
                   and all(offer[field] == original[field] for field in ("id", "object", "key"))]
        return matches[0] if len(matches) == 1 else None

    @staticmethod
    def required_dialogue_direct_range(record, *, require_near=True):
        distance, direct, stock = (number(record.get(field)) for field in ("distance", "directRange", "stockRange"))
        return distance is not None and bool(direct and stock and 0 < stock <= direct <= min(390, stock + 90)
                                             and (not require_near or distance <= direct))

    def required_dialogue_navigation(self, offer):
        navigation = offer.get("npcNavigation")
        root, retry = offer.get("requiredUseRoot"), offer.get("requiredUseRetryFor")
        modern = offer.get("npcRecovery")
        if modern is not None:
            return (modern == "offset_unpressed" and navigation == "stock_use" and root is None and bool(retry)
                    and self.required_dialogue_direct_range(offer, require_near=False))
        if navigation is None:
            return root is None
        return (navigation == "stock_use" and (root is None and retry is None or bool(root and retry))
                and self.required_dialogue_direct_range(offer, require_near=bool(root)))

    def required_dialogue_opening(self, snapshot):
        scope = self.stock_room_scope(snapshot.world)
        observed = next((dialogue for dialogue in reversed(self.chronos_dialogues)
                         if self.stock_room_scope(dialogue["before"]) == scope), None)
        if observed:
            return observed
        return next((action for action in reversed(self.history)
                     if action["ack"].get("reason") in {"stock_npc_dialogue_observed", "stock_chronos_follow_up_observed"}
                     and self.stock_room_scope(action["before"]) == scope), None)

    @staticmethod
    def required_dialogue_subject(opening):
        return opening["dialogueProof"] if "dialogueProof" in opening else opening["ack"]

    def chronos_followup_source(self, snapshot, offer):
        world = snapshot.world
        fact = snapshot.stock_fact("chronosRevealFollowUp", "ChronosRevealFollowUp")
        opening = self.required_dialogue_opening(snapshot)
        reveal = fact.get("reveal")
        scope = self.stock_room_scope(world)
        if (snapshot.map != "F_PostBoss01" or world.get("encounter") != "Story_Chronos_01"
                or world.get("required") != "1" or not snapshot.actors
                or not self.required_dialogue_ready(snapshot, world, snapshot.actors, "ChronosRevealFollowUp")
                or reveal not in {"ChronosReveal01", "ChronosReveal01B"} or not snapshot.has_recorded_text(reveal)
                or not opening or opening["key"] != reveal or opening["ack"].get("sourceId") != "561902"
                or opening["ack"].get("sourceName") != "NPC_Chronos_01" or not any(
                    action["kind"] == "advance" and action["key"] == reveal and action["after"].get("screen") == "none"
                    and self.stock_room_scope(action["before"]) == scope for action in self.history)):
            return False
        expected = dict(kind="objective", key="ChronosRevealFollowUp", mode="chronosHit",
                        required="true", id="561902", sourceName="NPC_Chronos_01", handler="DoChronosOnHitConversation",
                        actorSeat=world.get("primarySeat"), actorId=world.get("primaryActor"))
        return (all(offer.get(key) == value for key, value in expected.items())
                and expected["actorSeat"] in SEATS and expected["actorId"] == snapshot.actors[int(expected["actorSeat"]) - 1]
                and TOKEN.fullmatch(offer.get("weapon") or "") and offer["weapon"] not in {"none", "unknown"}
                and self.stock_room_scope(fact) == scope and fact.get("value") == "ready"
                and fact.get("armed") == fact.get("textEligible") == "true"
                and fact.get("sourceId") == offer.get("sourceId") == expected["id"]
                and all(fact.get(key) == offer.get(key) for key in
                        ("id", "sourceName", "handler", "actorSeat", "actorId", "weapon", "required",
                         "chronosHitRetryFor", "chronosHitNavigation", "attackRange", "stockWeaponRange"))
                and self.chronos_hit_range(offer))

    @staticmethod
    def chronos_hit_range(record, *, require_near=False):
        if record.get("chronosHitNavigation") is None:
            return not {"attackRange", "stockWeaponRange", "chronosHitRetryFor"} & record.keys()
        staff = record.get("weapon") == "WeaponStaffSwing"
        attack_range = 400 if staff else 140
        distance = number(record.get("attackDistance" if require_near else "distance"))
        return (record.get("chronosHitNavigation") == "stock_primary" and record.get("attackRange") == str(attack_range)
                and record.get("stockWeaponRange") == ("430" if staff else None)
                and distance is not None and (not require_near or distance <= attack_range))

    def unstruck_chronos_followup(self, queue):
        if not queue or not self.pending or not self.blocked_action or self.pending_use_observed:
            return None
        intent, source = self.pending
        offer, ack = self.blocked_action["offer"], self.blocked_action["ack"]
        terminal = self.blocked_snapshot
        if (offer.get("purpose") != "chronosRevealFollowUp"
                or {"chronosHitRetryFor", "chronosHitNavigation"} & offer.keys()
                or not self.chronos_followup_source(source, offer) or terminal.identity != source.identity
                or terminal.members != source.members or terminal.boot != source.boot
                or not self.required_dialogue_ready(terminal, source.world, source.actors, offer["key"])
                or (ack.get("state"), ack.get("reason"), ack.get("retryable"))
                != ("failed", "stock_chronos_hit_unconfirmed", "false")
                or any(ack.get(field) != "false" for field in ("pressed", "attacked", "hitObserved"))
                or ack.get("attackSamples") != "0" or ack.get("dispatched") not in {None, "false"}
                or any(ack.get(field) != offer[field] for field in ("sourceId", "sourceName", "actorSeat", "actorId", "weapon", "purpose"))
                or {"handlerObserved", "sourceWeapon"} & ack.keys()):
            return None
        return {"chronosHit": True, "request": intent["request"], "offer": offer, "ack": ack, "before": source.world,
                "actors": source.actors, "identity": source.identity, "boot": source.boot, "members": source.members}

    def chronos_hit_reoffer(self, snapshot, recovery):
        offer = recovery["offer"]
        if (snapshot.identity != recovery["identity"] or snapshot.boot != recovery["boot"]
                or snapshot.members != recovery["members"] or snapshot.acks.get(recovery["request"]) != recovery["ack"]
                or not self.required_dialogue_ready(snapshot, recovery["before"], recovery["actors"], offer["key"])):
            return None
        matches = [row["token"] for row in snapshot.offers
                   if row["token"] not in self.cancelled_tokens and row["token"] != offer["token"]
                   and row.get("chronosHitRetryFor") == recovery["request"] and self.chronos_followup_source(snapshot, row)
                   and all(row.get(field) == offer[field] for field in
                           ("purpose", "sourceId", "sourceName", "handler", "actorSeat", "actorId", "weapon"))]
        return matches[0] if len(matches) == 1 else None

    def failed_chronos_hit_for_live_dialogue(self, queue):
        if not queue or not self.pending or not self.blocked_action or not self.pending_use_observed:
            return None
        intent, _ = self.pending
        failure = self.blocked_action
        offer, ack = failure["offer"], failure["ack"]
        root = offer.get("chronosHitRetryFor")
        if (offer.get("purpose") == "chronosRevealFollowUp" and root
                and root == intent.get("requiredUseRetryFor") == ack.get("chronosHitRetryFor")
                and any(item.get("chronosHit") and item["request"] == root for item in self.required_use_recoveries)
                and (ack.get("state"), ack.get("reason"), ack.get("retryable"))
                == ("failed", "stock_chronos_hit_target_unavailable", "false")
                and ack.get("pressed") == ack.get("attacked") == "true"
                and ack.get("hitObserved") == "false" and number(ack.get("attackSamples"))
                and self.chronos_hit_range(ack, require_near=True)
                and all(ack.get(field) == offer.get(field) for field in
                        ("purpose", "sourceId", "sourceName", "actorSeat", "actorId", "weapon",
                         "chronosHitNavigation", "attackRange", "stockWeaponRange"))
                and not {"handlerObserved", "sourceWeapon"} & ack.keys()):
            return failure
        return None

    def chronos_dialogue_only_live(self, snapshot, subject):
        world = snapshot.world
        fact = snapshot.stock_fact("chronosRevealFollowUp", "ChronosRevealFollowUp")
        fields = ("request", "chronosHitRetryFor", "id", "sourceId", "sourceName", "handler",
                  "actorSeat", "actorId", "weapon", "dialogue", "attacked", "attackSamples", "hitObserved", "openingMode")
        return (snapshot.stock_room_ready()
                and self.stock_room_scope(world) == self.stock_room_scope(fact) == self.stock_room_scope(subject)
                and fact.get("value") == "dialogue" and fact.get("screen") == "Dialog"
                and fact.get("waiter") == "NarrativeLineNextInput" and fact.get("line") == world.get("line")
                and all(fact.get(field) == subject[field] for field in fields)
                and world.get("encounter") == "Story_Chronos_01" and world.get("required") == "1"
                and world.get("primarySeat") == subject["actorSeat"] and world.get("primaryActor") == subject["actorId"]
                and world.get("inputAllowed") == "false" and self.required_dialogue_waiter(snapshot, subject))

    def observe_chronos_dialogue_only(self, current, queue):
        failure = self.failed_chronos_hit_for_live_dialogue(queue)
        if not failure:
            return
        intent, source = self.pending
        offer, ack = failure["offer"], failure["ack"]
        fact = current.stock_fact("chronosRevealFollowUp", "ChronosRevealFollowUp")
        expected = {field: offer[field] for field in
                    ("chronosHitRetryFor", "id", "sourceId", "sourceName", "handler", "actorSeat", "actorId", "weapon")}
        expected.update(request=intent["request"], dialogue=offer["key"], openingMode="dialogue_only",
                        attacked="true", attackSamples=ack["attackSamples"], hitObserved="false")
        if (current.acks.get(intent["request"]) == ack and current.identity == source.identity and current.boot == source.boot
                and current.members == source.members and current.bindings == source.actors
                and self.stock_room_scope(current.world) == self.stock_room_scope(source.world)
                and all(fact.get(field) == value for field, value in expected.items())
                and current.has_recorded_text(offer["key"]) and self.chronos_dialogue_only_live(current, fact)):
            self.chronos_dialogues.append({"request": intent["request"], "token": intent["token"], "key": offer["key"],
                                          "id": offer["id"], "before": source.world, "dialogueProof": fact,
                                          "failedReceipt": ack})
            self.cancelled_tokens.add(intent["token"])
            self.pending = None
            self.blocked_action = None
            self.blocked_snapshot = None

    def check_chronos_followup_hit(self, before, current, offer, ack):
        source_weapon = ack.get("sourceWeapon", "")
        equipped = offer["weapon"]
        weapon_matches = (source_weapon == equipped or ack.get("linkedWeapon") == "true"
                          and ack.get("sourceWeaponBase") == equipped and TOKEN.fullmatch(source_weapon)
                          and source_weapon not in {"none", "unknown"})
        require(ack.get("reason") == "stock_chronos_follow_up_observed" and ack.get("purpose") == offer["purpose"]
                and ack.get("attacked") == ack.get("pressed") == "true"
                and bool(number(ack.get("attackSamples"))) and ack.get("hitObserved") == "true"
                and ack.get("handlerObserved") == offer["handler"]
                and ack.get("sourceId") == offer["id"] and ack.get("sourceName") == offer["sourceName"]
                and all(ack.get(key) == offer[key] for key in ("actorSeat", "actorId", "weapon"))
                and (not offer.get("chronosHitNavigation") or ack.get("distance") == ack.get("attackDistance"))
                and weapon_matches
                and ack.get("dialogue") == offer["key"] and ack.get("screen") == "Dialog"
                and ack.get("waiter") == "NarrativeLineNextInput",
                "Chronos hit receipt lacks the original native weapon, callback or dialogue")
        world = current.world
        return (self.stock_room_scope(world) == self.stock_room_scope(before.world)
                and current.stock_room_ready() and current.bindings == before.actors and current.members == before.members
                and world.get("required") == "1" and world.get("primarySeat") == offer["actorSeat"]
                and world.get("primaryActor") == offer["actorId"] and self.required_dialogue_waiter(current, ack))

    def chronos_followup_exited(self, snapshot, opening):
        fact = snapshot.stock_fact("chronosRevealFollowUp", "ChronosRevealFollowUp")
        source = self.required_dialogue_subject(opening)
        return (self.stock_room_scope(fact) == self.stock_room_scope(snapshot.world)
                and fact.get("value") == "exited" and fact.get("exitObserved") == fact.get("requiredCleared") == "true"
                and fact.get("exitHandler") == "ChronosExit" and fact.get("request") == opening["request"]
                and fact.get("chronosHitRetryFor") == source.get("chronosHitRetryFor")
                and fact.get("openingMode") == source.get("openingMode")
                and fact.get("id") == fact.get("sourceId") == source["sourceId"] and fact.get("sourceName") == source["sourceName"]
                and fact.get("weapon") == source["weapon"]
                and fact.get("handler") == source.get("handlerObserved", source.get("handler"))
                and (fact.get("actorSeat"), fact.get("actorId")) == (source["actorSeat"], source["actorId"])
                and (snapshot.world.get("primarySeat"), snapshot.world.get("primaryActor")) == (source["actorSeat"], source["actorId"]))

    @staticmethod
    def required_dialogue_waiter(snapshot, source):
        world = snapshot.world
        return (snapshot.phase == "presentation" and world.get("screen") == "Dialog"
                and world.get("dialogue") == source["dialogue"] and world.get("waiter") == "NarrativeLineNextInput"
                and world.get("dialogueSourceId") == source["sourceId"]
                and world.get("dialogueSourceName") == source["sourceName"] and bool(number(world.get("line"))))

    def check_required_dialogue_opening(self, before, current, offer, ack):
        direct = offer.get("npcNavigation") == "stock_use"
        require(offer.get("npcNavigationRevision") == "1" and self.required_dialogue_offer(offer)
                and self.required_dialogue_navigation(offer)
                and ack.get("reason") == "stock_npc_dialogue_observed"
                and ack.get("pressed") == ("false" if direct else "true") and ack.get("dispatched") == "true"
                and all(ack.get(field) == offer.get(field) for field in
                        ("requiredUseRetryFor", "requiredUseRoot", "npcNavigation", "npcRecovery"))
                and (not direct or (self.required_dialogue_direct_range(ack)
                                    and all(ack[field] == offer.get(field) for field in ("directRange", "stockRange"))))
                and ack.get("sourceId") == offer["id"] and ack.get("sourceName") == offer["object"]
                and ack.get("handlerObserved") == "UseNPC" and ack.get("screen") == "Dialog"
                and ack.get("waiter") == "NarrativeLineNextInput" and ack.get("dialogue") == offer["key"],
                "Required dialogue receipt lacks the original native NPC callback and waiter")
        return (self.stock_room_scope(current.world) == self.stock_room_scope(before.world)
                and current.stock_room_ready() and current.bindings == before.actors and current.members == before.members
                and (not offer.get("npcRecovery") or all(current.world.get(field) == before.world.get(field)
                                                        for field in ("primarySeat", "primaryActor")))
                and self.required_dialogue_waiter(current, ack))

    def check_required_dialogue_line(self, before, current, offer, ack, opened):
        waiter = "NarrativeLineNextInput"
        source, world = before.world, current.world
        require(self.required_dialogue_waiter(before, opened) and opened["dialogue"] == offer["key"]
                and offer.get("mode") == "notify" and offer.get("event") == waiter
                and ack.get("reason") == "stock_dialogue_advanced",
                "Required dialogue advance lacks its original stock line and waiter")
        if (self.stock_room_scope(world) != self.stock_room_scope(source) or not current.stock_room_ready()
                or not before.bindings or current.bindings != before.bindings or current.members != before.members):
            return False
        dialogue_only = opened.get("openingMode") == "dialogue_only"
        if (dialogue_only or opened.get("npcRecovery") or opened.get("reason") == "stock_chronos_follow_up_observed") and any(
                world.get(field) != source.get(field) for field in ("primarySeat", "primaryActor")):
            return False
        return (self.required_dialogue_waiter(current, opened) and int(world["line"]) > int(source["line"])
                and (not dialogue_only or self.chronos_dialogue_only_live(current, opened))
                or world.get("screen") == "none" and world.get("waiter") in {None, "none"}
                and current.has_recorded_text(offer["key"]))

    def failed_required_use(self):
        if not self.pending or not self.blocked_action or self.pending_use_observed:
            return None
        intent, source = self.pending
        failure, terminal = self.blocked_action, self.blocked_snapshot
        offer, ack = failure["offer"], failure["ack"]
        if (intent.get("requiredUseRetryFor") or offer.get("kind") != "interact" or offer.get("mode") != "use"
                or offer.get("required") != "true" or offer.get("handler") not in SURVIVOR_USE_HANDLERS
                or not number(offer.get("id")) or offer.get("object") != offer.get("key") or not free_stock_use(offer)
                or source.phase != "active" or source.world.get("screen") != "none"
                or source.world.get("inputAllowed") != "true" or not number(source.world.get("required"))
                or not source.stock_room_ready() or not terminal.stock_room_ready()
                or ack.get("request") != intent["request"] or ack["state"] != "rejected"
                or ack.get("reason") != "action_scope_changed" or ack.get("pressed") != "false"
                or ack.get("retryable") != "false"):
            return None
        typed = {"dispatched": "false", "neutralized": "true", "interrupted": "true", "quotedId": offer["id"],
                 "quotedGeneration": intent["generation"], "quotedHandler": offer["handler"],
                 "blockedReason": "stock_presentation_wait_expired"}
        if ack.keys() & typed.keys():
            if any(ack.get(key) != value for key, value in typed.items()):
                return None
        elif terminal.phase != "presentation" or terminal.world.get("inputAllowed") != "false" or number(ack.get("step")) is None:
            return None
        if self.stock_room_scope(source.world) != self.stock_room_scope(terminal.world):
            return None
        if (any(terminal.world.get(field) != source.world.get(field)
                for field in ("primarySeat", "primaryActor", "heroDead", "handlingDeath", "primaryDown", "required"))
                or any(source.world.get(field) != "false" for field in ("heroDead", "handlingDeath", "primaryDown"))
                or terminal.world.get("pickupId") == offer["id"]):
            return None
        roster = self.required_use_roster(source, offer)
        balances = self.required_use_balances(source, offer)
        if (not roster or self.required_use_roster(terminal, offer) != roster
                or self.required_use_balances(terminal, offer) != balances
                or any(value is not None and number(value) is None for value in balances.values())
                or any(self.stock_room_scope(prior["before"]) == self.stock_room_scope(source.world)
                       and prior["offer"]["id"] == offer["id"] for prior in self.required_use_recoveries)):
            return None
        return {"request": intent["request"], "offer": offer, "ack": ack, "before": source.world,
                "actors": roster, "balances": balances}

    @staticmethod
    def god_boon_pickup(offer):
        return (offer.get("purpose") == "godBoonPickup" and offer.get("godLoot") == "true"
                and offer.get("kind") == "interact" and offer.get("mode") == "use"
                and offer.get("handler") == "UseLoot" and offer.get("required") == "true"
                and offer.get("key") == offer.get("object") and bool(number(offer.get("id")))
                and free_stock_use(offer) and 0 < (number(offer.get("useApproachRange")) or 0) <= 120)

    def god_boon_opened_here(self, snapshot):
        return self.opened_loot_here(snapshot, "godBoonPickup")

    def opened_loot_here(self, snapshot, purpose):
        return next((pickup for pickup in reversed(self.presentations)
                     if pickup["ack"].get("purpose") == purpose
                     and self.stock_room_scope(pickup["before"]) == self.stock_room_scope(snapshot.world)), None)

    def god_boon_choice(self, snapshot, offer, pickup):
        world = snapshot.world
        roster = snapshot.bindings or self.primary_room_roster(snapshot, presentation=True)
        return (snapshot.phase == "presentation" and snapshot.stock_room_ready() and roster == pickup["actors"]
                and world.get("screen") == "UpgradeChoice" and world.get("pickupId") == pickup["sourceId"]
                and world.get("pickupName") == pickup["sourceName"]
                and world.get("pickupWaiter") == offer.get("event") == "ScreenInputUpgradeChoice"
                and offer.get("source") == pickup["sourceName"] and (number(offer.get("id")) or 0) > 0
                and offer.get("mode") == "notify" and offer.get("handler") == "HandleUpgradeChoiceSelection")

    @staticmethod
    def chaos_trial_pickup(offer):
        return (offer.get("purpose") == "chaosTrialPickup" and offer.get("trialLoot") == "true"
                and "godLoot" not in offer and offer.get("key") == offer.get("object") == "TrialUpgrade"
                and offer.get("kind") == "interact" and offer.get("mode") == "use"
                and offer.get("handler") == "UseLoot" and offer.get("required") == "true"
                and bool(number(offer.get("id"))) and free_stock_use(offer)
                and (offer.get("lootNavigation") == "stock_use"
                     or 0 < (number(offer.get("useApproachRange")) or 0) <= 120))

    @staticmethod
    def stock_loot_range(record, *, require_near=True):
        distance = number(record.get("distance"))
        return (record.get("stockRange") == "180" and record.get("stockOffsetY") == "-40"
                and distance is not None and (not require_near or distance <= 180))

    def chaos_trial_navigation(self, snapshot, offer):
        navigation = offer.get("lootNavigation")
        root, retry = offer.get("requiredUseRoot"), offer.get("requiredLootRetry")
        if navigation is None:
            return root is None
        world = snapshot.world
        return (navigation == "stock_use" and (root is None and retry is None or bool(root and retry and root != retry))
                and self.stock_loot_range(offer, require_near=bool(root))
                and self.stock_use_interactor(snapshot, offer)
                and offer.get("lootOwnerSeat") == world.get("primarySeat")
                and offer.get("lootOwnerActor") == world.get("primaryActor")
                and world.get("primaryDown") == world.get("heroDead") == world.get("handlingDeath") == "false")

    @staticmethod
    def stock_use_interactor(snapshot, offer):
        seat, actor = offer.get("useSeat"), offer.get("useActor")
        slot = snapshot.slots.get(seat, {})
        hero = snapshot.heroes.get(actor, {})
        return (bool(number(actor)) and seat in SEATS and bool(snapshot.members)
                and slot.get("actor") == actor and slot.get("inputBound") == slot.get("eligible") == "true"
                and hero.get("seat") == seat and hero.get("alive") == "true"
                and bool(re.fullmatch(r"(?:[1-9][0-9]*(?:\.[0-9]+)?|0\.[0-9]*[1-9][0-9]*)/\S+", hero.get("hp", ""))))

    def chaos_trial_choice(self, snapshot, offer):
        world = snapshot.world
        source = offer.get("sourceId")
        pickup = next((row for row in reversed(self.presentations) if row["sourceName"] == "TrialUpgrade"
                       and row["sourceId"] == source
                       and self.stock_room_scope(row["before"]) == self.stock_room_scope(world)), None)
        return (pickup is not None and offer.get("purpose") == "chaosTrialPick"
                and offer.get("kind") == "boon" and offer.get("trialLoot") == "true" and bool(number(source))
                and offer.get("menuInstance") == world.get("menuInstance") and bool(number(offer.get("menuInstance")))
                and world.get("menuReady") == "true" and bool(number(world.get("required")))
                and re.fullmatch(r"Chaos\w+Curse", offer.get("curseTrait") or "") is not None
                and re.fullmatch(r"Chaos\w+Blessing", offer.get("blessingTrait") or "") is not None
                and offer.get("key") == offer["blessingTrait"] and self.god_boon_choice(snapshot, offer, pickup)
                and not self.chaos_trial_selected_here(snapshot))

    def chaos_trial_selected_here(self, snapshot):
        return any(row["ack"].get("reason") == "stock_chaos_trial_selected"
                   and self.stock_room_scope(row["before"]) == self.stock_room_scope(snapshot.world)
                   for row in self.history)

    def check_chaos_trial_selection(self, before, current, offer, ack):
        require(self.chaos_trial_choice(before, offer), "Chaos choice has no original stock TrialUpgrade button")
        expected = dict(reason="stock_chaos_trial_selected", purpose="chaosTrialPick", trialLoot="true",
                        sourceName="TrialUpgrade", handlerObserved=offer["handler"], buttonId=offer["id"],
                        screen="UpgradeChoice", waiter=offer["event"], screenClosed="true", requiredCleared="true",
                        handlerReturned="true", itemRemoved="true", pressed="false", dispatched="true",
                        traitAcquired="true", traitOwnerActor=before.world.get("primaryActor"),
                        traitOwnerSeat=before.world.get("primarySeat"))
        expected.update({key: offer[key] for key in ("sourceId", "menuInstance", "curseTrait", "blessingTrait")})
        trait_id = ack.get("traitId", "")
        require(all(ack.get(key) == value for key, value in expected.items())
                and trait_id not in {"none", "unknown"} and bool(TOKEN.fullmatch(trait_id)),
                "Chaos choice lacks the native button, new curse instance and original owner")
        world = current.world
        return (self.stock_room_scope(before.world) == self.stock_room_scope(world) and current.stock_room_ready()
                and before.identity == current.identity and before.members == current.members
                and all(world.get(field) == before.world.get(field) for field in ("primarySeat", "primaryActor"))
                and self.required_use_roster(current, offer) == self.required_use_roster(before, offer)
                and world.get("screen") == "none" and world.get("pickupId") != offer["sourceId"]
                and number(world.get("required")) == int(before.world["required"]) - 1)

    def unclaimed_required_loot(self, current, queue=None):
        subject = self.unconfirmed_pickup_subject()
        if not subject:
            return None
        intent, source = self.pending
        offer, ack = self.blocked_action["offer"], self.blocked_action["ack"]
        marker = current.stock_fact("requiredLootRetry", intent["request"])
        god_boon = marker.get("purpose") == "godBoonPickup"
        chaos_trial = marker.get("purpose") == "chaosTrialPickup"
        typed_loot = god_boon or chaos_trial
        if (intent.get("requiredUseRetryFor") or ack.get("reason") != "stock_pickup_source_unconfirmed"
                or (subject[1] != "StackUpgrade" and not typed_loot)
                or (god_boon and (subject[1] == "StackUpgrade" or not queue))
                or (chaos_trial and (subject[1] != "TrialUpgrade" or not queue))
                or offer.get("required") != "true" or not free_stock_use(offer)
                or (not chaos_trial and ("cost" in offer or "zeroCosts" in offer)) or ack.get("focus") != subject[0]
                or (number(ack.get("distance")) or 0) < 500
                or any(field in ack for field in ("handlerObserved", "sourceId", "sourceName"))
                or source.phase != "active" or not source.actors or not source.stock_room_ready()
                or (not chaos_trial and (source.map != "F_PreBoss01" or source.world.get("encounter") != "Shop"))
                or source.world.get("encounterState") != "complete" or not number(source.world.get("required"))
                or any(source.world.get(field) != "false" for field in ("dream", "hub", "heroDead", "handlingDeath", "primaryDown"))
                or current.identity != source.identity or current.members != source.members
                or current.actors != source.actors or current.world.get("hostiles") != "0"
                or any(current.world.get(field) != source.world.get(field) for field in ("encounter", "encounterState"))
                or self.stock_room_scope(current.world) != self.stock_room_scope(source.world)
                or any(self.stock_room_scope(prior["before"]) == self.stock_room_scope(source.world)
                       and prior["offer"]["id"] == subject[0] for prior in self.required_use_recoveries)):
            return None
        expected = dict(value="stock_unclaimed", id=subject[0], sourceName=subject[1], handler="UseLoot",
                        required="true", free="true", purchased="false", useable="true")
        balances = self.required_use_balances(source, offer, ("Money",))
        if typed_loot:
            terminal = self.blocked_snapshot
            expected.update(boonOpened="false", nativeFocus="-1", goldConversionEligible="true", money=balances["Money"])
            expected["trialLoot" if chaos_trial else "godLoot"] = "true"
            if (ack.get("nativeFocus") != "-1" or ack.get("dispatched") not in {None, "false"}
                    or not free_stock_use(marker)
                    or terminal.phase != "active" or not terminal.stock_room_ready()
                    or terminal.world.get("screen") != "none" or terminal.world.get("pickupId") == subject[0]
                    or self.stock_room_scope(terminal.world) != self.stock_room_scope(source.world)
                    or terminal.actors != source.actors or terminal.world.get("required") != source.world["required"]
                    or self.required_use_balances(terminal, offer, balances) != balances):
                return None
            if chaos_trial and ("godLoot" in marker or terminal.members != source.members
                               or terminal.identity != source.identity or terminal.boot != source.boot
                               or any(row["sourceId"] == subject[0]
                                      and self.stock_room_scope(row["before"]) == self.stock_room_scope(source.world)
                                      for row in self.presentations)):
                return None
        if (any(marker.get(key) != value for key, value in expected.items())
                or self.stock_room_scope(marker) != self.stock_room_scope(current.world)
                or number(balances["Money"]) is None):
            return None
        return {"request": intent["request"], "offer": offer, "ack": ack, "before": source.world,
                "actors": source.actors, "balances": balances, "unclaimedProof": marker,
                **({"godBoon": True} if god_boon else {}), **({"chaosTrial": True} if chaos_trial else {})}

    def failed_chaos_trial_approach(self, queue):
        if not queue or not self.pending or not self.blocked_action or self.pending_use_observed:
            return None
        intent, source = self.pending
        offer, ack = self.blocked_action["offer"], self.blocked_action["ack"]
        root = intent.get("requiredUseRetryFor")
        if (not root or intent.get("requiredUseRoot") or not self.chaos_trial_pickup(offer)
                or offer.get("lootNavigation") is not None
                or offer.get("requiredLootRetry") != root or not source.identity or not source.members or not source.actors
                or not number(source.world.get("required")) or ack.get("request") != intent["request"]
                or ack.get("state") != "failed" or ack.get("reason") != "stock_target_unreachable"
                or ack.get("pressed") != "false" or ack.get("retryable") != "false"
                or ack.get("dispatched") not in {None, "false"} or ack.get("focus") != offer["id"]
                or ack.get("nativeFocus") != "-1" or ack.get("requiredLootRetry") != root
                or ack.get("purpose") != "chaosTrialPickup" or ack.get("trialLoot") != "true"):
            return None
        prior = next((row for row in self.required_use_recoveries
                      if row["request"] == root and row.get("chaosTrial") and not row.get("requiredUseRoot")), None)
        terminal = self.blocked_snapshot
        if (not prior or self.required_use_token(source, prior) != intent["token"]
                or terminal.identity != source.identity or terminal.boot != source.boot or terminal.members != source.members
                or terminal.actors != source.actors or not terminal.stock_room_ready() or terminal.phase != "active"
                or self.stock_room_scope(terminal.world) != self.stock_room_scope(source.world)
                or terminal.world.get("screen") != "none" or terminal.world.get("pickupId") == offer["id"]
                or terminal.world.get("inputAllowed") != "true" or terminal.world.get("hostiles") != "0"
                or any(terminal.world.get(field) != source.world.get(field) for field in
                       ("encounter", "encounterState", "required", "primarySeat", "primaryActor"))
                or self.required_use_balances(terminal, offer, prior["balances"]) != prior["balances"]):
            return None
        return {"request": intent["request"], "offer": offer, "ack": ack, "before": source.world,
                "actors": source.actors, "balances": prior["balances"], "chaosTrial": True,
                "requiredUseRoot": root, "rootAck": prior["ack"], "members": source.members, "identity": source.identity}

    def chaos_trial_reoffer(self, snapshot, recovery):
        request, root = recovery["request"], recovery["requiredUseRoot"]
        original = recovery["offer"]
        marker = snapshot.stock_fact("requiredLootRetry", request)
        expected = dict(value="stock_unclaimed", id=original["id"], sourceName=original["object"], handler="UseLoot",
                        required="true", free="true", purchased="false", useable="true", boonOpened="false",
                        goldConversionEligible="true", purpose="chaosTrialPickup", trialLoot="true", nativeFocus="-1",
                        money=recovery["balances"]["Money"], requiredUseRoot=root, lootNavigation="stock_use")
        if (snapshot.members != recovery["members"] or snapshot.identity != recovery["identity"]
                or snapshot.acks.get(root) != recovery["rootAck"] or snapshot.acks.get(request) != recovery["ack"]
                or snapshot.world.get("encounter") != recovery["before"].get("encounter")
                or snapshot.world.get("encounterState") != "complete" or snapshot.world.get("hostiles") != "0"
                or self.stock_room_scope(marker) != self.stock_room_scope(snapshot.world)
                or not free_stock_use(marker) or "godLoot" in marker
                or any(marker.get(field) != value for field, value in expected.items())):
            return None
        matches = [row["token"] for row in snapshot.offers if self.chaos_trial_pickup(row)
                   and self.chaos_trial_navigation(snapshot, row)
                   and row["token"] not in self.cancelled_tokens and row["token"] != original["token"]
                   and row.get("id") == original["id"] and row.get("requiredLootRetry") == request
                   and row.get("requiredUseRoot") == root and row.get("lootNavigation") == "stock_use"]
        return matches[0] if len(matches) == 1 else None

    @staticmethod
    def max_health_offer(offer):
        return (offer.get("kind") == "interact" and offer.get("mode") == "use"
                and offer.get("key") == offer.get("object") and offer.get("key") in MAX_HEALTH_DROPS
                and offer.get("handler") == "UseConsumableItem" and offer.get("required") == "true"
                and number(offer.get("id")) and free_stock_use(offer))

    @staticmethod
    def free_required_spell(offer):
        return (offer.get("kind") == "interact" and offer.get("mode") == "use"
                and offer.get("key") == offer.get("object") == "SpellDrop"
                and offer.get("purpose") == "seleneSpell" and offer.get("handler") == "OpenSpellScreen"
                and offer.get("required") == "true" and number(offer.get("id")) and free_stock_use(offer))

    @staticmethod
    def primary_max_hp(snapshot):
        hp = snapshot.heroes.get(snapshot.world.get("primaryActor"), {}).get("hp", "")
        return hp.partition("/")[2]

    def stock_max_health_source(self, snapshot, offer):
        world = snapshot.world
        recovery = offer.get("healthRecovery")
        return (self.max_health_offer(offer) and offer.get("purpose") == "maxHealthPickup"
                and offer.get("lootNavigation") == "stock_use" and "requiredUseRoot" not in offer
                and (recovery == "unpressed_approach" if offer.get("requiredLootRetry") else recovery is None)
                and self.stock_loot_range(offer, require_near=False) and self.stock_use_interactor(snapshot, offer)
                and offer.get("healthSeat") == world.get("primarySeat") and offer.get("healthActor") == world.get("primaryActor")
                and snapshot.stock_room_ready() and snapshot.phase == "active" and self.required_use_roster(snapshot, offer)
                and world.get("screen") == "none" and world.get("inputAllowed") == "true"
                and world.get("encounterState") == "complete" and world.get("hostiles") == "0"
                and number(world.get("required")) and number(self.primary_max_hp(snapshot))
                and all(world.get(field) == "false" for field in ("hub", "dream", "heroDead", "handlingDeath", "primaryDown")))

    def stock_health_received_here(self, snapshot):
        scope = self.stock_room_scope(snapshot.world)
        return any(action["ack"].get("reason") == "stock_max_health_pickup_observed"
                   and action["ack"].get("lootNavigation") == "stock_use"
                   and self.stock_room_scope(action["before"]) == scope for action in self.history)

    def unclaimed_required_reward(self, current, queue):
        if not queue or not self.pending or not self.blocked_action:
            return None
        intent, source = self.pending
        offer, ack = self.blocked_action["offer"], self.blocked_action["ack"]
        heart, selene = self.max_health_offer(offer), self.free_required_spell(offer)
        reason = "stock_spell_source_unconfirmed" if selene else "stock_use_unconfirmed"
        unpressed = (heart and offer.get("purpose") == "maxHealthPickup"
                     and offer.get("lootNavigation") is None and ack.get("reason") == "stock_target_unreachable"
                     and ack.get("pressed") == "false" and ack.get("retryable") == "false"
                     and ack.get("dispatched") in {None, "false"} and not self.pending_use_observed)
        pressed = ack.get("reason") == reason and ack.get("pressed") == "true" and ack.get("focus") == offer.get("id")
        if (intent.get("requiredUseRetryFor") or not (heart or selene)
                or (heart and offer.get("lootNavigation") == "stock_use")
                or ack.get("state") != "failed" or not (pressed or unpressed)
                or ack.get("nativeFocus") == offer["id"] or ack.get("nativeFocus") is None
                or any(field in ack for field in ("handlerObserved", "sourceId", "sourceName"))
                or any(self.stock_room_scope(prior["before"]) == self.stock_room_scope(source.world)
                       and prior["offer"]["id"] == offer["id"] for prior in self.required_use_recoveries)):
            return None
        world = source.world
        scope = self.stock_room_scope(world)
        if (not source.actors or not number(world.get("required"))
                or (selene and (scope, offer["id"]) in self.spell_sources)
                or any(world.get(field) != "false" for field in ("dream", "hub", "heroDead", "handlingDeath", "primaryDown"))):
            return None
        max_hp = self.primary_max_hp(source) if heart else None
        balances = self.required_use_balances(source, offer, ("Money",))
        if (heart and not number(max_hp)) or number(balances["Money"]) is None:
            return None
        for snapshot in (source, self.blocked_snapshot, current):
            if (snapshot.phase != "active" or not snapshot.stock_room_ready() or snapshot.world.get("screen") != "none"
                    or self.stock_room_scope(snapshot.world) != scope or snapshot.actors != source.actors
                    or snapshot.world.get("encounterState") != "complete" or snapshot.world.get("hostiles") != "0"
                    or any(snapshot.world.get(field) != world.get(field) for field in
                           ("primarySeat", "primaryActor", "required", "encounter", "heroDead", "handlingDeath", "primaryDown"))
                    or (heart and self.primary_max_hp(snapshot) != max_hp)
                    or (selene and snapshot.world.get("pickupId") == offer["id"])
                    or (unpressed and (snapshot.identity != source.identity or snapshot.members != source.members
                                       or snapshot.boot != source.boot or snapshot.world.get("inputAllowed") != "true"))
                    or self.required_use_balances(snapshot, offer, balances) != balances):
                return None
        marker = current.stock_fact("requiredLootRetry", intent["request"])
        expected = dict(value="stock_unclaimed", id=offer["id"], sourceName=offer["object"], handler=offer["handler"],
                        required="true", free="true", purchased="false", useable="true", money=balances["Money"])
        if heart:
            expected.update(healthActor=world["primaryActor"], maxHp=max_hp)
        else:
            expected["spellOpened"] = "false"
        if unpressed:
            expected.update(healthRecovery="unpressed_approach", lootNavigation="stock_use", cost=offer.get("cost"),
                            healthSeat=world["primarySeat"])
        if (any(marker.get(key) != value for key, value in expected.items())
                or not free_stock_use(marker) or self.stock_room_scope(marker) != scope):
            return None
        stock = {"maxHp": max_hp} if heart else {"seleneOpen": True}
        if unpressed:
            stock.update(healthRecovery="unpressed_approach", identity=source.identity, members=source.members)
        return {"request": intent["request"], "offer": offer, "ack": ack, "before": world, "actors": source.actors,
                "balances": balances, "unclaimedProof": marker, **stock}

    def check_max_health_pickup(self, before, current, offer, ack):
        max_hp = self.primary_max_hp(before)
        increased = number(ack.get("maxHpAfter"))
        money = before.stock_fact("resource", "Money").get("value")
        roster = self.required_use_roster(before, offer)
        direct = offer.get("lootNavigation") == "stock_use"
        input_observed = (self.stock_max_health_source(before, offer)
                          and ack.get("pressed") == "false" and ack.get("dispatched") == "true"
                          and number(ack.get("addMaxHealth"))
                          if direct else ack.get("pressed") == "true")
        require(self.max_health_offer(offer) and offer.get("purpose") == "maxHealthPickup"
                and ack.get("reason") == "stock_max_health_pickup_observed"
                and roster and number(before.world.get("required"))
                and input_observed and ack.get("sourceId") == offer["id"]
                and ack.get("sourceName") == offer["object"] and ack.get("handlerObserved") == offer["handler"]
                and ack.get("healthActor") == before.world.get("primaryActor") and ack.get("maxHpBefore") == max_hp
                and number(max_hp) and increased and increased > int(max_hp)
                and number(money) is not None and ack.get("moneyBefore") == ack.get("moneyAfter") == money
                and ack.get("itemRemoved") == ack.get("requiredCleared") == "true",
                "Max health receipt lacks the original item's removal and exact native maximum-health increase")
        return (self.stock_room_scope(current.world) == self.stock_room_scope(before.world)
                and current.stock_room_ready() and self.required_use_roster(current, offer) == roster
                and current.world.get("primaryActor") == ack["healthActor"]
                and number(current.world.get("required")) == int(before.world["required"]) - 1
                and self.primary_max_hp(current) == ack["maxHpAfter"]
                and current.stock_fact("resource", "Money").get("value") == money
                and not any(row.get("id") == offer["id"] for row in current.offers))

    def survivor_reward_roster(self, snapshot, offer, source):
        world = snapshot.world
        if (not snapshot.night or not number(world.get("instance"))
                or self.stock_room_scope(world) != self.stock_room_scope(source)
                or any(world.get(field) != source.get(field) for field in ("primarySeat", "primaryActor", "encounter"))
                or any(world.get(field) != "false" for field in ("dream", "hub", "heroDead", "handlingDeath"))
                or world.get("inputAllowed") != "true" or world.get("hostiles") != "0"
                or world.get("encounterState") != "complete"):
            return []
        return snapshot.survivor_use(offer)

    def failed_survivor_reward(self, queue):
        if not queue or not self.pending or not self.blocked_action or self.pending_use_observed:
            return None
        intent, source = self.pending
        offer, ack = self.blocked_action["offer"], self.blocked_action["ack"]
        if (offer.get("key") != "MetaCurrencyDrop"
                or offer.get("handler") != "UseConsumableItem" or offer.get("zeroCosts") != "Money/0"
                or ack.get("state") != "failed" or ack.get("reason") != "stock_target_unreachable"
                or ack.get("pressed") != "false" or ack.get("dispatched") != "false"
                or any(ack.get(field) != offer.get(field) for field in ("survivorSeat", "survivorActor", "zeroCosts"))
                or not number(source.world.get("required"))):
            return None
        root = intent.get("requiredUseRetryFor")
        if root:
            proof = self.survivor_reward_root(root)
            if (not proof or offer.get("survivorNavigation") != "stock_walk"
                    or ack.get("survivorNavigation") != "stock_walk" or ack.get("requiredUseRetryFor") != root
                    or self.survivor_reward_token(source, proof) != intent["token"]):
                return None
        roster = self.survivor_reward_roster(source, offer, source.world)
        balances = self.required_use_balances(source, offer, ("MetaCurrency",))
        terminal = self.blocked_snapshot
        if (not roster or self.survivor_reward_roster(terminal, offer, source.world) != roster
                or any(number(value) is None for value in balances.values())
                or terminal.world.get("required") != source.world["required"]
                or self.required_use_balances(terminal, offer, balances) != balances):
            return None
        recovery = {"request": intent["request"], "offer": offer, "ack": ack, "before": source.world,
                    "actors": roster, "balances": balances, "survivorReward": True}
        if root:
            recovery["requiredUseRoot"] = root
        return recovery

    def survivor_reward_root(self, request):
        return next((prior for prior in self.required_use_recoveries if prior["request"] == request
                     and prior.get("survivorReward") and "requiredUseRoot" not in prior), None)

    def survivor_reward_token(self, snapshot, recovery):
        old, source = recovery["offer"], recovery["before"]
        if (self.survivor_reward_roster(snapshot, old, source) != recovery["actors"]
                or snapshot.world.get("required") != source["required"]
                or self.required_use_balances(snapshot, old, recovery["balances"]) != recovery["balances"]):
            return None
        root = recovery.get("requiredUseRoot")
        if root:
            proof = self.survivor_reward_root(root)
            if not proof or snapshot.acks.get(root) != proof["ack"]:
                return None
        navigation = "stock_use" if root else "stock_walk"
        grant = old.get("grantAmount") or recovery.get("freshOffer", {}).get("grantAmount")
        matches = [offer["token"] for offer in snapshot.offers if offer["token"] != old["token"]
                   and offer["token"] not in self.cancelled_tokens and offer.get("resource") == "MetaCurrency"
                   and number(offer.get("grantAmount")) and grant in {None, offer["grantAmount"]}
                   and offer.get("requiredUseRetryFor") == recovery["request"]
                   and offer.get("requiredUseRoot") == root and offer.get("survivorNavigation") == navigation
                   and all(offer.get(key) == old.get(key) for key in
                           ("kind", "key", "id", "object", "handler", "mode", "required", "zeroCosts",
                            "survivorSeat", "survivorActor"))
                   and snapshot.survivor_use(offer) == recovery["actors"]]
        return matches[0] if len(matches) == 1 else None

    def required_use_token(self, snapshot, recovery):
        if recovery.get("chronosHit"):
            return self.chronos_hit_reoffer(snapshot, recovery)
        if recovery.get("requiredDialogue"):
            return self.required_dialogue_token(snapshot, recovery)
        if recovery.get("survivorReward"):
            return self.survivor_reward_token(snapshot, recovery)
        offer, source = recovery["offer"], recovery["before"]
        world = snapshot.world
        if (snapshot.phase != "active" or world.get("inputAllowed") != "true" or world.get("screen") != "none"
                or not snapshot.stock_room_ready() or self.stock_room_scope(world) != self.stock_room_scope(source)
                or any(world.get(field) != source.get(field) for field in
                       ("primarySeat", "primaryActor", "heroDead", "handlingDeath", "primaryDown", "required"))
                or self.required_use_roster(snapshot, offer) != recovery["actors"]
                or world.get("pickupId") == offer["id"]
                or self.required_use_balances(snapshot, offer, recovery["balances"]) != recovery["balances"]):
            return None
        unclaimed = recovery.get("unclaimedProof")
        if recovery.get("chaosTrial") and recovery.get("requiredUseRoot"):
            return self.chaos_trial_reoffer(snapshot, recovery)
        if unclaimed and (snapshot.stock_fact("requiredLootRetry", recovery["request"]) != unclaimed
                          or snapshot.actors != recovery["actors"]
                          or world.get("encounterState") != "complete" or world.get("hostiles") != "0"
                          or world.get("encounter") != source.get("encounter")):
            return None
        max_hp = recovery.get("maxHp")
        if max_hp and self.primary_max_hp(snapshot) != max_hp:
            return None
        health_recovery = recovery.get("healthRecovery")
        if health_recovery and (snapshot.identity != recovery["identity"] or snapshot.members != recovery["members"]
                                or snapshot.acks.get(recovery["request"]) != recovery["ack"]):
            return None
        selene = recovery.get("seleneOpen")
        if selene and (self.stock_room_scope(world), offer["id"]) in self.spell_sources:
            return None
        fields = ("kind", "key", "id", "handler", "object", "mode", "required", "resource")
        if not max_hp and not selene and not recovery.get("chaosTrial"):
            fields += ("cost", "zeroCosts")
        matches = [row["token"] for row in snapshot.offers if row["token"] != offer["token"]
                   and row["token"] not in self.cancelled_tokens and free_stock_use(row)
                   and row.get("requiredLootRetry") == (recovery["request"] if unclaimed else None)
                   and all(row.get(key) == offer.get(key) for key in fields)
                   and (not recovery.get("godBoon") or self.god_boon_pickup(row))
                   and (not recovery.get("chaosTrial") or self.chaos_trial_pickup(row) and self.chaos_trial_navigation(snapshot, row))
                   and (not max_hp or self.max_health_offer(row) and row.get("purpose") == "maxHealthPickup"
                        and row.get("healthRecovery") == health_recovery
                        and (not health_recovery or self.stock_max_health_source(snapshot, row)
                             and row.get("cost") == offer.get("cost")))
                   and (not selene or self.free_required_spell(row))]
        return matches[0] if len(matches) == 1 else None

    @staticmethod
    def assigned_destination(offer):
        if offer.get("handler") != "AttemptUseDoor":
            return None
        mode = offer.get("destinationMode")
        if mode == "assigned":
            destination = offer.get("destination")
            require(destination and destination not in {"none", "unknown"}, "Assigned stock exit omitted its destination")
            return destination
        if mode is None and offer.get("object") not in {None, "EphyraExitDoorReturn", "EphyraExitDoorReturnNE"}:
            # Before destinationMode, the adapter used Room.Name as the key;
            # unassigned previous-room and dynamic actions used the object name.
            if offer["key"] != offer["object"]:
                return offer["key"]
        return None

    def exit_arrived(self, offer, before, current):
        if current.generation <= before.generation or self.is_unconfirmed(current):
            return False
        destination = self.assigned_destination(offer)
        if destination is None:
            return True
        self.scoped_arrival(before, current, destination)
        return True

    def scoped_arrival(self, before, current, destination, expected_night=None):
        first_generation = before.generation + 1
        loaded = self.room_events.get(first_generation, {})
        require(current.generation == first_generation and current.map == destination and loaded.get("key") == destination,
                f"Stock exit expected {destination} at generation {first_generation}, "
                f"but observed {current.map} at generation {current.generation}")
        if expected_night is None:
            expected_night = before.world.get("night")
        require(loaded.get("map") == current.map and loaded.get("night") == current.world.get("night") == expected_night
                and number(loaded.get("instance")) and loaded["instance"] == current.world.get("instance"),
                f"Stock exit to {destination} lacks a loaded record for its world, night and room instance")
        return loaded

    @staticmethod
    def automatic_destination(offer, before):
        if (offer.get("kind") != "exit" or offer.get("handler") != "DeathAreaSwitchRoom"
                or not before.actors or before.world.get("hub") != "true"
                or not number(before.world.get("instance")) or not number(offer.get("id"))):
            return None
        if offer.get("autoActivate") == "true":
            destination = offer.get("destination")
            if offer.get("destinationMode") == "assigned" and destination == offer.get("key"):
                return destination
        # This retail object has AutoActivate=true in DeathLoopData even in
        # the older adapter which published it as mode=use.
        if ("autoActivate" not in offer and offer.get("mode") == "use" and before.map == "Hub_Main"
                and offer.get("id") == "391697" and offer.get("object") == "PreRunExit"
                and offer.get("key") == "Hub_PreRun"):
            return "Hub_PreRun"
        return None

    def rejected_auto_destination(self):
        if not self.pending or not self.blocked_action:
            return None
        ack = self.blocked_action["ack"]
        if ack.get("state") == "rejected" and ack.get("reason") == "action_scope_changed" and ack.get("pressed") == "false":
            return self.automatic_destination(self.blocked_action["offer"], self.pending[1])
        return None

    @staticmethod
    def departure_route(offer, before):
        route = offer.get("route")
        definition = DEPARTURES.get(route)
        if (definition and offer.get("kind") == "exit" and offer.get("handler") == "UseEscapeDoor"
                and offer.get("mode") == "use" and offer.get("id") == definition[0]
                and before.map == "Hub_PreRun" and before.world.get("hub") == "true"
                and before.phase in {"hub", "retired"} and before.actors and before.night
                and number(before.world.get("instance"))):
            return route
        return None

    def rejected_departure_route(self):
        if not self.pending or not self.blocked_action:
            return None
        ack = self.blocked_action["ack"]
        if ack.get("state") == "rejected" and ack.get("reason") == "action_scope_changed" and ack.get("pressed") == "true":
            return self.departure_route(self.blocked_action["offer"], self.pending[1])
        return None

    @staticmethod
    def newer_room_event(before, loaded):
        source_cursor = number(before.events[-1]["campaignEvent"]) if before.events else 0
        return number(loaded["campaignEvent"]) > source_cursor and loaded["instance"] != before.world["instance"]

    def reconcile_auto_exit(self, intent, before, current, ack, destination):
        if current.generation <= before.generation or self.is_unconfirmed(current):
            return
        loaded = self.scoped_arrival(before, current, destination)
        require(self.newer_room_event(before, loaded),
                f"Stock automatic transfer to {destination} lacks a newer room instance and event")
        if ack.get("state") == "completed":
            require(ack.get("arrivedGeneration") == loaded["generation"],
                    f"Stock automatic transfer to {destination} reported a different arrival generation")
        if not current.actors:
            return
        self.auto_transfers.append({"request": intent["request"], "token": intent["token"], "before": before.world,
                                    "after": current.world, "loaded": loaded, "ack": ack})
        self.pending = None
        self.blocked_action = None

    def reconcile_departure(self, intent, before, current, ack, route):
        if current.generation <= before.generation or self.is_unconfirmed(current):
            return
        _, biome, openings = DEPARTURES[route]
        require(current.map in openings and current.world.get("biome") == biome
                and current.world.get("roomDepth") == "1" and current.world.get("dream") == "false"
                and current.world.get("hub") == "false" and current.phase in {"active", "presentation"},
                f"Stock {route} departure did not load a non-dream opening room at depth 1: {current.map}")
        night = str(before.night + 1)
        loaded = self.scoped_arrival(before, current, current.map, expected_night=night)
        require(self.newer_room_event(before, loaded) and loaded.get("dream") == "false",
                f"Stock {route} departure lacks a fresh non-dream opening event on night {night}")
        if ack.get("reason") == "stock_departure_observed":
            require(ack.get("arrivedGeneration") == loaded["generation"]
                    and ack.get("arrivedNight") == night and ack.get("destination") == current.map,
                    f"Stock {route} departure receipt reported a different opening, generation or night")
        if current.phase != "active" or not current.actors:
            return
        self.departures.append({"request": intent["request"], "token": intent["token"], "route": route,
                                "before": before.world, "after": current.world, "loaded": loaded, "ack": ack})
        self.pending = None
        self.blocked_action = None

    def pickup_subject(self, offer, before):
        subject = offer.get("object")
        source = ((before.actors or self.primary_room_action(before, offer)) if offer.get("mode") == "use"
                  else before.survivor_use(offer))
        if (offer.get("kind") == "interact" and offer.get("handler") == "UseLoot"
                and number(offer.get("id")) and subject and subject == offer.get("key")
                and source and before.world.get("screen") == "none"
                and number(before.world.get("instance")) and before.night
                and before.world.get("pickupId") != offer["id"]):
            return offer["id"], subject
        return None

    def unconfirmed_pickup_subject(self):
        if not self.pending or not self.blocked_action:
            return None
        ack = self.blocked_action["ack"]
        scope_rejection = (ack.get("state") == "rejected" and ack.get("reason") == "action_scope_changed"
                           and ack.get("pressed") in {None, "true"})
        source_timeout = (ack.get("state") == "failed" and ack.get("reason") == "stock_pickup_source_unconfirmed"
                          and ack.get("pressed") == "true" and ack.get("retryable") == "false")
        if (scope_rejection or source_timeout) and self.blocked_action["offer"].get("mode") == "use":
            return self.pickup_subject(self.blocked_action["offer"], self.pending[1])
        return None

    def reconcile_pickup(self, intent, before, current, ack, subject):
        scope = ("generation", "instance", "night", "map")
        require(all(current.world.get(field) == before.world.get(field) for field in scope),
                "Stock pickup presentation left its original room scope")
        world = current.world
        if (current.phase != "presentation" or world.get("handlingDeath") == "true"
                or world.get("heroDead") != before.world.get("heroDead")):
            return
        screen = world.get("screen")
        dialogue = (screen == "Dialog" and world.get("waiter") == "NarrativeLineNextInput"
                    and world.get("dialogue") not in {None, "none", "unknown"})
        choice = screen == "UpgradeChoice" and any(
            offer.get("kind") == "boon" and offer.get("source") == subject[1] for offer in current.offers)
        if ack.get("purpose") in {"godBoonPickup", "chaosTrialPickup"}:
            waiter = "NarrativeLineNextInput" if dialogue else "ScreenInputUpgradeChoice"
            if (world.get("pickupWaiter") != waiter or ack.get("waiter") != waiter or ack.get("screen") != screen
                    or current.stock_fact("resource", "Money").get("value") != ack.get("moneyAfter")):
                return
        if not (dialogue or choice) or world.get("pickupId") in {None, "none", "unknown"}:
            return
        require((world["pickupId"], world.get("pickupName")) == subject,
                "Live stock pickup presentation belongs to a different object")
        offer = before.offered[intent["token"]]
        if offer.get("mode") == "survivorUse":
            source_actors = before.survivor_use(offer)
            arrived_actors = current.survivor_roster(offer, presentation=True)
        elif not before.actors:
            source_actors = self.primary_room_action(before, offer)
            arrived_actors = self.primary_room_roster(current, presentation=True)
        else:
            source_actors, arrived_actors = before.actors, current.bindings
        if not arrived_actors or arrived_actors != source_actors:
            return
        require(current.stock_room_ready(),
                "The bound seats do not belong to the stock pickup room")
        self.presentations.append({"request": intent["request"], "token": intent["token"],
                                   "sourceId": subject[0], "sourceName": subject[1],
                                   "before": before.world, "after": world, "actors": arrived_actors, "ack": ack})
        self.pending = None
        self.blocked_action = None

    def rejected_optional_use(self):
        if not self.pending or not self.blocked_action:
            return None
        attempt = self.blocked_action
        offer, ack = attempt["offer"], attempt["ack"]
        source = self.pending[1]
        gathering = (offer.get("kind") == "interact" and offer.get("handler") in OPTIONAL_GATHERING
                     and offer.get("object") == offer.get("key"))
        opener = (offer.get("kind") == "interact" and offer.get("handler") in OPTIONAL_MENU_OPENERS
                  and offer.get("object") == offer.get("key"))
        dialogue = (offer.get("kind") == "dialogue" and offer.get("handler") == "UseNPC"
                    and offer.get("object") == offer.get("npc"))
        garden = mature_garden_harvest(offer)
        if garden and (not self.garden_visit_ready(source) or self.pending_use_observed):
            return None
        if garden and ("gardenNavigationRevision" in offer or "gardenNavigationRevision" in ack):
            if (not self.garden_harvest_source(source, offer) or ack.get("quotedId") != offer["id"]
                    or any(ack.get(field) != offer[field] for field in ("resource", "seed", "plotSerial", "gardenNavigationRevision"))
                    or (ack.get("dispatched"), ack.get("neutralized"), ack.get("optional")) != ("false", "true", "true")):
                return None
        if (not (gathering or dialogue or opener or garden) or offer.get("mode") != "use" or offer.get("required") != "false"
                or not number(offer.get("id")) or not offer.get("object")
                or not source.actors or not number(source.world.get("instance"))
                or offer.get("autoActivate") not in {None, "false"} or "cost" in offer
                or ack.get("pressed") != "false"
                or any(field in ack for field in ("handlerObserved", "departureObserved", "sourceId"))):
            return None
        approach = (ack.get("state") == "failed" and ack.get("reason") == "stock_target_unreachable"
                    and ack.get("retryable") == "false" and source.world.get("screen") == "none")
        interrupted = (gathering and ack.get("state") == "rejected"
                       and ack.get("reason") in {"stock_object_unavailable", "stock_combat_preempted"})
        if not (approach or interrupted):
            return None
        markers = {"dispatched": "false", "neutralized": "true", "optional": "true"}
        if ack["reason"] == "stock_combat_preempted" or any(field in ack for field in markers):
            if any(ack.get(field) != value for field, value in markers.items()):
                return None
        return offer

    @staticmethod
    def garden_visit_ready(snapshot):
        world = snapshot.world
        return (snapshot.map == "Hub_Main" and snapshot.phase in {"hub", "retired"} and snapshot.stock_room_ready()
                and snapshot.actors and world.get("hub") == "true" and world.get("dream") == "false"
                and world.get("screen") == "none" and world.get("inputAllowed") == "true")

    def garden_harvest_source(self, snapshot, offer):
        return (self.garden_visit_ready(snapshot) and mature_garden_harvest(offer) and offer.get("optional") == "true"
                and bool(number(offer.get("gardenNavigationRevision")))
                and offer["gardenNavigationRevision"] == snapshot.world.get("gardenNavigationRevision")
                and bool(number(offer.get("grantAmount"))) and bool(TOKEN.fullmatch(offer.get("seed", "")))
                and bool(number(offer.get("plotSerial")))
                and not any(action["ack"].get("reason") == "stock_garden_harvest_observed"
                            and self.stock_room_scope(action["before"]) == self.stock_room_scope(snapshot.world)
                            and action["ack"].get("sourceId") == offer["id"]
                            and action["ack"].get("plotSerial") == offer["plotSerial"] for action in self.history))

    def check_garden_harvest(self, before, current, offer, ack):
        require(self.garden_harvest_source(before, offer), "Garden harvest has no exact mature stock plot offer")
        resource = offer["resource"]
        wallet = before.stock_fact("resource", resource).get("value")
        start, end = number(wallet), number(ack.get("resourceAfter"))
        require(ack.get("reason") == "stock_garden_harvest_observed" and ack.get("pressed") == "true"
                and ack.get("sourceId") == offer["id"] and ack.get("sourceName") == offer["object"]
                and ack.get("handlerObserved") == "UseGardenPlot" and ack.get("plotCleared") == "true"
                and all(ack.get(field) == offer[field] for field in ("resource", "seed", "plotSerial", "grantAmount"))
                and ack.get("resourceBefore") == wallet and start is not None and end == start + int(offer["grantAmount"]),
                "Garden harvest receipt lacks the exact stock plot, crop clearing or resource increase")
        return (self.stock_room_scope(current.world) == self.stock_room_scope(before.world)
                and self.garden_visit_ready(current) and current.actors == before.actors and current.members == before.members
                and not any(row.get("id") == offer["id"] and mature_garden_harvest(row) for row in current.offers)
                and current.stock_fact("resource", resource).get("value") == ack["resourceAfter"])

    def reconcile_optional_use(self, intent, before, current, ack, offer):
        if self.is_unconfirmed(current):
            return
        if ack["reason"] == "stock_target_unreachable":
            require(all(current.world.get(field) == before.world.get(field)
                        for field in ("generation", "map", "night", "instance")),
                    "Deferred stock approach lost its original room visit")
            if current.world.get("screen") != "none" or not current.actors:
                return
            key = offer["key"]
            wrote_dialogue = (offer["kind"] == "dialogue" and current.has_recorded_text(key)
                              and not before.has_recorded_text(key))
            require(current.actors == before.actors and not wrote_dialogue,
                    "Deferred stock approach conflicts with actor or dialogue evidence")
            if mature_garden_harvest(offer):
                terminal = self.blocked_snapshot
                require(self.stock_room_scope(terminal.world) == self.stock_room_scope(before.world)
                        and self.garden_visit_ready(terminal) and terminal.actors == before.actors
                        and terminal.members == before.members and current.members == before.members,
                        "Deferred garden harvest lost its original stock plot visit or roster")
                if not self.garden_visit_ready(current):
                    return
                wallet = [s.stock_fact("resource", offer["resource"]).get("value") for s in (before, terminal, current)]
                require(number(wallet[0]) is not None and wallet[0] == wallet[1] == wallet[2],
                        "Unpressed garden harvest conflicts with the stock resource readback")
        elif current.generation == before.generation:
            require(all(current.world.get(field) == before.world.get(field) for field in ("map", "night", "instance"))
                    and (not current.actors or current.actors == before.actors),
                    "Cancelled stock gathering changed its room scope or playable actors")
        else:
            require(current.world.get("hub") == "true" and current.world.get("heroDead") == "true",
                    "Cancelled stock gathering did not remain in its room or return naturally to the hub")
            self.scoped_arrival(before, current, current.map)
        cancellation = {"request": intent["request"], "token": intent["token"], "offer": offer,
                        "before": before.world, "after": current.world, "ack": ack}
        if mature_garden_harvest(offer):
            cancellation["actors"] = before.actors
        self.cancellations.append(cancellation)
        self.cancelled_tokens.add(intent["token"])
        self.pending = None
        self.blocked_action = None

    def deferred_approach(self, snapshot, offer):
        if offer.get("required") != "false":
            return False
        matches = [row for row in self.deferred_approaches(snapshot)
                   if all(offer.get(field) == row["offer"].get(field)
                          for field in ("kind", "handler", "id", "object", "key"))
                   and (not mature_garden_harvest(row["offer"])
                        or (mature_garden_harvest(offer) and all(
                            row["offer"].get(field) is None or offer.get(field) == row["offer"][field]
                            for field in ("resource", "seed", "plotSerial"))))]
        if not matches:
            return False
        if len(matches) != 1:
            return True
        if mature_garden_harvest(matches[0]["offer"]):
            revision = number(snapshot.world.get("gardenNavigationRevision"))
            previous = number(matches[0]["before"].get("gardenNavigationRevision")) or 0
            return (not self.garden_harvest_source(snapshot, offer) or snapshot.actors != matches[0]["actors"]
                    or revision <= previous)
        revision = number(snapshot.world.get("navigationRevision"))
        previous = number(matches[0]["before"].get("navigationRevision")) or 0
        return not revision or revision <= previous or number(offer.get("navigationRevision")) != revision

    def deferred_approaches(self, snapshot):
        return [row for row in self.cancellations if row["ack"].get("reason") == "stock_target_unreachable"
                and all(snapshot.world.get(field) == row["before"].get(field)
                        for field in ("generation", "map", "night", "instance"))]

    def policy_view(self, snapshot):
        view = snapshot.view()
        view["offers"] = [offer for offer in view["offers"] if offer["token"] not in self.cancelled_tokens
                          and not {"parentRequest", "requiredLootRetry", "requiredUseRetryFor", "requiredUseRoot",
                                   "chronosHitRetryFor"} & offer.keys()
                          and not self.already_browsed(snapshot, offer)
                          and not self.deferred_approach(snapshot, offer)
                          and self.fresh_gathering_offer(snapshot, offer)
                          and self.valid_clear_restart(snapshot, offer)
                          and self.action_source(snapshot, offer)]
        return view

    @staticmethod
    def menu(snapshot):
        world = snapshot.world
        screen = world.get("screen")
        if screen not in BROWSE_SCREENS or snapshot.phase != "presentation" or not snapshot.bindings:
            return None
        waiter = "ScreenInput" + screen
        live = [offer for offer in snapshot.offers if offer.get("event") == waiter and offer.get("mode") == "notify"]
        controls = sorted(offer["id"] for offer in live if offer.get("kind") == "close" and number(offer.get("id")))
        instance = world.get("menuInstance")
        if instance is not None:
            category, offset = world.get("menuCategory"), world.get("menuOffset")
            if world.get("menuReady") != "true" or not number(instance):
                return None
        else:
            # Old adapters included native page state on the live navigation
            # buttons. A retained close component identifies the same screen.
            positions = {(offer.get("category", "0" if screen == "QuestLog" else None), offer.get("offset"))
                         for offer in live if offer.get("kind") == "browse" and offer.get("handler") in BROWSE_SCREENS[screen]}
            if not controls or len(positions) != 1:
                return None
            category, offset = positions.pop()
        if number(category) is None or number(offset) is None:
            return None
        return {"scope": [world.get(field) for field in ("map", "generation", "instance", "night", "screen")],
                "menuInstance": instance, "closeControls": controls, "category": category, "offset": offset}

    @staticmethod
    def same_menu(left, right):
        if not left or not right or left["scope"] != right["scope"]:
            return False
        if left["menuInstance"] and right["menuInstance"]:
            return left["menuInstance"] == right["menuInstance"]
        return bool(set(left["closeControls"]).intersection(right["closeControls"]))

    def already_browsed(self, snapshot, offer):
        if offer.get("kind") != "browse" or not self.browse_attempts:
            return False
        menu = self.menu(snapshot)
        if not menu:
            return False
        for attempt in self.browse_attempts:
            source, pressed = attempt["menu"], attempt["offer"]
            if (self.same_menu(source, menu) and (source["category"], source["offset"]) == (menu["category"], menu["offset"])
                    and all(offer.get(key) == pressed.get(key) for key in ("handler", "id", "key"))
                    and all(pressed.get(key) is None or offer.get(key) == pressed.get(key)
                            for key in ("targetCategory", "targetOffset"))):
                return True
        return False

    def check_browse(self, intent, before, current, ack, offer, at):
        screen = before.world.get("screen")
        handler = offer.get("handler")
        require(handler in BROWSE_SCREENS.get(screen, set()) and offer.get("mode") == "notify"
                and offer.get("event") == "ScreenInput" + screen and number(offer.get("id"))
                and "cost" not in offer and ack.get("reason") == "stock_component_dispatched",
                "Menu navigation lacks a matching whitelisted stock handler receipt")
        source, arrived = self.menu(before), self.menu(current)
        if not source or not arrived or before.bindings != current.bindings:
            self.browse_seen = None
            return False
        require(self.same_menu(source, arrived), "Stock menu navigation changed screen or room scope")
        start = (source["category"], source["offset"])
        end = (arrived["category"], arrived["offset"])
        require(offer.get("category", start[0]) == start[0] and offer.get("offset") == start[1],
                "Stock navigation offer disagrees with its original category or offset")
        if start != end:
            require(all(offer.get(target, arrived[field]) == arrived[field] for target, field in
                        (("targetCategory", "category"), ("targetOffset", "offset"))),
                    "Stock menu navigation landed on a different category or offset than offered")
            return True
        if handler == "WeaponShopScreenSelectCategory":
            return False
        # Completion denotes delivery to the menu waiter. Give a yielding
        # stock handler time to settle before classifying an unchanged page.
        if not self.browse_seen or self.browse_seen[0] != intent["request"]:
            self.browse_seen = (intent["request"], at)
            return False
        if at - self.browse_seen[1] >= 0.35:
            self.browse_attempts.append({"request": intent["request"], "token": intent["token"], "menu": source,
                                         "observedMenu": arrived, "offer": offer, "ack": ack})
            self.pending = None
        return False

    @staticmethod
    def exit_scope(snapshot):
        return [snapshot.actors, *(snapshot.world.get(field) for field in
                ("generation", "map", "night", "instance", "phase", "encounter", "encounterState", "screen"))]

    @staticmethod
    def chaos_exit_room(snapshot):
        world = snapshot.world
        return (snapshot.stock_room_ready() and snapshot.phase == "active" and snapshot.members
                and bool(snapshot.night) and bool(number(world.get("instance")))
                and world.get("biome") == "Chaos" and world.get("encounter") == "Empty_Chaos"
                and world.get("encounterState") == "complete" and world.get("hostiles") == world.get("required") == "0"
                and world.get("inputAllowed") == "true" and world.get("screen") == "none"
                and all(world.get(field) == "false" for field in ("hub", "dream", "heroDead", "handlingDeath", "primaryDown")))

    @staticmethod
    def chaos_exit_range(row, *, require_near=False):
        distance = number(row.get("distance"))
        return (row.get("stockRange") == "180" and row.get("stockOffsetY") == "0"
                and distance is not None and (not require_near or distance <= 180))

    def chaos_exit_source(self, snapshot, offer):
        if (offer.get("purpose") != "chaosSecretExit" or offer.get("doorNavigation") != "stock_exit"
                or not self.ordinary_assigned_exit(offer) or offer.get("object") != "SecretExitDoor"
                or not self.chaos_exit_room(snapshot) or not self.stock_use_interactor(snapshot, offer)
                or not self.chaos_exit_range(offer)):
            return False
        retry, root = offer.get("exitRetryFor"), offer.get("exitRetryRoot")
        if retry is None and root is None:
            return True
        if not retry or not root or self.chaos_exit_retries.get(retry) != root:
            return False
        if not (self.blocked_action and self.blocked_action["request"] == retry
                or self.pending and self.pending[0].get("exitRetryFor") == retry):
            return False
        original = self.unpressed_chaos_exits.get(retry)
        first = self.unpressed_chaos_exits.get(root)
        marker = snapshot.stock_fact("chaosExitRetry", retry)
        expected = dict(value="stock_unpressed", exitRetryFor=retry, exitRetryRoot=root, id=offer["id"],
                        sourceName="SecretExitDoor", handler="AttemptUseDoor", destination=offer["destination"],
                        doorNavigation="stock_exit", pressed="false", dispatched="false")
        return (bool(original and first) and original["scope"] == first["scope"] == self.exit_scope(snapshot)
                and all(snapshot.acks.get(attempt["request"]) == attempt["ack"] for attempt in (original, first))
                and all(offer.get(field) == original["offer"].get(field) == first["offer"].get(field)
                        for field in ("id", "key", "destination", "object", "handler"))
                and self.stock_room_scope(marker) == self.stock_room_scope(snapshot.world)
                and all(marker.get(field) == value for field, value in expected.items()))

    def reoffered_exit(self, snapshot):
        failure = self.blocked_action
        if not failure or not failure["retryable"] or not snapshot.actors or self.exit_scope(snapshot) != failure["scope"]:
            return
        stock = failure["offer"]
        spent = {attempt["token"] for attempt in self.failures if attempt["generation"] == failure["generation"]}
        offers = [offer for offer in snapshot.offers if offer["token"] not in spent
                  and all(offer.get(field) == stock.get(field)
                          for field in ("kind", "key", "id", "mode", "object", "handler"))
                  and self.assigned_destination(offer) == self.assigned_destination(stock)]
        if failure["request"] in self.chaos_exit_retries:
            offers = [offer for offer in offers if offer.get("exitRetryFor") == failure["request"]
                      and self.chaos_exit_source(snapshot, offer)]
        return offers[0] if len(offers) == 1 else None

    @staticmethod
    def nemesis_exit_room(snapshot):
        world = snapshot.world
        return (snapshot.actors and snapshot.stock_room_ready() and snapshot.phase == "active"
                and snapshot.night and number(world.get("instance")) and world.get("primaryActor") == snapshot.actors[0]
                and world.get("primarySeat") == "1" and world.get("inputAllowed") == "true"
                and world.get("screen") == "none" and world.get("encounterState") == "complete"
                and world.get("required") == "0"
                and all(world.get(field) == "false" for field in ("hub", "dream", "heroDead", "handlingDeath", "primaryDown")))

    @staticmethod
    def ordinary_assigned_exit(offer):
        return (offer.get("kind") == "exit" and offer.get("mode") == "use" and offer.get("handler") == "AttemptUseDoor"
                and offer.get("destinationMode") == "assigned" and offer.get("destination") == offer.get("key")
                and offer.get("destination") not in {None, "none", "unknown"} and not offer.get("route")
                and offer.get("object") and number(offer.get("id")) and free_stock_use(offer))

    @staticmethod
    def nemesis_took_door(snapshot, offer):
        rows = [fact for fact in snapshot.facts if fact.get("kind") == "unknown" and fact.get("id") == offer["id"]]
        return (len(rows) == 1 and rows[0].get("key") == offer["object"]
                and rows[0].get("value") == "AttemptUseDoorNemesisTookPresentation")

    def nemesis_replacement_offer(self, current, offer, taken_id):
        return (self.ordinary_assigned_exit(offer) and offer["id"] != taken_id
                and offer["token"] not in self.cancelled_tokens and not self.nemesis_took_door(current, offer))

    def nemesis_exit_reoffer(self, current):
        if not self.pending or not self.blocked_action or self.pending_use_observed:
            return None
        intent, source = self.pending
        old, ack = self.blocked_action["offer"], self.blocked_action["ack"]
        if (not self.ordinary_assigned_exit(old) or intent.get("id") != old["id"]
                or ack.get("state") != "rejected" or ack.get("reason") != "stock_object_unavailable"
                or ack.get("pressed") != "false" or current.acks.get(intent["request"]) != ack
                or self.nemesis_took_door(source, old)):
            return None
        scope = self.exit_scope(source)
        for snapshot in (source, self.blocked_snapshot, current):
            if (not self.nemesis_exit_room(snapshot) or self.exit_scope(snapshot) != scope
                    or snapshot.identity != source.identity or snapshot.members != source.members):
                return None
        if (not self.nemesis_took_door(self.blocked_snapshot, old) or not self.nemesis_took_door(current, old)
                or any(offer["token"] == intent["token"] or (self.ordinary_assigned_exit(offer) and offer["id"] == old["id"])
                       for offer in current.offers)):
            return None
        return next((offer for offer in current.offers if self.nemesis_replacement_offer(current, offer, old["id"])), None)

    def nemesis_exit_retirement(self, snapshot):
        scope = self.stock_room_scope(snapshot.world)
        return next((expiry for expiry in reversed(self.dispatch_expiries.values()) if "nemesisActors" in expiry
                     and self.stock_room_scope(expiry["before"]) == scope), None)

    def survivor_exit_reoffer(self, current):
        if not self.pending or not self.blocked_action or self.pending_use_observed:
            return None
        intent, source = self.pending
        old, ack = self.blocked_action["offer"], self.blocked_action["ack"]
        survivor = ("survivorSeat", "survivorActor")
        reason = ack.get("reason")
        if (old.get("kind") != "exit" or "survivorExitRetryFor" in old or not source.survivor_use(old)
                or ack.get("state") != "failed" or reason not in {"downed_primary_room_unavailable", "stock_target_unreachable"}
                or ack.get("pressed") != "false" or ack.get("dispatched") != "false"
                or any(ack.get(field) != old.get(field) for field in survivor)
                or current.acks.get(intent["request"]) != ack):
            return None
        scope = self.stock_room_scope(source.world)
        retry = None
        if reason == "stock_target_unreachable":
            # The direct door belongs to the same survivor who consumed the exact linked stock reward.
            if not any(action.get("requiredUseRoot") and action["ack"].get("reason") == "stock_required_use_observed"
                       and self.stock_room_scope(action["before"]) == scope and action["after"].get("required") == "0"
                       and all(action.get(field) == old[field] for field in survivor) for action in self.history):
                return None
            retry = intent["request"]
        for snapshot in (source, self.blocked_snapshot, current):
            world = snapshot.world
            if (not snapshot.night or not number(world.get("instance")) or not snapshot.survivor_use(old)
                    or self.stock_room_scope(world) != scope
                    or any(world.get(field) != source.world.get(field)
                           for field in ("primarySeat", "primaryActor", "encounter"))
                    or any(world.get(field) != "false" for field in ("hub", "dream", "heroDead", "handlingDeath"))
                    or world.get("inputAllowed") != "true" or world.get("encounterState") != "complete"
                    or world.get("required") != "0"):
                return None
        return next((offer for offer in current.offers if offer["kind"] == "exit"
                     and offer["token"] != intent["token"] and offer["token"] not in self.cancelled_tokens
                     and offer.get("survivorExitRetryFor") == retry
                     and (not retry or offer.get("survivorNavigation") == "stock_exit")
                     and all(offer.get(field) == old[field] for field in survivor)
                     and current.survivor_use(offer)), None)

    def survivor_exit_source(self, snapshot, offer):
        scope = self.stock_room_scope(snapshot.world)
        retry = offer.get("survivorExitRetryFor")
        if not retry:
            return (offer.get("survivorNavigation") != "stock_exit"
                    and not any(expiry.get("freshOffer", {}).get("survivorExitRetryFor")
                                and self.stock_room_scope(expiry["before"]) == scope
                                for expiry in self.dispatch_expiries.values()))
        expiry = self.dispatch_expiries.get(retry, {})
        fresh = expiry.get("freshOffer", {})
        return (fresh.get("survivorExitRetryFor") == retry and offer.get("survivorNavigation") == "stock_exit"
                and self.stock_room_scope(expiry["before"]) == scope and snapshot.survivor_use(offer)
                and all(offer.get(field) == fresh[field] for field in ("survivorSeat", "survivorActor"))
                and all(snapshot.world.get(field) == expiry["after"].get(field) for field in
                        ("primarySeat", "primaryActor", "encounter", "encounterState", "required", "inputAllowed",
                         "hub", "dream", "heroDead", "handlingDeath")))

    def new_events(self, snapshot):
        result = []
        cursor = 0
        for row in snapshot.events:
            seq = number(row.get("campaignEvent"))
            require(seq and (cursor == 0 or seq == cursor + 1), "Stock event sequence was reordered, repeated or skipped")
            cursor = seq
            if seq > self.event_cursor:
                result.append(row)
        if self.event_cursor:
            require(cursor >= self.event_cursor and (not result or
                    number(result[0]["campaignEvent"]) == self.event_cursor + 1),
                    "Stock event history was reset or its retained window was lost")
        if cursor:
            self.event_cursor = cursor
        for row in result:
            if row.get("kind") == "room" and row.get("value") == "loaded":
                generation = number(row.get("generation"))
                prior = self.room_events.setdefault(generation, row)
                require(prior == row, "Two loaded-room events reported for one generation")
        return result

    def observe(self, current, event, queue=None, refusal=None):
        before = self.last
        require(current.identity and current.boot.get("intact") == "true"
                and current.summary.get("stage") == "Campaign"
                and current.summary.get("saveDisabled") == "true"
                and current.world.get("campaignWorld") == "1" and current.generation and current.members,
                "Missing intact Campaign world or four ordinary connected player welcomes")
        require(current.phase in {*PRESENTATION, "hub", "retired", "active"},
                f"Unknown stock phase {current.phase}")
        require(current.summary.get("partyReady") != "true" or current.actors, "Party-ready row disagrees with actor bindings")
        if not before:
            expected = dict(source="new-game", fresh="true", map="F_Opening01", illegal="false", runs="0", questFlags="0",
                            nonDefaultWorldUpgrades="0")
            require(all(current.boot.get(k) == v for k, v in expected.items())
                    and current.world["generation"] == current.boot.get("generation")
                    and current.map == expected["map"] and current.actors and not current.acks,
                    "Fresh stock opening with four distinct playable actors was not observed")
            require(all(current.value(kind, key) != value for kind, key, value, _ in MILESTONES),
                    "Opening already contains endgame milestone flags")
            self.mark("fresh_opening", current, event)
        else:
            require(current.identity == before.identity and current.boot == before.boot, "Authority process or stock world changed")
            require(current.members == before.members, "Four-client continuity was lost or a worker was replaced")
            require(current.generation >= before.generation and (not current.night or current.night >= self.high_night),
                    "Stock map generation or night serial moved backward")
            require(current.generation != before.generation or current.map == before.map
                    or self.is_unconfirmed(before) or self.is_unconfirmed(current), "Stock map changed without a generation change")
        events = self.new_events(current)
        last_loaded = self.last_loaded_generation
        if last_loaded is not None and not self.is_unconfirmed(current) and current.generation > last_loaded:
            require(current.generation - last_loaded <= 128
                    and all(generation in self.room_events for generation in range(last_loaded + 1, current.generation + 1)),
                    "A stock room generation is missing from continuity evidence")
            require(self.pending or before.phase in PRESENTATION or current.phase in PRESENTATION
                    or before.world.get("heroDead") == "true" or current.world.get("handlingDeath") == "true"
                    or current.phase in {"hub", "retired"},
                    "Stock room changed without an outstanding action or observed stock transition")
        if not self.is_unconfirmed(current):
            self.last_loaded_generation = current.generation
        if not before or current.generation != before.generation:
            self.generation_since = event["at"]
        if current.actors and current.map != CHILDHOOD_ROOM and not self.is_unconfirmed(current):
            require(current.world.get("generation") == current.summary.get("mapGeneration")
                    and current.map == current.summary.get("map"), "Four actors do not belong to the reported stock room")
            known = self.rooms.setdefault(current.generation, current.map)
            require(known == current.map, "Playable room identity changed inside its generation")
            if current.phase == "active" and current.stock_room_ready() and current.night and number(current.world.get("instance")):
                self.room_party = {"identity": current.identity, "members": current.members, "actors": current.actors,
                                   "scope": self.stock_room_scope(current.world), "primary": current.world.get("primarySeat")}
        for request, receipt in current.acks.items():
            expired = self.dispatch_expiries.get(request)
            require(not expired or expired["ack"] == receipt, "Authority changed an expired dispatch receipt")
        for action in self.continuations:
            receipt = current.acks.get(action["request"])
            require(not receipt or action["ack"] == receipt, "Authority changed a completed boss continuation receipt")
        for retirement in self.anomaly_switch_returns:
            receipt = current.acks.get(retirement["request"])
            require(not receipt or receipt == retirement["ack"], "Authority changed a retired Anomaly switch receipt")
        for dialogue in self.chronos_dialogues:
            receipt = current.acks.get(dialogue["request"])
            require(not receipt or receipt == dialogue["failedReceipt"], "Authority changed a retired Chronos attack receipt")
        self.high_night = max(self.high_night, current.night or 0)
        self.record_arachne(current, events, event)
        old_history = len(self.history)
        self.observe_native_death(current)
        self.observe_anomaly_departure(current, queue)
        self.check_continuation(current, event)
        self.check_action(current, events, event, queue)
        self.observe_chronos_dialogue_only(current, queue)
        self.finish_anomaly_departure(current)
        entry = self.guardian_entry
        if entry and current.stock_room_ready() and not self.is_unconfirmed(current):
            current_scope = self.stock_room_scope(current.world)
            loaded = self.room_events.get(current.generation, {})
            if (current.actors and current_scope == self.stock_room_scope(entry.world)
                    or current.generation > entry.generation and loaded.get("key") == current.map
                    and self.stock_room_scope(loaded) == current_scope and self.newer_room_event(entry, loaded)):
                self.guardian_entry = None
        self.reconcile_legacy_cocoon()
        automatic = self.rejected_auto_destination()
        departure = self.rejected_departure_route()
        pickup = self.unconfirmed_pickup_subject()
        optional = self.rejected_optional_use()
        if automatic or departure or pickup or optional:
            intent, source = self.pending
            ack = current.acks.get(intent["request"])
            if ack == self.blocked_action["ack"]:
                if automatic:
                    self.reconcile_auto_exit(intent, source, current, ack, automatic)
                elif departure:
                    self.reconcile_departure(intent, source, current, ack, departure)
                elif pickup:
                    self.reconcile_pickup(intent, source, current, ack, pickup)
                else:
                    self.reconcile_optional_use(intent, source, current, ack, optional)
        purchase = self.predebit_offer()
        if purchase and current.acks.get(self.blocked_action["request"]) == self.blocked_action["ack"]:
            self.reconcile_predebit(current, purchase)
        required_use = (self.failed_chaos_trial_approach(queue) or self.failed_required_dialogue(queue)
                        or self.unstruck_chronos_followup(queue)
                        or self.failed_required_use() or self.unclaimed_required_loot(current, queue)
                        or self.unclaimed_required_reward(current, queue) or self.failed_survivor_reward(queue))
        if required_use and current.acks.get(required_use["request"]) == required_use["ack"]:
            token = self.required_use_token(current, required_use)
            if token:
                required_use.update(after=current.world, freshOffer=current.offered[token])
                self.required_use_recoveries.append(required_use)
                self.required_use_ready = required_use
                self.cancelled_tokens.add(required_use["offer"]["token"])
                self.pending = None
                self.blocked_action = None
        failed_clear = self.failed_clear()
        if failed_clear and current.acks.get(failed_clear["request"]) == failed_clear["ack"]:
            self.retire_failed_clear(current, failed_clear)
        failed_gathering = self.failed_gathering()
        if failed_gathering and current.acks.get(failed_gathering["request"]) == failed_gathering["ack"]:
            self.retire_failed_gathering(current, failed_gathering)
        if anomaly_switch := self.unpressed_anomaly_switch(queue):
            self.retire_anomaly_switch_after_return(current, anomaly_switch)
        self.observe_gathering(current)
        self.record_boss(current, events, event)
        self.record_story(before, current, event)
        self.record_palace_return(current)
        self.record_childhood(current)
        if (not self.pending or self.native_death_entry) and (loaded := self.death_arrival(current)):
            if self.native_death_entry:
                self.finish_native_death_line(queue, refusal)
            arrival = {"before": self.death_presentation.world, "after": current.world, "loaded": loaded}
            if self.primary_death_presentation:
                arrival.update(primaryDeath=self.primary_death_presentation, actors=current.actors,
                               members=current.members)
            self.death_returns.append(arrival)
            self.death_presentation = None
            self.primary_death_presentation = None
            self.native_death_entry = None
        self.check_replay(current, event)
        if not before or current.semantic() != before.semantic() or len(self.history) != old_history or any(
                row.get("kind") in {"room", "bossPhase"} for row in events):
            self.last_change = event["at"]
        self.last = current

    @staticmethod
    def is_unconfirmed(snapshot):
        return snapshot.phase == "transition" or snapshot.map in {"none", "unknown", "unconfirmed"}

    def record_arachne(self, snapshot, events, observation):
        world = snapshot.world
        map_name = snapshot.map or ""
        if (snapshot.stock_room_ready() and map_name.startswith(("F_", "G_")) and world.get("dream") == "false"
                and world.get("encounter") == f"ArachneCombat{map_name[0]}"):
            room = self.arachne_rooms.setdefault(self.stock_room_scope(world), {
                key: world[key] for key in ("generation", "map", "night", "instance", "encounter")
            })
            if world.get("encounterState") == "complete":
                room.setdefault("completedAt", observation["seq"])
        for row in events:
            if (row.get("value") != "spawned" or row.get("kind") != "arachneReward"
                    or row.get("dream") != "false" or not number(row.get("detail"))):
                continue
            room = self.arachne_rooms.get(self.stock_room_scope(row))
            if room:
                room.setdefault("reward", {"id": row["detail"], "name": row["key"], "record": observation["seq"]})

    def record_boss(self, snapshot, events, event):
        world = snapshot.world
        generation = snapshot.generation
        if (snapshot.actors and world.get("dream") == "false" and snapshot.night
                and re.fullmatch(r"[FGHINOPQ]_Boss0[12]", snapshot.map or "")
                and world.get("encounter") in BOSS_ENCOUNTERS[snapshot.map[0]]
                and world.get("encounterState") == "active"):
            self.active_bosses.add((generation, snapshot.night, snapshot.map, world.get("encounter")))
        completions = [
            (number(row.get("generation")), number(row.get("night")), row.get("map"), row.get("key"))
            for row in events if row.get("kind") == "encounter" and row.get("value") == "complete"
            and row.get("dream") == "false"
        ]
        if world.get("dream") == "false" and world.get("encounterState") == "complete":
            completions.append((generation, snapshot.night, snapshot.map, world.get("encounter")))
        # Keep completion eligible until an exact clear receipt has arrived.
        for identity in completions:
            if identity in self.active_bosses:
                self.completed_bosses.setdefault(identity, event["seq"])
        for identity, record in list(self.completed_bosses.items()):
            if (identity[0], identity[3]) not in self.clears:
                continue
            self.active_bosses.remove(identity)
            del self.completed_bosses[identity]
            boss_map = identity[2]
            self.guardian_milestones.setdefault(boss_map[0], {
                "map": boss_map, "generation": identity[0], "night": identity[1],
                "encounter": identity[3], "record": record,
            })
            for route, order in ROUTES.items():
                chain = self.nights[(route, identity[1])]
                if len(chain) < len(order) and boss_map[0] == order[len(chain)]:
                    chain.append({"map": boss_map, "generation": identity[0], "night": identity[1], "record": record})
                    if len(chain) == len(order) and route not in self.milestones:
                        self.milestones[route] = list(chain)

    def record_story(self, before, snapshot, event):
        if snapshot.map == CREDITS and snapshot.phase == "credits" and self.credits_since is None:
            # Story_EndCredits plays TrueEndingFinale01 *after* EndCredits01 loads.
            require("time_stop" in self.milestones, "Credits began before the verified stop-time incantation")
            self.credits_since = event["at"]
            self.mark("credits_started", snapshot, event)
        prerequisites = {
            "surface_open": (),
            "surface_curse_witnessed": ("surface_open",),
            "surface_cured": ("surface_curse_witnessed",),
            "spear_used": (),
            "storm_stop": ("underworld", "surface", "surface_cured", "spear_used"),
            "typhon_after_storm_stop": ("storm_stop",),
            "time_stop": ("typhon_after_storm_stop",),
            "finale": ("time_stop",),
            "credits_finished": ("credits_started", "finale"),
            "fates_epilogue": ("credits_finished",),
            "fates_turn_in": ("fates_epilogue",),
        }
        witnessed = set(self.milestones)
        for kind, key, value, label in MILESTONES:
            if snapshot.value(kind, key) != value or label in witnessed:
                continue
            require(before and before.value(kind, key) != value
                    and set(prerequisites[label]).issubset(witnessed),
                    f"Stock milestone {key} appeared without its earlier evidence")
            if label in {"surface_open", "surface_cured", "storm_stop", "time_stop", "fates_turn_in"}:
                offer_kind = "claim" if label == "fates_turn_in" else "recipe"
                require(any(action["kind"] == offer_kind and action["key"] == key for action in self.history)
                        or (self.pending and self.pending[0]["kind"] == offer_kind and self.pending[0]["key"] == key),
                        f"No matching stock action for {key}")
            self.mark(label, snapshot, event)

    def reward_check(self):
        snapshot = self.last
        if "fates_turn_in" not in self.milestones or not self.reward_before:
            return
        authority_quest = [row for row in snapshot.hub["hubQuest"] if row["hubQuest"] == QUEST]
        credits = snapshot.credits()
        after = snapshot.wallet()
        if len(authority_quest) != 1 or authority_quest[0].get("status") != "CashedOut" or len(credits) != 4 or not after:
            return
        if {row.get("seat") for row in credits} != SEATS:
            return
        events = {row.get("event") for row in credits}
        if len(events) != 1 or not next(iter(events)):
            return
        hosts = [seat for seat, (_, owner) in after.items() if owner == "stock"]
        if len(hosts) != 1 or not snapshot.actors:
            return
        host = hosts[0]
        if (snapshot.world.get("primarySeat") != host
                or snapshot.world.get("primaryActor") != snapshot.slots[host]["actor"]):
            return
        for row in credits:
            seat = row["seat"]
            stock = seat == host
            balance, owner = after[seat]
            initial, initial_owner = self.reward_before[seat]
            if (owner != initial_owner or owner != ("stock" if stock else "guest") or balance != initial + 3
                    or row.get("resources") != f"{RESOURCE}:3"
                    or row.get("status") != ("stock-credited" if stock else "credited")):
                return
        return host, after, credits

    def begin_replay(self, event):
        verified = self.reward_check()
        require(not self.pending and not self.replay and not self.replay_verified and verified
                and verified[0] == event["seat"], "The cash-out does not prove four correct beneficiaries")
        self.replay = event
        self.reward_after = {"balances": verified[1], "credits": verified[2]}

    def check_replay(self, snapshot, event):
        if not self.replay:
            return
        seat = self.replay["seat"]
        player = next(player for player in snapshot.players if str(player["requestedSeat"]) == seat)
        expected = f"questResult={QUEST} rejected reason=already-cashed-out"
        log = player.get("clientReceipt") or ""
        replies = [line for line in log.splitlines() if line.startswith(f"questResult={QUEST} ")]
        if not replies or replies[-1] == self.replay.get("prior"):
            return
        require(replies[-1] == expected, f"Stock quest replay was unverified: {replies[-1]}")
        require(snapshot.wallet() == self.reward_after["balances"] and snapshot.credits() == self.reward_after["credits"],
                "Cash-out replay changed the wallet or credit ledger")
        self.replay = None
        self.replay_verified = True
        self.mark("fates_reward_and_replay", snapshot, event)

    def result(self, target, rooms):
        if self.blocked_action or self.purchase_ready or self.last and self.last.map == CHILDHOOD_ROOM:
            return None
        if rooms:
            return "diagnostic" if len(self.rooms) >= rooms and self.last.actors and not self.pending else None
        required = {"credits_finished"} if target == "main" else {"credits_finished", "fates_reward_and_replay"}
        if required.issubset(self.milestones) and self.last.actors and not self.pending and not self.replay:
            return "pass" if self.source == "native" else "fixture"
        return None


def atomic_json(path, value):
    temporary = path.with_name(f"{path.name}.{uuid.uuid4().hex}.tmp")
    try:
        temporary.write_text(json.dumps(value, ensure_ascii=True) + "\n", encoding="utf-8")
        for attempt in range(4):
            try:
                os.replace(temporary, path)
                break
            except PermissionError:
                if attempt == 3:
                    raise
                time.sleep(0.05)
    finally:
        temporary.unlink(missing_ok=True)


def physical(path):
    for part in (*reversed(path.parents), path):
        try:
            stat = part.lstat()
        except FileNotFoundError:
            continue
        require(not part.is_symlink() and not getattr(stat, "st_file_attributes", 0) & 0x400,
                f"Campaign evidence needs physical paths: {part.name}")
    return path


@contextmanager
def writer_lock(directory, name="driver.lock"):
    import msvcrt

    with physical(directory / name).open("a+b") as lock:
        try:
            lock.seek(0)
            msvcrt.locking(lock.fileno(), msvcrt.LK_NBLCK, 1)
        except OSError as error:
            message = "Another driver already owns this campaign" if name == "driver.lock" else "A player defeat is being updated"
            raise Blocked(message) from error
        yield


def defeat_room(snapshot):
    return {field: snapshot.world.get(field) for field in ("map", "generation", "instance", "night")}


def defeat_actor(snapshot, seat):
    slot = snapshot.slots.get(seat, {})
    actor = slot.get("actor")
    hero = snapshot.heroes.get(actor, {})
    if (number(actor) and slot.get("connected") == "true" and hero.get("seat") == seat
            and hero.get("alive") == "true"):
        return actor
    return None


def defeat_ready(snapshot, seat):
    scope = snapshot.single(snapshot.raw, "stagePlayerDefeatScope=")
    slot = snapshot.slots.get(seat, {})
    return (snapshot.identity and snapshot.members and snapshot.boot.get("intact") == "true"
            and snapshot.summary.get("stage") == "Campaign" and snapshot.summary.get("saveDisabled") == "true"
            and snapshot.stock_room_ready()
            and snapshot.phase == "active" and snapshot.world.get("hub") == "false"
            and snapshot.world.get("screen") == "none" and scope.get("ready") == "true"
            and all(scope.get(field) == snapshot.world.get(field) for field in ("map", "generation", "night"))
            and seat in scope.get("livingSeats", "").split("/")
            and slot.get("inputBound") == slot.get("eligible") == "true" and defeat_actor(snapshot, seat))


def read_defeat(path):
    return json.loads(path.read_text(encoding="utf-8")) if path.exists() else None


def defeat_receipt(proof, current, record):
    raw = current.raw
    request = record["request"]
    receipts = [row for row in rows(raw, "stagePlayerDefeat=") if row["stagePlayerDefeat"] == request]
    require(len(receipts) <= 1, "Multiple native receipts for the same player defeat")
    if not receipts:
        rejected = re.search(rf"(?m)^ERR env kill-player request={request} reason=([\w-]+)\r?$", raw)
        if rejected and rejected[1] in {"player-defeat-combat-scope-unavailable", "player-defeat-target-changed",
                                       "player-defeat-pending", "stock-action-pending"}:
            return "not-dispatched", {"reason": rejected[1]}
        return None
    row = receipts[0]
    require(all(row.get(field) == record[field] for field in ("seat", "actor"))
            and all(row.get(field) == record["room"][field] for field in ("map", "generation", "night")),
            "Native player defeat receipt disagrees with its original seat or room")
    worker, result = row.get("worker"), row.get("result")
    if worker == "not-dispatched" and result in {"target-changed", "scheduler-error"}:
        return "not-dispatched", row
    if result not in {"down", "revived"}:
        if worker in {"failed", "returned"} and result in {"damage-error", "not-downed"}:
            return "unconfirmed", row
        return None
    arrival = row.get("arrival")
    if arrival not in {None, "none"}:
        generation = number(row.get("arrivalGeneration"))
        source_generation = int(record["room"]["generation"])
        loaded = proof.room_events.get(generation, {})
        require(generation is not None and source_generation < generation <= current.generation
                and loaded.get("key") == loaded.get("map") == arrival
                and loaded.get("night") == record["room"]["night"]
                and loaded.get("instance") != record["room"]["instance"],
                "Native player defeat arrival lacks the newer same-night stock room event")
        if current.generation == generation and (not current.stock_room_ready() or not current.actors):
            return None
        if arrival == "Hub_Main":
            require(result == "down" and (current.generation != generation or current.phase == "retired"),
                    "Player defeat return lacks a retired stock Crossroads")
        else:
            require(generation == source_generation + 1 and result == "revived"
                    and row.get("revival") == "room-handoff" and number(row.get("revivedActor")),
                    "Player defeat arrival lacks stock room-handoff revival")
            if current.generation == generation and defeat_actor(current, record["seat"]) != row["revivedActor"]:
                return None
    elif result == "revived":
        require(row.get("revival") == "stock-last-stand", "Player defeat revival has no stock Last Stand receipt")
    if worker in {"returned", "failed"} or (worker == "running" and result == "down" and current.phase != "active"):
        return "settled", row
    return None


def drive_player_defeat(stage, journal, version, current, idle):
    path = journal.defeat_path
    record = read_defeat(path)
    if not record:
        return False
    require(record.get("runId") == journal.owner["runId"]
            and re.fullmatch(r"[0-9a-f]{32}", record.get("request", "")), "Invalid managed player defeat request")
    state = record["state"]
    if state in {"expired", "not-dispatched", "unconfirmed"}:
        return False
    if state != "requested":
        outcome = defeat_receipt(journal.evidence, current, record)
        if outcome:
            new_state, receipt = outcome
            if (new_state, receipt) != (state, record.get("receipt")):
                # A new request can replace a finished one between polls.
                try:
                    with writer_lock(journal.directory, "player-defeat.lock"):
                        if read_defeat(path) == record:
                            atomic_json(path, {**record, "state": new_state, "receipt": receipt})
                except Blocked:
                    return state != "settled"
            return False
        if state == "settled":
            return False
        old_generation = int(record["room"]["generation"])
        if current.generation > old_generation and current.stock_room_ready() and current.actors:
            atomic_json(path, {**record, "state": "unconfirmed",
                               "receipt": {"reason": "source-room-retired-before-native-receipt"}})
            return False
        require(time.time() - record["submittedAt"] < 30,
                f"No native player defeat receipt for {record['request']}. The command will not be replayed.")
        journal.publish("running", f"Waiting for stock player defeat receipt for seat {record['seat']}.", version)
        return True
    same = (current.identity == record["identity"] and current.members == record["members"]
            and defeat_room(current) == record["room"] and defeat_actor(current, record["seat"]) == record["actor"])
    if not same:
        atomic_json(path, {**record, "state": "expired", "receipt": {"reason": "source-room-or-actor-changed"}})
        return False
    if not idle or not defeat_ready(current, record["seat"]):
        return False
    record = {**record, "state": "submitting", "submittedAt": time.time()}
    atomic_json(path, record)
    response = stage.call("env", "kill-player", record["request"])
    if response == {"outcome": "not-enqueued", "origin": "stage-env-validation",
                    "cause": "stale-player-defeat", "request": record["request"]}:
        atomic_json(path, {**record, "state": "expired", "receipt": response})
        return False
    expected = (f"queued env kill-player {record['request']} {record['room']['generation']} "
                f"{record['seat']} {record['actor']}")
    require(response.get("message") == expected, "Player defeat queue receipt disagrees with the original request")
    atomic_json(path, {**record, "state": "queued"})
    return True


def request_player_defeat(args):
    require(ID.fullmatch(args.id) and not re.fullmatch(r"(?:con|prn|aux|nul|com[0-9]|lpt[0-9])", args.id),
            "Use a valid stage ID")
    store = physical(Path(args.store).absolute())
    directory = physical(store / ".campaign" / args.id)
    owner = json.loads(physical(directory / "owner.json").read_text(encoding="utf-8"))
    status = json.loads(physical(directory / "status.json").read_text(encoding="utf-8"))
    require(owner.get("schema") == 1 and owner.get("id") == args.id
            and owner.get("runId") == status.get("runId") and re.fullmatch(r"[0-9a-f]{32}", owner.get("runId", ""))
            and status.get("status") == "running" and status.get("managedPlayerDefeat") is True,
            "Use a currently running Campaign driver that supports managed player defeat")
    with Stage(store, owner) as stage:
        payload = stage.call("status")
    current = Snapshot(payload)
    require(payload.get("canAct") and payload.get("driverOwned") and payload.get("preset") == "Campaign",
            "The selected campaign does not have a fresh owned authority")
    require(current.single(current.raw, "stagePlayerDefeatScope="),
            "This Campaign package was prepared without native player defeat support")
    require(args.generation is None or args.generation == current.world.get("generation"),
            "The selected campaign room generation changed")
    require(defeat_ready(current, args.seat), "The selected seat has no current living combat actor")
    record = dict(request=uuid.uuid4().hex, runId=owner["runId"], identity=current.identity,
                  members=current.members, room=defeat_room(current), seat=args.seat,
                  actor=defeat_actor(current, args.seat), state="requested")
    with writer_lock(directory, "player-defeat.lock"):
        path = physical(directory / "player-defeat.json")
        previous = read_defeat(path)
        require(not previous or previous.get("state") in {"settled", "expired", "not-dispatched", "unconfirmed"},
                "A player defeat is already pending for this Campaign")
        # The existing driver holds its byte lock for its entire lifetime.
        try:
            with writer_lock(directory):
                pass
        except Blocked:
            atomic_json(path, record)
        else:
            raise Blocked("The Campaign driver is no longer running")
    print(json.dumps({key: record[key] for key in ("request", "state", "room", "seat", "actor")}), flush=True)
    return 0


class Journal:
    def __init__(self, directory, owner, *, read_only=False):
        self.directory = directory
        self.owner = owner
        self.path = physical(directory / "events.jsonl")
        self.defeat_path = physical(directory / "player-defeat.json")
        self.evidence = Evidence("native")
        self.read_only = read_only
        self.partial_tail = False
        self.seq = 0
        self.latest = None
        self.terminal = None
        self.confirmed = 0
        self.recorded_cocoon_observations = 0
        self.confirmed_continuations = 0
        self.continuation_refused = None
        self.failed_actions = 0
        self.observed_transfers = 0
        self.observed_departures = 0
        self.observed_presentations = 0
        self.recorded_palace_returns = 0
        self.recorded_childhood_returns = 0
        self.recorded_cancellations = 0
        self.recorded_browse_attempts = 0
        self.recorded_purchase_recoveries = 0
        self.recorded_required_use_recoveries = 0
        self.recorded_clear_retirements = 0
        self.recorded_clear_wave_retirements = 0
        self.recorded_death_returns = 0
        self.recorded_clear_settlements = 0
        self.recorded_gathers = 0
        self.last_notice = None
        self.queued = set()
        self.campaign_queue = {}
        self.uncertain_submissions = set()
        self.last_intent_seq = None
        self.prequeue_rejection = None
        self.prequeue_expiries = []
        self.expired_requests = set()
        self.recorded_prequeue_expiries = 0
        self.recorded_dispatch_expiries = 0
        self.recorded_anomaly_arrivals = 0
        self.recorded_anomaly_switch_returns = 0
        self.recorded_chronos_dialogues = 0
        if self.path.exists():
            with self.open_event_log("rb" if read_only else "r+b") as file:
                while line := file.readline():
                    if not line.endswith(b"\n"):
                        # A killed writer can leave a partial final record.
                        self.partial_tail = True
                        if not read_only:
                            file.truncate(file.tell() - len(line))
                        break
                    self.apply(json.loads(line))

    def open_event_log(self, mode):
        attempts = 11
        for attempt in range(attempts):
            try:
                return self.path.open(mode)
            except PermissionError as error:
                # Windows' CRT can report sharing denial as EACCES without a
                # Win32 code. Retry only open, before any append or truncation.
                sharing = (os.name == "nt" and error.errno == errno.EACCES
                           and getattr(error, "winerror", None) in {None, 32, 33})
                if not sharing or attempt == attempts - 1:
                    operation = {"ab": "append", "rb": "read", "r+b": "recovery"}[mode]
                    detail = f"cannot open Campaign event log for {operation}: {error.strerror}"
                    raise EventLogOpenError(error.errno, detail, str(self.path)) from error
                time.sleep(0.05)

    def apply(self, event):
        require(event["seq"] == self.seq + 1 and event["runId"] == self.owner["runId"],
                "Transcript sequence or campaign identity is broken")
        self.seq = event["seq"]
        kind = event["kind"]
        if kind == "observation":
            current = Snapshot(event["payload"])
            decline = self.prequeue_rejection
            require(not self.expired_requests.intersection(current.acks),
                    "An expired prequeue request unexpectedly has a native authority receipt")
            require(not self.continuation_refused or self.continuation_refused["request"] not in current.acks,
                    "Boss continuation refusal conflicts with a native authority receipt")
            if decline:
                require(decline["request"] not in current.acks,
                        "Prequeue refusal conflicts with an authority receipt; original intent remains unresolved")
            pending = self.evidence.pending
            queue = self.campaign_queue.get(pending[0]["request"]) if pending else None
            self.evidence.observe(current, event, queue, decline)
            self.latest = event
            if decline:
                if decline["request"] in self.evidence.death_interrupted_requests:
                    self.prequeue_rejection = None
                else:
                    self.resolve_prequeue_refusal(current, event)
        elif kind == "intent":
            require(event["intent"]["request"] not in self.expired_requests, "Expired request id cannot be reused")
            self.evidence.begin_action(event["intent"])
            self.last_intent_seq = event["seq"]
        elif kind == "continuation_intent":
            require(event["intent"]["request"] not in self.expired_requests, "Expired request id cannot be reused by a boss continuation")
            self.evidence.begin_continuation(event["intent"])
        elif kind == "continuation_refusal":
            pending = self.evidence.continuation_pending
            refusal = event["refusal"]
            require(pending and not self.continuation_refused and pending[0]["request"] not in self.queued
                    and refusal.get("outcome") == "not-enqueued" and refusal.get("origin") == "stage-env-validation"
                    and refusal.get("cause") in PREQUEUE_CAUSES and refusal.get("id") == self.owner["id"]
                    and all(refusal.get(field) == pending[0][field] for field in ("request", "generation", "token")),
                    "Boss continuation prequeue refusal disagrees with the original request")
            self.continuation_refused = refusal
        elif kind == "continuation_confirmation":
            require(self.confirmed_continuations < len(self.evidence.continuations)
                    and event["action"] == self.evidence.continuations[self.confirmed_continuations],
                    "Boss continuation confirmation disagrees with its stock readback")
            self.confirmed_continuations += 1
        elif kind == "observed_anomaly_arrival":
            require(self.recorded_anomaly_arrivals < len(self.evidence.anomaly_arrivals)
                    and event["arrival"] == self.evidence.anomaly_arrivals[self.recorded_anomaly_arrivals],
                    "Anomaly arrival record disagrees with the native door and loaded room")
            self.recorded_anomaly_arrivals += 1
        elif kind == "failed_anomaly_switch_return":
            require(self.recorded_anomaly_switch_returns < len(self.evidence.anomaly_switch_returns)
                    and event["retirement"] == self.evidence.anomaly_switch_returns[self.recorded_anomaly_switch_returns],
                    "Anomaly switch retirement disagrees with the original refusal and four-seat stock return")
            self.recorded_anomaly_switch_returns += 1
        elif kind == "observed_chronos_dialogue":
            require(self.recorded_chronos_dialogues < len(self.evidence.chronos_dialogues)
                    and event["dialogue"] == self.evidence.chronos_dialogues[self.recorded_chronos_dialogues],
                    "Chronos dialogue observation disagrees with the native source, line and failed attack")
            self.recorded_chronos_dialogues += 1
        elif kind == "palace_return":
            require(self.recorded_palace_returns < len(self.evidence.palace_returns)
                    and event["arrival"] == self.evidence.palace_returns[self.recorded_palace_returns],
                    "Palace return record disagrees with the stock dialogue and Crossroads arrival")
            self.recorded_palace_returns += 1
        elif kind == "not_enqueued":
            self.register_prequeue_refusal(event["refusal"])
        elif kind == "prequeue_expiry":
            require(self.recorded_prequeue_expiries < len(self.prequeue_expiries)
                    and event["expiry"] == self.prequeue_expiries[self.recorded_prequeue_expiries],
                    "Prequeue expiry disagrees with its journaled refusal and fresh stock observation")
            self.recorded_prequeue_expiries += 1
        elif kind == "dispatch_expiry":
            expiry = event["expiry"]
            if "freshOffer" in expiry:
                require(expiry == self.exit_dispatch_expiry(), "Exit expiry disagrees with its live stock replacement")
                intent, before = self.evidence.pending
                self.evidence.record_dispatch_expiry(self.evidence.last, intent, before, expiry["ack"],
                                                     expiry["queueRecord"], expiry["freshOffer"], expiry.get("nemesisActors"))
            expiries = list(self.evidence.dispatch_expiries.values())
            require(self.recorded_dispatch_expiries < len(expiries)
                    and event["expiry"] == expiries[self.recorded_dispatch_expiries],
                    "Dispatch expiry disagrees with the owned queue and stock rejection")
            self.recorded_dispatch_expiries += 1
        elif kind == "reward_replay":
            self.evidence.begin_replay(event)
        elif kind == "observed_cocoon_break" or (kind == "confirmation" and (
                "observedCocoonBreak" in event["action"]
                or event["action"]["ack"].get("reason") == "stock_cocoon_break_observed")):
            require(self.recorded_cocoon_observations < len(self.evidence.cocoon_observations),
                    "Cocoon observation has no exact stock destruction readback")
            observed = self.evidence.cocoon_observations[self.recorded_cocoon_observations]
            if kind == "confirmation" and "observedCocoonBreak" not in event["action"]:
                observed = {key: value for key, value in observed.items() if key != "observedCocoonBreak"}
            require(event["action"] == observed, "Cocoon observation disagrees with its stock destruction readback")
            self.recorded_cocoon_observations += 1
        elif kind == "confirmation":
            require(self.confirmed < len(self.evidence.history)
                    and event["action"] == self.evidence.history[self.confirmed],
                    "Action confirmation disagrees with its native receipt")
            self.confirmed += 1
        elif kind == "action_failure":
            require(self.failed_actions < len(self.evidence.failures)
                    and event["action"] == self.evidence.failures[self.failed_actions],
                    "Failed action record disagrees with its native receipt")
            self.failed_actions += 1
        elif kind == "cocoon_timeout_retirement":
            self.evidence.retire_cocoon_timeout(event["retirement"])
        elif kind == "observed_auto_transfer":
            require(self.observed_transfers < len(self.evidence.auto_transfers)
                    and event["transfer"] == self.evidence.auto_transfers[self.observed_transfers],
                    "Observed automatic transfer disagrees with its stock room evidence")
            self.observed_transfers += 1
        elif kind == "observed_departure":
            require(self.observed_departures < len(self.evidence.departures)
                    and event["departure"] == self.evidence.departures[self.observed_departures],
                    "Observed night departure disagrees with its stock opening evidence")
            self.observed_departures += 1
        elif kind == "observed_presentation":
            require(self.observed_presentations < len(self.evidence.presentations)
                    and event["presentation"] == self.evidence.presentations[self.observed_presentations],
                    "Observed presentation disagrees with its stock pickup evidence")
            self.observed_presentations += 1
        elif kind == "childhood_return":
            require(self.recorded_childhood_returns < len(self.evidence.childhood_returns)
                    and event["arrival"] == self.evidence.childhood_returns[self.recorded_childhood_returns],
                    "Childhood ending disagrees with the original dialogue and ordinary Crossroads readback")
            self.recorded_childhood_returns += 1
        elif kind == "action_cancellation":
            require(self.recorded_cancellations < len(self.evidence.cancellations)
                    and event["cancellation"] == self.evidence.cancellations[self.recorded_cancellations],
                    "Action cancellation disagrees with its no-Use stock receipt")
            self.recorded_cancellations += 1
        elif kind == "observed_browse_noop":
            require(self.recorded_browse_attempts < len(self.evidence.browse_attempts)
                    and event["attempt"] == self.evidence.browse_attempts[self.recorded_browse_attempts],
                    "Menu navigation attempt disagrees with its stock readback")
            self.recorded_browse_attempts += 1
        elif kind == "observed_predebit":
            require(self.recorded_purchase_recoveries < len(self.evidence.purchase_recoveries)
                    and event["purchase"] == self.evidence.purchase_recoveries[self.recorded_purchase_recoveries],
                    "Stock purchase recovery disagrees with its pre-debit evidence")
            self.recorded_purchase_recoveries += 1
        elif kind == "required_use_retry":
            require(self.recorded_required_use_recoveries < len(self.evidence.required_use_recoveries)
                    and event["recovery"] == self.evidence.required_use_recoveries[self.recorded_required_use_recoveries],
                    "Required pickup retry disagrees with the original failure or fresh stock offer")
            self.recorded_required_use_recoveries += 1
        elif kind == "failed_clear_retirement":
            require(self.recorded_clear_retirements < len(self.evidence.clear_retirements)
                    and event["retirement"] == self.evidence.clear_retirements[self.recorded_clear_retirements],
                    "Failed clear retirement disagrees with its stock room and party readback")
            self.recorded_clear_retirements += 1
        elif kind == "failed_clear_wave_retirement":
            require(self.recorded_clear_wave_retirements < len(self.evidence.clear_wave_retirements)
                    and event["retirement"] == self.evidence.clear_wave_retirements[self.recorded_clear_wave_retirements],
                    "Failed clear retirement disagrees with its original workers or linked next stock wave")
            self.recorded_clear_wave_retirements += 1
        elif kind == "failed_clear_death_presentation":
            self.evidence.retire_failed_clear_to_death_dialogue(event["retirement"])
        elif kind == "stock_death_presentation":
            entry = self.native_death_entry()
            require(entry and event["presentation"] == entry,
                    "Stock death presentation disagrees with the original room, party or interrupted action")
            self.evidence.enter_native_death(entry)
            self.prequeue_rejection = self.continuation_refused = None
        elif kind == "stock_death_return":
            require(self.recorded_death_returns < len(self.evidence.death_returns)
                    and event["arrival"] == self.evidence.death_returns[self.recorded_death_returns],
                    "Stock death return disagrees with its adjacent Crossroads arrival")
            self.recorded_death_returns += 1
        elif kind == "failed_clear_settlement":
            require(self.recorded_clear_settlements < len(self.evidence.clear_settlements)
                    and event["settlement"] == self.evidence.clear_settlements[self.recorded_clear_settlements],
                    "Failed clear settlement disagrees with its drained workers or linked stock offer")
            self.recorded_clear_settlements += 1
        elif kind in {"optional_gather_retirement", "observed_gathering"}:
            require(self.recorded_gathers < len(self.evidence.gather_records)
                    and (kind, event["gathering"]) == self.evidence.gather_records[self.recorded_gathers],
                    "Gathering record disagrees with its stock input, node or resource readback")
            self.recorded_gathers += 1
        elif kind == "queue":
            request = event.get("request")
            if request is None and (match := re.match(r"queued env campaign ([^ ]+) ", event["message"])):
                request = match[1]
            if request:
                interrupted = self.evidence.death_interrupted_requests.get(request)
                require(not interrupted or not interrupted["submission"].get("refusal"),
                        "Queue receipt contradicts a definitive refusal before stock death")
                require(not self.continuation_refused or request != self.continuation_refused["request"],
                        "Boss continuation queue receipt contradicts its definitive refusal")
                require(request not in self.expired_requests and request not in self.evidence.dispatch_expiries
                        and (not self.prequeue_rejection or request != self.prequeue_rejection["request"]),
                        "Queue receipt contradicts a definitive request expiry")
                self.queued.add(request)
                if self.evidence.pending:
                    intent, _ = self.evidence.pending
                    expected = f"queued env campaign {intent['request']} {intent['generation']} {intent['token']}"
                    if request == intent["request"] and event["message"] == expected:
                        self.campaign_queue.setdefault(request, event["seq"])
        elif kind == "result" and event.get("status") in {"pass", "diagnostic"}:
            require(event["status"] == self.evidence.result(self.owner["target"], self.owner["rooms"]),
                    "Recorded result is missing its proof")
            self.terminal = event
        elif kind == "result" and event.get("status") == "failed" and self.evidence.pending:
            message = " ".join(event.get("message", "").split())
            adjacent = self.last_intent_seq == event["seq"] - 1
            cause = None
            if adjacent:
                if LEGACY_STALE_OFFER.fullmatch(message):
                    cause = "stale-offer"
                elif LEGACY_STALE_POLLING.fullmatch(message):
                    cause = STALE_POLLING
            intent, _ = self.evidence.pending
            if cause:
                self.register_prequeue_refusal({"outcome": "not-enqueued", "origin": "legacy-stage-env-validation",
                                               "cause": cause, "id": self.owner["id"],
                                               **{key: intent[key] for key in ("request", "generation", "token")}})
            elif (not self.prequeue_rejection and intent["request"] not in self.queued
                  and not self.evidence.pending_ack and (adjacent or message.startswith("Stage env"))):
                self.uncertain_submissions.add(intent["request"])
        else:
            require(kind in {"driver", "diagnosis", "result"}, f"Unknown transcript record {kind}")

    def native_death_entry(self):
        proof = self.evidence
        current = proof.last
        if not current or proof.death_presentation or not (roster := proof.native_death_roster(current)):
            return None
        interrupted = []
        for pending, refusal, last_ack, observed in (
                (proof.pending, self.prequeue_rejection, proof.pending_ack, proof.pending_use_observed),
                (proof.continuation_pending, self.continuation_refused, proof.continuation_failed, False)):
            if pending:
                request = pending[0]["request"]
                submission = dict(queueRecord=self.campaign_queue.get(request), queued=request in self.queued,
                                  uncertain=request in self.uncertain_submissions, refusal=refusal)
                ack = current.acks.get(request, last_ack)
                interrupted.append(proof.death_interruption(pending, submission, ack, observed=observed))
        return dict(origin=current.world, roster=roster, members=current.members,
                    primaryDeath=proof.primary_death_dialogue(current, native=True), interrupted=interrupted)

    def exit_dispatch_expiry(self):
        proof = self.evidence
        nemesis_offer = proof.nemesis_exit_reoffer(proof.last)
        if fresh := nemesis_offer or proof.survivor_exit_reoffer(proof.last):
            intent, source = proof.pending
            if queue := self.campaign_queue.get(intent["request"]):
                expiry = {"intent": intent, "queueRecord": queue, "ack": proof.blocked_action["ack"],
                          "before": source.world, "after": proof.last.world, "freshOffer": fresh}
                if nemesis_offer:
                    expiry["nemesisActors"] = source.actors
                return expiry
        return None

    def register_prequeue_refusal(self, refusal):
        require(self.evidence.pending and not self.prequeue_rejection, "Prequeue refusal has no unique pending action")
        intent, source = self.evidence.pending
        require(refusal.get("outcome") == "not-enqueued"
                and refusal.get("origin") in {"stage-env-validation", "legacy-stage-env-validation"}
                and refusal.get("cause") in PREQUEUE_CAUSES
                and refusal.get("id") == self.owner["id"]
                and all(refusal.get(key) == intent[key] for key in ("request", "generation", "token"))
                and intent["request"] not in self.queued and intent["request"] not in source.acks
                and intent["request"] not in self.evidence.last.acks and not self.evidence.blocked_action,
                "Prequeue refusal disagrees with its source action or an existing queue/authority receipt")
        if refusal["cause"] == STALE_POLLING:
            require(not self.evidence.pending_ack and not self.evidence.pending_use_observed
                    and not self.evidence.continuation_pending
                    and intent["request"] not in self.uncertain_submissions,
                    "Polling refusal conflicts with earlier native work or an uncertain submission")
        self.prequeue_rejection = refusal

    def resolve_prequeue_refusal(self, current, event):
        proof = self.evidence
        intent, source = proof.pending
        refusal = self.prequeue_rejection
        token = intent["token"]
        expiry = {"intent": intent, "refusal": refusal, "before": source.world, "after": current.world}
        if refusal["cause"] == STALE_POLLING:
            if event.get("pollingQueueIdle") is not True or not current.stock_room_ready():
                return
            if current.generation == source.generation:
                if (proof.stock_room_scope(current.world) != proof.stock_room_scope(source.world)
                        or proof.is_unconfirmed(current)
                        or (source.actors and current.actors != source.actors)
                        or any(current.slots[seat].get("actor") != source.slots[seat].get("actor") for seat in SEATS)):
                    return
                if offer := current.offered.get(token):
                    original = source.offered[token]
                    moving = {"distance", "focused", "targetX", "targetY"}
                    if (any(offer.get(field) != original.get(field) for field in (offer.keys() | original.keys()) - moving)
                            or any(current.world.get(field) != source.world.get(field) for field in
                                   ("primaryActor", "primarySeat", "encounter", "screen", "waiter", "menuInstance", "line"))
                            or not proof.action_source(current, offer)):
                        return
                    expiry["liveOffer"] = offer
                if intent.get("purchaseRetryFor") or intent.get("requiredUseRetryFor"):
                    if "liveOffer" not in expiry:
                        return
                    if intent.get("purchaseRetryFor"):
                        proof.purchase_ready = next(row for row in proof.purchase_recoveries
                                                    if row["request"] == intent["purchaseRetryFor"])
                    else:
                        proof.required_use_ready = next(row for row in proof.required_use_recoveries
                                                        if row["request"] == intent["requiredUseRetryFor"])
            else:
                world = current.world
                if (source.world.get("hub") != "false" or source.world.get("dream") != "false"
                        or current.generation != source.generation + 1 or current.map != "Hub_Main"
                        or current.night != source.night or not current.actors or current.phase != "retired"
                        or world.get("hub") != "true" or world.get("heroDead") != "true"
                        or world.get("dream") != "false"):
                    return
                loaded = proof.scoped_arrival(source, current, "Hub_Main")
                if loaded.get("dream") != "false" or not proof.newer_room_event(source, loaded):
                    return
                expiry["loaded"] = loaded
        self.prequeue_expiries.append(expiry)
        self.expired_requests.add(intent["request"])
        if "liveOffer" not in expiry:
            proof.cancelled_tokens.add(token)
        proof.pending = None
        self.prequeue_rejection = None

    def add(self, kind, **values):
        require(not self.read_only, "The campaign journal is read-only")
        event = dict(seq=self.seq + 1, at=time.time(), kind=kind, runId=self.owner["runId"], **values)
        # Validate before append. A failed observation is logged as diagnosis,
        # leaving the last confirmed evidence prefix available to a restart.
        self.apply(event)
        with self.open_event_log("ab") as file:
            file.write((json.dumps(event, ensure_ascii=True, separators=(",", ":")) + "\n").encode("ascii"))
            file.flush()
            os.fsync(file.fileno())

    def check_expiry_budget(self, baseline=None):
        proof = self.evidence
        progress = sum(map(len, (proof.history, proof.rooms, proof.continuations, proof.auto_transfers,
                                 proof.departures, proof.presentations, proof.palace_returns, proof.milestones)))
        total = len(self.prequeue_expiries) + len(proof.dispatch_expiries)
        if baseline is None or baseline[0] != progress:
            return progress, total
        require(total - baseline[1] < MAX_DISPATCH_EXPIRIES,
                "Live offers repeatedly changed before enqueue or stock dispatch. Inspect stage status before resuming.")
        return baseline

    def publish(self, status, message, version):
        proof = self.evidence
        snapshot = proof.last
        state = dict(snapshot.world) if snapshot else {}
        pending = proof.pending[0] if proof.pending else proof.replay
        goal = f"{self.owner['rooms']} playable room arrivals" if self.owner["rooms"] else self.owner["target"]
        summary = [
            f"{status.upper()} · {self.owner['id']} · {goal}",
            message,
            f"Players PlayerA, PlayerB, PlayerC, PlayerD · run {self.owner['runId']} · code {version}",
            (f"Last confirmed room {snapshot.map} (generation {snapshot.generation}, night {snapshot.world.get('night')}, "
             f"{snapshot.phase}); actors {', '.join(snapshot.actors) or 'presentation'}."
             if snapshot else "Waiting for the first confirmed playable stock room."),
            f"Confirmed rooms {len(proof.rooms)} · confirmed actions {len(proof.history)} · milestones "
            + (", ".join(proof.milestones) or "none"),
            f"Evidence {self.path}",
        ]
        if pending:
            summary.insert(-1, "Pending " + (f"{pending['kind']} {pending['key']} request {pending['request']}"
                                             if "request" in pending else f"quest replay from seat {pending['seat']}"))
        failure = proof.failures[-1] if proof.failures else None
        if failure:
            summary.insert(-1, f"Failed actions {len(proof.failures)} · last {failure['kind']} {failure['key']} "
                          f"request {failure['request']} · {failure['ack']['state']} {failure['ack'].get('reason', '')}")
        if proof.auto_transfers:
            summary.insert(-1, f"Observed automatic transfers {len(proof.auto_transfers)}")
        if proof.departures:
            summary.insert(-1, f"Observed night departures {len(proof.departures)}")
        if proof.presentations:
            summary.insert(-1, f"Observed loot presentations {len(proof.presentations)}")
        if proof.cocoon_observations:
            summary.insert(-1, f"Observed cocoon breaks without weapon attribution {len(proof.cocoon_observations)}")
        if proof.cocoon_retirements:
            summary.insert(-1, f"Completed cocoon timeouts retired {len(proof.cocoon_retirements)}")
        if proof.arachne_rooms:
            rooms = proof.arachne_rooms.values()
            summary.insert(-1, f"Stock Arachne rooms {len(rooms)} · rewards observed "
                           f"{sum('reward' in row for row in rooms)} · encounters completed "
                           f"{sum('completedAt' in row for row in rooms)} · assigned exits "
                           f"{sum('assignedExit' in row for row in rooms)}")
        if proof.cancellations:
            summary.insert(-1, f"Optional actions cancelled before Use {len(proof.cancellations)}")
        deferred = proof.deferred_approaches(snapshot) if snapshot else []
        if deferred:
            summary.insert(-1, "Unreachable optional approaches this visit: "
                           + ", ".join(row["offer"]["key"] for row in deferred))
        if proof.browse_attempts:
            summary.insert(-1, f"Stock menu navigation attempts with no change {len(proof.browse_attempts)}")
        if self.prequeue_expiries:
            summary.insert(-1, f"Offers expired before enqueue {len(self.prequeue_expiries)}")
        if proof.dispatch_expiries:
            summary.insert(-1, f"Queued requests rejected before stock dispatch {len(proof.dispatch_expiries)}")
        if proof.purchase_recoveries:
            summary.insert(-1, f"Verified stock pre-debit recoveries {len(proof.purchase_recoveries)}")
        if proof.required_use_recoveries:
            summary.insert(-1, f"Required stock pickups safely reoffered {len(proof.required_use_recoveries)}")
        if proof.continuations:
            summary.insert(-1, f"Stock boss presentation actions verified {len(proof.continuations)}")
        if proof.palace_returns:
            summary.insert(-1, f"Stock palace returns to the Crossroads {len(proof.palace_returns)}")
        if proof.childhood_returns:
            summary.insert(-1, f"Stock childhood flashbacks returned to the Crossroads {len(proof.childhood_returns)}")
        if proof.clear_retirements:
            summary.insert(-1, f"Failed clears retired after stock return {len(proof.clear_retirements)}")
        if proof.clear_wave_retirements:
            summary.insert(-1, f"Failed clears retired at the next stock wave {len(proof.clear_wave_retirements)}")
        if proof.death_returns:
            summary.insert(-1, f"Stock death presentations returned to the Crossroads {len(proof.death_returns)}")
        if proof.clear_settlements:
            summary.insert(-1, f"Failed clears settled before linked stock opportunities {len(proof.clear_settlements)}")
        unverified_gathers = len(proof.gather_records) - 2 * len(proof.gather_outcomes)
        if proof.gather_records:
            summary.insert(-1, f"Optional gathering failures: {len(proof.gather_outcomes)} stock outcomes observed, "
                           f"{unverified_gathers} unverified")
        if status == "failed" and snapshot:
            available = ", ".join(f"{offer.get('kind')} {offer.get('key')}" for offer in snapshot.offers[:10])
            summary.insert(-1, "Last live offers " + (available or "none"))
        result = dict(id=self.owner["id"], runId=self.owner["runId"], target=self.owner["target"],
                      rooms=self.owner["rooms"], status=status, message=message, codeVersion=version, managedPlayerDefeat=True,
                      updatedAt=datetime.now(timezone.utc).isoformat(), driverPid=os.getpid(), lastConfirmed=state, pending=pending,
                      authority=snapshot.identity if snapshot else None, milestones=proof.milestones,
                      confirmedActions=len(proof.history), confirmedRooms=len(proof.rooms),
                      observedCocoonBreaks=len(proof.cocoon_observations),
                      retiredCocoonTimeouts=len(proof.cocoon_retirements),
                      arachneRooms=list(proof.arachne_rooms.values()),
                      confirmedContinuations=len(proof.continuations),
                      pendingContinuation=proof.continuation_pending[0] if proof.continuation_pending else None,
                      anomalyDeparturePending=proof.anomaly_departure,
                      observedAnomalyArrivals=proof.anomaly_arrivals,
                      failedAnomalySwitchReturns=proof.anomaly_switch_returns,
                      observedChronosDialogues=proof.chronos_dialogues,
                      palaceReturns=len(proof.palace_returns),
                      childhoodReturns=len(proof.childhood_returns),
                      failedActions=len(proof.failures), lastFailure=failure,
                      observedAutoTransfers=len(proof.auto_transfers),
                      observedDepartures=len(proof.departures),
                      observedPresentations=len(proof.presentations),
                      cancelledActions=len(proof.cancellations),
                      unchangedBrowseAttempts=len(proof.browse_attempts),
                      prequeueExpiries=len(self.prequeue_expiries),
                      dispatchExpiries=len(proof.dispatch_expiries),
                      stockPredebitRecoveries=len(proof.purchase_recoveries),
                      requiredUseRecoveries=len(proof.required_use_recoveries),
                      retiredFailedClears=len(proof.clear_retirements),
                      retiredFailedClearWaves=len(proof.clear_wave_retirements),
                      deathPresentationPending=proof.death_presentation.world if proof.death_presentation else None,
                      deathPresentationReturns=len(proof.death_returns),
                      deathInterruptedRequests=list(proof.death_interrupted_requests.values()),
                      settledFailedClears=len(proof.clear_settlements),
                      observedGathering=len(proof.gather_outcomes), unverifiedGathering=unverified_gathers,
                      transcript=str(self.path), summary="\n".join(summary))
        atomic_json(physical(self.directory / "status.json"), result)
        notice = (status, state.get("map"), state.get("generation"), message)
        if notice != self.last_notice and status in {"preparing", "starting", "connecting", "running"}:
            room = f" {state['map']} g{state['generation']}" if state else ""
            print(f"[{status}{room}] {message}", flush=True)
        self.last_notice = notice
        return result


class Stage:
    def __init__(self, store, owner):
        self.owner = owner
        self.environment = dict(os.environ, H2T_STAGE_ROOT=str(store), H2T_CAMPAIGN_DRIVER=owner["runId"])
        self.root = store / owner["id"]
        self.preparation = store / ".prepare" / owner["id"]
        self.evidence = physical(store / ".campaign" / owner["id"])
        self.transport = None

    def __enter__(self):
        return self

    def __exit__(self, *_):
        if self.transport is not None:
            self.transport.close()

    def call(self, op, *arguments):
        words = ["stage", op, self.owner["id"], *arguments]
        if ((op == "status" and not arguments) or (op == "env" and
                ((len(arguments) == 4 and arguments[0] == "campaign") or
                 (len(arguments) == 2 and arguments[0] == "kill-player")))):
            from stage_transport import StageTransport, TransportError

            if self.transport is None:
                self.transport = StageTransport(TOOLS, self.environment)
            try:
                code, stdout, stderr = self.transport.call(words)
            except TransportError as error:
                raise Blocked(f"Stage {op}: {error}") from error
        else:
            code, stdout, stderr = self._one_shot(op, words)
        if code:
            raise Blocked(f"Stage {op} failed: {stderr.strip()[:1500] or stdout.strip()[:1500]}")
        try:
            return json.loads(stdout)
        except ValueError as error:
            raise Blocked(f"Stage {op} did not return its JSON response") from error

    def _one_shot(self, op, words):
        cmd = ["powershell.exe", "-NoProfile", "-NonInteractive", "-File", str(TOOLS / "h2t.ps1"),
               *words]
        try:
            # A Windows launcher may leave a native grandchild alive. Files
            # let the command finish or time out without waiting for pipe EOF.
            with tempfile.TemporaryFile(dir=self.evidence) as output, tempfile.TemporaryFile(dir=self.evidence) as errors:
                result = subprocess.run(cmd, env=self.environment, stdout=output, stderr=errors,
                                        timeout=20, check=False, creationflags=subprocess.CREATE_NO_WINDOW)
                output.seek(0)
                errors.seek(0)
                stdout = output.read().decode("utf-8", errors="replace")
                stderr = errors.read(4000).decode("utf-8", errors="replace")
        except subprocess.TimeoutExpired as error:
            raise Blocked(f"Stage {op} took over 20 seconds. Inspect the selected stage and its process receipts.") from error
        return result.returncode, stdout, stderr

    def start(self, journal, version):
        if not self.preparation.exists() and not self.root.exists():
            require(not journal.latest, "Owned stage disappeared after its initial receipt")
            journal.publish("preparing", "Preparing a new isolated Campaign package.", version)
            self.call("prepare", "Campaign")
        deadline = time.monotonic() + 180
        started = False
        connected = False
        while time.monotonic() < deadline:
            stage = self.call("status")
            require(stage.get("preset") == "Campaign" and stage.get("driverOwned"),
                    "The selected package was not prepared by this driver. Use a fresh ID.")
            state = stage.get("state")
            require(state not in {"error", "stopped", "already-stopped"},
                    stage.get("error") or "The owned authority stopped. Start a new campaign on a fresh ID.")
            if state == "staged":
                require(not journal.latest and not started, "The owned live authority is no longer available")
                journal.publish("starting", "Launching the save-disabled stock opening.", version)
                self.call("start")
                started = True
            if stage.get("canAct"):
                current = Snapshot(stage)
                if journal.latest:
                    return stage
                if current.members and current.actors and current.boot.get("intact") == "true":
                    return stage
                players = stage.get("players", [])
                if not connected and any(p["managed"] in {"idle", "exited", "disconnected"} for p in players):
                    if PID.search(stage.get("snapshot", "")):
                        journal.publish("connecting", "Waiting for PlayerA–D TCP welcomes and four stock actors.", version)
                        self.call("connect", "all")
                        connected = True
            time.sleep(1)
        raise Blocked("Timed out preparing, launching or joining the stock opening. Check stage status, boot assertion and the four worker logs.")


def code_version():
    try:
        sha = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=TOOLS, text=True, timeout=5).strip()
        dirty = subprocess.check_output(["git", "status", "--porcelain", "--untracked-files=no"],
                                        cwd=TOOLS, text=True, timeout=5).strip()
        return sha + (" (working tree modified)" if dirty else "")
    except (OSError, subprocess.SubprocessError):
        return "unavailable"


def dispatch(stage, journal, version, current, token, *, following_guardian_child=None):
    offer = current.offered.get(token) if isinstance(token, str) and TOKEN.fullmatch(token) else None
    require(offer and offer.get("kind") and offer.get("key"), "Route policy selected an unavailable stock action")
    request = "r" + uuid.uuid4().hex
    intent = dict(request=request, token=token, generation=current.world["generation"],
                  kind=offer["kind"], key=offer["key"], at=time.time())
    intent.update({key: offer[key] for key in ("id", "offset", "category", "handler", "targetCategory", "targetOffset",
                                               "survivorSeat", "survivorActor", "clearSettled", "clearFallback", "spellName", "traitName", "sourceId",
                                               "grantAmount", "actorSeat", "actorId", "requiredUseRoot", "survivorExitRetryFor",
                                               "spellOwnerSeat", "spellOwnerActor", "npcNavigation", "npcRecovery",
                                               *CHAOS_TRIAL_USE_FIELDS, "doorNavigation", "exitRetryFor", "exitRetryRoot",
                                               "healthActor", "healthSeat", "healthRecovery", "weapon", "chronosHitRetryFor",
                                               "chronosHitNavigation", "attackRange", "stockWeaponRange")
                   if key in offer})
    if offer.get("method") == "guardianKill":
        intent.update({field: offer[field] for field in ("method", "wave", "targetId", "targetName")})
    elif offer.get("method") == "encounter" or "clearFallback" in offer:
        intent.update(method=offer["method"], wave=offer["wave"])
        if "guardianParent" in offer:
            intent.update(guardianParent=offer["guardianParent"], guardianActor=offer["guardianActor"])
    if offer.get("mode") == "directCocoon":
        intent["mode"] = "directCocoon"
    if following_guardian_child:
        intent["followingGuardianChild"] = following_guardian_child
    if journal.evidence.purchase_ready:
        intent["purchaseRetryFor"] = journal.evidence.purchase_ready["request"]
    if journal.evidence.required_use_ready:
        intent["requiredUseRetryFor"] = journal.evidence.required_use_ready["request"]
    journal.add("intent", intent=intent)
    journal.publish("running", f"{offer['kind']} {offer['key']}", version)
    submit_intent(stage, journal, intent)


def dispatch_continuation(stage, journal, version, current, offer):
    intent = {field: offer[field] for field in ("kind", "key", "token", *journal.evidence.continuation_fields(offer))}
    intent.update(request="r" + uuid.uuid4().hex, generation=current.world["generation"], at=time.time())
    journal.add("continuation_intent", intent=intent)
    subject = "Anomaly door" if offer.get("purpose") == "anomalyExit" else "boss"
    journal.publish("running", f"{offer['kind']} original {subject} presentation {offer['key']}", version)
    submit_intent(stage, journal, intent, continuation=True)


def submit_intent(stage, journal, intent, resumed=False, continuation=False):
    response = stage.call("env", "campaign", intent["request"], intent["generation"], intent["token"])
    if response.get("outcome") == "not-enqueued":
        require(response.get("origin") == "stage-env-validation", "Invalid prequeue refusal from the stage")
        journal.add("continuation_refusal" if continuation else "not_enqueued", refusal=response)
        return False
    journal.add("queue", request=intent["request"], message=response["message"], resumed=resumed)
    return True


def recover_continuation(stage, journal, payload, current, intent):
    offer = current.offered.get(intent["token"])
    if (intent["request"] in journal.queued or intent["request"] in current.acks or payload.get("queued") is not False
            or journal.continuation_refused or not offer or not journal.evidence.continuation_offer(current, offer)
            or any(offer.get(field) != intent[field] for field in ("kind", "key", *journal.evidence.continuation_fields(offer)))):
        return
    if submit_intent(stage, journal, intent, resumed=True, continuation=True):
        return time.time()


def recover_pending(stage, journal, payload, current, intent):
    """Close the journal/append crash window with the same deduplicated id."""
    request = intent["request"]
    if journal.prequeue_rejection or request in journal.uncertain_submissions or intent.get("purchaseRetryFor"):
        return
    exact_offer = current.offered.get(intent["token"], {})
    if (request in journal.queued or request in current.acks or payload.get("queued") is not False
            or current.world["generation"] != intent["generation"]
            or any(exact_offer.get(field) != intent[field] for field in ("kind", "key"))
            or not journal.evidence.action_source(current, exact_offer)):
        return
    if intent.get("survivorSeat") and (not current.survivor_action(exact_offer) or any(
            exact_offer.get(key) != intent.get(key) for key in ("survivorSeat", "survivorActor"))):
        return
    if intent.get("survivorExitRetryFor") and any(
            exact_offer.get(key) != intent[key] for key in ("survivorExitRetryFor", "id", "handler")):
        return
    if journal.evidence.nemesis_exit_retirement(current) and any(
            exact_offer.get(field) != intent.get(field) for field in ("id", "handler")):
        return
    if intent.get("survivorSeat") and (intent["kind"] == "spell" or exact_offer.get("purpose") == "seleneSpell"):
        if any(exact_offer.get(key) != intent.get(key) for key in journal.evidence.survivor_spell_fields()):
            return
    if intent.get("actorSeat") and any(exact_offer.get(key) != intent.get(key) for key in ("actorSeat", "actorId", "id")):
        return
    if intent.get("handler") == "TradeScreenDecline":
        source = journal.evidence.pending[1]
        original = source.offered[intent["token"]]
        if (source.bindings != current.bindings or source.members != current.members
                or Evidence.stock_room_scope(source.world) != Evidence.stock_room_scope(current.world)
                or any(exact_offer.get(field) != original[field] for field in TRADE_DECLINE_FIELDS)):
            return
    source = journal.evidence.pending[1]
    original = source.offered[intent["token"]]
    if journal.evidence.primary_death_presentation and (
            source.world.get("line") != current.world.get("line")
            or Evidence.stock_room_scope(source.world) != Evidence.stock_room_scope(current.world)):
        return
    if original.get("kind") == "advance" and original.get("key") == "ChronosRevealFollowUp":
        if (source.world.get("line") != current.world.get("line") or source.bindings != current.bindings
                or Evidence.stock_room_scope(source.world) != Evidence.stock_room_scope(current.world)):
            return
    if original.get("purpose") == "chronosRevealFollowUp":
        if (journal.evidence.pending_use_observed or source.actors != current.actors
                or Evidence.stock_room_scope(source.world) != Evidence.stock_room_scope(current.world)
                or any(exact_offer.get(field) != original.get(field) for field in
                       ("purpose", "id", "handler", "actorSeat", "actorId", "weapon", "chronosHitRetryFor",
                        "chronosHitNavigation", "attackRange", "stockWeaponRange"))):
            return
    if original.get("purpose") in {"anomalyStart", "anomalyCapture"}:
        if (source.identity != current.identity or source.members != current.members
                or Evidence.stock_room_scope(source.world) != Evidence.stock_room_scope(current.world)
                or any(exact_offer.get(field) != original.get(field) for field in
                       ("purpose", "id", "handler", "actorSeat", "actorId"))):
            return
    if original.get("purpose") in {"chaosTrialPickup", "chaosTrialPick"}:
        if (source.identity != current.identity or source.members != current.members
                or Evidence.stock_room_scope(source.world) != Evidence.stock_room_scope(current.world)
                or any(exact_offer.get(field) != original.get(field) for field in (
                    "purpose", "trialLoot", "id", "sourceId", "handler", "requiredLootRetry", "menuInstance",
                    "curseTrait", "blessingTrait", "cost", "zeroCosts", "requiredUseRoot", *CHAOS_TRIAL_USE_FIELDS))):
            return
    if original.get("purpose") == "chaosSecretExit":
        if (source.identity != current.identity or source.members != current.members
                or Evidence.stock_room_scope(source.world) != Evidence.stock_room_scope(current.world)
                or any(exact_offer.get(field) != original.get(field) for field in
                       (*CHAOS_EXIT_FIELDS, "id", "handler", "destination", "object"))):
            return
    if original.get("purpose") == "maxHealthPickup" and original.get("lootNavigation") == "stock_use":
        if (source.identity != current.identity or source.members != current.members
                or Evidence.stock_room_scope(source.world) != Evidence.stock_room_scope(current.world)
                or any(exact_offer.get(field) != original.get(field) for field in
                       (*MAX_HEALTH_USE_FIELDS, "id", "handler", "object", "requiredLootRetry", "cost"))):
            return
    if journal.evidence.pending_guardian_entry_line:
        source = journal.evidence.pending[1]
        if (not journal.evidence.guardian_entry_line(current, exact_offer, entry=source)
                or current.world.get("line") != source.world.get("line")):
            return
    if intent.get("method") == "encounter":
        _, before = journal.evidence.pending
        if (any(exact_offer.get(key) != intent.get(key) for key in ("method", "wave"))
                or current.members != before.members
                or Evidence.stock_room_scope(current.world) != Evidence.stock_room_scope(before.world)):
            return
    if intent.get("clearSettled"):
        if exact_offer.get("clearSettled") != intent["clearSettled"]:
            return
        if not intent.get("survivorSeat") and not journal.evidence.valid_clear_restart(current, exact_offer):
            return
    if "clearFallback" in intent and (not journal.evidence.valid_clear_restart(current, exact_offer)
            or any(exact_offer.get(field) != intent[field] for field in ("clearFallback", "method", "wave"))):
        return
    if intent["kind"] == "clear" and current.guardian_room() and exact_offer.get("mode") == "clear":
        source = journal.evidence.pending[1]
        original = source.offered[intent["token"]]
        if (not source.guardian_clear_quote(original) or not current.guardian_clear_quote(exact_offer)
                or current.members != source.members or current.identity != source.identity
                or Evidence.stock_room_scope(current.world) != Evidence.stock_room_scope(source.world)
                or any(exact_offer.get(field) != original.get(field) for field in
                       ("method", "wave", "targetId", "targetName", "guardianParent", "guardianActor"))):
            return
    if intent.get("requiredUseRetryFor"):
        recovery = next(item for item in journal.evidence.required_use_recoveries
                        if item["request"] == intent["requiredUseRetryFor"])
        if journal.evidence.required_use_token(current, recovery) != intent["token"]:
            return
    if submit_intent(stage, journal, intent, resumed=True):
        return time.time()


def drive(stage, journal, version):
    try:
        from route import next_action
    except ImportError as error:
        raise Blocked("The Campaign route policy could not load. Use the integrated checkout with tools/campaign/route.py.") from error

    proof = journal.evidence
    target = journal.owner["target"]
    rooms = journal.owner["rooms"]
    restart_intent = proof.pending[0] if proof.pending else None
    restart_continuation = proof.continuation_pending[0] if proof.continuation_pending else None
    prior_failure = proof.blocked_action
    recovered_at = None
    expiry_budget = journal.check_expiry_budget()
    payload = stage.start(journal, version)
    active_since = time.time()
    last_read = time.monotonic()
    while True:
        poll_delay = 0.7
        raw = payload.get("snapshot", "")
        worlds = rows(raw, "campaignWorld=")
        if payload.get("canAct") and worlds and number(worlds[0].get("generation")):
            require(payload.get("driverOwned"), "Campaign stage ownership changed")
            last_read = time.monotonic()
            # Every action and terminal decision uses this freshly checked snapshot.
            observation = {
                "snapshot": raw, "authorityStart": payload.get("authorityStart"), "players": payload["players"],
            }
            if (journal.prequeue_rejection or not journal.latest or observation != journal.latest["payload"]
                    or time.time() - journal.latest["at"] >= 5):
                polling_idle = (journal.prequeue_rejection
                                and journal.prequeue_rejection["cause"] == STALE_POLLING
                                and payload.get("queued") is False)
                journal.add("observation", payload=observation, **({"pollingQueueIdle": True} if polling_idle else {}))
            while journal.confirmed_continuations < len(proof.continuations):
                journal.add("continuation_confirmation", action=proof.continuations[journal.confirmed_continuations])
            while journal.recorded_anomaly_arrivals < len(proof.anomaly_arrivals):
                journal.add("observed_anomaly_arrival", arrival=proof.anomaly_arrivals[journal.recorded_anomaly_arrivals])
            while journal.recorded_anomaly_switch_returns < len(proof.anomaly_switch_returns):
                journal.add("failed_anomaly_switch_return",
                            retirement=proof.anomaly_switch_returns[journal.recorded_anomaly_switch_returns])
            while journal.recorded_chronos_dialogues < len(proof.chronos_dialogues):
                journal.add("observed_chronos_dialogue", dialogue=proof.chronos_dialogues[journal.recorded_chronos_dialogues])
            while journal.confirmed < len(proof.history):
                journal.add("confirmation", action=proof.history[journal.confirmed])
            while journal.recorded_cocoon_observations < len(proof.cocoon_observations):
                journal.add("observed_cocoon_break", action=proof.cocoon_observations[journal.recorded_cocoon_observations])
            while journal.recorded_palace_returns < len(proof.palace_returns):
                journal.add("palace_return", arrival=proof.palace_returns[journal.recorded_palace_returns])
            while journal.recorded_childhood_returns < len(proof.childhood_returns):
                journal.add("childhood_return", arrival=proof.childhood_returns[journal.recorded_childhood_returns])
            while journal.failed_actions < len(proof.failures):
                journal.add("action_failure", action=proof.failures[journal.failed_actions])
            if retirement := proof.cocoon_timeout_retirement():
                journal.add("cocoon_timeout_retirement", retirement=retirement)
            while journal.observed_transfers < len(proof.auto_transfers):
                journal.add("observed_auto_transfer", transfer=proof.auto_transfers[journal.observed_transfers])
            while journal.observed_departures < len(proof.departures):
                journal.add("observed_departure", departure=proof.departures[journal.observed_departures])
            while journal.observed_presentations < len(proof.presentations):
                journal.add("observed_presentation", presentation=proof.presentations[journal.observed_presentations])
            while journal.recorded_cancellations < len(proof.cancellations):
                journal.add("action_cancellation", cancellation=proof.cancellations[journal.recorded_cancellations])
            while journal.recorded_browse_attempts < len(proof.browse_attempts):
                journal.add("observed_browse_noop", attempt=proof.browse_attempts[journal.recorded_browse_attempts])
            while journal.recorded_purchase_recoveries < len(proof.purchase_recoveries):
                journal.add("observed_predebit", purchase=proof.purchase_recoveries[journal.recorded_purchase_recoveries])
            while journal.recorded_required_use_recoveries < len(proof.required_use_recoveries):
                journal.add("required_use_retry", recovery=proof.required_use_recoveries[journal.recorded_required_use_recoveries])
            while journal.recorded_clear_retirements < len(proof.clear_retirements):
                journal.add("failed_clear_retirement", retirement=proof.clear_retirements[journal.recorded_clear_retirements])
            while journal.recorded_clear_wave_retirements < len(proof.clear_wave_retirements):
                journal.add("failed_clear_wave_retirement", retirement=proof.clear_wave_retirements[journal.recorded_clear_wave_retirements])
            if presentation := journal.native_death_entry():
                journal.add("stock_death_presentation", presentation=presentation)
            while journal.recorded_death_returns < len(proof.death_returns):
                journal.add("stock_death_return", arrival=proof.death_returns[journal.recorded_death_returns])
            while journal.recorded_clear_settlements < len(proof.clear_settlements):
                journal.add("failed_clear_settlement", settlement=proof.clear_settlements[journal.recorded_clear_settlements])
            while journal.recorded_gathers < len(proof.gather_records):
                kind, gathering = proof.gather_records[journal.recorded_gathers]
                journal.add(kind, gathering=gathering)
            while journal.recorded_prequeue_expiries < len(journal.prequeue_expiries):
                journal.add("prequeue_expiry", expiry=journal.prequeue_expiries[journal.recorded_prequeue_expiries])
            dispatch_expiries = list(proof.dispatch_expiries.values())
            while journal.recorded_dispatch_expiries < len(dispatch_expiries):
                journal.add("dispatch_expiry", expiry=dispatch_expiries[journal.recorded_dispatch_expiries])
            if payload.get("queued") is False and (expiry := journal.exit_dispatch_expiry()):
                journal.add("dispatch_expiry", expiry=expiry)
            expiry_budget = journal.check_expiry_budget(expiry_budget)
            current = proof.last
            if proof.native_death_entry or (not proof.death_presentation and proof.native_death_state(current)):
                if not proof.native_death_entry:
                    message = "Waiting for the original stock room and party during death."
                elif proof.pending:
                    intent = proof.pending[0]
                    if intent is restart_intent and not proof.blocked_action:
                        recover_pending(stage, journal, payload, current, intent)
                        restart_intent = None
                    message = "Waiting for the original death dialogue or the native return."
                elif not proof.replay and payload.get("queued") is False and (line := proof.native_death_line(current)):
                    dispatch(stage, journal, version, current, line["token"])
                    message = None
                else:
                    message = "Waiting for the stock death dialogue, settled work or the four-player return."
                if message:
                    require(time.time() - max(proof.last_change, active_since) < PHASE_LIMIT["presentation"],
                            "The stock death presentation or return has not progressed. Inspect the latest source and receipts.")
                    journal.publish("running", message, version)
                time.sleep(poll_delay)
                payload = stage.call("status")
                continue
            if (current.phase == "active" and current.world.get("hub") == "false"
                    and current.world.get("screen") == "none" and current.world.get("encounterState") == "active"):
                # The authority publishes every frame, including gaps between waves.
                poll_delay = 0.25
            failure = proof.blocked_action
            auto_wait = proof.rejected_auto_destination()
            departure_wait = proof.rejected_departure_route()
            pickup_wait = proof.unconfirmed_pickup_subject()
            optional_wait = proof.rejected_optional_use()
            purchase_wait = proof.predebit_offer()
            clear_wait = proof.failed_clear()
            gather_wait = proof.failed_gathering()
            pending_queue = journal.campaign_queue.get(proof.pending[0]["request"]) if proof.pending else None
            anomaly_switch_wait = proof.unpressed_anomaly_switch(pending_queue)
            chronos_hit_wait = proof.unstruck_chronos_followup(pending_queue)
            chronos_dialogue_wait = proof.failed_chronos_hit_for_live_dialogue(pending_queue)
            required_use_wait = (chronos_hit_wait or proof.failed_chaos_trial_approach(pending_queue)
                                 or proof.failed_required_dialogue(pending_queue) or proof.failed_required_use())
            if failure and not (proof.anomaly_departure or auto_wait or departure_wait or pickup_wait or optional_wait or purchase_wait
                                or clear_wait or gather_wait or anomaly_switch_wait or required_use_wait
                                or chronos_dialogue_wait or proof.pending_dispatch_expiry):
                ack = failure["ack"]
                detail = f"{failure['kind']} {failure['key']}: {ack['state']} ({ack.get('reason', 'no reason')})"
                if not failure["retryable"]:
                    raise Blocked(f"{detail}. The original request remains unresolved. Inspect its native receipt.")
                if failure is not prior_failure:
                    raise Blocked(f"{detail}. No Use was sent. Resume this campaign when the authority reoffers the same door.")
                replacement = proof.reoffered_exit(current)
                require(replacement, f"{detail}. Waiting for a fresh live offer for the same stock door in the same room.")
                if replacement.get("purpose") == "chaosSecretExit" and payload.get("queued") is not False:
                    journal.publish("running", "Waiting for an empty queue before using the original Chaos door.", version)
                    time.sleep(poll_delay)
                    payload = stage.call("status")
                    continue
                dispatch(stage, journal, version, current, replacement["token"])
                prior_failure = None
                time.sleep(0.7)
                payload = stage.call("status")
                continue
            now = time.time()
            require(now - max(proof.generation_since, active_since) < MAX_ROOM_SECONDS,
                    "No newer stock room loaded within 15 minutes. Check the last confirmed action and current stock offers.")
            result = proof.result(target, rooms)
            if result:
                message = ("The requested stock milestones were verified in one four-player world." if result == "pass"
                           else "Room limit reached. This is a diagnostic result.")
                journal.add("result", status=result, message=message)
                return result, message
            if drive_player_defeat(stage, journal, version, current,
                                   not (proof.pending or proof.replay or proof.purchase_ready or proof.required_use_ready)):
                time.sleep(poll_delay)
                payload = stage.call("status")
                continue
            if proof.pending or proof.replay:
                if payload.get("queued") is False and (following := proof.following_guardian_child(current)):
                    dispatch(stage, journal, version, current, following["token"], following_guardian_child=following["proof"])
                    time.sleep(poll_delay)
                    payload = stage.call("status")
                    continue
                child = proof.continuation_pending
                pending = child[0] if child else proof.pending[0] if proof.pending else proof.replay
                subject = "Anomaly door" if proof.anomaly_departure else "boss"
                if child and proof.continuation_failed:
                    ack = proof.continuation_failed
                    raise Blocked(f"Stock {subject} continuation {pending['request']} {ack['state']} ({ack.get('reason', 'no reason')}). "
                                  "The original action remains pending. Inspect its native waiter and receipt.")
                if child and journal.continuation_refused:
                    raise Blocked(f"Stock {subject} continuation {pending['request']} was refused before enqueue. "
                                  "The original action remains pending. Inspect its native waiter.")
                if child and pending is restart_continuation:
                    recovered_at = recover_continuation(stage, journal, payload, current, pending)
                    restart_continuation = None
                elif not child and proof.pending and pending is restart_intent and not failure:
                    recovered_at = recover_pending(stage, journal, payload, current, pending)
                    restart_intent = None
                limit = PHASE_LIMIT.get(current.phase, 65)
                if current.map == CREDITS:
                    limit = PHASE_LIMIT["credits"]
                elif pending.get("kind") == "move" and pending.get("key") == "CapturePoint":
                    limit = PHASE_LIMIT["presentation"]
                progress_at = proof.continuation_progress.get(pending.get("request"), 0)
                require(now - max(recovered_at or pending["at"], progress_at, active_since) < limit,
                        f"No verified stock effect for {pending.get('kind', 'quest replay')} "
                        f"{pending.get('key', '')} request {pending.get('request', 'TCP')}; "
                        f"inspect stage status, current offers, ACKs and player receipts.")
                next_continuations = [offer for offer in current.offers if "parentRequest" in offer
                                      and not child and proof.continuation_offer(current, offer)]
                require(len(next_continuations) <= 1, "The original stock waiter has multiple continuation offers")
                if next_continuations and (not proof.anomaly_departure or payload.get("queued") is False):
                    dispatch_continuation(stage, journal, version, current, next_continuations[0])
                    recovered_at = None
                    message = f"Waiting for the stock {subject} presentation to confirm."
                elif child:
                    message = f"Waiting for the original stock {subject} line or screen to confirm."
                elif journal.prequeue_rejection and journal.prequeue_rejection["cause"] == STALE_POLLING:
                    message = "Waiting for fresh stock scope and an empty queue after the polling refusal."
                elif pending.get("request") in journal.uncertain_submissions:
                    message = "Waiting for the original native receipt after an uncertain submission."
                elif proof.anomaly_departure:
                    message = "Waiting for the original Anomaly door dialogue, load or four rebound actors."
                elif progress_at:
                    message = "Waiting for the original lethal stock worker to return."
                elif auto_wait:
                    message = f"Waiting for stock automatic arrival at {auto_wait} with four rebound actors."
                elif departure_wait:
                    message = f"Waiting for the new stock {departure_wait} night with four rebound actors."
                elif pickup_wait:
                    message = f"Waiting for the live stock pickup presentation for {pickup_wait[1]} ({pickup_wait[0]})."
                elif optional_wait:
                    message = f"Waiting for a confirmed room after optional gathering cancellation ({optional_wait['key']})."
                elif purchase_wait:
                    message = f"Waiting for the original stock purchase UI and no-debit proof for {purchase_wait[0]['key']}."
                elif required_use_wait:
                    if chronos_hit_wait:
                        message = "Waiting for a linked stock approach to the original Chronos objective."
                    else:
                        subject = "dialogue" if required_use_wait.get("requiredDialogue") else "pickup"
                        message = f"Waiting for a fresh offer for the original unpressed stock {subject} {required_use_wait['offer']['key']}."
                elif clear_wait:
                    message = "Waiting for settled stock workers and a linked clear offer, or a confirmed stock return."
                elif anomaly_switch_wait:
                    message = "Waiting for a confirmed stock return after the unpressed Anomaly switch refusal."
                elif chronos_dialogue_wait:
                    message = "Waiting for the independent native Chronos dialogue after the recorded attack."
                else:
                    message = "Waiting for native action confirmation."
                journal.publish("running", message, version)
            else:
                recovered_at = None
                complete_narrative = target == "epilogue" and "fates_turn_in" in proof.milestones
                stock_reward = proof.reward_check() if complete_narrative else None
                quest_close = next((offer for offer in current.offers if offer["kind"] == "close"
                                    and offer["key"] == "QuestLog"), None)
                if proof.purchase_ready:
                    dispatch(stage, journal, version, current, proof.purchase_token(current))
                elif proof.required_use_ready:
                    recovery = proof.required_use_ready
                    token = proof.required_use_token(current, recovery)
                    needs_idle = (recovery.get("survivorReward") or recovery.get("requiredDialogue")
                                  or recovery.get("godBoon") or recovery.get("chaosTrial") or recovery.get("healthRecovery")
                                  or recovery.get("chronosHit"))
                    if token and (not needs_idle or payload.get("queued") is False):
                        dispatch(stage, journal, version, current, token)
                    else:
                        subject = ("Chronos objective" if recovery.get("chronosHit")
                                   else "dialogue" if recovery.get("requiredDialogue") else "pickup")
                        require(now - active_since < PHASE_LIMIT.get(current.phase, 65),
                                f"The original {subject} no longer has a matching live offer. Inspect stage status.")
                        journal.publish("running", f"Waiting for the original stock {subject} to be offered again.", version)
                elif stock_reward and not proof.replay_verified and current.actors and current.world.get("screen", "none") == "none":
                    seat = stock_reward[0]
                    player = next(player for player in current.players if str(player["requestedSeat"]) == seat)
                    previous = [line for line in (player.get("clientReceipt") or "").splitlines()
                                if line.startswith(f"questResult={QUEST} ")]
                    require(not previous, "A prior TCP quest result prevents a fresh duplicate replay")
                    journal.add("reward_replay", seat=seat, prior=None)
                    response = stage.call("quest", "claim", seat, QUEST)
                    journal.add("queue", message=response["message"])
                elif complete_narrative and quest_close:
                    dispatch(stage, journal, version, current, quest_close["token"])
                elif complete_narrative:
                    require(time.time() - proof.last_change < 150,
                            "Fates narrative and cash-out observed. Four credited balances or the repeat-claim window could not be verified.")
                    journal.publish("running", "Waiting for four Fates reward receipts and the stock quest log.", version)
                else:
                    view = proof.policy_view(current)
                    action = (next_action(view, target, list(proof.history))
                              if current.actors or current.phase == "presentation" or view["offers"] else
                              {"op": "wait", "reason": "Waiting for stock presentation or four playable actors"})
                    op = action.get("op")
                    quoted = current.offered.get(action.get("token"), {})
                    purpose = quoted.get("purpose")
                    chronos_line = quoted.get("kind") == "advance" and quoted.get("key") == "ChronosRevealFollowUp"
                    death_line = proof.primary_death_presentation and quoted.get("kind") == "advance"
                    if (op == "act" and payload.get("queued") is not False
                            and (death_line or chronos_line
                                 or purpose in {"chaosSecretExit", "anomalyStart", "anomalyCapture", "chronosRevealFollowUp"})):
                        subject = {"chaosSecretExit": "the original Chaos door",
                                   "chronosRevealFollowUp": "the original Chronos objective"}.get(purpose, "the original Anomaly objective")
                        if chronos_line:
                            subject = "the original Chronos line"
                        if death_line:
                            subject = "the original death dialogue line"
                        action = {"op": "wait", "reason": f"Waiting for an empty queue before using {subject}."}
                        op = action["op"]
                    if op == "act":
                        dispatch(stage, journal, version, current, action.get("token", ""))
                    elif op in {"wait", "done"}:
                        reason = action.get("reason") or "Route policy finished; awaiting independent milestone evidence"
                        limit = PHASE_LIMIT.get(current.phase, 65)
                        since = proof.credits_since if current.phase == "credits" and proof.credits_since else proof.last_change
                        require(now - max(since, active_since) < limit, f"No campaign progress for {limit}s: {reason}")
                        journal.publish("running", reason, version)
                    else:
                        raise Blocked(action.get("reason") or "Route policy could not identify an eligible stock action")
        else:
            require(payload.get("state") != "stopped" and time.monotonic() - last_read < 20,
                    "The selected authority stopped publishing fresh Campaign rows. Check its process and ROM logs.")
        time.sleep(poll_delay)
        payload = stage.call("status")


def run(args):
    stage_id = args.id
    require(ID.fullmatch(stage_id) and not re.fullmatch(r"(?:con|prn|aux|nul|com[0-9]|lpt[0-9])", stage_id),
            "Use a valid stage ID")
    store = physical(Path(args.store).absolute())
    directory = physical(store / ".campaign" / stage_id)
    directory.mkdir(parents=True, exist_ok=True)
    with writer_lock(directory):
        owner_path = physical(directory / "owner.json")
        if owner_path.exists():
            owner = json.loads(owner_path.read_text(encoding="utf-8"))
            require(owner.get("schema") == 1 and owner.get("id") == stage_id
                    and re.fullmatch(r"[0-9a-f]{32}", owner.get("runId", ""))
                    and (owner.get("target"), owner.get("rooms")) == (args.target, args.rooms),
                    "Resume with the same ID, target and diagnostic room limit recorded in campaign status")
        else:
            require(not physical(store / stage_id).exists() and not physical(store / ".prepare" / stage_id).exists(),
                    "Use a fresh ID for a new automated campaign")
            owner = dict(schema=1, id=stage_id, runId=uuid.uuid4().hex, target=args.target, rooms=args.rooms)
            atomic_json(owner_path, owner)
        journal = Journal(directory, owner)
        version = code_version()
        if journal.terminal:
            raise Blocked(f"Campaign already has a {journal.terminal['status']} report. Use campaign report {stage_id}.")
        else:
            journal.add("driver", codeVersion=version)
            journal.publish("starting", "Validating campaign ownership and transcript.", version)
            try:
                with Stage(store, owner) as stage:
                    status, message = drive(stage, journal, version)
            except EventLogOpenError:
                # The failing log cannot be used to record a failure. Preserve
                # the original operation and path for the CLI diagnostic.
                raise
            except (Blocked, OSError, ImportError, ValueError, KeyError, TypeError) as error:
                status, message = "failed", str(error)
                # An observation rejected by validation never enters the
                # confirmed journal. Replay from disk before publishing failure.
                journal = Journal(directory, owner)
                journal.add("result", status=status, message=message)
        result = journal.publish(status, message, version)
        print(result["summary"], flush=True)
    return 0 if status in {"pass", "diagnostic"} else 1


def load_milestone_journal(directory, expected_id):
    if expected_id is not None:
        require(ID.fullmatch(expected_id) and not re.fullmatch(r"(?:con|prn|aux|nul|com[1-9]|lpt[1-9])", expected_id),
                "Use a valid Campaign ID")
    owner_path = physical(directory / "owner.json")
    with owner_path.open(encoding="utf-8-sig") as file:
        owner = json.load(file)
    require(isinstance(owner, dict) and owner.get("schema") == 1
            and re.fullmatch(r"[0-9a-f]{32}", owner.get("runId", ""))
            and ID.fullmatch(owner.get("id", "")) and (not expected_id or owner["id"] == expected_id),
            "The campaign owner does not match the requested journal")
    require(physical(directory / "events.jsonl").is_file(), "The campaign journal has no events.jsonl")
    return Journal(directory, owner, read_only=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    if sys.argv[1:2] == ["milestones"]:
        from milestones import main as show_milestones

        try:
            return show_milestones(sys.argv[2:], load_milestone_journal)
        except (Blocked, KeyError) as error:
            print(f"Campaign milestones could not replay the journal: {error}", file=sys.stderr)
            return 2
    if sys.argv[1:2] == ["kill-player"]:
        parser.add_argument("op", choices=("kill-player",))
        parser.add_argument("id")
        parser.add_argument("seat", choices=sorted(SEATS))
        parser.add_argument("generation", nargs="?")
        parser.add_argument("--store", required=True)
        try:
            return request_player_defeat(parser.parse_intermixed_args())
        except (Blocked, OSError, ValueError, KeyError) as error:
            print(f"Campaign player defeat was not requested: {error}", flush=True)
            return 2
    parser.add_argument("op", choices=("run",))
    parser.add_argument("id")
    parser.add_argument("target", nargs="?", choices=("main", "epilogue"), default="epilogue")
    parser.add_argument("--store", required=True)
    parser.add_argument("--rooms", type=int, choices=range(1, 1000), metavar="1..999")
    args = parser.parse_intermixed_args()
    try:
        return run(args)
    except (Blocked, OSError, ValueError) as error:
        print(f"Campaign could not run: {error}", flush=True)
        return 2


if __name__ == "__main__":
    raise SystemExit(main())
