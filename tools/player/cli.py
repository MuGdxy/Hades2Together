"""Pure-player perspective CLI entrypoint and re-export hub for H2T D094.

Strict player-perspective contract:
  1. ZERO cheat primitives: never touches authority commands (god, kill-all,
     teleport, state set, reward take) or authority-only status files.
  2. 100% pure-player observation: reads ONLY this guest seat's own synced view
     (`<guestN>/profile/Hades2Together/player-observe.json`, exported read-only
     by src/client/agent_bridge.lua) + optional screenshot of ONLY this guest's
     own game window (tools/player/window_capture.py).
  3. 100% pure-player actions: drives ONLY stock player input/UI channels:
     - own-input.txt (moveX, moveY, semantic intent tokens, duration, aimDegrees)
     - guestui-cmd.txt (boon click/choose, runclear close, cutscene skip, UI/nav)
     - exit-vote.txt (door vote start/confirm/cancel)
     - talk.txt (dialogue advance/vote/choose)
     - player-thought.txt (pure local overhead thought display, D040-safe)

Implementation is modularized across:
  - `player_view.py`: viewport-framed pure-player view builder & text/UI formatters
  - `seat_client.py`: per-seat controller (`PlayerSeatClient`) & file RPCs
  - `cli.py`: fast-path TCP forwarding, CLI argument parser, and backward-compatible re-exports
"""

from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path
from typing import Any

HERE = Path(__file__).resolve().parent
if str(HERE) not in sys.path:
    sys.path.insert(0, str(HERE))

if __name__ == "__main__":
    from ipc_wire import try_forward_cli_argv  # noqa: E402

    _fast_rc = try_forward_cli_argv(sys.argv[1:])
    if _fast_rc is not None:
        raise SystemExit(_fast_rc)

from agent_tools import (  # noqa: E402
    extract_unified_interactables,
    format_ally_state_text,
    format_interactables_text,
    inspect_ally_state as tool_inspect_ally_state,
    inspect_interactables as tool_inspect_interactables,
)
from blackboard import (  # noqa: E402
    Blackboard,
    default_state_dir,
    normalize_stance,
    write_thought_file,
)
from player_view import (  # noqa: E402
    FORBIDDEN_CHEAT_VERBS,
    FORBIDDEN_ENEMY_KEYS,
    IN_REACH_DIST,
    INTENT_TOKENS,
    NEAR_DIST,
    VIEWPORT_HALF_H,
    VIEWPORT_HALF_W,
    _annotate_relative,
    _distance_tier,
    _format_clearance_line,
    _in_viewport,
    _is_room_wide_door,
    _sanitize_enemy,
    _tier_interactables,
    build_player_view,
    describe_lock_reason,
    effective_in_reach_dist,
    format_fast_observe_text,
    format_intent_tokens,
    format_observe_text,
    format_ui_text,
    inspect_self,
    inspect_ui,
    normalize_input_control,
    normalize_intent_tokens,
    normalize_vec,
    screen_angle_deg,
)
from seat_client import (  # noqa: E402
    PlayerSeatClient,
    _atomic_write_text,
    _read_json_retry,
    default_trio_root,
    resolve_guest_profile,
)


def _reject_cheat_if_any(argv: list[str]) -> None:
    for token in argv:
        low = token.strip().lower()
        if low in FORBIDDEN_CHEAT_VERBS:
            raise SystemExit(
                f"REFUSED: '{token}' is a cheat/authority primitive forbidden in pure-player CLI (D094)."
            )


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="player",
        description="H2T D094 Pure-Player Perspective CLI (strictly zero cheat primitives).",
    )
    parser.add_argument(
        "--seat",
        type=int,
        default=1,
        choices=range(0, 17),
        metavar="SEAT",
        help="Guest seat number (0=auto with --profile-dir, or 1..16)",
    )
    parser.add_argument("--trio-root", default=None, help="Override trio root directory")
    parser.add_argument("--profile-dir", default=None, help="Override guest Hades2Together directory")
    parser.add_argument("--state-dir", default=None, help="Override blackboard state directory")

    sub = parser.add_subparsers(dest="cmd", required=True)

    p_obs = sub.add_parser("observe", help="Read pure-player view from this guest seat")
    p_obs.add_argument("--capture", action="store_true", help="Also capture this guest's own window PNG")
    p_obs.add_argument("--out", default=None, help="Optional screenshot PNG path")
    p_obs.add_argument("--format", choices=("json", "text"), default="json")

    p_brief = sub.add_parser("briefing", help="Read compact 4-line situational briefing (time, teammate proximity/activity, unread chat, alerts)")
    p_brief.add_argument("--format", choices=("text", "json"), default="text")
    p_brief.add_argument("--peek", action="store_true", help="Do not advance unread chat cursor")

    sub.add_parser("inspect-self", help="Read-only self-inspection (HP/Mana/LastStands/Weapon/Traits/Wallet/Clearance)")

    p_ally = sub.add_parser("ally-state", help="Inspect full player-visible state of teammates")
    p_ally.add_argument("--ally-seat", "--target-seat", dest="ally_seat", type=int, default=None, help="Filter by teammate seat")
    p_ally.add_argument("--name", default=None, help="Filter by teammate name substring")
    p_ally.add_argument("--format", choices=("json", "text"), default="json")

    p_int = sub.add_parser("interactables", help="Query unified room interactables (doors/npcs/weapons/rewards/facilities)")
    p_int.add_argument("--kind", default=None, help="Filter by kind (door|npc|weapon|reward|facility|shop)")
    p_int.add_argument("--alert-only", action="store_true", help="Only return interactables with exclamation alert")
    p_int.add_argument("--near-seat", type=int, default=None, help="Only return interactables near a specific seat")
    p_int.add_argument("--limit", type=int, default=None, help="Max items to return")
    p_int.add_argument("--format", choices=("json", "text"), default="json")

    p_shot = sub.add_parser("screenshot", help="Capture ONLY this guest seat's own game window PNG")
    p_shot.add_argument("--out", default=None)
    p_shot.add_argument("--max-width", type=int, default=640)

    p_move = sub.add_parser("move", help="Send pure-player stick movement (optionally with Rush dash)")
    p_move.add_argument("--dx", type=float, required=True)
    p_move.add_argument("--dy", type=float, required=True)
    p_move.add_argument("--seconds", type=float, default=0.35)
    p_move.add_argument("--aim", type=float, default=None)
    p_move.add_argument("--dash", action="store_true")

    p_atk = sub.add_parser("attack", help="Send pure-player semantic combat intent")
    p_atk.add_argument("--kind", default="primary", choices=sorted(set(INTENT_TOKENS.keys())))
    p_atk.add_argument("--dx", type=float, default=0.0)
    p_atk.add_argument("--dy", type=float, default=0.0)
    p_atk.add_argument("--aim", type=float, default=None)
    p_atk.add_argument("--seconds", type=float, default=0.22)

    p_use = sub.add_parser("use", help="Press stock Use/Interact button")
    p_use.add_argument("--seconds", type=float, default=0.25)

    sub.add_parser("stop", help="Release all movement and combat inputs")

    p_boon = sub.add_parser("boon", help="Choose a boon option via guest UI")
    p_boon.add_argument("action", choices=("choose",))
    p_boon.add_argument("choice", help="1-based option index or boon trait name")
    p_boon.add_argument("--opportunity", default=None)

    p_door = sub.add_parser("door", help="Vote on or enter an exit/departure door")
    p_door.add_argument("op", choices=("start", "confirm", "cancel", "enter"))
    p_door.add_argument("door_id", nargs="?", type=int, default=None)
    p_door.add_argument("--name", default=None, help="Optional door name/type substring for 'door enter'")
    p_door.add_argument("--reach", type=float, default=130.0)
    p_door.add_argument("--timeout", type=float, default=20.0)
    p_door.add_argument("--wait-transition", type=float, default=35.0)

    p_rew = sub.add_parser("claim-reward", help="Walk to room reward, press Use, drain Olympian dialogue, and wait for BoonMenu or pickup")
    p_rew.add_argument("--id", dest="target_id", type=int, default=None)
    p_rew.add_argument("--name", default=None)
    p_rew.add_argument("--reach", type=float, default=125.0)
    p_rew.add_argument("--timeout", type=float, default=18.0)
    p_rew.add_argument("--dwell", type=float, default=0.65)

    p_combat = sub.add_parser("combat", help="Run 20 Hz real-time pure-player tactical combat loop until burst/clear")
    p_combat.add_argument("--stance", default="balanced", choices=("high_dps", "balanced", "dodge_first"))
    p_combat.add_argument("--primary-skill", default="primary", choices=("attack", "special", "cast", "primary"))
    p_combat.add_argument("--range", dest="preferred_range", type=float, default=None)
    p_combat.add_argument("--no-cast", action="store_true")
    p_combat.add_argument("--no-special", action="store_true")
    p_combat.add_argument("--no-dash", action="store_true")
    p_combat.add_argument("--priority-target", dest="priority_targets", action="append", default=None)
    p_combat.add_argument("--max-seconds", type=float, default=14.0)
    p_combat.add_argument("--until", default="burst", choices=("burst", "clear"))
    p_combat.add_argument("--no-chat-yield", action="store_true")

    p_talk = sub.add_parser("talk", help="Advance, choose, vote, or complete full NPC dialogue in-process")
    p_talk.add_argument("op", nargs="?", default="advance", choices=("advance", "vote", "choose", "complete"))
    p_talk.add_argument("choice", nargs="?", type=int, default=None)
    p_talk.add_argument("--complete", action="store_true", help="Advance entire NPC dialogue to completion in one resident call")
    p_talk.add_argument("--id", dest="target_id", type=int, default=None, help="Optional NPC ObjectId to walk to first")
    p_talk.add_argument("--name", default=None, help="Optional NPC name/type to walk to first")
    p_talk.add_argument("--reach", type=float, default=145.0)
    p_talk.add_argument("--dwell", type=float, default=0.75, help="Subtitle dwell seconds per line")
    p_talk.add_argument("--default-choice", type=int, default=1)

    p_cut = sub.add_parser("cutscene", help="Skip active cutscene via guest UI")
    p_cut.add_argument("action", choices=("skip",))

    p_ui = sub.add_parser("ui", help="Inspect open UI pages (QuestLog, Dialog, etc.) or interact with page elements")
    p_ui.add_argument("action", choices=("inspect", "select", "click", "scroll", "close", "batch"))
    p_ui.add_argument("target", nargs="?", default=None, help="Target item index/id/key/name, scroll dir, or batch spec")
    p_ui.add_argument("--screen", default=None, help="Optional screen name (e.g. QuestLog, Dialog)")
    p_ui.add_argument("--dwell", type=float, default=0.55, help="Dwell seconds between batch UI actions")
    p_ui.add_argument("--format", choices=("json", "text"), default="json")

    p_inter = sub.add_parser("interact", help="Walk to target (optional), press Use, event-wait for UI open, and inspect")
    p_inter.add_argument("--id", dest="target_id", type=int, default=None)
    p_inter.add_argument("--name", default=None)
    p_inter.add_argument("--kind", default=None)
    p_inter.add_argument("--reach", type=float, default=155.0)
    p_inter.add_argument("--timeout", type=float, default=20.0)
    p_inter.add_argument("--wait-ui", type=float, default=2.0)
    p_inter.add_argument("--format", choices=("json", "text"), default="text")

    p_party = sub.add_parser("party", help="In-game partyVoice subtitle send or inbox read via resident daemon")
    p_party.add_argument("action", choices=("say", "inbox"))
    p_party.add_argument("text", nargs="?", default=None)
    p_party.add_argument("--sender-name", default=None)
    p_party.add_argument("--voice-id", default=None)
    p_party.add_argument("--limit", type=int, default=20)
    p_party.add_argument("--only-new", action="store_true")
    p_party.add_argument("--format", choices=("json", "text"), default="text")

    p_daemon = sub.add_parser("daemon", help="Manage resident pure-player IPC daemon for this seat")
    p_daemon.add_argument("action", choices=("start", "status", "stop"))
    p_daemon.add_argument("--sender-name", default=None)
    p_daemon.add_argument("--voice-id", default=None)
    p_daemon.add_argument("--idle-timeout", type=float, default=1800.0)

    p_nav = sub.add_parser("navigate", help="Pure-player local A* walk to an interactable (NPC/facility/door) or (x,y)")
    p_nav.add_argument("--id", dest="target_id", type=int, default=None, help="Target interactable ObjectId")
    p_nav.add_argument("--name", default=None, help="Substring match on type/displayName/func (e.g. HouseQuestLog, NPC_Dora)")
    p_nav.add_argument("--kind", default=None, help="Filter by kind (npc|facility|door|reward|weapon|shop)")
    p_nav.add_argument("--alert-only", action="store_true", help="Only match interactables with exclamation alert")
    p_nav.add_argument("--x", type=float, default=None, help="Explicit target X")
    p_nav.add_argument("--y", type=float, default=None, help="Explicit target Y")
    p_nav.add_argument("--reach", type=float, default=145.0, help="Stop distance in px (default 145)")
    p_nav.add_argument("--timeout", type=float, default=16.0, help="Max navigation duration in seconds")

    p_th = sub.add_parser("thought", help="Update pure-local overhead thought & stance display on ownHero")
    p_th.add_argument("action", choices=("set", "clear"))
    p_th.add_argument("--text", default="")
    p_th.add_argument("--stance", default="balanced")
    p_th.add_argument("--ttl", type=float, default=20.0)

    p_plan = sub.add_parser("plan", help="Read or patch shared blackboard strategic plan")
    p_plan.add_argument("action", choices=("read", "write"))
    p_plan.add_argument("--json", dest="patch_json", default=None)
    p_plan.add_argument("--stance", default=None)
    p_plan.add_argument("--thought", default=None)
    p_plan.add_argument("--sync-overhead", action="store_true")

    p_ev = sub.add_parser("event", help="Push or read shared blackboard events")
    p_ev.add_argument("action", choices=("push", "read"))
    p_ev.add_argument("--kind", default="note")
    p_ev.add_argument("--summary", default="")
    p_ev.add_argument("--priority", default="normal")
    p_ev.add_argument("--consumer", default=None)
    p_ev.add_argument("--advance", action="store_true")

    p_voice = sub.add_parser("voice", help="Read high-dBFS voice segments from blackboard")
    p_voice.add_argument("--consumer", default="fast")
    p_voice.add_argument("--advance", action="store_true")

    return parser


def _parse_ui_batch_spec(spec: str) -> list[dict[str, Any]]:
    raw = (spec or "").strip()
    if not raw:
        return []
    if raw.startswith("["):
        parsed = json.loads(raw)
        if not isinstance(parsed, list):
            raise ValueError("ui batch JSON must be a list of operation objects")
        return [x for x in parsed if isinstance(x, dict)]
    ops: list[dict[str, Any]] = []
    for part in raw.split(";"):
        part = part.strip()
        if not part:
            continue
        if ":" in part:
            act, tgt = part.split(":", 1)
            ops.append({"action": act.strip(), "target": tgt.strip()})
        else:
            ops.append({"action": part.strip()})
    return ops


def _get_or_wrap_daemon(client: PlayerSeatClient, daemon: Any = None) -> Any:
    if daemon is not None and getattr(daemon, "profile_dir", None) == client.profile_dir.resolve():
        return daemon
    import player_daemon as pd

    inst = pd.PlayerSeatDaemon(profile_dir=client.profile_dir, seat=client.seat)
    inst.client = client
    return inst


def dispatch_parsed_args(client: PlayerSeatClient, args: argparse.Namespace, *, daemon: Any = None) -> int:
    if args.cmd == "daemon":
        import player_daemon as pd

        if args.action == "start":
            res = pd.spawn_background_daemon(
                client.profile_dir,
                seat=client.seat,
                sender_name=args.sender_name,
                voice_id=args.voice_id,
                idle_timeout=args.idle_timeout,
            )
            print(json.dumps(res, ensure_ascii=False))
            return 0 if res.get("ok") else 1
        if args.action == "status":
            res = pd.daemon_status(client.profile_dir)
            print(json.dumps(res, ensure_ascii=False))
            return 0
        if args.action == "stop":
            res = pd.stop_daemon(client.profile_dir)
            print(json.dumps(res, ensure_ascii=False))
            return 0
        return 1
    if args.cmd == "briefing":
        dm = _get_or_wrap_daemon(client, daemon)
        print(dm.tool_briefing(fmt=args.format, advance_unread=not bool(args.peek)))
        return 0
    if args.cmd == "observe":
        view = client.observe(
            capture=args.capture,
            screenshot_path=Path(args.out) if args.out else None,
        )
        if args.format == "text":
            print(format_observe_text(view))
        else:
            print(json.dumps(view, ensure_ascii=False, indent=2))
        return 0
    if args.cmd == "inspect-self":
        print(json.dumps(client.inspect_self(), ensure_ascii=False, indent=2))
        return 0
    if args.cmd == "ally-state":
        res = client.inspect_ally_state(seat=args.ally_seat, name=args.name)
        if args.format == "text":
            print(format_ally_state_text(res))
        else:
            print(json.dumps(res, ensure_ascii=False, indent=2))
        return 0
    if args.cmd == "interactables":
        res = client.inspect_interactables(
            kind=args.kind,
            alert_only=bool(args.alert_only),
            near_seat=args.near_seat,
            limit=args.limit,
        )
        if args.format == "text":
            print(format_interactables_text(res))
        else:
            print(json.dumps(res, ensure_ascii=False, indent=2))
        return 0
    if args.cmd == "screenshot":
        res = client.capture_screenshot(
            out_path=Path(args.out) if args.out else None,
            max_width=args.max_width,
        )
        print(json.dumps(res, ensure_ascii=False))
        return 0 if res.get("ok") else 1
    if args.cmd == "move":
        res = client.move(args.dx, args.dy, seconds=args.seconds, aim_deg=args.aim, dash=args.dash)
        print(json.dumps(res, ensure_ascii=False))
        return 0
    if args.cmd == "attack":
        res = client.attack(args.kind, dx=args.dx, dy=args.dy, aim_deg=args.aim, seconds=args.seconds)
        print(json.dumps(res, ensure_ascii=False))
        return 0
    if args.cmd == "use":
        res = client.use(seconds=args.seconds)
        print(json.dumps(res, ensure_ascii=False))
        return 0
    if args.cmd == "stop":
        print(json.dumps(client.stop(), ensure_ascii=False))
        return 0
    if args.cmd == "boon":
        res = client.boon_choose(args.choice, opportunity=args.opportunity)
        print(json.dumps(res, ensure_ascii=False))
        return 0 if res.get("ok") else 1
    if args.cmd == "door":
        if args.op == "enter":
            dm = _get_or_wrap_daemon(client, daemon)
            res = dm.tool_enter_door(
                target_id=args.door_id,
                name=args.name,
                reach=args.reach,
                timeout=args.timeout,
                wait_transition_sec=args.wait_transition,
            )
            print(json.dumps(res, ensure_ascii=False, indent=2))
            return 0 if res.get("ok") else 1
        res = client.door_vote(args.op, door_id=args.door_id)
        print(json.dumps(res, ensure_ascii=False))
        return 0 if res.get("ok") else 1
    if args.cmd == "claim-reward":
        dm = _get_or_wrap_daemon(client, daemon)
        res = dm.tool_claim_reward(
            target_id=args.target_id,
            name=args.name,
            reach=args.reach,
            timeout=args.timeout,
            line_dwell_sec=args.dwell,
        )
        print(json.dumps(res, ensure_ascii=False, indent=2))
        return 0 if res.get("ok") else 1
    if args.cmd == "combat":
        dm = _get_or_wrap_daemon(client, daemon)
        res = dm.tool_combat(
            stance=args.stance,
            primary_skill=args.primary_skill,
            preferred_range=args.preferred_range,
            use_cast=not bool(args.no_cast),
            use_special=not bool(args.no_special),
            use_dash=not bool(args.no_dash),
            priority_targets=args.priority_targets,
            max_seconds=args.max_seconds,
            until=args.until,
            yield_on_chat=not bool(args.no_chat_yield),
        )
        print(json.dumps(res, ensure_ascii=False, indent=2))
        return 0 if res.get("ok") else 1
    if args.cmd == "talk":
        if args.complete or args.op == "complete":
            dm = _get_or_wrap_daemon(client, daemon)
            res = dm.tool_talk_npc(
                target_id=args.target_id,
                name=args.name,
                reach=args.reach,
                line_dwell_sec=args.dwell,
                default_choice=args.default_choice,
            )
            print(json.dumps(res, ensure_ascii=False, indent=2))
            return 0 if res.get("ok") else 1
        res = client.talk(args.op, k=args.choice)
        print(json.dumps(res, ensure_ascii=False))
        return 0 if res.get("ok") else 1
    if args.cmd == "cutscene":
        res = client.cutscene_skip()
        print(json.dumps(res, ensure_ascii=False))
        return 0 if res.get("ok") else 1
    if args.cmd == "interact":
        dm = _get_or_wrap_daemon(client, daemon)
        res = dm.tool_interact(
            target_id=args.target_id,
            name=args.name,
            kind=args.kind,
            reach=args.reach,
            timeout=args.timeout,
            wait_ui_sec=args.wait_ui,
            fmt=args.format,
        )
        print(json.dumps(res, ensure_ascii=False, indent=2))
        return 0 if res.get("ok") else 1
    if args.cmd == "party":
        dm = _get_or_wrap_daemon(client, daemon)
        if args.action == "say":
            if not args.text:
                raise SystemExit("party say requires text")
            res = dm.tool_party_say(
                text=args.text,
                sender_name=args.sender_name,
                voice_id=args.voice_id,
            )
            print(json.dumps(res, ensure_ascii=False))
            return 0 if res.get("ok") else 1
        res = dm.tool_party_inbox(limit=args.limit, only_new=bool(args.only_new))
        if args.format == "text":
            print(res.get("formatted") or "")
        else:
            print(json.dumps(res, ensure_ascii=False, indent=2))
        return 0
    if args.cmd == "ui":
        if args.action == "inspect":
            ui_state = client.inspect_ui()
            if args.format == "text":
                print(format_ui_text(ui_state))
            else:
                print(json.dumps(ui_state, ensure_ascii=False, indent=2))
            return 0
        if args.action == "batch":
            if not args.target:
                raise SystemExit("ui batch requires a batch spec (JSON array or 'select:#1;click:Name;close')")
            dm = _get_or_wrap_daemon(client, daemon)
            ops = _parse_ui_batch_spec(args.target)
            res = dm.tool_ui_batch(
                ops=ops,
                screen=args.screen,
                dwell_sec=args.dwell,
                inspect_after=True,
                fmt=args.format,
            )
            print(json.dumps(res, ensure_ascii=False, indent=2))
            return 0 if res.get("ok") else 1
        if args.action == "close":
            res = client.close_screen(screen_name=args.screen or args.target)
            print(json.dumps(res, ensure_ascii=False))
            return 0 if res.get("ok") else 1
        if not args.target:
            raise SystemExit(f"ui {args.action} requires a target argument")
        if args.action == "select":
            res = client.screen_select(args.target, screen_name=args.screen)
        elif args.action == "click":
            res = client.screen_click(args.target, screen_name=args.screen)
        elif args.action == "scroll":
            res = client.screen_scroll(args.target, screen_name=args.screen)
        else:
            return 1
        print(json.dumps(res, ensure_ascii=False))
        return 0 if res.get("ok") else 1
    if args.cmd == "navigate":
        res = client.navigate_to(
            target_id=args.target_id,
            name=args.name,
            kind=args.kind,
            alert_only=bool(args.alert_only),
            x=args.x,
            y=args.y,
            reach=args.reach,
            timeout=args.timeout,
        )
        print(json.dumps(res, ensure_ascii=False, indent=2))
        return 0 if res.get("ok") else 1
    if args.cmd == "thought":
        if args.action == "clear":
            res = client.clear_thought()
        else:
            res = client.set_thought(args.text, stance=args.stance, ttl=args.ttl)
        print(json.dumps(res, ensure_ascii=False))
        return 0
    if args.cmd == "plan":
        if args.action == "read":
            print(json.dumps(client.blackboard.read_plan(), ensure_ascii=False, indent=2))
            return 0
        patch: dict[str, Any] = json.loads(args.patch_json) if args.patch_json else {}
        if args.stance:
            patch.setdefault("combatTactic", {})["stance"] = normalize_stance(args.stance)
            patch["thoughtStance"] = normalize_stance(args.stance)
        if args.thought:
            patch["thought"] = args.thought
        updated = client.blackboard.write_plan(patch, source="cli")
        if args.sync_overhead and updated.get("thought"):
            st = updated.get("thoughtStance") or (updated.get("combatTactic") or {}).get("stance", "balanced")
            client.set_thought(updated["thought"], stance=st, ttl=float(updated.get("thoughtTtl") or 20.0))
        print(json.dumps(updated, ensure_ascii=False, indent=2))
        return 0
    if args.cmd == "event":
        if args.action == "push":
            ev = client.blackboard.push_event(args.kind, args.summary, priority=args.priority)
            print(json.dumps(ev, ensure_ascii=False))
            return 0
        rows = client.blackboard.read_events(consumer=args.consumer, advance=args.advance)
        print(json.dumps(rows, ensure_ascii=False, indent=2))
        return 0
    if args.cmd == "voice":
        rows = client.blackboard.read_voice_segments(consumer=args.consumer, advance=args.advance)
        print(json.dumps(rows, ensure_ascii=False, indent=2))
        return 0
    return 1


def main(argv: list[str] | None = None) -> int:
    raw_argv = list(sys.argv[1:] if argv is None else argv)
    _reject_cheat_if_any(raw_argv)
    from ipc_wire import try_forward_cli_argv

    forwarded = try_forward_cli_argv(raw_argv)
    if forwarded is not None:
        return forwarded
    parser = build_parser()
    args = parser.parse_args(raw_argv)

    client = PlayerSeatClient(
        seat=args.seat,
        trio_root=args.trio_root,
        profile_dir=args.profile_dir,
        state_dir=args.state_dir,
    )
    return dispatch_parsed_args(client, args)


if __name__ == "__main__":
    raise SystemExit(main())
