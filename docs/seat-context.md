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

**静止值**：任务之间（H2T 自己的 `Game:Step` 在这时运行）`CurrentRun.Hero` 仍是首席英雄表。P3 审计完 H2T 自身按静止值识别首席的地方（第 8 节）后，再把静止值也换成代表席位。

**守卫（P3 雏形，未完成）**：

- `RequestSave` 用静止值的英雄运行：存档保存的是 `CurrentRun`，其中的 `Hero` 必须是读档后的首席；
- `UpdateHealthUI`、`UpdateManaMeterUI`、`UpdateLifePips` 用本窗口席位（`hostSeat`）的英雄运行。

P3 要补全 C 类入口（出发/结束、换房、补丁、剧情）与 D 类入口（菜单、屏幕）的白名单。

## 3. 不变量与计数

`h2t.ps1 seatctx status` 和控制页的 `status.txt` 各给出四行：

```
seatContext mode=on installed=true detect=getinfo representative=lowest-live repSeat=1 leak=0 foreignWrite=0 staleContext=0 openAtRefresh=0 detectMismatch=0 caught=0 error=0
seatContextCounters dispatch=… dispatchSwitch=… taskStart=… taskStartGuest=… resume=… resumeToGuest=… damageScope=… yieldSeatScope=… yieldGuestSplash=… maxFrames=…
seatContextSeats host=1 seats=1:<id>,2:<id> [detectWhy=…] [last=…]
seatContextHandlers <文件:行>=<被切换次数>,…
```

| 计数 | 含义 | 正确运行时 |
| --- | --- | --- |
| `leak` | 静止时 `CurrentRun.Hero` 是首席以外的席位英雄。每步开头检查并修回首席 | 0 |
| `foreignWrite` | 切换过的任务或作用域里，`CurrentRun.Hero` 被赋成不是任何席位英雄的表。会被改回 | 0 |
| `staleContext` | 任务继续时，它记下的席位英雄已离开，按代表席位继续 | 同一房间内为 0 |
| `openAtRefresh` | 每步开头仍有切换帧或作用域没关闭 | 0 |
| `detectMismatch` | 两种“触发器任务开始”识别方式不一致（第 5 节） | 0 |
| `caught` | 在非首席上下文里原版报的错（已还原、照常重抛） | 单独报告 |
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

即每次任务开始或继续多 2–3 µs。实机数字见第 7 节。

## 7. 验收读回

离线：`tests/seat_context.lua`（`tests/all.py` 中的 `lua/seat_context`），用已安装的原版 `Main.lua`、`CombatLogic`、`TraitLogic`、`PowersLogic`、波塞冬数据和真实的 `hack/game.lua` 安装。实机：见第 9 节（P1 实机读回）。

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
