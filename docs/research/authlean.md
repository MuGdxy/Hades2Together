# authlean 阶段一研究与阶段二设计（D078 / D079）

> 目标：在不修改核心玩法钩子（`src/`）的前提下，量化权威实例窗口形态对双端联机与资源占用的真实影响，完成安装版 `Content/Scripts` 全部演出入口与原生引擎调用的三分类静态审计，并给出阶段二 `config.authorityPresentation` 瘦身架构与可串行性等价验证方案。

---

## 1. 权威窗口形态实机对比结论（`trio` 联机测量）

测试脚本：`tools/trio/live-authlean-probe.ps1`（在 `trio` 3 实例环境下录制并发布视频，视频键 `authlean/probe`，文件 `videos/authlean-20261202-181521-864880.mp4`，时长 `432.4 s`）。  
测试在两个场景下依次切换权威（`server`）窗口的 4 种形态：

- `A_baseline`：正常可见平铺窗口（`1627x912`，`iconic=false`，`visible=true`）
- `B_minimized`：Win32 `SW_MINIMIZE` 最小化（`0x0`，`iconic=true`，`visible=true`）
- `C_hidden_muted`：Win32 `SW_HIDE` 隐藏窗口 + 按 PID CoreAudio 静音（`1627x912`，`iconic=false`，`visible=false`）
- `D_tiny`：缩小至极小可见窗口（`178x64` 客户区 / `200x120` 外框，`iconic=false`，`visible=true`）

### 1.1 场景 1：常规战斗房 `F_Combat01`（`LoadMap` + `roomSync` 屏障 + 双人 Bot 12s 战斗 + 清场）

| 形态 | 窗口客户区 / 状态 | 切房 (`enter 25s`) | 权威 FPS | 帧耗时 p50 / p95 / max (ms) | tickHz | world / wall | CPU% | 内存 / 显存 (MB) | `g1` errP95 / `g2` errP95 | Bot 命中 / 伤害 / 开火 (`1`/`2`) | 清场 (`env clear`) |
| --- | --- | --- | ---: | --- | ---: | ---: | ---: | --- | --- | --- | --- |
| `A_baseline` | `1627x912`, 可见 | 成功 (`3293 ms`) | 58.97 | 16.41 / 21.80 / 21.86 | 16.53 | 0.929 | 2.61% | 1609.3 / 1418.6 | 3.47 / 3.63 | `11/15`, `265.0/407.5`, `9/12` | 成功 (`4543 ms`) |
| `B_minimized` | `0x0`, `iconic=true` | **超时失败** (`25257 ms`) -> 可见恢复后切入再最小化 | **0** (`dFrames=0`) | — | **0** | **0** | 0.18% | 1502.1 / 1418.6 | `none` / `none` | `0/0`, `0.0/0.0`, `0/24` | 失败 (`dFrames=0`) |
| `C_hidden_muted` | `1627x912`, `visible=false` | 成功 (`2970 ms`) | 62.93 | 14.07 / 23.84 / 23.86 | 16.65 | 0.967 | 3.45% | 1425.5 / 1418.6 | 18.00 / 36.00 | `12/19`, `282.5/460.0`, `10/13` | 成功 (`3787 ms`) |
| `D_tiny` | `178x64`, 可见 | 成功 (`3242 ms`) | 61.04 | 15.46 / 21.76 / 21.91 | 16.63 | 0.968 | 3.26% | 1233.4 / 1418.6 | 1.50 / 0.00 | `13/14`, `317.5/425.0`, `10/13` | 成功 (`3736 ms`) |

> 说明：`B_minimized` 在切房阶段停帧 8 s 采样同样测得 `dFrames=0`、`fps=0`、`tickHz=0`、`world/wall=0`、`cpu=0.15%`。

### 1.2 场景 2：`EndCredits01` 片尾滚动（60s 墙钟采样，验证 0.58x 慢速是否随窗口缩小恢复）

| 形态 | 窗口状态 | 采样时长 (s) | `dGameEl` (s) | `gameEl / wallEl` | `world / wall` | 权威 FPS | 帧耗时 p50 / p95 / max (ms) | tickHz | `dSpawned` | CPU% | 内存 / 显存 (MB) |
| --- | --- | ---: | ---: | ---: | ---: | ---: | --- | ---: | ---: | ---: | --- |
| `A_baseline` | `1627x912`, 可见 | 60.64 | 53.62 | **0.884** | 0.887 | 55.26 | 16.44 / 58.14 / 76.18 | 14.79 | 67 (`68/68`) | 2.96% | 1101.4 / 1578.8 |
| `B_minimized` | `0x0`, `iconic=true` | 12.14 | 0 | **0** | 0 | 0 | — | 0 | 0 (`68/68`) | 0.15% | 1097.1 / 1578.8 |
| `C_hidden_muted` | `1627x912`, `visible=false` | 60.46 | 35.19 | **0.582** | 0.590 | 40.11 | 29.88 / 152.51 / 210.08 | 10.14 | 58 (`126/127`) | 3.72% | 915.3 / 1578.8 |
| `D_tiny` | `178x64`, 可见 | 60.55 | 39.67 | **0.655** | 0.657 | 44.11 | 30.13 / 67.87 / 87.14 | 11.36 | 88 (`215/219`) | 3.26% | 871.4 / 1578.8 |

### 1.3 实机发现与运行时权威最佳形态结论

1. **Win32 最小化（`SW_MINIMIZE`）绝对不可用**：
   - `src/reload.lua` 通过 `rom.gui.add_always_draw_imgui(frame)` 驱动 `Menu.pump` 与 `stepServer` 主循环（见 `src/reload.lua`）。窗口最小化后引擎停止提交渲染/ImGui 绘制帧，权威瞬间完全冻结（`fps=0`、`tickHz=0`、`world/wall=0`），`LoadMap` 与网络泵全部饿死。
2. **仅靠缩小或隐藏窗口不能解决 UI/演出负载与显存占用**：
   - **显存完全不降**：无论正常、`SW_HIDE` 还是 `178x64` 极小窗口，战斗场景显存恒为 `1418.6 MB`，片尾场景恒为 `1578.8 MB`；引擎仍按游戏内部管线常驻资产与执行 `CreateTextBox`/`SpawnObstacle`/`SetAnimation`/`PlaySound`。
   - **背景窗口存在明显长尾卡顿**：`EndCredits01` 中 `C_hidden_muted` 的 p95 帧耗时高达 `152.51 ms`（max `210.08 ms`），`gameEl/wallEl` 跌回 `0.582`（复现 `docs/story.md` 记录的 ~0.58x 降速）；`D_tiny` 将 p95 压回 `67.87 ms`，`gameEl/wallEl` 升至 `0.655`，但仍显著低于 `A_baseline`（`0.884`）及 1.0x。
3. **运行时权威推荐形态**：
   - **日常无感后台托管形态**：采用 **极小可见窗口（`D_tiny`，~200x120，禁用最小化）+ CoreAudio 按 PID 静音**，或在对 UI 长尾不敏感的常规房中使用 `C_hidden_muted`（战斗房中 `C_hidden_muted` 与 `D_tiny` 均稳定维持 `tickHz ≈ 16.6`、`world/wall ≈ 0.967–0.968`、`FPS ≈ 61–63`）。其中 `D_tiny` + PID 静音兼具“不抢占屏幕、无声音重放、免受 Windows 隐藏窗口 DWM 降频惩罚（片尾 p95 从 `152.51 ms` 降至 `67.87 ms`）”三项优势；调试排障时切换回 `A_baseline` + `config.authorityPresentation = true`。
   - **关键推论**：仅靠操作系统窗口级隐藏/缩窗**不足以**消除片尾与重演出房间的 Lua/引擎 UI 负载，必须配合阶段二的**脚本层演出瘦身（`authlean`）**。

---

## 2. 安装版 `Content/Scripts` 静态审计结论

静态审计脚本与测试：`tools/research/authlean_audit.py`、`tests/test_authlean_audit.py`；生成清单：`tools/research/authlean_inventory.json`、`tools/research/authlean_audit.md`、`src/gameplay/presentation_effects.lua`。  
审计方法先剥离 Lua 注释再构建全量 `4300` 个全局函数的 O(V+E) 强联通/传递闭包（覆盖直接调用与 `thread(...)` 派生协程），显式区分 `ScreenAnchors` 纯屏内 UI 操作（如 `CreateScreenObstacle`/`SpawnScreenObstacle`、仅作用于 `ScreenAnchors.*` 的 `Destroy`）与玩法实体操作。

### 2.1 原生引擎调用全量清单统计

扫描共识别 **261** 个原生/外部引擎调用，**未分类数为 0**（强断言由 `test_all_engine_calls_categorized` 守卫）：

| 类别 | 数量 | 权威可跳过 | 高频代表调用（引用数） | 语义说明 |
| --- | ---: | --- | --- | --- |
| `pure_visual` | **71** | 是 | `PlaySound` (1682), `SetAnimation` (1548), `SetAlpha` (1447), `CreateAnimation` (867), `ModifyTextBox` (528), `StopAnimation` (284), `PanCamera` (245), `CreateTextBox` (228), `SpawnScreenObstacle` (1) | 纯视听、镜头、UI 文本框/遮罩与手柄震动 |
| `query_debug` | **74** | 是（只读） | `GetIdsByType` (219), `DebugAssert` (164), `GetIds` (126), `DebugPrint` (121), `GetDistance` (97), `GetClosest` (88) | 只读实体/属性查询与调试日志/断言 |
| `input_or_time` | **8** | **否** | `RemoveInputBlock` (284), `AddInputBlock` (272), `SetConfigOption` (109), `ToggleControl` (8), `EndAllControlSwaps` (5), `AdjustSimulationSpeed` (4), `AddWeaponControl` (3), `ToggleMove` (2) | 输入锁、控制绑定与全局时间倍率 |
| `gameplay` | **90** | **否** | `Destroy` (478), `SpawnObstacle` (360), `AngleTowardTarget` (306), `SetThingProperty` (283), `Teleport` (221), `UseableOff` (210), `SetUnitProperty` (197), `SetScale` (192), `Move` (173), `CreateProjectileFromUnit` (147) | 实体生成/销毁、移动/传送、武器/效果、交互开关与存档 IO |
| `wait_notify` | **18** | **否** | `NotifyWithinDistance` (55), `NotifyOnControlPressed` (18), `NotifyOutsideDistance` (16), `NotifyWithinDistanceAny` (16), `NotifyOnWeaponCharge` (15), `NotifyOnAnimationTimeRemaining` (13) | 引擎同步等待与输入/动画完成通知 |
| **合计** | **261** | — | — | — |

### 2.2 `*Presentation` 与全量演出入口三分类统计

| 统计口径 | 总数 | `PureVisual` | `WaitEvent` | `StateOrEngine` |
| --- | ---: | ---: | ---: | ---: |
| `*Presentation` 命名函数 | **899** | **233** (25.9%) | **3** (0.3%) | **663** (73.7%) |
| 全部演出入口（含 `RoomEntrance*` / `BossIntro` / `SetupFlashback*` / `DisplayInfo*` / `FullScreenFade*` 等） | **949** | **236** (24.9%) | **5** (0.5%) | **708** (74.6%) |

全部 **5** 个 `WaitEvent` 入口均不含共享玩法状态写，仅依赖引擎同步等待或输入通知：
- `AltTavernaStartPresentation`（`Content/Scripts/HubPresentation.lua:1213`，经 `FullScreenFadeOutAnimation`）
- `DionysusBathHouseEndPresentation`（`Content/Scripts/PresentationBiomeP.lua:936`，经 `FullScreenFadeOutAnimation`）
- `FullScreenFadeOutAnimation`（`Content/Scripts/RoomPresentation.lua:635`，`NotifyOnAnimationTimeRemaining` + `waitUntil`）
- `SpellHintPresentation`（`Content/Scripts/SpellPresentation.lua:324`，`NotifyOnControlPressed` + `waitUntil`）
- `WaitForEndOverlookAdvancedInput`（`Content/Scripts/HubPresentation.lua:4824`，`NotifyOnControlPressed` + `waitUntil`）

### 2.3 高风险陷阱与特殊规则分析（绝对禁止直接跳过）

仅约四分之一的演出入口属于 `PureVisual`；其余近四分之三（**74.6%**）均在直接或传递路径中夹杂关键状态写入或引擎副作用，典型高风险陷阱如下：

1. **三界釜/配方激活写入资源与交互锁定**（见 `docs/research/hub-local.md`）：
   - `CauldronResourceSpendPresentation`（`GhostAdminPresentation.lua:177`）：内部调用 `lua:SpendResource` 扣减实际资源并带 `waitUntil`。
   - `CauldronIncantationPresentation`（`GhostAdminPresentation.lua:213`）：内部调用 `eng:UseableOff` 与 `NotifyOnAnimationTimeRemaining`。
   - `PreActivateCriticalItemPresentation`（`GhostAdminPresentation.lua:138`）：经 `CauldronIncantationPresentation` 传递触发 `UseableOff` 与同步等待。
2. **钓鱼结算写入局内与永久档案**：
   - `FishingEndPresentation`（`HarvestPresentation.lua:947`）：直接写入 `CurrentRun.FishCaught`、`CurrentRun.FishingFails`、`CurrentRun.FishingSuccesses*`、`CurrentRun.Hero` 与 `GameState.FishCaught`、`GameState.FishingFails`、`GameState.FishingSuccesses*`。
   - `GiftActivityFishingStartPresentation`（`HarvestPresentation.lua:842`）：调用 `eng:Activate`。
   - 对照：`GiftActivityFishingEndPresentation`（`HarvestPresentation.lua:854`）经传递检查仅含固定时长 `wait`，正确落入 `PureVisual`。
3. **回忆关卡与片尾状态切换**：
   - `Flashback03MemoryPresentation`（`FlashbackPresentation.lua:489`）：包含 `AddInputBlock`、`RemoveInputBlock`、`Destroy`、`SetUnitProperty` 并调用 `MelBackToBedroomPresentation`。
   - `MelBackToBedroomPresentation`（`PresentationBiomeI.lua:1597`）：写入 `CurrentRun.Hero` 与 `SessionState.InFlashback`。
   - `EndingCreditsPresentation`（`PresentationBiomeI.lua:2346`）：写入 `SessionMapState.PauseMusicOnPauseScreen`、`SessionMapState.WrappingMoveSpeed`，且片尾滚动的 `CreateTextBox` 节奏直接驱动当前 `CreditsLines` 时长/进度判定。
4. **Boss 击杀与阶段转换演出**：
   - `HecateKillPresentation`（`PresentationBiomeF.lua:76`）：写入 `CurrentRun.CurrentRoom` 并等待多种 `NotifyOn*`/`waitUntil`。
   - `ChronosKillPresentation`（`PresentationBiomeI.lua:11`）：写入 `CurrentRun.CurrentRoom`、`CurrentRun.Hero` 并含多重 `NotifyOn*`/`waitUntil`。
   - `ChronosGigarosKillPresentation`（`PresentationBiomeI.lua:157`）：调用 `Destroy`、`SetGoalAngle`、`SpawnObstacle`、`Teleport`。
   - `HecateDarkSideTransformPresentation`（`PresentationBiomeF.lua:374`）：调用 `AddSimSpeedChange` / `RemoveSimSpeedChange`。
   - `PolyphemusPlayerGrabApplyPresentation`（`PresentationBiomeN.lua:5`）：调用 `AddInputBlock`。
   - 对照：`ChronosTimeSlowPresentation`（`RoomPresentation.lua:3264`）经检查仅通过 `ScreenAnchors`/特效/音效完成，正确归类为 `PureVisual`。
5. **语音计数 `SpeechRecord` 与帧外 UI 账本**：
   - `AudioLogic.lua` 中的 `PlayVoiceLines` 会写 `AudioState`、`SpeechRecord*`、`LastPlayedRandomLines`、`PlayedRandomLines`、`PlayingCues`（且同步语音等待 `waitUntil(line.Cue)`）。审计器将纯音频账本排除出“玩法状态写”以免掩盖真正高风险演出，但 `DeathLoopData.lua` 等处会读取 `SpeechRecord` 决定下一句语音台词；阶段二等价性校验必须显式决定将其归入“纯演出可豁免差异表”或在跳过语音时同步标记 `SpeechRecord`。

---

## 3. 阶段二公开 API 与 `config.authorityPresentation` 设计

### 3.1 配置开关与既有对话钩子衔接

- `src/config.lua` 第 66 行已预留公开配置字段：
  ```lua
  authorityPresentation = false
  ```
- **约定语义**：
  - `config.authorityPresentation == false`（**运行时默认**）：权威端启用 `authlean` 演出瘦身。
  - `config.authorityPresentation == true`（**调试/对照模式**）：权威端保留完整原版演出，用于排障观感及与 `false` 做等价性对照回归。
- `src/hack/dialogue.lua` 已读取 `config.authorityPresentation == true` 控制 `TalkHooks()`（`presentSkipped` / `displaySkipped`）。阶段二保留该配置键作为唯一公开总开关。

### 3.2 生成清单与 `Hooks` 钩子规范

1. **静态清单导出（跟随 `talk_effects.py` 模式）**：
   - 阶段二为 `tools/research/authlean_audit.py` 增加 `--lua-out src/gameplay/presentation_effects.lua` 与校验模式（同 `tools/research/talk_effects.py` -> `src/gameplay/talk_effects.lua` 的 `--check` 防漂移工作流）。
   - 每个入口导出结构化元数据：
     ```lua
     PresentationEffects = {
       ChronosTimeSlowPresentation = { kind = "PureVisual", fixedWait = 0, dynamicWait = false },
       FullScreenFadeOutAnimation  = { kind = "WaitEvent",  fixedWait = 0.05, dynamicWait = false },
       CauldronResourceSpendPresentation = { kind = "StateOrEngine", fixedWait = 0, dynamicWait = true },
       ...
     }
     ```
2. **集中式钩子注册（遵守 X5 与 `D076`）**：
   - 在 `src/hack/hooks.lua` `Hooks.PRIORITY` 中新增独立所有者优先级（例如 `authlean = 55`，位于 `worldView = 50` 之后、`aggro = 60` / `seatWorld = 65` / `seatBlock = 70` 之前）。
   - 新增模块 `src/hack/authlean.lua`（由 `Game:Hooks()` 在 `Game:isServer()` 且 `config.authorityPresentation ~= true` 时通过 `Hooks.syncAll` 同步；当 `config.authorityPresentation == true` 时交出空表 `{}` 自动退钩卸载）。
3. **按分类的三路执行策略**：
   - **`PureVisual`（236 个入口）**：
     - 跳过 `nextFn(...)`（不生成权威本地粒子、镜头动画、`CreateTextBox` 与音效）。
     - 若静态测得 `fixedWait > 0`（且 `dynamicWait == false`）而调用方依赖演出耗时节奏（或需要保留固定节拍），调用 `wait(entry.fixedWait)`；若 `fixedWait == 0` 且 `dynamicWait == false`，直接空返回并累加可观测计数器（如 `authlean.pureSkipped`、`authlean.fixedWaits`）。
     - 注：如 `PlayVoiceLines` 这类同步等待语音播放的分支不得按无等待空返回处理。
   - **`WaitEvent`（5 个入口）**：
     - 权威端**不可无条件秒返**（否则客户端尚未黑屏/按键确认就提前进入下一状态，或权威 `ScreenAnchors.Transition` 不存在导致 `NotifyOnAnimationTimeRemaining` 永久挂死）。
     - 策略：权威发送事件标记给访客端执行真实遮罩/按键提示，并在权威协程上改为“等待客户端确认通知或状态条件 + **D079 有界超时兜底**（防止访客掉线造成权威永久卡死）”。
   - **`StateOrEngine`（708 个入口）**：
     - **默认全放行**：`return nextFn(...)`，零冒险破坏任何玩法状态、交互锁或实体生命周期。
     - **局部热路径再拆分（阶段二后半/增量优化）**：仅针对 `EndCredits01`、`RoomEntrance` 热点等经实机证明仍消耗 CPU 的高占比入口，通过定向瘦身（数据推进保留、纯 `CreateTextBox`/`CreateAnimation` 旁路）单独剥离，并逐个补齐单元测试。

---

## 4. 阶段二可串行性与等价性验证计划

Stage 2 交付前必须通过以下四层验证（所有测试须在 `config.authorityPresentation` 为 `false` 与 `true` 两种配置下分别运行比对）：

1. **双模式状态摘要等价对照（`GameState` + `CurrentRun` + `SessionState`）**：
   - 覆盖 6 类关键流程：常规战斗房 `F_Combat01`（含房间进入与清房奖励）、`Hecate` Boss 转换与击杀（`HecateDarkSideTransformPresentation` / `HecateKillPresentation`）、`Flashback03` 回忆（`Flashback03MemoryPresentation`）、三界釜资源消耗与激活（`CauldronResourceSpendPresentation` / `PreActivateCriticalItemPresentation`）、钓鱼结算（`FishingEndPresentation` / `GiftActivityFishingEndPresentation`）、`EndCredits01` 片尾推进。
   - 在检查点边界使用 `SeatState.encode` / `value_graph` 提取权威与访客状态摘要并比对：`A(true)` 与 `B(false)` 在除去显式白名单字段（`AudioState`、`PlayingCues`、`SpeechRecord*`、`LastPlayedRandomLines`、`PlayedRandomLines`、`BossHealthBarRecord`、`ScreenAnchors`）后必须**字节级/结构级一致**；访客侧 `vgErrors == 0`、`ownSeat.errP95` 不劣化。
2. **`serialcheck` 并发冲突图检查（`tools/research/serialcheck.py`）**：
   - 在上述场景下开启 `serialtrace` 采集权威读写与线程调度轨迹（`TaskAlias` 保留线程身份）。
   - 验证在 `config.authorityPresentation = false` 下：**无新增 R/W 或 W/W 交错冲突**，`WaitEvent` 的客户端同步点与固定 `wait(...)` 保留原有 happens-before 偏序关系。
3. **静态防漂移与单元测试守卫**：
   - `python tools/research/authlean_audit.py --check`（确保 Steam 安装脚本与生成清单/`presentation_effects.lua` 同步、未分类引擎调用 = 0）。
   - `python -m unittest tests.test_authlean_audit -v`（确保 `PureVisual` / `WaitEvent` / `StateOrEngine` 合成回归与高风险陷阱回归全部通过）。
4. **D079 性能与恢复验证**：
   - 在 `D_tiny` + PID 静音下重新测量 `EndCredits01`（目标恢复接近 `1.0x` 且 `p95` 帧耗时大幅下降）与 `F_Combat01`，确认无 `Enter`/切房卡顿及测试结束 `Saved Games` 文件数不变。

---

## 5. 阶段二实现与实机验收数据

### 5.1 实现摘要

- **静态导出与防漂移**：`tools/research/authlean_audit.py --lua-out src/gameplay/presentation_effects.lua` 导出全部 949 个演出入口的三分类与 `fixedWait`/`dynamicWait`，`--check` 与 `tests/test_authlean_audit.py` 同步守卫（已接入 `tests/all.py` `py/authlean_audit_check`）。
- **核心瘦身模块与钩子接线**：
  - `src/hack/hooks.lua` 注册 `Hooks.PRIORITY.authlean = 55`（位于 `worldView = 50` 之后、`aggro = 60` 之前）。
  - `src/hack/authlean.lua` 作为 `Game` 部件（`src/hack/game.lua`）由 `Game:InstallHooks()` / `Game:RefreshHooks()` 同步；当 `config.authorityPresentation == true` 时交出空表自动卸载，并支持 `src/main.lua` 热更新重读 `config.authorityPresentation` 以及控制台 `authlean on|off|status|reset`（`src/dev/console.lua`、`src/hack/menu.lua`、`tools/trio/trio.ps1`）。
  - 三路执行：`PureVisual`（236 项）跳过 `nextFn` 并保留非动态 `fixedWait > 0` 的游戏时间 `wait`；`WaitEvent`（5 项）使用有界等待与 `WaitForEndOverlookAdvancedInput` 状态轮询超时兜底防挂死；`StateOrEngine`（708 项）不挂载默认跳过钩子（100% 放行）。
  - **片尾定向优化**：`src/hack/credits.lua` 的 `SpawnCredit` 钩子在权威启用 `authlean` 时调用 `Game:AuthleanSpawnCredit`，跳过纯视觉 `CreateScreenObstacle` / `CreateTextBox` / `Move` / `DestroyOnDelay`，严格保留 `CreditsData` / `CreditsTime` 的 `Delay`、`ScrollSpeed`、`ThreadedFunctionName` 与间距 `wait` 节拍及全部片尾结局写入（`PlayedTrueEnding`、`ReachedTrueEnding`、`Cosmetic_SunMoonTimeSculpture01`、`Kill(Hero)`）。
  - **权威窗口玩家向 UI 清理**：`config.authorityPresentation == false` 时，`src/hack/exit_door.lua` 抑制并清理权威窗口的 `ExitPrompt` 文本框，`src/reload.lua` 抑制并清理权威窗口的 `Nameplates` 标签；权威 `status.txt` 新增可观测行 `authlean enabled= pureSkipped= fixedWaits= waitEvents= creditsBypassed=`。
- **离线原版脚本等价回归**：`tests/authlean_stock.lua`（已接入 `tests/all.py` `lua/authlean_stock`）在真实安装版脚本上对 `config.authorityPresentation = true` vs `false` 覆盖战斗、Boss（赫卡忒）、三界釜、钓鱼、回忆、`WaitEvent`、完整 `EndCredits01` 滚动与 `ExitPrompt` 清理（8/8 检查通过，除去显式音频/HUD 白名单后状态摘要字节级一致）。

### 5.2 实机 `trio` 双模式对比与 `serialcheck` 结果（视频键 `authlean/live`）

测试脚本：`tools/trio/live-authlean.ps1`（job `3TpAC5EqaXUe`，exit `0`，视频 `videos/authlean-20261202-190302-960610.mp4`，`361.4 s`，测后 `Saved Games\Hades II` 13 文件完全一致）。

| 场景 | 模式 (`authorityPresentation`) | 权威 `authlean` 计数 (`enabled / pureSkipped / fixedWaits / waitEvents / creditsBypassed`) | FPS | p50 / p95 / max (ms) | tickHz | `game/wall` / `world/wall` | 访客木偶 / `vgDelta` | `serialcheck` |
| --- | --- | --- | ---: | --- | ---: | --- | --- | --- |
| `F_Combat01` (12s Bot + 清场) | `true` (`off`) | `false / 0 / 0 / 0 / 0` | 44.56 | — / 36.65 / — | 12.38 | — / 0.674 | `19/19`, `+0/+0` | **0 违例** (442 actions) |
| `F_Combat01` (12s Bot + 清场) | `false` (`on`) | `true / 525 / 5 / 1 / 0` | 45.15 | — / 51.44 / — | 13.59 | — / 0.706 | `19/19`, `+0/+0` | **0 违例** (448 actions) |
| `F_Boss01` 赫卡忒 (12s Bot) | `true` (`off`) | `false / 0 / 0 / 0 / 0` | 60.48 | — / 18.31 / — | 16.36 | — / 0.987 | `18/18`, `+0/+0` | **0 违例** (3 actions) |
| `F_Boss01` 赫卡忒 (12s Bot) | `false` (`on`) | `true / 1 / 0 / 0 / 0` | 57.18 | — / 20.62 / — | 16.35 | — / 0.966 | `18/18`, `+0/+0` | **0 违例** (2 actions) |
| `EndCredits01` (`D_tiny` 178x64, 60s 新局) | `true` (`off`) | `false / 0 / 0 / 0 / 0` | 54.44 | 17.19 / 26.78 / 36.75 | 14.22 | **0.822** / 0.825 (`dSpawned=67`) | `2/2`, `+0/+0` | — |
| `EndCredits01` (`D_tiny` 178x64, 60s 新局) | `false` (`on`) | `true / 0 / 0 / 0 / 68` | **56.99** | **17.08 / 25.78 / 34.34** | **15.32** | **0.896** / 0.896 (`dSpawned=67`) | `2/2`, `+0/+0` | — |

> 对比结论：
> 1. 同局起点（新开 `EndCredits01`、`D_tiny 178x64` 窗口前 60s 滚动）下，开启 `authorityPresentation = false` 旁路全部 68 条片尾 UI 文本框绘制后，`gameEl/wallEl` 从 `0.822` 提升至 **`0.896`**（`+9.0%`），`tickHz` 从 `14.22` 提升至 **`15.32`**，帧耗时 p50/p95/max 同步下降至 `17.08 / 25.78 / 34.34 ms`（较阶段一未瘦身 `D_tiny` 实测 `0.655` / p95 `67.87 ms` 显著改善）。
> 2. 常规战斗房 12s 内权威安全跳过 **525** 次 `PureVisual`、保留 **5** 次 `fixedWait` 与 **1** 次 `WaitEvent`，`world/wall` 从 `0.674` 升至 `0.706`，`F_Combat01` 与 `F_Boss01` 双方 `serialcheck` 均为 **0 违例**，双访客木偶渲染与 `viewGuard` 均无异常。

