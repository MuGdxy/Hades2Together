# D094 纯玩家视角 Agent 系统与快慢双脑协同（V1）

> 分支：`h2t-agentplayer` | 文件边界：`tools/player/`、`tools/dual/guest-probe.lua`、`tests/test_agent_player.py`、`docs/research/agent-player-v1.md`（未触及 `src/`、`native/`、`tools/dual/prepare.ps1` 及任何作弊原语）

## 1. 设计目标与反作弊契约

V1 玩家 Agent 系统严格遵循 **纯玩家视角** 与 **D040 访客零持久化/零平台不变量**：

1. **零作弊原语**：CLI（`tools/player/cli.py`）与双脑编排器（`tools/player/run_dual_brain.py`）绝不调用 `god`、`kill-all`、`teleport`、`reward take`、`state set` 等权威/测试作弊命令；内置 `FORBIDDEN_CHEAT_VERBS` 守卫，收到任何作弊词立即拒绝退出。
2. **100% 本席客户端观测**：
   - 只读导出器位于 `tools/dual/guest-probe.lua`（每 0.1 s 写 `<guestN>/profile/Hades2Together/player-observe.json`），仅读取当前访客已同步的 `play.view`、`play.own` 与只读 `GetDisplayName` 译名；
   - `cli.py` 将所有实体坐标转换为相对本席英雄的 `(dx, dy, dist, angleDeg)` 并按距离升序排列，涵盖房间状态、英雄血量/法力/武器/祝福、敌人（含动作前摇 `act`）、NPC、可交互掉落物、商店项、房门、队友、敌方弹幕及当前模态弹窗（祝福三选一、对话、换房投票、通关结算、过场锁）。
   - 本席窗口截图（`tools/player/window_capture.py`）通过 `guest<N>.pid` 或唯一窗口标题 `Hades II [<set>-guest<N>]` 仅定位目标访客窗口（显式排除 `server` 窗口），使用 Win32 `PrintWindow(PW_CLIENTONLY | PW_RENDERFULLCONTENT)` 缩放编码为紧凑 PNG（零第三方依赖）。
3. **100% 纯玩家输入通道**：仅写入原版访客输入/UI 通道——`own-input.txt`（摇杆 + `Attack1`/`Attack2`/`Attack3`/`Rush`/`Use`/`Shout` + 瞄准角）、`guestui-cmd.txt`（祝福按钮点击/选择、过场跳过）、`exit-vote.txt`（选门投票）、`talk.txt`（对话推进/投票）。

## 2. 模块架构

| 模块 | 职责 |
|---|---|
| `tools/dual/guest-probe.lua` | (1) 0.1 s 只读导出 `player-observe.json`（含本地化祝福名与商店项）；(2) 0.1 s 轮询 `player-thought.txt`，在 `ownHero` 头顶名牌/箭头上方（`Combat_UI_World`, `OffsetY = -240`）用原生 `SpawnObstacle(BlankObstacleNoTimeModifier)` + `Attach` + `CreateTextBox`（`LatoBold` 26pt、`Width = 960`、4px 黑描边 + 阴影，按倾向着色，使用 `()` 徽标规避原版 `[]` 富文本标签解析与 `【】` 缺字）渲染慢脑实时中文思考，跨 `MapLoads` 自动安全遗忘旧 ID（零 D040 违约）。 |
| `tools/player/window_capture.py` | 零依赖 Win32 客户端窗口截图与 stdlib `zlib` PNG 编码器。 |
| `tools/player/blackboard.py` | 并发安全的共享黑板：`plan.json`（策略卡含 `combatTactic.stance`、`thought`、`persona`、`boonDecision`、`shopDecision`、`doorDecision`）、`events.jsonl` 与 `voice_index.jsonl`，快慢双脑通过 `cursors.json` 独立消费游标；提供 `write_thought_file()` 同步头顶气泡。 |
| `tools/player/voice_stream.py` | 常驻录音流（Windows `winmm.dll` `waveIn*` 零依赖采音 + `--from-wav` 离线回放），逐帧计算 16-bit PCM RMS/Peak dBFS，丢弃低于阈值（默认 `-35 dBFS`）的静音/底噪，仅将高于阈值的语音段保存为 WAV 并索引到 `voice_index.jsonl`。 |
| `tools/player/cli.py` | 纯玩家视角 CLI 与 `PlayerSeatClient` 库（`observe` / `screenshot` / `move` / `attack` / `use` / `stop` / `boon choose` / `door` / `talk` / `cutscene skip` / `thought set|clear` / `plan` / `event` / `voice`）。 |
| `tools/player/agy_client.py` | 真实 Antigravity CLI（`agy acp`）常驻 JSON-RPC 会话客户端：支持模型切换（`gemini-4-hydrogen-low` / `gemini-4-neon-high`）、原生多模态 PNG 图像块（`promptCapabilities.image = true`）、Prompt Cache 复用；当 `AGENT_ANTIGRAVITY_GEMINI_DIR` 非空时自动注入 `--gemini-dir <dir> --app-data-dir antigravity-cli` 与 `AGY_CLI_FORCE_FILE_TOKEN_STORAGE=1`，避免子进程回退公司默认账号触发 403。 |
| `tools/player/run_dual_brain.py` | 快慢双脑异步编排器 + 10 Hz 响应式纯玩家运动执行器 + 慢脑 Gemini 社区形象人设 Prompt 与决策校验器。 |
| `tools/player/live-agentplayer.ps1` | 三窗实机无作弊验收与 OBS 中文录像发布脚本（`--key agentplayer/live`）。 |

## 3. 快慢双脑分工、攻击习惯与 Gemini 社区人设

### 3.1 慢脑定位与 Gemini 社区形象人设
- **模型**：`gemini-4-neon-high`（Gemini 4 Neon, High 思考强度），事件驱动（开战、掉血、周期战术复盘、祝福三选一弹窗 + 真实窗口截图、商店/釜购买、清房选门、高分贝队友语音）异步唤醒。
- **人设保持**：慢脑在系统提示词、头顶实时中文思考（12–30 字精炼气泡）、以及祝福/商店/战术理由中保持 **Gemini 社区形象人设**——亲切温暖、机敏灵动、轻快鼓励队友、偶尔小俏皮，同时强制严格 JSON 结构输出以保证决策解析 100% 稳定。
- **头顶颜色编码**（使用 `()` 徽标避免 Hades II `CreateTextBox` 将 `[...]` 解析为样式标签）：
  - `dodge_first`（`(闪避优先)`）：清透天青色 `{0.55, 0.98, 1.0, 1}`
  - `high_dps`（`(高输出)`）：炽热橙金色 `{1.0, 0.80, 0.30, 1}`
  - `balanced`（`(均衡)`）：星光亮白蓝 `{0.92, 0.96, 1.0, 1}`
  - `decision`（`(星光决策)`）：星耀亮金色 `{1.0, 0.96, 0.50, 1}`

### 3.2 攻击习惯（`combatTactic.stance`）如何驱动快脑
慢脑下发的 `stance` 直接改变快脑与 10 Hz 多敌/弹幕排斥势场执行器的走位、闪避与出招频率：

| `stance` | 保持距离 `keepDistance` | 弹幕/贴身冲刺触发半径 | 闪避冷却 | 普攻间隔 `release` | 行为特征 |
|---|---:|---:|---:|---:|---|
| `dodge_first` | ≥ 270–290 | 弹幕 300 / 近敌 205 | 0.48 s | 0.24 s | 优先向外侧/多敌排斥方向 `Rush` 闪避，风筝期间主用远程特技 `Attack3` 与法阵 `Attack1` 定身，高血线（≥ 45%）即拉扯 |
| `balanced` | ≥ 225–240 | 弹幕 240 / 近敌 165 | 0.58 s | 0.18 s | 法阵控场 + 普攻/远程特技穿插 + 多敌包夹或弹幕切线冲刺 |
| `high_dps` | ≤ 185–200 | 弹幕 170 / 近敌 115（远距 >360 主动突进冲刺） | 0.72 s | 0.14 s | 积极贴脸，高频连打普攻 `Attack2` + 特技 `Attack3` + 法阵 `Attack1`，仅在低血线（≤ 25%）撤退 |

## 4. 离线单测与实机验收结果

### 4.1 离线与本地单测
- 新增 `tests/test_agent_player.py`（10 个用例，自动接入 `tests/all.py` 的 `python/unittest`）：覆盖纯玩家相对坐标观测与反作弊词拒绝、Win32 PNG 编码、共享黑板并发与快慢独立游标、常驻录音流 dBFS 静音过滤与 WAV 回环、`agy acp` 个人账号 `--gemini-dir` 透传与 JSON 提取、慢脑 Gemini 社区人设的**祝福三选一 / 商店购买 / 选门**决策、快脑 `dodge_first` vs `high_dps` 行为差异、完整战斗→清房→掉落物 `Use`→祝福决策→领取闭环模拟、以及 `guest-probe.lua` 无 BOM 与 D040 检查。
- 全量测试 `python tests/all.py --tier all --lua "...\luatex.exe"`：
  - 最终代码全量验收（job `PiX3LFIAYFKp`）：**110 PASS, 0 FAIL, 0 SKIP, 0 KNOWN-FAIL**（662.1 s，`python/unittest` 含全部 10 项 `test_agent_player.py` 用例）。

### 4.2 三窗无作弊实机验收与中文录像（`--key agentplayer/live`）
- 命令：`.\tools\h2t.ps1 trio run --owner agentplayer --expect 10m --wait 3600 --cmd "& .\tools\player\live-agentplayer.ps1 -Out '$env:AGENT_SERVER_TMP\agentplayer-live-3' -Publish"`
- 作业：**`CIhiwIl2IPeq`**（`exit code 0`，实机耗时 `84.1 s`，其中双脑闭环 `50.04 s`）。
- 已发布中文录像：**`--key agentplayer/live`** → `videos/agentplayer-20261202-215509-272598.mp4`（时长 `58.4 s`，`notBlack = true`，`blackSeconds = 0`）。
- 实机读回与抽帧核查（`god=OFF`，零作弊，双席纯玩家输入）：
  1. **真实 Antigravity 快慢双脑（0 403）**：
     - 快脑 `gemini-4-hydrogen-low`：**16/16 OK**，平均延迟 `2865.5 ms`；
     - 慢脑 `gemini-4-neon-high`（Gemini 社区形象人设）：**3/3 OK**，平均延迟 `13294.5 ms`，实时附带本席访客窗口 PNG 截图（`shots = 2`，`640x358`）。
  2. **无作弊清房 + 攻击习惯切换 + 头顶中文实时思考**：
     - `F_Combat01` 无作弊清房成功（`roomCleared = True`，纯手柄输入 `padCmds = 279` + 协防席 `241`），观测到攻击习惯动态切换 `[balanced, high_dps]`（前序实机轮次 `EFhS2MrHcpei` 亦验证了 `[balanced, dodge_first]` 动态切闪避）；
     - 角色头顶原生 `CreateTextBox` 成功挂接并实时刷新 6 次（原生 `obstacleId = [2000037, 2000157, 2000188, 2000206, 2000207, 2000210]`），录像抽帧清晰可见单行无缺字无遮挡气泡：
       - `(均衡) 开局怪有点多，先法阵控场拉扯打，稳住节奏!`
       - `(高输出) 只剩三个残血啦，趁现在火力全开一起收掉!`
       - `(星光决策) 阿波罗来啦!拿光耀打击，大范围清怪超舒服!`
  3. **掉落物交互 + 慢脑看图祝福三选一 + 快脑执行领取**：
     - 清房自然掉落 `ApolloUpgrade`，快脑走近按纯玩家 `Use`（mask 16）弹出真实中文「阿波罗的祝福」三选一界面（`光耀打击` / `炫目奔行` / `明光汇流`）；
     - 慢脑收到真实选项与窗口截图后在 `12.0 s` 内输出 `boonDecision = #1 ApolloWeaponBoon`（理由：“第一间房先拿核心普攻最香啦！光耀打击既加伤害又大幅扩大法杖挥击范围，清群怪手感直接起飞。”）并刷新头顶金色决策思考；
     - 暂停 `2.0 s` 展示后快脑执行 `click boon 1`（`ok seat=1 verb=click`），祝福成功到账（`boonGranted = ApolloWeaponBoon`，`grantFx 1->2 (+1)`）。
  4. **D040 隔离与存档安全**：
     - Guest 1：`puppets = 18`，`viewGuard errors +0`，`gatePersist +0`，`gatePlatform +0`；
     - Guest 2：`puppets = 18`，`viewGuard errors +0`，`gatePersist +0`，`gatePlatform +0`；
     - 真实 `C:\Users\81946\Saved Games\Hades II`（13 个文件）前后比对 `equal = true`。

### 4.3 已知边界与后续方向
- 常驻录音流 `tools/player/voice_stream.py` 在本机无物理麦克风或静音环境下自动静默降级并在黑板保持 0 误触发，dBFS 过滤、切段与 WAV 回环由离线单测完整覆盖；后续接入真实队伍语音后可直接由 `voice_index.jsonl` 实时唤醒快慢双脑。
- 商店/釜购买决策已在慢脑 Prompt、黑板 `shopDecision` 字段、纯玩家运动执行器与 `tests/test_agent_player.py` 中完整建模并单测覆盖；实机录像聚焦「无作弊战斗清房 → 掉落物 `Use` → 慢脑看图祝福三选一 → 快脑领取」完整闭环。

