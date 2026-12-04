"""D118 Player-Equivalence Read-Only Party Inspector & Squad Tactics Module.

Strictly obeys the Player-Equivalence Full Observability & Anti-Cheat contract:
  - 100% read-only pure parsers & planners (zero mutations, zero cheat verbs).
  - Strictly strips internal enemy AI/skill/cooldown/aggro fields (superset of
    tools/player/cli.py FORBIDDEN_ENEMY_KEYS) and authority-only secret fields.
  - Strictly clips enemy lists to the caller's visible viewport so off-screen
    enemy coordinates never leak into any inspection or tactical output.

Public API:
  - sanitize_snapshot(snapshot)
  - inspect_party_builds(snapshot)
  - inspect_teammate_boon_choices(snapshot, target_seat)
  - diagnose_player_ability_issue(teammate_state, keybinds=None, ability=None)
  - compute_squad_directive(intent, self_pos, teammate_pos=None, ...)
  - inspect_camp_economy(snapshot)

Unix CLI:
  python -m tools.player.party_inspector --help
  python -m tools.player.party_inspector party --snapshot obs.json --json
  python -m tools.player.party_inspector boon --snapshot obs.json --seat 1 --json
  python -m tools.player.party_inspector diagnose --state state.json --keybinds kb.json --json
  python -m tools.player.party_inspector directive --intent pull_aggro --self-pos 100,100 --teammate-pos 420,100 --json
  python -m tools.player.party_inspector camp --snapshot obs.json --json
"""

from __future__ import annotations

import argparse
import json
import math
import sys
from pathlib import Path
from typing import Any

# Viewport defaults aligned with tools/player/cli.py:146-147
VIEWPORT_HALF_W = 1050.0
VIEWPORT_HALF_H = 650.0

# D047 P5 enemy aggro probability (src/gameplay/aggro.lua:20)
D047_LAST_ATTACKER_AGGRO_PROB = 0.8

# Strict anti-cheat field denylists (superset of tools/player/cli.py:152-164)
FORBIDDEN_ENEMY_KEYS: frozenset[str] = frozenset({
    "act",
    "skills",
    "attacks",
    "aiState",
    "ai_state",
    "cooldowns",
    "cooldown",
    "abilities",
    "behavior",
    "nextAttack",
    "next_attack",
    "weapon",
    "moveSet",
    "moveset",
    "internalCooldowns",
    "internal_cooldowns",
    "skillCooldowns",
    "skill_cooldowns",
    "aiThread",
    "ai_thread",
    "targetId",
    "target_id",
    "aggroTable",
    "aggro_table",
    "threatTable",
    "threat_table",
    "attackPlan",
    "attack_plan",
    "moveQueue",
    "move_queue",
    "scriptState",
    "script_state",
})

FORBIDDEN_SNAPSHOT_KEYS: frozenset[str] = frozenset({
    "rngState",
    "rng_state",
    "seed",
    "guestBoonSeed",
    "enemyCooldowns",
    "enemy_cooldowns",
    "hiddenRewards",
    "hidden_rewards",
    "nextRoomPool",
    "next_room_pool",
    "offscreenEnemies",
    "offscreen_enemies",
    "authoritySecrets",
    "authority_secrets",
})

# World-inventory resources paid once per team (src/gameplay/seat_state.lua:42)
WORLD_RESOURCES: frozenset[str] = frozenset({
    "HadesSpearPoints",
    "MixerMythic",
    "MixerShadow",
})

# 8-way clearance radar vectors (matching tools/player/navigator.py:50-60)
_DIAG = 0.7071067811865476
RADAR_DIR_VECS: dict[str, tuple[float, float]] = {
    "N": (0.0, -1.0),
    "NE": (_DIAG, -_DIAG),
    "E": (1.0, 0.0),
    "SE": (_DIAG, _DIAG),
    "S": (0.0, 1.0),
    "SW": (-_DIAG, _DIAG),
    "W": (-1.0, 0.0),
    "NW": (-_DIAG, -_DIAG),
}

# Verified retail Olympian vulnerability curse categories (EffectData.lua + CombatLogic.lua:4389-4406)
# Keys match the exact categoryName written into victim.VulnerabilityEffects[categoryName].
VULNERABILITY_CURSES: dict[str, dict[str, Any]] = {
    "Blind": {
        "category": "Blind",
        "god": "Apollo",
        "godZh": "阿波罗",
        "nameZh": "目眩",
        "nameEn": "Daze",
        "effects": ("BlindEffect",),
        "recommendedTraits": ("ApolloCastBoon", "ApolloSprintBoon", "ApolloRetaliateBoon", "BlindChanceBoon"),
    },
    "Amplify": {
        "category": "Amplify",
        "god": "Zeus",
        "godZh": "宙斯",
        "nameZh": "霹雳",
        "nameEn": "Blitz",
        "effects": ("DamageEchoEffect",),
        "recommendedTraits": ("ZeusWeaponBoon", "ZeusSpecialBoon"),
    },
    "Burn": {
        "category": "Burn",
        "god": "Hestia",
        "godZh": "赫斯提亚",
        "nameZh": "灼烧",
        "nameEn": "Scorch",
        "effects": ("BurnEffect",),
        "recommendedTraits": ("HestiaWeaponBoon", "HestiaSpecialBoon", "HestiaCastBoon"),
    },
    "Root": {
        "category": "Root",
        "god": "Demeter",
        "godZh": "得墨忒尔",
        "nameZh": "冻结",
        "nameEn": "Freeze",
        "effects": ("ChillEffect", "LegacyChillEffect"),
        "recommendedTraits": ("DemeterWeaponBoon", "DemeterSpecialBoon", "DemeterCastBoon", "DemeterSprintBoon"),
    },
    "Froth": {
        "category": "Froth",
        "god": "Poseidon",
        "godZh": "波塞冬",
        "nameZh": "泡沫",
        "nameEn": "Froth",
        "effects": ("AmplifyKnockbackEffect",),
        "recommendedTraits": ("PoseidonCastBoon", "PoseidonStatusBoon"),
    },
    "Weak": {
        "category": "Weak",
        "god": "Aphrodite",
        "godZh": "阿弗洛狄忒",
        "nameZh": "虚弱",
        "nameEn": "Weak",
        "effects": ("WeakEffect",),
        "recommendedTraits": ("AphroditeCastBoon", "AphroditeSprintBoon", "AphroditeManaBoon"),
    },
    "DamageShare": {
        "category": "DamageShare",
        "god": "Hera",
        "godZh": "赫拉",
        "nameZh": "牵连",
        "nameEn": "Hitch",
        "effects": ("DamageShareEffect",),
        "recommendedTraits": ("HeraWeaponBoon", "HeraSpecialBoon", "HeraCastBoon", "HeraSprintBoon"),
    },
    "Curse": {
        "category": "Curse",
        "god": "Ares",
        "godZh": "阿瑞斯",
        "nameZh": "创伤",
        "nameEn": "Wounds",
        "effects": ("AresStatus", "DelayedDamageEffect"),
        "recommendedTraits": ("AresWeaponBoon", "AresSpecialBoon"),
    },
    "PoseidonWet": {
        "category": "PoseidonWet",
        "god": "Hephaestus",
        "godZh": "赫菲斯托斯",
        "nameZh": "灼热泄压",
        "nameEn": "Glow",
        "effects": ("DelayedKnockbackEffect",),
        "recommendedTraits": ("MassiveKnockupBoon",),
    },
}

# Verified retail TraitData_*.lua -> vulnerability curse category mapping.
# Notably excludes non-curse weapon/special boons (Apollo/Aphrodite/Poseidon Weapon & Special).
TRAIT_TO_CURSE: dict[str, str] = {
    # Aphrodite -> WeakEffect
    "AphroditeCastBoon": "Weak",
    "AphroditeSprintBoon": "Weak",
    "AphroditeManaBoon": "Weak",
    # Apollo -> BlindEffect
    "ApolloCastBoon": "Blind",
    "ApolloSprintBoon": "Blind",
    "ApolloRetaliateBoon": "Blind",
    "BlindChanceBoon": "Blind",
    # Ares -> AresStatus (SharedVulnerabilityCategory = "Curse")
    "AresWeaponBoon": "Curse",
    "AresSpecialBoon": "Curse",
    "PolymorphCurseTalent": "Curse",
    "MoonBeamAresTalent": "Curse",
    # Demeter -> ChillEffect / LegacyChillEffect (both SharedVulnerabilityCategory = "Root")
    "DemeterWeaponBoon": "Root",
    "DemeterSpecialBoon": "Root",
    "DemeterCastBoon": "Root",
    "DemeterSprintBoon": "Root",
    "CastNovaBoon": "Root",
    "TimeSlowDemeterTalent": "Root",
    # Hephaestus -> DelayedKnockbackEffect (Glow/Vent)
    "MassiveKnockupBoon": "PoseidonWet",
    # Hera -> DamageShareEffect (Hitch)
    "HeraWeaponBoon": "DamageShare",
    "HeraSpecialBoon": "DamageShare",
    "HeraCastBoon": "DamageShare",
    "HeraSprintBoon": "DamageShare",
    "LinkedDeathDamageBoon": "DamageShare",
    # Hestia -> BurnEffect (Scorch)
    "HestiaWeaponBoon": "Burn",
    "HestiaSpecialBoon": "Burn",
    "HestiaCastBoon": "Burn",
    "BurnExplodeBoon": "Burn",
    "BurnStackBoon": "Burn",
    "MeteorHestiaTalent": "Burn",
    # Poseidon -> AmplifyKnockbackEffect (Froth)
    "PoseidonCastBoon": "Froth",
    "PoseidonStatusBoon": "Froth",
    # Zeus -> DamageEchoEffect (Blitz)
    "ZeusWeaponBoon": "Amplify",
    "ZeusSpecialBoon": "Amplify",
}

EFFECT_TO_CURSE: dict[str, str] = {}
for _cat_key, _cat_info in VULNERABILITY_CURSES.items():
    EFFECT_TO_CURSE[_cat_key] = _cat_key
    for _eff in _cat_info["effects"]:
        EFFECT_TO_CURSE[_eff] = _cat_key

# Verified 9 Olympian Slot="Mana" boons (TraitData_*.lua) for real-key recovery coaching
MANA_REGEN_BOONS: dict[str, dict[str, Any]] = {
    "ApolloManaBoon": {
        "nameZh": "明晰汇流",
        "god": "Apollo",
        "triggerAction": "Attack1",
        "hintTemplate": "按 {Attack1} 铺法阵并留在法阵中回蓝",
    },
    "DemeterManaBoon": {
        "nameZh": "宁静汇流",
        "god": "Demeter",
        "triggerAction": None,
        "hintTemplate": "原地停步约 1 秒触发宁静汇流快速回蓝",
    },
    "HeraManaBoon": {
        "nameZh": "祖荫汇流",
        "god": "Hera",
        "triggerAction": None,
        "hintTemplate": "祖荫汇流会在空蓝时自动补满（注意会预留一部分蓝量上限）",
    },
    "HestiaManaBoon": {
        "nameZh": "炽心汇流",
        "god": "Hestia",
        "triggerAction": "Attack2",
        "hintTemplate": "用 {Attack2} 普攻或 {Attack3} 特技命中敌人回蓝",
    },
    "AphroditeManaBoon": {
        "nameZh": "魅惑汇流",
        "god": "Aphrodite",
        "triggerAction": None,
        "hintTemplate": "贴近附近敌人挂上虚弱即可持续自动回蓝",
    },
    "ZeusManaBoon": {
        "nameZh": "离子汇流",
        "god": "Zeus",
        "triggerAction": "Rush",
        "hintTemplate": "按 {Rush} 冲刺去拾取地上的以太回蓝球",
    },
    "PoseidonManaBoon": {
        "nameZh": "洪水汇流",
        "god": "Poseidon",
        "triggerAction": "Attack2",
        "hintTemplate": "用 {Attack2}/{Attack3} 命中敌人并拾取掉落的魔力球回蓝",
    },
    "HephaestusManaBoon": {
        "nameZh": "坚毅汇流",
        "god": "Hephaestus",
        "triggerAction": None,
        "hintTemplate": "坚毅汇流提供减伤并在受击时回复大量魔力",
    },
    "AresManaBoon": {
        "nameZh": "喋血汇流",
        "god": "Ares",
        "triggerAction": "Rush",
        "hintTemplate": "击打敌人后按 {Rush} 拾取血滴回复魔力",
    },
}

CROWD_CONTROL_TRAITS: frozenset[str] = frozenset({
    "DemeterWeaponBoon",
    "DemeterSpecialBoon",
    "DemeterCastBoon",
    "DemeterSprintBoon",
    "CastNovaBoon",
    "ApolloCastBoon",
    "ApolloSprintBoon",
    "AphroditeCastBoon",
    "HeraCastBoon",
    "PoseidonCastBoon",
    "HestiaCastBoon",
})

RARITY_RANK: dict[str, int] = {
    "Common": 1,
    "Rare": 2,
    "Epic": 3,
    "Heroic": 4,
    "Duo": 5,
    "Legendary": 5,
}

GOD_PREFIX_TO_NAME: dict[str, tuple[str, str]] = {
    "Apollo": ("Apollo", "阿波罗"),
    "Aphrodite": ("Aphrodite", "阿弗洛狄忒"),
    "Ares": ("Ares", "阿瑞斯"),
    "Demeter": ("Demeter", "得墨忒尔"),
    "Hephaestus": ("Hephaestus", "赫菲斯托斯"),
    "Hera": ("Hera", "赫拉"),
    "Hermes": ("Hermes", "赫尔墨斯"),
    "Hestia": ("Hestia", "赫斯提亚"),
    "Poseidon": ("Poseidon", "波塞冬"),
    "Zeus": ("Zeus", "宙斯"),
    "Chaos": ("Chaos", "混沌"),
    "Selene": ("Selene", "塞勒涅"),
}

# Canonical control action names (ShellText.zh-CN.sjson:294-372 & src/protocol/actions.lua:4)
ACTION_LABELS_ZH: dict[str, str] = {
    "Attack2": "攻击",
    "Attack1": "法阵",
    "Attack3": "特技",
    "Rush": "冲刺",
    "Use": "互动",
    "Shout": "巫咒",
    "Reload": "装填",
    "SpecialInteract": "致意",
    "Gift": "礼物",
    "Codex": "暗影之书",
    "Inventory": "物品栏",
    "AdvancedTooltip": "祝福详情",
    "Reroll": "重塑",
}

ACTION_ALIASES: dict[str, str] = {
    "attack": "Attack2",
    "primary": "Attack2",
    "attack2": "Attack2",
    "omega_attack": "Attack2",
    "普攻": "Attack2",
    "攻击": "Attack2",
    "cast": "Attack1",
    "attack1": "Attack1",
    "omega_cast": "Attack1",
    "法阵": "Attack1",
    "special": "Attack3",
    "secondary": "Attack3",
    "attack3": "Attack3",
    "omega_special": "Attack3",
    "特技": "Attack3",
    "蓄力": "Attack3",
    "dash": "Rush",
    "sprint": "Rush",
    "rush": "Rush",
    "冲刺": "Rush",
    "闪避": "Rush",
    "use": "Use",
    "interact": "Use",
    "互动": "Use",
    "交互": "Use",
    "shout": "Shout",
    "hex": "Shout",
    "spell": "Shout",
    "巫咒": "Shout",
    "月相": "Shout",
    "reload": "Reload",
    "装填": "Reload",
    "gift": "Gift",
    "礼物": "Gift",
    "salute": "SpecialInteract",
    "specialinteract": "SpecialInteract",
    "致意": "SpecialInteract",
}

DEFAULT_KEYBINDS: dict[str, dict[str, str]] = {
    "keyboard_mouse": {
        "Attack2": "左键",
        "Attack1": "Q",
        "Attack3": "右键",
        "Rush": "空格",
        "Use": "E",
        "Shout": "F",
        "Reload": "R",
        "SpecialInteract": "G",
        "Gift": "G",
        "Codex": "C",
        "Inventory": "I",
        "AdvancedTooltip": "B",
        "Reroll": "R",
    },
    "gamepad_xbox": {
        "Attack2": "X",
        "Attack1": "B",
        "Attack3": "Y",
        "Rush": "A",
        "Use": "RB",
        "Shout": "RT",
        "Reload": "RS",
        "SpecialInteract": "LB",
        "Gift": "RB",
        "Codex": "LB",
        "Inventory": "View",
        "AdvancedTooltip": "D-Pad 左",
        "Reroll": "LT",
    },
    "gamepad_ps": {
        "Attack2": "□",
        "Attack1": "○",
        "Attack3": "△",
        "Rush": "✕",
        "Use": "R1",
        "Shout": "R2",
        "Reload": "R3",
        "SpecialInteract": "L1",
        "Gift": "R1",
        "Codex": "L1",
        "Inventory": "触控板",
        "AdvancedTooltip": "方向键左",
        "Reroll": "L2",
    },
    "gamepad_switch": {
        "Attack2": "Y",
        "Attack1": "A",
        "Attack3": "X",
        "Rush": "B",
        "Use": "R",
        "Shout": "ZR",
        "Reload": "R3",
        "SpecialInteract": "L",
        "Gift": "R",
        "Codex": "L",
        "Inventory": "-",
        "AdvancedTooltip": "方向键左",
        "Reroll": "ZL",
    },
}

# Verified retail Crossroads POIs (Content/Scripts/DeathLoopData.lua)
CROSSROADS_POIS: dict[str, dict[str, Any]] = {
    "cauldron": {
        "poiId": "cauldron",
        "nameZh": "炼金大釜",
        "room": "Hub_Main",
        "obstacleName": "GhostAdmin",
        "objectId": 558175,
        "interactFunc": "UseGhostAdmin",
        "unlockUpgrade": None,
        "requiredTool": None,
        "defaultDirection": "center",
        "aliases": ("cauldron", "ghostadmin", "大釜", "炼金大釜", "大锅", "配方", "看配方", "咒语"),
    },
    "fishing_pier": {
        "poiId": "fishing_pier",
        "nameZh": "钓鱼码头",
        "room": "Hub_Main",
        "obstacleName": "FishingPoint",
        "objectId": None,
        "interactFunc": "UseFishingPoint",
        "unlockUpgrade": "WorldUpgradeFishingPoint",
        "requiredTool": "ToolFishingRod",
        "defaultDirection": "sw",
        "aliases": ("fishing_pier", "fishing", "dock", "pier", "码头", "钓鱼", "钓鱼码头", "河边"),
    },
    "broker": {
        "poiId": "broker",
        "nameZh": "凄惨经纪人",
        "room": "Hub_Main",
        "obstacleName": "Market",
        "objectId": 558096,
        "interactFunc": "UseMarketObject",
        "unlockUpgrade": "WorldUpgradeMarket",
        "requiredTool": None,
        "defaultDirection": "w",
        "aliases": ("broker", "market", "经纪人", "集市", "营地商店", "换材料"),
    },
    "mailbox": {
        "poiId": "mailbox",
        "nameZh": "卡戎补给箱",
        "room": "Hub_Main",
        "obstacleName": "Mailbox",
        "objectId": 583652,
        "interactFunc": "UseMailboxObject",
        "unlockUpgrade": None,
        "requiredTool": None,
        "defaultDirection": "w",
        "aliases": ("mailbox", "stash", "卡戎邮箱", "邮箱", "补给箱", "快递"),
    },
    "garden": {
        "poiId": "garden",
        "nameZh": "营地苗圃",
        "room": "Hub_Main",
        "obstacleName": "HubGardenPlot",
        "objectId": 558335,
        "interactFunc": "UseGardenPlot",
        "unlockUpgrade": "WorldUpgradeGarden",
        "requiredTool": None,
        "defaultDirection": "nw",
        "aliases": ("garden", "plot", "花园", "苗圃", "种菜", "种花"),
    },
    "hot_springs": {
        "poiId": "hot_springs",
        "nameZh": "营地温泉",
        "room": "Hub_Main",
        "obstacleName": "HotSpringsInteract",
        "objectId": 589481,
        "interactFunc": "UseHotSprings",
        "unlockUpgrade": "WorldUpgradeBathHouse",
        "requiredTool": None,
        "defaultDirection": "nw",
        "aliases": ("hot_springs", "hotsprings", "bathhouse", "温泉", "浴池", "泡澡"),
    },
    "taverna": {
        "poiId": "taverna",
        "nameZh": "十字路酒馆",
        "room": "Hub_Main",
        "obstacleName": "TavernaCelebration",
        "objectId": 800741,
        "interactFunc": "UseTaverna",
        "unlockUpgrade": "WorldUpgradeTaverna",
        "requiredTool": None,
        "defaultDirection": "sw",
        "aliases": ("taverna", "tavern", "酒馆", "旅店", "喝酒"),
    },
    "quest_log": {
        "poiId": "quest_log",
        "nameZh": "命运之书",
        "room": "Hub_Main",
        "obstacleName": "QuestLog",
        "objectId": None,
        "interactFunc": "UseQuestLog",
        "unlockUpgrade": "WorldUpgradeQuestLog",
        "requiredTool": None,
        "defaultDirection": "n",
        "aliases": ("quest_log", "fated_list", "命运之书", "预言板", "任务板"),
    },
    "weapon_shop": {
        "poiId": "weapon_shop",
        "nameZh": "暗夜银池",
        "room": "Hub_PreRun",
        "obstacleName": "WeaponShop",
        "objectId": 558210,
        "interactFunc": "UseWeaponShop",
        "unlockUpgrade": None,
        "requiredTool": None,
        "defaultDirection": "se",
        "aliases": ("weapon_shop", "silver_pool", "weapons", "银池", "武器架", "武器", "换武器", "武器形态"),
    },
    "arcana_altar": {
        "poiId": "arcana_altar",
        "nameZh": "阿卡那祭坛",
        "room": "Hub_PreRun",
        "obstacleName": "MetaUpgradeWorldObject",
        "objectId": None,
        "interactFunc": "OpenMetaUpgradeCardScreen",
        "unlockUpgrade": None,
        "requiredTool": None,
        "defaultDirection": "sw",
        "aliases": ("arcana_altar", "arcana", "tarot", "塔罗", "塔罗坛", "阿卡那", "祭坛"),
    },
    "bounty_board": {
        "poiId": "bounty_board",
        "nameZh": "漆黑之石",
        "room": "Hub_PreRun",
        "obstacleName": "BountyBoard",
        "objectId": 561146,
        "interactFunc": "UseBountyBoard",
        "unlockUpgrade": "WorldUpgradeBountyBoard",
        "requiredTool": None,
        "defaultDirection": "e",
        "aliases": ("bounty_board", "pitch_black_stone", "混沌试炼", "漆黑之石", "试炼板"),
    },
    "shrine": {
        "poiId": "shrine",
        "nameZh": "暗夜誓约台",
        "room": "Hub_PreRun",
        "obstacleName": "Shrine",
        "objectId": 589694,
        "interactFunc": "UseShrineObject",
        "unlockUpgrade": None,
        "requiredTool": None,
        "defaultDirection": "se",
        "aliases": ("shrine", "oath", "誓约台", "热度", "暗夜誓约"),
    },
}

# ------------------------------------------------------------------ helpers --


def _is_finite_num(v: Any) -> bool:
    return isinstance(v, (int, float)) and not isinstance(v, bool) and math.isfinite(float(v))


def _parse_pos(pos: Any) -> tuple[float, float] | None:
    if isinstance(pos, (list, tuple)) and len(pos) >= 2 and _is_finite_num(pos[0]) and _is_finite_num(pos[1]):
        return float(pos[0]), float(pos[1])
    if isinstance(pos, dict) and _is_finite_num(pos.get("x")) and _is_finite_num(pos.get("y")):
        return float(pos["x"]), float(pos["y"])
    return None


def _unit_vec(dx: float, dy: float) -> tuple[float, float]:
    mag = math.hypot(dx, dy)
    if mag < 1e-6:
        return 0.0, 0.0
    return dx / mag, dy / mag


def _viewport_from_snapshot(snapshot: dict[str, Any] | None, fallback_pos: tuple[float, float] | None = None) -> dict[str, float] | None:
    if not isinstance(snapshot, dict):
        if fallback_pos is not None:
            return {
                "centerX": fallback_pos[0],
                "centerY": fallback_pos[1],
                "halfW": VIEWPORT_HALF_W,
                "halfH": VIEWPORT_HALF_H,
            }
        return None
    vp = snapshot.get("viewport")
    hero = snapshot.get("hero") if isinstance(snapshot.get("hero"), dict) else None
    hx = float(hero["x"]) if hero and _is_finite_num(hero.get("x")) else (fallback_pos[0] if fallback_pos else None)
    hy = float(hero["y"]) if hero and _is_finite_num(hero.get("y")) else (fallback_pos[1] if fallback_pos else None)
    if isinstance(vp, dict):
        cx = float(vp["centerX"]) if _is_finite_num(vp.get("centerX")) else hx
        cy = float(vp["centerY"]) if _is_finite_num(vp.get("centerY")) else hy
        hw = float(vp["halfW"]) if _is_finite_num(vp.get("halfW")) else VIEWPORT_HALF_W
        hh = float(vp["halfH"]) if _is_finite_num(vp.get("halfH")) else VIEWPORT_HALF_H
        if cx is not None and cy is not None:
            return {"centerX": cx, "centerY": cy, "halfW": hw, "halfH": hh}
    if hx is not None and hy is not None:
        return {"centerX": hx, "centerY": hy, "halfW": VIEWPORT_HALF_W, "halfH": VIEWPORT_HALF_H}
    return None


def _in_viewport(item: dict[str, Any], viewport: dict[str, float] | None) -> bool:
    if viewport is None:
        return True
    ix = item.get("useX") if _is_finite_num(item.get("useX")) else item.get("x")
    iy = item.get("useY") if _is_finite_num(item.get("useY")) else item.get("y")
    if not _is_finite_num(ix) or not _is_finite_num(iy):
        return True
    return (
        abs(float(ix) - viewport["centerX"]) <= viewport["halfW"]
        and abs(float(iy) - viewport["centerY"]) <= viewport["halfH"]
    )


def sanitize_enemy(enemy: dict[str, Any]) -> dict[str, Any]:
    """Strip all internal AI/skill/cooldown/aggro fields from an enemy record."""
    return {k: v for k, v in enemy.items() if k not in FORBIDDEN_ENEMY_KEYS}


def sanitize_enemies(
    enemies: list[dict[str, Any]] | None,
    viewport: dict[str, float] | None = None,
    alive_only: bool = False,
) -> list[dict[str, Any]]:
    """Return viewport-filtered, anti-cheat-sanitized enemies only."""
    out: list[dict[str, Any]] = []
    for raw in enemies or []:
        if not isinstance(raw, dict):
            continue
        if alive_only and raw.get("alive") is False:
            continue
        if alive_only and _is_finite_num(raw.get("hp")) and float(raw["hp"]) <= 0:
            continue
        if not _in_viewport(raw, viewport):
            continue
        out.append(sanitize_enemy(raw))
    return out


def sanitize_snapshot(snapshot: dict[str, Any]) -> dict[str, Any]:
    """Enforce the anti-cheat boundary on a raw observation or party snapshot."""
    if not isinstance(snapshot, dict):
        return {}
    clean = {k: v for k, v in snapshot.items() if k not in FORBIDDEN_SNAPSHOT_KEYS}
    vp = _viewport_from_snapshot(clean)
    if isinstance(clean.get("enemies"), list):
        clean["enemies"] = sanitize_enemies(clean["enemies"], viewport=vp)
        clean["enemyCount"] = len([e for e in clean["enemies"] if e.get("alive", True)])
    if isinstance(clean.get("hostileProjectiles"), list):
        clean["hostileProjectiles"] = [
            {k: v for k, v in p.items() if k not in FORBIDDEN_ENEMY_KEYS}
            for p in clean["hostileProjectiles"]
            if isinstance(p, dict) and _in_viewport(p, vp)
        ]
    return clean


def _infer_trait_god(trait_name: str, explicit_god: str | None = None) -> tuple[str | None, str | None]:
    if explicit_god:
        for pref, pair in GOD_PREFIX_TO_NAME.items():
            if explicit_god.lower().startswith(pref.lower()):
                return pair
    for pref, pair in GOD_PREFIX_TO_NAME.items():
        if trait_name.startswith(pref):
            return pair
    return None, None


def _infer_trait_slot(trait_name: str, explicit_slot: str | None = None) -> str | None:
    if explicit_slot:
        return str(explicit_slot)
    if trait_name.endswith("WeaponBoon"):
        return "Melee"
    if trait_name.endswith("SpecialBoon"):
        return "Secondary"
    if trait_name.endswith("CastBoon"):
        return "Ranged"
    if trait_name.endswith("SprintBoon"):
        return "Rush"
    if trait_name.endswith("ManaBoon"):
        return "Mana"
    if trait_name.endswith("Keepsake"):
        return "Keepsake"
    if trait_name.startswith("Spell") and trait_name.endswith("Trait"):
        return "Spell"
    if trait_name.endswith("Aspect"):
        return "Aspect"
    if trait_name.endswith("MetaUpgrade"):
        return "Arcana"
    return None


def infer_trait_curse(trait: dict[str, Any] | str) -> str | None:
    """Resolve a trait name or dict to its retail CombatLogic VulnerabilityEffects category."""
    if isinstance(trait, str):
        name = trait.strip()
        return TRAIT_TO_CURSE.get(name) or EFFECT_TO_CURSE.get(name)
    if not isinstance(trait, dict):
        return None
    for key in ("curse", "curseCategory", "effectName", "effect"):
        val = trait.get(key)
        if isinstance(val, str) and val.strip():
            mapped = EFFECT_TO_CURSE.get(val.strip()) or TRAIT_TO_CURSE.get(val.strip())
            if mapped:
                return mapped
    name = str(trait.get("name") or trait.get("n") or "").strip()
    if name:
        return TRAIT_TO_CURSE.get(name) or EFFECT_TO_CURSE.get(name)
    return None


def _normalize_traits(raw_traits: Any) -> list[dict[str, Any]]:
    out: list[dict[str, Any]] = []
    for item in raw_traits or []:
        if isinstance(item, str):
            name = item.strip()
            if not name:
                continue
            row: dict[str, Any] = {"name": name, "rarity": "Common", "level": 1}
        elif isinstance(item, dict):
            name = str(item.get("name") or item.get("n") or "").strip()
            if not name:
                continue
            row = {
                "name": name,
                "displayName": item.get("displayName"),
                "rarity": str(item.get("rarity") or item.get("r") or "Common"),
                "level": int(item.get("level") or item.get("l") or 1),
            }
            if item.get("slot"):
                row["slot"] = str(item["slot"])
            if item.get("effectName") or item.get("curse"):
                row["effectName"] = item.get("effectName") or item.get("curse")
        else:
            continue
        god_en, god_zh = _infer_trait_god(name)
        slot = _infer_trait_slot(name, row.get("slot"))
        curse = infer_trait_curse(row)
        row["god"] = god_en
        row["godZh"] = god_zh
        row["slot"] = slot
        row["curse"] = curse
        row["isManaRegen"] = name in MANA_REGEN_BOONS
        row["isCrowdControl"] = name in CROWD_CONTROL_TRAITS
        out.append(row)
    return out


def _extract_seats(snapshot: dict[str, Any]) -> dict[int, dict[str, Any]]:
    """Collect normalized per-seat records from party projection and/or hero+allies."""
    seats: dict[int, dict[str, Any]] = {}

    def _merge(seat_num: int, src: dict[str, Any], is_self: bool = False) -> None:
        cur = seats.setdefault(seat_num, {"seat": seat_num, "isSelf": False})
        if is_self:
            cur["isSelf"] = True
        for k, v in src.items():
            if v is not None and k not in FORBIDDEN_SNAPSHOT_KEYS:
                cur[k] = v

    own_seat = snapshot.get("seat")
    hero = snapshot.get("hero") if isinstance(snapshot.get("hero"), dict) else None
    if hero:
        s_num = int(hero.get("seat") or own_seat or 1)
        hero_copy = dict(hero)
        if isinstance(snapshot.get("wallet"), dict) and "wallet" not in hero_copy:
            hero_copy["wallet"] = dict(snapshot["wallet"])
        modals = snapshot.get("modals") if isinstance(snapshot.get("modals"), dict) else {}
        if isinstance(modals.get("boon"), dict) and "openBoon" not in hero_copy:
            hero_copy["openBoon"] = modals["boon"]
        _merge(s_num, hero_copy, is_self=True)

    for ally in snapshot.get("allies") or []:
        if isinstance(ally, dict) and _is_finite_num(ally.get("seat")):
            s_num = int(ally["seat"])
            _merge(s_num, ally, is_self=(own_seat is not None and s_num == int(own_seat)))

    party = snapshot.get("party")
    party_seats = None
    if isinstance(party, dict):
        party_seats = party.get("seats") if isinstance(party.get("seats"), (dict, list)) else party
    elif isinstance(party, list):
        party_seats = party
    elif isinstance(snapshot.get("seats"), (dict, list)):
        party_seats = snapshot["seats"]

    if isinstance(party_seats, dict):
        for k, val in party_seats.items():
            if not isinstance(val, dict):
                continue
            try:
                s_num = int(val.get("seat") if val.get("seat") is not None else k)
            except (TypeError, ValueError):
                continue
            _merge(s_num, val, is_self=(own_seat is not None and s_num == int(own_seat)))
    elif isinstance(party_seats, list):
        for val in party_seats:
            if isinstance(val, dict) and _is_finite_num(val.get("seat")):
                s_num = int(val["seat"])
                _merge(s_num, val, is_self=(own_seat is not None and s_num == int(own_seat)))

    # Optional separate teammateBoons map: { "1": { op, loot, options }, ... }
    tboons = snapshot.get("teammateBoons")
    if isinstance(tboons, dict):
        for k, val in tboons.items():
            if not isinstance(val, dict):
                continue
            try:
                s_num = int(k)
            except (TypeError, ValueError):
                continue
            seats.setdefault(s_num, {"seat": s_num, "isSelf": (own_seat is not None and s_num == int(own_seat))})
            seats[s_num]["openBoon"] = val

    return seats


# ------------------------------------------------------- 1. inspect_party --


def inspect_party_builds(snapshot: dict[str, Any]) -> dict[str, Any]:
    """Read-only cross-seat build, curse, and Origination (源起) synergy analyzer.

    Returns per-seat weapon/aspect/traits/curses/wallet/openBoon status plus
    party-wide Origination double-curse readiness and concrete gap recommendations.
    """
    clean = sanitize_snapshot(snapshot)
    seats_raw = _extract_seats(clean)

    seat_summaries: list[dict[str, Any]] = []
    party_curses: dict[str, list[dict[str, Any]]] = {}
    origination_holders: list[int] = []

    for seat_num in sorted(seats_raw.keys()):
        raw = seats_raw[seat_num]
        traits = _normalize_traits(raw.get("traits"))
        aspect = raw.get("aspect")
        keepsake = raw.get("keepsake")
        mana_boons: list[str] = []
        seat_curses: list[str] = []
        slots_filled: dict[str, str] = {}
        has_origination = bool(raw.get("hasOrigination"))

        for tr in traits:
            tname = tr["name"]
            if tr["slot"] == "Aspect" and not aspect:
                aspect = tname
            if tr["slot"] == "Keepsake" and not keepsake:
                keepsake = tname
            if tr["slot"] in ("Melee", "Secondary", "Ranged", "Rush", "Mana", "Spell"):
                slots_filled[tr["slot"]] = tname
            if tr["isManaRegen"]:
                mana_boons.append(tname)
            if tname == "EffectVulnerabilityMetaUpgrade":
                has_origination = True
            curse = tr["curse"]
            if curse:
                if curse not in seat_curses:
                    seat_curses.append(curse)
                party_curses.setdefault(curse, []).append({"seat": seat_num, "trait": tname})

        # Also respect explicit activeCurses/curses if projected
        for extra_c in raw.get("curses") or []:
            mapped = infer_trait_curse(extra_c)
            if mapped:
                if mapped not in seat_curses:
                    seat_curses.append(mapped)
                party_curses.setdefault(mapped, []).append({"seat": seat_num, "trait": str(extra_c)})

        if has_origination:
            origination_holders.append(seat_num)

        hp = raw.get("hp")
        max_hp = raw.get("maxHp")
        hp_pct = round(float(hp) / float(max_hp), 3) if _is_finite_num(hp) and _is_finite_num(max_hp) and float(max_hp) > 0 else None
        mana = raw.get("mana")
        max_mana = raw.get("maxMana")
        mana_pct = round(float(mana) / float(max_mana), 3) if _is_finite_num(mana) and _is_finite_num(max_mana) and float(max_mana) > 0 else None

        open_boon = raw.get("openBoon")
        has_open_boon = isinstance(open_boon, dict) and bool(open_boon.get("options") or open_boon.get("opts"))

        seat_summaries.append({
            "seat": seat_num,
            "name": raw.get("name") or f"Seat{seat_num}",
            "isSelf": bool(raw.get("isSelf")),
            "online": raw.get("online", True),
            "alive": raw.get("alive", True),
            "pos": _parse_pos(raw),
            "hp": hp,
            "maxHp": max_hp,
            "hpPct": hp_pct,
            "mana": mana,
            "maxMana": max_mana,
            "manaPct": mana_pct,
            "reservedMana": raw.get("reservedMana", 0),
            "lastStands": raw.get("lastStands"),
            "blocked": raw.get("blocked"),
            "weapon": raw.get("weapon"),
            "aspect": aspect,
            "keepsake": keepsake,
            "slotsFilled": slots_filled,
            "manaRegenBoons": mana_boons,
            "curses": [
                {
                    "category": c,
                    "nameZh": VULNERABILITY_CURSES[c]["nameZh"],
                    "god": VULNERABILITY_CURSES[c]["god"],
                    "godZh": VULNERABILITY_CURSES[c]["godZh"],
                }
                for c in sorted(seat_curses)
            ],
            "hasOrigination": has_origination,
            "traits": traits,
            "wallet": dict(raw.get("wallet") or {}) if isinstance(raw.get("wallet"), dict) else {},
            "hasOpenBoon": has_open_boon,
        })

    unique_categories = sorted(party_curses.keys())
    curse_gap = max(0, 2 - len(unique_categories))
    origination_ready = len(unique_categories) >= 2

    overlapping_curses = [
        {
            "category": cat,
            "nameZh": VULNERABILITY_CURSES[cat]["nameZh"],
            "seats": sorted({src["seat"] for src in sources}),
        }
        for cat, sources in sorted(party_curses.items())
        if len({src["seat"] for src in sources}) > 1
    ]

    # Recommend high-reliability curse categories not yet covered by the party
    preferred_order = ("DamageShare", "Root", "Burn", "Weak", "Blind", "Amplify", "Froth", "Curse", "PoseidonWet")
    missing_recommendations: list[dict[str, Any]] = []
    if curse_gap > 0:
        for cat in preferred_order:
            if cat in party_curses:
                continue
            meta = VULNERABILITY_CURSES[cat]
            missing_recommendations.append({
                "category": cat,
                "nameZh": meta["nameZh"],
                "god": meta["god"],
                "godZh": meta["godZh"],
                "recommendedTraits": list(meta["recommendedTraits"]),
                "reason": f"补齐「{meta['godZh']}·{meta['nameZh']}」即可与队伍现有诅咒跨席凑齐「源起」双诅咒增伤",
            })
            if len(missing_recommendations) >= 4:
                break

    if origination_ready:
        names = " + ".join(VULNERABILITY_CURSES[c]["nameZh"] for c in unique_categories)
        orig_summary = f"全队已覆盖 {len(unique_categories)} 种独立诅咒（{names}），满足「源起」跨席双诅咒增伤触发条件"
    elif len(unique_categories) == 1:
        only = VULNERABILITY_CURSES[unique_categories[0]]
        top_rec = missing_recommendations[0] if missing_recommendations else None
        rec_str = f"建议补「{top_rec['godZh']}·{top_rec['nameZh']}」" if top_rec else "建议任一席补第二种神明诅咒"
        orig_summary = f"全队目前仅有 1 种诅咒（{only['godZh']}·{only['nameZh']}），差 1 种触发「源起」，{rec_str}"
    else:
        orig_summary = "全队尚无任何神明诅咒，建议双席分别拿不同神祇的诅咒祝福（如赫拉牵连 + 得墨忒尔冻结/赫斯提亚灼烧）凑「源起」"

    result: dict[str, Any] = {
        "room": clean.get("room"),
        "seatCount": len(seat_summaries),
        "seats": seat_summaries,
        "partyCurses": [
            {
                "category": cat,
                "nameZh": VULNERABILITY_CURSES[cat]["nameZh"],
                "god": VULNERABILITY_CURSES[cat]["god"],
                "godZh": VULNERABILITY_CURSES[cat]["godZh"],
                "sources": party_curses[cat],
            }
            for cat in unique_categories
        ],
        "origination": {
            "ready": origination_ready,
            "uniqueCurseCount": len(unique_categories),
            "requiredCurseCount": 2,
            "curseGap": curse_gap,
            "holders": origination_holders,
            "overlappingCurses": overlapping_curses,
            "recommendations": missing_recommendations,
            "summary": orig_summary,
        },
    }
    if "camp" in clean or "shopItems" in clean:
        result["campEconomy"] = inspect_camp_economy(clean)
    return result


# ------------------------------------------- 2. inspect_teammate_boon_choices --


def _normalize_boon_modal(raw_boon: dict[str, Any] | None) -> dict[str, Any] | None:
    if not isinstance(raw_boon, dict):
        return None
    raw_opts = raw_boon.get("options") if isinstance(raw_boon.get("options"), list) else raw_boon.get("opts")
    if not isinstance(raw_opts, list) or not raw_opts:
        return None
    opts: list[dict[str, Any]] = []
    for idx, item in enumerate(raw_opts, start=1):
        if not isinstance(item, dict):
            continue
        name = str(item.get("name") or item.get("n") or "").strip()
        if not name:
            continue
        opts.append({
            "index": int(item.get("index") or idx),
            "name": name,
            "displayName": item.get("displayName") or name,
            "rarity": str(item.get("rarity") or item.get("r") or "Common"),
            "level": int(item.get("level") or item.get("l") or 1),
            "replaces": item.get("replaces") or item.get("rep"),
            "slot": item.get("slot"),
        })
    if not opts:
        return None
    return {
        "opportunity": raw_boon.get("opportunity") or raw_boon.get("op"),
        "loot": raw_boon.get("loot"),
        "lootDisplayName": raw_boon.get("lootDisplayName") or raw_boon.get("loot"),
        "stack": bool(raw_boon.get("stack")),
        "options": opts,
    }


def inspect_teammate_boon_choices(snapshot: dict[str, Any], target_seat: int) -> dict[str, Any]:
    """Inspect a teammate's (or own seat's) active 3-choice boon modal with cross-seat synergy advice."""
    clean = sanitize_snapshot(snapshot)
    party_info = inspect_party_builds(clean)
    seats_raw = _extract_seats(clean)

    target_raw = seats_raw.get(int(target_seat))
    target_summary = next((s for s in party_info["seats"] if s["seat"] == int(target_seat)), None)
    if target_raw is None or target_summary is None:
        return {
            "seat": int(target_seat),
            "open": False,
            "reason": f"未在当前快照中找到席位 {target_seat}",
            "options": [],
            "recommendedIndex": None,
            "recommendedName": None,
            "summaryText": f"当前快照没有席位 {target_seat} 的数据。",
        }

    modal = _normalize_boon_modal(target_raw.get("openBoon"))
    if modal is None:
        return {
            "seat": int(target_seat),
            "name": target_summary["name"],
            "open": False,
            "reason": "该席位当前未打开祝福三选一菜单",
            "options": [],
            "recommendedIndex": None,
            "recommendedName": None,
            "summaryText": f"{target_summary['name']} 当前没有打开祝福三选一界面。",
        }

    party_curse_set = {c["category"] for c in party_info["partyCurses"]}
    curse_gap = party_info["origination"]["curseGap"]
    target_slots = target_summary["slotsFilled"]
    target_has_mana = bool(target_summary["manaRegenBoons"])
    target_mana_low = (
        target_summary["manaPct"] is not None and target_summary["manaPct"] <= 0.3
    )

    evaluated: list[dict[str, Any]] = []
    for opt in modal["options"]:
        name = opt["name"]
        god_en, god_zh = _infer_trait_god(name)
        slot = _infer_trait_slot(name, opt.get("slot"))
        curse = infer_trait_curse(name)
        rarity = opt["rarity"]
        rarity_score = RARITY_RANK.get(rarity, 1) * 10
        score = rarity_score
        synergy_tags: list[str] = []
        notes: list[str] = []

        fills_origination = False
        if curse:
            c_meta = VULNERABILITY_CURSES[curse]
            if curse not in party_curse_set and curse_gap > 0:
                fills_origination = True
                score += 45
                synergy_tags.append("origination_gap_fill")
                notes.append(f"可挂「{c_meta['nameZh']}」，直接与队友跨席补齐「源起」双诅咒增伤")
            elif curse not in party_curse_set:
                score += 18
                synergy_tags.append("new_party_curse")
                notes.append(f"新增队伍第 {len(party_curse_set) + 1} 种诅咒「{c_meta['nameZh']}」")
            else:
                synergy_tags.append("duplicate_party_curse")
                notes.append(f"「{c_meta['nameZh']}」队伍已有覆盖，源起不额外叠加")

        if slot in ("Melee", "Secondary", "Ranged", "Rush") and slot not in target_slots and not opt["replaces"]:
            score += 24
            synergy_tags.append("fill_core_slot")
            notes.append(f"填补空缺核心槽位（{slot}）")

        if slot == "Mana" or name in MANA_REGEN_BOONS:
            if not target_has_mana:
                score += 30 if target_mana_low else 22
                synergy_tags.append("mana_sustain")
                notes.append("补齐回蓝位，缓解欧米茄蓄力缺蓝")

        if name in CROWD_CONTROL_TRAITS:
            score += 12
            synergy_tags.append("crowd_control")
            notes.append("附带控场效果，可掩护队友输出")

        if opt["replaces"]:
            # Replacement is attractive when upgrading rarity substantially
            score += 8 if RARITY_RANK.get(rarity, 1) >= 3 else -6
            synergy_tags.append("replaces_existing")
            notes.append(f"将替换现有祝福 {opt['replaces']}")

        if modal["stack"]:
            score += 10
            synergy_tags.append("pom_upgrade")
            notes.append(f"石榴升级至 Lv.{opt['level'] + 1}")

        evaluated.append({
            "index": opt["index"],
            "name": name,
            "displayName": opt["displayName"],
            "god": god_en,
            "godZh": god_zh,
            "slot": slot,
            "rarity": rarity,
            "level": opt["level"],
            "replaces": opt["replaces"],
            "inflictsCurse": curse,
            "curseNameZh": VULNERABILITY_CURSES[curse]["nameZh"] if curse else None,
            "fillsOriginationGap": fills_origination,
            "isManaRegen": name in MANA_REGEN_BOONS,
            "isCrowdControl": name in CROWD_CONTROL_TRAITS,
            "synergyScore": score,
            "synergyTags": synergy_tags,
            "synergyNote": "；".join(notes) if notes else f"常规 {rarity} 祝福强化",
        })

    best = max(evaluated, key=lambda r: (r["synergyScore"], -r["index"]))
    summary = (
        f"{target_summary['name']} 正在选 {modal['lootDisplayName']}（共 {len(evaluated)} 项），"
        f"推荐 #{best['index']} {best['displayName']}（{best['rarity']}）：{best['synergyNote']}。"
    )

    wiki_suggestions: list[dict[str, str]] = []
    for item in evaluated:
        if item["rarity"] in ("Duo", "Legendary"):
            wiki_suggestions.append({
                "query": item["name"],
                "topic": "boon",
                "reason": f"候选包含稀有/双重祝福 {item['displayName']}，可按需异步查 D110 Wiki 确认精确联动数值",
            })

    return {
        "seat": int(target_seat),
        "name": target_summary["name"],
        "open": True,
        "opportunity": modal["opportunity"],
        "loot": modal["loot"],
        "lootDisplayName": modal["lootDisplayName"],
        "stack": modal["stack"],
        "options": evaluated,
        "recommendedIndex": best["index"],
        "recommendedName": best["name"],
        "recommendedDisplayName": best["displayName"],
        "partyOrigination": party_info["origination"],
        "wikiSuggestions": wiki_suggestions,
        "summaryText": summary,
    }


# ----------------------------------------- 3. diagnose_player_ability_issue --


def _normalize_device_type(raw_device: str | None, keybinds: dict[str, Any] | None = None) -> str:
    val = str(raw_device or (keybinds.get("deviceType") if isinstance(keybinds, dict) else "") or "").strip().lower()
    if val in ("keyboard_mouse", "kbm", "kb", "mouse", "keyboard"):
        return "keyboard_mouse"
    if val in ("gamepad_ps", "ps", "ps4", "ps5", "dualsense", "dualshock"):
        return "gamepad_ps"
    if val in ("gamepad_switch", "switch", "switchpro", "nintendo"):
        return "gamepad_switch"
    if val in ("gamepad_xbox", "xbox", "xbox360", "xboxone", "xboxseries", "gamepad", "controller"):
        return "gamepad_xbox"
    return "keyboard_mouse"


def resolve_keybinds(keybinds: dict[str, Any] | None = None, device_type: str | None = None) -> tuple[str, dict[str, str | None]]:
    """Merge player custom keybinds over device defaults, preserving explicit unmapped controls."""
    dev = _normalize_device_type(device_type, keybinds)
    merged: dict[str, str | None] = dict(DEFAULT_KEYBINDS.get(dev, DEFAULT_KEYBINDS["keyboard_mouse"]))
    if isinstance(keybinds, dict):
        src = keybinds.get("bindings") if isinstance(keybinds.get("bindings"), dict) else keybinds
        for raw_k, raw_v in src.items():
            if raw_k in ("deviceType", "gamepadModel", "sprintAutoHold", "useMouse"):
                continue
            canon = ACTION_ALIASES.get(str(raw_k).strip().lower(), str(raw_k).strip())
            if raw_v is None or str(raw_v).strip() in ("", "--", "none", "unmapped", "None"):
                merged[canon] = None
            else:
                merged[canon] = str(raw_v).strip()
    return dev, merged


def _canonical_action(ability: str | None) -> str | None:
    if not ability:
        return None
    key = str(ability).strip()
    if key in ACTION_LABELS_ZH:
        return key
    return ACTION_ALIASES.get(key.lower())


def diagnose_player_ability_issue(
    teammate_state: dict[str, Any],
    keybinds: dict[str, Any] | None = None,
    ability: str | None = None,
) -> dict[str, Any]:
    """Diagnose why a teammate cannot cast/fire an ability and map instructions to their real keybinds."""
    state = teammate_state if isinstance(teammate_state, dict) else {}
    device_type, resolved_kb = resolve_keybinds(
        keybinds,
        device_type=state.get("deviceType"),
    )

    target_action = _canonical_action(ability or state.get("attemptedAbility"))
    issues: list[dict[str, Any]] = []
    steps: list[str] = []

    def _key_label(action_id: str) -> str:
        bound = resolved_kb.get(action_id)
        return bound if bound else f"未绑定({ACTION_LABELS_ZH.get(action_id, action_id)})"

    # 1. Dead / downed check
    hp = state.get("hp")
    if state.get("alive") is False or (_is_finite_num(hp) and float(hp) <= 0):
        issues.append({
            "code": "down_or_dead",
            "severity": 100,
            "summary": "角色当前处于倒地/阵亡状态，无法释放任何技能",
        })
        steps.append("先等队友靠近协助或等状态恢复后再输出")

    # 2. Authority input block check (src/hack/input_route.lua:309, world_view.lua:1280)
    raw_blk = state.get("blocked")
    blk_list: list[str] = []
    if isinstance(raw_blk, str) and raw_blk.strip():
        blk_list = [raw_blk.strip()]
    elif isinstance(raw_blk, list):
        blk_list = [str(x).strip() for x in raw_blk if str(x).strip()]
    block_move_only = bool(state.get("blockMoveOnly"))
    if blk_list or state.get("inputAllowed") is False:
        reason_str = "、".join(blk_list) if blk_list else "系统演出/输入锁"
        if block_move_only:
            issues.append({
                "code": "combat_control_blocked",
                "severity": 90,
                "reasons": blk_list,
                "summary": f"当前攻击控制暂时被锁定（{reason_str}），但仍可移动走位",
            })
            steps.append(f"当前处于 {reason_str}，先走位等技能锁解除")
        else:
            issues.append({
                "code": "input_blocked",
                "severity": 95,
                "reasons": blk_list,
                "summary": f"当前输入被锁定（{reason_str}），无法操作",
            })
            steps.append(f"先结束或等待当前 {reason_str} 完成")

    # 3. Unbound key check
    if target_action and resolved_kb.get(target_action) is None:
        label_zh = ACTION_LABELS_ZH.get(target_action, target_action)
        issues.append({
            "code": "key_unbound",
            "severity": 85,
            "action": target_action,
            "summary": f"「{label_zh}（{target_action}）」当前在控制设置里未绑定按键",
        })
        steps.append(f"打开暂停菜单「控制」设置页，为「{label_zh}」重新绑定按键")

    # 4. Mana / Reserved Mana check (ManaLogic.lua:129-201, 519; HUDLogic.lua:848-905)
    traits = _normalize_traits(state.get("traits"))
    mana_boons = [t["name"] for t in traits if t["isManaRegen"]]
    mana = float(state["mana"]) if _is_finite_num(state.get("mana")) else None
    max_mana = float(state["maxMana"]) if _is_finite_num(state.get("maxMana")) else None
    reserved = float(state["reservedMana"]) if _is_finite_num(state.get("reservedMana")) else 0.0
    avail_max = (max(0.0, max_mana - reserved)) if max_mana is not None else None
    req_mana = float(state["requiredManaCost"]) if _is_finite_num(state.get("requiredManaCost")) else None
    if req_mana is None and target_action in ("Attack1", "Attack2", "Attack3"):
        # Default Omega threshold if player asks why charged/Omega skill won't fire
        req_mana = 10.0 if (mana is not None and mana < 10.0) else None

    if mana is not None and (mana <= 0.0 or (req_mana is not None and mana < req_mana)):
        if avail_max is not None and req_mana is not None and avail_max < req_mana and reserved > 0:
            issues.append({
                "code": "mana_reserved",
                "severity": 82,
                "mana": mana,
                "maxMana": max_mana,
                "reservedMana": reserved,
                "availableMaxMana": avail_max,
                "requiredManaCost": req_mana,
                "summary": f"魔力上限被预留锁死（已预留 {int(reserved)}，可用上限仅 {int(avail_max)}，不足以支付 {int(req_mana)} 魔力）",
            })
            steps.append("本房可用魔力上限因预留不足，改用普通攻击/特技度过本场战斗，后续补魔力上限")
        else:
            issues.append({
                "code": "out_of_mana",
                "severity": 80,
                "mana": mana,
                "maxMana": max_mana,
                "requiredManaCost": req_mana,
                "manaRegenBoons": mana_boons,
                "summary": f"当前蓝量不足（{int(mana)}/{int(max_mana) if max_mana is not None else '?'}），无法释放耗蓝蓄力技能",
            })
            action_key = _key_label(target_action or "Attack3")
            if mana_boons:
                boon_meta = MANA_REGEN_BOONS[mana_boons[0]]
                hint = boon_meta["hintTemplate"].format(
                    Attack1=_key_label("Attack1"),
                    Attack2=_key_label("Attack2"),
                    Attack3=_key_label("Attack3"),
                    Rush=_key_label("Rush"),
                    Use=_key_label("Use"),
                    Shout=_key_label("Shout"),
                )
                steps.append(f"{hint}，回蓝后再按 {action_key} 蓄力")
            else:
                steps.append(f"你目前还没拿回蓝祝福，先等自然回蓝或改用不耗蓝的 {_key_label('Attack2')} 普攻")

    # 5. Hex / Spell check (SpellLogic.lua:205-332)
    spell_traits = [t["name"] for t in traits if t["slot"] == "Spell"]
    if target_action == "Shout" or state.get("checkHex"):
        if not spell_traits and not state.get("hasSpell"):
            issues.append({
                "code": "hex_not_equipped",
                "severity": 75,
                "summary": "当前尚未拾取塞勒涅巫咒，按巫咒键不会生效",
            })
            steps.append("遇到塞勒涅月亮掉落物后拾取巫咒再按 " + _key_label("Shout"))
        elif state.get("blockSpellCharge") is True:
            issues.append({
                "code": "hex_blocked",
                "severity": 74,
                "summary": "巫咒当前正在生效中或被本阶段锁定充能",
            })
            steps.append("等当前巫咒持续结束再重新消耗魔力充能")
        else:
            charge = float(state["spellCharge"]) if _is_finite_num(state.get("spellCharge")) else None
            need = float(state["spellManaRequired"]) if _is_finite_num(state.get("spellManaRequired")) else None
            if charge is not None and need is not None and charge < need:
                remain = max(1, int(math.ceil(need - charge)))
                issues.append({
                    "code": "hex_not_charged",
                    "severity": 73,
                    "spellCharge": charge,
                    "spellManaRequired": need,
                    "manaRemaining": remain,
                    "summary": f"巫咒充能未满（{int(charge)}/{int(need)}），还需消耗 {remain} 点魔力",
                })
                steps.append(f"先用长按 {_key_label('Attack2')}/{_key_label('Attack3')} 消耗 {remain} 魔力充能，再按 {_key_label('Shout')} 放巫咒")

    # 6. Cooldown / Ammo check (HUDLogic.lua:723-746, WeaponLob ammo)
    cooldowns = state.get("cooldowns")
    if isinstance(cooldowns, dict):
        for cd_name, rem in sorted(cooldowns.items()):
            if _is_finite_num(rem) and float(rem) > 0:
                issues.append({
                    "code": "on_cooldown",
                    "severity": 65,
                    "ability": cd_name,
                    "remainingSec": round(float(rem), 2),
                    "summary": f"技能 {cd_name} 仍在冷却中（剩余 {round(float(rem), 1)} 秒）",
                })
                steps.append(f"等 {cd_name} 冷却转好（约 {round(float(rem), 1)} 秒）后再按")
    if _is_finite_num(state.get("ammo")) and float(state["ammo"]) <= 0:
        issues.append({
            "code": "ammo_empty",
            "severity": 68,
            "summary": "武器颅骨弹药已打空，需先回收地上的颅骨",
        })
        steps.append(f"按 {_key_label('Rush')} 冲刺或用 {_key_label('Attack3')} 特技冲过去捡回颅骨")

    # 7. Unlock check
    if state.get("unlocked") is False:
        issues.append({
            "code": "not_unlocked",
            "severity": 70,
            "summary": "该技能/形态/工具尚未在营地解锁",
        })
        steps.append("回到三岔路口在银池或大釜完成解锁")

    issues.sort(key=lambda item: -int(item["severity"]))
    primary_cause = issues[0]["code"] if issues else "ready"

    if not issues:
        act_str = (
            f"「{ACTION_LABELS_ZH.get(target_action, target_action)}」按键为 {_key_label(target_action)}"
            if target_action
            else f"普攻={_key_label('Attack2')} / 特技={_key_label('Attack3')} / 法阵={_key_label('Attack1')} / 冲刺={_key_label('Rush')}"
        )
        coach_reply = f"状态正常，没有蓝空或输入锁问题（{act_str}）。"
    elif primary_cause == "out_of_mana" and mana_boons:
        boon_meta = MANA_REGEN_BOONS[mana_boons[0]]
        action_key = _key_label(target_action or "Attack3")
        hint = boon_meta["hintTemplate"].format(
            Attack1=_key_label("Attack1"),
            Attack2=_key_label("Attack2"),
            Attack3=_key_label("Attack3"),
            Rush=_key_label("Rush"),
            Use=_key_label("Use"),
            Shout=_key_label("Shout"),
        )
        coach_reply = f"你蓝都空了，{hint}，再按 {action_key} 蓄力！"
    else:
        coach_reply = issues[0]["summary"] + (f"；建议：{steps[0]}。" if steps else "。")

    return {
        "primaryCause": primary_cause,
        "ready": len(issues) == 0,
        "deviceType": device_type,
        "attemptedAbility": target_action,
        "resolvedKeybinds": resolved_kb,
        "issues": issues,
        "actionableSteps": steps,
        "coachReply": coach_reply,
    }


# ---------------------------------------------- 4. compute_squad_directive --


_INTENT_ALIASES: list[tuple[str, tuple[str, ...]]] = [
    ("come_here", ("come_here", "rally", "regroup", "come", "过来", "你过来", "集合", "靠过来", "跟紧我")),
    ("spread_aoe", ("spread_aoe", "spread", "split", "disperse", "aoe", "离我远点", "离远点", "散开", "分散", "防aoe", "防 aoe")),
    ("crowd_control", ("crowd_control", "cc", "freeze", "root", "控怪", "帮我控", "冻住", "铺法阵", "控一下")),
    ("pull_aggro", ("pull_aggro", "aggro", "taunt", "peel", "拉怪", "拉仇恨", "拉一下追我的怪", "追我的怪", "吸引火力", "帮我拉")),
    ("visit_poi", ("visit_poi", "poi", "go_to_poi", "去码头", "钓鱼", "去大釜", "看配方", "去武器", "去经纪人", "去温泉", "去酒馆", "去花园", "去邮箱", "去塔罗")),
]


def normalize_squad_intent(raw_intent: str) -> str | None:
    text = str(raw_intent or "").strip().lower()
    if not text:
        return None
    for canonical, aliases in _INTENT_ALIASES:
        if text == canonical:
            return canonical
    for canonical, aliases in _INTENT_ALIASES:
        for alias in aliases:
            if alias in text:
                return canonical
    return None


def resolve_crossroads_poi(query: str | dict[str, Any] | None) -> dict[str, Any] | None:
    if isinstance(query, dict):
        poi_id = str(query.get("poiId") or query.get("id") or "").strip().lower()
        if poi_id in CROSSROADS_POIS:
            merged = dict(CROSSROADS_POIS[poi_id])
            if _parse_pos(query):
                merged["pos"] = _parse_pos(query)
            return merged
        name = str(query.get("name") or query.get("type") or "").strip()
        if name:
            resolved = resolve_crossroads_poi(name)
            if resolved:
                if _parse_pos(query):
                    resolved["pos"] = _parse_pos(query)
                return resolved
        return None
    text = str(query or "").strip().lower()
    if not text:
        return None
    if text in CROSSROADS_POIS:
        return dict(CROSSROADS_POIS[text])
    for poi in CROSSROADS_POIS.values():
        for alias in poi["aliases"]:
            if alias in text:
                return dict(poi)
    return None


def _dir_blocked(dx: float, dy: float, nearby_clearance: dict[str, Any] | None) -> bool:
    if not isinstance(nearby_clearance, dict):
        return False
    blocked = {str(d).upper() for d in (nearby_clearance.get("blocked") or [])}
    if not blocked:
        return False
    ux, uy = _unit_vec(dx, dy)
    if ux == 0.0 and uy == 0.0:
        return False
    best_name = None
    best_dot = -2.0
    for name, (vx, vy) in RADAR_DIR_VECS.items():
        dot = ux * vx + uy * vy
        if dot > best_dot:
            best_dot = dot
            best_name = name
    return best_name in blocked


def _in_forbidden_zone(x: float, y: float, forbidden_zones: list[dict[str, Any]] | None) -> bool:
    for z in forbidden_zones or []:
        if not isinstance(z, dict):
            continue
        zx, zy = z.get("x"), z.get("y")
        rad = z.get("radius", 220.0)
        if _is_finite_num(zx) and _is_finite_num(zy) and _is_finite_num(rad):
            if math.hypot(x - float(zx), y - float(zy)) < float(rad) + 20.0:
                return True
    return False


def _choose_safe_waypoint(
    origin: tuple[float, float],
    desired: tuple[float, float],
    nearby_clearance: dict[str, Any] | None = None,
    forbidden_zones: list[dict[str, Any]] | None = None,
    anchor: tuple[float, float] | None = None,
    min_dist_from_anchor: float = 0.0,
) -> tuple[float, float, bool]:
    """Adjust a desired waypoint around blocked radar sectors and forbidden door disks."""
    ox, oy = origin
    tx, ty = desired
    if not _dir_blocked(tx - ox, ty - oy, nearby_clearance) and not _in_forbidden_zone(tx, ty, forbidden_zones):
        return round(tx, 1), round(ty, 1), False

    dist = max(140.0, math.hypot(tx - ox, ty - oy))
    base_ang = math.atan2(ty - oy, tx - ox)
    for step_deg in (45, -45, 90, -90, 135, -135, 180):
        ang = base_ang + math.radians(step_deg)
        cx = ox + math.cos(ang) * dist
        cy = oy + math.sin(ang) * dist
        if _dir_blocked(cx - ox, cy - oy, nearby_clearance):
            continue
        if _in_forbidden_zone(cx, cy, forbidden_zones):
            continue
        if anchor is not None and min_dist_from_anchor > 0:
            if math.hypot(cx - anchor[0], cy - anchor[1]) < min_dist_from_anchor:
                continue
        return round(cx, 1), round(cy, 1), True

    # Fallback: push slightly along first open radar direction if available
    if isinstance(nearby_clearance, dict):
        for d in nearby_clearance.get("open") or []:
            vec = RADAR_DIR_VECS.get(str(d).upper())
            if vec:
                cx = ox + vec[0] * min(dist, 240.0)
                cy = oy + vec[1] * min(dist, 240.0)
                if not _in_forbidden_zone(cx, cy, forbidden_zones):
                    return round(cx, 1), round(cy, 1), True
    return round(tx, 1), round(ty, 1), True


def compute_squad_directive(
    intent: str,
    self_pos: tuple[float, float] | dict[str, float],
    teammate_pos: tuple[float, float] | dict[str, float] | None = None,
    *,
    enemies: list[dict[str, Any]] | None = None,
    viewport: dict[str, Any] | None = None,
    nearby_clearance: dict[str, Any] | None = None,
    forbidden_zones: list[dict[str, Any]] | None = None,
    poi: str | dict[str, Any] | None = None,
    self_seat: int | None = None,
    teammate_seat: int | None = None,
    room_name: str | None = None,
    self_traits: list[dict[str, Any]] | None = None,
    world_upgrades: dict[str, Any] | list[str] | None = None,
    unlocked_tools: dict[str, Any] | list[str] | None = None,
) -> dict[str, Any]:
    """Translate a teammate tactical intent into safe, A*-compatible combatPlan & directFast patches.

    Enforces viewport anti-cheat filtering on `enemies` before any target selection.
    """
    s_pos = _parse_pos(self_pos)
    if s_pos is None:
        return {"valid": False, "intent": intent, "reason": "invalid self_pos"}

    norm = normalize_squad_intent(intent)
    if norm is None:
        return {"valid": False, "intent": intent, "reason": f"unsupported squad intent: {intent}"}

    t_pos = _parse_pos(teammate_pos)
    vp = _viewport_from_snapshot({"viewport": viewport} if isinstance(viewport, dict) else None, fallback_pos=s_pos)
    visible_enemies = sanitize_enemies(enemies, viewport=vp, alive_only=True)

    # Check if caller has CC traits
    norm_traits = _normalize_traits(self_traits)
    has_cc_cast = any(t["isCrowdControl"] for t in norm_traits)

    if norm == "come_here":
        if t_pos is None:
            return {"valid": False, "intent": intent, "normalizedIntent": norm, "reason": "teammate_pos required for come_here"}
        dx, dy = s_pos[0] - t_pos[0], s_pos[1] - t_pos[1]
        ux, uy = _unit_vec(dx, dy)
        if ux == 0.0 and uy == 0.0:
            ux, uy = 1.0, 0.0
        # Stop 145px offset from teammate to avoid overlapping sprites
        desired = (t_pos[0] + ux * 145.0, t_pos[1] + uy * 145.0)
        wx, wy, adjusted = _choose_safe_waypoint(s_pos, desired, nearby_clearance, forbidden_zones)
        combat_plan = {
            "stance": "balanced",
            "preferredRangePx": 220.0,
            "primarySkill": "cast" if has_cc_cast else "attack",
            "targetPriority": "护卫队友并清理靠近集合点的敌人",
            "tacticalNote": "向队友集合靠拢并保持 145px 护卫站位",
            "squadDirective": {
                "intent": "come_here",
                "formation": "rally",
                "anchorSeat": teammate_seat,
                "targetPos": {"x": wx, "y": wy},
                "maxDistToAllyPx": 180.0,
                "minDistToAllyPx": 110.0,
                "ttlSec": 12.0,
                "interruptible": True,
            },
        }
        direct_fast = {
            "objective": "go_to_ally",
            "targetSeat": teammate_seat,
            "targetPos": {"x": wx, "y": wy},
            "stance": "balanced",
            "reason": "响应队友集合指令，沿安全 A* 路径靠拢",
        }
        return {
            "valid": True,
            "intent": intent,
            "normalizedIntent": norm,
            "combatPlan": combat_plan,
            "directFast": direct_fast,
            "astarTarget": {"x": wx, "y": wy, "arrivalRadiusPx": 90.0, "clearanceAdjusted": adjusted},
            "visibleEnemyCount": len(visible_enemies),
        }

    if norm == "spread_aoe":
        if t_pos is None:
            return {"valid": False, "intent": intent, "normalizedIntent": norm, "reason": "teammate_pos required for spread_aoe"}
        dx, dy = s_pos[0] - t_pos[0], s_pos[1] - t_pos[1]
        ux, uy = _unit_vec(dx, dy)
        if ux == 0.0 and uy == 0.0:
            ux, uy = 0.0, 1.0
        safe_sep = 420.0
        desired = (t_pos[0] + ux * safe_sep, t_pos[1] + uy * safe_sep)
        wx, wy, adjusted = _choose_safe_waypoint(
            s_pos, desired, nearby_clearance, forbidden_zones,
            anchor=t_pos, min_dist_from_anchor=360.0,
        )
        combat_plan = {
            "stance": "dodge_first",
            "preferredRangePx": 340.0,
            "primarySkill": "special",
            "targetPriority": "保持侧翼分散输出，避免与队友重叠吃范围技",
            "tacticalNote": "与队友拉开 >=380px 防 AOE 站位，远程牵制并留冲刺躲圈",
            "squadDirective": {
                "intent": "spread_aoe",
                "formation": "spread",
                "anchorSeat": teammate_seat,
                "targetPos": {"x": wx, "y": wy},
                "minDistToAllyPx": 380.0,
                "ttlSec": 14.0,
                "interruptible": True,
            },
        }
        direct_fast = {
            "objective": "combat" if visible_enemies else "reposition",
            "targetPos": {"x": wx, "y": wy},
            "stance": "dodge_first",
            "reason": "与队友拉开安全距离防 AOE",
        }
        return {
            "valid": True,
            "intent": intent,
            "normalizedIntent": norm,
            "combatPlan": combat_plan,
            "directFast": direct_fast,
            "astarTarget": {"x": wx, "y": wy, "arrivalRadiusPx": 100.0, "clearanceAdjusted": adjusted},
            "minDistToAllyPx": 380.0,
            "visibleEnemyCount": len(visible_enemies),
        }

    if norm == "crowd_control":
        anchor = t_pos or s_pos
        threats: list[tuple[float, dict[str, Any]]] = []
        for e in visible_enemies:
            ep = _parse_pos(e)
            if ep is None:
                continue
            d = math.hypot(ep[0] - anchor[0], ep[1] - anchor[1])
            threats.append((d, e))
        threats.sort(key=lambda item: item[0])
        near_threats = [e for d, e in threats if d <= 360.0] or ([threats[0][1]] if threats else [])
        target_keys = [e.get("key") or e.get("id") for e in near_threats[:3] if e.get("key") or e.get("id")]

        if near_threats:
            cx = sum(float(e["x"]) for e in near_threats) / len(near_threats)
            cy = sum(float(e["y"]) for e in near_threats) / len(near_threats)
            ux, uy = _unit_vec(s_pos[0] - cx, s_pos[1] - cy)
            if ux == 0.0 and uy == 0.0:
                ux, uy = 1.0, 0.0
            desired = (cx + ux * 240.0, cy + uy * 240.0)
        else:
            ux, uy = _unit_vec(s_pos[0] - anchor[0], s_pos[1] - anchor[1])
            if ux == 0.0 and uy == 0.0:
                ux, uy = 1.0, 0.0
            desired = (anchor[0] + ux * 200.0, anchor[1] + uy * 200.0)

        wx, wy, adjusted = _choose_safe_waypoint(s_pos, desired, nearby_clearance, forbidden_zones)
        combat_plan = {
            "stance": "balanced",
            "preferredRangePx": 250.0,
            "primarySkill": "cast",
            "targetPriority": "优先用法阵与控制祝福定住靠近队友的怪群",
            "tacticalNote": "对贴近队友的可见敌群铺法阵/挂冰冻或目眩控场",
            "squadDirective": {
                "intent": "crowd_control",
                "formation": "cc_cover",
                "anchorSeat": teammate_seat,
                "ccPriority": True,
                "targetEnemyKeys": target_keys,
                "targetPos": {"x": wx, "y": wy},
                "ttlSec": 10.0,
                "interruptible": True,
            },
        }
        direct_fast = {
            "objective": "combat" if near_threats else "go_to_ally",
            "targetPos": {"x": wx, "y": wy},
            "targetKeys": target_keys,
            "stance": "balanced",
            "reason": "向威胁队友的可见敌群移动并铺法阵控怪",
        }
        return {
            "valid": True,
            "intent": intent,
            "normalizedIntent": norm,
            "combatPlan": combat_plan,
            "directFast": direct_fast,
            "astarTarget": {"x": wx, "y": wy, "arrivalRadiusPx": 100.0, "clearanceAdjusted": adjusted},
            "targetEnemies": [
                {"key": e.get("key"), "id": e.get("id"), "type": e.get("type"), "x": e.get("x"), "y": e.get("y")}
                for e in near_threats
            ],
            "visibleEnemyCount": len(visible_enemies),
        }

    if norm == "pull_aggro":
        if t_pos is None:
            return {"valid": False, "intent": intent, "normalizedIntent": norm, "reason": "teammate_pos required for pull_aggro"}
        chasing: list[tuple[float, dict[str, Any]]] = []
        for e in visible_enemies:
            ep = _parse_pos(e)
            if ep is None:
                continue
            d = math.hypot(ep[0] - t_pos[0], ep[1] - t_pos[1])
            chasing.append((d, e))
        chasing.sort(key=lambda item: item[0])
        primary_enemy = chasing[0][1] if chasing else None

        # Kite direction: perpendicular/away from teammate so pulled enemy drags clear of teammate
        if primary_enemy is not None:
            ex, ey = float(primary_enemy["x"]), float(primary_enemy["y"])
            away_x, away_y = _unit_vec(s_pos[0] - t_pos[0], s_pos[1] - t_pos[1])
            if away_x == 0.0 and away_y == 0.0:
                away_x, away_y = _unit_vec(ex - t_pos[0], ey - t_pos[1])
            if away_x == 0.0 and away_y == 0.0:
                away_x, away_y = 1.0, 0.0
            # Intercept within safe attack range of chasing enemy, then kite to pullPoint >= 360px from teammate
            tag_ux, tag_uy = _unit_vec(s_pos[0] - ex, s_pos[1] - ey)
            if tag_ux == 0.0 and tag_uy == 0.0:
                tag_ux, tag_uy = away_x, away_y
            tag_desired = (ex + tag_ux * 210.0, ey + tag_uy * 210.0)
            kite_desired = (t_pos[0] + away_x * 400.0, t_pos[1] + away_y * 400.0)
            tx, ty, adj_tag = _choose_safe_waypoint(s_pos, tag_desired, nearby_clearance, forbidden_zones)
            kx, ky, adj_kite = _choose_safe_waypoint(
                (tx, ty), kite_desired, nearby_clearance, forbidden_zones,
                anchor=t_pos, min_dist_from_anchor=340.0,
            )
            target_keys = [primary_enemy.get("key") or primary_enemy.get("id")]
            adjusted = adj_tag or adj_kite
        else:
            away_x, away_y = _unit_vec(s_pos[0] - t_pos[0], s_pos[1] - t_pos[1])
            if away_x == 0.0 and away_y == 0.0:
                away_x, away_y = 1.0, 0.0
            tx, ty, adjusted = _choose_safe_waypoint(s_pos, (t_pos[0] + away_x * 260.0, t_pos[1] + away_y * 260.0), nearby_clearance, forbidden_zones)
            kx, ky = tx, ty
            target_keys = []

        aggro_note = (
            f"利用 D047 仇恨规则（最后攻击者 {int(D047_LAST_ATTACKER_AGGRO_PROB * 100)}% 吸引仇恨）："
            "先对追击队友的敌人打出一发特技/普攻刷新 lastAttacker，随后向远离队友的拉扯点风筝。"
        )
        combat_plan = {
            "stance": "high_dps",
            "preferredRangePx": 230.0,
            "primarySkill": "special",
            "targetPriority": "立即攻击距离队友最近的追击怪以夺取 80% 仇恨，再反向拉开",
            "tacticalNote": aggro_note,
            "squadDirective": {
                "intent": "pull_aggro",
                "formation": "peel_and_kite",
                "anchorSeat": teammate_seat,
                "aggroRole": "taunt_and_kite",
                "aggroProbability": D047_LAST_ATTACKER_AGGRO_PROB,
                "targetEnemyKeys": [k for k in target_keys if k is not None],
                "tagPos": {"x": tx, "y": ty},
                "kitePos": {"x": kx, "y": ky},
                "ttlSec": 10.0,
                "interruptible": True,
            },
        }
        direct_fast = {
            "objective": "combat" if primary_enemy is not None else "go_to_ally",
            "targetKeys": [k for k in target_keys if k is not None],
            "targetPos": {"x": tx, "y": ty},
            "kitePos": {"x": kx, "y": ky},
            "stance": "high_dps",
            "reason": "抢下追击队友敌人的 80% 仇恨并向外风筝",
        }
        return {
            "valid": True,
            "intent": intent,
            "normalizedIntent": norm,
            "aggroRuleNote": aggro_note,
            "combatPlan": combat_plan,
            "directFast": direct_fast,
            "astarTarget": {"x": tx, "y": ty, "kiteX": kx, "kiteY": ky, "arrivalRadiusPx": 110.0, "clearanceAdjusted": adjusted},
            "targetEnemy": (
                {"key": primary_enemy.get("key"), "id": primary_enemy.get("id"), "type": primary_enemy.get("type"),
                 "x": primary_enemy.get("x"), "y": primary_enemy.get("y")}
                if primary_enemy is not None else None
            ),
            "visibleEnemyCount": len(visible_enemies),
        }

    # norm == "visit_poi"
    resolved_poi = resolve_crossroads_poi(poi or intent)
    if resolved_poi is None:
        return {
            "valid": False,
            "intent": intent,
            "normalizedIntent": norm,
            "reason": f"未识别的营地目标点（{poi or intent}）",
        }

    # Check unlock gates if state provided
    missing_prereqs: list[str] = []
    wu_set = (
        {k for k, v in world_upgrades.items() if v} if isinstance(world_upgrades, dict)
        else set(world_upgrades or ())
    )
    tool_set = (
        {k for k, v in unlocked_tools.items() if v} if isinstance(unlocked_tools, dict)
        else set(unlocked_tools or ())
    )
    if world_upgrades is not None and resolved_poi["unlockUpgrade"] and resolved_poi["unlockUpgrade"] not in wu_set:
        missing_prereqs.append(resolved_poi["unlockUpgrade"])
    if unlocked_tools is not None and resolved_poi["requiredTool"] and resolved_poi["requiredTool"] not in tool_set:
        missing_prereqs.append(resolved_poi["requiredTool"])

    poi_pos = _parse_pos(resolved_poi.get("pos"))
    if poi_pos is not None:
        wx, wy, adjusted = _choose_safe_waypoint(s_pos, poi_pos, nearby_clearance, forbidden_zones)
        astar_target: dict[str, Any] | None = {"x": wx, "y": wy, "arrivalRadiusPx": 140.0, "clearanceAdjusted": adjusted}
    else:
        astar_target = None

    needs_room_switch = bool(room_name and resolved_poi["room"] and room_name != resolved_poi["room"])
    combat_plan = {
        "stance": "balanced",
        "preferredRangePx": 220.0,
        "primarySkill": "attack",
        "targetPriority": "非战斗营地同行",
        "tacticalNote": f"前往 {resolved_poi['nameZh']}（{resolved_poi['room']}）",
        "squadDirective": {
            "intent": "visit_poi",
            "formation": "camp_companion",
            "poiId": resolved_poi["poiId"],
            "poiRoom": resolved_poi["room"],
            "needsRoomSwitch": needs_room_switch,
            "missingPrerequisites": missing_prereqs,
            "ttlSec": 30.0,
            "interruptible": True,
        },
    }
    direct_fast = {
        "objective": "go_to_door" if needs_room_switch else "go_to_poi",
        "poiId": resolved_poi["poiId"],
        "targetRoom": resolved_poi["room"],
        "targetId": resolved_poi["objectId"],
        "exploreDirection": resolved_poi["defaultDirection"],
        "targetPos": {"x": astar_target["x"], "y": astar_target["y"]} if astar_target else None,
        "stance": "balanced",
        "reason": (
            f"{resolved_poi['nameZh']} 尚未解锁（缺少 {', '.join(missing_prereqs)}）"
            if missing_prereqs
            else (
                f"先切图前往 {resolved_poi['room']} 再到 {resolved_poi['nameZh']}"
                if needs_room_switch
                else f"陪伴队友前往 {resolved_poi['nameZh']}"
            )
        ),
    }
    return {
        "valid": True,
        "intent": intent,
        "normalizedIntent": norm,
        "unlocked": len(missing_prereqs) == 0,
        "missingPrerequisites": missing_prereqs,
        "needsRoomSwitch": needs_room_switch,
        "poiMetadata": {
            "poiId": resolved_poi["poiId"],
            "nameZh": resolved_poi["nameZh"],
            "room": resolved_poi["room"],
            "obstacleName": resolved_poi["obstacleName"],
            "objectId": resolved_poi["objectId"],
            "interactFunc": resolved_poi["interactFunc"],
            "unlockUpgrade": resolved_poi["unlockUpgrade"],
            "requiredTool": resolved_poi["requiredTool"],
        },
        "combatPlan": combat_plan,
        "directFast": direct_fast,
        "astarTarget": astar_target,
    }


# ------------------------------------------------ 5. inspect_camp_economy --


def inspect_camp_economy(snapshot: dict[str, Any]) -> dict[str, Any]:
    """Read-only Crossroads camp progression, cauldron shortfall & Charon shop advisor (+ D110 wiki hints)."""
    clean = sanitize_snapshot(snapshot)
    seats_raw = _extract_seats(clean)
    camp = clean.get("camp") if isinstance(clean.get("camp"), dict) else {}

    wallets: dict[int, dict[str, int]] = {}
    online_seats: list[int] = []
    for s_num in sorted(seats_raw.keys()):
        raw = seats_raw[s_num]
        if raw.get("online", True):
            online_seats.append(s_num)
        wal = raw.get("wallet") if isinstance(raw.get("wallet"), dict) else {}
        wallets[s_num] = {str(k): int(v) for k, v in wal.items() if _is_finite_num(v)}

    # Cauldron incantation affordability (src/hack/world_purchase.lua:108-252 team-pay rule)
    cauldron_items: list[dict[str, Any]] = []
    wiki_suggestions: list[dict[str, str]] = []
    seen_wiki: set[str] = set()

    for rec in camp.get("cauldronRecipes") or []:
        if not isinstance(rec, dict) or not rec.get("name"):
            continue
        cost = rec.get("cost") if isinstance(rec.get("cost"), dict) else {}
        shortfalls: list[dict[str, Any]] = []
        for res, need_raw in sorted(cost.items()):
            if not _is_finite_num(need_raw):
                continue
            need = int(need_raw)
            if res in WORLD_RESOURCES:
                have = max((wallets[s].get(res, 0) for s in online_seats), default=0)
                if have < need:
                    shortfalls.append({"seat": "world", "resource": res, "have": have, "need": need, "missing": need - have})
            else:
                for s in online_seats:
                    have = wallets[s].get(res, 0)
                    if have < need:
                        shortfalls.append({"seat": s, "resource": res, "have": have, "need": need, "missing": need - have})
        cauldron_items.append({
            "name": rec["name"],
            "displayName": rec.get("displayName") or rec["name"],
            "purchased": bool(rec.get("purchased")),
            "affordableByTeam": (not rec.get("purchased")) and len(shortfalls) == 0,
            "shortfalls": shortfalls,
        })
        for sf in shortfalls:
            res_name = sf["resource"]
            if res_name not in seen_wiki:
                seen_wiki.add(res_name)
                wiki_suggestions.append({
                    "query": res_name,
                    "topic": "material",
                    "reason": f"大釜配方 {rec.get('displayName') or rec['name']} 缺少材料 {res_name}，可异步查 D110 Wiki 确认产出区域与工具",
                })

    # Weapon & Aspect unlocks (WeaponShopLogic.lua:142-210)
    weapon_unlocks: list[dict[str, Any]] = []
    for item in camp.get("weaponUnlocks") or []:
        if not isinstance(item, dict) or not item.get("name"):
            continue
        seat_num = int(item.get("seat") or clean.get("seat") or (online_seats[0] if online_seats else 1))
        wal = wallets.get(seat_num, {})
        cost = item.get("cost") if isinstance(item.get("cost"), dict) else {}
        short = [
            {"resource": r, "have": wal.get(r, 0), "need": int(n), "missing": int(n) - wal.get(r, 0)}
            for r, n in sorted(cost.items())
            if _is_finite_num(n) and wal.get(r, 0) < int(n)
        ]
        weapon_unlocks.append({
            "name": item["name"],
            "displayName": item.get("displayName") or item["name"],
            "seat": seat_num,
            "unlocked": bool(item.get("unlocked")),
            "affordable": (not item.get("unlocked")) and len(short) == 0,
            "shortfalls": short,
        })

    # Charon shop items (StoreLogic.lua:594-675)
    own_seat = int(clean.get("seat") or (online_seats[0] if online_seats else 1))
    own_gold = wallets.get(own_seat, {}).get("Money", 0)
    shop_advice: list[dict[str, Any]] = []
    for item in clean.get("shopItems") or []:
        if not isinstance(item, dict):
            continue
        cost_gold = int(item["cost"]) if _is_finite_num(item.get("cost")) else None
        affordable = (cost_gold is None) or (own_gold >= cost_gold)
        shop_advice.append({
            "id": item.get("id"),
            "type": item.get("type"),
            "displayName": item.get("displayName") or item.get("type"),
            "cost": cost_gold,
            "affordable": affordable,
            "goldShortfall": max(0, (cost_gold or 0) - own_gold) if cost_gold is not None else 0,
        })

    return {
        "wallets": {str(k): v for k, v in wallets.items()},
        "cauldronRecipes": cauldron_items,
        "weaponUnlocks": weapon_unlocks,
        "charonShop": {
            "seat": own_seat,
            "gold": own_gold,
            "items": shop_advice,
        },
        "wikiSuggestions": wiki_suggestions,
    }


# ----------------------------------------------------------------- Unix CLI --


def _load_json_arg(path_str: str) -> Any:
    if path_str == "-":
        raw = sys.stdin.read()
    else:
        raw = Path(path_str).read_text(encoding="utf-8")
    return json.loads(raw)


def _parse_xy_arg(raw: str) -> tuple[float, float]:
    parts = [p.strip() for p in raw.split(",")]
    if len(parts) != 2:
        raise argparse.ArgumentTypeError(f"position must be 'x,y', got {raw!r}")
    try:
        return float(parts[0]), float(parts[1])
    except ValueError as exc:
        raise argparse.ArgumentTypeError(f"invalid coordinates {raw!r}") from exc


def _format_human(cmd: str, payload: dict[str, Any]) -> str:
    if cmd == "party":
        lines = [f"Party ({payload.get('seatCount', 0)} seats):"]
        for s in payload.get("seats") or []:
            curses = ", ".join(c["nameZh"] for c in s.get("curses") or []) or "无"
            lines.append(
                f"  Seat {s['seat']} ({s['name']}): Weapon={s.get('weapon')} Aspect={s.get('aspect')} "
                f"HP={s.get('hp')}/{s.get('maxHp')} Mana={s.get('mana')}/{s.get('maxMana')} Curses=[{curses}]"
            )
        lines.append("Origination: " + str(payload.get("origination", {}).get("summary", "")))
        return "\n".join(lines)
    if cmd == "boon":
        lines = [str(payload.get("summaryText") or "")]
        for opt in payload.get("options") or []:
            mark = "*" if opt["index"] == payload.get("recommendedIndex") else " "
            lines.append(
                f" {mark} #{opt['index']} {opt['displayName']} ({opt['name']}, {opt['rarity']}, score={opt['synergyScore']}): {opt['synergyNote']}"
            )
        return "\n".join(lines)
    if cmd == "diagnose":
        return f"[{payload.get('primaryCause')}] {payload.get('coachReply', '')}"
    if cmd == "directive":
        if not payload.get("valid"):
            return f"Invalid directive: {payload.get('reason')}"
        return (
            f"Intent={payload.get('normalizedIntent')} | "
            f"Tactic={payload.get('combatPlan', {}).get('tacticalNote', '')} | "
            f"AStar={payload.get('astarTarget')}"
        )
    if cmd == "camp":
        lines = [f"Camp Economy (Gold={payload.get('charonShop', {}).get('gold', 0)}):"]
        for r in payload.get("cauldronRecipes") or []:
            status = "ready" if r["affordableByTeam"] else ("done" if r["purchased"] else f"short({len(r['shortfalls'])})")
            lines.append(f"  Cauldron {r['displayName']}: {status}")
        return "\n".join(lines)
    return json.dumps(payload, ensure_ascii=False, indent=2)


def build_arg_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="party_inspector",
        description="D118 Player-Equivalence Read-Only Party Inspector & Squad Tactics CLI",
    )
    sub = parser.add_subparsers(dest="command", required=True)

    p_party = sub.add_parser("party", help="Inspect cross-seat builds, curses, and Origination synergy")
    p_party.add_argument("--snapshot", required=True, help="Path to observation/party JSON file (or '-' for stdin)")
    p_party.add_argument("--json", action="store_true", help="Output structured JSON")

    p_boon = sub.add_parser("boon", help="Inspect a teammate's active 3-choice boon modal")
    p_boon.add_argument("--snapshot", required=True, help="Path to observation/party JSON file (or '-' for stdin)")
    p_boon.add_argument("--seat", type=int, required=True, help="Target seat number (1-based)")
    p_boon.add_argument("--json", action="store_true", help="Output structured JSON")

    p_diag = sub.add_parser("diagnose", help="Diagnose why a teammate cannot fire an ability with real keybinds")
    p_diag.add_argument("--state", required=True, help="Path to teammate state JSON file (or '-' for stdin)")
    p_diag.add_argument("--keybinds", help="Optional path to player keybinds JSON file")
    p_diag.add_argument("--ability", help="Optional attempted ability (Attack1|Attack2|Attack3|Rush|Use|Shout or alias)")
    p_diag.add_argument("--json", action="store_true", help="Output structured JSON")

    p_dir = sub.add_parser("directive", help="Compute safe squad formation/CC/aggro/POI directive patch")
    p_dir.add_argument("--intent", required=True, help="Squad intent (come_here|spread_aoe|crowd_control|pull_aggro|visit_poi or natural language)")
    p_dir.add_argument("--self-pos", type=_parse_xy_arg, required=True, help="Self hero position as 'x,y'")
    p_dir.add_argument("--teammate-pos", type=_parse_xy_arg, help="Teammate position as 'x,y'")
    p_dir.add_argument("--snapshot", help="Optional observation JSON providing visible enemies, viewport, clearance, room")
    p_dir.add_argument("--poi", help="Optional Crossroads POI name or alias for visit_poi")
    p_dir.add_argument("--room", help="Optional current room name")
    p_dir.add_argument("--teammate-seat", type=int, help="Optional teammate seat number")
    p_dir.add_argument("--json", action="store_true", help="Output structured JSON")

    p_camp = sub.add_parser("camp", help="Inspect camp wallets, cauldron team shortfall, weapons & Charon shop")
    p_camp.add_argument("--snapshot", required=True, help="Path to observation/party JSON file (or '-' for stdin)")
    p_camp.add_argument("--json", action="store_true", help="Output structured JSON")

    return parser


def main(argv: list[str] | None = None) -> int:
    parser = build_arg_parser()
    args = parser.parse_args(argv)
    try:
        if args.command == "party":
            snap = _load_json_arg(args.snapshot)
            result = inspect_party_builds(snap)
        elif args.command == "boon":
            snap = _load_json_arg(args.snapshot)
            result = inspect_teammate_boon_choices(snap, args.seat)
        elif args.command == "diagnose":
            state = _load_json_arg(args.state)
            kb = _load_json_arg(args.keybinds) if args.keybinds else None
            result = diagnose_player_ability_issue(state, keybinds=kb, ability=args.ability)
        elif args.command == "directive":
            snap = sanitize_snapshot(_load_json_arg(args.snapshot)) if args.snapshot else {}
            room_name = args.room or (snap.get("room", {}).get("name") if isinstance(snap.get("room"), dict) else None)
            result = compute_squad_directive(
                args.intent,
                args.self_pos,
                args.teammate_pos,
                enemies=snap.get("enemies"),
                viewport=snap.get("viewport"),
                nearby_clearance=snap.get("nearbyClearance"),
                poi=args.poi,
                teammate_seat=args.teammate_seat,
                room_name=room_name,
            )
        elif args.command == "camp":
            snap = _load_json_arg(args.snapshot)
            result = inspect_camp_economy(snap)
        else:
            parser.error(f"unknown command: {args.command}")
            return 2
    except (OSError, json.JSONDecodeError, ValueError) as exc:
        err = {"ok": False, "error": str(exc)}
        if getattr(args, "json", False):
            print(json.dumps(err, ensure_ascii=False))
        else:
            print(f"error: {exc}", file=sys.stderr)
        return 1

    if getattr(args, "json", False):
        print(json.dumps(result, ensure_ascii=False, indent=2))
    else:
        print(_format_human(args.command, result))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
