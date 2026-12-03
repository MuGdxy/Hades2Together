"""Static audit of stock *Presentation entry functions and native engine calls (D078/D079).

Scans the installed Hades II ``Content/Scripts/*.lua`` corpus to produce:
1. An exhaustive Engine Call Inventory classifying every native/external call
   into ``pure_visual``, ``input_or_time``, ``gameplay``, ``wait_notify``, or
   ``query_debug``.
2. A three-way classification of every ``*Presentation`` function and common
   presentation entry point:
   - ``PureVisual``: no state writes, no gameplay/input engine side effects, no
     blocking ``waitUntil``/input waits. Safe on the authority to replace with
     a fixed ``wait(n)`` no-op (when ``fixed_wait > 0``) or an immediate no-op.
   - ``WaitEvent``: no state writes or gameplay engine side effects, but blocks
     on ``waitUntil`` / control / UI animation events. Under
     ``authorityPresentation = false`` must wait for a client notice or state
     poll with timeout protection (D079).
   - ``StateOrEngine``: writes ``GameState``/``CurrentRun``/``SessionState``/
     ``SessionMapState`` or invokes gameplay Lua / engine calls (e.g.
     ``Teleport``, ``Destroy``, ``Kill``, ``SetUnitProperty``, ``AddInputBlock``,
     ``LoadMapInternal``, ``SpawnUnit``, ``SetInvulnerable``, ``SpendResource``,
     ``AddResource``). Must NEVER be blindly skipped on the authority.

Usage:
    python tools/research/authlean_audit.py [--scripts <path>] [--check]
"""

from __future__ import annotations

import argparse
import json
import os
import re
import sys
from collections import Counter
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
DEFAULT_SCRIPTS = Path(r"C:\Program Files (x86)\Steam\steamapps\common\Hades II\Content\Scripts")
OUT_JSON = ROOT / "tools" / "research" / "authlean_inventory.json"
OUT_DOC = ROOT / "tools" / "research" / "authlean_audit.md"
OUT_LUA = ROOT / "src" / "gameplay" / "presentation_effects.lua"

LUA_KEYWORDS = {
    "if", "elseif", "else", "then", "while", "do", "for", "function",
    "local", "return", "and", "or", "not", "in", "until", "repeat", "end",
}

LUA_BUILTINS = {
    "pairs", "ipairs", "next", "type", "tostring", "tonumber", "unpack",
    "select", "pcall", "xpcall", "error", "assert", "rawget", "rawset",
    "rawequal", "setmetatable", "getmetatable", "loadstring", "dofile",
    "require", "print", "collectgarbage", "load", "set", "get",
}

# Script-file helpers/macros or data-file token false matches that are not
# runtime C++ engine bindings.
NON_ENGINE_TOKENS = {
    "Using", "allocTracker", "char", "customEnemySetFunction", "eq",
    "failedToFireFunction", "func", "gentables", "GhostInspectPointPresentation",
    "newFunctionCall", "noAmmoFunction", "print_r", "random", "randomgaussian",
    "randomint", "randomseed", "serializeString", "shallow_copy", "slotToInt",
    "string_split", "sub_print_r", "unpickle", "utf8strlen", "_isdebug",
    "_istool",
}

# Exhaustive classification of native engine bindings called in Content/Scripts.
# Categories:
#   pure_visual   : VFX, animation, audio, speech, camera, screen UI text/fade,
#                   rumble, lightbar, package loading -> safe to skip on authority.
#   input_or_time : input blocks, control toggles, sim speed, config options ->
#                   must not be blindly skipped (affects input/timing/rules).
#   gameplay      : entity spawn/destroy, movement/teleport, unit/weapon/effect
#                   properties, invulnerability, projectiles, menus, map/save,
#                   Steam platform -> must NOT be skipped.
#   wait_notify   : engine event notification registrations (paired with waitUntil).
#   query_debug   : read-only engine queries and debug/perf helpers.
ENGINE_CATALOG: dict[str, tuple[str, str]] = {
    # ---- pure_visual ----
    "PlaySound": ("pure_visual", "Audio playback"),
    "StopSound": ("pure_visual", "Stop audio playback"),
    "PauseSound": ("pure_visual", "Pause audio playback"),
    "ResumeSound": ("pure_visual", "Resume audio playback"),
    "SwapSound": ("pure_visual", "Swap sound cue"),
    "SetSoundCueValue": ("pure_visual", "Set sound cue parameter"),
    "SetVolume": ("pure_visual", "Adjust audio volume"),
    "SetAudioEffectState": ("pure_visual", "Set audio DSP effect"),
    "SetSoundPosition": ("pure_visual", "Spatial audio position"),
    "SetSoundSource": ("pure_visual", "Bind sound source"),
    "StopAmbientSound": ("pure_visual", "Stop ambient sound"),
    "PlaySpeech": ("pure_visual", "Play voice line cue"),
    "PauseSpeech": ("pure_visual", "Pause speech"),
    "ResumeSpeech": ("pure_visual", "Resume speech"),
    "StopSpeech": ("pure_visual", "Stop speech"),
    "LoadVoiceBank": ("pure_visual", "Load voice bank"),
    "UnloadVoiceBanks": ("pure_visual", "Unload voice banks"),
    "SetAnimation": ("pure_visual", "Play animation on thing"),
    "StopAnimation": ("pure_visual", "Stop animation"),
    "StopUnattachedAnimation": ("pure_visual", "Stop unattached VFX"),
    "SwapAnimation": ("pure_visual", "Swap animation"),
    "CreateAnimation": ("pure_visual", "Spawn visual VFX animation"),
    "CreateAnimations": ("pure_visual", "Spawn multiple VFX animations"),
    "CreateAnimationsBetween": ("pure_visual", "Spawn VFX beam/chain between ids"),
    "SetAnimationFrameTarget": ("pure_visual", "Jump animation frame"),
    "SetAnimationSpeedMultiplier": ("pure_visual", "Animation playback speed"),
    "AdjustFrame": ("pure_visual", "Adjust animation frame"),
    "GetExistingAnimationPriority": ("pure_visual", "Query animation priority"),
    "BlockVfx": ("pure_visual", "Suppress VFX on target"),
    "SetAlpha": ("pure_visual", "Opacity / fade"),
    "SetColor": ("pure_visual", "Tint color"),
    "SetHSV": ("pure_visual", "HSV color adjustment"),
    "SetRGB": ("pure_visual", "RGB color adjustment"),
    "Flash": ("pure_visual", "Hit-flash visual"),
    "StopFlashing": ("pure_visual", "Stop hit-flash"),
    "AddOutline": ("pure_visual", "Render outline"),
    "RemoveOutline": ("pure_visual", "Remove render outline"),
    "FlipHorizontal": ("pure_visual", "Visual sprite horizontal flip"),
    "FlipVertical": ("pure_visual", "Visual sprite vertical flip"),
    "AdjustZLocation": ("pure_visual", "Visual Z height offset"),
    "Shake": ("pure_visual", "Sprite visual shake"),
    "PanCamera": ("pure_visual", "Camera pan"),
    "FocusCamera": ("pure_visual", "Camera zoom focus"),
    "LockCamera": ("pure_visual", "Camera lock"),
    "AdjustZoom": ("pure_visual", "Camera zoom"),
    "SetCameraClamp": ("pure_visual", "Camera bounds clamp"),
    "ClearCameraClamp": ("pure_visual", "Clear camera bounds"),
    "SetCameraZoomWeight": ("pure_visual", "Camera zoom weight"),
    "CreateCameraWalls": ("pure_visual", "Create camera clamp walls"),
    "DestroyCameraWalls": ("pure_visual", "Destroy camera clamp walls"),
    "ShakeScreen": ("pure_visual", "Screen camera shake"),
    "FadeIn": ("pure_visual", "Screen fade in"),
    "FadeOut": ("pure_visual", "Screen fade out"),
    "AdjustColorGrading": ("pure_visual", "Fullscreen color grading"),
    "AdjustFullscreenBloom": ("pure_visual", "Fullscreen bloom"),
    "AdjustRadialBlurStrength": ("pure_visual", "Fullscreen radial blur strength"),
    "AdjustRadialBlurDistance": ("pure_visual", "Fullscreen radial blur distance"),
    "DrawScreenRelative": ("pure_visual", "Draw thing in screen space"),
    "CreateTextBox": ("pure_visual", "Create UI text box"),
    "ModifyTextBox": ("pure_visual", "Modify UI text box"),
    "DestroyTextBox": ("pure_visual", "Destroy UI text box"),
    "CreateFormatContainer": ("pure_visual", "Create UI text format container"),
    "ModifyFormatContainer": ("pure_visual", "Modify UI text format container"),
    "SpawnScreenObstacle": ("pure_visual", "Spawn UI screen obstacle"),
    "HideTopMenuScreenTooltips": ("pure_visual", "Hide UI tooltips"),
    "TeleportCursor": ("pure_visual", "Move UI gamepad cursor"),
    "LoadPackages": ("pure_visual", "Load texture/asset packages"),
    "UnloadPackages": ("pure_visual", "Unload asset packages"),
    "UnloadPackageGroup": ("pure_visual", "Unload package group"),
    "Rumble": ("pure_visual", "Gamepad rumble vibration"),
    "SetLightBarColor": ("pure_visual", "Controller light bar color"),
    "ModifySubtitles": ("pure_visual", "Subtitle display update"),
    # ---- input_or_time ----
    "AddInputBlock": ("input_or_time", "Block player input"),
    "RemoveInputBlock": ("input_or_time", "Unblock player input"),
    "ToggleControl": ("input_or_time", "Enable/disable control action"),
    "ToggleMove": ("input_or_time", "Enable/disable movement"),
    "EndAllControlSwaps": ("input_or_time", "Clear control swaps"),
    "AddWeaponControl": ("input_or_time", "Register weapon control binding"),
    "AdjustSimulationSpeed": ("input_or_time", "Change world simulation time scale"),
    "SetConfigOption": ("input_or_time", "Write engine config option (may persist or block timer)"),
    # ---- gameplay ----
    "Teleport": ("gameplay", "Move unit/object position immediately"),
    "Move": ("gameplay", "Move unit/obstacle continuously"),
    "Stop": ("gameplay", "Stop unit/obstacle motion"),
    "Halt": ("gameplay", "Halt unit velocity"),
    "Shift": ("gameplay", "Shift unit/obstacle position"),
    "ApplyForce": ("gameplay", "Apply physics impulse"),
    "ApplyUpwardForce": ("gameplay", "Apply vertical impulse"),
    "AngleTowardTarget": ("gameplay", "Turn unit facing toward target"),
    "SetAngle": ("gameplay", "Set unit/projectile facing angle"),
    "SetGoalAngle": ("gameplay", "Set unit turn goal angle"),
    "ObeyGravity": ("gameplay", "Enable physics gravity on unit"),
    "IgnoreGravity": ("gameplay", "Disable physics gravity on unit"),
    "Destroy": ("gameplay", "Destroy engine entity/obstacle/unit"),
    "SpawnUnit": ("gameplay", "Spawn gameplay unit"),
    "SpawnObstacle": ("gameplay", "Spawn obstacle or VFX anchor"),
    "Activate": ("gameplay", "Activate dormant entity"),
    "Attach": ("gameplay", "Attach entity to parent"),
    "Unattach": ("gameplay", "Detach entity from parent"),
    "AttachLua": ("gameplay", "Bind Lua table to engine object"),
    "SwitchAllegiance": ("gameplay", "Change unit team allegiance"),
    "SwitchActiveUnit": ("gameplay", "Switch engine active player unit"),
    "SetAsNonGridManaged": ("gameplay", "Change spatial grid management"),
    "RunPhysicsMethod": ("gameplay", "Invoke physics method on entity"),
    "UpdateAttackTarget": ("gameplay", "Update AI attack target"),
    "SetUnitProperty": ("gameplay", "Modify unit gameplay property"),
    "SetWeaponProperty": ("gameplay", "Modify weapon gameplay property"),
    "SetProjectileProperty": ("gameplay", "Modify projectile property"),
    "SetObstacleProperty": ("gameplay", "Modify obstacle property"),
    "SetLifeProperty": ("gameplay", "Modify life/health property"),
    "SetMoveAIProperty": ("gameplay", "Modify AI movement property"),
    "SetThingProperty": ("gameplay", "Modify thing property (ElapsedTimeMultiplier/Graphic/etc.)"),
    "SetInteractProperty": ("gameplay", "Modify interaction property"),
    "SetScale": ("gameplay", "Modify entity scale (may affect hitbox)"),
    "SetScaleX": ("gameplay", "Modify entity X scale"),
    "SetScaleY": ("gameplay", "Modify entity Y scale"),
    "SetInvulnerable": ("gameplay", "Make unit invulnerable"),
    "SetVulnerable": ("gameplay", "Make unit vulnerable"),
    "SetUntargetable": ("gameplay", "Make unit untargetable"),
    "SetTargetable": ("gameplay", "Make unit targetable"),
    "UseableOn": ("gameplay", "Enable interaction on object"),
    "UseableOff": ("gameplay", "Disable interaction on object"),
    "SetDamageRadiusMultiplier": ("gameplay", "Modify AoE damage radius"),
    "SetNextWaveTime": ("gameplay", "Schedule wave timing"),
    "SetGeometry": ("gameplay", "Modify collision/polygon geometry"),
    "FireWeaponFromUnit": ("gameplay", "Fire weapon from unit"),
    "CreateProjectileFromUnit": ("gameplay", "Spawn projectile from unit"),
    "RunWeaponMethod": ("gameplay", "Invoke weapon method"),
    "EquipWeapon": ("gameplay", "Equip weapon on unit"),
    "UnequipWeapon": ("gameplay", "Unequip weapon from unit"),
    "SwapWeapon": ("gameplay", "Swap unit weapon"),
    "ResetWeapon": ("gameplay", "Reset weapon state"),
    "CancelWeaponFireRequests": ("gameplay", "Cancel queued weapon fire"),
    "EndRamWeapons": ("gameplay", "Interrupt ram weapons"),
    "EndBlinkWeapons": ("gameplay", "Interrupt blink weapons"),
    "BlockProjectileSpawns": ("gameplay", "Block projectile spawns"),
    "ExpireProjectiles": ("gameplay", "Destroy/expire active projectiles"),
    "ArmAndDetonateProjectiles": ("gameplay", "Detonate projectiles"),
    "AttachProjectiles": ("gameplay", "Attach projectiles to unit"),
    "DetachProjectiles": ("gameplay", "Detach projectiles from unit"),
    "RefreshProjectile": ("gameplay", "Refresh projectile state"),
    "SetProjectileScale": ("gameplay", "Modify projectile scale"),
    "UpdateWeaponMana": ("gameplay", "Consume/update weapon mana"),
    "ReloadAmmo": ("gameplay", "Reload weapon ammo"),
    "ApplyEffect": ("gameplay", "Apply status effect"),
    "ApplyEffectFromWeapon": ("gameplay", "Apply weapon status effect"),
    "ClearEffect": ("gameplay", "Clear status effect"),
    "ModifyEffect": ("gameplay", "Modify status effect"),
    "AddEffectBlock": ("gameplay", "Block status effect"),
    "RemoveEffectBlock": ("gameplay", "Unblock status effect"),
    "SetEffectProperty": ("gameplay", "Set status effect property"),
    "AddToGroup": ("gameplay", "Add entity to named group"),
    "RemoveFromGroup": ("gameplay", "Remove entity from named group"),
    "CreateGroup": ("gameplay", "Create named entity group"),
    "InsertGroupInFront": ("gameplay", "Reorder entity group"),
    "InsertGroupBehind": ("gameplay", "Reorder entity group"),
    "AddAutoLockTarget": ("gameplay", "Register auto-aim target"),
    "RemoveAutoLockTarget": ("gameplay", "Remove auto-aim target"),
    "ClearAutoLock": ("gameplay", "Clear auto-aim targets"),
    "ClearUseTarget": ("gameplay", "Clear interaction target"),
    "OpenMenu": ("gameplay", "Open engine menu/screen"),
    "SetMenuOptions": ("gameplay", "Configure engine menu options"),
    "LoadMapInternal": ("gameplay", "Native map transition"),
    "SaveCheckpoint": ("gameplay", "Persist checkpoint to disk"),
    "LoadCheckpoint": ("gameplay", "Load checkpoint from disk"),
    "ValidateCheckpoint": ("gameplay", "Mark checkpoint valid"),
    "SaveProfile": ("gameplay", "Persist profile to disk"),
    "savebinary": ("gameplay", "Serialize save binary"),
    "UnlockAchievement": ("gameplay", "Steam achievement unlock"),
    "SetRichPresence": ("gameplay", "Steam rich presence"),
    "SendProgressionEvents": ("gameplay", "Telemetry/Steam progression"),
    "ClipEvent": ("gameplay", "Steam timeline clip marker"),
    "SetLanguage": ("gameplay", "Change game language"),
    # ---- wait_notify ----
    "NotifyOnControlPressed": ("wait_notify", "Notify on player button press"),
    "NotifyOnControlReleased": ("wait_notify", "Notify on player button release"),
    "NotifyOnInteract": ("wait_notify", "Notify on interact input"),
    "NotifyOnInteractOrControlPressed": ("wait_notify", "Notify on interact or control press"),
    "NotifyOnInputAllowed": ("wait_notify", "Notify when input becomes allowed"),
    "NotifyOnPlayerInput": ("wait_notify", "Notify on any player input"),
    "NotifyOnAnimationTimeRemaining": ("wait_notify", "Notify near end of animation"),
    "NotifyOnStopped": ("wait_notify", "Notify when unit stops moving"),
    "NotifyOnRotationComplete": ("wait_notify", "Notify when rotation finishes"),
    "NotifyOnWeaponCharge": ("wait_notify", "Notify on weapon charge threshold"),
    "NotifyOnCanAttack": ("wait_notify", "Notify when unit can attack"),
    "NotifyOnEffectExpired": ("wait_notify", "Notify when effect expires"),
    "NotifyOnProjectilesDead": ("wait_notify", "Notify when projectiles clear"),
    "NotifyWithinDistance": ("wait_notify", "Notify when units enter distance"),
    "NotifyWithinDistanceAny": ("wait_notify", "Notify when any unit enters distance"),
    "NotifyOutsideDistance": ("wait_notify", "Notify when units leave distance"),
    "NotifyOutsideDistanceAll": ("wait_notify", "Notify when all units leave distance"),
    "CancelNotify": ("wait_notify", "Cancel pending engine notification"),
    # ---- query_debug ----
    "GetIds": ("query_debug", "Query object ids by group"),
    "GetIdsByType": ("query_debug", "Query object ids by type"),
    "GetInactiveIds": ("query_debug", "Query inactive ids"),
    "GetInactiveIdsByType": ("query_debug", "Query inactive ids by type"),
    "GetClosest": ("query_debug", "Query closest object id"),
    "GetClosestIds": ("query_debug", "Query closest object ids"),
    "GetClosestInactiveId": ("query_debug", "Query closest inactive id"),
    "GetClosestUnitOfType": ("query_debug", "Query closest unit of type"),
    "GetFarthest": ("query_debug", "Query farthest object id"),
    "GetIntersectingIds": ("query_debug", "Query intersecting ids"),
    "GetDistance": ("query_debug", "Query distance between ids"),
    "GetAngle": ("query_debug", "Query unit angle"),
    "GetAngleBetween": ("query_debug", "Query angle between two ids"),
    "GetLocation": ("query_debug", "Query unit world position"),
    "GetZLocation": ("query_debug", "Query unit Z height"),
    "GetVelocity": ("query_debug", "Query unit velocity"),
    "GetGroupName": ("query_debug", "Query entity group name"),
    "GetGroupWithSubGroups": ("query_debug", "Query group hierarchy"),
    "GetUnitProperty": ("query_debug", "Query unit property"),
    "GetUnitDataValue": ("query_debug", "Query unit data property"),
    "GetWeaponProperty": ("query_debug", "Query weapon property"),
    "GetWeaponDataValue": ("query_debug", "Query weapon data property"),
    "GetWeaponChargeFraction": ("query_debug", "Query weapon charge fraction"),
    "GetProjectileProperty": ("query_debug", "Query projectile property"),
    "GetProjectileDataValue": ("query_debug", "Query projectile data property"),
    "GetProjectileCount": ("query_debug", "Query active projectile count"),
    "GetInProjectilesBlast": ("query_debug", "Query units in projectile blast"),
    "GetEffectDataValue": ("query_debug", "Query effect data property"),
    "GetEffectTimeRemaining": ("query_debug", "Query effect remaining time"),
    "GetLifeDataValue": ("query_debug", "Query life data property"),
    "GetMoveAIProperty": ("query_debug", "Query AI move property"),
    "GetThingDataValue": ("query_debug", "Query thing data property"),
    "GetBaseDataValue": ("query_debug", "Query base data property"),
    "GetHeroMaxAvailableHealth": ("query_debug", "Query hero max available health"),
    "GetConfigOptionValue": ("query_debug", "Read engine config option"),
    "GetCursorScreenLocation": ("query_debug", "Query cursor screen coordinates"),
    "GetCursorWorldLocation": ("query_debug", "Query cursor world coordinates"),
    "GetAutoLockId": ("query_debug", "Query current auto-lock target"),
    "GetUseTargetId": ("query_debug", "Query current use target"),
    "GetMixingId": ("query_debug", "Query audio mixing id"),
    "GetRandomSacrificeTraitData": ("query_debug", "Query random sacrifice trait"),
    "GetCharmDuration": ("query_debug", "Query charm duration"),
    "GetDisplayName": ("query_debug", "Query localized display name"),
    "HasDisplayName": ("query_debug", "Check localized display name"),
    "GetLanguage": ("query_debug", "Query active language"),
    "GetAvgFps": ("query_debug", "Query average FPS"),
    "GetScrollOffsetFraction": ("query_debug", "Query UI scroll fraction"),
    "GetTime": ("query_debug", "Query engine clock time"),
    "GetUsername": ("query_debug", "Query OS/platform username"),
    "GetName": ("query_debug", "Query object name"),
    "IsAlive": ("query_debug", "Check unit alive"),
    "CanAttack": ("query_debug", "Check unit can attack"),
    "CanMove": ("query_debug", "Check unit can move"),
    "IsWithinDistance": ("query_debug", "Check distance threshold"),
    "IsLocationBlocked": ("query_debug", "Check navigation blocked"),
    "IsLocationValid": ("query_debug", "Check location valid"),
    "IsInvulnerable": ("query_debug", "Check unit invulnerable"),
    "IsUntargetable": ("query_debug", "Check unit untargetable"),
    "IsCharmed": ("query_debug", "Check unit charmed"),
    "IsMoving": ("query_debug", "Check unit moving"),
    "IsUseable": ("query_debug", "Check object useable"),
    "IsControlDown": ("query_debug", "Check control input state"),
    "IsInputAllowed": ("query_debug", "Check player input allowed"),
    "IsHorizontallyFlipped": ("query_debug", "Check sprite flip"),
    "HasEffect": ("query_debug", "Check unit status effect"),
    "HasLineOfSight": ("query_debug", "Check line of sight"),
    "HasMarker": ("query_debug", "Check object marker"),
    "ProjectileExists": ("query_debug", "Check projectile exists"),
    "IdExists": ("query_debug", "Check entity id exists"),
    "NumAlive": ("query_debug", "Count living entities"),
    "DebugPrint": ("query_debug", "Debug log print"),
    "DebugAssert": ("query_debug", "Debug assertion"),
    "PerfStartCapture": ("query_debug", "Start profiler capture"),
    "PerfStopCapture": ("query_debug", "Stop profiler capture"),
    "Track": ("query_debug", "Telemetry/debug counter"),
}

# Screen-only calls (Destroy / SetScale*) are treated as visual UI if every
# call site in the function body clearly passes a ScreenAnchors/screen UI id.
SCREEN_UI_PREFIX_ALLOW = {"Destroy", "SetScale", "SetScaleX", "SetScaleY"}
# Pure screen-UI Lua helpers whose internal SetThingProperty applies only to
# the freshly spawned screen obstacle (UILogic.lua:542 CreateScreenObstacle).
SCREEN_UI_LUA_LEAVES = {"CreateScreenObstacle"}

# Lua-level gameplay gateways whose effects alter world/hero/run state.
GAMEPLAY_LUA = {
    "Kill", "LoadMap", "RequestSave", "Damage", "DamageHero",
    "AddTrait", "AddTraitToHero", "RemoveTrait", "RemoveWeaponTrait",
    "AddResource", "SpendResource", "Heal", "AddMaxHealth", "AddLastStand",
    "EquipPlayerWeapon", "CreateLoot", "CreateStackLoot", "GiveLoot",
    "CreateConsumableItem", "CreateConsumableItemFromData", "DropMoney",
    "SetupUnit", "StartEncounter", "UnlockRoomExits",
    "SetPlayerInvulnerable", "SetPlayerVulnerable",
    "AddSimSpeedChange", "RemoveSimSpeedChange",
    "GameplaySetElapsedTimeMultiplier",
    "FreezePlayerUnit", "UnfreezePlayerUnit", "ToggleCombatControl",
    "AddInteractBlock", "RemoveInteractBlock",
    "AddTimerBlock", "RemoveTimerBlock",
    "RecordEncounterClearStats", "CheckQuestStatus",
    "CheckProgressAchievements", "CheckAchievement", "CheckCodexUnlock",
    "PlayTextLines", "EndCreditsExitTimer", "MelBackToBedroomPresentation",
}

WAIT_CALLS = {
    "waitUntil",
    "NotifyOnControlPressed", "NotifyOnControlReleased",
    "NotifyOnInteract", "NotifyOnInteractOrControlPressed",
    "NotifyOnInputAllowed", "NotifyOnPlayerInput",
    "NotifyOnAnimationTimeRemaining", "NotifyOnStopped",
    "NotifyOnRotationComplete", "NotifyOnWeaponCharge",
    "NotifyOnCanAttack", "NotifyOnEffectExpired", "NotifyOnProjectilesDead",
    "NotifyWithinDistance", "NotifyWithinDistanceAny",
    "NotifyOutsideDistance", "NotifyOutsideDistanceAll",
}

# Presentation-only audio/UI-cache keys (not gameplay state).
IGNORED_STATE_KEYS = {
    "SpeechRecord", "SpeechRecordContexts",
    "LastPlayedRandomLines", "PlayedRandomLines", "PlayingCues",
    "MusicRecord", "MusicEndRecord", "MusicName", "MusicSection",
    "RequirementChecksThisFrame", "InCombatTextStackCount",
    "ShowingInfoBanner", "SpellWorldReadyFx", "DoomContextArtIds",
    "WeaponZoomActive", "BossHealthBarRecord", "BossHealthBarId",
}

STATE_ASSIGN_RE = re.compile(
    r"\b(GameState|CurrentRun|SessionState|SessionMapState)\.([A-Za-z0-9_]+)[\w.\[\]\"']*\s*=[^=]"
)
CALL_RE = re.compile(r"(?<![.:])\b([A-Za-z_][A-Za-z0-9_]*)\s*\(")
THREAD_RE = re.compile(r"\bthread\s*\(\s*([A-Z][A-Za-z0-9_]*)")
NAMED_RE = re.compile(r"\bCallFunctionName\s*\(\s*\"([A-Za-z0-9_]+)\"")
CONST_WAIT_RE = re.compile(r"\b(?:wait|waitUnmodified)\s*\(\s*([0-9]+(?:\.[0-9]+)?)\s*(?:,|\))")
ANY_WAIT_RE = re.compile(r"\b(?:wait|waitUnmodified)\s*\(")

ENTRY_PREFIXES = (
    "RoomEntrance", "BossIntro", "SetupFlashback", "DisplayInfo",
    "FullScreenFade", "PlayerLastStandPresentation",
)
ENTRY_EXTRA = {
    "ShowMemorySequence", "InterstitialWaitForInput",
    "WaitForEndOverlookAdvancedInput", "MoveHeroToRoomPosition",
    "ReattachCameraOnInput", "SpawnCredit", "FreezePlayerUnit",
    "UnfreezePlayerUnit", "HideCombatUI", "ShowCombatUI",
}


def strip_comments(text: str) -> str:
    """Remove Lua block comments and line comments."""
    text = re.sub(r"--\[\[.*?\]\]", "", text, flags=re.S)
    return re.sub(r"--[^\n]*", "", text)


def strip_strings(text: str) -> str:
    """Replace quoted string literals with empty quotes for safe call/assign matching."""
    return re.sub(r'"(?:\\.|[^"\\])*"|\'(?:\\.|[^\'\\])*\'', '""', text)


def parse_scripts(scripts_dir: Path):
    """Parse all *.lua files into global function bodies and all call counts."""
    if not scripts_dir.is_dir():
        raise FileNotFoundError(f"Scripts directory not found: {scripts_dir}")
    defined_all: set[str] = set()
    funcs: dict[str, tuple[str, str]] = {}
    call_counts: Counter[str] = Counter()
    call_files: dict[str, set[str]] = {}

    paths = sorted(scripts_dir.glob("*.lua"))
    for path in paths:
        raw = path.read_text(encoding="utf-8-sig", errors="replace")
        cleaned = strip_comments(raw)
        for m in re.finditer(r"(?m)^\s*(?:local\s+)?function\s+([A-Za-z_][A-Za-z0-9_.:]*)\s*\(", cleaned):
            defined_all.add(m.group(1).split(".")[-1].split(":")[-1])
        for m in re.finditer(r"(?m)^\s*(?:local\s+)?([A-Za-z_][A-Za-z0-9_.]*)\s*=\s*function\s*\(", cleaned):
            defined_all.add(m.group(1).split(".")[-1])

        lines = raw.splitlines()
        i = 0
        while i < len(lines):
            m = re.match(r"^function\s+([A-Za-z_][A-Za-z0-9_]*)\s*\(", lines[i])
            if m:
                name = m.group(1)
                j = i + 1
                while j < len(lines) and not re.match(r"^end\b", lines[j]):
                    j += 1
                body = strip_comments("\n".join(lines[i:j + 1]))
                funcs[name] = (f"{path.name}:{i + 1}", body)
                i = j + 1
            else:
                i += 1

    for path in paths:
        cleaned = strip_strings(strip_comments(path.read_text(encoding="utf-8-sig", errors="replace")))
        for m in CALL_RE.finditer(cleaned):
            tok = m.group(1)
            if tok in LUA_KEYWORDS or tok in LUA_BUILTINS or tok in defined_all or tok in NON_ENGINE_TOKENS:
                continue
            call_counts[tok] += 1
            call_files.setdefault(tok, set()).add(path.name)

    return defined_all, funcs, call_counts, call_files


def _is_non_screen_call(fn: str, body_ns: str) -> bool:
    """Return True if any call to Destroy/SetScale* targets non-screen objects."""
    found_any = False
    for m in re.finditer(r"\b" + fn + r"\s*\(\s*\{([^}]*)\}", body_ns):
        found_any = True
        arg = m.group(1)
        if "ScreenAnchors." in arg or "screen." in arg or "Components" in arg:
            continue
        return True
    if not found_any and re.search(r"\b" + fn + r"\s*\(", body_ns):
        return True
    return False


def _static_wait_info(body_ns: str) -> tuple[float, bool]:
    """Return (sum of constant wait(n)/waitUnmodified(n), has_dynamic_wait)."""
    const_vals = [float(m.group(1)) for m in CONST_WAIT_RE.finditer(body_ns)]
    total_waits = len(ANY_WAIT_RE.findall(body_ns))
    return round(sum(const_vals), 3), total_waits > len(const_vals)


def is_presentation_entry(name: str) -> bool:
    """Return True if function name is *Presentation or a common presentation entry."""
    return (
        name.endswith("Presentation")
        or name in ENTRY_EXTRA
        or any(name.startswith(p) for p in ENTRY_PREFIXES)
    )


def build_audit(scripts_dir: Path) -> dict:
    """Run full engine call and presentation entry audit on Content/Scripts."""
    _, funcs, call_counts, call_files = parse_scripts(scripts_dir)

    unknown_calls = sorted(n for n in call_counts if n not in ENGINE_CATALOG)
    engine_inventory = []
    for name, count in sorted(call_counts.items(), key=lambda x: (-x[1], x[0])):
        cat, desc = ENGINE_CATALOG.get(name, ("unknown", "Uncategorized external call"))
        engine_inventory.append({
            "name": name,
            "category": cat,
            "skip_on_authority": cat in ("pure_visual", "query_debug"),
            "call_count": count,
            "file_count": len(call_files.get(name, ())),
            "desc": desc,
        })

    # Precompute direct properties and call edges for all functions (O(V + E), cycle-safe).
    direct_info: dict[str, dict] = {}
    sync_edges: dict[str, list[str]] = {}
    all_edges: dict[str, list[str]] = {}
    rev_all: dict[str, list[str]] = {n: [] for n in funcs}
    rev_sync: dict[str, list[str]] = {n: [] for n in funcs}

    for name in sorted(funcs):
        loc, body = funcs[name]
        body_ns = strip_strings(body)
        fixed_wait, dynamic_wait = _static_wait_info(body_ns)

        sync_calls = set(CALL_RE.findall(body_ns)) | set(NAMED_RE.findall(body))
        async_calls = set(THREAD_RE.findall(body))
        sync_calls.discard(name)
        async_calls.discard(name)

        direct_waits = sorted(c for c in sync_calls if c in WAIT_CALLS)
        state_hits = []
        for m in STATE_ASSIGN_RE.finditer(body_ns):
            root, key = m.group(1), m.group(2)
            if key in IGNORED_STATE_KEYS or (root == "CurrentRun" and key == "CurrentRoom" and "SpeechRecord" in m.group(0)):
                continue
            state_hits.append(f"{root}.{key}")

        eng_hits = []
        for c in sorted(sync_calls | async_calls):
            if c in GAMEPLAY_LUA:
                eng_hits.append(f"lua:{c}")
            elif c in ENGINE_CATALOG:
                cat = ENGINE_CATALOG[c][0]
                if cat in ("gameplay", "input_or_time"):
                    if c in SCREEN_UI_PREFIX_ALLOW and not _is_non_screen_call(c, body_ns):
                        continue
                    eng_hits.append(f"eng:{c}")

        direct_reason = None
        if state_hits:
            direct_reason = f"writes {', '.join(sorted(set(state_hits)))} ({loc})"
        elif eng_hits:
            direct_reason = f"calls {', '.join(eng_hits)} ({loc})"

        if name in SCREEN_UI_LUA_LEAVES:
            direct_reason = None
            s_callees = []
            a_callees = []
        else:
            s_callees = sorted(c for c in sync_calls if c in funcs and c not in SCREEN_UI_LUA_LEAVES)
            a_callees = sorted(c for c in (sync_calls | async_calls) if c in funcs and c not in SCREEN_UI_LUA_LEAVES)
        sync_edges[name] = s_callees
        all_edges[name] = a_callees
        for c in s_callees:
            rev_sync[c].append(name)
        for c in a_callees:
            rev_all[c].append(name)

        direct_info[name] = {
            "loc": loc,
            "direct_state_reason": direct_reason,
            "direct_waits": direct_waits,
            "fixed_wait": fixed_wait,
            "dynamic_wait": dynamic_wait,
        }

    # Propagate StateOrEngine backwards along all edges (sync + thread).
    state_reason: dict[str, str] = {}
    frontier = []
    for name in sorted(funcs):
        r = direct_info[name]["direct_state_reason"]
        if r:
            state_reason[name] = r
            frontier.append(name)
    while frontier:
        next_frontier = []
        for callee in frontier:
            for caller in sorted(rev_all[callee]):
                if caller not in state_reason:
                    state_reason[caller] = f"via {callee}: {state_reason[callee]}"
                    next_frontier.append(caller)
        frontier = next_frontier

    # Propagate waitUntil/NotifyOn* backwards along synchronous call edges only.
    wait_events: dict[str, set[str]] = {
        name: set(direct_info[name]["direct_waits"])
        for name in funcs
        if direct_info[name]["direct_waits"]
    }
    wait_reason: dict[str, str] = {
        name: f"waits via {', '.join(direct_info[name]['direct_waits'])} ({direct_info[name]['loc']})"
        for name in sorted(wait_events)
    }
    w_frontier = sorted(wait_events)
    while w_frontier:
        next_w = []
        for callee in w_frontier:
            ev_set = wait_events[callee]
            for caller in sorted(rev_sync[callee]):
                c_set = wait_events.setdefault(caller, set())
                before = len(c_set)
                c_set.update(ev_set)
                if caller not in wait_reason:
                    wait_reason[caller] = f"via {callee}: {wait_reason[callee]}"
                    next_w.append(caller)
                elif len(c_set) > before:
                    next_w.append(caller)
        w_frontier = next_w

    entries = []
    for name in sorted(funcs):
        if not is_presentation_entry(name):
            continue
        d = direct_info[name]
        w_evs = sorted(wait_events.get(name, ()))
        if name in state_reason:
            category, reason = "StateOrEngine", state_reason[name]
        elif name in wait_reason:
            category, reason = "WaitEvent", wait_reason[name]
        else:
            category, reason = "PureVisual", f"visual/audio/fixed-wait only ({d['loc']})"
        entries.append({
            "name": name,
            "location": d["loc"],
            "is_star_presentation": name.endswith("Presentation"),
            "category": category,
            "reason": reason,
            "has_wait_until": bool(w_evs),
            "wait_events": w_evs,
            "fixed_wait": d["fixed_wait"],
            "dynamic_wait": d["dynamic_wait"],
        })

    star = [e for e in entries if e["is_star_presentation"]]
    return {
        "scripts_dir": str(scripts_dir),
        "total_global_functions": len(funcs),
        "unknown_engine_calls": unknown_calls,
        "engine_summary": dict(Counter(e["category"] for e in engine_inventory)),
        "star_presentation_summary": dict(Counter(e["category"] for e in star)),
        "all_entry_summary": dict(Counter(e["category"] for e in entries)),
        "engine_calls": engine_inventory,
        "presentations": entries,
    }


def render_json(data: dict) -> str:
    return json.dumps(data, indent=2, ensure_ascii=False) + "\n"


def render_doc(data: dict) -> str:
    eng_sum = data["engine_summary"]
    star_sum = data["star_presentation_summary"]
    all_sum = data["all_entry_summary"]
    star_total = sum(star_sum.values())
    all_total = sum(all_sum.values())

    lines = [
        "# authlean 原版演出入口与引擎调用静态审计（生成文件，勿手改）",
        "",
        "由 `tools/research/authlean_audit.py` 扫描安装版 `Content/Scripts` 生成（`--check` 防漂移）。",
        "",
        "## 1. 统计摘要",
        "",
        f"- 全局 Lua 函数总数：**{data['total_global_functions']}**",
        f"- 原生引擎调用总数：**{len(data['engine_calls'])}**（未分类：{len(data['unknown_engine_calls'])}）",
        f"  - `pure_visual`：{eng_sum.get('pure_visual', 0)}（权威跳过安全）",
        f"  - `query_debug`：{eng_sum.get('query_debug', 0)}（只读查询/调试）",
        f"  - `input_or_time`：{eng_sum.get('input_or_time', 0)}（输入封锁/时间倍率/配置，需保留或按机制接管）",
        f"  - `gameplay`：{eng_sum.get('gameplay', 0)}（玩法级引擎副作用，**禁止跳过**）",
        f"  - `wait_notify`：{eng_sum.get('wait_notify', 0)}（事件等待/通知注册）",
        f"- `*Presentation` 函数合计：**{star_total}**",
        f"  - `PureVisual`：**{star_sum.get('PureVisual', 0)}**（可替换为 `wait(n)` 或空操作）",
        f"  - `WaitEvent`：**{star_sum.get('WaitEvent', 0)}**（无状态写但含同步 `waitUntil`/输入等待）",
        f"  - `StateOrEngine`：**{star_sum.get('StateOrEngine', 0)}**（含状态写或玩法级引擎调用，**禁止跳过**）",
        f"- 全部常见演出入口（含 `RoomEntrance*`/`BossIntro`/`SetupFlashback*`/`DisplayInfo*`/`FullScreenFade*` 等）合计：**{all_total}**",
        f"  - `PureVisual`：**{all_sum.get('PureVisual', 0)}**，`WaitEvent`：**{all_sum.get('WaitEvent', 0)}**，`StateOrEngine`：**{all_sum.get('StateOrEngine', 0)}**",
        "",
        "## 2. 引擎调用清单表",
        "",
        "| 引擎调用 | 类别 | 权威可跳过 | 引用次数 | 文件数 | 说明 |",
        "| --- | --- | --- | ---: | ---: | --- |",
    ]
    for row in data["engine_calls"]:
        skip = "是" if row["skip_on_authority"] else "**否**"
        lines.append(
            f"| `{row['name']}` | `{row['category']}` | {skip} | {row['call_count']} | {row['file_count']} | {row['desc']} |"
        )

    lines.extend([
        "",
        "## 3. PureVisual 与 WaitEvent 演出入口清单",
        "",
        "| 函数 | 位置 | 分类 | 固定等待 (s) | 动态等待 | 依据 |",
        "| --- | --- | --- | ---: | --- | --- |",
    ])
    for row in data["presentations"]:
        if row["category"] in ("PureVisual", "WaitEvent"):
            lines.append(
                f"| `{row['name']}` | `{row['location']}` | `{row['category']}` | {row['fixed_wait']} | {row['dynamic_wait']} | {row['reason']} |"
            )

    lines.extend([
        "",
        "## 4. StateOrEngine 高风险不可跳过函数（含 waitUntil 的条目与核心陷阱）",
        "",
        "| 函数 | 位置 | 含 waitUntil | 依据 |",
        "| --- | --- | --- | --- |",
    ])
    for row in data["presentations"]:
        if row["category"] == "StateOrEngine":
            wu = ",".join(row["wait_events"]) if row["has_wait_until"] else "-"
            lines.append(f"| `{row['name']}` | `{row['location']}` | `{wu}` | {row['reason']} |")

    return "\n".join(lines) + "\n"


def parse_policy_lua(text: str) -> tuple[list[str], dict[str, str]]:
    """Parse src/gameplay/presentation_effects.lua's `sinks` and `waitPolicies` tables."""
    cleaned = strip_comments(text)
    sinks_match = re.search(r"\bsinks\s*=\s*\{(.*?)\}", cleaned, flags=re.S)
    sinks = re.findall(r'"([A-Za-z_][A-Za-z0-9_]*)"', sinks_match.group(1)) if sinks_match else []

    policies: dict[str, str] = {}
    wp_match = re.search(r"\bwaitPolicies\s*=\s*\{(.*)\}\s*$", cleaned, flags=re.S)
    if wp_match:
        for m in re.finditer(r"\b([A-Za-z_][A-Za-z0-9_]*)\s*=\s*\{([^{}]*)\}", wp_match.group(1)):
            kind_m = re.search(r'\bkind\s*=\s*"([^"]+)"', m.group(2))
            if kind_m:
                policies[m.group(1)] = kind_m.group(1)
    return sinks, policies


def verify_policy_lua(scripts_dir: Path, data: dict, lua_path: Path) -> list[str]:
    """Verify src/gameplay/presentation_effects.lua against the installed scripts (B12).

    Enforces:
      1. The retired 93KB static `fixedWait` sleep table is gone.
      2. Every entry in `sinks` is strictly `pure_visual` (or screen-UI leaf
         `CreateScreenObstacle`) — never `gameplay`, `input_or_time`, or `wait_notify`.
      3. Every `WaitEvent` presentation in Content/Scripts is covered by
         `waitPolicies` either directly or because every blocking wait path in
         its synchronous call graph goes through a function in `waitPolicies`.
    """
    problems: list[str] = []
    if not lua_path.is_file():
        return [f"missing policy file: {lua_path}"]
    raw = lua_path.read_text(encoding="utf-8")
    cleaned = strip_comments(raw)
    if "fixedWait" in cleaned:
        problems.append(f"{lua_path} still contains legacy static fixedWait entries")

    sinks, policies = parse_policy_lua(raw)
    if not sinks:
        problems.append(f"{lua_path} defines no pure-visual sinks")
    for name in sinks:
        if name in SCREEN_UI_LUA_LEAVES:
            continue
        cat_info = ENGINE_CATALOG.get(name)
        if cat_info is None:
            problems.append(f"sink {name!r} is not in ENGINE_CATALOG")
        elif cat_info[0] != "pure_visual":
            problems.append(f"sink {name!r} has non-visual category {cat_info[0]!r}")

    # Verify transitive WaitEvent coverage against the synchronous call graph.
    _, funcs, _, _ = parse_scripts(scripts_dir)
    direct_waits: dict[str, set[str]] = {}
    sync_edges: dict[str, list[str]] = {}
    for name, (_, body) in funcs.items():
        body_ns = strip_strings(body)
        sync_calls = (set(CALL_RE.findall(body_ns)) | set(NAMED_RE.findall(body))) - {name}
        direct_waits[name] = {c for c in sync_calls if c in WAIT_CALLS}
        sync_edges[name] = sorted(c for c in sync_calls if c in funcs and c not in SCREEN_UI_LUA_LEAVES)

    def has_uncovered_wait(entry_name: str) -> list[str]:
        """Return any unguarded function reachable synchronously from entry_name that calls WAIT_CALLS."""
        uncovered: list[str] = []
        seen: set[str] = set()
        stack = [entry_name]
        while stack:
            cur = stack.pop()
            if cur in seen or cur in policies:
                continue
            seen.add(cur)
            if direct_waits.get(cur):
                uncovered.append(cur)
            for callee in sync_edges.get(cur, ()):
                if callee not in seen and callee not in policies:
                    stack.append(callee)
        return sorted(uncovered)

    for row in data["presentations"]:
        if row["category"] == "WaitEvent":
            leaks = has_uncovered_wait(row["name"])
            if leaks:
                problems.append(
                    f"WaitEvent {row['name']} has uncovered blocking wait(s) via {', '.join(leaks)}"
                )
    return problems


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Audit Hades II *Presentation and engine calls.")
    parser.add_argument("--scripts", default=os.environ.get("H2T_GAME_SCRIPTS") or str(DEFAULT_SCRIPTS))
    parser.add_argument("--json-out", default=str(OUT_JSON))
    parser.add_argument("--md-out", default=str(OUT_DOC))
    parser.add_argument("--lua-out", default=str(OUT_LUA))
    parser.add_argument("--check", action="store_true")
    args = parser.parse_args(argv)

    scripts_dir = Path(args.scripts)
    data = build_audit(scripts_dir)
    if data["unknown_engine_calls"]:
        print(f"ERROR uncategorized engine calls: {data['unknown_engine_calls']}", file=sys.stderr)
        return 1

    json_text = render_json(data)
    md_text = render_doc(data)
    json_path, md_path, lua_path = Path(args.json_out), Path(args.md_out), Path(args.lua_out)

    if args.check:
        stale = [
            str(p) for p, text in ((json_path, json_text), (md_path, md_text))
            if not p.is_file() or p.read_text(encoding="utf-8") != text
        ]
        policy_errors = verify_policy_lua(scripts_dir, data, lua_path)
        if stale or policy_errors:
            if stale:
                print("stale: " + ", ".join(stale))
            for err in policy_errors:
                print("policy error: " + err)
            return 1
        print("authlean audit current")
        return 0

    json_path.parent.mkdir(parents=True, exist_ok=True)
    md_path.parent.mkdir(parents=True, exist_ok=True)
    json_path.write_text(json_text, encoding="utf-8", newline="\n")
    md_path.write_text(md_text, encoding="utf-8", newline="\n")
    print(f"Engine calls: {data['engine_summary']}")
    print(f"*Presentation: {data['star_presentation_summary']}")
    print(f"All entries: {data['all_entry_summary']}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
