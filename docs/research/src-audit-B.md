# src 审计 B：客户端、协议与访客侧（purgeB，2026-12-02）

基底：`h2t-development` a8dd5ea。审计范围是 `src/client/**`、`src/hack/guest_gate.lua`、`puppet.lua`、`nameplates.lua`、`src/protocol/**`、`src/net/**`，以及 `src/reload.lua`、`main.lua`、`ready.lua`、`config.lua`。本阶段不改 `src/`。

依据只取用户要求 R1–R7（journal 2026-12-01 lead 复核）、D022–D058、`docs/seat-context.md`、`docs/research/seat-context.md`、`docs/research/per-seat-resources.md`、`docs/view-protocol.md`、`docs/guest-view.md`、`docs/trio.md`、`docs/exit-vote.md`。按 D050，旧代码不作依据。

证据来源：
- 逐行阅读源码；
- 实机状态文件（trio 常驻实例 `guest2\profile\Hades2Together\view-status.txt`，2026-12-02 00:05），只读；
- 最小复现 `docs/research/src-audit-B-repro.lua`：只用真实 `src/` 模块，不进 `tests/all.py`。运行方式：`luatex --luaonly docs/research/src-audit-B-repro.lua`，作业 WVUqW4KtzkEB 三项全部 `REPRODUCED`。

“与 A 交界”标出的问题，代码在 purgeA 的文件里（`authority/server.lua`、`hack/game.lua`、`hack/world_view.lua` 等），但症状出在访客侧。

## 总表

| 模块 | 行数 | 对应要求 | 问题数 | 方案 | 归属阶段 |
| --- | --- | --- | --- | --- | --- |
| `src/main.lua` | 46 | D043（热加载入口） | 3 | 重写（精简） | purge |
| `src/config.lua` | 29 | R2、D036、D039、D047、D049 | 4 | 重写（删遗留键、补访客键） | purge / scale |
| `src/ready.lua` | 42 | 无（旧热更新兼容） | 3 | 删除，并入 reload 的候选校验 | purge |
| `src/reload.lua` | 467 | D043、D051 | 8 | 重写：拆出可热更新的帧管线 | purge |
| `client/connection.lua` | 308 | R2、D036、D039、D040 第 3 条 | 7 | 重写：只保留 v2 路径 | purge / perseat / guestui |
| `client/play.lua` | 132 | R2、D031、D044 | 6 | 重写 | P7 / pred |
| `client/view.lua` | 856 | R1、D040 第 4 条、D041 | 9 | 保留主体，拆分诊断，修事件依赖 | purge / guestui |
| `client/own_seat.lua` | 466 | D031（§10 本席预测）、D044 | 9 | 保留算法，重写输入与命中来源 | pred / P7 |
| `client/present.lua` | 335 | D041 | 2 | 保留 | — |
| `client/exit_prompt.lua` | 139 | D039、D037、D053 补充 | 2 | 保留（按钮界面待用户定） | guestui |
| `client/boon_menu.lua` | 62 | 部分 R3（选祝福）；其余无（Dora、营地任务） | 4 | 删除，由原版界面替代（功能级） | guestui / perseat |
| `client/input.lua` | 47 | D004、D037、D044 | 1 | 保留 | — |
| `hack/guest_gate.lua` | 1081 | D040、D025、D036 | 9 | 重写精简（约 1081 → 550–600） | purge |
| `hack/puppet.lua` | 722 | R1、D040 第 4 条、D041、D039 | 4 | 保留，拆诊断 | purge |
| `hack/nameplates.lua` | 191 | R1（席位标识） | 2 | 重写：删 v1 副本路径 | purge |
| `protocol/messages.lua` | 419 | R2、D036、D039、D041 | 7 | 重写：删 v1 与营地消息，补状态字段 | purge / perseat / guestui / dialog |
| `protocol/codec.lua` | 163 | R2 | 0 | 保留 | — |
| `protocol/actions.lua` | 39 | D004 | 0 | 保留 | — |
| `protocol/room.lua` | 172 | v1 房间视图；R3 的旧实现 | 3 | 删除（随 v1 snap） | purge / perseat |
| `protocol/session.lua` | 114 | D022 | 3 | 保留，身份待用户定 | net |
| `net/tcp.lua` | 144 | R2、D031 | 4 | 重写：背压、读取上限 | net |
| `net/loopback.lua` | 35 | 无（仅测试） | 1 | 删除（移入 tests/） | purge |
| `net/transport.lua` | 14 | 无（仅测试） | 1 | 删除（移入 tests/） | purge |
| 与 A 交界：`hack/game.lua` 中访客侧函数（约 90 行） | — | D031、D044 | 4 | 迁出为客户端模块 | P7 / pred |

问题共约 95 条；下文逐模块列出。严重度排序见文末。

---

## 逐模块说明

### src/main.lua（46 行）

**对应要求**：D043，热加载的进程入口。

**问题**
1. `main.lua:22-28`：热加载只重读 `exitVoteSeconds`、`roomSyncTimeout` 两个键，其他配置改了都要重启。D043 列了重启清单，但 `ownSnapThreshold` 这类访客参数改了同样要重启（`Own.new` 只在 `Play.new` 读一次，`play.lua:14`）。这是脆弱写法：哪些键会被热重读，散落在代码里。
2. `main.lua:30-46`：营地观察的引导（`hubRoomObservation`、`hack/hub_room.lua`）写在进程入口里，并用全局变量在两次加载之间传状态。这条与 A 交界：十字路口功能属于 A 的审计范围。入口不应包含玩法引导。
3. `main.lua:13-21`：`reloadRuntime` 一经缓存就不再重新导入，所以 `reload.lua` 自身的修改永远要重启。见 reload 第 1 条。

**方案**：重写，精简为两件事：导入 config，然后交给 reload。可热重读的配置键集中声明在一张表里，由 reload 统一应用。营地引导挪到 A 的营地模块，由 Game:Install 安装。归属 purge。

### src/config.lua（29 行）

**对应要求**：R2（角色、端口），以及 D036、D039、D047、D049 的配置项。

**问题**
1. `config.lua:16` `hpPerExtraPlayer = 0.75` 和 `config.lua:17` `lootPolicy = "round_robin"` 是遗留的非原版规则（复核 C6），全仓库没有任何读取者（grep：只出现在 config 本身），属死配置。D058 第 7 条要求的按人数放大血量是新规则，应由 scale 任务新增键名，不要复用这两个键。
2. `config.lua:11-12` `observerSnapshots`、`cliSnapshots`，以及 `config.lua:23` `devPort`：只读观察服务（端口 27778）和旧控制页，服务于旧的“主机单窗口”验收。D055 之后控制页由权威进程提供，这两个开关没有对应的用户要求。与 A 交界：`authority/server.lua` 的 `Server.observe`。
3. 缺少访客键：`guestView` 不在默认配置里（`docs/guest-view.md:5`），所以发行版 `role = "play"` 默认走的是旧的非视图路径，与 R1 冲突（见 connection、nameplates 两节）。`ownSnapThreshold`、`ownDeadband`、`ownSmoothSeconds`、`ownTurnThreshold` 只在文档里出现，config 里没有。
4. `config.lua:6` 默认 `role = "serve+play"`。D049 规定所有玩家都是 play，serve 不坐人；默认值仍是“权威兼席 1”的旧拓扑。是否保留 serve+play 作为单机便捷模式，需要用户决定，见文末。

**方案**：重写。删除第 1、2 条的键；`guestView` 对 play 角色不再是开关，而是唯一模式（第 3 条，见 nameplates 和 connection）；补齐访客参数。归属 purge，人数缩放归 scale。

### src/ready.lua（42 行）

**对应要求**：无。文件注释说明了它的用途：“Older reload coordinators still import ready.lua before adopting Game”（`ready.lua:33`）。

**问题**
1. `ready.lua:33-40`：为旧版热更新协调器保留的兼容断言，其中还断言了 `StagePrimaryDown` 这类阶段测试函数存在（D029：测试代码不应留在发行模组）。D050 明确不为兼容旧代码保留行为。
2. `ready.lua:22-26`：为副作用而导入 `gameplay/party.lua`、`authority/loop.lua`、`hack/engine.lua`、`net/loopback.lua`、`client/input.lua`，返回值全部丢弃。其中 `net/loopback.lua` 在 `src/` 里没有任何使用者。
3. `ready.lua:10-31`：断言 `GuestCombatRun`、`UpdatePrivateCrossroads`、钱包送礼、花园等函数存在。play 进程同样执行这些断言，于是访客必须加载完整的权威与十字路口代码，才能通过候选校验。

**方案**：删除。候选校验只留在 `reload.lua` 的 `required` 表里，并按角色分开：play 只校验客户端模块。归属 purge。

### src/reload.lua（467 行）

**对应要求**：D043（热加载 + 重置）、D051（常驻三实例靠热更新切换代码）。

**问题**
1. **热更新覆盖不到访客帧管线**：`reload.lua:184-269` 的 `frame()` 是访客每帧的完整流程（网络步、名牌、`View.update`、跟随、本地手柄、`Own.frame`、门禁审计、状态文件），但它在 `reload.lua` 里，而 reload 自身不能热加载（main 第 3 条，D043 的重启清单）。改访客的调用顺序或频率就必须重启三实例，违背 D051 常开。
2. **状态迁移缺口**：`rebind`（`reload.lua:352-366`）换掉了 `Play`、`Client` 的类，但它们持有的 `View`、`Own`、`Puppet`、`ExitPrompt` 状态表没有任何迁移。新代码一旦读取旧状态没有的字段就会出错，例如 `view.lua:199` 直接读 `view.damageText.events`。各模块各自零散地补字段，例如 `view.lua:65`、`puppet.lua:38`、`view.lua:624`。只有门禁有统一的 `Gate.migrate`（`guest_gate.lua:231`）。另外 `docs/guest-view.md:220` 写着“play.lua 与 connection.lua 不重载”，rebind 实现后这句已过时。
3. `reload.lua:126-134`：网络收发固定 20 Hz（`nextPlayerUpdate = now + 0.05`）。访客收到快照的时刻被量化到 50 ms，本地输入采样也降成 20 Hz，见 play 第 2 条。实机 `view-status.txt` 中 `starved=11675 renderHeld=9636`，渲染时刻经常被钳到最新快照上，或者停住不动。量化的到达时刻是一个可疑原因（疑似，未单独复现）。
4. `reload.lua:247-252`：每 5 s 对 GameState 做一次深度哈希（`Gate.audit`）。D040 之后这只是诊断。实机耗时 `ms=2.0`，不构成性能问题，但它是测试证据，不该在发行版里运行。
5. `reload.lua:253-263`：每 0.25 s 写约 15 KB 的 `view-status.txt`（实机文件 15112 字节），每次还逐个木偶读回引擎（`Puppet.lines`、`View.localObjects`）。这是测试读回（D038），却在发行访客里常开，见文末“需要用户决定”第 7 条。
6. `reload.lua:53-55`、`reload.lua:283-296`、`reload.lua:323`、`reload.lua:419-428`：十字路口私有档与阶段测试（`stagePlayerSeats`、`stageName`）的接线。与 A 交界，D029。
7. `reload.lua:56-69`：play 角色也断言 `dev/bridge.lua`、`dev/console.lua` 和权威 Game 的 `KillAll`、`PrepareScene`、`RewardCommand` 等方法。访客被迫加载测试与权威代码（ready 第 3 条）。
8. `reload.lua:136-160`：非视图 play 客户端的名牌副本分支（`elseif playerClient then … remoteRoom`），服务于旧的“v1 快照 + 本地副本”路径，与 R1 冲突（nameplates 第 1 条）。

**方案**：重写。
- reload 只做三件事：候选导入与校验、状态迁移、把帧回调转给 `active` 模块。
- 访客帧管线移到新的可热更新模块（例如 `client/guest.lua`）；权威端的帧管线同样处理（与 A 交界）。
- 每个有状态的模块提供 `new` 和 `migrate`，迁移规则仿照 `Gate.migrate`：缺的字段按 `new()` 的默认值补齐。
- 诊断（门禁审计、状态文件、引擎读回）移到测试探针，或放到 `config.diagnostics` 开关后面。
- 阶段与私有档接线交给 A 的模块。

归属 purge。

### client/connection.lua（308 行）

**对应要求**：R2（客户端只提交输入）、D036（roomReady）、D039（exitVote）、D040 第 3 条（发送白名单）。

**问题**
1. **v1 依赖**：`connection.lua:142-160` 照收 v1 `snap`。访客侧还读它的地方只有三处：显示名（`reload.lua:219-222` → 名牌、出门提示）、`boon_menu` 的认领数据、`Client:chooseBoon` 的校验（`connection.lua:293-306`）。权威对每个视图连接每步都发一份完整的 v1 快照（与 A 交界：`authority/server.lua:347-372`），与 snap2 的内容重复，占用公网带宽（见 tcp 第 1 条）。
2. `connection.lua:161`：接收 v1 `ev`/`decisions` 的分支，全仓库已经没有产生者，是死代码。
3. **Dora 特例**：`Client:wallet`（`connection.lua:275-283`）只能发 `gift:dora-first`。D057 第 3 条要求删除旧 Dora 特例。`hub-quest`（`connection.lua:264-273`）和 `wallet-result`、`hub-quest-result` 是旧的营地分席结算协议，与 D058 新定的规则不一致，见 `per-seat-resources.md`。
4. `connection.lua:15-16`：发送白名单里的 `wallet`、`hub-quest` 随第 3 条一起删除。D056 的主线投票、D057 的对话选择属于新消息，由 dialog、perseat 任务定义后再加入白名单。
5. `connection.lua:84-105` `validHeroes`：校验 v1 英雄的 `heldBoons` 等字段，随 v1 一起删除。
6. `connection.lua:1`：客户端连接层直接导入 `hack/guest_gate.lua`，用于判定 `Gate.started`。依赖方向是网络层 → 门禁，可以改由视图层注入判定函数，像 `view.onRoom` 那样。属低优先级。
7. `connection.lua:56-58` 的 roomReady 判定本身正确：它按实例和流号绑定（D036/R2），没有发现问题。

**方案**：重写。
- 只保留 v2 路径：hello（`view = 2` 必须）、`in`、`roomReady`、`exitVote`。
- 显示名和席位在线状态放进 snap2（新增 `seats = { {name, on} … }`，或者放进 `hud`）。
- 祝福的待选项放进 snap2（见 messages 第 2 条）。之后 v1 `snap` 对视图连接停发，营地与钱包消息删除。
- 新的选择消息（随机奖励选择 D056，主线投票 D057）由 guestui、dialog、perseat 定义。

归属 purge，另有 perseat、guestui、dialog 的接口。

### client/play.lua（132 行）

**对应要求**：R2（客户端只提交输入）、D031（本席预测）、D044（输入值与设备无关）。

**问题**
1. **真实设备输入不全**（与 A 交界：`hack/game.lua:775-792` `Game:ReadLocalInput`）：只读数字量的上下左右和 `Attack1`、`Attack2`、`Use`。缺 `Rush`（冲刺）、`Attack3`、`Shout`，缺摇杆模拟量，也缺瞄准（D044）。本地原版英雄按真实设备的完整输入行动（冲刺、施法、模拟量速度），权威却只收到残缺的样本。只要玩家用真实设备冲刺，两边就会分叉，`Own.reconcile` 随后把本地英雄拉回。CLI 脚本同样不支持 `Rush` 和 `Attack3`（own_seat 第 4 条）。
2. **短按丢失**：`play.lua:44-51` 每 50 ms 取一次当前按住状态发送（reload 第 3 条），两次采样之间的按下与松开（快速点击攻击）不会发给权威，本地英雄却已经出招。
3. `play.lua:120`：`Play:wallet` 只发 `gift:dora-first`，同 connection 第 3 条。
4. `play.lua:76-82` `ownSample`：每步从 `USERPROFILE\Hades2Together\own-input.txt` 读取测试脚本，这是发行代码里的测试 CLI 入口，见 own_seat 第 5 条。
5. `play.lua:47`、`play.lua:80`：本地 ImGui 菜单打开时（`menuOpen = rom.gui.is_open()`，即 Hell2Modding 覆盖层）发送全零输入。原版菜单（祝福界面、对话）打开时不会这样做，guestui 和 dialog 落地后需要按原版屏幕状态判定，见 own_seat 第 6 条。
6. `play.lua:84-107`：本席延迟测量（`segmentStarted`、`starts`）是测试读回，与预测逻辑混在一起。

**方案**：重写。
- 输入读取迁到客户端模块（P7 输入路由）：每帧读取，样本里带上本帧以来的按下边沿；读全部动作位和模拟量；瞄准按 D044 经 `hack/aim.lua` 换算。D044 补充要求屏蔽鼠标直读，aimfix 任务正在处理设备模式，需与之对齐。
- 测试脚本输入迁到测试探针（像 `tools/dual/guest-probe.lua` 处理 `exit-vote.txt` 那样）。
- Dora 删除。

归属 P7 和 pred。

### client/view.lua（856 行）

**对应要求**：R1（每人在自己的窗口看到权威世界）、D040 第 4 条（显示只来自权威）、D041（快照只同步状态）、D036、D039（出门提示是状态）。

**问题**
1. **`ui` 事件是死代码**：`view.lua:369-371` 把 `ui` 事件存进 `view.ui`，全仓库没有读取者（grep）。访客的祝福待选项实际来自 v1 `room.rewards[].claims`（boon_menu）。与 A 交界：`world_view.lua:554` 仍在产出 `ui` 事件。D041 规定界面状态（待选祝福）进 snap2，现在却是一次性事件加 v1 快照两条路。
2. **命中依赖一次性事件**：`view.lua:196` 在 ev2 `dmg` 到达时给 `view.ownHits` 计数，本席预测据此判断“0.5 s 内被打过 → 直接瞬移”（own_seat 第 2 条）。事件在 `lateEvents` 时被丢弃，在 `View.reset` 时被清掉，这个信号就跟着丢了。snap2 已经带有状态字段 `hitT`（英雄实体）和 `hud.hp`。
3. **持续性外观只靠事件**：循环特效的 `fx create`/`stop` 和 `color` 只在 ev2 里出现（`view.lua:344-347`）。中途加入、重连或事件被丢时，木偶缺少这种持续外观（例如精英光环、护甲状态）。`vis`/`sc` 已经是快照状态，`color` 和循环特效还不是。D041 允许事件做装饰兜底，但如果这类外观表达的是玩法状态（精英、护甲），就应改为状态。需要权威端盘点（与 A 交界）。
4. `view.lua:289-306` `recordDeviation`：与 `own_seat.lua` 的 `errNow` 重复测量本地与权威的距离，属重复实现。
5. `view.lua:204`、`view.lua:676-679`：事件队列用 `table.remove(queue, 1)`，上限 8192，每次移除是 O(n)。访客跟随换图期间 `update` 提前返回、不消费事件，换图那一帧的 ev2 有 1216 条，队列可能长时间处于满载，每条新事件都要搬动 8192 项。属脆弱写法，实机未测量。
6. `view.lua:772-854`：`localObjects`、`localLines`、`publish` 是 D040 与 D038 的验收读回，在发行版里每 0.25 s 跑一次并写盘（reload 第 5 条）。
7. 热更新时 `View.new` 的字段没有迁移（reload 第 2 条），例如 `view.lua:199`。
8. `view.lua:224-247`：时钟模型是“最小延迟锚点 × 速率外推 − 2 个周期”。实机 `starved`、`renderHeld` 计数很高（reload 第 3 条），需要用实机数据评估；建议与“每帧收包”一起验证。疑似问题。
9. 名牌显示名来自 v1 快照（`reload.lua:219-222` → `View.update(names)`），同 connection 第 1 条。

**方案**：保留插值、推导、对齐、分片组装和伤害数字这些主体。
- `ui` 改为 snap2 状态，例如在 `hud[seat]` 下加 `offer = { op, opts }`，或者在 `room` 下加按席的 `offers`。删除 `view.ui`。
- `ownHits` 改为读本席英雄的 `hitT`。
- 诊断与读回拆到 `client/view_status.lua`，放在开关后面。
- 事件队列改成环形缓冲或按头指针消费。
- 删除 `recordDeviation`，统一用 own_seat 的读回。

归属 purge；`ui` 状态归 guestui；持续外观盘点与 A 交界。

### client/own_seat.lua（466 行）

**对应要求**：D031（本席预测，`research/guest-render.md` §10）、D044（朝向是权威状态）、D040（本席英雄是本地原版英雄）。

**问题**
1. **本席英雄没有该席的配置（最严重的结构缺口）**：本地原版英雄是访客进程在无存档状态下（`/AllowSaveLoad=false`）初始化的默认英雄，可 snap2 只给了 `hud = {hp, mhp, mp, mmp}`（`own_seat.lua:227-230` 与 messages 的 `HUD_FIELDS`）。该席的武器和形态（D057 补充：不同人可以选不同武器）、祝福和特质（移速、冲刺次数、攻击范围）、信物、塔罗都不复刻。祝福生效后，本地预测与权威按不同的规则运动、出招，分叉被对账反复拉回。显示上，本地英雄还会挥着错误的武器。与 A 交界：权威端需要导出该席配置。
2. **击退判断依赖一次性事件**：`own_seat.lua:354-358` 读 `view.ownHits`（view 第 2 条）。
3. **重连后对账停摆（已复现 B1）**：重连后新的 `Client` 的 seq 从 1 重新开始，权威的 `inputMap[seat]` 没有清空（与 A 交界：`server.lua:97-138` 的 `join` 不重置，`server.lua:393-409` 的 `acks`）。在原生采样器采用第一个新样本之前，`ack[seat]` 报的是旧连接的最后一个 seq（复现：`staleWhileUnapplied=49995`）。客户端在重新对齐后，把这个大 seq 当作最新 ack，按最新一条记录做一次错误修正（复现：`snap err=370`）；之后所有正常 ack 都因为小于 `lastAck`，以“old ack”被跳过（复现：30/30，`own_seat.lua:155`）。一直到下一个房间实例重新对齐，本席预测都不再对账。修法：权威在重新加入时清空该席的映射；客户端在 ack 大于本连接已发送的最大 seq 时拒收。
4. `own_seat.lua:252-255`：CLI 脚本的按键只允许 0–3 和 16，不能冲刺（`Rush` = 8）或 `Attack3`（= 4），所以 D035 的“前态 → 冲刺 → 读回”测不了本席预测。
5. `own_seat.lua:238-305`：命令文件 `own-input.txt` 的解析与轮询是测试 CLI 入口（D029）。按 D037，所有操作经 CLI，但这个入口应由测试包安装，而不是写在发行模组里（访客的出门投票 CLI 已经是 `tools/dual/guest-probe.lua` 这种做法）。
6. **暂停条件不全**：`own_seat.lua:146-152` 只在 `hp ≤ 0` 或 Hell2Modding 覆盖层打开时暂停本地控制。权威对该席加的输入块（对话 D056、`StartRoom` 输入块、拾取时的 `UseLoot` 菜单、过场 D047 第 3 条的冻结）都不在 snap2 里，本地英雄会继续走，然后被瞬移拉回。需要 snap2 带上该席的“输入被阻断”状态，例如 `hud.blk`。
7. **ack 的粒度**：ack 表示原生采样批次采用了该 seq，不表示快照里的位置已经包含这次移动，可能早一帧（`docs/view-protocol.md`“ack 的近似”）。运动中每次对账都有约一帧位移的系统误差（按 600 单位/秒、一帧 0.05 s 估算约 30 单位），超过 `DEADBAND = 4`，所以持续触发平滑修正；pred 实测 p95≈28–30、“误差来自 ack 粒度”，可以印证。与 A 交界：权威应报告“位置已包含的最后 seq”。
8. `own_seat.lua:121-126`、`own_seat.lua:217-224`、`own_seat.lua:426-464`：每条误差样本都做 `table.remove(list, 1)`（最多 4096 条），状态行每 0.25 s 对三组样本各排序一次，延迟统计也在里面。这些是测试读回，应移出发行路径。
9. 本地法力：`ApplyOwnHud` 把权威法力写回本地，但本地原版施法按本地法力判定（与 A 交界：`hack/game.lua:1054-1071`）。法力临界时，两边对能不能施放判断不一致。这是 D031 预测的固有边界，记录在案。

**方案**：保留对账算法，包括平滑、阈值、ack 后修正平移和朝向。
- 输入来源和测试 CLI 按 play 的方案处理。
- 命中改读状态。
- 修复 B1：权威与客户端两侧都加防护。
- 暂停条件改为读 snap2 的阻断状态。
- 本席配置复刻需要一个新的接口：权威导出该席配置（武器、形态、特质名与层数、最大生命和法力），访客按原版函数（`EquipPlayerWeapon`、`AddTraitToHero` 等）在本地英雄上重建。这是 P2 的“席位英雄完整性”在访客侧的对应物，建议作为 pred2 阶段，需要用户确认优先级。

归属 pred、P7，另有 P2 的接口；第 3 条是缺陷，可以在 purge 阶段先修。

### client/present.lua（335 行）

**对应要求**：D041（访客按原版数据推出动画）。

**问题**
1. `present.lua:180-188` `aiData`：不含 `ConditionalData` 和连招，已在文档注明。少数单位的片段会落到事件兜底，这在设计允许的范围内。
2. 英雄木偶统一按 `_PlayerUnit` 推导；不同武器的附件模型（D057 每席武器）没有表现。属呈现缺口，不是逻辑问题。

**方案**：保留。纯函数，不调用引擎，与 D041 一致，测试覆盖好（`tests/present.lua`）。

### client/exit_prompt.lua（139 行）

**对应要求**：D039（含补充：30 s、全员取消才作废）、D037（按钮与 CLI 同一函数）、D041（提示是状态）。

**问题**
1. 按钮在 Hell2Modding 的 ImGui 窗口里（`exit_prompt.lua:162-182`），不是游戏内原版界面。文件头说明了原因：原版屏幕会接管整个倒计时期间的控制。是否接受 ImGui 作为产品交互面，需要用户决定（见文末）。
2. 文案写死英文（`exit_prompt.lua:88-107`）。低优先级。

**方案**：保留。倒计时由快照状态驱动（`left` 加本地流逝），状态来源正确。归属 guestui（交互面）。

### client/boon_menu.lua（62 行）

**对应要求**：
- 选祝福部分：R3（每人独立原版奖励）、D056（随机奖励各自选）；
- 营地任务、Dora 送礼部分：无（D057 第 3 条要求删 Dora 特例）。

**问题**
1. 整个窗口是 ImGui 覆盖层（“Hades2Together | My rewards”）。R1 和 D056 要求访客在自己的窗口用原版界面，见 `state.md` 待启动的 guestui。
2. `boon_menu.lua:25-31`：Dora 送礼按钮（`Quote Dora's first gift`），属 D057 要求删除的特例。
3. `boon_menu.lua:8-22`：营地任务认领按钮和 `hubRows`，属旧的分席营地结算，与 D058 新规则不一致。
4. 数据全部来自 v1 `snapshot.room`（connection 第 1 条）。

**方案**：删除，这是功能级删除（见文末）。随机奖励由 guestui 用原版祝福界面替代，界面状态来自 snap2，选择消息走白名单；营地与钱包由 perseat 重做。过渡期间访客席选祝福只能走 CLI（`trio reward choose`）。影响的测试：没有直接测试它；`tests/held_boons.lua`、`hub_party.lua` 测的是 connection 的 v1 认领路径，随 v1 删除一起处理。

### client/input.lua（47 行）

**对应要求**：D004（固定输入表）、D037（CLI）、D044（瞄准写进输入帧）。

**问题**
1. `input.lua:30-45`：输入帧带 `playerId`（`messages.lua:12-24`）。“席位由连接决定”是协议的原则（`messages.lua:84` 的注释），这个字段属冗余；目前由服务端核对。低优先级。

**方案**：保留。随 messages 的方案删掉帧里的 `playerId`。

### hack/guest_gate.lua（1081 行）

**对应要求**：D040（零持久化、零平台副作用、显示只来自权威）、D025（剧情由唯一世界推进：访客不推进世界）、D036（`Gate.started`，进房就绪）。门禁写在访客进程里，用的是访客自己的 `CurrentRun.Hero`，不受 D049 席位上下文影响（`docs/seat-context.md` 第 8 节）。

**问题**
1. **状态哈希已降为诊断**：D040 把内存 GameState 的变化移出了判定，但门禁仍保留完整的哈希机器：`Gate.SAVED`、`HASH_EXCEPTIONS`（`guest_gate.lua:208-219`），`mix`、`walk`、`hash`、`digest`、`audit`、`total`（`guest_gate.lua:893-989`），`startRoom` 里取基线（`guest_gate.lua:407-410`），以及 reload 每 5 s 一次审计。合计约 130 行，只为诊断服务。
2. **因哈希而加的拒绝**：
   - `UpdateTimers`（`guest_gate.lua:101-103`）每帧都被拒绝，原因写的是“Found by the live state digest”；
   - `DoPatches` 路由依赖哈希基线（`guest_gate.lua:576-579`）。

   这两项都只改内存，与持久化无关。按 D040 可以放行。删除前要读 `RunLogic.lua:2602-2640`，确认 `UpdateTimers` 不触发显示或平台副作用。注意：`DoPatches` 里的 `SetConfigOption` 已经被单独拦截。
3. `Gate.INTERACT` 里的 `RecordUse`（`guest_gate.lua:181`）只写内存里的 `GameState.UseRecord`；本地交互对象本来已经被 `SetupObstacle` 路由解除了绑定，这条拒绝在 D040 之后可以去掉。
4. `state.body`/`stock` 计数和 `Gate.ALLOWED`（`guest_gate.lua:198-203`、`494-497`），以及事件日志（`247-254`），是挑战测试的证据。离线测试 `guest_gate_retail.lua` 已经另用 debug 钩子统计原版函数的进入次数，这两样可以从发行代码移到测试。
5. `Gate.LOAD_PATH`（`guest_gate.lua:52-90`）和 `Gate.START_ROOM`（`283-348`）合计约 100 行，是文档性质的表格；代码只用其中的 `wrap` 名单（由 `Gate.ROUTED` 承担）。它们与 `docs/guest-view.md` 的表格重复。
6. **跟随没有超时**：`Gate.follow`（`guest_gate.lua:799-839`）设置 `state.following` 后，要等线程里的 `LoadMap` 返回才清除。如果 `LoadMap` 卡住（引擎没有返回），`following` 永远为真，之后所有跟随都返回 `loading`，访客停在旧图上，也不会发 roomReady；权威屏障只能等超时（30 s）放行，访客从此缺席。没有看门狗，也没有状态行告警（只有 `following=<名>`）。
7. `Gate.lines` 和 `Gate.registries`（`guest_gate.lua:875-891`、`1004-1079`）是测试读回，同 view 第 6 条。
8. **热更新**：`wrap` 的闭包持有旧模块的 `route` 表（`guest_gate.lua:712-727`）。被别处保留下来的旧包装器（例如停在包装后 `StartRoom` 里的协程）在新门禁安装后，仍然按旧路由执行。影响很小，记录在案。
9. 访客进程里留下一个全局：`puppet.lua:479-484` 定义的 `g.H2TGuestExitDoor` 不随门禁卸载。

**方案**：重写精简。
- 保留：
  - 加载路径路由：`StartRoom`、`RestoreUnlockRoomExits`、`DeathAreaRoomTransition`、`RunEventsGeneric`、`SetupObstacle`、`LoadMap`；
  - `PERSIST` 与 `SetConfigOption` 白名单；
  - `PLATFORM`；
  - `LOCAL_SPAWN` 与 `SPAWN_WATCH`；
  - 产生本地界面的 `INTERACT` 项：拾取、NPC、门、泉水、神龛，这些会在访客窗口弹出本地界面，违反“显示只来自权威”；
  - 少量 `REJECT` 兜底：`StartEncounter`、`SetupUnit`、`Kill`、`SpawnRoomReward`、`UnlockRoomExits`、`LeaveRoom`、`DamageHero`、`SetupPreActivatedEnemies`；
  - `follow`、`bind`、`started`、`stale`。
- 删除：第 1–5 条（哈希、`UpdateTimers`、`DoPatches`、`RecordUse`、body/stock 计数、文档表）。
- 移到诊断模块：第 7 条。
- 新增：`follow` 超时（例如 20 s 后标记失败、清除 `following`、记计数，下一帧重新跟随）。

估计从 1081 行降到约 550–600 行，其中核心约 450 行，读回约 100 行。影响的测试：
- `guest_gate_fix.lua`、`guest_gate_retail.lua`、`challenge_guest_gate*.lua` 中关于 digest、audit、hash、`UpdateTimers`、`DoPatches` 的断言要删除或改写；
- D040 的四条不变量断言（persist、platform、send、viewLocal）保留。

归属 purge。

### hack/puppet.lua（722 行）

**对应要求**：R1、D040 第 4 条（木偶隔离）、D041（按状态放置，弹体实体）、D039（本地门绑定到投票）。

**问题**
1. `puppet.lua:600-720`：`readback`、`bodyFields`、`labelFields`、`lines`、`mapLines`、`localLines` 共约 120 行，是验收读回，每 0.25 s 对每个木偶做 5–7 次引擎读取。应移到诊断模块，并放到开关后面。
2. `puppet.lua:479-484`：全局门处理函数不卸载（guest_gate 第 9 条）。
3. 英雄木偶统一是 `BlankObstacle + Melinoe_Mesh`（`puppet.lua:182-187`），不表现该席的武器和外观（D057 每席武器）。属呈现缺口。
4. `puppet.lua:350`：单位的根运动每帧都被拉回（实机 `corrections=102557`）。这是已知约束（`guest-view.md`“实机得到的约束”），不是缺陷，但说明单位片段与拉回在每帧对抗，是否造成画面抖动需要用户在体验阶段确认。

**方案**：保留主体（创建、隔离、放置、片段、对象状态、门绑定）；读回拆出去。归属 purge；外观归 guestui 或之后的阶段。

### hack/nameplates.lua（191 行）

**对应要求**：R1（席位标识：他席名牌、本席箭头）。

**问题**
1. `nameplates.lua:56-114`（`placePeer`、`clientOrigin`）和 `update` 的 `remoteRoom` 分支（`nameplates.lua:130-173`）：非视图 play 客户端用 v1 快照加原点偏移画他席英雄副本，这是旧的“访客看不到权威世界”时期的替代品。访客视图（puppet）已经取代它（`reload.lua:144-146` 在视图开启时清空副本）。只要 play 无视图模式还存在，就留着一条与 R1 冲突的路径。
2. 文件头注释（`nameplates.lua:56-57`）与权威窗口的用法混在一起。权威窗口给真实席位英雄挂名牌的部分（`reload.lua:153-158`），对专用服务器的观察有用（D047 第 4 条、D052）。

**方案**：重写。只保留 `addLabel`、`addArrow`（木偶和本席用），以及权威窗口给真实英雄挂名牌的那部分；删除副本路径，前提是用户同意删除 play 无视图模式。影响：`tests/nameplates.lua` 中关于副本、原点的用例删除。归属 purge。

### protocol/messages.lua（419 行）

**对应要求**：R2（只同步状态、输入上行）、D036、D039、D041（snap2 只带状态）。

**问题**
1. **v1 与 v2 并存**：`Messages.snapshot`（`messages.lua:172-180`）、`Messages.event`（`182-190`，已经没有调用者），以及 v1 校验辅助函数仍在。`Messages.roster`（`38-43`）没有调用者。`validHello` 接受 `view == 1`（`messages.lua:67`），没有实际意义。
2. **界面状态不在 snap2**：`ui` 是 ev2 事件（`messages.lua:375-378`），与 D041“界面状态（如待选祝福、出门确认）是快照”不一致。出门确认已经进了 snap2（`room.exit`），待选祝福还没有。D056 的对话状态和主线投票也需要进 snap2（dialog 任务）。
3. **本席状态不足**：`HUD_FIELDS = hp, mhp, mp, mmp`（`messages.lua:261`），缺本席配置（own_seat 第 1 条）、输入阻断状态（own_seat 第 6 条）和席位显示名与在线状态（connection 第 1 条）。
4. **营地与钱包消息**：`validWallet` 写死 `gift:dora-first`（`messages.lua:94-108`），还有 `validHubQuest`、`validHubQuestResult`、`validWalletResult`、`validHubRows`（`110-139`）。D057 第 3 条要求删除 Dora，D058 改了规则。
5. 输入帧带 `playerId`（`messages.lua:12-24`、`146-162`），同 input 第 1 条。
6. `messages.lua:5-6`：`PROTOCOL = 1` 与 `VIEW = 2` 两套版本号；删除 v1 之后应合并成单一协议版本。
7. ev2 的 `anim`/`fx`/`proj`/`pend` 校验保留即可（D041 的装饰兜底）；`dmg` 降为装饰之后，本席逻辑不应再依赖它（view 第 2 条）。

**方案**：重写。
- 删除 v1（snap、ev、roster）和营地、钱包消息。
- snap2 扩展：
  - `seats`：名字与在线状态；
  - `hud[seat]` 增加 `blk`（输入阻断）和 `offer`（待选祝福：机会与选项）；
  - 本席配置单列为低频状态（变化时才发的 `loadout`）；
  - 对话状态由 dialog 定义。
- `ui` 事件删除。
- 协议版本统一为一个，`hello` 必须声明。

归属 purge；字段扩展分别交 guestui、dialog、pred、perseat。

### protocol/codec.lua（163 行）

**对应要求**：R2（线格式）。

**问题**：未发现。结构有界：深度 24，长度与计数在解码时校验，对象键排序后编码是确定的。

**方案**：保留。公网带宽靠 snap2 的内容与增量（tcp 第 1 条），不靠改编解码。

### protocol/actions.lua（39 行）

**对应要求**：D004（版本化输入表）。

**问题**：未发现。`Rush`、`Attack3`、`Shout` 已经在表里，客户端没有用上（play 第 1 条、own_seat 第 4 条）。

**方案**：保留。

### protocol/room.lua（172 行）

**对应要求**：v1 房间视图；R3 每人奖励的旧实现（认领、选项）和旧营地任务结算。

**问题**
1. 整个模块只服务 v1 `snap.room`（`Room.valid`、`Room.forQuestSeat`）。访客视图之后，房间状态在 snap2 的 `room` 和实体里。
2. `room.lua:86-141`：营地任务、余额与收据，即旧的分席结算，与 D058 新规则（世界库存、合资、个人进度）不一致。
3. 与 A 交界：权威端 `server.lua:339-370`、`authority/loop.lua`，以及 `tests/read_actors.lua`、`stock_guest_boon_source.lua`、`run.lua`、`tcp.lua` 都在用它。

**方案**：删除，随 v1 snap 一起。奖励认领的状态改由 snap2 的 `offer` 表达；营地由 perseat 重做。权威端是否保留 v1 `snap` 给 watch 或测试工具，由 A 和 lead 决定；`tools/trace` 的 `trace info` 读取 v1 的显示名，需要一起迁移。

### protocol/session.lua（114 行）

**对应要求**：D022（席位随会话保留、断线保席、重连恢复）。

**问题**
1. **身份就是名字**：`Session.join`（`session.lua:59-94`）按显示名保留席位。断线期间，任何知道这个名字的连接都能取回该席，权威端只拒绝“同名且在线”的连接（`server.lua:118-120`）。在公网上（D031），这等于没有身份验证；D058 第 4 条又要求“个人进度按玩家身份跨会话保存”，所以身份的定义需要用户决定（见文末）。
2. `session.lua:38-40` `loadsClient`：没有调用者（grep）。
3. 测试 `stagePlayerSeats` 指定席位（与 A 交界：`server.lua:121`），属 D029。

**方案**：保留（逻辑简单且符合 D022）。删除 `loadsClient`；身份方案由用户决定后，在 net 阶段改造。

### net/tcp.lua（144 行）

**对应要求**：R2，D031（公网）。

**问题**
1. **背压就断线（已复现 B2）**：发送队列超过 `4 * (64 KB + 4)` 字节时，`Stream:send` 返回 `send queue full`（`tcp.lua:7`、`tcp.lua:88-89`）。权威的 `reply` 遇到任何发送失败都直接 `close`（与 A 交界：`server.lua:72-77`）。复现中，对端停读后，每步一条 28 KB 的消息（相当于换房那一帧 ev2 拆成两半的大小），第 10 步就断线。

   现实中的触发条件：
   - 访客自己 `LoadMap` 期间不读 socket；
   - 公网上行带宽不足：每步 v1 `snap` + snap2 + ev2，约 7 KB/帧 × 20 Hz ≈ 140 KB/s/人，`research/guest-render.md` 的估算是四英雄加二十敌人约 7 KB/帧。

   断线后访客按 D022 标为离线、重连，屏障少了一席。建议改为“最新状态优先”：队列积压时丢弃尚未发出的旧 snap2，只保留最新一份完整快照；ev2 作为装饰可以丢弃；只有控制类消息（welcome、error、roomReady 的回复）必须保证送达。
2. **单次读取上限**：`Tcp.MAX_MESSAGES = 16`（`tcp.lua:3`、`tcp.lua:113`），每次 `poll` 最多读 16 条，而客户端每 50 ms 才 poll 一次（reload 第 3 条）。如果每步消息数超过 16（snap + snap2 分片 + ev2 分片），积压会持续增长，延迟随之上升。
3. `tcp.lua:91`：发送队列用字符串拼接，`self.outgoing .. header .. bytes` 每次都复制整个队列。在第 1 条的大积压下，这是 O(n²)。
4. 没有心跳或超时：对端静默掉线时，只能靠操作系统的 TCP 超时发现（与 A 交界：server 端的握手超时只覆盖加入阶段）。D022 的“断线即离线”在公网上可能要延迟几分钟才生效。

**方案**：重写。最新状态优先的发送队列（按消息类别分为可丢弃和必达），读取改为每帧排空，加应用层心跳。归属 net（传输与公网阶段）。B2 的断线行为可以在 purge 阶段先改成“丢弃旧快照”。

### net/loopback.lua（35 行）、net/transport.lua（14 行）

**对应要求**：无。`loopback` 只被 `ready.lua` 无用地导入，再就是 `tests/run.lua` 在用；`transport` 只被 `tests/run.lua`、`tests/tcp.lua` 使用。

**方案**：删除，移到 `tests/` 下的测试辅助目录。影响：`tests/run.lua`、`tests/tcp.lua` 的导入路径。归属 purge。

### 与 A 交界：`hack/game.lua` 中的访客侧函数

函数包括 `Game:HeroId`（137）、`ReadLocalInput`（775-792）、`UpdateLocalPad`（1024-1031）、`PadRoomReady`（1033-1036）、`LocalHeroLocation`、`LocalHeroFacing`（1038-1048）、`ApplyOwnHud`（1054-1071）、`SubmitLocalPad`（1073-1078）、`AimModeLine`（1095）。

**问题**
1. 访客进程用权威的 `Game` 类（`Game.new()` 不带会话）承载本地英雄适配层，结果访客必须加载整份权威、战役、十字路口代码（ready 第 3 条、reload 第 7 条）。
2. `ReadLocalInput` 不完整，见 play 第 1 条。
3. `ApplyOwnHud` 只写生命和法力，见 own_seat 第 1、9 条。
4. `UpdateLocalPad` 复用首席采样器（`HostInput`）给访客的本地英雄用，这个依赖是合理的；访客侧没有席 1 特例。

**方案**：迁出为 `client/local_hero.lua`（访客本地英雄适配：输入读取、本地手柄、位置与朝向、HUD），`hack/game.lua` 只留权威端。归属 P7 和 pred，与 A 交界。

---

## 专题结论

### 访客还在本地执行原版规则、或依赖一次性事件的地方

本地执行原版规则：
- 按设计保留（D040）：本地原版英雄的移动、武器、法力消耗、冲刺。这是本席预测。
- 偏离：本地英雄不带该席配置，所以执行的不是“该席的”原版规则（own_seat 第 1 条）。
- 本地法力判定，见 own_seat 第 9 条。
- `Gate.startRoom` 执行的原版辅助函数都是宿主初始化和呈现（`SetupHeroObject`、`DisableRoomTraps`、`SetupRoomArt`、镜头），符合 D040。

依赖一次性事件：
1. ev2 `ui`：待选祝福。访客侧没有读取者，实际改由 v1 状态承担；应改为 snap2 状态（view 第 1 条）。
2. ev2 `dmg`：本席击退判断。应改用 `hitT` 或 `hud.hp`（view 第 2 条）。
3. ev2 `fx` 的循环特效、`color`：持续外观，需要权威端盘点（view 第 3 条）。
4. `wallet-result`、`hub-quest-result`：旧营地的一次性结果，随 Dora 和营地协议删除。

除此之外，snap2 的位置、`act`、`hitT`、`al`、对象 `st`、`room.exit`、`sync` 都已是状态，`present.lua` 只按状态推导。

### snap2 与 ev2 的分工，以及 v1 是否保留

- snap2：全部玩法状态，再补上 `seats`、`hud.blk`、`hud.offer`、`loadout`。
- ev2：只放装饰（`anim` 兜底、`fx`、`proj`/`pend` 兜底、`dmg` 暴击装饰），丢失不影响正确性，所以可以在背压时丢弃（tcp 第 1 条）。
- v1 snapshot：访客侧只剩显示名、祝福认领和 Dora/营地三类用途，都能迁到 snap2 或删除。**建议对视图连接停发 v1**，play 无视图模式随之删除。权威端的 watch 和测试工具是否保留 v1，由 A 和 lead 定。

### 热更新的安全性

1. reload.lua 里的帧管线不可热更新（reload 第 1 条）。
2. 视图、本席、木偶、提示的状态没有统一迁移（reload 第 2 条）。
3. 配置热重读只覆盖两个键（main 第 1 条）。
4. 门禁的旧包装器闭包保留旧路由（guest_gate 第 8 条）。
5. 全局门处理函数不卸载（puppet 第 2 条）。
6. `docs/guest-view.md:220` 关于“connection 不重载”的说法已过时。

建议统一为 `new` 与 `migrate` 约定，帧管线迁到可热更新模块。

### 门禁在 D040 之后能精简多少

见 guest_gate 的方案：约 1081 → 550–600 行。可删的是哈希诊断、因哈希而加的拒绝（`UpdateTimers`、`DoPatches`、`RecordUse`）、body/stock 计数、文档表，读回移出。保留的是 D040 四条不变量所需的部分和加载路径路由。

### 本席预测与对账的边界情况

1. 本地英雄没有该席配置（own_seat 第 1 条）。
2. 真实设备输入不全、短按丢失（play 第 1、2 条）。
3. 重连后的旧 ack（B1，已复现）。
4. 权威的输入阻断不在快照里（own_seat 第 6 条）。
5. ack 粒度带来的系统误差（own_seat 第 7 条）。
6. 击退判断依赖事件（own_seat 第 2 条）。
7. 法力临界（own_seat 第 9 条）。
8. 倒地暂停：`hp ≤ 0` 时暂停，然后按新房间实例重新对齐（D026 复活）。读代码路径正确，未发现问题。

---

## 按严重度排序的前 10 个问题

| # | 问题 | 位置 | 后果 | 建议阶段 |
| --- | --- | --- | --- | --- |
| 1 | 本席英雄没有该席配置（武器、形态、特质、信物），snap2 只有 hp/mp | `own_seat.lua:227-230`、`messages.lua:261`；与 A 交界 | 祝福或武器不同时，预测与权威按不同规则运动、出招，持续被拉回，本地挥错武器；D057 每席武器无法成立 | pred2 / P2 接口（需用户定优先级） |
| 2 | 真实设备输入不全（无冲刺、Attack3、模拟量、瞄准），20 Hz 采样丢短按；CLI 脚本也不能冲刺 | `game.lua:775-792`（与 A 交界）、`play.lua:44-51`、`own_seat.lua:252-255` | 真实玩家一冲刺，两边就分叉；D035 测不了冲刺预测 | P7 |
| 3 | 发送队列积压就断线（B2 已复现），每次只读 16 条，客户端 20 Hz poll，v1 与 v2 重复发送 | `tcp.lua:7,88-89,113`、`server.lua:72-77`（与 A 交界） | 访客读图期间或公网带宽不足时被踢成离线，屏障少一席 | net（断线行为先在 purge 修） |
| 4 | 重连后 ack 回报旧连接的 seq，本席对账停摆到下一房间（B1 已复现） | `server.lua:97-138,393-409`（与 A 交界）、`own_seat.lua:155` | 同一房间内重连后预测不再修正，误差无界 | purge（缺陷修复） |
| 5 | 界面状态走一次性事件或 v1：`ui` 事件无人读取，祝福选择靠 ImGui 读 v1；权威对该席的输入阻断不在快照里 | `view.lua:369-371`、`boon_menu.lua`、`own_seat.lua:146-152` | 违反 D041、D056；对话、菜单期间本地英雄继续走，然后被拉回 | guestui / dialog |
| 6 | 发行版的 play 默认走非视图旧路径（`guestView` 不在默认配置），保留 v1 副本名牌 | `config.lua`、`nameplates.lua:56-173`、`reload.lua:147-152` | 发行版访客看不到权威世界，与 R1 冲突 | purge（功能级删除，待用户确认） |
| 7 | Dora 特例和旧营地分席结算仍在协议、客户端、界面里 | `messages.lua:94-139`、`connection.lua:264-283`、`play.lua:120`、`boon_menu.lua:8-31`、`room.lua:86-141` | 违反 D057 第 3 条、与 D058 冲突 | perseat（删除可提前到 purge） |
| 8 | 热更新：访客帧管线在不可重载的 reload.lua 里，状态无统一迁移，配置只重读两个键 | `reload.lua:184-269`、`view.lua:199`、`main.lua:22-28` | 改访客流程要重启三实例（违背 D051）；新字段导致热更新后报错 | purge |
| 9 | 跟随没有超时，`LoadMap` 卡住后访客永远停在旧图 | `guest_gate.lua:799-839` | 访客永久缺席，每间房的屏障都要等 30 s 超时 | purge |
| 10 | 测试与诊断代码在发行访客里常开：`own-input.txt` CLI、每 0.25 s 写 15 KB 状态并逐木偶读引擎、GameState 哈希审计、body/stock 计数、阶段配置、ready 兼容断言 | `own_seat.lua:238-305`、`reload.lua:247-263`、`guest_gate.lua:893-989`、`puppet.lua:600-720`、`ready.lua:33-40` | 违反 D029；发行版持续写盘并有额外开销 | purge |

另外值得注意：
- 实机 `starved`、`renderHeld` 计数很高，插值时钟可能常被钳住（view 第 8 条，疑似）；
- 持续外观只靠事件（view 第 3 条）；
- 身份就是名字（session 第 1 条）。

## 需要用户决定的问题

1. **删除 play 无视图模式（功能级删除）**：只保留访客视图（puppet + 本席预测），删除 v1 快照加名牌副本的旧客户端路径，`guestView` 不再是开关。建议删除：R1 要求访客看到权威世界，旧路径做不到。
2. **删除 ImGui “My rewards” 窗口（功能级删除）**：其中有访客选祝福、营地任务认领和 Dora 送礼。建议删除，由 guestui 的原版祝福界面替代；营地与钱包按 D058 重做。过渡期访客选祝福只能走 CLI。
3. **出门投票按钮留在 ImGui 覆盖层还是做原版样式**：原版屏幕会在倒计时期间接管控制（`exit_prompt.lua` 文件头）。ImGui 是模组覆盖层，玩家需要用鼠标或覆盖层操作。
4. **玩家身份**：现在按显示名保留席位（D022）。公网（D031）和 D058 第 4 条“按玩家身份跨会话保存个人进度”需要可靠身份，例如 Steam ID 或房主下发的令牌。是否在 net 阶段改？
5. **访客的 CLI 输入入口放在哪里**：`own-input.txt` 现在在发行模组里。建议移到测试包，与 `tools/dual/guest-probe.lua` 的出门投票 CLI 一致（D029）；D037 只要求 GUI 与 CLI 走同一函数，不要求 CLI 入口随发行版发布。
6. **本席配置复刻（own_seat 第 1 条）的优先级**：它决定预测在有祝福、不同武器时是否可用。建议在 P2 之后紧接着做（pred2），需要权威导出该席配置。
7. **发行访客是否保留诊断状态文件**：`view-status.txt` 每 0.25 s 写一次。建议放到 `config.diagnostics` 开关后面，默认关闭；玩家报告问题时再打开。
8. **默认角色 `serve+play`**：D049 之后权威不坐人。是否保留“权威兼席 1”作为单机便捷模式？如果保留，它会带着席 1 的结构特例（`docs/trio.md`“席 1 仍与席 2 不同构”）。与 A 交界。
