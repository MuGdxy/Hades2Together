# src 审计 A：权威端、玩法、十字路口、开发工具（purgeA）

基底：`h2t-development` a8dd5ea。本文只看代码、给方案，未改 `src/`。依据只认 R1–R7 与 D022–D058（D050），旧代码与旧测试不作依据。原版行号来自本机 Steam 版 `Content/Scripts`。

**范围**：`src/hack/` 中的 game、hub_*、stock_*、crossroads_*（含 `crossroads_checkpoint.lua`）、scene、primary_down、world_night、guest_input、host_input、guest_boon、guest_splash、guest_transition、seat_scope、seat_context、world_view、aim、menu、engine；`src/authority/**`、`src/gameplay/**`、`src/dev/**`。
我假定 B 负责 `src/client/**`、`src/protocol/**`、`src/net/**`、`guest_gate.lua`、`puppet.lua`、`nameplates.lua`，以及入口文件 `main.lua`、`reload.lua`、`ready.lua`、`config.lua`。跨这条边界的问题都标了“与 B 交界”。

**复现**：`tools/research/repro/guest_lethal_seatctx.lua`，不是登记的测试，见第 4 节 F1。

---

## 1. 总表

方案只取四种：保留、重写、删除、合并。阶段名沿用 lead 的划分：P2–P7、perseat（每席资源与个人进度）、dialog、authweb、scale、test（迁到测试包，D029）。“功能级”表示删除的是用户可见的功能，已单列在第 6 节，等用户过目。

| 模块 | 行数 | 对应要求 | 问题数 | 方案 | 阶段 |
| --- | ---: | --- | ---: | --- | --- |
| `hack/game.lua` | 2076 | R1–R6 胶水；D022/D036/D039/D047 接线 | 16 | 拆分成约 10 个模块；删掉其中约 900 行（第 5 节） | 拆分在 P3 前做，其余随各阶段 |
| `hack/seat_context.lua` | 590 | D047 P1、D049 | 4 | 保留，补守卫 | P2/P3 |
| `hack/seat_scope.lua` | 82 | 无（D046 症状补丁） | 1 | 删除 | P6 |
| `hack/guest_splash.lua` | 82 | 无（症状补丁） | 2 | 删除 | P6 |
| `hack/guest_boon.lua` | 238 | R3（每人独立奖励），实现方式不对 | 4 | 删除，改为在该席上下文里调原版 | P5/P6 |
| `hack/stock_boon.lua` | 559 | R3、D037 | 6 | 合并缩减到 reward 模块 | P2/P5/P6 |
| `hack/stock_reward.lua` | 312 | D037（奖励 CLI） | 4 | 保留接口，重写内部 | P5 |
| `gameplay/boon.lua` | 99 | R3（每席一份的回执） | 1 | 合并进 reward 模块 | P5 |
| `hack/primary_down.lua` | 427 | D026（首席部分）、D047 第 2 条 | 8 | 重写成对称的“席位倒地”；删掉战役与代用残留 | P3/P5，test |
| `hack/guest_transition.lua` | 36 | D026（访客部分） | 2 | 重写：席位英雄随 run 保留 | P2 |
| `hack/guest_input.lua` | 243 | R2、D022、D004 | 4 | 合并成统一的每席输入 | P7 |
| `hack/host_input.lua` | 164 | R2、D048 | 3 | 合并成统一的每席输入 | P7 |
| `hack/aim.lua` | 151 | D044 | 1 | 保留（与 aimfix 交界） | — |
| `hack/world_view.lua` | 711 | D041、R1 | 4 | 保留，换席位访问器（与 B 交界） | P3 |
| `authority/room_sync.lua` | 157 | D036 | 0 | 保留 | — |
| `authority/exit_vote.lua` | 206 | D039 | 0 | 保留 | — |
| `authority/server.lua` | 455 | R2、D022、D039 | 5 | 保留 live 路径；删掉 listen/observe 两条旧路径与十字路口消息 | 现在（与 B 交界） |
| `authority/loop.lua` | 48 | 无（只有测试在用） | 1 | 删除 | 现在 |
| `gameplay/party.lua` | 56 | 无 | 1 | 删除 | 现在 |
| `hack/engine.lua` | 35 | 无（接口是空壳） | 1 | 删除 | 现在 |
| `hack/hub_room.lua` | 78 | 十字路口的房间识别（R1） | 2 | 合并进房间追踪模块 | 拆分 |
| `hack/world_night.lua` | 39 | 只服务 D026 测试读回 | 1 | 删除，迁到测试 | test |
| `hack/hub_wallet.lua` | 222 | D057/D058 方向对，实现与设计冲突 | 4 | 删除；由 perseat 的指针交换取代（功能级） | perseat |
| `hack/hub_wallet_gift.lua` | 290 | 无（Dora 特例，D057 第 3 条明令删除） | 4 | 删除（功能级） | 现在 |
| `hack/hub_garden.lua` | 527 | 无明确要求（需用户定） | 6 | 删除（功能级） | perseat |
| `hack/stock_quest.lua` | 678 | 无明确要求（需用户定） | 6 | 删除（功能级） | perseat |
| `hack/crossroads_profile.lua` | 277 | 与 D058 第 4 条冲突 | 5 | 删除（功能级） | perseat |
| `hack/crossroads_state.lua` | 237 | 同上 | 3 | 删除（功能级） | perseat |
| `hack/crossroads_checkpoint.lua` | 78 | 同上 | 1 | 删除 | perseat |
| `hack/scene.lua` | 491 | D024/D035（测试前态） | 3 | 删除，迁到测试包 | test |
| `hack/menu.lua` | 184 | D024（控制队列） | 3 | 保留，删掉十字路口分支；以后并入 authweb | authweb |
| `dev/console.lua` | 226 | D024/D037（CLI） | 3 | 保留，清理 | authweb |
| `dev/bridge.lua` | 90 | D024 | 1 | 保留到 authweb 落地 | authweb |
| `dev/hub_rewards.lua` | 146 | 无（十字路口测试读回） | 3 | 删除 | 现在 |
| `dev/inputs.lua` | 67 | 无（旧的脚本移动回放） | 1 | 删除（功能级） | 现在 |
| `dev/observer_status.lua` | 112 | 无（旧的只读观察者，被 snap2/watch 取代） | 1 | 删除（功能级，与 B 交界） | 现在 |

合计 10469 行。可以直接删除、或迁出发行包的约 4300 行，其中十字路口约 2650 行，测试专用约 1100 行，旧路径约 550 行。P6 还会再删约 1000 行。

---

## 2. 跨模块问题（多个模块共有的根因）

### X1　结构性的席 1 特例：在专用服务器上，`hostSeat` 被默认成 1

- `hack/game.lua:44`：`local Game = { hostSeat = 1 }`。`Game.new(session, hostSeat)`（`:100-106`）在 `serve` 角色下收到的 `hostSeat` 是 `nil`（`reload.lua:280-291`，只有 `serve+play` 才会调 `Session.join` 拿到席号）。实例上没有这个键，于是经元表取到 `Game.hostSeat = 1`。
- 结果：专用服务器上，席 1 仍然是“静止值的那个英雄”（`CurrentRun.Hero`）。它走原版首席采样器（`HostInput`），奖励走原版物件，倒地走 `primary_down`。`seat_context.refresh(…, hostSeat=1, …)` 也把席 1 当成本窗口的席位。trio 报告的 5 项（`docs/trio.md:136-140`）都源于这一点。
- 与 D049 冲突：专用服务器不坐人，没有“房主”；没有主语的上下文应当取代表席位。
- 用到 `hostSeat` 的地方（本审计范围）：
  - `game.lua`：`BindHero` 146、`BoundGuestUnit` 156、`ReadHeroes` 523–525、`ClaimBoon` 457、`InputOwner` 849、`PushInput` 795、`ExitVoteCommand` 1437、`InterceptDoorUse` 1467、`DrawExitPrompt` 1397、`BodyReport` 1687；
  - `stock_boon.lua` 119/135/186/324/327–333/527；
  - `stock_reward.lua` 37/130/196/236；
  - `stock_quest.lua` 430；
  - `hub_wallet.lua` 171/321；
  - `world_view.lua` 536/652；
  - `primary_down.lua` 42/52/117（经 `Guest.seats` 排除席 1）；
  - `guest_input.lua` 43。
- 方案：P3 引入两个显式访问器，`Game:SeatHero(seat)` 与 `Game:WindowSeat()`。后者在 `serve` 下返回 nil。所有 `hostSeat` 分支改为对称写法：席 1 和其他席走同一条路径，静止值换成代表席位（`docs/seat-context.md` 第 2 节“静止值”已经预告）。前提是 P2 让每一席都有完整的原版英雄表。

### X2　发行包里有测试专用代码（D029）

`thunderstore.toml` 的 `[[build.copy]] source = "./src"` 会把整棵 `src/` 打进发行包。以下只服务测试或旧场景：

| 代码 | 证据 |
| --- | --- |
| `scene.lua`（全部） | `:41` 要求 `config.stageName == "F_Combat01"` 且存档关闭 |
| `Game:KillAll` 系列 | `game.lua:595-768`（`env kill-all`，D035 前态工具） |
| `Game:Enter` 系列 | `game.lua:109, 1494-1591`（只认 `F_Test`、`F_Combat01`，要求无 GameState） |
| 脚本移动回放 | `game.lua:1593-1617`、`:1634-1675`，`dev/inputs.lua`，`menu.lua:126-130, 160-173` |
| 战役扩展点 | `game.lua:2052-2074`，`primary_down.lua:198-219, 263-317`（`campaignUseTargets`，extract 留下的残余），`game.lua:830-834`（`StagePrimaryDown`） |
| 十字路口的 stage 分支 | `stock_quest.lua:413-416`（`stageName == "QuestUnlockMoros"/"Hub_Main"`），`hub_garden.lua:287-294`（名单必须是 `PlayerA..D`）、`:303-313`、`:331-332`（`Hades2TogetherGardenFixture`），`dev/hub_rewards.lua:122-144` |
| 私有十字路口启动器 | `crossroads_profile.lua:19-41`（`H2T_PRIVATE_*` 环境变量） |
| 只读观察者 | `authority/server.lua:44-52`，`dev/observer_status.lua`，`game.lua:533-538`（`seats = { 2 }`） |
| 旧的 engine/loop 接口 | `authority/server.lua:35-42, 256-266`，`authority/loop.lua`，`gameplay/party.lua`，`hack/engine.lua`，`game.lua:131-135, 2046-2050` |

方案：
- 前态工具（`scene`、`KillAll`、`Enter`）迁到 `tools/dual/authority-probe.lua`（已有探针注入机制），或由 `prepare-stage.ps1` 打包的测试模块。trio 的 `reload` 要同时装上这个测试模块，否则 `env clear` 会失效，这点要告诉 trio。
- 其余直接删除。

### X3　把“存档关闭”写进了产品逻辑

- `game.lua:853-854`：`InputOwner` 只在 `AllowSaveLoad == false` 时才返回所有者。没有所有者，首席采样器不会绑定（`host_input.lua:332`），访客席也绑不上（`guest_input.lua:91`）。
- 也就是说，在正常开着存档的游戏里，这个发行模组任何席位都接不进输入。
- `hub_garden.lua:283-285`、`stock_quest.lua:413-416`、`scene.lua:42`、`crossroads_profile.lua:45` 也做同样的判断。
- 来历：D001“测试使用临时无存档写入的房间”。
- 与 D058 第 4 条冲突：个人进度要跨会话存在房主世界里，所以产品必须能存档。
- 方案：权威端的存档改为 C 类守卫（`seat_context.onSave` 已有雏形），由 perseat 设计“首席字段还原后再存，其他席写入 H2T 命名空间”。存档关闭只作为测试配置，不再作为接入输入的条件。何时放开要用户定（第 8 节 Q4）。

### X4　访客英雄每进一房重建一次（与 P2 交界）

- 每次 `MapLoads` 变化，`guest_input.lua:107-133` 都会退役该席状态。`game.lua:984-1017 EnsureGuestActor` 再用 `CreateNewHero` 新建一张表，只把 `Health`/`MaxHealth`（`guest_transition.lua:175-184`）和已授予的祝福拷回去，拷祝福用 `stock_boon.lua:409-423 restoreGuest`，经 `rawset` 写入。
- 原版的首席英雄表随 run 保留，每房由 `SetupHeroObject` 重新附着。访客的其余每英雄状态每房都会丢失，例如法力、`LastStands`、各特质的运行期字段、`Frozen` 之类的标志。另外有一整套“保有表”逻辑（`stock_boon.lua:341-380 runHoldings`、`game.lua:1001-1009`）只是为了弥补重建。
- 方案：P2 改为“席位英雄表随 run 保存（按席位身份索引），每房只做原版 `SetupHeroObject` 附着到新的原生单位”。之后 `guest_transition.lua` 和 `runHoldings`/`restoreGuest` 一起删除。

### X5　原版全局函数上的包装层层叠加（脆弱写法）

权威端安装的包装，本审计范围内：

| 原版全局 | 包装者 |
| --- | --- |
| `Damage` | `primary_down`（`game.lua:1760-1777`）、`seat_context`（`seat_context.lua:334`）、`world_view`（`world_view.lua:333`），共三层，顺序由安装顺序决定 |
| `Kill`、`KillHero`、`Heal`、`GetTargetId` | `primary_down` |
| `resume`、`RequestSave`、`UpdateHealthUI`/`UpdateManaMeterUI`/`UpdateLifePips` | `seat_context` |
| `StartRoom`、`SetupPreActivatedEnemies` | 进房屏障（`game.lua:1186-1197`） |
| `AttemptUseDoor` | 跨图投票 |
| `CalculateDamageMultipliers` | `seat_scope` |
| `CheckOnDamagedPowers` | `guest_splash` |
| `AddTraitData` | `stock_boon` |
| `SpawnRoomReward` | 奖励观察 |
| `SetupHeroObject` | `hub_room` |
| `HasResource`、`SpendResources`、`PlayTextLines` | Dora 送礼 |
| `GardenPlantSeed`、`SpendResource`、`UseGardenPlot`、`RandomSynchronize`、`GardenGiveBonusSeed`、`AddResource` | 花园 |
| `CashOutQuest`、`AddResource`、`CallFunctionName`、`QuestCashedOutPresentation`、`OnScreenOpened` | 任务 |
| `SetAnimation` 等 8 个 | `world_view` |

问题：
- 除 `world_view` 外都无法卸载。
- 十字路口的 13 个包装在每个权威会话里都会安装，包括没有人进十字路口的战斗会话（`game.lua:1984-1988`）。于是每一次 `AddResource`、`CallFunctionName`（所有交互的 `OnUsed` 都经过它）、`PlayTextLines` 都要过 H2T 的判断。
- `PlayTextLines` 已经被 Dora 特例包装，以后 dialog 任务（D056）还要在同一个函数上做“对话作为状态”。
- 方案：
  - 删除十字路口模块后，自然少掉 13 个包装。
  - 余下的统一由一个安装器登记：名字、层次顺序、可卸载、读回包装链。三层 `Damage` 的顺序写成不变量（例如 `seat_context` 必须在最外层，见 F1）。

### X6　为兼容旧插件或旧 DLL 保留的代码（D050：不为兼容旧代码保留行为）

- `guest_input.lua`：`:14-17`（旧的两席插件 `game.guestInput` 迁移）、`:22-38`（没有 `h2t_guest_capacity` 的旧 DLL 只支持席 2，参数个数不同）、`:112-116`；
- `host_input.lua:271-276`（旧绑定把 `MapLoads` 当令牌）；
- `game.lua:533-538`（旧观察者 DLL 只发布席 2）；
- `menu.lua:126-130`（旧的回放脚本）；
- `stock_boon.lua:79-80`、`gameplay/boon.lua:125-126`（旧插件的单席回执）。

方案：随所在模块的重写或删除一并去掉。加载器 v0.0.2 已经是唯一支持的版本。

### X7　用 `NotifyResultsTable` 模拟按键来导航菜单（D037）

D037 要求 CLI 直接调用菜单按钮调用的那个函数，不模拟按键导航菜单。以下几处属于导航：

- `primary_down.lua:398-425 Down.choose`：用输入帧的 `moveY` 移动光标（`TeleportCursor`），再模拟确认；
- `stock_quest.lua:491-507, 538-618`：打开命运之书（`UseQuestLog`），翻页（`ScrollOffset`），模拟按下兑换按钮，最后模拟按下关闭按钮；
- `hub_garden.lua:365-384`：打开背包界面后模拟按下种子按钮。

祝福菜单的 `stock_boon.lua:211-216 pressButton` 让原版 `HandleScreenInput` 调用按钮的 `OnPressedFunctionName`，与 loot 任务的做法相同，可以接受。前三处随所在模块删除。

---

## 3. 逐模块说明

格式：要求 / 问题（文件:行 + 证据） / 方案。

### 3.1 `hack/game.lua`（2076 行）

**要求**：没有单一要求，它是把 R1–R6 各机制接到原版的胶水。拆分方案见第 5 节。

**问题**：
1. **席 1 结构特例**：见 X1。`:44`、`:100-106`。
2. **存档关闭写进产品**：见 X3。`:853-854`。
3. **访客英雄每房重建**：见 X4。`:984-1017`。用 `CreateNewHero` 建表，再手工写 `ObjectId`、`Health`、`MaxHealth`，没有走原版 `SetupHeroObject`，属于“绕过原版函数手工补字段”。P2 正在改。
4. **测试专用代码**（D029），见 X2：
   - `KillAll` 系列 `:595-768`；
   - `Enter` 系列 `:109, 1494-1591`；
   - 回放 `:1593-1676`；
   - `StagePrimaryDown` `:830-834`；
   - 战役扩展点 `:2052-2074`；
   - `RunStageHubAction`/`HubRewardLines` `:1523-1540`。
5. **死代码**：
   - `Engine.methods` 的 `later()` 空壳 `:131-135, 2046-2050`：`RunAsHero`、`SetCamera`、`SetAggroTargets`、`ApplySnapshot`、`SuppressLocalSim`、`Call`、`PullEvents` 都只会报 `not implemented`；
   - 加载期断言 `:33-42` 与 `ready.lua:10-41` 重复。
6. **十字路口接线**：`:57-98, 1471-1473, 1779-1799, 1984-1988`，随十字路口模块删除。
7. **两套补丁仍在接线**：`seat_scope` 在 `:1868-1902`，`guest_splash` 在 `:2002-2021`，P6 删除。
8. **访客的 `Use` 只在首席倒地时可用**：`:805-826`。访客的原生通道拒绝 `Use`（`guest_input.lua:226` `frame.buttons > 3`）。只有首席倒地时，访客按 `Use` 才会走 `PrimaryDown.choose/use`。按 D049，所有席位都应经原版 `OnUsed`（主语为 `UserTable`）交互。归 P5/P7。
9. **以静止值识别首席的地方**（`docs/seat-context.md` 第 8 节已列出）：`HeroId` `:137-143`、`ReadHeroes` `:524`、`InputOwner` `:846`、`OnMap` `:1825`、`LoadedRoom` `:270-271`、`ApplyOwnHud` `:1056`。归 P3。
10. **全局状态**：`hubRoomObservation` 是 ENVY 的全局（`main.lua:31-32`），在 `:268, 1739, 1755, 1863` 读取。设计上是“入口钩子与 Game 共享”，但它是隐式的全局耦合，拆分时改为显式参数。
11. **`ReadHeroes` 里有无会话的旧观察者分支**：`:532-538, 547-553`，删除。
12. **访客视图的方法放在权威的 Game 上**：`UpdateLocalPad`、`PadRoomReady`、`LocalHeroLocation`、`LocalHeroFacing`、`ApplyOwnHud`、`SubmitLocalPad`（`:1019-1078`）。`ApplyOwnHud` 直接写本地英雄的 `Health`/`Mana`，属于 D040 的访客侧显示。应迁到 `client/`（与 B 交界）。
13. **`BodyReport`**（`:1686-1727`）是开发状态，迁到 dev 状态模块。
14. **吞掉错误**：
    - `CarryExitVote` `:1346` 用 `g.thread(original, door, {})` 执行原版过门，原版报错只体现在原版 `resume` 的断言里，投票状态已记为 `executed true`（`:1347`）；
    - `Step` `:1622-1625` 只在错误信息变化时打一次日志。
    属于低风险，改为在 thread 内记录完成或失败。
15. **进房屏障在协程内每 1 ms 轮询一次**（`:1173` `g.wait(0.001)`）。这是在原版协程里按状态等待，不是固定等待，可以接受。已知问题：`roomSyncArmed`（`:1187`）在 `RestoreUnlockRoomExits` 路径上不会被清掉。无害，因为下一次 `StartRoom` 会覆盖。
16. **`ExitVoteCommand` 在权威 CLI 上拒绝非 `hostSeat` 的席位**（`:1437-1439`）：在专用服务器上，席 1 能从服务器 CLI 投票，席 2 只能从访客 CLI 投票，又是一个席 1 特例（X1）。

**方案**：拆分（第 5 节）。

### 3.2 `hack/seat_context.lua`（590 行）

**要求**：D047 P1、D049。

**问题**：
1. **F1（已复现，严重）**：模式为 `on` 时，访客受到致死伤害会让整局结束，见第 4 节。`seat_context` 本身没有错，问题在于 `Kill`/`KillHero` 这两个 C 类入口没有守卫，而 `primary_down` 以静止值语义判断“首席”。
2. **手工复刻原版每房初始化**：`:416-433` 的 `ROOM_RESET`/`ROOM_CLEAR` 手工复刻了 `SetupHeroObject` 的每房字段（`RoomLogic.lua:1686-1709`）。原版改字段时会漏。P2 改为在该席上下文里调用原版 `SetupHeroObject`（只跳过引擎附着部分）。
3. **专用服务器上 `hostSeat` 为 1**：见 X1。`onView`（`:264-272`）在专用服务器上把 HUD 守卫成席 1。按 D049，服务器窗口应当没有本窗口席位，镜头和 HUD 属于 D047 第 4 条（P5）。
4. **`Damage` 三层包装的顺序不确定**：见 X5。当前的安装顺序是 `primary_down` 先装（`Game:Install` → `InstallPrimaryDown`），`seat_context` 在模式 `on` 时才包在外层，`world_view` 在第一次快照时包在最外层。热加载后顺序可能不同，应写成不变量并读回。

**方案**：保留。
- P2：做完原版 `SetupHeroObject`；
- P3：给 `Kill`/`KillHero`/`StartNewRun`/`LeaveRoom` 等加 C 类守卫，访客倒地的语义按 D026；
- P3：静止值换成代表席位。

### 3.3 `hack/seat_scope.lua`（82 行）与 `hack/guest_splash.lua`（82 行）

**要求**：无，是 D046 点名的症状补丁。

**问题**：
- 两者都与席位上下文重复，开关打开时已让位（`game.lua:1887, 2007`）。
- `guest_splash` 用 `string.dump` 复制原版函数并放进私有 `_ENV`（`:89-122`），而且只覆盖波塞冬溅射。

**方案**：P6 删除。影响的测试：`tests/stock_seat_damage.lua`、`tests/stock_guest_splash.lua`，以及 `tests/seat_context.lua` 中 off 组的断言。按研究第 6 节，这些测试改成“任一祝福在访客上下文里生效”。

### 3.4 `hack/guest_boon.lua`（238 行）

**要求**：R3（每人独立的原版奖励）。目的对，实现方式与“原版规则不改一行”冲突。

**问题**：
1. 重新实现了 `SetTraitsOnLoot`/`GetEligibleUpgrades`，包括稀有度、依赖、首局固定表（`:96-227`），而且用自己的随机数（`:6-16` LCG）。原版的随机流与 `RandomSynchronize` 被绕过。
2. 遇到原版的交换祝福、只有稀有项可补齐等情况直接报错（`:153-154, 217`）。`Guest.roll` 把错误当作“没有选项”（`:233-235`），访客这一份奖励就没了。
3. 只支持普通 GodLoot（`:103-104`），锤子、石榴等不支持。
4. 同时被 `hub_garden`、`scene` 借去当随机流（`hub_garden.lua:69-71`，`scene.lua:146`）。

**方案**：删除。P5 在该席上下文里调用原版 `SetTraitsOnLoot`（对一份由权威生成、只对该席可见的 loot 数据）。随机性按 D001“保留游戏随机规则”。

### 3.5 `hack/stock_boon.lua`（559 行）、`hack/stock_reward.lua`（312 行）、`gameplay/boon.lua`（99 行）

**要求**：R3、D037、D001。

**问题**：
1. **访客授予绕过原版**：`stock_boon.lua:427-505 grantGuest` 先调 `GetProcessedTraitData`，再用 `rawset` 写入 `Traits`、`TraitDictionary`、`SlottedTraits`（`:396-405`），不走原版 `AddTraitToHero`。特质的 setup 函数、`OnTraitAdded`、HUD、`UpdateHeroTraitDictionary` 都不会运行，这正是研究第 0 节说的“访客祝福大多不生效”的另一半原因。`:457-461` 还明确拒绝带持续时间的特质。P2 正在改。
2. **首席与访客两条路径**：首席走原版物件和菜单（`stock_reward.lua:216-226`，`stock_boon.lua:133-216`），访客走私有份额（`stock_reward.lua:196-215`），出口只能由首席的拾取解锁。这是 trio 第 3 项，X1。
3. **原版 `OnUsed` 被手抄了两份**：`stock_reward.lua:170-187 stockUse` 与 `primary_down.lua:334-354 dispatch`，都抄自 `InteractLogic.lua:303-353`。在席位上下文里，应该让原版 `OnUsed` 以 `UserTable` 为主语运行（研究第 4 节第 2 条）。
4. **访客拿不到非祝福奖励**：`stock_reward.lua:209-213` 回复“无每席份额，效果给首席”。这与 D058 第 3 条“房间资源掉落每席各一份”冲突。
5. **为每房重建而存在的保有表**：`runHoldings`/`restoreGuest`/`confirmedHolding`（`stock_boon.lua:341-423`），见 X4。
6. **旧兼容**：`gameplay/boon.lua:125-126`（`reward.claim`，旧单席回执）、`stock_boon.lua:79-80`。

**方案**：
- `stock_reward` 保留 CLI 接口（`reward list|take|choose`，D037）。内部改为：任一席的 `take` 在该席上下文里调原版 `OnUsed`；每席一份的分发由 `gameplay/boon.lua` 的回执记账负责，合并成一个 reward 模块；`choose` 调原版菜单按钮的函数。
- `stock_boon` 中菜单 ↔ 权威数据的投影（快照里的 `claims`）保留，其余删除。
- 阶段：P2（授予走 `AddTraitToHero`）、P5（拾取按主语）、P6（删除）。

### 3.6 `hack/primary_down.lua`（427 行）

**要求**：D026（同夜换房，倒下者以 1 点生命复活）中首席的部分；D047 第 2 条（首席倒地时由编号最小的存活席代表）。

**问题**：
1. **F1 的直接成因**：`Down.kill`（`:76-90`）用 `victim == run.Hero` 判断“首席”。在席位上下文的 `Damage` 作用域里，`run.Hero` 是访客，于是访客被当成首席。只有两席时，没有幸存者就放行原版 `Kill` → `KillHero`，整局结束；三席以上时 `begin()` 把 `primaryDown.hero` 写成访客。
2. **只对首席对称**：访客倒地由 `guest_transition` 与 `guest_input` 另一套逻辑处理（X4），席 1 特例（X1）。D026 本身对首席和访客一视同仁。
3. **首席倒地期间，访客通过手抄的 `OnUsed` 代替首席交互**：`Down.use` `:356-396` 加 `dispatch` `:334-354`，`Down.choose` 用输入帧导航菜单（`:398-425`，X7）。原因是首席的表仍是 `CurrentRun.Hero`，原版的拾取、对话全部指向倒地的首席。席位上下文落地后，访客能以自己为主语交互，这部分应删除。
4. **敌人选目标的过滤**：`Down.target` `:111-127` 用“离得最近的存活访客”替换倒地首席。D047 第 1 条规定 80/20 打最近一次攻击它的席位，由 P5 取代。
5. **战役残留（D029）**：`campaignUseTargets` `:263-317`，`scyllaPearl`/`spellDrop` `:198-219`，`eachUseTarget(…, campaign)` 参数。`Down.stage` `:68-74` 依赖 stage 夹具。
6. **用 `Health = 0` 表示倒地**：`:63, 155, 168` 让英雄表保持 `Health = 0` 但不死亡，靠 `Heal`/`Damage` 包装拦截恢复（`:99-109`）。原版没有这种状态，`HeroData`、`Heal` 路径以外的生命写入（例如特质直接改 `Health`）会穿透。
7. **固定距离**：`useDistance = 150` 写死（`:184`），原版用 `InteractDistance`。
8. **依赖静止值**：`world()`（`:18-26`）经 `InputOwner` 依赖静止值，在任务内调用时读到的是该任务的席位（X1、第 8 节）。

**方案**：重写为对称的“席位倒地”（D026）：
- 任一席倒地时保留其英雄表、不走 `KillHero`；全员倒地才走原版死亡流程（C 类入口一次）；
- 下一个可游玩房间以 1 点生命复活；
- 代表席位换成最小存活席（`seat_context` 已有代表席位）。
- 删除 `use`/`choose`/`dispatch`/`target`/`campaign*`/`stage`。

保留下来的部分估计约 120 行，放在 P3（C 类守卫）里实现。影响的测试：`tests/stock_primary_down.lua`、`campaign_*` 一组（已经冻结）。

### 3.7 `hack/guest_transition.lua`（36 行）

**要求**：D026 中访客的部分。
**问题**：只为每房重建的访客携带生命值（X4）；`Transition.isDown` 用 `Health == 0` 判断倒地，与 primary_down 是两套定义。
**方案**：随 P2/P3 的对称“席位倒地”一起重写后删除。

### 3.8 `hack/guest_input.lua`（243 行）与 `hack/host_input.lua`（164 行）

**要求**：R2（客户端只提交输入）、D004、D022（断线清输入）、D048。

**问题**：
1. **席 1 与其他席两条输入路径**：席 1 走原版首席采样器，其他席走次席采样器。回执也分两路（`world_view.lua:651-660`），这是 trio 第 1 项，X1。
2. **访客不能按 `Use`**：`guest_input.lua:226` 拒绝 `buttons > 3`，`host_input.lua:389` 只接受 `Use`（16–19）。席位之间能力不对等。
3. **旧兼容**：见 X6。
4. **访客席的绑定依赖首席的采样器已绑定**：`guest_input.lua:147-148` 要求 `game.hostInput.bound`。专用服务器上，如果席 1 不在线，其他席能不能生成要看 `host_input` 的状态。`host_input.lua:333` 有部分兜底，但这仍是席 1 特例。

**方案**：P7 合并成统一的每席输入：每个席位一条原生通道；`Use` 和所有动作对等；首席采样器只是“席位 N 的通道”之一，与席号无关。P7 同时处理研究第 6 节的输入阻断路由（`AddInputBlock` 等按席）。

### 3.9 `hack/aim.lua`（151 行）

**要求**：D044。
**问题**：`Aim.enforce` 在每次更新时把 `UseMouse` 设为 false，会话结束时不恢复（`:55-80`）。注释说明原版不会落盘。aimfix 正在“按设备切换控制模式”，可能改变这里。
**方案**：保留，与 aimfix 交界。

### 3.10 `hack/world_view.lua`（711 行）

**要求**：D041（快照只同步状态）、R1。与 B 交界：快照格式属于协议。

**问题**：
1. `seatUnit` `:535-544` 与 `WorldView.applied` `:651-660` 都区分 `hostSeat`，X1。
2. 包装 `Damage`、`CreateProjectileFromUnit` 等 8 个原版全局，X5。它是唯一能卸载的包装（`:391-398`），可以作为统一安装器的模板。
3. `HERO_FIRE_HOLD = 0.5` 等常量（`:28-38`）是推导出来的时长，不是状态。属于 statesync 的已知取舍，不在本审计改动范围。
4. `readUi` `:545-560` 依赖 `projectOptions` 中 `PoseidonWeaponBoon` 的特判（`game.lua:329-330`，“旧的单选项客户端”）。这是为旧客户端保留的兼容，删除。

**方案**：保留。P3 时换成席位访问器；删除 `PoseidonWeaponBoon` 特判。

### 3.11 `authority/room_sync.lua`（157 行）与 `authority/exit_vote.lua`（206 行）

**要求**：D036、D039 及其补充。
**问题**：本身是纯状态机，没有发现问题。接线问题在 `game.lua`（3.1 第 14、15、16 条）。
**方案**：保留。

### 3.12 `authority/server.lua`（455 行）（与 B 交界）

**要求**：R2、D022、D036、D039。

**问题**：
1. **旧的 `listen`/`solve` 路径**：`:35-42, 256-266`，经 `authority/loop` + `gameplay/party` + `hack/engine` 跑一个假世界，只有 `tests/net_smoke.lua`、`tests/room_smoke.lua`、`tests/observer.lua` 在用。
2. **旧的只读观察者**：`observe` `:44-52`（`config.observerSnapshots`），已被 snap2 与 `watch` 连接取代。
3. **十字路口消息**：`wallet`、`hub-quest`（`:158-164, 313-321`），以及 `Hub_Main` 的私有投影（`:355-370`、`HubRewardLines`）。
4. **私有十字路口名单**：`:111-117`。
5. **stage 预留席位**：`:121`（`stagePlayerSeats`，测试专用）。

**方案**：保留 `live` 路径，删除第 1–4 条。第 5 条迁到测试配置。影响的测试：`net_smoke`、`room_smoke`、`observer` 改用 `Server.live`；`hub_party.lua` 中的十字路口部分删除。

### 3.13 `authority/loop.lua`（48 行）、`gameplay/party.lua`（56 行）、`hack/engine.lua`（35 行）

**要求**：无。注释写着“这个循环不再发出任何玩法命令”（`loop.lua:8-9`），旧的缩放与轮流分配规则已被 extract 删除。`engine.lua` 规定的 11 个方法里有 7 个是空壳。
**方案**：删除。`docs/modules.md` 仍在描述 `HeroDown`/`ScaleEncounter`/`round_robin`（`:62-64`），一并更正。`config.lua` 的 `hpPerExtraPlayer`、`lootPolicy`（`:16-17`）是没人读的死配置（与 B 交界）。D058 第 7 条要求的人数缩放，按 scale 阶段在权威端按原版数据乘系数重新实现，不复用这些死配置。

### 3.14 `hack/hub_room.lua`（78 行）

**要求**：R1，让十字路口（`Hub_Main`）也能识别房间与英雄。
**问题**：
1. 用包装 `SetupHeroObject` 加 ENVY 全局 `hubRoomObservation` 的方式识别 hub 加载完成（`main.lua:31-45` 预装），与战斗房的识别方式不同。
2. 只认 `Hub_Main`，`HubRoom.name`（`:3`）写死。
**方案**：合并进拆分后的房间追踪模块，hub 与战斗房用同一种“加载完成”判据。

### 3.15 十字路口经济：`hub_wallet.lua`（222）、`hub_wallet_gift.lua`（290）、`hub_garden.lua`（527）、`stock_quest.lua`（678）、`crossroads_profile.lua`（277）、`crossroads_state.lua`（237）、`crossroads_checkpoint.lua`（78）、`dev/hub_rewards.lua`（146）

共 2455 行，加上 `game.lua`/`server.lua`/`menu.lua` 中的接线，约 2650 行。

**要求**：
- 钱包的方向（每席资源）在 D057 第 2 条、D058 有对应，但设计已经由 `docs/research/per-seat-resources.md` 定下：按席交换表指针，所有席对称，原版函数一行不改。
- Dora 送礼与 D057 第 3 条“删除旧 Dora 特例”直接冲突。
- 共享任务的“每人一份任务奖励”、花园的“每席各自一份作物”，用户没有对应的要求。
- 私有进度档与 D058 第 4 条（个人进度存在房主世界，按玩家身份跨会话保存）冲突：它要求启动器、恰好 4 个名字、席 1 固定。

**问题**：
1. **首席与访客不对称**（per-seat-resources 第 6 节已指出）：
   - 席 1 用原版 `GameState.Resources`，其他席用旁表 `Hades2TogetherHubWallet`（`hub_wallet.lua:170-176, 208-215`）；
   - `debit` 拒绝 `hostSeat`（`:321`）；
   - 检查点断言席 1 为首席（`crossroads_state.lua:107-116, 136, 199, 204`）；
   - 私有档断言 `game.hostSeat == 1`（`crossroads_profile.lua:205`）。
2. **送礼冻结的是首席**：访客送礼时在首席英雄上运行原版 `GiveGift`，失败后手工清理原版的输入阻断、冻结、无敌标志等十余项（`hub_wallet_gift.lua:148-196`），属于脆弱写法。
3. **非原版的倍增规则**：
   - 任务兑换给名单上的每一席各发一份奖励（`stock_quest.lua:118-129`）；
   - 花园的一块地按名单每席各掷一次作物（`hub_garden.lua:78-95`），连额外种子也每席各掷一次（`:202-216`）。
   用户的规则只说“Boss 材料、房间资源掉落每席各一份”（D058 第 3 条），没有覆盖任务与花园（第 8 节 Q2、Q3）。
4. **测试专用**：
   - 固定 stage 名（`stock_quest.lua:413-416`）；
   - 名单必须是 `PlayerA..D`（`hub_garden.lua:287-294`）；
   - `Hades2TogetherGardenFixture`；
   - 写死的地块 id（`dev/hub_rewards.lua:5`）；
   - 写死的命运之书 id `560662`（`stock_quest.lua:420`）；
   - 启动器环境变量（`crossroads_profile.lua:20-25`）。
5. **用 GUI 导航完成操作**（X7）：`stock_quest.lua:538-618`、`hub_garden.lua:365-384`。
6. **私有档的改写范围**：
   - 改写 `StartNewGame`/`InitializeMetaUpgradeState`/`StartDeathLoop`，并且在 `F_Combat01` 上起一个模板 run（`crossroads_profile.lua:67-118`）；
   - 全局清空 `UnlockAchievement`/`SendProgressionEvents`/`SetRichPresence`（`:121-123`）；
   - 在存档之外另写一套双槽日志（`crossroads_checkpoint.lua`）。
   D058 第 4 条的存储应由原版存档承载（X3），不需要第二套持久化。
7. **固定超时**：`hub_garden.lua:368`（8 s）、`stock_quest.lua:582`（10 s），以游戏时间计。
8. **全局包装**：见 X5，13 个，在所有权威会话里都会安装。

**方案**：全部删除（功能级，第 6 节）。由 perseat 阶段按 per-seat-resources 的 R1–R7 重做：钱包指针交换、世界库存、合资、转移。NPC 对话、送礼按 D057 第 3 条在交互者的上下文里跑原版流程（dialog 阶段）。

影响的测试：
- `tests/crossroads_checkpoint.lua`、`tests/stock_quest_cashout.lua`；
- `tests/run.lua` 里的花园、钱包、送礼段；
- `tests/hub_party.lua` 的十字路口部分；
- `tools/profile-control.ps1`、`tools/import-crossroads-checkpoint.lua`、`tools/control-web/profile.js` 与 `stages.js` 的十字路口页，以及 `tools/stage-control.ps1` 的 `hub quest`/`hub garden`。

### 3.16 `hack/scene.lua`（491 行）

**要求**：D024/D035，测试前态（`env enemy|boon|door`）。
**问题**：
1. 只服务测试，在发行包里（X2，`:41`）。
2. 生成祝福时临时替换原版全局 `GetGlobalRng`、`RandomSynchronize`（`:159-162`）。虽然会还原，但如果构造过程中让出（yield），协程会被直接关掉。
3. 借用 `guest_boon` 的随机流（`:146`）。
**方案**：迁到测试包（`tools/stages/` 或 `tools/dual/authority-probe.lua`），CLI 不变（D024）。

### 3.17 `hack/world_night.lua`（39 行）

**要求**：只服务 D026 的测试读回（`menu.lua:39`，`tools/stages/*`）。
**问题**：在发行包里只用于状态行（`game.lua:310-317, 1823`）。
**方案**：迁到测试或 dev 状态模块。

### 3.18 `hack/menu.lua`（184 行）、`dev/console.lua`（226 行）、`dev/bridge.lua`（90 行）

**要求**：D024 控制队列、D037 CLI 与界面同一函数。D055 规定以后由权威进程内的网页取代独立控制页（authweb）。

**问题**：
1. `menu.lua:109-125`：私有十字路口另有一套 `pump`；`:73-76`：十字路口状态行。
2. `console.lua:81` 的 `execute` 有 7 个位置回调；`rewardAction` 同时被当作 `exit`/`seatctx` 的派发器（`:141-151`），名不副实。
3. 残留：`env handoff`（`:121`，`scene` 里没有这个动词）；带参数的 `env kill-all`（`:121-122`，战役用的旧形式）；`player add` 自动起名 `Fake<n>`（`:16-24`）。
4. `console.lua` 中 `play`/`enter` 的入口随回放与 `Enter` 一起删除。

**方案**：保留，清理上述几项。authweb 落地时把控制命令改为“命令名 → Game 方法”的登记表，网页与 CLI 共用这张表。

### 3.19 `dev/inputs.lua`（67 行）与 `dev/observer_status.lua`（112 行）

**要求**：无。前者是 D021 时代的脚本移动回放（`inputs.txt`），已被 CLI `input` 与 `tools/bots` 取代；后者是旧只读观察者的状态输出。
**方案**：删除（功能级）。影响的测试：`tests/observer.lua`、`read_actors.lua`、`reload.lua` 中的相关段（与 B 交界：`reload.lua:113-120, 162`）。

---

## 4. 疑似缺陷与复现

### F1　席位上下文开启时，访客受致死伤害会让整局结束（已复现）

**链条**：
1. 引擎的 `OnHit` 触发原版 `Damage(guest, …)`。`seat_context` 的 `Damage` 作用域把 `CurrentRun.Hero` 设成访客。
2. 访客生命值降到 0 以下，原版 `CombatLogic.lua:1453` 在作用域内直接调用全局 `Kill`。
3. H2T 的 `primary_down` 包装（`Down.kill`，`primary_down.lua:80`）看到 `victim == run.Hero`，把访客当成首席。只有两席时，`anySurvivor` 找不到其他存活访客（访客自己就是受害者），于是放行原版 `Kill`。
4. 原版 `Kill` 在 `CombatLogic.lua:4096` 判断 `victim == CurrentRun.Hero`，为真，调用 `KillHero`（`DeathLoopLogic.lua:2`）：杀掉所有刷怪线程，进入死亡流程，整局结束，而此时首席满血。
5. 三席以上时，`begin()` 会把 `game.primaryDown.hero` 写成访客，状态错乱。

**离线复现**：
```
texlua tools/research/repro/guest_lethal_seatctx.lua "<Hades II>/Content/Scripts"
```
脚本复用 `tests/seat_context.lua` 的夹具（原版 `Main`、`CombatLogic`、`TraitLogic`、`PowersLogic` 以及真实的 `hack/game.lua`），只把原版 `Kill` 叶子换成记录器。输出（作业 4Lal7Y35m8LX）：
```
off: Kill victim=guest CurrentRun.Hero at Kill=primary -> retail branch=enemy (unit destroyed)
on:  Kill victim=guest CurrentRun.Hero at Kill=guest -> retail branch=KillHero (run ends)
primary alive: Health=100
```

**为什么实机没有发现**：P1 的 run3、run4 都在 `god lock` 下进行，访客从未死亡。p2 计划在通过后把 `seatContext` 默认改为 `on`，届时任何一次访客死亡都会结束整局。已通过协作日志通知 lead 与 p2。

**修复方向**（P3，本审计不改 `src/`）：
- 把 `Kill`/`KillHero` 作为 C 类入口加守卫：受害者是任一席位英雄时，走“席位倒地”（D026），全员倒地才放行原版死亡流程；
- `primary_down` 改为不依赖静止值的对称实现（3.6）。

### 其他疑似缺陷（读代码推断，未复现）

- **F2**：专用服务器上席 1 被当作首席（X1）。行为上的后果都已在 trio 第 136–140 行实测过。
- **F3**：开着存档的正常游戏里接不进任何输入（X3，`game.lua:853-854`）。读代码推断，没有实机验证；目前所有实机都带 `/AllowSaveLoad=false`。
- **F4**：访客每进一房就丢失法力和各特质的运行期状态（X4）。读代码推断，现有读回只核对了 HP 和持有的祝福名。
- **F5**：出现交换祝福或稀有补齐时，访客那一份没有任何选项（`guest_boon.lua:153-154, 217, 233-235`）。读代码推断。

---

## 5. `game.lua` 的拆分方案

**原则**：
- 每个模块导出 `install(Game)`，给 `Game` 加方法；状态仍放在 `Game` 实例上，这样热加载后状态还在，与现有做法一致。
- `game.lua` 只负责组装、`Install`、`Step`、`OnMap` 的调度。
- 先删、再迁、最后机械拆分，三步各自保持 `tests/all.py` 计数不变；拆完才进入 P2–P7 的重写。

| 新模块 | 来自 `game.lua` | 约行数 | 之后归属 |
| --- | --- | ---: | --- |
| `hack/game.lua`（组装） | `new`、`Install`、`Step`、`OnMap`、`location`、`gameCall` 等工具 | 200 | — |
| `hack/room_track.lua` | `LoadedRoom`、`ActiveRoom`、`roomInstance`、`trackRoom`、`TrackHubRoom`、`InstallHubObserver`、`ObserveHeroSetup` + `hub_room.lua` | 200 | 拆分 |
| `hack/seat_bind.lua` | `BindHero`、`BoundGuestUnit`、`GuestSpawnPoint`、`ReleaseGuestSpawnPoint`、`EquipGuestStaff`、`EnsureGuestActor`、`GuestCombatRun`、`GuestSeatOf` | 220 | P2 重写（X4） |
| `hack/input_route.lua` | `PushInput`、`SubmitInput`、`InputOwner`、`InputAllowed`、`ReadLocalInput`、`UpdateInputOwner`、`EnforceAimMode`、`FaceUnit`、`AimModeLine` + `host_input`/`guest_input` | 150（+400） | P7 合并 |
| `hack/actors.lua` | `ReadHeroes`、`ReadActors`、`readActor`、`appendHero`、`readRoom`、`readExits`、`readAnchoredReward`、`projectOptions`、`activeEnemy`、`HeroId` | 330 | P3（与 B 交界：快照投影） |
| `hack/reward.lua` | `SelectBoon`、`ClaimBoon`、`ClaimGuestBoon`、`RoomRewards`、`ObserveRoomReward` + `stock_reward`/`stock_boon`/`gameplay/boon` 的保留部分 | 150（+约 500） | P5 |
| `hack/exit_door.lua` | `ExitVote*`、`ExitDoorCheck`、`ExitDefaultDoor`、`GatherAtDoor`、`CarryExitVote`、`InstallExitVote`、`InterceptDoorUse`、`UpdateExitPrompt`、`DrawExitPrompt` | 270 | 保留 |
| `hack/room_sync_hook.lua` | `RoomSync*`、`UpdateRoomSync`、`HoldRoomStart`、`InstallRoomSync` | 80 | 保留 |
| `hack/seat_context.lua`（并入 Game 方法） | `SeatContext`、`SeatContextYield`、`RefreshSeatContext`、`PrimaryHero`、`SeatContextLines`、`SeatContextCommand` | 80 | P3 |
| `hack/seat_down.lua` | `InstallPrimaryDown`、`ObservePrimaryDown`、`PrimaryAlive` + 重写后的 `primary_down` | 40（+120） | P3 |
| `client/local_seat.lua`（与 B 交界） | `UpdateLocalPad`、`PadRoomReady`、`LocalHeroLocation`、`LocalHeroFacing`、`ApplyOwnHud`、`SubmitLocalPad` | 60 | B |
| `dev/status.lua` | `BodyReport`、`NightStatus`（+ `world_night`） | 60 | test/authweb |
| 测试包 | `KillAll` 系列、`Enter` 系列、`StagePrimaryDown`、战役扩展点 | 300 | test |
| 删除 | 十字路口接线、`seat_scope`/`guest_splash` 接线、`later` 空壳、回放、加载期断言、旧观察者分支 | 约 330 | 现在 / P6 |

**顺序**：
1. 删除（第 6 节中不需要用户决定的项，加上 X6 的兼容代码）；
2. 迁出测试代码（X2）。trio 的 `reload` 要同步装上测试包；
3. 机械拆分，只移动、不改行为；
4. 交给 P2–P7。

第 1、2 步不改变任何保留功能的行为，可以在 p2 合入之后立刻进行。第 3 步会与 P3 的守卫改动冲突，应在 P3 开工前完成。

---

## 6. 功能级删除（等用户过目）

| # | 删除的用户可见功能 | 由什么替代 | 影响 |
| --- | --- | --- | --- |
| D1 | **十字路口访客钱包**（访客资源存在旁表，席 1 用原版） | perseat：钱包随席位上下文交换指针，所有席对称（per-seat-resources R1） | perseat 落地前，十字路口里访客没有自己的资源；访客的付费操作不可用 |
| D2 | **Dora 首次送礼的访客代付** | D057 第 3 条：NPC 对话与送礼在交互者上下文里跑原版流程（dialog/perseat） | 用户已决定删除（D057 第 3 条），列出只是为了完整 |
| D3 | **命运之书兑换“名单上每一席各得一份奖励”** | 原版兑换，奖励进兑换者的钱包；是否每席一份见 Q2 | 访客不再自动获得任务奖励 |
| D4 | **花园“每席各掷一份作物与额外种子”** | 原版收获进收获者的钱包；是否每席一份见 Q3 | 同上 |
| D5 | **私有十字路口进度档**（启动器、4 人名单、双槽检查点、导入工具、控制页的 profile 页） | D058 第 4 条：个人进度存在房主世界的存档里，按玩家身份索引（perseat） | 现有的私有档存档作废，不提供迁移（D050） |
| D6 | **只读观察者模式**（`config.observerSnapshots`）与旧的 `listen` 假世界路径 | snap2 + `watch` 连接（`config.allowWatch`，rec 已做） | 与 B 交界：`reload.lua` 中的观察者分支一起删除 |
| D7 | **`play` 脚本移动回放**（`inputs.txt`） | CLI `input` 与 `tools/bots` | 控制页的“play”按钮删除 |
| D8 | **首席倒地时，访客代替首席交互与选菜单**（`Down.use`/`Down.choose`） | P5：访客以自己为主语经原版 `OnUsed` 交互，P7：每席都能 `Use` | P5/P7 落地前，首席倒地时访客无法拾取或开门；跨图投票不受影响，因为它本来就不经 `Use` |
| D9 | **发行包里的 `env enemy|boon|door|kill-all` 与 `enter F_Test|F_Combat01`** | 迁到测试包，CLI 与控制页不变 | 发行包里不再有这些命令；trio/dual 测试要装测试包 |

---

## 7. 按严重度排序的前 10 个问题

1. **F1**：席位上下文开启时，访客死亡会让整局结束（已复现）。它会挡住 p2 把 `seatContext` 默认改为 `on`。（3.2、3.6、第 4 节）
2. **X3/F3**：只有关闭存档才能接入任何输入（`game.lua:853-854`）。真实游戏里无法使用，也挡住 D058 第 4 条的保存。
3. **X1**：专用服务器上 `hostSeat` 默认为 1（`game.lua:44`）。trio 的 5 项席 1 特例与 72 处 `hostSeat` 引用都源于此，违反 D049。
4. **X4/F4**：访客英雄每进一房重建一次，每英雄状态丢失；祝福用 `rawset` 写入，绕过 `AddTraitToHero`（`game.lua:984-1017`，`stock_boon.lua:396-505`）。
5. **3.4/F5**：访客的祝福选项由 H2T 自己的抽取逻辑和自己的随机数生成，不支持交换、稀有补齐、锤子、石榴，遇到时这一份就没了（`guest_boon.lua`）。
6. **3.15**：十字路口经济首席与访客不对称，又自行加了每席倍增规则；13 个全局包装在所有权威会话里生效，与 D057/D058 及 per-seat-resources 的设计冲突。
7. **X2**：约 1100 行测试专用代码随 `thunderstore.toml` 进入发行包（D029）。
8. **3.5/3.8**：访客不能按 `Use`；原版 `OnUsed` 被手抄两份（`stock_reward.lua:170-187`，`primary_down.lua:334-354`）；非祝福奖励访客拿不到，与 D058 第 3 条冲突。
9. **X5**：`Damage` 被包了三层，顺序取决于安装与热加载时机；大部分包装无法卸载。F1 正是这种叠加下判据不一致的结果。
10. **X7**：`Down.choose`、命运之书、花园用模拟按键来导航菜单，违反 D037。

---

## 8. 需要用户决定的问题

- **Q1　十字路口功能是否现在就删除**（第 6 节 D1–D5）？删除后，到 perseat 落地之前，访客在十字路口没有自己的资源，也没有付费操作；主线不受影响，因为主线推进由唯一的原版世界完成（D025）。我的建议：删除，因为现有实现与已定的 per-seat-resources 设计不兼容，无法过渡。
- **Q2　命运之书任务奖励**：原版只有一份。是兑换者一份（原版），还是在线每席各一份（类似 D058 第 3 条对房间资源的规则）？
- **Q3　花园收获**：收获者一份（原版、per-seat-resources 的建议），还是每席各一份？
- **Q4　存档**：产品什么时候放开“只能在关闭存档时联机”（X3）？放开的前提是 perseat 的“存档前还原首席字段、其他席写入 H2T 命名空间”，以及 P3 的存档守卫。在此之前，发行版只能以关闭存档的方式联机，这一点要在 README 里说明。
- **Q5　首席倒地时访客代为交互**（D8）：同意删除并等 P5/P7 吗？代价是这段时间里，首席倒地时访客无法拾取或开门。
- **Q6　观察者模式与 `play` 回放**（D6、D7）：确认不再需要。
- **Q7　D026 的“倒地”定义**：原版没有“倒地”状态。重写成对称实现时，倒地的席位是保留英雄表并设生命为 0（现行首席做法），还是像原版敌人一样移除单位、换房时重建（现行访客做法）？建议前者，因为它保留了本夜祝福与生命上限（D026），也不需要每房重建（X4）。
