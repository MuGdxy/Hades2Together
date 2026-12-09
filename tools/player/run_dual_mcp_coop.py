"""Dual-Agent Crossroads Co-op Session Runner over Resident MCP Player IPC (D094).

Launches an isolated 3-process H2T LAN co-op session (Authority + Seat 1 Client +
Seat 2 Client), mounts two independent `CliAgentSession` agents connected to
their respective seats via `player_daemon.py --mcp-stdio`, and optionally records
side-by-side 1920x540 OBS video (`tools/media/obs.py --layout guests`).

Strict D040 / D094 Guarantees:
  - Zero hardcoded machine paths; all workspaces refused if under `Saved Games`.
  - Optional read-only SHA-256 invariance verification on retail `Profile1.sav`.
  - 100% pure-player actions & observations (`h2t_player` MCP tools + 4-line
    `[Briefing]` spatial/social awareness).
"""

from __future__ import annotations

import argparse
import ctypes
import hashlib
import json
import os
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import urllib.request
from pathlib import Path
from typing import Any

HERE = Path(__file__).resolve().parent
DEFAULT_REPO_ROOT = HERE.parents[1]
if str(HERE) not in sys.path:
    sys.path.insert(0, str(HERE))

from agy_client import SLOW_MODEL_MEDIUM, CliAgentSession  # noqa: E402
from brain_prompts import ensure_not_saved_games_path  # noqa: E402
from mcp_stdio import build_player_mcp_server_spec  # noqa: E402
import skills as player_skills  # noqa: E402


COOP_SKILL_NAMES: tuple[str, ...] = (
    "coop-briefing",
    "ally-awareness-curiosity",
    "time-awareness",
)


def build_coop_skills_preamble(skills_dir: str | Path | None = None) -> str:
    docs = [
        s
        for s in player_skills.load_skills(skills_dir=skills_dir, role="slow")
        if s.name in COOP_SKILL_NAMES
    ]
    return player_skills.render_injected_skills(docs, role="slow")


def build_coop_agent_prompt(seat: int, name: str, partner_name: str) -> str:
    """Build pure-player co-op Crossroads quest division & NPC dialogue prompt for `seat`."""
    common_header = f"""你是《Hades II》联机三岔路口（Hub_Main）中的 {seat} 号席位独立玩家 Agent「{name}」（Seat {seat}），正在与队友 Agent「{partner_name}」联机游玩。

【常驻纯玩家 IPC 工具约定（已通过常驻 MCP 进程直连本席位，严禁调用 run_command/PowerShell，严禁读取或修改游戏源码、服务端或队友目录）】
请全程**直接调用 `h2t_player` 提供的常驻进程工具**（毫秒级响应，无需拉起任何子进程，支持在同一轮并行发起多个无依赖工具调用）：
  * `player_briefing`：`<1ms` 获取 4 行全局态势简报（时间/房间停留、自身坐标、队友距离档位 `就在身边/同屏附近/同图远处/异图` + 坐标 `(x,y)` + 静止时长 + 贴近交互物、`Unread` 未读新消息、`[!]` 热点摘要）；所有移动/对话/界面批处理返回末尾也会自动附带最新 `[Briefing]`。
  * `player_interactables`：查询当前房间可交互设施与 NPC 的 ObjectId/距离（默认精简文本，零截断）。
  * `player_party_say`：向联机队友发送游戏内金色实时字幕 `[{name}] ...`（自然清爽真人搭档语气，单行 14~34 个常见汉字，不用 emoji）。
  * `player_party_inbox`：翻阅完整历史聊天记录。
  * `player_interact`：一步完成「走到目标设施（如命运清单）+ 按 Use + 事件驱动等待界面列表就绪 + 返回界面文本与尾随 `[Briefing]`」。
  * `player_ui_batch`：在单个常驻调用内连续执行多步界面操作（如 `select`、`click`、`close`）并返回尾随 `[Briefing]`。
  * `player_talk_npc`：一步完成「走到目标 NPC + 开启对话 + 自动翻完所有台词并返回完整对话与尾随 `[Briefing]`」。
  * `player_ally_state` / `player_navigate`：深查队友详细构筑状态，或直接用 `[Briefing]` 中的 `pos=(x,y)` 平滑走近队友。
"""

    if seat == 1:
        return common_header + f"""
【你的本局协作目标（与{partner_name}同步并行行动、接取不同任务并相互交流）】
1. **开场快报与立即出发**：
   - 调用 `player_briefing` 获取房间 `[!]` 热点 ID 与当前态势，同时用 `player_party_say` 跟{partner_name}分工：你先去命运清单（`QuestLog`）领第一条预言再去帐篷找朵拉（`NPC_Dora_01`），请{partner_name}先去找赫卡忒请教再去领另一条预言。
2. **去命运清单领你的专属预言**：
   - 调用 `player_interact(target_id=<命运清单ID>, reach=165)` 走过去打开命运清单。
   - 调用 `player_ui_batch(screen="QuestLog", dwell_sec=0.75, ops=[...])` 依次 `select` `#1`、`#2`、`#3` 浏览前 3 条预言，只 `click` 兑现第 1 条可领奖预言 `QuestUnlockMoros`（毁灭使者，把 `QuestUnlockDagger` 留给{partner_name}），并在同一批末尾 `close` 关窗。
3. **途中同步进展并找朵拉完整对话**：
   - 结合尾随 `[Briefing]` 里的情况，并行调用 `player_party_say`（同步你已领完毁灭使者拿到蜜露、纯银之刃留给{partner_name}、正前往找朵拉）与 `player_talk_npc(target_id=<朵拉ID>, reach=140, line_dwell_sec=0.85)` 完成与朵拉的全部对话。
4. **同屏汇合与收尾交流**：
   - 依据 `player_talk_npc` 返回末尾的 `[Briefing]` 判断{partner_name}当前位置与未读消息，分享朵拉对话内容并确保两人处于同屏身边（若尚未在身边则走近至 `reach=160`），确认双方任务与消息都同步完毕后发一句自然简短的收尾字幕结束回合。
"""
    return common_header + f"""
【你的本局协作目标（与{partner_name}同步并行行动、接取不同任务并相互交流）】
1. **开场快报与立即分头出发**：
   - 调用 `player_briefing` 获取房间 `[!]` 热点 ID 与当前态势，同时用 `player_party_say` 跟{partner_name}确认分工：你先去大锅旁找赫卡忒（`NPC_Hecate_01`）请教，聊完再去命运清单（`QuestLog`）领另一条预言。
2. **与赫卡忒完成完整对话**：
   - 调用 `player_talk_npc(target_id=<赫卡忒ID>, reach=140, line_dwell_sec=0.85)` 走到赫卡忒旁并一口气推进完她关于命运卷轴的整段对话。
3. **途中互通消息并去命运清单**：
   - 结合 `player_talk_npc` 尾随 `[Briefing]` 中的情况，并行调用 `player_party_say`（转达赫卡忒提醒不要指望命运三女神永远青睐，自己正前往命运清单接纯银之刃与岔路女巫）与 `player_interact(target_id=<命运清单ID>, reach=165)` 打开命运清单。
4. **批量操作命运清单**：
   - 调用 `player_ui_batch(screen="QuestLog", dwell_sec=0.75, ops=[...])` 依次 `select` 你负责的 `QuestUnlockDagger`（纯银之刃）和 `QuestBeatHecate`（岔路女巫），对 `QuestUnlockDagger` 执行 `click` 领取摩吕草奖励，并在同一批末尾 `close` 关窗。
5. **同屏汇合与收尾交流**：
   - 依据 `player_ui_batch` 返回末尾的 `[Briefing]` 判断{partner_name}当前位置与未读消息，确保两人走近同框（`reach=160`），收到{partner_name}关于朵拉的消息后用 `player_party_say` 汇报已领到摩吕草并自然回应朵拉的情况，随即结束回合输出简短总结。
"""


def sha12(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest().upper()[:12]


def default_retail_profile1() -> Path | None:
    user_prof = os.environ.get("USERPROFILE") or str(Path.home())
    cand = Path(user_prof) / "Saved Games" / "Hades II" / "Profile1.sav"
    return cand if cand.is_file() else None


def resolve_h2t_binary(repo_dir: Path, explicit: str | Path | None = None) -> Path:
    if explicit:
        p = Path(explicit).resolve()
        if p.is_file():
            return p
        raise FileNotFoundError(f"Explicit --h2t-bin not found: {p}")
    exe_name = "h2t.exe" if os.name == "nt" else "h2t"
    for profile in ("release", "debug"):
        cand = repo_dir / "launcher" / "target" / profile / exe_name
        if cand.is_file():
            return cand
    found = shutil.which(exe_name)
    if found:
        return Path(found).resolve()
    raise FileNotFoundError(f"Could not locate {exe_name} under {repo_dir / 'launcher' / 'target'}")


def resolve_steam_scripts(explicit: str | Path | None = None) -> Path:
    raw = str(explicit or os.environ.get("H2T_STEAM_SCRIPTS") or "").strip()
    if raw:
        p = Path(raw).resolve()
        if p.is_dir():
            return p
        raise FileNotFoundError(f"Hades II Content/Scripts directory not found: {p}")
    candidates = [
        Path(r"C:\Program Files (x86)\Steam\steamapps\common\Hades II\Content\Scripts"),
        Path(r"C:\Program Files\Steam\steamapps\common\Hades II\Content\Scripts"),
        Path(r"D:\SteamLibrary\steamapps\common\Hades II\Content\Scripts"),
    ]
    for cand in candidates:
        if cand.is_dir():
            return cand
    raise FileNotFoundError(
        "Could not auto-detect Hades II Content/Scripts; pass --steam-scripts or set H2T_STEAM_SCRIPTS."
    )


def pid_alive(pid: int) -> bool:
    if not pid:
        return False
    if os.name != "nt":
        try:
            os.kill(int(pid), 0)
            return True
        except OSError:
            return False
    h = ctypes.windll.kernel32.OpenProcess(0x00101000, False, int(pid))
    if not h:
        return False
    try:
        code = ctypes.c_ulong(0)
        return bool(ctypes.windll.kernel32.GetExitCodeProcess(h, ctypes.byref(code))) and code.value == 259
    finally:
        ctypes.windll.kernel32.CloseHandle(h)


def kill_pid(pid: int) -> None:
    if pid and pid_alive(pid):
        if os.name == "nt":
            subprocess.run(["taskkill", "/PID", str(pid), "/F", "/T"], capture_output=True)
        else:
            try:
                os.kill(int(pid), 9)
            except OSError:
                pass


def run_h2t_json(h2t_bin: Path, repo_dir: Path, cfg_dir: Path, args: list[str]) -> dict[str, Any]:
    cfg_dir.mkdir(parents=True, exist_ok=True)
    ts = int(time.time() * 1000)
    out_f = cfg_dir / f"h2t_out_{ts}.json"
    err_f = cfg_dir / f"h2t_err_{ts}.log"
    with out_f.open("wb") as fo, err_f.open("wb") as fe:
        rc = subprocess.Popen(
            [str(h2t_bin), "--repo-dir", str(repo_dir), "--config-dir", str(cfg_dir)] + args,
            stdout=fo,
            stderr=fe,
        ).wait(timeout=180)
    txt = out_f.read_text(encoding="utf-8", errors="replace")
    err = err_f.read_text(encoding="utf-8", errors="replace")
    if rc != 0:
        raise RuntimeError(f"h2t rc={rc}: stdout={txt[:400]} stderr={err[:400]}")
    return json.loads(txt)


def run_obs(obs_py: Path, args: list[str]) -> dict[str, Any]:
    p = subprocess.run([sys.executable, str(obs_py)] + args, capture_output=True, text=True, timeout=120)
    if p.returncode != 0:
        raise RuntimeError(f"obs.py {' '.join(args)} failed rc={p.returncode}: out={p.stdout} err={p.stderr}")
    return json.loads(p.stdout)


def sync_repo_plugin_into_config(repo_dir: Path, cfg_dir: Path) -> None:
    """Sync latest `src/` into any existing `mod-cache` and runtime instance plugin directories."""
    src_dir = repo_dir / "src"
    for target in (
        list(cfg_dir.glob("mod-cache/*/Ship/ReturnOfModding/plugins/MuGdxy-Hades2Together"))
        + list(cfg_dir.glob("runtime/instances/*/Ship/ReturnOfModding/plugins/MuGdxy-Hades2Together"))
    ):
        if target.is_dir():
            shutil.rmtree(target)
            shutil.copytree(src_dir, target)


def patch_client_config(cfg_lua: Path, bridge_dir: Path) -> None:
    esc_bridge = str(bridge_dir).replace("\\", "\\\\")
    esc_rx = str(bridge_dir / "party-voice-rx.jsonl").replace("\\", "\\\\")
    esc_tx = str(bridge_dir / "party-voice-tx.jsonl").replace("\\", "\\\\")
    patch = (
        f'config.agentBridgeDir = "{esc_bridge}"\n'
        f'config.partyVoiceRxPath = "{esc_rx}"\n'
        f'config.partyVoiceTxPath = "{esc_tx}"\n'
        "config.diagnostics = true\n"
        "return config"
    )
    cfg_lua.write_text(cfg_lua.read_text(encoding="utf-8").replace("return config", patch), encoding="utf-8")


def fetch_status(url: str, timeout: float = 2.0) -> tuple[int | None, Any]:
    try:
        with urllib.request.urlopen(url, timeout=timeout) as r:
            return r.status, json.loads(r.read().decode("utf-8", errors="replace"))
    except Exception as exc:
        return None, str(exc)


def poll_until(desc: str, fn: Any, pids: dict[str, int], timeout_s: float = 120.0) -> Any:
    t0 = time.monotonic()
    while time.monotonic() - t0 < timeout_s:
        for role, pid in list(pids.items()):
            if pid and not pid_alive(pid):
                raise RuntimeError(f"{role} PID {pid} died during [{desc}] after {time.monotonic() - t0:.1f}s")
        ok, val = fn()
        if ok:
            print(f"OK [{desc}] in {time.monotonic() - t0:.1f}s", flush=True)
            return val
        time.sleep(0.4)
    raise TimeoutError(f"TIMEOUT [{desc}] after {timeout_s:.1f}s")


def build_arg_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(
        prog="run_dual_mcp_coop",
        description="Run 2 independent Antigravity ACP co-op agents in Crossroads over resident MCP stdio IPC.",
    )
    p.add_argument("--repo-dir", default=str(DEFAULT_REPO_ROOT), help="Path to Hades2Together repository root")
    p.add_argument("--work-dir", default=None, help="Isolated working directory (never under Saved Games)")
    p.add_argument("--host-config-dir", default=None, help="Isolated h2t host config directory")
    p.add_argument("--guest-config-dir", default=None, help="Isolated h2t guest2 config directory")
    p.add_argument("--h2t-bin", default=None, help="Optional explicit path to h2t(.exe)")
    p.add_argument("--steam-scripts", default=None, help="Path to Hades II Content/Scripts")
    p.add_argument("--model", default=SLOW_MODEL_MEDIUM, help="ACP model id for both co-op agents")
    p.add_argument("--seat1-name", default="星光", help="Display name for Seat 1 agent")
    p.add_argument("--seat2-name", default="墨渊", help="Display name for Seat 2 agent")
    p.add_argument("--seat1-voice", default="starlight_catgirl", help="Voice pack id for Seat 1")
    p.add_argument("--seat2-voice", default="moyuan_guide", help="Voice pack id for Seat 2")
    p.add_argument("--port", type=int, default=27780, help="Authority LAN TCP port")
    p.add_argument("--web-port", type=int, default=27781, help="Authority local web status port")
    p.add_argument("--timeout", type=float, default=185.0, help="Max prompt execution seconds per agent")
    p.add_argument("--record-obs", action="store_true", help="Record side-by-side 1920x540 dual-client OBS video")
    p.add_argument("--obs-out-dir", default=None, help="Output directory for OBS recording")
    p.add_argument("--obs-label", default="dual-agents-quests-chat", help="Filename prefix for OBS video")
    p.add_argument("--result-json", default=None, help="Optional output path for session_result.json")
    return p


def run_dual_mcp_coop_session(args: argparse.Namespace) -> dict[str, Any]:
    repo_dir = Path(args.repo_dir).resolve()
    work_dir = (
        Path(args.work_dir).resolve()
        if args.work_dir
        else Path(tempfile.mkdtemp(prefix="h2t_dual_mcp_coop_")).resolve()
    )
    ensure_not_saved_games_path(work_dir, "--work-dir")

    cfg_host = Path(args.host_config_dir).resolve() if args.host_config_dir else (work_dir / "cfg_host")
    cfg_guest2 = Path(args.guest_config_dir).resolve() if args.guest_config_dir else (work_dir / "cfg_guest2")
    ensure_not_saved_games_path(cfg_host, "--host-config-dir")
    ensure_not_saved_games_path(cfg_guest2, "--guest-config-dir")

    obs_out_dir = Path(args.obs_out_dir).resolve() if args.obs_out_dir else (work_dir / "obs_out")
    ensure_not_saved_games_path(obs_out_dir, "--obs-out-dir")
    result_json_path = Path(args.result_json).resolve() if args.result_json else (work_dir / "session_result.json")
    ensure_not_saved_games_path(result_json_path, "--result-json")

    h2t_bin = resolve_h2t_binary(repo_dir, args.h2t_bin)
    steam_scripts = resolve_steam_scripts(args.steam_scripts)
    stage_lua = repo_dir / "tools" / "dual" / "stage_hub_quests.lua"
    obs_py = repo_dir / "tools" / "media" / "obs.py"
    cli_py = repo_dir / "tools" / "player" / "cli.py"
    status_url = f"http://127.0.0.1:{int(args.web_port)}/api/status"

    retail_p1 = default_retail_profile1()
    p1_before = sha12(retail_p1) if retail_p1 else None
    if p1_before:
        print(f"PROFILE1_BEFORE={p1_before}", flush=True)

    bridge_1 = work_dir / "bridge_seat1"
    bridge_2 = work_dir / "bridge_seat2"
    for bdir in (bridge_1, bridge_2):
        if bdir.exists():
            shutil.rmtree(bdir)
        bdir.mkdir(parents=True, exist_ok=True)
    obs_out_dir.mkdir(parents=True, exist_ok=True)
    obs_state = obs_out_dir / "obs-state.json"

    sync_repo_plugin_into_config(repo_dir, cfg_host)
    sync_repo_plugin_into_config(repo_dir, cfg_guest2)

    pids: dict[str, int] = {}
    obs_started = False
    video_path: str | None = None
    probe_info: dict[str, Any] = {}
    agent1: CliAgentSession | None = None
    agent2: CliAgentSession | None = None

    try:
        run_h2t_json(h2t_bin, repo_dir, cfg_host, ["config", "set", "player.name", args.seat1_name, "--json"])
        run_h2t_json(h2t_bin, repo_dir, cfg_guest2, ["config", "set", "player.name", args.seat2_name, "--json"])

        for cfg_dir, role in ((cfg_host, "authority"), (cfg_host, "client-host"), (cfg_guest2, "client-guest")):
            rd = cfg_dir / "runtime" / "instances" / role / "Ship" / "ReturnOfModding"
            if rd.is_dir():
                for p in rd.glob("LogOutput.log*"):
                    try:
                        p.unlink()
                    except OSError:
                        pass

        sv = run_h2t_json(h2t_bin, repo_dir, cfg_host, ["save", "create", "Dual Agents Quest Division and Chat", "--json"])
        save_id = (sv.get("save") if isinstance(sv.get("save"), dict) else sv)["id"]
        save_dir = cfg_host / "saves" / save_id
        ensure_not_saved_games_path(save_dir, "save_dir")

        st_proc = subprocess.run(
            ["texlua", str(stage_lua), str(steam_scripts), str(save_dir), args.seat1_name, args.seat2_name],
            cwd=str(repo_dir),
            capture_output=True,
            text=True,
            timeout=60,
        )
        print("STAGE LUA STDOUT:", st_proc.stdout.strip(), flush=True)
        if st_proc.returncode != 0:
            raise RuntimeError(f"stage_hub_quests.lua failed: {st_proc.stderr}")

        host_json = run_h2t_json(
            h2t_bin,
            repo_dir,
            cfg_host,
            [
                "room", "host", "--mode", "lan", "--with-client",
                "--save-id", save_id, "--port", str(int(args.port)), "--web-port", str(int(args.web_port)),
                "--launch", "--json",
            ],
        )
        for proc in host_json["processes"]:
            pids["authority" if proc["role"] == "authority" else "seat1"] = int(proc["pid"])
        sync_repo_plugin_into_config(repo_dir, cfg_host)
        patch_client_config(
            cfg_host / "runtime" / "instances" / "client-host" / "Ship" / "ReturnOfModding" / "plugins" / "MuGdxy-Hades2Together" / "config.lua",
            bridge_1,
        )

        mcp1 = build_player_mcp_server_spec(
            profile_dir=bridge_1, seat=1, sender_name=args.seat1_name, voice_id=args.seat1_voice
        )
        mcp2 = build_player_mcp_server_spec(
            profile_dir=bridge_2, seat=2, sender_name=args.seat2_name, voice_id=args.seat2_voice
        )
        coop_preamble = build_coop_skills_preamble()
        agent1 = CliAgentSession(
            model_id=args.model,
            name=f"Agent1-{args.seat1_name}",
            cwd=work_dir / "agent1_cwd",
            timeout_sec=float(args.timeout) + 10.0,
            system_preamble=coop_preamble,
            mcp_servers=[mcp1],
        )
        agent2 = CliAgentSession(
            model_id=args.model,
            name=f"Agent2-{args.seat2_name}",
            cwd=work_dir / "agent2_cwd",
            timeout_sec=float(args.timeout) + 10.0,
            system_preamble=coop_preamble,
            mcp_servers=[mcp2],
        )
        agent1.warm_start(args.model)
        agent2.warm_start(args.model)

        poll_until("Authority /api/status 200 OK", lambda: (lambda r: (r[0] == 200, r[1]))(fetch_status(status_url)), pids)

        join_json = run_h2t_json(
            h2t_bin,
            repo_dir,
            cfg_guest2,
            [
                "room", "join", "--mode", "lan",
                "--host", "127.0.0.1", "--port", str(int(args.port)),
                "--launch", "--json",
            ],
        )
        pids["seat2"] = int(join_json["processes"][0]["pid"])
        sync_repo_plugin_into_config(repo_dir, cfg_guest2)
        patch_client_config(
            cfg_guest2 / "runtime" / "instances" / "client-guest" / "Ship" / "ReturnOfModding" / "plugins" / "MuGdxy-Hades2Together" / "config.lua",
            bridge_2,
        )

        cut_skip_at = {1: 0.0, 2: 0.0}

        def seat_operable(seat_idx: int, bdir: Path) -> tuple[bool, dict[str, Any] | None]:
            obs_f = bdir / "player-observe.json"
            if not obs_f.is_file():
                return False, None
            try:
                doc = json.loads(obs_f.read_text(encoding="utf-8"))
            except Exception:
                return False, None
            room = doc.get("room") or {}
            hero = doc.get("hero") or {}
            ic = doc.get("inputControl") or {}
            modals = doc.get("modals") or {}
            if (
                doc.get("connection") == "joined"
                and room.get("name") == "Hub_Main"
                and modals.get("cutsceneLock")
                and (time.monotonic() - cut_skip_at[seat_idx]) > 3.5
            ):
                cut_skip_at[seat_idx] = time.monotonic()
                subprocess.run(
                    [sys.executable, str(cli_py), "--seat", "0", "--profile-dir", str(bdir), "cutscene", "skip"],
                    capture_output=True,
                    timeout=10,
                )
            ok = (
                doc.get("connection") == "joined"
                and room.get("name") == "Hub_Main"
                and room.get("hubLocal") is True
                and isinstance(hero.get("x"), (int, float))
                and ic.get("operable") is True
                and not modals.get("cutsceneLock")
            )
            return ok, doc

        d1, d2 = poll_until(
            f"Both Seat 1 ({args.seat1_name}) & Seat 2 ({args.seat2_name}) joined & operable in Hub_Main",
            lambda: (lambda a, b: (a[0] and b[0], (a[1], b[1])))(seat_operable(1, bridge_1), seat_operable(2, bridge_2)),
            pids,
            timeout_s=90.0,
        )

        if args.record_obs:
            run_obs(
                obs_py,
                [
                    "start", "--state", str(obs_state), "--label", args.obs_label,
                    "--layout", "guests", "--out", str(obs_out_dir),
                    "--guest-pid", str(pids["seat1"]), "--guest2-pid", str(pids["seat2"]),
                ],
            )
            obs_started = True
            t0_obs = time.monotonic()
            agent1.t0_mono = t0_obs
            agent2.t0_mono = t0_obs

        s1_num = int(d1.get("seat") or 1)
        s2_num = int(d2.get("seat") or 2)
        prompt1 = build_coop_agent_prompt(s1_num, args.seat1_name, args.seat2_name)
        prompt2 = build_coop_agent_prompt(s2_num, args.seat2_name, args.seat1_name)

        agent_outputs: dict[int, str] = {}
        agent_errors: dict[int, str] = {}

        def _worker(seat_idx: int, ag: CliAgentSession, pr: str) -> None:
            try:
                out = ag.run_prompt(pr, timeout=float(args.timeout))
                agent_outputs[seat_idx] = out
            except Exception as exc:
                agent_errors[seat_idx] = f"{type(exc).__name__}: {exc}"

        t1 = threading.Thread(target=_worker, args=(1, agent1, prompt1), daemon=True)
        t2 = threading.Thread(target=_worker, args=(2, agent2, prompt2), daemon=True)
        t1.start()
        t2.start()

        while t1.is_alive() or t2.is_alive():
            for role, pid in pids.items():
                if not pid_alive(pid):
                    raise RuntimeError(f"{role} PID {pid} exited unexpectedly during dual-agent session")
            time.sleep(0.5)

        time.sleep(2.0)

        if obs_started:
            stop_info = run_obs(obs_py, ["stop", "--state", str(obs_state)])
            obs_started = False
            video_path = stop_info.get("file") or (stop_info.get("probe") or {}).get("file")
            if video_path and Path(video_path).is_file():
                probe_info = run_obs(obs_py, ["probe", str(video_path)])

        rx1_file = bridge_1 / "party-voice-rx.jsonl"
        chat_lines: list[str] = []
        if rx1_file.is_file():
            for raw_ln in rx1_file.read_text(encoding="utf-8", errors="replace").splitlines():
                try:
                    ev = json.loads(raw_ln)
                    if ev.get("kind") == "final":
                        chat_lines.append(f"[Seat{ev.get('seat')} {ev.get('senderName')}] {ev.get('text')}")
                except Exception:
                    pass

        total_err = 0
        for cfg_dir, role in ((cfg_host, "authority"), (cfg_host, "client-host"), (cfg_guest2, "client-guest")):
            rd = cfg_dir / "runtime" / "instances" / role / "Ship" / "ReturnOfModding"
            logs = sorted(rd.glob("LogOutput.log*"), key=lambda p: p.stat().st_mtime, reverse=True) if rd.is_dir() else []
            if logs:
                lines = logs[0].read_text(encoding="utf-8", errors="replace").splitlines()
                err_lines = [
                    ln
                    for ln in lines
                    if (
                        "Optional has no value" in ln
                        or "stack traceback" in ln
                        or "attempt to " in ln
                        or "Dumping stacktrace" in ln
                        or ("[ERROR/" in ln and "Can't save load" not in ln)
                    )
                ]
                total_err += len(err_lines)

        summary = {
            "ok": not agent_errors and len(chat_lines) >= 2 and total_err == 0,
            "videoPath": video_path,
            "probe": probe_info,
            "chatLines": chat_lines,
            "agentOutputs": agent_outputs,
            "agentErrors": agent_errors,
            "totalErrors": total_err,
        }
        result_json_path.parent.mkdir(parents=True, exist_ok=True)
        result_json_path.write_text(json.dumps(summary, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
        if agent_errors:
            raise RuntimeError(f"Agent execution had errors: {agent_errors}")
        return summary

    finally:
        for ag in (agent1, agent2):
            if ag is not None:
                try:
                    ag.close()
                except Exception:
                    pass
        if obs_started:
            try:
                stop_info = run_obs(obs_py, ["stop", "--state", str(obs_state)])
                video_path = video_path or stop_info.get("file") or (stop_info.get("probe") or {}).get("file")
            except Exception:
                pass
        for pid in pids.values():
            kill_pid(pid)

        if retail_p1 and p1_before:
            p1_after = sha12(retail_p1)
            print(f"PROFILE1_AFTER={p1_after}", flush=True)
            if p1_after != p1_before:
                raise RuntimeError(f"Retail Profile1.sav hash changed! before={p1_before} after={p1_after}")


def main(argv: list[str] | None = None) -> int:
    args = build_arg_parser().parse_args(argv)
    summary = run_dual_mcp_coop_session(args)
    print(json.dumps({"ok": summary["ok"], "chatCount": len(summary["chatLines"]), "videoPath": summary["videoPath"]}, ensure_ascii=False), flush=True)
    return 0 if summary.get("ok") else 1


if __name__ == "__main__":
    raise SystemExit(main())
