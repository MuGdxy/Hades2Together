"""Asynchronous read-only Hades II Wiki / strategy lookup module for AgentPlayer (D110).

Designed for Release 4 pure-player Slow Brain consultation with zero combat blocking:
- Pure Python standard library (`urllib.request`, `sqlite3`, `json`, `threading`).
- Pluggable read-only `WikiProvider` backends:
  1. `MediaWikiProvider` targeting live Hades II wikis:
     - Primary: `https://hades.fandom.com/api.php`
       (Probed 2026-12-03: HTTP 200, ~497ms search / ~280ms extract, rich Hades II
       pages including `<Boss>/Combat`, Boons, Weapons, and Arcana Cards.)
     - Secondary mirror: `https://hades2.fandom.com/api.php`
       (Probed 2026-12-03: HTTP 200, ~590ms search / ~415ms extract.)
     - Note: `https://hades2.wiki.gg/api.php` returned HTTP 401 (bot gate) and
       `https://hades.wiki.gg/api.php` returned empty search hits during probing;
       custom/mirror endpoints remain configurable via `DEFAULT_MEDIAWIKI_ENDPOINTS`,
       `H2T_WIKI_ENDPOINTS`, or explicit `providers=[...]`.
  2. `CustomSearchProvider` plugin slot for optional user-configured search/proxy APIs.
  3. `OfflineFallbackProvider` built-in static quick-reference fallback so network
     failures, timeouts, or HTTP 429/500 degrade gracefully without ever raising.
- Bilingual (zh-CN / EN) and internal game ID query normalization (`DemeterWeaponBoon`,
  `赫卡忒`, `Chronos`, `巫师法杖`, etc.) with optional local `Content/Game/Text` sjson
  enrichment (completely self-contained when the game directory is absent).
- Two-level cache (in-memory LRU + SQLite disk cache, 7-day default TTL, never touches
  `Saved Games`), in-flight coalescing, hard HTTP timeouts, token-bucket rate limiting,
  and non-blocking `events[]` push protocol (`kind="guide_result"`).
"""

from __future__ import annotations

import argparse
import hashlib
import html
import json
import os
import queue
import re
import sqlite3
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid
from collections import OrderedDict
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Callable, Iterable, Protocol

# --------------------------------------------------------- Endpoint Defaults --

# Empirically probed 2026-12-03:
#   - https://hades.fandom.com/api.php  -> HTTP 200 (~497ms search, ~280ms extract, rich Hades II pages)
#   - https://hades2.fandom.com/api.php -> HTTP 200 (~590ms search, ~415ms extract, mirror)
#   - https://hades2.wiki.gg/api.php    -> HTTP 401 Unauthorized (bot protection)
#   - https://hades.wiki.gg/api.php     -> HTTP 200 but empty search hits
#   - https://hades2.miraheze.org/w/api.php -> HTTP 404 Not Found
DEFAULT_MEDIAWIKI_ENDPOINTS: tuple[tuple[str, str], ...] = (
    ("hades_wiki", "https://hades.fandom.com/api.php"),
    ("hades2_fandom_mirror", "https://hades2.fandom.com/api.php"),
)

DEFAULT_USER_AGENT = (
    "Hades2Together-AgentPlayer/1.0 (+https://github.com/MuGdxy/Hades2Together) python-urllib"
)
DEFAULT_TIMEOUT_SEC: float = 6.0
DEFAULT_TTL_SEC: float = 7.0 * 24.0 * 3600.0
DEFAULT_MAX_SUMMARY_CHARS: int = 900
DEFAULT_MAX_WORKERS: int = 2
DEFAULT_MEMORY_CACHE_SIZE: int = 256
DEFAULT_RATE_LIMIT_PER_SEC: float = 0.5
DEFAULT_RATE_LIMIT_BURST: int = 4
DEFAULT_MAX_SESSION_QUERIES: int = 60

VALID_TOPICS: tuple[str, ...] = ("boon", "boss", "weapon", "duo", "mechanic", "general")

# ---------------------------------------------------- Bilingual Alias Tables --

# Internal game IDs (Trait/Enemy/Weapon) -> canonical English wiki search term
INTERNAL_ID_ALIASES: dict[str, tuple[str, str]] = {
    # Demeter boons
    "demeterweaponboon": ("Ice Strike Demeter Boons Hades II", "boon"),
    "demeterspecialboon": ("Ice Flourish Demeter Boons Hades II", "boon"),
    "demetercastboon": ("Arctic Ring Demeter Boons Hades II", "boon"),
    "demetersprintboon": ("Frigid Rush Demeter Boons Hades II", "boon"),
    "demetermanaboon": ("Tranquil Gain Demeter Boons Hades II", "boon"),
    # Apollo boons
    "apolloweaponboon": ("Nova Strike Apollo Boons Hades II", "boon"),
    "apollospecialboon": ("Nova Flourish Apollo Boons Hades II", "boon"),
    "apollocastboon": ("Solar Ring Apollo Boons Hades II", "boon"),
    "apollosprintboon": ("Blinding Rush Apollo Boons Hades II", "boon"),
    "apollomanaboon": ("Lucid Gain Apollo Boons Hades II", "boon"),
    # Zeus boons
    "zeusweaponboon": ("Heaven Strike Zeus Boons Hades II", "boon"),
    "zeusspecialboon": ("Heaven Flourish Zeus Boons Hades II", "boon"),
    "zeuscastboon": ("Storm Ring Zeus Boons Hades II", "boon"),
    "zeussprintboon": ("Thunder Rush Zeus Boons Hades II", "boon"),
    "zeusmanaboon": ("Ionic Gain Zeus Boons Hades II", "boon"),
    # Poseidon boons
    "poseidonweaponboon": ("Wave Strike Poseidon Boons Hades II", "boon"),
    "poseidonspecialboon": ("Wave Flourish Poseidon Boons Hades II", "boon"),
    "poseidoncastboon": ("Geyser Spout Poseidon Boons Hades II", "boon"),
    "poseidonsprintboon": ("Breaker Rush Poseidon Boons Hades II", "boon"),
    "poseidonmanaboon": ("Fluid Gain Poseidon Boons Hades II", "boon"),
    # Aphrodite boons
    "aphroditeweaponboon": ("Flutter Strike Aphrodite Boons Hades II", "boon"),
    "aphroditespecialboon": ("Flutter Flourish Aphrodite Boons Hades II", "boon"),
    "aphroditecastboon": ("Rapture Ring Aphrodite Boons Hades II", "boon"),
    "aphroditesprintboon": ("Passion Rush Aphrodite Boons Hades II", "boon"),
    "aphroditemanaboon": ("Glamour Gain Aphrodite Boons Hades II", "boon"),
    # Hephaestus boons
    "hephaestusweaponboon": ("Volcanic Strike Hephaestus Boons Hades II", "boon"),
    "hephaestusspecialboon": ("Volcanic Flourish Hephaestus Boons Hades II", "boon"),
    "hephaestuscastboon": ("Anvil Ring Hephaestus Boons Hades II", "boon"),
    "hephaestussprintboon": ("Smithy Rush Hephaestus Boons Hades II", "boon"),
    "hephaestusmanaboon": ("Fixed Gain Hephaestus Boons Hades II", "boon"),
    # Hestia boons
    "hestiaweaponboon": ("Flame Strike Hestia Boons Hades II", "boon"),
    "hestiaspecialboon": ("Flame Flourish Hestia Boons Hades II", "boon"),
    "hestiacastboon": ("Smolder Ring Hestia Boons Hades II", "boon"),
    "hestiasprintboon": ("Soot Sprint Hestia Boons Hades II", "boon"),
    "hestiamanaboon": ("Hearth Gain Hestia Boons Hades II", "boon"),
    # Hera boons
    "heraweaponboon": ("Sworn Strike Hera Boons Hades II", "boon"),
    "heraspecialboon": ("Sworn Flourish Hera Boons Hades II", "boon"),
    "heracastboon": ("Engagement Ring Hera Boons Hades II", "boon"),
    "herasprintboon": ("Nexus Rush Hera Boons Hades II", "boon"),
    "heramanaboon": ("Born Gain Hera Boons Hades II", "boon"),
    # Ares boons
    "aresweaponboon": ("Vicious Strike Ares Boons Hades II", "boon"),
    "aresspecialboon": ("Vicious Flourish Ares Boons Hades II", "boon"),
    # Boss internal enemy IDs
    "hecate": ("Hecate", "boss"),
    "scylla": ("Scylla and the Sirens", "boss"),
    "sirendrummer": ("Scylla and the Sirens", "boss"),
    "sirenkeytarist": ("Scylla and the Sirens", "boss"),
    "infestedcerberus": ("Cerberus", "boss"),
    "cerberus": ("Cerberus", "boss"),
    "chronos": ("Chronos", "boss"),
    "polyphemus": ("Polyphemus", "boss"),
    "eris": ("Eris", "boss"),
    "prometheus": ("Prometheus", "boss"),
    "typhonhead": ("Typhon", "boss"),
    "typhon": ("Typhon", "boss"),
    "zagreus": ("Zagreus", "boss"),
    # Weapons internal IDs
    "weaponstaffswing": ("Witch's Staff", "weapon"),
    "weapondagger": ("Sister Blades", "weapon"),
    "weapontorch": ("Umbral Flames", "weapon"),
    "weaponaxe": ("Moonstone Axe", "weapon"),
    "weaponlob": ("Argent Skull", "weapon"),
    "weaponsuit": ("Black Coat", "weapon"),
}

# Chinese phrase -> English replacement (longest phrases checked first)
ZH_EN_TERM_MAP: dict[str, str] = {
    # Bosses
    "赫卡忒": "Hecate",
    "斯库拉与塞壬": "Scylla and the Sirens",
    "斯库拉": "Scylla and the Sirens",
    "塞壬": "Scylla and the Sirens",
    "刻耳柏洛斯": "Cerberus",
    "三头犬": "Cerberus",
    "时间泰坦": "Chronos",
    "克洛诺斯": "Chronos",
    "波吕斐摩斯": "Polyphemus",
    "独眼巨人": "Polyphemus",
    "厄里斯": "Eris",
    "普罗米修斯": "Prometheus",
    "提丰": "Typhon",
    "扎格列欧斯": "Zagreus",
    # Gods & NPCs
    "阿波罗": "Apollo",
    "德墨忒尔": "Demeter",
    "宙斯": "Zeus",
    "波塞冬": "Poseidon",
    "阿芙洛狄忒": "Aphrodite",
    "赫菲斯托斯": "Hephaestus",
    "赫斯提亚": "Hestia",
    "赫拉": "Hera",
    "赫尔墨斯": "Hermes",
    "阿瑞斯": "Ares",
    "塞勒涅": "Selene",
    "雅典娜": "Athena",
    "阿尔忒弥斯": "Artemis",
    "狄俄尼索斯": "Dionysus",
    "卡俄斯": "Chaos",
    "混沌": "Chaos",
    "卡戎": "Charon",
    "墨利诺厄": "Melinoe",
    # Specific common Boons
    "冰霜打击": "Ice Strike",
    "冰霜盛放": "Ice Flourish",
    "极寒法环": "Arctic Ring",
    "光耀打击": "Nova Strike",
    "光耀盛放": "Nova Flourish",
    "烈阳法环": "Solar Ring",
    "雷霆打击": "Heaven Strike",
    "雷霆盛放": "Heaven Flourish",
    "海浪打击": "Wave Strike",
    "海浪盛放": "Wave Flourish",
    "心动打击": "Flutter Strike",
    "火山打击": "Volcanic Strike",
    "灼烧打击": "Flame Strike",
    "誓言打击": "Sworn Strike",
    # Weapons & Aspects
    "巫师法杖": "Witch's Staff",
    "女巫法杖": "Witch's Staff",
    "法杖": "Witch's Staff",
    "姊妹双刃": "Sister Blades",
    "双刃": "Sister Blades",
    "双刀": "Sister Blades",
    "暗影火炬": "Umbral Flames",
    "幽冥火炬": "Umbral Flames",
    "火炬": "Umbral Flames",
    "月石战斧": "Moonstone Axe",
    "战斧": "Moonstone Axe",
    "银白颅骨": "Argent Skull",
    "颅骨": "Argent Skull",
    "暗黑战衣": "Black Coat",
    "黑衣": "Black Coat",
    "武器面相": "Aspects",
    "面相": "Aspect",
    # Mechanics & Boon categories
    "双重祝福": "Duo Boons",
    "双神祝福": "Duo Boons",
    "传奇祝福": "Legendary Boons",
    "阿卡那牌": "Arcana Cards",
    "阿卡那": "Arcana Cards",
    "秘术牌": "Arcana Cards",
    "代达罗斯之锤": "Daedalus Hammer",
    "无形誓言": "Oath of the Unseen",
    "信物": "Keepsakes",
    "魔宠": "Animal Familiars",
    "使魔": "Animal Familiars",
    "月咒": "Hex",
    "法阵": "Cast",
    "祝福": "Boons",
    "前置条件": "Prerequisites",
    "前置": "Prerequisites",
    "阶段": "Phases",
    "机制": "Mechanics",
    "攻略": "Strategy",
    "打法": "Combat",
    "厄瑞波斯": "Erebus",
    "俄刻阿诺斯": "Oceanus",
    "哀悼原野": "Fields of Mourning",
    "塔耳塔洛斯": "Tartarus",
    "艾菲拉城": "City of Ephyra",
    "奥林匹斯": "Olympus",
}

BOSS_KEYWORDS: frozenset[str] = frozenset(
    {
        "hecate",
        "scylla",
        "sirens",
        "cerberus",
        "chronos",
        "polyphemus",
        "eris",
        "prometheus",
        "typhon",
        "zagreus",
    }
)
WEAPON_KEYWORDS: frozenset[str] = frozenset(
    {
        "witch's staff",
        "sister blades",
        "umbral flames",
        "moonstone axe",
        "argent skull",
        "black coat",
        "aspect",
        "aspects",
        "daedalus hammer",
    }
)
GOD_KEYWORDS: frozenset[str] = frozenset(
    {
        "apollo",
        "demeter",
        "zeus",
        "poseidon",
        "aphrodite",
        "hephaestus",
        "hestia",
        "hera",
        "hermes",
        "ares",
        "selene",
        "athena",
        "artemis",
        "dionysus",
        "chaos",
    }
)

# Built-in concise offline fallback knowledge (pure gameplay reference, zero cheats)
OFFLINE_KNOWLEDGE: dict[str, dict[str, str]] = {
    "hecate": {
        "title": "Hecate (Offline Quick Guide)",
        "summary": (
            "Erebus Guardian (3 phases, invulnerable phase transitions at ~66% and ~33% HP). "
            "Phase 1: expanding/retracting flame ring (dash through the ring edge), twin torch sweeps, "
            "and lunar crescents. Phase 1->2 transition summons witches and sends a homing sheep-morph orb "
            "(keep dashing behind pillars/away to avoid turning into a sheep). "
            "Phase 2 adds Dark Side clones (only the real Hecate takes damage / casts full pattern) and triple wave fans. "
            "Tip: save Cast for add waves and dash perpendicularly through flame rings."
        ),
    },
    "scylla": {
        "title": "Scylla and the Sirens (Offline Quick Guide)",
        "summary": (
            "Oceanus Guardian trio: Scylla (vocals/clamshell), Roxy (drummer, stationary AoE circles), "
            "and Jetty (keytarist, fast dashes and shockwaves). Focus down Roxy first to stop persistent floor hazards, "
            "or Jetty to reduce dash pressure; Scylla's clam closes from the front so flank her from behind. "
            "Phase 2 highlights one Featured Artist with empowered attacks—re-prioritize or respect their upgraded AoE."
        ),
    },
    "cerberus": {
        "title": "Infernal Cerberus (Offline Quick Guide)",
        "summary": (
            "Fields of Mourning Guardian (2 phases). Heavy telegraphed paw slams, magma fissures, and sweeping breath beams. "
            "Stay behind or beside his flanks during breath sweeps, dash out of expanding ground eruptions, "
            "and clear the mid-fight burrowing add wave before re-engaging."
        ),
    },
    "chronos": {
        "title": "Chronos, Titan of Time (Offline Quick Guide)",
        "summary": (
            "Tartarus Final Boss (2 phases). Phase 1: scythe boomerang throws, suction vortexes, time-stop bubbles "
            "(touching freezes you), and hourglass adds that heal him if ignored—burst hourglasses promptly. "
            "Phase 2: clock-face arena with sweeping clock hands and instant-kill arena wipes; immediately stand inside "
            "the single glowing safe circle (numbered/lit zone) until the blast resolves, then punish."
        ),
    },
    "polyphemus": {
        "title": "Polyphemus (Offline Quick Guide)",
        "summary": (
            "City of Ephyra Guardian. Blind Cyclops who tracks sound/proximity; uses massive leaping shockwave rings "
            "(dash inward over the shockwave), boulder tosses, and grab-bite attempts (dash away when he lunges). "
            "Avoid waking sleeping sheep needlessly; punish his long recovery windows after jumps."
        ),
    },
    "eris": {
        "title": "Eris, Strife Incarnate (Offline Quick Guide)",
        "summary": (
            "Rift of Thessaly Guardian. Wields Rail of Adamant with shotgun spreads, sniper beams, and oil/bomb AoEs. "
            "She buffs her own damage each phase (100%+); hug cover pillars to break line-of-sight on sniper locks "
            "and stay close behind her back during shotgun bursts."
        ),
    },
    "prometheus": {
        "title": "Prometheus (Offline Quick Guide)",
        "summary": (
            "Mount Olympus Guardian. Martial flame combos, leaping kicks, and eagle dive assists. "
            "Mid-fight he launches full-arena flame lane memory waves (3 lanes): watch the preview highlights "
            "and move into the unlit safe lane in sequence (3 waves first transition, 5 waves second transition)."
        ),
    },
    "typhon": {
        "title": "Typhon (Offline Quick Guide)",
        "summary": (
            "Summit Final Boss (fixed top-of-arena titan with hidden HP bar). Telegraphed chin slams, tongue/beam sweeps, "
            "cyclone projectiles, and spawning brood eggs (destroy eggs fast before they hatch). "
            "Burst his head between slams and keep lateral spacing for sweeping laser beams."
        ),
    },
    "demeter": {
        "title": "Demeter Boons (Offline Quick Guide)",
        "summary": (
            "Specializes in Freeze (2s crowd control, 10s per-foe cooldown) and Cyclone (slows foes & enemy projectiles). "
            "Core slots: Ice Strike (Attack), Ice Flourish (Special), Arctic Ring (Cast), Frigid Rush (Sprint), "
            "Tranquil Gain (Magick). Strong defensive control; pairs well with Apollo (Tropical Cyclone / Freezer Burn-style control) "
            "and Hestia (Freezer Burn consumes Scorch on Freeze for burst)."
        ),
    },
    "apollo": {
        "title": "Apollo Boons (Offline Quick Guide)",
        "summary": (
            "Specializes in large AoE scaling and Daze (enemy attacks have a chance to miss). "
            "Core slots: Nova Strike (larger Attack + %dmg), Nova Flourish (larger Special + %dmg), "
            "Solar Ring (expanding Cast burst), Blinding Rush (Sprint + Daze), Lucid Gain (Magick inside Cast). "
            "Great generalist opener for Staff and Axe."
        ),
    },
    "duo boons": {
        "title": "Duo Boons Prerequisites (Offline Quick Guide)",
        "summary": (
            "Duo Boons require holding at least one qualifying core/status Boon from each of the two Olympian gods "
            "(typically Attack, Special, Cast, Sprint, or Magick Gain). Boost Duo odds via the Queen/Origination Arcana "
            "and god Keepsakes. Examples: Demeter+Hestia (Freezer Burn), Zeus+Aphrodite (Romantic Spark), "
            "Apollo+Demeter (Tropical Cyclone), Poseidon+Hestia (Scalding Vapor)."
        ),
    },
    "witch's staff": {
        "title": "Witch's Staff (Offline Quick Guide)",
        "summary": (
            "Descura: balanced mid-range melee Attack + long-range Special bolts; Omega Attack fires a heavy line wave, "
            "Omega Special launches an explosive orb. Aspects: Melinoe (faster Omega channel), Circe (serenity boost), "
            "Momus (repeats Omega moves at cast site). Strong with Apollo/Demeter/Zeus."
        ),
    },
    "sister blades": {
        "title": "Sister Blades (Offline Quick Guide)",
        "summary": (
            "Lim & Oros: fast close-range slashes, backstab synergy, and fan-of-knives Special. "
            "Omega Attack teleports behind target for burst. Aspects: Melinoe (backstab dmg), Artemis (parry/riposte), "
            "Pan (Special blades home into foes inside your Cast). Great with Aphrodite/Poseidon/Hestia."
        ),
    },
    "arcana cards": {
        "title": "Arcana Cards (Offline Quick Guide)",
        "summary": (
            "Passive meta-build deck equipped at the Altar of Ashes using Grasp limit. Key staples: "
            "The Sorceress (Omega channel speed), The Titan (+HP/Magick), The Furies (+dmg in Cast), "
            "Origination (+dmg when foes have 2+ Curses), Death Defiance / Strength (survivability), "
            "and The Champions/Fates (reroll dice)."
        ),
    },
}

# ------------------------------------------------------- Data Structures --


@dataclass(frozen=True)
class NormalizedQuery:
    raw_query: str
    normalized_query: str
    search_query: str
    topic: str
    cache_key: str
    detected_entities: tuple[str, ...] = ()


@dataclass
class WikiLookupResult:
    ok: bool
    source: str
    title: str = ""
    url: str = ""
    summary: str = ""
    cached: bool = False
    latency_ms: float = 0.0
    error: str = ""
    fallback: bool = False


class WikiProvider(Protocol):
    name: str

    def lookup(self, query: NormalizedQuery, timeout_sec: float) -> WikiLookupResult | None: ...


# ------------------------------------------- Optional Local Game Text Loader --

_SJSON_ENTRY_RE = re.compile(
    r'Id\s*=\s*"([^"]+)"[^{}]*?DisplayName\s*=\s*"((?:[^"\\]|\\.)*)"',
    re.DOTALL,
)
_GAME_MARKUP_RE = re.compile(r"\{[^{}]*\}")


def _clean_game_display_name(raw: str) -> str:
    text = raw.replace('\\"', '"').replace("\\n", " ")
    text = _GAME_MARKUP_RE.sub("", text)
    return " ".join(text.split()).strip()


def load_game_text_aliases(
    game_text_dir: str | Path | None,
) -> tuple[dict[str, str], dict[str, str]]:
    """Optionally load `(id_to_en, zh_to_en)` from Hades II `Content/Game/Text/`.

    Returns `({}, {})` cleanly if the directory does not exist or cannot be read.
    Never modifies any game files.
    """
    if not game_text_dir:
        return {}, {}
    root = Path(game_text_dir)
    if not root.is_dir():
        return {}, {}

    en_file = root / "en" / "TraitText.en.sjson"
    zh_file = root / "zh-CN" / "TraitText.zh-CN.sjson"
    if not en_file.is_file():
        return {}, {}

    id_to_en: dict[str, str] = {}
    zh_to_en: dict[str, str] = {}
    try:
        en_raw = en_file.read_text(encoding="utf-8", errors="ignore")
        for m in _SJSON_ENTRY_RE.finditer(en_raw):
            tid = m.group(1).strip()
            name = _clean_game_display_name(m.group(2))
            if tid and name and len(name) <= 48 and not tid.startswith("TraitLevel_"):
                id_to_en[tid.lower()] = name
    except OSError:
        return {}, {}

    if zh_file.is_file():
        try:
            zh_raw = zh_file.read_text(encoding="utf-8", errors="ignore")
            for m in _SJSON_ENTRY_RE.finditer(zh_raw):
                tid = m.group(1).strip().lower()
                zh_name = _clean_game_display_name(m.group(2))
                en_name = id_to_en.get(tid)
                if zh_name and en_name and len(zh_name) <= 32:
                    zh_to_en.setdefault(zh_name, en_name)
        except OSError:
            pass

    return id_to_en, zh_to_en


# ------------------------------------------------------ Query Normalization --

_CAMEL_SPLIT_RE = re.compile(r"(?<=[a-z0-9])(?=[A-Z])|(?<=[A-Z])(?=[A-Z][a-z])")
_WHITESPACE_RE = re.compile(r"\s+")
_PUNCT_STRIP_RE = re.compile(r"[\s\-_/:;,!?()\[\]【】《》“”\"'。，！？、]+")


def normalize_topic(topic: str | None) -> str:
    raw = str(topic or "").strip().lower()
    if raw in VALID_TOPICS:
        return raw
    aliases = {
        "boons": "boon",
        "god": "boon",
        "trait": "boon",
        "bosses": "boss",
        "guardian": "boss",
        "enemy": "boss",
        "weapons": "weapon",
        "aspect": "weapon",
        "aspects": "weapon",
        "duos": "duo",
        "legendary": "duo",
        "synergy": "duo",
        "mechanics": "mechanic",
        "arcana": "mechanic",
        "keepsake": "mechanic",
    }
    return aliases.get(raw, "general")


def _expand_camel_id(token: str) -> str:
    if "_" in token:
        parts = [p for p in token.split("_") if p]
        if len(parts) >= 2:
            return " ".join(_CAMEL_SPLIT_RE.sub(" ", p) for p in parts)
    if re.search(r"[a-z][A-Z]", token):
        return _CAMEL_SPLIT_RE.sub(" ", token)
    return token


def normalize_query(
    query: str,
    topic: str = "general",
    *,
    extra_id_to_en: dict[str, str] | None = None,
    extra_zh_to_en: dict[str, str] | None = None,
) -> NormalizedQuery:
    """Normalize Chinese/English/internal-ID queries into canonical English search terms."""
    raw = " ".join(str(query or "").strip().split())
    norm_topic = normalize_topic(topic)
    if not raw:
        return NormalizedQuery("", "", "", norm_topic, "")

    inferred_topic = norm_topic
    compact_lower = re.sub(r"[^a-z0-9]", "", raw.lower())
    work = raw

    # 1. Exact internal ID match (built-in or optional game text)
    if compact_lower in INTERNAL_ID_ALIASES:
        mapped_text, mapped_topic = INTERNAL_ID_ALIASES[compact_lower]
        work = mapped_text
        if inferred_topic == "general":
            inferred_topic = mapped_topic
    elif extra_id_to_en and raw.lower() in extra_id_to_en:
        work = extra_id_to_en[raw.lower()]
        if inferred_topic == "general" and raw.lower().endswith("boon"):
            inferred_topic = "boon"
    else:
        # 2. Replace game-text Chinese names first (if provided), then built-in ZH->EN dictionary
        if extra_zh_to_en:
            for zh_k in sorted(extra_zh_to_en.keys(), key=len, reverse=True):
                if zh_k in work:
                    work = work.replace(zh_k, f" {extra_zh_to_en[zh_k]} ")
        for zh_k in sorted(ZH_EN_TERM_MAP.keys(), key=len, reverse=True):
            if zh_k in work:
                work = work.replace(zh_k, f" {ZH_EN_TERM_MAP[zh_k]} ")

        # 3. Expand embedded internal trait IDs or CamelCase identifiers
        tokens = work.split()
        expanded_tokens: list[str] = []
        for tok in tokens:
            tok_key = re.sub(r"[^a-z0-9]", "", tok.lower())
            if tok_key in INTERNAL_ID_ALIASES:
                mapped_text, mapped_topic = INTERNAL_ID_ALIASES[tok_key]
                expanded_tokens.append(mapped_text)
                if inferred_topic == "general":
                    inferred_topic = mapped_topic
            elif extra_id_to_en and tok.lower() in extra_id_to_en:
                expanded_tokens.append(extra_id_to_en[tok.lower()])
            else:
                expanded_tokens.append(_expand_camel_id(tok))
        work = " ".join(expanded_tokens)

    # Deduplicate adjacent repeated words while preserving order
    dedup_words: list[str] = []
    seen_lower: set[str] = set()
    for w in _WHITESPACE_RE.split(work.strip()):
        wl = w.lower()
        if wl and wl not in seen_lower:
            seen_lower.add(wl)
            dedup_words.append(w)
    normalized_text = " ".join(dedup_words).strip()
    lower_norm = normalized_text.lower()

    # Detect entities & refine topic if still "general"
    entities: list[str] = []
    for kw in sorted(BOSS_KEYWORDS):
        if kw in lower_norm:
            entities.append(kw)
    for kw in sorted(WEAPON_KEYWORDS):
        if kw in lower_norm:
            entities.append(kw)
    for kw in sorted(GOD_KEYWORDS):
        if kw in lower_norm:
            entities.append(kw)

    if inferred_topic == "general":
        if "duo" in lower_norm or "legendary" in lower_norm:
            inferred_topic = "duo"
        elif any(b in lower_norm for b in BOSS_KEYWORDS):
            inferred_topic = "boss"
        elif any(w in lower_norm for w in WEAPON_KEYWORDS):
            inferred_topic = "weapon"
        elif "boon" in lower_norm or any(g in lower_norm for g in GOD_KEYWORDS):
            inferred_topic = "boon"
        elif any(m in lower_norm for m in ("arcana", "keepsake", "oath", "familiar", "hex", "cast")):
            inferred_topic = "mechanic"

    # Build topic-optimized MediaWiki search query
    search_parts = [normalized_text]
    if inferred_topic == "boss" and "combat" not in lower_norm:
        search_parts.append("Combat")
    elif inferred_topic == "duo" and "duo" not in lower_norm:
        search_parts.append("Duo Boons")
    elif inferred_topic == "boon" and "boon" not in lower_norm:
        search_parts.append("Boons")
    if "hades ii" not in lower_norm and "hades 2" not in lower_norm:
        search_parts.append("Hades II")
    search_query = " ".join(p for p in search_parts if p).strip()

    # Canonical cache key (invariant to casing, whitespace, Chinese vs English equivalent)
    key_stem = _PUNCT_STRIP_RE.sub(" ", lower_norm).strip()
    cache_key = f"{inferred_topic}:{key_stem}"

    return NormalizedQuery(
        raw_query=raw,
        normalized_query=normalized_text,
        search_query=search_query,
        topic=inferred_topic,
        cache_key=cache_key,
        detected_entities=tuple(entities),
    )


# -------------------------------------------- Text Cleaning & Budget Trimming --

_SCRIPT_STYLE_RE = re.compile(r"<(script|style|noscript|table)[^>]*>.*?</\1>", re.IGNORECASE | re.DOTALL)
_HTML_TAG_RE = re.compile(r"<[^>]+>")
_WIKI_TEMPLATE_RE = re.compile(r"\{\{[^{}]*\}\}")
_WIKI_FILE_RE = re.compile(r"\[\[(?:File|Image|Category):[^\]]+\]\]", re.IGNORECASE)
_WIKI_LINK_RE = re.compile(r"\[\[(?:[^|\]]*\|)?([^\]]+)\]\]")
_EDIT_MARKER_RE = re.compile(r"\[\s*(?:edit|citation needed|\d+)\s*\]", re.IGNORECASE)
_CONTROL_EMOJI_RE = re.compile(
    r"[\x00-\x08\x0b\x0c\x0e-\x1f\x7f\u200b-\u200f\ufeff\U00010000-\U0010ffff]"
)
_SECTION_HEADING_RE = re.compile(r"^(={2,4})\s*(.+?)\s*\1\s*$")

TOPIC_SECTION_PRIORITIES: dict[str, tuple[str, ...]] = {
    "boss": ("combat", "phase", "attack", "mechanic", "strategy", "tip", "vow of rivals", "battle"),
    "boon": ("hades ii", "boon", "effect", "requirement", "prerequisite", "duo", "legendary", "mechanic", "upgrade"),
    "duo": ("requirement", "prerequisite", "duo", "effect", "boon", "hades ii", "synergy"),
    "weapon": ("aspect", "attack", "special", "omega", "upgrade", "hammer", "mechanic", "strategy", "hades ii"),
    "mechanic": ("mechanic", "effect", "card", "list", "strategy", "upgrade", "requirement", "hades ii"),
    "general": ("hades ii", "mechanic", "combat", "boon", "effect", "requirement", "strategy", "aspect"),
}

IGNORED_SECTIONS: frozenset[str] = frozenset(
    {
        "gallery",
        "quotes",
        "trivia",
        "references",
        "external links",
        "see also",
        "patch history",
        "navigation",
        "relationships",
        "codex entry",
        "affinity",
    }
)


def clean_wiki_text(raw_text: str) -> str:
    """Strip HTML tags, wiki templates/categories, citation noise, and control/emoji chars."""
    if not raw_text:
        return ""
    text = str(raw_text)
    if "<" in text and ">" in text:
        text = _SCRIPT_STYLE_RE.sub(" ", text)
        text = re.sub(r"</?(?:p|div|br|li|tr|h[1-6])[^>]*>", "\n", text, flags=re.IGNORECASE)
        text = _HTML_TAG_RE.sub(" ", text)
    text = html.unescape(text)
    # Remove nested MediaWiki templates up to 3 levels
    for _ in range(3):
        updated = _WIKI_TEMPLATE_RE.sub(" ", text)
        if updated == text:
            break
        text = updated
    text = _WIKI_FILE_RE.sub(" ", text)
    text = _WIKI_LINK_RE.sub(r"\1", text)
    text = _EDIT_MARKER_RE.sub("", text)
    text = _CONTROL_EMOJI_RE.sub("", text)

    lines: list[str] = []
    for line in text.splitlines():
        cleaned = " ".join(line.split()).strip()
        if cleaned:
            lines.append(cleaned)
    return "\n".join(lines)


def _truncate_clean(text: str, max_chars: int) -> str:
    if max_chars <= 0 or len(text) <= max_chars:
        return text
    if max_chars <= 4:
        return text[:max_chars]
    budget = max_chars - 3
    cut = text[:budget]
    # Prefer cutting at sentence boundary or whitespace
    for sep in (". ", "。", "; ", "\n", " "):
        idx = cut.rfind(sep)
        if idx >= int(budget * 0.65):
            cut = cut[: idx + (1 if sep in ("。",) else 0)].rstrip()
            break
    return cut.rstrip(" ,;:-.") + "..."


def extract_relevant_summary(
    raw_text: str,
    topic: str = "general",
    max_chars: int = DEFAULT_MAX_SUMMARY_CHARS,
) -> str:
    """Clean MediaWiki text, prioritize gameplay-critical sections, and trim to token budget."""
    cleaned = clean_wiki_text(raw_text)
    if not cleaned:
        return ""

    # Parse into (heading, body) sections
    sections: list[tuple[str, list[str]]] = [("", [])]
    for line in cleaned.splitlines():
        m = _SECTION_HEADING_RE.match(line)
        if m:
            heading = m.group(2).strip()
            sections.append((heading, []))
        else:
            sections[-1][1].append(line)

    intro_text = " ".join(sections[0][1]).strip()
    priorities = TOPIC_SECTION_PRIORITIES.get(normalize_topic(topic), TOPIC_SECTION_PRIORITIES["general"])

    scored: list[tuple[int, int, str, str]] = []
    for idx, (heading, body_lines) in enumerate(sections[1:], start=1):
        body = " ".join(body_lines).strip()
        if not body:
            continue
        hl = heading.lower()
        if any(ign in hl for ign in IGNORED_SECTIONS):
            continue
        score = 0
        for rank, kw in enumerate(priorities):
            if kw in hl:
                score = max(score, 100 - rank * 5)
        scored.append((score, -idx, heading, body))

    # Keep highest-scoring gameplay sections first, preserving intro context
    scored.sort(key=lambda item: (item[0], item[1]), reverse=True)

    chunks: list[str] = []
    remaining = max_chars
    if intro_text:
        intro_cap = max(240, int(max_chars * 0.45)) if scored else max_chars
        intro_piece = _truncate_clean(intro_text, min(intro_cap, remaining))
        chunks.append(intro_piece)
        remaining -= len(intro_piece) + 1

    for score, _neg_idx, heading, body in scored:
        if remaining < 60:
            break
        # Prefer matched sections; fall back to early non-ignored sections if intro was short
        if score == 0 and len("\n".join(chunks)) >= int(max_chars * 0.6):
            continue
        block = f"[{heading}] {body}"
        if len(block) > remaining:
            block = _truncate_clean(block, remaining)
        chunks.append(block)
        remaining -= len(block) + 1

    combined = "\n".join(chunks).strip()
    return _truncate_clean(combined, max_chars)


# ---------------------------------------------- Two-Level Cache (LRU + SQLite) -


def default_wiki_cache_dir() -> Path:
    env_dir = os.environ.get("H2T_WIKI_CACHE_DIR")
    if env_dir:
        return Path(env_dir)
    agent_tmp = os.environ.get("AGENT_SERVER_TMP")
    if agent_tmp:
        return Path(agent_tmp) / "h2t-wiki-cache"
    return Path(os.environ.get("TEMP", ".")) / "h2t-wiki-cache"


class TwoLevelWikiCache:
    """Thread-safe L1 memory LRU + L2 SQLite disk cache with TTL expiration."""

    def __init__(
        self,
        cache_dir: str | Path | None = None,
        *,
        ttl_sec: float = DEFAULT_TTL_SEC,
        memory_max_entries: int = DEFAULT_MEMORY_CACHE_SIZE,
    ) -> None:
        self.ttl_sec = max(1.0, float(ttl_sec))
        self.memory_max_entries = max(8, int(memory_max_entries))
        self._lock = threading.RLock()
        self._mem: OrderedDict[str, tuple[float, dict[str, Any]]] = OrderedDict()
        self.db_path: Path | None = None
        self._conn: sqlite3.Connection | None = None

        if cache_dir is not None:
            root = Path(cache_dir)
            root.mkdir(parents=True, exist_ok=True)
            self.db_path = root / "wiki_cache.sqlite3"
            self._conn = sqlite3.connect(str(self.db_path), check_same_thread=False)
            self._conn.execute(
                """
                CREATE TABLE IF NOT EXISTS wiki_cache (
                    cache_key TEXT PRIMARY KEY,
                    payload_json TEXT NOT NULL,
                    expires_at REAL NOT NULL,
                    updated_at REAL NOT NULL
                )
                """
            )
            self._conn.commit()

    def get(self, cache_key: str, now: float | None = None) -> dict[str, Any] | None:
        if not cache_key:
            return None
        ts = time.time() if now is None else float(now)
        with self._lock:
            mem_hit = self._mem.get(cache_key)
            if mem_hit is not None:
                exp, payload = mem_hit
                if exp > ts:
                    self._mem.move_to_end(cache_key)
                    return dict(payload)
                del self._mem[cache_key]

            if self._conn is not None:
                row = self._conn.execute(
                    "SELECT payload_json, expires_at FROM wiki_cache WHERE cache_key = ?",
                    (cache_key,),
                ).fetchone()
                if row is not None:
                    raw_json, exp = row
                    if float(exp) > ts:
                        try:
                            payload = json.loads(raw_json)
                            if isinstance(payload, dict):
                                self._put_mem(cache_key, payload, float(exp))
                                return dict(payload)
                        except json.JSONDecodeError:
                            pass
                    else:
                        self._conn.execute("DELETE FROM wiki_cache WHERE cache_key = ?", (cache_key,))
                        self._conn.commit()
        return None

    def put(self, cache_key: str, payload: dict[str, Any], now: float | None = None) -> None:
        if not cache_key or not isinstance(payload, dict):
            return
        ts = time.time() if now is None else float(now)
        exp = ts + self.ttl_sec
        stored = dict(payload)
        with self._lock:
            self._put_mem(cache_key, stored, exp)
            if self._conn is not None:
                raw_json = json.dumps(stored, ensure_ascii=False, separators=(",", ":"))
                self._conn.execute(
                    """
                    INSERT INTO wiki_cache (cache_key, payload_json, expires_at, updated_at)
                    VALUES (?, ?, ?, ?)
                    ON CONFLICT(cache_key) DO UPDATE SET
                        payload_json = excluded.payload_json,
                        expires_at = excluded.expires_at,
                        updated_at = excluded.updated_at
                    """,
                    (cache_key, raw_json, exp, ts),
                )
                self._conn.commit()

    def _put_mem(self, cache_key: str, payload: dict[str, Any], exp: float) -> None:
        self._mem[cache_key] = (exp, payload)
        self._mem.move_to_end(cache_key)
        while len(self._mem) > self.memory_max_entries:
            self._mem.popitem(last=False)

    def clear_memory(self) -> None:
        with self._lock:
            self._mem.clear()

    def close(self) -> None:
        with self._lock:
            if self._conn is not None:
                try:
                    self._conn.close()
                finally:
                    self._conn = None


# ------------------------------------------------------- Token Bucket Limiter -


class TokenBucketRateLimiter:
    """Thread-safe token bucket + per-session hard cap for upstream web calls."""

    def __init__(
        self,
        rate_per_sec: float = DEFAULT_RATE_LIMIT_PER_SEC,
        burst: int = DEFAULT_RATE_LIMIT_BURST,
        max_session_queries: int = DEFAULT_MAX_SESSION_QUERIES,
        clock: Callable[[], float] | None = None,
    ) -> None:
        self.rate_per_sec = max(0.0, float(rate_per_sec))
        self.burst = max(1, int(burst))
        self.max_session_queries = max(1, int(max_session_queries))
        self._clock = clock or time.monotonic
        self._tokens = float(self.burst)
        self._last_refill = self._clock()
        self._session_count = 0
        self._lock = threading.Lock()

    def try_acquire(self) -> tuple[bool, str]:
        with self._lock:
            if self._session_count >= self.max_session_queries:
                return False, "session_query_cap_reached"
            now = self._clock()
            elapsed = max(0.0, now - self._last_refill)
            if elapsed > 0.0 and self.rate_per_sec > 0.0:
                self._tokens = min(float(self.burst), self._tokens + elapsed * self.rate_per_sec)
                self._last_refill = now
            if self._tokens < 1.0:
                return False, "rate_limited"
            self._tokens -= 1.0
            self._session_count += 1
            return True, ""

    @property
    def session_count(self) -> int:
        with self._lock:
            return self._session_count


# ------------------------------------------------------------ Wiki Providers --

HttpOpener = Callable[[str, dict[str, str], float], tuple[int, str]]


def default_http_get(url: str, headers: dict[str, str], timeout_sec: float) -> tuple[int, str]:
    req = urllib.request.Request(url, headers=headers, method="GET")
    with urllib.request.urlopen(req, timeout=timeout_sec) as resp:
        status = int(getattr(resp, "status", 200))
        body = resp.read().decode("utf-8", errors="replace")
        return status, body


class MediaWikiProvider:
    """Read-only MediaWiki API provider (search + extracts with parse fallback)."""

    def __init__(
        self,
        name: str = "hades_wiki",
        api_url: str = DEFAULT_MEDIAWIKI_ENDPOINTS[0][1],
        *,
        http_get: HttpOpener | None = None,
        user_agent: str = DEFAULT_USER_AGENT,
        max_summary_chars: int = DEFAULT_MAX_SUMMARY_CHARS,
    ) -> None:
        self.name = name
        self.api_url = api_url
        self._http_get = http_get or default_http_get
        self.user_agent = user_agent
        self.max_summary_chars = max(120, int(max_summary_chars))

    def _call_api(self, params: dict[str, str], timeout_sec: float) -> dict[str, Any]:
        qs = urllib.parse.urlencode(params)
        url = f"{self.api_url}?{qs}"
        headers = {
            "User-Agent": self.user_agent,
            "Accept": "application/json",
        }
        status, body = self._http_get(url, headers, timeout_sec)
        if status >= 400:
            raise urllib.error.HTTPError(url, status, f"HTTP {status}", hdrs=None, fp=None)
        data = json.loads(body)
        if not isinstance(data, dict):
            raise ValueError("Invalid MediaWiki JSON response")
        if "error" in data and isinstance(data["error"], dict):
            code = data["error"].get("code", "api_error")
            info = data["error"].get("info", "")
            raise RuntimeError(f"mediawiki_error:{code}:{info}".strip(":"))
        return data

    def _rank_title(self, title: str, query: NormalizedQuery) -> int:
        tl = title.lower()
        score = 0
        # Penalize lore-only subpages unless explicitly queried
        if any(bad in tl for bad in ("/quotes", "/gallery", "/relationships", "/audio")):
            score -= 80
        if query.topic == "boss" and "/combat" in tl:
            score += 60
        if "hades ii" in tl or "(hades ii)" in tl:
            score += 25
        if query.topic in ("boon", "duo") and "boon" in tl:
            score += 30
        if query.topic == "duo" and "duo" in tl:
            score += 35
        for ent in query.detected_entities:
            if ent in tl:
                score += 20
        if tl == query.normalized_query.lower():
            score += 40
        return score

    def _search_best_title(self, query: NormalizedQuery, timeout_sec: float) -> str | None:
        # First try topic-enriched search query; fall back to plain normalized query if empty
        candidates = [query.search_query]
        if query.normalized_query and query.normalized_query != query.search_query:
            candidates.append(query.normalized_query)

        for srsearch in candidates:
            data = self._call_api(
                {
                    "action": "query",
                    "list": "search",
                    "srsearch": srsearch,
                    "srlimit": "5",
                    "format": "json",
                },
                timeout_sec=timeout_sec,
            )
            hits = data.get("query", {}).get("search", [])
            if isinstance(hits, list) and hits:
                titles = [str(h.get("title", "")).strip() for h in hits if isinstance(h, dict) and h.get("title")]
                if titles:
                    # Stable sort preserving API relevance on ties
                    best = max(enumerate(titles), key=lambda pair: (self._rank_title(pair[1], query), -pair[0]))[1]
                    return best
        return None

    def _fetch_page_text(self, title: str, timeout_sec: float) -> tuple[str, str, str]:
        data = self._call_api(
            {
                "action": "query",
                "titles": title,
                "prop": "extracts|info",
                "inprop": "url",
                "explaintext": "1",
                "exintro": "0",
                "redirects": "1",
                "format": "json",
            },
            timeout_sec=timeout_sec,
        )
        pages = data.get("query", {}).get("pages", {})
        page: dict[str, Any] = {}
        if isinstance(pages, dict) and pages:
            page = next(iter(pages.values()))
        elif isinstance(pages, list) and pages:
            page = pages[0]
        resolved_title = str(page.get("title") or title)
        fullurl = str(page.get("fullurl") or "")
        extract = str(page.get("extract") or "").strip()

        if len(extract) >= 40:
            return resolved_title, fullurl, extract

        # Fallback to action=parse when extracts extension yields empty text (e.g. template-heavy pages)
        pdata = self._call_api(
            {
                "action": "parse",
                "page": resolved_title,
                "prop": "text",
                "redirects": "1",
                "format": "json",
            },
            timeout_sec=timeout_sec,
        )
        parse_obj = pdata.get("parse", {}) if isinstance(pdata.get("parse"), dict) else {}
        text_obj = parse_obj.get("text", {})
        html_body = text_obj.get("*", "") if isinstance(text_obj, dict) else str(text_obj or "")
        if not fullurl:
            base = self.api_url.rsplit("/api.php", 1)[0]
            fullurl = f"{base}/wiki/{urllib.parse.quote(resolved_title.replace(' ', '_'))}"
        return str(parse_obj.get("title") or resolved_title), fullurl, html_body

    def lookup(self, query: NormalizedQuery, timeout_sec: float) -> WikiLookupResult | None:
        t0 = time.perf_counter()
        deadline = t0 + max(0.5, float(timeout_sec))
        title = self._search_best_title(query, timeout_sec=max(0.5, deadline - time.perf_counter()))
        if not title:
            return None
        rem = max(0.5, deadline - time.perf_counter())
        resolved_title, url, raw_text = self._fetch_page_text(title, timeout_sec=rem)
        summary = extract_relevant_summary(raw_text, topic=query.topic, max_chars=self.max_summary_chars)
        if not summary:
            return None
        dt_ms = round((time.perf_counter() - t0) * 1000.0, 2)
        return WikiLookupResult(
            ok=True,
            source=self.name,
            title=resolved_title,
            url=url,
            summary=summary,
            cached=False,
            latency_ms=dt_ms,
        )


class CustomSearchProvider:
    """Optional plugin provider for user-configured JSON search/summary endpoints or proxies."""

    def __init__(
        self,
        endpoint_url: str,
        *,
        name: str = "custom_search",
        api_key: str | None = None,
        http_get: HttpOpener | None = None,
        max_summary_chars: int = DEFAULT_MAX_SUMMARY_CHARS,
    ) -> None:
        self.name = name
        self.endpoint_url = endpoint_url
        self.api_key = api_key
        self._http_get = http_get or default_http_get
        self.max_summary_chars = max(120, int(max_summary_chars))

    def lookup(self, query: NormalizedQuery, timeout_sec: float) -> WikiLookupResult | None:
        t0 = time.perf_counter()
        sep = "&" if "?" in self.endpoint_url else "?"
        qs = urllib.parse.urlencode({"q": query.search_query, "topic": query.topic})
        url = f"{self.endpoint_url}{sep}{qs}"
        headers = {"User-Agent": DEFAULT_USER_AGENT, "Accept": "application/json"}
        if self.api_key:
            headers["Authorization"] = f"Bearer {self.api_key}"
        status, body = self._http_get(url, headers, timeout_sec)
        if status >= 400:
            raise urllib.error.HTTPError(url, status, f"HTTP {status}", hdrs=None, fp=None)
        data = json.loads(body)
        item: dict[str, Any] | None = None
        if isinstance(data, dict):
            if data.get("summary") or data.get("snippet"):
                item = data
            elif isinstance(data.get("results"), list) and data["results"]:
                first = data["results"][0]
                if isinstance(first, dict):
                    item = first
        if not item:
            return None
        raw_summary = str(item.get("summary") or item.get("snippet") or item.get("text") or "")
        summary = extract_relevant_summary(raw_summary, topic=query.topic, max_chars=self.max_summary_chars)
        if not summary:
            return None
        dt_ms = round((time.perf_counter() - t0) * 1000.0, 2)
        return WikiLookupResult(
            ok=True,
            source=self.name,
            title=str(item.get("title") or query.normalized_query),
            url=str(item.get("url") or ""),
            summary=summary,
            cached=False,
            latency_ms=dt_ms,
        )


class OfflineFallbackProvider:
    """Built-in offline quick-reference fallback when online providers are unreachable."""

    def __init__(
        self,
        name: str = "offline_fallback",
        knowledge: dict[str, dict[str, str]] | None = None,
        max_summary_chars: int = DEFAULT_MAX_SUMMARY_CHARS,
    ) -> None:
        self.name = name
        self._knowledge = dict(OFFLINE_KNOWLEDGE if knowledge is None else knowledge)
        self.max_summary_chars = max(120, int(max_summary_chars))

    def lookup(self, query: NormalizedQuery, timeout_sec: float = 0.0) -> WikiLookupResult | None:
        del timeout_sec
        t0 = time.perf_counter()
        hay = query.normalized_query.lower()
        # Check exact key, entity match, or substring match (longest key first)
        matched_key: str | None = None
        if hay in self._knowledge:
            matched_key = hay
        else:
            for ent in query.detected_entities:
                if ent in self._knowledge:
                    matched_key = ent
                    break
        if matched_key is None:
            for key in sorted(self._knowledge.keys(), key=len, reverse=True):
                if key in hay:
                    matched_key = key
                    break
        if matched_key is None and query.topic == "duo" and "duo boons" in self._knowledge:
            matched_key = "duo boons"
        if matched_key is None:
            return None
        entry = self._knowledge[matched_key]
        summary = _truncate_clean(entry.get("summary", ""), self.max_summary_chars)
        dt_ms = round((time.perf_counter() - t0) * 1000.0, 2)
        return WikiLookupResult(
            ok=True,
            source=self.name,
            title=entry.get("title", matched_key.title()),
            url="",
            summary=summary,
            cached=False,
            latency_ms=dt_ms,
            fallback=True,
        )


def build_default_providers(
    *,
    max_summary_chars: int = DEFAULT_MAX_SUMMARY_CHARS,
    http_get: HttpOpener | None = None,
) -> list[WikiProvider]:
    """Construct default MediaWiki provider list (overridable via `H2T_WIKI_ENDPOINTS`)."""
    env_urls = os.environ.get("H2T_WIKI_ENDPOINTS", "").strip()
    providers: list[WikiProvider] = []
    if env_urls:
        for idx, raw_url in enumerate(env_urls.split(","), start=1):
            u = raw_url.strip()
            if u:
                providers.append(
                    MediaWikiProvider(
                        name=f"hades_wiki_{idx}" if idx > 1 else "hades_wiki",
                        api_url=u,
                        http_get=http_get,
                        max_summary_chars=max_summary_chars,
                    )
                )
    else:
        for name, api_url in DEFAULT_MEDIAWIKI_ENDPOINTS:
            providers.append(
                MediaWikiProvider(
                    name=name,
                    api_url=api_url,
                    http_get=http_get,
                    max_summary_chars=max_summary_chars,
                )
            )
    custom_search_url = os.environ.get("H2T_WIKI_CUSTOM_SEARCH_URL", "").strip()
    if custom_search_url:
        providers.append(
            CustomSearchProvider(
                endpoint_url=custom_search_url,
                api_key=os.environ.get("H2T_WIKI_CUSTOM_SEARCH_KEY") or None,
                http_get=http_get,
                max_summary_chars=max_summary_chars,
            )
        )
    return providers


# --------------------------------------------------- Async Lookup Orchestrator -


@dataclass
class _PendingCaller:
    request_id: str
    raw_query: str
    normalized: NormalizedQuery
    reason: str
    room: str
    submitted_at: float
    extra_emit: Callable[[dict[str, Any]], None] | None = None


class AsyncWikiLookup:
    """Non-blocking asynchronous Hades II wiki/guide lookup service with event push."""

    def __init__(
        self,
        cache_dir: str | Path | None = None,
        *,
        providers: Iterable[WikiProvider] | None = None,
        on_result: Callable[[dict[str, Any]], None] | None = None,
        max_workers: int = DEFAULT_MAX_WORKERS,
        timeout_sec: float = DEFAULT_TIMEOUT_SEC,
        ttl_sec: float = DEFAULT_TTL_SEC,
        max_summary_chars: int = DEFAULT_MAX_SUMMARY_CHARS,
        rate_limit_per_sec: float = DEFAULT_RATE_LIMIT_PER_SEC,
        rate_limit_burst: int = DEFAULT_RATE_LIMIT_BURST,
        max_session_queries: int = DEFAULT_MAX_SESSION_QUERIES,
        enable_offline_fallback: bool = True,
        offline_provider: OfflineFallbackProvider | None = None,
        game_text_dir: str | Path | None = None,
        use_disk_cache: bool = True,
    ) -> None:
        self.timeout_sec = max(0.2, float(timeout_sec))
        self.max_summary_chars = max(120, int(max_summary_chars))
        self.on_result = on_result
        self.enable_offline_fallback = bool(enable_offline_fallback)
        self._offline = offline_provider or OfflineFallbackProvider(max_summary_chars=self.max_summary_chars)
        self._providers: list[WikiProvider] = (
            list(providers)
            if providers is not None
            else build_default_providers(max_summary_chars=self.max_summary_chars)
        )
        resolved_cache_dir = None if not use_disk_cache else (cache_dir if cache_dir is not None else default_wiki_cache_dir())
        self._cache = TwoLevelWikiCache(resolved_cache_dir, ttl_sec=ttl_sec)
        self._limiter = TokenBucketRateLimiter(
            rate_per_sec=rate_limit_per_sec,
            burst=rate_limit_burst,
            max_session_queries=max_session_queries,
        )
        self._id_to_en, self._zh_to_en = load_game_text_aliases(game_text_dir)

        self._lock = threading.RLock()
        self._inflight: dict[str, list[_PendingCaller]] = {}
        self._active_tasks = 0
        self._idle_cond = threading.Condition(self._lock)
        self._results: queue.Queue[dict[str, Any]] = queue.Queue()
        self._seen_plan_tokens: OrderedDict[str, str] = OrderedDict()
        self._closed = False
        self._pool = ThreadPoolExecutor(
            max_workers=max(1, int(max_workers)),
            thread_name_prefix="h2t-wiki",
        )

    def normalize(self, query: str, topic: str = "general") -> NormalizedQuery:
        return normalize_query(
            query,
            topic=topic,
            extra_id_to_en=self._id_to_en,
            extra_zh_to_en=self._zh_to_en,
        )

    def _build_event(
        self,
        caller: _PendingCaller,
        res: WikiLookupResult,
        *,
        cached: bool,
        latency_ms: float,
    ) -> dict[str, Any]:
        ev: dict[str, Any] = {
            "kind": "guide_result",
            "requestId": caller.request_id,
            "query": caller.raw_query,
            "normalizedQuery": caller.normalized.normalized_query,
            "topic": caller.normalized.topic,
            "ok": bool(res.ok),
            "source": str(res.source),
            "cached": bool(cached),
            "title": str(res.title),
            "url": str(res.url),
            "summary": str(res.summary),
            "latencyMs": round(float(latency_ms), 2),
        }
        if caller.reason:
            ev["reason"] = caller.reason
        if caller.room:
            ev["room"] = caller.room
        if res.fallback:
            ev["fallback"] = True
        if res.error:
            ev["error"] = str(res.error)
        return ev

    def _deliver_event(self, caller: _PendingCaller, event: dict[str, Any]) -> None:
        self._results.put(event)
        for cb in (self.on_result, caller.extra_emit):
            if cb is not None:
                try:
                    cb(dict(event))
                except Exception:
                    # Never let callback errors crash background worker threads
                    pass

    def submit(
        self,
        query: str,
        *,
        topic: str = "general",
        reason: str = "",
        room: str = "",
        request_id: str | None = None,
        bypass_cache: bool = False,
        extra_emit: Callable[[dict[str, Any]], None] | None = None,
    ) -> dict[str, Any]:
        """Submit an asynchronous wiki lookup; returns immediately without blocking."""
        t0 = time.perf_counter()
        req_id = str(request_id).strip() if request_id else f"wiki-{uuid.uuid4().hex[:10]}"
        norm = self.normalize(query, topic=topic)
        if not norm.normalized_query:
            return {
                "accepted": False,
                "requestId": req_id,
                "cached": False,
                "result": None,
                "reason": "empty_query",
            }

        caller = _PendingCaller(
            request_id=req_id,
            raw_query=norm.raw_query,
            normalized=norm,
            reason=str(reason or "").strip(),
            room=str(room or "").strip(),
            submitted_at=t0,
            extra_emit=extra_emit,
        )

        # 1. Fast path: L1 memory / L2 SQLite cache hit (< 2ms, 0 network)
        if not bypass_cache:
            cached_payload = self._cache.get(norm.cache_key)
            if cached_payload is not None:
                dt_ms = (time.perf_counter() - t0) * 1000.0
                res = WikiLookupResult(
                    ok=bool(cached_payload.get("ok", True)),
                    source=str(cached_payload.get("source", "hades_wiki")),
                    title=str(cached_payload.get("title", "")),
                    url=str(cached_payload.get("url", "")),
                    summary=str(cached_payload.get("summary", "")),
                    cached=True,
                    latency_ms=dt_ms,
                    fallback=bool(cached_payload.get("fallback", False)),
                )
                event = self._build_event(caller, res, cached=True, latency_ms=dt_ms)
                self._deliver_event(caller, event)
                return {
                    "accepted": True,
                    "requestId": req_id,
                    "cached": True,
                    "result": event,
                }

        # 2. In-flight coalescing + background dispatch
        with self._lock:
            if self._closed:
                return {
                    "accepted": False,
                    "requestId": req_id,
                    "cached": False,
                    "result": None,
                    "reason": "lookup_closed",
                }
            if norm.cache_key in self._inflight:
                self._inflight[norm.cache_key].append(caller)
                return {
                    "accepted": True,
                    "requestId": req_id,
                    "cached": False,
                    "coalesced": True,
                    "result": None,
                }

            allowed, limit_reason = self._limiter.try_acquire()
            if not allowed:
                # Graceful degradation without touching network
                res = self._build_degraded_result(norm, limit_reason)
                dt_ms = (time.perf_counter() - t0) * 1000.0
                event = self._build_event(caller, res, cached=False, latency_ms=dt_ms)
                self._deliver_event(caller, event)
                return {
                    "accepted": True,
                    "requestId": req_id,
                    "cached": False,
                    "rateLimited": True,
                    "result": event,
                }

            self._inflight[norm.cache_key] = [caller]
            self._active_tasks += 1

        self._pool.submit(self._run_worker, norm, bypass_cache)
        return {
            "accepted": True,
            "requestId": req_id,
            "cached": False,
            "result": None,
        }

    def _build_degraded_result(self, norm: NormalizedQuery, error_reason: str) -> WikiLookupResult:
        if self.enable_offline_fallback:
            fb = self._offline.lookup(norm)
            if fb is not None:
                fb.error = error_reason
                return fb
        return WikiLookupResult(
            ok=False,
            source="offline_fallback",
            title=norm.normalized_query,
            url="",
            summary="",
            cached=False,
            latency_ms=0.0,
            error=error_reason,
            fallback=True,
        )

    def _execute_providers(self, norm: NormalizedQuery) -> WikiLookupResult:
        errors: list[str] = []
        for provider in self._providers:
            try:
                res = provider.lookup(norm, timeout_sec=self.timeout_sec)
                if res is not None and res.ok and res.summary:
                    return res
                errors.append(f"{provider.name}:no_match")
            except urllib.error.HTTPError as exc:
                errors.append(f"{provider.name}:http_{exc.code}")
            except TimeoutError:
                errors.append(f"{provider.name}:timeout")
            except urllib.error.URLError as exc:
                reason = exc.reason
                if isinstance(reason, TimeoutError):
                    errors.append(f"{provider.name}:timeout")
                else:
                    errors.append(f"{provider.name}:url_error:{type(reason).__name__}")
            except Exception as exc:
                errors.append(f"{provider.name}:{type(exc).__name__}:{exc}")

        err_summary = "; ".join(errors) if errors else "no_providers"
        return self._build_degraded_result(norm, err_summary)

    def _run_worker(self, norm: NormalizedQuery, bypass_cache: bool) -> None:
        del bypass_cache
        waiters: list[_PendingCaller] = []
        try:
            try:
                res = self._execute_providers(norm)
                # Cache successful online results (do not pin transient network errors in long TTL cache)
                if res.ok and not res.fallback and res.summary:
                    self._cache.put(
                        norm.cache_key,
                        {
                            "ok": True,
                            "source": res.source,
                            "title": res.title,
                            "url": res.url,
                            "summary": res.summary,
                            "fallback": False,
                        },
                    )
            except Exception as exc:
                res = self._build_degraded_result(norm, f"worker_error:{type(exc).__name__}:{exc}")

            with self._lock:
                waiters = self._inflight.pop(norm.cache_key, [])

            now = time.perf_counter()
            for caller in waiters:
                dt_ms = (now - caller.submitted_at) * 1000.0
                event = self._build_event(caller, res, cached=False, latency_ms=dt_ms)
                self._deliver_event(caller, event)
        finally:
            with self._lock:
                if norm.cache_key in self._inflight:
                    self._inflight.pop(norm.cache_key, None)
                self._active_tasks = max(0, self._active_tasks - 1)
                self._idle_cond.notify_all()

    def poll_results(self, max_items: int = 20) -> list[dict[str, Any]]:
        """Drain completed `guide_result` events without blocking."""
        items: list[dict[str, Any]] = []
        limit = max(1, int(max_items))
        while len(items) < limit:
            try:
                items.append(self._results.get_nowait())
            except queue.Empty:
                break
        return items

    def wait_idle(self, timeout: float = 5.0) -> bool:
        """Wait until all in-flight background lookups finish (for clean shutdown / tests)."""
        deadline = time.monotonic() + max(0.0, float(timeout))
        with self._idle_cond:
            while self._active_tasks > 0:
                rem = deadline - time.monotonic()
                if rem <= 0:
                    return False
                self._idle_cond.wait(timeout=rem)
            return True

    def close(self, wait: bool = True) -> None:
        with self._lock:
            self._closed = True
        self._pool.shutdown(wait=wait)
        self._cache.close()

    def __enter__(self) -> AsyncWikiLookup:
        return self

    def __exit__(self, *args: object) -> None:
        self.close(wait=True)

    # --------------------------------------- Internal idempotency helper --

    def _claim_plan_token(self, token: str, request_id: str) -> tuple[bool, str]:
        with self._lock:
            if token in self._seen_plan_tokens:
                return False, self._seen_plan_tokens[token]
            self._seen_plan_tokens[token] = request_id
            while len(self._seen_plan_tokens) > 512:
                self._seen_plan_tokens.popitem(last=False)
            return True, request_id


# -------------------------------------------- Slow-Brain Integration Helpers --


def make_blackboard_emitter(blackboard: Any) -> Callable[[dict[str, Any]], None]:
    """Build an `on_result` callback that pushes `guide_result` onto `Blackboard.push_event`."""

    def _emit(event: dict[str, Any]) -> None:
        title = event.get("title") or event.get("query") or "guide"
        status = "ok" if event.get("ok") else f"err:{event.get('error', 'failed')}"
        src = event.get("source", "wiki")
        summary_line = f"{title} ({src}, {status}): {str(event.get('summary') or '')[:140]}"
        blackboard.push_event(
            kind="guide_result",
            summary=summary_line,
            data=event,
            priority="normal",
        )

    return _emit


_DEFAULT_LOOKUP_LOCK = threading.Lock()
_DEFAULT_LOOKUP: AsyncWikiLookup | None = None


def _get_default_lookup() -> AsyncWikiLookup:
    global _DEFAULT_LOOKUP
    with _DEFAULT_LOOKUP_LOCK:
        if _DEFAULT_LOOKUP is None or _DEFAULT_LOOKUP._closed:
            _DEFAULT_LOOKUP = AsyncWikiLookup()
        return _DEFAULT_LOOKUP


def close_default_lookup(wait: bool = True) -> None:
    global _DEFAULT_LOOKUP
    with _DEFAULT_LOOKUP_LOCK:
        if _DEFAULT_LOOKUP is not None:
            _DEFAULT_LOOKUP.close(wait=wait)
            _DEFAULT_LOOKUP = None


def handle_slow_plan_lookup(
    plan: dict[str, Any] | None,
    lookup_or_emit: AsyncWikiLookup | Callable[[dict[str, Any]], None],
    *,
    emit_event: Callable[[dict[str, Any]], None] | None = None,
    room: str = "",
) -> dict[str, Any] | None:
    """Idempotent adapter: inspect `plan['wikiLookup']` and trigger async lookup once.

    Accepts either an `AsyncWikiLookup` instance (`handle_slow_plan_lookup(plan, lookup)`)
    or a bare event callback (`handle_slow_plan_lookup(plan, emit_event)`). Safe to call
    repeatedly with the same `plan`; duplicate `requestId`s or unchanged payloads are ignored.
    """
    if not isinstance(plan, dict):
        return None
    req = plan.get("wikiLookup")
    if not isinstance(req, dict):
        return None
    query = str(req.get("query") or "").strip()
    if not query:
        return None

    if isinstance(lookup_or_emit, AsyncWikiLookup):
        lookup = lookup_or_emit
        extra_emit = emit_event
    elif callable(lookup_or_emit):
        lookup = _get_default_lookup()
        extra_emit = lookup_or_emit
    else:
        raise TypeError("lookup_or_emit must be an AsyncWikiLookup instance or callable emit_event")

    topic = normalize_topic(req.get("topic"))
    reason = str(req.get("reason") or "").strip()
    explicit_id = str(req.get("requestId") or "").strip()
    plan_ver = plan.get("version")
    plan_ts = plan.get("updatedAt")

    if explicit_id:
        dedupe_token = f"id:{explicit_id}"
        req_id = explicit_id
    else:
        norm = lookup.normalize(query, topic=topic)
        raw_sig = f"v={plan_ver}|t={plan_ts}|k={norm.cache_key}|r={reason}"
        digest = hashlib.sha1(raw_sig.encode("utf-8")).hexdigest()[:12]
        dedupe_token = f"plan:{digest}"
        req_id = f"plan-{digest}"

    is_new, existing_id = lookup._claim_plan_token(dedupe_token, req_id)
    if not is_new:
        return {
            "accepted": False,
            "duplicate": True,
            "requestId": existing_id,
            "cached": False,
            "result": None,
        }

    return lookup.submit(
        query,
        topic=topic,
        reason=reason,
        room=room or str(req.get("room") or ""),
        request_id=req_id,
        extra_emit=extra_emit,
    )


# ----------------------------------------------------------------------- CLI --


def _build_arg_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(
        prog="python -m tools.player.wiki_lookup",
        description="Read-only Hades II Wiki / strategy lookup CLI for AgentPlayer (D110).",
    )
    p.add_argument("query", help="Query string (Chinese, English, or internal game ID)")
    p.add_argument(
        "--topic",
        default="general",
        choices=list(VALID_TOPICS),
        help="Lookup topic hint (default: general)",
    )
    p.add_argument("--reason", default="", help="Optional lookup reason")
    p.add_argument("--cache-dir", default=None, help="Local SQLite cache directory")
    p.add_argument("--no-cache", action="store_true", help="Bypass cache read")
    p.add_argument("--no-fallback", action="store_true", help="Disable built-in offline fallback")
    p.add_argument(
        "--endpoint",
        action="append",
        default=None,
        help="Custom MediaWiki api.php endpoint (repeatable, overrides defaults)",
    )
    p.add_argument("--timeout", type=float, default=DEFAULT_TIMEOUT_SEC, help="HTTP timeout in seconds")
    p.add_argument("--max-chars", type=int, default=DEFAULT_MAX_SUMMARY_CHARS, help="Max summary length")
    p.add_argument("--game-text-dir", default=None, help="Optional Hades II Content/Game/Text directory")
    p.add_argument("--json", action="store_true", dest="as_json", help="Print raw guide_result JSON only")
    return p


def main(argv: list[str] | None = None) -> int:
    parser = _build_arg_parser()
    args = parser.parse_args(argv)

    providers: list[WikiProvider] | None = None
    if args.endpoint:
        providers = [
            MediaWikiProvider(
                name=f"custom_wiki_{idx}" if idx > 1 else "hades_wiki",
                api_url=ep,
                max_summary_chars=args.max_chars,
            )
            for idx, ep in enumerate(args.endpoint, start=1)
        ]

    with AsyncWikiLookup(
        cache_dir=args.cache_dir,
        providers=providers,
        timeout_sec=args.timeout,
        max_summary_chars=args.max_chars,
        enable_offline_fallback=not args.no_fallback,
        game_text_dir=args.game_text_dir,
    ) as lookup:
        ack = lookup.submit(
            args.query,
            topic=args.topic,
            reason=args.reason,
            bypass_cache=args.no_cache,
        )
        if not ack.get("accepted"):
            print(json.dumps(ack, ensure_ascii=False))
            return 2
        lookup.wait_idle(timeout=max(args.timeout * 3.0, 10.0))
        events = lookup.poll_results(max_items=5)
        event = events[-1] if events else ack.get("result")

    if not isinstance(event, dict):
        print(json.dumps({"ok": False, "error": "no_result"}, ensure_ascii=False))
        return 1

    if args.as_json:
        print(json.dumps(event, ensure_ascii=False, indent=2))
    else:
        print(f"[{event.get('source')}] ok={event.get('ok')} cached={event.get('cached')} latency={event.get('latencyMs')}ms")
        print(f"Title : {event.get('title')}")
        if event.get("url"):
            print(f"URL   : {event.get('url')}")
        if event.get("error"):
            print(f"Error : {event.get('error')}")
        print(f"Summary:\n{event.get('summary')}")
    return 0 if event.get("ok") else 1


if __name__ == "__main__":
    raise SystemExit(main())
