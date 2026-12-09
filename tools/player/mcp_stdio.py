"""MCP stdio JSON-RPC 2.0 protocol layer for the H2T resident pure-player daemon.

Mounted directly in `AgyBrainSession` / `CliAgentSession` (`agy acp` `session/new`
`mcpServers`). Dispatches tool calls over persistent stdin/stdout pipes (<2 ms,
zero child process spawns per tool call).
"""

from __future__ import annotations

import contextlib
import io
import json
import sys
from pathlib import Path
from typing import Any

HERE = Path(__file__).resolve().parent

MCP_PROTOCOL_VERSION = "2024-11-05"
SERVER_NAME = "h2t_player"
SERVER_VERSION = "1.0.0"

MCP_TOOLS_SCHEMA: list[dict[str, Any]] = [
    {
        "name": "player_briefing",
        "description": "Fast 4-line situational briefing (<1ms): time/room stay, own coords/screen, teammate proximity tier (就在身边/同屏附近/同图远处/异图) + coords + idleSec + nearby activity, unread chat messages, and room `[!]` alerts. Query before speaking about meeting/location if you have not just received a trailing briefing.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "format": {"type": "string", "enum": ["text", "json"], "default": "text"},
                "advance_unread": {"type": "boolean", "default": True},
            },
        },
    },
    {
        "name": "player_observe",
        "description": "Read pure-player room, hero, nearby interactables, doors, and active modal UI state.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "format": {"type": "string", "enum": ["text", "json"], "default": "text"},
                "capture": {"type": "boolean", "default": False},
            },
        },
    },
    {
        "name": "player_interactables",
        "description": "Query unified room interactables (NPCs, facilities like QuestLog, doors, rewards, weapons). Defaults to compact text.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "kind": {"type": "string", "description": "Optional filter: npc|facility|door|reward|weapon|shop"},
                "alert_only": {"type": "boolean", "default": False},
                "limit": {"type": "integer", "default": 24},
                "format": {"type": "string", "enum": ["text", "json"], "default": "text"},
            },
        },
    },
    {
        "name": "player_ally_state",
        "description": "Inspect player-visible coordinates, distance, room, HP, and weapon of teammates.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "seat": {"type": "integer"},
                "name": {"type": "string"},
                "format": {"type": "string", "enum": ["text", "json"], "default": "text"},
            },
        },
    },
    {
        "name": "player_navigate",
        "description": "Walk smoothly to a target interactable (by ObjectId or name) or (x, y) using native Hades II pathfinding.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "target_id": {"type": "integer", "description": "Target interactable ObjectId"},
                "name": {"type": "string", "description": "Substring match on displayName/type (e.g. QuestLog, NPC_Dora)"},
                "kind": {"type": "string"},
                "x": {"type": "number"},
                "y": {"type": "number"},
                "reach": {"type": "number", "default": 145.0},
                "timeout": {"type": "number", "default": 20.0},
            },
        },
    },
    {
        "name": "player_interact",
        "description": "Walk to a facility/interactable (e.g. QuestLog), press Use, event-wait for the UI screen to open (no blind sleep), and return compact UI details.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "target_id": {"type": "integer"},
                "name": {"type": "string"},
                "kind": {"type": "string"},
                "reach": {"type": "number", "default": 155.0},
                "timeout": {"type": "number", "default": 20.0},
                "wait_ui_sec": {"type": "number", "default": 2.0},
                "format": {"type": "string", "enum": ["text", "json"], "default": "text"},
            },
        },
    },
    {
        "name": "player_talk_npc",
        "description": "Walk to an NPC, start conversation, and advance through all dialogue lines in-process with natural subtitle pacing, returning the full dialogue transcript.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "target_id": {"type": "integer", "description": "NPC ObjectId"},
                "name": {"type": "string", "description": "NPC name or type substring (e.g. 赫卡忒, 朵拉, NPC_Hecate_01)"},
                "reach": {"type": "number", "default": 145.0},
                "timeout": {"type": "number", "default": 24.0},
                "line_dwell_sec": {"type": "number", "default": 0.75},
                "default_choice": {"type": "integer", "default": 1},
            },
        },
    },
    {
        "name": "player_ui_inspect",
        "description": "Inspect currently open UI screens (QuestLog entries/rewards, NPC Dialogue, BoonMenu).",
        "inputSchema": {
            "type": "object",
            "properties": {
                "format": {"type": "string", "enum": ["text", "json"], "default": "text"},
            },
        },
    },
    {
        "name": "player_ui_batch",
        "description": "Execute multiple UI actions (select, click, scroll, close) sequentially in one resident call with zero process startup overhead.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "screen": {"type": "string", "description": "Optional screen name such as QuestLog"},
                "dwell_sec": {"type": "number", "default": 0.55},
                "inspect_after": {"type": "boolean", "default": True},
                "format": {"type": "string", "enum": ["text", "json"], "default": "text"},
                "ops": {
                    "type": "array",
                    "items": {
                        "type": "object",
                        "properties": {
                            "action": {"type": "string", "enum": ["select", "click", "scroll", "close", "inspect"]},
                            "target": {"type": "string", "description": "Item index like #1, quest name like QuestUnlockMoros, or scroll direction"},
                            "screen": {"type": "string"},
                            "dwellSec": {"type": "number"},
                        },
                        "required": ["action"],
                    },
                },
            },
            "required": ["ops"],
        },
    },
    {
        "name": "player_party_say",
        "description": "Send an in-game partyVoice subtitle line to teammates (relayed live across co-op clients).",
        "inputSchema": {
            "type": "object",
            "properties": {
                "text": {"type": "string", "description": "Single-line Chinese utterance (14-36 chars, no emoji)"},
                "sender_name": {"type": "string"},
                "voice_id": {"type": "string"},
            },
            "required": ["text"],
        },
    },
    {
        "name": "player_party_inbox",
        "description": "Read received in-game partyVoice chat messages from teammates.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "limit": {"type": "integer", "default": 20},
                "only_new": {"type": "boolean", "default": False},
            },
        },
    },
    {
        "name": "player_boon_choose",
        "description": "Choose a boon option (1-based index like '1'/'2'/'3' or trait name) on an open BoonMenu/choice screen, event-wait for the menu to close, and return a trailing [Briefing].",
        "inputSchema": {
            "type": "object",
            "properties": {
                "choice": {"type": "string", "description": "1-based option index ('1', '2', '3') or boon trait name"},
                "opportunity": {"type": "string"},
            },
            "required": ["choice"],
        },
    },
    {
        "name": "player_door_vote",
        "description": "Start, confirm, or cancel an exit door vote.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "op": {"type": "string", "enum": ["start", "confirm", "cancel"]},
                "door_id": {"type": "integer"},
            },
            "required": ["op"],
        },
    },
    {
        "name": "player_enter_door",
        "description": "Walk inside interact reach of a hub departure/switch door (e.g. UseEscapeDoor#420947) or an unlocked dungeon exit door, trigger/confirm co-op departure, hold inside the gather zone while waiting for teammates, and event-wait until the next room has loaded and is operable.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "target_id": {"type": "integer", "description": "Optional door ObjectId (auto-selects unlocked forward exit door if omitted)"},
                "name": {"type": "string", "description": "Optional door type/name substring"},
                "reach": {"type": "number", "default": 130.0},
                "timeout": {"type": "number", "default": 20.0},
                "wait_transition_sec": {"type": "number", "default": 35.0},
            },
        },
    },
    {
        "name": "player_claim_reward",
        "description": "Walk to a dropped room reward (Boon orb, Hammer, Pom, Gold, Centaur Heart, Ashes, Bones), press Use, automatically advance any Olympian greeting dialogue, and wait for either BoonMenu to open (returning the 3 choices for player_boon_choose) or direct consumable pickup.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "target_id": {"type": "integer", "description": "Optional reward ObjectId (auto-selects nearest present reward if omitted)"},
                "name": {"type": "string", "description": "Optional reward type substring"},
                "reach": {"type": "number", "default": 125.0},
                "timeout": {"type": "number", "default": 18.0},
                "line_dwell_sec": {"type": "number", "default": 0.65},
            },
        },
    },
    {
        "name": "player_combat",
        "description": "Run an in-process 20 Hz real-time pure-player combat loop (movement, obstacle radar A*, dodging, Cast/Special/Attack combos). Automatically handles multi-wave spawn gaps, yields early as soon as the combat encounter clears (or after a tactical burst / unread teammate chat), and returns combat stats + trailing [Briefing].",
        "inputSchema": {
            "type": "object",
            "properties": {
                "stance": {
                    "type": "string",
                    "enum": ["high_dps", "balanced", "dodge_first"],
                    "default": "balanced",
                    "description": "high_dps = melee vanguard rush; balanced = all-round; dodge_first = mid/long-range kite & cover",
                },
                "primary_skill": {
                    "type": "string",
                    "enum": ["attack", "special", "cast", "primary"],
                    "default": "primary",
                },
                "preferred_range": {
                    "type": "number",
                    "description": "Desired engagement distance in px (110..520, e.g. 165 for melee vanguard, 320 for ranged cover)",
                },
                "use_cast": {"type": "boolean", "default": True},
                "use_special": {"type": "boolean", "default": True},
                "use_dash": {"type": "boolean", "default": True},
                "priority_targets": {
                    "type": "array",
                    "items": {"type": "string"},
                    "description": "Optional enemy type names to prioritize",
                },
                "max_seconds": {
                    "type": "number",
                    "default": 14.0,
                    "description": "Max burst duration in seconds before yielding for tactical review/chat (1..90)",
                },
                "until": {
                    "type": "string",
                    "enum": ["burst", "clear"],
                    "default": "burst",
                    "description": "'burst' runs up to max_seconds (stopping early on room clear or unread chat); 'clear' fights up to max_seconds without chat-yield until encounter clears",
                },
                "yield_on_chat": {
                    "type": "boolean",
                    "default": True,
                    "description": "When until='burst', yield after >=4s if a new unread teammate chat arrives",
                },
            },
        },
    },
]


def build_player_mcp_server_spec(
    *,
    profile_dir: str | Path,
    seat: int = 0,
    sender_name: str | None = None,
    voice_id: str | None = None,
    server_name: str = SERVER_NAME,
    python_exe: str | None = None,
) -> dict[str, Any]:
    """Build an ACP `session/new` `mcpServers` entry launching `player_daemon.py --mcp-stdio`."""
    daemon_script = (HERE / "player_daemon.py").resolve()
    args = [
        "-u",
        str(daemon_script),
        "--mcp-stdio",
        "--seat",
        str(int(seat)),
        "--profile-dir",
        str(Path(profile_dir).resolve()),
    ]
    if sender_name:
        args.extend(["--sender-name", str(sender_name)])
    if voice_id:
        args.extend(["--voice-id", str(voice_id)])
    return {
        "name": server_name,
        "command": python_exe or sys.executable,
        "args": args,
        "env": [],
    }


def handle_mcp_request(daemon: Any, req: dict[str, Any]) -> dict[str, Any] | None:
    """Process a single MCP JSON-RPC 2.0 message and return response dict (or None for notifications)."""
    method = req.get("method")
    rid = req.get("id")
    params = req.get("params") if isinstance(req.get("params"), dict) else {}

    if rid is None:
        return None

    if method == "initialize":
        return {
            "jsonrpc": "2.0",
            "id": rid,
            "result": {
                "protocolVersion": MCP_PROTOCOL_VERSION,
                "capabilities": {"tools": {}},
                "serverInfo": {"name": SERVER_NAME, "version": SERVER_VERSION},
            },
        }
    if method == "ping":
        return {"jsonrpc": "2.0", "id": rid, "result": {}}
    if method == "tools/list":
        return {"jsonrpc": "2.0", "id": rid, "result": {"tools": MCP_TOOLS_SCHEMA}}
    if method == "tools/call":
        tool_name = str(params.get("name") or "")
        tool_args = params.get("arguments") if isinstance(params.get("arguments"), dict) else {}
        stray_out = io.StringIO()
        try:
            with contextlib.redirect_stdout(stray_out):
                res = daemon.call_named_tool(tool_name, tool_args)
            txt = res if isinstance(res, str) else json.dumps(res, ensure_ascii=False, indent=2)
            return {
                "jsonrpc": "2.0",
                "id": rid,
                "result": {
                    "content": [{"type": "text", "text": txt}],
                    "isError": bool(isinstance(res, dict) and res.get("ok") is False),
                },
            }
        except Exception as exc:
            return {
                "jsonrpc": "2.0",
                "id": rid,
                "result": {
                    "content": [{"type": "text", "text": f"{type(exc).__name__}: {exc}"}],
                    "isError": True,
                },
            }

    # Explicit -32601 triggers instant fallback from optional MCP extensions like `server/discover`
    return {
        "jsonrpc": "2.0",
        "id": rid,
        "error": {"code": -32601, "message": f"Method not found: {method}"},
    }


def run_mcp_stdio(daemon: Any) -> int:
    """Run persistent MCP JSON-RPC 2.0 server over stdin/stdout."""
    real_stdout = sys.stdout
    for raw_line in sys.stdin:
        line = raw_line.strip()
        if not line:
            continue
        try:
            req = json.loads(line)
        except ValueError:
            continue
        if not isinstance(req, dict):
            continue
        resp = handle_mcp_request(daemon, req)
        if resp is not None:
            real_stdout.write(json.dumps(resp, ensure_ascii=False) + "\n")
            real_stdout.flush()
    return 0
