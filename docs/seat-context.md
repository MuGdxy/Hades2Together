# 席位上下文（D047 P1–P2）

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

**席位就绪与原版初始化**：只有具备原版每英雄字段的英雄表才会被切成“那个英雄”。字段是 `Traits`、`TraitDictionary`、`HeroTraitValuesCache`（`PreCacheTraitValues` 的每个键都要有表，`HeroData.lua:261`），以及 `SetupHeroObject` 每房设置的 `InvulnerableFlags`、`UntargetableFlags`、`ImmuneToForceFlags`、`PhasingFlags`。模式为 `on` 时，每个绑定的访客席位英雄在每次进房（`SessionState.MapLoads` 变化）后的第一步，在**它自己的上下文里**执行原版 `SetupHeroObject` 与 `StartRoom` 的全部每英雄段（P2，逐段见 §9.2）。初始化失败（计 `seatSetupError`，同一房间不重试）或字段仍缺，该席就不切换（计 `seatNotReady`，状态里列出缺的字段），它的命中走今天的路径（`seat_scope`、`guest_splash` 照常生效）。

来历：p1 实机 run2（2026-12-01 22:35:55）。上下文把一个没有原版初始化的访客英雄表切成“那个英雄”，引擎 `OnHit` 进入原版 `CheckOnDamagedPowers`，读到 `HeroTraitValuesCache.AddSummonWeaponsToTraits` 为 nil，`PowersLogic.lua:136 ipairs(nil)`，原版 `resume` 断言，引擎停在报错界面。回归：`tests/seat_context.lua` 第 2a 段。

**静止值**：任务之间（H2T 自己的 `Game:Step` 在这时运行）`CurrentRun.Hero` 仍是首席英雄表。P3 审计完 H2T 自身按静止值识别首席的地方（第 8 节）后，再把静止值也换成代表席位。

**守卫（P3 雏形，未完成）**：

- `RequestSave` 用静止值的英雄运行：存档保存的是 `CurrentRun`，其中的 `Hero` 必须是读档后的首席；
- `UpdateHealthUI`、`UpdateManaMeterUI`、`UpdateLifePips` 用本窗口席位（`hostSeat`）的英雄运行。

P3 要补全 C 类入口（出发/结束、换房、补丁、剧情）与 D 类入口（菜单、屏幕）的白名单。

## 3. 不变量与计数

`h2t.ps1 seatctx status` 和控制页的 `status.txt` 各给出六行（逐键差异用 `seatctx integrity [seat]`，§9.4）：

```
seatContext mode=on installed=true detect=getinfo representative=lowest-live repSeat=1 leak=0 foreignWrite=0 staleContext=0 openAtRefresh=0 detectMismatch=0 caught=0 error=0
seatContextCounters dispatch=… dispatchSwitch=… taskStart=… taskStartGuest=… resume=… resumeToGuest=… damageScope=… yieldSeatScope=… yieldGuestSplash=… maxFrames=…
seatContextSeats host=1 seats=1:<id>,2:<id> notReady=none|<seat>:<缺的字段> [detectWhy=…] [last=…]
seatContextSetup seat2=load:<MapLoads>,setups:<次数>,setup:ok|error:<信息>|none,readyAfter:<进房后多少秒就绪>|never,guestTasks:<以该席为上下文的任务开始与继续次数>,roomSetups:<该席英雄表累计的每房初始化次数>
seatContextIntegrity seat2=ready:yes|no,traits:<特质数>,keys:<该席键数>/<首席键数>,diff:<差异数>,unexplained:none|<m:键+e:键…>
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

- `config.seatContext = "off" | "on"`，默认 `"on"`（P2 起，理由见 §9.9），只决定启动时的模式；运行中用 `h2t.ps1 seatctx on|off` 切换（权威控制队列 `commands.txt` → `Game:SeatContextCommand`）。有 dual 包时 CLI 发给包的权威，否则发给本机。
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
| `hack/primary_down.lua` | `world`（`InputOwner`） | 首席倒地识别；`active`、`kill`、`killHero` 已在 P2 改用首席表（§9.5） |
| `hack/stock_boon.lua` | 138、327–333、351、411、480、509、535 | 首席菜单、授予确认 |
| `hack/guest_gate.lua` | 8 处 | 访客端门禁（访客进程，不受权威上下文影响） |
| `hack/stock_reward.lua` | 37 | 席 1 的单位 |
| `hack/scene.lua` | 46、60 | 场景请求的首席 |
| `hack/world_view.lua` | `seatUnit`（537） | 快照中席 1 的单位 |
| `hack/hub_*.lua`、`stock_quest.lua`、`crossroads_profile.lua`、`world_night.lua`、`puppet.lua` | 各 1–2 处 | 营地与剧情（C 类，静止值） |
| `hack/seat_scope.lua`、`guest_splash.lua` | — | P6 删除 |
| `tools/dual/hits.lua` | `seatOf` | 已改为 `Game:PrimaryHero()` |

结构性的席 1 特例：`hostSeat` 的英雄就是 `CurrentRun.Hero` 的静止值；`serve+play` 的席 1 走本机输入而不是网络输入（根因 3，trio 处理）。


## 9. 席位英雄完整性（D047 P2）

目标：访客席的英雄表在原版意义上是一个完整的英雄。原版初始化、每房设置、祝福授予、武器与冷却、魔力回复都由原版函数在该席自己的上下文里完成，H2T 不再手工补字段。

### 9.1 英雄表的生命周期

原版的“那个英雄”只在下列时刻创建或重建：

| 原版时刻 | 原版位置 | 对英雄表做什么 | 访客席（P2） |
| --- | --- | --- | --- |
| 新 run | `StartNewRun`（RunLogic.lua:439） | `CreateNewHero` 新表；信物、宠物、武器形态、塔罗、死亡挑战；`UpdateHeroTraitDictionary` | `SeatContext.seatHero`：该 run、该名册席位第一次绑定时 `CreateNewHero(nil, 默认武器)` + 该席上下文里的 `UpdateHeroTraitDictionary`；存档档案派生的装备不装（§9.2） |
| 每次进房 | `StartRoom` → `SetupHeroObject`（RoomLogic.lua:1115、1647） | 同一张表绑定新单位，重做每房设置 | 同一张表绑定该席新单位（`Game:EnsureGuestActor`），之后在该席上下文里做 §9.2 的每英雄段 |
| 读档 | `RunStateInit`（RunLogic.lua:434） | 清 `ObjectId`，表不变 | 不适用（`AllowSaveLoad=false`）；dual/trio 检查点复制各席英雄表（`tools/dual/reset.lua`） |
| 回营地 | `DeathLoopLogic.lua:353/410/466` | 首席在营地 `SetupHeroObject` | 营地不是战斗 run（`GuestCombatRun` 为 nil）：访客仍用新的 `CreateNewHero`，与 P1 相同 |

所以换房时访客席的祝福、HP、魔力、武器、冷却都在这张表上保留，不再有单独的“持有表”和恢复步骤。D026：在离开的房间倒下的席位，下一房以 1 HP 回到同一张表（`guest_transition.lua` 的 `arrive` 给出 `{hp=1}`，绑定时写入 `Health` 并清 `IsDead`）。

### 9.2 原版初始化分段

“做”：在该席上下文（`CurrentRun.Hero` = 该席英雄表）里按原版顺序调用；“不做”的理由在最后一列。

| 段 | 原版位置 | 归属 | P2 |
| --- | --- | --- | --- |
| `CreateNewHero` | RunLogic.lua:1 | 每英雄，run 起点 | 做（每 run 每席一次） |
| 信物 `EquipKeepsake`、宠物 `EquipFamiliar`、武器形态 `EquipWeaponUpgrade`、塔罗 `EquipMetaUpgrades`、`InitHeroLastStands` | RunLogic.lua:478–500 | 每英雄，但取自首席玩家的存档档案（`GameState`） | 不做：访客没有自己的档案在权威端；需要用户决定访客的局外成长来源 |
| `UpdateHeroTraitDictionary`（run 起点） | RunLogic.lua:500 | 每英雄 | 做 |
| 找 `_PlayerUnit`、`AttachLua`、`HeroTeam` | RoomLogic.lua:1650–1663 | 引擎绑定 | 不重复：访客单位由原生 `h2t_guest_owner` 生成，`EnsureGuestActor` 绑定 |
| `room.HeroOverwrites` | RoomLogic.lua:1659 | 每英雄 | 做（`OverwriteSelf`） |
| `GatherAndEquipWeapons`、`DisableWeapons`、`HandleWeaponAnimSwaps` | RoomLogic.lua:1665–1673 | 引擎武器装备 | 不重复：`EquipGuestStaff`（原生）装备默认法杖 |
| 桂冠/进房动画、`SetupHeroLight` | RoomLogic.lua:1675–1684 | 呈现 | 不做（D 类） |
| 每房状态块（各标志表、语音队列、预留来源、`ActiveEffects`、`Frozen`/`Mute`/`Reloading`、连击） | RoomLogic.lua:1686–1709 | 每英雄 | 做（逐项赋值，与原版相同的值） |
| `ManaRegenSetup`（`BaseManaRegen > 0`） | RoomLogic.lua:1710 | 每英雄 | 做 |
| 简单模式 `GodModeTrait` | RoomLogic.lua:1714 | 每英雄（世界配置决定开关） | 做 |
| `UpdateHeroTraitDictionary`、`CheckActivatedTraits`、`ApplyTraitUpgrade`、`ApplyTraitSetupFunctions`、`ApplyAllTraitWeapons` | RoomLogic.lua:1722–1726 | 每英雄（属性变更作用于 `CurrentRun.Hero.ObjectId` 的武器） | 做；`ApplyTraitUpgrade` 的 `applyLuaUpgrades` 在该席第一次初始化时为真（原版为 run 的第一房） |
| 冷却 `IncrementTraitCooldown` | RoomLogic.lua:1728–1735 | 每英雄 | 做 |
| `ClampSprintSpeed` | RoomLogic.lua:1737 | 每英雄 | 做 |
| `SetupCostume`、`CheckAttachmentTextures`、`SetLightBarColor` | RoomLogic.lua:1739–1746 | 呈现、手柄 | 不做（D 类、根因 3） |
| `CheckPrevTraitsManaReserveShrineUpgrade` | RoomLogic.lua:1748 | 每英雄 | 做 |
| `HeroData.SetupEvents` | RoomLogic.lua:1750 | 每英雄 | 做 |
| `ValidateMaxHealth`、`ValidateMaxMana`（run 第一房） | RoomLogic.lua:1116 | 每英雄 | 做（该席第一次初始化） |
| 武器 `StartRoomEvents` | RoomLogic.lua:1186 | 每英雄 | 做 |
| `ApplyTraitSetupFunctions` 的 `StartRoom`/`EnterRoom` | RoomLogic.lua:1199–1200 | 每英雄 | 做 |
| 区域起点信物（`EchoRepeatKeepsakeBoon`、`BonusMoneyKeepsake` 等） | RoomLogic.lua:1218–1280 | 每英雄（信物） | 不做：访客不装信物（见上） |
| `RunTraitThreads`、`UpdateWeaponMana` | RoomLogic.lua:1294–1295 | 每英雄 | 做 |
| 房间、遭遇、计时、存档、`SwitchActiveUnit` 等 | `StartRoom` 其余 | 每房/世界/C 类 | 不做（首席的 `StartRoom` 已做一次） |

实现：`hack/seat_context.lua` 的 `roomSetup`（每房，`Ctx.setupSeat` 每次进房一次）与 `Ctx.seatHero`（每 run 一次）。失败时整房不切换该席，状态行给出原版的报错。

### 9.3 祝福：原版抽取与授予

见 `docs/room-rewards.md`“访客席的祝福”。要点：

- 抽取：该席自己的掉落表副本 + 原版 `SetTraitsOnLoot`（重掷用 `RerollBoonLoot` 的参数）+ 原版封锁行 + 原版按钮数据，在该席上下文里，随机数换成该席私有的随机流（D001/D025：每人一份独立随机；不动世界随机序列）。
- 授予：原版 `AddTraitToHero`（换装项先 `RemoveWeaponTrait`）+ `CheckNewTraitManaReserveShrineUpgrade`，在该席上下文里；回执失败用原版 `RemoveTraitData` 撤回。`reward` CLI 入口不变，后端改为这条原版路径，只领一次的语义由 `gameplay/boon.lua` 的回执保持。
- 抽取与授予用 `SeatContext.scoped`，不依赖 `seatctx on`：`off` 时同样是原版授予，只是授予与初始化中派生的线程不保持该席上下文（P2 的每房初始化只在 `on` 时做）。

### 9.4 完整性读回

`SeatContext.integrity(primary, hero)` 比较两张表的键集合（值不为 nil 的键）：顶层，以及原版按英雄建立的嵌套表 `HeroTraitValuesCache`、`Elements`、`GodBoonRarities`、`BoonData`、`ManaData`、`ManaRegenSources`、`SlottedTraits`、`Weapons`。每个差异按 `Ctx.INTEGRITY_REASONS` 给出原因（档案派生的死亡挑战、首席单位的灯光、事件状态、按特质不同的槽位与武器等）；没有原因的计为 `unexplained`。

- `seatctx status` 的 `seatContextIntegrity` 行：每席就绪、特质数、键数、差异数和未解释的键；
- `seatctx integrity [seat]`：逐键列出 `missing`（首席有、该席无）与 `extra`，带原因或 `UNEXPLAINED`。

离线（`tests/seat_hero.lua`，首席也经同样的每英雄段初始化）：顶层 121/121 键，差异 0。实机读回见 §9.7。

### 9.5 访客席倒地

`on` 时访客在自己的上下文里受到致命伤害，原版 `Kill` 会把它当成 `CurrentRun.Hero`，进而 `KillHero` 结束整个 run。`primary_down.lua` 的 `kill` 对“当前上下文是访客席”的情形改为在首席上下文里调用原版 `Kill`：访客单位按非英雄分支死亡（与 P1 之前相同），D026 在下一房以 1 HP 恢复。`active`、`killHero` 也改为与首席表比较（`Game:PrimaryHero()`），不再读当前上下文的 `CurrentRun.Hero`。

### 9.6 删除或重写的旧代码

| 位置 | 原来 | 现在 | 依据 |
| --- | --- | --- | --- |
| `hack/guest_boon.lua` `draw`、`rarityChances`、`hasDependencies`、`rarityPool`、`worldEligible`（约 200 行） | 手写的访客抽取：优先项、占槽、稀有度、依赖、补位 | 删除；原版 `SetTraitsOnLoot` 等在该席上下文里执行 | D050、D047 P2；保留 D001/D025 的独立随机（私有随机流） |
| `hack/stock_boon.lua` `runHoldings`、`confirmedHolding`、`remember`、`restoreGuest`、`availableSlot`、`insertTrait` | 按玩家的持有表；新单位上手工复制特质 | 删除；英雄表随 run 保存（§9.1） | D050、D047 P2 |
| `hack/stock_boon.lua` `grantGuest` 主体 | `GetProcessedTraitData` + 手工插入 `Traits`/`TraitDictionary`/`SlottedTraits` | 原版 `AddTraitToHero`（`GuestBoon.grant`）；回执与校验保留 | D050；D001/D025 只领一次 |
| `hack/game.lua` `EnsureGuestActor` | 每房 `CreateNewHero` + 持有表恢复 | 战斗 run 内取该席的 run 英雄表 | D047 P2、D026 |
| `hack/game.lua` `UpdateInputOwner`、`OnMap` 中的 `runHoldings` | 建立持有表 | 删除 | D050 |
| `hack/seat_context.lua` `roomSetup` | P1 的每房块 + `UpdateHeroTraitDictionary` | §9.2 全部每英雄段 | D047 P2 |
| `tools/dual/reset.lua` 检查点 `holdings` | 复制持有表 | 复制各席英雄表 | D047 P2、D051 |
| `tools/stages/boundary-fixture.lua` | `restoreGuest` 写入预置特质 | 该席上下文里原版 `AddTraitToHero` | D050 |
| `tests/stock_guest_boon_source.lua`（5 项） | 钉住手写抽取、持有表恢复、非英雄 `AddTrait` 的边界 | 删除；仍有意义的检查移到 `tests/seat_hero.lua` 与 `tests/reward_cli.lua` | D050 |

### 9.7 实机读回

常驻三实例（`docs/trio.md`），`.\tools\h2t.ps1 trio run --owner p2 --cmd "& .\tools\seatctx\p2-live.ps1 -Out <dir>"`：取锁、热更新本检出、`reset safe`，然后脚本按 D035 逐项“前态 → 一个动作 → 后态读回”，等待一律是带超时的状态轮询（D053）。席 1 是服务器上的原版 `CurrentRun.Hero`，席 2 是访客席。最终一轮 run7（作业 l1KW2BWsWt19，提交 76eb44e，视频 `videos/p2-20261202-000528-062545.mp4`）：

| 测试 | 前态（如何创造） | 动作 | 后态读回 |
| --- | --- | --- | --- |
| 进房 | `seatctx on`、`god all lock`、`loot ApolloUpgrade` + `enter F_Combat02` | — | `seat2 setup:ok readyAfter:0.00s`；`seatctx integrity`：首席 131 键、席 2 123 键，12 个差异全部有原因，`unexplained=0`；两席武器相同（`WeaponBlink,WeaponCast,WeaponSprint,WeaponStaffBall,WeaponStaffSwing`） |
| T1 席 1 领取 | `met ApolloUpgrade`（`marked=113 eligible=0`：拾取不播对话）、`env clear`（原版 Kill）、奖励在地上 | `reward take 1` → `wait menu 1`（`input=ready`）→ `reward choose 1 ApolloWeaponBoon` | 首席 `traits=ApolloWeaponBoon:Common,…`；席 2 `traits=none` |
| T2 席 2 领取 | `loot ZeusUpgrade` + `enter F_Combat03`、`met ZeusUpgrade`（`eligible=0`）、`env clear` | `reward take 2` → `wait menu 2` → `reward choose 2 ZeusWeaponBoon` | 席 2 `traits=ZeusWeaponBoon:Common`（原版 `AddTraitToHero` 在席 2 上下文）；首席没有 |
| T3 换房携带 | 席 2 持有 ZeusWeaponBoon、HP 30/30、魔力 50/50 | `enter F_Combat04` | 席 2 祝福、HP、魔力、武器逐项相同；`seat2 setup:ok`（新单位上重做原版每英雄初始化） |
| E1 席 1 普攻 | `reset p2held`（F_Combat04 进房检查点，两席持有各自祝福，`godkeep on` 锁血） | `strike 1 20` | `dealt=28`（阿波罗 `ValidWeaponMultiplier` ×1.4），`effects=none` |
| E2 席 2 普攻 | 同上 | `strike 2 20` | `dealt=20`，`effects=DamageEchoEffect`（由席 2 单位施加：宙斯命中触发） |
| E3 席 1 同 E2 | 同上 | `strike 1 20` | `dealt=28`，无回响：席 2 的宙斯不作用于席 1 |
| E4 席 2 同 E1 | 同上 | `strike 2 20` | `dealt=20`：席 1 的阿波罗倍率不作用于席 2；回响照常 |
| E5 席 1 受击 | 同上 | `hurt 1 20` | `before=30 after=10 frame=true` |
| E6 席 2 受击 | 同上 | `hurt 2 20` | `before=30 after=10 frame=true`（与首席对称） |
| 结束 | — | — | `leak=0 foreignWrite=0 openAtRefresh=0 detectMismatch=0 caught=0 error=0`（`staleContext=12` 来自 6 次检查点恢复，换房后按代表席位继续，按设计）；两访客 `gateRejected/gatePersist/gatePlatform=0`、`viewLocalForeign=0`；真实存档目录 `isolation.py compare` exit 0 |

`detect=shape`：测试探针 `dual_seatctx.lua` 包装了 `dispatch`，模块按 §5 降级为调用形状识别。

访客席倒地与 D026（`tools/seatctx/p2-down.ps1`，`trio run --owner p2 --expect 10m ...`）。run9（作业 JxNGF4GeD9IV，h2t-development 0be8f36 合入后，视频 `videos/p2-20261202-004357-470126.mp4`）：

| 测试 | 前态（如何创造） | 动作 | 后态读回（轮询） |
| --- | --- | --- | --- |
| D1 访客席倒地 | `env clear`（房里无敌人）、`godkeep off`、`god all off`、席 2 领 ZeusWeaponBoon、`hp 2 1`、`hp 1 max` | `hurt 2 5`（原版 `Damage`，无攻击者） | `before=1 after=0 dead=true`，随后席 2 解绑；`run room=F_Combat03 handlingDeath=false hub=none primaryDown=false`（本夜继续）；首席 30/30 不变；两访客 `localRoom/viewRoom` 仍为 F_Combat03 |
| D2 次房复活 | 席 2 倒下（D1 后态） | `enter F_Combat04` | 席 2 `hp=1/30 dead=false`，ZeusWeaponBoon 与最大生命保留；两访客进入 F_Combat04；不变量 0；存档目录哈希一致 |

run8（视频 `videos/p2-20261202-004100-585216.mp4`）同样通过，但 `hurt` 在无必杀敌人时选到了房内 `SafeZone` 物件作攻击者；之后探针只从必杀敌人中选，没有就不带攻击者。

过程中各轮（视频均已发布）：

| 轮 | 结果 | 发现与处理 |
| --- | --- | --- |
| run1 `p2-20261201-234254` | 中止 | 首次见神对话期间等菜单超时；完整性 9 个未解释差异 → 核实后补原因（§9.4） |
| run2 | 未开始（无视频） | 上一轮在原版 UseLoot 中途被 reset，引擎输入阻断残留，席 1 手柄识别不过、席 2 无出生点 → `reset` 清除全部输入阻断（与冷启动一致） |
| run3 `p2-20261201-235125` | 中止 | 菜单刚出现尚未接受输入时 choose 被拒 → `reward list` 报 `input=ready|waiting`，`trio wait menu` 等 ready；用户更正：领取前态改为“本局已见过这位神”（`met`），不等对话 |
| run4 `p2-20261201-235502` | 通过 | `hurt 10` 低于原版无敌帧阈值 max(30×0.25, 15)=15，两席同为 false → 改用 20 |
| run5 `p2-20261201-235845` | E5 失败 | 检查点恢复时 god 被撤，恢复的房间里敌人把首席打到 0 HP → `godkeep on`，前态检查 HP |
| run6 `p2-20261202-000226` | 通过 | 完整性显示席 2 缺 `WeaponStaffBall` → 席位英雄改用原版 `CreateNewHero` 默认分支 |
| run7 `p2-20261202-000528` | 通过 | 见上表 |

### 9.8 留给后续阶段

| 事项 | 阶段 | 说明 |
| --- | --- | --- |
| `CombatLogic.lua` 的文件级无敌帧伤害累计 `recentHeroDamage` 两席共用 | P4 | p1 挑战者线索 1，已核实：文件级局部变量，切换 `CurrentRun.Hero` 不影响它 |
| `UpdateTimers` 每帧直接调用、不经 `resume` | P3 | p1 挑战者线索 2：在主线程里按静止值（首席）执行 |
| `ManaRegen` 的命名等待 `ManaRegenStartup`/`ManaRegenInterval` 是全局名字 | P4 | 两席同时回魔时，后启动的一席因同名线程已存在而直接返回，可能不回魔 |
| `AddTraitToHero`/`AddTraitData` 写 `GameState.LastPickedTraitName`、`GameState.TraitsTaken`；`CurrentRun.PickedTraits`、`BannedTraits` 仍按首席记录 | P3/P4 | C 类写入与按英雄的局内记录 |
| `AddTraitData` 中 `TraitUIActivateTrait`、`MaxHealthIncreaseText`、`UpdateManaMeterUI` 等 HUD 调用（`SkipAddToHUD` 未覆盖） | P3 | D 类守卫 |
| 访客的局外成长（信物、宠物、武器形态、塔罗、死亡挑战） | 需用户决定 | 原版取自首席存档档案 |
| 访客席英雄的营地生命周期（营地仍是每次新建） | P3 | 营地属 C 类 |

### 9.9 默认开启

P2 完成后 `config.seatContext` 默认改为 `"on"`。理由：

- 离线：`tests/seat_hero.lua`、`tests/seat_context.lua`、`tests/reward_cli.lua` 在已安装原版脚本上通过；全量测试无新增失败；`off` 对照组（`tests/seat_context.lua` 第 1 段）与 cdd4cb2 相同。
- 实机：run7 的全部检查通过（§9.7）：领取、换房携带、伤害倍率与命中触发只作用于持有者、两席无敌帧对称、不变量与隔离计数为 0、存档目录未变。
- 访客席英雄表经原版初始化，完整性只剩有原因的差异；未就绪的席位仍不切换（§2），`seatctx off` 可随时退回旧路径。

仍未覆盖、开启后需注意的（§9.8）：两席同时回魔（命名等待共用）、两席无敌帧累计共用、营地中的访客席。
