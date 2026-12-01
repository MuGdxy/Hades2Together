# 席位上下文（D047 P1）

模块：`src/hack/seat_context.lua`，只在权威端安装，`hack/game.lua` 接线。研究、盘点与方案对比见 `docs/research/seat-context.md`。

## 1. 做什么

原版规则通过全局 `CurrentRun.Hero` 找“那个英雄”。席位上下文把这个值变成**每个 Lua 任务的值**：原版处理某一席的事件时，`CurrentRun.Hero` 就是该席的英雄。所以原版的伤害倍率、无敌帧、命中型祝福、特质查询、数据需求自动对这一席成立，规则本身不改一行。

## 2. 切换规则

| 位置 | 规则 |
| --- | --- |
| `resume` 任务开始，来自引擎触发器（`dispatch`） | 取 triggerArgs 指名的席位英雄：依次看 `Victim`、`AttackerTable`、`OwnerTable`、`UserTable`、`TriggeredByTable`，再看 `triggeredById`、`AttackerId`、`OwnerId`。指名首席时同样切回首席。没指名：在任务或作用域内部发起的，继承当前上下文；从顶层发起的，取代表席位 |
| `resume` 任务开始，来自 `thread()` | 在任务或作用域内部发起的，继承当前上下文；从顶层（`update`、H2T 的步进）发起的，取代表席位 |
| `resume` 任务继续（`wait`/`waitUntil` 之后的 `update`、`notify`） | 恢复让出那一刻的上下文；没有记录或那一席已离开（换房、新 run），取代表席位，并计入 `staleContext` |
| `Damage(victim, args)` 同步作用域 | 受害者是席位英雄（含首席）时用受害者；否则攻击者是席位英雄时用攻击者；否则不切换。两席都是英雄时受害者优先：受害方的承伤规则（`PlayerMultiplier`、承伤特质）保护被打的人，原版没有英雄互殴 |
| 未知单位 | 不切换 |

“顶层”指不在任何协程里、也不在任何同步作用域里（`coroutine.running()` 返回主线程，且主线程上没有打开的作用域）。

**代表席位（D049）**：`config.seatContextRepresentative`，默认 `"lowest-live"`，即编号最小的存活席位；也可以写席位号，该席存活时用它，否则退回 `lowest-live`（计 `representativeFallback`）。存活指英雄表存在、`IsDead` 不为真、`Health` 大于 0（首席倒地时 `primary_down` 把 `Health` 设为 0）。没有存活席位时用静止值。CLI：`seatctx representative lowest-live|<seat>`。

**席位就绪与原版初始化（P2 的最小部分，拉进 P1）**：只有具备原版每英雄字段的英雄表才会被切成“那个英雄”。字段是 `Traits`、`TraitDictionary`、`HeroTraitValuesCache`（`PreCacheTraitValues` 的每个键都要有表，`HeroData.lua:261`），以及 `SetupHeroObject` 每房设置的 `InvulnerableFlags`、`UntargetableFlags`、`ImmuneToForceFlags`、`PhasingFlags`。模式为 `on` 时，每个绑定的访客席位英雄在每次进房（`SessionState.MapLoads` 变化）后的第一步，在**它自己的上下文里**执行一次原版初始化：

- `SetupHeroObject` 对英雄表的每房部分（`RoomLogic.lua:1686–1709`：各标志表、语音队列、预留来源、`ActiveEffects`、`Frozen`/`Mute`/`Reloading`、连击状态等）；
- 原版 `UpdateHeroTraitDictionary()`（`TraitLogic.lua:600`），它按 `CurrentRun.Hero` 重建特质字典和所有特质缓存。

`SetupHeroObject` 的引擎部分（`AttachLua`、`HeroTeam`、装备武器、灯光、服装、手柄灯条）属于访客单位的绑定，不重复；特质的 setup 函数、法力回复、冷却属于 P2。初始化失败（计 `seatSetupError`，同一房间不重试）或字段仍缺，该席就不切换（计 `seatNotReady`，状态里列出缺的字段），它的命中走今天的路径（`seat_scope`、`guest_splash` 照常生效）。

来历：p1 实机 run2（2026-12-01 22:35:55）。上下文把一个没有原版初始化的访客英雄表切成“那个英雄”，引擎 `OnHit` 进入原版 `CheckOnDamagedPowers`，读到 `HeroTraitValuesCache.AddSummonWeaponsToTraits` 为 nil，`PowersLogic.lua:136 ipairs(nil)`，原版 `resume` 断言，引擎停在报错界面。回归：`tests/seat_context.lua` 第 2a 段。

**静止值**：任务之间（H2T 自己的 `Game:Step` 在这时运行）`CurrentRun.Hero` 仍是首席英雄表。P3 审计完 H2T 自身按静止值识别首席的地方（第 8 节）后，再把静止值也换成代表席位。

**守卫（P3 雏形，未完成）**：

- `RequestSave` 用静止值的英雄运行：存档保存的是 `CurrentRun`，其中的 `Hero` 必须是读档后的首席；
- `UpdateHealthUI`、`UpdateManaMeterUI`、`UpdateLifePips` 用本窗口席位（`hostSeat`）的英雄运行。

P3 要补全 C 类入口（出发/结束、换房、补丁、剧情）与 D 类入口（菜单、屏幕）的白名单。

## 3. 不变量与计数

`h2t.ps1 seatctx status` 和控制页的 `status.txt` 各给出五行：

```
seatContext mode=on installed=true detect=getinfo representative=lowest-live repSeat=1 leak=0 foreignWrite=0 staleContext=0 openAtRefresh=0 detectMismatch=0 caught=0 error=0
seatContextCounters dispatch=… dispatchSwitch=… taskStart=… taskStartGuest=… resume=… resumeToGuest=… damageScope=… yieldSeatScope=… yieldGuestSplash=… maxFrames=…
seatContextSeats host=1 seats=1:<id>,2:<id> notReady=none|<seat>:<缺的字段> [detectWhy=…] [last=…]
seatContextSetup seat2=load:<MapLoads>,setups:<次数>,setup:ok|error:<信息>|none,readyAfter:<进房后多少秒就绪>|never,guestTasks:<以该席为上下文的任务开始与继续次数>
seatContextHandlers <文件:行>=<被切换次数>,…
```

| 计数 | 含义 | 正确运行时 |
| --- | --- | --- |
| `leak` | 静止时 `CurrentRun.Hero` 是首席以外的席位英雄。每步开头检查并修回首席 | 0 |
| `foreignWrite` | 切换过的任务或作用域里，`CurrentRun.Hero` 被赋成不是任何席位英雄的表。会被改回 | 0 |
| `staleContext` | 任务继续时，它记下的席位英雄已离开，按代表席位继续 | 同一房间内为 0 |
| `openAtRefresh` | 每步开头仍有切换帧或作用域没关闭 | 0 |
| `detectMismatch` | 两种“触发器任务开始”识别方式不一致（第 5 节） | 0 |
| `caught` | 在非首席上下文里原版报的错（已还原、照常重抛；席位初始化的报错被捕获不重抛） | 单独报告 |
| `seatNotReady`、`seatSetupError` | 不就绪的席位（变化时计一次）、原版初始化报错 | 0 |
| `error` | 所有经过切换的报错 | 单独报告 |

报错时：先把 `CurrentRun.Hero` 和作用域计数还原，再原样重抛（原版 `resume` 本来就 `assert`）。

## 4. 开关与并存

- `config.seatContext = "off" | "on"`，默认 `"off"`，只决定启动时的模式；运行中用 `h2t.ps1 seatctx on|off` 切换（权威控制队列 `commands.txt` → `Game:SeatContextCommand`）。有 dual 包时 CLI 发给包的权威，否则发给本机。
- **从未打开过时不装任何包装**：`resume`、`Damage`、`RequestSave`、HUD 函数都是原函数，行为与 h2t-development 完全相同。第一次 `on` 时安装，之后 `off` 只是让包装直接放行。
- **旧补丁让位**：模式为 `on` 时，`seat_scope`（`Game:SeatDamageMultipliers`）直接调用原版 `CalculateDamageMultipliers`，`guest_splash`（`CheckOnDamagedPowers` 包装）不再复刻波塞冬溅射，分别计入 `yieldSeatScope`、`yieldGuestSplash`。离线测试证明打开时溅射只发生一次（不叠加），`seat_scope` 不进入作用域。
- 热加载：状态在 `Game` 实例上，包装调用 `s.module`（最新的模块副本），不重复包装。

## 5. 识别“触发器任务开始”与 `debug` 库

- 主方式：`debug.getinfo(2, "f").func` 是 `Main.lua` 定义的 `dispatch`。引擎保存的就是这个函数（研究 run1：从不按名字调全局 `dispatch`）。安装时检查 `g.dispatch` 的源文件名是 `Main`（实机块名不带 `.lua`）。
- **发行环境（Hell2Modding）可用**：原版 `Main.lua` 自己调用 `debug.sethook`，`guest_splash` 用 `debug.getupvalue`，研究探针用 `debug.getinfo` 实机运行过（run2 `dispatch=1825`）。
- 降级：没有 `debug.getinfo`，或 `g.dispatch` 不是 `Main.lua` 的（被别的模组包装过），就改用**调用形状**：原版 `dispatch` 在 `func` 之后只传 1 个参数，`thread()` 总是传 5 个（`arg1..arg5`，nil 也算）。不需要 `debug`，也不依赖安装顺序；依赖的是 `Main.lua` 的写法。状态行的 `detect=getinfo|shape` 与 `detectWhy` 给出实际用的方式。
- 主方式运行时两种都算，不一致计入 `detectMismatch`。实机为 0 说明降级方式同样可用。

## 6. 性能

离线（luatex 5.3，`tests/seat_context.lua` 第 10 段，每次派发一个空任务）：

| 情形 | 每次派发 |
| --- | --- |
| 原版 | 约 2.0 µs |
| 已安装、模式 off | 约 2.0 µs |
| on，不切换 | 约 3.9 µs |
| on，切换 | 约 5.1 µs |

即每次任务开始或继续多 2–3 µs。

实机（run4，on 场从 `seatctx clear` 到战斗结束约 48 s）：任务开始 3739 次（其中以访客开始 1495 次），继续 741 次（切到访客 149 次），触发器派发 2802 次（其中切换 1209 次）。按每次 3 µs 估算，共约 13 ms，平均每秒约 0.3 ms，每帧约 0.002 ms（141 fps）。实测帧率（心跳插件，bots 两席战斗的 33 s 窗口）：

| 场次 | off | on |
| --- | --- | --- |
| run3 | 141.8 fps | 142.5 fps |
| run4 | 141.1 fps | 141.2 fps |

差异在测量噪声内。

## 7. 验收读回

离线：`tests/seat_context.lua`（`tests/all.py` 中的 `lua/seat_context`），用已安装的原版 `Main.lua`、`CombatLogic`、`TraitLogic`、`PowersLogic`、波塞冬数据和真实的 `hack/game.lua` 安装。

实机（dual，F_Combat01，两席 `god lock`，`dual hurt` + 探针 `grant 2 ZeusWeaponBoon` + bots 两席清场；脚本 `tools/seatctx/live.ps1`；off 与 on 之间用 `seatctx on` + `dual reset` 切换）。run4，提交 af525c9：

| 读回 | off | on | 研究 run2（on） |
| --- | --- | --- | --- |
| 访客 `dual hurt 2 20` 走哪一支 | `DamageEnemy` | `DamageHero` | `DamageHero` |
| 访客无敌帧 | 无 | `iframe:2` on→off 1.43 s，访客自己的标志 | on/off 约 1.3 s |
| 首席受击 | `DamageHero` + `iframe:1` | 同左 | 同左 |
| 两席同招伤害（`hits.tsv` 的 mult 列） | 两席全部 1（`seat_scope` 承担，enter=25） | 两席全部 1，`seat_scope` 让位 30 次 | 1 |
| 访客宙斯（`DamageEchoEffect` 施加者） | — | 访客 19 次，首席 0 次；授予读回 `count=1 primaryCount=0` | 访客 10 次 |
| 不变量 | 未安装 | `leak=0 foreignWrite=0 staleContext=0 openAtRefresh=0 detectMismatch=0 caught=0 error=0` | 全 0 |
| 识别方式 | — | `detect=getinfo`，与调用形状 3739 次一致 | — |
| 访客席就绪 | — | `seat2 setup:ok readyAfter:0.00s guestTasks:1664` | 探针 `prep` |
| 访客隔离（D040，`dual fingerprint` 访客端） | `viewLocalForeign=0`，`gatePersist=0 gatePlatform=0 gateRejected=0`，`viewSendRefused=none`，`gateHashOther=none` | 同左 | — |
| 真实存档目录 | `isolation.py compare` exit 0（前后各一次快照，覆盖两场） | | |

run2 的 on 场崩溃与修复见第 2 节“席位就绪”。四轮视频：`videos/p1-20261201-224000.mp4`、`-224001`（run2，on 场崩溃）、`-224750`、`-224751`（run3）、`-225209`（run4 off）、`-225153`（run4 on）。

## 8. 仍假设“席 1 / 静止值即首席”的位置（P3 待消除）

H2T 自身的代码，在任务之外（静止值即首席）读 `CurrentRun.Hero` 识别首席；在访客上下文的任务里被调用时会读到访客：

| 文件 | 位置 | 用法 |
| --- | --- | --- |
| `hack/game.lua` | `HeroId`（139）、`BoundGuestUnit`（162/166）、`ReadHeroes`（523/524/546）、`InputOwner`（846）、`ActorFor`（601/622）、977、1055、`OnMap`（1824）、hub 观察（269/270） | 首席 id、访客绑定有效性（`run.Hero ~= state.hero` 时不认访客）、快照中的首席 |
| `hack/primary_down.lua` | `active`（10）、`kill`（80）、`killHero`（93） | 首席倒地识别：在访客上下文里访客倒地会被当成首席 |
| `hack/stock_boon.lua` | 138、327–333、351、411、480、509、535 | 首席菜单、授予确认 |
| `hack/guest_gate.lua` | 8 处 | 访客端门禁（访客进程，不受权威上下文影响） |
| `hack/stock_reward.lua` | 37 | 席 1 的单位 |
| `hack/scene.lua` | 46、60 | 场景请求的首席 |
| `hack/world_view.lua` | `seatUnit`（537） | 快照中席 1 的单位 |
| `hack/hub_*.lua`、`stock_quest.lua`、`crossroads_profile.lua`、`world_night.lua`、`puppet.lua` | 各 1–2 处 | 营地与剧情（C 类，静止值） |
| `hack/seat_scope.lua`、`guest_splash.lua` | — | P6 删除 |
| `tools/dual/hits.lua` | `seatOf` | 已改为 `Game:PrimaryHero()` |

结构性的席 1 特例：`hostSeat` 的英雄就是 `CurrentRun.Hero` 的静止值；`serve+play` 的席 1 走本机输入而不是网络输入（根因 3，trio 处理）。
