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
| `tools/player/skills.py` + `tools/player/skills/*/SKILL.md` | 注入 Skill 体系（`combat-tempo`、`boon-economy`、`gemini-persona`、`player-cli-contract`），按角色（`fast`/`slow`）在 warm ACP 会话首轮注入 `<injected_skills>`，复用 Prompt Cache 且支持 `--skills-dir` 热替换。 |
| `tools/player/agy_client.py` | 真实 Antigravity CLI（`agy acp`）常驻可打断 JSON-RPC 会话客户端：后台独立 `stdout` 读取线程 + 非阻塞 `stdin` 锁；自动探测 `_meta.steering.supported`（支持则用 `_session/steering`，否则发 ACP `session/cancel` 在 ~5–10 ms 内干净中断低优先级在途回合且保持 warm 会话不断开）；首轮自动注入 `system_preamble`（`<injected_skills>`）；当 `AGENT_ANTIGRAVITY_GEMINI_DIR` 非空时自动透传 `--gemini-dir <dir> --app-data-dir antigravity-cli` 与 `AGY_CLI_FORCE_FILE_TOKEN_STORAGE=1`（0 403）。 |
| `tools/player/run_dual_brain.py` | 快慢双脑异步编排器 + 10 Hz 响应式纯玩家运动执行器 + 优先级 Steer 抢占调度（`boon_modal`/`shop_modal`/`door_choice`/`urgent_voice` > `hp_drop` > `combat_start`/`stance_review`）；慢脑始终保持 `gemini-4-neon-high`（零硬编码降档），由注入 Skill 自主调节思考深度，按需截图，`--boon-preview-sec` 默认 `0.4 s`。 |
| `tools/player/live-agentplayer.ps1` | 三窗实机无作弊验收与 OBS 中文录像发布脚本（`--key agentplayer/live`）。 |

## 3. 快慢双脑分工、注入 Skill、Steer 抢占与 Gemini 社区人设

### 3.1 注入 Skill 清单（`tools/player/skills/*/SKILL.md`）
行为规范全部抽离为可热改的注入 Skill，由 `tools/player/skills.py` 按 `applies_to` 在 warm ACP 会话首轮注入 `<injected_skills>`（后续回合直接复用 Prompt Cache，不重复拼接大段系统提示）：

| Skill | 适用角色 | 核心规范 |
|---|---|---|
| `combat-tempo` | `fast`, `slow` | 引导慢脑（保持 `gemini-4-neon-high`，零硬编码降档）自主调节思考深度：战斗常规局势 1 步直出 JSON，复杂构筑/经济权衡再深入思考；收到 `[STEER INTERRUPT]` 立即丢弃旧上下文 |
| `boon-economy` | `slow` | 祝福三选一、商店/釜购买、下间房门选择与整体构筑方向决策规范 |
| `gemini-persona` | `slow` | Gemini 社区形象人设（亲切、机敏、轻快鼓励队友、偶尔小俏皮）与头顶原生 `CreateTextBox` 单行中文气泡格式规范 |
| `player-cli-contract` | `fast`, `slow` | 纯玩家视角边界、零作弊契约、六键合法操作与黑板/语音流协议 |

### 3.2 慢脑定位、Steer 抢占与 Gemini 社区形象人设
- **模型**：始终保持 `gemini-4-neon-high`（Gemini 4 Neon, High 思考强度，零硬编码降档），通过 `combat-tempo/SKILL.md` 自主调节思考深度；事件驱动（开战、掉血、周期战术复盘、祝福三选一、商店/釜购买、清房选门、高分贝队友语音）异步唤醒。
- **Steer 并发打断**：优先级分层 `boon_modal (100) / shop_modal (95) / door_choice (90) / urgent_voice (85) > hp_drop (50) > combat_start (20) / stance_review (10)`。高优先级事件到达且慢脑正忙于低优先级战局复盘时，立即向 warm ACP 会话发送 `_session/steering`（若 `_meta.steering.supported=true`）或 `session/cancel`（当前 `agy acp` 实测取消仅 ~5–10 ms），彻底丢弃旧结果并立刻发起 `[STEER INTERRUPT]` 回合。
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
- 新增 `tests/test_agent_player.py`（13 个用例，自动接入 `tests/all.py` 的 `python/unittest`）：覆盖纯玩家相对坐标观测与反作弊词拒绝、Win32 PNG 编码、共享黑板并发与快慢独立游标、常驻录音流 dBFS 静音过滤与 WAV 回环、`agy acp` 个人账号 `--gemini-dir` 透传与 `_meta.steering` 能力探测、`tools/player/skills.py` 扫描/角色过滤/`<injected_skills>` 注入与 `--skills-dir` 覆盖、慢脑在 `gemini-4-neon-high` 上执行低优先级 `stance_review` 时被 `boon_modal` 真实并发 Steer 抢占并丢弃旧输出、按需截图逻辑、慢脑 Gemini 社区人设的**祝福三选一 / 商店购买 / 选门**决策、快脑 `dodge_first` vs `high_dps` 行为差异、完整战斗→掉落物 `Use`→祝福决策→领取闭环模拟、以及 `guest-probe.lua` 无 BOM 检查。
- 测试结果：
  - V1 全量回归 `python tests/all.py --tier all`（job `PiX3LFIAYFKp`）：**110 PASS, 0 FAIL, 0 SKIP, 0 KNOWN-FAIL**（662.1 s）。
  - V1.1 专项单测 + 离线全套 `python -m unittest tests/test_agent_player.py -v` + `python tests/all.py --tier offline`（job `z3Shwu5cm4JY`）：`test_agent_player.py` **13/13 OK**，离线全套 **57 PASS, 0 FAIL, 0 SKIP, 0 KNOWN-FAIL**（333.9 s，`python/unittest` 共 143 项用例全绿）。

### 4.2 V1 vs V1.1 实机耗时与 Steer 抢占对比（均保持 `gemini-4-neon-high`）

| 指标 | V1（`CIhiwIl2IPeq`，无 Steer / 无注入 Skill） | V1.1（`M9JXY5BGAHRe`，Steer 抢占 + 注入 Skill + 按需截图） | 改进 |
|---|---:|---:|---|
| 慢脑模型 | `gemini-4-neon-high` | `gemini-4-neon-high`（零硬编码降档） | 同模型纯 Skill 提速 |
| 慢脑战斗期单次耗时 | `15.1 s / 12.7 s`（均 `13.9 s`） | `7.74 s / 5.36 s / 3.86 s`（均 `5.65 s`，warm 最低 `3.86 s`） | **-59.4%（warm 达 3.6× 提速）** |
| 慢脑全局平均耗时 | `13.29 s` | `4.74 s` | **-64.3%** |
| Steer 抢占触发 | `0 / 0`（干等 `stance_review` 约 6–7 s） | **`steersSent=1, staleCancelled=1`**（`session/cancel+preempt`，10 ms 取消过时 `stance_review`） | **消除排队空等** |
| 祝福弹窗 → 点击领取 E2E | `~22.0 s`（6–7 s 排队 + 12.0 s 决策 + 2.0 s 停顿） | **`6.92 s`**（`0.02 s` Steer 抢占 + `6.24 s` 决策 + `0.4 s` 预览） | **-68.5%（3.2× 提速）** |
| 整局清房+领祝福总耗时 | `50.04 s`（录像 `58.4 s`） | **`40.81 s`**（录像 `50.1 s`） | **-18.4%** |

### 4.3 三窗无作弊实机验收与中文录像（`--key agentplayer/live`）
- 命令：`.\tools\h2t.ps1 trio run --owner agentplayer --expect 10m --wait 3600 --cmd "& .\tools\player\live-agentplayer.ps1 -Out '$env:AGENT_SERVER_TMP\agentplayer-live-v11' -Publish"`
- 作业：**`M9JXY5BGAHRe`**（`exit code 0`，实机耗时 `77.5 s`，双脑闭环 `40.81 s`）。
- 已发布中文录像：**`--key agentplayer/live`** → `videos/agentplayer-20261202-223736-048818.mp4`（时长 `50.1 s`，`notBlack = true`，`blackSeconds = 0`，已覆盖旧版录像）。
- 实机读回与关键时间线（`god=OFF`，零作弊，双席纯玩家输入）：
  1. **真实 Antigravity 快慢双脑 + 注入 Skill（0 403）**：
     - 快脑 `gemini-4-hydrogen-low`：**14/14 OK**，平均延迟 `2693.3 ms`，注入 Skill `[combat-tempo, player-cli-contract]`；
     - 慢脑 `gemini-4-neon-high`（Gemini 社区人设）：**4/4 有效决策 OK + 1 次 Steer 干净取消**，战斗均时 `5652.5 ms`（warm 掉血响应 `3857.0 ms`），祝福决策 `6242.5 ms`，注入 Skill `[boon-economy, combat-tempo, gemini-persona, player-cli-contract]`。
  2. **无作弊清房 + 攻击习惯切换 + 头顶单行中文气泡**：
     - `F_Combat01` 无作弊清房成功（`roomCleared = True`，`padCmds = 317` + 协防席 `315`），攻击习惯动态切换 `[balanced, dodge_first]`；
     - 角色头顶原生 `CreateTextBox` 刷新 7 次（原生 `obstacleId = [2000040, 2000106, 2000223, 2000312, 2000343, 2000359]`），全程单行清晰显示：
       - `(均衡) 满血开局很稳，先法阵控场远程点怪!`（7.74 s）
       - `(均衡) 全是脆皮和法师，边躲弹幕边快速点掉!`（5.36 s）
       - `(闪避优先) 敌人贴脸还蓄力啦，先轻盈拉开再反打!`（3.86 s）
       - `(星光决策) 光耀打击加普攻伤害和范围，超顺手冲它!`（6.24 s）
  3. **实机 Steer 抢占 + 极速选领阿波罗祝福（E2E `6.92 s`）**：
     - `22:37:15.49` 慢脑刚启动低优先级 `stance_review (prio=10)`；
     - `22:37:15.79` 清房自然掉落 `ApolloUpgrade`，快脑按纯玩家 `Use` 弹出中文三选一弹窗；
     - `22:37:16.01` 触发 **`STEER (session/cancel+preempt): preempted active 'stance_review' -> 'boon_modal'`**，`10 ms` 后旧回合被干净取消并丢弃（`steersSent=1, staleCancelled=1`），立即在 warm 会话上发出 `[STEER INTERRUPT]` 祝福决策；
     - `22:37:22.27` 慢脑输出 `boonDecision = #1 ApolloWeaponBoon` 并刷新头顶气泡；`0.4 s` 预览后 `22:37:22.90` 快脑点击领取（`boonDecisionE2ESec = 6.92 s`，`boonGranted = ApolloWeaponBoon`，`grantFx 0->1 (+1)`）。
  4. **D040 隔离与存档安全**：
     - Guest 1 & Guest 2 均为 `puppets = 18`，`viewGuard errors +0`，`gatePersist +0`，`gatePlatform +0`；
     - 真实 `C:\Users\81946\Saved Games\Hades II`（13 个文件）前后比对 `equal = true`。

### 4.4 双 AgentPlayer 一镜到底实机展示（D094 + D095–D100，`--key agentplayer/showcase`）
- 合入主干 `h2t-development`（`8654957`，含 D095–D100 六大客机呈现升级）后，实现完整双独立 AI 玩家并行联机编排器 `tools/player/run_dual_showcase.py`、双席搭档人设 Skill `tools/player/skills/duo-coop-persona/SKILL.md`、黑板搭档互动通道 `duo_chat.jsonl`、`tools/dual/guest-probe.lua` 十字路本地模式只读观测与纯玩家 `own-input` 本地移动/门交互适配器，以及可复现三窗实机脚本 `tools/player/live-dual-showcase.ps1`。
- 实机联调与审片期间一并根治了 4 处真问题：
  1. `src/hack/hub_mode.lua` `HubDepartStepExecute`：合入 D099（`MAX_SPAWN_POINT_DIST = 350`）后，权威执行 `Hub_Main -> Hub_PreRun` 出发切换时近身生成的客机英雄落入 `Hub_PreRun` 回城门 `421119`（`AutoActivate = true`）触发区，导致权威在 `Hub_Main <-> Hub_PreRun` 往复弹回；现切换落点改用远离回城门的 `HeroEndPoint` 并在出发执行期对 `AutoActivate` 回城门调用 `UseableOff`。
  2. `src/client/hub_local.lua` `HubLocal.presence`（Run 4 审片检出真 Bug）：地牢 `src/client/view.lua:868` 已调用 `Puppet.ownMarker(puppets, g, heroId, names[seat])`，但十字路本地模式 `HubLocal.presence` 漏掉了对本地英雄调用 `Puppet.ownMarker`，导致十字路客机缺失金色自身箭头；现已在 `HubLocal.presence` 补齐本地英雄 `Puppet.ownMarker(puppets, g, hero.ObjectId, ownName)`（优先从 `newest.names[seat]` / `st.peers` / `st.ownName` / `Seat<n>` 取名，跨图切换随 `MapLoads` 自动重建），在 `HubLocal.install` / `HubLocal.leave` 清理前显式销毁 `ownMarker`，并在 `HubLocal.lines` 的 `hubPeers` 行输出 `ownArrow=<id>` 便于实机回读（`tests/hub_local.lua` 新增专项单测，47/47 PASS）。
  3. 十字路自然错峰走位与玩家间碰撞核查：核实十字路客机队友均为 `BlankObstacle` + `Puppet.isolate`（`StopsProjectiles=false`、移出战斗分组、无单位碰撞），`guest-probe.lua` 仅开启环境 `CollideWithObstacles=true`，不存在玩家间物理挤压；此前重叠源于双席同坐标同帧同直线起跑。现于 `run_dual_brain.py` / `run_dual_showcase.py` 为星光（席 1）与墨渊（席 2）增加纯玩家起跑错峰（`Hub_Main` 1.9 s vs 2.9 s 差 1.0 s，`Hub_PreRun` 0.0 s vs 0.65 s）与双向平滑弧线车道偏置（`+0.30` / `-0.30`，近门自然收束），绕行魔釜与备战区全程自然分离不重叠。
  4. `LatoBold` 缺「岚」字（渲染为 `*`），席 1 改名「星光」（席 2「墨渊」），全片零 `*` 缺字；实机预设选用 `P1` 避免 `P2` 首次誓约台教学弹窗阻塞席 1；同步修复 `tests/read_actors.lua` 以对齐 D099 `MAX_SPAWN_POINT_DIST = 350` 并补上 >350px 远点拒绝断言。
- **离线全量回归（64/64 全绿）**：`offline-suite-64`（job `YI2XQ3cgKv6M`）——`tests/test_agent_player.py` **15/15 PASS**、`tests/hub_local.lua` **47/47 PASS**、`tests/teleport_motion.lua` **8/8 PASS**、`python tests/all.py --tier offline` **64 PASS, 0 FAIL, 0 SKIP, 0 KNOWN-FAIL**（293.6 s）。
- **实机验收命令（Run 5）**：`.\tools\h2t.ps1 trio run --trio 1 --owner agentplayer --expect 15m --wait 3600 --cmd "& .\tools\h2t.ps1 trio deploy --trio 1; & .\tools\player\live-dual-showcase.ps1 -Out '$env:AGENT_SERVER_TMP\agentplayer-showcase-5' -Publish"`
- **实机作业**：**`C_EbQ0Pi3cP3`**（`exit code 0`，全片时长 **`65.6 s`**，双脑主流程 **`60.54 s`**，`notBlack = true`，`rebinds = 0`）。
- **已发布主展示视频**：`--key agentplayer/showcase` → `videos/agentplayer-20261203-151912-182911.mp4`（`65.6 s`，`21.1 MB`，NVENC，已自动替换 Run 4）。
- **实机读回与时间线（`god=OFF`，零作弊，双席独立 `gemini-4-hydrogen-low` + `gemini-4-neon-high`）**：
  - `0–15 s`（`Hub_Main`）：双客机基线实测均已挂载金色自身箭头（`guest1 ownArrow=2000032`、`guest2 ownArrow=2000032`）；星光（席 1）于 `1.91 s` 率先起跑，墨渊（席 2）于 `2.92 s` 错峰 `1.01 s` 沿反向弧线跟进，纯手柄 `MelinoeRun` 顺畅绕釜进入 `Hub_PreRun`，全程零重叠、零推挤。
  - `15–27 s`（`Hub_PreRun`）：跨图后双客机金色自身箭头自动重建，双席再次错峰（`0.71 s`）沿对称弧线奔赴「前往冥界」金色阶梯出发门（`420947`）自然汇合触发出发进入 `F_Opening02`。
  - `27–33 s`（`F_Opening02` 入场）：双访客完整重放 D098 `RoomEntranceMaterialize` 魔法阵现身与 `Location_BiomeF`「厄瑞波斯」大区横幅（`intro +1/+1, banner +1/+1`），同步呈现 D096 战斗 HUD 与得墨忒耳祝福掉落。
  - `34–44 s`（双席独立祝福三选一）：星光与墨渊同时打开各自独立随机池的中文三选一祝福菜单，两套 `gemini-4-neon-high` 慢脑各自做出互补构筑决策——星光选 `#3 冰霜打击 DemeterWeaponBoon`（`boonE2E = 10.42 s`，点亮左侧普攻栏位 1）、墨渊选 `#1 冰霜绝技 DemeterSpecialBoon`（`boonE2E = 10.22 s`，点亮左侧特技栏位 2），两侧 D096 原版左侧祝福栏清晰点亮不同图标（`grantFx +1/+1`）。
  - `44–58 s`（零作弊双人协作清房）：双席携带互补冰霜祝福零作弊（`god=OFF`）协作清空首战房，快慢双脑 **100% 命中零回退**（星光 `fastOk=15/15 (均 1934 ms), slowOk=5/5 (均 7708 ms), pad=300`；墨渊 `fastOk=11/11 (均 2745 ms), slowOk=5/5 (均 7677 ms), pad=300`），实时头顶搭档气泡自然呼应（`(星光-高输出) 墨渊冻住侧面，我冲上去冰霜连砍秒怪!` / `(墨渊-均衡) 我用冰霜特技和法阵控住，你放心打~`），12 张关键帧逐张肉眼验片全部通过。
  - **D040 隔离与存档安全**：双访客 `puppets = 22`、`foreign = 0`、`viewGuard errors +0`（本地十字路切换阶段门禁拦截原版存档/平台调用 `gateBlockedPer +2, gateBlockedPla +4`），真实 `C:\Users\81946\Saved Games\Hades II`（13 个文件）前后比对 `equal = true`。

### 4.5 阶段 1（D101 + D102 + D103）合入后 Run 6 实机验收（`--key agentplayer/showcase`）
- 合入 `h2t-development @ ff9ca18`（含 D101 远端弹体朝向 / 真实 `H2TGuest` 队友 / 十字路 `UpdateLocalPad` / 权威 bbox+margin 框选相机、D102 原生 `OpenUpgradeChoiceMenu` 与原生钱包 HUD、D103 死代码清理）后：
  1. 彻底移除 `tools/dual/guest-probe.lua` 中此前临时的 `driveLocalHubInput` `g.Move` / `OnUsedFunctionName` 十字路绕路（-120 行），十字路全程走 D101 原生 `UpdateLocalPad` 手柄输入。
  2. 修复 `tools/player/run_dual_brain.py` 在真实手柄碰撞下的防卡障绕路重锚逻辑（绕障结束重置 `hub_best_dist`、取消倒退偏置），并补充十字路主石板道纯玩家路点绕开重生池南东药水架实墙，同时在 `tools/player/live-dual-showcase.ps1` 增加基线 `padPhase/padApplied/padRefused` 遥测。
  3. 离线回归：`tests/test_agent_player.py` **15/15 PASS**、`tests/hub_local.lua` **49/49 PASS**，以及 `guest_ui` / `seat_wallet` / `teleport_motion` / `read_actors` / `run` 全绿（job `ynpj2z74l0T2`）。
- **Run 6 实机作业**：**`Ri2JV6xj8x_C`**（`live-dual-showcase-6c`，`exit code 0`，全片时长 **`104.4 s`**，双脑主流程 `99.26 s`，`notBlack = true`，`rebinds = 0`），已发布覆盖至 `--key agentplayer/showcase` → `videos/agentplayer-20261203-184941-981606.mp4`（`104.4 s`，`35.1 MB`，NVENC）。
- **12 张关键帧逐项肉眼验收结论（零视觉/交互缺陷）**：
  - **十字路/备战区（`f01`–`f04`）**：双客机基线 `pad=ready, ownArrow=2000032`；本机全程纯原生 `UpdateLocalPad` 跑动，队友以真实持杖 `H2TGuest` 零漂移跟随，切入 `Hub_PreRun` 后金色自身箭头自动重建并自然汇合出发。
  - **地牢真实 `H2TGuest` 队友与弹体朝向（`f05`, `f06`, `f09`–`f12`）**：地牢内双客机互见队友均持发光女巫法杖奔跑施法；左向 `180°` 冰霜特技射线、左上 `~115°/135°` 及左下/右下法杖冲击波在三窗间朝向 1:1 完全一致（零 `0°` 锁死）。
  - **权威 `bbox+margin` 框选相机（`f09`–`f12`）**：双席拉远站位并释放双法阵时，底部权威窗平滑缩放完整框入双席。
  - **D102 原生 `OpenUpgradeChoiceMenu` 与原生钱包 HUD（`f06`–`f12`）**：双席同时弹出完整原版得墨忒尔神明立绘与祝福卡片（含完整中文描述与绿色数值加成，独立随机池与独立关闭；星光选 `#3 冰霜打击 DemeterWeaponBoon` E2E `8.92 s`，墨渊选 `#2 冰霜绝技 DemeterSpecialBoon` E2E `13.34 s`，且双席均触发实机 `STEER` 抢占 `erebus_enter -> boon_modal`）；右下角仅保留原版金币 HUD，彻底无 `(1880,980)` 冗余「钱包: 空」文字。
  - **原生进房演出、零作弊与 D040 隔离**：`intro +1/+1 (RoomEntranceMaterialize)`、`banner +1/+1 (Location_BiomeF)`、`grantFx +1/+1`、`god=OFF` 协作清房，`puppets=22, foreign=0, vg+0`，真实 `C:\Users\81946\Saved Games\Hades II`（13 个文件）前后比对 `equal = true`。

### 4.6 阶段 2（D104a + D104b）合入与 D105 通用导航双脑架构 Run 7 实机终验（`--key agentplayer/showcase`）
- **阶段 2 合入与线上阻塞根治**：
  1. 合入 `h2t-development @ 32ebfae`（`7ea314b`，含 D104a 过场/对话双播与 D104b 呈现镜像），离线全量套件 `66/66 PASS`。
  2. 实机首轮 Run 7（`6twYvQ0cbuZY`）100% 稳定抓出阶段 2 真崩溃：`HUDLogic.lua:1068: table index is nil`（权威 `PresentationEffects.sinks` 将 `CreateScreenObstacle`/`SpawnScreenObstacle` 设为全局返回 `nil` 导致 HUD 初始化空表索引）；回传主线后以方案 A 在 `h2t-development @ 0ea5a2f` 修复并合入（`0b142f1`），权威零崩溃。
  3. 排查并修复 `tools/player/live-dual-showcase.ps1` 在十字路 `hub_respawn` 过场尚未解锁（仅固定休眠 2.5 s）时提前启动录屏的时序竞态，改为显式等待双席 `cutsceneLock=false && cutscenePlayActive=false && inputAllowed=true` 后开录。
- **D105 AgentPlayer 通用架构全面重构**：
  1. **零场景硬编码路点 + 独立通用导航器 `tools/player/navigator.py`**：彻底删除所有 `Hub_Main` 静态坐标硬编码；引入在线占用栅格（已走通自由格 `free_cells` + 撞障阻塞格 `blocked_cells`）、有界 8 邻域 A* 绕障规划、带空间距离衰减的阻塞朝向禁忌（`±38°`）与高代价死角排斥区（`200 px`）、分级持续脱困（`±60°/±105°/±150°/180°`，`0.80–1.20 s`）、实时效率指标 `η_move` 与防冲刺撞墙/撞树桩门禁（`filter_dash`）。
  2. **严格快慢双脑分工与交互权限边界**：
     - **快脑（`gemini-4-hydrogen-low`，~2 s 周期，十字路/备战区/地牢全程常驻）**：仅拥有移动、避障、战斗与抵达上报工具（`navigate_to` / `steer_dir` / `combat_engage` / `dash` / `arrived`），**严禁私自触发 `Use` 交互/祝福/商店/门/对话**（并在代码层强制剥离越权工具）；消费客观效率遥测（`η_move`、`η_dmg`、`blockedHeadingsDeg`、`recentTrail`）并在低效率时由 `tools/player/window_capture.py` 自动拼接 `[t-3s | now]` 双帧对比 PNG 自主识别卡角并向空旷侧绕行。
     - **慢脑（`gemini-4-neon-high`，~8 s 周期）**：专职长视野决策、世界观互动与全部交互事务（`directFast` / `interact` / `boonDecision` / `shopDecision` / `dialogueDecision` / `doorDecision` / `combatTactic`），彻底不再负责底层卡墙避障。
  3. **纯玩家游戏事件推送流（`events[]`）与并发 Steer 抢占**：`tools/dual/guest-probe.lua`（严格无 BOM）按单调递增 `seq` 环形缓冲导出玩家可见事件流（`room_change`、`speech`、`banner`、`dialogue_open`/`dialogue_line`、`boon_open`、`boon_granted`、`reward_ready`、`exits_unlocked`、`cutscene_start`/`cutscene_end`、`combat_start`、`room_clear`、`hero_down`）；`tools/player/cli.py` 透传至 `build_player_view`；`tools/player/run_dual_brain.py` 以 `0.35 s` 轻度合并（常规事件）与 `0 ms` 即时抢占（关键弹窗/倒地事件）通用消费事件流驱动慢脑并发 Steer。
  4. **世界观与 Gemini 猫娘双人搭档人设 + 实测 TPS 遥测**：新增慢脑专属世界观 Skill `tools/player/skills/hades2-world-lore/SKILL.md`，升级 `gemini-persona` / `duo-coop-persona` 与 `DUO_PROFILES` 为哈迪斯 2 简体字库安全中文 Gemini 猫娘双人组（全程零缺字 `*`、严禁 `茸`/`[]`/emoji）；`tools/player/agy_client.py` 与 `showcase_summary.json` 完整统计 `outputTokens` 与实测吞吐 `tps`（`tok/s`）。
- **离线全量单测**：`tests/test_agent_player.py` **22/22 PASS**（job `3X4880qnOH8v`，含 U 形凹槽脱困、在线 A* 绕墙、防撞桩冲刺过滤、`[t-3s | now]` 对比图拼接与 TPS 提取、全程快脑常驻与严格交互边界、事件流合并与关键事件 Steer 抢占、`guest-probe.lua` 无 BOM 与事件流导出完整性）。
- **Run 7 终验作业**：**`uFCzURamwfas`**（`live-dual-showcase-7e`，`exit code 0`，全片时长 **`91.8 s`**，双脑主流程 **`86.54 s`**，`notBlack = true`，`rebinds = 0`），已发布覆盖至 `--key agentplayer/showcase` → **`videos/agentplayer-20261203-210143-374984.mp4`**（`91.8 s`，`30.5 MB`，NVENC）。
- **Run 7e 实机核心指标与 10 帧逐章目视质检（零缺陷）**：
  - **实测 Token 与吞吐（`tpsSummary`）**：快脑 `gemini-4-hydrogen-low` 共 `8,071 tokens`、实测 **`72.62 tok/s`**（席 1 `16/16 OK, 69.60 tok/s`，席 2 `17/17 OK, 75.86 tok/s`，共触发 6 次 `[t-3s | now]` 双帧对比自救，如席 2 在 `Hub_Main` `eta_m=0.308` 时看双帧对比图自主输出 `steer_dir=110°` 绕障）；慢脑 `gemini-4-neon-high` 共 `11,640 tokens`、实测 **`71.72 tok/s`**（双席各处理 17 条游戏事件、12 次事件触发、4 次并发 `STEER (session/cancel+preempt)` 抢占）。
  - **严格交互权限与双席独立祝福**：席 2 `slowInteractsExecuted = 2, fallbackInteractsExecuted = 0`（冥界出发门与得墨忒耳祝福均由慢脑亲自授权交互）；双席在 `F_Opening02` 零作弊（`god=OFF`）独立打开原版 D102 得墨忒耳祝福三选一并先后领取 `DemeterWeaponBoon`（冰霜打击，席 1 `E2E=12.52 s`、席 2 `E2E=23.05 s`，`grantFx +1/+1`），期间呈现「席 1 实时冰霜连招清怪飘字 `78`/`19` + 席 2 独立开启 D102 祝福界面互不冻结」的高光同屏画面（`t=67 s` 封面帧）。
  - **全章视觉与 D040 隔离不变量**：`t=5, 14, 26, 37, 44, 52, 60, 67, 74, 82 s` 共 10 帧目视质检全项通过——双席猫娘头顶气泡零 `*` 缺字、十字路原生 `UpdateLocalPad` + 真实持杖队友、D098 `RoomEntranceMaterialize` 入场魔法阵与 `Location_BiomeF` 横幅（`intro +1/+1, banner +1/+1`）、D102 原生祝福与右下角金币 HUD（`14` 金币）、满血零作弊清房（`30/30 HP`），`puppets=22, foreign=0, vg+0`，真实 `C:\Users\81946\Saved Games\Hades II`（13 个文件）前后比对 `equal = true`。

#### 4.6.1 Run 8 动态思考档位切换（`session/set_model`）与双猫娘并肩实打终验
- **问题定位与优化**：Run 7e 审片发现右侧席 2（墨渊）在 `F_Opening02` 开奖与选祝福时均以 `gemini-4-neon-high` 深度思考耗时 `9.0 s + 22.24 s = 31.3 s`，错过席 1 的 `10.5 s` 清房战斗；同时席 1 存在跨房残留 `arrived_since` 触发非对称 `fallbackInteractsExecuted`。
- **改动落地**：
  1. 复用 `tools/player/agy_client.py` 既有的 ~1 ms `session/set_model` 热切档机制（`ask_json(..., model_id=...)`），在 `tools/player/run_dual_brain.py` 新增 `resolve_slow_model_for_trigger`：将 `arrived_interact`、常规 3 选 1 `boon_modal`、`reward_ready`、`erebus_enter`、`hub_prerun`、`hub_greet`、普通 `game_event` 与战斗复盘动态切至 `gemini-4-neon-low`，仅在多件商店权衡、多选剧情分支或复杂多门路线时保留 `gemini-4-neon-medium` / `gemini-4-neon-high`。
  2. 在 `DualBrainRunner.run()` 切房时强制清空 `arrived_since` / `arrived_triggered` 并限定 `fallback_ready` 仅检查当前房间，同时将 `_active_slow_trigger` 赋值并入 `_slow_lock` 原子出队区，彻底消除两席慢脑交互差异。
  3. `tests/test_agent_player.py` 新增 `test_dynamic_slow_model_tier_routing_and_room_scoped_interact_parity`，全量 **23/23 PASS**（job `Wd4AXKbkZeIC`）。
- **Run 8 实机终验（job `l35CfeDE_yfv`，exit 0，全片 `104.6 s`，主流程 `99.03 s`）**：
  - **已发布主展示视频（`--key agentplayer/showcase`）**：**`videos/agentplayer-20261203-213224-186350.mp4`**（`104.6 s`，`34.3 MB`，NVENC，`notBlack = true`，`rebinds = 0`，已自动替换 Run 7e）。
  - **双席同步极速选祝福与零回退交互**：席 1（星光）选 `#3 冰霜打击 DemeterWeaponBoon`（**`boonDecisionE2ESec = 7.11 s`**，`slowInt=24, fbInt=0`）；席 2（墨渊）选 `#1 冰霜绝技 DemeterSpecialBoon`（**`boonDecisionE2ESec = 7.21 s`**，`slowInt=1, fbInt=0`），互补普攻/特技构筑且两席仅差 `0.10 s`，全部慢脑回合动态运行于 `gemini-4-neon-low`（双席各 13 轮）。
  - **双猫娘并肩实打清房（10 帧逐帧目视验片通过）**：双席于 `+80–81 s` 同步开战至 `+90.5 s` 满血无伤零作弊（`god=OFF`）清房，双方均明确触发 `combat_engage = 2`（席 1 `pad=358`，席 2 `pad=624, cmp=13`）；`t=86 s`（封面帧）可见席 1 法阵冰爆飘字 `50/26/20` 与席 2 冰霜特技斜向射线同帧命中，`t=88 s` 双重叠法阵，`t=90 s` 双线同射且墨渊实时吐槽「`(墨渊-均衡) 你普攻我特技双冰冻结，这下稳啦喵~`」，`t=92 s` 墨渊冰霜特技收掉最后一怪；全程零 `*` 缺字、`puppets=23, foreign=0, vg+0`，真实 `C:\Users\81946\Saved Games\Hades II`（13 个文件）前后比对 `equal = true`。
  - **实测 TPS（`tpsSummary`）**：快脑 `gemini-4-hydrogen-low` 共 `11,852 tokens / 78.92 tok/s`（席 1 `76.41 tok/s`，席 2 `81.39 tok/s`）；慢脑 `gemini-4-neon-low` 共 `9,034 tokens / 69.86 tok/s`（席 1 `64.68 tok/s`，席 2 `75.75 tok/s`），总计 `20,886 output tokens`。

#### 4.6.2 Run 9（D107 8 方向近身障碍雷达、精确视口分层感知、`combatPlan`、`inspect_self` 与统一事件流终验）
- **实装目标**：针对 Run 8 审片中「墨渊在十字路蓝月灯柱+枯树 V 型凹槽卡滞 25 s（总 `48.6 s`）」的唯一明显瑕疵，落地 D107 纯玩家近身障碍雷达与视口边界感知、慢脑主动武器/祝福分析（`combatPlan`）、只读自查工具（`inspect_self`）及自/队友血量与本地化台词事件流。
- **核心架构落地**：
  1. **8 方向近身障碍雷达 + 战斗弹道 LOS + 精确 D047 全员取景视口（`tools/dual/guest-probe.lua`、`tools/player/navigator.py`）**：
     - 客机每房仅复用 1 个 `InvisibleTarget`（`Group = "Scripting"`, `H2TView = true`，切房/断连通过 `destroyRadarProbe()` 自动销毁，严格零 D040 `foreign` / `vgErrors` 污染），调用原版只读 `IsLocationBlocked({ CheckUnits = false })` + `HasLineOfSight({ StopsUnits = true })` 扫描 8 方向（`N/NE/E/SE/S/SW/W/NW`）两圈（`100 px / 220 px`），实时输出 `nearbyClearance: { blocked, open, freeDistPx, targetProjectileLos, targetKey }`；战斗态对视口内最近活敌额外做 `StopsProjectiles = true` 射界检测，且**严格不导出任何怪物内部动作/技能/AI/冷却字段**（彻底移除 `act` 并在 `cli.py` 以 `FORBIDDEN_ENEMY_KEYS` 兜底剥离）。
     - 联机房精确读取 H2T D047 P5 全员取景相机 `view.camera.plan`（`cx, cy, fraction` -> `halfW = 960/fraction, halfH = 540/fraction`），本地 Hub 使用英雄位置与 `RoomData.ZoomFraction`，1:1 贴合玩家实际可见屏幕；`LocalNavigator.ingest_radar()` 将雷达阻塞方向实时写入占用栅格与 `filter_dash()`（严禁向雷达阻塞方向 Dash），射界受阻时触发顺畅侧移（`clear_los_*`）。
  2. **视口过滤 + 距离分层交互与跨房作用域隔离（`tools/player/cli.py`、`tools/player/run_dual_brain.py`）**：
     - 仅向快慢脑暴露当前视口内物体并按距离分层为 `inReach (<=180px)` / `near (180–550px)` / `visible (>550px)`；慢脑 `interact` 严格限制仅允许对 `inReach` 目标触发。
     - 目标位于视口外时，慢脑基于 `hades2-world-lore/SKILL.md` 空间方位常识通过 `directFast.exploreDirection`（绑定 `room` 作用域、切房自动清空 `_fast_intent` 防跨房方向残留）指挥快脑/运动层结合 8 方向雷达探索；地牢内同步支持非 Hub `explore_room` 与战斗中无可见敌时的队友靠拢（`combat_regroup_ally`）。
     - 非战快脑改为极简近身感知（`format_fast_observe_text`：自身状态 + 8 方向雷达 + `inReach`/`near` + 慢脑目标），战斗快脑叠加视口可见敌与 `targetProjectileLos`。
  3. **Skill 优先的慢脑主动战术规划 `combatPlan` + 只读 `inspect_self` + 扩展统一事件流**：
     - 在 `combat-tempo/SKILL.md`、`player-cli-contract/SKILL.md` 与 `hades2-world-lore/SKILL.md` 写入慢脑结合武器+已获 `Traits`+敌情输出结构化 `combatPlan`（`stance`/`preferredRangePx`/`primarySkill`/`targetPriority`/`tacticalNote`）的规范，运动层完全通用执行（零武器/敌人名硬编码）。
     - 新增纯只读自查工具 `inspect_self`（`cli.inspect_self`、`PlayerSeatClient.inspect_self()`、`inspect-self` 子命令、快脑 `tool="inspect_self"`、慢脑 `inspectSelf`）。
     - `guest-probe.lua` 统一 `events[]` 新增 `hp_drop`、`low_hp`、`last_stand_used`、`ally_down`、`ally_revived`，并为 `dialogue_open` / `dialogue_line` / `speech` 附带 `GetDisplayName` 本地化 `speakerName`、`text` 与 `choices: [{index, text}]`（无需轮询）。
- **离线全量单测**：`tests/test_agent_player.py` 扩充至 **26/26 PASS**（job `EsI-sxUoprbf`，15.2 s，覆盖 8 方向雷达写入/禁撞墙 Dash/射界受阻侧移、视口过滤与 `inReach` 门禁、零敌方内部字段泄露、极简快脑观测、`combatPlan` 驱动射程与普攻/特技切换、`inspect_self`、血量/倒地事件 Steer、地牢 `explore_room` 及 `guest-probe.lua` 无 BOM 与 D040 探针断言）。
- **实机验证成果（Run 9b `pNGKW3yIcDTr` + 终版 Run 9f `_bb2ZGPM97FQ`）**：
  - **十字路 8 方向雷达避障实测提速 30.7 s**：Run 9b（`104.4 s`，PASS）中席 2 墨渊从 Run 8 的 `48.6 s` 降至 **`17.9 s`**（快脑实机连续按雷达输出 `SE受阻->S->SE->E`，席 1 `14.3 s`，双席零蓝月灯柱/枯树 V 槽卡死），同时通过 `t72/t76/t84` 逐帧抽检定位并修复了联机房全员取景相机视口同步（`view.camera.plan`）与跨房 `directFast` 作用域隔离。
  - **终版旗舰录屏 Run 9f（job `_bb2ZGPM97FQ`，exit 0，全片 `138.9 s`，主流程 `131.88 s`）**：
    - **已发布主展示视频（`--key agentplayer/showcase`）**：**`videos/agentplayer-20261203-224904-848972.mp4`**（`138.9 s`，`46.8 MB`，NVENC，`notBlack = true`，`rebinds = 0`）。
    - **双席互补极速祝福 + `inspect_self` 实机调用 + 双猫并肩满血无伤清房**：席 1 星光选 `DemeterWeaponBoon`（冰霜打击，`boonDecisionE2ESec = 8.08 s`，`fbInt=0`，`combat_engage=1`）；席 2 墨渊实机调用 `inspect_self = 1` 并选 `DemeterSpecialBoon`（冰霜绝技，`boonDecisionE2ESec = 9.37 s`，`fbInt=0`，`combat_engage=1`）；双猫娘于 `t=118–123 s` 肩并肩在重叠法阵内以冰霜普攻+冰霜特技射线合火击杀并触发「环境击杀!」，**双席均以 `30/30` 满血无伤（`god=OFF`）极速清房**。
    - **12 帧逐帧视觉质检（`t=10, 25, 98, 112, 118, 120, 121, 122, 123, 124, 126, 134 s`）全部通过**：`t=112 s` 双 D102 原版祝福卡并列、`t=120 s`（封面主图）星光槽 1 + 墨渊槽 2 互补点亮且双猫同框法阵+冰霜特技斜射+环境击杀、`t=121 s` 双猫集火飘字 `26` 与金币弹字 `+6 / +2`、全程零 `*` 缺字、D040 `puppets=22, foreign=0, vg+0`（实证 `H2TView=true` 雷达探针零泄露）、真实 `C:\Users\81946\Saved Games\Hades II`（13 文件）前后比对 `equal = true`。
    - **实测 TPS（`tpsSummary`）**：快脑 `gemini-4-hydrogen-low` 共 `18,120 tokens / 95.72 tok/s`；慢脑 `gemini-4-neon-low` 共 `12,715 tokens / 74.28 tok/s`，总计 `30,835 output tokens`。

#### 4.6.3 Run 10（D107b 非战斗连续局部 A*、220px 非目标门禁行区、到达滞回减速、快脑工具层硬门禁推流与官方 zh-CN 字库过滤终验）
- **问题定位与用户架构定型**：针对 Run 9f 审片检出的三处体验瑕疵——① 席 1 在 `Hub_PreRun` 刚入场默认按 `sw` 踩回 `AutoActivate` 返回门 `421119` 折返 6 次；② 奖励球 `rdist <= 115px` 无滞回与减速导致在球旁轻过冲绕圈；③ 头顶气泡「叼」字不在 Hades II `zh-CN` 字库渲染为 `*`——按用户定死的最终精简架构落地 D107b：
  1. **非目标切图/自动门 220px A* 禁行区 + 修正 `Hub_PreRun` 出桥方向（`tools/dual/guest-probe.lua`、`tools/player/navigator.py`、`tools/player/run_dual_brain.py`、`tools/player/skills/hades2-world-lore/SKILL.md`）**：
     - `guest-probe.lua` 导出门 `autoActivate` 标记并将 8 方向局部雷达扩至三圈（`100 / 220 / 340 px`，仍复用唯一 `H2TView=true` 探针，零 D040 污染）；
     - `LocalNavigator` 新增 `forbidden_zones`（半径 `220px` 硬禁区 + `95px` 缓冲区，同步拦截普通转向、脱困与 `filter_dash`），自动隔离视口内所有非目标切图/自动返回门（尤其 `Hub_PreRun` 的 `421119` `DeathAreaSwitchRoom -> Hub_Main`）；修正 `Hub_PreRun` 出桥默认探索方向为 `se`（离开西北入口桥进入中央武器环，冥界门 `420947` 入视口后连续 A* 锁门直达），并新增 `hubPreRunBounces` 硬指标计数。
  2. **非战斗常规移动一律连续局部 A* + 正常到达停步 + 快脑工具层硬门禁与拦截回执推流（`tools/player/run_dual_brain.py`、`combat-tempo/SKILL.md`、`player-cli-contract/SKILL.md`）**：
     - 非战斗移动（十字路、备战区、拿奖励、找商店、过门、地牢探索/靠拢队友）全权交由 `LocalNavigator` 连续局部 A* 驱动，近距（`<240px`）自动平滑减速收敛（摇杆 `0.35~0.65` + `0.14s` 短脉冲），进入 `<=145px` 停步并在 `<=180px` 严格滞回静止等待慢脑交互，彻底消除过冲绕圈与每 2 秒快脑打断抖动。
     - **工具层硬门禁与推流回执**：当房间无可攻击活敌（`attackableEnemies == 0` / `nonCombatPathfinding=true`）时，工具层与运动层强制拒绝快脑一切走位工具（`steer_dir`/`combat_engage`/`attack`/`dash`/`navigate_to` 全部 no-op，不覆盖寻路），并将 `tool_rejected: no_attackable_units` 与房间状态推流给快脑下一轮上下文使其立即停手不空转；仅在 `attackableEnemies > 0` 时由快脑高频微操战斗走位与输出。
  3. **基于 Hades II 官方 `zh-CN` 字库的零 `*` 缺字过滤兜底（`tools/player/zh_cn_glyphs.txt`、`tools/player/blackboard.py`、`gemini-persona/SKILL.md`）**：
     - 直接从游戏 `Content/Game/Text/zh-CN/*.sjson` 提取全部 3,523 个已验证汉字生成 `zh_cn_glyphs.txt`，在 `format_overhead_thought` 中自动执行同义安全替换（如 `叼->拿`、`岚->星`、`茸->毛`）并过滤任何字库外生僻字，从根本上杜绝头顶气泡 `*` 缺字。
- **离线全量单测**：`tests/test_agent_player.py` 扩充至 **28/28 PASS**（job `_D_0xnwXvu-S`，17.9 s，新增 `Hub_PreRun` 禁踩 `421119` 与 A* 绕门、非战斗连续 A* 不被快脑打断、奖励到达滞回/减速、无活敌工具层硬门禁+`tool_rejected` 推流与官方 `zh-CN` 字库过滤单测）。
- **Run 10 终版实机旗舰验收（job `OT71ukozN4EI`，exit 0，全片 **`95.7 s`**，`blackSeconds = 0`，`rebinds = 0`）**：
  - **已发布主展示视频（`--key agentplayer/showcase`）**：**`videos/agentplayer-20261203-233521-011913.mp4`**（`95.7 s`，`31.9 MB`，NVENC，比 Run 9f 缩短 **43.2 s**）。
  - **硬核验全达标**：
    - **双席折返严格为 0**：席 1 `hubPreRunBounces = 0`（`Hub_Main 15.0 s` → `Hub_PreRun` 抵门 `23.0 s`）；席 2 `hubPreRunBounces = 0`（`Hub_Main 15.9 s` → `Hub_PreRun` 抵门 `23.9 s`，比 Run 8 提速 `32.7 s`）；双席 `39.0 s` 同步进厄瑞波斯（比 Run 9f 快 `51.5 s`）。
    - **奖励球旁连续 5 秒零旋转（`t=56–60 s` 逐秒核验）**：双席于 `51.1 / 51.2 s` 稳稳停在得墨忒尔祝福球旁零重跑、零旋转，随后独立弹出 D102 祝福三选一并领取互补祝福——席 1 星光 `DemeterWeaponBoon`（冰霜打击，`boonE2E = 7.87 s`，`fbInt=0`，`combat_engage=2`），席 2 墨渊 `DemeterSpecialBoon`（冰霜绝技，`boonE2E = 16.8 s`，`fbInt=0`，`combat_engage=1`）。
    - **双猫并肩无伤清房 + 零 `*` 缺字（16 帧全片目视质检通过）**：`t=78 s`（封面主图）双猫同框法阵集火冰爆飘字 `40/26`，`t=80 s` 双重叠 8 字法阵齐发女巫法杖波，双席均以 `30/30` 满血零作弊（`god=OFF`）清房且全程零 `*` 缺字；D040 `puppets=22, foreign=0, grantFx=+1, intro=+1, banner=+1, vg+0`；真实 `C:\Users\81946\Saved Games\Hades II`（13 文件）前后比对 `equal = true`。
    - **跑图 Token 大幅节省 83%（`tpsSummary`）**：快脑 `gemini-4-hydrogen-low` 仅消耗 **`3,073 tokens`**（对比 Run 9f `18,120 tokens` 降幅 **83%**，席 1 `10` 次 / 席 2 `3` 次，`fastRej = 0`，`69.10 tok/s`）；慢脑 `gemini-4-neon-low` `11,970 tokens / 76.47 tok/s`，总计 `15,043 tokens`（总量减半）。
- **Run 10b 冥界门真实 `interactDistance` 停稳滞回补丁与终版旗舰录屏（job `YWDeEj-778gi`，exit 0，全片 **`82.2 s`**）**：
  - 针对 Run 10 审片在 `t=24–32 s` 抓出的冥界门 `420947` 惯性滑移出硬编码 `180px` 触发退跑重寻问题，在 `tools/player/cli.py`（`effective_in_reach_dist`）与 `tools/player/run_dual_brain.py` 将门到达/保持半径及 `_slow_interact_authorized` 校验统一按门自身 `interactDistance` 计算：`hold_dist = max(IN_REACH_DIST, min(interact_r * 0.92, 270.0))`、`use_thresh = min(hold_dist - 40.0, max(150.0, interact_r * 0.72))`，且备战区冥界门按下 `Use` 后原地静候切房；`tests/test_agent_player.py` 新增 `test_d107b_escape_door_interact_distance_hold_no_slide_back`，全量 **29/29 PASS**（job `tECduj2zzOcE`，17.8 s）。
  - **终版主展示视频（`--key agentplayer/showcase`）**：**`videos/agentplayer-20261203-235136-529289.mp4`**（**`82.2 s`**，`27.6 MB`，NVENC，`notBlack = true`，`rebinds = 0` —— 全项目历史最快最丝滑一镜到底！）。
  - **16 帧逐帧质检（含 `t=22, 24, 26, 28, 30, 32, 34 s` 冥界门前逐 2 秒核验）全部零缺陷**：`t=24–32 s` 席 1 稳停 `[E] 前往冥界` 前纹丝不动、席 2 顺着东南路直抵身旁零往返（双席 `hubPreRunBounces = 0 / 0`，`35.7 s` 同步入 `F_Opening02`）；`t=45–48 s` 奖励球旁零旋转；`t=54 s` 双席同步 D102 互补祝福（星光 `DemeterSpecialBoon 12.47 s` 槽 2、墨渊稀有 `DemeterCastBoon 7.01 s` 蓝框槽 3，均 `fbInt = 0`）；`t=63/65 s`（封面主图）双猫并肩在蓝色稀有冰雪之环内齐发冰霜特技与法阵冰爆飘字 `120` / `71` 且双席均以 `30/30` 满血无伤（`god=OFF`）清房；总 Token 仅 **`10,927`**（快脑 `3,068 tokens / 88.7 tok/s`，`fastRej = 0`），零 `*` 缺字、`puppets=22, foreign=0, vg+0`，真实 `C:\Users\81946\Saved Games\Hades II`（13 文件）前后比对 `equal = true`。

#### 4.6.4 Run 11 / Run 11b（`own_input.lua` 底层摇杆归零释放 + 单边沿 `stop()` + D108 MOBA/RTS 整房静态地形 2D 网格 A* 与拉直终验）
- **根因 1：奖励球旁原轴陀螺自转的底层粘滞修复（`tools/testpkg/own_input.lua`、`tools/player/cli.py`、`tools/player/run_dual_brain.py`、`tests/own_seat.lua`）**：
  - 根因定位：Run 10b 逐 `0.4 s` 复核发现 `own_input.lua:71` 在收到 0 段停止指令时直接令 `own.segments = nil` 并返回 `nil`，从未向 `SubmitLocalPad` 与权威端吐出 `{ moveX = 0, moveY = 0, buttons = 0 }` 归零释放帧，导致客机本地原生摇杆粘滞在上一帧非零向量上持续原地旋转。
  - 修复实现：① `tools/testpkg/own_input.lua` 在 `OwnInput.start` 收到 0 段停止指令时置 `own.releasePending = true`，于 `OwnInput.sample` 吐出一次 `{ moveX = 0, moveY = 0, buttons = 0, aimX = 0, aimY = 0 }, true` 后再归 `nil`（`tests/own_seat.lua` 新增归零释放帧断言）；② `cli.py:stop()` 显式写入极短归零段 `0.000 0.000 0 0.050`；③ `run_dual_brain.py` 改为仅在 `pad -> stop/modal` 单边沿触发一次 `stop()`（消除静止等待期间 10 Hz 刷写 `commandId` 重置 `Own.resetStats`），并放开 `approach_reward` / `approach_reward_detour` / `approach_shop` 运动日志记录。
- **根因 2：D108 MOBA/RTS 整房静态地形 2D 网格 A* + RTS 拉直 + 磁盘缓存（`tools/dual/guest-probe.lua`、`tools/player/navigator.py`、`tools/player/run_dual_brain.py`）**：
  - 严格遵循 MOBA/RTS 战争迷雾原则（静态地形供寻路，敌人/奖励/NPC 等动态实体继续严格受相机视口过滤）：`guest-probe.lua` 复用唯一 `H2TView=true` 探针与只读 `IsLocationBlocked({ Id = probeId, CheckUnits = false })` 按房间名一次性 BFS 扫描整房静态地形网格（受 `GetMapName() == curRoomName`、`inputAllowed ~= false`、`not roomIntroActive`、`blkCount >= 8` 与英雄坐标边界五重门控防切图竞态污染），持久化缓存至客机 `profile\Hades2Together\nav-grid-<room>.json` 与运行期临时目录 `state/nav_cache/`（绝不碰 `Saved Games`，同图 0 ms 复用）。
  - `navigator.py` 加载静态 2D 地形网格并执行 8 邻域全房 A* + 墙体柔距加权 + 非目标门 220px 禁行区叠加 + RTS `_line_clear` / `_string_pull_waypoint` 路径拉直（在线无静态网格模式自动回退局部 2 步前瞻避免误穿未探障碍）。
- **离线全量单测**：Lua `tests/all.py -k own_seat` & `-k input_edges` PASS；Python `tests/test_agent_player.py` 扩充至 **31/31 PASS**（新增 `test_d108_stop_neutral_frame_and_single_edge_release`、`test_d108_static_terrain_grid_astar_string_pull_and_disk_cache` 及 `own_input.lua` / `guest-probe.lua` 完整性与零 BOM 断言）。
- **Run 11b 终版实机旗舰验收（job `RBhOo9tMF-wN`，exit 0，主流程 **`82.38 s`** / MP4 **`87.97 s`**，`rebinds = 0`）**：
  - **已发布主展示视频（`--key agentplayer/showcase`）**：**`videos/agentplayer-20261204-004205-754988.mp4`**（`88.0 s`，`28.8 MB`，NVENC，`notBlack = true`，`userObsFilesUnchanged = true`）。
  - **全路段零绕路零自转（29 帧全片目视质检通过，含奖励球等待窗连续 15 帧 `0.4 s` 密集核验）**：
    - **十字路口与备战区双席全程零 `hub_unstuck_detour`、零折返、零门前滑步**：`Hub_Main` 席 1 **`11.35 s`** / 席 2 **`11.34 s`**（双猫肩并肩单线绕釜直进 `Hub_PreRun`）；`Hub_PreRun` 席 1 **`6.33 s`** / 席 2 **`6.03 s`**（`hubPreRunBounces = 0 / 0`，`t=26–29 s` 双席并立 `[E] 前往冥界` 纹丝不动）。
    - **奖励球旁连续 15 帧 `0.4 s`（`t=42.4–48.0 s`）逐帧静止零自转**：双席抵球后立即释放摇杆、原地静止如雕塑，权威与双客机坐标完全一致，且 `approach_reward` 二次触发严格为 0、`fallbackInteractsExecuted = 0 / 0`。
    - **双席同步 D102 互补祝福 + 零作弊真实承伤应急切换与双猫并肩清房**：`t=52–54 s` 双席同屏弹出独立得墨忒尔三选一（星光选槽 1 `DemeterWeaponBoon` 冰霜打击；墨渊选槽 2 `DemeterSpecialBoon` 冰霜绝技）；战斗中墨渊真实承伤至 `21/30` 触发 `hp_drop` 实时 Steer 切换 `balanced -> dodge_first` 掩护星光（`30/30`），`t=73 s` 双猫绿光冲刺合火清房；总计 `13,701 output tokens`（快脑 `2,766 tokens / 93.93 tok/s`，`fastRej = 0`；慢脑 `10,935 tokens / 70.38 tok/s`），全程零 `*` 缺字、D040 `puppets=22, foreign=0, grantFx=+1, intro=+1, banner=+1, vg+0`、真实 `C:\Users\81946\Saved Games\Hades II`（13 文件）前后比对 `equal = true`。
- **Run 11c 核心多人预测层 `src/client/own_seat.lua` 朝向绝对目标收敛修复与终验（job `zCINe1kkz63W`，exit 0，全片 **`90.4 s`** / 主流程 **`85.14 s`**）**：
  - **根因定位与修复（`src/client/own_seat.lua`、`tests/aim.lua`）**：针对 Run 11b 复核揪出的多人预测核心 Bug——朝向角 `a` 是收敛目标量而非位置积分量，原 `Own.frame` 执行 `(a + action.turn) % 360` 且 `Own.reconcile` 用 `shift(own, at, 0, 0, da)` 污染后续移动记录，导致客机 2 在相位滞后急转弯时产生 `+150° / -150°` 持续 360° 陀螺自转正反馈——将 `Own.frame` 改为直接对比实时朝向 `Aim.facing(g, heroId)` 与权威绝对朝向 `own.authA`（已收敛在 `own.turn` 内则零动作，否则直接转向 `own.authA % 360`），并将 `Own.reconcile` 历史修正收敛为仅对 `not r.moving` 且仍处旧朝向的静止记录覆写为 `ent.a % 360`。`tests/aim.lua` 新增 `own seat turning in phase lag does not overshoot or spin`，离线全量 `python tests/all.py --tier offline -k lua/`（含 `lua/aim`、`lua/own_seat`、`lua/guest_view`）全绿 PASS。
  - **终版主展示视频（`--key agentplayer/showcase`）**：**`videos/agentplayer-20261204-010347-770912.mp4`**（`90.4 s`，`30.4 MB`，NVENC，`rebinds = 0`，`notBlack = true`，`userObsFilesUnchanged = true`）。
  - **24 帧全片 + 6 帧 2x 放大裁剪（`t=41.6–43.6 s` 逐 `0.4 s`）目视质检通过**：客机 2 进 `F_Opening02` 冲向祝福球全程零 360° 自转、`t=43.2 s` 落地平滑转向西北直抵祝福球、`t=44.0–46.4 s` 双席静止如雕塑、`t=54 s` 双席同步 D102 得墨忒尔三选一（星光槽 3 `DemeterCastBoon` + 墨渊槽 2 `DemeterSpecialBoon`）、`t=70/74/82 s` 双席零作弊（`god=OFF`）均以 **`30/30` 满血无伤**清房；总计 `12,824 output tokens`（快脑 `3,069 / 81.9 tok/s`，`fastRej = 0`；慢脑 `9,755 / 66.89 tok/s`），`hubPreRunBounces = 0 / 0`，全程零 `*` 缺字、D040 `puppets=22, foreign=0, vg+0`、真实 `C:\Users\81946\Saved Games\Hades II`（13 文件）前后比对 `equal = true`。
- **Run 11d 终极收官录屏：`room_intro.lua` 进房站起动画恢复 + `Hub_Main` 零偏航零冲刺连通分量 A*（job `6dn8ZytXO-W0`，exit 0，全片 **`79.6 s`** / 主流程 **`74.47 s`**，全项目历史最快最丝滑！）**：
  - **Bug 1 根治（`src/client/room_intro.lua`、`tests/room_intro.lua`）**：针对 `RoomEntranceMaterialize` 设 `MelinoeDeathReEnter` 后因 `FireWeaponFromUnit = false` 被屏蔽导致双客机本席主角持续蜷曲滑行的问题，在 `startIntro` 的 `scope` 中包裹 `SetAnimation` 记录 `task.touchedHeroAnim = true`，并将 `FireWeaponFromUnit` 改为零武器副作用安全拦截（当 `args.Id == resolvedHeroId` 时同帧 `SetAnimation({ DestinationId = resolvedHeroId, Name = "MelinoeIdle" })`），且在 `cleanupTask` 中对 `task.touchedHeroAnim` 一律恢复 `MelinoeIdle`（覆盖正常播完与 `hero_moved`/`room_change`/`cutscene` 打断双路径）；`tests/room_intro.lua` 新增双路径回归单测 PASS。
  - **Bug 2 根治（`tools/player/run_dual_showcase.py`、`tools/player/run_dual_brain.py`、`tools/player/navigator.py`、`tests/test_agent_player.py`）**：彻底移除 `compute_motor_step` 中一切盲目移动向量旋转偏置并将 `DUO_PROFILES` 双席 `hub_lane_bias` 归零；非战斗寻路与脱困彻底禁按 `Dash`（`btn = 0`）；`navigator.py` 新增基于 BFS 可达连通分量与 8 邻域开阔度加权的远端目标选点、目标滞回锁以及静态网格短暂卡顿优先局部封格由 A* 立即重算（替代盲目反向绕圈）；新增 `test_d108_hub_main_spawn_pool_zero_dash_zero_detour_both_seats` 圆形出生池单测，全量 Lua（`room_intro` / `aim` / `dual_aim` / `own_seat`）+ Python **32/32 PASS**。
  - **终版主展示视频（`--key agentplayer/showcase`）**：**`videos/agentplayer-20261204-012627-635908.mp4`**（**`79.6 s`**，`26.3 MB`，NVENC，`rebinds = 0`，`notBlack = true`，`userObsFilesUnchanged = true`）。
  - **26 帧全片 + 12 帧左右双席 2x 放大裁剪目视质检全零缺陷**：
    - **`t=5–15 s`（`Hub_Main` 出生池）**：双席 0 次冲刺、0 次 `hub_unstuck_detour`、0 绕圈，顺着东南石道成队形丝滑走出（席 1 **`11.37 s`** / 席 2 **`11.28 s`**）；`Hub_PreRun` 席 1 **`6.32 s`** / 席 2 **`6.02 s`**（`hubPreRunBounces = 0 / 0`，`t=28 s` 双席并立 `[E] 前往冥界` 纹丝不动）。
    - **`t=39.6–41.6 s`（`F_Opening02` 冲向祝福球 2x 放大逐 `0.4 s` 双席核验）**：左右两个客机**本席主角与对方木偶全部 100% 挺直冲刺奔跑、法杖平行拖尾、彻底零蜷曲滑行、彻底零 360° 陀螺自转**；`t=42.4–44.4 s` 抵球原地静止如雕塑、`fallbackInteractsExecuted = 0 / 0`。
    - **`t=50 s` & `t=61/63/70 s`**：双席同步 D102 得墨忒尔三选一（星光 `DemeterSpecialBoon 7.31 s` + 墨渊 `DemeterSpecialBoon 9.98 s`），战斗中大蓝紫法阵内双猫高燃合火（`t=61 s` 封面主图：星光近身 `34` 冰爆 + 墨渊远程白色冰霜特技射线 + `hp_drop` 实时反击宣言），零作弊（`god=OFF`）极速清房（星光 `27/30`、墨渊 `30/30` 满血无伤）；总计 **`11,690 output tokens`**（快脑 `2,584 / 95.82 tok/s`，`fastRej = 0`；慢脑 `9,106 / 65.98 tok/s`），全程零 `*` 缺字、D040 `puppets=22, foreign=0, vg+0`、真实 `C:\Users\81946\Saved Games\Hades II`（13 文件）前后比对 `equal = true`。
- **Run 11e `v0.0.3` 最终旗舰版：纯双客机 `1920×540` 画幅 + `星光`/`墨渊` 头顶中文名牌 + `banner_hud` 横幅唤醒 + 非对称「萌新×向导」沉浸双人演出（job `Qxj6sUlzVEoD`，exit 0，全片 **`116.6 s`**，`33.8 MB`）**：
  - **添头 1（队友头顶中文名牌 `星光` / `墨渊`）**：`tools/dual/dual.ps1` `Write-DualControl` 升级 UTF-8（无 BOM），`tools/dual/authority-probe.lua` + `tools/trio/trio.ps1` 新增 `rename <1|2> <name>` 实时改名并强制刷新 Crossroads `hubPeers` 广播；`src/hack/nameplates.lua` 原生使用 `LatoBold` 26pt 绘制简体中文名牌零 `*` 缺字；`live-dual-showcase.ps1` 开跑前设为 `星光` / `墨渊`，结束后于 `finally` 自动恢复 `Guest1` / `Guest2`。
  - **添头 2（纯双客机左右并排 `--layout guests`）**：`tools/media/obs.py` 新增 `guests` 布局 `((1920, 540), {guest: (0, 0, 960, 540), guest2: (960, 0, 960, 540)})` 并自动同步现有 H2T profile 画幅（保留原有 `trio` 布局不变），`tools/trio/trio.ps1` `record start <label> [--layout trio|guests]` 透传画幅，`live-dual-showcase.ps1` 默认启用 `--layout guests`（无权威窗、无大黑边）。
  - **添头 3+1（`banner_hud` 优先级 74 立即唤醒 + 零字库限制 Skill + 非对称「萌新星光 × 资深向导墨渊」）**：
    - `guest-probe.lua` + `blackboard.py` + `run_dual_brain.py` 为 `banner` / `door_hud` 提供可读中文地名映射（`三岔路口`/`备战区`/`厄瑞玻斯` 等）与 `firstVisit` 初访/重游标记，并在 `TRIGGER_PRIORITY` 赋予 `banner_hud = 74` 立即唤醒（高于日常战斗/切房、低于 `arrived_interact`/`boon_modal`）；
    - 彻底清除所有 `SKILL.md` 及慢脑 Prompt 中的字库/3523/生僻字检查限制（字库安全过滤仅保留在 Python 渲染层自动兜底，不拖慢推理）；
    - `tools/player/skills.py` 支持按席位 `exclude_names`，`DUO_PROFILES[1]`（星光）设为对冥界一无所知的元气萌新小白（不注入 `hades2-world-lore`），`DUO_PROFILES[2]`（墨渊）设为熟知全部典故的资深傲娇向导（完整注入 `hades2-world-lore`，含大区联想、初见探索欲与 NPC 送礼熟稔度成长元规则）；全量单测 **62/62 Python PASS** + Lua 离线回归 PASS。
  - **终版主展示视频（`--key agentplayer/showcase`）**：**`videos/agentplayer-20261204-015332-095044.mp4`**（**`116.6 s`**，`33.8 MB`，`1920×540 @ 30fps`，NVENC，`rebinds = 0`，`notBlack = true`，`userObsFilesUnchanged = true`）。
  - **24 帧全片 + 12 帧 2x 放大裁剪目视质检全零缺陷**：
    - 全程 `1920×540` 纯双客机 1:1 紧贴并排、零权威窗、零大黑边，左右两屏队友头顶均清晰显示 **`墨渊`** / **`星光`**（零 `Guest1`/`Guest2`、零 `*` 缺字）；
    - `t=6/10 s`（三岔路口）、`t=24/28 s`（备战区与冥界门）、`t=44 s`（双屏原生 **`厄瑞玻斯`** 大字横幅同框）实时触发 `banner_hud`（席 1 = `6` 次 / 席 2 = `5` 次），现场自然演绎萌新发问 × 向导科普（如「哇前面是备战区，墨渊里面有啥呀喵?」↔「前面是备战区，带你看暗夜武器别走丢喵!」、「好耶，厄瑞玻斯的试炼听起来好刺激喵!」↔「哼萌新别乱冲，厄瑞玻斯是赫卡忒试炼喵!」）；
    - `t=54 s` 双席同步 D102 得墨忒尔祝福三选一（星光 `DemeterWeaponBoon` 冰霜打击 + 墨渊 **史诗** `DemeterCastBoon` 冰雪之环），`t=95 s` 旗舰封面帧双法阵叠放冰晶雪花特效 + 双方同时跳出 `40` 伤与左侧双祝福栏点亮，`t=114 s` 零作弊（`god=OFF`）合火清房收官（星光 `21/30`、墨渊 `30/30`）；`hubPreRunBounces = 0 / 0`、`fallbackInteractsExecuted = 0 / 0`、D040 `puppets=22, foreign=0, vg+0`、真实 `C:\Users\81946\Saved Games\Hades II`（13 文件）`equal = true`。
- **Run 11f `v0.0.3` 最终发布版：页顶 `Overlay` 常驻小行字 + 「近战平 A 莽撞萌新 × 中远程法阵特技向导」双风格分化（job `xexX8lAHUQxP`，exit 0，全片 **`84.9 s`** / 主流程 **`79.37 s`**，`26.9 MB`）**：
  - **页顶 `Overlay` 常驻小行字（`tools/dual/guest-probe.lua`）**：将 `player-thought` 从英雄头顶 `Combat_UI_World` 改为屏幕顶边 `CreateScreenObstacle({ Name = "BlankObstacle", Group = "Overlay", X = ScreenCenterX or 960, Y = 20, H2TView = true })` + `LatoBold` `FontSize = 19` `Width = 1600` `VerticalJustification = "Top"`；实测 `Overlay` 层严格高于得墨忒尔祝福三选一菜单（`Combat_Menu`）与大区横幅，打开祝福弹窗时思考文字 **100% 清晰可见、绝不消失、不遮挡标题与卡片**，冲刺亦零晃动，跨图按 `MapLoads` 重置不毁回收 ID（严格满足 D040）。
  - **双席战斗风格鲜明分化（`tools/player/run_dual_showcase.py`、`tools/player/run_dual_brain.py`、`tools/player/skills/duo-coop-persona/SKILL.md`）**：
    - **Seat 1「星光」（近战平 A 莽撞萌新）**：`keepDistance=165`、`primarySkill="attack"`、`useCast=false`、`useSpecial=false`，收紧纯近战起手距离，实机选 `DemeterWeaponBoon`（冰霜打击）全程贴脸近战平 A；
    - **Seat 2「墨渊」（中远程法阵特技控场向导）**：`keepDistance=325/330`、`primarySkill="special"`、`useCast=true`、`useSpecial=true`，放宽 `dodge_first` `cast_snare` 距至 `265px`，实机选 `DemeterSpecialBoon`（冰霜绝技）全程中远距离风筝 + 高频铺法阵与远程特技掩护星光；全量单测 **63/63 Python PASS**。
  - **终版主展示视频（`--key agentplayer/showcase`）**：**`videos/agentplayer-20261204-020906-188801.mp4`**（**`84.9 s`**，`26.9 MB`，`1920×540 @ 30fps`，NVENC，`rebinds = 0`，`notBlack = true`，`userObsFilesUnchanged = true`）。
  - **22 帧全片目视质检全零缺陷**：
    - **`t=54/58/60 s`（祝福弹窗实证帧）**：双屏正打开 `得墨忒尔的祝福` 三选一菜单，页顶 `Overlay` 小行字清晰显示 `(星光-星光决策) 哇发光的冰霜球好漂亮，我摸摸看喵!` 与 `(墨渊-星光决策) 这是德墨忒尔的冰霜赐福，先拿来控场喵!`，稳贴顶边零遮挡标题/卡片/立绘；
    - **`t=70/74 s`（双风格实战同屏 + 旗舰主封面）**：左侧萌新星光贴脸平 A 轰出 `56` 冰霜伤害（左侧主攻祝福栏点亮），右侧向导墨渊中远距离铺出大法阵并横贯屏幕甩出白色冰霜特技射线掩护（左侧特技祝福栏点亮），双方名牌 **`墨渊`** / **`星光`** 与页顶小行字清晰锐利；
    - **`t=8/26/41/83 s`**：`三岔路口` / `备战区` / `厄瑞玻斯` 横幅与 `banner_hud`（`5 / 6` 次）全程一问一答、出生池 0 冲刺 0 绕圈、`hubPreRunBounces = 0 / 0`、进房 0 蜷曲 0 自转、`fallbackInteractsExecuted = 0 / 0`、零作弊（`god=OFF`）`27/30 & 27/30` 合火清房，结束后席位名已恢复 `Guest1` / `Guest2`，D040 `puppets=22, foreign=0, vg+0`，真实 `C:\Users\81946\Saved Games\Hades II`（13 文件）`equal = true`。

### 4.7 已知边界与后续方向
- 常驻录音流 `tools/player/voice_stream.py` 在本机无物理麦克风或静音环境下自动静默降级并在黑板保持 0 误触发，dBFS 过滤、切段与 WAV 回环由离线单测完整覆盖；后续接入真实队伍语音后可直接由 `voice_index.jsonl` 实时唤醒快慢双脑。
- 商店/釜购买决策已在慢脑 Prompt、黑板 `shopDecision` 字段、纯玩家运动执行器与 `tests/test_agent_player.py` 中完整建模并单测覆盖；实机录像聚焦「无作弊战斗清房 → 掉落物 `Use` → 慢脑看图祝福三选一 → 快脑领取」完整闭环。

